// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// verify/formal_v56_snoop/v56_l0_snoop.sv -- W1.5 v5.6 SymbiYosys harness for
// External Write-DMA snoop coherence of Tile-L0 + 32B sector fill buffer +
// committed/buffered store-update (`upd_store_i`) vs. snoop races.
//
// DUT: the EXACT `mcu_l0_snoop_fill_guard` used by `mcu_lsu_1p5` (owns
// `l0_fill_pend_q` / `l0_fill_pa24_q` + in-flight read poison) composed with
// UNMODIFIED canonical `rtl/core/mosaic_tile_l0.sv` in the SAME configuration
// as `u_canonical_tile_l0` (16 sets x 4 ways, banked, sync data read, hybrid
// Hard-DTCM ways 2..3 @ 0x4003_F000, ICS55 1RW data macros).
//
// Environment (abstract NPIPE load + write-through store-update path with
// L1D_CACHE_EN=0, i.e. WORST case where R data comes straight from SLV0):
//   * one outstanding read (AR -> R), 32B sector capture on R (`cap_i`)
//   * unconstrained write-through `upd_store_i` (`upd_v`, 64b wdata, 8b wstrb)
//     including both normal CPU committed stores and buffered pre-DMA store
//     updates (`l0_upd_1p0_v_q`) racing pending DMA or same-cycle `inv_snoop_i`
//   * data version of the tracked byte `{f_trk, f_trk_half, f_trk_word,
//     f_trk_byte}` is PESSIMISTIC at AR time (oldest legal value)
//   * free pending-fill drop / flash-invalidate / fire timing
//   * accepted snoop pulses for arbitrary 32B-aligned PAs; a snoop of the
//     tracked line strictly after the last DMA commit retires the DMA
//
// Property (upgrade property (b), Tile-L0 1RW SRAM data + store-race side):
//   P_L0  : every Tile-L0 lookup HIT on the tracked word while no DMA is
//           pending returns the EXACT current `f_mem` byte on `req_rdata_q_o`
//           from the actual 1RW data SRAM (no stale pre-DMA fill or stale
//           `upd_store_i` data ever survives in L0 or its fill buffer).
// Mutants (all expect FAIL):
//   * FORMAL_V56_MUT_L0_NO_GUARD        : fill-buffer snoop guard disabled
//   * FORMAL_V56_MUT_HARNESS_NO_SNOOP   : snoop never reaches L0 + guard
//   * FORMAL_V56_MUT_L0_UPD_WINS_SNOOP  : same-line `upd_store_i` masks snoop
// ============================================================================

`default_nettype none

module v56_l0_snoop (
    input  logic        clk,
    input  logic        rst,

    input  logic        rd_ar,
    input  logic [2:0]  rd_sel_i,
    input  logic        rd_half_i,
    input  logic        rd_r,
    input  logic        rd_cap_en,

    input  logic        drop,
    input  logic        kill_all,
    input  logic        fire_en,

    input  logic        snoop,
    input  logic [2:0]  snoop_sel_i,
    input  logic        snoop_half_i,
    input  logic        dma_commit,

    input  logic        upd_v,
    input  logic [2:0]  upd_sel_i,
    input  logic        upd_half_i,
    input  logic [1:0]  upd_word_i,
    input  logic [1:0]  upd_ver_i,
    input  logic [1:0]  upd_strb2_i,

    input  logic        req_v,
    input  logic [2:0]  req_sel_i,
    input  logic        req_half_i,

    input  logic [6:0]  trk_low_i,     // sampled during reset -> symbolic bank/set/tag/DTCM offset
    input  logic        trk_is_dtcm_i, // sampled during reset -> symbolic cache vs Hard-DTCM window
    input  logic        trk_half_i     // sampled during reset -> symbolic 32B half
);
  localparam logic [63:0] L0_DTCM_BASE_PA = 64'h0000_0000_4003_F000;

  logic [23:0] f_trk;
  logic        f_trk_half;
  always @(posedge clk) begin
    if (rst) begin
      f_trk      <= trk_is_dtcm_i ? (24'h00_0FC0 | {18'd0, trk_low_i[5:0]})
                                  : {17'd0, trk_low_i};
      f_trk_half <= trk_half_i;
    end
  end

  // Complete 5-line equivalence universe for SETS=4, NUM_BANKS=2 + Hard-DTCM:
  //   0..3: tracked line `f_trk`, same-bank/same-set tag alias (`^4`),
  //         same-bank/other-set (`^2`), opposite-bank (`^1`)
  //   4..7: Hard-DTCM window (`0x4003_F000`) sharing `f_trk[1:0]` bank/set
  function automatic logic [23:0] sel_l0_line(
      input logic [2:0]  sel,
      input logic [23:0] t
  );
    case (sel)
      3'd1:    return t ^ 24'h00_0004;
      3'd2:    return t ^ 24'h00_0002;
      3'd3:    return t ^ 24'h00_0001;
      3'd4:    return 24'h00_0FC0 | {22'd0, t[1:0]};
      default: return t;
    endcase
  endfunction

  wire [23:0] rd_line_i    = sel_l0_line(rd_sel_i,    f_trk);
  wire [23:0] snoop_line_i = sel_l0_line(snoop_sel_i, f_trk);
  wire [23:0] upd_line_i   = sel_l0_line(upd_sel_i,   f_trk);
  wire [23:0] req_line_i   = sel_l0_line(req_sel_i,   f_trk);

  logic [1:0] f_mem;
  logic       f_pend;

  // ---------------------------------------------------------------- read model
  logic        rd_out_q, rd_half_q;
  logic [23:0] rd_line_q;
  logic [1:0]  rd_ver_q;
  wire         rd_ar_hs_c = rd_ar && !rd_out_q;
  wire         cap_c      = rd_out_q && rd_r && rd_cap_en;

`ifdef FORMAL_V56_MUT_HARNESS_NO_SNOOP
  wire dut_snoop = 1'b0;
`elsif FORMAL_V56_MUT_L0_UPD_WINS_SNOOP
  wire dut_snoop = snoop && !(upd_v && (upd_line_i == snoop_line_i));
`else
  wire dut_snoop = snoop;
`endif

  logic        cap_ok, pend;
  logic [23:0] line;
  logic        fire;
  wire         drop_eff = drop || (upd_v && (upd_line_i == line));

  mcu_l0_snoop_fill_guard u_guard (
      .clk_i        (clk),
      .rst_i        (rst),
      .kill_all_i   (kill_all),
      .cap_i        (cap_c),
      .cap_line_i   (rd_line_q),
      .drop_i       (drop_eff),
      .fire_i       (fire),
      .snoop_i      (dut_snoop),
      .snoop_line_i (snoop_line_i),
      .rd_out_i     (rd_out_q),
      .rd_ar_hs_i   (rd_ar_hs_c),
      .rd_rvalid_i  (rd_r),
      .cap_ok_o     (cap_ok),
      .pend_o       (pend),
      .line_o       (line)
  );

  // Payload FFs (exactly like mcu_lsu_1p5 ff_l0_fill_payload, qualified by cap_ok)
  logic [1:0] pay_ver_q;
  logic       pay_half_q;
  always @(posedge clk) begin
    if (cap_ok) begin
      pay_ver_q  <= rd_ver_q;
      pay_half_q <= rd_half_q;
    end
  end

  assign fire = pend && fire_en && !kill_all && !upd_v;

  wire [63:0]  fill_pa     = {34'd1, line, 6'd0};
  wire [3:0]   fill_sm     = pay_half_q ? 4'b1100 : 4'b0011;
  wire [511:0] fill_d      = {64{{6'd0, pay_ver_q}}};
  wire [63:0]  req_pa      = {34'd1, req_line_i, req_half_i, 2'd0, 3'b000};
  wire [63:0]  upd_pa      = {34'd1, upd_line_i, upd_half_i, upd_word_i, 3'b000};
  wire [63:0]  upd_wdata_c = {8{{6'd0, upd_ver_i}}};
  wire [7:0]   upd_wstrb_c = {{7{upd_strb2_i[1]}}, upd_strb2_i[0]};
  wire [63:0]  snp_pa      = {34'd1, snoop_line_i, snoop_half_i, 5'b00000};

  logic        req_hit, fill_inst;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        u_fb, u_hw, u_h2, u_fb2, u_hw2, u_frej, u_f2i, u_f2r, u_ev, u_evr, u_dv, u_ds, u_dsp;
  logic [63:0] u_d, u_dq, u_d2, u_dq2, u_dd;
  logic [57:0] u_evl, u_dpl;
  logic [15:0] u_evg, u_dig, u_dver;
  logic [51:0] u_evp;
  logic [3:0]  u_dsv;
  logic [31:0] u_c0, u_c1, u_c2, u_c3, u_c4, u_c5, u_c6, u_c7;
  /* verilator lint_on UNUSEDSIGNAL */

  mosaic_tile_l0 #(
      .SETS                (4),
      .WAYS                (4),
      .LINES_PER_PAGE      (1),
      .BANKED_EN           (1'b1),
      .SYNC_DATA_RD        (1'b1),
      .NUM_BANKS           (2),
      .ENABLE_DTCM_MODE    (1'b1),
      .DTCM_WAYS           (2),
      .DTCM_BASE_PA        (L0_DTCM_BASE_PA),
      .USE_ICS55_HARD_SRAM (1'b1)
  ) u_l0 (
      .clk_i                 (clk),
      .rst_i                 (rst),
      .page_mode_i           (1'b0),
      .st_upd_en_i           (1'b1),
      .req_valid_i           (req_v),
      .req_pa_i              (req_pa),
      .req_size_i            (2'd3),
      .req_line_inst_gen_i   (16'd0),
      .req_line_ver_i        (16'd0),
      .req_perm_gen_i        (16'd0),
      .req_asid_i            (16'd0),
      .req_owner_gen_i       (16'd0),
      .req_hart_id_i         (2'd0),
      .req_priv_i            (2'd0),
      .req_virt_i            (1'b0),
      .req_vmid_i            (14'd0),
      .req_pin_i             (1'b0),
      .req_hit_o             (req_hit),
      .req_fallback_o        (u_fb),
      .req_data_o            (u_d),
      .req_rdata_q_o         (u_dq),
      .req_hit_way_o         (u_hw),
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
      .req2_hit_o            (u_h2),
      .req2_fallback_o       (u_fb2),
      .req2_data_o           (u_d2),
      .req2_rdata_q_o        (u_dq2),
      .req2_hit_way_o        (u_hw2),
      .fill_valid_i          (fire),
      .fill_clean_ok_i       (1'b1),
      .fill_conf_i           (2'd3),
      .fill_pa_i             (fill_pa),
      .fill_sector_mask_i    (fill_sm),
      .fill_data_i           (fill_d),
      .fill_line_inst_gen_i  (16'd0),
      .fill_line_ver_i       (16'd0),
      .fill_perm_gen_i       (16'd0),
      .fill_asid_i           (16'd0),
      .fill_owner_gen_i      (16'd0),
      .fill_hart_id_i        (2'd0),
      .fill_priv_i           (2'd0),
      .fill_virt_i           (1'b0),
      .fill_vmid_i           (14'd0),
      .fill_spec_i           (1'b0),
      .fill_installed_o      (fill_inst),
      .fill_rejected_o       (u_frej),
      .evict_valid_o         (u_ev),
      .evict_pa_line_o       (u_evl),
      .evict_inst_gen_o      (u_evg),
      .evict_ppn_o           (u_evp),
      .evict_refused_o       (u_evr),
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
      .fill2_installed_o     (u_f2i),
      .fill2_rejected_o      (u_f2r),
      .inv_store_i           (1'b0),
      .inv_store_pa_i        (64'd0),
      .upd_store_i           (upd_v),
      .upd_store_pa_i        (upd_pa),
      .upd_store_wdata_i     (upd_wdata_c),
      .upd_store_wstrb_i     (upd_wstrb_c),
      .inv_amo_i             (1'b0),
      .inv_amo_pa_i          (64'd0),
      .inv_snoop_i           (dut_snoop),
      .inv_snoop_pa_i        (snp_pa),
      .inv_cmo_i             (1'b0),
      .inv_cmo_pa_i          (64'd0),
      .inv_l1_evict_i        (1'b0),
      .inv_l1_evict_pa_i     (64'd0),
      .inv_page_i            (1'b0),
      .inv_page_ppn_i        (52'd0),
      .inv_context_i         (1'b0),
      .inv_context_by_asid_i (1'b0),
      .inv_context_asid_i    (16'd0),
      .inv_all_i             (kill_all),
      .spec_squash_i         (1'b0),
      .dbg_set_i             (4'd0),
      .dbg_way_i             (1'b0),
      .dbg_set_hi_i          (2'd0),
      .dbg_way_hi_i          (1'b0),
      .dbg_valid_o           (u_dv),
      .dbg_pa_line_o         (u_dpl),
      .dbg_sector_valid_o    (u_dsv),
      .dbg_line_inst_gen_o   (u_dig),
      .dbg_line_ver_o        (u_dver),
      .dbg_data_w0_o         (u_dd),
      .dbg_spec_o            (u_ds),
      .dbg_scrub_pend_o      (u_dsp),
      .hit_ctr_o             (u_c0),
      .miss_ctr_o            (u_c1),
      .fill_ctr_o            (u_c2),
      .fill_refused_ctr_o    (u_c3),
      .inv_ctr_o             (u_c4),
      .race_refuse_ctr_o     (u_c5),
      .scrub_ctr_o           (u_c6),
      .evict_refused_ctr_o   (u_c7)
  );

  // ---------------------------------------------------------------- environment + SRAM data check
  logic f_past;
  initial f_past = 1'b0;
  always @(posedge clk) f_past <= 1'b1;

  wire snoop_trk_c   = snoop && (snoop_line_i == f_trk);
  wire upd_trk_lin_c = upd_v && (upd_line_i == f_trk);
  wire upd_trk_b_c   = upd_trk_lin_c && (upd_half_i == f_trk_half) &&
                       (upd_word_i == 2'd0) && upd_strb2_i[0];
  wire req_trk_w_c   = req_v && (req_line_i == f_trk) &&
                       (req_half_i == f_trk_half);

  logic       f_l0_chk_q;
  logic [1:0] f_l0_exp_q;
  /* verilator lint_off UNUSEDSIGNAL */
  wire        unused_fill_inst_w = fill_inst;
  /* verilator lint_on UNUSEDSIGNAL */

  always @(posedge clk) begin
    if (rst) begin
      f_mem      <= 2'd0;
      f_pend     <= 1'b0;
      rd_out_q   <= 1'b0;
      rd_line_q  <= 24'd0;
      rd_half_q  <= 1'b0;
      rd_ver_q   <= 2'd0;
      f_l0_chk_q <= 1'b0;
      f_l0_exp_q <= 2'd0;
    end else begin
      if (dma_commit) begin
        f_mem  <= f_mem + 2'd1;
        f_pend <= 1'b1;
      end else begin
        if (snoop_trk_c) begin
          f_pend <= 1'b0;
        end else if (!f_pend && upd_trk_b_c) begin
          // Normal non-DMA CPU store updates SLV0 (`f_mem`) alongside L0 `upd_store_i`.
          // While `f_pend` or `snoop_trk_c` is active, `upd_store_i` models a buffered
          // pre-DMA store update (`l0_upd_1p0_v_q`) with arbitrary stale `upd_wdata_i`
          // that MUST NOT survive the DMA snoop!
          f_mem <= upd_ver_i;
        end
      end

      if (rd_ar_hs_c) begin
        rd_out_q  <= 1'b1;
        rd_line_q <= rd_line_i;
        rd_half_q <= rd_half_i;
        rd_ver_q  <= f_mem;
      end else if (rd_out_q && rd_r) begin
        rd_out_q  <= 1'b0;
      end

      f_l0_chk_q <= req_trk_w_c && req_hit && !f_pend && !dma_commit;
      if (req_trk_w_c && req_hit && !f_pend && !dma_commit) begin
        f_l0_exp_q <= f_mem;
      end
    end
  end

  always @(*) begin
    if (!f_past) assume (rst);
    // In-order `mcu_lsu_1p5` stalls on an active NPIPE load miss, so normal
    // non-DMA CPU stores to `f_trk` do not commit mid-miss; pre-DMA buffered
    // store updates (`f_pend || dma_commit || snoop_trk_c`) remain unconstrained!
    if ((rd_ar_hs_c && (rd_line_i == f_trk)) || (rd_out_q && (rd_line_q == f_trk))) begin
      if (!f_pend && !dma_commit && !snoop_trk_c) assume (!upd_trk_lin_c);
    end
  end

  always @(*) begin
    if (f_past && !rst && f_l0_chk_q) begin
      p_l0_sram_data: assert (u_dq[1:0] == f_l0_exp_q);
    end
  end

`ifdef FORMAL_COVER
  always @(*) begin
    if (f_past && !rst) begin
      c_l0_hit_after_dma:  cover (f_l0_chk_q && (f_l0_exp_q != 2'd0));
      c_l0_poisoned_cap:   cover (cap_c && !cap_ok && (rd_line_q == f_trk));
      c_l0_upd_snoop_race: cover (snoop_trk_c && upd_trk_lin_c);
    end
  end
`endif
endmodule

`default_nettype wire
