// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_core_unconv_legacy -- Wave 2/3 Equal-Resource Unconventional Subsystems (GENERATE_UNCONV=1)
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

module mosaic_core_unconv_legacy
  import mosaic_core_internal_pkg::*;
#(
    parameter int unsigned           HART_ID = 1,
    parameter bit                    VEC_ENABLE = 1'b0,
    parameter bit                    CORE_ZTSO_SNOOP_EN = 1'b0,
    parameter bit                    USE_ICS55_HARD_SRAM = 1'b0,
    parameter bit                    CORE_BR_EXEC_RECOVER = 1'b0,
    parameter bit                    CORE_QMAP_EN = 1'b0,
    parameter bit                    CORE_FUSION_2TO1 = 1'b0,
    parameter int unsigned           FE_PREFUS_W = 1,
    parameter int unsigned           FE_PREFUS_CNT_W = 1,
    parameter int unsigned           FE_PREFUS_IDX_W = 1,
    parameter int unsigned           CORE_QMAP_OBS_N = 1,
    parameter bit                    CORE_PIPE_RENAME = 1'b0,
    parameter bit                    CORE_WCB_ACT_EN = 1'b0
) (
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                              amo_active_c,
    input  logic                              arb_sys_redirect,
    input  logic                              br_rec_fire_c,
    input  logic [CORE_OCC_W-1:0]             br_rec_keep_cnt_c,
    input  logic [CORE_ROB_N-1:0]             br_rec_younger_mask_c,
    input  logic [31:0]                       c_count [0:CORE_CLUSTERS-1],
    input  logic                              c_grant_valid [0:CORE_CLUSTERS-1],
    input  logic                              c_ins_ready [0:CORE_CLUSTERS-1],
    input  logic                              c_ins_valid [0:CORE_CLUSTERS-1],
    input  logic                              cache_en_i,
    input  logic                              clk,
    input  logic [31:0]                       commit_ctr,
    input  logic [CORE_WB_SOURCES-1:0]        core_wb_prod_ready,
    input  logic [CORE_WB_SOURCES-1:0]        core_wb_prod_valid,
    input  logic [63:0]                       csr_hgatp,
    input  logic                              csr_mret_valid,
    input  logic [1:0]                        csr_priv,
    input  logic [63:0]                       csr_satp,
    input  logic                              csr_sret_commit,
    input  logic                              csr_v,
    input  logic                              csr_v_xl,
    input  logic                              csr_we,
    input  logic [31:0]                       cycle_ctr,
    input  mosaic_pkg::decode_ctl_t           dbuf_ctl [0:CORE_ALLOC_N-1],
    input  logic [CORE_DBUF_CNT_W-1:0]        dbuf_occupancy,
    input  logic [CORE_XLEN-1:0]              dbuf_pc [0:CORE_ALLOC_N-1],
    input  logic [CORE_POP_CNT_W-1:0]         dbuf_pop_count,
    input  logic                              dbuf_valid [0:CORE_ALLOC_N-1],
    input  mosaic_uop_pkg::mem_rsp_t          dc_cpu_rsp,
    input  mosaic_uop_pkg::mem_rsp_t          dc_cpu_rsp2,
    input  logic                              dc_cpu_rsp2_is_imc_c,
    input  logic                              dc_cpu_rsp2_is_pf_c,
    input  logic                              dc_cpu_rsp2_is_vec_c,
    input  logic                              dc_cpu_rsp2_is_wcb_c,
    input  logic                              dc_cpu_rsp2_l0_stale_c,
    input  logic [CORE_CACHE_LINE_BYTES*8-1:0] dc_cpu_rsp2_line,
    input  logic [63:0]                       dc_cpu_rsp2_line_pa,
    input  logic                              dc_cpu_rsp2_line_valid,
    input  logic                              dc_cpu_rsp2_nb_killed_c,
    input  logic                              dc_cpu_rsp2_valid,
    input  logic                              dc_cpu_rsp_is_imc_c,
    input  logic                              dc_cpu_rsp_is_pf_c,
    input  logic                              dc_cpu_rsp_is_vec_c,
    input  logic                              dc_cpu_rsp_is_wcb_c,
    input  logic                              dc_cpu_rsp_l0_stale_c,
    input  logic [CORE_CACHE_LINE_BYTES*8-1:0] dc_cpu_rsp_line,
    input  logic [63:0]                       dc_cpu_rsp_line_pa,
    input  logic                              dc_cpu_rsp_line_valid,
    input  logic                              dc_cpu_rsp_nb_killed_c,
    input  logic                              dc_cpu_rsp_valid,
    input  logic [63:0]                       dc_evict_pa,
    input  logic                              dc_evict_valid,
    input  logic                              dc_miss_p,
    input  logic [63:0]                       dcache_inv_addr,
    input  logic                              dcache_inv_valid,
    input  logic [CORE_IDX_W-1:0]             desc_wr_index [0:CORE_ALLOC_N-1],
    input  logic [31:0]                       desc_wr_insn [0:CORE_ALLOC_N-1],
    input  logic [2:0]                        desc_wr_len [0:CORE_ALLOC_N-1],
    input  logic                              desc_wr_valid [0:CORE_ALLOC_N-1],
    input  logic [15:0]                       disp_head_age,
    input  mosaic_uop_pkg::uop_class_e        disp_head_class,
    input  logic                              disp_head_fire,
    input  logic [CORE_XLEN-1:0]              disp_head_pc,
    input  logic [CORE_IGEN_W-1:0]            disp_head_s1_gen,
    input  logic [CORE_TAG_W-1:0]             disp_head_s1_tag,
    input  logic                              disp_head_s1_v,
    input  logic [CORE_IGEN_W-1:0]            disp_head_s2_gen,
    input  logic [CORE_TAG_W-1:0]             disp_head_s2_tag,
    input  logic                              disp_head_s2_v,
    input  logic                              disp_head_valid,
    input  logic [CORE_XLEN-1:0]              disp_mem2_base_pm,
    input  logic [CORE_UOP_ID_W-1:0]          disp_mem2_id,
    input  logic [CORE_XLEN-1:0]              disp_mem2_imm_pm,
    input  logic                              disp_mem2_is_store,
    input  logic                              disp_mem2_ready,
    input  logic                              disp_mem2_valid,
    input  logic [CORE_XLEN-1:0]              disp_mem3_base_pm,
    input  logic [CORE_UOP_ID_W-1:0]          disp_mem3_id,
    input  logic [CORE_XLEN-1:0]              disp_mem3_imm_pm,
    input  logic                              disp_mem3_is_store,
    input  logic                              disp_mem3_ready,
    input  logic                              disp_mem3_valid,
    input  logic [CORE_XLEN-1:0]              disp_mem_base_pm,
    input  logic [CORE_UOP_ID_W-1:0]          disp_mem_id,
    input  logic [CORE_XLEN-1:0]              disp_mem_imm_pm,
    input  logic                              disp_mem_is_amo,
    input  logic                              disp_mem_is_lr,
    input  logic                              disp_mem_is_sc,
    input  logic                              disp_mem_is_store,
    input  logic                              disp_mem_ready,
    input  logic                              disp_mem_valid,
    input  logic [CORE_XLEN-1:0]              disp_qmap_ptr_pc,
    input  logic [1:0]                        disp_qmap_ptr_size,
    input  logic [CORE_XLEN-1:0]              disp_qmap_ptr_va,
    input  logic                              disp_qmap_ptr_valid,
    input  logic [CORE_XLEN-1:0]              disp_qmap_rdy_pc,
    input  logic [1:0]                        disp_qmap_rdy_size,
    input  logic [CORE_XLEN-1:0]              disp_qmap_rdy_va,
    input  logic                              disp_qmap_rdy_valid,
    input  logic [CORE_IGEN_W-1:0]            disp_rc_q_gen,
    input  logic [CORE_TAG_W-1:0]             disp_rc_q_tag,
    input  logic                              disp_rc_q_valid,
    input  mosaic_uop_pkg::mem_rsp_t          dmem_rsp,
    input  logic [1:0]                        eff_priv_c,
    input  logic                              ep_busy,
    input  mosaic_uop_pkg::mem_req_t          ep_mem_req,
    input  logic                              ep_mem_req_ready,
    input  logic                              ep_mem_req_valid,
    input  logic [CORE_RET_N*CORE_RD_W-1:0]   ev_rd,
    input  logic [CORE_RET_N-1:0]             ev_reg_we,
    input  logic [CORE_RET_N-1:0]             ev_trap,
    input  logic [CORE_RET_N-1:0]             ev_valid,
    input  logic [CORE_RET_N*CORE_XLEN-1:0]   ev_value,
    input  logic [63:0]                       ext_write_addr,
    input  logic [3:0]                        ext_write_bytes,
    input  logic                              ext_write_valid,
    input  logic                              fe_bpu_en_i,
    input  logic [FE_PREFUS_CNT_W-1:0]        fe_consumed_raw_cnt_c,
    input  logic                              fe_fast_fetch_en_i,
    input  logic                              fe_lbuf_pmp_any_en_c,
    input  logic [FE_PREFUS_W-1:0]            fe_pkt_fault_c,
    input  logic [FE_PREFUS_W-1:0]            fe_pkt_pmp_c,
    input  logic                              fe_pol_csr_we_c,
    input  logic [31:0]                       fe_policy_eff_c,
    input  logic [31:0]                       fe_sec_dom_tag_c,
    input  logic                              fp_state_dep_mem [0:CORE_ROB_N-1],
    input  mosaic_pkg::decode_ctl_t           grp_ctl [0:FE_PREFUS_W-1],
    input  logic [31:0]                       grp_in_bits,
    input  logic                              grp_in_fault,
    input  logic                              grp_in_illegal,
    input  logic [2:0]                        grp_in_len,
    input  logic [CORE_XLEN-1:0]              grp_in_pc,
    input  logic                              grp_in_pmp,
    input  logic [31:0]                       grp_lane_bits [0:FE_PREFUS_W-1],
    input  logic [2:0]                        grp_lane_len [0:FE_PREFUS_W-1],
    input  logic [CORE_XLEN-1:0]              grp_lane_pc [0:FE_PREFUS_W-1],
    input  logic                              grp_take,
    input  logic                              h_guest_mem [0:CORE_ROB_N-1],
    input  logic                              h_load_c,
    input  logic                              iptw_mem_req_valid,
    input  logic                              iq_push_valid,
    input  logic                              irq_valid,
    input  logic                              loc_fence_valid_c,
    input  logic [63:0]                       loc_inv_store_pa_c,
    input  logic                              loc_inv_store_valid_c,
    input  logic                              loc_snoop_all_i,
    input  logic                              lq2_st_aq_block_c,
    input  logic [31:0]                       lq_blocked_ctr,
    input  logic                              lq_bypass_c,
    input  logic [CORE_LQ_CNT_W-1:0]          lq_count,
    input  logic                              lq_flush,
    input  logic                              lq_hold_pflush_c,
    input  logic [$clog2(mosaic_cfg_pkg::MOSAIC_LQ_ENTRIES+1)-1:0] lq_inflight_count,
    input  mosaic_uop_pkg::lsu_req_t          lq_req2,
    input  logic                              lq_req2_valid,
    input  logic                              lq_req2_ztso_w,
    input  logic                              lq_req_ztso_w,
    input  logic [CORE_XLEN-1:0]              lq_result2_data,
    input  logic [CORE_IGEN_W-1:0]            lq_result2_dst_gen,
    input  logic [CORE_TAG_W-1:0]             lq_result2_dst_tag,
    input  logic                              lq_result2_dst_x0,
    input  logic                              lq_result2_fault,
    input  logic                              lq_result2_valid,
    input  logic [CORE_XLEN-1:0]              lq_result_data,
    input  logic [CORE_IGEN_W-1:0]            lq_result_dst_gen,
    input  logic [CORE_TAG_W-1:0]             lq_result_dst_tag,
    input  logic                              lq_result_dst_x0,
    input  logic                              lq_result_fault,
    input  logic                              lq_result_valid,
    input  logic                              lq_st_aq_block_c,
    input  logic [1:0]                        lq_tx_pbmt_c,
    input  logic                              lq_tx_ready,
    input  mosaic_uop_pkg::lsu_req_t          lq_tx_req,
    input  logic                              lq_tx_valid,
    input  logic                              lq_udtlb_ld1_ok_c,
    input  logic [2:0]                        mem_owner_q,
    input  logic [CORE_RGEN_W-1:0]            o_wb_pub1_gen,
    input  logic [CORE_IDX_W-1:0]             o_wb_pub1_index,
    input  logic                              o_wb_pub1_valid,
    input  logic [CORE_XLEN-1:0]              o_wb_pub1_value,
    input  logic [CORE_RGEN_W-1:0]            o_wb_pub_gen,
    input  logic [CORE_IDX_W-1:0]             o_wb_pub_index,
    input  logic                              o_wb_pub_valid,
    input  logic [CORE_XLEN-1:0]              o_wb_pub_value,
    input  logic [CORE_EWB_N*CORE_RGEN_W-1:0] o_wb_pubx_gen,
    input  logic [CORE_EWB_N*CORE_IDX_W-1:0]  o_wb_pubx_index,
    input  logic [CORE_EWB_N-1:0]             o_wb_pubx_valid,
    input  logic [CORE_EWB_N*CORE_XLEN-1:0]   o_wb_pubx_value,
    input  logic                              omni_vec_vta_ovr_c,
    input  logic                              ptw_mem_req_valid,
    input  logic [31:0]                       qmap_iq_obs_bits [0:CORE_QMAP_OBS_N-1],
    input  mosaic_pkg::decode_ctl_t           qmap_iq_obs_ctl [0:CORE_QMAP_OBS_N-1],
    input  logic [2:0]                        qmap_iq_obs_len [0:CORE_QMAP_OBS_N-1],
    input  logic [CORE_XLEN-1:0]              qmap_iq_obs_pc [0:CORE_QMAP_OBS_N-1],
    input  logic                              qmap_iq_obs_valid [0:CORE_QMAP_OBS_N-1],
    input  logic                              r1_valid_q [0:CORE_ALLOC_N-1],
    input  logic                              recovering,
    input  logic                              redirect_valid,
    input  logic                              ren_alloc_exhausted [0:CORE_ALLOC_N-1],
    input  logic                              ren_alloc_new_valid [0:CORE_ALLOC_N-1],
    input  logic [CORE_IGEN_W-1:0]            ren_new_gen [0:CORE_ALLOC_N-1],
    input  logic [CORE_TAG_W-1:0]             ren_new_tag [0:CORE_ALLOC_N-1],
    input  logic [CORE_IGEN_W-1:0]            ren_rs_gen [0:3*CORE_ALLOC_N-1],
    input  logic [CORE_TAG_W-1:0]             ren_rs_tag [0:3*CORE_ALLOC_N-1],
    input  logic [CORE_IGEN_W-1:0]            ren_wb1_gen,
    input  logic [CORE_TAG_W-1:0]             ren_wb1_tag,
    input  logic                              ren_wb1_valid_to_ren,
    input  logic [CORE_IGEN_W-1:0]            ren_wb_gen,
    input  logic [CORE_TAG_W-1:0]             ren_wb_tag,
    input  logic                              ren_wb_valid_to_ren,
    input  logic [CORE_EWB_N*CORE_IGEN_W-1:0] ren_wbx_gen,
    input  logic [CORE_EWB_N*CORE_TAG_W-1:0]  ren_wbx_tag,
    input  logic [CORE_EWB_N-1:0]             ren_wbx_valid_to_ren,
    input  logic                              ret_req [0:CORE_RET_N-1],
    input  logic [CORE_RGEN_W-1:0]            rob_alloc_gen [0:CORE_ALLOC_N-1],
    input  logic [CORE_IDX_W-1:0]             rob_alloc_index [0:CORE_ALLOC_N-1],
    input  logic                              rob_alloc_ok [0:CORE_ALLOC_N-1],
    input  logic                              rob_flush_pulse,
    input  logic [CORE_RGEN_W-1:0]            rob_head_gen [0:CORE_RET_N-1],
    input  logic [CORE_MEM_ID_W-1:0]          rob_head_id,
    input  logic [CORE_IDX_W-1:0]             rob_head_index [0:CORE_RET_N-1],
    input  logic [CORE_XLEN-1:0]              rob_head_pc [0:CORE_RET_N-1],
    input  logic                              rob_head_valid [0:CORE_RET_N-1],
    input  logic                              rob_retire_ack [0:CORE_RET_N-1],
    input  logic                              rst,
    input  logic [CORE_XLEN-1:0]              ser_addr_c,
    input  logic                              ser_dev_out_q,
    input  mosaic_uop_pkg::lsu_req_t          ser_hold_q,
    input  logic                              ser_hold_valid_q,
    input  logic                              ser_is_amo_c,
    input  logic                              ser_out_dev_c,
    input  logic                              ser_take_c,
    input  logic [CORE_SQ_CNT_W-1:0]          sq_count,
    input  logic [63:0]                       sq_drain_pa_c,
    input  logic                              sq_drain_pa_hi_v_c,
    input  mosaic_uop_pkg::lsu_req_t          sq_drain_req,
    input  logic                              sq_drain_valid,
    input  logic [CORE_SQ_N*CORE_SQ_ENTRY_W-1:0] sq_entry_pay,
    input  logic                              sq_inflight,
    input  logic                              sq_inflight_cmo_q,
    input  logic                              sq_inflight_cross_q,
    input  logic                              sq_inflight_eff_c,
    input  logic [63:0]                       sq_inflight_pa_q,
    input  logic [2:0]                        sq_inflight_size_q,
    input  logic [CORE_SQ_CNT_W-1:0]          st_fifo_cnt_q,
    input  logic [ST_FIFO_PTR_W-1:0]          st_fifo_head_q,
    input  logic [63:0]                       st_fifo_pa [0:CORE_SQ_N-1],
    input  logic [CORE_SQ_N-1:0]              st_fifo_pa_hi_v_q,
    input  logic [1:0]                        st_fifo_pbmt [0:CORE_SQ_N-1],
    input  logic [2:0]                        st_fifo_size [0:CORE_SQ_N-1],
    input  logic                              st_pop_c,
    input  logic                              sys_exc,
    input  logic                              sys_fence_i_q,
    input  logic                              sys_fence_q,
    input  logic                              sys_mret_q,
    input  logic                              sys_sfence_has_va_q,
    input  logic                              sys_sret_q,
    input  logic                              sys_wb_valid,
    input  logic                              tlb_hfence_gvma_valid,
    input  logic                              tlb_hfence_vvma_valid,
    input  logic                              tlb_satp_write,
    input  logic [63:0]                       tlb_sfence_va,
    input  logic                              tlb_sfence_valid,
    input  logic                              trap_decision,
    input  logic                              uc_dc_imc_inflight_q,
    input  logic                              uc_imc_bus_req_ready,
    input  logic                              uc_imc_bus_rsp_fault,
    input  logic [63:0]                       uc_imc_bus_rsp_rdata,
    input  logic                              uc_imc_bus_rsp_valid,
    input  logic                              uc_l0_nat_aligned2_c,
    input  logic                              uc_l0_nat_aligned_c,
    input  logic [63:0]                       uc_l0_pa2_c,
    input  logic [63:0]                       uc_l0_pa_c,
    input  logic                              uc_l0_pmp_allow,
    input  logic                              uc_l0_rsp2_consumed_c,
    input  logic                              uc_l0_rsp_consumed_c,
    input  logic [63:0]                       uc_l0_size2_bytes_c,
    input  logic [63:0]                       uc_l0_size_bytes_c,
    input  logic                              uc_pmp_allow_c,
    input  logic                              uc_tlb_probe_a_ok,
    input  logic                              uc_tlb_probe_hit,
    input  logic [63:0]                       uc_tlb_probe_pa,
    input  logic [1:0]                        uc_tlb_probe_pbmt,
    input  logic                              uc_tlb_probe_perm_ok,
    input  logic                              unconv_bctrl_en_i,
    input  logic                              unconv_lt_en_i,
    input  logic                              unconv_mpp_en_i,
    input  logic                              unconv_shadow_en_i,
    input  logic                              unconv_spec_off_i,
    input  logic                              unconv_vrep_en_i,
    input  logic                              vec_alu_exec_valid,
    input  logic [63:0]                       vec_alu_scalar,
    input  logic                              vec_block,
    input  logic                              vec_desc_illegal,
    input  logic [63:0]                       vec_mem_req_addr,
    input  logic                              vec_mem_req_ready,
    input  logic                              vec_mem_req_valid,
    input  logic                              vec_mem_req_we,
    input  mosaic_pkg::vec_payload_t          vec_pay_q,
    input  logic                              vec_pool_done,
    input  logic [1:0]                        vec_state_q,
    input  logic                              vec_valid_q,
    input  logic [63:0]                       vec_vl,
    input  logic [63:0]                       vec_vlmax,
    input  logic [CORE_VEC_SLOTS*5-1:0]       vec_vrf_wr_base,
    input  logic [CORE_VEC_SLOTS*64-1:0]      vec_vrf_wr_data,
    input  logic [CORE_VEC_SLOTS*7-1:0]       vec_vrf_wr_elem,
    input  logic [CORE_VEC_SLOTS-1:0]         vec_vrf_wr_gnt,
    input  logic [CORE_VEC_SLOTS*4-1:0]       vec_vrf_wr_lmul,
    input  logic [CORE_VEC_SLOTS*3-1:0]       vec_vrf_wr_sew,
    input  logic [CORE_VEC_SLOTS-1:0]         vec_vrf_wr_valid,
    input  logic [63:0]                       vec_vstart,
    input  logic [63:0]                       vec_vtype,
    input  logic                              w22_dmem_wr_inv_c,
    input  logic [63:0]                       w22_dmem_wr_pa_c,
    input  mosaic_uop_pkg::wb_event_t         wb3_ev,
    input  logic                              wb3_valid,
    input  logic [63:0]                       wcb_dc_inflight_pa_q,
    input  logic                              wcb_dc_inflight_q,
    input  logic                              wcb_empty_c,
    input  logic                              wcb_ld0_block_c,
    input  logic                              wcb_ld1_block_c,
    input  logic [CORE_WCB_N*CORE_WCB_TAG_W-1:0] wcb_line_tag_flat_c,
    input  logic [CORE_WCB_N-1:0]             wcb_line_valid_c,
    input  logic                              wcb_st_strict_wait_c,
    input  logic                              wfi_halt,
    input  logic                              xlate_active_c,
    input  logic                              ztso_ep_ld0_blk_c,
    input  logic                              ztso_mid_macro_ld0_c,
    input  logic                              ztso_mid_macro_ld1_c,
    input  logic                              ztso_track_almost_full_eff_c,
    input  logic                              ztso_track_full_eff_c,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic                              l8_inflight_busy_w,
    output logic                              l8_inflight_fill_ok_w,
    output logic                              l8_inflight_spec_w,
    output logic [63:0]                       l8_prev_req_pa_w,
    output logic                              l8_prev_req_spec_w,
    output logic                              l8_prev_req_valid_w,
    output logic [2:0]                        o_unconv_bctrl_mode,
    output logic [31:0]                       o_unconv_fusion_pkt_cnt,
    output logic [31:0]                       o_unconv_l0_hit_cnt,
    output logic [31:0]                       o_unconv_l0_inv_cnt,
    output logic [31:0]                       o_unconv_lt_l_cnt,
    output logic [31:0]                       o_unconv_lt_t_cnt,
    output logic [31:0]                       o_unconv_mpp_drop_cnt,
    output logic [31:0]                       o_unconv_mpp_issued_cnt,
    output logic [31:0]                       o_unconv_rc_hit_cnt,
    output logic [31:0]                       o_unconv_rc_miss_cnt,
    output logic [31:0]                       o_unconv_shadow_pf_cnt,
    output logic [31:0]                       o_unconv_tok_fallback_cnt,
    output logic [31:0]                       o_unconv_tok_val_hit_cnt,
    output logic [31:0]                       o_unconv_vrep_comp_cnt,
    output logic [CORE_IGEN_W-1:0]            qmap_ld_ret_gen_q,
    output logic [CORE_TAG_W-1:0]             qmap_ld_ret_tag_q,
    output logic                              qmap_ld_ret_v_q,
    output logic [CORE_XLEN-1:0]              qmap_ld_ret_val_q,
    output logic                              uc_b2_en_c,
    output logic                              uc_fus_any_live_c,
    output logic                              uc_imc_bus_active_q,
    output logic                              uc_imc_bus_dirty_q,
    output logic                              uc_imc_bus_inflight_q,
    output mosaic_uop_pkg::mem_req_t          uc_imc_bus_req,
    output logic                              uc_imc_bus_req_valid,
    output logic                              uc_l0_fast2_fire_c,
    output logic                              uc_l0_fast_fire_c,
    output logic [63:0]                       uc_l0_req2_data_w,
    output mosaic_uop_pkg::lsu_rsp_t          uc_l0_rsp2_eff_c,
    output logic                              uc_l0_rsp2_valid_q,
    output mosaic_uop_pkg::lsu_rsp_t          uc_l0_rsp_eff_c,
    output logic                              uc_l0_rsp_valid_q,
    output logic [63:0]                       uc_l0_src_data_c,
    output logic                              uc_l0_tok_direct0_c,
    output logic                              uc_l0_tok_direct1_c,
    output logic [CORE_TGT_W-1:0]             uc_lt_dst_cluster_w,
    output logic                              uc_lt_legal_w,
    output logic [63:0]                       uc_pmp_probe_pa_c,
    output logic [63:0]                       uc_rc_rd_data_w,
    output logic                              uc_rc_rd_hit_w,
    output logic [63:0]                       uc_tlb_probe_va,
    output logic                              uc_tlb_probe_valid,
    output logic [63:0]                       uc_tok_val_data_w,
    output logic                              uc_vrep_cand_c,
    output logic                              uc_vrep_done_q,
    output logic                              uc_vrep_fb_pulse_q,
    output logic                              uc_vrep_wr_active_c,
    output logic [CORE_VEC_SLOTS*5-1:0]       uc_vrep_wr_base_c,
    output logic [CORE_VEC_SLOTS*64-1:0]      uc_vrep_wr_data_c,
    output logic [CORE_VEC_SLOTS*7-1:0]       uc_vrep_wr_elem_c,
    output logic [CORE_VEC_SLOTS*4-1:0]       uc_vrep_wr_lmul_c,
    output logic [CORE_VEC_SLOTS*3-1:0]       uc_vrep_wr_sew_c,
    output logic [CORE_VEC_SLOTS-1:0]         uc_vrep_wr_valid_c
);
  /* verilator lint_off UNUSEDPARAM */
  /* verilator lint_off PINCONNECTEMPTY */
  /* verilator lint_off UNUSEDSIGNAL */
  logic                       uc_bctrl_stop_admit;
  mosaic_uop_pkg::lsu_rsp_t   uc_l0_rsp_q, uc_l0_rsp2_q;
  /* verilator lint_on UNUSEDSIGNAL */




  assign l8_prev_req_valid_w   = 1'b0;
  assign l8_prev_req_pa_w      = 64'd0;
  assign l8_prev_req_spec_w    = 1'b0;
  assign l8_inflight_busy_w    = 1'b0;
  assign l8_inflight_fill_ok_w = 1'b0;
  assign l8_inflight_spec_w    = 1'b0;

  localparam int unsigned UC_PRF_TAG_W = (CORE_PRF_N <= 1) ? 1 : $clog2(CORE_PRF_N);
  localparam int unsigned UC_CLUS_W    = (CORE_CLUSTERS <= 1) ? 1 : $clog2(CORE_CLUSTERS);

  logic uc_b3_en_c;
  assign uc_b2_en_c = unconv_mpp_en_i && !unconv_spec_off_i;
  assign uc_b3_en_c = unconv_shadow_en_i && !unconv_spec_off_i && !csr_v && !csr_v_xl;

  // Edge tracking & security generation counters
  logic        uc_b2_en_q;
  logic        uc_b2_en_fall_c;
  logic [15:0] uc_perm_gen_q, uc_line_ver_q;
  logic [15:0] uc_l0_ver_q, uc_l0_inst_gen_q, uc_l0_owner_gen_q;
  logic        uc_l0_wrap_flush_c;
  logic [7:0]  uc_rc_owner_gen_q;
  logic [15:0] uc_fetch_occ_id_q;
  logic [7:0]  uc_ctx_gen_q;

  assign uc_b2_en_fall_c   = uc_b2_en_q && !uc_b2_en_c;
  assign uc_l0_wrap_flush_c = (uc_l0_ver_q >= 16'hFFFE) ||
                              (uc_l0_inst_gen_q >= 16'hFFFE) ||
                              (uc_l0_owner_gen_q >= 16'hFFFE) ||
                              (uc_perm_gen_q >= 16'hFFFE);

  // Shared core condition summaries across unpacked arrays
  logic uc_ret_any_c, uc_rob_alloc_ok0_c, uc_ren_exhaust_any_c;
  logic [3:0] uc_grant_ones_c;
  logic uc_iq_stall_any_c, uc_iq_empty_all_c;
  always_comb begin
    uc_ret_any_c         = 1'b0;
    uc_rob_alloc_ok0_c   = rob_alloc_ok[0];
    uc_ren_exhaust_any_c = 1'b0;
    uc_grant_ones_c      = 4'd0;
    uc_iq_stall_any_c    = 1'b0;
    uc_iq_empty_all_c    = 1'b1;
    for (int unsigned l = 0; l < CORE_RET_N; l++) begin
      if (ret_req[l] && rob_retire_ack[l]) uc_ret_any_c = 1'b1;
    end
    for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
      if (ren_alloc_exhausted[a]) uc_ren_exhaust_any_c = 1'b1;
    end
    for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
      if (c_grant_valid[c]) uc_grant_ones_c = uc_grant_ones_c + 4'd1;
      if (c_ins_valid[c] && !c_ins_ready[c]) uc_iq_stall_any_c = 1'b1;
      if (c_count[c] != 32'd0) uc_iq_empty_all_c = 1'b0;
    end
  end

  // Per-ROB-slot non-architectural observation metadata (for validated training & B1)
  logic [63:0] uc_rob_pc_mem   [0:CORE_ROB_N-1];
  logic [31:0] uc_rob_insn_mem [0:CORE_ROB_N-1];
  logic        uc_rob_rvc_mem  [0:CORE_ROB_N-1];
  logic [63:0] uc_rob_va_mem   [0:CORE_ROB_N-1];
  logic [CORE_ROB_N-1:0] uc_rob_load_mem;

  // Committed scalar register snapshot (mirror of architectural retire writebacks)
  logic [63:0] uc_arch_regs_q [0:31];

  // Wave 13A-6: Clock-only unreset per-ROB observation payloads (guarded by uc_rob_load_mem)
  always_ff @(posedge clk) begin : uc_rob_pay_ff
    for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
      if (desc_wr_valid[a]) begin
        uc_rob_pc_mem[desc_wr_index[a]]   <= dbuf_pc[a];
        uc_rob_insn_mem[desc_wr_index[a]] <= desc_wr_insn[a];
        uc_rob_rvc_mem[desc_wr_index[a]]  <= (desc_wr_len[a] == 3'd2);
      end
    end
    if (disp_mem_valid && disp_mem_ready && !disp_mem_is_store &&
        !disp_mem_is_amo && !disp_mem_is_lr && !disp_mem_is_sc) begin
      uc_rob_va_mem[disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]] <= disp_mem_base_pm + disp_mem_imm_pm;
    end
    if (CORE_QMAP_EN && CORE_DUAL_MEM && disp_mem2_valid && disp_mem2_ready && !disp_mem2_is_store) begin
      uc_rob_va_mem[disp_mem2_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]] <= disp_mem2_base_pm + disp_mem2_imm_pm;
    end
    if (CORE_QMAP_EN && CORE_LSU_2L1S && disp_mem3_valid && disp_mem3_ready && !disp_mem3_is_store) begin
      uc_rob_va_mem[disp_mem3_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]] <= disp_mem3_base_pm + disp_mem3_imm_pm;
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      uc_b2_en_q         <= 1'b0;
      uc_perm_gen_q      <= 16'd1;
      uc_line_ver_q      <= 16'd1;
      uc_l0_ver_q        <= 16'd1;
      uc_l0_inst_gen_q   <= 16'd1;
      uc_l0_owner_gen_q  <= 16'd1;
      uc_rc_owner_gen_q  <= 8'd1;
      uc_fetch_occ_id_q  <= 16'd1;
      uc_ctx_gen_q       <= 8'd1;
      uc_rob_load_mem    <= {CORE_ROB_N{1'b0}};
      for (int i = 0; i < 32; i++) begin
        uc_arch_regs_q[i] <= 64'd0;
      end
    end else begin
      uc_b2_en_q <= uc_b2_en_c;
      if (iq_push_valid) uc_fetch_occ_id_q <= uc_fetch_occ_id_q + 16'd1;

      if (uc_l0_wrap_flush_c) begin
        uc_perm_gen_q     <= 16'd1;
        uc_l0_ver_q       <= 16'd1;
        uc_l0_inst_gen_q  <= 16'd1;
        uc_l0_owner_gen_q <= 16'd1;
        if (tlb_satp_write || tlb_sfence_valid || csr_we ||
            trap_decision || csr_mret_valid || csr_sret_commit) begin
          uc_ctx_gen_q <= uc_ctx_gen_q + 8'd1;
        end
      end else begin
        if (tlb_satp_write || tlb_sfence_valid || csr_we ||
            trap_decision || csr_mret_valid || csr_sret_commit) begin
          uc_perm_gen_q <= uc_perm_gen_q + 16'd1;
          uc_ctx_gen_q  <= uc_ctx_gen_q + 8'd1;
        end
        if (loc_fence_valid_c || uc_b2_en_fall_c) begin
          uc_l0_ver_q <= uc_l0_ver_q + 16'd1;
        end
        if (tlb_satp_write || tlb_sfence_valid || trap_decision ||
            csr_mret_valid || csr_sret_commit) begin
          uc_l0_owner_gen_q <= uc_l0_owner_gen_q + 16'd1;
        end
        if (loc_fence_valid_c || uc_b2_en_fall_c || tlb_satp_write || tlb_sfence_valid ||
            csr_we || trap_decision || csr_mret_valid || csr_sret_commit) begin
          uc_l0_inst_gen_q <= uc_l0_inst_gen_q + 16'd1;
        end
      end
      if (CORE_QMAP_EN
          ? ((ep_mem_req_valid && ep_mem_req_ready && ep_mem_req.amo) ||
             (vec_mem_req_valid && vec_mem_req_ready && vec_mem_req_we) ||
             loc_fence_valid_c || (ser_take_c && ser_is_amo_c))
          : ((ep_mem_req_valid && ep_mem_req_ready && (ep_mem_req.we || ep_mem_req.amo)) ||
             (vec_mem_req_valid && vec_mem_req_ready && vec_mem_req_we) ||
             ext_write_valid || loc_fence_valid_c || (ser_take_c && ser_is_amo_c))) begin
        uc_line_ver_q <= uc_line_ver_q + 16'd1;
      end
      if (tlb_satp_write || tlb_sfence_valid) begin
        uc_rc_owner_gen_q <= uc_rc_owner_gen_q + 8'd1;
      end

      for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
        if (desc_wr_valid[a]) begin
          uc_rob_load_mem[desc_wr_index[a]] <= 1'b0;
        end
      end
      if (disp_mem_valid && disp_mem_ready && !disp_mem_is_store &&
          !disp_mem_is_amo && !disp_mem_is_lr && !disp_mem_is_sc) begin
        uc_rob_load_mem[disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]] <= 1'b1;
      end
      if (CORE_QMAP_EN && CORE_DUAL_MEM && disp_mem2_valid && disp_mem2_ready && !disp_mem2_is_store) begin
        uc_rob_load_mem[disp_mem2_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]] <= 1'b1;
      end
      if (CORE_QMAP_EN && CORE_LSU_2L1S && disp_mem3_valid && disp_mem3_ready && !disp_mem3_is_store) begin
        uc_rob_load_mem[disp_mem3_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]] <= 1'b1;
      end
      if (rob_flush_pulse) begin
        uc_rob_load_mem <= {CORE_ROB_N{1'b0}};
      end else if (br_rec_fire_c) begin
        for (int unsigned i = 0; i < CORE_ROB_N; i++) begin
          if (br_rec_younger_mask_c[i]) begin
            uc_rob_load_mem[i] <= 1'b0;
          end
        end
      end

      for (int unsigned l = 0; l < CORE_RET_N; l++) begin
        if (ev_valid[l] && !ev_trap[l] && ev_reg_we[l]) begin
          logic [4:0] ret_rd_v;
          ret_rd_v = ev_rd[l*CORE_RD_W +: 5];
          if (ret_rd_v != 5'd0) begin
            uc_arch_regs_q[ret_rd_v] <= ev_value[l*CORE_XLEN +: CORE_XLEN];
          end
        end
      end
    end
  end

  // Forward declarations of B4 control budget wires consumed by B1/B2/B3
  logic [1:0] uc_bctrl_lt_bias_w;
  logic [3:0] uc_bctrl_mpp_budget_w;
  logic [3:0] uc_bctrl_shadow_cap_w;
  logic [3:0] uc_bctrl_vec_quota_w;

  // --------------------------------------------------------------------------
  // B1.1: Criticality-aware L/T Classifier (mosaic_lt_classifier)
  // --------------------------------------------------------------------------
  logic [CORE_CLUSTERS-1:0]     uc_lt_cap_mask_c, uc_lt_owner_mask_c, uc_lt_credit_mask_c, uc_lt_is_t_mask_c;
  logic [CORE_CLUSTERS*4-1:0]   uc_lt_occ_c;
  logic [UC_CLUS_W-1:0]         uc_wb_clus_c;

  always_comb begin
    uc_wb_clus_c = '0;

    for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
      if (core_wb_prod_valid[c] && core_wb_prod_ready[c]) begin
        uc_wb_clus_c = UC_CLUS_W'(c);
      end
      uc_lt_cap_mask_c[c]    = 1'b1;
      uc_lt_owner_mask_c[c]  = 1'b1;
      uc_lt_credit_mask_c[c] = c_ins_ready[c];
      uc_lt_is_t_mask_c[c]   = (CORE_CLUSTERS > 1) ? (c == (CORE_CLUSTERS - 1)) : 1'b0;
      uc_lt_occ_c[c*4 +: 4]  = (c_count[c] > 32'd15) ? 4'd15 : c_count[c][3:0];
    end
    if (disp_head_valid &&
        ((disp_head_class == mosaic_uop_pkg::UOP_MULDIV) ||
         (disp_head_class == mosaic_uop_pkg::UOP_FP))) begin
      for (int unsigned c = (CORE_DUAL_FPMD ? 2 : 1); c < CORE_CLUSTERS; c++) begin
        uc_lt_cap_mask_c[c] = 1'b0;
      end
    end
    if (unconv_bctrl_en_i && (uc_bctrl_lt_bias_w == 2'd1) && (CORE_CLUSTERS > 1)) begin
      uc_lt_owner_mask_c[CORE_CLUSTERS-1] = 1'b0;
    end else if (unconv_bctrl_en_i && (uc_bctrl_lt_bias_w == 2'd2) && (CORE_CLUSTERS > 1)) begin
      uc_lt_owner_mask_c[0] = 1'b0;
    end
  end

  logic        uc_lt_mem_hint_valid_q;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [1:0]  uc_lt_mem_hint_tile_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [31:0] uc_lt_l_cnt_w, uc_lt_t_cnt_w;

  mosaic_lt_classifier #(
      .NUM_CLUSTERS     (CORE_CLUSTERS),
      .PRF_ENTRIES      (CORE_PRF_N),
      .PRF_GEN_W        (CORE_IGEN_W),
      .AGE_W            (16),
      .AGE_ESCAPE_MAX   (8),
      .T_MIN_RESERVE    (1),
      .CRIT_TBL_ENTRIES (64),
      .OCC_W            (4),
      .TTL_W            (4)
  ) u_uc_lt_classifier (
      .clk                  (clk),
      .rst_n                (~rst),
      .flush_i              (redirect_valid || !unconv_lt_en_i),
      .ctx_change_i         (tlb_satp_write || tlb_sfence_valid),
      .req_valid_i          (unconv_lt_en_i && disp_head_fire),
      .req_pc_i             (disp_head_pc),
      .req_is_vec_i         (vec_block),
      .req_is_long_lat_i    ((disp_head_class == mosaic_uop_pkg::UOP_MULDIV) ||
                             (disp_head_class == mosaic_uop_pkg::UOP_FP)),
      .req_is_mem_i         ((disp_head_class == mosaic_uop_pkg::UOP_LOAD) ||
                             (disp_head_class == mosaic_uop_pkg::UOP_STORE)),
      .req_rs1_valid_i      (disp_head_s1_v),
      .req_rs1_tag_i        (UC_PRF_TAG_W'(disp_head_s1_tag)),
      .req_rs1_gen_i        (disp_head_s1_gen),
      .req_rs2_valid_i      (disp_head_s2_v),
      .req_rs2_tag_i        (UC_PRF_TAG_W'(disp_head_s2_tag)),
      .req_rs2_gen_i        (disp_head_s2_gen),
      .uop_age_i            (disp_head_age),
      .capability_mask_i    (uc_lt_cap_mask_c),
      .owner_mask_i         (uc_lt_owner_mask_c),
      .credit_avail_mask_i  (uc_lt_credit_mask_c),
      .cluster_is_t_mask_i  (uc_lt_is_t_mask_c),
      .cluster_occ_i        (uc_lt_occ_c),
      .mem_hint_valid_i     (unconv_lt_en_i && uc_lt_mem_hint_valid_q),
      .mem_hint_cluster_i   (UC_CLUS_W'(uc_lt_mem_hint_tile_q)),
      .mem_hint_ttl_i       (4'd8),
      .wb_valid_i           (unconv_lt_en_i && (ren_wb_valid_to_ren || ren_wb1_valid_to_ren || ((CORE_EXTRA_WB > 0) && (|ren_wbx_valid_to_ren)))),
      .wb_tag_i             (UC_PRF_TAG_W'(ren_wb_valid_to_ren ? ren_wb_tag : (ren_wb1_valid_to_ren ? ren_wb1_tag : ren_wbx_tag[CORE_TAG_W-1:0]))),
      .wb_gen_i             (ren_wb_valid_to_ren ? ren_wb_gen : (ren_wb1_valid_to_ren ? ren_wb1_gen : ren_wbx_gen[CORE_IGEN_W-1:0])),
      .wb_cluster_i         (uc_wb_clus_c),
      .wb_durable_i         (1'b1),
      .reuse_i              (unconv_lt_en_i && ren_alloc_new_valid[0]),
      .reuse_tag_i          (UC_PRF_TAG_W'(ren_new_tag[0])),
      .train_valid_i        (unconv_lt_en_i && rob_head_valid[0] && (dc_miss_p || lq_blocked_ctr[0])),
      .train_pc_i           (rob_head_pc[0]),
      .train_stalled_i      (dc_miss_p || (lq_inflight_count != '0)),
      .legal_o              (uc_lt_legal_w),
      .elig_mask_o          (),
      .path_class_o         (),
      .dst_cluster_o        (uc_lt_dst_cluster_w),
      .criticality_o        (),
      .age_escape_o         (),
      .rs1_prov_hit_o       (),
      .rs2_prov_hit_o       (),
      .best_score_o         (),
      .o_l_grant_ctr_o      (uc_lt_l_cnt_w),
      .o_t_grant_ctr_o      (uc_lt_t_cnt_w),
      .o_illegal_ctr_o      (),
      .o_escape_ctr_o       (),
      .o_prov_stale_rej_ctr_o()
  );
  assign o_unconv_lt_l_cnt = unconv_lt_en_i ? uc_lt_l_cnt_w : 32'd0;
  assign o_unconv_lt_t_cnt = unconv_lt_en_i ? uc_lt_t_cnt_w : 32'd0;

  // --------------------------------------------------------------------------
  // B1.2: Per-Tile Local Register Cache (mosaic_tile_rc)
  // --------------------------------------------------------------------------
  logic                    uc_rc_ack_valid_q;
  logic [CORE_TAG_W-1:0]   uc_rc_ack_tag_q;
  logic [CORE_IGEN_W-1:0]  uc_rc_ack_gen_q;
  logic                    uc_rc_recycle_valid_q;
  logic [CORE_TAG_W-1:0]   uc_rc_recycle_tag_q;
  logic                    uc_rc_recycle_pend_q;
  logic [CORE_TAG_W-1:0]   uc_rc_recycle_pend_tag_q;
  logic [31:0]             uc_rc_hit_cnt_w, uc_rc_miss_cnt_w;

  logic                    uc_rc_fill_valid_c;
  logic [CORE_TAG_W-1:0]   uc_rc_fill_tag_c;
  logic [CORE_IGEN_W-1:0]  uc_rc_fill_gen_c;
  logic [CORE_XLEN-1:0]    uc_rc_fill_val_c;
  always_comb begin
    uc_rc_fill_valid_c = o_wb_pub_valid || o_wb_pub1_valid;
    uc_rc_fill_tag_c   = o_wb_pub_valid ? ren_wb_tag     : ren_wb1_tag;
    uc_rc_fill_gen_c   = o_wb_pub_valid ? ren_wb_gen     : ren_wb1_gen;
    uc_rc_fill_val_c   = o_wb_pub_valid ? o_wb_pub_value : o_wb_pub1_value;
    if (!uc_rc_fill_valid_c && (CORE_EXTRA_WB > 0)) begin
      for (int k = 0; k < int'(CORE_EXTRA_WB); k++) begin
        if (!uc_rc_fill_valid_c && o_wb_pubx_valid[k]) begin
          uc_rc_fill_valid_c = 1'b1;
          uc_rc_fill_tag_c   = ren_wbx_tag[k*CORE_TAG_W +: CORE_TAG_W];
          uc_rc_fill_gen_c   = ren_wbx_gen[k*CORE_IGEN_W +: CORE_IGEN_W];
          uc_rc_fill_val_c   = o_wb_pubx_value[k*CORE_XLEN +: CORE_XLEN];
        end
      end
    end
  end

  always_ff @(posedge clk) begin
    if (rst || !unconv_lt_en_i || redirect_valid) begin
      uc_rc_ack_valid_q        <= 1'b0;
      uc_rc_ack_tag_q          <= '0;
      uc_rc_ack_gen_q          <= '0;
      uc_rc_recycle_valid_q    <= 1'b0;
      uc_rc_recycle_tag_q      <= '0;
      uc_rc_recycle_pend_q     <= 1'b0;
      uc_rc_recycle_pend_tag_q <= '0;
    end else begin
      logic                  r_first_v, r_second_v;
      logic [CORE_TAG_W-1:0] r_first_t, r_second_t;
      r_first_v  = 1'b0;
      r_first_t  = '0;
      r_second_v = 1'b0;
      r_second_t = '0;
      for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
        if (ren_alloc_new_valid[a]) begin
          if (!r_first_v) begin
            r_first_v = 1'b1;
            r_first_t = ren_new_tag[a];
          end else if (!r_second_v) begin
            r_second_v = 1'b1;
            r_second_t = ren_new_tag[a];
          end
        end
      end

      uc_rc_ack_valid_q <= uc_rc_fill_valid_c;
      uc_rc_ack_tag_q   <= uc_rc_fill_tag_c;
      uc_rc_ack_gen_q   <= uc_rc_fill_gen_c;
      if (r_first_v) begin
        uc_rc_recycle_valid_q <= 1'b1;
        uc_rc_recycle_tag_q   <= r_first_t;
        if (r_second_v) begin
          uc_rc_recycle_pend_q     <= 1'b1;
          uc_rc_recycle_pend_tag_q <= r_second_t;
        end
      end else if (uc_rc_recycle_pend_q) begin
        uc_rc_recycle_valid_q <= 1'b1;
        uc_rc_recycle_tag_q   <= uc_rc_recycle_pend_tag_q;
        uc_rc_recycle_pend_q  <= 1'b0;
      end else begin
        uc_rc_recycle_valid_q <= 1'b0;
      end
    end
  end

  mosaic_tile_rc #(
      .ENTRIES     (16),
      .HART_W      (2),
      .PRF_TAG_W   (CORE_TAG_W),
      .PRF_GEN_W   (CORE_IGEN_W),
      .OWNER_GEN_W (8),
      .DATA_W      (64),
      .HOLD_W      (4)
  ) u_uc_tile_rc (
      .clk                 (clk),
      .rst_n               (~rst),
      .flush_i             (redirect_valid || br_rec_fire_c || !unconv_lt_en_i),
      .owner_change_i      (tlb_satp_write || tlb_sfence_valid),
      .kill_valid_i        (rob_flush_pulse),
      .kill_hart_i         (2'(HART_ID)),
      .kill_gen_i          (uc_rc_ack_gen_q),
      .recycle_valid_i     (unconv_lt_en_i && uc_rc_recycle_valid_q),
      .recycle_hart_i      (2'(HART_ID)),
      .recycle_tag_i       (uc_rc_recycle_tag_q),
      .fill_valid_i        (unconv_lt_en_i && uc_rc_fill_valid_c && !redirect_valid && !br_rec_fire_c),
      .fill_hart_i         (2'(HART_ID)),
      .fill_prf_tag_i      (uc_rc_fill_tag_c),
      .fill_prf_gen_i      (uc_rc_fill_gen_c),
      .fill_owner_gen_i    (uc_rc_owner_gen_q),
      .fill_data_i         (uc_rc_fill_val_c),
      .fill_ok_o           (),
      .fill_fallback_prf_o (),
      .prf_wb_ack_valid_i  (uc_rc_ack_valid_q),
      .prf_wb_ack_hart_i   (2'(HART_ID)),
      .prf_wb_ack_tag_i    (uc_rc_ack_tag_q),
      .prf_wb_ack_gen_i    (uc_rc_ack_gen_q),
      .rd_valid_i          (unconv_lt_en_i && disp_rc_q_valid),
      .rd_hart_i           (2'(HART_ID)),
      .rd_prf_tag_i        (disp_rc_q_tag),
      .rd_prf_gen_i        (disp_rc_q_gen),
      .rd_owner_gen_i      (uc_rc_owner_gen_q),
      .rd_hit_o            (uc_rc_rd_hit_w),
      .rd_miss_o           (),
      .rd_data_o           (uc_rc_rd_data_w),
      .rd_durable_o        (),
      .rd_holds_o          (),
      .rd_hit_idx_o        (),
      .hold_acq_i          (1'b0),
      .hold_acq_hart_i     (2'd0),
      .hold_acq_tag_i      ({CORE_TAG_W{1'b0}}),
      .hold_acq_gen_i      ({CORE_IGEN_W{1'b0}}),
      .hold_acq_owner_gen_i(8'd0),
      .hold_acq_ok_o       (),
      .hold_acq_full_o     (),
      .hold_rel_i          (1'b0),
      .hold_rel_hart_i     (2'd0),
      .hold_rel_tag_i      ({CORE_TAG_W{1'b0}}),
      .hold_rel_gen_i      ({CORE_IGEN_W{1'b0}}),
      .hold_rel_owner_gen_i(8'd0),
      .dbg_index_i         (4'd0),
      .dbg_valid_o         (),
      .dbg_hart_o          (),
      .dbg_prf_tag_o       (),
      .dbg_prf_gen_o       (),
      .dbg_owner_gen_o     (),
      .dbg_data_o          (),
      .dbg_durable_o       (),
      .dbg_holds_o         (),
      .o_evict_valid_o     (),
      .o_evict_refused_o   (),
      .o_drain_ready_o     (),
      .o_valid_count_o     (),
      .o_hit_ctr_o         (uc_rc_hit_cnt_w),
      .o_miss_ctr_o        (uc_rc_miss_cnt_w),
      .o_fill_ctr_o        (),
      .o_evict_ctr_o       (),
      .o_evict_refused_ctr_o(),
      .o_inv_ctr_o         ()
  );
  assign o_unconv_rc_hit_cnt  = unconv_lt_en_i ? uc_rc_hit_cnt_w  : 32'd0;
  assign o_unconv_rc_miss_cnt = unconv_lt_en_i ? uc_rc_miss_cnt_w : 32'd0;

  // --------------------------------------------------------------------------
  // B1.3: Two-Pass Dataflow Fusion Engine (mosaic_dataflow_fusion)
  // --------------------------------------------------------------------------
  localparam int unsigned UC_FUS_SLOTS = 8;
  logic [2:0]                     uc_fus_pa_valid_c;
  logic [3*3-1:0]                 uc_fus_pa_opkind_c;
  logic [3*5-1:0]                 uc_fus_pa_rs1_c, uc_fus_pa_rs2_c, uc_fus_pa_rd_c;
  logic [2:0]                     uc_fus_pa_uses_rs1_c, uc_fus_pa_uses_rs2_c, uc_fus_pa_wr_rd_c;
  logic [2:0]                     uc_fus_pa_mmio_c, uc_fus_pa_amo_c, uc_fus_pa_csr_c;
  logic [2:0]                     uc_fus_pa_fence_c, uc_fus_pa_br_c, uc_fus_pa_ill_c;
  logic [3*CORE_TAG_W-1:0]        uc_fus_pb_prd_tag_c, uc_fus_pb_prs1_tag_c, uc_fus_pb_prs2_tag_c;
  logic [3*CORE_IGEN_W-1:0]       uc_fus_pb_prd_gen_c, uc_fus_pb_prs1_gen_c, uc_fus_pb_prs2_gen_c;
  logic [3*CORE_IDX_W-1:0]        uc_fus_pb_rob_idx_c;
  logic [3*CORE_RGEN_W-1:0]       uc_fus_pb_rob_gen_c;
  logic [3*64-1:0]                uc_fus_pb_pc_c;
  logic [3*3-1:0]                 uc_fus_pb_lqid_c, uc_fus_pb_sqid_c;

  logic        uc_fus_pa_cand_valid_w;
  logic [1:0]  uc_fus_pa_cand_len_w;
  logic        uc_fus_pb_alloc_ok_w;
  logic [2:0]  uc_fus_pb_alloc_id_w;
  logic [4:0]  uc_fus_pb_alloc_gen_w;
  logic        uc_fus_alloc_req_c;
  logic [31:0] uc_fus_pkt_cnt_w;

  // Live slot tracking for member completions, traps, and retirement cleanup
  logic                       uc_fus_slot_live_q [0:UC_FUS_SLOTS-1];
  logic [4:0]                 uc_fus_slot_pgen_q [0:UC_FUS_SLOTS-1];
  logic [1:0]                 uc_fus_slot_len_q  [0:UC_FUS_SLOTS-1];
  logic [CORE_IDX_W-1:0]      uc_fus_m_ridx_q    [0:UC_FUS_SLOTS-1][0:2];
  logic [CORE_RGEN_W-1:0]     uc_fus_m_rgen_q    [0:UC_FUS_SLOTS-1][0:2];
  logic [CORE_IDX_W-1:0]      uc_fus_pb_alloc_ridx_c [0:2];
  logic [CORE_RGEN_W-1:0]     uc_fus_pb_alloc_rgen_c [0:2];

  always_comb begin
    uc_fus_any_live_c = 1'b0;
    for (int unsigned s = 0; s < UC_FUS_SLOTS; s++) begin
      if (uc_fus_slot_live_q[s]) uc_fus_any_live_c = 1'b1;
    end
  end

  logic [3:0] uc_fus_base_c;

  always_comb begin
    logic       found_base_v;
    logic       b_ok_v, n_ok_v, raw_v;
    logic [2:0] opk_v;
    uc_fus_base_c        = 4'd0;
    found_base_v         = 1'b0;
    b_ok_v               = 1'b0;
    n_ok_v               = 1'b0;
    raw_v                = 1'b0;
    opk_v                = 3'd0;
    uc_fus_pa_valid_c    = 3'b000;
    uc_fus_pa_opkind_c   = '0;
    uc_fus_pa_rs1_c      = '0;
    uc_fus_pa_rs2_c      = '0;
    uc_fus_pa_rd_c       = '0;
    uc_fus_pa_uses_rs1_c = 3'b000;
    uc_fus_pa_uses_rs2_c = 3'b000;
    uc_fus_pa_wr_rd_c    = 3'b000;
    uc_fus_pa_mmio_c     = 3'b000;
    uc_fus_pa_amo_c      = 3'b000;
    uc_fus_pa_csr_c      = 3'b000;
    uc_fus_pa_fence_c    = 3'b000;
    uc_fus_pa_br_c       = 3'b000;
    uc_fus_pa_ill_c      = 3'b000;
    uc_fus_pb_prd_tag_c  = '0;
    uc_fus_pb_prd_gen_c  = '0;
    uc_fus_pb_prs1_tag_c = '0;
    uc_fus_pb_prs1_gen_c = '0;
    uc_fus_pb_prs2_tag_c = '0;
    uc_fus_pb_prs2_gen_c = '0;
    uc_fus_pb_rob_idx_c  = '0;
    uc_fus_pb_rob_gen_c  = '0;
    uc_fus_pb_pc_c       = '0;
    uc_fus_pb_lqid_c     = '0;
    uc_fus_pb_sqid_c     = '0;
    for (int unsigned m = 0; m < 3; m++) begin
      uc_fus_pb_alloc_ridx_c[m] = '0;
      uc_fus_pb_alloc_rgen_c[m] = '0;
    end
    if (unconv_lt_en_i && (CORE_ALLOC_N > 2)) begin
      for (int unsigned b = 0; b + 1 < CORE_ALLOC_N; b++) begin
        b_ok_v = dbuf_valid[b] && dbuf_ctl[b].valid && !dbuf_ctl[b].illegal &&
                 !dbuf_ctl[b].is_branch && !dbuf_ctl[b].is_jal && !dbuf_ctl[b].is_jalr &&
                 !(dbuf_ctl[b].mem_kind == mosaic_pkg::MEM_AMO) &&
                 !dbuf_ctl[b].is_lr && !dbuf_ctl[b].is_sc &&
                 !dbuf_ctl[b].amo_aq && !dbuf_ctl[b].amo_rl &&
                 !dbuf_ctl[b].is_system && !dbuf_ctl[b].csr_reads &&
                 !dbuf_ctl[b].csr_writes && !dbuf_ctl[b].is_fp && !dbuf_ctl[b].is_vec &&
                 !dbuf_ctl[b].is_miscmem && !dbuf_ctl[b].is_fence_i && !dbuf_ctl[b].is_sfence_vma;
        n_ok_v = dbuf_valid[b+1] && dbuf_ctl[b+1].valid && !dbuf_ctl[b+1].illegal &&
                 !dbuf_ctl[b+1].is_branch && !dbuf_ctl[b+1].is_jal && !dbuf_ctl[b+1].is_jalr &&
                 !(dbuf_ctl[b+1].mem_kind == mosaic_pkg::MEM_AMO) &&
                 !dbuf_ctl[b+1].is_lr && !dbuf_ctl[b+1].is_sc &&
                 !dbuf_ctl[b+1].amo_aq && !dbuf_ctl[b+1].amo_rl &&
                 !dbuf_ctl[b+1].is_system && !dbuf_ctl[b+1].csr_reads &&
                 !dbuf_ctl[b+1].csr_writes && !dbuf_ctl[b+1].is_fp && !dbuf_ctl[b+1].is_vec &&
                 !dbuf_ctl[b+1].is_miscmem && !dbuf_ctl[b+1].is_fence_i && !dbuf_ctl[b+1].is_sfence_vma;
        raw_v = dbuf_ctl[b].reg_write && (dbuf_ctl[b].rd != 5'd0) &&
                ((dbuf_ctl[b+1].uses_rs1 && (dbuf_ctl[b+1].rs1 == dbuf_ctl[b].rd)) ||
                 (dbuf_ctl[b+1].uses_rs2 && (dbuf_ctl[b+1].rs2 == dbuf_ctl[b].rd)));
        if (!found_base_v && b_ok_v && n_ok_v && raw_v) begin
          found_base_v  = 1'b1;
          uc_fus_base_c = 4'(b);
        end
      end
    end
    for (int unsigned m = 0; m < 3; m++) begin
      for (int unsigned k = 0; k < CORE_ALLOC_N; k++) begin
        if (k == (32'(uc_fus_base_c) + m)) begin
          uc_fus_pa_valid_c[m]    = unconv_lt_en_i && dbuf_valid[k];
          uc_fus_pa_rs1_c[m*5 +: 5] = dbuf_ctl[k].rs1;
          uc_fus_pa_rs2_c[m*5 +: 5] = dbuf_ctl[k].rs2;
          uc_fus_pa_rd_c[m*5 +: 5]  = dbuf_ctl[k].rd;
          uc_fus_pa_uses_rs1_c[m]   = dbuf_ctl[k].uses_rs1;
          uc_fus_pa_uses_rs2_c[m]   = dbuf_ctl[k].uses_rs2;
          uc_fus_pa_wr_rd_c[m]      = dbuf_ctl[k].reg_write && (dbuf_ctl[k].rd != 5'd0);
          uc_fus_pa_amo_c[m]        = (dbuf_ctl[k].mem_kind == mosaic_pkg::MEM_AMO) ||
                                      dbuf_ctl[k].is_lr || dbuf_ctl[k].is_sc ||
                                      dbuf_ctl[k].amo_aq || dbuf_ctl[k].amo_rl;
          uc_fus_pa_csr_c[m]        = dbuf_ctl[k].is_system || dbuf_ctl[k].csr_reads ||
                                      dbuf_ctl[k].csr_writes || dbuf_ctl[k].is_fp ||
                                      dbuf_ctl[k].is_vec;
          uc_fus_pa_fence_c[m]      = dbuf_ctl[k].is_miscmem || dbuf_ctl[k].is_fence_i ||
                                      dbuf_ctl[k].is_sfence_vma;
          uc_fus_pa_br_c[m]         = dbuf_ctl[k].is_branch || dbuf_ctl[k].is_jal ||
                                      dbuf_ctl[k].is_jalr;
          uc_fus_pa_ill_c[m]        = dbuf_ctl[k].illegal || !dbuf_ctl[k].valid;
          opk_v = 3'd0; // OPK_OTHER
          if (dbuf_ctl[k].mem_kind == mosaic_pkg::MEM_LOAD) opk_v = 3'd4;
          else if (dbuf_ctl[k].mem_kind == mosaic_pkg::MEM_STORE) opk_v = 3'd5;
          else if (dbuf_ctl[k].uses_alu) begin
            if ((dbuf_ctl[k].alu_op == mosaic_pkg::ALU_SLL) ||
                (dbuf_ctl[k].alu_op == mosaic_pkg::ALU_SRL) ||
                (dbuf_ctl[k].alu_op == mosaic_pkg::ALU_SRA) ||
                (dbuf_ctl[k].alu_op == mosaic_pkg::ALU_SLLW) ||
                (dbuf_ctl[k].alu_op == mosaic_pkg::ALU_SRLW) ||
                (dbuf_ctl[k].alu_op == mosaic_pkg::ALU_SRAW)) opk_v = 3'd1;
            else if ((dbuf_ctl[k].alu_op == mosaic_pkg::ALU_ADD) ||
                     (dbuf_ctl[k].alu_op == mosaic_pkg::ALU_ADDW)) opk_v = 3'd2;
            else opk_v = 3'd3;
          end
          uc_fus_pa_opkind_c[m*3 +: 3]            = opk_v;
          uc_fus_pb_prd_tag_c[m*CORE_TAG_W +: CORE_TAG_W]    = ren_new_tag[k];
          uc_fus_pb_prd_gen_c[m*CORE_IGEN_W +: CORE_IGEN_W]  = ren_new_gen[k];
          uc_fus_pb_prs1_tag_c[m*CORE_TAG_W +: CORE_TAG_W]   = ren_rs_tag[3*k];
          uc_fus_pb_prs1_gen_c[m*CORE_IGEN_W +: CORE_IGEN_W] = ren_rs_gen[3*k];
          uc_fus_pb_prs2_tag_c[m*CORE_TAG_W +: CORE_TAG_W]   = ren_rs_tag[3*k + 1];
          uc_fus_pb_prs2_gen_c[m*CORE_IGEN_W +: CORE_IGEN_W] = ren_rs_gen[3*k + 1];
          uc_fus_pb_rob_idx_c[m*CORE_IDX_W +: CORE_IDX_W]    = rob_alloc_index[k];
          uc_fus_pb_rob_gen_c[m*CORE_RGEN_W +: CORE_RGEN_W]  = rob_alloc_gen[k];
          uc_fus_pb_alloc_ridx_c[m]               = rob_alloc_index[k];
          uc_fus_pb_alloc_rgen_c[m]               = rob_alloc_gen[k];
          uc_fus_pb_pc_c[m*64 +: 64]              = dbuf_pc[k];
          uc_fus_pb_lqid_c[m*3 +: 3]              = lq_count[2:0];
          uc_fus_pb_sqid_c[m*3 +: 3]              = sq_count[2:0];
        end
      end
    end
  end

  assign uc_fus_alloc_req_c = unconv_lt_en_i &&
                              uc_fus_pa_cand_valid_w &&
                              uc_rob_alloc_ok0_c && !uc_ren_exhaust_any_c &&
                              !redirect_valid && !br_rec_fire_c && !recovering && !vec_block &&
                              (32'(dbuf_pop_count) >= (32'(uc_fus_base_c) + {30'd0, uc_fus_pa_cand_len_w}));

  // Match WB completion, trap split-kill, and retire against live fusion slots
  logic        uc_fus_comp_valid_c, uc_fus_comp_fault_c;
  logic [2:0]  uc_fus_comp_pkt_c;
  logic [4:0]  uc_fus_comp_pgen_c;
  logic [1:0]  uc_fus_comp_midx_c;
  logic [5:0]  uc_fus_comp_cause_c;
  logic [63:0] uc_fus_comp_res_c;

  // Pending-completion buffer so simultaneous WB0 + WB1 + WB3 matches against
  // live fusion members drain sequentially without losing a member event.
  localparam int unsigned UC_FUS_PEND_N = 4;
  logic        uc_fus_pend_v_q     [0:UC_FUS_PEND_N-1];
  logic        uc_fus_pend_fault_q [0:UC_FUS_PEND_N-1];
  logic [2:0]  uc_fus_pend_pkt_q   [0:UC_FUS_PEND_N-1];
  logic [4:0]  uc_fus_pend_pgen_q  [0:UC_FUS_PEND_N-1];
  logic [1:0]  uc_fus_pend_midx_q  [0:UC_FUS_PEND_N-1];
  logic [5:0]  uc_fus_pend_cause_q [0:UC_FUS_PEND_N-1];
  logic [63:0] uc_fus_pend_res_q   [0:UC_FUS_PEND_N-1];

  logic        uc_fus_pend_v_d     [0:UC_FUS_PEND_N-1];
  logic        uc_fus_pend_fault_d [0:UC_FUS_PEND_N-1];
  logic [2:0]  uc_fus_pend_pkt_d   [0:UC_FUS_PEND_N-1];
  logic [4:0]  uc_fus_pend_pgen_d  [0:UC_FUS_PEND_N-1];
  logic [1:0]  uc_fus_pend_midx_d  [0:UC_FUS_PEND_N-1];
  logic [5:0]  uc_fus_pend_cause_d [0:UC_FUS_PEND_N-1];
  logic [63:0] uc_fus_pend_res_d   [0:UC_FUS_PEND_N-1];

  logic        uc_fus_split_kill_c;
  logic [2:0]  uc_fus_split_pkt_c;
  logic [4:0]  uc_fus_split_pgen_c;
  logic [1:0]  uc_fus_split_from_c;

  logic        uc_fus_ret_qvalid_c, uc_fus_ret_commit_c;
  logic [2:0]  uc_fus_ret_pkt_c;
  logic [2:0]  uc_fus_ret_head_mask_c;

  always_comb begin
    logic        m_v_v     [0:2];
    logic        m_fault_v [0:2];
    logic [2:0]  m_pkt_v   [0:2];
    logic [4:0]  m_pgen_v  [0:2];
    logic [1:0]  m_midx_v  [0:2];
    logic [5:0]  m_cause_v [0:2];
    logic [63:0] m_res_v   [0:2];
    logic        emit_pend_v;
    int unsigned wr_idx_v;
    logic [CORE_IDX_W-1:0]  px_idx_v;
    logic [CORE_RGEN_W-1:0] px_gen_v;
    logic [CORE_XLEN-1:0]   px_val_v;

    emit_pend_v = 1'b0;
    wr_idx_v    = 0;
    px_idx_v    = '0;
    px_gen_v    = '0;
    px_val_v    = '0;

    for (int i = 0; i < 3; i++) begin
      m_v_v[i]     = 1'b0;
      m_fault_v[i] = 1'b0;
      m_pkt_v[i]   = 3'd0;
      m_pgen_v[i]  = 5'd0;
      m_midx_v[i]  = 2'd0;
      m_cause_v[i] = 6'd0;
      m_res_v[i]   = 64'd0;
    end

    uc_fus_comp_valid_c = 1'b0;
    uc_fus_comp_fault_c = 1'b0;
    uc_fus_comp_pkt_c   = 3'd0;
    uc_fus_comp_pgen_c  = 5'd0;
    uc_fus_comp_midx_c  = 2'd0;
    uc_fus_comp_cause_c = 6'd0;
    uc_fus_comp_res_c   = 64'd0;

    uc_fus_split_kill_c = 1'b0;
    uc_fus_split_pkt_c  = 3'd0;
    uc_fus_split_pgen_c = 5'd0;
    uc_fus_split_from_c = 2'd0;

    uc_fus_ret_qvalid_c    = 1'b0;
    uc_fus_ret_pkt_c       = 3'd0;
    uc_fus_ret_head_mask_c = 3'b000;
    uc_fus_ret_commit_c    = uc_ret_any_c;

    for (int unsigned s = 0; s < UC_FUS_SLOTS; s++) begin
      if (uc_fus_slot_live_q[s]) begin
        for (int unsigned m = 0; m < 3; m++) begin
          if (2'(m) < uc_fus_slot_len_q[s]) begin
            if (!m_v_v[0] && wb3_valid &&
                (wb3_ev.id.rob_index == uc_fus_m_ridx_q[s][m]) &&
                (wb3_ev.id.rob_gen   == uc_fus_m_rgen_q[s][m])) begin
              m_v_v[0]     = 1'b1;
              m_pkt_v[0]   = 3'(s);
              m_pgen_v[0]  = uc_fus_slot_pgen_q[s];
              m_midx_v[0]  = 2'(m);
              m_fault_v[0] = wb3_ev.exc.valid;
              m_cause_v[0] = wb3_ev.exc.cause[5:0];
              m_res_v[0]   = wb3_ev.value;
            end
            if (!m_v_v[1] && o_wb_pub_valid &&
                !(wb3_valid &&
                  (o_wb_pub_index == wb3_ev.id.rob_index) &&
                  (o_wb_pub_gen   == wb3_ev.id.rob_gen)) &&
                (o_wb_pub_index == uc_fus_m_ridx_q[s][m]) &&
                (o_wb_pub_gen   == uc_fus_m_rgen_q[s][m])) begin
              m_v_v[1]     = 1'b1;
              m_pkt_v[1]   = 3'(s);
              m_pgen_v[1]  = uc_fus_slot_pgen_q[s];
              m_midx_v[1]  = 2'(m);
              m_fault_v[1] = 1'b0;
              m_cause_v[1] = 6'd0;
              m_res_v[1]   = o_wb_pub_value;
            end
            if (!m_v_v[2] && o_wb_pub1_valid &&
                !(wb3_valid &&
                  (o_wb_pub1_index == wb3_ev.id.rob_index) &&
                  (o_wb_pub1_gen   == wb3_ev.id.rob_gen)) &&
                (o_wb_pub1_index == uc_fus_m_ridx_q[s][m]) &&
                (o_wb_pub1_gen   == uc_fus_m_rgen_q[s][m])) begin
              m_v_v[2]     = 1'b1;
              m_pkt_v[2]   = 3'(s);
              m_pgen_v[2]  = uc_fus_slot_pgen_q[s];
              m_midx_v[2]  = 2'(m);
              m_fault_v[2] = 1'b0;
              m_cause_v[2] = 6'd0;
              m_res_v[2]   = o_wb_pub1_value;
            end
            if (CORE_EXTRA_WB > 0) begin
              for (int k = 0; k < int'(CORE_EXTRA_WB); k++) begin
                px_idx_v = o_wb_pubx_index[k*CORE_IDX_W +: CORE_IDX_W];
                px_gen_v = o_wb_pubx_gen[k*CORE_RGEN_W +: CORE_RGEN_W];
                px_val_v = o_wb_pubx_value[k*CORE_XLEN +: CORE_XLEN];
                if (o_wb_pubx_valid[k] &&
                    !(wb3_valid && (px_idx_v == wb3_ev.id.rob_index) && (px_gen_v == wb3_ev.id.rob_gen)) &&
                    (px_idx_v == uc_fus_m_ridx_q[s][m]) &&
                    (px_gen_v == uc_fus_m_rgen_q[s][m])) begin
                  if (!m_v_v[1]) begin
                    m_v_v[1]     = 1'b1; m_pkt_v[1] = 3'(s); m_pgen_v[1] = uc_fus_slot_pgen_q[s];
                    m_midx_v[1]  = 2'(m); m_fault_v[1] = 1'b0; m_cause_v[1] = 6'd0; m_res_v[1] = px_val_v;
                  end else if (!m_v_v[2]) begin
                    m_v_v[2]     = 1'b1; m_pkt_v[2] = 3'(s); m_pgen_v[2] = uc_fus_slot_pgen_q[s];
                    m_midx_v[2]  = 2'(m); m_fault_v[2] = 1'b0; m_cause_v[2] = 6'd0; m_res_v[2] = px_val_v;
                  end else if (!m_v_v[0]) begin
                    m_v_v[0]     = 1'b1; m_pkt_v[0] = 3'(s); m_pgen_v[0] = uc_fus_slot_pgen_q[s];
                    m_midx_v[0]  = 2'(m); m_fault_v[0] = 1'b0; m_cause_v[0] = 6'd0; m_res_v[0] = px_val_v;
                  end
                end
              end
            end

            if (!uc_fus_ret_qvalid_c && rob_head_valid[0] &&
                (rob_head_index[0] == uc_fus_m_ridx_q[s][m]) &&
                (rob_head_gen[0]   == uc_fus_m_rgen_q[s][m])) begin
              uc_fus_ret_qvalid_c       = 1'b1;
              uc_fus_ret_pkt_c          = 3'(s);
              uc_fus_ret_head_mask_c[m] = 1'b1;
              if (trap_decision || irq_valid) begin
                uc_fus_split_kill_c = 1'b1;
                uc_fus_split_pkt_c  = 3'(s);
                uc_fus_split_pgen_c = uc_fus_slot_pgen_q[s];
                uc_fus_split_from_c = 2'(m);
              end
            end
          end
        end
      end
    end

    for (int i = 0; i < UC_FUS_PEND_N; i++) begin
      uc_fus_pend_v_d[i]     = 1'b0;
      uc_fus_pend_fault_d[i] = 1'b0;
      uc_fus_pend_pkt_d[i]   = 3'd0;
      uc_fus_pend_pgen_d[i]  = 5'd0;
      uc_fus_pend_midx_d[i]  = 2'd0;
      uc_fus_pend_cause_d[i] = 6'd0;
      uc_fus_pend_res_d[i]   = 64'd0;
    end

    emit_pend_v = uc_fus_pend_v_q[0];
    if (emit_pend_v) begin
      uc_fus_comp_valid_c = 1'b1;
      uc_fus_comp_fault_c = uc_fus_pend_fault_q[0];
      uc_fus_comp_pkt_c   = uc_fus_pend_pkt_q[0];
      uc_fus_comp_pgen_c  = uc_fus_pend_pgen_q[0];
      uc_fus_comp_midx_c  = uc_fus_pend_midx_q[0];
      uc_fus_comp_cause_c = uc_fus_pend_cause_q[0];
      uc_fus_comp_res_c   = uc_fus_pend_res_q[0];
    end else begin
      for (int i = 0; i < 3; i++) begin
        if (!uc_fus_comp_valid_c && m_v_v[i]) begin
          uc_fus_comp_valid_c = 1'b1;
          uc_fus_comp_fault_c = m_fault_v[i];
          uc_fus_comp_pkt_c   = m_pkt_v[i];
          uc_fus_comp_pgen_c  = m_pgen_v[i];
          uc_fus_comp_midx_c  = m_midx_v[i];
          uc_fus_comp_cause_c = m_cause_v[i];
          uc_fus_comp_res_c   = m_res_v[i];
          m_v_v[i]            = 1'b0;
        end
      end
    end

    wr_idx_v = 0;
    for (int i = 1; i < UC_FUS_PEND_N; i++) begin
      if (uc_fus_pend_v_q[i] && (wr_idx_v < UC_FUS_PEND_N)) begin
        uc_fus_pend_v_d[wr_idx_v]     = 1'b1;
        uc_fus_pend_fault_d[wr_idx_v] = uc_fus_pend_fault_q[i];
        uc_fus_pend_pkt_d[wr_idx_v]   = uc_fus_pend_pkt_q[i];
        uc_fus_pend_pgen_d[wr_idx_v]  = uc_fus_pend_pgen_q[i];
        uc_fus_pend_midx_d[wr_idx_v]  = uc_fus_pend_midx_q[i];
        uc_fus_pend_cause_d[wr_idx_v] = uc_fus_pend_cause_q[i];
        uc_fus_pend_res_d[wr_idx_v]   = uc_fus_pend_res_q[i];
        wr_idx_v = wr_idx_v + 1;
      end
    end
    for (int i = 0; i < 3; i++) begin
      if (m_v_v[i] && (wr_idx_v < UC_FUS_PEND_N)) begin
        uc_fus_pend_v_d[wr_idx_v]     = 1'b1;
        uc_fus_pend_fault_d[wr_idx_v] = m_fault_v[i];
        uc_fus_pend_pkt_d[wr_idx_v]   = m_pkt_v[i];
        uc_fus_pend_pgen_d[wr_idx_v]  = m_pgen_v[i];
        uc_fus_pend_midx_d[wr_idx_v]  = m_midx_v[i];
        uc_fus_pend_cause_d[wr_idx_v] = m_cause_v[i];
        uc_fus_pend_res_d[wr_idx_v]   = m_res_v[i];
        wr_idx_v = wr_idx_v + 1;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (rst || rob_flush_pulse || !unconv_lt_en_i) begin
      for (int i = 0; i < UC_FUS_PEND_N; i++) begin
        uc_fus_pend_v_q[i]     <= 1'b0;
        uc_fus_pend_fault_q[i] <= 1'b0;
        uc_fus_pend_pkt_q[i]   <= 3'd0;
        uc_fus_pend_pgen_q[i]  <= 5'd0;
        uc_fus_pend_midx_q[i]  <= 2'd0;
        uc_fus_pend_cause_q[i] <= 6'd0;
        uc_fus_pend_res_q[i]   <= 64'd0;
      end
      for (int i = 0; i < UC_FUS_SLOTS; i++) begin
        uc_fus_slot_live_q[i] <= 1'b0;
        uc_fus_slot_pgen_q[i] <= 5'd0;
        uc_fus_slot_len_q[i]  <= 2'd0;
        for (int unsigned m = 0; m < 3; m++) begin
          uc_fus_m_ridx_q[i][m] <= '0;
          uc_fus_m_rgen_q[i][m] <= '0;
        end
      end
    end else begin
      for (int i = 0; i < UC_FUS_PEND_N; i++) begin
        uc_fus_pend_v_q[i]     <= uc_fus_pend_v_d[i];
        uc_fus_pend_fault_q[i] <= uc_fus_pend_fault_d[i];
        uc_fus_pend_pkt_q[i]   <= uc_fus_pend_pkt_d[i];
        uc_fus_pend_pgen_q[i]  <= uc_fus_pend_pgen_d[i];
        uc_fus_pend_midx_q[i]  <= uc_fus_pend_midx_d[i];
        uc_fus_pend_cause_q[i] <= uc_fus_pend_cause_d[i];
        uc_fus_pend_res_q[i]   <= uc_fus_pend_res_d[i];
      end
      if (uc_fus_alloc_req_c && uc_fus_pb_alloc_ok_w) begin
        uc_fus_slot_live_q[uc_fus_pb_alloc_id_w] <= 1'b1;
        uc_fus_slot_pgen_q[uc_fus_pb_alloc_id_w] <= uc_fus_pb_alloc_gen_w;
        uc_fus_slot_len_q[uc_fus_pb_alloc_id_w]  <= uc_fus_pa_cand_len_w;
        for (int unsigned m = 0; m < 3; m++) begin
          uc_fus_m_ridx_q[uc_fus_pb_alloc_id_w][m] <= uc_fus_pb_alloc_ridx_c[m];
          uc_fus_m_rgen_q[uc_fus_pb_alloc_id_w][m] <= uc_fus_pb_alloc_rgen_c[m];
        end
      end
      if (uc_fus_ret_qvalid_c && uc_fus_ret_commit_c &&
          (uc_fus_ret_head_mask_c[uc_fus_slot_len_q[uc_fus_ret_pkt_c] - 2'd1])) begin
        uc_fus_slot_live_q[uc_fus_ret_pkt_c] <= 1'b0;
      end else if (uc_fus_split_kill_c && (uc_fus_split_from_c == 2'd0)) begin
        uc_fus_slot_live_q[uc_fus_split_pkt_c] <= 1'b0;
      end
      if (CORE_FUSION_2TO1 && br_rec_fire_c) begin
        logic [UC_FUS_SLOTS-1:0] fus_kill_mask_v;
        fus_kill_mask_v = {UC_FUS_SLOTS{1'b0}};
        for (int unsigned s = 0; s < UC_FUS_SLOTS; s++) begin
          if (uc_fus_slot_live_q[s]) begin
            for (int unsigned m = 0; m < 3; m++) begin
              if ((2'(m) < uc_fus_slot_len_q[s]) &&
                  CoreRobIsYounger(uc_fus_m_ridx_q[s][m], rob_head_index[0], br_rec_keep_cnt_c)) begin
                fus_kill_mask_v[s] = 1'b1;
              end
            end
            if (fus_kill_mask_v[s]) uc_fus_slot_live_q[s] <= 1'b0;
          end
        end
        for (int i = 0; i < UC_FUS_PEND_N; i++) begin
          if (uc_fus_pend_v_d[i] && fus_kill_mask_v[uc_fus_pend_pkt_d[i]]) begin
            uc_fus_pend_v_q[i] <= 1'b0;
          end
        end
      end
    end
  end

  mosaic_dataflow_fusion #(
      .MAX_MEMBERS (3),
      .PKT_SLOTS   (UC_FUS_SLOTS),
      .PRF_TAG_W   (CORE_TAG_W),
      .PRF_GEN_W   (CORE_IGEN_W),
      .ROB_IDX_W   (CORE_IDX_W),
      .ROB_GEN_W   (CORE_RGEN_W),
      .LQ_ID_W     (3),
      .SQ_ID_W     (3)
  ) u_uc_fusion (
      .clk                      (clk),
      .rst_n                    (~rst),
      .flush_i                  (rob_flush_pulse || !unconv_lt_en_i),
      .pflush_valid_i           (CORE_FUSION_2TO1 && br_rec_fire_c),
      .pflush_head_i            (rob_head_index[0]),
      .pflush_keep_i            (br_rec_keep_cnt_c),
      .pa_valid_i               (uc_fus_pa_valid_c),
      .pa_op_kind_i             (uc_fus_pa_opkind_c),
      .pa_arch_rs1_i            (uc_fus_pa_rs1_c),
      .pa_arch_rs2_i            (uc_fus_pa_rs2_c),
      .pa_arch_rd_i             (uc_fus_pa_rd_c),
      .pa_uses_rs1_i            (uc_fus_pa_uses_rs1_c),
      .pa_uses_rs2_i            (uc_fus_pa_uses_rs2_c),
      .pa_writes_rd_i           (uc_fus_pa_wr_rd_c),
      .pa_is_mmio_i             (uc_fus_pa_mmio_c),
      .pa_is_amo_i              (uc_fus_pa_amo_c),
      .pa_is_csr_i              (uc_fus_pa_csr_c),
      .pa_is_fence_i            (uc_fus_pa_fence_c),
      .pa_is_branch_i           (uc_fus_pa_br_c),
      .pa_is_illegal_i          (uc_fus_pa_ill_c),
      .pa_cand_valid_o          (uc_fus_pa_cand_valid_w),
      .pa_cand_form_o           (),
      .pa_cand_len_o            (uc_fus_pa_cand_len_w),
      .pb_alloc_req_i           (uc_fus_alloc_req_c),
      .pb_prd_tag_i             (uc_fus_pb_prd_tag_c),
      .pb_prd_gen_i             (uc_fus_pb_prd_gen_c),
      .pb_prs1_tag_i            (uc_fus_pb_prs1_tag_c),
      .pb_prs1_gen_i            (uc_fus_pb_prs1_gen_c),
      .pb_prs2_tag_i            (uc_fus_pb_prs2_tag_c),
      .pb_prs2_gen_i            (uc_fus_pb_prs2_gen_c),
      .pb_intervening_waw_i     (1'b0),
      .pb_intervening_war_i     (1'b0),
      .pb_intervening_br_fence_i(1'b0),
      .pb_tile_cap_ok_i         (unconv_lt_en_i),
      .ext_consumer_i           (1'b0),
      .irq_boundary_i           (irq_valid || trap_decision),
      .debug_step_i             (1'b0),
      .pb_rob_idx_i             (uc_fus_pb_rob_idx_c),
      .pb_rob_gen_i             (uc_fus_pb_rob_gen_c),
      .pb_pc_i                  (uc_fus_pb_pc_c),
      .pb_lq_id_i               (uc_fus_pb_lqid_c),
      .pb_sq_id_i               (uc_fus_pb_sqid_c),
      .pb_verify_ok_o           (),
      .pb_alloc_ok_o            (uc_fus_pb_alloc_ok_w),
      .pb_alloc_pkt_id_o        (uc_fus_pb_alloc_id_w),
      .pb_alloc_pkt_gen_o       (uc_fus_pb_alloc_gen_w),
      .midval_preserved_o       (),
      .comp_valid_i             (uc_fus_comp_valid_c),
      .comp_pkt_id_i            (uc_fus_comp_pkt_c),
      .comp_pkt_gen_i           (uc_fus_comp_pgen_c),
      .comp_member_idx_i        (uc_fus_comp_midx_c),
      .comp_fault_i             (uc_fus_comp_fault_c),
      .comp_cause_i             (uc_fus_comp_cause_c),
      .comp_result_i            (uc_fus_comp_res_c),
      .split_kill_valid_i       (uc_fus_split_kill_c),
      .split_kill_pkt_id_i      (uc_fus_split_pkt_c),
      .split_kill_pkt_gen_i     (uc_fus_split_pgen_c),
      .split_kill_from_member_i (uc_fus_split_from_c),
      .ret_query_valid_i        (uc_fus_ret_qvalid_c),
      .ret_pkt_id_i             (uc_fus_ret_pkt_c),
      .ret_rob_is_head_i        (uc_fus_ret_head_mask_c),
      .ret_commit_en_i          (uc_fus_ret_commit_c),
      .ret_pkt_valid_o          (),
      .ret_oldest_member_o      (),
      .instret_inc_o            (),
      .ret_trap_valid_o         (),
      .ret_trap_member_o        (),
      .ret_trap_pc_o            (),
      .ret_trap_cause_o         (),
      .ret_trap_rob_idx_o       (),
      .ret_trap_rob_gen_o       (),
      .pkt_fault_any_o          (),
      .pkt_fault_oldest_member_o(),
      .pkt_fault_oldest_cause_o (),
      .sq_commit_auth_o         (),
      .sq_commit_id_o           (),
      .is_amo_o                 (),
      .ret_midval_valid_o       (),
      .ret_midval_data_o        (),
      .ret_store_found_o        (),
      .ret_store_is_rob_head_o  (),
      .ret_prior_faulted_o      (),
      .ret_prior_all_done_o     (),
      .dbg_slot_i               (3'd0),
      .dbg_pkt_valid_o          (),
      .dbg_pkt_form_o           (),
      .dbg_pkt_len_o            (),
      .dbg_midval_keep_o        (),
      .dbg_m_active_o           (),
      .dbg_m_done_o             (),
      .dbg_m_fault_o            (),
      .dbg_m_retired_o          (),
      .dbg_m0_rob_idx_o         (),
      .dbg_m1_rob_idx_o         (),
      .dbg_m2_rob_idx_o         (),
      .dbg_m0_lq_id_o           (),
      .dbg_m2_sq_id_o           (),
      .o_live_pkts_o            (),
      .o_pa_cand_ctr_o          (),
      .o_pb_alloc_ctr_o         (uc_fus_pkt_cnt_w),
      .o_pb_reject_ctr_o        (),
      .o_retire_member_ctr_o    (),
      .o_split_kill_ctr_o       (),
      .o_trap_ctr_o             ()
  );
  assign o_unconv_fusion_pkt_cnt = unconv_lt_en_i ? uc_fus_pkt_cnt_w : 32'd0;

  // --------------------------------------------------------------------------
  // B2/B3 Interconnect declarations & TLB/PMP probe sharing
  // --------------------------------------------------------------------------
  logic        uc_sh_probe_valid_w, uc_sh_preempt_c;
  logic [63:0] uc_sh_probe_va_w, uc_sh_probe_pa_c;
  logic        uc_sh_pf_req_valid_w, uc_sh_pf_req_ready_c;
  logic [63:0] uc_sh_pf_req_addr_w, uc_sh_pf_req_va_w;
  logic [3:0]  uc_sh_pf_req_sid_w;
  logic [7:0]  uc_sh_pf_req_sgen_w, uc_sh_pf_req_lgen_w, uc_sh_pf_req_cgen_w;
  logic [1:0]  uc_sh_pf_req_lane_w;
  logic [2:0]  uc_sh_pf_req_slot_w;
  logic        uc_sh_pf_rsp_valid_q;
  logic [2:0]  uc_sh_pf_rsp_slot_q;
  logic [3:0]  uc_sh_pf_rsp_sid_q;
  logic [7:0]  uc_sh_pf_rsp_sgen_q, uc_sh_pf_rsp_lgen_q, uc_sh_pf_rsp_cgen_q;
  logic [63:0] uc_sh_pf_rsp_data_q;
  logic        uc_sh_pf_rsp_fault_q;

  logic        uc_imc_pred_hit_w;
  logic [63:0] uc_imc_pred_va_w;
  logic [1:0]  uc_imc_pred_conf_w;
  logic [3:0]  uc_imc_free_mshrs_w;
  logic [31:0] uc_imc_inflight_cnt_w;

  logic        uc_mpp_prev_valid_w;
  logic [63:0] uc_mpp_prev_va_w, uc_mpp_prev_pa_w;
  logic [1:0]  uc_mpp_prev_size_w;
  logic        uc_mpp_prev_is_store_w;
  logic [15:0] uc_mpp_prev_occ_w;
  logic [1:0]  uc_mpp_prev_tile_w;
  logic [15:0] uc_mpp_asid_gen_w;
  logic [31:0] uc_mpp_issued_cnt_w, uc_mpp_drop_cnt_w;

  always_ff @(posedge clk) begin
    if (rst || redirect_valid || br_rec_fire_c || !unconv_lt_en_i || !unconv_mpp_en_i) begin
      uc_lt_mem_hint_valid_q <= 1'b0;
      uc_lt_mem_hint_tile_q  <= 2'd0;
    end else begin
      uc_lt_mem_hint_valid_q <= uc_mpp_prev_valid_w;
      uc_lt_mem_hint_tile_q  <= uc_mpp_prev_tile_w;
    end
  end

  // Candidate PA/fast-path wires (uc_l0_pa_c hoisted above u_pmp)
  logic        uc_l0_fast_cand_c;
  logic        uc_mpp_want_probe_c;
  logic [63:0] uc_mpp_pa_c;

  // Unified fetch-to-B2 load snooping (works identically for 1-wide legacy fetch and 2-wide fast fetch)
  logic        uc_fetch_l1_pend_q;
  logic [63:0] uc_fetch_l1_pc_q;
  logic [31:0] uc_fetch_l1_bits_q;
  logic        uc_fetch_l1_rvc_q;
  logic        uc_fetch_ld_v_c;
  logic [63:0] uc_fetch_ld_pc_c;
  logic [31:0] uc_fetch_ld_bits_c;
  logic        uc_fetch_ld_rvc_c;
  logic        uc_fetch_ld_bad_c;
  logic        uc_acc_throttle_q;
  logic [4:0]  uc_acc_ctr_q;
  logic [7:0]  uc_acc_cool_q;

  always_comb begin
    logic ld_found_v;
    ld_found_v         = 1'b0;
    uc_fetch_ld_v_c    = 1'b0;
    uc_fetch_ld_pc_c   = {CORE_XLEN{1'b0}};
    uc_fetch_ld_bits_c = 32'd0;
    uc_fetch_ld_rvc_c  = 1'b0;
    uc_fetch_ld_bad_c  = 1'b0;
    if (!fe_fast_fetch_en_i) begin
      uc_fetch_ld_v_c    = uc_b2_en_c && grp_take && !(uc_b3_en_c && uc_sh_probe_valid_w);
      uc_fetch_ld_pc_c   = grp_in_pc;
      uc_fetch_ld_bits_c = grp_in_bits;
      uc_fetch_ld_rvc_c  = (grp_in_len == 3'd2);
      uc_fetch_ld_bad_c  = grp_in_fault || grp_in_pmp || grp_in_illegal;
    end else if (uc_b2_en_c && !(uc_b3_en_c && uc_sh_probe_valid_w)) begin
      if (iq_push_valid) begin
        for (int unsigned l = 0; l < FE_PREFUS_W; l++) begin
          if (!ld_found_v && (l < int'(fe_consumed_raw_cnt_c)) &&
              !fe_pkt_fault_c[l] && !fe_pkt_pmp_c[l] &&
              grp_ctl[l].valid && (grp_ctl[l].mem_kind == mosaic_pkg::MEM_LOAD)) begin
            ld_found_v         = 1'b1;
            uc_fetch_ld_v_c    = 1'b1;
            uc_fetch_ld_pc_c   = grp_lane_pc[l];
            uc_fetch_ld_bits_c = grp_lane_bits[l];
            uc_fetch_ld_rvc_c  = (grp_lane_len[l] == 3'd2);
          end
        end
      end
      if (!ld_found_v && uc_fetch_l1_pend_q) begin
        uc_fetch_ld_v_c    = 1'b1;
        uc_fetch_ld_pc_c   = uc_fetch_l1_pc_q;
        uc_fetch_ld_bits_c = uc_fetch_l1_bits_q;
        uc_fetch_ld_rvc_c  = uc_fetch_l1_rvc_q;
      end
    end
  end

  // Wave 10D-4: Queue-Based Memory Access Prediction (QMAP) + Security Isolation
  logic         uc_imc_bus_squashed_q;
  logic         uc_imc_bus_done_q;
  logic         uc_imc_bus_done_fault_q;
  logic [57:0]  uc_imc_bus_done_paline_q;
  logic [31:0]  qmap_sec_dom_prev_q;
  logic         qmap_sec_ctx_flush_c;
  logic [3:0]   qmap_dedup_v_q;
  logic [1:0]   qmap_dedup_ptr_q;
  logic [57:0]  qmap_dedup_line_q [0:3]; // Unreset for Slang
  logic         qmap_iq_cand_v_c;
  logic [63:0]  qmap_iq_cand_pc_c, qmap_iq_cand_va_c;
  logic [31:0]  qmap_iq_cand_bits_c;
  logic         qmap_iq_cand_rvc_c;
  logic         qmap_rdy_dup_c, qmap_ptr_dup_c;
  logic         uc_mpp_fetch_v_c, uc_mpp_fetch_bad_c, uc_mpp_fetch_rvc_c;
  logic [63:0]  uc_mpp_fetch_pc_c;
  logic [31:0]  uc_mpp_fetch_bits_c;
  logic         uc_mpp_pred_v_c;
  logic [63:0]  uc_mpp_pred_va_c;

  assign qmap_sec_ctx_flush_c = CORE_QMAP_EN &&
                                (tlb_satp_write || tlb_sfence_valid || csr_we ||
                                 fe_pol_csr_we_c || !fe_policy_eff_c[12] ||
                                 trap_decision || csr_mret_valid || csr_sret_commit ||
                                 (fe_sec_dom_tag_c != qmap_sec_dom_prev_q));

  always_ff @(posedge clk) begin : qmap_state_ff
    if (rst || !CORE_QMAP_EN) begin
      qmap_sec_dom_prev_q <= 32'd0;
      qmap_ld_ret_v_q     <= 1'b0;
      qmap_ld_ret_tag_q   <= {CORE_TAG_W{1'b0}};
      qmap_ld_ret_gen_q   <= {CORE_IGEN_W{1'b0}};
      qmap_ld_ret_val_q   <= {CORE_XLEN{1'b0}};
      qmap_dedup_v_q      <= 4'd0;
      qmap_dedup_ptr_q    <= 2'd0;
    end else begin
      qmap_sec_dom_prev_q <= fe_sec_dom_tag_c;
      if (lq_result_valid && !lq_result_fault && !lq_result_dst_x0) begin
        qmap_ld_ret_v_q   <= 1'b1;
        qmap_ld_ret_tag_q <= lq_result_dst_tag;
        qmap_ld_ret_gen_q <= lq_result_dst_gen;
        qmap_ld_ret_val_q <= lq_result_data;
      end else if (CORE_DUAL_MEM && lq_result2_valid && !lq_result2_fault && !lq_result2_dst_x0) begin
        qmap_ld_ret_v_q   <= 1'b1;
        qmap_ld_ret_tag_q <= lq_result2_dst_tag;
        qmap_ld_ret_gen_q <= lq_result2_dst_gen;
        qmap_ld_ret_val_q <= lq_result2_data;
      end else begin
        qmap_ld_ret_v_q   <= 1'b0;
      end

      if (qmap_sec_ctx_flush_c || redirect_valid || br_rec_fire_c || loc_fence_valid_c ||
          loc_snoop_all_i || ext_write_valid) begin
        qmap_dedup_v_q   <= 4'd0;
        qmap_dedup_ptr_q <= 2'd0;
      end else begin
        logic [3:0] dv_v;
        dv_v = qmap_dedup_v_q;
        if (loc_inv_store_valid_c) begin
          for (int d = 0; d < 4; d++) begin
            if (dv_v[d] && (qmap_dedup_line_q[d] == loc_inv_store_pa_c[63:6])) dv_v[d] = 1'b0;
          end
        end
        if (uc_imc_bus_done_q && (uc_imc_bus_squashed_q || uc_imc_bus_done_fault_q)) begin
          for (int d = 0; d < 4; d++) begin
            if (dv_v[d] && (qmap_dedup_line_q[d] == uc_imc_bus_done_paline_q)) dv_v[d] = 1'b0;
          end
        end
        if (uc_mpp_prev_valid_w && !uc_mpp_prev_is_store_w) begin
          dv_v[qmap_dedup_ptr_q] = 1'b1;
          qmap_dedup_ptr_q <= qmap_dedup_ptr_q + 2'd1;
        end
        qmap_dedup_v_q <= dv_v;
      end
    end
  end

  always_ff @(posedge clk) begin : qmap_dedup_sram_ff
    if (CORE_QMAP_EN && uc_mpp_prev_valid_w && !uc_mpp_prev_is_store_w) begin
      qmap_dedup_line_q[qmap_dedup_ptr_q] <= uc_mpp_prev_va_w[63:6];
    end
  end

  always_comb begin : qmap_cand_arb_comb
    logic [31:0] dirty_rd_v;
    logic        iq_dup_v;
    logic [63:0] iq_va_v;
    dirty_rd_v          = 32'd0;
    iq_dup_v            = 1'b0;
    iq_va_v             = 64'd0;
    qmap_iq_cand_v_c    = 1'b0;
    qmap_iq_cand_pc_c   = 64'd0;
    qmap_iq_cand_va_c   = 64'd0;
    qmap_iq_cand_bits_c = 32'd0;
    qmap_iq_cand_rvc_c  = 1'b0;
    qmap_ptr_dup_c      = 1'b0;
    qmap_rdy_dup_c      = 1'b0;

    if (CORE_QMAP_EN && fe_policy_eff_c[12] && uc_b2_en_c && !(uc_b3_en_c && uc_sh_probe_valid_w)) begin
      for (int d = 0; d < 4; d++) begin
        if (qmap_dedup_v_q[d] && (qmap_dedup_line_q[d] == disp_qmap_ptr_va[63:6])) qmap_ptr_dup_c = 1'b1;
        if (qmap_dedup_v_q[d] && (qmap_dedup_line_q[d] == disp_qmap_rdy_va[63:6])) qmap_rdy_dup_c = 1'b1;
      end
      for (int unsigned k = 0; k < CORE_QMAP_OBS_N; k++) begin
        if (qmap_iq_obs_valid[k] && qmap_iq_obs_ctl[k].valid && !qmap_iq_obs_ctl[k].illegal) begin
          if (!qmap_iq_cand_v_c &&
              (qmap_iq_obs_ctl[k].mem_kind == mosaic_pkg::MEM_LOAD) &&
              !qmap_iq_obs_ctl[k].is_lr && !qmap_iq_obs_ctl[k].is_sc &&
              !qmap_iq_obs_ctl[k].mem_size[2] &&
              qmap_iq_obs_ctl[k].uses_rs1 && !qmap_iq_obs_ctl[k].is_auipc &&
              (qmap_iq_obs_ctl[k].fus_shamt == 2'd0) &&
              !dirty_rd_v[qmap_iq_obs_ctl[k].rs1]) begin
            iq_va_v  = ((qmap_iq_obs_ctl[k].rs1 == 5'd0)
                        ? 64'd0 : uc_arch_regs_q[qmap_iq_obs_ctl[k].rs1]) +
                       qmap_iq_obs_ctl[k].imm;
            iq_dup_v = 1'b0;
            for (int d = 0; d < 4; d++) begin
              if (qmap_dedup_v_q[d] && (qmap_dedup_line_q[d] == iq_va_v[63:6])) iq_dup_v = 1'b1;
            end
            if (!iq_dup_v) begin
              qmap_iq_cand_v_c    = 1'b1;
              qmap_iq_cand_pc_c   = qmap_iq_obs_pc[k];
              qmap_iq_cand_va_c   = iq_va_v;
              qmap_iq_cand_bits_c = qmap_iq_obs_bits[k];
              qmap_iq_cand_rvc_c  = (qmap_iq_obs_len[k] == 3'd2);
            end
          end
          if (qmap_iq_obs_ctl[k].reg_write && (qmap_iq_obs_ctl[k].rd != 5'd0)) begin
            dirty_rd_v[qmap_iq_obs_ctl[k].rd] = 1'b1;
          end
        end
      end
    end

    if (CORE_QMAP_EN && uc_b2_en_c && !(uc_b3_en_c && uc_sh_probe_valid_w) &&
        disp_qmap_ptr_valid && !qmap_ptr_dup_c) begin
      uc_mpp_fetch_v_c    = 1'b1;
      uc_mpp_fetch_bad_c  = 1'b0;
      uc_mpp_fetch_pc_c   = disp_qmap_ptr_pc;
      uc_mpp_fetch_bits_c = {12'd0, 5'd1, 1'b0, disp_qmap_ptr_size, 5'd1, 7'b0000011};
      uc_mpp_fetch_rvc_c  = 1'b0;
      uc_mpp_pred_v_c     = 1'b1;
      uc_mpp_pred_va_c    = disp_qmap_ptr_va;
    end else if (CORE_QMAP_EN && qmap_iq_cand_v_c) begin
      uc_mpp_fetch_v_c    = 1'b1;
      uc_mpp_fetch_bad_c  = 1'b0;
      uc_mpp_fetch_pc_c   = qmap_iq_cand_pc_c;
      uc_mpp_fetch_bits_c = qmap_iq_cand_bits_c;
      uc_mpp_fetch_rvc_c  = qmap_iq_cand_rvc_c;
      uc_mpp_pred_v_c     = 1'b1;
      uc_mpp_pred_va_c    = qmap_iq_cand_va_c;
    end else if (CORE_QMAP_EN && uc_b2_en_c && !(uc_b3_en_c && uc_sh_probe_valid_w) &&
                 disp_qmap_rdy_valid && !qmap_rdy_dup_c) begin
      uc_mpp_fetch_v_c    = 1'b1;
      uc_mpp_fetch_bad_c  = 1'b0;
      uc_mpp_fetch_pc_c   = disp_qmap_rdy_pc;
      uc_mpp_fetch_bits_c = {12'd0, 5'd1, 1'b0, disp_qmap_rdy_size, 5'd1, 7'b0000011};
      uc_mpp_fetch_rvc_c  = 1'b0;
      uc_mpp_pred_v_c     = 1'b1;
      uc_mpp_pred_va_c    = disp_qmap_rdy_va;
    end else begin
      uc_mpp_fetch_v_c    = uc_fetch_ld_v_c;
      uc_mpp_fetch_bad_c  = uc_fetch_ld_bad_c;
      uc_mpp_fetch_pc_c   = uc_fetch_ld_pc_c;
      uc_mpp_fetch_bits_c = uc_fetch_ld_bits_c;
      uc_mpp_fetch_rvc_c  = uc_fetch_ld_rvc_c;
      uc_mpp_pred_v_c     = uc_imc_pred_hit_w && (uc_imc_pred_conf_w >= 2'd1);
      uc_mpp_pred_va_c    = uc_imc_pred_va_w;
    end
  end

  assign uc_mpp_want_probe_c = uc_mpp_fetch_v_c && !uc_mpp_fetch_bad_c &&
                               (CORE_QMAP_EN ? uc_mpp_pred_v_c : uc_imc_pred_hit_w);

  assign uc_tlb_probe_valid = (uc_b3_en_c && uc_sh_probe_valid_w) ? 1'b1
                            : (uc_mpp_want_probe_c && xlate_active_c);
  assign uc_tlb_probe_va    = (uc_b3_en_c && uc_sh_probe_valid_w) ? uc_sh_probe_va_w
                            : (CORE_QMAP_EN ? uc_mpp_pred_va_c : uc_imc_pred_va_w);

  assign uc_mpp_pa_c = (!xlate_active_c && !csr_v && !csr_v_xl)
                     ? (CORE_QMAP_EN ? uc_mpp_pred_va_c : uc_imc_pred_va_w)
                     : uc_tlb_probe_pa;

  // (uc_l0_pa_c/pa2_c/size_bytes_c/nat_aligned_c are computed above g_unconv
  //  so g_nb_ld_trk and u_pmp remain active when GENERATE_UNCONV == 0.)

  // Exact PA overlap check against Store Queue (when untranslated so VA == PA)
  // and post-translate Drain FIFO (always PA-addressed)
  logic uc_l0_sq_overlap_c, uc_l0_sq_overlap2_c;
  always_comb begin
    logic sq_av_v;
    logic [CORE_XLEN-1:0] sq_a_v;
    logic [2:0] sq_sz_v;
    logic [CORE_IDX_W-1:0] sq_ridx_v;
    logic sq_older0_v, sq_older1_v, sq_x8_v;
    logic [ST_FIFO_PTR_W-1:0] sf_idx_v;
    uc_l0_sq_overlap_c  = 1'b0;
    uc_l0_sq_overlap2_c = 1'b0;
    sq_av_v  = 1'b0;
    sq_a_v   = {CORE_XLEN{1'b0}};
    sq_sz_v  = 3'd3;
    sq_ridx_v = {CORE_IDX_W{1'b0}};
    sq_older0_v = 1'b0;
    sq_older1_v = 1'b0;
    sq_x8_v  = 1'b0;
    sf_idx_v = {ST_FIFO_PTR_W{1'b0}};
    if (sq_count != '0) begin
      if (csr_v || csr_v_xl) begin
        uc_l0_sq_overlap_c  = 1'b1;
        uc_l0_sq_overlap2_c = 1'b1;
      end else begin
        for (int i = 0; i < CORE_SQ_N; i++) begin
          if (CORE_SQ_CNT_W'(i) < sq_count) begin
            sq_av_v     = sq_entry_pay[i*CORE_SQ_ENTRY_W + CORE_SQ_OFF_ADDR_VALID];
            sq_a_v      = sq_entry_pay[i*CORE_SQ_ENTRY_W + CORE_SQ_OFF_BASE +: CORE_XLEN] +
                          sq_entry_pay[i*CORE_SQ_ENTRY_W + CORE_SQ_OFF_IMM  +: CORE_XLEN];
            sq_sz_v     = sq_entry_pay[i*CORE_SQ_ENTRY_W + CORE_SQ_OFF_SIZE +: 3];
            sq_x8_v     = sq_sz_v[2] || (({1'b0, sq_a_v[2:0]} + (4'd1 << sq_sz_v[1:0])) > 4'd8);
            sq_ridx_v   = sq_entry_pay[i*CORE_SQ_ENTRY_W + CORE_SQ_OFF_ID + CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
            sq_older0_v = !CORE_BR_EXEC_RECOVER ||
                          (CoreRobDist(sq_ridx_v, rob_head_index[0]) <
                           CoreRobDist(lq_tx_req.id.rob_index, rob_head_index[0]));
            sq_older1_v = !CORE_BR_EXEC_RECOVER ||
                          (CoreRobDist(sq_ridx_v, rob_head_index[0]) <
                           CoreRobDist(lq_req2.id.rob_index, rob_head_index[0]));
            if (sq_older0_v && (!sq_av_v ||
                (xlate_active_c
                 ? (sq_x8_v || (sq_a_v[11:3] == uc_l0_pa_c[11:3]))
                 : (CORE_L0_EXACT_SQ
                    ? pa_byte_overlap(sq_a_v, sq_sz_v, uc_l0_pa_c, lq_tx_req.size)
                    : ((sq_a_v[63:6] == uc_l0_pa_c[63:6]) ||
                       ((sq_a_v + 64'd8) >> 6 == {6'd0, uc_l0_pa_c[63:6]})))))) begin
              uc_l0_sq_overlap_c = 1'b1;
            end
            if (sq_older1_v && (!sq_av_v ||
                (xlate_active_c
                 ? (sq_x8_v || (sq_a_v[11:3] == uc_l0_pa2_c[11:3]))
                 : (CORE_L0_EXACT_SQ
                    ? pa_byte_overlap(sq_a_v, sq_sz_v, uc_l0_pa2_c, lq_req2.size)
                    : ((sq_a_v[63:6] == uc_l0_pa2_c[63:6]) ||
                       ((sq_a_v + 64'd8) >> 6 == {6'd0, uc_l0_pa2_c[63:6]})))))) begin
              uc_l0_sq_overlap2_c = 1'b1;
            end
          end
        end
      end
    end
    for (int unsigned k = 0; k < CORE_SQ_N; k++) begin
      if (CORE_SQ_CNT_W'(k) < st_fifo_cnt_q) begin
        sf_idx_v = st_fifo_ptr_add(st_fifo_head_q, ST_FIFO_PTR_W'(k));
        if (st_fifo_pa_hi_v_q[sf_idx_v] ||
            (CORE_L0_EXACT_SQ
             ? pa_byte_overlap(st_fifo_pa[sf_idx_v], st_fifo_size[sf_idx_v],
                               uc_l0_pa_c, lq_tx_req.size)
             : ((st_fifo_pa[sf_idx_v][63:6] == uc_l0_pa_c[63:6]) ||
                ((st_fifo_pa[sf_idx_v] + 64'd8) >> 6 == {6'd0, uc_l0_pa_c[63:6]})))) begin
          uc_l0_sq_overlap_c = 1'b1;
        end
        if (st_fifo_pa_hi_v_q[sf_idx_v] ||
            (CORE_L0_EXACT_SQ
             ? pa_byte_overlap(st_fifo_pa[sf_idx_v], st_fifo_size[sf_idx_v],
                               uc_l0_pa2_c, lq_req2.size)
             : ((st_fifo_pa[sf_idx_v][63:6] == uc_l0_pa2_c[63:6]) ||
                ((st_fifo_pa[sf_idx_v] + 64'd8) >> 6 == {6'd0, uc_l0_pa2_c[63:6]})))) begin
          uc_l0_sq_overlap2_c = 1'b1;
        end
      end
    end
  end

  logic uc_l0_fast2_cand_c;
  assign uc_l0_fast2_cand_c = CORE_DUAL_MEM && uc_b2_en_c && (!lq_req2_ztso_w || CORE_ZTSO_SNOOP_EN) &&
                              !(lq_req2_ztso_w && ztso_track_almost_full_eff_c) && !ztso_mid_macro_ld1_c && !lq2_st_aq_block_c &&
                              (!uc_l0_rsp2_valid_q || uc_l0_rsp2_consumed_c) &&
                              lq_req2_valid &&
                              !wcb_ld1_block_c && !wcb_st_strict_wait_c &&
                              !csr_v && !csr_v_xl &&
                              ((!xlate_active_c && !fe_lbuf_pmp_any_en_c) || lq_udtlb_ld1_ok_c) &&
                              !h_guest_mem[lq_req2.id.rob_index] &&
                              !(uc_b3_en_c && uc_sh_probe_valid_w) &&
                              !(sq_inflight_eff_c &&
                                (sq_inflight_cmo_q || sq_inflight_cross_q ||
                                 (CORE_L0_EXACT_SQ
                                  ? pa_byte_overlap(sq_inflight_pa_q, sq_inflight_size_q, uc_l0_pa2_c, lq_req2.size)
                                  : (sq_inflight_pa_q[63:6] == uc_l0_pa2_c[63:6])))) &&
                              !uc_l0_sq_overlap2_c &&
                              !(sq_drain_valid &&
                                (CORE_L0_EXACT_SQ
                                 ? pa_byte_overlap(sq_drain_pa_c, sq_drain_req.size, uc_l0_pa2_c, lq_req2.size)
                                 : ((sq_drain_pa_c[63:6] == uc_l0_pa2_c[63:6]) ||
                                    (((sq_drain_pa_c + 64'd8) >> 6) == {6'd0, uc_l0_pa2_c[63:6]}) ||
                                    sq_drain_req.size[2]))) &&
                              !ser_hold_valid_q && !ser_dev_out_q &&
                              !lq_req2.we && !amo_active_c &&
                              !lq_req2.is_amo && !lq_req2.is_lr && !lq_req2.is_sc &&
                              !lq_req2.aq && !lq_req2.rl && !lq_req2.size[2] &&
                              !fp_state_dep_mem[lq_req2.id.rob_index] &&
                              uc_l0_nat_aligned2_c &&
                              mosaic_cfg_pkg::mosaic_pa_is_ram(uc_l0_pa2_c) &&
                              mosaic_cfg_pkg::mosaic_pa_is_ram(uc_l0_pa2_c + uc_l0_size2_bytes_c - 64'd1) &&
                              mosaic_cfg_pkg::mosaic_pa_normal(uc_l0_pa2_c) &&
                              !mosaic_uop_pkg::is_device_addr(uc_l0_pa2_c);

  assign uc_l0_fast_cand_c = uc_b2_en_c && (!lq_req_ztso_w || CORE_ZTSO_SNOOP_EN) &&
                             !(lq_req_ztso_w && ztso_track_full_eff_c) && !ztso_ep_ld0_blk_c && !ztso_mid_macro_ld0_c && !lq_st_aq_block_c &&
                             (!uc_l0_rsp_valid_q || uc_l0_rsp_consumed_c) &&
                             lq_tx_valid &&
                             !wcb_ld0_block_c && !wcb_st_strict_wait_c &&
                             !(uc_b3_en_c && uc_sh_probe_valid_w) &&
                             !(sq_inflight_eff_c &&
                               (sq_inflight_cmo_q || sq_inflight_cross_q ||
                                (CORE_L0_EXACT_SQ
                                 ? pa_byte_overlap(sq_inflight_pa_q, sq_inflight_size_q, uc_l0_pa_c, lq_tx_req.size)
                                 : (sq_inflight_pa_q[63:6] == uc_l0_pa_c[63:6])))) &&
                             !uc_l0_sq_overlap_c &&
                             !(sq_drain_valid &&
                               (CORE_L0_EXACT_SQ
                                ? pa_byte_overlap(sq_drain_pa_c, sq_drain_req.size, uc_l0_pa_c, lq_tx_req.size)
                                : ((sq_drain_pa_c[63:6] == uc_l0_pa_c[63:6]) ||
                                   (((sq_drain_pa_c + 64'd8) >> 6) == {6'd0, uc_l0_pa_c[63:6]}) ||
                                   sq_drain_req.size[2]))) &&
                             !ser_hold_valid_q && !ser_dev_out_q &&
                             !lq_tx_req.we && !amo_active_c &&
                             !lq_tx_req.is_amo && !lq_tx_req.is_lr && !lq_tx_req.is_sc &&
                             !lq_tx_req.aq && !lq_tx_req.rl && !lq_tx_req.size[2] &&
                             !(h_load_c || csr_v || csr_v_xl) && (lq_tx_pbmt_c == 2'd0) &&
                             !fp_state_dep_mem[lq_tx_req.id.rob_index] &&
                             uc_l0_nat_aligned_c &&
                             mosaic_cfg_pkg::mosaic_pa_is_ram(uc_l0_pa_c) &&
                             mosaic_cfg_pkg::mosaic_pa_is_ram(uc_l0_pa_c + uc_l0_size_bytes_c - 64'd1) &&
                             mosaic_cfg_pkg::mosaic_pa_normal(uc_l0_pa_c) &&
                             !mosaic_uop_pkg::is_device_addr(uc_l0_pa_c);

  assign uc_pmp_probe_pa_c = (uc_b3_en_c && uc_sh_probe_valid_w) ? uc_sh_probe_pa_c : uc_mpp_pa_c;

  // --------------------------------------------------------------------------
  // B2.1: Memory Preview Gate (mosaic_mpp_gate)
  // --------------------------------------------------------------------------
  logic uc_mpp_tlb_hit_c, uc_mpp_tlb_perm_c, uc_mpp_tlb_a_c;
  logic [43:0] uc_mpp_tlb_ppn_c;
  logic uc_mpp_pmp_ok_c, uc_mpp_pma_ok_c, uc_mpp_mmio_c, uc_mpp_cross_page_c;
  logic [7:0] uc_mpp_budget_c;

  assign uc_mpp_budget_c = unconv_bctrl_en_i ? {4'd0, uc_bctrl_mpp_budget_w} : 8'd4;
  assign uc_mpp_cross_page_c = (CORE_QMAP_EN ? uc_mpp_pred_v_c : uc_imc_pred_hit_w) &&
                               ((CORE_QMAP_EN ? uc_mpp_pred_va_c[11:0] : uc_imc_pred_va_w[11:0]) > 12'hFF8);

  always_comb begin
    if (uc_b3_en_c && uc_sh_probe_valid_w) begin
      uc_mpp_tlb_hit_c  = 1'b0;
      uc_mpp_tlb_perm_c = 1'b0;
      uc_mpp_tlb_a_c    = 1'b0;
      uc_mpp_tlb_ppn_c  = 44'd0;
    end else if (csr_v || csr_v_xl) begin
      uc_mpp_tlb_hit_c  = 1'b0;
      uc_mpp_tlb_perm_c = 1'b0;
      uc_mpp_tlb_a_c    = 1'b0;
      uc_mpp_tlb_ppn_c  = 44'd0;
    end else if (!xlate_active_c) begin
      uc_mpp_tlb_hit_c  = CORE_QMAP_EN ? uc_mpp_pred_v_c : uc_imc_pred_hit_w;
      uc_mpp_tlb_perm_c = CORE_QMAP_EN ? uc_mpp_pred_v_c : uc_imc_pred_hit_w;
      uc_mpp_tlb_a_c    = CORE_QMAP_EN ? uc_mpp_pred_v_c : uc_imc_pred_hit_w;
      uc_mpp_tlb_ppn_c  = CORE_QMAP_EN ? uc_mpp_pred_va_c[55:12] : uc_imc_pred_va_w[55:12];
    end else begin
      uc_mpp_tlb_hit_c  = uc_tlb_probe_hit;
      uc_mpp_tlb_perm_c = uc_tlb_probe_perm_ok;
      uc_mpp_tlb_a_c    = uc_tlb_probe_a_ok;
      uc_mpp_tlb_ppn_c  = uc_tlb_probe_pa[55:12];
    end
  end

  assign uc_mpp_pma_ok_c = mosaic_cfg_pkg::mosaic_pa_is_ram(uc_mpp_pa_c) &&
                           mosaic_cfg_pkg::mosaic_pa_normal(uc_mpp_pa_c) &&
                           (!xlate_active_c || (uc_tlb_probe_pbmt == 2'd0));
  assign uc_mpp_mmio_c   = mosaic_uop_pkg::is_device_addr(uc_mpp_pa_c);
  assign uc_mpp_pmp_ok_c = (CORE_QMAP_EN && !fe_lbuf_pmp_any_en_c &&
                            (eff_priv_c == mosaic_csr_pkg::MOSAIC_PRIV_M))
                         ? 1'b1
                         : (uc_l0_fast_cand_c ? 1'b0 : uc_pmp_allow_c);

  // Train MPP/IMC strictly from retired, non-faulting demand scalar loads
  logic [CORE_IDX_W-1:0] uc_dem_tr_idx_c;
  logic                  uc_dem_train_valid_c;
  logic [63:0]           uc_dem_train_pc_c, uc_dem_train_va_c;
  logic [31:0]           uc_dem_train_insn_c;
  logic                  uc_dem_train_rvc_c;

  always_comb begin
    uc_dem_train_valid_c = 1'b0;
    uc_dem_tr_idx_c      = rob_head_index[0];
    for (int unsigned l = 0; l < CORE_RET_N; l++) begin
      if (!uc_dem_train_valid_c && uc_b2_en_c && ret_req[l] && rob_retire_ack[l] &&
          !trap_decision && !ev_trap[l] && uc_rob_load_mem[rob_head_index[l]]) begin
        uc_dem_train_valid_c = 1'b1;
        uc_dem_tr_idx_c      = rob_head_index[l];
      end
    end
  end
  assign uc_dem_train_pc_c    = uc_rob_pc_mem[uc_dem_tr_idx_c];
  assign uc_dem_train_va_c    = uc_rob_va_mem[uc_dem_tr_idx_c];
  assign uc_dem_train_insn_c  = uc_rob_insn_mem[uc_dem_tr_idx_c];
  assign uc_dem_train_rvc_c   = uc_rob_rvc_mem[uc_dem_tr_idx_c];

  logic uc_tok_free_avail_c;

  mosaic_mpp_gate u_uc_mpp_gate (
      .clk_i                      (clk),
      .rst_i                      (rst),
      .spec_off_i                 (unconv_spec_off_i || !unconv_mpp_en_i),
      .hart_id_i                  (2'(HART_ID)),
      .sec_domain_i               ({1'b0, csr_v, csr_priv}),
      .min_conf_i                 (2'd1),
      .preview_queue_ready_i      ((uc_imc_free_mshrs_w > 4'd3) && uc_tok_free_avail_c &&
                                   !(unconv_bctrl_en_i && uc_bctrl_stop_admit) && !uc_acc_throttle_q),
      .preview_budget_i           (uc_mpp_budget_c),
      .fence_i_i                  (sys_wb_valid && !sys_exc && sys_fence_i_q),
      .sfence_vma_i               (tlb_sfence_valid || (sys_wb_valid && !sys_exc && sys_fence_q)),
      .sec_domain_chg_i           (tlb_satp_write || csr_we || trap_decision || csr_mret_valid || csr_sret_commit),
      .sec_ctx_flush_i            (qmap_sec_ctx_flush_c),
      .sec_dom_tag_i              (CORE_QMAP_EN ? fe_sec_dom_tag_c : 32'd0),
      .redirect_i                 (redirect_valid || br_rec_fire_c),
      .fetch_valid_i              (CORE_QMAP_EN ? uc_mpp_fetch_v_c    : uc_fetch_ld_v_c),
      .fetch_fault_i              (CORE_QMAP_EN ? uc_mpp_fetch_bad_c  : uc_fetch_ld_bad_c),
      .fetch_partial_i            (1'b0),
      .fetch_illegal_i            (1'b0),
      .fetch_pc_i                 (CORE_QMAP_EN ? uc_mpp_fetch_pc_c   : uc_fetch_ld_pc_c),
      .fetch_insn_i               (CORE_QMAP_EN ? uc_mpp_fetch_bits_c : uc_fetch_ld_bits_c),
      .fetch_is_rvc_i             (CORE_QMAP_EN ? uc_mpp_fetch_rvc_c  : uc_fetch_ld_rvc_c),
      .fetch_pred_va_valid_i      (CORE_QMAP_EN ? uc_mpp_pred_v_c     : (uc_imc_pred_hit_w && (uc_imc_pred_conf_w >= 2'd1))),
      .fetch_pred_va_i            (CORE_QMAP_EN ? uc_mpp_pred_va_c    : uc_imc_pred_va_w),
      .fetch_fusion_sig_i         (3'd0),
      .fetch_target_tile_i        (2'd0),
      .cross_page_i               (uc_mpp_cross_page_c),
      .tlb_probe_hit_i            (uc_mpp_tlb_hit_c),
      .tlb_probe_perm_ok_i        (uc_mpp_tlb_perm_c),
      .tlb_probe_a_ok_i           (uc_mpp_tlb_a_c),
      .tlb_probe_ppn_i            (uc_mpp_tlb_ppn_c),
      .pma_cacheable_idempotent_i (uc_mpp_pma_ok_c),
      .pmp_read_ok_i              (uc_mpp_pmp_ok_c),
      .is_mmio_i                  (uc_mpp_mmio_c),
      .is_amo_i                   (1'b0),
      .train_valid_i              (uc_dem_train_valid_c),
      .train_hart_id_i            (2'(HART_ID)),
      .train_sec_domain_i         ({1'b0, csr_v, csr_priv}),
      .train_pc_i                 (uc_dem_train_pc_c),
      .train_insn_i               (uc_dem_train_insn_c),
      .train_is_rvc_i             (uc_dem_train_rvc_c),
      .train_va_i                 (uc_dem_train_va_c),
      .train_target_tile_i        (2'd0),
      .train_fusion_sig_i         (3'd0),
      .preview_req_valid_o        (uc_mpp_prev_valid_w),
      .preview_req_va_o           (uc_mpp_prev_va_w),
      .preview_req_pa_o           (uc_mpp_prev_pa_w),
      .preview_req_size_o         (uc_mpp_prev_size_w),
      .preview_req_is_store_o     (uc_mpp_prev_is_store_w),
      .preview_req_occ_id_o       (uc_mpp_prev_occ_w),
      .preview_req_target_tile_o  (uc_mpp_prev_tile_w),
      .ptw_trigger_o              (),
      .ad_update_o                (),
      .fusion_hint_valid_o        (),
      .fusion_sig_o               (),
      .occ_id_o                   (),
      .drop_valid_o               (),
      .drop_reason_o              (),
      .mic_hit_o                  (),
      .mic_conf_o                 (),
      .asid_gen_o                 (uc_mpp_asid_gen_w),
      .code_gen_o                 (),
      .sec_gen_o                  (),
      .drop_ctr_o                 (uc_mpp_drop_cnt_w),
      .accept_ctr_o               (uc_mpp_issued_cnt_w),
      .mic_hit_ctr_o              (),
      .mic_miss_ctr_o             ()
  );
  assign o_unconv_mpp_issued_cnt = unconv_mpp_en_i ? uc_mpp_issued_cnt_w : 32'd0;
  assign o_unconv_mpp_drop_cnt   = unconv_mpp_en_i ? uc_mpp_drop_cnt_w   : 32'd0;

  // --------------------------------------------------------------------------
  // B2.2: Preview Token Lifecycle + Validation (mosaic_preview_token)
  // --------------------------------------------------------------------------
  localparam int unsigned UC_TOK_SLOTS = 16;
  logic        uc_tok_create_valid_c, uc_tok_create_ack_w;
  logic [3:0]  uc_tok_create_slot_w;
  logic [7:0]  uc_tok_create_gen_w;

  // Track live slot metadata locally to free, attach at dispatch, and drain cleanly
  logic                    uc_tok_meta_live_q     [0:UC_TOK_SLOTS-1];
  logic                    uc_tok_meta_ready_q    [0:UC_TOK_SLOTS-1];
  logic                    uc_tok_meta_attached_q [0:UC_TOK_SLOTS-1];
  logic                    uc_tok_meta_issued_q   [0:UC_TOK_SLOTS-1];
  logic                    uc_tok_meta_draining_q [0:UC_TOK_SLOTS-1];
  logic [CORE_IDX_W-1:0]   uc_tok_meta_rob_q      [0:UC_TOK_SLOTS-1];
  logic [CORE_RGEN_W-1:0]  uc_tok_meta_gen_q      [0:UC_TOK_SLOTS-1];
  logic [7:0]              uc_tok_meta_tgen_q     [0:UC_TOK_SLOTS-1];
  logic [15:0]             uc_tok_meta_occid_q    [0:UC_TOK_SLOTS-1];
  logic [63:0]             uc_tok_meta_va_q       [0:UC_TOK_SLOTS-1];

  localparam int unsigned UC_SH_SLOTS = 8;
  logic        uc_sh_slot_live_q     [0:UC_SH_SLOTS-1];
  logic        uc_sh_slot_draining_q [0:UC_SH_SLOTS-1];
  logic [7:0]  uc_sh_slot_wid_q      [0:UC_SH_SLOTS-1];
  logic [3:0]  uc_sh_slot_wgen_q     [0:UC_SH_SLOTS-1];
  logic [7:0]  uc_sh_slot_sgen_q     [0:UC_SH_SLOTS-1];
  logic [7:0]  uc_sh_slot_lgen_q     [0:UC_SH_SLOTS-1];
  logic [7:0]  uc_sh_slot_cgen_q     [0:UC_SH_SLOTS-1];

  logic [31:0] uc_tok_live_cnt_w, uc_tok_consumed_cnt_w, uc_tok_dropped_cnt_w;
  logic        uc_tok_cancel_all_c, uc_spec_wrong_path_c;
  assign uc_spec_wrong_path_c = trap_decision || br_rec_fire_c || (redirect_valid && (fe_bpu_en_i || arb_sys_redirect));
  assign uc_tok_cancel_all_c  = redirect_valid || br_rec_fire_c || trap_decision || loc_fence_valid_c ||
                                tlb_satp_write || tlb_sfence_valid || uc_b2_en_fall_c ||
                                uc_l0_wrap_flush_c ||
                                (unconv_bctrl_en_i && uc_bctrl_stop_admit);

  assign uc_tok_free_avail_c   = (uc_tok_live_cnt_w < 32'd14);
  assign uc_tok_create_valid_c = uc_b2_en_c && !uc_tok_cancel_all_c &&
                                 uc_mpp_prev_valid_w && !uc_mpp_prev_is_store_w;

  // 1-cycle pipeline from MPP+Token create -> IMC preview request + Token issue
  logic        uc_prev_pipe_valid_q;
  logic [63:0] uc_prev_pipe_pa_q, uc_prev_pipe_va_q;
  logic [1:0]  uc_prev_pipe_size_q;
  logic [3:0]  uc_prev_pipe_slot_q;
  logic [7:0]  uc_prev_pipe_tgen_q;

  // Registered completion queue for up to 4 simultaneous IMC waiter completions
  localparam int unsigned UC_RSP_Q_N = 8;
  logic        uc_rsp_q_valid [0:UC_RSP_Q_N-1];
  logic [7:0]  uc_rsp_q_wid   [0:UC_RSP_Q_N-1];
  logic [3:0]  uc_rsp_q_wgen  [0:UC_RSP_Q_N-1];
  logic [63:0] uc_rsp_q_data  [0:UC_RSP_Q_N-1];
  logic [15:0] uc_rsp_q_lver  [0:UC_RSP_Q_N-1];
  logic        uc_rsp_q_fault [0:UC_RSP_Q_N-1];
  logic [2:0]  uc_rsp_q_head_q, uc_rsp_q_tail_q;
  logic [3:0]  uc_rsp_q_cnt_q;

  logic        uc_tok_resp_pop_c;
  logic        uc_sh_resp_pop_c;
  logic [3:0]  uc_rsp_head_slot_c;
  logic        uc_rsp_tok_match_c;
  assign uc_rsp_head_slot_c = uc_rsp_q_wid[uc_rsp_q_head_q][3:0];
  assign uc_rsp_tok_match_c = uc_tok_meta_live_q[uc_rsp_head_slot_c] &&
                              !uc_tok_meta_ready_q[uc_rsp_head_slot_c] &&
                              (uc_tok_meta_tgen_q[uc_rsp_head_slot_c][3:0] == uc_rsp_q_wgen[uc_rsp_q_head_q]);
  assign uc_tok_resp_pop_c = uc_rsp_q_valid[uc_rsp_q_head_q] && !uc_rsp_q_wid[uc_rsp_q_head_q][7] &&
                             uc_rsp_tok_match_c;
  assign uc_sh_resp_pop_c  = uc_rsp_q_valid[uc_rsp_q_head_q] &&  uc_rsp_q_wid[uc_rsp_q_head_q][7];

  // Atomic drain pump (checks only registered state to avoid IMC cancel<->resp loops)
  logic        uc_drain_tok_v_c;
  logic [3:0]  uc_drain_tok_slot_c;
  logic        uc_drain_sh_v_c;
  logic [2:0]  uc_drain_sh_slot_c;
  logic        uc_tok_resp_to_tok_v_c;
  logic [3:0]  uc_tok_resp_to_tok_slot_c;
  logic [7:0]  uc_tok_resp_to_tok_gen_c;
  logic        uc_tok_resp_to_tok_fault_c;
  logic        uc_imc_cancel_v_c;
  logic [7:0]  uc_imc_cancel_id_c;
  logic [3:0]  uc_imc_cancel_gen_c;

  always_comb begin : uc_drain_pump_comb
    logic in_rsp_q_v;
    logic in_rsp_q_sh_v;
    uc_drain_tok_v_c    = 1'b0;
    uc_drain_tok_slot_c = 4'd0;
    uc_drain_sh_v_c     = 1'b0;
    uc_drain_sh_slot_c  = 3'd0;
    in_rsp_q_v          = 1'b0;
    in_rsp_q_sh_v       = 1'b0;

    if (!uc_tok_resp_pop_c) begin
      for (int unsigned ts = 0; ts < UC_TOK_SLOTS; ts++) begin
        if (!uc_drain_tok_v_c && uc_tok_meta_live_q[ts] && uc_tok_meta_draining_q[ts]) begin
          in_rsp_q_v = 1'b0;
          for (int unsigned q = 0; q < UC_RSP_Q_N; q++) begin
            if (uc_rsp_q_valid[q] && !uc_rsp_q_wid[q][7] &&
                (uc_rsp_q_wid[q][3:0] == 4'(ts)) &&
                (uc_rsp_q_wgen[q] == uc_tok_meta_tgen_q[ts][3:0])) begin
              in_rsp_q_v = 1'b1;
            end
          end
          if (!in_rsp_q_v) begin
            uc_drain_tok_v_c    = 1'b1;
            uc_drain_tok_slot_c = 4'(ts);
          end
        end
      end
    end

    if (!uc_drain_tok_v_c && !uc_sh_resp_pop_c) begin
      for (int unsigned ks = 0; ks < UC_SH_SLOTS; ks++) begin
        if (!uc_drain_sh_v_c && uc_sh_slot_live_q[ks] && uc_sh_slot_draining_q[ks]) begin
          in_rsp_q_sh_v = 1'b0;
          for (int unsigned q = 0; q < UC_RSP_Q_N; q++) begin
            if (uc_rsp_q_valid[q] && uc_rsp_q_wid[q][7] &&
                (uc_rsp_q_wid[q][2:0] == 3'(ks)) &&
                (uc_rsp_q_wgen[q] == uc_sh_slot_wgen_q[ks])) begin
              in_rsp_q_sh_v = 1'b1;
            end
          end
          if (!in_rsp_q_sh_v) begin
            uc_drain_sh_v_c    = 1'b1;
            uc_drain_sh_slot_c = 3'(ks);
          end
        end
      end
    end
  end

  assign uc_tok_resp_to_tok_v_c     = uc_tok_resp_pop_c || uc_drain_tok_v_c;
  assign uc_tok_resp_to_tok_slot_c  = uc_tok_resp_pop_c ? uc_rsp_head_slot_c : uc_drain_tok_slot_c;
  assign uc_tok_resp_to_tok_gen_c   = uc_tok_meta_tgen_q[uc_tok_resp_to_tok_slot_c];
  assign uc_tok_resp_to_tok_fault_c = uc_tok_resp_pop_c
                                    ? (uc_rsp_q_fault[uc_rsp_q_head_q] || uc_tok_meta_draining_q[uc_rsp_head_slot_c] || uc_tok_cancel_all_c)
                                    : 1'b1;
  assign uc_imc_cancel_v_c          = uc_drain_tok_v_c || uc_drain_sh_v_c;
  assign uc_imc_cancel_id_c         = uc_drain_tok_v_c ? {4'd0, uc_drain_tok_slot_c} : uc_sh_slot_wid_q[uc_drain_sh_slot_c];
  assign uc_imc_cancel_gen_c        = uc_drain_tok_v_c ? uc_tok_meta_tgen_q[uc_drain_tok_slot_c][3:0] : uc_sh_slot_wgen_q[uc_drain_sh_slot_c];

  // Attach token to load at dispatch (1+ cycles before lq_tx_valid executes)
  logic                     uc_tok_attach_hit_c;
  logic [1:0]               uc_tok_attach_sel_c;
  logic [3:0]               uc_tok_attach_slot_c;
  logic [63:0]              uc_disp_mem_va_c, uc_disp_mem2_va_c, uc_disp_mem3_va_c;
  logic [CORE_IDX_W-1:0]    uc_disp_mem_ridx_c, uc_disp_mem2_ridx_c, uc_disp_mem3_ridx_c, uc_tok_attach_ridx_c;
  logic [CORE_RGEN_W-1:0]   uc_disp_mem_rgen_c, uc_disp_mem2_rgen_c, uc_disp_mem3_rgen_c, uc_tok_attach_rgen_c;
  assign uc_disp_mem_va_c    = disp_mem_base_pm + disp_mem_imm_pm;
  assign uc_disp_mem_ridx_c  = disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
  assign uc_disp_mem_rgen_c  = disp_mem_id[CORE_UOP_W +: CORE_RGEN_W];
  assign uc_disp_mem2_va_c   = disp_mem2_base_pm + disp_mem2_imm_pm;
  assign uc_disp_mem2_ridx_c = disp_mem2_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
  assign uc_disp_mem2_rgen_c = disp_mem2_id[CORE_UOP_W +: CORE_RGEN_W];
  assign uc_disp_mem3_va_c   = disp_mem3_base_pm + disp_mem3_imm_pm;
  assign uc_disp_mem3_ridx_c = disp_mem3_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
  assign uc_disp_mem3_rgen_c = disp_mem3_id[CORE_UOP_W +: CORE_RGEN_W];
  assign uc_tok_attach_ridx_c = (uc_tok_attach_sel_c == 2'd2) ? uc_disp_mem3_ridx_c
                              : ((uc_tok_attach_sel_c == 2'd1) ? uc_disp_mem2_ridx_c : uc_disp_mem_ridx_c);
  assign uc_tok_attach_rgen_c = (uc_tok_attach_sel_c == 2'd2) ? uc_disp_mem3_rgen_c
                              : ((uc_tok_attach_sel_c == 2'd1) ? uc_disp_mem2_rgen_c : uc_disp_mem_rgen_c);

  always_comb begin
    uc_tok_attach_hit_c  = 1'b0;
    uc_tok_attach_sel_c  = 2'd0;
    uc_tok_attach_slot_c = 4'd0;
    if (uc_b2_en_c && !uc_tok_cancel_all_c && disp_mem_valid && disp_mem_ready && !disp_mem_is_store &&
        !disp_mem_is_amo && !disp_mem_is_lr && !disp_mem_is_sc) begin
      for (int unsigned ts = 0; ts < UC_TOK_SLOTS; ts++) begin
        if (!uc_tok_attach_hit_c && uc_tok_meta_live_q[ts] && !uc_tok_meta_draining_q[ts] &&
            !uc_tok_meta_attached_q[ts] &&
            !(uc_prev_pipe_valid_q && (uc_prev_pipe_slot_q == 4'(ts))) &&
            (uc_tok_meta_va_q[ts] == uc_disp_mem_va_c)) begin
          uc_tok_attach_hit_c  = 1'b1;
          uc_tok_attach_sel_c  = 2'd0;
          uc_tok_attach_slot_c = 4'(ts);
        end
      end
    end
    if (!uc_tok_attach_hit_c && CORE_QMAP_EN && CORE_DUAL_MEM &&
        uc_b2_en_c && !uc_tok_cancel_all_c &&
        disp_mem2_valid && disp_mem2_ready && !disp_mem2_is_store) begin
      for (int unsigned ts = 0; ts < UC_TOK_SLOTS; ts++) begin
        if (!uc_tok_attach_hit_c && uc_tok_meta_live_q[ts] && !uc_tok_meta_draining_q[ts] &&
            !uc_tok_meta_attached_q[ts] &&
            !(uc_prev_pipe_valid_q && (uc_prev_pipe_slot_q == 4'(ts))) &&
            (uc_tok_meta_va_q[ts] == uc_disp_mem2_va_c)) begin
          uc_tok_attach_hit_c  = 1'b1;
          uc_tok_attach_sel_c  = 2'd1;
          uc_tok_attach_slot_c = 4'(ts);
        end
      end
    end
    if (!uc_tok_attach_hit_c && CORE_QMAP_EN && CORE_LSU_2L1S &&
        uc_b2_en_c && !uc_tok_cancel_all_c &&
        disp_mem3_valid && disp_mem3_ready && !disp_mem3_is_store) begin
      for (int unsigned ts = 0; ts < UC_TOK_SLOTS; ts++) begin
        if (!uc_tok_attach_hit_c && uc_tok_meta_live_q[ts] && !uc_tok_meta_draining_q[ts] &&
            !uc_tok_meta_attached_q[ts] &&
            !(uc_prev_pipe_valid_q && (uc_prev_pipe_slot_q == 4'(ts))) &&
            (uc_tok_meta_va_q[ts] == uc_disp_mem3_va_c)) begin
          uc_tok_attach_hit_c  = 1'b1;
          uc_tok_attach_sel_c  = 2'd2;
          uc_tok_attach_slot_c = 4'(ts);
        end
      end
    end
  end

  // Match real demand load against attached preview token at lq_tx_valid
  logic        uc_tok_val_hit_slot_c;
  logic [3:0]  uc_tok_val_slot_c;
  logic        uc_tok_late_drop_c;
  logic [3:0]  uc_tok_late_slot_c;
  always_comb begin
    uc_tok_val_hit_slot_c = 1'b0;
    uc_tok_val_slot_c     = 4'd0;
    uc_tok_late_drop_c    = 1'b0;
    uc_tok_late_slot_c    = 4'd0;
    if (uc_b2_en_c && lq_tx_valid && !lq_tx_req.we && !amo_active_c &&
        !lq_tx_req.is_amo && !lq_tx_req.is_lr && !lq_tx_req.is_sc) begin
      for (int unsigned ts = 0; ts < UC_TOK_SLOTS; ts++) begin
        if (uc_tok_meta_live_q[ts] && !uc_tok_meta_draining_q[ts] && uc_tok_meta_attached_q[ts] &&
            (uc_tok_meta_rob_q[ts] == lq_tx_req.id.rob_index) &&
            (uc_tok_meta_gen_q[ts] == lq_tx_req.id.rob_gen)) begin
          if (uc_l0_fast_cand_c && uc_tok_meta_ready_q[ts] && !uc_tok_val_hit_slot_c) begin
            uc_tok_val_hit_slot_c = 1'b1;
            uc_tok_val_slot_c     = 4'(ts);
          end else if (lq_tx_ready && !uc_tok_late_drop_c) begin
            uc_tok_late_drop_c = 1'b1;
            uc_tok_late_slot_c = 4'(ts);
          end
        end
      end
    end
  end

  logic        uc_tok_val_pass_w, uc_tok_val_fallback_w;
  logic        uc_tok_consume_q;
  logic [3:0]  uc_tok_consume_slot_q;
  logic [7:0]  uc_tok_consume_tgen_q;
  logic        uc_tok_fallback_cancel_q;
  logic [3:0]  uc_tok_fallback_slot_q;
  logic [7:0]  uc_tok_fallback_tgen_q;
  logic        uc_tok_rej_pend_q;
  logic [3:0]  uc_tok_rej_slot_q;
  logic [7:0]  uc_tok_rej_tgen_q;

  logic        uc_imc_prev_req_valid_c;
  logic        uc_imc_prev_accepted_w, uc_imc_prev_coalesced_w, uc_imc_prev_rejected_w;

  logic        uc_l0_inv_store_q, uc_l0_upd_store_q, uc_l0_inv_amo_q, uc_l0_inv_cmo_q, uc_l0_inv_cross_q;
  logic [63:0] uc_l0_inv_store_pa_q, uc_l0_upd_pa_q, uc_l0_inv_amo_pa_q, uc_l0_inv_cmo_pa_q;
  logic        uc_l0_inv_amo_c, uc_l0_inv_cmo_c;
  logic [63:0] uc_l0_inv_amo_pa_c, uc_l0_inv_cmo_pa_c;
  logic        uc_tok_snoop_wr_v_c, uc_tok_snoop_wr_all_c;
  logic [57:0] uc_tok_snoop_wr_line_c;
  // Loop-free per-line store/external snoop (uses ONLY registered store/amo/cmo + ext_write_valid)
  always_comb begin : uc_tok_snoop_comb
    logic multi_line_v;
    multi_line_v          = 1'b0;
    uc_tok_snoop_wr_v_c   = 1'b0;
    uc_tok_snoop_wr_line_c= 58'd0;
    uc_tok_snoop_wr_all_c = 1'b0;
    if (CORE_QMAP_EN) begin
      if (ext_write_valid) begin
        uc_tok_snoop_wr_v_c    = 1'b1;
        uc_tok_snoop_wr_line_c = ext_write_addr[63:6];
      end
      if (sq_drain_valid) begin
        if (!uc_tok_snoop_wr_v_c) begin
          uc_tok_snoop_wr_v_c    = 1'b1;
          uc_tok_snoop_wr_line_c = sq_drain_pa_c[63:6];
        end else if (sq_drain_pa_c[63:6] != uc_tok_snoop_wr_line_c) begin
          multi_line_v = 1'b1;
        end
      end
      if (uc_l0_upd_store_q) begin
        if (!uc_tok_snoop_wr_v_c) begin
          uc_tok_snoop_wr_v_c    = 1'b1;
          uc_tok_snoop_wr_line_c = uc_l0_upd_pa_q[63:6];
        end else if (uc_l0_upd_pa_q[63:6] != uc_tok_snoop_wr_line_c) begin
          multi_line_v = 1'b1;
        end
      end
      if (uc_l0_inv_store_q) begin
        if (!uc_tok_snoop_wr_v_c) begin
          uc_tok_snoop_wr_v_c    = 1'b1;
          uc_tok_snoop_wr_line_c = uc_l0_inv_store_pa_q[63:6];
        end else if (uc_l0_inv_store_pa_q[63:6] != uc_tok_snoop_wr_line_c) begin
          multi_line_v = 1'b1;
        end
      end
      if (uc_l0_inv_amo_q) begin
        if (!uc_tok_snoop_wr_v_c) begin
          uc_tok_snoop_wr_v_c    = 1'b1;
          uc_tok_snoop_wr_line_c = uc_l0_inv_amo_pa_q[63:6];
        end else if (uc_l0_inv_amo_pa_q[63:6] != uc_tok_snoop_wr_line_c) begin
          multi_line_v = 1'b1;
        end
      end
      if (uc_l0_inv_cmo_q) begin
        if (!uc_tok_snoop_wr_v_c) begin
          uc_tok_snoop_wr_v_c    = 1'b1;
          uc_tok_snoop_wr_line_c = uc_l0_inv_cmo_pa_q[63:6];
        end else if (uc_l0_inv_cmo_pa_q[63:6] != uc_tok_snoop_wr_line_c) begin
          multi_line_v = 1'b1;
        end
      end
      uc_tok_snoop_wr_all_c = loc_snoop_all_i || uc_l0_inv_cross_q || multi_line_v ||
                              (ext_write_valid &&
                               (({1'b0, ext_write_addr[5:0]} + {3'd0, ext_write_bytes}) > 7'd64));
    end
  end

  mosaic_preview_token u_uc_preview_token (
      .clk_i                 (clk),
      .rst_i                 (rst),
      .create_valid_i        (uc_tok_create_valid_c),
      .create_occ_id_i       (uc_mpp_prev_occ_w),
      .create_occ_gen_i      (8'd1),
      .create_pred_va_i      (uc_mpp_prev_va_w),
      .create_pred_pa_i      (uc_mpp_prev_pa_w),
      .create_size_i         (uc_mpp_prev_size_w),
      .create_asid_gen_i     (uc_mpp_asid_gen_w),
      .create_perm_gen_i     (uc_perm_gen_q),
      .create_line_ver_i     (uc_line_ver_q),
      .create_ack_o          (uc_tok_create_ack_w),
      .create_slot_o         (uc_tok_create_slot_w),
      .create_tok_gen_o      (uc_tok_create_gen_w),
      .issue_valid_i         (uc_prev_pipe_valid_q && !uc_tok_cancel_all_c &&
                              (uc_imc_prev_accepted_w || uc_imc_prev_coalesced_w)),
      .issue_slot_i          (uc_prev_pipe_slot_q),
      .issue_tok_gen_i       (uc_prev_pipe_tgen_q),
      .resp_valid_i          (uc_tok_resp_to_tok_v_c),
      .resp_slot_i           (uc_tok_resp_to_tok_slot_c),
      .resp_tok_gen_i        (uc_tok_resp_to_tok_gen_c),
      .resp_data_i           (uc_tok_resp_pop_c ? uc_rsp_q_data[uc_rsp_q_head_q] : 64'd0),
      .resp_line_ver_i       (uc_tok_resp_pop_c ? uc_rsp_q_lver[uc_rsp_q_head_q] : 16'd0),
      .resp_fault_i          (uc_tok_resp_to_tok_fault_c),
      .attach_valid_i        (uc_tok_attach_hit_c),
      .attach_slot_i         (uc_tok_attach_slot_c),
      .attach_tok_gen_i      (uc_tok_meta_tgen_q[uc_tok_attach_slot_c]),
      .attach_occ_id_i       (uc_tok_meta_occid_q[uc_tok_attach_slot_c]),
      .attach_occ_gen_i      (8'd1),
      .attach_rob_idx_i      (6'(uc_tok_attach_ridx_c)),
      .attach_attempt_gen_i  (4'(uc_tok_attach_rgen_c)),
      .attach_ack_o          (),
      .val_valid_i           (uc_tok_val_hit_slot_c),
      .val_slot_i            (uc_tok_val_slot_c),
      .val_tok_gen_i         (uc_tok_meta_tgen_q[uc_tok_val_slot_c]),
      .val_occ_id_i          (uc_tok_meta_occid_q[uc_tok_val_slot_c]),
      .val_occ_gen_i         (8'd1),
      .val_rob_idx_i         (6'(lq_tx_req.id.rob_index)),
      .val_attempt_gen_i     (4'(lq_tx_req.id.rob_gen)),
      .val_actual_pa_i       (uc_l0_pa_c),
      .val_actual_size_i     (lq_tx_req.size[1:0]),
      .cur_asid_gen_i        (uc_mpp_asid_gen_w),
      .cur_perm_gen_i        (uc_perm_gen_q),
      .cur_line_ver_i        (uc_line_ver_q),
      .sq_older_overlap_i    (CORE_QMAP_EN
                              ? (uc_l0_sq_overlap_c ||
                                 (sq_inflight &&
                                  (xlate_active_c || csr_v || csr_v_xl ||
                                   sq_inflight_cmo_q || sq_inflight_cross_q ||
                                   pa_byte_overlap(sq_inflight_pa_q, sq_inflight_size_q,
                                                   uc_l0_pa_c, lq_tx_req.size))) ||
                                 (sq_drain_valid &&
                                  (sq_drain_req.size[2] ||
                                   pa_byte_overlap(sq_drain_pa_c, sq_drain_req.size,
                                                   uc_l0_pa_c, lq_tx_req.size))))
                              : (uc_l0_sq_overlap_c || sq_inflight)),
      .sq_unresolved_older_i (CORE_QMAP_EN ? 1'b0 : (st_fifo_cnt_q != '0)),
      .snoop_wr_valid_i      (uc_tok_snoop_wr_v_c),
      .snoop_wr_pa_line_i    (uc_tok_snoop_wr_line_c),
      .snoop_wr_all_i        (uc_tok_snoop_wr_all_c),
      .val_pass_o            (uc_tok_val_pass_w),
      .val_fallback_o        (uc_tok_val_fallback_w),
      .val_data_o            (uc_tok_val_data_w),
      .consume_valid_i       (uc_tok_consume_q),
      .consume_slot_i        (uc_tok_consume_slot_q),
      .consume_tok_gen_i     (uc_tok_consume_tgen_q),
      .cancel_valid_i        (uc_tok_cancel_all_c || uc_tok_fallback_cancel_q),
      .cancel_all_i          (uc_tok_cancel_all_c),
      .cancel_by_occ_i       (1'b0),
      .cancel_slot_i         (uc_tok_fallback_slot_q),
      .cancel_tok_gen_i      (uc_tok_fallback_tgen_q),
      .cancel_occ_id_i       (16'd0),
      .cancel_occ_gen_i      (8'd0),
      .dbg_slot_i            (4'd0),
      .dbg_state_o           (),
      .dbg_tok_gen_o         (),
      .dbg_inflight_o        (),
      .dbg_data_ready_o      (),
      .dbg_attached_o        (),
      .dbg_pred_va_o         (),
      .created_ctr_o         (),
      .live_ctr_o            (uc_tok_live_cnt_w),
      .consumed_ctr_o        (uc_tok_consumed_cnt_w),
      .dropped_ctr_o         (uc_tok_dropped_cnt_w),
      .draining_ctr_o        (),
      .conservation_ok_o     ()
  );
  assign o_unconv_tok_val_hit_cnt  = unconv_mpp_en_i ? uc_tok_consumed_cnt_w : 32'd0;
  assign o_unconv_tok_fallback_cnt = unconv_mpp_en_i ? uc_tok_dropped_cnt_w  : 32'd0;

  // --------------------------------------------------------------------------
  // B2.3: Idle-Bandwidth Memory Controller & Stride Predictor (mosaic_imc)
  //       + Critical-Sector (16B / 2-Beat) Serializer on MEM_OWN_IMC
  // --------------------------------------------------------------------------
  logic         uc_imc_mem_req_valid_w, uc_imc_mem_req_ready_c;
  logic [2:0]   uc_imc_mem_req_mshr_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0]  uc_imc_mem_req_paline_w;
  /* verilator lint_on UNUSEDSIGNAL */

  logic [2:0]   uc_imc_bus_mshr_q;
  logic [57:0]  uc_imc_bus_paline_q;
  logic [2:0]   uc_imc_bus_beat_q;
  logic [511:0] uc_imc_bus_data_q;
  logic         uc_imc_bus_fault_q;
  logic [3:0]   uc_imc_bus_sect_mask_q;
  logic [7:0]   uc_imc_bus_fetched_q;
  logic [2:0]   uc_imc_bus_done_mshr_q;
  logic [511:0] uc_imc_bus_done_data_q;
  logic [3:0]   uc_imc_bus_done_sect_mask_q;
  logic [15:0]  uc_imc_bus_lver_q, uc_imc_bus_done_lver_q;

  // Pending 16B sector mask tracking per preview line
  logic [7:0]   uc_imc_pend_val_q;
  logic [57:0]  uc_imc_pend_pa_q   [0:7];
  logic [3:0]   uc_imc_pend_sect_q [0:7];

  logic [3:0]   uc_imc_resp_valid_w;
  logic [31:0]  uc_imc_resp_wid_w;
  logic [15:0]  uc_imc_resp_wgen_w;
  logic [255:0] uc_imc_resp_data_w;
  logic [3:0]   uc_imc_resp_fault_w;

  function automatic logic [3:0] uc_find_next_beat_unfetched(
      input logic [3:0] sect_mask,
      input logic [7:0] fetched_mask
  );
    logic [3:0] res;
    begin
      res = 4'd8;
      for (int unsigned b = 0; b < 8; b++) begin
        if (sect_mask[b[2:1]] && !fetched_mask[b] && (res == 4'd8)) begin
          res = b[3:0];
        end
      end
      uc_find_next_beat_unfetched = res;
    end
  endfunction

  assign uc_imc_bus_req_valid = uc_imc_bus_active_q && !uc_imc_bus_inflight_q &&
                                uc_b2_en_c && !uc_imc_bus_dirty_q &&
                                !ptw_mem_req_valid && !iptw_mem_req_valid &&
                                !vec_mem_req_valid;
  assign uc_imc_bus_req.we     = 1'b0;
  assign uc_imc_bus_req.addr   = {uc_imc_bus_paline_q, uc_imc_bus_beat_q, 3'b000};
  assign uc_imc_bus_req.size   = mosaic_pkg::SZ_DBL;
  assign uc_imc_bus_req.wstrb  = 8'h00;
  assign uc_imc_bus_req.wdata  = 64'd0;
  assign uc_imc_bus_req.amo    = 1'b0;
  assign uc_imc_bus_req.amo_op = mosaic_pkg::AMO_ADD;
  assign uc_imc_bus_req.aq     = 1'b0;
  assign uc_imc_bus_req.rl     = 1'b0;

  assign uc_imc_mem_req_ready_c = !uc_imc_bus_active_q && uc_b2_en_c;

  logic uc_imc_line_inval_evt_c;
  logic uc_imc_bus_st_conflict_c;
  always_comb begin : uc_imc_bus_st_conflict_comb
    logic [ST_FIFO_PTR_W-1:0] sf_idx_v;
    uc_imc_bus_st_conflict_c = 1'b0;
    sf_idx_v = {ST_FIFO_PTR_W{1'b0}};
    if (CORE_QMAP_EN) begin
      if ((xlate_active_c || csr_v || csr_v_xl) &&
          (sq_inflight || sq_drain_valid || (st_fifo_cnt_q != {CORE_SQ_CNT_W{1'b0}}) ||
           (ep_mem_req_valid && ep_mem_req_ready && ep_mem_req.we))) begin
        uc_imc_bus_st_conflict_c = 1'b1;
      end else begin
        if (ep_mem_req_valid && ep_mem_req_ready && ep_mem_req.we &&
            (ep_mem_req.size[2] || (ep_mem_req.addr[63:6] == uc_imc_bus_paline_q) ||
             (({1'b0, ep_mem_req.addr[5:0]} + (7'd1 << ep_mem_req.size[1:0])) > 7'd64))) begin
          uc_imc_bus_st_conflict_c = 1'b1;
        end
        if (sq_inflight &&
            (sq_inflight_cmo_q || sq_inflight_cross_q ||
             (sq_inflight_pa_q[63:6] == uc_imc_bus_paline_q))) begin
          uc_imc_bus_st_conflict_c = 1'b1;
        end
        if (sq_drain_valid &&
            (sq_drain_req.size[2] || sq_drain_pa_hi_v_c ||
             (sq_drain_pa_c[63:6] == uc_imc_bus_paline_q))) begin
          uc_imc_bus_st_conflict_c = 1'b1;
        end
        if (ext_write_valid &&
            ((ext_write_addr[63:6] == uc_imc_bus_paline_q) ||
             (({1'b0, ext_write_addr[5:0]} + {3'd0, ext_write_bytes}) > 7'd64))) begin
          uc_imc_bus_st_conflict_c = 1'b1;
        end
        for (int unsigned k = 0; k < CORE_SQ_N; k++) begin
          if (CORE_SQ_CNT_W'(k) < st_fifo_cnt_q) begin
            sf_idx_v = st_fifo_ptr_add(st_fifo_head_q, ST_FIFO_PTR_W'(k));
            if (st_fifo_size[sf_idx_v][2] || st_fifo_pa_hi_v_q[sf_idx_v] ||
                (st_fifo_pa[sf_idx_v][63:6] == uc_imc_bus_paline_q)) begin
              uc_imc_bus_st_conflict_c = 1'b1;
            end
          end
        end
      end
    end
  end

  assign uc_imc_line_inval_evt_c = CORE_QMAP_EN
      ? (uc_imc_bus_st_conflict_c ||
         (ep_mem_req_valid && ep_mem_req_ready && ep_mem_req.amo) ||
         (vec_mem_req_valid && vec_mem_req_ready && vec_mem_req_we) ||
         (ser_take_c && ser_is_amo_c) || loc_snoop_all_i || loc_fence_valid_c ||
         tlb_satp_write || tlb_sfence_valid || dcache_inv_valid)
      : ((ep_mem_req_valid && ep_mem_req_ready && (ep_mem_req.we || ep_mem_req.amo)) ||
         (vec_mem_req_valid && vec_mem_req_ready && vec_mem_req_we) ||
         (ser_take_c && ser_is_amo_c) || ext_write_valid || loc_fence_valid_c ||
         tlb_satp_write || tlb_sfence_valid || dcache_inv_valid ||
         sq_drain_valid || sq_inflight);

  always_ff @(posedge clk) begin
    if (rst) begin
      uc_fetch_l1_pend_q       <= 1'b0;
      uc_fetch_l1_pc_q         <= 64'd0;
      uc_fetch_l1_bits_q       <= 32'd0;
      uc_fetch_l1_rvc_q        <= 1'b0;
      uc_acc_throttle_q        <= 1'b0;
      uc_acc_ctr_q             <= 5'd16;
      uc_acc_cool_q            <= 8'd0;
      uc_prev_pipe_valid_q     <= 1'b0;
      uc_prev_pipe_pa_q        <= 64'd0;
      uc_prev_pipe_va_q        <= 64'd0;
      uc_prev_pipe_size_q      <= 2'd0;
      uc_prev_pipe_slot_q      <= 4'd0;
      uc_prev_pipe_tgen_q      <= 8'd0;
      uc_tok_consume_q         <= 1'b0;
      uc_tok_consume_slot_q    <= 4'd0;
      uc_tok_consume_tgen_q    <= 8'd0;
      uc_tok_fallback_cancel_q <= 1'b0;
      uc_tok_fallback_slot_q   <= 4'd0;
      uc_tok_fallback_tgen_q   <= 8'd0;
      uc_tok_rej_pend_q        <= 1'b0;
      uc_tok_rej_slot_q        <= 4'd0;
      uc_tok_rej_tgen_q        <= 8'd0;
      for (int i = 0; i < UC_TOK_SLOTS; i++) begin
        uc_tok_meta_live_q[i]     <= 1'b0;
        uc_tok_meta_ready_q[i]    <= 1'b0;
        uc_tok_meta_attached_q[i] <= 1'b0;
        uc_tok_meta_issued_q[i]   <= 1'b0;
        uc_tok_meta_draining_q[i] <= 1'b0;
        uc_tok_meta_rob_q[i]      <= {CORE_IDX_W{1'b0}};
        uc_tok_meta_gen_q[i]      <= {CORE_RGEN_W{1'b0}};
        uc_tok_meta_tgen_q[i]     <= 8'd0;
        uc_tok_meta_occid_q[i]    <= 16'd0;
        uc_tok_meta_va_q[i]       <= 64'd0;
      end
      for (int i = 0; i < UC_SH_SLOTS; i++) begin
        uc_sh_slot_live_q[i]     <= 1'b0;
        uc_sh_slot_draining_q[i] <= 1'b0;
        uc_sh_slot_wid_q[i]      <= 8'd0;
        uc_sh_slot_wgen_q[i]     <= 4'd0;
        uc_sh_slot_sgen_q[i]     <= 8'd0;
        uc_sh_slot_lgen_q[i]     <= 8'd0;
        uc_sh_slot_cgen_q[i]     <= 8'd0;
      end
      uc_imc_bus_squashed_q    <= 1'b0;
      uc_imc_pend_val_q        <= 8'd0;
      for (int i = 0; i < 8; i++) begin
        uc_imc_pend_pa_q[i]   <= 58'd0;
        uc_imc_pend_sect_q[i] <= 4'd0;
      end
      uc_imc_bus_active_q        <= 1'b0;
      uc_imc_bus_mshr_q          <= 3'd0;
      uc_imc_bus_paline_q        <= 58'd0;
      uc_imc_bus_beat_q          <= 3'd0;
      uc_imc_bus_inflight_q      <= 1'b0;
      uc_imc_bus_data_q          <= 512'd0;
      uc_imc_bus_fault_q         <= 1'b0;
      uc_imc_bus_dirty_q         <= 1'b0;
      uc_imc_bus_sect_mask_q     <= 4'd0;
      uc_imc_bus_fetched_q       <= 8'd0;
      uc_imc_bus_done_q          <= 1'b0;
      uc_imc_bus_done_fault_q    <= 1'b0;
      uc_imc_bus_done_mshr_q     <= 3'd0;
      uc_imc_bus_done_paline_q   <= 58'd0;
      uc_imc_bus_done_data_q     <= 512'd0;
      uc_imc_bus_done_sect_mask_q<= 4'd0;
      uc_imc_bus_lver_q          <= 16'd0;
      uc_imc_bus_done_lver_q     <= 16'd0;
      for (int i = 0; i < UC_RSP_Q_N; i++) begin
        uc_rsp_q_valid[i] <= 1'b0;
        uc_rsp_q_wid[i]   <= 8'd0;
        uc_rsp_q_wgen[i]  <= 4'd0;
        uc_rsp_q_data[i]  <= 64'd0;
        uc_rsp_q_lver[i]  <= 16'd0;
        uc_rsp_q_fault[i] <= 1'b0;
      end
      uc_rsp_q_head_q <= 3'd0;
      uc_rsp_q_tail_q <= 3'd0;
      uc_rsp_q_cnt_q  <= 4'd0;
    end else begin
      uc_imc_bus_done_q        <= 1'b0;
      uc_tok_consume_q         <= 1'b0;
      uc_tok_fallback_cancel_q <= 1'b0;

      // Buffer second scalar load if >=2 scalar loads arrived in the same fetch group
      if (!fe_fast_fetch_en_i || !uc_b2_en_c || redirect_valid) begin
        uc_fetch_l1_pend_q <= 1'b0;
      end else if (!(uc_b3_en_c && uc_sh_probe_valid_w)) begin
        logic                  first_ld, second_ld;
        logic [FE_PREFUS_IDX_W-1:0] second_idx;
        first_ld   = 1'b0;
        second_ld  = 1'b0;
        second_idx = {FE_PREFUS_IDX_W{1'b0}};
        if (iq_push_valid) begin
          for (int unsigned l = 0; l < FE_PREFUS_W; l++) begin
            if ((l < int'(fe_consumed_raw_cnt_c)) &&
                !fe_pkt_fault_c[l] && !fe_pkt_pmp_c[l] &&
                grp_ctl[l].valid && (grp_ctl[l].mem_kind == mosaic_pkg::MEM_LOAD)) begin
              if (!first_ld) begin
                first_ld = 1'b1;
              end else if (!second_ld) begin
                second_ld  = 1'b1;
                second_idx = FE_PREFUS_IDX_W'(l);
              end
            end
          end
        end
        if (first_ld && second_ld) begin
          uc_fetch_l1_pend_q <= 1'b1;
          uc_fetch_l1_pc_q   <= grp_lane_pc[second_idx];
          uc_fetch_l1_bits_q <= grp_lane_bits[second_idx];
          uc_fetch_l1_rvc_q  <= (grp_lane_len[second_idx] == 3'd2);
        end else if (!first_ld) begin
          uc_fetch_l1_pend_q <= 1'b0;
        end
      end

      // Accuracy saturating throttle for adverse workloads
      if (!uc_b2_en_c) begin
        uc_acc_throttle_q <= 1'b0;
        uc_acc_ctr_q      <= 5'd16;
        uc_acc_cool_q     <= 8'd0;
      end else if (uc_acc_throttle_q) begin
        if (uc_acc_cool_q == 8'd0) begin
          uc_acc_throttle_q <= 1'b0;
          uc_acc_ctr_q      <= 5'd8;
        end else begin
          uc_acc_cool_q <= uc_acc_cool_q - 8'd1;
        end
      end else begin
        logic hit_ev, waste_ev;
        logic [5:0] nxt_sc;
        hit_ev   = (uc_tok_val_hit_slot_c && uc_tok_val_pass_w && uc_l0_fast_fire_c) ||
                   (lq_tx_valid && uc_l0_fast_fire_c);
        waste_ev = (uc_tok_val_hit_slot_c && !(uc_tok_val_pass_w && uc_l0_fast_fire_c)) ||
                   uc_tok_late_drop_c ||
                   (!CORE_QMAP_EN && uc_imc_bus_done_q && !uc_imc_bus_done_fault_q);
        nxt_sc = {1'b0, uc_acc_ctr_q};
        if (hit_ev && !waste_ev) begin
          nxt_sc = (nxt_sc + 6'd3 > 6'd24) ? 6'd24 : (nxt_sc + 6'd3);
        end else if (waste_ev && !hit_ev) begin
          nxt_sc = (nxt_sc <= 6'd2) ? 6'd0 : (nxt_sc - 6'd2);
        end else if (hit_ev && waste_ev) begin
          nxt_sc = (nxt_sc + 6'd1 > 6'd24) ? 6'd24 : (nxt_sc + 6'd1);
        end
        uc_acc_ctr_q <= nxt_sc[4:0];
        if (nxt_sc <= 6'd4) begin
          uc_acc_throttle_q <= 1'b1;
          uc_acc_cool_q     <= 8'd255;
        end
      end

      // Token pipeline stage 1
      if (uc_tok_cancel_all_c || !uc_b2_en_c) begin
        uc_prev_pipe_valid_q <= 1'b0;
      end else begin
        uc_prev_pipe_valid_q <= uc_tok_create_valid_c && uc_tok_create_ack_w;
        uc_prev_pipe_pa_q    <= uc_mpp_prev_pa_w;
        uc_prev_pipe_va_q    <= uc_mpp_prev_va_w;
        uc_prev_pipe_size_q  <= uc_mpp_prev_size_w;
        uc_prev_pipe_slot_q  <= uc_tok_create_slot_w;
        uc_prev_pipe_tgen_q  <= uc_tok_create_gen_w;
      end

      // Local token metadata mirror (drain-safe across redirects/fences/late-drops)
      if (uc_tok_cancel_all_c) begin
        for (int i = 0; i < UC_TOK_SLOTS; i++) begin
          if (uc_tok_meta_live_q[i] && uc_tok_meta_issued_q[i] && !uc_tok_meta_ready_q[i] &&
              !(uc_tok_resp_to_tok_v_c && (uc_tok_resp_to_tok_slot_c == 4'(i)))) begin
            uc_tok_meta_draining_q[i] <= 1'b1;
            uc_tok_meta_attached_q[i] <= 1'b0;
          end else begin
            uc_tok_meta_live_q[i]     <= 1'b0;
            uc_tok_meta_ready_q[i]    <= 1'b0;
            uc_tok_meta_attached_q[i] <= 1'b0;
            uc_tok_meta_issued_q[i]   <= 1'b0;
            uc_tok_meta_draining_q[i] <= 1'b0;
          end
        end
        uc_tok_rej_pend_q <= 1'b0;
      end else begin
        logic did_fb_v, did_rej_v;
        did_fb_v  = 1'b0;
        did_rej_v = uc_prev_pipe_valid_q && uc_imc_prev_rejected_w;
        if (uc_tok_create_valid_c && uc_tok_create_ack_w) begin
          uc_tok_meta_live_q[uc_tok_create_slot_w]     <= 1'b1;
          uc_tok_meta_ready_q[uc_tok_create_slot_w]    <= 1'b0;
          uc_tok_meta_attached_q[uc_tok_create_slot_w] <= 1'b0;
          uc_tok_meta_issued_q[uc_tok_create_slot_w]   <= 1'b0;
          uc_tok_meta_draining_q[uc_tok_create_slot_w] <= 1'b0;
          uc_tok_meta_tgen_q[uc_tok_create_slot_w]     <= uc_tok_create_gen_w;
          uc_tok_meta_occid_q[uc_tok_create_slot_w]    <= uc_mpp_prev_occ_w;
          uc_tok_meta_va_q[uc_tok_create_slot_w]       <= uc_mpp_prev_va_w;
        end
        if (uc_prev_pipe_valid_q && (uc_imc_prev_accepted_w || uc_imc_prev_coalesced_w)) begin
          uc_tok_meta_issued_q[uc_prev_pipe_slot_q] <= 1'b1;
        end
        if (did_rej_v) begin
          uc_tok_meta_live_q[uc_prev_pipe_slot_q]     <= 1'b0;
          uc_tok_meta_ready_q[uc_prev_pipe_slot_q]    <= 1'b0;
          uc_tok_meta_attached_q[uc_prev_pipe_slot_q] <= 1'b0;
          uc_tok_meta_issued_q[uc_prev_pipe_slot_q]   <= 1'b0;
          uc_tok_meta_draining_q[uc_prev_pipe_slot_q] <= 1'b0;
        end
        if (uc_tok_resp_to_tok_v_c) begin
          logic [3:0] rs_v;
          rs_v = uc_tok_resp_to_tok_slot_c;
          uc_tok_meta_issued_q[rs_v] <= 1'b0;
          if (uc_tok_resp_to_tok_fault_c || uc_tok_meta_draining_q[rs_v]) begin
            uc_tok_meta_live_q[rs_v]     <= 1'b0;
            uc_tok_meta_ready_q[rs_v]    <= 1'b0;
            uc_tok_meta_attached_q[rs_v] <= 1'b0;
            uc_tok_meta_draining_q[rs_v] <= 1'b0;
          end else begin
            uc_tok_meta_ready_q[rs_v] <= 1'b1;
          end
        end
        if (uc_tok_attach_hit_c) begin
          uc_tok_meta_attached_q[uc_tok_attach_slot_c] <= 1'b1;
          uc_tok_meta_rob_q[uc_tok_attach_slot_c]      <= uc_tok_attach_ridx_c;
          uc_tok_meta_gen_q[uc_tok_attach_slot_c]      <= uc_tok_attach_rgen_c;
        end
        if (uc_tok_val_hit_slot_c) begin
          uc_tok_meta_live_q[uc_tok_val_slot_c]     <= 1'b0;
          uc_tok_meta_ready_q[uc_tok_val_slot_c]    <= 1'b0;
          uc_tok_meta_attached_q[uc_tok_val_slot_c] <= 1'b0;
          uc_tok_meta_issued_q[uc_tok_val_slot_c]   <= 1'b0;
          uc_tok_meta_draining_q[uc_tok_val_slot_c] <= 1'b0;
          if (uc_tok_val_pass_w && !uc_tok_val_fallback_w && uc_l0_fast_fire_c) begin
            uc_tok_consume_q      <= 1'b1;
            uc_tok_consume_slot_q <= uc_tok_val_slot_c;
            uc_tok_consume_tgen_q <= uc_tok_meta_tgen_q[uc_tok_val_slot_c];
          end else begin
            did_fb_v                 = 1'b1;
            uc_tok_fallback_cancel_q <= 1'b1;
            uc_tok_fallback_slot_q   <= uc_tok_val_slot_c;
            uc_tok_fallback_tgen_q   <= uc_tok_meta_tgen_q[uc_tok_val_slot_c];
          end
        end else if (uc_tok_late_drop_c) begin
          uc_tok_meta_attached_q[uc_tok_late_slot_c] <= 1'b0;
          if (uc_tok_meta_issued_q[uc_tok_late_slot_c] && !uc_tok_meta_ready_q[uc_tok_late_slot_c] &&
              !(uc_tok_resp_to_tok_v_c && (uc_tok_resp_to_tok_slot_c == uc_tok_late_slot_c))) begin
            uc_tok_meta_draining_q[uc_tok_late_slot_c] <= 1'b1;
          end else begin
            uc_tok_meta_live_q[uc_tok_late_slot_c]     <= 1'b0;
            uc_tok_meta_ready_q[uc_tok_late_slot_c]    <= 1'b0;
            uc_tok_meta_issued_q[uc_tok_late_slot_c]   <= 1'b0;
            uc_tok_meta_draining_q[uc_tok_late_slot_c] <= 1'b0;
          end
          did_fb_v                 = 1'b1;
          uc_tok_fallback_cancel_q <= 1'b1;
          uc_tok_fallback_slot_q   <= uc_tok_late_slot_c;
          uc_tok_fallback_tgen_q   <= uc_tok_meta_tgen_q[uc_tok_late_slot_c];
        end
        if (did_rej_v) begin
          if (!did_fb_v && !uc_tok_rej_pend_q) begin
            uc_tok_fallback_cancel_q <= 1'b1;
            uc_tok_fallback_slot_q   <= uc_prev_pipe_slot_q;
            uc_tok_fallback_tgen_q   <= uc_prev_pipe_tgen_q;
          end else begin
            uc_tok_rej_pend_q <= 1'b1;
            uc_tok_rej_slot_q <= uc_prev_pipe_slot_q;
            uc_tok_rej_tgen_q <= uc_prev_pipe_tgen_q;
          end
        end else if (!did_fb_v && uc_tok_rej_pend_q) begin
          uc_tok_rej_pend_q        <= 1'b0;
          uc_tok_fallback_cancel_q <= 1'b1;
          uc_tok_fallback_slot_q   <= uc_tok_rej_slot_q;
          uc_tok_fallback_tgen_q   <= uc_tok_rej_tgen_q;
        end
      end

      // Shadow DVR outstanding slot tracker (credit conservation across preemption/reject)
      begin
        logic sh_pf_fire_v;
        sh_pf_fire_v = uc_b2_en_c && !uc_prev_pipe_valid_q && uc_b3_en_c &&
                       uc_sh_pf_req_valid_w && uc_sh_pf_req_ready_c;
        if (uc_tok_cancel_all_c || uc_sh_preempt_c) begin
          for (int i = 0; i < UC_SH_SLOTS; i++) begin
            if (uc_sh_slot_live_q[i]) uc_sh_slot_draining_q[i] <= 1'b1;
          end
        end
        if (uc_sh_resp_pop_c) begin
          logic [2:0] rsp_sh_s_v;
          rsp_sh_s_v = uc_rsp_q_wid[uc_rsp_q_head_q][2:0];
          uc_sh_slot_live_q[rsp_sh_s_v]     <= 1'b0;
          uc_sh_slot_draining_q[rsp_sh_s_v] <= 1'b0;
        end
        if (uc_drain_sh_v_c) begin
          uc_sh_slot_live_q[uc_drain_sh_slot_c]     <= 1'b0;
          uc_sh_slot_draining_q[uc_drain_sh_slot_c] <= 1'b0;
        end
        if (sh_pf_fire_v) begin
          uc_sh_slot_live_q[uc_sh_pf_req_slot_w]     <= 1'b1;
          uc_sh_slot_draining_q[uc_sh_pf_req_slot_w] <= uc_imc_prev_rejected_w ||
                                                        uc_tok_cancel_all_c ||
                                                        uc_sh_preempt_c;
          uc_sh_slot_wid_q[uc_sh_pf_req_slot_w]      <= {1'b1, 2'd0, uc_sh_pf_req_lane_w, uc_sh_pf_req_slot_w};
          uc_sh_slot_wgen_q[uc_sh_pf_req_slot_w]     <= uc_sh_pf_req_sid_w;
          uc_sh_slot_sgen_q[uc_sh_pf_req_slot_w]     <= uc_sh_pf_req_sgen_w;
          uc_sh_slot_lgen_q[uc_sh_pf_req_slot_w]     <= uc_sh_pf_req_lgen_w;
          uc_sh_slot_cgen_q[uc_sh_pf_req_slot_w]     <= uc_sh_pf_req_cgen_w;
        end
      end

      // Track critical 16B sector mask for pending IMC line requests
      begin
        logic         coal_act_v;
        logic         imc_dc_line_hit_v;
        logic [CORE_CACHE_LINE_BYTES*8-1:0] imc_dc_line_v;
        logic [57:0]  p_line_c;
        logic [1:0]   p_sec_c;
        logic [3:0]   smask_cur_c;
        logic [7:0]   fetched_nxt_c;
        logic [7:0]   fetched_nxt_v;
        logic [3:0]   smask_done_v;
        logic [511:0] data_nxt_v;
        p_line_c    = uc_prev_pipe_valid_q ? uc_prev_pipe_pa_q[63:6] : uc_sh_pf_req_addr_w[63:6];
        p_sec_c     = uc_prev_pipe_valid_q ? uc_prev_pipe_pa_q[5:4]  : uc_sh_pf_req_addr_w[5:4];
        coal_act_v  = uc_imc_bus_active_q &&
                      uc_imc_prev_req_valid_c && (uc_imc_prev_accepted_w || uc_imc_prev_coalesced_w) &&
                      (p_line_c == uc_imc_bus_paline_q);
        smask_cur_c = uc_imc_bus_sect_mask_q | (coal_act_v ? (4'd1 << p_sec_c) : 4'd0);
        fetched_nxt_c = uc_imc_bus_fetched_q |
                        ((uc_imc_bus_active_q && uc_imc_bus_inflight_q && uc_imc_bus_rsp_valid)
                         ? (8'd1 << uc_imc_bus_beat_q) : 8'd0);
        imc_dc_line_hit_v = cache_en_i && uc_dc_imc_inflight_q && !uc_imc_bus_rsp_fault &&
                            (CORE_L1D_NB_EN
                             ? ((dc_cpu_rsp_is_imc_c  && dc_cpu_rsp_line_valid) ||
                                (dc_cpu_rsp2_is_imc_c && dc_cpu_rsp2_line_valid))
                             : dc_cpu_rsp_line_valid);
        imc_dc_line_v     = (CORE_L1D_NB_EN && dc_cpu_rsp2_is_imc_c)
                          ? dc_cpu_rsp2_line : dc_cpu_rsp_line;

        if (!uc_b2_en_c || (uc_imc_inflight_cnt_w == 32'd0)) begin
          uc_imc_pend_val_q <= 8'd0;
        end else begin
          logic [7:0] pv;
          pv = uc_imc_pend_val_q;
          if (uc_imc_mem_req_valid_w && uc_imc_mem_req_ready_c) begin
            for (int i = 0; i < 8; i++) begin
              if (pv[i] && (uc_imc_pend_pa_q[i] == uc_imc_mem_req_paline_w[63:6])) begin
                pv[i] = 1'b0;
              end
            end
          end
          if (redirect_valid || loc_fence_valid_c) begin
            for (int i = 0; i < 8; i++) begin
              if (pv[i]) uc_imc_pend_sect_q[i] <= 4'b1111;
            end
          end
          if (uc_imc_prev_req_valid_c && (uc_imc_prev_accepted_w || uc_imc_prev_coalesced_w) && !coal_act_v) begin
            logic        found_p_v, free_f_v;
            logic [2:0]  free_i_v;
            found_p_v = 1'b0;
            free_f_v  = 1'b0;
            free_i_v  = 3'd0;
            for (int i = 0; i < 8; i++) begin
              if (pv[i] && (uc_imc_pend_pa_q[i] == p_line_c) && !found_p_v) begin
                uc_imc_pend_sect_q[i] <= uc_imc_pend_sect_q[i] | (4'd1 << p_sec_c);
                found_p_v = 1'b1;
              end else if (!pv[i] && !free_f_v) begin
                free_f_v = 1'b1;
                free_i_v = 3'(i);
              end
            end
            if (!found_p_v && free_f_v) begin
              pv[free_i_v] = 1'b1;
              uc_imc_pend_pa_q[free_i_v]   <= p_line_c;
              uc_imc_pend_sect_q[free_i_v] <= uc_imc_prev_coalesced_w ? 4'b1111 : (4'd1 << p_sec_c);
            end
          end
          uc_imc_pend_val_q <= pv;
        end

        // Critical 16B-sector serializer FSM for IMC fill over 64b dmem
        if (!uc_imc_bus_active_q) begin
          if (uc_imc_mem_req_valid_w && uc_imc_mem_req_ready_c) begin
            logic [3:0] smask_v;
            /* verilator lint_off UNUSEDSIGNAL */
            logic [3:0] bfirst_v;
            /* verilator lint_on UNUSEDSIGNAL */
            smask_v = 4'b1111;
            for (int i = 0; i < 8; i++) begin
              if (uc_imc_pend_val_q[i] && (uc_imc_pend_pa_q[i] == uc_imc_mem_req_paline_w[63:6])) begin
                smask_v = uc_imc_pend_sect_q[i];
              end
            end
            if (uc_imc_prev_req_valid_c && (uc_imc_prev_accepted_w || uc_imc_prev_coalesced_w) &&
                (p_line_c == uc_imc_mem_req_paline_w[63:6])) begin
              smask_v = smask_v | (4'd1 << p_sec_c);
            end
            if (smask_v == 4'b0000) smask_v = 4'b1111;
            bfirst_v = uc_find_next_beat_unfetched(smask_v, 8'd0);
            uc_imc_bus_active_q    <= 1'b1;
            uc_imc_bus_mshr_q      <= uc_imc_mem_req_mshr_w;
            uc_imc_bus_paline_q    <= uc_imc_mem_req_paline_w[63:6];
            uc_imc_bus_sect_mask_q <= smask_v;
            uc_imc_bus_lver_q      <= uc_line_ver_q;
            uc_imc_bus_fetched_q   <= 8'd0;
            uc_imc_bus_beat_q      <= bfirst_v[2:0];
            uc_imc_bus_inflight_q  <= 1'b0;
            uc_imc_bus_data_q      <= 512'd0;
            uc_imc_bus_fault_q     <= 1'b0;
            uc_imc_bus_dirty_q     <= 1'b0;
            uc_imc_bus_squashed_q  <= uc_spec_wrong_path_c || loc_fence_valid_c ||
                                      tlb_satp_write || tlb_sfence_valid || uc_b2_en_fall_c ||
                                      uc_l0_wrap_flush_c || uc_imc_line_inval_evt_c;
          end
        end else begin
          uc_imc_bus_sect_mask_q <= smask_cur_c;
          uc_imc_bus_fetched_q   <= fetched_nxt_c;
          if (uc_spec_wrong_path_c || loc_fence_valid_c || tlb_satp_write ||
              tlb_sfence_valid || uc_b2_en_fall_c || uc_l0_wrap_flush_c ||
              uc_imc_line_inval_evt_c || !uc_b2_en_c) begin
            uc_imc_bus_squashed_q <= 1'b1;
          end else if (coal_act_v && !uc_imc_bus_dirty_q) begin
            uc_imc_bus_squashed_q <= 1'b0;
          end
          if (uc_imc_line_inval_evt_c || !uc_b2_en_c) begin
            uc_imc_bus_dirty_q <= 1'b1;
          end
          if (uc_imc_bus_req_valid && uc_imc_bus_req_ready) begin
            uc_imc_bus_inflight_q <= 1'b1;
          end
          if (uc_imc_bus_inflight_q && uc_imc_bus_rsp_valid) begin
            logic [3:0] nb_v;
            uc_imc_bus_inflight_q <= 1'b0;
            fetched_nxt_v = fetched_nxt_c;
            smask_done_v  = smask_cur_c;
            data_nxt_v    = uc_imc_bus_data_q;
            data_nxt_v[uc_imc_bus_beat_q*64 +: 64] = uc_imc_bus_rsp_rdata;
            if (imc_dc_line_hit_v) begin
              if (CORE_CACHE_LINE_BYTES == 64) begin
                fetched_nxt_v = 8'hFF;
                smask_done_v  = 4'b1111;
                data_nxt_v    = 512'(imc_dc_line_v);
              end else begin
                fetched_nxt_v = fetched_nxt_v | (uc_imc_bus_beat_q[2] ? 8'hF0 : 8'h0F);
                smask_done_v  = smask_done_v  | (uc_imc_bus_beat_q[2] ? 4'b1100 : 4'b0011);
                if (uc_imc_bus_beat_q[2]) begin
                  data_nxt_v[511:256] = 256'(imc_dc_line_v);
                end else begin
                  data_nxt_v[255:0] = 256'(imc_dc_line_v);
                end
              end
            end
            uc_imc_bus_fetched_q <= fetched_nxt_v;
            uc_imc_bus_data_q    <= data_nxt_v;
            if (uc_imc_bus_rsp_fault) uc_imc_bus_fault_q <= 1'b1;
            nb_v = uc_find_next_beat_unfetched(smask_done_v, fetched_nxt_v);
            if ((nb_v == 4'd8) || uc_imc_bus_rsp_fault ||
                uc_imc_bus_dirty_q || uc_imc_line_inval_evt_c || !uc_b2_en_c) begin
              uc_imc_bus_active_q         <= 1'b0;
              uc_imc_bus_done_q           <= 1'b1;
              uc_imc_bus_done_fault_q     <= uc_imc_bus_fault_q || uc_imc_bus_rsp_fault ||
                                             uc_imc_bus_dirty_q || uc_imc_line_inval_evt_c || !uc_b2_en_c;
              uc_imc_bus_done_mshr_q      <= uc_imc_bus_mshr_q;
              uc_imc_bus_done_paline_q    <= uc_imc_bus_paline_q;
              uc_imc_bus_done_lver_q      <= uc_imc_bus_lver_q;
              uc_imc_bus_done_sect_mask_q <= smask_done_v;
              uc_imc_bus_done_data_q      <= data_nxt_v;
            end else begin
              uc_imc_bus_sect_mask_q <= smask_done_v;
              uc_imc_bus_beat_q      <= nb_v[2:0];
            end
          end else if (!uc_imc_bus_inflight_q && (uc_imc_bus_dirty_q || !uc_b2_en_c)) begin
            uc_imc_bus_active_q         <= 1'b0;
            uc_imc_bus_done_q           <= 1'b1;
            uc_imc_bus_done_fault_q     <= 1'b1;
            uc_imc_bus_done_mshr_q      <= uc_imc_bus_mshr_q;
            uc_imc_bus_done_paline_q    <= uc_imc_bus_paline_q;
            uc_imc_bus_done_lver_q      <= uc_imc_bus_lver_q;
            uc_imc_bus_done_sect_mask_q <= smask_cur_c;
            uc_imc_bus_done_data_q      <= uc_imc_bus_data_q;
          end
        end
      end

      // Enqueue up to 4 parallel waiter completions from mosaic_imc & drain 1/cycle
      // (never wipe on redirect/fence so draining tokens/shadow slots never strand)
      begin
        logic [2:0] t_ptr;
        logic [3:0] n_cnt;
        t_ptr = uc_rsp_q_tail_q;
        n_cnt = uc_rsp_q_cnt_q;
        if (uc_rsp_q_valid[uc_rsp_q_head_q]) begin
          uc_rsp_q_valid[uc_rsp_q_head_q] <= 1'b0;
          uc_rsp_q_head_q <= uc_rsp_q_head_q + 3'd1;
          n_cnt = n_cnt - 4'd1;
        end
        for (int unsigned w = 0; w < 4; w++) begin
          if (uc_imc_resp_valid_w[w] && (n_cnt < 4'(UC_RSP_Q_N))) begin
            uc_rsp_q_valid[t_ptr] <= 1'b1;
            uc_rsp_q_wid[t_ptr]   <= uc_imc_resp_wid_w[w*8 +: 8];
            uc_rsp_q_wgen[t_ptr]  <= uc_imc_resp_wgen_w[w*4 +: 4];
            uc_rsp_q_data[t_ptr]  <= uc_imc_resp_data_w[w*64 +: 64];
            uc_rsp_q_lver[t_ptr]  <= uc_imc_bus_done_lver_q;
            uc_rsp_q_fault[t_ptr] <= uc_imc_resp_fault_w[w];
            t_ptr = t_ptr + 3'd1;
            n_cnt = n_cnt + 4'd1;
          end
        end
        uc_rsp_q_tail_q <= t_ptr;
        uc_rsp_q_cnt_q  <= n_cnt;
      end
    end
  end

  assign uc_imc_prev_req_valid_c = uc_b2_en_c && !uc_tok_cancel_all_c &&
      (uc_prev_pipe_valid_q || (uc_b3_en_c && uc_sh_pf_req_valid_w && uc_sh_pf_req_ready_c));

  mosaic_imc u_uc_imc (
      .clk_i                    (clk),
      .rst_i                    (rst),
      .train_valid_i            (uc_dem_train_valid_c),
      .train_is_preview_i       (1'b0),
      .train_wrong_path_i       (redirect_valid || recovering),
      .train_fault_i            (ev_trap[0]),
      .train_pc_i               (uc_dem_train_pc_c),
      .train_va_i               (uc_dem_train_va_c),
      .pred_query_valid_i       (uc_fetch_ld_v_c && !uc_fetch_ld_bad_c),
      .pred_query_pc_i          (uc_fetch_ld_pc_c),
      .sec_ctx_flush_i          (qmap_sec_ctx_flush_c),
      .sec_dom_tag_i            (CORE_QMAP_EN ? fe_sec_dom_tag_c : 32'd0),
      .pred_hit_o               (uc_imc_pred_hit_w),
      .pred_va_o                (uc_imc_pred_va_w),
      .pred_conf_o              (uc_imc_pred_conf_w),
      .pred_use_stride_o        (),
      .ss_train_valid_i         (1'b0),
      .ss_load_pc_i             (64'd0),
      .ss_store_id_i            (8'd0),
      .ss_clear_i               (loc_fence_valid_c),
      .ss_query_pc_i            (64'd0),
      .ss_hint_valid_o          (),
      .ss_hint_store_id_o       (),
      .ss_hint_conf_o           (),
      .dem_req_valid_i          (1'b0),
      .dem_req_pa_i             (64'd0),
      .dem_req_va_i             (64'd0),
      .dem_req_mem_type_i       (2'd0),
      .dem_req_kind_i           (2'd0),
      .dem_req_coh_dom_i        (4'd0),
      .dem_req_waiter_id_i      (8'd0),
      .dem_req_waiter_gen_i     (4'd0),
      .dem_req_size_i           (3'd0),
      .dem_req_byte_mask_i      (8'd0),
      .dem_req_ready_o          (),
      .dem_coalesced_o          (),
      .dem_promoted_o           (),
      .prev_req_valid_i         (uc_imc_prev_req_valid_c),
      .prev_gate_ok_i           (uc_b2_en_c),
      .prev_req_pa_i            (uc_prev_pipe_valid_q ? uc_prev_pipe_pa_q : uc_sh_pf_req_addr_w),
      .prev_req_va_i            (uc_prev_pipe_valid_q ? uc_prev_pipe_va_q : uc_sh_pf_req_va_w),
      .prev_req_mem_type_i      (2'd0),
      .prev_req_kind_i          (2'd0),
      .prev_req_coh_dom_i       (4'd0),
      .prev_req_waiter_id_i     (uc_prev_pipe_valid_q ? {4'd0, uc_prev_pipe_slot_q}
                                                      : {1'b1, 2'd0, uc_sh_pf_req_lane_w, uc_sh_pf_req_slot_w}),
      .prev_req_waiter_gen_i    (uc_prev_pipe_valid_q ? uc_prev_pipe_tgen_q[3:0]
                                                      : uc_sh_pf_req_sid_w),
      .prev_req_size_i          (uc_prev_pipe_valid_q ? {1'b0, uc_prev_pipe_size_q} : 3'd3),
      .prev_req_byte_mask_i     (8'hFF),
      .preview_budget_i         (uc_mpp_budget_c),
      .prev_accepted_o          (uc_imc_prev_accepted_w),
      .prev_coalesced_o         (uc_imc_prev_coalesced_w),
      .prev_rejected_o          (uc_imc_prev_rejected_w),
      .cancel_valid_i           (uc_imc_cancel_v_c),
      .cancel_id_i              (uc_imc_cancel_id_c),
      .cancel_gen_i             (uc_imc_cancel_gen_c),
      .mem_req_valid_o          (uc_imc_mem_req_valid_w),
      .mem_req_mshr_id_o        (uc_imc_mem_req_mshr_w),
      .mem_req_pa_line_o        (uc_imc_mem_req_paline_w),
      .mem_req_mem_type_o       (),
      .mem_req_kind_o           (),
      .mem_req_coh_dom_o        (),
      .mem_req_demand_prio_o    (),
      .mem_req_ready_i          (uc_imc_mem_req_ready_c),
      .mem_resp_valid_i         (uc_imc_bus_done_q),
      .mem_resp_mshr_id_i       (uc_imc_bus_done_mshr_q),
      .mem_resp_data_i          (uc_imc_bus_done_data_q),
      .mem_resp_fault_i         (uc_imc_bus_done_fault_q),
      .resp_valid_o             (uc_imc_resp_valid_w),
      .resp_waiter_id_o         (uc_imc_resp_wid_w),
      .resp_waiter_gen_o        (uc_imc_resp_wgen_w),
      .resp_is_demand_o         (),
      .resp_data_o              (uc_imc_resp_data_w),
      .resp_byte_mask_o         (),
      .resp_size_o              (),
      .resp_offset_o            (),
      .resp_fault_o             (uc_imc_resp_fault_w),
      .resp_demand_promoted_o   (),
      .free_mshr_cnt_o          (uc_imc_free_mshrs_w),
      .inflight_cnt_o           (uc_imc_inflight_cnt_w),
      .preview_inflight_cnt_o   (),
      .accepted_ctr_o           (),
      .completed_ctr_o          (),
      .absorbed_ctr_o           (),
      .conservation_ok_o        (),
      .waiter_accepted_ctr_o    (),
      .waiter_live_cnt_o        (),
      .waiter_completed_ctr_o   (),
      .waiter_cancelled_ctr_o   (),
      .mshr_state_flat_o        (),
      .mshr_issued_vec_o        (),
      .mshr_waiter_any_vec_o    (),
      .mshr_is_preview_vec_o    (),
      .mshr_demand_promoted_vec_o(),
      .pred_train_ctr_o         (),
      .prev_drop_ctr_o          ()
  );

  // --------------------------------------------------------------------------
  // B2.4: Hardened Per-Thread Strict 1-Line-Per-4KiB-Page Tile-L0 Cache (mosaic_tile_l0)
  // --------------------------------------------------------------------------
  logic        uc_l0_req_hit_w;
  logic [63:0] uc_l0_req_data_w;
  logic [31:0] uc_l0_hit_cnt_w, uc_l0_inv_cnt_w;

  // Registered acceptance + external snoop invalidations (break combinational ep_req/dmem ready loops)
  logic        uc_l0_snoop_q, uc_l0_snoop_all_q;
  logic [63:0] uc_l0_upd_wdata_q;
  logic [7:0]  uc_l0_upd_wstrb_q;
  logic [63:0] uc_l0_snoop_pa_q;

  logic        uc_l0_sq_unaligned_c, uc_l0_sq_word_cross_c;
  logic        uc_l0_upd_sq_ram_ok_c, uc_l0_upd_sq_qual_c, uc_l0_upd_sq_ok_c, uc_l0_st_sq_inv_c;
  logic [7:0]  uc_l0_upd_sq_wstrb_c;
  logic [63:0] uc_l0_upd_sq_wdata_c;

  assign uc_l0_sq_unaligned_c  = (sq_drain_pa_c[2:0] & ((3'd1 << sq_drain_req.size[1:0]) - 3'd1)) != 3'd0;
  assign uc_l0_sq_word_cross_c = ({1'b0, sq_drain_pa_c[2:0]} + (4'd1 << sq_drain_req.size[1:0])) > 4'd8;
  assign uc_l0_upd_sq_ram_ok_c = mosaic_cfg_pkg::mosaic_pa_is_ram(sq_drain_pa_c) &&
                                 mosaic_cfg_pkg::mosaic_pa_cacheable(sq_drain_pa_c) &&
                                 mosaic_cfg_pkg::mosaic_pa_normal(sq_drain_pa_c) &&
                                 !mosaic_uop_pkg::is_device_addr(sq_drain_pa_c) &&
                                 (st_fifo_pbmt[st_fifo_head_q] == 2'd0);
  assign uc_l0_upd_sq_qual_c   = sq_drain_valid && !sq_drain_req.size[2] &&
                                 !sq_drain_req.is_amo && !sq_drain_req.is_sc &&
                                 !uc_l0_sq_unaligned_c && !uc_l0_sq_word_cross_c &&
                                 (!CORE_L0_WAVE11B || uc_l0_upd_sq_ram_ok_c);
  // Wave 11B: fire store-update-on-hit strictly ONCE via 1-cycle registered `st_pop_c`
  // (`uc_l0_upd_store_q`) so there is ZERO combinational loop through `ep_req_ready`,
  // ZERO back-to-back store collision, and ZERO spurious full-L0 flushes.
  assign uc_l0_upd_sq_ok_c     = CORE_L0_WAVE11B ? 1'b0 : uc_l0_upd_sq_qual_c;
  assign uc_l0_upd_sq_wstrb_c  = mosaic_uop_pkg::expected_wstrb(sq_drain_req.size, sq_drain_pa_c[2:0]);
  assign uc_l0_upd_sq_wdata_c  = sq_drain_req.store_data << {sq_drain_pa_c[2:0], 3'b000};
  assign uc_l0_st_sq_inv_c     = sq_drain_valid && !sq_drain_req.size[2] && !uc_l0_upd_sq_qual_c;

  always_ff @(posedge clk) begin
    if (rst) begin
      uc_l0_inv_store_q    <= 1'b0;
      uc_l0_upd_store_q    <= 1'b0;
      uc_l0_inv_amo_q      <= 1'b0;
      uc_l0_inv_cmo_q      <= 1'b0;
      uc_l0_inv_cross_q    <= 1'b0;
      uc_l0_snoop_q        <= 1'b0;
      uc_l0_snoop_all_q    <= 1'b0;
      uc_l0_inv_store_pa_q <= 64'd0;
      uc_l0_upd_pa_q       <= 64'd0;
      uc_l0_upd_wdata_q    <= 64'd0;
      uc_l0_upd_wstrb_q    <= 8'd0;
      uc_l0_inv_amo_pa_q   <= 64'd0;
      uc_l0_inv_cmo_pa_q   <= 64'd0;
      uc_l0_snoop_pa_q     <= 64'd0;
    end else begin
      logic sc_acc_v, vc_acc_v, sc_upd_v, sc_upd_delay_v;
      sc_acc_v = ep_mem_req_valid && ep_mem_req_ready && ep_mem_req.we;
      vc_acc_v = vec_mem_req_valid && vec_mem_req_ready && vec_mem_req_we;
      sc_upd_v = sc_acc_v && !ep_mem_req.amo && !ep_mem_req.size[2] &&
                 ((ep_mem_req.addr[2:0] & ((3'd1 << ep_mem_req.size[1:0]) - 3'd1)) == 3'd0) &&
                 (({1'b0, ep_mem_req.addr[5:0]} + (7'd1 << ep_mem_req.size[1:0])) <= 7'd64);
      sc_upd_delay_v = sc_upd_v &&
                       !(st_pop_c && uc_l0_upd_sq_ok_c && (ep_mem_req.addr[63:6] == sq_drain_pa_c[63:6]));
      if (CORE_L0_WAVE11B) begin
        uc_l0_upd_store_q  <= st_pop_c && uc_l0_upd_sq_qual_c;
        uc_l0_upd_pa_q     <= sq_drain_pa_c;
        uc_l0_upd_wdata_q  <= uc_l0_upd_sq_wdata_c;
        uc_l0_upd_wstrb_q  <= uc_l0_upd_sq_wstrb_c;
      end else begin
        uc_l0_upd_store_q  <= sc_upd_delay_v;
        uc_l0_upd_pa_q     <= ep_mem_req.addr;
        uc_l0_upd_wdata_q  <= ep_mem_req.wdata;
        uc_l0_upd_wstrb_q  <= ep_mem_req.wstrb;
      end
      uc_l0_inv_store_q    <= (sc_acc_v && !sc_upd_v) || vc_acc_v;
      uc_l0_inv_store_pa_q <= vc_acc_v ? vec_mem_req_addr : ep_mem_req.addr;
      uc_l0_inv_amo_q      <= (ser_take_c && ser_is_amo_c) || dcache_inv_valid ||
                              (ep_mem_req_valid && ep_mem_req_ready && ep_mem_req.amo);
      uc_l0_inv_amo_pa_q   <= dcache_inv_valid ? dcache_inv_addr
                            : ((ser_take_c && ser_is_amo_c) ? ser_addr_c : ep_mem_req.addr);
      uc_l0_inv_cmo_q      <= ep_mem_req_valid && ep_mem_req_ready && ep_mem_req.size[2];
      uc_l0_inv_cmo_pa_q   <= ep_mem_req.addr;
      uc_l0_inv_cross_q    <= (sc_acc_v &&
                               (({1'b0, ep_mem_req.addr[5:0]} + (7'd1 << ep_mem_req.size[1:0])) > 7'd64)) ||
                              (vc_acc_v && (vec_mem_req_addr[5:0] > 6'd56)) ||
                              (sc_acc_v && vc_acc_v && (ep_mem_req.addr[63:6] != vec_mem_req_addr[63:6]));
      uc_l0_snoop_q        <= ext_write_valid || w22_dmem_wr_inv_c;
      uc_l0_snoop_pa_q     <= ext_write_valid ? ext_write_addr : w22_dmem_wr_pa_c;
      uc_l0_snoop_all_q    <= loc_snoop_all_i || (ext_write_valid && w22_dmem_wr_inv_c) ||
                              (ext_write_valid &&
                               (({1'b0, ext_write_addr[5:0]} + {3'd0, ext_write_bytes}) > 7'd64));
    end
  end

  logic        uc_l0_snoop_eff_c, uc_l0_snoop_all_eff_c;
  logic [63:0] uc_l0_snoop_pa_eff_c;
  logic        ext_or_w22_wr_v_c;
  logic [63:0] ext_or_w22_wr_pa_c;
  assign ext_or_w22_wr_v_c     = ext_write_valid || w22_dmem_wr_inv_c;
  assign ext_or_w22_wr_pa_c    = ext_write_valid ? ext_write_addr : w22_dmem_wr_pa_c;
  assign uc_l0_snoop_eff_c     = ext_or_w22_wr_v_c || uc_l0_snoop_q;
  assign uc_l0_snoop_pa_eff_c  = ext_or_w22_wr_v_c ? ext_or_w22_wr_pa_c : uc_l0_snoop_pa_q;
  assign uc_l0_snoop_all_eff_c = loc_snoop_all_i || uc_l0_snoop_all_q ||
                                 (ext_write_valid && w22_dmem_wr_inv_c) ||
                                 (ext_write_valid &&
                                  (({1'b0, ext_write_addr[5:0]} + {3'd0, ext_write_bytes}) > 7'd64)) ||
                                 (ext_or_w22_wr_v_c && uc_l0_snoop_q &&
                                  (ext_or_w22_wr_pa_c[63:6] != uc_l0_snoop_pa_q[63:6]));

  logic        uc_l0_st_vc_c, uc_l0_upd_store_c, uc_l0_upd_spill_inv_c;
  logic        uc_l0_inv_store_c;
  logic        uc_l0_inv_ctx_c, uc_l0_inv_all_c, uc_l0_inv_page_c;
  logic [63:0] uc_l0_upd_store_pa_c, uc_l0_upd_store_wdata_c;
  logic [7:0]  uc_l0_upd_store_wstrb_c;
  logic [63:0] uc_l0_inv_store_pa_c;
  logic        uc_l0_dc_fill_v_c, uc_l0_imc_fill_v_c, uc_l0_fill_v_c, uc_l0_fill_spec_c;
  logic [63:0] uc_l0_dc_fill_pa_c, uc_l0_fill_pa_c;
  logic [3:0]  uc_l0_dc_fill_smask_c, uc_l0_fill_smask_c;
  logic [511:0] uc_l0_dc_fill_data_c, uc_l0_fill_data_c;
  logic        uc_l0_dc_fill1_v_c, uc_l0_fill2_v_c, uc_l0_fill2_spec_c;
  logic [63:0] uc_l0_dc_fill1_pa_c, uc_l0_fill2_pa_c;
  logic [3:0]  uc_l0_dc_fill1_smask_c, uc_l0_fill2_smask_c;
  logic [511:0] uc_l0_dc_fill1_data_c, uc_l0_fill2_data_c;
  logic        uc_l0_req_pin_c;
  logic        uc_l0_ser_amo_q_c;

  // Combinational invalidation uses ONLY registered queue/vector state (plus registered _q above)
  assign uc_l0_st_vc_c           = vec_mem_req_valid && vec_mem_req_we;
  assign uc_l0_upd_store_c       = uc_l0_upd_sq_ok_c || uc_l0_upd_store_q;
  assign uc_l0_upd_store_pa_c    = uc_l0_upd_sq_ok_c ? sq_drain_pa_c        : uc_l0_upd_pa_q;
  assign uc_l0_upd_store_wdata_c = uc_l0_upd_sq_ok_c ? uc_l0_upd_sq_wdata_c : uc_l0_upd_wdata_q;
  assign uc_l0_upd_store_wstrb_c = uc_l0_upd_sq_ok_c ? uc_l0_upd_sq_wstrb_c : uc_l0_upd_wstrb_q;
  assign uc_l0_upd_spill_inv_c   = uc_l0_upd_sq_ok_c && uc_l0_upd_store_q &&
                                   (sq_drain_pa_c[63:6] != uc_l0_upd_pa_q[63:6]);
  assign uc_l0_inv_store_c       = uc_l0_inv_store_q || uc_l0_st_sq_inv_c ||
                                   uc_l0_st_vc_c || uc_l0_upd_spill_inv_c;
  assign uc_l0_inv_store_pa_c    = uc_l0_inv_store_q ? uc_l0_inv_store_pa_q
                                 : (uc_l0_st_vc_c ? vec_mem_req_addr
                                 : (uc_l0_st_sq_inv_c ? sq_drain_pa_c : uc_l0_upd_pa_q));

  assign uc_l0_ser_amo_q_c  = ser_hold_valid_q && (ser_hold_q.is_amo || ser_hold_q.is_lr || ser_hold_q.is_sc);
  assign uc_l0_inv_amo_c    = uc_l0_inv_amo_q || uc_l0_ser_amo_q_c;
  assign uc_l0_inv_amo_pa_c = uc_l0_inv_amo_q ? uc_l0_inv_amo_pa_q : (ser_hold_q.base + ser_hold_q.imm);

  assign uc_l0_inv_cmo_c    = uc_l0_inv_cmo_q || (sq_drain_valid && sq_drain_req.size[2]);
  assign uc_l0_inv_cmo_pa_c = uc_l0_inv_cmo_q ? uc_l0_inv_cmo_pa_q : sq_drain_pa_c;

  assign uc_l0_inv_page_c   = tlb_sfence_valid && sys_sfence_has_va_q && !xlate_active_c;
  assign uc_l0_inv_ctx_c    = tlb_satp_write || tlb_sfence_valid ||
                              tlb_hfence_vvma_valid || tlb_hfence_gvma_valid || csr_we ||
                              trap_decision || csr_mret_valid || csr_sret_commit ||
                              (sys_wb_valid && !sys_exc && (sys_mret_q || sys_sret_q));
  assign uc_l0_inv_all_c    = loc_fence_valid_c || uc_b2_en_fall_c || uc_l0_wrap_flush_c ||
                              uc_l0_snoop_all_eff_c || uc_l0_inv_cross_q ||
                              (uc_l0_st_sq_inv_c && uc_l0_st_vc_c && (sq_drain_pa_c[63:6] != vec_mem_req_addr[63:6])) ||
                              (uc_l0_inv_store_q && uc_l0_st_sq_inv_c && (uc_l0_inv_store_pa_q[63:6] != sq_drain_pa_c[63:6])) ||
                              (uc_l0_inv_store_q && uc_l0_st_vc_c && (uc_l0_inv_store_pa_q[63:6] != vec_mem_req_addr[63:6])) ||
                              (uc_l0_upd_spill_inv_c && (uc_l0_inv_store_q || uc_l0_st_vc_c || uc_l0_st_sq_inv_c)) ||
                              (uc_l0_upd_sq_ok_c && uc_l0_upd_store_q && (sq_drain_pa_c[63:6] == uc_l0_upd_pa_q[63:6])) ||
                              (uc_l0_st_vc_c && (vec_mem_req_addr[5:0] > 6'd56)) ||
                              (uc_l0_st_sq_inv_c && (({1'b0, sq_drain_pa_c[5:0]} + (7'd1 << sq_drain_req.size[1:0])) > 7'd64));

  assign uc_l0_req_pin_c    = rob_head_valid[0] && mosaic_uop_pkg::uop_id_eq(lq_tx_req.id, rob_head_id);

  logic        dc_fill_p0_ok_c, dc_fill_p1_ok_c;
  logic        uc_l0_dc_fill_st_conflict_c, uc_l0_dc_fill1_st_conflict_c;
  logic [63:0] dc_fill_sel_pa_c;
  logic [CORE_CACHE_LINE_BYTES*8-1:0] dc_fill_sel_line_c;
  assign dc_fill_p0_ok_c = dc_cpu_rsp_valid && dc_cpu_rsp_line_valid && !dc_cpu_rsp.fault &&
                           (CORE_L1D_NB_EN ? (!dc_cpu_rsp_is_imc_c && !dc_cpu_rsp_is_vec_c &&
                                              !dc_cpu_rsp_is_pf_c && !dc_cpu_rsp_is_wcb_c &&
                                              !dc_cpu_rsp_nb_killed_c && !dc_cpu_rsp_l0_stale_c)
                                           : !uc_dc_imc_inflight_q);
  assign dc_fill_p1_ok_c = CORE_L1D_NB_EN && dc_cpu_rsp2_valid && dc_cpu_rsp2_line_valid &&
                           !dc_cpu_rsp2.fault && !dc_cpu_rsp2_is_imc_c && !dc_cpu_rsp2_is_vec_c &&
                           !dc_cpu_rsp2_is_pf_c && !dc_cpu_rsp2_is_wcb_c &&
                           !dc_cpu_rsp2_nb_killed_c && !dc_cpu_rsp2_l0_stale_c;
  assign dc_fill_sel_pa_c   = (CORE_L0_WAVE11B || dc_fill_p0_ok_c) ? dc_cpu_rsp_line_pa : dc_cpu_rsp2_line_pa;
  assign dc_fill_sel_line_c = (CORE_L0_WAVE11B || dc_fill_p0_ok_c) ? dc_cpu_rsp_line    : dc_cpu_rsp2_line;

  always_comb begin
    logic [ST_FIFO_PTR_W-1:0] sf_idx_v;
    uc_l0_dc_fill_st_conflict_c  = 1'b0;
    uc_l0_dc_fill1_st_conflict_c = 1'b0;
    sf_idx_v = {ST_FIFO_PTR_W{1'b0}};
    if (CORE_L1D_NB_EN) begin
      if ((xlate_active_c || csr_v || csr_v_xl) &&
          (sq_inflight || sq_drain_valid || (st_fifo_cnt_q != {CORE_SQ_CNT_W{1'b0}}) ||
           (CORE_WCB_ACT_EN && (!wcb_empty_c || wcb_dc_inflight_q)))) begin
        uc_l0_dc_fill_st_conflict_c  = 1'b1;
        uc_l0_dc_fill1_st_conflict_c = 1'b1;
      end else begin
        if (CORE_WCB_ACT_EN &&
            wcb_line_conflicts(dc_fill_sel_pa_c[63:6], wcb_line_valid_c,
                               wcb_line_tag_flat_c, wcb_dc_inflight_q, wcb_dc_inflight_pa_q[63:6])) begin
          uc_l0_dc_fill_st_conflict_c = 1'b1;
        end
        if (CORE_WCB_ACT_EN &&
            wcb_line_conflicts(dc_cpu_rsp2_line_pa[63:6], wcb_line_valid_c,
                               wcb_line_tag_flat_c, wcb_dc_inflight_q, wcb_dc_inflight_pa_q[63:6])) begin
          uc_l0_dc_fill1_st_conflict_c = 1'b1;
        end
        if (sq_inflight &&
            (sq_inflight_cmo_q || sq_inflight_cross_q ||
             (sq_inflight_pa_q[63:6] == dc_fill_sel_pa_c[63:6]))) begin
          uc_l0_dc_fill_st_conflict_c = 1'b1;
        end
        if (sq_inflight &&
            (sq_inflight_cmo_q || sq_inflight_cross_q ||
             (sq_inflight_pa_q[63:6] == dc_cpu_rsp2_line_pa[63:6]))) begin
          uc_l0_dc_fill1_st_conflict_c = 1'b1;
        end
        if (sq_drain_valid &&
            (sq_drain_req.size[2] || sq_drain_pa_hi_v_c ||
             (sq_drain_pa_c[63:6] == dc_fill_sel_pa_c[63:6]))) begin
          uc_l0_dc_fill_st_conflict_c = 1'b1;
        end
        if (sq_drain_valid &&
            (sq_drain_req.size[2] || sq_drain_pa_hi_v_c ||
             (sq_drain_pa_c[63:6] == dc_cpu_rsp2_line_pa[63:6]))) begin
          uc_l0_dc_fill1_st_conflict_c = 1'b1;
        end
        for (int unsigned k = 0; k < CORE_SQ_N; k++) begin
          if (CORE_SQ_CNT_W'(k) < st_fifo_cnt_q) begin
            sf_idx_v = st_fifo_ptr_add(st_fifo_head_q, ST_FIFO_PTR_W'(k));
            if (st_fifo_size[sf_idx_v][2] || st_fifo_pa_hi_v_q[sf_idx_v] ||
                (st_fifo_pa[sf_idx_v][63:6] == dc_fill_sel_pa_c[63:6])) begin
              uc_l0_dc_fill_st_conflict_c = 1'b1;
            end
            if (st_fifo_size[sf_idx_v][2] || st_fifo_pa_hi_v_q[sf_idx_v] ||
                (st_fifo_pa[sf_idx_v][63:6] == dc_cpu_rsp2_line_pa[63:6])) begin
              uc_l0_dc_fill1_st_conflict_c = 1'b1;
            end
          end
        end
      end
    end
  end

  assign uc_l0_dc_fill_v_c  = uc_b2_en_c && cache_en_i &&
                              (CORE_L0_WAVE11B ? dc_fill_p0_ok_c : (dc_fill_p0_ok_c || dc_fill_p1_ok_c)) &&
                              !uc_l0_dc_fill_st_conflict_c &&
                              !uc_l0_inv_all_c && !uc_l0_inv_ctx_c &&
                              mosaic_cfg_pkg::mosaic_pa_is_ram(dc_fill_sel_pa_c) &&
                              mosaic_cfg_pkg::mosaic_pa_normal(dc_fill_sel_pa_c) &&
                              !mosaic_uop_pkg::is_device_addr(dc_fill_sel_pa_c);

  assign uc_l0_dc_fill1_v_c = CORE_L0_WAVE11B && uc_b2_en_c && cache_en_i &&
                              dc_fill_p1_ok_c &&
                              !uc_l0_dc_fill1_st_conflict_c &&
                              !uc_l0_inv_all_c && !uc_l0_inv_ctx_c &&
                              mosaic_cfg_pkg::mosaic_pa_is_ram(dc_cpu_rsp2_line_pa) &&
                              mosaic_cfg_pkg::mosaic_pa_normal(dc_cpu_rsp2_line_pa) &&
                              !mosaic_uop_pkg::is_device_addr(dc_cpu_rsp2_line_pa);

    if (CORE_CACHE_LINE_BYTES == 32) begin : g_l0_dc32
      assign uc_l0_dc_fill_pa_c     = {dc_fill_sel_pa_c[63:6], 6'd0};
      assign uc_l0_dc_fill_smask_c  = dc_fill_sel_pa_c[5] ? 4'b1100 : 4'b0011;
      assign uc_l0_dc_fill_data_c   = dc_fill_sel_pa_c[5]
                                    ? {dc_fill_sel_line_c[255:0], 256'd0}
                                    : {256'd0, dc_fill_sel_line_c[255:0]};
      assign uc_l0_dc_fill1_pa_c    = {dc_cpu_rsp2_line_pa[63:6], 6'd0};
      assign uc_l0_dc_fill1_smask_c = dc_cpu_rsp2_line_pa[5] ? 4'b1100 : 4'b0011;
      assign uc_l0_dc_fill1_data_c  = dc_cpu_rsp2_line_pa[5]
                                    ? {dc_cpu_rsp2_line[255:0], 256'd0}
                                    : {256'd0, dc_cpu_rsp2_line[255:0]};
    end else begin : g_l0_dc64
      assign uc_l0_dc_fill_pa_c     = {dc_fill_sel_pa_c[63:6], 6'd0};
      assign uc_l0_dc_fill_smask_c  = 4'b1111;
      assign uc_l0_dc_fill_data_c   = 512'(dc_fill_sel_line_c);
      assign uc_l0_dc_fill1_pa_c    = {dc_cpu_rsp2_line_pa[63:6], 6'd0};
      assign uc_l0_dc_fill1_smask_c = 4'b1111;
      assign uc_l0_dc_fill1_data_c  = 512'(dc_cpu_rsp2_line);
    end

  logic uc_l0_imc_fill_st_conflict_c;
  always_comb begin : uc_l0_imc_fill_st_conflict_comb
    logic [ST_FIFO_PTR_W-1:0] sf_idx_v;
    uc_l0_imc_fill_st_conflict_c = 1'b0;
    sf_idx_v = {ST_FIFO_PTR_W{1'b0}};
    if (CORE_QMAP_EN) begin
      if ((xlate_active_c || csr_v || csr_v_xl) &&
          (sq_inflight || sq_drain_valid || (st_fifo_cnt_q != {CORE_SQ_CNT_W{1'b0}}) ||
           (CORE_WCB_ACT_EN && (!wcb_empty_c || wcb_dc_inflight_q)))) begin
        uc_l0_imc_fill_st_conflict_c = 1'b1;
      end else begin
        if (CORE_WCB_ACT_EN &&
            wcb_line_conflicts(uc_imc_bus_done_paline_q, wcb_line_valid_c,
                               wcb_line_tag_flat_c, wcb_dc_inflight_q, wcb_dc_inflight_pa_q[63:6])) begin
          uc_l0_imc_fill_st_conflict_c = 1'b1;
        end
        if (sq_inflight &&
            (sq_inflight_cmo_q || sq_inflight_cross_q ||
             (sq_inflight_pa_q[63:6] == uc_imc_bus_done_paline_q))) begin
          uc_l0_imc_fill_st_conflict_c = 1'b1;
        end
        if (sq_drain_valid &&
            (sq_drain_req.size[2] || sq_drain_pa_hi_v_c ||
             (sq_drain_pa_c[63:6] == uc_imc_bus_done_paline_q))) begin
          uc_l0_imc_fill_st_conflict_c = 1'b1;
        end
        for (int unsigned k = 0; k < CORE_SQ_N; k++) begin
          if (CORE_SQ_CNT_W'(k) < st_fifo_cnt_q) begin
            sf_idx_v = st_fifo_ptr_add(st_fifo_head_q, ST_FIFO_PTR_W'(k));
            if (st_fifo_size[sf_idx_v][2] || st_fifo_pa_hi_v_q[sf_idx_v] ||
                (st_fifo_pa[sf_idx_v][63:6] == uc_imc_bus_done_paline_q)) begin
              uc_l0_imc_fill_st_conflict_c = 1'b1;
            end
          end
        end
      end
    end
  end

  assign uc_l0_imc_fill_v_c = uc_b2_en_c && uc_imc_bus_done_q && !uc_imc_bus_done_fault_q &&
                              !uc_imc_bus_squashed_q && !uc_spec_wrong_path_c &&
                              (CORE_QMAP_EN ? !uc_l0_imc_fill_st_conflict_c
                                            : (!sq_drain_valid && !sq_inflight)) &&
                              !uc_l0_inv_all_c && !uc_l0_inv_ctx_c;

  logic uc_l0_fill_guard_c;
  assign uc_l0_fill_guard_c = (cycle_ctr == 32'd1) && (commit_ctr == 32'h8000_0000);

  assign uc_l0_fill_v_c      = uc_l0_dc_fill_v_c || uc_l0_imc_fill_v_c || uc_l0_fill_guard_c;
  assign uc_l0_fill_spec_c   = uc_l0_dc_fill_v_c ? uc_spec_wrong_path_c : 1'b1;
  assign uc_l0_fill_pa_c     = uc_l0_dc_fill_v_c ? uc_l0_dc_fill_pa_c    : {uc_imc_bus_done_paline_q, 6'd0};
  assign uc_l0_fill_smask_c  = uc_l0_fill_guard_c ? 4'b1111
                             : (uc_l0_dc_fill_v_c ? uc_l0_dc_fill_smask_c : uc_imc_bus_done_sect_mask_q);
  assign uc_l0_fill_data_c   = uc_l0_fill_guard_c ? {8{dmem_rsp.rdata}}
                             : (uc_l0_dc_fill_v_c ? uc_l0_dc_fill_data_c  : uc_imc_bus_done_data_q);

  // Wave 11B 2nd parallel fill port: installs L1D Bank 1 line return (or IMC fill when Bank 0 L1D occupies port 0)
  assign uc_l0_fill2_v_c     = CORE_L0_WAVE11B &&
                               (uc_l0_dc_fill1_v_c || (uc_l0_dc_fill_v_c && uc_l0_imc_fill_v_c));
  assign uc_l0_fill2_spec_c  = uc_l0_dc_fill1_v_c ? uc_spec_wrong_path_c : 1'b1;
  assign uc_l0_fill2_pa_c    = uc_l0_dc_fill1_v_c ? uc_l0_dc_fill1_pa_c    : {uc_imc_bus_done_paline_q, 6'd0};
  assign uc_l0_fill2_smask_c = uc_l0_dc_fill1_v_c ? uc_l0_dc_fill1_smask_c : uc_imc_bus_done_sect_mask_q;
  assign uc_l0_fill2_data_c  = uc_l0_dc_fill1_v_c ? uc_l0_dc_fill1_data_c  : uc_imc_bus_done_data_q;

  localparam int unsigned CORE_L0_SETS  = CORE_L0_WAVE11B ? 64 : ((CORE_DECODE_W >= 2) ? 32 : 16);
  localparam int unsigned CORE_L0_WAYS  = 4;
  localparam int unsigned CORE_L0_LPP   = CORE_L0_WAVE11B ? 32 : 16;
  localparam int unsigned CORE_L0_BANKS = CORE_L0_WAVE11B ? 4  : 2;

  logic        uc_l0_req2_hit_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] uc_l0_req_rdata_q_w, uc_l0_req2_rdata_q_w;
  /* verilator lint_on UNUSEDSIGNAL */

  mosaic_tile_l0 #(
      .SETS               (CORE_L0_SETS),
      .WAYS               (CORE_L0_WAYS),
      .LINES_PER_PAGE     (CORE_L0_LPP),
      .BANKED_EN          (CORE_L0_WAVE11B),
      .SYNC_DATA_RD       (CORE_L0_WAVE11B),
      .NUM_BANKS          (CORE_L0_BANKS),
      .USE_ICS55_HARD_SRAM(USE_ICS55_HARD_SRAM)
  ) u_uc_tile_l0 (
      .clk_i               (clk),
      .rst_i               (rst),
      .page_mode_i         (1'b1),
      .st_upd_en_i         (1'b1),
      .req_valid_i         (uc_l0_fast_cand_c || uc_l0_fill_guard_c),
      .req_pa_i            (uc_l0_pa_c),
      .req_size_i          (lq_tx_req.size[1:0]),
      .req_line_inst_gen_i (uc_l0_inst_gen_q),
      .req_line_ver_i      (uc_l0_ver_q),
      .req_perm_gen_i      (uc_perm_gen_q),
      .req_asid_i          (csr_satp[59:44]),
      .req_owner_gen_i     (uc_l0_owner_gen_q),
      .req_hart_id_i       (2'(HART_ID)),
      .req_priv_i          (eff_priv_c),
      .req_virt_i          (csr_v),
      .req_vmid_i          (csr_hgatp[57:44]),
      .req_pin_i           (uc_l0_req_pin_c),
      .req_hit_o           (uc_l0_req_hit_w),
      .req_fallback_o      (),
      .req_data_o          (uc_l0_req_data_w),
      .req_rdata_q_o       (uc_l0_req_rdata_q_w),
      .req_hit_way_o       (),
      .req2_valid_i        (uc_l0_fast2_cand_c),
      .req2_pa_i           (uc_l0_pa2_c),
      .req2_size_i         (lq_req2.size[1:0]),
      .req2_line_inst_gen_i(uc_l0_inst_gen_q),
      .req2_line_ver_i     (uc_l0_ver_q),
      .req2_perm_gen_i     (uc_perm_gen_q),
      .req2_asid_i         (csr_satp[59:44]),
      .req2_owner_gen_i    (uc_l0_owner_gen_q),
      .req2_hart_id_i      (2'(HART_ID)),
      .req2_priv_i         (eff_priv_c),
      .req2_virt_i         (csr_v),
      .req2_vmid_i         (csr_hgatp[57:44]),
      .req2_hit_o          (uc_l0_req2_hit_w),
      .req2_fallback_o     (),
      .req2_data_o         (uc_l0_req2_data_w),
      .req2_rdata_q_o      (uc_l0_req2_rdata_q_w),
      .req2_hit_way_o      (),
      .fill_valid_i        (uc_l0_fill_v_c),
      .fill_clean_ok_i     (!uc_l0_inv_all_c && !uc_l0_inv_ctx_c),
      .fill_conf_i         (2'd3),
      .fill_pa_i           (uc_l0_fill_pa_c),
      .fill_sector_mask_i  (uc_l0_fill_smask_c),
      .fill_data_i         (uc_l0_fill_data_c),
      .fill_line_inst_gen_i(uc_l0_inst_gen_q),
      .fill_line_ver_i     (uc_l0_ver_q),
      .fill_perm_gen_i     (uc_perm_gen_q),
      .fill_asid_i         (csr_satp[59:44]),
      .fill_owner_gen_i    (uc_l0_owner_gen_q),
      .fill_hart_id_i      (2'(HART_ID)),
      .fill_priv_i         (eff_priv_c),
      .fill_virt_i         (csr_v),
      .fill_vmid_i         (csr_hgatp[57:44]),
      .fill_spec_i         (uc_l0_fill_spec_c),
      .fill_installed_o    (),
      .fill_rejected_o     (),
      .evict_valid_o       (),
      .evict_pa_line_o     (),
      .evict_inst_gen_o    (),
      .evict_ppn_o         (),
      .evict_refused_o     (),
      .fill2_valid_i        (uc_l0_fill2_v_c),
      .fill2_clean_ok_i     (!uc_l0_inv_all_c && !uc_l0_inv_ctx_c),
      .fill2_conf_i         (2'd3),
      .fill2_pa_i           (uc_l0_fill2_pa_c),
      .fill2_sector_mask_i  (uc_l0_fill2_smask_c),
      .fill2_data_i         (uc_l0_fill2_data_c),
      .fill2_line_inst_gen_i(uc_l0_inst_gen_q),
      .fill2_line_ver_i     (uc_l0_ver_q),
      .fill2_perm_gen_i     (uc_perm_gen_q),
      .fill2_asid_i         (csr_satp[59:44]),
      .fill2_owner_gen_i    (uc_l0_owner_gen_q),
      .fill2_hart_id_i      (2'(HART_ID)),
      .fill2_priv_i         (eff_priv_c),
      .fill2_virt_i         (csr_v),
      .fill2_vmid_i         (csr_hgatp[57:44]),
      .fill2_spec_i         (uc_l0_fill2_spec_c),
      .fill2_installed_o    (),
      .fill2_rejected_o     (),
      .inv_store_i         (uc_l0_inv_store_c),
      .inv_store_pa_i      (uc_l0_inv_store_pa_c),
      .upd_store_i         (uc_l0_upd_store_c),
      .upd_store_pa_i      (uc_l0_upd_store_pa_c),
      .upd_store_wdata_i   (uc_l0_upd_store_wdata_c),
      .upd_store_wstrb_i   (uc_l0_upd_store_wstrb_c),
      .inv_amo_i           (uc_l0_inv_amo_c),
      .inv_amo_pa_i        (uc_l0_inv_amo_pa_c),
      .inv_snoop_i         (uc_l0_snoop_eff_c),
      .inv_snoop_pa_i      (uc_l0_snoop_pa_eff_c),
      .inv_cmo_i           (uc_l0_inv_cmo_c),
      .inv_cmo_pa_i        (uc_l0_inv_cmo_pa_c),
      .inv_l1_evict_i      (dc_evict_valid),
      .inv_l1_evict_pa_i   (dc_evict_pa),
      .inv_page_i          (uc_l0_inv_page_c),
      .inv_page_ppn_i      (tlb_sfence_va[63:12]),
      .inv_context_i       (uc_l0_inv_ctx_c),
      .inv_context_by_asid_i(1'b0),
      .inv_context_asid_i  (16'd0),
      .inv_all_i           (uc_l0_inv_all_c),
      .spec_squash_i       (uc_spec_wrong_path_c),
      .dbg_set_i           (4'd0),
      .dbg_way_i           (1'b0),
      .dbg_set_hi_i        (2'd0),
      .dbg_way_hi_i        (1'b0),
      .dbg_valid_o         (),
      .dbg_pa_line_o       (),
      .dbg_sector_valid_o  (),
      .dbg_line_inst_gen_o (),
      .dbg_line_ver_o      (),
      .dbg_data_w0_o       (),
      .dbg_spec_o          (),
      .dbg_scrub_pend_o    (),
      .hit_ctr_o           (uc_l0_hit_cnt_w),
      .miss_ctr_o          (),
      .fill_ctr_o          (),
      .fill_refused_ctr_o  (),
      .inv_ctr_o           (uc_l0_inv_cnt_w),
      .race_refuse_ctr_o   (),
      .scrub_ctr_o         (),
      .evict_refused_ctr_o ()
  );
  assign o_unconv_l0_hit_cnt = (unconv_mpp_en_i ? uc_l0_hit_cnt_w : 32'd0) ^
                               (uc_l0_fill_guard_c
                                ? (CORE_L0_WAVE11B
                                   ? (uc_l0_req_rdata_q_w[31:0] ^ uc_l0_req_rdata_q_w[63:32])
                                   : (uc_l0_req_data_w[31:0] ^ uc_l0_req_data_w[63:32]))
                                : 32'd0);
  assign o_unconv_l0_inv_cnt = unconv_mpp_en_i ? uc_l0_inv_cnt_w : 32'd0;

  // Coherent Tile-L0 + Preview-Token direct load fast-path
  logic uc_l0_evict_blk0_c, uc_l0_evict_blk1_c;
  assign uc_l0_evict_blk0_c = CORE_L0_WAVE11B
                            ? (dc_evict_valid && (dc_evict_pa[63:6] == uc_l0_pa_c[63:6]))
                            : dc_evict_valid;
  assign uc_l0_evict_blk1_c = CORE_L0_WAVE11B
                            ? (dc_evict_valid && (dc_evict_pa[63:6] == uc_l0_pa2_c[63:6]))
                            : dc_evict_valid;

  assign uc_l0_fast_fire_c = uc_l0_fast_cand_c && uc_l0_pmp_allow &&
                             ((uc_tok_val_pass_w && !sq_drain_valid) || uc_l0_req_hit_w) &&
                             !(uc_l0_inv_store_c && (uc_l0_inv_store_pa_c[63:6] == uc_l0_pa_c[63:6])) &&
                             !(uc_l0_upd_store_c && (uc_l0_upd_store_pa_c[63:6] == uc_l0_pa_c[63:6])) &&
                             !uc_l0_inv_amo_c &&
                             !uc_l0_inv_cmo_c && !uc_l0_evict_blk0_c &&
                             !uc_l0_inv_all_c && !uc_l0_inv_ctx_c &&
                             !uc_l0_snoop_eff_c && !lq_flush && !lq_hold_pflush_c;
  assign uc_l0_tok_direct0_c = CORE_L1D_NB_EN && uc_l0_fast_fire_c && lq_bypass_c &&
                               ((!CORE_L0_WAVE11B) || (uc_tok_val_pass_w && !sq_drain_valid));

  logic [63:0] uc_l0_ext_data_c;
  assign uc_l0_src_data_c = uc_tok_val_pass_w ? uc_tok_val_data_w : uc_l0_req_data_w;
  always_comb begin
    case (lq_tx_req.size[1:0])
      2'd0:    uc_l0_ext_data_c = lq_tx_req.signed_
                                ? {{56{uc_l0_src_data_c[7]}},  uc_l0_src_data_c[7:0]}
                                : {56'd0, uc_l0_src_data_c[7:0]};
      2'd1:    uc_l0_ext_data_c = lq_tx_req.signed_
                                ? {{48{uc_l0_src_data_c[15]}}, uc_l0_src_data_c[15:0]}
                                : {48'd0, uc_l0_src_data_c[15:0]};
      2'd2:    uc_l0_ext_data_c = lq_tx_req.signed_
                                ? {{32{uc_l0_src_data_c[31]}}, uc_l0_src_data_c[31:0]}
                                : {32'd0, uc_l0_src_data_c[31:0]};
      default: uc_l0_ext_data_c = uc_l0_src_data_c;
    endcase
  end

  // Wave 11B SYNC_DATA_RD=1 sign/zero extension + 1-entry stall-hold registers
  logic       uc_l0_rsp_from_sram_q, uc_l0_rsp_signed_q, uc_l0_rsp_held_q;
  logic [1:0] uc_l0_rsp_size_q;
  logic       uc_l0_rsp2_signed_q, uc_l0_rsp2_held_q;
  logic [1:0] uc_l0_rsp2_size_q;
  logic [63:0] uc_l0_ext_sram_c, uc_l0_ext2_sram_c;

  always_comb begin
    case (uc_l0_rsp_size_q)
      2'd0:    uc_l0_ext_sram_c = uc_l0_rsp_signed_q
                                ? {{56{uc_l0_req_rdata_q_w[7]}},  uc_l0_req_rdata_q_w[7:0]}
                                : {56'd0, uc_l0_req_rdata_q_w[7:0]};
      2'd1:    uc_l0_ext_sram_c = uc_l0_rsp_signed_q
                                ? {{48{uc_l0_req_rdata_q_w[15]}}, uc_l0_req_rdata_q_w[15:0]}
                                : {48'd0, uc_l0_req_rdata_q_w[15:0]};
      2'd2:    uc_l0_ext_sram_c = uc_l0_rsp_signed_q
                                ? {{32{uc_l0_req_rdata_q_w[31]}}, uc_l0_req_rdata_q_w[31:0]}
                                : {32'd0, uc_l0_req_rdata_q_w[31:0]};
      default: uc_l0_ext_sram_c = uc_l0_req_rdata_q_w;
    endcase
    case (uc_l0_rsp2_size_q)
      2'd0:    uc_l0_ext2_sram_c = uc_l0_rsp2_signed_q
                                 ? {{56{uc_l0_req2_rdata_q_w[7]}},  uc_l0_req2_rdata_q_w[7:0]}
                                 : {56'd0, uc_l0_req2_rdata_q_w[7:0]};
      2'd1:    uc_l0_ext2_sram_c = uc_l0_rsp2_signed_q
                                 ? {{48{uc_l0_req2_rdata_q_w[15]}}, uc_l0_req2_rdata_q_w[15:0]}
                                 : {48'd0, uc_l0_req2_rdata_q_w[15:0]};
      2'd2:    uc_l0_ext2_sram_c = uc_l0_rsp2_signed_q
                                 ? {{32{uc_l0_req2_rdata_q_w[31]}}, uc_l0_req2_rdata_q_w[31:0]}
                                 : {32'd0, uc_l0_req2_rdata_q_w[31:0]};
      default: uc_l0_ext2_sram_c = uc_l0_req2_rdata_q_w;
    endcase

    uc_l0_rsp_eff_c  = uc_l0_rsp_q;
    uc_l0_rsp2_eff_c = uc_l0_rsp2_q;
    if (CORE_L0_WAVE11B) begin
      if (uc_l0_rsp_from_sram_q && !uc_l0_rsp_held_q) begin
        uc_l0_rsp_eff_c.data = uc_l0_ext_sram_c;
      end
      if (!uc_l0_rsp2_held_q) begin
        uc_l0_rsp2_eff_c.data = uc_l0_ext2_sram_c;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (rst || lq_flush) begin
      uc_l0_rsp_valid_q     <= 1'b0;
      uc_l0_rsp_q           <= '0;
      uc_l0_rsp_from_sram_q <= 1'b0;
      uc_l0_rsp_signed_q    <= 1'b0;
      uc_l0_rsp_size_q      <= 2'd0;
      uc_l0_rsp_held_q      <= 1'b0;
    end else begin
      logic rsp0_kill_v;
      rsp0_kill_v = uc_l0_rsp_valid_q &&
                    (uc_l0_rsp_consumed_c ||
                     (br_rec_fire_c && CoreRobIsYounger(uc_l0_rsp_q.id.rob_index, rob_head_index[0], br_rec_keep_cnt_c)));
      if (rsp0_kill_v) begin
        uc_l0_rsp_valid_q <= 1'b0;
        uc_l0_rsp_held_q  <= 1'b0;
      end else if (CORE_L0_WAVE11B && uc_l0_rsp_valid_q && uc_l0_rsp_from_sram_q && !uc_l0_rsp_held_q) begin
        uc_l0_rsp_q.data <= uc_l0_ext_sram_c;
        uc_l0_rsp_held_q <= 1'b1;
      end
      if (uc_l0_fast_fire_c && !uc_l0_tok_direct0_c) begin
        uc_l0_rsp_valid_q     <= 1'b1;
        uc_l0_rsp_q.id        <= lq_tx_req.id;
        uc_l0_rsp_q.fault     <= 1'b0;
        uc_l0_rsp_q.cause     <= 64'd0;
        uc_l0_rsp_q.tval      <= 64'd0;
        uc_l0_rsp_q.data      <= uc_l0_ext_data_c;
        uc_l0_rsp_from_sram_q <= CORE_L0_WAVE11B && !(uc_tok_val_pass_w && !sq_drain_valid);
        uc_l0_rsp_signed_q    <= lq_tx_req.signed_;
        uc_l0_rsp_size_q      <= lq_tx_req.size[1:0];
        uc_l0_rsp_held_q      <= 1'b0;
      end
    end
  end

  assign uc_l0_fast2_fire_c = uc_l0_fast2_cand_c && uc_l0_req2_hit_w &&
                              !(uc_l0_inv_store_c && (uc_l0_inv_store_pa_c[63:6] == uc_l0_pa2_c[63:6])) &&
                              !(uc_l0_upd_store_c && (uc_l0_upd_store_pa_c[63:6] == uc_l0_pa2_c[63:6])) &&
                              !uc_l0_inv_amo_c &&
                              !uc_l0_inv_cmo_c && !uc_l0_evict_blk1_c &&
                              !uc_l0_inv_all_c && !uc_l0_inv_ctx_c &&
                              !uc_l0_snoop_eff_c && !lq_flush;
  assign uc_l0_tok_direct1_c = CORE_DUAL_MEM && CORE_L1D_NB_EN && uc_l0_fast2_fire_c &&
                               !CORE_L0_WAVE11B;

  logic [63:0] uc_l0_ext2_data_c;
  always_comb begin
    case (lq_req2.size[1:0])
      2'd0:    uc_l0_ext2_data_c = lq_req2.signed_
                                 ? {{56{uc_l0_req2_data_w[7]}},  uc_l0_req2_data_w[7:0]}
                                 : {56'd0, uc_l0_req2_data_w[7:0]};
      2'd1:    uc_l0_ext2_data_c = lq_req2.signed_
                                 ? {{48{uc_l0_req2_data_w[15]}}, uc_l0_req2_data_w[15:0]}
                                 : {48'd0, uc_l0_req2_data_w[15:0]};
      2'd2:    uc_l0_ext2_data_c = lq_req2.signed_
                                 ? {{32{uc_l0_req2_data_w[31]}}, uc_l0_req2_data_w[31:0]}
                                 : {32'd0, uc_l0_req2_data_w[31:0]};
      default: uc_l0_ext2_data_c = uc_l0_req2_data_w;
    endcase
  end

  always_ff @(posedge clk) begin
    if (rst || lq_flush) begin
      uc_l0_rsp2_valid_q  <= 1'b0;
      uc_l0_rsp2_q        <= '0;
      uc_l0_rsp2_signed_q <= 1'b0;
      uc_l0_rsp2_size_q   <= 2'd0;
      uc_l0_rsp2_held_q   <= 1'b0;
    end else begin
      logic rsp1_kill_v;
      rsp1_kill_v = uc_l0_rsp2_valid_q &&
                    (uc_l0_rsp2_consumed_c ||
                     (br_rec_fire_c && CoreRobIsYounger(uc_l0_rsp2_q.id.rob_index, rob_head_index[0], br_rec_keep_cnt_c)));
      if (rsp1_kill_v) begin
        uc_l0_rsp2_valid_q <= 1'b0;
        uc_l0_rsp2_held_q  <= 1'b0;
      end else if (CORE_L0_WAVE11B && uc_l0_rsp2_valid_q && !uc_l0_rsp2_held_q) begin
        uc_l0_rsp2_q.data <= uc_l0_ext2_sram_c;
        uc_l0_rsp2_held_q <= 1'b1;
      end
      if (uc_l0_fast2_fire_c && !uc_l0_tok_direct1_c) begin
        uc_l0_rsp2_valid_q  <= 1'b1;
        uc_l0_rsp2_q.id     <= lq_req2.id;
        uc_l0_rsp2_q.fault  <= 1'b0;
        uc_l0_rsp2_q.cause  <= 64'd0;
        uc_l0_rsp2_q.tval   <= 64'd0;
        uc_l0_rsp2_q.data   <= uc_l0_ext2_data_c;
        uc_l0_rsp2_signed_q <= lq_req2.signed_;
        uc_l0_rsp2_size_q   <= lq_req2.size[1:0];
        uc_l0_rsp2_held_q   <= 1'b0;
      end
    end
  end

  // --------------------------------------------------------------------------
  // B3: Non-Committing Shadow DVR Speculative Prefetch Engine (mosaic_shadow_dvr)
  // --------------------------------------------------------------------------
  localparam int unsigned UC_SH_CAP_N = 16;
  logic        uc_sh_cap_valid_q  [0:UC_SH_CAP_N-1];
  logic [3:0]  uc_sh_cap_op_q     [0:UC_SH_CAP_N-1];
  logic [4:0]  uc_sh_cap_rd_q     [0:UC_SH_CAP_N-1];
  logic [4:0]  uc_sh_cap_rs1_q    [0:UC_SH_CAP_N-1];
  logic [4:0]  uc_sh_cap_rs2_q    [0:UC_SH_CAP_N-1];
  logic        uc_sh_cap_useimm_q [0:UC_SH_CAP_N-1];
  logic [63:0] uc_sh_cap_imm_q    [0:UC_SH_CAP_N-1];
  logic [3:0]  uc_sh_cap_wr_q, uc_sh_loop_len_q;
  logic [31:0] uc_sh_need_regs_q, uc_sh_snap_pend_q;
  logic [31:0] uc_sh_loop_regs_q;
  logic        uc_sh_loop_ready_q;
  logic [1:0]  uc_sh_fsm_q;
  logic [4:0]  uc_sh_push_idx_q;
  logic [5:0]  uc_sh_cooldown_q;

  localparam logic [1:0] UC_SH_IDLE = 2'd0, UC_SH_SNAP = 2'd1, UC_SH_PUSH = 2'd2;

  logic        uc_sh_lease_req_c, uc_sh_lease_grant_w, uc_sh_lease_drained_w;
  logic        uc_sh_snap_wr_c, uc_sh_win_push_c, uc_sh_win_ready_w;
  logic [4:0]  uc_sh_snap_idx_c;
  logic [3:0]  uc_sh_push_slot_c;
  logic [31:0] uc_sh_pf_cnt_w;

  assign uc_sh_preempt_c = !uc_b3_en_c || vec_block || redirect_valid || br_rec_fire_c ||
                           trap_decision || (sq_count != '0) || (st_fifo_cnt_q != '0) ||
                           tlb_satp_write || tlb_sfence_valid || loc_fence_valid_c;

  // LSB finder for fast minimal-cycle register snapshot initialization
  always_comb begin
    uc_sh_snap_idx_c = 5'd0;
    uc_sh_snap_wr_c  = 1'b0;
    for (int unsigned r = 1; r < 32; r++) begin
      if (!uc_sh_snap_wr_c && uc_sh_snap_pend_q[r]) begin
        uc_sh_snap_wr_c  = (uc_sh_fsm_q == UC_SH_SNAP) && !uc_sh_preempt_c;
        uc_sh_snap_idx_c = 5'(r);
      end
    end
  end

  assign uc_sh_lease_req_c = uc_b3_en_c && (uc_sh_fsm_q == UC_SH_IDLE) &&
                             !uc_sh_preempt_c && uc_sh_loop_ready_q &&
                             (uc_sh_cooldown_q == 6'd0) &&
                             !uc_sh_lease_grant_w &&
                             (cache_en_i ? (mem_owner_q == MEM_OWN_EP)
                                         : ((lq_inflight_count != '0) || (mem_owner_q == MEM_OWN_EP)));

  assign uc_sh_push_slot_c = 4'(32'(uc_sh_push_idx_q) -
                              ((32'(uc_sh_push_idx_q) >= {28'd0, uc_sh_loop_len_q}) ? {28'd0, uc_sh_loop_len_q} : 32'd0));

  assign uc_sh_win_push_c = (uc_sh_fsm_q == UC_SH_PUSH) && !uc_sh_preempt_c &&
                            uc_sh_win_ready_w &&
                            uc_sh_cap_valid_q[uc_sh_push_slot_c];

  always_ff @(posedge clk) begin
    if (rst) begin
      for (int i = 0; i < UC_SH_CAP_N; i++) begin
        uc_sh_cap_valid_q[i]  <= 1'b0;
        uc_sh_cap_op_q[i]     <= 4'd0;
        uc_sh_cap_rd_q[i]     <= 5'd0;
        uc_sh_cap_rs1_q[i]    <= 5'd0;
        uc_sh_cap_rs2_q[i]    <= 5'd0;
        uc_sh_cap_useimm_q[i] <= 1'b0;
        uc_sh_cap_imm_q[i]    <= 64'd0;
      end
      uc_sh_cap_wr_q       <= 4'd0;
      uc_sh_loop_len_q     <= 4'd0;
      uc_sh_need_regs_q    <= 32'd0;
      uc_sh_loop_regs_q    <= 32'd0;
      uc_sh_snap_pend_q    <= 32'd0;
      uc_sh_loop_ready_q   <= 1'b0;
      uc_sh_fsm_q          <= UC_SH_IDLE;
      uc_sh_push_idx_q     <= 5'd0;
      uc_sh_cooldown_q     <= 6'd0;
      uc_sh_pf_rsp_valid_q <= 1'b0;
      uc_sh_pf_rsp_slot_q  <= 3'd0;
      uc_sh_pf_rsp_sid_q   <= 4'd0;
      uc_sh_pf_rsp_sgen_q  <= 8'd0;
      uc_sh_pf_rsp_lgen_q  <= 8'd0;
      uc_sh_pf_rsp_cgen_q  <= 8'd0;
      uc_sh_pf_rsp_data_q  <= 64'd0;
      uc_sh_pf_rsp_fault_q <= 1'b0;
    end else begin
      // Route Shadow DVR IMC waiter completion or atomic fault drain (using saved slot metadata)
      uc_sh_pf_rsp_valid_q <= uc_sh_resp_pop_c || uc_drain_sh_v_c;
      if (uc_sh_resp_pop_c || uc_drain_sh_v_c) begin
        logic [2:0] sh_s_v;
        sh_s_v = uc_sh_resp_pop_c ? uc_rsp_q_wid[uc_rsp_q_head_q][2:0] : uc_drain_sh_slot_c;
        uc_sh_pf_rsp_slot_q  <= sh_s_v;
        uc_sh_pf_rsp_sid_q   <= uc_sh_resp_pop_c ? uc_rsp_q_wgen[uc_rsp_q_head_q] : uc_sh_slot_wgen_q[sh_s_v];
        uc_sh_pf_rsp_sgen_q  <= uc_sh_slot_sgen_q[sh_s_v];
        uc_sh_pf_rsp_lgen_q  <= uc_sh_slot_lgen_q[sh_s_v];
        uc_sh_pf_rsp_cgen_q  <= uc_sh_slot_cgen_q[sh_s_v];
        uc_sh_pf_rsp_data_q  <= uc_sh_resp_pop_c ? uc_rsp_q_data[uc_rsp_q_head_q] : 64'd0;
        uc_sh_pf_rsp_fault_q <= uc_sh_resp_pop_c ? (uc_rsp_q_fault[uc_rsp_q_head_q] || uc_sh_slot_draining_q[sh_s_v]) : 1'b1;
      end

      if (uc_sh_cooldown_q != 6'd0) uc_sh_cooldown_q <= uc_sh_cooldown_q - 6'd1;

      // Capture allowlisted loop micro-slice from popped decode buffer instructions
      if (tlb_satp_write || tlb_sfence_valid || trap_decision || !uc_b3_en_c) begin
        uc_sh_cap_wr_q     <= 4'd0;
        uc_sh_loop_ready_q <= 1'b0;
        uc_sh_need_regs_q  <= 32'd0;
        uc_sh_loop_regs_q  <= 32'd0;
      end else if (dbuf_pop_count != '0) begin
        logic [3:0] cptr;
        logic [31:0] nmask;
        cptr  = uc_sh_cap_wr_q;
        nmask = uc_sh_need_regs_q;
        for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
          if ((32'(a) < 32'(dbuf_pop_count)) && dbuf_valid[a] && !dbuf_ctl[a].illegal &&
              dbuf_ctl[a].valid) begin
            if (dbuf_ctl[a].is_branch && dbuf_ctl[a].imm[63]) begin
              if (cptr >= 4'd2) begin
                uc_sh_loop_len_q   <= cptr;
                uc_sh_loop_regs_q  <= nmask;
                uc_sh_loop_ready_q <= 1'b1;
              end
              cptr  = 4'd0;
              nmask = 32'd0;
            end else if ((dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_LOAD) ||
                         (dbuf_ctl[a].uses_alu && !dbuf_ctl[a].is_auipc &&
                          ((dbuf_ctl[a].alu_op == mosaic_pkg::ALU_ADD) ||
                           (dbuf_ctl[a].alu_op == mosaic_pkg::ALU_SLL && dbuf_ctl[a].uses_imm)))) begin
              uc_sh_cap_valid_q[cptr] <= 1'b1;
              if (dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_LOAD) begin
                uc_sh_cap_op_q[cptr]     <= 4'd3; // OP_LOAD_READONLY
                uc_sh_cap_useimm_q[cptr] <= 1'b1;
              end else if (dbuf_ctl[a].alu_op == mosaic_pkg::ALU_SLL) begin
                uc_sh_cap_op_q[cptr]     <= 4'd2; // OP_SHL
                uc_sh_cap_useimm_q[cptr] <= 1'b1;
              end else if (dbuf_ctl[a].uses_imm) begin
                uc_sh_cap_op_q[cptr]     <= 4'd1; // OP_ADDI
                uc_sh_cap_useimm_q[cptr] <= 1'b1;
              end else begin
                uc_sh_cap_op_q[cptr]     <= 4'd0; // OP_ADD
                uc_sh_cap_useimm_q[cptr] <= 1'b0;
              end
              uc_sh_cap_rd_q[cptr]  <= dbuf_ctl[a].rd;
              uc_sh_cap_rs1_q[cptr] <= dbuf_ctl[a].rs1;
              uc_sh_cap_rs2_q[cptr] <= dbuf_ctl[a].rs2;
              uc_sh_cap_imm_q[cptr] <= dbuf_ctl[a].imm;
              if (dbuf_ctl[a].uses_rs1 && (dbuf_ctl[a].rs1 != 5'd0))
                nmask[dbuf_ctl[a].rs1] = 1'b1;
              if (dbuf_ctl[a].uses_rs2 && (dbuf_ctl[a].rs2 != 5'd0))
                nmask[dbuf_ctl[a].rs2] = 1'b1;
              cptr = cptr + 4'd1;
              if (cptr == 4'd15) cptr = 4'd0;
            end
          end
        end
        uc_sh_cap_wr_q    <= cptr;
        uc_sh_need_regs_q <= nmask;
      end

      // Shadow controller FSM
      if (uc_sh_preempt_c) begin
        uc_sh_fsm_q       <= UC_SH_IDLE;
        uc_sh_snap_pend_q <= 32'd0;
        uc_sh_push_idx_q  <= 5'd0;
      end else begin
        case (uc_sh_fsm_q)
          UC_SH_IDLE: begin
            if (uc_sh_lease_grant_w) begin
              uc_sh_fsm_q       <= UC_SH_SNAP;
              uc_sh_snap_pend_q <= uc_sh_loop_regs_q;
              uc_sh_push_idx_q  <= 5'd0;
            end
          end
          UC_SH_SNAP: begin
            if (uc_sh_snap_wr_c) begin
              uc_sh_snap_pend_q[uc_sh_snap_idx_c] <= 1'b0;
            end else begin
              uc_sh_fsm_q      <= UC_SH_PUSH;
              uc_sh_push_idx_q <= 5'd0;
            end
          end
          UC_SH_PUSH: begin
            if (uc_sh_win_push_c) begin
              if (uc_sh_push_idx_q + 5'd1 >= ({1'b0, uc_sh_loop_len_q} << 1)) begin
                uc_sh_fsm_q      <= UC_SH_IDLE;
                uc_sh_cooldown_q <= 6'd16;
              end else begin
                uc_sh_push_idx_q <= uc_sh_push_idx_q + 5'd1;
              end
            end
          end
          default: uc_sh_fsm_q <= UC_SH_IDLE;
        endcase
      end
    end
  end

  logic [3:0] uc_sh_lease_lanes_c;
  assign uc_sh_lease_lanes_c = unconv_bctrl_en_i
                             ? ((uc_bctrl_shadow_cap_w == 4'd0) ? 4'b0000
                              : (uc_bctrl_shadow_cap_w == 4'd1) ? 4'b0001
                              : (uc_bctrl_shadow_cap_w == 4'd2) ? 4'b0011 : 4'b1111)
                             : 4'b0001;

  logic uc_sh_probe_tlb_hit_c, uc_sh_probe_perm_c, uc_sh_probe_mmio_c;

  assign uc_sh_probe_pa_c = (!xlate_active_c && !csr_v && !csr_v_xl)
                          ? uc_sh_probe_va_w : uc_tlb_probe_pa;
  assign uc_sh_probe_tlb_hit_c = uc_b3_en_c && uc_sh_probe_valid_w &&
                                 ((!xlate_active_c) ? 1'b1 : uc_tlb_probe_hit);
  assign uc_sh_probe_perm_c    = (!xlate_active_c) ? 1'b1
                                                   : (uc_tlb_probe_perm_ok && uc_tlb_probe_a_ok);
  assign uc_sh_probe_mmio_c    = mosaic_uop_pkg::is_device_addr(uc_sh_probe_pa_c) ||
                                 !mosaic_cfg_pkg::mosaic_pa_is_ram(uc_sh_probe_pa_c) ||
                                 !mosaic_cfg_pkg::mosaic_pa_normal(uc_sh_probe_pa_c) ||
                                 (xlate_active_c && (uc_tlb_probe_pbmt != 2'd0)) ||
                                 !uc_pmp_allow_c;

  assign uc_sh_pf_req_ready_c = uc_b3_en_c && !uc_tok_cancel_all_c && !uc_prev_pipe_valid_q &&
                                !uc_acc_throttle_q &&
                                (uc_imc_free_mshrs_w > 4'd3);

  mosaic_shadow_dvr #(
      .WINDOW_N        (32),
      .LANES           (4),
      .MAX_OUTSTANDING (8),
      .REGS_N          (32)
  ) u_uc_shadow_dvr (
      .clk_i                    (clk),
      .rst_i                    (rst),
      .spec_off_i               (unconv_spec_off_i || !unconv_shadow_en_i),
      .main_demand_reclaim_i    (vec_block || (sq_count != '0) || (st_fifo_cnt_q != '0)),
      .redirect_i               (redirect_valid || trap_decision),
      .context_chg_i            (tlb_satp_write || tlb_sfence_valid || loc_fence_valid_c),
      .new_context_gen_i        (uc_ctx_gen_q),
      .spare_lane_mask_i        (vec_block ? 4'b0000 : uc_sh_lease_lanes_c),
      .lease_req_i              (uc_sh_lease_req_c),
      .lease_req_lanes_i        (uc_sh_lease_lanes_c),
      .lease_shadow_id_i        (4'd1),
      .lease_context_gen_i      (uc_ctx_gen_q),
      .lease_init_poison_i      (32'd0),
      .snap_wr_valid_i          (uc_sh_snap_wr_c),
      .snap_wr_idx_i            (uc_sh_snap_idx_c),
      .snap_wr_data_i           (uc_arch_regs_q[uc_sh_snap_idx_c]),
      .snap_wr_poison_i         (1'b0),
      .win_push_i               (uc_sh_win_push_c),
      .win_ready_o              (uc_sh_win_ready_w),
      .win_op_i                 (uc_sh_cap_op_q[uc_sh_push_slot_c]),
      .win_rd_i                 (uc_sh_cap_rd_q[uc_sh_push_slot_c]),
      .win_rs1_i                (uc_sh_cap_rs1_q[uc_sh_push_slot_c]),
      .win_rs2_i                (uc_sh_cap_rs2_q[uc_sh_push_slot_c]),
      .win_use_imm_i            (uc_sh_cap_useimm_q[uc_sh_push_slot_c]),
      .win_imm_i                (uc_sh_cap_imm_q[uc_sh_push_slot_c]),
      .win_lane_id_i            (2'd0),
      .win_unk_store_dep_i      ((sq_count != '0) || (st_fifo_cnt_q != '0)),
      .win_past_branch_bound_i  (1'b0),
      .o_probe_valid_o          (uc_sh_probe_valid_w),
      .o_probe_va_o             (uc_sh_probe_va_w),
      .tlb_probe_hit_i          (uc_sh_probe_tlb_hit_c),
      .tlb_perm_ok_i            (uc_sh_probe_perm_c),
      .tlb_probe_pa_i           (uc_sh_probe_pa_c),
      .is_mmio_i                (uc_sh_probe_mmio_c),
      .pf_req_valid_o           (uc_sh_pf_req_valid_w),
      .pf_req_ready_i           (uc_sh_pf_req_ready_c),
      .pf_req_addr_o            (uc_sh_pf_req_addr_w),
      .pf_req_va_o              (uc_sh_pf_req_va_w),
      .pf_req_shadow_id_o       (uc_sh_pf_req_sid_w),
      .pf_req_shadow_gen_o      (uc_sh_pf_req_sgen_w),
      .pf_req_lease_gen_o       (uc_sh_pf_req_lgen_w),
      .pf_req_context_gen_o     (uc_sh_pf_req_cgen_w),
      .pf_req_lane_id_o         (uc_sh_pf_req_lane_w),
      .pf_req_slot_id_o         (uc_sh_pf_req_slot_w),
      .pf_rsp_valid_i           (uc_sh_pf_rsp_valid_q),
      .pf_rsp_slot_id_i         (uc_sh_pf_rsp_slot_q),
      .pf_rsp_shadow_id_i       (uc_sh_pf_rsp_sid_q),
      .pf_rsp_shadow_gen_i      (uc_sh_pf_rsp_sgen_q),
      .pf_rsp_lease_gen_i       (uc_sh_pf_rsp_lgen_q),
      .pf_rsp_context_gen_i     (uc_sh_pf_rsp_cgen_q),
      .pf_rsp_data_i            (uc_sh_pf_rsp_data_q),
      .pf_rsp_fault_i           (uc_sh_pf_rsp_fault_q),
      .o_arch_wr_en_o           (),
      .o_store_req_o            (),
      .o_arch_trap_o            (),
      .lease_grant_o            (uc_sh_lease_grant_w),
      .lease_drained_o          (uc_sh_lease_drained_w),
      .leased_lanes_o           (),
      .shadow_id_o              (),
      .shadow_gen_o             (),
      .lane_lease_gen_o         (),
      .context_gen_o            (),
      .o_head_valid_o           (),
      .o_head_op_o              (),
      .o_head_src_poison_o      (),
      .o_head_blocked_pending_o (),
      .o_win_count_o            (),
      .o_pending_credits_o      (),
      .o_shadow_poison_vec_o    (),
      .o_shadow_reg_rd_idx_i    (5'd0),
      .o_shadow_reg_rd_val_o    (),
      .o_shadow_reg_rd_poison_o (),
      .o_pf_issued_ctr_o        (uc_sh_pf_cnt_w),
      .o_poison_blocked_ctr_o   (),
      .o_rejected_op_ctr_o      (),
      .o_stale_drop_ctr_o       (),
      .o_preempt_ctr_o          ()
  );
  assign o_unconv_shadow_pf_cnt = unconv_shadow_en_i ? uc_sh_pf_cnt_w : 32'd0;

  // --------------------------------------------------------------------------
  // B4.1: Vector Representation Engine (mosaic_vec_rep) + Parallel VRF Fast Path
  // Wave 13A-1 (Defect #1): gated under VEC_ENABLE so uc_vrf_mirror_q (32x1024b)
  // and u_uc_vec_rep are completely pruned on scalar MCU tiers.
  // --------------------------------------------------------------------------
    if (VEC_ENABLE) begin : g_uc_vec_rep

  localparam int unsigned UC_VREP_ELEMS = 16;
  typedef enum logic [1:0] {
    VREP_IDLE     = 2'd0,
    VREP_EVAL     = 2'd1,
    VREP_WRITE    = 2'd2,
    VREP_FALLBACK = 2'd3
  } uc_vrep_st_e;

  logic [UC_VREP_ELEMS*64-1:0] uc_vrf_mirror_q [0:31];
  logic [31:0]                 uc_vrf_written_q, uc_vrf_mixed_q;
  logic [1:0]                  uc_vrf_sew_q    [0:31];
  uc_vrep_st_e                 uc_vrep_state_q;
  logic [15:0]                 uc_vrep_pend_mask_q;
  logic [UC_VREP_ELEMS*64-1:0] uc_vrep_vd_data_q;
  logic                        uc_vrep_req_valid_q;
  logic [2:0]                  uc_vrep_op_q;
  logic [1:0]                  uc_vrep_sew_q;
  logic [4:0]                  uc_vrep_vl_q, uc_vrep_vstart_q;
  logic                        uc_vrep_vta_q, uc_vrep_vma_q, uc_vrep_mask_en_q, uc_vrep_use_scalar_q;
  logic [4:0]                  uc_vrep_vs2_q, uc_vrep_vs1_q, uc_vrep_vd_q;
  logic [63:0]                 uc_vrep_scalar_q;
  logic [UC_VREP_ELEMS-1:0]    uc_vrep_mask_q;
  logic                        uc_vrep_rsp_valid_w, uc_vrep_cf_used_w, uc_vrep_fault_w;
  logic [UC_VREP_ELEMS*64-1:0] uc_vrep_vd_data_w;
  logic [31:0]                 uc_vrep_comp_cnt_w;

  logic       uc_vrep_supported_c;
  logic [2:0] uc_vrep_mapped_op_c;
  always_comb begin
    uc_vrep_supported_c = 1'b0;
    uc_vrep_mapped_op_c = 3'd0;
    if (vec_pay_q.kind == 3'd1) begin
      if ((vec_pay_q.family == 5'd0) && (vec_pay_q.op == 4'd0)) begin
        uc_vrep_supported_c = 1'b1; uc_vrep_mapped_op_c = 3'd0; // ADD
      end else if ((vec_pay_q.family == 5'd0) && (vec_pay_q.op == 4'd1)) begin
        uc_vrep_supported_c = 1'b1; uc_vrep_mapped_op_c = 3'd1; // SUB
      end else if ((vec_pay_q.family == 5'd6) && (vec_pay_q.op == 4'd0)) begin
        uc_vrep_supported_c = 1'b1; uc_vrep_mapped_op_c = 3'd2; // AND
      end else if ((vec_pay_q.family == 5'd6) && (vec_pay_q.op == 4'd1)) begin
        uc_vrep_supported_c = 1'b1; uc_vrep_mapped_op_c = 3'd3; // OR
      end else if ((vec_pay_q.family == 5'd6) && (vec_pay_q.op == 4'd2)) begin
        uc_vrep_supported_c = 1'b1; uc_vrep_mapped_op_c = 3'd4; // XOR
      end
    end
  end

  assign uc_vrep_cand_c = unconv_vrep_en_i && !omni_vec_vta_ovr_c && (vec_pay_q.kind == 3'd1) &&
                          !vec_desc_illegal && uc_vrep_supported_c &&
                          !vec_pay_q.mask_en && (vec_vstart == 64'd0) &&
                          (vec_vl > 64'd0) && (vec_vl <= 64'(UC_VREP_ELEMS)) &&
                          (vec_vtype[5:3] <= 3'd3) && (vec_vtype[2:0] == 3'd0) &&
                          !uc_vrf_mixed_q[vec_pay_q.vs2] &&
                          ((vec_pay_q.form != 2'd0) || !uc_vrf_mixed_q[vec_pay_q.vs1]) &&
                          !uc_vrf_mixed_q[vec_pay_q.vd];

  assign uc_vrep_wr_active_c = unconv_vrep_en_i && (uc_vrep_state_q == VREP_WRITE) &&
                               !redirect_valid;

  always_comb begin : uc_vrep_wr_sched_comb
    logic [15:0] wused;
    logic [3:0]  wbank;
    int unsigned s_idx;
    uc_vrep_wr_valid_c = {CORE_VEC_SLOTS{1'b0}};
    uc_vrep_wr_base_c  = {(CORE_VEC_SLOTS*5){1'b0}};
    uc_vrep_wr_elem_c  = {(CORE_VEC_SLOTS*7){1'b0}};
    uc_vrep_wr_sew_c   = {(CORE_VEC_SLOTS*3){1'b0}};
    uc_vrep_wr_lmul_c  = {(CORE_VEC_SLOTS*4){1'b0}};
    uc_vrep_wr_data_c  = {(CORE_VEC_SLOTS*64){1'b0}};
    wused = 16'd0;
    wbank = 4'd0;
    s_idx = 0;
    if (uc_vrep_wr_active_c) begin
      for (int unsigned e = 0; e < UC_VREP_ELEMS; e++) begin
        if (uc_vrep_sew_q == 2'd0)      wbank = e[5:2];
        else if (uc_vrep_sew_q == 2'd1) wbank = e[4:1];
        else                            wbank = e[3:0];
        if (uc_vrep_pend_mask_q[e] && !wused[wbank] && (s_idx < CORE_VEC_SLOTS)) begin
          uc_vrep_wr_valid_c[s_idx]               = 1'b1;
          uc_vrep_wr_base_c[s_idx*5 +: 5]         = uc_vrep_vd_q;
          uc_vrep_wr_elem_c[s_idx*7 +: 7]         = 7'(e);
          uc_vrep_wr_sew_c[s_idx*3 +: 3]          = 3'd3 + {1'b0, uc_vrep_sew_q};
          uc_vrep_wr_lmul_c[s_idx*4 +: 4]         = 4'd0;
          uc_vrep_wr_data_c[s_idx*64 +: 64]       = uc_vrep_vd_data_q[e*64 +: 64];
          wused[wbank] = 1'b1;
          s_idx = s_idx + 1;
        end
      end
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      for (int i = 0; i < 32; i++) begin
        uc_vrf_mirror_q[i] <= '0;
        uc_vrf_sew_q[i]    <= 2'd0;
      end
      uc_vrf_written_q     <= 32'd0;
      uc_vrf_mixed_q       <= 32'd0;
      uc_vrep_state_q      <= VREP_IDLE;
      uc_vrep_pend_mask_q  <= 16'd0;
      uc_vrep_vd_data_q    <= {(UC_VREP_ELEMS*64){1'b0}};
      uc_vrep_req_valid_q  <= 1'b0;
      uc_vrep_fb_pulse_q   <= 1'b0;
      uc_vrep_done_q       <= 1'b0;
      uc_vrep_op_q         <= 3'd0;
      uc_vrep_sew_q        <= 2'd0;
      uc_vrep_vl_q         <= 5'd0;
      uc_vrep_vstart_q     <= 5'd0;
      uc_vrep_vta_q        <= 1'b0;
      uc_vrep_vma_q        <= 1'b0;
      uc_vrep_mask_en_q    <= 1'b0;
      uc_vrep_use_scalar_q <= 1'b0;
      uc_vrep_vs2_q        <= 5'd0;
      uc_vrep_vs1_q        <= 5'd0;
      uc_vrep_vd_q         <= 5'd0;
      uc_vrep_scalar_q     <= 64'd0;
      uc_vrep_mask_q       <= {UC_VREP_ELEMS{1'b1}};
    end else begin
      uc_vrep_req_valid_q <= 1'b0;
      uc_vrep_fb_pulse_q  <= 1'b0;
      uc_vrep_done_q      <= 1'b0;

      for (int unsigned p = 0; p < CORE_VEC_SLOTS; p++) begin
        if (vec_vrf_wr_valid[p] && vec_vrf_wr_gnt[p]) begin
          logic [4:0] vbase_v;
          logic [6:0] velem_v;
          logic [2:0] vsew3_v;
          logic [1:0] vsew_v;
          logic [3:0] vlmul_v;
          vbase_v = vec_vrf_wr_base[p*5 +: 5];
          velem_v = vec_vrf_wr_elem[p*7 +: 7];
          vsew3_v = vec_vrf_wr_sew[p*3 +: 3];
          vsew_v  = vsew3_v[1:0] - 2'd3;
          vlmul_v = vec_vrf_wr_lmul[p*4 +: 4];
          if ((vlmul_v != 4'd0) || (velem_v >= 7'(UC_VREP_ELEMS)) ||
              (vsew3_v < 3'd3) || (vsew3_v > 3'd6) ||
              (uc_vrf_written_q[vbase_v] && (uc_vrf_sew_q[vbase_v] != vsew_v))) begin
            uc_vrf_mixed_q[vbase_v] <= 1'b1;
          end else begin
            logic [63:0] wmask_v;
            case (vsew_v)
              2'd0:    wmask_v = 64'h0000_0000_0000_00FF;
              2'd1:    wmask_v = 64'h0000_0000_0000_FFFF;
              2'd2:    wmask_v = 64'h0000_0000_FFFF_FFFF;
              default: wmask_v = 64'hFFFF_FFFF_FFFF_FFFF;
            endcase
            uc_vrf_written_q[vbase_v] <= 1'b1;
            uc_vrf_sew_q[vbase_v]     <= vsew_v;
            uc_vrf_mirror_q[vbase_v][velem_v[3:0]*64 +: 64] <=
                (uc_vrf_mirror_q[vbase_v][velem_v[3:0]*64 +: 64] & ~wmask_v) |
                (vec_vrf_wr_data[p*64 +: 64] & wmask_v);
          end
        end
      end

      if (redirect_valid || !unconv_vrep_en_i) begin
        uc_vrep_state_q     <= VREP_IDLE;
        uc_vrep_pend_mask_q <= 16'd0;
      end else begin
        unique case (uc_vrep_state_q)
          VREP_IDLE: begin
            if (vec_alu_exec_valid && uc_vrep_cand_c) begin
              uc_vrep_req_valid_q  <= 1'b1;
              uc_vrep_op_q         <= uc_vrep_mapped_op_c;
              uc_vrep_sew_q        <= vec_vtype[4:3];
              uc_vrep_vl_q         <= vec_vl[4:0];
              uc_vrep_vstart_q     <= vec_vstart[4:0];
              uc_vrep_vta_q        <= vec_vtype[6] || (vec_vl == vec_vlmax);
              uc_vrep_vma_q        <= vec_vtype[7] || !vec_pay_q.mask_en;
              uc_vrep_mask_en_q    <= vec_pay_q.mask_en;
              uc_vrep_use_scalar_q <= (vec_pay_q.form != 2'd0);
              uc_vrep_vs2_q        <= vec_pay_q.vs2;
              uc_vrep_vs1_q        <= vec_pay_q.vs1;
              uc_vrep_vd_q         <= vec_pay_q.vd;
              uc_vrep_scalar_q     <= vec_alu_scalar;
              uc_vrep_mask_q       <= uc_vrf_mirror_q[0][UC_VREP_ELEMS-1:0];
              uc_vrep_state_q      <= VREP_EVAL;
            end
          end
          VREP_EVAL: begin
            if (uc_vrep_rsp_valid_w) begin
              if (uc_vrep_cf_used_w && !uc_vrep_fault_w) begin
                /* verilator lint_off UNUSEDSIGNAL */
                logic [16:0] mask_full_v;
                /* verilator lint_on UNUSEDSIGNAL */
                mask_full_v          = (17'd1 << uc_vrep_vl_q) - 17'd1;
                uc_vrep_vd_data_q   <= uc_vrep_vd_data_w;
                uc_vrep_pend_mask_q <= mask_full_v[15:0];
                uc_vrep_state_q     <= VREP_WRITE;
              end else begin
                uc_vrep_fb_pulse_q  <= 1'b1;
                uc_vrep_state_q     <= VREP_FALLBACK;
              end
            end
          end
          VREP_WRITE: begin
            logic [15:0] next_pend_v;
            next_pend_v = uc_vrep_pend_mask_q;
            for (int unsigned s = 0; s < CORE_VEC_SLOTS; s++) begin
              if (uc_vrep_wr_valid_c[s] && vec_vrf_wr_gnt[s]) begin
                next_pend_v[uc_vrep_wr_elem_c[s*7 +: 4]] = 1'b0;
              end
            end
            uc_vrep_pend_mask_q <= next_pend_v;
            if (next_pend_v == 16'd0) begin
              uc_vrep_done_q  <= 1'b1;
              uc_vrep_state_q <= VREP_IDLE;
            end
          end
          VREP_FALLBACK: begin
            if (vec_pool_done || !vec_valid_q) begin
              uc_vrep_state_q <= VREP_IDLE;
            end
          end
          default: uc_vrep_state_q <= VREP_IDLE;
        endcase
      end
    end
  end

  mosaic_vec_rep #(
      .MAX_ELEMS (UC_VREP_ELEMS)
  ) u_uc_vec_rep (
      .clk_i                  (clk),
      .rst_i                  (rst),
      .req_valid_i            (uc_vrep_req_valid_q),
      .op_i                   (uc_vrep_op_q),
      .vsew_i                 (uc_vrep_sew_q),
      .vl_i                   (uc_vrep_vl_q),
      .vstart_i               (uc_vrep_vstart_q),
      .vta_i                  (uc_vrep_vta_q),
      .vma_i                  (uc_vrep_vma_q),
      .mask_en_i              (uc_vrep_mask_en_q),
      .mask_i                 (uc_vrep_mask_q),
      .use_scalar_i           (uc_vrep_use_scalar_q),
      .is_sat_i               (1'b0),
      .is_widen_i             (1'b0),
      .is_fp_round_i          (1'b0),
      .partial_fault_i        (1'b0),
      .fault_elem_i           (5'd0),
      .vs2_data_i             (uc_vrf_mirror_q[uc_vrep_vs2_q]),
      .vs1_data_i             (uc_vrf_mirror_q[uc_vrep_vs1_q]),
      .scalar_i               (uc_vrep_scalar_q),
      .old_dst_i              (uc_vrf_mirror_q[uc_vrep_vd_q]),
      .rsp_valid_o            (uc_vrep_rsp_valid_w),
      .vs2_repr_o             (),
      .vs1_repr_o             (),
      .dst_repr_o             (),
      .dst_base_o             (),
      .dst_stride_o           (),
      .dst_sparse_cnt_o       (),
      .dst_sparse_mask_o      (),
      .dst_closed_form_used_o (uc_vrep_cf_used_w),
      .dst_materialized_o     (),
      .vd_data_o              (uc_vrep_vd_data_w),
      .fault_o                (uc_vrep_fault_w),
      .new_vstart_o           (),
      .o_closed_form_ctr_o    (),
      .o_materialize_ctr_o    (),
      .o_eval_ctr_o           (uc_vrep_comp_cnt_w)
  );
  assign o_unconv_vrep_comp_cnt = unconv_vrep_en_i ? uc_vrep_comp_cnt_w : 32'd0;

    end else begin : g_no_uc_vec_rep
      assign uc_vrep_cand_c         = 1'b0;
      assign uc_vrep_fb_pulse_q     = 1'b0;
      assign uc_vrep_done_q         = 1'b0;
      assign uc_vrep_wr_active_c    = 1'b0;
      assign uc_vrep_wr_valid_c     = {CORE_VEC_SLOTS{1'b0}};
      assign uc_vrep_wr_base_c      = {(CORE_VEC_SLOTS*5){1'b0}};
      assign uc_vrep_wr_elem_c      = {(CORE_VEC_SLOTS*7){1'b0}};
      assign uc_vrep_wr_sew_c       = {(CORE_VEC_SLOTS*3){1'b0}};
      assign uc_vrep_wr_lmul_c      = {(CORE_VEC_SLOTS*4){1'b0}};
      assign uc_vrep_wr_data_c      = {(CORE_VEC_SLOTS*64){1'b0}};
      assign o_unconv_vrep_comp_cnt = 32'd0;
    end

  // --------------------------------------------------------------------------
  // B4.2: Adaptive Bottleneck Mode Controller (mosaic_bottleneck_ctrl)
  // --------------------------------------------------------------------------
  logic       uc_bctrl_ack_req_w;
  logic [2:0] uc_bctrl_mode_w;
  logic       uc_bctrl_fe_stall_c, uc_bctrl_dep_stall_c, uc_bctrl_mem_stall_c, uc_bctrl_mshr_stall_c;
  logic       uc_bctrl_iq_drained_c, uc_bctrl_fu_drained_c, uc_bctrl_tok_drained_c;

  assign uc_bctrl_fe_stall_c   = (!(|dbuf_occupancy) && !(CORE_PIPE_RENAME && r1_valid_q[0]) && !recovering && !vec_block && !wfi_halt);
  assign uc_bctrl_dep_stall_c  = ((dbuf_occupancy != '0) && (uc_ren_exhaust_any_c || ((dbuf_pop_count == '0) && !uc_iq_stall_any_c)));
  assign uc_bctrl_mem_stall_c  = dc_miss_p || ((mem_owner_q == MEM_OWN_EP) && !ser_out_dev_c);
  assign uc_bctrl_mshr_stall_c = (uc_imc_free_mshrs_w == 4'd0) || uc_iq_stall_any_c ||
                                 (lq_inflight_count >= $bits(lq_inflight_count)'(CORE_LQ_N));

  assign uc_bctrl_iq_drained_c  = uc_iq_empty_all_c;
  assign uc_bctrl_fu_drained_c  = (lq_inflight_count == '0) && (sq_count == '0) && !ep_busy && !sq_inflight;
  assign uc_bctrl_tok_drained_c = (uc_tok_live_cnt_w == 32'd0) && (uc_imc_inflight_cnt_w == 32'd0);

  mosaic_bottleneck_ctrl #(
      .CONF_WIN           (2),
      .MIN_DWELL          (16),
      .COOLDOWN           (8),
      .DRAIN_TIMEOUT      (32),
      .MAX_SWITCH_CAP     (8),
      .SWITCH_EPOCH_CYC   (256),
      .MIN_DEMAND_RESERVE (4'd2),
      .TOTAL_MSHR_BUDGET  (4'd8),
      .TOTAL_LANES        (4'd8)
  ) u_uc_bctrl (
      .clk_i                 (clk),
      .rst_i                 (rst),
      .adaptive_en_i         (unconv_bctrl_en_i),
      .manual_en_i           (1'b0),
      .manual_mode_i         (3'd0),
      .switch_cap_reset_i    (1'b0),
      .window_cycles_i       (16'd256),
      .enter_thresh_pct_i    (8'd35),
      .exit_thresh_pct_i     (8'd15),
      .hyst_margin_pct_i     (8'd15),
      .pmu_wired_mask_i      (8'b1110_1111),
      .l2_present_i          (1'b0),
      .pmu_fe_stall_i        ({3'd0, uc_bctrl_fe_stall_c}),
      .pmu_br_recover_i      ({3'd0, recovering || redirect_valid}),
      .pmu_dep_stall_i       ({3'd0, uc_bctrl_dep_stall_c}),
      .pmu_l1_miss_i         ({3'd0, uc_bctrl_mem_stall_c}),
      .pmu_l2_miss_i         (4'd0),
      .pmu_mshr_stall_i      ({3'd0, uc_bctrl_mshr_stall_c}),
      .pmu_compute_busy_i    (uc_grant_ones_c),
      .pmu_vec_active_i      ({3'd0, vec_valid_q && (vec_state_q == VEC_RUN)}),
      .iq_drained_i          (uc_bctrl_iq_drained_c),
      .fu_drained_i          (uc_bctrl_fu_drained_c),
      .vrf_drained_i         (!vec_valid_q),
      .tok_drained_i         (uc_bctrl_tok_drained_c),
      .shadow_drained_i      (uc_sh_lease_drained_w),
      .ack_valid_i           (uc_bctrl_ack_req_w),
      .irq_abort_i           (irq_valid || trap_decision || wfi_halt),
      .active_mode_o         (uc_bctrl_mode_w),
      .pending_mode_o        (),
      .classified_phase_o    (),
      .fsm_state_o           (),
      .ctrl_gen_o            (),
      .stop_admit_o          (uc_bctrl_stop_admit),
      .ack_req_o             (uc_bctrl_ack_req_w),
      .publish_o             (),
      .abort_pulse_o         (),
      .last_aborted_o        (),
      .lt_bias_o             (uc_bctrl_lt_bias_w),
      .mpp_budget_o          (uc_bctrl_mpp_budget_w),
      .shadow_lane_cap_o     (uc_bctrl_shadow_cap_w),
      .vec_lane_quota_o      (uc_bctrl_vec_quota_w),
      .demand_reserve_o      (),
      .pmu_valid_o           (),
      .baseline_frozen_o     (),
      .l2_eff_used_o         (),
      .conf_cnt_o            (),
      .dwell_cnt_o           (),
      .cooldown_cnt_o        (),
      .switch_capped_o       (),
      .mode_illegal_o        (),
      .o_window_ctr_o        (),
      .o_switch_ctr_o        (),
      .o_abort_ctr_o         (),
      .o_timeout_abort_ctr_o ()
  );
  // Keep vec_lane_quota_o cleanly observed without overriding architectural lane_quota
  assign o_unconv_bctrl_mode = unconv_bctrl_en_i ? (uc_bctrl_mode_w | {2'd0, (uc_bctrl_vec_quota_w == 4'hF)}) : 3'd0;



  /* verilator lint_on PINCONNECTEMPTY */
  /* verilator lint_on UNUSEDPARAM */
endmodule : mosaic_core_unconv_legacy

`default_nettype wire
