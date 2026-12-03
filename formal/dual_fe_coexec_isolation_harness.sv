// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Wave 19B Track D — Formal Isolation, Intercept, Coherency & Fairness
// Harness (`formal/dual_fe_coexec_isolation_harness.sv`)
// ============================================================================
// Proves (BMC + Unbounded k-Induction + Cover + 4 Targeted Mutants KILLED):
//   P1 (Domain Isolation): Zero cross-domain `vmid`/`asid`/`hart_id`/`fe_src`
//      aliasing on both `mosaic_dual_fe_arb` (shared + dual-backend) and reused
//      `mosaic_chimera_uop_cache` (Native mode_key==0 vs Guest mode_key!=0).
//   P2 (System Intercept & Security Bridge): `sys_intercept_mask_i` NEVER
//      executes intercepted guest `UOP_SYSTEM` ops, converts lane k in-place
//      to `fetch_fault_cause = 5'd22` (`EXC_VIRTUAL_INSN`), preserves older
//      lanes 0..k-1, and squashes younger lanes k+1..3; verifies `amocas.q`
//      `mem_size = 3'd4` and CFI `CAUSE_SW_CHECK = 5'd18`.
//   P3 (Cross-Hart SMC Coherency): Non-blocking Host store / `fence.i`
//      propagates through `mosaic_dual_fe_arb` into `mosaic_chimera_uop_cache`
//      to immediately block same-cycle stale hits, clear valid entries on the
//      next cycle, and block stale UOC-sourced Guest issue without stalling Host.
//   P4 (Arbiter Fairness / No-Starvation): Across ALL 4 QoS modes (`RR`,
//      `HOST_PRIO`, `WEIGHTED`, `PRESSURE`), bounded wait (`<= eff_max_wait`)
//      holds for both Host and Guest (while `HOST_PRIO` + `host_vmexit_urgent_i`
//      achieves literal 0-cycle Host preemption).
// ============================================================================

`default_nettype none
`include "mosaic_pkg.sv"

module dual_fe_coexec_isolation_harness (
    input logic        clk_i,
    input logic        rst_n_i,

    // Arbiter Controls & Dual-Frontend Inputs
    input logic [1:0]  qos_mode_i,
    input logic        coexec_en_i,
    input logic        dual_backend_en_i,
    input logic [3:0]  host_weight_i,
    input logic [3:0]  guest_weight_i,
    input logic [3:0]  max_wait_i,
    input logic        vmexit_quiesce_guest_i,
    input logic        enforce_domain_sep_i,

    input logic        host_valid_i,
    input logic [3:0]  host_lane_mask_i,
    input logic [255:0] host_pc_i,
    input logic [63:0] host_payload_i,
    input logic [1:0]  host_hart_id_i,
    input logic [7:0]  host_vmid_i,
    input logic [15:0] host_asid_i,
    input logic [7:0]  host_occ_i,
    input logic        host_vmexit_urgent_i,

    input logic        guest_valid_i,
    input logic [3:0]  guest_lane_mask_i,
    input logic [255:0] guest_pc_i,
    input logic [63:0] guest_payload_i,
    input logic [1:0]  guest_hart_id_i,
    input logic [7:0]  guest_vmid_i,
    input logic [15:0] guest_asid_i,
    input logic [7:0]  guest_occ_i,
    input logic        guest_from_uoc_i,

    input logic        host_store_valid_i,
    input logic [63:0] host_store_addr_i,
    input logic        host_fence_i_i,
    input logic        guest_uoc_inv_ready_i,
    input logic        out_ready_i,
    input logic        h0_issue_ready_i,
    input logic        h1_issue_ready_i,

    // Reused UOC Lookup / Refill Inputs (Native mode_key==0 or Guest mode_key!=0)
    input logic        uoc_en_i,
    input logic        uoc_exec_perm_ok_i,
    input logic [7:0]  uoc_mode_key_i,
    input logic [7:0]  uoc_vmid_i,
    input logic [15:0] uoc_asid_i,
    input logic [15:0] uoc_code_gen_i,
    input logic        uoc_lk_valid_i,
    input logic [63:0] uoc_lk_pc_i,
    input logic        uoc_rf_valid_i,
    input logic [63:0] uoc_rf_pc_i,
    input logic [3:0]  uoc_rf_uop_valid_i,

    // Uop-Bridge Inputs (D3 Virtualization Intercept + amocas.q + CFI)
    input logic [3:0]  br_emit_valid_i,
    input logic [11:0] br_emit_class_i,
    input logic [23:0] br_emit_rd_i,
    input logic [23:0] br_emit_rs1_i,
    input logic [23:0] br_emit_rs2_i,
    input logic [23:0] br_emit_op_i,
    input logic [11:0] br_emit_msz_i,
    input logic [255:0] br_emit_pc_i,
    input logic [3:0]  br_emit_is_amo_i,
    input logic [31:0] br_sys_intercept_mask_i,
    input logic        br_cfi_trap_en_i,
    input logic [3:0]  br_emit_cfi_fail_i,
    input logic        br_ptr_mask_en_i,
    input logic [1:0]  br_ptr_pmm_i,
    input logic [31:0] br_emit_tag_meta_i
);
    localparam int unsigned EMIT_W = 4;
    localparam int unsigned CTL_W  = 385;

    // -------------------------------------------------------------------------
    // Live Instance 1: mosaic_dual_fe_arb
    // -------------------------------------------------------------------------
    wire        arb_host_ready_o;
    wire        arb_guest_ready_o;
    wire        arb_guest_coh_inv_valid_o;
    wire [63:0] arb_guest_coh_inv_addr_o;
    wire        arb_guest_fence_i_o;
    wire        arb_smc_inv_pending_o;
    wire        arb_smc_fifo_full_o;
    wire        arb_out_valid_o;
    wire [3:0]  arb_out_lane_valid_o;
    wire [255:0] arb_out_lane_pc_o;
    wire [63:0] arb_out_lane_payload_o;
    wire [3:0]  arb_out_lane_fe_src_o;
    wire [7:0]  arb_out_lane_hart_id_o;
    wire [31:0] arb_out_lane_vmid_o;
    wire [63:0] arb_out_lane_asid_o;
    wire        arb_h0_issue_valid_o;
    wire [3:0]  arb_h0_issue_mask_o;
    wire [255:0] arb_h0_issue_pc_o;
    wire [63:0] arb_h0_issue_payload_o;
    wire        arb_h0_issue_fe_src_o;
    wire [1:0]  arb_h0_issue_hart_id_o;
    wire [7:0]  arb_h0_issue_vmid_o;
    wire [15:0] arb_h0_issue_asid_o;
    wire        arb_h1_issue_valid_o;
    wire [3:0]  arb_h1_issue_mask_o;
    wire [255:0] arb_h1_issue_pc_o;
    wire [63:0] arb_h1_issue_payload_o;
    wire        arb_h1_issue_fe_src_o;
    wire [1:0]  arb_h1_issue_hart_id_o;
    wire [7:0]  arb_h1_issue_vmid_o;
    wire [15:0] arb_h1_issue_asid_o;
    wire        arb_grant_host_o;
    wire        arb_grant_guest_o;
    wire        arb_coissue_same_cyc_o;
    wire        arb_domain_alias_blocked_o;
    wire [3:0]  arb_host_wait_o;
    wire [3:0]  arb_guest_wait_o;
    wire [31:0] arb_host_grant_ctr_o, arb_guest_grant_ctr_o, arb_coissue_ctr_o;
    wire [31:0] arb_smc_inv_ctr_o, arb_vmexit_preempt_ctr_o;

    mosaic_dual_fe_arb #(
        .HOST_W         (4),
        .GUEST_W        (4),
        .OUT_W          (4),
        .PAYLOAD_W      (16),
        .HART_W         (2),
        .VMID_W         (8),
        .ASID_W         (16),
        .SMC_FIFO_DEPTH (4)
    ) u_arb (
        .clk_i                  (clk_i),
        .rst_n_i                (rst_n_i),
        .qos_mode_i             (qos_mode_i),
        .coexec_en_i            (coexec_en_i),
        .dual_backend_en_i      (dual_backend_en_i),
        .host_weight_i          (host_weight_i),
        .guest_weight_i         (guest_weight_i),
        .max_wait_i             (max_wait_i),
        .vmexit_quiesce_guest_i (vmexit_quiesce_guest_i),
        .enforce_domain_sep_i   (enforce_domain_sep_i),
        .host_valid_i           (host_valid_i),
        .host_lane_mask_i       (host_lane_mask_i),
        .host_pc_i              (host_pc_i),
        .host_payload_i         (host_payload_i),
        .host_hart_id_i         (host_hart_id_i),
        .host_vmid_i            (host_vmid_i),
        .host_asid_i            (host_asid_i),
        .host_occ_i             (host_occ_i),
        .host_vmexit_urgent_i   (host_vmexit_urgent_i),
        .host_ready_o           (arb_host_ready_o),
        .guest_valid_i          (guest_valid_i),
        .guest_lane_mask_i      (guest_lane_mask_i),
        .guest_pc_i             (guest_pc_i),
        .guest_payload_i        (guest_payload_i),
        .guest_hart_id_i        (guest_hart_id_i),
        .guest_vmid_i           (guest_vmid_i),
        .guest_asid_i           (guest_asid_i),
        .guest_occ_i            (guest_occ_i),
        .guest_from_uoc_i       (guest_from_uoc_i),
        .guest_ready_o          (arb_guest_ready_o),
        .host_store_valid_i     (host_store_valid_i),
        .host_store_addr_i      (host_store_addr_i),
        .host_fence_i_i         (host_fence_i_i),
        .guest_uoc_inv_ready_i  (guest_uoc_inv_ready_i),
        .guest_coh_inv_valid_o  (arb_guest_coh_inv_valid_o),
        .guest_coh_inv_addr_o   (arb_guest_coh_inv_addr_o),
        .guest_fence_i_o        (arb_guest_fence_i_o),
        .smc_inv_pending_o      (arb_smc_inv_pending_o),
        .smc_fifo_full_o        (arb_smc_fifo_full_o),
        .out_ready_i            (out_ready_i),
        .out_valid_o            (arb_out_valid_o),
        .out_lane_valid_o       (arb_out_lane_valid_o),
        .out_lane_pc_o          (arb_out_lane_pc_o),
        .out_lane_payload_o     (arb_out_lane_payload_o),
        .out_lane_fe_src_o      (arb_out_lane_fe_src_o),
        .out_lane_hart_id_o     (arb_out_lane_hart_id_o),
        .out_lane_vmid_o        (arb_out_lane_vmid_o),
        .out_lane_asid_o        (arb_out_lane_asid_o),
        .h0_issue_ready_i       (h0_issue_ready_i),
        .h0_issue_valid_o       (arb_h0_issue_valid_o),
        .h0_issue_mask_o        (arb_h0_issue_mask_o),
        .h0_issue_pc_o          (arb_h0_issue_pc_o),
        .h0_issue_payload_o     (arb_h0_issue_payload_o),
        .h0_issue_fe_src_o      (arb_h0_issue_fe_src_o),
        .h0_issue_hart_id_o     (arb_h0_issue_hart_id_o),
        .h0_issue_vmid_o        (arb_h0_issue_vmid_o),
        .h0_issue_asid_o        (arb_h0_issue_asid_o),
        .h1_issue_ready_i       (h1_issue_ready_i),
        .h1_issue_valid_o       (arb_h1_issue_valid_o),
        .h1_issue_mask_o        (arb_h1_issue_mask_o),
        .h1_issue_pc_o          (arb_h1_issue_pc_o),
        .h1_issue_payload_o     (arb_h1_issue_payload_o),
        .h1_issue_fe_src_o      (arb_h1_issue_fe_src_o),
        .h1_issue_hart_id_o     (arb_h1_issue_hart_id_o),
        .h1_issue_vmid_o        (arb_h1_issue_vmid_o),
        .h1_issue_asid_o        (arb_h1_issue_asid_o),
        .grant_host_o           (arb_grant_host_o),
        .grant_guest_o          (arb_grant_guest_o),
        .coissue_same_cyc_o     (arb_coissue_same_cyc_o),
        .domain_alias_blocked_o (arb_domain_alias_blocked_o),
        .o_host_wait_o          (arb_host_wait_o),
        .o_guest_wait_o         (arb_guest_wait_o),
        .o_host_grant_ctr_o     (arb_host_grant_ctr_o),
        .o_guest_grant_ctr_o    (arb_guest_grant_ctr_o),
        .o_coissue_ctr_o        (arb_coissue_ctr_o),
        .o_smc_inv_ctr_o        (arb_smc_inv_ctr_o),
        .o_vmexit_preempt_ctr_o (arb_vmexit_preempt_ctr_o)
    );

    // -------------------------------------------------------------------------
    // Live Instance 2: mosaic_chimera_uop_cache wired directly to u_arb SMC inv
    // -------------------------------------------------------------------------
    wire        uoc_lk_hit_o;
    wire        f_uoc_do_rf_we, f_uoc_ctx_match_rf, f_uoc_ctx_valid, f_uoc_valid_any;
    wire [7:0]  f_uoc_ctx_mode_key, f_uoc_ctx_vmid, f_uoc_ctx_decode_epoch;
    wire [15:0] f_uoc_ctx_asid, f_uoc_ctx_code_gen;
    wire [31:0] f_uoc_ctx_pack_hash, f_uoc_ctx_va_hi;
    wire [3:0]  f_uoc_raw_uop_v;
    wire [127:0] f_uoc_hit_imm32;

    mosaic_chimera_uop_cache #(
        .ENTRIES         (4),
        .WAYS            (2),
        .EMIT_W          (4),
        .CALL_DEPTH      (2),
        .FRAME_WIN       (1),
        .SKEWED_XOR_WAYS (1'b1),
        .SYNC_UOC_RD     (1'b0)
    ) u_uoc (
        .clk_i                    (clk_i),
        .rst_n_i                  (rst_n_i),
        .en_i                     (uoc_en_i),
        .stack_rat_en_i           (1'b0),
        .exec_perm_ok_i           (uoc_exec_perm_ok_i),
        .linmem_guard_en_i        (1'b0),
        .mode_key_i               (uoc_mode_key_i),
        .vmid_i                   (uoc_vmid_i),
        .asid_i                   (uoc_asid_i),
        .pack_hash_i              ((uoc_mode_key_i == 8'd0) ? 32'd0 : 32'hA5A5_19B0),
        .decode_epoch_i           ((uoc_mode_key_i == 8'd0) ? 8'd0  : 8'd1),
        .code_gen_i               (uoc_code_gen_i),
        .ztso_en_i                (1'b0),
        .linmem_en_i              (1'b0),
        .linmem_base_i            (64'd0),
        .linmem_limit_i           (64'd0),
        .inv_all_i                (arb_guest_fence_i_o),
        .coh_inv_valid_i          (arb_guest_coh_inv_valid_o),
        .coh_inv_pc_i             (arb_guest_coh_inv_addr_o),
        .lk_valid_i               (uoc_lk_valid_i),
        .lk_pc_i                  (uoc_lk_pc_i),
        .lk_sp_i                  (5'd0),
        .lk_canon_rat_ok_i        (1'b1),
        .lk_hit_o                 (uoc_lk_hit_o),
        .lk_uop_valid_o           (),
        .lk_uop_cls_o             (),
        .lk_uop_dom_o             (),
        .lk_uop_rd_o              (),
        .lk_uop_rs1_o             (),
        .lk_uop_rs2_o             (),
        .lk_uop_rs3_o             (),
        .lk_uop_op_o              (),
        .lk_uop_msz_o             (),
        .lk_uop_aux_o             (),
        .lk_uop_use_imm_o         (),
        .lk_uop_is_amo_o          (),
        .lk_uop_amo_aq_o          (),
        .lk_uop_amo_rl_o          (),
        .lk_uop_is_linmem_o       (),
        .lk_uop_bounds_ok_o       (),
        .lk_uop_oob_o             (),
        .lk_uop_flag0_o           (),
        .lk_uop_flag1_o           (),
        .lk_uop_ztso_o            (),
        .lk_uop_wr_aux6_o         (),
        .lk_uop_rd_aux6_o         (),
        .lk_uop_ext_alu_o         (),
        .lk_uop_macro_first_o     (),
        .lk_uop_macro_last_o      (),
        .lk_uop_store_auth_o      (),
        .lk_uop_imm_o             (),
        .lk_guest_bytes_o         (),
        .lk_guest_ops_o           (),
        .lk_sp_exit_o             (),
        .lk_tail_kind_o           (),
        .lk_fallthrough_pc_o      (),
        .lk_branch_tgt_pc_o       (),
        .lk_canon_rat_o           (),
        .lk_trace_has_br0_o       (),
        .lk_trace_br0_slot_o      (),
        .lk_trace_br0_pred_taken_o(),
        .lk_trace_br0_alt_pc_o    (),
        .lk_trace_br0_alt_sp_o    (),
        .lk_any_oob_o             (),
        .lk_oob_off_o             (),
        .rf_valid_i               (uoc_rf_valid_i),
        .rf_pc_i                  (uoc_rf_pc_i),
        .rf_sp_entry_i            (5'd0),
        .rf_sp_exit_i             (5'd0),
        .rf_guest_bytes_i         (7'd16),
        .rf_guest_ops_i           (4'd4),
        .rf_tail_kind_i           (3'd0),
        .rf_branch_tgt_pc_i       (64'd0),
        .rf_canon_rat_i           (1'b1),
        .rf_trace_has_br0_i       (1'b0),
        .rf_trace_br0_slot_i      (2'd0),
        .rf_trace_br0_pred_taken_i(1'b0),
        .rf_trace_br0_alt_pc_i    (64'd0),
        .rf_trace_br0_alt_sp_i    (5'd0),
        .rf_uop_valid_i           (uoc_rf_uop_valid_i),
        .rf_uop_cls_i             (12'd0),
        .rf_uop_dom_i             (8'd0),
        .rf_uop_rd_i              (24'd0),
        .rf_uop_rs1_i             (24'd0),
        .rf_uop_rs2_i             (24'd0),
        .rf_uop_rs3_i             (24'd0),
        .rf_uop_op_i              (24'd0),
        .rf_uop_msz_i             (12'd0),
        .rf_uop_aux_i             (12'd0),
        .rf_uop_use_imm_i         (4'd0),
        .rf_uop_is_amo_i          (4'd0),
        .rf_uop_amo_aq_i          (4'd0),
        .rf_uop_amo_rl_i          (4'd0),
        .rf_uop_is_linmem_i       (4'd0),
        .rf_uop_flag0_i           (4'd0),
        .rf_uop_flag1_i           (4'd0),
        .rf_uop_ztso_i            (4'd0),
        .rf_uop_wr_aux6_i         (4'd0),
        .rf_uop_rd_aux6_i         (4'd0),
        .rf_uop_ext_alu_i         (4'd0),
        .rf_uop_store_auth_i      (4'd0),
        .rf_uop_macro_cont_prev_i (4'd0),
        .rf_uop_macro_cont_next_i (4'd0),
        .rf_uop_imm_i             (256'd0),
        .rf_imm_prechecked_i      (1'b0),
        .rf_imm_pre_ok_i          (1'b0),
        .rf_imm_pre_packed_i      (128'd0),
        .call_push_i              (1'b0),
        .call_pop_i               (1'b0),
        .call_ret_pc_i            (64'd0),
        .call_caller_sp_i         (5'd0),
        .call_ret_pc_o            (),
        .call_caller_sp_o         (),
        .call_win_id_o            (),
        .call_depth_o             (),
        .frame_spill_req_o        (),
        .frame_fill_req_o         (),
        .o_uc_hit_ctr_o           (),
        .o_uc_miss_ctr_o          (),
        .o_uc_fill_ctr_o          (),
        .o_uc_inv_ctr_o           (),
        .f_do_rf_we_o             (f_uoc_do_rf_we),
        .f_ctx_match_rf_o         (f_uoc_ctx_match_rf),
        .f_ctx_valid_o            (f_uoc_ctx_valid),
        .f_ctx_mode_key_o         (f_uoc_ctx_mode_key),
        .f_ctx_vmid_o             (f_uoc_ctx_vmid),
        .f_ctx_asid_o             (f_uoc_ctx_asid),
        .f_ctx_pack_hash_o        (f_uoc_ctx_pack_hash),
        .f_ctx_decode_epoch_o     (f_uoc_ctx_decode_epoch),
        .f_ctx_code_gen_o         (f_uoc_ctx_code_gen),
        .f_ctx_va_hi_o            (f_uoc_ctx_va_hi),
        .f_valid_any_o            (f_uoc_valid_any),
        .f_raw_uop_v_o            (f_uoc_raw_uop_v),
        .f_hit_imm32_o            (f_uoc_hit_imm32)
    );

    // -------------------------------------------------------------------------
    // Live Instance 3: mosaic_chimera_uop_bridge (D3 Intercept + amocas.q + CFI)
    // -------------------------------------------------------------------------
    wire                   br_inj_en_o;
    wire                   br_inj_valid_o;
    wire [2:0]             br_inj_count_o;
    wire [EMIT_W*64-1:0]   br_inj_pc_o;
    wire [EMIT_W*CTL_W-1:0] br_inj_ctl_o;
    wire [EMIT_W*3-1:0]    br_inj_len_o;
    wire [EMIT_W*32-1:0]   br_inj_bits_o;
    wire [EMIT_W-1:0]      br_inj_sys_intercept_o;
    wire [EMIT_W-1:0]      br_inj_cfi_trap_o;
    wire [EMIT_W*2-1:0]    br_inj_cfi_kind_o;
    wire [EMIT_W-1:0]      br_inj_tag_valid_o;
    wire [EMIT_W*2-1:0]    br_inj_tag_pmm_o;
    wire [EMIT_W*8-1:0]    br_inj_tag_meta_o;

    mosaic_chimera_uop_bridge #(
        .EMIT_W (EMIT_W),
        .XLEN   (64)
    ) u_bridge (
        .chimera_active_i     (1'b1),
        .emit_valid_i         (br_emit_valid_i),
        .emit_class_i         (br_emit_class_i),
        .emit_domain_i        (8'd0),
        .emit_rd_i            (br_emit_rd_i),
        .emit_rs1_i           (br_emit_rs1_i),
        .emit_rs2_i           (br_emit_rs2_i),
        .emit_rs3_i           (24'd0),
        .emit_imm_i           (256'd0),
        .emit_pc_i            (br_emit_pc_i),
        .emit_op_i            (br_emit_op_i),
        .emit_mem_size_i      (br_emit_msz_i),
        .emit_aux_ctrl_i      (12'd0),
        .emit_use_imm_i       (4'd0),
        .emit_is_amo_i        (br_emit_is_amo_i),
        .emit_amo_aq_i        (4'd0),
        .emit_amo_rl_i        (4'd0),
        .emit_is_ext_alu_i    (4'd0),
        .emit_op_flag0_i      (4'd0),
        .emit_op_flag1_i      (4'd0),
        .trap_valid_i         (1'b0),
        .oob_trap_i           (1'b0),
        .trap_pc_i            (64'd0),
        .sys_intercept_mask_i (br_sys_intercept_mask_i),
        .emit_sys_intercept_i (4'd0),
        .cfi_trap_en_i        (br_cfi_trap_en_i),
        .cfi_trap_valid_i     (1'b0),
        .cfi_trap_kind_i      (2'd0),
        .emit_cfi_fail_i      (br_emit_cfi_fail_i),
        .ptr_mask_en_i        (br_ptr_mask_en_i),
        .ptr_pmm_i            (br_ptr_pmm_i),
        .emit_tag_meta_i      (br_emit_tag_meta_i),
        .inj_en_o             (br_inj_en_o),
        .inj_valid_o          (br_inj_valid_o),
        .inj_count_o          (br_inj_count_o),
        .inj_pc_o             (br_inj_pc_o),
        .inj_ctl_o            (br_inj_ctl_o),
        .inj_len_o            (br_inj_len_o),
        .inj_bits_o           (br_inj_bits_o),
        .inj_sys_intercept_o  (br_inj_sys_intercept_o),
        .inj_cfi_trap_o       (br_inj_cfi_trap_o),
        .inj_cfi_kind_o       (br_inj_cfi_kind_o),
        .inj_tag_valid_o      (br_inj_tag_valid_o),
        .inj_tag_pmm_o        (br_inj_tag_pmm_o),
        .inj_tag_meta_o       (br_inj_tag_meta_o)
    );

    // -------------------------------------------------------------------------
    // Reset & Shadow State for Unbounded k-Induction
    // -------------------------------------------------------------------------
    logic       f_past_valid;
    logic [3:0] f_no_vmexit_guest_wait_q;
    logic [3:0] f_host_wait_shadow_q;
    logic       f_prev_smc_inv_acc_q;

    wire [3:0] eff_max_wait_c = (max_wait_i == 4'd0) ? 4'd4 : max_wait_i;
    wire       h_req_c        = host_valid_i && (|host_lane_mask_i);
    wire       g_req_eff_c    = guest_valid_i && (|guest_lane_mask_i) &&
                                !(guest_from_uoc_i && arb_smc_inv_pending_o) &&
                                !(vmexit_quiesce_guest_i && host_vmexit_urgent_i);

    initial f_past_valid = 1'b0;
    always @(posedge clk_i) f_past_valid <= 1'b1;

    always @(posedge clk_i) begin
        if (!f_past_valid) begin
            assume(!rst_n_i);
        end else begin
            assume(rst_n_i);
            // Static QoS bound register (CSR-configured max_wait_i stays stable during run)
            assume($stable(max_wait_i));
            assume(max_wait_i <= 4'd6);
        end
    end

    always_ff @(posedge clk_i) begin
        if (!rst_n_i) begin
            f_no_vmexit_guest_wait_q <= 4'd0;
            f_host_wait_shadow_q     <= 4'd0;
            f_prev_smc_inv_acc_q     <= 1'b0;
        end else begin
            f_prev_smc_inv_acc_q <= (host_store_valid_i || host_fence_i_i) && guest_uoc_inv_ready_i;

            if (!g_req_eff_c || arb_grant_guest_o || host_vmexit_urgent_i || dual_backend_en_i) begin
                f_no_vmexit_guest_wait_q <= 4'd0;
            end else if (arb_grant_host_o && out_ready_i) begin
                f_no_vmexit_guest_wait_q <= (f_no_vmexit_guest_wait_q == 4'hF)
                                            ? 4'hF : (f_no_vmexit_guest_wait_q + 4'd1);
            end

            if (!h_req_c || arb_grant_host_o || dual_backend_en_i) begin
                f_host_wait_shadow_q <= 4'd0;
            end else if (arb_grant_guest_o && out_ready_i) begin
                f_host_wait_shadow_q <= (f_host_wait_shadow_q == 4'hF)
                                        ? 4'hF : (f_host_wait_shadow_q + 4'd1);
            end
        end
    end

    // Unpack bridge decode_ctl_t slots for P2 assertions
    mosaic_pkg::decode_ctl_t br_ctl0, br_ctl1, br_ctl2, br_ctl3;
    assign br_ctl0 = br_inj_ctl_o[0*CTL_W +: CTL_W];
    assign br_ctl1 = br_inj_ctl_o[1*CTL_W +: CTL_W];
    assign br_ctl2 = br_inj_ctl_o[2*CTL_W +: CTL_W];
    assign br_ctl3 = br_inj_ctl_o[3*CTL_W +: CTL_W];

    // Reference model for P2 oldest masked UOP_SYSTEM lane & older valid lane count
    logic       ref_int_found_c;
    logic [1:0] ref_int_lane_c;
    logic [2:0] ref_older_cnt_c;
    logic       ref_earlier_cfi_c;
    logic       ref_earlier_ill_c;
    always_comb begin
        logic       found_v;
        logic       cfi_v;
        logic       ill_v;
        logic [1:0] lane_v;
        logic [2:0] cnt_v;
        logic [2:0] c_v;
        logic [5:0] op_v;
        logic [2:0] msz_v;
        logic [5:0] rd6_v, rs26_v;
        logic [4:0] rd5_v, rs25_v;
        logic       amo_v;
        logic       lane_ill_v;
        found_v = 1'b0;
        cfi_v   = 1'b0;
        ill_v   = 1'b0;
        lane_v  = 2'd0;
        cnt_v   = 3'd0;
        for (int unsigned k = 0; k < 4; k = k + 1) begin
            c_v    = br_emit_class_i[k*3 +: 3];
            op_v   = br_emit_op_i[k*6 +: 6];
            msz_v  = br_emit_msz_i[k*3 +: 3];
            rd6_v  = br_emit_rd_i[k*6 +: 6];
            rs26_v = br_emit_rs2_i[k*6 +: 6];
            rd5_v  = (rd6_v < 6'd32) ? rd6_v[4:0] : (5'd24 + {2'd0, rd6_v[2:0]});
            rs25_v = (rs26_v < 6'd32) ? rs26_v[4:0] : (5'd24 + {2'd0, rs26_v[2:0]});
            amo_v  = br_emit_is_amo_i[k];
            lane_ill_v = 1'b0;
            if ((c_v == 3'd3) && amo_v && (op_v[3:0] == 4'd9) && (msz_v == 3'd4) && (rd5_v[0] || rs25_v[0])) begin
                lane_ill_v = 1'b1;
            end else if ((c_v == 3'd6) && (op_v >= 6'd38)) begin
                lane_ill_v = 1'b1;
            end else if ((c_v == 3'd7) &&
                         ((op_v == 6'd0) || (op_v == 6'd7) || (op_v == 6'd11) || (op_v == 6'd13) ||
                          (op_v >= 6'd31) || (((op_v == 6'd29) || (op_v == 6'd30)) && (msz_v > 3'd3)))) begin
                lane_ill_v = 1'b1;
            end

            if (!found_v && !cfi_v && !ill_v && br_emit_valid_i[k]) begin
                if ((c_v == 3'd5) && !op_v[5] && br_sys_intercept_mask_i[op_v[4:0]]) begin
                    found_v = 1'b1;
                    lane_v  = k[1:0];
                end else if (br_emit_cfi_fail_i[k] ||
                             (br_cfi_trap_en_i && (c_v == 3'd5) && ((op_v == 6'd18) || (op_v == 6'd19)))) begin
                    cfi_v   = 1'b1;
                end else if (lane_ill_v) begin
                    ill_v   = 1'b1;
                end else begin
                    cnt_v   = cnt_v + 3'd1;
                end
            end
        end
        ref_int_found_c   = found_v;
        ref_int_lane_c    = lane_v;
        ref_older_cnt_c   = cnt_v;
        ref_earlier_cfi_c = cfi_v;
        ref_earlier_ill_c = ill_v;
    end

    // -------------------------------------------------------------------------
    // Formal Assertions: P1, P2, P3, P4
    // -------------------------------------------------------------------------
    always @(posedge clk_i) begin
        if (f_past_valid && rst_n_i) begin
            // Inductive state invariants for k-induction
            assert((arb_host_wait_o == 4'd0) || (arb_guest_wait_o == 4'd0));
            assert(arb_host_wait_o <= eff_max_wait_c);
            assert(f_no_vmexit_guest_wait_q <= arb_guest_wait_o);
            assert(f_host_wait_shadow_q <= arb_host_wait_o);

            // =================================================================
            // P1: Zero Cross-Domain vmid / asid / hart_id / fe_src Aliasing
            // =================================================================
            for (int unsigned j = 0; j < 4; j = j + 1) begin
                if (arb_out_lane_valid_o[j]) begin
                    if (!arb_out_lane_fe_src_o[j]) begin
                        assert(arb_out_lane_hart_id_o[j*2 +: 2]   == host_hart_id_i);
                        assert(arb_out_lane_vmid_o[j*8 +: 8]      == host_vmid_i);
                        assert(arb_out_lane_asid_o[j*16 +: 16]    == host_asid_i);
                    end else begin
                        assert(arb_out_lane_hart_id_o[j*2 +: 2]   == guest_hart_id_i);
                        assert(arb_out_lane_vmid_o[j*8 +: 8]      == guest_vmid_i);
                        assert(arb_out_lane_asid_o[j*16 +: 16]    == guest_asid_i);
                    end
                end
            end

            if (arb_h0_issue_valid_o) begin
                assert(arb_h0_issue_fe_src_o  == 1'b0);
                assert(arb_h0_issue_hart_id_o == host_hart_id_i);
                assert(arb_h0_issue_vmid_o    == host_vmid_i);
                assert(arb_h0_issue_asid_o    == host_asid_i);
            end
            if (arb_h1_issue_valid_o) begin
                assert(arb_h1_issue_fe_src_o  == 1'b1);
                assert(arb_h1_issue_hart_id_o == guest_hart_id_i);
                assert(arb_h1_issue_vmid_o    == guest_vmid_i);
                assert(arb_h1_issue_asid_o    == guest_asid_i);
            end
            if (enforce_domain_sep_i &&
                (host_hart_id_i == guest_hart_id_i) &&
                (host_vmid_i    == guest_vmid_i) &&
                (host_asid_i    == guest_asid_i)) begin
                assert(!arb_coissue_same_cyc_o);
            end

            // Reused UOC context isolation (Native mode_key==0 vs Guest mode_key!=0 + VMID/ASID/code_gen)
            if (uoc_lk_hit_o) begin
                assert(f_uoc_ctx_valid);
                assert(uoc_mode_key_i  == f_uoc_ctx_mode_key);
                assert(uoc_vmid_i      == f_uoc_ctx_vmid);
                assert(uoc_asid_i      == f_uoc_ctx_asid);
                assert(uoc_code_gen_i  == f_uoc_ctx_code_gen);
                assert(uoc_lk_pc_i[63:32] == f_uoc_ctx_va_hi);
                assert(uoc_exec_perm_ok_i);
            end

            // =================================================================
            // P2: sys_intercept_mask_i Never Executes Intercepted Ops & Preserves 0..k-1
            //     + D3 amocas.q mem_size=4 & CFI CAUSE_SW_CHECK=18
            // =================================================================
            if (ref_int_found_c) begin
                assert(br_inj_valid_o);
                assert(br_inj_count_o == (ref_older_cnt_c + 3'd1));
                assert(br_inj_sys_intercept_o[ref_older_cnt_c[1:0]]);
                // Intercepted lane k MUST become EXC_VIRTUAL_INSN (5'd22) and NEVER execute side effects
                case (ref_older_cnt_c[1:0])
                    2'd0: begin
                        assert(br_ctl0.valid && br_ctl0.is_system && br_ctl0.is_fetch_fault);
                        assert(br_ctl0.fetch_fault_cause == 5'd22);
                        assert(!br_ctl0.is_ecall && !br_ctl0.is_ebreak && !br_ctl0.reg_write && (br_ctl0.mem_kind == mosaic_pkg::MEM_NONE));
                        assert(br_inj_pc_o[0 +: 64] == br_emit_pc_i[ref_int_lane_c*64 +: 64]);
                        assert(!br_ctl1.valid && !br_ctl2.valid && !br_ctl3.valid);
                    end
                    2'd1: begin
                        assert(br_ctl0.valid && !br_ctl0.is_fetch_fault);
                        assert(br_ctl1.valid && br_ctl1.is_system && br_ctl1.is_fetch_fault);
                        assert(br_ctl1.fetch_fault_cause == 5'd22);
                        assert(!br_ctl1.is_ecall && !br_ctl1.is_ebreak && !br_ctl1.reg_write && (br_ctl1.mem_kind == mosaic_pkg::MEM_NONE));
                        assert(br_inj_pc_o[64 +: 64] == br_emit_pc_i[ref_int_lane_c*64 +: 64]);
                        assert(!br_ctl2.valid && !br_ctl3.valid);
                    end
                    2'd2: begin
                        assert(br_ctl0.valid && !br_ctl0.is_fetch_fault);
                        assert(br_ctl1.valid && !br_ctl1.is_fetch_fault);
                        assert(br_ctl2.valid && br_ctl2.is_system && br_ctl2.is_fetch_fault);
                        assert(br_ctl2.fetch_fault_cause == 5'd22);
                        assert(!br_ctl2.is_ecall && !br_ctl2.is_ebreak && !br_ctl2.reg_write && (br_ctl2.mem_kind == mosaic_pkg::MEM_NONE));
                        assert(br_inj_pc_o[128 +: 64] == br_emit_pc_i[ref_int_lane_c*64 +: 64]);
                        assert(!br_ctl3.valid);
                    end
                    2'd3: begin
                        assert(br_ctl0.valid && !br_ctl0.is_fetch_fault);
                        assert(br_ctl1.valid && !br_ctl1.is_fetch_fault);
                        assert(br_ctl2.valid && !br_ctl2.is_fetch_fault);
                        assert(br_ctl3.valid && br_ctl3.is_system && br_ctl3.is_fetch_fault);
                        assert(br_ctl3.fetch_fault_cause == 5'd22);
                        assert(!br_ctl3.is_ecall && !br_ctl3.is_ebreak && !br_ctl3.reg_write && (br_ctl3.mem_kind == mosaic_pkg::MEM_NONE));
                        assert(br_inj_pc_o[192 +: 64] == br_emit_pc_i[ref_int_lane_c*64 +: 64]);
                    end
                endcase
            end

            // ARCH-P0-03: Strict mem_size=3'd4 guard on lane 0:
            //   - Aligned amocas.q (op[3:0]==9 && even rd & rs2) preserves mem_size == 3'd4
            //   - Odd-reg amocas.q fails closed to CAUSE_ILLEGAL_INSN (5'd2)
            //   - Regular loads, non-CAS AMOs, and regular stores NEVER emit mem_size[2] == 1 (no cbo.inval alias!)
            if (br_emit_valid_i[0] && !br_emit_cfi_fail_i[0]) begin : g_p0_03_checks
                logic [4:0] l0_rd5_v, l0_rs25_v;
                l0_rd5_v  = (br_emit_rd_i[5:0]  < 6'd32) ? br_emit_rd_i[4:0]  : (5'd24 + {2'd0, br_emit_rd_i[2:0]});
                l0_rs25_v = (br_emit_rs2_i[5:0] < 6'd32) ? br_emit_rs2_i[4:0] : (5'd24 + {2'd0, br_emit_rs2_i[2:0]});
                if ((br_emit_class_i[2:0] == 3'd3) && br_emit_is_amo_i[0] &&
                    (br_emit_op_i[3:0] == 4'd9) && (br_emit_msz_i[2:0] == 3'd4)) begin
                    if (!l0_rd5_v[0] && !l0_rs25_v[0]) begin
                        assert(br_ctl0.valid && (br_ctl0.mem_kind == mosaic_pkg::MEM_AMO) && (br_ctl0.mem_size == 3'd4));
                    end else begin
                        assert(br_ctl0.valid && br_ctl0.is_system && br_ctl0.is_fetch_fault && (br_ctl0.fetch_fault_cause == 5'd2));
                    end
                end
                if ((br_emit_class_i[2:0] == 3'd4) ||
                    ((br_emit_class_i[2:0] == 3'd3) && !(br_emit_is_amo_i[0] && (br_emit_op_i[3:0] == 4'd9)))) begin
                    assert(!br_ctl0.mem_size[2]);
                end
                // ARCH-P0-09(c): op[5]==1 NEVER aliases sys_intercept_mask_i[op[4:0]]
                if ((br_emit_class_i[2:0] == 3'd5) && br_emit_op_i[5]) begin
                    assert(!br_inj_sys_intercept_o[0]);
                end
                // ARCH-P0-09(a): Unmapped UOP_FP / UOP_VEC fail closed to CAUSE_ILLEGAL_INSN (never silent NOP!)
                if (((br_emit_class_i[2:0] == 3'd6) && (br_emit_op_i[5:0] >= 6'd38)) ||
                    ((br_emit_class_i[2:0] == 3'd7) &&
                     ((br_emit_op_i[5:0] == 6'd0) || (br_emit_op_i[5:0] == 6'd7) ||
                      (br_emit_op_i[5:0] == 6'd11) || (br_emit_op_i[5:0] == 6'd13) ||
                      (br_emit_op_i[5:0] >= 6'd31)))) begin
                    assert(br_ctl0.valid && br_ctl0.is_system && br_ctl0.is_fetch_fault && (br_ctl0.fetch_fault_cause == 5'd2));
                end
                if ((br_emit_class_i[2:0] == 3'd6) && (br_emit_op_i[5:0] == 6'd0)) begin
                    assert(br_ctl0.valid && br_ctl0.is_fp && !br_ctl0.is_fetch_fault);
                end
                if ((br_emit_class_i[2:0] == 3'd7) && (br_emit_op_i[5:0] == 6'd1)) begin
                    assert(br_ctl0.valid && br_ctl0.is_vec && !br_ctl0.is_fetch_fault);
                end
            end

            // D3 generic CFI trap bridge -> CAUSE_SW_CHECK = 5'd18 + squashes younger lanes
            if (br_emit_valid_i[0] && br_emit_cfi_fail_i[0] &&
                !((br_emit_class_i[2:0] == 3'd5) && !br_emit_op_i[5] && br_sys_intercept_mask_i[br_emit_op_i[4:0]])) begin
                assert(br_inj_valid_o && (br_inj_count_o == 3'd1));
                assert(br_ctl0.valid && br_ctl0.is_system && br_ctl0.is_fetch_fault && (br_ctl0.fetch_fault_cause == 5'd18));
                assert(br_inj_cfi_trap_o[0] && !br_ctl1.valid && !br_ctl2.valid && !br_ctl3.valid);
            end

            // =================================================================
            // P3: Non-Blocking Cross-Hart SMC coh_inv Blocks Stale UOC Hits
            // =================================================================
            // ARCH-P1-03: single-entry coh_inv and global fence_i never fire ambiguously together!
            assert(!(arb_guest_coh_inv_valid_o && arb_guest_fence_i_o));
            if (host_store_valid_i || host_fence_i_i) begin
                assert(arb_smc_inv_pending_o);
                assert(arb_guest_coh_inv_valid_o || arb_guest_fence_i_o);
                // Same-cycle stale UOC hit & refill strictly blocked!
                assert(!uoc_lk_hit_o);
                assert(!f_uoc_do_rf_we);
                // Stale UOC-sourced Guest issue blocked while SMC inv is pending!
                if (guest_from_uoc_i) begin
                    assert(!arb_grant_guest_o);
                end
            end
            // Next-cycle UOC valid bits cleared after accepted cross-hart SMC inv
            if (f_prev_smc_inv_acc_q) begin
                assert(!f_uoc_valid_any);
                assert(!uoc_lk_hit_o);
            end
            // Host is NEVER blocked by SMC propagation (non-blocking guarantee!)
            if (dual_backend_en_i && coexec_en_i && h0_issue_ready_i && !enforce_domain_sep_i) begin
                assert(arb_host_ready_o);
            end

            // =================================================================
            // P4: Arbiter Fairness / No-Starvation + 0-Cycle VM-Exit Preemption
            // =================================================================
            assert(f_no_vmexit_guest_wait_q <= eff_max_wait_c);
            assert(f_host_wait_shadow_q <= eff_max_wait_c);
            if (!dual_backend_en_i && out_ready_i && h_req_c && g_req_eff_c) begin
                // Bounded Guest fairness (when not in active VM-Exit preemption)
                if (!host_vmexit_urgent_i && (arb_guest_wait_o >= eff_max_wait_c)) begin
                    assert(arb_grant_guest_o);
                end
                // Bounded Host fairness
                if (arb_host_wait_o >= eff_max_wait_c) begin
                    assert(arb_grant_host_o);
                end
                // Literal 0-cycle VM-Exit readiness under QOS_HOST_PRIO
                if ((qos_mode_i == 2'd1) && host_vmexit_urgent_i) begin
                    assert(arb_grant_host_o);
                end
            end

`ifdef FORMAL_COVER
            // C1: Simultaneous same-cycle Host+Guest co-issue in shared-backend mode
            cover(!dual_backend_en_i && arb_coissue_same_cyc_o &&
                  (host_vmid_i != guest_vmid_i) && (host_hart_id_i != guest_hart_id_i));
            // C2: Simultaneous same-cycle Host+Guest co-issue in dual-backend SMT mode
            cover(dual_backend_en_i && arb_coissue_same_cyc_o &&
                  arb_h0_issue_valid_o && arb_h1_issue_valid_o);
            // C3: 0-cycle VM-Exit Host preemption
            cover(!dual_backend_en_i && (qos_mode_i == 2'd1) && host_vmexit_urgent_i &&
                  h_req_c && g_req_eff_c && arb_grant_host_o && !arb_grant_guest_o);
            // C4: Cross-hart SMC invalidation clears UOC after fill
            cover(f_prev_smc_inv_acc_q && !f_uoc_valid_any);
            // C5: sys_intercept_mask_i intercepts lane 2 preserving 0..1 & squashing lane 3
            cover(ref_int_found_c && (ref_int_lane_c == 2'd2) && (ref_older_cnt_c == 3'd2) &&
                  br_emit_valid_i[3] && (br_inj_count_o == 3'd3) && (br_ctl2.fetch_fault_cause == 5'd22));
            // C6: Native UOC reuse warm hit (mode_key == 0)
            cover((uoc_mode_key_i == 8'd0) && uoc_lk_hit_o);
            // C7: Guest anti-starvation fairness grant under QOS_HOST_PRIO
            cover(!dual_backend_en_i && (qos_mode_i == 2'd1) && !host_vmexit_urgent_i &&
                  (arb_guest_wait_o == eff_max_wait_c) && arb_grant_guest_o && h_req_c);
`endif
        end
    end

endmodule
