// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_l1d_cache_16k.sv (ICsprout55 55nm Hard-SRAM Override)
//
// 100% port- and cycle-equivalent 55 nm hard-SRAM binding for 16 KiB 2-Way
// Set-Associative PIPT L1D Cache (256 sets x 2 ways x 32 B):
//   * Data Array (512 x 256b = 16 KiB): 4 x `ics55_ecos_sram_512x64_m4`
//     (4 parallel 64-bit word banks indexed by `{way, set[7:0]}`, full 256-bit
//      read/write in 1 cycle + byte-masked `WEB` for write-through updates!)
//   * Tag Array (256 x 2 x 23b): 1 x `ics55_ecos_sram_512x64_m4`
//     (2 x 23b tags packed per 64-bit row `{9'd0, tag1, 9'd0, tag0}`, bit-masked
//      via `WEB` per way -> 5 total `ics55_ecos_sram_512x64_m4` ECOS macros!)
//   * MBIST Collar: `mbist_sel_i` 0..3 = data banks 0..3, 4 = tag bank
//     (mapped to core `mbist_sel_i` 9..13 -> 63/63 core ECOS macros!).
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef MCU_L1D_CACHE_16K_SV_
`define MCU_L1D_CACHE_16K_SV_

`default_nettype none

module mcu_l1d_cache_16k #(
    parameter bit L1D_CACHE_EN = 1'b1
) (
    input  logic         clk_i,
    input  logic         rst_i,
    input  logic         flush_i,

    // Slave Side (facing `mcu_lsu_1p5`)
    input  logic         s_arvalid_i,
    output logic         s_arready_o,
    input  logic [63:0]  s_araddr_i,
    input  logic         s_ar_cacheable_i,
    output logic         s_rvalid_o,
    input  logic         s_rready_i,
    output logic [63:0]  s_rdata_o,
    output logic [1:0]   s_rresp_o,
    output logic         s_rlast_o,
    output logic         s_fill256_valid_o,
    output logic [255:0] s_fill256_data_o,

    input  logic         s_awvalid_i,
    output logic         s_awready_o,
    input  logic [63:0]  s_awaddr_i,
    input  logic         s_wvalid_i,
    output logic         s_wready_o,
    input  logic [63:0]  s_wdata_i,
    input  logic [7:0]   s_wstrb_i,
    input  logic         s_wlast_i,
    output logic         s_bvalid_o,
    input  logic         s_bready_i,
    output logic [1:0]   s_bresp_o,

    // Master Side (facing external AXI4 D-Side bus)
    output logic         m_arvalid_o,
    input  logic         m_arready_i,
    output logic [63:0]  m_araddr_o,
    output logic [7:0]   m_arlen_o,
    input  logic         m_rvalid_i,
    output logic         m_rready_o,
    input  logic [63:0]  m_rdata_i,
    input  logic [1:0]   m_rresp_i,
    input  logic         m_rlast_i,
    input  logic         m_fill256_valid_i,
    input  logic [255:0] m_fill256_data_i,

    output logic         m_awvalid_o,
    input  logic         m_awready_i,
    output logic [63:0]  m_awaddr_o,
    output logic         m_wvalid_o,
    input  logic         m_wready_i,
    output logic [63:0]  m_wdata_o,
    output logic [7:0]   m_wstrb_o,
    output logic         m_wlast_o,
    input  logic         m_bvalid_i,
    output logic         m_bready_o,
    input  logic [1:0]   m_bresp_i,

    // v5.6 External Write-DMA Snoop-Invalidate (valid/ready, hold until ready)
    input  logic         snoop_inv_valid_i = 1'b0,
    input  logic [63:0]  snoop_inv_pa_i    = 64'd0,
    output logic         snoop_inv_ready_o,

    // 64-Bit Hardware PMUs
    output logic [63:0]  l1d_pmu_hits_o,
    output logic [63:0]  l1d_pmu_misses_o,

    // 55nm ECOS Hard-SRAM MBIST Collar (0..3 = data banks 0..3, 4 = tag bank)
    input  logic         mbist_en_i   = 1'b0,
    input  logic         mbist_we_i   = 1'b0,
    input  logic [2:0]   mbist_sel_i  = 3'd0,
    input  logic [8:0]   mbist_addr_i = 9'd0,
    input  logic [63:0]  mbist_din_i  = 64'd0,
    output logic [63:0]  mbist_dout_o
);

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic is_l1d_pa_cacheable(input logic [63:0] a);
    return (a[63:36] == 28'd0) &&
           (a[35:29] != 7'd0) &&
           !(a[35:14] == 22'h020000);
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  generate
    if (!L1D_CACHE_EN) begin : g_l1d_bypass
      /* verilator lint_off UNUSEDSIGNAL */
      wire unused_l1d_byp_w = &{1'b0, clk_i, rst_i, flush_i, s_ar_cacheable_i,
                                mbist_en_i, mbist_we_i, mbist_sel_i, mbist_addr_i, mbist_din_i,
                                snoop_inv_valid_i, snoop_inv_pa_i};
      /* verilator lint_on UNUSEDSIGNAL */

      assign snoop_inv_ready_o = 1'b1;

      assign m_arvalid_o       = s_arvalid_i;
      assign s_arready_o       = m_arready_i;
      assign m_araddr_o        = s_araddr_i;
      assign m_arlen_o         = 8'd0;
      assign s_rvalid_o        = m_rvalid_i;
      assign m_rready_o        = s_rready_i;
      assign s_rdata_o         = m_rdata_i;
      assign s_rresp_o         = m_rresp_i;
      assign s_rlast_o         = m_rlast_i;
      assign s_fill256_valid_o = m_fill256_valid_i;
      assign s_fill256_data_o  = m_fill256_data_i;

      assign m_awvalid_o       = s_awvalid_i;
      assign s_awready_o       = m_awready_i;
      assign m_awaddr_o        = s_awaddr_i;
      assign m_wvalid_o        = s_wvalid_i;
      assign s_wready_o        = m_wready_i;
      assign m_wdata_o         = s_wdata_i;
      assign m_wstrb_o         = s_wstrb_i;
      assign m_wlast_o         = s_wlast_i;
      assign s_bvalid_o        = m_bvalid_i;
      assign m_bready_o        = s_bready_i;
      assign s_bresp_o         = m_bresp_i;

      assign l1d_pmu_hits_o    = 64'd0;
      assign l1d_pmu_misses_o  = 64'd0;
      assign mbist_dout_o      = 64'd0;
    end else begin : g_l1d_active
      // =====================================================================
      // 1. 5 x `ics55_ecos_sram_512x64_m4` Hard-SRAM Macros + MBIST Collar
      // =====================================================================
      logic [63:0] dat_q_w     [0:3];
      logic [63:0] dat_mbist_w [0:3];
      logic [63:0] tag_q_w;
      logic [63:0] tag_mbist_w;
      logic [2:0]  mbist_sel_q;

      logic [255:0] valid_w0_q;
      logic [255:0] valid_w1_q;
      logic [255:0] lru_q;

      typedef enum logic [3:0] {
        ST_IDLE     = 4'd0,
        ST_TAG_CHK  = 4'd1,
        ST_HIT_RD2  = 4'd2,
        ST_HIT_HOLD = 4'd3,
        ST_MISS_AR  = 4'd4,
        ST_MISS_R   = 4'd5,
        ST_FILL_WR  = 4'd6,
        ST_MISS_ERR = 4'd7,
        ST_BYP_AR   = 4'd8,
        ST_BYP_R    = 4'd9,
        ST_WR_UPD   = 4'd10,
        ST_SNP_CHK  = 4'd12
      } l1d_st_e;

      l1d_st_e      st_q;
      logic [63:0]  rd_addr_q;
      logic         rd_flushed_q;
      logic         rd_spec_way_q;
      logic         rd_victim_way_q;
      logic         miss_burst4_q;
      logic [1:0]   miss_word_q;
      logic [3:0]   miss_got_mask_q;
      logic         miss_err_q;
      logic [1:0]   miss_rresp_q;
      logic [255:0] refill_buf_q;

      logic         wr_aw_seen_q;
      logic         wr_w_seen_q;
      logic         wr_b_wait_q;
      logic [63:0]  wr_addr_q;
      logic [63:0]  wr_data_q;
      logic [7:0]   wr_strb_q;

      logic         wr_upd_pend_q;
      logic [32:0]  wr_upd_addr_q; // PA[35:3]
      logic [63:0]  wr_upd_data_q;
      logic [7:0]   wr_upd_strb_q;

      logic [63:0]  pmu_hits_q;
      logic [63:0]  pmu_misses_q;

      // Pipelined Write-Through Channel Handshake (1-to-1 cycle match to FPGA L1D)
      wire wr_can_aw_c   = !wr_aw_seen_q && !wr_b_wait_q;
      wire wr_can_w_c    = !wr_w_seen_q  && !wr_b_wait_q;
      wire wr_b_ok_c     = !wr_upd_pend_q || (st_q == ST_WR_UPD) || flush_i;
      wire wr_aw_fire_c  = s_awvalid_i && wr_can_aw_c && m_awready_i;
      wire wr_w_fire_c   = s_wvalid_i  && wr_can_w_c  && m_wready_i;
      wire wr_b_fire_c   = wr_b_wait_q && m_bvalid_i  && s_bready_i && wr_b_ok_c;
      wire [7:0] wr_set_c = wr_addr_q[12:5];
      wire wr_set_any_v_c = valid_w0_q[wr_set_c] || valid_w1_q[wr_set_c];
      // v5.6 External Write-DMA Snoop-Invalidate (valid/ready handshake)
      logic [30:0]  snp_line_q;
      wire          snp_cache_c      = is_l1d_pa_cacheable(snoop_inv_pa_i);
      wire          snp_req_c        = snoop_inv_valid_i && snp_cache_c;
      wire          snp_rd_match_c   = snoop_inv_valid_i && (snoop_inv_pa_i[35:5] == rd_addr_q[35:5]);
      wire          snp_fill_haz_c   = snp_rd_match_c;
      wire          snp_chk_match_c  = snoop_inv_valid_i && (snoop_inv_pa_i[35:5] == snp_line_q);
      wire          snp_wr_upd_hit_c = snoop_inv_valid_i && (snoop_inv_pa_i[35:5] == wr_upd_addr_q[32:2]);
      wire          snp_wr_b_hit_c   = snoop_inv_valid_i && (snoop_inv_pa_i[35:5] == wr_addr_q[35:5]);
      wire [7:0]    snp_set_c        = snp_line_q[7:0];
      wire [22:0]   snp_tag_c        = snp_line_q[30:8];

      wire wr_b_new_upd_c = wr_b_fire_c && (m_bresp_i == 2'b00) &&
                            is_l1d_pa_cacheable(wr_addr_q) && !flush_i &&
                            wr_set_any_v_c && !snp_wr_b_hit_c;
      wire fill_wr_haz_c  = wr_b_fire_c && (m_bresp_i == 2'b00) &&
                            (rd_addr_q[35:5] == wr_addr_q[35:5]);

      assign m_awvalid_o = s_awvalid_i && wr_can_aw_c;
      assign s_awready_o = wr_can_aw_c && m_awready_i;
      assign m_awaddr_o  = s_awaddr_i;

      assign m_wvalid_o  = s_wvalid_i && wr_can_w_c;
      assign s_wready_o  = wr_can_w_c && m_wready_i;
      assign m_wdata_o   = s_wdata_i;
      assign m_wstrb_o   = s_wstrb_i;
      assign m_wlast_o   = s_wlast_i;

      assign s_bvalid_o  = wr_b_wait_q && m_bvalid_i && wr_b_ok_c;
      assign m_bready_o  = wr_b_wait_q && s_bready_i && wr_b_ok_c;
      assign s_bresp_o   = m_bresp_i;

      assign snoop_inv_ready_o = ((st_q == ST_SNP_CHK) && snp_chk_match_c) ||
                                 (snoop_inv_valid_i && !snp_cache_c);

      wire        wr_in_flight_c  = wr_aw_seen_q || wr_b_wait_q || wr_aw_fire_c;
      wire [30:0] wr_live_line_c  = wr_aw_fire_c ? s_awaddr_i[35:5] : wr_addr_q[35:5];
      wire        ar_wr_haz_c     = wr_in_flight_c && (s_araddr_i[35:5] == wr_live_line_c);

      wire [7:0]  ar_set_c        = s_araddr_i[12:5];
      wire        ar_mru_way_c    = ~lru_q[ar_set_c];
      wire        ar_cache_go_c   = s_ar_cacheable_i && is_l1d_pa_cacheable(s_araddr_i) && !flush_i;

      wire [7:0]  rd_set_c        = rd_addr_q[12:5];
      wire [22:0] rd_tag_c        = rd_addr_q[35:13];
      wire [1:0]  rd_off_c        = rd_addr_q[4:3];

      wire [22:0] tag_w0_c        = tag_q_w[22:0];
      wire [22:0] tag_w1_c        = tag_q_w[54:32];
      wire        rd_hit_w0_c     = !flush_i && !rd_flushed_q && valid_w0_q[rd_set_c] && (tag_w0_c == rd_tag_c);
      wire        rd_hit_w1_c     = !flush_i && !rd_flushed_q && valid_w1_q[rd_set_c] && (tag_w1_c == rd_tag_c);
      wire        rd_hit_any_c    = rd_hit_w0_c || rd_hit_w1_c;
      wire        rd_hit_way_c    = rd_hit_w1_c ? 1'b1 : 1'b0;
      wire        rd_hit_fast_c   = rd_hit_any_c && (rd_hit_way_c == rd_spec_way_q);

      wire [7:0]  wu_set_c        = wr_upd_addr_q[9:2];
      wire [22:0] wu_tag_c        = wr_upd_addr_q[32:10];
      wire [1:0]  wu_off_c        = wr_upd_addr_q[1:0];
      wire        wu_hit_w0_c     = !flush_i && valid_w0_q[wu_set_c] && (tag_w0_c == wu_tag_c);
      wire        wu_hit_w1_c     = !flush_i && valid_w1_q[wu_set_c] && (tag_w1_c == wu_tag_c);
      wire        wu_hit_any_c    = wu_hit_w0_c || wu_hit_w1_c;
      wire        wu_hit_way_c    = wu_hit_w1_c ? 1'b1 : 1'b0;
      wire        snp_hit_w0_c    = valid_w0_q[snp_set_c] && (tag_w0_c == snp_tag_c);
      wire        snp_hit_w1_c    = valid_w1_q[snp_set_c] && (tag_w1_c == snp_tag_c);

      wire [255:0] sram_line256_c = {dat_q_w[3], dat_q_w[2], dat_q_w[1], dat_q_w[0]};

      function automatic logic [1:0] next_miss_word(input logic [2:0] got_m);
        if (!got_m[0])      return 2'd0;
        else if (!got_m[1]) return 2'd1;
        else if (!got_m[2]) return 2'd2;
        else                return 2'd3;
      endfunction

      logic        tag_re_c, tag_we_c;
      logic [8:0]  tag_addr_c;
      logic [63:0] tag_wdata_c, tag_wbit_c;

      logic [3:0]  dat_re_c, dat_we_c;
      logic [8:0]  dat_addr_c;
      logic [63:0] dat_wdata_c [0:3];
      logic [63:0] dat_wbit_c;

      wire [63:0] wu_wbit64_c = {
        {8{wr_upd_strb_q[7]}}, {8{wr_upd_strb_q[6]}}, {8{wr_upd_strb_q[5]}}, {8{wr_upd_strb_q[4]}},
        {8{wr_upd_strb_q[3]}}, {8{wr_upd_strb_q[2]}}, {8{wr_upd_strb_q[1]}}, {8{wr_upd_strb_q[0]}}
      };

      always_comb begin : comb_sram_ctrl
        tag_re_c       = 1'b0;
        tag_we_c       = 1'b0;
        tag_addr_c     = 9'd0;
        tag_wdata_c    = 64'd0;
        tag_wbit_c     = 64'd0;

        dat_re_c       = 4'd0;
        dat_we_c       = 4'd0;
        dat_addr_c     = 9'd0;
        dat_wdata_c[0] = 64'd0;
        dat_wdata_c[1] = 64'd0;
        dat_wdata_c[2] = 64'd0;
        dat_wdata_c[3] = 64'd0;
        dat_wbit_c     = 64'd0;

        if (st_q == ST_IDLE) begin
          if (snp_req_c) begin
            tag_re_c   = 1'b1;
            tag_addr_c = {1'b0, snoop_inv_pa_i[12:5]};
          end else if (wr_upd_pend_q && !flush_i) begin
            tag_re_c   = 1'b1;
            tag_addr_c = {1'b0, wu_set_c};
          end else if (s_arvalid_i && !ar_wr_haz_c && ar_cache_go_c) begin
            tag_re_c   = 1'b1;
            tag_addr_c = {1'b0, ar_set_c};
            dat_re_c   = 4'b1111;
            dat_addr_c = {ar_mru_way_c, ar_set_c};
          end
        end else if (st_q == ST_WR_UPD) begin
          if (wu_hit_any_c) begin
            dat_we_c[wu_off_c] = 1'b1;
            dat_addr_c         = {wu_hit_way_c, wu_set_c};
            dat_wdata_c[0]     = wr_upd_data_q;
            dat_wdata_c[1]     = wr_upd_data_q;
            dat_wdata_c[2]     = wr_upd_data_q;
            dat_wdata_c[3]     = wr_upd_data_q;
            dat_wbit_c         = wu_wbit64_c;
          end
        end else if (st_q == ST_TAG_CHK) begin
          if (rd_hit_any_c && !rd_hit_fast_c) begin
            dat_re_c   = 4'b1111;
            dat_addr_c = {rd_hit_way_c, rd_set_c};
          end
        end else if (st_q == ST_FILL_WR) begin
          if (!flush_i && !rd_flushed_q && !miss_err_q && !fill_wr_haz_c && !snp_fill_haz_c) begin
            tag_we_c       = 1'b1;
            tag_addr_c     = {1'b0, rd_set_c};
            tag_wdata_c    = {9'd0, rd_tag_c, 9'd0, rd_tag_c};
            tag_wbit_c     = rd_victim_way_q ? 64'h007F_FFFF_0000_0000 : 64'h0000_0000_007F_FFFF;
            dat_we_c       = 4'b1111;
            dat_addr_c     = {rd_victim_way_q, rd_set_c};
            dat_wdata_c[0] = refill_buf_q[63:0];
            dat_wdata_c[1] = refill_buf_q[127:64];
            dat_wdata_c[2] = refill_buf_q[191:128];
            dat_wdata_c[3] = refill_buf_q[255:192];
            dat_wbit_c     = 64'hFFFF_FFFF_FFFF_FFFF;
          end
        end
      end

      genvar gb;
      for (gb = 0; gb < 4; gb = gb + 1) begin : g_l1d_dat
        ics55_sram_1rw_512x64_hold u_dat_sram (
            .clk_i        (clk_i),
            .rst_i        (rst_i),
            .we_i         (dat_we_c[gb]),
            .wbit_en_i    (dat_wbit_c),
            .waddr_i      (dat_addr_c),
            .wdata_i      (dat_wdata_c[gb]),
            .re_i         (dat_re_c[gb] && !dat_we_c[gb]),
            .raddr_i      (dat_addr_c),
            .rdata_o      (dat_q_w[gb]),
            .mbist_en_i   (mbist_en_i && (mbist_sel_i == gb[2:0])),
            .mbist_we_i   (mbist_we_i),
            .mbist_addr_i (mbist_addr_i),
            .mbist_din_i  (mbist_din_i),
            .mbist_q_o    (dat_mbist_w[gb])
        );
      end

      ics55_sram_1rw_512x64_hold u_tag_sram (
          .clk_i        (clk_i),
          .rst_i        (rst_i),
          .we_i         (tag_we_c),
          .wbit_en_i    (tag_wbit_c),
          .waddr_i      (tag_addr_c),
          .wdata_i      (tag_wdata_c),
          .re_i         (tag_re_c && !tag_we_c),
          .raddr_i      (tag_addr_c),
          .rdata_o      (tag_q_w),
          .mbist_en_i   (mbist_en_i && (mbist_sel_i == 3'd4)),
          .mbist_we_i   (mbist_we_i),
          .mbist_addr_i (mbist_addr_i),
          .mbist_din_i  (mbist_din_i),
          .mbist_q_o    (tag_mbist_w)
      );

      always_ff @(posedge clk_i) begin : ff_l1d_mbist_sel
        if (rst_i) mbist_sel_q <= 3'd0;
        else if (mbist_en_i) mbist_sel_q <= mbist_sel_i;
      end
      assign mbist_dout_o = (mbist_sel_q == 3'd4) ? tag_mbist_w : dat_mbist_w[mbist_sel_q[1:0]];

      /* verilator lint_off UNUSEDSIGNAL */
      wire unused_tag_hi_w = &{1'b0, tag_q_w[63:55], tag_q_w[31:23]};
      /* verilator lint_on UNUSEDSIGNAL */

      assign s_arready_o = (st_q == ST_IDLE) && !snp_req_c && !wr_upd_pend_q && !ar_wr_haz_c;

      assign m_arvalid_o = (st_q == ST_MISS_AR) || (st_q == ST_BYP_AR);
      assign m_araddr_o  = (st_q == ST_BYP_AR)  ? rd_addr_q
                         : miss_burst4_q        ? {rd_addr_q[63:5], 5'b00000}
                                                : {rd_addr_q[63:5], miss_word_q, 3'b000};
      assign m_arlen_o   = ((st_q == ST_MISS_AR) && miss_burst4_q) ? 8'd3 : 8'd0;
      assign m_rready_o  = (st_q == ST_MISS_R) || ((st_q == ST_BYP_R) && s_rready_i);

      always_comb begin : comb_s_r_out
        s_rvalid_o        = 1'b0;
        s_rdata_o         = 64'd0;
        s_rresp_o         = 2'b00;
        s_rlast_o         = 1'b1;
        s_fill256_valid_o = 1'b0;
        s_fill256_data_o  = 256'd0;

        unique case (st_q)
          ST_TAG_CHK: begin
            if (rd_hit_fast_c) begin
              s_rvalid_o        = 1'b1;
              s_rdata_o         = sram_line256_c[{rd_off_c, 6'd0} +: 64];
              s_rresp_o         = 2'b00;
              s_rlast_o         = 1'b1;
              s_fill256_valid_o = !snp_fill_haz_c;
              s_fill256_data_o  = sram_line256_c;
            end
          end
          ST_HIT_RD2: begin
            s_rvalid_o        = 1'b1;
            s_rdata_o         = sram_line256_c[{rd_off_c, 6'd0} +: 64];
            s_rresp_o         = 2'b00;
            s_rlast_o         = 1'b1;
            s_fill256_valid_o = !flush_i && !rd_flushed_q && !snp_fill_haz_c;
            s_fill256_data_o  = sram_line256_c;
          end
          ST_HIT_HOLD: begin
            s_rvalid_o        = 1'b1;
            s_rdata_o         = refill_buf_q[{rd_off_c, 6'd0} +: 64];
            s_rresp_o         = 2'b00;
            s_rlast_o         = 1'b1;
            s_fill256_valid_o = !rd_flushed_q && !snp_fill_haz_c;
            s_fill256_data_o  = refill_buf_q;
          end
          ST_FILL_WR: begin
            s_rvalid_o        = 1'b1;
            s_rdata_o         = refill_buf_q[{rd_off_c, 6'd0} +: 64];
            s_rresp_o         = 2'b00;
            s_rlast_o         = 1'b1;
            s_fill256_valid_o = !flush_i && !rd_flushed_q && !miss_err_q && !fill_wr_haz_c && !snp_fill_haz_c;
            s_fill256_data_o  = refill_buf_q;
          end
          ST_MISS_ERR: begin
            s_rvalid_o        = 1'b1;
            s_rdata_o         = 64'd0;
            s_rresp_o         = miss_rresp_q;
            s_rlast_o         = 1'b1;
            s_fill256_valid_o = 1'b0;
            s_fill256_data_o  = 256'd0;
          end
          ST_BYP_R: begin
            s_rvalid_o        = m_rvalid_i;
            s_rdata_o         = m_rdata_i;
            s_rresp_o         = m_rresp_i;
            s_rlast_o         = m_rlast_i;
            s_fill256_valid_o = 1'b0;
            s_fill256_data_o  = 256'd0;
          end
          default: ;
        endcase
      end

      always_ff @(posedge clk_i) begin : ff_l1d_ctrl
        if (rst_i) begin
          valid_w0_q      <= 256'd0;
          valid_w1_q      <= 256'd0;
          lru_q           <= 256'd0;
          st_q            <= ST_IDLE;
          rd_addr_q       <= 64'd0;
          rd_flushed_q    <= 1'b0;
          snp_line_q      <= 31'd0;
          rd_spec_way_q   <= 1'b0;
          rd_victim_way_q <= 1'b0;
          miss_burst4_q   <= 1'b0;
          miss_word_q     <= 2'd0;
          miss_got_mask_q <= 4'd0;
          miss_err_q      <= 1'b0;
          miss_rresp_q    <= 2'b00;
          refill_buf_q    <= 256'd0;

          wr_aw_seen_q    <= 1'b0;
          wr_w_seen_q     <= 1'b0;
          wr_b_wait_q     <= 1'b0;
          wr_addr_q       <= 64'd0;
          wr_data_q       <= 64'd0;
          wr_strb_q       <= 8'd0;
          wr_upd_pend_q   <= 1'b0;
          wr_upd_addr_q   <= 33'd0;
          wr_upd_data_q   <= 64'd0;
          wr_upd_strb_q   <= 8'd0;

          pmu_hits_q      <= 64'd0;
          pmu_misses_q    <= 64'd0;
        end else begin
          if (flush_i) begin
            valid_w0_q    <= 256'd0;
            valid_w1_q    <= 256'd0;
            wr_upd_pend_q <= 1'b0;
            if (st_q != ST_IDLE) rd_flushed_q <= 1'b1;
          end

          if (wr_aw_fire_c) begin
            wr_aw_seen_q <= 1'b1;
            wr_addr_q    <= {s_awaddr_i[63:3], 3'b000};
          end
          if (wr_w_fire_c) begin
            wr_w_seen_q  <= 1'b1;
            wr_data_q    <= s_wdata_i;
            wr_strb_q    <= s_wstrb_i;
          end
          if ((wr_aw_seen_q || wr_aw_fire_c) && (wr_w_seen_q || wr_w_fire_c) && !wr_b_wait_q) begin
            wr_aw_seen_q <= 1'b0;
            wr_w_seen_q  <= 1'b0;
            wr_b_wait_q  <= 1'b1;
          end
          if (wr_b_fire_c) begin
            wr_b_wait_q <= 1'b0;
            if (wr_b_new_upd_c) begin
              wr_upd_pend_q <= 1'b1;
              wr_upd_addr_q <= wr_addr_q[35:3];
              wr_upd_data_q <= wr_data_q;
              wr_upd_strb_q <= wr_strb_q;
            end
            if ((m_bresp_i == 2'b00) && is_l1d_pa_cacheable(wr_addr_q) && !flush_i) begin
              if ((st_q != ST_IDLE) && (rd_addr_q[35:5] == wr_addr_q[35:5])) begin
                rd_flushed_q <= 1'b1;
              end
            end
          end

          if (snp_rd_match_c && (st_q != ST_IDLE) && (st_q != ST_SNP_CHK) && (st_q != ST_WR_UPD)) begin
            rd_flushed_q <= 1'b1;
          end
          if (!wr_b_new_upd_c && wr_upd_pend_q && snp_wr_upd_hit_c) begin
            wr_upd_pend_q <= 1'b0;
          end

          unique case (st_q)
            ST_IDLE: begin
              if (snp_req_c) begin
                snp_line_q <= snoop_inv_pa_i[35:5];
                st_q       <= ST_SNP_CHK;
              end else if (wr_upd_pend_q) begin
                if (flush_i) begin
                  wr_upd_pend_q <= 1'b0;
                end else begin
                  st_q <= ST_WR_UPD;
                end
              end else if (s_arvalid_i && !ar_wr_haz_c) begin
                // Preserve byte-offset araddr[2:0] on bypass/MMIO reads (NS16550A / HyperPIO / PLIC)
                rd_addr_q       <= ar_cache_go_c ? {s_araddr_i[63:3], 3'b000} : s_araddr_i;
                rd_flushed_q    <= flush_i;
                rd_spec_way_q   <= ar_mru_way_c;
                miss_err_q      <= 1'b0;
                miss_rresp_q    <= 2'b00;
                miss_got_mask_q <= 4'd0;
                if (ar_cache_go_c) begin
                  st_q <= ST_TAG_CHK;
                end else begin
                  st_q <= ST_BYP_AR;
                end
              end
            end

            ST_WR_UPD: begin
              if (!wr_b_new_upd_c) wr_upd_pend_q <= 1'b0;
              st_q <= ST_IDLE;
            end

            ST_SNP_CHK: begin
              if (snp_chk_match_c) begin
                if (snp_hit_w0_c) valid_w0_q[snp_set_c] <= 1'b0;
                if (snp_hit_w1_c) valid_w1_q[snp_set_c] <= 1'b0;
              end
              st_q <= ST_IDLE;
            end

            ST_TAG_CHK: begin
              if (flush_i || rd_flushed_q) begin
                rd_flushed_q <= 1'b1;
                st_q         <= ST_BYP_AR;
              end else if (rd_hit_any_c) begin
                pmu_hits_q      <= pmu_hits_q + 64'd1;
                lru_q[rd_set_c] <= ~rd_hit_way_c;
                if (rd_hit_fast_c) begin
                  if (s_rready_i) begin
                    st_q <= ST_IDLE;
                  end else begin
                    refill_buf_q <= sram_line256_c;
                    st_q         <= ST_HIT_HOLD;
                  end
                end else begin
                  st_q <= ST_HIT_RD2;
                end
              end else begin
                pmu_misses_q    <= pmu_misses_q + 64'd1;
                rd_victim_way_q <= !valid_w0_q[rd_set_c] ? 1'b0
                                 : !valid_w1_q[rd_set_c] ? 1'b1 : lru_q[rd_set_c];
                if (rd_addr_q[35:29] == 7'd1) begin
                  miss_burst4_q <= 1'b1;
                  miss_word_q   <= 2'd0;
                end else begin
                  miss_burst4_q <= 1'b0;
                  miss_word_q   <= rd_off_c;
                end
                miss_got_mask_q <= 4'd0;
                miss_err_q      <= 1'b0;
                miss_rresp_q    <= 2'b00;
                st_q            <= ST_MISS_AR;
              end
            end

            ST_HIT_RD2: begin
              if (s_rready_i) begin
                st_q <= ST_IDLE;
              end else begin
                refill_buf_q <= sram_line256_c;
                st_q         <= ST_HIT_HOLD;
              end
            end

            ST_HIT_HOLD: begin
              if (s_rready_i) st_q <= ST_IDLE;
            end

            ST_MISS_AR: begin
              if (m_arready_i) st_q <= ST_MISS_R;
            end

            ST_MISS_R: begin
              if (m_rvalid_i) begin
                logic       err_now_v;
                logic [1:0] rresp_now_v;
                logic [3:0] got_next_v;
                err_now_v   = miss_err_q || (m_rresp_i != 2'b00);
                rresp_now_v = (m_rresp_i != 2'b00) ? m_rresp_i : miss_rresp_q;
                if (m_rresp_i != 2'b00) begin
                  miss_err_q   <= 1'b1;
                  miss_rresp_q <= m_rresp_i;
                end

                if (m_fill256_valid_i && !err_now_v) begin
                  refill_buf_q    <= m_fill256_data_i;
                  got_next_v       = 4'b1111;
                  miss_got_mask_q <= 4'b1111;
                end else begin
                  refill_buf_q[{miss_word_q, 6'd0} +: 64] <= m_rdata_i;
                  got_next_v       = miss_got_mask_q | (4'b0001 << miss_word_q);
                  miss_got_mask_q <= got_next_v;
                end

                if (m_rlast_i || !miss_burst4_q) begin
                  if (err_now_v) begin
                    miss_err_q   <= 1'b1;
                    miss_rresp_q <= rresp_now_v;
                    st_q         <= ST_MISS_ERR;
                  end else if (got_next_v == 4'b1111) begin
                    st_q         <= ST_FILL_WR;
                  end else begin
                    miss_burst4_q <= 1'b0;
                    miss_word_q   <= next_miss_word(got_next_v[2:0]);
                    st_q          <= ST_MISS_AR;
                  end
                end else begin
                  miss_word_q <= miss_word_q + 2'd1;
                end
              end
            end

            ST_FILL_WR: begin
              if (!flush_i && !rd_flushed_q && !miss_err_q && !fill_wr_haz_c && !snp_fill_haz_c) begin
                if (rd_victim_way_q) valid_w1_q[rd_set_c] <= 1'b1;
                else                 valid_w0_q[rd_set_c] <= 1'b1;
                lru_q[rd_set_c] <= ~rd_victim_way_q;
              end
              if (s_rready_i) st_q <= ST_IDLE;
              else            st_q <= ST_HIT_HOLD;
            end

            ST_MISS_ERR: begin
              if (s_rready_i) st_q <= ST_IDLE;
            end

            ST_BYP_AR: begin
              if (m_arready_i) st_q <= ST_BYP_R;
            end

            ST_BYP_R: begin
              if (m_rvalid_i && s_rready_i) st_q <= ST_IDLE;
            end

            default: st_q <= ST_IDLE;
          endcase
        end
      end

      assign l1d_pmu_hits_o   = pmu_hits_q;
      assign l1d_pmu_misses_o = pmu_misses_q;
    end
  endgenerate

endmodule : mcu_l1d_cache_16k

`default_nettype wire
`endif // MCU_L1D_CACHE_16K_SV_
