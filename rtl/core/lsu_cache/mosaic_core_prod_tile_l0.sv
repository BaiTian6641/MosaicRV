// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_core_prod_tile_l0 -- Production 16 KiB 4-Bank Tile-L0 + Lever L8 Post-Decode MPP (GENERATE_UNCONV=0)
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

module mosaic_core_prod_tile_l0
  import mosaic_core_internal_pkg::*;
#(
    parameter int unsigned           HART_ID = 1,
    parameter bit                    GENERATE_UNCONV = 1'b0,
    parameter bit                    CORE_ZTSO_SNOOP_EN = 1'b0,
    parameter bit                    ENABLE_TILE_L0 = 1'b0,
    parameter bit                    USE_ICS55_HARD_SRAM = 1'b0,
    parameter bit                    HIER_MMU_V31_EN = 1'b0,
    parameter bit                    POD_F2_LEAN = 1'b0,
    parameter bit                    CORE_BR_EXEC_RECOVER = 1'b0,
    parameter int unsigned           CORE_QMAP_OBS_N = 1,
    parameter bit                    CORE_WCB_ACT_EN = 1'b0,
    parameter bit                    CORE_LINMEM_IMM_PREFOLDED = 1'b0,
    parameter int unsigned           CORE_BOT_CNT_W = 1
) (
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                              amo_active_c,
    input  logic [CORE_MEM_ID_W-1:0]          amo_atomic_id,
    input  logic                              amo_atomic_valid,
    input  logic                              arb_sys_redirect,
    input  logic [CORE_BOT_CNT_W-1:0]         bot_cnt_q,
    input  logic                              br_inflight,
    input  logic                              br_rec_fire_c,
    input  logic [CORE_OCC_W-1:0]             br_rec_keep_cnt_c,
    input  logic                              cache_en_i,
    input  logic                              clk,
    input  logic [63:0]                       csr_hgatp,
    input  logic [63:0]                       csr_hptw_cfg,
    input  logic [1:0]                        csr_hptw_guest_fmt,
    input  logic                              csr_mret_valid,
    input  logic [63:0]                       csr_satp,
    input  logic [63:0]                       csr_scfg_chimera,
    input  logic [63:0]                       csr_slinmem_base,
    input  logic [63:0]                       csr_slinmem_limit,
    input  logic                              csr_sret_commit,
    input  logic                              csr_v,
    input  logic                              csr_v_xl,
    input  logic                              csr_we,
    input  logic [CORE_ALLOC_N-1:0]           cvm_dbuf_from_bridge_w,
    input  logic [CORE_ALLOC_N-1:0]           cvm_dbuf_is_linmem_w,
    input  logic                              data_v_xl,
    input  mosaic_pkg::decode_ctl_t           dbuf_ctl [0:CORE_ALLOC_N-1],
    input  logic [CORE_ALLOC_N-1:0]           dbuf_mv_elim_c,
    input  logic [CORE_ALLOC_N-1:0]           dbuf_zero_elim_c,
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
    input  logic                              dcache_flush,
    input  logic [63:0]                       dcache_inv_addr,
    input  logic                              dcache_inv_valid,
    input  logic [CORE_IDX_W-1:0]             desc_wr_index [0:CORE_ALLOC_N-1],
    input  logic [CORE_TAG_W-1:0]             desc_wr_tag [0:CORE_ALLOC_N-1],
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
    input  logic [CORE_XLEN-1:0]              disp_mem2_base,
    input  logic [CORE_XLEN-1:0]              disp_mem2_base_pm,
    input  logic [CORE_UOP_ID_W-1:0]          disp_mem2_id,
    input  logic [CORE_XLEN-1:0]              disp_mem3_base,
    input  logic [CORE_XLEN-1:0]              disp_mem3_base_pm,
    input  logic [CORE_UOP_ID_W-1:0]          disp_mem3_id,
    input  logic [CORE_XLEN-1:0]              disp_mem_base,
    input  logic [CORE_XLEN-1:0]              disp_mem_base_pm,
    input  logic [CORE_UOP_ID_W-1:0]          disp_mem_id,
    input  logic [CORE_XLEN-1:0]              disp_qmap_ptr_pc,
    input  logic [1:0]                        disp_qmap_ptr_size,
    input  logic [CORE_XLEN-1:0]              disp_qmap_ptr_va,
    input  logic                              disp_qmap_ptr_valid,
    input  logic [CORE_XLEN-1:0]              disp_qmap_rdy_pc,
    input  logic [1:0]                        disp_qmap_rdy_size,
    input  logic [CORE_XLEN-1:0]              disp_qmap_rdy_va,
    input  logic                              disp_qmap_rdy_valid,
    input  logic [CORE_IGEN_W-1:0]            disp_rc_q_gen,
    input  logic [1:0]                        disp_rc_q_slot,
    input  logic [CORE_TAG_W-1:0]             disp_rc_q_tag,
    input  logic                              disp_rc_q_valid,
    input  logic [1:0]                        eff_priv_c,
    input  mosaic_uop_pkg::mem_req_t          ep_mem_req,
    input  logic                              ep_mem_req_ready,
    input  logic                              ep_mem_req_valid,
    input  logic [63:0]                       ext_write_addr,
    input  logic [3:0]                        ext_write_bytes,
    input  logic                              ext_write_valid,
    input  logic                              fe_bpu_en_i,
    input  logic                              fe_fast_fetch_en_i,
    input  logic                              fe_lbuf_pmp_any_en_c,
    input  logic                              fp_state_dep_mem [0:CORE_ROB_N-1],
    input  logic                              h_guest_mem [0:CORE_ROB_N-1],
    input  logic                              h_load_c,
    input  logic                              l8_dc_rsp_line_valid_c,
    input  logic                              l8_dc_rsp_valid_c,
    input  logic                              l8_prev_req_ready_c,
    input  logic                              loc_fence_valid_c,
    input  logic                              loc_snoop_all_i,
    input  logic                              lq2_st_aq_block_c,
    input  logic                              lq_alloc2_from3_c,
    input  logic                              lq_alloc2_ready,
    input  logic                              lq_alloc2_valid,
    input  logic                              lq_alloc_from2_c,
    input  logic                              lq_alloc_ready,
    input  logic                              lq_alloc_valid,
    input  logic                              lq_bypass_c,
    input  logic                              lq_flush,
    input  logic                              lq_hold_pflush_c,
    input  mosaic_uop_pkg::lsu_req_t          lq_req2,
    input  logic                              lq_req2_valid,
    input  logic                              lq_req2_ztso_w,
    input  logic                              lq_req_ztso_w,
    input  logic                              lq_st_aq_block_c,
    input  logic [1:0]                        lq_tx_pbmt_c,
    input  mosaic_uop_pkg::lsu_req_t          lq_tx_req,
    input  logic                              lq_tx_valid,
    input  logic                              lq_udtlb_ld1_ok_c,
    input  logic                              mmu_v31_d1_comb_pmp_allow,
    input  logic                              mmu_v31_d1_comb_pmp_known,
    input  logic [CORE_RGEN_W-1:0]            o_wb_pub1_gen,
    input  logic [CORE_IDX_W-1:0]             o_wb_pub1_index,
    input  logic                              o_wb_pub1_valid,
    input  logic [CORE_XLEN-1:0]              o_wb_pub1_value,
    input  logic [CORE_EWB_N*CORE_RGEN_W-1:0] o_wb_pubx_gen,
    input  logic [CORE_EWB_N*CORE_IDX_W-1:0]  o_wb_pubx_index,
    input  logic [CORE_EWB_N-1:0]             o_wb_pubx_valid,
    input  logic [CORE_EWB_N*CORE_XLEN-1:0]   o_wb_pubx_value,
    input  logic                              pg16k_eff_c,
    input  logic                              pmp_smepmp_active_c,
    input  logic                              pmp_table_active_c,
    input  logic [CORE_BANKS*CORE_XLEN-1:0]   prf_wr_data,
    input  logic [CORE_BANKS-1:0]             prf_wr_en,
    input  logic [CORE_BANKS*CORE_TAG_W-1:0]  prf_wr_tag,
    input  logic [31:0]                       qmap_iq_obs_bits [0:CORE_QMAP_OBS_N-1],
    input  mosaic_pkg::decode_ctl_t           qmap_iq_obs_ctl [0:CORE_QMAP_OBS_N-1],
    input  logic [2:0]                        qmap_iq_obs_len [0:CORE_QMAP_OBS_N-1],
    input  logic [CORE_XLEN-1:0]              qmap_iq_obs_pc [0:CORE_QMAP_OBS_N-1],
    input  logic                              qmap_iq_obs_valid [0:CORE_QMAP_OBS_N-1],
    input  logic                              redirect_valid,
    input  logic [CORE_ROB_N-1:0]             rob_agu_linmem_q,
    input  logic                              rob_flush_pulse,
    input  logic [CORE_MEM_ID_W-1:0]          rob_head_id,
    input  logic [CORE_IDX_W-1:0]             rob_head_index [0:CORE_RET_N-1],
    input  logic                              rob_head_valid [0:CORE_RET_N-1],
    input  logic                              rst,
    input  logic [CORE_XLEN-1:0]              ser_addr_c,
    input  logic                              ser_dev_out_q,
    input  mosaic_uop_pkg::lsu_req_t          ser_hold_q,
    input  logic                              ser_hold_valid_q,
    input  logic                              ser_is_amo_c,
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
    input  logic                              uc_pmp_read_allow_c,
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
    input  logic [63:0]                       vec_mem_req_addr,
    input  logic                              vec_mem_req_ready,
    input  logic                              vec_mem_req_valid,
    input  logic                              vec_mem_req_we,
    input  logic                              w22_dmem_wr_inv_c,
    input  logic [63:0]                       w22_dmem_wr_pa_c,
    input  logic [63:0]                       wcb_dc_inflight_pa_q,
    input  logic                              wcb_dc_inflight_q,
    input  logic                              wcb_empty_c,
    input  logic                              wcb_ld0_block_c,
    input  logic                              wcb_ld1_block_c,
    input  logic [CORE_WCB_N*CORE_WCB_TAG_W-1:0] wcb_line_tag_flat_c,
    input  logic [CORE_WCB_N-1:0]             wcb_line_valid_c,
    input  logic                              wcb_st_strict_wait_c,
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



      // Wave 19B / Track R3: Compile-time pruned unconventional subsystems
      // (`GENERATE_UNCONV == 0`), with optional standalone 16 KiB 4-bank Tile-L0
      // (`ENABLE_TILE_L0 == 1`, default on W4_STD_PROD matching SKU spec).
      assign uc_b2_en_c                = 1'b0;
      assign uc_bctrl_stop_admit       = 1'b0;
      assign uc_fus_any_live_c         = 1'b0;
      assign uc_lt_legal_w             = 1'b0;
      assign uc_lt_dst_cluster_w       = {CORE_TGT_W{1'b0}};
      assign uc_rc_rd_hit_w            = 1'b0;
      assign uc_rc_rd_data_w           = 64'd0;
      assign uc_imc_bus_req_valid      = 1'b0;
      assign uc_imc_bus_req            = '0;
      assign uc_imc_bus_active_q       = 1'b0;
      assign uc_imc_bus_inflight_q     = 1'b0;
      assign uc_imc_bus_dirty_q        = 1'b0;
      assign uc_tok_val_data_w         = 64'd0;
      assign uc_vrep_cand_c            = 1'b0;
      assign uc_vrep_fb_pulse_q        = 1'b0;
      assign uc_vrep_done_q            = 1'b0;
      assign uc_vrep_wr_active_c       = 1'b0;
      assign uc_vrep_wr_valid_c        = {CORE_VEC_SLOTS{1'b0}};
      assign uc_vrep_wr_base_c         = {(CORE_VEC_SLOTS*5){1'b0}};
      assign uc_vrep_wr_elem_c         = {(CORE_VEC_SLOTS*7){1'b0}};
      assign uc_vrep_wr_sew_c          = {(CORE_VEC_SLOTS*3){1'b0}};
      assign uc_vrep_wr_lmul_c         = {(CORE_VEC_SLOTS*4){1'b0}};
      assign uc_vrep_wr_data_c         = {(CORE_VEC_SLOTS*64){1'b0}};
      assign qmap_ld_ret_v_q           = 1'b0;
      assign qmap_ld_ret_tag_q         = {CORE_TAG_W{1'b0}};
      assign qmap_ld_ret_gen_q         = {CORE_IGEN_W{1'b0}};
      assign qmap_ld_ret_val_q         = {CORE_XLEN{1'b0}};

      assign o_unconv_lt_l_cnt         = 32'd0;
      assign o_unconv_lt_t_cnt         = 32'd0;
      assign o_unconv_rc_hit_cnt       = 32'd0;
      assign o_unconv_rc_miss_cnt      = 32'd0;
      assign o_unconv_fusion_pkt_cnt   = 32'd0;
      assign o_unconv_tok_fallback_cnt = 32'd0;
      assign o_unconv_shadow_pf_cnt    = 32'd0;
      assign o_unconv_vrep_comp_cnt    = 32'd0;
      assign o_unconv_bctrl_mode       = 3'd0;

      localparam bit ENABLE_POSTDEC_MPP = ENABLE_TILE_L0 && !GENERATE_UNCONV && (CORE_ALLOC_N >= 4) && !POD_F2_LEAN;

      if (ENABLE_TILE_L0) begin : g_tile_l0
        localparam int unsigned L0_SETS  = CORE_L0_WAVE11B ? 64 : ((CORE_DECODE_W >= 2) ? 32 : 16);
        localparam int unsigned L0_WAYS  = 4;
        localparam int unsigned L0_LPP   = CORE_L0_WAVE11B ? 32 : 16;
        localparam int unsigned L0_BANKS = CORE_L0_WAVE11B ? 4  : 2;

        logic        l0_en_c, l0_en_q, l0_en_fall_c;
        logic [15:0] l0_perm_gen_q, l0_ver_q, l0_inst_gen_q, l0_owner_gen_q;
        logic        l0_wrap_flush_c, l0_spec_wrong_path_c;

        assign l0_en_c              = cache_en_i;
        assign l0_en_fall_c         = l0_en_q && !l0_en_c;
        assign l0_wrap_flush_c      = (l0_ver_q >= 16'hFFFE) ||
                                      (l0_inst_gen_q >= 16'hFFFE) ||
                                      (l0_owner_gen_q >= 16'hFFFE) ||
                                      (l0_perm_gen_q >= 16'hFFFE);
        assign l0_spec_wrong_path_c = trap_decision || br_rec_fire_c ||
                                      (redirect_valid && (fe_bpu_en_i || arb_sys_redirect));

        always_ff @(posedge clk) begin : ff_l0_gens
          if (rst) begin
            l0_en_q        <= 1'b0;
            l0_perm_gen_q  <= 16'd1;
            l0_ver_q       <= 16'd1;
            l0_inst_gen_q  <= 16'd1;
            l0_owner_gen_q <= 16'd1;
          end else begin
            l0_en_q <= l0_en_c;
            if (l0_wrap_flush_c) begin
              l0_perm_gen_q  <= 16'd1;
              l0_ver_q       <= 16'd1;
              l0_inst_gen_q  <= 16'd1;
              l0_owner_gen_q <= 16'd1;
            end else begin
              if (tlb_satp_write || tlb_sfence_valid || csr_we ||
                  trap_decision || csr_mret_valid || csr_sret_commit) begin
                l0_perm_gen_q <= l0_perm_gen_q + 16'd1;
              end
              if (loc_fence_valid_c || l0_en_fall_c) begin
                l0_ver_q <= l0_ver_q + 16'd1;
              end
              if (tlb_satp_write || tlb_sfence_valid || trap_decision ||
                  csr_mret_valid || csr_sret_commit) begin
                l0_owner_gen_q <= l0_owner_gen_q + 16'd1;
              end
              if (loc_fence_valid_c || l0_en_fall_c || tlb_satp_write || tlb_sfence_valid ||
                  csr_we || trap_decision || csr_mret_valid || csr_sret_commit) begin
                l0_inst_gen_q <= l0_inst_gen_q + 16'd1;
              end
            end
          end
        end

        // Exact Store Queue & post-translate Drain FIFO PA overlap checks
        logic l0_sq_overlap_c, l0_sq_overlap2_c;
        always_comb begin : comb_l0_sq_overlap
          logic sq_av_v;
          logic [CORE_XLEN-1:0] sq_a_v;
          logic [2:0] sq_sz_v;
          logic [CORE_IDX_W-1:0] sq_ridx_v;
          logic sq_older0_v, sq_older1_v, sq_x8_v;
          logic [ST_FIFO_PTR_W-1:0] sf_idx_v;
          l0_sq_overlap_c  = 1'b0;
          l0_sq_overlap2_c = 1'b0;
          sq_av_v          = 1'b0;
          sq_a_v           = {CORE_XLEN{1'b0}};
          sq_sz_v          = 3'd3;
          sq_ridx_v        = {CORE_IDX_W{1'b0}};
          sq_older0_v      = 1'b0;
          sq_older1_v      = 1'b0;
          sq_x8_v          = 1'b0;
          sf_idx_v         = {ST_FIFO_PTR_W{1'b0}};
          if (sq_count != '0) begin
            if (csr_v || csr_v_xl) begin
              l0_sq_overlap_c  = 1'b1;
              l0_sq_overlap2_c = 1'b1;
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
                    l0_sq_overlap_c = 1'b1;
                  end
                  if (sq_older1_v && (!sq_av_v ||
                      (xlate_active_c
                       ? (sq_x8_v || (sq_a_v[11:3] == uc_l0_pa2_c[11:3]))
                       : (CORE_L0_EXACT_SQ
                          ? pa_byte_overlap(sq_a_v, sq_sz_v, uc_l0_pa2_c, lq_req2.size)
                          : ((sq_a_v[63:6] == uc_l0_pa2_c[63:6]) ||
                             ((sq_a_v + 64'd8) >> 6 == {6'd0, uc_l0_pa2_c[63:6]})))))) begin
                    l0_sq_overlap2_c = 1'b1;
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
                l0_sq_overlap_c = 1'b1;
              end
              if (st_fifo_pa_hi_v_q[sf_idx_v] ||
                  (CORE_L0_EXACT_SQ
                   ? pa_byte_overlap(st_fifo_pa[sf_idx_v], st_fifo_size[sf_idx_v],
                                     uc_l0_pa2_c, lq_req2.size)
                   : ((st_fifo_pa[sf_idx_v][63:6] == uc_l0_pa2_c[63:6]) ||
                      ((st_fifo_pa[sf_idx_v] + 64'd8) >> 6 == {6'd0, uc_l0_pa2_c[63:6]})))) begin
                l0_sq_overlap2_c = 1'b1;
              end
            end
          end
        end

        logic l0_fast_cand_c, l0_fast2_cand_c;
        assign l0_fast2_cand_c = CORE_DUAL_MEM && l0_en_c && (!lq_req2_ztso_w || CORE_ZTSO_SNOOP_EN) &&
                                 !(lq_req2_ztso_w && ztso_track_almost_full_eff_c) && !ztso_mid_macro_ld1_c && !lq2_st_aq_block_c &&
                                 (!uc_l0_rsp2_valid_q || uc_l0_rsp2_consumed_c) &&
                                 lq_req2_valid && !dcache_flush &&
                                 !wcb_ld1_block_c && !wcb_st_strict_wait_c &&
                                 !csr_v && !csr_v_xl &&
                                 ((!xlate_active_c && !fe_lbuf_pmp_any_en_c &&
                                   (!CORE_HAS_PMP || (eff_priv_c == mosaic_csr_pkg::MOSAIC_PRIV_M))) ||
                                  lq_udtlb_ld1_ok_c) &&
                                 !h_guest_mem[lq_req2.id.rob_index] &&
                                 !(sq_inflight_eff_c &&
                                   (sq_inflight_cmo_q || sq_inflight_cross_q ||
                                    (CORE_L0_EXACT_SQ
                                     ? pa_byte_overlap(sq_inflight_pa_q, sq_inflight_size_q, uc_l0_pa2_c, lq_req2.size)
                                     : (sq_inflight_pa_q[63:6] == uc_l0_pa2_c[63:6])))) &&
                                 !l0_sq_overlap2_c &&
                                 !(sq_drain_valid &&
                                   (CORE_L0_EXACT_SQ
                                    ? pa_byte_overlap(sq_drain_pa_c, sq_drain_req.size, uc_l0_pa2_c, lq_req2.size)
                                    : ((sq_drain_pa_c[63:6] == uc_l0_pa2_c[63:6]) ||
                                       (((sq_drain_pa_c + 64'd8) >> 6) == {6'd0, uc_l0_pa2_c[63:6]}) ||
                                       sq_drain_req.size[2]))) &&
                                 !ser_hold_valid_q && !ser_dev_out_q &&
                                 !lq_req2.we && !amo_active_c &&
                                 !(amo_atomic_valid && mosaic_uop_pkg::uop_id_eq(lq_req2.id, amo_atomic_id)) &&
                                 !lq_req2.is_amo && !lq_req2.is_lr && !lq_req2.is_sc &&
                                 !lq_req2.aq && !lq_req2.rl && !lq_req2.size[2] &&
                                 !fp_state_dep_mem[lq_req2.id.rob_index] &&
                                 uc_l0_nat_aligned2_c &&
                                 mosaic_cfg_pkg::mosaic_pa_is_ram(uc_l0_pa2_c) &&
                                 mosaic_cfg_pkg::mosaic_pa_is_ram(uc_l0_pa2_c + uc_l0_size2_bytes_c - 64'd1) &&
                                 mosaic_cfg_pkg::mosaic_pa_cacheable(uc_l0_pa2_c) &&
                                 mosaic_cfg_pkg::mosaic_pa_normal(uc_l0_pa2_c) &&
                                 !mosaic_uop_pkg::is_device_addr(uc_l0_pa2_c);

        assign l0_fast_cand_c = l0_en_c && (!lq_req_ztso_w || CORE_ZTSO_SNOOP_EN) &&
                                !(lq_req_ztso_w && ztso_track_full_eff_c) && !ztso_ep_ld0_blk_c && !ztso_mid_macro_ld0_c && !lq_st_aq_block_c &&
                                (!uc_l0_rsp_valid_q || uc_l0_rsp_consumed_c) &&
                                lq_tx_valid && !dcache_flush &&
                                !wcb_ld0_block_c && !wcb_st_strict_wait_c &&
                                !(sq_inflight_eff_c &&
                                  (sq_inflight_cmo_q || sq_inflight_cross_q ||
                                   (CORE_L0_EXACT_SQ
                                    ? pa_byte_overlap(sq_inflight_pa_q, sq_inflight_size_q, uc_l0_pa_c, lq_tx_req.size)
                                    : (sq_inflight_pa_q[63:6] == uc_l0_pa_c[63:6])))) &&
                                !l0_sq_overlap_c &&
                                !(sq_drain_valid &&
                                  (CORE_L0_EXACT_SQ
                                   ? pa_byte_overlap(sq_drain_pa_c, sq_drain_req.size, uc_l0_pa_c, lq_tx_req.size)
                                   : ((sq_drain_pa_c[63:6] == uc_l0_pa_c[63:6]) ||
                                      (((sq_drain_pa_c + 64'd8) >> 6) == {6'd0, uc_l0_pa_c[63:6]}) ||
                                      sq_drain_req.size[2]))) &&
                                !ser_hold_valid_q && !ser_dev_out_q &&
                                !lq_tx_req.we && !amo_active_c &&
                                !(amo_atomic_valid && mosaic_uop_pkg::uop_id_eq(lq_tx_req.id, amo_atomic_id)) &&
                                !lq_tx_req.is_amo && !lq_tx_req.is_lr && !lq_tx_req.is_sc &&
                                !lq_tx_req.aq && !lq_tx_req.rl && !lq_tx_req.size[2] &&
                                !(h_load_c || csr_v || csr_v_xl) && (lq_tx_pbmt_c == 2'd0) &&
                                !fp_state_dep_mem[lq_tx_req.id.rob_index] &&
                                uc_l0_nat_aligned_c &&
                                mosaic_cfg_pkg::mosaic_pa_is_ram(uc_l0_pa_c) &&
                                mosaic_cfg_pkg::mosaic_pa_is_ram(uc_l0_pa_c + uc_l0_size_bytes_c - 64'd1) &&
                                mosaic_cfg_pkg::mosaic_pa_cacheable(uc_l0_pa_c) &&
                                mosaic_cfg_pkg::mosaic_pa_normal(uc_l0_pa_c) &&
                                !mosaic_uop_pkg::is_device_addr(uc_l0_pa_c);

        // Registered acceptance + external snoop / store-update invalidations
        logic        l0_inv_store_q, l0_upd_store_q, l0_inv_amo_q, l0_inv_cmo_q, l0_inv_cross_q;
        logic        l0_snoop_q, l0_snoop_all_q;
        logic [63:0] l0_inv_store_pa_q, l0_upd_pa_q, l0_upd_wdata_q, l0_inv_amo_pa_q, l0_inv_cmo_pa_q, l0_snoop_pa_q;
        logic [7:0]  l0_upd_wstrb_q;
        logic        l0_sq_unaligned_c, l0_sq_word_cross_c;
        logic        l0_upd_sq_ram_ok_c, l0_upd_sq_qual_c, l0_upd_sq_ok_c, l0_st_sq_inv_c;
        logic [7:0]  l0_upd_sq_wstrb_c;
        logic [63:0] l0_upd_sq_wdata_c;

        assign l0_sq_unaligned_c  = (sq_drain_pa_c[2:0] & ((3'd1 << sq_drain_req.size[1:0]) - 3'd1)) != 3'd0;
        assign l0_sq_word_cross_c = ({1'b0, sq_drain_pa_c[2:0]} + (4'd1 << sq_drain_req.size[1:0])) > 4'd8;
        assign l0_upd_sq_ram_ok_c = mosaic_cfg_pkg::mosaic_pa_is_ram(sq_drain_pa_c) &&
                                    mosaic_cfg_pkg::mosaic_pa_cacheable(sq_drain_pa_c) &&
                                    mosaic_cfg_pkg::mosaic_pa_normal(sq_drain_pa_c) &&
                                    !mosaic_uop_pkg::is_device_addr(sq_drain_pa_c) &&
                                    (st_fifo_pbmt[st_fifo_head_q] == 2'd0);
        assign l0_upd_sq_qual_c   = sq_drain_valid && !sq_drain_req.size[2] &&
                                    !sq_drain_req.is_amo && !sq_drain_req.is_sc &&
                                    !l0_sq_unaligned_c && !l0_sq_word_cross_c &&
                                    (!CORE_L0_WAVE11B || l0_upd_sq_ram_ok_c);
        assign l0_upd_sq_ok_c     = CORE_L0_WAVE11B ? 1'b0 : l0_upd_sq_qual_c;
        assign l0_upd_sq_wstrb_c  = mosaic_uop_pkg::expected_wstrb(sq_drain_req.size, sq_drain_pa_c[2:0]);
        assign l0_upd_sq_wdata_c  = sq_drain_req.store_data << {sq_drain_pa_c[2:0], 3'b000};
        assign l0_st_sq_inv_c     = sq_drain_valid && !sq_drain_req.size[2] && !l0_upd_sq_qual_c;

        always_ff @(posedge clk) begin : ff_l0_invs
          if (rst) begin
            l0_inv_store_q    <= 1'b0;
            l0_upd_store_q    <= 1'b0;
            l0_inv_amo_q      <= 1'b0;
            l0_inv_cmo_q      <= 1'b0;
            l0_inv_cross_q    <= 1'b0;
            l0_snoop_q        <= 1'b0;
            l0_snoop_all_q    <= 1'b0;
            l0_inv_store_pa_q <= 64'd0;
            l0_upd_pa_q       <= 64'd0;
            l0_upd_wdata_q    <= 64'd0;
            l0_upd_wstrb_q    <= 8'd0;
            l0_inv_amo_pa_q   <= 64'd0;
            l0_inv_cmo_pa_q   <= 64'd0;
            l0_snoop_pa_q     <= 64'd0;
          end else begin
            logic sc_acc_v, vc_acc_v, sc_upd_v, sc_upd_delay_v;
            sc_acc_v = ep_mem_req_valid && ep_mem_req_ready && ep_mem_req.we;
            vc_acc_v = vec_mem_req_valid && vec_mem_req_ready && vec_mem_req_we;
            sc_upd_v = sc_acc_v && !ep_mem_req.amo && !ep_mem_req.size[2] &&
                       ((ep_mem_req.addr[2:0] & ((3'd1 << ep_mem_req.size[1:0]) - 3'd1)) == 3'd0) &&
                       (({1'b0, ep_mem_req.addr[5:0]} + (7'd1 << ep_mem_req.size[1:0])) <= 7'd64);
            sc_upd_delay_v = sc_upd_v &&
                             !(st_pop_c && l0_upd_sq_ok_c && (ep_mem_req.addr[63:6] == sq_drain_pa_c[63:6]));
            if (CORE_L0_WAVE11B) begin
              l0_upd_store_q <= st_pop_c && l0_upd_sq_qual_c;
              l0_upd_pa_q    <= sq_drain_pa_c;
              l0_upd_wdata_q <= l0_upd_sq_wdata_c;
              l0_upd_wstrb_q <= l0_upd_sq_wstrb_c;
            end else begin
              l0_upd_store_q <= sc_upd_delay_v;
              l0_upd_pa_q    <= ep_mem_req.addr;
              l0_upd_wdata_q <= ep_mem_req.wdata;
              l0_upd_wstrb_q <= ep_mem_req.wstrb;
            end
            l0_inv_store_q    <= (sc_acc_v && !sc_upd_v) || vc_acc_v;
            l0_inv_store_pa_q <= vc_acc_v ? vec_mem_req_addr : ep_mem_req.addr;
            l0_inv_amo_q      <= (ser_take_c && ser_is_amo_c) || dcache_inv_valid ||
                                 (ep_mem_req_valid && ep_mem_req_ready && ep_mem_req.amo);
            l0_inv_amo_pa_q   <= dcache_inv_valid ? dcache_inv_addr
                               : ((ser_take_c && ser_is_amo_c) ? ser_addr_c : ep_mem_req.addr);
            l0_inv_cmo_q      <= ep_mem_req_valid && ep_mem_req_ready && ep_mem_req.size[2];
            l0_inv_cmo_pa_q   <= ep_mem_req.addr;
            l0_inv_cross_q    <= (st_pop_c && sq_drain_pa_hi_v_c) ||
                                 (sc_acc_v &&
                                  (({1'b0, ep_mem_req.addr[5:0]} + (7'd1 << ep_mem_req.size[1:0])) > 7'd64)) ||
                                 (vc_acc_v && (vec_mem_req_addr[5:0] > 6'd56)) ||
                                 (sc_acc_v && vc_acc_v && (ep_mem_req.addr[63:6] != vec_mem_req_addr[63:6]));
            l0_snoop_q        <= ext_write_valid || w22_dmem_wr_inv_c;
            l0_snoop_pa_q     <= ext_write_valid ? ext_write_addr : w22_dmem_wr_pa_c;
            l0_snoop_all_q    <= loc_snoop_all_i || (ext_write_valid && w22_dmem_wr_inv_c) ||
                                 (ext_write_valid &&
                                  (({1'b0, ext_write_addr[5:0]} + {3'd0, ext_write_bytes}) > 7'd64));
          end
        end

        logic        l0_snoop_eff_c, l0_snoop_all_eff_c;
        logic [63:0] l0_snoop_pa_eff_c;
        logic        l0_ext_wr_v_c;
        logic [63:0] l0_ext_wr_pa_c;
        assign l0_ext_wr_v_c      = ext_write_valid || w22_dmem_wr_inv_c;
        assign l0_ext_wr_pa_c     = ext_write_valid ? ext_write_addr : w22_dmem_wr_pa_c;
        assign l0_snoop_eff_c     = l0_ext_wr_v_c || l0_snoop_q;
        assign l0_snoop_pa_eff_c  = l0_ext_wr_v_c ? l0_ext_wr_pa_c : l0_snoop_pa_q;
        assign l0_snoop_all_eff_c = loc_snoop_all_i || l0_snoop_all_q ||
                                    (ext_write_valid && w22_dmem_wr_inv_c) ||
                                    (ext_write_valid &&
                                     (({1'b0, ext_write_addr[5:0]} + {3'd0, ext_write_bytes}) > 7'd64)) ||
                                    (l0_ext_wr_v_c && l0_snoop_q &&
                                     (l0_ext_wr_pa_c[63:6] != l0_snoop_pa_q[63:6]));

        logic        l0_st_vc_c, l0_upd_store_c, l0_upd_spill_inv_c, l0_inv_store_c;
        logic        l0_inv_ctx_c, l0_inv_all_c, l0_inv_page_c, l0_ser_amo_q_c;
        logic        l0_inv_amo_c, l0_inv_cmo_c, l0_req_pin_c;
        logic [63:0] l0_upd_store_pa_c, l0_upd_store_wdata_c, l0_inv_store_pa_c, l0_inv_amo_pa_c, l0_inv_cmo_pa_c;
        logic [7:0]  l0_upd_store_wstrb_c;

        assign l0_st_vc_c           = vec_mem_req_valid && vec_mem_req_we;
        assign l0_upd_store_c       = l0_upd_sq_ok_c || l0_upd_store_q;
        assign l0_upd_store_pa_c    = l0_upd_sq_ok_c ? sq_drain_pa_c        : l0_upd_pa_q;
        assign l0_upd_store_wdata_c = l0_upd_sq_ok_c ? l0_upd_sq_wdata_c    : l0_upd_wdata_q;
        assign l0_upd_store_wstrb_c = l0_upd_sq_ok_c ? l0_upd_sq_wstrb_c    : l0_upd_wstrb_q;
        assign l0_upd_spill_inv_c   = l0_upd_sq_ok_c && l0_upd_store_q &&
                                      (sq_drain_pa_c[63:6] != l0_upd_pa_q[63:6]);
        assign l0_inv_store_c       = l0_inv_store_q || l0_st_sq_inv_c ||
                                      l0_st_vc_c || l0_upd_spill_inv_c;
        assign l0_inv_store_pa_c    = l0_inv_store_q ? l0_inv_store_pa_q
                                    : (l0_st_vc_c ? vec_mem_req_addr
                                    : (l0_st_sq_inv_c ? sq_drain_pa_c : l0_upd_pa_q));

        assign l0_ser_amo_q_c  = ser_hold_valid_q && (ser_hold_q.is_amo || ser_hold_q.is_lr || ser_hold_q.is_sc);
        assign l0_inv_amo_c    = l0_inv_amo_q || l0_ser_amo_q_c;
        assign l0_inv_amo_pa_c = l0_inv_amo_q ? l0_inv_amo_pa_q : (ser_hold_q.base + ser_hold_q.imm);
        assign l0_inv_cmo_c    = l0_inv_cmo_q || (sq_drain_valid && sq_drain_req.size[2]);
        assign l0_inv_cmo_pa_c = l0_inv_cmo_q ? l0_inv_cmo_pa_q : sq_drain_pa_c;
        assign l0_inv_page_c   = tlb_sfence_valid && sys_sfence_has_va_q && !xlate_active_c;
        assign l0_inv_ctx_c    = tlb_satp_write || tlb_sfence_valid ||
                                 tlb_hfence_vvma_valid || tlb_hfence_gvma_valid || csr_we ||
                                 trap_decision || csr_mret_valid || csr_sret_commit ||
                                 (sys_wb_valid && !sys_exc && (sys_mret_q || sys_sret_q));
        assign l0_inv_all_c    = loc_fence_valid_c || l0_en_fall_c || l0_wrap_flush_c ||
                                 l0_snoop_all_eff_c || l0_inv_cross_q || dcache_flush ||
                                 (l0_st_sq_inv_c && l0_st_vc_c && (sq_drain_pa_c[63:6] != vec_mem_req_addr[63:6])) ||
                                 (l0_inv_store_q && l0_st_sq_inv_c && (l0_inv_store_pa_q[63:6] != sq_drain_pa_c[63:6])) ||
                                 (l0_inv_store_q && l0_st_vc_c && (l0_inv_store_pa_q[63:6] != vec_mem_req_addr[63:6])) ||
                                 (l0_upd_spill_inv_c && (l0_inv_store_q || l0_st_vc_c || l0_st_sq_inv_c)) ||
                                 (l0_upd_sq_ok_c && l0_upd_store_q && (sq_drain_pa_c[63:6] == l0_upd_pa_q[63:6])) ||
                                 (l0_st_vc_c && (vec_mem_req_addr[5:0] > 6'd56)) ||
                                 (l0_st_sq_inv_c && (sq_drain_pa_hi_v_c ||
                                  (({1'b0, sq_drain_pa_c[5:0]} + (7'd1 << sq_drain_req.size[1:0])) > 7'd64)));
        assign l0_req_pin_c    = rob_head_valid[0] && mosaic_uop_pkg::uop_id_eq(lq_tx_req.id, rob_head_id);

        // Dual parallel L1D fill ports with physical-PA store-conflict guards (Lever L6B)
        // + clean Lever L8 idle-Port-1 hit-only pre-fill acceptance.
        logic        l0_dc_p0_ok_c, l0_dc_p1_ok_c;
        logic        l0_dc_fill_st_conf_c, l0_dc_fill1_st_conf_c;
        logic [63:0] l0_dc_sel_pa_c;
        logic [CORE_CACHE_LINE_BYTES*8-1:0] l0_dc_sel_line_c;
        logic        l0_dc_p0_is_l8_c, l0_dc_p1_is_l8_c;
        logic        l0_p0_l8_bk_conf_c, l0_p1_l8_bk_conf_c;
        assign l0_p0_l8_bk_conf_c = (l0_fast_cand_c  && (uc_l0_pa_c[7:6]  == dc_cpu_rsp_line_pa[7:6])) ||
                                    (l0_fast2_cand_c && (uc_l0_pa2_c[7:6] == dc_cpu_rsp_line_pa[7:6]));
        assign l0_p1_l8_bk_conf_c = (l0_fast_cand_c  && (uc_l0_pa_c[7:6]  == dc_cpu_rsp2_line_pa[7:6])) ||
                                    (l0_fast2_cand_c && (uc_l0_pa2_c[7:6] == dc_cpu_rsp2_line_pa[7:6]));
        assign l0_dc_p0_is_l8_c = ENABLE_POSTDEC_MPP && dc_cpu_rsp_is_imc_c  && l8_inflight_fill_ok_w && !l0_p0_l8_bk_conf_c;
        assign l0_dc_p1_is_l8_c = ENABLE_POSTDEC_MPP && dc_cpu_rsp2_is_imc_c && l8_inflight_fill_ok_w && !l0_p1_l8_bk_conf_c;
        assign l0_dc_p0_ok_c = dc_cpu_rsp_valid && dc_cpu_rsp_line_valid && !dc_cpu_rsp.fault &&
                               (!CORE_L1D_NB_EN ||
                                ((!dc_cpu_rsp_is_imc_c || l0_dc_p0_is_l8_c) && !dc_cpu_rsp_is_vec_c &&
                                 !dc_cpu_rsp_is_pf_c && !dc_cpu_rsp_is_wcb_c &&
                                 !dc_cpu_rsp_nb_killed_c && !dc_cpu_rsp_l0_stale_c));
        assign l0_dc_p1_ok_c = CORE_L1D_NB_EN && dc_cpu_rsp2_valid && dc_cpu_rsp2_line_valid &&
                               !dc_cpu_rsp2.fault &&
                               (!dc_cpu_rsp2_is_imc_c || l0_dc_p1_is_l8_c) && !dc_cpu_rsp2_is_vec_c &&
                               !dc_cpu_rsp2_is_pf_c && !dc_cpu_rsp2_is_wcb_c &&
                               !dc_cpu_rsp2_nb_killed_c && !dc_cpu_rsp2_l0_stale_c;
        assign l0_dc_sel_pa_c   = (CORE_L0_WAVE11B || l0_dc_p0_ok_c) ? dc_cpu_rsp_line_pa : dc_cpu_rsp2_line_pa;
        assign l0_dc_sel_line_c = (CORE_L0_WAVE11B || l0_dc_p0_ok_c) ? dc_cpu_rsp_line    : dc_cpu_rsp2_line;

        always_comb begin : comb_l0_fill_conf
          logic [ST_FIFO_PTR_W-1:0] sf_idx_v;
          logic                     sqd_cross_v, sf_cross_v;
          l0_dc_fill_st_conf_c  = 1'b0;
          l0_dc_fill1_st_conf_c = 1'b0;
          sf_idx_v              = {ST_FIFO_PTR_W{1'b0}};
          sqd_cross_v           = (({1'b0, sq_drain_pa_c[5:0]} + (7'd1 << sq_drain_req.size[1:0])) > 7'd64) ||
                                  sq_drain_pa_hi_v_c;
          sf_cross_v            = 1'b0;
          if (CORE_L1D_NB_EN) begin
            // Lever L6B: all addresses compared here (`l0_dc_sel_pa_c`, `dc_cpu_rsp2_line_pa`,
            // `sq_inflight_pa_q`, `sq_drain_pa_c`, `st_fifo_pa`, WCB tags, `l0_upd/inv_pa_q`)
            // are already resolved PHYSICAL addresses (PA), so exact PA[63:6] disambiguation
            // is 100% sound under Sv39/Sv48 virtual aliasing while keeping H-ext/flush/inv/AMO/CMO conservative!
            if (dcache_flush || dcache_inv_valid ||
                ((csr_v || csr_v_xl) &&
                 (sq_inflight || sq_drain_valid || (st_fifo_cnt_q != {CORE_SQ_CNT_W{1'b0}}) ||
                  l0_upd_store_q || l0_inv_store_q || l0_inv_amo_q || l0_inv_cmo_q || l0_snoop_q ||
                  (CORE_WCB_ACT_EN && (!wcb_empty_c || wcb_dc_inflight_q))))) begin
              l0_dc_fill_st_conf_c  = 1'b1;
              l0_dc_fill1_st_conf_c = 1'b1;
            end else begin
              if (l0_inv_amo_q || l0_inv_cmo_q || l0_snoop_q ||
                  (l0_upd_store_q && (l0_upd_pa_q[63:6] == l0_dc_sel_pa_c[63:6])) ||
                  (l0_inv_store_q && (l0_inv_store_pa_q[63:6] == l0_dc_sel_pa_c[63:6]))) begin
                l0_dc_fill_st_conf_c = 1'b1;
              end
              if (l0_inv_amo_q || l0_inv_cmo_q || l0_snoop_q ||
                  (l0_upd_store_q && (l0_upd_pa_q[63:6] == dc_cpu_rsp2_line_pa[63:6])) ||
                  (l0_inv_store_q && (l0_inv_store_pa_q[63:6] == dc_cpu_rsp2_line_pa[63:6]))) begin
                l0_dc_fill1_st_conf_c = 1'b1;
              end
              if (CORE_WCB_ACT_EN &&
                  wcb_line_conflicts(l0_dc_sel_pa_c[63:6], wcb_line_valid_c,
                                     wcb_line_tag_flat_c, wcb_dc_inflight_q, wcb_dc_inflight_pa_q[63:6])) begin
                l0_dc_fill_st_conf_c = 1'b1;
              end
              if (CORE_WCB_ACT_EN &&
                  wcb_line_conflicts(dc_cpu_rsp2_line_pa[63:6], wcb_line_valid_c,
                                     wcb_line_tag_flat_c, wcb_dc_inflight_q, wcb_dc_inflight_pa_q[63:6])) begin
                l0_dc_fill1_st_conf_c = 1'b1;
              end
              if (sq_inflight &&
                  (sq_inflight_cmo_q || sq_inflight_cross_q ||
                   (sq_inflight_pa_q[63:6] == l0_dc_sel_pa_c[63:6]))) begin
                l0_dc_fill_st_conf_c = 1'b1;
              end
              if (sq_inflight &&
                  (sq_inflight_cmo_q || sq_inflight_cross_q ||
                   (sq_inflight_pa_q[63:6] == dc_cpu_rsp2_line_pa[63:6]))) begin
                l0_dc_fill1_st_conf_c = 1'b1;
              end
              if (sq_drain_valid &&
                  (sq_drain_req.size[2] || sqd_cross_v || (sq_drain_pa_c[63:6] == l0_dc_sel_pa_c[63:6]))) begin
                l0_dc_fill_st_conf_c = 1'b1;
              end
              if (sq_drain_valid &&
                  (sq_drain_req.size[2] || sqd_cross_v || (sq_drain_pa_c[63:6] == dc_cpu_rsp2_line_pa[63:6]))) begin
                l0_dc_fill1_st_conf_c = 1'b1;
              end
              for (int unsigned k = 0; k < CORE_SQ_N; k++) begin
                if (CORE_SQ_CNT_W'(k) < st_fifo_cnt_q) begin
                  sf_idx_v   = st_fifo_ptr_add(st_fifo_head_q, ST_FIFO_PTR_W'(k));
                  sf_cross_v = (({1'b0, st_fifo_pa[sf_idx_v][5:0]} + (7'd1 << st_fifo_size[sf_idx_v][1:0])) > 7'd64) ||
                               st_fifo_pa_hi_v_q[sf_idx_v];
                  if (st_fifo_size[sf_idx_v][2] || sf_cross_v ||
                      (st_fifo_pa[sf_idx_v][63:6] == l0_dc_sel_pa_c[63:6])) begin
                    l0_dc_fill_st_conf_c = 1'b1;
                  end
                  if (st_fifo_size[sf_idx_v][2] || sf_cross_v ||
                      (st_fifo_pa[sf_idx_v][63:6] == dc_cpu_rsp2_line_pa[63:6])) begin
                    l0_dc_fill1_st_conf_c = 1'b1;
                  end
                end
              end
            end
          end
        end

        logic         l0_fill_v_c, l0_fill2_v_c;
        logic [63:0]  l0_fill_pa_c, l0_fill2_pa_c;
        logic [3:0]   l0_fill_smask_c, l0_fill2_smask_c;
        logic [511:0] l0_fill_data_c, l0_fill2_data_c;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [31:0]  l0_l6b_fill_save_ctr_q;
        /* verilator lint_on UNUSEDSIGNAL */
        always_ff @(posedge clk) begin : ff_l0_l6b_save_ctr
          if (rst) begin
            l0_l6b_fill_save_ctr_q <= 32'd0;
          end else if ((l0_fill_v_c || l0_fill2_v_c) && xlate_active_c && !(csr_v || csr_v_xl) &&
                       (sq_inflight || sq_drain_valid || (st_fifo_cnt_q != {CORE_SQ_CNT_W{1'b0}}) ||
                        l0_upd_store_q || l0_inv_store_q ||
                        (CORE_WCB_ACT_EN && (!wcb_empty_c || wcb_dc_inflight_q)))) begin
            l0_l6b_fill_save_ctr_q <= l0_l6b_fill_save_ctr_q + 32'd1;
          end
        end

        assign l0_fill_v_c  = l0_en_c &&
                              (CORE_L0_WAVE11B ? l0_dc_p0_ok_c : (l0_dc_p0_ok_c || l0_dc_p1_ok_c)) &&
                              !l0_dc_fill_st_conf_c && !l0_inv_all_c && !l0_inv_ctx_c &&
                              mosaic_cfg_pkg::mosaic_pa_is_ram(l0_dc_sel_pa_c) &&
                              mosaic_cfg_pkg::mosaic_pa_cacheable(l0_dc_sel_pa_c) &&
                              mosaic_cfg_pkg::mosaic_pa_normal(l0_dc_sel_pa_c) &&
                              !mosaic_uop_pkg::is_device_addr(l0_dc_sel_pa_c);
        assign l0_fill2_v_c = CORE_L0_WAVE11B && l0_en_c && l0_dc_p1_ok_c &&
                              !l0_dc_fill1_st_conf_c && !l0_inv_all_c && !l0_inv_ctx_c &&
                              mosaic_cfg_pkg::mosaic_pa_is_ram(dc_cpu_rsp2_line_pa) &&
                              mosaic_cfg_pkg::mosaic_pa_cacheable(dc_cpu_rsp2_line_pa) &&
                              mosaic_cfg_pkg::mosaic_pa_normal(dc_cpu_rsp2_line_pa) &&
                              !mosaic_uop_pkg::is_device_addr(dc_cpu_rsp2_line_pa);

        if (CORE_CACHE_LINE_BYTES == 32) begin : g_prod_l0_dc32
          assign l0_fill_pa_c     = {l0_dc_sel_pa_c[63:6], 6'd0};
          assign l0_fill_smask_c  = l0_dc_sel_pa_c[5] ? 4'b1100 : 4'b0011;
          assign l0_fill_data_c   = l0_dc_sel_pa_c[5]
                                  ? {l0_dc_sel_line_c[255:0], 256'd0}
                                  : {256'd0, l0_dc_sel_line_c[255:0]};
          assign l0_fill2_pa_c    = {dc_cpu_rsp2_line_pa[63:6], 6'd0};
          assign l0_fill2_smask_c = dc_cpu_rsp2_line_pa[5] ? 4'b1100 : 4'b0011;
          assign l0_fill2_data_c  = dc_cpu_rsp2_line_pa[5]
                                  ? {dc_cpu_rsp2_line[255:0], 256'd0}
                                  : {256'd0, dc_cpu_rsp2_line[255:0]};
        end else begin : g_prod_l0_dc64
          assign l0_fill_pa_c     = {l0_dc_sel_pa_c[63:6], 6'd0};
          assign l0_fill_smask_c  = 4'b1111;
          assign l0_fill_data_c   = 512'(l0_dc_sel_line_c);
          assign l0_fill2_pa_c    = {dc_cpu_rsp2_line_pa[63:6], 6'd0};
          assign l0_fill2_smask_c = 4'b1111;
          assign l0_fill2_data_c  = 512'(dc_cpu_rsp2_line);
        end

        logic        l0_req_hit_w, l0_req2_hit_w;
        logic [63:0] l0_req_data_w, l0_req2_data_w;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [63:0] l0_req_rdata_q_w, l0_req2_rdata_q_w;
        /* verilator lint_on UNUSEDSIGNAL */
        logic [31:0] l0_hit_cnt_w, l0_inv_cnt_w;
        /* verilator lint_off UNUSEDSIGNAL */
        logic        l0_evict_valid_w;
        logic [57:0] l0_evict_pa_line_w;
        /* verilator lint_on UNUSEDSIGNAL */

        mosaic_tile_l0 #(
            .SETS               (L0_SETS),
            .WAYS               (L0_WAYS),
            .LINES_PER_PAGE     (L0_LPP),
            .BANKED_EN          (CORE_L0_WAVE11B),
            .SYNC_DATA_RD       (CORE_L0_WAVE11B),
            .NUM_BANKS          (L0_BANKS),
            .USE_ICS55_HARD_SRAM(USE_ICS55_HARD_SRAM)
        ) u_uc_tile_l0 (
            .clk_i               (clk),
            .rst_i               (rst),
            .page_mode_i         (1'b1),
            .st_upd_en_i         (1'b1),
            .req_valid_i         (l0_fast_cand_c),
            .req_pa_i            (uc_l0_pa_c),
            .req_size_i          (lq_tx_req.size[1:0]),
            .req_line_inst_gen_i (l0_inst_gen_q),
            .req_line_ver_i      (l0_ver_q),
            .req_perm_gen_i      (l0_perm_gen_q),
            .req_asid_i          (csr_satp[59:44]),
            .req_owner_gen_i     (l0_owner_gen_q),
            .req_hart_id_i       (2'(HART_ID)),
            .req_priv_i          (eff_priv_c),
            .req_virt_i          (csr_v),
            .req_vmid_i          (csr_hgatp[57:44]),
            .req_pin_i           (l0_req_pin_c),
            .req_hit_o           (l0_req_hit_w),
            .req_fallback_o      (),
            .req_data_o          (l0_req_data_w),
            .req_rdata_q_o       (l0_req_rdata_q_w),
            .req_hit_way_o       (),
            .req2_valid_i        (l0_fast2_cand_c),
            .req2_pa_i           (uc_l0_pa2_c),
            .req2_size_i         (lq_req2.size[1:0]),
            .req2_line_inst_gen_i(l0_inst_gen_q),
            .req2_line_ver_i     (l0_ver_q),
            .req2_perm_gen_i     (l0_perm_gen_q),
            .req2_asid_i         (csr_satp[59:44]),
            .req2_owner_gen_i    (l0_owner_gen_q),
            .req2_hart_id_i      (2'(HART_ID)),
            .req2_priv_i         (eff_priv_c),
            .req2_virt_i         (csr_v),
            .req2_vmid_i         (csr_hgatp[57:44]),
            .req2_hit_o          (l0_req2_hit_w),
            .req2_fallback_o     (),
            .req2_data_o         (l0_req2_data_w),
            .req2_rdata_q_o      (l0_req2_rdata_q_w),
            .req2_hit_way_o      (),
            .fill_valid_i        (l0_fill_v_c),
            .fill_clean_ok_i     (!l0_inv_all_c && !l0_inv_ctx_c),
            .fill_conf_i         (2'd3),
            .fill_pa_i           (l0_fill_pa_c),
            .fill_sector_mask_i  (l0_fill_smask_c),
            .fill_data_i         (l0_fill_data_c),
            .fill_line_inst_gen_i(l0_inst_gen_q),
            .fill_line_ver_i     (l0_ver_q),
            .fill_perm_gen_i     (l0_perm_gen_q),
            .fill_asid_i         (csr_satp[59:44]),
            .fill_owner_gen_i    (l0_owner_gen_q),
            .fill_hart_id_i      (2'(HART_ID)),
            .fill_priv_i         (eff_priv_c),
            .fill_virt_i         (csr_v),
            .fill_vmid_i         (csr_hgatp[57:44]),
            .fill_spec_i         (l0_spec_wrong_path_c || (l0_dc_p0_is_l8_c && l8_inflight_spec_w)),
            .fill_installed_o    (),
            .fill_rejected_o     (),
            .evict_valid_o       (l0_evict_valid_w),
            .evict_pa_line_o     (l0_evict_pa_line_w),
            .evict_inst_gen_o    (),
            .evict_ppn_o         (),
            .evict_refused_o     (),
            .fill2_valid_i       (l0_fill2_v_c),
            .fill2_clean_ok_i    (!l0_inv_all_c && !l0_inv_ctx_c),
            .fill2_conf_i        (2'd3),
            .fill2_pa_i          (l0_fill2_pa_c),
            .fill2_sector_mask_i (l0_fill2_smask_c),
            .fill2_data_i        (l0_fill2_data_c),
            .fill2_line_inst_gen_i(l0_inst_gen_q),
            .fill2_line_ver_i    (l0_ver_q),
            .fill2_perm_gen_i    (l0_perm_gen_q),
            .fill2_asid_i        (csr_satp[59:44]),
            .fill2_owner_gen_i   (l0_owner_gen_q),
            .fill2_hart_id_i     (2'(HART_ID)),
            .fill2_priv_i        (eff_priv_c),
            .fill2_virt_i        (csr_v),
            .fill2_vmid_i        (csr_hgatp[57:44]),
            .fill2_spec_i        (l0_spec_wrong_path_c || (l0_dc_p1_is_l8_c && l8_inflight_spec_w)),
            .fill2_installed_o   (),
            .fill2_rejected_o    (),
            .inv_store_i         (l0_inv_store_c),
            .inv_store_pa_i      (l0_inv_store_pa_c),
            .upd_store_i         (l0_upd_store_c),
            .upd_store_pa_i      (l0_upd_store_pa_c),
            .upd_store_wdata_i   (l0_upd_store_wdata_c),
            .upd_store_wstrb_i   (l0_upd_store_wstrb_c),
            .inv_amo_i           (l0_inv_amo_c),
            .inv_amo_pa_i        (l0_inv_amo_pa_c),
            .inv_snoop_i         (l0_snoop_eff_c),
            .inv_snoop_pa_i      (l0_snoop_pa_eff_c),
            .inv_cmo_i           (l0_inv_cmo_c),
            .inv_cmo_pa_i        (l0_inv_cmo_pa_c),
            .inv_l1_evict_i      (dc_evict_valid),
            .inv_l1_evict_pa_i   (dc_evict_pa),
            .inv_page_i          (l0_inv_page_c),
            .inv_page_ppn_i      (tlb_sfence_va[63:12]),
            .inv_context_i       (l0_inv_ctx_c),
            .inv_context_by_asid_i(1'b0),
            .inv_context_asid_i  (16'd0),
            .inv_all_i           (l0_inv_all_c),
            .spec_squash_i       (l0_spec_wrong_path_c),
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
            .hit_ctr_o           (l0_hit_cnt_w),
            .miss_ctr_o          (),
            .fill_ctr_o          (),
            .fill_refused_ctr_o  (),
            .inv_ctr_o           (l0_inv_cnt_w),
            .race_refuse_ctr_o   (),
            .scrub_ctr_o         (),
            .evict_refused_ctr_o ()
        );

        assign o_unconv_l0_hit_cnt = l0_hit_cnt_w;
        assign o_unconv_l0_inv_cnt = l0_inv_cnt_w;

        logic l0_evict_blk0_c, l0_evict_blk1_c;
        assign l0_evict_blk0_c = CORE_L0_WAVE11B
                               ? (dc_evict_valid && (dc_evict_pa[63:6] == uc_l0_pa_c[63:6]))
                               : dc_evict_valid;
        assign l0_evict_blk1_c = CORE_L0_WAVE11B
                               ? (dc_evict_valid && (dc_evict_pa[63:6] == uc_l0_pa2_c[63:6]))
                               : dc_evict_valid;

        assign uc_l0_fast_fire_c = l0_fast_cand_c && uc_l0_pmp_allow && l0_req_hit_w &&
                                   !(l0_inv_store_c && (l0_inv_store_pa_c[63:6] == uc_l0_pa_c[63:6])) &&
                                   !(l0_upd_store_c && (l0_upd_store_pa_c[63:6] == uc_l0_pa_c[63:6])) &&
                                   !l0_inv_amo_c && !l0_inv_cmo_c && !l0_evict_blk0_c &&
                                   !l0_inv_all_c && !l0_inv_ctx_c &&
                                   !l0_snoop_eff_c && !lq_flush && !lq_hold_pflush_c;
        assign uc_l0_tok_direct0_c = CORE_L1D_NB_EN && uc_l0_fast_fire_c && lq_bypass_c && !CORE_L0_WAVE11B;
        assign uc_l0_src_data_c    = l0_req_data_w;
        assign uc_l0_req2_data_w   = l0_req2_data_w;

        assign uc_l0_fast2_fire_c = l0_fast2_cand_c && l0_req2_hit_w &&
                                    !(l0_inv_store_c && (l0_inv_store_pa_c[63:6] == uc_l0_pa2_c[63:6])) &&
                                    !(l0_upd_store_c && (l0_upd_store_pa_c[63:6] == uc_l0_pa2_c[63:6])) &&
                                    !l0_inv_amo_c && !l0_inv_cmo_c && !l0_evict_blk1_c &&
                                    !l0_inv_all_c && !l0_inv_ctx_c &&
                                    !l0_snoop_eff_c && !lq_flush;
        assign uc_l0_tok_direct1_c = CORE_DUAL_MEM && CORE_L1D_NB_EN && uc_l0_fast2_fire_c && !CORE_L0_WAVE11B;

        logic [63:0] l0_ext_data_c, l0_ext2_data_c, l0_ext_sram_c, l0_ext2_sram_c;
        logic        l0_rsp_signed_q, l0_rsp_held_q, l0_rsp2_signed_q, l0_rsp2_held_q;
        logic [1:0]  l0_rsp_size_q, l0_rsp2_size_q;

        always_comb begin : comb_l0_ext
          case (lq_tx_req.size[1:0])
            2'd0:    l0_ext_data_c = lq_tx_req.signed_
                                   ? {{56{l0_req_data_w[7]}},  l0_req_data_w[7:0]}
                                   : {56'd0, l0_req_data_w[7:0]};
            2'd1:    l0_ext_data_c = lq_tx_req.signed_
                                   ? {{48{l0_req_data_w[15]}}, l0_req_data_w[15:0]}
                                   : {48'd0, l0_req_data_w[15:0]};
            2'd2:    l0_ext_data_c = lq_tx_req.signed_
                                   ? {{32{l0_req_data_w[31]}}, l0_req_data_w[31:0]}
                                   : {32'd0, l0_req_data_w[31:0]};
            default: l0_ext_data_c = l0_req_data_w;
          endcase
          case (lq_req2.size[1:0])
            2'd0:    l0_ext2_data_c = lq_req2.signed_
                                    ? {{56{l0_req2_data_w[7]}},  l0_req2_data_w[7:0]}
                                    : {56'd0, l0_req2_data_w[7:0]};
            2'd1:    l0_ext2_data_c = lq_req2.signed_
                                    ? {{48{l0_req2_data_w[15]}}, l0_req2_data_w[15:0]}
                                    : {48'd0, l0_req2_data_w[15:0]};
            2'd2:    l0_ext2_data_c = lq_req2.signed_
                                    ? {{32{l0_req2_data_w[31]}}, l0_req2_data_w[31:0]}
                                    : {32'd0, l0_req2_data_w[31:0]};
            default: l0_ext2_data_c = l0_req2_data_w;
          endcase
          case (l0_rsp_size_q)
            2'd0:    l0_ext_sram_c = l0_rsp_signed_q
                                   ? {{56{l0_req_rdata_q_w[7]}},  l0_req_rdata_q_w[7:0]}
                                   : {56'd0, l0_req_rdata_q_w[7:0]};
            2'd1:    l0_ext_sram_c = l0_rsp_signed_q
                                   ? {{48{l0_req_rdata_q_w[15]}}, l0_req_rdata_q_w[15:0]}
                                   : {48'd0, l0_req_rdata_q_w[15:0]};
            2'd2:    l0_ext_sram_c = l0_rsp_signed_q
                                   ? {{32{l0_req_rdata_q_w[31]}}, l0_req_rdata_q_w[31:0]}
                                   : {32'd0, l0_req_rdata_q_w[31:0]};
            default: l0_ext_sram_c = l0_req_rdata_q_w;
          endcase
          case (l0_rsp2_size_q)
            2'd0:    l0_ext2_sram_c = l0_rsp2_signed_q
                                    ? {{56{l0_req2_rdata_q_w[7]}},  l0_req2_rdata_q_w[7:0]}
                                    : {56'd0, l0_req2_rdata_q_w[7:0]};
            2'd1:    l0_ext2_sram_c = l0_rsp2_signed_q
                                    ? {{48{l0_req2_rdata_q_w[15]}}, l0_req2_rdata_q_w[15:0]}
                                    : {48'd0, l0_req2_rdata_q_w[15:0]};
            2'd2:    l0_ext2_sram_c = l0_rsp2_signed_q
                                    ? {{32{l0_req2_rdata_q_w[31]}}, l0_req2_rdata_q_w[31:0]}
                                    : {32'd0, l0_req2_rdata_q_w[31:0]};
            default: l0_ext2_sram_c = l0_req2_rdata_q_w;
          endcase

          uc_l0_rsp_eff_c  = uc_l0_rsp_q;
          uc_l0_rsp2_eff_c = uc_l0_rsp2_q;
          if (CORE_L0_WAVE11B) begin
            if (!l0_rsp_held_q)  uc_l0_rsp_eff_c.data  = l0_ext_sram_c;
            if (!l0_rsp2_held_q) uc_l0_rsp2_eff_c.data = l0_ext2_sram_c;
          end
        end

        always_ff @(posedge clk) begin : ff_l0_rsp0
          if (rst || lq_flush) begin
            uc_l0_rsp_valid_q <= 1'b0;
            uc_l0_rsp_q       <= '0;
            l0_rsp_signed_q   <= 1'b0;
            l0_rsp_size_q     <= 2'd0;
            l0_rsp_held_q     <= 1'b0;
          end else begin
            logic rsp0_kill_v;
            rsp0_kill_v = uc_l0_rsp_valid_q &&
                          (uc_l0_rsp_consumed_c ||
                           (br_rec_fire_c && CoreRobIsYounger(uc_l0_rsp_q.id.rob_index, rob_head_index[0], br_rec_keep_cnt_c)));
            if (rsp0_kill_v) begin
              uc_l0_rsp_valid_q <= 1'b0;
              l0_rsp_held_q     <= 1'b0;
            end else if (CORE_L0_WAVE11B && uc_l0_rsp_valid_q && !l0_rsp_held_q) begin
              uc_l0_rsp_q.data <= l0_ext_sram_c;
              l0_rsp_held_q    <= 1'b1;
            end
            if (uc_l0_fast_fire_c && !uc_l0_tok_direct0_c) begin
              uc_l0_rsp_valid_q <= 1'b1;
              uc_l0_rsp_q.id    <= lq_tx_req.id;
              uc_l0_rsp_q.fault <= 1'b0;
              uc_l0_rsp_q.cause <= 64'd0;
              uc_l0_rsp_q.tval  <= 64'd0;
              uc_l0_rsp_q.data  <= l0_ext_data_c;
              l0_rsp_signed_q   <= lq_tx_req.signed_;
              l0_rsp_size_q     <= lq_tx_req.size[1:0];
              l0_rsp_held_q     <= 1'b0;
            end
          end
        end

        always_ff @(posedge clk) begin : ff_l0_rsp1
          if (rst || lq_flush) begin
            uc_l0_rsp2_valid_q <= 1'b0;
            uc_l0_rsp2_q       <= '0;
            l0_rsp2_signed_q   <= 1'b0;
            l0_rsp2_size_q     <= 2'd0;
            l0_rsp2_held_q     <= 1'b0;
          end else begin
            logic rsp1_kill_v;
            rsp1_kill_v = uc_l0_rsp2_valid_q &&
                          (uc_l0_rsp2_consumed_c ||
                           (br_rec_fire_c && CoreRobIsYounger(uc_l0_rsp2_q.id.rob_index, rob_head_index[0], br_rec_keep_cnt_c)));
            if (rsp1_kill_v) begin
              uc_l0_rsp2_valid_q <= 1'b0;
              l0_rsp2_held_q     <= 1'b0;
            end else if (CORE_L0_WAVE11B && uc_l0_rsp2_valid_q && !l0_rsp2_held_q) begin
              uc_l0_rsp2_q.data <= l0_ext2_sram_c;
              l0_rsp2_held_q    <= 1'b1;
            end
            if (uc_l0_fast2_fire_c && !uc_l0_tok_direct1_c) begin
              uc_l0_rsp2_valid_q <= 1'b1;
              uc_l0_rsp2_q.id    <= lq_req2.id;
              uc_l0_rsp2_q.fault <= 1'b0;
              uc_l0_rsp2_q.cause <= 64'd0;
              uc_l0_rsp2_q.tval  <= 64'd0;
              uc_l0_rsp2_q.data  <= l0_ext2_data_c;
              l0_rsp2_signed_q   <= lq_req2.signed_;
              l0_rsp2_size_q     <= lq_req2.size[1:0];
              l0_rsp2_held_q     <= 1'b0;
            end
          end
        end
        // -------------------------------------------------------------------
        // Wave 3.0 Lever L8: Post-Decode / Post-UOC Speculative Memory Preview
        // (4-Base Dynamic Shadow + 4-Rule Security Gate -> Idle L1D -> Tile-L0)
        // -------------------------------------------------------------------
        if (ENABLE_POSTDEC_MPP) begin : g_postdec_mpp
          logic [CORE_ALLOC_N-1:0]          l8_alloc_v_c;
          logic [CORE_ALLOC_N-1:0]          l8_alloc_ld_c;
          logic [CORE_ALLOC_N-1:0]          l8_alloc_linmem_c;
          logic [CORE_ALLOC_N-1:0]          l8_alloc_addi_c;
          logic [CORE_ALLOC_N-1:0]          l8_alloc_wr_c;
          logic [CORE_ALLOC_N-1:0]          l8_alloc_wr2_c;
          logic [CORE_ALLOC_N-1:0]          l8_alloc_nowb_c;
          logic [CORE_ALLOC_N-1:0]          l8_alloc_br_c;
          logic [CORE_ALLOC_N*5-1:0]        l8_alloc_rs1_c;
          logic [CORE_ALLOC_N*5-1:0]        l8_alloc_rd_c;
          logic [CORE_ALLOC_N*5-1:0]        l8_alloc_rd2_c;
          logic [CORE_ALLOC_N*64-1:0]       l8_alloc_imm_c;
          logic [CORE_ALLOC_N*CORE_IDX_W-1:0] l8_alloc_ridx_c;
          logic [CORE_ALLOC_N*CORE_TAG_W-1:0] l8_alloc_dtag_c;
          logic [1:0]                       l8_agu_v_c;
          logic [2*CORE_IDX_W-1:0]          l8_agu_ridx_c;
          logic [2*64-1:0]                  l8_agu_base_c;
          logic                             l8_pma_ok_c, l8_is_mmio_c, l8_pmp_ok_c, l8_sq_pa_match_c;
          logic                             l8_snoop_wr_v_c, l8_snoop_wr_all_c;
          logic [63:0]                      l8_snoop_wr_pa_c;
          logic [31:0]                      l8_issued_ctr_w, l8_fill_ctr_w, l8_useful_ctr_w;
          logic [31:0]                      l8_drop_ctr_w, l8_throttle_ctr_w;
          logic                             l8_unused_ptw_w, l8_unused_ad_w;

          always_comb begin : comb_l8_alloc_pack
            for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
              l8_alloc_v_c[a]      = desc_wr_valid[a] && dbuf_ctl[a].valid && !dbuf_ctl[a].illegal;
              l8_alloc_ld_c[a]     = l8_alloc_v_c[a] &&
                                     (dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_LOAD) &&
                                     !dbuf_ctl[a].is_vec && !dbuf_ctl[a].is_fp &&
                                     !dbuf_ctl[a].is_lr && !dbuf_ctl[a].is_sc &&
                                     !dbuf_ctl[a].amo_aq && !dbuf_ctl[a].amo_rl &&
                                     !dbuf_ctl[a].h_guest && !dbuf_ctl[a].mem_size[2] &&
                                     !dbuf_ctl[a].is_fused;
              l8_alloc_linmem_c[a] = cvm_dbuf_from_bridge_w[a] && csr_scfg_chimera[0] && cvm_dbuf_is_linmem_w[a];
              l8_alloc_addi_c[a]   = l8_alloc_v_c[a] && dbuf_ctl[a].uses_alu &&
                                     (dbuf_ctl[a].alu_op == mosaic_pkg::ALU_ADD) &&
                                     dbuf_ctl[a].uses_imm && !dbuf_ctl[a].uses_rs2 &&
                                     !dbuf_ctl[a].is_auipc && !dbuf_ctl[a].is_jal && !dbuf_ctl[a].is_jalr &&
                                     !dbuf_ctl[a].is_fused && !dbuf_ctl[a].fp_dst_fp &&
                                     dbuf_ctl[a].reg_write && !dbuf_mv_elim_c[a] && !dbuf_zero_elim_c[a];
              l8_alloc_wr_c[a]     = l8_alloc_v_c[a] && dbuf_ctl[a].reg_write && !dbuf_ctl[a].fp_dst_fp;
              l8_alloc_wr2_c[a]    = l8_alloc_v_c[a] && CORE_DUAL_DST &&
                                     dbuf_ctl[a].is_fused && dbuf_ctl[a].fus_dst2_v;
              l8_alloc_nowb_c[a]   = dbuf_mv_elim_c[a] || dbuf_zero_elim_c[a];
              l8_alloc_br_c[a]     = l8_alloc_v_c[a] &&
                                     (dbuf_ctl[a].is_branch || dbuf_ctl[a].is_jal || dbuf_ctl[a].is_jalr);
              l8_alloc_rs1_c[a*5 +: 5]              = dbuf_ctl[a].rs1;
              l8_alloc_rd_c[a*5 +: 5]               = dbuf_ctl[a].rd;
              l8_alloc_rd2_c[a*5 +: 5]              = dbuf_ctl[a].fus_rd2;
              l8_alloc_imm_c[a*64 +: 64]            = dbuf_ctl[a].imm;
              l8_alloc_ridx_c[a*CORE_IDX_W +: CORE_IDX_W] = desc_wr_index[a];
              l8_alloc_dtag_c[a*CORE_TAG_W +: CORE_TAG_W] = desc_wr_tag[a];
            end
          end

          assign l8_agu_v_c[0] = lq_alloc_valid && lq_alloc_ready;
          assign l8_agu_v_c[1] = CORE_DUAL_MEM && lq_alloc2_valid && lq_alloc2_ready;
          assign l8_agu_ridx_c[0 +: CORE_IDX_W] = lq_alloc_from2_c
              ? disp_mem2_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]
              : disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
          assign l8_agu_ridx_c[CORE_IDX_W +: CORE_IDX_W] = lq_alloc2_from3_c
              ? disp_mem3_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]
              : disp_mem2_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
          assign l8_agu_base_c[0 +: 64]  = lq_alloc_from2_c
              ? ((!CORE_LINMEM_IMM_PREFOLDED && rob_agu_linmem_q[l8_agu_ridx_c[0 +: CORE_IDX_W]])
                 ? disp_mem2_base : disp_mem2_base_pm)
              : ((!CORE_LINMEM_IMM_PREFOLDED && rob_agu_linmem_q[l8_agu_ridx_c[0 +: CORE_IDX_W]])
                 ? disp_mem_base  : disp_mem_base_pm);
          assign l8_agu_base_c[64 +: 64] = lq_alloc2_from3_c
              ? ((!CORE_LINMEM_IMM_PREFOLDED && rob_agu_linmem_q[l8_agu_ridx_c[CORE_IDX_W +: CORE_IDX_W]])
                 ? disp_mem3_base : disp_mem3_base_pm)
              : ((!CORE_LINMEM_IMM_PREFOLDED && rob_agu_linmem_q[l8_agu_ridx_c[CORE_IDX_W +: CORE_IDX_W]])
                 ? disp_mem2_base : disp_mem2_base_pm);

          assign l8_pma_ok_c  = mosaic_cfg_pkg::mosaic_pa_is_ram(uc_pmp_probe_pa_c) &&
                                mosaic_cfg_pkg::mosaic_pa_is_ram({uc_pmp_probe_pa_c[63:5], 5'h1F}) &&
                                mosaic_cfg_pkg::mosaic_pa_cacheable(uc_pmp_probe_pa_c) &&
                                mosaic_cfg_pkg::mosaic_pa_normal(uc_pmp_probe_pa_c);
          assign l8_is_mmio_c = mosaic_uop_pkg::is_device_addr(uc_pmp_probe_pa_c);
          assign l8_pmp_ok_c  = !CORE_HAS_PMP ? 1'b1
                              : !pmp_table_active_c ? (eff_priv_c == mosaic_csr_pkg::MOSAIC_PRIV_M)
                              : (uc_pmp_read_allow_c ||
                                 (xlate_active_c && !pmp_smepmp_active_c && uc_tlb_probe_perm_ok &&
                                  (!HIER_MMU_V31_EN || (mmu_v31_d1_comb_pmp_known && mmu_v31_d1_comb_pmp_allow))));

          // Conservative PA store-coherence guard for preview admission
          always_comb begin : comb_l8_sq_pa_match
            logic [ST_FIFO_PTR_W-1:0] sf_idx_v;
            logic [CORE_XLEN-1:0]     sq_a_v;
            logic [2:0]               sq_sz_v;
            logic                     sq_av_v;
            l8_sq_pa_match_c = l0_inv_amo_c || l0_inv_cmo_c || l0_snoop_eff_c || l0_inv_all_c ||
                               (l0_upd_store_c && (l0_upd_store_pa_c[63:6] == uc_pmp_probe_pa_c[63:6])) ||
                               (l0_inv_store_c && (l0_inv_store_pa_c[63:6] == uc_pmp_probe_pa_c[63:6])) ||
                               (sq_inflight &&
                                (sq_inflight_cmo_q || sq_inflight_cross_q ||
                                 (sq_inflight_pa_q[63:6] == uc_pmp_probe_pa_c[63:6]))) ||
                               (sq_drain_valid &&
                                (sq_drain_req.size[2] || sq_drain_pa_hi_v_c ||
                                 (({1'b0, sq_drain_pa_c[5:0]} + (7'd1 << sq_drain_req.size[1:0])) > 7'd64) ||
                                 (sq_drain_pa_c[63:6] == uc_pmp_probe_pa_c[63:6])));
            if (CORE_WCB_ACT_EN &&
                wcb_line_conflicts(uc_pmp_probe_pa_c[63:6], wcb_line_valid_c,
                                   wcb_line_tag_flat_c, wcb_dc_inflight_q, wcb_dc_inflight_pa_q[63:6])) begin
              l8_sq_pa_match_c = 1'b1;
            end
            sf_idx_v = {ST_FIFO_PTR_W{1'b0}};
            for (int unsigned k = 0; k < CORE_SQ_N; k++) begin
              if (CORE_SQ_CNT_W'(k) < st_fifo_cnt_q) begin
                sf_idx_v = st_fifo_ptr_add(st_fifo_head_q, ST_FIFO_PTR_W'(k));
                if (st_fifo_size[sf_idx_v][2] || st_fifo_pa_hi_v_q[sf_idx_v] ||
                    (({1'b0, st_fifo_pa[sf_idx_v][5:0]} + (7'd1 << st_fifo_size[sf_idx_v][1:0])) > 7'd64) ||
                    (st_fifo_pa[sf_idx_v][63:6] == uc_pmp_probe_pa_c[63:6])) begin
                  l8_sq_pa_match_c = 1'b1;
                end
              end
            end
            // Avoid wasting probes on lines with an unretired SQ store to same cacheline/page-offset
            sq_a_v  = {CORE_XLEN{1'b0}};
            sq_sz_v = 3'd3;
            sq_av_v = 1'b0;
            for (int unsigned i = 0; i < CORE_SQ_N; i++) begin
              if (CORE_SQ_CNT_W'(i) < sq_count) begin
                sq_av_v = sq_entry_pay[i*CORE_SQ_ENTRY_W + CORE_SQ_OFF_ADDR_VALID];
                sq_a_v  = sq_entry_pay[i*CORE_SQ_ENTRY_W + CORE_SQ_OFF_BASE +: CORE_XLEN] +
                          sq_entry_pay[i*CORE_SQ_ENTRY_W + CORE_SQ_OFF_IMM  +: CORE_XLEN];
                sq_sz_v = sq_entry_pay[i*CORE_SQ_ENTRY_W + CORE_SQ_OFF_SIZE +: 3];
                if (sq_av_v && (sq_sz_v[2] ||
                    (({1'b0, sq_a_v[5:0]} + (7'd1 << sq_sz_v[1:0])) > 7'd64) ||
                    (xlate_active_c ? (sq_a_v[11:6] == uc_pmp_probe_pa_c[11:6])
                                    : (sq_a_v[63:6] == uc_pmp_probe_pa_c[63:6])))) begin
                  l8_sq_pa_match_c = 1'b1;
                end
              end
            end
          end

          assign l8_snoop_wr_v_c   = l0_upd_store_c || l0_inv_store_c || l0_inv_amo_c ||
                                     l0_inv_cmo_c || l0_snoop_eff_c || dc_evict_valid;
          assign l8_snoop_wr_pa_c  = l0_snoop_eff_c ? l0_snoop_pa_eff_c
                                   : (l0_inv_amo_c  ? l0_inv_amo_pa_c
                                   : (l0_inv_cmo_c  ? l0_inv_cmo_pa_c
                                   : (l0_inv_store_c? l0_inv_store_pa_c
                                   : (l0_upd_store_c? l0_upd_store_pa_c : dc_evict_pa))));
          assign l8_snoop_wr_all_c = l0_inv_all_c || l0_inv_amo_c || l0_inv_cmo_c ||
                                     (l0_upd_store_c && l0_inv_store_c) ||
                                     ((l0_upd_store_c || l0_inv_store_c) && (l0_snoop_eff_c || dc_evict_valid)) ||
                                     (l0_snoop_eff_c && dc_evict_valid);

          mosaic_postdec_mpp #(
              .ALLOC_N              (CORE_ALLOC_N),
              .PRF_BANKS            (CORE_BANKS),
              .TAG_W                (CORE_TAG_W),
              .IDX_W                (CORE_IDX_W),
              .LINMEM_IMM_PREFOLDED (CORE_LINMEM_IMM_PREFOLDED)
          ) u_postdec_mpp (
              .clk_i                 (clk),
              .rst_i                 (rst),
              .en_i                  (l0_en_c && fe_fast_fetch_en_i && CORE_L1D_NB_EN && CORE_L1D_DUAL_BANK),
              .spec_off_i            ((csr_satp[63:60] == 4'd10) || (csr_hptw_guest_fmt != 2'd0) ||
                                      (csr_hptw_cfg[2:0] != 3'd0) || (csr_hptw_cfg[9:8] != 2'd0)),
              .flush_i               (rob_flush_pulse),
              .br_rec_fire_i         (br_rec_fire_c),
              .br_inflight_i         (br_inflight || (bot_cnt_q != '0)),
              .sec_domain_chg_i      (l0_inv_ctx_c),
              .dcache_flush_i        (dcache_flush),
              .dcache_inv_valid_i    (dcache_inv_valid),
              .xlate_active_i        (xlate_active_c),
              .sv48_mode_i           (csr_satp[63:60] == 4'd9),
              .virt_mode_i           (csr_v || csr_v_xl || data_v_xl),
              .pg16k_en_i            (pg16k_eff_c),
              .linmem_base_i         (csr_slinmem_base),
              .linmem_limit_i        (csr_slinmem_limit),
              .alloc_valid_i         (l8_alloc_v_c),
              .alloc_is_load_i       (l8_alloc_ld_c),
              .alloc_is_linmem_i     (l8_alloc_linmem_c),
              .alloc_is_addi_i       (l8_alloc_addi_c),
              .alloc_reg_wr_i        (l8_alloc_wr_c),
              .alloc_reg_wr2_i       (l8_alloc_wr2_c),
              .alloc_no_wb_i         (l8_alloc_nowb_c),
              .alloc_is_br_i         (l8_alloc_br_c),
              .alloc_rs1_i           (l8_alloc_rs1_c),
              .alloc_rd_i            (l8_alloc_rd_c),
              .alloc_rd2_i           (l8_alloc_rd2_c),
              .alloc_imm_i           (l8_alloc_imm_c),
              .alloc_rob_idx_i       (l8_alloc_ridx_c),
              .alloc_dst_tag_i       (l8_alloc_dtag_c),
              .prf_wr_en_i           (prf_wr_en),
              .prf_wr_tag_i          (prf_wr_tag),
              .prf_wr_data_i         (prf_wr_data),
              .agu_valid_i           (l8_agu_v_c),
              .agu_rob_idx_i         (l8_agu_ridx_c),
              .agu_base_val_i        (l8_agu_base_c),
              .dtlb_probe_valid_o    (uc_tlb_probe_valid),
              .dtlb_probe_va_o       (uc_tlb_probe_va),
              .dtlb_probe_hit_i      (uc_tlb_probe_hit),
              .dtlb_probe_pa_i       (uc_tlb_probe_pa),
              .dtlb_probe_perm_ok_i  (uc_tlb_probe_perm_ok),
              .dtlb_probe_a_ok_i     (uc_tlb_probe_a_ok),
              .dtlb_probe_pbmt_i     (uc_tlb_probe_pbmt),
              .pmp_probe_pa_o        (uc_pmp_probe_pa_c),
              .pmp_read_ok_i         (l8_pmp_ok_c),
              .pma_ok_i              (l8_pma_ok_c),
              .is_mmio_i             (l8_is_mmio_c),
              .sq_pa_match_i         (l8_sq_pa_match_c),
              .prev_req_valid_o      (l8_prev_req_valid_w),
              .prev_req_ready_i      (l8_prev_req_ready_c),
              .prev_req_pa_o         (l8_prev_req_pa_w),
              .prev_req_spec_o       (l8_prev_req_spec_w),
              .prev_rsp_valid_i      (l8_dc_rsp_valid_c),
              .prev_rsp_line_valid_i (l8_dc_rsp_line_valid_c),
              .snoop_wr_valid_i      (l8_snoop_wr_v_c),
              .snoop_wr_pa_i         (l8_snoop_wr_pa_c),
              .snoop_wr_all_i        (l8_snoop_wr_all_c),
              .dem_l0_fill_valid_i   ((l0_fill_v_c && !l0_dc_p0_is_l8_c) || (l0_fill2_v_c && !l0_dc_p1_is_l8_c)),
              .dem_l0_fill_pa_i      ((l0_fill_v_c && !l0_dc_p0_is_l8_c) ? l0_dc_sel_pa_c : dc_cpu_rsp2_line_pa),
              .l0_hit0_valid_i       (uc_l0_fast_fire_c),
              .l0_hit0_pa_i          (uc_l0_pa_c),
              .l0_hit1_valid_i       (uc_l0_fast2_fire_c),
              .l0_hit1_pa_i          (uc_l0_pa2_c),
              .l0_evict_valid_i      (l0_evict_valid_w),
              .l0_evict_pa_line_i    (l0_evict_pa_line_w),
              .inflight_busy_o       (l8_inflight_busy_w),
              .inflight_fill_ok_o    (l8_inflight_fill_ok_w),
              .inflight_spec_o       (l8_inflight_spec_w),
              .ptw_trigger_o         (l8_unused_ptw_w),
              .ad_update_o           (l8_unused_ad_w),
              .issued_ctr_o          (l8_issued_ctr_w),
              .fill_ctr_o            (l8_fill_ctr_w),
              .useful_hit_ctr_o      (l8_useful_ctr_w),
              .drop_ctr_o            (l8_drop_ctr_w),
              .throttle_ctr_o        (l8_throttle_ctr_w)
          );

          assign o_unconv_mpp_issued_cnt  = l8_issued_ctr_w;
          assign o_unconv_mpp_drop_cnt    = l8_drop_ctr_w;
          assign o_unconv_tok_val_hit_cnt = l8_useful_ctr_w;
          /* verilator lint_off UNUSEDSIGNAL */
          logic l8_obs_sink_c;
          assign l8_obs_sink_c = l8_unused_ptw_w ^ l8_unused_ad_w ^
                                 (^l8_fill_ctr_w) ^ (^l8_throttle_ctr_w);
          /* verilator lint_on UNUSEDSIGNAL */
        end else begin : g_no_postdec_mpp
          assign uc_tlb_probe_valid       = 1'b0;
          assign uc_tlb_probe_va          = 64'd0;
          assign uc_pmp_probe_pa_c        = 64'd0;
          assign l8_prev_req_valid_w      = 1'b0;
          assign l8_prev_req_pa_w         = 64'd0;
          assign l8_prev_req_spec_w       = 1'b0;
          assign l8_inflight_busy_w       = 1'b0;
          assign l8_inflight_fill_ok_w    = 1'b0;
          assign l8_inflight_spec_w       = 1'b0;
          assign o_unconv_mpp_issued_cnt  = 32'd0;
          assign o_unconv_mpp_drop_cnt    = 32'd0;
          assign o_unconv_tok_val_hit_cnt = 32'd0;
        end
      end else begin : g_no_tile_l0
        assign uc_tlb_probe_valid       = 1'b0;
        assign uc_tlb_probe_va          = 64'd0;
        assign uc_pmp_probe_pa_c        = 64'd0;
        assign l8_prev_req_valid_w      = 1'b0;
        assign l8_prev_req_pa_w         = 64'd0;
        assign l8_prev_req_spec_w       = 1'b0;
        assign l8_inflight_busy_w       = 1'b0;
        assign l8_inflight_fill_ok_w    = 1'b0;
        assign l8_inflight_spec_w       = 1'b0;
        assign o_unconv_mpp_issued_cnt  = 32'd0;
        assign o_unconv_mpp_drop_cnt    = 32'd0;
        assign o_unconv_tok_val_hit_cnt = 32'd0;
        assign uc_l0_fast_fire_c   = 1'b0;
        assign uc_l0_fast2_fire_c  = 1'b0;
        assign uc_l0_tok_direct0_c = 1'b0;
        assign uc_l0_tok_direct1_c = 1'b0;
        assign uc_l0_req2_data_w   = 64'd0;
        assign uc_l0_src_data_c    = 64'd0;
        assign uc_l0_rsp_valid_q   = 1'b0;
        assign uc_l0_rsp2_valid_q  = 1'b0;
        assign uc_l0_rsp_q         = '0;
        assign uc_l0_rsp2_q        = '0;
        assign uc_l0_rsp_eff_c     = '0;
        assign uc_l0_rsp2_eff_c    = '0;
        assign o_unconv_l0_hit_cnt = 32'd0;
        assign o_unconv_l0_inv_cnt = 32'd0;
      end

      // Consume pruned unconventional inputs/hooks cleanly for -Wall UNUSEDSIGNAL.
      /* verilator lint_off UNUSEDSIGNAL */
      logic uc_pruned_sink_c;
      assign uc_pruned_sink_c = unconv_lt_en_i ^ unconv_mpp_en_i ^ unconv_shadow_en_i ^
                                unconv_vrep_en_i ^ unconv_bctrl_en_i ^ unconv_spec_off_i ^
                                uc_tlb_probe_hit ^ (^uc_tlb_probe_pa) ^ uc_tlb_probe_perm_ok ^
                                uc_tlb_probe_a_ok ^ (^uc_tlb_probe_pbmt) ^ uc_pmp_allow_c ^
                                uc_imc_bus_req_ready ^ uc_imc_bus_rsp_valid ^
                                (^uc_imc_bus_rsp_rdata) ^ uc_imc_bus_rsp_fault ^
                                uc_l0_rsp_consumed_c ^ uc_l0_rsp2_consumed_c ^
                                disp_head_valid ^ (^disp_head_pc) ^ (^disp_head_class) ^
                                (^disp_head_age) ^ disp_head_s1_v ^ disp_head_s2_v ^
                                (^disp_head_s1_tag) ^ (^disp_head_s2_tag) ^
                                (^disp_head_s1_gen) ^ (^disp_head_s2_gen) ^ disp_head_fire ^
                                disp_rc_q_valid ^ (^disp_rc_q_tag) ^ (^disp_rc_q_gen) ^
                                (^disp_rc_q_slot) ^ disp_qmap_ptr_valid ^ (^disp_qmap_ptr_pc) ^
                                (^disp_qmap_ptr_va) ^ (^disp_qmap_ptr_size) ^
                                disp_qmap_rdy_valid ^ (^disp_qmap_rdy_pc) ^ (^disp_qmap_rdy_va) ^
                                (^disp_qmap_rdy_size) ^ qmap_iq_obs_valid[0] ^
                                (^qmap_iq_obs_pc[0]) ^ (^qmap_iq_obs_ctl[0]) ^
                                (^qmap_iq_obs_len[0]) ^ (^qmap_iq_obs_bits[0]) ^
                                o_wb_pub1_valid ^ (^o_wb_pub1_index) ^
                                (^o_wb_pub1_gen) ^ (^o_wb_pub1_value) ^
                                (^o_wb_pubx_valid) ^ (^o_wb_pubx_index) ^
                                (^o_wb_pubx_gen) ^ (^o_wb_pubx_value) ^
                                uc_bctrl_stop_admit ^ (^uc_l0_rsp_q) ^ (^uc_l0_rsp2_q);
      /* verilator lint_on UNUSEDSIGNAL */


  /* verilator lint_on PINCONNECTEMPTY */
  /* verilator lint_on UNUSEDPARAM */
endmodule : mosaic_core_prod_tile_l0

`default_nettype wire
