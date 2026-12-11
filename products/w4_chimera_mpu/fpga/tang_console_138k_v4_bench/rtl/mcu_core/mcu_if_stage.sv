// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_if_stage.sv -- Instruction Fetch Stage (IF1/IF2) + 32 KiB Direct-Mapped
// L1 I-Cache + 16-Byte Sliding Buffer + RVC 16/32-bit Aligner.
//
// Features:
//   * Fast Path (`CORE_NPIPE` + BPU, 1-cycle hit, 0-wait 1.0 IPC):
//       - `0x8000_0000..0x8000_3FFF` (16 KiB Stage-0 BootROM): dedicated Port-A
//         True Dual-Port BRAM (`bram_if_*`, 0-wait 1-cycle read).
//       - `0x2000_0000..0x207F_FFFF` (8 MiB Hardware SPI Flash XIP) &
//         `0x4000_0000..0x7FFF_FFFF` (1 GiB DDR3): served by our 32 KiB
//         Direct-Mapped L1 I-Cache (`mcu_icache_32k`, 1024 x 32B lines, 17 BSRAMs)
//         with 4-beat continuous-burst Wishbone refill & 1-cycle FENCE.I flush!
//   * General / Guest Path (`IBUF` Wishbone): 16-byte sliding window buffer
//     serving non-NPIPE / cold Chimera-Nano guest streams via 2-beat WB refill.
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef MCU_IF_STAGE_SV_
`define MCU_IF_STAGE_SV_

`default_nettype none

module mcu_if_stage #(
    parameter logic [63:0] RESET_PC = 64'h0000_0000_8000_0000
) (
    input  logic        clk_i,
    input  logic        rst_i,

    // Dedicated Port-A True Dual-Port BRAM I-Fetch Interface (16 KiB Stage-0)
    output logic        bram_if_en_o,
    output logic [31:0] bram_if_adr_o,
    input  logic [63:0] bram_if_dat_i,

    // L1 I-Cache Invalidation (`FENCE.I`) & 64-bit Hardware PMU
    input  logic        ic_flush_i,
    output logic        ic_fill_busy_o,
    output logic [63:0] ic_pmu_hits_o,
    output logic [63:0] ic_pmu_misses_o,

    // Native 6-Stage Pipeline (`CORE_NPIPE`) Control & Data
    input  logic        in_npipe_i,
    input  logic        np_enter_i,
    input  logic [63:0] enter_pc_i,
    input  logic        np_stall_id_i,
    input  logic        np_mem_redir_i,
    input  logic [63:0] np_mem_redir_tgt_i,
    input  logic        bpu_id_redir_i,
    input  logic [63:0] bpu_id_tgt_i,

    output logic [63:0] nif_pc_o,
    output logic [63:0] nif_next_pc_o,
    output logic [31:0] nif_word32_o,
    output logic        nif_is_rvc_o,
    output logic        nif_in_bram_o,
    output logic        nif_ready_o,
    output logic        nif_consume_o,

    // General / Guest 16-Byte Sliding Buffer (`IBUF`) Lookup & Refill
    input  logic [63:0] lookup_pc_i,
    input  logic        ibuf_inval_i,
    input  logic        ibuf_refill_start_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0] ibuf_refill_pc_i,
    /* verilator lint_on UNUSEDSIGNAL */

    output logic        ibuf_hit_o,
    output logic [63:0] ibuf_win64_o,
    output logic        ibuf_fetch_is_rvc_o,
    output logic        ibuf_refill_busy_o,
    output logic        ibuf_refill_done_o,
    output logic        ibuf_refill_err_o,

    // Shared Wishbone Refill Port (arbitrated inside mcu_lsu_1p5)
    output logic        wb_req_o,
    output logic [63:0] wb_adr_o,
    input  logic        wb_gnt_i,
    input  logic        wb_ack_i,
    input  logic        wb_err_i,
    input  logic [63:0] wb_dat_i
);

  // Region classification helpers
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic is_bram_pc(input logic [63:0] a);
    return (a[63:14] == 50'h0000_0000_20000); // 16 KiB Stage-0 BRAM (0x8000_0000..0x8000_3FFF)
  endfunction

  function automatic logic is_ic_pc(input logic [63:0] a);
    return (a[63:23] == 41'h0000_0000_040) || // 8 MiB SPI Flash XIP (0x2000_0000..0x207F_FFFF)
           (a[63:30] == 34'h0000_0000_1);     // 1 GiB DDR3 SDRAM    (0x4000_0000..0x7FFF_FFFF)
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
  logic        ic_wb_sent_q;
  (* syn_maxfan = 32 *) logic [26:0] ic_fill_line_q;    // 32-byte line base = pc[31:5]
  logic [1:0]  ic_fill_beat_q;    // 0..3 (4 x 64b beats = 32B line)
  logic [1:0]  ic_fill_want_off_q;
  logic        ic_fill_slot_q;    // 0 -> nib_lo_q, 1 -> nib_hi_q
  logic [63:0] ic_fill_want_dat_q;

  logic        ic_wr_en_c;
  logic        ic_wr_commit_c;
  logic [28:0] ic_wr_adr_c;
  logic        ic_pmu_hit_c;
  logic        ic_pmu_miss_c;

  assign ic_wr_en_c     = ic_fill_active_q && ic_wb_sent_q && wb_ack_i && !wb_err_i && !ic_fill_abort_q;
  assign ic_wr_commit_c = ic_wr_en_c && (ic_fill_beat_q == 2'd3);
  assign ic_wr_adr_c    = {ic_fill_line_q, ic_fill_beat_q};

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
      .wr_dat_i         (wb_dat_i),
      .wr_commit_line_i (ic_wr_commit_c),
      .pmu_hit_inc_i    (ic_pmu_hit_c),
      .pmu_miss_inc_i   (ic_pmu_miss_c),
      .pmu_hits_o       (ic_pmu_hits_o),
      .pmu_misses_o     (ic_pmu_misses_o)
  );

  // =========================================================================
  // 2. Unified NPIPE 16-Byte Streaming Buffer (Port-A BRAM + 32 KiB L1 I$)
  // =========================================================================
  logic [63:0] nif_pc_q;
  logic [28:0] nib_base_q;        // 64b word address (`pc[31:3]`)
  logic [63:0] nib_lo_q;
  logic [63:0] nib_hi_q;
  logic        nib_v0_q;
  logic        nib_v1_q;
  logic        nif_req_v_q;
  logic        nif_req_slot_q;    // 0 -> nib_lo_q, 1 -> nib_hi_q
  logic        nif_req_is_ic_q;   // 0 -> Port-A BRAM, 1 -> L1 I-Cache
  logic [28:0] nif_req_adr_q;

  wire         nif_req_hit_c  = nif_req_v_q && (nif_req_is_ic_q ? ic_rd_hit_w : 1'b1);
  wire         nif_req_miss_c = in_npipe_i && !ic_fill_active_q && nif_req_v_q &&
                                nif_req_is_ic_q && !ic_rd_hit_w &&
                                !np_mem_redir_i && !bpu_id_redir_i;
  assign       ic_fill_busy_o = ic_fill_active_q || (nif_req_v_q && nif_req_is_ic_q && !ic_rd_hit_w);
  wire [63:0]  nif_rsp_dat_c  = nif_req_is_ic_q ? ic_rd_dat_w : bram_if_dat_i;

  assign ic_pmu_hit_c  = in_npipe_i && !ic_fill_active_q && nif_req_v_q && nif_req_is_ic_q && ic_rd_hit_w;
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

  assign nif_is_rvc_c   = (nif_word32_c[1:0] != 2'b11);
  assign nif_in_npipe_c = is_npipe_pc(nif_pc_q);
  assign nif_ready_c    = nif_in_npipe_c && !ic_fill_active_q && !nif_req_miss_c && nif_lo_v_c &&
                          (nif_is_rvc_c || (nif_off_c != 2'd3) || nif_hi_v_c);
  assign nif_next_pc_c  = nif_pc_q + (nif_is_rvc_c ? 64'd2 : 64'd4);
  assign nif_cross8_c   = (nif_next_pc_c[31:3] != nib_base_q);
  assign nif_consume_c  = in_npipe_i && nif_ready_c && !np_stall_id_i &&
                          !np_mem_redir_i && !bpu_id_redir_i;

  assign nif_pc_o       = nif_pc_q;
  assign nif_next_pc_o  = nif_next_pc_c;
  assign nif_word32_o   = nif_word32_c;
  assign nif_is_rvc_o   = nif_is_rvc_c;
  assign nif_in_bram_o  = nif_in_npipe_c;
  assign nif_ready_o    = nif_ready_c;
  assign nif_consume_o  = nif_consume_c;

  // Unified BRAM / L1 I-Cache Fetch Drive
  logic        nif_next_req_v_c;
  logic        nif_next_req_slot_c;
  logic        nif_next_req_is_ic_c;
  logic [28:0] nif_next_req_adr_c;

  always_comb begin : comb_nif_fetch
    logic        do_req_v;
    logic        slot_v;
    logic [63:0] tgt_pc_v;
    logic [63:0] hi_pc_v;

    do_req_v = 1'b0;
    slot_v   = 1'b0;
    tgt_pc_v = 64'h0000_0000_8000_0000;
    hi_pc_v  = 64'd0;

    if (np_enter_i) begin
      do_req_v = is_npipe_pc(enter_pc_i);
      slot_v   = 1'b0;
      tgt_pc_v = enter_pc_i;
    end else if (in_npipe_i && !ic_fill_active_q && !nif_req_miss_c) begin
      if (np_mem_redir_i) begin
        do_req_v = is_npipe_pc(np_mem_redir_tgt_i);
        slot_v   = 1'b0;
        tgt_pc_v = np_mem_redir_tgt_i;
      end else if (bpu_id_redir_i) begin
        do_req_v = is_npipe_pc(bpu_id_tgt_i);
        slot_v   = 1'b0;
        tgt_pc_v = bpu_id_tgt_i;
      end else if (nif_in_npipe_c && !nif_lo_v_c) begin
        do_req_v = 1'b1;
        slot_v   = 1'b0;
        tgt_pc_v = {32'd0, nib_base_q, 3'b000};
      end else if (nif_in_npipe_c && !nif_hi_v_c) begin
        hi_pc_v  = {32'd0, nib_base_q + 29'd1, 3'b000};
        do_req_v = is_npipe_pc(hi_pc_v);
        slot_v   = 1'b1;
        tgt_pc_v = hi_pc_v;
      end
    end

    nif_next_req_v_c     = do_req_v;
    nif_next_req_slot_c  = slot_v;
    nif_next_req_is_ic_c = do_req_v && is_ic_pc(tgt_pc_v);
    nif_next_req_adr_c   = tgt_pc_v[31:3];

    bram_if_en_o         = do_req_v && is_bram_pc(tgt_pc_v);
    bram_if_adr_o        = {tgt_pc_v[31:3], 3'b000};
    ic_rd_en_c           = do_req_v && is_ic_pc(tgt_pc_v);
    ic_rd_adr_c          = tgt_pc_v[31:3];
  end

  // =========================================================================
  // 3. General / Guest 16-Byte Sliding Buffer (`IBUF`) + 2-Beat WB Refill
  // =========================================================================
  typedef enum logic [1:0] {
    IBUF_IDLE = 2'd0,
    IBUF_WB0  = 2'd1,
    IBUF_WB1  = 2'd2
  } ibuf_st_e;

  ibuf_st_e    ibuf_st_q;
  logic        ibuf_wb_sent_q;
  logic        ibuf_valid_q;
  logic [63:0] ibuf_base_q;
  logic [63:0] ibuf_base_p8_q;
  logic [63:0] ibuf_lo_q;
  logic [63:0] ibuf_hi_q;

  logic [127:0] ibuf_cat128_c;
  assign ibuf_hit_o          = ibuf_valid_q && ({lookup_pc_i[63:3], 3'b000} == ibuf_base_q);
  assign ibuf_cat128_c       = {ibuf_hi_q, ibuf_lo_q};
  assign ibuf_win64_o        = ibuf_cat128_c[{1'b0, lookup_pc_i[2:0], 3'b000} +: 64];
  assign ibuf_fetch_is_rvc_o = (ibuf_win64_o[1:0] != 2'b11);
  assign ibuf_refill_busy_o  = (ibuf_st_q != IBUF_IDLE);

  // Shared Wishbone Refill Port (`IC_FILL` in NPIPE vs `IBUF` in Guest/Slow)
  assign wb_req_o = ic_fill_active_q ? !ic_wb_sent_q
                                     : ((ibuf_st_q != IBUF_IDLE) && !ibuf_wb_sent_q);
  assign wb_adr_o = ic_fill_active_q ? {32'd0, ic_fill_line_q, ic_fill_beat_q, 3'b000}
                                     : ((ibuf_st_q == IBUF_WB1) ? ibuf_base_p8_q : ibuf_base_q);

  // =========================================================================
  // 4. Sequential Update
  // =========================================================================
  always_ff @(posedge clk_i) begin : ff_if_stage
    if (rst_i) begin
      nif_pc_q           <= RESET_PC;
      nib_base_q         <= RESET_PC[31:3];
      nib_lo_q           <= 64'd0;
      nib_hi_q           <= 64'd0;
      nib_v0_q           <= 1'b0;
      nib_v1_q           <= 1'b0;
      nif_req_v_q        <= 1'b0;
      nif_req_slot_q     <= 1'b0;
      nif_req_is_ic_q    <= 1'b0;
      nif_req_adr_q      <= RESET_PC[31:3];

      ic_fill_active_q   <= 1'b0;
      ic_fill_abort_q    <= 1'b0;
      ic_wb_sent_q       <= 1'b0;
      ic_fill_line_q     <= 27'd0;
      ic_fill_beat_q     <= 2'd0;
      ic_fill_want_off_q <= 2'd0;
      ic_fill_slot_q     <= 1'b0;
      ic_fill_want_dat_q <= 64'd0;

      ibuf_st_q          <= IBUF_IDLE;
      ibuf_wb_sent_q     <= 1'b0;
      ibuf_valid_q       <= 1'b0;
      ibuf_base_q        <= 64'd0;
      ibuf_base_p8_q     <= 64'd8;
      ibuf_lo_q          <= 64'd0;
      ibuf_hi_q          <= 64'd0;
      ibuf_refill_done_o <= 1'b0;
      ibuf_refill_err_o  <= 1'b0;
    end else begin
      ibuf_refill_done_o <= 1'b0;
      ibuf_refill_err_o  <= 1'b0;

      // ---- 32 KiB L1 I-Cache 4-Beat Line Refill FSM ----
      if (ic_fill_active_q) begin
        if (np_mem_redir_i || bpu_id_redir_i || !in_npipe_i) begin
          ic_fill_abort_q <= 1'b1;
        end
        if (!ic_wb_sent_q) begin
          if (ic_fill_abort_q || np_mem_redir_i || bpu_id_redir_i || !in_npipe_i) begin
            ic_fill_active_q <= 1'b0;
            ic_fill_abort_q  <= 1'b0;
          end else if (wb_gnt_i) begin
            ic_wb_sent_q <= 1'b1;
          end
        end else if (wb_ack_i || wb_err_i) begin
          ic_wb_sent_q <= 1'b0;
          if (wb_err_i || ic_fill_abort_q || np_mem_redir_i || bpu_id_redir_i || !in_npipe_i) begin
            ic_fill_active_q <= 1'b0;
            ic_fill_abort_q  <= 1'b0;
          end else begin
            if (ic_fill_beat_q == ic_fill_want_off_q) begin
              ic_fill_want_dat_q <= wb_dat_i;
            end
            if (ic_fill_beat_q == 2'd3) begin
              ic_fill_active_q <= 1'b0;
              if (!ic_fill_slot_q) begin
                nib_lo_q <= (ic_fill_want_off_q == 2'd3) ? wb_dat_i : ic_fill_want_dat_q;
                nib_v0_q <= 1'b1;
              end else begin
                nib_hi_q <= (ic_fill_want_off_q == 2'd3) ? wb_dat_i : ic_fill_want_dat_q;
                nib_v1_q <= 1'b1;
              end
            end else begin
              ic_fill_beat_q <= ic_fill_beat_q + 2'd1;
            end
          end
        end
      end else if (nif_req_miss_c) begin
        ic_fill_active_q   <= 1'b1;
        ic_fill_abort_q    <= 1'b0;
        ic_wb_sent_q       <= 1'b0;
        ic_fill_line_q     <= nif_req_adr_q[28:2];
        ic_fill_beat_q     <= 2'd0;
        ic_fill_want_off_q <= nif_req_adr_q[1:0];
        ic_fill_slot_q     <= nif_req_slot_q;
        nif_req_v_q        <= 1'b0;
      end

      // ---- Fast NPIPE Port-A BRAM + L1 I-Cache Buffer ----
      if (np_enter_i) begin
        nif_pc_q        <= enter_pc_i;
        nib_base_q      <= enter_pc_i[31:3];
        nib_v0_q        <= 1'b0;
        nib_v1_q        <= 1'b0;
        nif_req_v_q     <= nif_next_req_v_c;
        nif_req_slot_q  <= 1'b0;
        nif_req_is_ic_q <= nif_next_req_is_ic_c;
        nif_req_adr_q   <= nif_next_req_adr_c;
      end else if (in_npipe_i) begin
        if (np_mem_redir_i) begin
          nif_pc_q        <= np_mem_redir_tgt_i;
          nib_base_q      <= np_mem_redir_tgt_i[31:3];
          nib_v0_q        <= 1'b0;
          nib_v1_q        <= 1'b0;
          nif_req_v_q     <= ic_fill_active_q ? 1'b0 : nif_next_req_v_c;
          nif_req_slot_q  <= 1'b0;
          nif_req_is_ic_q <= nif_next_req_is_ic_c;
          nif_req_adr_q   <= nif_next_req_adr_c;
        end else if (bpu_id_redir_i) begin
          nif_pc_q        <= bpu_id_tgt_i;
          nib_base_q      <= bpu_id_tgt_i[31:3];
          nib_v0_q        <= 1'b0;
          nib_v1_q        <= 1'b0;
          nif_req_v_q     <= ic_fill_active_q ? 1'b0 : nif_next_req_v_c;
          nif_req_slot_q  <= 1'b0;
          nif_req_is_ic_q <= nif_next_req_is_ic_c;
          nif_req_adr_q   <= nif_next_req_adr_c;
        end else if (!ic_fill_active_q && !nif_req_miss_c) begin
          nif_req_v_q     <= nif_next_req_v_c;
          nif_req_slot_q  <= (nif_consume_c && nif_cross8_c && !nif_hi_v_c) ? 1'b0 : nif_next_req_slot_c;
          nif_req_is_ic_q <= nif_next_req_is_ic_c;
          nif_req_adr_q   <= nif_next_req_adr_c;

          if (nif_consume_c) begin
            nif_pc_q <= nif_next_pc_c;
            if (nif_cross8_c) begin
              nib_base_q <= nib_base_q + 29'd1;
              nib_lo_q   <= nif_hi_data_c;
              nib_v0_q   <= nif_hi_v_c;
              nib_v1_q   <= 1'b0;
            end else begin
              if (nif_req_hit_c && !nif_req_slot_q) begin nib_lo_q <= nif_rsp_dat_c; nib_v0_q <= 1'b1; end
              if (nif_req_hit_c &&  nif_req_slot_q) begin nib_hi_q <= nif_rsp_dat_c; nib_v1_q <= 1'b1; end
            end
          end else begin
            if (nif_req_hit_c && !nif_req_slot_q) begin nib_lo_q <= nif_rsp_dat_c; nib_v0_q <= 1'b1; end
            if (nif_req_hit_c &&  nif_req_slot_q) begin nib_hi_q <= nif_rsp_dat_c; nib_v1_q <= 1'b1; end
          end
        end
      end

      // ---- General / Guest 16B Sliding IBUF ----
      if (ibuf_inval_i) begin
        ibuf_valid_q   <= 1'b0;
        ibuf_st_q      <= IBUF_IDLE;
        ibuf_wb_sent_q <= 1'b0;
      end else if (!ic_fill_active_q) begin
        unique case (ibuf_st_q)
          IBUF_IDLE: begin
            if (ibuf_refill_start_i) begin
              ibuf_base_q    <= {ibuf_refill_pc_i[63:3], 3'b000};
              ibuf_base_p8_q <= {ibuf_refill_pc_i[63:3], 3'b000} + 64'd8;
              ibuf_wb_sent_q <= 1'b0;
              ibuf_st_q      <= IBUF_WB0;
            end
          end
          IBUF_WB0: begin
            if (!ibuf_wb_sent_q) begin
              if (wb_gnt_i) ibuf_wb_sent_q <= 1'b1;
            end else if (wb_ack_i || wb_err_i) begin
              ibuf_wb_sent_q <= 1'b0;
              if (wb_err_i) begin
                ibuf_valid_q       <= 1'b0;
                ibuf_refill_err_o  <= 1'b1;
                ibuf_refill_done_o <= 1'b1;
                ibuf_st_q          <= IBUF_IDLE;
              end else begin
                ibuf_lo_q <= wb_dat_i;
                ibuf_st_q <= IBUF_WB1;
              end
            end
          end
          IBUF_WB1: begin
            if (!ibuf_wb_sent_q) begin
              if (wb_gnt_i) ibuf_wb_sent_q <= 1'b1;
            end else if (wb_ack_i || wb_err_i) begin
              ibuf_wb_sent_q     <= 1'b0;
              ibuf_hi_q          <= wb_err_i ? 64'd0 : wb_dat_i;
              ibuf_valid_q       <= 1'b1;
              ibuf_refill_err_o  <= 1'b0;
              ibuf_refill_done_o <= 1'b1;
              ibuf_st_q          <= IBUF_IDLE;
            end
          end
          default: ibuf_st_q <= IBUF_IDLE;
        endcase
      end
    end
  end

endmodule : mcu_if_stage

`default_nettype wire
`endif // MCU_IF_STAGE_SV_
