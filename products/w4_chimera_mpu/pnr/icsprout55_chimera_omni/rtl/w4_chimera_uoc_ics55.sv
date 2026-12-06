// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w4_chimera_uoc_ics55.sv -- Phase 1 Diagnostic Hard-SRAM Wrapper for Frozen
// `0aa384cc` `mosaic_chimera_uop_cache` (Macro 3 `uop_cache_512` Sub-Macro PnR)
// ============================================================================
// NOTE: Phase 1 standalone Macro-3 physical diagnostic wrapper ONLY. Phase 2
// full-frontend PnR (`run_chimera_omni_top_pnr.py`) synthesizes merged
// `rtl/core/` + `products/w4_chimera_mpu/nodes/icsprout55/w4_chimera_sram_ics55.sv`
// directly (including Wave 25 `USTATE_TAG_EN` & Stage-2 timing closure).
//
// Maps the synchronous post-fold superblock payload & header storage
// (`hdr_mem_q` + `lane0..3_mem_q`, 445b/entry, `SYNC_UOC_RD = 1`) cleanly onto
// official `ics55_ecos_sram_256x128_m4` single-port 1RW hard SRAM macros:
//   * `ENTRIES = 512, WAYS = 4` (Chimera-Mainline): `2` banks x `4` 128b slices
//     = **8 x `ics55_ecos_sram_256x128_m4`** hard macros (32 KiB raw capacity,
//     0.2658 mm^2 bare macro area).
//   * `ENTRIES = 256, WAYS = 4`: `1` bank x `4` 128b slices
//     = **4 x `ics55_ecos_sram_256x128_m4`** hard macros (0.1329 mm^2 bare).
//   * Eliminates `s2_hdr_q` and `s2_l0..3_q` wrapper FFs: the synchronous `Q`
//     register internal to `ics55_ecos_sram_256x128_m4` IS the Stage-2 output
//     latch (`CEB=1` on hold/idle cleanly preserves `Q`, and refill writes to
//     `s2_bank_q` are suppressed while `lk_hold_i && s2_hit_q` so held `Q` is
//     never write-clobbered).
//   * Preserves exact `0aa384cc` context isolation, 4-way skewed-XOR tags,
//     66-bit live wrap-safe bounds guard (I08), 4-window C-frame stack, and
//     per-bank write-priority 1RW arbitration.
// ============================================================================

`resetall
`default_nettype none

module w4_chimera_uoc_ics55 #(
    parameter int unsigned ENTRIES         = 512,
    parameter int unsigned WAYS            = 4,
    parameter int unsigned EMIT_W          = 4,
    parameter int unsigned CALL_DEPTH      = 32,
    parameter int unsigned FRAME_WIN       = 4,
    parameter bit          SKEWED_XOR_WAYS = 1'b1,
    parameter bit          SYNC_UOC_RD     = 1'b1,
    parameter int unsigned VMID_W          = 8
) (
    input  logic                            clk_i,
    input  logic                            rst_n_i,

    // Context & Security Isolation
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

    // Live Linear-Memory Sandbox Bounds (I08)
    input  logic                            linmem_en_i,
    input  logic [63:0]                     linmem_base_i,
    input  logic [63:0]                     linmem_limit_i,

    // Coherent Invalidation
    input  logic                            inv_all_i,
    input  logic                            coh_inv_valid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]                     coh_inv_pc_i,
    /* verilator lint_on UNUSEDSIGNAL */

    // Lookup Port
    input  logic                            lk_valid_i,
    input  logic [63:0]                     lk_pc_i,
    input  logic [4:0]                      lk_sp_i,
    input  logic                            lk_canon_rat_ok_i    = 1'b1,
    input  logic [WAYS-1:0]                 uoc_way_lock_mask_i  = '0,
    input  logic                            lk_hold_i            = 1'b0,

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
    output logic [EMIT_W*64-1:0]            lk_uop_imm_o,

    // Superblock & 2-Branch Trace Metadata
    output logic [6:0]                      lk_guest_bytes_o,
    output logic [3:0]                      lk_guest_ops_o,
    output logic [4:0]                      lk_sp_exit_o,
    output logic [2:0]                      lk_tail_kind_o,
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

    // Refill Port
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
    input  logic [EMIT_W*6-1:0]             rf_uop_rs3_i              = '0,
    input  logic [EMIT_W*6-1:0]             rf_uop_op_i,
    input  logic [EMIT_W*3-1:0]             rf_uop_msz_i,
    input  logic [EMIT_W*3-1:0]             rf_uop_aux_i,
    input  logic [EMIT_W-1:0]               rf_uop_use_imm_i,
    input  logic [EMIT_W-1:0]               rf_uop_is_amo_i           = '0,
    input  logic [EMIT_W-1:0]               rf_uop_amo_aq_i           = '0,
    input  logic [EMIT_W-1:0]               rf_uop_amo_rl_i           = '0,
    input  logic [EMIT_W-1:0]               rf_uop_is_linmem_i,
    input  logic [EMIT_W-1:0]               rf_uop_flag0_i,
    input  logic [EMIT_W-1:0]               rf_uop_flag1_i,
    input  logic [EMIT_W-1:0]               rf_uop_ztso_i,
    input  logic [EMIT_W-1:0]               rf_uop_wr_aux6_i,
    input  logic [EMIT_W-1:0]               rf_uop_rd_aux6_i,
    input  logic [EMIT_W-1:0]               rf_uop_ext_alu_i,
    input  logic [EMIT_W-1:0]               rf_uop_store_auth_i       = '0,
    input  logic [EMIT_W-1:0]               rf_uop_macro_cont_prev_i  = '0,
    input  logic [EMIT_W-1:0]               rf_uop_macro_cont_next_i  = '0,
    input  logic [EMIT_W*64-1:0]            rf_uop_imm_i,
    input  logic                            rf_imm_prechecked_i       = 1'b0,
    input  logic                            rf_imm_pre_ok_i           = 1'b0,
    input  logic [EMIT_W*32-1:0]            rf_imm_pre_packed_i       = '0,

    // Hardware 4-Window Call-Frame Stack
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
);

    localparam int unsigned EFF_WAYS   = (WAYS < 1) ? 1 : WAYS;
    localparam int unsigned SETS       = (ENTRIES / EFF_WAYS < 1) ? 1 : (ENTRIES / EFF_WAYS);
    localparam int unsigned SET_W      = (SETS <= 1) ? 1 : $clog2(SETS);
    localparam int unsigned WAY_W      = (EFF_WAYS <= 1) ? 1 : $clog2(EFF_WAYS);
    localparam int unsigned TAG_PC_LO  = SET_W;
    localparam int unsigned TAG_PC_W   = 32 - TAG_PC_LO;
    localparam int unsigned TAG_W      = TAG_PC_W + 5;
    localparam int unsigned HDR_BASE_W = EMIT_W + 7 + 4 + 5 + 3 + 32;
    localparam int unsigned HDR_W      = HDR_BASE_W + 42;
    localparam int unsigned UOP_W      = 6 + 6 + 3 + 2 + 6 + 6 + 6 + 6 + 3 + 3 + 8 + 32; // 87b
    localparam int unsigned SLOT_W     = (ENTRIES <= 1) ? 1 : $clog2(ENTRIES);
    localparam int unsigned CALL_W     = (CALL_DEPTH <= 1) ? 1 : $clog2(CALL_DEPTH);
    localparam int unsigned NUM_BANKS  = (ENTRIES <= 256) ? 1 : ((ENTRIES + 255) / 256);
    localparam int unsigned BANK_W     = (NUM_BANKS <= 1) ? 1 : $clog2(NUM_BANKS);

    if ((ENTRIES != 256 && ENTRIES != 512) || (EMIT_W != 4) || !SYNC_UOC_RD) begin : g_bad_cfg
        w4_chimera_uoc_ics55_unsupported_config u_bad_cfg ();
    end

    // Shared Context Bank
    logic        ctx_valid_q;
    logic [7:0]  ctx_mode_key_q;
    logic [VMID_W-1:0] ctx_vmid_q;
    logic [15:0] ctx_asid_q;
    logic [31:0] ctx_pack_hash_q;
    logic [7:0]  ctx_decode_epoch_q;
    logic [15:0] ctx_code_gen_q;
    logic [31:0] ctx_va_hi_q;

    logic [EFF_WAYS*SETS-1:0] valid_q;
    logic [SETS*WAY_W-1:0]    rr_way_q;

    function automatic logic [SET_W-1:0] skewed_set_hash(
        input logic [31:0] pc32_i,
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
                3:       skew_v = pc32_i[(TAG_PC_LO + 6) +: SET_W];
                default: skew_v = {SET_W{1'b0}};
            endcase
        end
        skewed_set_hash = base_v ^ skew_v;
    endfunction

    logic [SET_W-1:0]    lk_set_c;
    logic [SET_W-1:0]    rf_set_c;
    logic [SET_W-1:0]    lk_way_set_c [0:EFF_WAYS-1];
    logic [SET_W-1:0]    rf_way_set_c [0:EFF_WAYS-1];
    logic [SET_W-1:0]    tag_rd_set_w [0:EFF_WAYS-1];
    logic                tag_rd_conflict_c;
    logic [TAG_W-1:0]    lk_tag_c;
    logic [TAG_W-1:0]    rf_tag_c;
    logic [TAG_W-1:0]    way_tag_rd_w [0:EFF_WAYS-1];
    logic                ctx_match_lk_c;
    logic                ctx_match_rf_c;
    logic                rf_imm_s32_ok_c;
    logic                do_rf_we_c;
    logic [EFF_WAYS-1:0] way_hit_c;
    logic                any_hit_c;
    logic [WAY_W-1:0]    rf_way_c;
    logic [SLOT_W-1:0]   hit_slot_c;
    logic [SLOT_W-1:0]   rf_slot_c;

    assign lk_set_c = lk_pc_i[SET_W-1:0] ^ lk_pc_i[SET_W+1:2];
    assign rf_set_c = rf_pc_i[SET_W-1:0] ^ rf_pc_i[SET_W+1:2];
    for (genvar gs = 0; gs < EFF_WAYS; gs = gs + 1) begin : g_way_sets
        assign lk_way_set_c[gs] = skewed_set_hash(lk_pc_i[31:0], gs);
        assign rf_way_set_c[gs] = skewed_set_hash(rf_pc_i[31:0], gs);
        assign tag_rd_set_w[gs] = rf_valid_i ? rf_way_set_c[gs] : lk_way_set_c[gs];
    end
    assign tag_rd_conflict_c = rf_valid_i && ((rf_set_c != lk_set_c) ||
                               (SKEWED_XOR_WAYS && (rf_pc_i[31:TAG_PC_LO] != lk_pc_i[31:TAG_PC_LO])));
    assign lk_tag_c = {lk_pc_i[31:TAG_PC_LO], (stack_rat_en_i ? lk_sp_i : 5'd0)};
    assign rf_tag_c = {rf_pc_i[31:TAG_PC_LO], (stack_rat_en_i ? rf_sp_entry_i : 5'd0)};

    assign ctx_match_lk_c = ctx_valid_q &&
                            (mode_key_i     == ctx_mode_key_q) &&
                            (vmid_i         == ctx_vmid_q) &&
                            (asid_i         == ctx_asid_q) &&
                            (pack_hash_i    == ctx_pack_hash_q) &&
                            (decode_epoch_i == ctx_decode_epoch_q) &&
                            (code_gen_i     == ctx_code_gen_q) &&
                            (lk_pc_i[63:32] == ctx_va_hi_q);

    assign ctx_match_rf_c = ctx_valid_q &&
                            (mode_key_i     == ctx_mode_key_q) &&
                            (vmid_i         == ctx_vmid_q) &&
                            (asid_i         == ctx_asid_q) &&
                            (pack_hash_i    == ctx_pack_hash_q) &&
                            (decode_epoch_i == ctx_decode_epoch_q) &&
                            (code_gen_i     == ctx_code_gen_q) &&
                            (rf_pc_i[63:32] == ctx_va_hi_q);

    logic [EMIT_W*32-1:0] rf_imm_packed_c;
    logic                 rf_has_br_tgt_c;
    logic [31:0]          linmem_base_hi_p1_c;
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
                    end else if (raw_imm_v[63:31] != {33{raw_imm_v[31]}}) begin
                        ok_v = 1'b0;
                    end
                end
            end
        end
        rf_imm_s32_ok_c = ok_v &&
                          (!rf_has_br_tgt_c || (rf_branch_tgt_pc_i[63:32] == rf_pc_i[63:32])) &&
                          (!rf_trace_has_br0_i || (rf_trace_br0_alt_pc_i[63:32] == rf_pc_i[63:32]));
    end

    logic [EFF_WAYS-1:0] eff_way_lock_c;
    logic                rf_has_unlocked_way_c;
    logic                rf_locked_tag_hit_c;
    logic                locked_valid_any_c;
    logic                tag_sram_re_c;

    assign eff_way_lock_c        = uoc_way_lock_mask_i[EFF_WAYS-1:0];
    assign rf_has_unlocked_way_c = |(~eff_way_lock_c);
    assign tag_sram_re_c         = en_i && (lk_valid_i || rf_valid_i);

    always_comb begin : comb_locked_valid_any
        locked_valid_any_c = 1'b0;
        for (int unsigned w = 0; w < EFF_WAYS; w = w + 1) begin
            if (eff_way_lock_c[w] && (|valid_q[w*SETS +: SETS])) begin
                locked_valid_any_c = 1'b1;
            end
        end
    end

    logic                s2_hit_q;
    logic [BANK_W-1:0]   s2_bank_q;

    // Suppress refill write while Stage-2 hit output is held (`lk_hold_i && s2_hit_q`)
    // so `ics55_ecos_sram_256x128_m4` latched `Q` is never write-clobbered (#641).
    assign do_rf_we_c = en_i && exec_perm_ok_i && rf_valid_i && rf_imm_s32_ok_c &&
                        !inv_all_i && !coh_inv_valid_i &&
                        !(lk_hold_i && s2_hit_q) &&
                        rf_has_unlocked_way_c && !rf_locked_tag_hit_c &&
                        !(!ctx_match_rf_c && locked_valid_any_c);

    // Per-way 1R1W Tag Arrays (identical to 0aa384cc async-read tags -> exposes real 55nm cost/slack)
    for (genvar gw = 0; gw < EFF_WAYS; gw = gw + 1) begin : g_uoc_tag_way
        (* ram_style = "block" *) logic [TAG_W-1:0] way_tag_mem_q [0:SETS-1];
        logic             way_we_c;
        logic             way_tag_re_c;
        logic [SET_W-1:0] way_tag_raddr_c;

        assign way_we_c         = do_rf_we_c && (rf_way_c == WAY_W'(gw));
        assign way_tag_re_c     = tag_sram_re_c;
        assign way_tag_raddr_c  = way_tag_re_c ? tag_rd_set_w[gw] : {SET_W{1'b0}};

        always_ff @(posedge clk_i) begin : ff_way_tag_sram
            if (way_we_c) begin
                way_tag_mem_q[rf_way_set_c[gw]] <= rf_tag_c;
            end
        end

        assign way_tag_rd_w[gw] = way_tag_re_c ? way_tag_mem_q[way_tag_raddr_c] : {TAG_W{1'b0}};
    end

    logic canon_lk_ok_c;
    assign canon_lk_ok_c = !stack_rat_en_i || lk_canon_rat_ok_i;

    always_comb begin : comb_way_probe
        logic [SLOT_W-1:0] s_idx_v;
        way_hit_c  = {EFF_WAYS{1'b0}};
        hit_slot_c = {SLOT_W{1'b0}};
        for (int unsigned w = 0; w < EFF_WAYS; w = w + 1) begin
            s_idx_v = SLOT_W'(w * SETS) + SLOT_W'(lk_way_set_c[w]);
            if (en_i && exec_perm_ok_i && lk_valid_i && ctx_match_lk_c && canon_lk_ok_c &&
                !inv_all_i && !coh_inv_valid_i && !tag_rd_conflict_c &&
                valid_q[s_idx_v] && (way_tag_rd_w[w] == lk_tag_c)) begin
                way_hit_c[w] = 1'b1;
                hit_slot_c   = s_idx_v;
            end
        end
        any_hit_c = |way_hit_c;
    end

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
            if (!found_v && ctx_match_rf_c && valid_q[s_idx_v] && (way_tag_rd_w[w] == rf_tag_c)) begin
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
            if (!found_v && !eff_way_lock_c[w] && (!ctx_match_rf_c || !valid_q[s_idx_v])) begin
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

    // Pack refill header & 4 lane words into single 512-bit row (445 used bits)
    logic [UOP_W-1:0] rf_lane_w_c [0:3];
    always_comb begin : comb_pack_rf
        for (int unsigned k = 0; k < 4; k = k + 1) begin
            rf_lane_w_c[k] = {
                rf_uop_macro_cont_next_i[k],
                rf_uop_macro_cont_prev_i[k],
                rf_uop_store_auth_i[k],
                rf_uop_amo_rl_i[k],
                rf_uop_amo_aq_i[k],
                rf_uop_is_amo_i[k],
                rf_uop_rs3_i[k*6 +: 6],
                rf_uop_cls_i[k*3 +: 3],
                rf_uop_dom_i[k*2 +: 2],
                rf_uop_rd_i[k*6 +: 6],
                rf_uop_rs1_i[k*6 +: 6],
                rf_uop_rs2_i[k*6 +: 6],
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
    end

    logic [HDR_W-1:0] rf_hdr_c;
    assign rf_hdr_c = {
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

    localparam int unsigned PAYLOAD_W = HDR_W + 4 * UOP_W; // 445 bits <= 512 bits
    localparam int unsigned PAD_W     = 512 - PAYLOAD_W;

    logic [511:0]        wdata_512_c;
    logic [511:0]        bank_q_w [0:NUM_BANKS-1];
    logic [BANK_W-1:0]   rf_bank_c;
    logic [BANK_W-1:0]   hit_bank_c;
    logic                same_bank_conflict_c;
    logic                data_sram_re_c;
    logic [63:0]         s2_pc_q;
    logic [4:0]          s2_sp_q;

    assign wdata_512_c = {{PAD_W{1'b0}}, rf_lane_w_c[3], rf_lane_w_c[2], rf_lane_w_c[1], rf_lane_w_c[0], rf_hdr_c};
    assign rf_bank_c   = (NUM_BANKS == 1) ? 1'b0 : rf_slot_c[8];
    assign hit_bank_c  = (NUM_BANKS == 1) ? 1'b0 : hit_slot_c[8];
    assign same_bank_conflict_c = do_rf_we_c && (NUM_BANKS == 1 || (rf_bank_c == hit_bank_c));
    assign data_sram_re_c       = any_hit_c && !lk_hold_i && !same_bank_conflict_c;

    // -------------------------------------------------------------------------
    // Official ICsprout55 Hard-SRAM Array: NUM_BANKS x 4 x `ics55_ecos_sram_256x128_m4`
    // -------------------------------------------------------------------------
    for (genvar gb = 0; gb < NUM_BANKS; gb = gb + 1) begin : g_bank
        logic       b_wr_c;
        logic       b_rd_c;
        logic       b_ceb_c;
        logic       b_gweb_c;
        logic [7:0] b_addr_c;

        assign b_wr_c   = do_rf_we_c && (NUM_BANKS == 1 || rf_bank_c == BANK_W'(gb));
        assign b_rd_c   = data_sram_re_c && (NUM_BANKS == 1 || hit_bank_c == BANK_W'(gb));
        assign b_ceb_c  = ~(b_wr_c || b_rd_c);
        assign b_gweb_c = ~b_wr_c;
        assign b_addr_c = b_wr_c ? rf_slot_c[7:0] : hit_slot_c[7:0];

        for (genvar gs = 0; gs < 4; gs = gs + 1) begin : g_slice
            logic [127:0] slice_web_c;
            assign slice_web_c = b_wr_c ? 128'd0 : {128{1'b1}};

            ics55_ecos_sram_256x128_m4 u_sram_256x128 (
                .CLK  (clk_i),
                .CEB  (b_ceb_c),
                .GWEB (b_gweb_c),
                .WEB  (slice_web_c),
                .A    (b_addr_c),
                .D    (wdata_512_c[gs*128 +: 128]),
                .Q    (bank_q_w[gb][gs*128 +: 128]),
                .MARE (1'b0),
                .MAR  (4'b1000)
            );
        end
    end

    always_ff @(posedge clk_i) begin : ff_sync_uoc_s2
        if (!rst_n_i) begin
            s2_hit_q  <= 1'b0;
            s2_bank_q <= '0;
            s2_pc_q   <= 64'd0;
            s2_sp_q   <= 5'd0;
        end else if (inv_all_i || coh_inv_valid_i || !en_i || !exec_perm_ok_i) begin
            s2_hit_q <= 1'b0;
        end else if (!lk_hold_i) begin
            s2_hit_q  <= data_sram_re_c;
            s2_bank_q <= hit_bank_c;
            s2_pc_q   <= lk_pc_i;
            s2_sp_q   <= lk_sp_i;
        end
    end

    logic [511:0]      sel_q_512_c;
    logic              eff_hit_c;
    logic [HDR_W-1:0]  hit_hdr_w;
    logic [UOP_W-1:0]  hit_lane0_w;
    logic [UOP_W-1:0]  hit_lane1_w;
    logic [UOP_W-1:0]  hit_lane2_w;
    logic [UOP_W-1:0]  hit_lane3_w;
    logic [EMIT_W-1:0] raw_uop_v_c;
    logic [31:0]       hit_br_lo_c;
    logic              clean_hit_c;

    assign sel_q_512_c = (NUM_BANKS == 1) ? bank_q_w[0] : (s2_bank_q ? bank_q_w[1] : bank_q_w[0]);
    assign hit_hdr_w   = sel_q_512_c[0 +: HDR_W];
    assign hit_lane0_w = sel_q_512_c[HDR_W + 0*UOP_W +: UOP_W];
    assign hit_lane1_w = sel_q_512_c[HDR_W + 1*UOP_W +: UOP_W];
    assign hit_lane2_w = sel_q_512_c[HDR_W + 2*UOP_W +: UOP_W];
    assign hit_lane3_w = sel_q_512_c[HDR_W + 3*UOP_W +: UOP_W];

    assign eff_hit_c   = s2_hit_q && en_i && exec_perm_ok_i && !inv_all_i && !coh_inv_valid_i;
    assign hit_br_lo_c = hit_hdr_w[0 +: 32];
    assign raw_uop_v_c = eff_hit_c ? hit_hdr_w[51 +: EMIT_W] : {EMIT_W{1'b0}};
    assign clean_hit_c = eff_hit_c && !lk_any_oob_o;

    assign lk_hit_o                  = clean_hit_c;
    assign lk_tail_kind_o            = clean_hit_c ? hit_hdr_w[32 +: 3] : 3'd0;
    assign lk_sp_exit_o              = clean_hit_c ? hit_hdr_w[35 +: 5] : s2_sp_q;
    assign lk_guest_ops_o            = clean_hit_c ? hit_hdr_w[40 +: 4] : 4'd0;
    assign lk_guest_bytes_o          = clean_hit_c ? hit_hdr_w[44 +: 7] : 7'd0;
    assign lk_fallthrough_pc_o       = s2_pc_q + {57'd0, lk_guest_bytes_o};
    assign lk_branch_tgt_pc_o        = clean_hit_c ? {s2_pc_q[63:32], hit_br_lo_c} : 64'd0;
    assign lk_trace_br0_alt_pc_o     = clean_hit_c ? {s2_pc_q[63:32], hit_hdr_w[HDR_BASE_W +: 32]} : 64'd0;
    assign lk_trace_br0_alt_sp_o     = clean_hit_c ? hit_hdr_w[(HDR_BASE_W + 32) +: 5] : s2_sp_q;
    assign lk_trace_br0_pred_taken_o = clean_hit_c && hit_hdr_w[HDR_BASE_W + 37];
    assign lk_trace_br0_slot_o       = clean_hit_c ? hit_hdr_w[(HDR_BASE_W + 38) +: 2] : 2'd0;
    assign lk_trace_has_br0_o        = clean_hit_c && hit_hdr_w[HDR_BASE_W + 40];
    assign lk_canon_rat_o            = clean_hit_c && hit_hdr_w[HDR_BASE_W + 41];

    always_comb begin : comb_unpack_and_guard
        logic [UOP_W-1:0] u_v;
        logic [31:0]      imm32_v;
        logic [63:0]      imm64_v;
        logic             is_lm_v;
        logic [2:0]       msz_v;
        logic [5:0]       acc_bytes_v;
        logic [65:0]      end_off_v;
        logic             oob_v;

        lk_uop_valid_o       = {EMIT_W{1'b0}};
        lk_uop_cls_o         = '0;
        lk_uop_dom_o         = '0;
        lk_uop_rd_o          = '0;
        lk_uop_rs1_o         = '0;
        lk_uop_rs2_o         = '0;
        lk_uop_rs3_o         = '0;
        lk_uop_op_o          = '0;
        lk_uop_msz_o         = '0;
        lk_uop_aux_o         = '0;
        lk_uop_use_imm_o     = '0;
        lk_uop_is_amo_o      = '0;
        lk_uop_amo_aq_o      = '0;
        lk_uop_amo_rl_o      = '0;
        lk_uop_is_linmem_o   = '0;
        lk_uop_bounds_ok_o   = '0;
        lk_uop_oob_o         = '0;
        lk_uop_flag0_o       = '0;
        lk_uop_flag1_o       = '0;
        lk_uop_ztso_o        = '0;
        lk_uop_wr_aux6_o     = '0;
        lk_uop_rd_aux6_o     = '0;
        lk_uop_ext_alu_o     = '0;
        lk_uop_macro_first_o = '0;
        lk_uop_macro_last_o  = '0;
        lk_uop_store_auth_o  = '0;
        lk_uop_imm_o         = '0;
        lk_any_oob_o         = 1'b0;
        lk_oob_off_o         = 32'd0;

        for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
            case (k)
                0:       u_v = hit_lane0_w;
                1:       u_v = hit_lane1_w;
                2:       u_v = hit_lane2_w;
                3:       u_v = hit_lane3_w;
                default: u_v = '0;
            endcase
            imm32_v = u_v[0 +: 32];
            is_lm_v = u_v[38];
            msz_v   = u_v[43 +: 3];
            case (msz_v)
                3'd0:    acc_bytes_v = 6'd1;
                3'd1:    acc_bytes_v = 6'd2;
                3'd2:    acc_bytes_v = 6'd4;
                3'd3:    acc_bytes_v = 6'd8;
                3'd4:    acc_bytes_v = 6'd16;
                3'd5:    acc_bytes_v = 6'd32;
                default: acc_bytes_v = 6'd32;
            endcase
            end_off_v = {34'd0, imm32_v} + {60'd0, acc_bytes_v};
            oob_v     = raw_uop_v_c[k] && is_lm_v && linmem_guard_en_i &&
                        (!linmem_en_i || (msz_v >= 3'd6) || (end_off_v > {2'b00, linmem_limit_i}));
            imm64_v   = is_lm_v ? (linmem_base_i + {32'd0, imm32_v})
                                : {{32{imm32_v[31]}}, imm32_v};

            lk_uop_oob_o[k]          = oob_v;
            lk_uop_bounds_ok_o[k]    = raw_uop_v_c[k] && is_lm_v && !oob_v;
            lk_uop_valid_o[k]        = raw_uop_v_c[k] && !oob_v;
            lk_uop_imm_o[k*64 +: 64] = imm64_v;
            lk_uop_ext_alu_o[k]      = u_v[32];
            lk_uop_rd_aux6_o[k]      = u_v[33];
            lk_uop_wr_aux6_o[k]      = u_v[34];
            lk_uop_ztso_o[k]         = u_v[35] || (is_lm_v && ztso_en_i);
            lk_uop_flag1_o[k]        = u_v[36];
            lk_uop_flag0_o[k]        = u_v[37];
            lk_uop_is_linmem_o[k]    = is_lm_v;
            lk_uop_use_imm_o[k]      = u_v[39];
            lk_uop_aux_o[k*3 +: 3]   = u_v[40 +: 3];
            lk_uop_msz_o[k*3 +: 3]   = msz_v;
            lk_uop_op_o[k*6 +: 6]    = u_v[46 +: 6];
            lk_uop_rs2_o[k*6 +: 6]   = u_v[52 +: 6];
            lk_uop_rs1_o[k*6 +: 6]   = u_v[58 +: 6];
            lk_uop_rd_o[k*6 +: 6]    = u_v[64 +: 6];
            lk_uop_dom_o[k*2 +: 2]   = u_v[70 +: 2];
            lk_uop_cls_o[k*3 +: 3]   = u_v[72 +: 3];
            lk_uop_rs3_o[k*6 +: 6]   = u_v[75 +: 6];
            lk_uop_is_amo_o[k]       = u_v[81];
            lk_uop_amo_aq_o[k]       = u_v[82];
            lk_uop_amo_rl_o[k]       = u_v[83];
            lk_uop_macro_first_o[k]  = lk_uop_valid_o[k] && !u_v[85];
            lk_uop_macro_last_o[k]   = lk_uop_valid_o[k] && !u_v[86];
            lk_uop_store_auth_o[k]   = lk_uop_valid_o[k] && !u_v[86] &&
                                       (u_v[84] || (u_v[72 +: 3] == 3'd4));
            if (oob_v) begin
                if (!lk_any_oob_o) lk_oob_off_o = imm32_v;
                lk_any_oob_o = 1'b1;
            end
        end
    end

    // Hardware 4-Window Call-Frame Stack
    (* ram_style = "block" *) logic [68:0] cframe_mem_q [0:CALL_DEPTH-1];
    logic [5:0]        call_depth_q;
    logic [2:0]        call_win_q;
    logic [CALL_W-1:0] pop_idx_c;
    logic [68:0]       pop_entry_c;

    assign pop_idx_c        = (call_depth_q > 6'd0) ? CALL_W'(call_depth_q - 6'd1) : {CALL_W{1'b0}};
    assign pop_entry_c      = cframe_mem_q[pop_idx_c];
    assign call_ret_pc_o    = pop_entry_c[63:0];
    assign call_caller_sp_o = pop_entry_c[68:64];
    assign call_win_id_o    = call_win_q;
    assign call_depth_o     = call_depth_q;

    logic do_call_push_c;
    logic do_call_pop_c;
    assign do_call_push_c    = en_i && !inv_all_i && call_push_i && !call_pop_i;
    assign do_call_pop_c     = en_i && !inv_all_i && call_pop_i  && !call_push_i;
    assign frame_spill_req_o = do_call_push_c && (call_depth_q >= 6'(FRAME_WIN));
    assign frame_fill_req_o  = do_call_pop_c  && (call_depth_q >  6'(FRAME_WIN));

    always_ff @(posedge clk_i) begin : ff_cframe_sram
        if (do_call_push_c && (call_depth_q < 6'(CALL_DEPTH))) begin
            cframe_mem_q[CALL_W'(call_depth_q)] <= {call_caller_sp_i, call_ret_pc_i};
        end
    end

    logic [31:0] hit_ctr_q, miss_ctr_q, fill_ctr_q, inv_ctr_q;
    (* keep = "true" *) logic [31:0] fill_ctr_p1_c;
    assign fill_ctr_p1_c   = fill_ctr_q + 32'd1;
    assign o_uc_hit_ctr_o  = hit_ctr_q;
    assign o_uc_miss_ctr_o = miss_ctr_q;
    assign o_uc_fill_ctr_o = fill_ctr_q;
    assign o_uc_inv_ctr_o  = inv_ctr_q;

    always_ff @(posedge clk_i) begin : ff_ctrl
        if (!rst_n_i) begin
            ctx_valid_q        <= 1'b0;
            ctx_mode_key_q     <= 8'd0;
            ctx_vmid_q         <= {VMID_W{1'b0}};
            ctx_asid_q         <= 16'd0;
            ctx_pack_hash_q    <= 32'd0;
            ctx_decode_epoch_q <= 8'd0;
            ctx_code_gen_q     <= 16'd0;
            ctx_va_hi_q        <= 32'd0;
            valid_q            <= {(EFF_WAYS*SETS){1'b0}};
            rr_way_q           <= {(SETS*WAY_W){1'b0}};
            call_depth_q       <= 6'd0;
            call_win_q         <= 3'd0;
            hit_ctr_q          <= 32'd0;
            miss_ctr_q         <= 32'd0;
            fill_ctr_q         <= 32'd0;
            inv_ctr_q          <= 32'd0;
        end else begin
            if (inv_all_i || coh_inv_valid_i) begin
                valid_q   <= {(EFF_WAYS*SETS){1'b0}};
                inv_ctr_q <= inv_ctr_q + 32'd1;
            end else if (do_rf_we_c) begin
                if (!ctx_match_rf_c) begin
                    valid_q            <= {(EFF_WAYS*SETS){1'b0}};
                    ctx_valid_q        <= 1'b1;
                    ctx_mode_key_q     <= mode_key_i;
                    ctx_vmid_q         <= vmid_i;
                    ctx_asid_q         <= asid_i;
                    ctx_pack_hash_q    <= pack_hash_i;
                    ctx_decode_epoch_q <= decode_epoch_i;
                    ctx_code_gen_q     <= code_gen_i;
                    ctx_va_hi_q        <= rf_pc_i[63:32];
                end
                valid_q[rf_slot_c] <= 1'b1;
                if (EFF_WAYS > 1) begin
                    rr_way_q[rf_set_c*WAY_W +: WAY_W] <= (rf_way_c == WAY_W'(EFF_WAYS - 1))
                                                         ? {WAY_W{1'b0}} : (rf_way_c + WAY_W'(1));
                end
                fill_ctr_q         <= fill_ctr_p1_c;
            end

            if (en_i && lk_valid_i && !lk_hold_i) begin
                if (clean_hit_c) hit_ctr_q  <= hit_ctr_q + 32'd1;
                else             miss_ctr_q <= miss_ctr_q + 32'd1;
            end

            if (inv_all_i || (do_rf_we_c && !ctx_match_rf_c)) begin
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
    end

endmodule
