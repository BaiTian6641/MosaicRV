// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// formal/top0_coherence_invariants.sv -- Wave 24 Track R10 Formal Proof Suite
//
// Proves three TOP-0 silicon coherence invariants (plus 4 compile-time RTL
// negative-control mutants KILLED in formal/top0_coherence_invariants.sby):
//
//   1. `top0_lrsc_harness` (`mosaic_reservation.sv`, P0-1):
//        - Same-cycle external snoop invalidation, local own-write, or flush
//          MUST force `hit_o == 1'b0` (zero SC-vs-snoop same-cycle race!).
//        - Full 64B cache-line snoop (`ext_write_line_i == 1'b1`) matching
//          `granule_o[63:6]` invalidates reservations at ALL byte offsets
//          `+0..+63` (specifically `+8..+63`) on the same cycle (`!hit_o`) and
//          clears `valid_o` on the next cycle.
//        - Out-of-line external snoops do NOT spuriously clear `hit_o`.
//
//   2. `top0_pod_l0_harness` (`mosaic_tile_l0_pod_coh.sv`, P1-2):
//        - Under `SYNC_TAG_RD = 0, SYNC_DATA_RD = 1`, any same-cycle line
//          snoop/write invalidation (`s{0,1}_rsp_inv_c`) or flash invalidation
//          MUST force `s{0,1}_rsp_valid_o == 1'b0` (symmetrically with
//          `SYNC_TAG_RD = 1`), guaranteeing stale invalidated data never escapes.
//
//   3. `top0_xbar_harness` (`mosaic_dualcore_coh_xbar.sv`, P0-15):
//        - Fused-mode external DMA writes (`pod_fused_mode_i == 1`) MUST snoop
//          both cores AND wait in `X_SNOOP_WAIT` until both `c0_coh_snoop_busy_i`
//          and `c1_coh_snoop_busy_i` are `0` (after settle) before issuing the
//          DMA RAM write (`sh_dmem_req_valid_o`).
//        - Direct-mapped `OP_EVICT_WB` directory tag collisions MUST snoop &
//          drain a foreign peer holding the colliding slot BEFORE overwriting
//          `u_dir[idx]` and issuing Core 0's write to RAM.
// ============================================================================

`default_nettype none

`ifdef TOP0_FORMAL_LRSC
module top0_lrsc_harness (
    input  logic        clk,
    input  logic        rst,
    input  logic        set_valid_i,
    input  logic [63:0] set_addr_i,
    input  logic [63:0] check_addr_i,
    input  logic        check_valid_i,
    input  logic        own_write_valid_i,
    input  logic [63:0] own_write_addr_i,
    input  logic [3:0]  own_write_bytes_i,
    input  logic        ext_write_valid_i,
    input  logic [63:0] ext_write_addr_i,
    input  logic [3:0]  ext_write_bytes_i,
    input  logic        ext_write_line_i,
    input  logic        flush_valid_i,
    input  logic        consume_valid_i
);
  logic        hit_o;
  logic        valid_o;
  logic [63:0] granule_o;
  logic [31:0] set_ctr_o, clear_ctr_o, clear_ext_ctr_o, hit_ctr_o, miss_ctr_o;

  mosaic_reservation dut (
      .clk               (clk),
      .rst               (rst),
      .set_valid_i       (set_valid_i),
      .set_addr_i        (set_addr_i),
      .check_addr_i      (check_addr_i),
      .check_valid_i     (check_valid_i),
      .hit_o             (hit_o),
      .own_write_valid_i (own_write_valid_i),
      .own_write_addr_i  (own_write_addr_i),
      .own_write_bytes_i (own_write_bytes_i),
      .ext_write_valid_i (ext_write_valid_i),
      .ext_write_addr_i  (ext_write_addr_i),
      .ext_write_bytes_i (ext_write_bytes_i),
      .ext_write_line_i  (ext_write_line_i),
      .flush_valid_i     (flush_valid_i),
      .consume_valid_i   (consume_valid_i),
      .valid_o           (valid_o),
      .granule_o         (granule_o),
      .set_ctr_o         (set_ctr_o),
      .clear_ctr_o       (clear_ctr_o),
      .clear_ext_ctr_o   (clear_ext_ctr_o),
      .hit_ctr_o         (hit_ctr_o),
      .miss_ctr_o        (miss_ctr_o)
  );

  // Restrict byte counts to valid RV64 memory access widths (1, 2, 4, 8)
  wire own_bytes_ok = (own_write_bytes_i == 4'd1) || (own_write_bytes_i == 4'd2) ||
                      (own_write_bytes_i == 4'd4) || (own_write_bytes_i == 4'd8);
  wire ext_bytes_ok = (ext_write_bytes_i == 4'd1) || (ext_write_bytes_i == 4'd2) ||
                      (ext_write_bytes_i == 4'd4) || (ext_write_bytes_i == 4'd8);

  wire [63:0] own_last = own_write_addr_i + {60'd0, own_write_bytes_i} - 64'd1;
  wire [63:0] ext_last = ext_write_addr_i + {60'd0, ext_write_bytes_i} - 64'd1;
  wire        own_hits_gran = own_write_valid_i && (own_write_addr_i <= own_last) &&
                              (own_write_addr_i[63:3] <= granule_o[63:3]) &&
                              (granule_o[63:3] <= own_last[63:3]);
  wire        ext_hits_gran = ext_write_valid_i && (ext_write_addr_i <= ext_last) &&
                              (ext_write_addr_i[63:3] <= granule_o[63:3]) &&
                              (granule_o[63:3] <= ext_last[63:3]);
  wire        ext_hits_line = ext_write_valid_i && ext_write_line_i &&
                              (ext_write_addr_i[63:6] == granule_o[63:6]);

  reg past_valid = 1'b0;
  reg prev_line_inv = 1'b0;
  always @(posedge clk) begin
    past_valid <= 1'b1;
    if (rst) begin
      prev_line_inv <= 1'b0;
    end else begin
      prev_line_inv <= valid_o && ext_hits_line;
    end
  end

  always @(posedge clk) begin
    if (!past_valid) begin
      assume(rst);
    end else begin
      assume(!rst);
    end
    assume(own_bytes_ok && ext_bytes_ok);
    // Avoid 64-bit address wraparound on byte-range end computation
    assume(own_write_addr_i[63:4] != 60'hFFF_FFFF_FFFF_FFFF);
    assume(ext_write_addr_i[63:4] != 60'hFFF_FFFF_FFFF_FFFF);

    if (!rst) begin
      // P0-1a: Same-cycle external snoop (granule OR 64B line) MUST block SC hit_o!
      if (valid_o && (ext_hits_gran || ext_hits_line)) begin
        assert(!hit_o);
      end
      // P0-1b: Same-cycle local own-write to reserved granule MUST block hit_o!
      if (valid_o && own_hits_gran) begin
        assert(!hit_o);
      end
      // P0-1c: Same-cycle trap/context flush MUST block hit_o!
      if (flush_valid_i) begin
        assert(!hit_o);
      end
      // P0-1d: 64B cache-line snoop clears valid_o on next cycle (even at offset +8..+63)!
      if (past_valid && !$past(rst) && prev_line_inv && !$past(set_valid_i)) begin
        assert(!valid_o);
      end
      // P0-1e: Non-overlapping out-of-line external write does NOT falsely drop hit_o!
      if (valid_o && (check_addr_i[63:3] == granule_o[63:3]) &&
          !own_write_valid_i && !flush_valid_i &&
          (!ext_hits_gran && !ext_hits_line)) begin
        assert(hit_o);
      end
`ifdef FORMAL_COVER
      // Cover: reservation at offset +24 invalidated on same cycle by 64B line snoop at offset +0!
      cover(valid_o && (granule_o[5:3] == 3'd3) && (check_addr_i[63:3] == granule_o[63:3]) &&
            ext_write_valid_i && ext_write_line_i && (ext_write_addr_i[5:3] == 3'd0) &&
            (ext_write_addr_i[63:6] == granule_o[63:6]) && !hit_o);
`endif
    end
  end
endmodule
`endif

`ifdef TOP0_FORMAL_POD_L0
module top0_pod_l0_harness (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic [2:0]  fusion_state_i,
    input  logic        flash_inv_i,
    input  logic        lockstep_mode_i,
    input  logic        s0_req_valid_i,
    input  logic [63:0] s0_req_pa_i,
    input  logic        s1_req_valid_i,
    input  logic [63:0] s1_req_pa_i,
    input  logic        s0_fill_valid_i,
    input  logic [63:0] s0_fill_pa_i,
    input  logic [127:0] s0_fill_data_i,
    input  logic        s1_fill_valid_i,
    input  logic [63:0] s1_fill_pa_i,
    input  logic [127:0] s1_fill_data_i,
    input  logic        s0_wr_valid_i,
    input  logic [63:0] s0_wr_pa_i,
    input  logic        s1_wr_valid_i,
    input  logic [63:0] s1_wr_pa_i,
    input  logic        xbar_s0_snoop_valid_i,
    input  logic [63:0] xbar_s0_snoop_pa_i,
    input  logic        xbar_s0_snoop_all_i,
    input  logic        xbar_s1_snoop_valid_i,
    input  logic [63:0] xbar_s1_snoop_pa_i,
    input  logic        xbar_s1_snoop_all_i
);
  localparam int unsigned BANK_LINES = 4;
  localparam int unsigned LINE_WORDS = 2;
  localparam int unsigned IDX_W      = 2;

  logic        mode_fused_o, barrier_clean_o;
  logic        s0_req_ready_o, s0_req_hit_o, s0_bank_conflict_o, s0_rsp_valid_o;
  logic [63:0] s0_rsp_rdata_o;
  logic        s1_req_ready_o, s1_req_hit_o, s1_bank_conflict_o, s1_rsp_valid_o;
  logic [63:0] s1_rsp_rdata_o;
  logic        dual_bank_hit_o, s0_fill_accepted_o, s1_fill_accepted_o;
  logic        s0_to_xbar_snoop_valid_o, s1_to_xbar_snoop_valid_o;
  logic [63:0] s0_to_xbar_snoop_pa_o, s1_to_xbar_snoop_pa_o;
  logic [31:0] o_s0_hit_cnt_o, o_s1_hit_cnt_o, o_dual_bank_hit_cnt_o;
  logic [31:0] o_snoop_inv_cnt_o, o_flash_inv_cnt_o, o_bank_conflict_cnt_o;

  // Instantiate with SYNC_DATA_RD=1, SYNC_TAG_RD=0 (the exact audited P1-2 configuration!)
  mosaic_tile_l0_pod_coh #(
      .PA_W         (64),
      .BANK_LINES   (BANK_LINES),
      .LINE_WORDS   (LINE_WORDS),
      .SYNC_DATA_RD (1'b1),
      .SYNC_TAG_RD  (1'b0)
  ) dut (
      .clk_i                    (clk_i),
      .rst_i                    (rst_i),
      .fusion_state_i           (fusion_state_i),
      .flash_inv_i              (flash_inv_i),
      .lockstep_mode_i          (lockstep_mode_i),
      .mode_fused_o             (mode_fused_o),
      .barrier_clean_o          (barrier_clean_o),
      .s0_req_valid_i           (s0_req_valid_i),
      .s0_req_pa_i              (s0_req_pa_i),
      .s0_req_ready_o           (s0_req_ready_o),
      .s0_req_hit_o             (s0_req_hit_o),
      .s0_bank_conflict_o       (s0_bank_conflict_o),
      .s0_rsp_valid_o           (s0_rsp_valid_o),
      .s0_rsp_rdata_o           (s0_rsp_rdata_o),
      .s1_req_valid_i           (s1_req_valid_i),
      .s1_req_pa_i              (s1_req_pa_i),
      .s1_req_ready_o           (s1_req_ready_o),
      .s1_req_hit_o             (s1_req_hit_o),
      .s1_bank_conflict_o       (s1_bank_conflict_o),
      .s1_rsp_valid_o           (s1_rsp_valid_o),
      .s1_rsp_rdata_o           (s1_rsp_rdata_o),
      .dual_bank_hit_o          (dual_bank_hit_o),
      .s0_fill_valid_i          (s0_fill_valid_i),
      .s0_fill_pa_i             (s0_fill_pa_i),
      .s0_fill_data_i           (s0_fill_data_i),
      .s0_fill_accepted_o       (s0_fill_accepted_o),
      .s1_fill_valid_i          (s1_fill_valid_i),
      .s1_fill_pa_i             (s1_fill_pa_i),
      .s1_fill_data_i           (s1_fill_data_i),
      .s1_fill_accepted_o       (s1_fill_accepted_o),
      .s0_wr_valid_i            (s0_wr_valid_i),
      .s0_wr_pa_i               (s0_wr_pa_i),
      .s1_wr_valid_i            (s1_wr_valid_i),
      .s1_wr_pa_i               (s1_wr_pa_i),
      .xbar_s0_snoop_valid_i    (xbar_s0_snoop_valid_i),
      .xbar_s0_snoop_pa_i       (xbar_s0_snoop_pa_i),
      .xbar_s0_snoop_all_i      (xbar_s0_snoop_all_i),
      .xbar_s1_snoop_valid_i    (xbar_s1_snoop_valid_i),
      .xbar_s1_snoop_pa_i       (xbar_s1_snoop_pa_i),
      .xbar_s1_snoop_all_i      (xbar_s1_snoop_all_i),
      .s0_to_xbar_snoop_valid_o (s0_to_xbar_snoop_valid_o),
      .s0_to_xbar_snoop_pa_o    (s0_to_xbar_snoop_pa_o),
      .s1_to_xbar_snoop_valid_o (s1_to_xbar_snoop_valid_o),
      .s1_to_xbar_snoop_pa_o    (s1_to_xbar_snoop_pa_o),
      .o_s0_hit_cnt_o           (o_s0_hit_cnt_o),
      .o_s1_hit_cnt_o           (o_s1_hit_cnt_o),
      .o_dual_bank_hit_cnt_o    (o_dual_bank_hit_cnt_o),
      .o_snoop_inv_cnt_o        (o_snoop_inv_cnt_o),
      .o_flash_inv_cnt_o        (o_flash_inv_cnt_o),
      .o_bank_conflict_cnt_o    (o_bank_conflict_cnt_o)
  );

  // Track previous cycle's accepted hit bank & index to verify same-cycle snoop-vs-rsp exclusivity
  reg             past_valid = 1'b0;
  reg             prev_s0_hit_q;
  reg             prev_s0_bank_q;
  reg [IDX_W-1:0] prev_s0_idx_q;
  reg             prev_s1_hit_q;
  reg             prev_s1_bank_q;
  reg [IDX_W-1:0] prev_s1_idx_q;

  wire s0_tgt_bank = mode_fused_o ? s0_req_pa_i[6] : 1'b0;
  wire s1_tgt_bank = mode_fused_o ? s1_req_pa_i[6] : 1'b1;
  wire [IDX_W-1:0] s0_idx_now = mode_fused_o ? s0_req_pa_i[7 +: IDX_W] : s0_req_pa_i[6 +: IDX_W];
  wire [IDX_W-1:0] s1_idx_now = mode_fused_o ? s1_req_pa_i[7 +: IDX_W] : s1_req_pa_i[6 +: IDX_W];

  always @(posedge clk_i) begin
    past_valid <= 1'b1;
    if (rst_i) begin
      prev_s0_hit_q  <= 1'b0;
      prev_s0_bank_q <= 1'b0;
      prev_s0_idx_q  <= {IDX_W{1'b0}};
      prev_s1_hit_q  <= 1'b0;
      prev_s1_bank_q <= 1'b0;
      prev_s1_idx_q  <= {IDX_W{1'b0}};
    end else begin
      prev_s0_hit_q  <= s0_req_hit_o;
      prev_s0_bank_q <= s0_tgt_bank;
      prev_s0_idx_q  <= s0_idx_now;
      prev_s1_hit_q  <= s1_req_hit_o;
      prev_s1_bank_q <= s1_tgt_bank;
      prev_s1_idx_q  <= s1_idx_now;
    end
  end

  // Same-cycle snoop/write invalidation checks for Bank 0 and Bank 1
  wire [IDX_W-1:0] xs0_idx = mode_fused_o ? xbar_s0_snoop_pa_i[7 +: IDX_W] : xbar_s0_snoop_pa_i[6 +: IDX_W];
  wire [IDX_W-1:0] xs1_idx = mode_fused_o ? xbar_s1_snoop_pa_i[7 +: IDX_W] : xbar_s1_snoop_pa_i[6 +: IDX_W];
  wire [IDX_W-1:0] w0_idx  = mode_fused_o ? s0_wr_pa_i[7 +: IDX_W]         : s0_wr_pa_i[6 +: IDX_W];
  wire [IDX_W-1:0] w1_idx  = mode_fused_o ? s1_wr_pa_i[7 +: IDX_W]         : s1_wr_pa_i[6 +: IDX_W];

  wire s0_hit_inv_by_xbar =
      (!mode_fused_o && !prev_s0_bank_q && xbar_s0_snoop_valid_i &&
       (xbar_s0_snoop_all_i || (xs0_idx == prev_s0_idx_q))) ||
      (!mode_fused_o && !prev_s0_bank_q && !lockstep_mode_i && s1_wr_valid_i && (w1_idx == prev_s0_idx_q)) ||
      (!mode_fused_o && !prev_s0_bank_q && s0_wr_valid_i && (w0_idx == prev_s0_idx_q));

  wire s1_hit_inv_by_xbar =
      (!mode_fused_o && prev_s1_bank_q && xbar_s1_snoop_valid_i &&
       (xbar_s1_snoop_all_i || (xs1_idx == prev_s1_idx_q))) ||
      (!mode_fused_o && prev_s1_bank_q && !lockstep_mode_i && s0_wr_valid_i && (w0_idx == prev_s1_idx_q)) ||
      (!mode_fused_o && prev_s1_bank_q && s1_wr_valid_i && (w1_idx == prev_s1_idx_q));

  always @(posedge clk_i) begin
    if (!past_valid) begin
      assume(rst_i);
    end
    assume(fusion_state_i <= 3'd5);
    if (!rst_i) begin
      // P1-2a: Same-cycle line snoop / write invalidation MUST suppress s0_rsp_valid_o!
      if (prev_s0_hit_q && s0_hit_inv_by_xbar) begin
        assert(!s0_rsp_valid_o);
      end
      // P1-2b: Same-cycle line snoop / write invalidation MUST suppress s1_rsp_valid_o!
      if (prev_s1_hit_q && s1_hit_inv_by_xbar) begin
        assert(!s1_rsp_valid_o);
      end
      // P1-2c: Flash invalidation MUST suppress both responses!
      if (flash_inv_i) begin
        assert(!s0_rsp_valid_o && !s1_rsp_valid_o);
      end
`ifdef FORMAL_COVER
      cover(prev_s0_hit_q && !mode_fused_o && xbar_s0_snoop_valid_i && !xbar_s0_snoop_all_i &&
            (xs0_idx == prev_s0_idx_q) && !s0_rsp_valid_o);
      cover(prev_s1_hit_q && !mode_fused_o && xbar_s1_snoop_valid_i && !xbar_s1_snoop_all_i &&
            (xs1_idx == prev_s1_idx_q) && !s1_rsp_valid_o);
`endif
    end
  end
endmodule
`endif

`ifdef TOP0_FORMAL_XBAR
`include "mosaic_cfg_pkg.svh"

module top0_xbar_harness (
    input  logic        clk,
    input  logic        rst,
    input  logic        pod_fused_mode_i,
    input  logic        c0_dmem_req_valid_i,
    input  logic        c0_dmem_req_we_i,
    input  logic        c0_dirty_origin_i,
    input  logic [1:0]  c0_line_sel_i,
    input  logic        c1_dmem_req_valid_i,
    input  logic        c1_dmem_req_we_i,
    input  logic        c1_dirty_origin_i,
    input  logic [1:0]  c1_line_sel_i,
    input  logic        c0_coh_snoop_busy_i,
    input  logic        c1_coh_snoop_busy_i,
    input  logic        ext_dma_req_valid_i,
    input  logic [1:0]  dma_line_sel_i,
    input  logic        sh_dmem_req_ready_i,
    input  logic        sh_dmem_rsp_valid_i
);
  // 4 cacheable 64B lines in RAM: 0x8000_0000, 0x8000_0040, 0x8000_0080, 0x8000_00C0
  // NUM_LINES = 2 -> index bit is addr[6], tag bit is addr[7]!
  wire [63:0] c0_addr = {56'h0000_0000_8000_00, c0_line_sel_i, 6'd0};
  wire [63:0] c1_addr = {56'h0000_0000_8000_00, c1_line_sel_i, 6'd0};
  wire [63:0] dma_addr = {56'h0000_0000_8000_00, dma_line_sel_i, 6'd0};

  // The marker is independent of the address, source ID, strobes and data signature.
  // Carry a copy in an ordinary payload bit to score both overlapping xbar slots.
  wire c0_origin = c0_dirty_origin_i && c0_dmem_req_we_i;
  wire c1_origin = c1_dirty_origin_i && c1_dmem_req_we_i;
`ifdef TOP0_XBAR_WRONG_ORIGIN
  wire c0_wb_label = c0_dmem_req_we_i; // Negative control: every CPU write is mislabeled.
`else
  wire c0_wb_label = c0_origin;
`endif
  logic        sh_dmem_req_dirty_wb_o;
  logic        c0_dmem_req_ready_o, c0_dmem_rsp_valid_o, c0_dmem_rsp_fault_o;
  logic [63:0] c0_dmem_rsp_rdata_o;
  logic        c1_dmem_req_ready_o, c1_dmem_rsp_valid_o, c1_dmem_rsp_fault_o;
  logic [63:0] c1_dmem_rsp_rdata_o;
  logic        c0_snoop_valid_o, c0_snoop_all_o;
  logic [63:0] c0_snoop_addr_o;
  logic [3:0]  c0_snoop_bytes_o;
  logic        c1_snoop_valid_o, c1_snoop_all_o;
  logic [63:0] c1_snoop_addr_o;
  logic [3:0]  c1_snoop_bytes_o;
  logic        ext_dma_req_ready_o, ext_dma_rsp_valid_o, ext_dma_rsp_fault_o;
  logic        sh_dmem_req_valid_o, sh_dmem_req_we_o, sh_dmem_req_amo_o;
  logic        sh_dmem_req_aq_o, sh_dmem_req_rl_o, sh_dmem_rsp_ready_o;
  logic [63:0] sh_dmem_req_addr_o, sh_dmem_req_wdata_o;
  logic [2:0]  sh_dmem_req_size_o;
  logic [7:0]  sh_dmem_req_wstrb_o;
  logic [3:0]  sh_dmem_req_amo_op_o;
  logic [31:0] o_dir_req, o_snoop, o_wb, o_evict, o_upg;

  mosaic_dualcore_coh_xbar #(
      .NUM_LINES  (2),
      .LINE_WORDS (8)
  ) dut (
      .clk                     (clk),
      .rst                     (rst),
      .coh_xbar_en_i           (1'b1),
      .c0_dmem_req_valid_i     (c0_dmem_req_valid_i),
      .c0_dmem_req_ready_o     (c0_dmem_req_ready_o),
      .c0_dmem_req_we_i        (c0_dmem_req_we_i),
      .c0_dmem_req_dirty_wb_i  (c0_wb_label),
      .c0_dmem_req_addr_i      (c0_addr),
      .c0_dmem_req_size_i      (3'd3),
      .c0_dmem_req_wstrb_i     (8'hFF),
      .c0_dmem_req_wdata_i     (64'hAAAA_0000_0000_0001 | (64'(c0_origin) << 8)),
      .c0_dmem_req_amo_i       (1'b0),
      .c0_dmem_req_amo_op_i    (4'd0),
      .c0_dmem_req_aq_i        (1'b0),
      .c0_dmem_req_rl_i        (1'b0),
      .c0_dmem_rsp_valid_o     (c0_dmem_rsp_valid_o),
      .c0_dmem_rsp_ready_i     (1'b1),
      .c0_dmem_rsp_rdata_o     (c0_dmem_rsp_rdata_o),
      .c0_dmem_rsp_fault_o     (c0_dmem_rsp_fault_o),
      .c1_dmem_req_valid_i     (c1_dmem_req_valid_i),
      .c1_dmem_req_ready_o     (c1_dmem_req_ready_o),
      .c1_dmem_req_we_i        (c1_dmem_req_we_i),
      .c1_dmem_req_dirty_wb_i  (c1_origin),
      .c1_dmem_req_addr_i      (c1_addr),
      .c1_dmem_req_size_i      (3'd3),
      .c1_dmem_req_wstrb_i     (8'hFF),
      .c1_dmem_req_wdata_i     (64'hBBBB_0000_0000_0002 | (64'(c1_origin) << 8)),
      .c1_dmem_req_amo_i       (1'b0),
      .c1_dmem_req_amo_op_i    (4'd0),
      .c1_dmem_req_aq_i        (1'b0),
      .c1_dmem_req_rl_i        (1'b0),
      .c1_dmem_rsp_valid_o     (c1_dmem_rsp_valid_o),
      .c1_dmem_rsp_ready_i     (1'b1),
      .c1_dmem_rsp_rdata_o     (c1_dmem_rsp_rdata_o),
      .c1_dmem_rsp_fault_o     (c1_dmem_rsp_fault_o),
      .c0_coh_wr_valid_i       (1'b0),
      .c0_coh_wr_addr_i        (64'd0),
      .c0_coh_wr_bytes_i       (4'd8),
      .c0_coh_wr_all_i         (1'b0),
      .c0_coh_snoop_busy_i     (c0_coh_snoop_busy_i),
      .c1_coh_wr_valid_i       (1'b0),
      .c1_coh_wr_addr_i        (64'd0),
      .c1_coh_wr_bytes_i       (4'd8),
      .c1_coh_wr_all_i         (1'b0),
      .c1_coh_snoop_busy_i     (c1_coh_snoop_busy_i),
      .c0_snoop_valid_o        (c0_snoop_valid_o),
      .c0_snoop_addr_o         (c0_snoop_addr_o),
      .c0_snoop_bytes_o        (c0_snoop_bytes_o),
      .c0_snoop_all_o          (c0_snoop_all_o),
      .c1_snoop_valid_o        (c1_snoop_valid_o),
      .c1_snoop_addr_o         (c1_snoop_addr_o),
      .c1_snoop_bytes_o        (c1_snoop_bytes_o),
      .c1_snoop_all_o          (c1_snoop_all_o),
      .ext_dma_req_valid_i     (ext_dma_req_valid_i),
      .ext_dma_req_ready_o     (ext_dma_req_ready_o),
      .ext_dma_req_addr_i      (dma_addr),
      .ext_dma_req_wdata_i     (64'hDDDD_0000_0000_0003),
      .ext_dma_req_wstrb_i     (8'hFF),
      .ext_dma_rsp_valid_o     (ext_dma_rsp_valid_o),
      .ext_dma_rsp_fault_o     (ext_dma_rsp_fault_o),
      .sh_dmem_req_valid_o     (sh_dmem_req_valid_o),
      .sh_dmem_req_ready_i     (sh_dmem_req_ready_i),
      .sh_dmem_req_we_o        (sh_dmem_req_we_o),
      .sh_dmem_req_dirty_wb_o  (sh_dmem_req_dirty_wb_o),
      .sh_dmem_req_addr_o      (sh_dmem_req_addr_o),
      .sh_dmem_req_size_o      (sh_dmem_req_size_o),
      .sh_dmem_req_wstrb_o     (sh_dmem_req_wstrb_o),
      .sh_dmem_req_wdata_o     (sh_dmem_req_wdata_o),
      .sh_dmem_req_amo_o       (sh_dmem_req_amo_o),
      .sh_dmem_req_amo_op_o    (sh_dmem_req_amo_op_o),
      .sh_dmem_req_aq_o        (sh_dmem_req_aq_o),
      .sh_dmem_req_rl_o        (sh_dmem_req_rl_o),
      .sh_dmem_rsp_valid_i     (sh_dmem_rsp_valid_i),
      .sh_dmem_rsp_ready_o     (sh_dmem_rsp_ready_o),
      .sh_dmem_rsp_rdata_i     (64'd0),
      .sh_dmem_rsp_fault_i     (1'b0),
      .o_coh_dir_req_ctr_o     (o_dir_req),
      .o_coh_snoop_ctr_o       (o_snoop),
      .o_coh_wb_drain_ctr_o    (o_wb),
      .o_coh_evict_snoop_ctr_o (o_evict),
      .o_coh_upg_ctr_o         (o_upg),
      .pod_fused_mode_i        (pod_fused_mode_i),
      .pod_flash_inv_i         (1'b0)
  );

  // Ghost trackers for P0-15 invariants:
  //   (1) Fused-mode DMA write MUST wait for both cores' coh_snoop_busy == 0 after settle
  //   (2) Split-mode OP_EVICT_WB on a colliding slot MUST snoop foreign peer c1 BEFORE RAM write!
  reg        past_valid = 1'b0;
  reg        fused_dma_pend_q;
  reg [1:0]  fused_dma_settle_q;
  reg        fused_dma_drained_q;
  reg [63:0] fused_dma_addr_q;

  // Track whether Core 1 currently owns/caches a line in slot idx (split mode)
  reg [1:0]  c1_slot_v_q;
  reg [1:0]  c1_slot_tag_q;  // addr[7] for slot 0 and slot 1
  reg        c1_inflight_q;
  reg [1:0]  c1_inflight_lsel_q;
  reg        c0_evwb_pend_q;
  reg        c0_evwb_need_snoop_q;
  reg [1:0]  c0_evwb_old_lsel_q;
  reg [1:0]  c0_evwb_new_lsel_q;
  reg        mode_const_q;

  always @(posedge clk) begin
    past_valid <= 1'b1;
    if (rst) begin
      fused_dma_pend_q     <= 1'b0;
      fused_dma_settle_q   <= 2'd0;
      fused_dma_drained_q  <= 1'b0;
      fused_dma_addr_q     <= 64'd0;
      c1_slot_v_q          <= 2'b00;
      c1_slot_tag_q        <= 2'b00;
      c1_inflight_q        <= 1'b0;
      c1_inflight_lsel_q   <= 2'd0;
      c0_evwb_pend_q       <= 1'b0;
      c0_evwb_need_snoop_q <= 1'b0;
      c0_evwb_old_lsel_q   <= 2'd0;
      c0_evwb_new_lsel_q   <= 2'd0;
      mode_const_q         <= pod_fused_mode_i;
    end else begin
      // Keep pod_fused_mode_i constant across each trace (mode switches flash-inv separately)
      assume(pod_fused_mode_i == mode_const_q);

      // --- Track Fused DMA write ---
      if (pod_fused_mode_i && ext_dma_req_valid_i && ext_dma_req_ready_o) begin
        fused_dma_pend_q    <= 1'b1;
        fused_dma_settle_q  <= 2'd0;
        fused_dma_drained_q <= 1'b0;
        fused_dma_addr_q    <= dma_addr;
      end else if (fused_dma_pend_q) begin
        if (fused_dma_settle_q < 2'd3) begin
          fused_dma_settle_q <= fused_dma_settle_q + 2'd1;
        end
        if ((fused_dma_settle_q >= 2'd2) && !c0_coh_snoop_busy_i && !c1_coh_snoop_busy_i) begin
          fused_dma_drained_q <= 1'b1;
        end
        if (ext_dma_rsp_valid_o) begin
          fused_dma_pend_q    <= 1'b0;
          fused_dma_drained_q <= 1'b0;
        end
      end

      // --- Track Split-mode Core 1 cached slot vs Core 0 colliding OP_EVICT_WB ---
      if (!pod_fused_mode_i) begin
        // Clear tracked c1 ownership when xbar snoops c1 for that line (or all)
        if (c1_snoop_valid_o) begin
          if (c1_snoop_all_o) begin
            c1_slot_v_q <= 2'b00;
          end else begin
            if (c1_slot_v_q[c1_snoop_addr_o[6]] &&
                (c1_slot_tag_q[c1_snoop_addr_o[6]] == c1_snoop_addr_o[7])) begin
              c1_slot_v_q[c1_snoop_addr_o[6]] <= 1'b0;
            end
          end
          if (c0_evwb_pend_q && (c1_snoop_all_o || (c1_snoop_addr_o[7:6] == c0_evwb_old_lsel_q))) begin
            c0_evwb_need_snoop_q <= 1'b0;
          end
        end

        // Core 1 accepts a cacheable READ fill (OP_GETS) in X_IDLE -> caches line in L1D/u_dir
        if (c1_dmem_req_valid_i && c1_dmem_req_ready_o && !c1_dmem_req_we_i && !c0_evwb_pend_q) begin
          c1_inflight_q      <= 1'b1;
          c1_inflight_lsel_q <= c1_line_sel_i;
        end else if (c1_inflight_q && c1_dmem_rsp_valid_o) begin
          c1_inflight_q                     <= 1'b0;
          c1_slot_v_q[c1_inflight_lsel_q[0]]   <= 1'b1;
          c1_slot_tag_q[c1_inflight_lsel_q[0]] <= c1_inflight_lsel_q[1];
        end

        // Core 0 accepts a write (OP_EVICT_WB when c1 holds a DIFFERENT tag at same idx!)
        if (c0_dmem_req_valid_i && c0_dmem_req_ready_o && c0_dmem_req_we_i &&
            !c1_inflight_q && !c0_evwb_pend_q) begin
          c0_evwb_pend_q     <= 1'b1;
          c0_evwb_new_lsel_q <= c0_line_sel_i;
          if (c1_slot_v_q[c0_line_sel_i[0]] &&
              (c1_slot_tag_q[c0_line_sel_i[0]] != c0_line_sel_i[1])) begin
            c0_evwb_need_snoop_q <= 1'b1;
            c0_evwb_old_lsel_q   <= {c1_slot_tag_q[c0_line_sel_i[0]], c0_line_sel_i[0]};
          end else begin
            c0_evwb_need_snoop_q <= 1'b0;
          end
        end else if (c0_evwb_pend_q && c0_dmem_rsp_valid_o) begin
          c0_evwb_pend_q       <= 1'b0;
          c0_evwb_need_snoop_q <= 1'b0;
        end
      end
    end
  end

  always @(posedge clk) begin
    if (!past_valid) begin
      assume(rst);
    end else begin
      assume(!rst);
    end
    // Clean RAM handshake: sh_dmem_rsp_valid only when a request was issued (no spurious noise)
    if (!rst) begin
      assert(sh_dmem_req_dirty_wb_o == (sh_dmem_req_valid_o && sh_dmem_req_wdata_o[8]));
      if (sh_dmem_req_dirty_wb_o) assert(sh_dmem_req_we_o);
      if (past_valid && !$past(rst) && $past(sh_dmem_req_valid_o && !sh_dmem_req_ready_i)) begin
        assert(sh_dmem_req_valid_o);
        assert($stable({sh_dmem_req_dirty_wb_o, sh_dmem_req_we_o, sh_dmem_req_addr_o,
                        sh_dmem_req_wstrb_o, sh_dmem_req_wdata_o}));
      end
`ifndef TOP0_XBAR_ORIGIN_ONLY
      // P0-15a: Fused-mode external DMA write MUST NOT issue its own RAM write
      // (payload 64'hDDDD_0000_0000_0003) while either core's snoop drain has not completed!
      if (pod_fused_mode_i && fused_dma_pend_q && !fused_dma_drained_q) begin
        assert(!(sh_dmem_req_valid_o && sh_dmem_req_we_o &&
                 (sh_dmem_req_addr_o == fused_dma_addr_q) &&
                 (sh_dmem_req_wdata_o == 64'hDDDD_0000_0000_0003)));
      end

      // P0-15b: Split-mode OP_EVICT_WB on colliding direct-mapped slot MUST snoop
      // foreign peer c1 for old tag BEFORE issuing c0's write for new tag to RAM!
      if (!pod_fused_mode_i && c0_evwb_pend_q && c0_evwb_need_snoop_q) begin
        assert(!(sh_dmem_req_valid_o && sh_dmem_req_we_o &&
                 (sh_dmem_req_addr_o[7:6] == c0_evwb_new_lsel_q) &&
                 ((sh_dmem_req_wdata_o & ~64'h100) == 64'hAAAA_0000_0000_0001)));
      end
`endif

`ifdef FORMAL_COVER
      cover(sh_dmem_req_dirty_wb_o && !sh_dmem_req_ready_i && sh_dmem_req_wdata_o[3:0] == 4'd1);
      cover(sh_dmem_req_dirty_wb_o &&  sh_dmem_req_ready_i && sh_dmem_req_wdata_o[3:0] == 4'd2);
      cover(fused_dma_pend_q && sh_dmem_req_valid_o && sh_dmem_req_ready_i && sh_dmem_req_dirty_wb_o);
      cover(pod_fused_mode_i && fused_dma_pend_q && fused_dma_drained_q &&
            sh_dmem_req_valid_o && sh_dmem_req_we_o && (sh_dmem_req_addr_o == fused_dma_addr_q));
      cover(!pod_fused_mode_i && c0_evwb_pend_q && !c0_evwb_need_snoop_q &&
            (o_evict != 32'd0) && sh_dmem_req_valid_o && sh_dmem_req_we_o);
`endif
    end
  end
endmodule
`endif

`default_nettype wire
