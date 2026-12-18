// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_bsram_uoc.sv -- 2-Way Set-Associative BSRAM Generic Micro-Op Cache
// (`2048` Entries = `1024 sets x 2 ways`) for Canonical
// `mosaic_chimera_nano_mcu_fe` Decoded Output Streams.
//
// v4.3 Architecture:
//   * 2-way set-associative (`SETS = ENTRIES / 2 = 1024`, `WAYS = 2`) mapped
//     cleanly onto 12 x 18 Kb GW5A `SDPX9B` synchronous 1R1W BSRAM blocks
//     (6 banks per way x 2 ways, 1024 x 36b each = 108b/entry):
//       - Bank 0 (36b): {emitted_ir[31:0], eff_guest_len[3:0]}
//       - Bank 1 (36b): {decoded_aux32[31:0], mem_sz[3:0]}
//       - Bank 2 (36b): {gen[10:0], tag[21:0], is_mem, aux_sext64, is_vec128}
//   * Bijective ISA-agnostic folded index hash (`{pc[10] ^ pc[0], pc[9:1]}`) +
//     full 22-bit tag (`{pc[31:11], pc[0]}`):
//       - Utilizes 100% of all 1024 sets for BOTH 1-byte-aligned and
//         2-byte-aligned guest PCs (zero dead odd/even capacity!).
//       - Mathematically bijective over ALL 32 bits `pc[31:0]` (zero aliasing).
//   * Empty-way-first + 256-bit folded PLRU victim replacement: fills invalid
//     ways before evicting live entries and keeps hot loop ops resident.
//   * 1-cycle epoch/generation invalidation on `flush_i` (pack stage/commit/
//     invalidate, decode_epoch advance, or fence.i), with automatic dual-way
//     hardware tag-bank scrub on reset and generation wrap so stale uops are
//     mathematically impossible.
//   * Strictly ISA-agnostic (R01 == 0): caches ONLY generic decoded host
//     micro-ops emitted by unmodified `mosaic_chimera_nano_mcu_fe`.
//
// Zero $dlatch, zero $div/$mod, Verilator -Wall and Yosys GW5A clean.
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

    // Dynamic 2-Wide Paired Super-Entry Fill Port (Slot 1 learned on consecutive FE_STREAM hits!)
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

    // In-Place Aux32 Patch Port (caches resolved structured branch/else target PCs without clearing Slot 1!)
    input  logic        aux_patch_en_i  = 1'b0,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [11:0] aux_patch_idx_i = 12'd0,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic        aux_patch_way_i = 1'b0,
    input  logic [31:0] aux_patch_dat_i = 32'd0,

    // Fill/Learn-Time In-Place Super-Op Promotion & Dead-Flag Elimination Port (Opt 2, +0 BSRAMs!)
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

    // Registered lookup outputs (valid 1 cycle after rd_en_i: Slot 0 + Paired Slot 1!)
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
    output logic        scrub_busy_o
);

  localparam int unsigned SETS  = (ENTRIES <= 2) ? 1 : (ENTRIES / 2);
  localparam int unsigned IDX_W = (SETS <= 1) ? 1 : $clog2(SETS);
  localparam int unsigned TAG_W = 32 - IDX_W; // 22b for SETS=1024, 23b for SETS=512 (bijective!)
  localparam int unsigned GEN_W = 33 - TAG_W; // 11b for SETS=1024, 10b for SETS=512 (GEN+TAG+3 == 36b)

  // v5.6: Two-sided high-PC XOR fold (folds ONLY tag bits hi = pc[2*IDX_W : IDX_W+1], so the
  // {idx, tag} pair stays 100% bijective over pc[31:0]): fold = rev(hi) ^ hi.
  //   * rev(hi) maps the 1/2/4 KiB function-region bits (pc[10], pc[11], pc[12] ...) onto the
  //     TOP index bits, hi maps them onto the BOTTOM bits -> hot code spaced by 512 B .. 64 KiB
  //     no longer collides in the same 2-way set.
  //   * Selected by trace-driven + live Verilator sweep over 7 fold candidates (1024-UOC):
  //     stack-pack Dhrystone 12,863 -> 4,281 misses, register-pack Dhrystone 10,141 -> 964 misses,
  //     CoreMark (capacity-bound) neutral (+/- 1%).
  // IDX_W <= 15 for every legal ENTRIES (<= 64Ki) -> pc[2*IDX_W] <= pc[30] (always in range).
  function automatic logic [IDX_W-1:0] uoc_hi_fold(input logic [31:0] pc);
    logic [IDX_W-1:0] f;
    for (int b = 0; b < IDX_W; b = b + 1) f[IDX_W-1-b] = pc[IDX_W+1+b] ^ pc[2*IDX_W-b];
    return f;
  endfunction

`ifndef GOWIN_FPGA_FIT
  // Exact inverse of (uoc_idx, uoc_tag) -> pc[31:0] (100% bijective over all 2^32 PCs!)
  function automatic logic [31:0] uoc_unfold_pc(
      input logic [IDX_W-1:0] idx,
      input logic [TAG_W-1:0] tag
  );
    logic [31:0]      hi_pc;
    logic [IDX_W-1:0] base_idx;
    hi_pc    = {tag[TAG_W-1:1], {IDX_W{1'b0}}, tag[0]};
    base_idx = idx ^ uoc_hi_fold(hi_pc);
    return {tag[TAG_W-1:1], base_idx[IDX_W-1] ^ tag[0], base_idx[IDX_W-2:0], tag[0]};
  endfunction
`endif

  // Bijective ISA-agnostic folded set index + complete tag covering all of pc[31:0]:
  //   * idx = {pc[IDX_W] ^ pc[0], pc[IDX_W-1 : 1]} ^ rev(hi) ^ hi,  hi = pc[2*IDX_W : IDX_W+1]
  //           (SETS=512, IDX_W=9: {pc[9]^pc[0], pc[8:1]} ^ rev(pc[18:10]) ^ pc[18:10])
  //   * tag = {pc[31 : IDX_W+1], pc[0]}   (SETS=512: {pc[31:10], pc[0]} = 23b)
  //   pc[IDX_W-1:1] and pc[IDX_W] are uniquely recovered from {idx, tag} -> zero aliasing.
  logic [IDX_W-1:0] rd_idx_c, wr_idx_c;
  logic [TAG_W-1:0] rd_tag_c, wr_tag_c;

  assign rd_idx_c = {rd_pc_i[IDX_W] ^ rd_pc_i[0], rd_pc_i[IDX_W-1:1]} ^ uoc_hi_fold(rd_pc_i[31:0]);
  assign wr_idx_c = {wr_pc_i[IDX_W] ^ wr_pc_i[0], wr_pc_i[IDX_W-1:1]} ^ uoc_hi_fold(wr_pc_i[31:0]);
  assign rd_tag_c = {rd_pc_i[31 -: (TAG_W - 1)], rd_pc_i[0]};
  assign wr_tag_c = {wr_pc_i[31 -: (TAG_W - 1)], wr_pc_i[0]};

  // Generation counter + reset/wrap hardware scrubber + full SETS-bit PLRU + empty-way miss tracker
  logic [GEN_W-1:0] gen_q;
  logic             scrub_busy_q;
  logic [IDX_W-1:0] scrub_idx_q;
  logic             rd_valid_q;
  logic             rd_p2_clash_q;
  logic             rd_p2_clash_way_q;
  logic [IDX_W-1:0] rd_idx_q;
  logic [TAG_W-1:0] rd_tag_q;

`ifdef GOWIN_FPGA_FIT
  // GW5A FPGA-fit: 1-bit PLRU toggle (eliminates 16x RAM16SDP1 SSRAMs + address muxes!)
  logic plru_1b_q;
`else
  // v5.6: one LRU bit per set (no 256-bit aliasing of 512/1024/2048 sets onto shared bits)
  logic [SETS-1:0]  plru_q;
`endif
  logic             miss_vic_v_q;
  logic [IDX_W-1:0] miss_vic_idx_q;
  logic             miss_vic_way_q;

`ifndef GOWIN_FPGA_FIT
  // v5.6: 16-Entry Pure-FF True-Swap UOC Victim Cache (0 extra SRAM macros!).
  // Eliminates 3-way/4-way set-conflict thrashing in 2-way 1024-UOC and preserves
  // already-promoted OP_SUPER + Slot-1 paired entries across set evictions.
  localparam int unsigned VC_N = 16;
  logic [31:0]     rd_pc32_q;
  logic            miss_ev_v_q;
  logic [31:0]     miss_ev_pc_q;
  logic [35:0]     miss_ev_b0_q, miss_ev_b1_q, miss_ev_b3_q, miss_ev_b4_q;
  logic [2:0]      miss_ev_fl_q;
  logic [VC_N-1:0] vc_v_q;
  logic [3:0]      vc_ptr_q;
  logic [31:0]     vc_pc_q [0:VC_N-1];
  logic [35:0]     vc_b0_q [0:VC_N-1];
  logic [35:0]     vc_b1_q [0:VC_N-1];
  logic [2:0]      vc_fl_q [0:VC_N-1];
  logic [35:0]     vc_b3_q [0:VC_N-1];
  logic [35:0]     vc_b4_q [0:VC_N-1];
`endif

  // Clean unreset synchronous 1R1W BSRAM arrays (2 ways x 5 banks x 1024 x 36b = 20 GW5A SDPX9B):
  //   Slot 0 (12 SDPX9B): b0={ir0,len0}, b1={aux0,msz0}, b2={gen,tag,mem0,sext0,v128}
  //   Slot 1 ( 8 SDPX9B): b3={ir1,len1}, b4={aux1,has_pair,sext1,msz1_0,mem1}
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [35:0] w0_b0_mem [0:SETS-1];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [35:0] w0_b1_mem [0:SETS-1];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [35:0] w0_b2_mem [0:SETS-1];
`ifndef GOWIN_FPGA_FIT
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [35:0] w0_b3_mem [0:SETS-1];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [35:0] w0_b4_mem [0:SETS-1];
`endif

  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [35:0] w1_b0_mem [0:SETS-1];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [35:0] w1_b1_mem [0:SETS-1];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [35:0] w1_b2_mem [0:SETS-1];
`ifndef GOWIN_FPGA_FIT
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [35:0] w1_b3_mem [0:SETS-1];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [35:0] w1_b4_mem [0:SETS-1];
`endif

  logic [35:0] rd_w0_b0_q, rd_w0_b1_q, rd_w0_b2_q;
  logic [35:0] rd_w1_b0_q, rd_w1_b1_q, rd_w1_b2_q;
`ifndef GOWIN_FPGA_FIT
  logic [35:0] rd_w0_b3_q, rd_w0_b4_q;
  logic [35:0] rd_w1_b3_q, rd_w1_b4_q;
`endif

  logic             fill_ok_c, pair_ok_c, patch_ok_c, sup_ok_c, sup_clr_p2_c, sup_b1_c;
  logic             wr_way_c;
  logic             w0_fill_c, w1_fill_c;
  logic             w0_b0_we_c, w1_b0_we_c;
  logic             w0_b1_we_c, w1_b1_we_c;
  logic             w0_b2_we_c, w1_b2_we_c;
  logic             w0_b3_we_c, w1_b3_we_c, w0_b4_we_c, w1_b4_we_c;
  logic [IDX_W-1:0] b0_widx_c, b1_widx_c, b2_widx_c, b3_widx_c, b4_widx_c, pair_idx_c, sup_idx_c;
  logic [35:0]      b0_wdat_c, b1_wdat_c, b2_wdat_c, b3_wdat_c, b4_wdat_c;
  logic             vc_hit_c, vc_swap_ok_c, swap_way_c;
  logic [3:0]       vc_hit_idx_c;
  logic             sup_recl_bsram_c, sup_recl_vc_c;

  wire uoc_rd_ok_c  = rd_en_i && !sram_sleep_en_i;
  assign fill_ok_c    = wr_en_i && !sram_sleep_en_i && !scrub_busy_q && !flush_i;
`ifdef GOWIN_FPGA_FIT
  assign sup_ok_c     = 1'b0;
  assign sup_clr_p2_c = 1'b0;
  assign sup_b1_c     = 1'b0;
  assign pair_ok_c    = 1'b0;
  assign vc_hit_c     = 1'b0;
  assign vc_swap_ok_c = 1'b0;
  assign swap_way_c   = 1'b0;
  assign vc_hit_idx_c = 4'd0;
  assign sup_recl_bsram_c = 1'b0;
  assign sup_recl_vc_c    = 1'b0;
`else
  assign sup_ok_c     = sup_wr_en_i && !sram_sleep_en_i && !fill_ok_c && !scrub_busy_q && !flush_i;
  assign sup_clr_p2_c = sup_ok_c && sup_wr_clr_p2_i;
  assign sup_b1_c     = sup_ok_c && (sup_wr_clr_p2_i || sup_wr_b1_i);
  assign pair_ok_c    = pair_wr_en_i && !sram_sleep_en_i && !fill_ok_c && !sup_clr_p2_c && !scrub_busy_q && !flush_i;
`endif
  assign patch_ok_c   = aux_patch_en_i && !sram_sleep_en_i && !fill_ok_c && !sup_b1_c && !scrub_busy_q && !flush_i;
  assign pair_idx_c   = pair_wr_idx_i[IDX_W-1:0];
  assign sup_idx_c    = sup_wr_idx_i[IDX_W-1:0];
`ifdef GOWIN_FPGA_FIT
  assign wr_way_c     = (miss_vic_v_q && (wr_idx_c == miss_vic_idx_q))
                      ? miss_vic_way_q : plru_1b_q;
`else
  assign wr_way_c     = (miss_vic_v_q && (wr_idx_c == miss_vic_idx_q))
                      ? miss_vic_way_q : plru_q[wr_idx_c];
`endif
  assign w0_fill_c    = fill_ok_c && !wr_way_c;
  assign w1_fill_c    = fill_ok_c &&  wr_way_c;
  assign w0_b0_we_c   = w0_fill_c || (sup_ok_c && !sup_wr_way_i) || (vc_swap_ok_c && !swap_way_c);
  assign w1_b0_we_c   = w1_fill_c || (sup_ok_c &&  sup_wr_way_i) || (vc_swap_ok_c &&  swap_way_c);
  assign b0_widx_c    = fill_ok_c ? wr_idx_c : sup_ok_c ? sup_idx_c : rd_idx_q;
`ifdef GOWIN_FPGA_FIT
  assign b0_wdat_c    = fill_ok_c ? {wr_ir_i, wr_len_i} : {sup_wr_ir_i, sup_wr_len_i};
`else
  assign b0_wdat_c    = fill_ok_c ? {wr_ir_i, wr_len_i}
                      : sup_ok_c  ? {sup_wr_ir_i, sup_wr_len_i}
                                  : vc_b0_q[vc_hit_idx_c];
`endif
  assign w0_b1_we_c   = w0_fill_c || (sup_b1_c && !sup_wr_way_i) || (patch_ok_c && !aux_patch_way_i) || (vc_swap_ok_c && !swap_way_c);
  assign w1_b1_we_c   = w1_fill_c || (sup_b1_c &&  sup_wr_way_i) || (patch_ok_c &&  aux_patch_way_i) || (vc_swap_ok_c &&  swap_way_c);
  assign b1_widx_c    = fill_ok_c  ? wr_idx_c
                      : sup_b1_c   ? sup_idx_c
                      : patch_ok_c ? aux_patch_idx_i[IDX_W-1:0] : rd_idx_q;
`ifdef GOWIN_FPGA_FIT
  assign b1_wdat_c    = fill_ok_c ? {wr_aux32_i, wr_msz_i}
                      : sup_b1_c  ? {sup_wr_aux32_i, sup_wr_msz_i} : {aux_patch_dat_i, 4'd0};
`else
  assign b1_wdat_c    = fill_ok_c  ? {wr_aux32_i, wr_msz_i}
                      : sup_b1_c   ? {sup_wr_aux32_i, sup_wr_msz_i}
                      : patch_ok_c ? {aux_patch_dat_i, 4'd0}
                                   : vc_b1_q[vc_hit_idx_c];
`endif
  assign w0_b2_we_c   = scrub_busy_q ? 1'b1 : (w0_fill_c || (vc_swap_ok_c && !swap_way_c) || (sup_recl_bsram_c && w0_hit_c));
  assign w1_b2_we_c   = scrub_busy_q ? 1'b1 : (w1_fill_c || (vc_swap_ok_c &&  swap_way_c) || (sup_recl_bsram_c && w1_hit_c));
  assign b2_widx_c    = scrub_busy_q ? scrub_idx_q : (vc_swap_ok_c || sup_recl_bsram_c) ? rd_idx_q : wr_idx_c;
`ifdef GOWIN_FPGA_FIT
  assign b2_wdat_c    = scrub_busy_q ? 36'd0 : {gen_q, wr_tag_c, wr_is_mem_i, wr_sext64_i, wr_is_vec128_i};
`else
  assign b2_wdat_c    = (scrub_busy_q || sup_recl_bsram_c) ? 36'd0
                      : vc_swap_ok_c                       ? {gen_q, rd_tag_q, vc_fl_q[vc_hit_idx_c]}
                                                           : {gen_q, wr_tag_c, wr_is_mem_i, wr_sext64_i, wr_is_vec128_i};
`endif

  // Clear Slot 1 `has_pair` atomically on every Slot 0 fill or Super-Op promotion; populate Slot 1 on pair-learn or VC swap!
  assign w0_b3_we_c   = (pair_ok_c && !pair_wr_way_i) || (vc_swap_ok_c && !swap_way_c);
  assign w1_b3_we_c   = (pair_ok_c &&  pair_wr_way_i) || (vc_swap_ok_c &&  swap_way_c);
  assign w0_b4_we_c   = w0_fill_c || (sup_clr_p2_c && !sup_wr_way_i) || w0_b3_we_c;
  assign w1_b4_we_c   = w1_fill_c || (sup_clr_p2_c &&  sup_wr_way_i) || w1_b3_we_c;
  assign b3_widx_c    = vc_swap_ok_c ? rd_idx_q : pair_idx_c;
  assign b4_widx_c    = fill_ok_c ? wr_idx_c : sup_clr_p2_c ? sup_idx_c : vc_swap_ok_c ? rd_idx_q : pair_idx_c;
`ifdef GOWIN_FPGA_FIT
  assign b3_wdat_c    = {pair_wr_ir_i, pair_wr_len_i};
  assign b4_wdat_c    = (fill_ok_c || sup_clr_p2_c) ? 36'd0 : {pair_wr_aux32_i, 1'b1, pair_wr_sext64_i, pair_wr_msz0_i, pair_wr_is_mem_i};
`else
  assign b3_wdat_c    = vc_swap_ok_c ? vc_b3_q[vc_hit_idx_c] : {pair_wr_ir_i, pair_wr_len_i};
  assign b4_wdat_c    = (fill_ok_c || sup_clr_p2_c) ? 36'd0
                      : vc_swap_ok_c                ? vc_b4_q[vc_hit_idx_c]
                                                    : {pair_wr_aux32_i, 1'b1, pair_wr_sext64_i, pair_wr_msz0_i, pair_wr_is_mem_i};
`endif

  // Way 0 synchronous 1R1W BSRAM banks (CE gated off when sram_sleep_en_i == 1!)
  always_ff @(posedge clk_i) begin : ff_uoc_w0_b0
    if (w0_b0_we_c)  w0_b0_mem[b0_widx_c]  <= b0_wdat_c;
    if (uoc_rd_ok_c) rd_w0_b0_q            <= w0_b0_mem[rd_idx_c];
  end
  always_ff @(posedge clk_i) begin : ff_uoc_w0_b1
    if (w0_b1_we_c)  w0_b1_mem[b1_widx_c]  <= b1_wdat_c;
    if (uoc_rd_ok_c) rd_w0_b1_q            <= w0_b1_mem[rd_idx_c];
  end
  always_ff @(posedge clk_i) begin : ff_uoc_w0_b2
    if (w0_b2_we_c)  w0_b2_mem[b2_widx_c]  <= b2_wdat_c;
    if (uoc_rd_ok_c) rd_w0_b2_q            <= w0_b2_mem[rd_idx_c];
  end
`ifndef GOWIN_FPGA_FIT
  always_ff @(posedge clk_i) begin : ff_uoc_w0_b3
    if (w0_b3_we_c)  w0_b3_mem[b3_widx_c] <= b3_wdat_c;
    if (uoc_rd_ok_c) rd_w0_b3_q           <= w0_b3_mem[rd_idx_c];
  end
  always_ff @(posedge clk_i) begin : ff_uoc_w0_b4
    if (w0_b4_we_c)  w0_b4_mem[b4_widx_c] <= b4_wdat_c;
    if (uoc_rd_ok_c) rd_w0_b4_q           <= w0_b4_mem[rd_idx_c];
  end
`endif

  // Way 1 synchronous 1R1W BSRAM banks (CE gated off when sram_sleep_en_i == 1!)
  always_ff @(posedge clk_i) begin : ff_uoc_w1_b0
    if (w1_b0_we_c)  w1_b0_mem[b0_widx_c]  <= b0_wdat_c;
    if (uoc_rd_ok_c) rd_w1_b0_q            <= w1_b0_mem[rd_idx_c];
  end
  always_ff @(posedge clk_i) begin : ff_uoc_w1_b1
    if (w1_b1_we_c)  w1_b1_mem[b1_widx_c]  <= b1_wdat_c;
    if (uoc_rd_ok_c) rd_w1_b1_q            <= w1_b1_mem[rd_idx_c];
  end
  always_ff @(posedge clk_i) begin : ff_uoc_w1_b2
    if (w1_b2_we_c)  w1_b2_mem[b2_widx_c]  <= b2_wdat_c;
    if (uoc_rd_ok_c) rd_w1_b2_q            <= w1_b2_mem[rd_idx_c];
  end
`ifndef GOWIN_FPGA_FIT
  always_ff @(posedge clk_i) begin : ff_uoc_w1_b3
    if (w1_b3_we_c)  w1_b3_mem[b3_widx_c] <= b3_wdat_c;
    if (uoc_rd_ok_c) rd_w1_b3_q           <= w1_b3_mem[rd_idx_c];
  end
  always_ff @(posedge clk_i) begin : ff_uoc_w1_b4
    if (w1_b4_we_c)  w1_b4_mem[b4_widx_c] <= b4_wdat_c;
    if (uoc_rd_ok_c) rd_w1_b4_q           <= w1_b4_mem[rd_idx_c];
  end
`endif

  // Hit evaluation across both BSRAM ways + 16-entry FF True-Swap Victim Cache
  wire w0_gen_ok_c = (rd_w0_b2_q[35 -: GEN_W] == gen_q);
  wire w1_gen_ok_c = (rd_w1_b2_q[35 -: GEN_W] == gen_q);
  wire w0_hit_c    = rd_valid_q && !scrub_busy_q && !flush_i && w0_gen_ok_c && (rd_w0_b2_q[3 +: TAG_W] == rd_tag_q);
  wire w1_hit_c    = rd_valid_q && !scrub_busy_q && !flush_i && w1_gen_ok_c && (rd_w1_b2_q[3 +: TAG_W] == rd_tag_q);
  wire bsram_hit_c = w0_hit_c || w1_hit_c;
  wire any_hit_c   = bsram_hit_c || vc_hit_c;

`ifndef GOWIN_FPGA_FIT
  logic [3:0] vc_alloc_idx_c;
  logic       vc_push_ok_c;
  wire        w0_rich_c  = (rd_w0_b0_q[10:4] == 7'b010_1011) ||
                           (rd_p2_clash_q ? !rd_p2_clash_way_q : rd_w0_b4_q[3]);
  wire        w1_rich_c  = (rd_w1_b0_q[10:4] == 7'b010_1011) ||
                           (rd_p2_clash_q ?  rd_p2_clash_way_q : rd_w1_b4_q[3]);
  wire        cold_vic_c = (w0_rich_c && !w1_rich_c) ? 1'b1
                         : (w1_rich_c && !w0_rich_c) ? 1'b0 : plru_q[rd_idx_q];
  assign sup_recl_bsram_c = sup_clr_p2_c && sup_reclaim_rd_i && bsram_hit_c &&
                            !(uoc_rd_ok_c && (rd_idx_c == rd_idx_q));
  assign sup_recl_vc_c    = sup_clr_p2_c && sup_reclaim_rd_i && !bsram_hit_c && vc_hit_c;
  assign swap_way_c   = !w0_gen_ok_c ? 1'b0 : (!w1_gen_ok_c ? 1'b1 : plru_q[rd_idx_q]);
  assign vc_swap_ok_c = vc_hit_c && !sram_sleep_en_i && !rd_p2_clash_q &&
                        !fill_ok_c && !sup_ok_c && !patch_ok_c && !pair_ok_c &&
                        !(uoc_rd_ok_c && (rd_idx_c == rd_idx_q));
  assign vc_push_ok_c = fill_ok_c && miss_ev_v_q && miss_vic_v_q &&
                        (wr_idx_c == miss_vic_idx_q) && (wr_way_c == miss_vic_way_q) &&
                        (miss_ev_pc_q != wr_pc_i[31:0]);

  always_comb begin : comb_uoc_vc_lookup
    logic       found_empty_v, found_cold_v;
    logic [3:0] idx_v;
    vc_hit_c       = 1'b0;
    vc_hit_idx_c   = 4'd0;
    vc_alloc_idx_c = vc_ptr_q;
    found_empty_v  = 1'b0;
    found_cold_v   = 1'b0;
    idx_v          = 4'd0;
    if (rd_valid_q && !scrub_busy_q && !flush_i && !bsram_hit_c) begin
      for (int i = 0; i < VC_N; i = i + 1) begin
        if (vc_v_q[i] && (vc_pc_q[i] == rd_pc32_q)) begin
          vc_hit_c     = 1'b1;
          vc_hit_idx_c = i[3:0];
        end
      end
    end
    for (int i = 0; i < VC_N; i = i + 1) begin
      if (!found_empty_v && (!vc_v_q[i] || (vc_pc_q[i] == wr_pc_i[31:0]))) begin
        found_empty_v  = 1'b1;
        vc_alloc_idx_c = i[3:0];
      end
    end
    if (!found_empty_v) begin
      for (int k = 0; k < VC_N; k = k + 1) begin
        idx_v = vc_ptr_q + k[3:0];
        if (!found_cold_v && (vc_b0_q[idx_v][10:4] != 7'b010_1011) && !vc_b4_q[idx_v][3]) begin
          found_cold_v   = 1'b1;
          vc_alloc_idx_c = idx_v;
        end
      end
    end
  end

  wire miss_ev_mut_c = (sup_ok_c   && (sup_idx_c == miss_vic_idx_q)                 && (sup_wr_way_i == miss_vic_way_q)) ||
                       (sup_recl_bsram_c && (rd_idx_q == miss_vic_idx_q)            && (w1_hit_c == miss_vic_way_q)) ||
                       (patch_ok_c && (aux_patch_idx_i[IDX_W-1:0] == miss_vic_idx_q) && (aux_patch_way_i == miss_vic_way_q)) ||
                       (pair_ok_c  && (pair_idx_c == miss_vic_idx_q)                && (pair_wr_way_i == miss_vic_way_q)) ||
                       (vc_swap_ok_c && (rd_idx_q == miss_vic_idx_q));

  always_ff @(posedge clk_i) begin : ff_uoc_vc
    if (rst_i || scrub_busy_q || flush_i) begin
      rd_pc32_q   <= 32'd0;
      miss_ev_v_q <= 1'b0;
      vc_v_q      <= '0;
      vc_ptr_q    <= 4'd0;
    end else begin
      if (uoc_rd_ok_c) rd_pc32_q <= rd_pc_i[31:0];

      if (fill_ok_c) begin
        for (int i = 0; i < VC_N; i = i + 1) begin
          if ((vc_pc_q[i] == wr_pc_i[31:0]) || (vc_push_ok_c && (vc_pc_q[i] == miss_ev_pc_q))) begin
            vc_v_q[i] <= 1'b0;
          end
        end
        if (vc_push_ok_c) begin
          vc_v_q[vc_alloc_idx_c]  <= 1'b1;
          vc_pc_q[vc_alloc_idx_c] <= miss_ev_pc_q;
          vc_b0_q[vc_alloc_idx_c] <= miss_ev_b0_q;
          vc_b1_q[vc_alloc_idx_c] <= miss_ev_b1_q;
          vc_fl_q[vc_alloc_idx_c] <= miss_ev_fl_q;
          vc_b3_q[vc_alloc_idx_c] <= miss_ev_b3_q;
          vc_b4_q[vc_alloc_idx_c] <= miss_ev_b4_q;
          vc_ptr_q                <= vc_alloc_idx_c + 4'd1;
        end
        miss_ev_v_q <= 1'b0;
      end else begin
        if (vc_swap_ok_c) begin
          if (vc_ptr_q == vc_hit_idx_c) vc_ptr_q <= vc_ptr_q + 4'd1;
          if (swap_way_c ? w1_gen_ok_c : w0_gen_ok_c) begin
            vc_v_q[vc_hit_idx_c]  <= 1'b1;
            vc_pc_q[vc_hit_idx_c] <= uoc_unfold_pc(rd_idx_q, swap_way_c ? rd_w1_b2_q[3 +: TAG_W] : rd_w0_b2_q[3 +: TAG_W]);
            vc_b0_q[vc_hit_idx_c] <= swap_way_c ? rd_w1_b0_q : rd_w0_b0_q;
            vc_b1_q[vc_hit_idx_c] <= swap_way_c ? rd_w1_b1_q : rd_w0_b1_q;
            vc_fl_q[vc_hit_idx_c] <= swap_way_c ? rd_w1_b2_q[2:0] : rd_w0_b2_q[2:0];
            vc_b3_q[vc_hit_idx_c] <= swap_way_c ? rd_w1_b3_q : rd_w0_b3_q;
            vc_b4_q[vc_hit_idx_c] <= swap_way_c ? rd_w1_b4_q : rd_w0_b4_q;
          end else begin
            vc_v_q[vc_hit_idx_c]  <= 1'b0;
          end
        end else if (sup_recl_vc_c) begin
          vc_v_q[vc_hit_idx_c] <= 1'b0;
        end else if (vc_hit_c && (vc_ptr_q == vc_hit_idx_c)) begin
          vc_ptr_q <= vc_ptr_q + 4'd1;
        end

        if (rd_valid_q && !any_hit_c) begin
          miss_ev_v_q <= w0_gen_ok_c && w1_gen_ok_c;
          if (w0_gen_ok_c && w1_gen_ok_c) begin
            miss_ev_pc_q <= uoc_unfold_pc(rd_idx_q, cold_vic_c ? rd_w1_b2_q[3 +: TAG_W] : rd_w0_b2_q[3 +: TAG_W]);
            miss_ev_b0_q <= cold_vic_c ? rd_w1_b0_q : rd_w0_b0_q;
            miss_ev_b1_q <= cold_vic_c ? rd_w1_b1_q : rd_w0_b1_q;
            miss_ev_fl_q <= cold_vic_c ? rd_w1_b2_q[2:0] : rd_w0_b2_q[2:0];
            miss_ev_b3_q <= rd_p2_clash_q ? 36'd0 : (cold_vic_c ? rd_w1_b3_q : rd_w0_b3_q);
            miss_ev_b4_q <= rd_p2_clash_q ? 36'd0 : (cold_vic_c ? rd_w1_b4_q : rd_w0_b4_q);
          end
        end else if (miss_ev_mut_c) begin
          miss_ev_v_q <= 1'b0;
        end
      end
    end
  end
`endif

  always_ff @(posedge clk_i) begin : ff_uoc_ctl
    if (rst_i) begin
      gen_q          <= GEN_W'(1);
      scrub_busy_q   <= 1'b1;
      scrub_idx_q    <= '0;
      rd_valid_q         <= 1'b0;
      rd_p2_clash_q      <= 1'b0;
      rd_p2_clash_way_q  <= 1'b0;
      rd_idx_q       <= '0;
      rd_tag_q       <= '0;
`ifdef GOWIN_FPGA_FIT
      plru_1b_q      <= 1'b0;
`else
      plru_q         <= '0;
`endif
      miss_vic_v_q   <= 1'b0;
      miss_vic_idx_q <= '0;
      miss_vic_way_q <= 1'b0;
    end else begin
      if (scrub_busy_q) begin
        if (scrub_idx_q == IDX_W'(SETS - 1)) begin
          scrub_busy_q <= 1'b0;
          scrub_idx_q  <= '0;
        end else begin
          scrub_idx_q <= scrub_idx_q + IDX_W'(1);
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
        // Update PLRU & miss victim tracker
        if (fill_ok_c) begin
`ifdef GOWIN_FPGA_FIT
          plru_1b_q             <= !wr_way_c;
`else
          plru_q[wr_idx_c] <= !wr_way_c;
`endif
          miss_vic_v_q          <= 1'b0;
        end else if (rd_valid_q) begin
          if (bsram_hit_c) begin
`ifdef GOWIN_FPGA_FIT
            plru_1b_q             <= w0_hit_c ? 1'b1 : 1'b0;
`else
            plru_q[rd_idx_q] <= sup_recl_bsram_c ? (w0_hit_c ? 1'b0 : 1'b1) : (w0_hit_c ? 1'b1 : 1'b0);
            if (sup_recl_bsram_c && (rd_idx_q == miss_vic_idx_q)) miss_vic_v_q <= 1'b0;
`endif
`ifndef GOWIN_FPGA_FIT
          end else if (vc_swap_ok_c) begin
            plru_q[rd_idx_q] <= !swap_way_c;
            if (rd_idx_q == miss_vic_idx_q) miss_vic_v_q <= 1'b0;
          end else if (vc_hit_c) begin
            // Unswapped VC hit leaves BSRAM PLRU & miss_vic unchanged
`endif
          end else begin
            // Record empty way first, else PLRU victim for upcoming cold fill
            miss_vic_v_q   <= 1'b1;
            miss_vic_idx_q <= rd_idx_q;
`ifdef GOWIN_FPGA_FIT
            miss_vic_way_q <= !w0_gen_ok_c ? 1'b0 : (!w1_gen_ok_c ? 1'b1 : plru_1b_q);
`else
            miss_vic_way_q <= !w0_gen_ok_c ? 1'b0 : (!w1_gen_ok_c ? 1'b1 : cold_vic_c);
`endif
          end
        end
      end

      if (rd_en_i) begin
        rd_idx_q          <= rd_idx_c;
        rd_tag_q          <= rd_tag_c;
        rd_valid_q        <= !sram_sleep_en_i && !scrub_busy_q && !flush_i &&
                             !(fill_ok_c && (wr_idx_c == rd_idx_c)) &&
                             !(patch_ok_c && (aux_patch_idx_i[IDX_W-1:0] == rd_idx_c)) &&
                             !(sup_ok_c && (sup_idx_c == rd_idx_c));
        rd_p2_clash_q     <= pair_ok_c && (pair_idx_c == rd_idx_c);
        rd_p2_clash_way_q <= pair_wr_way_i;
      end else if (flush_i || scrub_busy_q) begin
        rd_valid_q        <= 1'b0;
        rd_p2_clash_q     <= 1'b0;
        rd_p2_clash_way_q <= 1'b0;
      end
    end
  end

  // Registered outputs & way/VC mux (Slot 0 + Paired Slot 1!)
  logic [35:0] sel_b0_c, sel_b1_c, sel_b3_c, sel_b4_c;
  logic [2:0]  sel_fl_c;
  logic [31:0] aux32_w, p2_aux32_w;
  logic        sext64_w, p2_sext64_w;

`ifdef GOWIN_FPGA_FIT
  assign sel_b0_c       = w1_hit_c ? rd_w1_b0_q      : rd_w0_b0_q;
  assign sel_b1_c       = w1_hit_c ? rd_w1_b1_q      : rd_w0_b1_q;
  assign sel_fl_c       = w1_hit_c ? rd_w1_b2_q[2:0] : rd_w0_b2_q[2:0];
  assign sel_b3_c       = 36'd0;
  assign sel_b4_c       = 36'd0;
`else
  assign sel_b0_c       = vc_hit_c ? vc_b0_q[vc_hit_idx_c] : (w1_hit_c ? rd_w1_b0_q      : rd_w0_b0_q);
  assign sel_b1_c       = vc_hit_c ? vc_b1_q[vc_hit_idx_c] : (w1_hit_c ? rd_w1_b1_q      : rd_w0_b1_q);
  assign sel_fl_c       = vc_hit_c ? vc_fl_q[vc_hit_idx_c] : (w1_hit_c ? rd_w1_b2_q[2:0] : rd_w0_b2_q[2:0]);
  assign sel_b3_c       = vc_hit_c ? vc_b3_q[vc_hit_idx_c] : (rd_p2_clash_q ? 36'd0 : (w1_hit_c ? rd_w1_b3_q : rd_w0_b3_q));
  assign sel_b4_c       = vc_hit_c ? vc_b4_q[vc_hit_idx_c] : (rd_p2_clash_q ? 36'd0 : (w1_hit_c ? rd_w1_b4_q : rd_w0_b4_q));
`endif

  assign aux32_w        = sel_b1_c[35:4];
  assign sext64_w       = sel_fl_c[1];
  assign rd_ir_o        = sel_b0_c[35:4];
  assign rd_len_o       = sel_b0_c[3:0];
  assign rd_msz_o       = sel_b1_c[3:0];
  assign rd_is_mem_o    = sel_fl_c[2];
  assign rd_is_vec128_o = sel_fl_c[0];
  assign rd_aux64_o     = sext64_w ? {{32{aux32_w[31]}}, aux32_w} : {32'd0, aux32_w};
  assign rd_hit_o       = any_hit_c;
  assign rd_learn_ok_o  = bsram_hit_c || vc_swap_ok_c;
  assign rd_hit_idx_o   = 12'(rd_idx_q);
  assign rd_hit_way_o   = bsram_hit_c ? w1_hit_c : swap_way_c;

`ifdef GOWIN_FPGA_FIT
  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_uoc_fit_w = &{1'b0, pair_wr_en_i, pair_wr_idx_i, pair_wr_way_i, pair_wr_ir_i,
                            pair_wr_len_i, pair_wr_aux32_i, pair_wr_sext64_i, pair_wr_msz0_i,
                            pair_wr_is_mem_i, sup_wr_en_i, sup_wr_clr_p2_i, sup_wr_b1_i, sup_reclaim_rd_i, sup_wr_idx_i,
                            sup_wr_way_i, sup_wr_ir_i, sup_wr_len_i, sup_wr_aux32_i, sup_wr_msz_i,
                            w0_b3_we_c, w1_b3_we_c, w0_b4_we_c, w1_b4_we_c, b3_widx_c, b4_widx_c,
                            b3_wdat_c, b4_wdat_c, sel_b3_c, sel_b4_c, p2_aux32_w, p2_sext64_w,
                            rd_p2_clash_q, rd_p2_clash_way_q, vc_hit_idx_c, sup_recl_vc_c};
  /* verilator lint_on UNUSEDSIGNAL */
  assign p2_aux32_w     = 32'd0;
  assign p2_sext64_w    = 1'b0;
  assign rd_p2_valid_o  = 1'b0;
  assign rd_p2_ir_o     = 32'd0;
  assign rd_p2_len_o    = 4'd0;
  assign rd_p2_aux64_o  = 64'd0;
  assign rd_p2_msz0_o   = 1'b0;
  assign rd_p2_is_mem_o = 1'b0;
`else
  assign p2_aux32_w     = sel_b4_c[35:4];
  assign p2_sext64_w    = sel_b4_c[2];
  assign rd_p2_valid_o  = (bsram_hit_c ? !rd_p2_clash_q : vc_hit_c) && sel_b4_c[3];
  assign rd_p2_ir_o     = sel_b3_c[35:4];
  assign rd_p2_len_o    = sel_b3_c[3:0];
  assign rd_p2_aux64_o  = p2_sext64_w ? {{32{p2_aux32_w[31]}}, p2_aux32_w} : {32'd0, p2_aux32_w};
  assign rd_p2_msz0_o   = sel_b4_c[1];
  assign rd_p2_is_mem_o = sel_b4_c[0];
`endif
  assign wr_way_o       = wr_way_c;
  assign scrub_busy_o   = scrub_busy_q;

endmodule : mcu_bsram_uoc

`default_nettype wire
`endif // MCU_BSRAM_UOC_SV_
