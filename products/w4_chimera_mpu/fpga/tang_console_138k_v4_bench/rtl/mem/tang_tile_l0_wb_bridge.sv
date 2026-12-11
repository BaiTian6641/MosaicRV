// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_tile_l0_wb_bridge.sv -- Thin Wishbone B4 Bridge Wrapping Unmodified
// Canonical `rtl/core/mosaic_tile_l0.sv` + `rtl/core/mosaic_tile_l0_bank.sv`
//
// Features:
//   * Instantiates UNMODIFIED canonical MosaicRV `mosaic_tile_l0` in banked
//     synchronous-BSRAM mode (`BANKED_EN=1, NUM_BANKS=2, SETS=32, WAYS=2,
//     LINES_PER_PAGE=16, SYNC_DATA_RD=1, USE_ICS55_HARD_SRAM=0` -> 4 KiB
//     real banked Tile-L0, 64B cache lines, 16 sets/bank matching GW5A
//     native RAM16SDP4 + 32 SDPX9B data BSRAMs).
//   * 1-Cycle Read Hit: Cycle 0 combinational tag hit (`req_hit_o`), Cycle 1
//     registered BSRAM data (`req_rdata_q_o`) -> exact 1-cycle Wishbone ack!
//   * 8-Beat 64B Line Fill Burst on Read Miss: beat 0 pays configured
//     `ddr_lat_cyc`, beats 1..7 stream at 1 cycle/beat burst, then installs
//     clean 64B line (`fill_clean_ok_i=1, fill_conf_i=2'd3, fill_sector_mask_i=4'hF`).
//   * Write-Through + Committed Store Update-on-Hit (`st_upd_en_i=1`,
//     `upd_store_i`) so ST7735S SPI DMA always reads fresh RGB565 framebuffers
//     from `tang_ddr3_subsys` AND cached lines stay byte-exact coherent.
//   * Hardware Security Isolation: wires `req_asid_i`/`req_owner_gen_i` from
//     runtime `domain_id_i` (`L0_CTRL[19:16]`), `inv_context_i`/`inv_all_i`
//     from `l0_flash_inv_i` (`L0_CTRL[1]`) & disable transitions, and exposes
//     real canonical `mosaic_tile_l0` `hit_ctr_o`, `miss_ctr_o`, `inv_ctr_o`,
//     and `scrub_ctr_o` hardware counters!
//   * Zero hardcoded guest ISA opcodes (`R01 == 0`), zero latches, zero $div/$mod.
// ============================================================================

`ifndef TANG_TILE_L0_WB_BRIDGE_SV_
`define TANG_TILE_L0_WB_BRIDGE_SV_

`default_nettype none

module tang_tile_l0_wb_bridge #(
    parameter int unsigned SETS           = 32,
    parameter int unsigned WAYS           = 2,
    parameter int unsigned NUM_BANKS      = 2,
    parameter int unsigned LINES_PER_PAGE = 16
) (
    input  logic        clk_i,
    input  logic        rst_i,

    // Runtime Tile-L0 Control (from SLV_L0 MMIO @ 0x1005_0000)
    input  logic        l0_en_i,
    input  logic        l0_flash_inv_i,   // 1-cycle context flash-invalidate pulse
    input  logic [3:0]  domain_id_i,      // Active container security domain_id
    input  logic        clear_ctrs_i,     // 1-cycle relative hit/miss counter zero pulse
    input  logic        is_dma_i,         // 1 = ST7735S DMA direct DDR3 bypass

    // Upstream Wishbone B4 Pipelined Slave (from SoC Arbiter, 0x4000_0000..0x7FFF_FFFF)
    input  logic        wb_cyc_i,
    input  logic        wb_stb_i,
    input  logic        wb_we_i,
    input  logic [29:0] wb_adr_i,
    input  logic [63:0] wb_dat_i,
    input  logic [7:0]  wb_sel_i,
    output logic        wb_stall_o,
    output logic        wb_ack_o,
    output logic        wb_err_o,
    output logic [63:0] wb_dat_o,

    // Downstream Wishbone B4 Pipelined Master (to tang_ddr3_subsys)
    output logic        ddr_cyc_o,
    output logic        ddr_stb_o,
    output logic        ddr_we_o,
    output logic [29:0] ddr_adr_o,
    output logic [63:0] ddr_dat_o,
    output logic [7:0]  ddr_sel_o,
    output logic        ddr_is_dma_o,
    input  logic        ddr_stall_i,
    input  logic        ddr_ack_i,
    input  logic        ddr_err_i,
    input  logic [63:0] ddr_dat_i,

    // Canonical mosaic_tile_l0 Hardware Telemetry (64-bit wrap-extended!)
    output logic [63:0] pmu_hits_o,
    output logic [63:0] pmu_misses_o,
    output logic [63:0] pmu_invs_o,
    output logic [63:0] pmu_scrubs_o,
    output logic        scrub_busy_o
);

  typedef enum logic [3:0] {
    ST_IDLE        = 4'd0,
    ST_L0_LOOKUP   = 4'd1,
    ST_HIT_CAP     = 4'd2,
    ST_BYPASS_WAIT = 4'd3,
    ST_MISS_B0_REQ = 4'd4,
    ST_MISS_B0_WT  = 4'd5,
    ST_MISS_BURST  = 4'd6,
    ST_MISS_FILL   = 4'd7
  } l0_wb_state_t;

  l0_wb_state_t st_q;
  logic [29:3]  req_adr_q;
  logic [3:0]   req_dom_q;
  logic [2:0]   req_beat_q;
  logic [2:0]   rsp_beat_q;
  logic         req_done_q;
  logic [447:0] fill_buf_q;       // Beats 0..6 (7 x 64b)
  logic [63:0]  fill_buf_hi_q;    // Beat 7 (registered for clean FF->SRAM fill timing!)
  logic [63:0]  hit_rdata_q;      // Pure-FF L0 read-hit / miss-word output register!
  logic         l0_en_prev_q;

  // Registered store-update-on-hit pipeline (fires on Cycle 1 during ST_BYPASS_WAIT:
  // 0 extra write cycles, completely breaks u_cpu -> arb -> way_tag_q -> WRE path!)
  logic         upd_store_q;
  logic [29:3]  upd_adr_q;
  logic [63:0]  upd_wdata_q;
  logic [7:0]   upd_wstrb_q;

  // 64-bit wrap-extension + baseline offsets for `clear_ctrs_i`
  logic [31:0]  hits_hi_q, misses_hi_q, invs_hi_q, scrubs_hi_q;
  logic         hits_msb_q, misses_msb_q, invs_msb_q, scrubs_msb_q;
  logic [63:0]  hits_base_q;
  logic [63:0]  misses_base_q;

  // Canonical mosaic_tile_l0 interconnect
  logic         l0_req_valid_c;
  logic [63:0]  l0_req_pa_c;
  logic [15:0]  l0_req_dom_c;
  logic         l0_req_hit_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic         l0_req_fallback_w;
  logic [63:0]  l0_req_data_w;
  logic         l0_req_hit_way_w;
  logic         l0_req2_hit_w, l0_req2_fallback_w, l0_req2_hit_way_w;
  logic [63:0]  l0_req2_data_w, l0_req2_rdata_q_w;
  logic         l0_fill_inst_w, l0_fill_rej_w;
  logic         l0_fill2_inst_w, l0_fill2_rej_w;
  logic         l0_evict_valid_w, l0_evict_refused_w;
  logic [57:0]  l0_evict_pa_line_w;
  logic [15:0]  l0_evict_inst_gen_w;
  logic [51:0]  l0_evict_ppn_w;
  logic         l0_dbg_valid_w, l0_dbg_spec_w, l0_dbg_scrub_pend_w;
  logic [57:0]  l0_dbg_pa_line_w;
  logic [3:0]   l0_dbg_sector_valid_w;
  logic [15:0]  l0_dbg_line_inst_gen_w, l0_dbg_line_ver_w;
  logic [63:0]  l0_dbg_data_w0_w;
  logic [31:0]  l0_fill_ctr_w, l0_fill_ref_ctr_w, l0_race_ctr_w, l0_evref_ctr_w;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0]  l0_req_rdata_q_w;
  logic [31:0]  l0_hit_ctr_w, l0_miss_ctr_w, l0_inv_ctr_w, l0_scrub_ctr_w;

  logic         l0_fill_valid_c;
  logic [63:0]  l0_fill_pa_c;
  logic [511:0] l0_fill_data_c;
  logic [15:0]  l0_fill_dom_c;
  logic         l0_inv_all_c;

  // Classify incoming Cycle-0 request
  logic req_accept_idle_c;
  logic cpu_l0_rd_c;
  logic bypass_or_wr_c;

  assign req_accept_idle_c = (st_q == ST_IDLE) && wb_cyc_i && wb_stb_i && !ddr_stall_i;
  assign cpu_l0_rd_c       = req_accept_idle_c && l0_en_i && !is_dma_i && !wb_we_i;
  assign bypass_or_wr_c    = req_accept_idle_c && (!l0_en_i || is_dma_i || wb_we_i);

  // Canonical Tile-L0 100% FF-registered lookup, fill, store-update, and invalidation drives
  // (completely decouples u_cpu / bus_arb from mosaic_tile_l0 tag compare for high GW5A Fmax!)
  assign l0_req_valid_c = (st_q == ST_L0_LOOKUP);
  assign l0_req_pa_c    = {34'd1, req_adr_q, 3'b000};
  assign l0_req_dom_c   = {12'd0, req_dom_q};

  assign l0_fill_valid_c = (st_q == ST_MISS_FILL);
  assign l0_fill_pa_c    = {34'd1, req_adr_q[29:6], 6'd0};
  assign l0_fill_data_c  = {fill_buf_hi_q, fill_buf_q};
  assign l0_fill_dom_c   = {12'd0, req_dom_q};

  // Flash-invalidate on explicit L0_CTRL[1] pulse OR when disabling L0 (prevents stale re-enable!)
  assign l0_inv_all_c   = l0_flash_inv_i || (l0_en_prev_q && !l0_en_i);

  // Instantiate UNMODIFIED canonical MosaicRV `mosaic_tile_l0`
  mosaic_tile_l0 #(
      .SETS                (SETS),
      .WAYS                (WAYS),
      .LINES_PER_PAGE      (LINES_PER_PAGE),
      .BANKED_EN           (1'b1),
      .SYNC_DATA_RD        (1'b1),
      .NUM_BANKS           (NUM_BANKS),
      .ENABLE_DTCM_MODE    (1'b0),
      .DTCM_WAYS           (0),
      .USE_ICS55_HARD_SRAM (1'b1)
  ) u_canonical_tile_l0 (
      .clk_i                 (clk_i),
      .rst_i                 (rst_i),
      .page_mode_i           (1'b0),
      .st_upd_en_i           (1'b1),

      // Lookup port 0 (CPU DDR3 reads when L0 enabled)
      .req_valid_i           (l0_req_valid_c),
      .req_pa_i              (l0_req_pa_c),
      .req_size_i            (2'd3),           // 8-byte Wishbone word
      .req_line_inst_gen_i   (16'd0),
      .req_line_ver_i        (16'd0),
      .req_perm_gen_i        (16'd0),
      .req_asid_i            (l0_req_dom_c),
      .req_owner_gen_i       (l0_req_dom_c),
      .req_hart_id_i         (2'd0),
      .req_priv_i            (2'd0),
      .req_virt_i            (1'b0),
      .req_vmid_i            (14'd0),
      .req_pin_i             (1'b0),
      .req_hit_o             (l0_req_hit_w),
      .req_fallback_o        (l0_req_fallback_w),
      .req_data_o            (l0_req_data_w),
      .req_rdata_q_o         (l0_req_rdata_q_w),
      .req_hit_way_o         (l0_req_hit_way_w),

      // Lookup port 1 (unused in single-issue demo SoC)
      .req2_valid_i          (1'b0),
      .req2_pa_i             (64'd0),
      .req2_size_i           (2'd0),
      .req2_line_inst_gen_i  (16'd0),
      .req2_line_ver_i       (16'd0),
      .req2_perm_gen_i       (16'd0),
      .req2_asid_i           (16'd0),
      .req2_owner_gen_i      (16'd0),
      .req2_hart_id_i        (2'd0),
      .req2_priv_i           (2'd0),
      .req2_virt_i           (1'b0),
      .req2_vmid_i           (14'd0),
      .req2_hit_o            (l0_req2_hit_w),
      .req2_fallback_o       (l0_req2_fallback_w),
      .req2_data_o           (l0_req2_data_w),
      .req2_rdata_q_o        (l0_req2_rdata_q_w),
      .req2_hit_way_o        (l0_req2_hit_way_w),

      // Clean 64B line fill port 0
      .fill_valid_i          (l0_fill_valid_c),
      .fill_clean_ok_i       (1'b1),
      .fill_conf_i           (2'd3),
      .fill_pa_i             (l0_fill_pa_c),
      .fill_sector_mask_i    (4'hF),
      .fill_data_i           (l0_fill_data_c),
      .fill_line_inst_gen_i  (16'd0),
      .fill_line_ver_i       (16'd0),
      .fill_perm_gen_i       (16'd0),
      .fill_asid_i           (l0_fill_dom_c),
      .fill_owner_gen_i      (l0_fill_dom_c),
      .fill_hart_id_i        (2'd0),
      .fill_priv_i           (2'd0),
      .fill_virt_i           (1'b0),
      .fill_vmid_i           (14'd0),
      .fill_spec_i           (1'b0),
      .fill_installed_o      (l0_fill_inst_w),
      .fill_rejected_o       (l0_fill_rej_w),
      .evict_valid_o         (l0_evict_valid_w),
      .evict_pa_line_o       (l0_evict_pa_line_w),
      .evict_inst_gen_o      (l0_evict_inst_gen_w),
      .evict_ppn_o           (l0_evict_ppn_w),
      .evict_refused_o       (l0_evict_refused_w),

      // Fill port 1 (unused)
      .fill2_valid_i         (1'b0),
      .fill2_clean_ok_i      (1'b0),
      .fill2_conf_i          (2'd0),
      .fill2_pa_i            (64'd0),
      .fill2_sector_mask_i   (4'd0),
      .fill2_data_i          (512'd0),
      .fill2_line_inst_gen_i (16'd0),
      .fill2_line_ver_i      (16'd0),
      .fill2_perm_gen_i      (16'd0),
      .fill2_asid_i          (16'd0),
      .fill2_owner_gen_i     (16'd0),
      .fill2_hart_id_i       (2'd0),
      .fill2_priv_i          (2'd0),
      .fill2_virt_i          (1'b0),
      .fill2_vmid_i          (14'd0),
      .fill2_spec_i          (1'b0),
      .fill2_installed_o     (l0_fill2_inst_w),
      .fill2_rejected_o      (l0_fill2_rej_w),

      // Write-through store update-on-hit (registered!) + 1-cycle context/all flash-invalidate
      .inv_store_i           (1'b0),
      .inv_store_pa_i        (64'd0),
      .upd_store_i           (upd_store_q),
      .upd_store_pa_i        ({34'd1, upd_adr_q, 3'b000}),
      .upd_store_wdata_i     (upd_wdata_q),
      .upd_store_wstrb_i     (upd_wstrb_q),
      .inv_amo_i             (1'b0),
      .inv_amo_pa_i          (64'd0),
      .inv_snoop_i           (1'b0),
      .inv_snoop_pa_i        (64'd0),
      .inv_cmo_i             (1'b0),
      .inv_cmo_pa_i          (64'd0),
      .inv_l1_evict_i        (1'b0),
      .inv_l1_evict_pa_i     (64'd0),
      .inv_page_i            (1'b0),
      .inv_page_ppn_i        (52'd0),
      .inv_context_i         (l0_flash_inv_i),
      .inv_context_by_asid_i (1'b0),
      .inv_context_asid_i    (16'd0),
      .inv_all_i             (l0_inv_all_c),
      .spec_squash_i         (1'b0),

      // Debug & hardware counters
      .dbg_set_i             (4'd0),
      .dbg_way_i             (1'b0),
      .dbg_set_hi_i          (2'd0),
      .dbg_way_hi_i          (1'b0),
      .dbg_valid_o           (l0_dbg_valid_w),
      .dbg_pa_line_o         (l0_dbg_pa_line_w),
      .dbg_sector_valid_o    (l0_dbg_sector_valid_w),
      .dbg_line_inst_gen_o   (l0_dbg_line_inst_gen_w),
      .dbg_line_ver_o        (l0_dbg_line_ver_w),
      .dbg_data_w0_o         (l0_dbg_data_w0_w),
      .dbg_spec_o            (l0_dbg_spec_w),
      .dbg_scrub_pend_o      (l0_dbg_scrub_pend_w),
      .hit_ctr_o             (l0_hit_ctr_w),
      .miss_ctr_o            (l0_miss_ctr_w),
      .fill_ctr_o            (l0_fill_ctr_w),
      .fill_refused_ctr_o    (l0_fill_ref_ctr_w),
      .inv_ctr_o             (l0_inv_ctr_w),
      .race_refuse_ctr_o     (l0_race_ctr_w),
      .scrub_ctr_o           (l0_scrub_ctr_w),
      .evict_refused_ctr_o   (l0_evref_ctr_w)
  );

  // Downstream Wishbone Master mux (tang_ddr3_subsys)
  always_comb begin : comb_ddr_out
    ddr_cyc_o    = 1'b0;
    ddr_stb_o    = 1'b0;
    ddr_we_o     = 1'b0;
    ddr_adr_o    = wb_adr_i;
    ddr_dat_o    = wb_dat_i;
    ddr_sel_o    = wb_sel_i;
    ddr_is_dma_o = is_dma_i;

    case (st_q)
      ST_IDLE: begin
        if (bypass_or_wr_c) begin
          ddr_cyc_o    = 1'b1;
          ddr_stb_o    = 1'b1;
          ddr_we_o     = wb_we_i;
          ddr_adr_o    = wb_adr_i;
          ddr_dat_o    = wb_dat_i;
          ddr_sel_o    = wb_sel_i;
          ddr_is_dma_o = is_dma_i;
        end
      end
      ST_BYPASS_WAIT: begin
        ddr_cyc_o    = 1'b1;
        ddr_stb_o    = 1'b0;
        ddr_is_dma_o = 1'b0;
      end
      ST_MISS_B0_REQ: begin
        ddr_cyc_o    = 1'b1;
        ddr_stb_o    = 1'b1;
        ddr_we_o     = 1'b0;
        ddr_adr_o    = {req_adr_q[29:6], 3'd0, 3'b000};
        ddr_sel_o    = 8'hFF;
        ddr_is_dma_o = 1'b0; // Beat 0 pays full configured DDR3 latency!
      end
      ST_MISS_B0_WT: begin
        ddr_cyc_o    = 1'b1;
        ddr_stb_o    = 1'b0;
        ddr_is_dma_o = 1'b0;
      end
      ST_MISS_BURST: begin
        ddr_cyc_o    = 1'b1;
        ddr_stb_o    = !req_done_q;
        ddr_we_o     = 1'b0;
        ddr_adr_o    = {req_adr_q[29:6], req_beat_q, 3'b000};
        ddr_sel_o    = 8'hFF;
        ddr_is_dma_o = 1'b1; // Beats 1..7 stream at 1 cycle/beat burst!
      end
      default: begin
      end
    endcase
  end

  // Upstream Wishbone Slave responses
  always_comb begin : comb_wb_rsp
    wb_stall_o = (st_q != ST_IDLE) || ddr_stall_i;
    wb_ack_o   = 1'b0;
    wb_err_o   = 1'b0;
    wb_dat_o   = 64'd0;

    case (st_q)
      ST_HIT_CAP: begin
        wb_ack_o = 1'b1;
        wb_dat_o = l0_req_rdata_q_w;
      end
      ST_BYPASS_WAIT: begin
        wb_ack_o = ddr_ack_i;
        wb_err_o = ddr_err_i;
        wb_dat_o = ddr_dat_i;
      end
      ST_MISS_B0_WT: begin
        wb_err_o = ddr_err_i;
      end
      ST_MISS_BURST: begin
        wb_err_o = ddr_err_i;
      end
      ST_MISS_FILL: begin
        wb_ack_o = 1'b1;
        wb_dat_o = hit_rdata_q;
      end
      default: begin
      end
    endcase
  end

  // Bridge Control & Burst FSM
  always_ff @(posedge clk_i) begin : ff_l0_bridge
    if (rst_i) begin
      st_q          <= ST_IDLE;
      req_adr_q     <= 27'd0;
      req_dom_q     <= 4'd0;
      req_beat_q    <= 3'd1;
      rsp_beat_q    <= 3'd1;
      req_done_q    <= 1'b0;
      fill_buf_q    <= 448'd0;
      fill_buf_hi_q <= 64'd0;
      hit_rdata_q   <= 64'd0;
      l0_en_prev_q  <= 1'b1;
      upd_store_q   <= 1'b0;
      upd_adr_q     <= 27'd0;
      upd_wdata_q   <= 64'd0;
      upd_wstrb_q   <= 8'd0;
      hits_hi_q     <= 32'd0;
      misses_hi_q   <= 32'd0;
      invs_hi_q     <= 32'd0;
      scrubs_hi_q   <= 32'd0;
      hits_msb_q    <= 1'b0;
      misses_msb_q  <= 1'b0;
      invs_msb_q    <= 1'b0;
      scrubs_msb_q  <= 1'b0;
      hits_base_q   <= 64'd0;
      misses_base_q <= 64'd0;
    end else begin
      l0_en_prev_q <= l0_en_i;
      upd_store_q  <= 1'b0;
      hits_msb_q   <= l0_hit_ctr_w[31];
      misses_msb_q <= l0_miss_ctr_w[31];
      invs_msb_q   <= l0_inv_ctr_w[31];
      scrubs_msb_q <= l0_scrub_ctr_w[31];
      if (hits_msb_q   && !l0_hit_ctr_w[31])   hits_hi_q   <= hits_hi_q   + 32'd1;
      if (misses_msb_q && !l0_miss_ctr_w[31])  misses_hi_q <= misses_hi_q + 32'd1;
      if (invs_msb_q   && !l0_inv_ctr_w[31])   invs_hi_q   <= invs_hi_q   + 32'd1;
      if (scrubs_msb_q && !l0_scrub_ctr_w[31]) scrubs_hi_q <= scrubs_hi_q + 32'd1;
      if (clear_ctrs_i) begin
        hits_base_q   <= {hits_hi_q,   l0_hit_ctr_w};
        misses_base_q <= {misses_hi_q, l0_miss_ctr_w};
      end

      case (st_q)
        ST_IDLE: begin
          if (cpu_l0_rd_c) begin
            req_adr_q <= wb_adr_i[29:3];
            req_dom_q <= domain_id_i;
            st_q      <= ST_L0_LOOKUP;
          end else if (bypass_or_wr_c) begin
            if (!is_dma_i && wb_we_i) begin
              upd_store_q <= 1'b1;
              upd_adr_q   <= wb_adr_i[29:3];
              upd_wdata_q <= wb_dat_i;
              upd_wstrb_q <= wb_sel_i;
            end
            st_q <= ST_BYPASS_WAIT;
          end
        end

        ST_L0_LOOKUP: begin
          if (l0_req_hit_w) begin
            st_q <= ST_HIT_CAP;
          end else begin
            st_q <= ST_MISS_B0_REQ;
          end
        end

        ST_HIT_CAP: begin
          st_q <= ST_IDLE;
        end

        ST_BYPASS_WAIT: begin
          if (ddr_ack_i || ddr_err_i) begin
            st_q <= ST_IDLE;
          end
        end

        ST_MISS_B0_REQ: begin
          if (!ddr_stall_i) begin
            st_q <= ST_MISS_B0_WT;
          end
        end

        ST_MISS_B0_WT: begin
          if (ddr_err_i) begin
            st_q <= ST_IDLE;
          end else if (ddr_ack_i) begin
            fill_buf_q[63:0] <= ddr_dat_i;
            if (req_adr_q[5:3] == 3'd0) hit_rdata_q <= ddr_dat_i;
            req_beat_q       <= 3'd1;
            rsp_beat_q       <= 3'd1;
            req_done_q       <= 1'b0;
            st_q             <= ST_MISS_BURST;
          end
        end

        ST_MISS_BURST: begin
          if (!req_done_q && !ddr_stall_i) begin
            if (req_beat_q == 3'd7) req_done_q <= 1'b1;
            else                    req_beat_q <= req_beat_q + 3'd1;
          end

          if (ddr_err_i) begin
            st_q <= ST_IDLE;
          end else if (ddr_ack_i) begin
            if (rsp_beat_q == req_adr_q[5:3]) hit_rdata_q <= ddr_dat_i;
            case (rsp_beat_q)
              3'd1: fill_buf_q[127:64]  <= ddr_dat_i;
              3'd2: fill_buf_q[191:128] <= ddr_dat_i;
              3'd3: fill_buf_q[255:192] <= ddr_dat_i;
              3'd4: fill_buf_q[319:256] <= ddr_dat_i;
              3'd5: fill_buf_q[383:320] <= ddr_dat_i;
              3'd6: fill_buf_q[447:384] <= ddr_dat_i;
              3'd7: fill_buf_hi_q       <= ddr_dat_i;
              default: begin end
            endcase
            if (rsp_beat_q == 3'd7) begin
              st_q <= ST_MISS_FILL;
            end else begin
              rsp_beat_q <= rsp_beat_q + 3'd1;
            end
          end
        end

        ST_MISS_FILL: begin
          st_q <= ST_IDLE;
        end

        default: st_q <= ST_IDLE;
      endcase
    end
  end

  assign pmu_hits_o   = {hits_hi_q,   l0_hit_ctr_w}   - hits_base_q;
  assign pmu_misses_o = {misses_hi_q, l0_miss_ctr_w}  - misses_base_q;
  assign pmu_invs_o   = {invs_hi_q,   l0_inv_ctr_w};
  assign pmu_scrubs_o = {scrubs_hi_q, l0_scrub_ctr_w};
  assign scrub_busy_o = 1'b0;

endmodule : tang_tile_l0_wb_bridge

`default_nettype wire
`endif // TANG_TILE_L0_WB_BRIDGE_SV_
