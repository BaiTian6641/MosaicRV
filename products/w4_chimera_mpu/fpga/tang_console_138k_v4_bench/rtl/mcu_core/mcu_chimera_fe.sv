// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_chimera_fe.sv -- W1.5 Lake Wingra Chimera-Nano v3.2 Unified Frontend
// Adapter (`products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/rtl/mcu_core/`)
// ============================================================================
// Retires the legacy 7,577-line hardcoded decoder, private `ostack_mem[255]`
// BSRAM (`CN-P0-04`), and `2,900`-FF `mcu_bsram_uoc` victim cache (`CN-P0-06`).
// Delegates 100% to `mcu_chimera_v32_nano_wrap` (`PROFILE_NANO = 1`, SKU
// `UOC_KB` in `{0, 4, 8, 16}`, standard Bank-0 `32 x 64b` GPRs, 16-entry
// Post-Silicon Errata & Extension Hook CAM, 4-CSR `32 B` FreeRTOS context,
// `< 8`-cycle restartable `upc[3:0]` XIP preemption, and `FP64_INSNS == 0`!).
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

    // v5.6/v5.7 Physical Write Taps (SMC Coherence)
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

    // Chimera-Nano v3.2 4-CSR Context, Hook CAM, & Privilege Sideband
    input  logic [1:0]                  v32_priv_cur_i        = 2'b11,
    input  logic [7:0]                  v32_asid_i            = 8'd0,
    input  logic [63:0]                 v32_mode_csr_i        = 64'd0,
    input  logic                        v32_ustate_we_i       = 1'b0,
    input  logic [63:0]                 v32_ustate_wdata_i    = 64'd0,
    input  logic [63:0]                 v32_sp_bound_i        = 64'd0,
    input  logic [63:0]                 v32_sp_hi_bound_i     = 64'd0,
    input  logic [63:0]                 v32_vm_ctx_i          = 64'd0,
    input  logic [63:0]                 v32_helper_base_i     = 64'd0,
    input  logic                        v32_helper_base_we_i  = 1'b0,
    input  logic                        v32_ic_fill_we_i      = 1'b0,
    input  logic [63:0]                 v32_ic_fill_data_i    = 64'd0,
    input  logic                        v32_ic_inv_i          = 1'b0,
    input  logic [4:0]                  v32_cfg_op_i          = 5'd0,
    input  logic [10:0]                 v32_cfg_idx_i         = 11'd0,
    input  logic                        v32_trap_ret_i        = 1'b0,
    input  logic                        v32_s0_valid_i        = 1'b0,
    input  logic [31:0]                 v32_s0_insn_i         = 32'd0,
    input  logic [63:0]                 v32_s0_pc_i           = 64'd0,
    input  logic                        v32_hook_uop_ready_i  = 1'b0,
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
    output logic                        v32_hook_uop_valid_o,
    output logic [31:0]                 v32_hook_uop_insn32_o,
    output logic                        v32_hook_uop_mlast_o,
    output logic [3:0]                  v32_hook_uop_r1_bank_o,
    output logic [3:0]                  v32_hook_uop_r2_bank_o,
    output logic [3:0]                  v32_hook_uop_rd_bank_o,
    output logic                        v32_fp64_blocked_o,
    output logic                        v32_ext_reg_blocked_o,

    // IBUF Streaming Interface (from mcu_if_stage)
    input  logic                        ibuf_hit_i,
    input  logic [63:0]                 ibuf_win64_i,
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
  // 1. Streaming Guest Fetch PC & XIP_SBUF Feed (Zero 1-Byte Bus Reads!)
  // =========================================================================
  logic [63:0]      g_fetch_pc_q;
  logic [63:0]      g_arch_pc_q;
  logic             g_ibuf_refill_pend_q;
  logic             wrap_pipe_idle_q;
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
  logic             wrap_hook_preempt_ack_w;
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

  logic smc_tap_any_c;
  assign smc_tap_any_c = uoc_wr_tap0_v_i || uoc_wr_tap1_v_i || uoc_wr_tap2_v_i;

  logic fe_flush_c;
  assign fe_flush_c = fence_i_flush_i || chim_guest_flush_i || fe_pipe_abort_i ||
                      g_ex_redir_i || wrap_uoc_inv_w || (smc_tap_any_c && !uoc_keep_allow_i);

  // Gate Nano SKU UOC lookup strictly when the UOC uop will be consumed directly
  // onto Pipe-0 (idle XIP_SBUF/D2/elastic-Q, Pipe-0 ready) so zero UOC hits are
  // discarded and u_microstate ToS never advances without emitting the uop!
  logic uoc_lk_fire_c;
  logic uoc_emit_fire_c;
  assign uoc_lk_fire_c   = guest_active_i && !fe_flush_c && (UOC_KB > 0) &&
                           fe_pipe_ready_i && wrap_pipe_idle_q &&
                           (wrap_xip_bytes_w == 5'd0) && !irq_take_i && !wdt_exp_i;
  assign uoc_emit_fire_c = uoc_lk_fire_c && wrap_uoc_hit_w &&
                           !wrap_uoc_fp64_blk_w && !wrap_uoc_ext_blk_w;

  logic xip_fill_fire_c;
  assign xip_fill_fire_c = guest_active_i && ibuf_hit_i && wrap_xip_ready_w &&
                           !fe_flush_c && !irq_take_i && !wdt_exp_i &&
                           !uoc_emit_fire_c && (wrap_xip_bytes_w <= 5'd16);

  always_ff @(posedge clk_i) begin : ff_v32_fetch_pc
    if (rst_i) begin
      g_fetch_pc_q         <= 64'd0;
      g_arch_pc_q          <= 64'd0;
      g_ibuf_refill_pend_q <= 1'b0;
      wrap_pipe_idle_q     <= 1'b1;
    end else begin
      wrap_pipe_idle_q <= !wrap_pipe_busy_w && (wrap_xip_bytes_w == 5'd0) && !xip_fill_fire_c;
      if (guest_enter_i) begin
        g_fetch_pc_q         <= enter_pc_i;
        g_arch_pc_q          <= enter_pc_i;
        g_ibuf_refill_pend_q <= 1'b0;
      end else if (g_ex_redir_i) begin
        g_fetch_pc_q         <= g_ex_redir_tgt_i;
        g_arch_pc_q          <= g_ex_redir_tgt_i;
        g_ibuf_refill_pend_q <= 1'b0;
      end else if (uoc_emit_fire_c) begin
        // 4'd0 encodes 16-byte fixed-slot instructions on valid Nano UOC hits
        g_fetch_pc_q         <= g_fetch_pc_q + ((wrap_uoc_glen_w == 4'd0) ? 64'd16 : {60'd0, wrap_uoc_glen_w});
        g_arch_pc_q          <= g_fetch_pc_q;
        g_ibuf_refill_pend_q <= 1'b0;
      end else if (xip_fill_fire_c) begin
        g_fetch_pc_q         <= g_fetch_pc_q + 64'd8;
        g_ibuf_refill_pend_q <= 1'b0;
      end else if (guest_active_i && !ibuf_hit_i && !g_ibuf_refill_pend_q && !irq_take_i) begin
        g_ibuf_refill_pend_q <= 1'b1;
      end else if (ibuf_refill_done_i || ibuf_refill_err_i || fe_flush_c || irq_take_i) begin
        g_ibuf_refill_pend_q <= 1'b0;
      end
      if (wrap_out_valid_w[0] && fe_pipe_ready_i && !uoc_emit_fire_c) begin
        g_arch_pc_q <= wrap_out_pc_w[0];
      end
    end
  end

  assign g_lookup_pc_o         = g_fetch_pc_q;
  assign g_ibuf_refill_start_o = guest_active_i && !ibuf_hit_i && !g_ibuf_refill_pend_q &&
                                 !uoc_emit_fire_c && !irq_take_i && !wdt_exp_i;
  assign g_ibuf_hi_oob_o       = 1'b0;

  // =========================================================================
  // 2. Unified Chimera-Nano v3.2 Wrapper Instance (`PROFILE_NANO = 1`)
  // =========================================================================
  // Merge full 64b v32_mode_csr_i with active chim_mode_key_i
  assign wrap_mode_eff_c = {v32_mode_csr_i[63:8], chim_mode_key_i};

  // 1-entry registered native hook uop prefetch skid (breaks elastic_q -> decoder comb path!)
  logic        hk_skid_v_q;
  logic [31:0] hk_skid_insn_q;
  logic        hk_skid_mlast_q;
  logic [3:0]  hk_skid_r1_bank_q;
  logic [3:0]  hk_skid_r2_bank_q;
  logic [3:0]  hk_skid_rd_bank_q;

  // Single-wide Pipe-0 issue guarantees zero Pipe-1 I08 is_linmem bypass and zero
  // combinational loop into elastic_q accept_cnt_i (0 UNOPTFLAT)!
  logic [0:0] accept_cnt_c;
  assign accept_cnt_c = guest_active_i
                      ? (fe_pipe_ready_i && !uoc_emit_fire_c)
                      : !hk_skid_v_q;

  always_ff @(posedge clk_i) begin : ff_hk_skid
    if (rst_i || guest_active_i || fe_flush_c) begin
      hk_skid_v_q       <= 1'b0;
      hk_skid_insn_q    <= 32'h0000_0013;
      hk_skid_mlast_q   <= 1'b0;
      hk_skid_r1_bank_q <= 4'd0;
      hk_skid_r2_bank_q <= 4'd0;
      hk_skid_rd_bank_q <= 4'd0;
    end else if (hk_skid_v_q) begin
      if (v32_hook_uop_ready_i) begin
        hk_skid_v_q <= 1'b0;
      end
    end else if (wrap_out_valid_w[0] && wrap_out_from_hook_w[0]) begin
      hk_skid_v_q       <= 1'b1;
      hk_skid_insn_q    <= wrap_out_insn32_w[0];
      hk_skid_mlast_q   <= wrap_out_mlast_w[0];
      hk_skid_r1_bank_q <= wrap_out_r1_bank_w[0];
      hk_skid_r2_bank_q <= wrap_out_r2_bank_w[0];
      hk_skid_rd_bank_q <= wrap_out_rd_bank_w[0];
    end
  end

  logic [31:0] wrap_crc_live_w;
  logic [7:0]  wrap_patch_epoch_w;
  logic        wrap_patch_locked_w;
  logic        wrap_crc_ok_w;

  /* verilator lint_off UNUSEDSIGNAL */
  logic        wrap_cfg_ready_w, wrap_cfg_rej_w, wrap_xcmd_ready_w;
  logic [1:0]  wrap_s0_act_w, wrap_s0_epriv_w, wrap_s0_mpriv_w;
  logic        wrap_s0_sup_d3_w, wrap_hk_base_wb_w, wrap_sp_pend_w;
  logic [3:0]  wrap_hk_upc_w, wrap_irq_lat_w;
  logic        wrap_tpl_rw_fp64_w;
  logic [11:0] wrap_uoc_hdr_w;
  logic [7:0]  wrap_act_pid_w, wrap_dyn_res_pid_w, wrap_dyn_trap_cause_w;
  logic [2:0]  wrap_tos_head_w;
  logic        wrap_dyn_rsp_v_w, wrap_dyn_rd_we_w, wrap_dyn_ic_hit_w;
  logic        wrap_dyn_bail_fire_w, wrap_dyn_res_fire_w, wrap_dyn_trap_v_w;
  logic [6:0]  wrap_dyn_bail_cls_w;
  logic [63:0] wrap_dyn_rd_val_w, wrap_dyn_ic_adr_w, wrap_dyn_bail_pc_w;
  logic [63:0] wrap_dyn_a0_w, wrap_dyn_a1_w, wrap_dyn_a2_w, wrap_dyn_a3_w;
  logic [63:0] wrap_dyn_res_pc_w, wrap_dyn_res_sp_w;
  logic [0:0]  wrap_out_ext_reg_w;
  logic [31:0] wrap_pmu_fp64_rw_w, wrap_pmu_fp64_insns_w;
  /* verilator lint_on UNUSEDSIGNAL */

  mcu_chimera_v32_nano_wrap #(
      .UOC_KB   (UOC_KB),
      .OUT_W    (1),
      .IC_EN_HW (1'b1),
      .ICG_EN   (ICG_EN)
  ) u_v32_nano_wrap (
      .clk_i                 (clk_i),
      .rst_i                 (rst_i),
      .dft_scan_en_i         (dft_scan_en_i),
      .flush_i               (fe_flush_c),
      .smc_inv_valid_i       (smc_tap_any_c),
      .priv_cur_i            (v32_priv_cur_i),
      .asid_i                (v32_asid_i),
      .csr_chim_mode_i       (wrap_mode_eff_c),
      .csr_sp_lo_bound_i     (v32_sp_bound_i),
      .csr_sp_hi_bound_i     (v32_sp_hi_bound_i),
      .csr_vm_ctx_i          (v32_vm_ctx_i),
      .csr_helper_base_i     (v32_helper_base_i),
      .csr_helper_base_we_i  (v32_helper_base_we_i),
      .csr_ustate_we_i       (v32_ustate_we_i),
      .csr_ustate_wdata_i    (v32_ustate_wdata_i),
      .csr_ustate_o          (v32_ustate_o),
      .csr_ic_fill_we_i      (v32_ic_fill_we_i),
      .csr_ic_fill_data_i    (v32_ic_fill_data_i),
      .csr_ic_inv_i          (v32_ic_inv_i),
      .guest_sp_val_i        (64'd0),
      .guest_sp_sync_we_i    (1'b0),
      .macro_inflight_i      (!np_pipe_empty_i),
      .cfg_valid_i           (chim_cfg_v_i),
      .cfg_op_i              (v32_cfg_op_i),
      .cfg_idx_i             (v32_cfg_idx_i),
      .cfg_data_i            (chim_cfg_data_i),
      .cfg_ready_o           (wrap_cfg_ready_w),
      .cfg_reject_o          (wrap_cfg_rej_w),
      .xcmd_valid_i          (chim_xcmd_v_i),
      .xcmd_op_i             (chim_xcmd_op_i),
      .xcmd_arg_i            (chim_xcmd_arg_i),
      .xcmd_ready_o          (wrap_xcmd_ready_w),
      .xcmd_ok_o             (nano_xcmd_ok_o),
      .xcmd_reject_o         (nano_xcmd_reject_o),
      .xcmd_fault_code_o     (nano_xcmd_fault_o),
      .s0_valid_i            (v32_s0_valid_i),
      .s0_insn_i             (v32_s0_insn_i),
      .s0_pc_i               (v32_s0_pc_i),
      .s0_priv_i             (v32_priv_cur_i),
      .s0_hook_hit_o         (v32_s0_hook_hit_o),
      .s0_hook_action_o      (wrap_s0_act_w),
      .s0_suppress_d3_o      (wrap_s0_sup_d3_w),
      .s0_exec_priv_o        (wrap_s0_epriv_w),
      .s0_milli_trap_o       (v32_s0_milli_trap_o),
      .s0_milli_pc_o         (v32_s0_milli_pc_o),
      .s0_milli_priv_o       (wrap_s0_mpriv_w),
      .hook_seq_active_o     (wrap_hook_seq_act_w),
      .hook_seq_upc_o        (wrap_hk_upc_w),
      .hook_seq_preempt_ack_o(wrap_hook_preempt_ack_w),
      .hook_seq_base_wb_en_o (wrap_hk_base_wb_w),
      .irq_pend_i            (irq_take_i || wdt_exp_i),
      .fault_pend_i          (fe_pipe_abort_i || ibuf_refill_err_i),
      .trap_ret_i            (v32_trap_ret_i),
      .gc_safepoint_req_i    (1'b0),
      .wdt_quota_en_i        (1'b0),
      .wdt_reload_we_i       (1'b0),
      .wdt_reload_val_i      (16'd0),
      .safepoint_pend_o      (wrap_sp_pend_w),
      .safepoint_fire_o      (wrap_safepoint_fire_w),
      .irq_preempt_lat_o     (wrap_irq_lat_w),
      .xip_fill_valid_i      (xip_fill_fire_c),
      .xip_fill_pc_i         (g_fetch_pc_q),
      .xip_fill_data_i       (ibuf_win64_i),
      .xip_fill_pmp_x_ok_i   (!ibuf_refill_err_i && !ibuf_hi_err_i),
      .xip_fill_ready_o      (wrap_xip_ready_w),
      .xip_sbuf_bytes_o      (wrap_xip_bytes_w),
      .uoc_lk_valid_i        (uoc_lk_fire_c),
      .uoc_lk_pc_i           (g_fetch_pc_q),
      .uoc_lk_pmp_x_i        (!ibuf_refill_err_i),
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
      .dyn_req_valid_i       (1'b0),
      .dyn_req_op_i          (6'd0),
      .dyn_req_subop_i       (2'd0),
      .dyn_req_tag_cfg_i     (2'd0),
      .dyn_req_bail_cls_i    (7'd0),
      .dyn_req_gpc_i         (g_arch_pc_q),
      .dyn_req_imm_i         (64'd0),
      .dyn_req_rs1_i         (64'd0),
      .dyn_req_rs2_i         (64'd0),
      .dyn_req_ic_atom_i     (16'd0),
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
  // 3. Bank-0 Shared Pipeline Emission & Precise Trap / Preemption Bridge
  // =========================================================================
  assign in_guest_pipe_o    = guest_active_i && !irq_take_i && !wdt_exp_i;
  assign fe_pipe_valid_o    = guest_active_i && (uoc_emit_fire_c || wrap_out_valid_w[0]) &&
                              !irq_take_i && !wdt_exp_i;
  assign fe_pipe_pc_o       = uoc_emit_fire_c ? g_fetch_pc_q      : wrap_out_pc_w[0];
  assign fe_pipe_insn32_o   = uoc_emit_fire_c ? wrap_uoc_insn32_w : wrap_out_insn32_w[0];

  always_comb begin : comb_pipe0_sb
    logic [2:0]   act_cls_v;
    logic [5:0]   act_op_v;
    logic         act_use_imm_v;
    logic         act_is_amo_v;
    logic         act_is_linmem_v;
    logic [31:0]  act_imm32_v;
    logic         act_imm_b32_v;
    logic         act_alu_imm_ov_v;
    logic         act_mem_imm_ov_v;
    act_cls_v        = uoc_emit_fire_c ? wrap_uoc_uop_w[2:0]   : wrap_out_uop_w[0][2:0];
    act_op_v         = uoc_emit_fire_c ? wrap_uoc_uop_w[8:3]   : wrap_out_uop_w[0][8:3];
    act_use_imm_v    = uoc_emit_fire_c ? wrap_uoc_uop_w[33]    : wrap_out_uop_w[0][33];
    act_is_amo_v     = uoc_emit_fire_c ? wrap_uoc_uop_w[41]    : wrap_out_uop_w[0][41];
    act_is_linmem_v  = uoc_emit_fire_c ? wrap_uoc_uop_w[42]    : wrap_out_uop_w[0][42];
    act_imm32_v      = uoc_emit_fire_c ? wrap_uoc_uop_w[95:64] : wrap_out_uop_w[0][95:64];
    act_imm_b32_v    = uoc_emit_fire_c ? wrap_uoc_uop_w[96]    : wrap_out_uop_w[0][96];
    // Deliver full 33-bit signed/unsigned uop immediates into EX for ALU-immediate
    // uops (excluding LUI/AUIPC/ZERO whose exact immediates live in insn32) and
    // non-AMO LOAD/STORE uops (both I08 linear-memory and direct 16b/32b offsets).
    act_alu_imm_ov_v = (act_cls_v == V32_CLS_ALU) && act_use_imm_v &&
                       (act_op_v != 6'd57) && (act_op_v != 6'd56) && (act_op_v != 6'd49);
    act_mem_imm_ov_v = ((act_cls_v == V32_CLS_LOAD) || (act_cls_v == V32_CLS_STORE)) &&
                       !act_is_amo_v && (act_is_linmem_v || act_use_imm_v);

    fe_pipe_sb_o               = '0;
    // Standard Bank 0 GPRs (0 multi-bank BSRAM RF; e8/e9 micro-scratch on Bank 1)
    fe_pipe_sb_o.r1_bank       = uoc_emit_fire_c ? wrap_uoc_r1_bank_w : wrap_out_r1_bank_w[0];
    fe_pipe_sb_o.r2_bank       = uoc_emit_fire_c ? wrap_uoc_r2_bank_w : wrap_out_r2_bank_w[0];
    fe_pipe_sb_o.rd_bank       = uoc_emit_fire_c ? wrap_uoc_rd_bank_w : wrap_out_rd_bank_w[0];
    fe_pipe_sb_o.guest_commit  = uoc_emit_fire_c ? 1'b1               : wrap_out_mlast_w[0];
    fe_pipe_sb_o.is_linmem     = act_is_linmem_v;
    fe_pipe_sb_o.imm_override  = act_is_linmem_v || act_alu_imm_ov_v || act_mem_imm_ov_v;
    // act_imm_b32_v == eff_imm64[32]: zero-extends unsigned u32 (0) and sign-extends negative offsets (1)
    fe_pipe_sb_o.imm_val       = {{32{act_imm_b32_v}}, act_imm32_v};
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

  // Slow FSM / VPU / Aux Wishbone tie-offs (0 B software cf_tbl RAM!)
  assign fe_uop_valid_o          = 1'b0;
  assign fe_uop_insn32_o         = 32'h0000_0013;
  assign fe_uop_sb_o             = '0;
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

  // Registered Precise Trap & Bounded Preemption Handoff (severs MMU/LSU -> CSR comb loop!)
  trap_req_t g_trap_req_q;
  always_ff @(posedge clk_i) begin : ff_v32_trap
    if (rst_i || !guest_active_i || g_trap_req_q.valid) begin
      g_trap_req_q <= '0;
    end else begin
      g_trap_req_q <= '0;
      if (irq_take_i && (np_pipe_empty_i || wrap_hook_preempt_ack_w || wrap_safepoint_fire_w)) begin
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
      end else if (ibuf_refill_err_i) begin
        g_trap_req_q.valid           <= 1'b1;
        g_trap_req_q.epc             <= g_arch_pc_q;
        g_trap_req_q.cause           <= {60'd0, ibuf_refill_cause_i};
        g_trap_req_q.tval            <= ibuf_refill_tval_i;
        g_trap_req_q.save_guest_mode <= 1'b1;
      end
    end
  end
  assign g_trap_req_o = g_trap_req_q;

  assign g_arch_pc_o           = g_arch_pc_q;
  assign g_retire_cnt_o        = 3'd0;
  assign g_vpu_ops_inc_o       = 1'b0;
  assign g_vpu_flags_we_o      = 1'b0;
  assign g_vpu_fflags_o        = 5'd0;
  assign g_vpu_vxsat_o         = 1'b0;
  assign g_linmem_grow_we_o    = 1'b0;
  assign g_linmem_grow_lim_o   = 64'd0;

  assign sram_sleep_en_o       = !nano_warm_clk_en_o;
  assign nano_active_valid_o   = wrap_pack_ready_w;
  assign nano_active_hash_o    = wrap_crc_live_w;
  assign nano_decode_epoch_o   = wrap_patch_epoch_w;
  assign nano_crc32c_live_o    = wrap_crc_live_w;
  assign nano_cfg_wr_cnt_o     = 16'd0;
  assign nano_cstack_depth_o   = 5'd0;
  assign nano_pmu_uoc_hits_o   = wrap_pmu_uoc_hits_w;
  assign nano_pmu_uoc_misses_o = wrap_pmu_uoc_miss_w;
  assign nano_pmu_cstack_ops_o = 32'd0;
  assign nano_pmu_oob_traps_o  = wrap_pmu_oob_traps_w;
  assign bsram_uoc_hits_o      = {32'd0, wrap_pmu_uoc_hits_w};
  assign gcstk_ops_o           = 64'd0;

  assign g_osp_o               = {5'd0, wrap_tos_depth_w};
  assign g_gcsp_o              = 8'd0;
  assign g_itbl_len_o          = 16'd0;
  assign g_greg_flags_o        = 4'd0;
  assign g_vsp_o               = 5'd0;
  assign g_cf_valid_o          = 16'd0;

  assign v32_pack_ready_o      = wrap_pack_ready_w;
  assign v32_patch_locked_o    = wrap_patch_locked_w;
  assign v32_crc_ok_o          = wrap_crc_ok_w;
  assign v32_active_pack_id_o  = wrap_act_pid_w;
  assign v32_patch_epoch_o     = wrap_patch_epoch_w;
  assign v32_hook_seq_active_o = wrap_hook_seq_act_w;
  assign v32_hook_uop_valid_o   = hk_skid_v_q;
  assign v32_hook_uop_insn32_o  = hk_skid_insn_q;
  assign v32_hook_uop_mlast_o   = hk_skid_mlast_q;
  assign v32_hook_uop_r1_bank_o = hk_skid_r1_bank_q;
  assign v32_hook_uop_r2_bank_o = hk_skid_r2_bank_q;
  assign v32_hook_uop_rd_bank_o = hk_skid_rd_bank_q;
  assign v32_fp64_blocked_o     = wrap_fp64_blk_w;
  assign v32_ext_reg_blocked_o  = wrap_ext_reg_blk_w;

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_v32_fe_ok_w = &{1'b0,
      NANO_UOC_ENTRIES, BSRAM_UOC_EN, BSRAM_UOC_ENTRIES,
      OPT1_AGU_EN, OPT2_FILLOPT_EN, OPT3_RESCHED_EN, OPT4_FRAME_EN, OPT5_TRACE_UOC_EN,
      chim_cond_pop_op_i, chim_cfg_lock_i, chim_op_byte_sel_i, chim_cfg_op_i, chim_cfg_idx_i,
      chim_linmem_max_i, chim_vloc_mask_i, chim_ret_sentinel_i, chim_code_base_i,
      chim_code_lim_i, chim_cf_base_i, chim_cf_lim_i, chim_code_bounds_wr_i, chim_cstack_flush_i,
      uoc_wr_tap0_pa_i, uoc_wr_tap1_pa_i, uoc_wr_tap2_pa_i,
      host_csr_wr_en_i, host_csr_addr_i, host_csr_wdata_i,
      ibuf_hi_err_lim_i, ibuf_hi_err_cause_i, ibuf_hi_err_tval_i,
      backend_done_i, backend_res_i, backend_err_i,
      id_wr_nzcv_i, ex_wr_nzcv_i, ex_nzcv_mask_i, ex_nzcv_val_i, mem_mul_nz_i,
      pipe_cap_v_i, pipe_cap_kind_i, pipe_cap_data_i,
      ex_snoop_v_i, ex_snoop_slot_i, ex_snoop_dat_i,
      mem_snoop_v_i, mem_snoop_slot_i, mem_snoop_dat_i,
      mem_p1_snoop_v_i, mem_p1_snoop_slot_i, mem_p1_snoop_dat_i,
      wb_snoop_v_i, wb_snoop_slot_i, wb_snoop_dat_i,
      wb_p1_snoop_v_i, wb_p1_snoop_slot_i, wb_p1_snoop_dat_i,
      rf_wb_snoop_v_i, rf_wb_snoop_slot_i, rf_wb_snoop_dat_i,
      rf_wb_p1_snoop_v_i, rf_wb_p1_snoop_slot_i, rf_wb_p1_snoop_dat_i,
      pipe_tos_busy_mask_i, pipe_stall_ex_i, pipe_stall_mem_i, pipe_ex_defer_i, g_ex_squash_i,
      bpu_pred_i, bpu_g_ras_valid_i, bpu_g_ras_top_i, bpu_g_ras_sp_i, bpu_g_ras_cnt_i,
      g_ex_br_ok_i, g_ex_redir_taken_i,
      vpu_req_r_i, vpu_rsp_v_i, vpu_rsp_ill_i, vpu_rsp_fp64_i, vpu_rsp_sca_i,
      vpu_rsp_fflags_i, vpu_rsp_vxsat_i, vrf_init_lo16_i, vrf_rdata_i,
      sca0_rsp_i, sca_lanes_ready_i, scad_ready_i, scad_rsp_i,
      g_wb_gnt_i, g_wb_ack_i, g_wb_err_i, g_wb_err_cause_i, g_wb_dat_i,
      wrap_out_avail_w, wrap_out_uop_w, wrap_uoc_uop_w, wrap_out_meta_w,
      v32_mode_csr_i[7:0], wrap_out_from_hook_w, wrap_out_mfirst_w, wrap_out_ext_reg_w};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mcu_chimera_fe

`default_nettype wire
`endif // MCU_CHIMERA_FE_SV_
