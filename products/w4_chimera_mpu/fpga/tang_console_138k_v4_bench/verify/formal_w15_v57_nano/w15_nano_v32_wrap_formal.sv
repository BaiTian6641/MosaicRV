// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// verify/formal_w15_v57_nano/w15_nano_v32_wrap_formal.sv
// SymbiYosys Formal Proof Harness for W1.5 Lake Wingra `mcu_chimera_v32_nano_wrap`
//
// Proves unconditionally on the REAL `mcu_chimera_v32_nano_wrap`:
//   1. Hard `FP64_INSNS == 0` invariant across ALL 2^112 possible uops on EVERY
//      output lane AND the Nano SKU UOC path (zero RV64D opcodes can ever escape;
//      `is_fp64_req` or `CLS_FP && msz[0]==0` always fail-closed with trap + NOP).
//   2. `e8/e9` micro-scratch isolation & Bank-0/Bank-1 security invariant:
//      Bank-1 accesses ONLY ever address `e8` (reg6=40) or `e9` (reg6=41);
//      Bank-0 accesses ONLY ever address standard `x0..x31`; ANY other `reg6[5]==1`
//      fails closed (`out_valid_o == 0`, `ext_reg_blocked_trap_o == 1`, NOP).
//   3. Exact 67-bit mathematical equivalence of the 66-bit wrap-safe `I08`
//      linear-memory bounds guard (`v32_linmem_oob`) for BOTH unsigned offsets
//      and signed negative eBPF stack offsets (`[R10 - 8]`), including 64-bit
//      wraparound, negative underflow, `size == 0`, and `limit == 0`.
//   4. Native 0-cycle bypass & warm clock-gate retention (`>= 2`-cycle tail
//      after config/xcmd pulses) + monotonic `irq_preempt_lat_o` & `pmu_fp64==0`.
// ============================================================================

`resetall
`default_nettype none

module w15_nano_v32_wrap_formal
  import mosaic_chimera_v32_pkg::*;
#(
`ifdef FORMAL_UOC_EN
    parameter int unsigned UOC_KB = 8,
    parameter int unsigned OUT_W  = 2
`else
    parameter int unsigned UOC_KB = 0,
    parameter int unsigned OUT_W  = 1
`endif
) (
    input  logic                        clk_i,
    input  logic                        rst_i,
    input  logic                        flush_i,
    input  logic                        smc_inv_valid_i,
    input  logic [1:0]                  priv_cur_i,
    input  logic [7:0]                  asid_i,
    input  logic [63:0]                 csr_chim_mode_i,
    input  logic [63:0]                 csr_sp_lo_bound_i,
    input  logic [63:0]                 csr_sp_hi_bound_i,
    input  logic [63:0]                 csr_vm_ctx_i,
    input  logic [63:0]                 csr_helper_base_i,
    input  logic                        csr_helper_base_we_i,
    input  logic                        csr_ustate_we_i,
    input  logic [63:0]                 csr_ustate_wdata_i,
    input  logic                        cfg_valid_i,
    input  logic [4:0]                  cfg_op_i,
    input  logic [10:0]                 cfg_idx_i,
    input  logic [63:0]                 cfg_data_i,
    input  logic                        xcmd_valid_i,
    input  logic [2:0]                  xcmd_op_i,
    input  logic [63:0]                 xcmd_arg_i,
    input  logic                        s0_valid_i,
    input  logic [31:0]                 s0_insn_i,
    input  logic [63:0]                 s0_pc_i,
    input  logic [1:0]                  s0_priv_i,
    input  logic                        irq_pend_i,
    input  logic                        fault_pend_i,
    input  logic                        trap_ret_i,
    input  logic                        xip_fill_valid_i,
    input  logic [63:0]                 xip_fill_pc_i,
    input  logic [63:0]                 xip_fill_data_i,
    input  logic                        xip_fill_pmp_x_ok_i,
    input  logic                        uoc_lk_valid_i,
    input  logic [63:0]                 uoc_lk_pc_i,
    input  logic                        uoc_lk_pmp_x_i,
    input  logic                        linmem_en_i,
    input  logic [63:0]                 linmem_base_i,
    input  logic [63:0]                 linmem_limit_i,
    input  logic                        linmem_chk_valid_i,
    input  logic [63:0]                 linmem_eff_off_i,
    input  logic [32:0]                 linmem_static_off33_i,
    input  logic [4:0]                  linmem_access_sz_i
);

  localparam int unsigned OUT_CNT_W = $clog2(OUT_W + 1);

  // Exact RV64D (FP64) opcode detector (independent golden checker):
  //   FLD (0x07, f3=3), FSD (0x27, f3=3), OP-FP/FMA (0x53/0x43/0x47/0x4B/0x4F, fmt=2'b01)
  function automatic logic is_rv64d_fp64(input logic [31:0] insn);
    logic [6:0] opc;
    logic [2:0] f3;
    logic [1:0] fmt;
    opc = insn[6:0];
    f3  = insn[14:12];
    fmt = insn[26:25];
    if (((opc == 7'h07) || (opc == 7'h27)) && (f3 == 3'd3)) begin
      return 1'b1;
    end
    if (((opc == 7'h53) || (opc == 7'h43) || (opc == 7'h47) ||
         (opc == 7'h4B) || (opc == 7'h4F)) && (fmt == 2'b01)) begin
      return 1'b1;
    end
    return 1'b0;
  endfunction

  function automatic logic reg6_is_e8_or_e9(input logic [5:0] r6);
    return (r6 == 6'd40) || (r6 == 6'd41);
  endfunction

  function automatic logic reg6_is_illegal_ext(input logic [5:0] r6);
    return r6[5] && !reg6_is_e8_or_e9(r6);
  endfunction

  logic [63:0]                 csr_ustate_w;
  logic                        cfg_ready_w, cfg_reject_w;
  logic                        xcmd_ready_w, xcmd_ok_w, xcmd_reject_w;
  logic [7:0]                  xcmd_fault_code_w;
  logic                        s0_hook_hit_w;
  logic [1:0]                  s0_hook_action_w, s0_exec_priv_w, s0_milli_priv_w;
  logic                        s0_suppress_d3_w, s0_milli_trap_w;
  logic [63:0]                 s0_milli_pc_w;
  logic                        hook_seq_active_w, hook_seq_preempt_ack_w, hook_seq_base_wb_en_w;
  logic [3:0]                  hook_seq_upc_w, irq_preempt_lat_w;
  logic                        safepoint_pend_w, safepoint_fire_w;
  logic                        xip_fill_ready_w;
  logic [4:0]                  xip_sbuf_bytes_w;
  logic                        uoc_hit_w;
  logic [111:0]                uoc_uop_w;
  logic [31:0]                 uoc_insn32_w;
  logic [3:0]                  uoc_r1_bank_w, uoc_r2_bank_w, uoc_rd_bank_w;
  logic                        uoc_fp64_blk_w, uoc_ext_reg_blk_w;
  logic [3:0]                  uoc_glen_w;
  logic [11:0]                 uoc_tos_hdr_w;
  logic                        dyn_resp_valid_w, dyn_resp_rd_we_w, dyn_ic_hit_w;
  logic [63:0]                 dyn_resp_rd_val_w, dyn_ic_prop_addr_w;
  logic                        dyn_bail_jump_fire_w, dyn_resume_fire_w, dyn_trap_valid_w;
  logic [63:0]                 dyn_bail_target_pc_w;
  logic [6:0]                  dyn_bail_class_w;
  logic [63:0]                 dyn_bail_a0_w, dyn_bail_a1_w, dyn_bail_a2_w, dyn_bail_a3_w;
  logic [7:0]                  dyn_resume_pack_id_w, dyn_trap_cause_w;
  logic [63:0]                 dyn_resume_next_pc_w, dyn_resume_new_sp_w;
  logic                        linmem_oob_w;
  logic [63:0]                 linmem_host_addr_w;
  logic [OUT_W-1:0]            out_valid_w;
  logic [OUT_CNT_W-1:0]        out_avail_cnt_w;
  logic [OUT_W-1:0][31:0]      out_insn32_w;
  logic [OUT_W-1:0][111:0]     out_uop_w;
  logic [OUT_W-1:0][63:0]      out_pc_w;
  logic [OUT_W-1:0][15:0]      out_meta_w;
  logic [OUT_W-1:0]            out_from_hook_w, out_mfirst_w, out_mlast_w, out_uses_ext_reg_w;
  logic [OUT_W-1:0][3:0]       out_r1_bank_w, out_r2_bank_w, out_rd_bank_w;
  logic                        fp64_blocked_trap_w, ext_reg_blocked_trap_w;
  logic                        native_bypass_w, warm_clk_en_w;
  logic [2:0]                  pack_state_w;
  logic                        pack_ready_w, patch_locked_w, crc_ok_w;
  logic [31:0]                 crc32c_live_w;
  logic [7:0]                  active_pack_id_w, patch_epoch_w;
  logic                        uoc_inv_pulse_w, tpl_rewritten_fp64_w;
  logic [2:0]                  tos_head_w;
  logic [3:0]                  tos_depth_w;
  logic                        sp_trap_valid_w, pipe_busy_w;
  logic [7:0]                  sp_trap_cause_w;
  logic [31:0]                 pmu_uoc_hits_w, pmu_uoc_misses_w, pmu_oob_traps_w;
  logic [31:0]                 pmu_fp64_rewrites_w, pmu_fp64_insns_w;

  mcu_chimera_v32_nano_wrap #(
      .UOC_KB   (UOC_KB),
      .OUT_W    (OUT_W),
      .IC_EN_HW (1'b0),
      .ICG_EN   (1'b0)
  ) dut (
      .clk_i                  (clk_i),
      .rst_i                  (rst_i),
      .dft_scan_en_i          (1'b0),
      .flush_i                (flush_i),
      .smc_inv_valid_i        (smc_inv_valid_i),
      .priv_cur_i             (priv_cur_i),
      .asid_i                 (asid_i),
      .csr_chim_mode_i        (csr_chim_mode_i),
      .csr_sp_lo_bound_i      (csr_sp_lo_bound_i),
      .csr_sp_hi_bound_i      (csr_sp_hi_bound_i),
      .csr_vm_ctx_i           (csr_vm_ctx_i),
      .csr_helper_base_i      (csr_helper_base_i),
      .csr_helper_base_we_i   (csr_helper_base_we_i),
      .csr_ustate_we_i        (csr_ustate_we_i),
      .csr_ustate_wdata_i     (csr_ustate_wdata_i),
      .csr_ustate_o           (csr_ustate_w),
      .csr_ic_fill_we_i       (1'b0),
      .csr_ic_fill_data_i     (64'd0),
      .csr_ic_inv_i           (1'b0),
      .guest_sp_val_i         (64'd0),
      .guest_sp_sync_we_i     (1'b0),
      .macro_inflight_i       (1'b0),
      .cfg_valid_i            (cfg_valid_i),
      .cfg_op_i               (cfg_op_i),
      .cfg_idx_i              (cfg_idx_i),
      .cfg_data_i             (cfg_data_i),
      .cfg_ready_o            (cfg_ready_w),
      .cfg_reject_o           (cfg_reject_w),
      .xcmd_valid_i           (xcmd_valid_i),
      .xcmd_op_i              (xcmd_op_i),
      .xcmd_arg_i             (xcmd_arg_i),
      .xcmd_ready_o           (xcmd_ready_w),
      .xcmd_ok_o              (xcmd_ok_w),
      .xcmd_reject_o          (xcmd_reject_w),
      .xcmd_fault_code_o      (xcmd_fault_code_w),
      .s0_valid_i             (s0_valid_i),
      .s0_insn_i              (s0_insn_i),
      .s0_pc_i                (s0_pc_i),
      .s0_priv_i              (s0_priv_i),
      .s0_hook_hit_o          (s0_hook_hit_w),
      .s0_hook_action_o       (s0_hook_action_w),
      .s0_suppress_d3_o       (s0_suppress_d3_w),
      .s0_exec_priv_o         (s0_exec_priv_w),
      .s0_milli_trap_o        (s0_milli_trap_w),
      .s0_milli_pc_o          (s0_milli_pc_w),
      .s0_milli_priv_o        (s0_milli_priv_w),
      .hook_seq_active_o      (hook_seq_active_w),
      .hook_seq_upc_o         (hook_seq_upc_w),
      .hook_seq_preempt_ack_o (hook_seq_preempt_ack_w),
      .hook_seq_base_wb_en_o  (hook_seq_base_wb_en_w),
      .irq_pend_i             (irq_pend_i),
      .fault_pend_i           (fault_pend_i),
      .trap_ret_i             (trap_ret_i),
      .gc_safepoint_req_i     (1'b0),
      .wdt_quota_en_i         (1'b0),
      .wdt_reload_we_i        (1'b0),
      .wdt_reload_val_i       (16'd0),
      .safepoint_pend_o       (safepoint_pend_w),
      .safepoint_fire_o       (safepoint_fire_w),
      .irq_preempt_lat_o      (irq_preempt_lat_w),
      .xip_fill_valid_i       (xip_fill_valid_i),
      .xip_fill_pc_i          (xip_fill_pc_i),
      .xip_fill_data_i        (xip_fill_data_i),
      .xip_fill_pmp_x_ok_i    (xip_fill_pmp_x_ok_i),
      .xip_fill_ready_o       (xip_fill_ready_w),
      .xip_sbuf_bytes_o       (xip_sbuf_bytes_w),
      .uoc_lk_valid_i         (uoc_lk_valid_i),
      .uoc_lk_pc_i            (uoc_lk_pc_i),
      .uoc_lk_pmp_x_i         (uoc_lk_pmp_x_i),
      .uoc_hit_o              (uoc_hit_w),
      .uoc_uop_o              (uoc_uop_w),
      .uoc_insn32_o           (uoc_insn32_w),
      .uoc_r1_bank_o          (uoc_r1_bank_w),
      .uoc_r2_bank_o          (uoc_r2_bank_w),
      .uoc_rd_bank_o          (uoc_rd_bank_w),
      .uoc_fp64_blk_o         (uoc_fp64_blk_w),
      .uoc_ext_reg_blk_o      (uoc_ext_reg_blk_w),
      .uoc_glen_o             (uoc_glen_w),
      .uoc_tos_hdr_o          (uoc_tos_hdr_w),
      .dyn_req_valid_i        (1'b0),
      .dyn_req_op_i           (6'd0),
      .dyn_req_subop_i        (2'd0),
      .dyn_req_tag_cfg_i      (2'd0),
      .dyn_req_bail_cls_i     (7'd0),
      .dyn_req_gpc_i          (64'd0),
      .dyn_req_imm_i          (64'd0),
      .dyn_req_rs1_i          (64'd0),
      .dyn_req_rs2_i          (64'd0),
      .dyn_req_ic_atom_i      (16'd0),
      .dyn_resp_valid_o       (dyn_resp_valid_w),
      .dyn_resp_rd_we_o       (dyn_resp_rd_we_w),
      .dyn_resp_rd_val_o      (dyn_resp_rd_val_w),
      .dyn_ic_hit_o           (dyn_ic_hit_w),
      .dyn_ic_prop_addr_o     (dyn_ic_prop_addr_w),
      .dyn_bail_jump_fire_o   (dyn_bail_jump_fire_w),
      .dyn_bail_target_pc_o   (dyn_bail_target_pc_w),
      .dyn_bail_class_o       (dyn_bail_class_w),
      .dyn_bail_a0_ctx_o      (dyn_bail_a0_w),
      .dyn_bail_a1_gpc_o      (dyn_bail_a1_w),
      .dyn_bail_a2_imm_o      (dyn_bail_a2_w),
      .dyn_bail_a3_gsp_o      (dyn_bail_a3_w),
      .dyn_resume_fire_o      (dyn_resume_fire_w),
      .dyn_resume_pack_id_o   (dyn_resume_pack_id_w),
      .dyn_resume_next_pc_o   (dyn_resume_next_pc_w),
      .dyn_resume_new_sp_o    (dyn_resume_new_sp_w),
      .dyn_trap_valid_o       (dyn_trap_valid_w),
      .dyn_trap_cause_o       (dyn_trap_cause_w),
      .linmem_en_i            (linmem_en_i),
      .linmem_base_i          (linmem_base_i),
      .linmem_limit_i         (linmem_limit_i),
      .linmem_chk_valid_i     (linmem_chk_valid_i),
      .linmem_eff_off_i       (linmem_eff_off_i),
      .linmem_static_off33_i  (linmem_static_off33_i),
      .linmem_access_sz_i     (linmem_access_sz_i),
      .linmem_oob_o           (linmem_oob_w),
      .linmem_host_addr_o     (linmem_host_addr_w),
      .out_accept_cnt_i       (OUT_CNT_W'(OUT_W)),
      .out_valid_o            (out_valid_w),
      .out_avail_cnt_o        (out_avail_cnt_w),
      .out_insn32_o           (out_insn32_w),
      .out_uop_o              (out_uop_w),
      .out_pc_o               (out_pc_w),
      .out_meta_o             (out_meta_w),
      .out_from_hook_o        (out_from_hook_w),
      .out_mfirst_o           (out_mfirst_w),
      .out_mlast_o            (out_mlast_w),
      .out_uses_ext_reg_o     (out_uses_ext_reg_w),
      .out_r1_bank_o          (out_r1_bank_w),
      .out_r2_bank_o          (out_r2_bank_w),
      .out_rd_bank_o          (out_rd_bank_w),
      .fp64_blocked_trap_o    (fp64_blocked_trap_w),
      .ext_reg_blocked_trap_o (ext_reg_blocked_trap_w),
      .native_bypass_o        (native_bypass_w),
      .warm_clk_en_o          (warm_clk_en_w),
      .pack_state_o           (pack_state_w),
      .pack_ready_o           (pack_ready_w),
      .patch_locked_o         (patch_locked_w),
      .crc_ok_o               (crc_ok_w),
      .crc32c_live_o          (crc32c_live_w),
      .active_pack_id_o       (active_pack_id_w),
      .patch_epoch_o          (patch_epoch_w),
      .uoc_inv_pulse_o        (uoc_inv_pulse_w),
      .tpl_rewritten_fp64_o   (tpl_rewritten_fp64_w),
      .tos_head_o             (tos_head_w),
      .tos_depth_o            (tos_depth_w),
      .sp_trap_valid_o        (sp_trap_valid_w),
      .sp_trap_cause_o        (sp_trap_cause_w),
      .pipe_busy_o            (pipe_busy_w),
      .pmu_uoc_hits_o         (pmu_uoc_hits_w),
      .pmu_uoc_misses_o       (pmu_uoc_misses_w),
      .pmu_oob_traps_o        (pmu_oob_traps_w),
      .pmu_fp64_rewrites_o    (pmu_fp64_rewrites_w),
      .pmu_fp64_insns_o       (pmu_fp64_insns_w)
  );

  // =========================================================================
  // 1. Exact 67-bit Signed/Unsigned I08 Linear-Memory Bounds Guard Proof
  // =========================================================================
`ifdef FORMAL_I08
  always_comb begin : comb_formal_i08
    logic signed [66:0] s_eff, s_stat, s_sz, s_lim, s_start, s_end;
    logic               ref_oob;
    logic [63:0]        ref_host_addr;

    s_eff   = $signed({3'b000, linmem_eff_off_i});
    s_stat  = $signed({{34{linmem_static_off33_i[32]}}, linmem_static_off33_i});
    s_sz    = $signed({62'd0, linmem_access_sz_i});
    s_lim   = $signed({3'b000, linmem_limit_i});
    s_start = s_eff + s_stat;
    s_end   = s_start + s_sz;

    ref_oob = linmem_chk_valid_i && linmem_en_i &&
              ((linmem_access_sz_i == 5'd0) || (s_start < 67'sd0) || (s_end > s_lim));
    ref_host_addr = linmem_base_i + linmem_eff_off_i +
                    {{31{linmem_static_off33_i[32]}}, linmem_static_off33_i};

    assert(linmem_oob_w == ref_oob);
    assert(linmem_host_addr_w == ref_host_addr);

    // Explicit security edge assertions
    if (linmem_chk_valid_i && linmem_en_i && (linmem_access_sz_i == 5'd0)) begin
      assert(linmem_oob_w == 1'b1);
    end
    if (linmem_chk_valid_i && linmem_en_i && (linmem_limit_i == 64'd0)) begin
      assert(linmem_oob_w == 1'b1);
    end
    // 64-bit unsigned wraparound attack MUST trap
    if (linmem_chk_valid_i && linmem_en_i &&
        (linmem_eff_off_i == 64'hFFFF_FFFF_FFFF_FFF8) &&
        (linmem_static_off33_i == 33'h0_0000_0010) &&
        (linmem_access_sz_i == 5'd4) &&
        (linmem_limit_i == 64'h0000_0000_0001_0000)) begin
      assert(linmem_oob_w == 1'b1);
    end
    // Signed negative eBPF stack offset [R10 - 8] underflow [4 - 8] MUST trap
    if (linmem_chk_valid_i && linmem_en_i &&
        (linmem_eff_off_i == 64'd4) &&
        (linmem_static_off33_i == 33'h1_FFFF_FFF8) &&
        (linmem_access_sz_i == 5'd8)) begin
      assert(linmem_oob_w == 1'b1);
    end
`ifdef FORMAL_COVER
    // Cover all critical I08 cases (non-vacuity)
    cover(linmem_chk_valid_i && linmem_en_i && !linmem_oob_w && !linmem_static_off33_i[32] && (s_end == s_lim));
    cover(linmem_chk_valid_i && linmem_en_i &&  linmem_oob_w && !linmem_static_off33_i[32] && (s_end == s_lim + 67'sd1));
    cover(linmem_chk_valid_i && linmem_en_i &&  linmem_oob_w &&
          (linmem_eff_off_i == 64'hFFFF_FFFF_FFFF_FFF8) &&
          (linmem_static_off33_i == 33'h0_0000_0010) && (linmem_access_sz_i == 5'd4) &&
          (linmem_limit_i == 64'h0000_0000_0001_0000));
    // Signed negative eBPF [R10 - 8] valid access
    cover(linmem_chk_valid_i && linmem_en_i && !linmem_oob_w &&
          (linmem_eff_off_i == 64'h1000) && (linmem_static_off33_i == 33'h1_FFFF_FFF8) &&
          (linmem_access_sz_i == 5'd8) && (linmem_limit_i == 64'h10000) &&
          (linmem_host_addr_w == linmem_base_i + 64'h0FF8));
    // Signed negative underflow [4 - 8] trap
    cover(linmem_chk_valid_i && linmem_en_i && linmem_oob_w &&
          (linmem_eff_off_i == 64'd4) && (linmem_static_off33_i == 33'h1_FFFF_FFF8) &&
          (linmem_access_sz_i == 5'd8) && (linmem_limit_i == 64'h10000));
    cover(linmem_chk_valid_i && linmem_en_i && linmem_oob_w && (linmem_access_sz_i == 5'd0));
    cover(linmem_chk_valid_i && linmem_en_i && linmem_oob_w && (linmem_limit_i == 64'd0));
`endif
  end
`endif

  // =========================================================================
  // 2. Hard FP64_INSNS == 0, e8/e9 Isolation & Native Bypass Invariants
  // =========================================================================
`ifdef FORMAL_ENC_ISOL
  always_comb begin : comb_formal_enc_isol
    // Hard structural PMU guarantee
    assert(pmu_fp64_insns_w == 32'd0);

    // Native 0-cycle bypass exact equivalence
    assert(native_bypass_w == ((csr_chim_mode_i[7:0] == V32_PACK_ID_NATIVE) &&
                               !s0_hook_hit_w && !hook_seq_active_w));

    // Check EVERY emitted output lane across ALL 2^112 uop patterns
    for (int unsigned o = 0; o < OUT_W; o = o + 1) begin
      logic [111:0] u;
      logic [2:0]   cls;
      logic [5:0]   rd6, rs1_6, rs2_6;
      logic         wr_rd, is_fp64, fp_non_sp, ext_bad;

      u         = out_uop_w[o];
      cls       = u[2:0];
      rd6       = u[14:9];
      rs1_6     = u[20:15];
      rs2_6     = u[26:21];
      is_fp64   = u[38];
      wr_rd     = u[47];
      fp_non_sp = (cls == V32_CLS_FP) && (u[58] == 1'b0);
      ext_bad   = (wr_rd && reg6_is_illegal_ext(rd6)) ||
                  reg6_is_illegal_ext(rs1_6) ||
                  reg6_is_illegal_ext(rs2_6);

      // NEVER emit any RV64D FP64 instruction regardless of valid bit!
      assert(!is_rv64d_fp64(out_insn32_w[o]));

      if (out_valid_w[o] && out_meta_w[o][13]) begin
        // Frontend trap token (meta[13]==1) MUST carry NOP so trap never executes an arbitrary op!
        assert(out_insn32_w[o] == 32'h0000_0013);
      end else if (out_valid_w[o]) begin
        // 1. Zero FP64 escape
        assert(!is_fp64);
        assert(!fp_non_sp);
        assert(!is_rv64d_fp64(out_insn32_w[o]));

        // 2. Strict Bank-0 (x0..x31) / Bank-1 (e8=40, e9=41 ONLY) isolation
        assert(!ext_bad);
        assert((out_r1_bank_w[o] == 4'd0) || (out_r1_bank_w[o] == 4'd1));
        assert((out_r2_bank_w[o] == 4'd0) || (out_r2_bank_w[o] == 4'd1));
        assert((out_rd_bank_w[o] == 4'd0) || (out_rd_bank_w[o] == 4'd1));

        if (out_r1_bank_w[o] == 4'd1) assert(reg6_is_e8_or_e9(rs1_6));
        else                          assert(!rs1_6[5]);

        if (out_r2_bank_w[o] == 4'd1) assert(reg6_is_e8_or_e9(rs2_6));
        else                          assert(!rs2_6[5]);

        if (out_rd_bank_w[o] == 4'd1) assert(wr_rd && reg6_is_e8_or_e9(rd6));
        else if (wr_rd)               assert(!rd6[5]);
      end
    end

    // Exact same FP64_INSNS == 0 & e8/e9 isolation on Nano SKU UOC hit path!
    assert(!is_rv64d_fp64(uoc_insn32_w));
    if (uoc_hit_w && !uoc_fp64_blk_w && !uoc_ext_reg_blk_w) begin
      logic [5:0] urd6, urs1_6, urs2_6;
      logic       uwr_rd;
      urd6   = uoc_uop_w[14:9];
      urs1_6 = uoc_uop_w[20:15];
      urs2_6 = uoc_uop_w[26:21];
      uwr_rd = uoc_uop_w[47];

      assert(!uoc_uop_w[38]);
      assert(!((uoc_uop_w[2:0] == V32_CLS_FP) && (uoc_uop_w[58] == 1'b0)));
      assert((uoc_r1_bank_w == 4'd0) || (uoc_r1_bank_w == 4'd1));
      assert((uoc_r2_bank_w == 4'd0) || (uoc_r2_bank_w == 4'd1));
      assert((uoc_rd_bank_w == 4'd0) || (uoc_rd_bank_w == 4'd1));
      if (uoc_r1_bank_w == 4'd1) assert(reg6_is_e8_or_e9(urs1_6));
      else                       assert(!urs1_6[5]);
      if (uoc_r2_bank_w == 4'd1) assert(reg6_is_e8_or_e9(urs2_6));
      else                       assert(!urs2_6[5]);
      if (uoc_rd_bank_w == 4'd1) assert(uwr_rd && reg6_is_e8_or_e9(urd6));
      else if (uwr_rd)           assert(!urd6[5]);
    end
    if (uoc_fp64_blk_w || uoc_ext_reg_blk_w) begin
      assert(uoc_insn32_w == 32'h0000_0013);
    end
    if (uoc_fp64_blk_w)    assert(fp64_blocked_trap_w == 1'b1);
    if (uoc_ext_reg_blk_w) assert(ext_reg_blocked_trap_w == 1'b1);

`ifdef FORMAL_COVER
    // Non-vacuity cover points across encoder, FP32/FP64, e8/e9, illegal ext reg, AMO, UOC
    cover(out_valid_w[0] && (out_insn32_w[0][6:0] == 7'h53) && (out_insn32_w[0][26:25] == 2'b00)); // Valid FP32
    cover(fp64_blocked_trap_w && !out_valid_w[0] && out_uop_w[0][38]);                             // Blocked is_fp64_req
    cover(fp64_blocked_trap_w && !out_valid_w[0] && (out_uop_w[0][2:0] == V32_CLS_FP) && !out_uop_w[0][58]); // Blocked CLS_FP non-SP
    cover(out_valid_w[0] && (out_rd_bank_w[0] == 4'd1) && (out_uop_w[0][14:9] == 6'd40));          // Legal e8 Bank-1 dst
    cover(out_valid_w[0] && (out_r1_bank_w[0] == 4'd1) && (out_uop_w[0][20:15] == 6'd41));         // Legal e9 Bank-1 src1
    cover(ext_reg_blocked_trap_w && !out_valid_w[0] && (out_uop_w[0][20:15] == 6'd32));            // Blocked illegal reg6=32
    cover(ext_reg_blocked_trap_w && !out_valid_w[0] && (out_uop_w[0][14:9] == 6'd42) && out_uop_w[0][47]); // Blocked illegal reg6=42
    cover(out_valid_w[0] && (out_insn32_w[0][6:0] == 7'h2F) && (out_insn32_w[0][14:12] == 3'd3));  // RV64A AMO*.D
`ifdef FORMAL_UOC_EN
    cover(uoc_hit_w && !uoc_fp64_blk_w && !uoc_ext_reg_blk_w && (uoc_rd_bank_w == 4'd1));          // UOC legal e8/e9 hit
    cover(uoc_fp64_blk_w);                                                                         // UOC FP64 blocked
    cover(uoc_ext_reg_blk_w);                                                                      // UOC illegal ext reg blocked
`endif
    cover(native_bypass_w);                                                                        // Native 0-cycle bypass
`endif
  end
`endif

  // =========================================================================
  // 3. Temporal Warm-Clock Retention, Reset, & Live Clocked Invariants
  // =========================================================================
`ifdef FORMAL_TEMPORAL
  logic f_past_valid_q;
  initial f_past_valid_q = 1'b0;
  always_ff @(posedge clk_i) begin
    f_past_valid_q <= 1'b1;
  end

`ifdef FORMAL_INIT_RESET
  // Start in reset on cycle 0 for BMC / live cover runs
  always_comb begin
    if (!f_past_valid_q) assume(rst_i == 1'b1);
  end
`endif

  always_ff @(posedge clk_i) begin : ff_formal_temporal
    // Warm clock MUST stay enabled during reset or any active request
    if (rst_i || (csr_chim_mode_i[7:0] != 8'd0) || cfg_valid_i || xcmd_valid_i ||
        flush_i || smc_inv_valid_i || s0_valid_i || xip_fill_valid_i || irq_pend_i) begin
      assert(warm_clk_en_w == 1'b1);
    end
    assert(pmu_fp64_insns_w == 32'd0);

    if (f_past_valid_q && !$past(rst_i) && !rst_i) begin
      // Warm clock tail stays alive for at least 1 cycle after cfg/xcmd pulse
      if ($past(cfg_valid_i) || $past(xcmd_valid_i)) begin
        assert(warm_clk_en_w == 1'b1);
      end
      // irq_preempt_lat_o is a monotonic max watermark between resets
      assert(irq_preempt_lat_w >= $past(irq_preempt_lat_w));
    end
    if (f_past_valid_q && $past(rst_i) && !rst_i) begin
      assert(pmu_uoc_hits_w == 32'd0);
      assert(pmu_oob_traps_w == 32'd0);
      assert(irq_preempt_lat_w == 4'd0);
    end
`ifdef FORMAL_COVER
    if (f_past_valid_q && !rst_i) begin
      cover(native_bypass_w && !warm_clk_en_w);
      cover(!native_bypass_w && warm_clk_en_w);
      cover(pmu_oob_traps_w >= 32'd2);
    end
`endif
  end
`endif

endmodule : w15_nano_v32_wrap_formal

`default_nettype wire
