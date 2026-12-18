// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// formal/w27_273b_uoc_equiv.sv -- Formal Equivalence & Bijectivity Proofs for
// Wave 27.3B `mosaic_chimera_uop_cache.sv` Optimizations
// ============================================================================
// Proves exhaustively (SAT over all 2^99 / 2^64 inputs, 0 bounded holes):
//   1. Parallel 26b+6b post-SRAM I08 linear-memory bounds comparator is 100%
//      bit-exact against BOTH the 66-bit architectural specification AND the
//      legacy 33-bit `#662` mux-before-compare formula across all
//      (linmem_limit[63:0], imm32[31:0], msz[2:0], linmem_en, guard_en).
//   2. `skewed_set_hash` with `UOC_WAY4_HI_XOR_EN=0` and `UOC_WAY4_HI_XOR_EN=1`
//      is strictly bijective per way given stored tag `pc[31:TAG_PC_LO]` (0
//      extra tag bits, 0 false tag hits possible) for W4_STD_PROD (512x4).
//   3. With `UOC_WAY4_HI_XOR_EN=1`, any two addresses sharing `pc[19:0]` and
//      differing in `pc[26:20]` (1 MiB..64 MiB stride aliases) map to strictly
//      distinct Way-3 sets.
// ============================================================================

`default_nettype none

module w27_273b_uoc_equiv (
    input  logic        clk_i,
    input  logic        linmem_guard_en_i,
    input  logic        linmem_en_i,
    input  logic [63:0] linmem_limit_i,
    input  logic [31:0] imm32_i,
    input  logic [2:0]  msz_i,
    input  logic [31:0] pc_a_i,
    input  logic [31:0] pc_b_i,
    input  logic [1:0]  way_i
);
    // ------------------------------------------------------------------------
    // Proof 1: Parallel 26b+6b Bounds Check vs Legacy 33b vs 66b Arch Spec
    // ------------------------------------------------------------------------
    logic [6:0]  sz7_c;
    logic        oob_arch66_c;
    logic        oob_legacy33_c;
    logic        oob_par26_6_c;

    always_comb begin : comb_arch66
        case (msz_i)
            3'd0:    sz7_c = 7'd1;
            3'd1:    sz7_c = 7'd2;
            3'd2:    sz7_c = 7'd4;
            3'd3:    sz7_c = 7'd8;
            3'd4:    sz7_c = 7'd16;
            3'd5:    sz7_c = 7'd32;
            default: sz7_c = 7'd0;
        endcase
        oob_arch66_c = linmem_guard_en_i &&
                       (!linmem_en_i || (msz_i >= 3'd6) ||
                        (({34'd0, imm32_i} + {59'd0, sz7_c}) > {2'd0, linmem_limit_i}));
    end

    // Legacy 33-bit `#662` formula
    logic             leg_fits33_c;
    logic [5:0]       leg_lt_sz_c;
    logic [5:0][32:0] leg_max_off_c;
    assign leg_fits33_c     = !(|linmem_limit_i[63:33]);
    assign leg_lt_sz_c[0]   = (linmem_limit_i[32:0] < 33'd1);
    assign leg_lt_sz_c[1]   = (linmem_limit_i[32:0] < 33'd2);
    assign leg_lt_sz_c[2]   = (linmem_limit_i[32:0] < 33'd4);
    assign leg_lt_sz_c[3]   = (linmem_limit_i[32:0] < 33'd8);
    assign leg_lt_sz_c[4]   = (linmem_limit_i[32:0] < 33'd16);
    assign leg_lt_sz_c[5]   = (linmem_limit_i[32:0] < 33'd32);
    assign leg_max_off_c[0] = linmem_limit_i[32:0] - 33'd1;
    assign leg_max_off_c[1] = linmem_limit_i[32:0] - 33'd2;
    assign leg_max_off_c[2] = linmem_limit_i[32:0] - 33'd4;
    assign leg_max_off_c[3] = linmem_limit_i[32:0] - 33'd8;
    assign leg_max_off_c[4] = linmem_limit_i[32:0] - 33'd16;
    assign leg_max_off_c[5] = linmem_limit_i[32:0] - 33'd32;

    always_comb begin : comb_legacy33
        logic        lt_v;
        logic [32:0] mo_v;
        logic        cmp_v;
        case (msz_i)
            3'd0:    begin lt_v = leg_lt_sz_c[0]; mo_v = leg_max_off_c[0]; end
            3'd1:    begin lt_v = leg_lt_sz_c[1]; mo_v = leg_max_off_c[1]; end
            3'd2:    begin lt_v = leg_lt_sz_c[2]; mo_v = leg_max_off_c[2]; end
            3'd3:    begin lt_v = leg_lt_sz_c[3]; mo_v = leg_max_off_c[3]; end
            3'd4:    begin lt_v = leg_lt_sz_c[4]; mo_v = leg_max_off_c[4]; end
            default: begin lt_v = leg_lt_sz_c[5]; mo_v = leg_max_off_c[5]; end
        endcase
        cmp_v          = lt_v || (!mo_v[32] && (imm32_i > mo_v[31:0]));
        oob_legacy33_c = linmem_guard_en_i && (!linmem_en_i || (msz_i >= 3'd6) || (leg_fits33_c && cmp_v));
    end

    // New W27.3B parallel 26b + 6b formula (zero mux ahead of 26b comparator!)
    logic             par_fits33_c;
    logic [26:0]      par_hi0_c;
    logic [26:0]      par_hi1_c;
    logic [5:0]       par_lt_sz_c;
    logic [5:0]       par_borrow_c;
    logic [5:0]       par_max_b32_c;
    logic [5:0][5:0]  par_lo6_c;

    assign par_fits33_c    = !(|linmem_limit_i[63:33]);
    assign par_hi0_c       = linmem_limit_i[32:6];
    assign par_hi1_c       = linmem_limit_i[32:6] - 27'd1;
    assign par_lt_sz_c[0]  = (linmem_limit_i[32:0] < 33'd1);
    assign par_lt_sz_c[1]  = (linmem_limit_i[32:0] < 33'd2);
    assign par_lt_sz_c[2]  = (linmem_limit_i[32:0] < 33'd4);
    assign par_lt_sz_c[3]  = (linmem_limit_i[32:0] < 33'd8);
    assign par_lt_sz_c[4]  = (linmem_limit_i[32:0] < 33'd16);
    assign par_lt_sz_c[5]  = (linmem_limit_i[32:0] < 33'd32);
    assign par_borrow_c[0] = (linmem_limit_i[5:0]  < 6'd1);
    assign par_borrow_c[1] = (linmem_limit_i[5:0]  < 6'd2);
    assign par_borrow_c[2] = (linmem_limit_i[5:0]  < 6'd4);
    assign par_borrow_c[3] = (linmem_limit_i[5:0]  < 6'd8);
    assign par_borrow_c[4] = (linmem_limit_i[5:0]  < 6'd16);
    assign par_borrow_c[5] = (linmem_limit_i[5:0]  < 6'd32);

    for (genvar gm = 0; gm < 6; gm = gm + 1) begin : g_par_lo6
        localparam logic [5:0] SZ6 = 6'(1 << gm);
        assign par_lo6_c[gm]     = linmem_limit_i[5:0] - SZ6;
        assign par_max_b32_c[gm] = par_borrow_c[gm] ? par_hi1_c[26] : par_hi0_c[26];
    end

    always_comb begin : comb_par26_6
        logic       gt3_v, eq3_v, gt2_v, eq2_v, gt1_v, eq1_v, gt0_v, eq0_v;
        logic       hi_gt0_v, hi_eq0_v, hi_eq1_v;
        logic       lt_v, brw_v, max_b32_v, lo_gt_v, cmp_v;
        logic [5:0] lo_gt_m_v;
        gt3_v    = (imm32_i[31:25] >  par_hi0_c[25:19]);
        eq3_v    = (imm32_i[31:25] == par_hi0_c[25:19]);
        gt2_v    = (imm32_i[24:18] >  par_hi0_c[18:12]);
        eq2_v    = (imm32_i[24:18] == par_hi0_c[18:12]);
        gt1_v    = (imm32_i[17:12] >  par_hi0_c[11:6]);
        eq1_v    = (imm32_i[17:12] == par_hi0_c[11:6]);
        gt0_v    = (imm32_i[11:6]  >  par_hi0_c[5:0]);
        eq0_v    = (imm32_i[11:6]  == par_hi0_c[5:0]);
        hi_gt0_v = !par_hi0_c[26] && (gt3_v || (eq3_v && gt2_v) ||
                                      (eq3_v && eq2_v && gt1_v) ||
                                      (eq3_v && eq2_v && eq1_v && gt0_v));
        hi_eq0_v = !par_hi0_c[26] && eq3_v && eq2_v && eq1_v && eq0_v;
        hi_eq1_v = !par_hi1_c[26] && (imm32_i[31:6] == par_hi1_c[25:0]);
        for (int unsigned gm = 0; gm < 6; gm = gm + 1) begin
            lo_gt_m_v[gm] = (imm32_i[5:0] > par_lo6_c[gm]);
        end
        case (msz_i)
            3'd0:    begin lt_v = par_lt_sz_c[0]; brw_v = par_borrow_c[0]; max_b32_v = par_max_b32_c[0]; lo_gt_v = lo_gt_m_v[0]; end
            3'd1:    begin lt_v = par_lt_sz_c[1]; brw_v = par_borrow_c[1]; max_b32_v = par_max_b32_c[1]; lo_gt_v = lo_gt_m_v[1]; end
            3'd2:    begin lt_v = par_lt_sz_c[2]; brw_v = par_borrow_c[2]; max_b32_v = par_max_b32_c[2]; lo_gt_v = lo_gt_m_v[2]; end
            3'd3:    begin lt_v = par_lt_sz_c[3]; brw_v = par_borrow_c[3]; max_b32_v = par_max_b32_c[3]; lo_gt_v = lo_gt_m_v[3]; end
            3'd4:    begin lt_v = par_lt_sz_c[4]; brw_v = par_borrow_c[4]; max_b32_v = par_max_b32_c[4]; lo_gt_v = lo_gt_m_v[4]; end
            default: begin lt_v = par_lt_sz_c[5]; brw_v = par_borrow_c[5]; max_b32_v = par_max_b32_c[5]; lo_gt_v = lo_gt_m_v[5]; end
        endcase
        cmp_v         = lt_v || (!max_b32_v && (hi_gt0_v || (brw_v ? (hi_eq0_v || (hi_eq1_v && lo_gt_v)) : (hi_eq0_v && lo_gt_v))));
        oob_par26_6_c = linmem_guard_en_i && (!linmem_en_i || (msz_i >= 3'd6) || (par_fits33_c && cmp_v));
    end

    // ------------------------------------------------------------------------
    // Proof 2 & 3: `skewed_set_hash` Bijectivity & Way-4 Stride Separation
    // Covers BOTH 512-entry (SET_W=7) AND 1024-entry (SET_W=8) 4-way UOC!
    // ------------------------------------------------------------------------
    localparam int unsigned SET_W     = 7;
    localparam int unsigned TAG_PC_LO = 7;
    localparam int unsigned WAY4_HI_LO = 20;

    function automatic logic [SET_W-1:0] skewed_hash(
        input logic [31:0] pc32_i,
        input logic [1:0]  w_i,
        input logic        way4_hi_xor_en_i
    );
        logic [SET_W-1:0] base_v;
        logic [SET_W-1:0] skew_v;
        base_v = pc32_i[SET_W-1:0] ^ pc32_i[SET_W+1:2];
        case (w_i)
            2'd1:    skew_v = pc32_i[(TAG_PC_LO + 2) +: SET_W];
            2'd2:    skew_v = pc32_i[(TAG_PC_LO + 4) +: SET_W];
            2'd3:    skew_v = way4_hi_xor_en_i
                            ? (pc32_i[(TAG_PC_LO + 6) +: SET_W] ^ pc32_i[WAY4_HI_LO +: SET_W])
                            :  pc32_i[(TAG_PC_LO + 6) +: SET_W];
            default: skew_v = {SET_W{1'b0}};
        endcase
        skewed_hash = base_v ^ skew_v;
    endfunction

    localparam int unsigned SET_W8     = 8;
    localparam int unsigned TAG_PC_LO8 = 8;
    localparam int unsigned WAY4_HI_LO8 = 20;

    function automatic logic [SET_W8-1:0] skewed_hash_1024(
        input logic [31:0] pc32_i,
        input logic [1:0]  w_i,
        input logic        way4_hi_xor_en_i
    );
        logic [SET_W8-1:0] base_v;
        logic [SET_W8-1:0] skew_v;
        base_v = pc32_i[SET_W8-1:0] ^ pc32_i[SET_W8+1:2];
        case (w_i)
            2'd1:    skew_v = pc32_i[(TAG_PC_LO8 + 2) +: SET_W8];
            2'd2:    skew_v = pc32_i[(TAG_PC_LO8 + 4) +: SET_W8];
            2'd3:    skew_v = way4_hi_xor_en_i
                            ? (pc32_i[(TAG_PC_LO8 + 6) +: SET_W8] ^ pc32_i[WAY4_HI_LO8 +: SET_W8])
                            :  pc32_i[(TAG_PC_LO8 + 6) +: SET_W8];
            default: skew_v = {SET_W8{1'b0}};
        endcase
        skewed_hash_1024 = base_v ^ skew_v;
    endfunction

    logic [SET_W-1:0]  ha_xor0_c, hb_xor0_c, ha_xor1_c, hb_xor1_c;
    logic [SET_W8-1:0] h8a_xor0_c, h8b_xor0_c, h8a_xor1_c, h8b_xor1_c;
    assign ha_xor0_c  = skewed_hash(pc_a_i, way_i, 1'b0);
    assign hb_xor0_c  = skewed_hash(pc_b_i, way_i, 1'b0);
    assign ha_xor1_c  = skewed_hash(pc_a_i, way_i, 1'b1);
    assign hb_xor1_c  = skewed_hash(pc_b_i, way_i, 1'b1);
    assign h8a_xor0_c = skewed_hash_1024(pc_a_i, way_i, 1'b0);
    assign h8b_xor0_c = skewed_hash_1024(pc_b_i, way_i, 1'b0);
    assign h8a_xor1_c = skewed_hash_1024(pc_a_i, way_i, 1'b1);
    assign h8b_xor1_c = skewed_hash_1024(pc_b_i, way_i, 1'b1);

    // Way-3 high-stride separation signals
    logic [SET_W-1:0]  w3a_xor1_c, w3b_xor1_c;
    logic [SET_W8-1:0] w3a8_xor1_c, w3b8_xor1_c;
    assign w3a_xor1_c  = skewed_hash(pc_a_i, 2'd3, 1'b1);
    assign w3b_xor1_c  = skewed_hash(pc_b_i, 2'd3, 1'b1);
    assign w3a8_xor1_c = skewed_hash_1024(pc_a_i, 2'd3, 1'b1);
    assign w3b8_xor1_c = skewed_hash_1024(pc_b_i, 2'd3, 1'b1);

`ifdef FORMAL
    always @(posedge clk_i) begin
        // Theorem 1a & 1b: 100% bit-exact bounds equivalence across all 2^99 inputs
        assert(oob_par26_6_c == oob_arch66_c);
        assert(oob_par26_6_c == oob_legacy33_c);

        // Theorem 2a: Bijectivity for stock (UOC_WAY4_HI_XOR_EN=0, 512 & 1024)
        if ((pc_a_i[31:TAG_PC_LO] == pc_b_i[31:TAG_PC_LO]) && (ha_xor0_c == hb_xor0_c)) begin
            assert(pc_a_i == pc_b_i);
        end
        if ((pc_a_i[31:TAG_PC_LO8] == pc_b_i[31:TAG_PC_LO8]) && (h8a_xor0_c == h8b_xor0_c)) begin
            assert(pc_a_i == pc_b_i);
        end

        // Theorem 2b: Bijectivity for Way-4 XOR (UOC_WAY4_HI_XOR_EN=1, 512 & 1024)
        if ((pc_a_i[31:TAG_PC_LO] == pc_b_i[31:TAG_PC_LO]) && (ha_xor1_c == hb_xor1_c)) begin
            assert(pc_a_i == pc_b_i);
        end
        if ((pc_a_i[31:TAG_PC_LO8] == pc_b_i[31:TAG_PC_LO8]) && (h8a_xor1_c == h8b_xor1_c)) begin
            assert(pc_a_i == pc_b_i);
        end

        // Theorem 2c: Ways 0..2 are 100% unchanged when toggling UOC_WAY4_HI_XOR_EN
        if (way_i != 2'd3) begin
            assert(ha_xor0_c == ha_xor1_c);
            assert(h8a_xor0_c == h8a_xor1_c);
        end

        // Theorem 3: High-stride aliases map to strictly distinct Way-3 sets!
        if ((pc_a_i[19:0] == pc_b_i[19:0]) && (pc_a_i[26:20] != pc_b_i[26:20])) begin
            assert(w3a_xor1_c != w3b_xor1_c);
        end
        if ((pc_a_i[19:0] == pc_b_i[19:0]) && (pc_a_i[27:20] != pc_b_i[27:20])) begin
            assert(w3a8_xor1_c != w3b8_xor1_c);
        end
    end
`endif
endmodule

`default_nettype wire
