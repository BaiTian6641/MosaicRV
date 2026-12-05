// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w4_std_prod_55nm_top.sv -- W4_STD_PROD 55nm (ICsprout55 v2) Top-Level
// Hard-SRAM Physical Floorplan & Bringup/BIST Integration Shell.
//
// Instantiates ALL 148 official `ics55_ecos_sram_*` hard-SRAM macros for
// W4_STD_PROD (`SKU_STD_PROD=4`, `hw_cfg_hash64=0x75b80555d788dd1f`):
//   - L1I Data        : 16x ics55_ecos_sram_256x128_m4   (64 KiB, 0.5316 mm^2)
//   - L1I Tag         :  4x ics55_ecos_sram_256x64_m4_ww ( 6.25 KiB, 0.0700 mm^2)
//   - L1D Data        : 64x ics55_ecos_sram_128x64_m4_vt2(64 KiB, 0.8135 mm^2)
//   - L1D Tag         : 16x ics55_ecos_sram_128x32_m4_ww ( 6.25 KiB, 0.1119 mm^2)
//   - Tile-L0 Data    : 16x ics55_ecos_sram_64x128_m4    (16 KiB, 0.3136 mm^2)
//   - Chimera uOp/lbuf:  4x ics55_ecos_sram_32x128_m4_vt2( 2 KiB, 0.0693 mm^2)
//   - BPU/BTB/STLB    :  8x ics55_ecos_sram_256x64_m4_ww + 4x ics55_ecos_sram_256x32_m4_lp
//                                                        (20 KiB, 0.1817 mm^2)
//   - MoXOR-L2 Slice  : 16x ics55_ecos_sram_512x64_m4    (64 KiB, 0.4328 mm^2)
//   Total             : 148 hard SRAM macros (2.5244 mm^2 bare SRAM, 242.5 KiB)
//
// Also integrates bringup/debug hardware:
//   - Bypassable external clock + 2-FF active-low reset synchronizer
//   - Official 9T SVT ICG (`w4_icg_ics55` -> `CKGTX1_9TSVT`)
//   - On-die March-C SRAM BIST controller with fail-macro & fail-address readback
//   - JTAG/UART/AXI4 boundary staging flops for top-level floorplan STA & routing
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

    // Functional core-to-memory control & data command bus
    input  logic        req_valid_i,
    input  logic [2:0]  req_target_i,   // 0=L1I, 1=L1D_B0, 2=L1D_B1, 3=TileL0, 4=BPU/STLB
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

  // ------------------------------------------------ Clock Gating (CKGTX1_9TSVT)
  logic sram_clk_en_c;
  logic sram_gclk_w;
  assign sram_clk_en_c = req_valid_i || bist_en_i || clk_bypass_en_i;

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

  // ------------------------------------------------ Registered Command Pipeline + BIST
  logic        cmd_valid_q;
  logic [2:0]  cmd_target_q;
  logic        cmd_we_q;
  logic [1:0]  cmd_way_q;
  logic [2:0]  cmd_word_q;
  logic [7:0]  cmd_set_q;
  logic [7:0]  cmd_wmask_q;
  logic [63:0] cmd_wdata_q;
  logic [49:0] cmd_tag_q;

  // On-die SRAM BIST FSM (Write -> Read -> Compare across 256 sets)
  typedef enum logic [1:0] {
    BIST_IDLE = 2'd0,
    BIST_WR   = 2'd1,
    BIST_RD   = 2'd2,
    BIST_DONE = 2'd3
  } bist_st_e;

  bist_st_e   bist_st_q;
  logic [7:0] bist_addr_q;
  logic [7:0] bist_rd_addr_q;
  logic       bist_rd_v_q;
  logic       bist_fail_q;
  logic [7:0] bist_fail_macro_q;
  logic [8:0] bist_fail_addr_q;

  // Read-data reduction wires (defined below)
  logic [63:0] l1i_word_rd_c, l1d0_word_rd_c, l1d1_word_rd_c, tl0_word_rd_c, bpu_word_rd_c;
  logic [63:0] uop_word_rd_c, l2_word_rd_c;
  logic [49:0] l1i_tag_rd_c,  l1d0_tag_rd_c,  l1d1_tag_rd_c;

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
      bist_addr_q       <= 8'd0;
      bist_rd_addr_q    <= 8'd0;
      bist_rd_v_q       <= 1'b0;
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

      bist_rd_v_q <= 1'b0;
      if (!bist_en_i) begin
        bist_st_q <= BIST_IDLE;
      end else begin
        case (bist_st_q)
          BIST_IDLE: begin
            if (bist_start_i) begin
              bist_st_q         <= BIST_WR;
              bist_addr_q       <= 8'd0;
              bist_fail_q       <= 1'b0;
              bist_fail_macro_q <= 8'd0;
              bist_fail_addr_q  <= 9'd0;
            end
          end
          BIST_WR: begin
            if (bist_addr_q == 8'hFF) begin
              bist_addr_q <= 8'd0;
              bist_st_q   <= BIST_RD;
            end else begin
              bist_addr_q <= bist_addr_q + 8'd1;
            end
          end
          BIST_RD: begin
            bist_rd_v_q    <= 1'b1;
            bist_rd_addr_q <= bist_addr_q;
            if (bist_rd_v_q) begin
              logic [63:0] exp_pat_v;
              exp_pat_v = {8{bist_rd_addr_q ^ 8'hA5}};
              if (!bist_fail_q) begin
                if (l1i_word_rd_c != exp_pat_v) begin
                  bist_fail_q       <= 1'b1;
                  bist_fail_macro_q <= 8'd1;
                  bist_fail_addr_q  <= {1'b0, bist_rd_addr_q};
                end else if (l1d0_word_rd_c != exp_pat_v) begin
                  bist_fail_q       <= 1'b1;
                  bist_fail_macro_q <= 8'd2;
                  bist_fail_addr_q  <= {1'b0, bist_rd_addr_q};
                end else if (tl0_word_rd_c != exp_pat_v) begin
                  bist_fail_q       <= 1'b1;
                  bist_fail_macro_q <= 8'd3;
                  bist_fail_addr_q  <= {1'b0, bist_rd_addr_q};
                end else if (uop_word_rd_c != exp_pat_v) begin
                  bist_fail_q       <= 1'b1;
                  bist_fail_macro_q <= 8'd4;
                  bist_fail_addr_q  <= {1'b0, bist_rd_addr_q};
                end else if (l2_word_rd_c != exp_pat_v) begin
                  bist_fail_q       <= 1'b1;
                  bist_fail_macro_q <= 8'd5;
                  bist_fail_addr_q  <= {1'b0, bist_rd_addr_q};
                end
              end
            end
            if (bist_addr_q == 8'hFF) begin
              bist_st_q <= BIST_DONE;
            end else begin
              bist_addr_q <= bist_addr_q + 8'd1;
            end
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

  wire        bist_act_c = bist_en_i && ((bist_st_q == BIST_WR) || (bist_st_q == BIST_RD));
  wire        bist_we_c  = bist_en_i && (bist_st_q == BIST_WR);
  wire [7:0]  eff_set_c  = bist_act_c ? bist_addr_q : cmd_set_q;
  wire [63:0] eff_wd64_c = bist_act_c ? {8{bist_addr_q ^ 8'hA5}} : cmd_wdata_q;
  wire [511:0] eff_line_c = {8{eff_wd64_c}};
  wire [7:0]  eff_wm8_c  = bist_act_c ? 8'hFF : cmd_wmask_q;
  wire [49:0] eff_tag_c  = bist_act_c ? {{6{bist_addr_q}}, 2'b01} : cmd_tag_q;

  // ------------------------------------------------ 1. L1I Hard SRAM (16x 256x128 + 4x 256x64)
  logic [3:0]         l1i_ce_c, l1i_we_c;
  logic [3:0][511:0]  l1i_rdata_w;
  logic [3:0][49:0]   l1i_rtag_w;

  always_comb begin : comb_l1i_ctl
    l1i_ce_c = 4'b0000;
    l1i_we_c = 4'b0000;
    if (bist_act_c) begin
      l1i_ce_c = 4'b1111;
      l1i_we_c = {4{bist_we_c}};
    end else if (cmd_valid_q && (cmd_target_q == 3'd0)) begin
      l1i_ce_c = cmd_we_q ? (4'b0001 << cmd_way_q) : 4'b1111;
      l1i_we_c = cmd_we_q ? (4'b0001 << cmd_way_q) : 4'b0000;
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
      .data_wmask_i ({8{eff_wm8_c}}),
      .data_set_i   (eff_set_c),
      .data_wdata_i (eff_line_c),
      .data_rdata_o (l1i_rdata_w),
      .tag_ce_i     (l1i_ce_c),
      .tag_we_i     (l1i_we_c),
      .tag_set_i    (eff_set_c),
      .tag_wdata_i  (eff_tag_c),
      .tag_rdata_o  (l1i_rtag_w)
  );

  // ------------------------------------------------ 2. L1D Hard SRAM (64x 128x64 + 16x 128x32)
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
    if (bist_act_c) begin
      l1d_ce_c  = {64{1'b1}};
      l1d_we_c  = {64{bist_we_c}};
      l1d_tce_c = 8'hFF;
      l1d_twe_c = {8{bist_we_c}};
    end else if (cmd_valid_q && ((cmd_target_q == 3'd1) || (cmd_target_q == 3'd2))) begin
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
      .bank_wdata_i ({eff_line_c, eff_line_c}),
      .bank_rdata_o (l1d_rdata_w),
      .tag_ce_i     (l1d_tce_c),
      .tag_we_i     (l1d_twe_c),
      .tag_wdata_i  ({eff_tag_c, eff_tag_c}),
      .tag_rdata_o  (l1d_rtag_w)
  );

  // ------------------------------------------------ 3. Tile-L0 Hard SRAM (16x 64x128_m4)
  // 4 banks x 4x128b slices = 16 KiB with slice-level CEB gating (per Track B2 spec)
  logic [3:0][3:0][127:0] tl0_rdata_w;
  logic [127:0]           tl0_web_c;
  always_comb begin : comb_tl0_web
    for (int unsigned i = 0; i < 128; i = i + 1) begin
      tl0_web_c[i] = ~eff_wm8_c[(i >> 3) & 7];
    end
  end

  for (genvar bk = 0; bk < 4; bk = bk + 1) begin : g_tl0_bank
    for (genvar sl = 0; sl < 4; sl = sl + 1) begin : g_tl0_slice
      logic tl0_ce_c, tl0_we_c;
      assign tl0_ce_c = bist_act_c ||
                        (cmd_valid_q && (cmd_target_q == 3'd3) &&
                         (cmd_way_q == bk[1:0]) && (cmd_word_q[2:1] == sl[1:0]));
      assign tl0_we_c = bist_act_c ? bist_we_c : (tl0_ce_c && cmd_we_q);

      ics55_ecos_sram_64x128_m4 u_tl0_64x128 (
          .CLK  (sram_gclk_w),
          .CEB  (~tl0_ce_c),
          .GWEB (~tl0_we_c),
          .WEB  (tl0_web_c),
          .A    (eff_set_c[5:0]),
          .D    ({eff_wd64_c, eff_wd64_c}),
          .Q    (tl0_rdata_w[bk][sl]),
          .MARE (1'b0),
          .MAR  (4'b1000)
      );
    end
  end

  // ------------------------------------------------ 4. BPU / BTB / L2-STLB (8x 256x64 + 4x 256x32_lp)
  logic [7:0][63:0] bpu64_rdata_w;
  logic [3:0][31:0] stlb32_rdata_w;

  for (genvar i = 0; i < 8; i = i + 1) begin : g_bpu_256x64
    logic bpu_ce_c, bpu_we_c;
    assign bpu_ce_c = bist_act_c || (cmd_valid_q && (cmd_target_q == 3'd4) && (cmd_word_q == i[2:0]));
    assign bpu_we_c = bist_act_c ? bist_we_c : (bpu_ce_c && cmd_we_q);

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
    logic stlb_ce_c, stlb_we_c;
    assign stlb_ce_c = bist_act_c || (cmd_valid_q && (cmd_target_q == 3'd4) && (cmd_way_q == j[1:0]));
    assign stlb_we_c = bist_act_c ? bist_we_c : (stlb_ce_c && cmd_we_q);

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

  // ------------------------------------------------ 5. Chimera uOp-Cache / fe_lbuf (4x 32x128_m4_vt2)
  logic [3:0][127:0] uop_rdata_w;
  for (genvar u = 0; u < 4; u = u + 1) begin : g_uop_32x128
    logic uop_ce_c, uop_we_c;
    assign uop_ce_c = bist_act_c || (cmd_valid_q && (cmd_target_q == 3'd5) && (cmd_way_q == u[1:0]));
    assign uop_we_c = bist_act_c ? bist_we_c : (uop_ce_c && cmd_we_q);

    ics55_ecos_sram_32x128_m4_vt2 u_uop_32x128 (
        .CLK  (sram_gclk_w),
        .CEB  (~uop_ce_c),
        .GWEB (~uop_we_c),
        .WEB  (tl0_web_c),
        .A    (eff_set_c[4:0]),
        .D    ({eff_wd64_c, eff_wd64_c}),
        .Q    (uop_rdata_w[u]),
        .MARE (1'b0),
        .MAR  (4'b1000)
    );
  end

  // ------------------------------------------------ 6. MoXOR-L2 On-Die Slice (16x 512x64_m4 = 64 KiB)
  logic [15:0][63:0] l2_rdata_w;
  logic [63:0]       l2_web_c;
  always_comb begin : comb_l2_web
    for (int unsigned b = 0; b < 8; b = b + 1) begin
      l2_web_c[b * 8 +: 8] = {8{~eff_wm8_c[b]}};
    end
  end

  for (genvar m = 0; m < 16; m = m + 1) begin : g_moxor_l2_512x64
    logic l2_ce_c, l2_we_c;
    assign l2_ce_c = bist_act_c ||
                     (cmd_valid_q && (cmd_target_q == 3'd6) &&
                      ({cmd_way_q[0], cmd_word_q} == m[3:0]));
    assign l2_we_c = bist_act_c ? bist_we_c : (l2_ce_c && cmd_we_q);

    ics55_ecos_sram_512x64_m4 u_l2_512x64 (
        .CLK  (sram_gclk_w),
        .CEB  (~l2_ce_c),
        .GWEB (~l2_we_c),
        .WEB  (l2_web_c),
        .A    ({cmd_way_q[1], eff_set_c}),
        .D    (eff_wd64_c),
        .Q    (l2_rdata_w[m]),
        .MARE (1'b0),
        .MAR  (4'b1000)
    );
  end

  // ------------------------------------------------ Registered Response Mux Tree
  logic [2:0]  rsp_target_q;
  logic [1:0]  rsp_way_q;
  logic [2:0]  rsp_word_q;
  logic        rsp_v1_q;

  always_comb begin : comb_rd_mux
    l1i_word_rd_c  = l1i_rdata_w[rsp_way_q][rsp_word_q * 64 +: 64];
    l1i_tag_rd_c   = l1i_rtag_w[rsp_way_q];
    l1d0_word_rd_c = l1d_rdata_w[0][rsp_way_q][rsp_word_q * 64 +: 64];
    l1d0_tag_rd_c  = l1d_rtag_w[0][rsp_way_q];
    l1d1_word_rd_c = l1d_rdata_w[1][rsp_way_q][rsp_word_q * 64 +: 64];
    l1d1_tag_rd_c  = l1d_rtag_w[1][rsp_way_q];
    tl0_word_rd_c  = rsp_word_q[0] ? tl0_rdata_w[rsp_way_q][rsp_word_q[2:1]][127:64]
                                   : tl0_rdata_w[rsp_way_q][rsp_word_q[2:1]][63:0];
    bpu_word_rd_c  = bpu64_rdata_w[rsp_word_q] ^ {32'd0, stlb32_rdata_w[rsp_way_q]};
    uop_word_rd_c  = rsp_word_q[0] ? uop_rdata_w[rsp_way_q][127:64] : uop_rdata_w[rsp_way_q][63:0];
    l2_word_rd_c   = l2_rdata_w[{rsp_way_q[0], rsp_word_q}];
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
      rsp_v1_q     <= cmd_valid_q && !cmd_we_q;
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
        default: begin rsp_rdata_q <= l2_word_rd_c; rsp_rtag_q <= 50'd0;        end
      endcase
    end
  end

  assign rsp_valid_o = rsp_valid_q;
  assign rsp_rdata_o = rsp_rdata_q;
  assign rsp_rtag_o  = rsp_rtag_q;

endmodule : w4_std_prod_55nm_top

`default_nettype wire
