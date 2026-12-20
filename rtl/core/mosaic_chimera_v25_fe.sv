// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV — Project Chimera v2.5 Near-Native Programmable Frontend Top
// (`mosaic_chimera_v25_fe.sv`)
// ============================================================================
// Combines the R01 dynamic pack pipeline (`mosaic_chimera_v2_fe`, upgraded with
// extended immediate-folding + hardware `p_cmp_br_fuse_c` compare+branch fusion)
// with the `Peek-8 -> Emit-4` Post-Fold Native Superblock Cache + 4-Window
// Call-Frame Stack (`mosaic_chimera_uop_cache`, "Chimera-DuC v2.5"):
//   * 0-cycle Native RVA23 bypass (`mode_key_i == 0`, 0% native overhead).
//   * 1-cycle II=1 warm superblock hit: bypasses ParseVM & Stack-RAT critical
//     paths, streaming up to 4 full native RVA23 uops/cycle (spanning up to 8
//     guest ops) with live 66-bit Wrap-Safe Bounds Guard + shared BPU/SRAS hooks.
//   * KVM `VMID` + OS `ASID` + `pack_hash` + `decode_epoch` + `code_gen` context
//     isolation & coherent SMC/FENCE.I invalidation (QEMU-TCG DBT / KVM / Docker).
//   * Strictly R01- & I09-compliant: ZERO hardcoded external ISA opcodes and
//     ZERO physical PRF/ROB/SpecEpoch tags cached.
// ============================================================================

`resetall
`default_nettype none
`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*cfg_ready_o*"
lint_off -rule PINMISSING -file "*" -match "*cfg_reject_o*"
lint_off -rule PINMISSING -file "*" -match "*xcmd_ready_o*"
lint_off -rule PINMISSING -file "*" -match "*xcmd_reject_o*"
lint_off -rule PINMISSING -file "*" -match "*xcmd_fault_code_o*"
lint_off -rule PINMISSING -file "*" -match "*active_bank_o*"
lint_off -rule PINMISSING -file "*" -match "*staged_state_o*"
lint_off -rule PINMISSING -file "*" -match "*uoc_switch_bank_v_o*"
lint_off -rule PINMISSING -file "*" -match "*emit_guest_len_o*"
lint_off -rule PINMISSING -file "*" -match "*uoc_scrub_busy_o*"
lint_off -rule PINMISSING -file "*" -match "*l2uoc_*"
`verilog
`endif
`ifndef VERILATOR
`ifndef MOSAIC_ICG_SV_
`include "mosaic_icg.sv"
`endif
`endif

`include "mosaic_chimera_emit_policy.svh"

module mosaic_chimera_v25_fe #(
    parameter int unsigned EMIT_W              = 4,
    parameter int unsigned LUT_ENTRIES         = 256,
    parameter int unsigned CAM_ENTRIES         = 32,
    parameter int unsigned PROG_ENTRIES        = 256,
    parameter int unsigned TPL_DEPTH           = 256,
    parameter int unsigned CBC_ENTRIES         = 128,
    parameter int unsigned UOC_ENTRIES         = 256,
    parameter int unsigned UOC_WAYS            = 4,
    parameter int unsigned STACK_DEPTH         = 16,
    parameter int unsigned LOCAL_DEPTH         = 24,
    parameter int unsigned CSTACK_DEPTH        = 32,
    parameter int unsigned FRAME_WIN           = 8,
    parameter int unsigned CKPT_N              = 4,
    parameter bit          SKEWED_XOR_WAYS     = 1'b1,
    parameter bit          TPL_XOR_COMPACT     = 1'b1,
    parameter bit          LUT_XOR_COMPACT     = 1'b1,
    parameter bit          SYNC_UOC_RD         = 1'b0,
    parameter bit          COLD_MCP2_EN        = 1'b0,
    parameter bit          DUC_EN              = 1'b1,
    parameter int unsigned COLD_EMIT_W         = EMIT_W,
    parameter int unsigned CAM_MATCH_W         = 64,
    parameter bit          CAM_SEQ_SRAM        = 1'b0,
    parameter int unsigned VMID_W              = 8,
    parameter bit          USTATE_TAG_EN       = 1'b0,
    parameter bit          OMNI_EN             = 1'b0,
    parameter bit          USE_ICS55_HARD_SRAM = 1'b0,
    parameter bit          CHIMERA_NANO_EN     = 1'b0,
    parameter bit          WARM_ONLY_EN        = 1'b0,
    parameter bit          COLD_SHADOW_BANK_EN = !CHIMERA_NANO_EN,
    parameter bit          CALL_STACK_EN       = 1'b1,
    parameter bit          UOC_WAY4_HI_XOR_EN  = 1'b0,
    // W4 v3.0: Refill-time peephole/SP-delta optimizer & hardware-secured L2-UOC
    parameter bit          PEEP_OPT_EN         = (OMNI_EN && !CHIMERA_NANO_EN && (EMIT_W == 4)),
    parameter bit          L2_UOC_EN           = (OMNI_EN && !CHIMERA_NANO_EN && !WARM_ONLY_EN && (EMIT_W == 4) && USTATE_TAG_EN),
    // W4 v4.0: 48-RAT disjoint-scratch peephole unlock (`e8..e15`)
    parameter bit          EXT_DISJOINT_SCRATCH_EN = 1'b0,
    localparam int unsigned NBANKS             = COLD_SHADOW_BANK_EN ? 2 : 1,
    localparam int unsigned EFF_UOC_ENTRIES    = CHIMERA_NANO_EN ? 64   : UOC_ENTRIES,
    localparam int unsigned EFF_UOC_WAYS       = CHIMERA_NANO_EN ? 2    : UOC_WAYS,
    localparam int unsigned EFF_COLD_EMIT_W    = CHIMERA_NANO_EN
                                                 ? ((EMIT_W < 2) ? EMIT_W : 2)
                                                 : COLD_EMIT_W,
    localparam bit          EFF_DUC_EN         = CHIMERA_NANO_EN ? 1'b0 : DUC_EN,
    localparam int unsigned EFF_CAM_ENTRIES    = WARM_ONLY_EN ? 1  : (CHIMERA_NANO_EN ? 8  : CAM_ENTRIES),
    localparam bit          EFF_CAM_SEQ_SRAM   = CHIMERA_NANO_EN ? 1'b1 : CAM_SEQ_SRAM,
    localparam bit          EFF_COLD_MCP2_EN   = CHIMERA_NANO_EN ? 1'b1 : COLD_MCP2_EN,
    localparam int unsigned EFF_TPL_DEPTH      = WARM_ONLY_EN ? 16 : (CHIMERA_NANO_EN ? 64 : TPL_DEPTH),
    localparam int unsigned EFF_PROG_ENTRIES   = WARM_ONLY_EN ? 64 : (CHIMERA_NANO_EN ? 64 : PROG_ENTRIES),
    localparam int unsigned EFF_FRAME_WIN      = CHIMERA_NANO_EN ? 2    : FRAME_WIN,
    localparam int unsigned CKPT_W             = (CKPT_N <= 1) ? 1 : $clog2(CKPT_N),
    localparam int unsigned SP_W               = $clog2(STACK_DEPTH + 1),
    localparam int unsigned CSTACK_SP_W        = $clog2(CSTACK_DEPTH + 1),
    localparam int unsigned AF_CNT_W           = $clog2(EMIT_W + 1),
    localparam int unsigned AF_IDX_W           = (EMIT_W <= 1) ? 1 : $clog2(EMIT_W)
) (
    input  logic                            clk_i,
    input  logic                            rst_n_i,

    // Mode, Capabilities & H-ext Hypervisor VMID Context
    input  logic [7:0]                      mode_key_i,
    input  logic [VMID_W-1:0]               vmid_i,
    input  logic [31:0]                     hw_caps_i,
    input  logic                            flush_i,
    input  logic                            out_ready_i,

    // Native RVA23 0-cycle bypass path
    input  logic [EMIT_W-1:0]               native_valid_i,
    input  logic [EMIT_W*64-1:0]            native_pc_i,
    input  logic [EMIT_W*32-1:0]            native_insn_i,

    // Pack Configuration & Lifecycle Port
    input  logic                            cfg_valid_i,
    output logic                            cfg_ready_o,
    input  logic [2:0]                      cfg_op_i,
    input  logic [9:0]                      cfg_idx_i,
    input  logic [2:0]                      cfg_subword_i,
    input  logic [63:0]                     cfg_data_i,
    output logic                            cfg_reject_o,
    input  logic                            xcmd_valid_i,
    output logic                            xcmd_ready_o,
    input  logic [2:0]                      xcmd_op_i,
    input  logic [63:0]                     xcmd_arg_i,
    output logic                            xcmd_reject_o,
    output logic [7:0]                      xcmd_fault_code_o,

    // Live Linear-Memory Sandbox Bounds (re-checked on every hit!)
    input  logic                            linmem_cfg_we_i,
    input  logic                            linmem_cfg_en_i,
    input  logic [63:0]                     linmem_base_i,
    input  logic [63:0]                     linmem_limit_i,

    // Coherence / SMC / KVM VM-Exit / TLB Remap Invalidation
    input  logic                            fence_i_i,
    input  logic                            uoc_inv_all_i               = 1'b0,
    input  logic                            coh_inv_valid_i,
    input  logic [63:0]                     coh_inv_addr_i,
    input  logic                            coh_inv_all_i               = 1'b1,
    input  logic                            coh_inv_has_cl1_i           = 1'b0,
    input  logic [5:0]                      coh_inv_cl1_i               = 6'd0,

    // Unified O(1) Checkpoint, Commit & Rollback Port
    input  logic                            ckpt_save_i,
    input  logic [CKPT_W-1:0]               ckpt_save_id_i,
    input  logic                            arch_commit_i,
    input  logic                            rollback_valid_i,
    input  logic                            rollback_to_arch_i,
    input  logic [CKPT_W-1:0]               rollback_ckpt_id_i,

    // Guest Byte-Stream Fetch Port (Cold Translation Path)
    input  logic                            fetch_valid_i,
    input  logic [63:0]                     fetch_pc_i,
    input  logic [127:0]                    fetch_bytes_i,
    input  logic [4:0]                      fetch_valid_bytes_i,
    input  logic [15:0]                     fetch_asid_i,
    input  logic [43:0]                     fetch_phys_page_i,
    input  logic [15:0]                     fetch_code_gen_i,
    input  logic                            fetch_exec_perm_ok_i,
    input  logic                            fetch_bundle_flush_i,
    input  logic [63:0]                     fetch_linmem_addr_i,

    // Hardware C-Stack Control-Flow Port (Cold/Structured CF Path)
    input  logic                            cstack_cmd_valid_i,
    input  logic [2:0]                      cstack_cmd_op_i,
    input  logic [4:0]                      cstack_cmd_depth_i,
    input  logic                            cstack_cmd_cond_i,
    input  logic                            cstack_cmd_taken_i,
    input  logic [1:0]                      cstack_cmd_arity_i,
    input  logic [63:0]                     cstack_cmd_cont_pc_i,
    input  logic [63:0]                     cstack_cmd_end_pc_i,
    input  logic                            cstack_br_fence_en_i        = 1'b0,
    input  logic                            cstack_br_pend_i            = 1'b0,
    input  logic                            wcf_br_pend_i               = 1'b0,
    input  logic                            ztso_force_i                = 1'b0,

    // Chimera v2.5 Post-Fold Uop-Cache (Peek-8 -> Emit-4) Direct Fast-Path & Refill
    input  logic                            uoc_en_i,
    input  logic                            uoc_lk_valid_i,
    input  logic [63:0]                     uoc_lk_pc_i,
    input  logic [4:0]                      uoc_lk_sp_i,
    input  logic                            uoc_rf_valid_i,
    input  logic [63:0]                     uoc_rf_pc_i,
    input  logic [4:0]                      uoc_rf_sp_entry_i,
    input  logic [4:0]                      uoc_rf_sp_exit_i,
    input  logic [6:0]                      uoc_rf_guest_bytes_i,
    input  logic [3:0]                      uoc_rf_guest_ops_i,
    input  logic [2:0]                      uoc_rf_tail_kind_i,
    input  logic [63:0]                     uoc_rf_branch_tgt_pc_i,
    input  logic [EMIT_W-1:0]               uoc_rf_uop_valid_i,
    input  logic [EMIT_W*3-1:0]             uoc_rf_uop_cls_i,
    input  logic [EMIT_W*2-1:0]             uoc_rf_uop_dom_i,
    input  logic [EMIT_W*6-1:0]             uoc_rf_uop_rd_i,
    input  logic [EMIT_W*6-1:0]             uoc_rf_uop_rs1_i,
    input  logic [EMIT_W*6-1:0]             uoc_rf_uop_rs2_i,
    input  logic [EMIT_W*6-1:0]             uoc_rf_uop_rs3_i             = '0,
    input  logic [EMIT_W*6-1:0]             uoc_rf_uop_op_i,
    input  logic [EMIT_W*3-1:0]             uoc_rf_uop_msz_i,
    input  logic [EMIT_W*3-1:0]             uoc_rf_uop_aux_i,
    input  logic [EMIT_W-1:0]               uoc_rf_uop_use_imm_i,
    input  logic [EMIT_W-1:0]               uoc_rf_uop_is_amo_i          = '0,
    input  logic [EMIT_W-1:0]               uoc_rf_uop_amo_aq_i          = '0,
    input  logic [EMIT_W-1:0]               uoc_rf_uop_amo_rl_i          = '0,
    input  logic [EMIT_W-1:0]               uoc_rf_uop_is_linmem_i,
    input  logic [EMIT_W-1:0]               uoc_rf_uop_flag0_i,
    input  logic [EMIT_W-1:0]               uoc_rf_uop_flag1_i,
    input  logic [EMIT_W-1:0]               uoc_rf_uop_ztso_i,
    input  logic [EMIT_W*6-1:0]             uoc_rf_uop_pcoff_i           = '0,
    input  logic [EMIT_W-1:0]               uoc_rf_uop_wr_aux6_i,
    input  logic [EMIT_W-1:0]               uoc_rf_uop_rd_aux6_i,
    input  logic [EMIT_W-1:0]               uoc_rf_uop_ext_alu_i,
    input  logic [EMIT_W-1:0]               uoc_rf_uop_store_auth_i      = '0,
    input  logic [EMIT_W-1:0]               uoc_rf_uop_macro_cont_prev_i = '0,
    input  logic [EMIT_W-1:0]               uoc_rf_uop_macro_cont_next_i = '0,
    input  logic [EMIT_W*64-1:0]            uoc_rf_uop_imm_i,
    // Wave 18B O1/O2/O3/P0-UOC-2 Controls & 2-Branch Trace-UOC Ports (all safely defaulted!)
    input  logic                            uoc_canon_rat_en_i          = 1'b0,
    input  logic                            uoc_lk_canon_rat_ok_i       = 1'b1,
    input  logic                            uoc_rf_canon_rat_i          = 1'b1,
    input  logic                            uoc_rf_trace_has_br0_i      = 1'b0,
    input  logic [1:0]                      uoc_rf_trace_br0_slot_i     = 2'd0,
    input  logic                            uoc_rf_trace_br0_pred_taken_i = 1'b0,
    input  logic [63:0]                     uoc_rf_trace_br0_alt_pc_i   = 64'd0,
    input  logic [4:0]                      uoc_rf_trace_br0_alt_sp_i   = 5'd0,
    input  logic                            uoc_auto_rf_en_i            = 1'b0,
    input  logic                            addr_mem_fuse_en_i          = 1'b0,
    // Wave 19B D1/D3: Native RVA23 UOC Reuse & Generic Guest System-Op Intercept Mask (safe defaults!)
    input  logic                            native_uoc_en_i             = 1'b0,
    input  logic [31:0]                     sys_intercept_mask_i        = 32'd0,
    // Wave 20A: Chimera-RT Hardware Way-Locking & Clean Native UOC Auto-Fill Hook (safe defaults!)
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [UOC_WAYS-1:0]             uoc_way_lock_mask_i         = '0,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic                            nat_af_valid_i              = 1'b0,
    input  logic [63:0]                     nat_af_pc_i                 = 64'd0,
    input  logic [6:0]                      nat_af_bytes_i              = 7'd16,
    input  logic [3:0]                      nat_af_ops_i                = 4'd4,
    input  logic [EMIT_W-1:0]               nat_af_uop_valid_i          = '0,
    input  logic [EMIT_W*3-1:0]             nat_af_uop_cls_i            = '0,
    input  logic [EMIT_W*6-1:0]             nat_af_uop_rd_i             = '0,
    input  logic [EMIT_W*6-1:0]             nat_af_uop_rs1_i            = '0,
    input  logic [EMIT_W*6-1:0]             nat_af_uop_rs2_i            = '0,
    input  logic [EMIT_W*6-1:0]             nat_af_uop_op_i             = '0,
    input  logic [EMIT_W*3-1:0]             nat_af_uop_msz_i            = '0,
    input  logic [EMIT_W*3-1:0]             nat_af_uop_aux_i            = '0,
    input  logic [EMIT_W-1:0]               nat_af_uop_use_imm_i        = '0,
    input  logic [EMIT_W*64-1:0]            nat_af_uop_imm_i            = '0,
    // Wave 22B: Exact 1..15B guest macro length refill & packed meta enable (default-0 -> 0 PINMISSING!)
    input  logic [EMIT_W*4-1:0]             uoc_rf_uop_guest_len_i      = '0,
    input  logic                            guest_meta_pack_en_i        = 1'b0,
    // Wave 25 Chimera-Omni & In-Core Live Warm-UOC Controls (all defaulted -> 0 PINMISSING!)
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [31:0]                     omni_cfg_i                  = 32'd0,
    input  logic [63:0]                     vreg_base_pa_i              = 64'd0,
    input  logic                            uoc_lk_hold_i               = 1'b0,
    input  logic                            uoc_auto_rf_sp0_only_i      = 1'b0,
    input  logic [7:0]                      uoc_lk_ustate_i             = 8'd0,
    input  logic                            uoc_lk_ustate_ovr_i         = 1'b0,
    input  logic                            uoc_lk_sp_ovr_i             = 1'b0,
    input  logic                            ext_state_sync_we_i         = 1'b0,
    input  logic [4:0]                      ext_sp_sync_wdata_i         = 5'd0,
    input  logic [7:0]                      ext_ustate_sync_wdata_i     = 8'd0,
    input  logic                            af_hold_open_i              = 1'b0,
    input  logic                            uoc_s2_squash_i             = 1'b0,
    input  logic [7:0]                      uoc_rf_ustate_i             = 8'd0,
    input  logic [7:0]                      uoc_rf_ustate_exit_i        = 8'd0,
    input  logic [1:0]                      cfg_lock_i                  = 2'b00,
    // W4 v3.0: Pack-supplied SP register ID & hardware-secured L2-UOC ports (all defaulted)
    input  logic [5:0]                      peep_sp_reg_id_i            = 6'd0,
    input  logic                            ext_rat_en_i                = 1'b0,
    input  logic                            l2uoc_en_i                  = 1'b0,
    input  logic                            l2uoc_lock_i                = 1'b0,
    input  logic [63:0]                     l2uoc_base_i                = 64'd0,
    input  logic [63:0]                     l2uoc_size_mask_i           = 64'd0,
    input  logic [127:0]                    l2uoc_trng_seed_i           = 128'd0,
    input  logic                            l2uoc_trng_seed_valid_i     = 1'b0,
    input  logic                            l2uoc_lk_valid_i            = 1'b0,
    input  logic [63:0]                     l2uoc_lk_pc_i               = 64'd0,
    input  logic [43:0]                     l2uoc_lk_ppn_i              = 44'd0,
    input  logic [4:0]                      l2uoc_lk_sp_i               = 5'd0,
    input  logic [7:0]                      l2uoc_lk_ustate_i           = 8'd0,
    input  logic                            l2uoc_lk_abort_i            = 1'b0,
    input  logic                            l2uoc_mem_req_ready_i       = 1'b1,
    input  logic                            l2uoc_mem_rsp_valid_i       = 1'b0,
    input  logic [511:0]                    l2uoc_mem_rsp_rdata_i       = 512'd0,
    input  logic                            l2uoc_mem_rsp_err_i         = 1'b0,
    /* verilator lint_on UNUSEDSIGNAL */

    // Hardware 4-Window Call-Frame Stack Port
    input  logic                            call_push_i,
    input  logic                            call_pop_i,
    input  logic [63:0]                     call_ret_pc_i,
    input  logic [4:0]                      call_caller_sp_i,
    output logic [63:0]                     call_ret_pc_o,
    output logic [4:0]                      call_caller_sp_o,
    output logic [2:0]                      call_win_id_o,
    output logic [5:0]                      call_depth_o,
    output logic                            frame_spill_req_o,
    output logic                            frame_fill_req_o,

    // Uop-Cache Warm-Hit Metadata & BPU Target Interface
    output logic                            uoc_hit_o,
    output logic [6:0]                      uoc_guest_bytes_o,
    output logic [3:0]                      uoc_guest_ops_o,
    output logic [4:0]                      uoc_sp_exit_o,
    output logic [2:0]                      uoc_tail_kind_o,
    output logic [63:0]                     uoc_fallthrough_pc_o,
    output logic [63:0]                     uoc_branch_tgt_pc_o,
    output logic                            uoc_canon_rat_o,
    output logic                            uoc_trace_has_br0_o,
    output logic [1:0]                      uoc_trace_br0_slot_o,
    output logic                            uoc_trace_br0_pred_taken_o,
    output logic [63:0]                     uoc_trace_br0_alt_pc_o,
    output logic [4:0]                      uoc_trace_br0_alt_sp_o,
    output logic                            uoc_auto_rf_fired_o,

    // Native Bypass & Native UOC Reuse Outputs
    output logic                            native_bypass_o,
    output logic                            native_ready_o,
    output logic                            native_uoc_hit_o,
    output logic                            native_uoc_miss_o,
    output logic [EMIT_W-1:0]               native_out_valid_o,
    output logic [EMIT_W*64-1:0]            native_out_pc_o,
    output logic [EMIT_W*32-1:0]            native_out_insn_o,

    // Unified 4-Wide Native RVA23 µop Outputs (Warm Uop-Cache Hit OR Cold FE Emitter)
    output logic                            fetch_ready_o,
    output logic                            fetch_consumed_valid_o,
    output logic [4:0]                      fetch_consumed_bytes_o,
    output logic [2:0]                      fetch_consumed_ops_o,
    output logic [EMIT_W-1:0]               emit_valid_o,
    output logic [EMIT_W*3-1:0]             emit_class_o,
    output logic [EMIT_W*2-1:0]             emit_domain_o,
    output logic [EMIT_W*6-1:0]             emit_rd_o,
    output logic [EMIT_W*6-1:0]             emit_rs1_o,
    output logic [EMIT_W*6-1:0]             emit_rs2_o,
    output logic [EMIT_W*6-1:0]             emit_rs3_o,
    output logic [EMIT_W*64-1:0]            emit_imm_o,
    output logic [EMIT_W*64-1:0]            emit_pc_o,
    output logic [EMIT_W*6-1:0]             emit_op_o,
    output logic [EMIT_W*3-1:0]             emit_mem_size_o,
    output logic [EMIT_W*3-1:0]             emit_aux_ctrl_o,
    output logic [EMIT_W-1:0]               emit_use_imm_o,
    output logic [EMIT_W-1:0]               emit_is_amo_o,
    output logic [EMIT_W-1:0]               emit_amo_aq_o,
    output logic [EMIT_W-1:0]               emit_amo_rl_o,
    output logic [EMIT_W-1:0]               emit_ztso_o,
    output logic [EMIT_W-1:0]               emit_is_mmio_o,
    output logic [EMIT_W-1:0]               emit_is_linmem_o,
    output logic [EMIT_W-1:0]               emit_bounds_ok_o,
    output logic [EMIT_W-1:0]               emit_is_ext_alu_o,
    output logic [EMIT_W-1:0]               emit_wr_aux6_o,
    output logic [EMIT_W-1:0]               emit_rd_aux6_o,
    output logic [EMIT_W-1:0]               emit_op_flag0_o,
    output logic [EMIT_W-1:0]               emit_op_flag1_o,
    output logic [EMIT_W-1:0]               emit_macro_first_o,
    output logic [EMIT_W-1:0]               emit_macro_last_o,
    output logic [EMIT_W-1:0]               emit_store_auth_o,
    output logic [EMIT_W-1:0]               emit_no_irq_o,

    // Status, C-Stack & Traps
    output logic                            cstack_br_valid_o,
    output logic [63:0]                     cstack_br_target_o,
    output logic [CSTACK_SP_W-1:0]          cstack_sp_o,
    output logic                            xcmd_ok_o,
    output logic [2:0]                      pack_state_o,
    output logic                            chimera_entered_o,
    output logic [31:0]                     pack_hash_o,
    output logic [7:0]                      decode_epoch_o,
    output logic                            ztso_en_o,
    output logic                            chimera_ztso_req_o,
    output logic                            sys_intercept_hit_o,
    output logic [EMIT_W-1:0]               emit_sys_intercept_o,
    output logic [4:0]                      sys_intercept_op_o,
    output logic [63:0]                     sys_intercept_pc_o,
    output logic                            stack_rat_en_o,
    output logic [SP_W-1:0]                 sp_depth_o,
    output logic [STACK_DEPTH*6-1:0]        f_emit_stack_rat_o,
    output logic                            macro_inflight_o,
    output logic                            trap_valid_o,
    output logic                            oob_trap_o,
    output logic [7:0]                      trap_code_o,
    output logic [63:0]                     trap_pc_o,
    output logic [63:0]                     trap_tval_o,

    // Combined Telemetry Counters
    output logic [31:0]                     o_duc_hit_ctr_o,
    output logic [31:0]                     o_duc_miss_ctr_o,
    output logic [31:0]                     o_guest_op_ctr_o,
    output logic [31:0]                     o_emit_uop_ctr_o,
    output logic [31:0]                     o_fold_ctr_o,
    output logic [31:0]                     o_uc_hit_ctr_o,
    output logic [31:0]                     o_uc_miss_ctr_o,
    output logic [31:0]                     o_uc_fill_ctr_o,
    output logic                            need_more_bytes_o,
    output logic                            in_prog_valid_o,
    output logic [63:0]                     in_prog_pc_o,
    output logic                            emit_drain_busy_o,
    output logic                            active_bank_o,
    output logic [2:0]                      staged_state_o,
    output logic                            uoc_switch_bank_v_o,
    output logic [EMIT_W*4-1:0]             emit_guest_len_o,
    output logic                            uoc_scrub_busy_o,
    // W4 v3.0: Hardware-secured L2-UOC lookup handshake, 512b memory master, & MAC error counter
    output logic                            l2uoc_lk_ready_o,
    output logic                            l2uoc_lk_rsp_valid_o,
    output logic                            l2uoc_lk_rsp_hit_o,
    output logic                            l2uoc_mem_req_valid_o,
    output logic                            l2uoc_mem_req_we_o,
    output logic [63:0]                     l2uoc_mem_req_addr_o,
    output logic [511:0]                    l2uoc_mem_req_wdata_o,
    output logic [3:0]                      l2uoc_mem_req_src_id_o,
    output logic                            l2uoc_mem_rsp_ready_o,
    output logic [31:0]                     o_l2uoc_mac_err_ctr_o
);

    localparam logic [7:0] FAULT_LINMEM_OOB = 8'd24;
    localparam logic [2:0] PACK_STAGED      = 3'd1;
    localparam logic [2:0] PACK_ACTIVE      = 3'd3;
    localparam logic [2:0] PACK_QUIESCING   = 3'd4;
    localparam logic [2:0] PACK_RETIRED     = 3'd5;
    localparam logic [2:0] CFG_MANIFEST     = 3'd3;
    localparam logic [2:0] XCMD_STAGE       = 3'd1;

    // R16-compliant per-bank mirror of active pack stack_rat_en: commits ONLY when mosaic_chimera_ctrl
    // advances decode_epoch_o on ACTIVATE (and restores resident bank value on XCMD_SWITCH_BANK!).
    logic              staged_sr_cap_q;
    logic              staged_sr_req_q;
    logic [NBANKS-1:0] b_active_sr_q;
    logic              act_sr_b_c;
    logic [7:0]        prev_epoch_q;
    logic [2:0]        fe_staged_state_w;
    logic              fe_active_valid_w;
    logic              fe_linmem_en_w;
    logic [63:0]       fe_linmem_base_w;
    logic [63:0]       fe_linmem_limit_w;
    logic              fe_linmem_guard_en_w;
    logic              use_uc_c;
    logic              uoc_scrub_busy_w;
    assign uoc_scrub_busy_o = uoc_scrub_busy_w;
    logic              uc_raw_hit_w;
    logic              uc_fast_tag_hit_w;
    logic              uc_any_oob_w;
    logic              uc_eff_raw_hit_c;
    logic              uc_eff_any_oob_c;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [31:0]       uc_oob_off_w;
    /* verilator lint_on UNUSEDSIGNAL */
    logic              fe_pack_req_ztso_w;
    logic              native_uoc_mode_c;
    logic              filt_sys_hit_c;
    logic              base_pre_emit_busy_w;
    logic              base_active_bank_w;
    logic              base_m2_wbq_busy_w;
    logic              base_uoc_inv_all_w;
    logic              base_uoc_bank_scrub_v_w;
    logic              base_uoc_bank_scrub_id_w;
    logic              base_uoc_switch_bank_v_w;
    logic              eff_uoc_lk_valid_c;
    logic [63:0]       eff_uoc_lk_pc_c;
    logic [63:0]       uoc_hit_pc_c;
    logic              nat_s2_hold_c;
    logic              af_active_q;
    logic              af_commit_q;
    logic [1:0]        warm_guest_tail_q;
    logic              warm_act_tail_q;
    logic              warm_clk_en_c;
    logic              l2_warm_wake_c;
    logic              warm_clk_w;
    logic              cold_guest_active_c;

    assign native_uoc_mode_c  = native_uoc_en_i && native_bypass_o;
    assign chimera_ztso_req_o = ztso_en_o && fe_pack_req_ztso_w;
    assign act_sr_b_c         = COLD_SHADOW_BANK_EN ? base_active_bank_w : 1'b0;
    assign active_bank_o      = base_active_bank_w;
    assign staged_state_o     = fe_staged_state_w;
    assign uoc_switch_bank_v_o= base_uoc_switch_bank_v_w;

    always_ff @(posedge warm_clk_w) begin : ff_sr_mirror
        if (!rst_n_i) begin
            staged_sr_cap_q <= 1'b0;
            staged_sr_req_q <= 1'b0;
            b_active_sr_q   <= '0;
            prev_epoch_q    <= 8'd0;
        end else begin
            prev_epoch_q <= decode_epoch_o;
            if (xcmd_valid_i && (xcmd_op_i == XCMD_STAGE) && (pack_state_o != PACK_QUIESCING) &&
                (cfg_lock_i == 2'b00)) begin
                staged_sr_cap_q <= 1'b0;
                staged_sr_req_q <= 1'b0;
            end else if (cfg_valid_i && (cfg_lock_i == 2'b00) && (cfg_op_i == CFG_MANIFEST) &&
                         (fe_staged_state_w == PACK_STAGED) && (pack_state_o != PACK_QUIESCING)) begin
                if (cfg_subword_i == 3'd1) begin
                    staged_sr_cap_q <= cfg_data_i[46]; // CAP_STACK_RAT_BIT = 14 (+32)
                end else if (cfg_subword_i == 3'd3) begin
                    staged_sr_req_q <= cfg_data_i[1];
                end
            end

            if ((!COLD_SHADOW_BANK_EN && !fe_active_valid_w) || (pack_state_o == PACK_RETIRED)) begin
                b_active_sr_q <= '0;
            end else if ((decode_epoch_o != prev_epoch_q) && fe_active_valid_w &&
                         !base_uoc_switch_bank_v_w) begin
                b_active_sr_q[act_sr_b_c] <= staged_sr_cap_q || staged_sr_req_q;
            end
        end
    end

    assign stack_rat_en_o = fe_active_valid_w && b_active_sr_q[act_sr_b_c];

    // Base Chimera v2 Frontend (Cold ParseVM + Pre-Fold CBC + 4W Emitter w/ Imm-Fold + CmpBr-Fuse)
    logic [EMIT_W-1:0]     fe_emit_valid_w;
    logic [EMIT_W*3-1:0]   fe_emit_class_w;
    logic [EMIT_W*2-1:0]   fe_emit_domain_w;
    logic [EMIT_W*6-1:0]   fe_emit_rd_w;
    logic [EMIT_W*6-1:0]   fe_emit_rs1_w;
    logic [EMIT_W*6-1:0]   fe_emit_rs2_w;
    logic [EMIT_W*6-1:0]   fe_emit_rs3_w;
    logic [EMIT_W*64-1:0]  fe_emit_imm_w;
    logic [EMIT_W*64-1:0]  fe_emit_pc_w;
    logic [EMIT_W*6-1:0]   fe_emit_op_w;
    logic [EMIT_W*3-1:0]   fe_emit_msz_w;
    logic [EMIT_W*3-1:0]   fe_emit_aux_w;
    logic [EMIT_W-1:0]     fe_emit_uimm_w;
    logic [EMIT_W-1:0]     fe_emit_amo_w;
    logic [EMIT_W-1:0]     fe_emit_aq_w;
    logic [EMIT_W-1:0]     fe_emit_rl_w;
    logic [EMIT_W-1:0]     fe_emit_ztso_w;
    logic [EMIT_W-1:0]     fe_emit_mmio_w;
    logic [EMIT_W-1:0]     fe_emit_linmem_w;
    logic [EMIT_W-1:0]     fe_emit_bok_w;
    logic [EMIT_W-1:0]     fe_emit_ext_w;
    logic [EMIT_W-1:0]     fe_emit_waux_w;
    logic [EMIT_W-1:0]     fe_emit_raux_w;
    logic [EMIT_W-1:0]     fe_emit_f0_w;
    logic [EMIT_W-1:0]     fe_emit_f1_w;
    logic [EMIT_W-1:0]     fe_emit_mf_w;
    logic [EMIT_W-1:0]     fe_emit_ml_w;
    logic [EMIT_W-1:0]     fe_emit_sa_w;
    logic [EMIT_W*4-1:0]   fe_emit_glen_w;
    logic                  fe_trap_valid_w;
    logic                  fe_oob_trap_w;
    logic [7:0]            fe_trap_code_w;
    logic [63:0]           fe_trap_pc_w;
    logic [63:0]           fe_trap_tval_w;

    // Wave 18B O4 + Wave 20A Power OI-3: Hardware-Gated 2-Cycle Cold-Path MCP Phase Divider
    // Gates `cold_phase_q` / `cold_tick_c` and clamps `fetch_bytes_i` to 0 whenever
    // `native_bypass_o || (use_uc_c && !cold_pipe_busy_c)` (while keeping cfg/xcmd/flush/
    // quiesce/lifecycle events functional!) — eliminates 50% idle cold-path toggling while
    // strictly guaranteeing `!(cold_tick_c && prev_cold_tick)` under `COLD_MCP2_EN=1`!
    logic       cold_phase_q;
    logic [1:0] cold_cfg_tail_q;
    logic       cold_cfg_or_xcmd_c;
    logic       cold_tick_c;
    logic       cold_step_c;
    logic       cold_ctrl_evt_c;
    logic       cold_pipe_busy_c;
    logic       cold_data_need_c;
    logic       cold_want_c;
    logic       cold_fetch_en_c;
    logic       cold_clk_w;
    logic       ciso_hold_c;
    logic       ciso_has_valid_w;
    logic       ciso_status_trap_w;
    logic       uoc_s2_busy_q;
    logic       cold_uoc_block_c;
    logic       pend_flush_q;
    logic       pend_rb_q;
    logic       pend_rb_arch_q;
    logic [CKPT_W-1:0] pend_rb_id_q;
    logic       pend_fence_i_q;
    logic       pend_coh_inv_q;
    logic [63:0] pend_coh_addr_q;
    logic       pend_linmem_we_q;
    logic       pend_arch_commit_q;
    logic       pend_ckpt_save_q;
    logic [CKPT_W-1:0] pend_ckpt_id_q;
    logic       eff_base_flush_c;
    logic       eff_base_rb_v_c;
    logic       eff_base_rb_arch_c;
    logic [CKPT_W-1:0] eff_base_rb_id_c;
    logic       eff_base_fence_i_c;
    logic       eff_base_coh_v_c;
    logic [63:0] eff_base_coh_addr_c;
    logic       eff_base_linmem_we_c;
    logic       eff_base_arch_commit_c;
    logic       eff_base_ckpt_save_c;
    logic [CKPT_W-1:0] eff_base_ckpt_id_c;
    logic       guest_uc_ustate_we_c;
    logic       guest_uc_ustate_pend_q;
    logic [7:0] guest_uc_ustate_wdata_q;
    logic       guest_uc_sp_we_c;
    logic       guest_uc_sp_pend_q;
    logic [4:0] guest_uc_sp_wdata_q;
    logic       guest_uc_hit_fire_c /* verilator public_flat_rd */;
    logic       guest_uc_sp_hit_fire_c;
    logic [7:0] eff_cur_parse_ustate_c;
    logic [4:0] eff_cur_sp_c;
    logic [7:0] uoc_ustate_exit_w;
    logic [7:0] base_parse_ustate_w;
    logic [7:0] base_s1_ustate_ent_w;
    logic [7:0] base_s1_ustate_ext_w;

    assign cold_guest_active_c    = !native_bypass_o || (|warm_guest_tail_q);
    assign eff_base_flush_c       = (cold_guest_active_c && flush_i)          || pend_flush_q;
    assign eff_base_rb_v_c        = (cold_guest_active_c && rollback_valid_i) || pend_rb_q;
    assign eff_base_rb_arch_c     = (cold_guest_active_c && rollback_valid_i) ? rollback_to_arch_i : pend_rb_arch_q;
    assign eff_base_rb_id_c       = (cold_guest_active_c && rollback_valid_i) ? rollback_ckpt_id_i : pend_rb_id_q;
    assign eff_base_fence_i_c     = fence_i_i        || pend_fence_i_q;
    assign eff_base_coh_v_c       = coh_inv_valid_i  || pend_coh_inv_q;
    assign eff_base_coh_addr_c    = coh_inv_valid_i  ? coh_inv_addr_i     : pend_coh_addr_q;
    assign eff_base_linmem_we_c   = linmem_cfg_we_i  || pend_linmem_we_q;
    assign eff_base_arch_commit_c = (cold_guest_active_c && arch_commit_i)    || pend_arch_commit_q;
    assign eff_base_ckpt_save_c   = (cold_guest_active_c && ckpt_save_i)      || pend_ckpt_save_q;
    assign eff_base_ckpt_id_c     = (cold_guest_active_c && ckpt_save_i)      ? ckpt_save_id_i     : pend_ckpt_id_q;

    assign guest_uc_ustate_we_c = guest_uc_ustate_pend_q;
    assign guest_uc_sp_we_c     = guest_uc_sp_pend_q;
    assign cold_cfg_or_xcmd_c   = cfg_valid_i || (|cold_cfg_tail_q) || base_m2_wbq_busy_w ||
                                  xcmd_valid_i || (pack_state_o == PACK_QUIESCING);
    assign cold_ctrl_evt_c  = cold_cfg_or_xcmd_c || eff_base_flush_c ||
                              eff_base_linmem_we_c || eff_base_fence_i_c || eff_base_coh_v_c ||
                              eff_base_ckpt_save_c || eff_base_arch_commit_c || eff_base_rb_v_c ||
                              (cold_guest_active_c && cstack_cmd_valid_i) ||
                              guest_uc_ustate_we_c || guest_uc_sp_we_c;
    assign cold_pipe_busy_c = macro_inflight_o || base_pre_emit_busy_w ||
                              (EFF_COLD_MCP2_EN ? (ciso_has_valid_w || ciso_status_trap_w)
                                                : ((|fe_emit_valid_w) || fe_trap_valid_w));
    assign cold_data_need_c = !WARM_ONLY_EN && !native_bypass_o && (!cold_uoc_block_c || cold_pipe_busy_c);
    assign cold_want_c      = cold_data_need_c || cold_ctrl_evt_c;
    assign cold_tick_c      = EFF_COLD_MCP2_EN
                              ? (cold_phase_q && cold_want_c && !cold_cfg_or_xcmd_c &&
                                 !(uoc_s2_busy_q && cold_pipe_busy_c))
                              : cold_want_c;
    assign cold_step_c      = cold_tick_c || cold_cfg_or_xcmd_c;
    assign cold_fetch_en_c  = !WARM_ONLY_EN && fetch_valid_i && !native_bypass_o && !cold_uoc_block_c &&
                              !guest_uc_ustate_pend_q && !guest_uc_sp_pend_q && cold_tick_c;

    // Root Warm-Domain Hardware Clock Gate (`CKGTX2_9TSVT` under `SYNTH_ICSPROUT55`):
    // Eliminates ~99% of `u_cvm_fe` idle clock toggles when running native RVA23 (`mode_key_i == 0`
    // && `!native_uoc_en_i`) while waking instantaneously on any cfg/xcmd/coherence/mode-entry event.
    always_ff @(posedge clk_i) begin : ff_warm_gate_tail
        if (!rst_n_i) begin
            warm_guest_tail_q <= 2'b11;
            warm_act_tail_q   <= 1'b1;
        end else begin
            warm_guest_tail_q <= {warm_guest_tail_q[0], ((mode_key_i != 8'd0) || native_uoc_en_i)};
            warm_act_tail_q   <= cfg_valid_i || xcmd_valid_i || (|cold_cfg_tail_q) ||
                                 base_m2_wbq_busy_w || (pack_state_o == PACK_QUIESCING) ||
                                 fence_i_i || uoc_inv_all_i || coh_inv_valid_i || uoc_scrub_busy_w ||
                                 linmem_cfg_we_i || uoc_rf_valid_i || l2_warm_wake_c ||
                                 ext_state_sync_we_i || call_push_i || call_pop_i;
        end
    end

    assign warm_clk_en_c = !rst_n_i || (mode_key_i != 8'd0) || native_uoc_en_i ||
                           (|warm_guest_tail_q) || warm_act_tail_q ||
                           cold_want_c || fence_i_i || uoc_inv_all_i || coh_inv_valid_i || uoc_scrub_busy_w ||
                           linmem_cfg_we_i || uoc_rf_valid_i || l2_warm_wake_c ||
                           ext_state_sync_we_i || call_push_i || call_pop_i ||
                           af_active_q || af_commit_q || uoc_s2_busy_q;

    if (!WARM_ONLY_EN) begin : g_warm_icg
        mosaic_icg u_icg_warm_root (
            .clk_i     (clk_i),
            .en_i      (warm_clk_en_c),
            .test_en_i (1'b0),
            .gclk_o    (warm_clk_w)
        );
    end else begin : g_no_warm_icg
        assign warm_clk_w = clk_i;
    end

    always_ff @(posedge warm_clk_w) begin : ff_cold_mcp2
        if (!rst_n_i) begin
            cold_phase_q       <= 1'b0;
            cold_cfg_tail_q    <= 2'b00;
            pend_flush_q       <= 1'b0;
            pend_rb_q          <= 1'b0;
            pend_rb_arch_q     <= 1'b0;
            pend_rb_id_q       <= '0;
            pend_fence_i_q     <= 1'b0;
            pend_coh_inv_q     <= 1'b0;
            pend_coh_addr_q    <= 64'd0;
            pend_linmem_we_q   <= 1'b0;
            pend_arch_commit_q <= 1'b0;
            pend_ckpt_save_q   <= 1'b0;
            pend_ckpt_id_q     <= '0;
        end else begin
            cold_cfg_tail_q <= {cold_cfg_tail_q[0],
                                (cfg_valid_i || xcmd_valid_i || (pack_state_o == PACK_QUIESCING))};
            if (EFF_COLD_MCP2_EN) begin
                if (cold_cfg_or_xcmd_c || ciso_hold_c || (uoc_s2_busy_q && cold_pipe_busy_c) || !cold_want_c) begin
                    cold_phase_q <= 1'b0;
                end else begin
                    cold_phase_q <= ~cold_phase_q;
                end
            end else begin
                cold_phase_q <= 1'b1;
            end

            if (cold_step_c) begin
                pend_flush_q       <= 1'b0;
                pend_rb_q          <= 1'b0;
                pend_fence_i_q     <= 1'b0;
                pend_coh_inv_q     <= 1'b0;
                pend_linmem_we_q   <= 1'b0;
                pend_arch_commit_q <= 1'b0;
                pend_ckpt_save_q   <= 1'b0;
            end else begin
                if (cold_guest_active_c && flush_i) pend_flush_q <= 1'b1;
                if (cold_guest_active_c && rollback_valid_i) begin
                    pend_rb_q      <= 1'b1;
                    pend_rb_arch_q <= rollback_to_arch_i;
                    pend_rb_id_q   <= rollback_ckpt_id_i;
                end
                if (fence_i_i)        pend_fence_i_q     <= 1'b1;
                if (coh_inv_valid_i) begin
                    pend_coh_inv_q  <= 1'b1;
                    pend_coh_addr_q <= coh_inv_addr_i;
                end
                if (linmem_cfg_we_i)  pend_linmem_we_q   <= 1'b1;
                if (cold_guest_active_c && arch_commit_i) pend_arch_commit_q <= 1'b1;
                if (cold_guest_active_c && ckpt_save_i) begin
                    pend_ckpt_save_q <= 1'b1;
                    pend_ckpt_id_q   <= ckpt_save_id_i;
                end
            end
        end
    end

    // Glitch-free hardware ICG (`CKGTX2_9TSVT` under `SYNTH_ICSPROUT55`) for `/2` cold-path clock
    if (EFF_COLD_MCP2_EN && !WARM_ONLY_EN) begin : g_cold_icg
        mosaic_icg u_icg_cold (
            .clk_i     (clk_i),
            .en_i      (!rst_n_i || cold_step_c),
            .test_en_i (1'b0),
            .gclk_o    (cold_clk_w)
        );
    end else begin : g_no_cold_icg
        assign cold_clk_w = clk_i;
    end

`ifdef FORMAL
    logic f_cold_tick_prev_q;
    always_ff @(posedge clk_i) begin
        if (!rst_n_i) f_cold_tick_prev_q <= 1'b0;
        else          f_cold_tick_prev_q <= cold_tick_c;
    end
    always_comb begin
        if (EFF_COLD_MCP2_EN && rst_n_i) begin
            assert (!(cold_tick_c && f_cold_tick_prev_q));
        end
    end
`endif

    // ARCH-P0-04 + Wave 25 Live Guest SYNC_UOC_RD:
    // Native RVA23 0-cycle bypass stays full EMIT_W-wide when native_uoc_en_i==0.
    // Under SYNC_UOC_RD==1, holds Stage-2 hit bundle cleanly when out_ready_i==0 or uoc_lk_hold_i==1.
        if (SYNC_UOC_RD) begin : g_sync_nat_uoc_align
            logic                 nat_s2_mode_q;
            logic [EMIT_W-1:0]    nat_s2_valid_q;
            logic [EMIT_W*64-1:0] nat_s2_pc_q;
            logic [EMIT_W*32-1:0] nat_s2_insn_q;
            logic [63:0]          uoc_s2_lk_pc_q;

            // W25-Perf #688 Cone 3: Drive Stage-1/Stage-2 hold (`nat_s2_hold_c -> i_uop_cache.lk_hold_i`)
            // purely from registered `uc_fast_tag_hit_w` (~1.8 ns SS, zero `u_sram_256x128/Q` inputs!).
            assign nat_s2_hold_c = uoc_lk_hold_i ||
                                   (!out_ready_i &&
                                    (native_uoc_mode_c ? ((|nat_s2_valid_q) || uc_fast_tag_hit_w)
                                                       : (uc_fast_tag_hit_w && !uoc_s2_squash_i)));

            always_ff @(posedge warm_clk_w) begin : ff_nat_s2_align
                if (!rst_n_i) begin
                    nat_s2_mode_q  <= 1'b0;
                    nat_s2_valid_q <= '0;
                    nat_s2_pc_q    <= '0;
                    nat_s2_insn_q  <= '0;
                    uoc_s2_lk_pc_q <= 64'd0;
                end else if (flush_i || rollback_valid_i) begin
                    nat_s2_mode_q  <= 1'b0;
                    nat_s2_valid_q <= '0;
                    uoc_s2_lk_pc_q <= 64'd0;
                end else if (!nat_s2_hold_c) begin
                    nat_s2_mode_q  <= native_uoc_mode_c;
                    nat_s2_valid_q <= native_uoc_mode_c ? native_valid_i : '0;
                    if (native_uoc_mode_c && (|native_valid_i)) begin
                        nat_s2_pc_q   <= native_pc_i;
                        nat_s2_insn_q <= native_insn_i;
                    end
                    if (eff_uoc_lk_valid_c) begin
                        uoc_s2_lk_pc_q <= eff_uoc_lk_pc_c;
                    end
                end
            end

            assign uoc_hit_pc_c       = uoc_s2_lk_pc_q;
            assign native_ready_o     = !(native_uoc_mode_c && nat_s2_hold_c);
            assign native_uoc_hit_o   = native_bypass_o && nat_s2_mode_q && uc_fast_tag_hit_w &&
                                        !flush_i && !rollback_valid_i;
            assign native_uoc_miss_o  = native_bypass_o && nat_s2_mode_q && !uc_fast_tag_hit_w &&
                                        !flush_i && !rollback_valid_i && (|nat_s2_valid_q);
            assign native_out_valid_o = !native_bypass_o ? '0
                                      : (!native_uoc_en_i ? native_valid_i
                                         : ((!flush_i && !rollback_valid_i && !native_uoc_hit_o) ? nat_s2_valid_q : '0));
            assign native_out_pc_o    = !native_bypass_o ? '0
                                      : (!native_uoc_en_i ? native_pc_i
                                         : ((!flush_i && !rollback_valid_i && !native_uoc_hit_o) ? nat_s2_pc_q : '0));
            assign native_out_insn_o  = !native_bypass_o ? '0
                                      : (!native_uoc_en_i ? native_insn_i
                                         : ((!flush_i && !rollback_valid_i && !native_uoc_hit_o) ? nat_s2_insn_q : '0));
        end else begin : g_comb_nat_uoc_align
            assign nat_s2_hold_c      = 1'b0;
            assign uoc_hit_pc_c       = eff_uoc_lk_pc_c;
            assign native_ready_o     = 1'b1;
            assign native_uoc_hit_o   = native_uoc_mode_c && uc_fast_tag_hit_w;
            assign native_uoc_miss_o  = native_uoc_mode_c && !uc_fast_tag_hit_w && (|native_valid_i);
            assign native_out_valid_o = (native_bypass_o && !native_uoc_hit_o) ? native_valid_i : '0;
            assign native_out_pc_o    = (native_bypass_o && !native_uoc_hit_o) ? native_pc_i    : '0;
            assign native_out_insn_o  = (native_bypass_o && !native_uoc_hit_o) ? native_insn_i  : '0;
        end

    // Cold i_base_fe outputs (width EFF_COLD_EMIT_W, cleanly zero-padded to EMIT_W for warm mux/fill_buf)
    logic [EFF_COLD_EMIT_W-1:0]     c_emit_valid_w;
    logic [EFF_COLD_EMIT_W*3-1:0]   c_emit_class_w;
    logic [EFF_COLD_EMIT_W*2-1:0]   c_emit_domain_w;
    logic [EFF_COLD_EMIT_W*6-1:0]   c_emit_rd_w;
    logic [EFF_COLD_EMIT_W*6-1:0]   c_emit_rs1_w;
    logic [EFF_COLD_EMIT_W*6-1:0]   c_emit_rs2_w;
    logic [EFF_COLD_EMIT_W*6-1:0]   c_emit_rs3_w;
    logic [EFF_COLD_EMIT_W*64-1:0]  c_emit_imm_w;
    logic [EFF_COLD_EMIT_W*64-1:0]  c_emit_pc_w;
    logic [EFF_COLD_EMIT_W*6-1:0]   c_emit_op_w;
    logic [EFF_COLD_EMIT_W*3-1:0]   c_emit_msz_w;
    logic [EFF_COLD_EMIT_W*3-1:0]   c_emit_aux_w;
    logic [EFF_COLD_EMIT_W-1:0]     c_emit_uimm_w;
    logic [EFF_COLD_EMIT_W-1:0]     c_emit_amo_w;
    logic [EFF_COLD_EMIT_W-1:0]     c_emit_aq_w;
    logic [EFF_COLD_EMIT_W-1:0]     c_emit_rl_w;
    logic [EFF_COLD_EMIT_W-1:0]     c_emit_ztso_w;
    logic [EFF_COLD_EMIT_W-1:0]     c_emit_mmio_w;
    logic [EFF_COLD_EMIT_W-1:0]     c_emit_linmem_w;
    logic [EFF_COLD_EMIT_W-1:0]     c_emit_bok_w;
    logic [EFF_COLD_EMIT_W-1:0]     c_emit_ext_w;
    logic [EFF_COLD_EMIT_W-1:0]     c_emit_waux_w;
    logic [EFF_COLD_EMIT_W-1:0]     c_emit_raux_w;
    logic [EFF_COLD_EMIT_W-1:0]     c_emit_f0_w;
    logic [EFF_COLD_EMIT_W-1:0]     c_emit_f1_w;
    logic [EFF_COLD_EMIT_W-1:0]     c_emit_mf_w;
    logic [EFF_COLD_EMIT_W-1:0]     c_emit_ml_w;
    logic [EFF_COLD_EMIT_W-1:0]     c_emit_sa_w;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [EFF_COLD_EMIT_W*6-1:0]   base_ext_glen_vec_w;
    /* verilator lint_on UNUSEDSIGNAL */

    always_comb begin : comb_cold_widen
        fe_emit_valid_w  = '0; fe_emit_class_w  = '0; fe_emit_domain_w = '0;
        fe_emit_rd_w     = '0; fe_emit_rs1_w    = '0; fe_emit_rs2_w    = '0;
        fe_emit_rs3_w    = '0; fe_emit_imm_w    = '0; fe_emit_pc_w     = '0;
        fe_emit_op_w     = '0; fe_emit_msz_w    = '0; fe_emit_aux_w    = '0;
        fe_emit_uimm_w   = '0; fe_emit_amo_w    = '0; fe_emit_aq_w     = '0;
        fe_emit_rl_w     = '0; fe_emit_ztso_w   = '0; fe_emit_mmio_w   = '0;
        fe_emit_linmem_w = '0; fe_emit_bok_w    = '0; fe_emit_ext_w    = '0;
        fe_emit_waux_w   = '0; fe_emit_raux_w   = '0; fe_emit_f0_w     = '0;
        fe_emit_f1_w     = '0; fe_emit_mf_w     = '0; fe_emit_ml_w     = '0;
        fe_emit_sa_w     = '0; fe_emit_glen_w   = '0;
        fe_emit_valid_w[0 +: EFF_COLD_EMIT_W]     = c_emit_valid_w;
        fe_emit_class_w[0 +: EFF_COLD_EMIT_W*3]   = c_emit_class_w;
        fe_emit_domain_w[0 +: EFF_COLD_EMIT_W*2]  = c_emit_domain_w;
        fe_emit_rd_w[0 +: EFF_COLD_EMIT_W*6]      = c_emit_rd_w;
        fe_emit_rs1_w[0 +: EFF_COLD_EMIT_W*6]     = c_emit_rs1_w;
        fe_emit_rs2_w[0 +: EFF_COLD_EMIT_W*6]     = c_emit_rs2_w;
        fe_emit_rs3_w[0 +: EFF_COLD_EMIT_W*6]     = c_emit_rs3_w;
        fe_emit_imm_w[0 +: EFF_COLD_EMIT_W*64]    = c_emit_imm_w;
        fe_emit_pc_w[0 +: EFF_COLD_EMIT_W*64]     = c_emit_pc_w;
        fe_emit_op_w[0 +: EFF_COLD_EMIT_W*6]      = c_emit_op_w;
        fe_emit_msz_w[0 +: EFF_COLD_EMIT_W*3]     = c_emit_msz_w;
        fe_emit_aux_w[0 +: EFF_COLD_EMIT_W*3]     = c_emit_aux_w;
        fe_emit_uimm_w[0 +: EFF_COLD_EMIT_W]      = c_emit_uimm_w;
        fe_emit_amo_w[0 +: EFF_COLD_EMIT_W]       = c_emit_amo_w;
        fe_emit_aq_w[0 +: EFF_COLD_EMIT_W]        = c_emit_aq_w;
        fe_emit_rl_w[0 +: EFF_COLD_EMIT_W]        = c_emit_rl_w;
        fe_emit_ztso_w[0 +: EFF_COLD_EMIT_W]      = c_emit_ztso_w;
        fe_emit_mmio_w[0 +: EFF_COLD_EMIT_W]      = c_emit_mmio_w;
        fe_emit_linmem_w[0 +: EFF_COLD_EMIT_W]    = c_emit_linmem_w;
        fe_emit_bok_w[0 +: EFF_COLD_EMIT_W]       = c_emit_bok_w;
        fe_emit_ext_w[0 +: EFF_COLD_EMIT_W]       = c_emit_ext_w;
        fe_emit_waux_w[0 +: EFF_COLD_EMIT_W]      = c_emit_waux_w;
        fe_emit_raux_w[0 +: EFF_COLD_EMIT_W]      = c_emit_raux_w;
        fe_emit_f0_w[0 +: EFF_COLD_EMIT_W]        = c_emit_f0_w;
        fe_emit_f1_w[0 +: EFF_COLD_EMIT_W]        = c_emit_f1_w;
        fe_emit_mf_w[0 +: EFF_COLD_EMIT_W]        = c_emit_mf_w;
        fe_emit_ml_w[0 +: EFF_COLD_EMIT_W]        = c_emit_ml_w;
        fe_emit_sa_w[0 +: EFF_COLD_EMIT_W]        = c_emit_sa_w;
        fe_emit_glen_w[0 +: EFF_COLD_EMIT_W*4]    = base_ext_glen_vec_w[0 +: EFF_COLD_EMIT_W*4];
    end

    logic                      base_fetch_ready_w;
    logic [SP_W-1:0]           base_sp_depth_w;
    logic [31:0]               base_duc_miss_ctr_w;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [EFF_COLD_EMIT_W*64-1:0]  base_ext_pc_vec_w;
    logic [EFF_COLD_EMIT_W*64-1:0]  base_omni_ext_vec_w;
    logic [EFF_COLD_EMIT_W*64-1:0]  base_ext_end_pc_vec_w;
    logic [EFF_COLD_EMIT_W-1:0]     base_step_valid_vec_w;
    logic [EFF_COLD_EMIT_W-1:0]     base_drain_busy_vec_w;
    logic [EFF_COLD_EMIT_W-1:0]     base_need_more_vec_w;
    logic [EFF_COLD_EMIT_W-1:0]     base_in_prog_vec_w;
    /* verilator lint_on UNUSEDSIGNAL */
    logic                     fe_step_valid_w;
    logic [63:0]              fe_end_pc_w;
    logic                     iso_step_valid_w;
    logic [63:0]              iso_end_pc_w;
    logic                     cold_no_cache_s1_q;
    logic                     iso_no_cache_w;
    logic [EMIT_W*4-1:0]      iso_emit_glen_w;
    assign fetch_ready_o = base_fetch_ready_w && !cold_uoc_block_c &&
                           !guest_uc_ustate_pend_q && !guest_uc_sp_pend_q && cold_tick_c;

    /* verilator lint_off PINCONNECTEMPTY */
    mosaic_chimera_v2_fe #(
        .EMIT_W               (EFF_COLD_EMIT_W),
        .LUT_ENTRIES          (LUT_ENTRIES),
        .CAM_ENTRIES          (EFF_CAM_ENTRIES),
        .PROG_ENTRIES         (EFF_PROG_ENTRIES),
        .TPL_DEPTH            (EFF_TPL_DEPTH),
        .CBC_ENTRIES          (CBC_ENTRIES),
        .STACK_DEPTH          (STACK_DEPTH),
        .LOCAL_DEPTH          (LOCAL_DEPTH),
        .CSTACK_DEPTH         (CSTACK_DEPTH),
        .CKPT_N               (CKPT_N),
        .POD_HOOKS_EN         (1'b0),
        .TPL_XOR_COMPACT      (USE_ICS55_HARD_SRAM ? 1'b0 : TPL_XOR_COMPACT),
        .LUT_XOR_COMPACT      (LUT_XOR_COMPACT),
        .DUC_EN               (EFF_DUC_EN),
        .CAM_MATCH_W          (CAM_MATCH_W),
        .CAM_SEQ_SRAM         (EFF_CAM_SEQ_SRAM),
        .EXT_STREAM_STATUS_EN (1'b1),
        .OMNI_EN              (OMNI_EN),
        .USE_ICS55_HARD_SRAM  (USE_ICS55_HARD_SRAM),
        .WARM_ONLY_EN         (WARM_ONLY_EN),
        .COLD_SHADOW_BANK_EN  (COLD_SHADOW_BANK_EN)
    ) i_base_fe (
            .clk_i                    (cold_clk_w),
            .rst_n_i                  (rst_n_i),
            .mode_key_i               (mode_key_i),
            .hw_caps_i                (hw_caps_i),
            .flush_i                  (eff_base_flush_c),
            .out_ready_i              (EFF_COLD_MCP2_EN ? !ciso_has_valid_w
                                                        : (out_ready_i && !use_uc_c && !uc_eff_any_oob_c)),
            .canon_rat_en_i           (uoc_canon_rat_en_i),
            .addr_mem_fuse_en_i       (addr_mem_fuse_en_i),
            .cold_en_i                (cold_step_c),
            .omni_cfg_i               (omni_cfg_i),
            .vreg_base_pa_i           (vreg_base_pa_i),
            .ustate_ext_we_i          (guest_uc_ustate_we_c),
            .ustate_ext_wdata_i       (guest_uc_ustate_wdata_q),
            .sp_ext_we_i              (guest_uc_sp_we_c),
            .sp_ext_wdata_i           (guest_uc_sp_wdata_q[SP_W-1:0]),
            .cfg_lock_i               (cfg_lock_i),
            .ext_rat_en_i             (ext_rat_en_i),
            .native_valid_i           (native_valid_i[0 +: EFF_COLD_EMIT_W]),
            .native_ready_o           (),
            .native_pc_i              (native_pc_i[0 +: EFF_COLD_EMIT_W*64]),
            .native_insn_i            (native_insn_i[0 +: EFF_COLD_EMIT_W*32]),
            .native_out_valid_o       (),
            .native_out_pc_o          (),
            .native_out_insn_o        (),
            .cfg_valid_i              (cfg_valid_i),
            .cfg_ready_o              (cfg_ready_o),
            .cfg_op_i                 (cfg_op_i),
            .cfg_idx_i                (cfg_idx_i),
            .cfg_subword_i            (cfg_subword_i),
            .cfg_data_i               (cfg_data_i),
            .cfg_reject_o             (cfg_reject_o),
            .xcmd_valid_i             (xcmd_valid_i),
            .xcmd_ready_o             (xcmd_ready_o),
            .xcmd_op_i                (xcmd_op_i),
            .xcmd_arg_i               (xcmd_arg_i),
            .xcmd_ok_o                (xcmd_ok_o),
            .xcmd_reject_o            (xcmd_reject_o),
            .xcmd_fault_code_o        (xcmd_fault_code_o),
            .linmem_cfg_we_i          (eff_base_linmem_we_c),
            .linmem_cfg_en_i          (linmem_cfg_en_i),
            .linmem_base_i            (linmem_base_i),
            .linmem_limit_i           (linmem_limit_i),
            .fence_i_i                (eff_base_fence_i_c),
            .coh_inv_valid_i          (eff_base_coh_v_c),
            .coh_inv_addr_i           (eff_base_coh_addr_c),
            .ckpt_save_i              (eff_base_ckpt_save_c),
            .ckpt_save_id_i           (eff_base_ckpt_id_c),
            .arch_commit_i            (eff_base_arch_commit_c),
            .rollback_valid_i         (eff_base_rb_v_c),
            .rollback_to_arch_i       (eff_base_rb_arch_c),
            .rollback_ckpt_id_i       (eff_base_rb_id_c),
            .fetch_valid_i            (cold_fetch_en_c),
            .fetch_ready_o            (base_fetch_ready_w),
            .fetch_pc_i               (fetch_pc_i),
            .fetch_bytes_i            (cold_fetch_en_c ? fetch_bytes_i : 128'd0),
            .fetch_valid_bytes_i      (cold_fetch_en_c ? fetch_valid_bytes_i : 5'd0),
            .fetch_asid_i             (fetch_asid_i),
            .fetch_phys_page_i        (fetch_phys_page_i),
            .fetch_code_gen_i         (fetch_code_gen_i),
            .fetch_exec_perm_ok_i     (fetch_exec_perm_ok_i),
            .fetch_bundle_flush_i     (fetch_bundle_flush_i),
            .fetch_linmem_addr_i      (fetch_linmem_addr_i),
            .fetch_consumed_valid_o   (fetch_consumed_valid_o),
            .fetch_consumed_bytes_o   (fetch_consumed_bytes_o),
            .fetch_consumed_ops_o     (fetch_consumed_ops_o),
            .fetch_duc_hit_o          (),
            .cstack_cmd_valid_i       (cstack_cmd_valid_i),
            .cstack_cmd_op_i          (cstack_cmd_op_i),
            .cstack_cmd_depth_i       (cstack_cmd_depth_i),
            .cstack_cmd_cond_i        (cstack_cmd_cond_i),
            .cstack_cmd_taken_i       (cstack_cmd_taken_i),
            .cstack_cmd_arity_i       (cstack_cmd_arity_i),
            .cstack_cmd_cont_pc_i     (cstack_cmd_cont_pc_i),
            .cstack_cmd_end_pc_i      (cstack_cmd_end_pc_i),
            .cstack_br_fence_en_i     (cstack_br_fence_en_i),
            .cstack_br_pend_i         (cstack_br_pend_i),
            .wcf_br_pend_i            (wcf_br_pend_i),
            .emit_valid_o             (c_emit_valid_w),
            .emit_class_o             (c_emit_class_w),
            .emit_domain_o            (c_emit_domain_w),
            .emit_rd_o                (c_emit_rd_w),
            .emit_rs1_o               (c_emit_rs1_w),
            .emit_rs2_o               (c_emit_rs2_w),
            .emit_rs3_o               (c_emit_rs3_w),
            .emit_imm_o               (c_emit_imm_w),
            .emit_pc_o                (c_emit_pc_w),
            .emit_op_o                (c_emit_op_w),
            .emit_mem_size_o          (c_emit_msz_w),
            .emit_use_imm_o           (c_emit_uimm_w),
            .emit_is_amo_o            (c_emit_amo_w),
            .emit_amo_aq_o            (c_emit_aq_w),
            .emit_amo_rl_o            (c_emit_rl_w),
            .emit_ztso_o              (c_emit_ztso_w),
            .emit_is_mmio_o           (c_emit_mmio_w),
            .emit_is_linmem_o         (c_emit_linmem_w),
            .emit_bounds_ok_o         (c_emit_bok_w),
            .emit_is_ext_alu_o        (c_emit_ext_w),
            .emit_wr_aux6_o           (c_emit_waux_w),
            .emit_rd_aux6_o           (c_emit_raux_w),
            .emit_op_flag0_o          (c_emit_f0_w),
            .emit_op_flag1_o          (c_emit_f1_w),
            .emit_aux_ctrl_o          (c_emit_aux_w),
            .emit_macro_first_o       (c_emit_mf_w),
            .emit_macro_last_o        (c_emit_ml_w),
            .emit_store_auth_o        (c_emit_sa_w),
            .cstack_br_valid_o        (cstack_br_valid_o),
            .cstack_br_target_o       (cstack_br_target_o),
            .cstack_br_saved_sp_o     (),
            .cstack_br_kind_o         (),
            .cstack_br_arity_o        (),
            .cstack_sp_o              (cstack_sp_o),
            .cstack_arch_sp_o         (),
            .cstack_ckpt_valid_o      (),
            .cstack_trap_o            (),
            .cstack_trap_code_o       (),
            .native_bypass_o          (native_bypass_o),
            .pack_state_o             (pack_state_o),
            .staged_state_o           (fe_staged_state_w),
            .active_valid_o           (fe_active_valid_w),
            .active_pack_hash_o       (pack_hash_o),
            .decode_epoch_o           (decode_epoch_o),
            .chimera_entered_o        (chimera_entered_o),
            .freeze_admission_o       (),
            .pack_req_ztso_o          (fe_pack_req_ztso_w),
            .ztso_en_o                (ztso_en_o),
            .macro_inflight_o         (macro_inflight_o),
            .macro_open_o             (),
            .oob_trap_o               (fe_oob_trap_w),
            .trap_valid_o             (fe_trap_valid_w),
            .trap_code_o              (fe_trap_code_w),
            .trap_pc_o                (fe_trap_pc_w),
            .trap_tval_o              (fe_trap_tval_w),
            .sp_depth_o               (base_sp_depth_w),
            .arch_sp_depth_o          (),
            .tos_reg_o                (),
            .ckpt_valid_o             (),
            .linmem_en_o              (fe_linmem_en_w),
            .linmem_base_o            (fe_linmem_base_w),
            .linmem_limit_o           (fe_linmem_limit_w),
            .o_duc_hit_ctr_o          (o_duc_hit_ctr_o),
            .o_duc_miss_ctr_o         (base_duc_miss_ctr_w),
            .o_duc_inv_ctr_o          (),
            .o_parse_cam_hit_ctr_o    (),
            .o_parse_vm_accept_ctr_o  (),
            .o_parse_reject_ctr_o     (),
            .o_guest_op_ctr_o         (o_guest_op_ctr_o),
            .o_emit_uop_ctr_o         (o_emit_uop_ctr_o),
            .o_fold_ctr_o             (o_fold_ctr_o),
            .o_oob_trap_ctr_o         (),
            .o_rollback_ctr_o         (),
            .o_cstack_push_ctr_o      (),
            .o_cstack_pop_ctr_o       (),
            .o_cstack_rb_ctr_o        (),
            .o_superblock_ctr_o       (),
            .f_cstack_ckpt_sp_o       (),
            .f_emit_s1_valid_o        (),
            .f_emit_s1_tpl_ok_o       (),
            .f_emit_s1_tpl_rdata_o    (),
            .f_emit_s1_f0_o           (),
            .f_emit_s1_f1_o           (),
            .f_emit_stack_rat_o       (f_emit_stack_rat_o),
            .f_emit_arch_rat_o        (),
            .f_emit_ckpt_sp_o         (),
            .f_ctrl_cfg_clear_all_o   (),
            .f_ctrl_linmem_guard_en_o (fe_linmem_guard_en_w),
            .f_fe_fault_valid_o       (),
            .pod_quiesce_flush_i      (1'b0),
            .pod_fused_host_i         (1'b0),
            .pod_fused_peer_i         (1'b0),
            .pod_host_fire_s0_i       (1'b0),
            .pod_host_fire_s1_i       (1'b0),
            .pod_peer_pop_ready_i     (1'b0),
            .sp_base_i                ('0),
            .pod_peer_in_valid_i      ('0),
            .pod_peer_in_tpl_id_i     ('0),
            .pod_peer_in_pc_i         ('0),
            .pod_peer_in_len_i        ('0),
            .pod_peer_in_f0_i         ('0),
            .pod_peer_in_f1_i         ('0),
            .sp_delta_o               (),
            .pod_dec_valid_o          (),
            .pod_dec_tpl_id_o         (),
            .pod_dec_pc_o             (),
            .pod_dec_len_o            (),
            .pod_dec_f0_o             (),
            .pod_dec_f1_o             (base_ext_end_pc_vec_w),
            .pod_pre_emit_busy_o      (base_pre_emit_busy_w),
            .pod_emit_in_ready_o      (),
            .pod_hi_emit_valid_o      (),
            .pod_hi_emit_class_o      (),
            .pod_hi_emit_domain_o     (),
            .pod_hi_emit_rd_o         (),
            .pod_hi_emit_rs1_o        (),
            .pod_hi_emit_rs2_o        (),
            .pod_hi_emit_rs3_o        (),
            .pod_hi_emit_imm_o        (base_omni_ext_vec_w),
            .pod_hi_emit_pc_o         (base_ext_pc_vec_w),
            .pod_hi_emit_op_o         (base_ext_glen_vec_w),
            .pod_hi_emit_mem_size_o   (),
            .pod_hi_emit_use_imm_o    (),
            .pod_hi_emit_is_amo_o     (),
            .pod_hi_emit_amo_aq_o     (),
            .pod_hi_emit_amo_rl_o     (),
            .pod_hi_emit_ztso_o       (),
            .pod_hi_emit_is_mmio_o    (base_drain_busy_vec_w),
            .pod_hi_emit_is_linmem_o  (base_step_valid_vec_w),
            .pod_hi_emit_bounds_ok_o  (),
            .pod_hi_emit_is_ext_alu_o (),
            .pod_hi_emit_wr_aux6_o    (),
            .pod_hi_emit_rd_aux6_o    (),
            .pod_hi_emit_op_flag0_o   (base_need_more_vec_w),
            .pod_hi_emit_op_flag1_o   (base_in_prog_vec_w),
            .pod_hi_emit_aux_ctrl_o   (),
            .pod_hi_emit_macro_first_o(),
            .pod_hi_emit_macro_last_o (),
            .pod_hi_emit_store_auth_o (),
            .active_bank_o            (base_active_bank_w),
            .m2_wbq_busy_o            (base_m2_wbq_busy_w),
            .uoc_inv_all_o            (base_uoc_inv_all_w),
            .uoc_bank_scrub_v_o       (base_uoc_bank_scrub_v_w),
            .uoc_bank_scrub_id_o      (base_uoc_bank_scrub_id_w),
            .uoc_switch_bank_v_o      (base_uoc_switch_bank_v_w)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    assign base_parse_ustate_w = base_omni_ext_vec_w[7:0];
    assign base_s1_ustate_ent_w= base_omni_ext_vec_w[15:8];
    assign base_s1_ustate_ext_w= base_omni_ext_vec_w[23:16];
    assign fe_step_valid_w     = base_step_valid_vec_w[0];
    assign fe_end_pc_w         = base_ext_end_pc_vec_w[63:0];

    logic            base_stack_rat_canon_w;
    logic            iso_stack_rat_canon_w;
    logic            cold_chain_more_s1_q;
    logic            cold_chain_cont_s1_q;
    logic            cold_loop_more_s1_q;
    logic            cold_loop_cont_s1_q;
    logic            iso_chain_more_w;
    logic            iso_chain_cont_w;
    logic            iso_loop_more_w;
    logic            iso_loop_cont_w;
    assign base_stack_rat_canon_w = WARM_ONLY_EN ? 1'b1 : base_omni_ext_vec_w[57];
    assign cold_no_cache_s1_q     = WARM_ONLY_EN ? 1'b0 : base_omni_ext_vec_w[58];
    assign cold_chain_more_s1_q   = WARM_ONLY_EN ? 1'b0 : base_omni_ext_vec_w[59];
    assign cold_chain_cont_s1_q   = WARM_ONLY_EN ? 1'b0 : base_omni_ext_vec_w[60];
    assign cold_loop_more_s1_q    = WARM_ONLY_EN ? 1'b0 : base_omni_ext_vec_w[61];
    assign cold_loop_cont_s1_q    = WARM_ONLY_EN ? 1'b0 : base_omni_ext_vec_w[62];
    // Wave 22B + Wave 25 (#657): Post-expansion per-slot 1..15B guest length (`fe_emit_glen_w` from `i_emit`)
    // plus compact 16-entry warm UOC per-lane guest_len sideband table
    logic [15:0][EMIT_W*4-1:0] uoc_glen_tab_q;
    logic [EMIT_W*4-1:0]       af_uop_glen_q;
    logic [EMIT_W*6-1:0]       af_uop_pcoff_q;
    logic [EMIT_W*4-1:0]       uc_uop_glen_c;
    // Use live core Ztso enable (`ztso_force_i`) rather than static manifest cap bit `ztso_en_o`
    // (which is set on Wasm/JVM/CPython packs even when core `ztso_en_c == 0`).
    logic                      ztso_af_eff_c;
    assign ztso_af_eff_c = ztso_force_i;

    // Chimera v2.5 Post-Fold Native Superblock Cache + 4-Window Call-Frame Stack
    logic [EMIT_W-1:0]     uc_uop_valid_w;
    logic [EMIT_W*3-1:0]   uc_uop_cls_w;
    logic [EMIT_W*2-1:0]   uc_uop_dom_w;
    logic [EMIT_W*6-1:0]   uc_uop_rd_w;
    logic [EMIT_W*6-1:0]   uc_uop_rs1_w;
    logic [EMIT_W*6-1:0]   uc_uop_rs2_w;
    logic [EMIT_W*6-1:0]   uc_uop_rs3_w;
    logic [EMIT_W*6-1:0]   uc_uop_op_w;
    logic [EMIT_W*3-1:0]   uc_uop_msz_w;
    logic [EMIT_W*3-1:0]   uc_uop_aux_w;
    logic [EMIT_W-1:0]     uc_uop_uimm_w;
    logic [EMIT_W-1:0]     uc_uop_amo_w;
    logic [EMIT_W-1:0]     uc_uop_aq_w;
    logic [EMIT_W-1:0]     uc_uop_rl_w;
    logic [EMIT_W-1:0]     uc_uop_linmem_w;
    logic [EMIT_W-1:0]     uc_uop_bok_w;
    logic [EMIT_W-1:0]     uc_uop_oob_w;
    logic [EMIT_W-1:0]     uc_uop_f0_w;
    logic [EMIT_W-1:0]     uc_uop_f1_w;
    logic [EMIT_W-1:0]     uc_uop_ztso_w;
    logic [EMIT_W-1:0]     uc_uop_waux_w;
    logic [EMIT_W-1:0]     uc_uop_raux_w;
    logic [EMIT_W-1:0]     uc_uop_ext_w;
    logic [EMIT_W-1:0]     uc_uop_mf_w;
    logic [EMIT_W-1:0]     uc_uop_ml_w;
    logic [EMIT_W-1:0]     uc_uop_sa_w;
    logic [EMIT_W-1:0]     uc_uop_no_irq_w;
    logic [EMIT_W*6-1:0]   uc_uop_pcoff_w;
    logic [EMIT_W*64-1:0]  uc_uop_imm_w;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [31:0]           uc_inv_ctr_unused_w;
    logic [EMIT_W-1:0]     uc_oob_vec_unused_w;
    logic [EMIT_W-1:0]     uc_is_guard_unused_w;
    logic [EMIT_W-1:0]     uc_is_fold_csum_unused_w;
    /* verilator lint_on UNUSEDSIGNAL */
    assign uc_oob_vec_unused_w = uc_uop_oob_w;

    // Wave 18B P0-UOC-2: Internal Autonomous Hardware UOC Refill Accumulator (`u_uoc_fill_buf`)
    // When `uoc_auto_rf_en_i=1` and external `uoc_rf_valid_i=0`, captures cold emitted uops from
    // `i_base_fe` across a miss superblock and commits directly into `i_uop_cache.rf_*` on flush/full!
    logic                  af_open_macro_q;
    logic                  af_skip_macro_q;
    logic [63:0]           af_pc_q;
    logic [4:0]            af_sp_entry_q;
    logic [4:0]            af_sp_exit_q;
    logic [7:0]            af_ustate_ent_q;
    logic [7:0]            af_ustate_ext_q;
    logic [6:0]            af_gbytes_q;
    logic [3:0]            af_gops_q;
    logic [2:0]            af_tail_kind_q;
    logic [63:0]           af_br_tgt_q;
    logic [AF_CNT_W-1:0]   af_uop_cnt_q;
    logic [EMIT_W-1:0]     af_uop_valid_q;
    logic [EMIT_W*3-1:0]   af_uop_cls_q;
    logic [EMIT_W*2-1:0]   af_uop_dom_q;
    logic [EMIT_W*6-1:0]   af_uop_rd_q;
    logic [EMIT_W*6-1:0]   af_uop_rs1_q;
    logic [EMIT_W*6-1:0]   af_uop_rs2_q;
    logic [EMIT_W*6-1:0]   af_uop_rs3_q;
    logic [EMIT_W*6-1:0]   af_uop_op_q;
    logic [EMIT_W*3-1:0]   af_uop_msz_q;
    logic [EMIT_W*3-1:0]   af_uop_aux_q;
    logic [EMIT_W-1:0]     af_uop_uimm_q;
    logic [EMIT_W-1:0]     af_uop_amo_q;
    logic [EMIT_W-1:0]     af_uop_aq_q;
    logic [EMIT_W-1:0]     af_uop_rl_q;
    logic [EMIT_W-1:0]     af_uop_linmem_q;
    logic [EMIT_W-1:0]     af_uop_f0_q;
    logic [EMIT_W-1:0]     af_uop_f1_q;
    logic [EMIT_W-1:0]     af_uop_ztso_q;
    logic [EMIT_W-1:0]     af_uop_waux_q;
    logic [EMIT_W-1:0]     af_uop_raux_q;
    logic [EMIT_W-1:0]     af_uop_ext_q;
    logic [EMIT_W-1:0]     af_uop_sa_q;
    logic [EMIT_W-1:0]     af_uop_mprev_q;
    logic [EMIT_W-1:0]     af_uop_mnext_q;
    logic [EMIT_W*32-1:0]  af_uop_imm32_q;
    logic [EMIT_W*17-1:0]  af_uop_imm_hi17_q;
    logic                  af_imm_ok_q;
    logic                  af_has_sys_q;
    logic [63:0]           af_linmem_base_q;
    logic [31:0]           fe_linmem_base_hi_p1_c;
    assign fe_linmem_base_hi_p1_c = fe_linmem_base_w[63:32] + 32'd1;

    // Wave 18B O4 Cold-to-Warm Isolation Stage (`EFF_COLD_MCP2_EN=1`):
    // Captures `i_base_fe` cold outputs strictly on `cold_tick_c` (2-cycle MCP!) and presents
    // them cleanly for 1 cycle on `!cold_tick_c` to both `u_uoc_fill_buf` and `emit_*_o` mux,
    // ensuring ZERO combinational paths cross from 2-cycle `i_base_fe` into 1-cycle warm logic!
    logic [EMIT_W-1:0]     iso_emit_valid_w;
    logic [EMIT_W*3-1:0]   iso_emit_class_w;
    logic [EMIT_W*2-1:0]   iso_emit_domain_w;
    logic [EMIT_W*6-1:0]   iso_emit_rd_w;
    logic [EMIT_W*6-1:0]   iso_emit_rs1_w;
    logic [EMIT_W*6-1:0]   iso_emit_rs2_w;
    logic [EMIT_W*6-1:0]   iso_emit_rs3_w;
    logic [EMIT_W*64-1:0]  iso_emit_imm_w;
    logic [EMIT_W*64-1:0]  iso_emit_pc_w;
    logic [EMIT_W*6-1:0]   iso_emit_op_w;
    logic [EMIT_W*3-1:0]   iso_emit_msz_w;
    logic [EMIT_W*3-1:0]   iso_emit_aux_w;
    logic [EMIT_W-1:0]     iso_emit_uimm_w;
    logic [EMIT_W-1:0]     iso_emit_amo_w;
    logic [EMIT_W-1:0]     iso_emit_aq_w;
    logic [EMIT_W-1:0]     iso_emit_rl_w;
    logic [EMIT_W-1:0]     iso_emit_ztso_w;
    logic [EMIT_W-1:0]     iso_emit_mmio_w;
    logic [EMIT_W-1:0]     iso_emit_linmem_w;
    logic [EMIT_W-1:0]     iso_emit_bok_w;
    logic [EMIT_W-1:0]     iso_emit_ext_w;
    logic [EMIT_W-1:0]     iso_emit_waux_w;
    logic [EMIT_W-1:0]     iso_emit_raux_w;
    logic [EMIT_W-1:0]     iso_emit_f0_w;
    logic [EMIT_W-1:0]     iso_emit_f1_w;
    logic [EMIT_W-1:0]     iso_emit_mf_w;
    logic [EMIT_W-1:0]     iso_emit_ml_w;
    logic [EMIT_W-1:0]     iso_emit_sa_w;
    logic                  iso_trap_valid_w;
    logic                  iso_oob_trap_w;
    logic [7:0]            iso_trap_code_w;
    logic [63:0]           iso_trap_pc_w;
    logic [63:0]           iso_trap_tval_w;
    logic                  iso_fcons_v_w;
    logic [4:0]            iso_fcons_b_w;
    logic [2:0]            iso_fcons_ops_w;
    logic [SP_W-1:0]       iso_sp_depth_w;
    logic [7:0]            iso_ustate_ent_w;
    logic [7:0]            iso_ustate_ext_w;

    if (EFF_COLD_MCP2_EN) begin : g_cold_mcp2_iso
        logic [EMIT_W-1:0]     ciso_valid_q;
        logic [EMIT_W*3-1:0]   ciso_class_q;
        logic [EMIT_W*2-1:0]   ciso_domain_q;
        logic [EMIT_W*6-1:0]   ciso_rd_q;
        logic [EMIT_W*6-1:0]   ciso_rs1_q;
        logic [EMIT_W*6-1:0]   ciso_rs2_q;
        logic [EMIT_W*6-1:0]   ciso_rs3_q;
        logic [EMIT_W*64-1:0]  ciso_imm_q;
        logic [EMIT_W*64-1:0]  ciso_pc_q;
        logic [EMIT_W*6-1:0]   ciso_op_q;
        logic [EMIT_W*3-1:0]   ciso_msz_q;
        logic [EMIT_W*3-1:0]   ciso_aux_q;
        logic [EMIT_W-1:0]     ciso_uimm_q;
        logic [EMIT_W-1:0]     ciso_amo_q;
        logic [EMIT_W-1:0]     ciso_aq_q;
        logic [EMIT_W-1:0]     ciso_rl_q;
        logic [EMIT_W-1:0]     ciso_ztso_q;
        logic [EMIT_W-1:0]     ciso_mmio_q;
        logic [EMIT_W-1:0]     ciso_linmem_q;
        logic [EMIT_W-1:0]     ciso_bok_q;
        logic [EMIT_W-1:0]     ciso_ext_q;
        logic [EMIT_W-1:0]     ciso_waux_q;
        logic [EMIT_W-1:0]     ciso_raux_q;
        logic [EMIT_W-1:0]     ciso_f0_q;
        logic [EMIT_W-1:0]     ciso_f1_q;
        logic [EMIT_W-1:0]     ciso_mf_q;
        logic [EMIT_W-1:0]     ciso_ml_q;
        logic [EMIT_W-1:0]     ciso_sa_q;
        logic [EMIT_W*4-1:0]   ciso_glen_q;
        logic                  ciso_no_cache_q;
        logic                  ciso_chain_more_q;
        logic                  ciso_chain_cont_q;
        logic                  ciso_loop_more_q;
        logic                  ciso_loop_cont_q;
        logic                  ciso_trap_v_q;
        logic                  ciso_oob_q;
        logic [7:0]            ciso_trap_code_q;
        logic [63:0]           ciso_trap_pc_q;
        logic [63:0]           ciso_trap_tval_q;
        logic                  ciso_fcons_v_q;
        logic [4:0]            ciso_fcons_b_q;
        logic [2:0]            ciso_fcons_ops_q;
        logic [SP_W-1:0]       ciso_sp_depth_q;
        logic                  ciso_stack_rat_canon_q;
        logic [7:0]            ciso_ustate_ent_q;
        logic [7:0]            ciso_ustate_ext_q;
        logic                  ciso_step_v_q;
        logic [63:0]           ciso_end_pc_q;

        always_ff @(posedge warm_clk_w) begin : ff_cold_iso
            if (!rst_n_i) begin
                ciso_valid_q     <= '0;
                ciso_class_q     <= '0;
                ciso_domain_q    <= '0;
                ciso_rd_q        <= '0;
                ciso_rs1_q       <= '0;
                ciso_rs2_q       <= '0;
                ciso_rs3_q       <= '0;
                ciso_imm_q       <= '0;
                ciso_pc_q        <= '0;
                ciso_op_q        <= '0;
                ciso_msz_q       <= '0;
                ciso_aux_q       <= '0;
                ciso_uimm_q      <= '0;
                ciso_amo_q       <= '0;
                ciso_aq_q        <= '0;
                ciso_rl_q        <= '0;
                ciso_ztso_q      <= '0;
                ciso_mmio_q      <= '0;
                ciso_linmem_q    <= '0;
                ciso_bok_q       <= '0;
                ciso_ext_q       <= '0;
                ciso_waux_q      <= '0;
                ciso_raux_q      <= '0;
                ciso_f0_q        <= '0;
                ciso_f1_q        <= '0;
                ciso_mf_q        <= '0;
                ciso_ml_q        <= '0;
                ciso_sa_q        <= '0;
                ciso_glen_q      <= '0;
                ciso_no_cache_q   <= 1'b0;
                ciso_chain_more_q <= 1'b0;
                ciso_chain_cont_q <= 1'b0;
                ciso_loop_more_q  <= 1'b0;
                ciso_loop_cont_q  <= 1'b0;
                ciso_trap_v_q     <= 1'b0;
                ciso_oob_q       <= 1'b0;
                ciso_trap_code_q <= 8'd0;
                ciso_trap_pc_q   <= 64'd0;
                ciso_trap_tval_q <= 64'd0;
                ciso_fcons_v_q   <= 1'b0;
                ciso_fcons_b_q   <= 5'd0;
                ciso_fcons_ops_q <= 3'd0;
                ciso_sp_depth_q  <= '0;
                ciso_stack_rat_canon_q <= 1'b1;
                ciso_ustate_ent_q <= 8'd0;
                ciso_ustate_ext_q <= 8'd0;
                ciso_step_v_q     <= 1'b0;
                ciso_end_pc_q     <= 64'd0;
            end else if (eff_base_flush_c || eff_base_rb_v_c || use_uc_c || uc_eff_any_oob_c) begin
                ciso_valid_q     <= '0;
                ciso_glen_q      <= '0;
                ciso_no_cache_q   <= 1'b0;
                ciso_chain_more_q <= 1'b0;
                ciso_chain_cont_q <= 1'b0;
                ciso_loop_more_q  <= 1'b0;
                ciso_loop_cont_q  <= 1'b0;
                ciso_trap_v_q     <= 1'b0;
                ciso_oob_q       <= 1'b0;
                ciso_fcons_v_q   <= 1'b0;
                ciso_step_v_q    <= 1'b0;
            end else if (cold_tick_c) begin
                ciso_valid_q     <= fe_emit_valid_w;
                ciso_class_q     <= fe_emit_class_w;
                ciso_domain_q    <= fe_emit_domain_w;
                ciso_rd_q        <= fe_emit_rd_w;
                ciso_rs1_q       <= fe_emit_rs1_w;
                ciso_rs2_q       <= fe_emit_rs2_w;
                ciso_rs3_q       <= fe_emit_rs3_w;
                ciso_imm_q       <= fe_emit_imm_w;
                ciso_pc_q        <= fe_emit_pc_w;
                ciso_op_q        <= fe_emit_op_w;
                ciso_msz_q       <= fe_emit_msz_w;
                ciso_aux_q       <= fe_emit_aux_w;
                ciso_uimm_q      <= fe_emit_uimm_w;
                ciso_amo_q       <= fe_emit_amo_w;
                ciso_aq_q        <= fe_emit_aq_w;
                ciso_rl_q        <= fe_emit_rl_w;
                ciso_ztso_q      <= fe_emit_ztso_w;
                ciso_mmio_q      <= fe_emit_mmio_w;
                ciso_linmem_q    <= fe_emit_linmem_w;
                ciso_bok_q       <= fe_emit_bok_w;
                ciso_ext_q       <= fe_emit_ext_w;
                ciso_waux_q      <= fe_emit_waux_w;
                ciso_raux_q      <= fe_emit_raux_w;
                ciso_f0_q        <= fe_emit_f0_w;
                ciso_f1_q        <= fe_emit_f1_w;
                ciso_mf_q        <= fe_emit_mf_w;
                ciso_ml_q        <= fe_emit_ml_w;
                ciso_sa_q        <= fe_emit_sa_w;
                ciso_glen_q      <= fe_emit_glen_w;
                ciso_no_cache_q   <= cold_no_cache_s1_q;
                ciso_chain_more_q <= cold_chain_more_s1_q;
                ciso_chain_cont_q <= cold_chain_cont_s1_q;
                ciso_loop_more_q  <= cold_loop_more_s1_q;
                ciso_loop_cont_q  <= cold_loop_cont_s1_q;
                ciso_trap_v_q     <= fe_trap_valid_w;
                ciso_oob_q       <= fe_oob_trap_w;
                ciso_trap_code_q <= fe_trap_code_w;
                ciso_trap_pc_q   <= fe_trap_pc_w;
                ciso_trap_tval_q <= fe_trap_tval_w;
                ciso_fcons_v_q   <= fetch_consumed_valid_o;
                ciso_fcons_b_q   <= fetch_consumed_bytes_o;
                ciso_fcons_ops_q <= fetch_consumed_ops_o;
                ciso_sp_depth_q  <= base_sp_depth_w;
                ciso_stack_rat_canon_q <= base_stack_rat_canon_w;
                ciso_ustate_ent_q <= base_s1_ustate_ent_w;
                ciso_ustate_ext_q <= base_s1_ustate_ext_w;
                ciso_step_v_q     <= fe_step_valid_w;
                ciso_end_pc_q     <= fe_end_pc_w;
            end else begin
                // Consume 1-cycle isolated bundle on !cold_tick_c when out_ready_i==1;
                // hold ciso_valid_q cleanly across downstream backpressure (`out_ready_i==0`)!
                ciso_trap_v_q    <= 1'b0;
                ciso_oob_q       <= 1'b0;
                ciso_fcons_v_q   <= 1'b0;
                if (out_ready_i || !(|ciso_valid_q)) begin
                    ciso_step_v_q     <= 1'b0;
                    ciso_no_cache_q   <= 1'b0;
                    ciso_chain_more_q <= 1'b0;
                    ciso_chain_cont_q <= 1'b0;
                    ciso_loop_more_q  <= 1'b0;
                    ciso_loop_cont_q  <= 1'b0;
                end
                if (out_ready_i) begin
                    ciso_valid_q     <= '0;
                    ciso_glen_q      <= '0;
                end
            end
        end

        assign ciso_has_valid_w   = |ciso_valid_q;
        assign ciso_status_trap_w = ciso_trap_v_q;
        assign ciso_hold_c        = ciso_has_valid_w && !out_ready_i &&
                                    !flush_i && !rollback_valid_i;

        // Emit isolated cold bundle for strictly 1 cycle on !cold_tick_c (zero duplicate fire!)
        assign iso_emit_valid_w  = (!cold_tick_c && !eff_base_flush_c && !eff_base_rb_v_c) ? ciso_valid_q : '0;
        assign iso_emit_class_w  = ciso_class_q;
        assign iso_emit_domain_w = ciso_domain_q;
        assign iso_emit_rd_w     = ciso_rd_q;
        assign iso_emit_rs1_w    = ciso_rs1_q;
        assign iso_emit_rs2_w    = ciso_rs2_q;
        assign iso_emit_rs3_w    = ciso_rs3_q;
        assign iso_emit_imm_w    = ciso_imm_q;
        assign iso_emit_pc_w     = ciso_pc_q;
        assign iso_emit_op_w     = ciso_op_q;
        assign iso_emit_msz_w    = ciso_msz_q;
        assign iso_emit_aux_w    = ciso_aux_q;
        assign iso_emit_uimm_w   = ciso_uimm_q;
        assign iso_emit_amo_w    = ciso_amo_q;
        assign iso_emit_aq_w     = ciso_aq_q;
        assign iso_emit_rl_w     = ciso_rl_q;
        assign iso_emit_ztso_w   = ciso_ztso_q;
        assign iso_emit_mmio_w   = ciso_mmio_q;
        assign iso_emit_linmem_w = ciso_linmem_q;
        assign iso_emit_bok_w    = ciso_bok_q;
        assign iso_emit_ext_w    = ciso_ext_q;
        assign iso_emit_waux_w   = ciso_waux_q;
        assign iso_emit_raux_w   = ciso_raux_q;
        assign iso_emit_f0_w     = ciso_f0_q;
        assign iso_emit_f1_w     = ciso_f1_q;
        assign iso_emit_mf_w     = ciso_mf_q;
        assign iso_emit_ml_w     = ciso_ml_q;
        assign iso_emit_sa_w     = ciso_sa_q;
        assign iso_emit_glen_w   = ciso_glen_q;
        assign iso_no_cache_w    = ciso_no_cache_q;
        assign iso_chain_more_w  = ciso_chain_more_q;
        assign iso_chain_cont_w  = ciso_chain_cont_q;
        assign iso_loop_more_w   = ciso_loop_more_q;
        assign iso_loop_cont_w   = ciso_loop_cont_q;
        assign iso_trap_valid_w  = !cold_tick_c && !eff_base_flush_c && !eff_base_rb_v_c && ciso_trap_v_q;
        assign iso_oob_trap_w    = !cold_tick_c && !eff_base_flush_c && !eff_base_rb_v_c && ciso_oob_q;
        assign iso_trap_code_w   = ciso_trap_code_q;
        assign iso_trap_pc_w     = ciso_trap_pc_q;
        assign iso_trap_tval_w   = ciso_trap_tval_q;
        assign iso_fcons_v_w     = !cold_tick_c && !eff_base_flush_c && !eff_base_rb_v_c && ciso_fcons_v_q;
        assign iso_fcons_b_w     = ciso_fcons_b_q;
        assign iso_fcons_ops_w   = ciso_fcons_ops_q;
        assign iso_sp_depth_w    = ciso_sp_depth_q;
        assign iso_stack_rat_canon_w = ciso_stack_rat_canon_q;
        assign iso_ustate_ent_w  = ciso_ustate_ent_q;
        assign iso_ustate_ext_w  = ciso_ustate_ext_q;
        assign iso_step_valid_w  = (!cold_tick_c && !eff_base_flush_c && !eff_base_rb_v_c) && ciso_step_v_q;
        assign iso_end_pc_w      = ciso_end_pc_q;
    end else begin : g_cold_mcp2_bypass
        assign ciso_has_valid_w   = |fe_emit_valid_w;
        assign ciso_status_trap_w = 1'b0;
        assign ciso_hold_c        = 1'b0;
        assign iso_emit_valid_w  = fe_emit_valid_w;
        assign iso_emit_class_w  = fe_emit_class_w;
        assign iso_emit_domain_w = fe_emit_domain_w;
        assign iso_emit_rd_w     = fe_emit_rd_w;
        assign iso_emit_rs1_w    = fe_emit_rs1_w;
        assign iso_emit_rs2_w    = fe_emit_rs2_w;
        assign iso_emit_rs3_w    = fe_emit_rs3_w;
        assign iso_emit_imm_w    = fe_emit_imm_w;
        assign iso_emit_pc_w     = fe_emit_pc_w;
        assign iso_emit_op_w     = fe_emit_op_w;
        assign iso_emit_msz_w    = fe_emit_msz_w;
        assign iso_emit_aux_w    = fe_emit_aux_w;
        assign iso_emit_uimm_w   = fe_emit_uimm_w;
        assign iso_emit_amo_w    = fe_emit_amo_w;
        assign iso_emit_aq_w     = fe_emit_aq_w;
        assign iso_emit_rl_w     = fe_emit_rl_w;
        assign iso_emit_ztso_w   = fe_emit_ztso_w;
        assign iso_emit_mmio_w   = fe_emit_mmio_w;
        assign iso_emit_linmem_w = fe_emit_linmem_w;
        assign iso_emit_bok_w    = fe_emit_bok_w;
        assign iso_emit_ext_w    = fe_emit_ext_w;
        assign iso_emit_waux_w   = fe_emit_waux_w;
        assign iso_emit_raux_w   = fe_emit_raux_w;
        assign iso_emit_f0_w     = fe_emit_f0_w;
        assign iso_emit_f1_w     = fe_emit_f1_w;
        assign iso_emit_mf_w     = fe_emit_mf_w;
        assign iso_emit_ml_w     = fe_emit_ml_w;
        assign iso_emit_sa_w     = fe_emit_sa_w;
        assign iso_emit_glen_w   = fe_emit_glen_w;
        assign iso_no_cache_w    = cold_no_cache_s1_q;
        assign iso_chain_more_w  = cold_chain_more_s1_q;
        assign iso_chain_cont_w  = cold_chain_cont_s1_q;
        assign iso_loop_more_w   = cold_loop_more_s1_q;
        assign iso_loop_cont_w   = cold_loop_cont_s1_q;
        assign iso_trap_valid_w  = fe_trap_valid_w;
        assign iso_oob_trap_w    = fe_oob_trap_w;
        assign iso_trap_code_w   = fe_trap_code_w;
        assign iso_trap_pc_w     = fe_trap_pc_w;
        assign iso_trap_tval_w   = fe_trap_tval_w;
        assign iso_fcons_v_w     = fetch_consumed_valid_o;
        assign iso_fcons_b_w     = fetch_consumed_bytes_o;
        assign iso_fcons_ops_w   = fetch_consumed_ops_o;
        assign iso_sp_depth_w    = base_sp_depth_w;
        assign iso_stack_rat_canon_w = base_stack_rat_canon_w;
        assign iso_ustate_ent_w  = base_s1_ustate_ent_w;
        assign iso_ustate_ext_w  = base_s1_ustate_ext_w;
        assign iso_step_valid_w  = fe_step_valid_w;
        assign iso_end_pc_w      = fe_end_pc_w;
    end
    // W25-RTL-BUG-09: Under COLD_MCP2_EN=1, i_base_fe.out_ready_i = !ciso_has_valid_w and ciso_hold_c
    // freeze cold_clk_w while ciso_valid_q drains, so base_sp_depth_w (sp_depth_q FF Q-pin) holds the
    // exact post-beat exit SP of the emitted bundle (whereas iso_sp_depth_w holds pre-beat entry SP).
    assign sp_depth_o = guest_uc_sp_pend_q
                      ? guest_uc_sp_wdata_q[SP_W-1:0]
                      : base_sp_depth_w;

    /* verilator lint_off UNUSEDSIGNAL */
    logic dummy_iso_fcons_sink_c;
    assign dummy_iso_fcons_sink_c = iso_fcons_v_w ^ (^iso_fcons_b_w);
    /* verilator lint_on UNUSEDSIGNAL */

    // W25-Perf #688 Cone 2: Pure cold-only sys-intercept detect + (* keep *) pre-mux cold next-state
    // datapath so ZERO `u_sram_256x128/Q` -> `uc_any_oob_w`/`use_uc_c`/`filt_sys_hit_c` gates enter the
    // 35-level 4-lane 64-bit `blk_af_cap` cone; Stage-2 UOC hit/OOB selects only a 1-gate 2:1 mux at `af_*_q/D`!
    logic        iso_sys_hit_c;
    logic        af_cold_fire_raw_c;
    logic        af_cold_late_hold_c;
    always_comb begin : comb_iso_sys_hit
        logic [2:0] ic_cls_v;
        logic [5:0] ic_op6_v;
        iso_sys_hit_c = 1'b0;
        ic_cls_v      = 3'd0;
        ic_op6_v      = 6'd0;
        for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
            ic_cls_v = iso_emit_class_w[k*3 +: 3];
            ic_op6_v = iso_emit_op_w[k*6 +: 6];
            if (!native_bypass_o && iso_emit_valid_w[k] && (ic_cls_v == 3'd5) &&
                !ic_op6_v[5] && sys_intercept_mask_i[ic_op6_v[4:0]]) begin
                iso_sys_hit_c = 1'b1;
            end
        end
    end

    logic        af_next_seq_v_q;
    logic [63:0] af_next_seq_pc_q;
    logic                 af_exec_ok_q;
    logic                 af_ckpt_valid_q;
    logic [AF_CNT_W-1:0]  af_ckpt_cnt_q;
    logic [6:0]           af_ckpt_gbytes_q;
    logic [3:0]  af_ckpt_gops_q;
    logic [4:0]  af_ckpt_sp_exit_q;
    logic [7:0]  af_ckpt_ustate_ext_q;
    logic        af_ckpt_imm_ok_q;

    assign af_cold_fire_raw_c = uoc_auto_rf_en_i && uoc_en_i && chimera_entered_o &&
                                !native_bypass_o && (pack_state_o == PACK_ACTIVE) &&
                                !flush_i && !rollback_valid_i &&
                                !iso_sys_hit_c && !iso_trap_valid_w && !iso_no_cache_w &&
                                ((|iso_emit_valid_w) ? out_ready_i : iso_step_valid_w);

    (* keep = "true" *) logic                  af_c_nxt_active_w;
    (* keep = "true" *) logic                  af_c_nxt_commit_w;
    (* keep = "true" *) logic                  af_c_nxt_open_macro_w;
    (* keep = "true" *) logic                  af_c_nxt_skip_macro_w;
    (* keep = "true" *) logic                  af_c_nxt_next_seq_v_w;
    (* keep = "true" *) logic [63:0]           af_c_nxt_next_seq_pc_w;
    (* keep = "true" *) logic                  af_c_nxt_exec_ok_w;
    (* keep = "true" *) logic                  af_c_nxt_ckpt_valid_w;
    (* keep = "true" *) logic [AF_CNT_W-1:0]   af_c_nxt_ckpt_cnt_w;
    (* keep = "true" *) logic [6:0]            af_c_nxt_ckpt_gbytes_w;
    (* keep = "true" *) logic [3:0]            af_c_nxt_ckpt_gops_w;
    (* keep = "true" *) logic [4:0]            af_c_nxt_ckpt_sp_exit_w;
    (* keep = "true" *) logic [7:0]            af_c_nxt_ckpt_ustate_ext_w;
    (* keep = "true" *) logic                  af_c_nxt_ckpt_imm_ok_w;
    (* keep = "true" *) logic [63:0]           af_c_nxt_pc_w;
    (* keep = "true" *) logic [4:0]            af_c_nxt_sp_entry_w;
    (* keep = "true" *) logic [4:0]            af_c_nxt_sp_exit_w;
    (* keep = "true" *) logic [7:0]            af_c_nxt_ustate_ent_w;
    (* keep = "true" *) logic [7:0]            af_c_nxt_ustate_ext_w;
    (* keep = "true" *) logic [6:0]            af_c_nxt_gbytes_w;
    (* keep = "true" *) logic [3:0]            af_c_nxt_gops_w;
    (* keep = "true" *) logic [3:0]            af_no_fire_gops_w;
    (* keep = "true" *) logic [2:0]            af_c_nxt_tail_kind_w;
    (* keep = "true" *) logic [63:0]           af_c_nxt_br_tgt_w;
    (* keep = "true" *) logic [AF_CNT_W-1:0]   af_c_nxt_uop_cnt_w;
    (* keep = "true" *) logic [EMIT_W-1:0]     af_c_nxt_uop_valid_w;
    (* keep = "true" *) logic [EMIT_W*3-1:0]   af_c_nxt_uop_cls_w;
    (* keep = "true" *) logic [EMIT_W*2-1:0]   af_c_nxt_uop_dom_w;
    (* keep = "true" *) logic [EMIT_W*6-1:0]   af_c_nxt_uop_rd_w;
    (* keep = "true" *) logic [EMIT_W*6-1:0]   af_c_nxt_uop_rs1_w;
    (* keep = "true" *) logic [EMIT_W*6-1:0]   af_c_nxt_uop_rs2_w;
    (* keep = "true" *) logic [EMIT_W*6-1:0]   af_c_nxt_uop_rs3_w;
    (* keep = "true" *) logic [EMIT_W*6-1:0]   af_c_nxt_uop_op_w;
    (* keep = "true" *) logic [EMIT_W*3-1:0]   af_c_nxt_uop_msz_w;
    (* keep = "true" *) logic [EMIT_W*3-1:0]   af_c_nxt_uop_aux_w;
    (* keep = "true" *) logic [EMIT_W-1:0]     af_c_nxt_uop_uimm_w;
    (* keep = "true" *) logic [EMIT_W-1:0]     af_c_nxt_uop_amo_w;
    (* keep = "true" *) logic [EMIT_W-1:0]     af_c_nxt_uop_aq_w;
    (* keep = "true" *) logic [EMIT_W-1:0]     af_c_nxt_uop_rl_w;
    (* keep = "true" *) logic [EMIT_W-1:0]     af_c_nxt_uop_linmem_w;
    (* keep = "true" *) logic [EMIT_W-1:0]     af_c_nxt_uop_f0_w;
    (* keep = "true" *) logic [EMIT_W-1:0]     af_c_nxt_uop_f1_w;
    (* keep = "true" *) logic [EMIT_W-1:0]     af_c_nxt_uop_ztso_w;
    (* keep = "true" *) logic [EMIT_W-1:0]     af_c_nxt_uop_waux_w;
    (* keep = "true" *) logic [EMIT_W-1:0]     af_c_nxt_uop_raux_w;
    (* keep = "true" *) logic [EMIT_W-1:0]     af_c_nxt_uop_ext_w;
    (* keep = "true" *) logic [EMIT_W-1:0]     af_c_nxt_uop_sa_w;
    (* keep = "true" *) logic [EMIT_W-1:0]     af_c_nxt_uop_mprev_w;
    (* keep = "true" *) logic [EMIT_W-1:0]     af_c_nxt_uop_mnext_w;
    (* keep = "true" *) logic [EMIT_W*4-1:0]   af_c_nxt_uop_glen_w;
    (* keep = "true" *) logic [EMIT_W*6-1:0]   af_c_nxt_uop_pcoff_w;
    (* keep = "true" *) logic [EMIT_W*32-1:0]  af_c_nxt_uop_imm32_w;
    (* keep = "true" *) logic [EMIT_W*17-1:0]  af_c_nxt_uop_imm_hi17_w;
    (* keep = "true" *) logic                  af_c_nxt_imm_ok_w;
    (* keep = "true" *) logic                  af_c_nxt_has_sys_w;
    (* keep = "true" *) logic [63:0]           af_c_nxt_linmem_base_w;

    assign af_no_fire_gops_w   = (af_active_q && iso_fcons_v_w) ? (af_gops_q + {1'b0, iso_fcons_ops_w}) : af_gops_q;
    assign af_cold_late_hold_c = (!af_skip_macro_q && af_cold_fire_raw_c && (use_uc_c || uc_eff_any_oob_c)) ||
                                 (uoc_hit_o && uoc_lk_valid_i && !af_active_q && !af_skip_macro_q && !af_cold_fire_raw_c);

    always_comb begin : comb_af_cold_next
        logic [AF_CNT_W-1:0] cnt_v;
        logic [AF_IDX_W-1:0] slot_v;
        logic        has_br_v;
        logic        has_sys_v;
        logic        ovf_v;
        logic        cut4_v;
        logic        br_cut_v;
        logic [63:0] cut4_end_pc_v;
        logic        open_macro_v;
        logic        is_guard49_v;
        logic [63:0] br_t_v;
        logic [5:0]  br_op_v;
        logic        br_rd_nz_v;
        logic        br_f1_v;
        logic        ok_all_v;
        logic [63:0] raw_imm_v;
        logic [32:0] lo_diff_v;
        logic        hi_eq0_v;
        logic        hi_eq1_v;
        logic        use_seq_pc_v;
        logic [63:0] start_pc_v;
        logic [63:0] eff_base_pc_v;
        logic [63:0] last_pc_v;
        logic [3:0]  last_glen_v;
        logic [63:0] end_pc_v;
        logic [63:0] span64_v;
        logic [4:0]  eff_sp_ent_v;
        logic [4:0]  eff_sp_ext_v;
        logic [7:0]  eff_ustate_ent_v;
        logic [63:0] lane_pcoff64_v;
        logic        ztso_ld_blk_v;
        logic        sp0_wait_v;
        logic        nc_more_v;

        cnt_v                      = '0;
        slot_v                     = '0;
        has_br_v                   = 1'b0;
        has_sys_v                  = 1'b0;
        ovf_v                      = 1'b0;
        cut4_v                     = 1'b0;
        br_cut_v                   = 1'b0;
        cut4_end_pc_v              = 64'd0;
        open_macro_v               = 1'b0;
        is_guard49_v               = 1'b0;
        br_t_v                     = 64'd0;
        br_op_v                    = 6'd0;
        br_rd_nz_v                 = 1'b0;
        br_f1_v                    = 1'b0;
        ok_all_v                   = 1'b1;
        raw_imm_v                  = 64'd0;
        lo_diff_v                  = 33'd0;
        hi_eq0_v                   = 1'b0;
        hi_eq1_v                   = 1'b0;
        use_seq_pc_v               = 1'b0;
        start_pc_v                 = 64'd0;
        eff_base_pc_v              = 64'd0;
        last_pc_v                  = 64'd0;
        last_glen_v                = 4'd4;
        end_pc_v                   = 64'd0;
        span64_v                   = 64'd0;
        eff_sp_ent_v               = 5'd0;
        eff_sp_ext_v               = 5'd0;
        eff_ustate_ent_v           = 8'd0;
        lane_pcoff64_v             = 64'd0;
        ztso_ld_blk_v              = 1'b0;
        sp0_wait_v                 = 1'b0;
        nc_more_v                  = 1'b0;

        af_c_nxt_active_w          = af_active_q;
        af_c_nxt_commit_w          = 1'b0;
        af_c_nxt_open_macro_w      = af_open_macro_q;
        af_c_nxt_skip_macro_w      = af_skip_macro_q;
        af_c_nxt_next_seq_v_w      = af_next_seq_v_q;
        af_c_nxt_next_seq_pc_w     = af_next_seq_pc_q;
        af_c_nxt_exec_ok_w         = af_exec_ok_q;
        af_c_nxt_ckpt_valid_w      = af_ckpt_valid_q;
        af_c_nxt_ckpt_cnt_w        = af_ckpt_cnt_q;
        af_c_nxt_ckpt_gbytes_w     = af_ckpt_gbytes_q;
        af_c_nxt_ckpt_gops_w       = af_ckpt_gops_q;
        af_c_nxt_ckpt_sp_exit_w    = af_ckpt_sp_exit_q;
        af_c_nxt_ckpt_ustate_ext_w = af_ckpt_ustate_ext_q;
        af_c_nxt_ckpt_imm_ok_w     = af_ckpt_imm_ok_q;
        af_c_nxt_pc_w              = af_pc_q;
        af_c_nxt_sp_entry_w        = af_sp_entry_q;
        af_c_nxt_sp_exit_w         = af_sp_exit_q;
        af_c_nxt_ustate_ent_w      = af_ustate_ent_q;
        af_c_nxt_ustate_ext_w      = af_ustate_ext_q;
        af_c_nxt_gbytes_w          = af_gbytes_q;
        af_c_nxt_gops_w            = af_gops_q;
        af_c_nxt_tail_kind_w       = af_tail_kind_q;
        af_c_nxt_br_tgt_w          = af_br_tgt_q;
        af_c_nxt_uop_cnt_w         = af_uop_cnt_q;
        af_c_nxt_uop_valid_w       = af_uop_valid_q;
        af_c_nxt_uop_cls_w         = af_uop_cls_q;
        af_c_nxt_uop_dom_w         = af_uop_dom_q;
        af_c_nxt_uop_rd_w          = af_uop_rd_q;
        af_c_nxt_uop_rs1_w         = af_uop_rs1_q;
        af_c_nxt_uop_rs2_w         = af_uop_rs2_q;
        af_c_nxt_uop_rs3_w         = af_uop_rs3_q;
        af_c_nxt_uop_op_w          = af_uop_op_q;
        af_c_nxt_uop_msz_w         = af_uop_msz_q;
        af_c_nxt_uop_aux_w         = af_uop_aux_q;
        af_c_nxt_uop_uimm_w        = af_uop_uimm_q;
        af_c_nxt_uop_amo_w         = af_uop_amo_q;
        af_c_nxt_uop_aq_w          = af_uop_aq_q;
        af_c_nxt_uop_rl_w          = af_uop_rl_q;
        af_c_nxt_uop_linmem_w      = af_uop_linmem_q;
        af_c_nxt_uop_f0_w          = af_uop_f0_q;
        af_c_nxt_uop_f1_w          = af_uop_f1_q;
        af_c_nxt_uop_ztso_w        = af_uop_ztso_q;
        af_c_nxt_uop_waux_w        = af_uop_waux_q;
        af_c_nxt_uop_raux_w        = af_uop_raux_q;
        af_c_nxt_uop_ext_w         = af_uop_ext_q;
        af_c_nxt_uop_sa_w          = af_uop_sa_q;
        af_c_nxt_uop_mprev_w       = af_uop_mprev_q;
        af_c_nxt_uop_mnext_w       = af_uop_mnext_q;
        af_c_nxt_uop_glen_w        = af_uop_glen_q;
        af_c_nxt_uop_pcoff_w       = af_uop_pcoff_q;
        af_c_nxt_uop_imm32_w       = af_uop_imm32_q;
        af_c_nxt_uop_imm_hi17_w    = af_uop_imm_hi17_q;
        af_c_nxt_imm_ok_w          = af_imm_ok_q;
        af_c_nxt_has_sys_w         = af_has_sys_q;
        af_c_nxt_linmem_base_w     = af_linmem_base_q;

        if (uoc_lk_valid_i && !af_active_q && !af_skip_macro_q) begin
            af_c_nxt_active_w      = 1'b1;
            af_c_nxt_open_macro_w  = 1'b0;
            af_c_nxt_next_seq_v_w  = 1'b0;
            af_c_nxt_exec_ok_w     = fetch_exec_perm_ok_i;
            af_c_nxt_ckpt_valid_w  = 1'b0;
            af_c_nxt_pc_w          = uoc_lk_pc_i;
            af_c_nxt_sp_entry_w    = uoc_lk_sp_i;
            af_c_nxt_sp_exit_w     = uoc_lk_sp_i;
            af_c_nxt_ustate_ent_w  = uoc_lk_ustate_ovr_i ? uoc_lk_ustate_i : base_parse_ustate_w;
            af_c_nxt_ustate_ext_w  = uoc_lk_ustate_ovr_i ? uoc_lk_ustate_i : base_parse_ustate_w;
            af_c_nxt_gbytes_w      = 7'd0;
            af_c_nxt_gops_w        = 4'd0;
            af_c_nxt_tail_kind_w   = 3'd0;
            af_c_nxt_br_tgt_w      = 64'd0;
            af_c_nxt_uop_cnt_w     = '0;
            af_c_nxt_uop_valid_w   = '0;
            af_c_nxt_imm_ok_w      = 1'b1;
            af_c_nxt_has_sys_w     = uoc_canon_rat_en_i && stack_rat_en_o &&
                                     !(uoc_lk_sp_ovr_i ? uoc_lk_canon_rat_ok_i : base_stack_rat_canon_w);
            af_c_nxt_linmem_base_w = fe_linmem_base_w;
        end
        if (af_active_q && iso_fcons_v_w) begin
            af_c_nxt_gops_w = af_gops_q + {1'b0, iso_fcons_ops_w};
        end

        if (iso_no_cache_w && (|iso_emit_valid_w)) begin
            // Non-cached emitting op (e.g. Wasm call/ret, LDM/STM): salvage canonical prefix if valid!
            if (af_active_q && af_ckpt_valid_q) begin
                af_c_nxt_uop_valid_w  = (EMIT_W'(1) << af_ckpt_cnt_q) - EMIT_W'(1);
                af_c_nxt_uop_cnt_w    = af_ckpt_cnt_q;
                af_c_nxt_gbytes_w     = af_ckpt_gbytes_q;
                af_c_nxt_gops_w       = af_ckpt_gops_q;
                af_c_nxt_sp_exit_w    = af_ckpt_sp_exit_q;
                af_c_nxt_ustate_ext_w = af_ckpt_ustate_ext_q;
                af_c_nxt_imm_ok_w     = af_ckpt_imm_ok_q;
                af_c_nxt_has_sys_w    = 1'b0;
                af_c_nxt_tail_kind_w  = 3'd0;
                af_c_nxt_br_tgt_w     = 64'd0;
                af_c_nxt_commit_w     = 1'b1;
            end else begin
                nc_more_v = 1'b0;
                for (int unsigned sl = 0; sl < EMIT_W; sl = sl + 1) begin
                    if (iso_emit_valid_w[sl]) begin
                        nc_more_v = !iso_emit_ml_w[sl] || iso_chain_more_w;
                    end
                end
                af_c_nxt_exec_ok_w    = 1'b0;
                af_c_nxt_uop_cnt_w    = '0;
                af_c_nxt_uop_valid_w  = '0;
                af_c_nxt_has_sys_w    = 1'b0;
                if (out_ready_i && !nc_more_v) begin
                    // Final beat of solo non-cached op (e.g. PUSH/POP/LDM/STM, Wasm call/ret):
                    // pulse dummy commit (imm_ok=0 -> UOC rejects fill) so core exits cold mode immediately!
                    af_c_nxt_tail_kind_w = 3'd0;
                    af_c_nxt_imm_ok_w    = 1'b0;
                    af_c_nxt_commit_w    = 1'b1;
                end else begin
                    af_c_nxt_imm_ok_w    = 1'b1;
                end
            end
            af_c_nxt_active_w      = 1'b0;
            af_c_nxt_open_macro_w  = 1'b0;
            af_c_nxt_skip_macro_w  = 1'b0;
            af_c_nxt_ckpt_valid_w  = 1'b0;
            af_c_nxt_next_seq_v_w  = 1'b0;
        end else if (af_skip_macro_q) begin
            af_c_nxt_next_seq_v_w = 1'b0;
            if ((|iso_emit_valid_w) && out_ready_i) begin
                for (int unsigned sl = 0; sl < EMIT_W; sl = sl + 1) begin
                    if (iso_emit_valid_w[sl]) begin
                        af_c_nxt_skip_macro_w = !iso_emit_ml_w[sl] || iso_chain_more_w || iso_loop_more_w;
                    end
                end
                if (!af_c_nxt_skip_macro_w) begin
                    // Oversized >EMIT_W macro finished its final beat: pulse dummy commit with imm_ok=0
                    // (UOC rejects fill via rf_imm_pre_ok_i=0) so core exits cold mode immediately after 1 op!
                    af_c_nxt_tail_kind_w = 3'd0;
                    af_c_nxt_imm_ok_w    = 1'b0;
                    af_c_nxt_commit_w    = 1'b1;
                end
            end
        end else if (af_cold_fire_raw_c) begin : blk_af_cap
            cnt_v         = af_active_q ? af_uop_cnt_q : '0;
            has_br_v      = 1'b0;
            has_sys_v     = af_active_q ? af_has_sys_q : 1'b0;
            ovf_v         = 1'b0;
            cut4_v        = 1'b0;
            br_cut_v      = 1'b0;
            cut4_end_pc_v = 64'd0;
            open_macro_v  = af_active_q ? af_open_macro_q : 1'b0;
            is_guard49_v  = 1'b0;
            br_t_v        = 64'd0;
            br_op_v       = 6'd0;
            ok_all_v      = af_active_q ? (af_imm_ok_q && (fe_linmem_base_w == af_linmem_base_q)) : 1'b1;
            raw_imm_v     = 64'd0;
            lo_diff_v     = 33'd0;
            hi_eq0_v      = 1'b0;
            hi_eq1_v      = 1'b0;
            use_seq_pc_v  = af_next_seq_v_q &&
                            (!(|iso_emit_valid_w) ||
                             ((iso_emit_pc_w[0 +: 64] >= af_next_seq_pc_q) &&
                              ((iso_emit_pc_w[0 +: 64] - af_next_seq_pc_q) <= 64'd16)));
            start_pc_v    = use_seq_pc_v ? af_next_seq_pc_q : iso_emit_pc_w[0 +: 64];
            eff_base_pc_v = (af_active_q && (af_pc_q != 64'd0) &&
                             !(!stack_rat_en_o && (af_uop_cnt_q == '0) && (af_gbytes_q == 7'd0) && (af_gops_q == 4'd0) && iso_emit_valid_w[0] && !use_seq_pc_v))
                            ? af_pc_q : start_pc_v;
            last_pc_v     = eff_base_pc_v;
            last_glen_v   = 4'd4;
            eff_sp_ent_v  = (af_active_q &&
                             !(!stack_rat_en_o && (af_uop_cnt_q == '0) && (af_gbytes_q == 7'd0) && (af_gops_q == 4'd0) && iso_emit_valid_w[0] && !use_seq_pc_v))
                            ? af_sp_entry_q : {{(5-SP_W){1'b0}}, iso_sp_depth_w};
            eff_sp_ext_v  = {{(5-SP_W){1'b0}}, base_sp_depth_w};
            eff_ustate_ent_v = (af_active_q && ((af_uop_cnt_q != '0) || (af_gbytes_q != 7'd0)))
                               ? af_ustate_ent_q : iso_ustate_ent_w;

            if (!af_active_q) begin
                af_c_nxt_pc_w          = start_pc_v;
                af_c_nxt_sp_entry_w    = {{(5-SP_W){1'b0}}, iso_sp_depth_w};
                af_c_nxt_ustate_ent_w  = iso_ustate_ent_w;
                af_c_nxt_gops_w        = iso_fcons_v_w ? {1'b0, iso_fcons_ops_w} : 4'd1;
                af_c_nxt_tail_kind_w   = 3'd0;
                af_c_nxt_br_tgt_w      = 64'd0;
                af_c_nxt_uop_valid_w   = '0;
                af_c_nxt_uop_pcoff_w   = '0;
                af_c_nxt_exec_ok_w     = 1'b1;
                af_c_nxt_ckpt_valid_w  = 1'b0;
                af_c_nxt_linmem_base_w = fe_linmem_base_w;
                if ((iso_emit_valid_w[0] && (!iso_emit_mf_w[0] || iso_chain_cont_w || iso_loop_cont_w)) ||
                    (uoc_canon_rat_en_i && stack_rat_en_o && !iso_stack_rat_canon_w)) begin
                    has_sys_v = 1'b1;
                end
            end else if (af_uop_cnt_q == '0) begin
                af_c_nxt_exec_ok_w = 1'b1;
                if (af_gbytes_q == 7'd0) begin
                    if (!stack_rat_en_o && (af_gops_q == 4'd0) && iso_emit_valid_w[0] && !use_seq_pc_v) begin
                        af_c_nxt_pc_w       = start_pc_v;
                        af_c_nxt_sp_entry_w = {{(5-SP_W){1'b0}}, iso_sp_depth_w};
                    end
                    af_c_nxt_ustate_ent_w = iso_ustate_ent_w;
                    if (uoc_canon_rat_en_i && stack_rat_en_o && !iso_stack_rat_canon_w) begin
                        has_sys_v = 1'b1;
                    end
                end
                if (iso_emit_valid_w[0] && (!iso_emit_mf_w[0] || iso_chain_cont_w || iso_loop_cont_w)) begin
                    has_sys_v = 1'b1;
                end
            end

            for (int unsigned l = 0; l < EMIT_W; l = l + 1) begin
                if (iso_emit_valid_w[l]) begin
                    // P0-R2-1: Under Ztso, never pack UOP_LOAD past slot 0 (or after a 0-uop sp/ustate prefix)
                    // when Stack-RAT or ustate changes, ensuring ztso_replay_redir_c has exact (pc, sp, ustate).
                    ztso_ld_blk_v = ztso_af_eff_c && (iso_emit_class_w[l*3 +: 3] == 3'd3) &&
                                    ((stack_rat_en_o &&
                                      ((cnt_v != '0) ||
                                       (iso_emit_pc_w[l*64 +: 64] != eff_base_pc_v) ||
                                       ({{(5-SP_W){1'b0}}, iso_sp_depth_w} != eff_sp_ent_v))) ||
                                     (iso_ustate_ent_w != eff_ustate_ent_v) ||
                                     ((cnt_v != '0) && (iso_ustate_ent_w != iso_ustate_ext_w)));
                    if (has_br_v) begin
                        // Stop superblock strictly at the branch lane; never pack younger fallthrough lanes!
                        br_cut_v = 1'b1;
                        if (stack_rat_en_o) begin
                            has_sys_v = 1'b1;
                        end
                    end else if (!ztso_ld_blk_v && (cnt_v < AF_CNT_W'(EMIT_W))) begin
                        raw_imm_v    = iso_emit_imm_w[l*64 +: 64];
                        lo_diff_v    = {1'b0, raw_imm_v[31:0]} - {1'b0, fe_linmem_base_w[31:0]};
                        hi_eq0_v     = (raw_imm_v[63:32] == fe_linmem_base_w[63:32]);
                        hi_eq1_v     = (raw_imm_v[63:32] == fe_linmem_base_hi_p1_c);
                        is_guard49_v = (iso_emit_class_w[l*3 +: 3] == 3'd0) &&
                                       iso_emit_ext_w[l] &&
                                       iso_emit_uimm_w[l] &&
                                       (iso_emit_op_w[l*6 +: 6] == 6'd59) &&
                                       (iso_emit_rd_w[l*6 +: 6] == 6'd0) &&
                                       (iso_emit_rs2_w[l*6 +: 6] == 6'd0) &&
                                       (iso_emit_rs3_w[l*6 +: 6] == 6'd0) &&
                                       !iso_emit_linmem_w[l];
                        if (iso_emit_linmem_w[l]) begin
                            if (!(lo_diff_v[32] ? hi_eq1_v : hi_eq0_v)) ok_all_v = 1'b0;
                        end else if (is_guard49_v) begin
                            if (raw_imm_v[63:49] != 15'd0) ok_all_v = 1'b0;
                        end else if (raw_imm_v[63:31] != {33{raw_imm_v[31]}}) begin
                            ok_all_v = 1'b0;
                        end
                        // ARCH-P0-09: Never cache bundles containing UOP_SYSTEM (class 3'd5) in UOC
                        if (iso_emit_class_w[l*3 +: 3] == 3'd5) begin
                            has_sys_v = 1'b1;
                        end
                        last_pc_v      = iso_emit_pc_w[l*64 +: 64];
                        lane_pcoff64_v = last_pc_v - eff_base_pc_v;
                        if ((last_pc_v < eff_base_pc_v) || (lane_pcoff64_v >= 64'd64)) begin
                            has_sys_v = 1'b1;
                        end
                        last_glen_v = (iso_emit_glen_w[l*4 +: 4] != 4'd0)
                                      ? iso_emit_glen_w[l*4 +: 4] : 4'd4;
                        open_macro_v = !iso_emit_ml_w[l] || iso_chain_more_w;
                        slot_v       = cnt_v[AF_IDX_W-1:0];

                        af_c_nxt_uop_valid_w[slot_v]                      = 1'b1;
                        af_c_nxt_uop_cls_w[int'(slot_v)*3 +: 3]           = iso_emit_class_w[l*3 +: 3];
                        af_c_nxt_uop_dom_w[int'(slot_v)*2 +: 2]           = iso_emit_domain_w[l*2 +: 2];
                        af_c_nxt_uop_rd_w[int'(slot_v)*6 +: 6]            = iso_emit_rd_w[l*6 +: 6];
                        af_c_nxt_uop_rs1_w[int'(slot_v)*6 +: 6]           = iso_emit_rs1_w[l*6 +: 6];
                        af_c_nxt_uop_rs2_w[int'(slot_v)*6 +: 6]           = iso_emit_rs2_w[l*6 +: 6];
                        af_c_nxt_uop_rs3_w[int'(slot_v)*6 +: 6]           = iso_emit_rs3_w[l*6 +: 6];
                        af_c_nxt_uop_op_w[int'(slot_v)*6 +: 6]            = iso_emit_op_w[l*6 +: 6];
                        af_c_nxt_uop_msz_w[int'(slot_v)*3 +: 3]           = iso_emit_msz_w[l*3 +: 3];
                        af_c_nxt_uop_aux_w[int'(slot_v)*3 +: 3]           = iso_emit_aux_w[l*3 +: 3];
                        af_c_nxt_uop_uimm_w[slot_v]                       = iso_emit_uimm_w[l];
                        af_c_nxt_uop_amo_w[slot_v]                        = iso_emit_amo_w[l];
                        af_c_nxt_uop_aq_w[slot_v]                         = iso_emit_aq_w[l];
                        af_c_nxt_uop_rl_w[slot_v]                         = iso_emit_rl_w[l];
                        af_c_nxt_uop_linmem_w[slot_v]                     = iso_emit_linmem_w[l];
                        af_c_nxt_uop_f0_w[slot_v]                         = iso_emit_f0_w[l];
                        af_c_nxt_uop_f1_w[slot_v]                         = iso_emit_f1_w[l];
                        af_c_nxt_uop_ztso_w[slot_v]                       = iso_emit_ztso_w[l];
                        af_c_nxt_uop_waux_w[slot_v]                       = iso_emit_waux_w[l];
                        af_c_nxt_uop_raux_w[slot_v]                       = iso_emit_raux_w[l];
                        af_c_nxt_uop_ext_w[slot_v]                        = iso_emit_ext_w[l];
                        af_c_nxt_uop_sa_w[slot_v]                         = iso_emit_sa_w[l];
                        af_c_nxt_uop_mprev_w[slot_v]                      = !iso_emit_mf_w[l];
                        af_c_nxt_uop_mnext_w[slot_v]                      = !iso_emit_ml_w[l];
                        af_c_nxt_uop_glen_w[int'(slot_v)*4 +: 4]          = last_glen_v;
                        af_c_nxt_uop_pcoff_w[int'(slot_v)*6 +: 6]         = lane_pcoff64_v[5:0];
                        af_c_nxt_uop_imm32_w[int'(slot_v)*32 +: 32]       = iso_emit_linmem_w[l] ? lo_diff_v[31:0] : raw_imm_v[31:0];
                        af_c_nxt_uop_imm_hi17_w[int'(slot_v)*17 +: 17]    = raw_imm_v[48:32];
                        if (iso_emit_class_w[l*3 +: 3] == 3'd1) begin
                            has_br_v   = 1'b1;
                            br_t_v     = raw_imm_v;
                            br_op_v    = iso_emit_op_w[l*6 +: 6];
                            br_rd_nz_v = (iso_emit_rd_w[l*6 +: 6] != 6'd0);
                            br_f1_v    = iso_emit_f1_w[l];
                            if (open_macro_v) begin
                                has_sys_v = 1'b1;
                            end
                        end
                        cnt_v = cnt_v + AF_CNT_W'(1);
                    end else if (!cut4_v && !ovf_v && !open_macro_v && iso_emit_mf_w[l] && !iso_chain_cont_w &&
                                 !stack_rat_en_o && (iso_ustate_ent_w == iso_ustate_ext_w) &&
                                 (iso_ustate_ent_w == eff_ustate_ent_v)) begin
                        cut4_v        = 1'b1;
                        cut4_end_pc_v = iso_emit_pc_w[l*64 +: 64];
                    end else begin
                        ovf_v        = 1'b1;
                        open_macro_v = !iso_emit_ml_w[l] || iso_chain_more_w;
                    end
                end
            end

            // Exact pipeline-aligned guest byte span (`end_pc - af_pc`), covering folded & 0-uop lanes (#659)!
            if (cut4_v) begin
                end_pc_v = cut4_end_pc_v;
            end else if ((EMIT_W >= 2) && (base_omni_ext_vec_w[29:28] == 2'd2) &&
                iso_emit_valid_w[0] && iso_emit_valid_w[1] &&
                (iso_emit_pc_w[0 +: 64] == iso_emit_pc_w[64 +: 64]) &&
                (iso_emit_class_w[3 +: 3] == 3'd1)) begin
                end_pc_v = iso_emit_pc_w[0 +: 64] +
                           {60'd0, (iso_emit_glen_w[0 +: 4] != 4'd0) ? iso_emit_glen_w[0 +: 4] : 4'd4} +
                           {60'd0, (iso_emit_glen_w[4 +: 4] != 4'd0) ? iso_emit_glen_w[4 +: 4] : 4'd4};
            end else if (iso_step_valid_w && !br_cut_v) begin
                end_pc_v = iso_end_pc_w;
            end else begin
                end_pc_v = last_pc_v + {60'd0, last_glen_v};
            end
            span64_v = end_pc_v - eff_base_pc_v;
            if ((span64_v == 64'd0) ||
                (span64_v > (uoc_auto_rf_sp0_only_i ? 64'd16 : 64'd64))) begin
                has_sys_v = 1'b1;
            end else begin
                af_c_nxt_gbytes_w = span64_v[6:0];
            end
            if (!af_active_q && (cnt_v > AF_CNT_W'(1)) && (af_c_nxt_gops_w == 4'd0)) begin
                af_c_nxt_gops_w = 4'(cnt_v);
            end

            if (uoc_auto_rf_sp0_only_i && stack_rat_en_o && (eff_sp_ent_v != 5'd0)) begin
                has_sys_v = 1'b1;
            end
            sp0_wait_v = (uoc_auto_rf_sp0_only_i && stack_rat_en_o && (eff_sp_ext_v != 5'd0)) ||
                         (uoc_canon_rat_en_i && stack_rat_en_o &&
                          !(EFF_COLD_MCP2_EN ? base_stack_rat_canon_w
                                             : ((eff_sp_ext_v == 5'd0) || base_stack_rat_canon_w)));

            af_c_nxt_imm_ok_w      = ok_all_v;
            af_c_nxt_has_sys_w     = has_sys_v;
            af_c_nxt_uop_cnt_w     = cnt_v;
            af_c_nxt_sp_exit_w     = eff_sp_ext_v;
            af_c_nxt_ustate_ext_w  = iso_ustate_ext_w;
            af_c_nxt_open_macro_w  = open_macro_v;
            af_c_nxt_next_seq_v_w  = stack_rat_en_o && !has_br_v && !has_sys_v && !ovf_v && !fetch_bundle_flush_i;
            af_c_nxt_next_seq_pc_w = end_pc_v;
            if (has_br_v) begin
                if (br_op_v == 6'd4) begin
                    af_c_nxt_tail_kind_w = (br_rd_nz_v || br_f1_v) ? 3'd3 : 3'd2;
                end else if (br_op_v == 6'd5) begin
                    af_c_nxt_tail_kind_w = br_rd_nz_v ? 3'd6 : (br_f1_v ? 3'd5 : 3'd4);
                end else begin
                    af_c_nxt_tail_kind_w = 3'd1;
                end
                af_c_nxt_br_tgt_w    = br_t_v;
            end
            if (ovf_v || ((open_macro_v || iso_loop_more_w) && (cnt_v >= AF_CNT_W'(EMIT_W)))) begin
                // Multi-beat macro or >EMIT_W loop_v26 op exceeded EMIT_W native uops: salvage last
                // canonical prefix if valid; never emit split gbytes==0 UOC chunks (strict I04-I06!).
                // Complete single-chunk <=EMIT_W loop_v26 ops still cache atomically with gbytes!=0 below.
                if (af_active_q && af_ckpt_valid_q) begin
                    af_c_nxt_uop_valid_w  = (EMIT_W'(1) << af_ckpt_cnt_q) - EMIT_W'(1);
                    af_c_nxt_uop_cnt_w    = af_ckpt_cnt_q;
                    af_c_nxt_gbytes_w     = af_ckpt_gbytes_q;
                    af_c_nxt_gops_w       = af_ckpt_gops_q;
                    af_c_nxt_sp_exit_w    = af_ckpt_sp_exit_q;
                    af_c_nxt_ustate_ext_w = af_ckpt_ustate_ext_q;
                    af_c_nxt_imm_ok_w     = af_ckpt_imm_ok_q;
                    af_c_nxt_has_sys_w    = 1'b0;
                    af_c_nxt_tail_kind_w  = 3'd0;
                    af_c_nxt_br_tgt_w     = 64'd0;
                    af_c_nxt_next_seq_v_w = 1'b0;
                    af_c_nxt_commit_w     = 1'b1;
                    af_c_nxt_active_w     = 1'b0;
                    af_c_nxt_ckpt_valid_w = 1'b0;
                    af_c_nxt_open_macro_w = 1'b0;
                    af_c_nxt_skip_macro_w = open_macro_v || iso_loop_more_w;
                end else begin
                    if (!open_macro_v && !iso_loop_more_w) begin
                        // Solo oversized >EMIT_W macro finished on this same cycle: pulse dummy commit (imm_ok=0)
                        // so core exits cold mode right after this 1 op instead of burning 14 cold ops.
                        af_c_nxt_tail_kind_w  = 3'd0;
                        af_c_nxt_imm_ok_w     = 1'b0;
                        af_c_nxt_commit_w     = 1'b1;
                    end else begin
                        af_c_nxt_commit_w     = 1'b0;
                    end
                    af_c_nxt_active_w     = 1'b0;
                    af_c_nxt_ckpt_valid_w = 1'b0;
                    af_c_nxt_open_macro_w = 1'b0;
                    af_c_nxt_skip_macro_w = open_macro_v || iso_loop_more_w;
                end
            end else if (open_macro_v || iso_loop_more_w) begin
                // Wait for remaining beats of multi-beat AtomicMacro or <=EMIT_W loop_v26 op
                af_c_nxt_active_w = 1'b1;
            end else if ((cnt_v >= AF_CNT_W'(EMIT_W)) || has_br_v || has_sys_v || !ok_all_v || fetch_bundle_flush_i) begin
                if ((cnt_v != '0) && !has_sys_v && ok_all_v && !sp0_wait_v) begin
                    af_c_nxt_commit_w = 1'b1;
                end else if (af_active_q && af_ckpt_valid_q) begin
                    af_c_nxt_uop_valid_w  = (EMIT_W'(1) << af_ckpt_cnt_q) - EMIT_W'(1);
                    af_c_nxt_uop_cnt_w    = af_ckpt_cnt_q;
                    af_c_nxt_gbytes_w     = af_ckpt_gbytes_q;
                    af_c_nxt_gops_w       = af_ckpt_gops_q;
                    af_c_nxt_sp_exit_w    = af_ckpt_sp_exit_q;
                    af_c_nxt_ustate_ext_w = af_ckpt_ustate_ext_q;
                    af_c_nxt_imm_ok_w     = af_ckpt_imm_ok_q;
                    af_c_nxt_has_sys_w    = 1'b0;
                    af_c_nxt_tail_kind_w  = 3'd0;
                    af_c_nxt_br_tgt_w     = 64'd0;
                    af_c_nxt_next_seq_v_w = stack_rat_en_o && !has_br_v && !has_sys_v && !ok_all_v && !fetch_bundle_flush_i;
                    af_c_nxt_commit_w     = 1'b1;
                end else if ((cnt_v != '0) && !has_sys_v && !ok_all_v && !sp0_wait_v) begin
                    // Solo uncacheable wide-imm op: pulse af_commit_q with af_imm_ok_q=0 (UOC rejects fill via
                    // rf_imm_pre_ok_i=0) so core exits cold mode right after this 1 op instead of 14 cold ops.
                    af_c_nxt_commit_w = 1'b1;
                end else begin
                    af_c_nxt_commit_w = 1'b0;
                end
                af_c_nxt_active_w     = 1'b0;
                af_c_nxt_ckpt_valid_w = 1'b0;
            end else begin
                af_c_nxt_active_w = 1'b1;
                if ((cnt_v != '0) && ok_all_v && !sp0_wait_v) begin
                    af_c_nxt_ckpt_valid_w      = 1'b1;
                    af_c_nxt_ckpt_cnt_w        = cnt_v;
                    af_c_nxt_ckpt_gbytes_w     = span64_v[6:0];
                    af_c_nxt_ckpt_gops_w       = !af_active_q
                                               ? ((cnt_v > AF_CNT_W'(1)) ? 4'(cnt_v)
                                                                         : (iso_fcons_v_w ? {1'b0, iso_fcons_ops_w} : 4'd1))
                                               : (af_gops_q + (iso_fcons_v_w ? {1'b0, iso_fcons_ops_w} : 4'd0));
                    af_c_nxt_ckpt_sp_exit_w    = eff_sp_ext_v;
                    af_c_nxt_ckpt_ustate_ext_w = iso_ustate_ext_w;
                    af_c_nxt_ckpt_imm_ok_w     = ok_all_v;
                end
            end
        end else if (iso_no_cache_w && iso_step_valid_w && !(|iso_emit_valid_w)) begin
            // 0-uop non-cached structured control marker: salvage canonical prefix & anchor next superblock at iso_end_pc_w!
            if (af_active_q && af_ckpt_valid_q) begin
                af_c_nxt_uop_valid_w  = (EMIT_W'(1) << af_ckpt_cnt_q) - EMIT_W'(1);
                af_c_nxt_uop_cnt_w    = af_ckpt_cnt_q;
                af_c_nxt_gbytes_w     = af_ckpt_gbytes_q;
                af_c_nxt_gops_w       = af_ckpt_gops_q;
                af_c_nxt_sp_exit_w    = af_ckpt_sp_exit_q;
                af_c_nxt_ustate_ext_w = af_ckpt_ustate_ext_q;
                af_c_nxt_imm_ok_w     = af_ckpt_imm_ok_q;
                af_c_nxt_has_sys_w    = 1'b0;
                af_c_nxt_tail_kind_w  = 3'd0;
                af_c_nxt_br_tgt_w     = 64'd0;
                af_c_nxt_commit_w     = 1'b1;
            end else begin
                af_c_nxt_uop_cnt_w    = '0;
                af_c_nxt_uop_valid_w  = '0;
                af_c_nxt_tail_kind_w  = 3'd0;
                af_c_nxt_imm_ok_w     = 1'b0;
                af_c_nxt_commit_w     = 1'b1;
            end
            af_c_nxt_active_w      = 1'b0;
            af_c_nxt_open_macro_w  = 1'b0;
            af_c_nxt_ckpt_valid_w  = 1'b0;
            af_c_nxt_next_seq_v_w  = stack_rat_en_o;
            af_c_nxt_next_seq_pc_w = iso_end_pc_w;
        end else if (af_active_q && (af_uop_cnt_q != '0) && !af_open_macro_q &&
                     !af_hold_open_i && !fetch_valid_i && !cold_pipe_busy_c &&
                     (!EFF_COLD_MCP2_EN || !cold_tick_c)) begin
            // Short 1..3-uop cold bundle finished streaming: auto-commit on idle cycle (or salvage canonical prefix)
            if (!(uoc_auto_rf_sp0_only_i && stack_rat_en_o && ({{(5-SP_W){1'b0}}, base_sp_depth_w} != 5'd0)) &&
                !(uoc_canon_rat_en_i && stack_rat_en_o && !base_stack_rat_canon_w)) begin
                af_c_nxt_sp_exit_w    = {{(5-SP_W){1'b0}}, base_sp_depth_w};
                af_c_nxt_commit_w     = !af_has_sys_q;
                af_c_nxt_active_w     = 1'b0;
                af_c_nxt_ckpt_valid_w = 1'b0;
            end else if (af_ckpt_valid_q) begin
                af_c_nxt_uop_valid_w  = (EMIT_W'(1) << af_ckpt_cnt_q) - EMIT_W'(1);
                af_c_nxt_uop_cnt_w    = af_ckpt_cnt_q;
                af_c_nxt_gbytes_w     = af_ckpt_gbytes_q;
                af_c_nxt_gops_w       = af_ckpt_gops_q;
                af_c_nxt_sp_exit_w    = af_ckpt_sp_exit_q;
                af_c_nxt_ustate_ext_w = af_ckpt_ustate_ext_q;
                af_c_nxt_imm_ok_w     = af_ckpt_imm_ok_q;
                af_c_nxt_has_sys_w    = 1'b0;
                af_c_nxt_tail_kind_w  = 3'd0;
                af_c_nxt_br_tgt_w     = 64'd0;
                af_c_nxt_next_seq_v_w = 1'b0;
                af_c_nxt_commit_w     = 1'b1;
                af_c_nxt_active_w     = 1'b0;
                af_c_nxt_ckpt_valid_w = 1'b0;
            end
        end
    end

    always_ff @(posedge warm_clk_w) begin : ff_uoc_auto_fill
        if (!rst_n_i) begin
            af_active_q          <= 1'b0;
            af_commit_q          <= 1'b0;
            af_open_macro_q      <= 1'b0;
            af_skip_macro_q      <= 1'b0;
            af_next_seq_v_q      <= 1'b0;
            af_next_seq_pc_q     <= 64'd0;
            af_exec_ok_q         <= 1'b0;
            af_ckpt_valid_q      <= 1'b0;
            af_ckpt_cnt_q        <= '0;
            af_ckpt_gbytes_q     <= 7'd0;
            af_ckpt_gops_q       <= 4'd0;
            af_ckpt_sp_exit_q    <= 5'd0;
            af_ckpt_ustate_ext_q <= 8'd0;
            af_ckpt_imm_ok_q     <= 1'b1;
            af_pc_q              <= 64'd0;
            af_sp_entry_q        <= 5'd0;
            af_sp_exit_q         <= 5'd0;
            af_ustate_ent_q      <= 8'd0;
            af_ustate_ext_q      <= 8'd0;
            af_gbytes_q          <= 7'd0;
            af_gops_q            <= 4'd0;
            af_tail_kind_q       <= 3'd0;
            af_br_tgt_q          <= 64'd0;
            af_uop_cnt_q         <= '0;
            af_uop_valid_q       <= '0;
            af_uop_cls_q         <= '0;
            af_uop_dom_q         <= '0;
            af_uop_rd_q          <= '0;
            af_uop_rs1_q         <= '0;
            af_uop_rs2_q         <= '0;
            af_uop_rs3_q         <= '0;
            af_uop_op_q          <= '0;
            af_uop_msz_q         <= '0;
            af_uop_aux_q         <= '0;
            af_uop_uimm_q        <= '0;
            af_uop_amo_q         <= '0;
            af_uop_aq_q          <= '0;
            af_uop_rl_q          <= '0;
            af_uop_linmem_q      <= '0;
            af_uop_f0_q          <= '0;
            af_uop_f1_q          <= '0;
            af_uop_ztso_q        <= '0;
            af_uop_waux_q        <= '0;
            af_uop_raux_q        <= '0;
            af_uop_ext_q         <= '0;
            af_uop_sa_q          <= '0;
            af_uop_mprev_q       <= '0;
            af_uop_mnext_q       <= '0;
            af_uop_glen_q        <= '0;
            af_uop_pcoff_q       <= '0;
            af_uop_imm32_q       <= '0;
            af_uop_imm_hi17_q    <= '0;
            af_imm_ok_q          <= 1'b1;
            af_has_sys_q         <= 1'b0;
            af_linmem_base_q     <= 64'd0;
        end else begin
            af_commit_q <= 1'b0;
            if (!uoc_auto_rf_en_i || flush_i || rollback_valid_i || fence_i_i || uoc_inv_all_i ||
                coh_inv_valid_i || uoc_scrub_busy_w || iso_trap_valid_w ||
                (!stack_rat_en_o && ext_state_sync_we_i && (af_uop_cnt_q == '0) && (af_gbytes_q == 7'd0))) begin
                af_active_q     <= 1'b0;
                af_open_macro_q <= 1'b0;
                af_skip_macro_q <= 1'b0;
                af_next_seq_v_q <= 1'b0;
                af_exec_ok_q    <= 1'b0;
                af_ckpt_valid_q <= 1'b0;
                af_uop_cnt_q    <= '0;
                af_uop_valid_q  <= '0;
                af_imm_ok_q     <= 1'b1;
                af_has_sys_q    <= 1'b0;
            end else if (native_uoc_mode_c) begin
                // Wave 20A ARCH-P0-04: Clean R01 Native UOC Auto-Fill Hook (zero hardcoded opcodes!)
                af_active_q     <= 1'b0;
                af_open_macro_q <= 1'b0;
                af_skip_macro_q <= 1'b0;
                af_next_seq_v_q <= 1'b0;
                af_ckpt_valid_q <= 1'b0;
                af_uop_cnt_q    <= '0;
                af_has_sys_q    <= 1'b0;
                if (uoc_en_i && nat_af_valid_i && !uoc_rf_valid_i && (|nat_af_uop_valid_i)) begin : blk_nat_af
                    logic        nat_ok_v;
                    logic        nat_sys_v;
                    logic [63:0] nat_imm_v;
                    nat_ok_v  = 1'b1;
                    nat_sys_v = 1'b0;
                    nat_imm_v = 64'd0;
                    af_pc_q           <= nat_af_pc_i;
                    af_sp_entry_q     <= 5'd0;
                    af_sp_exit_q      <= 5'd0;
                    af_ustate_ent_q   <= 8'd0;
                    af_ustate_ext_q   <= 8'd0;
                    af_gbytes_q       <= nat_af_bytes_i;
                    af_gops_q         <= nat_af_ops_i;
                    af_tail_kind_q    <= 3'd0;
                    af_br_tgt_q       <= 64'd0;
                    af_uop_valid_q    <= nat_af_uop_valid_i;
                    af_uop_cls_q      <= nat_af_uop_cls_i;
                    af_uop_dom_q      <= '0;
                    af_uop_rd_q       <= nat_af_uop_rd_i;
                    af_uop_rs1_q      <= nat_af_uop_rs1_i;
                    af_uop_rs2_q      <= nat_af_uop_rs2_i;
                    af_uop_rs3_q      <= '0;
                    af_uop_op_q       <= nat_af_uop_op_i;
                    af_uop_msz_q      <= nat_af_uop_msz_i;
                    af_uop_aux_q      <= nat_af_uop_aux_i;
                    af_uop_uimm_q     <= nat_af_uop_use_imm_i;
                    af_uop_amo_q      <= '0;
                    af_uop_aq_q       <= '0;
                    af_uop_rl_q       <= '0;
                    af_uop_linmem_q   <= '0;
                    af_uop_f0_q       <= '0;
                    af_uop_f1_q       <= '0;
                    af_uop_ztso_q     <= '0;
                    af_uop_waux_q     <= '0;
                    af_uop_raux_q     <= '0;
                    af_uop_ext_q      <= '0;
                    af_uop_sa_q       <= '0;
                    af_uop_mprev_q    <= '0;
                    af_uop_mnext_q    <= '0;
                    af_uop_glen_q     <= {EMIT_W{4'd4}};
                    af_uop_pcoff_q    <= '0;
                    af_uop_imm_hi17_q <= '0;
                    for (int unsigned nl = 0; nl < EMIT_W; nl = nl + 1) begin
                        nat_imm_v = nat_af_uop_imm_i[nl*64 +: 64];
                        af_uop_imm32_q[nl*32 +: 32] <= nat_imm_v[31:0];
                        if (nat_af_uop_valid_i[nl]) begin
                            if (nat_imm_v[63:31] != {33{nat_imm_v[31]}}) nat_ok_v = 1'b0;
                            if (nat_af_uop_cls_i[nl*3 +: 3] == 3'd5) nat_sys_v = 1'b1;
                        end
                    end
                    af_exec_ok_q <= fetch_exec_perm_ok_i;
                    af_imm_ok_q  <= nat_ok_v;
                    af_commit_q  <= nat_ok_v && !nat_sys_v && fetch_exec_perm_ok_i;
                end
            end else if (!chimera_entered_o || native_bypass_o) begin
                af_active_q     <= 1'b0;
                af_open_macro_q <= 1'b0;
                af_skip_macro_q <= 1'b0;
                af_next_seq_v_q <= 1'b0;
                af_exec_ok_q    <= 1'b0;
                af_ckpt_valid_q <= 1'b0;
                af_uop_cnt_q    <= '0;
                af_uop_valid_q  <= '0;
                af_imm_ok_q     <= 1'b1;
                af_has_sys_q    <= 1'b0;
            end else if (use_uc_c && !uoc_s2_squash_i) begin
                // Stage-2 warm hit: 1-gate late reset right at `af_*_q/D`
                af_active_q     <= 1'b0;
                af_open_macro_q <= 1'b0;
                af_next_seq_v_q <= 1'b0;
                af_exec_ok_q    <= 1'b0;
                af_ckpt_valid_q <= 1'b0;
                af_uop_cnt_q    <= '0;
                af_uop_valid_q  <= '0;
                af_imm_ok_q     <= 1'b1;
                af_has_sys_q    <= 1'b0;
            end else if (af_cold_late_hold_c) begin
                // Late Stage-2 OOB / squashed-hit hold (1-gate 2:1 mux right at `af_*_q/D`)
                af_gops_q <= af_no_fire_gops_w;
            end else begin
                af_active_q          <= af_c_nxt_active_w;
                af_commit_q          <= af_c_nxt_commit_w;
                af_open_macro_q      <= af_c_nxt_open_macro_w;
                af_skip_macro_q      <= af_c_nxt_skip_macro_w;
                af_next_seq_v_q      <= af_c_nxt_next_seq_v_w;
                af_next_seq_pc_q     <= af_c_nxt_next_seq_pc_w;
                af_exec_ok_q         <= af_c_nxt_exec_ok_w;
                af_ckpt_valid_q      <= af_c_nxt_ckpt_valid_w;
                af_ckpt_cnt_q        <= af_c_nxt_ckpt_cnt_w;
                af_ckpt_gbytes_q     <= af_c_nxt_ckpt_gbytes_w;
                af_ckpt_gops_q       <= af_c_nxt_ckpt_gops_w;
                af_ckpt_sp_exit_q    <= af_c_nxt_ckpt_sp_exit_w;
                af_ckpt_ustate_ext_q <= af_c_nxt_ckpt_ustate_ext_w;
                af_ckpt_imm_ok_q     <= af_c_nxt_ckpt_imm_ok_w;
                af_pc_q              <= af_c_nxt_pc_w;
                af_sp_entry_q        <= af_c_nxt_sp_entry_w;
                af_sp_exit_q         <= af_c_nxt_sp_exit_w;
                af_ustate_ent_q      <= af_c_nxt_ustate_ent_w;
                af_ustate_ext_q      <= af_c_nxt_ustate_ext_w;
                af_gbytes_q          <= af_c_nxt_gbytes_w;
                af_gops_q            <= af_c_nxt_gops_w;
                af_tail_kind_q       <= af_c_nxt_tail_kind_w;
                af_br_tgt_q          <= af_c_nxt_br_tgt_w;
                af_uop_cnt_q         <= af_c_nxt_uop_cnt_w;
                af_uop_valid_q       <= af_c_nxt_uop_valid_w;
                af_uop_cls_q         <= af_c_nxt_uop_cls_w;
                af_uop_dom_q         <= af_c_nxt_uop_dom_w;
                af_uop_rd_q          <= af_c_nxt_uop_rd_w;
                af_uop_rs1_q         <= af_c_nxt_uop_rs1_w;
                af_uop_rs2_q         <= af_c_nxt_uop_rs2_w;
                af_uop_rs3_q         <= af_c_nxt_uop_rs3_w;
                af_uop_op_q          <= af_c_nxt_uop_op_w;
                af_uop_msz_q         <= af_c_nxt_uop_msz_w;
                af_uop_aux_q         <= af_c_nxt_uop_aux_w;
                af_uop_uimm_q        <= af_c_nxt_uop_uimm_w;
                af_uop_amo_q         <= af_c_nxt_uop_amo_w;
                af_uop_aq_q          <= af_c_nxt_uop_aq_w;
                af_uop_rl_q          <= af_c_nxt_uop_rl_w;
                af_uop_linmem_q      <= af_c_nxt_uop_linmem_w;
                af_uop_f0_q          <= af_c_nxt_uop_f0_w;
                af_uop_f1_q          <= af_c_nxt_uop_f1_w;
                af_uop_ztso_q        <= af_c_nxt_uop_ztso_w;
                af_uop_waux_q        <= af_c_nxt_uop_waux_w;
                af_uop_raux_q        <= af_c_nxt_uop_raux_w;
                af_uop_ext_q         <= af_c_nxt_uop_ext_w;
                af_uop_sa_q          <= af_c_nxt_uop_sa_w;
                af_uop_mprev_q       <= af_c_nxt_uop_mprev_w;
                af_uop_mnext_q       <= af_c_nxt_uop_mnext_w;
                af_uop_glen_q        <= af_c_nxt_uop_glen_w;
                af_uop_pcoff_q       <= af_c_nxt_uop_pcoff_w;
                af_uop_imm32_q       <= af_c_nxt_uop_imm32_w;
                af_uop_imm_hi17_q    <= af_c_nxt_uop_imm_hi17_w;
                af_imm_ok_q          <= af_c_nxt_imm_ok_w;
                af_has_sys_q         <= af_c_nxt_has_sys_w;
                af_linmem_base_q     <= af_c_nxt_linmem_base_w;
            end
        end
    end

    logic                 use_af_rf_c;
    logic                 use_af_data_c;
    logic                 uoc_active_en_c;
    logic                 uoc_inv_all_c;
    logic [7:0]           eff_uoc_lk_ustate_c;
    logic [63:0]          uc_trace_br0_alt_pc_w;
    logic [EMIT_W*64-1:0] af_rf_imm64_c;

    logic                 uc_fast_ustate_fwd_c;
    logic                 uc_fast_sp_fwd_c;

    assign use_af_rf_c            = !uoc_rf_valid_i && af_commit_q;
    // Static mode select for 640-bit refill data muxes (keeps af_commit_q fanout == 1!)
    assign use_af_data_c          = !uoc_rf_valid_i && uoc_auto_rf_en_i;
    assign uoc_auto_rf_fired_o    = use_af_rf_c;
    assign eff_cur_parse_ustate_c = guest_uc_ustate_pend_q ? guest_uc_ustate_wdata_q : base_parse_ustate_w;
    assign eff_cur_sp_c           = guest_uc_sp_pend_q ? guest_uc_sp_wdata_q : {{(5-SP_W){1'b0}}, base_sp_depth_w};
    // W25-Perf #688 Cone 3: Drive Stage-1 speculative SRAM tag lookup (`lk_ustate_i` / `lk_sp_i`) from
    // registered `uc_fast_tag_hit_w` (~1.8 ns SS) + header `uoc_*_exit` (~5.4 ns SS), bypassing 4-lane
    // `!uc_any_oob_w && !filt_sys_hit_c`; `guest_uc_*_hit_fire_c` remains gated for architectural `*_pend_q`.
    assign uc_fast_ustate_fwd_c   = USTATE_TAG_EN && uc_fast_tag_hit_w && !uoc_s2_squash_i &&
                                    !native_bypass_o && out_ready_i && !nat_s2_hold_c;
    assign uc_fast_sp_fwd_c       = !uoc_lk_sp_ovr_i && !uoc_auto_rf_sp0_only_i &&
                                    stack_rat_en_o && uc_fast_tag_hit_w && !uoc_s2_squash_i &&
                                    !native_bypass_o && out_ready_i && !nat_s2_hold_c;
    assign eff_uoc_lk_ustate_c    = native_uoc_mode_c ? 8'd0
                                  : (uoc_lk_ustate_ovr_i ? uoc_lk_ustate_i
                                                         : ((SYNC_UOC_RD && uc_fast_ustate_fwd_c)
                                                            ? uoc_ustate_exit_w
                                                            : eff_cur_parse_ustate_c));

    always_ff @(posedge warm_clk_w) begin : ff_guest_uc_ustate_pend
        if (!rst_n_i || flush_i || rollback_valid_i || uoc_inv_all_c) begin
            guest_uc_ustate_pend_q  <= 1'b0;
            guest_uc_ustate_wdata_q <= 8'd0;
            guest_uc_sp_pend_q      <= 1'b0;
            guest_uc_sp_wdata_q     <= 5'd0;
        end else begin
            if (ext_state_sync_we_i) begin
                if (!WARM_ONLY_EN && (pend_rb_q || (ext_ustate_sync_wdata_i != base_parse_ustate_w))) begin
                    guest_uc_ustate_pend_q  <= 1'b1;
                    guest_uc_ustate_wdata_q <= ext_ustate_sync_wdata_i;
                end else begin
                    guest_uc_ustate_pend_q  <= 1'b0;
                end
                if (!WARM_ONLY_EN && stack_rat_en_o &&
                    (pend_rb_q ||
                     (ext_sp_sync_wdata_i != {{(5-SP_W){1'b0}}, base_sp_depth_w}) ||
                     ((ext_sp_sync_wdata_i != 5'd0) && !base_stack_rat_canon_w))) begin
                    guest_uc_sp_pend_q  <= 1'b1;
                    guest_uc_sp_wdata_q <= ext_sp_sync_wdata_i;
                end else begin
                    guest_uc_sp_pend_q  <= 1'b0;
                end
            end else begin
                if (guest_uc_hit_fire_c && !uoc_lk_ustate_ovr_i) begin
                    if (!WARM_ONLY_EN && (uoc_ustate_exit_w != eff_cur_parse_ustate_c)) begin
                        guest_uc_ustate_pend_q  <= 1'b1;
                        guest_uc_ustate_wdata_q <= uoc_ustate_exit_w;
                    end else if (!WARM_ONLY_EN && guest_uc_ustate_pend_q && !pend_rb_q &&
                                 (uoc_ustate_exit_w == base_parse_ustate_w)) begin
                        guest_uc_ustate_pend_q  <= 1'b0;
                    end
                end else if (guest_uc_ustate_pend_q && cold_step_c && !eff_base_rb_v_c) begin
                    guest_uc_ustate_pend_q <= 1'b0;
                end

                if (guest_uc_sp_hit_fire_c) begin
                    if (!WARM_ONLY_EN &&
                        ((uoc_sp_exit_o != eff_cur_sp_c) ||
                         ((uoc_sp_exit_o != 5'd0) && !base_stack_rat_canon_w))) begin
                        guest_uc_sp_pend_q  <= 1'b1;
                        guest_uc_sp_wdata_q <= uoc_sp_exit_o;
                    end else if (!WARM_ONLY_EN && guest_uc_sp_pend_q && !pend_rb_q &&
                                 (uoc_sp_exit_o == {{(5-SP_W){1'b0}}, base_sp_depth_w}) && base_stack_rat_canon_w) begin
                        guest_uc_sp_pend_q  <= 1'b0;
                    end
                end else if (guest_uc_sp_pend_q && cold_step_c && !eff_base_rb_v_c) begin
                    guest_uc_sp_pend_q <= 1'b0;
                end
            end
        end
    end

    for (genvar gi = 0; gi < EMIT_W; gi = gi + 1) begin : g_af_rf_imm64
        assign af_rf_imm64_c[gi*64 +: 64] = {15'd0, af_uop_imm_hi17_q[gi*17 +: 17], af_uop_imm32_q[gi*32 +: 32]};
    end

    // Wave 19B D1 + Wave 25 R16 Dual-Slot Warm DuC Preservation:
    // Under COLD_SHADOW_BANK_EN == 1, LEAVE / QUIESCING disables lookup/refill via `uoc_active_en_c`
    // WITHOUT flash-wiping resident warm lines (`base_uoc_bank_scrub_v_w` selectively scrubs only an
    // overwritten shadow bank, while `base_uoc_inv_all_w` flash-clears on XCMD_INVALIDATE / epoch wrap).
    assign uoc_active_en_c     = uoc_en_i && !flush_i && !rollback_valid_i &&
                                 (native_uoc_mode_c ||
                                  (chimera_entered_o && !native_bypass_o && (pack_state_o == PACK_ACTIVE)));
    assign uoc_inv_all_c       = fence_i_i || uoc_inv_all_i || base_uoc_inv_all_w ||
                                 (!COLD_SHADOW_BANK_EN && !native_uoc_mode_c &&
                                  (!chimera_entered_o || (pack_state_o == PACK_QUIESCING)));
    assign eff_uoc_lk_valid_c  = !uoc_scrub_busy_w &&
                                 (uoc_lk_valid_i ||
                                  (native_uoc_mode_c && native_valid_i[0] && !uoc_rf_valid_i && !use_af_rf_c));
    assign eff_uoc_lk_pc_c     = uoc_lk_valid_i ? uoc_lk_pc_i : native_pc_i[0 +: 64];

    if (SYNC_UOC_RD && EFF_COLD_MCP2_EN) begin : g_cold_uoc_s2_iso
        always_ff @(posedge warm_clk_w) begin : ff_uoc_s2_busy
            if (!rst_n_i || flush_i || rollback_valid_i || uoc_inv_all_c || coh_inv_valid_i || uoc_scrub_busy_w) begin
                uoc_s2_busy_q <= 1'b0;
            end else if (!nat_s2_hold_c) begin
                uoc_s2_busy_q <= uoc_active_en_c && eff_uoc_lk_valid_c;
            end
        end
        assign cold_uoc_block_c = uoc_s2_busy_q || (uoc_active_en_c && eff_uoc_lk_valid_c);
    end else begin : g_no_cold_uoc_s2_iso
        assign uoc_s2_busy_q    = 1'b0;
        assign cold_uoc_block_c = use_uc_c;
    end

    // Wave 27 Phase 2: Refill-time 4-lane backward dead-flag elimination (R01 == 0, 0 extra SRAM, 0 ns warm path).
    // Clears `wr_aux6` on an earlier integer ALU lane i when a later non-ext ALU lane j > i unconditionally
    // overwrites all 6 aux6 bits (`waux=1`, `raux=0`, `op != ALU_PASSB`, `!is_nop`) with no intervening lane
    // reading aux6 or crossing a potential trap/branch/ext boundary (LOAD/STORE/BRANCH/SYSTEM/FP/VEC/ext_alu).
    // Marks lanes i+1..j with `no_irq` so async interrupts defer <=3 cycles until j retires with exact saux6!
    logic [EMIT_W-1:0] af_uop_waux_opt_c;
    logic [EMIT_W-1:0] af_uop_no_irq_c;
    always_comb begin : comb_af_dead_flag_elim
        logic [EMIT_W-1:0] waux_v, elided_v, no_irq_v;
        logic              next_kills_v, pend_elided_v;
        waux_v       = af_uop_waux_q;
        elided_v     = '0;
        no_irq_v     = '0;
        next_kills_v = 1'b0;
        for (int idx = int'(EMIT_W) - 1; idx >= 0; idx = idx - 1) begin
            logic [2:0] cls_v;
            logic [5:0] op_v, rd_v, rs1_v;
            logic       uimm_v, w_v, r_v, ext_v, is_nop_v, full_wr_v, safe_pass_v;
            cls_v       = af_uop_cls_q[idx*3 +: 3];
            op_v        = af_uop_op_q[idx*6 +: 6];
            rd_v        = af_uop_rd_q[idx*6 +: 6];
            rs1_v       = af_uop_rs1_q[idx*6 +: 6];
            uimm_v      = af_uop_uimm_q[idx];
            w_v         = af_uop_waux_q[idx];
            r_v         = af_uop_raux_q[idx];
            ext_v       = af_uop_ext_q[idx];
            is_nop_v    = (rd_v == 6'd0) && uimm_v &&
                          (af_uop_imm32_q[idx*32 +: 32] == 32'd0) &&
                          (af_uop_imm_hi17_q[idx*17 +: 17] == 17'd0) &&
                          (rs1_v == 6'd0);
            full_wr_v   = af_uop_valid_q[idx] && (cls_v == 3'd0) && !ext_v &&
                          w_v && !r_v && !is_nop_v && (op_v != 6'd15);
            safe_pass_v = !af_uop_valid_q[idx] ||
                          (!r_v && (((cls_v == 3'd0) && !ext_v) || (cls_v == 3'd2)));
            if (af_uop_valid_q[idx] && (cls_v == 3'd0) && !ext_v && w_v && next_kills_v) begin
                waux_v[idx]   = 1'b0;
                elided_v[idx] = 1'b1;
            end
            if (full_wr_v) begin
                next_kills_v = 1'b1;
            end else if (!safe_pass_v) begin
                next_kills_v = 1'b0;
            end
        end
        pend_elided_v = 1'b0;
        for (int unsigned fi = 0; fi < EMIT_W; fi = fi + 1) begin
            if (pend_elided_v && af_uop_valid_q[fi]) begin
                no_irq_v[fi] = 1'b1;
                if (waux_v[fi]) begin
                    pend_elided_v = 1'b0;
                end
            end
            if (elided_v[fi]) begin
                pend_elided_v = 1'b1;
            end
        end
        af_uop_waux_opt_c = waux_v;
        af_uop_no_irq_c   = no_irq_v;
    end

    // W4 v3.0: 2-entry VPN->PPN history for exact cold-refill phys_ppn capture across page crossings
    logic [1:0]  af_last_vp_v_q;
    logic [51:0] af_last_vp_q   [0:1];
    logic [43:0] af_last_ppn_q  [0:1];
    logic        af_ppn_valid_q;
    logic [43:0] af_phys_ppn_q;

    always_ff @(posedge warm_clk_w) begin : ff_af_ppn_track
        if (!rst_n_i || uoc_inv_all_c) begin
            af_last_vp_v_q   <= 2'b00;
            af_last_vp_q[0]  <= 52'd0;
            af_last_vp_q[1]  <= 52'd0;
            af_last_ppn_q[0] <= 44'd0;
            af_last_ppn_q[1] <= 44'd0;
            af_ppn_valid_q   <= 1'b0;
            af_phys_ppn_q    <= 44'd0;
        end else begin
            if ((fetch_valid_i || uoc_lk_valid_i) && fetch_exec_perm_ok_i) begin
                logic [51:0] cur_vp_v;
                cur_vp_v = fetch_valid_i ? fetch_pc_i[63:12] : uoc_lk_pc_i[63:12];
                if (!af_last_vp_v_q[0] || (af_last_vp_q[0] != cur_vp_v)) begin
                    af_last_vp_v_q[1] <= af_last_vp_v_q[0];
                    af_last_vp_q[1]   <= af_last_vp_q[0];
                    af_last_ppn_q[1]  <= af_last_ppn_q[0];
                    af_last_vp_v_q[0] <= 1'b1;
                    af_last_vp_q[0]   <= cur_vp_v;
                    af_last_ppn_q[0]  <= fetch_phys_page_i;
                end else begin
                    af_last_ppn_q[0]  <= fetch_phys_page_i;
                end
            end

            if (!uoc_auto_rf_en_i || flush_i || rollback_valid_i || fence_i_i || uoc_inv_all_i ||
                coh_inv_valid_i || uoc_scrub_busy_w || iso_trap_valid_w ||
                native_uoc_mode_c || !chimera_entered_o || native_bypass_o ||
                (use_uc_c && !uoc_s2_squash_i)) begin
                af_ppn_valid_q <= 1'b0;
            end else if (!af_cold_late_hold_c && (af_c_nxt_active_w || af_c_nxt_commit_w)) begin
                if (!af_active_q || !af_ppn_valid_q || (af_c_nxt_pc_w[63:12] != af_pc_q[63:12])) begin
                    if (fetch_valid_i && fetch_exec_perm_ok_i && (fetch_pc_i[63:12] == af_c_nxt_pc_w[63:12])) begin
                        af_ppn_valid_q <= 1'b1;
                        af_phys_ppn_q  <= fetch_phys_page_i;
                    end else if (uoc_lk_valid_i && fetch_exec_perm_ok_i && (uoc_lk_pc_i[63:12] == af_c_nxt_pc_w[63:12])) begin
                        af_ppn_valid_q <= 1'b1;
                        af_phys_ppn_q  <= fetch_phys_page_i;
                    end else if (af_last_vp_v_q[0] && (af_last_vp_q[0] == af_c_nxt_pc_w[63:12])) begin
                        af_ppn_valid_q <= 1'b1;
                        af_phys_ppn_q  <= af_last_ppn_q[0];
                    end else if (af_last_vp_v_q[1] && (af_last_vp_q[1] == af_c_nxt_pc_w[63:12])) begin
                        af_ppn_valid_q <= 1'b1;
                        af_phys_ppn_q  <= af_last_ppn_q[1];
                    end else begin
                        af_ppn_valid_q <= 1'b0;
                    end
                end
            end
        end
    end

    // W4 v3.0: Refill-time 4-uop Peephole + SP-Delta Optimizer (Levers L2 + L3)
    // Purely combinational on cold autofill path (0 ns warm path impact, 0 extra SRAM, R01 == 0).
    localparam int unsigned UOC_UOP_W     = 94;
    localparam int unsigned UOC_HDR_EXT_W = EMIT_W + 93 + (USTATE_TAG_EN ? 8 : 0);

    logic [EMIT_W-1:0]    af_rf_uop_valid_c;
    logic [EMIT_W*3-1:0]  af_rf_uop_cls_c;
    logic [EMIT_W*2-1:0]  af_rf_uop_dom_c;
    logic [EMIT_W*6-1:0]  af_rf_uop_rd_c;
    logic [EMIT_W*6-1:0]  af_rf_uop_rs1_c;
    logic [EMIT_W*6-1:0]  af_rf_uop_rs2_c;
    logic [EMIT_W*6-1:0]  af_rf_uop_rs3_c;
    logic [EMIT_W*6-1:0]  af_rf_uop_op_c;
    logic [EMIT_W*3-1:0]  af_rf_uop_msz_c;
    logic [EMIT_W*3-1:0]  af_rf_uop_aux_c;
    logic [EMIT_W-1:0]    af_rf_uop_uimm_c;
    logic [EMIT_W-1:0]    af_rf_uop_amo_c;
    logic [EMIT_W-1:0]    af_rf_uop_aq_c;
    logic [EMIT_W-1:0]    af_rf_uop_rl_c;
    logic [EMIT_W-1:0]    af_rf_uop_linmem_c;
    logic [EMIT_W-1:0]    af_rf_uop_f0_c;
    logic [EMIT_W-1:0]    af_rf_uop_f1_c;
    logic [EMIT_W-1:0]    af_rf_uop_ztso_c;
    logic [EMIT_W-1:0]    af_rf_uop_waux_c;
    logic [EMIT_W-1:0]    af_rf_uop_raux_c;
    logic [EMIT_W-1:0]    af_rf_uop_ext_c;
    logic [EMIT_W-1:0]    af_rf_uop_sa_c;
    logic [EMIT_W-1:0]    af_rf_uop_mprev_c;
    logic [EMIT_W-1:0]    af_rf_uop_mnext_c;
    logic [EMIT_W-1:0]    af_rf_uop_no_irq_c;
    logic [EMIT_W*6-1:0]  af_rf_uop_pcoff_c;
    logic [EMIT_W*64-1:0] af_rf_uop_imm_c;
    logic [EMIT_W*32-1:0] af_rf_uop_imm32_c;
    logic [EMIT_W*4-1:0]  af_rf_uop_glen_c;
    logic                 af_rf_peep_imm_ok_c;

    if (PEEP_OPT_EN && (EMIT_W == 4)) begin : g_peephole
        logic [EMIT_W-1:0]    af_is_guard49_c;
        logic [EMIT_W*64-1:0] peep_in_imm64_c;
        logic [5:0]           peep_sp_reg_eff_c;
        logic                 peep_run_en_c;
        logic                 peep_use_out_c;

        logic [EMIT_W-1:0]    peep_out_valid_w;
        logic [EMIT_W*3-1:0]  peep_out_cls_w;
        logic [EMIT_W*2-1:0]  peep_out_dom_w;
        logic [EMIT_W*6-1:0]  peep_out_rd_w;
        logic [EMIT_W*6-1:0]  peep_out_rs1_w;
        logic [EMIT_W*6-1:0]  peep_out_rs2_w;
        logic [EMIT_W*6-1:0]  peep_out_rs3_w;
        logic [EMIT_W*6-1:0]  peep_out_op_w;
        logic [EMIT_W*3-1:0]  peep_out_msz_w;
        logic [EMIT_W*3-1:0]  peep_out_aux_w;
        logic [EMIT_W-1:0]    peep_out_uimm_w;
        logic [EMIT_W-1:0]    peep_out_amo_w;
        logic [EMIT_W-1:0]    peep_out_aq_w;
        logic [EMIT_W-1:0]    peep_out_rl_w;
        logic [EMIT_W-1:0]    peep_out_linmem_w;
        logic [EMIT_W-1:0]    peep_out_f0_w;
        logic [EMIT_W-1:0]    peep_out_f1_w;
        logic [EMIT_W-1:0]    peep_out_ztso_w;
        logic [EMIT_W-1:0]    peep_out_waux_w;
        logic [EMIT_W-1:0]    peep_out_raux_w;
        logic [EMIT_W-1:0]    peep_out_ext_w;
        logic [EMIT_W-1:0]    peep_out_sa_w;
        logic [EMIT_W-1:0]    peep_out_mprev_w;
        logic [EMIT_W-1:0]    peep_out_mnext_w;
        logic [EMIT_W-1:0]    peep_out_no_irq_w;
        logic [EMIT_W*6-1:0]  peep_out_pcoff_w;
        logic [EMIT_W*64-1:0] peep_out_imm_w;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [2:0]           peep_cnt_mov_w, peep_cnt_mem_w, peep_cnt_shx_w, peep_cnt_sp_w;
        logic [31:0]          peep_tot_mov_w /* verilator public_flat_rd */;
        logic [31:0]          peep_tot_mem_w /* verilator public_flat_rd */;
        logic [31:0]          peep_tot_shx_w /* verilator public_flat_rd */;
        logic [31:0]          peep_tot_sp_w  /* verilator public_flat_rd */;
        /* verilator lint_on UNUSEDSIGNAL */

        // Reconstruct true 64-bit signed immediates for normal lanes (preserving 49b guard & 32b linmem)
        for (genvar gp = 0; gp < EMIT_W; gp = gp + 1) begin : g_peep_in_imm
            assign af_is_guard49_c[gp] = (af_uop_cls_q[gp*3 +: 3] == 3'd0) &&
                                         af_uop_ext_q[gp] && af_uop_uimm_q[gp] &&
                                         (af_uop_op_q[gp*6 +: 6] == 6'd59) &&
                                         (af_uop_rd_q[gp*6 +: 6] == 6'd0) &&
                                         (af_uop_rs2_q[gp*6 +: 6] == 6'd0) &&
                                         (af_uop_rs3_q[gp*6 +: 6] == 6'd0) &&
                                         !af_uop_linmem_q[gp];
            assign peep_in_imm64_c[gp*64 +: 64] = af_is_guard49_c[gp]
                ? {15'd0, af_uop_imm_hi17_q[gp*17 +: 17], af_uop_imm32_q[gp*32 +: 32]}
                : (af_uop_linmem_q[gp]
                   ? {32'd0, af_uop_imm32_q[gp*32 +: 32]}
                   : {{32{af_uop_imm32_q[gp*32 + 31]}}, af_uop_imm32_q[gp*32 +: 32]});
        end

        // R01-clean SP register ID: software-configured via port or generic omni_cfg_i[21:16]
        // Gate off for native UOC reuse, Stack-RAT operand-stack guests, or debug bypass bit omni_cfg_i[22].
        assign peep_sp_reg_eff_c = (peep_sp_reg_id_i != 6'd0) ? peep_sp_reg_id_i : omni_cfg_i[21:16];
        assign peep_run_en_c     = !native_uoc_mode_c && !stack_rat_en_o && !omni_cfg_i[22];

        mosaic_chimera_peephole #(
            .EMIT_W                  (EMIT_W),
            .EXT_DISJOINT_SCRATCH_EN (EXT_DISJOINT_SCRATCH_EN)
        ) i_peephole (
            .clk_i                 (warm_clk_w),
            .rst_n_i               (rst_n_i),
            .rf_valid_i            (use_af_rf_c && peep_run_en_c),
            .sp_reg_id_i           (peep_sp_reg_eff_c),
            .peep_en_i             (peep_run_en_c),
            .sp_fold_en_i          (peep_run_en_c && (peep_sp_reg_eff_c != 6'd0)),
            .ext_rat_en_i          (ext_rat_en_i),
            .in_uop_valid_i        (af_uop_valid_q),
            .in_uop_cls_i          (af_uop_cls_q),
            .in_uop_dom_i          (af_uop_dom_q),
            .in_uop_rd_i           (af_uop_rd_q),
            .in_uop_rs1_i          (af_uop_rs1_q),
            .in_uop_rs2_i          (af_uop_rs2_q),
            .in_uop_rs3_i          (af_uop_rs3_q),
            .in_uop_op_i           (af_uop_op_q),
            .in_uop_msz_i          (af_uop_msz_q),
            .in_uop_aux_i          (af_uop_aux_q),
            .in_uop_use_imm_i      (af_uop_uimm_q),
            .in_uop_is_amo_i       (af_uop_amo_q),
            .in_uop_amo_aq_i       (af_uop_aq_q),
            .in_uop_amo_rl_i       (af_uop_rl_q),
            .in_uop_is_linmem_i    (af_uop_linmem_q),
            .in_uop_flag0_i        (af_uop_f0_q),
            .in_uop_flag1_i        (af_uop_f1_q),
            .in_uop_ztso_i         (af_uop_ztso_q),
            .in_uop_wr_aux6_i      (af_uop_waux_opt_c),
            .in_uop_rd_aux6_i      (af_uop_raux_q),
            .in_uop_ext_alu_i      (af_uop_ext_q),
            .in_uop_store_auth_i   (af_uop_sa_q),
            .in_uop_mcont_prev_i   (af_uop_mprev_q),
            .in_uop_mcont_next_i   (af_uop_mnext_q),
            .in_uop_no_irq_i       (af_uop_no_irq_c),
            .in_uop_pcoff_i        (af_uop_pcoff_q),
            .in_uop_imm_i          (peep_in_imm64_c),
            .out_uop_valid_o       (peep_out_valid_w),
            .out_uop_cls_o         (peep_out_cls_w),
            .out_uop_dom_o         (peep_out_dom_w),
            .out_uop_rd_o          (peep_out_rd_w),
            .out_uop_rs1_o         (peep_out_rs1_w),
            .out_uop_rs2_o         (peep_out_rs2_w),
            .out_uop_rs3_o         (peep_out_rs3_w),
            .out_uop_op_o          (peep_out_op_w),
            .out_uop_msz_o         (peep_out_msz_w),
            .out_uop_aux_o         (peep_out_aux_w),
            .out_uop_use_imm_o     (peep_out_uimm_w),
            .out_uop_is_amo_o      (peep_out_amo_w),
            .out_uop_amo_aq_o      (peep_out_aq_w),
            .out_uop_amo_rl_o      (peep_out_rl_w),
            .out_uop_is_linmem_o   (peep_out_linmem_w),
            .out_uop_flag0_o       (peep_out_f0_w),
            .out_uop_flag1_o       (peep_out_f1_w),
            .out_uop_ztso_o        (peep_out_ztso_w),
            .out_uop_wr_aux6_o     (peep_out_waux_w),
            .out_uop_rd_aux6_o     (peep_out_raux_w),
            .out_uop_ext_alu_o     (peep_out_ext_w),
            .out_uop_store_auth_o  (peep_out_sa_w),
            .out_uop_mcont_prev_o  (peep_out_mprev_w),
            .out_uop_mcont_next_o  (peep_out_mnext_w),
            .out_uop_no_irq_o      (peep_out_no_irq_w),
            .out_uop_pcoff_o       (peep_out_pcoff_w),
            .out_uop_imm_o         (peep_out_imm_w),
            .opt_mov_elided_o      (peep_cnt_mov_w),
            .opt_addi_mem_folded_o (peep_cnt_mem_w),
            .opt_shxadd_folded_o   (peep_cnt_shx_w),
            .opt_sp_folded_o       (peep_cnt_sp_w),
            .o_mov_elided_o        (peep_tot_mov_w),
            .o_addi_mem_folded_o   (peep_tot_mem_w),
            .o_shxadd_folded_o     (peep_tot_shx_w),
            .o_sp_folded_o         (peep_tot_sp_w)
        );

        // Guard against 0-uop bundle (e.g. solo cancelling SP-delta pair): fall back to unoptimized bundle
        assign peep_use_out_c = peep_run_en_c && (|peep_out_valid_w);

        assign af_rf_uop_valid_c  = peep_use_out_c ? peep_out_valid_w  : af_uop_valid_q;
        assign af_rf_uop_cls_c    = peep_use_out_c ? peep_out_cls_w    : af_uop_cls_q;
        assign af_rf_uop_dom_c    = peep_use_out_c ? peep_out_dom_w    : af_uop_dom_q;
        assign af_rf_uop_rd_c     = peep_use_out_c ? peep_out_rd_w     : af_uop_rd_q;
        assign af_rf_uop_rs1_c    = peep_use_out_c ? peep_out_rs1_w    : af_uop_rs1_q;
        assign af_rf_uop_rs2_c    = peep_use_out_c ? peep_out_rs2_w    : af_uop_rs2_q;
        assign af_rf_uop_rs3_c    = peep_use_out_c ? peep_out_rs3_w    : af_uop_rs3_q;
        assign af_rf_uop_op_c     = peep_use_out_c ? peep_out_op_w     : af_uop_op_q;
        assign af_rf_uop_msz_c    = peep_use_out_c ? peep_out_msz_w    : af_uop_msz_q;
        assign af_rf_uop_aux_c    = peep_use_out_c ? peep_out_aux_w    : af_uop_aux_q;
        assign af_rf_uop_uimm_c   = peep_use_out_c ? peep_out_uimm_w   : af_uop_uimm_q;
        assign af_rf_uop_amo_c    = peep_use_out_c ? peep_out_amo_w    : af_uop_amo_q;
        assign af_rf_uop_aq_c     = peep_use_out_c ? peep_out_aq_w     : af_uop_aq_q;
        assign af_rf_uop_rl_c     = peep_use_out_c ? peep_out_rl_w     : af_uop_rl_q;
        assign af_rf_uop_linmem_c = peep_use_out_c ? peep_out_linmem_w : af_uop_linmem_q;
        assign af_rf_uop_f0_c     = peep_use_out_c ? peep_out_f0_w     : af_uop_f0_q;
        assign af_rf_uop_f1_c     = peep_use_out_c ? peep_out_f1_w     : af_uop_f1_q;
        assign af_rf_uop_ztso_c   = peep_use_out_c ? peep_out_ztso_w   : af_uop_ztso_q;
        assign af_rf_uop_waux_c   = peep_use_out_c ? peep_out_waux_w   : af_uop_waux_opt_c;
        assign af_rf_uop_raux_c   = peep_use_out_c ? peep_out_raux_w   : af_uop_raux_q;
        assign af_rf_uop_ext_c    = peep_use_out_c ? peep_out_ext_w    : af_uop_ext_q;
        assign af_rf_uop_sa_c     = peep_use_out_c ? peep_out_sa_w     : af_uop_sa_q;
        assign af_rf_uop_mprev_c  = peep_use_out_c ? peep_out_mprev_w  : af_uop_mprev_q;
        assign af_rf_uop_mnext_c  = peep_use_out_c ? peep_out_mnext_w  : af_uop_mnext_q;
        assign af_rf_uop_no_irq_c = peep_use_out_c ? peep_out_no_irq_w : af_uop_no_irq_c;
        assign af_rf_uop_pcoff_c  = peep_use_out_c ? peep_out_pcoff_w  : af_uop_pcoff_q;
        assign af_rf_uop_imm_c    = peep_use_out_c ? peep_out_imm_w    : af_rf_imm64_c;

        // Re-check signed-32b immediate bounds on post-peephole lanes and remap per-lane guest_len
        always_comb begin : comb_peep_post_check
            logic        ok_v;
            logic [63:0] imm_v;
            logic        is_g49_v;
            logic [3:0]  glen_m_v;
            ok_v               = 1'b1;
            imm_v              = 64'd0;
            is_g49_v           = 1'b0;
            glen_m_v           = 4'd0;
            af_rf_uop_imm32_c  = af_uop_imm32_q;
            af_rf_uop_glen_c   = af_uop_glen_q;
            if (peep_use_out_c) begin
                af_rf_uop_glen_c = '0;
                for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
                    imm_v = peep_out_imm_w[k*64 +: 64];
                    af_rf_uop_imm32_c[k*32 +: 32] = imm_v[31:0];
                    is_g49_v = (peep_out_cls_w[k*3 +: 3] == 3'd0) &&
                               peep_out_ext_w[k] && peep_out_uimm_w[k] &&
                               (peep_out_op_w[k*6 +: 6] == 6'd59) &&
                               (peep_out_rd_w[k*6 +: 6] == 6'd0) &&
                               (peep_out_rs2_w[k*6 +: 6] == 6'd0) &&
                               (peep_out_rs3_w[k*6 +: 6] == 6'd0) &&
                               !peep_out_linmem_w[k];
                    if (peep_out_valid_w[k]) begin
                        if (is_g49_v) begin
                            if (imm_v[63:49] != 15'd0) ok_v = 1'b0;
                        end else if (!peep_out_linmem_w[k]) begin
                            if (imm_v[63:31] != {33{imm_v[31]}}) ok_v = 1'b0;
                        end
                        glen_m_v = af_uop_glen_q[k*4 +: 4];
                        for (int unsigned j = 0; j < EMIT_W; j = j + 1) begin
                            if (af_uop_valid_q[j] && (af_uop_pcoff_q[j*6 +: 6] == peep_out_pcoff_w[k*6 +: 6])) begin
                                glen_m_v = af_uop_glen_q[j*4 +: 4];
                            end
                        end
                        af_rf_uop_glen_c[k*4 +: 4] = glen_m_v;
                    end
                end
            end
            af_rf_peep_imm_ok_c = ok_v;
        end
    end else begin : g_no_peephole
        assign af_rf_uop_valid_c   = af_uop_valid_q;
        assign af_rf_uop_cls_c     = af_uop_cls_q;
        assign af_rf_uop_dom_c     = af_uop_dom_q;
        assign af_rf_uop_rd_c      = af_uop_rd_q;
        assign af_rf_uop_rs1_c     = af_uop_rs1_q;
        assign af_rf_uop_rs2_c     = af_uop_rs2_q;
        assign af_rf_uop_rs3_c     = af_uop_rs3_q;
        assign af_rf_uop_op_c      = af_uop_op_q;
        assign af_rf_uop_msz_c     = af_uop_msz_q;
        assign af_rf_uop_aux_c     = af_uop_aux_q;
        assign af_rf_uop_uimm_c    = af_uop_uimm_q;
        assign af_rf_uop_amo_c     = af_uop_amo_q;
        assign af_rf_uop_aq_c      = af_uop_aq_q;
        assign af_rf_uop_rl_c      = af_uop_rl_q;
        assign af_rf_uop_linmem_c  = af_uop_linmem_q;
        assign af_rf_uop_f0_c      = af_uop_f0_q;
        assign af_rf_uop_f1_c      = af_uop_f1_q;
        assign af_rf_uop_ztso_c    = af_uop_ztso_q;
        assign af_rf_uop_waux_c    = af_uop_waux_opt_c;
        assign af_rf_uop_raux_c    = af_uop_raux_q;
        assign af_rf_uop_ext_c     = af_uop_ext_q;
        assign af_rf_uop_sa_c      = af_uop_sa_q;
        assign af_rf_uop_mprev_c   = af_uop_mprev_q;
        assign af_rf_uop_mnext_c   = af_uop_mnext_q;
        assign af_rf_uop_no_irq_c  = af_uop_no_irq_c;
        assign af_rf_uop_pcoff_c   = af_uop_pcoff_q;
        assign af_rf_uop_imm_c     = af_rf_imm64_c;
        assign af_rf_uop_imm32_c   = af_uop_imm32_q;
        assign af_rf_uop_glen_c    = af_uop_glen_q;
        assign af_rf_peep_imm_ok_c = 1'b1;
    end

    // W4 v3.0: Inclusive Hardware-Secured L2-UOC (0 extra L1 SRAM ports, 100% H0 == H1 parity)
    logic                            uc_rf_commit_valid_w;
    logic                            uc_rf_commit_written_w;
    logic [EMIT_W*UOC_UOP_W-1:0]     uc_rf_commit_lanes_w;
    logic [UOC_HDR_EXT_W-1:0]        uc_rf_commit_hdr_w;
    logic [2:0]                      uc_rf_commit_cl_meta_w;
    logic                            l2_rf_fire_c;
    logic [63:0]                     l2_rf_pc_c;
    logic [4:0]                      l2_rf_sp_c;
    logic [7:0]                      l2_rf_ustate_c;
    logic [EMIT_W*UOC_UOP_W-1:0]     l2_rf_lanes_c;
    logic [UOC_HDR_EXT_W-1:0]        l2_rf_hdr_c;

    if (L2_UOC_EN && (EMIT_W == 4) && USTATE_TAG_EN) begin : g_l2_uoc
        logic                        l2_lk_inflight_q;
        logic                        l2_lk_aborted_q;
        logic                        l2_lk_ext_aborted_q;
        logic [63:0]                 l2_lk_pc_q;
        logic [4:0]                  l2_lk_sp_q;
        logic [7:0]                  l2_lk_ustate_q;

        logic                        l2_lk_ready_w;
        logic                        l2_lk_rsp_valid_w;
        logic                        l2_lk_rsp_hit_w;
        logic                        l2_lk_rsp_ready_c;
        logic [EMIT_W*UOC_UOP_W-1:0] l2_lk_rsp_lanes_w;
        logic [UOC_HDR_EXT_W-1:0]    l2_lk_rsp_hdr_w;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [2:0]                  l2_lk_rsp_cl_meta_w;
        logic [15:0]                 l2_code_gen_w;
        logic [31:0]                 l2_hit_ctr_w      /* verilator public_flat_rd */;
        logic [31:0]                 l2_miss_ctr_w     /* verilator public_flat_rd */;
        logic [31:0]                 l2_spill_wr_ctr_w /* verilator public_flat_rd */;
        logic [31:0]                 l2_sys_drop_ctr_w /* verilator public_flat_rd */;
        logic [31:0]                 l2_smc_inv_ctr_w  /* verilator public_flat_rd */;
        logic [31:0]                 l2_key_rot_ctr_w  /* verilator public_flat_rd */;
        /* verilator lint_on UNUSEDSIGNAL */

        // 1-entry non-blocking inclusive cold-refill spill skid buffer (clocked on un-gated clk_i)
        logic                        l2_spill_ready_w;
        logic                        l2sp_pend_q;
        logic [63:0]                 l2sp_pc_q;
        logic [43:0]                 l2sp_ppn_q;
        logic [15:0]                 l2sp_asid_q;
        logic [VMID_W-1:0]           l2sp_vmid_q;
        logic [31:0]                 l2sp_pack_hash_q;
        logic [7:0]                  l2sp_epoch_q;
        logic [7:0]                  l2sp_ustate_q;
        logic [4:0]                  l2sp_sp_q;
        logic [7:0]                  l2sp_mode_key_q;
        logic [EMIT_W*UOC_UOP_W-1:0] l2sp_lanes_q;
        logic [UOC_HDR_EXT_W-1:0]    l2sp_hdr_q;
        logic [2:0]                  l2sp_cl_meta_q;

        logic l2_inv_all_c;
        logic l2_sp_enq_c;
        assign l2_inv_all_c  = uoc_inv_all_i || base_uoc_inv_all_w;
        assign l2_sp_enq_c   = uc_rf_commit_valid_w && use_af_rf_c && !native_uoc_mode_c &&
                               af_ppn_valid_q && l2uoc_en_i && l2uoc_lock_i &&
                               !uoc_inv_all_c && !coh_inv_valid_i && !uoc_scrub_busy_w &&
                               !flush_i && !rollback_valid_i;

        assign l2_lk_rsp_ready_c = l2_lk_aborted_q || l2uoc_lk_abort_i || !l2_lk_rsp_hit_w ||
                                   (!uoc_rf_valid_i && !use_af_rf_c);
        assign l2_rf_fire_c      = l2_lk_rsp_valid_w && l2_lk_rsp_hit_w &&
                                   !l2_lk_aborted_q && !l2uoc_lk_abort_i &&
                                   !uoc_rf_valid_i && !use_af_rf_c &&
                                   !uoc_inv_all_c && !coh_inv_valid_i && !uoc_scrub_busy_w &&
                                   !flush_i && !rollback_valid_i;
        assign l2_rf_pc_c        = l2_lk_pc_q;
        assign l2_rf_sp_c        = l2_lk_sp_q;
        assign l2_rf_ustate_c    = l2_lk_ustate_q;
        assign l2_rf_lanes_c     = l2_lk_rsp_lanes_w;
        assign l2_rf_hdr_c       = l2_lk_rsp_hdr_w;

        assign l2_warm_wake_c        = l2uoc_lk_valid_i || l2_lk_inflight_q || l2_lk_rsp_valid_w;
        assign l2uoc_lk_ready_o      = l2_lk_ready_w && !l2_lk_inflight_q;
        // P0-1: On internal abort (e.g. XCMD_INVALIDATE / base_uoc_inv_all_w) when caller did NOT
        // assert l2uoc_lk_abort_i, still return l2uoc_lk_rsp_valid_o=1 with hit=0 (preventing
        // CL2_WAIT_RSP deadlock). Suppress response only when caller itself externally aborted.
        assign l2uoc_lk_rsp_valid_o  = l2_lk_rsp_valid_w && l2_lk_rsp_ready_c &&
                                       !l2uoc_lk_abort_i && !l2_lk_ext_aborted_q;
        assign l2uoc_lk_rsp_hit_o    = l2_rf_fire_c && uc_rf_commit_written_w;

        always_ff @(posedge clk_i) begin : ff_l2uoc_bridge
            if (!rst_n_i) begin
                l2_lk_inflight_q    <= 1'b0;
                l2_lk_aborted_q     <= 1'b0;
                l2_lk_ext_aborted_q <= 1'b0;
                l2_lk_pc_q          <= 64'd0;
                l2_lk_sp_q       <= 5'd0;
                l2_lk_ustate_q   <= 8'd0;
                l2sp_pend_q      <= 1'b0;
                l2sp_pc_q        <= 64'd0;
                l2sp_ppn_q       <= 44'd0;
                l2sp_asid_q      <= 16'd0;
                l2sp_vmid_q      <= {VMID_W{1'b0}};
                l2sp_pack_hash_q <= 32'd0;
                l2sp_epoch_q     <= 8'd0;
                l2sp_ustate_q    <= 8'd0;
                l2sp_sp_q        <= 5'd0;
                l2sp_mode_key_q  <= 8'd0;
                l2sp_lanes_q     <= '0;
                l2sp_hdr_q       <= '0;
                l2sp_cl_meta_q   <= 3'd0;
            end else begin
                // Track in-flight lookup and abort flags cleanly on un-gated clk_i
                if (l2_lk_rsp_valid_w && l2_lk_rsp_ready_c) begin
                    l2_lk_inflight_q    <= 1'b0;
                    l2_lk_aborted_q     <= 1'b0;
                    l2_lk_ext_aborted_q <= 1'b0;
                end else if (l2uoc_lk_valid_i && l2_lk_ready_w && !l2_lk_inflight_q && !l2uoc_lk_abort_i) begin
                    l2_lk_inflight_q    <= 1'b1;
                    l2_lk_aborted_q     <= 1'b0;
                    l2_lk_ext_aborted_q <= 1'b0;
                    l2_lk_pc_q          <= l2uoc_lk_pc_i;
                    l2_lk_sp_q          <= l2uoc_lk_sp_i;
                    l2_lk_ustate_q      <= l2uoc_lk_ustate_i;
                end else if (l2_lk_inflight_q) begin
                    if (l2uoc_lk_abort_i) begin
                        l2_lk_aborted_q     <= 1'b1;
                        l2_lk_ext_aborted_q <= 1'b1;
                    end else if (flush_i || rollback_valid_i ||
                                 uoc_inv_all_c || coh_inv_valid_i || uoc_scrub_busy_w) begin
                        l2_lk_aborted_q     <= 1'b1;
                    end
                end

                // Inclusive cold-refill spill skid buffer (flushed immediately on any SMC/inv_all)
                if (!l2uoc_en_i || !l2uoc_lock_i || uoc_inv_all_c || coh_inv_valid_i || uoc_scrub_busy_w) begin
                    l2sp_pend_q <= 1'b0;
                end else begin
                    if (l2sp_pend_q && l2_spill_ready_w) begin
                        l2sp_pend_q <= 1'b0;
                    end
                    if (l2_sp_enq_c && (!l2sp_pend_q || l2_spill_ready_w)) begin
                        l2sp_pend_q      <= 1'b1;
                        l2sp_pc_q        <= af_pc_q;
                        l2sp_ppn_q       <= af_phys_ppn_q;
                        l2sp_asid_q      <= fetch_asid_i;
                        l2sp_vmid_q      <= vmid_i;
                        l2sp_pack_hash_q <= pack_hash_o;
                        l2sp_epoch_q     <= decode_epoch_o;
                        l2sp_ustate_q    <= af_ustate_ent_q;
                        l2sp_sp_q        <= stack_rat_en_o ? af_sp_entry_q : 5'd0;
                        l2sp_mode_key_q  <= mode_key_i;
                        l2sp_lanes_q     <= uc_rf_commit_lanes_w;
                        l2sp_hdr_q       <= uc_rf_commit_hdr_w;
                        l2sp_cl_meta_q   <= uc_rf_commit_cl_meta_w;
                    end
                end
            end
        end

        mosaic_chimera_l2_uoc #(
            .EMIT_W    (EMIT_W),
            .UOP_W     (UOC_UOP_W),
            .HDR_EXT_W (UOC_HDR_EXT_W),
            .VMID_W    (VMID_W),
            .SRC_ID_W  (4)
        ) i_l2_uoc (
            .clk_i                  (clk_i),
            .rst_n_i                (rst_n_i),
            .l2uoc_en_i             (l2uoc_en_i),
            .l2uoc_lock_i           (l2uoc_lock_i),
            .l2uoc_base_i           (l2uoc_base_i),
            .l2uoc_size_mask_i      (l2uoc_size_mask_i),
            .exec_perm_ok_i         (fetch_exec_perm_ok_i),
            .trng_seed_i            (l2uoc_trng_seed_i),
            .trng_seed_valid_i      (l2uoc_trng_seed_valid_i),
            .coh_inv_valid_i        (coh_inv_valid_i),
            .fence_i_i              (fence_i_i),
            .inv_all_i              (l2_inv_all_c),
            .code_gen_o             (l2_code_gen_w),
            .lk_req_valid_i         (l2uoc_lk_valid_i && !l2_lk_inflight_q && !l2uoc_lk_abort_i),
            .lk_req_ready_o         (l2_lk_ready_w),
            .lk_req_guest_pc_i      (l2uoc_lk_pc_i),
            .lk_req_phys_ppn_i      (l2uoc_lk_ppn_i),
            .lk_req_asid_i          (fetch_asid_i),
            .lk_req_vmid_i          (vmid_i),
            .lk_req_pack_hash_i     (pack_hash_o),
            .lk_req_decode_epoch_i  (decode_epoch_o),
            .lk_req_ustate_entry_i  (l2uoc_lk_ustate_i),
            .lk_req_sp_entry_i      (stack_rat_en_o ? l2uoc_lk_sp_i : 5'd0),
            .lk_req_mode_key_i      (mode_key_i),
            .lk_rsp_valid_o         (l2_lk_rsp_valid_w),
            .lk_rsp_ready_i         (l2_lk_rsp_ready_c),
            .lk_rsp_hit_o           (l2_lk_rsp_hit_w),
            .lk_rsp_lanes_o         (l2_lk_rsp_lanes_w),
            .lk_rsp_hdr_o           (l2_lk_rsp_hdr_w),
            .lk_rsp_cl_meta_o       (l2_lk_rsp_cl_meta_w),
            .spill_valid_i          (l2sp_pend_q && !uoc_inv_all_c && !coh_inv_valid_i),
            .spill_ready_o          (l2_spill_ready_w),
            .spill_guest_pc_i       (l2sp_pc_q),
            .spill_phys_ppn_i       (l2sp_ppn_q),
            .spill_asid_i           (l2sp_asid_q),
            .spill_vmid_i           (l2sp_vmid_q),
            .spill_pack_hash_i      (l2sp_pack_hash_q),
            .spill_decode_epoch_i   (l2sp_epoch_q),
            .spill_ustate_entry_i   (l2sp_ustate_q),
            .spill_sp_entry_i       (l2sp_sp_q),
            .spill_mode_key_i       (l2sp_mode_key_q),
            .spill_lanes_i          (l2sp_lanes_q),
            .spill_hdr_i            (l2sp_hdr_q),
            .spill_cl_meta_i        (l2sp_cl_meta_q),
            .spill_has_trap_i       (1'b0),
            .mem_req_valid_o        (l2uoc_mem_req_valid_o),
            .mem_req_ready_i        (l2uoc_mem_req_ready_i),
            .mem_req_we_o           (l2uoc_mem_req_we_o),
            .mem_req_addr_o         (l2uoc_mem_req_addr_o),
            .mem_req_wdata_o        (l2uoc_mem_req_wdata_o),
            .mem_req_src_id_o       (l2uoc_mem_req_src_id_o),
            .mem_rsp_valid_i        (l2uoc_mem_rsp_valid_i),
            .mem_rsp_ready_o        (l2uoc_mem_rsp_ready_o),
            .mem_rsp_rdata_i        (l2uoc_mem_rsp_rdata_i),
            .mem_rsp_err_i          (l2uoc_mem_rsp_err_i),
            .o_lk_hit_ctr_o         (l2_hit_ctr_w),
            .o_lk_miss_ctr_o        (l2_miss_ctr_w),
            .o_spill_wr_ctr_o       (l2_spill_wr_ctr_w),
            .o_mac_err_ctr_o        (o_l2uoc_mac_err_ctr_o),
            .o_sys_spill_drop_ctr_o (l2_sys_drop_ctr_w),
            .o_smc_inv_ctr_o        (l2_smc_inv_ctr_w),
            .o_key_rot_ctr_o        (l2_key_rot_ctr_w)
        );
    end else begin : g_no_l2_uoc
        assign l2_rf_fire_c          = 1'b0;
        assign l2_rf_pc_c            = 64'd0;
        assign l2_rf_sp_c            = 5'd0;
        assign l2_rf_ustate_c        = 8'd0;
        assign l2_rf_lanes_c         = '0;
        assign l2_rf_hdr_c           = '0;
        assign l2_warm_wake_c        = 1'b0;
        assign l2uoc_lk_ready_o      = 1'b0;
        assign l2uoc_lk_rsp_valid_o  = 1'b0;
        assign l2uoc_lk_rsp_hit_o    = 1'b0;
        assign l2uoc_mem_req_valid_o = 1'b0;
        assign l2uoc_mem_req_we_o    = 1'b0;
        assign l2uoc_mem_req_addr_o  = 64'd0;
        assign l2uoc_mem_req_wdata_o = 512'd0;
        assign l2uoc_mem_req_src_id_o= 4'd0;
        assign l2uoc_mem_rsp_ready_o = 1'b1;
        assign o_l2uoc_mac_err_ctr_o = 32'd0;
    end

    mosaic_chimera_uop_cache #(
        .ENTRIES             (EFF_UOC_ENTRIES),
        .WAYS                (EFF_UOC_WAYS),
        .EMIT_W              (EMIT_W),
        .CALL_DEPTH          (CSTACK_DEPTH),
        .FRAME_WIN           (EFF_FRAME_WIN),
        .SKEWED_XOR_WAYS     (SKEWED_XOR_WAYS),
        .UOC_WAY4_HI_XOR_EN  (UOC_WAY4_HI_XOR_EN),
        .SYNC_UOC_RD         (SYNC_UOC_RD),
        .VMID_W              (VMID_W),
        .USTATE_TAG_EN       (USTATE_TAG_EN),
        .USE_ICS55_HARD_SRAM (USE_ICS55_HARD_SRAM),
        .COLD_SHADOW_BANK_EN (COLD_SHADOW_BANK_EN),
        .CALL_STACK_EN       (CALL_STACK_EN)
    ) i_uop_cache (
        .clk_i               (warm_clk_w),
        .rst_n_i             (rst_n_i),
        .en_i                (uoc_active_en_c),
        .active_bank_i       (native_uoc_mode_c ? 1'b0 : base_active_bank_w),
        .bank_scrub_v_i      (base_uoc_bank_scrub_v_w),
        .bank_scrub_id_i     (base_uoc_bank_scrub_id_w),
        .switch_bank_v_i     (base_uoc_switch_bank_v_w),
        .switch_bank_id_i    (base_active_bank_w),
        .switch_new_epoch_i  (decode_epoch_o),
        .stack_rat_en_i      (native_uoc_mode_c ? 1'b0 : stack_rat_en_o),
        .exec_perm_ok_i      (fetch_exec_perm_ok_i),
        .linmem_guard_en_i   (native_uoc_mode_c ? 1'b0 : (fe_linmem_guard_en_w || fe_linmem_en_w)),
        .mode_key_i          (mode_key_i),
        .vmid_i              (vmid_i),
        .asid_i              (fetch_asid_i),
        .pack_hash_i         (native_uoc_mode_c ? 32'd0 : pack_hash_o),
        .decode_epoch_i      (native_uoc_mode_c ? 8'd0  : decode_epoch_o),
        .code_gen_i          (fetch_code_gen_i),
        .ztso_en_i           (native_uoc_mode_c ? 1'b0  : ztso_en_o),
        .linmem_en_i         (native_uoc_mode_c ? 1'b0  : fe_linmem_en_w),
        .linmem_base_i       (fe_linmem_base_w),
        .linmem_limit_i      (fe_linmem_limit_w),
        .inv_all_i           (uoc_inv_all_c),
        .coh_inv_valid_i     (coh_inv_valid_i),
        .coh_inv_pc_i        (coh_inv_addr_i),
        .coh_inv_all_i       (coh_inv_all_i),
        .coh_inv_has_cl1_i   (coh_inv_has_cl1_i),
        .coh_inv_cl1_i       (coh_inv_cl1_i),
        .uoc_scrub_busy_o    (uoc_scrub_busy_w),
        .lk_valid_i          (eff_uoc_lk_valid_c),
        .lk_pc_i             (eff_uoc_lk_pc_c),
        .lk_sp_i             (native_uoc_mode_c ? 5'd0
                              : (uoc_lk_sp_ovr_i ? uoc_lk_sp_i
                                                 : ((SYNC_UOC_RD && uc_fast_sp_fwd_c) ? uoc_sp_exit_o : uoc_lk_sp_i))),
        .lk_canon_rat_ok_i   (native_uoc_mode_c ? 1'b1
                              : (uoc_canon_rat_en_i
                                 ? (uoc_lk_sp_ovr_i ? uoc_lk_canon_rat_ok_i
                                                    : (uoc_lk_canon_rat_ok_i && iso_stack_rat_canon_w))
                                 : 1'b1)),
        .uoc_way_lock_mask_i (uoc_way_lock_mask_i[EFF_UOC_WAYS-1:0]),
        .lk_hold_i           (nat_s2_hold_c),
        .lk_ustate_i         (eff_uoc_lk_ustate_c),
        .lk_hit_o            (uc_raw_hit_w),
        .lk_raw_tag_hit_o    (uc_fast_tag_hit_w),
        .lk_uop_valid_o      (uc_uop_valid_w),
        .lk_uop_cls_o        (uc_uop_cls_w),
        .lk_uop_dom_o        (uc_uop_dom_w),
        .lk_uop_rd_o         (uc_uop_rd_w),
        .lk_uop_rs1_o        (uc_uop_rs1_w),
        .lk_uop_rs2_o        (uc_uop_rs2_w),
        .lk_uop_rs3_o        (uc_uop_rs3_w),
        .lk_uop_op_o         (uc_uop_op_w),
        .lk_uop_msz_o        (uc_uop_msz_w),
        .lk_uop_aux_o        (uc_uop_aux_w),
        .lk_uop_use_imm_o    (uc_uop_uimm_w),
        .lk_uop_is_amo_o     (uc_uop_amo_w),
        .lk_uop_amo_aq_o     (uc_uop_aq_w),
        .lk_uop_amo_rl_o     (uc_uop_rl_w),
        .lk_uop_is_linmem_o  (uc_uop_linmem_w),
        .lk_uop_bounds_ok_o  (uc_uop_bok_w),
        .lk_uop_oob_o        (uc_uop_oob_w),
        .lk_uop_flag0_o      (uc_uop_f0_w),
        .lk_uop_flag1_o      (uc_uop_f1_w),
        .lk_uop_ztso_o       (uc_uop_ztso_w),
        .lk_uop_wr_aux6_o    (uc_uop_waux_w),
        .lk_uop_rd_aux6_o    (uc_uop_raux_w),
        .lk_uop_ext_alu_o    (uc_uop_ext_w),
        .lk_uop_macro_first_o(uc_uop_mf_w),
        .lk_uop_macro_last_o (uc_uop_ml_w),
        .lk_uop_store_auth_o (uc_uop_sa_w),
        .lk_uop_no_irq_o     (uc_uop_no_irq_w),
        .lk_uop_pcoff_o      (uc_uop_pcoff_w),
        .lk_uop_imm_o        (uc_uop_imm_w),
        .lk_guest_bytes_o    (uoc_guest_bytes_o),
        .lk_guest_ops_o      (uoc_guest_ops_o),
        .lk_sp_exit_o        (uoc_sp_exit_o),
        .lk_tail_kind_o      (uoc_tail_kind_o),
        .lk_fallthrough_pc_o (uoc_fallthrough_pc_o),
        .lk_branch_tgt_pc_o  (uoc_branch_tgt_pc_o),
        .lk_canon_rat_o      (uoc_canon_rat_o),
        .lk_trace_has_br0_o  (uoc_trace_has_br0_o),
        .lk_trace_br0_slot_o (uoc_trace_br0_slot_o),
        .lk_trace_br0_pred_taken_o (uoc_trace_br0_pred_taken_o),
        .lk_trace_br0_alt_pc_o (uc_trace_br0_alt_pc_w),
        .lk_trace_br0_alt_sp_o (uoc_trace_br0_alt_sp_o),
        .lk_any_oob_o        (uc_any_oob_w),
        .lk_oob_off_o        (uc_oob_off_w),
        .lk_ustate_exit_o    (uoc_ustate_exit_w),
        .lk_uop_is_guard_o   (uc_is_guard_unused_w),
        .lk_uop_is_fold_csum_o(uc_is_fold_csum_unused_w),
        .rf_valid_i          (uoc_rf_valid_i || use_af_rf_c || l2_rf_fire_c),
        .rf_pc_i             (l2_rf_fire_c ? l2_rf_pc_c          : (use_af_data_c ? af_pc_q         : uoc_rf_pc_i)),
        .rf_sp_entry_i       (l2_rf_fire_c ? l2_rf_sp_c          : (use_af_data_c ? af_sp_entry_q   : uoc_rf_sp_entry_i)),
        .rf_sp_exit_i        (use_af_data_c ? af_sp_exit_q    : uoc_rf_sp_exit_i),
        .rf_guest_bytes_i    (l2_rf_fire_c ? l2_rf_hdr_c[50:44]  : (use_af_data_c ? af_gbytes_q     : uoc_rf_guest_bytes_i)),
        .rf_guest_ops_i      (use_af_data_c ? af_gops_q       : uoc_rf_guest_ops_i),
        .rf_tail_kind_i      (use_af_data_c ? af_tail_kind_q  : uoc_rf_tail_kind_i),
        .rf_branch_tgt_pc_i  (use_af_data_c ? af_br_tgt_q     : uoc_rf_branch_tgt_pc_i),
        .rf_canon_rat_i      (use_af_data_c ? 1'b1            : uoc_rf_canon_rat_i),
        .rf_trace_has_br0_i  (use_af_data_c ? 1'b0            : uoc_rf_trace_has_br0_i),
        .rf_trace_br0_slot_i (use_af_data_c ? 2'd0            : uoc_rf_trace_br0_slot_i),
        .rf_trace_br0_pred_taken_i (use_af_data_c ? 1'b0      : uoc_rf_trace_br0_pred_taken_i),
        .rf_trace_br0_alt_pc_i (use_af_data_c ? 64'd0         : uoc_rf_trace_br0_alt_pc_i),
        .rf_trace_br0_alt_sp_i (use_af_data_c ? 5'd0          : uoc_rf_trace_br0_alt_sp_i),
        .rf_uop_valid_i      (use_af_data_c ? af_rf_uop_valid_c  : uoc_rf_uop_valid_i),
        .rf_uop_cls_i        (use_af_data_c ? af_rf_uop_cls_c    : uoc_rf_uop_cls_i),
        .rf_uop_dom_i        (use_af_data_c ? af_rf_uop_dom_c    : uoc_rf_uop_dom_i),
        .rf_uop_rd_i         (use_af_data_c ? af_rf_uop_rd_c     : uoc_rf_uop_rd_i),
        .rf_uop_rs1_i        (use_af_data_c ? af_rf_uop_rs1_c    : uoc_rf_uop_rs1_i),
        .rf_uop_rs2_i        (use_af_data_c ? af_rf_uop_rs2_c    : uoc_rf_uop_rs2_i),
        .rf_uop_rs3_i        (use_af_data_c ? af_rf_uop_rs3_c    : uoc_rf_uop_rs3_i),
        .rf_uop_op_i         (use_af_data_c ? af_rf_uop_op_c     : uoc_rf_uop_op_i),
        .rf_uop_msz_i        (use_af_data_c ? af_rf_uop_msz_c    : uoc_rf_uop_msz_i),
        .rf_uop_aux_i        (use_af_data_c ? af_rf_uop_aux_c    : uoc_rf_uop_aux_i),
        .rf_uop_use_imm_i    (use_af_data_c ? af_rf_uop_uimm_c   : uoc_rf_uop_use_imm_i),
        .rf_uop_is_amo_i     (use_af_data_c ? af_rf_uop_amo_c    : uoc_rf_uop_is_amo_i),
        .rf_uop_amo_aq_i     (use_af_data_c ? af_rf_uop_aq_c     : uoc_rf_uop_amo_aq_i),
        .rf_uop_amo_rl_i     (use_af_data_c ? af_rf_uop_rl_c     : uoc_rf_uop_amo_rl_i),
        .rf_uop_is_linmem_i  (native_uoc_mode_c ? '0 : (use_af_data_c ? af_rf_uop_linmem_c : uoc_rf_uop_is_linmem_i)),
        .rf_uop_flag0_i      (use_af_data_c ? af_rf_uop_f0_c     : uoc_rf_uop_flag0_i),
        .rf_uop_flag1_i      (use_af_data_c ? af_rf_uop_f1_c     : uoc_rf_uop_flag1_i),
        .rf_uop_ztso_i       (use_af_data_c ? af_rf_uop_ztso_c   : uoc_rf_uop_ztso_i),
        .rf_uop_wr_aux6_i    (use_af_data_c ? af_rf_uop_waux_c   : uoc_rf_uop_wr_aux6_i),
        .rf_uop_rd_aux6_i    (use_af_data_c ? af_rf_uop_raux_c   : uoc_rf_uop_rd_aux6_i),
        .rf_uop_ext_alu_i    (use_af_data_c ? af_rf_uop_ext_c    : uoc_rf_uop_ext_alu_i),
        .rf_uop_store_auth_i (use_af_data_c ? af_rf_uop_sa_c     : uoc_rf_uop_store_auth_i),
        .rf_uop_macro_cont_prev_i (use_af_data_c ? af_rf_uop_mprev_c : uoc_rf_uop_macro_cont_prev_i),
        .rf_uop_macro_cont_next_i (use_af_data_c ? af_rf_uop_mnext_c : uoc_rf_uop_macro_cont_next_i),
        .rf_uop_no_irq_i          (use_af_data_c ? af_rf_uop_no_irq_c : '0),
        .rf_uop_pcoff_i           (use_af_data_c ? af_rf_uop_pcoff_c  : uoc_rf_uop_pcoff_i),
        .rf_uop_imm_i        (use_af_data_c ? af_rf_uop_imm_c    : uoc_rf_uop_imm_i),
        .rf_imm_prechecked_i (!l2_rf_fire_c && use_af_data_c),
        .rf_imm_pre_ok_i     (af_imm_ok_q && af_rf_peep_imm_ok_c &&
                              (native_uoc_mode_c || (fe_linmem_base_w == af_linmem_base_q))),
        .rf_imm_pre_packed_i (af_rf_uop_imm32_c),
        .rf_exec_perm_ok_i   (af_exec_ok_q),
        .rf_ustate_i         (l2_rf_fire_c ? l2_rf_ustate_c      : (use_af_data_c ? af_ustate_ent_q : uoc_rf_ustate_i)),
        .rf_ustate_exit_i    (use_af_data_c ? af_ustate_ext_q : uoc_rf_ustate_exit_i),
        .rf_raw_en_i         (l2_rf_fire_c),
        .rf_raw_lanes_i      (l2_rf_lanes_c),
        .rf_raw_hdr_i        (l2_rf_hdr_c),
        .rf_commit_valid_o   (uc_rf_commit_valid_w),
        .rf_commit_written_o (uc_rf_commit_written_w),
        .rf_commit_lanes_o   (uc_rf_commit_lanes_w),
        .rf_commit_hdr_o     (uc_rf_commit_hdr_w),
        .rf_commit_cl_meta_o (uc_rf_commit_cl_meta_w),
        .call_push_i         (call_push_i),
        .call_pop_i          (call_pop_i),
        .call_ret_pc_i       (call_ret_pc_i),
        .call_caller_sp_i    (call_caller_sp_i),
        .call_ret_pc_o       (call_ret_pc_o),
        .call_caller_sp_o    (call_caller_sp_o),
        .call_win_id_o       (call_win_id_o),
        .call_depth_o        (call_depth_o),
        .frame_spill_req_o   (frame_spill_req_o),
        .frame_fill_req_o    (frame_fill_req_o),
        .o_uc_hit_ctr_o      (o_uc_hit_ctr_o),
        .o_uc_miss_ctr_o     (o_uc_miss_ctr_o),
        .o_uc_fill_ctr_o     (o_uc_fill_ctr_o),
        .o_uc_inv_ctr_o      (uc_inv_ctr_unused_w)
    );

    // Output Mux: 1-Cycle Warm Uop-Cache Fast Path (Guest or Native Reuse) vs Isolated Cold Path
    // + Wave 19B D3 Live Guest UOP_SYSTEM Intercept Filter (`sys_intercept_mask_i`)
    logic [EMIT_W-1:0]    pre_emit_valid_c;
    logic [EMIT_W*3-1:0]  pre_emit_class_c;
    logic [EMIT_W*6-1:0]  pre_emit_op_c;
    logic [EMIT_W*64-1:0] pre_emit_pc_c;
    logic [EMIT_W-1:0]    filt_emit_valid_c;
    logic [EMIT_W-1:0]    filt_sys_int_c;
    logic [4:0]           filt_sys_op_c;
    logic [63:0]          filt_sys_pc_c;

    assign uc_eff_raw_hit_c = uc_raw_hit_w && !uoc_s2_squash_i;
    assign uc_eff_any_oob_c = uc_any_oob_w && !uoc_s2_squash_i;

    logic [EMIT_W-1:0] lane_intercept_c;
    mosaic_chimera_emit_policy #(.EMIT_W(EMIT_W)) i_emit_policy (
        .native_i(native_bypass_o), .raw_hit_i(uc_eff_raw_hit_c), .oob_i(uc_eff_any_oob_c),
        .mask_i(sys_intercept_mask_i),
        .warm_valid_i(uc_uop_valid_w), .cold_valid_i(iso_emit_valid_w),
        .warm_class_i(uc_uop_cls_w), .cold_class_i(iso_emit_class_w),
        .warm_op_i(uc_uop_op_w), .cold_op_i(iso_emit_op_w),
        .warm_auth_i(uc_uop_sa_w), .cold_auth_i(iso_emit_sa_w),
        .warm_last_i(uc_uop_ml_w), .cold_last_i(iso_emit_ml_w),
        .hit_o(uoc_hit_o), .use_warm_o(use_uc_c),
        .intercept_o(lane_intercept_c), .store_auth_o(emit_store_auth_o)
    );
    assign pre_emit_valid_c  = use_uc_c ? uc_uop_valid_w : (uc_eff_any_oob_c ? '0 : iso_emit_valid_w);
    assign pre_emit_class_c  = use_uc_c ? uc_uop_cls_w   : iso_emit_class_w;
    assign pre_emit_op_c     = use_uc_c ? uc_uop_op_w    : iso_emit_op_w;
    // P0-R2-1: Reconstruct exact per-lane guest PC (`uoc_hit_pc_c + lane_pcoff[5:0]`) on warm UOC hits
    always_comb begin : comb_pre_emit_pc
        if (use_uc_c) begin
            for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
                pre_emit_pc_c[k*64 +: 64] = uoc_hit_pc_c + {58'd0, uc_uop_pcoff_w[k*6 +: 6]};
            end
        end else begin
            pre_emit_pc_c = iso_emit_pc_w;
        end
    end

    always_comb begin : comb_sys_intercept_filter
        logic       seen_hit_v;
        seen_hit_v        = 1'b0;
        filt_emit_valid_c = pre_emit_valid_c;
        filt_sys_int_c    = '0;
        filt_sys_hit_c    = 1'b0;
        filt_sys_op_c     = 5'd0;
        filt_sys_pc_c     = 64'd0;

        for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
            if (seen_hit_v) begin
                // Squash all younger lanes k+1..EMIT_W-1 and revoke store authorization
                filt_emit_valid_c[k] = 1'b0;
            end else if (lane_intercept_c[k]) begin
                // Preserve lanes 0..k-1; flag lane k for precise EXC_VIRTUAL_INSN (cause=22)
                filt_sys_int_c[k] = 1'b1;
                filt_sys_hit_c    = 1'b1;
                filt_sys_op_c     = pre_emit_op_c[k*6 +: 5];
                filt_sys_pc_c     = pre_emit_pc_c[k*64 +: 64];
                seen_hit_v        = 1'b1;
            end
        end
    end

    assign guest_uc_hit_fire_c    = USTATE_TAG_EN && use_uc_c && !uoc_s2_squash_i && !native_bypass_o &&
                                    out_ready_i && !nat_s2_hold_c && !filt_sys_hit_c;
    assign guest_uc_sp_hit_fire_c = !uoc_lk_sp_ovr_i && !uoc_auto_rf_sp0_only_i &&
                                    stack_rat_en_o && use_uc_c && !uoc_s2_squash_i && !native_bypass_o &&
                                    out_ready_i && !nat_s2_hold_c && !filt_sys_hit_c;
    assign uoc_trace_br0_alt_pc_o = (uoc_lk_sp_ovr_i && !uoc_trace_has_br0_o)
                                  ? {9'd0, iso_loop_cont_w, iso_loop_more_w, iso_chain_cont_w, iso_chain_more_w,
                                     iso_ustate_ent_w, {{(5-SP_W){1'b0}}, iso_sp_depth_w},
                                     base_stack_rat_canon_w, eff_cur_parse_ustate_c,
                                     af_ustate_ext_q, af_sp_exit_q,
                                     (af_tail_kind_q == 3'd1), (af_br_tgt_q <= af_pc_q),
                                     (af_pc_q[5:0] ^ af_pc_q[11:6]), uoc_ustate_exit_w}
                                  : uc_trace_br0_alt_pc_w;

    assign emit_valid_o         = filt_emit_valid_c;
    assign emit_class_o         = pre_emit_class_c;
    assign emit_domain_o        = use_uc_c ? uc_uop_dom_w   : iso_emit_domain_w;
    assign emit_rd_o            = use_uc_c ? uc_uop_rd_w    : iso_emit_rd_w;
    assign emit_rs1_o           = use_uc_c ? uc_uop_rs1_w   : iso_emit_rs1_w;
    assign emit_rs2_o           = use_uc_c ? uc_uop_rs2_w   : iso_emit_rs2_w;
    assign emit_rs3_o           = use_uc_c ? uc_uop_rs3_w   : iso_emit_rs3_w;
    assign emit_imm_o           = use_uc_c ? uc_uop_imm_w   : iso_emit_imm_w;
    assign emit_pc_o            = pre_emit_pc_c;
    assign emit_op_o            = pre_emit_op_c;
    assign emit_mem_size_o      = use_uc_c ? uc_uop_msz_w   : iso_emit_msz_w;
    assign emit_aux_ctrl_o      = use_uc_c ? uc_uop_aux_w   : iso_emit_aux_w;
    assign emit_use_imm_o       = use_uc_c ? uc_uop_uimm_w  : iso_emit_uimm_w;
    assign emit_is_amo_o        = use_uc_c ? uc_uop_amo_w   : iso_emit_amo_w;
    assign emit_amo_aq_o        = use_uc_c ? uc_uop_aq_w    : iso_emit_aq_w;
    assign emit_amo_rl_o        = use_uc_c ? uc_uop_rl_w    : iso_emit_rl_w;
    assign emit_ztso_o          = use_uc_c ? uc_uop_ztso_w  : iso_emit_ztso_w;
    assign emit_is_mmio_o       = use_uc_c ? '0             : iso_emit_mmio_w;
    assign emit_is_linmem_o     = use_uc_c ? uc_uop_linmem_w: iso_emit_linmem_w;
    assign emit_bounds_ok_o     = use_uc_c ? uc_uop_bok_w   : iso_emit_bok_w;
    assign emit_is_ext_alu_o    = use_uc_c ? uc_uop_ext_w   : iso_emit_ext_w;
    assign emit_wr_aux6_o       = use_uc_c ? uc_uop_waux_w  : iso_emit_waux_w;
    assign emit_rd_aux6_o       = use_uc_c ? uc_uop_raux_w  : iso_emit_raux_w;
    assign emit_op_flag0_o      = use_uc_c ? uc_uop_f0_w    : iso_emit_f0_w;
    assign emit_op_flag1_o      = use_uc_c ? uc_uop_f1_w    : iso_emit_f1_w;
    // Wave 22B: Warm UOC per-lane exact 1..15B guest_len sideband table (16x16b resettable)
    always_ff @(posedge warm_clk_w) begin : ff_uoc_glen_tab
        if (!rst_n_i) begin
            uoc_glen_tab_q <= '0;
        end else if (uoc_inv_all_c || coh_inv_valid_i || base_uoc_bank_scrub_v_w) begin
            uoc_glen_tab_q <= '0;
        end else if (l2_rf_fire_c) begin
            uoc_glen_tab_q[l2_rf_pc_c[3:0]] <= '0;
        end else if (uoc_rf_valid_i || use_af_rf_c) begin
            if (use_af_data_c) begin
                uoc_glen_tab_q[af_pc_q[3:0]] <= af_rf_uop_glen_c;
            end else if (uoc_rf_uop_guest_len_i != '0) begin
                uoc_glen_tab_q[uoc_rf_pc_i[3:0]] <= uoc_rf_uop_guest_len_i;
            end else begin
                uoc_glen_tab_q[uoc_rf_pc_i[3:0]] <= {EMIT_W{(uoc_rf_guest_bytes_i == 7'd0) ? 4'd4
                                                            : (uoc_rf_guest_bytes_i > 7'd15) ? 4'd15
                                                                                             : uoc_rf_guest_bytes_i[3:0]}};
            end
        end
    end

    always_comb begin : comb_uc_glen_rd
        logic [EMIT_W*4-1:0] raw_g_v;
        logic [3:0]          def_g_v;
        raw_g_v = uoc_glen_tab_q[uoc_hit_pc_c[3:0]];
        def_g_v = (uoc_guest_bytes_o == 7'd0) ? 4'd4
                : (uoc_guest_bytes_o > 7'd15) ? 4'd15
                                              : uoc_guest_bytes_o[3:0];
        uc_uop_glen_c = '0;
        for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
            uc_uop_glen_c[k*4 +: 4] = (raw_g_v[k*4 +: 4] != 4'd0) ? raw_g_v[k*4 +: 4] : def_g_v;
        end
    end

    logic [EMIT_W*4-1:0] final_emit_glen_c;
    logic [31:0]         v25_guest_meta_pack_c;

    always_comb begin : comb_final_glen_and_pack
        logic [EMIT_W*4-1:0] src_g_v;
        src_g_v               = use_uc_c ? uc_uop_glen_c : iso_emit_glen_w;
        final_emit_glen_c     = '0;
        v25_guest_meta_pack_c = 32'd0;
        for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
            if (filt_emit_valid_c[k]) begin
                final_emit_glen_c[k*4 +: 4] = (src_g_v[k*4 +: 4] != 4'd0) ? src_g_v[k*4 +: 4] : 4'd4;
            end
            if (k < 4) begin
                v25_guest_meta_pack_c[k*4 +: 4] = final_emit_glen_c[k*4 +: 4];
                v25_guest_meta_pack_c[16 + k]   = emit_wr_aux6_o[k];
                v25_guest_meta_pack_c[20 + k]   = emit_macro_first_o[k];
                v25_guest_meta_pack_c[24 + k]   = emit_macro_last_o[k];
                v25_guest_meta_pack_c[28 + k]   = filt_sys_int_c[k];
            end
        end
    end

    assign emit_macro_first_o   = use_uc_c ? uc_uop_mf_w    : iso_emit_mf_w;
    assign emit_macro_last_o    = use_uc_c ? uc_uop_ml_w    : iso_emit_ml_w;
    assign emit_no_irq_o        = use_uc_c ? uc_uop_no_irq_w : '0;
    assign emit_sys_intercept_o = filt_sys_int_c;
    assign sys_intercept_hit_o  = filt_sys_hit_c;
    assign sys_intercept_op_o   = filt_sys_op_c;
    assign sys_intercept_pc_o   = filt_sys_pc_c;
    assign o_duc_miss_ctr_o     = guest_meta_pack_en_i ? v25_guest_meta_pack_c : base_duc_miss_ctr_w;
    assign emit_guest_len_o     = final_emit_glen_c;

    // W25-Perf #688 Cone 1: Select pre-added 64-bit LinMem EA directly from `uc_uop_imm_w` (already computed
    // in parallel with `oob_cmp_v` inside `i_uop_cache` via 32b+`linmem_base_hi_p1_c` carry-select),
    // eliminating the 64-bit post-OOB ripple-carry adder on `trap_tval_o[63:0]` in 0 cycles!
    logic [63:0] uc_oob_tval_c;
    always_comb begin : comb_uc_oob_tval
        uc_oob_tval_c = uc_uop_imm_w[0 +: 64];
        for (int unsigned kp = EMIT_W; kp > 0; kp = kp - 1) begin
            if (uc_uop_oob_w[kp - 1]) begin
                uc_oob_tval_c = uc_uop_imm_w[(kp - 1)*64 +: 64];
            end
        end
    end

    assign trap_valid_o         = uc_eff_any_oob_c || iso_trap_valid_w;
    assign oob_trap_o           = uc_eff_any_oob_c || iso_oob_trap_w;
    assign trap_code_o          = uc_eff_any_oob_c ? FAULT_LINMEM_OOB : iso_trap_code_w;
    assign trap_pc_o            = uc_eff_any_oob_c ? uoc_hit_pc_c     : iso_trap_pc_w;
    assign trap_tval_o          = uc_eff_any_oob_c ? uc_oob_tval_c    : iso_trap_tval_w;

    assign need_more_bytes_o    = !native_bypass_o && base_need_more_vec_w[0];
    assign in_prog_valid_o      = !native_bypass_o && base_in_prog_vec_w[0];
    assign in_prog_pc_o         = base_ext_pc_vec_w[0 +: 64];
    assign emit_drain_busy_o    = !native_bypass_o &&
                                  (base_drain_busy_vec_w[0] || base_pre_emit_busy_w ||
                                   ciso_has_valid_w || ciso_status_trap_w);

endmodule
