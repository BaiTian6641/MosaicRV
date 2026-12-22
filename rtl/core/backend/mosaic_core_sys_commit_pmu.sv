// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_core_sys_commit_pmu -- System Unit, CFI, Fence/Cache-Flush FSM, Trap/Recovery & Core Evidence/Ztso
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

module mosaic_core_sys_commit_pmu
  import mosaic_core_internal_pkg::*;
#(
    parameter bit                    ENABLE_PG16K = 1'b0,
    parameter bit                    ZTSO_OBS_EXPORT = 1'b0,
    parameter bit                    CORE_ZTSO_SNOOP_EN = 1'b0,
    parameter bit                    ENABLE_W22_CSRS = 1'b0,
    parameter bit                    POD_DONOR_CAPABLE = 1'b0,
    parameter bit                    HIER_MMU_V31_EN = 1'b0,
    parameter logic [CORE_HART_W-1:0] CORE_HART_ID = '0,
    parameter bit                    CORE_FUSION_2TO1 = 1'b0,
    parameter bit                    CORE_UVRF_EN = 1'b0,
    parameter bit                    CORE_WCB_ACT_EN = 1'b0,
    parameter int unsigned           CORE_BOT_N = 1,
    parameter int unsigned           CORE_BOT_W = 1
) (
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                              arb_sys_redirect,
    input  logic [CORE_XLEN-1:0]              bot_target_q [0:CORE_BOT_N-1],
    input  logic                              br_rec_fire_c,
    input  logic [CORE_OCC_W-1:0]             br_rec_keep_cnt_c,
    input  logic [CORE_ROB_N-1:0]             br_rec_younger_mask_c,
    input  logic [31:0]                       c_alu_ctr [0:CORE_CLUSTERS-1],
    input  logic [31:0]                       c_br_ctr [0:CORE_CLUSTERS-1],
    input  logic [31:0]                       c_count [0:CORE_CLUSTERS-1],
    input  logic                              c_flush_busy [0:CORE_CLUSTERS-1],
    input  logic [31:0]                       c_grant_total [0:CORE_CLUSTERS-1],
    input  logic [CORE_UOP_ID_W-1:0]          c_grant_uop [0:CORE_CLUSTERS-1],
    input  logic                              c_grant_valid [0:CORE_CLUSTERS-1],
    input  logic [31:0]                       c_ins_total [0:CORE_CLUSTERS-1],
    input  logic [31:0]                       c_kill_total [0:CORE_CLUSTERS-1],
    input  logic [CORE_RGEN_W-1:0]            c_redir_gen [0:CORE_CLUSTERS-1],
    input  logic [CORE_IDX_W-1:0]             c_redir_idx [0:CORE_CLUSTERS-1],
    input  logic                              c_redir_taken [0:CORE_CLUSTERS-1],
    input  logic                              c_redir_valid [0:CORE_CLUSTERS-1],
    input  logic                              cache_en_i,
    input  logic                              cas_prf_rd_en_c,
    input  logic                              cfi_dmem_req_ready_c,
    input  logic                              cfi_mem_access_is_ss_op_c,
    input  logic                              cfi_mem_access_is_store_c,
    input  logic                              cfi_mem_access_valid_c,
    input  logic                              cfi_pmp_allow_c,
    input  logic                              chimera_inj_en_i,
    input  logic                              clk,
    input  logic [63:0]                       csr_cfi_ssp_wdata,
    input  logic                              csr_cfi_ssp_we,
    input  logic                              csr_g_pg16k_en,
    input  logic [63:0]                       csr_hedeleg,
    input  logic [63:0]                       csr_henvcfg,
    input  logic [63:0]                       csr_hgatp,
    input  logic [63:0]                       csr_hideleg,
    input  logic [63:0]                       csr_hip,
    input  logic [63:0]                       csr_hptw_cfg,
    input  logic [1:0]                        csr_hptw_guest_fmt,
    input  logic [63:0]                       csr_hptw_la_pwc,
    input  logic [63:0]                       csr_hptw_ttbr1,
    input  logic                              csr_hs_pg16k_en,
    input  logic [63:0]                       csr_hstatus,
    input  logic [63:0]                       csr_htval,
    input  logic                              csr_illegal,
    input  logic                              csr_irq_imminent,
    input  logic                              csr_is_fe_pol,
    input  logic                              csr_is_vec,
    input  logic [4:0]                        csr_mcfg_mmu,
    input  logic [63:0]                       csr_medeleg,
    input  logic [63:0]                       csr_menvcfg,
    input  logic [63:0]                       csr_mideleg,
    input  logic                              csr_mret_illegal,
    input  logic [CORE_XLEN-1:0]              csr_mret_target,
    input  logic [63:0]                       csr_mseccfg,
    input  logic [1:0]                        csr_mstatus_vs,
    input  logic                              csr_pg16k_split_en,
    input  logic                              csr_pmp_sel,
    input  logic [1:0]                        csr_priv,
    input  logic [31:0]                       csr_priv_change_ctr,
    input  logic [31:0]                       csr_priv_illegal_ctr,
    input  logic [63:0]                       csr_rdata,
    input  logic [63:0]                       csr_rdata_final,
    input  logic [63:0]                       csr_satp,
    input  logic [63:0]                       csr_scause,
    input  logic [63:0]                       csr_scfg_chimera,
    input  logic [63:0]                       csr_senvcfg,
    input  logic [63:0]                       csr_sepc,
    input  logic [63:0]                       csr_slinmem_base,
    input  logic [63:0]                       csr_slinmem_limit,
    input  logic                              csr_sret_commit,
    input  logic [31:0]                       csr_sret_ctr,
    input  logic                              csr_sret_illegal,
    input  logic [CORE_XLEN-1:0]              csr_sret_target,
    input  logic [63:0]                       csr_sscratch,
    input  logic [63:0]                       csr_sstatus,
    input  logic [63:0]                       csr_ssys_intercept,
    input  logic [63:0]                       csr_stval,
    input  logic [63:0]                       csr_stvec,
    input  logic [31:0]                       csr_trap_s_ctr,
    input  logic [CORE_XLEN-1:0]              csr_trap_target,
    input  logic [63:0]                       csr_uchimera_handler,
    input  logic [63:0]                       csr_uchimera_ret_pc,
    input  logic [7:0]                        csr_uchimera_saved_mode,
    input  logic                              csr_v,
    input  logic                              csr_virtual_insn,
    input  logic                              csr_vs_pg16k_en,
    input  logic [63:0]                       csr_vsatp,
    input  logic [63:0]                       csr_vsepc,
    input  logic [63:0]                       csr_vsstatus,
    input  logic [63:0]                       csr_vstvec,
    input  logic                              csr_wfi_illegal,
    input  logic                              csr_wr_illegal,
    input  logic                              cvm_active_c,
    input  logic [31:0]                       cvm_active_omni_cfg_w,
    input  logic [CORE_ALLOC_N-1:0]           cvm_dbuf_from_bridge_w,
    input  logic                              cvm_dc_flush_req_w,
    input  logic                              cvm_overlay_fp_vec_c,
    input  logic                              cvm_smc_busy_w,
    input  logic                              cvm_smc_pre_ret_hold_w,
    input  logic                              cvm_smc_replay_pend_w,
    input  logic                              cvm_smc_replay_redir_w,
    input  logic                              cvm_st0_smc_hit_w,
    input  logic [31:0]                       dbuf_bits [0:CORE_ALLOC_N-1],
    input  mosaic_pkg::decode_ctl_t           dbuf_ctl [0:CORE_ALLOC_N-1],
    input  logic [CORE_DBUF_CNT_W-1:0]        dbuf_occupancy,
    input  logic                              dbuf_valid [0:CORE_ALLOC_N-1],
    input  logic [31:0]                       dc_cpu_txn,
    input  logic [63:0]                       dc_evict_pa,
    input  logic                              dc_evict_valid,
    input  logic                              dc_hit_p,
    input  logic                              dc_miss_p,
    input  logic                              dc_refill_p,
    input  logic                              dc_wb_p,
    input  logic                              dcache_flush_done,
    input  logic [CORE_PGEN_W-1:0]            desc_gen [0:CORE_RET_N-1],
    input  logic                              desc_is_store [0:CORE_RET_N-1],
    input  logic [2:0]                        desc_len [0:CORE_RET_N-1],
    input  logic [31:0]                       desc_live_ctr,
    input  logic [4:0]                        desc_rd [0:CORE_RET_N-1],
    input  logic                              desc_reg_we [0:CORE_RET_N-1],
    input  logic                              desc_special [0:CORE_RET_N-1],
    input  logic [CORE_IDX_W-1:0]             desc_wr_index [0:CORE_ALLOC_N-1],
    input  logic                              desc_wr_valid [0:CORE_ALLOC_N-1],
    input  logic [31:0]                       disp_alloc_ctr,
    input  logic [31:0]                       disp_alloc_lane_ctr [0:CORE_ALLOC_N-1],
    input  logic [31:0]                       disp_group_ctr [0:CORE_ALLOC_N],
    input  logic [31:0]                       disp_group_offer_ctr,
    input  logic [31:0]                       disp_ins_ctr,
    input  logic [31:0]                       disp_insert_group_ctr,
    input  logic                              disp_mem_is_store,
    input  logic [31:0]                       disp_occ_sum,
    input  logic [31:0]                       disp_prefix_eligible_ctr,
    input  logic [11:0]                       disp_sys_csr_addr,
    input  logic [1:0]                        disp_sys_csr_op,
    input  logic                              disp_sys_csr_reads,
    input  logic                              disp_sys_csr_writes,
    input  logic [CORE_IGEN_W-1:0]            disp_sys_dst_gen,
    input  logic [CORE_TAG_W-1:0]             disp_sys_dst_tag,
    input  logic                              disp_sys_dst_x0,
    input  logic [4:0]                        disp_sys_fetch_cause,
    input  logic [CORE_UOP_ID_W-1:0]          disp_sys_id,
    input  logic                              disp_sys_is_ebreak,
    input  logic                              disp_sys_is_ecall,
    input  logic                              disp_sys_is_fence,
    input  logic                              disp_sys_is_fence_i,
    input  logic                              disp_sys_is_fetch_fault,
    input  logic                              disp_sys_is_hfence_gvma,
    input  logic                              disp_sys_is_hfence_vvma,
    input  logic                              disp_sys_is_mret,
    input  logic                              disp_sys_is_sfence_inval_ir,
    input  logic                              disp_sys_is_sfence_vma,
    input  logic                              disp_sys_is_sfence_w_inval,
    input  logic                              disp_sys_is_sinval_vma,
    input  logic                              disp_sys_is_sret,
    input  logic                              disp_sys_is_vec,
    input  logic                              disp_sys_is_wfi,
    input  logic                              disp_sys_sfence_has_asid,
    input  logic                              disp_sys_sfence_has_va,
    input  logic [CORE_XLEN-1:0]              disp_sys_src1_val,
    input  logic [CORE_XLEN-1:0]              disp_sys_src2_val,
    input  logic                              disp_sys_valid,
    input  logic [6:0]                        dmem_ep_inflight_q,
    input  mosaic_uop_pkg::mem_rsp_t          dmem_rsp,
    input  logic                              dmem_rsp_valid,
    input  logic                              eff_pmm_priv_c,
    input  logic [1:0]                        eff_pmm_sel_c,
    input  logic [1:0]                        eff_priv_c,
    input  logic                              ep_busy,
    input  logic [CORE_IDX_W-1:0]             ep_mem_rob_index,
    input  logic [63:0]                       ext_write_addr,
    input  logic                              ext_write_valid,
    input  logic                              fe_bpu_en_i,
    input  logic                              fe_fast_fetch_en_i,
    input  logic                              fe_head0_is_ctrl_c,
    input  logic                              fe_head0_res_ready_c,
    input  logic                              fe_head0_unrec_misp_c,
    input  logic                              fe_head0_wait_res_c,
    input  logic [CORE_RET_N-1:0]             fe_head_is_ctrl_c,
    input  logic [CORE_RET_N-1:0]             fe_head_res_ready_c,
    input  logic [CORE_RET_N-1:0]             fe_head_unrec_misp_c,
    input  logic                              fe_lbuf_pmp_any_en_c,
    input  logic                              fe_pol_csr_illegal,
    input  logic [CORE_BOT_W-1:0]             fe_rob_bot_idx_q [0:CORE_ROB_N-1],
    input  logic [127:0]                      fetch_dbg_state,
    input  logic [31:0]                       fetch_deliv_bits,
    input  logic [CORE_XLEN-1:0]              fetch_out_pc,
    input  logic                              fetch_out_valid,
    input  logic [CORE_XLEN-1:0]              fetch_pc_q,
    input  logic                              fetch_rsp_live,
    input  logic [63:0]                       fetch_xl_htinst_q,
    input  logic [63:0]                       fetch_xl_htval_q,
    input  logic [63:0]                       fetch_xl_tval_pc_q,
    input  logic [63:0]                       fetch_xl_tval_q,
    input  logic                              fetch_xl_tval_valid_q,
    input  logic [4:0]                        fp1_wb_fflags,
    input  logic                              fp1_wb_ready,
    input  logic                              fp1_wb_valid,
    input  logic                              fp_dst_mem [0:CORE_ROB_N-1],
    input  logic [4:0]                        fp_flag_mem [0:CORE_ROB_N-1],
    input  logic [CORE_ROB_N-1:0]             fp_flag_v_mem,
    input  logic                              fp_state_dep_mem [0:CORE_ROB_N-1],
    input  logic                              fp_state_off_c,
    input  logic                              fp_state_wr_mem [0:CORE_ROB_N-1],
    input  logic [4:0]                        fp_wb_fflags,
    input  logic                              fp_wb_ready,
    input  logic                              fp_wb_valid,
    input  logic                              h_context_paged_c,
    input  logic [1:0]                        h_fence_verdict,
    input  logic                              h_guest_mem [0:CORE_ROB_N-1],
    input  logic [1:0]                        h_hfence_verdict,
    input  logic [1:0]                        h_pair_verdict,
    input  logic [1:0]                        h_satp_verdict,
    input  logic [1:0]                        h_sret_verdict,
    input  logic                              h_store_c,
    input  logic [1:0]                        h_wfi_verdict,
    input  logic [7:0]                        halt_cycles,
    input  logic                              ic_cpu_req_ready,
    input  logic                              ic_cpu_req_valid,
    input  logic                              ic_miss_p,
    input  logic                              icache_flush_done,
    input  logic [63:0]                       irq_cause,
    input  logic [7:0]                        irq_ctr,
    input  logic [63:0]                       irq_mip,
    input  logic                              irq_valid,
    input  logic                              l1d_pf_inflight_c,
    input  logic                              l8_inflight_busy_w,
    input  logic                              lane_stop_admit,
    input  logic                              loc_snoop_all_i,
    input  mosaic_uop_pkg::wb_event_t         lq2_wb_ev,
    input  logic [CORE_LQ_CNT_W-1:0]          lq_count,
    input  logic                              lq_flush,
    input  mosaic_uop_pkg::lsu_req_t          lq_req2,
    input  logic                              lq_req2_ztso_w,
    input  logic                              lq_req_ztso_w,
    input  logic                              lq_result2_ready,
    input  logic                              lq_result2_valid,
    input  mosaic_uop_pkg::lsu_req_t          lq_tx_req,
    input  logic [63:0]                       lq_xl_htinst_q,
    input  logic [CORE_RGEN_W-1:0]            lq_xl_htval_gen_q,
    input  logic [CORE_IDX_W-1:0]             lq_xl_htval_idx_q,
    input  logic [63:0]                       lq_xl_htval_q,
    input  logic                              lq_xl_htval_valid_q,
    input  mosaic_uop_pkg::mem_req_t          lsu_pool_mem_req,
    input  logic                              lsu_pool_mem_req_ready,
    input  logic                              lsu_pool_mem_req_valid,
    input  mosaic_uop_pkg::wb_event_t         lsu_wb_ev,
    input  logic                              lsu_wb_ready_int,
    input  logic                              lsu_wb_valid,
    input  logic [31:0]                       md_ctr,
    input  logic [2:0]                        mem_owner_q,
    input  logic [63:0]                       mmu_d0_rsp_tval_c,
    input  logic                              mmu_v31_inv_busy,
    input  logic                              nb_ld0_accept_c,
    input  logic                              nb_ld1_accept_c,
    input  logic                              nb_ld_any_valid_c,
    input  logic [CORE_XLEN-1:0]              o_csr_mstatus,
    input  logic                              omni_exc_offer_c,
    input  mosaic_uop_pkg::wb_event_t         omni_wb_ev_c,
    input  logic [2:0]                        pair_st_chk_cnt_q,
    input  logic [1:0]                        pair_st_commit_pos_q,
    input  logic [2:0]                        pair_st_commit_rem_q,
    input  logic [CORE_RGEN_W-1:0]            pair_st_rgen_q [0:PAIR_ST_MAX-1],
    input  logic [CORE_IDX_W-1:0]             pair_st_ridx_q [0:PAIR_ST_MAX-1],
    input  logic                              pg16k_en_i,
    input  logic                              pmm_virt_c,
    input  logic                              pmp_data_locked,
    input  logic                              pmp_data_matched,
    input  logic [31:0]                       pmp_deny_ctr,
    input  logic [31:0]                       pmp_fetch_deny_ctr,
    input  logic                              pmp_fetch_locked,
    input  logic                              pmp_fetch_matched,
    input  logic                              pmp_gnt_cfi_c,
    input  logic [31:0]                       pmp_locked_ctr,
    input  logic [31:0]                       pmp_query_ctr,
    input  logic                              pod_donor_master_en_i,
    input  logic                              ptw_dc_flushing_q,
    input  logic [1:0]                        ptw_owner_q,
    input  logic                              ptw_sel_lq_c,
    input  logic                              ptw_sel_st_c,
    input  logic                              ptw_take_c,
    input  logic [3:0]                        ptw_xl_cause,
    input  logic                              ptw_xl_fault,
    input  logic [63:0]                       ptw_xl_pa,
    input  logic [1:0]                        ptw_xl_pbmt,
    input  logic                              ptw_xl_pte_ss,
    input  logic                              ptw_xl_rsp_ready,
    input  logic                              ptw_xl_rsp_valid,
    input  logic                              redir_act_taken,
    input  logic                              redir_act_valid,
    input  logic [CORE_CLUSTERS-1:0][CORE_RGEN_W-1:0] redir_req_gen_p,
    input  logic [CORE_CLUSTERS-1:0][CORE_IDX_W-1:0] redir_req_idx_p,
    input  logic [CORE_CLUSTERS-1:0][CORE_XLEN-1:0] redir_req_pc_p,
    input  logic [CORE_CLUSTERS-1:0]          redir_req_taken_p,
    input  logic [CORE_CLUSTERS-1:0]          redir_req_valid_p,
    input  logic [31:0]                       redir_unused_drop_ctr,
    input  logic [31:0]                       redir_unused_nothing_ctr,
    input  logic [31:0]                       redir_unused_req_ctr,
    input  logic                              redir_unused_sys_act,
    input  logic [CORE_XLEN-1:0]              redirect_pc,
    input  logic                              redirect_valid,
    input  logic                              ren_alloc_accepted [0:CORE_ALLOC_N-1],
    input  logic                              ren_ckpt_committed,
    input  logic [CORE_REN_RET_N-1:0]         ren_cmt_ext_p_v,
    input  logic [CORE_IGEN_W-1:0]            ren_dst2_gen [0:CORE_ALLOC_N-1],
    input  logic [CORE_TAG_W-1:0]             ren_dst2_tag [0:CORE_ALLOC_N-1],
    input  logic [CORE_TAG_W:0]               ren_free_count,
    input  logic [CORE_PRF_N-1:0]             ren_gen_valid,
    input  logic                              ren_journal_overflow,
    input  logic                              ren_squash_accepted,
    input  logic                              ren_squash_not_committed,
    input  logic                              ren_squash_underflow,
    input  logic                              ret_commit_is_fp [0:CORE_RET_N-1],
    input  logic [CORE_RD_W-1:0]              ret_commit_rd [0:CORE_RET_N-1],
    input  logic [CORE_TAG_W-1:0]             ret_commit_tag [0:CORE_RET_N-1],
    input  logic                              ret_commit_valid [0:CORE_RET_N-1],
    input  logic                              ret_req [0:CORE_RET_N-1],
    input  logic [CORE_XLEN-1:0]              retire_pay_value_eff [0:CORE_RET_N-1],
    input  logic [CORE_RGEN_W-1:0]            rob_alloc_gen [0:CORE_ALLOC_N-1],
    input  logic [CORE_ROB_N-1:0]             rob_call_ret_use_rs1_q,
    input  logic [CORE_XLEN-1:0]              rob_call_tgt_q [0:CORE_ROB_N-1],
    input  logic                              rob_cfi_ind_jalr_mem [0:CORE_ROB_N-1],
    input  logic                              rob_cfi_is_lpad_mem [0:CORE_ROB_N-1],
    input  logic [19:0]                       rob_cfi_lpad_imm_mem [0:CORE_ROB_N-1],
    input  logic [CORE_ROB_N-1:0]             rob_cvm_gfirst_w,
    input  logic [CORE_ROB_N-1:0]             rob_cvm_glast_w,
    input  logic [CORE_ROB_N-1:0]             rob_cvm_is_load_q,
    input  logic [CORE_ROB_N-1:0]             rob_cvm_is_uexit_q,
    input  logic [CORE_ROB_N-1:0]             rob_cvm_pair_head_q,
    input  logic [3:0]                        rob_cvm_uexit_glen_q [0:CORE_ROB_N-1],
    input  logic [31:0]                       rob_cvm_uexit_raw_q [0:CORE_ROB_N-1],
    input  logic [7:0]                        rob_cvm_uexit_reason_q [0:CORE_ROB_N-1],
    input  logic [CORE_ROB_N-1:0]             rob_ext_persist_dep_q,
    input  logic [CORE_ROB_N-1:0]             rob_ext_persist_wr_q,
    input  logic [CORE_OCC_W-1:0]             rob_free_rob,
    input  logic                              rob_head0_cvm_no_irq_w,
    input  logic [7:0]                        rob_head0_cvm_pc_adj_w,
    input  logic                              rob_head_complete [0:CORE_RET_N-1],
    input  logic                              rob_head_exc [0:CORE_RET_N-1],
    input  logic [CORE_RGEN_W-1:0]            rob_head_gen [0:CORE_RET_N-1],
    input  logic [CORE_IDX_W-1:0]             rob_head_index [0:CORE_RET_N-1],
    input  logic [CORE_XLEN-1:0]              rob_head_pc [0:CORE_RET_N-1],
    input  logic                              rob_head_ready [0:CORE_RET_N-1],
    input  logic [CORE_TAG_W-1:0]             rob_head_tag [0:CORE_RET_N-1],
    input  logic                              rob_head_valid [0:CORE_RET_N-1],
    input  logic [CORE_ROB_N-1:0]             rob_is_call_native_q,
    input  logic [CORE_ROB_N-1:0]             rob_is_chimera_ret_q,
    input  logic                              rob_is_fetch_fault_mem [0:CORE_ROB_N-1],
    input  logic [CORE_OCC_W-1:0]             rob_occupied,
    input  logic [15:0]                       rob_omni_guard_tval_q [0:CORE_ROB_N-1],
    input  logic [CORE_ROB_N-1:0]             rob_omni_guard_uexit_q,
    input  logic                              rob_retire_ack [0:CORE_RET_N-1],
    input  logic [CORE_ROB_N-1:0]             rob_sec_op_fault_q,
    input  logic [2:0]                        rob_sec_pc_delta_q [0:CORE_ROB_N-1],
    input  logic [CORE_RGEN_W-1:0]            rob_slot_gen_q [0:CORE_ROB_N-1],
    input  logic [CORE_ROB_N-1:0]             rob_st_aq_q,
    input  logic [CORE_ROB_N-1:0]             rob_st_rl_q,
    input  logic [CORE_ROB_N-1:0]             rob_uop_ztso_q,
    input  logic [CORE_ROB_N-1:0]             rob_uv_any_fp80_bank_q,
    input  logic [CORE_ROB_N-1:0]             rob_uv_any_vs_bank_q,
    input  logic                              rst,
    input  logic                              ser_dev_out_q,
    input  logic                              ser_hold_valid_q,
    input  logic [7:0]                        spurious_wake_ctr,
    input  logic [CORE_SQ_CNT_W-1:0]          sq_auth_cnt,
    input  mosaic_uop_pkg::uop_id_t           sq_commit_id [0:CORE_RET_N-1],
    input  logic                              sq_commit_ok [0:CORE_RET_N-1],
    input  logic                              sq_commit_valid [0:CORE_RET_N-1],
    input  logic [CORE_SQ_CNT_W-1:0]          sq_count,
    input  logic [CORE_SQ_N*CORE_SQ_ENTRY_W-1:0] sq_entry_pay,
    input  logic                              sq_inflight,
    input  logic [4:0]                        st_cause0_c,
    input  logic                              st_chk_pmp_deny_c,
    input  logic                              st_chk_pmp_need_c,
    input  logic                              st_lane0_blocks_c,
    input  logic [4:0]                        st_r0_cause_q,
    input  logic                              st_r0_fault_q,
    input  logic [63:0]                       st_r0_htinst_q,
    input  logic [63:0]                       st_r0_htval_q,
    input  logic [63:0]                       st_r0_tval_q,
    input  logic                              st_want_cur_c,
    input  logic                              st_xl_fault_cur_c,
    input  logic                              st_xpg_p0_ok_q,
    input  logic [CORE_RGEN_W-1:0]            st_xpg_rgen_q,
    input  logic [CORE_IDX_W-1:0]             st_xpg_ridx_q,
    input  logic                              store0_pmp_deny_c,
    input  logic                              store0_xl_fault_c,
    input  logic                              store0_xl_fault_now,
    input  logic                              store2_cmp_valid,
    input  mosaic_uop_pkg::wb_event_t         store2_wb_ev,
    input  logic                              store2_wb_ready_int,
    input  logic                              store_cmp_valid,
    input  logic [CORE_XLEN-1:0]              store_pmp_trap_addr_c,
    input  logic                              store_pmp_trap_now,
    input  mosaic_uop_pkg::wb_event_t         store_wb_ev,
    input  logic                              store_wb_ready_int,
    input  logic                              uc_dc_imc_inflight_q,
    input  logic                              uc_l0_fast2_fire_c,
    input  logic                              uc_l0_fast_fire_c,
    input  logic [63:0]                       uc_l0_pa2_c,
    input  logic [63:0]                       uc_l0_pa_c,
    input  logic                              uexit_hw_en_c,
    input  logic                              uv_fs_dirty_w,
    input  logic                              uv_mir_wr_full_c,
    input  logic                              uv_mir_wr_nonempty_c,
    input  logic                              uv_rmw_live_c,
    input  logic                              uv_v31_wbq_hold_c,
    input  logic                              uv_wbq_nonempty_c,
    input  logic [63:0]                       v31_ft_fault_htinst_w,
    input  logic [63:0]                       v31_ft_fault_htval_w,
    input  logic [63:0]                       v31_ft_fault_pc_w,
    input  logic                              v31_ft_fault_tval_v_w,
    input  logic [63:0]                       v31_ft_fault_tval_w,
    input  logic                              v31_smt_head0_is_tb_w,
    input  logic [CORE_XLEN-1:0]              v31_ta_arch_pc_w,
    input  logic                              vec_at_head,
    input  logic                              vec_csr_illegal,
    input  logic                              vec_dc_inflight_q,
    input  logic                              vec_fp_commit,
    input  logic [4:0]                        vec_fp_commit_flags,
    input  logic [VEC_Q_CNT_W-1:0]            vec_q_cnt_r,
    input  logic [63:0]                       vec_trap_cause_q,
    input  logic                              vec_trap_take,
    input  logic [63:0]                       vec_trap_tval_q,
    input  logic                              vec_valid_q,
    input  mosaic_uop_pkg::wb_event_t         vec_wb_ev,
    input  logic                              vec_wb_want,
    input  logic                              vec_xl_req_valid_c,
    input  logic [31:0]                       wb_collision_ctr,
    input  logic [31:0]                       wb_drop_ctr,
    input  logic [31:0]                       wb_dup_ctr,
    input  logic [31:0]                       wb_stale_ctr,
    input  logic [31:0]                       wb_wake_ctr,
    input  logic [31:0]                       wb_wr_ctr,
    input  logic                              wcb_busy_c,
    input  logic                              wcb_fwd0_valid_q,
    input  logic                              wcb_fwd1_valid_q,
    input  logic                              wfi_halt,
    input  logic                              xlate_active_c,
    input  logic                              ztso_en_c,
    input  logic [CORE_IDX_W-1:0]             ztso_replay_rob_idx_i,
    input  logic                              ztso_replay_valid_i,
    input  logic                              ztso_track_full_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic                              br_inflight,
    output logic                              cache_fence_busy,
    output logic                              call_native_commit_fire_c,
    output logic [63:0]                       call_native_ret_pc_c,
    output logic [63:0]                       cfi_dmem_req_addr_c,
    output logic                              cfi_dmem_req_valid_c,
    output logic [63:0]                       cfi_dmem_req_wdata_c,
    output logic                              cfi_dmem_req_we_c,
    output logic                              cfi_elp_state_w,
    output logic [5:0]                        cfi_exc_cause_w,
    output logic                              cfi_exc_valid_w,
    output logic                              cfi_lpe_en_eff_c,
    output logic [1:0]                        cfi_mem_op_q,
    output logic [63:0]                       cfi_mem_pa_q,
    output logic [1:0]                        cfi_mem_pbmt_q,
    output logic                              cfi_pmp_need_c,
    output logic                              cfi_ss_bus_active_c,
    output logic [63:0]                       cfi_ssp_w,
    output logic                              cfi_xl_req_kind_w_c,
    output logic [63:0]                       cfi_xl_req_va_c,
    output logic                              cfi_xl_req_valid_c,
    output logic                              chimera_ret_commit_fire_c,
    output logic                              cluster_flush_pulse,
    output logic [4:0]                        cnt_hpm_i,
    output logic [31:0]                       commit_ctr,
    output logic                              core_can_trap,
    output logic [63:0]                       csr_hgatp_prev_q,
    output logic                              csr_mret_valid,
    output logic                              csr_sret_valid,
    output logic                              csr_trap_valid,
    output logic                              csr_v_prev_q,
    output logic [63:0]                       csr_vsatp_prev_q,
    output logic [1:0]                        cvm_omni_ext_ovl_prev_q,
    output logic [1:0]                        cvm_scfg_ext_ovl_prev_q,
    output logic [31:0]                       cycle_ctr,
    output logic                              dbuf_purge,
    output logic                              dcache_flush,
    output logic                              dcache_flush_complete_c,
    output logic                              dev_ser_busy,
    output logic                              fence_block_younger_c,
    output logic                              fence_like_q,
    output logic                              fence_pending,
    output logic                              fetch_redir_valid,
    output logic [4:0]                        fp_fflags_or,
    output logic                              fp_fs_dirty,
    output logic                              fp_load_state_off_c,
    output logic [CORE_RET_N-1:0]             fp_merge_valid,
    output logic                              fp_ret_wr_any_c,
    output logic                              fus_defuse_redir_c,
    output logic                              fus_defuse_st_arm_c,
    output logic                              fus_defuse_store_q,
    output logic                              g_pg16k_eff_c,
    output logic                              head_exc_trap,
    output logic                              hs_pg16k_eff_c,
    output logic                              icache_flush,
    output logic                              lsu_wb_ready,
    output logic                              mem_path_idle,
    output logic [31:0]                       o_c_alu_ctr [0:CORE_CLUSTERS-1],
    output logic [31:0]                       o_c_branch_ctr [0:CORE_CLUSTERS-1],
    output logic [31:0]                       o_c_count [0:CORE_CLUSTERS-1],
    output logic [CORE_UOP_ID_W-1:0]          o_c_grant_uop [0:CORE_CLUSTERS-1],
    output logic                              o_c_grant_valid [0:CORE_CLUSTERS-1],
    output logic [31:0]                       o_ckpt_ctr,
    output logic [31:0]                       o_commit_ctr,
    output logic                              o_csr_pmp_sel,
    output logic [31:0]                       o_csr_priv_change_ctr,
    output logic [31:0]                       o_csr_priv_illegal_ctr,
    output logic [31:0]                       o_csr_sret_ctr,
    output logic [31:0]                       o_csr_trap_s_ctr,
    output logic [31:0]                       o_cycle_ctr,
    output logic [31:0]                       o_dbg_alloc_ctr,
    output logic [31:0]                       o_dbg_alloc_lane_ctr [0:CORE_ALLOC_N-1],
    output logic [31:0]                       o_dbg_barrier_ctr,
    output logic [31:0]                       o_dbg_deliver_bits,
    output logic [CORE_XLEN-1:0]              o_dbg_deliver_pc,
    output logic                              o_dbg_deliver_valid,
    output logic [4:0]                        o_dbg_desc_rd [0:CORE_RET_N-1],
    output logic [31:0]                       o_dbg_disp_occ_sum,
    output logic [31:0]                       o_dbg_fetch_req_ctr,
    output logic [31:0]                       o_dbg_fetch_rsp_ctr,
    output logic [127:0]                      o_dbg_fetch_state,
    output logic [CORE_PRF_N-1:0]             o_dbg_gen_valid,
    output logic [31:0]                       o_dbg_group_ctr [0:CORE_ALLOC_N],
    output logic [31:0]                       o_dbg_group_offer_ctr,
    output logic                              o_dbg_head_complete,
    output logic [CORE_IDX_W-1:0]             o_dbg_head_index,
    output logic [CORE_XLEN-1:0]              o_dbg_head_pc,
    output logic                              o_dbg_head_valid,
    output logic [31:0]                       o_dbg_ins_ctr,
    output logic [31:0]                       o_dbg_insert_group_ctr,
    output logic [31:0]                       o_dbg_iq_occ_sum,
    output logic [31:0]                       o_dbg_iqueue_occ_sum,
    output logic [31:0]                       o_dbg_prefix_eligible_ctr,
    output logic [31:0]                       o_dbg_recover_ctr,
    output logic [CORE_REDIR_DBG_W-1:0]       o_dbg_redir_bundle,
    output logic [31:0]                       o_desc_live,
    output logic [31:0]                       o_exc_capture_ctr,
    output logic [31:0]                       o_exc_gen_mismatch_ctr,
    output logic [CORE_XLEN-1:0]              o_fetch_pc,
    output logic [CORE_TAG_W:0]               o_free_count,
    output logic [7:0]                        o_halt_cycles,
    output logic [63:0]                       o_hedeleg,
    output logic [63:0]                       o_hgatp,
    output logic [63:0]                       o_hideleg,
    output logic [63:0]                       o_hstatus,
    output logic [63:0]                       o_htval,
    output logic [CORE_XLEN-1:0]              o_irq_cause,
    output logic [7:0]                        o_irq_ctr,
    output logic                              o_irq_valid,
    output logic [31:0]                       o_journal_overflow_ctr,
    output logic [63:0]                       o_medeleg,
    output logic [63:0]                       o_mideleg,
    output logic [CORE_XLEN-1:0]              o_mret_target,
    output logic [31:0]                       o_muldiv_ctr,
    output logic                              o_pmp_data_locked,
    output logic                              o_pmp_data_matched,
    output logic [31:0]                       o_pmp_deny_ctr,
    output logic [31:0]                       o_pmp_fetch_deny_ctr,
    output logic                              o_pmp_fetch_locked,
    output logic                              o_pmp_fetch_matched,
    output logic [31:0]                       o_pmp_locked_ctr,
    output logic [31:0]                       o_pmp_query_ctr,
    output logic [31:0]                       o_pmp_store_deny_ctr,
    output logic [31:0]                       o_pmu_dcache_hit_ctr,
    output logic [31:0]                       o_pmu_dcache_miss_ctr,
    output logic [31:0]                       o_pmu_dcache_refill_ctr,
    output logic [31:0]                       o_pmu_dcache_txn_ctr,
    output logic [31:0]                       o_pmu_dcache_wb_ctr,
    output logic [31:0]                       o_pmu_icache_miss_ctr,
    output logic [31:0]                       o_pmu_uop_insert_ctr,
    output logic [31:0]                       o_pmu_uop_issue_ctr,
    output logic [31:0]                       o_pmu_uop_kill_ctr,
    output logic [1:0]                        o_priv,
    output logic [31:0]                       o_recovering_ctr,
    output logic [31:0]                       o_redirect_ctr,
    output logic [CORE_XLEN-1:0]              o_redirect_pc,
    output logic                              o_redirect_valid,
    output logic                              o_rename_boundary,
    output logic [31:0]                       o_rob_free,
    output logic [31:0]                       o_rob_occupied,
    output logic [63:0]                       o_satp,
    output logic [63:0]                       o_scause,
    output logic [63:0]                       o_sepc,
    output logic [7:0]                        o_spurious_wake_ctr,
    output logic [31:0]                       o_squash_acc_ctr,
    output logic [31:0]                       o_squash_not_committed_ctr,
    output logic [31:0]                       o_squash_underflow_ctr,
    output logic [CORE_XLEN-1:0]              o_sret_target,
    output logic                              o_sret_valid,
    output logic [63:0]                       o_sscratch,
    output logic [63:0]                       o_sstatus,
    output logic [63:0]                       o_stval,
    output logic [63:0]                       o_stvec,
    output logic [31:0]                       o_sys_exec_ctr,
    output logic [31:0]                       o_sys_redirect_ctr,
    output logic [CORE_XLEN-1:0]              o_trap_cause,
    output logic [CORE_XLEN-1:0]              o_trap_epc,
    output logic [31:0]                       o_trap_irq_ctr,
    output logic                              o_trap_is_irq,
    output logic [CORE_XLEN-1:0]              o_trap_target,
    output logic [CORE_XLEN-1:0]              o_trap_tval,
    output logic                              o_trap_valid,
    output logic                              o_v,
    output logic [63:0]                       o_vsatp,
    output logic [63:0]                       o_vsepc,
    output logic [63:0]                       o_vsstatus,
    output logic [63:0]                       o_vstvec,
    output logic [31:0]                       o_wb_collision_ctr,
    output logic [31:0]                       o_wb_drop_ctr,
    output logic [31:0]                       o_wb_dup_ctr,
    output logic [31:0]                       o_wb_stale_ctr,
    output logic [31:0]                       o_wb_wake_ctr,
    output logic [31:0]                       o_wb_wr_ctr,
    output logic                              o_wfi_halt,
    output logic [3:0]                        pair_ld_allow_lane_c,
    output logic                              pair_st_all_ready_c,
    output logic                              pair_st_drain_hit_c,
    output logic                              pair_st_head0_c,
    output logic [2:0]                        pair_st_nst_c,
    output logic                              pair_st_wait_alloc_c,
    output logic [CORE_CSR_W-1:0]             pay_csr_addr_vec [0:CORE_RET_N-1],
    output logic [CORE_XLEN-1:0]              pay_csr_value_vec [0:CORE_RET_N-1],
    output logic                              pay_csr_we_vec [0:CORE_RET_N-1],
    output logic [CORE_XLEN-1:0]              pay_exc_cause_vec [0:CORE_RET_N-1],
    output logic [CORE_XLEN-1:0]              pay_exc_tval_vec [0:CORE_RET_N-1],
    output logic [CORE_XLEN-1:0]              pay_store_addr_vec [0:CORE_RET_N-1],
    output logic [CORE_XLEN-1:0]              pay_store_data_vec [0:CORE_RET_N-1],
    output logic [CORE_SIZE_W-1:0]            pay_store_size_vec [0:CORE_RET_N-1],
    output logic                              pay_store_we_vec [0:CORE_RET_N-1],
    output logic [3:0]                        pg16k_cfg_c,
    output logic [3:0]                        pg16k_cfg_prev_q,
    output logic                              pg16k_eff_c,
    output logic                              pg16k_pmp_eff_c,
    output logic                              pg16k_split_en_c,
    output logic                              port3_taken_sys,
    output logic                              port3_taken_vec,
    output logic                              recovering,
    output logic [CORE_CLUSTERS-1:0][CORE_RGEN_W-1:0] redir_mux_gen_c,
    output logic [CORE_CLUSTERS-1:0][CORE_IDX_W-1:0] redir_mux_idx_c,
    output logic [CORE_CLUSTERS-1:0][CORE_XLEN-1:0] redir_mux_pc_c,
    output logic [CORE_CLUSTERS-1:0]          redir_mux_taken_c,
    output logic [CORE_CLUSTERS-1:0]          redir_mux_valid_c,
    output logic                              ren_ckpt_valid,
    output logic [CORE_IGEN_W-1:0]            ren_commit_gen [0:CORE_RET_N-1],
    output logic                              ren_commit_is_fp [0:CORE_RET_N-1],
    output logic [4:0]                        ren_commit_rd [0:CORE_RET_N-1],
    output logic [CORE_TAG_W-1:0]             ren_commit_tag [0:CORE_RET_N-1],
    output logic                              ren_commit_valid [0:CORE_RET_N-1],
    output logic                              ren_flush_restore,
    output logic                              ren_squash,
    output logic                              ret_req_gated [0:CORE_RET_N-1],
    output logic [CORE_IDX_W-1:0]             retire_clr_index [0:CORE_RET_N-1],
    output logic                              retire_clr_valid [0:CORE_RET_N-1],
    output logic [$clog2(CORE_RET_N+1)-1:0]   retire_count,
    output logic [$clog2(CORE_RET_N+1)-1:0]   retire_count_extra,
    output logic                              retire_pay_is_fp [0:CORE_RET_N-1],
    output logic [CORE_RET_ID_W-1:0]          retire_rob_id [0:CORE_RET_N-1],
    output logic                              retire_sys_trap,
    output logic [CORE_RGEN_W-1:0]            rh_gen_v [0:PAIR_ST_MAX-1],
    output logic [CORE_IDX_W-1:0]             rh_idx_v [0:PAIR_ST_MAX-1],
    output logic [CORE_IGEN_W-1:0]            rob_dst2_gen_q [0:CORE_ROB_N-1],
    output logic [4:0]                        rob_dst2_rd_q [0:CORE_ROB_N-1],
    output logic [CORE_TAG_W-1:0]             rob_dst2_tag_q [0:CORE_ROB_N-1],
    output logic [CORE_ROB_N-1:0]             rob_dst2_v_q,
    output logic                              rob_flush_pulse,
    output logic [CORE_ROB_N-1:0]             rob_fus_flag_q,
    output logic [2:0]                        rob_fus_len0_q [0:CORE_ROB_N-1],
    output logic [CORE_XLEN-1:0]              rob_head0_true_pc_c,
    output logic                              rob_head_replay_c,
    output logic [CORE_XLEN-1:0]              sq_pay0_addr,
    output logic [CORE_MEM_ID_W-1:0]          sq_pay0_id,
    output logic                              sq_pay0_ready,
    output logic [CORE_SIZE_W-1:0]            sq_pay0_size,
    output logic [CORE_XLEN-1:0]              sq_pay1_addr,
    output logic [CORE_MEM_ID_W-1:0]          sq_pay1_id,
    output logic [CORE_SIZE_W-1:0]            sq_pay1_size,
    output logic [3:0]                        st_chk_bytes_c,
    output logic                              st_chk_cross_c,
    output logic                              st_chk_en_c,
    output logic [3:0]                        st_chk_hi_bytes_c,
    output logic [1:0]                        st_chk_lane_c,
    output logic [3:0]                        st_chk_lo_bytes_c,
    output logic [2:0]                        st_chk_size_c,
    output logic [63:0]                       st_chk_va0_c,
    output logic [63:0]                       st_chk_va1_c,
    output logic                              st_chk_xl_en_c,
    output logic                              st_cur_pass_c,
    output logic                              st_xpg_match_c,
    output logic [11:0]                       sys_csr_addr_q,
    output mosaic_pkg::csr_op_e               sys_csr_op_q,
    output logic                              sys_csr_reads_q,
    output logic                              sys_csr_writes_q,
    output logic                              sys_exc,
    output logic                              sys_exec,
    output logic                              sys_fence_i_q,
    output logic                              sys_fence_q,
    output logic                              sys_head,
    output logic                              sys_hfence_gvma_q,
    output logic                              sys_hfence_vvma_q,
    output logic                              sys_ins_ready_int,
    output logic                              sys_mret_q,
    output logic                              sys_priv_wr_q,
    output logic                              sys_redir_act_now,
    output logic [CORE_XLEN-1:0]              sys_redir_pc,
    output logic                              sys_redir_req_valid,
    output logic                              sys_sfence_has_asid_q,
    output logic                              sys_sfence_has_va_q,
    output logic                              sys_sfence_inval_ir_q,
    output logic                              sys_sfence_vma_q,
    output logic                              sys_sfence_w_inval_q,
    output logic                              sys_sinval_vma_q,
    output logic [CORE_XLEN-1:0]              sys_src1_q,
    output logic [CORE_XLEN-1:0]              sys_src2_q,
    output logic                              sys_sret_q,
    output logic                              sys_wb_valid,
    output logic                              sys_wfi_q,
    output logic                              tlb_hfence_gvma_valid,
    output logic                              tlb_hfence_vvma_valid,
    output logic                              tlb_satp_write,
    output logic [15:0]                       tlb_sfence_asid,
    output logic [63:0]                       tlb_sfence_va,
    output logic                              tlb_sfence_valid,
    output logic [63:0]                       trap_cause,
    output logic                              trap_decision,
    output logic [63:0]                       trap_epc,
    output logic                              trap_gva,
    output logic [63:0]                       trap_htinst,
    output logic [63:0]                       trap_htval,
    output logic                              trap_is_irq,
    output logic [63:0]                       trap_tval,
    output logic                              uexit_commit_fire_c,
    output logic [63:0]                       uexit_info_c,
    output logic [63:0]                       uexit_pc_c,
    output logic                              v31_smt_tb_fault_contain_c,
    output logic                              vec_wb_valid,
    output logic                              vs_pg16k_eff_c,
    output mosaic_uop_pkg::wb_event_t         wb3_ev,
    output logic                              wb3_valid,
    output logic                              wfi_inflight_q,
    output logic                              ztso_any_active_c,
    output logic                              ztso_replay_pend_q,
    output logic                              ztso_track_almost_full_eff_c,
    output logic                              ztso_track_full_eff_c
);
  /* verilator lint_off UNUSEDPARAM */
  /* verilator lint_off PINCONNECTEMPTY */

  // Private internal signals moved from mosaic_core
  /* verilator lint_off UNUSEDSIGNAL */
  logic                              alloc_is_branch_macro;
  logic [31:0]                       barrier_ctr;
  logic                              call_native_head0_fire_c;
  logic                              call_native_head0_raw_c;
  logic                              call_native_hw_ok_c;
  logic                              call_ret_head0_raw_c;
  logic [63:0]                       call_ret_target_pc_c;
  logic                              call_ret_trap_now_c;
  logic                              cfi_dcache_flush_req_c;
  logic                              cfi_lpad_trap_now_c;
  logic                              cfi_saved_pelp_w;
  logic [63:0]                       cfi_ss_amoswap_rdata_w;
  logic [63:0]                       cfi_ss_rdp_data_w;
  logic                              cfi_sse_en_eff_c;
  logic                              chimera_ret_head0_fire_c;
  logic                              chimera_ret_head0_raw_c;
  logic                              chimera_ret_hw_ok_c;
  logic [31:0]                       ckpt_ctr;
  logic [63:0]                       csr_hptw_cfg_prev_q;
  logic [1:0]                        csr_hptw_guest_fmt_prev_q;
  logic [63:0]                       csr_hptw_la_pwc_prev_q;
  logic [63:0]                       csr_hptw_ttbr1_prev_q;
  logic                              exc_capture;
  logic [31:0]                       exc_capture_ctr;
  logic [63:0]                       exc_cause_head;
  logic [63:0]                       exc_cause_q;
  logic [63:0]                       exc_cause_win;
  logic [CORE_RGEN_W-1:0]            exc_gen_match;
  logic [31:0]                       exc_gen_mismatch_ctr;
  logic                              exc_pend_q;
  logic [CORE_RGEN_W-1:0]            exc_rob_gen_q;
  logic [CORE_IDX_W-1:0]             exc_rob_idx_q;
  logic [63:0]                       exc_tval_head;
  logic [63:0]                       exc_tval_q;
  logic [63:0]                       exc_tval_win;
  logic                              fence_mem_ok;
  logic [31:0]                       fetch_req_ctr;
  logic [31:0]                       fetch_rsp_ctr;
  logic [4:0]                        fp_merge_flags;
  logic [31:0]                       iq_occ_sum;
  logic [31:0]                       iqueue_occ_sum;
  logic [63:0]                       irq_pending_all;
  logic [31:0]                       journal_ovf_ctr;
  logic                              o_cfi_elp_o;
  logic [63:0]                       o_cfi_ssp_o;
  logic                              pair_ld_all_ready_c;
  logic [1:0]                        pair_ld_end_c;
  logic                              pair_ld_head0_c;
  logic                              pair_ld_hold0_c;
  logic                              pair_ld_trap_fp_off_c;
  logic [1:0]                        pair_ld_trap_lane_c;
  logic                              pair_ld_trap_now_c;
  logic [1:0]                        pair_st_end_c;
  logic                              pair_st_has_alu_wb_c;
  logic                              pair_st_hold0_c;
  logic                              pair_st_trap_now_c;
  logic                              pair_st_wb_fp_off_c;
  logic                              pair_st_wb_trap_c;
  logic [31:0]                       pmp_store_deny_ctr;
  logic [31:0]                       pmu_dcache_hit_ctr;
  logic [31:0]                       pmu_dcache_miss_ctr;
  logic [31:0]                       pmu_dcache_refill_ctr;
  logic [31:0]                       pmu_dcache_wb_ctr;
  logic [31:0]                       pmu_icache_miss_ctr;
  logic [31:0]                       recover_ctr;
  logic [31:0]                       recovering_ctr;
  logic [31:0]                       redirect_ctr;
  logic                              redirect_delay_q;
  logic [CORE_XLEN-1:0]              rh_cause_v [0:PAIR_ST_MAX-1];
  logic [3:0]                        rh_exc_v;
  logic [3:0]                        rh_fp_off_v;
  logic [3:0]                        rh_is_load_v;
  logic [3:0]                        rh_is_spec_v;
  logic [3:0]                        rh_is_store_v;
  logic [3:0]                        rh_ready_v;
  logic [CORE_MEM_ID_W-1:0]          rh_sqid_v [0:PAIR_ST_MAX-1];
  logic [CORE_XLEN-1:0]              rh_tval_v [0:PAIR_ST_MAX-1];
  logic [3:0]                        rh_valid_v;
  logic [CORE_ROB_N-1:0]             rob_fus_can_trap_q;
  logic [CORE_XLEN-1:0]              sq_pay0_data;
  logic                              sq_pay0_valid;
  logic [CORE_XLEN-1:0]              sq_pay1_data;
  logic                              sq_pay1_ready;
  logic [CORE_XLEN-1:0]              sq_pay_addr_vec [0:PAIR_ST_MAX-1];
  logic [CORE_XLEN-1:0]              sq_pay_data_vec [0:PAIR_ST_MAX-1];
  logic [CORE_MEM_ID_W-1:0]          sq_pay_id_vec [0:PAIR_ST_MAX-1];
  logic [3:0]                        sq_pay_ready_vec;
  logic [CORE_SIZE_W-1:0]            sq_pay_size_vec [0:PAIR_ST_MAX-1];
  logic [31:0]                       squash_acc_ctr;
  logic [31:0]                       squash_nc_ctr;
  logic [31:0]                       squash_under_ctr;
  logic                              st_cur_fp_off_c;
  logic                              st_cur_rob_exc_c;
  logic                              st_xpg_hold0_c;
  logic [CORE_IGEN_W-1:0]            sys_dst_gen_q;
  logic [CORE_TAG_W-1:0]             sys_dst_tag_q;
  logic                              sys_dst_x0_q;
  logic                              sys_ebreak_q;
  logic                              sys_ecall_q;
  logic [63:0]                       sys_exc_cause;
  logic [31:0]                       sys_exec_ctr;
  logic [4:0]                        sys_fetch_cause_q;
  logic                              sys_fetch_fault_q;
  logic [CORE_RGEN_W-1:0]            sys_gen_q;
  logic [CORE_IDX_W-1:0]             sys_index_q;
  logic [31:0]                       sys_redirect_ctr;
  logic                              sys_redirect_delay_q;
  logic [63:0]                       sys_trap_cause_q;
  logic [2:0]                        sys_trap_epc_delta_q;
  logic [63:0]                       sys_trap_htinst_q;
  logic [63:0]                       sys_trap_htval_q;
  logic                              sys_trap_now;
  logic                              sys_trap_q;
  logic                              sys_trap_take;
  logic [63:0]                       sys_trap_tval_q;
  logic [CORE_UOP_W-1:0]             sys_uop_q;
  logic                              sys_valid_q;
  mosaic_uop_pkg::wb_event_t         sys_wb_ev;
  logic                              sys_wb_pending_q;
  logic                              sys_wb_want;
  logic [63:0]                       trap_epc_irq;
  logic [63:0]                       trap_epc_sync;
  logic [31:0]                       trap_irq_ctr;
  logic                              trap_irq_prev;
  logic                              trap_is_guest_page;
  logic                              uexit_fallback_trap_now_c;
  logic                              uexit_head0_fire_c;
  logic                              uexit_head0_raw_c;
  logic [4:0]                        vec_fp_merge_flags;
  logic                              vs_state_off_c;
  logic [CORE_IDX_W-1:0]             wfi_rob_idx_q;
  logic [31:0]                       ztso_int_replay_ctr_w;
  logic [15:0]                       ztso_int_replay_lq_w;
  logic [CORE_IDX_W-1:0]             ztso_int_replay_rob_w;
  logic                              ztso_int_replay_v_w;
  logic                              ztso_int_snoop_busy_w;
  logic [CORE_IDX_W-1:0]             ztso_replay_eff_rob_c;
  logic                              ztso_replay_eff_v_c;
  logic [CORE_IDX_W-1:0]             ztso_replay_in_rob_c;
  logic                              ztso_replay_in_v_c;
  logic                              ztso_replay_redir_c;
  logic [CORE_IDX_W-1:0]             ztso_replay_rob_q;
  /* verilator lint_on UNUSEDSIGNAL */


  // The pending set the retire-boundary predicate watches: the interrupt unit's
  // mip view plus the hypervisor pending view. hip is not part of mip, so a
  // pending VS-level source must therefore be included in the all-younger
  // boundary hold even when mip itself is clear.
  assign irq_pending_all = irq_mip | csr_hip;

  // ==========================================================================
  // 10b. The system unit and the trap controller
  // ==========================================================================
  //
  // A CSR instruction cannot be executed by an execution unit and cannot produce
  // its result speculatively:
  //
  //   * its *read* must return the CSR state left by every older instruction, so
  //     it cannot run before those have retired;
  //   * its *write* must not be visible until the instruction itself retires, so
  //     it cannot run before that either.
  //
  // The machine therefore resolves a system macro at the ROB head, in the same
  // cycle the entry would be retiring, and the completion it produces is the
  // ordinary writeback completion: the CSR read value goes to the destination
  // through the register file and the wakeup network, the ROB entry is marked
  // done, and the write port is strobed on the same edge. Because the head is the
  // oldest unretired instruction, "at the head" *is* "after every older
  // instruction has committed", which is exactly the ordering both rules need.
  // Nothing younger has to be held: a younger consumer simply waits for the
  // wakeup of the destination tag it already named.
  //
  // The same unit resolves the three system instructions that are not CSR
  // accesses: ECALL, EBREAK and MRET. ECALL and EBREAK (and an illegal CSR
  // access) are delivered as an *exception completion* -- the writeback event
  // carries `exc.valid`, so the ROB marks the entry exceptional through the same
  // port every other fault uses, and the trap controller below then has exactly
  // one synchronous source to look at.
  //
  // One macro at a time is staged, because only one entry can be the head. The
  // staging entry is filled by dispatch in the same cycle the macro is allocated
  // (dispatch holds the macro until the entry is free, so allocation order stays
  // program order) and cleared by a redirect, whose flush discards everything at
  // and above the head.

  assign sys_head = sys_valid_q && rob_head_valid[0] &&
                    (rob_head_index[0] == sys_index_q) && (rob_head_gen[0] == sys_gen_q);
  // The staging entry is free unless a macro is staged in it; that is what
  // keeps one entry enough, because dispatch holds the macro until it can be
  // taken.
  // A vector macro is admitted here; the lane broker's stop-admit holds new
  // admission while a quota change is draining (I-059). A macro already staged
  // is not affected -- it is the work the drain is waiting for -- so this gate
  // can never deadlock against the drain.
  assign sys_ins_ready_int = CORE_VEC_VIQ
                             ? (disp_sys_is_vec
                                ? (!sys_valid_q && !lane_stop_admit &&
                                   (vec_q_cnt_r < VEC_Q_CNT_W'(VEC_Q_DEPTH)))
                                : (!sys_valid_q && !vec_valid_q && !lane_stop_admit))
                             : (!sys_valid_q && !vec_valid_q && !lane_stop_admit);

  // --------------------------------------------------------------------------
  // The fence rule (I-037)
  // --------------------------------------------------------------------------
  // A FENCE or FENCE.I is resolved here, at the ROB head, exactly as a CSR
  // access is -- but its completion is not "the head is reached". The rule this
  // profile ships is the conservative one the work package asks for:
  //
  //   A fence is complete only when the memory path it orders is *idle*: the
  //   store queue holds nothing, the load queue holds nothing, and the memory
  //   endpoint has no transaction outstanding (no accepted request in flight
  //   and no response still held for a consumer).
  //
  //   While a fence is staged, no *younger* memory macro may be handed to a
  //   queue: the memory insert port is refused, so a load or store younger than
  //   the fence cannot allocate until the fence has retired. Younger non-memory
  //   work still allocates and executes; it simply cannot retire past the fence,
  //   because the fence owns the ROB head.
  //
  // Why each conjunction is there, and what is deliberately *not* drained, is
  // argued in results/reports/I-037-fence.md. In one line: the store queue and
  // the endpoint are the two structures through which a younger access could
  // otherwise overtake a store this fence must order; the load queue is drained
  // with them because the load queue is where a *prior* access could still be
  // outstanding, and this profile chose the strong reading ("every older access
  // has completed") over the minimum RVWMO obligation.
  //
  // `fence_like_q` is the staged class; `fence_pending` is the same thing named
  // for the block, and both clear when the macro retires or a redirect discards
  // it (the staging entry's own lifetime).
  // Wave 22: Zicfiss ROB-head system op decoders (csr_op == CSR_NONE, tag 0xF01..0xF04)
  logic sys_is_plain_sys_c;
  logic sys_cfi_sspush_c, sys_cfi_sspopchk_c, sys_cfi_ssrdp_c, sys_cfi_ssamoswap_c;
  logic sys_cfi_bus_op_c;
  assign sys_is_plain_sys_c = sys_valid_q && (sys_csr_op_q == mosaic_pkg::CSR_NONE) &&
                              !sys_ecall_q && !sys_ebreak_q && !sys_mret_q && !sys_sret_q &&
                              !sys_wfi_q && !sys_fetch_fault_q && !sys_fence_q &&
                              !sys_fence_i_q && !sys_sfence_vma_q && !sys_sinval_vma_q &&
                              !sys_sfence_w_inval_q && !sys_sfence_inval_ir_q &&
                              !sys_hfence_vvma_q && !sys_hfence_gvma_q;
  assign sys_cfi_sspush_c    = ENABLE_W22_CSRS && sys_is_plain_sys_c && (sys_csr_addr_q == 12'hF01);
  assign sys_cfi_sspopchk_c  = ENABLE_W22_CSRS && sys_is_plain_sys_c && (sys_csr_addr_q == 12'hF02);
  assign sys_cfi_ssrdp_c     = ENABLE_W22_CSRS && sys_is_plain_sys_c && (sys_csr_addr_q == 12'hF03);
  assign sys_cfi_ssamoswap_c = ENABLE_W22_CSRS && sys_is_plain_sys_c && (sys_csr_addr_q == 12'hF04);
  assign sys_cfi_bus_op_c    = cfi_sse_en_eff_c &&
                               (sys_cfi_sspush_c || sys_cfi_sspopchk_c || sys_cfi_ssamoswap_c);

  assign fence_like_q = sys_valid_q && (sys_fence_q || sys_fence_i_q ||
                                        sys_sfence_vma_q || sys_sinval_vma_q ||
                                        sys_hfence_vvma_q || sys_hfence_gvma_q ||
                                        sys_cfi_bus_op_c);
  assign fence_pending = fence_like_q;

  // The device serializer is part of the memory path for this rule (I-038): a
  // device transaction that has been classified and taken into the serializer's
  // register is an access in flight even before the endpoint has accepted it, so
  // a fence that ignored it could retire with an MMIO access still owed. The
  // conjunction below therefore uses the serializer's busy too, and
  // `o_mem_lsu_busy` reports the whole path.
  assign dev_ser_busy = ser_hold_valid_q || ser_dev_out_q;
  assign mem_path_idle = (sq_count == '0) && (lq_count == '0) &&
                         !sq_inflight && !ep_busy && !dev_ser_busy && !cvm_smc_busy_w &&
                         (!CORE_WCB_ACT_EN || (!wcb_busy_c && !wcb_fwd0_valid_q && !wcb_fwd1_valid_q)) &&
                         (!CORE_L1D_NB_EN ||
                          (!nb_ld_any_valid_c && !uc_dc_imc_inflight_q && !l8_inflight_busy_w &&
                           !vec_dc_inflight_q && !l1d_pf_inflight_c &&
                           (dmem_ep_inflight_q == 7'd0)));

`ifdef MOSAIC_CORE_MUTANT_FENCE_EARLY
  // NEGATIVE CONTROL: the fence does not wait for the memory path. It is
  // "complete" as soon as it reaches the ROB head, so it can retire with an
  // older store still queued -- CASE=fence.code_and_data_order's
  // "the store queue is empty at every fence retirement" check names it, and
  // the data-ordering program reads a device register one access too early.
  assign fence_mem_ok = 1'b1;
`else
  // A write to mstatus is in the same class as a fence for the memory path, and
  // for a reason that is about *this* profile: mstatus.MPRV and MPP select the
  // effective privilege of loads and stores, and a CSR write does not redirect.
  // The write is resolved at the ROB head, so an access younger than it would
  // otherwise be checked against a privilege the instruction that made it did
  // not execute under. Draining the memory path before the write executes, and
  // refusing younger memory macros while it is staged (below), is what makes the
  // sampled value the architectural one.
  assign fence_mem_ok = (!fence_like_q && !sys_priv_wr_q) ||
                        (mem_path_idle && (!HIER_MMU_V31_EN || !mmu_v31_inv_busy));
`endif

`ifdef MOSAIC_CORE_MUTANT_FENCE_ACCESS_PAST
  // NEGATIVE CONTROL: younger *loads* are not blocked while a fence is staged
  // (younger stores still are: a younger store in the queue would make the
  // fence's own "store queue empty" drain rule unsatisfiable, so the mutation
  // would deadlock rather than let an access past). The younger load allocates
  // and issues while the older store is still queued, reads the device before
  // the publish, and the data-ordering program publishes a wrong difference.
  logic fence_block_younger_c;
  assign fence_block_younger_c = fence_pending && disp_mem_is_store;
`else
  assign fence_block_younger_c = fence_pending || sys_priv_wr_q;
`endif

  // The one thing that makes a system macro trap rather than complete. `csr_illegal`
  // is "the address is not implemented"; `csr_wr_illegal` is "this write is not
  // legal for that address" (a read-only CSR, or one the profile does not
  // implement), and it is evaluated on the *intended* write, so it does not
  // depend on the completion being accepted.
  logic csr_access_illegal;

  assign csr_access_illegal = (sys_csr_op_q != mosaic_pkg::CSR_NONE) &&
                              (csr_is_vec ? vec_csr_illegal
                               : (csr_is_fe_pol ? fe_pol_csr_illegal
                                  : (csr_illegal ||
                                     (sys_csr_writes_q && csr_wr_illegal))));

  // SFENCE.VMA's own legality (I-046). The spec makes it an illegal instruction
  // in U-mode, and in S-mode when mstatus.TVM is set ("attempts to ... execute
  // SFENCE.VMA ... while executing in S-mode will raise an illegal instruction
  // exception"). It is available in M-mode. The TVM bit is mstatus[20], the same
  // bit the CSR file reads for the satp-access rule.
  //
  // SINVAL.VMA is covered by the same rule: "SINVAL.VMA ... require[s] the same
  // permissions and raise[s] the same exceptions as SFENCE.VMA ...
  // an attempt to execute any of these instructions in U-mode always raises an
  // illegal-instruction exception" and "an attempt to execute SINVAL.VMA ...
  // in S-mode ... when mstatus.TVM=1 also raises an illegal-instruction
  // exception" (svinval.adoc, norm:Svinval_illegal_instruction_u_mode /
  // norm:Svinval_illegal_instruction_tvm). The core applies this predicate to
  // both classes, which is why `csr_sfence_illegal` is named for the pair and
  // not only for SFENCE.VMA.
  logic csr_sfence_illegal;
`ifdef MOSAIC_CORE_MUTANT_SVINVAL_U_LEGAL
  // NEGATIVE CONTROL: the U-mode refusal is removed for every Svinval
  // instruction, so a U-mode attempt executes instead of raising an illegal
  // instruction. The TVM rule is left intact: only the U-mode half is the
  // defect. The case's U-mode phase names it.
  assign csr_sfence_illegal = !csr_v && (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_S) &&
                              (o_csr_mstatus[20] == 1'b1);
`else
  assign csr_sfence_illegal = !csr_v &&
                              ((csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_U) ||
                               ((csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_S) &&
                                (o_csr_mstatus[20] == 1'b1)));
`endif

  // SFENCE.W.INVAL / SFENCE.INVAL.IR are *not* covered by TVM: "SFENCE.W.INVAL
  // and SFENCE.INVAL.IR are unaffected by the mstatus.TVM and hstatus.VTVM
  // fields and hence are always permitted in S-mode and VS-mode"
  // (norm:Svinval_sfence_w_inval_inval_s_vs_mode). Only U-mode refuses them
  // (norm:Svinval_sfence_w_inval_inval_u_mode). The note explains why: they have
  // no visible side effects, so trapping SINVAL.VMA is sufficient for emulation.
  logic csr_svinval_pair_illegal;
`ifdef MOSAIC_CORE_MUTANT_SVINVAL_U_LEGAL
  assign csr_svinval_pair_illegal = 1'b0;
`else
  assign csr_svinval_pair_illegal = (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_U);
`endif

  // The satp-write pulse is derived from the committed register itself rather
  // than from the write's address, because `satp` and its address constant
  // exist only in a profile with S-mode: a change of the committed value is
  // exactly "an instruction wrote satp and the write was not canonicalised
  // away", and it needs no profile-specific name here.
  logic [63:0] csr_satp_prev_q;
  assign hs_pg16k_eff_c   = ENABLE_PG16K && (pg16k_en_i || csr_hs_pg16k_en);
  assign vs_pg16k_eff_c   = ENABLE_PG16K && (pg16k_en_i || csr_vs_pg16k_en);
  assign g_pg16k_eff_c    = ENABLE_PG16K && (pg16k_en_i || csr_g_pg16k_en);
  assign pg16k_split_en_c = ENABLE_PG16K && !pg16k_en_i && csr_pg16k_split_en;
  assign pg16k_eff_c      = hs_pg16k_eff_c;
  assign pg16k_pmp_eff_c  = pg16k_split_en_c
                            ? (hs_pg16k_eff_c && vs_pg16k_eff_c && g_pg16k_eff_c)
                            : pg16k_eff_c;
  assign pg16k_cfg_c      = {pg16k_split_en_c, g_pg16k_eff_c, vs_pg16k_eff_c, hs_pg16k_eff_c};
  always_ff @(posedge clk) begin
    if (rst) begin
      csr_satp_prev_q   <= 64'd0;
      csr_vsatp_prev_q  <= 64'd0;
      csr_hgatp_prev_q  <= 64'd0;
      csr_v_prev_q              <= 1'b0;
      pg16k_cfg_prev_q          <= 4'd0;
      csr_hptw_guest_fmt_prev_q <= 2'b00;
      csr_hptw_cfg_prev_q       <= 64'd0;
      csr_hptw_ttbr1_prev_q     <= 64'd0;
      csr_hptw_la_pwc_prev_q    <= 64'd0;
      cvm_scfg_ext_ovl_prev_q   <= 2'b00;
      cvm_omni_ext_ovl_prev_q   <= 2'b00;
    end else begin
      csr_satp_prev_q           <= csr_satp;
      csr_vsatp_prev_q          <= csr_vsatp;
      csr_hgatp_prev_q          <= csr_hgatp;
      csr_v_prev_q              <= csr_v;
      pg16k_cfg_prev_q          <= pg16k_cfg_c;
      csr_hptw_guest_fmt_prev_q <= csr_hptw_guest_fmt;
      csr_hptw_cfg_prev_q       <= csr_hptw_cfg;
      csr_hptw_ttbr1_prev_q     <= csr_hptw_ttbr1;
      csr_hptw_la_pwc_prev_q    <= csr_hptw_la_pwc;
      cvm_scfg_ext_ovl_prev_q   <= csr_scfg_chimera[13:12];
      cvm_omni_ext_ovl_prev_q   <= cvm_active_omni_cfg_w[24:23];
    end
  end


  // The invalidate pulse (I-046) and its Svinval extension (I-092 M44).
  // SINVAL.VMA drives the *same* wire SFENCE.VMA does, with the same
  // rs1/rs2 semantics, and that wire is connected to both `mosaic_tlb`
  // instances in this module (`u_tlb` for data and `u_itlb` for instruction
  // fetch) -- so one SINVAL.VMA invalidates exactly what one SFENCE.VMA with the
  // same operands would, on both caches. This is norm:Svinval_sinval_vma_
  // invalidates_same_as_sfence_vma.
  //
  // The ordering guarantee this machine makes is the spec's "simpler
  // implementation" (svinval.adoc, NOTE): SINVAL.VMA is performed at its own
  // point in program order, exactly like SFENCE.VMA. It is therefore never
  // skipped and never reordered, whether or not it sits between SFENCE.W.INVAL
  // and SFENCE.INVAL.IR. That is stronger than the extension requires -- inside
  // the window the extension *permits* skipping or reordering, but does not
  // require it, so performing the invalidation is always conforming. Outside
  // the window the invalidation is mandatory, and the two mutants below are the
  // controls for dropping it.
`ifdef MOSAIC_CORE_MUTANT_SVINVAL_NOOP
  // NEGATIVE CONTROL: SINVAL.VMA performs no invalidation at all -- it retires
  // as a pure no-op. The case's window-equivalence phase names it (the bracketed
  // SFENCE.W.INVAL/SINVAL.VMA/SFENCE.INVAL.IR sequence no longer has an
  // SFENCE.VMA's effect).
  assign tlb_sfence_valid      = sys_wb_valid && sys_sfence_vma_q && !sys_exc;
  assign tlb_hfence_vvma_valid = 1'b0;
`elsif MOSAIC_CORE_MUTANT_SVINVAL_WINDOW_ONLY
  // NEGATIVE CONTROL: the invalidate pulse is gated on a window flag that only
  // SFENCE.W.INVAL sets and only SFENCE.INVAL.IR clears, so a SINVAL.VMA that
  // is *not* bracketed by the window is skipped. That is exactly the ordering
  // the extension forbids outside the window, and the case's outside-window
  // phase names it. (A bracketed SINVAL.VMA still works, which is what
  // distinguishes this control from SVINVAL_NOOP.)
  logic svinval_window_q;
  always_ff @(posedge clk) begin
    if (rst) svinval_window_q <= 1'b0;
    else if (sys_wb_valid && !sys_exc) begin
      if (sys_sfence_w_inval_q)      svinval_window_q <= 1'b1;
      else if (sys_sfence_inval_ir_q) svinval_window_q <= 1'b0;
    end
  end
  assign tlb_sfence_valid = sys_wb_valid && !csr_v &&
                            (sys_sfence_vma_q ||
                             (sys_sinval_vma_q && svinval_window_q)) && !sys_exc;
  assign tlb_hfence_vvma_valid = sys_wb_valid &&
                                 (sys_hfence_vvma_q ||
                                  (csr_v && (sys_sfence_vma_q ||
                                             (sys_sinval_vma_q && svinval_window_q)))) && !sys_exc;
`else
  assign tlb_sfence_valid = sys_wb_valid && !csr_v &&
                            (sys_sfence_vma_q || sys_sinval_vma_q) && !sys_exc;
  assign tlb_hfence_vvma_valid = sys_wb_valid &&
                                 (sys_hfence_vvma_q ||
                                  (csr_v && (sys_sfence_vma_q || sys_sinval_vma_q))) && !sys_exc;
`endif
  assign tlb_hfence_gvma_valid = sys_wb_valid && sys_hfence_gvma_q && !sys_exc;
  // Only treat `csr_satp` changes at stable V==0 as real SATP writes; V=0<->V=1
  // trap/MRET/SRET transitions switch `o_satp_o` between satp_q and vsatp_q and
  // MUST NOT flush the 64-entry V-tagged TLB!
  assign tlb_satp_write   = ((!csr_v && !csr_v_prev_q) && (csr_satp != csr_satp_prev_q)) ||
                            (pg16k_cfg_c != pg16k_cfg_prev_q) ||
                            (csr_hptw_guest_fmt != csr_hptw_guest_fmt_prev_q) ||
                            (csr_hptw_cfg != csr_hptw_cfg_prev_q) ||
                            (csr_hptw_ttbr1 != csr_hptw_ttbr1_prev_q) ||
                            (csr_hptw_la_pwc != csr_hptw_la_pwc_prev_q);
  assign tlb_sfence_va    = sys_src1_q;
  assign tlb_sfence_asid  = sys_src2_q[15:0];

  // Wave 22: `ssys_intercept` (`0x5C4`) precise `cause=22` (`EXC_VIRTUAL_INSN`) trigger
  // Armed when `csr_ssys_intercept != 0` and either below M-mode or guest `mode_key != 0`.
  logic w22_sys_intercept_hit_c;
  assign w22_sys_intercept_hit_c =
      ENABLE_W22_CSRS && (csr_ssys_intercept != 64'd0) &&
      ((csr_priv != mosaic_csr_pkg::MOSAIC_PRIV_M) || (csr_scfg_chimera[10:3] != 8'd0)) &&
      ((csr_ssys_intercept[0] && sys_ecall_q) ||
       (csr_ssys_intercept[1] && sys_ebreak_q) ||
       (csr_ssys_intercept[2] && sys_wfi_q) ||
       (csr_ssys_intercept[3] && sys_sfence_vma_q) ||
       (csr_ssys_intercept[4] && sys_fence_i_q) ||
       (csr_ssys_intercept[5] && sys_sret_q) ||
       (csr_ssys_intercept[6] && (sys_csr_op_q != mosaic_pkg::CSR_NONE) &&
        (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_U) && (sys_csr_addr_q[11:4] != 8'h5C)));

  // Wave 22: Zicfilp / Zicfiss (`mosaic_cfi_unit`) state, bus bridge & trap wiring
  assign cfi_lpe_en_eff_c = ENABLE_W22_CSRS &&
      ((csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_M) ? csr_mseccfg[10]
     : (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_S) ? (csr_v ? (csr_menvcfg[2] && csr_henvcfg[2])
                                                            : csr_menvcfg[2])
                                                   : csr_senvcfg[2]);
  assign cfi_sse_en_eff_c = ENABLE_W22_CSRS &&
      ((csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_M) ? csr_menvcfg[3]
     : (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_S) ? (csr_v ? (csr_menvcfg[3] && csr_henvcfg[3])
                                                            : csr_menvcfg[3])
                                                   : csr_senvcfg[3]);

  logic [63:0] arch_x7_q;
  logic        cfi_mret_tgt_lpe_c, cfi_sret_hs_tgt_lpe_c, cfi_sret_vs_tgt_lpe_c;
  logic        cfi_ret_pelp_c;
  logic [CORE_RET_N-1:0] head_is_ind_jalr_c;
  logic [CORE_RET_N-1:0] head_prefix_ind_jalr_c;
  logic        head0_is_ind_jalr_c, head0_is_lpad_c;
  logic [19:0] head0_lpad_imm20_c;

  // Ratified Zicfilp: restore ELP from architectural mstatus.MPELP / sstatus.SPELP / vsstatus.SPELP
  // across BOTH asynchronous interrupts and synchronous traps (e.g., page fault on landing pad),
  // gated by whether LPE is enabled in the target privilege mode.
  assign cfi_mret_tgt_lpe_c = ENABLE_W22_CSRS &&
      ((o_csr_mstatus[12:11] == mosaic_csr_pkg::MOSAIC_PRIV_M) ? csr_mseccfg[10]
     : (o_csr_mstatus[12:11] == mosaic_csr_pkg::MOSAIC_PRIV_S) ? (o_csr_mstatus[39] ? (csr_menvcfg[2] && csr_henvcfg[2])
                                                                                    : csr_menvcfg[2])
                                                               : csr_senvcfg[2]);
  assign cfi_sret_hs_tgt_lpe_c = ENABLE_W22_CSRS &&
      (o_csr_mstatus[8] ? (csr_hstatus[7] ? (csr_menvcfg[2] && csr_henvcfg[2])
                                          : csr_menvcfg[2])
                        : csr_senvcfg[2]);
  assign cfi_sret_vs_tgt_lpe_c = ENABLE_W22_CSRS &&
      (csr_vsstatus[8] ? (csr_menvcfg[2] && csr_henvcfg[2]) : csr_senvcfg[2]);
  assign cfi_ret_pelp_c = csr_mret_valid ? (o_csr_mstatus[41] && cfi_mret_tgt_lpe_c)
                        : (csr_sret_valid ? (csr_v ? (csr_vsstatus[23] && cfi_sret_vs_tgt_lpe_c)
                                                   : (o_csr_mstatus[23] && cfi_sret_hs_tgt_lpe_c))
                                          : 1'b0);

  for (genvar crl = 0; crl < CORE_RET_N; crl++) begin : g_cfi_ind_jalr
    assign head_is_ind_jalr_c[crl] = rob_head_valid[crl] &&
                                     rob_cfi_ind_jalr_mem[rob_head_index[crl]];
    if (crl == 0) begin : g_pfx0
      assign head_prefix_ind_jalr_c[0] = head_is_ind_jalr_c[0];
    end else begin : g_pfxn
      assign head_prefix_ind_jalr_c[crl] = head_prefix_ind_jalr_c[crl-1] || head_is_ind_jalr_c[crl];
    end
  end
  assign head0_is_ind_jalr_c = head_is_ind_jalr_c[0];
  assign head0_is_lpad_c     = rob_head_valid[0] && rob_cfi_is_lpad_mem[rob_head_index[0]];
  assign head0_lpad_imm20_c  = rob_cfi_lpad_imm_mem[rob_head_index[0]];

  always_ff @(posedge clk) begin : p_arch_x7_track
    if (rst) begin
      arch_x7_q <= 64'd0;
    end else begin
      for (int unsigned rl = 0; rl < CORE_RET_N; rl++) begin
        if (rob_retire_ack[rl] && desc_reg_we[rl] && !retire_pay_is_fp[rl] &&
            (desc_rd[rl] == 5'd7)) begin
          arch_x7_q <= retire_pay_value_eff[rl];
        end
      end
    end
  end

  // Zicfiss memory-backed bus bridge FSM (`MEM_OWN_CFI` + `ptw_owner_q == 2'd3` + shared `u_pmp`)
  typedef enum logic [2:0] {
    CFI_M_IDLE    = 3'd0,
    CFI_M_XL      = 3'd1,
    CFI_M_REQ     = 3'd2,
    CFI_M_RSP     = 3'd3,
    CFI_M_AMO_WR  = 3'd4,
    CFI_M_AMO_RSP = 3'd5,
    CFI_M_PMP     = 3'd6
  } cfi_mem_st_e;

  cfi_mem_st_e cfi_mem_st_q;
  logic        cfi_xl_sent_q;
  logic [63:0]                   cfi_mem_va_q, cfi_mem_wdata_q, cfi_amo_old_q;
  logic [63:0] cfi_xl_fault_tval_q;
  logic        cfi_xl_fault_seen_q;
  logic [63:0] cfi_req_addr_pm_c;
  logic        cfi_ss_launched_q, cfi_ss_done_q, cfi_ss_exc_q, cfi_dc_flushing_q, cfi_dc_cleaned_q;
  logic [63:0] cfi_ss_exc_cause_q, cfi_ss_exc_tval_q;

  logic                          cfi_ss_busy_w, cfi_ss_op_done_w;
  logic [63:0] cfi_exc_tval_w;
  logic        cfi_u_req_valid_w;
  logic [1:0]  cfi_u_req_op_w;
  logic [63:0] cfi_u_req_addr_w, cfi_u_req_wdata_w;
  logic        cfi_u_rsp_valid_c, cfi_u_rsp_fault_c, cfi_u_rsp_pte_ss_c;
  logic [63:0] cfi_u_rsp_rdata_c;
  logic        cfi_ss_head_rdy_c, cfi_ss_launch_c;

  assign cfi_ss_head_rdy_c = sys_head && sys_cfi_bus_op_c && !rob_head_complete[0] &&
                             !sys_wb_pending_q && !sys_trap_q && !head_exc_trap &&
                             !irq_valid && !recovering && !redirect_valid &&
                             !cvm_smc_replay_pend_w &&
                             !wfi_halt && fence_mem_ok;
  // Hold dcache_flush solidly high across the entire dirty-line writeback flush
  // (Contract R4 of mosaic_l1_cache_path; must NOT drop when writebacks raise dmem_ep_inflight_q).
  assign cfi_dcache_flush_req_c = cfi_dc_flushing_q;
  assign cfi_ss_launch_c   = cfi_ss_head_rdy_c && !cfi_ss_launched_q &&
                             !cfi_ss_done_q && !cfi_ss_exc_q &&
                             (!cache_en_i || cfi_dc_cleaned_q);
  assign cfi_ss_bus_active_c = (cfi_mem_st_q != CFI_M_IDLE);

  assign cfi_xl_req_valid_c  = (cfi_mem_st_q == CFI_M_XL) && !cfi_xl_sent_q;
  assign cfi_xl_req_va_c     = cfi_mem_pa_q;
  assign cfi_xl_req_kind_w_c = (cfi_mem_op_q != 2'd0);
  assign cfi_pmp_need_c      = (cfi_mem_st_q == CFI_M_PMP);

  assign cfi_dmem_req_valid_c = (cfi_mem_st_q == CFI_M_REQ) || (cfi_mem_st_q == CFI_M_AMO_WR);
  assign cfi_dmem_req_we_c    = ((cfi_mem_st_q == CFI_M_REQ) && (cfi_mem_op_q == 2'd1)) ||
                                (cfi_mem_st_q == CFI_M_AMO_WR);
  assign cfi_dmem_req_addr_c  = cfi_mem_pa_q;
  assign cfi_dmem_req_wdata_c = cfi_mem_wdata_q;

  logic cfi_dmem_rsp_hit_c, cfi_xl_rsp_hit_c;
  assign cfi_dmem_rsp_hit_c = dmem_rsp_valid && (mem_owner_q == MEM_OWN_CFI);
  assign cfi_xl_rsp_hit_c   = ptw_xl_rsp_valid && ptw_xl_rsp_ready && (ptw_owner_q == 2'd3);

  always_comb begin : p_cfi_u_rsp
    cfi_u_rsp_valid_c  = 1'b0;
    cfi_u_rsp_rdata_c  = 64'd0;
    cfi_u_rsp_fault_c  = 1'b0;
    cfi_u_rsp_pte_ss_c = 1'b1;
    if ((cfi_mem_st_q == CFI_M_XL) && cfi_xl_sent_q && cfi_xl_rsp_hit_c &&
        (ptw_xl_fault || !ptw_xl_pte_ss)) begin
      cfi_u_rsp_valid_c  = 1'b1;
      cfi_u_rsp_fault_c  = 1'b1;
      // Access fault (cause=5/7, e.g. PTE PMP refusal) -> pte_ss=1 (CAUSE_STORE_ACC_FLT=7);
      // Page fault or non-SS PTE -> pte_ss=0 (CAUSE_STORE_PAGE_FLT=15).
      cfi_u_rsp_pte_ss_c = ptw_xl_fault && ((ptw_xl_cause == 4'd5) || (ptw_xl_cause == 4'd7));
    end else if ((cfi_mem_st_q == CFI_M_PMP) && pmp_gnt_cfi_c && !cfi_pmp_allow_c) begin
      cfi_u_rsp_valid_c  = 1'b1;
      cfi_u_rsp_fault_c  = 1'b1;
      cfi_u_rsp_pte_ss_c = 1'b1; // PMP/Smepmp deny -> CAUSE_STORE_ACC_FLT (7)
    end else if ((cfi_mem_st_q == CFI_M_RSP) && cfi_dmem_rsp_hit_c) begin
      if ((cfi_mem_op_q != 2'd2) || dmem_rsp.fault) begin
        cfi_u_rsp_valid_c = 1'b1;
        cfi_u_rsp_rdata_c = dmem_rsp.rdata;
        cfi_u_rsp_fault_c = dmem_rsp.fault;
      end
    end else if ((cfi_mem_st_q == CFI_M_AMO_RSP) && cfi_dmem_rsp_hit_c) begin
      cfi_u_rsp_valid_c = 1'b1;
      cfi_u_rsp_rdata_c = cfi_amo_old_q;
      cfi_u_rsp_fault_c = dmem_rsp.fault;
    end
  end

  assign cfi_req_addr_pm_c   = mosaic_pkg::pmm_data_addr(
                                   cfi_u_req_addr_w, eff_pmm_sel_c, eff_pmm_priv_c, pmm_virt_c);

  always_ff @(posedge clk) begin : p_cfi_mem_fsm
    if (rst || redirect_valid) begin
      cfi_mem_st_q       <= CFI_M_IDLE;
      cfi_xl_sent_q      <= 1'b0;
      cfi_mem_op_q       <= 2'd0;
      cfi_mem_pbmt_q     <= 2'd0;
      cfi_mem_va_q       <= 64'd0;
      cfi_mem_pa_q       <= 64'd0;
      cfi_mem_wdata_q    <= 64'd0;
      cfi_amo_old_q      <= 64'd0;
      cfi_xl_fault_tval_q <= 64'd0;
      cfi_xl_fault_seen_q <= 1'b0;
      cfi_ss_launched_q  <= 1'b0;
      cfi_ss_done_q      <= 1'b0;
      cfi_ss_exc_q       <= 1'b0;
      cfi_ss_exc_cause_q <= 64'd0;
      cfi_ss_exc_tval_q  <= 64'd0;
      cfi_dc_flushing_q  <= 1'b0;
      cfi_dc_cleaned_q   <= 1'b0;
    end else begin
      if (rob_retire_ack[0] && sys_head) begin
        cfi_ss_launched_q <= 1'b0;
        cfi_ss_done_q     <= 1'b0;
        cfi_ss_exc_q      <= 1'b0;
        cfi_dc_flushing_q <= 1'b0;
        cfi_dc_cleaned_q  <= 1'b0;
      end else begin
        if (cache_en_i && cfi_ss_head_rdy_c && !cfi_dc_cleaned_q &&
            !cfi_dc_flushing_q && !cfi_ss_launched_q) begin
          cfi_dc_flushing_q <= 1'b1;
        end else if (cfi_dc_flushing_q && dcache_flush_done &&
                     (!CORE_L1D_NB_EN || (dmem_ep_inflight_q == 7'd0))) begin
          cfi_dc_flushing_q <= 1'b0;
          cfi_dc_cleaned_q  <= 1'b1;
        end
        if (cfi_ss_launch_c) begin
          cfi_ss_launched_q <= 1'b1;
          if (cfi_exc_valid_w) begin
            cfi_ss_exc_q       <= 1'b1;
            cfi_ss_exc_cause_q <= {58'd0, cfi_exc_cause_w};
            cfi_ss_exc_tval_q  <= cfi_exc_tval_w;
          end
        end
        if (cfi_ss_op_done_w) begin
          cfi_ss_done_q <= 1'b1;
        end else if (cfi_ss_launched_q && cfi_exc_valid_w && !cfi_lpad_trap_now_c) begin
          cfi_ss_exc_q       <= 1'b1;
          cfi_ss_exc_cause_q <= {58'd0, cfi_exc_cause_w};
          cfi_ss_exc_tval_q  <= ((cfi_exc_cause_w == 6'd7) || (cfi_exc_cause_w == 6'd15))
                              ? ((HIER_MMU_V31_EN && cfi_xl_fault_seen_q) ? cfi_xl_fault_tval_q : cfi_mem_va_q)
                              : cfi_exc_tval_w;
        end
      end

      case (cfi_mem_st_q)
        CFI_M_IDLE: begin
          cfi_xl_sent_q <= 1'b0;
          if (cfi_u_req_valid_w) begin
            cfi_mem_op_q        <= cfi_u_req_op_w;
            cfi_mem_pbmt_q      <= 2'd0;
            cfi_mem_va_q        <= cfi_req_addr_pm_c;
            cfi_mem_pa_q        <= cfi_req_addr_pm_c;
            cfi_mem_wdata_q     <= cfi_u_req_wdata_w;
            cfi_xl_fault_seen_q <= 1'b0;
            cfi_mem_st_q        <= xlate_active_c ? CFI_M_XL : (CORE_HAS_PMP ? CFI_M_PMP : CFI_M_REQ);
          end
        end
        CFI_M_XL: begin
          if (!cfi_xl_sent_q) begin
            if (ptw_take_c && !ptw_sel_st_c && !ptw_sel_lq_c && !vec_xl_req_valid_c) begin
              cfi_xl_sent_q <= 1'b1;
            end
          end else if (cfi_xl_rsp_hit_c) begin
            cfi_xl_sent_q <= 1'b0;
            if (ptw_xl_fault || !ptw_xl_pte_ss) begin
              cfi_xl_fault_seen_q <= ptw_xl_fault;
              cfi_xl_fault_tval_q <= mmu_d0_rsp_tval_c;
              cfi_mem_st_q        <= CFI_M_IDLE;
            end else begin
              cfi_mem_pa_q   <= ptw_xl_pa;
              cfi_mem_pbmt_q <= ptw_xl_pbmt;
              cfi_mem_st_q   <= CORE_HAS_PMP ? CFI_M_PMP : CFI_M_REQ;
            end
          end
        end
        CFI_M_PMP: begin
          if (pmp_gnt_cfi_c) begin
            cfi_mem_st_q <= cfi_pmp_allow_c ? CFI_M_REQ : CFI_M_IDLE;
          end
        end
        CFI_M_REQ: begin
          if (cfi_dmem_req_ready_c) cfi_mem_st_q <= CFI_M_RSP;
        end
        CFI_M_RSP: begin
          if (cfi_dmem_rsp_hit_c) begin
            if ((cfi_mem_op_q == 2'd2) && !dmem_rsp.fault) begin
              cfi_amo_old_q <= dmem_rsp.rdata;
              cfi_mem_st_q  <= CFI_M_AMO_WR;
            end else begin
              cfi_mem_st_q <= CFI_M_IDLE;
            end
          end
        end
        CFI_M_AMO_WR: begin
          if (cfi_dmem_req_ready_c) cfi_mem_st_q <= CFI_M_AMO_RSP;
        end
        CFI_M_AMO_RSP: begin
          if (cfi_dmem_rsp_hit_c) cfi_mem_st_q <= CFI_M_IDLE;
        end
        default: cfi_mem_st_q <= CFI_M_IDLE;
      endcase
    end
  end

  logic        cfi_xret_pelp_q, cfi_xret_retire_c;
  assign cfi_xret_retire_c = sys_head && rob_retire_ack[0] && (sys_mret_q || sys_sret_q);

  always_ff @(posedge clk) begin : p_cfi_xret_pelp_ff
    if (rst || cfi_xret_retire_c || trap_decision) begin
      cfi_xret_pelp_q <= 1'b0;
    end else if (csr_mret_valid || csr_sret_valid) begin
      cfi_xret_pelp_q <= cfi_ret_pelp_c;
    end
  end

  mosaic_cfi_unit #(
      .XLEN     (CORE_XLEN),
      .SS_DEPTH (16)
  ) u_cfi (
      .clk                     (clk),
      .rst_n                   (!rst),
      .priv_mode_i             (csr_priv),
      .lpe_en_i                (cfi_lpe_en_eff_c),
      .sse_en_i                (cfi_sse_en_eff_c),
      .insn_valid_i            (rob_retire_ack[0]),
      .insn_is_indirect_call_i (head0_is_ind_jalr_c),
      .insn_is_lpad_i          (head0_is_lpad_c),
      .lpad_imm20_i            (head0_lpad_imm20_c),
      .reg_x7_val_i            (arch_x7_q),
      .trap_enter_i            (csr_trap_valid),
      .trap_return_i           (cfi_xret_retire_c),
      .trap_return_pelp_i      ((csr_mret_valid || csr_sret_valid) ? cfi_ret_pelp_c : cfi_xret_pelp_q),
      .ss_push_valid_i         (cfi_ss_launch_c && sys_cfi_sspush_c),
      .ss_push_link_val_i      (sys_src1_q),
      .ss_popchk_valid_i       (cfi_ss_launch_c && sys_cfi_sspopchk_c),
      .ss_popchk_link_val_i    (sys_src1_q),
      .ss_rdp_valid_i          (sys_cfi_ssrdp_c),
      .ss_csr_write_i          (csr_cfi_ssp_we),
      .ss_csr_wdata_i          (csr_cfi_ssp_wdata),
      .mem_access_valid_i      (cfi_mem_access_valid_c),
      .mem_access_is_ss_op_i   (cfi_mem_access_is_ss_op_c),
      .mem_access_is_store_i   (cfi_mem_access_is_store_c),
      .pte_is_shadow_stack_i   (ptw_xl_pte_ss),
      .elp_state_o             (cfi_elp_state_w),
      .saved_pelp_o            (cfi_saved_pelp_w),
      .ssp_o                   (cfi_ssp_w),
      .ss_rdp_data_o           (cfi_ss_rdp_data_w),
      .cfi_exc_valid_o         (cfi_exc_valid_w),
      .cfi_exc_cause_o         (cfi_exc_cause_w),
      .cfi_exc_tval_o          (cfi_exc_tval_w),
      .ss_bus_en_i             (1'b1),
      .ss_amoswap_valid_i      (cfi_ss_launch_c && sys_cfi_ssamoswap_c),
      .ss_amoswap_addr_i       (mosaic_pkg::pmm_data_addr(sys_src1_q, eff_pmm_sel_c, eff_pmm_priv_c, pmm_virt_c)),
      .ss_amoswap_wdata_i      (sys_src2_q),
      .ss_mem_req_ready_i      (cfi_mem_st_q == CFI_M_IDLE),
      .ss_mem_rsp_valid_i      (cfi_u_rsp_valid_c),
      .ss_mem_rsp_rdata_i      (cfi_u_rsp_rdata_c),
      .ss_mem_rsp_fault_i      (cfi_u_rsp_fault_c),
      .ss_mem_rsp_pte_ss_i     (cfi_u_rsp_pte_ss_c),
      .ss_busy_o               (cfi_ss_busy_w),
      .ss_op_done_o            (cfi_ss_op_done_w),
      .ss_amoswap_rdata_o      (cfi_ss_amoswap_rdata_w),
      .ss_mem_req_valid_o      (cfi_u_req_valid_w),
      .ss_mem_req_op_o         (cfi_u_req_op_w),
      .ss_mem_req_addr_o       (cfi_u_req_addr_w),
      .ss_mem_req_wdata_o      (cfi_u_req_wdata_w)
  );
  assign o_cfi_elp_o = cfi_elp_state_w;
  assign o_cfi_ssp_o = cfi_ssp_w;

  /* verilator lint_off UNUSEDSIGNAL */
  logic w22_cfi_unused_c;
  assign w22_cfi_unused_c = cfi_ss_busy_w ^ cfi_saved_pelp_w ^ (|head_prefix_ind_jalr_c) ^ (|csr_mcfg_mmu) ^ (|csr_slinmem_base) ^ (|csr_slinmem_limit);
  /* verilator lint_on UNUSEDSIGNAL */

  always_comb begin
    sys_exc       = 1'b0;
    sys_exc_cause = {CORE_XLEN{1'b0}};
    if (sys_head && !rob_head_complete[0]) begin
      if (sys_fetch_fault_q) begin
        // The front end was not allowed to read this address. The cause is the
        // instruction *access* fault (1) for a PMP refusal or an implicit PTE
        // read fault, or the instruction *page* fault (12) for an address
        // translation fault -- never the illegal-instruction exception (2): the
        // machine never saw an encoding to call illegal, and the value
        // mtval/stval receive is the PC, which is the faulting virtual address.
        sys_exc       = 1'b1;
        sys_exc_cause = {59'd0, sys_fetch_cause_q};
      end else if (w22_sys_intercept_hit_c) begin
        // Wave 22: S-mode Chimera `ssys_intercept` triggers precise cause=22
        sys_exc       = 1'b1;
        sys_exc_cause = mosaic_pkg::EXC_VIRTUAL_INSN;
      end else if (sys_cfi_ssamoswap_c && !cfi_sse_en_eff_c) begin
        // Ratified Zicfiss: SSAMOSWAP.D raises illegal instruction when SSE=0
        sys_exc       = 1'b1;
        sys_exc_cause = mosaic_pkg::EXC_ILLEGAL_INSN;
      end else if (sys_cfi_bus_op_c && cfi_ss_exc_q) begin
        // Ratified Zicfiss: bus / misaligned / sspopchk mismatch exception
        sys_exc       = 1'b1;
        sys_exc_cause = cfi_ss_exc_cause_q;
      end else if (sys_ecall_q) begin
        // ECALL has one encoding and three causes: the code identifies the mode
        // the call was made *from*, which is the architectural privilege at the
        // boundary -- the system unit resolves the macro at the ROB head, so
        // that is the instruction's own mode and not a speculative guess.
        sys_exc       = 1'b1;
        // With H, an ECALL from VS-mode is cause 10 and one from VU-mode keeps
        // cause 8 ("environment calls from VS-mode are assigned cause 10,
        // whereas those from HS-mode or S-mode use cause 9 as usual",
        // src/hypervisor.tex Table hcauses).
        sys_exc_cause = (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_M) ? mosaic_pkg::EXC_ECALL_M
                      : (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_S) ? (csr_v ? mosaic_pkg::EXC_ECALL_VS
                                                                             : mosaic_pkg::EXC_ECALL_S)
                                                                   : mosaic_pkg::EXC_ECALL_U;
      end else if (sys_ebreak_q) begin
        sys_exc       = 1'b1;
        sys_exc_cause = mosaic_pkg::EXC_BREAKPOINT;
      end else if (h_hfence_verdict != 0 || h_sret_verdict != 0 ||
                   h_wfi_verdict != 0 || h_fence_verdict != 0 ||
                   h_pair_verdict != 0 || h_satp_verdict != 0) begin
        sys_exc = 1'b1;
        sys_exc_cause = (h_hfence_verdict == 2 || h_sret_verdict == 2 ||
                         h_wfi_verdict == 2 || h_fence_verdict == 2 ||
                         h_pair_verdict == 2 || h_satp_verdict == 2)
                        ? mosaic_pkg::EXC_VIRTUAL_INSN : mosaic_pkg::EXC_ILLEGAL_INSN;
      end else if (csr_access_illegal) begin
        // In V=1 an HS-qualified access that is refused is a *virtual*
        // instruction exception (cause 22), not an illegal instruction: "When
        // V=1, a virtual instruction exception (code 22) is normally raised
        // instead of an illegal instruction exception if the attempted
        // instruction is HS-qualified but is prevented from executing when V=1"
        // (src/hypervisor.tex L2854-L2860). `csr_virtual_insn` is that
        // HS-qualified test, answered in mosaic_csr where the privilege and
        // counter gates live.
        sys_exc       = 1'b1;
        sys_exc_cause = csr_virtual_insn ? mosaic_pkg::EXC_VIRTUAL_INSN
                                         : mosaic_pkg::EXC_ILLEGAL_INSN;
      end else if (sys_mret_q && csr_mret_illegal) begin
        // "An xRET instruction can be executed in privilege mode x or higher":
        // MRET below M-mode is an illegal instruction.
        sys_exc       = 1'b1;
        sys_exc_cause = mosaic_pkg::EXC_ILLEGAL_INSN;
      end else if (sys_sret_q && csr_sret_illegal) begin
        // SRET in U-mode, or in S-mode with mstatus.TSR set.
        sys_exc       = 1'b1;
        sys_exc_cause = mosaic_pkg::EXC_ILLEGAL_INSN;
      end else if (sys_wfi_q && csr_wfi_illegal) begin
        // WFI in U-mode, or in S-mode with mstatus.TW set.
        sys_exc       = 1'b1;
        sys_exc_cause = mosaic_pkg::EXC_ILLEGAL_INSN;
      end else if (sys_sfence_vma_q && csr_sfence_illegal) begin
        // SFENCE.VMA in U-mode, or in S-mode with mstatus.TVM set: the
        // specification makes both an illegal instruction.
        sys_exc       = 1'b1;
        sys_exc_cause = mosaic_pkg::EXC_ILLEGAL_INSN;
      end else if (sys_sinval_vma_q && csr_sfence_illegal) begin
        // SINVAL.VMA takes SFENCE.VMA's exact legality (svinval.adoc):
        // illegal in U-mode, and in S-mode when mstatus.TVM=1.
        sys_exc       = 1'b1;
        sys_exc_cause = mosaic_pkg::EXC_ILLEGAL_INSN;
      end else if ((sys_sfence_w_inval_q || sys_sfence_inval_ir_q) &&
                   csr_svinval_pair_illegal) begin
        // SFENCE.W.INVAL / SFENCE.INVAL.IR in U-mode: an illegal instruction.
        // They are permitted in S-mode regardless of mstatus.TVM, so this arm
        // tests the U-only predicate and not the TVM one.
        sys_exc       = 1'b1;
        sys_exc_cause = mosaic_pkg::EXC_ILLEGAL_INSN;
      end
    end
  end

  // Execution. A trap being taken in this cycle wins: the interrupt is blocked
  // outright while a system macro is at the head (see `core_can_trap` below), and
  // a synchronous exception on the head is not a system macro's to make.
  // `sys_wb_pending_q` is the "one completion outstanding" rule the writeback
  // arbiter's producers keep: the system macro is executed once and its
  // completion is offered once. Without it the macro would be re-executed in the
  // cycle the arbiter *publishes* that completion, because the ROB's done bit
  // only lands at the end of that cycle -- which would commit a CSR write and an
  // MRET twice.
  assign sys_exec = sys_head && !rob_head_complete[0] && !sys_wb_pending_q &&
                    !head_exc_trap && !irq_valid && !cvm_smc_replay_pend_w &&
                    !sys_trap_q && !recovering && !redirect_valid &&
                    !wfi_halt && fence_mem_ok && !uv_mir_wr_nonempty_c &&
                    !uv_wbq_nonempty_c && !uv_rmw_live_c &&
                    (!sys_cfi_bus_op_c || cfi_ss_done_q || cfi_ss_exc_q);
  // The trap this macro resolves to, latched in the cycle its completion is
  // accepted so that the trap controller sees it at the boundary one cycle later.
  // An excepting head -- an undecoded word carrying its allocation exception
  // -- resolves through that exception (illegal, original encoding as tval),
  // never as a fetch fault or a CSR access: this guard keeps the system unit's
  // own trap latch out of the way on the same cycle.
  assign sys_trap_now = sys_head && !rob_head_complete[0] && sys_exc &&
                        !rob_head_exc[0];

  // The completion, on the writeback arbiter's memory port (port 3). That port is
  // shared rather than duplicated because the two producers can be kept apart by
  // construction: while the system unit wants it, the memory path is held --
  // a load result waits in the load queue, and a store insert is refused (which
  // is what keeps `store_cmp_valid` from being offered and lost). The system unit
  // in turn waits for the port to be free (`wb_ready3`), so a retry never
  // re-applies a CSR write that the first attempt already made.
  always_comb begin
    sys_wb_ev.id.hart      = CORE_HART_ID;
    sys_wb_ev.id.rob_index = sys_index_q;
    sys_wb_ev.id.rob_gen   = sys_gen_q;
    sys_wb_ev.id.uop_index = sys_uop_q;
    sys_wb_ev.dst.tag      = sys_dst_x0_q ? {CORE_TAG_W{1'b0}} : sys_dst_tag_q;
    sys_wb_ev.dst.gen      = {{(CORE_PGEN_W - CORE_IGEN_W){1'b0}}, sys_dst_gen_q};
    sys_wb_ev.dst.x0       = sys_dst_x0_q;
    sys_wb_ev.value_valid  = !sys_dst_x0_q;
    sys_wb_ev.value        = sys_csr_reads_q ? csr_rdata_final
                           : (sys_cfi_ssrdp_c ? cfi_ss_rdp_data_w
                           : (sys_cfi_ssamoswap_c ? cfi_ss_amoswap_rdata_w
                                                  : {CORE_XLEN{1'b0}}));
    // A system macro never raises its exception through the writeback path.
    // The retire stream publishes one event per retired macro, and an
    // exception completion would publish a second lane-0 event for a macro
    // that never retired. ECALL/EBREAK/illegal-CSR are therefore *latched*
    // here and taken by the trap controller below, at the boundary, one cycle
    // later; a memory fault keeps the writeback route, because that is where
    // the LSU reports it and where the ROB's exception bit comes from.
    sys_wb_ev.exc.valid    = 1'b0;
    sys_wb_ev.exc.cause    = {CORE_XLEN{1'b0}};
    sys_wb_ev.exc.tval     = {CORE_XLEN{1'b0}};
    sys_wb_ev.is_store     = 1'b0;
    sys_wb_ev.is_load      = 1'b0;
  end

  assign sys_wb_want = sys_exec;
  assign port3_taken_sys = sys_wb_want;
  assign port3_taken_vec = vec_wb_want && !port3_taken_sys;
  assign vec_wb_valid    = vec_wb_want && lsu_wb_ready_int;
  assign sys_wb_valid    = sys_wb_want && lsu_wb_ready_int;

  // ==========================================================================
  // The cache fence (I-042): FENCE.I writes the D-cache back, then invalidates
  // the I-cache
  // ==========================================================================
  // The caches are write-back and non-coherent, so the store a program patches
  // its own code with can still be *dirty in the data cache* when the FENCE.I
  // retires -- and the instruction cache, refilling from memory, would read the
  // old bytes. The fence therefore does two things, in this order:
  //
  //   1. it writes the data cache back to memory (and invalidates it), so the
  //      patched bytes are in memory;
  //   2. it invalidates the instruction cache, so the next fetch refills.
  //
  // It holds the front end off for the whole window: `icache_flush` is a *level*
  // asserted from the first step to the last, and the instruction cache path
  // refuses requests while it is high. The two steps are ordered because step 2's
  // refill must not read memory before step 1's bytes have been written there.
  //
  // The sequence starts in the cycle FENCE.I executes (`sys_exec`, which the
  // existing drain rule has already gated on the memory path being idle) and only
  // when the caches are enabled: with `cache_en_i` low there is nothing to flush
  // and the machine's cycle timing is exactly what it was.
  typedef enum logic [1:0] { CF_IDLE = 2'd0, CF_D = 2'd1, CF_I = 2'd2 } cf_state_e;
  cf_state_e cf_state;

  always_ff @(posedge clk) begin
    if (rst) begin
      cf_state <= CF_IDLE;
    end else begin
      case (cf_state)
        CF_IDLE: if (cache_en_i && sys_exec && sys_fence_i_q) cf_state <= CF_D;
`ifdef MOSAIC_CACHE_MUTANT_FENCEI_NO_FLUSH
        // NEGATIVE CONTROL: the fence writes the data cache back and then stops,
        // never invalidating the instruction cache. The patched bytes do reach
        // memory (so the store itself is not the defect) and the front end keeps
        // executing the line it already holds, which is exactly the
        // self-modifying-code hazard FENCE.I exists to close. The case's
        // "FENCE.I made the patched instruction visible" comparison names it.
        CF_D:    if (dcache_flush_done && (!CORE_L1D_NB_EN || (dmem_ep_inflight_q == 7'd0))) cf_state <= CF_IDLE;
`else
        CF_D:    if (dcache_flush_done && (!CORE_L1D_NB_EN || (dmem_ep_inflight_q == 7'd0))) cf_state <= CF_I;
`endif
        CF_I:    if (icache_flush_done) cf_state <= CF_IDLE;
        default: cf_state <= CF_IDLE;
      endcase
    end
  end

  assign dcache_flush            = (cf_state == CF_D) || cfi_dcache_flush_req_c || ptw_dc_flushing_q || cvm_dc_flush_req_w;
  assign dcache_flush_complete_c = dcache_flush && dcache_flush_done &&
                                   (!CORE_L1D_NB_EN || (dmem_ep_inflight_q == 7'd0));
`ifdef MOSAIC_CACHE_MUTANT_FENCEI_NO_FLUSH
  // NEGATIVE CONTROL (continued): the instruction cache is never asked to
  // invalidate, so no flush acknowledgement is waited for either.
  assign icache_flush     = 1'b0;
  assign cache_fence_busy = (cf_state == CF_D);
`else
  assign icache_flush     = (cf_state != CF_IDLE);
  assign cache_fence_busy = (cf_state != CF_IDLE);
`endif
  assign wb3_valid    = port3_taken_sys ? sys_wb_valid
                      : (port3_taken_vec ? vec_wb_valid : lsu_wb_valid);
  assign wb3_ev       = port3_taken_sys ? sys_wb_ev
                      : (port3_taken_vec ? vec_wb_ev : lsu_wb_ev);
  assign lsu_wb_ready = lsu_wb_ready_int && !port3_taken_sys && !port3_taken_vec;

  // MRET updates mstatus in its own execution cycle, exactly as a CSR write
  // would, and its redirect is requested from the cycle its entry is complete --
  // the arbiter's head-retire gate is what makes it act in the cycle the MRET
  // instruction actually retires.
  // A staged system macro that writes mstatus. See the fence rule above for what
  // this buys: the write cannot execute until the memory path is idle, and no
  // younger memory macro may allocate while it is staged, so no access can be
  // checked against a privilege its instruction did not execute under.
  assign sys_priv_wr_q = sys_valid_q && sys_csr_writes_q &&
                         (sys_csr_addr_q == 12'h300 || sys_csr_addr_q == 12'h100 ||
                          sys_csr_addr_q == 12'h600 || sys_csr_addr_q == 12'h200 ||
                          sys_csr_addr_q == 12'h30a || sys_csr_addr_q == 12'h60a ||
                          sys_csr_addr_q == 12'h10a || sys_csr_addr_q == 12'h180 ||
                          sys_csr_addr_q == 12'h280 || sys_csr_addr_q == 12'h680 ||
                          sys_csr_addr_q == 12'h7c1 || sys_csr_addr_q == 12'h7c2 ||
                          sys_csr_addr_q == 12'h6c0 || sys_csr_addr_q == 12'h6c1 ||
                          sys_csr_addr_q == 12'h6c2 || sys_csr_addr_q == 12'h6c3 ||
                          sys_csr_addr_q == 12'h6c4 || sys_csr_addr_q == 12'h747 ||
                          sys_csr_addr_q == 12'h5c0 || sys_csr_addr_q == 12'h5c1 ||
                          sys_csr_addr_q == 12'h5c2 || sys_csr_addr_q == 12'h5c3 ||
                          sys_csr_addr_q == 12'h5c4 || sys_csr_addr_q == 12'h011);

  assign csr_mret_valid = sys_wb_valid && sys_mret_q && !sys_exc;
  // SRET is strobed exactly like MRET: the CSR file performs the supervisor
  // return in the cycle the instruction's completion is accepted by the
  // writeback arbiter, and the redirect that follows restarts the front end at
  // sepc.
  assign csr_sret_valid = sys_wb_valid && sys_sret_q && !sys_exc;
  // `!sys_exc` is what makes an *illegal* xRET an exception rather than an
  // effect. The macro's completion is still offered -- that is what latches
  // `sys_trap_q` and takes the trap -- but the return itself must not happen:
  // without this term an MRET executed below M-mode changed the privilege and
  // redirected to mepc in the same cycle its exception was recorded, so the trap
  // was then taken from the mode the illegal return had just entered.
  // CASE=privilege.permission_matrix found exactly that, as `mret` executed in
  // S-mode trapping with mstatus.MPP = U.

  // ------------------------------------------------------- the trap controller
  // Two things can trap from the head, and they are the same event as far as
  // everything downstream is concerned:
  //
  //   * a *synchronous* exception. The ROB carries the bit and this file carries
  //     the payload (cause and tval), recorded from the completion that raised it
  //     -- so a load/store fault from the LSU and an ECALL/EBREAK/illegal-CSR
  //     from the system unit arrive here by one path.
  //   * an *interrupt*, offered by mosaic_interrupt only at a boundary this file
  //     declares legal.
  //
  // The PC written to mepc differs between the two and only by what the ISA says:
  // for a synchronous exception it is the faulting instruction (the head, which
  // does not retire), and for an interrupt it is the instruction that will
  // execute after the return -- which is the same head, because the interrupt is
  // taken *before* it retires.
  logic exc_head_hit_c;
  assign exc_head_hit_c = exc_pend_q && (exc_rob_idx_q == rob_head_index[0]);
  assign exc_gen_match  = exc_rob_gen_q;
  assign exc_cause_head = (exc_head_hit_c && (exc_gen_match == rob_head_gen[0]))
                          ? exc_cause_q : {CORE_XLEN{1'b0}};
  assign exc_tval_head  = (exc_head_hit_c && (exc_gen_match == rob_head_gen[0]))
                          ? exc_tval_q : {CORE_XLEN{1'b0}};

  // The retire event's payload reads the shared oldest-exception register when
  // that lane's slot and generation match.
  for (genvar lane = 0; lane < CORE_RET_N; lane++) begin : g_retire_exception
    assign pay_exc_cause_vec[lane] = (exc_pend_q && (exc_rob_idx_q == rob_head_index[lane]) &&
                                      (exc_rob_gen_q == rob_head_gen[lane]))
                                    ? exc_cause_q : '0;
    assign pay_exc_tval_vec[lane]  = (exc_pend_q && (exc_rob_idx_q == rob_head_index[lane]) &&
                                      (exc_rob_gen_q == rob_head_gen[lane]))
                                    ? exc_tval_q : '0;
  end

  // Wave 10D-4 / 12C-2: Per-ROB-slot 2-to-1 fusion sideband & dual-dest rd2 tracking
  always_ff @(posedge clk) begin : rob_fus_sideband_ff
    if (rst || !CORE_FUSION_2TO1) begin
      rob_fus_flag_q     <= {CORE_ROB_N{1'b0}};
      rob_fus_can_trap_q <= {CORE_ROB_N{1'b0}};
      rob_dst2_v_q       <= {CORE_ROB_N{1'b0}};
    end else if (rob_flush_pulse) begin
      rob_fus_flag_q     <= {CORE_ROB_N{1'b0}};
      rob_fus_can_trap_q <= {CORE_ROB_N{1'b0}};
      rob_dst2_v_q       <= {CORE_ROB_N{1'b0}};
    end else begin
      for (int unsigned l = 0; l < CORE_RET_N; l++) begin
        if (rob_retire_ack[l]) begin
          rob_fus_flag_q[rob_head_index[l]]     <= 1'b0;
          rob_fus_can_trap_q[rob_head_index[l]] <= 1'b0;
          rob_dst2_v_q[rob_head_index[l]]       <= 1'b0;
        end
      end
      if (br_rec_fire_c) begin
        for (int unsigned i = 0; i < CORE_ROB_N; i++) begin
          if (br_rec_younger_mask_c[i]) begin
            rob_fus_flag_q[i]     <= 1'b0;
            rob_fus_can_trap_q[i] <= 1'b0;
            rob_dst2_v_q[i]       <= 1'b0;
          end
        end
      end else begin
        for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
          if (desc_wr_valid[a]) begin
            logic is_native_fus_a_v;
            is_native_fus_a_v = dbuf_ctl[a].is_fused && !cvm_dbuf_from_bridge_w[a] && !chimera_inj_en_i;
            rob_fus_flag_q[desc_wr_index[a]]     <= is_native_fus_a_v;
            rob_fus_can_trap_q[desc_wr_index[a]] <= is_native_fus_a_v &&
                ((dbuf_ctl[a].fus_kind == 5'd3)  || (dbuf_ctl[a].fus_kind == 5'd4)  ||
                 (dbuf_ctl[a].fus_kind == 5'd7)  || (dbuf_ctl[a].fus_kind == 5'd8)  ||
                 (dbuf_ctl[a].fus_kind == 5'd12) || (dbuf_ctl[a].fus_kind == 5'd13) ||
                 (dbuf_ctl[a].fus_kind == 5'd14) || (dbuf_ctl[a].fus_kind == 5'd15) ||
                 (dbuf_ctl[a].fus_kind == 5'd16) || (dbuf_ctl[a].fus_kind == 5'd17));
            rob_dst2_v_q[desc_wr_index[a]]       <= CORE_DUAL_DST && dbuf_ctl[a].is_fused &&
                                                    dbuf_ctl[a].fus_dst2_v && (dbuf_ctl[a].fus_rd2 != 5'd0);
          end
        end
      end
    end
  end

  // Wave 12C-2 / 13A-6: Clock-only unreset fusion length & dual-dest rd2 payload arrays
  always_ff @(posedge clk) begin : rob_dst2_pay_ff
    if (CORE_FUSION_2TO1 && !rob_flush_pulse && !br_rec_fire_c) begin
      for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
        if (desc_wr_valid[a] && dbuf_ctl[a].is_fused) begin
          rob_fus_len0_q[desc_wr_index[a]] <= dbuf_ctl[a].fus_len0;
        end
      end
    end
    if (CORE_DUAL_DST && !rob_flush_pulse && !br_rec_fire_c) begin
      for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
        if (desc_wr_valid[a] && dbuf_ctl[a].is_fused && dbuf_ctl[a].fus_dst2_v && (dbuf_ctl[a].fus_rd2 != 5'd0)) begin
          rob_dst2_rd_q[desc_wr_index[a]]  <= dbuf_ctl[a].fus_rd2;
          rob_dst2_tag_q[desc_wr_index[a]] <= ren_dst2_tag[a];
          rob_dst2_gen_q[desc_wr_index[a]] <= ren_dst2_gen[a];
        end
      end
    end
  end

`ifdef MOSAIC_FUS2_MUTANT_NO_DEFUSE_TRAP
  // NEGATIVE CONTROL: suppress trap-time de-fusion replay on faulting fused load/store
  assign fus_defuse_st_arm_c = 1'b0;
  assign fus_defuse_redir_c  = 1'b0;
`elsif MOSAIC_FUS2_MUTANT_ST_NO_DEFUSE
  // NEGATIVE CONTROL: suppress trap-time de-fusion replay on faulting fused store
  assign fus_defuse_st_arm_c = 1'b0;
  assign fus_defuse_redir_c  = CORE_FUSION_2TO1 && rob_head_valid[0] &&
                               rob_head_exc[0] && !desc_is_store[0] &&
                               rob_fus_can_trap_q[rob_head_index[0]] &&
                               !redirect_valid && !recovering;
`else
  assign fus_defuse_st_arm_c = CORE_FUSION_2TO1 && rob_head_valid[0] &&
                               (store0_pmp_deny_c || store0_xl_fault_now) &&
                               rob_fus_can_trap_q[rob_head_index[0]] &&
                               !trap_decision && !redirect_valid && !recovering &&
                               !fus_defuse_store_q;
  assign fus_defuse_redir_c  = (CORE_FUSION_2TO1 && rob_head_valid[0] && rob_head_exc[0] &&
                                rob_fus_can_trap_q[rob_head_index[0]] &&
                                !redirect_valid && !recovering) ||
                               fus_defuse_store_q;
`endif

  always_ff @(posedge clk) begin : fus_defuse_store_ff
    if (rst || !CORE_FUSION_2TO1 || redirect_valid || fus_defuse_store_q) begin
      fus_defuse_store_q <= 1'b0;
    end else begin
      fus_defuse_store_q <= fus_defuse_st_arm_c;
    end
  end

  // Wave 20A (P0-NEW-4): Closed-loop Ztso speculative load snoop-violation replay.
  // Retains the oldest violated load ROB index across incoming snoops and fires
  // an exact ROB-head replay redirect (`rob_head_pc[0]`) when that load reaches
  // `rob_head_index[0]` without retiring stale data.
  assign ztso_replay_in_v_c   = CORE_ZTSO_SNOOP_EN ? ztso_int_replay_v_w   : ztso_replay_valid_i;
  assign ztso_replay_in_rob_c = CORE_ZTSO_SNOOP_EN ? ztso_int_replay_rob_w : ztso_replay_rob_idx_i;

  always_comb begin : comb_ztso_replay_eff
    logic pend_killed_v, incoming_killed_v, take_in_v;
    pend_killed_v     = br_rec_fire_c &&
                        CoreRobIsYounger(ztso_replay_rob_q, rob_head_index[0], br_rec_keep_cnt_c);
    incoming_killed_v = br_rec_fire_c &&
                        CoreRobIsYounger(ztso_replay_in_rob_c, rob_head_index[0], br_rec_keep_cnt_c);
    take_in_v             = 1'b0;
    ztso_replay_eff_v_c   = ztso_any_active_c && ztso_replay_pend_q && !pend_killed_v;
    ztso_replay_eff_rob_c = ztso_replay_rob_q;
    if (ztso_any_active_c && ztso_replay_in_v_c && !incoming_killed_v) begin
      take_in_v = !ztso_replay_eff_v_c ||
                  ((ztso_replay_in_rob_c - rob_head_index[0]) <
                   (ztso_replay_rob_q    - rob_head_index[0]));
      if (take_in_v) begin
        ztso_replay_eff_v_c   = 1'b1;
        ztso_replay_eff_rob_c = ztso_replay_in_rob_c;
      end
    end
  end

  always_ff @(posedge clk) begin : ztso_replay_pend_ff
    if (rst || !ztso_any_active_c || rob_flush_pulse) begin
      ztso_replay_pend_q <= 1'b0;
      ztso_replay_rob_q  <= {CORE_IDX_W{1'b0}};
    end else begin
      ztso_replay_pend_q <= ztso_replay_eff_v_c;
      ztso_replay_rob_q  <= ztso_replay_eff_rob_c;
    end
  end

  // Head instruction has dist==0 and can never be younger than a branch, so
  // `ztso_replay_redir_c` needs no `br_rec_fire_c` dependency (acyclic).
  // When an atomic LDP/LDM head is held at Lane 0 waiting for Lanes 1..3, a TSO
  // snoop violation on any constituent load lane also replays from the macro PC!
  assign ztso_replay_redir_c = ztso_any_active_c && rob_head_valid[0] &&
                               ((ztso_replay_pend_q && (rob_head_index[0] == ztso_replay_rob_q)) ||
                                (ztso_replay_in_v_c && (rob_head_index[0] == ztso_replay_in_rob_c)) ||
                                (pair_ld_head0_c &&
                                 ((rh_valid_v[1] && (2'd1 <= pair_ld_end_c) &&
                                   ((ztso_replay_pend_q && (rh_idx_v[1] == ztso_replay_rob_q)) ||
                                    (ztso_replay_in_v_c && (rh_idx_v[1] == ztso_replay_in_rob_c)))) ||
                                  (rh_valid_v[2] && (2'd2 <= pair_ld_end_c) &&
                                   ((ztso_replay_pend_q && (rh_idx_v[2] == ztso_replay_rob_q)) ||
                                    (ztso_replay_in_v_c && (rh_idx_v[2] == ztso_replay_in_rob_c)))) ||
                                  (rh_valid_v[3] && (2'd3 <= pair_ld_end_c) &&
                                   ((ztso_replay_pend_q && (rh_idx_v[3] == ztso_replay_rob_q)) ||
                                    (ztso_replay_in_v_c && (rh_idx_v[3] == ztso_replay_in_rob_c))))))) &&
                               !rob_head_exc[0] && !sys_head &&
                               !redirect_valid && !recovering;
  assign v31_smt_tb_fault_contain_c = v31_smt_head0_is_tb_w &&
                                      (rob_head_exc[0] || sys_trap_q || vec_trap_take) &&
                                      !fus_defuse_redir_c && !ztso_replay_redir_c &&
                                      !cvm_smc_replay_redir_w && !cvm_smc_replay_pend_w &&
                                      !redirect_valid && !recovering;
  assign rob_head_replay_c   = fus_defuse_redir_c || ztso_replay_redir_c ||
                               cvm_smc_replay_redir_w || v31_smt_tb_fault_contain_c;

  assign head_exc_trap = rob_head_valid[0] && rob_head_exc[0] &&
                         !rob_head_replay_c && !cvm_smc_replay_pend_w &&
                         !redirect_valid && !recovering;
  // Every source of a trap is gated the same way, and the gate has to be here
  // rather than only on the arrival of the redirect: a resolved system trap is
  // held until the redirect that takes it, and without the gate it would be
  // taken a second time in the very cycle that redirect is in flight -- as a
  // second trap with a stale head. `irq_valid` is already gated this way by
  // `core_can_trap`.
  assign sys_trap_take = sys_trap_q && !v31_smt_tb_fault_contain_c && !redirect_valid && !recovering;
  assign trap_is_irq   = !head_exc_trap && !sys_trap_take &&
                         !(vec_trap_take && !v31_smt_tb_fault_contain_c) && irq_valid;
  assign trap_decision = head_exc_trap || sys_trap_take ||
                         (vec_trap_take && !v31_smt_tb_fault_contain_c) || irq_valid;

  assign rob_head0_true_pc_c = cvm_active_c
                             ? (rob_head_pc[0] + CORE_XLEN'(signed'(rob_head0_cvm_pc_adj_w)))
                             : rob_head_pc[0];
`ifdef MOSAIC_CORE_MUTANT_TRAP_EPC_NEXT
  // NEGATIVE CONTROL: the exception Program Counter is the instruction *after*
  // the faulting one. `mret` then resumes at the wrong instruction, and the
  // failing program's own trap handler -- which compares mepc against the
  // address it armed -- reports it.
  assign trap_epc_sync = rob_head_pc[0] + CORE_XLEN'(4);
`else
  assign trap_epc_sync = CORE_W4_CHIMERA
                       ? (rob_head0_true_pc_c +
                          (sys_trap_take
                           ? {61'd0, sys_trap_epc_delta_q}
                           : (rob_sec_op_fault_q[rob_head_index[0]]
                              ? {61'd0, rob_sec_pc_delta_q[rob_head_index[0]]} : 64'd0)))
                       : rob_head_pc[0];
`endif
`ifdef MOSAIC_CORE_MUTANT_IRQ_EPC_NEXT
  // NEGATIVE CONTROL: the interrupted instruction is skipped by skipping its
  // Program Counter, the mirror of the case above. mepc must name the instruction
  // that will execute after `mret` -- the one the interrupt was taken before --
  // not the one after it.
  assign trap_epc_irq = (v31_smt_head0_is_tb_w ? v31_ta_arch_pc_w : rob_head0_true_pc_c) + CORE_XLEN'(4);
`else
  assign trap_epc_irq = v31_smt_head0_is_tb_w ? v31_ta_arch_pc_w : rob_head0_true_pc_c;
`endif

  assign trap_epc   = trap_is_irq ? trap_epc_irq : trap_epc_sync;
  assign trap_cause = head_exc_trap ? exc_cause_head
                      : (vec_trap_take ? vec_trap_cause_q
                      : (sys_trap_q ? sys_trap_cause_q : irq_cause));
  // A memory fault carries its own tval through the ROB's exception record; a
  // synchronous system trap carries one only when the ISA defines it -- the
  // instruction access fault of a denied fetch names the address that could not
  // be read, and every other system trap (ECALL, EBREAK, the illegal returns)
  // has no informative value, which this profile writes as zero rather than
  // guessing an encoding. A vector memory fault names the faulting element's
  // address, exactly as the scalar access it resembles would.
  assign trap_tval  = head_exc_trap ? exc_tval_head
                      : (vec_trap_take ? vec_trap_tval_q
                      : (sys_trap_q ? sys_trap_tval_q : {CORE_XLEN{1'b0}}));

  // M53: htval, the faulting guest physical address >> 2. It is nonzero only for
  // a guest-page fault (cause 20/21/23) and only for the two trap routes that
  // can produce one:
  //
  //   * a load (or LR/AMO/SC) translation fault, which arrives as the head's own
  //     exception through the ROB and whose GPA the load stage recorded keyed to
  //     that load's ROB identity;
  //   * a store translation fault or a fetch fault, both of which arrive as a
  //     staged system trap (`sys_trap_htval_q`).
  //
  // `trap_is_guest_page` is tested here rather than at each source because it is
  // the ISA rule that decides whether htval is written at all: an access fault,
  // an interrupt, an ECALL or a vector fault must clear it to zero. The load
  // record's identity check is the same generation test the ROB exception uses,
  // so a stale record from a discarded load can never be read as this head's.
  assign trap_is_guest_page = (trap_cause == 64'd20) || (trap_cause == 64'd21) ||
                              (trap_cause == 64'd23);
  assign trap_htval = !trap_is_guest_page ? 64'd0
                      : head_exc_trap
                        ? ((lq_xl_htval_valid_q &&
                            (lq_xl_htval_idx_q == rob_head_index[0]) &&
                            (lq_xl_htval_gen_q == rob_head_gen[0]))
                           ? lq_xl_htval_q : 64'd0)
                        : (sys_trap_take ? sys_trap_htval_q : 64'd0);
  assign trap_htinst = !trap_is_guest_page ? 64'd0
                       : head_exc_trap
                         ? ((lq_xl_htval_valid_q &&
                             lq_xl_htval_idx_q == rob_head_index[0] &&
                             lq_xl_htval_gen_q == rob_head_gen[0])
                            ? lq_xl_htinst_q : 64'd0)
                         : (sys_trap_take ? sys_trap_htinst_q : 64'd0);
  assign trap_gva = rob_head_valid[0] && h_guest_mem[rob_head_index[0]] &&
                    (trap_cause == 4 || trap_cause == 5 || trap_cause == 13 ||
                     trap_cause == 21 || trap_cause == 6 || trap_cause == 7 ||
                     trap_cause == 15 || trap_cause == 23);

  assign csr_trap_valid = trap_decision;

  // The legal boundary the interrupt unit is allowed to offer a trap at. It is
  // *not* a trap already being taken, not a redirect in flight, not a system
  // macro waiting to be resolved (the CSR access owns the boundary), not a WFI
  // halt, and the head must exist. A synchronous exception at the head is
  // excluded too: the instruction's own fault is taken first, and the interrupt
  // is offered again at the handler's first boundary.
  //
  // I-038 adds one more conjunct: no device transaction may be in flight. A
  // device load is issued from the head, so an interrupt taken at the head while
  // its access is in the memory system would retire *nothing* for that access --
  // the device's side effect would have happened for an instruction that never
  // commits. Blocking the interrupt until the access completes makes the
  // side effect and the commit the same instruction again. The window is the
  // access latency, and the load's own fault path is unaffected: an error
  // response arrives as the head's exception, which `head_exc_trap` takes.
  assign core_can_trap = rob_head_valid[0] && !rob_head_exc[0] && !sys_head &&
                         !(CORE_VEC_VIQ ? vec_at_head : vec_valid_q) &&
                         !rob_head_replay_c && !cvm_smc_replay_pend_w && !rob_head0_cvm_no_irq_w &&
                         !pair_st_drain_hit_c &&
                         !redirect_valid && !recovering && !wfi_halt &&
                         !dev_ser_busy && !uv_mir_wr_nonempty_c;

  // Retirement is suppressed in the cycle a trap is decided, for the interrupt's
  // sake: a completed instruction at the head would otherwise retire in the same
  // cycle the interrupt was taken, and mepc would name an instruction that had
  // already committed. (`rob_head_ready` already excludes the exceptional case.)
  //
  // The FP-state conjunct (`fp_fs_trap_now`) is the scalar half of the FS
  // legality rule: the retiring head is an FP-state instruction (arithmetic,
  // move, load or store -- `fp_state_dep_mem`) and FP state is Off. The check
  // lives at this boundary and nowhere earlier because it must not be decided
  // from stale state: an older `csrw mstatus` that flips FS (either direction)
  // retires strictly before this head, so here the field is the value the FP
  // instruction's own architectural point must see. Suppression keeps every
  // effect reversible: the store authorisation (and with it the drain) is this
  // same retirement, the FP destination commits only at it, and the
  // completion's flags merge only with its ack.
  // The scalar FP-state Off check, evaluated at the ROB head. It does not
  // wait for the instruction to complete: an FP load must be refused *before*
  // its memory authorization, and once the FP-state instruction is the head,
  // every older mstatus write has retired, so the field is architectural and
  // the trap is due now. The store's translation and PMP decisions keep
  // priority for a store head (their own branches take it), and the existing
  // suppression terms still hold retirement so the redirect names the
  // instruction's own PC.
  assign vs_state_off_c      = (csr_mstatus_vs == 2'b00) ||
                               (csr_v && (csr_vsstatus[10:9] == 2'b00));
  assign fp_load_state_off_c = (CORE_UVRF_EN && cvm_overlay_fp_vec_c)
                             ? ((rob_uv_any_fp80_bank_q[rob_head_index[0]] && fp_state_off_c) ||
                                (rob_uv_any_vs_bank_q[rob_head_index[0]] && vs_state_off_c))
                             : fp_state_off_c;
  logic fp_fs_trap_now;
  assign fp_fs_trap_now = !trap_decision && !cvm_smc_replay_pend_w &&
                          !store0_pmp_deny_c && !st_lane0_blocks_c &&
                          !store0_xl_fault_c &&
                          rob_head_valid[0] && !rob_head_exc[0] &&
                          !sys_head && !(CORE_VEC_VIQ ? vec_at_head : vec_valid_q) &&
                          !redirect_valid && !recovering &&
                          ((CORE_UVRF_EN && cvm_overlay_fp_vec_c)
                           ? ((fp_state_dep_mem[rob_head_index[0]] &&
                               ((rob_uv_any_fp80_bank_q[rob_head_index[0]] && fp_state_off_c) ||
                                (rob_uv_any_vs_bank_q[rob_head_index[0]] && vs_state_off_c))) ||
                              (rob_ext_persist_dep_q[rob_head_index[0]] && fp_state_off_c))
                           : (fp_state_dep_mem[rob_head_index[0]] && fp_state_off_c));

  // W4 v4.0: Commit-point 4-cycle CHIMERA.UEXIT (strictly U-mode guest non-privileged exit;
  // page faults, PMP, I08 bounds, UOP_SYSTEM, CFI, VS/FS==Off, and IRQs ALWAYS trap to S/M!)
  assign uexit_head0_raw_c = rob_head_valid[0] && !rob_head_exc[0] &&
                             (rob_cvm_is_uexit_q[rob_head_index[0]] ||
                              rob_omni_guard_uexit_q[rob_head_index[0]]);
  assign uexit_head0_fire_c = uexit_head0_raw_c && uexit_hw_en_c &&
                              !trap_decision && !rob_head_replay_c && !cvm_smc_replay_pend_w &&
                              !store0_pmp_deny_c && !st_lane0_blocks_c && !store0_xl_fault_c &&
                              !fp_fs_trap_now && !cfi_lpad_trap_now_c &&
                              !redirect_valid && !recovering && !uv_mir_wr_nonempty_c;
  assign uexit_fallback_trap_now_c = uexit_head0_raw_c && !uexit_hw_en_c &&
                                     !trap_decision && !rob_head_replay_c && !cvm_smc_replay_pend_w &&
                                     !store0_pmp_deny_c && !st_lane0_blocks_c && !store0_xl_fault_c &&
                                     !fp_fs_trap_now && !cfi_lpad_trap_now_c &&
                                     !redirect_valid && !recovering;
  assign uexit_commit_fire_c = rob_retire_ack[0] && uexit_head0_fire_c;
  assign uexit_pc_c          = rob_head0_true_pc_c;
  assign uexit_info_c        = rob_omni_guard_uexit_q[rob_head_index[0]]
                               ? {16'd0, rob_omni_guard_tval_q[rob_head_index[0]],
                                  4'd0, rob_cvm_uexit_glen_q[rob_head_index[0]],
                                  8'h11, csr_scfg_chimera[10:3], 7'd0, 1'b1}
                               : {rob_cvm_uexit_raw_q[rob_head_index[0]],
                                  4'd0, rob_cvm_uexit_glen_q[rob_head_index[0]],
                                  rob_cvm_uexit_reason_q[rob_head_index[0]],
                                  csr_scfg_chimera[10:3], 7'd0, 1'b1};

  // Wave 22 + Wave 23 (P0-2C): Forward-edge Zicfilp landing-pad check at ROB head
  // (evaluated before retirement so missing/mismatched LPAD traps cause=18/tval=2,
  // while instruction access/page faults `sys_fetch_fault_q` keep strict spec priority
  // and preserve mstatus.MPELP / sstatus.SPELP across synchronous traps).
  assign cfi_lpad_trap_now_c =
      !trap_decision && !rob_head_replay_c && !cvm_smc_replay_pend_w &&
      !store0_pmp_deny_c && !st_lane0_blocks_c && !store0_xl_fault_c &&
      !fp_fs_trap_now && !redirect_valid && !recovering &&
      !(sys_head && (sys_mret_q || sys_sret_q || sys_fetch_fault_q)) &&
      !rob_is_fetch_fault_mem[rob_head_index[0]] &&
      rob_head_valid[0] && !rob_head_exc[0] &&
      cfi_lpe_en_eff_c && cfi_elp_state_w &&
      (!head0_is_lpad_c ||
       ((head0_lpad_imm20_c != 20'd0) && (arch_x7_q[31:12] != head0_lpad_imm20_c)));

  // W4 v3.1 Phase 4B (P0-1): Same-privilege U->U 1-cycle atomic x2<->e6 mode switch (CALL_NATIVE / CHIMERA.RET)
  // Strictly U-mode && V==0 && scfg_chimera.en==1; CALL_NATIVE requires active guest mode (mode_key!=0)
  // and saved_mode==0 (no double-nesting); CHIMERA.RET requires native mode (mode_key==0) and saved_mode!=0!
  assign call_native_hw_ok_c     = (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_U) && !csr_v &&
                                   csr_scfg_chimera[0] &&
                                   (csr_scfg_chimera[10:3] != 8'd0) &&
                                   (csr_uchimera_saved_mode == 8'd0);
  assign chimera_ret_hw_ok_c     = (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_U) && !csr_v &&
                                   csr_scfg_chimera[0] &&
                                   (csr_scfg_chimera[10:3] == 8'd0) &&
                                   (csr_uchimera_saved_mode != 8'd0);
  assign call_native_head0_raw_c = rob_head_valid[0] && !rob_head_exc[0] &&
                                   rob_is_call_native_q[rob_head_index[0]];
  assign chimera_ret_head0_raw_c = rob_head_valid[0] && !rob_head_exc[0] &&
                                   rob_is_chimera_ret_q[rob_head_index[0]];
  assign call_ret_head0_raw_c    = call_native_head0_raw_c || chimera_ret_head0_raw_c;
  assign call_native_head0_fire_c = call_native_head0_raw_c && call_native_hw_ok_c &&
                                    !trap_decision && !rob_head_replay_c && !cvm_smc_replay_pend_w &&
                                    !store0_pmp_deny_c && !st_lane0_blocks_c && !store0_xl_fault_c &&
                                    !fp_fs_trap_now && !cfi_lpad_trap_now_c &&
                                    !redirect_valid && !recovering && !uv_mir_wr_nonempty_c;
  assign chimera_ret_head0_fire_c = chimera_ret_head0_raw_c && chimera_ret_hw_ok_c &&
                                    !trap_decision && !rob_head_replay_c && !cvm_smc_replay_pend_w &&
                                    !store0_pmp_deny_c && !st_lane0_blocks_c && !store0_xl_fault_c &&
                                    !fp_fs_trap_now && !cfi_lpad_trap_now_c &&
                                    !redirect_valid && !recovering && !uv_mir_wr_nonempty_c;
  assign call_ret_trap_now_c      = ((call_native_head0_raw_c && !call_native_hw_ok_c) ||
                                     (chimera_ret_head0_raw_c && !chimera_ret_hw_ok_c)) &&
                                    !trap_decision && !rob_head_replay_c && !cvm_smc_replay_pend_w &&
                                    !store0_pmp_deny_c && !st_lane0_blocks_c && !store0_xl_fault_c &&
                                    !fp_fs_trap_now && !cfi_lpad_trap_now_c &&
                                    !redirect_valid && !recovering;
  assign call_native_commit_fire_c = rob_retire_ack[0] && call_native_head0_fire_c;
  assign chimera_ret_commit_fire_c = rob_retire_ack[0] && chimera_ret_head0_fire_c;
  assign call_native_ret_pc_c      = rob_head0_true_pc_c +
                                     (cvm_active_c ? {60'd0, rob_cvm_uexit_glen_q[rob_head_index[0]]}
                                                   : {61'd0, desc_len[0]});
  assign call_ret_target_pc_c      = call_native_head0_fire_c
                                   ? {rob_call_tgt_q[rob_head_index[0]][63:1], 1'b0}
                                   : (rob_call_ret_use_rs1_q[rob_head_index[0]]
                                      ? rob_call_tgt_q[rob_head_index[0]]
                                      : csr_uchimera_ret_pc);

  // W4 v3.1 Phase 4B (P0-4 + R2-P0-1 + R2-P1-1):
  // Generalized 4-wide multi-uop LDP/LDM/STP/STM atomic commit & strict in-order fault priority.
  always_comb begin : p_pair_rob_views
    for (int unsigned l = 0; l < PAIR_ST_MAX; l++) begin
      rh_valid_v[l]    = 1'b0;
      rh_ready_v[l]    = 1'b0;
      rh_exc_v[l]      = 1'b0;
      rh_is_store_v[l] = 1'b0;
      rh_is_load_v[l]  = 1'b0;
      rh_is_spec_v[l]  = 1'b0;
      rh_idx_v[l]      = {CORE_IDX_W{1'b0}};
      rh_gen_v[l]      = {CORE_RGEN_W{1'b0}};
      rh_sqid_v[l]     = {CORE_MEM_ID_W{1'b0}};
      rh_cause_v[l]    = {CORE_XLEN{1'b0}};
      rh_tval_v[l]     = {CORE_XLEN{1'b0}};
      rh_fp_off_v[l]   = 1'b0;
    end
    for (int unsigned l = 0; l < CORE_RET_N; l++) begin
      if (l < PAIR_ST_MAX) begin
        rh_valid_v[l]    = rob_head_valid[l];
        rh_ready_v[l]    = rob_head_ready[l];
        rh_exc_v[l]      = rob_head_exc[l];
        rh_is_store_v[l] = desc_is_store[l];
        rh_is_load_v[l]  = rob_cvm_is_load_q[rob_head_index[l]];
        rh_is_spec_v[l]  = desc_special[l];
        rh_idx_v[l]      = rob_head_index[l];
        rh_gen_v[l]      = rob_head_gen[l];
        rh_sqid_v[l]     = sq_commit_id[l];
        rh_cause_v[l]    = pay_exc_cause_vec[l];
        rh_tval_v[l]     = pay_exc_tval_vec[l];
        rh_fp_off_v[l]   = (CORE_UVRF_EN && cvm_overlay_fp_vec_c)
                         ? ((fp_state_dep_mem[rob_head_index[l]] &&
                             ((rob_uv_any_fp80_bank_q[rob_head_index[l]] && fp_state_off_c) ||
                              (rob_uv_any_vs_bank_q[rob_head_index[l]] && vs_state_off_c))) ||
                            (fp_state_off_c && rob_ext_persist_dep_q[rob_head_index[l]]))
                         : (fp_state_off_c && fp_state_dep_mem[rob_head_index[l]]);
      end
    end
  end

  logic pair_ld_found_end_c;
  always_comb begin : p_pair_ld_detect
    logic       ok_v, found_end_v, wait_alloc_v;
    logic [1:0] end_l_v;
    ok_v         = CORE_PAIR_MEM_EN && rh_valid_v[0] && !rh_exc_v[0] &&
                   rob_cvm_pair_head_q[rh_idx_v[0]] && rh_is_load_v[0];
    found_end_v  = 1'b0;
    wait_alloc_v = 1'b0;
    end_l_v      = 2'd1;
    for (int unsigned l = 1; l < PAIR_ST_MAX; l++) begin
      if (ok_v && !found_end_v && !wait_alloc_v) begin
        if (l >= CORE_RET_N) begin
          ok_v = 1'b0;
        end else if (!rh_valid_v[l]) begin
          wait_alloc_v = 1'b1;
        end else if (rob_cvm_gfirst_w[rh_idx_v[l]]) begin
          ok_v = 1'b0;
        end else if (rh_is_load_v[l]) begin
          if (rob_cvm_glast_w[rh_idx_v[l]]) begin
            found_end_v = 1'b1;
            end_l_v     = l[1:0];
          end
        end else if (rob_cvm_glast_w[rh_idx_v[l]] && !rh_is_store_v[l] && !rh_is_spec_v[l] && (l >= 2)) begin
          // Trailing pure-ALU post-index base writeback (e.g. LDP + ADDI base, base, +16)
          found_end_v = 1'b1;
          end_l_v     = l[1:0];
        end else begin
          ok_v = 1'b0;
        end
      end
    end
    // If all 4 ROB head lanes are valid and glast==0 (5+ uop macro), release cleanly to avoid deadlock.
    if (ok_v && !found_end_v && !wait_alloc_v) begin
      ok_v = 1'b0;
    end
    pair_ld_head0_c     = ok_v;
    pair_ld_end_c       = end_l_v;
    pair_ld_found_end_c = ok_v && found_end_v;
  end

  always_comb begin : p_pair_ld_ctrl
    logic       prefix_ok_v;
    logic       trap_v, trap_fp_v;
    logic [1:0] trap_l_v;
    logic [3:0] allow_v;
    logic [3:0] lane_zrep_v;
    for (int unsigned l = 0; l < PAIR_ST_MAX; l++) begin
      lane_zrep_v[l] = ztso_replay_eff_v_c && (ztso_replay_eff_rob_c == rh_idx_v[l]);
    end

    // Strict program-order completion & fault priority (R2-P1-1):
    // Lane j>0 may ONLY raise a trap (or unblock serialized/Ztso execution) after ALL older
    // lanes 0..j-1 have completed cleanly (rh_ready_v && !rh_exc_v && !rh_fp_off_v && !zrep)!
    prefix_ok_v = pair_ld_head0_c && rh_ready_v[0] && !rh_exc_v[0] && !fp_fs_trap_now && !lane_zrep_v[0];
    trap_v      = 1'b0;
    trap_fp_v   = 1'b0;
    trap_l_v    = 2'd1;
    allow_v     = 4'b0000;
    for (int unsigned l = 1; l < PAIR_ST_MAX; l++) begin
      if (pair_ld_found_end_c && (l[1:0] <= pair_ld_end_c)) begin
        if (prefix_ok_v && rh_valid_v[l]) begin
          allow_v[l] = !ztso_replay_pend_q && !cvm_smc_replay_pend_w &&
                       !trap_decision && !fp_fs_trap_now && !cfi_lpad_trap_now_c;
          if (!trap_v) begin
            if (rh_exc_v[l]) begin
              trap_v      = 1'b1;
              trap_fp_v   = 1'b0;
              trap_l_v    = l[1:0];
              prefix_ok_v = 1'b0;
            end else if (rh_fp_off_v[l]) begin
              trap_v      = 1'b1;
              trap_fp_v   = 1'b1;
              trap_l_v    = l[1:0];
              prefix_ok_v = 1'b0;
            end else if (!rh_ready_v[l]) begin
              prefix_ok_v = 1'b0;
            end else if (lane_zrep_v[l]) begin
              prefix_ok_v = 1'b0;
            end
          end
        end else begin
          prefix_ok_v = 1'b0;
        end
      end
    end
    pair_ld_all_ready_c   = pair_ld_found_end_c && prefix_ok_v;
    pair_ld_hold0_c       = pair_ld_head0_c && (!pair_ld_all_ready_c || csr_irq_imminent);
    pair_ld_trap_lane_c   = trap_l_v;
    pair_ld_trap_fp_off_c = trap_fp_v;
    pair_ld_allow_lane_c  = allow_v;
    pair_ld_trap_now_c    = pair_ld_found_end_c && trap_v &&
                            !trap_decision && !rob_head_replay_c && !cvm_smc_replay_pend_w &&
                            !store0_pmp_deny_c && !st_lane0_blocks_c && !store0_xl_fault_c &&
                            !fp_fs_trap_now && !cfi_lpad_trap_now_c &&
                            !uexit_fallback_trap_now_c && !call_ret_trap_now_c &&
                            !redirect_valid && !recovering;
  end

  // Generalized 4-wide multi-uop STP/STM atomic preflight + commit-drain detector (R2-P0-1)
  assign pair_st_drain_hit_c = CORE_PAIR_MEM_EN && (pair_st_commit_rem_q != 3'd0) &&
                               rh_valid_v[0] && rh_is_store_v[0] &&
                               (pair_st_ridx_q[pair_st_commit_pos_q] == rh_idx_v[0]) &&
                               (pair_st_rgen_q[pair_st_commit_pos_q] == rh_gen_v[0]);

  always_comb begin : p_pair_st_detect
    logic       ok_v, found_end_v, wait_alloc_v, has_wb_v;
    logic [2:0] nst_v;
    logic [1:0] end_l_v;
    ok_v         = CORE_PAIR_MEM_EN && !pair_st_drain_hit_c && rh_valid_v[0] && !rh_exc_v[0] &&
                   rob_cvm_pair_head_q[rh_idx_v[0]] && rh_is_store_v[0];
    found_end_v  = 1'b0;
    wait_alloc_v = 1'b0;
    has_wb_v     = 1'b0;
    nst_v        = 3'd1;
    end_l_v      = 2'd1;
    for (int unsigned l = 1; l < PAIR_ST_MAX; l++) begin
      if (ok_v && !found_end_v && !wait_alloc_v) begin
        if (l >= CORE_RET_N) begin
          ok_v = 1'b0;
        end else if (!rh_valid_v[l]) begin
          wait_alloc_v = 1'b1;
        end else if (rob_cvm_gfirst_w[rh_idx_v[l]]) begin
          ok_v = 1'b0;
        end else if (rh_is_store_v[l]) begin
          nst_v = nst_v + 3'd1;
          if (rob_cvm_glast_w[rh_idx_v[l]]) begin
            found_end_v = 1'b1;
            end_l_v     = l[1:0];
          end
        end else if (rob_cvm_glast_w[rh_idx_v[l]] && !rh_is_load_v[l] && !rh_is_spec_v[l] && (nst_v >= 3'd2)) begin
          // Trailing pure-ALU post-index base writeback (e.g. STP + ADDI base, base, +16)
          found_end_v = 1'b1;
          has_wb_v    = 1'b1;
          end_l_v     = l[1:0];
        end else begin
          ok_v = 1'b0;
        end
      end
    end
    if (ok_v && !found_end_v && !wait_alloc_v) begin
      ok_v = 1'b0;
    end
    if (ok_v && found_end_v && (nst_v < 3'd2)) begin
      ok_v = 1'b0;
    end
    pair_st_head0_c      = ok_v;
    pair_st_nst_c        = nst_v;
    pair_st_end_c        = end_l_v;
    pair_st_has_alu_wb_c = ok_v && found_end_v && has_wb_v;
    pair_st_wait_alloc_c = ok_v && wait_alloc_v;
  end

  assign st_chk_lane_c = (pair_st_head0_c && !pair_st_wait_alloc_c && (pair_st_chk_cnt_q < pair_st_nst_c))
                       ? pair_st_chk_cnt_q[1:0] : 2'd0;
  assign st_chk_en_c   = !pair_st_drain_hit_c &&
                         (pair_st_head0_c
                          ? (!pair_st_wait_alloc_c && (pair_st_chk_cnt_q < pair_st_nst_c) &&
                             rh_valid_v[st_chk_lane_c] && rh_ready_v[st_chk_lane_c] && !rh_exc_v[st_chk_lane_c] &&
                             sq_pay_ready_vec[st_chk_lane_c] &&
                             ((st_chk_lane_c == 2'd0) ||
                              (sq_pay_id_vec[st_chk_lane_c] == rh_sqid_v[st_chk_lane_c])))
                          : (rob_head_valid[0] && desc_is_store[0] && ret_req[0] && sq_pay_ready_vec[0]));
  assign st_cur_rob_exc_c = pair_st_head0_c && !pair_st_wait_alloc_c &&
                            (pair_st_chk_cnt_q != 3'd0) && (pair_st_chk_cnt_q < pair_st_nst_c) &&
                            rh_valid_v[st_chk_lane_c] && rh_exc_v[st_chk_lane_c];
  assign st_cur_fp_off_c  = pair_st_head0_c && !pair_st_wait_alloc_c &&
                            (pair_st_chk_cnt_q != 3'd0) && (pair_st_chk_cnt_q < pair_st_nst_c) &&
                            rh_valid_v[st_chk_lane_c] && !rh_exc_v[st_chk_lane_c] &&
                            rh_fp_off_v[st_chk_lane_c];
  assign st_chk_va0_c     = sq_pay_addr_vec[st_chk_lane_c];
  assign st_chk_size_c    = sq_pay_size_vec[st_chk_lane_c];
  assign st_chk_bytes_c   = 4'(mosaic_uop_pkg::size_bytes(st_chk_size_c));
  assign st_chk_xl_en_c   = (st_chk_lane_c == 2'd0) ? (h_store_c ? h_context_paged_c : xlate_active_c)
                                                    : xlate_active_c;
  assign st_chk_cross_c   = st_chk_xl_en_c && !st_chk_size_c[2] &&
                            core_pmp_cross_base_page(st_chk_va0_c, st_chk_bytes_c, pg16k_pmp_eff_c);
  assign st_chk_va1_c     = core_next_base_page(st_chk_va0_c, pg16k_pmp_eff_c);
  assign st_chk_lo_bytes_c = 4'd8 - {1'b0, st_chk_va0_c[2:0]};
  assign st_chk_hi_bytes_c = st_chk_bytes_c - st_chk_lo_bytes_c;
  assign st_xpg_match_c   = st_chk_en_c && st_chk_cross_c && st_xpg_p0_ok_q &&
                            (st_xpg_ridx_q == rh_idx_v[st_chk_lane_c]) &&
                            (st_xpg_rgen_q == rh_gen_v[st_chk_lane_c]);
  assign st_xpg_hold0_c   = !pair_st_head0_c && !pair_st_drain_hit_c &&
                            st_chk_en_c && st_chk_cross_c && !st_xpg_match_c;

  assign st_cur_pass_c    = st_chk_en_c && !st_want_cur_c && !st_chk_pmp_need_c &&
                            !st_xl_fault_cur_c && !st_chk_pmp_deny_c &&
                            !st_cur_fp_off_c &&
                            ((st_chk_lane_c != 2'd0) || (!fp_fs_trap_now && !cfi_lpad_trap_now_c)) &&
                            !trap_decision && !rob_head_replay_c && !cvm_smc_replay_pend_w &&
                            !redirect_valid && !recovering;

  assign pair_st_wb_fp_off_c = pair_st_has_alu_wb_c && rh_valid_v[pair_st_end_c] &&
                               !rh_exc_v[pair_st_end_c] && rh_fp_off_v[pair_st_end_c];
  assign pair_st_wb_trap_c   = pair_st_head0_c && !pair_st_wait_alloc_c &&
                               (pair_st_chk_cnt_q == pair_st_nst_c) && pair_st_has_alu_wb_c &&
                               rh_valid_v[pair_st_end_c] &&
                               (rh_exc_v[pair_st_end_c] || pair_st_wb_fp_off_c);
  assign pair_st_all_ready_c = pair_st_head0_c && !pair_st_wait_alloc_c &&
                               (pair_st_chk_cnt_q == pair_st_nst_c) &&
                               (!pair_st_has_alu_wb_c ||
                                (rh_valid_v[pair_st_end_c] && rh_ready_v[pair_st_end_c] &&
                                 !rh_exc_v[pair_st_end_c] && !pair_st_wb_fp_off_c));
  assign pair_st_hold0_c     = pair_st_head0_c && (!pair_st_all_ready_c || csr_irq_imminent);
  assign pair_st_trap_now_c  = pair_st_head0_c && !pair_st_wait_alloc_c &&
                               (((pair_st_chk_cnt_q != 3'd0) && (pair_st_chk_cnt_q < pair_st_nst_c) &&
                                 (st_cur_rob_exc_c || st_cur_fp_off_c ||
                                  st_xl_fault_cur_c || st_chk_pmp_deny_c)) ||
                                pair_st_wb_trap_c) &&
                               !trap_decision && !rob_head_replay_c && !cvm_smc_replay_pend_w &&
                               !redirect_valid && !recovering;

  assign ret_req_gated[0] = ret_req[0] && !trap_decision && !rob_head_replay_c &&
                         !cvm_smc_replay_pend_w &&
                         !store0_pmp_deny_c &&
                         !st_lane0_blocks_c && !store0_xl_fault_c &&
                         !st_xpg_hold0_c &&
                         !fp_fs_trap_now && !cfi_lpad_trap_now_c &&
                         !uexit_fallback_trap_now_c && !call_ret_trap_now_c &&
                         !pair_ld_hold0_c && !pair_st_hold0_c &&
                         !((uexit_head0_raw_c || call_ret_head0_raw_c) && uv_mir_wr_nonempty_c) &&
                         !(uv_v31_wbq_hold_c &&
                           (fp_dst_mem[rob_head_index[0]] ||
                            (sys_head && sys_csr_writes_q && (sys_csr_addr_q == 12'h5C0)))) &&
                         !(CORE_UVRF_EN && cvm_overlay_fp_vec_c &&
                           rob_ext_persist_wr_q[rob_head_index[0]] &&
                           (cas_prf_rd_en_c || uv_mir_wr_full_c)) &&
                         !redirect_valid &&
                         !(fe_bpu_en_i && fe_head0_wait_res_c) &&
                         !(desc_is_store[0] && !sq_pay0_ready);

  // The redirect request. A trap acts immediately (the trapping entry does not
  // retire); an MRET or a FENCE.I acts through the ordinary head-retire gate, in
  // the cycle the instruction retires.
  //
  // FENCE.I re-enters the pipeline at the instruction after itself (pc + 4). It
  // is a *system* redirect -- `sys_redirect_kill` -- so the front end, the decode
  // buffer, the clusters, both memory queues and the rename state are all torn
  // down and rebuilt from the committed boundary, exactly as they are for a trap.
  // That teardown is the invalidation: every instruction the fetch unit had
  // already delivered (in the decode buffer, in dispatch, in the pipeline) is
  // discarded, and the fetch that follows is a fresh one with the redirect's
  // epoch. See results/reports/I-037-fence.md.
  // Wave 22 + W4 v3.0: Redirect to PC+4 on committed writes to mseccfg (0x747), mcfg_mmu (0x7c2),
  // hcfg_mmu (0x6c0), hptw_guest_fmt (0x6c1), or scfg_chimera (0x5c0) so prefetched instructions
  // immediately obey updated Smepmp permissions, 4KB/16KB granules, PTW format, or Chimera fetch mode.
  logic sys_w22_redir_csr_c;
  assign sys_w22_redir_csr_c = ENABLE_W22_CSRS && sys_head && sys_csr_writes_q &&
                               ((sys_csr_addr_q == 12'h747) ||
                                (sys_csr_addr_q == 12'h7c2) ||
                                (sys_csr_addr_q == 12'h7c8) ||
                                (sys_csr_addr_q == 12'h7c9) ||
                                (sys_csr_addr_q == 12'h7ca) ||
                                (sys_csr_addr_q == 12'h6c0) ||
                                (sys_csr_addr_q == 12'h6c1) ||
                                (sys_csr_addr_q == 12'h6c2) ||
                                (sys_csr_addr_q == 12'h6c3) ||
                                (sys_csr_addr_q == 12'h6c4) ||
                                (sys_csr_addr_q == 12'h5c0) ||
                                (sys_csr_addr_q == 12'h5c8) ||
                                (sys_csr_addr_q == 12'h5c9) ||
                                (sys_csr_addr_q == 12'h5ca));
`ifdef MOSAIC_CORE_MUTANT_FENCEI_SKIP
  // NEGATIVE CONTROL: FENCE.I resumes one instruction too far, so the first
  // instruction after it is skipped. A legitimate instruction is lost -- a wrong
  // retirement stream, not a hang.
  assign sys_redir_pc = v31_smt_tb_fault_contain_c ? v31_ta_arch_pc_w
                      : (rob_head_replay_c ? rob_head0_true_pc_c
                      : (trap_decision ? csr_trap_target
                      : (uexit_head0_fire_c ? csr_uchimera_handler
                      : ((call_native_head0_fire_c || chimera_ret_head0_fire_c) ? call_ret_target_pc_c
                                       : (sys_fence_i_q ? (rob_head_pc[0] + CORE_XLEN'(8))
                                                        : ((sys_sfence_vma_q || sys_sinval_vma_q || sys_hfence_vvma_q || sys_hfence_gvma_q || sys_w22_redir_csr_c) ? (rob_head_pc[0] + CORE_XLEN'(4))
                                                         : (sys_sret_q ? csr_sret_target
                                                                       : csr_mret_target)))))));
`elsif MOSAIC_CORE_MUTANT_MRET_PC_WRONG
  // NEGATIVE CONTROL: MRET returns to the instruction after mepc. The failing
  // program's interrupt round trip then resumes one instruction late.
  assign sys_redir_pc = v31_smt_tb_fault_contain_c ? v31_ta_arch_pc_w
                      : (rob_head_replay_c ? rob_head0_true_pc_c
                      : (trap_decision ? csr_trap_target
                      : (uexit_head0_fire_c ? csr_uchimera_handler
                      : ((call_native_head0_fire_c || chimera_ret_head0_fire_c) ? call_ret_target_pc_c
                                       : (sys_fence_i_q ? (rob_head_pc[0] + CORE_XLEN'(4))
                                                        : ((sys_sfence_vma_q || sys_sinval_vma_q || sys_hfence_vvma_q || sys_hfence_gvma_q || sys_w22_redir_csr_c) ? (rob_head_pc[0] + CORE_XLEN'(4))
                                                         : (sys_sret_q ? (csr_sret_target + CORE_XLEN'(4))
                                                                       : (csr_mret_target + CORE_XLEN'(4)))))))));
`else
  assign sys_redir_pc = v31_smt_tb_fault_contain_c ? v31_ta_arch_pc_w
                      : (rob_head_replay_c ? rob_head0_true_pc_c
                      : (trap_decision ? csr_trap_target
                      : (uexit_head0_fire_c ? csr_uchimera_handler
                      : ((call_native_head0_fire_c || chimera_ret_head0_fire_c) ? call_ret_target_pc_c
                                       : (sys_fence_i_q ? ((cvm_active_c && (rob_cvm_uexit_glen_q[rob_head_index[0]] != 4'd0))
                                                           ? (rob_head0_true_pc_c + {60'd0, rob_cvm_uexit_glen_q[rob_head_index[0]]})
                                                           : (rob_head_pc[0] + CORE_XLEN'(4)))
                                                        : ((sys_sfence_vma_q || sys_sinval_vma_q || sys_hfence_vvma_q || sys_hfence_gvma_q || sys_w22_redir_csr_c) ? (rob_head_pc[0] + CORE_XLEN'(4))
                                                         : (sys_sret_q ? csr_sret_target
                                                                       : csr_mret_target)))))));
`endif
`ifdef MOSAIC_CORE_MUTANT_FENCEI_NO_INVALIDATE
  // NEGATIVE CONTROL: FENCE.I completes like a plain fence and does *not*
  // redirect, so the front end keeps the instruction view it delivered before
  // the publishing store. The stale bytes the program patched execute, which is
  // the card's first failure mode.
  assign sys_redir_req_valid = rob_head_replay_c || trap_decision || uexit_head0_fire_c ||
                               call_native_head0_fire_c || chimera_ret_head0_fire_c ||
                               (sys_head && sys_mret_q) ||
                               (sys_head && sys_sret_q) || sys_w22_redir_csr_c;
`else
  assign sys_redir_req_valid = rob_head_replay_c || trap_decision || uexit_head0_fire_c ||
                               call_native_head0_fire_c || chimera_ret_head0_fire_c ||
                               (sys_head && sys_mret_q) ||
                               (sys_head && sys_sret_q) ||
                               (sys_head && sys_fence_i_q) ||
                               (sys_head && sys_sfence_vma_q) ||
                               (sys_head && sys_sinval_vma_q) ||
                               (sys_head && (sys_hfence_vvma_q || sys_hfence_gvma_q)) ||
                               sys_w22_redir_csr_c;
`endif
  assign sys_redir_act_now   = trap_decision || rob_head_replay_c;

  // -------------------------------------------------- the exception payload
  // Recorded when the completion that raised the exception is accepted by the
  // ROB, indexed by the slot it names and tagged with that slot's generation.
  // The system unit's own exception completion takes the port it is offered on,
  // so the payload is selected by the same "who owns port 3" rule the writeback
  // path uses -- there is no second arbitration to disagree with.
  // The LSU is the only producer of an exception completion (the system unit's
  // is empty by construction, above), so the payload is the LSU's -- and it is
  // taken in the cycle the writeback arbiter *accepts* it, not in the cycle the
  // arbiter publishes it. Those are different cycles: the arbiter holds one
  // completion per producer and publishes the lowest pending one, so the bus a
  // later cycle carries a *different* producer's event. Sampling the bus at
  // publish time captured the cause and tval of whatever happened to be offered
  // then, which is exactly the defect this ordering removes.
  logic exc_offer, exc_offer_st, exc_offer_st2, exc_offer_lq2;
  assign exc_offer     = lsu_wb_valid && lsu_wb_ready_int && !port3_taken_sys &&
                         lsu_wb_ev.exc.valid;
  assign exc_offer_st  = CORE_WB_HAS_ST_PORT && store_cmp_valid && store_wb_ready_int &&
                         store_wb_ev.exc.valid;
  assign exc_offer_st2 = CORE_WB_HAS_ST_PORT && CORE_DUAL_MEM && store2_cmp_valid &&
                         store2_wb_ready_int && store2_wb_ev.exc.valid;
  assign exc_offer_lq2 = CORE_DUAL_MEM && lq_result2_valid && lq_result2_ready &&
                         lq2_wb_ev.exc.valid;
  assign exc_cause_win = lsu_wb_ev.exc.cause;
  assign exc_tval_win  = lsu_wb_ev.exc.tval;
  assign exc_capture   = exc_offer;

  // Wave 20B Track 3: Single shared oldest-exception selection & update.
  // Replaces the `CORE_ROB_N`-entry (`64`/`128`) per-ROB `exc_cause_q` / `exc_tval_q`
  // / `exc_rec_gen_q` / `exc_rec_v_q` arrays (~8,704 FFs) with 1 generation-tagged
  // oldest-exception register (~140 FFs).
  logic                   exc_next_pend_c;
  logic [CORE_IDX_W-1:0]  exc_next_idx_c;
  logic [CORE_RGEN_W-1:0] exc_next_gen_c;
  logic [63:0]            exc_next_cause_c;
  logic [63:0]            exc_next_tval_c;

  always_comb begin : p_exc_oldest_sel
    logic                  win_v;
    logic [CORE_OCC_W-1:0] win_age_v;
    logic [CORE_IDX_W-1:0] win_idx_v;
    logic [CORE_RGEN_W-1:0] win_gen_v;
    logic [63:0]           win_cause_v, win_tval_v;
    logic                  pend_retired_v;

    pend_retired_v = 1'b0;
    for (int unsigned rl = 0; rl < CORE_RET_N; rl++) begin
      if (rob_retire_ack[rl] && (rob_head_index[rl] == exc_rob_idx_q)) begin
        pend_retired_v = 1'b1;
      end
    end

    win_v       = exc_pend_q && !rob_flush_pulse && !pend_retired_v &&
                  ({1'b0, CoreRobDist(exc_rob_idx_q, rob_head_index[0])} < rob_occupied) &&
                  !(br_rec_fire_c && br_rec_younger_mask_c[exc_rob_idx_q]) &&
                  (rob_slot_gen_q[exc_rob_idx_q] == exc_rob_gen_q);
    win_age_v   = {1'b0, CoreRobDist(exc_rob_idx_q, rob_head_index[0])};
    win_idx_v   = exc_rob_idx_q;
    win_gen_v   = exc_rob_gen_q;
    win_cause_v = exc_cause_q;
    win_tval_v  = exc_tval_q;

    if (!rob_flush_pulse) begin
      for (int unsigned k = 0; k < 5; k++) begin
        logic                   c_v;
        logic [CORE_IDX_W-1:0]  c_idx_v;
        logic [CORE_RGEN_W-1:0] c_gen_v;
        logic [63:0]            c_cause_v, c_tval_v;
        logic [CORE_OCC_W-1:0]  c_age_v;
        case (k)
          0: begin
            c_v       = exc_capture;
            c_idx_v   = lsu_wb_ev.id.rob_index;
            c_gen_v   = lsu_wb_ev.id.rob_gen;
            c_cause_v = exc_cause_win;
            c_tval_v  = exc_tval_win;
          end
          1: begin
            c_v       = exc_offer_st;
            c_idx_v   = store_wb_ev.id.rob_index;
            c_gen_v   = store_wb_ev.id.rob_gen;
            c_cause_v = store_wb_ev.exc.cause;
            c_tval_v  = store_wb_ev.exc.tval;
          end
          2: begin
            c_v       = exc_offer_st2;
            c_idx_v   = store2_wb_ev.id.rob_index;
            c_gen_v   = store2_wb_ev.id.rob_gen;
            c_cause_v = store2_wb_ev.exc.cause;
            c_tval_v  = store2_wb_ev.exc.tval;
          end
          3: begin
            c_v       = exc_offer_lq2;
            c_idx_v   = lq2_wb_ev.id.rob_index;
            c_gen_v   = lq2_wb_ev.id.rob_gen;
            c_cause_v = lq2_wb_ev.exc.cause;
            c_tval_v  = lq2_wb_ev.exc.tval;
          end
          default: begin
            c_v       = omni_exc_offer_c;
            c_idx_v   = omni_wb_ev_c.id.rob_index;
            c_gen_v   = omni_wb_ev_c.id.rob_gen;
            c_cause_v = omni_wb_ev_c.exc.cause;
            c_tval_v  = omni_wb_ev_c.exc.tval;
          end
        endcase
        c_age_v = {1'b0, CoreRobDist(c_idx_v, rob_head_index[0])};
        if (c_v && (c_age_v < rob_occupied) &&
            !(br_rec_fire_c && br_rec_younger_mask_c[c_idx_v]) &&
            (rob_slot_gen_q[c_idx_v] == c_gen_v)) begin
          if (!win_v || (c_age_v < win_age_v)) begin
            win_v       = 1'b1;
            win_age_v   = c_age_v;
            win_idx_v   = c_idx_v;
            win_gen_v   = c_gen_v;
            win_cause_v = c_cause_v;
            win_tval_v  = c_tval_v;
          end
        end
      end

      if (!br_rec_fire_c) begin
        for (int unsigned lane = 0; lane < CORE_ALLOC_N; lane++) begin
          if (desc_wr_valid[lane] && dbuf_ctl[lane].illegal) begin
            logic [CORE_OCC_W-1:0] a_age_v;
            a_age_v = rob_occupied + CORE_OCC_W'(lane);
            if (!win_v || (a_age_v < win_age_v)) begin
              win_v       = 1'b1;
              win_age_v   = a_age_v;
              win_idx_v   = desc_wr_index[lane];
              win_gen_v   = rob_alloc_gen[lane];
              win_cause_v = mosaic_pkg::EXC_ILLEGAL_INSN;
              win_tval_v  = CORE_XLEN'(dbuf_bits[lane]);
            end
          end
        end
      end
    end

    exc_next_pend_c  = win_v;
    exc_next_idx_c   = win_idx_v;
    exc_next_gen_c   = win_gen_v;
    exc_next_cause_c = win_cause_v;
    exc_next_tval_c  = win_tval_v;
  end

  always_ff @(posedge clk) begin : exc_payload_ff
    if (exc_next_pend_c &&
        (!exc_pend_q || (exc_next_idx_c != exc_rob_idx_q) || (exc_next_gen_c != exc_rob_gen_q))) begin
      exc_rob_idx_q <= exc_next_idx_c;
      exc_rob_gen_q <= exc_next_gen_c;
      exc_cause_q   <= exc_next_cause_c;
      exc_tval_q    <= exc_next_tval_c;
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      exc_pend_q         <= 1'b0;
      sys_valid_q        <= 1'b0;
      sys_index_q        <= {CORE_IDX_W{1'b0}};
      sys_gen_q          <= {CORE_RGEN_W{1'b0}};
      sys_uop_q          <= {CORE_UOP_W{1'b0}};
      sys_csr_addr_q     <= 12'd0;
      sys_csr_op_q       <= mosaic_pkg::CSR_NONE;
      sys_csr_reads_q    <= 1'b0;
      sys_csr_writes_q   <= 1'b0;
      sys_ecall_q        <= 1'b0;
      sys_ebreak_q       <= 1'b0;
      sys_mret_q         <= 1'b0;
      sys_fetch_cause_q  <= mosaic_pkg::EXC_INSN_ACCESS[4:0];
      sys_wfi_q          <= 1'b0;
      sys_fence_q        <= 1'b0;
      sys_fence_i_q      <= 1'b0;
      sys_sfence_vma_q      <= 1'b0;
      sys_sinval_vma_q      <= 1'b0;
      sys_sfence_w_inval_q  <= 1'b0;
      sys_sfence_inval_ir_q <= 1'b0;
      sys_hfence_vvma_q <= 1'b0;
      sys_hfence_gvma_q <= 1'b0;
      sys_sfence_has_va_q   <= 1'b0;
      sys_sfence_has_asid_q <= 1'b0;
      sys_src1_q         <= {CORE_XLEN{1'b0}};
      sys_src2_q         <= {CORE_XLEN{1'b0}};
      sys_dst_tag_q      <= {CORE_TAG_W{1'b0}};
      sys_dst_gen_q      <= {CORE_IGEN_W{1'b0}};
      sys_dst_x0_q       <= 1'b1;
      sys_redirect_delay_q <= 1'b0;
      sys_wb_pending_q   <= 1'b0;
      trap_irq_prev      <= 1'b0;
      sys_trap_q           <= 1'b0;
      sys_trap_cause_q     <= {CORE_XLEN{1'b0}};
      sys_trap_htval_q     <= 64'd0;
      sys_trap_htinst_q    <= 64'd0;
      sys_trap_epc_delta_q <= 3'd0;
      sys_exec_ctr       <= 32'd0;
      exc_capture_ctr    <= 32'd0;
      exc_gen_mismatch_ctr <= 32'd0;
      trap_irq_ctr       <= 32'd0;
      sys_redirect_ctr   <= 32'd0;
      pmp_store_deny_ctr <= 32'd0;
    end else begin
      // An undecoded word carries its exception from allocation: cause 2,
      // tval = the ORIGINAL instruction encoding (the fetch unit delivers a
      // compressed word zero-extended, so this is the raw encoded bits the ISA
      // requires for a reserved compressed instruction). The slot's exc bit
      // came from dispatch's allocation exception, so head_exc_trap takes the
      // trap the moment the entry is the oldest instruction -- before any
      // execution, retirement or destination publication -- and the redirect then
      // discards the entry. Consolidated into this always_ff (alongside reset
      // and exc_capture) so exc_cause_q/exc_tval_q/exc_rec_gen_q have a single
      // sequential driver.
      exc_pend_q <= exc_next_pend_c;

      // The staging entry: filled with the inserted macro, freed when that macro
      // retires, and cleared outright by a redirect (whose flush discards
      // everything at and above the head -- which includes the staged macro
      // whenever a redirect is issued).
      if (redirect_valid || (br_rec_fire_c && sys_valid_q &&
                             CoreRobIsYounger(sys_index_q, rob_head_index[0], br_rec_keep_cnt_c))) begin
        sys_valid_q <= 1'b0;
      end else if (sys_valid_q && rob_retire_ack[0] && sys_head) begin
        sys_valid_q <= 1'b0;
      end else if (disp_sys_valid && sys_ins_ready_int && !disp_sys_is_vec) begin
        sys_valid_q      <= 1'b1;
        // The identity fields are the truncated uop id's own layout --
        // {rob_index, rob_gen, uop_index}, most significant first, exactly as
        // mosaic_uop_pkg defines it and as dispatch packs it.
        sys_index_q      <= disp_sys_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
        sys_gen_q        <= disp_sys_id[CORE_UOP_W +: CORE_RGEN_W];
        sys_uop_q        <= disp_sys_id[CORE_UOP_W-1:0];
        sys_csr_addr_q   <= disp_sys_csr_addr;
        sys_csr_op_q     <= mosaic_pkg::csr_op_e'(disp_sys_csr_op);
        sys_csr_reads_q  <= disp_sys_csr_reads;
        sys_csr_writes_q <= disp_sys_csr_writes;
        sys_ecall_q      <= disp_sys_is_ecall;
        sys_ebreak_q     <= disp_sys_is_ebreak;
        sys_mret_q       <= disp_sys_is_mret;
        sys_sret_q       <= disp_sys_is_sret;
        sys_wfi_q        <= disp_sys_is_wfi;
        sys_fetch_fault_q <= disp_sys_is_fetch_fault;
        sys_fetch_cause_q <= disp_sys_fetch_cause;
        sys_fence_q      <= disp_sys_is_fence;
        sys_fence_i_q    <= disp_sys_is_fence_i;
        sys_sfence_vma_q      <= disp_sys_is_sfence_vma;
        sys_sinval_vma_q      <= disp_sys_is_sinval_vma && !disp_sys_is_hfence_vvma &&
                                 !disp_sys_is_hfence_gvma && (disp_sys_csr_addr != 12'hF04);
        sys_sfence_w_inval_q  <= disp_sys_is_sfence_w_inval;
        sys_sfence_inval_ir_q <= disp_sys_is_sfence_inval_ir;
        sys_hfence_vvma_q <= disp_sys_is_hfence_vvma;
        sys_hfence_gvma_q <= disp_sys_is_hfence_gvma;
        sys_sfence_has_va_q   <= disp_sys_sfence_has_va;
        sys_sfence_has_asid_q <= disp_sys_sfence_has_asid;
        sys_src1_q       <= disp_sys_src1_val;
        sys_src2_q       <= disp_sys_src2_val;
        sys_dst_tag_q    <= disp_sys_dst_tag;
        sys_dst_gen_q    <= disp_sys_dst_gen;
        sys_dst_x0_q     <= disp_sys_dst_x0;
      end

      sys_redirect_delay_q <= arb_sys_redirect;
      trap_irq_prev        <= trap_is_irq;
      // The completion in flight: offered once, released when the macro leaves.
      if (redirect_valid || (sys_head && rob_retire_ack[0])) begin
        sys_wb_pending_q <= 1'b0;
      end else if (sys_wb_valid) begin
        sys_wb_pending_q <= 1'b1;
      end
      // The resolved trap is held until the redirect that takes it, and cleared
      // by that redirect like everything else at the head.
      if (redirect_valid || v31_smt_tb_fault_contain_c) begin
        sys_trap_q           <= 1'b0;
        sys_trap_epc_delta_q <= 3'd0;
      end else if (sys_wb_valid && sys_trap_now) begin
        sys_trap_q           <= 1'b1;
        sys_trap_cause_q     <= sys_exc_cause;
        sys_trap_epc_delta_q <= 3'd0;
        // The staged macro is the ROB head here, so its PC is the faulting
        // address the trap value must carry (or the MMU-resolved fetch tval
        // under HIER_MMU_V31_EN so TBI tval_preserve_tag=0 reports masked VA).
        sys_trap_tval_q  <= sys_fetch_fault_q
                          ? ((cvm_active_c && v31_ft_fault_tval_v_w &&
                              (v31_ft_fault_pc_w == rob_head_pc[0]))
                             ? v31_ft_fault_tval_w
                             : ((HIER_MMU_V31_EN && fetch_xl_tval_valid_q &&
                                 ((fetch_xl_tval_pc_q == rob_head_pc[0]) ||
                                  (fetch_xl_tval_pc_q == (rob_head_pc[0] + 64'd2))))
                                ? fetch_xl_tval_q : rob_head_pc[0]))
                          : ((sys_cfi_bus_op_c && cfi_ss_exc_q) ? cfi_ss_exc_tval_q
                                                                : {CORE_XLEN{1'b0}});
        // M53 + R2-P1-1: a fetch guest-page fault's GPA rides with the cause
        // (both native fetch and Chimera v3.1 Track-B fetch); every other
        // system trap writes zero, as required of htval/mtval2.
        sys_trap_htval_q <= (sys_fetch_fault_q && (sys_exc_cause == 64'd20))
                          ? ((cvm_active_c && v31_ft_fault_tval_v_w &&
                              (v31_ft_fault_pc_w == rob_head_pc[0]))
                             ? v31_ft_fault_htval_w : fetch_xl_htval_q)
                          : 64'd0;
        sys_trap_htinst_q <= (sys_fetch_fault_q && (sys_exc_cause == 64'd20))
                           ? ((cvm_active_c && v31_ft_fault_tval_v_w &&
                               (v31_ft_fault_pc_w == rob_head_pc[0]))
                              ? v31_ft_fault_htinst_w : fetch_xl_htinst_q)
                           : 64'd0;
      end else if (cfi_lpad_trap_now_c) begin
        // Wave 22: Zicfilp missing or mismatched LPAD at ROB head (cause=18, tval=2)
        sys_trap_q           <= 1'b1;
        sys_trap_cause_q     <= 64'd18;
        sys_trap_tval_q      <= 64'd2;
        sys_trap_htval_q     <= 64'd0;
        sys_trap_htinst_q    <= 64'd0;
        sys_trap_epc_delta_q <= 3'd0;
      end else if (store_pmp_trap_now) begin
        // D5: the ROB was about to authorise a store whose PMP check refuses
        // it. The authorisation is suppressed this cycle (`ret_req_gated`) and
        // the refusal is latched here so the trap controller takes it next
        // cycle, at the store's own PC, with the access address as tval --
        // exactly the route an excepting system macro takes. The store never
        // retires and the redirect that follows the trap flushes it from the
        // queue before it can reach memory.
        sys_trap_q           <= 1'b1;
        sys_trap_cause_q     <= store0_xl_fault_c ? {59'd0, st_cause0_c}
                                                  : mosaic_pkg::EXC_STORE_ACCESS;
        sys_trap_tval_q      <= (HIER_MMU_V31_EN && store0_xl_fault_c && st_r0_fault_q)
                              ? st_r0_tval_q : store_pmp_trap_addr_c;
        // M53: a store translation guest-page fault carries its GPA; a PMP
        // refusal is an access fault and carries none.
        sys_trap_htval_q     <= store0_xl_fault_c ? st_r0_htval_q : 64'd0;
        sys_trap_htinst_q    <= store0_xl_fault_c ? st_r0_htinst_q : 64'd0;
        sys_trap_epc_delta_q <= rob_sec_op_fault_q[rob_head_index[0]]
                              ? rob_sec_pc_delta_q[rob_head_index[0]] : 3'd0;
      end else if (fp_fs_trap_now) begin
        // The retiring head is an FP-state instruction (arithmetic, move, load
        // or store) and FP state is Off -- mstatus.FS, and vsstatus.FS too
        // under V=1. The retirement is suppressed this cycle and the
        // illegal-instruction trap is latched here so the trap controller
        // takes it next cycle, at the instruction's own PC, exactly the route
        // an excepting system macro takes. The field is read at this boundary
        // because every older mstatus write has retired here; a speculative
        // read at execute time could see the FS an older `csrw mstatus` had
        // not yet changed, in either direction. Nothing irreversible survives
        // the suppressed retirement: a store is never authorised for drain,
        // the FP destination never commits, and the completion's flags are
        // never merged.
        sys_trap_q           <= 1'b1;
        sys_trap_cause_q     <= mosaic_pkg::EXC_ILLEGAL_INSN;
        sys_trap_tval_q      <= {CORE_XLEN{1'b0}};
        sys_trap_htval_q     <= 64'd0;
        sys_trap_htinst_q    <= 64'd0;
        sys_trap_epc_delta_q <= 3'd0;
      end else if (uexit_fallback_trap_now_c || call_ret_trap_now_c) begin
        // W4 v4.0 + v3.1 Phase 4B: CHIMERA.UEXIT / CALL_NATIVE / CHIMERA.RET outside U-mode
        // or under V=1 / invalid mode_key/saved_mode trap cleanly without state mutation.
        sys_trap_q           <= 1'b1;
        sys_trap_cause_q     <= csr_v ? mosaic_pkg::EXC_VIRTUAL_INSN : mosaic_pkg::EXC_ILLEGAL_INSN;
        sys_trap_tval_q      <= {CORE_XLEN{1'b0}};
        sys_trap_htval_q     <= 64'd0;
        sys_trap_htinst_q    <= 64'd0;
        sys_trap_epc_delta_q <= 3'd0;
      end else if (pair_ld_trap_now_c) begin
        // W4 v3.1 Phase 4B (P0-4 + R2-P0-1 + R2-P1-1): Multi-uop LDP/LDM fault in strict program order!
        sys_trap_q           <= 1'b1;
        sys_trap_cause_q     <= pair_ld_trap_fp_off_c ? mosaic_pkg::EXC_ILLEGAL_INSN
                                                      : rh_cause_v[pair_ld_trap_lane_c];
        sys_trap_tval_q      <= pair_ld_trap_fp_off_c ? {CORE_XLEN{1'b0}}
                                                      : rh_tval_v[pair_ld_trap_lane_c];
        sys_trap_htval_q     <= (!pair_ld_trap_fp_off_c && lq_xl_htval_valid_q &&
                                 (lq_xl_htval_idx_q == rh_idx_v[pair_ld_trap_lane_c]) &&
                                 (lq_xl_htval_gen_q == rh_gen_v[pair_ld_trap_lane_c])) ? lq_xl_htval_q : 64'd0;
        sys_trap_htinst_q    <= (!pair_ld_trap_fp_off_c && lq_xl_htval_valid_q &&
                                 (lq_xl_htval_idx_q == rh_idx_v[pair_ld_trap_lane_c]) &&
                                 (lq_xl_htval_gen_q == rh_gen_v[pair_ld_trap_lane_c])) ? lq_xl_htinst_q : 64'd0;
        sys_trap_epc_delta_q <= rob_sec_op_fault_q[rh_idx_v[pair_ld_trap_lane_c]]
                              ? rob_sec_pc_delta_q[rh_idx_v[pair_ld_trap_lane_c]] : 3'd0;
      end else if (pair_st_trap_now_c) begin
        // W4 v3.1 Phase 4B (P0-4 + R2-P0-1 + R2-P0-2): Multi-uop STP/STM fault squashes ALL stores atomically!
        sys_trap_q           <= 1'b1;
        if (pair_st_wb_trap_c) begin
          sys_trap_cause_q     <= pair_st_wb_fp_off_c ? mosaic_pkg::EXC_ILLEGAL_INSN : rh_cause_v[pair_st_end_c];
          sys_trap_tval_q      <= pair_st_wb_fp_off_c ? {CORE_XLEN{1'b0}} : rh_tval_v[pair_st_end_c];
          sys_trap_htval_q     <= 64'd0;
          sys_trap_htinst_q    <= 64'd0;
          sys_trap_epc_delta_q <= 3'd0;
        end else begin
          sys_trap_cause_q     <= st_cur_rob_exc_c ? rh_cause_v[st_chk_lane_c]
                                : (st_xl_fault_cur_c ? {59'd0, (st_r0_fault_q ? st_r0_cause_q : 5'd6)}
                                : (st_chk_pmp_deny_c ? mosaic_pkg::EXC_STORE_ACCESS
                                                     : mosaic_pkg::EXC_ILLEGAL_INSN));
          sys_trap_tval_q      <= st_cur_rob_exc_c ? rh_tval_v[st_chk_lane_c]
                                : (st_xl_fault_cur_c
                                   ? ((HIER_MMU_V31_EN && st_r0_fault_q) ? st_r0_tval_q
                                      : ((st_xpg_match_c && st_r0_fault_q) ? st_chk_va1_c : st_chk_va0_c))
                                : (st_chk_pmp_deny_c
                                   ? (st_xpg_match_c ? st_chk_va1_c : st_chk_va0_c)
                                   : {CORE_XLEN{1'b0}}));
          sys_trap_htval_q     <= (!st_cur_rob_exc_c && st_xl_fault_cur_c && st_r0_fault_q) ? st_r0_htval_q : 64'd0;
          sys_trap_htinst_q    <= (!st_cur_rob_exc_c && st_xl_fault_cur_c && st_r0_fault_q) ? st_r0_htinst_q : 64'd0;
          sys_trap_epc_delta_q <= rob_sec_op_fault_q[rh_idx_v[st_chk_lane_c]]
                                ? rob_sec_pc_delta_q[rh_idx_v[st_chk_lane_c]] : 3'd0;
        end
      end

      if (sys_wb_valid)     sys_exec_ctr <= sys_exec_ctr + 32'd1;
      if (exc_capture || exc_offer_st || exc_offer_st2 || exc_offer_lq2 || omni_exc_offer_c) begin
        exc_capture_ctr <= exc_capture_ctr + 32'(exc_capture) + 32'(exc_offer_st) +
                           32'(exc_offer_st2) + 32'(exc_offer_lq2) + 32'(omni_exc_offer_c);
      end
      if (store0_pmp_deny_c) pmp_store_deny_ctr <= pmp_store_deny_ctr + 32'd1;
      if (head_exc_trap && (!exc_head_hit_c || (exc_gen_match != rob_head_gen[0])))
        exc_gen_mismatch_ctr <= exc_gen_mismatch_ctr + 32'd1;
      if (trap_is_irq && !trap_irq_prev) trap_irq_ctr <= trap_irq_ctr + 32'd1;
      if (arb_sys_redirect) sys_redirect_ctr <= sys_redirect_ctr + 32'd1;
    end
  end

  assign o_sys_exec_ctr        = sys_exec_ctr;
  assign o_exc_capture_ctr     = exc_capture_ctr;
  assign o_exc_gen_mismatch_ctr = exc_gen_mismatch_ctr;
  assign o_trap_irq_ctr        = trap_irq_ctr;
  assign o_sys_redirect_ctr    = sys_redirect_ctr;
  assign o_trap_valid          = trap_decision;
  assign o_trap_is_irq         = trap_is_irq;
  assign o_trap_cause          = trap_cause;
  assign o_trap_tval           = trap_tval;
  assign o_trap_epc            = trap_epc;
  assign o_trap_target         = csr_trap_target;
  assign o_mret_target         = csr_mret_target;
  assign o_priv                = csr_priv;
  assign o_medeleg             = csr_medeleg;
  assign o_mideleg             = csr_mideleg;
  assign o_sret_valid          = csr_sret_commit;
  assign o_sret_target         = csr_sret_target;
  assign o_sstatus             = csr_sstatus;
  assign o_stvec               = csr_stvec;
  assign o_sepc                = csr_sepc;
  assign o_scause              = csr_scause;
  assign o_stval               = csr_stval;
  assign o_sscratch            = csr_sscratch;
  assign o_satp                = csr_satp;
  assign o_v                   = csr_v;
  assign o_vsatp               = csr_vsatp;
  assign o_hgatp               = csr_hgatp;
  assign o_hstatus             = csr_hstatus;
  assign o_vsstatus            = csr_vsstatus;
  assign o_vstvec              = csr_vstvec;
  assign o_vsepc               = csr_vsepc;
  assign o_hedeleg             = csr_hedeleg;
  assign o_hideleg             = csr_hideleg;
  assign o_htval               = csr_htval;
  assign o_csr_sret_ctr        = csr_sret_ctr;
  assign o_csr_trap_s_ctr      = csr_trap_s_ctr;
  assign o_csr_priv_illegal_ctr = csr_priv_illegal_ctr;
  assign o_csr_priv_change_ctr = csr_priv_change_ctr;
  assign o_pmp_query_ctr       = pmp_query_ctr;
  assign o_pmp_deny_ctr        = pmp_deny_ctr;
  assign o_pmp_fetch_deny_ctr  = pmp_fetch_deny_ctr;
  assign o_pmp_locked_ctr      = pmp_locked_ctr;
  assign o_pmp_store_deny_ctr  = pmp_store_deny_ctr;
  assign o_pmp_data_matched    = pmp_data_matched;
  assign o_pmp_data_locked     = pmp_data_locked;
  assign o_pmp_fetch_matched   = pmp_fetch_matched;
  assign o_pmp_fetch_locked    = pmp_fetch_locked;
  assign o_csr_pmp_sel         = csr_pmp_sel;
  assign o_irq_valid           = irq_valid;
  assign o_irq_cause           = irq_cause;
  assign o_irq_ctr             = irq_ctr;
  assign o_wfi_halt            = wfi_halt;
  assign o_spurious_wake_ctr   = spurious_wake_ctr;
  assign o_halt_cycles         = halt_cycles;

  // ==========================================================================
  // 11. Redirect arbitration
  // ==========================================================================
  // Diagnostic-only redirect-arbiter observation outputs this path does not
  // read. They are named exact-width wires (not empty pins) so the build stays
  // free of empty-pin warnings; nothing here adds hardware.
  always_comb begin
    logic                 misp_found_v;
    logic [CORE_XLEN-1:0] misp_tgt_v;
    misp_found_v = 1'b0;
    misp_tgt_v   = bot_target_q[fe_rob_bot_idx_q[rob_head_index[0]]];
    if (fe_bpu_en_i) begin
      for (int unsigned l = 0; l < CORE_RET_N; l++) begin
        if (!misp_found_v && fe_head_unrec_misp_c[l] && !redirect_valid && !br_rec_fire_c &&
            !rob_head_replay_c && !trap_decision &&
            ((l == 0) || rob_retire_ack[l])) begin
          misp_found_v = 1'b1;
          misp_tgt_v   = bot_target_q[fe_rob_bot_idx_q[rob_head_index[l]]];
        end
      end
      redir_mux_valid_c    = {CORE_CLUSTERS{1'b0}};
      redir_mux_pc_c       = '0;
      redir_mux_idx_c      = '0;
      redir_mux_gen_c      = '0;
      redir_mux_taken_c    = {CORE_CLUSTERS{1'b0}};
      redir_mux_valid_c[0] = misp_found_v;
      redir_mux_pc_c[0]    = misp_tgt_v;
      redir_mux_idx_c[0]   = rob_head_index[0];
      redir_mux_gen_c[0]   = rob_head_gen[0];
      redir_mux_taken_c[0] = 1'b1;
    end else begin
      redir_mux_valid_c = redir_req_valid_p;
      redir_mux_pc_c    = redir_req_pc_p;
      redir_mux_idx_c   = redir_req_idx_p;
      redir_mux_gen_c   = redir_req_gen_p;
      redir_mux_taken_c = redir_req_taken_p;
    end
  end


  // ==========================================================================
  // 12. Flush and recovery control
  // ==========================================================================
  // The kill a system redirect performs. The negative control removes it at one
  // point, so "the trap killed the younger work" is one named decision and not a
  // property that four separate wires happen to agree about.
`ifdef MOSAIC_CORE_MUTANT_TRAP_NO_FLUSH
  logic sys_redirect_kill;
  assign sys_redirect_kill = 1'b0;
`else
  logic sys_redirect_kill;
  assign sys_redirect_kill = arb_sys_redirect;
`endif

  // The trap's own flush is *not* the registered redirect: a trap must drop the
  // entry at the head in the cycle it is taken. An exceptional entry is
  // architecturally final and must not sit in the buffer for a cycle (the
  // retire event stream would publish it twice), and an interrupted entry must
  // not be able to retire in the cycle after the interrupt was taken. The
  // *redirect* still comes from the arbiter one cycle later, exactly as a
  // branch's does, and drives the front end, the clusters and the queues.
  assign rob_flush_pulse      = redirect_valid | trap_decision | rob_head_replay_c;
  assign cluster_flush_pulse  = redirect_valid;

  // The front end's own purge. It is the same redirect, with one distinction
  // given to it by the negative control below: the fetch redirect and the
  // buffer purge are what stop the *front end* from continuing down the
  // interrupted path, while the ROB flush is what stops the young work already
  // in the buffer. A trap that does one and not the other is still a defect, so
  // the two are named separately.
`ifdef MOSAIC_CORE_MUTANT_TRAP_NO_FETCH_REDIRECT
  assign fetch_redir_valid = redirect_valid && !arb_sys_redirect;
`else
  assign fetch_redir_valid = redirect_valid;
`endif
  assign dbuf_purge = fetch_redir_valid || br_rec_fire_c;

  // "Every cluster's IQ has finished purging the flushed generation." The
  // recovery barrier lifts only when no cluster still holds a stale entry, so
  // the condition is a fold over the elaborated clusters, not a pair.
  logic cluster_settled;
  always_comb begin
    cluster_settled = 1'b1;
    for (int unsigned c = 0; c < CORE_CLUSTERS; c++)
      cluster_settled = cluster_settled && !c_flush_busy[c];
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      recovering <= 1'b0;
    end else if (trap_decision || rob_head_replay_c ||
                 (redirect_valid &&
                  !(fe_fast_fetch_en_i && fe_bpu_en_i && !arb_sys_redirect && cluster_settled))) begin
      // Traps, system redirects, and legacy mode hold the front end while
      // draining; fast speculative BPU branch recovery flushes in-cycle with 0
      // extra recovery bubbles once clusters settle.
      recovering <= 1'b1;
    end else if (recovering && cluster_settled) begin
      recovering <= 1'b0;
    end
  end

  // ------------------------------------------------------- the rename recovery
  // A redirect retires the branch, and `mosaic_retire` publishes its commit in
  // that same cycle, so the cycle after a redirect the branch's mapping is in
  // the committed map. Under the barrier nothing younger than the branch ever
  // allocated, so speculative == committed holds there -- and that is the only
  // cycle in which a checkpoint `mosaic_rename` will accept a squash to
  // (`ckpt_at_boundary` is sampled from `ckpt_committed` at the checkpoint, once,
  // and held). So:
  //
  //   * the checkpoint is taken on the redirect pulse;
  //   * the squash follows one cycle later, so the commit that funded the
  //     checkpoint cannot land in the same cycle as the restore that reads the
  //     committed map.
  //
  // `MOSAIC_CORE_MUTANT_EARLY_CKPT` takes the checkpoint one cycle earlier, in
  // the act cycle -- before the branch's own commit has landed -- which is
  // exactly the off-boundary checkpoint rename refuses. See the negative-control
  // note at the site.
`ifdef MOSAIC_CORE_MUTANT_EARLY_CKPT
  // NEGATIVE CONTROL: the checkpoint is taken in the cycle the arbiter acts,
  // before the redirecting branch's commit has been applied to the committed
  // map. `spec == cmt` does not hold there for a link-writing JAL/JALR, so
  // rename refuses the squash with `squash_not_committed` -- the defect is a
  // checkpoint taken off the boundary, and the case's recovery counters catch
  // it. CASE=core.corpus_branch must fail on it.
  assign ren_ckpt_valid = redir_act_valid;
  assign ren_squash     = redirect_valid;
`else
  // A *trap* or MRET redirect is not a branch redirect and must not take a
  // branch checkpoint: its boundary is not a committed one (the trapping
  // instruction never committed, and younger work is in the machine), so the
  // checkpoint would be refused and the speculative map left corrupt. It uses
  // the CSR/trap path's full restore instead -- spec := cmt and free := ~cmt --
  // in the same cycle as the flush, which is exactly "everything at and above
  // the head is gone".
  assign ren_ckpt_valid    = fe_bpu_en_i ? 1'b0 : (redirect_valid && !arb_sys_redirect);
  assign ren_squash        = fe_bpu_en_i ? 1'b0 : (redirect_delay_q && !sys_redirect_delay_q);
  assign ren_flush_restore = sys_redirect_kill | trap_decision | rob_head_replay_c | (fe_bpu_en_i && redirect_valid);
`endif

  always_ff @(posedge clk) begin
    if (rst) begin
      redirect_delay_q <= 1'b0;
    end else begin
      redirect_delay_q <= redirect_valid;
    end
  end

  // ------------------------------------------------------- the branch barrier
  // Set when a branch is allocated, released when the arbiter has accounted for
  // it (not taken: no flush at all) or when its redirect has been applied.
  assign alloc_is_branch_macro = dbuf_ctl[0].is_branch || dbuf_ctl[0].is_jal ||
                                 dbuf_ctl[0].is_jalr;

  always_ff @(posedge clk) begin
    if (rst || fe_bpu_en_i) begin
      br_inflight <= 1'b0;
    end else if (redirect_valid) begin
      br_inflight <= 1'b0;
    end else if (redir_act_valid && !redir_act_taken) begin
      br_inflight <= 1'b0;
`ifdef MOSAIC_CORE_MUTANT_EARLY_BARRIER_RELEASE
      // NEGATIVE CONTROL: the barrier is released when the branch *resolves*,
      // not when the arbiter has acted on the resolution. Younger work then
      // reaches the clusters while the redirect is still waiting for the branch
      // to become the retiring head, and the recovery's precondition -- the
      // speculative map equals the committed map at the checkpoint -- no longer
      // holds, so rename refuses the squash and the case's recovery counters
      // catch it. It is the control for the barrier being load-bearing rather
      // than decorative; see results/reports/I-023-branches.md.
    end else if (cluster_redirect_pending) begin
      br_inflight <= 1'b0;
`endif
    end else if (dbuf_valid[0] && alloc_is_branch_macro && !recovering &&
                 (ren_alloc_accepted[0] != 1'b0) &&
                 (rob_free_rob != {CORE_OCC_W{1'b0}})) begin
      br_inflight <= 1'b1;
    end
  end

  always_ff @(posedge clk) begin
    if (rst || redirect_valid || (sys_valid_q && sys_wfi_q && rob_retire_ack[0] && sys_head) ||
        (br_rec_fire_c && wfi_inflight_q &&
         CoreRobIsYounger(wfi_rob_idx_q, rob_head_index[0], br_rec_keep_cnt_c))) begin
      wfi_inflight_q <= 1'b0;
      if (rst) wfi_rob_idx_q <= {CORE_IDX_W{1'b0}};
    end else if (desc_wr_valid[0] && dbuf_ctl[0].is_wfi) begin
      wfi_inflight_q <= 1'b1;
      wfi_rob_idx_q  <= desc_wr_index[0];
    end
  end

  // "Some cluster's branch resolution is still requesting." Used by the
  // negative control above; a fold over the elaborated clusters.
  logic cluster_redirect_pending;
  always_comb begin
    cluster_redirect_pending = 1'b0;
    for (int unsigned c = 0; c < CORE_CLUSTERS; c++)
      cluster_redirect_pending = cluster_redirect_pending || c_redir_valid[c];
  end

  // ==========================================================================
  // 13. Retire
  // ==========================================================================

  // ==========================================================================
  // 13a. The retire event's payload bus
  // ==========================================================================
  // The frozen architectural event (config/contracts/event_v1.json) is one
  // record per instruction, and two of its groups are owned by state the retire
  // unit does not hold: a store's address, data and size (the store queue holds
  // them until it authorises the store, which is exactly the cycle the
  // instruction retires) and a CSR write's address and value (the CSR file
  // holds them, and applies the write at the completion edge -- one cycle
  // before the retirement that makes it architectural).
  //
  // Both are built here as *per-lane presentations*, and every field of a
  // lane's group is zero unless that lane is the instruction that owns it. That
  // is what makes the schema's validity rules hold by construction: a load
  // retirement carries no store payload, an ordinary retirement carries no CSR
  // payload, and a trap carries neither -- the retire unit gates every payload
  // field on the lane having retired, and a trap is not a retirement
  // (mosaic_retire.sv).
  //
  // Neither source is a second copy of a rule. The address is `base + imm`, the
  // sum the memory endpoint's single adder forms, read from the same entry the
  // store queue authorises, so the event cannot describe a different store from
  // the one that reached memory. The CSR value is the CSR file's own read-back
  // in the retirement cycle, so it is the value the register actually holds --
  // WARL canonicalisation included -- and not a re-derivation of the write
  // operation here.
  logic [CORE_SIZE_W-1:0] sq_pay0_size_ev;

  // Only the special head authorises a store; its own SQ watermark payload is
  // also the input to translation/PMP preflight before retirement is allowed.
`ifdef MOSAIC_CORE_MUTANT_NO_STORE_PAYLOAD
  assign sq_pay0_valid = 1'b0;
`else
  assign sq_pay0_valid = sq_commit_valid[0] && sq_commit_ok[0] && sq_pay0_ready;
`endif
  always_comb begin
    for (int unsigned s = 0; s < PAIR_ST_MAX; s++) begin
      sq_pay_ready_vec[s] = 1'b0;
      sq_pay_id_vec[s]    = '0;
      sq_pay_addr_vec[s]  = '0;
      sq_pay_data_vec[s]  = '0;
      sq_pay_size_vec[s]  = '0;
    end
    for (int i = 0; i < CORE_SQ_N; i++) begin
      for (int unsigned s = 0; s < PAIR_ST_MAX; s++) begin
        if (((s == 0) || ((s == 1) && (CORE_MULTI_ST_RET || CORE_PAIR_MEM_EN)) ||
             ((s >= 2) && CORE_PAIR_MEM_EN)) &&
            (CORE_SQ_CNT_W'(i) == (sq_auth_cnt + CORE_SQ_CNT_W'(s))) &&
            (CORE_SQ_CNT_W'(i) < sq_count)) begin
          sq_pay_ready_vec[s] = sq_entry_pay[i*CORE_SQ_ENTRY_W + CORE_SQ_OFF_ADDR_VALID] &&
                                sq_entry_pay[i*CORE_SQ_ENTRY_W + CORE_SQ_OFF_DATA_VALID];
          sq_pay_id_vec[s]    = sq_entry_pay[i*CORE_SQ_ENTRY_W + CORE_SQ_OFF_ID +: CORE_MEM_ID_W];
          sq_pay_addr_vec[s]  = sq_entry_pay[i*CORE_SQ_ENTRY_W + CORE_SQ_OFF_BASE +: CORE_XLEN] +
                                sq_entry_pay[i*CORE_SQ_ENTRY_W + CORE_SQ_OFF_IMM +: CORE_XLEN];
          sq_pay_data_vec[s]  = sq_entry_pay[i*CORE_SQ_ENTRY_W + CORE_SQ_OFF_DATA +: CORE_XLEN];
          sq_pay_size_vec[s]  = sq_entry_pay[i*CORE_SQ_ENTRY_W + CORE_SQ_OFF_SIZE +: CORE_SIZE_W];
        end
      end
    end
    sq_pay0_ready = sq_pay_ready_vec[0];
    sq_pay0_id    = sq_pay_id_vec[0];
    sq_pay0_addr  = sq_pay_addr_vec[0];
    sq_pay0_data  = sq_pay_data_vec[0];
    sq_pay0_size  = sq_pay_size_vec[0];
    sq_pay1_ready = sq_pay_ready_vec[1];
    sq_pay1_id    = sq_pay_id_vec[1];
    sq_pay1_addr  = sq_pay_addr_vec[1];
    sq_pay1_data  = sq_pay_data_vec[1];
    sq_pay1_size  = sq_pay_size_vec[1];
  end
`ifdef MOSAIC_CORE_MUTANT_STORE_SIZE_WRONG
  assign sq_pay0_size_ev = CORE_SIZE_W'(mosaic_pkg::SZ_WORD);
`else
  assign sq_pay0_size_ev = sq_pay0_size;
`endif

  logic retire_csr_write;
  assign retire_csr_write = sys_valid_q && sys_head && rob_retire_ack[0] && sys_csr_writes_q;

  always_comb begin
    logic [1:0] st_ord_v;
    st_ord_v = 2'd0;
    for (int lane = 0; lane < CORE_RET_N; lane++) begin
      pay_store_we_vec[lane] = 1'b0;
      pay_store_addr_vec[lane] = '0;
      pay_store_data_vec[lane] = '0;
      pay_store_size_vec[lane] = '0;
      pay_csr_we_vec[lane] = 1'b0;
      pay_csr_addr_vec[lane] = '0;
      pay_csr_value_vec[lane] = '0;
    end
`ifndef MOSAIC_CORE_MUTANT_NO_STORE_PAYLOAD
    if (CORE_MULTI_ST_RET) begin
      for (int lane = 0; lane < CORE_RET_N; lane++) begin
        if (sq_commit_valid[lane] && sq_commit_ok[lane]) begin
          if ((st_ord_v == 2'd0) && sq_pay0_ready) begin
            pay_store_we_vec[lane]   = 1'b1;
            pay_store_addr_vec[lane] = sq_pay0_addr;
            pay_store_data_vec[lane] = sq_pay0_data;
            pay_store_size_vec[lane] = sq_pay0_size_ev;
            st_ord_v = 2'd1;
          end else if ((st_ord_v == 2'd1) && sq_pay1_ready) begin
            pay_store_we_vec[lane]   = 1'b1;
            pay_store_addr_vec[lane] = sq_pay1_addr;
            pay_store_data_vec[lane] = sq_pay1_data;
            pay_store_size_vec[lane] = sq_pay1_size;
            st_ord_v = 2'd2;
          end
        end
      end
    end else if (sq_pay0_valid) begin
      pay_store_we_vec[0]   = 1'b1;
      pay_store_addr_vec[0] = sq_pay0_addr;
      pay_store_data_vec[0] = sq_pay0_data;
      pay_store_size_vec[0] = sq_pay0_size_ev;
    end
`endif
`ifndef MOSAIC_CORE_MUTANT_NO_CSR_PAYLOAD
    if (retire_csr_write) begin
      pay_csr_we_vec[0] = 1'b1;
      pay_csr_addr_vec[0] = sys_csr_addr_q;
`ifdef MOSAIC_CORE_MUTANT_CSR_EVENT_GENERIC_VIEW
      pay_csr_value_vec[0] = csr_rdata;
`else
      // The selected architectural view includes the vector CSR bank.
      pay_csr_value_vec[0] = csr_rdata_final;
`endif
    end
`endif
  end

  // --------------------------------------------------- the system-trap event
  // The trap the *system unit* resolves at the head never appears on the
  // buffer's exception bit: the macro completes normally, the core latches the
  // trap, and the redirect arbiter takes it. It is a trap of a real instruction
  // all the same, so the event stream is told about it, in the cycle it is
  // taken, with the cause and tval the trap entry publishes. The PC the record
  // carries is the head's own -- which is the trap's epc for a synchronous
  // trap, exactly as the schema's trap_epc rule states.
  assign retire_sys_trap = sys_trap_take && !head_exc_trap && !irq_valid;


  // Commit every acknowledged lane in program order using the destination's
  // physical generation, never the independent ROB allocation generation.
  for (genvar lane = 0; lane < CORE_RET_N; lane++) begin : g_retire_identity
    assign ren_commit_valid[lane] = ret_commit_valid[lane];
    assign ren_commit_rd[lane] = ret_commit_rd[lane];
    assign ren_commit_tag[lane] = ret_commit_tag[lane];
    assign ren_commit_is_fp[lane] = ret_commit_is_fp[lane];
`ifdef MOSAIC_CORE_MUTANT_ROB_GEN_COMMIT
    assign ren_commit_gen[lane] = rob_head_gen[lane];
`else
    assign ren_commit_gen[lane] = desc_gen[lane][CORE_IGEN_W-1:0];
`endif
    assign retire_rob_id[lane] = {rob_head_gen[lane], rob_head_tag[lane]};
    assign retire_pay_is_fp[lane] = fp_dst_mem[rob_head_index[lane]];
    assign retire_clr_valid[lane] = rob_retire_ack[lane];
    assign retire_clr_index[lane] = rob_head_index[lane];
    assign fp_merge_valid[lane] = rob_retire_ack[lane] && fp_flag_v_mem[rob_head_index[lane]] &&
                                 (rob_slot_gen_q[rob_head_index[lane]] == rob_head_gen[lane]);
  end

  always_comb begin
    retire_count = '0;
    retire_count_extra = '0;
    fp_merge_flags = 5'd0;
    fp_ret_wr_any_c = 1'b0;
    for (int lane = 0; lane < CORE_RET_N; lane++) begin
      retire_count = retire_count + $clog2(CORE_RET_N+1)'(rob_retire_ack[lane]);
      if (CORE_FUSION_2TO1 && rob_retire_ack[lane] && rob_fus_flag_q[rob_head_index[lane]]) begin
        retire_count_extra = retire_count_extra + $clog2(CORE_RET_N+1)'(1);
      end
      if (fp_merge_valid[lane]) fp_merge_flags = fp_merge_flags | fp_flag_mem[rob_head_index[lane]];
      if (rob_retire_ack[lane] && fp_state_wr_mem[rob_head_index[lane]]) fp_ret_wr_any_c = 1'b1;
    end
    fp_fs_dirty = (CORE_UVRF_EN && cvm_overlay_fp_vec_c)
                  ? ((rob_retire_ack[0] && ren_cmt_ext_p_v[0]) || uv_fs_dirty_w)
                  : fp_ret_wr_any_c;
  end
`ifdef MOSAIC_CORE_MUTANT_FFLAGS_EARLY
  // MUTANT (control for CASE=fp.precise_flags_and_boxing): the operation's flags
  // are written into the architectural fcsr when the FP unit signals done,
  // instead of when the operation retires. This is the card's fail mode: an
  // operation that is executed and then squashed has already leaked its flags,
  // so a trap or a redirect no longer makes `fflags` precise.
  assign fp_fflags_or = ((fp_wb_valid && fp_wb_ready) ? fp_wb_fflags : 5'd0) |
                        ((CORE_DUAL_FPMD && fp1_wb_valid && fp1_wb_ready) ? fp1_wb_fflags : 5'd0);
`else
  // The vector FP lane's own commit also merges here. `vec_fp_commit` is
  // asserted only at the macro's retirement (its `commit_valid_i`) and for one
  // cycle, so a squashed or redirected vector FP macro contributes nothing --
  // the same precise-flag rule the scalar merge above states. Gating on the
  // pulse (not the held flag value) matters: without it, a software `csrw
  // fflags, 0` after a vector FP macro would be re-ORed on every cycle.
  assign vec_fp_merge_flags = vec_fp_commit ? vec_fp_commit_flags : 5'd0;
`ifdef MOSAIC_CORE_MUTANT_VEC_FP_FLAGS_DROP
  // NEGATIVE CONTROL: the vector FP lane's committed flags are dropped, so a
  // vector FP macro executes and writes its result but never contributes to the
  // architectural `fflags`. CASE=rvv.fp_core's fp-flags phase names the check
  // it breaks.
  assign fp_fflags_or = fp_merge_flags;
`else
  assign fp_fflags_or = fp_merge_flags | vec_fp_merge_flags;
`endif
`endif

  // Special macros use the precise single-head service. Ordinary completed
  // scalar heads retire as one prefix; a special younger head stays for its
  // own translation/PMP/system/vector/redirect preflight next cycle.
  if (CORE_RET_N > 1) begin : g_wide_retire_boundary
    logic head_pending_taken, head_sys_redirect_pending, irq_imminent;
    // The ROB head's transfer has resolved in some cluster's queue: any
    // cluster's taken request naming the head's slot and generation holds the
    // wide-retire prefix, whatever the configured cluster count.
    always_comb begin
      head_pending_taken = 1'b0;
      if (fe_bpu_en_i) begin
        if (fe_head0_is_ctrl_c && (!fe_head0_res_ready_c || fe_head0_unrec_misp_c)) begin
          head_pending_taken = 1'b1;
        end
      end else begin
        for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
          head_pending_taken = head_pending_taken ||
              (c_redir_valid[c] && c_redir_taken[c] &&
               (c_redir_idx[c] == rob_head_index[0]) &&
               (c_redir_gen[c] == rob_head_gen[0]));
        end
      end
    end
    assign head_sys_redirect_pending = sys_head &&
        (sys_mret_q || sys_sret_q || sys_fence_i_q || sys_sfence_vma_q ||
         sys_sinval_vma_q || sys_hfence_vvma_q || sys_hfence_gvma_q);
    // Special heads already retire alone. Only an imminent interrupt from an
    // ordinary retirement (for example counter overflow) needs this extra gate.
`ifdef MOSAIC_CORE_MUTANT_IRQ_IMMINENT_IGNORED
    assign irq_imminent = 1'b0;
`else
    assign irq_imminent = csr_irq_imminent;
`endif
    /* verilator lint_off UNUSEDSIGNAL */
    logic [CORE_RET_N-1:0] fe_prefix_has_ctrl_c;
    logic [CORE_RET_N-1:0] fe_prefix_has_misp_c;
    logic [CORE_RET_N-1:0] lane_misp_pair_ok_c;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [CORE_RET_N-1:0] lane_ctrl_pair_ok_c;
    logic [CORE_RET_N-1:0] lane_store_pair_ok_c;
    logic [1:0]            st_prefix_cnt_c [0:CORE_RET_N-1];
    logic                  lane0_store_pair_ok_c;
    logic                  vec_ret_head_hold_c;
    assign vec_ret_head_hold_c   = CORE_VEC_VIQ ? vec_at_head : vec_valid_q;
    assign fe_prefix_has_ctrl_c[0] = fe_head_is_ctrl_c[0];
    assign fe_prefix_has_misp_c[0] = fe_head_unrec_misp_c[0];
    assign st_prefix_cnt_c[0]      = 2'd0;
    assign lane0_store_pair_ok_c = fe_fast_fetch_en_i && !ztso_en_c &&
        !rob_uop_ztso_q[rob_head_index[0]] && !pair_st_head0_c && !pair_st_drain_hit_c && !st_chk_cross_c &&
        desc_is_store[0] && !h_guest_mem[rob_head_index[0]] && !cvm_st0_smc_hit_w &&
        !rob_st_aq_q[rob_head_index[0]] && !rob_st_rl_q[rob_head_index[0]] &&
        !sq_pay0_size[2] && sq_pay0_ready &&
        (!fe_head_is_ctrl_c[0] || (fe_head_res_ready_c[0] && !fe_head_unrec_misp_c[0])) &&
        !st_lane0_blocks_c && !store0_pmp_deny_c && !store0_xl_fault_c &&
        !sys_head && !vec_ret_head_hold_c;
    assign lane_store_pair_ok_c[0] = lane0_store_pair_ok_c;
    assign lane_ctrl_pair_ok_c[0] = fe_fast_fetch_en_i && fe_bpu_en_i &&
        fe_head_is_ctrl_c[0] && fe_head_res_ready_c[0] && !fe_head_unrec_misp_c[0] &&
        !desc_is_store[0] && !sys_head && !vec_ret_head_hold_c;
    assign lane_misp_pair_ok_c[0] = 1'b0;
    for (genvar lane = 1; lane < CORE_RET_N; lane++) begin : g_lane
      logic lane_prev_pair_ok_c;
      logic lane_self_ok_c;
      logic st_slot_ok_c;
      assign fe_prefix_has_ctrl_c[lane] = fe_prefix_has_ctrl_c[lane-1] || fe_head_is_ctrl_c[lane];
      assign fe_prefix_has_misp_c[lane] = fe_prefix_has_misp_c[lane-1] || fe_head_unrec_misp_c[lane];
      assign st_prefix_cnt_c[lane] =
          (({1'b0, st_prefix_cnt_c[lane-1]} + {2'b00, desc_is_store[lane-1]}) >= 3'd2)
          ? 2'd2 : (st_prefix_cnt_c[lane-1] + {1'b0, desc_is_store[lane-1]});
      assign st_slot_ok_c = (st_prefix_cnt_c[lane] == 2'd0)
                            ? (sq_pay0_ready && !sq_pay0_size[2] && (sq_pay0_id == sq_commit_id[lane]))
                            : ((st_prefix_cnt_c[lane] == 2'd1)
                               ? (sq_pay1_ready && !sq_pay1_size[2] && (sq_pay1_id == sq_commit_id[lane]))
                               : 1'b0);
      assign lane_store_pair_ok_c[lane] = CORE_MULTI_ST_RET && fe_fast_fetch_en_i && !ztso_en_c &&
          !rob_uop_ztso_q[rob_head_index[lane]] &&
          desc_is_store[lane] && !rob_head_exc[lane] &&
          !rob_st_aq_q[rob_head_index[lane]] && !rob_st_rl_q[rob_head_index[lane]] &&
          (!fe_head_is_ctrl_c[lane] || (fe_head_res_ready_c[lane] && !fe_head_unrec_misp_c[lane])) &&
          !xlate_active_c && !h_guest_mem[rob_head_index[lane]] &&
          !fe_lbuf_pmp_any_en_c && (eff_priv_c == mosaic_csr_pkg::MOSAIC_PRIV_M) &&
          !sys_head && !vec_ret_head_hold_c && st_slot_ok_c;
      assign lane_ctrl_pair_ok_c[lane] = fe_fast_fetch_en_i && fe_bpu_en_i &&
          fe_head_is_ctrl_c[lane] && fe_head_res_ready_c[lane] && !fe_head_unrec_misp_c[lane] &&
          !desc_is_store[lane] && !rob_head_exc[lane] && !sys_head && !vec_ret_head_hold_c;
      assign lane_misp_pair_ok_c[lane] = fe_fast_fetch_en_i && fe_bpu_en_i &&
          !fe_prefix_has_misp_c[lane-1] && !desc_is_store[0] &&
          (!CORE_MULTI_ST_RET || (st_prefix_cnt_c[lane] == 2'd0)) &&
          fe_head_is_ctrl_c[lane] && fe_head_res_ready_c[lane] && fe_head_unrec_misp_c[lane] &&
          !desc_is_store[lane] && !rob_head_exc[lane] && !sys_head && !vec_ret_head_hold_c;
      if (lane == 1) begin : g_lane0_pair
        assign lane_prev_pair_ok_c = !desc_special[0] ||
            lane_ctrl_pair_ok_c[0] || lane_store_pair_ok_c[0];
      end else begin : g_lane_n_pair
        assign lane_prev_pair_ok_c = !desc_special[lane-1] ||
            lane_ctrl_pair_ok_c[lane-1] || lane_store_pair_ok_c[lane-1];
      end
      assign lane_self_ok_c = !desc_special[lane] || lane_ctrl_pair_ok_c[lane] ||
          lane_misp_pair_ok_c[lane] || lane_store_pair_ok_c[lane];
      assign ret_req_gated[lane] = ret_req[lane] && ret_req_gated[lane-1] &&
                                  !(POD_DONOR_CAPABLE && !pod_donor_master_en_i && (lane >= POD_HALF_RET)) &&
                                  lane_self_ok_c &&
                                  lane_prev_pair_ok_c &&
                                  !fe_prefix_has_misp_c[lane-1] &&
                                  !(cfi_lpe_en_eff_c && (cfi_elp_state_w || head_prefix_ind_jalr_c[lane])) &&
                                  !((CORE_UVRF_EN && cvm_overlay_fp_vec_c)
                                    ? ((fp_state_dep_mem[rob_head_index[lane]] &&
                                        ((rob_uv_any_fp80_bank_q[rob_head_index[lane]] && fp_state_off_c) ||
                                         (rob_uv_any_vs_bank_q[rob_head_index[lane]] && vs_state_off_c))) ||
                                       (fp_state_off_c && rob_ext_persist_dep_q[rob_head_index[lane]]))
                                    : (fp_state_off_c && fp_state_dep_mem[rob_head_index[lane]])) &&
                                  !(uv_v31_wbq_hold_c && fp_dst_mem[rob_head_index[lane]]) &&
                                  !(CORE_UVRF_EN && cvm_overlay_fp_vec_c &&
                                    (rob_ext_persist_wr_q[rob_head_index[0]] ||
                                     rob_ext_persist_wr_q[rob_head_index[lane]])) &&
                                  !(rob_cvm_is_uexit_q[rob_head_index[0]] ||
                                    rob_cvm_is_uexit_q[rob_head_index[lane]] ||
                                    rob_omni_guard_uexit_q[rob_head_index[0]] ||
                                    rob_omni_guard_uexit_q[rob_head_index[lane]] ||
                                    rob_is_call_native_q[rob_head_index[0]] ||
                                    rob_is_call_native_q[rob_head_index[lane]] ||
                                    rob_is_chimera_ret_q[rob_head_index[0]] ||
                                    rob_is_chimera_ret_q[rob_head_index[lane]] ||
                                    rob_cvm_pair_head_q[rob_head_index[lane]]) &&
                                  !(ztso_replay_eff_v_c && (rob_head_index[lane] == ztso_replay_eff_rob_c)) &&
                                  !head_pending_taken && !head_sys_redirect_pending &&
                                  !cvm_smc_pre_ret_hold_w &&
                                  !irq_imminent &&
                                  !trap_decision;
    end
  end

  // Diagnostic-only retire-unit observation outputs this path does not read:
  // the trap report, the CSR readback and the retire/counter surface. Named
  // exact-width wires (not empty pins) keep the build free of empty-pin

  // ==========================================================================
  // 15. Core-level evidence
  // ==========================================================================

  // Per-cluster evidence: one entry per elaborated cluster. The unpacked array
  // copies are whole-object assignments, so no cluster's counters are folded
  // into another's slot and no slot exists without an instance behind it.
  assign o_c_count       = c_count;
  assign o_c_grant_valid = c_grant_valid;
  assign o_c_grant_uop   = c_grant_uop;
  assign o_c_alu_ctr     = c_alu_ctr;
  assign o_c_branch_ctr  = c_br_ctr;
  assign o_muldiv_ctr    = md_ctr;

  // The IQ occupancy the mean-depth case reports, summed over the clusters.
  logic [31:0] c_count_sum;
  always_comb begin
    c_count_sum = 32'd0;
    for (int unsigned c = 0; c < CORE_CLUSTERS; c++)
      c_count_sum = c_count_sum + c_count[c];
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      iq_occ_sum      <= 32'd0;
      iqueue_occ_sum  <= 32'd0;
      barrier_ctr     <= 32'd0;
      fetch_rsp_ctr   <= 32'd0;
      fetch_req_ctr   <= 32'd0;
      recover_ctr     <= 32'd0;
    end else begin
      iq_occ_sum     <= iq_occ_sum + c_count_sum;
      iqueue_occ_sum <= iqueue_occ_sum +
                        {{(32-CORE_DBUF_CNT_W){1'b0}}, dbuf_occupancy};
      if (br_inflight | wfi_halt) barrier_ctr <= barrier_ctr + 32'd1;
      if (fetch_rsp_live)   fetch_rsp_ctr <= fetch_rsp_ctr + 32'd1;
      if (ic_cpu_req_valid && ic_cpu_req_ready) fetch_req_ctr <= fetch_req_ctr + 32'd1;
      if (recovering)       recover_ctr   <= recover_ctr + 32'd1;
    end
  end
  assign o_free_count   = ren_free_count;
  // rename's own boundary report: `speculative map == committed map`. The
  // barrier recovery claims this holds whenever the machine has no unretired
  // register-writer, and in particular at every redirect; the case asserts it
  // there rather than taking the claim on faith.
  assign o_rename_boundary = ren_ckpt_committed;
  assign o_redirect_valid  = redirect_valid;
  assign o_redirect_pc     = redirect_pc;
  assign o_fetch_pc        = fetch_pc_q;
  assign o_squash_acc_ctr  = squash_acc_ctr;
  assign o_ckpt_ctr        = ckpt_ctr;

  always_comb begin
    o_dbg_redir_bundle = {CORE_REDIR_DBG_W{1'b0}};
    for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
      o_dbg_redir_bundle[c*CORE_RDW_WIN + 0] = c_redir_valid[c];
      o_dbg_redir_bundle[c*CORE_RDW_WIN + 1] = c_redir_taken[c];
      o_dbg_redir_bundle[c*CORE_RDW_WIN + 2 +: CORE_IDX_W] = c_redir_idx[c];
      o_dbg_redir_bundle[c*CORE_RDW_WIN + 2 + CORE_IDX_W +: CORE_RGEN_W] =
          c_redir_gen[c];
    end
    o_dbg_redir_bundle[CORE_RDW_WIN*CORE_CLUSTERS + 0] = rob_head_valid[0];
    o_dbg_redir_bundle[CORE_RDW_WIN*CORE_CLUSTERS + 1] = rob_retire_ack[0];
    o_dbg_redir_bundle[CORE_RDW_WIN*CORE_CLUSTERS + 2 +: CORE_IDX_W] =
        rob_head_index[0];
    o_dbg_redir_bundle[CORE_RDW_WIN*CORE_CLUSTERS + 2 + CORE_IDX_W +: CORE_RGEN_W] =
        rob_head_gen[0];
    o_dbg_redir_bundle[CORE_RDW_WIN*CORE_CLUSTERS + 2 + CORE_IDX_W + CORE_RGEN_W + 0] =
        redir_act_valid;
    o_dbg_redir_bundle[CORE_RDW_WIN*CORE_CLUSTERS + 2 + CORE_IDX_W + CORE_RGEN_W + 1] =
        redir_act_taken;
    o_dbg_redir_bundle[CORE_RDW_WIN*CORE_CLUSTERS + 2 + CORE_IDX_W + CORE_RGEN_W + 2] =
        br_inflight | wfi_halt;
    o_dbg_redir_bundle[CORE_RDW_WIN*CORE_CLUSTERS + 2 + CORE_IDX_W + CORE_RGEN_W + 3] =
        recovering;
    o_dbg_redir_bundle[CORE_RDW_WIN*CORE_CLUSTERS + 6 + CORE_IDX_W + CORE_RGEN_W +: CORE_OCC_W] =
        rob_occupied;
  end
  // Wave 27 Phase 1B (Fix 4): Core-Integrated Dual-Port Ztso Speculative Load Snoop & Eviction Engine.
  // Tracks ALL 5 load paths (nb_ld0, nb_ld1, ep_ld, Tile-L0 fast0, Tile-L0 fast1), clears up to
  // RET_N=4 retiring loads/cycle, and invalidates on BOTH external snoops and L1D evictions!
  generate
    if (CORE_ZTSO_SNOOP_EN) begin : g_core_ztso_snoop
      localparam int unsigned CZ_LQ_IDX_W = (CORE_LQ_N <= 1) ? 1 : $clog2(CORE_LQ_N);
      logic [CORE_LQ_N-1:0]   cz_trk_valid_w;
      logic [CORE_IDX_W-1:0]  cz_slot_rob_q [0:CORE_LQ_N-1];
      logic [CORE_XLEN-7:0]   cz_slot_cl_q  [0:CORE_LQ_N-1];
      logic [CORE_LQ_N-1:0]   cz_ret_mask_c;

      logic                   cz_ep_ld_fire_c;
      logic                   cz_ld0_raw_v_c, cz_ld1_raw_v_c;
      logic [CORE_XLEN-1:0]   cz_ld0_pa_c,    cz_ld1_pa_c;
      logic [CORE_IDX_W-1:0]  cz_ld0_rob_c,   cz_ld1_rob_c;
      logic                   cz_ld0_exec_v_c, cz_ld1_exec_v_c;
      logic [CZ_LQ_IDX_W-1:0] cz_ld0_idx_c,   cz_ld1_idx_c;
      logic                   cz_fflush_c, cz_pflush_c;
      logic [CORE_IDX_W-1:0]  cz_pflush_rob_c;
      logic [CZ_LQ_IDX_W-1:0] cz_replay_lq_w;

      // P1-R2-1 + W4 v3.1 Phase 4B: Track ONLY uop.ztso==1 loads; exclude ROB-head serialized MMIO/device (`ser_dev_out_q`)!
      assign ztso_any_active_c = ztso_en_c || (|rob_uop_ztso_q) || (|cz_trk_valid_w);
      assign cz_ep_ld_fire_c = lsu_pool_mem_req_valid && lsu_pool_mem_req_ready &&
                               !lsu_pool_mem_req.we && !lsu_pool_mem_req.amo &&
                               !lsu_pool_mem_req.size[2] && !lq_flush && !ser_dev_out_q &&
                               rob_uop_ztso_q[ep_mem_rob_index];
      assign cz_ld0_raw_v_c  = ((nb_ld0_accept_c || uc_l0_fast_fire_c) && lq_req_ztso_w) || cz_ep_ld_fire_c;
      assign cz_ld0_pa_c     = cz_ep_ld_fire_c ? lsu_pool_mem_req.addr : uc_l0_pa_c;
      assign cz_ld0_rob_c    = cz_ep_ld_fire_c ? ep_mem_rob_index      : lq_tx_req.id.rob_index;

      assign cz_ld1_raw_v_c  = (nb_ld1_accept_c || uc_l0_fast2_fire_c) && lq_req2_ztso_w;
      assign cz_ld1_pa_c     = uc_l0_pa2_c;
      assign cz_ld1_rob_c    = lq_req2.id.rob_index;

      assign cz_fflush_c     = rob_flush_pulse || trap_decision;
      assign cz_pflush_c     = !cz_fflush_c && br_rec_fire_c && !br_rec_keep_cnt_c[CORE_IDX_W];
      assign cz_pflush_rob_c = CORE_IDX_W'(rob_head_index[0] + br_rec_keep_cnt_c[CORE_IDX_W-1:0]);

      logic                   cz_free0_v_c, cz_free1_v_c;
      logic [CZ_LQ_IDX_W-1:0] cz_free0_idx_c, cz_free1_idx_c;

      // Pure FF-state free-slot scan (zero combinational path from load-issue back into track_full)
      always_comb begin : comb_cz_free_slots
        cz_free0_v_c   = 1'b0;
        cz_free1_v_c   = 1'b0;
        cz_free0_idx_c = {CZ_LQ_IDX_W{1'b0}};
        cz_free1_idx_c = {CZ_LQ_IDX_W{1'b0}};
        if (ztso_any_active_c) begin
          for (int unsigned k = 0; k < CORE_LQ_N; k++) begin
            if (!cz_trk_valid_w[k]) begin
              if (!cz_free0_v_c) begin
                cz_free0_v_c   = 1'b1;
                cz_free0_idx_c = CZ_LQ_IDX_W'(k);
              end else if (!cz_free1_v_c) begin
                cz_free1_v_c   = 1'b1;
                cz_free1_idx_c = CZ_LQ_IDX_W'(k);
              end
            end
          end
        end
        ztso_track_full_eff_c        = ztso_any_active_c && !cz_free0_v_c;
        ztso_track_almost_full_eff_c = ztso_any_active_c && (!cz_free0_v_c || !cz_free1_v_c);
      end

      always_comb begin : comb_cz_alloc_retire
        logic                   dup0_v, dup1_v, r_hit_v;
        logic [CZ_LQ_IDX_W-1:0] dup0_idx, dup1_idx;
        cz_ret_mask_c = {CORE_LQ_N{1'b0}};
        dup0_v        = 1'b0;
        dup1_v        = 1'b0;
        r_hit_v       = 1'b0;
        dup0_idx      = {CZ_LQ_IDX_W{1'b0}};
        dup1_idx      = {CZ_LQ_IDX_W{1'b0}};

        if (ztso_any_active_c) begin
          for (int unsigned k = 0; k < CORE_LQ_N; k++) begin
            r_hit_v = 1'b0;
            if (cz_trk_valid_w[k]) begin
              for (int unsigned l = 0; l < CORE_RET_N; l++) begin
                if (rob_retire_ack[l] && !trap_decision && (cz_slot_rob_q[k] == rob_head_index[l])) begin
                  r_hit_v = 1'b1;
                end
              end
              cz_ret_mask_c[k] = r_hit_v;
              if (!r_hit_v && !dup0_v &&
                  (cz_slot_rob_q[k] == cz_ld0_rob_c) &&
                  (cz_slot_cl_q[k]  == cz_ld0_pa_c[CORE_XLEN-1:6])) begin
                dup0_v   = 1'b1;
                dup0_idx = CZ_LQ_IDX_W'(k);
              end
              if (!r_hit_v && !dup1_v &&
                  (cz_slot_rob_q[k] == cz_ld1_rob_c) &&
                  (cz_slot_cl_q[k]  == cz_ld1_pa_c[CORE_XLEN-1:6])) begin
                dup1_v   = 1'b1;
                dup1_idx = CZ_LQ_IDX_W'(k);
              end
            end
          end
        end

        cz_ld0_idx_c    = dup0_v ? dup0_idx : cz_free0_idx_c;
        cz_ld0_exec_v_c = ztso_any_active_c && cz_ld0_raw_v_c && !cz_fflush_c && (dup0_v || cz_free0_v_c);

        if (dup1_v) begin
          cz_ld1_idx_c    = dup1_idx;
          cz_ld1_exec_v_c = ztso_any_active_c && cz_ld1_raw_v_c && !cz_fflush_c &&
                            !(cz_ld0_exec_v_c && (dup1_idx == cz_ld0_idx_c));
        end else if (cz_ld0_exec_v_c && !dup0_v) begin
          cz_ld1_idx_c    = cz_free1_idx_c;
          cz_ld1_exec_v_c = ztso_any_active_c && cz_ld1_raw_v_c && !cz_fflush_c && cz_free1_v_c;
        end else begin
          cz_ld1_idx_c    = cz_free0_idx_c;
          cz_ld1_exec_v_c = ztso_any_active_c && cz_ld1_raw_v_c && !cz_fflush_c && cz_free0_v_c;
        end
      end

      always_ff @(posedge clk) begin : ff_cz_slot_meta
        if (ztso_any_active_c) begin
          if (cz_ld0_exec_v_c) begin
            cz_slot_rob_q[cz_ld0_idx_c] <= cz_ld0_rob_c;
            cz_slot_cl_q[cz_ld0_idx_c]  <= cz_ld0_pa_c[CORE_XLEN-1:6];
          end
          if (cz_ld1_exec_v_c) begin
            cz_slot_rob_q[cz_ld1_idx_c] <= cz_ld1_rob_c;
            cz_slot_cl_q[cz_ld1_idx_c]  <= cz_ld1_pa_c[CORE_XLEN-1:6];
          end
        end
      end

      mosaic_ztso_snoop #(
          .LQ_DEPTH    (CORE_LQ_N),
          .ROB_W       (CORE_IDX_W),
          .PA_W        (CORE_XLEN),
          .CL_OFF_W    (6),
          .ROB_ENTRIES (CORE_ROB_N)
      ) u_core_ztso_snoop (
          .clk_i               (clk),
          .rst_i               (rst),
          .ztso_en_i           (ztso_any_active_c),
          .rob_head_i          (rob_head_index[0]),
          .ld_exec_valid_i     (cz_ld0_exec_v_c),
          .ld_exec_lq_idx_i    (cz_ld0_idx_c),
          .ld_exec_rob_i       (cz_ld0_rob_c),
          .ld_exec_pa_i        (cz_ld0_pa_c),
          .ld_exec2_valid_i    (cz_ld1_exec_v_c),
          .ld_exec2_lq_idx_i   (cz_ld1_idx_c),
          .ld_exec2_rob_i      (cz_ld1_rob_c),
          .ld_exec2_pa_i       (cz_ld1_pa_c),
          .ld_retire_valid_i   (1'b0),
          .ld_retire_lq_idx_i  ({CZ_LQ_IDX_W{1'b0}}),
          .ld_retire_mask_i    (cz_ret_mask_c),
          .ld_flush_valid_i    (cz_fflush_c || cz_pflush_c),
          .ld_flush_all_i      (cz_fflush_c),
          .ld_flush_rob_i      (cz_pflush_rob_c),
          .snoop_inv_valid_i   (loc_snoop_all_i || ext_write_valid),
          .snoop_inv_all_i     (loc_snoop_all_i),
          .snoop_inv_pa_i      (ext_write_addr),
          .evict_inv_valid_i   (dc_evict_valid),
          .evict_inv_pa_i      (dc_evict_pa),
          .ztso_replay_valid_o (ztso_int_replay_v_w),
          .ztso_replay_rob_o   (ztso_int_replay_rob_w),
          .ztso_replay_lq_idx_o(cz_replay_lq_w),
          .ztso_snoop_busy_o   (ztso_int_snoop_busy_w),
          .tracked_valid_o     (cz_trk_valid_w),
          .replay_ctr_o        (ztso_int_replay_ctr_w)
      );

      assign ztso_int_replay_lq_w = 16'(cz_replay_lq_w);
      /* verilator lint_off UNUSEDSIGNAL */
      logic _unused_ext_ztso_in;
      assign _unused_ext_ztso_in = ztso_replay_valid_i ^ (^ztso_replay_rob_idx_i) ^ ztso_track_full_i;
      /* verilator lint_on UNUSEDSIGNAL */
    end else begin : g_no_core_ztso_snoop
      assign ztso_any_active_c            = ztso_en_c;
      assign ztso_track_full_eff_c        = ztso_track_full_i;
      assign ztso_track_almost_full_eff_c = ztso_track_full_i;
      assign ztso_int_replay_v_w          = 1'b0;
      assign ztso_int_replay_rob_w        = {CORE_IDX_W{1'b0}};
      assign ztso_int_replay_lq_w         = 16'd0;
      assign ztso_int_snoop_busy_w        = 1'b0;
      assign ztso_int_replay_ctr_w        = 32'd0;
    end
  endgenerate

  assign o_dbg_fetch_state = CORE_ZTSO_SNOOP_EN
      ? {61'd0,
         ztso_int_snoop_busy_w,
         ztso_int_replay_v_w,
         ztso_en_c,
         ztso_int_replay_lq_w,
         16'(ztso_int_replay_rob_w),
         ztso_int_replay_ctr_w}
      : (ZTSO_OBS_EXPORT
      ? {28'd0,
         ztso_en_c,
         rob_flush_pulse,
         (br_rec_fire_c && !br_rec_keep_cnt_c[CORE_IDX_W]),
         (ztso_en_c && lsu_pool_mem_req_valid && lsu_pool_mem_req_ready && !lsu_pool_mem_req.we && !lq_flush),
         16'(CORE_IDX_W'(rob_head_index[0] + br_rec_keep_cnt_c[CORE_IDX_W-1:0])),
         16'(ep_mem_rob_index),
         lsu_pool_mem_req.addr}
      : fetch_dbg_state);
  generate
    if (ZTSO_OBS_EXPORT || CORE_ZTSO_SNOOP_EN) begin : g_ztso_obs_unused
      /* verilator lint_off UNUSEDSIGNAL */
      logic ztso_unused_fdbg;
      assign ztso_unused_fdbg = ^fetch_dbg_state;
      /* verilator lint_on UNUSEDSIGNAL */
    end
  endgenerate

  assign o_squash_underflow_ctr = squash_under_ctr;
  assign o_squash_not_committed_ctr = squash_nc_ctr;
  assign o_journal_overflow_ctr = journal_ovf_ctr;
  assign o_rob_occupied = 32'(rob_occupied);
  assign o_rob_free     = 32'(rob_free_rob);
  assign o_desc_live    = desc_live_ctr;
  assign o_wb_wr_ctr    = wb_wr_ctr;
  assign o_wb_wake_ctr  = wb_wake_ctr;
  assign o_wb_stale_ctr = wb_stale_ctr;
  assign o_wb_dup_ctr   = wb_dup_ctr;
  assign o_wb_collision_ctr = wb_collision_ctr;
  assign o_wb_drop_ctr  = wb_drop_ctr;

  always_ff @(posedge clk) begin
    if (rst) begin
      commit_ctr     <= 32'd0;
      redirect_ctr   <= 32'd0;
      recovering_ctr <= 32'd0;
      cycle_ctr      <= 32'd0;
      squash_under_ctr <= 32'd0;
      squash_nc_ctr    <= 32'd0;
      journal_ovf_ctr  <= 32'd0;
      squash_acc_ctr   <= 32'd0;
      ckpt_ctr         <= 32'd0;
    end else begin
      cycle_ctr      <= cycle_ctr + 32'd1;
`ifdef MOSAIC_FUS2_MUTANT_INSTRET_ONE
      commit_ctr     <= commit_ctr + 32'(retire_count);
`else
      commit_ctr     <= commit_ctr + 32'(retire_count) + 32'(retire_count_extra);
`endif
      redirect_ctr   <= redirect_ctr + {31'd0, redirect_valid};
      recovering_ctr <= recovering_ctr + {31'd0, recovering};
      squash_under_ctr <= squash_under_ctr + {31'd0, ren_squash_underflow};
      squash_nc_ctr    <= squash_nc_ctr + {31'd0, ren_squash_not_committed};
      journal_ovf_ctr  <= journal_ovf_ctr + {31'd0, ren_journal_overflow};
      squash_acc_ctr   <= squash_acc_ctr + {31'd0, ren_squash_accepted};
      ckpt_ctr         <= ckpt_ctr + {31'd0, ren_ckpt_valid};
    end
  end

  assign o_dbg_deliver_valid = fetch_out_valid;
  assign o_dbg_deliver_pc    = fetch_out_pc;
  assign o_dbg_deliver_bits  = fetch_deliv_bits;
  assign o_dbg_head_valid    = rob_head_valid[0];
  assign o_dbg_head_complete = rob_head_complete[0];
  assign o_dbg_head_index    = rob_head_index[0];
  assign o_dbg_head_pc       = rob_head_pc[0];
  assign o_dbg_desc_rd       = desc_rd;
  assign o_dbg_alloc_ctr     = disp_alloc_ctr;
  assign o_dbg_alloc_lane_ctr = disp_alloc_lane_ctr;
  assign o_dbg_group_ctr     = disp_group_ctr;
  assign o_dbg_insert_group_ctr = disp_insert_group_ctr;
  assign o_dbg_disp_occ_sum  = disp_occ_sum;
  assign o_dbg_iq_occ_sum    = iq_occ_sum;
  assign o_dbg_iqueue_occ_sum = iqueue_occ_sum;
  assign o_dbg_barrier_ctr   = barrier_ctr;
  assign o_dbg_group_offer_ctr = disp_group_offer_ctr;
  assign o_dbg_prefix_eligible_ctr = disp_prefix_eligible_ctr;
  assign o_dbg_fetch_rsp_ctr  = fetch_rsp_ctr;
  assign o_dbg_fetch_req_ctr  = fetch_req_ctr;
  assign o_dbg_recover_ctr    = recover_ctr;
  assign o_dbg_ins_ctr       = disp_ins_ctr;

  // ---------------------------------------------------------------- PMU (I-076)
  // The uop conservation triple, summed over the elaborated clusters. Each
  // cluster's own IQ exports `ins_total == grant_total + kill_total + count`;
  // summing every cluster preserves it, so `o_pmu_uop_insert_ctr` equals issue
  // + kill + the sum of o_c_count at every instant. The counter is a register
  // in mosaic_iq, not a pulse count re-derived here, so it cannot be one value
  // behind the state it names.
  always_comb begin
    o_pmu_uop_insert_ctr = 32'd0;
    o_pmu_uop_issue_ctr  = 32'd0;
    o_pmu_uop_kill_ctr   = 32'd0;
    for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
      o_pmu_uop_insert_ctr = o_pmu_uop_insert_ctr + c_ins_total[c];
      o_pmu_uop_issue_ctr  = o_pmu_uop_issue_ctr  + c_grant_total[c];
      o_pmu_uop_kill_ctr   = o_pmu_uop_kill_ctr   + c_kill_total[c];
    end
  end

  // The Zihpm event increments (I-076). One bit per implemented hpmcounter:
  // bit0 -> hpmcounter3 (L1D request hit), bit1 -> hpmcounter4 (L1D request
  // miss), bit2 -> hpmcounter5 (L1D line fill), bit3 -> hpmcounter6 (L1D dirty
  // writeback), bit4 -> hpmcounter7 (L1I fetch miss). The same pulses advance
  // the debug counters below, so the CSR-visible counter and the debug counter
  // cannot disagree about the event. config/pmu/p1.json is the record of the
  // mapping and of why each event landed on its counter.
  `ifdef MOSAIC_PMU_MUTANT_HPM_UNWIRED
    // NEGATIVE CONTROL (I-076): the event pulses are disconnected from the CSR
    // file, so every implemented hpmcounter stays at its reset value while the
    // debug counters still advance. CASE=pmu.zihpm_counts must fail on the
    // first read-back. tools/run_zihpm_controls.py builds this from an empty
    // directory and requires exit 1 with a named first failure.
    assign cnt_hpm_i = 5'd0;
  `else
    assign cnt_hpm_i = {ic_miss_p, dc_wb_p, dc_refill_p, dc_miss_p, dc_hit_p};
  `endif

  always_ff @(posedge clk) begin
    if (rst) begin
      pmu_dcache_hit_ctr    <= 32'd0;
      pmu_dcache_miss_ctr   <= 32'd0;
      pmu_dcache_refill_ctr <= 32'd0;
      pmu_dcache_wb_ctr     <= 32'd0;
      pmu_icache_miss_ctr   <= 32'd0;
    end else begin
      pmu_dcache_hit_ctr    <= pmu_dcache_hit_ctr    + {31'd0, dc_hit_p};
      pmu_dcache_miss_ctr   <= pmu_dcache_miss_ctr   + {31'd0, dc_miss_p};
      pmu_dcache_refill_ctr <= pmu_dcache_refill_ctr + {31'd0, dc_refill_p};
      pmu_dcache_wb_ctr     <= pmu_dcache_wb_ctr     + {31'd0, dc_wb_p};
      pmu_icache_miss_ctr   <= pmu_icache_miss_ctr   + {31'd0, ic_miss_p};
    end
  end

  `ifdef MOSAIC_PMU_MUTANT_DOUBLE_COMMIT
    // NEGATIVE CONTROL for CASE=pmu.trace_accounting: a squashed/replayed uop is
    // counted as though it retired. Every redirect adds one to the committed
    // count, so the counter no longer equals the retired-instruction trace the
    // case derives by hand. tools/run_pmu_controls.py builds this from an empty
    // directory and requires exit 1 with a named first failure.
    logic [31:0] pmu_commit_mutant_ctr;
    always_ff @(posedge clk) begin
      if (rst) pmu_commit_mutant_ctr <= 32'd0;
      else pmu_commit_mutant_ctr <= commit_ctr + redirect_ctr;
    end
    assign o_commit_ctr = pmu_commit_mutant_ctr;
  `else
    assign o_commit_ctr = commit_ctr;
  `endif
  assign o_pmu_dcache_txn_ctr    = dc_cpu_txn;
  assign o_pmu_dcache_hit_ctr    = pmu_dcache_hit_ctr;
  assign o_pmu_dcache_miss_ctr   = pmu_dcache_miss_ctr;
  assign o_pmu_dcache_refill_ctr = pmu_dcache_refill_ctr;
  assign o_pmu_dcache_wb_ctr     = pmu_dcache_wb_ctr;
  assign o_pmu_icache_miss_ctr   = pmu_icache_miss_ctr;
  // The readiness state the stall diagnosis reads: rename's map, its per-tag
  // allocation validity (the same vector dispatch folds from) and its per-tag
  // writeback-done bits.
  assign o_dbg_gen_valid     = ren_gen_valid;

  assign o_redirect_ctr  = redirect_ctr;
  assign o_recovering_ctr= recovering_ctr;
  assign o_cycle_ctr     = cycle_ctr;



  /* verilator lint_on PINCONNECTEMPTY */
  /* verilator lint_on UNUSEDPARAM */
endmodule : mosaic_core_sys_commit_pmu

`default_nettype wire
