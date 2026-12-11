// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_bpu.sv -- BSRAM-Backed Branch Prediction Unit for 6-Stage `RV64IMACV`
// Pipeline (`ST_NPIPE`) on Sipeed Tang Console 138K (`GW5AST-LV138`).
//
// Microarchitecture (Zero LUT Bloat, 3 x GW5A SDPB BSRAMs):
//   * 128-entry direct-mapped BTB (`SDPX9B` BSRAM, 128 x 51b):
//       Stores `{valid, tag[15:0], target[31:1], is_cond, is_call, is_ret}`
//       indexed by `pc[7:1]` (2-byte RVC granularity).
//   * 256-entry 2-bit saturating GShare BHT (`SDPB` BSRAM, 256 x 2b):
//       Indexed by `pc[8:1] ^ ghr_q[7:0]`, predicts conditional direction.
//   * 4-entry Hardware Return Address Stack (RAS) with speculative/architectural
//       shadow pointers so mispredictions never corrupt the return stack.
//   * 256-cycle deterministic reset scrubber clears BTB valid bits and initializes
//       BHT entries to weakly-not-taken (`2'b01`) cleanly during POR.
//   * 64-bit hardware PMU counters (`bpu_preds_o`, `bpu_mispreds_o`).
//
// Strictly ISA-agnostic (`R01 == 0`), zero latches, zero $div/$mod,
// Lint (`-Wall`) and GowinSynthesis clean.
// ============================================================================

`ifndef MCU_BPU_SV_
`define MCU_BPU_SV_

`default_nettype none

module mcu_bpu (
    input  logic        clk_i,
    input  logic        rst_i,

    // Synchronous 1-cycle Prediction Lookup (launched from pure-FF IF2 PC)
    input  logic        pred_en_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0] pred_pc_i,
    input  logic [63:0] pred_link_pc_i,  // Fall-through PC (pc + 2/4) for RAS push
    /* verilator lint_on UNUSEDSIGNAL */

    // Registered Prediction Outputs (valid 1 cycle after pred_en_i, during ID!)
    output logic        pred_valid_o,
    output logic        pred_taken_o,
    output logic [63:0] pred_target_o,
    output logic [7:0]  pred_ghr_o,
    output logic [1:0]  pred_bht_cnt_o,
    output logic        pred_is_call_o,
    output logic        pred_is_ret_o,

    // Speculative RAS Commit (asserted on ID cycle when predicted redirect fires)
    input  logic        spec_redirect_fire_i,

    // EX-Stage Resolution & Update (authoritative, 1 pulse per control insn)
    input  logic        upd_valid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0] upd_pc_i,
    input  logic [63:0] upd_target_i,
    input  logic [63:0] upd_link_pc_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic        upd_taken_i,
    input  logic        upd_is_cond_i,
    input  logic        upd_is_call_i,
    input  logic        upd_is_ret_i,
    input  logic        upd_mispred_i,
    input  logic [7:0]  upd_ghr_i,
    input  logic [1:0]  upd_old_bht_i,

    // 64-Bit Hardware PMU Counters
    output logic [63:0] pmu_preds_o,
    output logic [63:0] pmu_mispreds_o
);

  // BTB word layout (51 bits -> maps cleanly onto 2 x SDPX9B BSRAMs):
  //   [50]    = valid
  //   [49:34] = tag ({pc[31:29], pc[20:8]} — distinguishes BRAM/XIP/DDR3!)
  //   [33:3]  = target[31:1]
  //   [2]     = is_cond
  //   [1]     = is_call
  //   [0]     = is_ret
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [50:0] btb_mem [0:127];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [1:0]  bht_mem [0:255];

  logic [50:0] btb_rd_q;
  logic [1:0]  bht_rd_q;

  // Deterministic 256-cycle POR scrubber
  logic        scrub_busy_q;
  logic [7:0]  scrub_idx_q;

  // Global History Register (8-bit GShare)
  logic [7:0]  ghr_q;

  // Registered lookup metadata (matches 1-cycle BSRAM read latency)
  logic        rd_v_q;
  logic [15:0] rd_tag_q;
  logic [7:0]  rd_ghr_q;
  logic [30:0] rd_link_q;
  logic        rd_clash_q;

  // 4-Entry Hardware Return Address Stack (speculative + architectural shadow!)
  logic [30:0] spec_ras_q [0:3];
  logic [1:0]  spec_sp_q;
  logic [2:0]  spec_cnt_q;

  logic [30:0] arch_ras_q [0:3];
  logic [1:0]  arch_sp_q;
  logic [2:0]  arch_cnt_q;

  // 64-Bit PMU Counters
  logic [63:0] pmu_preds_q;
  logic [63:0] pmu_mispreds_q;

  // Lookup indices
  wire [6:0]  rd_btb_idx_c = pred_pc_i[7:1];
  wire [15:0] rd_btb_tag_c = {pred_pc_i[31:29], pred_pc_i[20:8]};
  wire [7:0]  rd_bht_idx_c = pred_pc_i[8:1] ^ ghr_q;

  // Update indices & new 2-bit saturating BHT counter
  wire [6:0]  wr_btb_idx_c = scrub_busy_q ? scrub_idx_q[6:0] : upd_pc_i[7:1];
  wire        wr_btb_en_c  = scrub_busy_q ? !scrub_idx_q[7]  : (upd_valid_i && upd_taken_i);
  wire [50:0] wr_btb_dat_c = scrub_busy_q
                           ? 51'd0
                           : {1'b1, upd_pc_i[31:29], upd_pc_i[20:8], upd_target_i[31:1],
                              upd_is_cond_i, upd_is_call_i, upd_is_ret_i};

  wire [7:0]  wr_bht_idx_c = scrub_busy_q ? scrub_idx_q : (upd_pc_i[8:1] ^ upd_ghr_i);
  wire        wr_bht_en_c  = scrub_busy_q ? 1'b1        : (upd_valid_i && upd_is_cond_i);

  logic [1:0] new_bht_cnt_c;
  always_comb begin : comb_bht_sat
    if (upd_taken_i) begin
      new_bht_cnt_c = (upd_old_bht_i == 2'b11) ? 2'b11 : (upd_old_bht_i + 2'd1);
    end else begin
      new_bht_cnt_c = (upd_old_bht_i == 2'b00) ? 2'b00 : (upd_old_bht_i - 2'd1);
    end
  end
  wire [1:0] wr_bht_dat_c = scrub_busy_q ? 2'b01 : new_bht_cnt_c;

  // Unreset synchronous 1R1W BSRAM arrays
  always_ff @(posedge clk_i) begin : ff_btb_bsram
    if (wr_btb_en_c) btb_mem[wr_btb_idx_c] <= wr_btb_dat_c;
    if (pred_en_i)   btb_rd_q              <= btb_mem[rd_btb_idx_c];
  end

  always_ff @(posedge clk_i) begin : ff_bht_bsram
    if (wr_bht_en_c) bht_mem[wr_bht_idx_c] <= wr_bht_dat_c;
    if (pred_en_i)   bht_rd_q              <= bht_mem[rd_bht_idx_c];
  end

  // Combinational prediction evaluation from registered BSRAM outputs
  wire        btb_hit_c    = rd_v_q && !scrub_busy_q && !rd_clash_q &&
                             btb_rd_q[50] && (btb_rd_q[49:34] == rd_tag_q);
  wire        btb_is_cond_c = btb_rd_q[2];
  wire        btb_is_call_c = btb_rd_q[1];
  wire        btb_is_ret_c  = btb_rd_q[0];
  wire        ras_has_top_c = (spec_cnt_q != 3'd0);
  wire [1:0]  ras_top_idx_c = spec_sp_q - 2'd1;
  wire [30:0] ras_top_pc_c  = spec_ras_q[ras_top_idx_c];

  assign pred_valid_o   = btb_hit_c;
  assign pred_taken_o   = btb_hit_c && (btb_is_cond_c ? bht_rd_q[1] : (btb_is_ret_c ? ras_has_top_c : 1'b1));
  assign pred_target_o  = {32'd0, (btb_is_ret_c && ras_has_top_c) ? ras_top_pc_c : btb_rd_q[33:3], 1'b0};
  assign pred_ghr_o     = rd_ghr_q;
  assign pred_bht_cnt_o = bht_rd_q;
  assign pred_is_call_o = btb_hit_c && btb_is_call_c;
  assign pred_is_ret_o  = btb_hit_c && btb_is_ret_c;

  // Control, RAS, GHR & 64-bit PMU Registers
  always_ff @(posedge clk_i) begin : ff_bpu_ctl
    if (rst_i) begin
      scrub_busy_q   <= 1'b1;
      scrub_idx_q    <= 8'd0;
      ghr_q          <= 8'd0;
      rd_v_q         <= 1'b0;
      rd_tag_q       <= 16'd0;
      rd_ghr_q       <= 8'd0;
      rd_link_q      <= 31'd0;
      rd_clash_q     <= 1'b0;
      spec_sp_q      <= 2'd0;
      spec_cnt_q     <= 3'd0;
      arch_sp_q      <= 2'd0;
      arch_cnt_q     <= 3'd0;
      for (int i = 0; i < 4; i = i + 1) begin
        spec_ras_q[i] <= 31'd0;
        arch_ras_q[i] <= 31'd0;
      end
      pmu_preds_q    <= 64'd0;
      pmu_mispreds_q <= 64'd0;
    end else begin
      if (scrub_busy_q) begin
        if (scrub_idx_q == 8'hFF) begin
          scrub_busy_q <= 1'b0;
          scrub_idx_q  <= 8'd0;
        end else begin
          scrub_idx_q <= scrub_idx_q + 8'd1;
        end
      end

      if (pred_en_i) begin
        rd_v_q     <= !scrub_busy_q;
        rd_tag_q   <= rd_btb_tag_c;
        rd_ghr_q   <= ghr_q;
        rd_link_q  <= pred_link_pc_i[31:1];
        rd_clash_q <= (wr_btb_en_c && (wr_btb_idx_c == rd_btb_idx_c)) ||
                      (wr_bht_en_c && (wr_bht_idx_c == rd_bht_idx_c));
      end else begin
        rd_v_q <= 1'b0;
      end

      // Architectural EX-stage update (GHR, Arch-RAS, PMU)
      if (upd_valid_i) begin
        pmu_preds_q <= pmu_preds_q + 64'd1;
        if (upd_mispred_i) pmu_mispreds_q <= pmu_mispreds_q + 64'd1;

        if (upd_is_cond_i) begin
          ghr_q <= {ghr_q[6:0], upd_taken_i};
        end

        // Update architectural RAS and restore speculative RAS on misprediction!
        if (upd_is_call_i) begin
          arch_ras_q[arch_sp_q] <= upd_link_pc_i[31:1];
          arch_sp_q             <= arch_sp_q + 2'd1;
          if (arch_cnt_q < 3'd4) arch_cnt_q <= arch_cnt_q + 3'd1;
        end else if (upd_is_ret_i && (arch_cnt_q != 3'd0)) begin
          arch_sp_q  <= arch_sp_q - 2'd1;
          arch_cnt_q <= arch_cnt_q - 3'd1;
        end

        if (upd_mispred_i) begin
          for (int i = 0; i < 4; i = i + 1) begin
            spec_ras_q[i] <= arch_ras_q[i];
          end
          if (upd_is_call_i) begin
            spec_ras_q[arch_sp_q] <= upd_link_pc_i[31:1];
            spec_sp_q             <= arch_sp_q + 2'd1;
            spec_cnt_q            <= (arch_cnt_q < 3'd4) ? (arch_cnt_q + 3'd1) : 3'd4;
          end else if (upd_is_ret_i && (arch_cnt_q != 3'd0)) begin
            spec_sp_q  <= arch_sp_q - 2'd1;
            spec_cnt_q <= arch_cnt_q - 3'd1;
          end else begin
            spec_sp_q  <= arch_sp_q;
            spec_cnt_q <= arch_cnt_q;
          end
        end
      end

      // Speculative RAS push/pop on ID predicted redirect (when not overridden by EX mispred!)
      if (spec_redirect_fire_i && !(upd_valid_i && upd_mispred_i)) begin
        if (pred_is_call_o) begin
          spec_ras_q[spec_sp_q] <= rd_link_q;
          spec_sp_q             <= spec_sp_q + 2'd1;
          if (spec_cnt_q < 3'd4) spec_cnt_q <= spec_cnt_q + 3'd1;
        end else if (pred_is_ret_o && (spec_cnt_q != 3'd0)) begin
          spec_sp_q  <= spec_sp_q - 2'd1;
          spec_cnt_q <= spec_cnt_q - 3'd1;
        end
      end
    end
  end

  assign pmu_preds_o    = pmu_preds_q;
  assign pmu_mispreds_o = pmu_mispreds_q;

endmodule : mcu_bpu

`default_nettype wire
`endif // MCU_BPU_SV_
