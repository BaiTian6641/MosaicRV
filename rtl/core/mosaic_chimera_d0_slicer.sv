// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 Chimera-Omni v3.1 -- Single-Cycle 4-Wide II=1 Instruction Slicer
// (`rtl/core/mosaic_chimera_d0_slicer.sv`)
// ============================================================================
// Purely combinational single-cycle 4-wide (`II=1`) instruction slicer (`D0`)
// supporting fixed-width and variable-length programmable guest packs:
//   - Fast Path (`VAR_LUT` with `bndry_valid_i && bndry_bits_i[pc_off_i]`):
//     4-way cascaded 15-bit priority-encoded Find-First-Set (FFS) over
//     `bndry_bits_i[63:0]` -> slices up to 4 instructions (1..15B each) in 1
//     cycle with optional programmable 16b/32b endian byte swap.
//   - Cross-Line Straddle Splicing: splices incoming residue from the previous
//     64B cache line (`prev_straddle_*_i`, 1..14B, supporting both known-need
//     and prefix/aux-straddle unknown-need resolution) into lane 0 before
//     slicing remaining lanes 1..3 in the same cycle.
//   - Overlapping / Mid-Instruction Jump Fallback (Zero-Deadlock Guarantee):
//     When `VAR_LUT` encounters `!bndry_valid_i || !bndry_bits_i[start_off]`,
//     never stalls or deadlocks; smoothly falls back to 2-wide `LenLUT`
//     slicing from exact offset AND emits `repair_valid_o` + sound repaired
//     `repair_bndry_bits_o[63:0]` so subsequent hits execute at full 4-wide
//     FFS speed.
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
    parameter int unsigned LUT_IDX_W     = 8,
    localparam int unsigned LUT_ENTRIES  = (1 << LUT_IDX_W)
) (
    // 64B L1I cache line & fetch offset
    input  logic [511:0]                line_data_i,
    input  logic [5:0]                  pc_off_i,
    input  logic                        bndry_valid_i,
    input  logic [63:0]                 bndry_bits_i,

    // Pack mode, programmable endian swap, and LenLUT query table
    input  logic [1:0]                  mode_i,
    input  logic                        endian_swap_i,
    input  logic [LUT_ENTRIES-1:0][5:0] len_lut_i,

    // Incoming cross-line straddle residue from previous cache line
    input  logic                        prev_straddle_valid_i,
    input  logic [119:0]                prev_straddle_bytes_i,
    input  logic [3:0]                  prev_straddle_len_i,
    input  logic [3:0]                  prev_straddle_need_i,

    // 4-wide sliced instruction bundle outputs
    output logic [3:0]                  out_valid_o,
    output logic [3:0]                  out_straddled_o,
    output logic [3:0][5:0]             out_off_o,
    output logic [3:0][3:0]             out_len_o,
    output logic [3:0][127:0]           out_bytes_o,

    // Fetch advancement & outgoing cross-line straddle residue
    output logic [6:0]                  next_off_o,
    output logic                        line_done_o,
    output logic                        straddle_valid_o,
    output logic [119:0]                straddle_bytes_o,
    output logic [3:0]                  straddle_len_o,
    output logic [3:0]                  straddle_need_o,

    // In-place boundary-table repair writeback (on VAR_LUT fallback)
    output logic                        repair_valid_o,
    output logic [63:0]                 repair_bndry_bits_o
);

  localparam logic [1:0] MODE_FIXED32    = 2'd0;
  localparam logic [1:0] MODE_FIXED16    = 2'd1;
  localparam logic [1:0] MODE_VAR_LUT    = 2'd2;
  localparam logic [1:0] MODE_FIXED32_BE = 2'd3;

  // Saturate 6-bit length sum to [1, 15]
  function automatic logic [3:0] clamp15(input logic [5:0] v);
    if (v >= 6'd15) begin
      return 4'd15;
    end else if (v == 6'd0) begin
      return 4'd1;
    end else begin
      return v[3:0];
    end
  endfunction

  // Saturate 5-bit prefix-extra accumulator to 15
  function automatic logic [3:0] sat15_5(input logic [4:0] v);
    if (v >= 5'd15) begin
      return 4'd15;
    end else begin
      return v[3:0];
    end
  endfunction

  // Extract 1 byte from 64B cache line as an 8-bit 64:1 byte mux (avoids 512b barrel shift)
  function automatic logic [7:0] get_line_byte(
      input logic [511:0] line_d,
      input logic [5:0]   idx
  );
    logic [63:0][7:0] line_bytes;
    line_bytes = line_d;
    return line_bytes[idx];
  endfunction

  // Compute exact VAR_LUT instruction length from a 6-byte window `w[0..5]`,
  // given `avail` valid bytes remaining in the current stream (`1..64`).
  // Returns `{len_known, len[3:0]}`:
  //   - `len_known == 1'b1`: exact total length `len` in `[1..15]` (may exceed
  //     `avail`, indicating a known-length cross-line straddle).
  //   - `len_known == 1'b0`: prefixes or opcode+aux ran past `avail`, so the
  //     instruction straddles into the next line with `straddle_need = 0`.
  function automatic logic [4:0] eval_var_len_6b(
      input logic [5:0][7:0]          win_b,
      input logic [6:0]               avail,
      input logic [LUT_ENTRIES-1:0][5:0] lut
  );
    logic [5:0][5:0] desc;
    logic [2:0]      pcnt;
    logic [3:0]      pext;
    logic            done;
    logic            known;
    logic [3:0]      tot_len;
    logic [3:0]      d_base_raw;
    logic [3:0]      d_base;
    logic [3:0]      d_base_aux;
    logic [3:0]      btot;

    for (int k = 0; k < 6; k = k + 1) begin
      desc[k] = lut[win_b[k][LUT_IDX_W-1:0]];
    end

    pcnt       = 3'd0;
    pext       = 4'd0;
    done       = 1'b0;
    known      = 1'b1;
    tot_len    = 4'd1;
    d_base_raw = 4'd0;
    d_base     = 4'd1;
    d_base_aux = 4'd2;
    btot       = 4'd2;

    for (int p = 0; p < 5; p = p + 1) begin
      if (!done) begin
        if (7'(p) >= avail) begin
          // Ran past end of line before seeing terminating opcode byte
          known   = 1'b0;
          tot_len = 4'd15;
          done    = 1'b1;
        end else if (desc[p][5] && (p < 4)) begin
          // Prefix byte (up to 4 consecutive prefixes)
          pcnt = pcnt + 3'd1;
          pext = sat15_5({1'b0, pext} + {1'b0, desc[p][3:0]});
        end else begin
          // Primary opcode byte (or 5th-byte prefix cap termination)
          d_base_raw = desc[p][3:0];
          d_base     = (d_base_raw == 4'd0) ? 4'd1 : d_base_raw;
          d_base_aux = (d_base < 4'd2) ? 4'd2 : d_base;
          if (!desc[p][5] && desc[p][4]) begin
            // Requires auxiliary length byte at p + 1
            if (7'(p + 1) >= avail) begin
              known   = 1'b0;
              tot_len = 4'd15;
              done    = 1'b1;
            end else begin
              btot    = clamp15({3'd0, pcnt} + {2'd0, d_base_aux} + {2'd0, pext});
              tot_len = clamp15({2'd0, btot} + {2'd0, desc[p + 1][3:0]});
              known   = 1'b1;
              done    = 1'b1;
            end
          end else begin
            tot_len = clamp15({3'd0, pcnt} + {2'd0, d_base} + {2'd0, pext});
            known   = 1'b1;
            done    = 1'b1;
          end
        end
      end
    end

    return {known, tot_len};
  endfunction

  // Extract 6 consecutive bytes from 64B line starting at `off` (zero-padded past 63)
  function automatic logic [5:0][7:0] extract_6b(
      input logic [511:0] line_d,
      input logic [5:0]   off
  );
    logic [5:0][7:0] res;
    for (int k = 0; k < 6; k = k + 1) begin
      logic [6:0] idx;
      idx = {1'b0, off} + 7'(k);
      if (idx < 7'd64) begin
        res[k] = get_line_byte(line_d, idx[5:0]);
      end else begin
        res[k] = 8'h00;
      end
    end
    return res;
  endfunction

  // Extract up to 15 instruction bytes starting at `off` with length `len` and
  // optional programmable 16b/32b endian swap (upper unused bytes strictly 0)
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
    do_swap32 = ((mode == MODE_FIXED32_BE) || (swap_en && (mode == MODE_FIXED32 || mode == MODE_VAR_LUT))) &&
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

  // Extract 15 raw bytes from line starting at `off`
  function automatic logic [14:0][7:0] extract_15b(
      input logic [511:0] line_d,
      input logic [5:0]   off
  );
    logic [14:0][7:0] res;
    for (int k = 0; k < 15; k = k + 1) begin
      logic [6:0] idx;
      idx = {1'b0, off} + 7'(k);
      if (idx < 7'd64) begin
        res[k] = get_line_byte(line_d, idx[5:0]);
      end else begin
        res[k] = 8'h00;
      end
    end
    return res;
  endfunction

  // 15-bit priority-encoded Find-First-Set on `bndry_bits[off+1 .. off+15]`.
  // Returns `{found, delta[3:0]}` where `delta` is in `1..15` if found.
  function automatic logic [4:0] ffs_next_15(
      input logic [63:0] bbits,
      input logic [5:0]  off
  );
    logic [14:0] win;
    logic        found;
    logic [3:0]  delta;

    for (int d = 0; d < 15; d = d + 1) begin
      logic [6:0] idx;
      idx    = {1'b0, off} + 7'(d + 1);
      win[d] = (idx < 7'd64) ? bbits[idx[5:0]] : 1'b0;
    end

    found = 1'b0;
    delta = 4'd0;
    for (int d = 14; d >= 0; d = d - 1) begin
      if (win[d]) begin
        found = 1'b1;
        delta = 4'(d + 1);
      end
    end
    return {found, delta};
  endfunction

  // Highest set bit strictly below `off` in `bbits` (for sound repair overlap check).
  // Returns `{found, prev_idx[5:0]}`.
  function automatic logic [6:0] find_prev_set(
      input logic [63:0] bbits,
      input logic [5:0]  off
  );
    logic       found;
    logic [5:0] idx;
    found = 1'b0;
    idx   = 6'd0;
    for (int b = 0; b < 64; b = b + 1) begin
      if ((6'(b) < off) && bbits[b]) begin
        found = 1'b1;
        idx   = 6'(b);
      end
    end
    return {found, idx};
  endfunction

  // -------------------------------------------------------------------------
  // Main Single-Cycle Slicing, Cross-Line Straddle Splice, & Repair Datapath
  // -------------------------------------------------------------------------
  always_comb begin : comb_d0_slice
    logic [3:0]       v_valid;
    logic [3:0]       v_strad_flag;
    logic [3:0][5:0]  v_off;
    logic [3:0][3:0]  v_len;
    logic [3:0][127:0] v_bytes;

    logic [6:0]       cur_off;
    logic [2:0]       cur_lane;
    logic             stop_slice;

    logic             out_strad_v;
    logic [119:0]     out_strad_b;
    logic [3:0]       out_strad_l;
    logic [3:0]       out_strad_n;

    logic             rep_valid;
    logic [63:0]      rep_bits;

    logic [3:0]       prev_len_eff;
    logic [3:0]       prev_need_eff;
    logic [3:0]       splice_tot_len;
    logic [14:0][7:0] splice_raw;
    logic [5:0][7:0]  splice_6b;
    logic [4:0]       splice_eval;
    logic [3:0]       head_idx_c;
    logic [4:0]       sum_c;
    logic [3:0]       fix_len_c;
    logic [6:0]       avail_c;
    logic [14:0][7:0] raw15_c;
    logic [5:0]       bidx6_c;
    logic             tail_eval_used;
    logic [4:0]       ffs_res_c;
    logic [3:0]       ilen_c;
    logic [5:0][7:0]  win_6b_c;
    logic [4:0]       ev_res_c;
    logic [5:0]       pk_c;
    logic [6:0]       pk_avail_c;
    logic [5:0][7:0]  pk_6b_c;

    logic             use_var_fast;
    logic             use_var_fallback;
    logic [6:0]       fb_start_off;
    logic [6:0]       fb_off1;
    logic [6:0]       fb_off2;
    logic             fb_lane0_valid;
    logic             fb_lane1_valid;
    logic [6:0]       prev_set_res;
    logic [4:0]       prev_eval;

    // Clean defaults (zero latches)
    v_valid          = 4'b0000;
    v_strad_flag     = 4'b0000;
    v_off            = '0;
    v_len            = '0;
    v_bytes          = '0;
    cur_off          = {1'b0, pc_off_i};
    cur_lane         = 3'd0;
    stop_slice       = 1'b0;

    out_strad_v      = 1'b0;
    out_strad_b      = 120'd0;
    out_strad_l      = 4'd0;
    out_strad_n      = 4'd0;

    rep_valid        = 1'b0;
    rep_bits         = 64'd0;

    prev_len_eff     = 4'd1;
    prev_need_eff    = 4'd1;
    splice_tot_len   = 4'd2;
    splice_raw       = '0;
    splice_6b        = '0;
    splice_eval      = 5'd0;
    head_idx_c       = 4'd0;
    sum_c            = 5'd0;
    fix_len_c        = 4'd4;
    avail_c          = 7'd0;
    raw15_c          = '0;
    bidx6_c          = 6'd0;
    tail_eval_used   = 1'b0;
    ffs_res_c        = 5'd0;
    ilen_c           = 4'd1;
    win_6b_c         = '0;
    ev_res_c         = 5'd0;
    pk_c             = 6'd0;
    pk_avail_c       = 7'd0;
    pk_6b_c          = '0;

    use_var_fast     = 1'b0;
    use_var_fallback = 1'b0;
    fb_start_off     = 7'd0;
    fb_off1          = 7'd64;
    fb_off2          = 7'd64;
    fb_lane0_valid   = 1'b0;
    fb_lane1_valid   = 1'b0;
    prev_set_res     = 7'd0;
    prev_eval        = 5'd0;

    // -----------------------------------------------------------------------
    // Step 1: Cross-Line Straddle Splicing into Lane 0 (if active)
    // -----------------------------------------------------------------------
    if (prev_straddle_valid_i) begin
      // Clamp prev_len_eff into [1..14]
      if (prev_straddle_len_i == 4'd0) begin
        prev_len_eff = 4'd1;
      end else if (prev_straddle_len_i >= 4'd14) begin
        prev_len_eff = 4'd14;
      end else begin
        prev_len_eff = prev_straddle_len_i;
      end

      // Build 15-byte splice window: prev tail + head of current cache line
      for (int k = 0; k < 15; k = k + 1) begin
        if (4'(k) < prev_len_eff) begin
          splice_raw[k] = prev_straddle_bytes_i[k*8 +: 8];
        end else begin
          head_idx_c    = 4'(k) - prev_len_eff;
          splice_raw[k] = get_line_byte(line_data_i, {2'b00, head_idx_c});
        end
      end

      for (int k = 0; k < 6; k = k + 1) begin
        splice_6b[k] = splice_raw[k];
      end

      if (mode_i == MODE_FIXED32 || mode_i == MODE_FIXED32_BE) begin
        prev_need_eff  = (prev_len_eff < 4'd4) ? (4'd4 - prev_len_eff) : 4'd1;
        splice_tot_len = prev_len_eff + prev_need_eff;
      end else if (mode_i == MODE_FIXED16) begin
        prev_need_eff  = (prev_len_eff < 4'd2) ? (4'd2 - prev_len_eff) : 4'd1;
        splice_tot_len = prev_len_eff + prev_need_eff;
      end else if (prev_straddle_need_i != 4'd0) begin
        // Known-need VAR_LUT straddle
        sum_c = {1'b0, prev_len_eff} + {1'b0, prev_straddle_need_i};
        if (sum_c > 5'd15) begin
          splice_tot_len = 4'd15;
          prev_need_eff  = 4'd15 - prev_len_eff;
        end else begin
          splice_tot_len = sum_c[3:0];
          prev_need_eff  = prev_straddle_need_i;
        end
      end else begin
        // Unknown-need VAR_LUT straddle (prefixes / aux crossed line boundary)
        splice_eval = eval_var_len_6b(splice_6b, 7'd15, len_lut_i);
        if (!splice_eval[4] || (splice_eval[3:0] <= prev_len_eff)) begin
          prev_need_eff  = 4'd1;
          splice_tot_len = prev_len_eff + 4'd1;
        end else begin
          splice_tot_len = splice_eval[3:0];
          prev_need_eff  = splice_tot_len - prev_len_eff;
        end
      end

      v_valid[0]      = 1'b1;
      v_strad_flag[0] = 1'b1;
      // Low 6 bits of straddled instruction PC in previous cache line (64 - prev_len_eff)
      v_off[0]        = 6'(7'd64 - {3'd0, prev_len_eff});
      v_len[0]        = splice_tot_len;
      v_bytes[0]      = pack_insn_bytes(splice_raw, splice_tot_len, mode_i, endian_swap_i);

      cur_off         = {3'd0, prev_need_eff};
      cur_lane        = 3'd1;
    end

    // -----------------------------------------------------------------------
    // Step 2: Slice Remaining Lanes from Current 64B Line
    // -----------------------------------------------------------------------
    if (mode_i == MODE_FIXED32 || mode_i == MODE_FIXED32_BE || mode_i == MODE_FIXED16) begin
      fix_len_c = (mode_i == MODE_FIXED16) ? 4'd2 : 4'd4;

      for (int step = 0; step < 4; step = step + 1) begin
        if (!stop_slice && (cur_lane < 3'd4) && (cur_off < 7'd64)) begin
          avail_c = 7'd64 - cur_off;
          if (avail_c >= {3'd0, fix_len_c}) begin
            raw15_c                   = extract_15b(line_data_i, cur_off[5:0]);
            v_valid[cur_lane[1:0]]    = 1'b1;
            v_off[cur_lane[1:0]]      = cur_off[5:0];
            v_len[cur_lane[1:0]]      = fix_len_c;
            v_bytes[cur_lane[1:0]]    = pack_insn_bytes(raw15_c, fix_len_c, mode_i, endian_swap_i);
            cur_off                   = cur_off + {3'd0, fix_len_c};
            cur_lane                  = cur_lane + 3'd1;
          end else begin
            // Unaligned fixed-width instruction straddles end of 64B line
            out_strad_v = 1'b1;
            out_strad_l = avail_c[3:0];
            out_strad_n = fix_len_c - avail_c[3:0];
            for (int k = 0; k < 15; k = k + 1) begin
              if (4'(k) < avail_c[3:0]) begin
                bidx6_c               = cur_off[5:0] + 6'(k);
                out_strad_b[k*8 +: 8] = get_line_byte(line_data_i, bidx6_c);
              end
            end
            cur_off    = 7'd64;
            stop_slice = 1'b1;
          end
        end
      end
    end else begin
      // ---------------------------------------------------------------------
      // MODE_VAR_LUT: Fast 4-Wide FFS Path vs 2-Wide LenLUT Fallback + Repair
      // ---------------------------------------------------------------------
      if (cur_off < 7'd64) begin
        use_var_fast     = bndry_valid_i && bndry_bits_i[cur_off[5:0]];
        use_var_fallback = !use_var_fast;
      end

      if (use_var_fast) begin
        tail_eval_used = 1'b0;

        for (int step = 0; step < 4; step = step + 1) begin
          if (!stop_slice && (cur_lane < 3'd4) && (cur_off < 7'd64)) begin
            avail_c   = 7'd64 - cur_off;
            ffs_res_c = ffs_next_15(bndry_bits_i, cur_off[5:0]);

            if (ffs_res_c[4]) begin
              // Next boundary bit found within 1..15 bytes: exact O(1) FFS slice
              ilen_c                 = ffs_res_c[3:0];
              raw15_c                = extract_15b(line_data_i, cur_off[5:0]);
              v_valid[cur_lane[1:0]] = 1'b1;
              v_off[cur_lane[1:0]]   = cur_off[5:0];
              v_len[cur_lane[1:0]]   = ilen_c;
              v_bytes[cur_lane[1:0]] = pack_insn_bytes(raw15_c, ilen_c, mode_i, endian_swap_i);
              cur_off                = cur_off + {3'd0, ilen_c};
              cur_lane               = cur_lane + 3'd1;
            end else if (!tail_eval_used) begin
              // No next set bit in bndry_bits: resolve exact end-of-line vs straddle via LenLUT
              tail_eval_used = 1'b1;
              win_6b_c       = extract_6b(line_data_i, cur_off[5:0]);
              ev_res_c       = eval_var_len_6b(win_6b_c, avail_c, len_lut_i);

              if (!ev_res_c[4]) begin
                // Prefixes / aux crossed byte 63 -> unknown-need straddle
                out_strad_v = 1'b1;
                out_strad_l = avail_c[3:0];
                out_strad_n = 4'd0;
                for (int k = 0; k < 15; k = k + 1) begin
                  if (4'(k) < avail_c[3:0]) begin
                    bidx6_c               = cur_off[5:0] + 6'(k);
                    out_strad_b[k*8 +: 8] = get_line_byte(line_data_i, bidx6_c);
                  end
                end
                cur_off    = 7'd64;
                stop_slice = 1'b1;
              end else if ({3'd0, ev_res_c[3:0]} <= avail_c) begin
                // Fits completely inside current 64B line
                ilen_c                 = ev_res_c[3:0];
                raw15_c                = extract_15b(line_data_i, cur_off[5:0]);
                v_valid[cur_lane[1:0]] = 1'b1;
                v_off[cur_lane[1:0]]   = cur_off[5:0];
                v_len[cur_lane[1:0]]   = ilen_c;
                v_bytes[cur_lane[1:0]] = pack_insn_bytes(raw15_c, ilen_c, mode_i, endian_swap_i);
                cur_off                = cur_off + {3'd0, ilen_c};
                cur_lane               = cur_lane + 3'd1;
                stop_slice             = 1'b1;
              end else begin
                // Known-length cross-line straddle
                out_strad_v = 1'b1;
                out_strad_l = avail_c[3:0];
                out_strad_n = ev_res_c[3:0] - avail_c[3:0];
                for (int k = 0; k < 15; k = k + 1) begin
                  if (4'(k) < avail_c[3:0]) begin
                    bidx6_c               = cur_off[5:0] + 6'(k);
                    out_strad_b[k*8 +: 8] = get_line_byte(line_data_i, bidx6_c);
                  end
                end
                cur_off    = 7'd64;
                stop_slice = 1'b1;
              end
            end else begin
              stop_slice = 1'b1;
            end
          end
        end
      end else if (use_var_fallback) begin
        // -------------------------------------------------------------------
        // Trap-2 Overlapping / Unpredecoded Fallback: 2-Wide LenLUT + Repair
        // -------------------------------------------------------------------
        fb_start_off = cur_off;

        for (int fb = 0; fb < 2; fb = fb + 1) begin
          if (!stop_slice && (cur_lane < 3'd4) && (cur_off < 7'd64)) begin
            avail_c  = 7'd64 - cur_off;
            win_6b_c = extract_6b(line_data_i, cur_off[5:0]);
            ev_res_c = eval_var_len_6b(win_6b_c, avail_c, len_lut_i);

            if (!ev_res_c[4]) begin
              out_strad_v = 1'b1;
              out_strad_l = avail_c[3:0];
              out_strad_n = 4'd0;
              for (int k = 0; k < 15; k = k + 1) begin
                if (4'(k) < avail_c[3:0]) begin
                  bidx6_c               = cur_off[5:0] + 6'(k);
                  out_strad_b[k*8 +: 8] = get_line_byte(line_data_i, bidx6_c);
                end
              end
              if (fb == 0) begin
                fb_lane0_valid = 1'b1;
                fb_off1        = 7'd64;
                fb_off2        = 7'd64;
              end else begin
                fb_lane1_valid = 1'b1;
                fb_off2        = 7'd64;
              end
              cur_off    = 7'd64;
              stop_slice = 1'b1;
            end else if ({3'd0, ev_res_c[3:0]} <= avail_c) begin
              ilen_c                 = ev_res_c[3:0];
              raw15_c                = extract_15b(line_data_i, cur_off[5:0]);
              v_valid[cur_lane[1:0]] = 1'b1;
              v_off[cur_lane[1:0]]   = cur_off[5:0];
              v_len[cur_lane[1:0]]   = ilen_c;
              v_bytes[cur_lane[1:0]] = pack_insn_bytes(raw15_c, ilen_c, mode_i, endian_swap_i);
              if (fb == 0) begin
                fb_lane0_valid = 1'b1;
                fb_off1        = cur_off + {3'd0, ilen_c};
                fb_off2        = fb_off1;
              end else begin
                fb_lane1_valid = 1'b1;
                fb_off2        = cur_off + {3'd0, ilen_c};
              end
              cur_off  = cur_off + {3'd0, ilen_c};
              cur_lane = cur_lane + 3'd1;
            end else begin
              out_strad_v = 1'b1;
              out_strad_l = avail_c[3:0];
              out_strad_n = ev_res_c[3:0] - avail_c[3:0];
              for (int k = 0; k < 15; k = k + 1) begin
                if (4'(k) < avail_c[3:0]) begin
                  bidx6_c               = cur_off[5:0] + 6'(k);
                  out_strad_b[k*8 +: 8] = get_line_byte(line_data_i, bidx6_c);
                end
              end
              if (fb == 0) begin
                fb_lane0_valid = 1'b1;
                fb_off1        = 7'd64;
                fb_off2        = 7'd64;
              end else begin
                fb_lane1_valid = 1'b1;
                fb_off2        = 7'd64;
              end
              cur_off    = 7'd64;
              stop_slice = 1'b1;
            end
          end
        end

        // Construct sound repaired `bndry_bits` preserving exact-length invariant
        rep_valid = 1'b1;
        rep_bits  = bndry_valid_i ? bndry_bits_i : 64'd0;

        if (bndry_valid_i && (fb_start_off > 7'd0)) begin
          prev_set_res = find_prev_set(bndry_bits_i, fb_start_off[5:0]);
          if (prev_set_res[6]) begin
            pk_c       = prev_set_res[5:0];
            pk_avail_c = 7'd64 - {1'b0, pk_c};
            pk_6b_c    = extract_6b(line_data_i, pk_c);
            prev_eval  = eval_var_len_6b(pk_6b_c, pk_avail_c, len_lut_i);
            if (!prev_eval[4] || (({1'b0, pk_c} + {3'd0, prev_eval[3:0]}) > fb_start_off)) begin
              rep_bits[pk_c] = 1'b0;
            end
          end
        end

        for (int b = 0; b < 64; b = b + 1) begin
          if (7'(b) >= fb_start_off) begin
            if (fb_lane0_valid && (7'(b) == fb_start_off)) begin
              rep_bits[b] = 1'b1;
            end else if (fb_lane0_valid && (7'(b) < fb_off1)) begin
              rep_bits[b] = 1'b0;
            end else if (fb_lane1_valid && (7'(b) == fb_off1)) begin
              rep_bits[b] = 1'b1;
            end else if (fb_lane1_valid && (7'(b) < fb_off2)) begin
              rep_bits[b] = 1'b0;
            end else if (7'(b) >= fb_off2) begin
              if (!(bndry_valid_i && (fb_off2 < 7'd64) && bndry_bits_i[fb_off2[5:0]])) begin
                rep_bits[b] = 1'b0;
              end
            end
          end
        end
      end
    end

`ifdef MOSAIC_D0_MUTANT_DROP_LAST_BYTE
    // NEGATIVE CONTROL: silently drops byte 63 at the end of a 64B cache line
    if (cur_off == 7'd64) begin
      if (out_strad_v && (out_strad_l > 4'd0)) begin
        out_strad_l = out_strad_l - 4'd1;
      end else if (v_valid[3] && (v_len[3] > 4'd0)) begin
        v_len[3] = v_len[3] - 4'd1;
      end else if (v_valid[2] && (v_len[2] > 4'd0)) begin
        v_len[2] = v_len[2] - 4'd1;
      end else if (v_valid[1] && (v_len[1] > 4'd0)) begin
        v_len[1] = v_len[1] - 4'd1;
      end else if (v_valid[0] && (v_len[0] > 4'd0)) begin
        v_len[0] = v_len[0] - 4'd1;
      end
    end
`endif

    // Drive outputs
    out_valid_o         = v_valid;
    out_straddled_o     = v_strad_flag;
    out_off_o           = v_off;
    out_len_o           = v_len;
    out_bytes_o         = v_bytes;
    next_off_o          = cur_off;
    line_done_o         = (cur_off >= 7'd64);
    straddle_valid_o    = out_strad_v;
    straddle_bytes_o    = out_strad_b;
    straddle_len_o      = out_strad_l;
    straddle_need_o     = out_strad_n;
    repair_valid_o      = rep_valid;
    repair_bndry_bits_o = rep_bits;
  end

endmodule : mosaic_chimera_d0_slicer

`default_nettype wire
`endif // MOSAIC_CHIMERA_D0_SLICER_SV_
