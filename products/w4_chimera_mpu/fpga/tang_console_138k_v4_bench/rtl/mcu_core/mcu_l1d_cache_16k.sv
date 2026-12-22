// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_l1d_cache_16k.sv -- 16 KiB 2-Way Set-Associative PIPT L1D Cache
// (256 sets x 2 ways x 32 B, Write-Through Update-on-Hit + Read-Allocate).
//
// Key Features:
//   * Parameter `L1D_CACHE_EN`: When 0, compiles to a 0-cycle wire passthrough
//     for bit-exact W1.5 v5.4 regression parity.
//   * PIPT Geometry: PA[4:0] byte offset, PA[12:5] set (256), PA[35:13] tag
//     (23 bits). 4 x 512x64b data banks + 1 x 512x64b packed 2-way tag bank
//     (1-to-1 cycle equivalent to 55 nm ASIC `5 x ics55_ecos_sram_512x64_m4`).
//   * 1-Cycle Full 256-Bit (32B) `s_fill256_data_o` return on MRU hit straight
//     into `Tile-L0`'s `fill256` port!
//   * Handles BOTH 1-cycle downstream `m_fill256_valid_i` (Main SRAM / L2) AND
//     4-beat `ARLEN=3` / 4x64b refill (XIP Flash / QSPI PSRAM / generic AXI4)!
//   * Cleanly bypasses L1D on Svpbmt NC/IO (`!s_ar_cacheable_i`), MMIO
//     (`PA < 0x2000_0000`), BootROM (`0x8000_0000..0x8000_3FFF`), and PTW
//     reads; NEVER allocates on any bus error or concurrent flush.
//   * v5.6 External Write-DMA Snoop-Invalidate (`snoop_inv_valid_i` +
//     `snoop_inv_pa_i`, valid/ready, valid + PA held until `snoop_inv_ready_o`):
//     2-cycle exact tag-match valid clear (IDLE tag read -> ST_SNP_CHK compare
//     + clear), never touching non-matching lines. Write-Through means a clear
//     NEVER loses dirty data. Any in-flight read/refill of the snooped 32B line
//     (from TAG_CHK to FILL_WR / HIT_HOLD) is squashed exactly like
//     `fill_wr_haz_c`: NO install into L1D and NO `s_fill256_valid_o` into
//     Tile-L0. New reads are held off (`s_arready_o = 0`) while a snoop waits.
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef MCU_L1D_CACHE_16K_SV_
`define MCU_L1D_CACHE_16K_SV_

`default_nettype none

module mcu_l1d_cache_16k #(
    parameter bit          L1D_CACHE_EN = 1'b1,
    parameter int unsigned L1D_SETS     = 256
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

    // MBIST Collar Ports (unused in FPGA behavioral build; active in 55nm ASIC override)
    input  logic         mbist_en_i   = 1'b0,
    input  logic         mbist_we_i   = 1'b0,
    input  logic [2:0]   mbist_sel_i  = 3'd0,
    input  logic [8:0]   mbist_addr_i = 9'd0,
    input  logic [63:0]  mbist_din_i  = 64'd0,
    output logic [63:0]  mbist_dout_o
);

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic is_l1d_pa_cacheable(input logic [63:0] a);
    // Cacheable: PA >= 0x2000_0000, PA[63:36] == 0, excluding 16 KiB BootROM/TB-MMIO 0x8000_0000..0x8000_3FFF
    return (a[63:36] == 28'd0) &&
           (a[35:29] != 7'd0) &&
           !(a[35:14] == 22'h020000);
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  generate
    if (!L1D_CACHE_EN) begin : g_l1d_bypass
      /* verilator lint_off UNUSEDSIGNAL */
      wire unused_l1d_byp_w = &{1'b0, (L1D_SETS == 0), clk_i, rst_i, flush_i, s_ar_cacheable_i,
                                mbist_en_i, mbist_we_i, mbist_sel_i, mbist_addr_i, mbist_din_i,
                                snoop_inv_valid_i, snoop_inv_pa_i};
      /* verilator lint_on UNUSEDSIGNAL */

      // No L1D storage -> every snoop is accepted in the same cycle (0-wait).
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
      /* verilator lint_off UNUSEDSIGNAL */
      wire unused_mbist_fpga_w = &{1'b0, (L1D_SETS == 0), mbist_en_i, mbist_we_i, mbist_sel_i, mbist_addr_i, mbist_din_i};
      /* verilator lint_on UNUSEDSIGNAL */
      assign mbist_dout_o = 64'd0;

      // =====================================================================
      // 1. Storage Arrays (Gowin GW5AST-Friendly BSRAMs, Zero RMW Bit-Masks!)
      //    * Data: 4 banks x 8 byte-wide 512x8b BSRAMs gated by `dat_wstrb_c[by]`
      //    * Tag:  2 separate 256x23b BSRAMs (`tag_w0_mem`, `tag_w1_mem`) with
      //            separate `tag_we_w0_c` / `tag_we_w1_c` (100% cycle-identical
      //            to the 55nm ASIC 5x 512x64 hard-SRAM override!)
      // =====================================================================
`ifdef GOWIN_FPGA_FIT
      // GW5AST-138B FPGA-Fit: 1-way Direct-Mapped 16 KiB PIPT (512 sets x 32 B) with 8-bit valid
      // generation epoch inside ONE 512x30b SDPX9B tag BSRAM (-1 BSRAM, -0 way1 mux/ST_HIT_RD2!)
      (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [29:0] tag_w0_mem [0:511];

      logic [63:0] dat_q_q [0:3];
      logic [29:0] tag_q0_q;

      logic [7:0]  gen_q;
      logic        scrub_req_q;
      logic [8:0]  scrub_idx_q;
      logic        l1d_any_filled_q;
`else
      localparam int unsigned L1D_SET_W     = (L1D_SETS <= 1) ? 1 : $clog2(L1D_SETS);
      localparam int unsigned L1D_TAG_W     = 31 - L1D_SET_W;
      localparam int unsigned L1D_DAT_DEPTH = L1D_SETS * 2;
      localparam int unsigned L1D_DAT_AW    = L1D_SET_W + 1;

      (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [L1D_TAG_W-1:0] tag_w0_mem [0:L1D_SETS-1];
      (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [L1D_TAG_W-1:0] tag_w1_mem [0:L1D_SETS-1];

      logic [63:0]          dat_q_q [0:3];
      logic [L1D_TAG_W-1:0] tag_q0_q, tag_q1_q;

      logic [L1D_SETS-1:0]  valid_w0_q;
      logic [L1D_SETS-1:0]  valid_w1_q;
      logic [L1D_SETS-1:0]  lru_q; // 0 => way 0 is LRU victim (way 1 is MRU); 1 => way 1 is LRU victim
`endif

      // =====================================================================
      // 2. FSM & Write-Through Tracking Registers
      // =====================================================================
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
        ST_SCRUB    = 4'd11,
        ST_SNP_CHK  = 4'd12
      } l1d_st_e;

      l1d_st_e      st_q;
      logic [63:0]  rd_addr_q;
      logic         rd_flushed_q;
`ifndef GOWIN_FPGA_FIT
      logic         rd_spec_way_q;
      logic         rd_victim_way_q;
`endif
      logic         miss_burst4_q;
      logic [1:0]   miss_word_q;
      logic [3:0]   miss_got_mask_q;
      logic         miss_err_q;
      logic [1:0]   miss_rresp_q;
      logic [255:0] refill_buf_q;

      // Decoupled Write-Through Channel + Pending Update-on-Hit Register
      logic         wr_aw_seen_q;
      logic         wr_w_seen_q;
      logic         wr_b_wait_q;
`ifdef GOWIN_FPGA_FIT
      logic [32:0]  wr_addr33_q; // PA[35:3]
      logic         wr_cache_ok_q;
`else
      logic [63:0]  wr_addr_q;
`endif
      logic [63:0]  wr_data_q;
      logic [7:0]   wr_strb_q;

      logic         wr_upd_pend_q;
      logic [32:0]  wr_upd_addr_q; // PA[35:3]
      logic [63:0]  wr_upd_data_q;
      logic [7:0]   wr_upd_strb_q;

`ifdef GOWIN_FPGA_FIT
      localparam int unsigned L1D_PMU_W = 32;
`else
      localparam int unsigned L1D_PMU_W = 64;
`endif
      logic [L1D_PMU_W-1:0] pmu_hits_q;
      logic [L1D_PMU_W-1:0] pmu_misses_q;

      // Pipelined Write-Through Channel Handshake:
      //   Allow write N+1 AW/W to launch downstream immediately while write N
      //   completes its L1D tag/data write-through update in the background!
      //   Gate B-completion on `wr_b_ok_c` so write N's L1D update commits
      //   strictly before write N+1 overwrites `wr_upd_*_q` (0 extra stall
      //   cycles on consecutive stores!).
      wire wr_can_aw_c   = !wr_aw_seen_q && !wr_b_wait_q;
      wire wr_can_w_c    = !wr_w_seen_q  && !wr_b_wait_q;
`ifdef GOWIN_FPGA_FIT
      wire wr_b_ok_c      = (!wr_upd_pend_q || (st_q == ST_WR_UPD) || flush_i) && (st_q != ST_SCRUB);
      wire wr_aw_fire_c   = s_awvalid_i && wr_can_aw_c && m_awready_i;
      wire wr_w_fire_c    = s_wvalid_i  && wr_can_w_c  && m_wready_i;
      wire wr_b_fire_c    = wr_b_wait_q && m_bvalid_i  && s_bready_i && wr_b_ok_c;
      wire wr_set_any_v_c = !scrub_req_q;
`else
      wire wr_b_ok_c     = !wr_upd_pend_q || (st_q == ST_WR_UPD) || flush_i;
      wire wr_aw_fire_c  = s_awvalid_i && wr_can_aw_c && m_awready_i;
      wire wr_w_fire_c   = s_wvalid_i  && wr_can_w_c  && m_wready_i;
      wire wr_b_fire_c   = wr_b_wait_q && m_bvalid_i  && s_bready_i && wr_b_ok_c;
      wire [L1D_SET_W-1:0] wr_set_c = wr_addr_q[5 +: L1D_SET_W];
      wire wr_set_any_v_c = valid_w0_q[wr_set_c] || valid_w1_q[wr_set_c];
`endif
      // =====================================================================
      // v5.6 External Write-DMA Snoop-Invalidate (valid/ready handshake):
      //   * ST_IDLE (highest priority): tag read of snooped set + latch PA[35:5]
      //   * ST_SNP_CHK: exact tag compare -> clear ONLY matching way(s); ready=1
      //   * Any live read/refill of the same 32B line is squashed (no install,
      //     no Tile-L0 fill256) for the whole time the snoop is presented.
      // =====================================================================
      logic [30:0]  snp_line_q;  // PA[35:5] of the snoop being checked
      wire          snp_cache_c    = is_l1d_pa_cacheable(snoop_inv_pa_i);
      wire          snp_req_c      = snoop_inv_valid_i && snp_cache_c;
`ifdef FORMAL_V56_MUT_NO_FILL_SQUASH
      wire          snp_rd_match_c = 1'b0;
`else
      wire          snp_rd_match_c = snoop_inv_valid_i && (snoop_inv_pa_i[35:5] == rd_addr_q[35:5]);
`endif
      wire          snp_fill_haz_c   = snp_rd_match_c;
      wire          snp_chk_match_c  = snoop_inv_valid_i && (snoop_inv_pa_i[35:5] == snp_line_q);
      wire          snp_wr_upd_hit_c = snoop_inv_valid_i && (snoop_inv_pa_i[35:5] == wr_upd_addr_q[32:2]);
`ifdef GOWIN_FPGA_FIT
      wire          snp_wr_b_hit_c   = snoop_inv_valid_i && (snoop_inv_pa_i[35:5] == wr_addr33_q[32:2]);
`else
      wire          snp_wr_b_hit_c   = snoop_inv_valid_i && (snoop_inv_pa_i[35:5] == wr_addr_q[35:5]);
`endif

`ifdef GOWIN_FPGA_FIT
      wire wr_b_new_upd_c = wr_b_fire_c && (m_bresp_i == 2'b00) &&
                            wr_cache_ok_q && !flush_i &&
                            wr_set_any_v_c && !snp_wr_b_hit_c;
      wire fill_wr_haz_c  = wr_b_fire_c && (m_bresp_i == 2'b00) &&
                            (rd_addr_q[35:5] == wr_addr33_q[32:2]);
`else
      wire wr_b_new_upd_c = wr_b_fire_c && (m_bresp_i == 2'b00) &&
                            is_l1d_pa_cacheable(wr_addr_q) && !flush_i &&
                            wr_set_any_v_c && !snp_wr_b_hit_c;
      wire fill_wr_haz_c  = wr_b_fire_c && (m_bresp_i == 2'b00) &&
                            (rd_addr_q[35:5] == wr_addr_q[35:5]);
`endif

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

      // Active write address line-hazard guard against concurrent AR to the same 32B line
      wire        wr_in_flight_c  = wr_aw_seen_q || wr_b_wait_q || wr_aw_fire_c;
`ifdef GOWIN_FPGA_FIT
      wire [30:0] wr_live_line_c  = wr_aw_fire_c ? s_awaddr_i[35:5] : wr_addr33_q[32:2];
`else
      wire [30:0] wr_live_line_c  = wr_aw_fire_c ? s_awaddr_i[35:5] : wr_addr_q[35:5];
`endif
      wire        ar_wr_haz_c     = wr_in_flight_c && (s_araddr_i[35:5] == wr_live_line_c);

      // Decoded lookup/tag fields
`ifdef GOWIN_FPGA_FIT
      wire [8:0]  ar_set_c        = s_araddr_i[13:5];
      wire        ar_cache_go_c   = s_ar_cacheable_i && is_l1d_pa_cacheable(s_araddr_i) && !flush_i;

      wire [8:0]  rd_set_c        = rd_addr_q[13:5];
      wire [21:0] rd_tag_c        = rd_addr_q[35:14];
      wire [1:0]  rd_off_c        = rd_addr_q[4:3];

      wire        tag_w0_v_c      = !scrub_req_q && (tag_q0_q[29:22] == gen_q);
      wire [21:0] tag_w0_c        = tag_q0_q[21:0];
      wire        rd_hit_any_c    = !flush_i && !rd_flushed_q && tag_w0_v_c && (tag_w0_c == rd_tag_c);
      wire        rd_hit_fast_c   = rd_hit_any_c;

      wire [8:0]  wu_set_c        = wr_upd_addr_q[10:2];
      wire [21:0] wu_tag_c        = wr_upd_addr_q[32:11];
      wire [1:0]  wu_off_c        = wr_upd_addr_q[1:0];
      wire        wu_hit_any_c    = !flush_i && tag_w0_v_c && (tag_w0_c == wu_tag_c);

      wire [8:0]  snp_set_c       = snp_line_q[8:0];
      wire [21:0] snp_tag_c       = snp_line_q[30:9];
`ifdef FORMAL_V56_MUT_SNOOP_OFF
      wire        snp_hit_any_c   = 1'b0;
`else
      wire        snp_hit_any_c   = tag_w0_v_c && (tag_w0_c == snp_tag_c);
`endif
`else
      wire [L1D_SET_W-1:0] ar_set_c        = s_araddr_i[5 +: L1D_SET_W];
      wire                 ar_mru_way_c    = ~lru_q[ar_set_c];
      wire                 ar_cache_go_c   = s_ar_cacheable_i && is_l1d_pa_cacheable(s_araddr_i) && !flush_i;

      wire [L1D_SET_W-1:0] rd_set_c        = rd_addr_q[5 +: L1D_SET_W];
      wire [L1D_TAG_W-1:0] rd_tag_c        = rd_addr_q[35 : 5 + L1D_SET_W];
      wire [1:0]           rd_off_c        = rd_addr_q[4:3];

      wire [L1D_TAG_W-1:0] tag_w0_c        = tag_q0_q;
      wire [L1D_TAG_W-1:0] tag_w1_c        = tag_q1_q;
      wire                 rd_hit_w0_c     = !flush_i && !rd_flushed_q && valid_w0_q[rd_set_c] && (tag_w0_c == rd_tag_c);
      wire                 rd_hit_w1_c     = !flush_i && !rd_flushed_q && valid_w1_q[rd_set_c] && (tag_w1_c == rd_tag_c);
      wire                 rd_hit_any_c    = rd_hit_w0_c || rd_hit_w1_c;
      wire                 rd_hit_way_c    = rd_hit_w1_c ? 1'b1 : 1'b0;
      wire                 rd_hit_fast_c   = rd_hit_any_c && (rd_hit_way_c == rd_spec_way_q);

      wire [L1D_SET_W-1:0] wu_set_c        = wr_upd_addr_q[2 +: L1D_SET_W];
      wire [L1D_TAG_W-1:0] wu_tag_c        = wr_upd_addr_q[32 : 2 + L1D_SET_W];
      wire [1:0]           wu_off_c        = wr_upd_addr_q[1:0];
      wire                 wu_hit_w0_c     = !flush_i && valid_w0_q[wu_set_c] && (tag_w0_c == wu_tag_c);
      wire                 wu_hit_w1_c     = !flush_i && valid_w1_q[wu_set_c] && (tag_w1_c == wu_tag_c);
      wire                 wu_hit_any_c    = wu_hit_w0_c || wu_hit_w1_c;
      wire                 wu_hit_way_c    = wu_hit_w1_c ? 1'b1 : 1'b0;

      wire [L1D_SET_W-1:0] snp_set_c       = snp_line_q[L1D_SET_W-1:0];
      wire [L1D_TAG_W-1:0] snp_tag_c       = snp_line_q[30 : L1D_SET_W];
`ifdef FORMAL_V56_MUT_SNOOP_OFF
      wire                 snp_hit_w0_c    = 1'b0;
      wire                 snp_hit_w1_c    = 1'b0;
`else
      wire                 snp_hit_w0_c    = valid_w0_q[snp_set_c] && (tag_w0_c == snp_tag_c);
      wire                 snp_hit_w1_c    = valid_w1_q[snp_set_c] && (tag_w1_c == snp_tag_c);
`endif
`endif

      wire [255:0] sram_line256_c = {dat_q_q[3], dat_q_q[2], dat_q_q[1], dat_q_q[0]};

      // Pick next missing word index (0..3) when refilling from a non-fill256 single-beat slave
      function automatic logic [1:0] next_miss_word(input logic [2:0] got_m);
        if (!got_m[0])      return 2'd0;
        else if (!got_m[1]) return 2'd1;
        else if (!got_m[2]) return 2'd2;
        else                return 2'd3;
      endfunction

      // =====================================================================
      // 3. Single-Port (1RW) SRAM Control Decode (Zero Structural Conflicts)
      // =====================================================================
      logic        tag_re_c, tag_we_w0_c;
`ifdef GOWIN_FPGA_FIT
      logic [8:0]  tag_addr_c;
      logic [29:0] tag_wdata_c;
      logic [8:0]  dat_addr_c;
`else
      logic                 tag_we_w1_c;
      logic [L1D_SET_W-1:0] tag_addr_c;
      logic [L1D_TAG_W-1:0] tag_wdata_c;
      logic [L1D_DAT_AW-1:0] dat_addr_c;
`endif

      logic [3:0]  dat_re_c, dat_we_c;
      logic [63:0] dat_wdata_c [0:3];
      logic [7:0]  dat_wstrb_c;

      always_comb begin : comb_sram_ctrl
        tag_re_c       = 1'b0;
        tag_we_w0_c    = 1'b0;
`ifndef GOWIN_FPGA_FIT
        tag_we_w1_c    = 1'b0;
`endif
        tag_addr_c     = '0;
        tag_wdata_c    = '0;

        dat_re_c       = 4'b0000;
        dat_we_c       = 4'b0000;
        dat_addr_c     = '0;
        dat_wdata_c[0] = 64'd0;
        dat_wdata_c[1] = 64'd0;
        dat_wdata_c[2] = 64'd0;
        dat_wdata_c[3] = 64'd0;
        dat_wstrb_c    = 8'h00;

`ifdef GOWIN_FPGA_FIT
        if (st_q == ST_SCRUB) begin
          tag_we_w0_c = 1'b1;
          tag_addr_c  = scrub_idx_q;
          tag_wdata_c = 30'd0;
        end else if (st_q == ST_IDLE) begin
          if (!scrub_req_q) begin
            if (snp_req_c) begin
              tag_re_c   = 1'b1;
              tag_addr_c = snoop_inv_pa_i[13:5];
            end else if (wr_upd_pend_q && !flush_i) begin
              tag_re_c   = 1'b1;
              tag_addr_c = wu_set_c;
            end else if (s_arvalid_i && !ar_wr_haz_c && ar_cache_go_c) begin
              tag_re_c   = 1'b1;
              tag_addr_c = ar_set_c;
              dat_re_c   = 4'b1111;
              dat_addr_c = ar_set_c;
            end
          end
        end else if (st_q == ST_SNP_CHK) begin
          // Exact-match epoch kill: gen=0 is never a live generation
          if (snp_chk_match_c && snp_hit_any_c) begin
            tag_we_w0_c = 1'b1;
            tag_addr_c  = snp_set_c;
            tag_wdata_c = 30'd0;
          end
        end else if (st_q == ST_WR_UPD) begin
          if (wu_hit_any_c) begin
            dat_we_c[wu_off_c] = 1'b1;
            dat_addr_c         = wu_set_c;
            dat_wdata_c[0]     = wr_upd_data_q;
            dat_wdata_c[1]     = wr_upd_data_q;
            dat_wdata_c[2]     = wr_upd_data_q;
            dat_wdata_c[3]     = wr_upd_data_q;
            dat_wstrb_c        = wr_upd_strb_q;
          end
        end else if (st_q == ST_FILL_WR) begin
          if (!flush_i && !rd_flushed_q && !miss_err_q && !fill_wr_haz_c && !snp_fill_haz_c) begin
            tag_we_w0_c    = 1'b1;
            tag_addr_c     = rd_set_c;
            tag_wdata_c    = {gen_q, rd_tag_c};
            dat_we_c       = 4'b1111;
            dat_addr_c     = rd_set_c;
            dat_wdata_c[0] = refill_buf_q[63:0];
            dat_wdata_c[1] = refill_buf_q[127:64];
            dat_wdata_c[2] = refill_buf_q[191:128];
            dat_wdata_c[3] = refill_buf_q[255:192];
            dat_wstrb_c    = 8'hFF;
          end
        end
`else
        if (st_q == ST_IDLE) begin
          if (snp_req_c) begin
            tag_re_c   = 1'b1;
            tag_addr_c = snoop_inv_pa_i[5 +: L1D_SET_W];
          end else if (wr_upd_pend_q && !flush_i) begin
            tag_re_c   = 1'b1;
            tag_addr_c = wu_set_c;
          end else if (s_arvalid_i && !ar_wr_haz_c && ar_cache_go_c) begin
            tag_re_c   = 1'b1;
            tag_addr_c = ar_set_c;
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
            dat_wstrb_c        = wr_upd_strb_q;
          end
        end else if (st_q == ST_TAG_CHK) begin
          if (rd_hit_any_c && !rd_hit_fast_c) begin
            dat_re_c   = 4'b1111;
            dat_addr_c = {rd_hit_way_c, rd_set_c};
          end
        end else if (st_q == ST_FILL_WR) begin
          if (!flush_i && !rd_flushed_q && !miss_err_q && !fill_wr_haz_c && !snp_fill_haz_c) begin
            tag_we_w0_c    = !rd_victim_way_q;
            tag_we_w1_c    =  rd_victim_way_q;
            tag_addr_c     = rd_set_c;
            tag_wdata_c    = rd_tag_c;
            dat_we_c       = 4'b1111;
            dat_addr_c     = {rd_victim_way_q, rd_set_c};
            dat_wdata_c[0] = refill_buf_q[63:0];
            dat_wdata_c[1] = refill_buf_q[127:64];
            dat_wdata_c[2] = refill_buf_q[191:128];
            dat_wdata_c[3] = refill_buf_q[255:192];
            dat_wstrb_c    = 8'hFF;
          end
        end
`endif
      end

      always @(posedge clk_i) begin : ff_tag_w0_bsram
        if (tag_we_w0_c) begin
          tag_w0_mem[tag_addr_c] <= tag_wdata_c;
        end else if (tag_re_c) begin
          tag_q0_q <= tag_w0_mem[tag_addr_c];
        end
      end

`ifndef GOWIN_FPGA_FIT
      always @(posedge clk_i) begin : ff_tag_w1_bsram
        if (tag_we_w1_c) begin
          tag_w1_mem[tag_addr_c] <= tag_wdata_c;
        end else if (tag_re_c) begin
          tag_q1_q <= tag_w1_mem[tag_addr_c];
        end
      end
`endif

      genvar gb, by;
      for (gb = 0; gb < 4; gb = gb + 1) begin : gen_l1d_bank
`ifdef GOWIN_EXT_PLL
        // GW5AST-138B: 8 x 512x32b native single-port SP with hardware 4-byte write mask on AD[3:0]
        // (100% cycle-identical to 1RW behavioral array & w4_tile_l0_data_gw5a.sv; -24 BSRAMs & -1.2k pins!)
        for (by = 0; by < 2; by = by + 1) begin : gen_l1d_sp32
          wire [3:0] wbe4_w = dat_wstrb_c[by*4 +: 4];
          wire       we_w   = dat_we_c[gb] && (|wbe4_w);
          wire       re_w   = !dat_we_c[gb] && dat_re_c[gb];
          SP #(
              .READ_MODE  (1'b0),
              .WRITE_MODE (2'b00),
              .BIT_WIDTH  (32),
              .BLK_SEL    (3'b000),
              .RESET_MODE ("SYNC")
          ) u_l1d_sp (
              .DO     (dat_q_q[gb][by*32 +: 32]),
              .DI     (dat_wdata_c[gb][by*32 +: 32]),
              .BLKSEL (3'b000),
              .AD     ({dat_addr_c, 1'b0, wbe4_w}),
              .WRE    (we_w),
              .CLK    (clk_i),
              .CE     (we_w || re_w),
              .OCE    (1'b1),
              .RESET  (1'b0)
          );
        end
`else
        for (by = 0; by < 8; by = by + 1) begin : gen_l1d_byte
          (* ram_style = "block", syn_ramstyle = "block_ram" *)
`ifdef GOWIN_FPGA_FIT
          logic [7:0] mem_q [0:511];
`else
          logic [7:0] mem_q [0:L1D_DAT_DEPTH-1];
`endif

          always @(posedge clk_i) begin : ff_dat_byte_bsram
            if (dat_we_c[gb]) begin
              if (dat_wstrb_c[by]) begin
                mem_q[dat_addr_c] <= dat_wdata_c[gb][by*8 +: 8];
              end
            end else if (dat_re_c[gb]) begin
              dat_q_q[gb][by*8 +: 8] <= mem_q[dat_addr_c];
            end
          end
        end
`endif
      end

      // =====================================================================
      // 4. Slave & Master AXI4 Read Channel Drive
      // =====================================================================
`ifdef GOWIN_FPGA_FIT
      assign s_arready_o = (st_q == ST_IDLE) && !scrub_req_q && !snp_req_c && !wr_upd_pend_q && !ar_wr_haz_c;
`else
      assign s_arready_o = (st_q == ST_IDLE) && !snp_req_c && !wr_upd_pend_q && !ar_wr_haz_c;
`endif

      assign m_arvalid_o = (st_q == ST_MISS_AR) || (st_q == ST_BYP_AR);
      assign m_araddr_o  = (st_q == ST_BYP_AR)  ? rd_addr_q
                         : miss_burst4_q        ? {rd_addr_q[63:5], 5'b00000}
                                                : {rd_addr_q[63:5], miss_word_q, 3'b000};
      assign m_arlen_o   = ((st_q == ST_MISS_AR) && miss_burst4_q) ? 8'd3 : 8'd0;
      assign m_rready_o  = (st_q == ST_MISS_R) || ((st_q == ST_BYP_R) && s_rready_i);

`ifdef GOWIN_FPGA_FIT
      wire [255:0] r_line256_c = (st_q == ST_TAG_CHK) ? sram_line256_c : refill_buf_q;
      wire [63:0]  r_word64_c  = r_line256_c[{rd_off_c, 6'd0} +: 64];

      always_comb begin : comb_s_r_out
        s_rvalid_o        = 1'b0;
        s_rdata_o         = r_word64_c;
        s_rresp_o         = 2'b00;
        s_rlast_o         = 1'b1;
        s_fill256_valid_o = 1'b0;
        s_fill256_data_o  = r_line256_c;

        unique case (st_q)
          ST_TAG_CHK: begin
            if (rd_hit_fast_c) begin
              s_rvalid_o        = 1'b1;
              s_fill256_valid_o = !snp_fill_haz_c;
            end
          end
          ST_HIT_HOLD: begin
            s_rvalid_o        = 1'b1;
            s_fill256_valid_o = !rd_flushed_q && !snp_fill_haz_c;
          end
          ST_FILL_WR: begin
            s_rvalid_o        = 1'b1;
            s_fill256_valid_o = !flush_i && !rd_flushed_q && !miss_err_q && !fill_wr_haz_c && !snp_fill_haz_c;
          end
          ST_MISS_ERR: begin
            s_rvalid_o        = 1'b1;
            s_rdata_o         = 64'd0;
            s_rresp_o         = miss_rresp_q;
          end
          ST_BYP_R: begin
            s_rvalid_o        = m_rvalid_i;
            s_rdata_o         = m_rdata_i;
            s_rresp_o         = m_rresp_i;
            s_rlast_o         = m_rlast_i;
          end
          default: ;
        endcase
      end
`else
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
`endif

      // =====================================================================
      // 5. Sequential Control, Valid/LRU Vectors, Write Tracking & PMUs
      // =====================================================================
`ifdef GOWIN_FPGA_FIT
      // Resetless wide payload FFs (zero reset fanout + flat CE muxes!)
      always_ff @(posedge clk_i) begin : ff_l1d_data_fit
        if (wr_aw_fire_c) begin
          wr_addr33_q   <= s_awaddr_i[35:3];
          wr_cache_ok_q <= is_l1d_pa_cacheable(s_awaddr_i);
        end
        if (wr_w_fire_c) begin
          wr_data_q <= s_wdata_i;
          wr_strb_q <= s_wstrb_i;
        end
        if (wr_b_new_upd_c) begin
          wr_upd_addr_q <= wr_addr33_q;
          wr_upd_data_q <= wr_data_q;
          wr_upd_strb_q <= wr_strb_q;
        end
        if ((st_q == ST_IDLE) && !scrub_req_q && !snp_req_c && !wr_upd_pend_q && s_arvalid_i && !ar_wr_haz_c) begin
          // Preserve byte-offset araddr[2:0] on bypass/MMIO reads (NS16550A / HyperPIO / PLIC)
          rd_addr_q <= ar_cache_go_c ? {s_araddr_i[63:3], 3'b000} : s_araddr_i;
        end
        if ((st_q == ST_TAG_CHK) && !(flush_i || rd_flushed_q) && rd_hit_any_c && !s_rready_i) begin
          refill_buf_q <= sram_line256_c;
        end else if ((st_q == ST_MISS_R) && m_rvalid_i) begin
          if (m_fill256_valid_i && !(miss_err_q || (m_rresp_i != 2'b00))) begin
            refill_buf_q <= m_fill256_data_i;
          end else begin
            refill_buf_q[{miss_word_q, 6'd0} +: 64] <= m_rdata_i;
          end
        end
      end
`endif

      always_ff @(posedge clk_i) begin : ff_l1d_ctrl
        if (rst_i) begin
`ifdef GOWIN_FPGA_FIT
          gen_q           <= 8'd1;
          scrub_req_q     <= 1'b1;
          scrub_idx_q     <= 9'd0;
          l1d_any_filled_q <= 1'b0;
          st_q            <= ST_SCRUB;
`else
          valid_w0_q      <= '0;
          valid_w1_q      <= '0;
          lru_q           <= '0;
          st_q            <= ST_IDLE;
          rd_addr_q       <= 64'd0;
          rd_spec_way_q   <= 1'b0;
          rd_victim_way_q <= 1'b0;
          refill_buf_q    <= 256'd0;
          wr_addr_q       <= 64'd0;
          wr_data_q       <= 64'd0;
          wr_strb_q       <= 8'd0;
          wr_upd_addr_q   <= 33'd0;
          wr_upd_data_q   <= 64'd0;
          wr_upd_strb_q   <= 8'd0;
`endif
          rd_flushed_q    <= 1'b0;
          snp_line_q      <= 31'd0;
          miss_burst4_q   <= 1'b0;
          miss_word_q     <= 2'd0;
          miss_got_mask_q <= 4'd0;
          miss_err_q      <= 1'b0;
          miss_rresp_q    <= 2'b00;

          wr_aw_seen_q    <= 1'b0;
          wr_w_seen_q     <= 1'b0;
          wr_b_wait_q     <= 1'b0;
          wr_upd_pend_q   <= 1'b0;

          pmu_hits_q      <= '0;
          pmu_misses_q    <= '0;
        end else begin
          // Synchronous 1-cycle flush invalidates all ways & blocks stale refills
          if (flush_i) begin
`ifdef GOWIN_FPGA_FIT
            wr_upd_pend_q <= 1'b0;
            if ((st_q != ST_IDLE) && (st_q != ST_SCRUB)) rd_flushed_q <= 1'b1;
            if (!scrub_req_q && l1d_any_filled_q) begin
              l1d_any_filled_q <= 1'b0;
              if (gen_q != 8'hFF) begin
                gen_q <= gen_q + 8'd1;
              end else begin
                gen_q       <= 8'd1;
                scrub_req_q <= 1'b1;
                scrub_idx_q <= 9'd0;
              end
            end
`else
            valid_w0_q    <= '0;
            valid_w1_q    <= '0;
            wr_upd_pend_q <= 1'b0;
            if (st_q != ST_IDLE) rd_flushed_q <= 1'b1;
`endif
          end

          // Decoupled Write-Through Channel Tracking
          if (wr_aw_fire_c) begin
            wr_aw_seen_q <= 1'b1;
`ifndef GOWIN_FPGA_FIT
            wr_addr_q    <= {s_awaddr_i[63:3], 3'b000};
`endif
          end
          if (wr_w_fire_c) begin
            wr_w_seen_q  <= 1'b1;
`ifndef GOWIN_FPGA_FIT
            wr_data_q    <= s_wdata_i;
            wr_strb_q    <= s_wstrb_i;
`endif
          end
          if ((wr_aw_seen_q || wr_aw_fire_c) && (wr_w_seen_q || wr_w_fire_c) && !wr_b_wait_q) begin
            wr_aw_seen_q <= 1'b0;
            wr_w_seen_q  <= 1'b0;
            wr_b_wait_q  <= 1'b1;
          end
          if (wr_b_fire_c) begin
            wr_b_wait_q <= 1'b0;
`ifdef GOWIN_FPGA_FIT
            if (wr_b_new_upd_c) begin
              wr_upd_pend_q <= 1'b1;
            end
            if ((m_bresp_i == 2'b00) && wr_cache_ok_q && !flush_i) begin
              if ((st_q != ST_IDLE) && (rd_addr_q[35:5] == wr_addr33_q[32:2])) begin
                rd_flushed_q <= 1'b1;
              end
            end
`else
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
`endif
          end

          // Primary Read / Refill / Write-Update FSM
          // v5.6: a snoop presented while a read/refill of the SAME 32B line is
          // live poisons it (no L1D install, no Tile-L0 fill256 forward), and
          // drops any pending pre-snoop CPU write-update to that 32B line
          // (without clobbering a new write-update `wr_b_new_upd_c` latching on
          // this cycle while an older `ST_WR_UPD` drains!).
          if (snp_rd_match_c && (st_q != ST_IDLE) && (st_q != ST_SNP_CHK) &&
              (st_q != ST_WR_UPD) && (st_q != ST_SCRUB)) begin
            rd_flushed_q <= 1'b1;
          end
          if (!wr_b_new_upd_c && wr_upd_pend_q && snp_wr_upd_hit_c) begin
            wr_upd_pend_q <= 1'b0;
          end

          unique case (st_q)
`ifdef GOWIN_FPGA_FIT
            ST_SCRUB: begin
              if (scrub_idx_q == 9'h1FF) begin
                scrub_req_q <= 1'b0;
                scrub_idx_q <= 9'd0;
                st_q        <= ST_IDLE;
              end else begin
                scrub_idx_q <= scrub_idx_q + 9'd1;
              end
            end
`endif
            ST_IDLE: begin
`ifdef GOWIN_FPGA_FIT
              if (scrub_req_q) begin
                st_q <= ST_SCRUB;
              end else
`endif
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
`ifndef GOWIN_FPGA_FIT
                // Preserve byte-offset araddr[2:0] on bypass/MMIO reads (NS16550A / HyperPIO / PLIC)
                rd_addr_q       <= ar_cache_go_c ? {s_araddr_i[63:3], 3'b000} : s_araddr_i;
                rd_spec_way_q   <= ar_mru_way_c;
`endif
                rd_flushed_q    <= flush_i;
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
`ifndef GOWIN_FPGA_FIT
              if (snp_chk_match_c) begin
                if (snp_hit_w0_c) valid_w0_q[snp_set_c] <= 1'b0;
                if (snp_hit_w1_c) valid_w1_q[snp_set_c] <= 1'b0;
              end
`endif
              st_q <= ST_IDLE;
            end

            ST_TAG_CHK: begin
              if (flush_i || rd_flushed_q) begin
                rd_flushed_q <= 1'b1;
                st_q         <= ST_BYP_AR;
              end else if (rd_hit_any_c) begin
                pmu_hits_q    <= pmu_hits_q + L1D_PMU_W'(1);
`ifdef GOWIN_FPGA_FIT
                if (s_rready_i) st_q <= ST_IDLE;
                else            st_q <= ST_HIT_HOLD;
`else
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
`endif
              end else begin
                pmu_misses_q    <= pmu_misses_q + L1D_PMU_W'(1);
`ifndef GOWIN_FPGA_FIT
                rd_victim_way_q <= !valid_w0_q[rd_set_c] ? 1'b0
                                 : !valid_w1_q[rd_set_c] ? 1'b1 : lru_q[rd_set_c];
`endif
                // XIP Flash / QSPI PSRAM (0x2000_0000..0x3FFF_FFFF): 4-beat ARLEN=3 burst;
                // Main SRAM / L2 (0x4000_0000+): 1-beat ARLEN=0 probe (1-cycle fill256 fast path!)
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

`ifndef GOWIN_FPGA_FIT
            ST_HIT_RD2: begin
              if (s_rready_i) begin
                st_q <= ST_IDLE;
              end else begin
                refill_buf_q <= sram_line256_c;
                st_q         <= ST_HIT_HOLD;
              end
            end
`endif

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
`ifndef GOWIN_FPGA_FIT
                  refill_buf_q    <= m_fill256_data_i;
`endif
                  got_next_v       = 4'b1111;
                  miss_got_mask_q <= 4'b1111;
                end else begin
`ifndef GOWIN_FPGA_FIT
                  refill_buf_q[{miss_word_q, 6'd0} +: 64] <= m_rdata_i;
`endif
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
                    // Downstream returned 1 beat with fill256=0 -> gather remaining words cleanly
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
`ifdef GOWIN_FPGA_FIT
                l1d_any_filled_q <= 1'b1;
`else
                if (rd_victim_way_q) valid_w1_q[rd_set_c] <= 1'b1;
                else                 valid_w0_q[rd_set_c] <= 1'b1;
                lru_q[rd_set_c] <= ~rd_victim_way_q;
`endif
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

      assign l1d_pmu_hits_o   = 64'(pmu_hits_q);
      assign l1d_pmu_misses_o = 64'(pmu_misses_q);

`ifdef FORMAL_V56_SNOOP
`ifndef GOWIN_FPGA_FIT
      // ---------------------------------------------------------------------
      // v5.6 formal (a): exact snoop invalidate (verify/formal_v56_snoop/)
      //   A0: ST_SNP_CHK compares against the CURRENT tag SRAM content of the
      //       latched snoop set (both ways).
      //   A1: the cycle after ST_SNP_CHK, valid vectors equal their previous
      //       value with ONLY the matching way(s) of the snooped set cleared
      //       (non-matching lines are never dropped).
      //   A2: the snooped line is no longer resident in either way.
      // ---------------------------------------------------------------------
      logic f_past_q;
      initial f_past_q = 1'b0;
      always @(posedge clk_i) f_past_q <= 1'b1;

      always @(*) begin
        if (f_past_q && !rst_i && (st_q == ST_SNP_CHK)) begin
          a0_tag_w0: assert (tag_q0_q == tag_w0_mem[snp_set_c]);
          a0_tag_w1: assert (tag_q1_q == tag_w1_mem[snp_set_c]);
        end
      end

      always @(posedge clk_i) begin
        if (f_past_q && !rst_i && !$past(rst_i) && ($past(st_q) == ST_SNP_CHK) &&
            $past(snp_chk_match_c) && !$past(flush_i)) begin
          a1_exact_w0: assert (valid_w0_q == ($past(valid_w0_q) & ~(L1D_SETS'($past(snp_hit_w0_c)) << $past(snp_set_c))));
          a1_exact_w1: assert (valid_w1_q == ($past(valid_w1_q) & ~(L1D_SETS'($past(snp_hit_w1_c)) << $past(snp_set_c))));
          a2_gone_w0:  assert (!(valid_w0_q[$past(snp_set_c)] && (tag_w0_mem[$past(snp_set_c)] == $past(snp_tag_c))));
          a2_gone_w1:  assert (!(valid_w1_q[$past(snp_set_c)] && (tag_w1_mem[$past(snp_set_c)] == $past(snp_tag_c))));
        end
      end
`endif
`endif
    end
  endgenerate

endmodule : mcu_l1d_cache_16k

`default_nettype wire
`endif // MCU_L1D_CACHE_16K_SV_
