// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- Wave 15B-2 SymbiYosys Formal Verification Harness for Symmetric
// Split/Merge Chimera v2 Pod Frontend (`mosaic_chimera_pod_fe`).
//
// Proves in BOTH BMC (`bmc`) and unbounded k-induction (`prove`) + `cover`
// + negative control (`mutant_cross_bleed` `-DMOSAIC_CHIMERA_POD_MUTANT_CROSS_BLEED`):
//   P1 (Split-Mode Slice 0 Native RVA23 100% Invariance to Slice 1):
//      When `pod_state_o == POD_SPLIT` and `s0_mode_key_i == 8'd0`, Slice 0's
//      native RVA23 pass-through (`s0_native_out_valid_o`, `s0_native_out_pc_o`,
//      `s0_native_out_insn_o`, `s0_native_ready_o`), trap/ztso silence, and
//      frozen `Stack-RAT`/`C-Stack` state are 100% invariant to ALL Slice 1
//      Wasm inputs, traps, rollbacks, flushes, backpressure, and OOB attacks.
//      (Directly KILLS `MOSAIC_CHIMERA_POD_MUTANT_CROSS_BLEED`!)
//   P2 (Slice 1 66-Bit Linear-Memory Sandbox Bounds Guard):
//      In Split mode, whenever Slice 1's `linmem_guard` is active and any
//      Stage-1 linear-memory lane is OOB (incl. 66-bit wrap-around), Slice 1
//      emits ZERO uops (`s1_emit_valid_o == 0`) and fires `s1_oob_trap_o`
//      with `s1_trap_code_o == FAULT_LINMEM_OOB (24)` and ZERO disturbance to
//      Slice 0. Every emitted linear-memory uop has `bounds_ok == 1` and every
//      store/AMO/MMIO uop has `macro_last == 1`.
//   P3 (`SPLIT <-> FUSE` Clean Quiesce & Cross-Slice `Stack-RAT` Flush Safety):
//      Direct `POD_SPLIT <-> POD_FUSED` jumps are impossible: every transition
//      passes through `POD_QUIESCE_FUS` / `POD_QUIESCE_SPL`, halting admission,
//      native bypass, emission, and `ztso_en`, and flushing BOTH slices'
//      decouple queues, Stage-1 emitters, `macro_open`, speculative `Stack-RAT`
//      (`sp_depth == arch_sp_depth`, `stack_rat == arch_rat`), and speculative
//      `C-Stack` (`cstack_sp == cstack_arch_sp`) so zero stale foreign-ISA
//      mapping survives a mode change.
//   P4 (Fused Mode Coherence & Lockstep Bounds/Ztso Safety):
//      In `POD_FUSED`: native mode (`s0_mode_key_i == 0`) bypasses full
//      `2*SLICE_EMIT_W` instructions at 0-cycle overhead; Wasm mode forwards
//      Slice 0's `linmem` bounds context & locksteps `ztso_en` cleanly with
//      strict mutual exclusion `!(s0_trap_valid_o && |pod_emit_valid_o)`.

`default_nettype none
`include "mosaic_pkg.sv"

module chimera_pod_isolation_harness #(
    parameter int unsigned SLICE_EMIT_W    = 2,
    parameter int unsigned CBC_ENTRIES     = 4,
    parameter int unsigned CBC_WAYS        = 2,
    parameter int unsigned LUT_ENTRIES     = 2,
    parameter int unsigned CAM_ENTRIES     = 2,
    parameter int unsigned PROG_ENTRIES    = 2,
    parameter int unsigned PARSE_MAX_STEPS = 4,
    parameter int unsigned TPL_DEPTH       = 4,
    parameter int unsigned STACK_DEPTH     = 4,
    parameter int unsigned LOCAL_DEPTH     = 4,
    parameter int unsigned CKPT_N          = 2,
    parameter int unsigned CSTACK_DEPTH    = 4,
    localparam int unsigned POD_EMIT_W     = 2 * SLICE_EMIT_W,
    localparam int unsigned SP_W           = $clog2(STACK_DEPTH + 1),
    localparam int unsigned CKPT_W         = (CKPT_N <= 1) ? 1 : $clog2(CKPT_N),
    localparam int unsigned CSTACK_SP_W    = $clog2(CSTACK_DEPTH + 1)
) (
    input  wire                        clk_i,
    input  wire                        rst_n_i,
    input  wire                        fused_active_i,
    input  wire                        fused_pair_mode_i,
    input  wire [31:0]                 hw_caps_i,

    // Slice 0 inputs
    input  wire [7:0]                  s0_mode_key_i,
    input  wire                        s0_flush_i,
    input  wire                        s0_out_ready_i,
    input  wire [SLICE_EMIT_W-1:0]     s0_native_valid_i,
    input  wire [SLICE_EMIT_W*64-1:0]  s0_native_pc_i,
    input  wire [SLICE_EMIT_W*32-1:0]  s0_native_insn_i,
    input  wire                        s0_cfg_valid_i,
    input  wire [2:0]                  s0_cfg_op_i,
    input  wire [9:0]                  s0_cfg_idx_i,
    input  wire [2:0]                  s0_cfg_subword_i,
    input  wire [63:0]                 s0_cfg_data_i,
    input  wire                        s0_xcmd_valid_i,
    input  wire [2:0]                  s0_xcmd_op_i,
    input  wire [63:0]                 s0_xcmd_arg_i,
    input  wire                        s0_linmem_cfg_we_i,
    input  wire                        s0_linmem_cfg_en_i,
    input  wire [63:0]                 s0_linmem_base_i,
    input  wire [63:0]                 s0_linmem_limit_i,
    input  wire                        s0_fence_i_i,
    input  wire                        s0_coh_inv_valid_i,
    input  wire [63:0]                 s0_coh_inv_addr_i,
    input  wire                        s0_ckpt_save_i,
    input  wire [CKPT_W-1:0]           s0_ckpt_save_id_i,
    input  wire                        s0_arch_commit_i,
    input  wire                        s0_rollback_valid_i,
    input  wire                        s0_rollback_to_arch_i,
    input  wire [CKPT_W-1:0]           s0_rollback_ckpt_id_i,
    input  wire                        s0_fetch_valid_i,
    input  wire [63:0]                 s0_fetch_pc_i,
    input  wire [127:0]                s0_fetch_bytes_i,
    input  wire [4:0]                  s0_fetch_valid_bytes_i,
    input  wire [15:0]                 s0_fetch_asid_i,
    input  wire [43:0]                 s0_fetch_phys_page_i,
    input  wire [15:0]                 s0_fetch_code_gen_i,
    input  wire                        s0_fetch_exec_perm_ok_i,
    input  wire                        s0_fetch_bundle_flush_i,
    input  wire [63:0]                 s0_fetch_linmem_addr_i,
    input  wire                        s0_cstack_cmd_valid_i,
    input  wire [2:0]                  s0_cstack_cmd_op_i,
    input  wire [4:0]                  s0_cstack_cmd_depth_i,
    input  wire                        s0_cstack_cmd_cond_i,
    input  wire                        s0_cstack_cmd_taken_i,
    input  wire [1:0]                  s0_cstack_cmd_arity_i,
    input  wire [63:0]                 s0_cstack_cmd_cont_pc_i,
    input  wire [63:0]                 s0_cstack_cmd_end_pc_i,

    // Slice 1 inputs
    input  wire [7:0]                  s1_mode_key_i,
    input  wire                        s1_flush_i,
    input  wire                        s1_out_ready_i,
    input  wire [SLICE_EMIT_W-1:0]     s1_native_valid_i,
    input  wire [SLICE_EMIT_W*64-1:0]  s1_native_pc_i,
    input  wire [SLICE_EMIT_W*32-1:0]  s1_native_insn_i,
    input  wire                        s1_cfg_valid_i,
    input  wire [2:0]                  s1_cfg_op_i,
    input  wire [9:0]                  s1_cfg_idx_i,
    input  wire [2:0]                  s1_cfg_subword_i,
    input  wire [63:0]                 s1_cfg_data_i,
    input  wire                        s1_xcmd_valid_i,
    input  wire [2:0]                  s1_xcmd_op_i,
    input  wire [63:0]                 s1_xcmd_arg_i,
    input  wire                        s1_linmem_cfg_we_i,
    input  wire                        s1_linmem_cfg_en_i,
    input  wire [63:0]                 s1_linmem_base_i,
    input  wire [63:0]                 s1_linmem_limit_i,
    input  wire                        s1_fence_i_i,
    input  wire                        s1_coh_inv_valid_i,
    input  wire [63:0]                 s1_coh_inv_addr_i,
    input  wire                        s1_ckpt_save_i,
    input  wire [CKPT_W-1:0]           s1_ckpt_save_id_i,
    input  wire                        s1_arch_commit_i,
    input  wire                        s1_rollback_valid_i,
    input  wire                        s1_rollback_to_arch_i,
    input  wire [CKPT_W-1:0]           s1_rollback_ckpt_id_i,
    input  wire                        s1_fetch_valid_i,
    input  wire [63:0]                 s1_fetch_pc_i,
    input  wire [127:0]                s1_fetch_bytes_i,
    input  wire [4:0]                  s1_fetch_valid_bytes_i,
    input  wire [15:0]                 s1_fetch_asid_i,
    input  wire [43:0]                 s1_fetch_phys_page_i,
    input  wire [15:0]                 s1_fetch_code_gen_i,
    input  wire                        s1_fetch_exec_perm_ok_i,
    input  wire                        s1_fetch_bundle_flush_i,
    input  wire [63:0]                 s1_fetch_linmem_addr_i,
    input  wire                        s1_cstack_cmd_valid_i,
    input  wire [2:0]                  s1_cstack_cmd_op_i,
    input  wire [4:0]                  s1_cstack_cmd_depth_i,
    input  wire                        s1_cstack_cmd_cond_i,
    input  wire                        s1_cstack_cmd_taken_i,
    input  wire [1:0]                  s1_cstack_cmd_arity_i,
    input  wire [63:0]                 s1_cstack_cmd_cont_pc_i,
    input  wire [63:0]                 s1_cstack_cmd_end_pc_i
);

    localparam logic [1:0] POD_SPLIT       = 2'd0;
    localparam logic [1:0] POD_QUIESCE_FUS = 2'd1;
    localparam logic [1:0] POD_FUSED       = 2'd2;
    localparam logic [1:0] POD_QUIESCE_SPL = 2'd3;

    localparam logic [2:0] UOP_STORE        = 3'd4;
    localparam logic [3:0] TPL_LINMEM_LOAD  = 4'd10;
    localparam logic [3:0] TPL_LINMEM_STORE = 4'd11;
    localparam logic [3:0] TPL_LINMEM_AMO   = 4'd12;
    localparam logic [3:0] TPL_TRAP         = 4'd15;
    localparam logic [7:0] FAULT_LINMEM_OOB = 8'd24;

    // DUT outputs
    wire [1:0]                  pod_state_o;
    wire                        pod_fused_o;
    wire                        pod_quiescing_o;
    wire                        pod_macro_inflight_o;
    wire                        pod_ztso_en_o;
    wire [POD_EMIT_W-1:0]       pod_native_out_valid_o;
    wire [POD_EMIT_W-1:0]       pod_emit_valid_o;
    wire [SP_W-1:0]             fused_sp_delta_o;
    wire [SP_W-1:0]             fused_s1_sp_base_o;
    wire                        fused_linmem_en_o;
    wire [63:0]                 fused_linmem_base_o;
    wire [63:0]                 fused_linmem_limit_o;

    wire                        s0_native_ready_o;
    wire [SLICE_EMIT_W-1:0]     s0_native_out_valid_o;
    wire [SLICE_EMIT_W*64-1:0]  s0_native_out_pc_o;
    wire [SLICE_EMIT_W*32-1:0]  s0_native_out_insn_o;
    wire                        s0_cfg_ready_o;
    wire                        s0_cfg_reject_o;
    wire                        s0_xcmd_ready_o;
    wire                        s0_xcmd_ok_o;
    wire                        s0_xcmd_reject_o;
    wire [7:0]                  s0_xcmd_fault_code_o;
    wire                        s0_fetch_ready_o;
    wire                        s0_fetch_consumed_valid_o;
    wire [4:0]                  s0_fetch_consumed_bytes_o;
    wire [2:0]                  s0_fetch_consumed_ops_o;
    wire                        s0_fetch_duc_hit_o;
    wire [SLICE_EMIT_W-1:0]     s0_emit_valid_o;
    wire [SLICE_EMIT_W*3-1:0]   s0_emit_class_o;
    wire [SLICE_EMIT_W*2-1:0]   s0_emit_domain_o;
    wire [SLICE_EMIT_W*6-1:0]   s0_emit_rd_o;
    wire [SLICE_EMIT_W*6-1:0]   s0_emit_rs1_o;
    wire [SLICE_EMIT_W*6-1:0]   s0_emit_rs2_o;
    wire [SLICE_EMIT_W*6-1:0]   s0_emit_rs3_o;
    wire [SLICE_EMIT_W*64-1:0]  s0_emit_imm_o;
    wire [SLICE_EMIT_W*64-1:0]  s0_emit_pc_o;
    wire [SLICE_EMIT_W*6-1:0]   s0_emit_op_o;
    wire [SLICE_EMIT_W*3-1:0]   s0_emit_mem_size_o;
    wire [SLICE_EMIT_W-1:0]     s0_emit_use_imm_o;
    wire [SLICE_EMIT_W-1:0]     s0_emit_is_amo_o;
    wire [SLICE_EMIT_W-1:0]     s0_emit_amo_aq_o;
    wire [SLICE_EMIT_W-1:0]     s0_emit_amo_rl_o;
    wire [SLICE_EMIT_W-1:0]     s0_emit_ztso_o;
    wire [SLICE_EMIT_W-1:0]     s0_emit_is_mmio_o;
    wire [SLICE_EMIT_W-1:0]     s0_emit_is_linmem_o;
    wire [SLICE_EMIT_W-1:0]     s0_emit_bounds_ok_o;
    wire [SLICE_EMIT_W-1:0]     s0_emit_is_ext_alu_o;
    wire [SLICE_EMIT_W-1:0]     s0_emit_wr_aux6_o;
    wire [SLICE_EMIT_W-1:0]     s0_emit_rd_aux6_o;
    wire [SLICE_EMIT_W-1:0]     s0_emit_op_flag0_o;
    wire [SLICE_EMIT_W-1:0]     s0_emit_op_flag1_o;
    wire [SLICE_EMIT_W*3-1:0]   s0_emit_aux_ctrl_o;
    wire [SLICE_EMIT_W-1:0]     s0_emit_macro_first_o;
    wire [SLICE_EMIT_W-1:0]     s0_emit_macro_last_o;
    wire [SLICE_EMIT_W-1:0]     s0_emit_store_auth_o;
    wire                        s0_cstack_br_valid_o;
    wire [63:0]                 s0_cstack_br_target_o;
    wire [4:0]                  s0_cstack_br_saved_sp_o;
    wire [1:0]                  s0_cstack_br_kind_o;
    wire [1:0]                  s0_cstack_br_arity_o;
    wire [CSTACK_SP_W-1:0]      s0_cstack_sp_o;
    wire [CSTACK_SP_W-1:0]      s0_cstack_arch_sp_o;
    wire [CKPT_N-1:0]           s0_cstack_ckpt_valid_o;
    wire                        s0_cstack_trap_o;
    wire [7:0]                  s0_cstack_trap_code_o;
    wire                        s0_native_bypass_o;
    wire [2:0]                  s0_pack_state_o;
    wire [2:0]                  s0_staged_state_o;
    wire                        s0_active_valid_o;
    wire [31:0]                 s0_active_pack_hash_o;
    wire [7:0]                  s0_decode_epoch_o;
    wire                        s0_chimera_entered_o;
    wire                        s0_freeze_admission_o;
    wire                        s0_pack_req_ztso_o;
    wire                        s0_ztso_en_o;
    wire                        s0_macro_inflight_o;
    wire                        s0_macro_open_o;
    wire                        s0_oob_trap_o;
    wire                        s0_trap_valid_o;
    wire [7:0]                  s0_trap_code_o;
    wire [63:0]                 s0_trap_pc_o;
    wire [63:0]                 s0_trap_tval_o;
    wire [SP_W-1:0]             s0_sp_depth_o;
    wire [SP_W-1:0]             s0_arch_sp_depth_o;
    wire [5:0]                  s0_tos_reg_o;
    wire [CKPT_N-1:0]           s0_ckpt_valid_o;
    wire                        s0_linmem_en_o;
    wire [63:0]                 s0_linmem_base_o;
    wire [63:0]                 s0_linmem_limit_o;
    wire [31:0]                 s0_o_duc_hit_ctr_o;
    wire [31:0]                 s0_o_duc_miss_ctr_o;
    wire [31:0]                 s0_o_guest_op_ctr_o;
    wire [31:0]                 s0_o_emit_uop_ctr_o;
    wire [31:0]                 s0_o_fold_ctr_o;
    wire [31:0]                 s0_o_oob_trap_ctr_o;
    wire [31:0]                 s0_o_rollback_ctr_o;
    wire [31:0]                 s0_o_superblock_ctr_o;

    wire                        s1_native_ready_o;
    wire [SLICE_EMIT_W-1:0]     s1_native_out_valid_o;
    wire [SLICE_EMIT_W*64-1:0]  s1_native_out_pc_o;
    wire [SLICE_EMIT_W*32-1:0]  s1_native_out_insn_o;
    wire                        s1_cfg_ready_o;
    wire                        s1_cfg_reject_o;
    wire                        s1_xcmd_ready_o;
    wire                        s1_xcmd_ok_o;
    wire                        s1_xcmd_reject_o;
    wire [7:0]                  s1_xcmd_fault_code_o;
    wire                        s1_fetch_ready_o;
    wire                        s1_fetch_consumed_valid_o;
    wire [4:0]                  s1_fetch_consumed_bytes_o;
    wire [2:0]                  s1_fetch_consumed_ops_o;
    wire                        s1_fetch_duc_hit_o;
    wire [SLICE_EMIT_W-1:0]     s1_emit_valid_o;
    wire [SLICE_EMIT_W*3-1:0]   s1_emit_class_o;
    wire [SLICE_EMIT_W*2-1:0]   s1_emit_domain_o;
    wire [SLICE_EMIT_W*6-1:0]   s1_emit_rd_o;
    wire [SLICE_EMIT_W*6-1:0]   s1_emit_rs1_o;
    wire [SLICE_EMIT_W*6-1:0]   s1_emit_rs2_o;
    wire [SLICE_EMIT_W*6-1:0]   s1_emit_rs3_o;
    wire [SLICE_EMIT_W*64-1:0]  s1_emit_imm_o;
    wire [SLICE_EMIT_W*64-1:0]  s1_emit_pc_o;
    wire [SLICE_EMIT_W*6-1:0]   s1_emit_op_o;
    wire [SLICE_EMIT_W*3-1:0]   s1_emit_mem_size_o;
    wire [SLICE_EMIT_W-1:0]     s1_emit_use_imm_o;
    wire [SLICE_EMIT_W-1:0]     s1_emit_is_amo_o;
    wire [SLICE_EMIT_W-1:0]     s1_emit_amo_aq_o;
    wire [SLICE_EMIT_W-1:0]     s1_emit_amo_rl_o;
    wire [SLICE_EMIT_W-1:0]     s1_emit_ztso_o;
    wire [SLICE_EMIT_W-1:0]     s1_emit_is_mmio_o;
    wire [SLICE_EMIT_W-1:0]     s1_emit_is_linmem_o;
    wire [SLICE_EMIT_W-1:0]     s1_emit_bounds_ok_o;
    wire [SLICE_EMIT_W-1:0]     s1_emit_is_ext_alu_o;
    wire [SLICE_EMIT_W-1:0]     s1_emit_wr_aux6_o;
    wire [SLICE_EMIT_W-1:0]     s1_emit_rd_aux6_o;
    wire [SLICE_EMIT_W-1:0]     s1_emit_op_flag0_o;
    wire [SLICE_EMIT_W-1:0]     s1_emit_op_flag1_o;
    wire [SLICE_EMIT_W*3-1:0]   s1_emit_aux_ctrl_o;
    wire [SLICE_EMIT_W-1:0]     s1_emit_macro_first_o;
    wire [SLICE_EMIT_W-1:0]     s1_emit_macro_last_o;
    wire [SLICE_EMIT_W-1:0]     s1_emit_store_auth_o;
    wire                        s1_cstack_br_valid_o;
    wire [63:0]                 s1_cstack_br_target_o;
    wire [4:0]                  s1_cstack_br_saved_sp_o;
    wire [1:0]                  s1_cstack_br_kind_o;
    wire [1:0]                  s1_cstack_br_arity_o;
    wire [CSTACK_SP_W-1:0]      s1_cstack_sp_o;
    wire [CSTACK_SP_W-1:0]      s1_cstack_arch_sp_o;
    wire [CKPT_N-1:0]           s1_cstack_ckpt_valid_o;
    wire                        s1_cstack_trap_o;
    wire [7:0]                  s1_cstack_trap_code_o;
    wire                        s1_native_bypass_o;
    wire [2:0]                  s1_pack_state_o;
    wire [2:0]                  s1_staged_state_o;
    wire                        s1_active_valid_o;
    wire [31:0]                 s1_active_pack_hash_o;
    wire [7:0]                  s1_decode_epoch_o;
    wire                        s1_chimera_entered_o;
    wire                        s1_freeze_admission_o;
    wire                        s1_pack_req_ztso_o;
    wire                        s1_ztso_en_o;
    wire                        s1_macro_inflight_o;
    wire                        s1_macro_open_o;
    wire                        s1_oob_trap_o;
    wire                        s1_trap_valid_o;
    wire [7:0]                  s1_trap_code_o;
    wire [63:0]                 s1_trap_pc_o;
    wire [63:0]                 s1_trap_tval_o;
    wire [SP_W-1:0]             s1_sp_depth_o;
    wire [SP_W-1:0]             s1_arch_sp_depth_o;
    wire [5:0]                  s1_tos_reg_o;
    wire [CKPT_N-1:0]           s1_ckpt_valid_o;
    wire                        s1_linmem_en_o;
    wire [63:0]                 s1_linmem_base_o;
    wire [63:0]                 s1_linmem_limit_o;
    wire [31:0]                 s1_o_duc_hit_ctr_o;
    wire [31:0]                 s1_o_duc_miss_ctr_o;
    wire [31:0]                 s1_o_guest_op_ctr_o;
    wire [31:0]                 s1_o_emit_uop_ctr_o;
    wire [31:0]                 s1_o_fold_ctr_o;
    wire [31:0]                 s1_o_oob_trap_ctr_o;
    wire [31:0]                 s1_o_rollback_ctr_o;
    wire [31:0]                 s1_o_superblock_ctr_o;

    wire                        f_pod_quiesce_flush_o;
    wire                        f_pod_quiesce_flushed_o;
    wire [STACK_DEPTH*6-1:0]    f_s0_stack_rat_o;
    wire [STACK_DEPTH*6-1:0]    f_s0_arch_rat_o;
    wire [CKPT_N*SP_W-1:0]      f_s0_emit_ckpt_sp_o;
    wire [CKPT_N*CSTACK_SP_W-1:0] f_s0_cstack_ckpt_sp_o;
    wire [SLICE_EMIT_W-1:0]     f_s0_dec_valid_o;
    wire [SLICE_EMIT_W-1:0]     f_s0_emit_s1_valid_o;
    wire                        f_s0_ctrl_cfg_clear_all_o;
    wire [STACK_DEPTH*6-1:0]    f_s1_stack_rat_o;
    wire [STACK_DEPTH*6-1:0]    f_s1_arch_rat_o;
    wire [CKPT_N*SP_W-1:0]      f_s1_emit_ckpt_sp_o;
    wire [CKPT_N*CSTACK_SP_W-1:0] f_s1_cstack_ckpt_sp_o;
    wire [SLICE_EMIT_W-1:0]     f_s1_dec_valid_o;
    wire [SLICE_EMIT_W-1:0]     f_s1_emit_s1_valid_o;
    wire [SLICE_EMIT_W-1:0]     f_s1_emit_s1_tpl_ok_o;
    wire [SLICE_EMIT_W*64-1:0]  f_s1_emit_s1_tpl_rdata_o;
    wire [SLICE_EMIT_W*64-1:0]  f_s1_emit_s1_f0_o;
    wire [SLICE_EMIT_W*64-1:0]  f_s1_emit_s1_f1_o;
    wire                        f_s1_ctrl_cfg_clear_all_o;
    wire                        f_s1_ctrl_linmem_guard_en_o;
    wire                        f_s1_fe_fault_valid_o;

    mosaic_chimera_pod_fe #(
        .SLICE_EMIT_W    (SLICE_EMIT_W),
        .CBC_ENTRIES     (CBC_ENTRIES),
        .CBC_WAYS        (CBC_WAYS),
        .LUT_ENTRIES     (LUT_ENTRIES),
        .CAM_ENTRIES     (CAM_ENTRIES),
        .PROG_ENTRIES    (PROG_ENTRIES),
        .PARSE_MAX_STEPS (PARSE_MAX_STEPS),
        .TPL_DEPTH       (TPL_DEPTH),
        .STACK_DEPTH     (STACK_DEPTH),
        .LOCAL_DEPTH     (LOCAL_DEPTH),
        .CKPT_N          (CKPT_N),
        .CSTACK_DEPTH    (CSTACK_DEPTH)
    ) dut (
        .clk_i                     (clk_i),
        .rst_n_i                   (rst_n_i),
        .fused_active_i            (fused_active_i),
        .fused_pair_mode_i         (fused_pair_mode_i),
        .hw_caps_i                 (hw_caps_i),
        .pod_state_o               (pod_state_o),
        .pod_fused_o               (pod_fused_o),
        .pod_quiescing_o           (pod_quiescing_o),
        .pod_macro_inflight_o      (pod_macro_inflight_o),
        .pod_ztso_en_o             (pod_ztso_en_o),
        .pod_native_out_valid_o    (pod_native_out_valid_o),
        .pod_emit_valid_o          (pod_emit_valid_o),
        .fused_sp_delta_o          (fused_sp_delta_o),
        .fused_s1_sp_base_o        (fused_s1_sp_base_o),
        .fused_linmem_en_o         (fused_linmem_en_o),
        .fused_linmem_base_o       (fused_linmem_base_o),
        .fused_linmem_limit_o      (fused_linmem_limit_o),

        .s0_mode_key_i             (s0_mode_key_i),
        .s0_flush_i                (s0_flush_i),
        .s0_out_ready_i            (s0_out_ready_i),
        .s0_native_valid_i         (s0_native_valid_i),
        .s0_native_ready_o         (s0_native_ready_o),
        .s0_native_pc_i            (s0_native_pc_i),
        .s0_native_insn_i          (s0_native_insn_i),
        .s0_native_out_valid_o     (s0_native_out_valid_o),
        .s0_native_out_pc_o        (s0_native_out_pc_o),
        .s0_native_out_insn_o      (s0_native_out_insn_o),
        .s0_cfg_valid_i            (s0_cfg_valid_i),
        .s0_cfg_ready_o            (s0_cfg_ready_o),
        .s0_cfg_op_i               (s0_cfg_op_i),
        .s0_cfg_idx_i              (s0_cfg_idx_i),
        .s0_cfg_subword_i          (s0_cfg_subword_i),
        .s0_cfg_data_i             (s0_cfg_data_i),
        .s0_cfg_reject_o           (s0_cfg_reject_o),
        .s0_xcmd_valid_i           (s0_xcmd_valid_i),
        .s0_xcmd_ready_o           (s0_xcmd_ready_o),
        .s0_xcmd_op_i              (s0_xcmd_op_i),
        .s0_xcmd_arg_i             (s0_xcmd_arg_i),
        .s0_xcmd_ok_o              (s0_xcmd_ok_o),
        .s0_xcmd_reject_o          (s0_xcmd_reject_o),
        .s0_xcmd_fault_code_o      (s0_xcmd_fault_code_o),
        .s0_linmem_cfg_we_i        (s0_linmem_cfg_we_i),
        .s0_linmem_cfg_en_i        (s0_linmem_cfg_en_i),
        .s0_linmem_base_i          (s0_linmem_base_i),
        .s0_linmem_limit_i         (s0_linmem_limit_i),
        .s0_fence_i_i              (s0_fence_i_i),
        .s0_coh_inv_valid_i        (s0_coh_inv_valid_i),
        .s0_coh_inv_addr_i         (s0_coh_inv_addr_i),
        .s0_ckpt_save_i            (s0_ckpt_save_i),
        .s0_ckpt_save_id_i         (s0_ckpt_save_id_i),
        .s0_arch_commit_i          (s0_arch_commit_i),
        .s0_rollback_valid_i       (s0_rollback_valid_i),
        .s0_rollback_to_arch_i     (s0_rollback_to_arch_i),
        .s0_rollback_ckpt_id_i     (s0_rollback_ckpt_id_i),
        .s0_fetch_valid_i          (s0_fetch_valid_i),
        .s0_fetch_ready_o          (s0_fetch_ready_o),
        .s0_fetch_pc_i             (s0_fetch_pc_i),
        .s0_fetch_bytes_i          (s0_fetch_bytes_i),
        .s0_fetch_valid_bytes_i    (s0_fetch_valid_bytes_i),
        .s0_fetch_asid_i           (s0_fetch_asid_i),
        .s0_fetch_phys_page_i      (s0_fetch_phys_page_i),
        .s0_fetch_code_gen_i       (s0_fetch_code_gen_i),
        .s0_fetch_exec_perm_ok_i   (s0_fetch_exec_perm_ok_i),
        .s0_fetch_bundle_flush_i   (s0_fetch_bundle_flush_i),
        .s0_fetch_linmem_addr_i    (s0_fetch_linmem_addr_i),
        .s0_fetch_consumed_valid_o (s0_fetch_consumed_valid_o),
        .s0_fetch_consumed_bytes_o (s0_fetch_consumed_bytes_o),
        .s0_fetch_consumed_ops_o   (s0_fetch_consumed_ops_o),
        .s0_fetch_duc_hit_o        (s0_fetch_duc_hit_o),
        .s0_cstack_cmd_valid_i     (s0_cstack_cmd_valid_i),
        .s0_cstack_cmd_op_i        (s0_cstack_cmd_op_i),
        .s0_cstack_cmd_depth_i     (s0_cstack_cmd_depth_i),
        .s0_cstack_cmd_cond_i      (s0_cstack_cmd_cond_i),
        .s0_cstack_cmd_taken_i     (s0_cstack_cmd_taken_i),
        .s0_cstack_cmd_arity_i     (s0_cstack_cmd_arity_i),
        .s0_cstack_cmd_cont_pc_i   (s0_cstack_cmd_cont_pc_i),
        .s0_cstack_cmd_end_pc_i    (s0_cstack_cmd_end_pc_i),
        .s0_emit_valid_o           (s0_emit_valid_o),
        .s0_emit_class_o           (s0_emit_class_o),
        .s0_emit_domain_o          (s0_emit_domain_o),
        .s0_emit_rd_o              (s0_emit_rd_o),
        .s0_emit_rs1_o             (s0_emit_rs1_o),
        .s0_emit_rs2_o             (s0_emit_rs2_o),
        .s0_emit_rs3_o             (s0_emit_rs3_o),
        .s0_emit_imm_o             (s0_emit_imm_o),
        .s0_emit_pc_o              (s0_emit_pc_o),
        .s0_emit_op_o              (s0_emit_op_o),
        .s0_emit_mem_size_o        (s0_emit_mem_size_o),
        .s0_emit_use_imm_o         (s0_emit_use_imm_o),
        .s0_emit_is_amo_o          (s0_emit_is_amo_o),
        .s0_emit_amo_aq_o          (s0_emit_amo_aq_o),
        .s0_emit_amo_rl_o          (s0_emit_amo_rl_o),
        .s0_emit_ztso_o            (s0_emit_ztso_o),
        .s0_emit_is_mmio_o         (s0_emit_is_mmio_o),
        .s0_emit_is_linmem_o       (s0_emit_is_linmem_o),
        .s0_emit_bounds_ok_o       (s0_emit_bounds_ok_o),
        .s0_emit_is_ext_alu_o      (s0_emit_is_ext_alu_o),
        .s0_emit_wr_aux6_o         (s0_emit_wr_aux6_o),
        .s0_emit_rd_aux6_o         (s0_emit_rd_aux6_o),
        .s0_emit_op_flag0_o        (s0_emit_op_flag0_o),
        .s0_emit_op_flag1_o        (s0_emit_op_flag1_o),
        .s0_emit_aux_ctrl_o        (s0_emit_aux_ctrl_o),
        .s0_emit_macro_first_o     (s0_emit_macro_first_o),
        .s0_emit_macro_last_o      (s0_emit_macro_last_o),
        .s0_emit_store_auth_o      (s0_emit_store_auth_o),
        .s0_cstack_br_valid_o      (s0_cstack_br_valid_o),
        .s0_cstack_br_target_o     (s0_cstack_br_target_o),
        .s0_cstack_br_saved_sp_o   (s0_cstack_br_saved_sp_o),
        .s0_cstack_br_kind_o       (s0_cstack_br_kind_o),
        .s0_cstack_br_arity_o      (s0_cstack_br_arity_o),
        .s0_cstack_sp_o            (s0_cstack_sp_o),
        .s0_cstack_arch_sp_o       (s0_cstack_arch_sp_o),
        .s0_cstack_ckpt_valid_o    (s0_cstack_ckpt_valid_o),
        .s0_cstack_trap_o          (s0_cstack_trap_o),
        .s0_cstack_trap_code_o     (s0_cstack_trap_code_o),
        .s0_native_bypass_o        (s0_native_bypass_o),
        .s0_pack_state_o           (s0_pack_state_o),
        .s0_staged_state_o         (s0_staged_state_o),
        .s0_active_valid_o         (s0_active_valid_o),
        .s0_active_pack_hash_o     (s0_active_pack_hash_o),
        .s0_decode_epoch_o         (s0_decode_epoch_o),
        .s0_chimera_entered_o      (s0_chimera_entered_o),
        .s0_freeze_admission_o     (s0_freeze_admission_o),
        .s0_pack_req_ztso_o        (s0_pack_req_ztso_o),
        .s0_ztso_en_o              (s0_ztso_en_o),
        .s0_macro_inflight_o       (s0_macro_inflight_o),
        .s0_macro_open_o           (s0_macro_open_o),
        .s0_oob_trap_o             (s0_oob_trap_o),
        .s0_trap_valid_o           (s0_trap_valid_o),
        .s0_trap_code_o            (s0_trap_code_o),
        .s0_trap_pc_o              (s0_trap_pc_o),
        .s0_trap_tval_o            (s0_trap_tval_o),
        .s0_sp_depth_o             (s0_sp_depth_o),
        .s0_arch_sp_depth_o        (s0_arch_sp_depth_o),
        .s0_tos_reg_o              (s0_tos_reg_o),
        .s0_ckpt_valid_o           (s0_ckpt_valid_o),
        .s0_linmem_en_o            (s0_linmem_en_o),
        .s0_linmem_base_o          (s0_linmem_base_o),
        .s0_linmem_limit_o         (s0_linmem_limit_o),
        .s0_o_duc_hit_ctr_o        (s0_o_duc_hit_ctr_o),
        .s0_o_duc_miss_ctr_o       (s0_o_duc_miss_ctr_o),
        .s0_o_guest_op_ctr_o       (s0_o_guest_op_ctr_o),
        .s0_o_emit_uop_ctr_o       (s0_o_emit_uop_ctr_o),
        .s0_o_fold_ctr_o           (s0_o_fold_ctr_o),
        .s0_o_oob_trap_ctr_o       (s0_o_oob_trap_ctr_o),
        .s0_o_rollback_ctr_o       (s0_o_rollback_ctr_o),
        .s0_o_superblock_ctr_o     (s0_o_superblock_ctr_o),

        .s1_mode_key_i             (s1_mode_key_i),
        .s1_flush_i                (s1_flush_i),
        .s1_out_ready_i            (s1_out_ready_i),
        .s1_native_valid_i         (s1_native_valid_i),
        .s1_native_ready_o         (s1_native_ready_o),
        .s1_native_pc_i            (s1_native_pc_i),
        .s1_native_insn_i          (s1_native_insn_i),
        .s1_native_out_valid_o     (s1_native_out_valid_o),
        .s1_native_out_pc_o        (s1_native_out_pc_o),
        .s1_native_out_insn_o      (s1_native_out_insn_o),
        .s1_cfg_valid_i            (s1_cfg_valid_i),
        .s1_cfg_ready_o            (s1_cfg_ready_o),
        .s1_cfg_op_i               (s1_cfg_op_i),
        .s1_cfg_idx_i              (s1_cfg_idx_i),
        .s1_cfg_subword_i          (s1_cfg_subword_i),
        .s1_cfg_data_i             (s1_cfg_data_i),
        .s1_cfg_reject_o           (s1_cfg_reject_o),
        .s1_xcmd_valid_i           (s1_xcmd_valid_i),
        .s1_xcmd_ready_o           (s1_xcmd_ready_o),
        .s1_xcmd_op_i              (s1_xcmd_op_i),
        .s1_xcmd_arg_i             (s1_xcmd_arg_i),
        .s1_xcmd_ok_o              (s1_xcmd_ok_o),
        .s1_xcmd_reject_o          (s1_xcmd_reject_o),
        .s1_xcmd_fault_code_o      (s1_xcmd_fault_code_o),
        .s1_linmem_cfg_we_i        (s1_linmem_cfg_we_i),
        .s1_linmem_cfg_en_i        (s1_linmem_cfg_en_i),
        .s1_linmem_base_i          (s1_linmem_base_i),
        .s1_linmem_limit_i         (s1_linmem_limit_i),
        .s1_fence_i_i              (s1_fence_i_i),
        .s1_coh_inv_valid_i        (s1_coh_inv_valid_i),
        .s1_coh_inv_addr_i         (s1_coh_inv_addr_i),
        .s1_ckpt_save_i            (s1_ckpt_save_i),
        .s1_ckpt_save_id_i         (s1_ckpt_save_id_i),
        .s1_arch_commit_i          (s1_arch_commit_i),
        .s1_rollback_valid_i       (s1_rollback_valid_i),
        .s1_rollback_to_arch_i     (s1_rollback_to_arch_i),
        .s1_rollback_ckpt_id_i     (s1_rollback_ckpt_id_i),
        .s1_fetch_valid_i          (s1_fetch_valid_i),
        .s1_fetch_ready_o          (s1_fetch_ready_o),
        .s1_fetch_pc_i             (s1_fetch_pc_i),
        .s1_fetch_bytes_i          (s1_fetch_bytes_i),
        .s1_fetch_valid_bytes_i    (s1_fetch_valid_bytes_i),
        .s1_fetch_asid_i           (s1_fetch_asid_i),
        .s1_fetch_phys_page_i      (s1_fetch_phys_page_i),
        .s1_fetch_code_gen_i       (s1_fetch_code_gen_i),
        .s1_fetch_exec_perm_ok_i   (s1_fetch_exec_perm_ok_i),
        .s1_fetch_bundle_flush_i   (s1_fetch_bundle_flush_i),
        .s1_fetch_linmem_addr_i    (s1_fetch_linmem_addr_i),
        .s1_fetch_consumed_valid_o (s1_fetch_consumed_valid_o),
        .s1_fetch_consumed_bytes_o (s1_fetch_consumed_bytes_o),
        .s1_fetch_consumed_ops_o   (s1_fetch_consumed_ops_o),
        .s1_fetch_duc_hit_o        (s1_fetch_duc_hit_o),
        .s1_cstack_cmd_valid_i     (s1_cstack_cmd_valid_i),
        .s1_cstack_cmd_op_i        (s1_cstack_cmd_op_i),
        .s1_cstack_cmd_depth_i     (s1_cstack_cmd_depth_i),
        .s1_cstack_cmd_cond_i      (s1_cstack_cmd_cond_i),
        .s1_cstack_cmd_taken_i     (s1_cstack_cmd_taken_i),
        .s1_cstack_cmd_arity_i     (s1_cstack_cmd_arity_i),
        .s1_cstack_cmd_cont_pc_i   (s1_cstack_cmd_cont_pc_i),
        .s1_cstack_cmd_end_pc_i    (s1_cstack_cmd_end_pc_i),
        .s1_emit_valid_o           (s1_emit_valid_o),
        .s1_emit_class_o           (s1_emit_class_o),
        .s1_emit_domain_o          (s1_emit_domain_o),
        .s1_emit_rd_o              (s1_emit_rd_o),
        .s1_emit_rs1_o             (s1_emit_rs1_o),
        .s1_emit_rs2_o             (s1_emit_rs2_o),
        .s1_emit_rs3_o             (s1_emit_rs3_o),
        .s1_emit_imm_o             (s1_emit_imm_o),
        .s1_emit_pc_o              (s1_emit_pc_o),
        .s1_emit_op_o              (s1_emit_op_o),
        .s1_emit_mem_size_o        (s1_emit_mem_size_o),
        .s1_emit_use_imm_o         (s1_emit_use_imm_o),
        .s1_emit_is_amo_o          (s1_emit_is_amo_o),
        .s1_emit_amo_aq_o          (s1_emit_amo_aq_o),
        .s1_emit_amo_rl_o          (s1_emit_amo_rl_o),
        .s1_emit_ztso_o            (s1_emit_ztso_o),
        .s1_emit_is_mmio_o         (s1_emit_is_mmio_o),
        .s1_emit_is_linmem_o       (s1_emit_is_linmem_o),
        .s1_emit_bounds_ok_o       (s1_emit_bounds_ok_o),
        .s1_emit_is_ext_alu_o      (s1_emit_is_ext_alu_o),
        .s1_emit_wr_aux6_o         (s1_emit_wr_aux6_o),
        .s1_emit_rd_aux6_o         (s1_emit_rd_aux6_o),
        .s1_emit_op_flag0_o        (s1_emit_op_flag0_o),
        .s1_emit_op_flag1_o        (s1_emit_op_flag1_o),
        .s1_emit_aux_ctrl_o        (s1_emit_aux_ctrl_o),
        .s1_emit_macro_first_o     (s1_emit_macro_first_o),
        .s1_emit_macro_last_o      (s1_emit_macro_last_o),
        .s1_emit_store_auth_o      (s1_emit_store_auth_o),
        .s1_cstack_br_valid_o      (s1_cstack_br_valid_o),
        .s1_cstack_br_target_o     (s1_cstack_br_target_o),
        .s1_cstack_br_saved_sp_o   (s1_cstack_br_saved_sp_o),
        .s1_cstack_br_kind_o       (s1_cstack_br_kind_o),
        .s1_cstack_br_arity_o      (s1_cstack_br_arity_o),
        .s1_cstack_sp_o            (s1_cstack_sp_o),
        .s1_cstack_arch_sp_o       (s1_cstack_arch_sp_o),
        .s1_cstack_ckpt_valid_o    (s1_cstack_ckpt_valid_o),
        .s1_cstack_trap_o          (s1_cstack_trap_o),
        .s1_cstack_trap_code_o     (s1_cstack_trap_code_o),
        .s1_native_bypass_o        (s1_native_bypass_o),
        .s1_pack_state_o           (s1_pack_state_o),
        .s1_staged_state_o         (s1_staged_state_o),
        .s1_active_valid_o         (s1_active_valid_o),
        .s1_active_pack_hash_o     (s1_active_pack_hash_o),
        .s1_decode_epoch_o         (s1_decode_epoch_o),
        .s1_chimera_entered_o      (s1_chimera_entered_o),
        .s1_freeze_admission_o     (s1_freeze_admission_o),
        .s1_pack_req_ztso_o        (s1_pack_req_ztso_o),
        .s1_ztso_en_o              (s1_ztso_en_o),
        .s1_macro_inflight_o       (s1_macro_inflight_o),
        .s1_macro_open_o           (s1_macro_open_o),
        .s1_oob_trap_o             (s1_oob_trap_o),
        .s1_trap_valid_o           (s1_trap_valid_o),
        .s1_trap_code_o            (s1_trap_code_o),
        .s1_trap_pc_o              (s1_trap_pc_o),
        .s1_trap_tval_o            (s1_trap_tval_o),
        .s1_sp_depth_o             (s1_sp_depth_o),
        .s1_arch_sp_depth_o        (s1_arch_sp_depth_o),
        .s1_tos_reg_o              (s1_tos_reg_o),
        .s1_ckpt_valid_o           (s1_ckpt_valid_o),
        .s1_linmem_en_o            (s1_linmem_en_o),
        .s1_linmem_base_o          (s1_linmem_base_o),
        .s1_linmem_limit_o         (s1_linmem_limit_o),
        .s1_o_duc_hit_ctr_o        (s1_o_duc_hit_ctr_o),
        .s1_o_duc_miss_ctr_o       (s1_o_duc_miss_ctr_o),
        .s1_o_guest_op_ctr_o       (s1_o_guest_op_ctr_o),
        .s1_o_emit_uop_ctr_o       (s1_o_emit_uop_ctr_o),
        .s1_o_fold_ctr_o           (s1_o_fold_ctr_o),
        .s1_o_oob_trap_ctr_o       (s1_o_oob_trap_ctr_o),
        .s1_o_rollback_ctr_o       (s1_o_rollback_ctr_o),
        .s1_o_superblock_ctr_o     (s1_o_superblock_ctr_o),

        .f_pod_quiesce_flush_o       (f_pod_quiesce_flush_o),
        .f_pod_quiesce_flushed_o     (f_pod_quiesce_flushed_o),
        .f_s0_stack_rat_o            (f_s0_stack_rat_o),
        .f_s0_arch_rat_o             (f_s0_arch_rat_o),
        .f_s0_emit_ckpt_sp_o         (f_s0_emit_ckpt_sp_o),
        .f_s0_cstack_ckpt_sp_o       (f_s0_cstack_ckpt_sp_o),
        .f_s0_dec_valid_o            (f_s0_dec_valid_o),
        .f_s0_emit_s1_valid_o        (f_s0_emit_s1_valid_o),
        .f_s0_ctrl_cfg_clear_all_o   (f_s0_ctrl_cfg_clear_all_o),
        .f_s1_stack_rat_o            (f_s1_stack_rat_o),
        .f_s1_arch_rat_o             (f_s1_arch_rat_o),
        .f_s1_emit_ckpt_sp_o         (f_s1_emit_ckpt_sp_o),
        .f_s1_cstack_ckpt_sp_o       (f_s1_cstack_ckpt_sp_o),
        .f_s1_dec_valid_o            (f_s1_dec_valid_o),
        .f_s1_emit_s1_valid_o        (f_s1_emit_s1_valid_o),
        .f_s1_emit_s1_tpl_ok_o       (f_s1_emit_s1_tpl_ok_o),
        .f_s1_emit_s1_tpl_rdata_o    (f_s1_emit_s1_tpl_rdata_o),
        .f_s1_emit_s1_f0_o           (f_s1_emit_s1_f0_o),
        .f_s1_emit_s1_f1_o           (f_s1_emit_s1_f1_o),
        .f_s1_ctrl_cfg_clear_all_o   (f_s1_ctrl_cfg_clear_all_o),
        .f_s1_ctrl_linmem_guard_en_o (f_s1_ctrl_linmem_guard_en_o),
        .f_s1_fe_fault_valid_o       (f_s1_fe_fault_valid_o)
    );

    // -------------------------------------------------------------------------
    // Reset discipline & k-induction past tracker
    // -------------------------------------------------------------------------
    reg f_past_valid = 1'b0;
    always @(posedge clk_i) begin
        f_past_valid <= 1'b1;
    end

    always @(*) begin
        if (!f_past_valid) begin
            assume (!rst_n_i);
        end
    end

    // -------------------------------------------------------------------------
    // Independent 66-bit Wrap-Safe Linear-Memory OOB Reference Check (Slice 1)
    // -------------------------------------------------------------------------
    function automatic [5:0] ref_access_bytes(input [2:0] sz);
        case (sz)
            3'd0:    ref_access_bytes = 6'd1;
            3'd1:    ref_access_bytes = 6'd2;
            3'd2:    ref_access_bytes = 6'd4;
            3'd3:    ref_access_bytes = 6'd8;
            3'd4:    ref_access_bytes = 6'd16;
            3'd5:    ref_access_bytes = 6'd32;
            default: ref_access_bytes = 6'd0;
        endcase
    endfunction

    reg [SLICE_EMIT_W-1:0] ref_s1_lane_oob;
    reg [SLICE_EMIT_W-1:0] ref_s1_lane_pre_oob;
    reg                    ref_s1_first_is_oob;
    integer                li;

    always @(*) begin
        ref_s1_lane_oob     = {SLICE_EMIT_W{1'b0}};
        ref_s1_lane_pre_oob = {SLICE_EMIT_W{1'b0}};
        ref_s1_first_is_oob = 1'b0;

        for (li = 0; li < SLICE_EMIT_W; li = li + 1) begin : blk_ref_s1_oob
            reg [63:0] w_v;
            reg [3:0]  kind_v;
            reg        use_imm_v;
            reg [2:0]  aux_v;
            reg [31:0] imm32_v;
            reg [5:0]  ab_v;
            reg [63:0] f0_v;
            reg [63:0] f1_v;
            reg [63:0] soff_v;
            reg [65:0] end_off_v;
            reg        lm_v;
            reg        oob_v;

            w_v       = f_s1_emit_s1_tpl_rdata_o[li*64 +: 64];
            kind_v    = w_v[3:0];
            use_imm_v = w_v[10];
            aux_v     = w_v[24:22];
            imm32_v   = w_v[63:32];
            ab_v      = ref_access_bytes(aux_v);
            f0_v      = f_s1_emit_s1_f0_o[li*64 +: 64];
            f1_v      = f_s1_emit_s1_f1_o[li*64 +: 64];
            soff_v    = use_imm_v ? {32'd0, imm32_v} : f1_v;
            end_off_v = {2'b00, f0_v} + {2'b00, soff_v} + {60'd0, ab_v};

            lm_v = f_s1_emit_s1_valid_o[li] && f_s1_emit_s1_tpl_ok_o[li] &&
                   ((kind_v == TPL_LINMEM_LOAD) ||
                    (kind_v == TPL_LINMEM_STORE) ||
                    (kind_v == TPL_LINMEM_AMO));
            oob_v = lm_v && (!s1_linmem_en_o || (ab_v == 6'd0) || (end_off_v > {2'b00, s1_linmem_limit_o}));

            ref_s1_lane_oob[li]     = oob_v;
            ref_s1_lane_pre_oob[li] = f_s1_emit_s1_valid_o[li] &&
                                      (!f_s1_emit_s1_tpl_ok_o[li] || (kind_v == TPL_TRAP));
        end

        ref_s1_first_is_oob = ref_s1_lane_oob[0] && !ref_s1_lane_pre_oob[0];
    end

    // -------------------------------------------------------------------------
    // Safety & Isolation Assertions (BMC + Unbounded k-Induction Prove)
    // -------------------------------------------------------------------------
    integer k;
    always @(posedge clk_i) begin
        if (rst_n_i) begin
            // Structural depth bounds (inductive across live, arch & checkpoints!)
            assert (s0_sp_depth_o       <= SP_W'(STACK_DEPTH));
            assert (s0_arch_sp_depth_o  <= SP_W'(STACK_DEPTH));
            assert (s1_sp_depth_o       <= SP_W'(STACK_DEPTH));
            assert (s1_arch_sp_depth_o  <= SP_W'(STACK_DEPTH));
            assert (s0_cstack_sp_o      <= CSTACK_SP_W'(CSTACK_DEPTH));
            assert (s0_cstack_arch_sp_o <= CSTACK_SP_W'(CSTACK_DEPTH));
            assert (s1_cstack_sp_o      <= CSTACK_SP_W'(CSTACK_DEPTH));
            assert (s1_cstack_arch_sp_o <= CSTACK_SP_W'(CSTACK_DEPTH));
            for (k = 0; k < CKPT_N; k = k + 1) begin
                assert (f_s0_emit_ckpt_sp_o[k*SP_W +: SP_W]               <= SP_W'(STACK_DEPTH));
                assert (f_s1_emit_ckpt_sp_o[k*SP_W +: SP_W]               <= SP_W'(STACK_DEPTH));
                assert (f_s0_cstack_ckpt_sp_o[k*CSTACK_SP_W +: CSTACK_SP_W] <= CSTACK_SP_W'(CSTACK_DEPTH));
                assert (f_s1_cstack_ckpt_sp_o[k*CSTACK_SP_W +: CSTACK_SP_W] <= CSTACK_SP_W'(CSTACK_DEPTH));
            end

            assert (pod_fused_o     == (pod_state_o == POD_FUSED));
            assert (pod_quiescing_o == ((pod_state_o == POD_QUIESCE_FUS) ||
                                        (pod_state_o == POD_QUIESCE_SPL)));
            assert (f_pod_quiesce_flush_o == pod_quiescing_o);

            // -----------------------------------------------------------------
            // P1: Split-Mode Bidirectional Native RVA23 100% Invariance
            //     (S0 Native || S1 Wasm AND swapped S0 Wasm || S1 Native;
            //      Directly KILLS MOSAIC_CHIMERA_POD_MUTANT_CROSS_BLEED!)
            // -----------------------------------------------------------------
            if (pod_state_o == POD_SPLIT) begin
                if (s0_mode_key_i == 8'd0) begin
                    assert (s0_native_bypass_o);
                    assert (s0_native_out_valid_o == s0_native_valid_i);
                    assert (s0_native_out_pc_o    == s0_native_pc_i);
                    assert (s0_native_out_insn_o  == s0_native_insn_i);
                    assert (s0_native_ready_o     == s0_out_ready_i);
                    assert (s0_emit_valid_o       == {SLICE_EMIT_W{1'b0}});
                    assert (!s0_trap_valid_o);
                    assert (!s0_oob_trap_o);
                    assert (!s0_ztso_en_o);
                    assert (!s0_macro_inflight_o);
                    assert (!s0_fetch_ready_o);
                    assert (!s0_cstack_trap_o);
                end
                if (s1_mode_key_i == 8'd0) begin
                    assert (s1_native_bypass_o);
                    assert (s1_native_out_valid_o == s1_native_valid_i);
                    assert (s1_native_out_pc_o    == s1_native_pc_i);
                    assert (s1_native_out_insn_o  == s1_native_insn_i);
                    assert (s1_native_ready_o     == s1_out_ready_i);
                    assert (s1_emit_valid_o       == {SLICE_EMIT_W{1'b0}});
                    assert (!s1_trap_valid_o);
                    assert (!s1_oob_trap_o);
                    assert (!s1_ztso_en_o);
                    assert (!s1_macro_inflight_o);
                    assert (!s1_fetch_ready_o);
                    assert (!s1_cstack_trap_o);
                end

                // -------------------------------------------------------------
                // P2: Slice 1 66-Bit Linear-Memory Sandbox Bounds Guard (Split)
                // -------------------------------------------------------------
                assert (!(s1_trap_valid_o && (|s1_emit_valid_o)));
                assert (!(s1_oob_trap_o   && (|s1_emit_valid_o)));

                for (k = 0; k < SLICE_EMIT_W; k = k + 1) begin
                    if (s1_emit_valid_o[k]) begin
                        if (s1_emit_is_linmem_o[k]) begin
                            assert (s1_emit_bounds_ok_o[k]);
                        end
                        if ((s1_emit_class_o[k*3 +: 3] == UOP_STORE) ||
                            s1_emit_is_amo_o[k] || s1_emit_is_mmio_o[k] || s1_emit_store_auth_o[k]) begin
                            assert (s1_emit_macro_last_o[k]);
                        end
                    end
                end

                if ((s1_mode_key_i != 8'd0) && !s1_flush_i && !s1_rollback_valid_i &&
                    !s1_cstack_trap_o && !f_s1_ctrl_cfg_clear_all_o &&
                    !f_s1_fe_fault_valid_o && f_s1_ctrl_linmem_guard_en_o &&
                    (|ref_s1_lane_oob)) begin
                    assert (s1_emit_valid_o == {SLICE_EMIT_W{1'b0}});
                    if (ref_s1_first_is_oob) begin
                        assert (s1_oob_trap_o);
                        assert (s1_trap_valid_o);
                        assert (s1_trap_code_o == FAULT_LINMEM_OOB);
                    end
                end
            end

            // -----------------------------------------------------------------
            // P3: Quiesce Barrier Invariants (Zero Admission / Zero Leak)
            // -----------------------------------------------------------------
            if (pod_quiescing_o) begin
                assert (!pod_fused_o);
                assert (!pod_ztso_en_o);
                assert (!s0_ztso_en_o);
                assert (!s1_ztso_en_o);
                assert (!s0_native_ready_o);
                assert (!s1_native_ready_o);
                assert (s0_native_out_valid_o == {SLICE_EMIT_W{1'b0}});
                assert (s1_native_out_valid_o == {SLICE_EMIT_W{1'b0}});
                assert (!s0_fetch_ready_o);
                assert (!s1_fetch_ready_o);
                assert (pod_emit_valid_o == {POD_EMIT_W{1'b0}});
                assert (!s0_trap_valid_o);
                assert (!s1_trap_valid_o);
                assert (!s0_oob_trap_o);
                assert (!s1_oob_trap_o);
            end

            // -----------------------------------------------------------------
            // P4: Fused Mode Coherence, Bounds Forwarding & Lockstep Ztso
            // -----------------------------------------------------------------
            if (pod_state_o == POD_FUSED) begin
                assert (s1_ztso_en_o == s0_ztso_en_o);
                assert (pod_ztso_en_o == s0_ztso_en_o);
                assert (fused_linmem_en_o    == s0_linmem_en_o);
                assert (fused_linmem_base_o  == s0_linmem_base_o);
                assert (fused_linmem_limit_o == s0_linmem_limit_o);
                assert (s1_linmem_en_o       == s0_linmem_en_o);
                assert (s1_linmem_base_o     == s0_linmem_base_o);
                assert (s1_linmem_limit_o    == s0_linmem_limit_o);
                assert (!(s0_trap_valid_o && (|pod_emit_valid_o)));

                if (s0_mode_key_i == 8'd0) begin
                    assert (s0_native_bypass_o && s1_native_bypass_o);
                    assert (pod_native_out_valid_o == {s1_native_valid_i, s0_native_valid_i});
                    assert (s0_native_ready_o == (s0_out_ready_i && s1_out_ready_i));
                    assert (s1_native_ready_o == (s0_out_ready_i && s1_out_ready_i));
                    assert (pod_emit_valid_o  == {POD_EMIT_W{1'b0}});
                    assert (!pod_ztso_en_o);
                end
            end
        end

        // Sequential invariants across clock edges
        if (f_past_valid && rst_n_i && $past(rst_n_i)) begin
            // P1: Split-Mode Bidirectional Native RVA23 architectural state is 100% frozen
            // regardless of arbitrary peer-slice Wasm activity/traps/rollbacks!
            if ($past(pod_state_o == POD_SPLIT) && $past(s0_mode_key_i == 8'd0) &&
                !$past(f_s0_ctrl_cfg_clear_all_o)) begin
                assert (s0_sp_depth_o       == $past(s0_sp_depth_o));
                assert (s0_arch_sp_depth_o  == $past(s0_arch_sp_depth_o));
                assert (f_s0_stack_rat_o    == $past(f_s0_stack_rat_o));
                assert (s0_cstack_sp_o      == $past(s0_cstack_sp_o));
                assert (s0_o_guest_op_ctr_o == $past(s0_o_guest_op_ctr_o));
                assert (s0_o_emit_uop_ctr_o == $past(s0_o_emit_uop_ctr_o));
            end
            if ($past(pod_state_o == POD_SPLIT) && $past(s1_mode_key_i == 8'd0) &&
                !$past(f_s1_ctrl_cfg_clear_all_o)) begin
                assert (s1_sp_depth_o       == $past(s1_sp_depth_o));
                assert (s1_arch_sp_depth_o  == $past(s1_arch_sp_depth_o));
                assert (f_s1_stack_rat_o    == $past(f_s1_stack_rat_o));
                assert (s1_cstack_sp_o      == $past(s1_cstack_sp_o));
                assert (s1_o_guest_op_ctr_o == $past(s1_o_guest_op_ctr_o));
                assert (s1_o_emit_uop_ctr_o == $past(s1_o_emit_uop_ctr_o));
            end

            // P3: No direct SPLIT <-> FUSED jump without passing through QUIESCE!
            if ($past(pod_state_o == POD_SPLIT)) begin
                assert (pod_state_o != POD_FUSED);
            end
            if ($past(pod_state_o == POD_FUSED)) begin
                assert (pod_state_o != POD_SPLIT);
            end

            // P3: Every quiesce cycle flushes BOTH slices' decouple queues, Stage-1
            // emitters, macro_open, speculative Stack-RAT, and speculative C-Stack!
            if ($past(pod_quiescing_o)) begin
                assert (f_s0_dec_valid_o     == {SLICE_EMIT_W{1'b0}});
                assert (f_s1_dec_valid_o     == {SLICE_EMIT_W{1'b0}});
                assert (f_s0_emit_s1_valid_o == {SLICE_EMIT_W{1'b0}});
                assert (f_s1_emit_s1_valid_o == {SLICE_EMIT_W{1'b0}});
                assert (!s0_macro_open_o);
                assert (!s1_macro_open_o);
                if (!$past(f_s0_ctrl_cfg_clear_all_o)) begin
                    assert (s0_sp_depth_o    == s0_arch_sp_depth_o);
                    assert (f_s0_stack_rat_o == f_s0_arch_rat_o);
                    assert (s0_cstack_sp_o   == s0_cstack_arch_sp_o);
                end
                if (!$past(f_s1_ctrl_cfg_clear_all_o)) begin
                    assert (s1_sp_depth_o    == s1_arch_sp_depth_o);
                    assert (f_s1_stack_rat_o == f_s1_arch_rat_o);
                    assert (s1_cstack_sp_o   == s1_cstack_arch_sp_o);
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // Reachability Cover Witness Points (`FORMAL_COVER`)
    // -------------------------------------------------------------------------
`ifdef FORMAL_COVER
    // Concrete witness search guidance (FORMAL_COVER ONLY — ZERO assumptions in
    // bmc/prove/mutant_cross_bleed safety proofs!): keeps reset deasserted after
    // step 0 and silences orthogonal cache-inv/rollback/cstack noise so Z3 finds
    // deep end-to-end pack-bringup + OOB + Split/Fused emission witnesses fast.
    always @(*) begin
        if (f_past_valid) begin
            assume (rst_n_i);
        end
        assume (!s0_fence_i_i && !s1_fence_i_i);
        assume (!s0_coh_inv_valid_i && !s1_coh_inv_valid_i);
        assume (!s0_flush_i && !s1_flush_i);
        assume (!s0_rollback_valid_i && !s1_rollback_valid_i);
        assume (!s0_ckpt_save_i && !s1_ckpt_save_i);
        assume (!s0_arch_commit_i && !s1_arch_commit_i);
        assume (!s0_cstack_cmd_valid_i && !s1_cstack_cmd_valid_i);
        assume (s0_out_ready_i && s1_out_ready_i);
        assume (s0_fetch_exec_perm_ok_i && s1_fetch_exec_perm_ok_i);
        assume (s0_fetch_bundle_flush_i && s1_fetch_bundle_flush_i);
        assume (!fused_pair_mode_i);
        assume (hw_caps_i == 32'hFFFF_FFFF);
        assume (s0_mode_key_i <= 8'd1 && s1_mode_key_i <= 8'd1);
        assume (s0_native_pc_i == {(SLICE_EMIT_W*64){1'b0}});
        assume (s0_native_insn_i == {(SLICE_EMIT_W*32){1'b0}});
        assume (s1_native_pc_i == {(SLICE_EMIT_W*64){1'b0}});
        assume (s1_native_insn_i == {(SLICE_EMIT_W*32){1'b0}});
        assume (s0_cfg_idx_i[9:2] == 8'd0 && s1_cfg_idx_i[9:2] == 8'd0);
        assume (s0_xcmd_arg_i == 64'd0 && s1_xcmd_arg_i == 64'd0);
        assume (s0_linmem_base_i == 64'd0 && s1_linmem_base_i == 64'd0);
        assume (s0_fetch_pc_i[63:4] == 60'd0 && s1_fetch_pc_i[63:4] == 60'd0);
        assume (s0_fetch_bytes_i[127:8] == 120'd0 && s1_fetch_bytes_i[127:8] == 120'd0);
        assume (s0_fetch_valid_bytes_i == 5'd4 && s1_fetch_valid_bytes_i == 5'd4);
        assume (s0_fetch_asid_i == 16'd0 && s1_fetch_asid_i == 16'd0);
        assume (s0_fetch_phys_page_i == 44'd0 && s1_fetch_phys_page_i == 44'd0);
        assume (s0_fetch_code_gen_i == 16'd0 && s1_fetch_code_gen_i == 16'd0);
        // Mirror pack config/xcmd across slices & fix canonical manifest words in
        // FORMAL_COVER only so Z3 hits deep Split+OOB & Fused Wasm witnesses fast
        // without brute-forcing 256b manifest magic/budget words.
        assume (s1_cfg_valid_i   == s0_cfg_valid_i);
        assume (s1_cfg_op_i      == s0_cfg_op_i);
        assume (s1_cfg_idx_i     == s0_cfg_idx_i);
        assume (s1_cfg_subword_i == s0_cfg_subword_i);
        assume (s1_cfg_data_i    == s0_cfg_data_i);
        assume (s1_xcmd_valid_i  == s0_xcmd_valid_i);
        assume (s1_xcmd_op_i     == s0_xcmd_op_i);
        if (s0_cfg_valid_i && (s0_cfg_op_i == 3'd3)) begin
            if (s0_cfg_subword_i == 3'd0) assume (s0_cfg_data_i == 64'hD955_A8E8_D955_A8E8);
            if (s0_cfg_subword_i == 3'd1) assume (s0_cfg_data_i == 64'h0000_0000_4348_4D34);
            if (s0_cfg_subword_i == 3'd2) assume (s0_cfg_data_i == 64'h0004_0004_0002_0002);
            if (s0_cfg_subword_i == 3'd3) assume (s0_cfg_data_i == 64'h0000_0000_0000_000F);
        end
    end

    always @(posedge clk_i) begin
        if (rst_n_i) begin
            // Cover 1: Split Mode — Slice 0 full native RVA23 bypass AT THE EXACT
            // SAME CYCLE Slice 1 suffers a hardware OOB trap with 0 leaked uops!
            cover ((pod_state_o == POD_SPLIT) &&
                   (s0_mode_key_i == 8'd0) &&
                   (s0_native_out_valid_o == {SLICE_EMIT_W{1'b1}}) &&
                   (s1_mode_key_i != 8'd0) &&
                   s1_oob_trap_o &&
                   (s1_emit_valid_o == {SLICE_EMIT_W{1'b0}}));

            // Cover 2: Split Mode — Slice 0 native bypass + Slice 1 live Wasm emission
            cover ((pod_state_o == POD_SPLIT) &&
                   (s0_mode_key_i == 8'd0) &&
                   (s0_native_out_valid_o == {SLICE_EMIT_W{1'b1}}) &&
                   (s1_mode_key_i != 8'd0) &&
                   (|s1_emit_valid_o));

            // Cover 3: Clean SPLIT -> QUIESCE -> FUSED Native 4-wide bypass
            cover ((pod_state_o == POD_FUSED) &&
                   (s0_mode_key_i == 8'd0) &&
                   (pod_native_out_valid_o == {POD_EMIT_W{1'b1}}));

            // Cover 4: Clean FUSED -> QUIESCE_SPL -> SPLIT return after quiesce flush
            cover (f_past_valid &&
                   $past(pod_state_o == POD_QUIESCE_SPL) &&
                   (pod_state_o == POD_SPLIT) &&
                   (s0_sp_depth_o == s0_arch_sp_depth_o) &&
                   (s1_sp_depth_o == s1_arch_sp_depth_o));

            // Cover 5: Fused Wasm mode active with live emission
            cover ((pod_state_o == POD_FUSED) &&
                   (s0_mode_key_i != 8'd0) &&
                   (|pod_emit_valid_o));
        end
    end
`endif

endmodule : chimera_pod_isolation_harness

`default_nettype wire
