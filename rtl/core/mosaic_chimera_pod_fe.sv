// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- Wave 15B-2 Symmetric Dual-Slice Split/Merge Chimera v2 Pod
// Frontend (`mosaic_chimera_pod_fe`).
//
// Parameterized by `SLICE_EMIT_W`:
//   * `SLICE_EMIT_W = 1` : `W2 Pod` (`1+1` Split <-> `2`-wide Fused)
//   * `SLICE_EMIT_W = 2` : `W4 Pod` (`2+2` Split <-> `4`-wide Fused)
//
// Instantiates two canonical `mosaic_chimera_v2_fe` slices (`u_slice0`, `u_slice1`),
// each equipped with its own independent `64`-entry `Chimera-DuC` (`CBC_ENTRIES=64`),
// 3-tier `ParseVM` (`256`-LUT + `32`-CAM + bounded LEB128), 32-entry Hardware
// `C-Stack`, `Stack-RAT`, 66-bit wrap-safe Linear-Memory Sandbox Bounds Guard,
// and independent `mode_key`:
//
//   1. SPLIT MODE (`pod_state_o == POD_SPLIT`, `fused_active_i == 1'b0`):
//      - `u_slice0` and `u_slice1` operate 100% independently with ZERO shared
//        control, `DµC`, `Stack-RAT`, `C-Stack`, or bounds-guard state.
//      - Flagship real-world workload: Slice 0 runs hard real-time native RVA23
//        (`s0_mode_key_i == 8'd0`, 0-cycle zero-overhead native bypass) AT THE
//        EXACT SAME TIME Slice 1 runs an isolated hardware W3C WebAssembly
//        micro-container (`s1_mode_key_i != 8'd0`) protected by its own 66-bit
//        wrap-safe linear-memory bounds guard.
//      - An OOB memory attack, trap, flush, or rollback on Slice 1 traps Slice 1
//        ONLY with ZERO cycles of stall and ZERO bytes leaked to Slice 0.
//
//   2. FUSED MODE (`pod_state_o == POD_FUSED`, `fused_active_i == 1'b1`):
//      - Slice 0 leads fetch/mode/bounds context for the single fused thread:
//        * Native RVA23 (`s0_mode_key_i == 8'd0`): bypasses `1+1` (`W2 Pod`) or
//          `2+2` (`W4 Pod`) native instructions/cycle at 0-cycle latency.
//        * Hardware Wasm (`s0_mode_key_i != 8'd0`): Slice 0 decodes/caches the
//          leading Wasm group (Group 0) and Slice 1 decodes/caches the trailing
//          Wasm group (Group 1) in parallel; Group 0's computed stack-depth delta
//          (`fused_sp_delta_o` / `fused_s1_sp_base_o`) and Slice 0's 66-bit
//          linear-memory bounds context (`fused_linmem_*_o`) govern both groups
//          across Slice 0's balanced 2-level prefix `Stack-RAT` emitter so
//          Slice 0 + Slice 1 emit `2` (`W2 Pod`) or `4` (`W4 Pod`) native RVA23
//          uops/cycle in parallel (`II = 1.00` on warm `DµC` hits).
//
//   3. CLEAN `SPLIT <-> FUSE` QUIESCE HANDSHAKE (`POD_QUIESCE_FUS`/`POD_QUIESCE_SPL`):
//      - Every mode transition halts fetch/native admission, asserts at least one
//        full cycle of `pod_quiesce_flush` across both slices (flushing `ParseVM`,
//        `BBUF`, decouple queues, emitter Stage-1, rolling back speculative
//        `Stack-RAT` & `C-Stack` state, and flash-invalidating both `DµC`s), and
//        waits until both slices report `!macro_inflight` before entering the
//        target mode. No stale foreign-ISA mapping can survive a mode switch.
//
// =============================================================================
// UW-Madison ECE 551 / ECE 552 Pedagogical Design Notes (Mandatory)
// =============================================================================
//   * ECE 552 (Microarchitecture — Why Symmetric `1+1`/`2+2` Stack-Delta Fusion
//     Beats Wide Monolithic Duplication):
//       A naive dual-mode frontend either (a) stamps down two monolithic 4-wide
//       sequential decoders + 256-entry `DµC`s (burning >2x area & leakage while
//       leaving half the decoder lanes idle in Split Mode), or (b) builds a third
//       standalone wide emitter solely for Fused Mode (duplicating template SRAMs
//       and `Stack-RAT` register files). Instead, each symmetric slice builds only
//       a narrow `SLICE_EMIT_W` (`1`- or `2`-wide) `64`-entry `DµC` + `ParseVM`.
//       In Fused Mode, both slices decode Group 0 (`PC_0`) and Group 1 (`PC_1`)
//       concurrently and merge at the registered `fe_emit_*_q` decouple boundary
//       into Slice 0's balanced 2-level stack-delta prefix sum (`p_pref_d_c`).
//       That single prefix pass forwards Group 0's exact `sp_delta` into Group 1,
//       enables cross-slice stack-folding (`push_local`/`push_imm` on Slice 0
//       folded directly into `alu`/`pop_local` on Slice 1), and applies Slice 0's
//       66-bit bounds check across all `2*SLICE_EMIT_W` lanes simultaneously.
//   * ECE 551 (RTL Synthesis — Zero Cross-Slice Timing Loops & Dead-Bank Pruning):
//       Every wire crossing between `u_slice0` and `u_slice1` sits strictly on a
//       registered FF-to-FF boundary:
//         1) `u_slice1.fe_emit_*_q` (FF) -> 2:1 mux -> `u_slice0.i_emit` Stage-0
//            1RW template SRAM address/payload FFs (`ff_tpl_sram`/`ff_s1_payload`).
//         2) `u_slice0.i_emit.s1_valid_q` (FF) -> `pod_emit_in_ready_o` ->
//            `u_slice1` decouple-queue next-state FFs (`ff_fe_stream`).
//       Because `in_ready_o` inside `mosaic_chimera_emitter` NEVER depends on
//       `in_valid_i`, the cross-slice handshake is provably acyclic (`LTP = 0`)
//       with zero added pipeline stages on the common path. Furthermore, setting
//       `POD_HOST_EN = 1'b0` on `u_slice1` hardwires its upper emitter lanes to
//       constant `0`, allowing Yosys constant propagation to prune dead template
//       SRAM banks and decode cones automatically (`3` total template banks for
//       `W2 Pod`, `6` for `W4 Pod` instead of `8`/`12`).
//
// Strictly R01-compliant: ZERO hardcoded external ISA opcodes anywhere in RTL.
// Active negative-control mutant (none defined in shipping build):
//   - MOSAIC_CHIMERA_POD_MUTANT_CROSS_BLEED

`resetall
`default_nettype none
`include "mosaic_pkg.sv"

module mosaic_chimera_pod_fe #(
    parameter int unsigned SLICE_EMIT_W    = 2,   // 1 = W2 Pod (1+1<->2W), 2 = W4 Pod (2+2<->4W)
    parameter int unsigned CBC_ENTRIES     = 64,  // Compact per-slice Chimera-DuC entries
    parameter int unsigned CBC_WAYS        = 2,
    parameter int unsigned LUT_ENTRIES     = 256,
    parameter int unsigned CAM_ENTRIES     = 32,
    parameter int unsigned PROG_ENTRIES    = 256,
    parameter int unsigned PARSE_MAX_STEPS = 128,
    parameter int unsigned TPL_DEPTH       = 256,
    parameter int unsigned STACK_DEPTH     = 16,
    parameter int unsigned LOCAL_DEPTH     = 16,
    parameter int unsigned CKPT_N          = 4,
    parameter int unsigned CSTACK_DEPTH    = 32,
    localparam int unsigned POD_EMIT_W     = 2 * SLICE_EMIT_W,
    localparam int unsigned SP_W           = $clog2(STACK_DEPTH + 1),
    localparam int unsigned CKPT_W         = (CKPT_N <= 1) ? 1 : $clog2(CKPT_N),
    localparam int unsigned CSTACK_SP_W    = $clog2(CSTACK_DEPTH + 1)
) (
    input  logic                                clk_i,
    input  logic                                rst_n_i,

    // Pod Split/Merge Mode Control & Shared Hardware Capabilities
    input  logic                                fused_active_i,
    input  logic                                fused_pair_mode_i,
    input  logic [31:0]                         hw_caps_i,

    // Pod-level mode, quiesce, stack-delta & bounds observability
    output logic [1:0]                          pod_state_o,
    output logic                                pod_fused_o,
    output logic                                pod_quiescing_o,
    output logic                                pod_macro_inflight_o,
    output logic                                pod_ztso_en_o,
    output logic [POD_EMIT_W-1:0]               pod_native_out_valid_o,
    output logic [POD_EMIT_W-1:0]               pod_emit_valid_o,
    output logic [SP_W-1:0]                     fused_sp_delta_o,
    output logic [SP_W-1:0]                     fused_s1_sp_base_o,
    output logic                                fused_linmem_en_o,
    output logic [63:0]                         fused_linmem_base_o,
    output logic [63:0]                         fused_linmem_limit_o,

    // =========================================================================
    // Slice 0 Interface (Independent in Split; Lead / Group-0 in Fused)
    // =========================================================================
    input  logic [7:0]                          s0_mode_key_i,
    input  logic                                s0_flush_i,
    input  logic                                s0_out_ready_i,

    input  logic [SLICE_EMIT_W-1:0]             s0_native_valid_i,
    output logic                                s0_native_ready_o,
    input  logic [SLICE_EMIT_W*64-1:0]          s0_native_pc_i,
    input  logic [SLICE_EMIT_W*32-1:0]          s0_native_insn_i,
    output logic [SLICE_EMIT_W-1:0]             s0_native_out_valid_o,
    output logic [SLICE_EMIT_W*64-1:0]          s0_native_out_pc_o,
    output logic [SLICE_EMIT_W*32-1:0]          s0_native_out_insn_o,

    input  logic                                s0_cfg_valid_i,
    output logic                                s0_cfg_ready_o,
    input  logic [2:0]                          s0_cfg_op_i,
    input  logic [9:0]                          s0_cfg_idx_i,
    input  logic [2:0]                          s0_cfg_subword_i,
    input  logic [63:0]                         s0_cfg_data_i,
    output logic                                s0_cfg_reject_o,

    input  logic                                s0_xcmd_valid_i,
    output logic                                s0_xcmd_ready_o,
    input  logic [2:0]                          s0_xcmd_op_i,
    input  logic [63:0]                         s0_xcmd_arg_i,
    output logic                                s0_xcmd_ok_o,
    output logic                                s0_xcmd_reject_o,
    output logic [7:0]                          s0_xcmd_fault_code_o,

    input  logic                                s0_linmem_cfg_we_i,
    input  logic                                s0_linmem_cfg_en_i,
    input  logic [63:0]                         s0_linmem_base_i,
    input  logic [63:0]                         s0_linmem_limit_i,

    input  logic                                s0_fence_i_i,
    input  logic                                s0_coh_inv_valid_i,
    input  logic [63:0]                         s0_coh_inv_addr_i,

    input  logic                                s0_ckpt_save_i,
    input  logic [CKPT_W-1:0]                   s0_ckpt_save_id_i,
    input  logic                                s0_arch_commit_i,
    input  logic                                s0_rollback_valid_i,
    input  logic                                s0_rollback_to_arch_i,
    input  logic [CKPT_W-1:0]                   s0_rollback_ckpt_id_i,

    input  logic                                s0_fetch_valid_i,
    output logic                                s0_fetch_ready_o,
    input  logic [63:0]                         s0_fetch_pc_i,
    input  logic [127:0]                        s0_fetch_bytes_i,
    input  logic [4:0]                          s0_fetch_valid_bytes_i,
    input  logic [15:0]                         s0_fetch_asid_i,
    input  logic [43:0]                         s0_fetch_phys_page_i,
    input  logic [15:0]                         s0_fetch_code_gen_i,
    input  logic                                s0_fetch_exec_perm_ok_i,
    input  logic                                s0_fetch_bundle_flush_i,
    input  logic [63:0]                         s0_fetch_linmem_addr_i,
    output logic                                s0_fetch_consumed_valid_o,
    output logic [4:0]                          s0_fetch_consumed_bytes_o,
    output logic [2:0]                          s0_fetch_consumed_ops_o,
    output logic                                s0_fetch_duc_hit_o,

    input  logic                                s0_cstack_cmd_valid_i,
    input  logic [2:0]                          s0_cstack_cmd_op_i,
    input  logic [4:0]                          s0_cstack_cmd_depth_i,
    input  logic                                s0_cstack_cmd_cond_i,
    input  logic                                s0_cstack_cmd_taken_i,
    input  logic [1:0]                          s0_cstack_cmd_arity_i,
    input  logic [63:0]                         s0_cstack_cmd_cont_pc_i,
    input  logic [63:0]                         s0_cstack_cmd_end_pc_i,

    output logic [SLICE_EMIT_W-1:0]             s0_emit_valid_o,
    output logic [SLICE_EMIT_W*3-1:0]           s0_emit_class_o,
    output logic [SLICE_EMIT_W*2-1:0]           s0_emit_domain_o,
    output logic [SLICE_EMIT_W*6-1:0]           s0_emit_rd_o,
    output logic [SLICE_EMIT_W*6-1:0]           s0_emit_rs1_o,
    output logic [SLICE_EMIT_W*6-1:0]           s0_emit_rs2_o,
    output logic [SLICE_EMIT_W*6-1:0]           s0_emit_rs3_o,
    output logic [SLICE_EMIT_W*64-1:0]          s0_emit_imm_o,
    output logic [SLICE_EMIT_W*64-1:0]          s0_emit_pc_o,
    output logic [SLICE_EMIT_W*6-1:0]           s0_emit_op_o,
    output logic [SLICE_EMIT_W*3-1:0]           s0_emit_mem_size_o,
    output logic [SLICE_EMIT_W-1:0]             s0_emit_use_imm_o,
    output logic [SLICE_EMIT_W-1:0]             s0_emit_is_amo_o,
    output logic [SLICE_EMIT_W-1:0]             s0_emit_amo_aq_o,
    output logic [SLICE_EMIT_W-1:0]             s0_emit_amo_rl_o,
    output logic [SLICE_EMIT_W-1:0]             s0_emit_ztso_o,
    output logic [SLICE_EMIT_W-1:0]             s0_emit_is_mmio_o,
    output logic [SLICE_EMIT_W-1:0]             s0_emit_is_linmem_o,
    output logic [SLICE_EMIT_W-1:0]             s0_emit_bounds_ok_o,
    output logic [SLICE_EMIT_W-1:0]             s0_emit_is_ext_alu_o,
    output logic [SLICE_EMIT_W-1:0]             s0_emit_wr_aux6_o,
    output logic [SLICE_EMIT_W-1:0]             s0_emit_rd_aux6_o,
    output logic [SLICE_EMIT_W-1:0]             s0_emit_op_flag0_o,
    output logic [SLICE_EMIT_W-1:0]             s0_emit_op_flag1_o,
    output logic [SLICE_EMIT_W*3-1:0]           s0_emit_aux_ctrl_o,
    output logic [SLICE_EMIT_W-1:0]             s0_emit_macro_first_o,
    output logic [SLICE_EMIT_W-1:0]             s0_emit_macro_last_o,
    output logic [SLICE_EMIT_W-1:0]             s0_emit_store_auth_o,

    output logic                                s0_cstack_br_valid_o,
    output logic [63:0]                         s0_cstack_br_target_o,
    output logic [4:0]                          s0_cstack_br_saved_sp_o,
    output logic [1:0]                          s0_cstack_br_kind_o,
    output logic [1:0]                          s0_cstack_br_arity_o,
    output logic [CSTACK_SP_W-1:0]              s0_cstack_sp_o,
    output logic [CSTACK_SP_W-1:0]              s0_cstack_arch_sp_o,
    output logic [CKPT_N-1:0]                   s0_cstack_ckpt_valid_o,
    output logic                                s0_cstack_trap_o,
    output logic [7:0]                          s0_cstack_trap_code_o,

    output logic                                s0_native_bypass_o,
    output logic [2:0]                          s0_pack_state_o,
    output logic [2:0]                          s0_staged_state_o,
    output logic                                s0_active_valid_o,
    output logic [31:0]                         s0_active_pack_hash_o,
    output logic [7:0]                          s0_decode_epoch_o,
    output logic                                s0_chimera_entered_o,
    output logic                                s0_freeze_admission_o,
    output logic                                s0_pack_req_ztso_o,
    output logic                                s0_ztso_en_o,
    output logic                                s0_macro_inflight_o,
    output logic                                s0_macro_open_o,
    output logic                                s0_oob_trap_o,
    output logic                                s0_trap_valid_o,
    output logic [7:0]                          s0_trap_code_o,
    output logic [63:0]                         s0_trap_pc_o,
    output logic [63:0]                         s0_trap_tval_o,
    output logic [SP_W-1:0]                     s0_sp_depth_o,
    output logic [SP_W-1:0]                     s0_arch_sp_depth_o,
    output logic [5:0]                          s0_tos_reg_o,
    output logic [CKPT_N-1:0]                   s0_ckpt_valid_o,
    output logic                                s0_linmem_en_o,
    output logic [63:0]                         s0_linmem_base_o,
    output logic [63:0]                         s0_linmem_limit_o,

    output logic [31:0]                         s0_o_duc_hit_ctr_o,
    output logic [31:0]                         s0_o_duc_miss_ctr_o,
    output logic [31:0]                         s0_o_guest_op_ctr_o,
    output logic [31:0]                         s0_o_emit_uop_ctr_o,
    output logic [31:0]                         s0_o_fold_ctr_o,
    output logic [31:0]                         s0_o_oob_trap_ctr_o,
    output logic [31:0]                         s0_o_rollback_ctr_o,
    output logic [31:0]                         s0_o_superblock_ctr_o,

    // =========================================================================
    // Slice 1 Interface (Independent Micro-Container in Split; Group-1 in Fused)
    // =========================================================================
    input  logic [7:0]                          s1_mode_key_i,
    input  logic                                s1_flush_i,
    input  logic                                s1_out_ready_i,

    input  logic [SLICE_EMIT_W-1:0]             s1_native_valid_i,
    output logic                                s1_native_ready_o,
    input  logic [SLICE_EMIT_W*64-1:0]          s1_native_pc_i,
    input  logic [SLICE_EMIT_W*32-1:0]          s1_native_insn_i,
    output logic [SLICE_EMIT_W-1:0]             s1_native_out_valid_o,
    output logic [SLICE_EMIT_W*64-1:0]          s1_native_out_pc_o,
    output logic [SLICE_EMIT_W*32-1:0]          s1_native_out_insn_o,

    input  logic                                s1_cfg_valid_i,
    output logic                                s1_cfg_ready_o,
    input  logic [2:0]                          s1_cfg_op_i,
    input  logic [9:0]                          s1_cfg_idx_i,
    input  logic [2:0]                          s1_cfg_subword_i,
    input  logic [63:0]                         s1_cfg_data_i,
    output logic                                s1_cfg_reject_o,

    input  logic                                s1_xcmd_valid_i,
    output logic                                s1_xcmd_ready_o,
    input  logic [2:0]                          s1_xcmd_op_i,
    input  logic [63:0]                         s1_xcmd_arg_i,
    output logic                                s1_xcmd_ok_o,
    output logic                                s1_xcmd_reject_o,
    output logic [7:0]                          s1_xcmd_fault_code_o,

    input  logic                                s1_linmem_cfg_we_i,
    input  logic                                s1_linmem_cfg_en_i,
    input  logic [63:0]                         s1_linmem_base_i,
    input  logic [63:0]                         s1_linmem_limit_i,

    input  logic                                s1_fence_i_i,
    input  logic                                s1_coh_inv_valid_i,
    input  logic [63:0]                         s1_coh_inv_addr_i,

    input  logic                                s1_ckpt_save_i,
    input  logic [CKPT_W-1:0]                   s1_ckpt_save_id_i,
    input  logic                                s1_arch_commit_i,
    input  logic                                s1_rollback_valid_i,
    input  logic                                s1_rollback_to_arch_i,
    input  logic [CKPT_W-1:0]                   s1_rollback_ckpt_id_i,

    input  logic                                s1_fetch_valid_i,
    output logic                                s1_fetch_ready_o,
    input  logic [63:0]                         s1_fetch_pc_i,
    input  logic [127:0]                        s1_fetch_bytes_i,
    input  logic [4:0]                          s1_fetch_valid_bytes_i,
    input  logic [15:0]                         s1_fetch_asid_i,
    input  logic [43:0]                         s1_fetch_phys_page_i,
    input  logic [15:0]                         s1_fetch_code_gen_i,
    input  logic                                s1_fetch_exec_perm_ok_i,
    input  logic                                s1_fetch_bundle_flush_i,
    input  logic [63:0]                         s1_fetch_linmem_addr_i,
    output logic                                s1_fetch_consumed_valid_o,
    output logic [4:0]                          s1_fetch_consumed_bytes_o,
    output logic [2:0]                          s1_fetch_consumed_ops_o,
    output logic                                s1_fetch_duc_hit_o,

    input  logic                                s1_cstack_cmd_valid_i,
    input  logic [2:0]                          s1_cstack_cmd_op_i,
    input  logic [4:0]                          s1_cstack_cmd_depth_i,
    input  logic                                s1_cstack_cmd_cond_i,
    input  logic                                s1_cstack_cmd_taken_i,
    input  logic [1:0]                          s1_cstack_cmd_arity_i,
    input  logic [63:0]                         s1_cstack_cmd_cont_pc_i,
    input  logic [63:0]                         s1_cstack_cmd_end_pc_i,

    output logic [SLICE_EMIT_W-1:0]             s1_emit_valid_o,
    output logic [SLICE_EMIT_W*3-1:0]           s1_emit_class_o,
    output logic [SLICE_EMIT_W*2-1:0]           s1_emit_domain_o,
    output logic [SLICE_EMIT_W*6-1:0]           s1_emit_rd_o,
    output logic [SLICE_EMIT_W*6-1:0]           s1_emit_rs1_o,
    output logic [SLICE_EMIT_W*6-1:0]           s1_emit_rs2_o,
    output logic [SLICE_EMIT_W*6-1:0]           s1_emit_rs3_o,
    output logic [SLICE_EMIT_W*64-1:0]          s1_emit_imm_o,
    output logic [SLICE_EMIT_W*64-1:0]          s1_emit_pc_o,
    output logic [SLICE_EMIT_W*6-1:0]           s1_emit_op_o,
    output logic [SLICE_EMIT_W*3-1:0]           s1_emit_mem_size_o,
    output logic [SLICE_EMIT_W-1:0]             s1_emit_use_imm_o,
    output logic [SLICE_EMIT_W-1:0]             s1_emit_is_amo_o,
    output logic [SLICE_EMIT_W-1:0]             s1_emit_amo_aq_o,
    output logic [SLICE_EMIT_W-1:0]             s1_emit_amo_rl_o,
    output logic [SLICE_EMIT_W-1:0]             s1_emit_ztso_o,
    output logic [SLICE_EMIT_W-1:0]             s1_emit_is_mmio_o,
    output logic [SLICE_EMIT_W-1:0]             s1_emit_is_linmem_o,
    output logic [SLICE_EMIT_W-1:0]             s1_emit_bounds_ok_o,
    output logic [SLICE_EMIT_W-1:0]             s1_emit_is_ext_alu_o,
    output logic [SLICE_EMIT_W-1:0]             s1_emit_wr_aux6_o,
    output logic [SLICE_EMIT_W-1:0]             s1_emit_rd_aux6_o,
    output logic [SLICE_EMIT_W-1:0]             s1_emit_op_flag0_o,
    output logic [SLICE_EMIT_W-1:0]             s1_emit_op_flag1_o,
    output logic [SLICE_EMIT_W*3-1:0]           s1_emit_aux_ctrl_o,
    output logic [SLICE_EMIT_W-1:0]             s1_emit_macro_first_o,
    output logic [SLICE_EMIT_W-1:0]             s1_emit_macro_last_o,
    output logic [SLICE_EMIT_W-1:0]             s1_emit_store_auth_o,

    output logic                                s1_cstack_br_valid_o,
    output logic [63:0]                         s1_cstack_br_target_o,
    output logic [4:0]                          s1_cstack_br_saved_sp_o,
    output logic [1:0]                          s1_cstack_br_kind_o,
    output logic [1:0]                          s1_cstack_br_arity_o,
    output logic [CSTACK_SP_W-1:0]              s1_cstack_sp_o,
    output logic [CSTACK_SP_W-1:0]              s1_cstack_arch_sp_o,
    output logic [CKPT_N-1:0]                   s1_cstack_ckpt_valid_o,
    output logic                                s1_cstack_trap_o,
    output logic [7:0]                          s1_cstack_trap_code_o,

    output logic                                s1_native_bypass_o,
    output logic [2:0]                          s1_pack_state_o,
    output logic [2:0]                          s1_staged_state_o,
    output logic                                s1_active_valid_o,
    output logic [31:0]                         s1_active_pack_hash_o,
    output logic [7:0]                          s1_decode_epoch_o,
    output logic                                s1_chimera_entered_o,
    output logic                                s1_freeze_admission_o,
    output logic                                s1_pack_req_ztso_o,
    output logic                                s1_ztso_en_o,
    output logic                                s1_macro_inflight_o,
    output logic                                s1_macro_open_o,
    output logic                                s1_oob_trap_o,
    output logic                                s1_trap_valid_o,
    output logic [7:0]                          s1_trap_code_o,
    output logic [63:0]                         s1_trap_pc_o,
    output logic [63:0]                         s1_trap_tval_o,
    output logic [SP_W-1:0]                     s1_sp_depth_o,
    output logic [SP_W-1:0]                     s1_arch_sp_depth_o,
    output logic [5:0]                          s1_tos_reg_o,
    output logic [CKPT_N-1:0]                   s1_ckpt_valid_o,
    output logic                                s1_linmem_en_o,
    output logic [63:0]                         s1_linmem_base_o,
    output logic [63:0]                         s1_linmem_limit_o,

    output logic [31:0]                         s1_o_duc_hit_ctr_o,
    output logic [31:0]                         s1_o_duc_miss_ctr_o,
    output logic [31:0]                         s1_o_guest_op_ctr_o,
    output logic [31:0]                         s1_o_emit_uop_ctr_o,
    output logic [31:0]                         s1_o_fold_ctr_o,
    output logic [31:0]                         s1_o_oob_trap_ctr_o,
    output logic [31:0]                         s1_o_rollback_ctr_o,
    output logic [31:0]                         s1_o_superblock_ctr_o,

    // Read-only formal observability taps (zero extra logic)
    output logic                                f_pod_quiesce_flush_o,
    output logic                                f_pod_quiesce_flushed_o,
    output logic [STACK_DEPTH*6-1:0]            f_s0_stack_rat_o,
    output logic [STACK_DEPTH*6-1:0]            f_s0_arch_rat_o,
    output logic [CKPT_N*SP_W-1:0]              f_s0_emit_ckpt_sp_o,
    output logic [CKPT_N*CSTACK_SP_W-1:0]       f_s0_cstack_ckpt_sp_o,
    output logic [SLICE_EMIT_W-1:0]             f_s0_dec_valid_o,
    output logic [SLICE_EMIT_W-1:0]             f_s0_emit_s1_valid_o,
    output logic                                f_s0_ctrl_cfg_clear_all_o,
    output logic [STACK_DEPTH*6-1:0]            f_s1_stack_rat_o,
    output logic [STACK_DEPTH*6-1:0]            f_s1_arch_rat_o,
    output logic [CKPT_N*SP_W-1:0]              f_s1_emit_ckpt_sp_o,
    output logic [CKPT_N*CSTACK_SP_W-1:0]       f_s1_cstack_ckpt_sp_o,
    output logic [SLICE_EMIT_W-1:0]             f_s1_dec_valid_o,
    output logic [SLICE_EMIT_W-1:0]             f_s1_emit_s1_valid_o,
    output logic [SLICE_EMIT_W-1:0]             f_s1_emit_s1_tpl_ok_o,
    output logic [SLICE_EMIT_W*64-1:0]          f_s1_emit_s1_tpl_rdata_o,
    output logic [SLICE_EMIT_W*64-1:0]          f_s1_emit_s1_f0_o,
    output logic [SLICE_EMIT_W*64-1:0]          f_s1_emit_s1_f1_o,
    output logic                                f_s1_ctrl_cfg_clear_all_o,
    output logic                                f_s1_ctrl_linmem_guard_en_o,
    output logic                                f_s1_fe_fault_valid_o
);

    // -------------------------------------------------------------------------
    // Local Parameters & Negative-Control Mutant Guard (0 in shipping build)
    // -------------------------------------------------------------------------
    localparam logic [1:0] POD_SPLIT       = 2'd0;
    localparam logic [1:0] POD_QUIESCE_FUS = 2'd1;
    localparam logic [1:0] POD_FUSED       = 2'd2;
    localparam logic [1:0] POD_QUIESCE_SPL = 2'd3;

    localparam int unsigned TPL_IDX_W      = (TPL_DEPTH <= 1) ? 1 : $clog2(TPL_DEPTH);

`ifdef MOSAIC_CHIMERA_POD_MUTANT_CROSS_BLEED
    localparam logic MUT_CROSS_BLEED = 1'b1;
`else
    localparam logic MUT_CROSS_BLEED = 1'b0;
`endif

    // -------------------------------------------------------------------------
    // 1. Pod Split/Merge Mode FSM with Guaranteed 1+ Cycle Quiesce & Flush
    // -------------------------------------------------------------------------
    logic [1:0] pod_state_q;
    logic       quiesce_flushed_q;

    logic       pod_is_split_c;
    logic       pod_is_fused_c;
    logic       pod_is_quiesce_c;
    logic       fused_guest_en_c;
    logic       fused_guest_mismatch_c;
    logic       fused_out_ready_c;

    // Slice internal wires declared ahead of FSM for clean dependency visibility
    logic       s0_macro_inflight_w;
    logic       s1_macro_inflight_w;

    assign pod_is_split_c         = (pod_state_q == POD_SPLIT);
    assign pod_is_fused_c         = (pod_state_q == POD_FUSED);
    assign pod_is_quiesce_c       = (pod_state_q == POD_QUIESCE_FUS) || (pod_state_q == POD_QUIESCE_SPL);
    // ARCH-P1-06 & ARCH-P2-06: Require matching mode_key AND matching active pack_hash
    // across both slices before enabling fused guest execution (fail-closed on mismatch!)
    assign fused_guest_en_c       = pod_is_fused_c &&
                                    (s0_mode_key_i != 8'd0) &&
                                    (s0_mode_key_i == s1_mode_key_i) &&
                                    (s0_active_pack_hash_o == s1_active_pack_hash_o);
    assign fused_guest_mismatch_c = pod_is_fused_c && (s0_mode_key_i != 8'd0) && !fused_guest_en_c;
    assign fused_out_ready_c      = s0_out_ready_i && s1_out_ready_i;

    always_ff @(posedge clk_i) begin : ff_pod_mode_fsm
        if (!rst_n_i) begin
            pod_state_q       <= POD_SPLIT;
            quiesce_flushed_q <= 1'b0;
        end else begin
            case (pod_state_q)
                POD_SPLIT: begin
                    quiesce_flushed_q <= 1'b0;
                    if (fused_active_i) begin
                        pod_state_q <= POD_QUIESCE_FUS;
                    end
                end

                POD_QUIESCE_FUS: begin
                    quiesce_flushed_q <= 1'b1;
                    if (quiesce_flushed_q && !s0_macro_inflight_w && !s1_macro_inflight_w) begin
                        quiesce_flushed_q <= 1'b0;
                        pod_state_q       <= fused_active_i ? POD_FUSED : POD_SPLIT;
                    end
                end

                POD_FUSED: begin
                    quiesce_flushed_q <= 1'b0;
                    if (!fused_active_i) begin
                        pod_state_q <= POD_QUIESCE_SPL;
                    end
                end

                POD_QUIESCE_SPL: begin
                    quiesce_flushed_q <= 1'b1;
                    if (quiesce_flushed_q && !s0_macro_inflight_w && !s1_macro_inflight_w) begin
                        quiesce_flushed_q <= 1'b0;
                        pod_state_q       <= fused_active_i ? POD_FUSED : POD_SPLIT;
                    end
                end

                default: begin
                    pod_state_q       <= POD_SPLIT;
                    quiesce_flushed_q <= 1'b0;
                end
            endcase
        end
    end

    // -------------------------------------------------------------------------
    // 2. Slice 0 & Slice 1 Interconnect Wires (Zero Cross-Slice Loops!)
    // -------------------------------------------------------------------------
    // Slice 0 raw outputs
    logic                               s0_native_ready_w;
    logic [SLICE_EMIT_W-1:0]            s0_native_out_valid_w;
    logic [SLICE_EMIT_W*64-1:0]         s0_native_out_pc_w;
    logic [SLICE_EMIT_W*32-1:0]         s0_native_out_insn_w;
    logic [SLICE_EMIT_W-1:0]            s0_emit_valid_w;
    logic [SLICE_EMIT_W-1:0]            s0_hi_emit_valid_w;
    logic [SLICE_EMIT_W*3-1:0]          s0_hi_emit_class_w;
    logic [SLICE_EMIT_W*2-1:0]          s0_hi_emit_domain_w;
    logic [SLICE_EMIT_W*6-1:0]          s0_hi_emit_rd_w;
    logic [SLICE_EMIT_W*6-1:0]          s0_hi_emit_rs1_w;
    logic [SLICE_EMIT_W*6-1:0]          s0_hi_emit_rs2_w;
    logic [SLICE_EMIT_W*6-1:0]          s0_hi_emit_rs3_w;
    logic [SLICE_EMIT_W*64-1:0]         s0_hi_emit_imm_w;
    logic [SLICE_EMIT_W*64-1:0]         s0_hi_emit_pc_w;
    logic [SLICE_EMIT_W*6-1:0]          s0_hi_emit_op_w;
    logic [SLICE_EMIT_W*3-1:0]          s0_hi_emit_mem_size_w;
    logic [SLICE_EMIT_W-1:0]            s0_hi_emit_use_imm_w;
    logic [SLICE_EMIT_W-1:0]            s0_hi_emit_is_amo_w;
    logic [SLICE_EMIT_W-1:0]            s0_hi_emit_amo_aq_w;
    logic [SLICE_EMIT_W-1:0]            s0_hi_emit_amo_rl_w;
    logic [SLICE_EMIT_W-1:0]            s0_hi_emit_ztso_w;
    logic [SLICE_EMIT_W-1:0]            s0_hi_emit_is_mmio_w;
    logic [SLICE_EMIT_W-1:0]            s0_hi_emit_is_linmem_w;
    logic [SLICE_EMIT_W-1:0]            s0_hi_emit_bounds_ok_w;
    logic [SLICE_EMIT_W-1:0]            s0_hi_emit_is_ext_alu_w;
    logic [SLICE_EMIT_W-1:0]            s0_hi_emit_wr_aux6_w;
    logic [SLICE_EMIT_W-1:0]            s0_hi_emit_rd_aux6_w;
    logic [SLICE_EMIT_W-1:0]            s0_hi_emit_op_flag0_w;
    logic [SLICE_EMIT_W-1:0]            s0_hi_emit_op_flag1_w;
    logic [SLICE_EMIT_W*3-1:0]          s0_hi_emit_aux_ctrl_w;
    logic [SLICE_EMIT_W-1:0]            s0_hi_emit_macro_first_w;
    logic [SLICE_EMIT_W-1:0]            s0_hi_emit_macro_last_w;
    logic [SLICE_EMIT_W-1:0]            s0_hi_emit_store_auth_w;

    logic [SP_W-1:0]                    s0_sp_delta_w;
    logic [SLICE_EMIT_W-1:0]            s0_dec_valid_w;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [SLICE_EMIT_W*TPL_IDX_W-1:0]  s0_dec_tpl_unused_w;
    logic [SLICE_EMIT_W*64-1:0]         s0_dec_pc_unused_w;
    logic [SLICE_EMIT_W*5-1:0]          s0_dec_len_unused_w;
    logic [SLICE_EMIT_W*64-1:0]         s0_dec_f0_unused_w;
    logic [SLICE_EMIT_W*64-1:0]         s0_dec_f1_unused_w;
    logic                               s0_pre_emit_busy_unused_w;
    logic [31:0]                        s0_duc_inv_unused_w;
    logic [31:0]                        s0_parse_cam_unused_w;
    logic [31:0]                        s0_parse_vm_unused_w;
    logic [31:0]                        s0_parse_rej_unused_w;
    logic [31:0]                        s0_cs_push_unused_w;
    logic [31:0]                        s0_cs_pop_unused_w;
    logic [31:0]                        s0_cs_rb_unused_w;
    logic [SLICE_EMIT_W-1:0]            s0_f_s1_ok_unused_w;
    logic [SLICE_EMIT_W*64-1:0]         s0_f_s1_tpl_unused_w;
    logic [SLICE_EMIT_W*64-1:0]         s0_f_s1_f0_unused_w;
    logic [SLICE_EMIT_W*64-1:0]         s0_f_s1_f1_unused_w;
    logic                               s0_f_linmem_en_unused_w;
    logic                               s0_f_fe_fault_unused_w;
    /* verilator lint_on UNUSEDSIGNAL */
    logic                               s0_emit_in_ready_w;
    logic                               s0_ztso_en_w;
    logic                               s0_oob_trap_w;
    logic                               s0_trap_valid_w;
    logic [7:0]                         s0_trap_code_w;
    logic [63:0]                        s0_trap_pc_w;
    logic [63:0]                        s0_trap_tval_w;
    logic [SP_W-1:0]                    s0_sp_depth_w;
    logic                               s0_linmem_en_w;
    logic [63:0]                        s0_linmem_base_w;
    logic [63:0]                        s0_linmem_limit_w;

    // Slice 1 raw outputs
    logic [SLICE_EMIT_W-1:0]            s1_emit_valid_w;
    logic [SLICE_EMIT_W*3-1:0]          s1_emit_class_w;
    logic [SLICE_EMIT_W*2-1:0]          s1_emit_domain_w;
    logic [SLICE_EMIT_W*6-1:0]          s1_emit_rd_w;
    logic [SLICE_EMIT_W*6-1:0]          s1_emit_rs1_w;
    logic [SLICE_EMIT_W*6-1:0]          s1_emit_rs2_w;
    logic [SLICE_EMIT_W*6-1:0]          s1_emit_rs3_w;
    logic [SLICE_EMIT_W*64-1:0]         s1_emit_imm_w;
    logic [SLICE_EMIT_W*64-1:0]         s1_emit_pc_w;
    logic [SLICE_EMIT_W*6-1:0]          s1_emit_op_w;
    logic [SLICE_EMIT_W*3-1:0]          s1_emit_mem_size_w;
    logic [SLICE_EMIT_W-1:0]            s1_emit_use_imm_w;
    logic [SLICE_EMIT_W-1:0]            s1_emit_is_amo_w;
    logic [SLICE_EMIT_W-1:0]            s1_emit_amo_aq_w;
    logic [SLICE_EMIT_W-1:0]            s1_emit_amo_rl_w;
    logic [SLICE_EMIT_W-1:0]            s1_emit_ztso_w;
    logic [SLICE_EMIT_W-1:0]            s1_emit_is_mmio_w;
    logic [SLICE_EMIT_W-1:0]            s1_emit_is_linmem_w;
    logic [SLICE_EMIT_W-1:0]            s1_emit_bounds_ok_w;
    logic [SLICE_EMIT_W-1:0]            s1_emit_is_ext_alu_w;
    logic [SLICE_EMIT_W-1:0]            s1_emit_wr_aux6_w;
    logic [SLICE_EMIT_W-1:0]            s1_emit_rd_aux6_w;
    logic [SLICE_EMIT_W-1:0]            s1_emit_op_flag0_w;
    logic [SLICE_EMIT_W-1:0]            s1_emit_op_flag1_w;
    logic [SLICE_EMIT_W*3-1:0]          s1_emit_aux_ctrl_w;
    logic [SLICE_EMIT_W-1:0]            s1_emit_macro_first_w;
    logic [SLICE_EMIT_W-1:0]            s1_emit_macro_last_w;
    logic [SLICE_EMIT_W-1:0]            s1_emit_store_auth_w;

    logic [SLICE_EMIT_W-1:0]            s1_dec_valid_w;
    logic [SLICE_EMIT_W*TPL_IDX_W-1:0]  s1_dec_tpl_w;
    logic [SLICE_EMIT_W*64-1:0]         s1_dec_pc_w;
    logic [SLICE_EMIT_W*5-1:0]          s1_dec_len_w;
    logic [SLICE_EMIT_W*64-1:0]         s1_dec_f0_w;
    logic [SLICE_EMIT_W*64-1:0]         s1_dec_f1_w;
    logic                               s1_pre_emit_busy_w;
    logic                               s1_ztso_en_w;
    logic                               s1_oob_trap_w;
    logic                               s1_trap_valid_w;
    logic [7:0]                         s1_trap_code_w;
    logic [63:0]                        s1_trap_pc_w;
    logic [63:0]                        s1_trap_tval_w;
    logic                               s1_linmem_en_w;
    logic [63:0]                        s1_linmem_base_w;
    logic [63:0]                        s1_linmem_limit_w;
    logic                               s1_fe_fault_valid_w;

    /* verilator lint_off UNUSEDSIGNAL */
    logic [SP_W-1:0]                    s1_sp_delta_unused_w;
    logic                               s1_emit_in_ready_unused_w;
    logic [SLICE_EMIT_W-1:0]            s1_hi_emit_valid_unused_w;
    logic [SLICE_EMIT_W*3-1:0]          s1_hi_emit_class_unused_w;
    logic [SLICE_EMIT_W*2-1:0]          s1_hi_emit_domain_unused_w;
    logic [SLICE_EMIT_W*6-1:0]          s1_hi_emit_rd_unused_w;
    logic [SLICE_EMIT_W*6-1:0]          s1_hi_emit_rs1_unused_w;
    logic [SLICE_EMIT_W*6-1:0]          s1_hi_emit_rs2_unused_w;
    logic [SLICE_EMIT_W*6-1:0]          s1_hi_emit_rs3_unused_w;
    logic [SLICE_EMIT_W*64-1:0]         s1_hi_emit_imm_unused_w;
    logic [SLICE_EMIT_W*64-1:0]         s1_hi_emit_pc_unused_w;
    logic [SLICE_EMIT_W*6-1:0]          s1_hi_emit_op_unused_w;
    logic [SLICE_EMIT_W*3-1:0]          s1_hi_emit_mem_size_unused_w;
    logic [SLICE_EMIT_W-1:0]            s1_hi_emit_use_imm_unused_w;
    logic [SLICE_EMIT_W-1:0]            s1_hi_emit_is_amo_unused_w;
    logic [SLICE_EMIT_W-1:0]            s1_hi_emit_amo_aq_unused_w;
    logic [SLICE_EMIT_W-1:0]            s1_hi_emit_amo_rl_unused_w;
    logic [SLICE_EMIT_W-1:0]            s1_hi_emit_ztso_unused_w;
    logic [SLICE_EMIT_W-1:0]            s1_hi_emit_is_mmio_unused_w;
    logic [SLICE_EMIT_W-1:0]            s1_hi_emit_is_linmem_unused_w;
    logic [SLICE_EMIT_W-1:0]            s1_hi_emit_bounds_ok_unused_w;
    logic [SLICE_EMIT_W-1:0]            s1_hi_emit_is_ext_alu_unused_w;
    logic [SLICE_EMIT_W-1:0]            s1_hi_emit_wr_aux6_unused_w;
    logic [SLICE_EMIT_W-1:0]            s1_hi_emit_rd_aux6_unused_w;
    logic [SLICE_EMIT_W-1:0]            s1_hi_emit_op_flag0_unused_w;
    logic [SLICE_EMIT_W-1:0]            s1_hi_emit_op_flag1_unused_w;
    logic [SLICE_EMIT_W*3-1:0]          s1_hi_emit_aux_ctrl_unused_w;
    logic [SLICE_EMIT_W-1:0]            s1_hi_emit_macro_first_unused_w;
    logic [SLICE_EMIT_W-1:0]            s1_hi_emit_macro_last_unused_w;
    logic [SLICE_EMIT_W-1:0]            s1_hi_emit_store_auth_unused_w;
    logic [31:0]                        s1_duc_inv_unused_w;
    logic [31:0]                        s1_parse_cam_unused_w;
    logic [31:0]                        s1_parse_vm_unused_w;
    logic [31:0]                        s1_parse_rej_unused_w;
    logic [31:0]                        s1_cs_push_unused_w;
    logic [31:0]                        s1_cs_pop_unused_w;
    logic [31:0]                        s1_cs_rb_unused_w;
    /* verilator lint_on UNUSEDSIGNAL */

    // -------------------------------------------------------------------------
    // 3. Fused Paired-Group Synchronization (Strictly Acyclic FF -> FF!)
    //    Guarantees exact Group-0 -> Group-1 program order across Slice 0 and
    //    Slice 1 in Fused Hardware Wasm Mode, with II=1.00 on warm DuC hits.
    // -------------------------------------------------------------------------
    logic s0_has_dec_c;
    logic s1_has_dec_c;
    logic fused_s1_expected_c;
    logic fused_fire_both_c;
    logic fused_fire_solo_c;
    logic fused_host_fire_s0_c;
    logic fused_host_fire_s1_c;
    logic fused_peer_pop_rdy_c;
    logic fused_s1_fault_c;

    assign s0_has_dec_c         = |s0_dec_valid_w;
    assign s1_has_dec_c         = |s1_dec_valid_w;
    assign fused_s1_fault_c     = fused_guest_en_c && s1_fe_fault_valid_w;
    assign fused_s1_expected_c  = fused_pair_mode_i || s1_has_dec_c ||
                                  s1_pre_emit_busy_w || s1_fetch_valid_i;
    assign fused_fire_both_c    = fused_guest_en_c && !fused_s1_fault_c &&
                                  s0_emit_in_ready_w && s0_has_dec_c && s1_has_dec_c;
    assign fused_fire_solo_c    = fused_guest_en_c && !fused_s1_fault_c &&
                                  s0_emit_in_ready_w && s0_has_dec_c && !fused_s1_expected_c;
    assign fused_host_fire_s0_c = fused_fire_both_c || fused_fire_solo_c;
    assign fused_host_fire_s1_c = fused_fire_both_c;
    assign fused_peer_pop_rdy_c = fused_fire_both_c;

    // -------------------------------------------------------------------------
    // 4. Per-Slice Input Muxing (Zero Cross-Slice Paths When POD_SPLIT!)
    // -------------------------------------------------------------------------
    logic        s0_eff_out_ready_c;
    logic        s0_eff_flush_c;
    logic        s0_eff_fetch_valid_c;

    logic [7:0]  s1_eff_mode_key_c;
    logic        s1_eff_flush_c;
    logic        s1_eff_out_ready_c;
    logic        s1_eff_cfg_valid_c;
    logic [2:0]  s1_eff_cfg_op_c;
    logic [9:0]  s1_eff_cfg_idx_c;
    logic [2:0]  s1_eff_cfg_subword_c;
    logic [63:0] s1_eff_cfg_data_c;
    logic        s1_eff_xcmd_valid_c;
    logic [2:0]  s1_eff_xcmd_op_c;
    logic [63:0] s1_eff_xcmd_arg_c;
    logic        s1_eff_linmem_we_c;
    logic        s1_eff_fence_i_c;
    logic        s1_eff_coh_inv_valid_c;
    logic [63:0] s1_eff_coh_inv_addr_c;
    logic        s1_eff_ckpt_save_c;
    logic        s1_eff_arch_commit_c;
    logic        s1_eff_rollback_valid_c;
    logic        s1_eff_fetch_valid_c;
    logic [15:0] s1_eff_fetch_asid_c;
    logic [15:0] s1_eff_fetch_code_gen_c;
    logic        s1_eff_cstack_valid_c;

    assign s0_eff_out_ready_c   = pod_is_fused_c ? fused_out_ready_c : s0_out_ready_i;
    assign s0_eff_flush_c       = s0_flush_i || fused_s1_fault_c;
    assign s0_eff_fetch_valid_c = (pod_is_quiesce_c || fused_guest_mismatch_c) ? 1'b0 : s0_fetch_valid_i;

    assign s1_eff_mode_key_c       = pod_is_fused_c ? s0_mode_key_i : s1_mode_key_i;
    assign s1_eff_flush_c          = pod_is_fused_c ? (s0_flush_i || s0_rollback_valid_i) : s1_flush_i;
    assign s1_eff_out_ready_c      = pod_is_fused_c ? fused_out_ready_c : s1_out_ready_i;
    // In Fused Mode, pack cfg/xcmd from Slice 0 broadcast to both slices;
    // in Split Mode, Slice 1 receives ONLY its own private cfg/xcmd ports.
    assign s1_eff_cfg_valid_c      = pod_is_fused_c ? s0_cfg_valid_i   : s1_cfg_valid_i;
    assign s1_eff_cfg_op_c         = pod_is_fused_c ? s0_cfg_op_i      : s1_cfg_op_i;
    assign s1_eff_cfg_idx_c        = pod_is_fused_c ? s0_cfg_idx_i     : s1_cfg_idx_i;
    assign s1_eff_cfg_subword_c    = pod_is_fused_c ? s0_cfg_subword_i : s1_cfg_subword_i;
    assign s1_eff_cfg_data_c       = pod_is_fused_c ? s0_cfg_data_i    : s1_cfg_data_i;
    assign s1_eff_xcmd_valid_c     = pod_is_fused_c ? s0_xcmd_valid_i  : s1_xcmd_valid_i;
    assign s1_eff_xcmd_op_c        = pod_is_fused_c ? s0_xcmd_op_i     : s1_xcmd_op_i;
    assign s1_eff_xcmd_arg_c       = pod_is_fused_c ? s0_xcmd_arg_i    : s1_xcmd_arg_i;
    // Preserve Slice 1's isolated linmem config registers during Fused Mode
    assign s1_eff_linmem_we_c      = pod_is_split_c ? s1_linmem_cfg_we_i : 1'b0;
    assign s1_eff_fence_i_c        = pod_is_fused_c ? s0_fence_i_i       : s1_fence_i_i;
    assign s1_eff_coh_inv_valid_c  = pod_is_fused_c ? s0_coh_inv_valid_i : s1_coh_inv_valid_i;
    assign s1_eff_coh_inv_addr_c   = pod_is_fused_c ? s0_coh_inv_addr_i  : s1_coh_inv_addr_i;
    assign s1_eff_ckpt_save_c      = pod_is_split_c ? s1_ckpt_save_i     : 1'b0;
    assign s1_eff_arch_commit_c    = pod_is_split_c ? s1_arch_commit_i   : 1'b0;
    assign s1_eff_rollback_valid_c = pod_is_split_c ? s1_rollback_valid_i : 1'b0;
    assign s1_eff_fetch_valid_c    = (pod_is_quiesce_c || fused_guest_mismatch_c) ? 1'b0 : s1_fetch_valid_i;
    assign s1_eff_fetch_asid_c     = pod_is_fused_c ? s0_fetch_asid_i     : s1_fetch_asid_i;
    assign s1_eff_fetch_code_gen_c = pod_is_fused_c ? s0_fetch_code_gen_i : s1_fetch_code_gen_i;
    assign s1_eff_cstack_valid_c   = pod_is_split_c ? s1_cstack_cmd_valid_i : 1'b0;

    // Leading-group stack-depth base forwarded from Slice 0 to Slice 1 in Fused Mode
    logic [SP_W-1:0] fused_s1_sp_base_c;
    assign fused_s1_sp_base_c = fused_guest_en_c ? (s0_sp_depth_w + s0_sp_delta_w) : {SP_W{1'b0}};

    // -------------------------------------------------------------------------
    // 5. Canonical Slice 0 (`u_slice0`): Host-Capable Symmetric Slice
    // -------------------------------------------------------------------------
    mosaic_chimera_v2_fe #(
        .EMIT_W          (SLICE_EMIT_W),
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
        .CSTACK_DEPTH    (CSTACK_DEPTH),
        .POD_HOOKS_EN    (1'b1),
        .POD_HOST_EN     (1'b1),
        .POD_EMIT_INT_W  (4)
    ) u_slice0 (
        .clk_i                    (clk_i),
        .rst_n_i                  (rst_n_i),
        .mode_key_i               (s0_mode_key_i),
        .hw_caps_i                (hw_caps_i),
        .flush_i                  (s0_eff_flush_c),
        .out_ready_i              (s0_eff_out_ready_c),
        .canon_rat_en_i           (1'b0),
        .addr_mem_fuse_en_i       (1'b0),
        .cold_en_i                (1'b1),
        .native_valid_i           (s0_native_valid_i),
        .native_ready_o           (s0_native_ready_w),
        .native_pc_i              (s0_native_pc_i),
        .native_insn_i            (s0_native_insn_i),
        .native_out_valid_o       (s0_native_out_valid_w),
        .native_out_pc_o          (s0_native_out_pc_w),
        .native_out_insn_o        (s0_native_out_insn_w),
        .cfg_valid_i              (s0_cfg_valid_i),
        .cfg_ready_o              (s0_cfg_ready_o),
        .cfg_op_i                 (s0_cfg_op_i),
        .cfg_idx_i                (s0_cfg_idx_i),
        .cfg_subword_i            (s0_cfg_subword_i),
        .cfg_data_i               (s0_cfg_data_i),
        .cfg_reject_o             (s0_cfg_reject_o),
        .xcmd_valid_i             (s0_xcmd_valid_i),
        .xcmd_ready_o             (s0_xcmd_ready_o),
        .xcmd_op_i                (s0_xcmd_op_i),
        .xcmd_arg_i               (s0_xcmd_arg_i),
        .xcmd_ok_o                (s0_xcmd_ok_o),
        .xcmd_reject_o            (s0_xcmd_reject_o),
        .xcmd_fault_code_o        (s0_xcmd_fault_code_o),
        .linmem_cfg_we_i          (s0_linmem_cfg_we_i),
        .linmem_cfg_en_i          (s0_linmem_cfg_en_i),
        .linmem_base_i            (s0_linmem_base_i),
        .linmem_limit_i           (s0_linmem_limit_i),
        .fence_i_i                (s0_fence_i_i),
        .coh_inv_valid_i          (s0_coh_inv_valid_i),
        .coh_inv_addr_i           (s0_coh_inv_addr_i),
        .ckpt_save_i              (s0_ckpt_save_i),
        .ckpt_save_id_i           (s0_ckpt_save_id_i),
        .arch_commit_i            (s0_arch_commit_i),
        .rollback_valid_i         (s0_rollback_valid_i),
        .rollback_to_arch_i       (s0_rollback_to_arch_i),
        .rollback_ckpt_id_i       (s0_rollback_ckpt_id_i),
        .fetch_valid_i            (s0_eff_fetch_valid_c),
        .fetch_ready_o            (s0_fetch_ready_o),
        .fetch_pc_i               (s0_fetch_pc_i),
        .fetch_bytes_i            (s0_fetch_bytes_i),
        .fetch_valid_bytes_i      (s0_fetch_valid_bytes_i),
        .fetch_asid_i             (s0_fetch_asid_i),
        .fetch_phys_page_i        (s0_fetch_phys_page_i),
        .fetch_code_gen_i         (s0_fetch_code_gen_i),
        .fetch_exec_perm_ok_i     (s0_fetch_exec_perm_ok_i),
        .fetch_bundle_flush_i     (s0_fetch_bundle_flush_i),
        .fetch_linmem_addr_i      (s0_fetch_linmem_addr_i),
        .fetch_consumed_valid_o   (s0_fetch_consumed_valid_o),
        .fetch_consumed_bytes_o   (s0_fetch_consumed_bytes_o),
        .fetch_consumed_ops_o     (s0_fetch_consumed_ops_o),
        .fetch_duc_hit_o          (s0_fetch_duc_hit_o),
        .cstack_cmd_valid_i       (s0_cstack_cmd_valid_i),
        .cstack_cmd_op_i          (s0_cstack_cmd_op_i),
        .cstack_cmd_depth_i       (s0_cstack_cmd_depth_i),
        .cstack_cmd_cond_i        (s0_cstack_cmd_cond_i),
        .cstack_cmd_taken_i       (s0_cstack_cmd_taken_i),
        .cstack_cmd_arity_i       (s0_cstack_cmd_arity_i),
        .cstack_cmd_cont_pc_i     (s0_cstack_cmd_cont_pc_i),
        .cstack_cmd_end_pc_i      (s0_cstack_cmd_end_pc_i),
        .emit_valid_o             (s0_emit_valid_w),
        .emit_class_o             (s0_emit_class_o),
        .emit_domain_o            (s0_emit_domain_o),
        .emit_rd_o                (s0_emit_rd_o),
        .emit_rs1_o               (s0_emit_rs1_o),
        .emit_rs2_o               (s0_emit_rs2_o),
        .emit_rs3_o               (s0_emit_rs3_o),
        .emit_imm_o               (s0_emit_imm_o),
        .emit_pc_o                (s0_emit_pc_o),
        .emit_op_o                (s0_emit_op_o),
        .emit_mem_size_o          (s0_emit_mem_size_o),
        .emit_use_imm_o           (s0_emit_use_imm_o),
        .emit_is_amo_o            (s0_emit_is_amo_o),
        .emit_amo_aq_o            (s0_emit_amo_aq_o),
        .emit_amo_rl_o            (s0_emit_amo_rl_o),
        .emit_ztso_o              (s0_emit_ztso_o),
        .emit_is_mmio_o           (s0_emit_is_mmio_o),
        .emit_is_linmem_o         (s0_emit_is_linmem_o),
        .emit_bounds_ok_o         (s0_emit_bounds_ok_o),
        .emit_is_ext_alu_o        (s0_emit_is_ext_alu_o),
        .emit_wr_aux6_o           (s0_emit_wr_aux6_o),
        .emit_rd_aux6_o           (s0_emit_rd_aux6_o),
        .emit_op_flag0_o          (s0_emit_op_flag0_o),
        .emit_op_flag1_o          (s0_emit_op_flag1_o),
        .emit_aux_ctrl_o          (s0_emit_aux_ctrl_o),
        .emit_macro_first_o       (s0_emit_macro_first_o),
        .emit_macro_last_o        (s0_emit_macro_last_o),
        .emit_store_auth_o        (s0_emit_store_auth_o),
        .cstack_br_valid_o        (s0_cstack_br_valid_o),
        .cstack_br_target_o       (s0_cstack_br_target_o),
        .cstack_br_saved_sp_o     (s0_cstack_br_saved_sp_o),
        .cstack_br_kind_o         (s0_cstack_br_kind_o),
        .cstack_br_arity_o        (s0_cstack_br_arity_o),
        .cstack_sp_o              (s0_cstack_sp_o),
        .cstack_arch_sp_o         (s0_cstack_arch_sp_o),
        .cstack_ckpt_valid_o      (s0_cstack_ckpt_valid_o),
        .cstack_trap_o            (s0_cstack_trap_o),
        .cstack_trap_code_o       (s0_cstack_trap_code_o),
        .native_bypass_o          (s0_native_bypass_o),
        .pack_state_o             (s0_pack_state_o),
        .staged_state_o           (s0_staged_state_o),
        .active_valid_o           (s0_active_valid_o),
        .active_pack_hash_o       (s0_active_pack_hash_o),
        .decode_epoch_o           (s0_decode_epoch_o),
        .chimera_entered_o        (s0_chimera_entered_o),
        .freeze_admission_o       (s0_freeze_admission_o),
        .pack_req_ztso_o          (s0_pack_req_ztso_o),
        .ztso_en_o                (s0_ztso_en_w),
        .macro_inflight_o         (s0_macro_inflight_w),
        .macro_open_o             (s0_macro_open_o),
        .oob_trap_o               (s0_oob_trap_w),
        .trap_valid_o             (s0_trap_valid_w),
        .trap_code_o              (s0_trap_code_w),
        .trap_pc_o                (s0_trap_pc_w),
        .trap_tval_o              (s0_trap_tval_w),
        .sp_depth_o               (s0_sp_depth_w),
        .arch_sp_depth_o          (s0_arch_sp_depth_o),
        .tos_reg_o                (s0_tos_reg_o),
        .ckpt_valid_o             (s0_ckpt_valid_o),
        .linmem_en_o              (s0_linmem_en_w),
        .linmem_base_o            (s0_linmem_base_w),
        .linmem_limit_o           (s0_linmem_limit_w),
        .o_duc_hit_ctr_o          (s0_o_duc_hit_ctr_o),
        .o_duc_miss_ctr_o         (s0_o_duc_miss_ctr_o),
        .o_duc_inv_ctr_o          (s0_duc_inv_unused_w),
        .o_parse_cam_hit_ctr_o    (s0_parse_cam_unused_w),
        .o_parse_vm_accept_ctr_o  (s0_parse_vm_unused_w),
        .o_parse_reject_ctr_o     (s0_parse_rej_unused_w),
        .o_guest_op_ctr_o         (s0_o_guest_op_ctr_o),
        .o_emit_uop_ctr_o         (s0_o_emit_uop_ctr_o),
        .o_fold_ctr_o             (s0_o_fold_ctr_o),
        .o_oob_trap_ctr_o         (s0_o_oob_trap_ctr_o),
        .o_rollback_ctr_o         (s0_o_rollback_ctr_o),
        .o_cstack_push_ctr_o      (s0_cs_push_unused_w),
        .o_cstack_pop_ctr_o       (s0_cs_pop_unused_w),
        .o_cstack_rb_ctr_o        (s0_cs_rb_unused_w),
        .o_superblock_ctr_o       (s0_o_superblock_ctr_o),
        .f_cstack_ckpt_sp_o       (f_s0_cstack_ckpt_sp_o),
        .f_emit_s1_valid_o        (f_s0_emit_s1_valid_o),
        .f_emit_s1_tpl_ok_o       (s0_f_s1_ok_unused_w),
        .f_emit_s1_tpl_rdata_o    (s0_f_s1_tpl_unused_w),
        .f_emit_s1_f0_o           (s0_f_s1_f0_unused_w),
        .f_emit_s1_f1_o           (s0_f_s1_f1_unused_w),
        .f_emit_stack_rat_o       (f_s0_stack_rat_o),
        .f_emit_arch_rat_o        (f_s0_arch_rat_o),
        .f_emit_ckpt_sp_o         (f_s0_emit_ckpt_sp_o),
        .f_ctrl_cfg_clear_all_o   (f_s0_ctrl_cfg_clear_all_o),
        .f_ctrl_linmem_guard_en_o (s0_f_linmem_en_unused_w),
        .f_fe_fault_valid_o       (s0_f_fe_fault_unused_w),
        .pod_quiesce_flush_i      (pod_is_quiesce_c),
        .pod_fused_host_i         (fused_guest_en_c),
        .pod_fused_peer_i         (1'b0),
        .pod_host_fire_s0_i       (fused_host_fire_s0_c),
        .pod_host_fire_s1_i       (fused_host_fire_s1_c),
        .pod_peer_pop_ready_i     (1'b0),
        .sp_base_i                ({SP_W{1'b0}}),
        .pod_peer_in_valid_i      (fused_guest_en_c ? s1_dec_valid_w : {SLICE_EMIT_W{1'b0}}),
        .pod_peer_in_tpl_id_i     (fused_guest_en_c ? s1_dec_tpl_w   : {(SLICE_EMIT_W*TPL_IDX_W){1'b0}}),
        .pod_peer_in_pc_i         (fused_guest_en_c ? s1_dec_pc_w    : {(SLICE_EMIT_W*64){1'b0}}),
        .pod_peer_in_len_i        (fused_guest_en_c ? s1_dec_len_w   : {(SLICE_EMIT_W*5){1'b0}}),
        .pod_peer_in_f0_i         (fused_guest_en_c ? s1_dec_f0_w    : {(SLICE_EMIT_W*64){1'b0}}),
        .pod_peer_in_f1_i         (fused_guest_en_c ? s1_dec_f1_w    : {(SLICE_EMIT_W*64){1'b0}}),
        .sp_delta_o               (s0_sp_delta_w),
        .pod_dec_valid_o          (s0_dec_valid_w),
        .pod_dec_tpl_id_o         (s0_dec_tpl_unused_w),
        .pod_dec_pc_o             (s0_dec_pc_unused_w),
        .pod_dec_len_o            (s0_dec_len_unused_w),
        .pod_dec_f0_o             (s0_dec_f0_unused_w),
        .pod_dec_f1_o             (s0_dec_f1_unused_w),
        .pod_pre_emit_busy_o      (s0_pre_emit_busy_unused_w),
        .pod_emit_in_ready_o      (s0_emit_in_ready_w),
        .pod_hi_emit_valid_o      (s0_hi_emit_valid_w),
        .pod_hi_emit_class_o      (s0_hi_emit_class_w),
        .pod_hi_emit_domain_o     (s0_hi_emit_domain_w),
        .pod_hi_emit_rd_o         (s0_hi_emit_rd_w),
        .pod_hi_emit_rs1_o        (s0_hi_emit_rs1_w),
        .pod_hi_emit_rs2_o        (s0_hi_emit_rs2_w),
        .pod_hi_emit_rs3_o        (s0_hi_emit_rs3_w),
        .pod_hi_emit_imm_o        (s0_hi_emit_imm_w),
        .pod_hi_emit_pc_o         (s0_hi_emit_pc_w),
        .pod_hi_emit_op_o         (s0_hi_emit_op_w),
        .pod_hi_emit_mem_size_o   (s0_hi_emit_mem_size_w),
        .pod_hi_emit_use_imm_o    (s0_hi_emit_use_imm_w),
        .pod_hi_emit_is_amo_o     (s0_hi_emit_is_amo_w),
        .pod_hi_emit_amo_aq_o     (s0_hi_emit_amo_aq_w),
        .pod_hi_emit_amo_rl_o     (s0_hi_emit_amo_rl_w),
        .pod_hi_emit_ztso_o       (s0_hi_emit_ztso_w),
        .pod_hi_emit_is_mmio_o    (s0_hi_emit_is_mmio_w),
        .pod_hi_emit_is_linmem_o  (s0_hi_emit_is_linmem_w),
        .pod_hi_emit_bounds_ok_o  (s0_hi_emit_bounds_ok_w),
        .pod_hi_emit_is_ext_alu_o (s0_hi_emit_is_ext_alu_w),
        .pod_hi_emit_wr_aux6_o    (s0_hi_emit_wr_aux6_w),
        .pod_hi_emit_rd_aux6_o    (s0_hi_emit_rd_aux6_w),
        .pod_hi_emit_op_flag0_o   (s0_hi_emit_op_flag0_w),
        .pod_hi_emit_op_flag1_o   (s0_hi_emit_op_flag1_w),
        .pod_hi_emit_aux_ctrl_o   (s0_hi_emit_aux_ctrl_w),
        .pod_hi_emit_macro_first_o(s0_hi_emit_macro_first_w),
        .pod_hi_emit_macro_last_o (s0_hi_emit_macro_last_w),
        .pod_hi_emit_store_auth_o (s0_hi_emit_store_auth_w)
    );

    // -------------------------------------------------------------------------
    // 6. Canonical Slice 1 (`u_slice1`): Isolated Micro-Container / Fused Peer
    // -------------------------------------------------------------------------
    mosaic_chimera_v2_fe #(
        .EMIT_W          (SLICE_EMIT_W),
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
        .CSTACK_DEPTH    (CSTACK_DEPTH),
        .POD_HOOKS_EN    (1'b1),
        .POD_HOST_EN     (1'b0),
        .POD_EMIT_INT_W  (4)
    ) u_slice1 (
        .clk_i                    (clk_i),
        .rst_n_i                  (rst_n_i),
        .mode_key_i               (s1_eff_mode_key_c),
        .hw_caps_i                (hw_caps_i),
        .flush_i                  (s1_eff_flush_c),
        .out_ready_i              (s1_eff_out_ready_c),
        .canon_rat_en_i           (1'b0),
        .addr_mem_fuse_en_i       (1'b0),
        .cold_en_i                (1'b1),
        .native_valid_i           (s1_native_valid_i),
        .native_ready_o           (s1_native_ready_o),
        .native_pc_i              (s1_native_pc_i),
        .native_insn_i            (s1_native_insn_i),
        .native_out_valid_o       (s1_native_out_valid_o),
        .native_out_pc_o          (s1_native_out_pc_o),
        .native_out_insn_o        (s1_native_out_insn_o),
        .cfg_valid_i              (s1_eff_cfg_valid_c),
        .cfg_ready_o              (s1_cfg_ready_o),
        .cfg_op_i                 (s1_eff_cfg_op_c),
        .cfg_idx_i                (s1_eff_cfg_idx_c),
        .cfg_subword_i            (s1_eff_cfg_subword_c),
        .cfg_data_i               (s1_eff_cfg_data_c),
        .cfg_reject_o             (s1_cfg_reject_o),
        .xcmd_valid_i             (s1_eff_xcmd_valid_c),
        .xcmd_ready_o             (s1_xcmd_ready_o),
        .xcmd_op_i                (s1_eff_xcmd_op_c),
        .xcmd_arg_i               (s1_eff_xcmd_arg_c),
        .xcmd_ok_o                (s1_xcmd_ok_o),
        .xcmd_reject_o            (s1_xcmd_reject_o),
        .xcmd_fault_code_o        (s1_xcmd_fault_code_o),
        .linmem_cfg_we_i          (s1_eff_linmem_we_c),
        .linmem_cfg_en_i          (s1_linmem_cfg_en_i),
        .linmem_base_i            (s1_linmem_base_i),
        .linmem_limit_i           (s1_linmem_limit_i),
        .fence_i_i                (s1_eff_fence_i_c),
        .coh_inv_valid_i          (s1_eff_coh_inv_valid_c),
        .coh_inv_addr_i           (s1_eff_coh_inv_addr_c),
        .ckpt_save_i              (s1_eff_ckpt_save_c),
        .ckpt_save_id_i           (s1_ckpt_save_id_i),
        .arch_commit_i            (s1_eff_arch_commit_c),
        .rollback_valid_i         (s1_eff_rollback_valid_c),
        .rollback_to_arch_i       (s1_rollback_to_arch_i),
        .rollback_ckpt_id_i       (s1_rollback_ckpt_id_i),
        .fetch_valid_i            (s1_eff_fetch_valid_c),
        .fetch_ready_o            (s1_fetch_ready_o),
        .fetch_pc_i               (s1_fetch_pc_i),
        .fetch_bytes_i            (s1_fetch_bytes_i),
        .fetch_valid_bytes_i      (s1_fetch_valid_bytes_i),
        .fetch_asid_i             (s1_eff_fetch_asid_c),
        .fetch_phys_page_i        (s1_fetch_phys_page_i),
        .fetch_code_gen_i         (s1_eff_fetch_code_gen_c),
        .fetch_exec_perm_ok_i     (s1_fetch_exec_perm_ok_i),
        .fetch_bundle_flush_i     (s1_fetch_bundle_flush_i),
        .fetch_linmem_addr_i      (s1_fetch_linmem_addr_i),
        .fetch_consumed_valid_o   (s1_fetch_consumed_valid_o),
        .fetch_consumed_bytes_o   (s1_fetch_consumed_bytes_o),
        .fetch_consumed_ops_o     (s1_fetch_consumed_ops_o),
        .fetch_duc_hit_o          (s1_fetch_duc_hit_o),
        .cstack_cmd_valid_i       (s1_eff_cstack_valid_c),
        .cstack_cmd_op_i          (s1_cstack_cmd_op_i),
        .cstack_cmd_depth_i       (s1_cstack_cmd_depth_i),
        .cstack_cmd_cond_i        (s1_cstack_cmd_cond_i),
        .cstack_cmd_taken_i       (s1_cstack_cmd_taken_i),
        .cstack_cmd_arity_i       (s1_cstack_cmd_arity_i),
        .cstack_cmd_cont_pc_i     (s1_cstack_cmd_cont_pc_i),
        .cstack_cmd_end_pc_i      (s1_cstack_cmd_end_pc_i),
        .emit_valid_o             (s1_emit_valid_w),
        .emit_class_o             (s1_emit_class_w),
        .emit_domain_o            (s1_emit_domain_w),
        .emit_rd_o                (s1_emit_rd_w),
        .emit_rs1_o               (s1_emit_rs1_w),
        .emit_rs2_o               (s1_emit_rs2_w),
        .emit_rs3_o               (s1_emit_rs3_w),
        .emit_imm_o               (s1_emit_imm_w),
        .emit_pc_o                (s1_emit_pc_w),
        .emit_op_o                (s1_emit_op_w),
        .emit_mem_size_o          (s1_emit_mem_size_w),
        .emit_use_imm_o           (s1_emit_use_imm_w),
        .emit_is_amo_o            (s1_emit_is_amo_w),
        .emit_amo_aq_o            (s1_emit_amo_aq_w),
        .emit_amo_rl_o            (s1_emit_amo_rl_w),
        .emit_ztso_o              (s1_emit_ztso_w),
        .emit_is_mmio_o           (s1_emit_is_mmio_w),
        .emit_is_linmem_o         (s1_emit_is_linmem_w),
        .emit_bounds_ok_o         (s1_emit_bounds_ok_w),
        .emit_is_ext_alu_o        (s1_emit_is_ext_alu_w),
        .emit_wr_aux6_o           (s1_emit_wr_aux6_w),
        .emit_rd_aux6_o           (s1_emit_rd_aux6_w),
        .emit_op_flag0_o          (s1_emit_op_flag0_w),
        .emit_op_flag1_o          (s1_emit_op_flag1_w),
        .emit_aux_ctrl_o          (s1_emit_aux_ctrl_w),
        .emit_macro_first_o       (s1_emit_macro_first_w),
        .emit_macro_last_o        (s1_emit_macro_last_w),
        .emit_store_auth_o        (s1_emit_store_auth_w),
        .cstack_br_valid_o        (s1_cstack_br_valid_o),
        .cstack_br_target_o       (s1_cstack_br_target_o),
        .cstack_br_saved_sp_o     (s1_cstack_br_saved_sp_o),
        .cstack_br_kind_o         (s1_cstack_br_kind_o),
        .cstack_br_arity_o        (s1_cstack_br_arity_o),
        .cstack_sp_o              (s1_cstack_sp_o),
        .cstack_arch_sp_o         (s1_cstack_arch_sp_o),
        .cstack_ckpt_valid_o      (s1_cstack_ckpt_valid_o),
        .cstack_trap_o            (s1_cstack_trap_o),
        .cstack_trap_code_o       (s1_cstack_trap_code_o),
        .native_bypass_o          (s1_native_bypass_o),
        .pack_state_o             (s1_pack_state_o),
        .staged_state_o           (s1_staged_state_o),
        .active_valid_o           (s1_active_valid_o),
        .active_pack_hash_o       (s1_active_pack_hash_o),
        .decode_epoch_o           (s1_decode_epoch_o),
        .chimera_entered_o        (s1_chimera_entered_o),
        .freeze_admission_o       (s1_freeze_admission_o),
        .pack_req_ztso_o          (s1_pack_req_ztso_o),
        .ztso_en_o                (s1_ztso_en_w),
        .macro_inflight_o         (s1_macro_inflight_w),
        .macro_open_o             (s1_macro_open_o),
        .oob_trap_o               (s1_oob_trap_w),
        .trap_valid_o             (s1_trap_valid_w),
        .trap_code_o              (s1_trap_code_w),
        .trap_pc_o                (s1_trap_pc_w),
        .trap_tval_o              (s1_trap_tval_w),
        .sp_depth_o               (s1_sp_depth_o),
        .arch_sp_depth_o          (s1_arch_sp_depth_o),
        .tos_reg_o                (s1_tos_reg_o),
        .ckpt_valid_o             (s1_ckpt_valid_o),
        .linmem_en_o              (s1_linmem_en_w),
        .linmem_base_o            (s1_linmem_base_w),
        .linmem_limit_o           (s1_linmem_limit_w),
        .o_duc_hit_ctr_o          (s1_o_duc_hit_ctr_o),
        .o_duc_miss_ctr_o         (s1_o_duc_miss_ctr_o),
        .o_duc_inv_ctr_o          (s1_duc_inv_unused_w),
        .o_parse_cam_hit_ctr_o    (s1_parse_cam_unused_w),
        .o_parse_vm_accept_ctr_o  (s1_parse_vm_unused_w),
        .o_parse_reject_ctr_o     (s1_parse_rej_unused_w),
        .o_guest_op_ctr_o         (s1_o_guest_op_ctr_o),
        .o_emit_uop_ctr_o         (s1_o_emit_uop_ctr_o),
        .o_fold_ctr_o             (s1_o_fold_ctr_o),
        .o_oob_trap_ctr_o         (s1_o_oob_trap_ctr_o),
        .o_rollback_ctr_o         (s1_o_rollback_ctr_o),
        .o_cstack_push_ctr_o      (s1_cs_push_unused_w),
        .o_cstack_pop_ctr_o       (s1_cs_pop_unused_w),
        .o_cstack_rb_ctr_o        (s1_cs_rb_unused_w),
        .o_superblock_ctr_o       (s1_o_superblock_ctr_o),
        .f_cstack_ckpt_sp_o       (f_s1_cstack_ckpt_sp_o),
        .f_emit_s1_valid_o        (f_s1_emit_s1_valid_o),
        .f_emit_s1_tpl_ok_o       (f_s1_emit_s1_tpl_ok_o),
        .f_emit_s1_tpl_rdata_o    (f_s1_emit_s1_tpl_rdata_o),
        .f_emit_s1_f0_o           (f_s1_emit_s1_f0_o),
        .f_emit_s1_f1_o           (f_s1_emit_s1_f1_o),
        .f_emit_stack_rat_o       (f_s1_stack_rat_o),
        .f_emit_arch_rat_o        (f_s1_arch_rat_o),
        .f_emit_ckpt_sp_o         (f_s1_emit_ckpt_sp_o),
        .f_ctrl_cfg_clear_all_o   (f_s1_ctrl_cfg_clear_all_o),
        .f_ctrl_linmem_guard_en_o (f_s1_ctrl_linmem_guard_en_o),
        .f_fe_fault_valid_o       (s1_fe_fault_valid_w),
        .pod_quiesce_flush_i      (pod_is_quiesce_c),
        .pod_fused_host_i         (1'b0),
        .pod_fused_peer_i         (fused_guest_en_c),
        .pod_host_fire_s0_i       (1'b0),
        .pod_host_fire_s1_i       (1'b0),
        .pod_peer_pop_ready_i     (fused_peer_pop_rdy_c),
        .sp_base_i                (fused_s1_sp_base_c),
        .pod_peer_in_valid_i      ({SLICE_EMIT_W{1'b0}}),
        .pod_peer_in_tpl_id_i     ({(SLICE_EMIT_W*TPL_IDX_W){1'b0}}),
        .pod_peer_in_pc_i         ({(SLICE_EMIT_W*64){1'b0}}),
        .pod_peer_in_len_i        ({(SLICE_EMIT_W*5){1'b0}}),
        .pod_peer_in_f0_i         ({(SLICE_EMIT_W*64){1'b0}}),
        .pod_peer_in_f1_i         ({(SLICE_EMIT_W*64){1'b0}}),
        .sp_delta_o               (s1_sp_delta_unused_w),
        .pod_dec_valid_o          (s1_dec_valid_w),
        .pod_dec_tpl_id_o         (s1_dec_tpl_w),
        .pod_dec_pc_o             (s1_dec_pc_w),
        .pod_dec_len_o            (s1_dec_len_w),
        .pod_dec_f0_o             (s1_dec_f0_w),
        .pod_dec_f1_o             (s1_dec_f1_w),
        .pod_pre_emit_busy_o      (s1_pre_emit_busy_w),
        .pod_emit_in_ready_o      (s1_emit_in_ready_unused_w),
        .pod_hi_emit_valid_o      (s1_hi_emit_valid_unused_w),
        .pod_hi_emit_class_o      (s1_hi_emit_class_unused_w),
        .pod_hi_emit_domain_o     (s1_hi_emit_domain_unused_w),
        .pod_hi_emit_rd_o         (s1_hi_emit_rd_unused_w),
        .pod_hi_emit_rs1_o        (s1_hi_emit_rs1_unused_w),
        .pod_hi_emit_rs2_o        (s1_hi_emit_rs2_unused_w),
        .pod_hi_emit_rs3_o        (s1_hi_emit_rs3_unused_w),
        .pod_hi_emit_imm_o        (s1_hi_emit_imm_unused_w),
        .pod_hi_emit_pc_o         (s1_hi_emit_pc_unused_w),
        .pod_hi_emit_op_o         (s1_hi_emit_op_unused_w),
        .pod_hi_emit_mem_size_o   (s1_hi_emit_mem_size_unused_w),
        .pod_hi_emit_use_imm_o    (s1_hi_emit_use_imm_unused_w),
        .pod_hi_emit_is_amo_o     (s1_hi_emit_is_amo_unused_w),
        .pod_hi_emit_amo_aq_o     (s1_hi_emit_amo_aq_unused_w),
        .pod_hi_emit_amo_rl_o     (s1_hi_emit_amo_rl_unused_w),
        .pod_hi_emit_ztso_o       (s1_hi_emit_ztso_unused_w),
        .pod_hi_emit_is_mmio_o    (s1_hi_emit_is_mmio_unused_w),
        .pod_hi_emit_is_linmem_o  (s1_hi_emit_is_linmem_unused_w),
        .pod_hi_emit_bounds_ok_o  (s1_hi_emit_bounds_ok_unused_w),
        .pod_hi_emit_is_ext_alu_o (s1_hi_emit_is_ext_alu_unused_w),
        .pod_hi_emit_wr_aux6_o    (s1_hi_emit_wr_aux6_unused_w),
        .pod_hi_emit_rd_aux6_o    (s1_hi_emit_rd_aux6_unused_w),
        .pod_hi_emit_op_flag0_o   (s1_hi_emit_op_flag0_unused_w),
        .pod_hi_emit_op_flag1_o   (s1_hi_emit_op_flag1_unused_w),
        .pod_hi_emit_aux_ctrl_o   (s1_hi_emit_aux_ctrl_unused_w),
        .pod_hi_emit_macro_first_o(s1_hi_emit_macro_first_unused_w),
        .pod_hi_emit_macro_last_o (s1_hi_emit_macro_last_unused_w),
        .pod_hi_emit_store_auth_o (s1_hi_emit_store_auth_unused_w)
    );

    // -------------------------------------------------------------------------
    // 7. Output Muxing, Strict Split Isolation & Fused Lane Routing
    // -------------------------------------------------------------------------
    // Negative-control mutant hook (0 in shipping build): injects cross-slice
    // stall/bleed from Slice 1 OOB trap or rollback onto Slice 0 native bypass.
    logic mut_s1_bleed_c;
    assign mut_s1_bleed_c = MUT_CROSS_BLEED && pod_is_split_c &&
                            (s1_oob_trap_w || s1_rollback_valid_i);

    assign s0_native_ready_o     = mut_s1_bleed_c ? 1'b0                 : s0_native_ready_w;
    assign s0_native_out_valid_o = mut_s1_bleed_c ? {SLICE_EMIT_W{1'b0}} : s0_native_out_valid_w;
    assign s0_native_out_pc_o    = s0_native_out_pc_w;
    assign s0_native_out_insn_o  = s0_native_out_insn_w;

    // Slice 0 emit valid: suppressed on fused Slice-1 frontend fault or heterogeneous mismatch
    assign s0_emit_valid_o       = (fused_s1_fault_c || fused_guest_mismatch_c) ? {SLICE_EMIT_W{1'b0}} : s0_emit_valid_w;

    // Slice 1 emit outputs:
    //   * SPLIT: 100% private `u_slice1` lanes [SLICE_EMIT_W-1:0]
    //   * FUSED: upper parallel lanes [2*SLICE_EMIT_W-1:SLICE_EMIT_W] from `u_slice0.i_emit`
    //            (strictly gated on fused_guest_en_c; fail-closed 0 on mismatch!)
    assign s1_emit_valid_o       = pod_is_fused_c
                                   ? ((fused_guest_en_c && !fused_s1_fault_c) ? s0_hi_emit_valid_w : {SLICE_EMIT_W{1'b0}})
                                   : s1_emit_valid_w;
    assign s1_emit_class_o       = fused_guest_en_c ? s0_hi_emit_class_w       : s1_emit_class_w;
    assign s1_emit_domain_o      = fused_guest_en_c ? s0_hi_emit_domain_w      : s1_emit_domain_w;
    assign s1_emit_rd_o          = fused_guest_en_c ? s0_hi_emit_rd_w          : s1_emit_rd_w;
    assign s1_emit_rs1_o         = fused_guest_en_c ? s0_hi_emit_rs1_w         : s1_emit_rs1_w;
    assign s1_emit_rs2_o         = fused_guest_en_c ? s0_hi_emit_rs2_w         : s1_emit_rs2_w;
    assign s1_emit_rs3_o         = fused_guest_en_c ? s0_hi_emit_rs3_w         : s1_emit_rs3_w;
    assign s1_emit_imm_o         = fused_guest_en_c ? s0_hi_emit_imm_w         : s1_emit_imm_w;
    assign s1_emit_pc_o          = fused_guest_en_c ? s0_hi_emit_pc_w          : s1_emit_pc_w;
    assign s1_emit_op_o          = fused_guest_en_c ? s0_hi_emit_op_w          : s1_emit_op_w;
    assign s1_emit_mem_size_o    = fused_guest_en_c ? s0_hi_emit_mem_size_w    : s1_emit_mem_size_w;
    assign s1_emit_use_imm_o     = fused_guest_en_c ? s0_hi_emit_use_imm_w     : s1_emit_use_imm_w;
    assign s1_emit_is_amo_o      = fused_guest_en_c ? s0_hi_emit_is_amo_w      : s1_emit_is_amo_w;
    assign s1_emit_amo_aq_o      = fused_guest_en_c ? s0_hi_emit_amo_aq_w      : s1_emit_amo_aq_w;
    assign s1_emit_amo_rl_o      = fused_guest_en_c ? s0_hi_emit_amo_rl_w      : s1_emit_amo_rl_w;
    assign s1_emit_ztso_o        = fused_guest_en_c ? s0_hi_emit_ztso_w        : s1_emit_ztso_w;
    assign s1_emit_is_mmio_o     = fused_guest_en_c ? s0_hi_emit_is_mmio_w     : s1_emit_is_mmio_w;
    assign s1_emit_is_linmem_o   = fused_guest_en_c ? s0_hi_emit_is_linmem_w   : s1_emit_is_linmem_w;
    assign s1_emit_bounds_ok_o   = fused_guest_en_c ? s0_hi_emit_bounds_ok_w   : s1_emit_bounds_ok_w;
    assign s1_emit_is_ext_alu_o  = fused_guest_en_c ? s0_hi_emit_is_ext_alu_w  : s1_emit_is_ext_alu_w;
    assign s1_emit_wr_aux6_o     = fused_guest_en_c ? s0_hi_emit_wr_aux6_w     : s1_emit_wr_aux6_w;
    assign s1_emit_rd_aux6_o     = fused_guest_en_c ? s0_hi_emit_rd_aux6_w     : s1_emit_rd_aux6_w;
    assign s1_emit_op_flag0_o    = fused_guest_en_c ? s0_hi_emit_op_flag0_w    : s1_emit_op_flag0_w;
    assign s1_emit_op_flag1_o    = fused_guest_en_c ? s0_hi_emit_op_flag1_w    : s1_emit_op_flag1_w;
    assign s1_emit_aux_ctrl_o    = fused_guest_en_c ? s0_hi_emit_aux_ctrl_w    : s1_emit_aux_ctrl_w;
    assign s1_emit_macro_first_o = fused_guest_en_c ? s0_hi_emit_macro_first_w : s1_emit_macro_first_w;
    assign s1_emit_macro_last_o  = fused_guest_en_c ? s0_hi_emit_macro_last_w  : s1_emit_macro_last_w;
    assign s1_emit_store_auth_o  = fused_guest_en_c ? s0_hi_emit_store_auth_w  : s1_emit_store_auth_w;

    // Status, traps, bounds & pod telemetry
    assign pod_state_o            = pod_state_q;
    assign pod_fused_o            = pod_is_fused_c;
    assign pod_quiescing_o        = pod_is_quiesce_c;
    assign pod_macro_inflight_o   = pod_is_fused_c
                                    ? (s0_macro_inflight_w || s1_pre_emit_busy_w || s1_has_dec_c)
                                    : (s0_macro_inflight_w || s1_macro_inflight_w);
    assign pod_ztso_en_o          = pod_is_fused_c ? s0_ztso_en_w : (s0_ztso_en_w || s1_ztso_en_w);
    assign pod_native_out_valid_o = {s1_native_out_valid_o, s0_native_out_valid_o};
    assign pod_emit_valid_o       = {s1_emit_valid_o, s0_emit_valid_o};

    assign fused_sp_delta_o       = fused_guest_en_c ? s0_sp_delta_w     : {SP_W{1'b0}};
    assign fused_s1_sp_base_o     = fused_s1_sp_base_c;
    assign fused_linmem_en_o      = pod_is_fused_c  ? s0_linmem_en_w    : 1'b0;
    assign fused_linmem_base_o    = pod_is_fused_c  ? s0_linmem_base_w  : 64'd0;
    assign fused_linmem_limit_o   = pod_is_fused_c  ? s0_linmem_limit_w : 64'd0;

    assign s0_ztso_en_o           = s0_ztso_en_w;
    assign s0_macro_inflight_o    = s0_macro_inflight_w;
    assign s0_oob_trap_o          = s0_oob_trap_w;
    assign s0_trap_valid_o        = s0_trap_valid_w || fused_s1_fault_c;
    assign s0_trap_code_o         = s0_trap_valid_w ? s0_trap_code_w : (fused_s1_fault_c ? s1_trap_code_w : 8'd0);
    assign s0_trap_pc_o           = s0_trap_valid_w ? s0_trap_pc_w   : (fused_s1_fault_c ? s1_trap_pc_w   : 64'd0);
    assign s0_trap_tval_o         = s0_trap_valid_w ? s0_trap_tval_w : (fused_s1_fault_c ? s1_trap_tval_w : 64'd0);
    assign s0_sp_depth_o          = s0_sp_depth_w;
    assign s0_linmem_en_o         = s0_linmem_en_w;
    assign s0_linmem_base_o       = s0_linmem_base_w;
    assign s0_linmem_limit_o      = s0_linmem_limit_w;

    assign s1_ztso_en_o           = pod_is_fused_c ? s0_ztso_en_w      : s1_ztso_en_w;
    assign s1_macro_inflight_o    = s1_macro_inflight_w;
    assign s1_oob_trap_o          = pod_is_fused_c ? s0_oob_trap_w     : s1_oob_trap_w;
    assign s1_trap_valid_o        = pod_is_fused_c ? s0_trap_valid_o   : s1_trap_valid_w;
    assign s1_trap_code_o         = pod_is_fused_c ? s0_trap_code_o    : s1_trap_code_w;
    assign s1_trap_pc_o           = pod_is_fused_c ? s0_trap_pc_o      : s1_trap_pc_w;
    assign s1_trap_tval_o         = pod_is_fused_c ? s0_trap_tval_o    : s1_trap_tval_w;
    assign s1_linmem_en_o         = pod_is_fused_c ? s0_linmem_en_w    : s1_linmem_en_w;
    assign s1_linmem_base_o       = pod_is_fused_c ? s0_linmem_base_w  : s1_linmem_base_w;
    assign s1_linmem_limit_o      = pod_is_fused_c ? s0_linmem_limit_w : s1_linmem_limit_w;

    // Formal observability taps
    assign f_pod_quiesce_flush_o   = pod_is_quiesce_c;
    assign f_pod_quiesce_flushed_o = quiesce_flushed_q;
    assign f_s0_dec_valid_o        = s0_dec_valid_w;
    assign f_s1_dec_valid_o        = s1_dec_valid_w;
    assign f_s1_fe_fault_valid_o   = s1_fe_fault_valid_w;

endmodule : mosaic_chimera_pod_fe

`default_nettype wire
