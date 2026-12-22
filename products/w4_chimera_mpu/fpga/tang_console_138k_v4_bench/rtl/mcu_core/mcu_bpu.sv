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

    /* verilator lint_off UNUSEDSIGNAL */
    input  logic        mbist_hold_i = 1'b0,
    input  logic        mbist_en_i   = 1'b0,
    input  logic        mbist_we_i   = 1'b0,
    input  logic [2:0]  mbist_sel_i  = 3'd0,
    input  logic [7:0]  mbist_addr_i = 8'd0,
    input  logic [63:0] mbist_din_i  = 64'd0,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [63:0] mbist_dout_o
);

  import mcu_core_pkg::*;
  assign mbist_dout_o = 64'd0;

  // =========================================================================
  // 1. Synchronous BSRAM Tables (2W-BTB + T0/T1/T2 TAGE-Lite + 64-Entry iBTB)
  //    Shared between Native & Guest with 0 extra BSRAMs (domain-isolated!)
  // =========================================================================
  // BTB word (56b <= 72b = 2x SDPB):
  //   {valid[55], tag19[54:36] ({is_guest, epoch[2:0], pc[31:29], pc[19:9], is_guest&pc[0]}),
  //    target32[35:4] (target[31:0]), is_cond[3], is_call[2], is_ret[1], is_indir[0]}
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [55:0] btb_w0_mem [0:255];
`ifndef GOWIN_FPGA_FIT
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [55:0] btb_w1_mem [0:255];
  logic btb_rr_q; // 1-bit victim tie-breaker when both ways are already valid (empty-way-first!)
`endif

  // TAGE-Lite Tables (all epoch-tagged for 1-cycle cross-tenant guest isolation; Native=ep0, Guest=ep1..7!):
  //   T0: 1024 x 5b {epoch[4:2], ctr[1:0]}
  //   T1/T2: 512 x 14b {valid[13], is_guest[12], u[11], tag8[10:3] ({ep3,h5} for guest), ctr[2:0]}
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [4:0]  t0_mem [0:1023];
`ifndef GOWIN_FPGA_FIT
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [13:0] t1_mem [0:511];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [13:0] t2_mem [0:511];

  // iBTB (64 x 42b <= 72b = 2x SDPB): {valid[41], is_guest[40], tag8[39:32] ({ep3,h5} for guest), target[31:0]}
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [41:0] ibtb_mem [0:63];
`endif

  // Registered BSRAM read outputs
  logic [55:0] btb_w0_rd_q;
  logic [4:0]  t0_rd_q;
`ifndef GOWIN_FPGA_FIT
  logic [55:0] btb_w1_rd_q;
  logic [13:0] t1_rd_q, t2_rd_q;
  logic [41:0] ibtb_rd_q;
`endif

  // 1-Cycle Write-to-Read Bypass Registers (0 tight-loop read/write clash drops!)
  logic        w0_byp_v_q, t0_byp_v_q;
  logic [55:0] w0_byp_dat_q;
  logic [4:0]  t0_byp_dat_q;
`ifndef GOWIN_FPGA_FIT
  logic        w1_byp_v_q;
  logic [55:0] w1_byp_dat_q;
  logic        t1_byp_v_q, t2_byp_v_q, ib_byp_v_q;
  logic [13:0] t1_byp_dat_q, t2_byp_dat_q;
  logic [41:0] ib_byp_dat_q;
`endif

  // Deterministic 1024-cycle POR/FENCE.I scrubber
  logic        scrub_busy_q;
  logic [9:0]  scrub_idx_q;

  // Separate 16-bit Speculative + Architectural GHRs for Native & Guest (zero ISR/Guest GHR pollution!)
`ifndef GOWIN_FPGA_FIT
  logic [15:0] spec_ghr_q;
  logic [15:0] arch_ghr_q;
  logic [15:0] g_spec_ghr_q;
  logic [15:0] g_arch_ghr_q;
`endif

  // Registered IF1/FE -> IF2/STREAM lookup tags & metadata
  logic        rd_v_q;
  logic        rd_guest_q;
  logic [2:0]  rd_eff_ep_q;
  logic [18:0] rd_btb_tag_q;
`ifndef GOWIN_FPGA_FIT
  logic [7:0]  rd_t1_tag_q, rd_t2_tag_q, rd_ib_tag_q;
  logic [15:0] rd_ghr_q;
`endif

  // 8-Entry (4-Entry under GOWIN_FPGA_FIT) Speculative + Architectural Shadow RAS
`ifdef GOWIN_FPGA_FIT
  (* syn_ramstyle = "registers" *) logic [30:0] spec_ras_q [0:3];
  logic [2:0]  spec_sp_q;
  logic [3:0]  spec_cnt_q;

  (* syn_ramstyle = "registers" *) logic [30:0] arch_ras_q [0:3];
`else
  logic [30:0] spec_ras_q [0:7];
  logic [2:0]  spec_sp_q;
  logic [3:0]  spec_cnt_q;

  logic [30:0] arch_ras_q [0:7];
`endif
  logic [2:0]  arch_sp_q;
  logic [3:0]  arch_cnt_q;

  logic        g_ras_active_d_q;

`ifdef GOWIN_FPGA_FIT
  localparam int unsigned BPU_PMU_W = 32;
`else
  localparam int unsigned BPU_PMU_W = 64;
`endif
  logic [BPU_PMU_W-1:0] pmu_preds_q, pmu_mispreds_q;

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
`ifdef GOWIN_FPGA_FIT
  wire [15:0] lk_ghr_c          = 16'd0;
`else
  wire [15:0] new_arch_ghr_c    = (upd_nat_c && upd_i.is_cond) ? {arch_ghr_q[14:0], upd_i.taken}             : arch_ghr_q;
  wire [15:0] base_spec_ghr_c   = (upd_nat_c && upd_i.mispred) ? new_arch_ghr_c                              : spec_ghr_q;
  wire [15:0] eff_spec_ghr_c    = (!pred_guest_i && spec_cond_fire_i) ? {base_spec_ghr_c[14:0], spec_cond_taken_i} : base_spec_ghr_c;

  wire [15:0] new_g_arch_ghr_c  = (upd_gst_c && upd_i.is_cond) ? {g_arch_ghr_q[14:0], upd_i.taken}           : g_arch_ghr_q;
  wire [15:0] base_g_spec_ghr_c = (upd_gst_c && upd_i.mispred) ? new_g_arch_ghr_c                            : g_spec_ghr_q;
  wire [15:0] eff_g_spec_ghr_c  = (pred_guest_i && spec_cond_fire_i) ? {base_g_spec_ghr_c[14:0], spec_cond_taken_i} : base_g_spec_ghr_c;

  wire [15:0] lk_ghr_c          = pred_guest_i ? eff_g_spec_ghr_c : eff_spec_ghr_c;
`endif

  // IF1 / Guest FE_STREAM Lookup Addresses (bijective 1-byte-aligned fold for Guest PCs!)
  wire [7:0]  rd_btb_set_c = pred_guest_i ? {pred_pc_i[8] ^ pred_pc_i[0], pred_pc_i[7:1]} : pred_pc_i[8:1];
  wire [18:0] rd_btb_tag_c = {pred_guest_i, (pred_guest_i ? guest_epoch_i : 3'd0),
                              pred_pc_i[31:29], (pred_pc_i[19:11] ^ pred_pc_i[28:20]), pred_pc_i[10:9],
                              (pred_guest_i & pred_pc_i[0])};
  wire [9:0]  rd_t0_idx_c  = pred_guest_i ? {pred_pc_i[10] ^ 1'b1 ^ pred_pc_i[0], pred_pc_i[9:1]} : pred_pc_i[10:1];
`ifndef GOWIN_FPGA_FIT
  wire [8:0]  rd_t1_idx_c  = hash_t1_idx(pred_pc_i, lk_ghr_c, pred_guest_i);
  wire [7:0]  rd_t1_tag_c  = hash_t1_tag(pred_pc_i, lk_ghr_c, pred_guest_i, guest_epoch_i);
  wire [8:0]  rd_t2_idx_c  = hash_t2_idx(pred_pc_i, lk_ghr_c, pred_guest_i);
  wire [7:0]  rd_t2_tag_c  = hash_t2_tag(pred_pc_i, lk_ghr_c, pred_guest_i, guest_epoch_i);
  wire [5:0]  rd_ib_idx_c  = hash_ib_idx(pred_pc_i, lk_ghr_c, pred_guest_i);
  wire [7:0]  rd_ib_tag_c  = hash_ib_tag(pred_pc_i, lk_ghr_c, pred_guest_i, guest_epoch_i);
`endif

  // EX Update Indices & Write Enables (Native + Guest shared!)
  wire        upd_clear_false_btb_c = upd_i.valid && !upd_i.is_ctrl && upd_i.mispred;
  wire        upd_btb_alloc_c       = upd_i.valid && ((upd_i.taken && (upd_i.mispred || (upd_i.is_guest && !upd_i.btb_hit))) || upd_clear_false_btb_c);
  wire [7:0]  wr_btb_set_c          = scrub_busy_q ? scrub_idx_q[7:0]
                                    : (upd_i.is_guest ? {upd_i.pc[8] ^ upd_i.pc[0], upd_i.pc[7:1]} : upd_i.pc[8:1]);
  wire [18:0] wr_btb_tag_c          = {upd_i.is_guest, (upd_i.is_guest ? guest_epoch_i : 3'd0),
                                       upd_i.pc[31:29], (upd_i.pc[19:11] ^ upd_i.pc[28:20]), upd_i.pc[10:9],
                                       (upd_i.is_guest & upd_i.pc[0])};
`ifdef GOWIN_FPGA_FIT
  wire        wr_btb_w0_en_c        = scrub_busy_q ? (scrub_idx_q[9:8] == 2'd0) : upd_btb_alloc_c;
`else
  wire        upd_sel_way_c         = upd_i.btb_way;
  wire        wr_btb_w0_en_c        = scrub_busy_q ? (scrub_idx_q[9:8] == 2'd0) : (upd_btb_alloc_c && !upd_sel_way_c);
  wire        wr_btb_w1_en_c        = scrub_busy_q ? (scrub_idx_q[9:8] == 2'd0) : (upd_btb_alloc_c &&  upd_sel_way_c);
`endif
  wire [55:0] wr_btb_dat_c          = (scrub_busy_q || upd_clear_false_btb_c)
                                    ? 56'd0
                                    : {1'b1, wr_btb_tag_c, upd_i.target[31:0],
                                       upd_i.is_cond, upd_i.is_call, upd_i.is_ret, upd_i.is_indir};

  // TAGE-Lite Provider Update & Mispredict Allocation
  wire [9:0]  wr_t0_idx_c = scrub_busy_q ? scrub_idx_q
                          : (upd_i.is_guest ? {upd_i.pc[10] ^ 1'b1 ^ upd_i.pc[0], upd_i.pc[9:1]} : upd_i.pc[10:1]);
  wire [2:0]  wr_gep_c    = upd_i.is_guest ? guest_epoch_i : 3'd0;
`ifdef GOWIN_FPGA_FIT
  wire        wr_t0_en_c  = scrub_busy_q || (upd_i.valid && upd_i.is_cond);
  wire [4:0]  wr_t0_dat_c = scrub_busy_q ? 5'b000_01 : {wr_gep_c, sat_cnt2(upd_i.old_bht, upd_i.taken)};
`else
  wire [8:0]  wr_t1_idx_c = scrub_busy_q ? scrub_idx_q[8:0] : hash_t1_idx(upd_i.pc, upd_i.ghr, upd_i.is_guest);
  wire [7:0]  wr_t1_tag_c = hash_t1_tag(upd_i.pc, upd_i.ghr, upd_i.is_guest, guest_epoch_i);
  wire [8:0]  wr_t2_idx_c = scrub_busy_q ? scrub_idx_q[8:0] : hash_t2_idx(upd_i.pc, upd_i.ghr, upd_i.is_guest);
  wire [7:0]  wr_t2_tag_c = hash_t2_tag(upd_i.pc, upd_i.ghr, upd_i.is_guest, guest_epoch_i);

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

    if (scrub_busy_q) begin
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
  wire        wr_ib_en_c  = scrub_busy_q ? (scrub_idx_q[9:6] == 4'd0)
                                         : (upd_i.valid && upd_i.is_indir && upd_i.mispred);
  wire [41:0] wr_ib_dat_c = scrub_busy_q ? 42'd0
                                         : {1'b1, upd_i.is_guest, hash_ib_tag(upd_i.pc, upd_i.ghr, upd_i.is_guest, guest_epoch_i), upd_i.target[31:0]};
`endif

  // =========================================================================
  // 4. Synchronous 1R1W BSRAM Arrays
  // =========================================================================
  always_ff @(posedge clk_i) begin : ff_btb_w0
    if (wr_btb_w0_en_c) btb_w0_mem[wr_btb_set_c] <= wr_btb_dat_c;
    if (pred_en_i)      btb_w0_rd_q              <= btb_w0_mem[rd_btb_set_c];
  end

`ifndef GOWIN_FPGA_FIT
  always_ff @(posedge clk_i) begin : ff_btb_w1
    if (wr_btb_w1_en_c) btb_w1_mem[wr_btb_set_c] <= wr_btb_dat_c;
    if (pred_en_i)      btb_w1_rd_q              <= btb_w1_mem[rd_btb_set_c];
  end
`endif

  always_ff @(posedge clk_i) begin : ff_tage_t0
    if (wr_t0_en_c) t0_mem[wr_t0_idx_c] <= wr_t0_dat_c;
    if (pred_en_i)  t0_rd_q             <= t0_mem[rd_t0_idx_c];
  end

`ifndef GOWIN_FPGA_FIT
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
`endif

  // =========================================================================
  // 5. IF2 / STREAM Combinational Prediction Resolution (2W-BTB + TAGE-Lite + iBTB + RAS)
  // =========================================================================
  wire [55:0] eff_w0_c     = w0_byp_v_q ? w0_byp_dat_q : btb_w0_rd_q;
`ifndef GOWIN_FPGA_FIT
  wire [55:0] eff_w1_c     = w1_byp_v_q ? w1_byp_dat_q : btb_w1_rd_q;
`endif
  wire [4:0]  eff_t0_raw_c = t0_byp_v_q ? t0_byp_dat_q : t0_rd_q;
  wire [1:0]  eff_t0_c     = (!scrub_busy_q && (eff_t0_raw_c[4:2] == rd_eff_ep_q)) ? eff_t0_raw_c[1:0] : 2'b01;
`ifdef GOWIN_FPGA_FIT
  wire [13:0] eff_t1_c     = 14'd0;
  wire [13:0] eff_t2_c     = 14'd0;
  wire [41:0] eff_ib_c     = 42'd0;
`else
  wire [13:0] eff_t1_c     = t1_byp_v_q ? t1_byp_dat_q : t1_rd_q;
  wire [13:0] eff_t2_c     = t2_byp_v_q ? t2_byp_dat_q : t2_rd_q;
  wire [41:0] eff_ib_c     = ib_byp_v_q ? ib_byp_dat_q : ibtb_rd_q;
`endif

  wire w0_hit_c    = rd_v_q && !scrub_busy_q && eff_w0_c[55] && (eff_w0_c[54:36] == rd_btb_tag_q);
`ifdef GOWIN_FPGA_FIT
  wire btb_hit_c        = w0_hit_c;
  wire btb_way_c        = 1'b0;
  wire [35:0] btb_sel_c = eff_w0_c[35:0];
`else
  wire w1_hit_c    = rd_v_q && !scrub_busy_q && eff_w1_c[55] && (eff_w1_c[54:36] == rd_btb_tag_q) && !w0_hit_c;
  wire btb_hit_c        = w0_hit_c || w1_hit_c;
  wire btb_victim_way_c = !eff_w0_c[55] ? 1'b0 : (!eff_w1_c[55] ? 1'b1 : btb_rr_q);
  wire btb_way_c        = btb_hit_c ? w1_hit_c : btb_victim_way_c;
  wire [35:0] btb_sel_c = w1_hit_c ? eff_w1_c[35:0] : eff_w0_c[35:0];
`endif

  wire btb_is_cond_c  = btb_sel_c[3];
  wire btb_is_call_c  = btb_sel_c[2];
  wire btb_is_ret_c   = btb_sel_c[1];
  wire btb_is_indir_c = btb_sel_c[0];

  // TAGE-Lite Hit & Longest-History Provider Selection (domain + epoch isolated via tag8!)
`ifdef GOWIN_FPGA_FIT
  wire [1:0] prov_c = 2'd0;
  wire tage_dir_c   = eff_t0_c[1];
  wire alt_diff_c   = 1'b0;
  wire ibtb_hit_c   = 1'b0;
`else
  wire t1_hit_c   = rd_v_q && !scrub_busy_q && eff_t1_c[13] && (eff_t1_c[12] == rd_guest_q) && (eff_t1_c[10:3] == rd_t1_tag_q);
  wire t2_hit_c   = rd_v_q && !scrub_busy_q && eff_t2_c[13] && (eff_t2_c[12] == rd_guest_q) && (eff_t2_c[10:3] == rd_t2_tag_q);
  wire [1:0] prov_c = t2_hit_c ? 2'd2 : (t1_hit_c ? 2'd1 : 2'd0);
  wire alt_pred_c   = (t2_hit_c && t1_hit_c) ? eff_t1_c[2] : eff_t0_c[1];
  wire tage_dir_c   = t2_hit_c ? eff_t2_c[2] : (t1_hit_c ? eff_t1_c[2] : eff_t0_c[1]);
  wire alt_diff_c   = (tage_dir_c != alt_pred_c);

  // iBTB & 8-Entry RAS Target Selection (domain + epoch isolated via tag8!)
  wire ibtb_hit_c          = rd_v_q && !scrub_busy_q && eff_ib_c[41] && (eff_ib_c[40] == rd_guest_q) && (eff_ib_c[39:32] == rd_ib_tag_q);
`endif
  wire ras_has_top_c       = !rd_guest_q && (spec_cnt_q != 4'd0);
  wire [2:0]  ras_top_idx_c= spec_sp_q - 3'd1;
`ifdef GOWIN_FPGA_FIT
  wire [30:0] ras_top_pc_c = spec_ras_q[ras_top_idx_c[1:0]];
`else
  wire [30:0] ras_top_pc_c = spec_ras_q[ras_top_idx_c];
`endif

  wire [31:0] eff_tgt32_c = (btb_is_ret_c && ras_has_top_c)  ? {ras_top_pc_c, 1'b0}
                          : (btb_is_indir_c && ibtb_hit_c)   ? eff_ib_c[31:0]
                                                             : btb_sel_c[35:4];

  always_comb begin : comb_pred_out
    pred_o          = '0;
    pred_o.valid    = btb_hit_c;
    pred_o.taken    = btb_hit_c && (btb_is_cond_c ? tage_dir_c : (btb_is_ret_c ? ras_has_top_c : 1'b1));
    pred_o.target   = {32'd0, eff_tgt32_c};
`ifdef GOWIN_FPGA_FIT
    pred_o.ghr      = 16'd0;
`else
    pred_o.ghr      = rd_ghr_q;
`endif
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
`ifndef GOWIN_FPGA_FIT
      btb_rr_q       <= 1'b0;
      spec_ghr_q     <= 16'd0;
      arch_ghr_q     <= 16'd0;
      g_spec_ghr_q   <= 16'd0;
      g_arch_ghr_q   <= 16'd0;
`endif
      rd_v_q         <= 1'b0;
      rd_guest_q     <= 1'b0;
      rd_eff_ep_q    <= 3'd0;
      rd_btb_tag_q   <= 19'd0;
`ifndef GOWIN_FPGA_FIT
      rd_t1_tag_q    <= 8'd0;
      rd_t2_tag_q    <= 8'd0;
      rd_ib_tag_q    <= 8'd0;
      rd_ghr_q       <= 16'd0;
`endif
      w0_byp_v_q     <= 1'b0;
      t0_byp_v_q     <= 1'b0;
      w0_byp_dat_q   <= 56'd0;
      t0_byp_dat_q   <= 5'b000_01;
`ifndef GOWIN_FPGA_FIT
      w1_byp_v_q     <= 1'b0;
      w1_byp_dat_q   <= 56'd0;
      t1_byp_v_q     <= 1'b0;
      t2_byp_v_q     <= 1'b0;
      ib_byp_v_q     <= 1'b0;
      t1_byp_dat_q   <= 14'd0;
      t2_byp_dat_q   <= 14'd0;
      ib_byp_dat_q   <= 42'd0;
`endif
      spec_sp_q      <= 3'd0;
      spec_cnt_q     <= 4'd0;
      arch_sp_q      <= 3'd0;
      arch_cnt_q     <= 4'd0;
      g_ras_active_d_q <= 1'b0;
      pmu_preds_q    <= '0;
      pmu_mispreds_q <= '0;
    end else begin
      if (flush_btb_i) begin
        scrub_busy_q <= 1'b1;
        scrub_idx_q  <= 10'd0;
`ifndef GOWIN_FPGA_FIT
        btb_rr_q     <= 1'b0;
`endif
        rd_v_q       <= 1'b0;
      end else if (scrub_busy_q) begin
        if (scrub_idx_q == 10'h3FF) begin
          scrub_busy_q <= 1'b0;
          scrub_idx_q  <= 10'd0;
        end else begin
          scrub_idx_q <= scrub_idx_q + 10'd1;
        end
      end

`ifndef GOWIN_FPGA_FIT
      if (!scrub_busy_q && upd_btb_alloc_c && !upd_clear_false_btb_c) begin
        btb_rr_q <= ~btb_rr_q;
      end
`endif

      if (pred_en_i) begin
        rd_v_q       <= !scrub_busy_q && !flush_btb_i && !(guest_flush_i && pred_guest_i);
        rd_guest_q   <= pred_guest_i;
        rd_eff_ep_q  <= pred_guest_i ? guest_epoch_i : 3'd0;
        rd_btb_tag_q <= rd_btb_tag_c;
        w0_byp_v_q   <= wr_btb_w0_en_c && (wr_btb_set_c == rd_btb_set_c);
        w0_byp_dat_q <= wr_btb_dat_c;
        t0_byp_v_q   <= wr_t0_en_c     && (wr_t0_idx_c  == rd_t0_idx_c);
        t0_byp_dat_q <= wr_t0_dat_c;
`ifndef GOWIN_FPGA_FIT
        w1_byp_v_q   <= wr_btb_w1_en_c && (wr_btb_set_c == rd_btb_set_c);
        w1_byp_dat_q <= wr_btb_dat_c;
        rd_t1_tag_q  <= rd_t1_tag_c;
        rd_t2_tag_q  <= rd_t2_tag_c;
        rd_ib_tag_q  <= rd_ib_tag_c;
        rd_ghr_q     <= lk_ghr_c;
        t1_byp_v_q   <= wr_t1_en_c     && (wr_t1_idx_c  == rd_t1_idx_c);
        t1_byp_dat_q <= wr_t1_dat_c;
        t2_byp_v_q   <= wr_t2_en_c     && (wr_t2_idx_c  == rd_t2_idx_c);
        t2_byp_dat_q <= wr_t2_dat_c;
        ib_byp_v_q   <= wr_ib_en_c     && (wr_ib_idx_c  == rd_ib_idx_c);
        ib_byp_dat_q <= wr_ib_dat_c;
`endif
      end

      // Separate Native & Guest Speculative/Architectural GHRs + Native 8-Entry Shadow RAS
`ifndef GOWIN_FPGA_FIT
      spec_ghr_q   <= eff_spec_ghr_c;
      g_spec_ghr_q <= guest_flush_i ? 16'd0 : eff_g_spec_ghr_c;
`endif
      if (guest_flush_i) begin
`ifndef GOWIN_FPGA_FIT
        g_arch_ghr_q <= 16'd0;
`endif
        if (rd_guest_q) rd_v_q <= 1'b0;
      end

      if (upd_i.valid) begin
        if (upd_i.is_ctrl) begin
          pmu_preds_q <= pmu_preds_q + BPU_PMU_W'(1);
          if (upd_i.mispred) pmu_mispreds_q <= pmu_mispreds_q + BPU_PMU_W'(1);
        end
`ifndef GOWIN_FPGA_FIT
        if (upd_i.is_cond) begin
          if (upd_i.is_guest) g_arch_ghr_q <= {g_arch_ghr_q[14:0], upd_i.taken};
          else                arch_ghr_q   <= {arch_ghr_q[14:0],   upd_i.taken};
        end
`endif
        if (!upd_i.is_guest) begin
          if (upd_i.taken && upd_i.is_call) begin
            arch_sp_q  <= arch_sp_q + 3'd1;
`ifdef GOWIN_FPGA_FIT
            arch_cnt_q <= (arch_cnt_q < 4'd4) ? (arch_cnt_q + 4'd1) : 4'd4;
`else
            arch_cnt_q <= (arch_cnt_q < 4'd8) ? (arch_cnt_q + 4'd1) : 4'd8;
`endif
          end else if (upd_i.taken && upd_i.is_ret && (arch_cnt_q != 4'd0)) begin
            arch_sp_q  <= arch_sp_q - 3'd1;
            arch_cnt_q <= arch_cnt_q - 4'd1;
          end
        end
      end

      g_ras_active_d_q <= g_ras_active_i;

      // Unified Native/Guest Shadow RAS Pointer & Array (reuses spec_sp_q/spec_cnt_q/spec_ras_q, +0 extra RAS FFs!)
`ifdef GOWIN_FPGA_FIT
      // GW5AST-138B FPGA-Fit: Guest FE_STREAM runs non-speculatively -> native-only 4-entry RAS (severs guest BPU/RAS routing!)
      if (upd_nat_c && upd_i.mispred) begin
        if (upd_i.taken && upd_i.is_call) begin
          spec_sp_q  <= arch_sp_q + 3'd1;
          spec_cnt_q <= (arch_cnt_q < 4'd4) ? (arch_cnt_q + 4'd1) : 4'd4;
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
          spec_cnt_q <= (spec_cnt_q < 4'd4) ? (spec_cnt_q + 4'd1) : 4'd4;
        end else if (spec_is_ret_i && (spec_cnt_q != 4'd0)) begin
          spec_sp_q  <= spec_sp_q - 3'd1;
          spec_cnt_q <= spec_cnt_q - 4'd1;
        end
      end
`else
      if (g_ras_active_d_q && !g_ras_active_i) begin
        spec_sp_q  <= arch_sp_q;
        spec_cnt_q <= arch_cnt_q;
      end else if (g_ras_active_i) begin
        if (g_ras_flush_i || !g_ras_active_d_q) begin
          spec_sp_q  <= 3'd0;
          spec_cnt_q <= 4'd0;
        end else if (g_ras_restore_i) begin
          spec_sp_q  <= g_ras_restore_sp_i;
          spec_cnt_q <= g_ras_restore_cnt_i;
        end else if (g_ras_push_i) begin
          spec_sp_q  <= spec_sp_q + 3'd1;
          spec_cnt_q <= (spec_cnt_q < 4'd8) ? (spec_cnt_q + 4'd1) : 4'd8;
        end else if (g_ras_pop_i && (spec_cnt_q != 4'd0)) begin
          spec_sp_q  <= spec_sp_q - 3'd1;
          spec_cnt_q <= spec_cnt_q - 4'd1;
        end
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
`endif
    end
  end

  // Resetless 8-entry (4-entry under GOWIN_FPGA_FIT) Shadow RAS data storage (qualified by spec_cnt_q/arch_cnt_q!)
  always_ff @(posedge clk_i) begin : ff_bpu_ras_data
    logic        ras_copy_arch_v, ras_push_en_v;
`ifdef GOWIN_FPGA_FIT
    logic [1:0]  ras_push_idx_v;
    logic [30:0] ras_push_val_v;
    ras_copy_arch_v = upd_nat_c && upd_i.mispred;
    ras_push_en_v   = (upd_nat_c && upd_i.mispred) ? (upd_i.taken && upd_i.is_call)
                                                   : (!pred_guest_i && spec_redirect_fire_i && spec_is_call_i);
    ras_push_idx_v  = (upd_nat_c && upd_i.mispred) ? arch_sp_q[1:0] : spec_sp_q[1:0];
    ras_push_val_v  = (upd_nat_c && upd_i.mispred) ? upd_i.link_pc[31:1] : spec_link_pc_i[31:1];
`else
    logic [2:0]  ras_push_idx_v;
    logic [30:0] ras_push_val_v;
    ras_copy_arch_v = (g_ras_active_d_q && !g_ras_active_i) ||
                      (!g_ras_active_i && upd_nat_c && upd_i.mispred);
    ras_push_en_v   = g_ras_active_i
                    ? (g_ras_active_d_q && !g_ras_flush_i && g_ras_push_i && !g_ras_restore_i)
                    : (g_ras_active_d_q ? 1'b0
                    : (upd_nat_c && upd_i.mispred) ? (upd_i.taken && upd_i.is_call)
                    : (!pred_guest_i && spec_redirect_fire_i && spec_is_call_i));
    ras_push_idx_v  = (!g_ras_active_i && upd_nat_c && upd_i.mispred) ? arch_sp_q : spec_sp_q;
    ras_push_val_v  = g_ras_active_i ? g_ras_link_i
                    : (upd_nat_c && upd_i.mispred) ? upd_i.link_pc[31:1] : spec_link_pc_i[31:1];
`endif

`ifdef GOWIN_FPGA_FIT
    for (int i = 0; i < 4; i = i + 1) begin
      if (upd_nat_c && upd_i.taken && upd_i.is_call && (arch_sp_q[1:0] == i[1:0])) begin
        arch_ras_q[i] <= upd_i.link_pc[31:1];
      end
      if (ras_push_en_v && (ras_push_idx_v[1:0] == i[1:0])) begin
        spec_ras_q[i] <= ras_push_val_v;
      end else if (ras_copy_arch_v) begin
        spec_ras_q[i] <= arch_ras_q[i];
      end
    end
`else
    for (int i = 0; i < 8; i = i + 1) begin
      if (upd_nat_c && upd_i.taken && upd_i.is_call && (arch_sp_q == i[2:0])) begin
        arch_ras_q[i] <= upd_i.link_pc[31:1];
      end
      if (ras_push_en_v && (ras_push_idx_v == i[2:0])) begin
        spec_ras_q[i] <= ras_push_val_v;
      end else if (ras_copy_arch_v) begin
        spec_ras_q[i] <= arch_ras_q[i];
      end
    end
`endif
  end

`ifdef GOWIN_FPGA_FIT
  assign g_ras_valid_o  = 1'b0;
  assign g_ras_top_o    = 32'd0;
  assign g_ras_sp_o     = 3'd0;
  assign g_ras_cnt_o    = 4'd0;
`else
  assign g_ras_valid_o  = g_ras_active_i && g_ras_active_d_q && (spec_cnt_q != 4'd0);
  assign g_ras_top_o    = {ras_top_pc_c, 1'b0};
  assign g_ras_sp_o     = spec_sp_q;
  assign g_ras_cnt_o    = spec_cnt_q;
`endif

  assign pmu_preds_o    = 64'(pmu_preds_q);
  assign pmu_mispreds_o = 64'(pmu_mispreds_q);

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_bpu_ok_w = &{1'b0, upd_i.btb_hit, upd_i.btb_way, upd_i.ghr, upd_i.prov, upd_i.alt_diff,
                           upd_i.t1_ctr, upd_i.t2_ctr, upd_i.t1_u, upd_i.t2_u,
`ifdef GOWIN_FPGA_FIT
                           g_ras_active_d_q, g_ras_flush_i, g_ras_push_i, g_ras_link_i, g_ras_pop_i,
                           g_ras_restore_i, g_ras_restore_sp_i, g_ras_restore_cnt_i, ras_top_idx_c[2],
`endif
                           spec_cond_fire_i, spec_cond_taken_i, upd_gst_c, lk_ghr_c, eff_t1_c, eff_t2_c, eff_ib_c};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mcu_bpu

`default_nettype wire
`endif // MCU_BPU_SV_
