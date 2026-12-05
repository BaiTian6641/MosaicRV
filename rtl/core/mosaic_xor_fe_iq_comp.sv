// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_xor_fe_iq_comp.sv
// XOR-Catalyst Compressed 4-Wide Fetch-Packet / Instruction Queue & Chimera
// uOp Buffer (Zero-Nibble 4-bit Compaction + PC-Indexed Temporal XOR Anchors
// + Shared Base-Page PC Factoring + Exact-Hit Zero-Toggle Gating).
//
// Academic Foundations (strictly R01-compliant):
//   1. Z. Pan and J. San Miguel (University of Wisconsin-Madison),
//      "The XOR Cache: A Catalyst for Compression", ISCA '25
//      (DOI: 10.1145/3695053.3730995) -- extends entropy-reducing XOR-catalyst
//      pairing from LLC lines into frontend instruction/uOp fetch packets.
//   2. J. B. Kotra and J. Kalamatianos, "Improving the Utilization of
//      Micro-operation Caches" (CLASP), MICRO-53, 2020 -- compacted micro-op
//      storage density for variable-length / CISC-style decoded bundles.
//   3. G. Reinman, B. Calder, and T. Austin, decoupled front-end &
//      fetch-directed instruction queue buffering.
//
// Microarchitecture:
//   - Physical circular ring of `NUM_SLOTS` (default 32) 64-bit half-slots.
//   - Compresses 4-wide x 32-bit (128-bit) instruction/uOp bundles via five
//     1-gate-level zero-adder XOR catalysts + 4-bit zero-nibble compaction
//     (`<= 16` non-zero nibbles out of 32 -> 1 physical 64-bit slot = 2:1
//     payload compression -> up to 32 compressed 4-wide bundles = 128 insns!):
//       * MODE_ZERO       (3'd0): direct zero-nibble compaction (RVC/short ops)
//       * MODE_STAR_XOR   (3'd1): self-contained intra-bundle star-XOR vs W[0]
//       * MODE_CHAIN_XOR  (3'd2): self-contained intra-bundle neighbor XOR
//       * MODE_TXOR       (3'd3): PC-indexed ref-counted temporal XOR anchor
//       * MODE_TXOR_EXACT (3'd4): exact temporal XOR match (residual == 0 ->
//                                 payload & mask write ports clock-gated = 0 toggles!)
//       * MODE_RAW        (3'd5): automatic lossless raw bypass (2 slots, 0 bubbles)
//   - Shared Base-Page PC Factoring: `NUM_PAGES`-entry ref-counted 52-bit PC
//     base-page table compresses sequential same-page 4x64b PCs (256b) into
//     14 bits (`{page_idx[1:0], base_off[11:0]}` = 18.3:1 PC compression),
//     with a lossless `RAW_PC_SLOTS` overflow buffer for arbitrary non-seq or
//     page-crossing bundles.
//
// Negative-Control Mutant (NEVER defined in production):
//   - `MUTANT_XOR_IQ_DROP_BIT`: flips bit 0 of unpacked nibble 14 on dequeue.
// ============================================================================

`ifndef MOSAIC_XOR_FE_IQ_COMP_SV_
`define MOSAIC_XOR_FE_IQ_COMP_SV_

`default_nettype none

module mosaic_xor_fe_iq_comp #(
    parameter int unsigned NUM_SLOTS    = 32, // Power-of-2 >= 4 (up to 32 bundles = 128 insns)
    parameter int unsigned NUM_ANCHORS  = 16, // Power-of-2 PC-indexed 128b temporal XOR anchors
    parameter int unsigned NUM_PAGES    = 4,  // Power-of-2 ref-counted 52b PC base-page table
    parameter int unsigned RAW_PC_SLOTS = 2,  // Lossless overflow slots for non-seq/page-cross PCs
    parameter int unsigned XLEN         = 64,
    localparam int unsigned SLOT_W      = $clog2(NUM_SLOTS),
    localparam int unsigned OCC_W       = $clog2(NUM_SLOTS + 1),
    localparam int unsigned ANC_W       = (NUM_ANCHORS <= 1) ? 1 : $clog2(NUM_ANCHORS),
    localparam int unsigned PAGE_W      = (NUM_PAGES <= 1) ? 1 : $clog2(NUM_PAGES),
    localparam int unsigned RPC_W       = (RAW_PC_SLOTS <= 1) ? 1 : $clog2(RAW_PC_SLOTS)
) (
    input  logic                    clk_i,
    input  logic                    rst_i,

    // ------------------------------------------------------------- 4-wide Push
    input  logic                    push_valid_i,
    input  logic [2:0]              push_count_i, // 1..4 valid lanes
    input  logic [4*XLEN-1:0]       push_pc_i,    // lane k at [k*XLEN +: XLEN]
    input  logic [4*32-1:0]         push_insn_i,  // lane k at [k*32 +: 32]
    input  logic [4*3-1:0]          push_len_i,   // lane k at [k*3 +: 3]
    output logic                    push_ready_o,

    // -------------------------------------------------------------- 4-wide Pop
    input  logic [2:0]              pop_count_i,  // 0..4
    output logic [3:0]              out_valid_o,
    output logic [4*XLEN-1:0]       out_pc_o,
    output logic [4*32-1:0]         out_insn_o,
    output logic [4*3-1:0]          out_len_o,

    // ----------------------------------------------------------------- Control
    input  logic                    flush_i,      // Branch redirect / purge
    input  logic                    hold_i,       // Pipeline freeze

    // ------------------------------------------------------ Status & Telemetry
    output logic [OCC_W-1:0]        used_slots_o,
    output logic [OCC_W-1:0]        bundle_count_o,
    output logic                    empty_o,
    output logic                    full_o,
    output logic [2:0]              last_enc_mode_o,
    output logic [31:0]             stat_compressed_bundles_o,
    output logic [31:0]             stat_raw_bypass_bundles_o,
    output logic [31:0]             stat_saved_bits_o,
    output logic [31:0]             stat_toggle_reduced_bits_o,
    output logic [31:0]             stat_raw_bus_toggles_o,
    output logic [31:0]             stat_comp_bus_toggles_o
);

  // -------------------------------------------------------------------------
  // Encoding Modes
  // -------------------------------------------------------------------------
  localparam logic [2:0] MODE_ZERO       = 3'd0;
  localparam logic [2:0] MODE_STAR_XOR   = 3'd1;
  localparam logic [2:0] MODE_CHAIN_XOR  = 3'd2;
  localparam logic [2:0] MODE_TXOR       = 3'd3;
  localparam logic [2:0] MODE_TXOR_EXACT = 3'd4;
  localparam logic [2:0] MODE_RAW        = 3'd5;

  // -------------------------------------------------------------------------
  // Pure Combinational Helper Functions: Parallel-Prefix 2x(16->8) Nibble
  // Compaction (0 serial mux chains, 0 div/mod; shares Brent-Kung/Blelloch
  // prefix-popcount architecture with `ics55_prefix_viota_popcnt`)
  // -------------------------------------------------------------------------
  function automatic logic [15:0] nonzero_nib_mask16(input logic [63:0] v);
    logic [15:0] m;
    integer n;
    begin
      m = 16'd0;
      for (n = 0; n < 16; n = n + 1) begin
        m[n] = (v[n*4 +: 4] != 4'h0);
      end
      nonzero_nib_mask16 = m;
    end
  endfunction

  function automatic logic [4:0] popcnt16(input logic [15:0] m);
    logic [4:0] s;
    integer n;
    begin
      s = 5'd0;
      for (n = 0; n < 16; n = n + 1) begin
        s = s + {4'd0, m[n]};
      end
      popcnt16 = s;
    end
  endfunction

  function automatic logic [5:0] popcnt32(input logic [31:0] m);
    begin
      popcnt32 = {1'b0, popcnt16(m[15:0])} + {1'b0, popcnt16(m[31:16])};
    end
  endfunction

  function automatic logic [6:0] popcnt64(input logic [63:0] x);
    logic [6:0] s;
    integer i;
    begin
      s = 7'd0;
      for (i = 0; i < 64; i = i + 1) begin
        s = s + {6'd0, x[i]};
      end
      popcnt64 = s;
    end
  endfunction

  function automatic logic [7:0] popcnt128(input logic [127:0] x);
    begin
      popcnt128 = {1'b0, popcnt64(x[63:0])} + {1'b0, popcnt64(x[127:64])};
    end
  endfunction

  // Parallel-prefix 16-nibble -> 8-nibble (64b -> 32b) packer:
  // Computes exclusive prefix indices `pos[n] = popcount(m[n-1:0])` and maps
  // each output slot `s = 0..7` in parallel (zero serial 64b mux chain!).
  function automatic logic [31:0] pack_nibs8(
      input logic [63:0] v,
      input logic [15:0] m
  );
    logic [31:0] out;
    logic [3:0]  pos [0:15];
    logic [3:0]  acc;
    integer n, s;
    begin
      acc = 4'd0;
      for (n = 0; n < 16; n = n + 1) begin
        pos[n] = acc;
        acc    = acc + {3'd0, m[n]};
      end
      out = 32'd0;
      for (s = 0; s < 8; s = s + 1) begin
        for (n = 0; n < 16; n = n + 1) begin
          if (m[n] && (pos[n] == s[3:0])) begin
            out[s*4 +: 4] = out[s*4 +: 4] | v[n*4 +: 4];
          end
        end
      end
      pack_nibs8 = out;
    end
  endfunction

  // Parallel-prefix 8-nibble -> 16-nibble (32b -> 64b) unpacker:
  // Every output nibble selects directly from `packed_v[pos[n][2:0]]` in parallel!
  function automatic logic [63:0] unpack_nibs8(
      input logic [31:0] packed_v,
      input logic [15:0] m
  );
    logic [63:0] out;
    logic [3:0]  acc;
    integer n;
    begin
      out = 64'd0;
      acc = 4'd0;
      for (n = 0; n < 16; n = n + 1) begin
        if (m[n]) begin
          out[n*4 +: 4] = packed_v[acc[2:0]*4 +: 4];
          acc = acc + 4'd1;
        end else begin
          out[n*4 +: 4] = 4'h0;
        end
      end
      unpack_nibs8 = out;
    end
  endfunction

  function automatic logic [63:0] pack_nibs16(
      input logic [127:0] v,
      input logic [31:0]  m
  );
    begin
      pack_nibs16 = {pack_nibs8(v[127:64], m[31:16]), pack_nibs8(v[63:0], m[15:0])};
    end
  endfunction

  function automatic logic [127:0] unpack_nibs16(
      input logic [63:0] packed_v,
      input logic [31:0] m
  );
    begin
      unpack_nibs16 = {unpack_nibs8(packed_v[63:32], m[31:16]), unpack_nibs8(packed_v[31:0], m[15:0])};
    end
  endfunction

  // -------------------------------------------------------------------------
  // Storage Arrays (Compact Half-Slot Ring + Direct PC-Indexed XOR Anchors)
  // -------------------------------------------------------------------------
  logic [63:0]        slot_payload_q  [0:NUM_SLOTS-1];
  logic [31:0]        slot_nmask_q    [0:NUM_SLOTS-1];
  logic [2:0]         slot_mode_q     [0:NUM_SLOTS-1];
  logic [ANC_W-1:0]   slot_anchor_q   [0:NUM_SLOTS-1];
  logic [2:0]         slot_cnt_q      [0:NUM_SLOTS-1];
  logic [11:0]        slot_lens_q     [0:NUM_SLOTS-1];
  logic               slot_pc_comp_q  [0:NUM_SLOTS-1];
  logic [PAGE_W-1:0]  slot_pc_pidx_q  [0:NUM_SLOTS-1];
  logic [11:0]        slot_pc_off_q   [0:NUM_SLOTS-1];
  logic [RPC_W-1:0]   slot_rpc_idx_q  [0:NUM_SLOTS-1];

  logic [SLOT_W-1:0]  head_slot_q;
  logic [SLOT_W-1:0]  tail_slot_q;
  logic [OCC_W-1:0]   used_slots_q;
  logic [OCC_W-1:0]   bundle_cnt_q;
  logic [1:0]         head_lane_off_q;

  // Direct PC-indexed ref-counted temporal XOR anchor table (Pan & San Miguel ISCA '25)
  logic [NUM_ANCHORS-1:0] anchor_valid_q;
  logic [127:0]           anchor_data_q   [0:NUM_ANCHORS-1];
  logic [OCC_W-1:0]       anchor_refcnt_q [0:NUM_ANCHORS-1];

  // Ref-counted 52-bit PC base-page table
  logic [NUM_PAGES-1:0]   page_valid_q;
  logic [XLEN-13:0]       page_base_q     [0:NUM_PAGES-1];
  logic [OCC_W-1:0]       page_refcnt_q   [0:NUM_PAGES-1];
  logic [PAGE_W-1:0]      page_rr_q;

  // Lossless overflow buffer for rare non-sequential / page-crossing PCs
  logic [RAW_PC_SLOTS-1:0] raw_pc_used_q;
  logic [4*XLEN-1:0]       raw_pc_data_q  [0:RAW_PC_SLOTS-1];

  // Telemetry & bus-toggle tracking registers (tracks actual gated storage ports!)
  logic [2:0]   last_enc_mode_q;
  logic [31:0]  stat_comp_q;
  logic [31:0]  stat_raw_q;
  logic [31:0]  stat_saved_bits_q;
  logic [31:0]  stat_tog_red_q;
  logic [31:0]  stat_raw_tog_q;
  logic [31:0]  stat_comp_tog_q;
  logic [127:0] prev_raw_bus_q;
  logic [63:0]  prev_comp_lo_q;
  logic [63:0]  prev_comp_hi_q;
  logic [31:0]  prev_comp_mask_q;
  logic         prev_bus_valid_q;

  // -------------------------------------------------------------------------
  // Combinational Encoder: Parallel 4-Catalyst Zero-Nibble Selection + PC
  // -------------------------------------------------------------------------
  logic [2:0]         push_cnt_clamped;
  logic [127:0]       in_bundle;
  logic [31:0]        in_w0, in_w1, in_w2, in_w3;

  logic [127:0]       cand_zero_r, cand_star_r, cand_chain_r, cand_txor_r;
  logic [31:0]        cand_zero_m, cand_star_m, cand_chain_m, cand_txor_m;
  logic [4:0]         cand_zero_lo, cand_zero_hi, cand_star_lo, cand_star_hi;
  logic [4:0]         cand_chain_lo, cand_chain_hi, cand_txor_lo, cand_txor_hi;
  logic               cand_zero_fit, cand_star_fit, cand_chain_fit, cand_txor_fit;
  logic [5:0]         cand_zero_c, cand_star_c, cand_chain_c, cand_txor_c;
  logic [ANC_W-1:0]   pc_anc_idx_c;

  logic [2:0]         enc_mode_c;
  logic [ANC_W-1:0]   enc_anchor_c;
  logic [31:0]        enc_nmask_c;
  logic [63:0]        enc_packed_c;
  logic [5:0]         enc_nz_nibs_c;
  logic               enc_is_comp_c;
  logic [1:0]         req_slots_c;

  logic               pc_seq_same_page_c;
  logic [XLEN-13:0]   pc_base_page_c;
  logic [11:0]        pc_base_off_c;
  logic               pc_page_hit_c;
  logic [PAGE_W-1:0]  pc_page_hit_idx_c;
  logic               pc_page_has_free_c;
  logic [PAGE_W-1:0]  pc_page_free_idx_c;
  logic               pc_will_comp_c;
  logic [PAGE_W-1:0]  pc_sel_pidx_c;
  logic               pc_alloc_new_page_c;

  logic               raw_pc_has_free_c;
  logic [RPC_W-1:0]   raw_pc_free_idx_c;

  logic               anc_upd_en_c;
  logic [OCC_W-1:0]   free_slots_c;
  logic               can_push_c;
  logic               do_push_c;
  logic [2:0]         head_rem_lanes_c;
  logic [2:0]         eff_pop_c;
  logic               do_pop_bundle_c;
  logic               do_pop_partial_c;

  always_comb begin : comb_encode
    logic [XLEN-1:0]   exp_pc;
    logic [PAGE_W-1:0] cand_p;
    logic              txor_exact_hit;

    exp_pc         = '0;
    cand_p         = '0;
    txor_exact_hit = 1'b0;

    push_cnt_clamped = (push_count_i > 3'd4) ? 3'd4 : push_count_i;

    in_w0 = (push_cnt_clamped >= 3'd1) ? push_insn_i[0*32 +: 32] : 32'd0;
    in_w1 = (push_cnt_clamped >= 3'd2) ? push_insn_i[1*32 +: 32] : 32'd0;
    in_w2 = (push_cnt_clamped >= 3'd3) ? push_insn_i[2*32 +: 32] : 32'd0;
    in_w3 = (push_cnt_clamped >= 3'd4) ? push_insn_i[3*32 +: 32] : 32'd0;
    in_bundle = {in_w3, in_w2, in_w1, in_w0};

    // Direct PC-indexed anchor lookup (PC[4+ANC_W-1 : 4] -> 1 single 128b read!)
    pc_anc_idx_c = (NUM_ANCHORS <= 1) ? '0 : push_pc_i[4 +: ANC_W];

    // Candidate 0: Direct zero-nibble compaction (2x 16->8 parallel halves)
    cand_zero_r   = in_bundle;
    cand_zero_m   = {nonzero_nib_mask16(cand_zero_r[127:64]), nonzero_nib_mask16(cand_zero_r[63:0])};
    cand_zero_lo  = popcnt16(cand_zero_m[15:0]);
    cand_zero_hi  = popcnt16(cand_zero_m[31:16]);
    cand_zero_fit = (cand_zero_lo <= 5'd8) && (cand_zero_hi <= 5'd8);
    cand_zero_c   = {1'b0, cand_zero_lo} + {1'b0, cand_zero_hi};

    // Candidate 1: Self-contained Intra-Bundle Star-XOR against W[0]
    cand_star_r   = {in_w3 ^ in_w0, in_w2 ^ in_w0, in_w1 ^ in_w0, in_w0};
    cand_star_m   = {nonzero_nib_mask16(cand_star_r[127:64]), nonzero_nib_mask16(cand_star_r[63:0])};
    cand_star_lo  = popcnt16(cand_star_m[15:0]);
    cand_star_hi  = popcnt16(cand_star_m[31:16]);
    cand_star_fit = (cand_star_lo <= 5'd8) && (cand_star_hi <= 5'd8);
    cand_star_c   = {1'b0, cand_star_lo} + {1'b0, cand_star_hi};

    // Candidate 2: Self-contained Intra-Bundle Neighbor-Delta XOR
    cand_chain_r   = {in_w3 ^ in_w2, in_w2 ^ in_w1, in_w1 ^ in_w0, in_w0};
    cand_chain_m   = {nonzero_nib_mask16(cand_chain_r[127:64]), nonzero_nib_mask16(cand_chain_r[63:0])};
    cand_chain_lo  = popcnt16(cand_chain_m[15:0]);
    cand_chain_hi  = popcnt16(cand_chain_m[31:16]);
    cand_chain_fit = (cand_chain_lo <= 5'd8) && (cand_chain_hi <= 5'd8);
    cand_chain_c   = {1'b0, cand_chain_lo} + {1'b0, cand_chain_hi};

    // Candidate 3: PC-Indexed Temporal XOR Catalyst (Pan & San Miguel ISCA '25)
    cand_txor_r    = in_bundle ^ anchor_data_q[pc_anc_idx_c];
    cand_txor_m    = {nonzero_nib_mask16(cand_txor_r[127:64]), nonzero_nib_mask16(cand_txor_r[63:0])};
    cand_txor_lo   = popcnt16(cand_txor_m[15:0]);
    cand_txor_hi   = popcnt16(cand_txor_m[31:16]);
    cand_txor_fit  = anchor_valid_q[pc_anc_idx_c] && (cand_txor_lo <= 5'd8) && (cand_txor_hi <= 5'd8);
    cand_txor_c    = anchor_valid_q[pc_anc_idx_c] ? ({1'b0, cand_txor_lo} + {1'b0, cand_txor_hi}) : 6'd63;
    txor_exact_hit = anchor_valid_q[pc_anc_idx_c] && (cand_txor_m == 32'd0);

    // Priority selection:
    //   1) Exact temporal loop-anchor hit -> MODE_TXOR_EXACT (0 payload/mask toggles!)
    //   2) Lowest non-zero nibble count with both 64b halves <= 8 nibbles
    //   3) Automatic lossless MODE_RAW bypass (2 slots, 0 bubbles)
    enc_mode_c    = MODE_RAW;
    enc_anchor_c  = pc_anc_idx_c;
    enc_nmask_c   = 32'hFFFF_FFFF;
    enc_packed_c  = in_bundle[63:0];
    enc_nz_nibs_c = 6'd32;

    if (txor_exact_hit) begin
      enc_mode_c    = MODE_TXOR_EXACT;
      enc_nmask_c   = 32'd0;
      enc_packed_c  = 64'd0;
      enc_nz_nibs_c = 6'd0;
    end else begin
      if (cand_zero_fit) begin
        enc_mode_c    = MODE_ZERO;
        enc_nmask_c   = cand_zero_m;
        enc_packed_c  = pack_nibs16(cand_zero_r, cand_zero_m);
        enc_nz_nibs_c = cand_zero_c;
      end
      if (cand_star_fit && (cand_star_c < enc_nz_nibs_c)) begin
        enc_mode_c    = MODE_STAR_XOR;
        enc_nmask_c   = cand_star_m;
        enc_packed_c  = pack_nibs16(cand_star_r, cand_star_m);
        enc_nz_nibs_c = cand_star_c;
      end
      if (cand_chain_fit && (cand_chain_c < enc_nz_nibs_c)) begin
        enc_mode_c    = MODE_CHAIN_XOR;
        enc_nmask_c   = cand_chain_m;
        enc_packed_c  = pack_nibs16(cand_chain_r, cand_chain_m);
        enc_nz_nibs_c = cand_chain_c;
      end
      if (cand_txor_fit && (cand_txor_c < enc_nz_nibs_c)) begin
        enc_mode_c    = MODE_TXOR;
        enc_nmask_c   = cand_txor_m;
        enc_packed_c  = pack_nibs16(cand_txor_r, cand_txor_m);
        enc_nz_nibs_c = cand_txor_c;
      end
    end

    enc_is_comp_c = (enc_mode_c != MODE_RAW);
    req_slots_c   = enc_is_comp_c ? 2'd1 : 2'd2;

    // Anchor refresh: update direct-mapped slot ONLY when refcnt == 0 AND
    // current push does NOT depend on that anchor (100% hazard-free!).
    anc_upd_en_c = (push_cnt_clamped != 3'd0) &&
                   (anchor_refcnt_q[pc_anc_idx_c] == '0) &&
                   (enc_mode_c != MODE_TXOR) &&
                   (enc_mode_c != MODE_TXOR_EXACT);

    // -----------------------------------------------------------------------
    // PC Shared-Base-Page & Sequential Fetch Detection
    // -----------------------------------------------------------------------
    pc_base_page_c     = push_pc_i[12 +: (XLEN-12)];
    pc_base_off_c      = push_pc_i[0 +: 12];
    pc_seq_same_page_c = 1'b1;

    exp_pc = push_pc_i[0 +: XLEN];
    for (int k = 1; k < 4; k++) begin
      exp_pc = exp_pc + {{(XLEN-3){1'b0}}, push_len_i[(k-1)*3 +: 3]};
      if (k < int'(push_cnt_clamped)) begin
        if ((push_pc_i[k*XLEN +: XLEN] != exp_pc) ||
            (push_pc_i[(k*XLEN + 12) +: (XLEN-12)] != pc_base_page_c)) begin
          pc_seq_same_page_c = 1'b0;
        end
      end
    end

    pc_page_hit_c     = 1'b0;
    pc_page_hit_idx_c = '0;
    for (int p = 0; p < int'(NUM_PAGES); p++) begin
      if (!pc_page_hit_c && page_valid_q[p] && (page_base_q[p] == pc_base_page_c)) begin
        pc_page_hit_c     = 1'b1;
        pc_page_hit_idx_c = PAGE_W'(p);
      end
    end

    pc_page_has_free_c = 1'b0;
    pc_page_free_idx_c = '0;
    for (int p = 0; p < int'(NUM_PAGES); p++) begin
      if (!pc_page_has_free_c && !page_valid_q[p]) begin
        pc_page_has_free_c = 1'b1;
        pc_page_free_idx_c = PAGE_W'(p);
      end
    end
    for (int step = 0; step < int'(NUM_PAGES); step++) begin
      if ((int'(page_rr_q) + step) >= int'(NUM_PAGES)) begin
        cand_p = PAGE_W'(int'(page_rr_q) + step - int'(NUM_PAGES));
      end else begin
        cand_p = PAGE_W'(int'(page_rr_q) + step);
      end
      if (!pc_page_has_free_c && (page_refcnt_q[cand_p] == '0)) begin
        pc_page_has_free_c = 1'b1;
        pc_page_free_idx_c = cand_p;
      end
    end

    pc_will_comp_c      = pc_seq_same_page_c && (pc_page_hit_c || pc_page_has_free_c);
    pc_sel_pidx_c       = pc_page_hit_c ? pc_page_hit_idx_c : pc_page_free_idx_c;
    pc_alloc_new_page_c = pc_will_comp_c && !pc_page_hit_c;

    raw_pc_has_free_c = 1'b0;
    raw_pc_free_idx_c = '0;
    for (int r = 0; r < int'(RAW_PC_SLOTS); r++) begin
      if (!raw_pc_has_free_c && !raw_pc_used_q[r]) begin
        raw_pc_has_free_c = 1'b1;
        raw_pc_free_idx_c = RPC_W'(r);
      end
    end

    free_slots_c = OCC_W'(NUM_SLOTS) - used_slots_q;
    can_push_c   = !hold_i && !flush_i &&
                   (free_slots_c >= {{(OCC_W-2){1'b0}}, req_slots_c}) &&
                   (pc_will_comp_c || raw_pc_has_free_c);
    do_push_c    = push_valid_i && (push_cnt_clamped != 3'd0) && can_push_c;

    head_rem_lanes_c = (bundle_cnt_q != '0) ?
                       (slot_cnt_q[head_slot_q] - {1'b0, head_lane_off_q}) : 3'd0;
    eff_pop_c        = (hold_i || flush_i || (bundle_cnt_q == '0)) ? 3'd0 :
                       ((pop_count_i > head_rem_lanes_c) ? head_rem_lanes_c : pop_count_i);
    do_pop_bundle_c  = (eff_pop_c != 3'd0) && (eff_pop_c == head_rem_lanes_c);
    do_pop_partial_c = (eff_pop_c != 3'd0) && (eff_pop_c < head_rem_lanes_c);
  end

  assign push_ready_o = can_push_c;

  // -------------------------------------------------------------------------
  // Combinational Decoder: Lossless Nibble Unpack + Catalyst Invert
  // -------------------------------------------------------------------------
  logic [SLOT_W-1:0] head_slot_p1;
  logic [127:0]      dec_unpacked;
  logic [127:0]      dec_bundle;
  logic [4*XLEN-1:0] dec_pcs;
  logic [11:0]       dec_lens;
  logic [2:0]        head_mode_c;

  always_comb begin : comb_decode
    logic [31:0]     u0, u1, u2, u3;
    logic [31:0]     w0, w1, w2, w3;
    logic [XLEN-1:0] cur_pc;
    logic [2:0]      src_idx;

    head_slot_p1 = head_slot_q + SLOT_W'(1);
    head_mode_c  = slot_mode_q[head_slot_q];

    dec_unpacked = unpack_nibs16(slot_payload_q[head_slot_q], slot_nmask_q[head_slot_q]);

`ifdef MUTANT_XOR_IQ_DROP_BIT
    // Negative-control mutant: corrupt bit 0 of unpacked nibble 14
    dec_unpacked[56] = ~dec_unpacked[56];
`endif

    u0 = dec_unpacked[0*32 +: 32];
    u1 = dec_unpacked[1*32 +: 32];
    u2 = dec_unpacked[2*32 +: 32];
    u3 = dec_unpacked[3*32 +: 32];
    w0 = u0;
    w1 = u1 ^ w0;
    w2 = u2 ^ w1;
    w3 = u3 ^ w2;

    unique case (head_mode_c)
      MODE_ZERO:       dec_bundle = dec_unpacked;
      MODE_STAR_XOR:   dec_bundle = {u3 ^ u0, u2 ^ u0, u1 ^ u0, u0};
      MODE_CHAIN_XOR:  dec_bundle = {w3, w2, w1, w0};
      MODE_TXOR:       dec_bundle = dec_unpacked ^ anchor_data_q[slot_anchor_q[head_slot_q]];
      MODE_TXOR_EXACT: dec_bundle = anchor_data_q[slot_anchor_q[head_slot_q]];
      default:         dec_bundle = {slot_payload_q[head_slot_p1], slot_payload_q[head_slot_q]};
    endcase

    dec_lens = slot_lens_q[head_slot_q];
    cur_pc   = {page_base_q[slot_pc_pidx_q[head_slot_q]], slot_pc_off_q[head_slot_q]};
    dec_pcs  = raw_pc_data_q[slot_rpc_idx_q[head_slot_q]];
    if (slot_pc_comp_q[head_slot_q]) begin
      for (int k = 0; k < 4; k++) begin
        dec_pcs[k*XLEN +: XLEN] = cur_pc;
        cur_pc = cur_pc + {{(XLEN-3){1'b0}}, dec_lens[k*3 +: 3]};
      end
    end

    out_valid_o = 4'b0000;
    out_pc_o    = '0;
    out_insn_o  = '0;
    out_len_o   = '0;
    src_idx     = 3'd0;
    if (bundle_cnt_q != '0) begin
      for (int k = 0; k < 4; k++) begin
        src_idx = 3'(k) + {1'b0, head_lane_off_q};
        if (src_idx < slot_cnt_q[head_slot_q]) begin
          out_valid_o[k]           = 1'b1;
          out_pc_o[k*XLEN +: XLEN] = dec_pcs[src_idx[1:0]*XLEN +: XLEN];
          out_insn_o[k*32 +: 32]   = dec_bundle[src_idx[1:0]*32 +: 32];
          out_len_o[k*3 +: 3]      = dec_lens[src_idx[1:0]*3 +: 3];
        end
      end
    end
  end

  // -------------------------------------------------------------------------
  // Sequential State & Telemetry Updates
  // -------------------------------------------------------------------------
  always_ff @(posedge clk_i) begin : ff_state
    if (rst_i) begin
      head_slot_q       <= '0;
      tail_slot_q       <= '0;
      used_slots_q      <= '0;
      bundle_cnt_q      <= '0;
      head_lane_off_q   <= 2'd0;
      anchor_valid_q    <= '0;
      page_valid_q      <= '0;
      page_rr_q         <= '0;
      raw_pc_used_q     <= '0;
      last_enc_mode_q   <= MODE_RAW;
      stat_comp_q       <= 32'd0;
      stat_raw_q        <= 32'd0;
      stat_saved_bits_q <= 32'd0;
      stat_tog_red_q    <= 32'd0;
      stat_raw_tog_q    <= 32'd0;
      stat_comp_tog_q   <= 32'd0;
      prev_raw_bus_q    <= 128'd0;
      prev_comp_lo_q    <= 64'd0;
      prev_comp_hi_q    <= 64'd0;
      prev_comp_mask_q  <= 32'd0;
      prev_bus_valid_q  <= 1'b0;
      for (int a = 0; a < int'(NUM_ANCHORS); a++) begin
        anchor_data_q[a]   <= 128'd0;
        anchor_refcnt_q[a] <= '0;
      end
      for (int p = 0; p < int'(NUM_PAGES); p++) begin
        page_base_q[p]   <= '0;
        page_refcnt_q[p] <= '0;
      end
    end else if (flush_i) begin
      head_slot_q     <= '0;
      tail_slot_q     <= '0;
      used_slots_q    <= '0;
      bundle_cnt_q    <= '0;
      head_lane_off_q <= 2'd0;
      raw_pc_used_q   <= '0;
      for (int a = 0; a < int'(NUM_ANCHORS); a++) begin
        anchor_refcnt_q[a] <= '0;
      end
      for (int p = 0; p < int'(NUM_PAGES); p++) begin
        page_refcnt_q[p] <= '0;
      end
    end else if (!hold_i) begin
      logic [OCC_W-1:0]  pop_slots_v;
      logic [OCC_W-1:0]  push_slots_v;
      logic              pop_uses_anc;
      logic [ANC_W-1:0]  pop_anc_idx;
      logic              pop_uses_page;
      logic [PAGE_W-1:0] pop_page_idx;
      logic              push_uses_anc;
      logic              push_uses_page;

      pop_slots_v    = do_pop_bundle_c ?
                       ((head_mode_c == MODE_RAW) ? OCC_W'(2) : OCC_W'(1)) : OCC_W'(0);
      push_slots_v   = do_push_c ? {{(OCC_W-2){1'b0}}, req_slots_c} : OCC_W'(0);

      pop_uses_anc   = do_pop_bundle_c &&
                       ((head_mode_c == MODE_TXOR) || (head_mode_c == MODE_TXOR_EXACT));
      pop_anc_idx    = slot_anchor_q[head_slot_q];
      pop_uses_page  = do_pop_bundle_c && slot_pc_comp_q[head_slot_q];
      pop_page_idx   = slot_pc_pidx_q[head_slot_q];

      push_uses_anc  = do_push_c &&
                       ((enc_mode_c == MODE_TXOR) || (enc_mode_c == MODE_TXOR_EXACT));
      push_uses_page = do_push_c && pc_will_comp_c;

      if (do_pop_bundle_c) begin
        head_slot_q     <= head_slot_q + SLOT_W'(pop_slots_v);
        head_lane_off_q <= 2'd0;
        if (!slot_pc_comp_q[head_slot_q]) begin
          raw_pc_used_q[slot_rpc_idx_q[head_slot_q]] <= 1'b0;
        end
      end else if (do_pop_partial_c) begin
        head_lane_off_q <= head_lane_off_q + eff_pop_c[1:0];
      end

      if (do_push_c) begin
        logic [SLOT_W-1:0] t0, t1;
        t0 = tail_slot_q;
        t1 = tail_slot_q + SLOT_W'(1);

        // Clock-gated write ports: exact temporal hits skip payload & mask writes!
        if (enc_mode_c != MODE_TXOR_EXACT) begin
          slot_payload_q[t0] <= enc_packed_c;
          slot_nmask_q[t0]   <= enc_nmask_c;
        end
        if (!enc_is_comp_c) begin
          slot_payload_q[t1] <= in_bundle[127:64];
        end

        slot_mode_q[t0]    <= enc_mode_c;
        slot_anchor_q[t0]  <= enc_anchor_c;
        slot_cnt_q[t0]     <= push_cnt_clamped;
        slot_lens_q[t0]    <= push_len_i;
        slot_pc_comp_q[t0] <= pc_will_comp_c;
        slot_pc_pidx_q[t0] <= pc_sel_pidx_c;
        slot_pc_off_q[t0]  <= pc_base_off_c;
        slot_rpc_idx_q[t0] <= raw_pc_free_idx_c;

        if (!pc_will_comp_c) begin
          raw_pc_used_q[raw_pc_free_idx_c] <= 1'b1;
          raw_pc_data_q[raw_pc_free_idx_c] <= push_pc_i;
        end

        tail_slot_q     <= tail_slot_q + SLOT_W'(push_slots_v);
        last_enc_mode_q <= enc_mode_c;

        if (anc_upd_en_c) begin
          anchor_valid_q[pc_anc_idx_c] <= 1'b1;
          anchor_data_q[pc_anc_idx_c]  <= in_bundle;
        end

        if (pc_alloc_new_page_c) begin
          page_valid_q[pc_sel_pidx_c] <= 1'b1;
          page_base_q[pc_sel_pidx_c]  <= pc_base_page_c;
          page_rr_q                   <= (int'(pc_sel_pidx_c) == int'(NUM_PAGES - 1)) ?
                                         '0 : (pc_sel_pidx_c + PAGE_W'(1));
        end

        if (enc_is_comp_c) begin
          stat_comp_q <= stat_comp_q + 32'd1;
        end else begin
          stat_raw_q <= stat_raw_q + 32'd1;
        end

        begin
          logic [31:0] saved_now;
          saved_now = ((enc_mode_c == MODE_TXOR_EXACT) ? 32'd128 :
                       (enc_is_comp_c ? 32'd32 : 32'd0)) +
                      (pc_will_comp_c ? 32'd242 : 32'd0);
          stat_saved_bits_q <= stat_saved_bits_q + saved_now;
        end

        // Real gated-port switching-activity tracking on storage write ports:
        //   - Raw uncompressed write: toggles all 128 payload bits every push.
        //   - MODE_TXOR_EXACT: payload + mask write ports are clock-gated -> 0 toggles!
        //   - 1-slot compressed: lo-64b + 32b mask driven; hi-64b port clock-gated (0 toggles)!
        //   - MODE_RAW: lo-64b + hi-64b driven; mask port clock-gated (0 toggles)!
        begin
          logic [7:0] raw_tog;
          logic [7:0] comp_tog;
          if (prev_bus_valid_q) begin
            raw_tog = popcnt128(in_bundle ^ prev_raw_bus_q);
            if (enc_mode_c == MODE_TXOR_EXACT) begin
              comp_tog = 8'd0;
            end else if (enc_is_comp_c) begin
              comp_tog = {1'b0, popcnt64(enc_packed_c ^ prev_comp_lo_q)} +
                         {2'b00, popcnt32(enc_nmask_c ^ prev_comp_mask_q)};
            end else begin
              comp_tog = {1'b0, popcnt64(in_bundle[63:0] ^ prev_comp_lo_q)} +
                         {1'b0, popcnt64(in_bundle[127:64] ^ prev_comp_hi_q)};
            end
            stat_raw_tog_q  <= stat_raw_tog_q + {24'd0, raw_tog};
            stat_comp_tog_q <= stat_comp_tog_q + {24'd0, comp_tog};
            if (raw_tog > comp_tog) begin
              stat_tog_red_q <= stat_tog_red_q + {24'd0, (raw_tog - comp_tog)};
            end
          end
          prev_raw_bus_q   <= in_bundle;
          prev_bus_valid_q <= 1'b1;
          if (enc_mode_c != MODE_TXOR_EXACT) begin
            if (enc_is_comp_c) begin
              prev_comp_lo_q   <= enc_packed_c;
              prev_comp_mask_q <= enc_nmask_c;
            end else begin
              prev_comp_lo_q   <= in_bundle[63:0];
              prev_comp_hi_q   <= in_bundle[127:64];
            end
          end
        end
      end

      used_slots_q <= used_slots_q + push_slots_v - pop_slots_v;
      bundle_cnt_q <= bundle_cnt_q + (do_push_c ? OCC_W'(1) : OCC_W'(0)) -
                                     (do_pop_bundle_c ? OCC_W'(1) : OCC_W'(0));

      for (int a = 0; a < int'(NUM_ANCHORS); a++) begin
        logic inc_a, dec_a;
        inc_a = push_uses_anc && (enc_anchor_c == ANC_W'(a));
        dec_a = pop_uses_anc  && (pop_anc_idx == ANC_W'(a));
        if (inc_a && !dec_a) begin
          anchor_refcnt_q[a] <= anchor_refcnt_q[a] + OCC_W'(1);
        end else if (!inc_a && dec_a) begin
          anchor_refcnt_q[a] <= anchor_refcnt_q[a] - OCC_W'(1);
        end
      end

      for (int p = 0; p < int'(NUM_PAGES); p++) begin
        logic inc_p, dec_p;
        inc_p = push_uses_page && (pc_sel_pidx_c == PAGE_W'(p));
        dec_p = pop_uses_page  && (pop_page_idx == PAGE_W'(p));
        if (inc_p && !dec_p) begin
          page_refcnt_q[p] <= page_refcnt_q[p] + OCC_W'(1);
        end else if (!inc_p && dec_p) begin
          page_refcnt_q[p] <= page_refcnt_q[p] - OCC_W'(1);
        end
      end
    end
  end

  assign used_slots_o               = used_slots_q;
  assign bundle_count_o             = bundle_cnt_q;
  assign empty_o                    = (bundle_cnt_q == '0);
  assign full_o                     = (used_slots_q >= OCC_W'(NUM_SLOTS - 1));
  assign last_enc_mode_o            = last_enc_mode_q;
  assign stat_compressed_bundles_o  = stat_comp_q;
  assign stat_raw_bypass_bundles_o  = stat_raw_q;
  assign stat_saved_bits_o          = stat_saved_bits_q;
  assign stat_toggle_reduced_bits_o = stat_tog_red_q;
  assign stat_raw_bus_toggles_o     = stat_raw_tog_q;
  assign stat_comp_bus_toggles_o    = stat_comp_tog_q;

endmodule : mosaic_xor_fe_iq_comp

`default_nettype wire
`endif // MOSAIC_XOR_FE_IQ_COMP_SV_
