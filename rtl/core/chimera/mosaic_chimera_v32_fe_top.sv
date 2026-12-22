// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Chimera v3.2 -- Unified Parameterized Frontend Top
// (`rtl/core/chimera/mosaic_chimera_v32_fe_top.sv`)
// ============================================================================
// Single R01 == 0 RTL top serving BOTH:
//   - Profile A (`PROFILE_NANO = 1`): Embedded RTOS/IoT MCU (`1W/1.5W/2W`,
//     24B `XIP_SBUF`, `K=4` ToS in `x28..31`, 16-ent Hook CAM, 32-ent Tier-1
//     CAM, 512x64 `TPL_SRAM`, 16-ent Micro-IC, SKU `0/4/8/16 KiB` UOC with
//     `0` Victim-Cache FFs, `< 8`-cycle restartable `upc[3:0]` preemption,
//     `FP64_INSNS == 0` enforced via `SOFT_FP64_BAILOUT` rewrite).
//   - Profile B (`PROFILE_NANO = 0`): High-Performance MPU / 8W Pod (`4W II=1`,
//     64B `bndry_predec_v32`, `K=8` ToS in `x24..31`, 32-ent Hook CAM, 64-ent
//     Tier-1 CAM, 2048x64 `TPL_SRAM`, 64-ent Micro-IC, shared `D3` macro-fuser
//     with Hook & branch-target barriers, elastic output queue `OUT_W=4/8`).
//
// Connects all v3.2 frontend + programmable microcode subsystems:
//   1. `u_patch_ctrl`   : `mosaic_chimera_ucode_patch_ctrl_v32`
//   2. `u_hook_cam`     : `mosaic_slot0_hook_cam_v32`
//   3. `u_bndry_predec` : `mosaic_chimera_bndry_predec_v32`
//   4. `u_d0_slicer`    : `mosaic_chimera_d0_slicer_v32`
//   5. `u_d1_d2`        : `mosaic_chimera_d1_d2_pipe_v32`
//   6. `u_microstate`   : `mosaic_chimera_microstate_v32`
//   7. `u_dyn_engine`   : `mosaic_chimera_dyn_engine_v32`
//   8. `u_d3_fuser`     : `mosaic_chimera_d3_fuser` (Omni, gated by hook/br_tgt barriers)
//   9. `u_elastic_q`    : `mosaic_chimera_elastic_q_v32` (`OUT_CNT_W=$clog2(OUT_W+1)`)
//  10. Optional SKU-parameterized Nano UOC (`NANO_UOC_KB` in {0, 4, 8, 16})
//
// Strictly R01 == 0, zero `$dlatch`, zero `$div/$mod`, Verilator `-Wall` and
// `slang --std 1800-2017 -Werror` clean.
// ============================================================================

`ifndef MOSAIC_CHIMERA_V32_FE_TOP_SV_
`define MOSAIC_CHIMERA_V32_FE_TOP_SV_

`resetall
`default_nettype none

module mosaic_chimera_v32_fe_top
  import mosaic_chimera_v32_pkg::*;
#(
    parameter bit          PROFILE_NANO = 1'b0,
    parameter int unsigned LANES        = PROFILE_NANO ? 1 : 4,
    parameter int unsigned OUT_W        = PROFILE_NANO ? 2 : 4, // 1/2 Nano; 4 Omni; 8 Pod
    parameter int unsigned Q_DEPTH      = (OUT_W >= 8) ? 16 : (PROFILE_NANO ? 4 : 8),
    parameter int unsigned BNDRY_LINES  = PROFILE_NANO ? 0 : 1024,
    parameter int unsigned LUT_MAPS     = PROFILE_NANO ? 2 : 4,
    parameter int unsigned CAM_ENTRIES  = PROFILE_NANO ? 32 : 64,
    parameter int unsigned TPL_DEPTH    = PROFILE_NANO ? 512 : 2048,
    parameter int unsigned HOOK_ENTRIES = PROFILE_NANO ? 16 : 32,
    parameter int unsigned K_TOS        = PROFILE_NANO ? 4 : 8,
    parameter int unsigned IC_ENTRIES   = PROFILE_NANO ? 16 : 64,
    parameter int unsigned IC_WAYS      = PROFILE_NANO ? 2 : 4,
    parameter bit          IC_EN_HW     = 1'b1,
    parameter int unsigned NANO_UOC_KB  = 0, // 0, 4, 8, or 16 KiB on Profile A Nano
    parameter logic [31:0] HW_CAP_MASK  = PROFILE_NANO ? V32_CAP_MASK_NANO : V32_CAP_MASK_OMNI,
    localparam int unsigned OUT_CNT_W   = $clog2(OUT_W + 1),
    localparam int unsigned LINE_IDX_W  = (BNDRY_LINES <= 1) ? 1 : $clog2(BNDRY_LINES),
    localparam int unsigned HOOK_IDX_W  = (HOOK_ENTRIES <= 1) ? 1 : $clog2(HOOK_ENTRIES),
    localparam int unsigned TPL_ADDR_W  = (TPL_DEPTH <= 1) ? 1 : $clog2(TPL_DEPTH)
) (
    input  logic                            clk_i,
    input  logic                            rst_n_i,
    input  logic                            flush_i,

    // --------------------------------------------------- 1. Context & CSR State
    input  logic [1:0]                      priv_cur_i            = V32_PRIV_M,
    input  logic [7:0]                      asid_i                = 8'd0,
    input  logic [7:0]                      vmid_i                = 8'd0,
    input  logic [63:0]                     csr_chim_mode_i       = 64'd0,
    input  logic [63:0]                     csr_sp_lo_bound_i     = 64'd0,
    input  logic [63:0]                     csr_sp_hi_bound_i     = 64'd0,
    input  logic [63:0]                     csr_vm_ctx_i          = 64'd0,
    input  logic [63:0]                     csr_helper_base_i     = 64'd0,
    input  logic                            csr_helper_base_we_i  = 1'b0,
    input  logic                            csr_ustate_we_i       = 1'b0,
    input  logic [63:0]                     csr_ustate_wdata_i    = 64'd0,
    output logic [63:0]                     csr_ustate_o,
    input  logic                            csr_ic_fill_we_i      = 1'b0,
    input  logic [63:0]                     csr_ic_fill_data_i    = 64'd0,
    input  logic                            csr_ic_inv_i          = 1'b0,
    input  logic [63:0]                     guest_sp_val_i        = 64'd0,
    input  logic                            guest_sp_sync_we_i    = 1'b0,
    input  logic                            d3_fuse_en_i          = 1'b1,
    // P0-TOP-6(b): O(1) Microstate ToS/pred checkpoint save/restore for speculative EX rollback
    input  logic                            ckpt_save_i           = 1'b0,
    input  logic [1:0]                      ckpt_save_id_i        = 2'd0,
    input  logic                            ckpt_restore_i        = 1'b0,
    input  logic [1:0]                      ckpt_restore_id_i     = 2'd0,

    // ------------------------------- 2. M-Mode Pack v3.2 & Errata Patch Loader
    input  logic                            macro_inflight_i      = 1'b0,
    input  logic                            cfg_valid_i           = 1'b0,
    input  logic [4:0]                      cfg_op_i              = 5'd0,
    input  logic [10:0]                     cfg_idx_i             = 11'd0,
    input  logic [63:0]                     cfg_data_i            = 64'd0,
    output logic                            cfg_ready_o,
    output logic                            cfg_reject_o,
    input  logic                            xcmd_valid_i          = 1'b0,
    input  logic [2:0]                      xcmd_op_i             = 3'd0,
    input  logic [63:0]                     xcmd_arg_i            = 64'd0,
    output logic                            xcmd_ready_o,
    output logic                            xcmd_ok_o,
    output logic                            xcmd_reject_o,
    output logic [7:0]                      xcmd_fault_code_o,

    // Lifecycle, Security & Coherence Observability
    output logic [2:0]                      pack_state_o,
    output logic                            pack_ready_o,
    output logic                            patch_locked_o,
    output logic                            crc_ok_o,
    output logic [31:0]                     crc32c_live_o,
    output logic [7:0]                      active_pack_id_o,
    output logic [7:0]                      patch_epoch_o,
    output logic                            uoc_inv_pulse_o,
    output logic                            tpl_rewritten_fp64_o,

    // ----------------------------------------- 3. Track A: Native Slot-0 + Hook
    input  logic [LANES-1:0]                s0_valid_i            = '0,
    input  logic [LANES-1:0][31:0]          s0_insn_i             = '0,
    input  logic [LANES-1:0][63:0]          s0_pc_i               = '0,
    input  logic [1:0]                      s0_priv_i             = V32_PRIV_U,
    output logic [LANES-1:0]                s0_hook_hit_o,
    output logic [LANES-1:0][1:0]           s0_hook_action_o,
    output logic [LANES-1:0]                s0_suppress_d3_o,
    output logic [LANES-1:0][1:0]           s0_exec_priv_o,
    output logic                            s0_milli_trap_o,
    output logic [63:0]                     s0_milli_pc_o,
    output logic [1:0]                      s0_milli_priv_o,
    output logic                            hook_seq_active_o,
    output logic [3:0]                      hook_seq_upc_o,
    output logic                            hook_seq_preempt_ack_o,
    output logic                            hook_seq_base_wb_en_o,

    // ------------------------------- 4. Interrupt / Fault / Safepoint / Resume
    input  logic                            irq_pend_i            = 1'b0,
    input  logic                            fault_pend_i          = 1'b0,
    input  logic                            trap_ret_i            = 1'b0,
    input  logic                            gc_safepoint_req_i    = 1'b0,
    input  logic                            wdt_quota_en_i        = 1'b0,
    input  logic                            wdt_reload_we_i       = 1'b0,
    input  logic [15:0]                     wdt_reload_val_i      = 16'd0,
    output logic                            safepoint_pend_o,
    output logic                            safepoint_fire_o,

    // ---------------------------- 5. Track B: Fetch (Omni 64B & Nano XIP_SBUF)
    input  logic                            bp_refill_valid_i     = 1'b0,
    input  logic [1:0]                      bp_refill_beat_i      = 2'd0,
    input  logic [LINE_IDX_W-1:0]           bp_refill_line_idx_i  = '0,
    input  logic [127:0]                    bp_refill_data_i      = 128'd0,
    input  logic                            bp_smc_inv_valid_i    = 1'b0,
    input  logic [LINE_IDX_W-1:0]           bp_smc_inv_line_idx_i = '0,
    input  logic                            bp_br_tgt_mark_v_i    = 1'b0,
    input  logic [LINE_IDX_W-1:0]           bp_br_tgt_mark_line_i = '0,
    input  logic [5:0]                      bp_br_tgt_mark_off_i  = 6'd0,
    output logic                            bp_refill_ready_o,

    input  logic                            tb_req_valid_i        = 1'b0,
    input  logic [LINE_IDX_W-1:0]           tb_line_idx_i         = '0,
    input  logic [63:0]                     tb_line_pc_i          = 64'd0,
    input  logic [511:0]                    tb_line_data_i        = 512'd0,
    input  logic [5:0]                      tb_pc_off_i           = 6'd0,
    input  logic                            tb_pmp_x_ok_i         = 1'b1,
    input  logic                            tb_use_ext_bndry_i    = 1'b0,
    input  logic                            tb_ext_bndry_valid_i  = 1'b0,
    input  logic [63:0]                     tb_ext_bndry_bits_i   = 64'd0,
    input  logic [63:0]                     tb_ext_br_tgt_bits_i  = 64'd0,
    input  logic                            tb_ext_tail_strad_i   = 1'b0,
    output logic [6:0]                      tb_next_off_o,
    output logic                            tb_line_done_o,

    // Nano 64-bit Streaming XIP_SBUF Fetch Port
    input  logic                            xip_fill_valid_i      = 1'b0,
    input  logic [63:0]                     xip_fill_pc_i         = 64'd0,
    input  logic [63:0]                     xip_fill_data_i       = 64'd0,
    input  logic                            xip_fill_pmp_x_ok_i   = 1'b1,
    output logic                            xip_fill_ready_o,
    output logic [4:0]                      xip_sbuf_bytes_o,

    // ----------------------------- 6. Dynamic Engine Execution / Probe Port
    input  logic                            dyn_req_valid_i       = 1'b0,
    input  logic [5:0]                      dyn_req_op_i          = 6'd0,
    input  logic [1:0]                      dyn_req_subop_i       = 2'd0,
    input  logic [1:0]                      dyn_req_tag_cfg_i     = 2'd0,
    input  logic [6:0]                      dyn_req_bail_cls_i    = 7'd0,
    input  logic [63:0]                     dyn_req_gpc_i         = 64'd0,
    input  logic [63:0]                     dyn_req_imm_i         = 64'd0,
    input  logic [63:0]                     dyn_req_rs1_i         = 64'd0,
    input  logic [63:0]                     dyn_req_rs2_i         = 64'd0,
    input  logic [15:0]                     dyn_req_ic_atom_i     = 16'd0,
    output logic                            dyn_resp_valid_o,
    output logic                            dyn_resp_rd_we_o,
    output logic [63:0]                     dyn_resp_rd_val_o,
    output logic                            dyn_ic_hit_o,
    output logic [63:0]                     dyn_ic_prop_addr_o,
    output logic                            dyn_bail_jump_fire_o,
    output logic [63:0]                     dyn_bail_target_pc_o,
    output logic [6:0]                      dyn_bail_class_o,
    output logic [63:0]                     dyn_bail_a0_ctx_o,
    output logic [63:0]                     dyn_bail_a1_gpc_o,
    output logic [63:0]                     dyn_bail_a2_imm_o,
    output logic [63:0]                     dyn_bail_a3_gsp_o,
    output logic                            dyn_resume_fire_o,
    output logic [7:0]                      dyn_resume_pack_id_o,
    output logic [63:0]                     dyn_resume_next_pc_o,
    output logic [63:0]                     dyn_resume_new_sp_o,
    output logic                            dyn_trap_valid_o,
    output logic [7:0]                      dyn_trap_cause_o,

    // ------------------------------- 7. Nano UOC Lookup / Refill (when >0 KB)
    input  logic                            nano_uoc_lk_valid_i   = 1'b0,
    input  logic [63:0]                     nano_uoc_lk_pc_i      = 64'd0,
    input  logic                            nano_uoc_lk_pmp_x_i   = 1'b1,
    output logic                            nano_uoc_hit_o,
    output logic [111:0]                    nano_uoc_uop_o,
    output logic [3:0]                      nano_uoc_glen_o,
    output logic [11:0]                     nano_uoc_tos_hdr_o,

    // ---------------------------- 8. Width-Agnostic Elastic Uop Output Queue
    // Meta[15:0]: {from_hook[15], suppress_d3[14], trap[13], mfirst[12], mlast[11],
    //              base_wb_en[10], is_bailout[9], br_tgt[8], fault_or_upc[7:0]}
    input  logic [OUT_CNT_W-1:0]            out_accept_cnt_i      = OUT_CNT_W'(OUT_W),
    output logic [OUT_W-1:0]                out_valid_o,
    output logic [OUT_CNT_W-1:0]            out_avail_cnt_o,
    output logic [OUT_W-1:0][111:0]         out_uop_o,
    output logic [OUT_W-1:0][63:0]          out_pc_o,
    output logic [OUT_W-1:0][15:0]          out_meta_o,

    // ToS / Stack Guard Telemetry
    output logic [2:0]                      tos_head_o,
    output logic [3:0]                      tos_depth_o,
    output logic                            sp_trap_valid_o,
    output logic [7:0]                      sp_trap_cause_o,
    output logic                            pipe_busy_o
);

  // ==========================================================================
  // 1. Decode Architectural Mode CSR & Pack-Loaded Mode Defaults
  // ==========================================================================
  /* verilator lint_off UNUSEDSIGNAL */
  v32_chim_mode_t    mode_csr_c;
  v32_mode_def_t     pack_mode_def_q;
  v32_map_tpl_base_t pack_map_base_q;
  /* verilator lint_on UNUSEDSIGNAL */
  assign mode_csr_c = v32_chim_mode_t'(csr_chim_mode_i);

  logic in_guest_mode_c;
  assign in_guest_mode_c = (mode_csr_c.pack_id != V32_PACK_ID_NATIVE);

  logic [5:0] eff_sp_reg_c;
  logic [5:0] eff_fp_reg_c;
  assign eff_sp_reg_c = (mode_csr_c.guest_sp_reg != 6'd0) ? mode_csr_c.guest_sp_reg :
                        ((pack_mode_def_q.guest_sp_reg != 6'd0) ? pack_mode_def_q.guest_sp_reg : 6'd2);
  assign eff_fp_reg_c = (mode_csr_c.guest_fp_reg != 6'd0) ? mode_csr_c.guest_fp_reg :
                        ((pack_mode_def_q.guest_fp_reg != 6'd0) ? pack_mode_def_q.guest_fp_reg : 6'd8);

  // ==========================================================================
  // 2. Unified Programmable Microcode & Pack v3.2 Controller (`u_patch_ctrl`)
  // ==========================================================================
  logic                    pc_tier0_we_w;
  logic [9:0]              pc_tier0_idx_w;
  logic [15:0]             pc_tier0_wdata_w;
  logic                    pc_tier1_we_w;
  logic                    pc_tier1_hi_w;
  logic [5:0]              pc_tier1_idx_w;
  logic [63:0]             pc_tier1_wdata_w;
  logic                    pc_fmt_we_w;
  logic                    pc_fmt_hi_w;
  logic [3:0]              pc_fmt_idx_w;
  logic [63:0]             pc_fmt_wdata_w;
  logic                    pc_regmap_we_w;
  logic [5:0]              pc_regmap_idx_w;
  logic [7:0]              pc_regmap_wdata_w;
  logic                    pc_len_lut_we_w;
  logic [9:0]              pc_len_lut_idx_w;
  logic [7:0]              pc_len_lut_wdata_w;
  logic                    pc_aux_len_we_w;
  logic [4:0]              pc_aux_len_idx_w;
  logic [5:0]              pc_aux_len_wdata_w;
  logic                    pc_pfx_lut_we_w;
  logic [7:0]              pc_pfx_lut_idx_w;
  logic [7:0]              pc_pfx_lut_wdata_w;
  logic                    pc_tpl_we_w;
  logic [TPL_ADDR_W-1:0]   pc_tpl_addr_w;
  logic [63:0]             pc_tpl_wdata_w;
  logic                    pc_tag_ic_we_w;
  logic [3:0]              pc_tag_ic_idx_w;
  logic [63:0]             pc_tag_ic_wdata_w;
  logic                    pc_hook_we_w;
  logic [2:0]              pc_hook_word_sel_w;
  logic [HOOK_IDX_W-1:0]   pc_hook_idx_w;
  logic [63:0]             pc_hook_wdata_w;
  logic                    pc_hook_lock_w;
  logic                    pc_tables_clear_w;

  logic                    pc_pack_ready_w;
  logic                    pc_patch_locked_w;
  logic [7:0]              pc_patch_epoch_w;
  logic                    pc_uoc_inv_pulse_w;
  logic [TPL_DEPTH-1:0]    pc_tpl_written_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [7:0]              pc_isa_flags_w;
  /* verilator lint_on UNUSEDSIGNAL */

  // Restartable upc[3:0] sequencer signals
  logic                    seq_start_c;
  logic [TPL_ADDR_W-1:0]   seq_tpl_base_c;
  logic [2:0]              seq_uop_cnt_m1_c;
  logic                    seq_is_hook_c;
  logic [4:0]              seq_hook_idx_c;
  logic                    seq_step_fire_c;
  logic                    seq_active_w;
  logic [3:0]              seq_upc_w;
  logic [TPL_ADDR_W-1:0]   seq_tpl_addr_w;
  logic                    seq_mfirst_w;
  logic                    seq_mlast_w;
  logic                    seq_preempt_ack_w;
  logic                    seq_base_wb_en_w;
  logic                    seq_is_hook_w;
  logic [4:0]              seq_hook_idx_w;

  /* verilator lint_off UNUSEDSIGNAL */
  v32_chim_ustate_t        csr_ustate_wr_c;
  /* verilator lint_on UNUSEDSIGNAL */
  assign csr_ustate_wr_c = v32_chim_ustate_t'(csr_ustate_wdata_i);

  mosaic_chimera_ucode_patch_ctrl_v32 #(
      .PROFILE_NANO (PROFILE_NANO),
      .HW_CAP_MASK  (HW_CAP_MASK),
      .TPL_DEPTH    (TPL_DEPTH),
      .HOOK_ENTRIES (HOOK_ENTRIES)
  ) u_patch_ctrl (
      .clk_i                    (clk_i),
      .rst_n_i                  (rst_n_i),
      .priv_cur_i               (priv_cur_i),
      .macro_inflight_i         (macro_inflight_i || seq_active_w),
      .cfg_valid_i              (cfg_valid_i),
      .cfg_op_i                 (cfg_op_i),
      .cfg_idx_i                (cfg_idx_i),
      .cfg_data_i               (cfg_data_i),
      .cfg_ready_o              (cfg_ready_o),
      .cfg_reject_o             (cfg_reject_o),
      .xcmd_valid_i             (xcmd_valid_i),
      .xcmd_op_i                (xcmd_op_i),
      .xcmd_arg_i               (xcmd_arg_i),
      .xcmd_ready_o             (xcmd_ready_o),
      .xcmd_ok_o                (xcmd_ok_o),
      .xcmd_reject_o            (xcmd_reject_o),
      .xcmd_fault_code_o        (xcmd_fault_code_o),
      .out_tier0_we_o           (pc_tier0_we_w),
      .out_tier0_idx_o          (pc_tier0_idx_w),
      .out_tier0_wdata_o        (pc_tier0_wdata_w),
      .out_tier1_we_o           (pc_tier1_we_w),
      .out_tier1_hi_o           (pc_tier1_hi_w),
      .out_tier1_idx_o          (pc_tier1_idx_w),
      .out_tier1_wdata_o        (pc_tier1_wdata_w),
      .out_fmt_we_o             (pc_fmt_we_w),
      .out_fmt_hi_o             (pc_fmt_hi_w),
      .out_fmt_idx_o            (pc_fmt_idx_w),
      .out_fmt_wdata_o          (pc_fmt_wdata_w),
      .out_regmap_we_o          (pc_regmap_we_w),
      .out_regmap_idx_o         (pc_regmap_idx_w),
      .out_regmap_wdata_o       (pc_regmap_wdata_w),
      .out_len_lut_we_o         (pc_len_lut_we_w),
      .out_len_lut_idx_o        (pc_len_lut_idx_w),
      .out_len_lut_wdata_o      (pc_len_lut_wdata_w),
      .out_aux_len_we_o         (pc_aux_len_we_w),
      .out_aux_len_idx_o        (pc_aux_len_idx_w),
      .out_aux_len_wdata_o      (pc_aux_len_wdata_w),
      .out_pfx_lut_we_o         (pc_pfx_lut_we_w),
      .out_pfx_lut_idx_o        (pc_pfx_lut_idx_w),
      .out_pfx_lut_wdata_o      (pc_pfx_lut_wdata_w),
      .out_tpl_we_o             (pc_tpl_we_w),
      .out_tpl_addr_o           (pc_tpl_addr_w),
      .out_tpl_wdata_o          (pc_tpl_wdata_w),
      .out_tpl_rewritten_fp64_o (tpl_rewritten_fp64_o),
      .out_tag_ic_we_o          (pc_tag_ic_we_w),
      .out_tag_ic_idx_o         (pc_tag_ic_idx_w),
      .out_tag_ic_wdata_o       (pc_tag_ic_wdata_w),
      .out_hook_we_o            (pc_hook_we_w),
      .out_hook_word_sel_o      (pc_hook_word_sel_w),
      .out_hook_idx_o           (pc_hook_idx_w),
      .out_hook_wdata_o         (pc_hook_wdata_w),
      .out_hook_lock_o          (pc_hook_lock_w),
      .out_tables_clear_o       (pc_tables_clear_w),
      .pack_state_o             (pack_state_o),
      .pack_ready_o             (pc_pack_ready_w),
      .patch_locked_o           (pc_patch_locked_w),
      .crc_ok_o                 (crc_ok_o),
      .crc32c_live_o            (crc32c_live_o),
      .active_pack_id_o         (active_pack_id_o),
      .isa_class_flags_o        (pc_isa_flags_w),
      .patch_epoch_o            (pc_patch_epoch_w),
      .uoc_inv_pulse_o          (pc_uoc_inv_pulse_w),
      .tpl_written_bitmap_o     (pc_tpl_written_w),
      .seq_start_i              (seq_start_c),
      .seq_tpl_base_i           (seq_tpl_base_c),
      .seq_uop_cnt_m1_i         (seq_uop_cnt_m1_c),
      .seq_is_hook_i            (seq_is_hook_c),
      .seq_hook_idx_i           (seq_hook_idx_c),
      .seq_step_fire_i          (seq_step_fire_c),
      .irq_pend_i               (irq_pend_i),
      .fault_pend_i             (fault_pend_i),
      .trap_ret_i               (trap_ret_i),
      .csr_upc_restore_i        (csr_ustate_wr_c.upc),
      .csr_upc_we_i             (csr_ustate_we_i),
      .seq_active_o             (seq_active_w),
      .seq_upc_o                (seq_upc_w),
      .seq_tpl_addr_o           (seq_tpl_addr_w),
      .seq_mfirst_o             (seq_mfirst_w),
      .seq_mlast_o              (seq_mlast_w),
      .seq_preempt_ack_o        (seq_preempt_ack_w),
      .seq_base_wb_en_o         (seq_base_wb_en_w),
      .seq_is_hook_o            (seq_is_hook_w),
      .seq_hook_idx_o           (seq_hook_idx_w)
  );

  // Latch pack-configured mode defaults, Tier-0 map template page bases, & signed Millicode base
  logic [63:0] milli_base_q;
  always_ff @(posedge clk_i) begin : ff_pack_mode_def
    if (!rst_n_i || pc_tables_clear_w) begin
      pack_mode_def_q                 <= '0;
      pack_mode_def_q.aux2_disp4_code <= 3'd5;
      pack_mode_def_q.guest_sp_reg    <= 6'd2;
      pack_mode_def_q.guest_fp_reg    <= 6'd8;
      pack_map_base_q                 <= '0;
      milli_base_q                    <= 64'd0;
    end else if (pc_tag_ic_we_w) begin
      if (pc_tag_ic_idx_w == V32_TIC_MODE_DEF) begin
        pack_mode_def_q <= v32_mode_def_t'(pc_tag_ic_wdata_w);
      end else if (pc_tag_ic_idx_w == V32_TIC_MAP_TPL_BASE) begin
        pack_map_base_q <= v32_map_tpl_base_t'(pc_tag_ic_wdata_w);
      end else if (pc_tag_ic_idx_w == V32_TIC_MILLI_BASE) begin
        milli_base_q    <= pc_tag_ic_wdata_w;
      end
    end
  end

  assign pack_ready_o          = pc_pack_ready_w;
  assign patch_locked_o        = pc_patch_locked_w;
  assign hook_seq_active_o     = seq_active_w;
  assign hook_seq_upc_o        = seq_upc_w;
  assign hook_seq_preempt_ack_o = seq_preempt_ack_w;
  assign hook_seq_base_wb_en_o = seq_base_wb_en_w;

  // ==========================================================================
  // 3. Post-Silicon Errata & Extension Slot-0 Hook CAM (`u_hook_cam`)
  // ==========================================================================
  logic [LANES-1:0]                hk_hit_w;
  logic [LANES-1:0][1:0]           hk_act_w;
  logic [LANES-1:0][10:0]          hk_tpl_base_w;
  logic [LANES-1:0][2:0]           hk_uop_cnt_w;
  logic [LANES-1:0][63:0]          hk_milli_pc_w;
  logic [LANES-1:0][HOOK_IDX_W-1:0] hk_match_idx_w;
  logic [LANES-1:0]                hk_suppress_d3_w;
  logic [LANES-1:0][1:0]           hk_exec_priv_w;
  logic                            hk_uoc_inv_pulse_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic                            hk_cfg_locked_w;
  logic                            hk_cfg_reject_w;
  logic [HOOK_ENTRIES-1:0]         hk_written_bitmap_w;
  logic [7:0]                      hk_patch_epoch_w;
  /* verilator lint_on UNUSEDSIGNAL */

  // P0-A3 & #983: Suppress Hook CAM lookup when !pack_ready or while `seq_active_w == 1`!
  logic [LANES-1:0] hk_lookup_valid_c;
  assign hk_lookup_valid_c = (pc_pack_ready_w && !seq_active_w) ? s0_valid_i : '0;

  mosaic_slot0_hook_cam_v32 #(
      .PROFILE_NANO (PROFILE_NANO),
      .ENTRIES      (HOOK_ENTRIES),
      .LANES        (LANES),
      .PC_GUARD_W   (64),
      .TPL_DEPTH    (TPL_DEPTH)
  ) u_hook_cam (
      .clk_i                (clk_i),
      .rst_n_i              (rst_n_i),
      .priv_cur_i           (priv_cur_i),
      .patch_lock_i         (pc_patch_locked_w),
      .xcmd_activate_i      (xcmd_valid_i && (xcmd_op_i == V32_XCMD_ACTIVATE) &&
                             (pack_state_o == V32_PACK_VALIDATED) && crc_ok_o),
      .cfg_we_i             (pc_hook_we_w),
      .cfg_word_sel_i       (pc_hook_word_sel_w),
      .cfg_idx_i            (pc_hook_idx_w),
      .cfg_wdata_i          (pc_hook_wdata_w),
      .cfg_lock_i           (pc_hook_lock_w),
      .cfg_clear_all_i      (pc_tables_clear_w),
      .in_hook_seq_i        (seq_active_w),
      .milli_base_i         (milli_base_q),
      .cfg_locked_o         (hk_cfg_locked_w),
      .cfg_reject_o         (hk_cfg_reject_w),
      .written_bitmap_o     (hk_written_bitmap_w),
      .patch_epoch_o        (hk_patch_epoch_w),
      .uoc_inv_pulse_o      (hk_uoc_inv_pulse_w),
      .insn_valid_i         (hk_lookup_valid_c),
      .insn_i               (s0_insn_i),
      .pc_i                 (s0_pc_i),
      .lookup_priv_i        (s0_priv_i),
      .in_guest_mode_i      (in_guest_mode_c),
      .hook_hit_o           (hk_hit_w),
      .hook_action_o        (hk_act_w),
      .hook_tpl_base_o      (hk_tpl_base_w),
      .hook_uop_cnt_o       (hk_uop_cnt_w),
      .hook_milli_pc_o      (hk_milli_pc_w),
      .hook_match_idx_o     (hk_match_idx_w),
      .suppress_d3_fusion_o (hk_suppress_d3_w),
      .exec_priv_o          (hk_exec_priv_w)
  );

  logic combined_patch_inv_c;
  assign combined_patch_inv_c = pc_uoc_inv_pulse_w || hk_uoc_inv_pulse_w;
  assign patch_epoch_o        = pc_patch_epoch_w;
  assign uoc_inv_pulse_o      = combined_patch_inv_c;

  assign s0_hook_hit_o        = hk_hit_w;
  assign s0_hook_action_o     = hk_act_w;
  assign s0_suppress_d3_o     = hk_suppress_d3_w;
  assign s0_exec_priv_o       = hk_exec_priv_w;

  // Hook CAM Action Dispatcher (P0-A3 & #982: verifies full TPL range & latches original insn!)
  logic [63:0] hk_active_pc_q;
  logic [31:0] hk_active_insn_q;
  logic        hk_precheck_fail_c;
  logic        hk_milli_fire_c;
  logic [63:0] hk_milli_pc_c;
  logic [1:0]  hk_milli_priv_c;
  logic [63:0] hk_start_pc_c;
  logic [31:0] hk_start_insn_c;
  logic        eq_in_ready_w;
  logic        downstream_ready_c;

  always_comb begin : comb_hook_dispatch
    logic        found_hit;
    logic [11:0] end12;
    logic        all_wr;
    logic [11:0] a12;
    found_hit          = 1'b0;
    end12              = 12'd0;
    all_wr             = 1'b0;
    a12                = 12'd0;
    seq_start_c        = 1'b0;
    seq_tpl_base_c     = '0;
    seq_uop_cnt_m1_c   = 3'd0;
    seq_is_hook_c      = 1'b0;
    seq_hook_idx_c     = 5'd0;
    hk_precheck_fail_c = 1'b0;
    hk_milli_fire_c    = 1'b0;
    hk_milli_pc_c      = 64'd0;
    hk_milli_priv_c    = s0_priv_i;
    hk_start_pc_c      = 64'd0;
    hk_start_insn_c    = 32'd0;

    if (!seq_active_w && !flush_i) begin
      for (int unsigned l = 0; l < LANES; l = l + 1) begin
        if (!found_hit && hk_hit_w[l]) begin
          found_hit       = 1'b1;
          hk_start_pc_c   = s0_pc_i[l];
          hk_start_insn_c = s0_insn_i[l];
          if (hk_act_w[l] == V32_HOOK_ACT_INLINE_UCODE) begin
            end12  = {1'b0, hk_tpl_base_w[l]} + {9'd0, hk_uop_cnt_w[l]};
            all_wr = (end12 < 12'(TPL_DEPTH));
            for (int unsigned u = 0; u < 8; u = u + 1) begin
              if (u <= int'(hk_uop_cnt_w[l])) begin
                a12 = {1'b0, hk_tpl_base_w[l]} + 12'(u);
                if (a12 < 12'(TPL_DEPTH)) begin
                  all_wr = all_wr && pc_tpl_written_w[a12[TPL_ADDR_W-1:0]];
                end else begin
                  all_wr = 1'b0;
                end
              end
            end
            if (all_wr && pc_pack_ready_w) begin
              seq_start_c      = 1'b1;
              seq_tpl_base_c   = hk_tpl_base_w[l][TPL_ADDR_W-1:0];
              seq_uop_cnt_m1_c = hk_uop_cnt_w[l];
              seq_is_hook_c    = 1'b1;
              seq_hook_idx_c   = 5'(hk_match_idx_w[l]);
            end else begin
              hk_precheck_fail_c = 1'b1;
            end
          end else if (hk_act_w[l] == V32_HOOK_ACT_MILLI_TRAP) begin
            hk_milli_fire_c = 1'b1;
            hk_milli_pc_c   = hk_milli_pc_w[l];
            hk_milli_priv_c = hk_exec_priv_w[l];
          end
        end
      end
    end
  end

  always_ff @(posedge clk_i) begin : ff_hook_pc
    if (!rst_n_i || flush_i) begin
      hk_active_pc_q   <= 64'd0;
      hk_active_insn_q <= 32'd0;
    end else if (seq_start_c) begin
      hk_active_pc_q   <= hk_start_pc_c;
      hk_active_insn_q <= hk_start_insn_c;
    end
  end

  assign s0_milli_trap_o = hk_milli_fire_c;
  assign s0_milli_pc_o   = hk_milli_pc_c;
  assign s0_milli_priv_o = hk_milli_priv_c;
  // #982 & #984: Gate step fire on downstream_ready_c AND !irq_pend_i && !fault_pend_i
  // so preempted micro-op is NEVER double-emitted on the preemption cycle!
  assign seq_step_fire_c = seq_active_w && downstream_ready_c && !flush_i &&
                           !seq_preempt_ack_w && !irq_pend_i && !fault_pend_i;

  // ==========================================================================
  // 4. Track B: Boundary Predecoder + D0 Slicer + D1-D2 Pipe + Microstate
  // ==========================================================================
  logic [1:0]  d0_lut_map_w;
  logic [7:0]  d0_lut_addr0_w, d0_lut_addr1_w;
  logic [7:0]  d0_lut_desc0_w, d0_lut_desc1_w;
  logic [4:0]  d0_aux_addr_w;
  logic [5:0]  d0_aux_desc_w;

  logic        bp_rd_valid_w;
  logic [63:0] bp_rd_bndry_w;
  logic [63:0] bp_rd_br_tgt_w;
  logic        bp_rd_tail_strad_w;
  logic [7:0]  bp_rd_epoch_w;
  logic        d0_repair_v_w;
  logic [63:0] d0_repair_bits_w;

  /* verilator lint_off UNUSEDSIGNAL */
  logic        bp_refill_busy_w, bp_refill_drop_w, bp_refill_commit_w;
  logic        bp_repair_ready_w, bp_rd_ready_w;
  logic [2:0]  bp_active_slot_w;
  logic [7:0]  bp_active_epoch_w;
  logic [7:0]  unused_bp_rd_epoch_w;
  assign unused_bp_rd_epoch_w = bp_rd_epoch_w;
  /* verilator lint_on UNUSEDSIGNAL */

  // P1-TOP-5 & P0-TOP-8(b): Latch line index & epoch at fallback launch, AND give
  // u_bndry_predec 1 cycle to return the predecoded 64b vector on each new VAR_LUT line!
  logic [LINE_IDX_W-1:0] fb_line_idx_q;
  logic [7:0]            fb_epoch_q;
  logic                  d0_busy_w;
  logic                  bp_rd_valid_for_line_c;

  if (!PROFILE_NANO && (BNDRY_LINES > 0)) begin : g_omni_bp_rd_track
    logic                  bp_rd_tried_q;
    logic [LINE_IDX_W-1:0] bp_rd_line_q;

    assign bp_rd_valid_for_line_c = tb_use_ext_bndry_i ||
                                    (mode_csr_c.bndry_mode != V32_MODE_VAR_LUT) ||
                                    (bp_rd_tried_q && (bp_rd_line_q == tb_line_idx_i));

    always_ff @(posedge clk_i) begin : ff_bp_rd_track
      if (!rst_n_i || flush_i || pc_tables_clear_w || combined_patch_inv_c ||
          !tb_req_valid_i || bp_refill_valid_i || bp_smc_inv_valid_i ||
          bp_br_tgt_mark_v_i || d0_repair_v_w) begin
        bp_rd_tried_q <= 1'b0;
        bp_rd_line_q  <= '0;
      end else if (tb_req_valid_i && in_guest_mode_c && !tb_use_ext_bndry_i && bp_rd_ready_w) begin
        bp_rd_tried_q <= 1'b1;
        bp_rd_line_q  <= tb_line_idx_i;
      end
    end
  end else begin : g_nano_bp_rd_bypass
    assign bp_rd_valid_for_line_c = 1'b1;
  end

  always_ff @(posedge clk_i) begin : ff_fb_line_meta
    if (!rst_n_i || flush_i) begin
      fb_line_idx_q <= '0;
      fb_epoch_q    <= 8'd0;
    end else if (tb_req_valid_i && in_guest_mode_c && bp_rd_valid_for_line_c && !d0_busy_w) begin
      fb_line_idx_q <= tb_line_idx_i;
      fb_epoch_q    <= bp_active_epoch_w;
    end
  end

  mosaic_chimera_bndry_predec_v32 #(
      .PROFILE_NANO (PROFILE_NANO),
      .LINES        (BNDRY_LINES),
      .LUT_MAPS     (LUT_MAPS)
  ) u_bndry_predec (
      .clk_i               (clk_i),
      .rst_n_i             (rst_n_i),
      .mode_i              (mode_csr_c.bndry_mode),
      .aux2_disp4_code_i   (pack_mode_def_q.aux2_disp4_code),
      .lut_clear_i         (pc_tables_clear_w),
      .lut_we_i            (pc_len_lut_we_w),
      .lut_map_i           (pc_len_lut_idx_w[9:8]),
      .lut_addr_i          (pc_len_lut_idx_w[7:0]),
      .lut_wdata_i         (pc_len_lut_wdata_w),
      .aux_we_i            (pc_aux_len_we_w),
      .aux_addr_i          (pc_aux_len_idx_w),
      .aux_wdata_i         (pc_aux_len_wdata_w),
      .d0_lut_map_i        (d0_lut_map_w),
      .d0_lut_addr0_i      (d0_lut_addr0_w),
      .d0_lut_addr1_i      (d0_lut_addr1_w),
      .d0_lut_desc0_o      (d0_lut_desc0_w),
      .d0_lut_desc1_o      (d0_lut_desc1_w),
      .d0_aux_addr_i       (d0_aux_addr_w),
      .d0_aux_desc_o       (d0_aux_desc_w),
      .refill_valid_i      (bp_refill_valid_i),
      .refill_beat_i       (bp_refill_beat_i),
      .refill_line_idx_i   (bp_refill_line_idx_i),
      .refill_data_i       (bp_refill_data_i),
      .refill_slot_id_i    (3'd1),
      .refill_busy_o       (bp_refill_busy_w),
      .refill_ready_o      (bp_refill_ready_o),
      .refill_drop_o       (bp_refill_drop_w),
      .refill_commit_o     (bp_refill_commit_w),
      .slot_switch_i       (1'b0),
      .slot_switch_id_i    (3'd1),
      .flush_all_i         (1'b0),
      .patch_inv_i         (combined_patch_inv_c),
      .smc_inv_valid_i     (bp_smc_inv_valid_i),
      .smc_inv_line_idx_i  (bp_smc_inv_line_idx_i),
      .br_tgt_mark_valid_i (bp_br_tgt_mark_v_i),
      .br_tgt_mark_line_i  (bp_br_tgt_mark_line_i),
      .br_tgt_mark_off_i   (bp_br_tgt_mark_off_i),
      .repair_valid_i      (d0_repair_v_w),
      .repair_line_idx_i   (fb_line_idx_q),
      .repair_slot_id_i    (3'd1),
      .repair_epoch_i      (fb_epoch_q),
      .repair_bndry_bits_i (d0_repair_bits_w),
      .repair_ready_o      (bp_repair_ready_w),
      .rd_en_i             (tb_req_valid_i && !tb_use_ext_bndry_i),
      .rd_line_idx_i       (tb_line_idx_i),
      .rd_slot_id_i        (3'd1),
      .rd_ready_o          (bp_rd_ready_w),
      .rd_valid_o          (bp_rd_valid_w),
      .rd_bndry_bits_o     (bp_rd_bndry_w),
      .rd_br_tgt_bits_o    (bp_rd_br_tgt_w),
      .rd_tail_strad_o     (bp_rd_tail_strad_w),
      .rd_epoch_o          (bp_rd_epoch_w),
      .active_slot_id_o    (bp_active_slot_w),
      .active_epoch_o      (bp_active_epoch_w)
  );

  // D0 Slicer
  logic                        d0_resp_v_w;
  logic [LANES-1:0]            d0_valid_w;
  logic [LANES-1:0][63:0]      d0_pc_w;
  logic [LANES-1:0][3:0]       d0_len_w;
  logic [LANES-1:0][127:0]     d0_bytes_w;
  logic [LANES-1:0][127:0]     d0_post_bytes_w;
  logic [LANES-1:0][1:0]       d0_map_id_w;
  logic [LANES-1:0][7:0]       d0_pfx_flags_w;
  logic [LANES-1:0][2:0]       d0_pfx_len_w;
  logic [LANES-1:0][7:0]       d0_op_key_w;
  logic [LANES-1:0]            d0_br_tgt_w;
  logic [LANES-1:0]            d0_fetch_fault_w;
  logic                        d1_in_ready_w;

  // Cross-line straddle residue latch + backpressure/back-to-back bypass (P0-FE-4)
  logic         strad_v_q;
  logic [119:0] strad_bytes_q;
  logic [3:0]   strad_len_q;
  logic [63:0]  strad_pc_q;
  logic         strad_pmp_q;
  logic         d0_strad_v_w;
  logic [119:0] d0_strad_bytes_w;
  logic [3:0]   d0_strad_len_w;
  logic [63:0]  d0_strad_pc_w;
  logic         d0_strad_pmp_w;

  logic         raw_prev_strad_v_c;
  logic [119:0] raw_prev_strad_bytes_c;
  logic [3:0]   raw_prev_strad_len_c;
  logic [63:0]  raw_prev_strad_pc_c;
  logic         raw_prev_strad_pmp_c;
  logic         eff_prev_strad_v_c;
  logic         d0_req_fire_c;

  // Bypass registered d0_strad_*_w directly on back-to-back or post-stall Line N+1 launch
  // and require strict sequential 64B line adjacency (`line_pc[63:6] == strad_pc[63:6] + 1`)
  // AND byte-0 line entry (`tb_pc_off_i == 6'd0`, closes P1-W2-FE-1!).
  assign raw_prev_strad_v_c     = strad_v_q || (d0_resp_v_w && d0_strad_v_w);
  assign raw_prev_strad_bytes_c = strad_v_q ? strad_bytes_q : d0_strad_bytes_w;
  assign raw_prev_strad_len_c   = strad_v_q ? strad_len_q   : d0_strad_len_w;
  assign raw_prev_strad_pc_c    = strad_v_q ? strad_pc_q    : d0_strad_pc_w;
  assign raw_prev_strad_pmp_c   = strad_v_q ? strad_pmp_q   : d0_strad_pmp_w;
  assign eff_prev_strad_v_c     = raw_prev_strad_v_c &&
                                  (tb_pc_off_i == 6'd0) &&
                                  (tb_line_pc_i[63:6] == (raw_prev_strad_pc_c[63:6] + 58'd1));
  assign d0_req_fire_c          = tb_req_valid_i && in_guest_mode_c && bp_rd_valid_for_line_c &&
                                  !d0_busy_w && (!d0_resp_v_w || d1_in_ready_w);

  always_ff @(posedge clk_i) begin : ff_strad_carry
    if (!rst_n_i || flush_i) begin
      strad_v_q     <= 1'b0;
      strad_bytes_q <= 120'd0;
      strad_len_q   <= 4'd0;
      strad_pc_q    <= 64'd0;
      strad_pmp_q   <= 1'b1;
    end else if (d0_req_fire_c) begin
      // P1-W2-FE-1: On ANY line launch (`eff_prev_strad_v_c` stitched into fb_strad_win_q OR
      // non-sequential / non-zero-offset redirect), clear stale strad_v_q so it cannot linger!
      strad_v_q     <= 1'b0;
    end else if (d0_resp_v_w && d1_in_ready_w) begin
      strad_v_q     <= d0_strad_v_w;
      strad_bytes_q <= d0_strad_bytes_w;
      strad_len_q   <= d0_strad_len_w;
      strad_pc_q    <= d0_strad_pc_w;
      strad_pmp_q   <= d0_strad_pmp_w;
    end else if (d0_busy_w && strad_v_q) begin
      // P0-TOP-10: Clear strad_v_q as soon as u_d0_slicer captures prev_strad_* into
      // fb_strad_win_q so completion never re-launches a duplicate stitched instruction!
      strad_v_q     <= 1'b0;
    end
  end

  mosaic_chimera_d0_slicer_v32 #(
      .PROFILE_NANO (PROFILE_NANO),
      .LANES        (LANES)
  ) u_d0_slicer (
      .clk_i                 (clk_i),
      .rst_n_i               (rst_n_i),
      .flush_i               (flush_i),
      .pfx_lut_clear_i       (pc_tables_clear_w),
      .pfx_lut_we_i          (pc_pfx_lut_we_w),
      .pfx_lut_addr_i        (pc_pfx_lut_idx_w),
      .pfx_lut_wdata_i       (pc_pfx_lut_wdata_w),
      .map_key_boff_i        (pack_mode_def_q.map_key_boff),
      .aux2_disp4_code_i     (pack_mode_def_q.aux2_disp4_code),
      .mode_i                (mode_csr_c.bndry_mode),
      .endian_swap_i         (mode_csr_c.endian_swap),
      .lut_rd_map_o          (d0_lut_map_w),
      .lut_rd_addr0_o        (d0_lut_addr0_w),
      .lut_rd_addr1_o        (d0_lut_addr1_w),
      .lut_rd_desc0_i        (d0_lut_desc0_w),
      .lut_rd_desc1_i        (d0_lut_desc1_w),
      .aux_rd_addr_o         (d0_aux_addr_w),
      .aux_rd_desc_i         (d0_aux_desc_w),
      .req_valid_i           (tb_req_valid_i && in_guest_mode_c && bp_rd_valid_for_line_c),
      .resp_ready_i          (d1_in_ready_w),
      .line_pc_i             (tb_line_pc_i),
      .line_data_i           (tb_line_data_i),
      .pc_off_i              (tb_pc_off_i),
      .line_pmp_x_ok_i       (tb_pmp_x_ok_i),
      .bndry_valid_i         (tb_use_ext_bndry_i ? tb_ext_bndry_valid_i : bp_rd_valid_w),
      .bndry_bits_i          (tb_use_ext_bndry_i ? tb_ext_bndry_bits_i  : bp_rd_bndry_w),
      .br_tgt_bits_i         (tb_use_ext_bndry_i ? tb_ext_br_tgt_bits_i : bp_rd_br_tgt_w),
      .line_tail_strad_i     (tb_use_ext_bndry_i ? tb_ext_tail_strad_i  : bp_rd_tail_strad_w),
      .prev_strad_valid_i    (eff_prev_strad_v_c),
      .prev_strad_bytes_i    (raw_prev_strad_bytes_c),
      .prev_strad_len_i      (raw_prev_strad_len_c),
      .prev_strad_pc_i       (raw_prev_strad_pc_c),
      .prev_strad_pmp_x_ok_i (raw_prev_strad_pmp_c),
      .xip_fill_valid_i      (xip_fill_valid_i && in_guest_mode_c),
      .xip_fill_pc_i         (xip_fill_pc_i),
      .xip_fill_data_i       (xip_fill_data_i),
      .xip_fill_pmp_x_ok_i   (xip_fill_pmp_x_ok_i),
      .xip_fill_ready_o      (xip_fill_ready_o),
      .xip_sbuf_bytes_o      (xip_sbuf_bytes_o),
      .busy_o                (d0_busy_w),
      .resp_valid_o          (d0_resp_v_w),
      .out_valid_o           (d0_valid_w),
      .out_pc_o              (d0_pc_w),
      .out_len_o             (d0_len_w),
      .out_bytes_o           (d0_bytes_w),
      .out_post_pfx_bytes_o  (d0_post_bytes_w),
      .out_map_id_o          (d0_map_id_w),
      .out_pfx_flags_o       (d0_pfx_flags_w),
      .out_pfx_len_o         (d0_pfx_len_w),
      .out_op_key_o          (d0_op_key_w),
      .out_br_tgt_o          (d0_br_tgt_w),
      .out_fetch_fault_o     (d0_fetch_fault_w),
      .next_off_o            (tb_next_off_o),
      .line_done_o           (tb_line_done_o),
      .strad_valid_o         (d0_strad_v_w),
      .strad_bytes_o         (d0_strad_bytes_w),
      .strad_len_o           (d0_strad_len_w),
      .strad_pc_o            (d0_strad_pc_w),
      .strad_pmp_x_ok_o      (d0_strad_pmp_w),
      .repair_valid_o        (d0_repair_v_w),
      .repair_bndry_bits_o   (d0_repair_bits_w)
  );

  // D1-D2 Hierarchical Decoder Pipeline
  logic [LANES-1:0]        d2_valid_w;
  logic [LANES-1:0][111:0] d2_uop_w;
  logic [LANES-1:0][63:0]  d2_pc_w;
  logic [LANES-1:0][1:0]   d2_map_id_w;
  logic [LANES-1:0][7:0]   d2_op_key_w;
  logic [LANES-1:0][2:0]   d2_tos_pop_w;
  logic [LANES-1:0][1:0]   d2_tos_push_w;
  logic [LANES-1:0]        d2_mfirst_w, d2_mlast_w;
  logic [LANES-1:0][3:0]   d2_upc_w;
  logic [LANES-1:0]        d2_br_tgt_w;
  logic [LANES-1:0]        d2_is_back_br_w;
  logic [LANES-1:0]        d2_is_br_c;
  logic [LANES-1:0]        d2_is_bail_w, d2_trap_w;
  logic [LANES-1:0][6:0]   d2_bail_cls_w;
  logic [LANES-1:0][7:0]   d2_fault_code_w;
  logic                    d2_busy_w;
  logic [63:0]             hk_tpl_data_w;
  logic                    hk_tpl_written_w;
  logic                    d2_out_ready_c;

  /* verilator lint_off UNUSEDSIGNAL */
  logic [LANES-1:0][63:0]  d2_imm64_w;
  logic [LANES-1:0][31:0]  d2_aux_imm_w;
  logic [LANES-1:0][3:0]   d2_vlen_w;
  logic [LANES-1:0]        d2_voob_w;
  logic [LANES-1:0]        d2_arch_pc_wr_w, d2_arch_pc_rd_w;
  /* verilator lint_on UNUSEDSIGNAL */

  logic [LANES-1:0]        ms_pred_en_w;
  logic [LANES-1:0][3:0]   ms_pred_cond_w;
  logic [LANES-1:0]        ms_pred_pol_w;
  logic [LANES-1:0]        ms_bd_slot_w;
  logic [LANES-1:0]        ms_bd_ill_w;
  logic [LANES-1:0]        ms_lane_acc_w;
  logic [LANES-1:0][2:0]   ms_lane_tos_head_w;

  mosaic_chimera_d1_d2_pipe_v32 #(
      .PROFILE_NANO (PROFILE_NANO),
      .LANES        (LANES),
      .LUT_MAPS     (LUT_MAPS),
      .CAM_ENTRIES  (CAM_ENTRIES),
      .TPL_DEPTH    (TPL_DEPTH)
  ) u_d1_d2 (
      .clk_i                 (clk_i),
      .rst_n_i               (rst_n_i),
      .flush_i               (flush_i),
      .tables_clear_i        (pc_tables_clear_w),
      .pack_ready_i          (pc_pack_ready_w),
      .dyn_bailout_en_i      (mode_csr_c.dyn_bailout_en && !mode_csr_c.rt_deterministic),
      .guest_sp_reg_i        (eff_sp_reg_c),
      .guest_fp_reg_i        (eff_fp_reg_c),
      .map_tpl_page_base_i   (pack_map_base_q.map_page_base),
      .cam_hi_byte4_en_i     (pack_mode_def_q.cam_hi_byte4_en),
      .tier0_we_i            (pc_tier0_we_w),
      .tier0_idx_i           (pc_tier0_idx_w),
      .tier0_wdata_i         (pc_tier0_wdata_w),
      .tier1_we_i            (pc_tier1_we_w),
      .tier1_hi_i            (pc_tier1_hi_w),
      .tier1_idx_i           (pc_tier1_idx_w),
      .tier1_wdata_i         (pc_tier1_wdata_w),
      .fmt_we_i              (pc_fmt_we_w),
      .fmt_hi_i              (pc_fmt_hi_w),
      .fmt_idx_i             (pc_fmt_idx_w),
      .fmt_wdata_i           (pc_fmt_wdata_w),
      .regmap_we_i           (pc_regmap_we_w),
      .regmap_idx_i          (pc_regmap_idx_w),
      .regmap_wdata_i        (pc_regmap_wdata_w),
      .tpl_we_i              (pc_tpl_we_w),
      .tpl_addr_i            (pc_tpl_addr_w),
      .tpl_wdata_i           (pc_tpl_wdata_w),
      .tpl_written_bitmap_i  (pc_tpl_written_w),
      .hook_tpl_rd_en_i      (seq_active_w),
      .hook_tpl_rd_addr_i    (seq_tpl_addr_w),
      .hook_tpl_rd_data_o    (hk_tpl_data_w),
      .hook_tpl_rd_written_o (hk_tpl_written_w),
      .in_valid_i            (d0_resp_v_w ? d0_valid_w : '0),
      .in_pc_i               (d0_pc_w),
      .in_len_i              (d0_len_w),
      .in_pfx_len_i          (d0_pfx_len_w),
      .in_bytes_i            (d0_bytes_w),
      .in_post_pfx_bytes_i   (d0_post_bytes_w),
      .in_map_id_i           (d0_map_id_w),
      .in_pfx_flags_i        (d0_pfx_flags_w),
      .in_op_key_i           (d0_op_key_w),
      // P0-TOP-3: pred/bd are evaluated & stamped at Stage D2 (same phase as d2_valid_w!)
      .in_pred_en_i          ('0),
      .in_pred_cond_i        ('0),
      .in_pred_pol_i         ('0),
      .in_bd_slot_i          ('0),
      .in_br_tgt_i           (d0_br_tgt_w),
      .in_fetch_fault_i      (d0_fetch_fault_w),
      .in_ready_o            (d1_in_ready_w),
      .out_ready_i           (d2_out_ready_c),
      .out_accept_mask_i     (ms_lane_acc_w),
      .out_valid_o           (d2_valid_w),
      .out_uop_o             (d2_uop_w),
      .out_pc_o              (d2_pc_w),
      .out_map_id_o          (d2_map_id_w),
      .out_op_key_o          (d2_op_key_w),
      .out_imm64_o           (d2_imm64_w),
      .out_aux_imm_o         (d2_aux_imm_w),
      .out_varint_len_o      (d2_vlen_w),
      .out_varint_oob_o      (d2_voob_w),
      .out_tos_pop_o         (d2_tos_pop_w),
      .out_tos_push_o        (d2_tos_push_w),
      .out_mfirst_o          (d2_mfirst_w),
      .out_mlast_o           (d2_mlast_w),
      .out_upc_o             (d2_upc_w),
      .out_br_tgt_o          (d2_br_tgt_w),
      .out_is_arch_pc_wr_o   (d2_arch_pc_wr_w),
      .out_is_arch_pc_rd_o   (d2_arch_pc_rd_w),
      .out_is_back_br_o      (d2_is_back_br_w),
      .out_is_bailout_o      (d2_is_bail_w),
      .out_bail_class_o      (d2_bail_cls_w),
      .out_trap_o            (d2_trap_w),
      .out_fault_code_o      (d2_fault_code_w),
      .busy_o                (d2_busy_w)
  );

  // Microstate Engine (ToS Window + 65b SP_BOUND + C5 Extracted-Key + Safepoint + BTC)
  logic        dyn_bail_flush_tos_w;
  logic [63:0] ms_guest_sp_cur_w;
  logic        ms_sf_valid_w, ms_sf_is_store_w;
  logic [5:0]  ms_sf_reg_w, ms_sf_sp_reg_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] ms_sf_addr_w;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [3:0]  ms_sf_cnt_w;
  logic               nano_sf_sp_pend_q;
  logic [5:0]         nano_sf_sp_reg_q;
  logic signed [31:0] nano_sf_sp_delta_q;
  logic [63:0]        nano_sf_pc_q;
  logic        ms_uoc_fast_ok_w;
  logic        nuoc_raw_match_w;
  logic [11:0] nuoc_raw_hdr_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [LANES-1:0] ms_is_br_w;
  logic             ms_uoc_need_fill_w, ms_uoc_need_spill_w;
  logic             ms_btc_hit_w;
  logic [63:0]      ms_btc_tgt_w;
  /* verilator lint_on UNUSEDSIGNAL */

  for (genvar gl_br = 0; gl_br < int'(LANES); gl_br = gl_br + 1) begin : g_d2_br_flag
    assign d2_is_br_c[gl_br] = d2_valid_w[gl_br] && !d2_trap_w[gl_br] && !d2_is_bail_w[gl_br] &&
                               (d2_uop_w[gl_br][2:0] == V32_CLS_BRANCH);
  end

  mosaic_chimera_microstate_v32 #(
      .PROFILE_NANO (PROFILE_NANO),
      .LANES        (LANES),
      .K_TOS        (K_TOS)
  ) u_microstate (
      .clk_i                  (clk_i),
      .rst_n_i                (rst_n_i),
      .flush_i                (flush_i),
      .advance_i              (downstream_ready_c && !seq_active_w && !hk_precheck_fail_c && !nano_sf_sp_pend_q),
      .pack_id_i              (mode_csr_c.pack_id),
      .asid_i                 (asid_i),
      .vmid_i                 (vmid_i),
      .patch_inv_i            (combined_patch_inv_c),
      .tos_en_i               (mode_csr_c.tos_en),
      .has_delay_slot_i       (mode_csr_c.has_delay_slot),
      .sp_bound_en_i          (mode_csr_c.sp_bound_en),
      .sp_bound_split32_i     (mode_csr_c.sp_bound_split32),
      .sp_lo_bound_i          (csr_sp_lo_bound_i),
      .sp_hi_bound_i          (csr_sp_hi_bound_i),
      .guest_sp_reg_i         (eff_sp_reg_c),
      .guest_sp_val_i         (guest_sp_val_i),
      .guest_sp_sync_we_i     (guest_sp_sync_we_i),
      .ustate_csr_we_i        (csr_ustate_we_i),
      .ustate_csr_wdata_i     (csr_ustate_wdata_i),
      .ext_upc_i              (seq_upc_w),
      .ext_in_hook_seq_i      (seq_is_hook_w),
      .ext_hook_idx_i         (seq_hook_idx_w),
      .ustate_csr_o           (csr_ustate_o),
      .ckpt_save_i            (ckpt_save_i),
      .ckpt_save_id_i         (ckpt_save_id_i),
      .ckpt_restore_i         (ckpt_restore_i),
      .ckpt_restore_id_i      (ckpt_restore_id_i),
      .safepoint_en_i         (mode_csr_c.safepoint_en),
      .irq_pend_i             (irq_pend_i),
      .gc_safepoint_req_i     (gc_safepoint_req_i),
      .wdt_quota_en_i         (wdt_quota_en_i),
      .wdt_reload_we_i        (wdt_reload_we_i),
      .wdt_reload_val_i       (wdt_reload_val_i),
      .safepoint_pend_o       (safepoint_pend_o),
      .safepoint_fire_o       (safepoint_fire_o),
      .bail_flush_tos_req_i   (dyn_bail_flush_tos_w),
      .sf_ack_i               (downstream_ready_c && !seq_active_w && !hk_precheck_fail_c && !nano_sf_sp_pend_q),
      .lane_valid_i           (d2_valid_w),
      .lane_map_id_i          (d2_map_id_w),
      .lane_op_key_i          (d2_op_key_w),
      .lane_tos_pop_i         (d2_tos_pop_w),
      .lane_tos_push_i        (d2_tos_push_w),
      .lane_force_tos_flush_i (d2_is_bail_w),
      .lane_is_branch_i       (d2_is_br_c),
      .lane_is_back_br_i      (d2_is_back_br_w),
      .uoc_hit_fire_i         (nuoc_raw_match_w),
      .uoc_tos_hdr_i          (nuoc_raw_hdr_w),
      .uoc_tos_fast_ok_o      (ms_uoc_fast_ok_w),
      .uoc_tos_need_fill_o    (ms_uoc_need_fill_w),
      .uoc_tos_need_spill_o   (ms_uoc_need_spill_w),
      .lane_accepted_mask_o   (ms_lane_acc_w),
      .out_lane_tos_head_o    (ms_lane_tos_head_w),
      .out_is_branch_o        (ms_is_br_w),
      .out_pred_en_o          (ms_pred_en_w),
      .out_pred_cond_o        (ms_pred_cond_w),
      .out_pred_pol_o         (ms_pred_pol_w),
      .out_bd_slot_o          (ms_bd_slot_w),
      .out_bd_illegal_slot_o  (ms_bd_ill_w),
      .tos_head_o             (tos_head_o),
      .tos_depth_o            (tos_depth_o),
      .guest_sp_cur_o         (ms_guest_sp_cur_w),
      .spill_fill_valid_o     (ms_sf_valid_w),
      .spill_fill_is_store_o  (ms_sf_is_store_w),
      .spill_fill_reg_o       (ms_sf_reg_w),
      .spill_fill_sp_reg_o    (ms_sf_sp_reg_w),
      .spill_fill_addr_o      (ms_sf_addr_w),
      .spill_fill_cnt_o       (ms_sf_cnt_w),
      .sp_trap_valid_o        (sp_trap_valid_o),
      .sp_trap_cause_o        (sp_trap_cause_o),
      .btc_inv_i              (pc_tables_clear_w),
      .btc_lk_hit_o           (ms_btc_hit_w),
      .btc_lk_tgt_pc_o        (ms_btc_tgt_w)
  );

  // Dynamic Script Engine (TAG_CFG0..3 + Micro-IC + BAILOUT_HELPER + CHIMERA.RESUME)
  /* verilator lint_off UNUSEDSIGNAL */
  logic        dyn_bail_req_w;
  logic [11:0] dyn_ic_slot_w;
  logic [63:0] dyn_ic_shape_addr_w;
  logic [31:0] dyn_pmu_ic_hits_w, dyn_pmu_ic_misses_w, dyn_pmu_bailouts_w;
  /* verilator lint_on UNUSEDSIGNAL */

  mosaic_chimera_dyn_engine_v32 #(
      .PROFILE_NANO (PROFILE_NANO),
      .IC_ENTRIES   (IC_ENTRIES),
      .IC_WAYS      (IC_WAYS),
      .IC_EN_HW     (IC_EN_HW)
  ) u_dyn_engine (
      .clk_i                (clk_i),
      .rst_n_i              (rst_n_i),
      .flush_i              (flush_i),
      .pack_id_i            (mode_csr_c.pack_id),
      .saved_pack_id_i      (mode_csr_c.saved_pack_id),
      .asid_i               (asid_i),
      .vmid_i               (vmid_i),
      .pack_ready_i         (pc_pack_ready_w),
      .dyn_bailout_en_i     (mode_csr_c.dyn_bailout_en),
      .rt_deterministic_i   (mode_csr_c.rt_deterministic),
      .ic_en_i              (mode_csr_c.ic_en),
      .sp_bound_en_i        (mode_csr_c.sp_bound_en),
      .sp_bound_split32_i   (mode_csr_c.sp_bound_split32),
      .sp_lo_bound_i        (csr_sp_lo_bound_i),
      .sp_hi_bound_i        (csr_sp_hi_bound_i),
      .patch_inv_i          (combined_patch_inv_c),
      .cfg_we_i             (pc_tag_ic_we_w),
      .cfg_idx_i            (pc_tag_ic_idx_w),
      .cfg_wdata_i          (pc_tag_ic_wdata_w),
      .vm_ctx_csr_i         (csr_vm_ctx_i),
      .helper_base_csr_i    (csr_helper_base_i),
      .helper_base_csr_we_i (csr_helper_base_we_i),
      .ic_fill_we_i         (csr_ic_fill_we_i),
      .ic_fill_data_i       (csr_ic_fill_data_i),
      .ic_inv_i             (csr_ic_inv_i || pc_tables_clear_w),
      .req_valid_i          (dyn_req_valid_i),
      .req_dyn_op_i         (dyn_req_op_i),
      .req_subop_i          (dyn_req_subop_i),
      .req_tag_cfg_id_i     (dyn_req_tag_cfg_i),
      .req_bail_class_i     (dyn_req_bail_cls_i),
      .req_guest_pc_i       (dyn_req_gpc_i),
      .req_raw_imm_i        (dyn_req_imm_i),
      .req_rs1_val_i        (dyn_req_rs1_i),
      .req_rs2_val_i        (dyn_req_rs2_i),
      .req_ic_key_atom_i    (dyn_req_ic_atom_i),
      .tos_depth_i          (tos_depth_o),
      .guest_sp_i           (ms_guest_sp_cur_w),
      .resp_valid_o         (dyn_resp_valid_o),
      .resp_rd_we_o         (dyn_resp_rd_we_o),
      .resp_rd_val_o        (dyn_resp_rd_val_o),
      .ic_hit_o             (dyn_ic_hit_o),
      .ic_slot_idx_o        (dyn_ic_slot_w),
      .ic_shape_addr_o      (dyn_ic_shape_addr_w),
      .ic_prop_addr_o       (dyn_ic_prop_addr_o),
      .bail_req_o           (dyn_bail_req_w),
      .bail_flush_tos_o     (dyn_bail_flush_tos_w),
      .bail_jump_fire_o     (dyn_bail_jump_fire_o),
      .bail_class_o         (dyn_bail_class_o),
      .bail_target_pc_o     (dyn_bail_target_pc_o),
      .bail_abi_a0_ctx_o    (dyn_bail_a0_ctx_o),
      .bail_abi_a1_gpc_o    (dyn_bail_a1_gpc_o),
      .bail_abi_a2_imm_o    (dyn_bail_a2_imm_o),
      .bail_abi_a3_gsp_o    (dyn_bail_a3_gsp_o),
      .resume_fire_o        (dyn_resume_fire_o),
      .resume_pack_id_o     (dyn_resume_pack_id_o),
      .resume_next_pc_o     (dyn_resume_next_pc_o),
      .resume_new_sp_o      (dyn_resume_new_sp_o),
      .trap_valid_o         (dyn_trap_valid_o),
      .trap_cause_o         (dyn_trap_cause_o),
      .pmu_ic_hits_o        (dyn_pmu_ic_hits_w),
      .pmu_ic_misses_o      (dyn_pmu_ic_misses_w),
      .pmu_bailouts_o       (dyn_pmu_bailouts_w)
  );

  // ==========================================================================
  // 5. Optional SKU-Parameterized Nano UOC (0 / 4 / 8 / 16 KiB, 0 Victim FFs!)
  // ==========================================================================
  if (PROFILE_NANO && (NANO_UOC_KB > 0)) begin : g_nano_sku_uoc
    // 256 entries (4 KB), 512 entries (8 KB), or 1024 entries (16 KB)
    localparam int unsigned NUOC_ENTRIES = (NANO_UOC_KB <= 4) ? 256 :
                                           ((NANO_UOC_KB <= 8) ? 512 : 1024);
    localparam int unsigned NUOC_IDX_W   = $clog2(NUOC_ENTRIES);

    // P0-TOP-2: Bijective rev(hi) ^ hi XOR index starting at pc[0] (supports 1B odd bytecodes!)
    function automatic logic [NUOC_IDX_W-1:0] nuoc_hash_idx(input logic [2*NUOC_IDX_W-1:0] pc_lo);
      logic [NUOC_IDX_W-1:0] lo, hi, rev_hi;
      lo = pc_lo[0 +: NUOC_IDX_W];
      hi = pc_lo[NUOC_IDX_W +: NUOC_IDX_W];
      for (int unsigned b = 0; b < NUOC_IDX_W; b = b + 1) begin
        rev_hi[b] = hi[NUOC_IDX_W - 1 - b];
      end
      return lo ^ hi ^ rev_hi;
    endfunction

    logic [NUOC_ENTRIES-1:0]       nuoc_valid_q;
    logic [7:0]                    nuoc_vmid_q  [0:NUOC_ENTRIES-1];
    logic [7:0]                    nuoc_asid_q  [0:NUOC_ENTRIES-1];
    logic [7:0]                    nuoc_pack_q  [0:NUOC_ENTRIES-1];
    logic [7:0]                    nuoc_epoch_q [0:NUOC_ENTRIES-1];
    logic [63:0]                   nuoc_tag_q   [0:NUOC_ENTRIES-1];
    logic [111:0]                  nuoc_uop_q   [0:NUOC_ENTRIES-1];
    logic [3:0]                    nuoc_glen_q  [0:NUOC_ENTRIES-1];
    logic [11:0]                   nuoc_thdr_q  [0:NUOC_ENTRIES-1];

    logic [NUOC_IDX_W-1:0] lk_idx_c, rf_idx_c;
    logic                  nuoc_tag_match_c;
    logic                  nuoc_way_locked_c;

    assign lk_idx_c          = nuoc_hash_idx(nano_uoc_lk_pc_i[2*NUOC_IDX_W-1:0]);
    assign rf_idx_c          = nuoc_hash_idx(d2_pc_w[0][2*NUOC_IDX_W-1:0]);
    assign nuoc_tag_match_c  = nano_uoc_lk_valid_i && nano_uoc_lk_pmp_x_i &&
                               !mode_csr_c.uoc_dis && in_guest_mode_c && pc_pack_ready_w &&
                               !bp_smc_inv_valid_i &&
                               nuoc_valid_q[lk_idx_c] &&
                               (nuoc_vmid_q[lk_idx_c]  == vmid_i) &&
                               (nuoc_asid_q[lk_idx_c]  == asid_i) &&
                               (nuoc_pack_q[lk_idx_c]  == mode_csr_c.pack_id) &&
                               (nuoc_epoch_q[lk_idx_c] == pc_patch_epoch_w) &&
                               (nuoc_tag_q[lk_idx_c]   == nano_uoc_lk_pc_i);
    assign nuoc_way_locked_c = mode_csr_c.uoc_way_lock_mask[0] && nuoc_valid_q[rf_idx_c];

    // P0-TOP-6(a): Drive raw tag match & ToS header into u_microstate so spill/fill runs
    // first when needed, and gate external nano_uoc_hit_o strictly with ms_uoc_fast_ok_w!
    logic nuoc_safe_hit_c;
    assign nuoc_raw_match_w   = nuoc_tag_match_c;
    assign nuoc_raw_hdr_w     = nuoc_tag_match_c ? nuoc_thdr_q[lk_idx_c] : 12'd0;
    assign nuoc_safe_hit_c    = nuoc_tag_match_c && ms_uoc_fast_ok_w &&
                                !seq_active_w && !dyn_bail_flush_tos_w && !safepoint_fire_o;
    assign nano_uoc_hit_o     = nuoc_safe_hit_c;
    assign nano_uoc_uop_o     = nuoc_safe_hit_c ? nuoc_uop_q[lk_idx_c]  : 112'd0;
    assign nano_uoc_glen_o    = nuoc_safe_hit_c ? nuoc_glen_q[lk_idx_c] : 4'd0;
    assign nano_uoc_tos_hdr_o = nuoc_safe_hit_c ? nuoc_thdr_q[lk_idx_c] : 12'd0;

    always_ff @(posedge clk_i) begin : ff_nano_uoc
      if (!rst_n_i || combined_patch_inv_c || pc_tables_clear_w || bp_smc_inv_valid_i) begin
        nuoc_valid_q <= '0;
      end else if (d2_valid_w[0] && d2_out_ready_c && ms_lane_acc_w[0] &&
                   !d2_trap_w[0] && !d2_is_bail_w[0] &&
                   d2_mfirst_w[0] && d2_mlast_w[0] && !mode_csr_c.uoc_dis &&
                   !nuoc_way_locked_c) begin
        v32_uoc_tos_hdr_t hdr_rf;
        logic signed [3:0] net_d;
        net_d                        = $signed({2'b00, d2_tos_push_w[0]}) - $signed({1'b0, d2_tos_pop_w[0]});
        hdr_rf.min_tos_depth         = {1'b0, d2_tos_pop_w[0]};
        // P0-TOP-6(a): exact net push headroom avoids spurious spills when pop >= push!
        hdr_rf.max_tos_push_headroom = (net_d > 4'sd0) ? net_d[3:0] : 4'd0;
        hdr_rf.net_tos_delta         = net_d;
        nuoc_valid_q[rf_idx_c] <= 1'b1;
        nuoc_vmid_q[rf_idx_c]  <= vmid_i;
        nuoc_asid_q[rf_idx_c]  <= asid_i;
        nuoc_pack_q[rf_idx_c]  <= mode_csr_c.pack_id;
        nuoc_epoch_q[rf_idx_c] <= pc_patch_epoch_w;
        nuoc_tag_q[rf_idx_c]   <= d2_pc_w[0];
        nuoc_uop_q[rf_idx_c]   <= d2_uop_w[0];
        nuoc_glen_q[rf_idx_c]  <= d2_uop_w[0][57:54];
        nuoc_thdr_q[rf_idx_c]  <= hdr_rf;
      end
    end
  end else begin : g_no_nano_uoc
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_nuoc;
    assign unused_nuoc = nano_uoc_lk_valid_i ^ (^nano_uoc_lk_pc_i) ^ nano_uoc_lk_pmp_x_i ^ ms_uoc_fast_ok_w;
    /* verilator lint_on UNUSEDSIGNAL */
    assign nuoc_raw_match_w   = 1'b0;
    assign nuoc_raw_hdr_w     = 12'd0;
    assign nano_uoc_hit_o     = 1'b0;
    assign nano_uoc_uop_o     = 112'd0;
    assign nano_uoc_glen_o    = 4'd0;
    assign nano_uoc_tos_hdr_o = 12'd0;
  end

  // ==========================================================================
  // 6. Merge Hook Inline Sequence, Spill/Fill, & D2 Stream -> (D3) -> Elastic Q
  // ==========================================================================
  logic [LANES-1:0]        pre_q_valid_c;
  logic [LANES-1:0][111:0] pre_q_uop_c;
  logic [LANES-1:0][63:0]  pre_q_pc_c;
  logic [LANES-1:0][15:0]  pre_q_meta_c;

  // #982: Resolve Slot-0 native host instruction fields (rd/rs1/rs2/imm12) using exact
  // template rd_src/rs1_src/rs2_src/imm_sel decode matching d1_d2_pipe_v32!
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [111:0] build_hook_uop(
      input logic [63:0] raw_tpl,
      input logic [31:0] orig_insn,
      input logic [63:0] orig_pc,
      input logic [5:0]  sp_reg,
      input logic [5:0]  fp_reg,
      input logic [3:0]  upc4,
      input logic        valid_written
  );
    v32_tpl_word_t t;
    logic [111:0]  u;
    logic [5:0]    f_rd, f_rs1, f_rs2;
    logic [5:0]    u_rd, u_rs1, u_rs2;
    logic [63:0]   raw_imm64, eff_imm64;
    t         = v32_tpl_word_t'(raw_tpl);
    u         = 112'd0;
    f_rd      = {1'b0, orig_insn[11:7]};
    f_rs1     = {1'b0, orig_insn[19:15]};
    f_rs2     = {1'b0, orig_insn[24:20]};
    raw_imm64 = {52'd0, orig_insn[31:20]};

    case (t.rd_src)
      3'd0:    u_rd = 6'd0;
      3'd1:    u_rd = f_rd;
      3'd2:    u_rd = f_rs1;
      3'd3:    u_rd = t.fix_a;
      3'd4:    u_rd = V32_TOS_TOK_PUSH0;
      3'd5:    u_rd = t.fix_b;
      3'd6:    u_rd = f_rs2;
      default: u_rd = V32_TOS_TOK_TOP0;
    endcase

    case (t.rs1_src)
      3'd0:    u_rs1 = 6'd0;
      3'd1:    u_rs1 = f_rs1;
      3'd2:    u_rs1 = f_rd;
      3'd3:    u_rs1 = t.fix_a;
      3'd4:    u_rs1 = V32_TOS_TOK_TOP0;
      3'd5:    u_rs1 = t.fix_b;
      3'd6:    u_rs1 = f_rs2;
      default: u_rs1 = t.reg_ctx_sel ? fp_reg : sp_reg;
    endcase

    case (t.rs2_src)
      3'd0:    u_rs2 = 6'd0;
      3'd1:    u_rs2 = f_rs2;
      3'd2:    u_rs2 = f_rd;
      3'd3:    u_rs2 = t.fix_a;
      3'd4:    u_rs2 = V32_TOS_TOK_TOP1;
      3'd5:    u_rs2 = t.fix_b;
      3'd6:    u_rs2 = f_rs1;
      default: u_rs2 = V32_TOS_TOK_TOP0;
    endcase

    case (t.imm_sel)
      3'd0:    eff_imm64 = 64'd0;
      3'd1:    eff_imm64 = raw_imm64;
      3'd2:    eff_imm64 = {{56{t.fix_imm8[7]}}, t.fix_imm8};
      3'd3:    eff_imm64 = {56'd0, t.fix_imm8};
      3'd4:    eff_imm64 = orig_pc + 64'd4 + raw_imm64;
      3'd5:    eff_imm64 = raw_imm64 << 12;
      3'd6:    eff_imm64 = raw_imm64 << 1;
      default: eff_imm64 = raw_imm64 << 2;
    endcase

    if (valid_written) begin
      u[2:0]     = t.uop_cls;
      u[8:3]     = t.uop_op;
      u[14:9]    = u_rd;
      u[20:15]   = u_rs1;
      u[26:21]   = u_rs2;
      u[33]      = t.use_imm;
      u[35:34]   = t.dom;
      u[37:36]   = t.flag_or_tcfg;
      u[38]      = t.is_fp64_req;
      u[39]      = t.wr_aux6;
      u[40]      = t.rd_aux6;
      u[41]      = t.is_amo;
      u[42]      = t.is_linmem;
      u[43]      = t.ztso;
      u[45:44]   = t.msz_or_subop[1:0];
      u[46]      = t.is_dyn_uop;
      u[47]      = t.wr_rd;
      u[57:54]   = 4'd4;
      u[61:58]   = t.msz_or_subop;
      u[63:62]   = 2'b01;
      u[95:64]   = eff_imm64[31:0];
      u[96]      = eff_imm64[32];
      u[103:97]  = t.fix_imm8[6:0];
      u[107:104] = upc4;
      u[108]     = 1'b1;
      u[109]     = 1'b1;
    end else begin
      u[2:0]     = V32_CLS_SYSTEM;
      u[108]     = 1'b1;
      u[109]     = 1'b1;
    end
    return u;
  endfunction

  // P0-W2-TOS-1: Standard architectural ToS spill/fill uops directly executable by
  // any host backend (`exec_uop` / `mcu_core_top` / W4 Omni):
  //   - Memory uop (`is_tos_sf = u[110] = 1`): `SD tos_gpr, disp(sp_gpr)` / `LD tos_gpr, disp(sp_gpr)`
  //     using signed relative displacement `disp_i` (`-8`/`-16` on spill, `0`/`+8` on fill),
  //     NEVER double-adding absolute `sf_addr` to `GPR[sp_gpr]`!
  //   - Paired architectural SP update uop (`is_tos_sf = u[110] = 0`): `ADDI sp_gpr, sp_gpr, delta`
  //     (`-8`/`-16` on spill, `+8`/`+16` on fill) emitted automatically on multi-lane Omni AND on
  //     1-lane Nano (phase 1 of 2-cycle micro-sequence) so `GPR[sp_gpr]` always stays bit-exact
  //     with `u_microstate.guest_sp_q` across standard backends & 4-CSR RTOS task switches!
  function automatic logic [111:0] build_tos_sf_uop(
      input logic               is_store,
      input logic [5:0]         tos_gpr,
      input logic [5:0]         sp_gpr,
      input logic signed [31:0] disp32
  );
    logic [111:0] u;
    u          = 112'd0;
    u[2:0]     = is_store ? V32_CLS_STORE : V32_CLS_LOAD;
    u[14:9]    = is_store ? 6'd0 : tos_gpr;
    u[20:15]   = sp_gpr;
    u[26:21]   = is_store ? tos_gpr : 6'd0;
    u[33]      = 1'b1;
    u[47]      = !is_store;
    u[61:58]   = 4'd3; // 64-bit DW (SD / LD)
    u[95:64]   = disp32;
    u[96]      = disp32[31];
    u[110]     = 1'b1;
    return u;
  endfunction

  function automatic logic [111:0] build_tos_sp_add_uop(
      input logic [5:0]         sp_gpr,
      input logic signed [31:0] delta32
  );
    logic [111:0] u;
    u          = 112'd0;
    u[2:0]     = V32_CLS_ALU;
    u[8:3]     = 6'd0; // ADDI
    u[14:9]    = sp_gpr;
    u[20:15]   = sp_gpr;
    u[33]      = 1'b1;
    u[47]      = 1'b1;
    u[95:64]   = delta32;
    u[96]      = delta32[31];
    u[110]     = 1'b0;
    return u;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // P0-W2-TOS-1: On 1-lane Nano (`LANES == 1`), emit spill/fill as a 2-uop atomic sequence:
  //   Cycle 0 (`nano_sf_sp_pend_q == 0`): `SD/LD tos_gpr, (-8 / 0)(sp_gpr)` (u[110]=1)
  //   Cycle 1 (`nano_sf_sp_pend_q == 1`): `ADDI sp_gpr, sp_gpr, (-8 / +8)`   (u[110]=0)
  // `u_microstate.sf_ack_i` pulses on Cycle 0 so `tos_depth`/`guest_sp_q` advance once, while
  // `d2_out_ready_c` & `ms_advance` stay held across Cycle 1 so the ADDI commits cleanly before
  // any subsequent guest uop! On multi-lane Omni (`LANES >= 4`), `SD/LD` + optional 2nd `SD/LD`
  // + `ADDI sp_gpr, sp_gpr, delta` emit together in 1 single cycle!
  always_ff @(posedge clk_i) begin : ff_nano_sf_sp
    if (!rst_n_i || flush_i) begin
      nano_sf_sp_pend_q  <= 1'b0;
      nano_sf_sp_reg_q   <= 6'd2;
      nano_sf_sp_delta_q <= 32'sd0;
      nano_sf_pc_q       <= 64'd0;
    end else if ((LANES == 1) && downstream_ready_c && !seq_active_w && !hk_precheck_fail_c) begin
      if (nano_sf_sp_pend_q) begin
        nano_sf_sp_pend_q <= 1'b0;
      end else if (ms_sf_valid_w) begin
        nano_sf_sp_pend_q  <= 1'b1;
        nano_sf_sp_reg_q   <= ms_sf_sp_reg_w;
        nano_sf_sp_delta_q <= ms_sf_is_store_w ? -32'sd8 : 32'sd8;
        nano_sf_pc_q       <= d2_pc_w[0];
      end
    end
  end

  assign d2_out_ready_c = downstream_ready_c && !seq_active_w && !hk_precheck_fail_c &&
                          !ms_sf_valid_w && !nano_sf_sp_pend_q;

  always_comb begin : comb_merge_to_q
    logic         hk_ok;
    logic [111:0] u_res;
    logic         l_trap;
    logic [7:0]   l_fc;
    logic [2:0]   sf_idx2;
    logic [5:0]   sf_reg2;
    hk_ok         = 1'b0;
    u_res         = 112'd0;
    l_trap        = 1'b0;
    l_fc          = V32_FAULT_NONE;
    sf_idx2       = 3'd0;
    sf_reg2       = 6'd0;
    pre_q_valid_c = '0;
    pre_q_uop_c   = '0;
    pre_q_pc_c    = '0;
    pre_q_meta_c  = '0;

    if (hk_precheck_fail_c) begin
      pre_q_valid_c[0] = 1'b1;
      pre_q_uop_c[0]   = build_hook_uop(64'd0, hk_start_insn_c, hk_start_pc_c, eff_sp_reg_c, eff_fp_reg_c, 4'd0, 1'b0);
      pre_q_pc_c[0]    = hk_start_pc_c;
      pre_q_meta_c[0]  = {1'b1, 1'b1, 1'b1, 1'b1, 1'b1, 1'b0, 1'b0, 1'b0, V32_FAULT_UNWRITTEN_ENTRY};
    end else if (seq_active_w) begin
      hk_ok            = hk_tpl_written_w && !(PROFILE_NANO && v32_tpl_uses_fp64(v32_tpl_word_t'(hk_tpl_data_w)));
      pre_q_valid_c[0] = !seq_preempt_ack_w && !irq_pend_i && !fault_pend_i;
      pre_q_uop_c[0]   = build_hook_uop(hk_tpl_data_w, hk_active_insn_q, hk_active_pc_q,
                                        eff_sp_reg_c, eff_fp_reg_c, seq_upc_w, hk_ok);
      pre_q_pc_c[0]    = hk_active_pc_q;
      pre_q_meta_c[0]  = {1'b1, 1'b1, !hk_ok, seq_mfirst_w, seq_mlast_w, seq_base_wb_en_w,
                          1'b0, 1'b0, {4'd0, seq_upc_w}};
    end else if ((LANES == 1) && nano_sf_sp_pend_q) begin
      // Nano Cycle 1: architectural ADDI sp_gpr, sp_gpr, (-8 / +8)
      pre_q_valid_c[0] = 1'b1;
      pre_q_uop_c[0]   = build_tos_sp_add_uop(nano_sf_sp_reg_q, nano_sf_sp_delta_q);
      pre_q_pc_c[0]    = nano_sf_pc_q;
      pre_q_meta_c[0]  = {1'b0, 1'b1, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 8'd1};
    end else if (ms_sf_valid_w) begin
      // P0-W2-TOS-1: Relative [sp_gpr + disp] spill/fill + architectural SP update!
      // Use dynamic loop over `0..LANES-1` so `LANES == 1` (Nano) never emits out-of-range
      // constant indices `[1]`/`[2]` during Verilator/slang/Yosys elaboration!
      sf_idx2 = ms_sf_is_store_w ? (ms_sf_reg_w[2:0] + 3'd1) : (ms_sf_reg_w[2:0] - 3'd1);
      sf_reg2 = v32_resolve_tos_reg({V32_TOS_TOK_PREFIX, sf_idx2}, 3'd0, PROFILE_NANO);
      for (int unsigned l = 0; l < LANES; l = l + 1) begin
        if (l == 0) begin
          pre_q_valid_c[l] = 1'b1;
          pre_q_uop_c[l]   = build_tos_sf_uop(ms_sf_is_store_w, ms_sf_reg_w, ms_sf_sp_reg_w,
                                              ms_sf_is_store_w ? -32'sd8 : 32'sd0);
          pre_q_pc_c[l]    = d2_pc_w[0];
          pre_q_meta_c[l]  = {1'b0, 1'b1, 1'b0, 1'b1, 1'b0, 1'b0, 1'b0, 1'b0, {4'd0, ms_sf_cnt_w}};
        end else if ((l == 1) && (LANES >= 3)) begin
          if (ms_sf_cnt_w >= 4'd2) begin
            pre_q_valid_c[l] = 1'b1;
            pre_q_uop_c[l]   = build_tos_sf_uop(ms_sf_is_store_w, sf_reg2, ms_sf_sp_reg_w,
                                                ms_sf_is_store_w ? -32'sd16 : 32'sd8);
            pre_q_pc_c[l]    = d2_pc_w[0];
            pre_q_meta_c[l]  = {1'b0, 1'b1, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, {4'd0, ms_sf_cnt_w}};
          end else begin
            pre_q_valid_c[l] = 1'b1;
            pre_q_uop_c[l]   = build_tos_sp_add_uop(ms_sf_sp_reg_w, ms_sf_is_store_w ? -32'sd8 : 32'sd8);
            pre_q_pc_c[l]    = d2_pc_w[0];
            pre_q_meta_c[l]  = {1'b0, 1'b1, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, {4'd0, ms_sf_cnt_w}};
          end
        end else if ((l == 2) && (LANES >= 3) && (ms_sf_cnt_w >= 4'd2)) begin
          pre_q_valid_c[l] = 1'b1;
          pre_q_uop_c[l]   = build_tos_sp_add_uop(ms_sf_sp_reg_w, ms_sf_is_store_w ? -32'sd16 : 32'sd16);
          pre_q_pc_c[l]    = d2_pc_w[0];
          pre_q_meta_c[l]  = {1'b0, 1'b1, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, {4'd0, ms_sf_cnt_w}};
        end
      end
    end else begin
      for (int unsigned l = 0; l < LANES; l = l + 1) begin
        u_res        = d2_uop_w[l];
        // P0-TOP-3: Stamp Stage-D2 predication & delay-slot state AND resolve per-lane ToS head!
        u_res[51:48] = ms_pred_cond_w[l];
        u_res[52]    = ms_pred_en_w[l];
        u_res[53]    = ms_pred_pol_w[l];
        u_res[63]    = ms_bd_slot_w[l];
        if (mode_csr_c.tos_en) begin
          u_res[14:9]  = v32_resolve_tos_reg(u_res[14:9],  ms_lane_tos_head_w[l], PROFILE_NANO);
          u_res[20:15] = v32_resolve_tos_reg(u_res[20:15], ms_lane_tos_head_w[l], PROFILE_NANO);
          u_res[26:21] = v32_resolve_tos_reg(u_res[26:21], ms_lane_tos_head_w[l], PROFILE_NANO);
        end
        l_trap           = d2_trap_w[l] || ms_bd_ill_w[l];
        l_fc             = d2_trap_w[l] ? d2_fault_code_w[l] : V32_FAULT_BD_ILLEGAL_SLOT;
        pre_q_valid_c[l] = d2_valid_w[l] && ms_lane_acc_w[l];
        pre_q_uop_c[l]   = u_res;
        pre_q_pc_c[l]    = d2_pc_w[l];
        pre_q_meta_c[l]  = {1'b0, d2_br_tgt_w[l], l_trap, d2_mfirst_w[l], d2_mlast_w[l],
                            1'b0, d2_is_bail_w[l], d2_br_tgt_w[l],
                            l_trap ? l_fc :
                            (d2_is_bail_w[l] ? {1'b0, d2_bail_cls_w[l]} : {4'd0, d2_upc_w[l]})};
      end
    end
  end

  // Optional Shared D3 Macro-Fuser on Omni (LANES == 4), strictly suppressed across
  // hooked instructions (`meta[15:14]`), traps (`meta[13]`), bailouts (`meta[9]`),
  // AND CFG branch targets (`meta[8]`)!
  logic [LANES-1:0]        eq_in_valid_c;
  logic [LANES-1:0][111:0] eq_in_uop_c;
  logic [LANES-1:0][63:0]  eq_in_pc_c;
  logic [LANES-1:0][15:0]  eq_in_meta_c;

  if (!PROFILE_NANO && (LANES == 4)) begin : g_omni_d3
    logic any_d3_barrier_c;
    logic d3_in_ready_w;
    logic [3:0]        d3_out_v_w;
    logic [3:0][111:0] d3_out_uop_w;
    logic [3:0][63:0]  d3_out_pc_w;
    logic [3:0]        d3_out_mf_w, d3_out_ml_w, d3_out_trap_w;
    logic [3:0][15:0]  d3_cmp_meta_c;
    logic [3:0][15:0]  d3_meta_q;
    logic              d3_fused_mode_q;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [3:0]        d3_out_fused_w;
    logic [3:0][3:0]   d3_out_secdelta_w;
    logic [2:0]        d3_out_slot_w;
    logic [1:0]        d3_fused_cnt_w, d3_elided_cnt_w;
    /* verilator lint_on UNUSEDSIGNAL */

    assign downstream_ready_c = d3_in_ready_w;

    always_comb begin : comb_d3_bar
      logic [1:0] wr_p;
      any_d3_barrier_c = 1'b0;
      d3_cmp_meta_c    = '0;
      wr_p             = 2'd0;
      for (int unsigned l = 0; l < 4; l = l + 1) begin
        if (pre_q_valid_c[l]) begin
          if (pre_q_meta_c[l][15] || pre_q_meta_c[l][14] ||
              pre_q_meta_c[l][13] || pre_q_meta_c[l][9]  || pre_q_meta_c[l][8]) begin
            any_d3_barrier_c = 1'b1;
          end
          // P1-TOP-5: Left-compact metadata identically to u_d3_fuser when holes exist!
          d3_cmp_meta_c[wr_p] = pre_q_meta_c[l];
          wr_p                = wr_p + 2'd1;
        end
      end
    end

    logic [3:0] d3_in_mf_c, d3_in_ml_c, d3_in_trap_c;
    for (genvar l = 0; l < 4; l = l + 1) begin : g_d3_unpack
      assign d3_in_mf_c[l]   = pre_q_meta_c[l][12];
      assign d3_in_ml_c[l]   = pre_q_meta_c[l][11];
      assign d3_in_trap_c[l] = pre_q_meta_c[l][13];
    end

    mosaic_chimera_d3_fuser #(.LANES(4)) u_d3_fuser (
        .clk_i              (clk_i),
        .rst_n_i            (rst_n_i),
        .flush_i            (flush_i),
        .fuse_en_i          (d3_fuse_en_i && !any_d3_barrier_c),
        .sp_reg_id_i        (eff_sp_reg_c),
        .in_valid_i         (pre_q_valid_c),
        .in_uop_i           (pre_q_uop_c),
        .in_pc_i            (pre_q_pc_c),
        .in_mfirst_i        (d3_in_mf_c),
        .in_mlast_i         (d3_in_ml_c),
        .in_slot_id_i       (seq_active_w ? 3'd0 : 3'd1),
        .in_trap_i          (d3_in_trap_c),
        .in_ready_o         (d3_in_ready_w),
        .out_ready_i        (eq_in_ready_w),
        .out_valid_o        (d3_out_v_w),
        .out_uop_o          (d3_out_uop_w),
        .out_pc_o           (d3_out_pc_w),
        .out_mfirst_o       (d3_out_mf_w),
        .out_mlast_o        (d3_out_ml_w),
        .out_fused_o        (d3_out_fused_w),
        .out_sec_pc_delta_o (d3_out_secdelta_w),
        .out_slot_id_o      (d3_out_slot_w),
        .out_trap_o         (d3_out_trap_w),
        .fused_cnt_o        (d3_fused_cnt_w),
        .elided_cnt_o       (d3_elided_cnt_w)
    );

    always_ff @(posedge clk_i) begin : ff_d3_meta
      if (!rst_n_i || flush_i) begin
        d3_meta_q       <= '0;
        d3_fused_mode_q <= 1'b0;
      end else if (d3_in_ready_w && (|pre_q_valid_c)) begin
        d3_meta_q       <= d3_cmp_meta_c;
        d3_fused_mode_q <= d3_fuse_en_i && !any_d3_barrier_c;
      end
    end

    assign eq_in_valid_c = d3_out_v_w;
    assign eq_in_uop_c   = d3_out_uop_w;
    assign eq_in_pc_c    = d3_out_pc_w;
    for (genvar l = 0; l < 4; l = l + 1) begin : g_d3_repack
      assign eq_in_meta_c[l] = d3_fused_mode_q ?
          {2'b00, d3_out_trap_w[l], d3_out_mf_w[l], d3_out_ml_w[l],
           3'b000, 4'd0, d3_out_uop_w[l][107:104]} :
          {d3_meta_q[l][15:14], d3_out_trap_w[l], d3_out_mf_w[l], d3_out_ml_w[l],
           d3_meta_q[l][10:0]};
    end
  end else begin : g_direct_to_eq
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_d3_en;
    assign unused_d3_en = d3_fuse_en_i;
    /* verilator lint_on UNUSEDSIGNAL */
    assign downstream_ready_c = eq_in_ready_w;
    assign eq_in_valid_c      = pre_q_valid_c;
    assign eq_in_uop_c        = pre_q_uop_c;
    assign eq_in_pc_c         = pre_q_pc_c;
    assign eq_in_meta_c       = pre_q_meta_c;
  end

  // Width-Agnostic Elastic Uop Output Queue (closes CN-P0-03 & CO-P0-06!)
  /* verilator lint_off UNUSEDSIGNAL */
  logic [$clog2(Q_DEPTH+1)-1:0] eq_occ_w;
  logic                         eq_empty_w, eq_full_w;
  /* verilator lint_on UNUSEDSIGNAL */

  mosaic_chimera_elastic_q_v32 #(
      .IN_W    (LANES),
      .OUT_W   (OUT_W),
      .Q_DEPTH (Q_DEPTH),
      .UOP_W   (112),
      .PC_W    (64),
      .META_W  (16)
  ) u_elastic_q (
      .clk_i           (clk_i),
      .rst_n_i         (rst_n_i),
      .flush_i         (flush_i),
      .in_valid_i      (eq_in_valid_c),
      .in_uop_i        (eq_in_uop_c),
      .in_pc_i         (eq_in_pc_c),
      .in_meta_i       (eq_in_meta_c),
      .in_ready_o      (eq_in_ready_w),
      .accept_cnt_i    (out_accept_cnt_i),
      .out_valid_o     (out_valid_o),
      .out_avail_cnt_o (out_avail_cnt_o),
      .out_uop_o       (out_uop_o),
      .out_pc_o        (out_pc_o),
      .out_meta_o      (out_meta_o),
      .occ_o           (eq_occ_w),
      .empty_o         (eq_empty_w),
      .full_o          (eq_full_w)
  );

  // P0-TOP-9(a): Include D0b response, spill/fill (including Nano SP ADDI phase), and Omni D3 output stage in pipe_busy_o!
  assign pipe_busy_o = d0_busy_w || d0_resp_v_w || d2_busy_w || ms_sf_valid_w ||
                       nano_sf_sp_pend_q || (|eq_in_valid_c) || seq_active_w || !eq_empty_w;

endmodule : mosaic_chimera_v32_fe_top

`default_nettype wire
`endif // MOSAIC_CHIMERA_V32_FE_TOP_SV_
