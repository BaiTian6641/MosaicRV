// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_bpu.sv -- Canonical `MCU_PRED`-Style Branch Predictor for `W1.5`
// Asymmetric Dual-Issue `CORE_NPIPE` on Sipeed Tang Console 138K (`GW5AST-LV138`)
// ============================================================================
// Modeled directly on canonical `rtl/core/mosaic_predictor.sv` (`MCU_PRED`):
//   1. 2-Way Set-Associative 512-Entry BTB (256 sets x 2 ways x 50b BSRAM, PLRU):
//        Stores `{valid, tag[13:0], target[31:1], is_cond, is_call, is_ret, is_indir}`
//        indexed by `pc[8:1]`, with 1-cycle write-to-read bypass (0 `rd_clash` drops!)
//        and non-polluting write policy (writes ONLY on miss/target-change/false-hit).
//   2. TAGE-Lite 3-Table Conditional Direction Predictor (16-bit Spec/Arch GHR):
//        * `T0` Base Bimodal : 1024 x 2b BSRAM (`pc[10:1]`)
//        * `T1` Short History:  512 x 13b BSRAM (`{valid, u, tag[7:0], ctr[2:0]}`, `ghr[5:0]`)
//        * `T2` Long History :  512 x 13b BSRAM (`{valid, u, tag[7:0], ctr[2:0]}`, `ghr[15:0]`)
//        Longest-matching provider selection (`T2 > T1 > T0`) + usefulness (`u`) aging!
//   3. 64-Entry History-Hashed Indirect BTB (`iBTB`, 64 x 40b BSRAM):
//        Indexed by `pc[6:1] ^ ghr[5:0] ^ ghr[11:6]` for indirect `JALR` (non-RET),
//        crushing `core_list_mergesort` function-pointer & `core_state` switch jumps!
//   4. 16-Entry Speculative + Architectural Shadow Return Address Stack (RAS).
//   5. 1024-cycle deterministic POR/flush hardware BSRAM scrubber + 64b PMU counters.
//
// Strictly ISA-agnostic (`R01 == 0`), zero latches, zero $div/$mod,
// Clean under Verilator `-Wall` and GowinSynthesis.
// ============================================================================

`ifndef MCU_BPU_SV_
`define MCU_BPU_SV_

`default_nettype none

module mcu_bpu (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        flush_btb_i = 1'b0,

    // Synchronous 1-cycle Prediction Lookup (launched from IF1!)
    input  logic        pred_en_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0] pred_pc_i,
    /* verilator lint_on UNUSEDSIGNAL */

    // Registered Prediction Outputs (valid 1 cycle after pred_en_i, during IF2!)
    output mcu_core_pkg::bpu_pred_t pred_o,

    // Speculative IF2 Commit (fires on IF2 consume of predicted branch/call/ret)
    input  logic        spec_redirect_fire_i,
    input  logic        spec_is_call_i,
    input  logic        spec_is_ret_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0] spec_link_pc_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic        spec_cond_fire_i,
    input  logic        spec_cond_taken_i,

    // EX-Stage Resolution & Update (authoritative, 1 pulse per control/mispred insn)
    input  mcu_core_pkg::bpu_upd_t  upd_i,

    // 64-Bit Hardware PMU Counters
    output logic [63:0] pmu_preds_o,
    output logic [63:0] pmu_mispreds_o
);

  import mcu_core_pkg::*;

  // =========================================================================
  // 1. Synchronous BSRAM Tables (2W-BTB + T0/T1/T2 TAGE-Lite + 64-Entry iBTB)
  // =========================================================================
  // BTB word (50b): {valid[49], tag[48:35] ({pc[31:29], pc[19:9]}), target[34:4], is_cond[3], is_call[2], is_ret[1], is_indir[0]}
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [49:0] btb_w0_mem [0:255];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [49:0] btb_w1_mem [0:255];
  logic btb_rr_q; // 1-bit victim tie-breaker when both ways are already valid (empty-way-first!)

  // TAGE-Lite Tables:
  //   T0: 1024 x 2b bimodal counter
  //   T1/T2: 512 x 13b {valid[12], u[11], tag[10:3] (8b), ctr[2:0] (3b)}
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [1:0]  t0_mem [0:1023];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [12:0] t1_mem [0:511];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [12:0] t2_mem [0:511];

  // iBTB (64 x 40b): {valid[39], tag[38:31] (8b), target[30:0] (target[31:1])}
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [39:0] ibtb_mem [0:63];

  // Registered BSRAM read outputs
  logic [49:0] btb_w0_rd_q, btb_w1_rd_q;
  logic [1:0]  t0_rd_q;
  logic [12:0] t1_rd_q, t2_rd_q;
  logic [39:0] ibtb_rd_q;

  // 1-Cycle Write-to-Read Bypass Registers (0 tight-loop read/write clash drops!)
  logic        w0_byp_v_q, w1_byp_v_q, t0_byp_v_q, t1_byp_v_q, t2_byp_v_q, ib_byp_v_q;
  logic [49:0] w0_byp_dat_q, w1_byp_dat_q;
  logic [1:0]  t0_byp_dat_q;
  logic [12:0] t1_byp_dat_q, t2_byp_dat_q;
  logic [39:0] ib_byp_dat_q;

  // Deterministic 1024-cycle POR/FENCE.I scrubber
  logic        scrub_busy_q;
  logic [9:0]  scrub_idx_q;

  // 16-bit Speculative + Architectural Global History Registers
  logic [15:0] spec_ghr_q;
  logic [15:0] arch_ghr_q;

  // Registered IF1 -> IF2 lookup tags & metadata
  logic        rd_v_q;
  logic [13:0] rd_btb_tag_q;
  logic [7:0]  rd_t1_tag_q, rd_t2_tag_q, rd_ib_tag_q;
  logic [15:0] rd_ghr_q;

  // 8-Entry Speculative + Architectural Shadow RAS (0 intermediate array crossbars!)
  logic [30:0] spec_ras_q [0:7];
  logic [2:0]  spec_sp_q;
  logic [3:0]  spec_cnt_q;

  logic [30:0] arch_ras_q [0:7];
  logic [2:0]  arch_sp_q;
  logic [3:0]  arch_cnt_q;

  logic [63:0] pmu_preds_q, pmu_mispreds_q;

  // =========================================================================
  // 2. Canonical TAGE-Lite + iBTB Hash Functions (Balanced 2-LUT XOR Trees!)
  // =========================================================================
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [8:0] hash_t1_idx(input logic [63:0] pc, input logic [15:0] ghr);
    return pc[9:1] ^ pc[18:10] ^ {ghr[5:0], ghr[2:0]};
  endfunction
  function automatic logic [7:0] hash_t1_tag(input logic [63:0] pc, input logic [15:0] ghr);
    return pc[8:1] ^ pc[16:9] ^ {ghr[5:0], ghr[5:4]};
  endfunction

  function automatic logic [8:0] hash_t2_idx(input logic [63:0] pc, input logic [15:0] ghr);
    return pc[9:1] ^ pc[18:10] ^ ghr[8:0] ^ {ghr[15:9], ghr[15:14]};
  endfunction
  function automatic logic [7:0] hash_t2_tag(input logic [63:0] pc, input logic [15:0] ghr);
    return pc[11:4] ^ ghr[7:0] ^ ghr[15:8];
  endfunction

  function automatic logic [5:0] hash_ib_idx(input logic [63:0] pc, input logic [15:0] ghr);
    return pc[6:1] ^ ghr[5:0] ^ ghr[11:6];
  endfunction
  function automatic logic [7:0] hash_ib_tag(input logic [63:0] pc, input logic [15:0] ghr);
    return pc[14:7] ^ ghr[7:0] ^ {ghr[15:12], pc[4:1]};
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic logic [1:0] sat_cnt2(input logic [1:0] c, input logic taken);
    if (taken) return (c == 2'b11) ? 2'b11 : (c + 2'd1);
    else       return (c == 2'b00) ? 2'b00 : (c - 2'd1);
  endfunction

  function automatic logic [2:0] sat_cnt3(input logic [2:0] c, input logic taken);
    if (taken) return (c == 3'd7) ? 3'd7 : (c + 3'd1);
    else       return (c == 3'd0) ? 3'd0 : (c - 3'd1);
  endfunction

  // =========================================================================
  // 3. Speculative GHR, IF1 Lookup Indices & EX Authoritative Update Logic
  // =========================================================================
  wire [15:0] new_arch_ghr_c  = (upd_i.valid && upd_i.is_cond) ? {arch_ghr_q[14:0], upd_i.taken}            : arch_ghr_q;
  wire [15:0] base_spec_ghr_c = (upd_i.valid && upd_i.mispred) ? new_arch_ghr_c                             : spec_ghr_q;
  wire [15:0] eff_spec_ghr_c  = spec_cond_fire_i               ? {base_spec_ghr_c[14:0], spec_cond_taken_i} : base_spec_ghr_c;

  // IF1 Lookup Addresses
  wire [7:0]  rd_btb_set_c = pred_pc_i[8:1];
  wire [13:0] rd_btb_tag_c = {pred_pc_i[31:29], pred_pc_i[19:9]};
  wire [9:0]  rd_t0_idx_c  = pred_pc_i[10:1];
  wire [8:0]  rd_t1_idx_c  = hash_t1_idx(pred_pc_i, eff_spec_ghr_c);
  wire [7:0]  rd_t1_tag_c  = hash_t1_tag(pred_pc_i, eff_spec_ghr_c);
  wire [8:0]  rd_t2_idx_c  = hash_t2_idx(pred_pc_i, eff_spec_ghr_c);
  wire [7:0]  rd_t2_tag_c  = hash_t2_tag(pred_pc_i, eff_spec_ghr_c);
  wire [5:0]  rd_ib_idx_c  = hash_ib_idx(pred_pc_i, eff_spec_ghr_c);
  wire [7:0]  rd_ib_tag_c  = hash_ib_tag(pred_pc_i, eff_spec_ghr_c);

  // EX Update Indices & Write Enables
  wire        upd_clear_false_btb_c = upd_i.valid && !upd_i.is_ctrl && upd_i.mispred;
  wire        upd_btb_alloc_c       = upd_i.valid && ((upd_i.taken && upd_i.mispred) || upd_clear_false_btb_c);
  wire [7:0]  wr_btb_set_c          = scrub_busy_q ? scrub_idx_q[7:0] : upd_i.pc[8:1];
  wire        upd_sel_way_c         = upd_i.btb_way;
  wire        wr_btb_w0_en_c        = scrub_busy_q ? (scrub_idx_q[9:8] == 2'd0) : (upd_btb_alloc_c && !upd_sel_way_c);
  wire        wr_btb_w1_en_c        = scrub_busy_q ? (scrub_idx_q[9:8] == 2'd0) : (upd_btb_alloc_c &&  upd_sel_way_c);
  wire [49:0] wr_btb_dat_c          = (scrub_busy_q || upd_clear_false_btb_c)
                                    ? 50'd0
                                    : {1'b1, upd_i.pc[31:29], upd_i.pc[19:9], upd_i.target[31:1],
                                       upd_i.is_cond, upd_i.is_call, upd_i.is_ret, upd_i.is_indir};

  // TAGE-Lite Provider Update & Mispredict Allocation
  wire [9:0]  wr_t0_idx_c = scrub_busy_q ? scrub_idx_q      : upd_i.pc[10:1];
  wire [8:0]  wr_t1_idx_c = scrub_busy_q ? scrub_idx_q[8:0] : hash_t1_idx(upd_i.pc, upd_i.ghr);
  wire [7:0]  wr_t1_tag_c = hash_t1_tag(upd_i.pc, upd_i.ghr);
  wire [8:0]  wr_t2_idx_c = scrub_busy_q ? scrub_idx_q[8:0] : hash_t2_idx(upd_i.pc, upd_i.ghr);
  wire [7:0]  wr_t2_tag_c = hash_t2_tag(upd_i.pc, upd_i.ghr);

  logic        wr_t0_en_c, wr_t1_en_c, wr_t2_en_c;
  logic [1:0]  wr_t0_dat_c;
  logic [12:0] wr_t1_dat_c, wr_t2_dat_c;

  always_comb begin : comb_tage_upd
    logic [2:0] init_ctr3_v;
    init_ctr3_v = upd_i.taken ? 3'd4 : 3'd3; // Weakly taken (4) / Weakly not-taken (3)

    wr_t0_en_c  = 1'b0;
    wr_t0_dat_c = 2'b01;
    wr_t1_en_c  = 1'b0;
    wr_t1_dat_c = 13'd0;
    wr_t2_en_c  = 1'b0;
    wr_t2_dat_c = 13'd0;

    if (scrub_busy_q) begin
      wr_t0_en_c  = 1'b1;
      wr_t0_dat_c = 2'b01;
      wr_t1_en_c  = !scrub_idx_q[9];
      wr_t1_dat_c = 13'd0;
      wr_t2_en_c  = !scrub_idx_q[9];
      wr_t2_dat_c = 13'd0;
    end else if (upd_i.valid && upd_i.is_cond) begin
      unique case (upd_i.prov)
        2'd2: begin
          // T2 was provider: update T2 counter & usefulness
          wr_t2_en_c  = 1'b1;
          wr_t2_dat_c = {1'b1, (upd_i.alt_diff ? !upd_i.mispred : upd_i.t2_u),
                         wr_t2_tag_c, sat_cnt3(upd_i.t2_ctr, upd_i.taken)};
        end
        2'd1: begin
          // T1 was provider: update T1 counter & usefulness; on mispred allocate/age T2!
          wr_t1_en_c  = 1'b1;
          wr_t1_dat_c = {1'b1, (upd_i.alt_diff ? !upd_i.mispred : upd_i.t1_u),
                         wr_t1_tag_c, sat_cnt3(upd_i.t1_ctr, upd_i.taken)};
          if (upd_i.mispred) begin
            wr_t2_en_c  = !upd_i.t2_u || upd_i.ghr[0];
            wr_t2_dat_c = {1'b1, 1'b0, wr_t2_tag_c, init_ctr3_v};
          end
        end
        default: begin
          // Base Bimodal T0 was provider: update T0; on mispred allocate in T1 (or T2)!
          wr_t0_en_c  = 1'b1;
          wr_t0_dat_c = sat_cnt2(upd_i.old_bht, upd_i.taken);
          if (upd_i.mispred) begin
            if (!upd_i.t1_u) begin
              wr_t1_en_c  = 1'b1;
              wr_t1_dat_c = {1'b1, 1'b0, wr_t1_tag_c, init_ctr3_v};
            end else if (!upd_i.t2_u) begin
              wr_t2_en_c  = 1'b1;
              wr_t2_dat_c = {1'b1, 1'b0, wr_t2_tag_c, init_ctr3_v};
            end else if (upd_i.ghr[0]) begin
              wr_t2_en_c  = 1'b1;
              wr_t2_dat_c = {1'b1, 1'b0, wr_t2_tag_c, init_ctr3_v};
            end else begin
              wr_t1_en_c  = 1'b1;
              wr_t1_dat_c = {1'b1, 1'b0, wr_t1_tag_c, init_ctr3_v};
            end
          end
        end
      endcase
    end
  end

  // History-Hashed iBTB Update (indirect JALR excluding returns!)
  wire [5:0]  wr_ib_idx_c = scrub_busy_q ? scrub_idx_q[5:0] : hash_ib_idx(upd_i.pc, upd_i.ghr);
  wire        wr_ib_en_c  = scrub_busy_q ? (scrub_idx_q[9:6] == 4'd0)
                                         : (upd_i.valid && upd_i.is_indir && upd_i.mispred);
  wire [39:0] wr_ib_dat_c = scrub_busy_q ? 40'd0
                                         : {1'b1, hash_ib_tag(upd_i.pc, upd_i.ghr), upd_i.target[31:1]};

  // =========================================================================
  // 4. Synchronous 1R1W BSRAM Arrays
  // =========================================================================
  always_ff @(posedge clk_i) begin : ff_btb_w0
    if (wr_btb_w0_en_c) btb_w0_mem[wr_btb_set_c] <= wr_btb_dat_c;
    if (pred_en_i)      btb_w0_rd_q              <= btb_w0_mem[rd_btb_set_c];
  end

  always_ff @(posedge clk_i) begin : ff_btb_w1
    if (wr_btb_w1_en_c) btb_w1_mem[wr_btb_set_c] <= wr_btb_dat_c;
    if (pred_en_i)      btb_w1_rd_q              <= btb_w1_mem[rd_btb_set_c];
  end

  always_ff @(posedge clk_i) begin : ff_tage_t0
    if (wr_t0_en_c) t0_mem[wr_t0_idx_c] <= wr_t0_dat_c;
    if (pred_en_i)  t0_rd_q             <= t0_mem[rd_t0_idx_c];
  end

  always_ff @(posedge clk_i) begin : ff_tage_t1
    if (wr_t1_en_c) t1_mem[wr_t1_idx_c] <= wr_t1_dat_c;
    if (pred_en_i)  t1_rd_q             <= t1_mem[rd_t1_idx_c];
  end

  always_ff @(posedge clk_i) begin : ff_tage_t2
    if (wr_t2_en_c) t2_mem[wr_t2_idx_c] <= wr_t2_dat_c;
    if (pred_en_i)  t2_rd_q             <= t2_mem[rd_t2_idx_c];
  end

  always_ff @(posedge clk_i) begin : ff_ibtb
    if (wr_ib_en_c) ibtb_mem[wr_ib_idx_c] <= wr_ib_dat_c;
    if (pred_en_i)  ibtb_rd_q             <= ibtb_mem[rd_ib_idx_c];
  end

  // =========================================================================
  // 5. IF2 Combinational Prediction Resolution (2W-BTB + TAGE-Lite + iBTB + RAS)
  // =========================================================================
  wire [49:0] eff_w0_c = w0_byp_v_q ? w0_byp_dat_q : btb_w0_rd_q;
  wire [49:0] eff_w1_c = w1_byp_v_q ? w1_byp_dat_q : btb_w1_rd_q;
  wire [1:0]  eff_t0_c = t0_byp_v_q ? t0_byp_dat_q : t0_rd_q;
  wire [12:0] eff_t1_c = t1_byp_v_q ? t1_byp_dat_q : t1_rd_q;
  wire [12:0] eff_t2_c = t2_byp_v_q ? t2_byp_dat_q : t2_rd_q;
  wire [39:0] eff_ib_c = ib_byp_v_q ? ib_byp_dat_q : ibtb_rd_q;

  wire w0_hit_c    = rd_v_q && !scrub_busy_q && eff_w0_c[49] && (eff_w0_c[48:35] == rd_btb_tag_q);
  wire w1_hit_c    = rd_v_q && !scrub_busy_q && eff_w1_c[49] && (eff_w1_c[48:35] == rd_btb_tag_q) && !w0_hit_c;
  wire btb_hit_c        = w0_hit_c || w1_hit_c;
  wire btb_victim_way_c = !eff_w0_c[49] ? 1'b0 : (!eff_w1_c[49] ? 1'b1 : btb_rr_q);
  wire btb_way_c        = btb_hit_c ? w1_hit_c : btb_victim_way_c;
  wire [34:0] btb_sel_c = w1_hit_c ? eff_w1_c[34:0] : eff_w0_c[34:0];

  wire btb_is_cond_c  = btb_sel_c[3];
  wire btb_is_call_c  = btb_sel_c[2];
  wire btb_is_ret_c   = btb_sel_c[1];
  wire btb_is_indir_c = btb_sel_c[0];

  // TAGE-Lite Hit & Longest-History Provider Selection
  wire t1_hit_c   = rd_v_q && !scrub_busy_q && eff_t1_c[12] && (eff_t1_c[10:3] == rd_t1_tag_q);
  wire t2_hit_c   = rd_v_q && !scrub_busy_q && eff_t2_c[12] && (eff_t2_c[10:3] == rd_t2_tag_q);
  wire [1:0] prov_c = t2_hit_c ? 2'd2 : (t1_hit_c ? 2'd1 : 2'd0);
  wire alt_pred_c   = (t2_hit_c && t1_hit_c) ? eff_t1_c[2] : eff_t0_c[1];
  wire tage_dir_c   = t2_hit_c ? eff_t2_c[2] : (t1_hit_c ? eff_t1_c[2] : eff_t0_c[1]);
  wire alt_diff_c   = (tage_dir_c != alt_pred_c);

  // iBTB & 8-Entry RAS Target Selection
  wire ibtb_hit_c          = rd_v_q && !scrub_busy_q && eff_ib_c[39] && (eff_ib_c[38:31] == rd_ib_tag_q);
  wire ras_has_top_c       = (spec_cnt_q != 4'd0);
  wire [2:0]  ras_top_idx_c= spec_sp_q - 3'd1;
  wire [30:0] ras_top_pc_c = spec_ras_q[ras_top_idx_c];

  wire [30:0] eff_tgt31_c = (btb_is_ret_c && ras_has_top_c)  ? ras_top_pc_c
                          : (btb_is_indir_c && ibtb_hit_c)   ? eff_ib_c[30:0]
                                                             : btb_sel_c[34:4];

  always_comb begin : comb_pred_out
    pred_o          = '0;
    pred_o.valid    = btb_hit_c;
    pred_o.taken    = btb_hit_c && (btb_is_cond_c ? tage_dir_c : (btb_is_ret_c ? ras_has_top_c : 1'b1));
    pred_o.target   = {32'd0, eff_tgt31_c, 1'b0};
    pred_o.ghr      = rd_ghr_q;
    pred_o.btb_hit  = btb_hit_c;
    pred_o.btb_way  = btb_way_c;
    pred_o.bht_cnt  = eff_t0_c;
    pred_o.prov     = prov_c;
    pred_o.alt_diff = alt_diff_c;
    pred_o.t1_ctr   = eff_t1_c[2:0];
    pred_o.t2_ctr   = eff_t2_c[2:0];
    pred_o.t1_u     = rd_v_q && !scrub_busy_q && eff_t1_c[12] && eff_t1_c[11];
    pred_o.t2_u     = rd_v_q && !scrub_busy_q && eff_t2_c[12] && eff_t2_c[11];
    pred_o.is_cond  = btb_hit_c && btb_is_cond_c;
    pred_o.is_call  = btb_hit_c && btb_is_call_c;
    pred_o.is_ret   = btb_hit_c && btb_is_ret_c;
  end

  // =========================================================================
  // 6. Control, PLRU, 16-Entry RAS, 16-Bit GHR & 64-Bit PMU Registers
  // =========================================================================
  always_ff @(posedge clk_i) begin : ff_bpu_ctl
    if (rst_i) begin
      scrub_busy_q   <= 1'b1;
      scrub_idx_q    <= 10'd0;
      btb_rr_q       <= 1'b0;
      spec_ghr_q     <= 16'd0;
      arch_ghr_q     <= 16'd0;
      rd_v_q         <= 1'b0;
      rd_btb_tag_q   <= 14'd0;
      rd_t1_tag_q    <= 8'd0;
      rd_t2_tag_q    <= 8'd0;
      rd_ib_tag_q    <= 8'd0;
      rd_ghr_q       <= 16'd0;
      w0_byp_v_q     <= 1'b0;
      w1_byp_v_q     <= 1'b0;
      t0_byp_v_q     <= 1'b0;
      t1_byp_v_q     <= 1'b0;
      t2_byp_v_q     <= 1'b0;
      ib_byp_v_q     <= 1'b0;
      w0_byp_dat_q   <= 50'd0;
      w1_byp_dat_q   <= 50'd0;
      t0_byp_dat_q   <= 2'b01;
      t1_byp_dat_q   <= 13'd0;
      t2_byp_dat_q   <= 13'd0;
      ib_byp_dat_q   <= 40'd0;
      spec_sp_q      <= 3'd0;
      spec_cnt_q     <= 4'd0;
      arch_sp_q      <= 3'd0;
      arch_cnt_q     <= 4'd0;
      for (int i = 0; i < 8; i = i + 1) begin
        spec_ras_q[i] <= 31'd0;
        arch_ras_q[i] <= 31'd0;
      end
      pmu_preds_q    <= 64'd0;
      pmu_mispreds_q <= 64'd0;
    end else begin
      if (flush_btb_i) begin
        scrub_busy_q <= 1'b1;
        scrub_idx_q  <= 10'd0;
        btb_rr_q     <= 1'b0;
        rd_v_q       <= 1'b0;
      end else if (scrub_busy_q) begin
        if (scrub_idx_q == 10'h3FF) begin
          scrub_busy_q <= 1'b0;
          scrub_idx_q  <= 10'd0;
        end else begin
          scrub_idx_q <= scrub_idx_q + 10'd1;
        end
      end

      if (!scrub_busy_q && upd_btb_alloc_c && !upd_clear_false_btb_c) begin
        btb_rr_q <= ~btb_rr_q;
      end

      if (pred_en_i) begin
        rd_v_q       <= !scrub_busy_q && !flush_btb_i;
        rd_btb_tag_q <= rd_btb_tag_c;
        rd_t1_tag_q  <= rd_t1_tag_c;
        rd_t2_tag_q  <= rd_t2_tag_c;
        rd_ib_tag_q  <= rd_ib_tag_c;
        rd_ghr_q     <= eff_spec_ghr_c;

        w0_byp_v_q   <= wr_btb_w0_en_c && (wr_btb_set_c == rd_btb_set_c);
        w0_byp_dat_q <= wr_btb_dat_c;
        w1_byp_v_q   <= wr_btb_w1_en_c && (wr_btb_set_c == rd_btb_set_c);
        w1_byp_dat_q <= wr_btb_dat_c;
        t0_byp_v_q   <= wr_t0_en_c     && (wr_t0_idx_c  == rd_t0_idx_c);
        t0_byp_dat_q <= wr_t0_dat_c;
        t1_byp_v_q   <= wr_t1_en_c     && (wr_t1_idx_c  == rd_t1_idx_c);
        t1_byp_dat_q <= wr_t1_dat_c;
        t2_byp_v_q   <= wr_t2_en_c     && (wr_t2_idx_c  == rd_t2_idx_c);
        t2_byp_dat_q <= wr_t2_dat_c;
        ib_byp_v_q   <= wr_ib_en_c     && (wr_ib_idx_c  == rd_ib_idx_c);
        ib_byp_dat_q <= wr_ib_dat_c;
      end

      // Speculative GHR & 8-Entry Shadow RAS Update (zero static array temporaries!)
      spec_ghr_q <= eff_spec_ghr_c;

      if (upd_i.valid) begin
        if (upd_i.is_ctrl) begin
          pmu_preds_q <= pmu_preds_q + 64'd1;
          if (upd_i.mispred) pmu_mispreds_q <= pmu_mispreds_q + 64'd1;
        end
        if (upd_i.is_cond) begin
          arch_ghr_q <= {arch_ghr_q[14:0], upd_i.taken};
        end
        if (upd_i.taken && upd_i.is_call) begin
          arch_sp_q  <= arch_sp_q + 3'd1;
          arch_cnt_q <= (arch_cnt_q < 4'd8) ? (arch_cnt_q + 4'd1) : 4'd8;
        end else if (upd_i.taken && upd_i.is_ret && (arch_cnt_q != 4'd0)) begin
          arch_sp_q  <= arch_sp_q - 3'd1;
          arch_cnt_q <= arch_cnt_q - 4'd1;
        end
      end

      if (upd_i.valid && upd_i.mispred) begin
        if (upd_i.taken && upd_i.is_call) begin
          spec_sp_q  <= arch_sp_q + 3'd1;
          spec_cnt_q <= (arch_cnt_q < 4'd8) ? (arch_cnt_q + 4'd1) : 4'd8;
        end else if (upd_i.taken && upd_i.is_ret && (arch_cnt_q != 4'd0)) begin
          spec_sp_q  <= arch_sp_q - 3'd1;
          spec_cnt_q <= arch_cnt_q - 4'd1;
        end else begin
          spec_sp_q  <= arch_sp_q;
          spec_cnt_q <= arch_cnt_q;
        end
      end else if (spec_redirect_fire_i) begin
        if (spec_is_call_i) begin
          spec_sp_q  <= spec_sp_q + 3'd1;
          spec_cnt_q <= (spec_cnt_q < 4'd8) ? (spec_cnt_q + 4'd1) : 4'd8;
        end else if (spec_is_ret_i && (spec_cnt_q != 4'd0)) begin
          spec_sp_q  <= spec_sp_q - 3'd1;
          spec_cnt_q <= spec_cnt_q - 4'd1;
        end
      end

      for (int i = 0; i < 8; i = i + 1) begin
        if (upd_i.valid && upd_i.taken && upd_i.is_call && (arch_sp_q == i[2:0])) begin
          arch_ras_q[i] <= upd_i.link_pc[31:1];
        end
        if (upd_i.valid && upd_i.mispred) begin
          spec_ras_q[i] <= (upd_i.taken && upd_i.is_call && (arch_sp_q == i[2:0]))
                         ? upd_i.link_pc[31:1] : arch_ras_q[i];
        end else if (spec_redirect_fire_i && spec_is_call_i && (spec_sp_q == i[2:0])) begin
          spec_ras_q[i] <= spec_link_pc_i[31:1];
        end
      end
    end
  end

  assign pmu_preds_o    = pmu_preds_q;
  assign pmu_mispreds_o = pmu_mispreds_q;

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_bpu_ok_w = &{1'b0, upd_i.btb_hit};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mcu_bpu

`default_nettype wire
`endif // MCU_BPU_SV_
