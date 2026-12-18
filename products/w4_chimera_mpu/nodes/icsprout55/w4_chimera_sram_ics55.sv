// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w4_chimera_sram_ics55.sv -- Official ICsprout55 55nm Hard-SRAM Wrapper
// Suite for Chimera-Omni R16 Dual-Bank Frontend (24 macros @ UOC-512 / 84.0 KiB,
// 32 macros @ UOC-1024 / 116.0 KiB Raw)
//
// Macro inventory (`USE_ICS55_HARD_SRAM = 1'b1`, `COLD_SHADOW_BANK_EN = 1'b1`,
// unified `PROG_ENTRIES = 1024`, `TPL_DEPTH = 512`, `CF-Cache = 1024x64`):
//   1. `w4_chimera_uoc_sram_ics55`  : 8x (`ENTRIES=512`, 32.0 KiB) or
//                                     16x (`ENTRIES=1024`, 64.0 KiB) `ics55_ecos_sram_256x128_m4`
//      - 512/1024-entry x up to 512b synchronous 1RW superblock cache data array
//        organized as 2/4 banks (`addr[8]` / `addr[9:8]`) x 4 bit-write 128b slices.
//   2. `w4_chimera_pvm_sram_ics55`  : 2x `ics55_ecos_sram_512x64_m4` +
//                                     2x `ics55_ecos_sram_256x64_m4_ww`/b (24.0 KiB, A+B=8)
//      - Macro 0: 1024x64b ParseVM microprogram store (`2x 512x64_m4` / `1x 256x64` @ 256)
//      - Macro 1: 256x64b Tier-1 primary-opcode descriptor store (`lut_desc`)
//      - Macro 2: 256x64b packed `{1'b0, lut_meta_ext[3:0], lut_meta[22:0], lut_imm[35:0]}`
//        with init-bitmap fast-write + 1-cycle pre-read RMW + writeback queue +
//        `m2_wbq_busy_o` drain-before-flip guard + combinational read-bypass.
//   3. `w4_chimera_cam_sram_ics55`  : 1x `ics55_ecos_sram_256x64_m4_ww`/b ( 4.0 KiB, A+B=2)
//      - 32-entry x 5-subword (`160 <= 256` rows, `{subword[2:0], idx[4:0]}`)
//        Tier-2 sequential 1RW CAM rule store (0 CAM key FFs, full 32 rules!).
//   4. `w4_chimera_emit_sram_ics55` : 2x `ics55_ecos_sram_512x64_m4`/b    (16.0 KiB, A+B=4)
//      - 512x64b per cold emit lane (`2x 512x64_m4` / `2x 256x64` @ 256).
//   5. `w4_chimera_cf_sram_ics55`   : 2x `ics55_ecos_sram_512x64_m4`      ( 8.0 KiB, shared)
//      - 1RW 2-way 1024x64b hash-tagged control-flow descriptor cache (cold-only).
//      - Total: 8x(4 KiB) + 10x(4 KiB) + 6x(2 KiB) = 24 macros (84.0 KiB raw).
//
// Strictly R01-clean (zero external ISA identifiers) and zero `$dlatch/$div/$mod`.
// Negative-control compile-time mutants (NEVER defined in shipping builds):
//   - `MOSAIC_CHIMERA_SRAM_MUTANT_BAD_WEB` : inverts active-low `GWEB`/`WEB`
//   - `MOSAIC_CHIMERA_SRAM_MUTANT_BAD_LAT` : adds +1 cycle read latency skew
//   - `MOSAIC_CHIMERA_SRAM_MUTANT_BAD_RMW` : drops Macro-2 partial-write merge
// ============================================================================

`ifndef W4_CHIMERA_SRAM_ICS55_SV_
`define W4_CHIMERA_SRAM_ICS55_SV_

`default_nettype none

/* verilator lint_off DECLFILENAME */

// ----------------------------------------------------------------------------
// 1. Chimera-UOC Data Array: 2/4 banks x 4x `ics55_ecos_sram_256x128_m4` (512/1024)
// ----------------------------------------------------------------------------
module w4_chimera_uoc_sram_ics55 #(
    parameter int unsigned ENTRIES = 512,
    parameter int unsigned DATA_W  = 472,
    localparam int unsigned ADDR_W = (ENTRIES <= 1) ? 1 : $clog2(ENTRIES)
) (
    input  logic              clk_i,
    input  logic              rst_ni,
    input  logic              re_i,
    input  logic [ADDR_W-1:0] raddr_i,
    output logic [DATA_W-1:0] rdata_o,
    input  logic              we_i,
    input  logic [ADDR_W-1:0] waddr_i,
    input  logic [DATA_W-1:0] wdata_i
);
    localparam int unsigned NBANKS = (ENTRIES <= 256) ? 1 : (ENTRIES / 256);
    localparam int unsigned BANK_W = (NBANKS <= 1) ? 1 : $clog2(NBANKS);

    logic [511:0] wdata_pad_c;
    always_comb begin : comb_wdata_pad
        wdata_pad_c = 512'd0;
        wdata_pad_c[DATA_W-1:0] = wdata_i;
    end

    logic [NBANKS-1:0][511:0] bank_q_w;
    logic [BANK_W-1:0]        r_bank_c;
    logic [BANK_W-1:0]        w_bank_c;
    logic                     same_bank_rw_c;
    logic                     same_addr_rw_c;

    if (NBANKS > 1) begin : g_multi_bank_sel
        assign r_bank_c = raddr_i[ADDR_W-1:8];
        assign w_bank_c = waddr_i[ADDR_W-1:8];
    end else begin : g_single_bank_sel
        assign r_bank_c = 1'b0;
        assign w_bank_c = 1'b0;
    end

    assign same_bank_rw_c = re_i && we_i && (r_bank_c == w_bank_c);
    assign same_addr_rw_c = re_i && we_i && (raddr_i == waddr_i);

    for (genvar gb = 0; gb < NBANKS; gb = gb + 1) begin : g_bank
        logic         b_we_c;
        logic         b_re_c;
        logic         b_ce_c;
        logic [7:0]   b_addr_c;
        logic         b_ceb_c;
        logic         b_gweb_c;
        logic [127:0] b_web_c;

        assign b_we_c   = we_i && (w_bank_c == BANK_W'(gb));
        assign b_re_c   = re_i && (r_bank_c == BANK_W'(gb)) && !b_we_c;
        assign b_ce_c   = b_we_c || b_re_c;
        assign b_addr_c = b_we_c ? waddr_i[7:0] : raddr_i[7:0];
        assign b_ceb_c  = ~b_ce_c;

`ifdef MOSAIC_CHIMERA_SRAM_MUTANT_BAD_WEB
        assign b_gweb_c = b_we_c;
        assign b_web_c  = {128{b_we_c}};
`else
        assign b_gweb_c = ~b_we_c;
        assign b_web_c  = {128{~b_we_c}};
`endif

        for (genvar gs = 0; gs < 4; gs = gs + 1) begin : g_slice
            ics55_ecos_sram_256x128_m4
`ifndef SYNTHESIS
`ifndef ICS55_SRAM_STUB
                #(.Q_NO_TOG(0))
`endif
`endif
            u_sram_256x128 (
                .CLK  (clk_i),
                .CEB  (b_ceb_c),
                .GWEB (b_gweb_c),
                .WEB  (b_web_c),
                .A    (b_addr_c),
                .D    (wdata_pad_c[gs*128 +: 128]),
                .Q    (bank_q_w[gb][gs*128 +: 128]),
                .MARE (1'b0),
                .MAR  (4'b1000)
            );
        end
    end

    logic              rd_valid_d1_q;
    logic [BANK_W-1:0] rd_bank_q;
    logic              rd_byp_v_q;
    logic [DATA_W-1:0] rd_byp_data_q;
    logic [DATA_W-1:0] hold_data_q;
    logic [DATA_W-1:0] live_rdata_c;

    assign live_rdata_c = rd_byp_v_q
                        ? rd_byp_data_q
                        : bank_q_w[rd_bank_q][DATA_W-1:0];

    always_ff @(posedge clk_i) begin : ff_uoc_rd_hold
        if (!rst_ni) begin
            rd_valid_d1_q <= 1'b0;
            rd_bank_q     <= {BANK_W{1'b0}};
            rd_byp_v_q    <= 1'b0;
            rd_byp_data_q <= '0;
            hold_data_q   <= '0;
        end else begin
            if (rd_valid_d1_q) begin
                hold_data_q <= live_rdata_c;
            end
            if (re_i && !same_bank_rw_c) begin
                rd_valid_d1_q <= 1'b1;
                rd_bank_q     <= r_bank_c;
                rd_byp_v_q    <= 1'b0;
            end else if (same_addr_rw_c) begin
                rd_valid_d1_q <= 1'b1;
                rd_bank_q     <= r_bank_c;
                rd_byp_v_q    <= 1'b1;
                rd_byp_data_q <= wdata_i;
            end else begin
                rd_valid_d1_q <= 1'b0;
                rd_byp_v_q    <= 1'b0;
            end
        end
    end

`ifdef MOSAIC_CHIMERA_SRAM_MUTANT_BAD_LAT
    logic [DATA_W-1:0] bad_lat_q;
    always_ff @(posedge clk_i) begin : ff_uoc_bad_lat
        if (!rst_ni) bad_lat_q <= '0;
        else         bad_lat_q <= rd_valid_d1_q ? live_rdata_c : hold_data_q;
    end
    assign rdata_o = bad_lat_q;
`else
    assign rdata_o = rd_valid_d1_q ? live_rdata_c : hold_data_q;
`endif

endmodule

// ----------------------------------------------------------------------------
// 2. ParseVM LUT + Program Store:
//    - Macro 0: `prog` (1024x64b via 2x `512x64_m4`, or 256x64b via `256x64_m4_ww`)
//    - Macro 1: `lut_desc` (256x64b via `256x64_m4_ww`)
//    - Macro 2: `{1'b0, lut_meta_ext[3:0], lut_meta[22:0], lut_imm[35:0]}` (256x64b)
// ----------------------------------------------------------------------------
module w4_chimera_pvm_sram_ics55 #(
    parameter int unsigned PROG_ENTRIES = 256,
    parameter int unsigned WBQ_DEPTH    = 32,
    localparam int unsigned PROG_ADDR_W = (PROG_ENTRIES <= 1) ? 1 : $clog2(PROG_ENTRIES)
) (
    input  logic                   clk_i,
    input  logic                   rst_ni,
    input  logic                   clear_all_i,

    // Macro 0: ParseVM Program 1RW port
    input  logic                   prog_re_i,
    input  logic                   prog_we_i,
    input  logic [PROG_ADDR_W-1:0] prog_addr_i,
    input  logic [63:0]            prog_wdata_i,
    output logic [63:0]            prog_rdata_o,

    // Macro 1 + Macro 2: Tier-1 LUT 1RW ports
    input  logic                   lut_re_i,
    input  logic [7:0]             lut_addr_i,
    input  logic                   lut_meta_we_i,
    input  logic [22:0]            lut_meta_wdata_i,
    output logic [22:0]            lut_meta_rdata_o,
    input  logic [3:0]             lut_meta_ext_wdata_i = 4'd0,
    output logic [3:0]             lut_meta_ext_rdata_o,
    input  logic                   lut_desc_we_i,
    input  logic [63:0]            lut_desc_wdata_i,
    output logic [63:0]            lut_desc_rdata_o,
    input  logic                   lut_imm_we_i,
    input  logic [35:0]            lut_imm_wdata_i,
    output logic [35:0]            lut_imm_rdata_o,
    output logic                   m2_wbq_busy_o
);
    // ---- Macro 0: ParseVM Program (1024x64b via 2x 512x64_m4 OR 256x64b via 256x64_m4_ww) ----
    if (PROG_ENTRIES == 1024) begin : g_prog_1024
        logic [1:0][63:0] m0_bank_q_w;
        for (genvar gpb = 0; gpb < 2; gpb = gpb + 1) begin : g_prog_bank
            logic        pb_sel_c, pb_we_c, pb_re_c, pb_ce_c;
            logic        pb_ceb_c, pb_gweb_c;
            logic [63:0] pb_web_c;

            assign pb_sel_c = (prog_addr_i[9] == (gpb == 1));
            assign pb_we_c  = prog_we_i && pb_sel_c;
            assign pb_re_c  = prog_re_i && !prog_we_i && pb_sel_c;
            assign pb_ce_c  = pb_we_c || pb_re_c;
            assign pb_ceb_c = ~pb_ce_c;
`ifdef MOSAIC_CHIMERA_SRAM_MUTANT_BAD_WEB
            assign pb_gweb_c = pb_we_c;
            assign pb_web_c  = {64{pb_we_c}};
`else
            assign pb_gweb_c = ~pb_we_c;
            assign pb_web_c  = {64{~pb_we_c}};
`endif

            ics55_ecos_sram_512x64_m4
`ifndef SYNTHESIS
`ifndef ICS55_SRAM_STUB
                #(.Q_NO_TOG(0))
`endif
`endif
            u_pvm_prog_sram (
                .CLK  (clk_i),
                .CEB  (pb_ceb_c),
                .GWEB (pb_gweb_c),
                .WEB  (pb_web_c),
                .A    (prog_addr_i[8:0]),
                .D    (prog_wdata_i),
                .Q    (m0_bank_q_w[gpb]),
                .MARE (1'b0),
                .MAR  (4'b1000)
            );
        end

        logic        m0_rd_v_d1_q;
        logic        m0_rd_bank_q;
        logic [63:0] m0_hold_q;
        logic [63:0] m0_live_c;

        assign m0_live_c = m0_bank_q_w[m0_rd_bank_q];
        always_ff @(posedge clk_i) begin : ff_m0_hold1024
            if (!rst_ni) begin
                m0_rd_v_d1_q <= 1'b0;
                m0_rd_bank_q <= 1'b0;
                m0_hold_q    <= 64'd0;
            end else begin
                if (m0_rd_v_d1_q) m0_hold_q <= m0_live_c;
                m0_rd_v_d1_q <= prog_re_i && !prog_we_i;
                if (prog_re_i && !prog_we_i) m0_rd_bank_q <= prog_addr_i[9];
            end
        end
        assign prog_rdata_o = m0_rd_v_d1_q ? m0_live_c : m0_hold_q;
    end else begin : g_prog_256
        logic        m0_ce_c, m0_we_c, m0_ceb_c, m0_gweb_c;
        logic [63:0] m0_q_w;
        logic        m0_rd_v_d1_q;
        logic [63:0] m0_hold_q;

        assign m0_we_c   = prog_we_i;
        assign m0_ce_c   = prog_we_i || prog_re_i;
        assign m0_ceb_c  = ~m0_ce_c;
`ifdef MOSAIC_CHIMERA_SRAM_MUTANT_BAD_WEB
        assign m0_gweb_c = m0_we_c;
`else
        assign m0_gweb_c = ~m0_we_c;
`endif

        ics55_ecos_sram_256x64_m4_ww
`ifndef SYNTHESIS
`ifndef ICS55_SRAM_STUB
            #(.Q_NO_TOG(0))
`endif
`endif
        u_pvm_prog_sram (
            .CLK  (clk_i),
            .CEB  (m0_ceb_c),
            .GWEB (m0_gweb_c),
            .A    (prog_addr_i[7:0]),
            .D    (prog_wdata_i),
            .Q    (m0_q_w),
            .MARE (1'b0),
            .MAR  (4'b1000)
        );

        always_ff @(posedge clk_i) begin : ff_m0_hold
            if (!rst_ni) begin
                m0_rd_v_d1_q <= 1'b0;
                m0_hold_q    <= 64'd0;
            end else begin
                if (m0_rd_v_d1_q) m0_hold_q <= m0_q_w;
                m0_rd_v_d1_q <= prog_re_i && !prog_we_i;
            end
        end
        assign prog_rdata_o = m0_rd_v_d1_q ? m0_q_w : m0_hold_q;
    end

    // ---- Macro 1: LUT Descriptor (256x64b) ----
    logic        m1_ce_c, m1_we_c, m1_ceb_c, m1_gweb_c;
    logic [63:0] m1_q_w;
    logic        m1_rd_v_d1_q;
    logic [63:0] m1_hold_q;

    assign m1_we_c   = lut_desc_we_i;
    assign m1_ce_c   = lut_desc_we_i || (lut_re_i && !lut_meta_we_i && !lut_imm_we_i);
    assign m1_ceb_c  = ~m1_ce_c;
`ifdef MOSAIC_CHIMERA_SRAM_MUTANT_BAD_WEB
    assign m1_gweb_c = m1_we_c;
`else
    assign m1_gweb_c = ~m1_we_c;
`endif

    ics55_ecos_sram_256x64_m4_ww
`ifndef SYNTHESIS
`ifndef ICS55_SRAM_STUB
        #(.Q_NO_TOG(0))
`endif
`endif
    u_lut_desc_sram (
        .CLK  (clk_i),
        .CEB  (m1_ceb_c),
        .GWEB (m1_gweb_c),
        .A    (lut_addr_i),
        .D    (lut_desc_wdata_i),
        .Q    (m1_q_w),
        .MARE (1'b0),
        .MAR  (4'b1000)
    );

    always_ff @(posedge clk_i) begin : ff_m1_hold
        if (!rst_ni) begin
            m1_rd_v_d1_q <= 1'b0;
            m1_hold_q    <= 64'd0;
        end else begin
            if (m1_rd_v_d1_q) m1_hold_q <= m1_q_w;
            m1_rd_v_d1_q <= lut_re_i && !lut_desc_we_i && !lut_meta_we_i && !lut_imm_we_i;
        end
    end
    assign lut_desc_rdata_o = m1_rd_v_d1_q ? m1_q_w : m1_hold_q;

    // ---- Macro 2: Packed `{1'b0, lut_meta_ext[3:0], lut_meta[22:0], lut_imm[35:0]}` (256x64b) ----
    logic [26:0]  meta27_wdata_c;
    assign meta27_wdata_c = {lut_meta_ext_wdata_i, lut_meta_wdata_i};

    logic [255:0] meta_init_q;
    logic [255:0] imm_init_q;

    // Pending 1-cycle pre-read state for partial overwrite of an initialized entry
    logic         pend_valid_q;
    logic [7:0]   pend_addr_q;
    logic         pend_has_meta_q;
    logic [26:0]  pend_meta_q;
    logic [35:0]  pend_imm_q;

    // Full-63b writeback queue (`wbq`) for deferred 1-cycle writes
    logic [WBQ_DEPTH-1:0]       wbq_valid_q;
    logic [WBQ_DEPTH-1:0][7:0]  wbq_addr_q;
    logic [WBQ_DEPTH-1:0][62:0] wbq_data_q;

    /* verilator lint_off UNUSEDSIGNAL */
    logic [63:0]  m2_q_w;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [62:0]  pend_merged_c;

    assign pend_merged_c = {
        pend_has_meta_q ? pend_meta_q : m2_q_w[62:36],
        pend_has_meta_q ? m2_q_w[35:0] : pend_imm_q
    };

    // Combinational probe of `wbq` for `lut_addr_i`
    logic        wbq_hit_c;
    logic [$clog2(WBQ_DEPTH)-1:0] wbq_hit_idx_c;
    logic [62:0] wbq_hit_data_c;
    logic        wbq_any_c;
    logic [$clog2(WBQ_DEPTH)-1:0] wbq_head_idx_c;
    logic        wbq_free_c;
    logic [$clog2(WBQ_DEPTH)-1:0] wbq_free_idx_c;

    always_comb begin : comb_wbq_lookup
        wbq_hit_c      = 1'b0;
        wbq_hit_idx_c  = '0;
        wbq_hit_data_c = 63'd0;
        wbq_any_c      = 1'b0;
        wbq_head_idx_c = '0;
        wbq_free_c     = 1'b0;
        wbq_free_idx_c = '0;
        for (int unsigned i = 0; i < WBQ_DEPTH; i = i + 1) begin
            if (wbq_valid_q[i]) begin
                if (!wbq_any_c) begin
                    wbq_any_c      = 1'b1;
                    wbq_head_idx_c = i[$clog2(WBQ_DEPTH)-1:0];
                end
                if (wbq_addr_q[i] == lut_addr_i) begin
                    wbq_hit_c      = 1'b1;
                    wbq_hit_idx_c  = i[$clog2(WBQ_DEPTH)-1:0];
                    wbq_hit_data_c = wbq_data_q[i];
                end
            end else if (!wbq_free_c) begin
                wbq_free_c     = 1'b1;
                wbq_free_idx_c = i[$clog2(WBQ_DEPTH)-1:0];
            end
        end
    end

    logic any_m2_we_c, both_m2_we_c, part_m2_we_c, eff_lut_re_c;
    logic pend_addr_match_c;
    logic part_known_zero_c;

    assign any_m2_we_c       = lut_meta_we_i || lut_imm_we_i;
    assign both_m2_we_c      = lut_meta_we_i && lut_imm_we_i;
    assign part_m2_we_c      = lut_meta_we_i ^ lut_imm_we_i;
    assign eff_lut_re_c      = lut_re_i && !any_m2_we_c && !lut_desc_we_i;
    assign pend_addr_match_c = pend_valid_q && (pend_addr_q == lut_addr_i);
    assign part_known_zero_c = part_m2_we_c && !pend_addr_match_c && !wbq_hit_c &&
                               (lut_meta_we_i ? !imm_init_q[lut_addr_i] : !meta_init_q[lut_addr_i]);

    // Macro 2 port arbitration
    logic        m2_ce_c, m2_we_c;
    logic [7:0]  m2_addr_c;
    logic [62:0] m2_wdata63_c;

    logic        start_pend_rd_c;
    logic        commit_pend_direct_c;
    logic        push_pend_to_wbq_c;
    logic        drain_wbq_head_c;
    logic        upd_wbq_hit_c;
    logic [62:0] upd_wbq_data_c;

`ifdef MOSAIC_CHIMERA_SRAM_MUTANT_BAD_RMW
    localparam bit MUT_BAD_RMW = 1'b1;
`else
    localparam bit MUT_BAD_RMW = 1'b0;
`endif

    always_comb begin : comb_m2_arb
        m2_ce_c              = 1'b0;
        m2_we_c              = 1'b0;
        m2_addr_c            = lut_addr_i;
        m2_wdata63_c         = 63'd0;
        start_pend_rd_c      = 1'b0;
        commit_pend_direct_c = 1'b0;
        push_pend_to_wbq_c   = 1'b0;
        drain_wbq_head_c     = 1'b0;
        upd_wbq_hit_c        = 1'b0;
        upd_wbq_data_c       = 63'd0;

        if (MUT_BAD_RMW) begin
            // NEGATIVE CONTROL: naive word overwrite clobbers untouched half!
            if (any_m2_we_c) begin
                m2_ce_c      = 1'b1;
                m2_we_c      = 1'b1;
                m2_addr_c    = lut_addr_i;
                m2_wdata63_c = {lut_meta_we_i ? meta27_wdata_c  : 27'd0,
                                lut_imm_we_i  ? lut_imm_wdata_i : 36'd0};
            end else if (eff_lut_re_c) begin
                m2_ce_c   = 1'b1;
                m2_we_c   = 1'b0;
                m2_addr_c = lut_addr_i;
            end
        end else if (both_m2_we_c) begin
            // Full 63b write directly to Macro 2
            m2_ce_c      = 1'b1;
            m2_we_c      = 1'b1;
            m2_addr_c    = lut_addr_i;
            m2_wdata63_c = {meta27_wdata_c, lut_imm_wdata_i};
            if (pend_valid_q && !pend_addr_match_c) begin
                push_pend_to_wbq_c = 1'b1;
            end
        end else if (part_m2_we_c) begin
            if (pend_addr_match_c) begin
                // Combine incoming partial write with `pend_merged_c` and write directly!
                m2_ce_c              = 1'b1;
                m2_we_c              = 1'b1;
                m2_addr_c            = lut_addr_i;
                m2_wdata63_c         = {lut_meta_we_i ? meta27_wdata_c  : pend_merged_c[62:36],
                                        lut_imm_we_i  ? lut_imm_wdata_i : pend_merged_c[35:0]};
                commit_pend_direct_c = 1'b1;
            end else if (wbq_hit_c) begin
                // Update existing `wbq` entry in-place; Macro 2 is free to commit `pend_q` or drain `wbq`!
                upd_wbq_hit_c  = 1'b1;
                upd_wbq_data_c = {lut_meta_we_i ? meta27_wdata_c  : wbq_hit_data_c[62:36],
                                  lut_imm_we_i  ? lut_imm_wdata_i : wbq_hit_data_c[35:0]};
                if (pend_valid_q) begin
                    m2_ce_c              = 1'b1;
                    m2_we_c              = 1'b1;
                    m2_addr_c            = pend_addr_q;
                    m2_wdata63_c         = pend_merged_c;
                    commit_pend_direct_c = 1'b1;
                end else begin
                    // Write updated entry straight through to Macro 2 as well!
                    m2_ce_c          = 1'b1;
                    m2_we_c          = 1'b1;
                    m2_addr_c        = lut_addr_i;
                    m2_wdata63_c     = upd_wbq_data_c;
                end
            end else if (part_known_zero_c) begin
                // Uninitialized partner half is known 0 -> 1-cycle direct write!
                m2_ce_c      = 1'b1;
                m2_we_c      = 1'b1;
                m2_addr_c    = lut_addr_i;
                m2_wdata63_c = {lut_meta_we_i ? meta27_wdata_c  : 27'd0,
                                lut_imm_we_i  ? lut_imm_wdata_i : 36'd0};
                if (pend_valid_q) begin
                    push_pend_to_wbq_c = 1'b1;
                end
            end else begin
                // Partner half lives in Macro 2 -> issue 1-cycle pre-read now!
                m2_ce_c         = 1'b1;
                m2_we_c         = 1'b0;
                m2_addr_c       = lut_addr_i;
                start_pend_rd_c = 1'b1;
                if (pend_valid_q) begin
                    push_pend_to_wbq_c = 1'b1;
                end
            end
        end else if (eff_lut_re_c) begin
            if (pend_addr_match_c) begin
                // Read hits `pend_merged_c`: commit `pend_merged_c` to Macro 2 now while returning via bypass!
                m2_ce_c              = 1'b1;
                m2_we_c              = 1'b1;
                m2_addr_c            = pend_addr_q;
                m2_wdata63_c         = pend_merged_c;
                commit_pend_direct_c = 1'b1;
            end else if (wbq_hit_c) begin
                // Read satisfied from `wbq_hit_data_c`; use free Macro 2 cycle to commit `pend_q` or drain `wbq`!
                if (pend_valid_q) begin
                    m2_ce_c              = 1'b1;
                    m2_we_c              = 1'b1;
                    m2_addr_c            = pend_addr_q;
                    m2_wdata63_c         = pend_merged_c;
                    commit_pend_direct_c = 1'b1;
                end else if (wbq_any_c) begin
                    m2_ce_c          = 1'b1;
                    m2_we_c          = 1'b1;
                    m2_addr_c        = wbq_addr_q[wbq_head_idx_c];
                    m2_wdata63_c     = wbq_data_q[wbq_head_idx_c];
                    drain_wbq_head_c = 1'b1;
                end
            end else begin
                // Read Macro 2; if `pend_q` was waiting on a different addr, push `pend_merged_c` to `wbq`
                m2_ce_c   = 1'b1;
                m2_we_c   = 1'b0;
                m2_addr_c = lut_addr_i;
                if (pend_valid_q) begin
                    push_pend_to_wbq_c = 1'b1;
                end
            end
        end else begin
            // Idle on Macro 2 (`lut_desc_we_i`, `prog_we_i`, or idle): commit `pend_q` or drain `wbq`!
            if (pend_valid_q) begin
                m2_ce_c              = 1'b1;
                m2_we_c              = 1'b1;
                m2_addr_c            = pend_addr_q;
                m2_wdata63_c         = pend_merged_c;
                commit_pend_direct_c = 1'b1;
            end else if (wbq_any_c) begin
                m2_ce_c          = 1'b1;
                m2_we_c          = 1'b1;
                m2_addr_c        = wbq_addr_q[wbq_head_idx_c];
                m2_wdata63_c     = wbq_data_q[wbq_head_idx_c];
                drain_wbq_head_c = 1'b1;
            end
        end
    end

    logic m2_ceb_c, m2_gweb_c;
    assign m2_ceb_c = ~m2_ce_c;
`ifdef MOSAIC_CHIMERA_SRAM_MUTANT_BAD_WEB
    assign m2_gweb_c = m2_we_c;
`else
    assign m2_gweb_c = ~m2_we_c;
`endif

    ics55_ecos_sram_256x64_m4_ww
`ifndef SYNTHESIS
`ifndef ICS55_SRAM_STUB
        #(.Q_NO_TOG(0))
`endif
`endif
    u_lut_meta_imm_sram (
        .CLK  (clk_i),
        .CEB  (m2_ceb_c),
        .GWEB (m2_gweb_c),
        .A    (m2_addr_c),
        .D    ({1'b0, m2_wdata63_c}),
        .Q    (m2_q_w),
        .MARE (1'b0),
        .MAR  (4'b1000)
    );

    logic        m2_rd_v_d1_q;
    logic        m2_byp_v_q;
    logic [62:0] m2_byp_data_q;
    logic [62:0] m2_hold_q;
    logic [62:0] m2_live63_c;

    assign m2_live63_c = m2_byp_v_q ? m2_byp_data_q : m2_q_w[62:0];

    always_ff @(posedge clk_i) begin : ff_m2_state
        if (!rst_ni) begin
            meta_init_q     <= 256'd0;
            imm_init_q      <= 256'd0;
            pend_valid_q    <= 1'b0;
            pend_addr_q     <= 8'd0;
            pend_has_meta_q <= 1'b0;
            pend_meta_q     <= 27'd0;
            pend_imm_q      <= 36'd0;
            wbq_valid_q     <= '0;
            wbq_addr_q      <= '0;
            wbq_data_q      <= '0;
            m2_rd_v_d1_q    <= 1'b0;
            m2_byp_v_q      <= 1'b0;
            m2_byp_data_q   <= 63'd0;
            m2_hold_q       <= 63'd0;
        end else begin
            if (m2_rd_v_d1_q) begin
                m2_hold_q <= m2_live63_c;
            end

            if (clear_all_i) begin
                meta_init_q  <= 256'd0;
                imm_init_q   <= 256'd0;
                pend_valid_q <= 1'b0;
                wbq_valid_q  <= '0;
                m2_rd_v_d1_q <= 1'b0;
                m2_byp_v_q   <= 1'b0;
            end else begin
                if (lut_meta_we_i) meta_init_q[lut_addr_i] <= 1'b1;
                if (lut_imm_we_i)  imm_init_q[lut_addr_i]  <= 1'b1;

                // Manage `wbq` updates, drains, invalidations on full/known-zero writes, and pushes
                if (both_m2_we_c && wbq_hit_c) begin
                    wbq_valid_q[wbq_hit_idx_c] <= 1'b0;
                end else if (upd_wbq_hit_c) begin
                    if (!pend_valid_q) begin
                        // Written straight through to Macro 2 this cycle -> retire `wbq` slot!
                        wbq_valid_q[wbq_hit_idx_c] <= 1'b0;
                    end else begin
                        wbq_data_q[wbq_hit_idx_c] <= upd_wbq_data_c;
                    end
                end
                if (drain_wbq_head_c) begin
                    wbq_valid_q[wbq_head_idx_c] <= 1'b0;
                end
                if (push_pend_to_wbq_c) begin
                    // Coalesce if `pend_addr_q` already exists in `wbq`, else allocate `wbq_free_idx_c`
                    logic found_pend_in_wbq_v;
                    found_pend_in_wbq_v = 1'b0;
                    for (int unsigned k = 0; k < WBQ_DEPTH; k = k + 1) begin
                        if (wbq_valid_q[k] && (wbq_addr_q[k] == pend_addr_q)) begin
                            wbq_data_q[k]       <= pend_merged_c;
                            found_pend_in_wbq_v = 1'b1;
                        end
                    end
                    if (!found_pend_in_wbq_v && wbq_free_c) begin
                        wbq_valid_q[wbq_free_idx_c] <= 1'b1;
                        wbq_addr_q[wbq_free_idx_c]  <= pend_addr_q;
                        wbq_data_q[wbq_free_idx_c]  <= pend_merged_c;
                    end
                end

                // Manage `pend_q`
                if (start_pend_rd_c) begin
                    pend_valid_q    <= 1'b1;
                    pend_addr_q     <= lut_addr_i;
                    pend_has_meta_q <= lut_meta_we_i;
                    pend_meta_q     <= meta27_wdata_c;
                    pend_imm_q      <= lut_imm_wdata_i;
                end else if (both_m2_we_c || commit_pend_direct_c || push_pend_to_wbq_c) begin
                    pend_valid_q <= 1'b0;
                end

                // Manage read output & bypass
                if (eff_lut_re_c) begin
                    m2_rd_v_d1_q <= 1'b1;
`ifndef MOSAIC_CHIMERA_SRAM_MUTANT_BAD_RMW
                    if (pend_addr_match_c) begin
                        m2_byp_v_q    <= 1'b1;
                        m2_byp_data_q <= pend_merged_c;
                    end else if (wbq_hit_c) begin
                        m2_byp_v_q    <= 1'b1;
                        m2_byp_data_q <= wbq_hit_data_c;
                    end else begin
                        m2_byp_v_q    <= 1'b0;
                    end
`else
                    m2_byp_v_q <= 1'b0;
`endif
                end else begin
                    m2_rd_v_d1_q <= 1'b0;
                    m2_byp_v_q   <= 1'b0;
                end
            end
        end
    end

    logic [62:0] m2_out63_c;
    assign m2_out63_c           = m2_rd_v_d1_q ? m2_live63_c : m2_hold_q;
    assign lut_meta_ext_rdata_o = m2_out63_c[62:59];
    assign lut_meta_rdata_o     = m2_out63_c[58:36];
    assign lut_imm_rdata_o      = m2_out63_c[35:0];
    assign m2_wbq_busy_o        = pend_valid_q || (|wbq_valid_q);

endmodule

// ----------------------------------------------------------------------------
// 3. Tier-2 32-Entry CAM Store (5x64b/rule = 160 rows): 1x `ics55_ecos_sram_256x64_m4_ww`
// ----------------------------------------------------------------------------
module w4_chimera_cam_sram_ics55 (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        re_i,
    input  logic [7:0]  raddr_i,
    output logic [63:0] rdata_o,
    input  logic        we_i,
    input  logic [7:0]  waddr_i,
    input  logic [63:0] wdata_i
);
    logic        c_ce_c, c_we_c, c_ceb_c, c_gweb_c;
    logic [7:0]  c_addr_c;
    logic [63:0] c_q_w;
    logic        c_rd_v_d1_q;
    logic [63:0] c_hold_q;

    assign c_we_c   = we_i;
    assign c_ce_c   = we_i || re_i;
    assign c_addr_c = we_i ? waddr_i : raddr_i;
    assign c_ceb_c  = ~c_ce_c;
`ifdef MOSAIC_CHIMERA_SRAM_MUTANT_BAD_WEB
    assign c_gweb_c = c_we_c;
`else
    assign c_gweb_c = ~c_we_c;
`endif

    ics55_ecos_sram_256x64_m4_ww
`ifndef SYNTHESIS
`ifndef ICS55_SRAM_STUB
        #(.Q_NO_TOG(0))
`endif
`endif
    u_cam_rule_sram (
        .CLK  (clk_i),
        .CEB  (c_ceb_c),
        .GWEB (c_gweb_c),
        .A    (c_addr_c),
        .D    (wdata_i),
        .Q    (c_q_w),
        .MARE (1'b0),
        .MAR  (4'b1000)
    );

    always_ff @(posedge clk_i) begin : ff_cam_hold
        if (!rst_ni) begin
            c_rd_v_d1_q <= 1'b0;
            c_hold_q    <= 64'd0;
        end else begin
            if (c_rd_v_d1_q) c_hold_q <= c_q_w;
            c_rd_v_d1_q <= re_i && !we_i;
        end
    end

    assign rdata_o = c_rd_v_d1_q ? c_q_w : c_hold_q;
endmodule

// ----------------------------------------------------------------------------
// 4. Emitter Template Store (`COLD_EMIT_W=2`):
//    2x `ics55_ecos_sram_512x64_m4` (TPL_DEPTH=512) or 2x `256x64_m4_ww` (256)
// ----------------------------------------------------------------------------
module w4_chimera_emit_sram_ics55 #(
    parameter int unsigned LANES        = 2,
    parameter int unsigned TPL_DEPTH    = 256,
    localparam int unsigned TPL_ADDR_W  = (TPL_DEPTH <= 1) ? 1 : $clog2(TPL_DEPTH)
) (
    input  logic                       clk_i,
    input  logic                       rst_ni,
    input  logic [LANES-1:0]           re_i,
    input  logic [LANES*TPL_ADDR_W-1:0] raddr_i,
    output logic [LANES*64-1:0]        rdata_o,
    input  logic                       we_i,
    input  logic [TPL_ADDR_W-1:0]      waddr_i,
    input  logic [63:0]                wdata_i
);
    for (genvar gl = 0; gl < LANES; gl = gl + 1) begin : g_emit_lane
        logic                  l_ce_c, l_we_c, l_ceb_c, l_gweb_c;
        logic [TPL_ADDR_W-1:0] l_addr_c;
        logic [63:0]           l_q_w;
        logic                  l_rd_v_d1_q;
        logic [63:0]           l_hold_q;

        assign l_we_c   = we_i;
        assign l_ce_c   = we_i || re_i[gl];
        assign l_addr_c = we_i ? waddr_i : raddr_i[gl*TPL_ADDR_W +: TPL_ADDR_W];
        assign l_ceb_c  = ~l_ce_c;
`ifdef MOSAIC_CHIMERA_SRAM_MUTANT_BAD_WEB
        assign l_gweb_c = l_we_c;
`else
        assign l_gweb_c = ~l_we_c;
`endif

        if (TPL_DEPTH == 512) begin : g_emit_512
            logic [63:0] l_web_c;
            assign l_web_c = {64{l_gweb_c}};
            ics55_ecos_sram_512x64_m4
`ifndef SYNTHESIS
`ifndef ICS55_SRAM_STUB
                #(.Q_NO_TOG(0))
`endif
`endif
            u_emit_tpl_sram (
                .CLK  (clk_i),
                .CEB  (l_ceb_c),
                .GWEB (l_gweb_c),
                .WEB  (l_web_c),
                .A    (l_addr_c[8:0]),
                .D    (wdata_i),
                .Q    (l_q_w),
                .MARE (1'b0),
                .MAR  (4'b1000)
            );
        end else begin : g_emit_256
            ics55_ecos_sram_256x64_m4_ww
`ifndef SYNTHESIS
`ifndef ICS55_SRAM_STUB
                #(.Q_NO_TOG(0))
`endif
`endif
            u_emit_tpl_sram (
                .CLK  (clk_i),
                .CEB  (l_ceb_c),
                .GWEB (l_gweb_c),
                .A    (l_addr_c[7:0]),
                .D    (wdata_i),
                .Q    (l_q_w),
                .MARE (1'b0),
                .MAR  (4'b1000)
            );
        end

        always_ff @(posedge clk_i) begin : ff_emit_hold
            if (!rst_ni) begin
                l_rd_v_d1_q <= 1'b0;
                l_hold_q    <= 64'd0;
            end else begin
                if (l_rd_v_d1_q) l_hold_q <= l_q_w;
                l_rd_v_d1_q <= re_i[gl] && !we_i;
            end
        end

        assign rdata_o[gl*64 +: 64] = l_rd_v_d1_q ? l_q_w : l_hold_q;
    end
endmodule

// ----------------------------------------------------------------------------
// 5. Cold Control-Flow Descriptor Cache (2-Way 1024x64b = 8 KiB):
//    2x `ics55_ecos_sram_512x64_m4` (Way 0 + Way 1, 1RW sync-read)
// ----------------------------------------------------------------------------
module w4_chimera_cf_sram_ics55 (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        re_i,
    input  logic [8:0]  raddr_i,
    output logic [63:0] rdata0_o,
    output logic [63:0] rdata1_o,
    input  logic        we0_i,
    input  logic        we1_i,
    input  logic [8:0]  waddr_i,
    input  logic [63:0] wdata_i
);
    logic [1:0][63:0] way_rdata_w;

    for (genvar gw = 0; gw < 2; gw = gw + 1) begin : g_cf_way
        logic        w_we_c, w_re_c, w_ce_c, w_ceb_c, w_gweb_c;
        logic [8:0]  w_addr_c;
        logic [63:0] w_web_c;
        logic [63:0] w_q_w;
        logic        w_rd_v_d1_q;
        logic [63:0] w_hold_q;

        assign w_we_c   = (gw == 0) ? we0_i : we1_i;
        assign w_re_c   = re_i && !w_we_c;
        assign w_ce_c   = w_we_c || w_re_c;
        assign w_addr_c = w_we_c ? waddr_i : raddr_i;
        assign w_ceb_c  = ~w_ce_c;
`ifdef MOSAIC_CHIMERA_SRAM_MUTANT_BAD_WEB
        assign w_gweb_c = w_we_c;
        assign w_web_c  = {64{w_we_c}};
`else
        assign w_gweb_c = ~w_we_c;
        assign w_web_c  = {64{~w_we_c}};
`endif

        ics55_ecos_sram_512x64_m4
`ifndef SYNTHESIS
`ifndef ICS55_SRAM_STUB
            #(.Q_NO_TOG(0))
`endif
`endif
        u_cf_way_sram (
            .CLK  (clk_i),
            .CEB  (w_ceb_c),
            .GWEB (w_gweb_c),
            .WEB  (w_web_c),
            .A    (w_addr_c),
            .D    (wdata_i),
            .Q    (w_q_w),
            .MARE (1'b0),
            .MAR  (4'b1000)
        );

        always_ff @(posedge clk_i) begin : ff_cf_hold
            if (!rst_ni) begin
                w_rd_v_d1_q <= 1'b0;
                w_hold_q    <= 64'd0;
            end else begin
                if (w_rd_v_d1_q) w_hold_q <= w_q_w;
                w_rd_v_d1_q <= w_re_c;
            end
        end

        assign way_rdata_w[gw] = w_rd_v_d1_q ? w_q_w : w_hold_q;
    end

    assign rdata0_o = way_rdata_w[0];
    assign rdata1_o = way_rdata_w[1];
endmodule

`ifdef MOSAIC_W25_OMNI_UNIT_TB
// ============================================================================
// Unit + 13-Macro Vendor `.v` SRAM Lockstep + Chimera-Nano + Mutant Harness Top
// ============================================================================
module tb_w25_chimera_omni_unit_top (
    input  logic         clk_i,
    input  logic         rst_ni,

    // 1. Direct 13-macro hard-SRAM wrapper ports
    input  logic         uoc_re_i,
    input  logic [8:0]   uoc_raddr_i,
    output logic [471:0] uoc_rdata_o,
    input  logic         uoc_we_i,
    input  logic [8:0]   uoc_waddr_i,
    input  logic [471:0] uoc_wdata_i,

    input  logic         pvm_clear_i,
    input  logic         pvm_prog_re_i,
    input  logic         pvm_prog_we_i,
    input  logic [7:0]   pvm_prog_addr_i,
    input  logic [63:0]  pvm_prog_wdata_i,
    output logic [63:0]  pvm_prog_rdata_o,
    input  logic         pvm_lut_re_i,
    input  logic [7:0]   pvm_lut_addr_i,
    input  logic         pvm_lut_meta_we_i,
    input  logic [22:0]  pvm_lut_meta_wdata_i,
    output logic [22:0]  pvm_lut_meta_rdata_o,
    input  logic         pvm_lut_desc_we_i,
    input  logic [63:0]  pvm_lut_desc_wdata_i,
    output logic [63:0]  pvm_lut_desc_rdata_o,
    input  logic         pvm_lut_imm_we_i,
    input  logic [35:0]  pvm_lut_imm_wdata_i,
    output logic [35:0]  pvm_lut_imm_rdata_o,
    output logic         pvm_m2_wbq_busy_o,

    input  logic         cam_re_i,
    input  logic [7:0]   cam_raddr_i,
    output logic [63:0]  cam_rdata_o,
    input  logic         cam_we_i,
    input  logic [7:0]   cam_waddr_i,
    input  logic [63:0]  cam_wdata_i,

    input  logic [1:0]   emit_re_i,
    input  logic [15:0]  emit_raddr_i,
    output logic [127:0] emit_rdata_o,
    input  logic         emit_we_i,
    input  logic [7:0]   emit_waddr_i,
    input  logic [63:0]  emit_wdata_i,

    // 2. `mosaic_chimera_vm_fetch #(.PIPE_ALIGN_OUT(1))` P1 ports
    input  logic [7:0]   vmf_mode_key_i,
    input  logic         vmf_pg16k_en_i,
    input  logic         vmf_endian_be_en_i,
    input  logic         vmf_pkt_buf_mode_en_i,
    input  logic [15:0]  vmf_pkt_len_i,
    input  logic         vmf_flush_i,
    input  logic         vmf_redirect_valid_i,
    input  logic [63:0]  vmf_redirect_pc_i,
    output logic         vmf_l1i_req_valid_o,
    input  logic         vmf_l1i_req_ready_i,
    output logic [63:0]  vmf_l1i_req_va_o,
    input  logic         vmf_rsp_valid_i,
    output logic         vmf_rsp_ready_o,
    input  logic [63:0]  vmf_rsp_data_i,
    input  logic [43:0]  vmf_rsp_phys_page_i,
    input  logic         vmf_page_fault_i,
    input  logic         vmf_pte_x_ok_i,
    input  logic [4:0]   vmf_fault_cause_i,
    input  logic [63:0]  vmf_fault_vaddr_i,
    output logic         vmf_win_valid_o,
    output logic [127:0] vmf_win_bytes_o,
    output logic [4:0]   vmf_win_valid_bytes_o,
    output logic [63:0]  vmf_win_pc_o,
    output logic         vmf_win_tail_fault_o,
    output logic         vmf_win_fault_o,
    output logic [4:0]   vmf_win_fault_cause_o,
    output logic [63:0]  vmf_win_fault_vaddr_o,
    input  logic         vmf_consume_valid_i,
    input  logic [4:0]   vmf_consume_len_i,
    input  logic         vmf_need_more_bytes_i,

    // 3. `mosaic_aux6_rename #(.PIPE_FREE_HEAD(1))` vs `#(.PIPE_FREE_HEAD(0))` ports
    input  logic [3:0]   aux_alloc_valid_i,
    input  logic [3:0]   aux_alloc_wr_i,
    input  logic [3:0]   aux_alloc_rd_i,
    output logic         aux_alloc_ready_o,
    output logic [3:0]   aux_alloc_wr_valid_o,
    output logic [15:0]  aux_alloc_wr_tag_o,
    output logic [15:0]  aux_alloc_rd_tag_o,
    input  logic         aux_wb_valid_i,
    input  logic [3:0]   aux_wb_tag_i,
    input  logic [5:0]   aux_wb_val_i,
    input  logic         aux_ckpt_save_i,
    input  logic [2:0]   aux_ckpt_save_id_i,
    input  logic         aux_ckpt_restore_i,
    input  logic [2:0]   aux_ckpt_restore_id_i,
    input  logic         aux_flush_i,
    input  logic [3:0]   aux_ret_valid_i,
    input  logic [3:0]   aux_ret_wr_i,
    input  logic [15:0]  aux_ret_tag_i,
    output logic [4:0]   aux_free_count_o,
    output logic [4:0]   aux_ref_free_count_o,

    // 4. Lockstep `u_fe_hard` (13 vendor `.v` macros) + `u_fe_soft` + `u_fe_nano`
    input  logic         fe_nano_sel_i,
    input  logic [7:0]   fe_mode_key_i,
    input  logic         fe_flush_i,
    input  logic         fe_out_ready_i,
    input  logic         fe_cfg_valid_i,
    input  logic [2:0]   fe_cfg_op_i,
    input  logic [9:0]   fe_cfg_idx_i,
    input  logic [2:0]   fe_cfg_subword_i,
    input  logic [63:0]  fe_cfg_data_i,
    input  logic         fe_xcmd_valid_i,
    input  logic [2:0]   fe_xcmd_op_i,
    input  logic [63:0]  fe_xcmd_arg_i,
    input  logic         fe_fence_i_i,
    input  logic         fe_uoc_inv_all_i,
    input  logic         fe_ckpt_save_i,
    input  logic [1:0]   fe_ckpt_save_id_i,
    input  logic         fe_arch_commit_i,
    input  logic         fe_rollback_valid_i,
    input  logic         fe_rollback_to_arch_i,
    input  logic [1:0]   fe_rollback_ckpt_id_i,
    input  logic         fe_fetch_valid_i,
    input  logic [63:0]  fe_fetch_pc_i,
    input  logic [127:0] fe_fetch_bytes_i,
    input  logic [4:0]   fe_fetch_valid_bytes_i,
    input  logic [15:0]  fe_fetch_asid_i,
    input  logic [43:0]  fe_fetch_phys_page_i,
    input  logic         fe_fetch_exec_perm_ok_i,
    input  logic         fe_uoc_en_i,
    input  logic         fe_uoc_lk_valid_i,
    input  logic [63:0]  fe_uoc_lk_pc_i,
    input  logic         fe_uoc_auto_rf_en_i,
    input  logic [63:0]  fe_vreg_base_pa_i,
    input  logic [1:0]   fe_cfg_lock_i,

    output logic         fe_hard_uoc_hit_o,
    output logic [6:0]   fe_hard_uoc_bytes_o,
    output logic         fe_hard_consumed_valid_o,
    output logic [4:0]   fe_hard_consumed_bytes_o,
    output logic [3:0]   fe_hard_emit_valid_o,
    output logic [11:0]  fe_hard_emit_class_o,
    output logic [23:0]  fe_hard_emit_rd_o,
    output logic [23:0]  fe_hard_emit_rs1_o,
    output logic [23:0]  fe_hard_emit_rs2_o,
    output logic [23:0]  fe_hard_emit_op_o,
    output logic [255:0] fe_hard_emit_imm_o,
    output logic [255:0] fe_hard_emit_pc_o,
    output logic [3:0]   fe_hard_emit_macro_first_o,
    output logic [3:0]   fe_hard_emit_macro_last_o,
    output logic         fe_hard_trap_valid_o,
    output logic [7:0]   fe_hard_trap_code_o,
    output logic [63:0]  fe_hard_trap_pc_o,
    output logic [31:0]  fe_hard_uc_hit_ctr_o,
    output logic [31:0]  fe_hard_uc_fill_ctr_o,
    output logic         fe_hard_xcmd_ready_o,
    output logic         fe_hard_xcmd_ok_o,
    output logic         fe_hard_xcmd_reject_o,
    output logic [7:0]   fe_hard_xcmd_fault_code_o,
    output logic [2:0]   fe_hard_pack_state_o,
    output logic [31:0]  fe_hard_pack_hash_o,
    output logic         fe_lockstep_mismatch_o,

    output logic         fe_nano_uoc_hit_o,
    output logic [6:0]   fe_nano_uoc_bytes_o,
    output logic         fe_nano_consumed_valid_o,
    output logic [4:0]   fe_nano_consumed_bytes_o,
    output logic [3:0]   fe_nano_emit_valid_o,
    output logic [23:0]  fe_nano_emit_op_o,
    output logic [23:0]  fe_nano_emit_rd_o,
    output logic [255:0] fe_nano_emit_imm_o,
    output logic [31:0]  fe_nano_uc_hit_ctr_o,
    output logic [31:0]  fe_nano_uc_fill_ctr_o,
    output logic         fe_nano_xcmd_ready_o,
    output logic         fe_nano_xcmd_ok_o,
    output logic         fe_nano_xcmd_reject_o,
    output logic [7:0]   fe_nano_xcmd_fault_code_o,
    output logic [2:0]   fe_nano_pack_state_o,
    output logic [31:0]  fe_nano_pack_hash_o
);

    w4_chimera_uoc_sram_ics55 #(
        .ENTRIES (512),
        .DATA_W  (472)
    ) u_dut_uoc_sram (
        .clk_i   (clk_i),
        .rst_ni  (rst_ni),
        .re_i    (uoc_re_i),
        .raddr_i (uoc_raddr_i),
        .rdata_o (uoc_rdata_o),
        .we_i    (uoc_we_i),
        .waddr_i (uoc_waddr_i),
        .wdata_i (uoc_wdata_i)
    );

    w4_chimera_pvm_sram_ics55 u_dut_pvm_sram (
        .clk_i                (clk_i),
        .rst_ni               (rst_ni),
        .clear_all_i          (pvm_clear_i),
        .prog_re_i            (pvm_prog_re_i),
        .prog_we_i            (pvm_prog_we_i),
        .prog_addr_i          (pvm_prog_addr_i),
        .prog_wdata_i         (pvm_prog_wdata_i),
        .prog_rdata_o         (pvm_prog_rdata_o),
        .lut_re_i             (pvm_lut_re_i),
        .lut_addr_i           (pvm_lut_addr_i),
        .lut_meta_we_i        (pvm_lut_meta_we_i),
        .lut_meta_wdata_i     (pvm_lut_meta_wdata_i),
        .lut_meta_rdata_o     (pvm_lut_meta_rdata_o),
        .lut_meta_ext_wdata_i (4'd0),
        .lut_meta_ext_rdata_o (),
        .lut_desc_we_i        (pvm_lut_desc_we_i),
        .lut_desc_wdata_i     (pvm_lut_desc_wdata_i),
        .lut_desc_rdata_o     (pvm_lut_desc_rdata_o),
        .lut_imm_we_i         (pvm_lut_imm_we_i),
        .lut_imm_wdata_i      (pvm_lut_imm_wdata_i),
        .lut_imm_rdata_o      (pvm_lut_imm_rdata_o),
        .m2_wbq_busy_o        (pvm_m2_wbq_busy_o)
    );

    w4_chimera_cam_sram_ics55 u_dut_cam_sram (
        .clk_i   (clk_i),
        .rst_ni  (rst_ni),
        .re_i    (cam_re_i),
        .raddr_i (cam_raddr_i),
        .rdata_o (cam_rdata_o),
        .we_i    (cam_we_i),
        .waddr_i (cam_waddr_i),
        .wdata_i (cam_wdata_i)
    );

    w4_chimera_emit_sram_ics55 #(
        .LANES (2)
    ) u_dut_emit_sram (
        .clk_i   (clk_i),
        .rst_ni  (rst_ni),
        .re_i    (emit_re_i),
        .raddr_i (emit_raddr_i),
        .rdata_o (emit_rdata_o),
        .we_i    (emit_we_i),
        .waddr_i (emit_waddr_i),
        .wdata_i (emit_wdata_i)
    );

    /* verilator lint_off PINCONNECTEMPTY */
    mosaic_chimera_vm_fetch #(
        .BEAT_BYTES     (8),
        .QUEUE_BYTES    (32),
        .PIPE_ALIGN_OUT (1'b1)
    ) u_dut_vmf (
        .clk_i                    (clk_i),
        .rst_n_i                  (rst_ni),
        .mode_key_i               (vmf_mode_key_i),
        .fetch_en_i               (1'b1),
        .pg16k_en_i               (vmf_pg16k_en_i),
        .endian_be_en_i           (vmf_endian_be_en_i),
        .pkt_buf_mode_en_i        (vmf_pkt_buf_mode_en_i),
        .pkt_len_i                (vmf_pkt_len_i),
        .flush_i                  (vmf_flush_i),
        .redirect_valid_i         (vmf_redirect_valid_i),
        .redirect_pc_i            (vmf_redirect_pc_i),
        .l1i_req_valid_o          (vmf_l1i_req_valid_o),
        .l1i_req_ready_i          (vmf_l1i_req_ready_i),
        .l1i_req_va_o             (vmf_l1i_req_va_o),
        .rsp_valid_i              (vmf_rsp_valid_i),
        .rsp_ready_o              (vmf_rsp_ready_o),
        .rsp_data_i               (vmf_rsp_data_i),
        .rsp_phys_page_i          (vmf_rsp_phys_page_i),
        .page_fault_i             (vmf_page_fault_i),
        .pte_x_ok_i               (vmf_pte_x_ok_i),
        .fault_cause_i            (vmf_fault_cause_i),
        .fault_vaddr_i            (vmf_fault_vaddr_i),
        .nat_req_ready_o          (),
        .nat_rsp_valid_o          (),
        .nat_rsp_data_o           (),
        .nat_rsp_fault_o          (),
        .nat_rsp_fault_cause_o    (),
        .nat_rsp_fault_vaddr_o    (),
        .native_bypass_o          (),
        .win_valid_o              (vmf_win_valid_o),
        .win_bytes_o              (vmf_win_bytes_o),
        .win_valid_bytes_o        (vmf_win_valid_bytes_o),
        .win_pc_o                 (vmf_win_pc_o),
        .win_cross_page_o         (),
        .win_phys_page_o          (),
        .win_phys_page_hi_o       (),
        .win_phys_page_hi_valid_o (),
        .win_exec_perm_ok_o       (),
        .win_tail_fault_o         (vmf_win_tail_fault_o),
        .win_fault_o              (vmf_win_fault_o),
        .win_fault_cause_o        (vmf_win_fault_cause_o),
        .win_fault_vaddr_o        (vmf_win_fault_vaddr_o),
        .consume_valid_i          (vmf_consume_valid_i),
        .consume_len_i            (vmf_consume_len_i),
        .need_more_bytes_i        (vmf_need_more_bytes_i),
        .q_count_o                (),
        .inflight_cnt_o           (),
        .o_beat_accept_ctr_o      (),
        .o_flush_ctr_o            (),
        .o_fault_ctr_o            ()
    );

    mosaic_aux6_rename #(
        .PHYS_AUX_N     (16),
        .BR_CKPTS       (8),
        .PIPE_FREE_HEAD (1'b1)
    ) u_dut_aux6 (
        .clk_i               (clk_i),
        .rst_n_i             (rst_ni),
        .alloc_valid_i       (aux_alloc_valid_i),
        .alloc_wr_aux6_i     (aux_alloc_wr_i),
        .alloc_rd_aux6_i     (aux_alloc_rd_i),
        .alloc_ready_o       (aux_alloc_ready_o),
        .alloc_wr_valid_o    (aux_alloc_wr_valid_o),
        .alloc_wr_tag_o      (aux_alloc_wr_tag_o),
        .alloc_wr_old_tag_o  (),
        .alloc_rd_tag_o      (aux_alloc_rd_tag_o),
        .alloc_rd_ready_o    (),
        .alloc_rd_val_o      (),
        .wb_valid_i          (aux_wb_valid_i),
        .wb_tag_i            (aux_wb_tag_i),
        .wb_aux6_i           (aux_wb_val_i),
        .exec_rd0_val_o      (),
        .exec_rd0_ready_o    (),
        .exec_rd1_val_o      (),
        .exec_rd1_ready_o    (),
        .ckpt_save_i         (aux_ckpt_save_i),
        .ckpt_save_id_i      (aux_ckpt_save_id_i),
        .ckpt_restore_i      (aux_ckpt_restore_i),
        .ckpt_restore_id_i   (aux_ckpt_restore_id_i),
        .flush_i             (aux_flush_i),
        .ret_valid_i         (aux_ret_valid_i),
        .ret_wr_aux6_i       (aux_ret_wr_i),
        .ret_tag_i           (aux_ret_tag_i),
        .csr_saux6_rdata_o   (),
        .arch_aux6_o         (),
        .arch_tag_o          (),
        .spec_tag_o          (),
        .free_mask_o         (),
        .free_count_o        (aux_free_count_o),
        .ckpt_valid_o        (),
        .thread_spec_mask_o  ()
    );

    mosaic_aux6_rename #(
        .PHYS_AUX_N     (16),
        .BR_CKPTS       (8),
        .PIPE_FREE_HEAD (1'b0)
    ) u_ref_aux6 (
        .clk_i               (clk_i),
        .rst_n_i             (rst_ni),
        .alloc_valid_i       (aux_alloc_valid_i),
        .alloc_wr_aux6_i     (aux_alloc_wr_i),
        .alloc_rd_aux6_i     (aux_alloc_rd_i),
        .alloc_ready_o       (),
        .alloc_wr_valid_o    (),
        .alloc_wr_tag_o      (),
        .alloc_wr_old_tag_o  (),
        .alloc_rd_tag_o      (),
        .alloc_rd_ready_o    (),
        .alloc_rd_val_o      (),
        .wb_valid_i          (aux_wb_valid_i),
        .wb_tag_i            (aux_wb_tag_i),
        .wb_aux6_i           (aux_wb_val_i),
        .exec_rd0_val_o      (),
        .exec_rd0_ready_o    (),
        .exec_rd1_val_o      (),
        .exec_rd1_ready_o    (),
        .ckpt_save_i         (aux_ckpt_save_i),
        .ckpt_save_id_i      (aux_ckpt_save_id_i),
        .ckpt_restore_i      (aux_ckpt_restore_i),
        .ckpt_restore_id_i   (aux_ckpt_restore_id_i),
        .flush_i             (aux_flush_i),
        .ret_valid_i         (aux_ret_valid_i),
        .ret_wr_aux6_i       (aux_ret_wr_i),
        .ret_tag_i           (aux_ret_tag_i),
        .csr_saux6_rdata_o   (),
        .arch_aux6_o         (),
        .arch_tag_o          (),
        .spec_tag_o          (),
        .free_mask_o         (),
        .free_count_o        (aux_ref_free_count_o),
        .ckpt_valid_o        (),
        .thread_spec_mask_o  ()
    );

    logic         fe_std_en_c;
    assign fe_std_en_c = !fe_nano_sel_i;

    logic         soft_uoc_hit_w;
    logic [6:0]   soft_uoc_bytes_w;
    logic         soft_consumed_valid_w;
    logic [4:0]   soft_consumed_bytes_w;
    logic [3:0]   soft_emit_valid_w;
    logic [11:0]  soft_emit_class_w;
    logic [23:0]  soft_emit_rd_w;
    logic [23:0]  soft_emit_rs1_w;
    logic [23:0]  soft_emit_rs2_w;
    logic [23:0]  soft_emit_op_w;
    logic [255:0] soft_emit_imm_w;
    logic [255:0] soft_emit_pc_w;
    logic         soft_trap_valid_w;
    logic [7:0]   soft_trap_code_w;
    logic [63:0]  soft_trap_pc_w;
    logic         soft_xcmd_ok_w;
    logic         soft_xcmd_reject_w;
    logic [7:0]   soft_xcmd_fault_code_w;
    logic [2:0]   soft_pack_state_w;
    logic [31:0]  soft_pack_hash_w;

    mosaic_chimera_v25_fe #(
        .EMIT_W              (4),
        .VMID_W              (14),
        .SYNC_UOC_RD         (1'b1),
        .DUC_EN              (1'b0),
        .COLD_EMIT_W         (2),
        .COLD_MCP2_EN        (1'b1),
        .CAM_SEQ_SRAM        (1'b1),
        .CAM_ENTRIES         (32),
        .TPL_XOR_COMPACT     (1'b0),
        .UOC_ENTRIES         (512),
        .UOC_WAYS            (4),
        .USTATE_TAG_EN       (1'b1),
        .OMNI_EN             (1'b1),
        .USE_ICS55_HARD_SRAM (1'b1)
    ) u_fe_hard (
        .clk_i                   (clk_i),
        .rst_n_i                 (rst_ni),
        .mode_key_i              (fe_std_en_c ? fe_mode_key_i : 8'd0),
        .vmid_i                  (14'd1),
        .hw_caps_i               (32'h03FF_FFFF),
        .flush_i                 (fe_flush_i),
        .out_ready_i             (fe_out_ready_i),
        .vreg_base_pa_i          (fe_vreg_base_pa_i),
        .cfg_lock_i              (fe_cfg_lock_i),
        .uoc_auto_rf_sp0_only_i  (1'b1),
        .native_valid_i          (4'd0),
        .native_pc_i             (256'd0),
        .native_insn_i           (128'd0),
        .cfg_valid_i             (fe_std_en_c && fe_cfg_valid_i),
        .cfg_op_i                (fe_cfg_op_i),
        .cfg_idx_i               (fe_cfg_idx_i),
        .cfg_subword_i           (fe_cfg_subword_i),
        .cfg_data_i              (fe_cfg_data_i),
        .xcmd_valid_i            (fe_std_en_c && fe_xcmd_valid_i),
        .xcmd_ready_o            (fe_hard_xcmd_ready_o),
        .xcmd_op_i               (fe_xcmd_op_i),
        .xcmd_arg_i              (fe_xcmd_arg_i),
        .xcmd_reject_o           (fe_hard_xcmd_reject_o),
        .xcmd_fault_code_o       (fe_hard_xcmd_fault_code_o),
        .linmem_cfg_we_i         (1'b0),
        .linmem_cfg_en_i         (1'b0),
        .linmem_base_i           (64'd0),
        .linmem_limit_i          (64'd0),
        .fence_i_i               (fe_fence_i_i),
        .uoc_inv_all_i           (fe_uoc_inv_all_i),
        .coh_inv_valid_i         (1'b0),
        .coh_inv_addr_i          (64'd0),
        .ckpt_save_i             (fe_std_en_c && fe_ckpt_save_i),
        .ckpt_save_id_i          (fe_ckpt_save_id_i),
        .arch_commit_i           (fe_std_en_c && fe_arch_commit_i),
        .rollback_valid_i        (fe_std_en_c && fe_rollback_valid_i),
        .rollback_to_arch_i      (fe_rollback_to_arch_i),
        .rollback_ckpt_id_i      (fe_rollback_ckpt_id_i),
        .fetch_valid_i           (fe_std_en_c && fe_fetch_valid_i),
        .fetch_pc_i              (fe_fetch_pc_i),
        .fetch_bytes_i           (fe_fetch_bytes_i),
        .fetch_valid_bytes_i     (fe_fetch_valid_bytes_i),
        .fetch_asid_i            (fe_fetch_asid_i),
        .fetch_phys_page_i       (fe_fetch_phys_page_i),
        .fetch_code_gen_i        (16'd0),
        .fetch_exec_perm_ok_i    (fe_fetch_exec_perm_ok_i),
        .fetch_bundle_flush_i    (1'b0),
        .fetch_linmem_addr_i     (64'd0),
        .cstack_cmd_valid_i      (1'b0),
        .cstack_cmd_op_i         (3'd0),
        .cstack_cmd_depth_i      (5'd0),
        .cstack_cmd_cond_i       (1'b0),
        .cstack_cmd_taken_i      (1'b0),
        .cstack_cmd_arity_i      (2'd0),
        .cstack_cmd_cont_pc_i    (64'd0),
        .cstack_cmd_end_pc_i     (64'd0),
        .uoc_en_i                (fe_uoc_en_i),
        .uoc_lk_valid_i          (fe_std_en_c && fe_uoc_lk_valid_i),
        .uoc_lk_pc_i             (fe_uoc_lk_pc_i),
        .uoc_lk_sp_i             (5'd0),
        .uoc_rf_valid_i          (1'b0),
        .uoc_rf_pc_i             (64'd0),
        .uoc_rf_sp_entry_i       (5'd0),
        .uoc_rf_sp_exit_i        (5'd0),
        .uoc_rf_guest_bytes_i    (7'd0),
        .uoc_rf_guest_ops_i      (4'd0),
        .uoc_rf_tail_kind_i      (3'd0),
        .uoc_rf_branch_tgt_pc_i  (64'd0),
        .uoc_rf_uop_valid_i      (4'd0),
        .uoc_rf_uop_cls_i        (12'd0),
        .uoc_rf_uop_dom_i        (8'd0),
        .uoc_rf_uop_rd_i         (24'd0),
        .uoc_rf_uop_rs1_i        (24'd0),
        .uoc_rf_uop_rs2_i        (24'd0),
        .uoc_rf_uop_op_i         (24'd0),
        .uoc_rf_uop_msz_i        (12'd0),
        .uoc_rf_uop_aux_i        (12'd0),
        .uoc_rf_uop_use_imm_i    (4'd0),
        .uoc_rf_uop_is_linmem_i  (4'd0),
        .uoc_rf_uop_flag0_i      (4'd0),
        .uoc_rf_uop_flag1_i      (4'd0),
        .uoc_rf_uop_ztso_i       (4'd0),
        .uoc_rf_uop_wr_aux6_i    (4'd0),
        .uoc_rf_uop_rd_aux6_i    (4'd0),
        .uoc_rf_uop_ext_alu_i    (4'd0),
        .uoc_rf_uop_imm_i        (256'd0),
        .uoc_auto_rf_en_i        (fe_uoc_auto_rf_en_i),
        .guest_meta_pack_en_i    (1'b1),
        .call_push_i             (1'b0),
        .call_pop_i              (1'b0),
        .call_ret_pc_i           (64'd0),
        .call_caller_sp_i        (5'd0),
        .call_ret_pc_o           (),
        .call_caller_sp_o        (),
        .call_win_id_o           (),
        .call_depth_o            (),
        .frame_spill_req_o       (),
        .frame_fill_req_o        (),
        .uoc_hit_o               (fe_hard_uoc_hit_o),
        .uoc_guest_bytes_o       (fe_hard_uoc_bytes_o),
        .uoc_guest_ops_o         (),
        .uoc_sp_exit_o           (),
        .uoc_tail_kind_o         (),
        .uoc_fallthrough_pc_o    (),
        .uoc_branch_tgt_pc_o     (),
        .uoc_canon_rat_o         (),
        .uoc_trace_has_br0_o     (),
        .uoc_trace_br0_slot_o    (),
        .uoc_trace_br0_pred_taken_o (),
        .uoc_trace_br0_alt_pc_o  (),
        .uoc_trace_br0_alt_sp_o  (),
        .uoc_auto_rf_fired_o     (),
        .native_bypass_o         (),
        .native_ready_o          (),
        .native_uoc_hit_o        (),
        .native_uoc_miss_o       (),
        .native_out_valid_o      (),
        .native_out_pc_o         (),
        .native_out_insn_o       (),
        .fetch_ready_o           (),
        .fetch_consumed_valid_o  (fe_hard_consumed_valid_o),
        .fetch_consumed_bytes_o  (fe_hard_consumed_bytes_o),
        .fetch_consumed_ops_o    (),
        .emit_valid_o            (fe_hard_emit_valid_o),
        .emit_class_o            (fe_hard_emit_class_o),
        .emit_domain_o           (),
        .emit_rd_o               (fe_hard_emit_rd_o),
        .emit_rs1_o              (fe_hard_emit_rs1_o),
        .emit_rs2_o              (fe_hard_emit_rs2_o),
        .emit_rs3_o              (),
        .emit_imm_o              (fe_hard_emit_imm_o),
        .emit_pc_o               (fe_hard_emit_pc_o),
        .emit_op_o               (fe_hard_emit_op_o),
        .emit_mem_size_o         (),
        .emit_aux_ctrl_o         (),
        .emit_use_imm_o          (),
        .emit_is_amo_o           (),
        .emit_amo_aq_o           (),
        .emit_amo_rl_o           (),
        .emit_ztso_o            (),
        .emit_is_mmio_o          (),
        .emit_is_linmem_o        (),
        .emit_bounds_ok_o        (),
        .emit_is_ext_alu_o       (),
        .emit_wr_aux6_o          (),
        .emit_rd_aux6_o          (),
        .emit_op_flag0_o         (),
        .emit_op_flag1_o         (),
        .emit_macro_first_o      (fe_hard_emit_macro_first_o),
        .emit_macro_last_o       (fe_hard_emit_macro_last_o),
        .emit_store_auth_o       (),
        .cstack_br_valid_o       (),
        .cstack_br_target_o      (),
        .cstack_sp_o             (),
        .xcmd_ok_o               (fe_hard_xcmd_ok_o),
        .pack_state_o            (fe_hard_pack_state_o),
        .chimera_entered_o       (),
        .pack_hash_o             (fe_hard_pack_hash_o),
        .decode_epoch_o          (),
        .ztso_en_o               (),
        .chimera_ztso_req_o      (),
        .sys_intercept_hit_o     (),
        .emit_sys_intercept_o    (),
        .sys_intercept_op_o      (),
        .sys_intercept_pc_o      (),
        .stack_rat_en_o          (),
        .sp_depth_o              (),
        .f_emit_stack_rat_o      (),
        .macro_inflight_o        (),
        .trap_valid_o            (fe_hard_trap_valid_o),
        .oob_trap_o              (),
        .trap_code_o             (fe_hard_trap_code_o),
        .trap_pc_o               (fe_hard_trap_pc_o),
        .trap_tval_o             (),
        .o_duc_hit_ctr_o         (),
        .o_duc_miss_ctr_o        (),
        .o_guest_op_ctr_o        (),
        .o_emit_uop_ctr_o        (),
        .o_fold_ctr_o            (),
        .o_uc_hit_ctr_o          (fe_hard_uc_hit_ctr_o),
        .o_uc_miss_ctr_o         (),
        .o_uc_fill_ctr_o         (fe_hard_uc_fill_ctr_o),
        .need_more_bytes_o       (),
        .in_prog_valid_o         (),
        .in_prog_pc_o            (),
        .emit_drain_busy_o       ()
    );

    mosaic_chimera_v25_fe #(
        .EMIT_W              (4),
        .VMID_W              (14),
        .SYNC_UOC_RD         (1'b1),
        .DUC_EN              (1'b0),
        .COLD_EMIT_W         (2),
        .COLD_MCP2_EN        (1'b1),
        .CAM_SEQ_SRAM        (1'b1),
        .CAM_ENTRIES         (32),
        .TPL_XOR_COMPACT     (1'b0),
        .UOC_ENTRIES         (512),
        .UOC_WAYS            (4),
        .USTATE_TAG_EN       (1'b1),
        .OMNI_EN             (1'b1),
        .USE_ICS55_HARD_SRAM (1'b0)
    ) u_fe_soft (
        .clk_i                   (clk_i),
        .rst_n_i                 (rst_ni),
        .mode_key_i              (fe_std_en_c ? fe_mode_key_i : 8'd0),
        .vmid_i                  (14'd1),
        .hw_caps_i               (32'h03FF_FFFF),
        .flush_i                 (fe_flush_i),
        .out_ready_i             (fe_out_ready_i),
        .vreg_base_pa_i          (fe_vreg_base_pa_i),
        .cfg_lock_i              (fe_cfg_lock_i),
        .uoc_auto_rf_sp0_only_i  (1'b1),
        .native_valid_i          (4'd0),
        .native_pc_i             (256'd0),
        .native_insn_i           (128'd0),
        .cfg_valid_i             (fe_std_en_c && fe_cfg_valid_i),
        .cfg_op_i                (fe_cfg_op_i),
        .cfg_idx_i               (fe_cfg_idx_i),
        .cfg_subword_i           (fe_cfg_subword_i),
        .cfg_data_i              (fe_cfg_data_i),
        .xcmd_valid_i            (fe_std_en_c && fe_xcmd_valid_i),
        .xcmd_ready_o            (),
        .xcmd_op_i               (fe_xcmd_op_i),
        .xcmd_arg_i              (fe_xcmd_arg_i),
        .xcmd_reject_o           (soft_xcmd_reject_w),
        .xcmd_fault_code_o       (soft_xcmd_fault_code_w),
        .linmem_cfg_we_i         (1'b0),
        .linmem_cfg_en_i         (1'b0),
        .linmem_base_i           (64'd0),
        .linmem_limit_i          (64'd0),
        .fence_i_i               (fe_fence_i_i),
        .uoc_inv_all_i           (fe_uoc_inv_all_i),
        .coh_inv_valid_i         (1'b0),
        .coh_inv_addr_i          (64'd0),
        .ckpt_save_i             (fe_std_en_c && fe_ckpt_save_i),
        .ckpt_save_id_i          (fe_ckpt_save_id_i),
        .arch_commit_i           (fe_std_en_c && fe_arch_commit_i),
        .rollback_valid_i        (fe_std_en_c && fe_rollback_valid_i),
        .rollback_to_arch_i      (fe_rollback_to_arch_i),
        .rollback_ckpt_id_i      (fe_rollback_ckpt_id_i),
        .fetch_valid_i           (fe_std_en_c && fe_fetch_valid_i),
        .fetch_pc_i              (fe_fetch_pc_i),
        .fetch_bytes_i           (fe_fetch_bytes_i),
        .fetch_valid_bytes_i     (fe_fetch_valid_bytes_i),
        .fetch_asid_i            (fe_fetch_asid_i),
        .fetch_phys_page_i       (fe_fetch_phys_page_i),
        .fetch_code_gen_i        (16'd0),
        .fetch_exec_perm_ok_i    (fe_fetch_exec_perm_ok_i),
        .fetch_bundle_flush_i    (1'b0),
        .fetch_linmem_addr_i     (64'd0),
        .cstack_cmd_valid_i      (1'b0),
        .cstack_cmd_op_i         (3'd0),
        .cstack_cmd_depth_i      (5'd0),
        .cstack_cmd_cond_i       (1'b0),
        .cstack_cmd_taken_i      (1'b0),
        .cstack_cmd_arity_i      (2'd0),
        .cstack_cmd_cont_pc_i    (64'd0),
        .cstack_cmd_end_pc_i     (64'd0),
        .uoc_en_i                (fe_uoc_en_i),
        .uoc_lk_valid_i          (fe_std_en_c && fe_uoc_lk_valid_i),
        .uoc_lk_pc_i             (fe_uoc_lk_pc_i),
        .uoc_lk_sp_i             (5'd0),
        .uoc_rf_valid_i          (1'b0),
        .uoc_rf_pc_i             (64'd0),
        .uoc_rf_sp_entry_i       (5'd0),
        .uoc_rf_sp_exit_i        (5'd0),
        .uoc_rf_guest_bytes_i    (7'd0),
        .uoc_rf_guest_ops_i      (4'd0),
        .uoc_rf_tail_kind_i      (3'd0),
        .uoc_rf_branch_tgt_pc_i  (64'd0),
        .uoc_rf_uop_valid_i      (4'd0),
        .uoc_rf_uop_cls_i        (12'd0),
        .uoc_rf_uop_dom_i        (8'd0),
        .uoc_rf_uop_rd_i         (24'd0),
        .uoc_rf_uop_rs1_i        (24'd0),
        .uoc_rf_uop_rs2_i        (24'd0),
        .uoc_rf_uop_op_i         (24'd0),
        .uoc_rf_uop_msz_i        (12'd0),
        .uoc_rf_uop_aux_i        (12'd0),
        .uoc_rf_uop_use_imm_i    (4'd0),
        .uoc_rf_uop_is_linmem_i  (4'd0),
        .uoc_rf_uop_flag0_i      (4'd0),
        .uoc_rf_uop_flag1_i      (4'd0),
        .uoc_rf_uop_ztso_i       (4'd0),
        .uoc_rf_uop_wr_aux6_i    (4'd0),
        .uoc_rf_uop_rd_aux6_i    (4'd0),
        .uoc_rf_uop_ext_alu_i    (4'd0),
        .uoc_rf_uop_imm_i        (256'd0),
        .uoc_auto_rf_en_i        (fe_uoc_auto_rf_en_i),
        .guest_meta_pack_en_i    (1'b1),
        .call_push_i             (1'b0),
        .call_pop_i              (1'b0),
        .call_ret_pc_i           (64'd0),
        .call_caller_sp_i        (5'd0),
        .call_ret_pc_o           (),
        .call_caller_sp_o        (),
        .call_win_id_o           (),
        .call_depth_o            (),
        .frame_spill_req_o       (),
        .frame_fill_req_o        (),
        .uoc_hit_o               (soft_uoc_hit_w),
        .uoc_guest_bytes_o       (soft_uoc_bytes_w),
        .uoc_guest_ops_o         (),
        .uoc_sp_exit_o           (),
        .uoc_tail_kind_o         (),
        .uoc_fallthrough_pc_o    (),
        .uoc_branch_tgt_pc_o     (),
        .uoc_canon_rat_o         (),
        .uoc_trace_has_br0_o     (),
        .uoc_trace_br0_slot_o    (),
        .uoc_trace_br0_pred_taken_o (),
        .uoc_trace_br0_alt_pc_o  (),
        .uoc_trace_br0_alt_sp_o  (),
        .uoc_auto_rf_fired_o     (),
        .native_bypass_o         (),
        .native_ready_o          (),
        .native_uoc_hit_o        (),
        .native_uoc_miss_o       (),
        .native_out_valid_o      (),
        .native_out_pc_o         (),
        .native_out_insn_o       (),
        .fetch_ready_o           (),
        .fetch_consumed_valid_o  (soft_consumed_valid_w),
        .fetch_consumed_bytes_o  (soft_consumed_bytes_w),
        .fetch_consumed_ops_o    (),
        .emit_valid_o            (soft_emit_valid_w),
        .emit_class_o            (soft_emit_class_w),
        .emit_domain_o           (),
        .emit_rd_o               (soft_emit_rd_w),
        .emit_rs1_o              (soft_emit_rs1_w),
        .emit_rs2_o              (soft_emit_rs2_w),
        .emit_rs3_o              (),
        .emit_imm_o              (soft_emit_imm_w),
        .emit_pc_o               (soft_emit_pc_w),
        .emit_op_o               (soft_emit_op_w),
        .emit_mem_size_o         (),
        .emit_aux_ctrl_o         (),
        .emit_use_imm_o          (),
        .emit_is_amo_o           (),
        .emit_amo_aq_o           (),
        .emit_amo_rl_o           (),
        .emit_ztso_o            (),
        .emit_is_mmio_o          (),
        .emit_is_linmem_o        (),
        .emit_bounds_ok_o        (),
        .emit_is_ext_alu_o       (),
        .emit_wr_aux6_o          (),
        .emit_rd_aux6_o          (),
        .emit_op_flag0_o         (),
        .emit_op_flag1_o         (),
        .emit_macro_first_o      (),
        .emit_macro_last_o       (),
        .emit_store_auth_o       (),
        .cstack_br_valid_o       (),
        .cstack_br_target_o      (),
        .cstack_sp_o             (),
        .xcmd_ok_o               (soft_xcmd_ok_w),
        .pack_state_o            (soft_pack_state_w),
        .chimera_entered_o       (),
        .pack_hash_o             (soft_pack_hash_w),
        .decode_epoch_o          (),
        .ztso_en_o               (),
        .chimera_ztso_req_o      (),
        .sys_intercept_hit_o     (),
        .emit_sys_intercept_o    (),
        .sys_intercept_op_o      (),
        .sys_intercept_pc_o      (),
        .stack_rat_en_o          (),
        .sp_depth_o              (),
        .f_emit_stack_rat_o      (),
        .macro_inflight_o        (),
        .trap_valid_o            (soft_trap_valid_w),
        .oob_trap_o              (),
        .trap_code_o             (soft_trap_code_w),
        .trap_pc_o               (soft_trap_pc_w),
        .trap_tval_o             (),
        .o_duc_hit_ctr_o         (),
        .o_duc_miss_ctr_o        (),
        .o_guest_op_ctr_o        (),
        .o_emit_uop_ctr_o        (),
        .o_fold_ctr_o            (),
        .o_uc_hit_ctr_o          (),
        .o_uc_miss_ctr_o         (),
        .o_uc_fill_ctr_o         (),
        .need_more_bytes_o       (),
        .in_prog_valid_o         (),
        .in_prog_pc_o            (),
        .emit_drain_busy_o       ()
    );

    always_comb begin : comb_fe_lockstep_cmp
        fe_lockstep_mismatch_o = 1'b0;
        if (rst_ni && fe_std_en_c) begin
            if ((fe_hard_uoc_hit_o != soft_uoc_hit_w) ||
                (fe_hard_uoc_hit_o && (fe_hard_uoc_bytes_o != soft_uoc_bytes_w)) ||
                (fe_hard_consumed_valid_o != soft_consumed_valid_w) ||
                (fe_hard_consumed_valid_o && (fe_hard_consumed_bytes_o != soft_consumed_bytes_w)) ||
                (fe_hard_emit_valid_o != soft_emit_valid_w) ||
                (fe_hard_pack_state_o != soft_pack_state_w) ||
                (fe_hard_pack_hash_o  != soft_pack_hash_w)  ||
                (fe_hard_xcmd_ready_o &&
                 ((fe_hard_xcmd_ok_o != soft_xcmd_ok_w) ||
                  (fe_hard_xcmd_reject_o != soft_xcmd_reject_w) ||
                  (fe_hard_xcmd_reject_o && (fe_hard_xcmd_fault_code_o != soft_xcmd_fault_code_w)))) ||
                (fe_hard_trap_valid_o != soft_trap_valid_w) ||
                (fe_hard_trap_valid_o && ((fe_hard_trap_code_o != soft_trap_code_w) ||
                                          (fe_hard_trap_pc_o   != soft_trap_pc_w)))) begin
                fe_lockstep_mismatch_o = 1'b1;
            end
            for (int unsigned k = 0; k < 4; k = k + 1) begin
                if (fe_hard_emit_valid_o[k] && soft_emit_valid_w[k]) begin
                    if ((fe_hard_emit_class_o[k*3 +: 3]   != soft_emit_class_w[k*3 +: 3]) ||
                        (fe_hard_emit_rd_o[k*6 +: 6]      != soft_emit_rd_w[k*6 +: 6])    ||
                        (fe_hard_emit_rs1_o[k*6 +: 6]     != soft_emit_rs1_w[k*6 +: 6])   ||
                        (fe_hard_emit_rs2_o[k*6 +: 6]     != soft_emit_rs2_w[k*6 +: 6])   ||
                        (fe_hard_emit_op_o[k*6 +: 6]      != soft_emit_op_w[k*6 +: 6])    ||
                        (fe_hard_emit_imm_o[k*64 +: 64]   != soft_emit_imm_w[k*64 +: 64]) ||
                        (fe_hard_emit_pc_o[k*64 +: 64]    != soft_emit_pc_w[k*64 +: 64])) begin
                        fe_lockstep_mismatch_o = 1'b1;
                    end
                end
            end
        end
    end

    mosaic_chimera_v25_fe #(
        .EMIT_W              (4),
        .VMID_W              (14),
        .SYNC_UOC_RD         (1'b1),
        .USTATE_TAG_EN       (1'b1),
        .OMNI_EN             (1'b1),
        .CHIMERA_NANO_EN     (1'b1),
        .USE_ICS55_HARD_SRAM (1'b0)
    ) u_fe_nano (
        .clk_i                   (clk_i),
        .rst_n_i                 (rst_ni),
        .mode_key_i              (fe_nano_sel_i ? fe_mode_key_i : 8'd0),
        .vmid_i                  (14'd1),
        .hw_caps_i               (32'h03FF_FFFF),
        .flush_i                 (fe_flush_i),
        .out_ready_i             (fe_out_ready_i),
        .vreg_base_pa_i          (fe_vreg_base_pa_i),
        .cfg_lock_i              (fe_cfg_lock_i),
        .uoc_auto_rf_sp0_only_i  (1'b1),
        .native_valid_i          (4'd0),
        .native_pc_i             (256'd0),
        .native_insn_i           (128'd0),
        .cfg_valid_i             (fe_nano_sel_i && fe_cfg_valid_i),
        .cfg_op_i                (fe_cfg_op_i),
        .cfg_idx_i               (fe_cfg_idx_i),
        .cfg_subword_i           (fe_cfg_subword_i),
        .cfg_data_i              (fe_cfg_data_i),
        .xcmd_valid_i            (fe_nano_sel_i && fe_xcmd_valid_i),
        .xcmd_ready_o            (fe_nano_xcmd_ready_o),
        .xcmd_op_i               (fe_xcmd_op_i),
        .xcmd_arg_i              (fe_xcmd_arg_i),
        .xcmd_reject_o           (fe_nano_xcmd_reject_o),
        .xcmd_fault_code_o       (fe_nano_xcmd_fault_code_o),
        .linmem_cfg_we_i         (1'b0),
        .linmem_cfg_en_i         (1'b0),
        .linmem_base_i           (64'd0),
        .linmem_limit_i          (64'd0),
        .fence_i_i               (fe_fence_i_i),
        .uoc_inv_all_i           (fe_uoc_inv_all_i),
        .coh_inv_valid_i         (1'b0),
        .coh_inv_addr_i          (64'd0),
        .ckpt_save_i             (fe_nano_sel_i && fe_ckpt_save_i),
        .ckpt_save_id_i          (fe_ckpt_save_id_i),
        .arch_commit_i           (fe_nano_sel_i && fe_arch_commit_i),
        .rollback_valid_i        (fe_nano_sel_i && fe_rollback_valid_i),
        .rollback_to_arch_i      (fe_rollback_to_arch_i),
        .rollback_ckpt_id_i      (fe_rollback_ckpt_id_i),
        .fetch_valid_i           (fe_nano_sel_i && fe_fetch_valid_i),
        .fetch_pc_i              (fe_fetch_pc_i),
        .fetch_bytes_i           (fe_fetch_bytes_i),
        .fetch_valid_bytes_i     (fe_fetch_valid_bytes_i),
        .fetch_asid_i            (fe_fetch_asid_i),
        .fetch_phys_page_i       (fe_fetch_phys_page_i),
        .fetch_code_gen_i        (16'd0),
        .fetch_exec_perm_ok_i    (fe_fetch_exec_perm_ok_i),
        .fetch_bundle_flush_i    (1'b0),
        .fetch_linmem_addr_i     (64'd0),
        .cstack_cmd_valid_i      (1'b0),
        .cstack_cmd_op_i         (3'd0),
        .cstack_cmd_depth_i      (5'd0),
        .cstack_cmd_cond_i       (1'b0),
        .cstack_cmd_taken_i      (1'b0),
        .cstack_cmd_arity_i      (2'd0),
        .cstack_cmd_cont_pc_i    (64'd0),
        .cstack_cmd_end_pc_i     (64'd0),
        .uoc_en_i                (fe_uoc_en_i),
        .uoc_lk_valid_i          (fe_nano_sel_i && fe_uoc_lk_valid_i),
        .uoc_lk_pc_i             (fe_uoc_lk_pc_i),
        .uoc_lk_sp_i             (5'd0),
        .uoc_rf_valid_i          (1'b0),
        .uoc_rf_pc_i             (64'd0),
        .uoc_rf_sp_entry_i       (5'd0),
        .uoc_rf_sp_exit_i        (5'd0),
        .uoc_rf_guest_bytes_i    (7'd0),
        .uoc_rf_guest_ops_i      (4'd0),
        .uoc_rf_tail_kind_i      (3'd0),
        .uoc_rf_branch_tgt_pc_i  (64'd0),
        .uoc_rf_uop_valid_i      (4'd0),
        .uoc_rf_uop_cls_i        (12'd0),
        .uoc_rf_uop_dom_i        (8'd0),
        .uoc_rf_uop_rd_i         (24'd0),
        .uoc_rf_uop_rs1_i        (24'd0),
        .uoc_rf_uop_rs2_i        (24'd0),
        .uoc_rf_uop_op_i         (24'd0),
        .uoc_rf_uop_msz_i        (12'd0),
        .uoc_rf_uop_aux_i        (12'd0),
        .uoc_rf_uop_use_imm_i    (4'd0),
        .uoc_rf_uop_is_linmem_i  (4'd0),
        .uoc_rf_uop_flag0_i      (4'd0),
        .uoc_rf_uop_flag1_i      (4'd0),
        .uoc_rf_uop_ztso_i       (4'd0),
        .uoc_rf_uop_wr_aux6_i    (4'd0),
        .uoc_rf_uop_rd_aux6_i    (4'd0),
        .uoc_rf_uop_ext_alu_i    (4'd0),
        .uoc_rf_uop_imm_i        (256'd0),
        .uoc_auto_rf_en_i        (fe_uoc_auto_rf_en_i),
        .guest_meta_pack_en_i    (1'b1),
        .call_push_i             (1'b0),
        .call_pop_i              (1'b0),
        .call_ret_pc_i           (64'd0),
        .call_caller_sp_i        (5'd0),
        .call_ret_pc_o           (),
        .call_caller_sp_o        (),
        .call_win_id_o           (),
        .call_depth_o            (),
        .frame_spill_req_o       (),
        .frame_fill_req_o        (),
        .uoc_hit_o               (fe_nano_uoc_hit_o),
        .uoc_guest_bytes_o       (fe_nano_uoc_bytes_o),
        .uoc_guest_ops_o         (),
        .uoc_sp_exit_o           (),
        .uoc_tail_kind_o         (),
        .uoc_fallthrough_pc_o    (),
        .uoc_branch_tgt_pc_o     (),
        .uoc_canon_rat_o         (),
        .uoc_trace_has_br0_o     (),
        .uoc_trace_br0_slot_o    (),
        .uoc_trace_br0_pred_taken_o (),
        .uoc_trace_br0_alt_pc_o  (),
        .uoc_trace_br0_alt_sp_o  (),
        .uoc_auto_rf_fired_o     (),
        .native_bypass_o         (),
        .native_ready_o          (),
        .native_uoc_hit_o        (),
        .native_uoc_miss_o       (),
        .native_out_valid_o      (),
        .native_out_pc_o         (),
        .native_out_insn_o       (),
        .fetch_ready_o           (),
        .fetch_consumed_valid_o  (fe_nano_consumed_valid_o),
        .fetch_consumed_bytes_o  (fe_nano_consumed_bytes_o),
        .fetch_consumed_ops_o    (),
        .emit_valid_o            (fe_nano_emit_valid_o),
        .emit_class_o            (),
        .emit_domain_o           (),
        .emit_rd_o               (fe_nano_emit_rd_o),
        .emit_rs1_o              (),
        .emit_rs2_o              (),
        .emit_rs3_o              (),
        .emit_imm_o              (fe_nano_emit_imm_o),
        .emit_pc_o               (),
        .emit_op_o               (fe_nano_emit_op_o),
        .emit_mem_size_o         (),
        .emit_aux_ctrl_o         (),
        .emit_use_imm_o          (),
        .emit_is_amo_o           (),
        .emit_amo_aq_o           (),
        .emit_amo_rl_o           (),
        .emit_ztso_o            (),
        .emit_is_mmio_o          (),
        .emit_is_linmem_o        (),
        .emit_bounds_ok_o        (),
        .emit_is_ext_alu_o       (),
        .emit_wr_aux6_o          (),
        .emit_rd_aux6_o          (),
        .emit_op_flag0_o         (),
        .emit_op_flag1_o         (),
        .emit_macro_first_o      (),
        .emit_macro_last_o       (),
        .emit_store_auth_o       (),
        .cstack_br_valid_o       (),
        .cstack_br_target_o      (),
        .cstack_sp_o             (),
        .xcmd_ok_o               (fe_nano_xcmd_ok_o),
        .pack_state_o            (fe_nano_pack_state_o),
        .chimera_entered_o       (),
        .pack_hash_o             (fe_nano_pack_hash_o),
        .decode_epoch_o          (),
        .ztso_en_o               (),
        .chimera_ztso_req_o      (),
        .sys_intercept_hit_o     (),
        .emit_sys_intercept_o    (),
        .sys_intercept_op_o      (),
        .sys_intercept_pc_o      (),
        .stack_rat_en_o          (),
        .sp_depth_o              (),
        .f_emit_stack_rat_o      (),
        .macro_inflight_o        (),
        .trap_valid_o            (),
        .oob_trap_o              (),
        .trap_code_o             (),
        .trap_pc_o               (),
        .trap_tval_o             (),
        .o_duc_hit_ctr_o         (),
        .o_duc_miss_ctr_o        (),
        .o_guest_op_ctr_o        (),
        .o_emit_uop_ctr_o        (),
        .o_fold_ctr_o            (),
        .o_uc_hit_ctr_o          (fe_nano_uc_hit_ctr_o),
        .o_uc_miss_ctr_o         (),
        .o_uc_fill_ctr_o         (fe_nano_uc_fill_ctr_o),
        .need_more_bytes_o       (),
        .in_prog_valid_o         (),
        .in_prog_pc_o            (),
        .emit_drain_busy_o       ()
    );
    /* verilator lint_on PINCONNECTEMPTY */

endmodule
`endif // MOSAIC_W25_OMNI_UNIT_TB

`default_nettype wire

`endif // W4_CHIMERA_SRAM_ICS55_SV_
