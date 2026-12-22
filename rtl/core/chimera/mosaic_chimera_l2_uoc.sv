// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 v3.0 — 4-Layer Hardware-Secured L2/DRAM-Backed Victim UOC
// (`rtl/core/chimera/mosaic_chimera_l2_uoc.sv`)
// ============================================================================
// Strictly R01-Compliant ISA-Agnostic Hardware-Secured L2 Micro-Op Victim Cache:
//   * 128B Paired-Line Entry Format (2x 64B beats, ZERO payload truncation vs
//     `mosaic_chimera_uop_cache.sv`):
//       - Line 0 (512b): {rsvd[27:0], cl_meta[2:0], hdr[104:0], lanes[375:0]}
//         Matches EMIT_W=4 * UOP_W=94 (376b) + HDR_EXT_W=105 (full USTATE_TAG_EN=1
//         header) + {rf_pc[7:6], spans_next_cl} (3b) + 28b zeroed reserved.
//       - Line 1 (512b): {keyed_mac[63:0], valid[0], guest_pc[63:0],
//         phys_ppn[43:0], asid[15:0], vmid[13:0], pack_hash[31:0],
//         decode_epoch[7:0], code_gen[15:0], ustate_entry[7:0], sp_entry[4:0],
//         mode_key[7:0], rsvd[231:0]} = 512b exact.
//   * Layer 1 — Boot-Locked Hardware Region & Authorization Gate:
//       - Refuses ALL lookups & spills unless `l2uoc_en_i && l2uoc_lock_i`
//         (and refuses lookups unless `exec_perm_ok_i`).
//       - Tags every memory master request with dedicated `SRC_L2UOC_HW` so
//         downstream PMP/IOPMP enforces exclusive hardware-only DRAM access.
//       - Strict power-of-two region containment within `[base, base + size_mask]`.
//   * Layer 2 — Hardware Keyed 64-bit MAC Engine (SipHash-2-4-style ARX-64):
//       - Boot-ephemeral 128-bit secret key seeded from `trng_seed_i` (falls
//         back to non-zero hardware salt mixed with cycle entropy if seed==0),
//         never readable by software, auto-rotated on 16-bit `code_gen` wrap.
//       - Authenticates all 512b of Line 0 + all 448b non-MAC bits of Line 1
//         + entry index domain tag in 4 cycles pipelined after Beat 1.
//       - Any MAC mismatch silently drops the line (`lk_rsp_hit_o = 0`),
//         increments `o_mac_err_ctr_o`, and falls back cleanly to cold ParseVM.
//   * Layer 3 — 7-Field Context Isolation, UOP_SYSTEM Spill Ban & Keyed Hash:
//       - Verifies valid + (guest_pc, phys_ppn, asid, vmid, pack_hash,
//         decode_epoch, code_gen) + (ustate_entry, sp_entry, mode_key).
//       - Drops any incoming victim spill with a valid `UOP_SYSTEM` (cls==3'd5,
//         matching `mosaic_uop_pkg::UOP_SYSTEM`) lane or `spill_has_trap_i`.
//       - Keyed ARX set-index hash over (guest_pc, asid, vmid, key[31:0]).
//   * Layer 4 — O(1) Hardware `code_gen_q[15:0]` SMC Invalidation & Key Rotation:
//       - Increments `code_gen_q` in 1 cycle on `coh_inv_valid_i || fence_i_i ||
//         inv_all_i`, marks any in-flight lookup stale, and rotates the 128-bit
//         key on 16'hFFFF -> 16'h0000 wrap.
// ============================================================================

`default_nettype none

module mosaic_chimera_l2_uoc #(
    parameter int unsigned                EMIT_W           = 4,
    parameter int unsigned                UOP_W            = 94,
    parameter int unsigned                HDR_EXT_W        = 105,
    parameter int unsigned                VMID_W           = 14,
    parameter int unsigned                SRC_ID_W         = 4,
    parameter logic [SRC_ID_W-1:0]        SRC_L2UOC_HW     = 4'hE,
    parameter bit                         FORMAL_LIGHT_ARX = 1'b0
) (
    input  logic                          clk_i,
    input  logic                          rst_n_i,

    // Layer 1: Boot-Locked Hardware Region & Authorization Gate
    input  logic                          l2uoc_en_i,
    input  logic                          l2uoc_lock_i,
    input  logic [63:0]                   l2uoc_base_i,
    input  logic [63:0]                   l2uoc_size_mask_i,
    input  logic                          exec_perm_ok_i,

    // Layer 2: Hardware Entropy Seed (never readable by software)
    input  logic [127:0]                  trng_seed_i,
    input  logic                          trng_seed_valid_i = 1'b0,

    // Layer 4: O(1) Coherent SMC / FENCE.I / Global Invalidation
    input  logic                          coh_inv_valid_i,
    input  logic                          fence_i_i,
    input  logic                          inv_all_i,
    output logic [15:0]                   code_gen_o,

    // Lookup Port (L1 UOC Miss -> L2-UOC Probe)
    input  logic                          lk_req_valid_i,
    output logic                          lk_req_ready_o,
    input  logic [63:0]                   lk_req_guest_pc_i,
    input  logic [43:0]                   lk_req_phys_ppn_i,
    input  logic [15:0]                   lk_req_asid_i,
    input  logic [VMID_W-1:0]             lk_req_vmid_i,
    input  logic [31:0]                   lk_req_pack_hash_i,
    input  logic [7:0]                    lk_req_decode_epoch_i,
    input  logic [7:0]                    lk_req_ustate_entry_i,
    input  logic [4:0]                    lk_req_sp_entry_i,
    input  logic [7:0]                    lk_req_mode_key_i = 8'd0,

    output logic                          lk_rsp_valid_o,
    input  logic                          lk_rsp_ready_i    = 1'b1,
    output logic                          lk_rsp_hit_o,
    output logic [EMIT_W*UOP_W-1:0]       lk_rsp_lanes_o,
    output logic [HDR_EXT_W-1:0]          lk_rsp_hdr_o,
    output logic [2:0]                    lk_rsp_cl_meta_o,

    // Victim Spill Port (L1 UOC Eviction -> L2-UOC DRAM Writeback)
    input  logic                          spill_valid_i,
    output logic                          spill_ready_o,
    input  logic [63:0]                   spill_guest_pc_i,
    input  logic [43:0]                   spill_phys_ppn_i,
    input  logic [15:0]                   spill_asid_i,
    input  logic [VMID_W-1:0]             spill_vmid_i,
    input  logic [31:0]                   spill_pack_hash_i,
    input  logic [7:0]                    spill_decode_epoch_i,
    input  logic [7:0]                    spill_ustate_entry_i,
    input  logic [4:0]                    spill_sp_entry_i,
    input  logic [7:0]                    spill_mode_key_i  = 8'd0,
    input  logic [EMIT_W*UOP_W-1:0]       spill_lanes_i,
    input  logic [HDR_EXT_W-1:0]          spill_hdr_i,
    input  logic [2:0]                    spill_cl_meta_i,
    input  logic                          spill_has_trap_i  = 1'b0,

    // 512-bit 2-Beat Memory Master Interface (Beat 0 = Line 0, Beat 1 = Line 1)
    output logic                          mem_req_valid_o,
    input  logic                          mem_req_ready_i,
    output logic                          mem_req_we_o,
    output logic [63:0]                   mem_req_addr_o,
    output logic [511:0]                  mem_req_wdata_o,
    output logic [SRC_ID_W-1:0]           mem_req_src_id_o,
    input  logic                          mem_rsp_valid_i,
    output logic                          mem_rsp_ready_o,
    input  logic [511:0]                  mem_rsp_rdata_i,
    input  logic                          mem_rsp_err_i,

    // Security & Performance Telemetry Counters
    output logic [31:0]                   o_lk_hit_ctr_o,
    output logic [31:0]                   o_lk_miss_ctr_o,
    output logic [31:0]                   o_spill_wr_ctr_o,
    output logic [31:0]                   o_mac_err_ctr_o,
    output logic [31:0]                   o_sys_spill_drop_ctr_o,
    output logic [31:0]                   o_smc_inv_ctr_o,
    output logic [31:0]                   o_key_rot_ctr_o
`ifdef FORMAL
    ,
    output logic [3:0]                    f_state_o,
    output logic [1:0]                    f_sub_o,
    output logic                          f_rsp_hit_o,
    output logic [63:0]                   f_req_line0_addr_o,
    output logic [63:0]                   f_req_line1_addr_o,
    output logic                          f_key_seeded_o,
    output logic                          f_req_stale_o,
    output logic                          f_mac_check_fire_o,
    output logic                          f_mac_match_o,
    output logic                          f_tag_match_o,
    output logic                          f_entry_nonempty_o,
    output logic                          f_spill_buf_has_sys_o,
    output logic                          f_rsp_mac_match_o,
    output logic                          f_rsp_tag_match_o,
    output logic [15:0]                   f_rsp_code_gen_o,
    output logic [15:0]                   f_req_code_gen_o
`endif
);

    // -------------------------------------------------------------------------
    // Local Constants & Format Geometry
    // -------------------------------------------------------------------------
    localparam int unsigned LANES_W       = EMIT_W * UOP_W;                  // 4 * 94 = 376
    localparam int unsigned LINE0_USED_W  = LANES_W + HDR_EXT_W + 3;         // 376 + 105 + 3 = 484
    localparam int unsigned LINE0_RSVD_W  = 512 - LINE0_USED_W;              // 28
    localparam logic [2:0]  UOP_SYSTEM    = 3'd5;                            // Matches mosaic_uop_pkg::UOP_SYSTEM
    localparam int unsigned UOP_CLS_OFF   = 72;                              // cls[2:0] bit offset in UOP_W=94
    localparam int unsigned HDR_VALID_OFF = 51;                              // uop_valid[3:0] bit offset in HDR_EXT_W

    // Non-zero SipHash-2-4 IV & boot-key fallback constants
    localparam logic [63:0] SIP_IV0       = 64'h736F_6D65_7073_6575;
    localparam logic [63:0] SIP_IV1       = 64'h646F_7261_6E64_6F6D;
    localparam logic [63:0] SIP_IV2       = 64'h6C79_6765_6E65_7261;
    localparam logic [63:0] SIP_IV3       = 64'h7465_6462_7974_6573;
    localparam logic [127:0] KEY_FALLBACK = 128'h9E37_79B9_7F4A_7C15_F39C_C060_5CED_C834;
    localparam logic [63:0] KEY_ROT_C0    = 64'hD1B5_4A32_D192_ED03;
    localparam logic [63:0] KEY_ROT_C1    = 64'h94D0_49BB_1331_11EB;

    // Negative-control formal verification mutants (all 0 in production!)
`ifdef MOSAIC_L2UOC_MUTANT_SKIP_MAC
    localparam bit MUT_SKIP_MAC = 1'b1;
`else
    localparam bit MUT_SKIP_MAC = 1'b0;
`endif
`ifdef MOSAIC_L2UOC_MUTANT_ALLOW_SYS_SPILL
    localparam bit MUT_ALLOW_SYS_SPILL = 1'b1;
`else
    localparam bit MUT_ALLOW_SYS_SPILL = 1'b0;
`endif
`ifdef MOSAIC_L2UOC_MUTANT_SKIP_CODE_GEN
    localparam bit MUT_SKIP_CODE_GEN = 1'b1;
`else
    localparam bit MUT_SKIP_CODE_GEN = 1'b0;
`endif

    // FSM states
    localparam logic [3:0] ST_IDLE        = 4'd0;
    localparam logic [3:0] ST_SP_MAC0     = 4'd1;
    localparam logic [3:0] ST_SP_MAC1     = 4'd2;
    localparam logic [3:0] ST_SP_MAC2     = 4'd3;
    localparam logic [3:0] ST_SP_MAC3     = 4'd4;
    localparam logic [3:0] ST_SP_MAC_FIN0 = 4'd5;
    localparam logic [3:0] ST_SP_MAC_FIN1 = 4'd6;
    localparam logic [3:0] ST_SP_WR0      = 4'd7;
    localparam logic [3:0] ST_SP_WR1      = 4'd8;
    localparam logic [3:0] ST_LK_REQ0     = 4'd9;
    localparam logic [3:0] ST_LK_REQ1     = 4'd10;
    localparam logic [3:0] ST_LK_RSP0     = 4'd11;
    localparam logic [3:0] ST_LK_RSP1     = 4'd12;
    localparam logic [3:0] ST_LK_MAC2     = 4'd13;
    localparam logic [3:0] ST_LK_MAC3     = 4'd14;
    localparam logic [3:0] ST_LK_MAC_FIN0 = 4'd15;

    // Extended sub-state bit for ST_LK_MAC_FIN1 / ST_LK_DONE / ST_LK_DRAIN1
    // (kept separate so state_q stays 4b while extra 2b handle finalization & done)
    localparam logic [1:0] SUB_NONE       = 2'd0;
    localparam logic [1:0] SUB_LK_FIN1    = 2'd1;
    localparam logic [1:0] SUB_LK_DONE    = 2'd2;
    localparam logic [1:0] SUB_LK_DRAIN1  = 2'd3;

    // -------------------------------------------------------------------------
    // Helper Functions: SipRound ARX-64 & Keyed Set-Index Hash
    // -------------------------------------------------------------------------
    function automatic logic [63:0] rotl64_13(input logic [63:0] x);
        rotl64_13 = {x[50:0], x[63:51]};
    endfunction

    function automatic logic [63:0] rotl64_16(input logic [63:0] x);
        rotl64_16 = {x[47:0], x[63:48]};
    endfunction

    function automatic logic [63:0] rotl64_17(input logic [63:0] x);
        rotl64_17 = {x[46:0], x[63:47]};
    endfunction

    function automatic logic [63:0] rotl64_21(input logic [63:0] x);
        rotl64_21 = {x[42:0], x[63:43]};
    endfunction

    function automatic logic [63:0] rotl64_32(input logic [63:0] x);
        rotl64_32 = {x[31:0], x[63:32]};
    endfunction

    // Single SipHash ARX-64 round on packed 256-bit state {v3, v2, v1, v0}
    // (Production default FORMAL_LIGHT_ARX=0 uses full 64-bit ARX addition;
    //  optional formal-only FORMAL_LIGHT_ARX=1 uses GF(2) XOR-rotate for fast
    //  multi-cycle cover/mutant reachability without changing FSM or security checks.)
    function automatic logic [255:0] sip_round(input logic [255:0] st_i);
        logic [63:0] v0, v1, v2, v3;
        v0 = st_i[63:0];
        v1 = st_i[127:64];
        v2 = st_i[191:128];
        v3 = st_i[255:192];

        v0 = FORMAL_LIGHT_ARX ? (v0 ^ v1) : (v0 + v1);
        v1 = rotl64_13(v1) ^ v0;
        v0 = rotl64_32(v0);

        v2 = FORMAL_LIGHT_ARX ? (v2 ^ v3) : (v2 + v3);
        v3 = rotl64_16(v3) ^ v2;

        v0 = FORMAL_LIGHT_ARX ? (v0 ^ v3) : (v0 + v3);
        v3 = rotl64_21(v3) ^ v0;

        v2 = FORMAL_LIGHT_ARX ? (v2 ^ v1) : (v2 + v1);
        v1 = rotl64_17(v1) ^ v2;
        v2 = rotl64_32(v2);

        sip_round = {v3, v2, v1, v0};
    endfunction

    // Shared 2-SipRound step with optional 4-word absorb + rotated feed-forward
    function automatic logic [255:0] sip_2round_step(
        input logic [255:0] st_i,
        input logic [255:0] msg_i,
        input logic         absorb_i,
        input logic         fin_xor_i
    );
        logic [255:0] s0_v, s1_v, s2_v;
        logic [63:0]  m0_v, m1_v, m2_v, m3_v;
        m0_v = msg_i[63:0];
        m1_v = msg_i[127:64];
        m2_v = msg_i[191:128];
        m3_v = msg_i[255:192];

        s0_v = absorb_i ? (st_i ^ msg_i) : st_i;
        s1_v = sip_round(s0_v);
        s2_v = sip_round(s1_v);
        if (absorb_i) begin
            s2_v = s2_v ^ {m2_v, m1_v, m0_v, m3_v};
        end
        if (fin_xor_i) begin
            s2_v[191:128] = s2_v[191:128] ^ 64'h0000_0000_0000_00FF;
        end
        sip_2round_step = s2_v;
    endfunction

    // Layer 3 keyed ARX set-index hash (zero multipliers, zero dividers)
    function automatic logic [56:0] calc_entry_idx(
        input logic [63:0]       pc_i,
        input logic [15:0]       asid_i,
        input logic [VMID_W-1:0] vmid_i,
        input logic [31:0]       key32_i,
        input logic [56:0]       idx_mask_i
    );
        logic [63:0] h0_v, h1_v, h2_v;
        logic [15:0] vmid16_v;
        vmid16_v = {{(16-VMID_W){1'b0}}, vmid_i};
        h0_v = pc_i ^ {key32_i, key32_i ^ 32'h9E37_79B9};
        h1_v = {16'd0, asid_i, vmid16_v, key32_i[15:0]} ^ {pc_i[31:0], pc_i[63:32]};
        h0_v = FORMAL_LIGHT_ARX ? (h0_v ^ h1_v) : (h0_v + h1_v);
        h1_v = rotl64_13(h1_v) ^ h0_v;
        h0_v = FORMAL_LIGHT_ARX ? (rotl64_32(h0_v) ^ h1_v) : (rotl64_32(h0_v) + h1_v);
        h2_v = h0_v ^ rotl64_17(h1_v);
        calc_entry_idx = (h2_v[56:0] ^ {50'd0, h2_v[63:57]}) & idx_mask_i;
    endfunction

    // Key rotation ARX step on 16-bit code_gen rollover (guaranteed non-zero)
    function automatic logic [127:0] rotate_key128(
        input logic [127:0] key_i,
        input logic [63:0]  ctr_i
    );
        logic [255:0] st_v;
        logic [127:0] nk_v;
        st_v = {
            key_i[127:64] ^ KEY_ROT_C1,
            key_i[63:0]   ^ (KEY_ROT_C0 ^ ctr_i),
            key_i[127:64] ^ SIP_IV1,
            key_i[63:0]   ^ SIP_IV0
        };
        st_v = sip_round(st_v);
        st_v = sip_round(st_v);
        nk_v = {st_v[255:192] ^ st_v[127:64], st_v[191:128] ^ st_v[63:0]};
        rotate_key128 = (nk_v == 128'd0) ? KEY_FALLBACK : nk_v;
    endfunction

    // -------------------------------------------------------------------------
    // State Registers
    // -------------------------------------------------------------------------
    logic [3:0]   state_q;
    logic [1:0]   sub_q;
    logic [127:0] l2uoc_key_q;
    logic         key_seeded_q;
    logic [15:0]  code_gen_q;
    logic [63:0]  cycle_ctr_q;

    // Shared 256-bit SipHash state & buffered 2x 512b lines
    logic [255:0] mac_st_q;
    logic [511:0] line0_buf_q;
    logic [511:0] line1_buf_q;
    logic         line0_hi_done_q;
    logic         rd_err_q;
    logic         req_stale_q;

    // Captured request metadata
    logic [63:0]       req_guest_pc_q;
    logic [43:0]       req_phys_ppn_q;
    logic [15:0]       req_asid_q;
    logic [VMID_W-1:0] req_vmid_q;
    logic [31:0]       req_pack_hash_q;
    logic [7:0]        req_decode_epoch_q;
    logic [15:0]       req_code_gen_q;
    logic [7:0]        req_ustate_entry_q;
    logic [4:0]        req_sp_entry_q;
    logic [7:0]        req_mode_key_q;
    logic [56:0]       req_entry_idx_q;
    logic [63:0]       req_line0_addr_q;
    logic [63:0]       req_line1_addr_q;

    // Latched lookup response status
    logic         rsp_hit_q;
`ifdef FORMAL
    logic         spill_buf_has_sys_q;
    logic         rsp_mac_match_q;
    logic         rsp_tag_match_q;
`endif

    // Telemetry counters
    logic [31:0]  lk_hit_ctr_q;
    logic [31:0]  lk_miss_ctr_q;
    logic [31:0]  spill_wr_ctr_q;
    logic [31:0]  mac_err_ctr_q;
    logic [31:0]  sys_spill_drop_ctr_q;
    logic [31:0]  smc_inv_ctr_q;
    logic [31:0]  key_rot_ctr_q;

    // -------------------------------------------------------------------------
    // Authorization, SMC & UOP_SYSTEM Spill Filter Combinational Logic
    // -------------------------------------------------------------------------
    logic hw_gate_ok_c;
    logic smc_inv_c;
    logic is_idle_c;
    logic spill_has_sys_c;
    logic [EMIT_W-1:0] spill_uop_valid_c;

    /* verilator lint_off UNUSEDSIGNAL */
    logic [6:0] unused_base_lo_c;
    assign unused_base_lo_c = l2uoc_base_i[6:0];
    /* verilator lint_on UNUSEDSIGNAL */

    // P2-1: Require size_mask[6:0] == 7'h7F (128B-aligned byte mask covering full 2-beat
    // entry [base, base + mask]) so Beat 1 (+0x40..+0x7F) can never escape [base, base + mask].
    assign hw_gate_ok_c      = l2uoc_en_i && l2uoc_lock_i && (l2uoc_size_mask_i[6:0] == 7'h7F);
    assign smc_inv_c         = coh_inv_valid_i || fence_i_i || inv_all_i;
    assign is_idle_c         = (state_q == ST_IDLE) && (sub_q == SUB_NONE);
    assign spill_uop_valid_c = spill_hdr_i[HDR_VALID_OFF +: EMIT_W];

    always_comb begin : comb_spill_sys_check
        spill_has_sys_c = spill_has_trap_i;
        for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
            if (spill_uop_valid_c[k] && (spill_lanes_i[k*UOP_W + UOP_CLS_OFF +: 3] == UOP_SYSTEM)) begin
                spill_has_sys_c = 1'b1;
            end
        end
    end

    // Keyed index & region-contained 128B-aligned addresses for lookup and spill
    logic [56:0] lk_idx_c, sp_idx_c;
    logic [63:0] lk_line0_addr_c, lk_line1_addr_c;
    logic [63:0] sp_line0_addr_c, sp_line1_addr_c;

    assign lk_idx_c        = calc_entry_idx(lk_req_guest_pc_i, lk_req_asid_i, lk_req_vmid_i,
                                            l2uoc_key_q[31:0], l2uoc_size_mask_i[63:7]);
    assign lk_line0_addr_c = {l2uoc_base_i[63:7], 7'd0} + {lk_idx_c, 7'd0};
    assign lk_line1_addr_c = lk_line0_addr_c | 64'd64;

    assign sp_idx_c        = calc_entry_idx(spill_guest_pc_i, spill_asid_i, spill_vmid_i,
                                            l2uoc_key_q[31:0], l2uoc_size_mask_i[63:7]);
    assign sp_line0_addr_c = {l2uoc_base_i[63:7], 7'd0} + {sp_idx_c, 7'd0};
    assign sp_line1_addr_c = sp_line0_addr_c | 64'd64;

    // Handshake accept signals (Lookup has priority over Victim Spill in IDLE)
    logic accept_lk_c;
    logic accept_sp_drop_c;
    logic accept_sp_wr_c;

    assign lk_req_ready_o   = is_idle_c && key_seeded_q && hw_gate_ok_c && exec_perm_ok_i && !smc_inv_c;
    assign accept_lk_c      = lk_req_valid_i && lk_req_ready_o;

    assign spill_ready_o    = is_idle_c && key_seeded_q && hw_gate_ok_c && !smc_inv_c && !accept_lk_c;
    assign accept_sp_drop_c = spill_valid_i && spill_ready_o && (!MUT_ALLOW_SYS_SPILL && spill_has_sys_c);
    assign accept_sp_wr_c   = spill_valid_i && spill_ready_o && (MUT_ALLOW_SYS_SPILL || !spill_has_sys_c);

    // -------------------------------------------------------------------------
    // Shared SipHash-2-4-Style ARX-64 Pipeline Step (1 Shared 2-Round Datapath)
    // -------------------------------------------------------------------------
    logic [255:0] mac_iv_c;
    logic [255:0] mac_in_st_c;
    logic [255:0] mac_in_msg_c;
    logic         mac_absorb_c;
    logic         mac_fin_xor_c;
    logic [255:0] mac_next_st_c;
    logic [63:0]  mac_digest_c;
    logic [63:0]  domain_word_c;

    assign mac_iv_c = {
        l2uoc_key_q[127:64] ^ SIP_IV3,
        l2uoc_key_q[63:0]   ^ SIP_IV2,
        l2uoc_key_q[127:64] ^ SIP_IV1,
        l2uoc_key_q[63:0]   ^ SIP_IV0
    };
    assign domain_word_c = {7'h78, req_entry_idx_q};

    always_comb begin : comb_mac_mux
        mac_in_st_c   = mac_st_q;
        mac_in_msg_c  = 256'd0;
        mac_absorb_c  = 1'b0;
        mac_fin_xor_c = 1'b0;

        if (sub_q == SUB_LK_FIN1) begin
            mac_in_st_c   = mac_st_q;
            mac_absorb_c  = 1'b0;
            mac_fin_xor_c = 1'b0;
        end else begin
            case (state_q)
                ST_SP_MAC0: begin
                    mac_in_st_c   = mac_iv_c;
                    mac_in_msg_c  = line0_buf_q[255:0];
                    mac_absorb_c  = 1'b1;
                end
                ST_SP_MAC1: begin
                    mac_in_st_c   = mac_st_q;
                    mac_in_msg_c  = line0_buf_q[511:256];
                    mac_absorb_c  = 1'b1;
                end
                ST_SP_MAC2: begin
                    mac_in_st_c   = mac_st_q;
                    mac_in_msg_c  = line1_buf_q[255:0];
                    mac_absorb_c  = 1'b1;
                end
                ST_SP_MAC3: begin
                    mac_in_st_c   = mac_st_q;
                    mac_in_msg_c  = {domain_word_c, line1_buf_q[447:256]};
                    mac_absorb_c  = 1'b1;
                    mac_fin_xor_c = 1'b1;
                end
                ST_SP_MAC_FIN0,
                ST_SP_MAC_FIN1: begin
                    mac_in_st_c   = mac_st_q;
                    mac_absorb_c  = 1'b0;
                end
                ST_LK_RSP0: begin
                    mac_in_st_c   = mac_iv_c;
                    mac_in_msg_c  = mem_rsp_rdata_i[255:0];
                    mac_absorb_c  = 1'b1;
                end
                ST_LK_RSP1: begin
                    mac_in_st_c   = mac_st_q;
                    mac_in_msg_c  = line0_buf_q[511:256];
                    mac_absorb_c  = 1'b1;
                end
                ST_LK_MAC2: begin
                    mac_in_st_c   = mac_st_q;
                    mac_in_msg_c  = line1_buf_q[255:0];
                    mac_absorb_c  = 1'b1;
                end
                ST_LK_MAC3: begin
                    mac_in_st_c   = mac_st_q;
                    mac_in_msg_c  = {domain_word_c, line1_buf_q[447:256]};
                    mac_absorb_c  = 1'b1;
                    mac_fin_xor_c = 1'b1;
                end
                ST_LK_MAC_FIN0: begin
                    mac_in_st_c   = mac_st_q;
                    mac_absorb_c  = 1'b0;
                end
                default: begin
                    mac_in_st_c   = mac_st_q;
                    mac_absorb_c  = 1'b0;
                end
            endcase
        end
    end

    assign mac_next_st_c = sip_2round_step(mac_in_st_c, mac_in_msg_c, mac_absorb_c, mac_fin_xor_c);
    assign mac_digest_c  = mac_next_st_c[63:0]    ^ mac_next_st_c[127:64] ^
                           mac_next_st_c[191:128] ^ mac_next_st_c[255:192];

    // -------------------------------------------------------------------------
    // Line 1 Unpack & 7+2 Field Tag + Keyed MAC Verification
    // -------------------------------------------------------------------------
    logic [63:0]       r_stored_mac_c;
    logic              r_valid_c;
    logic [63:0]       r_guest_pc_c;
    logic [43:0]       r_phys_ppn_c;
    logic [15:0]       r_asid_c;
    logic [VMID_W-1:0] r_vmid_c;
    logic [31:0]       r_pack_hash_c;
    logic [7:0]        r_decode_epoch_c;
    logic [15:0]       r_code_gen_c;
    logic [7:0]        r_ustate_entry_c;
    logic [4:0]        r_sp_entry_c;
    logic [7:0]        r_mode_key_c;

    assign r_stored_mac_c   = line1_buf_q[511:448];
    assign r_valid_c        = line1_buf_q[447];
    assign r_guest_pc_c     = line1_buf_q[446:383];
    assign r_phys_ppn_c     = line1_buf_q[382:339];
    assign r_asid_c         = line1_buf_q[338:323];
    assign r_vmid_c         = line1_buf_q[309 +: VMID_W];
    assign r_pack_hash_c    = line1_buf_q[308:277];
    assign r_decode_epoch_c = line1_buf_q[276:269];
    assign r_code_gen_c     = line1_buf_q[268:253];
    assign r_ustate_entry_c = line1_buf_q[252:245];
    assign r_sp_entry_c     = line1_buf_q[244:240];
    assign r_mode_key_c     = line1_buf_q[239:232];

    logic mac_check_fire_c;
    logic mac_match_c;
    logic tag_match_c;
    logic entry_nonempty_c;
    logic lk_eval_hit_c;
    logic lk_eval_mac_err_c;

    assign mac_check_fire_c = (sub_q == SUB_LK_FIN1);
    assign mac_match_c      = (mac_digest_c == r_stored_mac_c);
    assign entry_nonempty_c = r_valid_c || (|r_stored_mac_c);
    assign tag_match_c      = r_valid_c &&
                              (r_guest_pc_c     == req_guest_pc_q) &&
                              (r_phys_ppn_c     == req_phys_ppn_q) &&
                              (r_asid_c         == req_asid_q) &&
                              (r_vmid_c         == req_vmid_q) &&
                              (r_pack_hash_c    == req_pack_hash_q) &&
                              (r_decode_epoch_c == req_decode_epoch_q) &&
                              (MUT_SKIP_CODE_GEN || ((r_code_gen_c == req_code_gen_q) && (r_code_gen_c == code_gen_q))) &&
                              (r_ustate_entry_c == req_ustate_entry_q) &&
                              (r_sp_entry_c     == req_sp_entry_q) &&
                              (r_mode_key_c     == req_mode_key_q);

    assign lk_eval_hit_c     = hw_gate_ok_c && exec_perm_ok_i && !rd_err_q &&
                               (MUT_SKIP_CODE_GEN || (!req_stale_q && !smc_inv_c)) &&
                               tag_match_c && (MUT_SKIP_MAC || mac_match_c);

    assign lk_eval_mac_err_c = !MUT_SKIP_MAC && hw_gate_ok_c && exec_perm_ok_i && !rd_err_q &&
                               (MUT_SKIP_CODE_GEN || (!req_stale_q && !smc_inv_c)) &&
                               entry_nonempty_c && !mac_match_c;

    // -------------------------------------------------------------------------
    // Memory Master Port Outputs (Strictly Gated by Layer 1 Boot-Lock!)
    // -------------------------------------------------------------------------
    assign mem_req_src_id_o = SRC_L2UOC_HW;

    always_comb begin : comb_mem_req
        mem_req_valid_o = 1'b0;
        mem_req_we_o    = 1'b0;
        mem_req_addr_o  = 64'd0;
        mem_req_wdata_o = 512'd0;

        if (hw_gate_ok_c && (sub_q == SUB_NONE)) begin
            case (state_q)
                ST_SP_WR0: begin
                    mem_req_valid_o = 1'b1;
                    mem_req_we_o    = 1'b1;
                    mem_req_addr_o  = req_line0_addr_q;
                    mem_req_wdata_o = line0_buf_q;
                end
                ST_SP_WR1: begin
                    mem_req_valid_o = 1'b1;
                    mem_req_we_o    = 1'b1;
                    mem_req_addr_o  = req_line1_addr_q;
                    // P2-1: Drive strictly from registered line1_buf_q (valid bit latched at
                    // ST_SP_WR0->ST_SP_WR1 edge) so wdata stays 100% stable across ready stalls!
                    mem_req_wdata_o = line1_buf_q;
                end
                ST_LK_REQ0: begin
                    mem_req_valid_o = 1'b1;
                    mem_req_we_o    = 1'b0;
                    mem_req_addr_o  = req_line0_addr_q;
                end
                ST_LK_REQ1: begin
                    mem_req_valid_o = 1'b1;
                    mem_req_we_o    = 1'b0;
                    mem_req_addr_o  = req_line1_addr_q;
                end
                default: begin
                    mem_req_valid_o = 1'b0;
                end
            endcase
        end
    end

    assign mem_rsp_ready_o = (sub_q == SUB_LK_DRAIN1) ||
                             ((sub_q == SUB_NONE) && ((state_q == ST_LK_RSP0) || (state_q == ST_LK_RSP1)));

    // -------------------------------------------------------------------------
    // Lookup Response Outputs (Zero Payload Truncation, Live Auth/SMC Gate)
    // -------------------------------------------------------------------------
    logic lk_rsp_hit_eff_c;
    assign lk_rsp_valid_o   = (sub_q == SUB_LK_DONE);
    assign lk_rsp_hit_eff_c = lk_rsp_valid_o && rsp_hit_q && hw_gate_ok_c && exec_perm_ok_i &&
                              (MUT_SKIP_CODE_GEN || (!req_stale_q && !smc_inv_c && (r_code_gen_c == code_gen_q)));
    assign lk_rsp_hit_o     = lk_rsp_hit_eff_c;
    assign lk_rsp_lanes_o   = lk_rsp_hit_eff_c ? line0_buf_q[0 +: LANES_W] : {LANES_W{1'b0}};
    assign lk_rsp_hdr_o     = lk_rsp_hit_eff_c ? line0_buf_q[LANES_W +: HDR_EXT_W] : {HDR_EXT_W{1'b0}};
    assign lk_rsp_cl_meta_o = lk_rsp_hit_eff_c ? line0_buf_q[(LANES_W + HDR_EXT_W) +: 3] : 3'd0;

    assign code_gen_o             = code_gen_q;
    assign o_lk_hit_ctr_o         = lk_hit_ctr_q;
    assign o_lk_miss_ctr_o        = lk_miss_ctr_q;
    assign o_spill_wr_ctr_o       = spill_wr_ctr_q;
    assign o_mac_err_ctr_o        = mac_err_ctr_q;
    assign o_sys_spill_drop_ctr_o = sys_spill_drop_ctr_q;
    assign o_smc_inv_ctr_o        = smc_inv_ctr_q;
    assign o_key_rot_ctr_o        = key_rot_ctr_q;

    // -------------------------------------------------------------------------
    // Main Sequential FSM, Secret Key Schedule & Layer 4 Code-Gen Rollover
    // -------------------------------------------------------------------------
    always_ff @(posedge clk_i) begin : ff_l2uoc
        if (!rst_n_i) begin
            state_q              <= ST_IDLE;
            sub_q                <= SUB_NONE;
            l2uoc_key_q          <= KEY_FALLBACK;
            key_seeded_q         <= 1'b0;
            code_gen_q           <= 16'd0;
            cycle_ctr_q          <= 64'd1;
            mac_st_q             <= 256'd0;
            line0_buf_q          <= 512'd0;
            line1_buf_q          <= 512'd0;
            line0_hi_done_q      <= 1'b0;
            rd_err_q             <= 1'b0;
            req_stale_q          <= 1'b0;
            req_guest_pc_q       <= 64'd0;
            req_phys_ppn_q       <= 44'd0;
            req_asid_q           <= 16'd0;
            req_vmid_q           <= {VMID_W{1'b0}};
            req_pack_hash_q      <= 32'd0;
            req_decode_epoch_q   <= 8'd0;
            req_code_gen_q       <= 16'd0;
            req_ustate_entry_q   <= 8'd0;
            req_sp_entry_q       <= 5'd0;
            req_mode_key_q       <= 8'd0;
            req_entry_idx_q      <= 57'd0;
            req_line0_addr_q     <= 64'd0;
            req_line1_addr_q     <= 64'd0;
            rsp_hit_q            <= 1'b0;
`ifdef FORMAL
            spill_buf_has_sys_q  <= 1'b0;
            rsp_mac_match_q      <= 1'b0;
            rsp_tag_match_q      <= 1'b0;
`endif
            lk_hit_ctr_q         <= 32'd0;
            lk_miss_ctr_q        <= 32'd0;
            spill_wr_ctr_q       <= 32'd0;
            mac_err_ctr_q        <= 32'd0;
            sys_spill_drop_ctr_q <= 32'd0;
            smc_inv_ctr_q        <= 32'd0;
            key_rot_ctr_q        <= 32'd0;
        end else begin
            cycle_ctr_q <= cycle_ctr_q + 64'd1;

            // Layer 2: Boot-ephemeral key seeding on first cycle out of reset
            // (or explicit TRNG reseed while unlocked & idle)
            if (!key_seeded_q) begin
                logic [127:0] seed_v;
                if (trng_seed_i != 128'd0) begin
                    seed_v = trng_seed_i;
                end else begin
                    seed_v = KEY_FALLBACK ^ {cycle_ctr_q, ~cycle_ctr_q};
                end
                l2uoc_key_q  <= (seed_v == 128'd0) ? KEY_FALLBACK : seed_v;
                key_seeded_q <= 1'b1;
            end else if (trng_seed_valid_i && !l2uoc_lock_i && is_idle_c && (trng_seed_i != 128'd0)) begin
                l2uoc_key_q  <= trng_seed_i;
            end

            // Layer 4: O(1) SMC / FENCE.I / global invalidation & 16-bit rollover key rotation
            if (smc_inv_c && !MUT_SKIP_CODE_GEN) begin
                code_gen_q    <= code_gen_q + 16'd1;
                smc_inv_ctr_q <= smc_inv_ctr_q + 32'd1;
                if (!is_idle_c) begin
                    req_stale_q <= 1'b1;
                end
                if (code_gen_q == 16'hFFFF) begin
                    l2uoc_key_q   <= rotate_key128(l2uoc_key_q, cycle_ctr_q);
                    key_rot_ctr_q <= key_rot_ctr_q + 32'd1;
                end
            end

            // FSM transitions
            if (mac_check_fire_c) begin
                mac_st_q  <= mac_next_st_c;
                rsp_hit_q <= lk_eval_hit_c;
`ifdef FORMAL
                rsp_mac_match_q <= mac_match_c;
                rsp_tag_match_q <= tag_match_c;
`endif
                if (lk_eval_mac_err_c) begin
                    mac_err_ctr_q <= mac_err_ctr_q + 32'd1;
                end
                state_q <= ST_IDLE;
                sub_q   <= SUB_LK_DONE;
            end else if (sub_q == SUB_LK_DONE) begin
                if (lk_rsp_ready_i) begin
                    if (lk_rsp_hit_eff_c) begin
                        lk_hit_ctr_q <= lk_hit_ctr_q + 32'd1;
                    end else begin
                        lk_miss_ctr_q <= lk_miss_ctr_q + 32'd1;
                    end
                    sub_q       <= SUB_NONE;
                    state_q     <= ST_IDLE;
                    req_stale_q <= 1'b0;
                end
            end else if (sub_q == SUB_LK_DRAIN1) begin
                // Drain 1 pending Beat-0 read response cleanly after mid-flight auth drop
                if (mem_rsp_valid_i) begin
                    sub_q       <= SUB_NONE;
                    state_q     <= ST_IDLE;
                    req_stale_q <= 1'b0;
                end
            end else begin
                case (state_q)
                    ST_IDLE: begin
                        req_stale_q <= 1'b0;
                        rd_err_q    <= 1'b0;
                        if (accept_lk_c) begin
                            req_guest_pc_q     <= lk_req_guest_pc_i;
                            req_phys_ppn_q     <= lk_req_phys_ppn_i;
                            req_asid_q         <= lk_req_asid_i;
                            req_vmid_q         <= lk_req_vmid_i;
                            req_pack_hash_q    <= lk_req_pack_hash_i;
                            req_decode_epoch_q <= lk_req_decode_epoch_i;
                            req_code_gen_q     <= code_gen_q;
                            req_ustate_entry_q <= lk_req_ustate_entry_i;
                            req_sp_entry_q     <= lk_req_sp_entry_i;
                            req_mode_key_q     <= lk_req_mode_key_i;
                            req_entry_idx_q    <= lk_idx_c;
                            req_line0_addr_q   <= lk_line0_addr_c;
                            req_line1_addr_q   <= lk_line1_addr_c;
                            line0_hi_done_q    <= 1'b0;
                            state_q            <= ST_LK_REQ0;
                        end else if (accept_sp_drop_c) begin
                            sys_spill_drop_ctr_q <= sys_spill_drop_ctr_q + 32'd1;
                            state_q              <= ST_IDLE;
                        end else if (accept_sp_wr_c) begin
                            req_guest_pc_q     <= spill_guest_pc_i;
                            req_phys_ppn_q     <= spill_phys_ppn_i;
                            req_asid_q         <= spill_asid_i;
                            req_vmid_q         <= spill_vmid_i;
                            req_pack_hash_q    <= spill_pack_hash_i;
                            req_decode_epoch_q <= spill_decode_epoch_i;
                            req_code_gen_q     <= code_gen_q;
                            req_ustate_entry_q <= spill_ustate_entry_i;
                            req_sp_entry_q     <= spill_sp_entry_i;
                            req_mode_key_q     <= spill_mode_key_i;
                            req_entry_idx_q    <= sp_idx_c;
                            req_line0_addr_q   <= sp_line0_addr_c;
                            req_line1_addr_q   <= sp_line1_addr_c;
                            line0_buf_q        <= {{LINE0_RSVD_W{1'b0}}, spill_cl_meta_i, spill_hdr_i, spill_lanes_i};
                            line1_buf_q        <= {
                                64'd0,                       // [511:448] keyed_mac (filled in ST_SP_MAC_FIN1)
                                1'b1,                        // [447]     valid
                                spill_guest_pc_i,            // [446:383] guest_pc
                                spill_phys_ppn_i,            // [382:339] phys_ppn
                                spill_asid_i,                // [338:323] asid
                                {{(14-VMID_W){1'b0}}, spill_vmid_i}, // [322:309] vmid
                                spill_pack_hash_i,           // [308:277] pack_hash
                                spill_decode_epoch_i,        // [276:269] decode_epoch
                                code_gen_q,                  // [268:253] code_gen
                                spill_ustate_entry_i,        // [252:245] ustate_entry
                                spill_sp_entry_i,            // [244:240] sp_entry
                                spill_mode_key_i,            // [239:232] mode_key
                                232'd0                       // [231:0]   reserved
                            };
`ifdef FORMAL
                            spill_buf_has_sys_q <= spill_has_sys_c;
`endif
                            state_q <= ST_SP_MAC0;
                        end
                    end

                    // Victim Spill MAC Computation Pipeline
                    ST_SP_MAC0: begin
                        if (!hw_gate_ok_c || (!MUT_SKIP_CODE_GEN && (req_stale_q || smc_inv_c))) begin
                            state_q     <= ST_IDLE;
                            req_stale_q <= 1'b0;
                        end else begin
                            mac_st_q <= mac_next_st_c;
                            state_q  <= ST_SP_MAC1;
                        end
                    end
                    ST_SP_MAC1: begin
                        if (!hw_gate_ok_c || (!MUT_SKIP_CODE_GEN && (req_stale_q || smc_inv_c))) begin
                            state_q     <= ST_IDLE;
                            req_stale_q <= 1'b0;
                        end else begin
                            mac_st_q <= mac_next_st_c;
                            state_q  <= ST_SP_MAC2;
                        end
                    end
                    ST_SP_MAC2: begin
                        if (!hw_gate_ok_c || (!MUT_SKIP_CODE_GEN && (req_stale_q || smc_inv_c))) begin
                            state_q     <= ST_IDLE;
                            req_stale_q <= 1'b0;
                        end else begin
                            mac_st_q <= mac_next_st_c;
                            state_q  <= ST_SP_MAC3;
                        end
                    end
                    ST_SP_MAC3: begin
                        if (!hw_gate_ok_c || (!MUT_SKIP_CODE_GEN && (req_stale_q || smc_inv_c))) begin
                            state_q     <= ST_IDLE;
                            req_stale_q <= 1'b0;
                        end else begin
                            mac_st_q <= mac_next_st_c;
                            state_q  <= ST_SP_MAC_FIN0;
                        end
                    end
                    ST_SP_MAC_FIN0: begin
                        if (!hw_gate_ok_c || (!MUT_SKIP_CODE_GEN && (req_stale_q || smc_inv_c))) begin
                            state_q     <= ST_IDLE;
                            req_stale_q <= 1'b0;
                        end else begin
                            mac_st_q <= mac_next_st_c;
                            state_q  <= ST_SP_MAC_FIN1;
                        end
                    end
                    ST_SP_MAC_FIN1: begin
                        if (!hw_gate_ok_c || (!MUT_SKIP_CODE_GEN && (req_stale_q || smc_inv_c))) begin
                            state_q     <= ST_IDLE;
                            req_stale_q <= 1'b0;
                        end else begin
                            mac_st_q             <= mac_next_st_c;
                            line1_buf_q[511:448] <= mac_digest_c;
                            state_q              <= ST_SP_WR0;
                        end
                    end
                    ST_SP_WR0: begin
                        // P2-1: Never drop mem_req_valid_o on smc_inv_c while !mem_req_ready_i!
                        // Hold Beat 0 until handshake, then ALWAYS emit paired Beat 1 (carrying
                        // valid=0 if stale, plus the older code_gen in tag+MAC) to avoid torn writes.
                        if (!hw_gate_ok_c) begin
                            state_q     <= ST_IDLE;
                            req_stale_q <= 1'b0;
                        end else if (mem_req_ready_i) begin
                            line1_buf_q[447] <= (MUT_SKIP_CODE_GEN || (!req_stale_q && !smc_inv_c)) ? 1'b1 : 1'b0;
                            state_q          <= ST_SP_WR1;
                        end
                    end
                    ST_SP_WR1: begin
                        if (!hw_gate_ok_c) begin
                            state_q     <= ST_IDLE;
                            req_stale_q <= 1'b0;
                        end else if (mem_req_ready_i) begin
                            spill_wr_ctr_q <= spill_wr_ctr_q + 32'd1;
                            state_q        <= ST_IDLE;
                            req_stale_q    <= 1'b0;
                        end
                    end

                    // Lookup 2-Beat Read + Overlapped MAC Verification Pipeline
                    ST_LK_REQ0: begin
                        if (!hw_gate_ok_c) begin
                            state_q     <= ST_IDLE;
                            req_stale_q <= 1'b0;
                        end else if (mem_req_ready_i) begin
                            state_q <= ST_LK_REQ1;
                        end
                    end
                    ST_LK_REQ1: begin
                        if (!hw_gate_ok_c) begin
                            state_q <= ST_IDLE;
                            sub_q   <= SUB_LK_DRAIN1;
                        end else if (mem_req_ready_i) begin
                            state_q <= ST_LK_RSP0;
                        end
                    end
                    ST_LK_RSP0: begin
                        if (mem_rsp_valid_i) begin
                            line0_buf_q     <= mem_rsp_rdata_i;
                            rd_err_q        <= mem_rsp_err_i;
                            mac_st_q        <= mac_next_st_c;
                            line0_hi_done_q <= 1'b0;
                            state_q         <= ST_LK_RSP1;
                        end
                    end
                    ST_LK_RSP1: begin
                        if (!line0_hi_done_q) begin
                            mac_st_q        <= mac_next_st_c;
                            line0_hi_done_q <= 1'b1;
                        end
                        if (mem_rsp_valid_i) begin
                            line1_buf_q <= mem_rsp_rdata_i;
                            rd_err_q    <= rd_err_q || mem_rsp_err_i;
                            state_q     <= ST_LK_MAC2;
                        end
                    end
                    ST_LK_MAC2: begin
                        mac_st_q <= mac_next_st_c;
                        state_q  <= ST_LK_MAC3;
                    end
                    ST_LK_MAC3: begin
                        mac_st_q <= mac_next_st_c;
                        state_q  <= ST_LK_MAC_FIN0;
                    end
                    ST_LK_MAC_FIN0: begin
                        mac_st_q <= mac_next_st_c;
                        state_q  <= ST_IDLE;
                        sub_q    <= SUB_LK_FIN1;
                    end
                    default: begin
                        state_q <= ST_IDLE;
                        sub_q   <= SUB_NONE;
                    end
                endcase
            end
        end
    end

`ifdef FORMAL
    assign f_state_o             = state_q;
    assign f_sub_o               = sub_q;
    assign f_rsp_hit_o           = rsp_hit_q;
    assign f_req_line0_addr_o    = req_line0_addr_q;
    assign f_req_line1_addr_o    = req_line1_addr_q;
    assign f_key_seeded_o        = key_seeded_q;
    assign f_req_stale_o         = req_stale_q;
    assign f_mac_check_fire_o    = mac_check_fire_c;
    assign f_mac_match_o         = mac_match_c;
    assign f_tag_match_o         = tag_match_c;
    assign f_entry_nonempty_o    = entry_nonempty_c;
    assign f_spill_buf_has_sys_o = spill_buf_has_sys_q;
    assign f_rsp_mac_match_o     = rsp_mac_match_q;
    assign f_rsp_tag_match_o     = rsp_tag_match_q;
    assign f_rsp_code_gen_o      = r_code_gen_c;
    assign f_req_code_gen_o      = req_code_gen_q;
`endif

endmodule

`default_nettype wire
