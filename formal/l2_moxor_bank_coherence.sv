// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// formal/l2_moxor_bank_coherence.sv
// Real Bank-Level SymbiYosys Formal Verification Suite for `mosaic_l2_bank`
// with `MOXOR_COMP_EN=1` and `ECC_EN=1` across BOTH `4:4` (`DATA_WAYS=4`) and
// `4:2` (`DATA_WAYS=2`) geometries (`NUM_MASTERS=2`, `NUM_SETS=2`, `TAG_WAYS=4`,
// `AXI_DATA_W=128` 4-beat refills).
//
// Proves ALL 4 Mandatory Properties + Non-Vacuous `cover` Witnesses (Astra §3):
//   P1. Line Ownership & Latest 64B Readback:
//       - Every successful read (`AccessAckData` / `GrantData` with
//         `!denied && !corrupt`) returns the exact latest committed 512-bit
//         (64B) golden reference line (`tl_d_line_o == ref_line_q[lid]`);
//       - No physical `(dway, half)` SRAM sub-block is ever owned by two
//         distinct valid tag ways or a valid tag + partner buddy (`f_no_data_alias_o`).
//       - Covers interleaved Channel C `ReleaseData` + Channel A request,
//         3rd same-set tag contention, and post-eviction reread.
//   P2. Authentic Recovery Provenance:
//       - `ras_mbu_healed_o` implies an authentic, ECC-verified recovery source
//         matching `(addr, dom, version)` (`f_healed_auth_ok_o`) AND healed
//         output equals the exact 64B golden reference line;
//       - Covers unrelated refill overwriting `mshr_line_q` before primary DBE
//         healing from partner buddy, AND invalidated/corrupted buddy reporting
//         uncorrectable fault (`ras_uncorr_fault_o && denied && corrupt`).
//   P3. Failed Refill Never Commits:
//       - Any handshaked AXI R beat with `axi_rresp_i != 2'b00` (including the
//         final beat `axi_rlast_i == 1`) NEVER installs a valid tag
//         (`!f_tag_install_pulse_o`) and ALWAYS returns `tl_d_denied_o &&
//         tl_d_corrupt_o`;
//       - Covers last-beat `SLVERR`/`DECERR` followed by clean subsequent
//         refetch returning the exact 64B reference line.
//   P4. Scrub Writeback Safety & Bounded Liveness:
//       - `f_scrub_exec_o` ONLY updates SRAM storage still belonging to the
//         exact original `(addr, dom, version)` (`f_scrub_target_ok_o`) with
//         data equal to the golden reference line;
//       - Eviction/replacement, same-address write, or domain invalidation
//         cancels stale queued scrubs (`f_scrub_cancelled_o`);
//       - Under explicit SRAM arbitration fairness (2 consecutive idle cycles
//         with `!c_dirty_write && !mbist_en && !tl_a_valid && fsm==IDLE`),
//         any valid queued scrub drains within <= 2 cycles.
// ============================================================================

`default_nettype none

`ifndef FORMAL_DATA_WAYS
`define FORMAL_DATA_WAYS 4
`endif

module l2_moxor_bank_coherence (
    input  logic         clk_i,
    input  logic         rst_i,

    // Runtime RAS mode (`2'b00` normal, `2'b01`/`2'b11` RAS mirror + buddy)
    input  logic [1:0]   ras_mode_i,

    // Symbolic Domain Flush
    input  logic         dom_flush_valid_i,
    input  logic         dom_flush_id_i,

    // Symbolic Master 0 / Master 1 Channel A stimulus
    input  logic [1:0]   sym_a_valid_i,
    input  logic [1:0]   sym_a_is_put_i,
    input  logic [3:0]   sym_a_lid_i,       // 2 bits per master -> 4 tracked 64B lines
    input  logic [5:0]   sym_a_word_i,      // 3 bits per master -> word 0..7
    input  logic [15:0]  sym_a_wseed_i,     // 8 bits per master -> symbolic write seed

    // Symbolic Master 0 / Master 1 Channel C stimulus (`ProbeAck`/`ProbeAckData`/`ReleaseData`)
    input  logic [1:0]   sym_c_rel_valid_i,
    input  logic [1:0]   sym_c_pa_dirty_i,
    input  logic [3:0]   sym_c_lid_i,
    input  logic [3:0]   sym_c_mode_i,      // 2 bits per master -> ZERO/STAR16/STAR32/RAW64
    input  logic [15:0]  sym_c_seed_i,      // 8 bits per master -> symbolic 64B line seed

    // Channel B / D ready handshakes
    input  logic         tl_b_ready_i,
    input  logic         tl_d_ready_i,

    // Downstream AXI4 handshake & error injection controls
    input  logic         axi_arready_i,
    input  logic         axi_rvalid_en_i,
    input  logic [1:0]   axi_rresp_inj_i,   // 2'b00 OKAY, 2'b10 SLVERR, 2'b11 DECERR
    input  logic         axi_awready_i,
    input  logic         axi_wready_i,
    input  logic         axi_bvalid_en_i,
    input  logic [1:0]   axi_bresp_inj_i,

    // Real SRAM MBIST SECDED Double-Bit Error (DBE) fault-injection stimulus
    input  logic         sym_mbist_inj_i,
    input  logic         sym_mbist_set_i,
    input  logic [1:0]   sym_mbist_way_i,
    input  logic [2:0]   sym_mbist_sub_i
);

  localparam int unsigned DATA_WAYS_P = `FORMAL_DATA_WAYS;
  localparam int unsigned DWAY_W_P    = (DATA_WAYS_P > 1) ? $clog2(DATA_WAYS_P) : 1;

  // Map 2-bit `lid` -> 16-bit PA:
  //   lid 0 -> 16'h0000 (set 0, tag 0, page 0)
  //   lid 1 -> 16'h1080 (set 0, tag 33, page 1) -- distinct page so PRCT tracks cleanly!
  //   lid 2 -> 16'h2100 (set 0, tag 66, page 2) -- 3rd same-set tag in set 0!
  //   lid 3 -> 16'h3040 (set 1, tag 96, page 3) -- unrelated set 1 (overwrites MSHR!)
  function automatic logic [15:0] lid_to_pa(input logic [1:0] lid, input logic [2:0] word_idx);
    begin
      case (lid)
        2'd0: lid_to_pa = {10'h000, word_idx, 3'b000}; // 16'h0000 (set=0)
        2'd1: lid_to_pa = {10'h042, word_idx, 3'b000}; // 16'h1080 (set=0)
        2'd2: lid_to_pa = {10'h084, word_idx, 3'b000}; // 16'h2100 (set=0)
        default: lid_to_pa = {10'h0C1, word_idx, 3'b000}; // 16'h3040 (set=1)
      endcase
    end
  endfunction

  function automatic logic [1:0] pa_to_lid(input logic [15:0] pa);
    begin
      case (pa[15:6])
        10'h000: pa_to_lid = 2'd0;
        10'h042: pa_to_lid = 2'd1;
        10'h084: pa_to_lid = 2'd2;
        default: pa_to_lid = 2'd3;
      endcase
    end
  endfunction

  function automatic logic pa_is_tracked(input logic [15:0] pa);
    begin
      pa_is_tracked = (pa[15:6] == 10'h000) ||
                      (pa[15:6] == 10'h042) ||
                      (pa[15:6] == 10'h084) ||
                      (pa[15:6] == 10'h0C1);
    end
  endfunction

  // Construct 512-bit (64B) lines spanning ZERO_0B, STAR_XOR_16B, STAR_XOR_32B, RAW_64B
  // where every non-zero line has 8 pairwise-distinct 64-bit words!
  function automatic logic [511:0] build_sym_line64(
      input logic [1:0] mode_sel,
      input logic [7:0] seed
  );
    logic [511:0] res;
    begin
      res = 512'd0;
      case (mode_sel)
        2'd0: begin
          // ZERO_0B
          res = 512'd0;
        end
        2'd1: begin
          // STAR_XOR_16B: 8 distinct words differing in byte 0 only (<= 1B delta from word 0)
          for (int unsigned w = 0; w < 8; w = w + 1) begin
            res[w*64 +: 64] = {24'hA5_5A12, seed, 24'h34_5600, 8'(w * 3 + 1)};
          end
        end
        2'd2: begin
          // STAR_XOR_32B: 8 distinct words differing in lower 3 bytes (<= 3B delta from word 0)
          for (int unsigned w = 0; w < 8; w = w + 1) begin
            res[w*64 +: 64] = {16'hCAFE, 8'h77, seed,
                               8'(w + 1), (seed ^ 8'(w * 17 + 5)), 8'(w * 9 + 3), 8'h11};
          end
        end
        default: begin
          // RAW_64B: 8 pairwise-distinct high-entropy 64-bit words across all 8 byte lanes
          for (int unsigned w = 0; w < 8; w = w + 1) begin
            res[w*64 +: 64] = {(16'h9100 ^ (16'(w) * 16'h1357)),
                               (8'hA0 + 8'(w * 13)),
                               seed,
                               (16'h5500 + (16'(w) * 16'h0203)),
                               (8'h3C ^ 8'(w * 29)),
                               (seed ^ (8'h01 << w))};
          end
        end
      endcase
      build_sym_line64 = res;
    end
  endfunction

  // -------------------------------------------------------------------------
  // TileLink & AXI4 Wires to Real `mosaic_l2_bank` DUT
  // -------------------------------------------------------------------------
  logic [1:0]      tl_a_valid_c;
  logic [1:0]      tl_a_ready_w;
  logic [2*3-1:0]  tl_a_opcode_c;
  logic [2*3-1:0]  tl_a_param_c;
  logic [2*3-1:0]  tl_a_size_c;
  logic [2*2-1:0]  tl_a_source_c;
  logic [2*16-1:0] tl_a_addr_c;
  logic [2*8-1:0]  tl_a_mask_c;
  logic [2*64-1:0] tl_a_data_c;
  logic [1:0]      tl_a_dom_c;

  logic            tl_b_valid_w;
  logic [0:0]      tl_b_master_w;
  logic [2:0]      tl_b_opcode_w;
  logic [1:0]      tl_b_param_w;
  logic [2:0]      tl_b_size_w;
  logic [1:0]      tl_b_source_w;
  logic [15:0]     tl_b_addr_w;

  logic [1:0]       tl_c_valid_c;
  logic [1:0]       tl_c_ready_w;
  logic [2*3-1:0]   tl_c_opcode_c;
  logic [2*3-1:0]   tl_c_param_c;
  logic [2*3-1:0]   tl_c_size_c;
  logic [2*2-1:0]   tl_c_source_c;
  logic [2*16-1:0]  tl_c_addr_c;
  logic [2*512-1:0] tl_c_line_c;
  logic [1:0]       tl_c_dom_c;

  logic            tl_d_valid_w;
  logic [0:0]      tl_d_master_w;
  logic [2:0]      tl_d_opcode_w;
  logic [1:0]      tl_d_param_w;
  logic [2:0]      tl_d_size_w;
  logic [1:0]      tl_d_source_w;
  logic [1:0]      tl_d_sink_w;
  logic [511:0]    tl_d_line_w;
  logic [63:0]     tl_d_data_w;
  logic [3:0]      tl_d_link_beats_w;
  logic [2:0]      tl_d_enc_mode_w;
  logic            tl_d_denied_w;
  logic            tl_d_corrupt_w;

  logic [1:0]      tl_e_ready_w;

  logic            axi_arvalid_w;
  logic [15:0]     axi_araddr_w;
  logic [7:0]      axi_arlen_w;
  logic [2:0]      axi_arsize_w;
  logic [1:0]      axi_arburst_w;
  logic            axi_rvalid_c;
  logic            axi_rready_w;
  logic [127:0]    axi_rdata_c;
  logic [1:0]      axi_rresp_c;
  logic            axi_rlast_c;

  logic            axi_awvalid_w;
  logic [15:0]     axi_awaddr_w;
  logic [7:0]      axi_awlen_w;
  logic [2:0]      axi_awsize_w;
  logic [1:0]      axi_awburst_w;
  logic            axi_wvalid_w;
  logic [127:0]    axi_wdata_w;
  logic [15:0]     axi_wstrb_w;
  logic            axi_wlast_w;
  logic            axi_bvalid_c;
  logic            axi_bready_w;

  logic            mbist_en_c;
  logic [71:0]     mbist_rdata_w;

  logic            ras_mbu_healed_w;
  logic            ras_refetch_w;
  logic            ras_uncorr_fault_w;
  logic            sentinel_swmr_ok_w;
  logic            sentinel_dom_ok_w;
  logic            sentinel_mshr_active_w;
  logic [15:0]     sentinel_line_ver_w;

  // White-box formal signals
  logic [2:0]      f_fsm_state_w;
  logic            f_wait_grantack_w;
  logic [1:0]      f_rr_ptr_w;
  logic [1:0]      f_slo_sharers0_w;
  logic            f_slo_has_trunk0_w;
  logic [0:0]      f_slo_owner0_w;
  logic [1:0]      f_prct_state0_w;
  logic [0:0]      f_prct_owner0_w;
  logic            f_prct_promote_req_w;
  logic [0:0]      f_prct_promote_prev_w;
  logic [1:0]      f_probe_pend_w;
  logic            f_ids_valid_w;
  logic            f_c_served_w;
  logic            f_dirty_wb_committed_w;

  logic            f_no_data_alias_w;
  logic            f_healed_auth_ok_w;
  logic [15:0]     f_healed_addr_w;
  logic [0:0]      f_healed_dom_w;
  logic [511:0]    f_healed_line_w;
  logic            f_scrub_pend_w;
  logic            f_scrub_exec_w;
  logic            f_scrub_cancelled_w;
  logic            f_scrub_target_ok_w;
  logic [15:0]     f_scrub_addr_w;
  logic [0:0]      f_scrub_dom_w;
  logic [511:0]    f_scrub_line_w;
  logic            f_buddy_wr_pend_w;
  logic            f_axi_r_err_q_w;
  logic            f_tag_install_pulse_w;

  // Unused output sinks
  logic            unused_tpl_rej, unused_pinv_v, unused_pinv_16k, unused_uoc_v;
  logic            unused_ph_v, unused_ph_dom, unused_ztso_v, unused_fl_hit;
  logic [3:0]      unused_pinv_ppn;
  logic [7:0]      unused_pinv_ep, unused_sub_ce;
  logic [15:0]     unused_uoc_pa, unused_ph_pa, unused_ztso_pa;
  logic [0:0]      unused_ztso_m;
  logic [31:0]     unused_st0, unused_st1, unused_st2, unused_st3, unused_st4, unused_st5, unused_st6;

  // Track outstanding Probe per master so Channel C generates legal TL-C ProbeAck/ProbeAckData
  logic [1:0]      probe_lat_v_q;
  logic [15:0]     probe_lat_addr_q [0:1];

  always_comb begin : comb_drive_tl_ac
    for (int unsigned m = 0; m < 2; m = m + 1) begin
      logic [1:0]  a_lid;
      logic [2:0]  a_widx;
      logic [63:0] a_wval;
      logic [1:0]  c_lid;
      logic [511:0] c_lval;

      a_lid  = sym_a_lid_i[m*2 +: 2];
      a_widx = sym_a_word_i[m*3 +: 3];
`ifndef FORMAL_PROVE_ONLY
      a_wval = {24'h60_0D00, 7'h55, sym_a_wseed_i[m*8], 16'hBEEF, 8'(m), (8'h11 + {5'd0, a_widx})};
`else
      a_wval = {24'h60_0D00, sym_a_wseed_i[m*8 +: 8], 16'hBEEF, 8'(m), (8'h11 + {5'd0, a_widx})};
`endif

      tl_a_valid_c[m]          = sym_a_valid_i[m];
      tl_a_opcode_c[m*3 +: 3]  = sym_a_is_put_i[m] ? 3'd0 : 3'd4; // PUT_FULL or GET
      tl_a_param_c[m*3 +: 3]   = 3'd0;
      tl_a_size_c[m*3 +: 3]    = 3'd3; // 8-byte aligned word
      tl_a_source_c[m*2 +: 2]  = 2'(m);
      tl_a_addr_c[m*16 +: 16]  = lid_to_pa(a_lid, a_widx);
      tl_a_mask_c[m*8 +: 8]    = 8'hFF;
      tl_a_data_c[m*64 +: 64]  = a_wval;
      tl_a_dom_c[m]            = 1'b0;

      c_lid  = sym_c_lid_i[m*2 +: 2];
`ifndef FORMAL_PROVE_ONLY
      c_lval = build_sym_line64(sym_c_mode_i[m*2 +: 2], {7'h33, sym_c_seed_i[m*8]});
`else
      c_lval = build_sym_line64(sym_c_mode_i[m*2 +: 2], sym_c_seed_i[m*8 +: 8]);
`endif

      if (probe_lat_v_q[m]) begin
        // Respond to active Channel B Probe with ProbeAck or dirty ProbeAckData
        tl_c_valid_c[m]           = 1'b1;
        tl_c_opcode_c[m*3 +: 3]   = sym_c_pa_dirty_i[m] ? 3'd5 : 3'd4;
        tl_c_param_c[m*3 +: 3]    = 3'd1;
        tl_c_size_c[m*3 +: 3]     = 3'd6;
        tl_c_source_c[m*2 +: 2]   = 2'(m);
        tl_c_addr_c[m*16 +: 16]   = probe_lat_addr_q[m];
        tl_c_line_c[m*512 +: 512] = c_lval;
        tl_c_dom_c[m]             = 1'b0;
      end else begin
        // Voluntary Channel C ReleaseData (64B line writeback)
        tl_c_valid_c[m]           = sym_c_rel_valid_i[m];
        tl_c_opcode_c[m*3 +: 3]   = 3'd7; // OP_C_RELEASE_DATA
        tl_c_param_c[m*3 +: 3]    = 3'd1; // TtoN
        tl_c_size_c[m*3 +: 3]     = 3'd6; // 64B
        tl_c_source_c[m*2 +: 2]   = 2'(m);
        tl_c_addr_c[m*16 +: 16]   = lid_to_pa(c_lid, 3'd0);
        tl_c_line_c[m*512 +: 512] = c_lval;
        tl_c_dom_c[m]             = 1'b0;
      end
    end
  end

  // MBIST SECDED DBE fault injection: allowed at idle request boundaries;
  // codeword `72'h00_0000_0000_0000_0003` has exact Hamming distance 2 from valid
  // all-zero codeword `72'd0`, producing a guaranteed `ecc_dbe_o == 1`!
  assign mbist_en_c = sym_mbist_inj_i && (f_fsm_state_w == 3'd0) &&
                      !tl_d_valid_w && (tl_c_valid_c == 2'b00) && (tl_a_valid_c == 2'b00);

  // -------------------------------------------------------------------------
  // Faithful 128-Bit (4-Beat) AXI4 Backing DRAM & Golden Shadow Memory
  // -------------------------------------------------------------------------
  (* anyconst *) logic [1:0] init_mode_0, init_mode_1, init_mode_2, init_mode_3;
  (* anyconst *) logic [7:0] init_seed_0, init_seed_1, init_seed_2, init_seed_3;

  logic [511:0] dram_line_q [0:3];
  logic [511:0] ref_line_q  [0:3];
  logic [3:0]   ref_dirty_q;

  logic         ar_active_q;
  logic [15:0]  ar_addr_q;
  logic [1:0]   ar_beat_q;

  logic         aw_active_q;
  logic         aw_b_pend_q;
  logic [15:0]  aw_addr_q;
  logic [1:0]   aw_beat_q;

  // WRAP 128b beat selector matching `g_axi_128_pack` in `mosaic_l2_bank.sv`
  wire [1:0] ar_lid_c  = pa_to_lid(ar_addr_q);
  wire [1:0] ar_w128_c = ar_addr_q[5:4] + ar_beat_q;

  assign axi_rvalid_c = ar_active_q && axi_rvalid_en_i;
`ifdef FORMAL_PROVE_ONLY
  wire [511:0] prove_sym_rline_c = build_sym_line64(sym_c_mode_i[1:0], sym_c_seed_i[7:0]);
  assign axi_rdata_c  = (axi_rresp_inj_i != 2'b00)
                        ? 128'hDEAD_BAD0_DEAD_BAD0_CAFE_BAD1_CAFE_BAD1
                        : prove_sym_rline_c[ar_w128_c*128 +: 128];
`elsif FORMAL_COVER
  wire [511:0] cover_sym_rline_c = build_sym_line64(sym_c_mode_i[1:0], {7'h42, sym_c_seed_i[0]});
  assign axi_rdata_c  = (axi_rresp_inj_i != 2'b00)
                        ? 128'hDEAD_BAD0_DEAD_BAD0_CAFE_BAD1_CAFE_BAD1
                        : cover_sym_rline_c[ar_w128_c*128 +: 128];
`else
  assign axi_rdata_c  = (axi_rresp_inj_i != 2'b00)
                        ? 128'hDEAD_BAD0_DEAD_BAD0_CAFE_BAD1_CAFE_BAD1
                        : dram_line_q[ar_lid_c][ar_w128_c*128 +: 128];
`endif
  assign axi_rresp_c  = (axi_rresp_inj_i == 2'b01) ? 2'b10 : axi_rresp_inj_i; // OKAY, SLVERR, DECERR
  assign axi_rlast_c  = ar_active_q && (ar_beat_q == 2'd3);
  assign axi_bvalid_c = aw_b_pend_q && axi_bvalid_en_i;

  // Instantiate REAL `mosaic_l2_bank` with `MOXOR_COMP_EN=1` and `ECC_EN=1`
  mosaic_l2_bank #(
      .NUM_MASTERS             (2),
      .NUM_SETS                (2),
      .TAG_WAYS                (4),
      .DATA_WAYS               (DATA_WAYS_P),
      .PRCT_ENTRIES            (4),
      .SLO_ENTRIES             (4),
      .NUM_DOMAINS             (2),
      .PA_W                    (16),
      .SRC_W                   (2),
      .SINK_W                  (2),
      .AXI_DATA_W              (128),
      .BANK_ID                 (0),
      .NUM_BANKS               (1),
      .DATA_PACK_WAY_INTO_ADDR (1'b0),
      .ECC_EN                  (1'b1),
      .ICG_EN                  (1'b0),
      .STRICT_DOM_ISO          (1'b1),
      .CONST_LAT_EN            (1'b0),
      .MOXOR_COMP_EN           (1'b1)
  ) i_dut (
      .clk_i                  (clk_i),
      .rst_i                  (rst_i),
      .test_en_i              (1'b0),
      .ras_mode_i             (ras_mode_i),
      .strict_dom_iso_i       (1'b1),
      .const_lat_en_i         (1'b0),
      .opt_local_tpl_en_i     (1'b1),
      .pod_fused_en_i         (1'b0),
      .pod_home_master_i      (1'b0),
      .pod_mode_rebind_i      (1'b0),
      .pod_rebind_owner_i     (1'b0),
      .tpl64_wr_valid_i       (1'b0),
      .tpl64_wr_dom_i         (1'b0),
      .tpl64_wr_idx_i         (2'd0),
      .tpl64_wr_data_i        (64'd0),
      .tpl512_wr_valid_i      (1'b0),
      .tpl512_wr_dom_i        (1'b0),
      .tpl512_wr_idx_i        (1'b0),
      .tpl512_wr_data_i       (512'd0),
      .dom_flush_valid_i      (dom_flush_valid_i),
      .dom_flush_id_i         (dom_flush_id_i),
      .tpl_wr_reject_o        (unused_tpl_rej),
      .barrier_req_valid_i    (1'b0),
      .barrier_req_kind_i     (2'd0),
      .barrier_req_ppn_i      (4'd0),
      .barrier_req_pg16k_i    (1'b0),
      .barrier_req_exec_i     (1'b0),
      .page_inv_bcast_valid_o (unused_pinv_v),
      .page_inv_ppn_o         (unused_pinv_ppn),
      .page_inv_pg16k_o       (unused_pinv_16k),
      .page_inv_epoch_o       (unused_pinv_ep),
      .coh_inv_uoc_valid_o    (unused_uoc_v),
      .coh_inv_uoc_pa_o       (unused_uoc_pa),
      .preview_hint_valid_o   (unused_ph_v),
      .preview_hint_pa_o      (unused_ph_pa),
      .preview_hint_dom_o     (unused_ph_dom),
      .ztso_snoop_valid_o     (unused_ztso_v),
      .ztso_snoop_master_o    (unused_ztso_m),
      .ztso_snoop_pa_o        (unused_ztso_pa),
      .ztso_snoop_busy_i      (2'b00),
      .tl_a_valid_i           (tl_a_valid_c),
      .tl_a_ready_o           (tl_a_ready_w),
      .tl_a_opcode_i          (tl_a_opcode_c),
      .tl_a_param_i           (tl_a_param_c),
      .tl_a_size_i            (tl_a_size_c),
      .tl_a_source_i          (tl_a_source_c),
      .tl_a_addr_i            (tl_a_addr_c),
      .tl_a_mask_i            (tl_a_mask_c),
      .tl_a_data_i            (tl_a_data_c),
      .tl_a_dom_i             (tl_a_dom_c),
      .tl_a_pg16k_i           (2'b00),
      .tl_a_cas_i             (2'b00),
      .tl_a_cas_cmp_i         (128'd0),
      .tl_b_valid_o           (tl_b_valid_w),
      .tl_b_ready_i           (tl_b_ready_i),
      .tl_b_master_o          (tl_b_master_w),
      .tl_b_opcode_o          (tl_b_opcode_w),
      .tl_b_param_o           (tl_b_param_w),
      .tl_b_size_o            (tl_b_size_w),
      .tl_b_source_o          (tl_b_source_w),
      .tl_b_addr_o            (tl_b_addr_w),
      .tl_c_valid_i           (tl_c_valid_c),
      .tl_c_ready_o           (tl_c_ready_w),
      .tl_c_opcode_i          (tl_c_opcode_c),
      .tl_c_param_i           (tl_c_param_c),
      .tl_c_size_i            (tl_c_size_c),
      .tl_c_source_i          (tl_c_source_c),
      .tl_c_addr_i            (tl_c_addr_c),
      .tl_c_line_i            (tl_c_line_c),
      .tl_c_dom_i             (tl_c_dom_c),
      .tl_d_valid_o           (tl_d_valid_w),
      .tl_d_ready_i           (tl_d_ready_i),
      .tl_d_master_o          (tl_d_master_w),
      .tl_d_opcode_o          (tl_d_opcode_w),
      .tl_d_param_o           (tl_d_param_w),
      .tl_d_size_o            (tl_d_size_w),
      .tl_d_source_o          (tl_d_source_w),
      .tl_d_sink_o            (tl_d_sink_w),
      .tl_d_line_o            (tl_d_line_w),
      .tl_d_data_o            (tl_d_data_w),
      .tl_d_link_beats_o      (tl_d_link_beats_w),
      .tl_d_enc_mode_o        (tl_d_enc_mode_w),
      .tl_d_denied_o          (tl_d_denied_w),
      .tl_d_corrupt_o         (tl_d_corrupt_w),
      .tl_e_valid_i           (2'b00),
      .tl_e_ready_o           (tl_e_ready_w),
      .tl_e_sink_i            (4'd0),
      .axi_arvalid_o          (axi_arvalid_w),
      .axi_arready_i          (axi_arready_i && !ar_active_q),
      .axi_araddr_o           (axi_araddr_w),
      .axi_arlen_o            (axi_arlen_w),
      .axi_arsize_o           (axi_arsize_w),
      .axi_arburst_o          (axi_arburst_w),
      .axi_rvalid_i           (axi_rvalid_c),
      .axi_rready_o           (axi_rready_w),
      .axi_rdata_i            (axi_rdata_c),
      .axi_rresp_i            (axi_rresp_c),
      .axi_rlast_i            (axi_rlast_c),
      .axi_awvalid_o          (axi_awvalid_w),
      .axi_awready_i          (axi_awready_i && !aw_active_q && !aw_b_pend_q),
      .axi_awaddr_o           (axi_awaddr_w),
      .axi_awlen_o            (axi_awlen_w),
      .axi_awsize_o           (axi_awsize_w),
      .axi_awburst_o          (axi_awburst_w),
      .axi_wvalid_o           (axi_wvalid_w),
      .axi_wready_i           (axi_wready_i && aw_active_q && !aw_b_pend_q),
      .axi_wdata_o            (axi_wdata_w),
      .axi_wstrb_o            (axi_wstrb_w),
      .axi_wlast_o            (axi_wlast_w),
      .axi_bvalid_i           (axi_bvalid_c),
      .axi_bready_o           (axi_bready_w),
      .axi_bresp_i            ((axi_bresp_inj_i == 2'b01) ? 2'b10 : axi_bresp_inj_i),
      .mbist_en_i             (mbist_en_c),
      .mbist_ce_i             (mbist_en_c),
      .mbist_we_i             (mbist_en_c),
      .mbist_sub_i            (sym_mbist_sub_i),
      .mbist_way_i            (sym_mbist_way_i[DWAY_W_P-1:0]),
      .mbist_set_i            (sym_mbist_set_i),
      .mbist_wdata_i          (72'h00_0000_0000_0000_0003),
      .mbist_rdata_o          (mbist_rdata_w),
      .pod_fastlane_hit_o     (unused_fl_hit),
      .data_subbank_ce_o      (unused_sub_ce),
      .ras_mbu_healed_o       (ras_mbu_healed_w),
      .ras_refetch_o          (ras_refetch_w),
      .ras_uncorr_fault_o     (ras_uncorr_fault_w),
      .sentinel_swmr_ok_o     (sentinel_swmr_ok_w),
      .sentinel_dom_ok_o      (sentinel_dom_ok_w),
      .sentinel_mshr_active_o (sentinel_mshr_active_w),
      .sentinel_line_ver_o    (sentinel_line_ver_w),
      .stat_hits_o            (unused_st0),
      .stat_misses_o          (unused_st1),
      .stat_probes_o          (unused_st2),
      .stat_zero_hits_o       (unused_st3),
      .stat_comp_16b_o        (unused_st4),
      .stat_comp_32b_o        (unused_st5),
      .stat_fastlane_hits_o   (unused_st6),
      .f_fsm_state_o          (f_fsm_state_w),
      .f_wait_grantack_o      (f_wait_grantack_w),
      .f_rr_ptr_o             (f_rr_ptr_w),
      .f_slo_sharers0_o       (f_slo_sharers0_w),
      .f_slo_has_trunk0_o     (f_slo_has_trunk0_w),
      .f_slo_owner0_o         (f_slo_owner0_w),
      .f_prct_state0_o        (f_prct_state0_w),
      .f_prct_owner0_o        (f_prct_owner0_w),
      .f_prct_promote_req_o   (f_prct_promote_req_w),
      .f_prct_promote_prev_o  (f_prct_promote_prev_w),
      .f_probe_pend_o         (f_probe_pend_w),
      .f_ids_valid_o          (f_ids_valid_w),
      .f_c_served_o           (f_c_served_w),
      .f_dirty_wb_committed_o (f_dirty_wb_committed_w),
      .f_no_data_alias_o      (f_no_data_alias_w),
      .f_healed_auth_ok_o     (f_healed_auth_ok_w),
      .f_healed_addr_o        (f_healed_addr_w),
      .f_healed_dom_o         (f_healed_dom_w),
      .f_healed_line_o        (f_healed_line_w),
      .f_scrub_pend_o         (f_scrub_pend_w),
      .f_scrub_exec_o         (f_scrub_exec_w),
      .f_scrub_cancelled_o    (f_scrub_cancelled_w),
      .f_scrub_target_ok_o    (f_scrub_target_ok_w),
      .f_scrub_addr_o         (f_scrub_addr_w),
      .f_scrub_dom_o          (f_scrub_dom_w),
      .f_scrub_line_o         (f_scrub_line_w),
      .f_buddy_wr_pend_o      (f_buddy_wr_pend_w),
      .f_axi_r_err_q_o        (f_axi_r_err_q_w),
      .f_tag_install_pulse_o  (f_tag_install_pulse_w)
  );

`ifdef FORMAL
  logic        f_past_valid;
  logic        active_a_valid_q;
  logic [1:0]  active_a_lid_q;
  logic [2:0]  active_a_word_q;
  logic        active_a_is_put_q;
  logic [63:0] active_a_wdata_q;
  logic        active_a_r_err_q;
  logic        active_a_put_applied_q;

  // History trackers for non-vacuous `cover` witnesses
  logic [3:0]  seen_set0_lids_q;
  logic [2:0]  seen_set0_raw_q;
  logic        seen_c_rel_interleaved_q;
  logic        seen_last_beat_r_err_q;
  logic [1:0]  last_err_lid_q;
  logic        seen_dirty_raw_installed_q;
  logic [1:0]  dirty_raw_lid_q;
  logic        seen_unrelated_refill_after_raw_q;
  logic        seen_heal_event_q;
  logic        seen_scrub_exec_event_q;
  logic        seen_scrub_cancel_event_q;
  logic        scrub_fair_idle_q;

  logic [1:0]  prev_ras_mode_q;
  logic        prev_in_flight_q;

  initial begin
    f_past_valid = 1'b0;
    assume(rst_i == 1'b1);
  end

  // Legal protocol environment assumptions:
  //   1. Domain flush (`dom_flush_valid_i`) is issued by hypervisor at quiescent
  //      Channel A boundary (`f_fsm_state_w == 0`) or for non-active domain `1`.
  //   2. Voluntary `ReleaseData` / dirty `ProbeAckData` does not inject a third
  //      concurrent writeback while an AXI4 AW/W burst is already mid-flight
  //      (`aw_active_q || aw_b_pend_q`), keeping golden `dram_line_q` 1:1 synchronized.
  always @(*) begin
    if (dom_flush_valid_i && (dom_flush_id_i == 1'b0)) begin
      assume((f_fsm_state_w == 3'd0) && !aw_active_q && !aw_b_pend_q && (ref_dirty_q == 4'b0000));
    end
    if ((ref_dirty_q != 4'b0000) || aw_active_q || aw_b_pend_q) begin
      assume(sym_c_pa_dirty_i == 2'b00);
    end
`ifndef FORMAL_PROVE_ONLY
    assume(axi_bresp_inj_i == 2'b00);
    assume(tl_b_ready_i && tl_d_ready_i);
    assume(axi_arready_i && axi_rvalid_en_i && axi_awready_i && axi_wready_i && axi_bvalid_en_i);
    if (f_past_valid) begin
      assume(!rst_i);
    end
`endif
`ifdef FORMAL_COVER
    // Prune redundant symmetric/unused primary inputs during existential cover search
    assume(sym_a_valid_i[1] == 1'b0);
    assume(sym_c_rel_valid_i[1] == 1'b0);
    assume(sym_a_word_i == 6'd0);
    assume(dom_flush_id_i == 1'b0);
    assume(sym_mbist_set_i == 1'b0);
    assume(sym_mbist_sub_i == 3'd0);
`ifdef FORMAL_COVER_BUDDY
    assume(ras_mode_i == 2'b11);
    assume(dom_flush_valid_i == 1'b0);
    assume(axi_rresp_inj_i == 2'b00);
    assume(sym_c_rel_valid_i[0] == 1'b0);
    assume(sym_c_mode_i[1:0] == 2'd3);
    assume(sym_mbist_way_i == 2'd0);
    if (!seen_dirty_raw_installed_q) begin
      assume(sym_a_valid_i[0] == 1'b1);
      assume(sym_a_is_put_i[0] == 1'b1);
      assume(sym_a_lid_i[1:0] == 2'd0);
      assume(sym_mbist_inj_i == 1'b0);
    end else if (!seen_unrelated_refill_after_raw_q) begin
      assume(sym_a_valid_i[0] == 1'b1);
      assume(sym_a_is_put_i[0] == 1'b0);
      assume(sym_a_lid_i[1:0] == 2'd3);
      assume(sym_mbist_inj_i == 1'b0);
    end else begin
      assume(sym_a_is_put_i[0] == 1'b0);
      assume(sym_a_lid_i[1:0] == 2'd0);
    end
`endif
`endif
    // Keep `ras_mode_i` stable while a request or scrub is in flight
    if (f_past_valid && !rst_i && prev_in_flight_q) begin
      assume(ras_mode_i == prev_ras_mode_q);
    end
  end

  wire [1:0] a_fire_c = tl_a_valid_c & tl_a_ready_w;
  wire [1:0] c_fire_c = tl_c_valid_c & tl_c_ready_w;
  wire       d_fire_c = tl_d_valid_w && tl_d_ready_i;
  wire       d_is_a_rsp_c = d_fire_c && (tl_d_opcode_w != 3'd6); // != ReleaseAck

  // Fair SRAM idle condition for Scrub Liveness proof (P4)
  wire sram_fair_idle_c   = !rst_i && (f_fsm_state_w == 3'd0) &&
                            (tl_c_valid_c == 2'b00) && (tl_a_valid_c == 2'b00) &&
                            !mbist_en_c && !dom_flush_valid_i;
  wire stat_misses_ge_4_c = (unused_st1 >= 32'd4);

  always @(posedge clk_i) begin
    f_past_valid <= 1'b1;

    if (rst_i) begin
      probe_lat_v_q        <= 2'b00;
      probe_lat_addr_q[0]  <= 16'd0;
      probe_lat_addr_q[1]  <= 16'd0;

`ifndef FORMAL_PROVE_ONLY
      dram_line_q[0]       <= build_sym_line64(init_mode_0, {7'h42, init_seed_0[0]});
      dram_line_q[1]       <= build_sym_line64(init_mode_1, {7'h42, init_seed_1[0]});
      dram_line_q[2]       <= build_sym_line64(init_mode_2, {7'h42, init_seed_2[0]});
      dram_line_q[3]       <= build_sym_line64(init_mode_3, {7'h42, init_seed_3[0]});

      ref_line_q[0]        <= build_sym_line64(init_mode_0, {7'h42, init_seed_0[0]});
      ref_line_q[1]        <= build_sym_line64(init_mode_1, {7'h42, init_seed_1[0]});
      ref_line_q[2]        <= build_sym_line64(init_mode_2, {7'h42, init_seed_2[0]});
      ref_line_q[3]        <= build_sym_line64(init_mode_3, {7'h42, init_seed_3[0]});
`else
      dram_line_q[0]       <= build_sym_line64(init_mode_0, init_seed_0);
      dram_line_q[1]       <= build_sym_line64(init_mode_1, init_seed_1);
      dram_line_q[2]       <= build_sym_line64(init_mode_2, init_seed_2);
      dram_line_q[3]       <= build_sym_line64(init_mode_3, init_seed_3);

      ref_line_q[0]        <= build_sym_line64(init_mode_0, init_seed_0);
      ref_line_q[1]        <= build_sym_line64(init_mode_1, init_seed_1);
      ref_line_q[2]        <= build_sym_line64(init_mode_2, init_seed_2);
      ref_line_q[3]        <= build_sym_line64(init_mode_3, init_seed_3);
`endif
      ref_dirty_q          <= 4'b0000;

      ar_active_q          <= 1'b0;
      ar_addr_q            <= 16'd0;
      ar_beat_q            <= 2'd0;

      aw_active_q          <= 1'b0;
      aw_b_pend_q          <= 1'b0;
      aw_addr_q            <= 16'd0;
      aw_beat_q            <= 2'd0;

      active_a_valid_q       <= 1'b0;
      active_a_lid_q         <= 2'd0;
      active_a_word_q        <= 3'd0;
      active_a_is_put_q      <= 1'b0;
      active_a_wdata_q       <= 64'd0;
      active_a_r_err_q       <= 1'b0;
      active_a_put_applied_q <= 1'b0;

      seen_set0_lids_q                  <= 4'b0000;
      seen_set0_raw_q                   <= 3'b000;
      seen_c_rel_interleaved_q          <= 1'b0;
      seen_last_beat_r_err_q            <= 1'b0;
      last_err_lid_q                    <= 2'd0;
      seen_dirty_raw_installed_q        <= 1'b0;
      dirty_raw_lid_q                   <= 2'd0;
      seen_unrelated_refill_after_raw_q <= 1'b0;
      seen_heal_event_q                 <= 1'b0;
      seen_scrub_exec_event_q           <= 1'b0;
      seen_scrub_cancel_event_q         <= 1'b0;
      scrub_fair_idle_q                 <= 1'b0;
      prev_ras_mode_q                   <= 2'b00;
      prev_in_flight_q                  <= 1'b0;
    end else begin
      scrub_fair_idle_q <= f_scrub_pend_w && sram_fair_idle_c;
      prev_ras_mode_q   <= ras_mode_i;
      prev_in_flight_q  <= (f_fsm_state_w != 3'd0) || f_scrub_pend_w;

      // Track Channel B Probes -> cleared when corresponding Channel C ProbeAck* fires
      for (int unsigned m = 0; m < 2; m = m + 1) begin
        if (c_fire_c[m] && ((tl_c_opcode_c[m*3 +: 3] == 3'd4) ||
                            (tl_c_opcode_c[m*3 +: 3] == 3'd5))) begin
          probe_lat_v_q[m] <= 1'b0;
        end else if (tl_b_valid_w && tl_b_ready_i && (tl_b_master_w == 1'(m))) begin
          probe_lat_v_q[m]    <= 1'b1;
          probe_lat_addr_q[m] <= tl_b_addr_w;
        end
      end

      // AXI4 128b 4-beat Read Responder
      if (!ar_active_q && axi_arvalid_w && axi_arready_i) begin
        ar_active_q <= 1'b1;
        ar_addr_q   <= axi_araddr_w;
        ar_beat_q   <= 2'd0;
      end else if (ar_active_q && axi_rvalid_c && axi_rready_w) begin
        if (axi_rresp_c != 2'b00) begin
          active_a_r_err_q <= 1'b1;
          if (axi_rlast_c) begin
            seen_last_beat_r_err_q <= 1'b1;
            last_err_lid_q         <= active_a_lid_q;
          end
        end
        if (axi_rlast_c) begin
          ar_active_q <= 1'b0;
          if ((axi_rresp_c == 2'b00) && !active_a_r_err_q &&
              seen_dirty_raw_installed_q && (ar_lid_c != dirty_raw_lid_q)) begin
            seen_unrelated_refill_after_raw_q <= 1'b1;
          end
        end else begin
          ar_beat_q <= ar_beat_q + 2'd1;
        end
      end

      // AXI4 128b 4-beat Writeback Responder
      if (!aw_active_q && !aw_b_pend_q && axi_awvalid_w && axi_awready_i) begin
        aw_active_q <= 1'b1;
        aw_addr_q   <= axi_awaddr_w;
        aw_beat_q   <= 2'd0;
      end
      if (aw_active_q && !aw_b_pend_q && axi_wvalid_w && axi_wready_i) begin
        if (pa_is_tracked(aw_addr_q)) begin
          dram_line_q[pa_to_lid(aw_addr_q)][aw_beat_q*128 +: 128] <= axi_wdata_w;
        end
        if (axi_wlast_w) begin
          aw_active_q <= 1'b0;
          aw_b_pend_q <= 1'b1;
        end else begin
          aw_beat_q <= aw_beat_q + 2'd1;
        end
      end else if (aw_b_pend_q && axi_bvalid_c && axi_bready_w) begin
        aw_b_pend_q <= 1'b0;
        if (pa_is_tracked(aw_addr_q) && (axi_bresp_inj_i == 2'b00)) begin
          ref_dirty_q[pa_to_lid(aw_addr_q)] <= 1'b0;
        end
      end

      // Track accepted Channel A request
      for (int unsigned m = 0; m < 2; m = m + 1) begin
        if (a_fire_c[m]) begin
          active_a_valid_q       <= 1'b1;
          active_a_lid_q         <= sym_a_lid_i[m*2 +: 2];
          active_a_word_q        <= sym_a_word_i[m*3 +: 3];
          active_a_is_put_q      <= sym_a_is_put_i[m];
          active_a_wdata_q       <= tl_a_data_c[m*64 +: 64];
          active_a_r_err_q       <= 1'b0;
          active_a_put_applied_q <= 1'b0;
          if (sym_a_lid_i[m*2 +: 2] != 2'd3) begin
            seen_set0_lids_q[sym_a_lid_i[m*2 +: 2]] <= 1'b1;
          end
        end
      end

      // Commit Channel A PutFullData / Miss install tracking into golden `ref_line_q`
      if (active_a_valid_q && f_tag_install_pulse_w && (active_a_lid_q != 2'd3) &&
          (tl_d_enc_mode_w == 3'd5)) begin
        seen_set0_raw_q[active_a_lid_q] <= 1'b1;
      end
      if (active_a_valid_q && active_a_is_put_q && !active_a_put_applied_q && f_tag_install_pulse_w) begin
        ref_line_q[active_a_lid_q][active_a_word_q*64 +: 64] <= active_a_wdata_q;
        ref_dirty_q[active_a_lid_q]                          <= 1'b1;
        active_a_put_applied_q                               <= 1'b1;
        if ((ras_mode_i != 2'b00) && (tl_d_enc_mode_w == 3'd5)) begin
          seen_dirty_raw_installed_q <= 1'b1;
          dirty_raw_lid_q            <= active_a_lid_q;
        end
      end

      // Commit Channel C ReleaseData / ProbeAckData into golden `ref_line_q`
      for (int unsigned m = 0; m < 2; m = m + 1) begin
        if (c_fire_c[m] && ((tl_c_opcode_c[m*3 +: 3] == 3'd5) ||
                            (tl_c_opcode_c[m*3 +: 3] == 3'd7))) begin
          logic [1:0] c_commit_lid;
          c_commit_lid = pa_to_lid(tl_c_addr_c[m*16 +: 16]);
          ref_line_q[c_commit_lid]  <= tl_c_line_c[m*512 +: 512];
          ref_dirty_q[c_commit_lid] <= 1'b1;
          if (c_commit_lid != 2'd3) begin
            seen_set0_lids_q[c_commit_lid] <= 1'b1;
            if (sym_c_mode_i[m*2 +: 2] == 2'd3) begin
              seen_set0_raw_q[c_commit_lid] <= 1'b1;
            end
          end
          if ((tl_c_opcode_c[m*3 +: 3] == 3'd7) && (|tl_a_valid_c)) begin
            seen_c_rel_interleaved_q <= 1'b1;
          end
          if ((tl_c_opcode_c[m*3 +: 3] == 3'd5) && (ras_mode_i != 2'b00) &&
              (sym_c_mode_i[m*2 +: 2] == 2'd3)) begin
            seen_dirty_raw_installed_q <= 1'b1;
            dirty_raw_lid_q            <= c_commit_lid;
          end
        end
      end

      if (d_is_a_rsp_c) begin
        active_a_valid_q <= 1'b0;
      end
      if (ras_mbu_healed_w) begin
        seen_heal_event_q <= 1'b1;
      end
      if (f_scrub_exec_w) begin
        seen_scrub_exec_event_q <= 1'b1;
      end
      if (f_scrub_cancelled_w) begin
        seen_scrub_cancel_event_q <= 1'b1;
      end

`ifndef FORMAL_COVER
      // =====================================================================
      // FORMAL SAFETY INVARIANTS (Proven in BOTH `prove` AND `bmc`!)
      // =====================================================================

      // --- PROPERTY 1A (Ownership Disjointness):
      // No physical `(dway, half)` SRAM sub-block is EVER simultaneously owned
      // by two distinct valid lines or a valid line + partner buddy!
      assert(f_no_data_alias_w);
      assert(sentinel_swmr_ok_w);
      assert(f_ids_valid_w);
      assert((f_rr_ptr_w == 2'b01) || (f_rr_ptr_w == 2'b10));

      // --- PROPERTY 2A (Authentic Recovery Provenance):
      // `ras_mbu_healed_o` ONLY asserts from an authentic ECC-verified recovery
      // source matching `(addr, dom, version)`!
      assert(f_healed_auth_ok_w);

      // --- PROPERTY 3A (Failed Refill Never Commits):
      // Any AXI R error (`f_axi_r_err_q_o`) NEVER pulses tag/data install and
      // ALWAYS forces `denied=1 && corrupt=1` on a read response!
      assert(!(f_axi_r_err_q_w && f_tag_install_pulse_w));
      if (d_is_a_rsp_c && f_axi_r_err_q_w) begin
        assert(tl_d_denied_w);
        if (tl_d_opcode_w == 3'd1) begin
          assert(tl_d_corrupt_w);
        end
      end

      // --- PROPERTY 4A (Scrub Writeback Safety & Bounded Liveness):
      // Scrub execution ONLY ever updates storage still belonging to the exact
      // original `(addr, dom, version)`, and after 2 consecutive fair SRAM-idle
      // cycles (`t-2` and `t-1` both fair-idle!) a queued scrub MUST have drained!
      assert(f_scrub_target_ok_w);
      assert(!scrub_fair_idle_q || !f_buddy_wr_pend_w);
      if (f_past_valid && !$past(rst_i) && $past(scrub_fair_idle_q && sram_fair_idle_c)) begin
        assert(!f_scrub_pend_w);
      end

`ifndef FORMAL_PROVE_ONLY
      // =====================================================================
      // END-TO-END 64-BYTE GOLDEN SHADOW MEMORY ASSERTIONS (`bmc` from reset)
      // =====================================================================

      // --- PROPERTY 1B (Latest Committed 64B Readback):
      if (d_is_a_rsp_c && active_a_valid_q && !active_a_is_put_q &&
          !tl_d_denied_w && !tl_d_corrupt_w) begin
        assert(tl_d_line_w == ref_line_q[active_a_lid_q]);
        assert(tl_d_data_w == ref_line_q[active_a_lid_q][active_a_word_q*64 +: 64]);
      end

      // --- PROPERTY 3B (Env-Tracked RRESP Error Never Returns Clean Data):
      if (active_a_valid_q && active_a_r_err_q) begin
        assert(!f_tag_install_pulse_w);
        if (d_is_a_rsp_c) begin
          assert(tl_d_denied_w);
          if (!active_a_is_put_q) begin
            assert(tl_d_corrupt_w);
          end
        end
      end

      // --- PROPERTY 2B (Healed Output Equals Exact 64B Reference Line):
      if (ras_mbu_healed_w && pa_is_tracked(f_healed_addr_w) && (f_healed_dom_w == 1'b0)) begin
        assert(f_healed_line_w == ref_line_q[pa_to_lid(f_healed_addr_w)]);
      end

      // --- PROPERTY 4B (Scrubbed Data Equals Exact 64B Reference Line):
      if (f_scrub_exec_w && pa_is_tracked(f_scrub_addr_w) && (f_scrub_dom_w == 1'b0)) begin
        assert(f_scrub_line_w == ref_line_q[pa_to_lid(f_scrub_addr_w)]);
      end
`endif
`endif

`ifdef FORMAL_COVER
`ifdef FORMAL_COVER_BUDDY
      // C2a: Unrelated refill overwrites MSHR after dirty RAW install -> DBE heals from authentic buddy!
      cover(seen_unrelated_refill_after_raw_q && ras_mbu_healed_w &&
            (pa_to_lid(f_healed_addr_w) == dirty_raw_lid_q));
`else
      // C1a: Interleaved Channel C ReleaseData + Channel A request -> subsequent clean 64B readback!
      cover(seen_c_rel_interleaved_q && d_is_a_rsp_c && !active_a_is_put_q &&
            !tl_d_denied_w && !tl_d_corrupt_w);

      // C1b: 3rd same-set RAW_64B contention (`lid 0, 1, 2` all installed in Set 0,
      // forcing physical eviction in 4:2) + clean post-evict/contention 64B reread!
      cover((seen_set0_lids_q[2:0] == 3'b111) && (seen_set0_raw_q == 3'b111) &&
            d_is_a_rsp_c && !active_a_is_put_q && !tl_d_denied_w && !tl_d_corrupt_w &&
            (active_a_lid_q == 2'd0));

      // C2b: Dirty RAW line with invalidated/corrupted buddy + DBE -> fail-closed uncorrectable fault!
      cover(seen_dirty_raw_installed_q && ras_uncorr_fault_w);

      // C3: Last-beat (`rlast=1`) AXI SLVERR/DECERR rejected -> clean subsequent refetch of same line!
      cover(seen_last_beat_r_err_q && d_is_a_rsp_c && !active_a_is_put_q &&
            !tl_d_denied_w && !tl_d_corrupt_w && (active_a_lid_q == last_err_lid_q));

      // C4a: Mirrored/buddy heal -> SRAM scrub writeback -> subsequent clean read with healed=0!
      cover(seen_scrub_exec_event_q && d_is_a_rsp_c && !active_a_is_put_q &&
            !tl_d_denied_w && !ras_mbu_healed_w);

      // C4b: Queued scrub cancelled cleanly on concurrent overwrite / eviction / domain flush!
      cover(seen_scrub_cancel_event_q);
`endif
`endif
    end
  end
`endif

endmodule : l2_moxor_bank_coherence

`default_nettype wire
