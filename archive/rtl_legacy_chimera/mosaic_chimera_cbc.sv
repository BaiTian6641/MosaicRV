// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- Project Chimera v2 Generic Programmable Frontend:
// Tag-Compressed Symbolic Decoded-Template Cache (`Chimera-DµC`, `mosaic_chimera_cbc`).
//
// Properties enforced:
//   * Strictly generic (R01): zero hardcoded external ISA opcodes.
//   * Parameterizable set-associative symbolic template cache (I09):
//     NEVER stores physical PRF tags, ROB tags, or SpecEpoch.
//   * Context-epoch tag compression (188b -> 48b/45b per-way compare):
//     - Latches low-frequency context {asid, pack_hash, decode_epoch, code_gen,
//       va_pc[63:40]} in a shared context bank; any context change blocks hits
//       combinationally, bumps ctx_epoch_q[3:0], and flash-invalidates valid_q
//       with zero stale cross-context hits.
//     - Compact 16-entry `cbc_pg_tbl` shadow physical-page table maps 44-bit
//       phys_page / phys_page_hi to 4-bit page indices with balanced binary-tree
//       lookup/allocation, preserving 100% exact 1-cycle SMC physical-page
//       invalidation (I13/I15) and cross-page blocking.
//   * Unreset 1D clock-only `$mem_v2` SRAM arrays (`RD_PORTS=1, WR_PORTS=1`) for
//     bulk payload & compressed tag storage (`slang-tidy` `[RegisterHasNoReset]`
//     clean, zero bulk reset muxes, zero `$mod`/`$div`).
//   * Mandatory live authorization (I10): hit requires exec_perm_ok_i == 1.
//   * Supports global inv_all_i and physical-page selective invalidation
//     (inv_page_valid_i, inv_phys_page_i) with inv_ack_o, same-cycle refill
//     suppression (I13/I15), and zero-scrubbed invalid debug observation.
//   * Evolution 4: exports advisory mem_intent MPP hint on CBC hit.
//
// Active negative-control mutants (none defined in shipping build):
//   - MOSAIC_CHIMERA_MUTANT_CBC_SKIP_PERM
//   - MOSAIC_CHIMERA_MUTANT_CBC_STALE_PAGE
//   - MOSAIC_CHIMERA_MUTANT_CBC_NO_SCRUB

`resetall
`default_nettype none

module mosaic_chimera_cbc #(
    parameter int unsigned SETS           = 16,
    parameter int unsigned WAYS           = 2,
    parameter int unsigned ENTRIES        = 0,  // Optional total-entry override (EFF_SETS = ENTRIES / WAYS when > 0)
    parameter int unsigned PG_TBL_ENTRIES = 16
) (
    input  logic        clk_i,
    input  logic        rst_n_i,
    input  logic        cold_en_i = 1'b1,

    // Lookup port (combinational hit)
    input  logic        lookup_valid_i,
    input  logic        lookup_is_spec_i,
    input  logic [63:0] va_pc_i,
    input  logic [15:0] asid_i,
    input  logic [31:0] pack_hash_i,
    input  logic [7:0]  decode_epoch_i,
    input  logic [7:0]  mode_key_i,
    input  logic [43:0] phys_page_i,
    input  logic [15:0] code_gen_i,
    input  logic        exec_perm_ok_i,

    output logic        hit_o,
    output logic [5:0]  template_id_o,
    output logic [4:0]  insn_len_o,
    output logic [63:0] field0_o,
    output logic [63:0] field1_o,
    output logic [63:0] field2_o,
    output logic [63:0] field3_o,

    // Evolution 4: Advisory MPP hint outputs on CBC hit
    output logic        mpp_hint_valid_o,
    output logic        mpp_hint_is_store_o,
    output logic [1:0]  mpp_hint_size_o,
    output logic [4:0]  mpp_hint_base_slot_o,
    output logic [63:0] mpp_hint_disp_o,

    // Refill port
    input  logic        refill_valid_i,
    input  logic [63:0] refill_va_pc_i,
    input  logic [15:0] refill_asid_i,
    input  logic [31:0] refill_pack_hash_i,
    input  logic [7:0]  refill_decode_epoch_i,
    input  logic [7:0]  refill_mode_key_i,
    input  logic [43:0] refill_phys_page_i,
    input  logic [15:0] refill_code_gen_i,
    input  logic        refill_exec_perm_ok_i,
    input  logic [5:0]  refill_template_id_i,
    input  logic [4:0]  refill_insn_len_i,
    input  logic [63:0] refill_field0_i,
    input  logic [63:0] refill_field1_i,
    input  logic [63:0] refill_field2_i,
    input  logic [63:0] refill_field3_i,
    input  logic        refill_mpp_valid_i,
    input  logic        refill_mpp_is_store_i,
    input  logic [1:0]  refill_mpp_size_i,
    input  logic [4:0]  refill_mpp_base_slot_i,
    input  logic [63:0] refill_mpp_disp_i,
    input  logic        refill_cross_page_i     = 1'b0,
    input  logic [43:0] refill_phys_page_hi_i   = 44'd0,

    // Invalidation & debug scrub observation interface
    input  logic        inv_all_i,
    input  logic        inv_page_valid_i,
    input  logic [43:0] inv_phys_page_i,
    input  logic [((((ENTRIES > 0) ? (ENTRIES / WAYS) : SETS) <= 1) ? 1 : $clog2((ENTRIES > 0) ? (ENTRIES / WAYS) : SETS))-1:0] dbg_set_i = '0,
    input  logic        dbg_way_i = 1'b0,
    output logic        inv_ack_o,

    // Counters & debug scrub state
    output logic [31:0] o_hit_ctr_o,
    output logic [31:0] o_miss_ctr_o,
    output logic [31:0] o_inv_ctr_o,
    output logic [31:0] o_scrub_ctr_o,
    output logic        dbg_valid_o,
    output logic [63:0] dbg_field0_o,
    output logic        hit_cross_page_o,
    output logic [43:0] hit_phys_page_hi_o,
    output logic [43:0] dbg_phys_page_o,
    output logic        dbg_cross_page_o,
    output logic [43:0] dbg_phys_page_hi_o
);

    localparam int unsigned EFF_SETS      = (ENTRIES > 0) ? (ENTRIES / WAYS) : SETS;
    localparam int unsigned SET_W         = (EFF_SETS <= 1) ? 1 : $clog2(EFF_SETS);
    localparam int unsigned TOTAL_ENTRIES = EFF_SETS * WAYS;
    localparam int unsigned SLOT_W        = (TOTAL_ENTRIES <= 1) ? 1 : $clog2(TOTAL_ENTRIES);
    // Full 16-entry shadow page table for all architectural configs (SETS >= 4);
    // compact 4-entry table for minimal formal-only instances (SETS <= 2).
    localparam int unsigned EFF_PG_N      = (EFF_SETS <= 2) ? 4 : PG_TBL_ENTRIES;
    localparam int unsigned PG_IDX_W      = (EFF_PG_N <= 1) ? 1 : $clog2(EFF_PG_N);

    // Compressed tag geometry:
    //   va_pc[63:40] (24b) + asid(16) + pack_hash(32) + decode_epoch(8) + code_gen(16)
    //   folded into shared active context bank + 4-bit ctx_epoch_q.
    //   Per-way tag stored in 1D `$mem_v2` SRAM:
    //     {va_pc[39:SET_W], mode_key[7:0], ctx_epoch[3:0]}
    //   SETS=16  (32 ent):  36 + 8 + 4 = 48b (+ 4b pg_idx via 16b shadow mask -> 52b vs 188b!)
    //   SETS=128 (256 ent): 33 + 8 + 4 = 45b (+ 4b pg_idx via 16b shadow mask -> 49b vs 188b!)
    localparam int unsigned VA_LO_MSB = 39;
    localparam int unsigned VA_TAG_W  = VA_LO_MSB - SET_W + 1;
    localparam int unsigned TAG_W     = VA_TAG_W + 8 + 4;

    // Packed payload width (stored in single reset-free 1D `$mem_v2` SRAM): 340b
    localparam int unsigned PAY_W = 64 + 64 + 64 + 64 + 64 + 6 + 5 + 1 + 1 + 2 + 5;

`ifdef MOSAIC_CHIMERA_MUTANT_CBC_SKIP_PERM
    localparam logic MUT_SKIP_PERM = 1'b1;
`else
    localparam logic MUT_SKIP_PERM = 1'b0;
`endif

`ifdef MOSAIC_CHIMERA_MUTANT_CBC_STALE_PAGE
    localparam logic MUT_STALE_PAGE = 1'b1;
`else
    localparam logic MUT_STALE_PAGE = 1'b0;
`endif

`ifdef MOSAIC_CHIMERA_MUTANT_CBC_NO_SCRUB
    localparam logic MUT_NO_SCRUB = 1'b1;
`else
    localparam logic MUT_NO_SCRUB = 1'b0;
`endif

    // Balanced 16-bit lowest-index priority encoder (4 mux levels, zero serial chain)
    function automatic logic [4:0] prio16_lo(input logic [15:0] m);
        logic [7:0] l1_v;
        logic [7:0] l1_i;
        logic [3:0] l2_v;
        logic [7:0] l2_i;
        logic [1:0] l3_v;
        logic [5:0] l3_i;
        logic       l4_v;
        logic [3:0] l4_i;
        begin
            for (int unsigned j = 0; j < 8; j = j + 1) begin
                l1_v[j] = m[2 * j] | m[2 * j + 1];
                l1_i[j] = m[2 * j] ? 1'b0 : 1'b1;
            end
            for (int unsigned j = 0; j < 4; j = j + 1) begin
                l2_v[j]          = l1_v[2 * j] | l1_v[2 * j + 1];
                l2_i[2*j +: 2]   = l1_v[2 * j] ? {1'b0, l1_i[2 * j]} : {1'b1, l1_i[2 * j + 1]};
            end
            for (int unsigned j = 0; j < 2; j = j + 1) begin
                l3_v[j]          = l2_v[2 * j] | l2_v[2 * j + 1];
                l3_i[3*j +: 3]   = l2_v[2 * j] ? {1'b0, l2_i[4*j +: 2]} : {1'b1, l2_i[4*j+2 +: 2]};
            end
            l4_v = l3_v[0] | l3_v[1];
            l4_i = l3_v[0] ? {1'b0, l3_i[2:0]} : {1'b1, l3_i[5:3]};
            prio16_lo = {l4_v, l4_i};
        end
    endfunction

    // Balanced 16-bit highest-index priority encoder (4 mux levels, parallel with prio16_lo)
    function automatic logic [4:0] prio16_hi(input logic [15:0] m);
        logic [7:0] l1_v;
        logic [7:0] l1_i;
        logic [3:0] l2_v;
        logic [7:0] l2_i;
        logic [1:0] l3_v;
        logic [5:0] l3_i;
        logic       l4_v;
        logic [3:0] l4_i;
        begin
            for (int unsigned j = 0; j < 8; j = j + 1) begin
                l1_v[j] = m[2 * j] | m[2 * j + 1];
                l1_i[j] = m[2 * j + 1] ? 1'b1 : 1'b0;
            end
            for (int unsigned j = 0; j < 4; j = j + 1) begin
                l2_v[j]          = l1_v[2 * j] | l1_v[2 * j + 1];
                l2_i[2*j +: 2]   = l1_v[2 * j + 1] ? {1'b1, l1_i[2 * j + 1]} : {1'b0, l1_i[2 * j]};
            end
            for (int unsigned j = 0; j < 2; j = j + 1) begin
                l3_v[j]          = l2_v[2 * j] | l2_v[2 * j + 1];
                l3_i[3*j +: 3]   = l2_v[2 * j + 1] ? {1'b1, l2_i[4*j+2 +: 2]} : {1'b0, l2_i[4*j +: 2]};
            end
            l4_v = l3_v[0] | l3_v[1];
            l4_i = l3_v[1] ? {1'b1, l3_i[5:3]} : {1'b0, l3_i[2:0]};
            prio16_hi = {l4_v, l4_i};
        end
    endfunction

    // Balanced binary-tree mux helpers (O(log N) depth, zero `$shiftx` x-bits in AIGER formal)
    function automatic logic [43:0] read_pg_ppn(
        input logic [EFF_PG_N-1:0][43:0] tbl,
        input logic [PG_IDX_W-1:0]       idx
    );
        logic [15:0][43:0] p0_v;
        logic [7:0][43:0]  l1_v;
        logic [3:0][43:0]  l2_v;
        logic [1:0][43:0]  l3_v;
        logic [3:0]        i4_v;
        begin
            p0_v = '0;
            for (int unsigned p = 0; p < EFF_PG_N; p = p + 1) begin
                p0_v[p] = tbl[p];
            end
            i4_v = 4'(idx);
            for (int unsigned j = 0; j < 8; j = j + 1) l1_v[j] = i4_v[0] ? p0_v[2*j + 1] : p0_v[2*j];
            for (int unsigned j = 0; j < 4; j = j + 1) l2_v[j] = i4_v[1] ? l1_v[2*j + 1] : l1_v[2*j];
            for (int unsigned j = 0; j < 2; j = j + 1) l3_v[j] = i4_v[2] ? l2_v[2*j + 1] : l2_v[2*j];
            read_pg_ppn = i4_v[3] ? l3_v[1] : l3_v[0];
        end
    endfunction

    function automatic logic [PG_IDX_W-1:0] read_ent_pg(
        input logic [EFF_SETS-1:0][PG_IDX_W-1:0] arr,
        input logic [SET_W-1:0]                  s_idx
    );
        logic [255:0][PG_IDX_W-1:0] p0_v;
        logic [127:0][PG_IDX_W-1:0] l1_v;
        logic [63:0][PG_IDX_W-1:0]  l2_v;
        logic [31:0][PG_IDX_W-1:0]  l3_v;
        logic [15:0][PG_IDX_W-1:0]  l4_v;
        logic [7:0][PG_IDX_W-1:0]   l5_v;
        logic [3:0][PG_IDX_W-1:0]   l6_v;
        logic [1:0][PG_IDX_W-1:0]   l7_v;
        logic [7:0]                 i8_v;
        begin
            p0_v = '0;
            for (int unsigned s = 0; s < EFF_SETS; s = s + 1) begin
                p0_v[s] = arr[s];
            end
            i8_v = 8'(s_idx);
            // MSB-first mux tree: eliminates unused top levels for EFF_SETS<256 and cuts s_idx[0] fanout to 1
            for (int unsigned j = 0; j < 128; j = j + 1) l1_v[j] = i8_v[7] ? p0_v[j + 128] : p0_v[j];
            for (int unsigned j = 0; j < 64;  j = j + 1) l2_v[j] = i8_v[6] ? l1_v[j + 64]  : l1_v[j];
            for (int unsigned j = 0; j < 32;  j = j + 1) l3_v[j] = i8_v[5] ? l2_v[j + 32]  : l2_v[j];
            for (int unsigned j = 0; j < 16;  j = j + 1) l4_v[j] = i8_v[4] ? l3_v[j + 16]  : l3_v[j];
            for (int unsigned j = 0; j < 8;   j = j + 1) l5_v[j] = i8_v[3] ? l4_v[j + 8]   : l4_v[j];
            for (int unsigned j = 0; j < 4;   j = j + 1) l6_v[j] = i8_v[2] ? l5_v[j + 4]   : l5_v[j];
            for (int unsigned j = 0; j < 2;   j = j + 1) l7_v[j] = i8_v[1] ? l6_v[j + 2]   : l6_v[j];
            read_ent_pg = i8_v[0] ? l7_v[1] : l7_v[0];
        end
    endfunction

    function automatic logic read_set_bit(
        input logic [EFF_SETS-1:0] vec,
        input logic [SET_W-1:0]    s_idx
    );
        logic [255:0] p0_v;
        logic [127:0] l1_v;
        logic [63:0]  l2_v;
        logic [31:0]  l3_v;
        logic [15:0]  l4_v;
        logic [7:0]   l5_v;
        logic [3:0]   l6_v;
        logic [1:0]   l7_v;
        logic [7:0]   i8_v;
        begin
            p0_v = 256'd0;
            for (int unsigned s = 0; s < EFF_SETS; s = s + 1) begin
                p0_v[s] = vec[s];
            end
            i8_v = 8'(s_idx);
            // MSB-first mux tree: eliminates unused top levels for EFF_SETS<256 and cuts s_idx[0] fanout to 1
            for (int unsigned j = 0; j < 128; j = j + 1) l1_v[j] = i8_v[7] ? p0_v[j + 128] : p0_v[j];
            for (int unsigned j = 0; j < 64;  j = j + 1) l2_v[j] = i8_v[6] ? l1_v[j + 64]  : l1_v[j];
            for (int unsigned j = 0; j < 32;  j = j + 1) l3_v[j] = i8_v[5] ? l2_v[j + 32]  : l2_v[j];
            for (int unsigned j = 0; j < 16;  j = j + 1) l4_v[j] = i8_v[4] ? l3_v[j + 16]  : l3_v[j];
            for (int unsigned j = 0; j < 8;   j = j + 1) l5_v[j] = i8_v[3] ? l4_v[j + 8]   : l4_v[j];
            for (int unsigned j = 0; j < 4;   j = j + 1) l6_v[j] = i8_v[2] ? l5_v[j + 4]   : l5_v[j];
            for (int unsigned j = 0; j < 2;   j = j + 1) l7_v[j] = i8_v[1] ? l6_v[j + 2]   : l6_v[j];
            read_set_bit = i8_v[0] ? l7_v[1] : l7_v[0];
        end
    endfunction

    function automatic logic read_pg_bit(
        input logic [EFF_PG_N-1:0] vec,
        input logic [PG_IDX_W-1:0] p_idx
    );
        logic [15:0] p0_v;
        logic [7:0]  l1_v;
        logic [3:0]  l2_v;
        logic [1:0]  l3_v;
        logic [3:0]  i4_v;
        begin
            p0_v = 16'd0;
            for (int unsigned p = 0; p < EFF_PG_N; p = p + 1) begin
                p0_v[p] = vec[p];
            end
            i4_v = 4'(p_idx);
            for (int unsigned j = 0; j < 8; j = j + 1) l1_v[j] = i4_v[0] ? p0_v[2*j + 1] : p0_v[2*j];
            for (int unsigned j = 0; j < 4; j = j + 1) l2_v[j] = i4_v[1] ? l1_v[2*j + 1] : l1_v[2*j];
            for (int unsigned j = 0; j < 2; j = j + 1) l3_v[j] = i4_v[2] ? l2_v[2*j + 1] : l2_v[2*j];
            read_pg_bit = i4_v[3] ? l3_v[1] : l3_v[0];
        end
    endfunction

    // -------------------------------------------------------------------------
    // Compact Resettable Control State, Shared Context Bank & Shadow Page Table
    // (Packed vectors keep Yosys from creating fake multi-port `$mem_v2` cells)
    // -------------------------------------------------------------------------
    logic [WAYS-1:0][EFF_SETS-1:0] valid_q;
    logic [EFF_SETS-1:0]           lru_q;

    // Shared active context register bank (eliminates 96b/entry replication)
    logic                          ctx_valid_q;
    logic [3:0]                    ctx_epoch_q;
    logic [15:0]                   ctx_asid_q;
    logic [31:0]                   ctx_pack_hash_q;
    logic [7:0]                    ctx_decode_epoch_q;
    logic [15:0]                   ctx_code_gen_q;
    logic [23:0]                   ctx_va_hi_q;

    // Compact 16-entry shadow physical-page table (`cbc_pg_tbl`)
    logic [EFF_PG_N-1:0]           pg_tbl_valid_q;
    logic [PG_IDX_W-1:0]           pg_tbl_rr_q;

    logic                          inv_ack_q;
    logic [31:0]                   hit_ctr_q;
    logic [31:0]                   miss_ctr_q;
    logic [31:0]                   inv_ctr_q;
    logic [31:0]                   scrub_ctr_q;

    // -------------------------------------------------------------------------
    // Unreset Clock-Only Shadow Page PPNs & Per-Entry 9-bit Page Index Meta
    // (Packed registers, always guarded by resettable valid bits; slang-tidy clean)
    // -------------------------------------------------------------------------
    logic [EFF_PG_N-1:0][43:0]                   pg_tbl_ppn_q;
    logic [WAYS-1:0][EFF_SETS-1:0][PG_IDX_W-1:0] ent_pg_idx_q;
    logic [WAYS-1:0][EFF_SETS-1:0]               ent_cross_page_q;
    logic [WAYS-1:0][EFF_SETS-1:0][PG_IDX_W-1:0] ent_pg_hi_idx_q;

    // -------------------------------------------------------------------------
    // Set Hashing & Compressed Tag Slice Signals
    // -------------------------------------------------------------------------
    logic [SET_W-1:0]    lk_set_c;
    logic [SET_W-1:0]    rf_set_c;
    logic [VA_TAG_W-1:0] lk_va_tag_c;
    logic [VA_TAG_W-1:0] rf_va_tag_c;

    assign lk_set_c    = va_pc_i[SET_W-1:0] ^ va_pc_i[(2 * SET_W) - 1 : SET_W];
    assign rf_set_c    = refill_va_pc_i[SET_W-1:0] ^ refill_va_pc_i[(2 * SET_W) - 1 : SET_W];
    assign lk_va_tag_c = va_pc_i[VA_LO_MSB:SET_W];
    assign rf_va_tag_c = refill_va_pc_i[VA_LO_MSB:SET_W];

    // -------------------------------------------------------------------------
    // Shared Context & Balanced Shadow Physical-Page Table Match / Allocation
    // -------------------------------------------------------------------------
    logic                ctx_lowfreq_mismatch_c;
    logic                ctx_lk_match_c;
    logic                ctx_rf_match_c;
    logic [3:0]          rf_next_ctx_epoch_c;

    logic [EFF_PG_N-1:0] lk_pg_mask_c;
    logic [EFF_PG_N-1:0] inv_pg_mask_c;
    logic [EFF_PG_N-1:0] rf_pg_lo_mask_c;
    logic [EFF_PG_N-1:0] rf_pg_hi_mask_c;

    logic                rf_hi_distinct_c;
    logic                rf_pg_lo_hit_c;
    logic [PG_IDX_W-1:0] rf_pg_lo_hit_idx_c;
    logic                rf_pg_hi_hit_c;
    logic [PG_IDX_W-1:0] rf_pg_hi_hit_idx_c;

    logic [PG_IDX_W-1:0] rf_pg_lo_idx_c;
    logic                rf_pg_lo_wr_c;
    logic                rf_pg_lo_evict_c;
    logic [PG_IDX_W-1:0] rf_pg_hi_idx_c;
    logic                rf_pg_hi_wr_c;
    logic                rf_pg_hi_evict_c;
    logic [EFF_PG_N-1:0] rf_pg_evict_mask_c;
    logic [PG_IDX_W-1:0] rf_pg_rr_next_c;

    always_comb begin : comb_ctx_and_pg_tbl
        logic [15:0]         lo_m16_v;
        logic [15:0]         hi_m16_v;
        logic [15:0]         free_m16_v;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [4:0]          lo_enc_v;
        logic [4:0]          hi_enc_v;
        logic [4:0]          f0_enc_v;
        logic [4:0]          f1_enc_v;
        /* verilator lint_on UNUSEDSIGNAL */
        logic                free0_found_v;
        logic [PG_IDX_W-1:0] free0_idx_v;
        logic                free1_found_v;
        logic [PG_IDX_W-1:0] free1_idx_v;
        logic [PG_IDX_W-1:0] cand_lo_v;
        logic [PG_IDX_W-1:0] cand_hi_v;

        ctx_lowfreq_mismatch_c = ctx_valid_q &&
                                 ((asid_i         != ctx_asid_q) ||
                                  (pack_hash_i    != ctx_pack_hash_q) ||
                                  (decode_epoch_i != ctx_decode_epoch_q) ||
                                  (code_gen_i     != ctx_code_gen_q));

        ctx_lk_match_c = ctx_valid_q &&
                         (asid_i         == ctx_asid_q) &&
                         (pack_hash_i    == ctx_pack_hash_q) &&
                         (decode_epoch_i == ctx_decode_epoch_q) &&
                         (code_gen_i     == ctx_code_gen_q) &&
                         (va_pc_i[63:40] == ctx_va_hi_q);

        ctx_rf_match_c = ctx_valid_q &&
                         (refill_asid_i         == ctx_asid_q) &&
                         (refill_pack_hash_i    == ctx_pack_hash_q) &&
                         (refill_decode_epoch_i == ctx_decode_epoch_q) &&
                         (refill_code_gen_i     == ctx_code_gen_q) &&
                         (refill_va_pc_i[63:40] == ctx_va_hi_q);

        rf_next_ctx_epoch_c = ctx_rf_match_c ? ctx_epoch_q
                            : (ctx_valid_q ? (ctx_epoch_q + 4'd1) : ctx_epoch_q);

        lo_m16_v   = 16'd0;
        hi_m16_v   = 16'd0;
        free_m16_v = 16'd0;
        for (int unsigned p = 0; p < EFF_PG_N; p = p + 1) begin
            lk_pg_mask_c[p]    = pg_tbl_valid_q[p] && (pg_tbl_ppn_q[p] == phys_page_i);
            inv_pg_mask_c[p]   = pg_tbl_valid_q[p] && (pg_tbl_ppn_q[p] == inv_phys_page_i);
            rf_pg_lo_mask_c[p] = pg_tbl_valid_q[p] && (pg_tbl_ppn_q[p] == refill_phys_page_i);
            rf_pg_hi_mask_c[p] = pg_tbl_valid_q[p] && (pg_tbl_ppn_q[p] == refill_phys_page_hi_i);
            lo_m16_v[p]        = rf_pg_lo_mask_c[p];
            hi_m16_v[p]        = rf_pg_hi_mask_c[p];
            free_m16_v[p]      = !pg_tbl_valid_q[p];
        end

        // 4 parallel 4-level binary trees (zero serial lo->hi priority chain!)
        lo_enc_v = prio16_lo(lo_m16_v);
        hi_enc_v = prio16_lo(hi_m16_v);
        f0_enc_v = prio16_lo(free_m16_v);
        f1_enc_v = prio16_hi(free_m16_v);

        rf_hi_distinct_c   = refill_cross_page_i && (refill_phys_page_hi_i != refill_phys_page_i);
        rf_pg_lo_hit_c     = lo_enc_v[4];
        rf_pg_lo_hit_idx_c = lo_enc_v[PG_IDX_W-1:0];
        rf_pg_hi_hit_c     = hi_enc_v[4];
        rf_pg_hi_hit_idx_c = hi_enc_v[PG_IDX_W-1:0];
        free0_found_v      = f0_enc_v[4];
        free0_idx_v        = f0_enc_v[PG_IDX_W-1:0];
        free1_idx_v        = f1_enc_v[PG_IDX_W-1:0];

        rf_pg_lo_idx_c     = {PG_IDX_W{1'b0}};
        rf_pg_lo_wr_c      = 1'b0;
        rf_pg_lo_evict_c   = 1'b0;
        rf_pg_hi_idx_c     = {PG_IDX_W{1'b0}};
        rf_pg_hi_wr_c      = 1'b0;
        rf_pg_hi_evict_c   = 1'b0;
        rf_pg_evict_mask_c = {EFF_PG_N{1'b0}};
        rf_pg_rr_next_c    = pg_tbl_rr_q;
        cand_lo_v          = pg_tbl_rr_q;
        cand_hi_v          = pg_tbl_rr_q;
        free1_found_v      = 1'b0;

        if (!ctx_rf_match_c) begin
            // Context switch / fresh context: reset shadow table cleanly to slot 0 (+ slot 1 if cross-page)
            rf_pg_lo_idx_c  = {PG_IDX_W{1'b0}};
            rf_pg_lo_wr_c   = 1'b1;
            rf_pg_hi_idx_c  = rf_hi_distinct_c ? PG_IDX_W'(1) : {PG_IDX_W{1'b0}};
            rf_pg_hi_wr_c   = rf_hi_distinct_c;
            rf_pg_rr_next_c = {PG_IDX_W{1'b0}};
        end else begin
            // Low page lookup or allocation
            if (rf_pg_lo_hit_c) begin
                rf_pg_lo_idx_c = rf_pg_lo_hit_idx_c;
            end else if (free0_found_v) begin
                rf_pg_lo_idx_c = free0_idx_v;
                rf_pg_lo_wr_c  = 1'b1;
            end else begin
                if (rf_hi_distinct_c && rf_pg_hi_hit_c && (cand_lo_v == rf_pg_hi_hit_idx_c)) begin
                    cand_lo_v = pg_tbl_rr_q + PG_IDX_W'(1);
                end
                rf_pg_lo_idx_c                = cand_lo_v;
                rf_pg_lo_wr_c                 = 1'b1;
                rf_pg_lo_evict_c              = 1'b1;
                rf_pg_evict_mask_c[cand_lo_v] = 1'b1;
            end

            // High page lookup or allocation (parallel top-down free1 != free0)
            free1_found_v = f1_enc_v[4] && (free1_idx_v != rf_pg_lo_idx_c);
            if (refill_cross_page_i) begin
                if (!rf_hi_distinct_c) begin
                    rf_pg_hi_idx_c = rf_pg_lo_idx_c;
                end else if (rf_pg_hi_hit_c) begin
                    rf_pg_hi_idx_c = rf_pg_hi_hit_idx_c;
                end else if (free1_found_v) begin
                    rf_pg_hi_idx_c = free1_idx_v;
                    rf_pg_hi_wr_c  = 1'b1;
                end else begin
                    cand_hi_v = (pg_tbl_rr_q == rf_pg_lo_idx_c)
                              ? (pg_tbl_rr_q + PG_IDX_W'(1))
                              : pg_tbl_rr_q;
                    rf_pg_hi_idx_c                = cand_hi_v;
                    rf_pg_hi_wr_c                 = 1'b1;
                    rf_pg_hi_evict_c              = 1'b1;
                    rf_pg_evict_mask_c[cand_hi_v] = 1'b1;
                end
            end

            if (rf_pg_lo_evict_c && rf_pg_hi_evict_c) begin
                rf_pg_rr_next_c = pg_tbl_rr_q + PG_IDX_W'(2);
            end else if (rf_pg_lo_evict_c || rf_pg_hi_evict_c) begin
                rf_pg_rr_next_c = pg_tbl_rr_q + PG_IDX_W'(1);
            end
        end
    end

    // -------------------------------------------------------------------------
    // Per-Way Compressed Tag 1D `$mem_v2` SRAMs (Clock-Only Unreset, 1R1W)
    // -------------------------------------------------------------------------
    logic             perm_gate_c;
    logic             inv_block_lk_c;
    logic             inv_block_rf_c;
    logic             refill_ok_c;
    logic             tag_rd_conflict_c;
    logic [SET_W-1:0] tag_rd_set_c;
    logic [WAYS-1:0][TAG_W-1:0] way_tag_rd_w;
    logic [TAG_W-1:0] rf_tag_wdata_c;
    logic             rf_victim_way_c;

    assign perm_gate_c       = MUT_SKIP_PERM ? 1'b1 : exec_perm_ok_i;
    assign inv_block_lk_c    = inv_all_i ||
                               (!MUT_STALE_PAGE && inv_page_valid_i && (phys_page_i == inv_phys_page_i));
    assign inv_block_rf_c    = inv_all_i || (!MUT_STALE_PAGE && inv_page_valid_i);
    assign refill_ok_c       = refill_valid_i && !inv_block_rf_c &&
                               (MUT_SKIP_PERM || refill_exec_perm_ok_i);
    assign tag_rd_conflict_c = refill_valid_i && (rf_set_c != lk_set_c);
    assign tag_rd_set_c      = refill_valid_i ? rf_set_c : lk_set_c;
    assign rf_tag_wdata_c    = {rf_va_tag_c, refill_mode_key_i, rf_next_ctx_epoch_c};

    for (genvar gw = 0; gw < WAYS; gw = gw + 1) begin : g_way_tag
        (* ram_style = "block" *) logic [TAG_W-1:0] tag_mem_q [0:EFF_SETS-1];
        logic way_we_c;

        assign way_we_c = refill_ok_c && (rf_victim_way_c == gw[0]);

        always_ff @(posedge clk_i) begin : ff_tag_sram
            if (cold_en_i && way_we_c) begin
                tag_mem_q[rf_set_c] <= rf_tag_wdata_c;
            end
        end

        assign way_tag_rd_w[gw] = tag_mem_q[tag_rd_set_c];
    end

    // -------------------------------------------------------------------------
    // Shared Per-Way Compressed Tag Compare (48b/45b instead of 188b!)
    // -------------------------------------------------------------------------
    logic [WAYS-1:0] way_hit_c;
    logic [WAYS-1:0] rf_match_c;
    logic            hit_way_c;

    always_comb begin : comb_cbc_tag_match
        logic [VA_TAG_W-1:0] cmp_va_v;
        logic [7:0]          cmp_mode_v;
        logic [TAG_W-1:0]    ent_tag_v;
        logic [VA_TAG_W-1:0] ent_va_v;
        logic [7:0]          ent_mode_v;
        logic [3:0]          ent_cepoch_v;
        logic [PG_IDX_W-1:0] ent_pg_lo_lk_v;
        logic                ent_xpg_lk_v;
        logic [PG_IDX_W-1:0] ent_pg_hi_lk_v;
        logic                ent_pg_live_lk_v;
        logic [PG_IDX_W-1:0] ent_pg_lo_rf_v;
        logic                ent_xpg_rf_v;
        logic [PG_IDX_W-1:0] ent_pg_hi_rf_v;
        logic                ent_pg_live_rf_v;
        logic                tag_eq_v;
        logic                cross_inv_v;

        way_hit_c       = {WAYS{1'b0}};
        rf_match_c      = {WAYS{1'b0}};
        hit_way_c       = 1'b0;
        hit_o           = 1'b0;
        rf_victim_way_c = 1'b0;

        cmp_va_v   = refill_valid_i ? rf_va_tag_c       : lk_va_tag_c;
        cmp_mode_v = refill_valid_i ? refill_mode_key_i : mode_key_i;

        for (int unsigned w = 0; w < WAYS; w = w + 1) begin
            ent_tag_v    = way_tag_rd_w[w];
            ent_va_v     = ent_tag_v[TAG_W-1 : 12];
            ent_mode_v   = ent_tag_v[11:4];
            ent_cepoch_v = ent_tag_v[3:0];

            // Decouple FF-array lookup indexing (`lk_set_c`) from `refill_valid_i` (`rf_set_c`)
            // to break the 5-module `bbuf_fire -> i_duc -> i_parsevm` critical path!
            ent_pg_lo_lk_v   = read_ent_pg(ent_pg_idx_q[w], lk_set_c);
            ent_xpg_lk_v     = read_set_bit(ent_cross_page_q[w], lk_set_c);
            ent_pg_hi_lk_v   = read_ent_pg(ent_pg_hi_idx_q[w], lk_set_c);
            ent_pg_live_lk_v = read_pg_bit(pg_tbl_valid_q, ent_pg_lo_lk_v) &&
                               (!ent_xpg_lk_v || read_pg_bit(pg_tbl_valid_q, ent_pg_hi_lk_v));

            ent_pg_lo_rf_v   = read_ent_pg(ent_pg_idx_q[w], rf_set_c);
            ent_xpg_rf_v     = read_set_bit(ent_cross_page_q[w], rf_set_c);
            ent_pg_hi_rf_v   = read_ent_pg(ent_pg_hi_idx_q[w], rf_set_c);
            ent_pg_live_rf_v = read_pg_bit(pg_tbl_valid_q, ent_pg_lo_rf_v) &&
                               (!ent_xpg_rf_v || read_pg_bit(pg_tbl_valid_q, ent_pg_hi_rf_v));

            // Single shared ~45-48b comparator per way (vs 4 x 188b previously!)
            tag_eq_v = (ent_va_v == cmp_va_v) &&
                       (ent_mode_v == cmp_mode_v) &&
                       (ent_cepoch_v == ctx_epoch_q);

            cross_inv_v = !MUT_STALE_PAGE && inv_page_valid_i &&
                          ent_xpg_lk_v && read_pg_bit(inv_pg_mask_c, ent_pg_hi_lk_v);

            if (!tag_rd_conflict_c &&
                read_set_bit(valid_q[w], lk_set_c) &&
                ent_pg_live_lk_v &&
                ctx_lk_match_c &&
                !cross_inv_v &&
                read_pg_bit(lk_pg_mask_c, ent_pg_lo_lk_v) &&
                tag_eq_v) begin
                way_hit_c[w] = 1'b1;
            end

            if (refill_valid_i &&
                read_set_bit(valid_q[w], rf_set_c) &&
                ent_pg_live_rf_v &&
                ctx_rf_match_c &&
                read_pg_bit(rf_pg_lo_mask_c, ent_pg_lo_rf_v) &&
                tag_eq_v) begin
                rf_match_c[w] = 1'b1;
            end
        end

        if (lookup_valid_i && perm_gate_c && !inv_block_lk_c && (way_hit_c != {WAYS{1'b0}})) begin
            hit_o     = 1'b1;
            hit_way_c = way_hit_c[1];
        end

        // Refill target way selection (hit overwrite > invalid way > LRU)
        if (!ctx_rf_match_c) begin
            rf_victim_way_c = 1'b0;
        end else if (rf_match_c[0]) begin
            rf_victim_way_c = 1'b0;
        end else if (rf_match_c[1]) begin
            rf_victim_way_c = 1'b1;
        end else if (!read_set_bit(valid_q[0], rf_set_c)) begin
            rf_victim_way_c = 1'b0;
        end else if (!read_set_bit(valid_q[1], rf_set_c)) begin
            rf_victim_way_c = 1'b1;
        end else begin
            rf_victim_way_c = read_set_bit(lru_q, rf_set_c);
        end
    end

    // -------------------------------------------------------------------------
    // Unified 1D Reset-Free Payload `$mem_v2` SRAM (1W / 1R shared lk/dbg)
    // -------------------------------------------------------------------------
    (* ram_style = "block" *) logic [PAY_W-1:0] pay_mem_q [0:TOTAL_ENTRIES-1];

    logic [SLOT_W-1:0] rf_slot_c;
    logic [SLOT_W-1:0] pay_rd_slot_c;
    logic [PAY_W-1:0]  pay_wdata_c;
    logic [PAY_W-1:0]  pay_rdata_c;

    assign rf_slot_c     = {rf_victim_way_c, rf_set_c};
    assign pay_rd_slot_c = hit_o ? {hit_way_c, lk_set_c} : {dbg_way_i, dbg_set_i};
    assign pay_wdata_c   = {
        refill_mpp_disp_i,
        refill_mpp_base_slot_i,
        refill_mpp_size_i,
        refill_mpp_is_store_i,
        refill_mpp_valid_i,
        refill_insn_len_i,
        refill_template_id_i,
        refill_field3_i,
        refill_field2_i,
        refill_field1_i,
        refill_field0_i
    };

    always_ff @(posedge clk_i) begin : ff_pay_sram
        if (cold_en_i && refill_ok_c) begin
            pay_mem_q[rf_slot_c] <= pay_wdata_c;
        end
    end

    assign pay_rdata_c = pay_mem_q[pay_rd_slot_c];

    // Unpack payload outputs (strictly zeroed on miss)
    assign field0_o             = hit_o ? pay_rdata_c[63:0]    : 64'd0;
    assign field1_o             = hit_o ? pay_rdata_c[127:64]  : 64'd0;
    assign field2_o             = hit_o ? pay_rdata_c[191:128] : 64'd0;
    assign field3_o             = hit_o ? pay_rdata_c[255:192] : 64'd0;
    assign template_id_o        = hit_o ? pay_rdata_c[261:256] : 6'd0;
    assign insn_len_o           = hit_o ? pay_rdata_c[266:262] : 5'd0;
    assign mpp_hint_valid_o     = hit_o ? pay_rdata_c[267]     : 1'b0;
    assign mpp_hint_is_store_o  = hit_o ? pay_rdata_c[268]     : 1'b0;
    assign mpp_hint_size_o      = hit_o ? pay_rdata_c[270:269] : 2'd0;
    assign mpp_hint_base_slot_o = hit_o ? pay_rdata_c[275:271] : 5'd0;
    assign mpp_hint_disp_o      = hit_o ? pay_rdata_c[339:276] : 64'd0;

    // -------------------------------------------------------------------------
    // Unreset Clock-Only Shadow Page PPN & Per-Entry 9-bit Page Index Writes
    // (Constant loop indexing prevents `$shiftx` x-bits in formal AIGER flow)
    // -------------------------------------------------------------------------
    always_ff @(posedge clk_i) begin : ff_pg_meta_unreset
        if (cold_en_i && refill_ok_c) begin
            for (int unsigned p = 0; p < EFF_PG_N; p = p + 1) begin
                if (rf_pg_lo_wr_c && (rf_pg_lo_idx_c == PG_IDX_W'(p))) begin
                    pg_tbl_ppn_q[p] <= refill_phys_page_i;
                end else if (rf_pg_hi_wr_c && (rf_pg_hi_idx_c == PG_IDX_W'(p))) begin
                    pg_tbl_ppn_q[p] <= refill_phys_page_hi_i;
                end
            end
            for (int unsigned w = 0; w < WAYS; w = w + 1) begin
                for (int unsigned s = 0; s < EFF_SETS; s = s + 1) begin
                    if ((rf_victim_way_c == w[0]) && (rf_set_c == SET_W'(s))) begin
                        ent_pg_idx_q[w][s]     <= rf_pg_lo_idx_c;
                        ent_cross_page_q[w][s] <= refill_cross_page_i;
                        ent_pg_hi_idx_q[w][s]  <= refill_cross_page_i
                                                  ? rf_pg_hi_idx_c
                                                  : {PG_IDX_W{1'b0}};
                    end
                end
            end
        end
    end

    // Shared 16-bit page-kill mask (unifies inv_page_valid_i and pg_tbl eviction scan!)
    logic [EFF_PG_N-1:0]           pg_kill_mask_c;
    logic [WAYS-1:0][EFF_SETS-1:0] entry_pg_kill_c;
    logic                          any_entry_pg_kill_c;

    always_comb begin : comb_pg_kill_scan
        pg_kill_mask_c = {EFF_PG_N{1'b0}};
        if (!inv_all_i) begin
            if (inv_page_valid_i && !MUT_STALE_PAGE) begin
                pg_kill_mask_c = inv_pg_mask_c;
            end else if (!inv_page_valid_i && refill_ok_c && ctx_rf_match_c &&
                         (rf_pg_lo_evict_c || rf_pg_hi_evict_c)) begin
                pg_kill_mask_c = rf_pg_evict_mask_c;
            end
        end

        for (int unsigned w = 0; w < WAYS; w = w + 1) begin
            for (int unsigned s = 0; s < EFF_SETS; s = s + 1) begin
                entry_pg_kill_c[w][s] = valid_q[w][s] &&
                                        (read_pg_bit(pg_kill_mask_c, ent_pg_idx_q[w][s]) ||
                                         (ent_cross_page_q[w][s] &&
                                          read_pg_bit(pg_kill_mask_c, ent_pg_hi_idx_q[w][s])));
            end
        end
        any_entry_pg_kill_c = |entry_pg_kill_c;
    end

    // Pre-incremented 32-bit counters (hides 32b adder latency completely off hit_o/scrub critical path!)
    logic [31:0] hit_ctr_inc_c;
    logic [31:0] miss_ctr_inc_c;
    logic [31:0] inv_ctr_inc_c;
    logic [31:0] scrub_ctr_inc_c;

    assign hit_ctr_inc_c   = hit_ctr_q   + 32'd1;
    assign miss_ctr_inc_c  = miss_ctr_q  + 32'd1;
    assign inv_ctr_inc_c   = inv_ctr_q   + 32'd1;
    assign scrub_ctr_inc_c = scrub_ctr_q + 32'd1;

    // -------------------------------------------------------------------------
    // Main Resettable Control, Valid, Context Bank & Page-Table State Machine
    // -------------------------------------------------------------------------
    always_ff @(posedge clk_i) begin : ff_cbc_ctrl
        if (!rst_n_i) begin
            valid_q            <= '0;
            lru_q              <= {EFF_SETS{1'b0}};
            ctx_valid_q        <= 1'b0;
            ctx_epoch_q        <= 4'd0;
            ctx_asid_q         <= 16'd0;
            ctx_pack_hash_q    <= 32'd0;
            ctx_decode_epoch_q <= 8'd0;
            ctx_code_gen_q     <= 16'd0;
            ctx_va_hi_q        <= 24'd0;
            pg_tbl_valid_q     <= {EFF_PG_N{1'b0}};
            pg_tbl_rr_q        <= {PG_IDX_W{1'b0}};
            inv_ack_q          <= 1'b0;
            hit_ctr_q          <= 32'd0;
            miss_ctr_q         <= 32'd0;
            inv_ctr_q          <= 32'd0;
            scrub_ctr_q        <= 32'd0;
        end else if (cold_en_i) begin
            logic scrub_inc_v;
            scrub_inc_v = 1'b0;
            inv_ack_q  <= 1'b0;

            if (lookup_valid_i) begin
                if (hit_o) begin
                    hit_ctr_q       <= hit_ctr_inc_c;
                    lru_q[lk_set_c] <= ~hit_way_c;
                end else if (!lookup_is_spec_i) begin
                    miss_ctr_q <= miss_ctr_inc_c;
                end
            end

            // Precedence: inv_all > inv_page > refill > idle low-freq context switch
            if (inv_all_i) begin
                valid_q        <= '0;
                lru_q          <= {EFF_SETS{1'b0}};
                pg_tbl_valid_q <= {EFF_PG_N{1'b0}};
                pg_tbl_rr_q    <= {PG_IDX_W{1'b0}};
                ctx_valid_q    <= 1'b0;
                ctx_epoch_q    <= ctx_epoch_q + 4'd1;
                inv_ack_q      <= 1'b1;
                inv_ctr_q      <= inv_ctr_inc_c;
                scrub_inc_v     = 1'b1;
            end else if (inv_page_valid_i) begin
                if (!MUT_STALE_PAGE) begin
                    pg_tbl_valid_q <= pg_tbl_valid_q & ~inv_pg_mask_c;
                    valid_q        <= valid_q & ~entry_pg_kill_c;
                    if (any_entry_pg_kill_c) begin
                        scrub_inc_v = 1'b1;
                    end
                end
                inv_ack_q <= 1'b1;
                inv_ctr_q <= inv_ctr_inc_c;
            end else if (refill_ok_c) begin
                if (!ctx_rf_match_c) begin
                    // Context switch / cold start: flash-invalidate old entries & reset shadow page table
                    valid_q            <= '0;
                    lru_q              <= {EFF_SETS{1'b0}};
                    pg_tbl_valid_q     <= {EFF_PG_N{1'b0}};
                    ctx_valid_q        <= 1'b1;
                    ctx_epoch_q        <= rf_next_ctx_epoch_c;
                    ctx_asid_q         <= refill_asid_i;
                    ctx_pack_hash_q    <= refill_pack_hash_i;
                    ctx_decode_epoch_q <= refill_decode_epoch_i;
                    ctx_code_gen_q     <= refill_code_gen_i;
                    ctx_va_hi_q        <= refill_va_pc_i[63:40];
                    if (ctx_valid_q) begin
                        scrub_inc_v = 1'b1;
                    end
                end else begin
                    // Same context: invalidate entries referencing any evicted shadow page slot
                    if (rf_pg_lo_evict_c || rf_pg_hi_evict_c) begin
                        valid_q     <= valid_q & ~entry_pg_kill_c;
                        scrub_inc_v  = 1'b1;
                    end
                    if ((rf_victim_way_c ? read_set_bit(valid_q[1], rf_set_c)
                                         : read_set_bit(valid_q[0], rf_set_c)) &&
                        !rf_match_c[rf_victim_way_c]) begin
                        scrub_inc_v = 1'b1;
                    end
                end

                // Install refilled entry & shadow page table valid bits
                for (int unsigned p = 0; p < EFF_PG_N; p = p + 1) begin
                    if ((rf_pg_lo_wr_c && (rf_pg_lo_idx_c == PG_IDX_W'(p))) ||
                        (rf_pg_hi_wr_c && (rf_pg_hi_idx_c == PG_IDX_W'(p)))) begin
                        pg_tbl_valid_q[p] <= 1'b1;
                    end
                end
                pg_tbl_rr_q <= rf_pg_rr_next_c;
                for (int unsigned w = 0; w < WAYS; w = w + 1) begin
                    for (int unsigned s = 0; s < EFF_SETS; s = s + 1) begin
                        if ((rf_victim_way_c == w[0]) && (rf_set_c == SET_W'(s))) begin
                            valid_q[w][s] <= 1'b1;
                        end
                    end
                end
                for (int unsigned s = 0; s < EFF_SETS; s = s + 1) begin
                    if (rf_set_c == SET_W'(s)) begin
                        lru_q[s] <= ~rf_victim_way_c;
                    end
                end
            end else if (ctx_lowfreq_mismatch_c) begin
                // Low-frequency context key changed: bump epoch & flash-invalidate cleanly
                valid_q        <= '0;
                lru_q          <= {EFF_SETS{1'b0}};
                pg_tbl_valid_q <= {EFF_PG_N{1'b0}};
                pg_tbl_rr_q    <= {PG_IDX_W{1'b0}};
                ctx_valid_q    <= 1'b0;
                ctx_epoch_q    <= ctx_epoch_q + 4'd1;
                scrub_inc_v     = 1'b1;
            end

            if (scrub_inc_v && !MUT_NO_SCRUB) begin
                scrub_ctr_q <= scrub_ctr_inc_c;
            end
        end
    end

    // -------------------------------------------------------------------------
    // Debug & Cross-Page Physical-Page Observation Outputs
    // -------------------------------------------------------------------------
    logic [PG_IDX_W-1:0] hit_pg_hi_idx_c;
    logic                hit_xpg_c;
    logic [PG_IDX_W-1:0] dbg_pg_lo_idx_c;
    logic                dbg_xpg_c;
    logic [PG_IDX_W-1:0] dbg_pg_hi_idx_c;
    logic                dbg_eff_valid_c;

    assign hit_xpg_c       = hit_way_c ? read_set_bit(ent_cross_page_q[1], lk_set_c)
                                       : read_set_bit(ent_cross_page_q[0], lk_set_c);
    assign hit_pg_hi_idx_c = hit_way_c ? read_ent_pg(ent_pg_hi_idx_q[1], lk_set_c)
                                       : read_ent_pg(ent_pg_hi_idx_q[0], lk_set_c);

    assign dbg_pg_lo_idx_c = dbg_way_i ? read_ent_pg(ent_pg_idx_q[1], dbg_set_i)
                                       : read_ent_pg(ent_pg_idx_q[0], dbg_set_i);
    assign dbg_xpg_c       = dbg_way_i ? read_set_bit(ent_cross_page_q[1], dbg_set_i)
                                       : read_set_bit(ent_cross_page_q[0], dbg_set_i);
    assign dbg_pg_hi_idx_c = dbg_way_i ? read_ent_pg(ent_pg_hi_idx_q[1], dbg_set_i)
                                       : read_ent_pg(ent_pg_hi_idx_q[0], dbg_set_i);
    assign dbg_eff_valid_c = (dbg_way_i ? read_set_bit(valid_q[1], dbg_set_i)
                                        : read_set_bit(valid_q[0], dbg_set_i)) &&
                             read_pg_bit(pg_tbl_valid_q, dbg_pg_lo_idx_c) &&
                             (!dbg_xpg_c || read_pg_bit(pg_tbl_valid_q, dbg_pg_hi_idx_c));

    assign inv_ack_o          = inv_ack_q;
    assign o_hit_ctr_o        = hit_ctr_q;
    assign o_miss_ctr_o       = miss_ctr_q;
    assign o_inv_ctr_o        = inv_ctr_q;
    assign o_scrub_ctr_o      = scrub_ctr_q;
    assign dbg_valid_o        = dbg_eff_valid_c;
    assign dbg_field0_o       = (MUT_NO_SCRUB || dbg_eff_valid_c) ? pay_rdata_c[63:0] : 64'd0;
    assign hit_cross_page_o   = hit_o ? hit_xpg_c : 1'b0;
    assign hit_phys_page_hi_o = (hit_o && hit_xpg_c) ? read_pg_ppn(pg_tbl_ppn_q, hit_pg_hi_idx_c) : 44'd0;
    assign dbg_phys_page_o    = dbg_eff_valid_c ? read_pg_ppn(pg_tbl_ppn_q, dbg_pg_lo_idx_c) : 44'd0;
    assign dbg_cross_page_o   = dbg_eff_valid_c ? dbg_xpg_c : 1'b0;
    assign dbg_phys_page_hi_o = (dbg_eff_valid_c && dbg_xpg_c) ? read_pg_ppn(pg_tbl_ppn_q, dbg_pg_hi_idx_c) : 44'd0;

endmodule : mosaic_chimera_cbc

`default_nettype wire
