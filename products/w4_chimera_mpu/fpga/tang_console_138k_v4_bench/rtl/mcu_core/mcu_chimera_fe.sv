// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_chimera_fe.sv -- W1.5 Lake Wingra Chimera-Nano v3.2 Unified Frontend
// Adapter (`products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/rtl/mcu_core/`)
// ============================================================================
// Retires the legacy 7,577-line hardcoded decoder, private `ostack_mem[255]`
// BSRAM (`CN-P0-04`), and `2,900`-FF `mcu_bsram_uoc` victim cache (`CN-P0-06`).
// Delegates 100% to `mcu_chimera_v32_nano_wrap` (`PROFILE_NANO = 1`, SKU
// `UOC_KB` in `{0, 4, 8, 16}`, standard Bank-0 `32 x 64b` GPRs + `e8/e9`
// micro-scratch FFs, 16-entry Post-Silicon Errata & Extension Hook CAM,
// full Dynamic Script Engine (`TAG_*`, `GUARD_NONREF`, `Micro-IC`,
// `BAILOUT_HELPER`, `SOFT_FP64_BAILOUT`, `CHIMERA.RESUME`), sound PA-page
// bloom SMC filter preserving Nano UOC across `Sv39` ASID switches
// (`CN-P1-07`), `< 8`-cycle restartable `upc[3:0]` preemption, and
// `FP64_INSNS == 0`!).
//
// Strictly R01 == 0, zero latches, zero `$div/$mod`, Verilator `-Wall` and
// `slang --std 1800-2017 -Werror` clean.
// ============================================================================

`ifndef MCU_CHIMERA_FE_SV_
`define MCU_CHIMERA_FE_SV_

`resetall
`default_nettype none

module mcu_chimera_fe #(
    parameter int unsigned NANO_UOC_ENTRIES  = 0,
    parameter bit          BSRAM_UOC_EN      = 1'b0,
    parameter int unsigned BSRAM_UOC_ENTRIES = 0,
    parameter int unsigned UOC_KB            = 8, // SKU: 0, 4, 8, or 16 KiB Nano UOC
    parameter int unsigned V32_Q_DEPTH       = 1, // Nano 1-entry elastic queue (`Q_DEPTH == 1`!)
    parameter bit          ICG_EN            = 1'b1,
    parameter bit          OPT1_AGU_EN       = 1'b1,
    parameter bit          OPT2_FILLOPT_EN   = 1'b1,
    parameter bit          OPT3_RESCHED_EN   = 1'b1,
    parameter bit          OPT4_FRAME_EN     = 1'b1,
    parameter bit          OPT5_TRACE_UOC_EN = 1'b1
) (
    input  logic                        clk_i,
    input  logic                        rst_i,
    input  logic                        dft_scan_en_i         = 1'b0,

    // Guest Activation & Preemption Control
    input  logic                        guest_active_i,
    input  logic                        guest_enter_i,
    input  logic [63:0]                 enter_pc_i,
    input  logic                        fence_i_flush_i,
    input  logic                        irq_take_i,
    input  logic [63:0]                 irq_cause_i,
    input  logic                        wdt_exp_i,

    // CSR Supervisor Config Inputs
    input  logic [7:0]                  chim_mode_key_i,
    input  logic [7:0]                  chim_cond_pop_op_i,
    input  logic [1:0]                  chim_cfg_lock_i,
    input  logic                        chim_op_byte_sel_i,
    input  logic [1:0]                  chim_cfg_op_i,
    input  logic [7:0]                  chim_cfg_idx_i,
    input  logic [63:0]                 chim_linmem_base_i,
    input  logic [63:0]                 chim_linmem_lim_i,
    input  logic [31:0]                 chim_linmem_max_i,
    input  logic [31:0]                 chim_vloc_mask_i,
    input  logic [31:0]                 chim_ret_sentinel_i,
    input  logic [63:0]                 chim_code_base_i,
    input  logic [31:0]                 chim_code_lim_i       = 32'd0,
    input  logic [63:0]                 chim_cf_base_i,
    input  logic [31:0]                 chim_cf_lim_i         = 32'd0,
    input  logic                        chim_code_bounds_wr_i = 1'b0,
    input  logic                        chim_xcmd_v_i,
    input  logic [2:0]                  chim_xcmd_op_i,
    input  logic [63:0]                 chim_xcmd_arg_i,
    input  logic                        chim_cfg_v_i,
    input  logic [63:0]                 chim_cfg_data_i,
    input  logic                        chim_cstack_flush_i,
    input  logic                        chim_guest_flush_i,

    // v5.6/v5.7 Physical Write Taps (SMC Coherence + Sv39 UOC Retention!)
    input  logic                        uoc_keep_allow_i      = 1'b0,
    input  logic                        uoc_wr_tap0_v_i       = 1'b0,
    input  logic [63:3]                 uoc_wr_tap0_pa_i      = 61'd0,
    input  logic                        uoc_wr_tap1_v_i       = 1'b0,
    input  logic [63:3]                 uoc_wr_tap1_pa_i      = 61'd0,
    input  logic                        uoc_wr_tap2_v_i       = 1'b0,
    input  logic [63:5]                 uoc_wr_tap2_pa_i      = 59'd0,

    // Host CSR Table Write Port
    input  logic                        host_csr_wr_en_i,
    input  logic [11:0]                 host_csr_addr_i,
    input  logic [63:0]                 host_csr_wdata_i,

    // Chimera-Nano v3.2 4-CSR Context, Hook CAM, Dynamic Engine & Sv39 Sideband
    input  logic [1:0]                  v32_priv_cur_i          = 2'b11,
    input  logic [7:0]                  v32_asid_i              = 8'd0,
    input  logic [63:0]                 v32_mode_csr_i          = 64'd0,
    input  logic                        v32_ustate_we_i         = 1'b0,
    input  logic [63:0]                 v32_ustate_wdata_i      = 64'd0,
    input  logic [63:0]                 v32_sp_bound_i          = 64'd0,
    input  logic [63:0]                 v32_sp_hi_bound_i       = 64'd0,
    input  logic [63:0]                 v32_vm_ctx_i            = 64'd0,
    input  logic [63:0]                 v32_helper_base_i       = 64'd0,
    input  logic                        v32_helper_base_we_i    = 1'b0,
    input  logic                        v32_ic_fill_we_i        = 1'b0,
    input  logic [63:0]                 v32_ic_fill_data_i      = 64'd0,
    input  logic                        v32_ic_inv_i            = 1'b0,
    input  logic [63:0]                 v32_safepoint_csr_i     = 64'd0,
    input  logic                        v32_safepoint_we_i      = 1'b0,
    input  logic [4:0]                  v32_cfg_op_i            = 5'd0,
    input  logic [10:0]                 v32_cfg_idx_i           = 11'd0,
    input  logic                        v32_trap_ret_i          = 1'b0,
    input  logic                        v32_uoc_hard_inv_i      = 1'b0,
    input  logic                        v32_if_xl_active_i      = 1'b0,
    input  logic                        v32_immu_hit_i          = 1'b0,
    input  logic [63:0]                 v32_immu_pa_i           = 64'd0,
    input  logic                        v32_immu_x_ok_i         = 1'b1,
    input  logic [63:0]                 v32_rf_sp_val_i         = 64'd0,
    input  logic [63:0]                 v32_dyn_r1_val_i        = 64'd0,
    input  logic [63:0]                 v32_dyn_r2_val_i        = 64'd0,
    input  logic                        v32_native_resume_req_i = 1'b0,
    input  logic [63:0]                 v32_native_resume_pc_i  = 64'd0,
    input  logic [63:0]                 v32_native_resume_sp_i  = 64'd0,
    input  logic                        v32_resume_enter_i      = 1'b0,
    input  logic                        v32_s0_valid_i          = 1'b0,
    input  logic [31:0]                 v32_s0_insn_i           = 32'd0,
    input  logic [63:0]                 v32_s0_pc_i             = 64'd0,
    input  logic                        v32_hook_uop_ready_i    = 1'b0,
    input  logic                        v32_hook_irq_take_i     = 1'b0,
    input  logic                        v32_hook_uop_done_i     = 1'b0,
    input  logic                        v32_hook_uop_mlast_done_i = 1'b0,
    input  logic                        v32_hook_fault_i        = 1'b0,
    output logic [63:0]                 v32_ustate_o,
    output logic                        v32_pack_ready_o,
    output logic                        v32_patch_locked_o,
    output logic                        v32_crc_ok_o,
    output logic [7:0]                  v32_active_pack_id_o,
    output logic [7:0]                  v32_patch_epoch_o,
    output logic                        v32_s0_hook_hit_o,
    output logic                        v32_s0_milli_trap_o,
    output logic [63:0]                 v32_s0_milli_pc_o,
    output logic                        v32_hook_seq_active_o,
    output logic                        v32_hook_pipe_busy_o,
    output logic                        v32_hook_uop_valid_o,
    output logic [31:0]                 v32_hook_uop_insn32_o,
    output logic                        v32_hook_uop_mlast_o,
    output logic [3:0]                  v32_hook_uop_r1_bank_o,
    output logic [3:0]                  v32_hook_uop_r2_bank_o,
    output logic [3:0]                  v32_hook_uop_rd_bank_o,
    output logic                        v32_fp64_blocked_o,
    output logic                        v32_ext_reg_blocked_o,
    output logic [4:0]                  v32_eff_sp_reg_o,
    output logic [3:0]                  v32_dyn_r1_bank_o,
    output logic [4:0]                  v32_dyn_r1_idx_o,
    output logic [3:0]                  v32_dyn_r2_bank_o,
    output logic [4:0]                  v32_dyn_r2_idx_o,
    output logic                        v32_rf_wr_en_o,
    output logic [3:0]                  v32_rf_wr_bank_o,
    output logic [4:0]                  v32_rf_wr_addr_o,
    output logic [63:0]                 v32_rf_wr_data_o,
    output logic                        v32_bail_fire_o,
    output logic [63:0]                 v32_bail_target_pc_o,
    output logic                        v32_resume_fire_o,
    output logic [7:0]                  v32_resume_pack_id_o,
    output logic [63:0]                 v32_resume_next_pc_o,
    output logic [63:0]                 v32_resume_new_sp_o,
    output logic                        v32_resume_trap_valid_o,
    output logic [7:0]                  v32_resume_trap_cause_o,
    output logic [63:0]                 v32_obj_cfg_o,
    output logic [63:0]                 v32_tag_cfg0_o,
    output logic [63:0]                 v32_tag_cfg1_o,
    output logic [63:0]                 v32_tag_cfg2_o,
    output logic [63:0]                 v32_tag_cfg3_o,

    // IBUF Streaming Interface (from mcu_if_stage)
    input  logic                        ibuf_hit_i,
    input  logic [63:0]                 ibuf_win64_i,
    input  logic                        ibuf_refill_busy_i    = 1'b0,
    input  logic                        ibuf_inval_i          = 1'b0,
    input  logic                        ibuf_refill_done_i,
    input  logic                        ibuf_refill_err_i,
    input  logic [3:0]                  ibuf_refill_cause_i   = 4'd1,
    input  logic [63:0]                 ibuf_refill_tval_i    = 64'd0,
    input  logic                        ibuf_hi_err_i         = 1'b0,
    input  logic [3:0]                  ibuf_hi_err_lim_i     = 4'd0,
    input  logic [3:0]                  ibuf_hi_err_cause_i   = 4'd1,
    input  logic [63:0]                 ibuf_hi_err_tval_i    = 64'd0,
    output logic [63:0]                 g_lookup_pc_o,
    output logic                        g_ibuf_refill_start_o,
    output logic                        g_ibuf_hi_oob_o,

    // Native Host Micro-Op Stream -> Unified Shared Backend (Slow FSM)
    output logic                        fe_uop_valid_o,
    output logic [31:0]                 fe_uop_insn32_o,
    output mcu_core_pkg::fe_sideband_t  fe_uop_sb_o,
    input  logic                        backend_done_i,
    input  logic [63:0]                 backend_res_i,
    input  logic                        backend_err_i,

    // Pipelined 2-Wide Streaming Port -> Shared CORE_NPIPE (Bank-0 32x64b GPRs!)
    output logic                        in_guest_pipe_o,
    output logic                        fe_pipe_valid_o,
    output logic [63:0]                 fe_pipe_pc_o,
    output logic [31:0]                 fe_pipe_insn32_o,
    output mcu_core_pkg::fe_sideband_t  fe_pipe_sb_o,
    output logic                        fe_pipe_p1_valid_o,
    output logic [31:0]                 fe_pipe_p1_insn32_o,
    output mcu_core_pkg::fe_p1_sb_t     fe_pipe_p1_sb_o,
    input  logic                        fe_pipe_ready_i,
    input  logic                        np_pipe_empty_i,
    input  logic                        id_wr_nzcv_i,
    input  logic                        ex_wr_nzcv_i,
    input  logic [3:0]                  ex_nzcv_mask_i,
    input  logic [3:0]                  ex_nzcv_val_i,
    output logic [3:0]                  fe_live_nzcv_o,
    input  logic [2:0]                  mem_mul_nz_i,
    input  logic                        pipe_cap_v_i,
    input  logic [1:0]                  pipe_cap_kind_i,
    input  logic [63:0]                 pipe_cap_data_i,
    input  logic                        ex_snoop_v_i,
    input  logic [2:0]                  ex_snoop_slot_i,
    input  logic [31:0]                 ex_snoop_dat_i,
    input  logic                        mem_snoop_v_i,
    input  logic [2:0]                  mem_snoop_slot_i,
    input  logic [31:0]                 mem_snoop_dat_i,
    input  logic                        mem_p1_snoop_v_i,
    input  logic [2:0]                  mem_p1_snoop_slot_i,
    input  logic [31:0]                 mem_p1_snoop_dat_i,
    input  logic                        wb_snoop_v_i,
    input  logic [2:0]                  wb_snoop_slot_i,
    input  logic [31:0]                 wb_snoop_dat_i,
    input  logic                        wb_p1_snoop_v_i,
    input  logic [2:0]                  wb_p1_snoop_slot_i,
    input  logic [31:0]                 wb_p1_snoop_dat_i,
    input  logic                        rf_wb_snoop_v_i,
    input  logic [2:0]                  rf_wb_snoop_slot_i,
    input  logic [31:0]                 rf_wb_snoop_dat_i,
    input  logic                        rf_wb_p1_snoop_v_i,
    input  logic [2:0]                  rf_wb_p1_snoop_slot_i,
    input  logic [31:0]                 rf_wb_p1_snoop_dat_i,
    input  logic [7:0]                  pipe_tos_busy_mask_i,
    input  logic                        fe_pipe_abort_i,
    input  logic                        pipe_stall_ex_i,
    input  logic                        pipe_stall_mem_i,
    input  logic                        pipe_ex_defer_i,
    input  logic                        g_ex_squash_i,

    // Shared `u_bpu` Prediction, Guest RAS & EX Speculative Guest Branch Resolution Port
    output logic                        fe_bpu_pred_en_o,
    output logic [63:0]                 fe_bpu_pred_pc_o,
    input  mcu_core_pkg::bpu_pred_t     bpu_pred_i,
    output logic                        fe_bpu_spec_cond_o,
    output logic                        fe_bpu_spec_tkn_o,
    output logic                        fe_ras_push_o,
    output logic [30:0]                 fe_ras_link_o,
    output logic                        fe_ras_pop_o,
    output logic                        fe_ras_restore_o,
    output logic [2:0]                  fe_ras_restore_sp_o,
    output logic [3:0]                  fe_ras_restore_cnt_o,
    input  logic                        bpu_g_ras_valid_i,
    input  logic [31:0]                 bpu_g_ras_top_i,
    input  logic [2:0]                  bpu_g_ras_sp_i,
    input  logic [3:0]                  bpu_g_ras_cnt_i,
    output logic [63:0]                 fe_spec_br_tgt_o,
    output logic                        fe_spec_force_mispred_o,
    input  logic                        g_ex_br_ok_i,
    input  logic                        g_ex_redir_i,
    input  logic                        g_ex_redir_taken_i,
    input  logic [63:0]                 g_ex_redir_tgt_i,

    // Inline I08 66-bit Wrap-Safe Bounds Guard Relay
    input  logic                        be_i08_chk_v_i,
    input  logic [63:0]                 be_i08_eff_i,
    input  logic [31:0]                 be_i08_stat_i,
    input  logic                        be_i08_stat_neg_i = 1'b0,
    input  logic [3:0]                  be_i08_sz_i,
    output logic                        be_i08_oob_o,
    output logic [63:0]                 be_i08_host_adr_o,

    input  logic                        vmem_chk2_v_i,
    input  logic [63:0]                 vmem_chk2_eff_i,
    input  logic [31:0]                 vmem_chk2_off_i,
    output logic                        vmem_chk2_oob_o,

    // Shared VPU / VMEM Dispatch
    output mcu_core_pkg::lsu_vmem_req_t fe_vmem_req_o,
    output mcu_core_pkg::vpu_req_t      fe_vpu_req_o,
    input  logic                        vpu_req_r_i,
    input  logic                        vpu_rsp_v_i,
    input  logic                        vpu_rsp_ill_i,
    input  logic                        vpu_rsp_fp64_i,
    input  logic [63:0]                 vpu_rsp_sca_i,
    input  logic [4:0]                  vpu_rsp_fflags_i,
    input  logic                        vpu_rsp_vxsat_i,
    output logic                        g_vrf_re_o,
    output logic [4:0]                  g_vrf_raddr_o,
    output logic                        g_vrf_we_o,
    output logic [4:0]                  g_vrf_waddr_o,
    output logic [127:0]                g_vrf_wdata_o,
    output logic                        g_vrf_clr_lo16_o,
    output logic [15:0]                 g_vrf_clr_mask_o,
    input  logic [15:0]                 vrf_init_lo16_i       = 16'd0,
    input  logic [127:0]                vrf_rdata_i,

    // Shared Disaggregated Scalar FP32 Micro-Op Port
    output mcu_core_pkg::fp_lane_req_t  fe_sca0_req_o,
    input  mcu_core_pkg::fp_lane_rsp_t  sca0_rsp_i,
    input  logic                        sca_lanes_ready_i,
    output mcu_core_pkg::fp_ds_req_t    fe_scad_req_o,
    input  logic                        scad_ready_i,
    input  mcu_core_pkg::fp_ds_rsp_t    scad_rsp_i,

    // Auxiliary Wishbone Port (0 B software cf_tbl RAM required in v3.2!)
    output logic                        g_wb_req_o,
    output logic                        g_wb_we_o,
    output logic [63:0]                 g_wb_adr_o,
    output logic [63:0]                 g_wb_dat_o,
    output logic [7:0]                  g_wb_sel_o,
    input  logic                        g_wb_gnt_i,
    input  logic                        g_wb_ack_i,
    input  logic                        g_wb_err_i,
    input  logic [3:0]                  g_wb_err_cause_i      = 4'd5,
    input  logic [63:0]                 g_wb_dat_i,

    // Status, Retire, Dynamic Grow, Trap & PMU Outputs
    output logic [63:0]                 g_arch_pc_o,
    output logic [2:0]                  g_retire_cnt_o,
    output logic                        g_vpu_ops_inc_o,
    output logic                        g_vpu_flags_we_o,
    output logic [4:0]                  g_vpu_fflags_o,
    output logic                        g_vpu_vxsat_o,
    output logic                        g_linmem_grow_we_o,
    output logic [63:0]                 g_linmem_grow_lim_o,
    output mcu_core_pkg::trap_req_t     g_trap_req_o,

    output logic                        nano_native_bypass_o,
    output logic                        nano_warm_clk_en_o,
    output logic                        sram_sleep_en_o,
    output logic [2:0]                  nano_pack_state_o,
    output logic                        nano_active_valid_o,
    output logic [31:0]                 nano_active_hash_o,
    output logic [7:0]                  nano_decode_epoch_o,
    output logic [31:0]                 nano_crc32c_live_o,
    output logic [15:0]                 nano_cfg_wr_cnt_o,
    output logic [4:0]                  nano_cstack_depth_o,
    output logic                        nano_xcmd_ok_o,
    output logic                        nano_xcmd_reject_o,
    output logic [7:0]                  nano_xcmd_fault_o,
    output logic [31:0]                 nano_pmu_uoc_hits_o,
    output logic [31:0]                 nano_pmu_uoc_misses_o,
    output logic [31:0]                 nano_pmu_cstack_ops_o,
    output logic [31:0]                 nano_pmu_oob_traps_o,
    output logic [63:0]                 bsram_uoc_hits_o,
    output logic [63:0]                 gcstk_ops_o,

    output logic [8:0]                  g_osp_o,
    output logic [7:0]                  g_gcsp_o,
    output logic [15:0]                 g_itbl_len_o,
    output logic [3:0]                  g_greg_flags_o,
    output logic [4:0]                  g_vsp_o,
    output logic [15:0]                 g_cf_valid_o
);

  import mcu_core_pkg::*;
  import mosaic_chimera_v32_pkg::*;

  // =========================================================================
  // 0. Pure Helper Functions (64-bit Branch Target & Sound PA-Page Hash)
  // =========================================================================
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [63:0] reconstruct_br_tgt64(
      input logic [63:0] cur_pc,
      input logic [31:0] imm32,
      input logic        imm_b32
  );
    logic [31:0] hi;
    hi = cur_pc[63:32];
    if (imm_b32 != cur_pc[32]) begin
      if (cur_pc[31] && !imm32[31])      hi = cur_pc[63:32] + 32'd1;
      else if (!cur_pc[31] && imm32[31]) hi = cur_pc[63:32] - 32'd1;
    end
    return {hi, imm32};
  endfunction

  function automatic logic [5:0] pa_page_hash6(input logic [51:0] ppn);
    return ppn[5:0] ^ ppn[11:6] ^ ppn[17:12];
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic logic [63:0] glen_bytes64(input logic [3:0] glen4);
    return (glen4 == 4'd0) ? 64'd16 : {60'd0, glen4};
  endfunction

  // =========================================================================
  // 1. Sub-FSM Declarations & Wrapper Wire Signals
  // =========================================================================
  typedef enum logic [3:0] {
    GSUB_STREAM        = 4'd0,
    GSUB_DRAIN         = 4'd1,
    GSUB_SLOW_EXEC     = 4'd2,
    GSUB_SLOW_WAIT     = 4'd3,
    GSUB_IC_LD_SHAPE   = 4'd5,
    GSUB_IC_WAIT_SHAPE = 4'd6,
    GSUB_DYN_EXEC      = 4'd7,
    GSUB_IC_PROP_MEM   = 4'd8,
    GSUB_IC_PROP_WAIT  = 4'd9,
    GSUB_BAIL_FLUSH    = 4'd10,
    GSUB_BAIL_ABI      = 4'd11,
    GSUB_TRAP_WAIT     = 4'd12
  } gsub_st_e;

  gsub_st_e         g_sub_st_q;
  logic [63:0]      g_fetch_pc_q;
  logic [63:0]      g_arch_pc_q;
  logic             g_ibuf_refill_pend_q;
  logic             wrap_pipe_idle_q;
  logic             g_br_inflight_q;
  logic             g_hi_err_v_q;
  logic [3:0]       g_hi_err_cause_q;
  logic [63:0]      g_hi_err_tval_q;

  // Latched slow / dynamic / spill-fill / bailout uop payload
  logic             lat_from_uoc_q;
  logic [111:0]     lat_uop_q;
  logic [31:0]      lat_insn32_q;
  logic [63:0]      lat_pc_q;
  logic [15:0]      lat_meta_q;
  logic [3:0]       lat_r1_bank_q, lat_r2_bank_q, lat_rd_bank_q;
  logic             lat_mlast_q;
  logic             lat_is_tos_sf_q;
  logic             lat_is_dyn_q;
  logic             lat_is_bail_meta_q;
  logic             lat_is_trap_q;
  logic [7:0]       lat_trap_cause_q;
  logic [63:0]      lat_trap_tval_q;
  logic [63:0]      lat_dyn_rs1_q, lat_dyn_rs2_q;
  logic [63:0]      lat_dyn_shape_q;
  logic [63:0]      lat_ic_prop_adr_q;

  // Bailout flush & ABI writeback registers
  logic             bail_jump_lat_q;
  logic [63:0]      bail_target_pc_q;
  logic [63:0]      bail_a0_q, bail_a1_q, bail_a2_q, bail_a3_q;
  logic [1:0]       bail_abi_step_q;
  logic             bail_sp_drain_q;
  logic             bail_sp_wait_q;

  // Direct Bank-0 RF write & bailout handoff pulses
  logic             v32_rf_wr_en_c;
  logic [3:0]       v32_rf_wr_bank_c;
  logic [4:0]       v32_rf_wr_addr_c;
  logic [63:0]      v32_rf_wr_data_c;
  logic             v32_bail_fire_c;
  logic [2:0]       g_retire_cnt_c;

  // Wrapper wires
  logic             wrap_xip_ready_w;
  logic [4:0]       wrap_xip_bytes_w;
  logic             wrap_uoc_inv_w;
  logic [0:0]       wrap_out_valid_w;
  logic [0:0]       wrap_out_avail_w;
  logic [0:0][31:0] wrap_out_insn32_w;
  logic [0:0][111:0] wrap_out_uop_w;
  logic [0:0][63:0] wrap_out_pc_w;
  logic [0:0][15:0] wrap_out_meta_w;
  logic [0:0]       wrap_out_from_hook_w;
  logic [0:0]       wrap_out_mfirst_w;
  logic [0:0]       wrap_out_mlast_w;
  logic [0:0][3:0]  wrap_out_r1_bank_w;
  logic [0:0][3:0]  wrap_out_r2_bank_w;
  logic [0:0][3:0]  wrap_out_rd_bank_w;
  logic             wrap_sp_trap_v_w;
  logic [7:0]       wrap_sp_trap_cause_w;
  logic             wrap_fp64_blk_w;
  logic             wrap_ext_reg_blk_w;
  logic             wrap_pack_ready_w;
  logic             wrap_hook_seq_act_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic             wrap_hook_preempt_ack_w;
  /* verilator lint_on UNUSEDSIGNAL */
  logic             wrap_safepoint_fire_w;
  logic [3:0]       wrap_tos_depth_w;
  logic [31:0]      wrap_pmu_uoc_hits_w;
  logic [31:0]      wrap_pmu_uoc_miss_w;
  logic [31:0]      wrap_pmu_oob_traps_w;
  logic [63:0]      wrap_mode_eff_c;
  logic             wrap_uoc_hit_w;
  logic [111:0]     wrap_uoc_uop_w;
  logic [31:0]      wrap_uoc_insn32_w;
  logic [3:0]       wrap_uoc_r1_bank_w;
  logic [3:0]       wrap_uoc_r2_bank_w;
  logic [3:0]       wrap_uoc_rd_bank_w;
  logic             wrap_uoc_fp64_blk_w;
  logic             wrap_uoc_ext_blk_w;
  logic [3:0]       wrap_uoc_glen_w;
  logic             wrap_pipe_busy_w;
  logic [63:0]      wrap_ustate_raw_w;
  logic [4:0]       wrap_eff_sp_reg_w;
  logic             wrap_dyn_ic_ptr_ok_w;
  logic [63:0]      wrap_dyn_ic_shape_adr_w;
  logic             wrap_dyn_ic_shape_w32_w;
  logic             wrap_dyn_rsp_v_w;
  logic             wrap_dyn_rd_we_w;
  logic [63:0]      wrap_dyn_rd_val_w;
  logic             wrap_dyn_ic_hit_w;
  logic [63:0]      wrap_dyn_ic_adr_w;
  logic             wrap_dyn_bail_fire_w;
  logic [63:0]      wrap_dyn_bail_pc_w;
  logic [6:0]       wrap_dyn_bail_cls_w;
  logic [63:0]      wrap_dyn_a0_w;
  logic [63:0]      wrap_dyn_a1_w;
  logic [63:0]      wrap_dyn_a2_w;
  logic [63:0]      wrap_dyn_a3_w;
  logic             wrap_dyn_res_fire_w;
  logic [7:0]       wrap_dyn_res_pid_w;
  logic [63:0]      wrap_dyn_res_pc_w;
  logic [63:0]      wrap_dyn_res_sp_w;
  logic             wrap_dyn_trap_v_w;
  logic [7:0]       wrap_dyn_trap_cause_w;

  // =========================================================================
  // 2. Sound 64-Bit Physical-Page Bloom Filter for CN-P1-07 Sv39 UOC Retention
  // =========================================================================
  // Zero false negatives on CPU or external M3 DMA SMC writes (even across
  // aliased Sv39 VAs!), while leaving Nano UOC 100% warm across satp ASID
  // switches, privilege transitions, and non-code stack/heap/arena stores!
  logic [63:0] uoc_code_pa_bloom_q;
  logic        uoc_bloom_all_q;

  wire tap0_smc_c = uoc_wr_tap0_v_i && (uoc_bloom_all_q || uoc_code_pa_bloom_q[pa_page_hash6(uoc_wr_tap0_pa_i[63:12])]);
  wire tap1_smc_c = uoc_wr_tap1_v_i && (uoc_bloom_all_q || uoc_code_pa_bloom_q[pa_page_hash6(uoc_wr_tap1_pa_i[63:12])]);
  wire tap2_smc_c = uoc_wr_tap2_v_i && (uoc_bloom_all_q || uoc_code_pa_bloom_q[pa_page_hash6(uoc_wr_tap2_pa_i[63:12])]);
  wire smc_code_hit_c = tap0_smc_c || tap1_smc_c || tap2_smc_c;

  // Hard UOC invalidation ONLY on SFENCE.VMA, FENCE.I, PMP write, guest_flush,
  // patch_epoch bump, or a store/DMA write hitting a cached guest code page!
  wire uoc_hard_inv_c = v32_uoc_hard_inv_i || chim_guest_flush_i || smc_code_hit_c;

  // Pipeline-only flush (preserves warm ASID/pack-tagged Nano UOC entries;
  // guest_enter_i clears any stale XIP_SBUF/D0-D2/elastic-Q uops while
  // wrap_ustate_we_c preserves architectural USTATE incl. predicated-block state!)
  logic fe_pred_flush_q;
  logic g_br_pred_valid_c;
  logic [63:0] g_br_pred_next_q;
  logic [22:0] arch_ustate23_q;
  logic        tos_sf_pair_q;
  logic        mid_guest_insn_q;
  logic [0:0]  accept_cnt_c;
  logic        lat_is_ic_c;
  wire fe_flush_c = guest_enter_i || fence_i_flush_i || chim_guest_flush_i || fe_pipe_abort_i ||
                    g_ex_redir_i || wrap_uoc_inv_w || smc_code_hit_c ||
                    v32_bail_fire_c || v32_hook_irq_take_i || v32_hook_fault_i;

  // =========================================================================
  // 3. Guest Uop Classification & Page-Boundary-Safe Streaming Fetch Control
  // =========================================================================
  wire [2:0] out0_cls_c       = wrap_out_uop_w[0][2:0];
  wire       out0_is_amo_c    = wrap_out_uop_w[0][41];
  wire       out0_is_dyn_c    = wrap_out_uop_w[0][46];
  wire       out0_is_tos_sf_c = wrap_out_uop_w[0][110];
  wire       out0_is_trap_c   = wrap_out_meta_w[0][13];
  wire       out0_is_bail_c   = wrap_out_meta_w[0][9];
  wire       out0_is_br_c     = !out0_is_trap_c && !out0_is_dyn_c && !out0_is_bail_c &&
                                (out0_cls_c == V32_CLS_BRANCH);
  wire       out0_hi_err_c    = g_hi_err_v_q &&
                                ((wrap_out_pc_w[0] + glen_bytes64(wrap_out_uop_w[0][57:54])) > g_hi_err_tval_q);
  wire       out0_is_slow_c   = out0_is_amo_c ||
                                ((out0_cls_c == V32_CLS_SYSTEM) && !out0_is_dyn_c) ||
                                (out0_cls_c == V32_CLS_FP);
  // Note: P0-W2-TOS-1 ToS spill/fill SD/LD (u[110]=1) + paired ADDI sp, sp, +/-8 (u[110]=0)
  // are standard host instructions that stream directly through Pipe-0 at 1.0 uop/cyc!
  wire       out0_need_sub_c  = out0_is_trap_c || out0_hi_err_c ||
                                out0_is_dyn_c  || out0_is_bail_c || out0_is_slow_c;

  wire [2:0] uoc0_cls_c       = wrap_uoc_uop_w[2:0];
  wire       uoc0_is_amo_c    = wrap_uoc_uop_w[41];
  wire       uoc0_is_dyn_c    = wrap_uoc_uop_w[46];
  wire       uoc0_is_br_c     = !uoc0_is_dyn_c && (uoc0_cls_c == V32_CLS_BRANCH);
  wire       uoc0_is_slow_c   = uoc0_is_amo_c ||
                                ((uoc0_cls_c == V32_CLS_SYSTEM) && !uoc0_is_dyn_c) ||
                                (uoc0_cls_c == V32_CLS_FP);
  wire       uoc0_need_sub_c  = uoc0_is_dyn_c || uoc0_is_slow_c;

  wire in_stream_c      = (g_sub_st_q == GSUB_STREAM);
  wire g_base_issue_c   = guest_active_i && !guest_enter_i && in_stream_c && !fe_flush_c && !g_ex_squash_i &&
                          !g_br_inflight_q && !wdt_exp_i && !wrap_safepoint_fire_w;
  wire g_can_issue_c    = g_base_issue_c && !irq_take_i;
  // [P0-CORE-FE-IRQ-PAIR-AND-ARCHPC]: On irq_take_i, atomically finish any already-started
  // ToS spill/fill SD/LD + ADDI sp pair (`tos_sf_pair_q`) or multi-uop fast guest insn (`mid_guest_insn_q`)!
  wire g_irq_cont_ok_c  = g_base_issue_c && irq_take_i && (tos_sf_pair_q || mid_guest_insn_q) &&
                          wrap_out_valid_w[0] && !out0_need_sub_c && !out0_is_tos_sf_c;

  // Gate Nano SKU UOC lookup strictly when UOC hit will be consumed immediately
  // (idle XIP_SBUF/D2/elastic-Q, Pipe-0 ready, live MMU/PMP X=1 verified!)
  wire uoc_lk_fire_c    = g_can_issue_c && (UOC_KB > 0) && fe_pipe_ready_i &&
                          wrap_pipe_idle_q && (wrap_xip_bytes_w == 5'd0) && !wrap_out_valid_w[0];
  wire uoc_raw_hit_c    = uoc_lk_fire_c && wrap_uoc_hit_w &&
                          !wrap_uoc_fp64_blk_w && !wrap_uoc_ext_blk_w;
  wire uoc_emit_fire_c  = uoc_raw_hit_c && !uoc0_need_sub_c;
  wire uoc_sub_fire_c   = uoc_raw_hit_c &&  uoc0_need_sub_c;
  // Suppress XIP fill on the exact cycle a ToS UOC match triggers a microstate spill/fill
  wire uoc_spfill_c     = uoc_lk_fire_c && !wrap_uoc_hit_w && wrap_pipe_busy_w;

  // Prevent speculative XIP prefetch from crossing a 4 KiB page boundary until
  // all earlier instructions on the current page have retired (closes spurious
  // page-fault traps on branches/bailouts near page end!).
  wire same_page_c      = (g_fetch_pc_q[63:12] == g_arch_pc_q[63:12]);
  wire page_x_ok_c      = same_page_c ||
                          ((wrap_xip_bytes_w == 5'd0) && !wrap_pipe_busy_w && np_pipe_empty_i) ||
                          (np_pipe_empty_i && !wrap_out_valid_w[0] && !g_br_inflight_q);

  // Also accept direct refill-done when mcu_if_stage returned valid lo bytes with ibuf_hi_err_i==1
  // (e.g., last 8B of an executable Sv39/PMP page before a non-executable next page).
  wire ibuf_avail_c     = ibuf_hit_i || (g_ibuf_refill_pend_q && ibuf_refill_done_i && !ibuf_refill_err_i);
  wire xip_fill_fire_c  = g_can_issue_c && ibuf_avail_c && wrap_xip_ready_w &&
                          !uoc_raw_hit_c && !uoc_spfill_c && page_x_ok_c &&
                          !g_hi_err_v_q && (wrap_xip_bytes_w <= 5'd16);
  wire g_ibuf_can_start_c = g_can_issue_c && !ibuf_avail_c && !g_ibuf_refill_pend_q &&
                            !ibuf_refill_busy_i && !ibuf_inval_i &&
                            !uoc_raw_hit_c && !uoc_spfill_c && page_x_ok_c && !g_hi_err_v_q;

  // Page-boundary-clamped fetch PC advance when ibuf_hi_err_i signals next page faulted
  wire [63:0] fill_pa_c = v32_if_xl_active_i ? v32_immu_pa_i : g_fetch_pc_q;

  always_ff @(posedge clk_i) begin : ff_uoc_pa_bloom
    if (rst_i || uoc_hard_inv_c || wrap_uoc_inv_w) begin
      uoc_code_pa_bloom_q <= 64'd0;
      uoc_bloom_all_q     <= 1'b0;
    end else if (xip_fill_fire_c) begin
      if (v32_if_xl_active_i && !v32_immu_hit_i) begin
        // Sound fallback if PA unavailable during fill
        uoc_bloom_all_q <= 1'b1;
      end else begin
        uoc_code_pa_bloom_q[pa_page_hash6(fill_pa_c[63:12])] <= 1'b1;
        if (fill_pa_c[11:0] >= 12'hFF8) begin
          uoc_code_pa_bloom_q[pa_page_hash6(fill_pa_c[63:12] + 52'd1)] <= 1'b1;
        end
      end
    end
  end

  always_ff @(posedge clk_i) begin : ff_v32_fetch_pc
    if (rst_i) begin
      g_fetch_pc_q         <= 64'd0;
      g_arch_pc_q          <= 64'd0;
      g_ibuf_refill_pend_q <= 1'b0;
      wrap_pipe_idle_q     <= 1'b1;
      g_br_inflight_q      <= 1'b0;
      g_hi_err_v_q         <= 1'b0;
      g_hi_err_cause_q     <= 4'd1;
      g_hi_err_tval_q      <= 64'd0;
      g_br_pred_next_q     <= 64'd0;
      fe_pred_flush_q      <= 1'b0;
      arch_ustate23_q      <= 23'd0;
      tos_sf_pair_q        <= 1'b0;
      mid_guest_insn_q     <= 1'b0;
    end else begin
      wrap_pipe_idle_q <= !wrap_pipe_busy_w && (wrap_xip_bytes_w == 5'd0) && !xip_fill_fire_c;
      fe_pred_flush_q  <= g_br_pred_valid_c && !uoc_emit_fire_c;

      if (!guest_active_i || fe_flush_c || (!wrap_pipe_busy_w && !wrap_out_valid_w[0])) begin
        tos_sf_pair_q <= 1'b0;
      end else if (in_stream_c && accept_cnt_c) begin
        tos_sf_pair_q <= out0_is_tos_sf_c;
      end

      if (!guest_active_i || fe_flush_c || (!wrap_pipe_busy_w && !wrap_out_valid_w[0])) begin
        mid_guest_insn_q <= 1'b0;
      end else if (in_stream_c && wrap_out_valid_w[0] && out0_need_sub_c) begin
        mid_guest_insn_q <= 1'b0;
      end else if (in_stream_c && accept_cnt_c && !out0_is_tos_sf_c && !tos_sf_pair_q) begin
        mid_guest_insn_q <= !wrap_out_mlast_w[0];
      end

      if (v32_ustate_we_i) begin
        arch_ustate23_q <= v32_ustate_wdata_i[26:4];
      end else if (v32_resume_enter_i) begin
        arch_ustate23_q <= {wrap_ustate_raw_w[26], 4'd0, 3'd0, wrap_ustate_raw_w[18:4]};
      end else if (guest_active_i && (!wrap_out_valid_w[0] || accept_cnt_c)) begin
        arch_ustate23_q <= wrap_ustate_raw_w[26:4];
      end

      if (!guest_active_i || guest_enter_i || g_ex_redir_i || fe_flush_c || g_ex_br_ok_i) begin
        g_br_inflight_q <= 1'b0;
      end else if (fe_pipe_valid_o && fe_pipe_ready_i && fe_pipe_sb_o.g_br_chk) begin
        g_br_inflight_q  <= 1'b1;
        g_br_pred_next_q <= fe_pipe_sb_o.g_br_pred_tkn
                          ? fe_pipe_sb_o.imm_val
                          : {((fe_pipe_sb_o.g_br_next_pc < fe_pipe_pc_o[31:0]) ? (fe_pipe_pc_o[63:32] + 32'd1) : fe_pipe_pc_o[63:32]),
                             fe_pipe_sb_o.g_br_next_pc};
      end

      if (guest_enter_i) begin
        g_fetch_pc_q         <= enter_pc_i;
        g_arch_pc_q          <= enter_pc_i;
        g_ibuf_refill_pend_q <= 1'b0;
        g_hi_err_v_q         <= 1'b0;
      end else if (g_ex_redir_i) begin
        g_fetch_pc_q         <= g_ex_redir_tgt_i;
        g_arch_pc_q          <= g_ex_redir_tgt_i;
        g_ibuf_refill_pend_q <= 1'b0;
        g_hi_err_v_q         <= 1'b0;
      end else if (fe_flush_c) begin
        g_ibuf_refill_pend_q <= 1'b0;
        g_hi_err_v_q         <= 1'b0;
      end else if (g_br_pred_valid_c) begin
        // Opt-A: Static BTFNT backward-branch + direct JAL prediction -> immediate target redirect!
        g_fetch_pc_q         <= fe_pipe_sb_o.imm_val;
        g_arch_pc_q          <= !fe_pipe_sb_o.g_br_chk
                              ? fe_pipe_sb_o.imm_val : fe_pipe_pc_o;
        g_ibuf_refill_pend_q <= 1'b0;
        g_hi_err_v_q         <= 1'b0;
      end else if (uoc_emit_fire_c) begin
        g_fetch_pc_q         <= g_fetch_pc_q + glen_bytes64(wrap_uoc_glen_w);
        // Non-branch fast-path UOC uop commits via NPIPE -> exact post-drain resume PC is pc + glen!
        g_arch_pc_q          <= uoc0_is_br_c
                              ? g_fetch_pc_q
                              : (g_fetch_pc_q + glen_bytes64(wrap_uoc_glen_w));
        g_ibuf_refill_pend_q <= 1'b0;
      end else if (uoc_sub_fire_c) begin
        g_fetch_pc_q         <= g_fetch_pc_q + glen_bytes64(wrap_uoc_glen_w);
        g_arch_pc_q          <= g_fetch_pc_q;
        g_ibuf_refill_pend_q <= 1'b0;
      end else if (xip_fill_fire_c) begin
        if (ibuf_hi_err_i) begin
          // Clamp to exact page/PMP boundary and remember faulted hi boundary for straddle trap check
          g_fetch_pc_q     <= ibuf_hi_err_tval_i;
          g_hi_err_v_q     <= 1'b1;
          g_hi_err_cause_q <= ibuf_hi_err_cause_i;
          g_hi_err_tval_q  <= ibuf_hi_err_tval_i;
        end else begin
          g_fetch_pc_q <= g_fetch_pc_q + 64'd8;
        end
        g_ibuf_refill_pend_q <= 1'b0;
      end else if (g_hi_err_v_q && g_can_issue_c && (wrap_xip_bytes_w == 5'd0) &&
                   !wrap_pipe_busy_w && !wrap_out_valid_w[0] && np_pipe_empty_i) begin
        // Execution cleanly fell through past the valid lo bytes onto the faulting hi boundary ->
        // clear clamp so g_ibuf_refill_start_o raises the exact Sv39/PMP fetch fault!
        g_hi_err_v_q <= 1'b0;
      end else if (g_ibuf_can_start_c) begin
        g_ibuf_refill_pend_q <= 1'b1;
      end else if (ibuf_inval_i || ibuf_refill_done_i || ibuf_refill_err_i || irq_take_i) begin
        g_ibuf_refill_pend_q <= 1'b0;
      end

      if (guest_active_i && g_ex_br_ok_i && g_br_inflight_q) begin
        // Advance architectural PC to exact resolved branch target/next_pc on correct prediction
        g_arch_pc_q <= g_br_pred_next_q;
      end else if ((g_can_issue_c || g_irq_cont_ok_c) && wrap_out_valid_w[0] && !g_br_pred_valid_c && !uoc_raw_hit_c) begin
        if (!out0_need_sub_c && fe_pipe_ready_i) begin
          // Final uop of non-branch guest instruction commits via NPIPE -> exact post-drain resume PC!
          g_arch_pc_q <= (!out0_is_br_c && !out0_is_tos_sf_c && !tos_sf_pair_q && wrap_out_mlast_w[0])
                       ? (wrap_out_pc_w[0] + glen_bytes64(wrap_out_uop_w[0][57:54]))
                       : wrap_out_pc_w[0];
        end else if (g_can_issue_c && out0_need_sub_c) begin
          g_arch_pc_q <= wrap_out_pc_w[0];
        end
      end else if (guest_active_i &&
                   (((g_sub_st_q == GSUB_SLOW_WAIT) && backend_done_i && !backend_err_i && !bail_sp_drain_q) ||
                    ((g_sub_st_q == GSUB_DYN_EXEC) && wrap_dyn_rsp_v_w && !(lat_is_ic_c && wrap_dyn_ic_hit_w)) ||
                    ((g_sub_st_q == GSUB_IC_PROP_WAIT) && backend_done_i && !backend_err_i)) &&
                   lat_mlast_q) begin
        g_arch_pc_q <= lat_pc_q + glen_bytes64(lat_uop_q[57:54]);
      end
    end
  end

  assign g_lookup_pc_o         = g_fetch_pc_q;
  assign g_ibuf_refill_start_o = g_ibuf_can_start_c;
  assign g_ibuf_hi_oob_o       = 1'b0;

  // =========================================================================
  // 4. Native Slot-0 Hook CAM Exact Architectural upc[3:0] Preemption & Resume
  // =========================================================================
  logic        hk_skid_v_q;
  logic [31:0] hk_skid_insn_q;
  logic        hk_skid_mlast_q;
  logic [3:0]  hk_skid_upc_q;
  logic [3:0]  hk_skid_r1_bank_q;
  logic [3:0]  hk_skid_r2_bank_q;
  logic [3:0]  hk_skid_rd_bank_q;

  logic        hk_seq_busy_q;
  logic [63:0] hk_active_pc_q;
  logic [3:0]  hk_exec_upc_q;
  logic [3:0]  hk_next_upc_q;
  logic        hk_saved_valid_q;
  logic        hk_saved_any_pc_q; // Set by software CSR_CHIM_USTATE restore (FreeRTOS switch)
  logic [3:0]  hk_saved_upc_q;
  logic [63:0] hk_saved_pc_q;
  logic        hk_resume_armed_q;
  logic [3:0]  hk_skip_until_q;

  wire hk_s0_inline_start_c = v32_s0_valid_i && v32_s0_hook_hit_o && !v32_s0_milli_trap_o;
  wire hk_resume_match_c    = hk_resume_armed_q && hk_saved_valid_q &&
                              (hk_saved_any_pc_q || (v32_s0_pc_i == hk_saved_pc_q));
  wire [3:0] out0_upc_c     = wrap_out_uop_w[0][107:104];
  wire hk_skip_uop_c        = !guest_active_i && hk_seq_busy_q && wrap_out_valid_w[0] &&
                              (out0_upc_c < hk_skip_until_q);

  always_ff @(posedge clk_i) begin : ff_hk_tracker
    if (rst_i) begin
      hk_skid_v_q       <= 1'b0;
      hk_skid_insn_q    <= 32'h0000_0013;
      hk_skid_mlast_q   <= 1'b0;
      hk_skid_upc_q     <= 4'd0;
      hk_skid_r1_bank_q <= 4'd0;
      hk_skid_r2_bank_q <= 4'd0;
      hk_skid_rd_bank_q <= 4'd0;
      hk_seq_busy_q     <= 1'b0;
      hk_active_pc_q    <= 64'd0;
      hk_exec_upc_q     <= 4'd0;
      hk_next_upc_q     <= 4'd0;
      hk_saved_valid_q  <= 1'b0;
      hk_saved_any_pc_q <= 1'b0;
      hk_saved_upc_q    <= 4'd0;
      hk_saved_pc_q     <= 64'd0;
      hk_resume_armed_q <= 1'b0;
      hk_skip_until_q   <= 4'd0;
    end else begin
      // FreeRTOS / M-mode explicit CSR_CHIM_USTATE (0x7C7) save/restore
      if (v32_ustate_we_i) begin
        hk_saved_upc_q    <= v32_ustate_wdata_i[3:0];
        hk_saved_valid_q  <= v32_ustate_wdata_i[27];
        hk_saved_any_pc_q <= v32_ustate_wdata_i[27];
        hk_resume_armed_q <= 1'b0;
      end else if (v32_trap_ret_i && hk_saved_valid_q) begin
        hk_resume_armed_q <= 1'b1;
      end

      // Mid-sequence Hook IRQ or synchronous fault: immediately discard skid & save exact upc!
      if (v32_hook_irq_take_i || v32_hook_fault_i) begin
        hk_skid_v_q <= 1'b0;
        if (hk_seq_busy_q) begin
          hk_seq_busy_q     <= 1'b0;
          hk_saved_valid_q  <= 1'b1;
          hk_saved_any_pc_q <= 1'b0;
          hk_saved_pc_q     <= hk_active_pc_q;
          hk_saved_upc_q    <= v32_hook_fault_i ? hk_exec_upc_q : hk_next_upc_q;
          hk_resume_armed_q <= 1'b0;
        end
      end else if (guest_active_i || fence_i_flush_i || wrap_uoc_inv_w) begin
        hk_skid_v_q   <= 1'b0;
        hk_seq_busy_q <= 1'b0;
      end else begin
        if (hk_s0_inline_start_c) begin
          hk_seq_busy_q     <= 1'b1;
          hk_active_pc_q    <= v32_s0_pc_i;
          hk_skip_until_q   <= hk_resume_match_c ? hk_saved_upc_q : 4'd0;
          hk_next_upc_q     <= hk_resume_match_c ? hk_saved_upc_q : 4'd0;
          if (hk_resume_match_c) begin
            hk_resume_armed_q <= 1'b0;
          end
        end

        if (v32_hook_uop_ready_i && hk_skid_v_q) begin
          hk_skid_v_q   <= 1'b0;
          hk_exec_upc_q <= hk_skid_upc_q;
        end else if (!hk_skid_v_q && hk_seq_busy_q && wrap_out_valid_w[0] && !hk_skip_uop_c) begin
          hk_skid_v_q       <= 1'b1;
          hk_skid_insn_q    <= wrap_out_insn32_w[0];
          hk_skid_mlast_q   <= wrap_out_mlast_w[0];
          hk_skid_upc_q     <= out0_upc_c;
          hk_skid_r1_bank_q <= wrap_out_r1_bank_w[0];
          hk_skid_r2_bank_q <= wrap_out_r2_bank_w[0];
          hk_skid_rd_bank_q <= wrap_out_rd_bank_w[0];
        end

        if (v32_hook_uop_mlast_done_i) begin
          hk_seq_busy_q     <= 1'b0;
          hk_skid_v_q       <= 1'b0;
          hk_next_upc_q     <= 4'd0;
          hk_skip_until_q   <= 4'd0;
          if (hk_saved_valid_q && (hk_saved_any_pc_q || (hk_active_pc_q == hk_saved_pc_q))) begin
            hk_saved_valid_q  <= 1'b0;
            hk_saved_any_pc_q <= 1'b0;
            hk_saved_upc_q    <= 4'd0;
          end
        end else if (v32_hook_uop_done_i) begin
          hk_next_upc_q <= hk_exec_upc_q + 4'd1;
        end
      end
    end
  end

  // Architectural CSR_CHIM_USTATE (0x7C7) overlay with exact retired hook upc[3:0]
  // and exact architectural (non-speculative) ToS/predicate snapshot arch_ustate23_q!
  always_comb begin : comb_ustate_export
    v32_ustate_o       = wrap_ustate_raw_w;
    v32_ustate_o[26:4] = arch_ustate23_q;
    if (hk_seq_busy_q) begin
      v32_ustate_o[3:0] = hk_next_upc_q;
      v32_ustate_o[27]  = 1'b1;
    end else if (hk_saved_valid_q) begin
      v32_ustate_o[3:0] = hk_saved_upc_q;
      v32_ustate_o[27]  = 1'b1;
    end
  end

  // =========================================================================
  // 5. Guest Slow / Dynamic / Micro-IC / ToS Spill-Fill / Bailout Micro-FSM
  // =========================================================================
  logic        dyn_req_valid_c;
  logic [5:0]  dyn_req_op_c;
  logic [1:0]  dyn_req_subop_c;
  logic [1:0]  dyn_req_tag_cfg_c;
  logic [6:0]  dyn_req_bail_cls_c;
  logic [63:0] dyn_req_gpc_c;
  logic [63:0] dyn_req_imm_c;
  logic [63:0] dyn_req_rs1_c;
  logic [63:0] dyn_req_rs2_c;
  logic [15:0] dyn_req_ic_atom_c;

  logic        sub_pop_q_c;
  logic        sub_trap_fire_c;
  logic [7:0]  sub_trap_cause_c;
  logic [63:0] sub_trap_epc_c;
  logic [63:0] sub_trap_tval_c;
  logic        sub_sp_sync_c;

  // Dynamic RF read address taps (from latched uop in GSUB_DRAIN -> GSUB_DYN_EXEC)
  assign v32_eff_sp_reg_o  = wrap_eff_sp_reg_w;
  assign v32_dyn_r1_bank_o = lat_r1_bank_q;
  assign v32_dyn_r1_idx_o  = lat_uop_q[19:15];
  assign v32_dyn_r2_bank_o = lat_r2_bank_q;
  assign v32_dyn_r2_idx_o  = lat_uop_q[25:21];

  wire [5:0]  lat_dyn_op_c     = lat_is_bail_meta_q ? V32_DYN_BAILOUT_HELPER : lat_uop_q[8:3];
  wire [1:0]  lat_dyn_subop_c  = lat_uop_q[59:58];
  wire [1:0]  lat_dyn_tcfg_c   = lat_uop_q[37:36];
  wire [6:0]  lat_dyn_bcls_c   = lat_is_bail_meta_q ? lat_meta_q[6:0] : lat_uop_q[103:97];
  wire [63:0] lat_imm64_c      = {{32{lat_uop_q[96]}}, lat_uop_q[95:64]};
  wire        lat_is_ic_ld_c   = lat_is_dyn_q && (lat_dyn_op_c == V32_DYN_IC_PROBE_LD);
  wire        lat_is_ic_st_c   = lat_is_dyn_q && (lat_dyn_op_c == V32_DYN_IC_PROBE_ST);
  assign      lat_is_ic_c      = lat_is_ic_ld_c || lat_is_ic_st_c;

  // Mux u_dyn_engine between native CHIMERA.RESUME (CORE_EXEC) and guest dynamic uops!
  always_comb begin : comb_dyn_req
    dyn_req_valid_c    = 1'b0;
    dyn_req_op_c       = 6'd0;
    dyn_req_subop_c    = 2'd0;
    dyn_req_tag_cfg_c  = 2'd0;
    dyn_req_bail_cls_c = 7'd0;
    dyn_req_gpc_c      = g_arch_pc_q;
    dyn_req_imm_c      = 64'd0;
    dyn_req_rs1_c      = lat_dyn_rs1_q;
    dyn_req_rs2_c      = lat_dyn_rs2_q;
    dyn_req_ic_atom_c  = 16'd0;

    if (v32_native_resume_req_i) begin
      dyn_req_valid_c = 1'b1;
      dyn_req_op_c    = V32_DYN_CHIMERA_RESUME;
      dyn_req_rs1_c   = v32_native_resume_pc_i;
      dyn_req_rs2_c   = v32_native_resume_sp_i;
    end else if (guest_active_i && (g_sub_st_q == GSUB_DYN_EXEC)) begin
      dyn_req_valid_c    = 1'b1;
      dyn_req_op_c       = lat_dyn_op_c;
      dyn_req_subop_c    = lat_dyn_subop_c;
      dyn_req_tag_cfg_c  = lat_dyn_tcfg_c;
      dyn_req_bail_cls_c = lat_dyn_bcls_c;
      dyn_req_gpc_c      = lat_pc_q;
      dyn_req_imm_c      = lat_imm64_c;
      dyn_req_rs1_c      = lat_dyn_rs1_q;
      dyn_req_rs2_c      = lat_is_ic_c ? lat_dyn_shape_q : lat_dyn_rs2_q;
      dyn_req_ic_atom_c  = lat_imm64_c[15:0];
    end
  end

  // Combinational outputs driven by Guest Sub-FSM
  always_comb begin : comb_gsub_outputs
    fe_uop_valid_o   = 1'b0;
    fe_uop_insn32_o  = 32'h0000_0013;
    fe_uop_sb_o      = '0;
    v32_rf_wr_en_c   = 1'b0;
    v32_rf_wr_bank_c = 4'd0;
    v32_rf_wr_addr_c = 5'd0;
    v32_rf_wr_data_c = 64'd0;
    v32_bail_fire_c  = 1'b0;
    g_retire_cnt_c   = 3'd0;
    sub_pop_q_c      = 1'b0;
    sub_trap_fire_c  = 1'b0;
    sub_trap_cause_c = V32_FAULT_NONE;
    sub_trap_epc_c   = lat_pc_q;
    sub_trap_tval_c  = lat_trap_tval_q;
    sub_sp_sync_c    = 1'b0;

    unique case (g_sub_st_q)
      GSUB_SLOW_EXEC: begin
        fe_uop_valid_o           = 1'b1;
        fe_uop_insn32_o          = lat_insn32_q;
        fe_uop_sb_o.r1_bank      = lat_r1_bank_q;
        fe_uop_sb_o.r2_bank      = lat_r2_bank_q;
        fe_uop_sb_o.rd_bank      = lat_rd_bank_q;
        fe_uop_sb_o.is_linmem    = !lat_is_tos_sf_q && lat_uop_q[42];
        fe_uop_sb_o.imm_override = !lat_uop_q[41] && (lat_uop_q[42] || lat_uop_q[33]);
        fe_uop_sb_o.imm_val      = lat_imm64_c;
        fe_uop_sb_o.guest_commit = !bail_sp_drain_q && !lat_is_tos_sf_q && lat_mlast_q;
      end

      GSUB_SLOW_WAIT: begin
        if (backend_done_i && !backend_err_i && !lat_from_uoc_q) begin
          sub_pop_q_c = 1'b1;
        end
      end

      GSUB_IC_LD_SHAPE: begin
        // Load shape_id from *(unbox(obj_ptr) + obj_cfg.shape_ptr_off) into backend_res_i (rd=x0);
        // MUST NOT launch load if tagged value fails obj_ptr tag check!
        fe_uop_valid_o           = wrap_dyn_ic_ptr_ok_w;
        fe_uop_insn32_o          = {12'd0, 5'd0, (wrap_dyn_ic_shape_w32_w ? 3'b110 : 3'b011), 5'd0, 7'b0000011};
        fe_uop_sb_o.imm_override = 1'b1;
        fe_uop_sb_o.imm_val      = wrap_dyn_ic_shape_adr_w;
        fe_uop_sb_o.guest_commit = 1'b0;
      end

      GSUB_DYN_EXEC: begin
        if (wrap_dyn_trap_v_w) begin
          sub_trap_fire_c  = 1'b1;
          sub_trap_cause_c = wrap_dyn_trap_cause_w;
          sub_trap_epc_c   = lat_pc_q;
          sub_trap_tval_c  = lat_pc_q;
        end else if (wrap_dyn_rsp_v_w && !lat_is_ic_c) begin
          if (wrap_dyn_rd_we_w && lat_uop_q[47] &&
              !((lat_rd_bank_q == 4'd0) && (lat_uop_q[13:9] == 5'd0))) begin
            v32_rf_wr_en_c   = 1'b1;
            v32_rf_wr_bank_c = lat_rd_bank_q;
            v32_rf_wr_addr_c = lat_uop_q[13:9];
            v32_rf_wr_data_c = wrap_dyn_rd_val_w;
          end
          g_retire_cnt_c = lat_mlast_q ? 3'd1 : 3'd0;
          sub_pop_q_c    = !lat_from_uoc_q;
        end else if (!wrap_dyn_rsp_v_w && !wrap_dyn_bail_fire_w) begin
          // Entering ToS bailout flush: pop triggering dyn uop so u_microstate can emit spills!
          sub_pop_q_c = !lat_from_uoc_q;
        end
      end

      GSUB_IC_PROP_MEM: begin
        fe_uop_valid_o           = 1'b1;
        fe_uop_sb_o.imm_override = 1'b1;
        fe_uop_sb_o.imm_val      = lat_ic_prop_adr_q;
        fe_uop_sb_o.guest_commit = lat_mlast_q;
        if (lat_is_ic_ld_c) begin
          // LD rd, 0(x0) + imm_override(prop_addr)
          fe_uop_insn32_o     = {12'd0, 5'd0, 3'b011, (lat_uop_q[47] ? lat_uop_q[13:9] : 5'd0), 7'b0000011};
          fe_uop_sb_o.rd_bank = lat_rd_bank_q;
        end else begin
          // SD rs2, 0(x0) + imm_override(prop_addr)
          fe_uop_insn32_o     = {7'd0, lat_uop_q[25:21], 5'd0, 3'b011, 5'd0, 7'b0100011};
          fe_uop_sb_o.r2_bank = lat_r2_bank_q;
        end
      end

      GSUB_IC_PROP_WAIT: begin
        if (backend_done_i && !backend_err_i && !lat_from_uoc_q) begin
          sub_pop_q_c = 1'b1;
        end
      end

      GSUB_BAIL_ABI: begin
        v32_rf_wr_en_c   = 1'b1;
        v32_rf_wr_bank_c = 4'd0;
        unique case (bail_abi_step_q)
          2'd0: begin v32_rf_wr_addr_c = 5'd10; v32_rf_wr_data_c = bail_a0_q; end // a0 = vm_ctx
          2'd1: begin v32_rf_wr_addr_c = 5'd11; v32_rf_wr_data_c = bail_a1_q; end // a1 = guest_pc
          2'd2: begin v32_rf_wr_addr_c = 5'd12; v32_rf_wr_data_c = bail_a2_q; end // a2 = raw_imm
          default: begin
            v32_rf_wr_addr_c = 5'd13; // a3 = flushed guest_sp
            v32_rf_wr_data_c = bail_a3_q;
            v32_bail_fire_c  = 1'b1;
          end
        endcase
      end

      GSUB_TRAP_WAIT: begin
        if (np_pipe_empty_i) begin
          sub_trap_fire_c  = 1'b1;
          sub_trap_cause_c = lat_trap_cause_q;
          sub_trap_epc_c   = lat_pc_q;
          sub_trap_tval_c  = lat_trap_tval_q;
        end
      end

      default: ;
    endcase
  end

  always_ff @(posedge clk_i) begin : ff_gsub_fsm
    if (rst_i || !guest_active_i || guest_enter_i || g_ex_redir_i || fe_pipe_abort_i || v32_bail_fire_c) begin
      g_sub_st_q         <= GSUB_STREAM;
      lat_from_uoc_q     <= 1'b0;
      lat_uop_q          <= 112'd0;
      lat_insn32_q       <= 32'h0000_0013;
      lat_pc_q           <= 64'd0;
      lat_meta_q         <= 16'd0;
      lat_r1_bank_q      <= 4'd0;
      lat_r2_bank_q      <= 4'd0;
      lat_rd_bank_q      <= 4'd0;
      lat_mlast_q        <= 1'b0;
      lat_is_tos_sf_q    <= 1'b0;
      lat_is_dyn_q       <= 1'b0;
      lat_is_bail_meta_q <= 1'b0;
      lat_is_trap_q      <= 1'b0;
      lat_trap_cause_q   <= 8'd0;
      lat_trap_tval_q    <= 64'd0;
      lat_dyn_rs1_q      <= 64'd0;
      lat_dyn_rs2_q      <= 64'd0;
      lat_dyn_shape_q    <= 64'd0;
      lat_ic_prop_adr_q  <= 64'd0;
      bail_jump_lat_q    <= 1'b0;
      bail_target_pc_q   <= 64'd0;
      bail_a0_q          <= 64'd0;
      bail_a1_q          <= 64'd0;
      bail_a2_q          <= 64'd0;
      bail_a3_q          <= 64'd0;
      bail_abi_step_q    <= 2'd0;
      bail_sp_drain_q    <= 1'b0;
      bail_sp_wait_q     <= 1'b0;
    end else begin
      // Capture bailout jump envelope immediately when u_dyn_engine finishes ToS flush!
      if ((g_sub_st_q == GSUB_BAIL_FLUSH) || bail_sp_drain_q) begin
        if (wrap_dyn_bail_fire_w) begin
          bail_jump_lat_q  <= 1'b1;
          bail_target_pc_q <= wrap_dyn_bail_pc_w;
          bail_a0_q        <= wrap_dyn_a0_w;
          bail_a1_q        <= wrap_dyn_a1_w;
          bail_a2_q        <= wrap_dyn_a2_w;
          bail_a3_q        <= wrap_dyn_a3_w;
        end
      end

      unique case (g_sub_st_q)
        GSUB_STREAM: begin
          bail_jump_lat_q <= 1'b0;
          bail_sp_drain_q <= 1'b0;
          bail_sp_wait_q  <= 1'b0;
          if (!irq_take_i && !wdt_exp_i && !g_ex_squash_i && !g_br_inflight_q) begin
            if (wrap_safepoint_fire_w && (v32_safepoint_csr_i[0] || v32_safepoint_csr_i[1])) begin
              // Safepoint yield bailout (class 6) or hard-RT trap!
              lat_from_uoc_q     <= 1'b1;
              lat_uop_q          <= 112'd0;
              lat_pc_q           <= g_arch_pc_q;
              lat_meta_q         <= {7'd0, 1'b1, 1'b0, V32_BAIL_SAFEPOINT_YIELD};
              lat_is_tos_sf_q    <= 1'b0;
              lat_is_dyn_q       <= 1'b1;
              lat_is_bail_meta_q <= 1'b1;
              lat_is_trap_q      <= 1'b0;
              g_sub_st_q         <= GSUB_DRAIN;
            end else if (uoc_sub_fire_c) begin
              lat_from_uoc_q     <= 1'b1;
              lat_uop_q          <= wrap_uoc_uop_w;
              lat_insn32_q       <= wrap_uoc_insn32_w;
              lat_pc_q           <= g_fetch_pc_q;
              lat_meta_q         <= 16'd0;
              lat_r1_bank_q      <= wrap_uoc_r1_bank_w;
              lat_r2_bank_q      <= wrap_uoc_r2_bank_w;
              lat_rd_bank_q      <= wrap_uoc_rd_bank_w;
              lat_mlast_q        <= 1'b1;
              lat_is_tos_sf_q    <= 1'b0;
              lat_is_dyn_q       <= uoc0_is_dyn_c;
              lat_is_bail_meta_q <= 1'b0;
              lat_is_trap_q      <= 1'b0;
              g_sub_st_q         <= GSUB_DRAIN;
            end else if (wrap_out_valid_w[0] && out0_need_sub_c && !uoc_raw_hit_c) begin
              lat_from_uoc_q     <= 1'b0;
              lat_uop_q          <= wrap_out_uop_w[0];
              lat_insn32_q       <= wrap_out_insn32_w[0];
              lat_pc_q           <= wrap_out_pc_w[0];
              lat_meta_q         <= wrap_out_meta_w[0];
              lat_r1_bank_q      <= wrap_out_r1_bank_w[0];
              lat_r2_bank_q      <= wrap_out_r2_bank_w[0];
              lat_rd_bank_q      <= wrap_out_rd_bank_w[0];
              lat_mlast_q        <= wrap_out_mlast_w[0];
              lat_is_tos_sf_q    <= out0_is_tos_sf_c;
              lat_is_dyn_q       <= out0_is_dyn_c || out0_is_bail_c;
              lat_is_bail_meta_q <= out0_is_bail_c && !out0_is_dyn_c;
              lat_is_trap_q      <= out0_is_trap_c || out0_hi_err_c;
              lat_trap_cause_q   <= out0_hi_err_c ? {4'd0, g_hi_err_cause_q} : wrap_out_meta_w[0][7:0];
              lat_trap_tval_q    <= out0_hi_err_c ? g_hi_err_tval_q          : wrap_out_pc_w[0];
              g_sub_st_q         <= (out0_is_trap_c || out0_hi_err_c) ? GSUB_TRAP_WAIT : GSUB_DRAIN;
            end
          end
        end

        GSUB_DRAIN: begin
          if (np_pipe_empty_i) begin
            lat_dyn_rs1_q <= v32_dyn_r1_val_i;
            lat_dyn_rs2_q <= v32_dyn_r2_val_i;
            if (lat_is_trap_q) begin
              g_sub_st_q <= GSUB_TRAP_WAIT;
            end else if (lat_is_dyn_q) begin
              if (lat_is_ic_c) begin
                g_sub_st_q <= GSUB_IC_LD_SHAPE;
              end else begin
                g_sub_st_q <= GSUB_DYN_EXEC;
              end
            end else begin
              g_sub_st_q <= GSUB_SLOW_EXEC;
            end
          end
        end

        GSUB_SLOW_EXEC: begin
          g_sub_st_q <= GSUB_SLOW_WAIT;
        end

        GSUB_SLOW_WAIT: begin
          if (backend_done_i) begin
            if (backend_err_i) begin
              bail_sp_wait_q <= 1'b0;
              g_sub_st_q     <= GSUB_STREAM;
            end else if (bail_sp_drain_q) begin
              // Track paired ADDI sp_gpr, sp_gpr, -8 emitted by fe_top right after each SD (u[110]=1)!
              bail_sp_wait_q <= lat_is_tos_sf_q;
              g_sub_st_q     <= GSUB_BAIL_FLUSH;
            end else begin
              g_sub_st_q     <= GSUB_STREAM;
            end
          end
        end

        GSUB_IC_LD_SHAPE: begin
          if (!wrap_dyn_ic_ptr_ok_w) begin
            // Tagged non-object pointer -> skip dereference & let u_dyn_engine bail cleanly!
            lat_dyn_shape_q <= 64'd0;
            g_sub_st_q      <= GSUB_DYN_EXEC;
          end else begin
            g_sub_st_q <= GSUB_IC_WAIT_SHAPE;
          end
        end

        GSUB_IC_WAIT_SHAPE: begin
          if (backend_done_i) begin
            if (backend_err_i) begin
              g_sub_st_q <= GSUB_STREAM;
            end else begin
              lat_dyn_shape_q <= backend_res_i;
              g_sub_st_q      <= GSUB_DYN_EXEC;
            end
          end
        end

        GSUB_DYN_EXEC: begin
          if (wrap_dyn_trap_v_w) begin
            g_sub_st_q <= GSUB_STREAM;
          end else if (wrap_dyn_rsp_v_w) begin
            if (lat_is_ic_c && wrap_dyn_ic_hit_w) begin
              lat_ic_prop_adr_q <= wrap_dyn_ic_adr_w;
              g_sub_st_q        <= GSUB_IC_PROP_MEM;
            end else begin
              g_sub_st_q <= GSUB_STREAM;
            end
          end else if (wrap_dyn_bail_fire_w) begin
            bail_jump_lat_q  <= 1'b1;
            bail_target_pc_q <= wrap_dyn_bail_pc_w;
            bail_a0_q        <= wrap_dyn_a0_w;
            bail_a1_q        <= wrap_dyn_a1_w;
            bail_a2_q        <= wrap_dyn_a2_w;
            bail_a3_q        <= wrap_dyn_a3_w;
            bail_abi_step_q  <= 2'd0;
            g_sub_st_q       <= GSUB_BAIL_ABI;
          end else begin
            // Dirty ToS slots need spill-flush before jumping to HELPER_BASE
            bail_sp_drain_q <= 1'b1;
            g_sub_st_q      <= GSUB_BAIL_FLUSH;
          end
        end

        GSUB_IC_PROP_MEM: begin
          g_sub_st_q <= GSUB_IC_PROP_WAIT;
        end

        GSUB_IC_PROP_WAIT: begin
          if (backend_done_i) begin
            g_sub_st_q <= GSUB_STREAM;
          end
        end

        GSUB_BAIL_FLUSH: begin
          if (wrap_out_valid_w[0]) begin
            // Execute BOTH ToS spill SD tos_reg, -8(sp_reg) (u[110]=1) AND
            // paired architectural ADDI sp_reg, sp_reg, -8 (u[110]=0) from fe_top!
            lat_from_uoc_q  <= 1'b0;
            lat_uop_q       <= wrap_out_uop_w[0];
            lat_insn32_q    <= wrap_out_insn32_w[0];
            lat_pc_q        <= wrap_out_pc_w[0];
            lat_r1_bank_q   <= wrap_out_r1_bank_w[0];
            lat_r2_bank_q   <= wrap_out_r2_bank_w[0];
            lat_rd_bank_q   <= wrap_out_rd_bank_w[0];
            lat_mlast_q     <= 1'b0;
            lat_is_tos_sf_q <= wrap_out_uop_w[0][110];
            lat_is_dyn_q    <= 1'b0;
            lat_is_trap_q   <= 1'b0;
            g_sub_st_q      <= GSUB_SLOW_EXEC;
          end else if (bail_jump_lat_q && !bail_sp_wait_q && (wrap_tos_depth_w == 4'd0)) begin
            bail_abi_step_q <= 2'd0;
            g_sub_st_q      <= GSUB_BAIL_ABI;
          end
        end

        GSUB_BAIL_ABI: begin
          if (bail_abi_step_q == 2'd3) begin
            g_sub_st_q <= GSUB_STREAM;
          end else begin
            bail_abi_step_q <= bail_abi_step_q + 2'd1;
          end
        end

        GSUB_TRAP_WAIT: begin
          if (np_pipe_empty_i) begin
            g_sub_st_q <= GSUB_STREAM;
          end
        end

        default: g_sub_st_q <= GSUB_STREAM;
      endcase
    end
  end

  // =========================================================================
  // 6. Unified Chimera-Nano v3.2 Wrapper Instance (`PROFILE_NANO = 1`)
  // =========================================================================
  assign wrap_mode_eff_c = {v32_mode_csr_i[63:8], chim_mode_key_i};

  // On CHIMERA.RESUME clear tos_depth/head=0; on MRET guest_enter_i re-write
  // wrap_ustate_raw_w so u_microstate preserves pred_cnt/cond/mask/bd_pend
  // while fe_flush_c clears stale XIP_SBUF/D0-D2/elastic-Q uops!
  wire        wrap_ustate_we_c    = v32_ustate_we_i || v32_resume_enter_i || guest_enter_i;
  wire [63:0] wrap_ustate_wdata_c = v32_ustate_we_i
                                  ? v32_ustate_wdata_i
                                  : v32_resume_enter_i
                                    ? {wrap_ustate_raw_w[63:26], 4'd0, 3'd0, wrap_ustate_raw_w[18:0]}
                                    : {wrap_ustate_raw_w[63:27], arch_ustate23_q, wrap_ustate_raw_w[3:0]};

  // Keep u_microstate.guest_sp_q continuously synchronized with live Bank-0 guest_sp_reg
  // on guest entry, CHIMERA.RESUME, or whenever ToS is empty & idle!
  wire wrap_sp_sync_we_c = guest_enter_i || v32_resume_enter_i || sub_sp_sync_c ||
                           (guest_active_i && in_stream_c && np_pipe_empty_i &&
                            !wrap_pipe_busy_w && (wrap_tos_depth_w == 4'd0));

  assign accept_cnt_c = guest_active_i
                      ? (in_stream_c
                          ? (fe_pipe_ready_i &&
                             ((g_can_issue_c && !uoc_raw_hit_c && wrap_out_valid_w[0] && !out0_need_sub_c) ||
                              g_irq_cont_ok_c))
                          : sub_pop_q_c)
                      : (hk_skip_uop_c || (!hk_skid_v_q && hk_seq_busy_q && wrap_out_valid_w[0]));

  /* verilator lint_off UNUSEDSIGNAL */
  logic        wrap_cfg_rdy_w, wrap_cfg_rej_w, wrap_xcmd_rdy_w;
  logic [1:0]  wrap_s0_act_w, wrap_s0_priv_w, wrap_s0_milli_priv_w;
  logic        wrap_s0_d3_w;
  logic [3:0]  wrap_hook_upc_w;
  logic        wrap_hook_bwb_w;
  logic        wrap_sp_pend_w;
  logic [3:0]  wrap_irq_lat_w;
  logic [11:0] wrap_uoc_hdr_w;
  logic [0:0]  wrap_out_ext_reg_w;
  logic        wrap_patch_locked_w, wrap_crc_ok_w;
  logic [31:0] wrap_crc_live_w;
  logic [7:0]  wrap_act_pid_w, wrap_patch_epoch_w;
  logic        wrap_tpl_rw_fp64_w;
  logic [2:0]  wrap_tos_head_w;
  logic [31:0] wrap_pmu_fp64_rw_w, wrap_pmu_fp64_insns_w;
  /* verilator lint_on UNUSEDSIGNAL */

  mcu_chimera_v32_nano_wrap #(
      .UOC_KB   (UOC_KB),
      .OUT_W    (1),
      .Q_DEPTH  (V32_Q_DEPTH),
      .IC_EN_HW (1'b1),
      .ICG_EN   (ICG_EN)
  ) u_v32_nano_wrap (
      .clk_i                 (clk_i),
      .rst_i                 (rst_i),
      .dft_scan_en_i         (dft_scan_en_i),
      .flush_i               (fe_flush_c || fe_pred_flush_q),
      .smc_inv_valid_i       (uoc_hard_inv_c),
      .priv_cur_i            (v32_priv_cur_i),
      .asid_i                (v32_asid_i),
      .csr_chim_mode_i       (wrap_mode_eff_c),
      .csr_sp_lo_bound_i     (v32_sp_bound_i),
      .csr_sp_hi_bound_i     (v32_sp_hi_bound_i),
      .csr_vm_ctx_i          (v32_vm_ctx_i),
      .csr_helper_base_i     (v32_helper_base_i),
      .csr_helper_base_we_i  (v32_helper_base_we_i),
      .csr_ustate_we_i       (wrap_ustate_we_c),
      .csr_ustate_wdata_i    (wrap_ustate_wdata_c),
      .csr_ustate_o          (wrap_ustate_raw_w),
      .csr_ic_fill_we_i      (v32_ic_fill_we_i),
      .csr_ic_fill_data_i    (v32_ic_fill_data_i),
      .csr_ic_inv_i          (v32_ic_inv_i),
      .guest_sp_val_i        (v32_rf_sp_val_i),
      .guest_sp_sync_we_i    (wrap_sp_sync_we_c),
      .ckpt_save_i           (1'b0),
      .ckpt_save_id_i        (2'd0),
      .ckpt_restore_i        (1'b0),
      .ckpt_restore_id_i     (2'd0),
      .eff_sp_reg_o          (wrap_eff_sp_reg_w),
      .obj_cfg_o             (v32_obj_cfg_o),
      .tag_cfg0_o            (v32_tag_cfg0_o),
      .tag_cfg1_o            (v32_tag_cfg1_o),
      .tag_cfg2_o            (v32_tag_cfg2_o),
      .tag_cfg3_o            (v32_tag_cfg3_o),
      .dyn_ic_ptr_ok_o       (wrap_dyn_ic_ptr_ok_w),
      .dyn_ic_shape_addr_o   (wrap_dyn_ic_shape_adr_w),
      .dyn_ic_shape_w32_o    (wrap_dyn_ic_shape_w32_w),
      .macro_inflight_i      (!np_pipe_empty_i),
      .cfg_valid_i           (chim_cfg_v_i),
      .cfg_op_i              (v32_cfg_op_i),
      .cfg_idx_i             (v32_cfg_idx_i),
      .cfg_data_i            (chim_cfg_data_i),
      .cfg_ready_o           (wrap_cfg_rdy_w),
      .cfg_reject_o          (wrap_cfg_rej_w),
      .xcmd_valid_i          (chim_xcmd_v_i),
      .xcmd_op_i             (chim_xcmd_op_i),
      .xcmd_arg_i            (chim_xcmd_arg_i),
      .xcmd_ready_o          (wrap_xcmd_rdy_w),
      .xcmd_ok_o             (nano_xcmd_ok_o),
      .xcmd_reject_o         (nano_xcmd_reject_o),
      .xcmd_fault_code_o     (nano_xcmd_fault_o),
      .s0_valid_i            (v32_s0_valid_i),
      .s0_insn_i             (v32_s0_insn_i),
      .s0_pc_i               (v32_s0_pc_i),
      .s0_priv_i             (v32_priv_cur_i),
      .s0_hook_hit_o         (v32_s0_hook_hit_o),
      .s0_hook_action_o      (wrap_s0_act_w),
      .s0_suppress_d3_o      (wrap_s0_d3_w),
      .s0_exec_priv_o        (wrap_s0_priv_w),
      .s0_milli_trap_o       (v32_s0_milli_trap_o),
      .s0_milli_pc_o         (v32_s0_milli_pc_o),
      .s0_milli_priv_o       (wrap_s0_milli_priv_w),
      .hook_seq_active_o     (wrap_hook_seq_act_w),
      .hook_seq_upc_o        (wrap_hook_upc_w),
      .hook_seq_preempt_ack_o(wrap_hook_preempt_ack_w),
      .hook_seq_base_wb_en_o (wrap_hook_bwb_w),
      .irq_pend_i            (irq_take_i),
      .fault_pend_i          (fe_pipe_abort_i || v32_hook_fault_i || v32_hook_irq_take_i),
      .trap_ret_i            (1'b0), // Exact retired upc[3:0] resume managed by hk_skip_until_q!
      .gc_safepoint_req_i    (v32_safepoint_csr_i[0]),
      .wdt_quota_en_i        (v32_safepoint_csr_i[1]),
      .wdt_reload_we_i       (v32_safepoint_we_i),
      .wdt_reload_val_i      (v32_safepoint_csr_i[31:16]),
      .safepoint_pend_o      (wrap_sp_pend_w),
      .safepoint_fire_o      (wrap_safepoint_fire_w),
      .irq_preempt_lat_o     (wrap_irq_lat_w),
      .xip_fill_valid_i      (xip_fill_fire_c),
      .xip_fill_pc_i         (g_fetch_pc_q),
      .xip_fill_data_i       (ibuf_win64_i),
      .xip_fill_pmp_x_ok_i   (!ibuf_refill_err_i),
      .xip_fill_ready_o      (wrap_xip_ready_w),
      .xip_sbuf_bytes_o      (wrap_xip_bytes_w),
      .uoc_lk_valid_i        (uoc_lk_fire_c),
      .uoc_lk_pc_i           (g_fetch_pc_q),
      .uoc_lk_pmp_x_i        (!ibuf_refill_err_i && v32_immu_x_ok_i),
      .uoc_hit_o             (wrap_uoc_hit_w),
      .uoc_uop_o             (wrap_uoc_uop_w),
      .uoc_insn32_o          (wrap_uoc_insn32_w),
      .uoc_r1_bank_o         (wrap_uoc_r1_bank_w),
      .uoc_r2_bank_o         (wrap_uoc_r2_bank_w),
      .uoc_rd_bank_o         (wrap_uoc_rd_bank_w),
      .uoc_fp64_blk_o        (wrap_uoc_fp64_blk_w),
      .uoc_ext_reg_blk_o     (wrap_uoc_ext_blk_w),
      .uoc_glen_o            (wrap_uoc_glen_w),
      .uoc_tos_hdr_o         (wrap_uoc_hdr_w),
      .dyn_req_valid_i       (dyn_req_valid_c),
      .dyn_req_op_i          (dyn_req_op_c),
      .dyn_req_subop_i       (dyn_req_subop_c),
      .dyn_req_tag_cfg_i     (dyn_req_tag_cfg_c),
      .dyn_req_bail_cls_i    (dyn_req_bail_cls_c),
      .dyn_req_gpc_i         (dyn_req_gpc_c),
      .dyn_req_imm_i         (dyn_req_imm_c),
      .dyn_req_rs1_i         (dyn_req_rs1_c),
      .dyn_req_rs2_i         (dyn_req_rs2_c),
      .dyn_req_ic_atom_i     (dyn_req_ic_atom_c),
      .dyn_resp_valid_o      (wrap_dyn_rsp_v_w),
      .dyn_resp_rd_we_o      (wrap_dyn_rd_we_w),
      .dyn_resp_rd_val_o     (wrap_dyn_rd_val_w),
      .dyn_ic_hit_o          (wrap_dyn_ic_hit_w),
      .dyn_ic_prop_addr_o    (wrap_dyn_ic_adr_w),
      .dyn_bail_jump_fire_o  (wrap_dyn_bail_fire_w),
      .dyn_bail_target_pc_o  (wrap_dyn_bail_pc_w),
      .dyn_bail_class_o      (wrap_dyn_bail_cls_w),
      .dyn_bail_a0_ctx_o     (wrap_dyn_a0_w),
      .dyn_bail_a1_gpc_o     (wrap_dyn_a1_w),
      .dyn_bail_a2_imm_o     (wrap_dyn_a2_w),
      .dyn_bail_a3_gsp_o     (wrap_dyn_a3_w),
      .dyn_resume_fire_o     (wrap_dyn_res_fire_w),
      .dyn_resume_pack_id_o  (wrap_dyn_res_pid_w),
      .dyn_resume_next_pc_o  (wrap_dyn_res_pc_w),
      .dyn_resume_new_sp_o   (wrap_dyn_res_sp_w),
      .dyn_trap_valid_o      (wrap_dyn_trap_v_w),
      .dyn_trap_cause_o      (wrap_dyn_trap_cause_w),
      .linmem_en_i           (guest_active_i && (chim_linmem_lim_i != 64'd0)),
      .linmem_base_i         (chim_linmem_base_i),
      .linmem_limit_i        (chim_linmem_lim_i),
      .linmem_chk_valid_i    (be_i08_chk_v_i),
      .linmem_eff_off_i      (be_i08_eff_i),
      .linmem_static_off33_i ({be_i08_stat_neg_i, be_i08_stat_i}),
      .linmem_access_sz_i    ({1'b0, be_i08_sz_i}),
      .linmem_oob_o          (be_i08_oob_o),
      .linmem_host_addr_o    (be_i08_host_adr_o),
      .out_accept_cnt_i      (accept_cnt_c),
      .out_valid_o           (wrap_out_valid_w),
      .out_avail_cnt_o       (wrap_out_avail_w),
      .out_insn32_o          (wrap_out_insn32_w),
      .out_uop_o             (wrap_out_uop_w),
      .out_pc_o              (wrap_out_pc_w),
      .out_meta_o            (wrap_out_meta_w),
      .out_from_hook_o       (wrap_out_from_hook_w),
      .out_mfirst_o          (wrap_out_mfirst_w),
      .out_mlast_o           (wrap_out_mlast_w),
      .out_uses_ext_reg_o    (wrap_out_ext_reg_w),
      .out_r1_bank_o         (wrap_out_r1_bank_w),
      .out_r2_bank_o         (wrap_out_r2_bank_w),
      .out_rd_bank_o         (wrap_out_rd_bank_w),
      .fp64_blocked_trap_o   (wrap_fp64_blk_w),
      .ext_reg_blocked_trap_o(wrap_ext_reg_blk_w),
      .native_bypass_o       (nano_native_bypass_o),
      .warm_clk_en_o         (nano_warm_clk_en_o),
      .pack_state_o          (nano_pack_state_o),
      .pack_ready_o          (wrap_pack_ready_w),
      .patch_locked_o        (wrap_patch_locked_w),
      .crc_ok_o              (wrap_crc_ok_w),
      .crc32c_live_o         (wrap_crc_live_w),
      .active_pack_id_o      (wrap_act_pid_w),
      .patch_epoch_o         (wrap_patch_epoch_w),
      .uoc_inv_pulse_o       (wrap_uoc_inv_w),
      .tpl_rewritten_fp64_o  (wrap_tpl_rw_fp64_w),
      .tos_head_o            (wrap_tos_head_w),
      .tos_depth_o           (wrap_tos_depth_w),
      .sp_trap_valid_o       (wrap_sp_trap_v_w),
      .sp_trap_cause_o       (wrap_sp_trap_cause_w),
      .pipe_busy_o           (wrap_pipe_busy_w),
      .pmu_uoc_hits_o        (wrap_pmu_uoc_hits_w),
      .pmu_uoc_misses_o      (wrap_pmu_uoc_miss_w),
      .pmu_oob_traps_o       (wrap_pmu_oob_traps_w),
      .pmu_fp64_rewrites_o   (wrap_pmu_fp64_rw_w),
      .pmu_fp64_insns_o      (wrap_pmu_fp64_insns_w)
  );

  // Secondary VMEM 66-bit wrap-safe bounds guard (`I08`)
  assign vmem_chk2_oob_o = vmem_chk2_v_i &&
                           v32_linmem_oob(guest_active_i && (chim_linmem_lim_i != 64'd0),
                                          vmem_chk2_eff_i, {1'b0, vmem_chk2_off_i},
                                          5'd16, chim_linmem_lim_i);

  // =========================================================================
  // 7. Bank-0 Shared Pipeline Emission (with Full 64b Guest Branch Support!)
  // =========================================================================
  // Keep CORE_NPIPE active during GSUB_STREAM, GSUB_DRAIN, and GSUB_TRAP_WAIT
  // (including while draining already-issued uops on irq_take_i so MEM/WB never
  // freeze with np_pipe_empty_i==0; g_can_issue_c halts new issue immediately!)
  assign in_guest_pipe_o  = guest_active_i &&
                            ((g_sub_st_q == GSUB_STREAM) ||
                             (g_sub_st_q == GSUB_DRAIN)  ||
                             (g_sub_st_q == GSUB_TRAP_WAIT)) &&
                            !wdt_exp_i && (!irq_take_i || !np_pipe_empty_i || tos_sf_pair_q || mid_guest_insn_q);
  assign fe_pipe_valid_o  = (g_can_issue_c &&
                             (uoc_emit_fire_c || (wrap_out_valid_w[0] && !out0_need_sub_c && !uoc_raw_hit_c))) ||
                            g_irq_cont_ok_c;
  assign fe_pipe_pc_o     = uoc_emit_fire_c ? g_fetch_pc_q      : wrap_out_pc_w[0];
  assign fe_pipe_insn32_o = uoc_emit_fire_c ? wrap_uoc_insn32_w : wrap_out_insn32_w[0];

  always_comb begin : comb_pipe0_sb
    logic [2:0]   act_cls_v;
    logic [5:0]   act_op_v;
    logic         act_use_imm_v;
    logic         act_is_amo_v;
    logic         act_is_linmem_v;
    logic [31:0]  act_imm32_v;
    logic         act_imm_b32_v;
    logic [63:0]  act_pc_v;
    logic [3:0]   act_glen_v;
    logic [31:0]  act_next_pc32_v;
    logic         act_is_br_v;
    logic         act_is_jal_v;
    logic         act_is_jalr_v;
    logic         act_is_cond_br_v;
    logic         act_is_uoc_jal0_v;
    logic [63:0]  act_tgt64_v;
    logic         act_pred_tkn_v;
    logic         act_alu_imm_ov_v;
    logic         act_mem_imm_ov_v;

    act_cls_v        = uoc_emit_fire_c ? wrap_uoc_uop_w[2:0]   : wrap_out_uop_w[0][2:0];
    act_op_v         = uoc_emit_fire_c ? wrap_uoc_uop_w[8:3]   : wrap_out_uop_w[0][8:3];
    act_use_imm_v    = uoc_emit_fire_c ? wrap_uoc_uop_w[33]    : wrap_out_uop_w[0][33];
    act_is_amo_v     = uoc_emit_fire_c ? wrap_uoc_uop_w[41]    : wrap_out_uop_w[0][41];
    act_is_linmem_v  = uoc_emit_fire_c ? wrap_uoc_uop_w[42]    : wrap_out_uop_w[0][42];
    act_imm32_v      = uoc_emit_fire_c ? wrap_uoc_uop_w[95:64] : wrap_out_uop_w[0][95:64];
    act_imm_b32_v    = uoc_emit_fire_c ? wrap_uoc_uop_w[96]    : wrap_out_uop_w[0][96];
    act_pc_v         = uoc_emit_fire_c ? g_fetch_pc_q          : wrap_out_pc_w[0];
    act_glen_v       = uoc_emit_fire_c ? wrap_uoc_glen_w       : wrap_out_uop_w[0][57:54];
    act_next_pc32_v  = act_pc_v[31:0] + {27'd0, (act_glen_v == 4'd0) ? 5'd16 : {1'b0, act_glen_v}};

    act_is_br_v       = uoc_emit_fire_c ? uoc0_is_br_c : out0_is_br_c;
    act_is_jal_v      = act_is_br_v && (act_op_v == 6'd4);
    act_is_jalr_v     = act_is_br_v && (act_op_v == 6'd5);
    act_is_cond_br_v  = act_is_br_v && !act_is_jal_v && !act_is_jalr_v;
    act_is_uoc_jal0_v = uoc_emit_fire_c && act_is_jal_v && (wrap_uoc_insn32_w[11:7] == 5'd0);
    act_tgt64_v       = reconstruct_br_tgt64(act_pc_v, act_imm32_v, act_imm_b32_v);
    // Opt-A: Static BTFNT (backward conditional branch predicted taken) + direct JAL always taken!
    act_pred_tkn_v    = act_is_jal_v || (act_is_cond_br_v && (act_tgt64_v < act_pc_v));

    act_alu_imm_ov_v = (act_cls_v == V32_CLS_ALU) && act_use_imm_v &&
                       (act_op_v != 6'd57) && (act_op_v != 6'd56) && (act_op_v != 6'd49);
    act_mem_imm_ov_v = ((act_cls_v == V32_CLS_LOAD) || (act_cls_v == V32_CLS_STORE)) &&
                       !act_is_amo_v && (act_is_linmem_v || act_use_imm_v);

    fe_pipe_sb_o               = '0;
    fe_pipe_sb_o.r1_bank       = uoc_emit_fire_c ? wrap_uoc_r1_bank_w : wrap_out_r1_bank_w[0];
    fe_pipe_sb_o.r2_bank       = uoc_emit_fire_c ? wrap_uoc_r2_bank_w : wrap_out_r2_bank_w[0];
    fe_pipe_sb_o.rd_bank       = uoc_emit_fire_c ? wrap_uoc_rd_bank_w : wrap_out_rd_bank_w[0];
    fe_pipe_sb_o.guest_commit  = uoc_emit_fire_c ? 1'b1               : wrap_out_mlast_w[0];
    fe_pipe_sb_o.is_linmem     = act_is_linmem_v;
    fe_pipe_sb_o.g_br_chk      = act_is_br_v && !act_is_uoc_jal0_v;
    fe_pipe_sb_o.g_br_kind     = GBR_CMP;
    fe_pipe_sb_o.g_br_pred_tkn = act_pred_tkn_v && !act_is_uoc_jal0_v;
    fe_pipe_sb_o.g_br_tgt      = act_imm32_v;
    fe_pipe_sb_o.g_br_next_pc  = act_next_pc32_v;
    // For BR COND/JAL: imm_override=0 (u_br_cmp compares rs1 vs rs2!), imm_val carries 64b absolute target!
    // For JALR: imm_override=1, imm_val carries signed 64b offset for rs1 + imm!
    fe_pipe_sb_o.imm_override  = act_is_linmem_v || act_alu_imm_ov_v || act_mem_imm_ov_v || act_is_jalr_v;
    fe_pipe_sb_o.imm_val       = (act_is_br_v && !act_is_jalr_v)
                               ? act_tgt64_v
                               : {{32{act_imm_b32_v}}, act_imm32_v};
    g_br_pred_valid_c          = fe_pipe_valid_o && fe_pipe_ready_i && act_pred_tkn_v;
  end

  // Pipe-1 tied off on Nano v3.2 so every guest uop traverses Pipe-0's 66-bit I08 guard
  assign fe_pipe_p1_valid_o  = 1'b0;
  assign fe_pipe_p1_insn32_o = 32'h0000_0013;

  always_comb begin : comb_pipe1_sb
    fe_pipe_p1_sb_o              = '0;
    fe_pipe_p1_sb_o.r1_bank      = 4'd0;
    fe_pipe_p1_sb_o.r2_bank      = 4'd0;
    fe_pipe_p1_sb_o.rd_bank      = 4'd0;
    fe_pipe_p1_sb_o.guest_commit = 1'b0;
  end

  // Unused legacy tie-offs (0 B software cf_tbl RAM!)
  assign fe_live_nzcv_o          = 4'd0;
  assign fe_bpu_pred_en_o        = 1'b0;
  assign fe_bpu_pred_pc_o        = 64'd0;
  assign fe_bpu_spec_cond_o      = 1'b0;
  assign fe_bpu_spec_tkn_o       = 1'b0;
  assign fe_ras_push_o           = 1'b0;
  assign fe_ras_link_o           = 31'd0;
  assign fe_ras_pop_o            = 1'b0;
  assign fe_ras_restore_o        = 1'b0;
  assign fe_ras_restore_sp_o     = 3'd0;
  assign fe_ras_restore_cnt_o    = 4'd0;
  assign fe_spec_br_tgt_o        = 64'd0;
  assign fe_spec_force_mispred_o = 1'b0;
  assign fe_vmem_req_o           = '0;
  assign fe_vpu_req_o            = '0;
  assign g_vrf_re_o              = 1'b0;
  assign g_vrf_raddr_o           = 5'd0;
  assign g_vrf_we_o              = 1'b0;
  assign g_vrf_waddr_o           = 5'd0;
  assign g_vrf_wdata_o           = 128'd0;
  assign g_vrf_clr_lo16_o        = 1'b0;
  assign g_vrf_clr_mask_o        = 16'd0;
  assign fe_sca0_req_o           = '0;
  assign fe_scad_req_o           = '0;
  assign g_wb_req_o              = 1'b0;
  assign g_wb_we_o               = 1'b0;
  assign g_wb_adr_o              = 64'd0;
  assign g_wb_dat_o              = 64'd0;
  assign g_wb_sel_o              = 8'd0;

  // =========================================================================
  // 8. Registered Precise Trap & Bounded Preemption Handoff
  // =========================================================================
  trap_req_t g_trap_req_q;
  always_ff @(posedge clk_i) begin : ff_v32_trap
    if (rst_i || !guest_active_i || g_trap_req_q.valid) begin
      g_trap_req_q <= '0;
    end else begin
      g_trap_req_q <= '0;
      if (irq_take_i && np_pipe_empty_i && !tos_sf_pair_q && !mid_guest_insn_q && (g_sub_st_q == GSUB_STREAM)) begin
        g_trap_req_q.valid           <= 1'b1;
        g_trap_req_q.epc             <= g_arch_pc_q;
        g_trap_req_q.cause           <= irq_cause_i;
        g_trap_req_q.save_guest_mode <= 1'b1;
      end else if (wdt_exp_i) begin
        g_trap_req_q.valid           <= 1'b1;
        g_trap_req_q.epc             <= g_arch_pc_q;
        g_trap_req_q.cause           <= EXC_CHIM_WDT;
        g_trap_req_q.save_guest_mode <= 1'b1;
        g_trap_req_q.clear_wdt       <= 1'b1;
        g_trap_req_q.set_wdt_seen    <= 1'b1;
        g_trap_req_q.set_last_trap   <= 1'b1;
        g_trap_req_q.last_trap       <= 8'd26;
      end else if (sub_trap_fire_c) begin
        g_trap_req_q.valid           <= 1'b1;
        g_trap_req_q.epc             <= sub_trap_epc_c;
        g_trap_req_q.cause           <= {56'd0, sub_trap_cause_c};
        g_trap_req_q.tval            <= sub_trap_tval_c;
        g_trap_req_q.save_guest_mode <= 1'b1;
        g_trap_req_q.set_last_trap   <= 1'b1;
        g_trap_req_q.last_trap       <= sub_trap_cause_c;
      end else if (wrap_sp_trap_v_w) begin
        g_trap_req_q.valid           <= 1'b1;
        g_trap_req_q.epc             <= g_arch_pc_q;
        g_trap_req_q.cause           <= {56'd0, wrap_sp_trap_cause_w};
        g_trap_req_q.tval            <= g_arch_pc_q;
        g_trap_req_q.save_guest_mode <= 1'b1;
        g_trap_req_q.set_last_trap   <= 1'b1;
        g_trap_req_q.last_trap       <= wrap_sp_trap_cause_w;
      end else if (wrap_fp64_blk_w) begin
        g_trap_req_q.valid           <= 1'b1;
        g_trap_req_q.epc             <= g_arch_pc_q;
        g_trap_req_q.cause           <= {56'd0, V32_FAULT_CAPS_MISMATCH};
        g_trap_req_q.tval            <= g_arch_pc_q;
        g_trap_req_q.save_guest_mode <= 1'b1;
        g_trap_req_q.set_last_trap   <= 1'b1;
        g_trap_req_q.last_trap       <= V32_FAULT_CAPS_MISMATCH;
      end else if (wrap_ext_reg_blk_w) begin
        g_trap_req_q.valid           <= 1'b1;
        g_trap_req_q.epc             <= g_arch_pc_q;
        g_trap_req_q.cause           <= {56'd0, V32_FAULT_UNKNOWN_OP};
        g_trap_req_q.tval            <= g_arch_pc_q;
        g_trap_req_q.save_guest_mode <= 1'b1;
        g_trap_req_q.set_last_trap   <= 1'b1;
        g_trap_req_q.last_trap       <= V32_FAULT_UNKNOWN_OP;
      end else if (ibuf_refill_err_i && g_ibuf_refill_pend_q && !fe_flush_c && !g_ex_squash_i) begin
        g_trap_req_q.valid           <= 1'b1;
        g_trap_req_q.epc             <= g_arch_pc_q;
        g_trap_req_q.cause           <= {60'd0, ibuf_refill_cause_i};
        g_trap_req_q.tval            <= ibuf_refill_tval_i;
        g_trap_req_q.save_guest_mode <= 1'b1;
      end
    end
  end
  assign g_trap_req_o = g_trap_req_q;

  // =========================================================================
  // 9. Exported Control, Dynamic RF/Bailout/Resume, Hook, & Telemetry Ports
  // =========================================================================
  assign g_arch_pc_o            = g_arch_pc_q;
  assign g_retire_cnt_o         = g_retire_cnt_c;
  assign g_vpu_ops_inc_o        = 1'b0;
  assign g_vpu_flags_we_o       = 1'b0;
  assign g_vpu_fflags_o         = 5'd0;
  assign g_vpu_vxsat_o          = 1'b0;
  assign g_linmem_grow_we_o     = 1'b0;
  assign g_linmem_grow_lim_o    = 64'd0;

  assign sram_sleep_en_o        = !nano_warm_clk_en_o;
  assign nano_active_valid_o    = wrap_pack_ready_w;
  assign nano_active_hash_o     = wrap_crc_live_w;
  assign nano_decode_epoch_o    = wrap_patch_epoch_w;
  assign nano_crc32c_live_o     = wrap_crc_live_w;
  assign nano_cfg_wr_cnt_o      = 16'd0;
  assign nano_cstack_depth_o    = 5'd0;
  assign nano_pmu_uoc_hits_o    = wrap_pmu_uoc_hits_w;
  assign nano_pmu_uoc_misses_o  = wrap_pmu_uoc_miss_w;
  assign nano_pmu_cstack_ops_o  = 32'd0;
  assign nano_pmu_oob_traps_o   = wrap_pmu_oob_traps_w;
  assign bsram_uoc_hits_o       = {32'd0, wrap_pmu_uoc_hits_w};
  assign gcstk_ops_o            = 64'd0;

  assign g_osp_o                = {5'd0, wrap_tos_depth_w};
  assign g_gcsp_o               = 8'd0;
  assign g_itbl_len_o           = 16'd0;
  assign g_greg_flags_o         = 4'd0;
  assign g_vsp_o                = 5'd0;
  assign g_cf_valid_o           = 16'd0;

  assign v32_pack_ready_o       = wrap_pack_ready_w;
  assign v32_patch_locked_o     = wrap_patch_locked_w;
  assign v32_crc_ok_o           = wrap_crc_ok_w;
  assign v32_active_pack_id_o   = wrap_act_pid_w;
  assign v32_patch_epoch_o      = wrap_patch_epoch_w;
  assign v32_hook_seq_active_o  = wrap_hook_seq_act_w;
  assign v32_hook_pipe_busy_o   = hk_seq_busy_q || wrap_hook_seq_act_w || hk_skid_v_q;
  assign v32_hook_uop_valid_o   = hk_skid_v_q;
  assign v32_hook_uop_insn32_o  = hk_skid_insn_q;
  assign v32_hook_uop_mlast_o   = hk_skid_mlast_q;
  assign v32_hook_uop_r1_bank_o = hk_skid_r1_bank_q;
  assign v32_hook_uop_r2_bank_o = hk_skid_r2_bank_q;
  assign v32_hook_uop_rd_bank_o = hk_skid_rd_bank_q;
  assign v32_fp64_blocked_o     = wrap_fp64_blk_w;
  assign v32_ext_reg_blocked_o  = wrap_ext_reg_blk_w;

  assign v32_rf_wr_en_o         = v32_rf_wr_en_c;
  assign v32_rf_wr_bank_o       = v32_rf_wr_bank_c;
  assign v32_rf_wr_addr_o       = v32_rf_wr_addr_c;
  assign v32_rf_wr_data_o       = v32_rf_wr_data_c;
  assign v32_bail_fire_o        = v32_bail_fire_c;
  assign v32_bail_target_pc_o   = bail_target_pc_q;
  assign v32_resume_fire_o      = wrap_dyn_res_fire_w;
  assign v32_resume_pack_id_o   = wrap_dyn_res_pid_w;
  assign v32_resume_next_pc_o   = wrap_dyn_res_pc_w;
  assign v32_resume_new_sp_o    = wrap_dyn_res_sp_w;
  assign v32_resume_trap_valid_o = wrap_dyn_trap_v_w;
  assign v32_resume_trap_cause_o = wrap_dyn_trap_cause_w;

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_v32_fe_ok_w = &{1'b0,
      NANO_UOC_ENTRIES, BSRAM_UOC_EN, BSRAM_UOC_ENTRIES,
      OPT1_AGU_EN, OPT2_FILLOPT_EN, OPT3_RESCHED_EN, OPT4_FRAME_EN, OPT5_TRACE_UOC_EN,
      uoc_keep_allow_i,
      chim_cond_pop_op_i, chim_cfg_lock_i, chim_op_byte_sel_i, chim_cfg_op_i, chim_cfg_idx_i,
      chim_linmem_max_i, chim_vloc_mask_i, chim_ret_sentinel_i, chim_code_base_i,
      chim_code_lim_i, chim_cf_base_i, chim_cf_lim_i, chim_code_bounds_wr_i, chim_cstack_flush_i,
      uoc_wr_tap0_pa_i[11:3], uoc_wr_tap1_pa_i[11:3], uoc_wr_tap2_pa_i[11:5],
      host_csr_wr_en_i, host_csr_addr_i, host_csr_wdata_i,
      v32_safepoint_csr_i[63:32], v32_safepoint_csr_i[15:2],
      ibuf_hi_err_lim_i,
      id_wr_nzcv_i, ex_wr_nzcv_i, ex_nzcv_mask_i, ex_nzcv_val_i, mem_mul_nz_i,
      pipe_cap_v_i, pipe_cap_kind_i, pipe_cap_data_i,
      ex_snoop_v_i, ex_snoop_slot_i, ex_snoop_dat_i,
      mem_snoop_v_i, mem_snoop_slot_i, mem_snoop_dat_i,
      mem_p1_snoop_v_i, mem_p1_snoop_slot_i, mem_p1_snoop_dat_i,
      wb_snoop_v_i, wb_snoop_slot_i, wb_snoop_dat_i,
      wb_p1_snoop_v_i, wb_p1_snoop_slot_i, wb_p1_snoop_dat_i,
      rf_wb_snoop_v_i, rf_wb_snoop_slot_i, rf_wb_snoop_dat_i,
      rf_wb_p1_snoop_v_i, rf_wb_p1_snoop_slot_i, rf_wb_p1_snoop_dat_i,
      pipe_tos_busy_mask_i, pipe_stall_ex_i, pipe_stall_mem_i, pipe_ex_defer_i,
      bpu_pred_i, bpu_g_ras_valid_i, bpu_g_ras_top_i, bpu_g_ras_sp_i, bpu_g_ras_cnt_i,
      g_ex_redir_taken_i,
      vpu_req_r_i, vpu_rsp_v_i, vpu_rsp_ill_i, vpu_rsp_fp64_i, vpu_rsp_sca_i,
      vpu_rsp_fflags_i, vpu_rsp_vxsat_i, vrf_init_lo16_i, vrf_rdata_i,
      sca0_rsp_i, sca_lanes_ready_i, scad_ready_i, scad_rsp_i,
      g_wb_gnt_i, g_wb_ack_i, g_wb_err_i, g_wb_err_cause_i, g_wb_dat_i,
      wrap_out_avail_w, wrap_out_uop_w, wrap_uoc_uop_w, wrap_out_meta_w,
      v32_mode_csr_i[7:0], wrap_out_from_hook_w, wrap_out_mfirst_w, wrap_out_ext_reg_w,
      wrap_dyn_bail_cls_w, lat_uop_q, lat_meta_q};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mcu_chimera_fe

`default_nettype wire
`endif // MCU_CHIMERA_FE_SV_
