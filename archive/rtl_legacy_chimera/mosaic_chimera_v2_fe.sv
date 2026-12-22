// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- Project Chimera v2 Unified Programmable Frontend Complex
// (`mosaic_chimera_v2_fe`).
//
// Integrates all verified Wave 14A Chimera v2 hardware engines plus a compact
// 32-entry Hardware Structured Control-Flow Stack (`C-Stack`):
//   * `mosaic_chimera_ctrl`    : Transactional Pack Lifecycle (STAGE->VALIDATE->
//                                ACTIVATE->ENTER/LEAVE/INVALIDATE) & Dynamic Ztso.
//   * `mosaic_chimera_cbc`     : 256-entry 2-way Tag-Compressed `Chimera-DuC`
//                                storing single full-width ops OR packed 2..4-op
//                                decoded superblocks for 1-cycle superscalar burst.
//   * `mosaic_chimera_parsevm` : 3-tier generic decoder (256-entry 1RW SRAM-LUT +
//                                32-entry Overflow Masked-CAM + bounded LEB128
//                                `PVM_VARINT7` ParseVM).
//   * `mosaic_chimera_emitter` : 4-wide (`EMIT_W=4`) Native RVA23 Micro-Op Emitter
//                                with `Stack-RAT` folding, O(1) rollback, 66-bit
//                                wrap-safe Linear-Memory Sandbox Bounds Guard, and
//                                AtomicMacro `{macro_first, macro_last}` framing.
//   * 32-entry Hardware `C-Stack`: Reset-free 1RW `$mem_v2` payload SRAM storing
//                                generic structured control-flow frames with
//                                depth-bounds checking & 1-cycle O(1) rollback.
//
// Properties enforced:
//   * Strictly R01-compliant: ZERO hardcoded external ISA opcodes anywhere in RTL.
//   * Default native RVA23 (`mode_key_i == 8'd0`): zero-overhead 0-cycle bypass
//     with zero Chimera switching, zero uops, zero traps, and `ztso_en_o == 0`.
//   * Active Chimera v2 (`mode_key_i != 8'd0`): sustained 2..4 native RVA23 uops/cyc
//     streaming from `Chimera-DuC` superblocks into `mosaic_chimera_emitter`.
//   * Clean Verilator `-Wall`, `slang-tidy` (`[RegisterHasNoReset]` PASS), and
//     zero `$mod`/`$div`/`$dlatch` under native Yosys `read_slang`.

`resetall
`default_nettype none
`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*active_bank_o*"
lint_off -rule PINMISSING -file "*" -match "*m2_wbq_busy_o*"
lint_off -rule PINMISSING -file "*" -match "*uoc_inv_all_o*"
lint_off -rule PINMISSING -file "*" -match "*uoc_bank_scrub_v_o*"
lint_off -rule PINMISSING -file "*" -match "*uoc_bank_scrub_id_o*"
lint_off -rule PINMISSING -file "*" -match "*uoc_switch_bank_v_o*"
`verilog
`endif
`include "mosaic_pkg.sv"

module mosaic_chimera_v2_fe #(
    parameter int unsigned EMIT_W          = 4,
    parameter int unsigned CBC_ENTRIES     = 256,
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
    parameter bit          POD_HOOKS_EN    = 1'b0,
    parameter bit          POD_HOST_EN     = 1'b0,
    parameter int unsigned POD_EMIT_INT_W  = EMIT_W,
    parameter bit          TPL_XOR_COMPACT = 1'b0,
    parameter bit          LUT_XOR_COMPACT = 1'b0,
    parameter bit          DUC_EN          = 1'b1,
    parameter int unsigned CAM_MATCH_W     = 64,
    parameter bit          CAM_SEQ_SRAM    = 1'b0,
    parameter bit          EXT_STREAM_STATUS_EN = 1'b0,
    parameter bit          OMNI_EN              = 1'b0,
    parameter bit          USE_ICS55_HARD_SRAM  = 1'b0,
    parameter bit          WARM_ONLY_EN         = 1'b0,
    parameter bit          COLD_SHADOW_BANK_EN  = 1'b1,
    localparam int unsigned NBANKS         = COLD_SHADOW_BANK_EN ? 2 : 1,
    localparam int unsigned TPL_IDX_W      = (TPL_DEPTH <= 1)    ? 1 : $clog2(TPL_DEPTH),
    localparam int unsigned SP_W           = $clog2(STACK_DEPTH + 1),
    localparam int unsigned CKPT_W         = (CKPT_N <= 1)       ? 1 : $clog2(CKPT_N),
    localparam int unsigned CSTACK_IDX_W   = (CSTACK_DEPTH <= 1) ? 1 : $clog2(CSTACK_DEPTH),
    localparam int unsigned CSTACK_SP_W    = $clog2(CSTACK_DEPTH + 1),
    localparam int unsigned PROG_ADDR_W    = (PROG_ENTRIES <= 64) ? 6 : $clog2(PROG_ENTRIES),
    localparam int unsigned EMIT_INT_W     = POD_HOOKS_EN
                                             ? ((POD_EMIT_INT_W < 4) ? 4 : POD_EMIT_INT_W)
                                             : EMIT_W
) (
    input  logic                            clk_i,
    input  logic                            rst_n_i,

    // Operating mode & hardware capabilities
    input  logic [7:0]                      mode_key_i,
    input  logic [31:0]                     hw_caps_i,
    input  logic                            flush_i,
    input  logic                            out_ready_i,
    // Wave 18B O1/O3 zero-bloat controls (default-0 for 100% backward compatibility)
    input  logic                            canon_rat_en_i       = 1'b0,
    input  logic                            addr_mem_fuse_en_i   = 1'b0,
    // Wave 18B O4 synchronous 2-cycle cold-path clock-enable (default-1 for 100% compat)
    input  logic                            cold_en_i            = 1'b1,
    // Wave 25 Chimera-Omni P1-P6 controls (all safely defaulted -> 0 PINMISSING!)
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [31:0]                     omni_cfg_i           = 32'd0,
    input  logic [63:0]                     vreg_base_pa_i       = 64'd0,
    input  logic                            ustate_ext_we_i      = 1'b0,
    input  logic [7:0]                      ustate_ext_wdata_i   = 8'd0,
    input  logic                            sp_ext_we_i          = 1'b0,
    input  logic [SP_W-1:0]                 sp_ext_wdata_i       = '0,
    input  logic [1:0]                      cfg_lock_i           = 2'b00,
    input  logic                            ext_rat_en_i         = 1'b0,
    /* verilator lint_on UNUSEDSIGNAL */

    // Native RVA23 zero-overhead bypass pass-through (mode_key_i == 8'd0)
    input  logic [EMIT_W-1:0]               native_valid_i,
    output logic                            native_ready_o,
    input  logic [EMIT_W*64-1:0]            native_pc_i,
    input  logic [EMIT_W*32-1:0]            native_insn_i,
    output logic [EMIT_W-1:0]               native_out_valid_o,
    output logic [EMIT_W*64-1:0]            native_out_pc_o,
    output logic [EMIT_W*32-1:0]            native_out_insn_o,

    // Host dynamic pack configuration & Xchimera transactional command ports
    // cfg_op_i: 0=CAM, 1=ParseVM, 2=EmitterTpl, 3=Manifest, 4=LUT_Entry, 5=LUT_Ctrl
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
    output logic                            xcmd_ok_o,
    output logic                            xcmd_reject_o,
    output logic [7:0]                      xcmd_fault_code_o,

    // Linear-memory sandbox bounds configuration
    input  logic                            linmem_cfg_we_i,
    input  logic                            linmem_cfg_en_i,
    input  logic [63:0]                     linmem_base_i,
    input  logic [63:0]                     linmem_limit_i,

    // Coherence / SMC invalidation hooks
    input  logic                            fence_i_i,
    input  logic                            coh_inv_valid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]                     coh_inv_addr_i,
    /* verilator lint_on UNUSEDSIGNAL */

    // Unified O(1) checkpoint, commit & rollback port (Stack-RAT + C-Stack)
    input  logic                            ckpt_save_i,
    input  logic [CKPT_W-1:0]               ckpt_save_id_i,
    input  logic                            arch_commit_i,
    input  logic                            rollback_valid_i,
    input  logic                            rollback_to_arch_i,
    input  logic [CKPT_W-1:0]               rollback_ckpt_id_i,

    // Guest instruction stream fetch port (16B window + architectural context)
    input  logic                            fetch_valid_i,
    output logic                            fetch_ready_o,
    input  logic [63:0]                     fetch_pc_i,
    input  logic [127:0]                    fetch_bytes_i,
    input  logic [4:0]                      fetch_valid_bytes_i,
    input  logic [15:0]                     fetch_asid_i,
    input  logic [43:0]                     fetch_phys_page_i,
    input  logic [15:0]                     fetch_code_gen_i,
    input  logic                            fetch_exec_perm_ok_i,
    input  logic                            fetch_bundle_flush_i,
    input  logic [63:0]                     fetch_linmem_addr_i,
    output logic                            fetch_consumed_valid_o,
    output logic [4:0]                      fetch_consumed_bytes_o,
    output logic [2:0]                      fetch_consumed_ops_o,
    output logic                            fetch_duc_hit_o,

    // Generic Hardware Control-Flow Stack (`C-Stack`) command port
    // (Structured block/loop/if/else/end/br/br_if/call/return -- R01 generic)
    input  logic                            cstack_cmd_valid_i,
    input  logic [2:0]                      cstack_cmd_op_i,
    input  logic [4:0]                      cstack_cmd_depth_i,
    input  logic                            cstack_cmd_cond_i,
    input  logic                            cstack_cmd_taken_i,
    input  logic [1:0]                      cstack_cmd_arity_i,
    input  logic [63:0]                     cstack_cmd_cont_pc_i,
    input  logic [63:0]                     cstack_cmd_end_pc_i,
    input  logic                            cstack_br_fence_en_i     = 1'b0,
    input  logic                            cstack_br_pend_i         = 1'b0,
    input  logic                            wcf_br_pend_i            = 1'b0,

    // Emitted native RVA23 micro-op bundle (up to EMIT_W=4 lanes/cycle)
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
    output logic [EMIT_W*3-1:0]             emit_aux_ctrl_o,
    output logic [EMIT_W-1:0]               emit_macro_first_o,
    output logic [EMIT_W-1:0]               emit_macro_last_o,
    output logic [EMIT_W-1:0]               emit_store_auth_o,

    // C-Stack branch/return resolution & status outputs
    output logic                            cstack_br_valid_o,
    output logic [63:0]                     cstack_br_target_o,
    output logic [4:0]                      cstack_br_saved_sp_o,
    output logic [1:0]                      cstack_br_kind_o,
    output logic [1:0]                      cstack_br_arity_o,
    output logic [CSTACK_SP_W-1:0]          cstack_sp_o,
    output logic [CSTACK_SP_W-1:0]          cstack_arch_sp_o,
    output logic [CKPT_N-1:0]               cstack_ckpt_valid_o,
    output logic                            cstack_trap_o,
    output logic [7:0]                      cstack_trap_code_o,

    // Lifecycle, security, trap & Stack-RAT status outputs
    output logic                            native_bypass_o,
    output logic [2:0]                      pack_state_o,
    output logic [2:0]                      staged_state_o,
    output logic                            active_valid_o,
    output logic [31:0]                     active_pack_hash_o,
    output logic [7:0]                      decode_epoch_o,
    output logic                            chimera_entered_o,
    output logic                            freeze_admission_o,
    output logic                            pack_req_ztso_o,
    output logic                            ztso_en_o,
    output logic                            macro_inflight_o,
    output logic                            macro_open_o,
    output logic                            oob_trap_o,
    output logic                            trap_valid_o,
    output logic [7:0]                      trap_code_o,
    output logic [63:0]                     trap_pc_o,
    output logic [63:0]                     trap_tval_o,
    output logic [SP_W-1:0]                 sp_depth_o,
    output logic [SP_W-1:0]                 arch_sp_depth_o,
    output logic [5:0]                      tos_reg_o,
    output logic [CKPT_N-1:0]               ckpt_valid_o,
    output logic                            linmem_en_o,
    output logic [63:0]                     linmem_base_o,
    output logic [63:0]                     linmem_limit_o,

    // Telemetry counters
    output logic [31:0]                     o_duc_hit_ctr_o,
    output logic [31:0]                     o_duc_miss_ctr_o,
    output logic [31:0]                     o_duc_inv_ctr_o,
    output logic [31:0]                     o_parse_cam_hit_ctr_o,
    output logic [31:0]                     o_parse_vm_accept_ctr_o,
    output logic [31:0]                     o_parse_reject_ctr_o,
    output logic [31:0]                     o_guest_op_ctr_o,
    output logic [31:0]                     o_emit_uop_ctr_o,
    output logic [31:0]                     o_fold_ctr_o,
    output logic [31:0]                     o_oob_trap_ctr_o,
    output logic [31:0]                     o_rollback_ctr_o,
    output logic [31:0]                     o_cstack_push_ctr_o,
    output logic [31:0]                     o_cstack_pop_ctr_o,
    output logic [31:0]                     o_cstack_rb_ctr_o,
    output logic [31:0]                     o_superblock_ctr_o,

    // Read-only formal observability taps (zero extra area)
    output logic [CKPT_N*CSTACK_SP_W-1:0]   f_cstack_ckpt_sp_o,
    output logic [EMIT_W-1:0]               f_emit_s1_valid_o,
    output logic [EMIT_W-1:0]               f_emit_s1_tpl_ok_o,
    output logic [EMIT_W*64-1:0]            f_emit_s1_tpl_rdata_o,
    output logic [EMIT_W*64-1:0]            f_emit_s1_f0_o,
    output logic [EMIT_W*64-1:0]            f_emit_s1_f1_o,
    output logic [STACK_DEPTH*6-1:0]        f_emit_stack_rat_o,
    output logic [STACK_DEPTH*6-1:0]        f_emit_arch_rat_o,
    output logic [CKPT_N*SP_W-1:0]          f_emit_ckpt_sp_o,
    output logic                            f_ctrl_cfg_clear_all_o,
    output logic                            f_ctrl_linmem_guard_en_o,
    output logic                            f_fe_fault_valid_o,

    // Optional backward-compatible Wave 15B-2 Split/Merge Pod hooks
    // (All inputs defaulted and gated off when POD_HOOKS_EN == 1'b0 so standalone
    // `mosaic_chimera_v2_fe` is 100% gate- and cycle-identical.)
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                            pod_quiesce_flush_i   = 1'b0,
    input  logic                            pod_fused_host_i      = 1'b0,
    input  logic                            pod_fused_peer_i      = 1'b0,
    input  logic                            pod_host_fire_s0_i    = 1'b0,
    input  logic                            pod_host_fire_s1_i    = 1'b0,
    input  logic                            pod_peer_pop_ready_i  = 1'b0,
    input  logic [SP_W-1:0]                 sp_base_i             = '0,
    input  logic [EMIT_W-1:0]               pod_peer_in_valid_i   = '0,
    input  logic [EMIT_W*TPL_IDX_W-1:0]     pod_peer_in_tpl_id_i  = '0,
    input  logic [EMIT_W*64-1:0]            pod_peer_in_pc_i      = '0,
    input  logic [EMIT_W*5-1:0]             pod_peer_in_len_i     = '0,
    input  logic [EMIT_W*64-1:0]            pod_peer_in_f0_i      = '0,
    input  logic [EMIT_W*64-1:0]            pod_peer_in_f1_i      = '0,
    /* verilator lint_on UNUSEDSIGNAL */

    output logic [SP_W-1:0]                 sp_delta_o,
    output logic [EMIT_W-1:0]               pod_dec_valid_o,
    output logic [EMIT_W*TPL_IDX_W-1:0]     pod_dec_tpl_id_o,
    output logic [EMIT_W*64-1:0]            pod_dec_pc_o,
    output logic [EMIT_W*5-1:0]             pod_dec_len_o,
    output logic [EMIT_W*64-1:0]            pod_dec_f0_o,
    output logic [EMIT_W*64-1:0]            pod_dec_f1_o,
    output logic                            pod_pre_emit_busy_o,
    output logic                            pod_emit_in_ready_o,

    output logic [EMIT_W-1:0]               pod_hi_emit_valid_o,
    output logic [EMIT_W*3-1:0]             pod_hi_emit_class_o,
    output logic [EMIT_W*2-1:0]             pod_hi_emit_domain_o,
    output logic [EMIT_W*6-1:0]             pod_hi_emit_rd_o,
    output logic [EMIT_W*6-1:0]             pod_hi_emit_rs1_o,
    output logic [EMIT_W*6-1:0]             pod_hi_emit_rs2_o,
    output logic [EMIT_W*6-1:0]             pod_hi_emit_rs3_o,
    output logic [EMIT_W*64-1:0]            pod_hi_emit_imm_o,
    output logic [EMIT_W*64-1:0]            pod_hi_emit_pc_o,
    output logic [EMIT_W*6-1:0]             pod_hi_emit_op_o,
    output logic [EMIT_W*3-1:0]             pod_hi_emit_mem_size_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_use_imm_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_is_amo_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_amo_aq_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_amo_rl_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_ztso_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_is_mmio_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_is_linmem_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_bounds_ok_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_is_ext_alu_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_wr_aux6_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_rd_aux6_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_op_flag0_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_op_flag1_o,
    output logic [EMIT_W*3-1:0]             pod_hi_emit_aux_ctrl_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_macro_first_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_macro_last_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_store_auth_o,

    // R16 Dual-Bank & Drain Observability Outputs
    output logic                            active_bank_o,
    output logic                            m2_wbq_busy_o,
    output logic                            uoc_inv_all_o,
    output logic                            uoc_bank_scrub_v_o,
    output logic                            uoc_bank_scrub_id_o,
    output logic                            uoc_switch_bank_v_o
);

    // -------------------------------------------------------------------------
    // Local Generic Encodings (Strictly R01 ISA-Agnostic)
    // -------------------------------------------------------------------------
    localparam logic [2:0] PACK_STAGED    = 3'd1;
    localparam logic [2:0] PACK_ACTIVE    = 3'd3;
    localparam logic [2:0] PACK_QUIESCING = 3'd4;

    // Extended config opcodes (0..3 match mosaic_chimera_ctrl; 4..5 target Tier 1 LUT; 6 targets Omni cfg; 7 targets CF desc)
    localparam logic [2:0] CFG_LUT_ENTRY = 3'd4;
    localparam logic [2:0] CFG_LUT_CTRL  = 3'd5;
    localparam logic [2:0] CFG_OMNI_CTRL = 3'd6;
    localparam logic [2:0] CFG_CF_DESC   = 3'd7;

    // Generic Hardware Control-Flow Stack (`C-Stack`) frame kinds & ops
    localparam logic [1:0] CF_BLOCK = 2'd0;
    localparam logic [1:0] CF_LOOP  = 2'd1;
    localparam logic [1:0] CF_IF    = 2'd2;
    localparam logic [1:0] CF_CALL  = 2'd3;

    localparam logic [2:0] CFOP_NONE       = 3'd0;
    localparam logic [2:0] CFOP_PUSH_BLOCK = 3'd1;
    localparam logic [2:0] CFOP_PUSH_LOOP  = 3'd2;
    localparam logic [2:0] CFOP_PUSH_IF    = 3'd3;
    localparam logic [2:0] CFOP_ELSE       = 3'd4;
    localparam logic [2:0] CFOP_POP_END    = 3'd5;
    localparam logic [2:0] CFOP_BRANCH     = 3'd6;
    localparam logic [2:0] CFOP_CALL_RET   = 3'd7; // cond_i==0: PUSH_CALL, cond_i==1: POP_RET

    // C-Stack payload width: {kind[1:0], arity[1:0], saved_sp[4:0], cont_pc[63:0], end_pc[63:0]}
    localparam int unsigned CSTACK_PAY_W = 2 + 2 + 5 + 64 + 64;

    // Fault codes (consistent with mosaic_chimera_parsevm + mosaic_chimera_emitter)
    localparam logic [7:0] FAULT_NONE             = 8'd0;
    localparam logic [7:0] FAULT_PARSE_TRUNCATED  = 8'd3;
    localparam logic [7:0] FAULT_EXEC_PERM        = 8'd5;
    localparam logic [7:0] FAULT_GUEST_TRAP       = 8'd10;
    localparam logic [7:0] FAULT_LINMEM_OOB       = 8'd24;
    localparam logic [7:0] FAULT_CSTACK_OVERFLOW  = 8'd26;
    localparam logic [7:0] FAULT_CSTACK_UNDERFLOW = 8'd27;

    // Frontend streaming FSM states
    localparam logic [1:0] FE_IDLE       = 2'd0;
    localparam logic [1:0] FE_PARSE_WAIT = 2'd1;

    // -------------------------------------------------------------------------
    // Native RVA23 Zero-Overhead Bypass (`mode_key_i == 8'd0`)
    // -------------------------------------------------------------------------
    logic eff_pod_quiesce_c;
    logic eff_pod_fused_host_c;
    logic eff_pod_fused_peer_c;
    logic native_bypass_c;

    assign eff_pod_quiesce_c    = POD_HOOKS_EN ? pod_quiesce_flush_i : 1'b0;
    assign eff_pod_fused_host_c = (POD_HOOKS_EN && POD_HOST_EN) ? pod_fused_host_i : 1'b0;
    assign eff_pod_fused_peer_c = POD_HOOKS_EN ? pod_fused_peer_i : 1'b0;

    assign native_bypass_c    = (mode_key_i == 8'd0);
    assign native_bypass_o    = native_bypass_c;
    assign native_ready_o     = (native_bypass_c && !eff_pod_quiesce_c) ? out_ready_i    : 1'b0;
    assign native_out_valid_o = (native_bypass_c && !eff_pod_quiesce_c) ? native_valid_i : {EMIT_W{1'b0}};
    assign native_out_pc_o    = (native_bypass_c && !eff_pod_quiesce_c) ? native_pc_i    : {(EMIT_W*64){1'b0}};
    assign native_out_insn_o  = (native_bypass_c && !eff_pod_quiesce_c) ? native_insn_i  : {(EMIT_W*32){1'b0}};

    // -------------------------------------------------------------------------
    // Submodule Interconnect Wires
    // -------------------------------------------------------------------------
    logic        fe_macro_inflight_c;
    logic        fe_active_c;
    logic        fe_clear_pipe_c;

    // Ctrl wires
    logic        ctrl_cfg_ready_w;
    logic        ctrl_cfg_reject_w;
    logic        ctrl_cfg_clear_all_w;
    logic        ctrl_parse_cam_we_w;
    logic [4:0]  ctrl_parse_cam_idx_w;
    logic [2:0]  ctrl_parse_cam_subword_w;
    logic [63:0] ctrl_parse_cam_wdata_w;
    logic        ctrl_parse_prog_we_w;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [5:0]  ctrl_parse_prog_idx_lo_w;
    logic        ctrl_micro_tpl_we_unused_w;
    logic [5:0]  ctrl_micro_tpl_idx_unused_w;
    logic [63:0] ctrl_micro_tpl_wdata_unused_w;
    logic        ctrl_inv_acked_unused_w;
    logic [31:0] ctrl_activate_ctr_unused_w;
    logic [31:0] ctrl_reject_ctr_unused_w;
    logic        ctrl_active_v2_emit_unused_w;
    logic [31:0] ctrl_active_caps_unused_w;
    logic [31:0] ctrl_staged_caps_unused_w;
    logic [3:0]  ctrl_staged_flags_unused_w;
    logic [7:0]  ctrl_emit_tpl_idx_w;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [63:0] ctrl_parse_prog_wdata_w;
    logic        ctrl_emit_tpl_we_w;
    logic [63:0] ctrl_emit_tpl_wdata_w;
    logic [2:0]  ctrl_pack_state_w;
    logic [2:0]  ctrl_staged_state_w;
    logic        ctrl_active_valid_w;
    logic [31:0] ctrl_active_hash_w;
    logic [7:0]  ctrl_decode_epoch_w;
    logic        ctrl_entered_w;
    logic        ctrl_freeze_w;
    logic        ctrl_cbc_inv_all_w;
    logic        ctrl_pack_req_ztso_w;
    logic        ctrl_ztso_en_w;
    logic        ctrl_stack_rat_en_w;
    logic        ctrl_linmem_guard_en_w;
    logic        ctrl_active_bank_w;
    logic        ctrl_cfg_bank_w;
    logic        ctrl_cfg_stage_scrub_w;
    logic        ctrl_uoc_inv_all_w;
    logic        ctrl_uoc_bank_scrub_v_w;
    logic        ctrl_uoc_bank_scrub_id_w;
    logic        ctrl_uoc_switch_bank_v_w;
    /* verilator lint_off UNUSEDSIGNAL */
    logic        ctrl_epoch_wrap_unused_w;
    /* verilator lint_on UNUSEDSIGNAL */
    logic        parse_m2_wbq_busy_w;

    // Tier 1 LUT + Wave 25 Omni config gating (exact same PACK_STAGED && !QUIESCING && !inflight rule)
    logic        ext_cfg_sram_ok_c;
    logic        ext_cfg_mani_ok_c;
    logic        ext_cfg_is_lut_c;
    logic        lut_cfg_we_c;
    logic        lut_ctrl_we_c;
    logic        omni_cfg_we_c;
    logic        omni_ctrl_acc_c;
    logic        ext_cfg_reject_q;
    logic [31:0] staged_omni_cfg_q;
    logic [31:0] b_active_omni_cfg_q [0:NBANKS-1];
    logic [NBANKS-1:0] b_active_omni_valid_q;
    logic        staged_omni_valid_q;
    logic [31:0] active_omni_cfg_c;
    logic        active_omni_valid_c;
    logic        act_omni_b_c;
    logic        cfg_omni_b_c;
    logic        eff_omni_tpl_en_c;
    logic [7:0]  prev_omni_epoch_q;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [31:0] eff_omni_cfg_c;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [1:0]  omni_ustate_mode_c;
    logic        omni_pkt_fast_c;
    logic        omni_be_extract_c;
    logic        omni_vreg_win_c;
    logic        omni_vreg_acc_c;
    logic        omni_vec_vlen256_c;
    logic        omni_cstack_auto_c;
    logic        omni_cf_table_c;
    logic        cf_desc_we_c;
    logic [63:0] cf_code_base_q;

    assign act_omni_b_c       = COLD_SHADOW_BANK_EN ? ctrl_active_bank_w : 1'b0;
    assign cfg_omni_b_c       = COLD_SHADOW_BANK_EN ? ctrl_cfg_bank_w    : 1'b0;
    assign active_omni_cfg_c  = b_active_omni_cfg_q[act_omni_b_c];
    assign active_omni_valid_c= b_active_omni_valid_q[act_omni_b_c];

    assign ext_cfg_is_lut_c   = (cfg_op_i == CFG_LUT_ENTRY) || (cfg_op_i == CFG_LUT_CTRL) ||
                                (cfg_op_i == CFG_OMNI_CTRL) ||
                                (OMNI_EN && (cfg_op_i == CFG_CF_DESC));
    // R16: shadow-bank SRAM writes (`COLD_SHADOW_BANK_EN == 1`) proceed concurrently with active
    // Bank A decode (`!fe_macro_inflight_c` required only for Nano single-bank mode!).
    assign ext_cfg_sram_ok_c  = cfg_valid_i && (cfg_lock_i == 2'b00) &&
                                (ctrl_pack_state_w != PACK_QUIESCING) &&
                                (ctrl_staged_state_w == PACK_STAGED) &&
                                (COLD_SHADOW_BANK_EN || !fe_macro_inflight_c);
    assign ext_cfg_mani_ok_c  = cfg_valid_i && (cfg_lock_i == 2'b00) &&
                                (ctrl_pack_state_w != PACK_QUIESCING) &&
                                (ctrl_staged_state_w == PACK_STAGED);
    assign lut_cfg_we_c       = ext_cfg_sram_ok_c && (cfg_op_i == CFG_LUT_ENTRY);
    assign lut_ctrl_we_c      = ext_cfg_sram_ok_c && (cfg_op_i == CFG_LUT_CTRL);
    assign omni_ctrl_acc_c    = ext_cfg_mani_ok_c && (cfg_op_i == CFG_OMNI_CTRL) &&
                                (cfg_subword_i <= 3'd2);
    assign omni_cfg_we_c      = ext_cfg_mani_ok_c &&
                                (cfg_op_i == CFG_OMNI_CTRL) && (cfg_subword_i == 3'd0);
    assign cf_desc_we_c       = OMNI_EN && ext_cfg_sram_ok_c && (cfg_op_i == CFG_CF_DESC);
    assign eff_omni_cfg_c     = OMNI_EN ? (omni_cfg_i | active_omni_cfg_c) : 32'd0;
    assign eff_omni_tpl_en_c  = OMNI_EN && !omni_cf_table_c && !omni_cstack_auto_c &&
                                (active_omni_valid_c || (omni_cfg_i != 32'd0) || !ctrl_stack_rat_en_w);
    assign omni_pkt_fast_c    = eff_omni_cfg_c[2];
    assign omni_be_extract_c  = eff_omni_cfg_c[3];
    assign omni_ustate_mode_c = eff_omni_cfg_c[5:4];
    assign omni_vreg_win_c    = eff_omni_cfg_c[6];
    assign omni_vreg_acc_c    = eff_omni_cfg_c[7];
    assign omni_vec_vlen256_c = eff_omni_cfg_c[8];
    assign omni_cstack_auto_c = eff_omni_cfg_c[9];
    assign omni_cf_table_c    = eff_omni_cfg_c[10];

    // CBC (Chimera-DuC) wires
    logic        cbc_lookup_valid_c;
    logic        cbc_hit_w;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [5:0]  cbc_tpl_id_w;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [4:0]  cbc_insn_len_w;
    logic [63:0] cbc_f0_w;
    logic [63:0] cbc_f1_w;
    logic [63:0] cbc_f2_w;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [63:0] cbc_f3_w;
    /* verilator lint_on UNUSEDSIGNAL */
    logic        cbc_inv_all_c;
    logic        cbc_inv_ack_w;
    logic        cbc_refill_valid_c;
    logic [63:0] cbc_refill_va_pc_c;
    logic [15:0] cbc_refill_asid_c;
    logic [43:0] cbc_refill_phys_page_c;
    logic [15:0] cbc_refill_code_gen_c;
    logic        cbc_refill_exec_perm_c;
    logic [5:0]  cbc_refill_tpl_id_c;
    logic [4:0]  cbc_refill_insn_len_c;
    logic [63:0] cbc_refill_f0_c;
    logic [63:0] cbc_refill_f1_c;
    logic [63:0] cbc_refill_f2_c;
    logic [63:0] cbc_refill_f3_c;
    /* verilator lint_off UNUSEDSIGNAL */
    logic        cbc_mpp_valid_unused_w;
    logic        cbc_mpp_store_unused_w;
    logic [1:0]  cbc_mpp_size_unused_w;
    logic [4:0]  cbc_mpp_slot_unused_w;
    logic [63:0] cbc_mpp_disp_unused_w;
    logic [31:0] cbc_scrub_ctr_unused_w;
    logic        cbc_dbg_valid_unused_w;
    logic [63:0] cbc_dbg_f0_unused_w;
    logic        cbc_hit_xpg_unused_w;
    logic [43:0] cbc_hit_pphi_unused_w;
    logic [43:0] cbc_dbg_pp_unused_w;
    logic        cbc_dbg_xpg_unused_w;
    logic [43:0] cbc_dbg_pphi_unused_w;
    /* verilator lint_on UNUSEDSIGNAL */

    // ParseVM wires
    logic        parse_req_valid_c;
    logic        parse_req_ready_w;
    logic        parse_abort_c;
    logic        parse_accept_w;
    logic        parse_reject_w;
    /* verilator lint_off UNUSEDSIGNAL */
    logic        parse_busy_w;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [4:0]  parse_insn_len_w;
    logic        parse_chunk_ack_c;
    logic        parse_chunk_req_w;
    logic [4:0]  parse_chunk_bytes_w;
    /* verilator lint_off UNUSEDSIGNAL */
    logic        parse_chunk_active_w;
    /* verilator lint_on UNUSEDSIGNAL */
    logic        parse_need_more_w;
    logic [6:0]  parse_total_len_w;
    logic [5:0]  parse_tpl_id_w;
    logic [63:0] parse_f0_w;
    logic [63:0] parse_f1_w;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [63:0] parse_f2_w;
    logic [63:0] parse_f3_w;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [7:0]  parse_fault_code_w;
    /* verilator lint_off UNUSEDSIGNAL */
    logic        parse_used_cam_unused_w;
    logic [7:0]  parse_step_cnt_unused_w;
    logic        parse_vm_run_unused_w;
    logic        parse_vm_acc_cyc_unused_w;
    logic [7:0]  parse_ustate_w;
    logic [7:0]  parse_acc_ustate_ent_w;
    logic [7:0]  parse_acc_ustate_ext_w;
    logic        parse_defer_slot_w;
    logic [63:0] parse_defer_br_pc_w;
    logic [7:0]  parse_vec_hint_w;
    /* verilator lint_on UNUSEDSIGNAL */

    // Emitter wires
    logic                        emit_in_ready_w;
    logic [EMIT_W-1:0]           emit_in_valid_c;
    logic [EMIT_W*TPL_IDX_W-1:0] emit_in_tpl_id_c;
    logic [EMIT_W*64-1:0]        emit_in_pc_c;
    logic [EMIT_W*5-1:0]         emit_in_len_c;
    logic [EMIT_W*64-1:0]        emit_in_f0_c;
    logic [EMIT_W*64-1:0]        emit_in_f1_c;
    logic [EMIT_W*8-1:0]         emit_in_ustate_c;
    logic [EMIT_W*8-1:0]         emit_in_vhint_c;
    logic [7:0]                  emit_in_ustate_ext_c;
    logic [EMIT_W-1:0]           emit_in_defer_slot_c;
    logic [63:0]                 emit_in_defer_br_pc_c;
    logic [EMIT_W-1:0]           emit_valid_w;
    logic                        emit_spill_busy_w;
    logic                        fe_emit_pop_ready_c;
    logic                        emit_native_bypass_unused_w;
    logic                        emit_macro_inflight_w;
    logic                        emit_macro_open_w;
    logic                        emit_trap_valid_w;
    logic [7:0]                  emit_trap_code_w;
    logic [63:0]                 emit_trap_pc_w;
    logic [63:0]                 emit_trap_tval_w;
    logic                        emit_flush_c;
    /* verilator lint_off UNUSEDSIGNAL */
    logic                        emit_s1_adv_unused_w;
    logic [STACK_DEPTH*2-1:0]    emit_stack_dom_unused_w;
    logic [STACK_DEPTH*2-1:0]    emit_arch_dom_unused_w;
    logic [CKPT_N*STACK_DEPTH*6-1:0] emit_ckpt_rat_unused_w;
    logic [CKPT_N*STACK_DEPTH*2-1:0] emit_ckpt_dom_unused_w;
    /* verilator lint_on UNUSEDSIGNAL */

    // -------------------------------------------------------------------------
    // 1. Transactional Pack Lifecycle Controller (`mosaic_chimera_ctrl`)
    // -------------------------------------------------------------------------
    mosaic_chimera_ctrl #(
        .CAM_ENTRIES         (CAM_ENTRIES),
        .PROG_ENTRIES        (PROG_ENTRIES),
        .MICRO_DEPTH         (TPL_DEPTH),
        .MAX_STEPS           (PARSE_MAX_STEPS),
        .COLD_SHADOW_BANK_EN (COLD_SHADOW_BANK_EN)
    ) i_ctrl (
        .clk_i                    (clk_i),
        .rst_n_i                  (rst_n_i),
        .cold_en_i                (cold_en_i),
        .hw_caps_i                (hw_caps_i),
        .macro_inflight_i         (fe_macro_inflight_c),
        .cbc_inv_ack_i            (cbc_inv_ack_w),
        .cfg_lock_i               (cfg_lock_i),
        .m2_wbq_busy_i            (parse_m2_wbq_busy_w),
        .ext_cfg_valid_i          (cfg_valid_i && cfg_op_i[2]),
        .ext_cfg_op_i             (cfg_op_i),
        .ext_cfg_accepted_i       (lut_cfg_we_c || lut_ctrl_we_c || omni_ctrl_acc_c || cf_desc_we_c),
        .cfg_valid_i              (cfg_valid_i && !cfg_op_i[2]),
        .cfg_ready_o              (ctrl_cfg_ready_w),
        .cfg_op_i                 (cfg_op_i[1:0]),
        .cfg_idx_i                (cfg_idx_i),
        .cfg_subword_i            (cfg_subword_i),
        .cfg_data_i               (cfg_data_i),
        .cfg_reject_o             (ctrl_cfg_reject_w),
        .xcmd_valid_i             (xcmd_valid_i),
        .xcmd_ready_o             (xcmd_ready_o),
        .xcmd_op_i                (xcmd_op_i),
        .xcmd_arg_i               (xcmd_arg_i),
        .xcmd_ok_o                (xcmd_ok_o),
        .xcmd_reject_o            (xcmd_reject_o),
        .xcmd_fault_code_o        (xcmd_fault_code_o),
        .cfg_clear_all_o          (ctrl_cfg_clear_all_w),
        .parse_cam_we_o           (ctrl_parse_cam_we_w),
        .parse_cam_idx_o          (ctrl_parse_cam_idx_w),
        .parse_cam_subword_o      (ctrl_parse_cam_subword_w),
        .parse_cam_wdata_o        (ctrl_parse_cam_wdata_w),
        .parse_prog_we_o          (ctrl_parse_prog_we_w),
        .parse_prog_idx_o         (ctrl_parse_prog_idx_lo_w),
        .parse_prog_wdata_o       (ctrl_parse_prog_wdata_w),
        .micro_prog_we_o          (ctrl_emit_tpl_we_w),
        .micro_prog_idx_o         (ctrl_emit_tpl_idx_w),
        .micro_prog_wdata_o       (ctrl_emit_tpl_wdata_w),
        .micro_tpl_we_o           (ctrl_micro_tpl_we_unused_w),
        .micro_tpl_idx_o          (ctrl_micro_tpl_idx_unused_w),
        .micro_tpl_wdata_o        (ctrl_micro_tpl_wdata_unused_w),
        .pack_state_o             (ctrl_pack_state_w),
        .staged_state_o           (ctrl_staged_state_w),
        .active_valid_o           (ctrl_active_valid_w),
        .active_pack_hash_o       (ctrl_active_hash_w),
        .decode_epoch_o           (ctrl_decode_epoch_w),
        .chimera_entered_o        (ctrl_entered_w),
        .freeze_admission_o       (ctrl_freeze_w),
        .cbc_inv_all_o            (ctrl_cbc_inv_all_w),
        .inv_acked_o              (ctrl_inv_acked_unused_w),
        .o_activate_ctr_o         (ctrl_activate_ctr_unused_w),
        .o_reject_ctr_o           (ctrl_reject_ctr_unused_w),
        .pack_req_ztso_o          (ctrl_pack_req_ztso_w),
        .ztso_en_o                (ctrl_ztso_en_w),
        .active_stack_rat_en_o    (ctrl_stack_rat_en_w),
        .active_linmem_guard_en_o (ctrl_linmem_guard_en_w),
        .active_v2_emit_o         (ctrl_active_v2_emit_unused_w),
        .active_pack_caps_o       (ctrl_active_caps_unused_w),
        .staged_req_caps_o        (ctrl_staged_caps_unused_w),
        .staged_v2_flags_o        (ctrl_staged_flags_unused_w),
        .active_bank_o            (ctrl_active_bank_w),
        .cfg_bank_o               (ctrl_cfg_bank_w),
        .cfg_stage_scrub_o        (ctrl_cfg_stage_scrub_w),
        .uoc_inv_all_o            (ctrl_uoc_inv_all_w),
        .uoc_bank_scrub_v_o       (ctrl_uoc_bank_scrub_v_w),
        .uoc_bank_scrub_id_o      (ctrl_uoc_bank_scrub_id_w),
        .uoc_switch_bank_v_o      (ctrl_uoc_switch_bank_v_w),
        .epoch_wrap_inv_o         (ctrl_epoch_wrap_unused_w)
    );

    assign fe_active_c = !WARM_ONLY_EN && !native_bypass_c && ctrl_active_valid_w && ctrl_entered_w &&
                         (ctrl_pack_state_w == PACK_ACTIVE) && !ctrl_freeze_w;

    // -------------------------------------------------------------------------
    // 2. Tag-Compressed `Chimera-DuC` (`mosaic_chimera_cbc`, ENTRIES=256)
    // -------------------------------------------------------------------------
    assign cbc_inv_all_c = ctrl_cbc_inv_all_w || fence_i_i || eff_pod_quiesce_c;

    if (DUC_EN && !WARM_ONLY_EN) begin : g_duc_on
        mosaic_chimera_cbc #(
            .ENTRIES (CBC_ENTRIES),
            .WAYS    (CBC_WAYS)
        ) i_duc (
            .clk_i                  (clk_i),
            .rst_n_i                (rst_n_i),
            .cold_en_i              (cold_en_i),
            .lookup_valid_i         (cbc_lookup_valid_c),
            .lookup_is_spec_i       (1'b0),
            .va_pc_i                (fetch_pc_i),
            .asid_i                 (fetch_asid_i),
            .pack_hash_i            (ctrl_active_hash_w),
            .decode_epoch_i         (ctrl_decode_epoch_w),
            .mode_key_i             (mode_key_i),
            .phys_page_i            (fetch_phys_page_i),
            .code_gen_i             (fetch_code_gen_i),
            .exec_perm_ok_i         (fetch_exec_perm_ok_i),
            .hit_o                  (cbc_hit_w),
            .template_id_o          (cbc_tpl_id_w),
            .insn_len_o             (cbc_insn_len_w),
            .field0_o               (cbc_f0_w),
            .field1_o               (cbc_f1_w),
            .field2_o               (cbc_f2_w),
            .field3_o               (cbc_f3_w),
            .mpp_hint_valid_o       (cbc_mpp_valid_unused_w),
            .mpp_hint_is_store_o    (cbc_mpp_store_unused_w),
            .mpp_hint_size_o        (cbc_mpp_size_unused_w),
            .mpp_hint_base_slot_o   (cbc_mpp_slot_unused_w),
            .mpp_hint_disp_o        (cbc_mpp_disp_unused_w),
            .refill_valid_i         (cbc_refill_valid_c),
            .refill_va_pc_i         (cbc_refill_va_pc_c),
            .refill_asid_i          (cbc_refill_asid_c),
            .refill_pack_hash_i     (ctrl_active_hash_w),
            .refill_decode_epoch_i  (ctrl_decode_epoch_w),
            .refill_mode_key_i      (mode_key_i),
            .refill_phys_page_i     (cbc_refill_phys_page_c),
            .refill_code_gen_i      (cbc_refill_code_gen_c),
            .refill_exec_perm_ok_i  (cbc_refill_exec_perm_c),
            .refill_template_id_i   (cbc_refill_tpl_id_c),
            .refill_insn_len_i      (cbc_refill_insn_len_c),
            .refill_field0_i        (cbc_refill_f0_c),
            .refill_field1_i        (cbc_refill_f1_c),
            .refill_field2_i        (cbc_refill_f2_c),
            .refill_field3_i        (cbc_refill_f3_c),
            .refill_mpp_valid_i     (1'b0),
            .refill_mpp_is_store_i  (1'b0),
            .refill_mpp_size_i      (2'd0),
            .refill_mpp_base_slot_i (5'd0),
            .refill_mpp_disp_i      (64'd0),
            .refill_cross_page_i    (1'b0),
            .refill_phys_page_hi_i  (44'd0),
            .inv_all_i              (cbc_inv_all_c),
            .inv_page_valid_i       (coh_inv_valid_i),
            .inv_phys_page_i        (coh_inv_addr_i[55:12]),
            .dbg_set_i              ('0),
            .dbg_way_i              (1'b0),
            .inv_ack_o              (cbc_inv_ack_w),
            .o_hit_ctr_o            (o_duc_hit_ctr_o),
            .o_miss_ctr_o           (o_duc_miss_ctr_o),
            .o_inv_ctr_o            (o_duc_inv_ctr_o),
            .o_scrub_ctr_o          (cbc_scrub_ctr_unused_w),
            .dbg_valid_o            (cbc_dbg_valid_unused_w),
            .dbg_field0_o           (cbc_dbg_f0_unused_w),
            .hit_cross_page_o       (cbc_hit_xpg_unused_w),
            .hit_phys_page_hi_o     (cbc_hit_pphi_unused_w),
            .dbg_phys_page_o        (cbc_dbg_pp_unused_w),
            .dbg_cross_page_o       (cbc_dbg_xpg_unused_w),
            .dbg_phys_page_hi_o     (cbc_dbg_pphi_unused_w)
        );
    end else begin : g_duc_on
        // Lean Chimera v2.5 mode: elide redundant pre-fold DuC (i_uop_cache handles warm hits!)
        /* verilator lint_off UNUSEDSIGNAL */
        logic duc_unused_sink_w;
        logic duc_stub_ctx_unused_w;
        assign duc_unused_sink_w = cbc_lookup_valid_c ^ cbc_inv_all_c ^ coh_inv_valid_i ^
                                   (^coh_inv_addr_i) ^ cbc_refill_valid_c ^ (^cbc_refill_va_pc_c) ^
                                   (^cbc_refill_asid_c) ^ (^cbc_refill_phys_page_c) ^ (^cbc_refill_code_gen_c) ^
                                   cbc_refill_exec_perm_c ^ (^cbc_refill_tpl_id_c) ^ (^cbc_refill_insn_len_c) ^
                                   (^cbc_refill_f0_c) ^ (^cbc_refill_f1_c) ^ (^cbc_refill_f2_c) ^ (^cbc_refill_f3_c);
        /* verilator lint_on UNUSEDSIGNAL */
        if (1'b1) begin : i_duc
            logic ctx_valid_q /* verilator public_flat_rd */;
            always_ff @(posedge clk_i) begin : ff_ctx_valid
                if (!rst_n_i || cbc_inv_all_c) begin
                    ctx_valid_q <= 1'b0;
                end else if (cbc_refill_valid_c || (fe_active_c && fetch_valid_i)) begin
                    ctx_valid_q <= 1'b1;
                end
            end
            assign duc_stub_ctx_unused_w = ctx_valid_q;
        end
        assign cbc_hit_w               = 1'b0;
        assign cbc_tpl_id_w            = 6'd0;
        assign cbc_insn_len_w          = 5'd0;
        assign cbc_f0_w                = 64'd0;
        assign cbc_f1_w                = 64'd0;
        assign cbc_f2_w                = 64'd0;
        assign cbc_f3_w                = 64'd0;
        assign cbc_mpp_valid_unused_w  = 1'b0;
        assign cbc_mpp_store_unused_w  = 1'b0;
        assign cbc_mpp_size_unused_w   = 2'd0;
        assign cbc_mpp_slot_unused_w   = 5'd0;
        assign cbc_mpp_disp_unused_w   = 64'd0;
        assign cbc_inv_ack_w           = 1'b1;
        assign o_duc_hit_ctr_o         = 32'd0;
        assign o_duc_miss_ctr_o        = 32'd0;
        assign o_duc_inv_ctr_o         = 32'd0;
        assign cbc_scrub_ctr_unused_w  = 32'd0;
        assign cbc_dbg_valid_unused_w  = 1'b0;
        assign cbc_dbg_f0_unused_w     = 64'd0;
        assign cbc_hit_xpg_unused_w    = 1'b0;
        assign cbc_hit_pphi_unused_w   = 44'd0;
        assign cbc_dbg_pp_unused_w     = 44'd0;
        assign cbc_dbg_xpg_unused_w    = 1'b0;
        assign cbc_dbg_pphi_unused_w   = 44'd0;
    end

    // -------------------------------------------------------------------------
    // 3. 3-Tier Decoder (`mosaic_chimera_parsevm`: 256-LUT + 32-CAM + LEB128)
    // -------------------------------------------------------------------------
    mosaic_chimera_parsevm #(
        .CAM_ENTRIES         (CAM_ENTRIES),
        .PROG_ENTRIES        (PROG_ENTRIES),
        .MAX_STEPS           (PARSE_MAX_STEPS),
        .LUT_ENTRIES         (LUT_ENTRIES),
        .LUT_XOR_COMPACT     (LUT_XOR_COMPACT),
        .CAM_MATCH_W         (CAM_MATCH_W),
        .CAM_SEQ_SRAM        (CAM_SEQ_SRAM),
        .CKPT_N              (CKPT_N),
        .USE_ICS55_HARD_SRAM (USE_ICS55_HARD_SRAM),
        .COLD_SHADOW_BANK_EN (COLD_SHADOW_BANK_EN)
    ) i_parsevm (
        .clk_i                    (clk_i),
        .rst_n_i                  (rst_n_i),
        .cold_en_i                (cold_en_i),
        .active_bank_i            (ctrl_active_bank_w),
        .cfg_bank_i               (ctrl_cfg_bank_w),
        .cfg_stage_scrub_i        (ctrl_cfg_stage_scrub_w),
        .req_valid_i              (parse_req_valid_c),
        .req_ready_o              (parse_req_ready_w),
        .abort_i                  (parse_abort_c),
        .bytes_i                  (fetch_bytes_i),
        .valid_bytes_i            (fetch_valid_bytes_i),
        .mode_key_i               (mode_key_i),
        .decode_epoch_i           (ctrl_decode_epoch_w),
        .cfg_clear_all_i          (ctrl_cfg_clear_all_w),
        .cfg_cam_we_i             (ctrl_parse_cam_we_w),
        .cfg_cam_idx_i            (ctrl_parse_cam_idx_w),
        .cfg_cam_subword_i        (ctrl_parse_cam_subword_w),
        .cfg_cam_wdata_i          (ctrl_parse_cam_wdata_w),
        .cfg_prog_we_i            (ctrl_parse_prog_we_w),
        .cfg_prog_idx_i           (PROG_ADDR_W'({cfg_subword_i[0], cfg_idx_i[9:0]})),
        .cfg_prog_wdata_i         (ctrl_parse_prog_wdata_w),
        .cfg_lut_ctrl_we_i        (lut_ctrl_we_c),
        .cfg_lut_ctrl_wdata_i     (cfg_data_i),
        .cfg_lut_we_i             (lut_cfg_we_c),
        .cfg_lut_idx_i            (cfg_idx_i[7:0]),
        .cfg_lut_subword_i        (cfg_subword_i[1:0]),
        .cfg_lut_wdata_i          (cfg_data_i),
        .chunk_ready_i            (1'b1),
        .chunk_ack_i              (parse_chunk_ack_c),
        .ustate_mode_i            (omni_ustate_mode_c),
        .be_extract_en_i          (omni_be_extract_c),
        .pkt_fast_en_i            (omni_pkt_fast_c),
        .req_pc_i                 (fetch_pc_i),
        .ckpt_save_i              (ckpt_save_i && !native_bypass_c && !eff_pod_quiesce_c),
        .ckpt_save_id_i           (ckpt_save_id_i),
        .arch_commit_i            (arch_commit_i && !native_bypass_c && !eff_pod_quiesce_c),
        .rollback_valid_i         ((rollback_valid_i && !native_bypass_c) || eff_pod_quiesce_c),
        .rollback_to_arch_i       (eff_pod_quiesce_c ? 1'b1 : rollback_to_arch_i),
        .rollback_ckpt_id_i       (rollback_ckpt_id_i),
        .ustate_ext_we_i          (ustate_ext_we_i),
        .ustate_ext_wdata_i       (ustate_ext_wdata_i),
        .ustate_bus_en_i          (OMNI_EN),
        .accept_o                 (parse_accept_w),
        .reject_o                 (parse_reject_w),
        .busy_o                   (parse_busy_w),
        .used_cam_o               (parse_used_cam_unused_w),
        .insn_len_o               (parse_insn_len_w),
        .chunk_req_o              (parse_chunk_req_w),
        .chunk_bytes_o            (parse_chunk_bytes_w),
        .chunk_active_o           (parse_chunk_active_w),
        .need_more_o              (parse_need_more_w),
        .total_insn_len_o         (parse_total_len_w),
        .template_id_o            (parse_tpl_id_w),
        .field0_o                 (parse_f0_w),
        .field1_o                 (parse_f1_w),
        .field2_o                 (parse_f2_w),
        .field3_o                 (parse_f3_w),
        .fault_code_o             (parse_fault_code_w),
        .step_cnt_o               (parse_step_cnt_unused_w),
        .vm_running_o             (parse_vm_run_unused_w),
        .vm_accepted_this_cycle_o (parse_vm_acc_cyc_unused_w),
        .o_cam_hit_ctr_o          (o_parse_cam_hit_ctr_o),
        .o_vm_accept_ctr_o        (o_parse_vm_accept_ctr_o),
        .o_reject_ctr_o           (o_parse_reject_ctr_o),
        .m2_wbq_busy_o            (parse_m2_wbq_busy_w)
    );

    assign parse_ustate_w         = OMNI_EN ? parse_f3_w[47:40] : 8'd0;
    assign parse_acc_ustate_ent_w = OMNI_EN ? parse_f3_w[55:48] : 8'd0;
    assign parse_acc_ustate_ext_w = OMNI_EN ? parse_f3_w[63:56] : 8'd0;
    assign parse_defer_slot_w     = OMNI_EN ? parse_f3_w[39]    : 1'b0;
    assign parse_vec_hint_w       = OMNI_EN ? parse_f3_w[38:31] : 8'd0;
    assign parse_defer_br_pc_w    = OMNI_EN ? parse_f2_w        : 64'd0;

    // -------------------------------------------------------------------------
    // 4. Compact 32-Entry Hardware Control-Flow Stack (`C-Stack`)
    //    Reset-free 1RW `$mem_v2` payload SRAM + O(1) depth checkpoint/rollback
    // -------------------------------------------------------------------------
    (* ram_style = "block" *) logic [CSTACK_PAY_W-1:0] cstack_mem_q [0:CSTACK_DEPTH-1];

    logic [CSTACK_SP_W-1:0]          cstack_sp_q;
    logic [CSTACK_SP_W-1:0]          cstack_arch_sp_q;
    logic [CKPT_N-1:0]               cstack_ckpt_valid_q;
    logic [CKPT_N*CSTACK_SP_W-1:0]   cstack_ckpt_sp_q;
    logic [31:0]                     cstack_push_ctr_q;
    logic [31:0]                     cstack_pop_ctr_q;
    logic [31:0]                     cstack_rb_ctr_q;

    logic                            cstack_active_c;
    logic                            cstack_we_c;
    logic [CSTACK_IDX_W-1:0]         cstack_wr_idx_c;
    logic [CSTACK_IDX_W-1:0]         cstack_rd_idx_c;
    logic [CSTACK_IDX_W-1:0]         cstack_sram_addr_c;
    logic [CSTACK_PAY_W-1:0]         cstack_wdata_c;
    logic [CSTACK_PAY_W-1:0]         cstack_rdata_c;
    logic [CSTACK_SP_W-1:0]          cstack_next_sp_c;
    logic [CSTACK_SP_W-1:0]          cstack_rb_sp_c;
    logic                            cstack_trap_c;
    logic [7:0]                      cstack_trap_code_c;
    logic                            cstack_br_valid_c;
    logic [63:0]                     cstack_br_target_c;
    logic [4:0]                      cstack_br_saved_sp_c;
    logic [1:0]                      cstack_br_kind_c;
    logic [1:0]                      cstack_br_arity_c;
    logic                            cstack_do_push_c;
    logic                            cstack_do_pop_c;

    // Decoded frame fields read from 1RW C-Stack SRAM
    logic [1:0]                      cs_rd_kind_c;
    logic [1:0]                      cs_rd_arity_c;
    logic [4:0]                      cs_rd_saved_sp_c;
    logic [63:0]                     cs_rd_cont_pc_c;
    logic [63:0]                     cs_rd_end_pc_c;

    // Autonomous Stage-1 C-Stack wires (active when omni_cstack_auto_c && !cstack_cmd_valid_i)
    logic                            cstack_auto_mode_c;
    logic [2:0]                      cstack_auto_op_w;
    logic [4:0]                      cstack_auto_depth_w;
    logic                            cstack_auto_depth_ovf_w;
    logic                            cstack_auto_cond_w;
    logic [63:0]                     cstack_auto_cont_pc_w;
    logic                            cstack_auto_commit_w;
    /* verilator lint_off UNUSEDSIGNAL */
    logic                            cstack_auto_nocache_w;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [63:0]                     cstack_auto_br_tgt_c;
    logic                            cstack_auto_trap_c;
    logic [7:0]                      cstack_auto_trap_code_c;
    logic                            cstack_auto_we_c;
    logic                            cstack_auto_push_addr_c;
    logic [CSTACK_PAY_W-1:0]         cstack_auto_wdata_c;
    logic [CSTACK_SP_W-1:0]          cstack_auto_next_sp_c;
    logic                            cstack_auto_do_push_c;
    logic                            cstack_auto_do_pop_c;
    logic                            cstack_br_hold_q;
    logic                            cstack_exit_hold_q;
    logic                            cstack_hold_c;
    logic                            wcf_s1_hold_c;

    assign cstack_hold_c           = cstack_br_hold_q || cstack_exit_hold_q;
    assign cstack_auto_mode_c      = omni_cstack_auto_c && !cstack_cmd_valid_i;
    assign cstack_auto_push_addr_c = cstack_auto_mode_c &&
                                     ((cstack_auto_op_w == CFOP_PUSH_BLOCK) ||
                                      (cstack_auto_op_w == CFOP_PUSH_LOOP));

    assign cstack_active_c = !native_bypass_c && !eff_pod_quiesce_c && !flush_i &&
                             !rollback_valid_i && !ctrl_cfg_clear_all_w &&
                             cstack_cmd_valid_i && (cstack_cmd_op_i != CFOP_NONE);

    // 1RW address mux: push writes at cstack_sp_q, read accesses target slot
    always_comb begin : comb_cstack_addr
        logic [2:0]             eff_op_v;
        logic [4:0]             eff_depth_v;
        logic                   eff_ovf_v;
        logic [CSTACK_SP_W-1:0] rel_ext_v;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [CSTACK_SP_W-1:0] tgt_sp_v;
        /* verilator lint_on UNUSEDSIGNAL */

        eff_op_v        = cstack_auto_mode_c ? cstack_auto_op_w        : cstack_cmd_op_i;
        eff_depth_v     = cstack_auto_mode_c ? cstack_auto_depth_w     : cstack_cmd_depth_i;
        eff_ovf_v       = cstack_auto_mode_c ? cstack_auto_depth_ovf_w : 1'b0;
        rel_ext_v       = CSTACK_SP_W'(eff_depth_v);
        tgt_sp_v        = '0;
        cstack_wr_idx_c = cstack_sp_q[CSTACK_IDX_W-1:0];
        cstack_rd_idx_c = (cstack_sp_q != '0)
                          ? CSTACK_IDX_W'(cstack_sp_q - CSTACK_SP_W'(1))
                          : {CSTACK_IDX_W{1'b0}};

        if ((eff_op_v == CFOP_BRANCH) && !eff_ovf_v &&
            ({2'b00, eff_depth_v} < {1'b0, 6'(cstack_sp_q)})) begin
            tgt_sp_v        = cstack_sp_q - CSTACK_SP_W'(1) - rel_ext_v;
            cstack_rd_idx_c = tgt_sp_v[CSTACK_IDX_W-1:0];
        end
    end

    // Clock-only UNRESET 1RW `$mem_v2` C-Stack payload SRAM ([RegisterHasNoReset] clean)
    assign cstack_sram_addr_c = (cstack_we_c || cstack_auto_push_addr_c) ? cstack_wr_idx_c : cstack_rd_idx_c;

    always_ff @(posedge clk_i) begin : ff_cstack_sram
        if (cold_en_i && (cstack_we_c || cstack_auto_we_c)) begin
            cstack_mem_q[cstack_sram_addr_c] <= cstack_auto_mode_c ? cstack_auto_wdata_c : cstack_wdata_c;
        end
    end

    assign cstack_rdata_c   = cstack_mem_q[cstack_sram_addr_c];
    assign cs_rd_end_pc_c   = cstack_rdata_c[63:0];
    assign cs_rd_cont_pc_c  = cstack_rdata_c[127:64];
    assign cs_rd_saved_sp_c = cstack_rdata_c[132:128];
    assign cs_rd_arity_c    = cstack_rdata_c[134:133];
    assign cs_rd_kind_c     = cstack_rdata_c[136:135];

    always_comb begin : comb_cstack_eval
        logic [1:0]             push_kind_v;
        logic [CSTACK_SP_W-1:0] rel_ext_v;
        logic [CSTACK_SP_W-1:0] tgt_idx_sp_v;
        logic [4:0]             cur_stack_sp5_v;

        cstack_we_c          = 1'b0;
        cstack_wdata_c       = {CSTACK_PAY_W{1'b0}};
        cstack_next_sp_c     = cstack_sp_q;
        cstack_trap_c        = 1'b0;
        cstack_trap_code_c   = FAULT_NONE;
        cstack_br_valid_c    = 1'b0;
        cstack_br_target_c   = 64'd0;
        cstack_br_saved_sp_c = 5'd0;
        cstack_br_kind_c     = CF_BLOCK;
        cstack_br_arity_c    = 2'd0;
        cstack_do_push_c     = 1'b0;
        cstack_do_pop_c      = 1'b0;

        push_kind_v     = CF_BLOCK;
        rel_ext_v       = CSTACK_SP_W'(cstack_cmd_depth_i);
        tgt_idx_sp_v    = '0;
        cur_stack_sp5_v = 5'(sp_depth_o);

        if (cstack_active_c) begin
            case (cstack_cmd_op_i)
                CFOP_PUSH_BLOCK,
                CFOP_PUSH_LOOP,
                CFOP_PUSH_IF: begin
                    push_kind_v = (cstack_cmd_op_i == CFOP_PUSH_LOOP) ? CF_LOOP :
                                  (cstack_cmd_op_i == CFOP_PUSH_IF)   ? CF_IF   : CF_BLOCK;
                    if (cstack_sp_q >= CSTACK_SP_W'(CSTACK_DEPTH)) begin
                        cstack_trap_c      = 1'b1;
                        cstack_trap_code_c = FAULT_CSTACK_OVERFLOW;
                    end else begin
                        cstack_we_c      = 1'b1;
                        cstack_do_push_c = 1'b1;
                        cstack_wdata_c   = {push_kind_v, cstack_cmd_arity_i, cur_stack_sp5_v,
                                            cstack_cmd_cont_pc_i, cstack_cmd_end_pc_i};
                        cstack_next_sp_c = cstack_sp_q + CSTACK_SP_W'(1);
                    end
                end

                CFOP_ELSE: begin
                    if (cstack_sp_q == '0) begin
                        cstack_trap_c      = 1'b1;
                        cstack_trap_code_c = FAULT_CSTACK_UNDERFLOW;
                    end else begin
                        cstack_br_valid_c    = 1'b1;
                        cstack_br_target_c   = cs_rd_end_pc_c;
                        cstack_br_saved_sp_c = cs_rd_saved_sp_c;
                        cstack_br_kind_c     = cs_rd_kind_c;
                        cstack_br_arity_c    = cs_rd_arity_c;
                        cstack_next_sp_c     = cstack_sp_q - CSTACK_SP_W'(1);
                        cstack_do_pop_c      = 1'b1;
                    end
                end

                CFOP_POP_END: begin
                    if (cstack_sp_q == '0) begin
                        cstack_trap_c      = 1'b1;
                        cstack_trap_code_c = FAULT_CSTACK_UNDERFLOW;
                    end else begin
                        cstack_next_sp_c     = cstack_sp_q - CSTACK_SP_W'(1);
                        cstack_do_pop_c      = 1'b1;
                        cstack_br_saved_sp_c = cs_rd_saved_sp_c;
                        cstack_br_kind_c     = cs_rd_kind_c;
                        cstack_br_arity_c    = cs_rd_arity_c;
                    end
                end

                CFOP_BRANCH: begin
                    if ({2'b00, cstack_cmd_depth_i} >= {1'b0, 6'(cstack_sp_q)}) begin
                        cstack_trap_c      = 1'b1;
                        cstack_trap_code_c = FAULT_CSTACK_UNDERFLOW;
                    end else begin
                        tgt_idx_sp_v         = cstack_sp_q - CSTACK_SP_W'(1) - rel_ext_v;
                        cstack_br_kind_c     = cs_rd_kind_c;
                        cstack_br_arity_c    = cs_rd_arity_c;
                        cstack_br_saved_sp_c = cs_rd_saved_sp_c;
                        cstack_br_target_c   = (cs_rd_kind_c == CF_LOOP) ? cs_rd_cont_pc_c : cs_rd_end_pc_c;
                        if (!cstack_cmd_cond_i || cstack_cmd_taken_i) begin
                            cstack_br_valid_c = 1'b1;
                            cstack_next_sp_c  = (cs_rd_kind_c == CF_LOOP)
                                                ? (tgt_idx_sp_v + CSTACK_SP_W'(1))
                                                : tgt_idx_sp_v;
                            cstack_do_pop_c   = (cstack_next_sp_c < cstack_sp_q);
                        end
                    end
                end

                CFOP_CALL_RET: begin
                    if (!cstack_cmd_cond_i) begin
                        // PUSH_CALL frame
                        if (cstack_sp_q >= CSTACK_SP_W'(CSTACK_DEPTH)) begin
                            cstack_trap_c      = 1'b1;
                            cstack_trap_code_c = FAULT_CSTACK_OVERFLOW;
                        end else begin
                            cstack_we_c      = 1'b1;
                            cstack_do_push_c = 1'b1;
                            cstack_wdata_c   = {CF_CALL, cstack_cmd_arity_i, cur_stack_sp5_v,
                                                cstack_cmd_cont_pc_i, cstack_cmd_end_pc_i};
                            cstack_next_sp_c = cstack_sp_q + CSTACK_SP_W'(1);
                        end
                    end else begin
                        // POP_RET frame
                        if (cstack_sp_q == '0) begin
                            cstack_trap_c      = 1'b1;
                            cstack_trap_code_c = FAULT_CSTACK_UNDERFLOW;
                        end else begin
                            cstack_br_valid_c    = 1'b1;
                            cstack_br_target_c   = cs_rd_cont_pc_c;
                            cstack_br_saved_sp_c = cs_rd_saved_sp_c;
                            cstack_br_kind_c     = cs_rd_kind_c;
                            cstack_br_arity_c    = cs_rd_arity_c;
                            cstack_next_sp_c     = cstack_sp_q - CSTACK_SP_W'(1);
                            cstack_do_pop_c      = 1'b1;
                        end
                    end
                end

                default: ;
            endcase
        end
    end

    // Autonomous Stage-1 C-Stack resolution (zero external command dependency)
    always_comb begin : comb_cstack_auto_eval
        logic [1:0]             auto_push_kind_v;
        logic [CSTACK_SP_W-1:0] auto_rel_v;
        logic [CSTACK_SP_W-1:0] auto_tgt_sp_v;
        logic [4:0]             auto_sp5_v;

        cstack_auto_br_tgt_c    = 64'd0;
        cstack_auto_trap_c      = 1'b0;
        cstack_auto_trap_code_c = FAULT_NONE;
        cstack_auto_we_c        = 1'b0;
        cstack_auto_wdata_c     = {CSTACK_PAY_W{1'b0}};
        cstack_auto_next_sp_c   = cstack_sp_q;
        cstack_auto_do_push_c   = 1'b0;
        cstack_auto_do_pop_c    = 1'b0;

        auto_push_kind_v = CF_BLOCK;
        auto_rel_v       = CSTACK_SP_W'(cstack_auto_depth_w);
        auto_tgt_sp_v    = '0;
        auto_sp5_v       = 5'(sp_depth_o);

        if (cstack_auto_mode_c && !native_bypass_c && !eff_pod_quiesce_c &&
            !flush_i && !rollback_valid_i && !ctrl_cfg_clear_all_w) begin
            case (cstack_auto_op_w)
                CFOP_PUSH_BLOCK,
                CFOP_PUSH_LOOP: begin
                    auto_push_kind_v = (cstack_auto_op_w == CFOP_PUSH_LOOP) ? CF_LOOP : CF_BLOCK;
                    if (cstack_sp_q >= CSTACK_SP_W'(CSTACK_DEPTH)) begin
                        cstack_auto_trap_c      = 1'b1;
                        cstack_auto_trap_code_c = FAULT_CSTACK_OVERFLOW;
                    end else begin
                        cstack_auto_we_c      = cstack_auto_commit_w;
                        cstack_auto_do_push_c = 1'b1;
                        cstack_auto_wdata_c   = {auto_push_kind_v, 2'd0, auto_sp5_v,
                                                 cstack_auto_cont_pc_w, 64'd0};
                        cstack_auto_next_sp_c = cstack_sp_q + CSTACK_SP_W'(1);
                    end
                end

                CFOP_POP_END: begin
                    if (cstack_sp_q == '0) begin
                        cstack_auto_trap_c      = 1'b1;
                        cstack_auto_trap_code_c = FAULT_CSTACK_UNDERFLOW;
                    end else begin
                        cstack_auto_next_sp_c = cstack_sp_q - CSTACK_SP_W'(1);
                        cstack_auto_do_pop_c  = 1'b1;
                    end
                end

                CFOP_BRANCH: begin
                    if (cstack_auto_depth_ovf_w ||
                        ({2'b00, cstack_auto_depth_w} >= {1'b0, 6'(cstack_sp_q)})) begin
                        cstack_auto_trap_c      = 1'b1;
                        cstack_auto_trap_code_c = FAULT_CSTACK_UNDERFLOW;
                    end else begin
                        auto_tgt_sp_v = cstack_sp_q - CSTACK_SP_W'(1) - auto_rel_v;
                        if (cs_rd_kind_c == CF_LOOP) begin
                            if (cstack_auto_cond_w && (cstack_auto_depth_w != 5'd0)) begin
                                cstack_auto_trap_c      = 1'b1;
                                cstack_auto_trap_code_c = FAULT_GUEST_TRAP;
                            end else begin
                                cstack_auto_br_tgt_c  = cs_rd_cont_pc_c;
                                cstack_auto_next_sp_c = auto_tgt_sp_v + CSTACK_SP_W'(1);
                                cstack_auto_do_pop_c  = (cstack_auto_next_sp_c < cstack_sp_q);
                            end
                        end else if ((cs_rd_end_pc_c == 64'd0) ||
                                     (cstack_auto_cond_w && (cstack_auto_depth_w != 5'd0))) begin
                            cstack_auto_trap_c      = 1'b1;
                            cstack_auto_trap_code_c = FAULT_GUEST_TRAP;
                        end else begin
                            cstack_auto_br_tgt_c  = cs_rd_end_pc_c;
                            cstack_auto_next_sp_c = cstack_auto_cond_w ? cstack_sp_q : auto_tgt_sp_v;
                            cstack_auto_do_pop_c  = (cstack_auto_next_sp_c < cstack_sp_q);
                        end
                    end
                end

                CFOP_CALL_RET: begin
                    cstack_auto_next_sp_c = '0;
                    cstack_auto_do_pop_c  = (cstack_sp_q != '0);
                end

                default: ;
            endcase
        end
    end

    // O(1) C-Stack checkpoint read mux
    always_comb begin : comb_cstack_ckpt_rd
        cstack_rb_sp_c = cstack_arch_sp_q;
        for (int unsigned c = 0; c < CKPT_N; c = c + 1) begin
            if (!rollback_to_arch_i && cstack_ckpt_valid_q[c] &&
                (rollback_ckpt_id_i == CKPT_W'(c))) begin
                cstack_rb_sp_c = cstack_ckpt_sp_q[c*CSTACK_SP_W +: CSTACK_SP_W];
            end
        end
    end

    // Pre-incremented 32-bit C-Stack telemetry counters (keeps adders off control paths)
    logic [31:0] cstack_push_ctr_inc_c;
    logic [31:0] cstack_pop_ctr_inc_c;
    logic [31:0] cstack_rb_ctr_inc_c;

    assign cstack_push_ctr_inc_c = cstack_push_ctr_q + 32'd1;
    assign cstack_pop_ctr_inc_c  = cstack_pop_ctr_q  + 32'd1;
    assign cstack_rb_ctr_inc_c   = cstack_rb_ctr_q   + 32'd1;

    always_ff @(posedge clk_i) begin : ff_cstack_ctrl
        if (!rst_n_i) begin
            cstack_sp_q         <= '0;
            cstack_arch_sp_q    <= '0;
            cstack_ckpt_valid_q <= {CKPT_N{1'b0}};
            cstack_ckpt_sp_q    <= '0;
            cstack_push_ctr_q   <= 32'd0;
            cstack_pop_ctr_q    <= 32'd0;
            cstack_rb_ctr_q     <= 32'd0;
            cstack_br_hold_q    <= 1'b0;
            cstack_exit_hold_q  <= 1'b0;
        end else if (cold_en_i) begin
            if (!cstack_auto_mode_c || !cstack_br_fence_en_i || fe_clear_pipe_c || !fe_active_c ||
                (omni_cstack_auto_c && emit_trap_valid_w)) begin
                cstack_br_hold_q   <= 1'b0;
                cstack_exit_hold_q <= 1'b0;
            end else begin
                if (cstack_auto_commit_w && (cstack_auto_op_w == CFOP_BRANCH)) begin
                    cstack_br_hold_q <= 1'b1;
                end else if (!cstack_br_pend_i) begin
                    cstack_br_hold_q <= 1'b0;
                end
                if (cstack_auto_commit_w && (cstack_auto_op_w == CFOP_CALL_RET)) begin
                    cstack_exit_hold_q <= 1'b1;
                end
            end

            if (ctrl_cfg_clear_all_w ||
                (cstack_auto_mode_c &&
                 (ctrl_uoc_inv_all_w || ctrl_uoc_switch_bank_v_w || native_bypass_c || !ctrl_entered_w))) begin
                cstack_sp_q         <= '0;
                cstack_arch_sp_q    <= '0;
                cstack_ckpt_valid_q <= {CKPT_N{1'b0}};
            end else if (eff_pod_quiesce_c) begin
                // Clean SPLIT<->FUSE mode-switch quiesce: roll back speculative C-Stack
                // frames to architectural depth without incrementing rollback telemetry.
                cstack_sp_q         <= cstack_arch_sp_q;
            end else if (!native_bypass_c) begin
                if (ckpt_save_i && !rollback_valid_i) begin
                    for (int unsigned c = 0; c < CKPT_N; c = c + 1) begin
                        if (ckpt_save_id_i == CKPT_W'(c)) begin
                            cstack_ckpt_valid_q[c] <= 1'b1;
                            cstack_ckpt_sp_q[c*CSTACK_SP_W +: CSTACK_SP_W] <= cstack_sp_q;
                        end
                    end
                end

                if (arch_commit_i && !rollback_valid_i) begin
                    cstack_arch_sp_q <= cstack_sp_q;
                end

                if (rollback_valid_i) begin
                    cstack_sp_q     <= cstack_rb_sp_c;
                    cstack_rb_ctr_q <= cstack_rb_ctr_inc_c;
                end else if (cstack_active_c && !cstack_trap_c) begin
                    cstack_sp_q <= cstack_next_sp_c;
                    if (cstack_do_push_c) begin
                        cstack_push_ctr_q <= cstack_push_ctr_inc_c;
                    end
                    if (cstack_do_pop_c) begin
                        cstack_pop_ctr_q <= cstack_pop_ctr_inc_c;
                    end
                end else if (cstack_auto_mode_c && cstack_auto_commit_w) begin
                    cstack_sp_q      <= cstack_auto_next_sp_c;
                    cstack_arch_sp_q <= cstack_auto_next_sp_c;
                    if (cstack_auto_do_push_c) begin
                        cstack_push_ctr_q <= cstack_push_ctr_inc_c;
                    end
                    if (cstack_auto_do_pop_c) begin
                        cstack_pop_ctr_q <= cstack_pop_ctr_inc_c;
                    end
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // 5. Streaming Superblock Bundle Collector (`BBUF`) + `Chimera-DuC` Engine
    // -------------------------------------------------------------------------
    logic [1:0]             fe_state_q;
    logic [63:0]            pend_pc_q;
    logic [63:0]            pend_cur_pc_q;
    logic [4:0]             pend_valid_bytes_q;
    logic [15:0]            pend_asid_q;
    logic [43:0]            pend_phys_page_q;
    logic [15:0]            pend_code_gen_q;
    logic                   pend_exec_perm_q;
    logic                   pend_flush_after_q;
    logic [63:0]            pend_linmem_addr_q;
    logic                   ext_chunk_active_q;
    logic [63:0]            ext_next_pc_q;
    logic                   need_more_q;
    logic [63:0]            wait_pc_q;
    logic [4:0]             wait_bytes_q;

    // 4-slot Bundle Collector (packs up to EMIT_W=4 guest ops into 1 DuC entry!)
    logic [2:0]             bbuf_cnt_q;
    logic                   bbuf_ready_q;
    logic                   bbuf_compact_q;
    logic                   bbuf_no_duc_q;
    logic                   bbuf_no_uoc_q;
    logic [4:0]             bbuf_total_len_q;
    logic [63:0]            bbuf_base_pc_q;
    logic [15:0]            bbuf_asid_q;
    logic [43:0]            bbuf_phys_page_q;
    logic [15:0]            bbuf_code_gen_q;
    logic                   bbuf_exec_perm_q;
    logic [EMIT_W-1:0][TPL_IDX_W-1:0] bbuf_tpl_q;
    logic [EMIT_W-1:0][63:0]          bbuf_pc_q;
    logic [EMIT_W-1:0][4:0]           bbuf_len_q;
    logic [EMIT_W-1:0][63:0]          bbuf_f0_q;
    logic [EMIT_W-1:0][63:0]          bbuf_f1_q;
    logic [EMIT_W-1:0]                bbuf_linmem_q;
    logic [EMIT_W-1:0][7:0]           bbuf_ustate_ent_q;
    logic [EMIT_W-1:0][7:0]           bbuf_vhint_q;
    logic [7:0]                       bbuf_ustate_ext_q;
    logic [EMIT_W-1:0]                bbuf_defer_slot_q;
    logic [63:0]                      bbuf_defer_br_pc_q;
    logic                             bbuf_defer_pair_q;
    logic [1:0]                       bbuf_chain_rem_q;
    logic                             bbuf_chain_cont_q;
    logic [TPL_IDX_W-1:0]             bbuf_chain_tpl_q;

    // 1-op spill buffer when a non-compact or boundary-breaking op finishes ParseVM
    logic                   spill_valid_q;
    logic                   spill_compact_q;
    logic                   spill_break_q;
    logic                   spill_no_duc_q;
    logic                   spill_no_uoc_q;
    logic [1:0]             spill_chain_rem_q;
    logic [TPL_IDX_W-1:0]   spill_tpl_q;
    logic [63:0]            spill_pc_q;
    logic [4:0]             spill_len_q;
    logic [63:0]            spill_f0_q;
    logic [63:0]            spill_f1_q;
    logic                   spill_linmem_q;
    logic [7:0]             spill_ustate_ent_q;
    logic [7:0]             spill_vhint_q;
    logic [7:0]             spill_ustate_ext_q;
    logic                   spill_defer_slot_q;
    logic [63:0]            spill_defer_br_pc_q;
    logic [15:0]            spill_asid_q;
    logic [43:0]            spill_phys_page_q;
    logic [15:0]            spill_code_gen_q;
    logic                   spill_exec_perm_q;

    // Registered frontend parse/permission fault pulse
    logic                   fe_fault_valid_q;
    logic [7:0]             fe_fault_code_q;
    logic [63:0]            fe_fault_pc_q;

    logic [31:0]            superblock_ctr_q;
    logic [31:0]            superblock_ctr_inc_c;
    assign superblock_ctr_inc_c = superblock_ctr_q + 32'd1;

    // Bubble-free II=1 Pipeline Register Cut between DuC/BBUF and Emitter Stage-0
    //   * `fe_emit_valid_q` is resettable & cleared in 1 cycle on flush/rollback/trap.
    //   * Bulk payload regs are clock-only unreset (`slang-tidy` [RegisterHasNoReset] clean).
    logic [EMIT_W-1:0]           fe_emit_valid_q;
    /* verilator lint_off UNUSEDSIGNAL */
    logic                        fe_emit_no_cache_q;
    logic                        fe_emit_chain_cont_q;
    logic                        fe_emit_chain_more_q;
    logic                        s1_no_cache_q;
    logic                        s1_chain_cont_q;
    logic                        s1_chain_more_q;
    logic [7:0]                  s1_ustate_ent_q;
    logic [7:0]                  s1_ustate_ext_q;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [EMIT_W*TPL_IDX_W-1:0] fe_emit_tpl_q;
    logic [EMIT_W*64-1:0]        fe_emit_pc_q;
    logic [EMIT_W*5-1:0]         fe_emit_len_q;
    logic [EMIT_W*64-1:0]        fe_emit_f0_q;
    logic [EMIT_W*64-1:0]        fe_emit_f1_q;
    logic [EMIT_W*8-1:0]         fe_emit_ustate_q;
    logic [EMIT_W*8-1:0]         fe_emit_vhint_q;
    logic [7:0]                  fe_emit_ustate_ext_q;
    logic [EMIT_W-1:0]           fe_emit_defer_slot_q;
    logic [63:0]                 fe_emit_defer_br_pc_q;
    logic                        fe_emit_can_accept_c;
    logic                        fe_emit_flush_c;

    // v2.7 Synthesizable 1RW 2-Way 1024x64 (8 KiB) Bounded Linear-Probing CF-Cache (`CFG_CF_DESC`)
    // Identical cycle-for-cycle behavior in Sim (`USE_ICS55_HARD_SRAM=0`) and ASIC (`USE_ICS55_HARD_SRAM=1`).
    logic [EMIT_W*64-1:0]        fe_emit_cf_desc_c;
    logic                        fe_emit_has_wcf_seq_c;
    logic                        cf_probe_stall_c;
    logic [2:0]                  s1_cf_kind0_q;

    if (OMNI_EN) begin : g_cf_desc_cache
        function automatic logic [63:0] unpack_cf_desc(input logic [34:0] pw);
            logic       is_tbl_v;
            logic [2:0] k_v;
            k_v      = pw[2:0];
            is_tbl_v = (k_v == 3'd4) || (k_v == 3'd7);
            unpack_cf_desc = {
                14'd0,
                is_tbl_v ? {pw[34:30], pw[29:15]} : 20'd0,
                pw[14:3],
                is_tbl_v ? 15'd0 : pw[29:15],
                k_v
            };
        endfunction

        logic [1:0][511:0] cf_valid_q;
        logic [511:0]      cf_probe_more_q;
        logic              cf_clear_c;
        logic [14:0]       cf_widx_c;
        logic              cf_w_is_tbl_c;
        logic [63:0]       cf_wdata_c;
        logic              cf_wfound_c;
        logic [8:0]        cf_wb_sel_c;
        logic              cf_wway_sel_c;
        logic [3:0]        cf_wdist_c;
        logic              cf_we0_c;
        logic              cf_we1_c;

        logic [63:0]       cf_init_off64_c;
        logic              cf_init_in_rng_c;
        logic [14:0]       cf_init_key_c;
        logic [8:0]        cf_init_b0_c;
        logic              cf_start_new_c;
        logic              cf_need_more_step_c;
        logic              cf_re_c;
        logic [8:0]        cf_raddr_c;
        logic [8:0]        cf_next_b_c;
        logic [3:0]        cf_next_step_c;

        /* verilator lint_off UNUSEDSIGNAL */
        logic [63:0]       cf_rdata0_w;
        logic [63:0]       cf_rdata1_w;
        /* verilator lint_on UNUSEDSIGNAL */

        logic [14:0]       cf_probe_key_q;
        logic              cf_probe_in_rng_q;
        logic [8:0]        cf_probe_b_q;
        logic [3:0]        cf_probe_step_q;
        logic              cf_probe_v0_q;
        logic              cf_probe_v1_q;
        logic              cf_probe_more_d1_q;
        logic              cf_probe_fresh_q;
        logic              cf_probe_retry_q;
        logic              cf_probe_done_q;
        logic [63:0]       cf_probe_res_q;

        logic              cf_hit0_c;
        logic              cf_hit1_c;
        logic              cf_hit_any_c;
        logic [63:0]       cf_live_desc_c;

        assign cf_clear_c    = ctrl_cfg_clear_all_w ||
                               (ext_cfg_mani_ok_c && (cfg_op_i == CFG_OMNI_CTRL) && (cfg_subword_i == 3'd2));
        assign cf_widx_c     = {cfg_subword_i[1:0], cfg_data_i[62:60], cfg_idx_i};
        assign cf_w_is_tbl_c = (cfg_data_i[2:0] == 3'd4) || (cfg_data_i[2:0] == 3'd7);
        assign cf_wdata_c    = {
            14'd0,
            cf_widx_c,
            cf_w_is_tbl_c ? cfg_data_i[49:45] : 5'd0,
            cf_w_is_tbl_c ? cfg_data_i[44:30] : cfg_data_i[17:3],
            cfg_data_i[29:18],
            cfg_data_i[2:0]
        };

        always_comb begin : comb_cf_write_alloc
            logic [8:0] b_v;
            cf_wfound_c   = 1'b0;
            cf_wb_sel_c   = cf_widx_c[8:0];
            cf_wway_sel_c = 1'b0;
            cf_wdist_c    = 4'd0;
            b_v           = 9'd0;
            for (int unsigned d = 0; d < 16; d = d + 1) begin
                b_v = cf_widx_c[8:0] + 9'(d);
                if (!cf_wfound_c) begin
                    if (!cf_valid_q[0][b_v]) begin
                        cf_wfound_c   = 1'b1;
                        cf_wb_sel_c   = b_v;
                        cf_wway_sel_c = 1'b0;
                        cf_wdist_c    = 4'(d);
                    end else if (!cf_valid_q[1][b_v]) begin
                        cf_wfound_c   = 1'b1;
                        cf_wb_sel_c   = b_v;
                        cf_wway_sel_c = 1'b1;
                        cf_wdist_c    = 4'(d);
                    end
                end
            end
        end

        assign cf_we0_c = cold_en_i && cf_desc_we_c && cf_wfound_c && !cf_wway_sel_c;
        assign cf_we1_c = cold_en_i && cf_desc_we_c && cf_wfound_c &&  cf_wway_sel_c;

        assign cf_init_off64_c  = emit_in_pc_c[0 +: 64] - cf_code_base_q;
        assign cf_init_in_rng_c = (cf_init_off64_c[63:15] == 49'd0);
        assign cf_init_key_c    = cf_init_off64_c[14:0];
        assign cf_init_b0_c     = cf_init_key_c[8:0];

        assign cf_hit0_c        = cf_probe_fresh_q && cf_probe_in_rng_q && cf_probe_v0_q &&
                                  (cf_rdata0_w[49:35] == cf_probe_key_q);
        assign cf_hit1_c        = cf_probe_fresh_q && cf_probe_in_rng_q && cf_probe_v1_q &&
                                  (cf_rdata1_w[49:35] == cf_probe_key_q);
        assign cf_hit_any_c     = cf_hit0_c || cf_hit1_c;
        assign cf_live_desc_c   = cf_hit0_c ? unpack_cf_desc(cf_rdata0_w[34:0]) :
                                  (cf_hit1_c ? unpack_cf_desc(cf_rdata1_w[34:0]) : 64'd0);

        assign cf_need_more_step_c = omni_cf_table_c && fe_emit_valid_q[0] &&
                                     !cf_probe_done_q && cf_probe_in_rng_q &&
                                     (cf_probe_retry_q ||
                                      (cf_probe_fresh_q && !cf_hit_any_c &&
                                       cf_probe_more_d1_q && (cf_probe_step_q < 4'd15)));
        assign cf_probe_stall_c    = cf_need_more_step_c;

        assign cf_next_b_c         = cf_probe_retry_q ? cf_probe_b_q    : (cf_probe_b_q + 9'd1);
        assign cf_next_step_c      = cf_probe_retry_q ? cf_probe_step_q : (cf_probe_step_q + 4'd1);

        assign cf_start_new_c      = omni_cf_table_c && emit_in_valid_c[0] && fe_emit_can_accept_c &&
                                     !fe_emit_flush_c && !(omni_cstack_auto_c && emit_trap_valid_w);
        assign cf_re_c             = cold_en_i && !cf_desc_we_c &&
                                     ((cf_start_new_c && cf_init_in_rng_c) || cf_need_more_step_c);
        assign cf_raddr_c          = cf_need_more_step_c ? cf_next_b_c : cf_init_b0_c;

        if (USE_ICS55_HARD_SRAM) begin : g_cf_sram_hard
            w4_chimera_cf_sram_ics55 u_cf_sram (
                .clk_i    (clk_i),
                .rst_ni   (rst_n_i),
                .re_i     (cf_re_c),
                .raddr_i  (cf_raddr_c),
                .rdata0_o (cf_rdata0_w),
                .rdata1_o (cf_rdata1_w),
                .we0_i    (cf_we0_c),
                .we1_i    (cf_we1_c),
                .waddr_i  (cf_wb_sel_c),
                .wdata_i  (cf_wdata_c)
            );
        end else begin : g_cf_sram_behav
            (* ram_style = "block" *) logic [63:0] cf_way0_mem_q [0:511];
            (* ram_style = "block" *) logic [63:0] cf_way1_mem_q [0:511];
            logic [63:0] cf_way0_q;
            logic [63:0] cf_way1_q;

            always_ff @(posedge clk_i) begin : ff_cf_sram_behav
                if (cf_we0_c) begin
                    cf_way0_mem_q[cf_wb_sel_c] <= cf_wdata_c;
                end else if (cf_re_c) begin
                    cf_way0_q <= cf_way0_mem_q[cf_raddr_c];
                end
                if (cf_we1_c) begin
                    cf_way1_mem_q[cf_wb_sel_c] <= cf_wdata_c;
                end else if (cf_re_c) begin
                    cf_way1_q <= cf_way1_mem_q[cf_raddr_c];
                end
            end

            assign cf_rdata0_w = cf_way0_q;
            assign cf_rdata1_w = cf_way1_q;
        end

        always_ff @(posedge clk_i) begin : ff_cf_cache_ctrl
            if (!rst_n_i) begin
                cf_valid_q[0]      <= 512'd0;
                cf_valid_q[1]      <= 512'd0;
                cf_probe_more_q    <= 512'd0;
                cf_probe_key_q     <= 15'd0;
                cf_probe_in_rng_q  <= 1'b0;
                cf_probe_b_q       <= 9'd0;
                cf_probe_step_q    <= 4'd0;
                cf_probe_v0_q      <= 1'b0;
                cf_probe_v1_q      <= 1'b0;
                cf_probe_more_d1_q <= 1'b0;
                cf_probe_fresh_q   <= 1'b0;
                cf_probe_retry_q   <= 1'b0;
                cf_probe_done_q    <= 1'b0;
                cf_probe_res_q     <= 64'd0;
            end else if (cold_en_i) begin
                if (cf_clear_c) begin
                    cf_valid_q[0]   <= 512'd0;
                    cf_valid_q[1]   <= 512'd0;
                    cf_probe_more_q <= 512'd0;
                end else if (cf_desc_we_c && cf_wfound_c) begin
                    cf_valid_q[cf_wway_sel_c][cf_wb_sel_c] <= 1'b1;
                    for (int unsigned d = 0; d < 15; d = d + 1) begin
                        if (4'(d) < cf_wdist_c) begin
                            cf_probe_more_q[cf_widx_c[8:0] + 9'(d)] <= 1'b1;
                        end
                    end
                end

                if (cf_clear_c || fe_emit_flush_c || (omni_cstack_auto_c && emit_trap_valid_w)) begin
                    cf_probe_in_rng_q  <= 1'b0;
                    cf_probe_step_q    <= 4'd0;
                    cf_probe_v0_q      <= 1'b0;
                    cf_probe_v1_q      <= 1'b0;
                    cf_probe_more_d1_q <= 1'b0;
                    cf_probe_fresh_q   <= 1'b0;
                    cf_probe_retry_q   <= 1'b0;
                    cf_probe_done_q    <= 1'b0;
                    cf_probe_res_q     <= 64'd0;
                end else if (cf_need_more_step_c) begin
                    cf_probe_b_q       <= cf_next_b_c;
                    cf_probe_step_q    <= cf_next_step_c;
                    cf_probe_v0_q      <= cf_valid_q[0][cf_next_b_c];
                    cf_probe_v1_q      <= cf_valid_q[1][cf_next_b_c];
                    cf_probe_more_d1_q <= cf_probe_more_q[cf_next_b_c];
                    cf_probe_fresh_q   <= !cf_desc_we_c;
                    cf_probe_retry_q   <= cf_desc_we_c;
                    cf_probe_done_q    <= 1'b0;
                end else if (fe_emit_can_accept_c) begin
                    if (cf_start_new_c && cf_init_in_rng_c) begin
                        cf_probe_key_q     <= cf_init_key_c;
                        cf_probe_in_rng_q  <= 1'b1;
                        cf_probe_b_q       <= cf_init_b0_c;
                        cf_probe_step_q    <= 4'd0;
                        cf_probe_v0_q      <= cf_valid_q[0][cf_init_b0_c];
                        cf_probe_v1_q      <= cf_valid_q[1][cf_init_b0_c];
                        cf_probe_more_d1_q <= cf_probe_more_q[cf_init_b0_c];
                        cf_probe_fresh_q   <= !cf_desc_we_c;
                        cf_probe_retry_q   <= cf_desc_we_c;
                        cf_probe_done_q    <= 1'b0;
                    end else begin
                        cf_probe_in_rng_q  <= 1'b0;
                        cf_probe_step_q    <= 4'd0;
                        cf_probe_fresh_q   <= 1'b0;
                        cf_probe_retry_q   <= 1'b0;
                        cf_probe_done_q    <= 1'b0;
                    end
                end else if (fe_emit_valid_q[0] && !cf_probe_done_q) begin
                    cf_probe_done_q  <= 1'b1;
                    cf_probe_res_q   <= cf_live_desc_c;
                    cf_probe_fresh_q <= 1'b0;
                    cf_probe_retry_q <= 1'b0;
                end
            end
        end

        always_comb begin : comb_fe_emit_cf_desc
            fe_emit_cf_desc_c = '0;
            if (omni_cf_table_c && fe_emit_valid_q[0] && !cf_probe_stall_c) begin
                fe_emit_cf_desc_c[0 +: 64] = cf_probe_done_q ? cf_probe_res_q : cf_live_desc_c;
            end
        end
    end else begin : g_no_cf_desc_cache
        assign cf_probe_stall_c  = 1'b0;
        assign fe_emit_cf_desc_c = '0;
    end
    assign fe_emit_has_wcf_seq_c = omni_cf_table_c && fe_emit_valid_q[0] && (fe_emit_cf_desc_c[2:0] >= 3'd5);

    // Combinational decode & superblock packing helpers
    logic                   duc_len_ready_c;
    logic                   need_more_hold_c;
    logic                   warm_duc_hit_c;
    logic                   bbuf_need_drain_c;
    logic                   bbuf_fire_c;
    logic                   warm_fire_c;
    logic                   perm_fault_now_c;
    logic                   chunk_perm_fault_c;
    logic [63:0]            bbuf_end_pc_c;
    /* verilator lint_off UNUSEDSIGNAL */
    logic                   fe_need_more_bytes_c;
    logic                   fe_in_prog_valid_c;
    logic [63:0]            fe_in_prog_pc_c;
    logic                   fe_emit_drain_busy_c;
    /* verilator lint_on UNUSEDSIGNAL */

    // ParseVM decoded fields
    logic [TPL_IDX_W-1:0]   dec_tpl_id_c;
    logic                   dec_force_break_c;
    logic                   dec_is_linmem_c;
    logic                   dec_no_duc_c;
    logic                   dec_no_uoc_c;
    logic [4:0]             dec_eff_len5_c;
    logic [63:0]            dec_eff_f0_c;
    logic [63:0]            dec_eff_f1_c;
    logic                   dec_f0_s23_ok_c;
    logic                   dec_f1_s24_ok_c;
    logic                   dec_fits_compact_c;
    logic                   dec_can_append_c;
    logic [5:0]             dec_next_len_sum_c;

    assign fe_clear_pipe_c      = native_bypass_c || flush_i || rollback_valid_i ||
                                  ctrl_cfg_clear_all_w || ctrl_freeze_w || cstack_trap_c ||
                                  eff_pod_quiesce_c;
    assign fe_emit_flush_c      = native_bypass_c || flush_i || rollback_valid_i ||
                                  ctrl_cfg_clear_all_w || cstack_trap_c ||
                                  eff_pod_quiesce_c;
    assign fe_emit_pop_ready_c  = !cf_probe_stall_c &&
                                  (!POD_HOOKS_EN
                                   ? emit_in_ready_w
                                   : (eff_pod_fused_peer_c
                                      ? pod_peer_pop_ready_i
                                      : (eff_pod_fused_host_c
                                         ? pod_host_fire_s0_i
                                         : (emit_in_ready_w && !emit_spill_busy_w))));
    assign fe_emit_can_accept_c = (!(|fe_emit_valid_q)) || fe_emit_pop_ready_c;
    assign bbuf_end_pc_c        = bbuf_base_pc_q + {59'd0, bbuf_total_len_q};

    // ParseVM result unpacking (supports full 8-bit template IDs via field3[8:0])
    logic dec_ustate_solo_c;
    logic dec_is_defer_br_c;
    logic bbuf_wait_defer_c;

    assign dec_ustate_solo_c  = (omni_ustate_mode_c != 2'd0) &&
                                ((parse_acc_ustate_ent_w != parse_acc_ustate_ext_w) ||
                                 ((omni_ustate_mode_c == 2'd1) && (parse_acc_ustate_ent_w[3:0] != 4'd0)));
    assign dec_is_defer_br_c  = (EMIT_W >= 2) && (omni_ustate_mode_c == 2'd2) &&
                                !parse_acc_ustate_ent_w[0] && parse_acc_ustate_ext_w[0];
    assign bbuf_wait_defer_c  = (EMIT_W >= 2) && (omni_ustate_mode_c == 2'd2) &&
                                (bbuf_cnt_q == 3'd1) && !bbuf_defer_pair_q &&
                                !bbuf_ustate_ent_q[0][0] && bbuf_ustate_ext_q[0];

    logic [1:0] dec_chain_extra_c;
    assign dec_chain_extra_c  = OMNI_EN ? parse_f3_w[21:20] : 2'd0;
    assign dec_tpl_id_c       = ((TPL_IDX_W > 8) && parse_f3_w[12])
                                ? parse_f3_w[TPL_IDX_W-1:0]
                                : (parse_f3_w[8]
                                   ? TPL_IDX_W'(parse_f3_w[7:0])
                                   : TPL_IDX_W'(parse_tpl_id_w));
    assign dec_force_break_c  = parse_f3_w[16] || pend_flush_after_q || dec_no_duc_c ||
                                (dec_chain_extra_c != 2'd0) ||
                                (dec_ustate_solo_c && !dec_is_defer_br_c);
    assign dec_is_linmem_c    = parse_f3_w[17];
    assign dec_no_duc_c       = ext_chunk_active_q || (parse_total_len_w > 7'd16) ||
                                (dec_chain_extra_c != 2'd0) ||
                                ((omni_ustate_mode_c != 2'd0) &&
                                 ((parse_acc_ustate_ent_w != 8'd0) ||
                                  (parse_acc_ustate_ext_w != 8'd0) ||
                                  parse_defer_slot_w));
    assign dec_no_uoc_c       = ext_chunk_active_q || (parse_total_len_w > 7'd16);

    logic bbuf_has_vhint_c;
    always_comb begin : comb_bbuf_has_vhint
        bbuf_has_vhint_c = 1'b0;
        for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
            if ((3'(k) < bbuf_cnt_q) && (bbuf_vhint_q[k] != 8'd0)) begin
                bbuf_has_vhint_c = 1'b1;
            end
        end
    end
    assign dec_eff_len5_c     = (parse_total_len_w > 7'd31) ? 5'd31 : parse_total_len_w[4:0];
    assign dec_eff_f0_c       = dec_is_linmem_c ? pend_linmem_addr_q : parse_f0_w;
    assign dec_eff_f1_c       = parse_f1_w;
    assign dec_f0_s23_ok_c    = dec_is_linmem_c ||
                                (parse_f0_w[63:22] == {42{parse_f0_w[22]}});
    assign dec_f1_s24_ok_c    = (parse_f1_w[63:23] == {41{parse_f1_w[23]}});
    assign dec_fits_compact_c = !dec_no_duc_c &&
                                (parse_insn_len_w >= 5'd1) && (parse_insn_len_w <= 5'd8) &&
                                dec_f0_s23_ok_c && dec_f1_s24_ok_c;
    assign dec_next_len_sum_c = {1'b0, bbuf_total_len_q} + {1'b0, parse_insn_len_w};
    localparam logic [2:0] MAX2_UOP_BBUF_LIM = (EMIT_W > 1) ? 3'(EMIT_W - 1) : 3'd1;
    assign dec_can_append_c   = (bbuf_cnt_q == 3'd0)
                                ? 1'b1
                                : (bbuf_wait_defer_c
                                   ? (parse_defer_slot_w && (pend_pc_q == bbuf_end_pc_c))
                                   : (!omni_cf_table_c && !dec_no_duc_c && !bbuf_no_duc_q &&
                                      (bbuf_chain_rem_q == 2'd0) &&
                                      bbuf_compact_q && dec_fits_compact_c &&
                                      !parse_f3_w[18] &&
                                      !(parse_f3_w[19] && (bbuf_cnt_q >= MAX2_UOP_BBUF_LIM)) &&
                                      (bbuf_cnt_q < 3'(EMIT_W)) &&
                                      (pend_pc_q == bbuf_end_pc_c) &&
                                      (dec_next_len_sum_c <= 6'd16) &&
                                      (pend_phys_page_q == bbuf_phys_page_q) &&
                                      (pend_asid_q == bbuf_asid_q) &&
                                      (pend_code_gen_q == bbuf_code_gen_q)));

    // Stage-0 pre-DuC lookup & drain decode (zero feedback from cbc_hit_w!)
    logic fetch_discont_c;
    assign fetch_discont_c    = fetch_valid_i && (bbuf_cnt_q != 3'd0) &&
                                (bbuf_wait_defer_c
                                 ? (fetch_pc_i != bbuf_end_pc_c)
                                 : ((fetch_pc_i != bbuf_end_pc_c) ||
                                    (fetch_phys_page_i != bbuf_phys_page_q) ||
                                    (fetch_asid_i != bbuf_asid_q) ||
                                    (fetch_code_gen_i != bbuf_code_gen_q) ||
                                    !bbuf_compact_q || bbuf_no_duc_q ||
                                    (bbuf_total_len_q >= 5'd16)));

    assign bbuf_need_drain_c  = (bbuf_cnt_q != 3'd0) &&
                                (bbuf_ready_q || spill_valid_q ||
                                 (!fetch_valid_i && !bbuf_wait_defer_c) ||
                                 fetch_discont_c);

    // Probe Chimera-DuC when idle, active, and bbuf is empty
    assign cbc_lookup_valid_c = fe_active_c && !fe_clear_pipe_c && !fe_fault_valid_q &&
                                (fe_state_q == FE_IDLE) && (bbuf_cnt_q == 3'd0) &&
                                (bbuf_chain_rem_q == 2'd0) && !spill_valid_q && fetch_valid_i;

    assign bbuf_fire_c        = fe_active_c && !fe_clear_pipe_c && !cstack_hold_c &&
                                (((fe_state_q == FE_IDLE) && bbuf_need_drain_c) ||
                                 ((fe_state_q == FE_PARSE_WAIT) && ext_chunk_active_q &&
                                  !parse_accept_w && (bbuf_cnt_q != 3'd0) &&
                                  (bbuf_ready_q || !fetch_valid_i))) &&
                                fe_emit_can_accept_c;

    assign perm_fault_now_c   = fe_active_c && !fe_clear_pipe_c && !fe_fault_valid_q &&
                                (fe_state_q == FE_IDLE) && !bbuf_need_drain_c &&
                                (bbuf_chain_rem_q == 2'd0) && !spill_valid_q && fetch_valid_i && !fetch_exec_perm_ok_i;

    assign chunk_perm_fault_c = fe_active_c && !fe_clear_pipe_c && !fe_fault_valid_q &&
                                (fe_state_q == FE_PARSE_WAIT) && ext_chunk_active_q &&
                                !parse_chunk_req_w && (bbuf_cnt_q == 3'd0) &&
                                fetch_valid_i && (fetch_pc_i == ext_next_pc_q) &&
                                !fetch_exec_perm_ok_i;

    assign parse_abort_c      = fe_clear_pipe_c || !fe_active_c || chunk_perm_fault_c;

    // Post-DuC hit/miss & 4-way frontend demand/continuation dispatch
    assign duc_len_ready_c    = (cbc_insn_len_w != 5'd0) && (cbc_insn_len_w <= fetch_valid_bytes_i);
    assign need_more_hold_c   = need_more_q && fetch_valid_i && fetch_exec_perm_ok_i &&
                                (fetch_pc_i == wait_pc_q) && (fetch_valid_bytes_i <= wait_bytes_q);
    assign warm_duc_hit_c     = cbc_lookup_valid_c && cbc_hit_w && duc_len_ready_c;
    assign warm_fire_c        = warm_duc_hit_c && fe_emit_can_accept_c && !cstack_hold_c;
    assign parse_req_valid_c  = fe_active_c && !fe_clear_pipe_c && !fe_fault_valid_q && !cstack_hold_c &&
                                (fe_state_q == FE_IDLE) && !bbuf_need_drain_c &&
                                (bbuf_chain_rem_q == 2'd0) && !spill_valid_q && fetch_valid_i && fetch_exec_perm_ok_i &&
                                !warm_duc_hit_c && !need_more_hold_c &&
                                parse_req_ready_w;
    assign parse_chunk_ack_c  = fe_active_c && !fe_clear_pipe_c &&
                                (fe_state_q == FE_PARSE_WAIT) && ext_chunk_active_q &&
                                parse_chunk_active_w && !parse_vm_run_unused_w &&
                                !parse_chunk_req_w && !parse_accept_w && !parse_reject_w &&
                                fetch_valid_i && fetch_exec_perm_ok_i &&
                                (fetch_pc_i == ext_next_pc_q) &&
                                (parse_need_more_w ? (fetch_valid_bytes_i > wait_bytes_q)
                                                   : (fetch_valid_bytes_i != 5'd0));

    // Pack Emitter Input Bundle & DuC Refill Payload (zero $mod/$div, constant loops)
    always_comb begin : comb_emit_and_duc_pack
        logic [2:0]  warm_cnt_m1_v;
        logic        warm_compact_v;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [63:0] w_lane_v;
        /* verilator lint_on UNUSEDSIGNAL */
        logic [63:0] w_f0_sext_v;
        logic [63:0] w_f1_sext_v;
        logic [4:0]  w_pc_off_v;
        logic [4:0]  w_len_v;
        logic        w_is_lm_v;
        logic [63:0] pack_word_v [0:3];
        logic [4:0]  lane_off_v;
        logic [2:0]  lane_len_m1_v;
        logic [58:0] fetch_pc_hi_inc_v;
        logic [5:0]  w_pc_lo_sum_v;

        emit_in_valid_c      = {EMIT_W{1'b0}};
        emit_in_tpl_id_c     = {(EMIT_W*TPL_IDX_W){1'b0}};
        emit_in_pc_c         = {(EMIT_W*64){1'b0}};
        emit_in_len_c        = {(EMIT_W*5){1'b0}};
        emit_in_f0_c         = {(EMIT_W*64){1'b0}};
        emit_in_f1_c         = {(EMIT_W*64){1'b0}};
        emit_in_ustate_c     = {(EMIT_W*8){1'b0}};
        emit_in_vhint_c      = {(EMIT_W*8){1'b0}};
        emit_in_ustate_ext_c = parse_ustate_w;
        emit_in_defer_slot_c = {EMIT_W{1'b0}};
        emit_in_defer_br_pc_c = 64'd0;

        warm_cnt_m1_v     = {1'b0, cbc_tpl_id_w[1:0]};
        warm_compact_v    = cbc_tpl_id_w[2];
        w_lane_v          = 64'd0;
        w_f0_sext_v       = 64'd0;
        w_f1_sext_v       = 64'd0;
        w_pc_off_v        = 5'd0;
        w_len_v           = 5'd1;
        w_is_lm_v         = 1'b0;
        fetch_pc_hi_inc_v = fetch_pc_i[63:5] + 59'd1;
        w_pc_lo_sum_v     = 6'd0;

        if (warm_fire_c) begin
            if (!warm_compact_v) begin
                // Single full-width 64-bit immediate op from DuC
                emit_in_valid_c[0]                  = 1'b1;
                emit_in_tpl_id_c[0 +: TPL_IDX_W]    = cbc_f2_w[TPL_IDX_W-1:0];
                emit_in_pc_c[0 +: 64]               = fetch_pc_i;
                emit_in_len_c[0 +: 5]               = cbc_insn_len_w;
                emit_in_f0_c[0 +: 64]               = cbc_f2_w[16] ? fetch_linmem_addr_i : cbc_f0_w;
                emit_in_f1_c[0 +: 64]               = cbc_f1_w;
            end else begin
                // Superscalar 1..4-op packed superblock burst from DuC in 1 cycle!
                for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
                    case (k)
                        0:       w_lane_v = cbc_f0_w;
                        1:       w_lane_v = cbc_f1_w;
                        2:       w_lane_v = cbc_f2_w;
                        default: w_lane_v = cbc_f3_w;
                    endcase
                    w_pc_off_v    = w_lane_v[12:8];
                    w_len_v       = {2'b00, w_lane_v[15:13]} + 5'd1;
                    w_is_lm_v     = w_lane_v[39];
                    w_f0_sext_v   = {{41{w_lane_v[38]}}, w_lane_v[38:16]};
                    w_f1_sext_v   = {{40{w_lane_v[63]}}, w_lane_v[63:40]};
                    w_pc_lo_sum_v = {1'b0, fetch_pc_i[4:0]} + {1'b0, w_pc_off_v};
                    if (3'(k) <= warm_cnt_m1_v) begin
                        emit_in_valid_c[k]                         = 1'b1;
                        emit_in_tpl_id_c[k*TPL_IDX_W +: TPL_IDX_W] = w_lane_v[TPL_IDX_W-1:0];
                        emit_in_pc_c[k*64 +: 64]                   = {w_pc_lo_sum_v[5] ? fetch_pc_hi_inc_v : fetch_pc_i[63:5],
                                                                      w_pc_lo_sum_v[4:0]};
                        emit_in_len_c[k*5 +: 5]                    = w_len_v;
                        emit_in_f0_c[k*64 +: 64]                   = w_is_lm_v ? fetch_linmem_addr_i : w_f0_sext_v;
                        emit_in_f1_c[k*64 +: 64]                   = w_f1_sext_v;
                    end
                end
            end
        end else if (bbuf_fire_c) begin
            emit_in_ustate_ext_c  = bbuf_ustate_ext_q;
            emit_in_defer_br_pc_c = bbuf_defer_br_pc_q;
            if ((EMIT_W >= 2) && bbuf_defer_pair_q) begin
                // P2 DEFER_BR_1: emit delay-slot op in lane 0 (EPC=br_pc) + deferred branch in lane 1!
                /* verilator lint_off SELRANGE */
                emit_in_valid_c[0]                         = 1'b1;
                emit_in_tpl_id_c[0 +: TPL_IDX_W]           = bbuf_tpl_q[1];
                emit_in_pc_c[0 +: 64]                      = bbuf_pc_q[0];
                emit_in_len_c[0 +: 5]                      = bbuf_len_q[1];
                emit_in_f0_c[0 +: 64]                      = bbuf_f0_q[1];
                emit_in_f1_c[0 +: 64]                      = bbuf_f1_q[1];
                emit_in_ustate_c[0 +: 8]                   = bbuf_ustate_ent_q[0];
                emit_in_vhint_c[0 +: 8]                    = bbuf_vhint_q[1];
                emit_in_defer_slot_c[0]                    = 1'b1;
                emit_in_defer_br_pc_c                      = bbuf_pc_q[0];

                emit_in_valid_c[1]                         = 1'b1;
                emit_in_tpl_id_c[TPL_IDX_W +: TPL_IDX_W]   = bbuf_tpl_q[0];
                emit_in_pc_c[64 +: 64]                     = bbuf_pc_q[0];
                emit_in_len_c[5 +: 5]                      = bbuf_len_q[0];
                emit_in_f0_c[64 +: 64]                     = bbuf_f0_q[0];
                emit_in_f1_c[64 +: 64]                     = bbuf_f1_q[0];
                emit_in_ustate_c[8 +: 8]                   = bbuf_ustate_ent_q[0];
                emit_in_vhint_c[8 +: 8]                    = bbuf_vhint_q[0];
                /* verilator lint_on SELRANGE */
            end else begin
                for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
                    if (3'(k) < bbuf_cnt_q) begin
                        emit_in_valid_c[k]                         = 1'b1;
                        emit_in_tpl_id_c[k*TPL_IDX_W +: TPL_IDX_W] = bbuf_tpl_q[k];
                        emit_in_pc_c[k*64 +: 64]                   = bbuf_pc_q[k];
                        emit_in_len_c[k*5 +: 5]                    = bbuf_len_q[k];
                        emit_in_f0_c[k*64 +: 64]                   = bbuf_f0_q[k];
                        emit_in_f1_c[k*64 +: 64]                   = bbuf_f1_q[k];
                        emit_in_ustate_c[k*8 +: 8]                 = bbuf_ustate_ent_q[k];
                        emit_in_vhint_c[k*8 +: 8]                  = bbuf_vhint_q[k];
                        emit_in_defer_slot_c[k]                    = bbuf_defer_slot_q[k];
                    end
                end
            end
        end

        // Refill Chimera-DuC on cold bbuf completion
        for (int unsigned k = 0; k < 4; k = k + 1) begin
            pack_word_v[k] = 64'd0;
        end
        lane_off_v    = 5'd0;
        lane_len_m1_v = 3'd0;

        for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
            if (3'(k) < bbuf_cnt_q) begin
                lane_off_v    = 5'(bbuf_pc_q[k] - bbuf_base_pc_q);
                lane_len_m1_v = (bbuf_len_q[k] != 5'd0) ? 3'(bbuf_len_q[k] - 5'd1) : 3'd0;
                pack_word_v[k] = {
                    bbuf_f1_q[k][23:0],
                    bbuf_linmem_q[k],
                    bbuf_f0_q[k][22:0],
                    lane_len_m1_v,
                    lane_off_v,
                    8'(bbuf_tpl_q[k])
                };
            end
        end

        cbc_refill_valid_c     = bbuf_fire_c && (bbuf_cnt_q != 3'd0) && !bbuf_no_duc_q && !bbuf_has_vhint_c;
        cbc_refill_va_pc_c     = bbuf_base_pc_q;
        cbc_refill_asid_c      = bbuf_asid_q;
        cbc_refill_phys_page_c = bbuf_phys_page_q;
        cbc_refill_code_gen_c  = bbuf_code_gen_q;
        cbc_refill_exec_perm_c = bbuf_exec_perm_q;
        cbc_refill_insn_len_c  = bbuf_total_len_q;

        if (bbuf_compact_q) begin
            cbc_refill_tpl_id_c = {3'd0, 1'b1, 2'(bbuf_cnt_q - 3'd1)};
            cbc_refill_f0_c     = pack_word_v[0];
            cbc_refill_f1_c     = pack_word_v[1];
            cbc_refill_f2_c     = pack_word_v[2];
            cbc_refill_f3_c     = pack_word_v[3];
        end else begin
            cbc_refill_tpl_id_c = 6'd0;
            cbc_refill_f0_c     = bbuf_f0_q[0];
            cbc_refill_f1_c     = bbuf_f1_q[0];
            cbc_refill_f2_c     = {47'd0, bbuf_linmem_q[0], 8'd0,
                                   8'(bbuf_tpl_q[0])};
            cbc_refill_f3_c     = 64'd0;
        end
    end

    // Sequential Frontend Stream FSM & Bundle Collector
    always_ff @(posedge clk_i) begin : ff_fe_stream
        if (!rst_n_i) begin
            fe_state_q         <= FE_IDLE;
            pend_pc_q          <= 64'd0;
            pend_cur_pc_q      <= 64'd0;
            pend_valid_bytes_q <= 5'd0;
            pend_asid_q        <= 16'd0;
            pend_phys_page_q   <= 44'd0;
            pend_code_gen_q    <= 16'd0;
            pend_exec_perm_q   <= 1'b0;
            pend_flush_after_q <= 1'b0;
            pend_linmem_addr_q <= 64'd0;
            ext_chunk_active_q <= 1'b0;
            ext_next_pc_q      <= 64'd0;
            need_more_q        <= 1'b0;
            wait_pc_q          <= 64'd0;
            wait_bytes_q       <= 5'd0;
            bbuf_cnt_q         <= 3'd0;
            bbuf_ready_q       <= 1'b0;
            bbuf_compact_q     <= 1'b0;
            bbuf_no_duc_q      <= 1'b0;
            bbuf_no_uoc_q      <= 1'b0;
            bbuf_total_len_q   <= 5'd0;
            bbuf_base_pc_q     <= 64'd0;
            bbuf_asid_q        <= 16'd0;
            bbuf_phys_page_q   <= 44'd0;
            bbuf_code_gen_q    <= 16'd0;
            bbuf_exec_perm_q   <= 1'b0;
            bbuf_tpl_q         <= '0;
            bbuf_pc_q          <= '0;
            bbuf_len_q         <= '0;
            bbuf_f0_q          <= '0;
            bbuf_f1_q          <= '0;
            bbuf_linmem_q      <= {EMIT_W{1'b0}};
            bbuf_ustate_ent_q  <= '0;
            bbuf_vhint_q       <= '0;
            bbuf_ustate_ext_q  <= 8'd0;
            bbuf_defer_slot_q  <= {EMIT_W{1'b0}};
            bbuf_defer_br_pc_q <= 64'd0;
            bbuf_defer_pair_q  <= 1'b0;
            bbuf_chain_rem_q   <= 2'd0;
            bbuf_chain_cont_q  <= 1'b0;
            bbuf_chain_tpl_q   <= {TPL_IDX_W{1'b0}};
            spill_valid_q      <= 1'b0;
            spill_compact_q    <= 1'b0;
            spill_break_q      <= 1'b0;
            spill_no_duc_q     <= 1'b0;
            spill_no_uoc_q     <= 1'b0;
            spill_chain_rem_q  <= 2'd0;
            spill_tpl_q        <= {TPL_IDX_W{1'b0}};
            spill_pc_q         <= 64'd0;
            spill_len_q        <= 5'd0;
            spill_f0_q         <= 64'd0;
            spill_f1_q         <= 64'd0;
            spill_linmem_q     <= 1'b0;
            spill_ustate_ent_q <= 8'd0;
            spill_vhint_q      <= 8'd0;
            spill_ustate_ext_q <= 8'd0;
            spill_defer_slot_q <= 1'b0;
            spill_defer_br_pc_q <= 64'd0;
            spill_asid_q       <= 16'd0;
            spill_phys_page_q  <= 44'd0;
            spill_code_gen_q   <= 16'd0;
            spill_exec_perm_q  <= 1'b0;
            fe_fault_valid_q   <= 1'b0;
            fe_fault_code_q    <= FAULT_NONE;
            fe_fault_pc_q      <= 64'd0;
            ext_cfg_reject_q   <= 1'b0;
            staged_omni_cfg_q   <= 32'd0;
            staged_omni_valid_q <= 1'b0;
            for (int unsigned bi = 0; bi < NBANKS; bi = bi + 1) begin
                b_active_omni_cfg_q[bi]   <= 32'd0;
                b_active_omni_valid_q[bi] <= 1'b0;
            end
            prev_omni_epoch_q   <= 8'd0;
            superblock_ctr_q    <= 32'd0;
            fe_emit_valid_q      <= {EMIT_W{1'b0}};
            fe_emit_no_cache_q   <= 1'b0;
            fe_emit_chain_cont_q <= 1'b0;
            fe_emit_chain_more_q <= 1'b0;
            s1_no_cache_q        <= 1'b0;
            s1_chain_cont_q      <= 1'b0;
            s1_chain_more_q      <= 1'b0;
            s1_ustate_ent_q      <= 8'd0;
            s1_ustate_ext_q     <= 8'd0;
            s1_cf_kind0_q       <= 3'd0;
            cf_code_base_q      <= 64'd0;
        end else if (cold_en_i) begin
            if (fe_clear_pipe_c || !fe_active_c || !fe_emit_drain_busy_c) begin
                fe_fault_valid_q <= 1'b0;
                fe_fault_code_q  <= FAULT_NONE;
                fe_fault_pc_q    <= 64'd0;
            end
            prev_omni_epoch_q <= ctrl_decode_epoch_w;
            ext_cfg_reject_q  <= cfg_valid_i && cfg_op_i[2] &&
                                 (!ext_cfg_is_lut_c ||
                                  ((cfg_op_i == CFG_OMNI_CTRL)
                                   ? (!ext_cfg_mani_ok_c || (cfg_subword_i > 3'd2))
                                   : !ext_cfg_sram_ok_c));
            if (ctrl_cfg_clear_all_w) begin
                cf_code_base_q <= 64'd0;
            end else if (ext_cfg_mani_ok_c && (cfg_op_i == CFG_OMNI_CTRL) && (cfg_subword_i == 3'd2)) begin
                cf_code_base_q <= cfg_data_i;
            end

            if (xcmd_valid_i && (xcmd_op_i == 3'd1) && (ctrl_pack_state_w != PACK_QUIESCING) &&
                (cfg_lock_i == 2'b00)) begin
                staged_omni_cfg_q   <= 32'd0;
                staged_omni_valid_q <= 1'b0;
            end else if (omni_cfg_we_c) begin
                staged_omni_cfg_q   <= cfg_data_i[31:0];
                staged_omni_valid_q <= 1'b1;
            end else if (ext_cfg_mani_ok_c && (cfg_op_i == 3'd3) && (cfg_subword_i == 3'd3) &&
                         (cfg_data_i[63:32] != 32'd0)) begin
                staged_omni_cfg_q   <= cfg_data_i[63:32];
                staged_omni_valid_q <= 1'b1;
            end

            if (ctrl_cfg_clear_all_w || (!COLD_SHADOW_BANK_EN && !ctrl_active_valid_w)) begin
                for (int unsigned bi = 0; bi < NBANKS; bi = bi + 1) begin
                    b_active_omni_cfg_q[bi]   <= 32'd0;
                    b_active_omni_valid_q[bi] <= 1'b0;
                end
            end else begin
                if (COLD_SHADOW_BANK_EN && ctrl_cfg_stage_scrub_w) begin
                    b_active_omni_cfg_q[cfg_omni_b_c]   <= 32'd0;
                    b_active_omni_valid_q[cfg_omni_b_c] <= 1'b0;
                end
                if ((ctrl_decode_epoch_w != prev_omni_epoch_q) && ctrl_active_valid_w &&
                    !ctrl_uoc_switch_bank_v_w) begin
                    b_active_omni_cfg_q[act_omni_b_c]   <= staged_omni_cfg_q;
                    b_active_omni_valid_q[act_omni_b_c] <= staged_omni_valid_q;
                end
            end

            // Registered II=1 Emitter Input Queue Valid Control + Stage-1 ustate/no_cache tracker
            if (fe_emit_flush_c || (omni_cstack_auto_c && emit_trap_valid_w)) begin
                fe_emit_valid_q      <= {EMIT_W{1'b0}};
                fe_emit_no_cache_q   <= 1'b0;
                fe_emit_chain_cont_q <= 1'b0;
                fe_emit_chain_more_q <= 1'b0;
                s1_no_cache_q        <= 1'b0;
                s1_chain_cont_q      <= 1'b0;
                s1_chain_more_q      <= 1'b0;
                s1_cf_kind0_q        <= 3'd0;
            end else begin
                if ((|fe_emit_valid_q) && fe_emit_pop_ready_c) begin
                    // Note: Wasm `kind>=5` non-cache gating is driven dynamically by `ei_loop_busy_unused_w`
                    // so pre-call `canon_flush_req_c` argument materialization remains UOC-cacheable!
                    s1_no_cache_q   <= fe_emit_no_cache_q;
                    s1_chain_cont_q <= fe_emit_chain_cont_q;
                    s1_chain_more_q <= fe_emit_chain_more_q;
                    s1_ustate_ent_q <= fe_emit_ustate_q[7:0];
                    s1_ustate_ext_q <= fe_emit_ustate_ext_q;
                    s1_cf_kind0_q   <= fe_emit_cf_desc_c[2:0];
                end
                if (fe_emit_can_accept_c) begin
                    fe_emit_valid_q      <= emit_in_valid_c;
                    fe_emit_no_cache_q   <= bbuf_fire_c && bbuf_no_uoc_q;
                    fe_emit_chain_cont_q <= bbuf_fire_c && bbuf_chain_cont_q;
                    fe_emit_chain_more_q <= bbuf_fire_c && (bbuf_chain_rem_q != 2'd0);
                end
            end

            if (fe_clear_pipe_c || !fe_active_c || (omni_cstack_auto_c && emit_trap_valid_w)) begin
                fe_state_q         <= FE_IDLE;
                ext_chunk_active_q <= 1'b0;
                need_more_q        <= 1'b0;
                bbuf_cnt_q         <= 3'd0;
                bbuf_ready_q       <= 1'b0;
                bbuf_compact_q     <= 1'b0;
                bbuf_no_duc_q      <= 1'b0;
                bbuf_no_uoc_q      <= 1'b0;
                bbuf_total_len_q   <= 5'd0;
                bbuf_defer_pair_q  <= 1'b0;
                bbuf_chain_rem_q   <= 2'd0;
                bbuf_chain_cont_q  <= 1'b0;
                spill_valid_q      <= 1'b0;
                spill_no_duc_q     <= 1'b0;
                spill_no_uoc_q     <= 1'b0;
                spill_chain_rem_q  <= 2'd0;
            end else begin
                if (need_more_q && fetch_valid_i && (!fetch_exec_perm_ok_i ||
                    (fetch_pc_i != wait_pc_q) || (fetch_valid_bytes_i > wait_bytes_q))) begin
                    need_more_q <= 1'b0;
                end

                if (warm_fire_c) begin
                    superblock_ctr_q <= superblock_ctr_inc_c;
                end

                if (bbuf_fire_c) begin
                    superblock_ctr_q     <= superblock_ctr_inc_c;
                    if (bbuf_chain_rem_q != 2'd0) begin
                        bbuf_cnt_q        <= 3'd1;
                        bbuf_ready_q      <= 1'b1;
                        bbuf_compact_q    <= 1'b0;
                        bbuf_no_duc_q     <= 1'b1;
                        bbuf_chain_cont_q <= 1'b1;
                        bbuf_tpl_q[0]     <= bbuf_chain_tpl_q;
                        bbuf_chain_tpl_q  <= bbuf_chain_tpl_q + TPL_IDX_W'(1);
                        bbuf_chain_rem_q  <= bbuf_chain_rem_q - 2'd1;
                    end else begin
                        // Copy spill payload unconditionally on bbuf_fire_c (guarded by bbuf_cnt_q!)
                        // Cuts spill_valid_q fanout from 356 -> ~10 (~0.75 ns saved!)
                        bbuf_base_pc_q       <= spill_pc_q;
                        bbuf_asid_q          <= spill_asid_q;
                        bbuf_phys_page_q     <= spill_phys_page_q;
                        bbuf_code_gen_q      <= spill_code_gen_q;
                        bbuf_exec_perm_q     <= spill_exec_perm_q;
                        bbuf_tpl_q[0]        <= spill_tpl_q;
                        bbuf_pc_q[0]         <= spill_pc_q;
                        bbuf_len_q[0]        <= spill_len_q;
                        bbuf_f0_q[0]         <= spill_f0_q;
                        bbuf_f1_q[0]         <= spill_f1_q;
                        bbuf_linmem_q[0]     <= spill_linmem_q;
                        bbuf_ustate_ent_q[0] <= spill_ustate_ent_q;
                        bbuf_vhint_q[0]      <= spill_vhint_q;
                        bbuf_ustate_ext_q    <= spill_ustate_ext_q;
                        bbuf_defer_slot_q[0] <= spill_defer_slot_q;
                        bbuf_defer_br_pc_q   <= spill_defer_br_pc_q;
                        bbuf_defer_pair_q    <= 1'b0;
                        bbuf_chain_cont_q    <= 1'b0;
                        if (spill_valid_q) begin
                            bbuf_cnt_q        <= 3'd1;
                            bbuf_ready_q      <= (!spill_compact_q || spill_break_q || spill_no_duc_q ||
                                                  (spill_chain_rem_q != 2'd0)) &&
                                                 !((EMIT_W >= 2) && (omni_ustate_mode_c == 2'd2) &&
                                                   !spill_ustate_ent_q[0] && spill_ustate_ext_q[0]);
                            bbuf_compact_q    <= spill_compact_q && (spill_chain_rem_q == 2'd0);
                            bbuf_no_duc_q     <= spill_no_duc_q || (spill_chain_rem_q != 2'd0);
                            bbuf_no_uoc_q     <= spill_no_uoc_q;
                            bbuf_total_len_q  <= spill_len_q;
                            bbuf_chain_rem_q  <= spill_chain_rem_q;
                            bbuf_chain_tpl_q  <= spill_tpl_q + TPL_IDX_W'(1);
                            spill_valid_q     <= 1'b0;
                            spill_no_duc_q    <= 1'b0;
                            spill_no_uoc_q    <= 1'b0;
                            spill_chain_rem_q <= 2'd0;
                        end else begin
                            bbuf_cnt_q        <= 3'd0;
                            bbuf_ready_q      <= 1'b0;
                            bbuf_compact_q    <= 1'b0;
                            bbuf_no_duc_q     <= 1'b0;
                            bbuf_no_uoc_q     <= 1'b0;
                            bbuf_total_len_q  <= 5'd0;
                            bbuf_chain_rem_q  <= 2'd0;
                        end
                    end
                end

                case (fe_state_q)
                    FE_IDLE: begin
                        if (perm_fault_now_c) begin
                            fe_fault_valid_q <= 1'b1;
                            fe_fault_code_q  <= FAULT_EXEC_PERM;
                            fe_fault_pc_q    <= bbuf_wait_defer_c ? bbuf_base_pc_q : fetch_pc_i;
                            if (bbuf_wait_defer_c) begin
                                bbuf_cnt_q        <= 3'd0;
                                bbuf_ready_q      <= 1'b0;
                                bbuf_defer_pair_q <= 1'b0;
                            end else if ((bbuf_cnt_q != 3'd0) && !bbuf_fire_c) begin
                                bbuf_ready_q      <= 1'b1;
                            end
                        end else if (parse_req_valid_c) begin
                            fe_state_q         <= FE_PARSE_WAIT;
                            pend_pc_q          <= fetch_pc_i;
                            pend_cur_pc_q      <= fetch_pc_i;
                            pend_valid_bytes_q <= fetch_valid_bytes_i;
                            pend_asid_q        <= fetch_asid_i;
                            pend_phys_page_q   <= fetch_phys_page_i;
                            pend_code_gen_q    <= fetch_code_gen_i;
                            pend_exec_perm_q   <= fetch_exec_perm_ok_i;
                            pend_flush_after_q <= fetch_bundle_flush_i;
                            pend_linmem_addr_q <= fetch_linmem_addr_i;
                            ext_chunk_active_q <= 1'b0;
                        end
                    end

                    FE_PARSE_WAIT: begin
                        if (parse_chunk_req_w) begin
                            ext_chunk_active_q <= 1'b1;
                            ext_next_pc_q      <= pend_cur_pc_q + {59'd0, parse_chunk_bytes_w};
                            pend_cur_pc_q      <= pend_cur_pc_q + {59'd0, parse_chunk_bytes_w};
                            wait_bytes_q       <= 5'd0;
                            if ((bbuf_cnt_q != 3'd0) && !bbuf_fire_c) begin
                                bbuf_ready_q <= 1'b1;
                            end
                        end else if (chunk_perm_fault_c) begin
                            fe_state_q         <= FE_IDLE;
                            ext_chunk_active_q <= 1'b0;
                            fe_fault_valid_q   <= 1'b1;
                            fe_fault_code_q    <= FAULT_EXEC_PERM;
                            fe_fault_pc_q      <= pend_pc_q;
                        end else if (parse_accept_w) begin
                            fe_state_q         <= FE_IDLE;
                            ext_chunk_active_q <= 1'b0;
                            if (dec_can_append_c) begin
                                if (bbuf_cnt_q == 3'd0) begin
                                    bbuf_base_pc_q     <= pend_pc_q;
                                    bbuf_asid_q        <= pend_asid_q;
                                    bbuf_phys_page_q   <= pend_phys_page_q;
                                    bbuf_code_gen_q    <= pend_code_gen_q;
                                    bbuf_exec_perm_q   <= pend_exec_perm_q;
                                    bbuf_compact_q     <= dec_fits_compact_c;
                                    bbuf_no_duc_q      <= dec_no_duc_c;
                                    bbuf_no_uoc_q      <= dec_no_uoc_c;
                                    bbuf_total_len_q   <= dec_eff_len5_c;
                                    bbuf_defer_pair_q  <= 1'b0;
                                    bbuf_defer_br_pc_q <= parse_defer_slot_w ? parse_defer_br_pc_w : pend_pc_q;
                                    bbuf_chain_rem_q   <= dec_chain_extra_c;
                                    bbuf_chain_cont_q  <= 1'b0;
                                    bbuf_chain_tpl_q   <= dec_tpl_id_c + TPL_IDX_W'(1);
                                end else begin
                                    bbuf_total_len_q   <= dec_next_len_sum_c[4:0];
                                    if (bbuf_wait_defer_c) begin
                                        bbuf_defer_pair_q <= 1'b1;
                                    end
                                end
                                bbuf_ustate_ext_q <= parse_acc_ustate_ext_w;
                                for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
                                    if (bbuf_cnt_q == 3'(k)) begin
                                        bbuf_tpl_q[k]        <= dec_tpl_id_c;
                                        bbuf_pc_q[k]         <= pend_pc_q;
                                        bbuf_len_q[k]        <= dec_eff_len5_c;
                                        bbuf_f0_q[k]         <= dec_eff_f0_c;
                                        bbuf_f1_q[k]         <= dec_eff_f1_c;
                                        bbuf_linmem_q[k]     <= dec_is_linmem_c;
                                        bbuf_ustate_ent_q[k] <= parse_acc_ustate_ent_w;
                                        bbuf_vhint_q[k]      <= parse_vec_hint_w;
                                        bbuf_defer_slot_q[k] <= parse_defer_slot_w;
                                    end
                                end
                                bbuf_cnt_q   <= bbuf_cnt_q + 3'd1;
                                bbuf_ready_q <= bbuf_wait_defer_c ? 1'b1
                                              : (dec_is_defer_br_c ? 1'b0
                                                 : (((bbuf_cnt_q + 3'd1) == 3'(EMIT_W)) ||
                                                    !dec_fits_compact_c || dec_force_break_c || dec_no_duc_c));
                            end else begin
                                // Existing bbuf fires next cycle, then spill becomes new bbuf[0]
                                bbuf_ready_q        <= 1'b1;
                                spill_valid_q       <= 1'b1;
                                spill_compact_q     <= dec_fits_compact_c;
                                spill_break_q       <= dec_force_break_c;
                                spill_no_duc_q      <= dec_no_duc_c;
                                spill_no_uoc_q      <= dec_no_uoc_c;
                                spill_chain_rem_q   <= dec_chain_extra_c;
                                spill_tpl_q         <= dec_tpl_id_c;
                                spill_pc_q          <= pend_pc_q;
                                spill_len_q         <= dec_eff_len5_c;
                                spill_f0_q          <= dec_eff_f0_c;
                                spill_f1_q          <= dec_eff_f1_c;
                                spill_linmem_q      <= dec_is_linmem_c;
                                spill_ustate_ent_q  <= parse_acc_ustate_ent_w;
                                spill_vhint_q       <= parse_vec_hint_w;
                                spill_ustate_ext_q  <= parse_acc_ustate_ext_w;
                                spill_defer_slot_q  <= parse_defer_slot_w;
                                spill_defer_br_pc_q <= parse_defer_slot_w ? parse_defer_br_pc_w : pend_pc_q;
                                spill_asid_q        <= pend_asid_q;
                                spill_phys_page_q   <= pend_phys_page_q;
                                spill_code_gen_q    <= pend_code_gen_q;
                                spill_exec_perm_q   <= pend_exec_perm_q;
                            end
                        end else if (parse_reject_w) begin
                            fe_state_q         <= FE_IDLE;
                            ext_chunk_active_q <= 1'b0;
                            if (!ext_chunk_active_q &&
                                (parse_fault_code_w == FAULT_PARSE_TRUNCATED) &&
                                (pend_valid_bytes_q < 5'd16)) begin
                                // 4-way contract `need_more`: partial window < 16B needs next beat/page
                                need_more_q  <= 1'b1;
                                wait_pc_q    <= pend_pc_q;
                                wait_bytes_q <= pend_valid_bytes_q;
                            end else begin
                                fe_fault_valid_q  <= 1'b1;
                                fe_fault_code_q   <= parse_fault_code_w;
                                fe_fault_pc_q     <= (bbuf_wait_defer_c || parse_defer_slot_w)
                                                     ? (bbuf_wait_defer_c ? bbuf_base_pc_q : parse_defer_br_pc_w)
                                                     : pend_pc_q;
                                if (bbuf_wait_defer_c) begin
                                    bbuf_cnt_q        <= 3'd0;
                                    bbuf_ready_q      <= 1'b0;
                                    bbuf_defer_pair_q <= 1'b0;
                                end else if ((bbuf_cnt_q != 3'd0) && !bbuf_fire_c) begin
                                    bbuf_ready_q      <= 1'b1;
                                end
                            end
                        end else if (parse_chunk_ack_c) begin
                            pend_valid_bytes_q <= fetch_valid_bytes_i;
                            wait_bytes_q       <= fetch_valid_bytes_i;
                        end
                    end

                    default: begin
                        fe_state_q <= FE_IDLE;
                    end
                endcase
            end
        end
    end

    // Clock-only UNRESET payload registers for II=1 DuC/BBUF -> Emitter decouple stage
    // (always guarded by resettable `fe_emit_valid_q`; `slang-tidy` [RegisterHasNoReset] clean).
    // Per-lane enable (!fe_emit_valid_q[k] || emit_in_ready_w) removes ParseVM/DuC decode
    // from FF clock-enable pins and splits 800-bit DE fanout into 4x <=205-bit lanes.
    always_ff @(posedge clk_i) begin : ff_fe_emit_payload
        if (cold_en_i && (!(|fe_emit_valid_q) || fe_emit_pop_ready_c)) begin
            fe_emit_ustate_ext_q  <= emit_in_ustate_ext_c;
            fe_emit_defer_br_pc_q <= emit_in_defer_br_pc_c;
        end
        for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
            if (cold_en_i && (!fe_emit_valid_q[k] || fe_emit_pop_ready_c)) begin
                fe_emit_tpl_q[k*TPL_IDX_W +: TPL_IDX_W] <= emit_in_tpl_id_c[k*TPL_IDX_W +: TPL_IDX_W];
                fe_emit_pc_q[k*64 +: 64]                <= emit_in_pc_c[k*64 +: 64];
                fe_emit_len_q[k*5 +: 5]                 <= emit_in_len_c[k*5 +: 5];
                fe_emit_f0_q[k*64 +: 64]                <= emit_in_f0_c[k*64 +: 64];
                fe_emit_f1_q[k*64 +: 64]                <= emit_in_f1_c[k*64 +: 64];
                fe_emit_ustate_q[k*8 +: 8]              <= emit_in_ustate_c[k*8 +: 8];
                fe_emit_vhint_q[k*8 +: 8]               <= emit_in_vhint_c[k*8 +: 8];
                fe_emit_defer_slot_q[k]                 <= emit_in_defer_slot_c[k];
            end
        end
    end

    // -------------------------------------------------------------------------
    // 6. Native RVA23 Micro-Op Emitter (`mosaic_chimera_emitter`) + Optional
    //    Wave 15B-2 Split/Merge Pod Fused Host/Peer & Narrow Spill Adapter
    // -------------------------------------------------------------------------
    assign emit_flush_c = flush_i || cstack_trap_c;

    // Internal emitter bundle & output wires (width = EMIT_INT_W; equals EMIT_W
    // when POD_HOOKS_EN == 1'b0 for 100% zero-overhead standalone pass-through).
    logic [EMIT_INT_W-1:0]           ei_in_valid_c;
    logic [EMIT_INT_W*TPL_IDX_W-1:0] ei_in_tpl_id_c;
    logic [EMIT_INT_W*64-1:0]        ei_in_pc_c;
    logic [EMIT_INT_W*5-1:0]         ei_in_len_c;
    logic [EMIT_INT_W*64-1:0]        ei_in_f0_c;
    logic [EMIT_INT_W*64-1:0]        ei_in_f1_c;
    logic [EMIT_INT_W*8-1:0]         ei_in_ustate_c;
    logic [EMIT_INT_W*8-1:0]         ei_in_vhint_c;
    logic [EMIT_INT_W-1:0]           ei_in_defer_slot_c;
    logic [EMIT_INT_W*64-1:0]        ei_in_cf_desc_c;
    logic                            ei_out_ready_c;

    logic [EMIT_INT_W-1:0]           ei_emit_valid_w;
    logic [EMIT_INT_W*3-1:0]         ei_emit_class_w;
    logic [EMIT_INT_W*2-1:0]         ei_emit_domain_w;
    logic [EMIT_INT_W*6-1:0]         ei_emit_rd_w;
    logic [EMIT_INT_W*6-1:0]         ei_emit_rs1_w;
    logic [EMIT_INT_W*6-1:0]         ei_emit_rs2_w;
    logic [EMIT_INT_W*6-1:0]         ei_emit_rs3_w;
    logic [EMIT_INT_W*64-1:0]        ei_emit_imm_w;
    logic [EMIT_INT_W*64-1:0]        ei_emit_pc_w;
    logic [EMIT_INT_W*6-1:0]         ei_emit_op_w;
    logic [EMIT_INT_W*3-1:0]         ei_emit_mem_size_w;
    logic [EMIT_INT_W-1:0]           ei_emit_use_imm_w;
    logic [EMIT_INT_W-1:0]           ei_emit_is_amo_w;
    logic [EMIT_INT_W-1:0]           ei_emit_amo_aq_w;
    logic [EMIT_INT_W-1:0]           ei_emit_amo_rl_w;
    logic [EMIT_INT_W-1:0]           ei_emit_ztso_w;
    logic [EMIT_INT_W-1:0]           ei_emit_is_mmio_w;
    logic [EMIT_INT_W-1:0]           ei_emit_is_linmem_w;
    logic [EMIT_INT_W-1:0]           ei_emit_bounds_ok_w;
    logic [EMIT_INT_W-1:0]           ei_emit_is_ext_alu_w;
    logic [EMIT_INT_W-1:0]           ei_emit_wr_aux6_w;
    logic [EMIT_INT_W-1:0]           ei_emit_rd_aux6_w;
    logic [EMIT_INT_W-1:0]           ei_emit_op_flag0_w;
    logic [EMIT_INT_W-1:0]           ei_emit_op_flag1_w;
    logic [EMIT_INT_W*3-1:0]         ei_emit_aux_ctrl_w;
    logic [EMIT_INT_W-1:0]           ei_emit_macro_first_w;
    logic [EMIT_INT_W-1:0]           ei_emit_macro_last_w;
    logic [EMIT_INT_W-1:0]           ei_emit_store_auth_w;

    /* verilator lint_off UNUSEDSIGNAL */
    logic [EMIT_INT_W-1:0]           ei_f_s1_valid_w;
    logic [EMIT_INT_W-1:0]           ei_f_s1_tpl_ok_w;
    logic [EMIT_INT_W*64-1:0]        ei_f_s1_tpl_rdata_w;
    logic [EMIT_INT_W*64-1:0]        ei_f_s1_f0_w;
    logic [EMIT_INT_W*64-1:0]        ei_f_s1_f1_w;
    logic [EMIT_INT_W*4-1:0]         ei_emit_guest_len_w;
    logic                            ei_emit_step_valid_w;
    logic [63:0]                     ei_emit_end_pc_w;
    /* verilator lint_on UNUSEDSIGNAL */

    assign wcf_s1_hold_c = omni_cf_table_c && wcf_br_pend_i && ei_f_s1_valid_w[0] && (s1_cf_kind0_q >= 3'd5);

    if (!POD_HOOKS_EN) begin : g_ei_in_standalone
            assign ei_in_valid_c  = cf_probe_stall_c ? {EMIT_W{1'b0}} : fe_emit_valid_q;
            assign ei_in_tpl_id_c = fe_emit_tpl_q;
            assign ei_in_pc_c     = fe_emit_pc_q;
            assign ei_in_len_c    = fe_emit_len_q;
            assign ei_in_f0_c     = fe_emit_f0_q;
            assign ei_in_f1_c     = fe_emit_f1_q;
        end else if (POD_HOST_EN && (EMIT_INT_W >= (2 * EMIT_W))) begin : g_ei_in_pod_host
            always_comb begin : comb_ei_in_host
                ei_in_valid_c  = {EMIT_INT_W{1'b0}};
                ei_in_tpl_id_c = {(EMIT_INT_W*TPL_IDX_W){1'b0}};
                ei_in_pc_c     = {(EMIT_INT_W*64){1'b0}};
                ei_in_len_c    = {(EMIT_INT_W*5){1'b0}};
                ei_in_f0_c     = {(EMIT_INT_W*64){1'b0}};
                ei_in_f1_c     = {(EMIT_INT_W*64){1'b0}};
                if (!eff_pod_quiesce_c) begin
                    if (!eff_pod_fused_peer_c) begin
                        ei_in_valid_c[0 +: EMIT_W]            = cf_probe_stall_c
                                                                ? {EMIT_W{1'b0}}
                                                                : (eff_pod_fused_host_c
                                                                   ? (pod_host_fire_s0_i ? fe_emit_valid_q : {EMIT_W{1'b0}})
                                                                   : (emit_spill_busy_w  ? {EMIT_W{1'b0}}  : fe_emit_valid_q));
                        ei_in_tpl_id_c[0 +: EMIT_W*TPL_IDX_W] = fe_emit_tpl_q;
                        ei_in_pc_c[0 +: EMIT_W*64]            = fe_emit_pc_q;
                        ei_in_len_c[0 +: EMIT_W*5]            = fe_emit_len_q;
                        ei_in_f0_c[0 +: EMIT_W*64]            = fe_emit_f0_q;
                        ei_in_f1_c[0 +: EMIT_W*64]            = fe_emit_f1_q;
                    end
                    ei_in_valid_c[EMIT_W +: EMIT_W]                      = (eff_pod_fused_host_c && pod_host_fire_s1_i)
                                                                           ? pod_peer_in_valid_i : {EMIT_W{1'b0}};
                    ei_in_tpl_id_c[EMIT_W*TPL_IDX_W +: EMIT_W*TPL_IDX_W] = pod_peer_in_tpl_id_i;
                    ei_in_pc_c[EMIT_W*64 +: EMIT_W*64]                   = pod_peer_in_pc_i;
                    ei_in_len_c[EMIT_W*5 +: EMIT_W*5]                    = pod_peer_in_len_i;
                    ei_in_f0_c[EMIT_W*64 +: EMIT_W*64]                   = pod_peer_in_f0_i;
                    ei_in_f1_c[EMIT_W*64 +: EMIT_W*64]                   = pod_peer_in_f1_i;
                end
            end
        end else begin : g_ei_in_pod_peer
            // Upper lanes [EMIT_INT_W-1:EMIT_W] stay hardwired 0 so synthesis prunes
            // unused template SRAM banks and decode lanes on the peer slice!
            always_comb begin : comb_ei_in_peer
                ei_in_valid_c  = {EMIT_INT_W{1'b0}};
                ei_in_tpl_id_c = {(EMIT_INT_W*TPL_IDX_W){1'b0}};
                ei_in_pc_c     = {(EMIT_INT_W*64){1'b0}};
                ei_in_len_c    = {(EMIT_INT_W*5){1'b0}};
                ei_in_f0_c     = {(EMIT_INT_W*64){1'b0}};
                ei_in_f1_c     = {(EMIT_INT_W*64){1'b0}};
                if (!eff_pod_quiesce_c && !eff_pod_fused_peer_c) begin
                    ei_in_valid_c[0 +: EMIT_W]            = (emit_spill_busy_w || cf_probe_stall_c) ? {EMIT_W{1'b0}} : fe_emit_valid_q;
                    ei_in_tpl_id_c[0 +: EMIT_W*TPL_IDX_W] = fe_emit_tpl_q;
                    ei_in_pc_c[0 +: EMIT_W*64]            = fe_emit_pc_q;
                    ei_in_len_c[0 +: EMIT_W*5]            = fe_emit_len_q;
                    ei_in_f0_c[0 +: EMIT_W*64]            = fe_emit_f0_q;
                    ei_in_f1_c[0 +: EMIT_W*64]            = fe_emit_f1_q;
                end
            end
        end

    assign ei_out_ready_c = POD_HOOKS_EN ? (out_ready_i && !emit_spill_busy_w) : out_ready_i;

    logic emit_stack_rat_canon_w;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [EMIT_INT_W-1:0] ei_emit_is_guard_unused_w;
    logic [EMIT_INT_W-1:0] ei_emit_is_fold_csum_unused_w;
    logic                  ei_loop_busy_unused_w;
    logic                  ei_loop_v26_more_w;
    logic                  ei_loop_v26_cont_w;
    /* verilator lint_on UNUSEDSIGNAL */

    always_comb begin : comb_ei_omni_pad
        ei_in_ustate_c                  = '0;
        ei_in_vhint_c                   = '0;
        ei_in_defer_slot_c              = '0;
        ei_in_cf_desc_c                 = '0;
        ei_in_ustate_c[0 +: EMIT_W*8]   = fe_emit_ustate_q;
        ei_in_vhint_c[0 +: EMIT_W*8]    = fe_emit_vhint_q;
        ei_in_defer_slot_c[0 +: EMIT_W] = fe_emit_defer_slot_q;
        ei_in_cf_desc_c[0 +: EMIT_W*64] = fe_emit_cf_desc_c;
    end

    mosaic_chimera_emitter #(
        .EMIT_W              (EMIT_INT_W),
        .TPL_DEPTH           (TPL_DEPTH),
        .STACK_DEPTH         (STACK_DEPTH),
        .LOCAL_DEPTH         (LOCAL_DEPTH),
        .CKPT_N              (CKPT_N),
        .TPL_XOR_COMPACT     (TPL_XOR_COMPACT),
        .USE_ICS55_HARD_SRAM (USE_ICS55_HARD_SRAM),
        .COLD_SHADOW_BANK_EN (COLD_SHADOW_BANK_EN)
    ) i_emit (
        .clk_i              (clk_i),
        .rst_n_i            (rst_n_i),
        .mode_key_i         (eff_pod_quiesce_c ? 8'hFF : mode_key_i),
        .active_valid_i     (ctrl_active_valid_w),
        .chimera_entered_i  (ctrl_entered_w),
        .ztso_en_i          (!native_bypass_c && !eff_pod_quiesce_c && ctrl_ztso_en_w),
        .stack_rat_en_i     (ctrl_stack_rat_en_w),
        .linmem_guard_en_i  (ctrl_linmem_guard_en_w),
        .flush_i            (emit_flush_c || eff_pod_quiesce_c),
        .out_ready_i        (ei_out_ready_c),
        .canon_rat_en_i     (canon_rat_en_i || omni_cf_table_c),
        .xor_zero_elim_en_i (1'b1),
        .addr_mem_fuse_en_i (addr_mem_fuse_en_i),
        .cold_en_i          (cold_en_i),
        .active_bank_i      (ctrl_active_bank_w),
        .cfg_bank_i         (ctrl_cfg_bank_w),
        .cfg_stage_scrub_i  (ctrl_cfg_stage_scrub_w),
        .cfg_clear_all_i    (ctrl_cfg_clear_all_w),
        .cfg_tpl_we_i       (ctrl_emit_tpl_we_w),
        .cfg_tpl_idx_i      (cfg_idx_i[TPL_IDX_W-1:0]),
        .cfg_tpl_wdata_i    (ctrl_emit_tpl_wdata_w),
        .linmem_cfg_we_i    (linmem_cfg_we_i),
        .linmem_cfg_en_i    (linmem_cfg_en_i),
        .linmem_base_i      (linmem_base_i),
        .linmem_limit_i     (linmem_limit_i),
        .ckpt_save_i        (ckpt_save_i && !native_bypass_c && !eff_pod_quiesce_c),
        .ckpt_save_id_i     (ckpt_save_id_i),
        .arch_commit_i      (arch_commit_i && !native_bypass_c && !eff_pod_quiesce_c),
        .rollback_valid_i   ((rollback_valid_i && !native_bypass_c) || eff_pod_quiesce_c),
        .rollback_to_arch_i (eff_pod_quiesce_c ? 1'b1 : rollback_to_arch_i),
        .rollback_ckpt_id_i (rollback_ckpt_id_i),
        .in_valid_i         (ei_in_valid_c),
        .in_ready_o         (emit_in_ready_w),
        .in_tpl_id_i        (ei_in_tpl_id_c),
        .in_pc_i            (ei_in_pc_c),
        .in_len_i           (ei_in_len_c),
        .in_field0_i        (ei_in_f0_c),
        .in_field1_i        (ei_in_f1_c),
        .omni_tpl_en_i      (eff_omni_tpl_en_c),
        .vreg_win_en_i      (omni_vreg_win_c),
        .vreg_acc_en_i      (omni_vreg_acc_c),
        .vreg_base_pa_i     (vreg_base_pa_i),
        .ustate_mode_i      (omni_ustate_mode_c),
        .in_ustate_i        (ei_in_ustate_c),
        .in_vec_hint_i      (ei_in_vhint_c),
        .vec_vlen256_en_i   (omni_vec_vlen256_c),
        .in_defer_slot_i    (ei_in_defer_slot_c),
        .in_defer_br_pc_i   ({EMIT_INT_W{fe_emit_defer_br_pc_q}}),
        .sp_ext_we_i        (sp_ext_we_i),
        .sp_ext_wdata_i     (sp_ext_wdata_i),
        .cf_table_en_i      (omni_cf_table_c),
        .cf_code_base_i     (cf_code_base_q),
        .in_cf_desc0_i      (ei_in_cf_desc_c),
        .ext_rat_en_i       (ext_rat_en_i),
        .cstack_auto_en_i         (cstack_auto_mode_c),
        .cstack_auto_hold_i       (cstack_hold_c || wcf_s1_hold_c),
        .cstack_auto_func_end_i   (cstack_sp_q == '0),
        .cstack_auto_br_tgt_i     (cstack_auto_br_tgt_c),
        .cstack_auto_trap_i       (cstack_auto_trap_c),
        .cstack_auto_trap_code_i  (cstack_auto_trap_code_c),
        .cstack_auto_op_o         (cstack_auto_op_w),
        .cstack_auto_depth_o      (cstack_auto_depth_w),
        .cstack_auto_depth_ovf_o  (cstack_auto_depth_ovf_w),
        .cstack_auto_cond_o       (cstack_auto_cond_w),
        .cstack_auto_cont_pc_o    (cstack_auto_cont_pc_w),
        .cstack_auto_commit_o     (cstack_auto_commit_w),
        .cstack_auto_nocache_o    (cstack_auto_nocache_w),
        .emit_valid_o       (ei_emit_valid_w),
        .emit_class_o       (ei_emit_class_w),
        .emit_domain_o      (ei_emit_domain_w),
        .emit_rd_o          (ei_emit_rd_w),
        .emit_rs1_o         (ei_emit_rs1_w),
        .emit_rs2_o         (ei_emit_rs2_w),
        .emit_rs3_o         (ei_emit_rs3_w),
        .emit_imm_o         (ei_emit_imm_w),
        .emit_pc_o          (ei_emit_pc_w),
        .emit_op_o          (ei_emit_op_w),
        .emit_mem_size_o    (ei_emit_mem_size_w),
        .emit_use_imm_o     (ei_emit_use_imm_w),
        .emit_is_amo_o      (ei_emit_is_amo_w),
        .emit_amo_aq_o      (ei_emit_amo_aq_w),
        .emit_amo_rl_o      (ei_emit_amo_rl_w),
        .emit_ztso_o        (ei_emit_ztso_w),
        .emit_is_mmio_o     (ei_emit_is_mmio_w),
        .emit_is_linmem_o   (ei_emit_is_linmem_w),
        .emit_bounds_ok_o   (ei_emit_bounds_ok_w),
        .emit_is_ext_alu_o  (ei_emit_is_ext_alu_w),
        .emit_wr_aux6_o     (ei_emit_wr_aux6_w),
        .emit_rd_aux6_o     (ei_emit_rd_aux6_w),
        .emit_op_flag0_o    (ei_emit_op_flag0_w),
        .emit_op_flag1_o    (ei_emit_op_flag1_w),
        .emit_aux_ctrl_o    (ei_emit_aux_ctrl_w),
        .emit_macro_first_o (ei_emit_macro_first_w),
        .emit_macro_last_o  (ei_emit_macro_last_w),
        .emit_store_auth_o  (ei_emit_store_auth_w),
        .native_bypass_o    (emit_native_bypass_unused_w),
        .macro_inflight_o   (emit_macro_inflight_w),
        .macro_open_o       (emit_macro_open_w),
        .trap_valid_o       (emit_trap_valid_w),
        .trap_code_o        (emit_trap_code_w),
        .trap_pc_o          (emit_trap_pc_w),
        .trap_tval_o        (emit_trap_tval_w),
        .sp_depth_o         (sp_depth_o),
        .arch_sp_depth_o    (arch_sp_depth_o),
        .tos_reg_o          (tos_reg_o),
        .ckpt_valid_o       (ckpt_valid_o),
        .linmem_base_o      (linmem_base_o),
        .linmem_limit_o     (linmem_limit_o),
        .linmem_en_o        (linmem_en_o),
        .o_guest_op_ctr_o   (o_guest_op_ctr_o),
        .o_emit_uop_ctr_o   (o_emit_uop_ctr_o),
        .o_fold_ctr_o       (o_fold_ctr_o),
        .o_oob_trap_ctr_o   (o_oob_trap_ctr_o),
        .o_rollback_ctr_o   (o_rollback_ctr_o),
        .f_s1_valid_o       (ei_f_s1_valid_w),
        .f_s1_tpl_ok_o      (ei_f_s1_tpl_ok_w),
        .f_s1_advance_o     (emit_s1_adv_unused_w),
        .f_s1_tpl_rdata_o   (ei_f_s1_tpl_rdata_w),
        .f_s1_f0_o          (ei_f_s1_f0_w),
        .f_s1_f1_o          (ei_f_s1_f1_w),
        .f_stack_rat_o      (f_emit_stack_rat_o),
        .f_stack_dom_o      (emit_stack_dom_unused_w),
        .f_arch_rat_o       (f_emit_arch_rat_o),
        .f_arch_dom_o       (emit_arch_dom_unused_w),
        .f_ckpt_sp_o        (f_emit_ckpt_sp_o),
        .f_ckpt_rat_o       (emit_ckpt_rat_unused_w),
        .f_ckpt_dom_o       (emit_ckpt_dom_unused_w),
        .stack_rat_canonical_o (emit_stack_rat_canon_w),
        .emit_is_guard_o    (ei_emit_is_guard_unused_w),
        .emit_is_fold_csum_o(ei_emit_is_fold_csum_unused_w),
        .loop_busy_o        (ei_loop_busy_unused_w),
        .loop_v26_more_o    (ei_loop_v26_more_w),
        .loop_v26_cont_o    (ei_loop_v26_cont_w),
        .emit_guest_len_o   (ei_emit_guest_len_w),
        .emit_step_valid_o  (ei_emit_step_valid_w),
        .emit_end_pc_o      (ei_emit_end_pc_w)
    );
    /* verilator lint_off UNUSEDSIGNAL */
    logic emit_stack_rat_canon_obs_w;
    assign emit_stack_rat_canon_obs_w = emit_stack_rat_canon_w;
    /* verilator lint_on UNUSEDSIGNAL */

    assign f_emit_s1_valid_o     = ei_f_s1_valid_w[0 +: EMIT_W];
    assign f_emit_s1_tpl_ok_o    = ei_f_s1_tpl_ok_w[0 +: EMIT_W];
    assign f_emit_s1_tpl_rdata_o = ei_f_s1_tpl_rdata_w[0 +: EMIT_W*64];
    assign f_emit_s1_f0_o        = ei_f_s1_f0_w[0 +: EMIT_W*64];
    assign f_emit_s1_f1_o        = ei_f_s1_f1_w[0 +: EMIT_W*64];

    // Generic R01-compliant leading-group stack-depth delta (`sp_delta_o`):
    // sums per-lane stack net delta across leading lanes [0..EMIT_W-1] using only
    // pack-loaded generic template kinds (zero hardcoded external ISA opcodes).
    always_comb begin : comb_sp_delta_obs
        logic [SP_W-1:0] sum_v;
        logic [SP_W-1:0] d_v;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [63:0]     w_v;
        /* verilator lint_on UNUSEDSIGNAL */
        logic [3:0]      kind_v;
        logic [1:0]      pop_v;
        logic            push_v;
        logic [5:0]      nop_v;

        sum_v  = '0;
        d_v    = '0;
        w_v    = 64'd0;
        kind_v = 4'd0;
        pop_v  = 2'd0;
        push_v = 1'b0;
        nop_v  = 6'd0;

        for (int unsigned i = 0; i < EMIT_W; i = i + 1) begin
            w_v    = ei_f_s1_tpl_rdata_w[i*64 +: 64];
            kind_v = w_v[3:0];
            pop_v  = w_v[7:6];
            push_v = w_v[8];
            nop_v  = w_v[21:16];
            d_v    = '0;
            if (!native_bypass_c && !eff_pod_quiesce_c && ctrl_stack_rat_en_w &&
                ei_f_s1_valid_w[i] && ei_f_s1_tpl_ok_w[i]) begin
                case (kind_v)
                    4'd1, 4'd4: d_v = SP_W'(1);                // TPL_PUSH_LOCAL / TPL_PUSH_IMM
                    4'd2:       d_v = SP_W'(0) - SP_W'(1);     // TPL_POP_LOCAL
                    4'd3:       d_v = SP_W'(0);                // TPL_TEE_LOCAL
                    4'd5: begin                                // TPL_STACK_OP
                        case (nop_v)
                            6'd0:    d_v = SP_W'(0) - SP_W'(1); // STK_DROP
                            6'd1:    d_v = SP_W'(1);            // STK_DUP
                            6'd3:    d_v = SP_W'(0) - SP_W'(2); // STK_SELECT
                            default: d_v = SP_W'(0);
                        endcase
                    end
                    4'd0, 4'd14, 4'd15: d_v = SP_W'(0);        // NOP / REG_DIRECT / TRAP
                    default: begin
                        case ({push_v, pop_v})
                            3'b0_00: d_v = SP_W'(0);
                            3'b0_01: d_v = SP_W'(0) - SP_W'(1);
                            3'b0_10: d_v = SP_W'(0) - SP_W'(2);
                            3'b0_11: d_v = SP_W'(0) - SP_W'(3);
                            3'b1_00: d_v = SP_W'(1);
                            3'b1_01: d_v = SP_W'(0);
                            3'b1_10: d_v = SP_W'(0) - SP_W'(1);
                            default: d_v = SP_W'(0) - SP_W'(2);
                        endcase
                    end
                endcase
            end
            sum_v = sum_v + d_v;
        end
        sp_delta_o = sum_v;
    end

    // Emit output adapter:
    //   * POD_HOOKS_EN == 1'b0: 100% direct zero-gate pass-through (identical to standalone v2 FE).
    //   * POD_HOOKS_EN == 1'b1: 0-cycle pass-through for all normal 1..act_w cycles, plus a compact
    //     2-entry overflow drain register for rare multi-uop AtomicMacro expansions (e.g. 3-uop
    //     Zicond select / 2-uop CoW save) when operating in narrow 1W/2W slice or 1+1 fused mode.
    if (!POD_HOOKS_EN) begin : g_emit_standalone
            assign emit_spill_busy_w  = 1'b0;
            assign emit_valid_w       = ei_emit_valid_w[0 +: EMIT_W];
            assign emit_class_o       = ei_emit_class_w[0 +: EMIT_W*3];
            assign emit_domain_o      = ei_emit_domain_w[0 +: EMIT_W*2];
            assign emit_rd_o          = ei_emit_rd_w[0 +: EMIT_W*6];
            assign emit_rs1_o         = ei_emit_rs1_w[0 +: EMIT_W*6];
            assign emit_rs2_o         = ei_emit_rs2_w[0 +: EMIT_W*6];
            assign emit_rs3_o         = ei_emit_rs3_w[0 +: EMIT_W*6];
            assign emit_imm_o         = ei_emit_imm_w[0 +: EMIT_W*64];
            assign emit_pc_o          = ei_emit_pc_w[0 +: EMIT_W*64];
            assign emit_op_o          = ei_emit_op_w[0 +: EMIT_W*6];
            assign emit_mem_size_o    = ei_emit_mem_size_w[0 +: EMIT_W*3];
            assign emit_use_imm_o     = ei_emit_use_imm_w[0 +: EMIT_W];
            assign emit_is_amo_o      = ei_emit_is_amo_w[0 +: EMIT_W];
            assign emit_amo_aq_o      = ei_emit_amo_aq_w[0 +: EMIT_W];
            assign emit_amo_rl_o      = ei_emit_amo_rl_w[0 +: EMIT_W];
            assign emit_ztso_o        = ei_emit_ztso_w[0 +: EMIT_W];
            assign emit_is_mmio_o     = ei_emit_is_mmio_w[0 +: EMIT_W];
            assign emit_is_linmem_o   = ei_emit_is_linmem_w[0 +: EMIT_W];
            assign emit_bounds_ok_o   = ei_emit_bounds_ok_w[0 +: EMIT_W];
            assign emit_is_ext_alu_o  = ei_emit_is_ext_alu_w[0 +: EMIT_W];
            assign emit_wr_aux6_o     = ei_emit_wr_aux6_w[0 +: EMIT_W];
            assign emit_rd_aux6_o     = ei_emit_rd_aux6_w[0 +: EMIT_W];
            assign emit_op_flag0_o    = ei_emit_op_flag0_w[0 +: EMIT_W];
            assign emit_op_flag1_o    = ei_emit_op_flag1_w[0 +: EMIT_W];
            assign emit_aux_ctrl_o    = ei_emit_aux_ctrl_w[0 +: EMIT_W*3];
            assign emit_macro_first_o = ei_emit_macro_first_w[0 +: EMIT_W];
            assign emit_macro_last_o  = ei_emit_macro_last_w[0 +: EMIT_W];
            assign emit_store_auth_o  = ei_emit_store_auth_w[0 +: EMIT_W];

            assign pod_hi_emit_valid_o       = {EMIT_W{1'b0}};
            assign pod_hi_emit_class_o       = {(EMIT_W*3){1'b0}};
            assign pod_hi_emit_domain_o      = {(EMIT_W*2){1'b0}};
            assign pod_hi_emit_rd_o          = {(EMIT_W*6){1'b0}};
            assign pod_hi_emit_rs1_o         = {(EMIT_W*6){1'b0}};
            assign pod_hi_emit_rs2_o         = {(EMIT_W*6){1'b0}};
            assign pod_hi_emit_rs3_o         = {(EMIT_W*6){1'b0}};
            assign pod_hi_emit_imm_o         = EXT_STREAM_STATUS_EN
                                               ? {{((EMIT_W-1)*64){1'b0}}, 1'b0, ei_loop_v26_cont_w, ei_loop_v26_more_w, s1_chain_cont_q, s1_chain_more_q, (s1_no_cache_q || cstack_auto_nocache_w || ei_loop_busy_unused_w), emit_stack_rat_canon_w, parse_defer_slot_w,
                                                  eff_omni_cfg_c, s1_ustate_ext_q, s1_ustate_ent_q, parse_ustate_w}
                                               : {(EMIT_W*64){1'b0}};
            assign pod_hi_emit_pc_o          = EXT_STREAM_STATUS_EN
                                               ? {{((EMIT_W-1)*64){1'b0}}, fe_in_prog_pc_c}
                                               : {(EMIT_W*64){1'b0}};
            assign pod_hi_emit_op_o          = EXT_STREAM_STATUS_EN
                                               ? {{(EMIT_W*2){1'b0}}, ei_emit_guest_len_w[0 +: EMIT_W*4]}
                                               : {(EMIT_W*6){1'b0}};
            assign pod_hi_emit_mem_size_o    = {(EMIT_W*3){1'b0}};
            assign pod_hi_emit_use_imm_o     = {EMIT_W{1'b0}};
            assign pod_hi_emit_is_amo_o      = {EMIT_W{1'b0}};
            assign pod_hi_emit_amo_aq_o      = {EMIT_W{1'b0}};
            assign pod_hi_emit_amo_rl_o      = {EMIT_W{1'b0}};
            assign pod_hi_emit_ztso_o        = EXT_STREAM_STATUS_EN
                                               ? {{(EMIT_W-1){1'b0}}, (fe_emit_no_cache_q || fe_emit_has_wcf_seq_c)}
                                               : {EMIT_W{1'b0}};
            assign pod_hi_emit_is_mmio_o     = EXT_STREAM_STATUS_EN
                                               ? {{(EMIT_W-1){1'b0}}, fe_emit_drain_busy_c}
                                               : {EMIT_W{1'b0}};
            assign pod_hi_emit_is_linmem_o   = EXT_STREAM_STATUS_EN
                                               ? EMIT_W'(ei_emit_step_valid_w)
                                               : {EMIT_W{1'b0}};
            assign pod_hi_emit_bounds_ok_o   = {EMIT_W{1'b0}};
            assign pod_hi_emit_is_ext_alu_o  = {EMIT_W{1'b0}};
            assign pod_hi_emit_wr_aux6_o     = {EMIT_W{1'b0}};
            assign pod_hi_emit_rd_aux6_o     = {EMIT_W{1'b0}};
            assign pod_hi_emit_op_flag0_o    = EXT_STREAM_STATUS_EN
                                               ? {{(EMIT_W-1){1'b0}}, fe_need_more_bytes_c}
                                               : {EMIT_W{1'b0}};
            assign pod_hi_emit_op_flag1_o    = EXT_STREAM_STATUS_EN
                                               ? {{(EMIT_W-1){1'b0}}, fe_in_prog_valid_c}
                                               : {EMIT_W{1'b0}};
            assign pod_hi_emit_aux_ctrl_o    = {(EMIT_W*3){1'b0}};
            assign pod_hi_emit_macro_first_o = {EMIT_W{1'b0}};
            assign pod_hi_emit_macro_last_o  = {EMIT_W{1'b0}};
            assign pod_hi_emit_store_auth_o  = {EMIT_W{1'b0}};
        end else begin : g_emit_pod
            // Pack each internal lane into a 185-bit flat vector for compact 2-entry spill.
            localparam int unsigned UOP_PACK_W = 185;
            localparam int unsigned OUT_SLOTS  = (POD_HOST_EN && (EMIT_INT_W >= (2 * EMIT_W)))
                                                 ? (2 * EMIT_W)
                                                 : EMIT_W;

            logic [EMIT_INT_W*UOP_PACK_W-1:0]      ei_pack_c;
            logic [1:0]                            espill_cnt_q;
            // Unreset payload regs guarded strictly by resettable espill_cnt_q
            // (slang-tidy [RegisterHasNoReset] clean).
            logic [UOP_PACK_W-1:0]                 espill_uop0_q;
            logic [UOP_PACK_W-1:0]                 espill_uop1_q;

            logic                                  espill_clear_c;
            logic                                  espill_use_wide_c;
            logic                                  espill_cap_en_c;
            logic                                  ovf0_v_c;
            logic                                  ovf1_v_c;
            logic [UOP_PACK_W-1:0]                 ovf0_u_c;
            logic [UOP_PACK_W-1:0]                 ovf1_u_c;

            logic [OUT_SLOTS-1:0]                  out_v_c;
            logic [OUT_SLOTS*UOP_PACK_W-1:0]       out_u_c;

            for (genvar g = 0; g < EMIT_INT_W; g++) begin : g_pack_ei
                assign ei_pack_c[g*UOP_PACK_W +: UOP_PACK_W] = {
                    ei_emit_store_auth_w[g],
                    ei_emit_macro_last_w[g],
                    ei_emit_macro_first_w[g],
                    ei_emit_op_flag1_w[g],
                    ei_emit_op_flag0_w[g],
                    ei_emit_rd_aux6_w[g],
                    ei_emit_wr_aux6_w[g],
                    ei_emit_is_ext_alu_w[g],
                    ei_emit_bounds_ok_w[g],
                    ei_emit_is_linmem_w[g],
                    ei_emit_is_mmio_w[g],
                    ei_emit_ztso_w[g],
                    ei_emit_amo_rl_w[g],
                    ei_emit_amo_aq_w[g],
                    ei_emit_is_amo_w[g],
                    ei_emit_use_imm_w[g],
                    ei_emit_aux_ctrl_w[g*3 +: 3],
                    ei_emit_mem_size_w[g*3 +: 3],
                    ei_emit_op_w[g*6 +: 6],
                    ei_emit_pc_w[g*64 +: 64],
                    ei_emit_imm_w[g*64 +: 64],
                    ei_emit_rs3_w[g*6 +: 6],
                    ei_emit_rs2_w[g*6 +: 6],
                    ei_emit_rs1_w[g*6 +: 6],
                    ei_emit_rd_w[g*6 +: 6],
                    ei_emit_domain_w[g*2 +: 2],
                    ei_emit_class_w[g*3 +: 3]
                };
            end

            assign emit_spill_busy_w = (espill_cnt_q != 2'd0);
            assign espill_clear_c    = native_bypass_c || eff_pod_quiesce_c || flush_i ||
                                       rollback_valid_i || ctrl_cfg_clear_all_w ||
                                       cstack_trap_c || fe_fault_valid_q || emit_trap_valid_w;
            assign espill_use_wide_c = POD_HOST_EN && eff_pod_fused_host_c && (EMIT_INT_W >= (2 * EMIT_W));

            // Select overflow lanes beyond active width (1W -> lanes 1..2; 2W -> lanes 2..3; 4W -> none)
            if ((EMIT_W == 1) && (EMIT_INT_W >= 4)) begin : g_ovf_w1_i4
                assign ovf0_v_c = espill_use_wide_c ? ei_emit_valid_w[2] : ei_emit_valid_w[1];
                assign ovf0_u_c = espill_use_wide_c ? ei_pack_c[2*UOP_PACK_W +: UOP_PACK_W]
                                                    : ei_pack_c[1*UOP_PACK_W +: UOP_PACK_W];
                assign ovf1_v_c = espill_use_wide_c ? ei_emit_valid_w[3] : ei_emit_valid_w[2];
                assign ovf1_u_c = espill_use_wide_c ? ei_pack_c[3*UOP_PACK_W +: UOP_PACK_W]
                                                    : ei_pack_c[2*UOP_PACK_W +: UOP_PACK_W];
            end else if ((EMIT_W == 1) && (EMIT_INT_W == 3)) begin : g_ovf_w1_i3
                assign ovf0_v_c = ei_emit_valid_w[1];
                assign ovf0_u_c = ei_pack_c[1*UOP_PACK_W +: UOP_PACK_W];
                assign ovf1_v_c = ei_emit_valid_w[2];
                assign ovf1_u_c = ei_pack_c[2*UOP_PACK_W +: UOP_PACK_W];
            end else if ((EMIT_W == 2) && (EMIT_INT_W >= 4)) begin : g_ovf_w2_i4
                assign ovf0_v_c = espill_use_wide_c ? 1'b0               : ei_emit_valid_w[2];
                assign ovf0_u_c = espill_use_wide_c ? {UOP_PACK_W{1'b0}} : ei_pack_c[2*UOP_PACK_W +: UOP_PACK_W];
                assign ovf1_v_c = espill_use_wide_c ? 1'b0               : ei_emit_valid_w[3];
                assign ovf1_u_c = espill_use_wide_c ? {UOP_PACK_W{1'b0}} : ei_pack_c[3*UOP_PACK_W +: UOP_PACK_W];
            end else begin : g_ovf_none
                assign ovf0_v_c = 1'b0;
                assign ovf0_u_c = {UOP_PACK_W{1'b0}};
                assign ovf1_v_c = 1'b0;
                assign ovf1_u_c = {UOP_PACK_W{1'b0}};
            end

            assign espill_cap_en_c = !espill_clear_c && out_ready_i && !emit_spill_busy_w && ovf0_v_c;

            always_ff @(posedge clk_i) begin : ff_espill_ctrl
                if (!rst_n_i) begin
                    espill_cnt_q <= 2'd0;
                end else if (cold_en_i) begin
                    if (espill_clear_c) begin
                        espill_cnt_q <= 2'd0;
                    end else if (emit_spill_busy_w) begin
                        if (out_ready_i) begin
                            if ((EMIT_W == 1) && !espill_use_wide_c) begin
                                espill_cnt_q <= espill_cnt_q - 2'd1;
                            end else begin
                                // Active width >= 2 drains 1..2 spilled uops in 1 cycle
                                espill_cnt_q <= 2'd0;
                            end
                        end
                    end else if (espill_cap_en_c) begin
                        espill_cnt_q <= ovf1_v_c ? 2'd2 : 2'd1;
                    end
                end
            end

            always_ff @(posedge clk_i) begin : ff_espill_payload
                if (cold_en_i && emit_spill_busy_w && out_ready_i && (EMIT_W == 1) && !espill_use_wide_c) begin
                    espill_uop0_q <= espill_uop1_q;
                end else if (cold_en_i && espill_cap_en_c) begin
                    espill_uop0_q <= ovf0_u_c;
                    espill_uop1_q <= ovf1_u_c;
                end
            end

            // Per-slot output mux: 0-cycle direct pass-through when espill_cnt_q == 0!
            for (genvar k = 0; k < OUT_SLOTS; k++) begin : g_pod_emit_out
                if (k == 0) begin : g_slot0
                    assign out_v_c[0] = espill_clear_c ? 1'b0
                                        : (emit_spill_busy_w ? 1'b1 : ei_emit_valid_w[0]);
                    assign out_u_c[0 +: UOP_PACK_W] = espill_clear_c ? {UOP_PACK_W{1'b0}}
                                        : (emit_spill_busy_w ? espill_uop0_q : ei_pack_c[0 +: UOP_PACK_W]);
                end else if (k == 1) begin : g_slot1
                    logic slot1_en_c;
                    assign slot1_en_c = (EMIT_W >= 2) || espill_use_wide_c;
                    assign out_v_c[1] = (espill_clear_c || !slot1_en_c) ? 1'b0
                                        : (emit_spill_busy_w ? (espill_cnt_q == 2'd2) : ei_emit_valid_w[1]);
                    assign out_u_c[UOP_PACK_W +: UOP_PACK_W] = (espill_clear_c || !slot1_en_c) ? {UOP_PACK_W{1'b0}}
                                        : (emit_spill_busy_w ? espill_uop1_q : ei_pack_c[UOP_PACK_W +: UOP_PACK_W]);
                end else begin : g_slot_hi
                    assign out_v_c[k] = (espill_clear_c || emit_spill_busy_w || !espill_use_wide_c)
                                        ? 1'b0 : ei_emit_valid_w[k];
                    assign out_u_c[k*UOP_PACK_W +: UOP_PACK_W] =
                                        (espill_clear_c || emit_spill_busy_w || !espill_use_wide_c)
                                        ? {UOP_PACK_W{1'b0}} : ei_pack_c[k*UOP_PACK_W +: UOP_PACK_W];
                end
            end

            for (genvar k = 0; k < EMIT_W; k++) begin : g_unpack_lo
                logic [UOP_PACK_W-1:0] u_lo_c;
                assign u_lo_c                   = out_u_c[k*UOP_PACK_W +: UOP_PACK_W];
                assign emit_valid_w[k]          = out_v_c[k];
                assign emit_class_o[k*3 +: 3]   = u_lo_c[2:0];
                assign emit_domain_o[k*2 +: 2]  = u_lo_c[4:3];
                assign emit_rd_o[k*6 +: 6]      = u_lo_c[10:5];
                assign emit_rs1_o[k*6 +: 6]     = u_lo_c[16:11];
                assign emit_rs2_o[k*6 +: 6]     = u_lo_c[22:17];
                assign emit_rs3_o[k*6 +: 6]     = u_lo_c[28:23];
                assign emit_imm_o[k*64 +: 64]   = u_lo_c[92:29];
                assign emit_pc_o[k*64 +: 64]    = u_lo_c[156:93];
                assign emit_op_o[k*6 +: 6]      = u_lo_c[162:157];
                assign emit_mem_size_o[k*3 +: 3]= u_lo_c[165:163];
                assign emit_aux_ctrl_o[k*3 +: 3]= u_lo_c[168:166];
                assign emit_use_imm_o[k]        = u_lo_c[169];
                assign emit_is_amo_o[k]         = u_lo_c[170];
                assign emit_amo_aq_o[k]         = u_lo_c[171];
                assign emit_amo_rl_o[k]         = u_lo_c[172];
                assign emit_ztso_o[k]           = u_lo_c[173];
                assign emit_is_mmio_o[k]        = u_lo_c[174];
                assign emit_is_linmem_o[k]      = u_lo_c[175];
                assign emit_bounds_ok_o[k]      = u_lo_c[176];
                assign emit_is_ext_alu_o[k]     = u_lo_c[177];
                assign emit_wr_aux6_o[k]        = u_lo_c[178];
                assign emit_rd_aux6_o[k]        = u_lo_c[179];
                assign emit_op_flag0_o[k]       = u_lo_c[180];
                assign emit_op_flag1_o[k]       = u_lo_c[181];
                assign emit_macro_first_o[k]    = u_lo_c[182];
                assign emit_macro_last_o[k]     = u_lo_c[183];
                assign emit_store_auth_o[k]     = u_lo_c[184];
            end

            if (POD_HOST_EN && (OUT_SLOTS >= (2 * EMIT_W))) begin : g_unpack_hi
                for (genvar k = 0; k < EMIT_W; k++) begin : g_hi_lane
                    logic [UOP_PACK_W-1:0] u_hi_c;
                    assign u_hi_c                          = out_u_c[(EMIT_W + k)*UOP_PACK_W +: UOP_PACK_W];
                    assign pod_hi_emit_valid_o[k]          = out_v_c[EMIT_W + k];
                    assign pod_hi_emit_class_o[k*3 +: 3]   = u_hi_c[2:0];
                    assign pod_hi_emit_domain_o[k*2 +: 2]  = u_hi_c[4:3];
                    assign pod_hi_emit_rd_o[k*6 +: 6]      = u_hi_c[10:5];
                    assign pod_hi_emit_rs1_o[k*6 +: 6]     = u_hi_c[16:11];
                    assign pod_hi_emit_rs2_o[k*6 +: 6]     = u_hi_c[22:17];
                    assign pod_hi_emit_rs3_o[k*6 +: 6]     = u_hi_c[28:23];
                    assign pod_hi_emit_imm_o[k*64 +: 64]   = u_hi_c[92:29];
                    assign pod_hi_emit_pc_o[k*64 +: 64]    = u_hi_c[156:93];
                    assign pod_hi_emit_op_o[k*6 +: 6]      = u_hi_c[162:157];
                    assign pod_hi_emit_mem_size_o[k*3 +: 3]= u_hi_c[165:163];
                    assign pod_hi_emit_aux_ctrl_o[k*3 +: 3]= u_hi_c[168:166];
                    assign pod_hi_emit_use_imm_o[k]        = u_hi_c[169];
                    assign pod_hi_emit_is_amo_o[k]         = u_hi_c[170];
                    assign pod_hi_emit_amo_aq_o[k]         = u_hi_c[171];
                    assign pod_hi_emit_amo_rl_o[k]         = u_hi_c[172];
                    assign pod_hi_emit_ztso_o[k]           = u_hi_c[173];
                    assign pod_hi_emit_is_mmio_o[k]        = u_hi_c[174];
                    assign pod_hi_emit_is_linmem_o[k]      = u_hi_c[175];
                    assign pod_hi_emit_bounds_ok_o[k]      = u_hi_c[176];
                    assign pod_hi_emit_is_ext_alu_o[k]     = u_hi_c[177];
                    assign pod_hi_emit_wr_aux6_o[k]        = u_hi_c[178];
                    assign pod_hi_emit_rd_aux6_o[k]        = u_hi_c[179];
                    assign pod_hi_emit_op_flag0_o[k]       = u_hi_c[180];
                    assign pod_hi_emit_op_flag1_o[k]       = u_hi_c[181];
                    assign pod_hi_emit_macro_first_o[k]    = u_hi_c[182];
                    assign pod_hi_emit_macro_last_o[k]     = u_hi_c[183];
                    assign pod_hi_emit_store_auth_o[k]     = u_hi_c[184];
                end
            end else begin : g_unpack_hi_zero
                assign pod_hi_emit_valid_o       = {EMIT_W{1'b0}};
                assign pod_hi_emit_class_o       = {(EMIT_W*3){1'b0}};
                assign pod_hi_emit_domain_o      = {(EMIT_W*2){1'b0}};
                assign pod_hi_emit_rd_o          = {(EMIT_W*6){1'b0}};
                assign pod_hi_emit_rs1_o         = {(EMIT_W*6){1'b0}};
                assign pod_hi_emit_rs2_o         = {(EMIT_W*6){1'b0}};
                assign pod_hi_emit_rs3_o         = {(EMIT_W*6){1'b0}};
                assign pod_hi_emit_imm_o         = EXT_STREAM_STATUS_EN
                                               ? {{((EMIT_W-1)*64){1'b0}}, 1'b0, ei_loop_v26_cont_w, ei_loop_v26_more_w, s1_chain_cont_q, s1_chain_more_q, (s1_no_cache_q || cstack_auto_nocache_w || ei_loop_busy_unused_w), emit_stack_rat_canon_w, parse_defer_slot_w,
                                                  eff_omni_cfg_c, s1_ustate_ext_q, s1_ustate_ent_q, parse_ustate_w}
                                               : {(EMIT_W*64){1'b0}};
                assign pod_hi_emit_pc_o          = {(EMIT_W*64){1'b0}};
                assign pod_hi_emit_op_o          = EXT_STREAM_STATUS_EN
                                                   ? {{(EMIT_W*2){1'b0}}, ei_emit_guest_len_w[0 +: EMIT_W*4]}
                                                   : {(EMIT_W*6){1'b0}};
                assign pod_hi_emit_mem_size_o    = {(EMIT_W*3){1'b0}};
                assign pod_hi_emit_use_imm_o     = {EMIT_W{1'b0}};
                assign pod_hi_emit_is_amo_o      = {EMIT_W{1'b0}};
                assign pod_hi_emit_amo_aq_o      = {EMIT_W{1'b0}};
                assign pod_hi_emit_amo_rl_o      = {EMIT_W{1'b0}};
                assign pod_hi_emit_ztso_o        = {EMIT_W{1'b0}};
                assign pod_hi_emit_is_mmio_o     = {EMIT_W{1'b0}};
                assign pod_hi_emit_is_linmem_o   = {EMIT_W{1'b0}};
                assign pod_hi_emit_bounds_ok_o   = {EMIT_W{1'b0}};
                assign pod_hi_emit_is_ext_alu_o  = {EMIT_W{1'b0}};
                assign pod_hi_emit_wr_aux6_o     = {EMIT_W{1'b0}};
                assign pod_hi_emit_rd_aux6_o     = {EMIT_W{1'b0}};
                assign pod_hi_emit_op_flag0_o    = {EMIT_W{1'b0}};
                assign pod_hi_emit_op_flag1_o    = {EMIT_W{1'b0}};
                assign pod_hi_emit_aux_ctrl_o    = {(EMIT_W*3){1'b0}};
                assign pod_hi_emit_macro_first_o = {EMIT_W{1'b0}};
                assign pod_hi_emit_macro_last_o  = {EMIT_W{1'b0}};
                assign pod_hi_emit_store_auth_o  = {EMIT_W{1'b0}};
            end
        end

    // -------------------------------------------------------------------------
    // 7. Top-Level Status, Trap Arbitration & Telemetry Assignments
    // -------------------------------------------------------------------------
    assign fe_macro_inflight_c = !native_bypass_c &&
                                 (emit_macro_inflight_w || emit_spill_busy_w ||
                                  (|fe_emit_valid_q) || (fe_state_q != FE_IDLE) ||
                                  ext_chunk_active_q || need_more_q ||
                                  (bbuf_cnt_q != 3'd0) || (bbuf_chain_rem_q != 2'd0) || spill_valid_q ||
                                  parse_vm_run_unused_w || parse_chunk_active_w || fe_fault_valid_q);

    logic defer_pair_open_c;
    assign defer_pair_open_c    = bbuf_wait_defer_c ||
                                  (spill_valid_q && (EMIT_W >= 2) && (omni_ustate_mode_c == 2'd2) &&
                                   !spill_ustate_ent_q[0] && spill_ustate_ext_q[0]);
    assign fe_need_more_bytes_c = fe_active_c && !fe_clear_pipe_c &&
                                  (need_more_q || parse_need_more_w);
    assign fe_in_prog_valid_c   = !native_bypass_c &&
                                  (ext_chunk_active_q || (fe_state_q == FE_PARSE_WAIT) ||
                                   need_more_q || defer_pair_open_c);
    assign fe_in_prog_pc_c      = (ext_chunk_active_q || (fe_state_q == FE_PARSE_WAIT))
                                  ? pend_pc_q
                                  : (need_more_q ? wait_pc_q
                                     : (bbuf_wait_defer_c ? bbuf_base_pc_q
                                        : (defer_pair_open_c ? spill_pc_q : fetch_pc_i)));
    assign fe_emit_drain_busy_c = !native_bypass_c &&
                                  ((bbuf_cnt_q != 3'd0) || (bbuf_chain_rem_q != 2'd0) || spill_valid_q ||
                                   (|fe_emit_valid_q) || emit_macro_inflight_w ||
                                   emit_spill_busy_w);

    assign cfg_ready_o            = ctrl_cfg_ready_w;
    assign cfg_reject_o           = ctrl_cfg_reject_w || ext_cfg_reject_q;

    assign fetch_ready_o          = cold_en_i && !eff_pod_quiesce_c &&
                                    (warm_fire_c || parse_req_valid_c || parse_chunk_ack_c);
    assign fetch_consumed_valid_o = cold_en_i && !eff_pod_quiesce_c && !flush_i && !rollback_valid_i &&
                                    (warm_fire_c ||
                                     ((fe_state_q == FE_PARSE_WAIT) &&
                                      (parse_accept_w || parse_chunk_req_w)));
    assign fetch_consumed_bytes_o = warm_fire_c
                                    ? cbc_insn_len_w
                                    : (((fe_state_q == FE_PARSE_WAIT) && parse_chunk_req_w)
                                       ? parse_chunk_bytes_w
                                       : (((fe_state_q == FE_PARSE_WAIT) && parse_accept_w)
                                          ? parse_insn_len_w : 5'd0));
    assign fetch_consumed_ops_o   = warm_fire_c
                                    ? (cbc_tpl_id_w[2] ? ({1'b0, cbc_tpl_id_w[1:0]} + 3'd1) : 3'd1)
                                    : (((fe_state_q == FE_PARSE_WAIT) && parse_accept_w)
                                       ? 3'd1 : 3'd0);
    assign fetch_duc_hit_o        = warm_fire_c;

    assign emit_valid_o           = (native_bypass_c || eff_pod_quiesce_c || flush_i || rollback_valid_i)
                                    ? {EMIT_W{1'b0}} : emit_valid_w;

    assign cstack_br_valid_o      = cstack_br_valid_c;
    assign cstack_br_target_o     = cstack_br_target_c;
    assign cstack_br_saved_sp_o   = cstack_br_saved_sp_c;
    assign cstack_br_kind_o       = cstack_br_kind_c;
    assign cstack_br_arity_o      = cstack_br_arity_c;
    assign cstack_sp_o            = cstack_sp_q;
    assign cstack_arch_sp_o       = cstack_arch_sp_q;
    assign cstack_ckpt_valid_o    = cstack_ckpt_valid_q;
    assign cstack_trap_o          = cstack_trap_c;
    assign cstack_trap_code_o     = cstack_trap_code_c;

    assign pack_state_o           = ctrl_pack_state_w;
    assign staged_state_o         = ctrl_staged_state_w;
    assign active_valid_o         = ctrl_active_valid_w;
    assign active_pack_hash_o     = ctrl_active_hash_w;
    assign decode_epoch_o         = ctrl_decode_epoch_w;
    assign chimera_entered_o      = ctrl_entered_w;
    assign freeze_admission_o     = ctrl_freeze_w;
    assign pack_req_ztso_o        = ctrl_pack_req_ztso_w;
    assign ztso_en_o              = !native_bypass_c && !eff_pod_quiesce_c && ctrl_ztso_en_w;
    assign macro_inflight_o       = fe_macro_inflight_c;
    assign macro_open_o           = !native_bypass_c && !eff_pod_quiesce_c && emit_macro_open_w;

    assign oob_trap_o             = !native_bypass_c && !eff_pod_quiesce_c &&
                                    !flush_i && !rollback_valid_i && emit_trap_valid_w &&
                                    (emit_trap_code_w == FAULT_LINMEM_OOB);

    always_comb begin : comb_trap_arb
        trap_valid_o = 1'b0;
        trap_code_o  = FAULT_NONE;
        trap_pc_o    = 64'd0;
        trap_tval_o  = 64'd0;

        if (!native_bypass_c && !eff_pod_quiesce_c && !flush_i && !rollback_valid_i) begin
            if (emit_trap_valid_w) begin
                trap_valid_o = 1'b1;
                trap_code_o  = emit_trap_code_w;
                trap_pc_o    = emit_trap_pc_w;
                trap_tval_o  = emit_trap_tval_w;
            end else if (cstack_trap_c) begin
                trap_valid_o = 1'b1;
                trap_code_o  = cstack_trap_code_c;
                trap_pc_o    = fetch_pc_i;
                trap_tval_o  = {{(64-CSTACK_SP_W){1'b0}}, cstack_sp_q};
            end else if (fe_fault_valid_q && !fe_emit_drain_busy_c) begin
                trap_valid_o = 1'b1;
                trap_code_o  = fe_fault_code_q;
                trap_pc_o    = fe_fault_pc_q;
                trap_tval_o  = 64'd0;
            end
        end
    end

    assign pod_dec_valid_o          = cf_probe_stall_c ? {EMIT_W{1'b0}} : fe_emit_valid_q;
    assign pod_dec_tpl_id_o         = fe_emit_tpl_q;
    assign pod_dec_pc_o             = fe_emit_pc_q;
    assign pod_dec_len_o            = fe_emit_len_q;
    assign pod_dec_f0_o             = fe_emit_f0_q;
    always_comb begin : comb_pod_dec_f1
        if (EXT_STREAM_STATUS_EN) begin
            pod_dec_f1_o            = '0;
            pod_dec_f1_o[0 +: 64]   = ei_emit_end_pc_w;
        end else begin
            pod_dec_f1_o            = fe_emit_f1_q;
        end
    end
    assign pod_pre_emit_busy_o      = (fe_state_q != FE_IDLE) || (bbuf_cnt_q != 3'd0) ||
                                      (bbuf_chain_rem_q != 2'd0) || spill_valid_q || parse_vm_run_unused_w ||
                                      parse_chunk_active_w || fe_fault_valid_q || cstack_br_hold_q ||
                                      cf_probe_stall_c;
    assign pod_emit_in_ready_o      = emit_in_ready_w && !emit_spill_busy_w && !eff_pod_quiesce_c;

    assign o_cstack_push_ctr_o      = cstack_push_ctr_q;
    assign o_cstack_pop_ctr_o       = cstack_pop_ctr_q;
    assign o_cstack_rb_ctr_o        = cstack_rb_ctr_q;
    assign o_superblock_ctr_o       = superblock_ctr_q;
    assign f_cstack_ckpt_sp_o       = cstack_ckpt_sp_q;
    assign f_ctrl_cfg_clear_all_o   = ctrl_cfg_clear_all_w;
    assign f_ctrl_linmem_guard_en_o = ctrl_linmem_guard_en_w;
    assign f_fe_fault_valid_o       = fe_fault_valid_q;

    assign active_bank_o            = ctrl_active_bank_w;
    assign m2_wbq_busy_o            = parse_m2_wbq_busy_w;
    assign uoc_inv_all_o            = ctrl_uoc_inv_all_w;
    assign uoc_bank_scrub_v_o       = ctrl_uoc_bank_scrub_v_w;
    assign uoc_bank_scrub_id_o      = ctrl_uoc_bank_scrub_id_w;
    assign uoc_switch_bank_v_o      = ctrl_uoc_switch_bank_v_w;

endmodule : mosaic_chimera_v2_fe

`default_nettype wire
