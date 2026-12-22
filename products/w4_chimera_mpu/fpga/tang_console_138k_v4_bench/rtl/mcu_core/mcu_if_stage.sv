// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_if_stage.sv -- Zero-Bubble BPU Instruction Fetch Stage (IF1/IF2) +
// 32 KiB Direct-Mapped L1 I-Cache + Independent AXI4 4-Beat Burst Refill Master
// + 16-Byte Guest/Slow Sliding Buffer (`IBUF`).
//
// Key v4.1 High-IPC Upgrades:
//   1. IF1/IF2 Zero-Bubble BPU: BPU lookup fires in IF1 in parallel with I-Cache
//      / BRAM read; predicted-taken branches redirect in IF2 with ZERO bubbles!
//   2. Seamless 8-Byte Crossing Lookahead: prefetches `nib_base + 2` on the
//      exact cycle `nif_cross8_c` consumes `nib_hi_q`, sustaining 1.00 IPC on
//      dense 32-bit RV64 instruction streams!
//   3. Dedicated AXI4 Read-Only Master (`imem_ar*`, `imem_r*`): 4-beat `ARLEN=3`
//      bursts directly to `tang_axi4_xbar` M0 (`tang_xip_cache_prefetch` /
//      `tang_l2_cache_64k`), 100% decoupled from D-Side reads & Posted STB writes!
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef MCU_IF_STAGE_SV_
`define MCU_IF_STAGE_SV_

`default_nettype none

module mcu_if_stage #(
    parameter logic [63:0] RESET_PC = 64'h0000_0000_8000_0000
) (
    input  logic                    clk_i,
    input  logic                    rst_i,

    // Dedicated Port-A True Dual-Port BRAM I-Fetch Interface (16 KiB Stage-0)
    output logic                    bram_if_en_o,
    output logic [31:0]             bram_if_adr_o,
    input  logic [63:0]             bram_if_dat_i,

    // L1 I-Cache Invalidation (`FENCE.I`) & 64-bit Hardware PMU
    input  logic                    ic_flush_i,
    output logic                    ic_fill_busy_o,
    output logic [63:0]             ic_pmu_hits_o,
    output logic [63:0]             ic_pmu_misses_o,

    // Native High-IPC Pipeline (`CORE_NPIPE`) Control & IF1/IF2 BPU Coupling
    input  logic                    in_npipe_i,
    input  logic                    np_enter_i,
    input  logic [63:0]             enter_pc_i,
    input  logic                    np_stall_id_i,
    input  logic                    np_ex_redir_i,
    input  logic [63:0]             np_ex_redir_tgt_i,
    input  logic                    mstatus_fs_on_i,
    input  logic                    frm_legal_i,

    // BPU Lookup Drive (IF1) & Prediction Return (IF2)
    output logic                    bpu_pred_en_o,
    output logic [63:0]             bpu_pred_pc_o,
    input  mcu_core_pkg::bpu_pred_t bpu_pred_i,
    output logic                    bpu_spec_redir_o,
    output logic                    bpu_spec_is_call_o,
    output logic                    bpu_spec_is_ret_o,
    output logic [63:0]             bpu_spec_link_pc_o,
    output logic                    bpu_spec_cond_o,
    output logic                    bpu_spec_cond_taken_o,

    output logic [63:0]             nif_pc_o,
    output logic [63:0]             nif_next_pc_o,
    output logic [31:0]             nif_word32_o,
    output logic                    nif_is_rvc_o,
    output logic                    nif_in_bram_o,
    output logic                    nif_ready_o,
    output logic                    nif_consume_o,
    output logic                    nif_acc_err_o,
    output logic                    nif_acc_err_hi_o,
    output logic [3:0]              nif_exc_cause_o,
    output mcu_core_pkg::bpu_pred_t nif_pred_o,
    // Canonical W1.5 Sidecar Pipe-1 Dual-Issue Fetch Outputs
    output logic                    nif_p1_valid_o,
    output logic [31:0]             nif_p1_word32_o,
    output logic                    nif_p1_is_rvc_o,

    // General / Guest 16-Byte Sliding Buffer (`IBUF`) Lookup & Refill
    input  logic [63:0]             lookup_pc_i,
    input  logic                    ibuf_inval_i,
    input  logic                    ibuf_refill_start_i,
    input  logic                    ibuf_hi_oob_i     = 1'b0,
    input  logic                    ibuf_for_guest_i  = 1'b0,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]             ibuf_refill_pc_i,
    /* verilator lint_on UNUSEDSIGNAL */

    output logic                    ibuf_hit_o,
    output logic [63:0]             ibuf_win64_o,
    output logic                    ibuf_fetch_is_rvc_o,
    output logic                    ibuf_refill_busy_o,
    output logic                    ibuf_refill_done_o,
    output logic                    ibuf_refill_err_o,
    output logic [3:0]              ibuf_refill_cause_o,
    output logic [63:0]             ibuf_refill_tval_o,
    output logic                    ibuf_hi_err_o,
    output logic [3:0]              ibuf_hi_err_lim_o,
    output logic [3:0]              ibuf_hi_err_cause_o,
    output logic [63:0]             ibuf_hi_err_tval_o,
    output logic [63:0]             ibuf_pa0_o,

    // v5.5 I-Side Micro-ITLB / MMU + PMP Interface (0-cycle bypass when Bare/M!)
    input  logic                    mmu_if_en_i       = 1'b0,
    input  logic                    pmp_if_en_i       = 1'b0,
    output logic                    immu_req_valid_o,
    output logic [63:0]             immu_va_o,
    output logic [3:0]              immu_bytes_o,
    output logic                    immu_cancel_o,
    output logic                    immu_uitlb_hit_inc_o,
    input  logic                    immu_hit_i        = 1'b1,
    input  logic [63:0]             immu_pa_i         = 64'd0,
    input  logic [1:0]              immu_pbmt_i       = 2'b00,
    input  logic                    immu_pmp_ok_i     = 1'b1,
    input  logic                    immu_pmp_uni_i    = 1'b1,
`ifdef GOWIN_FPGA_FIT
    input  logic                    immu_pmp_gnt_i    = 1'b1,
`endif
    input  logic                    immu_rsp_valid_i  = 1'b0,
    input  logic [63:0]             immu_rsp_pa_i     = 64'd0,
    input  logic [1:0]              immu_rsp_pbmt_i   = 2'b00,
    input  logic                    immu_rsp_fault_i  = 1'b0,
    input  logic [3:0]              immu_rsp_cause_i  = 4'd0,
    input  logic [63:0]             immu_rsp_tval_i   = 64'd0,

    // Dedicated AXI4 Read-Only Master (M0 on `tang_axi4_xbar`, supports ARLEN=0/3!)
    output logic                    imem_arvalid_o,
    input  logic                    imem_arready_i,
    output logic [63:0]             imem_araddr_o,
    output logic [7:0]              imem_arlen_o,
    input  logic                    imem_rvalid_i,
    output logic                    imem_rready_o,
    input  logic [63:0]             imem_rdata_i,
    input  logic [1:0]              imem_rresp_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                    imem_rlast_i,
    input  logic                    mbist_en_i        = 1'b0,
    input  logic                    mbist_we_i        = 1'b0,
    input  logic [3:0]              mbist_sel_i       = 4'd0,
    input  logic [8:0]              mbist_addr_i      = 9'd0,
    input  logic [63:0]             mbist_din_i       = 64'd0,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [63:0]             mbist_dout_o
);

  import mcu_core_pkg::*;
  assign mbist_dout_o = 64'd0;

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic is_bram_pc(input logic [63:0] a);
    return (a[63:14] == 50'h0000_0000_20000); // 16 KiB Stage-0 BRAM
  endfunction

  function automatic logic is_ic_pc(input logic [63:0] a);
    return (a[63:24] == 40'h0000_0000_20) || // 16 MiB SPI Flash XIP (CS0#)
           (a[63:24] == 40'h0000_0000_30) || // 16 MiB QSPI PSRAM XIP (CS1#)
           (a[63:30] == 34'h0000_0000_1);    // 1 GiB Main SRAM / DDR3 SDRAM
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic logic is_npipe_pc(input logic [63:0] a);
    return is_bram_pc(a) || is_ic_pc(a);
  endfunction

  // =========================================================================
  // 1. 32 KiB Direct-Mapped L1 I-Cache (`mcu_icache_32k`)
  // =========================================================================
  logic        ic_rd_en_c;
  logic [28:0] ic_rd_adr_c;
  logic        ic_rd_hit_w;
  logic [63:0] ic_rd_dat_w;

  logic        ic_fill_active_q;
  logic        ic_fill_abort_q;
  logic        ic_fill_for_ibuf_q;
  logic        ic_fill_err_q;
  logic        ic_ar_sent_q;
  (* syn_maxfan = 32 *) logic [26:0] ic_fill_line_q; // 32-byte line base = pc[31:5]
  logic [1:0]  ic_fill_beat_q;    // 0..3 (4 x 64b beats = 32B line)
  logic [1:0]  ic_fill_want_off_q;
  logic        ic_fill_slot_q;    // 0 -> nib_lo_q, 1 -> nib_hi_q
  logic [63:0] ic_fill_want_dat_q;

  typedef enum logic [3:0] {
    IBUF_IDLE        = 4'd0,
    IBUF_RD0         = 4'd1,
    IBUF_RD1         = 4'd2,
    IBUF_IC0         = 4'd3,
    IBUF_IC1         = 4'd4,
    IBUF_IC0_REQ     = 4'd5,
    IBUF_IC1_REQ     = 4'd6,
    IBUF_XL0         = 4'd7,
    IBUF_PMP_HI      = 4'd8,
    IBUF_XL1         = 4'd9,
    IBUF_ABORT_DRAIN = 4'd10
  } ibuf_st_e;

  ibuf_st_e    ibuf_st_q;

  wire         imem_err_c     = (imem_rresp_i != 2'b00);
  wire         ic_wr_en_c     = ic_fill_active_q && ic_ar_sent_q && imem_rvalid_i &&
                                !imem_err_c && !ic_fill_err_q && !ic_fill_abort_q && !ic_flush_i &&
                                !(ic_fill_for_ibuf_q && (ibuf_inval_i || (ibuf_st_q == IBUF_ABORT_DRAIN)));
  wire         ic_wr_commit_c = ic_wr_en_c && (ic_fill_beat_q == 2'd3);
  wire [28:0]  ic_wr_adr_c    = {ic_fill_line_q, ic_fill_beat_q};
  logic        ic_pmu_hit_c;
  logic        ic_pmu_miss_c;

  mcu_icache_32k u_icache (
      .clk_i            (clk_i),
      .rst_i            (rst_i),
      .flush_i          (ic_flush_i),
      .rd_en_i          (ic_rd_en_c),
      .rd_adr_i         (ic_rd_adr_c),
      .rd_hit_o         (ic_rd_hit_w),
      .rd_dat_o         (ic_rd_dat_w),
      .wr_en_i          (ic_wr_en_c),
      .wr_adr_i         (ic_wr_adr_c),
      .wr_dat_i         (imem_rdata_i),
      .wr_commit_line_i (ic_wr_commit_c),
      .pmu_hit_inc_i    (ic_pmu_hit_c),
      .pmu_miss_inc_i   (ic_pmu_miss_c),
      .pmu_hits_o       (ic_pmu_hits_o),
      .pmu_misses_o     (ic_pmu_misses_o)
  );

  // =========================================================================
  // 2. Unified NPIPE 16-Byte Streaming Buffer + IF2 Zero-Bubble BPU Redirect!
  // =========================================================================
  logic [63:0] nif_pc_q;
  logic [60:0] nib_base_q;
  logic [63:0] nib_lo_q;
  logic [63:0] nib_hi_q;
  logic        nib_v0_q;
  logic        nib_v1_q;
  logic        nib_err0_q;
  logic        nib_err1_q;
  logic        nif_req_v_q;
  logic        nif_req_slot_q;
  logic        nif_req_is_ic_q;
  logic [28:0] nif_req_adr_q;

  logic        if_bpu_held_q;
  bpu_pred_t   if_bpu_hold_q;

  wire         ibuf_axi_busy_c = (ibuf_st_q == IBUF_RD0) || (ibuf_st_q == IBUF_RD1) ||
                                 ((ibuf_st_q == IBUF_ABORT_DRAIN) && !ic_fill_active_q);
  wire         if_xl_active_c = mmu_if_en_i || pmp_if_en_i;
  wire         nif_req_hit_c  = nif_req_v_q && (nif_req_is_ic_q ? ic_rd_hit_w : 1'b1);
  wire         nif_req_miss_c = in_npipe_i && !ic_fill_active_q && !ibuf_axi_busy_c && nif_req_v_q &&
                                nif_req_is_ic_q && !ic_rd_hit_w && !np_ex_redir_i;
  assign       ic_fill_busy_o = ic_fill_active_q || (nif_req_v_q && nif_req_is_ic_q && !ic_rd_hit_w);
  wire [63:0]  nif_rsp_dat_c  = nif_req_is_ic_q ? ic_rd_dat_w : bram_if_dat_i;

  logic        ibuf_ar_sent_q;
  logic        ibuf_valid_q;
  logic        ibuf_hi_valid_q;
  logic        ibuf_hi_oob_q;
  logic        ibuf_for_guest_q;
  logic        ibuf_hi_err_q;
  logic [3:0]  ibuf_hi_err_lim_q;
  logic [3:0]  ibuf_hi_err_cause_q;
  logic [63:0] ibuf_hi_err_tval_q;
  logic        ibuf_pmp_hi_is_g3_q;
  logic        ibuf_g3_ok_q;
  logic [63:0] ibuf_pc_q;
`ifdef GOWIN_FPGA_FIT
  wire  [63:0] ibuf_base_c    = {ibuf_pc_q[63:3], 3'b000};
  wire  [63:0] ibuf_base_p8_c = {ibuf_pc_q[63:3] + 61'd1, 3'b000};
  logic [29:0] ibuf_pa0_30_q;
  logic [29:0] ibuf_pa1_30_q;
  wire  [63:0] ibuf_pa0_c     = {31'd0, ibuf_pa0_30_q[29], ibuf_pa0_30_q[28:0], 3'b000};
  wire  [63:0] ibuf_pa1_c     = {31'd0, ibuf_pa1_30_q[29], ibuf_pa1_30_q[28:0], 3'b000};
`else
  logic [63:0] ibuf_base_q;
  logic [63:0] ibuf_base_p8_q;
  logic [63:0] ibuf_pa0_q;
  logic [63:0] ibuf_pa1_q;
  wire  [63:0] ibuf_base_c    = ibuf_base_q;
  wire  [63:0] ibuf_base_p8_c = ibuf_base_p8_q;
  wire  [63:0] ibuf_pa0_c     = ibuf_pa0_q;
  wire  [63:0] ibuf_pa1_c     = ibuf_pa1_q;
`endif
  logic [1:0]  ibuf_pbmt0_q;
  logic [1:0]  ibuf_pbmt1_q;
  logic [63:0] ibuf_lo_q;
  logic [63:0] ibuf_hi_q;

  wire ibuf_ic_rd0_c     = !in_npipe_i && !np_enter_i && !ic_fill_active_q && (ibuf_st_q == IBUF_IC0_REQ);
  wire ibuf_ic_rd1_c     = !in_npipe_i && !np_enter_i && !ic_fill_active_q && (ibuf_st_q == IBUF_IC1_REQ);

  assign ic_pmu_hit_c  = (in_npipe_i && !ic_fill_active_q && nif_req_v_q && nif_req_is_ic_q && ic_rd_hit_w) ||
                         (!in_npipe_i && !ic_fill_active_q && ((ibuf_st_q == IBUF_IC0) || (ibuf_st_q == IBUF_IC1)) && ic_rd_hit_w);
  assign ic_pmu_miss_c = ic_wr_commit_c;

  logic [63:0] nif_lo_data_c, nif_hi_data_c;
  logic        nif_lo_v_c, nif_hi_v_c;
  logic [1:0]  nif_off_c;
  logic [31:0] nif_word32_c;
  logic        nif_is_rvc_c;
  logic        nif_in_npipe_c;
  logic        nif_ready_c;
  logic [63:0] nif_next_pc_c;
  logic        nif_cross8_c;
  logic        nif_consume_c;

  assign nif_lo_data_c  = nib_v0_q ? nib_lo_q : nif_rsp_dat_c;
  assign nif_lo_v_c     = nib_v0_q || (nif_req_hit_c && !nif_req_slot_q);
  assign nif_hi_data_c  = nib_v1_q ? nib_hi_q : nif_rsp_dat_c;
  assign nif_hi_v_c     = nib_v1_q || (nif_req_hit_c &&  nif_req_slot_q);
  assign nif_off_c      = nif_pc_q[2:1];

  always_comb begin : comb_nif_align
    unique case (nif_off_c)
      2'd0:    nif_word32_c = nif_lo_data_c[31:0];
      2'd1:    nif_word32_c = nif_lo_data_c[47:16];
      2'd2:    nif_word32_c = nif_lo_data_c[63:32];
      default: nif_word32_c = {nif_hi_data_c[15:0], nif_lo_data_c[63:48]};
    endcase
  end

  wire         nif_cross_pg_c = if_xl_active_c && (nif_pc_q[11:1] == 11'h7FF) && (!nif_lo_v_c || !nif_is_rvc_c);
`ifdef GOWIN_FPGA_FIT
  wire         nif_pmp_gnt_c  = !pmp_if_en_i || immu_pmp_gnt_i;
`else
  wire         nif_pmp_gnt_c  = 1'b1;
`endif
  wire         nif_pmp_err_c  = pmp_if_en_i && immu_hit_i && nif_pmp_gnt_c && (immu_pbmt_i == 2'b00) &&
                                is_npipe_pc(immu_pa_i) && !nif_cross_pg_c && !immu_pmp_ok_i;
  assign nif_is_rvc_c   = (nif_word32_c[1:0] != 2'b11);
  assign nif_in_npipe_c = if_xl_active_c
                        ? (immu_hit_i && (immu_pbmt_i == 2'b00) && is_npipe_pc(immu_pa_i) && !nif_cross_pg_c)
                        : is_npipe_pc(nif_pc_q);
  assign nif_ready_c    = (nif_pmp_err_c && !ic_fill_active_q) ||
                          (nif_in_npipe_c && nif_pmp_gnt_c && !ic_fill_active_q && !nif_req_miss_c && nif_lo_v_c &&
                           (nif_is_rvc_c || (nif_off_c != 2'd3) || nif_hi_v_c));

  // Effective BPU prediction for nif_pc_q (valid RIGHT HERE in IF2!)
  bpu_pred_t eff_bpu_pred_c;
  assign eff_bpu_pred_c = if_bpu_held_q ? if_bpu_hold_q : bpu_pred_i;

  // Fast 18-bit NPIPE region predicate (3 LUTs; valid whenever upper 32 bits are 0)
  function automatic logic is_npipe_pc32_hi(input logic [17:0] pc_hi);
    return (pc_hi == 18'h20000) || (pc_hi[17:10] == 8'h20) ||
           (pc_hi[17:10] == 8'h30) || (pc_hi[17:16] == 2'b01);
  endfunction

  // Pre-computed pure-FF sequential PC & 8B word-base increments (ready at t=4.5ns, off ICache DO path!)
  wire [63:0] nif_pc64_p2_c  = nif_pc_q + 64'd2;
  wire [63:0] nif_pc64_p4_c  = nif_pc_q + 64'd4;
`ifndef GOWIN_FPGA_FIT
  wire [63:0] nif_pc64_p6_c  = nif_pc_q + 64'd6;
  wire [63:0] nif_pc64_p8_c  = nif_pc_q + 64'd8;
`endif
  wire [60:0] nib_base_p1_c  = nib_base_q + 61'd1;
  wire [60:0] nib_base_p2_c  = nib_base_q + 61'd2;

  // ---- Zero-Bubble IF2 Static JAL / C.J Pre-Decoder (full 64-bit canonical VA support!) ----
`ifdef GOWIN_FPGA_FIT
  wire        if2_stat_call_c = 1'b0;
  wire [63:0] if2_stat_tgt_c  = 64'd0;
  wire        stat_jmp_fire_c = 1'b0;
`else
  wire        if2_is_jal32_c = !nif_is_rvc_c && (nif_word32_c[6:0] == 7'b1101111);
  wire        if2_is_cj16_c  =  nif_is_rvc_c && (nif_word32_c[1:0] == 2'b01) && (nif_word32_c[15:13] == 3'b101);
  wire        if2_stat_jmp_c = if2_is_jal32_c || if2_is_cj16_c;
  wire        if2_stat_call_c= if2_is_jal32_c && ((nif_word32_c[11:7] == 5'd1) || (nif_word32_c[11:7] == 5'd5));
  wire [31:0] if2_stat_imm32_c = if2_is_jal32_c
                               ? {{11{nif_word32_c[31]}}, nif_word32_c[31], nif_word32_c[19:12],
                                  nif_word32_c[20], nif_word32_c[30:21], 1'b0}
                               : {{20{nif_word32_c[12]}}, nif_word32_c[12], nif_word32_c[8],
                                  nif_word32_c[10:9], nif_word32_c[6], nif_word32_c[7],
                                  nif_word32_c[2], nif_word32_c[11], nif_word32_c[5:3], 1'b0};
  wire [63:0] if2_stat_tgt_c   = nif_pc_q + {{32{if2_stat_imm32_c[31]}}, if2_stat_imm32_c};
`endif

  // ---- Canonical W1.5 Asymmetric Dual-Issue Pairing (`1 Full Pipe-0 + 0.5 ALU/Jump Pipe-1`) ----
  wire [2:0]   nif_h1_c      = {1'b0, nif_off_c} + (nif_is_rvc_c ? 3'd1 : 3'd2);
  wire [63:0] nif_p0_seq_pc_c= nif_is_rvc_c ? nif_pc64_p2_c : nif_pc64_p4_c;
  wire        bpu_tgt_ok_c   = if_xl_active_c
                             ? (eff_bpu_pred_c.target[63:12] == nif_pc_q[63:12])
                             : is_npipe_pc(eff_bpu_pred_c.target);
  wire        bpu_raw_taken_c= eff_bpu_pred_c.valid && eff_bpu_pred_c.taken && bpu_tgt_ok_c;

  wire nif_acc_err_hi_c  = !nib_err0_q && !nif_pmp_err_c && !nif_is_rvc_c && (nif_off_c == 2'd3) && nib_err1_q;
  wire nif_acc_err_c     = nib_err0_q || nif_acc_err_hi_c || nif_pmp_err_c;
`ifndef GOWIN_FPGA_FIT
  wire if2_stat_ok_c     = if_xl_active_c
                         ? (if2_stat_tgt_c[63:12] == nif_pc_q[63:12])
                         : ((if2_stat_tgt_c[63:32] == 32'd0) && is_npipe_pc32_hi(if2_stat_tgt_c[31:14]));
  wire stat_jmp_fire_c   = if2_stat_jmp_c && if2_stat_ok_c;
`endif

`ifdef GOWIN_FPGA_FIT
  // GW5AST-138B FPGA-Fit: Native Pipe-1 dual-issue disabled (1-wide canonical Pipe-0, zero W1.5 pair decoder!)
  wire [31:0] nif_w1_c       = 32'h0000_0013;
  wire        nif_i1_rvc_c   = 1'b0;
  wire [2:0]  nif_h2_c       = 3'd0;
  wire [63:0] p1_stat_tgt_c  = 64'd0;
  wire        nif_p1_valid_c = 1'b0;
  wire        p1_j_fire_c    = 1'b0;
  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_if_p1_fit_w = &{1'b0, immu_pmp_uni_i, frm_legal_i, mstatus_fs_on_i,
                              nif_h1_c, nif_w1_c, nif_i1_rvc_c, nif_h2_c};
  /* verilator lint_on UNUSEDSIGNAL */
`else
  wire [95:0]  nif_win96_c   = {nif_hi_data_c[47:0], nif_lo_data_c[63:16]};
  logic [31:0] nif_w1_c;
  always_comb begin : comb_nif_w1
    unique case (nif_h1_c)
      3'd1:    nif_w1_c = nif_win96_c[31:0];
      3'd2:    nif_w1_c = nif_win96_c[47:16];
      3'd3:    nif_w1_c = nif_win96_c[63:32];
      3'd4:    nif_w1_c = nif_win96_c[79:48];
      default: nif_w1_c = nif_win96_c[95:64];
    endcase
  end
  wire        nif_i1_rvc_c   = (nif_w1_c[1:0] != 2'b11);
  wire [2:0]  nif_h2_c       = nif_h1_c + (nif_i1_rvc_c ? 3'd1 : 3'd2);
  wire        nif_i1_in_lo_c = (nif_h2_c <= 3'd4);
  wire        nif_i1_avail_c = nif_i1_in_lo_c || nif_hi_v_c;

  // Pipe-1 Static Unconditional Jump (`J` = `JAL x0, imm` or `C.J imm`, 0-bubble fold)
  wire        p1_is_j32_c      = !nif_i1_rvc_c && (nif_w1_c[6:0] == 7'b1101111) && (nif_w1_c[11:7] == 5'd0);
  wire        p1_is_cj16_c     =  nif_i1_rvc_c && (nif_w1_c[1:0] == 2'b01) && (nif_w1_c[15:13] == 3'b101);
  wire        p1_stat_j_c      = p1_is_j32_c || p1_is_cj16_c;
  wire [31:0] p1_stat_imm32_c  = p1_is_j32_c
                               ? {{11{nif_w1_c[31]}}, nif_w1_c[31], nif_w1_c[19:12],
                                  nif_w1_c[20], nif_w1_c[30:21], 1'b0}
                               : {{20{nif_w1_c[12]}}, nif_w1_c[12], nif_w1_c[8],
                                  nif_w1_c[10:9], nif_w1_c[6], nif_w1_c[7],
                                  nif_w1_c[2], nif_w1_c[11], nif_w1_c[5:3], 1'b0};
  wire [63:0] p1_stat_tgt_c    = nif_p0_seq_pc_c + {{32{p1_stat_imm32_c[31]}}, p1_stat_imm32_c};

  // Strict Pipe-0 & Pipe-1 Dual-Issue Eligibility (Int ALU + Disaggregated Scalar FP!) + RAW/WAW Check
  logic p0_dual_ok_c, p0_is_ctrl_c, p0_is_fp_c, p0_wr_fp_c;
  logic p1_alu_ok_c, p1_fp_ok_c, p1_fp_has_r2_c, p1_fp_has_r3_c;
  always_comb begin : comb_w15_elig
    logic [2:0] f3_0, f3_1;
    logic [6:0] f7_0, f7_1;
    logic       p0_rm_ok, p1_rm_ok, p0_fmt_sh, p1_fmt_sh;
    f3_0      = nif_word32_c[14:12];
    f7_0      = nif_word32_c[31:25];
    f3_1      = nif_w1_c[14:12];
    f7_1      = nif_w1_c[31:25];
    p0_rm_ok  = (f3_0 < 3'd5) || ((f3_0 == 3'd7) && frm_legal_i);
    p1_rm_ok  = (f3_1 < 3'd5) || ((f3_1 == 3'd7) && frm_legal_i);
    p0_fmt_sh = (f7_0[1:0] == 2'b00) || (f7_0[1:0] == 2'b10);
    p1_fmt_sh = (f7_1[1:0] == 2'b00) || (f7_1[1:0] == 2'b10);

    p0_dual_ok_c = 1'b0;
    p0_is_ctrl_c = 1'b0;
    p0_is_fp_c   = 1'b0;
    p0_wr_fp_c   = 1'b0;
    if (nif_is_rvc_c) begin
      unique case (nif_word32_c[1:0])
        2'b00: begin
          if (nif_word32_c[15:13] == 3'b000) p0_dual_ok_c = (nif_word32_c[12:5] != 8'd0);
          else if ((nif_word32_c[15:13] == 3'b010) || (nif_word32_c[15:13] == 3'b011) ||
                   (nif_word32_c[15:13] == 3'b110) || (nif_word32_c[15:13] == 3'b111)) p0_dual_ok_c = 1'b1;
        end
        2'b01: begin
          unique case (nif_word32_c[15:13])
            3'b000, 3'b010: p0_dual_ok_c = 1'b1;
            3'b001:         p0_dual_ok_c = (nif_word32_c[11:7] != 5'd0);
            3'b011:         p0_dual_ok_c = ({nif_word32_c[12], nif_word32_c[6:2]} != 6'd0);
            3'b100:         p0_dual_ok_c = (nif_word32_c[11:10] != 2'b11) ||
                                           (!nif_word32_c[12] || (nif_word32_c[6:5] < 2'd2));
            3'b110, 3'b111: begin p0_dual_ok_c = 1'b1; p0_is_ctrl_c = 1'b1; end
            default:        begin p0_dual_ok_c = 1'b0; p0_is_ctrl_c = 1'b1; end
          endcase
        end
        default: begin // 2'b10
          unique case (nif_word32_c[15:13])
            3'b000:         p0_dual_ok_c = 1'b1;
            3'b010, 3'b011: p0_dual_ok_c = (nif_word32_c[11:7] != 5'd0);
            3'b100:         begin p0_dual_ok_c = (nif_word32_c[6:2] != 5'd0); p0_is_ctrl_c = (nif_word32_c[6:2] == 5'd0); end
            3'b110, 3'b111: p0_dual_ok_c = 1'b1;
            default:        p0_dual_ok_c = 1'b0;
          endcase
        end
      endcase
    end else begin
      unique case (nif_word32_c[6:0])
        7'b0110111,
        mosaic_pkg::OP_AUIPC:   p0_dual_ok_c = 1'b1;
        mosaic_pkg::OP_BRANCH:  begin p0_dual_ok_c = (f3_0 != 3'b010) && (f3_0 != 3'b011); p0_is_ctrl_c = 1'b1; end
        mosaic_pkg::OP_LOAD:    p0_dual_ok_c = (f3_0 != 3'b111);
        mosaic_pkg::OP_STORE:   p0_dual_ok_c = (f3_0 <= 3'b011);
        mosaic_pkg::OP_IMM,
        mosaic_pkg::OP_IMM_32:  p0_dual_ok_c = 1'b1;
        mosaic_pkg::OP_MUL_DIV,
        mosaic_pkg::OP_32:      p0_dual_ok_c = !((f7_0 == 7'h01) && f3_0[2]); // Exclude multi-cyc DIV/REM!
        mosaic_pkg::OP_JAL,
        mosaic_pkg::OP_JALR:    p0_is_ctrl_c = 1'b1;
        // Disaggregated Scalar FP (`RV64F + Zfh + Zfbfmin`) on Pipe-0 (pairs with Int ALU OR Pipe-1 FP!)
        mosaic_pkg::OP_LOAD_FP: begin
          p0_is_fp_c   = 1'b1;
          p0_wr_fp_c   = 1'b1;
          p0_dual_ok_c = mstatus_fs_on_i && ((f3_0 == 3'b010) || (f3_0 == 3'b001));
        end
        mosaic_pkg::OP_STORE_FP: begin
          p0_is_fp_c   = 1'b1;
          p0_dual_ok_c = mstatus_fs_on_i && ((f3_0 == 3'b010) || (f3_0 == 3'b001));
        end
        mosaic_pkg::OP_FMADD,
        mosaic_pkg::OP_FMSUB,
        mosaic_pkg::OP_FNMSUB,
        mosaic_pkg::OP_FNMADD: begin
          p0_is_fp_c   = 1'b1;
          p0_wr_fp_c   = 1'b1;
          p0_dual_ok_c = mstatus_fs_on_i && p0_fmt_sh && p0_rm_ok;
        end
        mosaic_pkg::OP_FP: begin
          p0_is_fp_c = 1'b1;
          p0_wr_fp_c = 1'b1;
          if (mstatus_fs_on_i) begin
            case (f7_0[6:2])
              5'b00000, 5'b00001, 5'b00010, 5'b00011: p0_dual_ok_c = p0_fmt_sh && p0_rm_ok;
              5'b01011: p0_dual_ok_c = p0_fmt_sh && p0_rm_ok && (nif_word32_c[24:20] == 5'd0);
              5'b00100: p0_dual_ok_c = p0_fmt_sh && (f3_0 <= 3'd2);
              5'b00101: p0_dual_ok_c = p0_fmt_sh && (f3_0 <= 3'd1);
              5'b01000: p0_dual_ok_c = p0_rm_ok && (
                                         ((f7_0[1:0] == 2'b00) && ((nif_word32_c[24:20] == 5'd2) || (nif_word32_c[24:20] == 5'd6))) ||
                                         ((f7_0[1:0] == 2'b10) && (nif_word32_c[24:20] == 5'd0)) ||
                                         ((f7_0[1:0] == 2'b10) && (nif_word32_c[24:20] == 5'd8)));
              5'b11010: p0_dual_ok_c = p0_fmt_sh && p0_rm_ok && (nif_word32_c[24:20] <= 5'd3);
              5'b11110: p0_dual_ok_c = p0_fmt_sh && (f3_0 == 3'd0) && (nif_word32_c[24:20] == 5'd0);
              default:  p0_dual_ok_c = 1'b0;
            endcase
          end
        end
        default: p0_dual_ok_c = 1'b0;
      endcase
    end

    // Pipe-1 Canonical Sidecar Eligibility (Int ALU OR Disaggregated Lane-1 Scalar FP!)
    p1_alu_ok_c    = 1'b0;
    p1_fp_ok_c     = 1'b0;
    p1_fp_has_r2_c = 1'b0;
    p1_fp_has_r3_c = 1'b0;
    if (nif_i1_rvc_c) begin
      unique case (nif_w1_c[1:0])
        2'b00: p1_alu_ok_c = (nif_w1_c[15:13] == 3'b000) && (nif_w1_c[12:5] != 8'd0);
        2'b01: begin
          unique case (nif_w1_c[15:13])
            3'b000, 3'b010: p1_alu_ok_c = 1'b1;
            3'b001:         p1_alu_ok_c = (nif_w1_c[11:7] != 5'd0);
            3'b011:         p1_alu_ok_c = ({nif_w1_c[12], nif_w1_c[6:2]} != 6'd0);
            3'b100:         p1_alu_ok_c = (nif_w1_c[11:10] != 2'b11) ||
                                          (!nif_w1_c[12] || (nif_w1_c[6:5] < 2'd2));
            default:        p1_alu_ok_c = 1'b0;
          endcase
        end
        default: begin // 2'b10
          if (nif_w1_c[15:13] == 3'b000)      p1_alu_ok_c = 1'b1;
          else if (nif_w1_c[15:13] == 3'b100) p1_alu_ok_c = (nif_w1_c[6:2] != 5'd0);
        end
      endcase
    end else begin
      unique case (nif_w1_c[6:0])
        7'b0110111,
        mosaic_pkg::OP_AUIPC: p1_alu_ok_c = 1'b1;
        mosaic_pkg::OP_IMM: begin
          unique case (f3_1)
            3'b000, 3'b010, 3'b011, 3'b100, 3'b110, 3'b111: p1_alu_ok_c = 1'b1;
            3'b001: p1_alu_ok_c = (nif_w1_c[31:26] == 6'h00) || (nif_w1_c[31:26] == 6'b010010) ||
                                  (nif_w1_c[31:26] == 6'b011010) || (nif_w1_c[31:26] == 6'b001010) ||
                                  (nif_w1_c[31:20] == 12'h604) || (nif_w1_c[31:20] == 12'h605);
            3'b101: p1_alu_ok_c = (nif_w1_c[31:26] == 6'h00) || (nif_w1_c[31:26] == 6'h10) ||
                                  (nif_w1_c[31:26] == 6'b010010) ||
                                  (nif_w1_c[31:20] == 12'h287) || (nif_w1_c[31:20] == 12'h6B8);
            default: p1_alu_ok_c = 1'b0;
          endcase
        end
        mosaic_pkg::OP_IMM_32: begin
          unique case (f3_1)
            3'b000: p1_alu_ok_c = 1'b1;
            3'b001: p1_alu_ok_c = (f7_1 == 7'h00) || (nif_w1_c[31:26] == 6'b000010);
            3'b101: p1_alu_ok_c = (f7_1 == 7'h00) || (f7_1 == 7'h20);
            default: p1_alu_ok_c = 1'b0;
          endcase
        end
        mosaic_pkg::OP_MUL_DIV: begin
          unique case (f7_1)
            7'h00:      p1_alu_ok_c = 1'b1;
            7'h20:      p1_alu_ok_c = (f3_1 == 3'b000) || (f3_1 == 3'b101) || (f3_1 == 3'b100) ||
                                      (f3_1 == 3'b110) || (f3_1 == 3'b111);
            7'b0010000: p1_alu_ok_c = (f3_1 == 3'b010) || (f3_1 == 3'b100) || (f3_1 == 3'b110);
            7'b0000101: p1_alu_ok_c = f3_1[2];
            7'b0100100: p1_alu_ok_c = (f3_1 == 3'b001) || (f3_1 == 3'b101);
            7'b0110100,
            7'b0010100: p1_alu_ok_c = (f3_1 == 3'b001);
            7'b0000111: p1_alu_ok_c = (f3_1 == 3'b101) || (f3_1 == 3'b111);
            default:    p1_alu_ok_c = 1'b0;
          endcase
        end
        mosaic_pkg::OP_32: begin
          unique case (f7_1)
            7'h00:      p1_alu_ok_c = (f3_1 == 3'b000) || (f3_1 == 3'b001) || (f3_1 == 3'b101);
            7'h20:      p1_alu_ok_c = (f3_1 == 3'b000) || (f3_1 == 3'b101);
            7'b0000100: p1_alu_ok_c = (f3_1 == 3'b000) || ((f3_1 == 3'b100) && (nif_w1_c[24:20] == 5'd0));
            7'b0010000: p1_alu_ok_c = (f3_1 == 3'b010) || (f3_1 == 3'b100) || (f3_1 == 3'b110);
            default:    p1_alu_ok_c = 1'b0;
          endcase
        end
`ifndef GOWIN_FPGA_FIT
        // Disaggregated Scalar FP on Pipe-1 (`u_fp_lane1`, `2x FP32 FMA/cyc` & `FLW/Int + FP`!)
        mosaic_pkg::OP_FMADD,
        mosaic_pkg::OP_FMSUB,
        mosaic_pkg::OP_FNMSUB,
        mosaic_pkg::OP_FNMADD: begin
          p1_fp_ok_c     = mstatus_fs_on_i && p1_fmt_sh && p1_rm_ok;
          p1_fp_has_r2_c = 1'b1;
          p1_fp_has_r3_c = 1'b1;
        end
        mosaic_pkg::OP_FP: begin
          if (mstatus_fs_on_i && p1_fmt_sh) begin
            case (f7_1[6:2])
              5'b00000, 5'b00001, 5'b00010: begin p1_fp_ok_c = p1_rm_ok;     p1_fp_has_r2_c = 1'b1; end
              5'b00100:                     begin p1_fp_ok_c = (f3_1 <= 3'd2); p1_fp_has_r2_c = 1'b1; end
              5'b00101:                     begin p1_fp_ok_c = (f3_1 <= 3'd1); p1_fp_has_r2_c = 1'b1; end
              default: ;
            endcase
          end
        end
`endif
        default: p1_alu_ok_c = 1'b0;
      endcase
    end
  end

  wire [4:0] p0_rd_c        = pre_extract_rd(nif_word32_c);
  wire [4:0] p1_rd_c        = pre_extract_rd(nif_w1_c);
  wire [9:0] p1_rs12_c      = pre_extract_rs1_rs2(nif_w1_c[24:0]);
  wire       p1_has_r1_c    = nif_i1_rvc_c || ((nif_w1_c[6:0] != 7'b0110111) && (nif_w1_c[6:0] != mosaic_pkg::OP_AUIPC));
  wire       p1_has_r2_c    = nif_i1_rvc_c
                            ? !((nif_w1_c[1:0] == 2'b01) && (nif_w1_c[15:13] == 3'b100) && (nif_w1_c[11:10] != 2'b11))
                            : ((nif_w1_c[6:0] == mosaic_pkg::OP_MUL_DIV) || (nif_w1_c[6:0] == mosaic_pkg::OP_32));
  wire       int_pair_haz_c = !p0_is_fp_c && (p0_rd_c != 5'd0) &&
                              ((p1_has_r1_c && (p1_rs12_c[4:0] == p0_rd_c)) ||
                               (p1_has_r2_c && (p1_rs12_c[9:5] == p0_rd_c)) ||
                               (p1_rd_c == p0_rd_c));
  wire       fp_pair_haz_c  = p0_wr_fp_c &&
                              ((nif_w1_c[19:15] == nif_word32_c[11:7]) ||
                               (p1_fp_has_r2_c && (nif_w1_c[24:20] == nif_word32_c[11:7])) ||
                               (p1_fp_has_r3_c && (nif_w1_c[31:27] == nif_word32_c[11:7])) ||
                               (nif_w1_c[11:7] == nif_word32_c[11:7]));

  // Remove redundant `!stat_jmp_fire_c` from `nif_p1_valid_c` (p0_dual_ok_c is ALREADY 0 for JAL/C.J!)
  // and pre-mux pure-FF `nif_pc32_p{2,4,6,8}` + 3-bit `nif_cross8_c` (severs adder chain from ICache DO!)
  // Note: faulting nib_lo/hi slots hold NOP (0x0000_0013), so stat_jmp/p1_j are already 0 on nif_acc_err_c!
  wire p1_stat_ok_c      = if_xl_active_c
                         ? (p1_stat_tgt_c[63:12] == nif_pc_q[63:12])
                         : ((p1_stat_tgt_c[63:32] == 32'd0) && is_npipe_pc32_hi(p1_stat_tgt_c[31:14]));
  wire p1_j_ok_c         = p1_stat_j_c && !p0_is_ctrl_c && p1_stat_ok_c;
  wire nif_p1_valid_c    = (!pmp_if_en_i || (immu_pmp_ok_i && immu_pmp_uni_i && (nif_pc_q[11:3] != 9'h1FF))) &&
                           nif_ready_c && !nif_acc_err_c && nif_i1_avail_c &&
                           (nif_i1_in_lo_c || (!nib_err1_q && (!if_xl_active_c || (nib_base_q[8:0] != 9'h1FF)))) &&
                           !bpu_raw_taken_c && p0_dual_ok_c &&
                           ((p1_alu_ok_c && !int_pair_haz_c) ||
                            (p1_fp_ok_c  && !fp_pair_haz_c)  ||
                            p1_j_ok_c);
  wire p1_j_fire_c       = nif_p1_valid_c && p1_j_ok_c;
`endif

`ifdef GOWIN_FPGA_FIT
  assign nif_next_pc_c   = nif_is_rvc_c ? nif_pc64_p2_c : nif_pc64_p4_c;
`else
  assign nif_next_pc_c   = nif_p1_valid_c
                         ? (nif_is_rvc_c ? (nif_i1_rvc_c ? nif_pc64_p4_c : nif_pc64_p6_c)
                                         : (nif_i1_rvc_c ? nif_pc64_p6_c : nif_pc64_p8_c))
                         : (nif_is_rvc_c ? nif_pc64_p2_c : nif_pc64_p4_c);
`endif
  // Exact 3-bit 8B boundary crossing (`off<=3, P0<=2, P1<=2 -> h2<=7`: crosses by +1 iff bit 2 set!)
  assign nif_cross8_c    = nif_p1_valid_c ? nif_h2_c[2] : nif_h1_c[2];
  assign nif_consume_c   = in_npipe_i && nif_ready_c && !np_stall_id_i && !np_ex_redir_i;

  wire        nif_consume_ok_c = nif_consume_c && !nif_acc_err_c;
  wire [63:0] if2_redir_tgt_c  = stat_jmp_fire_c ? if2_stat_tgt_c
                               : p1_j_fire_c     ? p1_stat_tgt_c
                                                 : eff_bpu_pred_c.target;
  wire        bpu_if2_taken_c  = nif_consume_ok_c && (stat_jmp_fire_c || bpu_raw_taken_c || p1_j_fire_c);
  wire [63:0] next_if_pc_c = np_enter_i      ? enter_pc_i
                           : np_ex_redir_i   ? np_ex_redir_tgt_i
                           : bpu_if2_taken_c ? if2_redir_tgt_c
                                             : nif_next_pc_c;

  // Drive IF1 BPU lookup whenever nif_pc_q advances (enter, EX redir, IF2 consume!)
  assign bpu_pred_en_o         = np_enter_i || (in_npipe_i && (np_ex_redir_i || nif_consume_c));
  assign bpu_pred_pc_o         = next_if_pc_c;
  assign bpu_spec_redir_o      = nif_consume_ok_c && (stat_jmp_fire_c || bpu_raw_taken_c);
  assign bpu_spec_is_call_o    = stat_jmp_fire_c ? if2_stat_call_c : eff_bpu_pred_c.is_call;
  assign bpu_spec_is_ret_o     = !stat_jmp_fire_c && eff_bpu_pred_c.is_ret;
  assign bpu_spec_link_pc_o    = nif_p0_seq_pc_c;
  assign bpu_spec_cond_o       = nif_consume_ok_c && !stat_jmp_fire_c && eff_bpu_pred_c.valid && eff_bpu_pred_c.is_cond;
  assign bpu_spec_cond_taken_o = nif_consume_ok_c && bpu_raw_taken_c;

  assign nif_pc_o        = nif_pc_q;
  assign nif_next_pc_o   = nif_p0_seq_pc_c;
  assign nif_word32_o    = nif_pmp_err_c ? 32'h0000_0013 : nif_word32_c;
  assign nif_is_rvc_o    = nif_is_rvc_c;
  assign nif_in_bram_o   = nif_in_npipe_c;
  assign nif_ready_o     = nif_ready_c;
  assign nif_consume_o   = nif_consume_c;
  assign nif_acc_err_o    = nif_acc_err_c;
  assign nif_acc_err_hi_o = nif_acc_err_hi_c;
  assign nif_exc_cause_o  = 4'd1; // NPIPE fetch faults are bus/PMP access faults (Sv39 page faults handled via IBUF_XL0/XL1!)
`ifdef GOWIN_FPGA_FIT
  assign nif_p1_valid_o  = 1'b0;
  assign nif_p1_word32_o = 32'h0000_0013;
  assign nif_p1_is_rvc_o = 1'b0;
`else
  assign nif_p1_valid_o  = nif_p1_valid_c;
  assign nif_p1_word32_o = nif_w1_c;
  assign nif_p1_is_rvc_o = nif_i1_rvc_c;
`endif

  // Drive Micro-ITLB / MMU I-Side Translation & PMP Port (zero combinational loop with np_enter_i!)
  // Aborted IBUF refills immediately assert immu_cancel_o and yield immu_va_o to trap/host lookup!
  always_comb begin : comb_immu_drive
    immu_req_valid_o = 1'b0;
    immu_va_o        = lookup_pc_i;
    immu_bytes_o     = (ibuf_hit_o && !ibuf_fetch_is_rvc_o && (lookup_pc_i[11:1] != 11'h7FF)) ? 4'd4 : 4'd2;
    immu_cancel_o    = ibuf_inval_i && ((ibuf_st_q == IBUF_XL0) || (ibuf_st_q == IBUF_XL1));
    if (!ibuf_inval_i && (ibuf_st_q == IBUF_XL0)) begin
      immu_va_o        = ibuf_pc_q;
      immu_bytes_o     = ibuf_for_guest_q ? 4'd1 : 4'd2;
      immu_req_valid_o = mmu_if_en_i && !immu_hit_i;
    end else if (!ibuf_inval_i && (ibuf_st_q == IBUF_PMP_HI)) begin
      immu_va_o        = ibuf_for_guest_q
                       ? (ibuf_pmp_hi_is_g3_q ? {ibuf_base_p8_c[63:3], 3'b100} : {ibuf_base_c[63:3], 3'b100})
                       : (ibuf_pc_q + 64'd2);
      immu_bytes_o     = ibuf_for_guest_q ? 4'd4 : 4'd2;
    end else if (!ibuf_inval_i && (ibuf_st_q == IBUF_XL1)) begin
      immu_va_o        = ibuf_base_p8_c;
      immu_bytes_o     = ibuf_for_guest_q
                       ? ((ibuf_pc_q[2:0] >= 3'd4) ? 4'd4 : {1'b0, ibuf_pc_q[2:0]})
                       : 4'd2;
      immu_req_valid_o = mmu_if_en_i && !immu_hit_i;
    end else if (in_npipe_i) begin
      immu_va_o        = nif_pc_q;
      immu_bytes_o     = (nif_lo_v_c && !nif_is_rvc_c && (nif_pc_q[11:1] != 11'h7FF)) ? 4'd4 : 4'd2;
    end
  end
  assign immu_uitlb_hit_inc_o = mmu_if_en_i && (
                                  (in_npipe_i && nif_consume_ok_c && immu_hit_i) ||
                                  (!ibuf_inval_i && ((ibuf_st_q == IBUF_XL0) || (ibuf_st_q == IBUF_XL1)) && immu_hit_i && nif_pmp_gnt_c));

  always_comb begin : comb_nif_pred_out
    nif_pred_o        = eff_bpu_pred_c;
    nif_pred_o.taken  = stat_jmp_fire_c || bpu_raw_taken_c;
    nif_pred_o.target = stat_jmp_fire_c ? if2_stat_tgt_c : eff_bpu_pred_c.target;
  end

  // Unified BRAM / L1 I-Cache Fetch Drive (0-bubble on IF2 taken & 8B crossings!)
  logic        nif_next_req_v_c;
  logic        nif_next_req_slot_c;
  logic        nif_next_req_is_ic_c;
  logic [28:0] nif_next_req_adr_c;

  always_comb begin : comb_nif_fetch
    logic        cand_v;
    logic        slot_v;
    logic [28:0] tgt_w_v;
    logic        tgt_hi_zero_v;
    logic        tgt_is_bram_v;
    logic        tgt_is_ic_v;
    logic        do_req_v;
    logic [60:0] look_va_v;

    cand_v        = 1'b0;
    slot_v        = 1'b0;
    tgt_w_v       = 29'h1000_0000;
    tgt_hi_zero_v = 1'b1;
    look_va_v     = 61'd0;

    if (np_enter_i && !ic_fill_active_q) begin
      if (!if_xl_active_c) begin
        cand_v        = 1'b1;
        slot_v        = 1'b0;
        tgt_w_v       = enter_pc_i[31:3];
        tgt_hi_zero_v = (enter_pc_i[63:32] == 32'd0);
      end else if (immu_hit_i && nif_pmp_gnt_c && immu_pmp_ok_i && (immu_pbmt_i == 2'b00)) begin
        cand_v        = 1'b1;
        slot_v        = 1'b0;
        tgt_w_v       = immu_pa_i[31:3];
        tgt_hi_zero_v = (immu_pa_i[63:32] == 32'd0);
      end
    end else if (in_npipe_i && !ic_fill_active_q && !nif_req_miss_c && !nif_pmp_err_c) begin
      if (np_ex_redir_i) begin
        if (!if_xl_active_c) begin
          cand_v        = 1'b1;
          slot_v        = 1'b0;
          tgt_w_v       = np_ex_redir_tgt_i[31:3];
          tgt_hi_zero_v = (np_ex_redir_tgt_i[63:32] == 32'd0);
        end else if (immu_hit_i && (immu_pbmt_i == 2'b00) && (np_ex_redir_tgt_i[63:12] == nif_pc_q[63:12])) begin
          cand_v        = 1'b1;
          slot_v        = 1'b0;
          tgt_w_v       = {immu_pa_i[31:12], np_ex_redir_tgt_i[11:3]};
          tgt_hi_zero_v = (immu_pa_i[63:32] == 32'd0);
        end
      end else if (bpu_if2_taken_c) begin
        // ZERO-BUBBLE IF2 TAKEN BRANCH / STATIC JUMP FETCH (already verified same-page under MMU/PMP!)
        cand_v        = 1'b1;
        slot_v        = 1'b0;
        tgt_w_v       = if_xl_active_c ? {immu_pa_i[31:12], if2_redir_tgt_c[11:3]} : if2_redir_tgt_c[31:3];
        tgt_hi_zero_v = if_xl_active_c ? (immu_pa_i[63:32] == 32'd0) : 1'b1;
      end else if (nif_consume_c && nif_cross8_c && !nif_acc_err_c) begin
        // ZERO-BUBBLE 8B CROSSING LOOKAHEAD (never crosses 4 KiB page under MMU/PMP!)
        look_va_v     = nif_hi_v_c ? nib_base_p2_c : nib_base_p1_c;
        if (!if_xl_active_c || (look_va_v[60:9] == nif_pc_q[63:12])) begin
          cand_v        = 1'b1;
          slot_v        = nif_hi_v_c;
          tgt_w_v       = if_xl_active_c ? {immu_pa_i[31:12], look_va_v[8:0]} : look_va_v[28:0];
          tgt_hi_zero_v = if_xl_active_c ? (immu_pa_i[63:32] == 32'd0) : 1'b1;
        end
      end else if (nif_in_npipe_c && !nif_lo_v_c) begin
        cand_v        = 1'b1;
        slot_v        = 1'b0;
        tgt_w_v       = if_xl_active_c ? {immu_pa_i[31:12], nib_base_q[8:0]} : nib_base_q[28:0];
        tgt_hi_zero_v = if_xl_active_c ? (immu_pa_i[63:32] == 32'd0) : 1'b1;
      end else if (nif_in_npipe_c && !nif_hi_v_c && !nib_err0_q && (!if_xl_active_c || (nib_base_q[8:0] != 9'h1FF))) begin
        cand_v        = 1'b1;
        slot_v        = 1'b1;
        tgt_w_v       = if_xl_active_c ? {immu_pa_i[31:12], nib_base_p1_c[8:0]} : nib_base_p1_c[28:0];
        tgt_hi_zero_v = if_xl_active_c ? (immu_pa_i[63:32] == 32'd0) : 1'b1;
      end
    end

    // Single fast 29-bit region check (PIPT physical address!)
    tgt_is_bram_v = tgt_hi_zero_v && (tgt_w_v[28:11] == 18'h20000);
    tgt_is_ic_v   = tgt_hi_zero_v && ((tgt_w_v[28:21] == 8'h20) || (tgt_w_v[28:21] == 8'h30) || (tgt_w_v[28:27] == 2'b01));
    do_req_v      = cand_v && (tgt_is_bram_v || tgt_is_ic_v);

    nif_next_req_v_c     = do_req_v;
    nif_next_req_slot_c  = slot_v;
    nif_next_req_is_ic_c = cand_v && tgt_is_ic_v;
    nif_next_req_adr_c   = tgt_w_v;

    bram_if_en_o         = cand_v && tgt_is_bram_v;
    bram_if_adr_o        = {tgt_w_v, 3'b000};
    ic_rd_en_c           = (cand_v && tgt_is_ic_v) || ibuf_ic_rd0_c || ibuf_ic_rd1_c;
    ic_rd_adr_c          = (cand_v && tgt_is_ic_v) ? tgt_w_v
                         : (ibuf_st_q == IBUF_IC1_REQ) ? ibuf_pa1_c[31:3] : ibuf_pa0_c[31:3];
  end

  // =========================================================================
  // 3. General / Guest 16-Byte Sliding Buffer (`IBUF`) + Shared 32 KiB I$ Refill!
  // =========================================================================
  logic [127:0] ibuf_cat128_c;
  assign ibuf_cat128_c       = {ibuf_hi_q, ibuf_lo_q};
  assign ibuf_win64_o        = ibuf_cat128_c[{1'b0, lookup_pc_i[2:0], 3'b000} +: 64];
  assign ibuf_fetch_is_rvc_o = (ibuf_win64_o[1:0] != 2'b11);
  // Require hi word valid whenever a 32-bit native insn at +6 or non-zero guest offset spans into hi!
  wire   ibuf_needs_hi_now_c = ibuf_for_guest_i
                             ? (lookup_pc_i[2:0] != 3'd0)
                             : ((lookup_pc_i[2:1] == 2'd3) && !ibuf_fetch_is_rvc_o);
  wire   ibuf_xl_exact_ok_c  = !if_xl_active_c ||
                               (ibuf_for_guest_i
                                ? (!ibuf_hi_err_q &&
                                   (!pmp_if_en_i || ((lookup_pc_i[2:0] >= ibuf_pc_q[2:0]) &&
                                                     ((lookup_pc_i[2:0] <= 3'd4) || ibuf_g3_ok_q))))
                                : ((lookup_pc_i[11:3] != 9'h1FF) || (lookup_pc_i == ibuf_pc_q)));
  assign ibuf_hit_o          = ibuf_valid_q && ({lookup_pc_i[63:3], 3'b000} == ibuf_base_c) &&
                               (ibuf_for_guest_q == ibuf_for_guest_i) &&
                               (ibuf_hi_valid_q || !ibuf_needs_hi_now_c) && ibuf_xl_exact_ok_c;
  assign ibuf_refill_busy_o  = (ibuf_st_q != IBUF_IDLE);
  assign ibuf_hi_err_o       = ibuf_hi_err_q;
  assign ibuf_hi_err_lim_o   = ibuf_hi_err_lim_q;
  assign ibuf_hi_err_cause_o = ibuf_hi_err_cause_q;
  assign ibuf_hi_err_tval_o  = ibuf_hi_err_tval_q;
  assign ibuf_pa0_o          = ibuf_pa0_c;

  // Dedicated M0 AXI4 Read-Only Master (4-beat 32B I$ burst OR 1-beat non-IC IBUF, strictly PHYSICAL!)
  assign imem_arvalid_o = ic_fill_active_q ? !ic_ar_sent_q
                                           : (ibuf_axi_busy_c && !ibuf_ar_sent_q);
  assign imem_araddr_o  = ic_fill_active_q ? {32'd0, ic_fill_line_q, 5'b00000}
                                           : ((ibuf_st_q == IBUF_RD1) ? ibuf_pa1_c : ibuf_pa0_c);
  assign imem_arlen_o   = ic_fill_active_q ? 8'd3 : 8'd0;
  assign imem_rready_o  = 1'b1;

  // =========================================================================
  // 4. Sequential Update
  // =========================================================================
`ifdef GOWIN_FPGA_FIT
  wire [60:0] refill_p1_w61_c  = ibuf_refill_pc_i[63:3] + 61'd1;
  wire        ic_fill_done_c   = ic_fill_active_q && ic_ar_sent_q && imem_rvalid_i &&
                                 (imem_rlast_i || (ic_fill_beat_q == 2'd3));
  wire        ic_fill_nib_wr_c = ic_fill_done_c && !ic_fill_for_ibuf_q && !ic_fill_abort_q &&
                                 !ic_flush_i && !np_ex_redir_i && in_npipe_i;
  wire        nib_normal_c     = !np_enter_i && in_npipe_i && !np_ex_redir_i && !bpu_if2_taken_c;
  wire [63:0] ic_fill_nib_d_c  = (imem_err_c || ic_fill_err_q) ? 64'h0000_0013_0000_0013
                               : ((ic_fill_want_off_q == 2'd3) ? imem_rdata_i : ic_fill_want_dat_q);

  // Reset-free flat datapath FFs under GOWIN_FPGA_FIT (pulls ~600 data bits out of ff_if_stage!)
  always_ff @(posedge clk_i) begin : ff_if_data_fit
    if (ic_fill_active_q && ic_ar_sent_q && imem_rvalid_i && !ic_fill_for_ibuf_q &&
        (ic_fill_beat_q == ic_fill_want_off_q)) begin
      ic_fill_want_dat_q <= imem_rdata_i;
    end
    if (nib_normal_c && !nif_consume_c && !if_bpu_held_q) begin
      if_bpu_hold_q <= bpu_pred_i;
    end
    if (nib_normal_c && nif_consume_c && nif_cross8_c && (nif_next_pc_c[63:3] == nib_base_p1_c)) begin
      nib_lo_q <= nif_hi_data_c;
    end else if (nib_normal_c && nif_req_hit_c && !nif_req_slot_q) begin
      nib_lo_q <= nif_rsp_dat_c;
    end else if (ic_fill_nib_wr_c && !ic_fill_slot_q) begin
      nib_lo_q <= ic_fill_nib_d_c;
    end
    if (nib_normal_c && nif_req_hit_c && nif_req_slot_q) begin
      nib_hi_q <= nif_rsp_dat_c;
    end else if (ic_fill_nib_wr_c && ic_fill_slot_q) begin
      nib_hi_q <= ic_fill_nib_d_c;
    end
    if (!ibuf_inval_i && (ibuf_st_q == IBUF_IDLE) && ibuf_refill_start_i) begin
      ibuf_pc_q <= ibuf_refill_pc_i;
    end
    if (!ibuf_inval_i && !ic_fill_active_q && (ibuf_st_q == IBUF_IC0) && ic_rd_hit_w) begin
      ibuf_lo_q <= ic_rd_dat_w;
    end else if (!ibuf_inval_i && !ic_fill_active_q && (ibuf_st_q == IBUF_RD0) &&
                 ibuf_ar_sent_q && imem_rvalid_i && !imem_err_c) begin
      ibuf_lo_q <= imem_rdata_i;
    end
    if (!ibuf_inval_i && !ic_fill_active_q && (ibuf_st_q == IBUF_IC1) && ic_rd_hit_w) begin
      ibuf_hi_q <= ic_rd_dat_w;
    end else if (!ibuf_inval_i && !ic_fill_active_q && (ibuf_st_q == IBUF_RD1) &&
                 ibuf_ar_sent_q && imem_rvalid_i && !imem_err_c) begin
      ibuf_hi_q <= imem_rdata_i;
    end else if (!ibuf_inval_i && ibuf_hi_oob_q &&
                 (((ibuf_st_q == IBUF_PMP_HI) && nif_pmp_gnt_c && ibuf_for_guest_q &&
                   !ibuf_pmp_hi_is_g3_q && immu_pmp_ok_i) ||
                  (!ic_fill_active_q &&
                   (((ibuf_st_q == IBUF_IC0) && ic_rd_hit_w) ||
                    ((ibuf_st_q == IBUF_RD0) && ibuf_ar_sent_q && imem_rvalid_i && !imem_err_c))))) begin
      ibuf_hi_q <= 64'd0;
    end
    if (ibuf_inval_i && (ibuf_st_q == IBUF_RD1)) begin
      ibuf_pa0_30_q <= ibuf_pa1_30_q;
    end else if (!ibuf_inval_i && (ibuf_st_q == IBUF_IDLE) && ibuf_refill_start_i) begin
      ibuf_pa0_30_q <= {|ibuf_refill_pc_i[63:32], ibuf_refill_pc_i[31:3]};
    end else if (!ibuf_inval_i && (ibuf_st_q == IBUF_XL0) && immu_hit_i && nif_pmp_gnt_c && immu_pmp_ok_i) begin
      ibuf_pa0_30_q <= {|immu_pa_i[63:32], immu_pa_i[31:3]};
    end else if (!ibuf_inval_i && (ibuf_st_q == IBUF_XL0) && !immu_hit_i && immu_rsp_valid_i && !immu_rsp_fault_i) begin
      ibuf_pa0_30_q <= {|immu_rsp_pa_i[63:32], immu_rsp_pa_i[31:3]};
    end
    if (!ibuf_inval_i && (ibuf_st_q == IBUF_IDLE) && ibuf_refill_start_i) begin
      ibuf_pa1_30_q <= {|refill_p1_w61_c[60:29], refill_p1_w61_c[28:0]};
    end else if (!ibuf_inval_i && (ibuf_st_q == IBUF_XL1) && immu_hit_i && nif_pmp_gnt_c && immu_pmp_ok_i) begin
      ibuf_pa1_30_q <= {|immu_pa_i[63:32], immu_pa_i[31:3]};
    end else if (!ibuf_inval_i && (ibuf_st_q == IBUF_XL1) && !immu_hit_i && immu_rsp_valid_i && !immu_rsp_fault_i) begin
      ibuf_pa1_30_q <= {|immu_rsp_pa_i[63:32], immu_rsp_pa_i[31:3]};
    end
  end
`endif

  always_ff @(posedge clk_i) begin : ff_if_stage
    if (rst_i) begin
      nif_pc_q            <= RESET_PC;
      nib_base_q          <= RESET_PC[63:3];
`ifndef GOWIN_FPGA_FIT
      nib_lo_q            <= 64'd0;
      nib_hi_q            <= 64'd0;
`endif
      nib_v0_q            <= 1'b0;
      nib_v1_q            <= 1'b0;
      nib_err0_q          <= 1'b0;
      nib_err1_q          <= 1'b0;
      nif_req_v_q         <= 1'b0;
      nif_req_slot_q      <= 1'b0;
      nif_req_is_ic_q     <= 1'b0;
      nif_req_adr_q       <= RESET_PC[31:3];
      if_bpu_held_q       <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      if_bpu_hold_q       <= '0;
`endif

      ic_fill_active_q    <= 1'b0;
      ic_fill_abort_q     <= 1'b0;
      ic_fill_for_ibuf_q  <= 1'b0;
      ic_fill_err_q       <= 1'b0;
      ic_ar_sent_q        <= 1'b0;
      ic_fill_line_q      <= 27'd0;
      ic_fill_beat_q      <= 2'd0;
      ic_fill_want_off_q  <= 2'd0;
      ic_fill_slot_q      <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      ic_fill_want_dat_q  <= 64'd0;
`endif

      ibuf_st_q           <= IBUF_IDLE;
      ibuf_ar_sent_q      <= 1'b0;
      ibuf_valid_q        <= 1'b0;
      ibuf_hi_valid_q     <= 1'b0;
      ibuf_hi_oob_q       <= 1'b0;
      ibuf_for_guest_q    <= 1'b0;
      ibuf_hi_err_q       <= 1'b0;
      ibuf_hi_err_lim_q   <= 4'd0;
      ibuf_hi_err_cause_q <= 4'd1;
      ibuf_hi_err_tval_q  <= 64'd0;
      ibuf_pmp_hi_is_g3_q <= 1'b0;
      ibuf_g3_ok_q        <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      ibuf_pc_q           <= RESET_PC;
      ibuf_base_q         <= 64'd0;
      ibuf_base_p8_q      <= 64'd8;
      ibuf_pa0_q          <= 64'd0;
      ibuf_pa1_q          <= 64'd8;
`endif
      ibuf_pbmt0_q        <= 2'b00;
      ibuf_pbmt1_q        <= 2'b00;
`ifndef GOWIN_FPGA_FIT
      ibuf_lo_q           <= 64'd0;
      ibuf_hi_q           <= 64'd0;
`endif
      ibuf_refill_done_o  <= 1'b0;
      ibuf_refill_err_o   <= 1'b0;
      ibuf_refill_cause_o <= 4'd1;
      ibuf_refill_tval_o  <= 64'd0;
    end else begin
      ibuf_refill_done_o <= 1'b0;
      ibuf_refill_err_o  <= 1'b0;

      // ---- 32 KiB L1 I-Cache 4-Beat AXI4 Burst Refill FSM (Shared Native + Guest IBUF!) ----
      if (ic_fill_active_q) begin
        if ((!ic_fill_for_ibuf_q && (np_ex_redir_i || !in_npipe_i)) ||
            (ic_fill_for_ibuf_q && (ibuf_inval_i || (ibuf_st_q == IBUF_ABORT_DRAIN))) ||
            ic_flush_i) begin
          ic_fill_abort_q <= 1'b1;
        end
        if (!ic_ar_sent_q) begin
          if (imem_arvalid_o && imem_arready_i) begin
            ic_ar_sent_q   <= 1'b1;
            ic_fill_beat_q <= 2'd0;
          end
        end else if (imem_rvalid_i) begin
          if (imem_err_c) ic_fill_err_q <= 1'b1;
`ifndef GOWIN_FPGA_FIT
          if (!ic_fill_for_ibuf_q && (ic_fill_beat_q == ic_fill_want_off_q)) begin
            ic_fill_want_dat_q <= imem_rdata_i;
          end
`endif
          if (imem_rlast_i || (ic_fill_beat_q == 2'd3)) begin
            ic_ar_sent_q       <= 1'b0;
            ic_fill_active_q   <= 1'b0;
            ic_fill_abort_q    <= 1'b0;
            ic_fill_for_ibuf_q <= 1'b0;
            ic_fill_err_q      <= 1'b0;
            if (ic_fill_for_ibuf_q) begin
              if (ic_fill_abort_q || ibuf_inval_i || (ibuf_st_q == IBUF_ABORT_DRAIN)) begin
                ibuf_valid_q    <= 1'b0;
                ibuf_hi_valid_q <= 1'b0;
                ibuf_hi_err_q   <= 1'b0;
                ibuf_st_q       <= IBUF_IDLE;
              end else if (imem_err_c || ic_fill_err_q) begin
                if (ibuf_for_guest_q && (ibuf_st_q == IBUF_IC1)) begin
`ifndef GOWIN_FPGA_FIT
                  ibuf_hi_q           <= 64'd0;
`endif
                  ibuf_hi_valid_q     <= 1'b0;
                  ibuf_hi_err_q       <= 1'b1;
                  ibuf_hi_err_lim_q   <= 4'd8;
                  ibuf_hi_err_cause_q <= 4'd1;
                  ibuf_hi_err_tval_q  <= ibuf_base_p8_c;
                  ibuf_valid_q        <= 1'b1;
                  ibuf_st_q           <= IBUF_IDLE;
                  ibuf_refill_done_o  <= 1'b1;
                end else begin
                  ibuf_valid_q        <= 1'b0;
                  ibuf_hi_valid_q     <= 1'b0;
                  ibuf_st_q           <= IBUF_IDLE;
                  ibuf_refill_done_o  <= 1'b1;
                  ibuf_refill_err_o   <= 1'b1;
                  ibuf_refill_cause_o <= 4'd1;
                  ibuf_refill_tval_o  <= (ibuf_st_q == IBUF_IC1) ? ibuf_base_p8_c : ibuf_pc_q;
                end
              end else begin
                // Re-read freshly filled I-Cache line cleanly (eliminates 128b 3rd-source mux & beat matcher!)
                ibuf_st_q <= (ibuf_st_q == IBUF_IC0) ? IBUF_IC0_REQ : IBUF_IC1_REQ;
              end
            end else if (!ic_fill_abort_q && !ic_flush_i && !np_ex_redir_i && in_npipe_i) begin
              if (imem_err_c || ic_fill_err_q) begin
                if (!ic_fill_slot_q) begin
`ifndef GOWIN_FPGA_FIT
                  nib_lo_q   <= 64'h0000_0013_0000_0013;
`endif
                  nib_v0_q   <= 1'b1;
                  nib_err0_q <= 1'b1;
                end else begin
`ifndef GOWIN_FPGA_FIT
                  nib_hi_q   <= 64'h0000_0013_0000_0013;
`endif
                  nib_v1_q   <= 1'b1;
                  nib_err1_q <= 1'b1;
                end
              end else begin
                if (!ic_fill_slot_q) begin
`ifndef GOWIN_FPGA_FIT
                  nib_lo_q   <= (ic_fill_want_off_q == 2'd3) ? imem_rdata_i : ic_fill_want_dat_q;
`endif
                  nib_v0_q   <= 1'b1;
                  nib_err0_q <= 1'b0;
                end else begin
`ifndef GOWIN_FPGA_FIT
                  nib_hi_q   <= (ic_fill_want_off_q == 2'd3) ? imem_rdata_i : ic_fill_want_dat_q;
`endif
                  nib_v1_q   <= 1'b1;
                  nib_err1_q <= 1'b0;
                end
              end
            end
          end else begin
            ic_fill_beat_q <= ic_fill_beat_q + 2'd1;
          end
        end
      end else if (nif_req_miss_c) begin
        ic_fill_active_q   <= 1'b1;
        ic_fill_abort_q    <= 1'b0;
        ic_fill_for_ibuf_q <= 1'b0;
        ic_fill_err_q      <= 1'b0;
        ic_ar_sent_q       <= 1'b0;
        ic_fill_line_q     <= nif_req_adr_q[28:2];
        ic_fill_beat_q     <= 2'd0;
        ic_fill_want_off_q <= nif_req_adr_q[1:0];
        ic_fill_slot_q     <= nif_req_slot_q;
        nif_req_v_q        <= 1'b0;
      end

      // ---- Fast NPIPE Port-A BRAM + L1 I-Cache Buffer + IF2 BPU Hold ----
      if (np_enter_i) begin
        nif_pc_q        <= enter_pc_i;
        nib_base_q      <= enter_pc_i[63:3];
        nib_v0_q        <= 1'b0;
        nib_v1_q        <= 1'b0;
        nib_err0_q      <= 1'b0;
        nib_err1_q      <= 1'b0;
        nif_req_v_q     <= ic_fill_active_q ? 1'b0 : nif_next_req_v_c;
        nif_req_slot_q  <= 1'b0;
        nif_req_is_ic_q <= nif_next_req_is_ic_c;
        nif_req_adr_q   <= nif_next_req_adr_c;
        if_bpu_held_q   <= 1'b0;
      end else if (in_npipe_i) begin
        if (np_ex_redir_i) begin
          nif_pc_q        <= np_ex_redir_tgt_i;
          nib_base_q      <= np_ex_redir_tgt_i[63:3];
          nib_v0_q        <= 1'b0;
          nib_v1_q        <= 1'b0;
          nib_err0_q      <= 1'b0;
          nib_err1_q      <= 1'b0;
          nif_req_v_q     <= ic_fill_active_q ? 1'b0 : nif_next_req_v_c;
          nif_req_slot_q  <= 1'b0;
          nif_req_is_ic_q <= nif_next_req_is_ic_c;
          nif_req_adr_q   <= nif_next_req_adr_c;
          if_bpu_held_q   <= 1'b0;
        end else if (bpu_if2_taken_c) begin
          // Zero-Bubble IF2 Taken Branch / Static Jump Redirect!
          nif_pc_q        <= if2_redir_tgt_c;
          nib_base_q      <= if2_redir_tgt_c[63:3];
          nib_v0_q        <= 1'b0;
          nib_v1_q        <= 1'b0;
          nib_err0_q      <= 1'b0;
          nib_err1_q      <= 1'b0;
          nif_req_v_q     <= nif_next_req_v_c;
          nif_req_slot_q  <= 1'b0;
          nif_req_is_ic_q <= nif_next_req_is_ic_c;
          nif_req_adr_q   <= nif_next_req_adr_c;
          if_bpu_held_q   <= 1'b0;
        end else begin
          if (nif_req_hit_c) begin
            if (!nif_req_slot_q) begin
`ifndef GOWIN_FPGA_FIT
              nib_lo_q   <= nif_rsp_dat_c;
`endif
              nib_v0_q   <= 1'b1;
              nib_err0_q <= 1'b0;
            end else begin
`ifndef GOWIN_FPGA_FIT
              nib_hi_q   <= nif_rsp_dat_c;
`endif
              nib_v1_q   <= 1'b1;
              nib_err1_q <= 1'b0;
            end
          end

          if (nif_consume_c) begin
            nif_pc_q      <= nif_next_pc_c;
            if_bpu_held_q <= 1'b0;
            if (nif_cross8_c) begin
              nib_base_q <= nif_next_pc_c[63:3];
              if (nif_next_pc_c[63:3] == (nib_base_q + 61'd1)) begin
`ifndef GOWIN_FPGA_FIT
                nib_lo_q   <= nif_hi_data_c;
`endif
                nib_v0_q   <= nif_hi_v_c;
                nib_err0_q <= nib_v1_q ? nib_err1_q : 1'b0;
              end else begin
                nib_v0_q   <= 1'b0;
                nib_err0_q <= 1'b0;
              end
              nib_v1_q   <= 1'b0;
              nib_err1_q <= 1'b0;
            end
          end else if (!if_bpu_held_q) begin
            // Hold fresh BPU output across IF2 stall or I-Cache miss!
            if_bpu_held_q <= 1'b1;
`ifndef GOWIN_FPGA_FIT
            if_bpu_hold_q <= bpu_pred_i;
`endif
          end

          if (!nif_req_miss_c) begin
            nif_req_v_q     <= nif_next_req_v_c;
            nif_req_slot_q  <= nif_next_req_slot_c;
            nif_req_is_ic_q <= nif_next_req_is_ic_c;
            nif_req_adr_q   <= nif_next_req_adr_c;
          end
        end
      end else begin
        nif_req_v_q   <= 1'b0;
        if_bpu_held_q <= 1'b0;
      end

      // ---- General / Guest 16-Byte Sliding Buffer (`IBUF`, Sv39/PMP-Aware + PIPT Shared 32 KiB I$!) ----
      if (ibuf_inval_i) begin
        ibuf_valid_q        <= 1'b0;
        ibuf_hi_valid_q     <= 1'b0;
        ibuf_hi_err_q       <= 1'b0;
        ibuf_g3_ok_q        <= 1'b0;
        ibuf_pmp_hi_is_g3_q <= 1'b0;
        if ((ibuf_st_q == IBUF_RD0) || (ibuf_st_q == IBUF_RD1)) begin
          if (ic_fill_active_q && !ibuf_ar_sent_q) begin
            ibuf_ar_sent_q <= 1'b0;
            ibuf_st_q      <= IBUF_IDLE;
          end else if (ibuf_ar_sent_q && imem_rvalid_i) begin
            ibuf_ar_sent_q <= 1'b0;
            ibuf_st_q      <= IBUF_IDLE;
          end else begin
            if (!ibuf_ar_sent_q && imem_arvalid_o && imem_arready_i) begin
              ibuf_ar_sent_q <= 1'b1;
            end
`ifndef GOWIN_FPGA_FIT
            if (ibuf_st_q == IBUF_RD1) ibuf_pa0_q <= ibuf_pa1_q;
`endif
            ibuf_st_q <= IBUF_ABORT_DRAIN;
          end
        end else if (((ibuf_st_q == IBUF_IC0) || (ibuf_st_q == IBUF_IC1)) &&
                     ic_fill_active_q && ic_fill_for_ibuf_q) begin
          if (ic_ar_sent_q && imem_rvalid_i && (imem_rlast_i || (ic_fill_beat_q == 2'd3))) begin
            ibuf_st_q <= IBUF_IDLE;
          end else begin
            ibuf_st_q <= IBUF_ABORT_DRAIN;
          end
        end else if (ibuf_st_q == IBUF_ABORT_DRAIN) begin
          if (!ic_fill_active_q) begin
            if (!ibuf_ar_sent_q) begin
              if (imem_arvalid_o && imem_arready_i) ibuf_ar_sent_q <= 1'b1;
            end else if (imem_rvalid_i) begin
              ibuf_ar_sent_q <= 1'b0;
              ibuf_st_q      <= IBUF_IDLE;
            end
          end
        end else begin
          ibuf_ar_sent_q <= 1'b0;
          ibuf_st_q      <= IBUF_IDLE;
        end
      end else if (ibuf_st_q == IBUF_ABORT_DRAIN) begin
        if (!ic_fill_active_q) begin
          if (!ibuf_ar_sent_q) begin
            if (imem_arvalid_o && imem_arready_i) ibuf_ar_sent_q <= 1'b1;
          end else if (imem_rvalid_i) begin
            ibuf_ar_sent_q <= 1'b0;
            ibuf_st_q      <= IBUF_IDLE;
          end
        end
      end else if (ibuf_st_q == IBUF_IDLE) begin
        if (ibuf_refill_start_i) begin
`ifndef GOWIN_FPGA_FIT
          ibuf_pc_q           <= ibuf_refill_pc_i;
          ibuf_base_q         <= {ibuf_refill_pc_i[63:3], 3'b000};
          ibuf_base_p8_q      <= {ibuf_refill_pc_i[63:3] + 61'd1, 3'b000};
          ibuf_pa0_q          <= {ibuf_refill_pc_i[63:3], 3'b000};
          ibuf_pa1_q          <= {ibuf_refill_pc_i[63:3] + 61'd1, 3'b000};
`endif
          ibuf_pbmt0_q        <= 2'b00;
          ibuf_pbmt1_q        <= 2'b00;
          ibuf_valid_q        <= 1'b0;
          ibuf_hi_valid_q     <= 1'b0;
          ibuf_hi_oob_q       <= ibuf_hi_oob_i;
          ibuf_for_guest_q    <= ibuf_for_guest_i;
          ibuf_hi_err_q       <= 1'b0;
          ibuf_hi_err_lim_q   <= 4'd0;
          ibuf_hi_err_cause_q <= 4'd1;
          ibuf_hi_err_tval_q  <= 64'd0;
          ibuf_pmp_hi_is_g3_q <= 1'b0;
          ibuf_g3_ok_q        <= 1'b0;
          ibuf_ar_sent_q      <= 1'b0;
          if (if_xl_active_c) begin
            ibuf_st_q <= IBUF_XL0;
          end else if (!in_npipe_i && !np_enter_i && is_ic_pc(ibuf_refill_pc_i)) begin
            ibuf_st_q <= IBUF_IC0_REQ;
          end else begin
            ibuf_st_q <= IBUF_RD0;
          end
        end
      end else if (ibuf_st_q == IBUF_XL0) begin
        if (immu_hit_i) begin
          if (nif_pmp_gnt_c) begin
            if (!immu_pmp_ok_i) begin
              ibuf_valid_q        <= 1'b0;
              ibuf_st_q           <= IBUF_IDLE;
              ibuf_refill_done_o  <= 1'b1;
              ibuf_refill_err_o   <= 1'b1;
              ibuf_refill_cause_o <= 4'd1;
              ibuf_refill_tval_o  <= ibuf_pc_q;
            end else begin
`ifndef GOWIN_FPGA_FIT
              ibuf_pa0_q   <= {immu_pa_i[63:3], 3'b000};
`endif
              ibuf_pbmt0_q <= immu_pbmt_i;
              if (!in_npipe_i && !np_enter_i && (immu_pbmt_i == 2'b00) && is_ic_pc(immu_pa_i)) begin
                ibuf_st_q <= IBUF_IC0_REQ;
              end else begin
                ibuf_st_q <= IBUF_RD0;
              end
            end
          end
        end else if (immu_rsp_valid_i) begin
          if (immu_rsp_fault_i) begin
            ibuf_valid_q        <= 1'b0;
            ibuf_st_q           <= IBUF_IDLE;
            ibuf_refill_done_o  <= 1'b1;
            ibuf_refill_err_o   <= 1'b1;
            ibuf_refill_cause_o <= immu_rsp_cause_i;
            ibuf_refill_tval_o  <= immu_rsp_tval_i;
          end else begin
`ifndef GOWIN_FPGA_FIT
            ibuf_pa0_q   <= {immu_rsp_pa_i[63:3], 3'b000};
`endif
            ibuf_pbmt0_q <= immu_rsp_pbmt_i;
            if (!in_npipe_i && !np_enter_i && (immu_rsp_pbmt_i == 2'b00) && is_ic_pc(immu_rsp_pa_i)) begin
              ibuf_st_q <= IBUF_IC0_REQ;
            end else begin
              ibuf_st_q <= IBUF_RD0;
            end
          end
        end
      end else if ((ibuf_st_q == IBUF_PMP_HI) && nif_pmp_gnt_c) begin
        if (ibuf_for_guest_q) begin
          if (!ibuf_pmp_hi_is_g3_q) begin
            // Checking granule G1 ([+4..+7]) for guest ops starting at offset 0..3
            if (!immu_pmp_ok_i) begin
`ifndef GOWIN_FPGA_FIT
              ibuf_hi_q           <= 64'd0;
`endif
              ibuf_hi_valid_q     <= 1'b0;
              ibuf_hi_err_q       <= 1'b1;
              ibuf_hi_err_lim_q   <= 4'd4;
              ibuf_hi_err_cause_q <= 4'd1;
              ibuf_hi_err_tval_q  <= {ibuf_base_c[63:3], 3'b100};
              ibuf_valid_q        <= 1'b1;
              ibuf_st_q           <= IBUF_IDLE;
              ibuf_refill_done_o  <= 1'b1;
            end else if (ibuf_hi_oob_q) begin
`ifndef GOWIN_FPGA_FIT
              ibuf_hi_q          <= 64'd0;
`endif
              ibuf_hi_valid_q    <= 1'b1;
              ibuf_valid_q       <= 1'b1;
              ibuf_st_q          <= IBUF_IDLE;
              ibuf_refill_done_o <= 1'b1;
            end else if (ibuf_pc_q[2:0] != 3'd0) begin
              ibuf_st_q <= IBUF_XL1;
            end else begin
`ifndef GOWIN_FPGA_FIT
              ibuf_hi_q          <= 64'd0;
`endif
              ibuf_hi_valid_q    <= 1'b0;
              ibuf_valid_q       <= 1'b1;
              ibuf_st_q          <= IBUF_IDLE;
              ibuf_refill_done_o <= 1'b1;
            end
          end else begin
            // Checking granule G3 ([+12..+15]) for guest ops starting at offset 5..7
            ibuf_pmp_hi_is_g3_q <= 1'b0;
            if (!immu_pmp_ok_i) begin
              ibuf_hi_err_q       <= 1'b1;
              ibuf_hi_err_lim_q   <= 4'd12;
              ibuf_hi_err_cause_q <= 4'd1;
              ibuf_hi_err_tval_q  <= {ibuf_base_p8_c[63:3], 3'b100};
              ibuf_g3_ok_q        <= 1'b0;
            end else begin
              ibuf_hi_err_q       <= 1'b0;
              ibuf_g3_ok_q        <= 1'b1;
            end
            ibuf_hi_valid_q    <= 1'b1;
            ibuf_valid_q       <= 1'b1;
            ibuf_st_q          <= IBUF_IDLE;
            ibuf_refill_done_o <= 1'b1;
          end
        end else if (!immu_pmp_ok_i) begin
          ibuf_valid_q        <= 1'b0;
          ibuf_st_q           <= IBUF_IDLE;
          ibuf_refill_done_o  <= 1'b1;
          ibuf_refill_err_o   <= 1'b1;
          ibuf_refill_cause_o <= 4'd1;
          ibuf_refill_tval_o  <= ibuf_pc_q + 64'd2;
        end else begin
`ifndef GOWIN_FPGA_FIT
          ibuf_hi_q          <= 64'd0;
`endif
          ibuf_hi_valid_q    <= 1'b0;
          ibuf_valid_q       <= 1'b1;
          ibuf_st_q          <= IBUF_IDLE;
          ibuf_refill_done_o <= 1'b1;
        end
      end else if (ibuf_st_q == IBUF_XL1) begin
        if (immu_hit_i) begin
          if (nif_pmp_gnt_c) begin
            if (!immu_pmp_ok_i) begin
              if (ibuf_for_guest_q) begin
`ifndef GOWIN_FPGA_FIT
                ibuf_hi_q           <= 64'd0;
`endif
                ibuf_hi_valid_q     <= 1'b0;
                ibuf_hi_err_q       <= 1'b1;
                ibuf_hi_err_lim_q   <= 4'd8;
                ibuf_hi_err_cause_q <= 4'd1;
                ibuf_hi_err_tval_q  <= ibuf_base_p8_c;
                ibuf_valid_q        <= 1'b1;
                ibuf_st_q           <= IBUF_IDLE;
                ibuf_refill_done_o  <= 1'b1;
              end else begin
                ibuf_valid_q        <= 1'b0;
                ibuf_st_q           <= IBUF_IDLE;
                ibuf_refill_done_o  <= 1'b1;
                ibuf_refill_err_o   <= 1'b1;
                ibuf_refill_cause_o <= 4'd1;
                ibuf_refill_tval_o  <= ibuf_base_p8_c;
              end
            end else begin
`ifndef GOWIN_FPGA_FIT
              ibuf_pa1_q   <= {immu_pa_i[63:3], 3'b000};
`endif
              ibuf_pbmt1_q <= immu_pbmt_i;
              if (!in_npipe_i && !np_enter_i && (immu_pbmt_i == 2'b00) && is_ic_pc(immu_pa_i)) begin
                ibuf_st_q <= IBUF_IC1_REQ;
              end else begin
                ibuf_st_q <= IBUF_RD1;
              end
            end
          end
        end else if (immu_rsp_valid_i) begin
          if (immu_rsp_fault_i) begin
            if (ibuf_for_guest_q) begin
`ifndef GOWIN_FPGA_FIT
              ibuf_hi_q           <= 64'd0;
`endif
              ibuf_hi_valid_q     <= 1'b0;
              ibuf_hi_err_q       <= 1'b1;
              ibuf_hi_err_lim_q   <= 4'd8;
              ibuf_hi_err_cause_q <= immu_rsp_cause_i;
              ibuf_hi_err_tval_q  <= immu_rsp_tval_i;
              ibuf_valid_q        <= 1'b1;
              ibuf_st_q           <= IBUF_IDLE;
              ibuf_refill_done_o  <= 1'b1;
            end else begin
              ibuf_valid_q        <= 1'b0;
              ibuf_st_q           <= IBUF_IDLE;
              ibuf_refill_done_o  <= 1'b1;
              ibuf_refill_err_o   <= 1'b1;
              ibuf_refill_cause_o <= immu_rsp_cause_i;
              ibuf_refill_tval_o  <= immu_rsp_tval_i;
            end
          end else begin
`ifndef GOWIN_FPGA_FIT
            ibuf_pa1_q   <= {immu_rsp_pa_i[63:3], 3'b000};
`endif
            ibuf_pbmt1_q <= immu_rsp_pbmt_i;
            if (!in_npipe_i && !np_enter_i && (immu_rsp_pbmt_i == 2'b00) && is_ic_pc(immu_rsp_pa_i)) begin
              ibuf_st_q <= IBUF_IC1_REQ;
            end else begin
              ibuf_st_q <= IBUF_RD1;
            end
          end
        end
      end else if (!ic_fill_active_q) begin
        if (ibuf_st_q == IBUF_IC0_REQ) begin
          ibuf_st_q <= IBUF_IC0;
        end else if (ibuf_st_q == IBUF_IC1_REQ) begin
          ibuf_st_q <= IBUF_IC1;
        end else if (ibuf_st_q == IBUF_IC0) begin
          if (ic_rd_hit_w) begin
            logic [1:0]  lo_op2_v;
            logic        lo_is_32b_v;
            lo_op2_v    = ic_rd_dat_w[{ibuf_pc_q[2:1], 4'd0} +: 2];
            lo_is_32b_v = (lo_op2_v == 2'b11);
`ifndef GOWIN_FPGA_FIT
            ibuf_lo_q  <= ic_rd_dat_w;
`endif
            if (ibuf_for_guest_q && pmp_if_en_i && (ibuf_pc_q[2:0] <= 3'd3)) begin
              ibuf_pmp_hi_is_g3_q <= 1'b0;
              ibuf_st_q           <= IBUF_PMP_HI;
            end else if (ibuf_hi_oob_q) begin
`ifndef GOWIN_FPGA_FIT
              ibuf_hi_q          <= 64'd0;
`endif
              ibuf_hi_valid_q    <= 1'b1;
              ibuf_valid_q       <= 1'b1;
              ibuf_st_q          <= IBUF_IDLE;
              ibuf_refill_done_o <= 1'b1;
            end else if (if_xl_active_c) begin
              if (ibuf_for_guest_q ? (ibuf_pc_q[2:0] != 3'd0) : (lo_is_32b_v && (ibuf_pc_q[2:1] == 2'd3))) begin
                ibuf_st_q <= IBUF_XL1;
              end else if (!ibuf_for_guest_q && lo_is_32b_v && pmp_if_en_i) begin
                ibuf_pmp_hi_is_g3_q <= 1'b0;
                ibuf_st_q           <= IBUF_PMP_HI;
              end else begin
`ifndef GOWIN_FPGA_FIT
                ibuf_hi_q          <= 64'd0;
`endif
                ibuf_hi_valid_q    <= 1'b0;
                ibuf_valid_q       <= 1'b1;
                ibuf_st_q          <= IBUF_IDLE;
                ibuf_refill_done_o <= 1'b1;
              end
            end else begin
              ibuf_st_q <= is_ic_pc(ibuf_pa1_c) ? IBUF_IC1_REQ : IBUF_RD1;
            end
          end else begin
            ic_fill_active_q   <= 1'b1;
            ic_fill_abort_q    <= 1'b0;
            ic_fill_for_ibuf_q <= 1'b1;
            ic_fill_err_q      <= 1'b0;
            ic_ar_sent_q       <= 1'b0;
            ic_fill_line_q     <= ibuf_pa0_c[31:5];
            ic_fill_beat_q     <= 2'd0;
          end
        end else if (ibuf_st_q == IBUF_IC1) begin
          if (ic_rd_hit_w) begin
`ifndef GOWIN_FPGA_FIT
            ibuf_hi_q <= ic_rd_dat_w;
`endif
            if (ibuf_for_guest_q && pmp_if_en_i && (ibuf_pc_q[2:0] >= 3'd5)) begin
              ibuf_pmp_hi_is_g3_q <= 1'b1;
              ibuf_st_q           <= IBUF_PMP_HI;
            end else begin
              ibuf_hi_valid_q    <= 1'b1;
              ibuf_valid_q       <= 1'b1;
              ibuf_st_q          <= IBUF_IDLE;
              ibuf_refill_done_o <= 1'b1;
            end
          end else begin
            ic_fill_active_q   <= 1'b1;
            ic_fill_abort_q    <= 1'b0;
            ic_fill_for_ibuf_q <= 1'b1;
            ic_fill_err_q      <= 1'b0;
            ic_ar_sent_q       <= 1'b0;
            ic_fill_line_q     <= ibuf_pa1_c[31:5];
            ic_fill_beat_q     <= 2'd0;
          end
        end else begin
          if (!ibuf_ar_sent_q) begin
            if (imem_arvalid_o && imem_arready_i) ibuf_ar_sent_q <= 1'b1;
          end else if (imem_rvalid_i) begin
            ibuf_ar_sent_q <= 1'b0;
            if (imem_err_c) begin
              if (ibuf_for_guest_q && (ibuf_st_q == IBUF_RD1)) begin
`ifndef GOWIN_FPGA_FIT
                ibuf_hi_q           <= 64'd0;
`endif
                ibuf_hi_valid_q     <= 1'b0;
                ibuf_hi_err_q       <= 1'b1;
                ibuf_hi_err_lim_q   <= 4'd8;
                ibuf_hi_err_cause_q <= 4'd1;
                ibuf_hi_err_tval_q  <= ibuf_base_p8_c;
                ibuf_valid_q        <= 1'b1;
                ibuf_st_q           <= IBUF_IDLE;
                ibuf_refill_done_o  <= 1'b1;
              end else begin
                ibuf_valid_q        <= 1'b0;
                ibuf_hi_valid_q     <= 1'b0;
                ibuf_st_q           <= IBUF_IDLE;
                ibuf_refill_done_o  <= 1'b1;
                ibuf_refill_err_o   <= 1'b1;
                ibuf_refill_cause_o <= 4'd1;
                ibuf_refill_tval_o  <= (ibuf_st_q == IBUF_RD1) ? ibuf_base_p8_c : ibuf_pc_q;
              end
            end else if (ibuf_st_q == IBUF_RD0) begin
              logic [1:0]  lo_op2_v;
              logic        lo_is_32b_v;
              lo_op2_v    = imem_rdata_i[{ibuf_pc_q[2:1], 4'd0} +: 2];
              lo_is_32b_v = (lo_op2_v == 2'b11);
`ifndef GOWIN_FPGA_FIT
              ibuf_lo_q  <= imem_rdata_i;
`endif
              if (ibuf_for_guest_q && pmp_if_en_i && (ibuf_pc_q[2:0] <= 3'd3)) begin
                ibuf_pmp_hi_is_g3_q <= 1'b0;
                ibuf_st_q           <= IBUF_PMP_HI;
              end else if (ibuf_hi_oob_q) begin
`ifndef GOWIN_FPGA_FIT
                ibuf_hi_q          <= 64'd0;
`endif
                ibuf_hi_valid_q    <= 1'b1;
                ibuf_valid_q       <= 1'b1;
                ibuf_st_q          <= IBUF_IDLE;
                ibuf_refill_done_o <= 1'b1;
              end else if (if_xl_active_c) begin
                if (ibuf_for_guest_q ? (ibuf_pc_q[2:0] != 3'd0) : (lo_is_32b_v && (ibuf_pc_q[2:1] == 2'd3))) begin
                  ibuf_st_q <= IBUF_XL1;
                end else if (!ibuf_for_guest_q && lo_is_32b_v && pmp_if_en_i) begin
                  ibuf_pmp_hi_is_g3_q <= 1'b0;
                  ibuf_st_q           <= IBUF_PMP_HI;
                end else begin
`ifndef GOWIN_FPGA_FIT
                  ibuf_hi_q          <= 64'd0;
`endif
                  ibuf_hi_valid_q    <= 1'b0;
                  ibuf_valid_q       <= 1'b1;
                  ibuf_st_q          <= IBUF_IDLE;
                  ibuf_refill_done_o <= 1'b1;
                end
              end else begin
                ibuf_st_q <= IBUF_RD1;
              end
            end else begin
`ifndef GOWIN_FPGA_FIT
              ibuf_hi_q <= imem_rdata_i;
`endif
              if (ibuf_for_guest_q && pmp_if_en_i && (ibuf_pc_q[2:0] >= 3'd5)) begin
                ibuf_pmp_hi_is_g3_q <= 1'b1;
                ibuf_st_q           <= IBUF_PMP_HI;
              end else begin
                ibuf_hi_valid_q    <= 1'b1;
                ibuf_valid_q       <= 1'b1;
                ibuf_st_q          <= IBUF_IDLE;
                ibuf_refill_done_o <= 1'b1;
              end
            end
          end
        end
      end
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_if_pbmt_w = &{1'b0, ibuf_pbmt0_q, ibuf_pbmt1_q};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mcu_if_stage

`default_nettype wire
`endif // MCU_IF_STAGE_SV_
