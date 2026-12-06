// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w4_std_prod_55nm_top.sv -- W4_STD_PROD 55nm (ICsprout55 v2) Top-Level
// Hard-SRAM Physical Floorplan & Hardened Full-Array BIST Integration Shell.
//
// Instantiates ALL 148 official `ics55_ecos_sram_*` hard-SRAM macros:
//   - IDs   0.. 15 : L1I Data         16x ics55_ecos_sram_256x128_m4    (depth 256)
//   - IDs  16.. 19 : L1I Tag           4x ics55_ecos_sram_256x64_m4_ww  (depth 256)
//   - IDs  20.. 83 : L1D Data         64x ics55_ecos_sram_128x64_m4_vt2 (depth 128)
//   - IDs  84.. 99 : L1D Tag          16x ics55_ecos_sram_128x32_m4_ww  (depth 128)
//   - IDs 100..115 : Tile-L0 Data     16x ics55_ecos_sram_64x128_m4     (depth  64)
//   - IDs 116..123 : BPU/BTB/TAGE      8x ics55_ecos_sram_256x64_m4_ww  (depth 256)
//   - IDs 124..127 : L2-STLB           4x ics55_ecos_sram_256x32_m4_lp  (depth 256)
//   - IDs 128..131 : Chimera uOp/lbuf  4x ics55_ecos_sram_32x128_m4_vt2 (depth  32)
//   - IDs 132..147 : MoXOR-L2 Slice   16x ics55_ecos_sram_512x64_m4     (depth 512)
//   Total          : 148 hard SRAM macros (2.5244 mm^2 bare SRAM, 242.5 KiB)
//
// Hardened Track R3 Bringup & BIST Properties:
//   1. Safe single-cycle functional R/W + immediate idle (`CEB=1` hold):
//      `sram_clk_en_c = req_valid_i || cmd_valid_q || bist_act_c || bist_start_i || clk_bypass_en_i`
//      guarantees `cmd_valid_q` ALWAYS receives a gated clock edge even when
//      `req_valid_i` deasserts on the immediately following idle cycle, then
//      cleanly parks `CEB=1` and gates `sram_gclk_w` off during idle cycles.
//   2. Full 148-macro, full-depth (0..31/63/127/255/511) BIST with explicit
//      2-stage drain (`BIST_RD_DRAIN1` -> `BIST_RD_DRAIN2`) so EVERY macro's
//      exact last-line boundary (31, 63, 127, 255, 511) is compared before
//      `bist_done_o` asserts, reporting exact `bist_fail_macro_o` (0..147) and
//      `bist_fail_addr_o` (0..511).
//   3. Simulation-only per-macro real bitcell fault injection (`ifdef W4_BIST_FAULT_INJ`)
//      corrupts 1 bit inside the selected target macro's actual SRAM bitcell array
//      at `bist_fault_addr_i` between `BIST_WR` and `BIST_RD` to prove 148/148
//      fault detection end-to-end against unmodified vendor SRAM models.
// ============================================================================

`default_nettype none

module w4_std_prod_55nm_top #(
    parameter bit USE_HARD_ICG = 1'b0
) (
    // Safe external clock & reset bringup pins
    input  logic        ext_clk_i,
    input  logic        rst_ni,
    input  logic        clk_bypass_en_i,
    input  logic        scan_test_en_i,
    output logic        rst_sync_o,

    // Bringup JTAG & UART debug pins
    input  logic        jtag_tck_i,
    input  logic        jtag_tms_i,
    input  logic        jtag_tdi_i,
    output logic        jtag_tdo_o,
    input  logic        uart_rx_i,
    output logic        uart_tx_o,

    // SRAM BIST control & fail-address readback
    input  logic        bist_en_i,
    input  logic        bist_start_i,
    output logic        bist_done_o,
    output logic        bist_fail_o,
    output logic [7:0]  bist_fail_macro_o,
    output logic [8:0]  bist_fail_addr_o,

`ifdef W4_BIST_FAULT_INJ
    // Simulation-only per-macro bitcell fault injection (omitted from PnR netlist)
    input  logic        bist_fault_inj_en_i,
    input  logic [7:0]  bist_fault_macro_i,
    input  logic [8:0]  bist_fault_addr_i,
`endif

    // Functional core-to-memory control & data command bus
    // req_target_i: 0=L1I, 1=L1D_B0, 2=L1D_B1, 3=TileL0, 4=BPU, 5=uOp, 6=MoXOR-L2, 7=L2-STLB
    input  logic        req_valid_i,
    input  logic [2:0]  req_target_i,
    input  logic        req_we_i,
    input  logic [1:0]  req_way_i,
    input  logic [2:0]  req_word_i,
    input  logic [7:0]  req_set_i,
    input  logic [7:0]  req_wmask_i,
    input  logic [63:0] req_wdata_i,
    input  logic [49:0] req_tag_i,

    // AXI4 / core return summary bus
    output logic        rsp_valid_o,
    output logic [63:0] rsp_rdata_o,
    output logic [49:0] rsp_rtag_o,
    output logic [31:0] hw_id_o
);

  // ------------------------------------------------ Bijective BIST Pattern Gen
  function automatic logic [63:0] bist_pat64(input logic [8:0] a, input logic hi_half);
    logic [7:0] b0, b1, b2, b3;
    b0 = a[7:0] ^ (hi_half ? 8'h5C : 8'hA5);
    b1 = (a[7:0] + 8'h1D) ^ (a[8] ? 8'hF0 : 8'h0F);
    b2 = (~a[7:0]) ^ (hi_half ? 8'hC3 : 8'h3C);
    b3 = {a[3:0], a[7:4]} ^ (a[8] ? 8'h96 : 8'h69);
    return {b3, b2, b1, b0, ~b0, ~b1, ~b2, ~b3};
  endfunction

  function automatic logic [127:0] bist_pat128(input logic [8:0] a);
    return {bist_pat64(a, 1'b1), bist_pat64(a, 1'b0)};
  endfunction

  function automatic logic [49:0] bist_pat_tag50(input logic [8:0] a);
    logic [63:0] p;
    p = bist_pat64(a, 1'b0);
    return p[49:0];
  endfunction

  // ------------------------------------------------ Reset Synchronizer (2-FF)
  logic [1:0] rst_sync_q;
  always_ff @(posedge ext_clk_i or negedge rst_ni) begin : ff_rst_sync
    if (!rst_ni) begin
      rst_sync_q <= 2'b11;
    end else begin
      rst_sync_q <= {rst_sync_q[0], 1'b0};
    end
  end
  assign rst_sync_o = rst_sync_q[1];
  wire rst_s = rst_sync_q[1];

  // ------------------------------------------------ BIST FSM & Command Pipeline
  typedef enum logic [2:0] {
    BIST_IDLE      = 3'd0,
    BIST_WR        = 3'd1,
    BIST_INJ       = 3'd2,
    BIST_RD        = 3'd3,
    BIST_RD_DRAIN1 = 3'd4,
    BIST_RD_DRAIN2 = 3'd5,
    BIST_DONE      = 3'd6
  } bist_st_e;

  logic        cmd_valid_q;
  logic [2:0]  cmd_target_q;
  logic        cmd_we_q;
  logic [1:0]  cmd_way_q;
  logic [2:0]  cmd_word_q;
  logic [7:0]  cmd_set_q;
  logic [7:0]  cmd_wmask_q;
  logic [63:0] cmd_wdata_q;
  logic [49:0] cmd_tag_q;

  bist_st_e    bist_st_q;
  logic [8:0]  bist_addr_q;
  logic [8:0]  bist_rd_addr_q;
  logic        bist_rd_v_q;
  logic [8:0]  bist_chk_addr_q;
  logic        bist_chk_v_q;
  logic [147:0] bist_macro_err_c;
  logic [147:0] bist_macro_err_q;
  logic        bist_fail_q;
  logic [7:0]  bist_fail_macro_q;
  logic [8:0]  bist_fail_addr_q;

  wire bist_wr_st_c  = bist_en_i && (bist_st_q == BIST_WR);
  wire bist_inj_st_c = bist_en_i && (bist_st_q == BIST_INJ);
  wire bist_rd_st_c  = bist_en_i && (bist_st_q == BIST_RD);
  wire bist_act_c    = bist_wr_st_c || bist_inj_st_c || bist_rd_st_c;

  // ------------------------------------------------ Clock Gating (CKGTX1_9TSVT)
  // Keep `sram_gclk_w` alive across `cmd_valid_q` so a single-cycle `req_valid_i`
  // followed immediately by an idle cycle (`req_valid_i=0`) ALWAYS executes on
  // the SRAM clock edge, then cleanly gates off during subsequent idle cycles.
  logic sram_clk_en_c;
  logic sram_gclk_w;
  assign sram_clk_en_c = req_valid_i || cmd_valid_q || bist_act_c || bist_start_i || clk_bypass_en_i;

  w4_icg_ics55 #(
      .USE_HARD_ICG (USE_HARD_ICG)
  ) u_sram_icg (
      .clk_i     (ext_clk_i),
      .rst_ni    (rst_ni),
      .en_i      (sram_clk_en_c),
      .test_en_i (scan_test_en_i),
      .gclk_o    (sram_gclk_w)
  );

  // ------------------------------------------------ Bringup JTAG/UART Staging
  logic jtag_shift_q;
  logic uart_tx_q;
  always_ff @(posedge ext_clk_i) begin : ff_bringup_dbg
    if (rst_s) begin
      jtag_shift_q <= 1'b0;
      uart_tx_q    <= 1'b1;
    end else begin
      jtag_shift_q <= jtag_tck_i ? (jtag_tms_i ^ jtag_tdi_i) : jtag_shift_q;
      uart_tx_q    <= uart_rx_i ^ bist_fail_o;
    end
  end
  assign jtag_tdo_o = jtag_shift_q;
  assign uart_tx_o  = uart_tx_q;
  assign hw_id_o    = 32'h5734_5504; // "W4" + 55nm + SKU_STD_PROD=4

  // ------------------------------------------------ Priority Encode First Fail Macro (0..147)
  logic       bist_any_err_q_c;
  logic [7:0] bist_first_err_id_c;
  always_comb begin : comb_bist_prio
    bist_any_err_q_c    = 1'b0;
    bist_first_err_id_c = 8'd0;
    for (int unsigned m = 0; m < 148; m = m + 1) begin
      if (!bist_any_err_q_c && bist_macro_err_q[m]) begin
        bist_any_err_q_c    = 1'b1;
        bist_first_err_id_c = m[7:0];
      end
    end
  end

  always_ff @(posedge ext_clk_i) begin : ff_cmd_bist
    if (rst_s) begin
      cmd_valid_q       <= 1'b0;
      cmd_target_q      <= 3'd0;
      cmd_we_q          <= 1'b0;
      cmd_way_q         <= 2'd0;
      cmd_word_q        <= 3'd0;
      cmd_set_q         <= 8'd0;
      cmd_wmask_q       <= 8'd0;
      cmd_wdata_q       <= 64'd0;
      cmd_tag_q         <= 50'd0;
      bist_st_q         <= BIST_IDLE;
      bist_addr_q       <= 9'd0;
      bist_rd_addr_q    <= 9'd0;
      bist_rd_v_q       <= 1'b0;
      bist_chk_addr_q   <= 9'd0;
      bist_chk_v_q      <= 1'b0;
      bist_macro_err_q  <= 148'd0;
      bist_fail_q       <= 1'b0;
      bist_fail_macro_q <= 8'd0;
      bist_fail_addr_q  <= 9'd0;
    end else begin
      cmd_valid_q  <= req_valid_i;
      cmd_target_q <= req_target_i;
      cmd_we_q     <= req_we_i;
      cmd_way_q    <= req_way_i;
      cmd_word_q   <= req_word_i;
      cmd_set_q    <= req_set_i;
      cmd_wmask_q  <= req_wmask_i;
      cmd_wdata_q  <= req_wdata_i;
      cmd_tag_q    <= req_tag_i;

      // Stage 1 -> Stage 2 BIST comparator pipeline (breaks Q->priority path)
      bist_rd_v_q      <= 1'b0;
      bist_chk_v_q     <= bist_rd_v_q;
      bist_chk_addr_q  <= bist_rd_addr_q;
      bist_macro_err_q <= bist_rd_v_q ? bist_macro_err_c : 148'd0;

      if (bist_chk_v_q && !bist_fail_q && bist_any_err_q_c) begin
        bist_fail_q       <= 1'b1;
        bist_fail_macro_q <= bist_first_err_id_c;
        bist_fail_addr_q  <= bist_chk_addr_q;
      end

      if (!bist_en_i) begin
        bist_st_q        <= BIST_IDLE;
        bist_rd_v_q      <= 1'b0;
        bist_chk_v_q     <= 1'b0;
        bist_macro_err_q <= 148'd0;
      end else begin
        case (bist_st_q)
          BIST_IDLE: begin
            if (bist_start_i) begin
              bist_st_q         <= BIST_WR;
              bist_addr_q       <= 9'd0;
              bist_fail_q       <= 1'b0;
              bist_fail_macro_q <= 8'd0;
              bist_fail_addr_q  <= 9'd0;
            end
          end
          BIST_WR: begin
            if (bist_addr_q == 9'h1FF) begin
              bist_addr_q <= 9'd0;
`ifdef W4_BIST_FAULT_INJ
              bist_st_q   <= bist_fault_inj_en_i ? BIST_INJ : BIST_RD;
`else
              bist_st_q   <= BIST_RD;
`endif
            end else begin
              bist_addr_q <= bist_addr_q + 9'd1;
            end
          end
          BIST_INJ: begin
            bist_addr_q <= 9'd0;
            bist_st_q   <= BIST_RD;
          end
          BIST_RD: begin
            bist_rd_v_q    <= 1'b1;
            bist_rd_addr_q <= bist_addr_q;
            if (bist_addr_q == 9'h1FF) begin
              bist_st_q <= BIST_RD_DRAIN1;
            end else begin
              bist_addr_q <= bist_addr_q + 9'd1;
            end
          end
          BIST_RD_DRAIN1: begin
            // Last-line read (addr 511) is being captured into `bist_macro_err_q`
            bist_st_q <= BIST_RD_DRAIN2;
          end
          BIST_RD_DRAIN2: begin
            // `bist_macro_err_q` for addr 511 is being committed into `bist_fail_q`
            bist_st_q <= BIST_DONE;
          end
          BIST_DONE: begin
            if (!bist_start_i) bist_st_q <= BIST_IDLE;
          end
          default: bist_st_q <= BIST_IDLE;
        endcase
      end
    end
  end

  assign bist_done_o       = (bist_st_q == BIST_DONE);
  assign bist_fail_o       = bist_fail_q;
  assign bist_fail_macro_o = bist_fail_macro_q;
  assign bist_fail_addr_o  = bist_fail_addr_q;

  // ------------------------------------------------ Effective Address & Data Mux
`ifdef W4_BIST_FAULT_INJ
  wire [8:0]   bist_eff_addr_c = bist_inj_st_c ? bist_fault_addr_i : bist_addr_q;
  wire [7:0]   inj_macro_c     = bist_fault_macro_i;
  wire         inj_en_c        = bist_inj_st_c && bist_fault_inj_en_i;
`else
  wire [8:0]   bist_eff_addr_c = bist_addr_q;
  wire [7:0]   inj_macro_c     = 8'd0;
  wire         inj_en_c        = 1'b0;
`endif

  wire [63:0]  bist_wd64_lo_c  = bist_pat64(bist_eff_addr_c, 1'b0);
  wire [63:0]  bist_wd64_hi_c  = bist_pat64(bist_eff_addr_c, 1'b1);
  wire [127:0] bist_wd128_c    = {bist_wd64_hi_c, bist_wd64_lo_c};
  wire [49:0]  bist_tag50_c    = bist_pat_tag50(bist_eff_addr_c);

  // Depth-bounded BIST active strobes so shallower macros never wrap/alias
  wire bist_d32_act_c  = (bist_wr_st_c || bist_rd_st_c) && (bist_addr_q < 9'd32);
  wire bist_d64_act_c  = (bist_wr_st_c || bist_rd_st_c) && (bist_addr_q < 9'd64);
  wire bist_d128_act_c = (bist_wr_st_c || bist_rd_st_c) && (bist_addr_q < 9'd128);
  wire bist_d256_act_c = (bist_wr_st_c || bist_rd_st_c) && (bist_addr_q < 9'd256);
  wire bist_d512_act_c = (bist_wr_st_c || bist_rd_st_c);

  wire [7:0]   eff_set_c     = bist_act_c ? bist_eff_addr_c[7:0] : cmd_set_q;
  wire [8:0]   eff_l2_addr_c = bist_act_c ? bist_eff_addr_c      : {cmd_way_q[1], cmd_set_q};
  wire [63:0]  eff_wd64_c    = bist_act_c ? (inj_en_c ? (bist_wd64_lo_c ^ 64'd1) : bist_wd64_lo_c)
                                          : cmd_wdata_q;
  wire [127:0] eff_wd128_c   = bist_act_c ? (inj_en_c ? (bist_wd128_c ^ 128'd1) : bist_wd128_c)
                                          : {cmd_wdata_q, cmd_wdata_q};
  wire [511:0] eff_line_l1i_c = bist_act_c ? {4{eff_wd128_c}} : {8{cmd_wdata_q}};
  wire [511:0] eff_line_l1d_c = {8{eff_wd64_c}};
  wire [7:0]   eff_wm8_c     = bist_act_c ? 8'hFF : cmd_wmask_q;

  // L1D tag bit-flip targets lo-32b macro (even ID 84..98) or hi-32b macro (odd ID 85..99)
  wire         inj_l1d_tag_hi_c = inj_en_c && (inj_macro_c >= 8'd84) && (inj_macro_c < 8'd100) && inj_macro_c[0];
  wire [49:0]  eff_tag_c        = bist_act_c
                                ? (inj_en_c
                                   ? (inj_l1d_tag_hi_c ? (bist_tag50_c ^ 50'h0_0001_0000_0000)
                                                       : (bist_tag50_c ^ 50'd1))
                                   : bist_tag50_c)
                                : cmd_tag_q;

  // ------------------------------------------------ 1. L1I Hard SRAM (IDs 0..19)
  logic [3:0]         l1i_ce_c, l1i_we_c, l1i_tce_c, l1i_twe_c;
  logic [63:0]        l1i_wmask_c;
  logic [3:0][511:0]  l1i_rdata_w;
  logic [3:0][49:0]   l1i_rtag_w;

  always_comb begin : comb_l1i_ctl
    l1i_ce_c    = 4'b0000;
    l1i_we_c    = 4'b0000;
    l1i_tce_c   = 4'b0000;
    l1i_twe_c   = 4'b0000;
    l1i_wmask_c = {8{eff_wm8_c}};
    if (inj_en_c) begin
      if (inj_macro_c < 8'd16) begin
        logic [1:0] w_v, s_v;
        w_v = inj_macro_c[3:2];
        s_v = inj_macro_c[1:0];
        l1i_ce_c[w_v] = 1'b1;
        l1i_we_c[w_v] = 1'b1;
        l1i_wmask_c   = 64'h0000_FFFF << ({4'd0, s_v} << 4);
      end else if (inj_macro_c < 8'd20) begin
        logic [1:0] tw_v;
        tw_v = inj_macro_c[1:0];
        l1i_tce_c[tw_v] = 1'b1;
        l1i_twe_c[tw_v] = 1'b1;
      end
    end else if (bist_d256_act_c) begin
      l1i_ce_c  = 4'b1111;
      l1i_we_c  = {4{bist_wr_st_c}};
      l1i_tce_c = 4'b1111;
      l1i_twe_c = {4{bist_wr_st_c}};
    end else if (!bist_act_c && cmd_valid_q && (cmd_target_q == 3'd0)) begin
      l1i_ce_c  = cmd_we_q ? (4'b0001 << cmd_way_q) : 4'b1111;
      l1i_we_c  = cmd_we_q ? (4'b0001 << cmd_way_q) : 4'b0000;
      l1i_tce_c = l1i_ce_c;
      l1i_twe_c = l1i_we_c;
    end
  end

  w4_l1i_data_ics55 #(
      .SETS          (256),
      .WAYS          (4),
      .LINE_BITS     (512),
      .TAG_W         (50),
      .USE_HARD_SRAM (1'b1),
      .TAG_SRAM_EN   (1'b1)
  ) u_l1i_sram (
      .clk_i        (sram_gclk_w),
      .data_ce_i    (l1i_ce_c),
      .data_we_i    (l1i_we_c),
      .data_wmask_i (l1i_wmask_c),
      .data_set_i   (eff_set_c),
      .data_wdata_i (eff_line_l1i_c),
      .data_rdata_o (l1i_rdata_w),
      .tag_ce_i     (l1i_tce_c),
      .tag_we_i     (l1i_twe_c),
      .tag_set_i    (eff_set_c),
      .tag_wdata_i  (eff_tag_c),
      .tag_rdata_o  (l1i_rtag_w)
  );

  // ------------------------------------------------ 2. L1D Hard SRAM (IDs 20..99)
  logic [1:0][3:0][7:0]   l1d_ce_c, l1d_we_c;
  logic [1:0][3:0]        l1d_tce_c, l1d_twe_c;
  logic [1:0][3:0][511:0] l1d_rdata_w;
  logic [1:0][3:0][49:0]  l1d_rtag_w;

  always_comb begin : comb_l1d_ctl
    logic bk_v;
    bk_v      = 1'b0;
    l1d_ce_c  = '0;
    l1d_we_c  = '0;
    l1d_tce_c = '0;
    l1d_twe_c = '0;
    if (inj_en_c) begin
      if ((inj_macro_c >= 8'd20) && (inj_macro_c < 8'd84)) begin
        logic [5:0] idx_v;
        idx_v = 6'(inj_macro_c - 8'd20);
        l1d_ce_c[idx_v[5]][idx_v[4:3]][idx_v[2:0]] = 1'b1;
        l1d_we_c[idx_v[5]][idx_v[4:3]][idx_v[2:0]] = 1'b1;
      end else if ((inj_macro_c >= 8'd84) && (inj_macro_c < 8'd100)) begin
        logic [3:0] tidx_v;
        tidx_v = 4'(inj_macro_c - 8'd84);
        l1d_tce_c[tidx_v[3]][tidx_v[2:1]] = 1'b1;
        l1d_twe_c[tidx_v[3]][tidx_v[2:1]] = 1'b1;
      end
    end else if (bist_d128_act_c) begin
      l1d_ce_c  = {64{1'b1}};
      l1d_we_c  = {64{bist_wr_st_c}};
      l1d_tce_c = 8'hFF;
      l1d_twe_c = {8{bist_wr_st_c}};
    end else if (!bist_act_c && cmd_valid_q && ((cmd_target_q == 3'd1) || (cmd_target_q == 3'd2))) begin
      bk_v = (cmd_target_q == 3'd2);
      l1d_tce_c[bk_v] = cmd_we_q ? (4'b0001 << cmd_way_q) : 4'b1111;
      l1d_twe_c[bk_v] = cmd_we_q ? (4'b0001 << cmd_way_q) : 4'b0000;
      for (int unsigned w = 0; w < 4; w = w + 1) begin
        if (!cmd_we_q || (cmd_way_q == w[1:0])) begin
          l1d_ce_c[bk_v][w][cmd_word_q] = 1'b1;
          l1d_we_c[bk_v][w][cmd_word_q] = cmd_we_q;
        end
      end
    end
  end

  w4_l1d_data_ics55 #(
      .BANKS          (2),
      .BANK_SETS      (128),
      .WAYS           (4),
      .WORDS_PER_LINE (8),
      .WORD_W         (64),
      .TAG_W          (50),
      .USE_HARD_SRAM  (1'b1),
      .TAG_SRAM_EN    (1'b1)
  ) u_l1d_sram (
      .clk_i        (sram_gclk_w),
      .word_ce_i    (l1d_ce_c),
      .word_we_i    (l1d_we_c),
      .word_wmask_i ({eff_wm8_c, eff_wm8_c}),
      .bank_set_i   ({eff_set_c[6:0], eff_set_c[6:0]}),
      .bank_wdata_i ({eff_line_l1d_c, eff_line_l1d_c}),
      .bank_rdata_o (l1d_rdata_w),
      .tag_ce_i     (l1d_tce_c),
      .tag_we_i     (l1d_twe_c),
      .tag_wdata_i  ({eff_tag_c, eff_tag_c}),
      .tag_rdata_o  (l1d_rtag_w)
  );

  // ------------------------------------------------ 3. Tile-L0 Hard SRAM (IDs 100..115)
  logic [3:0][3:0][127:0] tl0_rdata_w;
  logic [127:0]           tl0_web_c;
  always_comb begin : comb_tl0_web
    for (int unsigned i = 0; i < 128; i = i + 1) begin
      tl0_web_c[i] = ~eff_wm8_c[(i >> 3) & 7];
    end
  end

  for (genvar bk = 0; bk < 4; bk = bk + 1) begin : g_tl0_bank
    for (genvar sl = 0; sl < 4; sl = sl + 1) begin : g_tl0_slice
      localparam logic [7:0] TL0_ID = 8'(100 + bk * 4 + sl);
      logic tl0_inj_hit_c, tl0_ce_c, tl0_we_c;
      assign tl0_inj_hit_c = inj_en_c && (inj_macro_c == TL0_ID);
      assign tl0_ce_c = tl0_inj_hit_c || bist_d64_act_c ||
                        (!bist_act_c && cmd_valid_q && (cmd_target_q == 3'd3) &&
                         (cmd_way_q == bk[1:0]) && (cmd_word_q[2:1] == sl[1:0]));
      assign tl0_we_c = tl0_inj_hit_c || (bist_d64_act_c ? bist_wr_st_c : (tl0_ce_c && !bist_act_c && cmd_we_q));

      ics55_ecos_sram_64x128_m4 u_tl0_64x128 (
          .CLK  (sram_gclk_w),
          .CEB  (~tl0_ce_c),
          .GWEB (~tl0_we_c),
          .WEB  (tl0_web_c),
          .A    (eff_set_c[5:0]),
          .D    (eff_wd128_c),
          .Q    (tl0_rdata_w[bk][sl]),
          .MARE (1'b0),
          .MAR  (4'b1000)
      );
    end
  end

  // ------------------------------------------------ 4. BPU (IDs 116..123) & L2-STLB (IDs 124..127)
  logic [7:0][63:0] bpu64_rdata_w;
  logic [3:0][31:0] stlb32_rdata_w;

  for (genvar i = 0; i < 8; i = i + 1) begin : g_bpu_256x64
    localparam logic [7:0] BPU_ID = 8'(116 + i);
    logic bpu_inj_hit_c, bpu_ce_c, bpu_we_c;
    assign bpu_inj_hit_c = inj_en_c && (inj_macro_c == BPU_ID);
    assign bpu_ce_c = bpu_inj_hit_c || bist_d256_act_c ||
                      (!bist_act_c && cmd_valid_q && (cmd_target_q == 3'd4) && (cmd_word_q == i[2:0]));
    assign bpu_we_c = bpu_inj_hit_c || (bist_d256_act_c ? bist_wr_st_c : (bpu_ce_c && !bist_act_c && cmd_we_q));

    w4_sram_1rw_ics55 #(
        .DEPTH         (256),
        .DATA_W        (64),
        .USE_HARD_SRAM (1'b1)
    ) u_bpu_sram (
        .clk_i   (sram_gclk_w),
        .ce_i    (bpu_ce_c),
        .we_i    (bpu_we_c),
        .wmask_i (eff_wm8_c),
        .addr_i  (eff_set_c),
        .wdata_i (eff_wd64_c),
        .rdata_o (bpu64_rdata_w[i])
    );
  end

  for (genvar j = 0; j < 4; j = j + 1) begin : g_stlb_256x32
    localparam logic [7:0] STLB_ID = 8'(124 + j);
    logic stlb_inj_hit_c, stlb_ce_c, stlb_we_c;
    assign stlb_inj_hit_c = inj_en_c && (inj_macro_c == STLB_ID);
    assign stlb_ce_c = stlb_inj_hit_c || bist_d256_act_c ||
                       (!bist_act_c && cmd_valid_q && (cmd_target_q == 3'd7) && (cmd_way_q == j[1:0]));
    assign stlb_we_c = stlb_inj_hit_c || (bist_d256_act_c ? bist_wr_st_c : (stlb_ce_c && !bist_act_c && cmd_we_q));

    w4_sram_1rw_ics55 #(
        .DEPTH         (256),
        .DATA_W        (32),
        .USE_HARD_SRAM (1'b1)
    ) u_stlb_sram (
        .clk_i   (sram_gclk_w),
        .ce_i    (stlb_ce_c),
        .we_i    (stlb_we_c),
        .wmask_i (eff_wm8_c[3:0]),
        .addr_i  (eff_set_c),
        .wdata_i (eff_wd64_c[31:0]),
        .rdata_o (stlb32_rdata_w[j])
    );
  end

  // ------------------------------------------------ 5. Chimera uOp-Cache / fe_lbuf (IDs 128..131)
  logic [3:0][127:0] uop_rdata_w;
  for (genvar u = 0; u < 4; u = u + 1) begin : g_uop_32x128
    localparam logic [7:0] UOP_ID = 8'(128 + u);
    logic uop_inj_hit_c, uop_ce_c, uop_we_c;
    assign uop_inj_hit_c = inj_en_c && (inj_macro_c == UOP_ID);
    assign uop_ce_c = uop_inj_hit_c || bist_d32_act_c ||
                      (!bist_act_c && cmd_valid_q && (cmd_target_q == 3'd5) && (cmd_way_q == u[1:0]));
    assign uop_we_c = uop_inj_hit_c || (bist_d32_act_c ? bist_wr_st_c : (uop_ce_c && !bist_act_c && cmd_we_q));

    ics55_ecos_sram_32x128_m4_vt2 u_uop_32x128 (
        .CLK  (sram_gclk_w),
        .CEB  (~uop_ce_c),
        .GWEB (~uop_we_c),
        .WEB  (tl0_web_c),
        .A    (eff_set_c[4:0]),
        .D    (eff_wd128_c),
        .Q    (uop_rdata_w[u]),
        .MARE (1'b0),
        .MAR  (4'b1000)
    );
  end

  // ------------------------------------------------ 6. MoXOR-L2 Slice (IDs 132..147)
  logic [15:0][63:0] l2_rdata_w;
  logic [63:0]       l2_web_c;
  always_comb begin : comb_l2_web
    for (int unsigned b = 0; b < 8; b = b + 1) begin
      l2_web_c[b * 8 +: 8] = {8{~eff_wm8_c[b]}};
    end
  end

  for (genvar m = 0; m < 16; m = m + 1) begin : g_moxor_l2_512x64
    localparam logic [7:0] L2_ID = 8'(132 + m);
    logic l2_inj_hit_c, l2_ce_c, l2_we_c;
    assign l2_inj_hit_c = inj_en_c && (inj_macro_c == L2_ID);
    assign l2_ce_c = l2_inj_hit_c || bist_d512_act_c ||
                     (!bist_act_c && cmd_valid_q && (cmd_target_q == 3'd6) &&
                      ({cmd_way_q[0], cmd_word_q} == m[3:0]));
    assign l2_we_c = l2_inj_hit_c || (bist_d512_act_c ? bist_wr_st_c : (l2_ce_c && !bist_act_c && cmd_we_q));

    ics55_ecos_sram_512x64_m4 u_l2_512x64 (
        .CLK  (sram_gclk_w),
        .CEB  (~l2_ce_c),
        .GWEB (~l2_we_c),
        .WEB  (l2_web_c),
        .A    (eff_l2_addr_c),
        .D    (eff_wd64_c),
        .Q    (l2_rdata_w[m]),
        .MARE (1'b0),
        .MAR  (4'b1000)
    );
  end

  // ------------------------------------------------ Parallel 148-Macro BIST Comparator
  always_comb begin : comb_bist_compare_all148
    logic [63:0]  exp64_v;
    logic [127:0] exp128_v;
    logic [49:0]  exp_tag_v;
    logic         en32_v, en64_v, en128_v, en256_v, en512_v;
    exp64_v   = bist_pat64(bist_rd_addr_q, 1'b0);
    exp128_v  = bist_pat128(bist_rd_addr_q);
    exp_tag_v = bist_pat_tag50(bist_rd_addr_q);
    en32_v    = bist_rd_v_q && (bist_rd_addr_q < 9'd32);
    en64_v    = bist_rd_v_q && (bist_rd_addr_q < 9'd64);
    en128_v   = bist_rd_v_q && (bist_rd_addr_q < 9'd128);
    en256_v   = bist_rd_v_q && (bist_rd_addr_q < 9'd256);
    en512_v   = bist_rd_v_q;

    bist_macro_err_c = 148'd0;

    // 0..15: L1I Data (4 ways x 4 slices x 128b)
    for (int unsigned w = 0; w < 4; w = w + 1) begin
      for (int unsigned s = 0; s < 4; s = s + 1) begin
        bist_macro_err_c[w * 4 + s] = en256_v && (l1i_rdata_w[w][s * 128 +: 128] != exp128_v);
      end
    end
    // 16..19: L1I Tag (4 ways x 50b)
    for (int unsigned w = 0; w < 4; w = w + 1) begin
      bist_macro_err_c[16 + w] = en256_v && (l1i_rtag_w[w] != exp_tag_v);
    end
    // 20..83: L1D Data (2 banks x 4 ways x 8 words x 64b)
    for (int unsigned b = 0; b < 2; b = b + 1) begin
      for (int unsigned w = 0; w < 4; w = w + 1) begin
        for (int unsigned wd = 0; wd < 8; wd = wd + 1) begin
          bist_macro_err_c[20 + b * 32 + w * 8 + wd] = en128_v && (l1d_rdata_w[b][w][wd * 64 +: 64] != exp64_v);
        end
      end
    end
    // 84..99: L1D Tag (2 banks x 4 ways x {lo32, hi18})
    for (int unsigned b = 0; b < 2; b = b + 1) begin
      for (int unsigned w = 0; w < 4; w = w + 1) begin
        bist_macro_err_c[84 + b * 8 + w * 2]     = en128_v && (l1d_rtag_w[b][w][31:0]  != exp_tag_v[31:0]);
        bist_macro_err_c[84 + b * 8 + w * 2 + 1] = en128_v && (l1d_rtag_w[b][w][49:32] != exp_tag_v[49:32]);
      end
    end
    // 100..115: Tile-L0 Data (4 banks x 4 slices x 128b)
    for (int unsigned bk = 0; bk < 4; bk = bk + 1) begin
      for (int unsigned sl = 0; sl < 4; sl = sl + 1) begin
        bist_macro_err_c[100 + bk * 4 + sl] = en64_v && (tl0_rdata_w[bk][sl] != exp128_v);
      end
    end
    // 116..123: BPU (8 x 64b)
    for (int unsigned i = 0; i < 8; i = i + 1) begin
      bist_macro_err_c[116 + i] = en256_v && (bpu64_rdata_w[i] != exp64_v);
    end
    // 124..127: L2-STLB (4 x 32b)
    for (int unsigned j = 0; j < 4; j = j + 1) begin
      bist_macro_err_c[124 + j] = en256_v && (stlb32_rdata_w[j] != exp64_v[31:0]);
    end
    // 128..131: Chimera uOp / fe_lbuf (4 x 128b)
    for (int unsigned u = 0; u < 4; u = u + 1) begin
      bist_macro_err_c[128 + u] = en32_v && (uop_rdata_w[u] != exp128_v);
    end
    // 132..147: MoXOR-L2 Slice (16 x 64b, full 0..511 depth)
    for (int unsigned m = 0; m < 16; m = m + 1) begin
      bist_macro_err_c[132 + m] = en512_v && (l2_rdata_w[m] != exp64_v);
    end
  end

  // ------------------------------------------------ Registered Functional Response Mux
  logic [2:0]  rsp_target_q;
  logic [1:0]  rsp_way_q;
  logic [2:0]  rsp_word_q;
  logic        rsp_v1_q;
  logic [63:0] l1i_word_rd_c, l1d0_word_rd_c, l1d1_word_rd_c, tl0_word_rd_c, bpu_word_rd_c;
  logic [63:0] uop_word_rd_c, l2_word_rd_c, stlb_word_rd_c;
  logic [49:0] l1i_tag_rd_c, l1d0_tag_rd_c, l1d1_tag_rd_c;

  always_comb begin : comb_rd_mux
    l1i_word_rd_c  = l1i_rdata_w[rsp_way_q][rsp_word_q * 64 +: 64];
    l1i_tag_rd_c   = l1i_rtag_w[rsp_way_q];
    l1d0_word_rd_c = l1d_rdata_w[0][rsp_way_q][rsp_word_q * 64 +: 64];
    l1d0_tag_rd_c  = l1d_rtag_w[0][rsp_way_q];
    l1d1_word_rd_c = l1d_rdata_w[1][rsp_way_q][rsp_word_q * 64 +: 64];
    l1d1_tag_rd_c  = l1d_rtag_w[1][rsp_way_q];
    tl0_word_rd_c  = rsp_word_q[0] ? tl0_rdata_w[rsp_way_q][rsp_word_q[2:1]][127:64]
                                   : tl0_rdata_w[rsp_way_q][rsp_word_q[2:1]][63:0];
    bpu_word_rd_c  = bpu64_rdata_w[rsp_word_q];
    uop_word_rd_c  = rsp_word_q[0] ? uop_rdata_w[rsp_way_q][127:64] : uop_rdata_w[rsp_way_q][63:0];
    l2_word_rd_c   = l2_rdata_w[{rsp_way_q[0], rsp_word_q}];
    stlb_word_rd_c = {32'd0, stlb32_rdata_w[rsp_way_q]};
  end

  logic        rsp_valid_q;
  logic [63:0] rsp_rdata_q;
  logic [49:0] rsp_rtag_q;

  always_ff @(posedge ext_clk_i) begin : ff_rsp_out
    if (rst_s) begin
      rsp_v1_q     <= 1'b0;
      rsp_target_q <= 3'd0;
      rsp_way_q    <= 2'd0;
      rsp_word_q   <= 3'd0;
      rsp_valid_q  <= 1'b0;
      rsp_rdata_q  <= 64'd0;
      rsp_rtag_q   <= 50'd0;
    end else begin
      rsp_v1_q     <= !bist_act_c && cmd_valid_q && !cmd_we_q;
      rsp_target_q <= cmd_target_q;
      rsp_way_q    <= cmd_way_q;
      rsp_word_q   <= cmd_word_q;
      rsp_valid_q  <= rsp_v1_q;
      case (rsp_target_q)
        3'd0: begin rsp_rdata_q <= l1i_word_rd_c;  rsp_rtag_q <= l1i_tag_rd_c;  end
        3'd1: begin rsp_rdata_q <= l1d0_word_rd_c; rsp_rtag_q <= l1d0_tag_rd_c; end
        3'd2: begin rsp_rdata_q <= l1d1_word_rd_c; rsp_rtag_q <= l1d1_tag_rd_c; end
        3'd3: begin rsp_rdata_q <= tl0_word_rd_c;  rsp_rtag_q <= 50'd0;         end
        3'd4: begin rsp_rdata_q <= bpu_word_rd_c;  rsp_rtag_q <= 50'd0;         end
        3'd5: begin rsp_rdata_q <= uop_word_rd_c;  rsp_rtag_q <= 50'd0;         end
        3'd6: begin rsp_rdata_q <= l2_word_rd_c;   rsp_rtag_q <= 50'd0;         end
        default: begin rsp_rdata_q <= stlb_word_rd_c; rsp_rtag_q <= 50'd0;      end
      endcase
    end
  end

  assign rsp_valid_o = rsp_valid_q;
  assign rsp_rdata_o = rsp_rdata_q;
  assign rsp_rtag_o  = rsp_rtag_q;

endmodule : w4_std_prod_55nm_top

`default_nettype wire
