// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV — Project Chimera v2.5 Post-Fold Native Superblock Micro-Op Cache
// (`mosaic_chimera_uop_cache.sv`, "Chimera-DuC v2.5")
// ============================================================================
// Strictly R01- & I09-Compliant ISA-Agnostic Hardware Acceleration Engine:
//   * ZERO hardcoded external ISA opcodes anywhere in RTL (R01). Works
//     identically for WebAssembly (stack-based), register-direct RISC/CISC
//     DBT guest ISAs, packet filters, and QEMU-TCG DBT hot superblocks.
//   * NEVER stores physical PRF tags, ROB tags, or SpecEpoch (I09): stores
//     strictly symbolic/architectural register IDs (x0..x47) and relative
//     guest offsets.
//   * Peek-8 -> Emit-4 Post-Fold Superblock Caching:
//     - Accumulates up to MAX_GOPS (8) guest instructions across cold-miss
//       translation into ONE 4-native-uop superblock line, so zero-uop folded
//       ops (Stack-RAT folds, imm-folds, structural labels, fused cmp+br)
//       consume ZERO dispatch slots on every warm hit!
//     - On warm hit: streams up to 4 full native RVA23 uops/cycle (II=1),
//       bypassing ParseVM and Stack-RAT combinational paths completely.
//   * Live 66-bit Wrap-Safe Linear-Memory Bounds Guard (I08):
//     - NEVER caches stale `bounds_ok`; re-evaluates dynamic bounds against
//       live `{linmem_en_i, linmem_base_i, linmem_limit_i}` on every hit so
//       `memory.grow` or sandbox shrinking takes effect immediately!
//   * KVM/Hypervisor `VMID` + `ASID` + `pack_hash` + `decode_epoch` + `code_gen`
//     Context Isolation & 1-Cycle Flash-Invalidate (`fence_i_i` / `coh_inv`).
//   * Hardware 4-Window Call-Frame Stack (`FRAME_WIN=4`, `CALL_DEPTH=32`):
//     - Provides 1-cycle zero-trampoline call/return frame tracking for stack
//       & register-window guests, raising `frame_spill_req_o` honestly whenever
//       nesting exceeds `FRAME_WIN` so real Tile-L0 spill/fill latency applies.
// ============================================================================

`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*uoc_scrub_busy_o*"
lint_off -rule PINMISSING -file "*" -match "*rf_commit_*"
lint_off -rule PINMISSING -file "*" -match "*lk_tos_hdr_o*"
`verilog
`endif

module mosaic_chimera_uop_cache #(
    parameter int unsigned ENTRIES             = 256,
    parameter int unsigned WAYS                = 2,
    parameter int unsigned EMIT_W              = 4,
    parameter int unsigned CALL_DEPTH          = 32,
    parameter int unsigned FRAME_WIN           = 4,
    parameter bit          SKEWED_XOR_WAYS     = 1'b1,
    parameter bit          SYNC_UOC_RD         = 1'b0,
    parameter int unsigned VMID_W              = 8,
    parameter bit          USTATE_TAG_EN       = 1'b0,
    parameter bit          USE_ICS55_HARD_SRAM = 1'b0,
    parameter bit          COLD_SHADOW_BANK_EN = 1'b1,
    parameter bit          CALL_STACK_EN       = 1'b1,
    // Chimera v3.2 (CO-P1-02): Way-4 high-PC XOR (`PC[26:20]`) enabled by default
    // to eliminate 1..16 MiB power-of-2 stride conflict cliffs out-of-the-box.
    /* verilator lint_off UNUSEDPARAM */
    parameter bit          UOC_WAY4_HI_XOR_EN  = 1'b1,
    // Chimera v3.2 (CO-P0-04): Store 12-bit ToS-relative header inside existing 512b
    // SRAM row (481 + 12 = 493 <= 512 -> 0 extra hard SRAM macros, strictly I09-clean!).
    parameter bit          TOS_HDR_EN          = 1'b1
    /* verilator lint_on UNUSEDPARAM */
) (
    input  logic                            clk_i,
    input  logic                            rst_n_i,
    // R16 Dual-Slot Cold-Bank Tagging & Selective Invalidation (all defaulted -> 0 PINMISSING)
    input  logic                            active_bank_i        = 1'b0,
    input  logic                            bank_scrub_v_i       = 1'b0,
    input  logic                            bank_scrub_id_i      = 1'b0,
    input  logic                            switch_bank_v_i      = 1'b0,
    input  logic                            switch_bank_id_i     = 1'b0,
    input  logic [7:0]                      switch_new_epoch_i   = 8'd0,

    // Context & Security Isolation (H-ext VMID + OS ASID + ModeKey + Chimera Pack/Epoch + I10 ExecPerm)
    input  logic                            en_i,
    input  logic                            stack_rat_en_i,
    input  logic                            exec_perm_ok_i,
    input  logic                            linmem_guard_en_i,
    input  logic [7:0]                      mode_key_i,
    input  logic [VMID_W-1:0]               vmid_i,
    input  logic [15:0]                     asid_i,
    input  logic [31:0]                     pack_hash_i,
    input  logic [7:0]                      decode_epoch_i,
    input  logic [15:0]                     code_gen_i,
    input  logic                            ztso_en_i,
    // Chimera v3.2: Post-silicon microcode patch epoch tag (defaulted -> 0 PINMISSING)
    input  logic [7:0]                      patch_epoch_i        = 8'd0,

    // Live Linear-Memory Sandbox Bounds (re-checked dynamically on every hit!)
    input  logic                            linmem_en_i,
    input  logic [63:0]                     linmem_base_i,
    input  logic [63:0]                     linmem_limit_i,

    // Coherent Invalidation (SMC / KVM VM-Exit / FENCE.I)
    // W4 v2.7.1: coh_inv_all_i defaults to 1'b1 (1-cycle full wipe) for legacy callers/harnesses;
    // driving coh_inv_all_i=1'b0 runs the 0-extra-SRAM 256-cycle selective 64B-CL scrub FSM!
    input  logic                            inv_all_i,
    input  logic                            coh_inv_valid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]                     coh_inv_pc_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic                            coh_inv_all_i        = 1'b1,
    input  logic                            coh_inv_has_cl1_i    = 1'b0,
    input  logic [5:0]                      coh_inv_cl1_i        = 6'd0,
    output logic                            uoc_scrub_busy_o,

    // Lookup Port (Combinational 1-cycle or 2-stage SYNC_UOC_RD tag+data match)
    input  logic                            lk_valid_i,
    input  logic [63:0]                     lk_pc_i,
    input  logic [4:0]                      lk_sp_i,
    input  logic                            lk_canon_rat_ok_i    = 1'b1,
    // Wave 20A Chimera-RT Hardware Way-Locking & SYNC_UOC_RD Pipeline Hold (defaulted for 100% compat)
    input  logic [WAYS-1:0]                 uoc_way_lock_mask_i  = '0,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                            lk_hold_i            = 1'b0,
    input  logic [7:0]                      lk_ustate_i          = 8'd0,
    // Chimera v3.2 (CO-P0-04): Live ToS-relative `6'b111_xxx` token resolution on UOC hit
    input  logic                            lk_tos_resolve_en_i  = 1'b0,
    input  logic [2:0]                      lk_tos_head_i        = 3'd0,
    input  logic                            lk_tos_nano_i        = 1'b0,
    /* verilator lint_on UNUSEDSIGNAL */

    output logic                            lk_hit_o,
    output logic [EMIT_W-1:0]               lk_uop_valid_o,
    output logic [EMIT_W*3-1:0]             lk_uop_cls_o,
    output logic [EMIT_W*2-1:0]             lk_uop_dom_o,
    output logic [EMIT_W*6-1:0]             lk_uop_rd_o,
    output logic [EMIT_W*6-1:0]             lk_uop_rs1_o,
    output logic [EMIT_W*6-1:0]             lk_uop_rs2_o,
    output logic [EMIT_W*6-1:0]             lk_uop_rs3_o,
    output logic [EMIT_W*6-1:0]             lk_uop_op_o,
    output logic [EMIT_W*3-1:0]             lk_uop_msz_o,
    output logic [EMIT_W*3-1:0]             lk_uop_aux_o,
    output logic [EMIT_W-1:0]               lk_uop_use_imm_o,
    output logic [EMIT_W-1:0]               lk_uop_is_amo_o,
    output logic [EMIT_W-1:0]               lk_uop_amo_aq_o,
    output logic [EMIT_W-1:0]               lk_uop_amo_rl_o,
    output logic [EMIT_W-1:0]               lk_uop_is_linmem_o,
    output logic [EMIT_W-1:0]               lk_uop_bounds_ok_o,
    output logic [EMIT_W-1:0]               lk_uop_oob_o,
    output logic [EMIT_W-1:0]               lk_uop_flag0_o,
    output logic [EMIT_W-1:0]               lk_uop_flag1_o,
    output logic [EMIT_W-1:0]               lk_uop_ztso_o,
    output logic [EMIT_W-1:0]               lk_uop_wr_aux6_o,
    output logic [EMIT_W-1:0]               lk_uop_rd_aux6_o,
    output logic [EMIT_W-1:0]               lk_uop_ext_alu_o,
    output logic [EMIT_W-1:0]               lk_uop_macro_first_o,
    output logic [EMIT_W-1:0]               lk_uop_macro_last_o,
    output logic [EMIT_W-1:0]               lk_uop_store_auth_o,
    output logic [EMIT_W-1:0]               lk_uop_no_irq_o,
    output logic [EMIT_W*6-1:0]             lk_uop_pcoff_o,
    output logic [EMIT_W*64-1:0]            lk_uop_imm_o,

    // Superblock & 2-Branch Trace Metadata + Shared BPU/TAGE/SRAS Target Interface
    output logic [6:0]                      lk_guest_bytes_o,
    output logic [3:0]                      lk_guest_ops_o,
    output logic [4:0]                      lk_sp_exit_o,
    output logic [2:0]                      lk_tail_kind_o, // 0=NONE,1=COND_BR,2=UNCOND_BR,3=CALL,4=RET,5=INDIR
    output logic [63:0]                     lk_fallthrough_pc_o,
    output logic [63:0]                     lk_branch_tgt_pc_o,
    output logic                            lk_canon_rat_o,
    output logic                            lk_trace_has_br0_o,
    output logic [1:0]                      lk_trace_br0_slot_o,
    output logic                            lk_trace_br0_pred_taken_o,
    output logic [63:0]                     lk_trace_br0_alt_pc_o,
    output logic [4:0]                      lk_trace_br0_alt_sp_o,
    output logic                            lk_any_oob_o,
    output logic [31:0]                     lk_oob_off_o,
    output logic [7:0]                      lk_ustate_exit_o,
    output logic [EMIT_W-1:0]               lk_uop_is_guard_o,
    output logic [EMIT_W-1:0]               lk_uop_is_fold_csum_o,
    output logic                            lk_raw_tag_hit_o,
    // Chimera v3.2: Per-line ToS-relative header {min_tos_depth[3:0], headroom[3:0], net_delta[3:0]}
    output logic [11:0]                     lk_tos_hdr_o,

    // Refill Port (Populated on cold miss after Emitter folds up to 8-15 guest ops -> <=4 uops)
    input  logic                            rf_valid_i,
    input  logic [63:0]                     rf_pc_i,
    input  logic [4:0]                      rf_sp_entry_i,
    input  logic [4:0]                      rf_sp_exit_i,
    input  logic [6:0]                      rf_guest_bytes_i,
    input  logic [3:0]                      rf_guest_ops_i,
    input  logic [2:0]                      rf_tail_kind_i,
    input  logic [63:0]                     rf_branch_tgt_pc_i,
    input  logic                            rf_canon_rat_i            = 1'b1,
    input  logic                            rf_trace_has_br0_i        = 1'b0,
    input  logic [1:0]                      rf_trace_br0_slot_i       = 2'd0,
    input  logic                            rf_trace_br0_pred_taken_i = 1'b0,
    input  logic [63:0]                     rf_trace_br0_alt_pc_i     = 64'd0,
    input  logic [4:0]                      rf_trace_br0_alt_sp_i     = 5'd0,
    input  logic [EMIT_W-1:0]               rf_uop_valid_i,
    input  logic [EMIT_W*3-1:0]             rf_uop_cls_i,
    input  logic [EMIT_W*2-1:0]             rf_uop_dom_i,
    input  logic [EMIT_W*6-1:0]             rf_uop_rd_i,
    input  logic [EMIT_W*6-1:0]             rf_uop_rs1_i,
    input  logic [EMIT_W*6-1:0]             rf_uop_rs2_i,
    input  logic [EMIT_W*6-1:0]             rf_uop_rs3_i         = '0,
    input  logic [EMIT_W*6-1:0]             rf_uop_op_i,
    input  logic [EMIT_W*3-1:0]             rf_uop_msz_i,
    input  logic [EMIT_W*3-1:0]             rf_uop_aux_i,
    input  logic [EMIT_W-1:0]               rf_uop_use_imm_i,
    input  logic [EMIT_W-1:0]               rf_uop_is_amo_i      = '0,
    input  logic [EMIT_W-1:0]               rf_uop_amo_aq_i      = '0,
    input  logic [EMIT_W-1:0]               rf_uop_amo_rl_i      = '0,
    input  logic [EMIT_W-1:0]               rf_uop_is_linmem_i,
    input  logic [EMIT_W-1:0]               rf_uop_flag0_i,
    input  logic [EMIT_W-1:0]               rf_uop_flag1_i,
    input  logic [EMIT_W-1:0]               rf_uop_ztso_i,
    input  logic [EMIT_W-1:0]               rf_uop_wr_aux6_i,
    input  logic [EMIT_W-1:0]               rf_uop_rd_aux6_i,
    input  logic [EMIT_W-1:0]               rf_uop_ext_alu_i,
    input  logic [EMIT_W-1:0]               rf_uop_store_auth_i  = '0,
    input  logic [EMIT_W-1:0]               rf_uop_macro_cont_prev_i = '0,
    input  logic [EMIT_W-1:0]               rf_uop_macro_cont_next_i = '0,
    input  logic [EMIT_W-1:0]               rf_uop_no_irq_i          = '0,
    input  logic [EMIT_W*6-1:0]             rf_uop_pcoff_i           = '0,
    input  logic [EMIT_W*64-1:0]            rf_uop_imm_i,
    // Wave 19A Warm-1c Closure: optional pre-checked/pre-relativized autofill immediate bypass
    // (defaults to 0 -> 100% unchanged standalone/manual refill validation & formal proofs!)
    input  logic                            rf_imm_prechecked_i      = 1'b0,
    input  logic                            rf_imm_pre_ok_i          = 1'b0,
    input  logic [EMIT_W*32-1:0]            rf_imm_pre_packed_i      = '0,
    input  logic                            rf_exec_perm_ok_i        = 1'b0,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [7:0]                      rf_ustate_i              = 8'd0,
    input  logic [7:0]                      rf_ustate_exit_i         = 8'd0,
    input  logic [11:0]                     rf_tos_hdr_i             = 12'd0,
    /* verilator lint_on UNUSEDSIGNAL */
    // W4 v3.0: Pre-packed raw L2-to-L1 refill bypass & committed-refill export
    // (0 extra SRAM ports, 100% H0 == H1 parity, defaulted for legacy callers)
    input  logic                            rf_raw_en_i              = 1'b0,
    input  logic [EMIT_W*94-1:0]            rf_raw_lanes_i           = '0,
    input  logic [EMIT_W+93+(USTATE_TAG_EN ? 8 : 0)-1:0] rf_raw_hdr_i = '0,
    output logic                            rf_commit_valid_o,
    output logic                            rf_commit_written_o,
    output logic [EMIT_W*94-1:0]            rf_commit_lanes_o,
    output logic [EMIT_W+93+(USTATE_TAG_EN ? 8 : 0)-1:0] rf_commit_hdr_o,
    output logic [2:0]                      rf_commit_cl_meta_o,

    // Hardware 4-Window Call-Frame Stack & SRAS Acceleration Port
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

    // Performance Telemetry Counters
    output logic [31:0]                     o_uc_hit_ctr_o,
    output logic [31:0]                     o_uc_miss_ctr_o,
    output logic [31:0]                     o_uc_fill_ctr_o,
    output logic [31:0]                     o_uc_inv_ctr_o
`ifdef FORMAL
    ,
    // Formal-only read-only observability ports (zero synthesis/non-formal impact)
    output logic                            f_do_rf_we_o,
    output logic                            f_ctx_match_rf_o,
    output logic                            f_ctx_valid_o,
    output logic [7:0]                      f_ctx_mode_key_o,
    output logic [7:0]                      f_ctx_vmid_o,
    output logic [15:0]                     f_ctx_asid_o,
    output logic [31:0]                     f_ctx_pack_hash_o,
    output logic [7:0]                      f_ctx_decode_epoch_o,
    output logic [15:0]                     f_ctx_code_gen_o,
    output logic [31:0]                     f_ctx_va_hi_o,
    output logic                            f_valid_any_o,
    output logic [EMIT_W-1:0]               f_raw_uop_v_o,
    output logic [EMIT_W*32-1:0]            f_hit_imm32_o,
    output logic [((WAYS <= 1) ? 1 : $clog2(WAYS))-1:0] f_rf_way_o,
    output logic                            f_tag_sram_re_o,
    output logic [((WAYS < 1) ? 1 : WAYS)*(((ENTRIES / ((WAYS < 1) ? 1 : WAYS)) < 1) ? 1 : (ENTRIES / ((WAYS < 1) ? 1 : WAYS)))-1:0] f_valid_vec_o
`endif
);

    localparam int unsigned EFF_WAYS  = (WAYS < 1) ? 1 : WAYS;
    localparam int unsigned SETS      = (ENTRIES / EFF_WAYS < 1) ? 1 : (ENTRIES / EFF_WAYS);
    localparam int unsigned SET_W     = (SETS <= 1) ? 1 : $clog2(SETS);
    localparam int unsigned WAY_W     = (EFF_WAYS <= 1) ? 1 : $clog2(EFF_WAYS);
    localparam int unsigned TAG_PC_LO  = SET_W;
    localparam int unsigned TAG_PC_W   = 32 - TAG_PC_LO;
    // Tag: {[ustate_entry[7:0]], va_pc[31:SET_W], sp_entry[4:0]}
    localparam int unsigned TAG_W      = TAG_PC_W + 5 + (USTATE_TAG_EN ? 8 : 0);
    // W4 v2.7.1: Sideband CL scrub metadata {va_pc[min(SET_W,12)-1:6] (when SET_W>6), rf_spans_next_cl}
    // stored alongside way_tag_mem_q (3 bits/entry for SETS=256; read ONLY during scrub_active_q ->
    // 0 extra ICS55 hard SRAM macros and 0 extra lookup comparator fanout!).
    localparam int unsigned CL_LO_W      = (TAG_PC_LO > 6) ? ((TAG_PC_LO >= 12) ? 6 : (TAG_PC_LO - 6)) : 0;
    localparam int unsigned CL_META_W    = CL_LO_W + 1;
    // Header: {[ustate_exit[7:0]], canon_rat[1], trace_has_br0[1], br0_slot[2],
    //          br0_pred_taken[1], br0_alt_sp[5], br0_alt_pc_lo[32], uop_valid[EMIT_W-1:0],
    //          guest_bytes[6:0], guest_ops[3:0], sp_exit[4:0], tail_kind[2:0], branch_tgt[31:0]}
    localparam int unsigned HDR_BASE_W = EMIT_W + 7 + 4 + 5 + 3 + 32;
    localparam int unsigned HDR_W      = HDR_BASE_W + 42;
    localparam int unsigned HDR_EXT_W  = HDR_W + (USTATE_TAG_EN ? 8 : 0);
    // Chimera v3.2: Optional 12-bit ToS header packed into free bits of the 512b SRAM row
    // (`481 + 12 = 493 <= 512` -> 0 extra hard SRAM macros, preserves L2-UOC `HDR_EXT_W`!).
    localparam int unsigned HDR_STORE_W = HDR_EXT_W + (TOS_HDR_EN ? 12 : 0);
    // Compact symbolic native uop per lane (94 bits; signed 32-bit immediate + 6b guest PC offset; strictly I09-clean)
    // {pcoff[5:0], no_irq, mcont_next, mcont_prev, store_auth, amo_rl, amo_aq, is_amo, rs3[5:0],
    //  cls[2:0], dom[1:0], rd[5:0], rs1[5:0], rs2[5:0], op[5:0], msz[2:0], aux[2:0],
    //  use_imm, is_linmem, flag0, flag1, ztso, wr_aux6, rd_aux6, ext_alu, imm[31:0]}
    localparam int unsigned UOP_W      = 6 + 1 + 6 + 6 + 3 + 2 + 6 + 6 + 6 + 6 + 3 + 3 + 8 + 32;
    localparam int unsigned SLOT_W     = (ENTRIES <= 1) ? 1 : $clog2(ENTRIES);
    localparam int unsigned CALL_W     = (CALL_DEPTH <= 1) ? 1 : $clog2(CALL_DEPTH);
    localparam bit          HARD_SRAM_ACTIVE = USE_ICS55_HARD_SRAM && SYNC_UOC_RD &&
                                               ((EFF_WAYS * SETS == 512) || (EFF_WAYS * SETS == 1024)) && (EMIT_W == 4);

`ifdef MOSAIC_UOC_MUTANT_SKIP_MODE_KEY
    localparam bit MUT_SKIP_MODE_KEY = 1'b1;
`else
    localparam bit MUT_SKIP_MODE_KEY = 1'b0;
`endif
`ifdef MOSAIC_UOC_MUTANT_SKIP_BOUNDS
    localparam bit MUT_SKIP_BOUNDS = 1'b1;
`else
    localparam bit MUT_SKIP_BOUNDS = 1'b0;
`endif
`ifdef MOSAIC_UOC_MUTANT_SKIP_WAY_LOCK
    localparam bit MUT_SKIP_WAY_LOCK = 1'b1;
`else
    localparam bit MUT_SKIP_WAY_LOCK = 1'b0;
`endif
`ifdef MOSAIC_UOC_MUTANT_SKIP_SPANS_NEXT_CL
    localparam bit MUT_SKIP_SPANS_NEXT_CL = 1'b1;
`else
    localparam bit MUT_SKIP_SPANS_NEXT_CL = 1'b0;
`endif
`ifdef MOSAIC_UOC_WAY4_HI_XOR_EN_OVERRIDE
    localparam bit EFF_WAY4_HI_XOR_EN = `MOSAIC_UOC_WAY4_HI_XOR_EN_OVERRIDE;
`elsif MOSAIC_UOC_WAY4_HI_XOR_EN
    localparam bit EFF_WAY4_HI_XOR_EN = 1'b1;
`else
    localparam bit EFF_WAY4_HI_XOR_EN = UOC_WAY4_HI_XOR_EN;
`endif
    /* verilator lint_off UNUSEDPARAM */
    localparam int unsigned WAY4_HI_LO = ((20 + SET_W) <= 32) ? 20 : (32 - SET_W);
    /* verilator lint_on UNUSEDPARAM */

    // -------------------------------------------------------------------------
    // Dual-Slot Context Bank (0-Refill A<->B Switch + 1-Cycle Selective Scrub)
    // -------------------------------------------------------------------------
    localparam int unsigned NBANKS     = COLD_SHADOW_BANK_EN ? 2 : 1;
    localparam int unsigned BANK_IDX_W = (NBANKS <= 1) ? 1 : $clog2(NBANKS);

    logic [BANK_IDX_W-1:0] act_b_c;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [BANK_IDX_W-1:0] scrub_b_c;
    logic [BANK_IDX_W-1:0] sw_b_c;
    /* verilator lint_on UNUSEDSIGNAL */
    assign act_b_c   = COLD_SHADOW_BANK_EN ? BANK_IDX_W'(active_bank_i)   : {BANK_IDX_W{1'b0}};
    assign scrub_b_c = COLD_SHADOW_BANK_EN ? BANK_IDX_W'(bank_scrub_id_i) : {BANK_IDX_W{1'b0}};
    assign sw_b_c    = COLD_SHADOW_BANK_EN ? BANK_IDX_W'(switch_bank_id_i): {BANK_IDX_W{1'b0}};

    logic              ctx_valid_q        [0:NBANKS-1];
    logic [7:0]        ctx_mode_key_q     [0:NBANKS-1];
    logic [VMID_W-1:0] ctx_vmid_q         [0:NBANKS-1];
    logic [15:0]       ctx_asid_q         [0:NBANKS-1];
    logic [31:0]       ctx_pack_hash_q    [0:NBANKS-1];
    logic [7:0]        ctx_decode_epoch_q [0:NBANKS-1];
    logic [7:0]        ctx_patch_epoch_q  [0:NBANKS-1];
    logic [15:0]       ctx_code_gen_q     [0:NBANKS-1];
    logic [31:0]       ctx_va_hi_q        [0:NBANKS-1];

    logic [EFF_WAYS*SETS-1:0] valid_q;
    logic [EFF_WAYS*SETS-1:0] line_bank_q;
    logic [SETS*WAY_W-1:0]    rr_way_q;

    // W4 v2.7.1: Zero-Extra-SRAM Selective 64B-CL SMC Scrub FSM state
    logic                     scrub_active_q;
    logic [SET_W-1:0]         scrub_set_q;
    logic [5:0]               scrub_cl0_q;
    logic                     scrub_has_cl1_q;
    logic [5:0]               scrub_cl1_q;
    assign uoc_scrub_busy_o = scrub_active_q;

    // -------------------------------------------------------------------------
    // Context & Tag Match Logic (1R1W Per-Way Skewed-XOR Tag Banks)
    // -------------------------------------------------------------------------
    function automatic logic [SET_W-1:0] skewed_set_hash(
        /* verilator lint_off UNUSEDSIGNAL */
        input logic [31:0] pc32_i,
        /* verilator lint_on UNUSEDSIGNAL */
        input int unsigned way_i
    );
        logic [SET_W-1:0] base_v;
        logic [SET_W-1:0] skew_v;
        base_v = pc32_i[SET_W-1:0] ^ pc32_i[SET_W+1:2];
        skew_v = {SET_W{1'b0}};
        if (SKEWED_XOR_WAYS) begin
            case (way_i & 3)
                1:       skew_v = pc32_i[(TAG_PC_LO + 2) +: SET_W];
                2:       skew_v = pc32_i[(TAG_PC_LO + 4) +: SET_W];
                // Balanced 2-XOR2 parallel tree: `skew_v` runs in parallel with `base_v`
                // so enabling `EFF_WAY4_HI_XOR_EN` adds 0 extra XOR levels vs Ways 1..2
                // and 0 logic on the SRAM-Q -> `lk_hit_o` output path!
                3:       skew_v = EFF_WAY4_HI_XOR_EN
                                ? (pc32_i[(TAG_PC_LO + 6) +: SET_W] ^ pc32_i[WAY4_HI_LO +: SET_W])
                                :  pc32_i[(TAG_PC_LO + 6) +: SET_W];
                default: skew_v = {SET_W{1'b0}};
            endcase
        end
        // Provably 1-to-1 bijective given stored tag = pc32[31:TAG_PC_LO] (0 extra tag bits!)
        skewed_set_hash = base_v ^ skew_v;
    endfunction

    logic [SET_W-1:0]    lk_set_c;
    logic [SET_W-1:0]    rf_set_c;
    logic [SET_W-1:0]    lk_way_set_c [0:EFF_WAYS-1];
    logic [SET_W-1:0]    rf_way_set_c [0:EFF_WAYS-1];
    logic [SET_W-1:0]    tag_rd_set_w [0:EFF_WAYS-1];
    logic                tag_rd_conflict_c;
    logic [TAG_W-1:0]        lk_tag_c;
    logic [TAG_W-1:0]        rf_tag_c;
    logic                    rf_spans_next_cl_c;
    logic [CL_META_W-1:0]    rf_cl_meta_c;
    logic [TAG_W-1:0]        way_tag_rd_w      [0:EFF_WAYS-1];
    logic [CL_META_W-1:0]    way_cl_meta_rd_w  [0:EFF_WAYS-1];
    logic [5:0]              way_scrub_cl_w    [0:EFF_WAYS-1];
    logic                    way_scrub_spans_w [0:EFF_WAYS-1];
    logic                ctx_match_lk_c;
    logic                ctx_match_rf_c;
    logic                rf_imm_s32_ok_c;
    logic                do_rf_we_c;
    logic [EFF_WAYS-1:0] way_hit_c;
    logic                any_hit_c;
    logic [WAY_W-1:0]    rf_way_c;
    logic [SLOT_W-1:0]   hit_slot_c;
    logic [SLOT_W-1:0]   rf_slot_c;

    // Alignment-agnostic bijective base set hash + per-way skewed XOR perturbation (R01)
    assign lk_set_c          = lk_pc_i[SET_W-1:0] ^ lk_pc_i[SET_W+1:2];
    assign rf_set_c          = rf_pc_i[SET_W-1:0] ^ rf_pc_i[SET_W+1:2];
    for (genvar gs = 0; gs < EFF_WAYS; gs = gs + 1) begin : g_way_sets
        assign lk_way_set_c[gs] = skewed_set_hash(lk_pc_i[31:0], gs);
        assign rf_way_set_c[gs] = skewed_set_hash(rf_pc_i[31:0], gs);
        assign tag_rd_set_w[gs] = scrub_active_q ? scrub_set_q
                                                 : (rf_valid_i ? rf_way_set_c[gs] : lk_way_set_c[gs]);
    end
    assign tag_rd_conflict_c = rf_valid_i && ((rf_set_c != lk_set_c) ||
                               (SKEWED_XOR_WAYS && (rf_pc_i[31:TAG_PC_LO] != lk_pc_i[31:TAG_PC_LO])));
    if (USTATE_TAG_EN) begin : g_ustate_tag
        assign lk_tag_c = {lk_ustate_i, lk_pc_i[31:TAG_PC_LO], (stack_rat_en_i ? lk_sp_i : 5'd0)};
        assign rf_tag_c = {rf_ustate_i, rf_pc_i[31:TAG_PC_LO], (stack_rat_en_i ? rf_sp_entry_i : 5'd0)};
    end else begin : g_no_ustate_tag
        assign lk_tag_c = {lk_pc_i[31:TAG_PC_LO], (stack_rat_en_i ? lk_sp_i : 5'd0)};
        assign rf_tag_c = {rf_pc_i[31:TAG_PC_LO], (stack_rat_en_i ? rf_sp_entry_i : 5'd0)};
    end
    // Superblock starting at rf_pc_i[5:0] with length rf_guest_bytes_i crosses into CL+1 iff off + len > 64.
    assign rf_spans_next_cl_c = (({2'b00, rf_pc_i[5:0]} + {1'b0, rf_guest_bytes_i}) > 8'd64);
    if (TAG_PC_LO <= 6) begin : g_pack_cl_lo0
        assign rf_cl_meta_c = rf_spans_next_cl_c;
    end else if (TAG_PC_LO < 12) begin : g_pack_cl_lo_part
        assign rf_cl_meta_c = {rf_pc_i[TAG_PC_LO-1:6], rf_spans_next_cl_c};
    end else begin : g_pack_cl_lo_full
        assign rf_cl_meta_c = {rf_pc_i[11:6], rf_spans_next_cl_c};
    end

    logic [7:0] eff_ctx_epoch_c;
    assign eff_ctx_epoch_c = (COLD_SHADOW_BANK_EN && switch_bank_v_i && (sw_b_c == act_b_c))
                             ? switch_new_epoch_i
                             : ctx_decode_epoch_q[act_b_c];

    assign ctx_match_lk_c = ctx_valid_q[act_b_c] &&
                            (MUT_SKIP_MODE_KEY || (mode_key_i == ctx_mode_key_q[act_b_c])) &&
                            (vmid_i         == ctx_vmid_q[act_b_c]) &&
                            (asid_i         == ctx_asid_q[act_b_c]) &&
                            (pack_hash_i    == ctx_pack_hash_q[act_b_c]) &&
                            (decode_epoch_i == eff_ctx_epoch_c) &&
                            (patch_epoch_i  == ctx_patch_epoch_q[act_b_c]) &&
                            (code_gen_i     == ctx_code_gen_q[act_b_c]) &&
                            (lk_pc_i[63:32] == ctx_va_hi_q[act_b_c]);

    assign ctx_match_rf_c = ctx_valid_q[act_b_c] &&
                            (MUT_SKIP_MODE_KEY || (mode_key_i == ctx_mode_key_q[act_b_c])) &&
                            (vmid_i         == ctx_vmid_q[act_b_c]) &&
                            (asid_i         == ctx_asid_q[act_b_c]) &&
                            (pack_hash_i    == ctx_pack_hash_q[act_b_c]) &&
                            (decode_epoch_i == eff_ctx_epoch_c) &&
                            (patch_epoch_i  == ctx_patch_epoch_q[act_b_c]) &&
                            (code_gen_i     == ctx_code_gen_q[act_b_c]) &&
                            (rf_pc_i[63:32] == ctx_va_hi_q[act_b_c]);

    // Ensure every active refill lane immediate fits signed 32-bit compact storage
    // (or 49-bit unsigned guard descriptor when cls==ALU && ext_alu && op==59 && rd/rs2/rs3==0;
    //  for linmem loads/stores, store offset relative to linmem_base_i so full 64b base stays live!)
    // Wave 19A Warm-1c Closure: split 64-bit subtraction into parallel 32-bit low sub + 32-bit high eq
    // (mathematically 100% identical for all 64-bit inputs, halving carry-chain depth!).
    logic [EMIT_W-1:0]    rf_is_guard49_c;
    logic [EMIT_W*32-1:0] rf_imm_packed_c;
    logic                 rf_has_br_tgt_c;
    logic [31:0]          linmem_base_hi_p1_c;
    for (genvar gg = 0; gg < EMIT_W; gg = gg + 1) begin : g_rf_guard49
        assign rf_is_guard49_c[gg] = (rf_uop_cls_i[gg*3 +: 3] == 3'd0) &&
                                     rf_uop_ext_alu_i[gg] &&
                                     rf_uop_use_imm_i[gg] &&
                                     (rf_uop_op_i[gg*6 +: 6] == 6'd59) &&
                                     (rf_uop_rd_i[gg*6 +: 6] == 6'd0) &&
                                     (rf_uop_rs2_i[gg*6 +: 6] == 6'd0) &&
                                     (rf_uop_rs3_i[gg*6 +: 6] == 6'd0) &&
                                     !rf_uop_is_linmem_i[gg];
    end
    assign rf_has_br_tgt_c     = (rf_tail_kind_i == 3'd1) || (rf_tail_kind_i == 3'd2) || (rf_tail_kind_i == 3'd3);
    assign linmem_base_hi_p1_c = linmem_base_i[63:32] + 32'd1;

    always_comb begin : comb_rf_imm_check
        logic        ok_v;
        logic [63:0] raw_imm_v;
        logic [32:0] lo_diff_v;
        logic        hi_eq0_v;
        logic        hi_eq1_v;
        ok_v            = 1'b1;
        rf_imm_packed_c = '0;
        raw_imm_v       = 64'd0;
        lo_diff_v       = 33'd0;
        hi_eq0_v        = 1'b0;
        hi_eq1_v        = 1'b0;
        if (rf_imm_prechecked_i) begin
            ok_v            = rf_imm_pre_ok_i;
            rf_imm_packed_c = rf_imm_pre_packed_i;
        end else begin
            for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
                raw_imm_v = rf_uop_imm_i[k*64 +: 64];
                lo_diff_v = {1'b0, raw_imm_v[31:0]} - {1'b0, linmem_base_i[31:0]};
                hi_eq0_v  = (raw_imm_v[63:32] == linmem_base_i[63:32]);
                hi_eq1_v  = (raw_imm_v[63:32] == linmem_base_hi_p1_c);
                rf_imm_packed_c[k*32 +: 32] = rf_uop_is_linmem_i[k] ? lo_diff_v[31:0] : raw_imm_v[31:0];
                if (rf_uop_valid_i[k]) begin
                    if (rf_uop_is_linmem_i[k]) begin
                        if (!(lo_diff_v[32] ? hi_eq1_v : hi_eq0_v)) ok_v = 1'b0;
                    end else if (rf_is_guard49_c[k]) begin
                        if (raw_imm_v[63:49] != 15'd0) ok_v = 1'b0;
                    end else if (raw_imm_v[63:31] != {33{raw_imm_v[31]}}) begin
                        ok_v = 1'b0;
                    end
                end
            end
        end
        rf_imm_s32_ok_c = rf_raw_en_i ? 1'b1
                          : (ok_v &&
                             (!rf_has_br_tgt_c || (rf_branch_tgt_pc_i[63:32] == rf_pc_i[63:32])) &&
                             (!rf_trace_has_br0_i || (rf_trace_br0_alt_pc_i[63:32] == rf_pc_i[63:32])));
    end

    // Chimera-RT Way-Lock Mask & Power #7 Explicit Tag SRAM Read-Enable Gate
    logic [EFF_WAYS-1:0] eff_way_lock_c;
    logic                rf_has_unlocked_way_c;
    logic                rf_locked_tag_hit_c;
    logic                locked_valid_any_c;
    logic                tag_sram_re_c;

    assign eff_way_lock_c        = MUT_SKIP_WAY_LOCK ? {EFF_WAYS{1'b0}} : uoc_way_lock_mask_i[EFF_WAYS-1:0];
    assign rf_has_unlocked_way_c = |(~eff_way_lock_c);
    assign tag_sram_re_c         = scrub_active_q || (en_i && (lk_valid_i || rf_valid_i));

    always_comb begin : comb_locked_valid_any
        locked_valid_any_c = 1'b0;
        for (int unsigned w = 0; w < EFF_WAYS; w = w + 1) begin
            if (eff_way_lock_c[w] && (|valid_q[w*SETS +: SETS])) begin
                locked_valid_any_c = 1'b1;
            end
        end
    end

    // Strict I10/I13/I15 + Chimera-RT way-lock gating:
    //   - Never refill on NX, inv_all, or same-cycle SMC coh_inv
    //   - Never refill while SYNC_UOC_RD Stage-2 output pipeline is held (`lk_hold_i`)
    //   - Never refill when ALL ways are locked (!rf_has_unlocked_way_c)
    //   - Never overwrite a valid locked tag (rf_locked_tag_hit_c)
    //   - Never flash-clear valid locked entries on a foreign-context refill
    assign do_rf_we_c = en_i && (rf_imm_prechecked_i ? rf_exec_perm_ok_i : exec_perm_ok_i) &&
                        rf_valid_i && rf_imm_s32_ok_c &&
                        !(SYNC_UOC_RD && lk_hold_i) &&
                        !inv_all_i && !coh_inv_valid_i && !scrub_active_q &&
                        rf_has_unlocked_way_c && !rf_locked_tag_hit_c &&
                        !(!ctx_match_rf_c && locked_valid_any_c);

    // Physically realizable per-way 1R1W Tag SRAM banks with explicit Power #7 RE gate
    // (`way_tag_re_c = scrub_active_q || (en_i && (lk_valid_i || rf_valid_i))` -> 0% idle SRAM activity!)
    for (genvar gw = 0; gw < EFF_WAYS; gw = gw + 1) begin : g_uoc_tag_way
        (* ram_style = "block" *) logic [TAG_W-1:0]     way_tag_mem_q     [0:SETS-1];
        (* ram_style = "block" *) logic [CL_META_W-1:0] way_cl_meta_mem_q [0:SETS-1];
        logic             way_we_c;
        logic             way_tag_re_c;
        logic [SET_W-1:0] way_tag_raddr_c;

        assign way_we_c         = do_rf_we_c && (rf_way_c == WAY_W'(gw));
        assign way_tag_re_c     = tag_sram_re_c;
        assign way_tag_raddr_c  = way_tag_re_c ? tag_rd_set_w[gw] : {SET_W{1'b0}};

        always_ff @(posedge clk_i) begin : ff_way_tag_sram
            if (way_we_c) begin
                way_tag_mem_q[rf_way_set_c[gw]]     <= rf_tag_c;
                way_cl_meta_mem_q[rf_way_set_c[gw]] <= rf_cl_meta_c;
            end
        end

        assign way_tag_rd_w[gw]      = way_tag_re_c ? way_tag_mem_q[way_tag_raddr_c] : {TAG_W{1'b0}};
        assign way_cl_meta_rd_w[gw]  = scrub_active_q ? way_cl_meta_mem_q[scrub_set_q] : {CL_META_W{1'b0}};
        assign way_scrub_spans_w[gw] = way_cl_meta_rd_w[gw][0];
        if (TAG_PC_LO <= 6) begin : g_ext_cl_lo0
            assign way_scrub_cl_w[gw] = way_tag_rd_w[gw][(5 + (6 - TAG_PC_LO)) +: 6];
        end else if (TAG_PC_LO < 12) begin : g_ext_cl_lo_part
            assign way_scrub_cl_w[gw] = {way_tag_rd_w[gw][5 +: (12 - TAG_PC_LO)],
                                         way_cl_meta_rd_w[gw][1 +: CL_LO_W]};
        end else begin : g_ext_cl_lo_full
            assign way_scrub_cl_w[gw] = way_cl_meta_rd_w[gw][1 +: 6];
        end
    end

    // Parallel Way Hit Probe (strict I10 exec_perm + I13/I15 coh_inv + O1 canonical RAT gating!)
    logic canon_lk_ok_c;
    assign canon_lk_ok_c = !stack_rat_en_i || lk_canon_rat_ok_i;

    always_comb begin : comb_way_probe
        logic [SLOT_W-1:0] s_idx_v;
        way_hit_c  = {EFF_WAYS{1'b0}};
        hit_slot_c = {SLOT_W{1'b0}};
        for (int unsigned w = 0; w < EFF_WAYS; w = w + 1) begin
            s_idx_v = SLOT_W'(w * SETS) + SLOT_W'(lk_way_set_c[w]);
            if (en_i && exec_perm_ok_i && lk_valid_i && ctx_match_lk_c && canon_lk_ok_c &&
                !inv_all_i && !coh_inv_valid_i && !scrub_active_q && !tag_rd_conflict_c &&
                !(COLD_SHADOW_BANK_EN && bank_scrub_v_i && (bank_scrub_id_i == active_bank_i)) &&
                valid_q[s_idx_v] &&
                (!COLD_SHADOW_BANK_EN || (line_bank_q[s_idx_v] == active_bank_i)) &&
                (way_tag_rd_w[w] == lk_tag_c)) begin
                way_hit_c[w] = 1'b1;
                hit_slot_c   = s_idx_v;
            end
        end
        any_hit_c  = |way_hit_c;
    end

    // Replace existing matching UNLOCKED way of the active bank (inhibit if matching way is locked!),
    // else fill first empty UNLOCKED way (preserving the opposite resident bank's warm lines!),
    // else round-robin victim strictly among UNLOCKED ways!
    always_comb begin : comb_rf_way
        logic [SLOT_W-1:0] s_idx_v;
        logic              found_v;
        logic [WAY_W-1:0]  rr_base_v;
        logic [WAY_W-1:0]  cand_w_v;
        rr_base_v           = (EFF_WAYS <= 1) ? {WAY_W{1'b0}} : rr_way_q[rf_set_c*WAY_W +: WAY_W];
        rf_way_c            = rr_base_v;
        found_v             = 1'b0;
        rf_locked_tag_hit_c = 1'b0;
        s_idx_v             = '0;
        cand_w_v            = '0;

        for (int unsigned w = 0; w < EFF_WAYS; w = w + 1) begin
            s_idx_v = SLOT_W'(w * SETS) + SLOT_W'(rf_way_set_c[w]);
            if (!found_v && ctx_match_rf_c && valid_q[s_idx_v] &&
                (!COLD_SHADOW_BANK_EN || (line_bank_q[s_idx_v] == active_bank_i)) &&
                (way_tag_rd_w[w] == rf_tag_c)) begin
                if (eff_way_lock_c[w]) begin
                    rf_locked_tag_hit_c = 1'b1;
                    found_v             = 1'b1;
                end else begin
                    rf_way_c = WAY_W'(w);
                    found_v  = 1'b1;
                end
            end
        end
        for (int unsigned w = 0; w < EFF_WAYS; w = w + 1) begin
            s_idx_v = SLOT_W'(w * SETS) + SLOT_W'(rf_way_set_c[w]);
            if (!found_v && !eff_way_lock_c[w] &&
                (!valid_q[s_idx_v] ||
                 (!ctx_match_rf_c && (!COLD_SHADOW_BANK_EN || (line_bank_q[s_idx_v] == active_bank_i))))) begin
                rf_way_c = WAY_W'(w);
                found_v  = 1'b1;
            end
        end
        for (int unsigned off = 0; off < EFF_WAYS; off = off + 1) begin
            cand_w_v = ((int'(rr_base_v) + off) >= EFF_WAYS)
                       ? WAY_W'((int'(rr_base_v) + off) - EFF_WAYS)
                       : WAY_W'(int'(rr_base_v) + off);
            if (!found_v && !eff_way_lock_c[cand_w_v]) begin
                rf_way_c = cand_w_v;
                found_v  = 1'b1;
            end
        end
        rf_slot_c = SLOT_W'(rf_way_c) * SLOT_W'(SETS) + SLOT_W'(rf_way_set_c[rf_way_c]);
    end

    // Pack refill header & lane words before data SRAM instantiation
    localparam int unsigned LANE_STORE_N = (EMIT_W < 4) ? 4 : EMIT_W;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [UOP_W-1:0]     rf_lane_w_c [0:LANE_STORE_N-1];
    logic [UOP_W-1:0]     hit_lane_w  [0:LANE_STORE_N-1];
    /* verilator lint_on UNUSEDSIGNAL */
    logic [HDR_EXT_W-1:0]   rf_hdr_c;
    logic [HDR_STORE_W-1:0] rf_hdr_store_c;

    // Unpack Hit Superblock + Optional SYNC_UOC_RD 2-Stage Sync-SRAM Pipeline + Live I08 Guard
    logic                   eff_hit_c;
    logic [63:0]            eff_lk_pc_c;
    logic [56:0]            eff_lk_pc_hi_p1_c;
    logic [4:0]             eff_lk_sp_c;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [7:0]             eff_lk_ustate_c;
    logic                   eff_tos_res_en_c;
    logic [2:0]             eff_tos_head_c;
    logic                   eff_tos_nano_c;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [HDR_STORE_W-1:0] hit_hdr_store_w;
    logic [HDR_EXT_W-1:0]   hit_hdr_w;
    logic [UOP_W-1:0]       hit_lane0_w;
    logic [UOP_W-1:0]       hit_lane1_w;
    logic [UOP_W-1:0]       hit_lane2_w;
    logic [UOP_W-1:0]       hit_lane3_w;
    logic [EMIT_W-1:0]      raw_uop_v_c;
    logic [31:0]            hit_br_lo_c;
    logic                   clean_hit_c;
    logic                   s2_lk_valid_c;

    assign hit_hdr_w = hit_hdr_store_w[HDR_EXT_W-1:0];

    if (!HARD_SRAM_ACTIVE) begin : g_behav_uoc_mem
        // Reset-free 1D `$mem_v2` SRAM arrays (physically realizable 1R1W banks)
        (* ram_style = "block" *) logic [HDR_STORE_W-1:0] hdr_mem_q   [0:EFF_WAYS*SETS-1];
        (* ram_style = "block" *) logic [UOP_W-1:0]       lane0_mem_q [0:EFF_WAYS*SETS-1];
        (* ram_style = "block" *) logic [UOP_W-1:0]       lane1_mem_q [0:EFF_WAYS*SETS-1];
        (* ram_style = "block" *) logic [UOP_W-1:0]       lane2_mem_q [0:EFF_WAYS*SETS-1];
        (* ram_style = "block" *) logic [UOP_W-1:0]       lane3_mem_q [0:EFF_WAYS*SETS-1];

        always_ff @(posedge clk_i) begin : ff_behav_uoc_sram_wr
            if (do_rf_we_c) begin
                hdr_mem_q[rf_slot_c]   <= rf_hdr_store_c;
                lane0_mem_q[rf_slot_c] <= rf_lane_w_c[0];
                lane1_mem_q[rf_slot_c] <= rf_lane_w_c[1];
                lane2_mem_q[rf_slot_c] <= rf_lane_w_c[2];
                lane3_mem_q[rf_slot_c] <= rf_lane_w_c[3];
            end
        end

        if (!SYNC_UOC_RD) begin : g_uoc_comb_rd
            logic              data_sram_re_c;
            logic [SLOT_W-1:0] data_sram_raddr_c;
            assign data_sram_re_c    = any_hit_c;
            assign data_sram_raddr_c = data_sram_re_c ? hit_slot_c : {SLOT_W{1'b0}};
            assign eff_hit_c         = any_hit_c;
            assign eff_lk_pc_c       = lk_pc_i;
            assign eff_lk_pc_hi_p1_c = lk_pc_i[63:7] + 57'd1;
            assign eff_lk_sp_c       = lk_sp_i;
            assign eff_lk_ustate_c   = lk_ustate_i;
            assign eff_tos_res_en_c  = lk_tos_resolve_en_i;
            assign eff_tos_head_c    = lk_tos_head_i;
            assign eff_tos_nano_c    = lk_tos_nano_i;
            assign s2_lk_valid_c     = 1'b0;
            assign hit_hdr_store_w   = data_sram_re_c ? hdr_mem_q[data_sram_raddr_c]   : {HDR_STORE_W{1'b0}};
            assign hit_lane0_w       = data_sram_re_c ? lane0_mem_q[data_sram_raddr_c] : {UOP_W{1'b0}};
            assign hit_lane1_w       = data_sram_re_c ? lane1_mem_q[data_sram_raddr_c] : {UOP_W{1'b0}};
            assign hit_lane2_w       = data_sram_re_c ? lane2_mem_q[data_sram_raddr_c] : {UOP_W{1'b0}};
            assign hit_lane3_w       = data_sram_re_c ? lane3_mem_q[data_sram_raddr_c] : {UOP_W{1'b0}};
        end else begin : g_uoc_sync_rd
            logic                   s2_hit_q;
            logic                   s2_lk_v_q;
            logic [63:0]            s2_pc_q;
            logic [56:0]            s2_pc_hi_p1_q;
            logic [4:0]             s2_sp_q;
            logic [7:0]             s2_ustate_q;
            logic                   s2_tos_res_en_q;
            logic [2:0]             s2_tos_head_q;
            logic                   s2_tos_nano_q;
            logic [HDR_STORE_W-1:0] s2_hdr_q;
            logic [UOP_W-1:0]       s2_l0_q, s2_l1_q, s2_l2_q, s2_l3_q;
            logic                   same_bank_diff_slot_c;
            logic                   same_addr_rw_c;
            logic                   s1_hit_eff_c;
            logic                   data_sram_re_c;

            // Match 2/4-bank 1RW `w4_chimera_uoc_sram_ics55` exact bank conflict & same-addr bypass
            // when ENTRIES==512 or 1024 && EMIT_W==4 for 100% cycle-for-cycle Sim == ASIC parity!
            if (((ENTRIES == 512) || (ENTRIES == 1024)) && (EMIT_W == 4)) begin : g_uoc_1rw_parity
                assign same_bank_diff_slot_c = do_rf_we_c && (rf_slot_c[SLOT_W-1:8] == hit_slot_c[SLOT_W-1:8]) &&
                                               (rf_slot_c != hit_slot_c);
                assign same_addr_rw_c        = do_rf_we_c && (rf_slot_c == hit_slot_c);
            end else begin : g_uoc_1r1w_legacy
                assign same_bank_diff_slot_c = 1'b0;
                assign same_addr_rw_c        = 1'b0;
            end
            assign s1_hit_eff_c   = any_hit_c && !same_bank_diff_slot_c;
            assign data_sram_re_c = s1_hit_eff_c && !lk_hold_i;

            always_ff @(posedge clk_i) begin : ff_sync_uoc_u2
                if (!rst_n_i) begin
                    s2_hit_q        <= 1'b0;
                    s2_lk_v_q       <= 1'b0;
                    s2_pc_q         <= 64'd0;
                    s2_pc_hi_p1_q   <= 57'd0;
                    s2_sp_q         <= 5'd0;
                    s2_ustate_q     <= 8'd0;
                    s2_tos_res_en_q <= 1'b0;
                    s2_tos_head_q   <= 3'd0;
                    s2_tos_nano_q   <= 1'b0;
                end else if (inv_all_i || coh_inv_valid_i || scrub_active_q || !en_i || !exec_perm_ok_i) begin
                    s2_hit_q        <= 1'b0;
                    s2_lk_v_q       <= 1'b0;
                end else if (!lk_hold_i) begin
                    s2_hit_q        <= s1_hit_eff_c;
                    s2_lk_v_q       <= en_i && lk_valid_i;
                    s2_pc_q         <= lk_pc_i;
                    s2_pc_hi_p1_q   <= lk_pc_i[63:7] + 57'd1;
                    s2_sp_q         <= lk_sp_i;
                    s2_ustate_q     <= lk_ustate_i;
                    s2_tos_res_en_q <= lk_tos_resolve_en_i;
                    s2_tos_head_q   <= lk_tos_head_i;
                    s2_tos_nano_q   <= lk_tos_nano_i;
                end
            end
            always_ff @(posedge clk_i) begin : ff_sync_uoc_data
                if (data_sram_re_c) begin
                    s2_hdr_q <= same_addr_rw_c ? rf_hdr_store_c  : hdr_mem_q[hit_slot_c];
                    s2_l0_q  <= same_addr_rw_c ? rf_lane_w_c[0]  : lane0_mem_q[hit_slot_c];
                    s2_l1_q  <= same_addr_rw_c ? rf_lane_w_c[1]  : lane1_mem_q[hit_slot_c];
                    s2_l2_q  <= same_addr_rw_c ? rf_lane_w_c[2]  : lane2_mem_q[hit_slot_c];
                    s2_l3_q  <= same_addr_rw_c ? rf_lane_w_c[3]  : lane3_mem_q[hit_slot_c];
                end
            end
            assign eff_hit_c         = s2_hit_q && en_i && exec_perm_ok_i && !inv_all_i && !coh_inv_valid_i && !scrub_active_q;
            assign eff_lk_pc_c       = s2_pc_q;
            assign eff_lk_pc_hi_p1_c = s2_pc_hi_p1_q;
            assign eff_lk_sp_c       = s2_sp_q;
            assign eff_lk_ustate_c   = s2_ustate_q;
            assign eff_tos_res_en_c  = s2_tos_res_en_q;
            assign eff_tos_head_c    = s2_tos_head_q;
            assign eff_tos_nano_c    = s2_tos_nano_q;
            assign s2_lk_valid_c     = s2_lk_v_q;
            assign hit_hdr_store_w   = s2_hdr_q;
            assign hit_lane0_w       = s2_l0_q;
            assign hit_lane1_w       = s2_l1_q;
            assign hit_lane2_w       = s2_l2_q;
            assign hit_lane3_w       = s2_l3_q;
        end

        if (EMIT_W > 4) begin : g_behav_uoc_hi_lanes
            for (genvar gl = 4; gl < EMIT_W; gl = gl + 1) begin : g_hi_lane
                (* ram_style = "block" *) logic [UOP_W-1:0] lane_hi_mem_q [0:EFF_WAYS*SETS-1];

                always_ff @(posedge clk_i) begin : ff_behav_uoc_hi_sram_wr
                    if (do_rf_we_c) begin
                        lane_hi_mem_q[rf_slot_c] <= rf_lane_w_c[gl];
                    end
                end

                if (!SYNC_UOC_RD) begin : g_hi_comb_rd
                    assign hit_lane_w[gl] = any_hit_c ? lane_hi_mem_q[hit_slot_c] : {UOP_W{1'b0}};
                end else begin : g_hi_sync_rd
                    logic [UOP_W-1:0] s2_lhi_q;
                    always_ff @(posedge clk_i) begin : ff_sync_uoc_hi_data
                        if (any_hit_c && !lk_hold_i) begin
                            s2_lhi_q <= lane_hi_mem_q[hit_slot_c];
                        end
                    end
                    assign hit_lane_w[gl] = s2_lhi_q;
                end
            end
        end
    end else begin : g_ics55_uoc_sram
        // Official 8x (512-entry) / 16x (1024-entry) `ics55_ecos_sram_256x128_m4` hard SRAM binding
        // HARD_DATA_W = 493 <= 512 (with USTATE_TAG_EN=1, TOS_HDR_EN=1) -> 0 extra hard SRAM macros!
        localparam int unsigned HARD_DATA_W = HDR_STORE_W + 4 * UOP_W;
        logic                   s2_hit_q;
        logic                   s2_lk_v_q;
        logic [63:0]            s2_pc_q;
        logic [56:0]            s2_pc_hi_p1_q;
        logic [4:0]             s2_sp_q;
        logic [7:0]             s2_ustate_q;
        logic                   s2_tos_res_en_q;
        logic [2:0]             s2_tos_head_q;
        logic                   s2_tos_nano_q;
        logic                   same_bank_diff_slot_c;
        logic                   s1_hit_eff_c;
        logic [HARD_DATA_W-1:0] sram_rdata_w;

        assign same_bank_diff_slot_c = do_rf_we_c && (rf_slot_c[SLOT_W-1:8] == hit_slot_c[SLOT_W-1:8]) &&
                                       (rf_slot_c != hit_slot_c);
        assign s1_hit_eff_c          = any_hit_c && !same_bank_diff_slot_c;

        w4_chimera_uoc_sram_ics55 #(
            .ENTRIES (EFF_WAYS * SETS),
            .DATA_W  (HARD_DATA_W)
        ) u_uoc_sram (
            .clk_i   (clk_i),
            .rst_ni  (rst_n_i),
            .re_i    (s1_hit_eff_c && !lk_hold_i),
            .raddr_i (hit_slot_c),
            .rdata_o (sram_rdata_w),
            .we_i    (do_rf_we_c),
            .waddr_i (rf_slot_c),
            .wdata_i ({rf_hdr_store_c, rf_lane_w_c[3], rf_lane_w_c[2], rf_lane_w_c[1], rf_lane_w_c[0]})
        );

        always_ff @(posedge clk_i) begin : ff_ics55_uoc_u2
            if (!rst_n_i) begin
                s2_hit_q        <= 1'b0;
                s2_lk_v_q       <= 1'b0;
                s2_pc_q         <= 64'd0;
                s2_pc_hi_p1_q   <= 57'd0;
                s2_sp_q         <= 5'd0;
                s2_ustate_q     <= 8'd0;
                s2_tos_res_en_q <= 1'b0;
                s2_tos_head_q   <= 3'd0;
                s2_tos_nano_q   <= 1'b0;
            end else if (inv_all_i || coh_inv_valid_i || scrub_active_q || !en_i || !exec_perm_ok_i) begin
                s2_hit_q        <= 1'b0;
                s2_lk_v_q       <= 1'b0;
            end else if (!lk_hold_i) begin
                s2_hit_q        <= s1_hit_eff_c;
                s2_lk_v_q       <= en_i && lk_valid_i;
                s2_pc_q         <= lk_pc_i;
                s2_pc_hi_p1_q   <= lk_pc_i[63:7] + 57'd1;
                s2_sp_q         <= lk_sp_i;
                s2_ustate_q     <= lk_ustate_i;
                s2_tos_res_en_q <= lk_tos_resolve_en_i;
                s2_tos_head_q   <= lk_tos_head_i;
                s2_tos_nano_q   <= lk_tos_nano_i;
            end
        end

        assign eff_hit_c         = s2_hit_q && en_i && exec_perm_ok_i && !inv_all_i && !coh_inv_valid_i && !scrub_active_q;
        assign eff_lk_pc_c       = s2_pc_q;
        assign eff_lk_pc_hi_p1_c = s2_pc_hi_p1_q;
        assign eff_lk_sp_c       = s2_sp_q;
        assign eff_lk_ustate_c   = s2_ustate_q;
        assign eff_tos_res_en_c  = s2_tos_res_en_q;
        assign eff_tos_head_c    = s2_tos_head_q;
        assign eff_tos_nano_c    = s2_tos_nano_q;
        assign s2_lk_valid_c     = s2_lk_v_q;
        assign {hit_hdr_store_w, hit_lane3_w, hit_lane2_w, hit_lane1_w, hit_lane0_w} = sram_rdata_w;
    end

    assign hit_lane_w[0] = hit_lane0_w;
    assign hit_lane_w[1] = hit_lane1_w;
    assign hit_lane_w[2] = hit_lane2_w;
    assign hit_lane_w[3] = hit_lane3_w;

    // Parallel 8-bit carry-select fallthrough PC pre-compute (decoupled from late SRAM Q -> OOB path!)
    logic [6:0]  raw_gbytes_c;
    logic [7:0]  ft_lo8_c;
    logic [63:0] ft_pc_raw_c;

    assign raw_gbytes_c              = hit_hdr_w[44 +: 7];
    assign ft_lo8_c                  = {1'b0, eff_lk_pc_c[6:0]} + {1'b0, raw_gbytes_c};
    assign ft_pc_raw_c               = {ft_lo8_c[7] ? eff_lk_pc_hi_p1_c : eff_lk_pc_c[63:7], ft_lo8_c[6:0]};

    assign hit_br_lo_c               = hit_hdr_w[0 +: 32];
    assign raw_uop_v_c               = eff_hit_c ? hit_hdr_w[51 +: EMIT_W] : {EMIT_W{1'b0}};
    assign clean_hit_c               = eff_hit_c && !lk_any_oob_o;
    assign lk_hit_o                  = clean_hit_c;
    assign lk_raw_tag_hit_o          = eff_hit_c;
    // W25-Perf #688 Cone 3: Drive superblock header metadata from registered `eff_hit_c` (~1.8 ns SS)
    // rather than 4-lane post-SRAM `!lk_any_oob_o` (~10.75 ns SS); architectural consumers qualify with `lk_hit_o`.
    assign lk_tail_kind_o            = eff_hit_c ? hit_hdr_w[32 +: 3] : 3'd0;
    assign lk_sp_exit_o              = eff_hit_c ? hit_hdr_w[35 +: 5] : eff_lk_sp_c;
    assign lk_guest_ops_o            = eff_hit_c ? hit_hdr_w[40 +: 4] : 4'd0;
    assign lk_guest_bytes_o          = eff_hit_c ? raw_gbytes_c : 7'd0;
    assign lk_fallthrough_pc_o       = eff_hit_c ? ft_pc_raw_c : eff_lk_pc_c;
    assign lk_branch_tgt_pc_o        = eff_hit_c ? {eff_lk_pc_c[63:32], hit_br_lo_c} : 64'd0;
    assign lk_trace_br0_alt_pc_o     = eff_hit_c ? {eff_lk_pc_c[63:32], hit_hdr_w[HDR_BASE_W +: 32]} : 64'd0;
    assign lk_trace_br0_alt_sp_o     = eff_hit_c ? hit_hdr_w[(HDR_BASE_W + 32) +: 5] : eff_lk_sp_c;
    assign lk_trace_br0_pred_taken_o = eff_hit_c && hit_hdr_w[HDR_BASE_W + 37];
    assign lk_trace_br0_slot_o       = eff_hit_c ? hit_hdr_w[(HDR_BASE_W + 38) +: 2] : 2'd0;
    assign lk_trace_has_br0_o        = eff_hit_c && hit_hdr_w[HDR_BASE_W + 40];
    assign lk_canon_rat_o            = eff_hit_c && hit_hdr_w[HDR_BASE_W + 41];
    if (USTATE_TAG_EN) begin : g_ustate_exit_out
        assign lk_ustate_exit_o      = eff_hit_c ? hit_hdr_w[HDR_W +: 8] : eff_lk_ustate_c;
    end else begin : g_no_ustate_exit_out
        assign lk_ustate_exit_o      = 8'd0;
    end
    if (TOS_HDR_EN) begin : g_tos_hdr_out
        assign lk_tos_hdr_o          = eff_hit_c ? hit_hdr_store_w[HDR_EXT_W +: 12] : 12'd0;
    end else begin : g_no_tos_hdr_out
        assign lk_tos_hdr_o          = 12'd0;
    end

    // Chimera v3.2 (CO-P0-04): Purely symbolic ToS-relative token (`6'b111_xxx`) resolver
    // (strictly I09-clean: zero PRF/ROB/epoch stored in UOC!)
    function automatic logic [5:0] resolve_tos_tok(
        input logic [5:0] reg_id,
        input logic [2:0] head,
        input logic       is_nano
    );
        logic [2:0] eff_idx;
        if (reg_id[5:3] == 3'b111) begin
            eff_idx = head + reg_id[2:0];
            if (is_nano) begin
                return {4'b0111, eff_idx[1:0]};
            end else begin
                return {3'b011, eff_idx[2:0]};
            end
        end else begin
            return reg_id;
        end
    endfunction

    // Precompute CSR-stable upper-27b & low-6b per-msz thresholds from `linmem_limit_i`
    // in parallel with SRAM Q (Wave 27.3B timing-safe optimization of `#662`):
    //   - Eliminates the post-SRAM `msz_v` -> 6:1 x 33b mux IN SERIES BEFORE a 32b comparator!
    //   - Runs a 4-chunk parallel-prefix 26b upper compare directly off SRAM Q (`imm32[31:6]`)
    //     in parallel with a tiny 6:1 x 6b mux + 6b low compare (`imm32[5:0]`).
    //   - 0 cycles added, 100% formally proven bit-exact across all 2^99 inputs (`formal/w27_273b_uoc_equiv.sby`).
    logic             linmem_lim_fits33_c;
    logic [26:0]      lim_hi0_c;
    logic [26:0]      lim_hi1_c;
    logic [5:0]       lim_lt_sz_c;
    logic [5:0]       lim_borrow_c;
    logic [5:0]       lim_max_b32_c;
    logic [5:0][5:0]  lim_lo6_c;

    assign linmem_lim_fits33_c = !(|linmem_limit_i[63:33]);
    assign lim_hi0_c           = linmem_limit_i[32:6];
    assign lim_hi1_c           = linmem_limit_i[32:6] - 27'd1;
    assign lim_lt_sz_c[0]      = (linmem_limit_i[32:0] < 33'd1);
    assign lim_lt_sz_c[1]      = (linmem_limit_i[32:0] < 33'd2);
    assign lim_lt_sz_c[2]      = (linmem_limit_i[32:0] < 33'd4);
    assign lim_lt_sz_c[3]      = (linmem_limit_i[32:0] < 33'd8);
    assign lim_lt_sz_c[4]      = (linmem_limit_i[32:0] < 33'd16);
    assign lim_lt_sz_c[5]      = (linmem_limit_i[32:0] < 33'd32);
    assign lim_borrow_c[0]     = (linmem_limit_i[5:0]  < 6'd1);
    assign lim_borrow_c[1]     = (linmem_limit_i[5:0]  < 6'd2);
    assign lim_borrow_c[2]     = (linmem_limit_i[5:0]  < 6'd4);
    assign lim_borrow_c[3]     = (linmem_limit_i[5:0]  < 6'd8);
    assign lim_borrow_c[4]     = (linmem_limit_i[5:0]  < 6'd16);
    assign lim_borrow_c[5]     = (linmem_limit_i[5:0]  < 6'd32);
    for (genvar gm = 0; gm < 6; gm = gm + 1) begin : g_lim_lo6
        localparam logic [5:0] SZ6 = 6'(1 << gm);
        assign lim_lo6_c[gm]     = linmem_limit_i[5:0] - SZ6;
        assign lim_max_b32_c[gm] = lim_borrow_c[gm] ? lim_hi1_c[26] : lim_hi0_c[26];
    end

    always_comb begin : comb_unpack_and_guard
        logic [UOP_W-1:0]         u_v;
        logic [31:0]              imm32_v;
        logic [EMIT_W*32-1:0]     lane_imm32_v;
        logic [32:0]              lo_sum33_v;
        logic [63:0]              imm64_v;
        logic                     is_lm_v;
        logic                     is_guard_v;
        logic                     is_guard49_v;
        logic                     is_fold_csum_v;
        logic [2:0]               msz_v;
        logic                     lt_sz_v;
        logic                     brw_v;
        logic                     max_b32_v;
        logic [5:0]               lo_gt_m_v;
        logic                     gt3_v, eq3_v, gt2_v, eq2_v, gt1_v, eq1_v, gt0_v, eq0_v;
        logic                     hi_gt0_v;
        logic                     hi_eq0_v;
        logic                     hi_eq1_v;
        logic                     lo_gt_v;
        logic                     oob_cmp_v;
        logic                     oob_v;

        lk_uop_valid_o        = {EMIT_W{1'b0}};
        lk_uop_cls_o          = '0;
        lk_uop_dom_o          = '0;
        lk_uop_rd_o           = '0;
        lk_uop_rs1_o          = '0;
        lk_uop_rs2_o          = '0;
        lk_uop_rs3_o          = '0;
        lk_uop_op_o           = '0;
        lk_uop_msz_o          = '0;
        lk_uop_aux_o          = '0;
        lk_uop_use_imm_o      = '0;
        lk_uop_is_amo_o       = '0;
        lk_uop_amo_aq_o       = '0;
        lk_uop_amo_rl_o       = '0;
        lk_uop_is_linmem_o    = '0;
        lk_uop_bounds_ok_o    = '0;
        lk_uop_oob_o          = '0;
        lk_uop_flag0_o        = '0;
        lk_uop_flag1_o        = '0;
        lk_uop_ztso_o         = '0;
        lk_uop_wr_aux6_o      = '0;
        lk_uop_rd_aux6_o      = '0;
        lk_uop_ext_alu_o      = '0;
        lk_uop_macro_first_o  = '0;
        lk_uop_macro_last_o   = '0;
        lk_uop_store_auth_o   = '0;
        lk_uop_no_irq_o       = '0;
        lk_uop_pcoff_o        = '0;
        lk_uop_imm_o          = '0;
        lk_uop_is_guard_o     = '0;
        lk_uop_is_fold_csum_o = '0;
        lk_any_oob_o          = 1'b0;
        lk_oob_off_o          = 32'd0;
        lane_imm32_v          = '0;
        lo_sum33_v            = 33'd0;
        lt_sz_v               = 1'b0;
        brw_v                 = 1'b0;
        max_b32_v             = 1'b0;
        lo_gt_m_v             = 6'd0;
        gt3_v                 = 1'b0;
        eq3_v                 = 1'b0;
        gt2_v                 = 1'b0;
        eq2_v                 = 1'b0;
        gt1_v                 = 1'b0;
        eq1_v                 = 1'b0;
        gt0_v                 = 1'b0;
        eq0_v                 = 1'b0;
        hi_gt0_v              = 1'b0;
        hi_eq0_v              = 1'b0;
        hi_eq1_v              = 1'b0;
        lo_gt_v               = 1'b0;
        oob_cmp_v             = 1'b0;

        for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
            u_v                    = hit_lane_w[k];
            imm32_v                = u_v[0 +: 32];
            lane_imm32_v[k*32 +: 32] = imm32_v;
            is_lm_v         = u_v[38];
            msz_v           = u_v[43 +: 3];
            is_guard_v      = (u_v[72 +: 3] == 3'd0) && u_v[32] && u_v[39] && (u_v[46 +: 6] == 6'd59) &&
                              (u_v[80] || ((u_v[64 +: 6] == 6'd0) && (u_v[52 +: 6] == 6'd0))) && !is_lm_v;
            is_guard49_v    = is_guard_v && u_v[80];
            is_fold_csum_v  = (u_v[72 +: 3] == 3'd0) && u_v[32] && u_v[39] && (u_v[46 +: 6] == 6'd60) &&
                              !u_v[69] && (u_v[52 +: 6] == 6'd0) && !is_lm_v;
            // 4-chunk parallel-prefix 26b upper compare + pre-mux 6b low compare directly off SRAM Q
            // (`msz_v` drives ONLY a 4-bit 6:1 mux -> -6 gate levels (-30%) on `msz[2] -> lk_hit_o`!)
            gt3_v           = (imm32_v[31:25] >  lim_hi0_c[25:19]);
            eq3_v           = (imm32_v[31:25] == lim_hi0_c[25:19]);
            gt2_v           = (imm32_v[24:18] >  lim_hi0_c[18:12]);
            eq2_v           = (imm32_v[24:18] == lim_hi0_c[18:12]);
            gt1_v           = (imm32_v[17:12] >  lim_hi0_c[11:6]);
            eq1_v           = (imm32_v[17:12] == lim_hi0_c[11:6]);
            gt0_v           = (imm32_v[11:6]  >  lim_hi0_c[5:0]);
            eq0_v           = (imm32_v[11:6]  == lim_hi0_c[5:0]);
            hi_gt0_v        = !lim_hi0_c[26] && (gt3_v || (eq3_v && gt2_v) ||
                                                 (eq3_v && eq2_v && gt1_v) ||
                                                 (eq3_v && eq2_v && eq1_v && gt0_v));
            hi_eq0_v        = !lim_hi0_c[26] && eq3_v && eq2_v && eq1_v && eq0_v;
            hi_eq1_v        = !lim_hi1_c[26] && (imm32_v[31:6] == lim_hi1_c[25:0]);
            for (int unsigned gm = 0; gm < 6; gm = gm + 1) begin
                lo_gt_m_v[gm] = (imm32_v[5:0] > lim_lo6_c[gm]);
            end
            case (msz_v)
                3'd0:    begin lt_sz_v = lim_lt_sz_c[0]; brw_v = lim_borrow_c[0]; max_b32_v = lim_max_b32_c[0]; lo_gt_v = lo_gt_m_v[0]; end
                3'd1:    begin lt_sz_v = lim_lt_sz_c[1]; brw_v = lim_borrow_c[1]; max_b32_v = lim_max_b32_c[1]; lo_gt_v = lo_gt_m_v[1]; end
                3'd2:    begin lt_sz_v = lim_lt_sz_c[2]; brw_v = lim_borrow_c[2]; max_b32_v = lim_max_b32_c[2]; lo_gt_v = lo_gt_m_v[2]; end
                3'd3:    begin lt_sz_v = lim_lt_sz_c[3]; brw_v = lim_borrow_c[3]; max_b32_v = lim_max_b32_c[3]; lo_gt_v = lo_gt_m_v[3]; end
                3'd4:    begin lt_sz_v = lim_lt_sz_c[4]; brw_v = lim_borrow_c[4]; max_b32_v = lim_max_b32_c[4]; lo_gt_v = lo_gt_m_v[4]; end
                default: begin lt_sz_v = lim_lt_sz_c[5]; brw_v = lim_borrow_c[5]; max_b32_v = lim_max_b32_c[5]; lo_gt_v = lo_gt_m_v[5]; end
            endcase
            // Mathematically 100%-equivalent 0-adder post-SRAM I08 bounds check (W27.3B parallel-prefix)
            oob_cmp_v  = lt_sz_v || (!max_b32_v && (hi_gt0_v || (brw_v ? (hi_eq0_v || (hi_eq1_v && lo_gt_v)) : (hi_eq0_v && lo_gt_v))));
            oob_v      = !MUT_SKIP_BOUNDS && raw_uop_v_c[k] && is_lm_v && linmem_guard_en_i &&
                         (!linmem_en_i || (msz_v >= 3'd6) ||
                          (linmem_lim_fits33_c && oob_cmp_v));
            lo_sum33_v = {1'b0, linmem_base_i[31:0]} + {1'b0, imm32_v};
            if (is_guard49_v) begin
                imm64_v = {15'd0, u_v[75 +: 5], u_v[64 +: 6], u_v[52 +: 6], imm32_v};
            end else begin
                imm64_v = is_lm_v ? {(lo_sum33_v[32] ? linmem_base_hi_p1_c : linmem_base_i[63:32]), lo_sum33_v[31:0]}
                                  : {{32{imm32_v[31]}}, imm32_v};
            end

            lk_uop_oob_o[k]            = oob_v;
            lk_uop_bounds_ok_o[k]      = raw_uop_v_c[k] && is_lm_v && !oob_v;
            lk_uop_valid_o[k]          = raw_uop_v_c[k] && !oob_v;
            lk_uop_imm_o[k*64 +: 64]   = imm64_v;
            lk_uop_ext_alu_o[k]        = u_v[32];
            lk_uop_rd_aux6_o[k]        = u_v[33];
            lk_uop_wr_aux6_o[k]        = u_v[34];
            lk_uop_ztso_o[k]           = u_v[35] || (is_lm_v && ztso_en_i);
            lk_uop_flag1_o[k]          = u_v[36];
            lk_uop_flag0_o[k]          = u_v[37];
            lk_uop_is_linmem_o[k]      = is_lm_v;
            lk_uop_use_imm_o[k]        = u_v[39];
            lk_uop_aux_o[k*3 +: 3]     = u_v[40 +: 3];
            lk_uop_msz_o[k*3 +: 3]     = msz_v;
            lk_uop_op_o[k*6 +: 6]      = u_v[46 +: 6];
            lk_uop_rs2_o[k*6 +: 6]     = is_guard49_v ? 6'd0 :
                                         (eff_tos_res_en_c ? resolve_tos_tok(u_v[52 +: 6], eff_tos_head_c, eff_tos_nano_c)
                                                           : u_v[52 +: 6]);
            lk_uop_rs1_o[k*6 +: 6]     = eff_tos_res_en_c ? resolve_tos_tok(u_v[58 +: 6], eff_tos_head_c, eff_tos_nano_c)
                                                          : u_v[58 +: 6];
            lk_uop_rd_o[k*6 +: 6]      = is_guard49_v ? 6'd0 :
                                         (eff_tos_res_en_c ? resolve_tos_tok(u_v[64 +: 6], eff_tos_head_c, eff_tos_nano_c)
                                                           : u_v[64 +: 6]);
            lk_uop_dom_o[k*2 +: 2]     = u_v[70 +: 2];
            lk_uop_cls_o[k*3 +: 3]     = u_v[72 +: 3];
            lk_uop_rs3_o[k*6 +: 6]     = is_guard49_v ? 6'd0 :
                                         (eff_tos_res_en_c ? resolve_tos_tok(u_v[75 +: 6], eff_tos_head_c, eff_tos_nano_c)
                                                           : u_v[75 +: 6]);
            lk_uop_is_amo_o[k]         = u_v[81];
            lk_uop_amo_aq_o[k]         = u_v[82];
            lk_uop_amo_rl_o[k]         = u_v[83];
            lk_uop_macro_first_o[k]    = lk_uop_valid_o[k] && !u_v[85];
            lk_uop_macro_last_o[k]     = lk_uop_valid_o[k] && !u_v[86];
            // Strict I05 fail-closed read-side gate: mid-macro (!macro_last) NEVER authorizes store!
            lk_uop_store_auth_o[k]     = lk_uop_valid_o[k] && !u_v[86] &&
                                         (u_v[84] || (u_v[72 +: 3] == 3'd4));
            lk_uop_no_irq_o[k]         = lk_uop_valid_o[k] && u_v[87];
            lk_uop_pcoff_o[k*6 +: 6]   = lk_uop_valid_o[k] ? u_v[88 +: 6] : 6'd0;
            lk_uop_is_guard_o[k]       = lk_uop_valid_o[k] && is_guard_v;
            lk_uop_is_fold_csum_o[k]   = lk_uop_valid_o[k] && is_fold_csum_v;
        end

        lk_any_oob_o = |lk_uop_oob_o;
        for (int unsigned kp = EMIT_W; kp > 0; kp = kp - 1) begin
            if (lk_uop_oob_o[kp - 1]) begin
                lk_oob_off_o = lane_imm32_v[(kp - 1)*32 +: 32];
            end
        end
    end

    // Pack refill lane words (packing 49-bit `tag_guard_eq` descriptor into unused rd/rs2/rs3 bits)
    always_comb begin : comb_pack_rf
        logic [5:0] pk_rs3_v;
        logic [5:0] pk_rd_v;
        logic [5:0] pk_rs2_v;
        for (int unsigned k = 0; k < LANE_STORE_N; k = k + 1) begin
            if (k < EMIT_W) begin
                if (rf_is_guard49_c[k]) begin
                    pk_rs3_v = {1'b1, rf_uop_imm_i[k*64 + 44 +: 5]};
                    pk_rd_v  = rf_uop_imm_i[k*64 + 38 +: 6];
                    pk_rs2_v = rf_uop_imm_i[k*64 + 32 +: 6];
                end else begin
                    pk_rs3_v = rf_uop_rs3_i[k*6 +: 6];
                    pk_rd_v  = rf_uop_rd_i[k*6 +: 6];
                    pk_rs2_v = rf_uop_rs2_i[k*6 +: 6];
                end
                if (rf_raw_en_i) begin
                    rf_lane_w_c[k] = rf_raw_lanes_i[k*UOP_W +: UOP_W];
                end else begin
                    rf_lane_w_c[k] = {
                        rf_uop_pcoff_i[k*6 +: 6],
                        rf_uop_no_irq_i[k],
                        rf_uop_macro_cont_next_i[k],
                        rf_uop_macro_cont_prev_i[k],
                        rf_uop_store_auth_i[k],
                        rf_uop_amo_rl_i[k],
                        rf_uop_amo_aq_i[k],
                        rf_uop_is_amo_i[k],
                        pk_rs3_v,
                        rf_uop_cls_i[k*3 +: 3],
                        rf_uop_dom_i[k*2 +: 2],
                        pk_rd_v,
                        rf_uop_rs1_i[k*6 +: 6],
                        pk_rs2_v,
                        rf_uop_op_i[k*6 +: 6],
                        rf_uop_msz_i[k*3 +: 3],
                        rf_uop_aux_i[k*3 +: 3],
                        rf_uop_use_imm_i[k],
                        rf_uop_is_linmem_i[k],
                        rf_uop_flag0_i[k],
                        rf_uop_flag1_i[k],
                        rf_uop_ztso_i[k],
                        rf_uop_wr_aux6_i[k],
                        rf_uop_rd_aux6_i[k],
                        rf_uop_ext_alu_i[k],
                        rf_imm_packed_c[k*32 +: 32]
                    };
                end
            end else begin
                rf_lane_w_c[k] = '0;
            end
        end
    end

    logic [HDR_W-1:0] rf_hdr_base_c;
    assign rf_hdr_base_c = {
        rf_canon_rat_i,
        rf_trace_has_br0_i,
        rf_trace_br0_slot_i,
        rf_trace_br0_pred_taken_i,
        rf_trace_br0_alt_sp_i,
        rf_trace_br0_alt_pc_i[31:0],
        rf_uop_valid_i,
        rf_guest_bytes_i,
        rf_guest_ops_i,
        rf_sp_exit_i,
        rf_tail_kind_i,
        rf_branch_tgt_pc_i[31:0]
    };
    if (USTATE_TAG_EN) begin : g_rf_hdr_ustate
        assign rf_hdr_c = rf_raw_en_i ? rf_raw_hdr_i : {rf_ustate_exit_i, rf_hdr_base_c};
    end else begin : g_rf_hdr_no_ustate
        assign rf_hdr_c = rf_raw_en_i ? rf_raw_hdr_i : rf_hdr_base_c;
    end
    if (TOS_HDR_EN) begin : g_rf_hdr_tos
        assign rf_hdr_store_c = {rf_tos_hdr_i, rf_hdr_c};
    end else begin : g_rf_hdr_no_tos
        assign rf_hdr_store_c = rf_hdr_c;
    end

    // Export committed cold-refill payload (packed identical to SRAM banks) for inclusive L2-UOC spill
    assign rf_commit_valid_o   = do_rf_we_c && !rf_raw_en_i;
    assign rf_commit_written_o = do_rf_we_c;
    assign rf_commit_hdr_o     = rf_hdr_c;
    assign rf_commit_cl_meta_o = 3'(rf_cl_meta_c);
    for (genvar gcl = 0; gcl < EMIT_W; gcl = gcl + 1) begin : g_rf_commit_lanes
        assign rf_commit_lanes_o[gcl*UOP_W +: UOP_W] = rf_lane_w_c[gcl];
    end

    // -------------------------------------------------------------------------
    // Hardware 4-Window Call-Frame Stack (Optional via `CALL_STACK_EN`; elides
    // 2,208 dead FFs when unused inside `mosaic_core`, preserves bit-exact
    // behavior for standalone `CALL_STACK_EN=1` benches).
    // -------------------------------------------------------------------------
    if (CALL_STACK_EN) begin : g_call_stack_on
        (* ram_style = "block" *) logic [68:0] cframe_mem_q [0:CALL_DEPTH-1]; // {caller_sp[4:0], ret_pc[63:0]}
        logic [5:0]        call_depth_q;
        logic [2:0]        call_win_q;
        logic [CALL_W-1:0] pop_idx_c;
        logic [68:0]       pop_entry_c;
        logic              do_call_push_c;
        logic              do_call_pop_c;

        assign pop_idx_c         = (call_depth_q > 6'd0) ? CALL_W'(call_depth_q - 6'd1) : {CALL_W{1'b0}};
        assign pop_entry_c       = cframe_mem_q[pop_idx_c];
        assign call_ret_pc_o     = pop_entry_c[63:0];
        assign call_caller_sp_o  = pop_entry_c[68:64];
        assign call_win_id_o     = call_win_q;
        assign call_depth_o      = call_depth_q;
        assign do_call_push_c    = en_i && !inv_all_i && call_push_i && !call_pop_i;
        assign do_call_pop_c     = en_i && !inv_all_i && call_pop_i  && !call_push_i;
        assign frame_spill_req_o = do_call_push_c && (call_depth_q >= 6'(FRAME_WIN));
        assign frame_fill_req_o  = do_call_pop_c  && (call_depth_q >  6'(FRAME_WIN));

        always_ff @(posedge clk_i) begin : ff_uop_cframe_sram
            if (do_call_push_c && (call_depth_q < 6'(CALL_DEPTH))) begin
                cframe_mem_q[CALL_W'(call_depth_q)] <= {call_caller_sp_i, call_ret_pc_i};
            end
        end

        always_ff @(posedge clk_i) begin : ff_call_stack_ctrl
            if (!rst_n_i) begin
                call_depth_q <= 6'd0;
                call_win_q   <= 3'd0;
            end else if (inv_all_i || (do_rf_we_c && !ctx_match_rf_c)) begin
                call_depth_q <= 6'd0;
                call_win_q   <= 3'd0;
            end else if (do_call_push_c && (call_depth_q < 6'(CALL_DEPTH))) begin
                call_depth_q <= call_depth_q + 6'd1;
                call_win_q   <= (call_win_q == 3'(FRAME_WIN - 1)) ? 3'd0 : (call_win_q + 3'd1);
            end else if (do_call_pop_c && (call_depth_q > 6'd0)) begin
                call_depth_q <= call_depth_q - 6'd1;
                call_win_q   <= (call_win_q == 3'd0) ? 3'(FRAME_WIN - 1) : (call_win_q - 3'd1);
            end
        end
    end else begin : g_call_stack_off
        /* verilator lint_off UNUSEDSIGNAL */
        logic unused_call_ports_c;
        assign unused_call_ports_c = call_push_i ^ call_pop_i ^ (^call_ret_pc_i) ^ (^call_caller_sp_i);
        /* verilator lint_on UNUSEDSIGNAL */
        assign call_ret_pc_o     = 64'd0;
        assign call_caller_sp_o  = 5'd0;
        assign call_win_id_o     = 3'd0;
        assign call_depth_o      = 6'd0;
        assign frame_spill_req_o = 1'b0;
        assign frame_fill_req_o  = 1'b0;
    end

    // -------------------------------------------------------------------------
    // Control, Context, Valid Bitvector & Telemetry Counters
    // -------------------------------------------------------------------------
    logic [31:0] hit_ctr_q, miss_ctr_q, fill_ctr_q, inv_ctr_q;
    logic        uc_hit_inc_q, uc_miss_inc_q;
    // Keep pre-incremented fill counter independent of do_rf_we_c so do_rf_we_c only
    // drives a single 2:1 mux stage (0-cycle telemetry latency, 0 carry-chain coupling!)
    (* keep = "true" *) logic [31:0] fill_ctr_p1_c;
    assign fill_ctr_p1_c   = fill_ctr_q + 32'd1;
    assign o_uc_hit_ctr_o  = hit_ctr_q;
    assign o_uc_miss_ctr_o = miss_ctr_q;
    assign o_uc_fill_ctr_o = fill_ctr_q;
    assign o_uc_inv_ctr_o  = inv_ctr_q;

    always_ff @(posedge clk_i) begin : ff_ctrl
        if (!rst_n_i) begin
            for (int unsigned bi = 0; bi < NBANKS; bi = bi + 1) begin
                ctx_valid_q[bi]        <= 1'b0;
                ctx_mode_key_q[bi]     <= 8'd0;
                ctx_vmid_q[bi]         <= {VMID_W{1'b0}};
                ctx_asid_q[bi]         <= 16'd0;
                ctx_pack_hash_q[bi]    <= 32'd0;
                ctx_decode_epoch_q[bi] <= 8'd0;
                ctx_patch_epoch_q[bi]  <= 8'd0;
                ctx_code_gen_q[bi]     <= 16'd0;
                ctx_va_hi_q[bi]        <= 32'd0;
            end
            valid_q            <= {(EFF_WAYS*SETS){1'b0}};
            line_bank_q        <= {(EFF_WAYS*SETS){1'b0}};
            rr_way_q           <= {(SETS*WAY_W){1'b0}};
            scrub_active_q     <= 1'b0;
            scrub_set_q        <= {SET_W{1'b0}};
            scrub_cl0_q        <= 6'd0;
            scrub_has_cl1_q    <= 1'b0;
            scrub_cl1_q        <= 6'd0;
            hit_ctr_q          <= 32'd0;
            miss_ctr_q         <= 32'd0;
            fill_ctr_q         <= 32'd0;
            inv_ctr_q          <= 32'd0;
            uc_hit_inc_q       <= 1'b0;
            uc_miss_inc_q      <= 1'b0;
        end else begin
            if (COLD_SHADOW_BANK_EN && switch_bank_v_i && ctx_valid_q[sw_b_c]) begin
                ctx_decode_epoch_q[sw_b_c] <= switch_new_epoch_i;
            end

            if (inv_all_i || (coh_inv_valid_i && (coh_inv_all_i || scrub_active_q))) begin
                // Strict I13/I15: 1-cycle flash-invalidate on inv_all, coh_inv_all, or nested SMC during scrub!
                valid_q        <= {(EFF_WAYS*SETS){1'b0}};
                scrub_active_q <= 1'b0;
                inv_ctr_q      <= inv_ctr_q + 32'd1;
            end else if (coh_inv_valid_i && !coh_inv_all_i && !scrub_active_q) begin
                // W4 v2.7.1: Launch 0-extra-SRAM 256-cycle parallel 4-way selective 64B-CL scrub
                // (0 cycles if UOC has zero valid entries!).
                logic [EFF_WAYS*SETS-1:0] sel_start_valid_v;
                sel_start_valid_v = valid_q;
                if (COLD_SHADOW_BANK_EN && bank_scrub_v_i) begin
                    sel_start_valid_v      = sel_start_valid_v & ({(EFF_WAYS*SETS){bank_scrub_id_i}} ^ line_bank_q);
                    ctx_valid_q[scrub_b_c] <= 1'b0;
                end
                valid_q   <= sel_start_valid_v;
                inv_ctr_q <= inv_ctr_q + 32'd1;
                if (|sel_start_valid_v) begin
                    scrub_active_q  <= 1'b1;
                    scrub_set_q     <= {SET_W{1'b0}};
                    scrub_cl0_q     <= coh_inv_pc_i[11:6];
                    scrub_has_cl1_q <= coh_inv_has_cl1_i;
                    scrub_cl1_q     <= coh_inv_cl1_i;
                end
            end else begin
                logic [EFF_WAYS*SETS-1:0] next_valid_v;
                next_valid_v = valid_q;
                if (COLD_SHADOW_BANK_EN && bank_scrub_v_i) begin
                    // 1-cycle selective invalidation of overwritten shadow bank ONLY!
                    next_valid_v           = next_valid_v & ({(EFF_WAYS*SETS){bank_scrub_id_i}} ^ line_bank_q);
                    ctx_valid_q[scrub_b_c] <= 1'b0;
                end
                if (scrub_active_q) begin
                    for (int unsigned sw = 0; sw < EFF_WAYS; sw = sw + 1) begin
                        logic [5:0] scl_v, scl_p1_v;
                        logic       ssp_v, m0_v, m1_v;
                        scl_v    = way_scrub_cl_w[sw];
                        scl_p1_v = scl_v + 6'd1;
                        ssp_v    = way_scrub_spans_w[sw];
                        m0_v     = (scl_v == scrub_cl0_q) ||
                                   (!MUT_SKIP_SPANS_NEXT_CL && ssp_v && (scl_p1_v == scrub_cl0_q));
                        m1_v     = scrub_has_cl1_q &&
                                   ((scl_v == scrub_cl1_q) ||
                                    (!MUT_SKIP_SPANS_NEXT_CL && ssp_v && (scl_p1_v == scrub_cl1_q)));
                        if (m0_v || m1_v) begin
                            next_valid_v[SLOT_W'(sw * SETS) + SLOT_W'(scrub_set_q)] = 1'b0;
                        end
                    end
                    if (scrub_set_q == SET_W'(SETS - 1)) begin
                        scrub_active_q <= 1'b0;
                    end else begin
                        scrub_set_q <= scrub_set_q + SET_W'(1);
                    end
                end else if (do_rf_we_c) begin
                    if (!ctx_match_rf_c) begin
                        if (COLD_SHADOW_BANK_EN) begin
                            next_valid_v = next_valid_v & ({(EFF_WAYS*SETS){active_bank_i}} ^ line_bank_q);
                        end else begin
                            next_valid_v = {(EFF_WAYS*SETS){1'b0}};
                        end
                        ctx_valid_q[act_b_c]        <= 1'b1;
                        ctx_mode_key_q[act_b_c]     <= mode_key_i;
                        ctx_vmid_q[act_b_c]         <= vmid_i;
                        ctx_asid_q[act_b_c]         <= asid_i;
                        ctx_pack_hash_q[act_b_c]    <= pack_hash_i;
                        ctx_decode_epoch_q[act_b_c] <= decode_epoch_i;
                        ctx_patch_epoch_q[act_b_c]  <= patch_epoch_i;
                        ctx_code_gen_q[act_b_c]     <= code_gen_i;
                        ctx_va_hi_q[act_b_c]        <= rf_pc_i[63:32];
                    end
                    next_valid_v[rf_slot_c] = 1'b1;
                    line_bank_q[rf_slot_c]  <= COLD_SHADOW_BANK_EN ? active_bank_i : 1'b0;
                    if (EFF_WAYS > 1) begin
                        rr_way_q[rf_set_c*WAY_W +: WAY_W] <= (rf_way_c == WAY_W'(EFF_WAYS - 1))
                                                             ? {WAY_W{1'b0}} : (rf_way_c + WAY_W'(1));
                    end
                    fill_ctr_q <= fill_ctr_p1_c;
                end
                valid_q <= next_valid_v;
            end

            if (SYNC_UOC_RD) begin
                // Decouple late SRAM Q -> clean_hit_c from 32-bit telemetry adders by 1 cycle
                uc_hit_inc_q  <= s2_lk_valid_c && !lk_hold_i && clean_hit_c;
                uc_miss_inc_q <= s2_lk_valid_c && !lk_hold_i && !clean_hit_c;
                if (uc_hit_inc_q)  hit_ctr_q  <= hit_ctr_q + 32'd1;
                if (uc_miss_inc_q) miss_ctr_q <= miss_ctr_q + 32'd1;
            end else begin
                uc_hit_inc_q  <= 1'b0;
                uc_miss_inc_q <= 1'b0;
                if (en_i && lk_valid_i && !lk_hold_i) begin
                    if (clean_hit_c) hit_ctr_q  <= hit_ctr_q + 32'd1;
                    else             miss_ctr_q <= miss_ctr_q + 32'd1;
                end
            end
        end
    end

`ifdef FORMAL
    assign f_do_rf_we_o         = do_rf_we_c;
    assign f_ctx_match_rf_o     = ctx_match_rf_c;
    assign f_ctx_valid_o        = ctx_valid_q[act_b_c];
    assign f_ctx_mode_key_o     = ctx_mode_key_q[act_b_c];
    assign f_ctx_vmid_o         = ctx_vmid_q[act_b_c];
    assign f_ctx_asid_o         = ctx_asid_q[act_b_c];
    assign f_ctx_pack_hash_o    = ctx_pack_hash_q[act_b_c];
    assign f_ctx_decode_epoch_o = ctx_decode_epoch_q[act_b_c];
    assign f_ctx_code_gen_o     = ctx_code_gen_q[act_b_c];
    assign f_ctx_va_hi_o        = ctx_va_hi_q[act_b_c];
    assign f_valid_any_o        = |valid_q;
    assign f_raw_uop_v_o        = raw_uop_v_c;
    for (genvar gf = 0; gf < EMIT_W; gf = gf + 1) begin : g_f_hit_imm32
        assign f_hit_imm32_o[gf*32 +: 32] = hit_lane_w[gf][31:0];
    end
    assign f_rf_way_o           = rf_way_c;
    assign f_tag_sram_re_o      = tag_sram_re_c;
    assign f_valid_vec_o        = valid_q;
`endif

endmodule
