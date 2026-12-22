// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 Chimera-Omni v3.1 -- 2-Stage II=1 4-Wide Instruction Slicer
// (`D0a -> D0b`) with Parallel 4-Bit-Leaf FF4S, 14-Prefix LenLUT Micro-FSM,
// & Sound Trap-2 Boundary Repair (`rtl/core/chimera/mosaic_chimera_d0_slicer.sv`)
// ============================================================================
// Pipelined `D0a -> D0b` architecture sized for <= 28 kGE and >= 240 MHz SS
// on 55nm 9T SVT with 100% `II=1` 4-wide fast-path throughput (1 bundle/cycle):
//   - Stage D0a (Instruction Boundary Decode & Micro-FSM):
//     * Fast Path (`II=1`, 1-cycle latency, ZERO `eval_var_len`):
//       - FIXED32 / FIXED32_BE / FIXED16 (incl. cross-line straddles).
//       - VAR_LUT fast path (`bndry_valid_i && bndry_bits_i[start_off]`):
//         parallel 16x4b-leaf + 4-level thermometer-merge FF4S -> slices up to
//         4 instructions (1..15B each) every cycle.
//     * Compact 1-Byte/Cycle Sequential `LenLUT` Micro-FSM (1 shared external
//       port `lut_rd_req_o`/`lut_rd_addr0_o -> lut_rd_desc0_i`, up to 14
//       consecutive prefixes + `has_aux_len`): handles unknown-need straddles,
//       end-of-line tail, and Trap-2 overlapping/unpredecoded jumps (2-wide
//       fallback + dedicated 1-cycle `ST_REPAIR` stage building sound P0-1 repair).
//   - Stage D0b (Registered Byte Extraction & Endian Pack):
//     * 4 shared 6-stage logarithmic `64B -> 15B` barrel extractors, 1 shared
//       `14B` outgoing straddle extractor, and 4 shared endian-swap packers
//       driven purely from `D0a -> D0b` pipeline registers (zero comb I->O!).
//   - Sound Boundary Repair Invariant (P0-1):
//     * Preserves bits in `[max(0, fb_start - 15) .. fb_start - 1]` ONLY if
//       the highest set bit `pk` in that window satisfies `pk + true_len(pk)
//       == fb_start`; otherwise clears ALL bits in that window.
//     * Sets `fb_start`, `fb_off1`, and (when in-line) `fb_off2`, preserving
//       `(fb_off2 .. 63]` ONLY on exact convergence onto `bndry_orig[fb_off2]`.
//     * Guarantees EVERY adjacent set-bit pair `(i, j)` with `j - i <= 15` in
//       `repair_bndry_bits_o` satisfies `true_len(i) == j - i`.
//
// Strictly R01-clean (zero external ISA identifiers or opcode constants),
// zero latches, zero `$div/$mod`, Verilator -Wall and slang 1800-2017 clean.
//
// Active negative-control mutant (NEVER set in shipping builds):
//   - MOSAIC_D0_MUTANT_DROP_LAST_BYTE : drops byte 63 at end-of-line boundary
// ============================================================================

`ifndef MOSAIC_CHIMERA_D0_SLICER_SV_
`define MOSAIC_CHIMERA_D0_SLICER_SV_

`resetall
`default_nettype none

module mosaic_chimera_d0_slicer #(
    parameter int unsigned LUT_IDX_W = 8
) (
    input  logic                    clk_i,
    input  logic                    rst_n_i,

    // Pipelined request / backpressure / flush / response handshake (`II=1` on fast path)
    input  logic                    req_valid_i  = 1'b1,
    input  logic                    resp_ready_i = 1'b1,
    input  logic                    flush_i      = 1'b0,
    output logic                    busy_o,
    output logic                    resp_valid_o,

    // 64B L1I cache line & fetch offset
    input  logic [511:0]            line_data_i,
    input  logic [5:0]              pc_off_i,
    input  logic                    bndry_valid_i,
    input  logic [63:0]             bndry_bits_i,

    // Pack mode & programmable endian swap
    input  logic [1:0]              mode_i,
    input  logic                    endian_swap_i,

    // Single compact LenLUT query port (wired to `bndry_predec.d0_lut_*`)
    output logic                    lut_rd_req_o,
    output logic [LUT_IDX_W-1:0]    lut_rd_addr0_o,
    input  logic [5:0]              lut_rd_desc0_i,

    // Incoming cross-line straddle residue from previous cache line
    input  logic                    prev_straddle_valid_i,
    input  logic [119:0]            prev_straddle_bytes_i,
    input  logic [3:0]              prev_straddle_len_i,
    input  logic [3:0]              prev_straddle_need_i,

    // 4-wide sliced instruction bundle outputs (Stage D0b)
    output logic [3:0]              out_valid_o,
    output logic [3:0]              out_straddled_o,
    output logic [3:0][5:0]         out_off_o,
    output logic [3:0][3:0]         out_len_o,
    output logic [3:0][127:0]       out_bytes_o,

    // Fetch advancement & outgoing cross-line straddle residue
    output logic [6:0]              next_off_o,
    output logic                    line_done_o,
    output logic                    straddle_valid_o,
    output logic [119:0]            straddle_bytes_o,
    output logic [3:0]              straddle_len_o,
    output logic [3:0]              straddle_need_o,

    // In-place boundary-table repair writeback (on VAR_LUT Trap-2 fallback)
    output logic                    repair_valid_o,
    output logic [63:0]             repair_bndry_bits_o
);

  localparam logic [1:0] MODE_FIXED32    = 2'd0;
  localparam logic [1:0] MODE_FIXED16    = 2'd1;
  localparam logic [1:0] MODE_VAR_LUT    = 2'd2;
  localparam logic [1:0] MODE_FIXED32_BE = 2'd3;

  // Compact micro-FSM states
  localparam logic [2:0] ST_IDLE       = 3'd0;
  localparam logic [2:0] ST_SCAN_SPL   = 3'd1; // Unknown-need straddle splice
  localparam logic [2:0] ST_SCAN_TAIL  = 3'd2; // End-of-line tail evaluation
  localparam logic [2:0] ST_SCAN_FB0   = 3'd3; // Trap-2 fallback insn 0
  localparam logic [2:0] ST_SCAN_FB1   = 3'd4; // Trap-2 fallback insn 1
  localparam logic [2:0] ST_SCAN_PK    = 3'd5; // P0-1 predecessor exact-length check
  localparam logic [2:0] ST_REPAIR     = 3'd6; // Dedicated 1-cycle sound repair build

  function automatic logic [3:0] clamp15(input logic [5:0] v);
    if (v >= 6'd15) begin
      return 4'd15;
    end else if (v == 6'd0) begin
      return 4'd1;
    end else begin
      return v[3:0];
    end
  endfunction

  function automatic logic [3:0] sat15_5(input logic [4:0] v);
    if (v >= 5'd15) begin
      return 4'd15;
    end else begin
      return v[3:0];
    end
  endfunction

  // Logarithmic 6-stage barrel extractor: extracts 15 bytes from 64B line at `off`
  function automatic logic [14:0][7:0] shift_64_to_15(
      input logic [63:0][7:0] line_b,
      input logic [5:0]       off
  );
    logic [46:0][7:0] s5;
    logic [30:0][7:0] s4;
    logic [22:0][7:0] s3;
    logic [18:0][7:0] s2;
    logic [16:0][7:0] s1;
    logic [14:0][7:0] s0;

    for (int i = 0; i < 47; i = i + 1) begin
      if (i < 32) begin
        s5[i] = off[5] ? line_b[i + 32] : line_b[i];
      end else begin
        s5[i] = off[5] ? 8'h00 : line_b[i];
      end
    end
    for (int i = 0; i < 31; i = i + 1) begin
      s4[i] = off[4] ? s5[i + 16] : s5[i];
    end
    for (int i = 0; i < 23; i = i + 1) begin
      s3[i] = off[3] ? s4[i + 8] : s4[i];
    end
    for (int i = 0; i < 19; i = i + 1) begin
      s2[i] = off[2] ? s3[i + 4] : s3[i];
    end
    for (int i = 0; i < 17; i = i + 1) begin
      s1[i] = off[1] ? s2[i + 2] : s2[i];
    end
    for (int i = 0; i < 15; i = i + 1) begin
      s0[i] = off[0] ? s1[i + 1] : s1[i];
    end
    return s0;
  endfunction

  // Logarithmic 4-stage extractor for outgoing straddle tail (always in bytes 50..63)
  function automatic logic [119:0] shift_tail_14(
      input logic [63:0][7:0] line_b,
      input logic [3:0]       tail_len
  );
    logic [3:0]       sh;
    logic [13:0][7:0] t3, t2, t1, t0;
    logic [119:0]     out_b;

    sh = 4'd14 - tail_len;
    for (int i = 0; i < 14; i = i + 1) begin
      t3[i] = (sh[3] && (i + 8 < 14)) ? line_b[50 + i + 8] :
              (sh[3] ? 8'h00 : line_b[50 + i]);
    end
    for (int i = 0; i < 14; i = i + 1) begin
      t2[i] = (sh[2] && (i + 4 < 14)) ? t3[i + 4] :
              (sh[2] ? 8'h00 : t3[i]);
    end
    for (int i = 0; i < 14; i = i + 1) begin
      t1[i] = (sh[1] && (i + 2 < 14)) ? t2[i + 2] :
              (sh[1] ? 8'h00 : t2[i]);
    end
    for (int i = 0; i < 14; i = i + 1) begin
      t0[i] = (sh[0] && (i + 1 < 14)) ? t1[i + 1] :
              (sh[0] ? 8'h00 : t1[i]);
    end

    out_b = 120'd0;
    for (int i = 0; i < 14; i = i + 1) begin
      if (4'(i) < tail_len) begin
        out_b[i*8 +: 8] = t0[i];
      end
    end
    return out_b;
  endfunction

  function automatic logic [127:0] pack_insn_bytes(
      input logic [14:0][7:0] raw_b,
      input logic [3:0]       len,
      input logic [1:0]       mode,
      input logic             swap_en
  );
    logic [127:0] out_w;
    logic         do_swap32;
    logic         do_swap16;
    out_w     = 128'd0;
    do_swap32 = ((mode == MODE_FIXED32_BE) ||
                 (swap_en && ((mode == MODE_FIXED32) || (mode == MODE_VAR_LUT)))) &&
                (len == 4'd4);
    do_swap16 = swap_en && ((mode == MODE_FIXED16) || (mode == MODE_VAR_LUT)) &&
                (len == 4'd2);

    if (do_swap32) begin
      out_w[7:0]   = raw_b[3];
      out_w[15:8]  = raw_b[2];
      out_w[23:16] = raw_b[1];
      out_w[31:24] = raw_b[0];
    end else if (do_swap16) begin
      out_w[7:0]   = raw_b[1];
      out_w[15:8]  = raw_b[0];
    end else begin
      for (int k = 0; k < 15; k = k + 1) begin
        if (4'(k) < len) begin
          out_w[k*8 +: 8] = raw_b[k];
        end
      end
    end
    return out_w;
  endfunction

  // Packed byte view of incoming cache line (Stage D0a)
  logic [63:0][7:0] in_line_bytes_w;
  assign in_line_bytes_w = line_data_i;

  // -------------------------------------------------------------------------
  // Stage D0a: Incoming Straddle Pre-Decode & 15B Splice Buffer
  // -------------------------------------------------------------------------
  logic [3:0]       prev_len_eff_c;
  logic             var_strad_ovf_c;
  logic [3:0]       known_need_eff_c;
  logic [3:0]       known_splice_len_c;
  logic [14:0][7:0] splice_raw_c;

  always_comb begin : comb_splice_buf
    logic [4:0] sum_c;
    logic [3:0] h_idx_c;
    logic [3:0] fix32_need_c;

    sum_c   = 5'd0;
    h_idx_c = 4'd0;

    prev_len_eff_c = (prev_straddle_len_i == 4'd0) ? 4'd1 :
                     ((prev_straddle_len_i == 4'd15) ? 4'd14 : prev_straddle_len_i);

    fix32_need_c    = (prev_len_eff_c == 4'd1) ? 4'd3 :
                      ((prev_len_eff_c == 4'd2) ? 4'd2 : 4'd1);
    sum_c           = {1'b0, prev_len_eff_c} + {1'b0, prev_straddle_need_i};
    var_strad_ovf_c = sum_c[4];

    if (mode_i == MODE_FIXED32 || mode_i == MODE_FIXED32_BE) begin
      known_need_eff_c   = fix32_need_c;
      known_splice_len_c = (prev_len_eff_c < 4'd4) ? 4'd4 : (prev_len_eff_c + 4'd1);
    end else if (mode_i == MODE_FIXED16) begin
      known_need_eff_c   = 4'd1;
      known_splice_len_c = prev_len_eff_c + 4'd1;
    end else begin
      known_need_eff_c   = prev_straddle_need_i;
      known_splice_len_c = sum_c[3:0];
    end

    for (int k = 0; k < 15; k = k + 1) begin
      if (4'(k) < prev_len_eff_c) begin
        splice_raw_c[k] = prev_straddle_bytes_i[k*8 +: 8];
      end else begin
        h_idx_c         = 4'(k) - prev_len_eff_c;
        splice_raw_c[k] = in_line_bytes_w[{2'b00, h_idx_c}];
      end
    end
  end

  // -------------------------------------------------------------------------
  // Stage D0a: Parallel 16x4b-Leaf + 4-Level One-Hot Binary-Tree FF4S (~14 lvls!)
  // ZERO `mode_i` or `prev_straddle_len_i` dependency (`var_start_off_c` at t=0.0ns!)
  // -------------------------------------------------------------------------
  logic            strad_known_c;
  logic            strad_unk_c;
  logic [5:0]      var_start_off_c;
  logic [6:0]      fast_start_off_c;
  logic [3:0]      ff4_ge_c;
  logic [3:0][5:0] ff4_pos_c;
  logic            has_next_within_15_c;

  assign strad_unk_c      = prev_straddle_valid_i && (mode_i == MODE_VAR_LUT) &&
                            ((prev_straddle_need_i == 4'd0) || var_strad_ovf_c);
  assign strad_known_c    = prev_straddle_valid_i && !strad_unk_c;
  assign var_start_off_c  = prev_straddle_valid_i ? {2'b00, prev_straddle_need_i} : pc_off_i;
  assign fast_start_off_c = strad_known_c ? {3'd0, known_need_eff_c} : {1'b0, pc_off_i};

  // Shallow 8-level lookahead for `ok0_c` (decouples `fast_ready_c` from FF4S!)
  always_comb begin : comb_has_next15
    logic [6:0]  pc_plus15;
    logic [63:0] in_win15;
    pc_plus15 = {1'b0, pc_off_i} + 7'd15;
    for (int b = 0; b < 64; b = b + 1) begin
      in_win15[b] = (7'(b) > {1'b0, pc_off_i}) && (7'(b) <= pc_plus15) && bndry_bits_i[b];
    end
    has_next_within_15_c = |in_win15;
  end

  always_comb begin : comb_ff4s
    logic [7:0]            hi_gt, hi_eq, lo_gt;
    logic [2:0]            s_hi, s_lo;
    logic [63:0]           masked_b;
    logic [15:0][3:0]      g_ge;
    logic [15:0][3:0][5:0] g_pos;
    logic [7:0][3:0]       l1_ge;
    logic [7:0][3:0][5:0]  l1_pos;
    logic [3:0][3:0]       l2_ge;
    logic [3:0][3:0][5:0]  l2_pos;
    logic [1:0][3:0]       l3_ge;
    logic [1:0][3:0][5:0]  l3_pos;
    logic [3:0]            m;
    logic [1:0]            p0_loc, p1_loc, p2_loc;
    logic [3:0]            a_ge, b_ge;
    logic [3:0][5:0]       a_p, b_p;
    logic                  c0, c1, c2, c3, c4;

    hi_gt    = 8'd0;
    hi_eq    = 8'd0;
    lo_gt    = 8'd0;
    s_hi     = var_start_off_c[5:3];
    s_lo     = var_start_off_c[2:0];
    masked_b = 64'd0;
    g_ge     = '0;
    g_pos    = '0;
    l1_ge    = '0;
    l1_pos   = '0;
    l2_ge    = '0;
    l2_pos   = '0;
    l3_ge    = '0;
    l3_pos   = '0;
    m        = 4'd0;
    p0_loc   = 2'd0;
    p1_loc   = 2'd0;
    p2_loc   = 2'd0;
    a_ge     = 4'd0;
    b_ge     = 4'd0;
    a_p      = '0;
    b_p      = '0;
    c0       = 1'b0;
    c1       = 1'b0;
    c2       = 1'b0;
    c3       = 1'b0;
    c4       = 1'b0;

    // Low-fanout 2-level 8x8 hierarchical thermometer mask (`b > var_start_off_c`)
    for (int g = 0; g < 8; g = g + 1) begin
      hi_gt[g] = (3'(g) > s_hi);
      hi_eq[g] = (3'(g) == s_hi);
      lo_gt[g] = (3'(g) > s_lo);
    end
    for (int g = 0; g < 8; g = g + 1) begin
      for (int i = 0; i < 8; i = i + 1) begin
        masked_b[g*8 + i] = (hi_gt[g] | (hi_eq[g] & lo_gt[i])) & bndry_bits_i[g*8 + i];
      end
    end

    // Leaf level: 16 groups of 4 bits (pure 2-level parallel boolean equations!)
    for (int g = 0; g < 16; g = g + 1) begin
      m = masked_b[g*4 +: 4];

      g_ge[g][0] = m[0] | m[1] | m[2] | m[3];
      g_ge[g][1] = (m[0] & (m[1] | m[2] | m[3])) | (m[1] & (m[2] | m[3])) | (m[2] & m[3]);
      g_ge[g][2] = (m[0] & m[1] & (m[2] | m[3])) | (m[0] & m[2] & m[3]) | (m[1] & m[2] & m[3]);
      g_ge[g][3] = m[0] & m[1] & m[2] & m[3];

      p0_loc = m[0] ? 2'd0 : (m[1] ? 2'd1 : (m[2] ? 2'd2 : 2'd3));
      p1_loc = (m[0] & m[1]) ? 2'd1 : (((m[0] | m[1]) & m[2]) ? 2'd2 : 2'd3);
      p2_loc = (m[0] & m[1] & m[2]) ? 2'd2 : 2'd3;

      g_pos[g][0] = {4'(g), p0_loc};
      g_pos[g][1] = {4'(g), p1_loc};
      g_pos[g][2] = {4'(g), p2_loc};
      g_pos[g][3] = {4'(g), 2'd3};
    end

    // Merge level 1: 16 -> 8 (1-level one-hot position select!)
    for (int k = 0; k < 8; k = k + 1) begin
      a_ge = g_ge[2*k];
      b_ge = g_ge[2*k + 1];
      a_p  = g_pos[2*k];
      b_p  = g_pos[2*k + 1];
      c0   = ~a_ge[0];
      c1   =  a_ge[0] & ~a_ge[1];
      c2   =  a_ge[1] & ~a_ge[2];
      c3   =  a_ge[2] & ~a_ge[3];
      c4   =  a_ge[3];

      l1_ge[k][0]  = a_ge[0] | b_ge[0];
      l1_ge[k][1]  = a_ge[1] | (a_ge[0] & b_ge[0]) | b_ge[1];
      l1_ge[k][2]  = a_ge[2] | (a_ge[1] & b_ge[0]) | (a_ge[0] & b_ge[1]) | b_ge[2];
      l1_ge[k][3]  = a_ge[3] | (a_ge[2] & b_ge[0]) | (a_ge[1] & b_ge[1]) | (a_ge[0] & b_ge[2]) | b_ge[3];

      l1_pos[k][0] = a_ge[0] ? a_p[0] : b_p[0];
      l1_pos[k][1] = ({6{a_ge[1]}} & a_p[1]) | ({6{c1}} & b_p[0]) | ({6{c0}} & b_p[1]);
      l1_pos[k][2] = ({6{a_ge[2]}} & a_p[2]) | ({6{c2}} & b_p[0]) | ({6{c1}} & b_p[1]) | ({6{c0}} & b_p[2]);
      l1_pos[k][3] = ({6{c4}}      & a_p[3]) | ({6{c3}} & b_p[0]) | ({6{c2}} & b_p[1]) | ({6{c1}} & b_p[2]) | ({6{c0}} & b_p[3]);
    end

    // Merge level 2: 8 -> 4
    for (int k = 0; k < 4; k = k + 1) begin
      a_ge = l1_ge[2*k];
      b_ge = l1_ge[2*k + 1];
      a_p  = l1_pos[2*k];
      b_p  = l1_pos[2*k + 1];
      c0   = ~a_ge[0];
      c1   =  a_ge[0] & ~a_ge[1];
      c2   =  a_ge[1] & ~a_ge[2];
      c3   =  a_ge[2] & ~a_ge[3];
      c4   =  a_ge[3];

      l2_ge[k][0]  = a_ge[0] | b_ge[0];
      l2_ge[k][1]  = a_ge[1] | (a_ge[0] & b_ge[0]) | b_ge[1];
      l2_ge[k][2]  = a_ge[2] | (a_ge[1] & b_ge[0]) | (a_ge[0] & b_ge[1]) | b_ge[2];
      l2_ge[k][3]  = a_ge[3] | (a_ge[2] & b_ge[0]) | (a_ge[1] & b_ge[1]) | (a_ge[0] & b_ge[2]) | b_ge[3];

      l2_pos[k][0] = a_ge[0] ? a_p[0] : b_p[0];
      l2_pos[k][1] = ({6{a_ge[1]}} & a_p[1]) | ({6{c1}} & b_p[0]) | ({6{c0}} & b_p[1]);
      l2_pos[k][2] = ({6{a_ge[2]}} & a_p[2]) | ({6{c2}} & b_p[0]) | ({6{c1}} & b_p[1]) | ({6{c0}} & b_p[2]);
      l2_pos[k][3] = ({6{c4}}      & a_p[3]) | ({6{c3}} & b_p[0]) | ({6{c2}} & b_p[1]) | ({6{c1}} & b_p[2]) | ({6{c0}} & b_p[3]);
    end

    // Merge level 3: 4 -> 2
    for (int k = 0; k < 2; k = k + 1) begin
      a_ge = l2_ge[2*k];
      b_ge = l2_ge[2*k + 1];
      a_p  = l2_pos[2*k];
      b_p  = l2_pos[2*k + 1];
      c0   = ~a_ge[0];
      c1   =  a_ge[0] & ~a_ge[1];
      c2   =  a_ge[1] & ~a_ge[2];
      c3   =  a_ge[2] & ~a_ge[3];
      c4   =  a_ge[3];

      l3_ge[k][0]  = a_ge[0] | b_ge[0];
      l3_ge[k][1]  = a_ge[1] | (a_ge[0] & b_ge[0]) | b_ge[1];
      l3_ge[k][2]  = a_ge[2] | (a_ge[1] & b_ge[0]) | (a_ge[0] & b_ge[1]) | b_ge[2];
      l3_ge[k][3]  = a_ge[3] | (a_ge[2] & b_ge[0]) | (a_ge[1] & b_ge[1]) | (a_ge[0] & b_ge[2]) | b_ge[3];

      l3_pos[k][0] = a_ge[0] ? a_p[0] : b_p[0];
      l3_pos[k][1] = ({6{a_ge[1]}} & a_p[1]) | ({6{c1}} & b_p[0]) | ({6{c0}} & b_p[1]);
      l3_pos[k][2] = ({6{a_ge[2]}} & a_p[2]) | ({6{c2}} & b_p[0]) | ({6{c1}} & b_p[1]) | ({6{c0}} & b_p[2]);
      l3_pos[k][3] = ({6{c4}}      & a_p[3]) | ({6{c3}} & b_p[0]) | ({6{c2}} & b_p[1]) | ({6{c1}} & b_p[2]) | ({6{c0}} & b_p[3]);
    end

    // Merge level 4: 2 -> 1
    a_ge = l3_ge[0];
    b_ge = l3_ge[1];
    a_p  = l3_pos[0];
    b_p  = l3_pos[1];
    c0   = ~a_ge[0];
    c1   =  a_ge[0] & ~a_ge[1];
    c2   =  a_ge[1] & ~a_ge[2];
    c3   =  a_ge[2] & ~a_ge[3];
    c4   =  a_ge[3];

    ff4_ge_c[0]  = a_ge[0] | b_ge[0];
    ff4_ge_c[1]  = a_ge[1] | (a_ge[0] & b_ge[0]) | b_ge[1];
    ff4_ge_c[2]  = a_ge[2] | (a_ge[1] & b_ge[0]) | (a_ge[0] & b_ge[1]) | b_ge[2];
    ff4_ge_c[3]  = a_ge[3] | (a_ge[2] & b_ge[0]) | (a_ge[1] & b_ge[1]) | (a_ge[0] & b_ge[2]) | b_ge[3];

    ff4_pos_c[0] = a_ge[0] ? a_p[0] : b_p[0];
    ff4_pos_c[1] = ({6{a_ge[1]}} & a_p[1]) | ({6{c1}} & b_p[0]) | ({6{c0}} & b_p[1]);
    ff4_pos_c[2] = ({6{a_ge[2]}} & a_p[2]) | ({6{c2}} & b_p[0]) | ({6{c1}} & b_p[1]) | ({6{c0}} & b_p[2]);
    ff4_pos_c[3] = ({6{c4}}      & a_p[3]) | ({6{c3}} & b_p[0]) | ({6{c2}} & b_p[1]) | ({6{c1}} & b_p[2]) | ({6{c0}} & b_p[3]);
  end

  // -------------------------------------------------------------------------
  // Stage D0a: Fast-Path Decode Control (FIXED + VAR_LUT Fast FFS)
  // -------------------------------------------------------------------------
  logic            fast_ready_c;
  logic            launch_spl_c;
  logic            launch_tail_c;
  logic            launch_fb_c;
  logic            launch_slow_c;

  logic [3:0]      fp_valid_c;
  logic [3:0]      fp_strad_flag_c;
  logic [3:0][5:0] fp_off_c;
  logic [3:0][3:0] fp_len_c;
  logic [6:0]      fp_next_off_c;
  logic            fp_strad_v_c;
  logic [3:0]      fp_strad_l_c;
  logic [3:0]      fp_strad_n_c;
  logic            fp_is_var_fast_c;
  logic            fp_var_hit_c;
  logic [5:0]      fp_ff4_pos3_c;

  logic            pk_found_c;
  logic [5:0]      pk_off_c;

  always_comb begin : comb_fast_path
    logic       var_bndry_hit_c;
    logic [3:0] fix_len_c;
    logic       is_f16;
    logic [6:0] f_off [0:4];
    logic [3:0] f_fits;
    logic [6:0] rem_tail;

    var_bndry_hit_c = 1'b0;
    fix_len_c       = 4'd4;
    is_f16          = 1'b0;
    f_fits          = 4'd0;
    rem_tail        = 7'd0;
    for (int s = 0; s < 5; s = s + 1) begin
      f_off[s] = 7'd0;
    end

    fast_ready_c     = 1'b0;
    launch_spl_c     = 1'b0;
    launch_tail_c    = 1'b0;
    launch_fb_c      = 1'b0;
    launch_slow_c    = 1'b0;

    fp_valid_c       = 4'b0000;
    fp_strad_flag_c  = 4'b0000;
    fp_off_c         = '0;
    fp_len_c         = '0;
    fp_next_off_c    = fast_start_off_c;
    fp_strad_v_c     = 1'b0;
    fp_strad_l_c     = 4'd0;
    fp_strad_n_c     = 4'd0;
    fp_is_var_fast_c = 1'b0;
    fp_var_hit_c     = 1'b0;
    fp_ff4_pos3_c    = 6'd0;

    // Predecessor lookup in [max(0, pc_off_i - 15) .. pc_off_i - 1]
    pk_found_c = 1'b0;
    pk_off_c   = 6'd0;
    if (bndry_valid_i) begin
      for (int d = 15; d >= 1; d = d - 1) begin
        if ({1'b0, pc_off_i} >= 7'(d)) begin
          if (bndry_bits_i[pc_off_i - 6'(d)]) begin
            pk_found_c = 1'b1;
            pk_off_c   = pc_off_i - 6'(d);
          end
        end
      end
    end

    if (strad_known_c) begin
      fp_valid_c[0]      = 1'b1;
      fp_strad_flag_c[0] = 1'b1;
      fp_off_c[0]        = 6'(7'd64 - {3'd0, prev_len_eff_c});
      fp_len_c[0]        = known_splice_len_c;
    end

    if (mode_i != MODE_VAR_LUT) begin
      fast_ready_c = 1'b1;
      is_f16       = (mode_i == MODE_FIXED16);
      fix_len_c    = is_f16 ? 4'd2 : 4'd4;

      // Parallel fixed-width lane offsets (ZERO 4-step serial adder loop!)
      f_off[0] = fast_start_off_c;
      f_off[1] = fast_start_off_c + (is_f16 ? 7'd2 : 7'd4);
      f_off[2] = fast_start_off_c + (is_f16 ? 7'd4 : 7'd8);
      f_off[3] = fast_start_off_c + (is_f16 ? 7'd6 : 7'd12);
      f_off[4] = fast_start_off_c + (is_f16 ? 7'd8 : 7'd16);

      for (int s = 0; s < 4; s = s + 1) begin
        f_fits[s] = (f_off[s + 1] <= 7'd64);
      end

      if (!strad_known_c) begin
        for (int s = 0; s < 4; s = s + 1) begin
          if (f_fits[s]) begin
            fp_valid_c[s] = 1'b1;
            fp_off_c[s]   = f_off[s][5:0];
            fp_len_c[s]   = fix_len_c;
          end
        end
        if (f_fits[3]) begin
          fp_next_off_c = f_off[4];
        end else if (f_fits[2]) begin
          rem_tail = 7'd64 - f_off[3];
          fp_next_off_c = 7'd64;
          fp_strad_v_c  = (rem_tail != 7'd0);
          fp_strad_l_c  = rem_tail[3:0];
          fp_strad_n_c  = fix_len_c - rem_tail[3:0];
        end else if (f_fits[1]) begin
          rem_tail = 7'd64 - f_off[2];
          fp_next_off_c = 7'd64;
          fp_strad_v_c  = (rem_tail != 7'd0);
          fp_strad_l_c  = rem_tail[3:0];
          fp_strad_n_c  = fix_len_c - rem_tail[3:0];
        end else if (f_fits[0]) begin
          rem_tail = 7'd64 - f_off[1];
          fp_next_off_c = 7'd64;
          fp_strad_v_c  = (rem_tail != 7'd0);
          fp_strad_l_c  = rem_tail[3:0];
          fp_strad_n_c  = fix_len_c - rem_tail[3:0];
        end else begin
          rem_tail = 7'd64 - f_off[0];
          fp_next_off_c = 7'd64;
          fp_strad_v_c  = (rem_tail != 7'd0);
          fp_strad_l_c  = rem_tail[3:0];
          fp_strad_n_c  = fix_len_c - rem_tail[3:0];
        end
      end else begin
        // Lane 0 occupied by spliced straddle; up to 3 additional fixed lanes!
        for (int s = 0; s < 3; s = s + 1) begin
          if (f_fits[s]) begin
            fp_valid_c[s + 1] = 1'b1;
            fp_off_c[s + 1]   = f_off[s][5:0];
            fp_len_c[s + 1]   = fix_len_c;
          end
        end
        if (f_fits[2]) begin
          fp_next_off_c = f_off[3];
        end else if (f_fits[1]) begin
          rem_tail = 7'd64 - f_off[2];
          fp_next_off_c = 7'd64;
          fp_strad_v_c  = (rem_tail != 7'd0);
          fp_strad_l_c  = rem_tail[3:0];
          fp_strad_n_c  = fix_len_c - rem_tail[3:0];
        end else if (f_fits[0]) begin
          rem_tail = 7'd64 - f_off[1];
          fp_next_off_c = 7'd64;
          fp_strad_v_c  = (rem_tail != 7'd0);
          fp_strad_l_c  = rem_tail[3:0];
          fp_strad_n_c  = fix_len_c - rem_tail[3:0];
        end else begin
          rem_tail = 7'd64 - f_off[0];
          fp_next_off_c = 7'd64;
          fp_strad_v_c  = (rem_tail != 7'd0);
          fp_strad_l_c  = rem_tail[3:0];
          fp_strad_n_c  = fix_len_c - rem_tail[3:0];
        end
      end
    end else begin
      // Retimed VAR_LUT fast path: D0a registers raw FF4S positions directly;
      // Stage D0b computes `d0..d3` & `ok0..ok3` in parallel with `shift_64_to_15`!
      var_bndry_hit_c = bndry_valid_i && bndry_bits_i[var_start_off_c];
      fp_var_hit_c    = var_bndry_hit_c;

      if (strad_unk_c) begin
        fast_ready_c  = 1'b0;
        launch_spl_c  = 1'b1;
      end else if (strad_known_c) begin
        fast_ready_c     = 1'b1;
        fp_is_var_fast_c = 1'b1;
        fp_off_c[1]      = var_start_off_c;
        fp_off_c[2]      = ff4_pos_c[0];
        fp_off_c[3]      = ff4_pos_c[1];
        fp_ff4_pos3_c    = ff4_pos_c[2];
      end else if (var_bndry_hit_c && has_next_within_15_c) begin
        fast_ready_c     = 1'b1;
        fp_is_var_fast_c = 1'b1;
        fp_off_c[0]      = var_start_off_c;
        fp_off_c[1]      = ff4_pos_c[0];
        fp_off_c[2]      = ff4_pos_c[1];
        fp_off_c[3]      = ff4_pos_c[2];
        fp_ff4_pos3_c    = ff4_pos_c[3];
      end else if (var_bndry_hit_c && (pc_off_i >= 6'd49)) begin
        fast_ready_c  = 1'b0;
        launch_tail_c = 1'b1;
      end else begin
        fast_ready_c  = 1'b0;
        launch_fb_c   = 1'b1;
      end
    end

    launch_slow_c = req_valid_i && !flush_i && !fast_ready_c;
  end

  // -------------------------------------------------------------------------
  // Stage D0a -> D0b Pipeline Registers + Compact 2B/Cycle Micro-FSM State
  // -------------------------------------------------------------------------
  // Replicated low-fanout `st_is_idle` FFs (each drives <= 32 data FFs -> ZERO 1,099-fanout net!)
  (* keep = "true" *) logic [15:0] st_idle_line_q;
  (* keep = "true" *) logic [3:0]  st_idle_spl_q;
  logic [2:0]             st_q;
  logic [5:0]             sc_base_q;
  logic [6:0]             sc_avail_q;
  logic [3:0]             sc_pos_q;
  logic [3:0]             sc_sum_q;       // precomputed sat15(sc_pos_q + sc_pext_q) -> 2-input adder!
  logic                   sc_wait_aux_q;
  logic [3:0]             sc_btot_q;
  logic [3:0]             sc_prev_len_q;

  // Trap-2 fallback & dedicated 1-cycle ST_REPAIR working registers
  logic [5:0]             fb_start_q;
  logic                   fb_bndry_v_q;
  logic [63:0]            fb_bndry_q;
  logic                   fb_pk_found_q;
  logic [5:0]             fb_pk_off_q;
  logic                   fb_pk_exact_q;
  logic                   fb_l1_started_q;
  logic [6:0]             fb_off1_q;
  logic [6:0]             fb_off2_q;

  // Shared D0a -> D0b pipeline registers (also hold line/splice for micro-FSM!)
  logic                   d0b_valid_q;
  logic [3:0]             d0b_v_q;
  logic [3:0]             d0b_strad_flag_q;
  logic [3:0][5:0]        d0b_off_q;
  logic [3:0][5:0]        d0b_off_len_n_q; // inverted replica splits 444-fanout barrel-shift vs subtractor!
  logic [3:0][3:0]        d0b_len_q;
  logic [6:0]             d0b_next_off_q;
  logic                   d0b_strad_v_q;
  logic [3:0]             d0b_strad_l_q;
  logic [3:0]             d0b_strad_n_q;
  logic                   d0b_rep_v_q;
  logic [63:0]            d0b_rep_bits_q;
  logic [1:0]             d0b_mode_q;
  logic                   d0b_swap_q;
  logic                   d0b_var_fast_q;
  logic                   d0b_var_hit_q;
  logic [3:0]             d0b_ff4_ge_q;
  logic [5:0]             d0b_ff4_pos3_q;
  logic [63:0][7:0]       d0b_line_q;
  logic [14:0][7:0]       d0b_splice_q;

  // Single-port 1B/cycle LenLUT address mux driven purely from registered d0b_line_q / d0b_splice_q!
  logic [6:0] idx0_c;
  logic [7:0] scan_b0_c;

  always_comb begin : comb_lut_addr
    idx0_c    = {1'b0, sc_base_q} + {3'd0, sc_pos_q};
    scan_b0_c = 8'h00;

    if (st_q == ST_SCAN_SPL) begin
      scan_b0_c = (sc_pos_q < 4'd15) ? d0b_splice_q[sc_pos_q] : 8'h00;
    end else begin
      scan_b0_c = (idx0_c < 7'd64) ? d0b_line_q[idx0_c[5:0]] : 8'h00;
    end

    lut_rd_req_o   = (st_q != ST_IDLE) && (st_q != ST_REPAIR);
    lut_rd_addr0_o = scan_b0_c[LUT_IDX_W-1:0];
  end

  // Compact 1B/cycle scanner step (~7 levels! Uses precomputed `sc_sum_q`!)
  logic       scan_done_c;
  logic       scan_known_c;
  logic [3:0] scan_len_c;
  logic [3:0] scan_next_pos_c;
  logic [3:0] scan_next_sum_c;
  logic       scan_next_wait_aux_c;
  logic [3:0] scan_next_btot_c;

  always_comb begin : comb_scan_step
    logic [5:0] d0_c;
    logic [3:0] b0_raw, base0_c, base0_aux_c, btot0_c;

    d0_c        = lut_rd_desc0_i;
    b0_raw      = d0_c[3:0];
    base0_c     = (b0_raw == 4'd0) ? 4'd1 : b0_raw;
    base0_aux_c = (base0_c < 4'd2) ? 4'd2 : base0_c;
    btot0_c     = 4'd2;

    scan_done_c          = 1'b0;
    scan_known_c         = 1'b1;
    scan_len_c           = 4'd1;
    scan_next_pos_c      = sc_pos_q;
    scan_next_sum_c      = sc_sum_q;
    scan_next_wait_aux_c = 1'b0;
    scan_next_btot_c     = sc_btot_q;

    if (sc_wait_aux_q) begin
      if ({3'd0, sc_pos_q} >= sc_avail_q) begin
        scan_done_c  = 1'b1;
        scan_known_c = 1'b0;
        scan_len_c   = 4'd15;
      end else begin
        scan_done_c  = 1'b1;
        scan_known_c = 1'b1;
        scan_len_c   = clamp15({2'd0, sc_btot_q} + {2'd0, b0_raw});
      end
    end else if ({3'd0, sc_pos_q} >= sc_avail_q) begin
      scan_done_c  = 1'b1;
      scan_known_c = 1'b0;
      scan_len_c   = 4'd15;
    end else if (d0_c[5] && (sc_pos_q < 4'd14)) begin
      scan_done_c     = 1'b0;
      scan_next_pos_c = sc_pos_q + 4'd1;
      scan_next_sum_c = sat15_5({1'b0, sc_sum_q} + {1'b0, b0_raw} + 5'd1);
    end else if (!d0_c[5] && d0_c[4] && (sc_pos_q < 4'd14)) begin
      btot0_c = clamp15({2'd0, sc_sum_q} + {2'd0, base0_aux_c});
      if (({3'd0, sc_pos_q} + 7'd1) >= sc_avail_q) begin
        scan_done_c  = 1'b1;
        scan_known_c = 1'b0;
        scan_len_c   = 4'd15;
      end else begin
        scan_done_c          = 1'b0;
        scan_next_pos_c      = sc_pos_q + 4'd1;
        scan_next_wait_aux_c = 1'b1;
        scan_next_btot_c     = btot0_c;
      end
    end else begin
      scan_done_c  = 1'b1;
      scan_known_c = 1'b1;
      scan_len_c   = clamp15({2'd0, sc_sum_q} + {2'd0, base0_c});
    end
  end

  // Dedicated 1-cycle P0-1 sound boundary repair builder (fed purely from FFs -> ~6 levels!)
  logic [63:0] st_repair_bits_c;

  always_comb begin : comb_sound_repair
    logic fb_reconverged_c;

    fb_reconverged_c = fb_bndry_v_q && (fb_off2_q < 7'd64) && fb_bndry_q[fb_off2_q[5:0]];
    st_repair_bits_c = fb_bndry_v_q ? fb_bndry_q : 64'd0;

    for (int b = 0; b < 64; b = b + 1) begin
      if (7'(b) < {1'b0, fb_start_q}) begin
        // P0-1: Clear ALL bits in [max(0, fb_start - 15) .. fb_start - 1]
        // UNLESS pk_exact_q (`pk + true_len(pk) == fb_start`)!
        if (({1'b0, fb_start_q} - 7'(b)) <= 7'd15) begin
          if (!fb_pk_exact_q) begin
            st_repair_bits_c[b] = 1'b0;
          end
        end
      end else if (7'(b) == {1'b0, fb_start_q}) begin
        st_repair_bits_c[b] = 1'b1;
      end else if (7'(b) < fb_off1_q) begin
        st_repair_bits_c[b] = 1'b0;
      end else if (fb_l1_started_q && (7'(b) == fb_off1_q)) begin
        st_repair_bits_c[b] = 1'b1;
      end else if (fb_l1_started_q && (7'(b) < fb_off2_q)) begin
        st_repair_bits_c[b] = 1'b0;
      end else if (fb_l1_started_q && (fb_off2_q < 7'd64) && (7'(b) == fb_off2_q)) begin
        // Proven boundary at exact end of fb1 -> enables 4-wide FFS on subsequent hits!
        st_repair_bits_c[b] = 1'b1;
      end else begin
        // b > fb_off2 (or b >= fb_off1 when fb1 did not start): keep ONLY on convergence!
        if (!fb_reconverged_c) begin
          st_repair_bits_c[b] = 1'b0;
        end
      end
    end
  end

  // R2-P2-2: Downstream response backpressure (`out_stall_c`) holds Stage D0b intact
  // with per-group low-fanout capture enables (max fanout <= 32 on `d0b_line_q`!)
  logic        out_stall_c;
  (* keep = "true" *) logic [15:0] cap_line_en_c;
  (* keep = "true" *) logic [3:0]  cap_spl_en_c;

  assign out_stall_c = d0b_valid_q && !resp_ready_i;

  always_comb begin : comb_cap_en_split
    for (int g = 0; g < 16; g = g + 1) begin
      cap_line_en_c[g] = st_idle_line_q[g] && !out_stall_c;
    end
    for (int g = 0; g < 4; g = g + 1) begin
      cap_spl_en_c[g] = st_idle_spl_q[g] && !out_stall_c;
    end
  end

  // Data-only pipeline storage (NO synchronous reset, low-fanout replicated idle enables!)
  always_ff @(posedge clk_i) begin : ff_d0a_data
    for (int g = 0; g < 16; g = g + 1) begin
      if (cap_line_en_c[g]) begin
        for (int k = 0; k < 4; k = k + 1) begin
          d0b_line_q[g*4 + k] <= in_line_bytes_w[g*4 + k];
        end
      end
    end
    for (int g = 0; g < 4; g = g + 1) begin
      if (cap_spl_en_c[g]) begin
        for (int k = 0; k < 4; k = k + 1) begin
          if ((g*4 + k) < 15) begin
            d0b_splice_q[g*4 + k] <= splice_raw_c[g*4 + k];
          end
        end
      end
    end
    if (cap_spl_en_c[0]) begin
      fb_bndry_q <= bndry_bits_i;
    end
    if ((st_q == ST_REPAIR) && !out_stall_c) begin
      d0b_rep_bits_q <= st_repair_bits_c;
    end
  end

  // Sequential Stage D0a control pipeline & compact micro-FSM
  always_ff @(posedge clk_i) begin : ff_d0a_fsm
    if (!rst_n_i || flush_i) begin
      st_q             <= ST_IDLE;
      st_idle_line_q   <= 16'hFFFF;
      st_idle_spl_q    <= 4'hF;
      sc_base_q        <= 6'd0;
      sc_avail_q       <= 7'd0;
      sc_pos_q         <= 4'd0;
      sc_sum_q         <= 4'd0;
      sc_wait_aux_q    <= 1'b0;
      sc_btot_q        <= 4'd0;
      sc_prev_len_q    <= 4'd1;

      fb_start_q       <= 6'd0;
      fb_bndry_v_q     <= 1'b0;
      fb_pk_found_q    <= 1'b0;
      fb_pk_off_q      <= 6'd0;
      fb_pk_exact_q    <= 1'b0;
      fb_l1_started_q  <= 1'b0;
      fb_off1_q        <= 7'd64;
      fb_off2_q        <= 7'd64;

      d0b_valid_q      <= 1'b0;
      d0b_v_q          <= 4'b0000;
      d0b_strad_flag_q <= 4'b0000;
      d0b_off_q        <= '0;
      d0b_off_len_n_q  <= '1;
      d0b_len_q        <= '0;
      d0b_next_off_q   <= 7'd0;
      d0b_strad_v_q    <= 1'b0;
      d0b_strad_l_q    <= 4'd0;
      d0b_strad_n_q    <= 4'd0;
      d0b_rep_v_q      <= 1'b0;
      d0b_mode_q       <= 2'd0;
      d0b_swap_q       <= 1'b0;
      d0b_var_fast_q   <= 1'b0;
      d0b_var_hit_q    <= 1'b0;
      d0b_ff4_ge_q     <= 4'b0000;
      d0b_ff4_pos3_q   <= 6'd0;
    end else if (!out_stall_c) begin
      case (st_q)
        ST_IDLE: begin
          if (req_valid_i && fast_ready_c) begin
            // 100% II=1 fast path -> capture directly into Stage D0b!
            d0b_valid_q      <= 1'b1;
            d0b_v_q          <= fp_valid_c;
            d0b_strad_flag_q <= fp_strad_flag_c;
            d0b_off_q        <= fp_off_c;
            d0b_off_len_n_q  <= ~fp_off_c;
            d0b_len_q        <= fp_len_c;
            d0b_next_off_q   <= fp_next_off_c;
            d0b_strad_v_q    <= fp_strad_v_c;
            d0b_strad_l_q    <= fp_strad_l_c;
            d0b_strad_n_q    <= fp_strad_n_c;
            d0b_rep_v_q      <= 1'b0;
            d0b_mode_q       <= mode_i;
            d0b_swap_q       <= endian_swap_i;
            d0b_var_fast_q   <= fp_is_var_fast_c;
            d0b_var_hit_q    <= fp_var_hit_c;
            d0b_ff4_ge_q     <= ff4_ge_c;
            d0b_ff4_pos3_q   <= fp_ff4_pos3_c;
          end else if (launch_slow_c) begin
            st_idle_line_q   <= 16'h0000;
            st_idle_spl_q    <= 4'h0;
            d0b_valid_q      <= 1'b0;
            d0b_v_q          <= 4'b0000;
            d0b_strad_flag_q <= 4'b0000;
            d0b_off_q        <= '0;
            d0b_off_len_n_q  <= '1;
            d0b_len_q        <= '0;
            d0b_next_off_q   <= 7'd0;
            d0b_strad_v_q    <= 1'b0;
            d0b_strad_l_q    <= 4'd0;
            d0b_strad_n_q    <= 4'd0;
            d0b_rep_v_q      <= 1'b0;
            d0b_mode_q       <= mode_i;
            d0b_swap_q       <= endian_swap_i;
            d0b_var_fast_q   <= 1'b0;
            d0b_var_hit_q    <= 1'b0;
            d0b_ff4_ge_q     <= 4'b0000;
            d0b_ff4_pos3_q   <= 6'd0;

            sc_pos_q         <= 4'd0;
            sc_sum_q         <= 4'd0;
            sc_wait_aux_q    <= 1'b0;
            sc_btot_q        <= 4'd0;
            sc_prev_len_q    <= prev_len_eff_c;

            if (launch_spl_c) begin
              st_q       <= ST_SCAN_SPL;
              sc_base_q  <= 6'd0;
              sc_avail_q <= 7'd15;
            end else if (launch_tail_c) begin
              st_q       <= ST_SCAN_TAIL;
              sc_base_q  <= pc_off_i;
              sc_avail_q <= 7'd64 - {1'b0, pc_off_i};
            end else if (launch_fb_c) begin
              st_q            <= ST_SCAN_FB0;
              sc_base_q       <= pc_off_i;
              sc_avail_q      <= 7'd64 - {1'b0, pc_off_i};
              fb_start_q      <= pc_off_i;
              fb_bndry_v_q    <= bndry_valid_i;
              fb_pk_found_q   <= pk_found_c;
              fb_pk_off_q     <= pk_off_c;
              fb_pk_exact_q   <= 1'b0;
              fb_l1_started_q <= 1'b0;
              fb_off1_q       <= 7'd64;
              fb_off2_q       <= 7'd64;
            end
          end else begin
            d0b_valid_q <= 1'b0;
          end
        end

        ST_SCAN_SPL: begin
          if (!scan_done_c) begin
            sc_pos_q      <= scan_next_pos_c;
            sc_sum_q      <= scan_next_sum_c;
            sc_wait_aux_q <= scan_next_wait_aux_c;
            sc_btot_q     <= scan_next_btot_c;
          end else begin
            d0b_valid_q         <= 1'b1;
            d0b_v_q[0]          <= 1'b1;
            d0b_strad_flag_q[0] <= 1'b1;
            d0b_off_q[0]        <= 6'(7'd64 - {3'd0, sc_prev_len_q});
            d0b_off_len_n_q[0]  <= ~(6'(7'd64 - {3'd0, sc_prev_len_q}));
            if (!scan_known_c || (scan_len_c <= sc_prev_len_q)) begin
              d0b_len_q[0]   <= sc_prev_len_q + 4'd1;
              d0b_next_off_q <= 7'd1;
            end else begin
              d0b_len_q[0]   <= scan_len_c;
              d0b_next_off_q <= {3'd0, scan_len_c - sc_prev_len_q};
            end
            st_q           <= ST_IDLE;
            st_idle_line_q <= 16'hFFFF;
            st_idle_spl_q  <= 4'hF;
          end
        end

        ST_SCAN_TAIL: begin
          if (!scan_done_c) begin
            sc_pos_q      <= scan_next_pos_c;
            sc_sum_q      <= scan_next_sum_c;
            sc_wait_aux_q <= scan_next_wait_aux_c;
            sc_btot_q     <= scan_next_btot_c;
          end else begin
            d0b_valid_q <= 1'b1;
            if (!scan_known_c) begin
              d0b_strad_v_q  <= 1'b1;
              d0b_strad_l_q  <= sc_avail_q[3:0];
              d0b_strad_n_q  <= 4'd0;
              d0b_next_off_q <= 7'd64;
            end else if ({3'd0, scan_len_c} <= sc_avail_q) begin
              d0b_v_q[0]         <= 1'b1;
              d0b_off_q[0]       <= sc_base_q;
              d0b_off_len_n_q[0] <= ~sc_base_q;
              d0b_len_q[0]       <= scan_len_c;
              d0b_next_off_q <= {1'b0, sc_base_q} + {3'd0, scan_len_c};
            end else begin
              d0b_strad_v_q  <= 1'b1;
              d0b_strad_l_q  <= sc_avail_q[3:0];
              d0b_strad_n_q  <= scan_len_c - sc_avail_q[3:0];
              d0b_next_off_q <= 7'd64;
            end
            st_q           <= ST_IDLE;
            st_idle_line_q <= 16'hFFFF;
            st_idle_spl_q  <= 4'hF;
          end
        end

        ST_SCAN_FB0: begin
          if (!scan_done_c) begin
            sc_pos_q      <= scan_next_pos_c;
            sc_sum_q      <= scan_next_sum_c;
            sc_wait_aux_q <= scan_next_wait_aux_c;
            sc_btot_q     <= scan_next_btot_c;
          end else begin
            if (!scan_known_c || ({3'd0, scan_len_c} > sc_avail_q)) begin
              d0b_strad_v_q   <= 1'b1;
              d0b_strad_l_q   <= sc_avail_q[3:0];
              d0b_strad_n_q   <= scan_known_c ? (scan_len_c - sc_avail_q[3:0]) : 4'd0;
              d0b_next_off_q  <= 7'd64;
              fb_l1_started_q <= 1'b0;
              fb_off1_q       <= 7'd64;
              fb_off2_q       <= 7'd64;
              if (fb_pk_found_q) begin
                st_q          <= ST_SCAN_PK;
                sc_base_q     <= fb_pk_off_q;
                sc_avail_q    <= 7'd64 - {1'b0, fb_pk_off_q};
                sc_pos_q      <= 4'd0;
                sc_sum_q      <= 4'd0;
                sc_wait_aux_q <= 1'b0;
                sc_btot_q     <= 4'd0;
              end else begin
                fb_pk_exact_q <= 1'b0;
                st_q          <= ST_REPAIR;
              end
            end else begin
              d0b_v_q[0]         <= 1'b1;
              d0b_off_q[0]       <= fb_start_q;
              d0b_off_len_n_q[0] <= ~fb_start_q;
              d0b_len_q[0]       <= scan_len_c;
              d0b_next_off_q <= {1'b0, fb_start_q} + {3'd0, scan_len_c};
              fb_off1_q      <= {1'b0, fb_start_q} + {3'd0, scan_len_c};
              fb_off2_q      <= {1'b0, fb_start_q} + {3'd0, scan_len_c};

              if ({3'd0, scan_len_c} < sc_avail_q) begin
                fb_l1_started_q <= 1'b1;
                st_q            <= ST_SCAN_FB1;
                sc_base_q       <= fb_start_q + {2'd0, scan_len_c};
                sc_avail_q      <= sc_avail_q - {3'd0, scan_len_c};
                sc_pos_q        <= 4'd0;
                sc_sum_q        <= 4'd0;
                sc_wait_aux_q   <= 1'b0;
                sc_btot_q       <= 4'd0;
              end else if (fb_pk_found_q) begin
                fb_l1_started_q <= 1'b0;
                st_q            <= ST_SCAN_PK;
                sc_base_q       <= fb_pk_off_q;
                sc_avail_q      <= 7'd64 - {1'b0, fb_pk_off_q};
                sc_pos_q        <= 4'd0;
                sc_sum_q        <= 4'd0;
                sc_wait_aux_q   <= 1'b0;
                sc_btot_q       <= 4'd0;
              end else begin
                fb_l1_started_q <= 1'b0;
                fb_pk_exact_q   <= 1'b0;
                st_q            <= ST_REPAIR;
              end
            end
          end
        end

        ST_SCAN_FB1: begin
          if (!scan_done_c) begin
            sc_pos_q      <= scan_next_pos_c;
            sc_sum_q      <= scan_next_sum_c;
            sc_wait_aux_q <= scan_next_wait_aux_c;
            sc_btot_q     <= scan_next_btot_c;
          end else begin
            if (!scan_known_c || ({3'd0, scan_len_c} > sc_avail_q)) begin
              d0b_strad_v_q  <= 1'b1;
              d0b_strad_l_q  <= sc_avail_q[3:0];
              d0b_strad_n_q  <= scan_known_c ? (scan_len_c - sc_avail_q[3:0]) : 4'd0;
              d0b_next_off_q <= 7'd64;
              fb_off2_q      <= 7'd64;
            end else begin
              d0b_v_q[1]         <= 1'b1;
              d0b_off_q[1]       <= sc_base_q;
              d0b_off_len_n_q[1] <= ~sc_base_q;
              d0b_len_q[1]       <= scan_len_c;
              d0b_next_off_q <= {1'b0, sc_base_q} + {3'd0, scan_len_c};
              fb_off2_q      <= {1'b0, sc_base_q} + {3'd0, scan_len_c};
            end
            if (fb_pk_found_q) begin
              st_q          <= ST_SCAN_PK;
              sc_base_q     <= fb_pk_off_q;
              sc_avail_q    <= 7'd64 - {1'b0, fb_pk_off_q};
              sc_pos_q      <= 4'd0;
              sc_sum_q      <= 4'd0;
              sc_wait_aux_q <= 1'b0;
              sc_btot_q     <= 4'd0;
            end else begin
              fb_pk_exact_q <= 1'b0;
              st_q          <= ST_REPAIR;
            end
          end
        end

        ST_SCAN_PK: begin
          if (!scan_done_c) begin
            sc_pos_q      <= scan_next_pos_c;
            sc_sum_q      <= scan_next_sum_c;
            sc_wait_aux_q <= scan_next_wait_aux_c;
            sc_btot_q     <= scan_next_btot_c;
          end else begin
            fb_pk_exact_q <= scan_known_c &&
                             (({1'b0, fb_pk_off_q} + {3'd0, scan_len_c}) == {1'b0, fb_start_q});
            st_q          <= ST_REPAIR;
          end
        end

        ST_REPAIR: begin
          d0b_valid_q    <= 1'b1;
          d0b_rep_v_q    <= 1'b1;
          st_q           <= ST_IDLE;
          st_idle_line_q <= 16'hFFFF;
          st_idle_spl_q  <= 4'hF;
        end

        default: begin
          st_q           <= ST_IDLE;
          st_idle_line_q <= 16'hFFFF;
          st_idle_spl_q  <= 4'hF;
        end
      endcase
    end
  end

  // -------------------------------------------------------------------------
  // Stage D0b: Registered 4x Logarithmic Byte Extraction & Endian Pack (~10 lvls)
  // -------------------------------------------------------------------------
  assign resp_valid_o = d0b_valid_q && !flush_i;
  assign busy_o       = (st_q != ST_IDLE) || out_stall_c;

  always_comb begin : comb_d0b_extract
    logic [3:0][14:0][7:0] lane_raw_c;
    logic [3:0]            base_v_c;
    logic [3:0][5:0]       base_off_c;
    logic [3:0][3:0]       eff_len_c;
    logic [6:0]            eff_next_c;
    logic [3:0]            eff_strad_l_c;
    logic                  eff_v_c;
    logic [3:0][5:0]       off_len_c;
    logic [5:0]            vd0_c, vd1_c, vd2_c, vd3_c;
    logic                  vok0_c, vok1_c, vok2_c, vok3_c;

    lane_raw_c    = '0;
    eff_v_c       = d0b_valid_q && !flush_i;
    off_len_c     = ~d0b_off_len_n_q;
    base_v_c      = d0b_v_q;
    base_off_c    = off_len_c;
    eff_len_c     = d0b_len_q;
    eff_next_c    = d0b_next_off_q;
    eff_strad_l_c = d0b_strad_l_q;
    vd0_c         = 6'd0;
    vd1_c         = 6'd0;
    vd2_c         = 6'd0;
    vd3_c         = 6'd0;
    vok0_c        = 1'b0;
    vok1_c        = 1'b0;
    vok2_c        = 1'b0;
    vok3_c        = 1'b0;

    // Retimed VAR_LUT fast-path length/valid resolve in parallel with shift_64_to_15!
    if (d0b_var_fast_q) begin
      if (d0b_strad_flag_q[0]) begin
        vd0_c  = off_len_c[2]   - off_len_c[1];
        vd1_c  = off_len_c[3]   - off_len_c[2];
        vd2_c  = d0b_ff4_pos3_q - off_len_c[3];
        vok0_c = d0b_var_hit_q && d0b_ff4_ge_q[0] && !(|vd0_c[5:4]);
        vok1_c = vok0_c && d0b_ff4_ge_q[1] && !(|vd1_c[5:4]);
        vok2_c = vok1_c && d0b_ff4_ge_q[2] && !(|vd2_c[5:4]);

        base_v_c     = {vok2_c, vok1_c, vok0_c, 1'b1};
        eff_len_c[0] = d0b_len_q[0];
        eff_len_c[1] = vok0_c ? vd0_c[3:0] : 4'd0;
        eff_len_c[2] = vok1_c ? vd1_c[3:0] : 4'd0;
        eff_len_c[3] = vok2_c ? vd2_c[3:0] : 4'd0;
        eff_next_c   = vok2_c ? {1'b0, d0b_ff4_pos3_q} :
                       (vok1_c ? {1'b0, off_len_c[3]} :
                       (vok0_c ? {1'b0, off_len_c[2]} : {1'b0, off_len_c[1]}));
      end else begin
        vd0_c  = off_len_c[1]   - off_len_c[0];
        vd1_c  = off_len_c[2]   - off_len_c[1];
        vd2_c  = off_len_c[3]   - off_len_c[2];
        vd3_c  = d0b_ff4_pos3_q - off_len_c[3];
        vok0_c = d0b_ff4_ge_q[0] && !(|vd0_c[5:4]);
        vok1_c = vok0_c && d0b_ff4_ge_q[1] && !(|vd1_c[5:4]);
        vok2_c = vok1_c && d0b_ff4_ge_q[2] && !(|vd2_c[5:4]);
        vok3_c = vok2_c && d0b_ff4_ge_q[3] && !(|vd3_c[5:4]);

        base_v_c     = {vok3_c, vok2_c, vok1_c, vok0_c};
        eff_len_c[0] = vok0_c ? vd0_c[3:0] : 4'd0;
        eff_len_c[1] = vok1_c ? vd1_c[3:0] : 4'd0;
        eff_len_c[2] = vok2_c ? vd2_c[3:0] : 4'd0;
        eff_len_c[3] = vok3_c ? vd3_c[3:0] : 4'd0;
        eff_next_c   = vok3_c ? {1'b0, d0b_ff4_pos3_q} :
                       (vok2_c ? {1'b0, off_len_c[3]} :
                       (vok1_c ? {1'b0, off_len_c[2]} : {1'b0, off_len_c[1]}));
      end
      for (int l = 0; l < 4; l = l + 1) begin
        if (!base_v_c[l]) begin
          base_off_c[l] = 6'd0;
        end
      end
    end

`ifdef MOSAIC_D0_MUTANT_DROP_LAST_BYTE
    // NEGATIVE CONTROL: silently drops byte 63 at the end of a 64B cache line
    if (eff_v_c && (eff_next_c == 7'd64)) begin
      if (d0b_strad_v_q && (eff_strad_l_c > 4'd0)) begin
        eff_strad_l_c = eff_strad_l_c - 4'd1;
      end else if (base_v_c[3] && (eff_len_c[3] > 4'd0)) begin
        eff_len_c[3] = eff_len_c[3] - 4'd1;
      end else if (base_v_c[2] && (eff_len_c[2] > 4'd0)) begin
        eff_len_c[2] = eff_len_c[2] - 4'd1;
      end else if (base_v_c[1] && (eff_len_c[1] > 4'd0)) begin
        eff_len_c[1] = eff_len_c[1] - 4'd1;
      end else if (base_v_c[0] && (eff_len_c[0] > 4'd0)) begin
        eff_len_c[0] = eff_len_c[0] - 4'd1;
      end
    end
`endif

    for (int l = 0; l < 4; l = l + 1) begin
      if ((l == 0) && d0b_strad_flag_q[0]) begin
        lane_raw_c[l] = d0b_splice_q;
      end else begin
        lane_raw_c[l] = shift_64_to_15(d0b_line_q, d0b_off_q[l]);
      end
      out_bytes_o[l] = (eff_v_c && base_v_c[l])
                       ? pack_insn_bytes(lane_raw_c[l], eff_len_c[l], d0b_mode_q, d0b_swap_q)
                       : 128'd0;
    end

    out_valid_o         = eff_v_c ? base_v_c         : 4'b0000;
    out_straddled_o     = eff_v_c ? d0b_strad_flag_q : 4'b0000;
    out_off_o           = eff_v_c ? base_off_c       : '0;
    out_len_o           = eff_v_c ? eff_len_c        : '0;
    next_off_o          = eff_v_c ? eff_next_c       : 7'd0;
    line_done_o         = eff_v_c && (eff_next_c >= 7'd64);
    straddle_valid_o    = eff_v_c && d0b_strad_v_q;
    straddle_bytes_o    = (eff_v_c && d0b_strad_v_q)
                          ? shift_tail_14(d0b_line_q, eff_strad_l_c)
                          : 120'd0;
    straddle_len_o      = (eff_v_c && d0b_strad_v_q) ? eff_strad_l_c : 4'd0;
    straddle_need_o     = (eff_v_c && d0b_strad_v_q) ? d0b_strad_n_q : 4'd0;
    repair_valid_o      = eff_v_c && d0b_rep_v_q;
    repair_bndry_bits_o = (eff_v_c && d0b_rep_v_q) ? d0b_rep_bits_q : 64'd0;
  end

endmodule : mosaic_chimera_d0_slicer

`default_nettype wire
`endif // MOSAIC_CHIMERA_D0_SLICER_SV_
