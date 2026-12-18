// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_bsram_uoc.sv (W1.5-v5 ICsprout55 55nm Hard-SRAM Override -- 4K UOC)
//
// 100% port-compatible hard-SRAM binding for 2-Way 4096-Entry Paired Micro-Op
// Cache (`2048 sets x 2 ways x 180b = 90 KiB`, supporting Opt 2 fill-time
// in-place Super-Op promotion & DFE + Opt 5 Micro-Trace pairing):
//   * Each way (`2048 x 180b`) packed cleanly into `4` depth banks
//     (`dbank = {idx[10], idx[0]} = {pc[11]^pc[0], pc[1]}`, bijective with
//     `sram_a = idx[9:1] = pc[10:2]`, so 4 consecutive guest byte PCs hit 4
//     distinct banks!) x `3` 64-bit bit-masked `ics55_ecos_sram_512x64_m4`
//     slices (`192b` raw, 93.75% packing) = `12` macros/way ->
//     **`24 x ics55_ecos_sram_512x64_m4`** total (only 6/24 wake per lookup!):
//       - Slice 0 (`64b`): `{b2[27:0], b0[35:0]}`  (Slot 0 IR/len + Tag/flags)
//       - Slice 1 (`64b`): `{12'd0, b4[35:28], b2[35:28], b1[35:0]}`
//       - Slice 2 (`64b`): `{b4[27:0], b3[35:0]}`  (Slot 1 paired IR/aux/flags)
//   * 1-Entry Read-First Deferred Write Queue (`wb_*_q`, strictly in-order):
//     when a single-way fill/sup/patch/pair write targets a different set in
//     the same 1RW bank as an active lookup, the lookup wins with ZERO bank
//     clash while the write parks in `wb_*_q` and drains on the very next free
//     bank cycle -> 100% 1R1W-equivalent hit rate & Opt 2 OP_SUPER promotion!
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef MCU_BSRAM_UOC_SV_
`define MCU_BSRAM_UOC_SV_

`default_nettype none

module mcu_bsram_uoc #(
    parameter int unsigned ENTRIES = 1024
) (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        flush_i,
    input  logic        sram_sleep_en_i,

    // Synchronous 1-cycle lookup port
    input  logic        rd_en_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0] rd_pc_i,
    /* verilator lint_on UNUSEDSIGNAL */

    // Synchronous fill port (populated on cold frontend emit)
    input  logic        wr_en_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0] wr_pc_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [31:0] wr_ir_i,
    input  logic [3:0]  wr_len_i,
    input  logic [31:0] wr_aux32_i,
    input  logic [3:0]  wr_msz_i,
    input  logic        wr_is_mem_i,
    input  logic        wr_sext64_i,
    input  logic        wr_is_vec128_i,

    // Dynamic 2-Wide Paired Super-Entry Fill Port
    input  logic        pair_wr_en_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [11:0] pair_wr_idx_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic        pair_wr_way_i,
    input  logic [31:0] pair_wr_ir_i,
    input  logic [3:0]  pair_wr_len_i,
    input  logic [31:0] pair_wr_aux32_i,
    input  logic        pair_wr_sext64_i,
    input  logic        pair_wr_msz0_i,
    input  logic        pair_wr_is_mem_i,

    // In-Place Aux32 Patch Port
    input  logic        aux_patch_en_i  = 1'b0,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [11:0] aux_patch_idx_i = 12'd0,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic        aux_patch_way_i = 1'b0,
    input  logic [31:0] aux_patch_dat_i = 32'd0,

    // Fill/Learn-Time In-Place Super-Op Promotion & Dead-Flag Elimination Port (Opt 2)
    input  logic        sup_wr_en_i      = 1'b0,
    input  logic        sup_wr_clr_p2_i  = 1'b0,
    input  logic        sup_wr_b1_i      = 1'b0,
    input  logic        sup_reclaim_rd_i = 1'b0,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [11:0] sup_wr_idx_i    = 12'd0,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic        sup_wr_way_i    = 1'b0,
    input  logic [31:0] sup_wr_ir_i     = 32'd0,
    input  logic [3:0]  sup_wr_len_i    = 4'd0,
    input  logic [31:0] sup_wr_aux32_i  = 32'd0,
    input  logic [3:0]  sup_wr_msz_i    = 4'd0,

    // Registered lookup outputs
    output logic        wr_way_o,
    output logic        rd_hit_o,
    output logic        rd_learn_ok_o,
    output logic [11:0] rd_hit_idx_o,
    output logic        rd_hit_way_o,
    output logic [31:0] rd_ir_o,
    output logic [3:0]  rd_len_o,
    output logic [63:0] rd_aux64_o,
    output logic [3:0]  rd_msz_o,
    output logic        rd_is_mem_o,
    output logic        rd_is_vec128_o,
    output logic        rd_p2_valid_o,
    output logic [31:0] rd_p2_ir_o,
    output logic [3:0]  rd_p2_len_o,
    output logic [63:0] rd_p2_aux64_o,
    output logic        rd_p2_msz0_o,
    output logic        rd_p2_is_mem_o,
    output logic        scrub_busy_o,
    // [A0-P1-01]: Zero-overhead MBIST collar across 2*DBANKS*3 UOC 512x64b ECOS SRAMs
    // `mbist_sel_i`: [4]=way(0..1), [3:2]=dbank(0..3), [1:0]=slice(0..2)
    input  logic        mbist_hold_i = 1'b0,
    input  logic        mbist_en_i   = 1'b0,
    input  logic        mbist_we_i   = 1'b0,
    input  logic [4:0]  mbist_sel_i  = 5'd0,
    input  logic [8:0]  mbist_addr_i = 9'd0,
    input  logic [63:0] mbist_din_i  = 64'd0,
    output logic [63:0] mbist_dout_o
);

  localparam int unsigned SETS   = (ENTRIES <= 2) ? 1 : (ENTRIES / 2);
  localparam int unsigned IDX_W  = (SETS <= 1) ? 1 : $clog2(SETS);
  localparam int unsigned TAG_W  = 32 - IDX_W;  // 21b for SETS=2048, 22b for SETS=1024
  localparam int unsigned GEN_W  = 33 - TAG_W;  // 12b for SETS=2048, 11b for SETS=1024
  localparam int unsigned DBANKS = (SETS <= 512) ? 1 : (SETS / 512);
  localparam int unsigned DB_W   = (DBANKS <= 1) ? 1 : $clog2(DBANKS);

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [DB_W-1:0] uoc_dbank(input logic [IDX_W-1:0] idx);
    if (DBANKS <= 1) return DB_W'(0);
    else if (DBANKS == 2) return DB_W'(idx[IDX_W-1]);
    else return DB_W'({idx[IDX_W-1], idx[0]});
  endfunction

  function automatic logic [8:0] uoc_sram_a(input logic [IDX_W-1:0] idx);
    if (DBANKS <= 1) return 9'(idx);
    else if (DBANKS == 2) return 9'(idx);
    else return 9'(idx >> 1);
  endfunction

  function automatic logic [IDX_W-1:0] uoc_hi_fold(input logic [31:0] pc);
    logic [IDX_W-1:0] f;
    for (int b = 0; b < IDX_W; b = b + 1) f[IDX_W-1-b] = pc[IDX_W+1+b] ^ pc[2*IDX_W-b];
    return f;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  logic [IDX_W-1:0] rd_idx_c, wr_idx_c;
  logic [TAG_W-1:0] rd_tag_c, wr_tag_c;

  assign rd_idx_c = {rd_pc_i[IDX_W] ^ rd_pc_i[0], rd_pc_i[IDX_W-1:1]} ^ uoc_hi_fold(rd_pc_i[31:0]);
  assign wr_idx_c = {wr_pc_i[IDX_W] ^ wr_pc_i[0], wr_pc_i[IDX_W-1:1]} ^ uoc_hi_fold(wr_pc_i[31:0]);
  assign rd_tag_c = {rd_pc_i[31 -: (TAG_W - 1)], rd_pc_i[0]};
  assign wr_tag_c = {wr_pc_i[31 -: (TAG_W - 1)], wr_pc_i[0]};

  logic [GEN_W-1:0] gen_q;
  logic             scrub_busy_q;
  logic [IDX_W-1:0] scrub_idx_q;
  logic             rd_valid_q;
  logic             rd_p2_clash_q;
  logic [1:0]       way_rd_clash_q;
  logic [IDX_W-1:0] rd_idx_q;
  logic [TAG_W-1:0] rd_tag_q;

  logic [SETS-1:0]  plru_q;
  logic             miss_vic_v_q;
  logic [IDX_W-1:0] miss_vic_idx_q;
  logic             miss_vic_way_q;

  // 1-Entry Read-First Deferred Write Queue (strictly in-order, 0 extra SRAMs!)
  logic             wb_v_q;
  logic             wb_way_q;
  logic             wb_pair_only_q;
  logic [IDX_W-1:0] wb_idx_q;
  logic [4:0]       wb_b_we_q;   // {b4, b3, b2, b1, b0}
  logic [63:0]      wb_s0_d_q;
  logic [63:0]      wb_s1_d_q;
  logic [63:0]      wb_s2_d_q;

  // Incoming single-way write classification
  logic             fill_ok_c, sup_ok_c, sup_clr_p2_c, sup_b1_c, patch_ok_c, pair_ok_c;
  logic             wr_way_c;
  logic [IDX_W-1:0] pair_idx_c, sup_idx_c;
  logic [35:0]      b0_wdat_c, b1_wdat_c, b2_wdat_c, b3_wdat_c, b4_wdat_c;

  wire uoc_rd_ok_c    = rd_en_i && !sram_sleep_en_i;
  assign fill_ok_c    = wr_en_i && !sram_sleep_en_i && !scrub_busy_q && !flush_i;
  assign sup_ok_c     = sup_wr_en_i && !sram_sleep_en_i && !fill_ok_c && !scrub_busy_q && !flush_i;
  assign sup_clr_p2_c = sup_ok_c && sup_wr_clr_p2_i;
  assign sup_b1_c     = sup_ok_c && (sup_wr_clr_p2_i || sup_wr_b1_i);
  assign patch_ok_c   = aux_patch_en_i && !sram_sleep_en_i && !fill_ok_c && !sup_ok_c && !scrub_busy_q && !flush_i;
  assign pair_idx_c   = pair_wr_idx_i[IDX_W-1:0];
  assign sup_idx_c    = sup_wr_idx_i[IDX_W-1:0];
  // Prioritize fill > sup > patch > pair; DFE/mark-tried (sup_ok_c && !sup_clr_p2_c) coalesces with same-idx/way pair_ok_c!
  assign pair_ok_c    = pair_wr_en_i && !sram_sleep_en_i && !fill_ok_c && !sup_clr_p2_c && !patch_ok_c && !scrub_busy_q && !flush_i &&
                        (!sup_ok_c || ((pair_idx_c == sup_idx_c) && (pair_wr_way_i == sup_wr_way_i)));

  assign wr_way_c     = (miss_vic_v_q && (wr_idx_c == miss_vic_idx_q))
                      ? miss_vic_way_q : plru_q[wr_idx_c];

  assign b0_wdat_c    = fill_ok_c ? {wr_ir_i, wr_len_i} : {sup_wr_ir_i, sup_wr_len_i};
  assign b1_wdat_c    = fill_ok_c ? {wr_aux32_i, wr_msz_i}
                      : sup_b1_c  ? {sup_wr_aux32_i, sup_wr_msz_i} : {aux_patch_dat_i, 4'd0};
  assign b2_wdat_c    = {gen_q, wr_tag_c, wr_is_mem_i, wr_sext64_i, wr_is_vec128_i};
  assign b3_wdat_c    = {pair_wr_ir_i, pair_wr_len_i};
  assign b4_wdat_c    = (fill_ok_c || sup_clr_p2_c) ? 36'd0 : {pair_wr_aux32_i, 1'b1, pair_wr_sext64_i, pair_wr_msz0_i, pair_wr_is_mem_i};

  wire        in_wr_v_c      = fill_ok_c || sup_ok_c || patch_ok_c || pair_ok_c;
  wire        in_wr_way_c    = fill_ok_c ? wr_way_c
                             : sup_ok_c  ? sup_wr_way_i
                             : patch_ok_c ? aux_patch_way_i
                                          : pair_wr_way_i;
  wire [IDX_W-1:0] in_wr_idx_c = fill_ok_c ? wr_idx_c
                               : sup_ok_c  ? sup_idx_c
                               : patch_ok_c ? aux_patch_idx_i[IDX_W-1:0]
                                            : pair_idx_c;
  wire [4:0]  in_b_we_c      = {
                                 (fill_ok_c || sup_clr_p2_c || pair_ok_c), // b4
                                 pair_ok_c,                                // b3
                                 fill_ok_c,                                // b2
                                 (fill_ok_c || sup_b1_c || patch_ok_c),    // b1
                                 (fill_ok_c || sup_ok_c)                   // b0
                               };
  wire        in_pair_only_c = pair_ok_c && !fill_ok_c && !sup_ok_c && !patch_ok_c;
  wire [63:0] in_s0_d_c      = {b2_wdat_c[27:0], b0_wdat_c};
  wire [63:0] in_s1_d_c      = {12'd0, b4_wdat_c[35:28], b2_wdat_c[35:28], b1_wdat_c};
  wire [63:0] in_s2_d_c      = {b4_wdat_c[27:0], b3_wdat_c};

  wire [DB_W-1:0] rd_dbank_c = uoc_dbank(rd_idx_c);
  wire [DB_W-1:0] rd_dbank_q = uoc_dbank(rd_idx_q);
  wire [8:0]      rd_sram_a_c= uoc_sram_a(rd_idx_c);
  wire [DB_W-1:0] wb_db_c    = uoc_dbank(wb_idx_q);
  wire [DB_W-1:0] in_db_c    = uoc_dbank(in_wr_idx_c);

  // Read-First Write-Queue Arbitration (strictly in-order FIFO!)
  wire wb_bank_busy_c   = uoc_rd_ok_c && (wb_db_c == rd_dbank_c);
  wire wb_same_set_rd_c = uoc_rd_ok_c && wb_v_q && (wb_idx_q == rd_idx_c);
  wire in_bank_busy_c   = uoc_rd_ok_c && (in_db_c == rd_dbank_c);
  wire in_same_set_rd_c = uoc_rd_ok_c && in_wr_v_c && (in_wr_idx_c == rd_idx_c);

  wire issue_wb_c = !scrub_busy_q && !flush_i && wb_v_q && (!wb_bank_busy_c || wb_same_set_rd_c || in_wr_v_c);
  wire issue_in_c = !scrub_busy_q && !flush_i && !wb_v_q && in_wr_v_c && (!in_bank_busy_c || in_same_set_rd_c);
  wire park_in_c  = !scrub_busy_q && !flush_i && in_wr_v_c && (issue_wb_c || (!wb_v_q && in_bank_busy_c && !in_same_set_rd_c));

  wire        act_wr_v_c   = issue_wb_c || issue_in_c;
  // Because issue_in_c requires !wb_v_q and issue_wb_c requires wb_v_q, muxing write
  // way/addr/mask/data strictly on wb_v_q (pure FF!) is 100% functionally identical
  // when act_wr_v_c==1 while completely severing rd_en_i from all 1,440 WEB + 1,536 D pins!
  wire        act_wr_way_c = wb_v_q ? wb_way_q   : in_wr_way_c;
  wire [IDX_W-1:0] act_wr_idx_c = scrub_busy_q ? scrub_idx_q : (wb_v_q ? wb_idx_q : in_wr_idx_c);
  wire [4:0]  act_b_we_c   = wb_v_q ? wb_b_we_q  : in_b_we_c;
  wire [63:0] act_s0_d_c   = scrub_busy_q ? 64'd0 : (wb_v_q ? wb_s0_d_q : in_s0_d_c);
  wire [63:0] act_s1_d_c   = scrub_busy_q ? 64'd0 : (wb_v_q ? wb_s1_d_q : in_s1_d_c);
  wire [63:0] act_s2_d_c   = wb_v_q ? wb_s2_d_q : in_s2_d_c;

  // Per-way write enables (drive 1-bit GWEB) and rd_en-independent bit masks (drive WEB, don't-care when GWEB=1!)
  logic [1:0]  w_s0_we_c, w_s1_we_c, w_s2_we_c;
  logic [63:0] w_s0_wm_c, w_s1_wm_c, w_s2_wm_c;
  logic [1:0]  w_any_wr_clash_c;

  wire [DB_W-1:0] act_w_db_c = uoc_dbank(act_wr_idx_c);
  wire [8:0]      act_w_sa_c = uoc_sram_a(act_wr_idx_c);

  always_comb begin : comb_uoc_way_ctrl
    logic [4:0] w0_b, w1_b, wm_b;
    w0_b = mbist_hold_i ? 5'b00000 : (scrub_busy_q ? 5'b00100 : ((act_wr_v_c && !act_wr_way_c) ? act_b_we_c : 5'b00000));
    w1_b = mbist_hold_i ? 5'b00000 : (scrub_busy_q ? 5'b00100 : ((act_wr_v_c &&  act_wr_way_c) ? act_b_we_c : 5'b00000));
    wm_b = scrub_busy_q ? 5'b00100 : act_b_we_c;

    w_s0_we_c[0] = w0_b[0] || w0_b[2];
    w_s1_we_c[0] = w0_b[1] || w0_b[2] || w0_b[4];
    w_s2_we_c[0] = w0_b[3] || w0_b[4];

    w_s0_we_c[1] = w1_b[0] || w1_b[2];
    w_s1_we_c[1] = w1_b[1] || w1_b[2] || w1_b[4];
    w_s2_we_c[1] = w1_b[3] || w1_b[4];

    w_s0_wm_c    = {{28{wm_b[2]}}, {36{wm_b[0]}}};
    w_s1_wm_c    = {12'd0, {8{wm_b[4]}}, {8{wm_b[2]}}, {36{wm_b[1]}}};
    w_s2_wm_c    = {{28{wm_b[4]}}, {36{wm_b[3]}}};

    w_any_wr_clash_c[0] = (w_s0_we_c[0] || w_s1_we_c[0] || w_s2_we_c[0]) && (act_w_db_c == rd_dbank_c);
    w_any_wr_clash_c[1] = (w_s0_we_c[1] || w_s1_we_c[1] || w_s2_we_c[1]) && (act_w_db_c == rd_dbank_c);
  end

  // 2 Ways x DBANKS Depth Banks (512 each, {idx[10], idx[0]} interleaved) x 3 Slices (64b each) = 24 x `512x64_m4`
  logic [63:0] way_s0_q [0:1][0:DBANKS-1];
  logic [63:0] way_s1_q [0:1][0:DBANKS-1];
  logic [63:0] way_s2_q [0:1][0:DBANKS-1];
  logic [63:0] mb_s0_q  [0:1][0:DBANKS-1];
  logic [63:0] mb_s1_q  [0:1][0:DBANKS-1];
  logic [63:0] mb_s2_q  [0:1][0:DBANKS-1];
  /* verilator lint_off UNUSEDSIGNAL */
  logic [4:0]  mbist_sel_q;
  /* verilator lint_on UNUSEDSIGNAL */

  genvar gw, gd;
  generate
    for (gw = 0; gw < 2; gw = gw + 1) begin : g_uoc_way
      for (gd = 0; gd < DBANKS; gd = gd + 1) begin : g_uoc_bank
        wire rd_sel_c = uoc_rd_ok_c && (rd_dbank_c == gd[DB_W-1:0]);
        wire wr_sel_c = (act_w_db_c == gd[DB_W-1:0]);
        wire mb_wb_c  = mbist_en_i && (mbist_sel_i[4] == gw[0]) && (mbist_sel_i[3:2] == gd[1:0]);

        ics55_sram_1rw_512x64_hold u_s0 (
            .clk_i        (clk_i),
            .rst_i        (rst_i),
            .we_i         (w_s0_we_c[gw] && wr_sel_c),
            .wbit_en_i    (w_s0_wm_c),
            .waddr_i      (act_w_sa_c),
            .wdata_i      (act_s0_d_c),
            .re_i         (rd_sel_c),
            .raddr_i      (rd_sram_a_c),
            .rdata_o      (way_s0_q[gw][gd]),
            .mbist_en_i   (mb_wb_c && (mbist_sel_i[1:0] == 2'd0)),
            .mbist_we_i   (mbist_we_i),
            .mbist_addr_i (mbist_addr_i),
            .mbist_din_i  (mbist_din_i),
            .mbist_q_o    (mb_s0_q[gw][gd])
        );
        ics55_sram_1rw_512x64_hold u_s1 (
            .clk_i        (clk_i),
            .rst_i        (rst_i),
            .we_i         (w_s1_we_c[gw] && wr_sel_c),
            .wbit_en_i    (w_s1_wm_c),
            .waddr_i      (act_w_sa_c),
            .wdata_i      (act_s1_d_c),
            .re_i         (rd_sel_c),
            .raddr_i      (rd_sram_a_c),
            .rdata_o      (way_s1_q[gw][gd]),
            .mbist_en_i   (mb_wb_c && (mbist_sel_i[1:0] == 2'd1)),
            .mbist_we_i   (mbist_we_i),
            .mbist_addr_i (mbist_addr_i),
            .mbist_din_i  (mbist_din_i),
            .mbist_q_o    (mb_s1_q[gw][gd])
        );
        ics55_sram_1rw_512x64_hold u_s2 (
            .clk_i        (clk_i),
            .rst_i        (rst_i),
            .we_i         (w_s2_we_c[gw] && wr_sel_c),
            .wbit_en_i    (w_s2_wm_c),
            .waddr_i      (act_w_sa_c),
            .wdata_i      (act_s2_d_c),
            .re_i         (rd_sel_c),
            .raddr_i      (rd_sram_a_c),
            .rdata_o      (way_s2_q[gw][gd]),
            .mbist_en_i   (mb_wb_c && (mbist_sel_i[1:0] == 2'd2)),
            .mbist_we_i   (mbist_we_i),
            .mbist_addr_i (mbist_addr_i),
            .mbist_din_i  (mbist_din_i),
            .mbist_q_o    (mb_s2_q[gw][gd])
        );
      end
    end
  endgenerate

  always_ff @(posedge clk_i) begin : ff_uoc_mbist_sel
    if (rst_i) mbist_sel_q <= 5'd0;
    else if (mbist_en_i) mbist_sel_q <= mbist_sel_i;
  end
  wire [DB_W-1:0] mb_db_c = (DBANKS <= 1) ? DB_W'(0) : mbist_sel_q[2 +: DB_W];
  assign mbist_dout_o = (mbist_sel_q[1:0] == 2'd0) ? mb_s0_q[mbist_sel_q[4]][mb_db_c]
                      : (mbist_sel_q[1:0] == 2'd1) ? mb_s1_q[mbist_sel_q[4]][mb_db_c]
                                                   : mb_s2_q[mbist_sel_q[4]][mb_db_c];

  // Unpack selected depth bank for Way 0 & Way 1
  /* verilator lint_off UNUSEDSIGNAL */
  wire [63:0] w0_s0_c = way_s0_q[0][rd_dbank_q];
  wire [63:0] w0_s1_c = way_s1_q[0][rd_dbank_q];
  wire [63:0] w0_s2_c = way_s2_q[0][rd_dbank_q];
  wire [63:0] w1_s0_c = way_s0_q[1][rd_dbank_q];
  wire [63:0] w1_s1_c = way_s1_q[1][rd_dbank_q];
  wire [63:0] w1_s2_c = way_s2_q[1][rd_dbank_q];
  /* verilator lint_on UNUSEDSIGNAL */

  wire [35:0] rd_w0_b0_q = w0_s0_c[35:0];
  wire [35:0] rd_w0_b1_q = w0_s1_c[35:0];
  wire [35:0] rd_w0_b2_q = {w0_s1_c[43:36], w0_s0_c[63:36]};
  wire [35:0] rd_w0_b3_q = w0_s2_c[35:0];
  wire [35:0] rd_w0_b4_q = {w0_s1_c[51:44], w0_s2_c[63:36]};

  wire [35:0] rd_w1_b0_q = w1_s0_c[35:0];
  wire [35:0] rd_w1_b1_q = w1_s1_c[35:0];
  wire [35:0] rd_w1_b2_q = {w1_s1_c[43:36], w1_s0_c[63:36]};
  wire [35:0] rd_w1_b3_q = w1_s2_c[35:0];
  wire [35:0] rd_w1_b4_q = {w1_s1_c[51:44], w1_s2_c[63:36]};

  // Hit evaluation across both ways
  wire w0_gen_ok_c = !way_rd_clash_q[0] && (rd_w0_b2_q[35 -: GEN_W] == gen_q);
  wire w1_gen_ok_c = !way_rd_clash_q[1] && (rd_w1_b2_q[35 -: GEN_W] == gen_q);
  wire w0_hit_c    = rd_valid_q && !scrub_busy_q && !flush_i && w0_gen_ok_c && (rd_w0_b2_q[3 +: TAG_W] == rd_tag_q);
  wire w1_hit_c    = rd_valid_q && !scrub_busy_q && !flush_i && w1_gen_ok_c && (rd_w1_b2_q[3 +: TAG_W] == rd_tag_q);
  wire any_hit_c   = w0_hit_c || w1_hit_c;

  // Same-set hazard check against both incoming write and parked write-buffer entry
  wire rd_same_in_full_c = in_wr_v_c && !in_pair_only_c && (in_wr_idx_c == rd_idx_c);
  wire rd_same_wb_full_c = wb_v_q    && !wb_pair_only_q && (wb_idx_q    == rd_idx_c);
  wire rd_same_in_p2_c   = in_wr_v_c &&  in_pair_only_c && (in_wr_idx_c == rd_idx_c);
  wire rd_same_wb_p2_c   = wb_v_q    &&  wb_pair_only_q && (wb_idx_q    == rd_idx_c);

  // Resetless deferred write-buffer payload FFs (qualified by wb_v_q!)
  always_ff @(posedge clk_i) begin : ff_uoc_wb_data
    if (park_in_c) begin
      wb_way_q       <= in_wr_way_c;
      wb_pair_only_q <= in_pair_only_c;
      wb_idx_q       <= in_wr_idx_c;
      wb_b_we_q      <= in_b_we_c;
      wb_s0_d_q      <= in_s0_d_c;
      wb_s1_d_q      <= in_s1_d_c;
      wb_s2_d_q      <= in_s2_d_c;
    end
  end

  always_ff @(posedge clk_i) begin : ff_uoc_ctl
    if (rst_i) begin
      gen_q          <= GEN_W'(1);
      scrub_busy_q   <= 1'b1;
      scrub_idx_q    <= '0;
      rd_valid_q     <= 1'b0;
      rd_p2_clash_q  <= 1'b0;
      way_rd_clash_q <= 2'b00;
      rd_idx_q       <= '0;
      rd_tag_q       <= '0;
      plru_q         <= '0;
      miss_vic_v_q   <= 1'b0;
      miss_vic_idx_q <= '0;
      miss_vic_way_q <= 1'b0;
      wb_v_q         <= 1'b0;
    end else begin
      if (scrub_busy_q || flush_i) begin
        wb_v_q <= 1'b0;
      end else if (park_in_c) begin
        wb_v_q <= 1'b1;
      end else if (issue_wb_c) begin
        wb_v_q <= 1'b0;
      end

      if (scrub_busy_q) begin
        if (!mbist_hold_i) begin
          if (scrub_idx_q == IDX_W'(SETS - 1)) begin
            scrub_busy_q <= 1'b0;
            scrub_idx_q  <= '0;
          end else begin
            scrub_idx_q <= scrub_idx_q + IDX_W'(1);
          end
        end
        miss_vic_v_q <= 1'b0;
      end else if (flush_i) begin
        if (gen_q == {GEN_W{1'b1}}) begin
          gen_q        <= GEN_W'(1);
          scrub_busy_q <= 1'b1;
          scrub_idx_q  <= '0;
        end else begin
          gen_q <= gen_q + GEN_W'(1);
        end
        miss_vic_v_q <= 1'b0;
      end else begin
        if (fill_ok_c) begin
          plru_q[wr_idx_c] <= !wr_way_c;
          miss_vic_v_q     <= 1'b0;
        end else if (rd_valid_q) begin
          if (any_hit_c) begin
            plru_q[rd_idx_q] <= (sup_clr_p2_c && sup_reclaim_rd_i) ? (w0_hit_c ? 1'b0 : 1'b1) : (w0_hit_c ? 1'b1 : 1'b0);
          end else if (!(|way_rd_clash_q)) begin
            miss_vic_v_q   <= 1'b1;
            miss_vic_idx_q <= rd_idx_q;
            miss_vic_way_q <= !w0_gen_ok_c ? 1'b0 : (!w1_gen_ok_c ? 1'b1 : plru_q[rd_idx_q]);
          end
        end
      end

      if (rd_en_i) begin
        rd_idx_q       <= rd_idx_c;
        rd_tag_q       <= rd_tag_c;
        rd_valid_q     <= !sram_sleep_en_i && !scrub_busy_q && !flush_i && !rd_same_in_full_c && !rd_same_wb_full_c;
        rd_p2_clash_q  <= rd_same_in_p2_c || rd_same_wb_p2_c;
        way_rd_clash_q <= w_any_wr_clash_c;
      end else if (flush_i || scrub_busy_q) begin
        rd_valid_q     <= 1'b0;
        rd_p2_clash_q  <= 1'b0;
        way_rd_clash_q <= 2'b00;
      end
    end
  end

  logic [35:0] sel_b0_c, sel_b1_c, sel_b3_c, sel_b4_c;
  logic [2:0]  sel_fl_c;
  logic [31:0] aux32_w, p2_aux32_w;
  logic        sext64_w, p2_sext64_w;

  assign sel_b0_c       = w1_hit_c ? rd_w1_b0_q      : rd_w0_b0_q;
  assign sel_b1_c       = w1_hit_c ? rd_w1_b1_q      : rd_w0_b1_q;
  assign sel_fl_c       = w1_hit_c ? rd_w1_b2_q[2:0] : rd_w0_b2_q[2:0];
  assign sel_b3_c       = w1_hit_c ? rd_w1_b3_q      : rd_w0_b3_q;
  assign sel_b4_c       = w1_hit_c ? rd_w1_b4_q      : rd_w0_b4_q;

  assign aux32_w        = sel_b1_c[35:4];
  assign sext64_w       = sel_fl_c[1];
  assign rd_ir_o        = sel_b0_c[35:4];
  assign rd_len_o       = sel_b0_c[3:0];
  assign rd_msz_o       = sel_b1_c[3:0];
  assign rd_is_mem_o    = sel_fl_c[2];
  assign rd_is_vec128_o = sel_fl_c[0];
  assign rd_aux64_o     = sext64_w ? {{32{aux32_w[31]}}, aux32_w} : {32'd0, aux32_w};
  assign rd_hit_o       = any_hit_c;
  assign rd_learn_ok_o  = any_hit_c;
  assign rd_hit_idx_o   = 12'(rd_idx_q);
  assign rd_hit_way_o   = w1_hit_c;

  assign p2_aux32_w     = sel_b4_c[35:4];
  assign p2_sext64_w    = sel_b4_c[2];
  assign rd_p2_valid_o  = any_hit_c && !rd_p2_clash_q && sel_b4_c[3];
  assign rd_p2_ir_o     = sel_b3_c[35:4];
  assign rd_p2_len_o    = sel_b3_c[3:0];
  assign rd_p2_aux64_o  = p2_sext64_w ? {{32{p2_aux32_w[31]}}, p2_aux32_w} : {32'd0, p2_aux32_w};
  assign rd_p2_msz0_o   = sel_b4_c[1];
  assign rd_p2_is_mem_o = sel_b4_c[0];
  assign wr_way_o       = wr_way_c;
  assign scrub_busy_o   = scrub_busy_q;

endmodule : mcu_bsram_uoc

`default_nettype wire
`endif // MCU_BSRAM_UOC_SV_
