// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_l2_xor_comp.sv -- 16B-Quantum Zero-Adder MoXOR Compression Engine,
// Immutable Domain-Private Template Store, OPT_LOCAL_TPL_LINK Bus Folder, and
// MoXOR-RAS Bit-Inverted Word-Rotated Mirror Self-Healing Engine.
//
// Key Architectural Properties:
//   1. Pure 1-Gate-Level Star-XOR + Domain-Private Immutable Templates
//      (`T64[dom][0:3]`, `T512[dom][0:1]`): ZERO 64-bit carry adders and ZERO
//      mutable-anchor split FSMs.
//   2. Five Lossless 16B-Quantum Encodings (`enc_mode_o`):
//        - `ENC_ZERO_0B`      (3'd0): 0 quanta (inf:1, Data SRAM ce=0)
//        - `ENC_STAR_XOR_16B` (3'd1): 1 quantum = 128b (4:1, W0 + 7x8b XOR)
//        - `ENC_TPL_XOR_16B`  (3'd2): 1 quantum = 128b (4:1, 8x16b vs T64,
//                                     including Sv48/16KB PTE [25:10] window!)
//        - `ENC_STAR_XOR_32B` (3'd3): 2 quanta  = 256b (2:1, W0 + 7x24b XOR)
//        - `ENC_TPL_XOR_32B`  (3'd4): 2 quanta  = 256b (2:1, 8x32b vs T64 OR
//                                     Sparse-3W 8b mask + 3x64b vs T512)
//        - `ENC_RAW_64B`      (3'd5): 4 quanta  = 512b (1:1 uncompressed)
//   3. `MoXOR-RAS` (`ras_mode_i`):
//        - In high-reliability modes (`ras_mode_i != 2'b00`), compressed
//          <=32B lines store `H1 = ~rot64(H0)` in the upper half of the SAME
//          64B line (`0` extra SRAM, `0` extra cycles -> survives arbitrary
//          256-bit MBU in either half via 0-cycle mirror failover + scrub!).
//        - Clean `RAW_64B` SECDED DBE converts to self-healing miss-refetch
//          (`ras_refetch_req_o`); dirty `RAW_64B` requests buddy-way
//          `(2k, 2k+1)` mirroring (`ras_buddy_mirror_o`).
//   4. Constant-Latency (`const_lat_en_i`) & Strict Domain Isolation
//      (`strict_dom_iso_i`):
//        - Templates & 16B quantum ownership are strictly partitioned by
//          `dom_id`; templates are write-once per domain epoch and zeroed on
//          domain flush.
//        - Constant decode latency across all 5 encodings eliminates timing
//          side channels.
//
// Negative-Control Mutants (NEVER defined in production builds):
//   - MOSAIC_MOXOR_MUTANT_WRONG_BYTE_LANE
//   - MOSAIC_MOXOR_MUTANT_MUTATE_LIVE_TPL
//   - MOSAIC_MOXOR_MUTANT_CROSS_DOM_QUANTUM
//   - MOSAIC_MOXOR_MUTANT_RAS_NO_MIRROR_FAILOVER
//   - MOSAIC_MOXOR_MUTANT_VAR_LAT_LEAK
// ============================================================================

`ifndef MOSAIC_L2_XOR_COMP_SV_
`define MOSAIC_L2_XOR_COMP_SV_

`default_nettype none

module mosaic_l2_xor_comp #(
    parameter int unsigned NUM_DOMAINS     = 4,
    parameter int unsigned QUANTA_PER_SET  = 8, // 16B quanta tracked per set for ownership checks
    parameter bit          STRICT_DOM_ISO  = 1'b1,
    parameter bit          CONST_LAT_EN    = 1'b1,
    localparam int unsigned DOM_W          = (NUM_DOMAINS <= 1) ? 1 : $clog2(NUM_DOMAINS),
    localparam int unsigned QIDX_W         = (QUANTA_PER_SET <= 1) ? 1 : $clog2(QUANTA_PER_SET)
) (
    input  logic                 clk_i,
    input  logic                 rst_i,

    // Global runtime configuration
    input  logic [1:0]           ras_mode_i,         // 00=PERF, 01=POD_DCLS, 10=CLUSTER_TMR, 11=PEER_AUDIT
    input  logic                 strict_dom_iso_i,   // 1 = enforce strict per-domain isolation
    input  logic                 const_lat_en_i,     // 1 = enforce constant decode latency across modes
    input  logic                 opt_local_tpl_en_i, // 1 = emit compressed 2-beat/4-beat link counts

    // ----------------------------------- Domain-Private Immutable Template API
    // Write-once per domain epoch; rejected if slot already valid.
    input  logic                 tpl64_wr_valid_i,
    input  logic [DOM_W-1:0]     tpl64_wr_dom_i,
    input  logic [1:0]           tpl64_wr_idx_i,
    input  logic [63:0]          tpl64_wr_data_i,

    input  logic                 tpl512_wr_valid_i,
    input  logic [DOM_W-1:0]     tpl512_wr_dom_i,
    input  logic                 tpl512_wr_idx_i,
    input  logic [511:0]         tpl512_wr_data_i,

    output logic                 tpl_wr_reject_o,

    // Domain epoch flush (zeroes all T64/T512 slots and releases domain quanta)
    input  logic                 dom_flush_valid_i,
    input  logic [DOM_W-1:0]     dom_flush_id_i,
    output logic [NUM_DOMAINS*8-1:0] dom_epoch_flat_o,

    // Read-only shadow T64 export for OPT_LOCAL_TPL_LINK L1/L0 mirroring
    input  logic [DOM_W-1:0]     shadow_dom_i,
    output logic [3:0]           shadow_t64_valid_o,
    output logic [4*64-1:0]      shadow_t64_flat_o,

    // ------------------------------------------------ Combinational Encoder
    input  logic                 enc_valid_i,
    input  logic [DOM_W-1:0]     enc_dom_i,
    input  logic                 enc_dirty_i,
    input  logic [511:0]         enc_line_i,

    output logic [2:0]           enc_mode_o,
    output logic [4:0]           enc_meta_o,
    output logic [2:0]           enc_quanta_cnt_o,   // Active 16B quanta: 0, 1, 2, or 4
    output logic [3:0]           enc_q_ce_mask_o,    // 16B sub-bank enable mask [Q3..Q0]
    output logic [3:0]           enc_link_beats_o,   // L2->L1 beats (1/2/4/8) under OPT_LOCAL_TPL_LINK
    output logic                 enc_ras_mirrored_o, // 1 = H1 holds ~rot64(H0) mirror
    output logic                 enc_buddy_mirror_o, // 1 = dirty RAW_64B requires buddy-way (2k,2k+1)
    output logic [511:0]         enc_stored_line_o,  // Packed 512b image ready for 4x16B SRAMs

    // ----------------------------------------- Constant-Latency Pipelined Decoder
    input  logic                 dec_valid_i,
    input  logic [DOM_W-1:0]     dec_dom_i,
    input  logic [2:0]           dec_mode_i,
    input  logic [4:0]           dec_meta_i,
    input  logic                 dec_dirty_i,
    input  logic                 dec_ras_mirrored_i,
    input  logic [511:0]         dec_stored_line_i,
    input  logic                 dec_h0_dbe_i,       // SECDED DBE on lower half {Q1, Q0}
    input  logic                 dec_h1_dbe_i,       // SECDED DBE on upper half {Q3, Q2}
    input  logic                 dec_buddy_valid_i,  // Buddy-way (2k^1) clean copy available
    input  logic [511:0]         dec_buddy_line_i,

    output logic                 dec_valid_o,
    output logic [DOM_W-1:0]     dec_dom_o,
    output logic [511:0]         dec_line_o,
    output logic [3:0]           dec_link_beats_o,
    output logic                 dec_ras_healed_o,   // MBU healed via H1 mirror or buddy way
    output logic                 dec_ras_scrub_req_o,// Trigger background scrub of degraded half
    output logic                 dec_ras_refetch_o,  // Clean RAW DBE -> self-healing miss refetch
    output logic                 dec_ras_uncorr_o,   // Uncorrectable dual-copy DBE fault

    // --------------------------------- Domain-Isolated 16B Quantum Ownership
    input  logic                 q_alloc_valid_i,
    input  logic [DOM_W-1:0]     q_alloc_dom_i,
    input  logic [QIDX_W-1:0]    q_alloc_idx_i,
    output logic                 q_alloc_ok_o,
    output logic                 q_dom_iso_fault_o,

    input  logic                 q_free_valid_i,
    input  logic [QIDX_W-1:0]    q_free_idx_i,

    output logic [QUANTA_PER_SET-1:0]       q_used_mask_o,
    output logic [QUANTA_PER_SET*DOM_W-1:0] q_owner_dom_flat_o
`ifdef FORMAL
    ,
    output logic [NUM_DOMAINS*4-1:0] f_t64_valid_flat_o,
    output logic [NUM_DOMAINS*2-1:0] f_t512_valid_flat_o,
    output logic [2*512-1:0]         f_t512_dom0_flat_o
`endif
);

  // -------------------------------------------------------------------------
  // Encoding Mode Constants
  // -------------------------------------------------------------------------
  localparam logic [2:0] ENC_ZERO_0B      = 3'd0;
  localparam logic [2:0] ENC_STAR_XOR_16B = 3'd1;
  localparam logic [2:0] ENC_TPL_XOR_16B  = 3'd2;
  localparam logic [2:0] ENC_STAR_XOR_32B = 3'd3;
  localparam logic [2:0] ENC_TPL_XOR_32B  = 3'd4;
  localparam logic [2:0] ENC_RAW_64B      = 3'd5;

  localparam logic [1:0] RAS_PERF         = 2'b00;

  // -------------------------------------------------------------------------
  // Helper Functions: Pure Bitwise / GF(2) Operations (Zero 64b Adders!)
  // -------------------------------------------------------------------------
  // Bit-inverted 64-bit word-rotated 256-bit mirror: H1 = ~rot64(H0)
  function automatic logic [255:0] ras_mirror_enc(input logic [255:0] h0);
    begin
      ras_mirror_enc = ~{h0[191:0], h0[255:192]};
    end
  endfunction

  // Exact inverse of ras_mirror_enc: un-rotate 64b right and bit-invert
  function automatic logic [255:0] ras_mirror_dec(input logic [255:0] h1);
    logic [255:0] inv;
    begin
      inv = ~h1;
      ras_mirror_dec = {inv[63:0], inv[255:64]};
    end
  endfunction

  // 16-bit window masks for TPL_XOR_16B:
  //   0: [15:0], 1: [31:16], 2: [47:32], 3: [63:48], 4: [25:10] (Sv48/16KB PTE PPN)
  function automatic logic [63:0] win16_mask(input logic [2:0] wsel);
    begin
      case (wsel)
        3'd0:    win16_mask = 64'h0000_0000_0000_FFFF;
        3'd1:    win16_mask = 64'h0000_0000_FFFF_0000;
        3'd2:    win16_mask = 64'h0000_FFFF_0000_0000;
        3'd3:    win16_mask = 64'hFFFF_0000_0000_0000;
        default: win16_mask = 64'h0000_0000_03FF_FC00; // [25:10] Sv48/16KB PTE PPN
      endcase
    end
  endfunction

  function automatic logic [15:0] win16_extract(input logic [63:0] v, input logic [2:0] wsel);
    begin
      case (wsel)
        3'd0:    win16_extract = v[15:0];
        3'd1:    win16_extract = v[31:16];
        3'd2:    win16_extract = v[47:32];
        3'd3:    win16_extract = v[63:48];
        default: win16_extract = v[25:10];
      endcase
    end
  endfunction

  function automatic logic [63:0] win16_place(input logic [15:0] s, input logic [2:0] wsel);
    begin
      case (wsel)
        3'd0:    win16_place = {48'd0, s};
        3'd1:    win16_place = {32'd0, s, 16'd0};
        3'd2:    win16_place = {16'd0, s, 32'd0};
        3'd3:    win16_place = {s, 48'd0};
        default: win16_place = {38'd0, s, 10'd0};
      endcase
    end
  endfunction

  // 24-bit window masks for STAR_XOR_32B:
  //   0: [23:0], 1: [31:8], 2: [47:24], 3: [63:40]
  function automatic logic [63:0] win24_mask(input logic [1:0] wsel);
    begin
      case (wsel)
        2'd0:    win24_mask = 64'h0000_0000_00FF_FFFF;
        2'd1:    win24_mask = 64'h0000_0000_FFFF_FF00;
        2'd2:    win24_mask = 64'h0000_FFFF_FF00_0000;
        default: win24_mask = 64'hFFFF_FF00_0000_0000;
      endcase
    end
  endfunction

  function automatic logic [23:0] win24_extract(input logic [63:0] v, input logic [1:0] wsel);
    begin
      case (wsel)
        2'd0:    win24_extract = v[23:0];
        2'd1:    win24_extract = v[31:8];
        2'd2:    win24_extract = v[47:24];
        default: win24_extract = v[63:40];
      endcase
    end
  endfunction

  function automatic logic [63:0] win24_place(input logic [23:0] s, input logic [1:0] wsel);
    begin
      case (wsel)
        2'd0:    win24_place = {40'd0, s};
        2'd1:    win24_place = {32'd0, s, 8'd0};
        2'd2:    win24_place = {16'd0, s, 24'd0};
        default: win24_place = {s, 40'd0};
      endcase
    end
  endfunction

  // 8-bit byte lane mask/extract/place for STAR_XOR_16B (pure constant mux, 0 shifters!)
  function automatic logic [63:0] byte8_mask(input logic [2:0] bpos);
    begin
      case (bpos)
        3'd0:    byte8_mask = 64'h0000_0000_0000_00FF;
        3'd1:    byte8_mask = 64'h0000_0000_0000_FF00;
        3'd2:    byte8_mask = 64'h0000_0000_00FF_0000;
        3'd3:    byte8_mask = 64'h0000_0000_FF00_0000;
        3'd4:    byte8_mask = 64'h0000_00FF_0000_0000;
        3'd5:    byte8_mask = 64'h0000_FF00_0000_0000;
        3'd6:    byte8_mask = 64'h00FF_0000_0000_0000;
        default: byte8_mask = 64'hFF00_0000_0000_0000;
      endcase
    end
  endfunction

  function automatic logic [7:0] byte8_extract(input logic [63:0] v, input logic [2:0] bpos);
    begin
      case (bpos)
        3'd0:    byte8_extract = v[7:0];
        3'd1:    byte8_extract = v[15:8];
        3'd2:    byte8_extract = v[23:16];
        3'd3:    byte8_extract = v[31:24];
        3'd4:    byte8_extract = v[39:32];
        3'd5:    byte8_extract = v[47:40];
        3'd6:    byte8_extract = v[55:48];
        default: byte8_extract = v[63:56];
      endcase
    end
  endfunction

  function automatic logic [63:0] byte8_place(input logic [7:0] b, input logic [2:0] bpos);
    begin
      case (bpos)
        3'd0:    byte8_place = {56'd0, b};
        3'd1:    byte8_place = {48'd0, b, 8'd0};
        3'd2:    byte8_place = {40'd0, b, 16'd0};
        3'd3:    byte8_place = {32'd0, b, 24'd0};
        3'd4:    byte8_place = {24'd0, b, 32'd0};
        3'd5:    byte8_place = {16'd0, b, 40'd0};
        3'd6:    byte8_place = {8'd0,  b, 48'd0};
        default: byte8_place = {b, 56'd0};
      endcase
    end
  endfunction

  // -------------------------------------------------------------------------
  // Immutable Domain-Private Template Registers (`T64[dom][0:3]`, `T512[dom][0:1]`)
  // Strictly write-once per domain epoch; zeroed atomically on domain flush.
  // -------------------------------------------------------------------------
  logic [3:0]   t64_valid_q  [0:NUM_DOMAINS-1];
  logic [63:0]  t64_val_q    [0:NUM_DOMAINS-1][0:3];
  logic [1:0]   t512_valid_q [0:NUM_DOMAINS-1];
  logic [511:0] t512_val_q   [0:NUM_DOMAINS-1][0:1];
  logic [7:0]   dom_epoch_q  [0:NUM_DOMAINS-1];

  logic t64_wr_live_c;
  logic t512_wr_live_c;

  always_comb begin : comb_tpl_wr_check
    t64_wr_live_c  = 1'b0;
    t512_wr_live_c = 1'b0;
    for (int unsigned d = 0; d < NUM_DOMAINS; d = d + 1) begin
      if (tpl64_wr_dom_i == DOM_W'(d)) begin
        t64_wr_live_c = t64_valid_q[d][tpl64_wr_idx_i];
      end
      if (tpl512_wr_dom_i == DOM_W'(d)) begin
        t512_wr_live_c = t512_valid_q[d][tpl512_wr_idx_i];
      end
    end
  end

  assign tpl_wr_reject_o = (tpl64_wr_valid_i && t64_wr_live_c) ||
                           (tpl512_wr_valid_i && t512_wr_live_c);

  always_ff @(posedge clk_i) begin : ff_tpl_store
    if (rst_i) begin
      for (int unsigned d = 0; d < NUM_DOMAINS; d = d + 1) begin
        t64_valid_q[d]  <= 4'd0;
        t512_valid_q[d] <= 2'd0;
        dom_epoch_q[d]  <= 8'd0;
        for (int unsigned k = 0; k < 4; k = k + 1) begin
          t64_val_q[d][k] <= 64'd0;
        end
        for (int unsigned m = 0; m < 2; m = m + 1) begin
          t512_val_q[d][m] <= 512'd0;
        end
      end
    end else begin
      // Write-once T64 install (blocked if slot is already valid unless mutated!)
      if (tpl64_wr_valid_i && !(dom_flush_valid_i && (dom_flush_id_i == tpl64_wr_dom_i))) begin
        for (int unsigned d = 0; d < NUM_DOMAINS; d = d + 1) begin
          if (tpl64_wr_dom_i == DOM_W'(d)) begin
`ifdef MOSAIC_MOXOR_MUTANT_MUTATE_LIVE_TPL
            t64_valid_q[d][tpl64_wr_idx_i] <= 1'b1;
            t64_val_q[d][tpl64_wr_idx_i]   <= tpl64_wr_data_i;
`else
            if (!t64_valid_q[d][tpl64_wr_idx_i]) begin
              t64_valid_q[d][tpl64_wr_idx_i] <= 1'b1;
              t64_val_q[d][tpl64_wr_idx_i]   <= tpl64_wr_data_i;
            end
`endif
          end
        end
      end

      // Write-once T512 install
      if (tpl512_wr_valid_i && !(dom_flush_valid_i && (dom_flush_id_i == tpl512_wr_dom_i))) begin
        for (int unsigned d = 0; d < NUM_DOMAINS; d = d + 1) begin
          if (tpl512_wr_dom_i == DOM_W'(d)) begin
`ifdef MOSAIC_MOXOR_MUTANT_MUTATE_LIVE_TPL
            t512_valid_q[d][tpl512_wr_idx_i] <= 1'b1;
            t512_val_q[d][tpl512_wr_idx_i]   <= tpl512_wr_data_i;
`else
            if (!t512_valid_q[d][tpl512_wr_idx_i]) begin
              t512_valid_q[d][tpl512_wr_idx_i] <= 1'b1;
              t512_val_q[d][tpl512_wr_idx_i]   <= tpl512_wr_data_i;
            end
`endif
          end
        end
      end

      // Atomic domain flush zeroes domain templates & advances domain epoch
      if (dom_flush_valid_i) begin
        for (int unsigned d = 0; d < NUM_DOMAINS; d = d + 1) begin
          if (dom_flush_id_i == DOM_W'(d)) begin
            t64_valid_q[d]  <= 4'd0;
            t512_valid_q[d] <= 2'd0;
            dom_epoch_q[d]  <= dom_epoch_q[d] + 8'd1;
            for (int unsigned k = 0; k < 4; k = k + 1) begin
              t64_val_q[d][k] <= 64'd0;
            end
            for (int unsigned m = 0; m < 2; m = m + 1) begin
              t512_val_q[d][m] <= 512'd0;
            end
          end
        end
      end
    end
  end

  // Export domain epochs & shadow T64 for OPT_LOCAL_TPL_LINK
  always_comb begin : comb_shadow_export
    dom_epoch_flat_o   = {(NUM_DOMAINS*8){1'b0}};
    shadow_t64_valid_o = 4'd0;
    shadow_t64_flat_o  = 256'd0;
    for (int unsigned d = 0; d < NUM_DOMAINS; d = d + 1) begin
      dom_epoch_flat_o[d*8 +: 8] = dom_epoch_q[d];
      if (shadow_dom_i == DOM_W'(d)) begin
        shadow_t64_valid_o = t64_valid_q[d];
        for (int unsigned k = 0; k < 4; k = k + 1) begin
          shadow_t64_flat_o[k*64 +: 64] = t64_val_q[d][k];
        end
      end
    end
  end

  // -------------------------------------------------------------------------
  // Domain-Isolated 16B-Quantum Ownership Tracker
  // Enforces strict partition when `strict_dom_iso_eff_c == 1` (each domain
  // owns a disjoint quantum partition or exclusive slot; never overwrites
  // another domain's live quantum).
  // -------------------------------------------------------------------------
  logic                       strict_dom_iso_eff_c;
  logic [QUANTA_PER_SET-1:0]  q_used_q;
  logic [DOM_W-1:0]           q_owner_q [0:QUANTA_PER_SET-1];
  logic                       q_alloc_conflict_c;

  assign strict_dom_iso_eff_c = STRICT_DOM_ISO && strict_dom_iso_i;

  always_comb begin : comb_q_check
    logic slot_used_v;
    logic [DOM_W-1:0] slot_owner_v;
    slot_used_v  = 1'b0;
    slot_owner_v = {DOM_W{1'b0}};
    for (int unsigned q = 0; q < QUANTA_PER_SET; q = q + 1) begin
      if (q_alloc_idx_i == QIDX_W'(q)) begin
        slot_used_v  = q_used_q[q];
        slot_owner_v = q_owner_q[q];
      end
    end

`ifdef MOSAIC_MOXOR_MUTANT_CROSS_DOM_QUANTUM
    // Negative-control mutant: allows cross-domain quantum takeover!
    q_alloc_conflict_c = 1'b0;
`else
    // Conflict if slot is currently occupied (always exclusive!) OR if strict
    // static domain partitioning forbids domain mismatch on slot ownership.
    q_alloc_conflict_c = slot_used_v ||
                         (strict_dom_iso_eff_c && (NUM_DOMAINS > 1) &&
                          (QUANTA_PER_SET >= NUM_DOMAINS) &&
                          (q_alloc_idx_i[DOM_W-1:0] != q_alloc_dom_i));
`endif
    /* verilator lint_off UNUSEDSIGNAL */
    if (slot_owner_v == {DOM_W{1'b0}}) begin
      // Keep slot_owner_v visibly referenced for lint cleanliness
    end
    /* verilator lint_on UNUSEDSIGNAL */
  end

  assign q_alloc_ok_o      = q_alloc_valid_i && !q_alloc_conflict_c;
  assign q_dom_iso_fault_o = q_alloc_valid_i && q_alloc_conflict_c;

  always_ff @(posedge clk_i) begin : ff_q_owner
    if (rst_i) begin
      q_used_q <= {QUANTA_PER_SET{1'b0}};
      for (int unsigned q = 0; q < QUANTA_PER_SET; q = q + 1) begin
        q_owner_q[q] <= {DOM_W{1'b0}};
      end
    end else begin
      if (q_free_valid_i) begin
        q_used_q[q_free_idx_i] <= 1'b0;
      end
      if (dom_flush_valid_i) begin
        for (int unsigned q = 0; q < QUANTA_PER_SET; q = q + 1) begin
          if (q_used_q[q] && (q_owner_q[q] == dom_flush_id_i)) begin
            q_used_q[q] <= 1'b0;
          end
        end
      end
      if (q_alloc_valid_i && !q_alloc_conflict_c) begin
        q_used_q[q_alloc_idx_i]  <= 1'b1;
        q_owner_q[q_alloc_idx_i] <= q_alloc_dom_i;
      end
    end
  end

  assign q_used_mask_o = q_used_q;
  always_comb begin : comb_q_owner_flat
    q_owner_dom_flat_o = {(QUANTA_PER_SET*DOM_W){1'b0}};
    for (int unsigned q = 0; q < QUANTA_PER_SET; q = q + 1) begin
      q_owner_dom_flat_o[q*DOM_W +: DOM_W] = q_owner_q[q];
    end
  end

  // -------------------------------------------------------------------------
  // Combinational MoXOR Encoder (Zero 64-bit Carry Adders!)
  // Selects domain-private templates strictly indexed by `enc_dom_i`.
  // -------------------------------------------------------------------------
  logic [3:0]   enc_t64_v_c;
  logic [63:0]  enc_t64_c  [0:3];
  logic [1:0]   enc_t512_v_c;
  logic [511:0] enc_t512_c [0:1];

  always_comb begin : comb_enc_tpl_mux
    enc_t64_v_c  = 4'd0;
    enc_t512_v_c = 2'd0;
    for (int unsigned k = 0; k < 4; k = k + 1) enc_t64_c[k]  = 64'd0;
    for (int unsigned m = 0; m < 2; m = m + 1) enc_t512_c[m] = 512'd0;
    for (int unsigned d = 0; d < NUM_DOMAINS; d = d + 1) begin
      if (enc_dom_i == DOM_W'(d)) begin
        enc_t64_v_c  = t64_valid_q[d];
        enc_t512_v_c = t512_valid_q[d];
        for (int unsigned k = 0; k < 4; k = k + 1) enc_t64_c[k]  = t64_val_q[d][k];
        for (int unsigned m = 0; m < 2; m = m + 1) enc_t512_c[m] = t512_val_q[d][m];
      end
    end
  end

  logic [63:0]  enc_w_c      [0:7];
  logic [63:0]  enc_star_d_c [1:7];
  logic         enc_is_zero_c;

  logic         star16_ok_c;
  logic [2:0]   star16_bpos_c;
  logic [127:0] star16_q0_c;

  logic         tpl16_ok_c;
  logic [1:0]   tpl16_tidx_c;
  logic [2:0]   tpl16_wsel_c;
  logic [127:0] tpl16_q0_c;

  logic         star32_ok_c;
  logic [1:0]   star32_wsel_c;
  logic [255:0] star32_h0_c;

  logic         tpl32_w_ok_c;
  logic [1:0]   tpl32_w_tidx_c;
  logic         tpl32_w_hi_c;
  logic [255:0] tpl32_w_h0_c;

  logic         tpl32_sp_ok_c;
  logic         tpl32_sp_idx_c;
  logic [255:0] tpl32_sp_h0_c;

  always_comb begin : comb_enc_words
    for (int unsigned i = 0; i < 8; i = i + 1) begin
      enc_w_c[i] = enc_line_i[i*64 +: 64];
    end
    for (int unsigned i = 1; i < 8; i = i + 1) begin
      enc_star_d_c[i] = enc_w_c[i] ^ enc_w_c[0];
    end
    enc_is_zero_c = (enc_line_i == 512'd0);
  end

  // 1. STAR_XOR_16B (125b <= 128b: W0 + 3b bpos + 7x8b XOR + 2b hdr)
  always_comb begin : comb_enc_star16
    logic        all_fit;
    logic [63:0] inv_m;
    all_fit       = 1'b0;
    inv_m         = 64'd0;
    star16_ok_c   = 1'b0;
    star16_bpos_c = 3'd0;
    star16_q0_c   = 128'd0;

    for (int unsigned bp = 0; bp < 8; bp = bp + 1) begin
      inv_m   = ~byte8_mask(3'(bp));
      all_fit = 1'b1;
      for (int unsigned i = 1; i < 8; i = i + 1) begin
        if ((enc_star_d_c[i] & inv_m) != 64'd0) begin
          all_fit = 1'b0;
        end
      end
      if (all_fit && !star16_ok_c) begin
        star16_ok_c   = 1'b1;
        star16_bpos_c = 3'(bp);
      end
    end

    if (star16_ok_c) begin
      star16_q0_c[63:0] = enc_w_c[0];
      for (int unsigned i = 1; i < 8; i = i + 1) begin
        star16_q0_c[64 + (i - 1)*8 +: 8] = byte8_extract(enc_star_d_c[i], star16_bpos_c);
      end
      star16_q0_c[122:120] = star16_bpos_c;
      star16_q0_c[124:123] = 2'b01;
      star16_q0_c[127:125] = 3'b000;
    end
  end

  // 2. TPL_XOR_16B (8x16b = 128b against domain-private T64[0:3])
  always_comb begin : comb_enc_tpl16
    logic        all_fit;
    logic [63:0] inv_m;
    all_fit      = 1'b0;
    inv_m        = 64'd0;
    tpl16_ok_c   = 1'b0;
    tpl16_tidx_c = 2'd0;
    tpl16_wsel_c = 3'd0;
    tpl16_q0_c   = 128'd0;

    for (int unsigned t = 0; t < 4; t = t + 1) begin
      for (int unsigned ws = 0; ws < 5; ws = ws + 1) begin
        inv_m   = ~win16_mask(3'(ws));
        all_fit = enc_t64_v_c[t];
        for (int unsigned i = 0; i < 8; i = i + 1) begin
          if (((enc_w_c[i] ^ enc_t64_c[t]) & inv_m) != 64'd0) begin
            all_fit = 1'b0;
          end
        end
        if (all_fit && !tpl16_ok_c) begin
          tpl16_ok_c   = 1'b1;
          tpl16_tidx_c = 2'(t);
          tpl16_wsel_c = 3'(ws);
        end
      end
    end

    if (tpl16_ok_c) begin
      for (int unsigned i = 0; i < 8; i = i + 1) begin
        tpl16_q0_c[i*16 +: 16] = win16_extract(enc_w_c[i] ^ enc_t64_c[tpl16_tidx_c], tpl16_wsel_c);
      end
    end
  end

  // 3. STAR_XOR_32B (W0 + 7x24b = 232b <= 256b)
  always_comb begin : comb_enc_star32
    logic        all_fit;
    logic [63:0] inv_m;
    all_fit       = 1'b0;
    inv_m         = 64'd0;
    star32_ok_c   = 1'b0;
    star32_wsel_c = 2'd0;
    star32_h0_c   = 256'd0;

    for (int unsigned ws = 0; ws < 4; ws = ws + 1) begin
      inv_m   = ~win24_mask(2'(ws));
      all_fit = 1'b1;
      for (int unsigned i = 1; i < 8; i = i + 1) begin
        if ((enc_star_d_c[i] & inv_m) != 64'd0) begin
          all_fit = 1'b0;
        end
      end
      if (all_fit && !star32_ok_c) begin
        star32_ok_c   = 1'b1;
        star32_wsel_c = 2'(ws);
      end
    end

    if (star32_ok_c) begin
      star32_h0_c[63:0] = enc_w_c[0];
      for (int unsigned i = 1; i < 8; i = i + 1) begin
        star32_h0_c[64 + (i - 1)*24 +: 24] = win24_extract(enc_star_d_c[i], star32_wsel_c);
      end
    end
  end

  // 4a. TPL_XOR_32B submode 0: 8x32b residuals vs T64[0:3]
  always_comb begin : comb_enc_tpl32_w
    logic        lo_fit;
    logic        hi_fit;
    logic [63:0] r;
    lo_fit         = 1'b0;
    hi_fit         = 1'b0;
    r              = 64'd0;
    tpl32_w_ok_c   = 1'b0;
    tpl32_w_tidx_c = 2'd0;
    tpl32_w_hi_c   = 1'b0;
    tpl32_w_h0_c   = 256'd0;

    for (int unsigned t = 0; t < 4; t = t + 1) begin
      lo_fit = enc_t64_v_c[t];
      hi_fit = enc_t64_v_c[t];
      for (int unsigned i = 0; i < 8; i = i + 1) begin
        r = enc_w_c[i] ^ enc_t64_c[t];
        if (r[63:32] != 32'd0) lo_fit = 1'b0;
        if (r[31:0]  != 32'd0) hi_fit = 1'b0;
      end
      if (lo_fit && !tpl32_w_ok_c) begin
        tpl32_w_ok_c   = 1'b1;
        tpl32_w_tidx_c = 2'(t);
        tpl32_w_hi_c   = 1'b0;
      end else if (hi_fit && !tpl32_w_ok_c) begin
        tpl32_w_ok_c   = 1'b1;
        tpl32_w_tidx_c = 2'(t);
        tpl32_w_hi_c   = 1'b1;
      end
    end

    if (tpl32_w_ok_c) begin
      for (int unsigned i = 0; i < 8; i = i + 1) begin
        r = enc_w_c[i] ^ enc_t64_c[tpl32_w_tidx_c];
        tpl32_w_h0_c[i*32 +: 32] = tpl32_w_hi_c ? r[63:32] : r[31:0];
      end
    end
  end

  // 4b. TPL_XOR_32B submode 1: Sparse-3W vs T512[0:1] (3x8b one-hot + 3x64b = 216b <= 256b)
  function automatic logic [7:0] first_one8(input logic [7:0] v);
    logic [7:0] res;
    logic       seen;
    begin
      res  = 8'd0;
      seen = 1'b0;
      for (int unsigned i = 0; i < 8; i = i + 1) begin
        if (v[i] && !seen) begin
          res[i] = 1'b1;
          seen   = 1'b1;
        end
      end
      first_one8 = res;
    end
  endfunction

  always_comb begin : comb_enc_tpl32_sp
    logic [7:0]  nz;
    logic [7:0]  oh0;
    logic [7:0]  rem1;
    logic [7:0]  oh1;
    logic [7:0]  rem2;
    logic [7:0]  oh2;
    logic        overflow;
    logic [63:0] r_arr [0:7];
    logic [63:0] slot_val [0:2];

    nz             = 8'd0;
    oh0            = 8'd0;
    rem1           = 8'd0;
    oh1            = 8'd0;
    rem2           = 8'd0;
    oh2            = 8'd0;
    overflow       = 1'b0;
    for (int unsigned i = 0; i < 8; i = i + 1) r_arr[i] = 64'd0;
    slot_val[0]    = 64'd0;
    slot_val[1]    = 64'd0;
    slot_val[2]    = 64'd0;
    tpl32_sp_ok_c  = 1'b0;
    tpl32_sp_idx_c = 1'b0;
    tpl32_sp_h0_c  = 256'd0;

    for (int unsigned m = 0; m < 2; m = m + 1) begin
      for (int unsigned i = 0; i < 8; i = i + 1) begin
        r_arr[i] = enc_w_c[i] ^ enc_t512_c[m][i*64 +: 64];
        nz[i]    = (r_arr[i] != 64'd0);
      end
      oh0      = first_one8(nz);
      rem1     = nz & ~oh0;
      oh1      = first_one8(rem1);
      rem2     = rem1 & ~oh1;
      oh2      = first_one8(rem2);
      overflow = |(rem2 & ~oh2);

      slot_val[0] = 64'd0;
      slot_val[1] = 64'd0;
      slot_val[2] = 64'd0;
      for (int unsigned i = 0; i < 8; i = i + 1) begin
        if (oh0[i]) slot_val[0] = slot_val[0] | r_arr[i];
        if (oh1[i]) slot_val[1] = slot_val[1] | r_arr[i];
        if (oh2[i]) slot_val[2] = slot_val[2] | r_arr[i];
      end

      if (enc_t512_v_c[m] && !overflow && !tpl32_sp_ok_c) begin
        tpl32_sp_ok_c          = 1'b1;
        tpl32_sp_idx_c         = m[0];
        tpl32_sp_h0_c[63:0]    = slot_val[0];
        tpl32_sp_h0_c[127:64]  = slot_val[1];
        tpl32_sp_h0_c[191:128] = slot_val[2];
        tpl32_sp_h0_c[199:192] = oh0;
        tpl32_sp_h0_c[207:200] = oh1;
        tpl32_sp_h0_c[215:208] = oh2;
      end
    end
  end

  // Priority selection (minimum active 16B quanta first)
  always_comb begin : comb_moxor_encode
    logic         ras_en_v;
    logic [255:0] h0_payload;

    ras_en_v           = (ras_mode_i != RAS_PERF);
    enc_mode_o         = ENC_RAW_64B;
    enc_meta_o         = 5'd0;
    enc_quanta_cnt_o   = 3'd4;
    enc_q_ce_mask_o    = 4'b1111;
    enc_link_beats_o   = 4'd8;
    enc_ras_mirrored_o = 1'b0;
    enc_buddy_mirror_o = 1'b0;
    h0_payload         = 256'd0;
    enc_stored_line_o  = enc_line_i;

    if (enc_valid_i) begin
      if (enc_is_zero_c) begin
        enc_mode_o         = ENC_ZERO_0B;
        enc_meta_o         = 5'd0;
        enc_quanta_cnt_o   = 3'd0;
        enc_q_ce_mask_o    = 4'b0000;
        enc_link_beats_o   = opt_local_tpl_en_i ? 4'd1 : 4'd8;
        enc_ras_mirrored_o = 1'b0;
        enc_stored_line_o  = 512'd0;
      end else if (star16_ok_c) begin
        enc_mode_o         = ENC_STAR_XOR_16B;
        enc_meta_o         = {2'b00, star16_bpos_c};
        h0_payload         = {128'd0, star16_q0_c};
        enc_ras_mirrored_o = ras_en_v;
        enc_quanta_cnt_o   = ras_en_v ? 3'd4 : 3'd1;
        enc_q_ce_mask_o    = ras_en_v ? 4'b1111 : 4'b0001;
        enc_link_beats_o   = opt_local_tpl_en_i ? 4'd2 : 4'd8;
        enc_stored_line_o  = ras_en_v ? {ras_mirror_enc(h0_payload), h0_payload}
                                      : {256'd0, h0_payload};
      end else if (tpl16_ok_c) begin
        enc_mode_o         = ENC_TPL_XOR_16B;
        enc_meta_o         = {tpl16_wsel_c, tpl16_tidx_c};
        h0_payload         = {128'd0, tpl16_q0_c};
        enc_ras_mirrored_o = ras_en_v;
        enc_quanta_cnt_o   = ras_en_v ? 3'd4 : 3'd1;
        enc_q_ce_mask_o    = ras_en_v ? 4'b1111 : 4'b0001;
        enc_link_beats_o   = opt_local_tpl_en_i ? 4'd2 : 4'd8;
        enc_stored_line_o  = ras_en_v ? {ras_mirror_enc(h0_payload), h0_payload}
                                      : {256'd0, h0_payload};
      end else if (star32_ok_c) begin
        enc_mode_o         = ENC_STAR_XOR_32B;
        enc_meta_o         = {3'b000, star32_wsel_c};
        h0_payload         = star32_h0_c;
        enc_ras_mirrored_o = ras_en_v;
        enc_quanta_cnt_o   = ras_en_v ? 3'd4 : 3'd2;
        enc_q_ce_mask_o    = ras_en_v ? 4'b1111 : 4'b0011;
        enc_link_beats_o   = opt_local_tpl_en_i ? 4'd4 : 4'd8;
        enc_stored_line_o  = ras_en_v ? {ras_mirror_enc(h0_payload), h0_payload}
                                      : {256'd0, h0_payload};
      end else if (tpl32_w_ok_c) begin
        enc_mode_o         = ENC_TPL_XOR_32B;
        enc_meta_o         = {1'b0, 1'b0, tpl32_w_hi_c, tpl32_w_tidx_c};
        h0_payload         = tpl32_w_h0_c;
        enc_ras_mirrored_o = ras_en_v;
        enc_quanta_cnt_o   = ras_en_v ? 3'd4 : 3'd2;
        enc_q_ce_mask_o    = ras_en_v ? 4'b1111 : 4'b0011;
        enc_link_beats_o   = opt_local_tpl_en_i ? 4'd4 : 4'd8;
        enc_stored_line_o  = ras_en_v ? {ras_mirror_enc(h0_payload), h0_payload}
                                      : {256'd0, h0_payload};
      end else if (tpl32_sp_ok_c) begin
        enc_mode_o         = ENC_TPL_XOR_32B;
        enc_meta_o         = {1'b1, 3'b000, tpl32_sp_idx_c};
        h0_payload         = tpl32_sp_h0_c;
        enc_ras_mirrored_o = ras_en_v;
        enc_quanta_cnt_o   = ras_en_v ? 3'd4 : 3'd2;
        enc_q_ce_mask_o    = ras_en_v ? 4'b1111 : 4'b0011;
        enc_link_beats_o   = opt_local_tpl_en_i ? 4'd4 : 4'd8;
        enc_stored_line_o  = ras_en_v ? {ras_mirror_enc(h0_payload), h0_payload}
                                      : {256'd0, h0_payload};
      end else begin
        enc_mode_o         = ENC_RAW_64B;
        enc_meta_o         = 5'd0;
        enc_quanta_cnt_o   = 3'd4;
        enc_q_ce_mask_o    = 4'b1111;
        enc_link_beats_o   = 4'd8;
        enc_ras_mirrored_o = 1'b0;
        enc_buddy_mirror_o = ras_en_v && enc_dirty_i;
        enc_stored_line_o  = enc_line_i;
      end
    end
  end

  // -------------------------------------------------------------------------
  // MoXOR + MoXOR-RAS Decoder (1-Gate XOR + 0-Cycle Mirror Failover + Const Lat)
  // -------------------------------------------------------------------------
  logic [63:0]  dec_t64_c  [0:3];
  logic [511:0] dec_t512_c [0:1];

  always_comb begin : comb_dec_tpl_mux
    for (int unsigned k = 0; k < 4; k = k + 1) dec_t64_c[k]  = 64'd0;
    for (int unsigned m = 0; m < 2; m = m + 1) dec_t512_c[m] = 512'd0;
    for (int unsigned d = 0; d < NUM_DOMAINS; d = d + 1) begin
      if (dec_dom_i == DOM_W'(d)) begin
        for (int unsigned k = 0; k < 4; k = k + 1) dec_t64_c[k]  = t64_val_q[d][k];
        for (int unsigned m = 0; m < 2; m = m + 1) dec_t512_c[m] = t512_val_q[d][m];
      end
    end
  end

  logic [511:0] dec_line_comb_c;
  logic [3:0]   dec_beats_comb_c;
  logic         dec_healed_comb_c;
  logic         dec_scrub_comb_c;
  logic         dec_refetch_comb_c;
  logic         dec_uncorr_comb_c;

  always_comb begin : comb_moxor_decode
    logic [255:0] h0_raw;
    logic [255:0] h1_raw;
    logic [255:0] h1_unrot;
    logic [255:0] h0_eff;
    logic [511:0] raw_eff;
    logic         is_comp_le32;
    logic         mirror_mismatch;
    logic [2:0]   star_bpos;
    logic [63:0]  w0_v;
    logic [7:0]   dbyte;
    logic [1:0]   tidx_v;
    logic [2:0]   wsel_v;
    logic [63:0]  base_v;
    logic [15:0]  r16;
    logic [1:0]   wsel24_v;
    logic [23:0]  d24;
    logic         hi_v;
    logic [31:0]  r32;
    logic         t512_idx_v;
    logic [7:0]   sp_oh0;
    logic [7:0]   sp_oh1;
    logic [7:0]   sp_oh2;
    logic [63:0]  slot_val [0:2];
    logic [511:0] base512;
    logic [63:0]  delta_w;

    h0_raw       = dec_stored_line_i[255:0];
    h1_raw       = dec_stored_line_i[511:256];
    h1_unrot     = ras_mirror_dec(h1_raw);
    is_comp_le32 = (dec_mode_i == ENC_STAR_XOR_16B) ||
                   (dec_mode_i == ENC_TPL_XOR_16B)  ||
                   (dec_mode_i == ENC_STAR_XOR_32B) ||
                   (dec_mode_i == ENC_TPL_XOR_32B);
    mirror_mismatch = dec_ras_mirrored_i && is_comp_le32 && (h0_raw != h1_unrot);

    dec_line_comb_c    = 512'd0;
    dec_beats_comb_c   = 4'd8;
    dec_healed_comb_c  = 1'b0;
    dec_scrub_comb_c   = 1'b0;
    dec_refetch_comb_c = 1'b0;
    dec_uncorr_comb_c  = 1'b0;
    star_bpos          = 3'd0;
    w0_v               = 64'd0;
    dbyte              = 8'd0;
    tidx_v             = 2'd0;
    wsel_v             = 3'd0;
    base_v             = 64'd0;
    r16                = 16'd0;
    wsel24_v           = 2'd0;
    d24                = 24'd0;
    hi_v               = 1'b0;
    r32                = 32'd0;
    t512_idx_v         = 1'b0;
    sp_oh0             = 8'd0;
    sp_oh1             = 8'd0;
    sp_oh2             = 8'd0;
    slot_val[0]        = 64'd0;
    slot_val[1]        = 64'd0;
    slot_val[2]        = 64'd0;
    base512            = 512'd0;
    delta_w            = 64'd0;

    // Select healed H0 payload for <=32B modes under MoXOR-RAS
    h0_eff = h0_raw;
    if (is_comp_le32 && dec_ras_mirrored_i) begin
      if (dec_h0_dbe_i && !dec_h1_dbe_i) begin
`ifdef MOSAIC_MOXOR_MUTANT_RAS_NO_MIRROR_FAILOVER
        // Negative-control mutant: fails to switch to H1 mirror on H0 DBE!
        h0_eff            = h0_raw;
        dec_healed_comb_c = 1'b0;
        dec_uncorr_comb_c = 1'b1;
`else
        h0_eff            = h1_unrot;
        dec_healed_comb_c = 1'b1;
        dec_scrub_comb_c  = 1'b1;
`endif
      end else if (!dec_h0_dbe_i && dec_h1_dbe_i) begin
        // H0 healthy, H1 corrupted: serve H0 cleanly and scrub H1
        h0_eff            = h0_raw;
        dec_healed_comb_c = 1'b1;
        dec_scrub_comb_c  = 1'b1;
      end else if (dec_h0_dbe_i && dec_h1_dbe_i) begin
        if (!dec_dirty_i) begin
          dec_refetch_comb_c = 1'b1;
        end else begin
          dec_uncorr_comb_c  = 1'b1;
        end
      end else if (mirror_mismatch) begin
        // Silent multi-bit corruption escaping SECDED in one half:
        // clean lines safely refetch; dirty lines flag uncorrectable fault
        if (!dec_dirty_i) begin
          dec_refetch_comb_c = 1'b1;
        end else begin
          dec_uncorr_comb_c  = 1'b1;
        end
      end
    end else if (is_comp_le32 && dec_h0_dbe_i) begin
      // Unmirrored compressed line with DBE
      if (!dec_dirty_i) begin
        dec_refetch_comb_c = 1'b1;
      end else begin
        dec_uncorr_comb_c  = 1'b1;
      end
    end

    // Select effective 512b image for RAW_64B mode
    raw_eff = dec_stored_line_i;
    if ((dec_mode_i == ENC_RAW_64B) && (dec_h0_dbe_i || dec_h1_dbe_i)) begin
      if (!dec_dirty_i) begin
        dec_refetch_comb_c = 1'b1;
      end else if (dec_buddy_valid_i) begin
        raw_eff           = dec_buddy_line_i;
        dec_healed_comb_c = 1'b1;
        dec_scrub_comb_c  = 1'b1;
      end else begin
        dec_uncorr_comb_c = 1'b1;
      end
    end

    // Pure 1-Gate XOR Decompression
    case (dec_mode_i)
      ENC_ZERO_0B: begin
        dec_line_comb_c  = 512'd0;
        dec_beats_comb_c = opt_local_tpl_en_i ? 4'd1 : 4'd8;
      end

      ENC_STAR_XOR_16B: begin
        w0_v = h0_eff[63:0];
`ifdef MOSAIC_MOXOR_MUTANT_WRONG_BYTE_LANE
        // Negative-control mutant: corrupts byte-lane index!
        star_bpos = h0_eff[122:120] ^ 3'd1;
`else
        star_bpos = h0_eff[122:120];
`endif
        dec_line_comb_c[63:0] = w0_v;
        for (int unsigned i = 1; i < 8; i = i + 1) begin
          dbyte = h0_eff[64 + (i - 1)*8 +: 8];
          dec_line_comb_c[i*64 +: 64] = w0_v ^ byte8_place(dbyte, star_bpos);
        end
        dec_beats_comb_c = opt_local_tpl_en_i ? 4'd2 : 4'd8;
      end

      ENC_TPL_XOR_16B: begin
        tidx_v = dec_meta_i[1:0];
        wsel_v = dec_meta_i[4:2];
        base_v = dec_t64_c[tidx_v];
        for (int unsigned i = 0; i < 8; i = i + 1) begin
          r16 = h0_eff[i*16 +: 16];
          dec_line_comb_c[i*64 +: 64] = base_v ^ win16_place(r16, wsel_v);
        end
        dec_beats_comb_c = opt_local_tpl_en_i ? 4'd2 : 4'd8;
      end

      ENC_STAR_XOR_32B: begin
        w0_v     = h0_eff[63:0];
        wsel24_v = dec_meta_i[1:0];
        dec_line_comb_c[63:0] = w0_v;
        for (int unsigned i = 1; i < 8; i = i + 1) begin
          d24 = h0_eff[64 + (i - 1)*24 +: 24];
          dec_line_comb_c[i*64 +: 64] = w0_v ^ win24_place(d24, wsel24_v);
        end
        dec_beats_comb_c = opt_local_tpl_en_i ? 4'd4 : 4'd8;
      end

      ENC_TPL_XOR_32B: begin
        if (!dec_meta_i[4]) begin
          // Submode 0: 8x32b residuals vs T64
          tidx_v = dec_meta_i[1:0];
          hi_v   = dec_meta_i[2];
          base_v = dec_t64_c[tidx_v];
          for (int unsigned i = 0; i < 8; i = i + 1) begin
            r32 = h0_eff[i*32 +: 32];
            dec_line_comb_c[i*64 +: 64] = base_v ^ (hi_v ? {r32, 32'd0} : {32'd0, r32});
          end
        end else begin
          // Submode 1: Sparse-3W vs T512 (parallel one-hot AND-OR decode, 0 adders!)
          t512_idx_v  = dec_meta_i[0];
          base512     = dec_t512_c[t512_idx_v];
          slot_val[0] = h0_eff[63:0];
          slot_val[1] = h0_eff[127:64];
          slot_val[2] = h0_eff[191:128];
          sp_oh0      = h0_eff[199:192];
          sp_oh1      = h0_eff[207:200];
          sp_oh2      = h0_eff[215:208];
          for (int unsigned i = 0; i < 8; i = i + 1) begin
            delta_w = (sp_oh0[i] ? slot_val[0] : 64'd0) |
                      (sp_oh1[i] ? slot_val[1] : 64'd0) |
                      (sp_oh2[i] ? slot_val[2] : 64'd0);
            dec_line_comb_c[i*64 +: 64] = base512[i*64 +: 64] ^ delta_w;
          end
        end
        dec_beats_comb_c = opt_local_tpl_en_i ? 4'd4 : 4'd8;
      end

      default: begin
        dec_line_comb_c  = raw_eff;
        dec_beats_comb_c = 4'd8;
      end
    endcase
  end

  // -------------------------------------------------------------------------
  // Constant-Latency Output Pipeline (Eliminates Decompression Timing Leaks!)
  // -------------------------------------------------------------------------
  logic             dec_valid_q;
  logic [DOM_W-1:0] dec_dom_q;
  logic [511:0]     dec_line_q;
  logic [3:0]       dec_beats_q;
  logic             dec_healed_q;
  logic             dec_scrub_q;
  logic             dec_refetch_q;
  logic             dec_uncorr_q;

  always_ff @(posedge clk_i) begin : ff_dec_pipe
    if (rst_i) begin
      dec_valid_q   <= 1'b0;
      dec_dom_q     <= {DOM_W{1'b0}};
      dec_line_q    <= 512'd0;
      dec_beats_q   <= 4'd8;
      dec_healed_q  <= 1'b0;
      dec_scrub_q   <= 1'b0;
      dec_refetch_q <= 1'b0;
      dec_uncorr_q  <= 1'b0;
    end else begin
      dec_valid_q   <= dec_valid_i;
      dec_dom_q     <= dec_dom_i;
      dec_line_q    <= dec_line_comb_c;
      dec_beats_q   <= dec_beats_comb_c;
      dec_healed_q  <= dec_valid_i && dec_healed_comb_c;
      dec_scrub_q   <= dec_valid_i && dec_scrub_comb_c;
      dec_refetch_q <= dec_valid_i && dec_refetch_comb_c;
      dec_uncorr_q  <= dec_valid_i && dec_uncorr_comb_c;
    end
  end

  logic const_lat_eff_c;
  assign const_lat_eff_c = CONST_LAT_EN && const_lat_en_i;

`ifdef MOSAIC_MOXOR_MUTANT_VAR_LAT_LEAK
  // Negative-control mutant: leaks secret compressibility via 0-cycle fast-path
  // on ZERO_0B / 16B lines even when constant-latency isolation is enabled!
  logic fast_leak_c;
  assign fast_leak_c         = dec_valid_i && (dec_mode_i <= ENC_TPL_XOR_16B);
  assign dec_valid_o         = fast_leak_c ? 1'b1               : dec_valid_q;
  assign dec_dom_o           = fast_leak_c ? dec_dom_i          : dec_dom_q;
  assign dec_line_o          = fast_leak_c ? dec_line_comb_c    : dec_line_q;
  assign dec_link_beats_o    = fast_leak_c ? dec_beats_comb_c   : dec_beats_q;
  assign dec_ras_healed_o    = fast_leak_c ? dec_healed_comb_c  : dec_healed_q;
  assign dec_ras_scrub_req_o = fast_leak_c ? dec_scrub_comb_c   : dec_scrub_q;
  assign dec_ras_refetch_o   = fast_leak_c ? dec_refetch_comb_c : dec_refetch_q;
  assign dec_ras_uncorr_o    = fast_leak_c ? dec_uncorr_comb_c  : dec_uncorr_q;
`else
  assign dec_valid_o         = const_lat_eff_c ? dec_valid_q   : dec_valid_i;
  assign dec_dom_o           = const_lat_eff_c ? dec_dom_q     : dec_dom_i;
  assign dec_line_o          = const_lat_eff_c ? dec_line_q    : dec_line_comb_c;
  assign dec_link_beats_o    = const_lat_eff_c ? dec_beats_q   : dec_beats_comb_c;
  assign dec_ras_healed_o    = const_lat_eff_c ? dec_healed_q  : (dec_valid_i && dec_healed_comb_c);
  assign dec_ras_scrub_req_o = const_lat_eff_c ? dec_scrub_q   : (dec_valid_i && dec_scrub_comb_c);
  assign dec_ras_refetch_o   = const_lat_eff_c ? dec_refetch_q : (dec_valid_i && dec_refetch_comb_c);
  assign dec_ras_uncorr_o    = const_lat_eff_c ? dec_uncorr_q  : (dec_valid_i && dec_uncorr_comb_c);
`endif

`ifdef FORMAL
  always_comb begin : comb_formal_obs
    f_t64_valid_flat_o  = {(NUM_DOMAINS*4){1'b0}};
    f_t512_valid_flat_o = {(NUM_DOMAINS*2){1'b0}};
    for (int unsigned d = 0; d < NUM_DOMAINS; d = d + 1) begin
      f_t64_valid_flat_o[d*4 +: 4]  = t64_valid_q[d];
      f_t512_valid_flat_o[d*2 +: 2] = t512_valid_q[d];
    end
    f_t512_dom0_flat_o = {t512_val_q[0][1], t512_val_q[0][0]};
  end
`endif

endmodule : mosaic_l2_xor_comp

`default_nettype wire
`endif // MOSAIC_L2_XOR_COMP_SV_
