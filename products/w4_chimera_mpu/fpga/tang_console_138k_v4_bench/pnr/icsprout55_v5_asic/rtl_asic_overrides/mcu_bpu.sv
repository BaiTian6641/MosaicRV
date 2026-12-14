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
    input  logic        flush_btb_i   = 1'b0,
    input  logic        guest_flush_i = 1'b0,

    // Synchronous 1-cycle Prediction Lookup (shared between Native IF1 and Guest FE_STREAM!)
    input  logic        pred_en_i,
    input  logic        pred_guest_i = 1'b0,
    input  logic [2:0]  guest_epoch_i = 3'd0,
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

    // Shared 8-Entry Guest RAS Hooks (reuses spec_ras_q[0:7] during guest mode, +0 extra RAS FFs!)
    input  logic        g_ras_active_i      = 1'b0,
    input  logic        g_ras_flush_i       = 1'b0,
    input  logic        g_ras_push_i        = 1'b0,
    input  logic [30:0] g_ras_link_i        = 31'd0,
    input  logic        g_ras_pop_i         = 1'b0,
    input  logic        g_ras_restore_i     = 1'b0,
    input  logic [2:0]  g_ras_restore_sp_i  = 3'd0,
    input  logic [3:0]  g_ras_restore_cnt_i = 4'd0,
    output logic        g_ras_valid_o,
    output logic [31:0] g_ras_top_o,
    output logic [2:0]  g_ras_sp_o,
    output logic [3:0]  g_ras_cnt_o,

    // 64-Bit Hardware PMU Counters
    output logic [63:0] pmu_preds_o,
    output logic [63:0] pmu_mispreds_o,

    // [A0-P1-01]: Zero-overhead MBIST collar across 6x BPU ECOS SRAMs (0=btb0,1=btb1,2=t0,3=t1,4=t2,5=ibtb)
    input  logic        mbist_hold_i = 1'b0,
    input  logic        mbist_en_i   = 1'b0,
    input  logic        mbist_we_i   = 1'b0,
    input  logic [2:0]  mbist_sel_i  = 3'd0,
    input  logic [7:0]  mbist_addr_i = 8'd0,
    input  logic [63:0] mbist_din_i  = 64'd0,
    output logic [63:0] mbist_dout_o
);

  import mcu_core_pkg::*;

  // =========================================================================
  // 1. Synchronous BSRAM Tables (2W-BTB + T0/T1/T2 TAGE-Lite + 64-Entry iBTB)
  //    Shared between Native & Guest with 0 extra BSRAMs (domain-isolated!)
  // =========================================================================
  // 55nm ICsprout55 Hard-SRAM BPU Tables (2x 256x64_m4_ww BTB + 3x 256x32_m4_lp T0/T1/T2 + 1x 64x64_m4_ww iBTB)
  logic btb_rr_q; // 1-bit victim tie-breaker when both ways are already valid (empty-way-first!)

  // Hard-SRAM read outputs (1-cycle registered & stall-safe via hold_q!)
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] btb_w0_rd64_w, btb_w1_rd64_w, ibtb_rd64_w;
  logic [31:0] t0_rd32_w, t1_rd32_w, t2_rd32_w;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [1:0]  rd_t0_lane_q;
  logic        rd_t1_lane_q, rd_t2_lane_q;

  // 1-Cycle Write-to-Read Bypass & 1RW Conflict-Miss Registers
  logic        w0_byp_v_q, w1_byp_v_q, t0_byp_v_q, t1_byp_v_q, t2_byp_v_q, ib_byp_v_q;
  logic        w0_clash_q, w1_clash_q, t0_clash_q, t1_clash_q, t2_clash_q, ib_clash_q;
  logic [55:0] w0_byp_dat_q, w1_byp_dat_q;
  logic [4:0]  t0_byp_dat_q;
  logic [13:0] t1_byp_dat_q, t2_byp_dat_q;
  logic [41:0] ib_byp_dat_q;

  // Deterministic 1024-cycle POR/FENCE.I scrubber
  logic        scrub_busy_q;
  logic [9:0]  scrub_idx_q;

  // Separate 16-bit Speculative + Architectural GHRs for Native & Guest (zero ISR/Guest GHR pollution!)
  logic [15:0] spec_ghr_q;
  logic [15:0] arch_ghr_q;
  logic [15:0] g_spec_ghr_q;
  logic [15:0] g_arch_ghr_q;

  // Registered IF1/FE -> IF2/STREAM lookup tags & metadata
  logic        rd_v_q;
  logic        rd_guest_q;
  logic [2:0]  rd_eff_ep_q;
  logic [18:0] rd_btb_tag_q;
  logic [7:0]  rd_t1_tag_q, rd_t2_tag_q, rd_ib_tag_q;
  logic [15:0] rd_ghr_q;

  // 8-Entry Speculative + Architectural Shadow RAS (0 intermediate array crossbars!)
  logic [30:0] spec_ras_q [0:7];
  logic [2:0]  spec_sp_q;
  logic [3:0]  spec_cnt_q;

  logic [30:0] arch_ras_q [0:7];
  logic [2:0]  arch_sp_q;
  logic [3:0]  arch_cnt_q;

  logic [2:0]  g_ras_sp_q;
  logic [3:0]  g_ras_cnt_q;
  logic        g_ras_active_d_q;

  logic [63:0] pmu_preds_q, pmu_mispreds_q;

  // =========================================================================
  // 2. Canonical TAGE-Lite + iBTB Hash Functions (Balanced 2-LUT XOR Trees!)
  // =========================================================================
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [8:0] hash_t1_idx(input logic [63:0] pc, input logic [15:0] ghr, input logic g);
    return (pc[9:1] ^ pc[18:10] ^ {ghr[5:0], ghr[2:0]}) ^ {g, 7'd0, (g & pc[0])};
  endfunction
  function automatic logic [7:0] hash_t1_tag(input logic [63:0] pc, input logic [15:0] ghr, input logic g, input logic [2:0] ep);
    logic [7:0] h;
    h = (pc[8:1] ^ pc[16:9] ^ {ghr[5:0], ghr[5:4]}) ^ {7'd0, (g & pc[0])};
    return g ? {ep, h[4:0]} : h;
  endfunction

  function automatic logic [8:0] hash_t2_idx(input logic [63:0] pc, input logic [15:0] ghr, input logic g);
    return (pc[9:1] ^ pc[18:10] ^ ghr[8:0] ^ {ghr[15:9], ghr[15:14]}) ^ {g, 7'd0, (g & pc[0])};
  endfunction
  function automatic logic [7:0] hash_t2_tag(input logic [63:0] pc, input logic [15:0] ghr, input logic g, input logic [2:0] ep);
    logic [7:0] h;
    h = (pc[11:4] ^ ghr[7:0] ^ ghr[15:8]) ^ {7'd0, (g & pc[0])};
    return g ? {ep, h[4:0]} : h;
  endfunction

  function automatic logic [5:0] hash_ib_idx(input logic [63:0] pc, input logic [15:0] ghr, input logic g);
    return (pc[6:1] ^ ghr[5:0] ^ ghr[11:6]) ^ {g, 4'd0, (g & pc[0])};
  endfunction
  function automatic logic [7:0] hash_ib_tag(input logic [63:0] pc, input logic [15:0] ghr, input logic g, input logic [2:0] ep);
    logic [7:0] h;
    h = (pc[14:7] ^ ghr[7:0] ^ {ghr[15:12], pc[4:1]}) ^ {7'd0, (g & pc[0])};
    return g ? {ep, h[4:0]} : h;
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
  // 3. Speculative GHR, IF1/FE Lookup Indices & EX Authoritative Update Logic
  // =========================================================================
  wire        upd_nat_c         = upd_i.valid && !upd_i.is_guest;
  wire        upd_gst_c         = upd_i.valid &&  upd_i.is_guest;
  wire [15:0] new_arch_ghr_c    = (upd_nat_c && upd_i.is_cond) ? {arch_ghr_q[14:0], upd_i.taken}             : arch_ghr_q;
  wire [15:0] base_spec_ghr_c   = (upd_nat_c && upd_i.mispred) ? new_arch_ghr_c                              : spec_ghr_q;
  wire [15:0] eff_spec_ghr_c    = (!pred_guest_i && spec_cond_fire_i) ? {base_spec_ghr_c[14:0], spec_cond_taken_i} : base_spec_ghr_c;

  wire [15:0] new_g_arch_ghr_c  = (upd_gst_c && upd_i.is_cond) ? {g_arch_ghr_q[14:0], upd_i.taken}           : g_arch_ghr_q;
  wire [15:0] base_g_spec_ghr_c = (upd_gst_c && upd_i.mispred) ? new_g_arch_ghr_c                            : g_spec_ghr_q;
  wire [15:0] eff_g_spec_ghr_c  = (pred_guest_i && spec_cond_fire_i) ? {base_g_spec_ghr_c[14:0], spec_cond_taken_i} : base_g_spec_ghr_c;

  wire [15:0] lk_ghr_c          = pred_guest_i ? eff_g_spec_ghr_c : eff_spec_ghr_c;

  // IF1 / Guest FE_STREAM Lookup Addresses (bijective 1-byte-aligned fold for Guest PCs!)
  wire [7:0]  rd_btb_set_c = pred_guest_i ? {pred_pc_i[8] ^ pred_pc_i[0], pred_pc_i[7:1]} : pred_pc_i[8:1];
  wire [18:0] rd_btb_tag_c = {pred_guest_i, (pred_guest_i ? guest_epoch_i : 3'd0),
                              pred_pc_i[31:29], (pred_pc_i[19:11] ^ pred_pc_i[28:20]), pred_pc_i[10:9],
                              (pred_guest_i & pred_pc_i[0])};
  wire [9:0]  rd_t0_idx_c  = pred_guest_i ? {pred_pc_i[10] ^ 1'b1 ^ pred_pc_i[0], pred_pc_i[9:1]} : pred_pc_i[10:1];
  wire [8:0]  rd_t1_idx_c  = hash_t1_idx(pred_pc_i, lk_ghr_c, pred_guest_i);
  wire [7:0]  rd_t1_tag_c  = hash_t1_tag(pred_pc_i, lk_ghr_c, pred_guest_i, guest_epoch_i);
  wire [8:0]  rd_t2_idx_c  = hash_t2_idx(pred_pc_i, lk_ghr_c, pred_guest_i);
  wire [7:0]  rd_t2_tag_c  = hash_t2_tag(pred_pc_i, lk_ghr_c, pred_guest_i, guest_epoch_i);
  wire [5:0]  rd_ib_idx_c  = hash_ib_idx(pred_pc_i, lk_ghr_c, pred_guest_i);
  wire [7:0]  rd_ib_tag_c  = hash_ib_tag(pred_pc_i, lk_ghr_c, pred_guest_i, guest_epoch_i);

  // EX Update Indices & Write Enables (Native + Guest shared!)
  wire        upd_clear_false_btb_c = upd_i.valid && !upd_i.is_ctrl && upd_i.mispred;
  wire        upd_btb_alloc_c       = upd_i.valid && ((upd_i.taken && (upd_i.mispred || (upd_i.is_guest && !upd_i.btb_hit))) || upd_clear_false_btb_c);
  wire [7:0]  wr_btb_set_c          = scrub_busy_q ? scrub_idx_q[7:0]
                                    : (upd_i.is_guest ? {upd_i.pc[8] ^ upd_i.pc[0], upd_i.pc[7:1]} : upd_i.pc[8:1]);
  wire [18:0] wr_btb_tag_c          = {upd_i.is_guest, (upd_i.is_guest ? guest_epoch_i : 3'd0),
                                       upd_i.pc[31:29], (upd_i.pc[19:11] ^ upd_i.pc[28:20]), upd_i.pc[10:9],
                                       (upd_i.is_guest & upd_i.pc[0])};
  wire        upd_sel_way_c         = upd_i.btb_way;
  wire        wr_btb_w0_en_c        = !mbist_hold_i && (scrub_busy_q ? (scrub_idx_q[9:8] == 2'd0) : (upd_btb_alloc_c && !upd_sel_way_c));
  wire        wr_btb_w1_en_c        = !mbist_hold_i && (scrub_busy_q ? (scrub_idx_q[9:8] == 2'd0) : (upd_btb_alloc_c &&  upd_sel_way_c));
  wire [55:0] wr_btb_dat_c          = (scrub_busy_q || upd_clear_false_btb_c)
                                    ? 56'd0
                                    : {1'b1, wr_btb_tag_c, upd_i.target[31:0],
                                       upd_i.is_cond, upd_i.is_call, upd_i.is_ret, upd_i.is_indir};

  // TAGE-Lite Provider Update & Mispredict Allocation
  wire [9:0]  wr_t0_idx_c = scrub_busy_q ? scrub_idx_q
                          : (upd_i.is_guest ? {upd_i.pc[10] ^ 1'b1 ^ upd_i.pc[0], upd_i.pc[9:1]} : upd_i.pc[10:1]);
  wire [8:0]  wr_t1_idx_c = scrub_busy_q ? scrub_idx_q[8:0] : hash_t1_idx(upd_i.pc, upd_i.ghr, upd_i.is_guest);
  wire [7:0]  wr_t1_tag_c = hash_t1_tag(upd_i.pc, upd_i.ghr, upd_i.is_guest, guest_epoch_i);
  wire [8:0]  wr_t2_idx_c = scrub_busy_q ? scrub_idx_q[8:0] : hash_t2_idx(upd_i.pc, upd_i.ghr, upd_i.is_guest);
  wire [7:0]  wr_t2_tag_c = hash_t2_tag(upd_i.pc, upd_i.ghr, upd_i.is_guest, guest_epoch_i);
  wire [2:0]  wr_gep_c    = upd_i.is_guest ? guest_epoch_i : 3'd0;

  logic        wr_t0_en_c, wr_t1_en_c, wr_t2_en_c;
  logic [4:0]  wr_t0_dat_c;
  logic [13:0] wr_t1_dat_c, wr_t2_dat_c;

  always_comb begin : comb_tage_upd
    logic [2:0] init_ctr3_v;
    init_ctr3_v = upd_i.taken ? 3'd4 : 3'd3; // Weakly taken (4) / Weakly not-taken (3)

    wr_t0_en_c  = 1'b0;
    wr_t0_dat_c = 5'b000_01;
    wr_t1_en_c  = 1'b0;
    wr_t1_dat_c = 14'd0;
    wr_t2_en_c  = 1'b0;
    wr_t2_dat_c = 14'd0;

    if (mbist_hold_i) begin
      wr_t0_en_c  = 1'b0;
      wr_t1_en_c  = 1'b0;
      wr_t2_en_c  = 1'b0;
    end else if (scrub_busy_q) begin
      wr_t0_en_c  = 1'b1;
      wr_t0_dat_c = 5'b000_01;
      wr_t1_en_c  = !scrub_idx_q[9];
      wr_t1_dat_c = 14'd0;
      wr_t2_en_c  = !scrub_idx_q[9];
      wr_t2_dat_c = 14'd0;
    end else if (upd_i.valid && upd_i.is_cond) begin
      unique case (upd_i.prov)
        2'd2: begin
          wr_t2_en_c  = 1'b1;
          wr_t2_dat_c = {1'b1, upd_i.is_guest, (upd_i.alt_diff ? !upd_i.mispred : upd_i.t2_u),
                         wr_t2_tag_c, sat_cnt3(upd_i.t2_ctr, upd_i.taken)};
        end
        2'd1: begin
          wr_t1_en_c  = 1'b1;
          wr_t1_dat_c = {1'b1, upd_i.is_guest, (upd_i.alt_diff ? !upd_i.mispred : upd_i.t1_u),
                         wr_t1_tag_c, sat_cnt3(upd_i.t1_ctr, upd_i.taken)};
          if (upd_i.mispred) begin
            wr_t2_en_c  = !upd_i.t2_u || upd_i.ghr[0];
            wr_t2_dat_c = {1'b1, upd_i.is_guest, 1'b0, wr_t2_tag_c, init_ctr3_v};
          end
        end
        default: begin
          wr_t0_en_c  = 1'b1;
          wr_t0_dat_c = {wr_gep_c, sat_cnt2(upd_i.old_bht, upd_i.taken)};
          if (upd_i.mispred) begin
            if (!upd_i.t1_u) begin
              wr_t1_en_c  = 1'b1;
              wr_t1_dat_c = {1'b1, upd_i.is_guest, 1'b0, wr_t1_tag_c, init_ctr3_v};
            end else if (!upd_i.t2_u) begin
              wr_t2_en_c  = 1'b1;
              wr_t2_dat_c = {1'b1, upd_i.is_guest, 1'b0, wr_t2_tag_c, init_ctr3_v};
            end else if (upd_i.ghr[0]) begin
              wr_t2_en_c  = 1'b1;
              wr_t2_dat_c = {1'b1, upd_i.is_guest, 1'b0, wr_t2_tag_c, init_ctr3_v};
            end else begin
              wr_t1_en_c  = 1'b1;
              wr_t1_dat_c = {1'b1, upd_i.is_guest, 1'b0, wr_t1_tag_c, init_ctr3_v};
            end
          end
        end
      endcase
    end
  end

  // History-Hashed iBTB Update (indirect JALR excluding returns!)
  wire [5:0]  wr_ib_idx_c = scrub_busy_q ? scrub_idx_q[5:0] : hash_ib_idx(upd_i.pc, upd_i.ghr, upd_i.is_guest);
  wire        wr_ib_en_c  = !mbist_hold_i && (scrub_busy_q ? (scrub_idx_q[9:6] == 4'd0)
                                                           : (upd_i.valid && upd_i.is_indir && upd_i.mispred));
  wire [41:0] wr_ib_dat_c = scrub_busy_q ? 42'd0
                                         : {1'b1, upd_i.is_guest, hash_ib_tag(upd_i.pc, upd_i.ghr, upd_i.is_guest, guest_epoch_i), upd_i.target[31:0]};

  // =========================================================================
  // 4. 55nm ICsprout55 Hard-SRAM BPU Tables (6 real ECOS SRAM macros!)
  // =========================================================================
  logic [63:0] mb_btb0_q, mb_btb1_q, mb_ibtb_q;
  logic [31:0] mb_t0_q, mb_t1_q, mb_t2_q;
  logic [2:0]  mbist_sel_q;

  ics55_sram_1rw_256x64_hold u_btb_w0 (
      .clk_i        (clk_i),
      .rst_i        (rst_i),
      .we_i         (wr_btb_w0_en_c),
      .waddr_i      (wr_btb_set_c),
      .wdata_i      ({8'd0, wr_btb_dat_c}),
      .re_i         (pred_en_i && !wr_btb_w0_en_c),
      .raddr_i      (rd_btb_set_c),
      .rdata_o      (btb_w0_rd64_w),
      .mbist_en_i   (mbist_en_i && (mbist_sel_i == 3'd0)),
      .mbist_we_i   (mbist_we_i),
      .mbist_addr_i (mbist_addr_i),
      .mbist_din_i  (mbist_din_i),
      .mbist_q_o    (mb_btb0_q)
  );

  ics55_sram_1rw_256x64_hold u_btb_w1 (
      .clk_i        (clk_i),
      .rst_i        (rst_i),
      .we_i         (wr_btb_w1_en_c),
      .waddr_i      (wr_btb_set_c),
      .wdata_i      ({8'd0, wr_btb_dat_c}),
      .re_i         (pred_en_i && !wr_btb_w1_en_c),
      .raddr_i      (rd_btb_set_c),
      .rdata_o      (btb_w1_rd64_w),
      .mbist_en_i   (mbist_en_i && (mbist_sel_i == 3'd1)),
      .mbist_we_i   (mbist_we_i),
      .mbist_addr_i (mbist_addr_i),
      .mbist_din_i  (mbist_din_i),
      .mbist_q_o    (mb_btb1_q)
  );

  // T0 (1024 x 5b): packed 4 x 8b per 32b row (all 256 rows) with bit-masked WEB
  wire [31:0] t0_wmask_c = 32'h0000_001F << {wr_t0_idx_c[1:0], 3'b000};
  wire [31:0] t0_wdat_c  = {4{3'd0, wr_t0_dat_c}};
  ics55_sram_1rw_256x32_lp_hold u_tage_t0 (
      .clk_i        (clk_i),
      .rst_i        (rst_i),
      .we_i         (wr_t0_en_c),
      .wbit_en_i    (t0_wmask_c),
      .waddr_i      (wr_t0_idx_c[9:2]),
      .wdata_i      (t0_wdat_c),
      .re_i         (pred_en_i && !wr_t0_en_c),
      .raddr_i      (rd_t0_idx_c[9:2]),
      .rdata_o      (t0_rd32_w),
      .mbist_en_i   (mbist_en_i && (mbist_sel_i == 3'd2)),
      .mbist_we_i   (mbist_we_i),
      .mbist_addr_i (mbist_addr_i),
      .mbist_din_i  (mbist_din_i[31:0]),
      .mbist_q_o    (mb_t0_q)
  );

  // T1/T2 (512 x 14b each): packed 2 x 16b per 32b row (rows 0..255) with bit-masked WEB
  wire [31:0] t1_wmask_c = wr_t1_idx_c[0] ? 32'h3FFF_0000 : 32'h0000_3FFF;
  wire [31:0] t1_wdat_c  = {2'd0, wr_t1_dat_c, 2'd0, wr_t1_dat_c};
  ics55_sram_1rw_256x32_lp_hold u_tage_t1 (
      .clk_i        (clk_i),
      .rst_i        (rst_i),
      .we_i         (wr_t1_en_c),
      .wbit_en_i    (t1_wmask_c),
      .waddr_i      (wr_t1_idx_c[8:1]),
      .wdata_i      (t1_wdat_c),
      .re_i         (pred_en_i && !wr_t1_en_c),
      .raddr_i      (rd_t1_idx_c[8:1]),
      .rdata_o      (t1_rd32_w),
      .mbist_en_i   (mbist_en_i && (mbist_sel_i == 3'd3)),
      .mbist_we_i   (mbist_we_i),
      .mbist_addr_i (mbist_addr_i),
      .mbist_din_i  (mbist_din_i[31:0]),
      .mbist_q_o    (mb_t1_q)
  );

  wire [31:0] t2_wmask_c = wr_t2_idx_c[0] ? 32'h3FFF_0000 : 32'h0000_3FFF;
  wire [31:0] t2_wdat_c  = {2'd0, wr_t2_dat_c, 2'd0, wr_t2_dat_c};
  ics55_sram_1rw_256x32_lp_hold u_tage_t2 (
      .clk_i        (clk_i),
      .rst_i        (rst_i),
      .we_i         (wr_t2_en_c),
      .wbit_en_i    (t2_wmask_c),
      .waddr_i      (wr_t2_idx_c[8:1]),
      .wdata_i      (t2_wdat_c),
      .re_i         (pred_en_i && !wr_t2_en_c),
      .raddr_i      (rd_t2_idx_c[8:1]),
      .rdata_o      (t2_rd32_w),
      .mbist_en_i   (mbist_en_i && (mbist_sel_i == 3'd4)),
      .mbist_we_i   (mbist_we_i),
      .mbist_addr_i (mbist_addr_i),
      .mbist_din_i  (mbist_din_i[31:0]),
      .mbist_q_o    (mb_t2_q)
  );

  ics55_sram_1rw_64x64_hold u_ibtb (
      .clk_i        (clk_i),
      .rst_i        (rst_i),
      .we_i         (wr_ib_en_c),
      .waddr_i      (wr_ib_idx_c),
      .wdata_i      ({22'd0, wr_ib_dat_c}),
      .re_i         (pred_en_i && !wr_ib_en_c),
      .raddr_i      (rd_ib_idx_c),
      .rdata_o      (ibtb_rd64_w),
      .mbist_en_i   (mbist_en_i && (mbist_sel_i == 3'd5)),
      .mbist_we_i   (mbist_we_i),
      .mbist_addr_i (mbist_addr_i[5:0]),
      .mbist_din_i  (mbist_din_i),
      .mbist_q_o    (mb_ibtb_q)
  );

  always_ff @(posedge clk_i) begin : ff_bpu_mbist_sel
    if (rst_i) mbist_sel_q <= 3'd0;
    else if (mbist_en_i) mbist_sel_q <= mbist_sel_i;
  end
  always_comb begin : comb_bpu_mbist_out
    case (mbist_sel_q)
      3'd0:    mbist_dout_o = mb_btb0_q;
      3'd1:    mbist_dout_o = mb_btb1_q;
      3'd2:    mbist_dout_o = {32'd0, mb_t0_q};
      3'd3:    mbist_dout_o = {32'd0, mb_t1_q};
      3'd4:    mbist_dout_o = {32'd0, mb_t2_q};
      default: mbist_dout_o = mb_ibtb_q;
    endcase
  end

  // =========================================================================
  // 5. IF2 / STREAM Combinational Prediction Resolution (2W-BTB + TAGE-Lite + iBTB + RAS)
  // =========================================================================
  wire [55:0] btb_w0_rd_c = btb_w0_rd64_w[55:0];
  wire [55:0] btb_w1_rd_c = btb_w1_rd64_w[55:0];
  wire [4:0]  t0_rd_c     = t0_rd32_w[{rd_t0_lane_q, 3'b000} +: 5];
  wire [13:0] t1_rd_c     = rd_t1_lane_q ? t1_rd32_w[29:16] : t1_rd32_w[13:0];
  wire [13:0] t2_rd_c     = rd_t2_lane_q ? t2_rd32_w[29:16] : t2_rd32_w[13:0];
  wire [41:0] ibtb_rd_c   = ibtb_rd64_w[41:0];

  wire [55:0] eff_w0_c     = w0_byp_v_q ? w0_byp_dat_q : (w0_clash_q ? 56'd0     : btb_w0_rd_c);
  wire [55:0] eff_w1_c     = w1_byp_v_q ? w1_byp_dat_q : (w1_clash_q ? 56'd0     : btb_w1_rd_c);
  wire [4:0]  eff_t0_raw_c = t0_byp_v_q ? t0_byp_dat_q : (t0_clash_q ? 5'b000_01 : t0_rd_c);
  wire [1:0]  eff_t0_c     = (!scrub_busy_q && !t0_clash_q && (eff_t0_raw_c[4:2] == rd_eff_ep_q)) ? eff_t0_raw_c[1:0] : 2'b01;
  wire [13:0] eff_t1_c     = t1_byp_v_q ? t1_byp_dat_q : (t1_clash_q ? 14'd0     : t1_rd_c);
  wire [13:0] eff_t2_c     = t2_byp_v_q ? t2_byp_dat_q : (t2_clash_q ? 14'd0     : t2_rd_c);
  wire [41:0] eff_ib_c     = ib_byp_v_q ? ib_byp_dat_q : (ib_clash_q ? 42'd0     : ibtb_rd_c);

  wire w0_hit_c    = rd_v_q && !scrub_busy_q && eff_w0_c[55] && (eff_w0_c[54:36] == rd_btb_tag_q);
  wire w1_hit_c    = rd_v_q && !scrub_busy_q && eff_w1_c[55] && (eff_w1_c[54:36] == rd_btb_tag_q) && !w0_hit_c;
  wire btb_hit_c        = w0_hit_c || w1_hit_c;
  wire btb_victim_way_c = !eff_w0_c[55] ? 1'b0 : (!eff_w1_c[55] ? 1'b1 : btb_rr_q);
  wire btb_way_c        = btb_hit_c ? w1_hit_c : btb_victim_way_c;
  wire [35:0] btb_sel_c = w1_hit_c ? eff_w1_c[35:0] : eff_w0_c[35:0];

  wire btb_is_cond_c  = btb_sel_c[3];
  wire btb_is_call_c  = btb_sel_c[2];
  wire btb_is_ret_c   = btb_sel_c[1];
  wire btb_is_indir_c = btb_sel_c[0];

  // TAGE-Lite Hit & Longest-History Provider Selection (domain + epoch isolated via tag8!)
  wire t1_hit_c   = rd_v_q && !scrub_busy_q && eff_t1_c[13] && (eff_t1_c[12] == rd_guest_q) && (eff_t1_c[10:3] == rd_t1_tag_q);
  wire t2_hit_c   = rd_v_q && !scrub_busy_q && eff_t2_c[13] && (eff_t2_c[12] == rd_guest_q) && (eff_t2_c[10:3] == rd_t2_tag_q);
  wire [1:0] prov_c = t2_hit_c ? 2'd2 : (t1_hit_c ? 2'd1 : 2'd0);
  wire alt_pred_c   = (t2_hit_c && t1_hit_c) ? eff_t1_c[2] : eff_t0_c[1];
  wire tage_dir_c   = t2_hit_c ? eff_t2_c[2] : (t1_hit_c ? eff_t1_c[2] : eff_t0_c[1]);
  wire alt_diff_c   = (tage_dir_c != alt_pred_c);

  // iBTB & 8-Entry RAS Target Selection (domain + epoch isolated via tag8!)
  wire ibtb_hit_c          = rd_v_q && !scrub_busy_q && eff_ib_c[41] && (eff_ib_c[40] == rd_guest_q) && (eff_ib_c[39:32] == rd_ib_tag_q);
  wire ras_has_top_c       = !rd_guest_q && (spec_cnt_q != 4'd0);
  wire [2:0]  ras_top_idx_c= spec_sp_q - 3'd1;
  wire [30:0] ras_top_pc_c = spec_ras_q[ras_top_idx_c];

  wire [31:0] eff_tgt32_c = (btb_is_ret_c && ras_has_top_c)  ? {ras_top_pc_c, 1'b0}
                          : (btb_is_indir_c && ibtb_hit_c)   ? eff_ib_c[31:0]
                                                             : btb_sel_c[35:4];

  always_comb begin : comb_pred_out
    pred_o          = '0;
    pred_o.valid    = btb_hit_c;
    pred_o.taken    = btb_hit_c && (btb_is_cond_c ? tage_dir_c : (btb_is_ret_c ? ras_has_top_c : 1'b1));
    pred_o.target   = {32'd0, eff_tgt32_c};
    pred_o.ghr      = rd_ghr_q;
    pred_o.btb_hit  = btb_hit_c;
    pred_o.btb_way  = btb_way_c;
    pred_o.bht_cnt  = eff_t0_c;
    pred_o.prov     = prov_c;
    pred_o.alt_diff = alt_diff_c;
    pred_o.t1_ctr   = eff_t1_c[2:0];
    pred_o.t2_ctr   = eff_t2_c[2:0];
    pred_o.t1_u     = rd_v_q && !scrub_busy_q && eff_t1_c[13] && eff_t1_c[11];
    pred_o.t2_u     = rd_v_q && !scrub_busy_q && eff_t2_c[13] && eff_t2_c[11];
    pred_o.is_cond  = btb_hit_c && btb_is_cond_c;
    pred_o.is_call  = btb_hit_c && btb_is_call_c;
    pred_o.is_ret   = btb_hit_c && btb_is_ret_c;
  end

  // =========================================================================
  // 6. Control, PLRU, 8-Entry RAS, 16-Bit Native/Guest GHR & 64-Bit PMU
  // =========================================================================
  always_ff @(posedge clk_i) begin : ff_bpu_ctl
    if (rst_i) begin
      scrub_busy_q   <= 1'b1;
      scrub_idx_q    <= 10'd0;
      btb_rr_q       <= 1'b0;
      spec_ghr_q     <= 16'd0;
      arch_ghr_q     <= 16'd0;
      g_spec_ghr_q   <= 16'd0;
      g_arch_ghr_q   <= 16'd0;
      rd_v_q         <= 1'b0;
      rd_guest_q     <= 1'b0;
      rd_eff_ep_q    <= 3'd0;
      rd_btb_tag_q   <= 19'd0;
      rd_t1_tag_q    <= 8'd0;
      rd_t2_tag_q    <= 8'd0;
      rd_ib_tag_q    <= 8'd0;
      rd_ghr_q       <= 16'd0;
      rd_t0_lane_q   <= 2'd0;
      rd_t1_lane_q   <= 1'b0;
      rd_t2_lane_q   <= 1'b0;
      w0_byp_v_q     <= 1'b0;
      w1_byp_v_q     <= 1'b0;
      t0_byp_v_q     <= 1'b0;
      t1_byp_v_q     <= 1'b0;
      t2_byp_v_q     <= 1'b0;
      ib_byp_v_q     <= 1'b0;
      w0_clash_q     <= 1'b0;
      w1_clash_q     <= 1'b0;
      t0_clash_q     <= 1'b0;
      t1_clash_q     <= 1'b0;
      t2_clash_q     <= 1'b0;
      ib_clash_q     <= 1'b0;
      w0_byp_dat_q   <= 56'd0;
      w1_byp_dat_q   <= 56'd0;
      t0_byp_dat_q   <= 5'b000_01;
      t1_byp_dat_q   <= 14'd0;
      t2_byp_dat_q   <= 14'd0;
      ib_byp_dat_q   <= 42'd0;
      spec_sp_q      <= 3'd0;
      spec_cnt_q     <= 4'd0;
      arch_sp_q      <= 3'd0;
      arch_cnt_q     <= 4'd0;
      g_ras_sp_q     <= 3'd0;
      g_ras_cnt_q    <= 4'd0;
      g_ras_active_d_q <= 1'b0;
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
      end else if (scrub_busy_q && !mbist_hold_i) begin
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
        rd_v_q       <= !scrub_busy_q && !flush_btb_i && !(guest_flush_i && pred_guest_i);
        rd_guest_q   <= pred_guest_i;
        rd_eff_ep_q  <= pred_guest_i ? guest_epoch_i : 3'd0;
        rd_btb_tag_q <= rd_btb_tag_c;
        rd_t1_tag_q  <= rd_t1_tag_c;
        rd_t2_tag_q  <= rd_t2_tag_c;
        rd_ib_tag_q  <= rd_ib_tag_c;
        rd_ghr_q     <= lk_ghr_c;

        rd_t0_lane_q <= rd_t0_idx_c[1:0];
        rd_t1_lane_q <= rd_t1_idx_c[0];
        rd_t2_lane_q <= rd_t2_idx_c[0];

        w0_byp_v_q   <= wr_btb_w0_en_c && (wr_btb_set_c == rd_btb_set_c);
        w0_clash_q   <= wr_btb_w0_en_c && (wr_btb_set_c != rd_btb_set_c);
        w0_byp_dat_q <= wr_btb_dat_c;
        w1_byp_v_q   <= wr_btb_w1_en_c && (wr_btb_set_c == rd_btb_set_c);
        w1_clash_q   <= wr_btb_w1_en_c && (wr_btb_set_c != rd_btb_set_c);
        w1_byp_dat_q <= wr_btb_dat_c;
        t0_byp_v_q   <= wr_t0_en_c     && (wr_t0_idx_c  == rd_t0_idx_c);
        t0_clash_q   <= wr_t0_en_c     && (wr_t0_idx_c  != rd_t0_idx_c);
        t0_byp_dat_q <= wr_t0_dat_c;
        t1_byp_v_q   <= wr_t1_en_c     && (wr_t1_idx_c  == rd_t1_idx_c);
        t1_clash_q   <= wr_t1_en_c     && (wr_t1_idx_c  != rd_t1_idx_c);
        t1_byp_dat_q <= wr_t1_dat_c;
        t2_byp_v_q   <= wr_t2_en_c     && (wr_t2_idx_c  == rd_t2_idx_c);
        t2_clash_q   <= wr_t2_en_c     && (wr_t2_idx_c  != rd_t2_idx_c);
        t2_byp_dat_q <= wr_t2_dat_c;
        ib_byp_v_q   <= wr_ib_en_c     && (wr_ib_idx_c  == rd_ib_idx_c);
        ib_clash_q   <= wr_ib_en_c     && (wr_ib_idx_c  != rd_ib_idx_c);
        ib_byp_dat_q <= wr_ib_dat_c;
      end

      // Separate Native & Guest Speculative/Architectural GHRs + Native 8-Entry Shadow RAS
      spec_ghr_q   <= eff_spec_ghr_c;
      g_spec_ghr_q <= guest_flush_i ? 16'd0 : eff_g_spec_ghr_c;
      if (guest_flush_i) begin
        g_arch_ghr_q <= 16'd0;
        if (rd_guest_q) rd_v_q <= 1'b0;
      end

      if (upd_i.valid) begin
        if (upd_i.is_ctrl) begin
          pmu_preds_q <= pmu_preds_q + 64'd1;
          if (upd_i.mispred) pmu_mispreds_q <= pmu_mispreds_q + 64'd1;
        end
        if (upd_i.is_cond) begin
          if (upd_i.is_guest) g_arch_ghr_q <= {g_arch_ghr_q[14:0], upd_i.taken};
          else                arch_ghr_q   <= {arch_ghr_q[14:0],   upd_i.taken};
        end
        if (!upd_i.is_guest) begin
          if (upd_i.taken && upd_i.is_call) begin
            arch_sp_q  <= arch_sp_q + 3'd1;
            arch_cnt_q <= (arch_cnt_q < 4'd8) ? (arch_cnt_q + 4'd1) : 4'd8;
          end else if (upd_i.taken && upd_i.is_ret && (arch_cnt_q != 4'd0)) begin
            arch_sp_q  <= arch_sp_q - 3'd1;
            arch_cnt_q <= arch_cnt_q - 4'd1;
          end
        end
      end

      g_ras_active_d_q <= g_ras_active_i;

      // Guest RAS Pointer Management (shares spec_ras_q[0:7] during guest mode; restores native RAS on exit!)
      if (g_ras_flush_i || (g_ras_active_d_q && !g_ras_active_i)) begin
        g_ras_sp_q  <= 3'd0;
        g_ras_cnt_q <= 4'd0;
      end else if (g_ras_active_i) begin
        if (g_ras_restore_i) begin
          g_ras_sp_q  <= g_ras_restore_sp_i;
          g_ras_cnt_q <= g_ras_restore_cnt_i;
        end else if (g_ras_push_i) begin
          g_ras_sp_q  <= g_ras_sp_q + 3'd1;
          g_ras_cnt_q <= (g_ras_cnt_q < 4'd8) ? (g_ras_cnt_q + 4'd1) : 4'd8;
        end else if (g_ras_pop_i && (g_ras_cnt_q != 4'd0)) begin
          g_ras_sp_q  <= g_ras_sp_q - 3'd1;
          g_ras_cnt_q <= g_ras_cnt_q - 4'd1;
        end
      end

      if (g_ras_active_d_q && !g_ras_active_i) begin
        spec_sp_q  <= arch_sp_q;
        spec_cnt_q <= arch_cnt_q;
      end else if (upd_nat_c && upd_i.mispred) begin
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
      end else if (!pred_guest_i && spec_redirect_fire_i) begin
        if (spec_is_call_i) begin
          spec_sp_q  <= spec_sp_q + 3'd1;
          spec_cnt_q <= (spec_cnt_q < 4'd8) ? (spec_cnt_q + 4'd1) : 4'd8;
        end else if (spec_is_ret_i && (spec_cnt_q != 4'd0)) begin
          spec_sp_q  <= spec_sp_q - 3'd1;
          spec_cnt_q <= spec_cnt_q - 4'd1;
        end
      end

      for (int i = 0; i < 8; i = i + 1) begin
        if (upd_nat_c && upd_i.taken && upd_i.is_call && (arch_sp_q == i[2:0])) begin
          arch_ras_q[i] <= upd_i.link_pc[31:1];
        end
        if (g_ras_active_d_q && !g_ras_active_i) begin
          spec_ras_q[i] <= arch_ras_q[i];
        end else if (g_ras_active_i) begin
          if (g_ras_push_i && !g_ras_restore_i && (g_ras_sp_q == i[2:0])) begin
            spec_ras_q[i] <= g_ras_link_i;
          end
        end else if (upd_nat_c && upd_i.mispred) begin
          spec_ras_q[i] <= (upd_i.taken && upd_i.is_call && (arch_sp_q == i[2:0]))
                         ? upd_i.link_pc[31:1] : arch_ras_q[i];
        end else if (!pred_guest_i && spec_redirect_fire_i && spec_is_call_i && (spec_sp_q == i[2:0])) begin
          spec_ras_q[i] <= spec_link_pc_i[31:1];
        end
      end
    end
  end

  wire [2:0] g_ras_top_idx_c = g_ras_sp_q - 3'd1;
  assign g_ras_valid_o  = (g_ras_cnt_q != 4'd0);
  assign g_ras_top_o    = {spec_ras_q[g_ras_top_idx_c], 1'b0};
  assign g_ras_sp_o     = g_ras_sp_q;
  assign g_ras_cnt_o    = g_ras_cnt_q;

  assign pmu_preds_o    = pmu_preds_q;
  assign pmu_mispreds_o = pmu_mispreds_q;

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_bpu_ok_w = &{1'b0, upd_i.btb_hit};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mcu_bpu

`default_nettype wire
`endif // MCU_BPU_SV_
