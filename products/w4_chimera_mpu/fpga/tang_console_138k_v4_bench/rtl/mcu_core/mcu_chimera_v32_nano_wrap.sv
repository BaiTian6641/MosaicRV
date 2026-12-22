// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_chimera_v32_nano_wrap.sv -- W1.5 Lake Wingra Chimera-Nano v3.2 Wrapper
// (`products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/rtl/mcu_core/`)
// ============================================================================
// Wraps the exact vendored unified `mosaic_chimera_v32_fe_top` (`PROFILE_NANO=1`)
// for the W1.5 Lake Wingra embedded MCU (`RV64IMACBF + Zba/Zbb/Zbc/Zbs + Zicond`,
// strictly NO FP64 `D` extension -> `FP64_INSNS == 0` enforced by hardware!).
//
// Architectural Upgrades vs Legacy W1.5 v5.6:
//   - Eliminates `CN-P0-01`: 0 hardcoded guest opcodes or legacy decoders (`R01 == 0`).
//   - Eliminates `CN-P0-04`: 0 private `ostack_mem[255]` BSRAM; Virtual K=4 ToS
//     window maps directly onto standard Bank-0 GPRs `x28..x31` with architectural
//     `[guest_sp]` spill/fill guarded by `CSR_CHIM_SP_BOUND` (`EXC_CHIM_STACK_OVF`).
//   - Eliminates `CN-P0-06`: 0 `48 KiB` 16-bank RF, 0 `2,900`-FF Victim Cache,
//     SKU-parameterizable `UOC_KB` in `{0, 4, 8, 16}` KiB!
//   - Eliminates `CN-P0-07`: Full preemptive multi-container RTOS switching via
//     4 compact 64-bit Chimera CSRs (`0x7C0 MODE`, `0x7C7 USTATE`, `0x7C8 SP_BOUND`,
//     `0x7C9 VM_CTX` = 32 B total) + `< 8`-cycle restartable `upc[3:0]` preemption!
//   - Integrates the 16-entry Post-Silicon Errata & Extension Hook CAM directly
//     on native Slot-0 fetches (0-cycle bypass on non-matching native insns,
//     inline `1..8`-uop `TPL_SRAM` patch sequencing, `minstret += 1`, Millicode
//     ROM trap, and M-mode locked `patch_epoch` UOC coherence!).
//
// Strictly R01 == 0, zero latches, zero `$div/$mod`, Verilator `-Wall` and
// `slang --std 1800-2017 -Werror` clean.
// ============================================================================

`ifndef MCU_CHIMERA_V32_NANO_WRAP_SV_
`define MCU_CHIMERA_V32_NANO_WRAP_SV_

`resetall
`default_nettype none

module mcu_chimera_v32_nano_wrap
  import mosaic_chimera_v32_pkg::*;
#(
    parameter int unsigned UOC_KB       = 8, // SKU: 0, 4, 8, or 16 KiB Nano UOC
    parameter int unsigned OUT_W        = 2, // 1 or 2-wide MCU elastic output
    parameter int unsigned Q_DEPTH      = 4, // Elastic queue depth (power-of-2 >= OUT_W)
    parameter bit          IC_EN_HW     = 1'b1,
    parameter bit          ICG_EN       = 1'b1,
    localparam int unsigned OUT_CNT_W   = $clog2(OUT_W + 1)
) (
    input  logic                        clk_i,
    input  logic                        rst_i,
    input  logic                        dft_scan_en_i         = 1'b0,
    input  logic                        flush_i               = 1'b0,
    input  logic                        smc_inv_valid_i       = 1'b0,

    // Privilege, ASID, & 4-CSR RTOS Context Block (0x7C0, 0x7C7, 0x7C8, 0x7C9)
    input  logic [1:0]                  priv_cur_i            = V32_PRIV_M,
    input  logic [7:0]                  asid_i                = 8'd0,
    input  logic [63:0]                 csr_chim_mode_i       = 64'd0,
    input  logic [63:0]                 csr_sp_lo_bound_i     = 64'd0,
    input  logic [63:0]                 csr_sp_hi_bound_i     = 64'd0,
    input  logic [63:0]                 csr_vm_ctx_i          = 64'd0,
    input  logic [63:0]                 csr_helper_base_i     = 64'd0,
    input  logic                        csr_helper_base_we_i  = 1'b0,
    input  logic                        csr_ustate_we_i       = 1'b0,
    input  logic [63:0]                 csr_ustate_wdata_i    = 64'd0,
    output logic [63:0]                 csr_ustate_o,
    input  logic                        csr_ic_fill_we_i      = 1'b0,
    input  logic [63:0]                 csr_ic_fill_data_i    = 64'd0,
    input  logic                        csr_ic_inv_i          = 1'b0,
    input  logic [63:0]                 guest_sp_val_i        = 64'd0,
    input  logic                        guest_sp_sync_we_i    = 1'b0,
    input  logic                        ckpt_save_i           = 1'b0,
    input  logic [1:0]                  ckpt_save_id_i        = 2'd0,
    input  logic                        ckpt_restore_i        = 1'b0,
    input  logic [1:0]                  ckpt_restore_id_i     = 2'd0,
    output logic [4:0]                  eff_sp_reg_o,
    output logic [63:0]                 obj_cfg_o,
    output logic [63:0]                 tag_cfg0_o,
    output logic [63:0]                 tag_cfg1_o,
    output logic [63:0]                 tag_cfg2_o,
    output logic [63:0]                 tag_cfg3_o,
    output logic                        dyn_ic_ptr_ok_o,
    output logic [63:0]                 dyn_ic_shape_addr_o,
    output logic                        dyn_ic_shape_w32_o,

    // Pack v3.2 & Post-Silicon Errata Patch Loader Port (M-mode only)
    input  logic                        macro_inflight_i      = 1'b0,
    input  logic                        cfg_valid_i           = 1'b0,
    input  logic [4:0]                  cfg_op_i              = 5'd0,
    input  logic [10:0]                 cfg_idx_i             = 11'd0,
    input  logic [63:0]                 cfg_data_i            = 64'd0,
    output logic                        cfg_ready_o,
    output logic                        cfg_reject_o,
    input  logic                        xcmd_valid_i          = 1'b0,
    input  logic [2:0]                  xcmd_op_i             = 3'd0,
    input  logic [63:0]                 xcmd_arg_i            = 64'd0,
    output logic                        xcmd_ready_o,
    output logic                        xcmd_ok_o,
    output logic                        xcmd_reject_o,
    output logic [7:0]                  xcmd_fault_code_o,

    // Native Slot-0 Post-Silicon Errata & Extension Hook Port (0-cycle bypass!)
    input  logic                        s0_valid_i            = 1'b0,
    input  logic [31:0]                 s0_insn_i             = 32'd0,
    input  logic [63:0]                 s0_pc_i               = 64'd0,
    input  logic [1:0]                  s0_priv_i             = V32_PRIV_M,
    output logic                        s0_hook_hit_o,
    output logic [1:0]                  s0_hook_action_o,
    output logic                        s0_suppress_d3_o,
    output logic [1:0]                  s0_exec_priv_o,
    output logic                        s0_milli_trap_o,
    output logic [63:0]                 s0_milli_pc_o,
    output logic [1:0]                  s0_milli_priv_o,
    output logic                        hook_seq_active_o,
    output logic [3:0]                  hook_seq_upc_o,
    output logic                        hook_seq_preempt_ack_o,
    output logic                        hook_seq_base_wb_en_o,

    // Interrupt / Fault / Trap-Return / Safepoint Preemption (<= 8 cycles!)
    input  logic                        irq_pend_i            = 1'b0,
    input  logic                        fault_pend_i          = 1'b0,
    input  logic                        trap_ret_i            = 1'b0,
    input  logic                        gc_safepoint_req_i    = 1'b0,
    input  logic                        wdt_quota_en_i        = 1'b0,
    input  logic                        wdt_reload_we_i       = 1'b0,
    input  logic [15:0]                 wdt_reload_val_i      = 16'd0,
    output logic                        safepoint_pend_o,
    output logic                        safepoint_fire_o,
    output logic [3:0]                  irq_preempt_lat_o,

    // 64-bit Streaming XIP Fetch Buffer Input (Zero 1-byte Wishbone reads!)
    input  logic                        xip_fill_valid_i      = 1'b0,
    input  logic [63:0]                 xip_fill_pc_i         = 64'd0,
    input  logic [63:0]                 xip_fill_data_i       = 64'd0,
    input  logic                        xip_fill_pmp_x_ok_i   = 1'b1,
    output logic                        xip_fill_ready_o,
    output logic [4:0]                  xip_sbuf_bytes_o,

    // Nano SKU UOC Lookup Port (0 / 4 / 8 / 16 KiB; 0 Victim-Cache FFs!)
    input  logic                        uoc_lk_valid_i        = 1'b0,
    input  logic [63:0]                 uoc_lk_pc_i           = 64'd0,
    input  logic                        uoc_lk_pmp_x_i        = 1'b1,
    output logic                        uoc_hit_o,
    output logic [111:0]                uoc_uop_o,
    output logic [31:0]                 uoc_insn32_o,
    output logic [3:0]                  uoc_r1_bank_o,
    output logic [3:0]                  uoc_r2_bank_o,
    output logic [3:0]                  uoc_rd_bank_o,
    output logic                        uoc_fp64_blk_o,
    output logic                        uoc_ext_reg_blk_o,
    output logic [3:0]                  uoc_glen_o,
    output logic [11:0]                 uoc_tos_hdr_o,

    // Dynamic Script Engine / Micro-IC Execution & Bailout/Resume Port
    input  logic                        dyn_req_valid_i       = 1'b0,
    input  logic [5:0]                  dyn_req_op_i          = 6'd0,
    input  logic [1:0]                  dyn_req_subop_i       = 2'd0,
    input  logic [1:0]                  dyn_req_tag_cfg_i     = 2'd0,
    input  logic [6:0]                  dyn_req_bail_cls_i    = 7'd0,
    input  logic [63:0]                 dyn_req_gpc_i         = 64'd0,
    input  logic [63:0]                 dyn_req_imm_i         = 64'd0,
    input  logic [63:0]                 dyn_req_rs1_i         = 64'd0,
    input  logic [63:0]                 dyn_req_rs2_i         = 64'd0,
    input  logic [15:0]                 dyn_req_ic_atom_i     = 16'd0,
    output logic                        dyn_resp_valid_o,
    output logic                        dyn_resp_rd_we_o,
    output logic [63:0]                 dyn_resp_rd_val_o,
    output logic                        dyn_ic_hit_o,
    output logic [63:0]                 dyn_ic_prop_addr_o,
    output logic                        dyn_bail_jump_fire_o,
    output logic [63:0]                 dyn_bail_target_pc_o,
    output logic [6:0]                  dyn_bail_class_o,
    output logic [63:0]                 dyn_bail_a0_ctx_o,
    output logic [63:0]                 dyn_bail_a1_gpc_o,
    output logic [63:0]                 dyn_bail_a2_imm_o,
    output logic [63:0]                 dyn_bail_a3_gsp_o,
    output logic                        dyn_resume_fire_o,
    output logic [7:0]                  dyn_resume_pack_id_o,
    output logic [63:0]                 dyn_resume_next_pc_o,
    output logic [63:0]                 dyn_resume_new_sp_o,
    output logic                        dyn_trap_valid_o,
    output logic [7:0]                  dyn_trap_cause_o,

    // 66-Bit Wrap-Safe Linear-Memory Bounds Guard (`I08`)
    input  logic                        linmem_en_i           = 1'b0,
    input  logic [63:0]                 linmem_base_i         = 64'd0,
    input  logic [63:0]                 linmem_limit_i        = 64'd0,
    input  logic                        linmem_chk_valid_i    = 1'b0,
    input  logic [63:0]                 linmem_eff_off_i      = 64'd0,
    input  logic [32:0]                 linmem_static_off33_i = 33'd0,
    input  logic [4:0]                  linmem_access_sz_i    = 5'd0,
    output logic                        linmem_oob_o,
    output logic [63:0]                 linmem_host_addr_o,

    // Width-Agnostic Elastic Native Instruction Stream (Standard 32x64b Bank-0 GPRs!)
    input  logic [OUT_CNT_W-1:0]        out_accept_cnt_i      = OUT_CNT_W'(OUT_W),
    output logic [OUT_W-1:0]            out_valid_o,
    output logic [OUT_CNT_W-1:0]        out_avail_cnt_o,
    output logic [OUT_W-1:0][31:0]      out_insn32_o,
    output logic [OUT_W-1:0][111:0]     out_uop_o,
    output logic [OUT_W-1:0][63:0]      out_pc_o,
    output logic [OUT_W-1:0][15:0]      out_meta_o,
    output logic [OUT_W-1:0]            out_from_hook_o,
    output logic [OUT_W-1:0]            out_mfirst_o,
    output logic [OUT_W-1:0]            out_mlast_o,
    output logic [OUT_W-1:0]            out_uses_ext_reg_o,
    output logic [OUT_W-1:0][3:0]       out_r1_bank_o,
    output logic [OUT_W-1:0][3:0]       out_r2_bank_o,
    output logic [OUT_W-1:0][3:0]       out_rd_bank_o,
    output logic                        fp64_blocked_trap_o,
    output logic                        ext_reg_blocked_trap_o,

    // Lifecycle, Security, Power-Gate, & Telemetry Outputs
    output logic                        native_bypass_o,
    output logic                        warm_clk_en_o,
    output logic [2:0]                  pack_state_o,
    output logic                        pack_ready_o,
    output logic                        patch_locked_o,
    output logic                        crc_ok_o,
    output logic [31:0]                 crc32c_live_o,
    output logic [7:0]                  active_pack_id_o,
    output logic [7:0]                  patch_epoch_o,
    output logic                        uoc_inv_pulse_o,
    output logic                        tpl_rewritten_fp64_o,
    output logic [2:0]                  tos_head_o,
    output logic [3:0]                  tos_depth_o,
    output logic                        sp_trap_valid_o,
    output logic [7:0]                  sp_trap_cause_o,
    output logic                        pipe_busy_o,
    output logic [31:0]                 pmu_uoc_hits_o,
    output logic [31:0]                 pmu_uoc_misses_o,
    output logic [31:0]                 pmu_oob_traps_o,
    output logic [31:0]                 pmu_fp64_rewrites_o,
    output logic [31:0]                 pmu_fp64_insns_o
);

  // =========================================================================
  // 1. Native 0-Cycle Bypass & Root Warm Clock Gate
  // =========================================================================
  wire rst_n_c = !rst_i;

  v32_chim_mode_t mode_c;
  assign mode_c = v32_chim_mode_t'(csr_chim_mode_i);

  logic [0:0] fe_s0_hook_hit_w;
  logic [0:0][1:0] fe_s0_hook_act_w;
  logic [0:0] fe_s0_suppress_d3_w;
  logic [0:0][1:0] fe_s0_exec_priv_w;
  logic       fe_hook_seq_active_w;
  logic       fe_pipe_busy_w;

  assign native_bypass_o = (mode_c.pack_id == V32_PACK_ID_NATIVE) &&
                           !fe_s0_hook_hit_w[0] && !fe_hook_seq_active_w;

  // Keep warm clock awake for >= 2 cycles after any config/xcmd/hook/flush pulse
  // so registered u_patch_ctrl fanout writes (out_*_we_q, out_tables_clear_q,
  // uoc_inv_pulse_q, xcmd_ok_q) always latch cleanly into downstream sub-blocks!
  logic warm_req_c;
  logic [1:0] warm_tail_q;
  assign warm_req_c = (mode_c.pack_id != V32_PACK_ID_NATIVE) ||
                      cfg_valid_i || xcmd_valid_i || flush_i || smc_inv_valid_i ||
                      csr_ustate_we_i || csr_helper_base_we_i ||
                      csr_ic_fill_we_i || csr_ic_inv_i ||
                      guest_sp_sync_we_i || ckpt_save_i || ckpt_restore_i || wdt_reload_we_i ||
                      s0_valid_i || xip_fill_valid_i || dyn_req_valid_i ||
                      fe_hook_seq_active_w || fe_pipe_busy_w ||
                      irq_pend_i || fault_pend_i || trap_ret_i ||
                      uoc_inv_pulse_o || xcmd_ok_o || xcmd_reject_o || cfg_reject_o;

  always_ff @(posedge clk_i) begin : ff_warm_tail
    if (rst_i)           warm_tail_q <= 2'b11;
    else if (warm_req_c) warm_tail_q <= 2'b11;
    else                 warm_tail_q <= {1'b0, warm_tail_q[1]};
  end

  logic warm_clk_en_c;
  assign warm_clk_en_c = rst_i || warm_req_c || (warm_tail_q != 2'b00);
  assign warm_clk_en_o = warm_clk_en_c;

  logic warm_clk_w;
  if (ICG_EN) begin : g_nano_icg
    mosaic_icg u_nano_v32_icg (
        .clk_i     (clk_i),
        .en_i      (warm_clk_en_c),
        .test_en_i (dft_scan_en_i),
        .gclk_o    (warm_clk_w)
    );
  end else begin : g_no_icg
    assign warm_clk_w = clk_i;
  end

  // =========================================================================
  // 2. Unified `mosaic_chimera_v32_fe_top` Instance (`PROFILE_NANO = 1`)
  // =========================================================================
  logic [OUT_W-1:0]        fe_out_valid_w;
  logic [OUT_CNT_W-1:0]    fe_out_avail_w;
  logic [OUT_W-1:0][111:0] fe_out_uop_w;
  logic [OUT_W-1:0][63:0]  fe_out_pc_w;
  logic [OUT_W-1:0][15:0]  fe_out_meta_w;
  logic                    fe_uoc_hit_w;
  logic [111:0]            fe_uoc_uop_raw_w;
  logic                    fe_tpl_rewrote_fp64_w;

  // Shadow pack-configured TAG_CFG[0..3], OBJ_CFG, & MODE_DEF for CSR readback
  // (0x7CB..0x7CF), live guest_sp_reg resolution, and Micro-IC shape deref guards!
  v32_tag_cfg_t  sh_tag_cfg_q [0:3];
  v32_obj_cfg_t  sh_obj_cfg_q;
  v32_mode_def_t sh_mode_def_q;

  always_ff @(posedge warm_clk_w) begin : ff_shadow_tic
    if (!rst_n_c) begin
      for (int unsigned i = 0; i < 4; i = i + 1) begin
        sh_tag_cfg_q[i] <= '0;
      end
      sh_obj_cfg_q               <= '0;
      sh_mode_def_q              <= '0;
      sh_mode_def_q.guest_sp_reg <= 6'd2;
      sh_mode_def_q.guest_fp_reg <= 6'd8;
    end else if (xcmd_valid_i && (priv_cur_i == V32_PRIV_M) && !patch_locked_o &&
                 ((xcmd_op_i == V32_XCMD_STAGE) || (xcmd_op_i == V32_XCMD_INVALIDATE))) begin
      for (int unsigned i = 0; i < 4; i = i + 1) begin
        sh_tag_cfg_q[i] <= '0;
      end
      sh_obj_cfg_q               <= '0;
      sh_mode_def_q              <= '0;
      sh_mode_def_q.guest_sp_reg <= 6'd2;
      sh_mode_def_q.guest_fp_reg <= 6'd8;
    end else if (cfg_valid_i && (priv_cur_i == V32_PRIV_M) && !patch_locked_o &&
                 (cfg_op_i == V32_CFG_TAG_IC_CSR)) begin
      case (cfg_idx_i[3:0])
        V32_TIC_TAG_CFG0: sh_tag_cfg_q[0] <= v32_tag_cfg_t'(cfg_data_i);
        V32_TIC_TAG_CFG1: sh_tag_cfg_q[1] <= v32_tag_cfg_t'(cfg_data_i);
        V32_TIC_TAG_CFG2: sh_tag_cfg_q[2] <= v32_tag_cfg_t'(cfg_data_i);
        V32_TIC_TAG_CFG3: sh_tag_cfg_q[3] <= v32_tag_cfg_t'(cfg_data_i);
        V32_TIC_OBJ_CFG:  sh_obj_cfg_q    <= v32_obj_cfg_t'(cfg_data_i);
        V32_TIC_MODE_DEF: sh_mode_def_q   <= v32_mode_def_t'(cfg_data_i);
        default: ;
      endcase
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic sh_eval_tag_match(input logic [63:0] val, input v32_tag_cfg_t cfg);
    case (cfg.tag_mode)
      V32_TAG_LSB_MASK_EQ:     return ((val[15:0] & cfg.mask16) == cfg.pat16);
      V32_TAG_HI16_TAG_EQ:     return (val[63:48] == cfg.pat16);
      V32_TAG_HI16_NANBOX_FLT:
        return (val[63:48] < cfg.pat16) ||
               ((cfg.mask16 != 16'd0) && val[63] &&
                ((val[63:48] & cfg.mask16) != cfg.refcnt_mask16));
      V32_TAG_HI32_TAG_EQ:     return (val[63:32] == {{16{cfg.pat16[15]}}, cfg.pat16});
      default:                 return 1'b0;
    endcase
  endfunction
  function automatic logic [63:0] sh_unbox_ptr(input logic [63:0] val, input v32_tag_cfg_t cfg);
    case (cfg.tag_mode)
      V32_TAG_LSB_MASK_EQ:     return (val & ~{48'd0, cfg.mask16});
      V32_TAG_HI16_TAG_EQ,
      V32_TAG_HI16_NANBOX_FLT: return {16'd0, val[47:0]};
      V32_TAG_HI32_TAG_EQ:     return {32'd0, val[31:0]};
      default:                 return val;
    endcase
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  wire [5:0] sh_eff_sp_reg6_c = (mode_c.guest_sp_reg != 6'd0) ? mode_c.guest_sp_reg
                              : (sh_mode_def_q.guest_sp_reg != 6'd0) ? sh_mode_def_q.guest_sp_reg
                                                                     : 6'd2;
  wire v32_tag_cfg_t sh_ptr_tcfg_c = sh_tag_cfg_q[sh_obj_cfg_q.obj_ptr_tag_cfg_id];
  wire [63:0]        sh_obj_base_c = sh_unbox_ptr(dyn_req_rs1_i, sh_ptr_tcfg_c);
  logic [63:0]       fe_dyn_ic_prop_addr_w;
  assign eff_sp_reg_o        = sh_eff_sp_reg6_c[4:0];
  assign obj_cfg_o           = sh_obj_cfg_q;
  assign tag_cfg0_o          = sh_tag_cfg_q[0];
  assign tag_cfg1_o          = sh_tag_cfg_q[1];
  assign tag_cfg2_o          = sh_tag_cfg_q[2];
  assign tag_cfg3_o          = sh_tag_cfg_q[3];
  assign dyn_ic_ptr_ok_o     = (sh_ptr_tcfg_c.tag_mode == V32_TAG_DISABLED) ||
                               sh_eval_tag_match(dyn_req_rs1_i, sh_ptr_tcfg_c);
  assign dyn_ic_shape_addr_o = sh_obj_base_c + {58'd0, sh_obj_cfg_q.shape_ptr_off};
  assign dyn_ic_shape_w32_o  = sh_obj_cfg_q.shape_word_sz;
  assign dyn_ic_prop_addr_o  = sh_obj_base_c + (fe_dyn_ic_prop_addr_w - dyn_req_rs1_i);

  /* verilator lint_off UNUSEDSIGNAL */
  logic                    fe_bp_refill_ready_w;
  logic [6:0]              fe_tb_next_off_w;
  logic                    fe_tb_line_done_w;
  /* verilator lint_on UNUSEDSIGNAL */

  mosaic_chimera_v32_fe_top #(
      .PROFILE_NANO (1'b1),
      .LANES        (1),
      .OUT_W        (OUT_W),
      .Q_DEPTH      (Q_DEPTH),
      .BNDRY_LINES  (0),
      .LUT_MAPS     (2),
      .CAM_ENTRIES  (32),
      .TPL_DEPTH    (512),
      .HOOK_ENTRIES (16),
      .K_TOS        (4),
      .IC_ENTRIES   (16),
      .IC_WAYS      (2),
      .IC_EN_HW     (IC_EN_HW),
      .NANO_UOC_KB  (UOC_KB),
      .HW_CAP_MASK  (V32_CAP_MASK_NANO) // Bit 2 (FP64) == 0 strictly!
  ) u_v32_fe (
      .clk_i                 (warm_clk_w),
      .rst_n_i               (rst_n_c),
      .flush_i               (flush_i),
      .priv_cur_i            (priv_cur_i),
      .asid_i                (asid_i),
      .vmid_i                (8'd0),
      .csr_chim_mode_i       (csr_chim_mode_i),
      .csr_sp_lo_bound_i     (csr_sp_lo_bound_i),
      .csr_sp_hi_bound_i     (csr_sp_hi_bound_i),
      .csr_vm_ctx_i          (csr_vm_ctx_i),
      .csr_helper_base_i     (csr_helper_base_i),
      .csr_helper_base_we_i  (csr_helper_base_we_i),
      .csr_ustate_we_i       (csr_ustate_we_i),
      .csr_ustate_wdata_i    (csr_ustate_wdata_i),
      .csr_ustate_o          (csr_ustate_o),
      .csr_ic_fill_we_i      (csr_ic_fill_we_i),
      .csr_ic_fill_data_i    (csr_ic_fill_data_i),
      .csr_ic_inv_i          (csr_ic_inv_i),
      .guest_sp_val_i        (guest_sp_val_i),
      .guest_sp_sync_we_i    (guest_sp_sync_we_i),
      .ckpt_save_i           (ckpt_save_i),
      .ckpt_save_id_i        (ckpt_save_id_i),
      .ckpt_restore_i        (ckpt_restore_i),
      .ckpt_restore_id_i     (ckpt_restore_id_i),
      .d3_fuse_en_i          (1'b0),
      .macro_inflight_i      (macro_inflight_i),
      .cfg_valid_i           (cfg_valid_i),
      .cfg_op_i              (cfg_op_i),
      .cfg_idx_i             (cfg_idx_i),
      .cfg_data_i            (cfg_data_i),
      .cfg_ready_o           (cfg_ready_o),
      .cfg_reject_o          (cfg_reject_o),
      .xcmd_valid_i          (xcmd_valid_i),
      .xcmd_op_i             (xcmd_op_i),
      .xcmd_arg_i            (xcmd_arg_i),
      .xcmd_ready_o          (xcmd_ready_o),
      .xcmd_ok_o             (xcmd_ok_o),
      .xcmd_reject_o         (xcmd_reject_o),
      .xcmd_fault_code_o     (xcmd_fault_code_o),
      .pack_state_o          (pack_state_o),
      .pack_ready_o          (pack_ready_o),
      .patch_locked_o        (patch_locked_o),
      .crc_ok_o              (crc_ok_o),
      .crc32c_live_o         (crc32c_live_o),
      .active_pack_id_o      (active_pack_id_o),
      .patch_epoch_o         (patch_epoch_o),
      .uoc_inv_pulse_o       (uoc_inv_pulse_o),
      .tpl_rewritten_fp64_o  (fe_tpl_rewrote_fp64_w),
      .s0_valid_i            (s0_valid_i),
      .s0_insn_i             (s0_insn_i),
      .s0_pc_i               (s0_pc_i),
      .s0_priv_i             (s0_priv_i),
      .s0_hook_hit_o         (fe_s0_hook_hit_w),
      .s0_hook_action_o      (fe_s0_hook_act_w),
      .s0_suppress_d3_o      (fe_s0_suppress_d3_w),
      .s0_exec_priv_o        (fe_s0_exec_priv_w),
      .s0_milli_trap_o       (s0_milli_trap_o),
      .s0_milli_pc_o         (s0_milli_pc_o),
      .s0_milli_priv_o       (s0_milli_priv_o),
      .hook_seq_active_o     (fe_hook_seq_active_w),
      .hook_seq_upc_o        (hook_seq_upc_o),
      .hook_seq_preempt_ack_o(hook_seq_preempt_ack_o),
      .hook_seq_base_wb_en_o (hook_seq_base_wb_en_o),
      .irq_pend_i            (irq_pend_i),
      .fault_pend_i          (fault_pend_i),
      .trap_ret_i            (trap_ret_i),
      .gc_safepoint_req_i    (gc_safepoint_req_i),
      .wdt_quota_en_i        (wdt_quota_en_i),
      .wdt_reload_we_i       (wdt_reload_we_i),
      .wdt_reload_val_i      (wdt_reload_val_i),
      .safepoint_pend_o      (safepoint_pend_o),
      .safepoint_fire_o      (safepoint_fire_o),
      .bp_refill_valid_i     (1'b0),
      .bp_refill_beat_i      (2'd0),
      .bp_refill_line_idx_i  (1'b0),
      .bp_refill_data_i      (128'd0),
      .bp_smc_inv_valid_i    (smc_inv_valid_i),
      .bp_smc_inv_line_idx_i (1'b0),
      .bp_br_tgt_mark_v_i    (1'b0),
      .bp_br_tgt_mark_line_i (1'b0),
      .bp_br_tgt_mark_off_i  (6'd0),
      .bp_refill_ready_o     (fe_bp_refill_ready_w),
      .tb_req_valid_i        (1'b0),
      .tb_line_idx_i         (1'b0),
      .tb_line_pc_i          (64'd0),
      .tb_line_data_i        (512'd0),
      .tb_pc_off_i           (6'd0),
      .tb_pmp_x_ok_i         (1'b1),
      .tb_use_ext_bndry_i    (1'b0),
      .tb_ext_bndry_valid_i  (1'b0),
      .tb_ext_bndry_bits_i   (64'd0),
      .tb_ext_br_tgt_bits_i  (64'd0),
      .tb_ext_tail_strad_i   (1'b0),
      .tb_next_off_o         (fe_tb_next_off_w),
      .tb_line_done_o        (fe_tb_line_done_w),
      .xip_fill_valid_i      (xip_fill_valid_i),
      .xip_fill_pc_i         (xip_fill_pc_i),
      .xip_fill_data_i       (xip_fill_data_i),
      .xip_fill_pmp_x_ok_i   (xip_fill_pmp_x_ok_i),
      .xip_fill_ready_o      (xip_fill_ready_o),
      .xip_sbuf_bytes_o      (xip_sbuf_bytes_o),
      .dyn_req_valid_i       (dyn_req_valid_i),
      .dyn_req_op_i          (dyn_req_op_i),
      .dyn_req_subop_i       (dyn_req_subop_i),
      .dyn_req_tag_cfg_i     (dyn_req_tag_cfg_i),
      .dyn_req_bail_cls_i    (dyn_req_bail_cls_i),
      .dyn_req_gpc_i         (dyn_req_gpc_i),
      .dyn_req_imm_i         (dyn_req_imm_i),
      .dyn_req_rs1_i         (dyn_req_rs1_i),
      .dyn_req_rs2_i         (dyn_req_rs2_i),
      .dyn_req_ic_atom_i     (dyn_req_ic_atom_i),
      .dyn_resp_valid_o      (dyn_resp_valid_o),
      .dyn_resp_rd_we_o      (dyn_resp_rd_we_o),
      .dyn_resp_rd_val_o     (dyn_resp_rd_val_o),
      .dyn_ic_hit_o          (dyn_ic_hit_o),
      .dyn_ic_prop_addr_o    (fe_dyn_ic_prop_addr_w),
      .dyn_bail_jump_fire_o  (dyn_bail_jump_fire_o),
      .dyn_bail_target_pc_o  (dyn_bail_target_pc_o),
      .dyn_bail_class_o      (dyn_bail_class_o),
      .dyn_bail_a0_ctx_o     (dyn_bail_a0_ctx_o),
      .dyn_bail_a1_gpc_o     (dyn_bail_a1_gpc_o),
      .dyn_bail_a2_imm_o     (dyn_bail_a2_imm_o),
      .dyn_bail_a3_gsp_o     (dyn_bail_a3_gsp_o),
      .dyn_resume_fire_o     (dyn_resume_fire_o),
      .dyn_resume_pack_id_o  (dyn_resume_pack_id_o),
      .dyn_resume_next_pc_o  (dyn_resume_next_pc_o),
      .dyn_resume_new_sp_o   (dyn_resume_new_sp_o),
      .dyn_trap_valid_o      (dyn_trap_valid_o),
      .dyn_trap_cause_o      (dyn_trap_cause_o),
      .nano_uoc_lk_valid_i   (uoc_lk_valid_i),
      .nano_uoc_lk_pc_i      (uoc_lk_pc_i),
      .nano_uoc_lk_pmp_x_i   (uoc_lk_pmp_x_i),
      .nano_uoc_hit_o        (fe_uoc_hit_w),
      .nano_uoc_uop_o        (fe_uoc_uop_raw_w),
      .nano_uoc_glen_o       (uoc_glen_o),
      .nano_uoc_tos_hdr_o    (uoc_tos_hdr_o),
      .out_accept_cnt_i      (out_accept_cnt_i),
      .out_valid_o           (fe_out_valid_w),
      .out_avail_cnt_o       (fe_out_avail_w),
      .out_uop_o             (fe_out_uop_w),
      .out_pc_o              (fe_out_pc_w),
      .out_meta_o            (fe_out_meta_w),
      .tos_head_o            (tos_head_o),
      .tos_depth_o           (tos_depth_o),
      .sp_trap_valid_o       (sp_trap_valid_o),
      .sp_trap_cause_o       (sp_trap_cause_o),
      .pipe_busy_o           (fe_pipe_busy_w)
  );

  assign s0_hook_hit_o        = fe_s0_hook_hit_w[0];
  assign s0_hook_action_o     = fe_s0_hook_act_w[0];
  assign s0_suppress_d3_o     = fe_s0_suppress_d3_w[0];
  assign s0_exec_priv_o       = fe_s0_exec_priv_w[0];
  assign hook_seq_active_o    = fe_hook_seq_active_w;
  assign uoc_hit_o            = fe_uoc_hit_w;
  assign tpl_rewritten_fp64_o = fe_tpl_rewrote_fp64_w;
  assign pipe_busy_o          = fe_pipe_busy_w;

  // =========================================================================
  // 3. 112-Bit Superset Uop -> Standard 32-Bit Native Host Instruction Encoder
  //    (Bank-0 Standard 32x64b GPRs ONLY; Hard FP64_INSNS == 0 Guard!)
  // =========================================================================
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [32:0] encode_host_insn32_no_fp64(input logic [111:0] u);
    // Returns {fp64_blocked_flag[32], host_insn32[31:0]}
    // Canonical 112-bit uop fields matching `mosaic_chimera_d1_d2_pipe_v32.sv`:
    //   [2:0]   uop_cls       [8:3]   uop_op         [14:9]  rd6
    //   [20:15] rs1_6         [26:21] rs2_6          [33]    use_imm
    //   [38]    is_fp64_req   [41]    is_amo         [42]    is_linmem
    //   [43]    ztso          [46]    is_dyn_uop     [47]    wr_rd
    //   [61:58] msz_or_subop  [95:64] imm32
    logic [2:0]  cls_v;
    logic [5:0]  op_v;
    logic [4:0]  rd_v, rs1_v, rs2_v;
    logic        use_imm_v;
    logic        is_fp64_req_v;
    logic        is_amo_v;
    logic        is_dyn_v;
    logic        is_tos_sf_v;
    logic        ztso_v;
    logic [2:0]  msz_subop_v;
    logic [31:0] imm_v;
    logic [31:0] insn_v;
    logic        fp64_blk_v;
    logic [4:0]  amo_f5_v;
    logic [2:0]  amo_f3_v;

    cls_v         = u[2:0];
    op_v          = u[8:3];
    rd_v          = u[47] ? u[13:9] : 5'd0;
    rs1_v         = u[19:15];
    rs2_v         = u[25:21];
    use_imm_v     = u[33];
    is_fp64_req_v = u[38];
    is_amo_v      = u[41];
    ztso_v        = u[43];
    is_dyn_v      = u[46];
    is_tos_sf_v   = u[110];
    msz_subop_v   = u[60:58];
    imm_v         = u[95:64];
    insn_v        = 32'h0000_0013; // ADDI x0, x0, 0 (NOP)
    fp64_blk_v    = 1'b0;
    amo_f5_v      = 5'b00000;
    amo_f3_v      = (msz_subop_v == 3'd2) ? 3'b010 : 3'b011;
    unique case (op_v[3:0])
      4'd0:    amo_f5_v = 5'b00000; // AMOADD
      4'd1:    amo_f5_v = 5'b00001; // AMOSWAP
      4'd2:    amo_f5_v = 5'b00100; // AMOXOR
      4'd3:    amo_f5_v = 5'b01100; // AMOAND
      4'd4:    amo_f5_v = 5'b01000; // AMOOR
      4'd5:    amo_f5_v = 5'b10000; // AMOMIN
      4'd6:    amo_f5_v = 5'b10100; // AMOMAX
      4'd7:    amo_f5_v = 5'b11000; // AMOMINU
      4'd8:    amo_f5_v = 5'b11100; // AMOMAXU
      default: amo_f5_v = 5'b00000;
    endcase

    // Hard W1.5 Lake Wingra FP64_INSNS == 0 defense-in-depth guard:
    // Any uop with is_fp64_req=1 OR (CLS_FP && msz_or_subop[0]==0) is blocked
    // fail-closed and NEVER emits an FP64 encoding!
    if (is_fp64_req_v || ((cls_v == V32_CLS_FP) && (msz_subop_v[0] == 1'b0))) begin
      fp64_blk_v = 1'b1;
      insn_v     = 32'h0000_0013;
    end else if (is_dyn_v) begin
      // Dynamic engine uops (TAG_*, GUARD_NONREF, IC_PROBE_*, BAILOUT_HELPER, RESUME)
      // execute strictly through u_dyn_engine; NEVER mis-encode as EBREAK/FENCE/CSR!
      insn_v     = 32'h0000_0013;
    end else if (is_tos_sf_v) begin
      // Architectural ToS spill (`SD tos_reg, -8(sp_reg)`) / fill (`LD tos_reg, 0(sp_reg)`)
      if (cls_v == V32_CLS_STORE) begin
        insn_v = {7'b1111111, rs2_v, rs1_v, 3'b011, 5'b11000, 7'b0100011}; // SD rs2, -8(rs1)
      end else begin
        insn_v = {12'd0, rs1_v, 3'b011, rd_v, 7'b0000011}; // LD rd, 0(rs1)
      end
    end else begin
      unique case (cls_v)
        V32_CLS_ALU: begin
          if (op_v == 6'd57) begin
            // LUI
            insn_v = {imm_v[31:12], rd_v, 7'b0110111};
          end else if (op_v == 6'd56) begin
            // AUIPC
            insn_v = {imm_v[31:12], rd_v, 7'b0010111};
          end else if (op_v == 6'd49) begin
            // ZERO -> ADDI rd, x0, 0
            insn_v = {12'd0, 5'd0, 3'b000, rd_v, 7'b0010011};
          end else if (use_imm_v) begin
            unique case (op_v)
              6'd0:    insn_v = {imm_v[11:0], rs1_v, 3'b000, rd_v, 7'b0010011}; // ADDI
              6'd1:    insn_v = {7'b0100000, 5'd0, rs1_v, 3'b000, rd_v, 7'b0110011}; // SUB (+ imm_override)
              6'd2:    insn_v = {6'b000000, imm_v[5:0], rs1_v, 3'b001, rd_v, 7'b0010011}; // SLLI
              6'd3:    insn_v = {imm_v[11:0], rs1_v, 3'b010, rd_v, 7'b0010011}; // SLTI
              6'd4:    insn_v = {imm_v[11:0], rs1_v, 3'b011, rd_v, 7'b0010011}; // SLTIU
              6'd5:    insn_v = {imm_v[11:0], rs1_v, 3'b100, rd_v, 7'b0010011}; // XORI
              6'd6:    insn_v = {6'b000000, imm_v[5:0], rs1_v, 3'b101, rd_v, 7'b0010011}; // SRLI
              6'd7:    insn_v = {6'b010000, imm_v[5:0], rs1_v, 3'b101, rd_v, 7'b0010011}; // SRAI
              6'd8:    insn_v = {imm_v[11:0], rs1_v, 3'b110, rd_v, 7'b0010011}; // ORI
              6'd9:    insn_v = {imm_v[11:0], rs1_v, 3'b111, rd_v, 7'b0010011}; // ANDI
              6'd10:   insn_v = {imm_v[11:0], rs1_v, 3'b000, rd_v, 7'b0011011}; // ADDIW
              6'd11:   insn_v = {7'b0100000, 5'd0, rs1_v, 3'b000, rd_v, 7'b0111011}; // SUBW (+ imm_override)
              6'd12:   insn_v = {7'b0000000, imm_v[4:0], rs1_v, 3'b001, rd_v, 7'b0011011}; // SLLIW
              6'd13:   insn_v = {7'b0000000, imm_v[4:0], rs1_v, 3'b101, rd_v, 7'b0011011}; // SRLIW
              6'd14:   insn_v = {7'b0100000, imm_v[4:0], rs1_v, 3'b101, rd_v, 7'b0011011}; // SRAIW
              6'd15:   insn_v = {imm_v[11:0], 5'd0,  3'b000, rd_v, 7'b0010011}; // ADDI rd, x0, imm
              6'd16:   insn_v = {7'b0000111, 5'd0, rs1_v, 3'b101, rd_v, 7'b0110011}; // CZERO.EQZ (+ imm_override)
              6'd17:   insn_v = {7'b0000111, 5'd0, rs1_v, 3'b111, rd_v, 7'b0110011}; // CZERO.NEZ (+ imm_override)
              6'd21:   insn_v = {7'b0000100, 5'd0, rs1_v, 3'b000, rd_v, 7'b0111011}; // ADD.UW (+ imm_override)
              6'd22:   insn_v = {6'b000010, imm_v[5:0], rs1_v, 3'b001, rd_v, 7'b0011011}; // SLLI.UW
              6'd38:   insn_v = {6'b011000, imm_v[5:0], rs1_v, 3'b101, rd_v, 7'b0010011}; // RORI
              6'd42:   insn_v = {6'b010010, imm_v[5:0], rs1_v, 3'b001, rd_v, 7'b0010011}; // BCLRI
              6'd44:   insn_v = {6'b010010, imm_v[5:0], rs1_v, 3'b101, rd_v, 7'b0010011}; // BEXTI
              6'd46:   insn_v = {6'b011010, imm_v[5:0], rs1_v, 3'b001, rd_v, 7'b0010011}; // BINVI
              6'd48:   insn_v = {6'b001010, imm_v[5:0], rs1_v, 3'b001, rd_v, 7'b0010011}; // BSETI
              default: insn_v = {imm_v[11:0], rs1_v, 3'b000, rd_v, 7'b0010011};
            endcase
          end else begin
            unique case (op_v)
              6'd0:    insn_v = {7'b0000000, rs2_v, rs1_v, 3'b000, rd_v, 7'b0110011}; // ADD
              6'd1:    insn_v = {7'b0100000, rs2_v, rs1_v, 3'b000, rd_v, 7'b0110011}; // SUB
              6'd2:    insn_v = {7'b0000000, rs2_v, rs1_v, 3'b001, rd_v, 7'b0110011}; // SLL
              6'd3:    insn_v = {7'b0000000, rs2_v, rs1_v, 3'b010, rd_v, 7'b0110011}; // SLT
              6'd4:    insn_v = {7'b0000000, rs2_v, rs1_v, 3'b011, rd_v, 7'b0110011}; // SLTU
              6'd5:    insn_v = {7'b0000000, rs2_v, rs1_v, 3'b100, rd_v, 7'b0110011}; // XOR
              6'd6:    insn_v = {7'b0000000, rs2_v, rs1_v, 3'b101, rd_v, 7'b0110011}; // SRL
              6'd7:    insn_v = {7'b0100000, rs2_v, rs1_v, 3'b101, rd_v, 7'b0110011}; // SRA
              6'd8:    insn_v = {7'b0000000, rs2_v, rs1_v, 3'b110, rd_v, 7'b0110011}; // OR
              6'd9:    insn_v = {7'b0000000, rs2_v, rs1_v, 3'b111, rd_v, 7'b0110011}; // AND
              6'd10:   insn_v = {7'b0000000, rs2_v, rs1_v, 3'b000, rd_v, 7'b0111011}; // ADDW
              6'd11:   insn_v = {7'b0100000, rs2_v, rs1_v, 3'b000, rd_v, 7'b0111011}; // SUBW
              6'd12:   insn_v = {7'b0000000, rs2_v, rs1_v, 3'b001, rd_v, 7'b0111011}; // SLLW
              6'd13:   insn_v = {7'b0000000, rs2_v, rs1_v, 3'b101, rd_v, 7'b0111011}; // SRLW
              6'd14:   insn_v = {7'b0100000, rs2_v, rs1_v, 3'b101, rd_v, 7'b0111011}; // SRAW
              6'd15:   insn_v = {12'd0,      rs2_v, 3'b000, rd_v, 7'b0010011};        // MV rd, rs2
              6'd16:   insn_v = {7'b0000111, rs2_v, rs1_v, 3'b101, rd_v, 7'b0110011}; // CZERO.EQZ
              6'd17:   insn_v = {7'b0000111, rs2_v, rs1_v, 3'b111, rd_v, 7'b0110011}; // CZERO.NEZ
              6'd18:   insn_v = {7'b0010000, rs2_v, rs1_v, 3'b010, rd_v, 7'b0110011}; // SH1ADD
              6'd19:   insn_v = {7'b0010000, rs2_v, rs1_v, 3'b100, rd_v, 7'b0110011}; // SH2ADD
              6'd20:   insn_v = {7'b0010000, rs2_v, rs1_v, 3'b110, rd_v, 7'b0110011}; // SH3ADD
              6'd21:   insn_v = {7'b0000100, rs2_v, rs1_v, 3'b000, rd_v, 7'b0111011}; // ADD.UW
              6'd23:   insn_v = {7'b0100000, rs2_v, rs1_v, 3'b111, rd_v, 7'b0110011}; // ANDN
              6'd24:   insn_v = {7'b0100000, rs2_v, rs1_v, 3'b110, rd_v, 7'b0110011}; // ORN
              6'd25:   insn_v = {7'b0100000, rs2_v, rs1_v, 3'b100, rd_v, 7'b0110011}; // XNOR
              6'd26:   insn_v = {12'b011000000000, rs1_v, 3'b001, rd_v, 7'b0010011};  // CLZ
              6'd27:   insn_v = {12'b011000000001, rs1_v, 3'b001, rd_v, 7'b0010011};  // CTZ
              6'd28:   insn_v = {12'b011000000010, rs1_v, 3'b001, rd_v, 7'b0010011};  // CPOP
              6'd29:   insn_v = {7'b0000101, rs2_v, rs1_v, 3'b110, rd_v, 7'b0110011}; // MAX
              6'd30:   insn_v = {7'b0000101, rs2_v, rs1_v, 3'b111, rd_v, 7'b0110011}; // MAXU
              6'd31:   insn_v = {7'b0000101, rs2_v, rs1_v, 3'b100, rd_v, 7'b0110011}; // MIN
              6'd32:   insn_v = {7'b0000101, rs2_v, rs1_v, 3'b101, rd_v, 7'b0110011}; // MINU
              6'd33:   insn_v = {12'b011000000100, rs1_v, 3'b001, rd_v, 7'b0010011};  // SEXT.B
              6'd34:   insn_v = {12'b011000000101, rs1_v, 3'b001, rd_v, 7'b0010011};  // SEXT.H
              6'd35:   insn_v = {7'b0000100, 5'd0,  rs1_v, 3'b100, rd_v, 7'b0111011}; // ZEXT.H
              6'd36:   insn_v = {7'b0110000, rs2_v, rs1_v, 3'b001, rd_v, 7'b0110011}; // ROL
              6'd37:   insn_v = {7'b0110000, rs2_v, rs1_v, 3'b101, rd_v, 7'b0110011}; // ROR
              6'd39:   insn_v = {12'b001010000111, rs1_v, 3'b101, rd_v, 7'b0010011};  // ORC.B
              6'd40:   insn_v = {12'b011010111000, rs1_v, 3'b101, rd_v, 7'b0010011};  // REV8
              6'd41:   insn_v = {7'b0100100, rs2_v, rs1_v, 3'b001, rd_v, 7'b0110011}; // BCLR
              6'd43:   insn_v = {7'b0100100, rs2_v, rs1_v, 3'b101, rd_v, 7'b0110011}; // BEXT
              6'd45:   insn_v = {7'b0110100, rs2_v, rs1_v, 3'b001, rd_v, 7'b0110011}; // BINV
              6'd47:   insn_v = {7'b0010100, rs2_v, rs1_v, 3'b001, rd_v, 7'b0110011}; // BSET
              default: insn_v = {7'b0000000, rs2_v, rs1_v, 3'b000, rd_v, 7'b0110011};
            endcase
          end
        end

        V32_CLS_MULDIV: begin
          if (op_v[3]) begin
            insn_v = {7'b0000001, rs2_v, rs1_v, op_v[2:0], rd_v, 7'b0111011}; // MULW/DIVW/REMW
          end else begin
            insn_v = {7'b0000001, rs2_v, rs1_v, op_v[2:0], rd_v, 7'b0110011}; // MUL/DIV/REM
          end
        end

        V32_CLS_LOAD: begin
          if (is_amo_v) begin
            // RV64A AMO*.W / AMO*.D (I08 linear-memory guarded when dom==2)
            insn_v = {amo_f5_v, ztso_v, ztso_v, rs2_v, rs1_v, amo_f3_v, rd_v, 7'b0101111};
          end else begin
            // msz_subop_v[2:0]: 0=LB, 1=LH, 2=LW, 3=LD, 4=LBU, 5=LHU, 6=LWU
            insn_v = {imm_v[11:0], rs1_v, msz_subop_v[2:0], rd_v, 7'b0000011};
          end
        end

        V32_CLS_STORE: begin
          if (is_amo_v) begin
            // RV64A AMO*.W / AMO*.D (rd_v=x0 when wr_rd==0)
            insn_v = {amo_f5_v, ztso_v, ztso_v, rs2_v, rs1_v, amo_f3_v, rd_v, 7'b0101111};
          end else begin
            // msz_subop_v[2:0]: 0=SB, 1=SH, 2=SW, 3=SD
            insn_v = {imm_v[11:5], rs2_v, rs1_v, msz_subop_v[2:0], imm_v[4:0], 7'b0100011};
          end
        end

        V32_CLS_BRANCH: begin
          if (op_v == 6'd4) begin
            // JAL
            insn_v = {imm_v[20], imm_v[10:1], imm_v[11], imm_v[19:12], rd_v, 7'b1101111};
          end else if (op_v == 6'd5) begin
            // JALR
            insn_v = {imm_v[11:0], rs1_v, 3'b000, rd_v, 7'b1100111};
          end else begin
            // Conditional branch: funct3 in msz_subop_v[2:0] (BEQ/BNE/BLT/BGE/BLTU/BGEU)
            insn_v = {imm_v[12], imm_v[10:5], rs2_v, rs1_v, msz_subop_v[2:0], imm_v[4:1], imm_v[11], 7'b1100011};
          end
        end

        V32_CLS_FP: begin
          // Strictly single-precision FP32 (fmt = 2'b00 in bits [26:25]); FP64 blocked above!
          unique case (op_v)
            6'd0:    insn_v = {5'b00000, 2'b00, rs2_v, rs1_v, 3'b111, rd_v, 7'b1010011}; // FADD.S
            6'd1:    insn_v = {5'b00001, 2'b00, rs2_v, rs1_v, 3'b111, rd_v, 7'b1010011}; // FSUB.S
            6'd2:    insn_v = {5'b00010, 2'b00, rs2_v, rs1_v, 3'b111, rd_v, 7'b1010011}; // FMUL.S
            6'd3:    insn_v = {5'b00011, 2'b00, rs2_v, rs1_v, 3'b111, rd_v, 7'b1010011}; // FDIV.S
            6'd4:    insn_v = {5'b01011, 2'b00, 5'd0,  rs1_v, 3'b111, rd_v, 7'b1010011}; // FSQRT.S
            6'd17:   insn_v = {5'b11010, 2'b00, 5'd0,  rs1_v, 3'b111, rd_v, 7'b1010011}; // FCVT.S.W
            default: begin
              fp64_blk_v = 1'b1;
              insn_v     = 32'h0000_0013;
            end
          endcase
        end

        V32_CLS_SYSTEM: begin
          if (op_v == 6'd0)      insn_v = 32'h0000_0073; // ECALL
          else if (op_v == 6'd1) insn_v = 32'h0010_0073; // EBREAK
          else if (op_v == 6'd2) insn_v = 32'h0000_100F; // FENCE.I
          else if (op_v == 6'd3) insn_v = 32'h0FF0_000F; // FENCE
          else if (op_v == 6'd4) insn_v = {imm_v[11:0], rs1_v, 3'b001, rd_v, 7'b1110011}; // CSRRW
          else if (op_v == 6'd5) insn_v = {imm_v[11:0], rs1_v, 3'b010, rd_v, 7'b1110011}; // CSRRS
          else if (op_v == 6'd8) insn_v = {7'b0001001, rs2_v, rs1_v, 3'b000, 5'd0, 7'b1110011}; // SFENCE.VMA
          else                   insn_v = 32'h0000_0013; // NOP / dynamic bailout handled via dyn ports
        end

        default: begin
          insn_v = 32'h0000_0013;
        end
      endcase
    end

    return {fp64_blk_v, insn_v};
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // Private micro-scratch register validation & bank routing (`e8=40`, `e9=41` -> bank 1;
  // standard Bank-0 GPRs x0..x31 -> bank 0; any other unmapped reg6[5]==1 fails closed!)
  function automatic logic v32_reg6_is_legal_nano(input logic [5:0] r6);
    return (!r6[5]) || (r6 == 6'd40) || (r6 == 6'd41);
  endfunction

  function automatic logic [3:0] v32_reg6_nano_bank(input logic [5:0] r6);
    return ((r6 == 6'd40) || (r6 == 6'd41)) ? 4'd1 : 4'd0;
  endfunction

  logic [OUT_W-1:0] fp64_blk_lanes_c;
  logic [OUT_W-1:0] ext_reg_blk_lanes_c;
  for (genvar o = 0; o < int'(OUT_W); o = o + 1) begin : g_enc_out
    logic [32:0] enc_w;
    logic        ext_blk_w;
    logic        is_trap_w;
    assign is_trap_w             = fe_out_meta_w[o][13];
    assign enc_w                 = encode_host_insn32_no_fp64(fe_out_uop_w[o]);
    assign ext_blk_w             = !is_trap_w &&
                                   !( (!fe_out_uop_w[o][47] || v32_reg6_is_legal_nano(fe_out_uop_w[o][14:9])) &&
                                      v32_reg6_is_legal_nano(fe_out_uop_w[o][20:15]) &&
                                      v32_reg6_is_legal_nano(fe_out_uop_w[o][26:21]) );
    assign fp64_blk_lanes_c[o]   = fe_out_valid_w[o] && !is_trap_w && enc_w[32];
    assign ext_reg_blk_lanes_c[o]= fe_out_valid_w[o] && !is_trap_w && !enc_w[32] && ext_blk_w;
    assign out_valid_o[o]        = fe_out_valid_w[o] && (is_trap_w || (!enc_w[32] && !ext_blk_w));
    assign out_insn32_o[o]       = (is_trap_w || ext_blk_w) ? 32'h0000_0013 : enc_w[31:0];
    assign out_uop_o[o]          = fe_out_uop_w[o];
    assign out_pc_o[o]           = fe_out_pc_w[o];
    assign out_meta_o[o]         = fe_out_meta_w[o];
    assign out_from_hook_o[o]    = fe_out_meta_w[o][15];
    assign out_mfirst_o[o]       = fe_out_meta_w[o][12];
    assign out_mlast_o[o]        = fe_out_meta_w[o][11];
    assign out_uses_ext_reg_o[o] = (fe_out_uop_w[o][47] && fe_out_uop_w[o][14]) ||
                                   fe_out_uop_w[o][20] || fe_out_uop_w[o][26];
    assign out_r1_bank_o[o]      = v32_reg6_nano_bank(fe_out_uop_w[o][20:15]);
    assign out_r2_bank_o[o]      = v32_reg6_nano_bank(fe_out_uop_w[o][26:21]);
    assign out_rd_bank_o[o]      = fe_out_uop_w[o][47] ? v32_reg6_nano_bank(fe_out_uop_w[o][14:9]) : 4'd0;
  end

  // Resolve ToS-relative tokens (`6'b111_xxx`, I09 compliant!) stored in Nano UOC
  // BEFORE encoding & reg6 legality checking so ToS UOC hits map to Bank-0 x28..x31!
  logic [111:0] uoc_uop_res_c;
  always_comb begin : comb_uoc_tos_res
    uoc_uop_res_c = fe_uoc_uop_raw_w;
    if (mode_c.tos_en) begin
      uoc_uop_res_c[14:9]  = v32_resolve_tos_reg(fe_uoc_uop_raw_w[14:9],  tos_head_o, 1'b1);
      uoc_uop_res_c[20:15] = v32_resolve_tos_reg(fe_uoc_uop_raw_w[20:15], tos_head_o, 1'b1);
      uoc_uop_res_c[26:21] = v32_resolve_tos_reg(fe_uoc_uop_raw_w[26:21], tos_head_o, 1'b1);
    end
  end
  assign uoc_uop_o = uoc_uop_res_c;

  // Encode Nano SKU UOC hit uop through the exact same FP64=0 & reg6 guard
  logic [32:0] uoc_enc_w;
  logic        uoc_ext_blk_w;
  assign uoc_enc_w         = encode_host_insn32_no_fp64(uoc_uop_res_c);
  assign uoc_ext_blk_w     = !( (!uoc_uop_res_c[47] || v32_reg6_is_legal_nano(uoc_uop_res_c[14:9])) &&
                                v32_reg6_is_legal_nano(uoc_uop_res_c[20:15]) &&
                                v32_reg6_is_legal_nano(uoc_uop_res_c[26:21]) );
  assign uoc_insn32_o      = (uoc_enc_w[32] || uoc_ext_blk_w) ? 32'h0000_0013 : uoc_enc_w[31:0];
  assign uoc_r1_bank_o     = v32_reg6_nano_bank(uoc_uop_res_c[20:15]);
  assign uoc_r2_bank_o     = v32_reg6_nano_bank(uoc_uop_res_c[26:21]);
  assign uoc_rd_bank_o     = uoc_uop_res_c[47] ? v32_reg6_nano_bank(uoc_uop_res_c[14:9]) : 4'd0;
  assign uoc_fp64_blk_o    = fe_uoc_hit_w && uoc_enc_w[32];
  assign uoc_ext_reg_blk_o = fe_uoc_hit_w && !uoc_enc_w[32] && uoc_ext_blk_w;

  assign out_avail_cnt_o        = fe_out_avail_w;
  assign fp64_blocked_trap_o    = (|fp64_blk_lanes_c) || uoc_fp64_blk_o;
  assign ext_reg_blocked_trap_o = (|ext_reg_blk_lanes_c) || uoc_ext_reg_blk_o;

  // =========================================================================
  // 4. 66-Bit Wrap-Safe Linear-Memory Bounds Guard (`I08`)
  // =========================================================================
  assign linmem_oob_o       = linmem_chk_valid_i &&
                              v32_linmem_oob(linmem_en_i, linmem_eff_off_i,
                                             linmem_static_off33_i, linmem_access_sz_i,
                                             linmem_limit_i);
  assign linmem_host_addr_o = linmem_base_i + linmem_eff_off_i +
                              {{31{linmem_static_off33_i[32]}}, linmem_static_off33_i};

  // =========================================================================
  // 5. PMU & Bounded ISR Preemption Latency Telemetry (FP64_INSNS == 0!)
  // =========================================================================
  logic [31:0] pmu_uoc_hits_q;
  logic [31:0] pmu_uoc_misses_q;
  logic [31:0] pmu_oob_traps_q;
  logic [31:0] pmu_fp64_rewrites_q;
  logic [3:0]  irq_lat_cnt_q;
  logic [3:0]  irq_lat_max_q;

  always_ff @(posedge clk_i) begin : ff_nano_wrap_pmu
    if (rst_i) begin
      pmu_uoc_hits_q      <= 32'd0;
      pmu_uoc_misses_q    <= 32'd0;
      pmu_oob_traps_q     <= 32'd0;
      pmu_fp64_rewrites_q <= 32'd0;
      irq_lat_cnt_q       <= 4'd0;
      irq_lat_max_q       <= 4'd0;
    end else begin
      if (uoc_lk_valid_i) begin
        if (fe_uoc_hit_w) pmu_uoc_hits_q   <= pmu_uoc_hits_q + 32'd1;
        else              pmu_uoc_misses_q <= pmu_uoc_misses_q + 32'd1;
      end
      if (linmem_oob_o) begin
        pmu_oob_traps_q <= pmu_oob_traps_q + 32'd1;
      end
      if (fe_tpl_rewrote_fp64_w) begin
        pmu_fp64_rewrites_q <= pmu_fp64_rewrites_q + 32'd1;
      end

      // Measure worst-case core ISR preemption latency (bounded <= 8 cycles!)
      if (irq_pend_i && (fe_hook_seq_active_w || fe_pipe_busy_w)) begin
        if (hook_seq_preempt_ack_o || safepoint_fire_o) begin
          if ((irq_lat_cnt_q + 4'd1) > irq_lat_max_q) begin
            irq_lat_max_q <= irq_lat_cnt_q + 4'd1;
          end
          irq_lat_cnt_q <= 4'd0;
        end else if (irq_lat_cnt_q < 4'd15) begin
          irq_lat_cnt_q <= irq_lat_cnt_q + 4'd1;
        end
      end else begin
        irq_lat_cnt_q <= 4'd0;
      end
    end
  end

  assign pmu_uoc_hits_o      = pmu_uoc_hits_q;
  assign pmu_uoc_misses_o    = pmu_uoc_misses_q;
  assign pmu_oob_traps_o     = pmu_oob_traps_q;
  assign pmu_fp64_rewrites_o = pmu_fp64_rewrites_q;
  assign pmu_fp64_insns_o    = 32'd0; // Structurally guaranteed 0 on W1.5 Lake Wingra!
  assign irq_preempt_lat_o   = irq_lat_max_q;

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_nano_wrap_ok;
  assign unused_nano_wrap_ok = (^mode_c[63:8]) ^ (^fe_out_uop_w) ^ (^fe_out_meta_w) ^
                               sh_eff_sp_reg6_c[5] ^ (^sh_mode_def_q) ^ (^sh_obj_cfg_q) ^
                               (^sh_ptr_tcfg_c);
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mcu_chimera_v32_nano_wrap

`default_nettype wire
`endif // MCU_CHIMERA_V32_NANO_WRAP_SV_
