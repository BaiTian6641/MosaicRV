// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV — Project Chimera v2.5 Post-Fold Native Superblock Micro-Op Cache
// (`mosaic_chimera_uop_cache.sv`, "Chimera-DuC v2.5")
// ============================================================================
// Strictly R01- & I09-Compliant ISA-Agnostic Hardware Acceleration Engine:
//   * ZERO hardcoded external ISA opcodes anywhere in RTL (R01). Works
//     identically for WebAssembly (stack-based), register-direct RISC/CISC
//     DBT guest ISAs, Docker/OCI eBPF, and QEMU-TCG DBT hot superblocks.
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

module mosaic_chimera_uop_cache #(
    parameter int unsigned ENTRIES    = 256,
    parameter int unsigned WAYS       = 2,
    parameter int unsigned EMIT_W     = 4,
    parameter int unsigned CALL_DEPTH = 32,
    parameter int unsigned FRAME_WIN  = 4
) (
    input  logic                            clk_i,
    input  logic                            rst_n_i,

    // Context & Security Isolation (KVM VMID + OS ASID + Chimera Pack/Epoch + I10 ExecPerm)
    input  logic                            en_i,
    input  logic                            stack_rat_en_i,
    input  logic                            exec_perm_ok_i,
    input  logic                            linmem_guard_en_i,
    input  logic [7:0]                      vmid_i,
    input  logic [15:0]                     asid_i,
    input  logic [31:0]                     pack_hash_i,
    input  logic [7:0]                      decode_epoch_i,
    input  logic [15:0]                     code_gen_i,
    input  logic                            ztso_en_i,

    // Live Linear-Memory Sandbox Bounds (re-checked dynamically on every hit!)
    input  logic                            linmem_en_i,
    input  logic [63:0]                     linmem_base_i,
    input  logic [63:0]                     linmem_limit_i,

    // Coherent Invalidation (SMC / KVM VM-Exit / FENCE.I)
    input  logic                            inv_all_i,
    input  logic                            coh_inv_valid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]                     coh_inv_pc_i,
    /* verilator lint_on UNUSEDSIGNAL */

    // Lookup Port (Combinational tag match on 1-cycle-ready valid/tag SRAM)
    input  logic                            lk_valid_i,
    input  logic [63:0]                     lk_pc_i,
    input  logic [4:0]                      lk_sp_i,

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

    // Superblock Metadata & Shared BPU/TAGE/SRAS Target Interface
    output logic [6:0]                      lk_guest_bytes_o,
    output logic [3:0]                      lk_guest_ops_o,
    output logic [4:0]                      lk_sp_exit_o,
    output logic [2:0]                      lk_tail_kind_o, // 0=NONE,1=COND_BR,2=UNCOND_BR,3=CALL,4=RET,5=INDIR
    output logic [63:0]                     lk_fallthrough_pc_o,
    output logic [63:0]                     lk_branch_tgt_pc_o,
    output logic                            lk_any_oob_o,
    output logic [31:0]                     lk_oob_off_o,

    // Refill Port (Populated on cold miss after Emitter folds up to 8 guest ops -> <=4 uops)
    input  logic                            rf_valid_i,
    input  logic [63:0]                     rf_pc_i,
    input  logic [4:0]                      rf_sp_entry_i,
    input  logic [4:0]                      rf_sp_exit_i,
    input  logic [6:0]                      rf_guest_bytes_i,
    input  logic [3:0]                      rf_guest_ops_i,
    input  logic [2:0]                      rf_tail_kind_i,
    input  logic [63:0]                     rf_branch_tgt_pc_i,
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
    input  logic [EMIT_W*64-1:0]            rf_uop_imm_i,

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
);

    localparam int unsigned EFF_WAYS  = (WAYS < 1) ? 1 : WAYS;
    localparam int unsigned SETS      = (ENTRIES / EFF_WAYS < 1) ? 1 : (ENTRIES / EFF_WAYS);
    localparam int unsigned SET_W     = (SETS <= 1) ? 1 : $clog2(SETS);
    localparam int unsigned WAY_W     = (EFF_WAYS <= 1) ? 1 : $clog2(EFF_WAYS);
    localparam int unsigned TAG_PC_LO = SET_W;
    localparam int unsigned TAG_PC_W  = 32 - TAG_PC_LO;
    // Tag: {va_pc[31:SET_W], sp_entry[4:0]}
    localparam int unsigned TAG_W     = TAG_PC_W + 5;
    // Header: {uop_valid[EMIT_W-1:0], guest_bytes[6:0], guest_ops[3:0], sp_exit[4:0], tail_kind[2:0], branch_tgt[31:0]}
    localparam int unsigned HDR_W     = EMIT_W + 7 + 4 + 5 + 3 + 32;
    // Compact symbolic native uop per lane (87 bits; signed 32-bit immediate; strictly I09-clean)
    // {mcont_next, mcont_prev, store_auth, amo_rl, amo_aq, is_amo, rs3[5:0],
    //  cls[2:0], dom[1:0], rd[5:0], rs1[5:0], rs2[5:0], op[5:0], msz[2:0], aux[2:0],
    //  use_imm, is_linmem, flag0, flag1, ztso, wr_aux6, rd_aux6, ext_alu, imm[31:0]}
    localparam int unsigned UOP_W     = 6 + 6 + 3 + 2 + 6 + 6 + 6 + 6 + 3 + 3 + 8 + 32;
    localparam int unsigned SLOT_W    = (ENTRIES <= 1) ? 1 : $clog2(ENTRIES);
    localparam int unsigned CALL_W    = (CALL_DEPTH <= 1) ? 1 : $clog2(CALL_DEPTH);

    // -------------------------------------------------------------------------
    // Shared Context Bank (1-Cycle Flash-Invalidate on VMID/ASID/Pack/Epoch change)
    // -------------------------------------------------------------------------
    logic        ctx_valid_q;
    logic [7:0]  ctx_vmid_q;
    logic [15:0] ctx_asid_q;
    logic [31:0] ctx_pack_hash_q;
    logic [7:0]  ctx_decode_epoch_q;
    logic [15:0] ctx_code_gen_q;
    logic [31:0] ctx_va_hi_q;

    logic [EFF_WAYS*SETS-1:0] valid_q;
    logic [SETS*WAY_W-1:0]    rr_way_q;

    // Reset-free 1D `$mem_v2` SRAM arrays (physically realizable 1R1W banks, clean ASIC cut!)
    (* ram_style = "block" *) logic [HDR_W-1:0] hdr_mem_q   [0:EFF_WAYS*SETS-1];
    (* ram_style = "block" *) logic [UOP_W-1:0] lane0_mem_q [0:EFF_WAYS*SETS-1];
    (* ram_style = "block" *) logic [UOP_W-1:0] lane1_mem_q [0:EFF_WAYS*SETS-1];
    (* ram_style = "block" *) logic [UOP_W-1:0] lane2_mem_q [0:EFF_WAYS*SETS-1];
    (* ram_style = "block" *) logic [UOP_W-1:0] lane3_mem_q [0:EFF_WAYS*SETS-1];

    // -------------------------------------------------------------------------
    // Context & Tag Match Logic (1R1W Per-Way Tag Banks + II=1 Combinational Hit)
    // -------------------------------------------------------------------------
    logic [SET_W-1:0]    lk_set_c;
    logic [SET_W-1:0]    rf_set_c;
    logic [SET_W-1:0]    tag_rd_set_c;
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
    logic [WAY_W-1:0]    hit_way_c;
    logic [WAY_W-1:0]    rf_way_c;
    logic [SLOT_W-1:0]   hit_slot_c;
    logic [SLOT_W-1:0]   rf_slot_c;

    // Alignment-agnostic bijective set hash (R01): gives 100% SRAM set utilization
    // for 1B-aligned (Wasm/CISC), 2B-aligned (compressed), and 4B-aligned (RISC) ISAs
    // with zero extra tag bits (1-to-1 bijection given tag = pc[31:SET_W]).
    assign lk_set_c          = lk_pc_i[SET_W-1:0] ^ lk_pc_i[SET_W+1:2];
    assign rf_set_c          = rf_pc_i[SET_W-1:0] ^ rf_pc_i[SET_W+1:2];
    assign tag_rd_conflict_c = rf_valid_i && (rf_set_c != lk_set_c);
    assign tag_rd_set_c      = rf_valid_i ? rf_set_c : lk_set_c;
    assign lk_tag_c          = {lk_pc_i[31:TAG_PC_LO], (stack_rat_en_i ? lk_sp_i : 5'd0)};
    assign rf_tag_c          = {rf_pc_i[31:TAG_PC_LO], (stack_rat_en_i ? rf_sp_entry_i : 5'd0)};

    assign ctx_match_lk_c = ctx_valid_q &&
                            (vmid_i         == ctx_vmid_q) &&
                            (asid_i         == ctx_asid_q) &&
                            (pack_hash_i    == ctx_pack_hash_q) &&
                            (decode_epoch_i == ctx_decode_epoch_q) &&
                            (code_gen_i     == ctx_code_gen_q) &&
                            (lk_pc_i[63:32] == ctx_va_hi_q);

    assign ctx_match_rf_c = ctx_valid_q &&
                            (vmid_i         == ctx_vmid_q) &&
                            (asid_i         == ctx_asid_q) &&
                            (pack_hash_i    == ctx_pack_hash_q) &&
                            (decode_epoch_i == ctx_decode_epoch_q) &&
                            (code_gen_i     == ctx_code_gen_q) &&
                            (rf_pc_i[63:32] == ctx_va_hi_q);

    // Ensure every active refill lane immediate fits signed 32-bit compact storage
    // (for linmem loads/stores, store offset relative to linmem_base_i so full 64b base stays live!)
    logic [EMIT_W*32-1:0] rf_imm_packed_c;
    logic                 rf_has_br_tgt_c;
    assign rf_has_br_tgt_c = (rf_tail_kind_i == 3'd1) || (rf_tail_kind_i == 3'd2) || (rf_tail_kind_i == 3'd3);

    always_comb begin : comb_rf_imm_check
        logic        ok_v;
        logic [63:0] raw_imm_v;
        logic [63:0] rel_imm_v;
        ok_v            = 1'b1;
        rf_imm_packed_c = '0;
        for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
            raw_imm_v = rf_uop_imm_i[k*64 +: 64];
            rel_imm_v = rf_uop_is_linmem_i[k] ? (raw_imm_v - linmem_base_i) : raw_imm_v;
            rf_imm_packed_c[k*32 +: 32] = rel_imm_v[31:0];
            if (rf_uop_valid_i[k]) begin
                if (rf_uop_is_linmem_i[k]) begin
                    if (rel_imm_v[63:32] != 32'd0) ok_v = 1'b0;
                end else if (rel_imm_v[63:31] != {33{rel_imm_v[31]}}) begin
                    ok_v = 1'b0;
                end
            end
        end
        rf_imm_s32_ok_c = ok_v && (!rf_has_br_tgt_c || (rf_branch_tgt_pc_i[63:32] == rf_pc_i[63:32]));
    end

    // Strict I10/I13/I15 gating: never refill on NX, inv_all, or same-cycle SMC coh_inv!
    assign do_rf_we_c = en_i && exec_perm_ok_i && rf_valid_i && rf_imm_s32_ok_c &&
                        !inv_all_i && !coh_inv_valid_i;

    // Physically realizable per-way 1R1W Tag SRAM banks (explicit named read wires for clean ASIC cut!)
    for (genvar gw = 0; gw < EFF_WAYS; gw = gw + 1) begin : g_uoc_tag_way
        (* ram_style = "block" *) logic [TAG_W-1:0] way_tag_mem_q [0:SETS-1];
        logic way_we_c;

        assign way_we_c = do_rf_we_c && (rf_way_c == WAY_W'(gw));

        always_ff @(posedge clk_i) begin : ff_way_tag_sram
            if (way_we_c) begin
                way_tag_mem_q[rf_set_c] <= rf_tag_c;
            end
        end

        assign way_tag_rd_w[gw] = way_tag_mem_q[tag_rd_set_c];
    end

    // Parallel Way Hit Probe (strict I10 exec_perm + I13/I15 coh_inv blocking!)
    always_comb begin : comb_way_probe
        logic [SLOT_W-1:0] s_idx_v;
        way_hit_c = {EFF_WAYS{1'b0}};
        hit_way_c = {WAY_W{1'b0}};
        for (int unsigned w = 0; w < EFF_WAYS; w = w + 1) begin
            s_idx_v = SLOT_W'(w * SETS) + SLOT_W'(lk_set_c);
            if (en_i && exec_perm_ok_i && lk_valid_i && ctx_match_lk_c &&
                !inv_all_i && !coh_inv_valid_i && !tag_rd_conflict_c &&
                valid_q[s_idx_v] && (way_tag_rd_w[w] == lk_tag_c)) begin
                way_hit_c[w] = 1'b1;
                hit_way_c    = WAY_W'(w);
            end
        end
        any_hit_c  = |way_hit_c;
        hit_slot_c = SLOT_W'(hit_way_c) * SLOT_W'(SETS) + SLOT_W'(lk_set_c);
    end

    // Replace existing matching way on refill or round-robin victim way
    always_comb begin : comb_rf_way
        logic [SLOT_W-1:0] s_idx_v;
        logic              found_v;
        rf_way_c = (EFF_WAYS <= 1) ? {WAY_W{1'b0}} : rr_way_q[rf_set_c*WAY_W +: WAY_W];
        found_v  = 1'b0;
        for (int unsigned w = 0; w < EFF_WAYS; w = w + 1) begin
            s_idx_v = SLOT_W'(w * SETS) + SLOT_W'(rf_set_c);
            if (!found_v && ctx_match_rf_c && valid_q[s_idx_v] && (way_tag_rd_w[w] == rf_tag_c)) begin
                rf_way_c = WAY_W'(w);
                found_v  = 1'b1;
            end
        end
        rf_slot_c = SLOT_W'(rf_way_c) * SLOT_W'(SETS) + SLOT_W'(rf_set_c);
    end

    // Unpack Hit Superblock + Live 66-bit Wrap-Safe Linear-Memory Bounds Guard (I08)
    logic [HDR_W-1:0]  hit_hdr_w;
    logic [UOP_W-1:0]  hit_lane0_w;
    logic [UOP_W-1:0]  hit_lane1_w;
    logic [UOP_W-1:0]  hit_lane2_w;
    logic [UOP_W-1:0]  hit_lane3_w;
    logic [EMIT_W-1:0] raw_uop_v_c;
    logic [31:0]       hit_br_lo_c;
    logic              clean_hit_c;

    assign hit_hdr_w   = hdr_mem_q[hit_slot_c];
    assign hit_lane0_w = lane0_mem_q[hit_slot_c];
    assign hit_lane1_w = lane1_mem_q[hit_slot_c];
    assign hit_lane2_w = lane2_mem_q[hit_slot_c];
    assign hit_lane3_w = lane3_mem_q[hit_slot_c];

    assign hit_br_lo_c       = hit_hdr_w[0 +: 32];
    assign raw_uop_v_c       = any_hit_c ? hit_hdr_w[51 +: EMIT_W] : {EMIT_W{1'b0}};
    assign clean_hit_c       = any_hit_c && !lk_any_oob_o;
    assign lk_hit_o          = clean_hit_c;
    assign lk_tail_kind_o    = clean_hit_c ? hit_hdr_w[32 +: 3] : 3'd0;
    assign lk_sp_exit_o      = clean_hit_c ? hit_hdr_w[35 +: 5] : lk_sp_i;
    assign lk_guest_ops_o    = clean_hit_c ? hit_hdr_w[40 +: 4] : 4'd0;
    assign lk_guest_bytes_o  = clean_hit_c ? hit_hdr_w[44 +: 7] : 7'd0;
    assign lk_fallthrough_pc_o = lk_pc_i + {57'd0, lk_guest_bytes_o};
    assign lk_branch_tgt_pc_o  = clean_hit_c ? {lk_pc_i[63:32], hit_br_lo_c} : 64'd0;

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
            // Fail-closed 66-bit wrap-safe static-offset bounds check against live linmem_limit_i (I08)
            end_off_v = {34'd0, imm32_v} + {60'd0, acc_bytes_v};
            oob_v     = raw_uop_v_c[k] && is_lm_v && linmem_guard_en_i &&
                        (!linmem_en_i || (msz_v >= 3'd6) || (end_off_v > {2'b00, linmem_limit_i}));
            imm64_v   = is_lm_v ? (linmem_base_i + {32'd0, imm32_v})
                                : {{32{imm32_v[31]}}, imm32_v};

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
            lk_uop_rs2_o[k*6 +: 6]     = u_v[52 +: 6];
            lk_uop_rs1_o[k*6 +: 6]     = u_v[58 +: 6];
            lk_uop_rd_o[k*6 +: 6]      = u_v[64 +: 6];
            lk_uop_dom_o[k*2 +: 2]     = u_v[70 +: 2];
            lk_uop_cls_o[k*3 +: 3]     = u_v[72 +: 3];
            lk_uop_rs3_o[k*6 +: 6]     = u_v[75 +: 6];
            lk_uop_is_amo_o[k]         = u_v[81];
            lk_uop_amo_aq_o[k]         = u_v[82];
            lk_uop_amo_rl_o[k]         = u_v[83];
            lk_uop_macro_first_o[k]    = lk_uop_valid_o[k] && !u_v[85];
            lk_uop_macro_last_o[k]     = lk_uop_valid_o[k] && !u_v[86];
            lk_uop_store_auth_o[k]     = lk_uop_valid_o[k] &&
                                         (u_v[84] || ((u_v[72 +: 3] == 3'd4) && !u_v[86]));
            if (oob_v) begin
                if (!lk_any_oob_o) lk_oob_off_o = imm32_v;
                lk_any_oob_o = 1'b1;
            end
        end
    end

    // Pack refill lane words
    logic [UOP_W-1:0] rf_lane_w_c [0:3];
    always_comb begin : comb_pack_rf
        for (int unsigned k = 0; k < 4; k = k + 1) begin
            if (k < EMIT_W) begin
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
            end else begin
                rf_lane_w_c[k] = '0;
            end
        end
    end

    logic [HDR_W-1:0] rf_hdr_c;
    assign rf_hdr_c = {
        rf_uop_valid_i,
        rf_guest_bytes_i,
        rf_guest_ops_i,
        rf_sp_exit_i,
        rf_tail_kind_i,
        rf_branch_tgt_pc_i[31:0]
    };

    // -------------------------------------------------------------------------
    // Hardware 4-Window Call-Frame Stack (1-Cycle Zero-Trampoline Call/Return)
    // -------------------------------------------------------------------------
    (* ram_style = "block" *) logic [68:0] cframe_mem_q [0:CALL_DEPTH-1]; // {caller_sp[4:0], ret_pc[63:0]}
    logic [5:0]  call_depth_q;
    logic [2:0]  call_win_q;
    logic [CALL_W-1:0] pop_idx_c;
    logic [68:0] pop_entry_c;

    assign pop_idx_c         = (call_depth_q > 6'd0) ? CALL_W'(call_depth_q - 6'd1) : {CALL_W{1'b0}};
    assign pop_entry_c       = cframe_mem_q[pop_idx_c];
    assign call_ret_pc_o     = pop_entry_c[63:0];
    assign call_caller_sp_o  = pop_entry_c[68:64];
    assign call_win_id_o     = call_win_q;
    assign call_depth_o      = call_depth_q;
    // Honest overflow/underflow spill/fill signaling (mutually exclusive & gated on en_i!)
    logic do_call_push_c;
    logic do_call_pop_c;
    assign do_call_push_c    = en_i && !inv_all_i && call_push_i && !call_pop_i;
    assign do_call_pop_c     = en_i && !inv_all_i && call_pop_i  && !call_push_i;
    assign frame_spill_req_o = do_call_push_c && (call_depth_q >= 6'(FRAME_WIN));
    assign frame_fill_req_o  = do_call_pop_c  && (call_depth_q >  6'(FRAME_WIN));

    // -------------------------------------------------------------------------
    // Reset-Free `$mem_v2` SRAM Writes
    // -------------------------------------------------------------------------
    always_ff @(posedge clk_i) begin : ff_uop_cache_srams
        if (do_rf_we_c) begin
            hdr_mem_q[rf_slot_c]   <= rf_hdr_c;
            lane0_mem_q[rf_slot_c] <= rf_lane_w_c[0];
            lane1_mem_q[rf_slot_c] <= rf_lane_w_c[1];
            lane2_mem_q[rf_slot_c] <= rf_lane_w_c[2];
            lane3_mem_q[rf_slot_c] <= rf_lane_w_c[3];
        end
        if (do_call_push_c && (call_depth_q < 6'(CALL_DEPTH))) begin
            cframe_mem_q[CALL_W'(call_depth_q)] <= {call_caller_sp_i, call_ret_pc_i};
        end
    end

    // -------------------------------------------------------------------------
    // Control, Context, Valid Bitvector & Telemetry Counters
    // -------------------------------------------------------------------------
    logic [31:0] hit_ctr_q, miss_ctr_q, fill_ctr_q, inv_ctr_q;
    assign o_uc_hit_ctr_o  = hit_ctr_q;
    assign o_uc_miss_ctr_o = miss_ctr_q;
    assign o_uc_fill_ctr_o = fill_ctr_q;
    assign o_uc_inv_ctr_o  = inv_ctr_q;

    always_ff @(posedge clk_i) begin : ff_ctrl
        if (!rst_n_i) begin
            ctx_valid_q        <= 1'b0;
            ctx_vmid_q         <= 8'd0;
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
                // Strict I13/I15: 1-cycle flash-invalidate covers intra-superblock & 4KB-page SMC!
                valid_q   <= {(EFF_WAYS*SETS){1'b0}};
                inv_ctr_q <= inv_ctr_q + 32'd1;
            end else if (do_rf_we_c) begin
                if (!ctx_match_rf_c) begin
                    valid_q            <= {(EFF_WAYS*SETS){1'b0}};
                    ctx_valid_q        <= 1'b1;
                    ctx_vmid_q         <= vmid_i;
                    ctx_asid_q         <= asid_i;
                    ctx_pack_hash_q    <= pack_hash_i;
                    ctx_decode_epoch_q <= decode_epoch_i;
                    ctx_code_gen_q     <= code_gen_i;
                    ctx_va_hi_q        <= rf_pc_i[63:32];
                end
                valid_q[rf_slot_c] <= 1'b1;
                if (EFF_WAYS > 1) begin
                    rr_way_q[rf_set_c*WAY_W +: WAY_W] <= rr_way_q[rf_set_c*WAY_W +: WAY_W] + WAY_W'(1);
                end
                fill_ctr_q         <= fill_ctr_q + 32'd1;
            end

            if (en_i && lk_valid_i) begin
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
