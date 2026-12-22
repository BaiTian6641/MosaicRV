// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Chimera v3.2 -- Unified Instruction Slicer, 8-State 4B Prefix/Escape
// Walker (`PFX_FSM`), 16B+8B Nano `XIP_SBUF`, 2B/Cycle Cold Scan Assist, &
// Sound 64B Cross-Line Straddle Stitcher (`rtl/core/chimera/mosaic_chimera_d0_slicer_v32.sv`)
// ============================================================================
// Seals `CO-P0-02`/`CO-P1-01` (C2/C5), `CO-P1-02` (2B/cycle cold scan),
// `CN-P1-02` (24B unaligned `XIP_SBUF` with per-byte `P0-CORE-01` PMP X=1),
// `CN-P1-04` (`br_tgt_bits`), AND `P0-FE-4` (`CS_HW_ESC` 2nd-byte halfword
// escape across all 3 paths, zero `fp_v_c==0` livelock, and exact 64B cross-
// line straddle stitching with zero byte truncation!).
//
// Strictly R01 == 0, zero `$dlatch`, zero `$div/$mod`, Verilator `-Wall` and
// `slang -Werror` clean.
// ============================================================================

`ifndef MOSAIC_CHIMERA_D0_SLICER_V32_SV_
`define MOSAIC_CHIMERA_D0_SLICER_V32_SV_

`resetall
`default_nettype none

module mosaic_chimera_d0_slicer_v32
  import mosaic_chimera_v32_pkg::*;
#(
    parameter bit          PROFILE_NANO = 1'b0,
    parameter int unsigned LANES        = PROFILE_NANO ? 1 : 4
) (
    input  logic                            clk_i,
    input  logic                            rst_n_i,
    input  logic                            flush_i,

    // Pack-configured PFX_CLASS_LUT (256 x 8b) & per-map op_key byte offset
    input  logic                            pfx_lut_clear_i       = 1'b0,
    input  logic                            pfx_lut_we_i          = 1'b0,
    input  logic [7:0]                      pfx_lut_addr_i        = 8'd0,
    input  logic [7:0]                      pfx_lut_wdata_i       = 8'd0,
    input  logic [3:0][1:0]                 map_key_boff_i        = '0,
    input  logic [2:0]                      aux2_disp4_code_i     = 3'd5,

    // Operating mode & endianness
    input  logic [1:0]                      mode_i                = V32_MODE_FIXED32,
    input  logic                            endian_swap_i         = 1'b0,

    // Shared dual-byte LenLUT + AUX_LEN_TBL query port (wired to bndry_predec_v32)
    output logic [1:0]                      lut_rd_map_o,
    output logic [7:0]                      lut_rd_addr0_o,
    output logic [7:0]                      lut_rd_addr1_o,
    input  logic [7:0]                      lut_rd_desc0_i        = {V32_LEN_FIXED, 5'd4},
    input  logic [7:0]                      lut_rd_desc1_i        = {V32_LEN_FIXED, 5'd4},
    output logic [4:0]                      aux_rd_addr_o,
    input  logic [5:0]                      aux_rd_desc_i         = 6'd0,

    // ---------------- Profile B (Omni 64B L1I Line Input Port) ----------------
    input  logic                            req_valid_i           = 1'b0,
    input  logic                            resp_ready_i          = 1'b1,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]                     line_pc_i             = 64'd0,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [511:0]                    line_data_i           = 512'd0,
    input  logic [5:0]                      pc_off_i              = 6'd0,
    input  logic                            line_pmp_x_ok_i       = 1'b1,
    input  logic                            bndry_valid_i         = 1'b0,
    input  logic [63:0]                     bndry_bits_i          = 64'd0,
    input  logic [63:0]                     br_tgt_bits_i         = 64'd0,
    input  logic                            line_tail_strad_i     = 1'b0,

    // Incoming cross-line straddle residue from previous 64B line (P0-FE-4)
    input  logic                            prev_strad_valid_i    = 1'b0,
    input  logic [119:0]                    prev_strad_bytes_i    = 120'd0,
    input  logic [3:0]                      prev_strad_len_i      = 4'd0,
    input  logic [63:0]                     prev_strad_pc_i       = 64'd0,
    input  logic                            prev_strad_pmp_x_ok_i = 1'b1,

    // ---------------- Profile A (Nano 16B+8B Streaming XIP_SBUF Port) ---------
    input  logic                            xip_fill_valid_i      = 1'b0,
    input  logic [63:0]                     xip_fill_pc_i         = 64'd0,
    input  logic [63:0]                     xip_fill_data_i       = 64'd0,
    input  logic                            xip_fill_pmp_x_ok_i   = 1'b1,
    output logic                            xip_fill_ready_o,
    output logic [4:0]                      xip_sbuf_bytes_o,

    // ---------------- Sliced & Prefix-Walked Output Bundle --------------------
    output logic                            busy_o,
    output logic                            resp_valid_o,
    output logic [LANES-1:0]                out_valid_o,
    output logic [LANES-1:0][63:0]          out_pc_o,
    output logic [LANES-1:0][3:0]           out_len_o,
    output logic [LANES-1:0][127:0]         out_bytes_o,
    output logic [LANES-1:0][127:0]         out_post_pfx_bytes_o,
    output logic [LANES-1:0][1:0]           out_map_id_o,
    output logic [LANES-1:0][7:0]           out_pfx_flags_o,
    output logic [LANES-1:0][2:0]           out_pfx_len_o,
    output logic [LANES-1:0][7:0]           out_op_key_o,
    output logic [LANES-1:0]                out_br_tgt_o,
    output logic [LANES-1:0]                out_fetch_fault_o,

    // Fetch advancement, outgoing cross-line straddle residue & boundary repair
    output logic [6:0]                      next_off_o,
    output logic                            line_done_o,
    output logic                            strad_valid_o,
    output logic [119:0]                    strad_bytes_o,
    output logic [3:0]                      strad_len_o,
    output logic [63:0]                     strad_pc_o,
    output logic                            strad_pmp_x_ok_o,
    output logic                            repair_valid_o,
    output logic [63:0]                     repair_bndry_bits_o
);

  // --------------------------------------------------------------------------
  // 1. Programmable 256 x 8b PFX_CLASS_LUT
  // --------------------------------------------------------------------------
  logic [7:0] pfx_lut_q [0:255];

  always_ff @(posedge clk_i) begin : ff_pfx_lut
    if (!rst_n_i || pfx_lut_clear_i) begin
      for (int unsigned i = 0; i < 256; i = i + 1) begin
        pfx_lut_q[i] <= 8'd0;
      end
    end else if (pfx_lut_we_i) begin
      pfx_lut_q[pfx_lut_addr_i] <= pfx_lut_wdata_i;
    end
  end

  // --------------------------------------------------------------------------
  // 2. Pack-Driven 4-Byte Parallel Prefix/Escape Walker (PFX_FSM Core)
  // --------------------------------------------------------------------------
  task automatic run_pfx_walker(
      input  logic [127:0] raw_in,
      input  logic [3:0]   insn_len,
      input  logic         do_endian_swap,
      output logic [127:0] norm_bytes,
      output logic [127:0] post_pfx_bytes,
      output logic [1:0]   final_map,
      output logic [7:0]   final_flags,
      output logic [2:0]   pfx_cnt,
      output logic [7:0]   op_key
  );
    logic [127:0] work;
    logic [4:0]   insn_len5;
    logic [1:0]   cur_map;
    logic [7:0]   cur_flags;
    logic [2:0]   cur_cnt;
    logic         stopped;
    logic [1:0]   key_boff;

    insn_len5 = (insn_len == 4'd0) ? 5'd16 : {1'b0, insn_len};
    work      = raw_in;
    if (do_endian_swap) begin
      if (insn_len == 4'd2) begin
        work[15:0] = {raw_in[7:0], raw_in[15:8]};
      end else begin
        work[31:0] = {raw_in[7:0], raw_in[15:8], raw_in[23:16], raw_in[31:24]};
      end
    end
    norm_bytes = work;

    cur_map   = 2'd0;
    cur_flags = 8'd0;
    cur_cnt   = 3'd0;
    stopped   = 1'b0;

    for (int unsigned step = 0; step < 4; step = step + 1) begin
      if (!stopped && ({2'b00, cur_cnt} < insn_len5)) begin
        logic [7:0]     b_cur;
        logic [1:0]     probe_boff;
        logic [2:0]     probe_idx;
        v32_pfx_entry_t pe;

        probe_boff = map_key_boff_i[cur_map];
        probe_idx  = cur_cnt + {1'b0, probe_boff};
        b_cur      = work[{1'b0, probe_idx, 3'b000} +: 8];
        pe         = v32_pfx_entry_t'(pfx_lut_q[b_cur]);

        // P0-PK-1: Gate multi-byte escape with optional required-map guard in pfx_bit_set[2:0]
        // (pfx_bit_set[2]==1 => escape valid ONLY when cur_map == pfx_bit_set[1:0])!
        // Generic `is_prefix && is_escape`: non-stripping flag tag (sets `cur_flags[pfx_bit_set] = 1`
        // and optionally switches map when `next_map_or_flag_op[2]`, keeping byte in window).
        if (pe.is_prefix && pe.is_escape) begin
          cur_flags[pe.pfx_bit_set] = 1'b1;
          if (pe.next_map_or_flag_op[2]) begin
            cur_map = pe.next_map_or_flag_op[1:0];
          end
          stopped = 1'b1;
        end else if (pe.is_escape && (!pe.pfx_bit_set[2] || (cur_map == pe.pfx_bit_set[1:0]))) begin
          cur_map = pe.next_map_or_flag_op[1:0];
          if (!pe.next_map_or_flag_op[2]) begin
            cur_cnt = cur_cnt + 3'd1;
          end else begin
            stopped = 1'b1;
          end
        end else if (pe.is_prefix && !pe.is_escape) begin
          case (pe.next_map_or_flag_op)
            3'd0: cur_flags[pe.pfx_bit_set] = 1'b1;
            3'd1: cur_flags[3:0]            = b_cur[3:0];
            3'd2: cur_flags[4]              = 1'b1;
            3'd3: cur_flags[5]              = 1'b1;
            3'd4: begin
              cur_flags[3:0]            = b_cur[3:0];
              cur_flags[pe.pfx_bit_set] = 1'b1;
            end
            default: cur_flags[pe.pfx_bit_set] = 1'b1;
          endcase
          cur_cnt = cur_cnt + 3'd1;
        end else begin
          stopped = 1'b1;
        end
      end
    end

    final_map   = cur_map;
    final_flags = cur_flags;
    pfx_cnt     = cur_cnt;

    case (cur_cnt)
      3'd0:    post_pfx_bytes = work;
      3'd1:    post_pfx_bytes = {8'd0,  work[127:8]};
      3'd2:    post_pfx_bytes = {16'd0, work[127:16]};
      3'd3:    post_pfx_bytes = {24'd0, work[127:24]};
      default: post_pfx_bytes = {32'd0, work[127:32]};
    endcase

    key_boff = map_key_boff_i[cur_map];
    case (key_boff)
      2'd0:    op_key = post_pfx_bytes[7:0];
      2'd1:    op_key = post_pfx_bytes[15:8];
      2'd2:    op_key = post_pfx_bytes[23:16];
      default: op_key = post_pfx_bytes[31:24];
    endcase
  endtask

  typedef enum logic [2:0] {
    CS_START  = 3'd0,
    CS_PFX    = 3'd1,
    CS_AUX1   = 3'd2,
    CS_AUX2   = 3'd3,
    CS_VARINT = 3'd4,
    CS_HW_ESC = 3'd5,
    CS_DONE   = 3'd6
  } cold_st_e;

  // ==========================================================================
  // 3A. Profile A: Chimera-Nano v3.2 24-Byte Unaligned XIP_SBUF Slicer
  // ==========================================================================
  if (PROFILE_NANO) begin : g_nano_xip_sbuf
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_omni_ports;
    assign unused_omni_ports = req_valid_i ^ (^line_pc_i) ^ (^line_data_i) ^ (^pc_off_i) ^
                               line_pmp_x_ok_i ^ bndry_valid_i ^ (^bndry_bits_i) ^ (^br_tgt_bits_i) ^
                               line_tail_strad_i ^ prev_strad_valid_i ^ (^prev_strad_bytes_i) ^
                               (^prev_strad_len_i) ^ (^prev_strad_pc_i) ^ prev_strad_pmp_x_ok_i ^
                               (^lut_rd_desc1_i);
    /* verilator lint_on UNUSEDSIGNAL */

    logic [23:0][7:0] sbuf_bytes_q;
    logic [23:0]      sbuf_pmp_ok_q;
    logic [4:0]       sbuf_cnt_q;
    logic [63:0]      sbuf_pc_q;

    cold_st_e         c_st_q;
    logic [1:0]       c_map_q;
    logic             c_op16_q;
    logic [3:0]       c_pos_q;
    logic [4:0]       c_tot_len_q;
    logic [2:0]       c_pimm_q;
    logic             c_a2allow_q;
    logic             c_a2cond4_q;
    logic [3:0]       c_a2disp_q;
    logic             c_vtwo_q;
    logic [3:0]       c_vpost_q;
    logic [3:0]       c_vcnt_q;

    logic                   resp_v_q;
    logic [LANES-1:0]       out_v_q;
    logic [LANES-1:0][63:0] out_pc_q;
    logic [LANES-1:0][3:0]  out_len_q;
    logic [LANES-1:0][127:0] out_raw_q;
    logic [LANES-1:0][127:0] out_post_q;
    logic [LANES-1:0][1:0]  out_map_q;
    logic [LANES-1:0][7:0]  out_flags_q;
    logic [LANES-1:0][2:0]  out_pfx_q;
    logic [LANES-1:0][7:0]  out_key_q;
    logic [LANES-1:0]       out_fault_q;

    assign xip_fill_ready_o = (sbuf_cnt_q <= 5'd16);
    assign xip_sbuf_bytes_o = sbuf_cnt_q;

    logic       is_var_c;
    logic       fast_len_ready_c;
    logic [3:0] fast_len_c;
    logic       var_len_ready_c;
    logic [4:0] var_len_c;
    logic       insn_ready_c;
    logic [4:0] eff_len_c;
    logic [3:0] eff_len4_c;
    logic       out_can_accept_c;
    logic       emit_fire_c;

    assign is_var_c = (mode_i == V32_MODE_VAR_LUT);

    always_comb begin : comb_nano_fixed
      case (mode_i)
        V32_MODE_FIXED16:    fast_len_c = 4'd2;
        V32_MODE_FIXED32,
        V32_MODE_FIXED32_BE: fast_len_c = 4'd4;
        default:             fast_len_c = 4'd1;
      endcase
      fast_len_ready_c = !is_var_c && (sbuf_cnt_q >= {1'b0, fast_len_c});
    end

    logic [3:0] probe_p0_c, probe_p1_c;
    assign probe_p0_c     = (c_st_q == CS_START) ? 4'd0 : c_pos_q;
    assign probe_p1_c     = (probe_p0_c < 4'd14) ? (probe_p0_c + 4'd1) : 4'd14;
    assign lut_rd_map_o   = (c_st_q == CS_START) ? 2'd0 : c_map_q;
    assign lut_rd_addr0_o = sbuf_bytes_q[probe_p0_c];
    assign lut_rd_addr1_o = sbuf_bytes_q[probe_p1_c];
    assign aux_rd_addr_o  = {sbuf_bytes_q[probe_p0_c][7:6], sbuf_bytes_q[probe_p0_c][2:0]};

    v32_len_lut_entry_t lde0_c;
    v32_aux_len_entry_t ade0_c;
    assign lde0_c = v32_len_lut_entry_t'(lut_rd_desc0_i);
    assign ade0_c = v32_aux_len_entry_t'(aux_rd_desc_i);

    always_comb begin : comb_nano_var_fast
      logic [4:0] fl5;
      fl5             = 5'd1;
      var_len_ready_c = 1'b0;
      var_len_c       = 5'd1;
      if (is_var_c) begin
        if ((c_st_q == CS_START) && (sbuf_cnt_q >= 5'd1) &&
            ((lde0_c.len_class == V32_LEN_FIXED) || (lde0_c.len_class == V32_LEN_FIXED_OPSIZE) ||
             (lde0_c.len_class == V32_LEN_TRAP_1B))) begin
          if ((lde0_c.len_class == V32_LEN_FIXED) && (lde0_c.param == 5'd16)) begin
            fl5 = 5'd16;
          end else begin
            fl5 = (lde0_c.len_class == V32_LEN_TRAP_1B) ? 5'd1 :
                  ((lde0_c.param[3:0] == 4'd0) ? 5'd1 : {1'b0, lde0_c.param[3:0]});
          end
          if (sbuf_cnt_q >= fl5) begin
            var_len_ready_c = 1'b1;
            var_len_c       = fl5;
          end
        end else if ((c_st_q == CS_DONE) && (sbuf_cnt_q >= c_tot_len_q)) begin
          var_len_ready_c = 1'b1;
          var_len_c       = c_tot_len_q;
        end
      end
    end

    assign insn_ready_c     = fast_len_ready_c || var_len_ready_c;
    assign eff_len_c        = is_var_c ? var_len_c : {1'b0, fast_len_c};
    assign eff_len4_c       = (eff_len_c == 5'd16) ? 4'd0 : eff_len_c[3:0];
    assign out_can_accept_c = !resp_v_q || resp_ready_i;
    assign emit_fire_c      = insn_ready_c && out_can_accept_c && !flush_i;

    logic pmp_span_ok_c;
    always_comb begin : comb_nano_pmp
      pmp_span_ok_c = 1'b1;
      for (int unsigned b = 0; b < 16; b = b + 1) begin
        if (b < int'(eff_len_c)) begin
          pmp_span_ok_c = pmp_span_ok_c & sbuf_pmp_ok_q[b];
        end
      end
    end

    logic [127:0] nano_win128_c, nano_norm_c, nano_post_c;
    logic [1:0]   nano_map_c;
    logic [7:0]   nano_flags_c, nano_key_c;
    logic [2:0]   nano_pfx_c;
    always_comb begin : comb_nano_pfx
      nano_win128_c = 128'd0;
      for (int unsigned b = 0; b < 16; b = b + 1) begin
        nano_win128_c[b*8 +: 8] = sbuf_bytes_q[b];
      end
      run_pfx_walker(
          nano_win128_c, eff_len4_c,
          endian_swap_i || (mode_i == V32_MODE_FIXED32_BE),
          nano_norm_c, nano_post_c, nano_map_c, nano_flags_c, nano_pfx_c, nano_key_c
      );
    end

    always_ff @(posedge clk_i) begin : ff_nano_sbuf
      if (!rst_n_i || flush_i) begin
        sbuf_cnt_q    <= 5'd0;
        sbuf_pc_q     <= 64'd0;
        sbuf_pmp_ok_q <= 24'd0;
        c_st_q        <= CS_START;
        c_map_q       <= 2'd0;
        c_op16_q      <= 1'b0;
        c_pos_q       <= 4'd0;
        c_tot_len_q   <= 5'd1;
        c_pimm_q      <= 3'd0;
        c_a2allow_q   <= 1'b0;
        c_a2cond4_q   <= 1'b0;
        c_a2disp_q    <= 4'd0;
        c_vtwo_q      <= 1'b0;
        c_vpost_q     <= 4'd0;
        c_vcnt_q      <= 4'd0;
        resp_v_q      <= 1'b0;
        out_v_q       <= '0;
        out_pc_q      <= '0;
        out_len_q     <= '0;
        out_raw_q     <= '0;
        out_post_q    <= '0;
        out_map_q     <= '0;
        out_flags_q   <= '0;
        out_pfx_q     <= '0;
        out_key_q     <= '0;
        out_fault_q   <= '0;
      end else begin
        logic [4:0]       cnt_after_pop;
        logic [23:0][7:0] next_bytes;
        logic [23:0]      next_pmp;

        next_bytes    = sbuf_bytes_q;
        next_pmp      = sbuf_pmp_ok_q;
        cnt_after_pop = sbuf_cnt_q;

        if (emit_fire_c) begin
          for (int unsigned i = 0; i < 24; i = i + 1) begin
            if ((i + int'(eff_len_c)) < 24) begin
              next_bytes[i] = sbuf_bytes_q[i + int'(eff_len_c)];
              next_pmp[i]   = sbuf_pmp_ok_q[i + int'(eff_len_c)];
            end else begin
              next_bytes[i] = 8'd0;
              next_pmp[i]   = 1'b0;
            end
          end
          cnt_after_pop = sbuf_cnt_q - eff_len_c;
          sbuf_pc_q    <= sbuf_pc_q + {59'd0, eff_len_c};
          c_st_q       <= CS_START;
          c_map_q      <= 2'd0;
          c_op16_q     <= 1'b0;
          c_pos_q      <= 4'd0;
          c_tot_len_q  <= 5'd1;

          resp_v_q       <= 1'b1;
          out_v_q        <= '0;
          out_v_q[0]     <= 1'b1;
          out_pc_q[0]    <= sbuf_pc_q;
          out_len_q[0]   <= eff_len4_c;
          out_raw_q[0]   <= nano_norm_c;
          out_post_q[0]  <= nano_post_c;
          out_map_q[0]   <= nano_map_c;
          out_flags_q[0] <= nano_flags_c;
          out_pfx_q[0]   <= nano_pfx_c;
          out_key_q[0]   <= nano_key_c;
          out_fault_q[0] <= !pmp_span_ok_c;
        end else if (resp_v_q && resp_ready_i) begin
          resp_v_q <= 1'b0;
          out_v_q  <= '0;
        end

        if (xip_fill_valid_i && xip_fill_ready_o) begin
          if (cnt_after_pop == 5'd0) begin
            sbuf_pc_q <= xip_fill_pc_i;
          end
          for (int unsigned b = 0; b < 8; b = b + 1) begin
            if ((int'(cnt_after_pop) + b) < 24) begin
              next_bytes[int'(cnt_after_pop) + b] = xip_fill_data_i[b*8 +: 8];
              next_pmp[int'(cnt_after_pop) + b]   = xip_fill_pmp_x_ok_i;
            end
          end
          cnt_after_pop = cnt_after_pop + 5'd8;
        end

        sbuf_bytes_q  <= next_bytes;
        sbuf_pmp_ok_q <= next_pmp;
        sbuf_cnt_q    <= cnt_after_pop;

        if (!emit_fire_c && is_var_c && (sbuf_cnt_q > {1'b0, probe_p0_c})) begin
          unique case (c_st_q)
            CS_START, CS_PFX: begin
              unique case (lde0_c.len_class)
                V32_LEN_PFX: begin
                  if (probe_p0_c < 4'd14) begin
                    c_st_q   <= CS_PFX;
                    c_pos_q  <= probe_p0_c + 4'd1;
                    c_op16_q <= c_op16_q | lde0_c.param[2];
                    if (lde0_c.param[4]) begin
                      c_map_q <= lde0_c.param[1:0];
                    end
                  end else begin
                    c_st_q      <= CS_DONE;
                    c_tot_len_q <= 5'd15;
                  end
                end
                V32_LEN_FIXED, V32_LEN_FIXED_OPSIZE: begin
                  if ((c_st_q == CS_START) && (lde0_c.len_class == V32_LEN_FIXED) && (lde0_c.param == 5'd16)) begin
                    c_st_q      <= CS_DONE;
                    c_tot_len_q <= 5'd16;
                  end else begin
                    logic [4:0] fl5;
                    logic [3:0] base_f;
                    base_f = (lde0_c.param[3:0] == 4'd0) ? 4'd1 : lde0_c.param[3:0];
                    if ((lde0_c.len_class == V32_LEN_FIXED_OPSIZE) && c_op16_q && (base_f >= 4'd3)) begin
                      base_f = base_f - 4'd2;
                    end
                    fl5         = {1'b0, probe_p0_c} + {1'b0, base_f};
                    c_st_q      <= CS_DONE;
                    c_tot_len_q <= (fl5 >= 5'd15) ? 5'd15 : fl5;
                  end
                end
                V32_LEN_AUX_MOD: begin
                  logic [2:0] eimm;
                  eimm = lde0_c.param[2:0];
                  if (lde0_c.param[3] && c_op16_q && (eimm == 3'd4)) begin
                    eimm = 3'd2;
                  end
                  c_st_q      <= CS_AUX1;
                  c_pos_q     <= probe_p0_c + 4'd1;
                  c_pimm_q    <= eimm;
                  c_a2allow_q <= lde0_c.param[4];
                end
                V32_LEN_VARINT_1, V32_LEN_VARINT_2: begin
                  c_st_q    <= CS_VARINT;
                  c_pos_q   <= probe_p0_c + 4'd1;
                  c_vtwo_q  <= (lde0_c.len_class == V32_LEN_VARINT_2);
                  c_vpost_q <= lde0_c.param[3:0];
                  c_vcnt_q  <= 4'd0;
                end
                V32_LEN_HALFWORD_ESC: begin
                  // P0-FE-4: inspect byte 1 in target map lde0_c.param[1:0]
                  c_st_q  <= CS_HW_ESC;
                  c_pos_q <= probe_p0_c + 4'd1;
                  c_map_q <= lde0_c.param[1:0];
                end
                default: begin
                  c_st_q      <= CS_DONE;
                  c_tot_len_q <= {1'b0, probe_p0_c} + 5'd1;
                end
              endcase
            end

            CS_HW_ESC: begin
              logic [3:0] hwl;
              logic [4:0] tot5;
              hwl         = (lde0_c.param[3:0] >= 4'd2) ? lde0_c.param[3:0] : 4'd2;
              tot5        = {1'b0, (probe_p0_c - 4'd1)} + {1'b0, hwl};
              c_st_q      <= CS_DONE;
              c_tot_len_q <= (tot5 >= 5'd15) ? 5'd15 : tot5;
            end

            CS_AUX1: begin
              if (c_a2allow_q && ade0_c.has_aux2) begin
                c_st_q      <= CS_AUX2;
                c_pos_q     <= probe_p0_c + 4'd1;
                c_a2cond4_q <= ade0_c.aux2_cond_disp4;
                c_a2disp_q  <= ade0_c.disp_bytes;
              end else begin
                logic [5:0] tl6;
                tl6         = {2'b00, probe_p0_c} + 6'd1 + {2'b00, ade0_c.disp_bytes} + {3'b000, c_pimm_q};
                c_st_q      <= CS_DONE;
                c_tot_len_q <= (tl6 >= 6'd15) ? 5'd15 : tl6[4:0];
              end
            end

            CS_AUX2: begin
              logic [3:0] ed4;
              logic [5:0] tl6;
              ed4         = (c_a2cond4_q && (sbuf_bytes_q[probe_p0_c][2:0] == aux2_disp4_code_i)) ? 4'd4 : 4'd0;
              tl6         = {2'b00, probe_p0_c} + 6'd1 + {2'b00, c_a2disp_q} + {2'b00, ed4} + {3'b000, c_pimm_q};
              c_st_q      <= CS_DONE;
              c_tot_len_q <= (tl6 >= 6'd15) ? 5'd15 : tl6[4:0];
            end

            CS_VARINT: begin
              logic b0_cont, b1_avail, b1_cont;
              b0_cont  = sbuf_bytes_q[probe_p0_c][7] && (c_vcnt_q < 4'd9) && (probe_p0_c < 4'd14);
              b1_avail = (sbuf_cnt_q > {1'b0, probe_p1_c}) && (probe_p1_c < 4'd14);
              b1_cont  = sbuf_bytes_q[probe_p1_c][7] && (c_vcnt_q < 4'd8);
              if (b0_cont && b1_avail && b1_cont) begin
                c_pos_q  <= probe_p0_c + 4'd2;
                c_vcnt_q <= c_vcnt_q + 4'd2;
              end else if (b0_cont && b1_avail && !b1_cont) begin
                if (c_vtwo_q) begin
                  c_pos_q  <= probe_p0_c + 4'd2;
                  c_vtwo_q <= 1'b0;
                  c_vcnt_q <= 4'd0;
                end else begin
                  logic [5:0] vl6;
                  vl6         = {2'b00, probe_p0_c} + 6'd2 + {2'b00, c_vpost_q};
                  c_st_q      <= CS_DONE;
                  c_tot_len_q <= (vl6 >= 6'd15) ? 5'd15 : vl6[4:0];
                end
              end else if (b0_cont) begin
                c_pos_q  <= probe_p0_c + 4'd1;
                c_vcnt_q <= c_vcnt_q + 4'd1;
              end else if (c_vtwo_q) begin
                c_pos_q  <= probe_p0_c + 4'd1;
                c_vtwo_q <= 1'b0;
                c_vcnt_q <= 4'd0;
              end else begin
                logic [5:0] vl6;
                vl6         = {2'b00, probe_p0_c} + 6'd1 + {2'b00, c_vpost_q};
                c_st_q      <= CS_DONE;
                c_tot_len_q <= (vl6 >= 6'd15) ? 5'd15 : vl6[4:0];
              end
            end

            default: ;
          endcase
        end
      end
    end

    assign busy_o               = (c_st_q != CS_START) && (c_st_q != CS_DONE);
    assign resp_valid_o         = resp_v_q;
    assign out_valid_o          = out_v_q;
    assign out_pc_o             = out_pc_q;
    assign out_len_o            = out_len_q;
    assign out_bytes_o          = out_raw_q;
    assign out_post_pfx_bytes_o = out_post_q;
    assign out_map_id_o         = out_map_q;
    assign out_pfx_flags_o      = out_flags_q;
    assign out_pfx_len_o        = out_pfx_q;
    assign out_op_key_o         = out_key_q;
    assign out_br_tgt_o         = '0;
    assign out_fetch_fault_o    = out_fault_q;
    assign next_off_o           = 7'd0;
    assign line_done_o          = 1'b0;
    assign strad_valid_o        = 1'b0;
    assign strad_bytes_o        = 120'd0;
    assign strad_len_o          = 4'd0;
    assign strad_pc_o           = 64'd0;
    assign strad_pmp_x_ok_o     = 1'b1;
    assign repair_valid_o       = 1'b0;
    assign repair_bndry_bits_o  = 64'd0;
  end else begin : g_omni_64b_slicer
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_nano_ports;
    assign unused_nano_ports = xip_fill_valid_i ^ (^xip_fill_pc_i) ^ (^xip_fill_data_i) ^
                               xip_fill_pmp_x_ok_i ^ (^lut_rd_desc1_i);
    /* verilator lint_on UNUSEDSIGNAL */

    assign xip_fill_ready_o = 1'b0;
    assign xip_sbuf_bytes_o = 5'd0;

    // Cold fallback / cross-line straddle stitch scanner state
    logic                  fb_active_q;
    logic                  fb_is_strad_q;
    logic [63:0]           fb_strad_pc_q;
    logic [3:0]            fb_strad_prev_len_q;
    logic [127:0]          fb_strad_win_q;
    logic [57:0]           fb_line_pc_hi_q;
    logic [511:0]          fb_line_data_q;
    logic                  fb_pmp_ok_q;
    logic [63:0]           fb_orig_bndry_q;
    logic [63:0]           fb_br_tgt_q;
    logic [5:0]            fb_start_off_q;
    logic [5:0]            fb_cur_off_q;
    cold_st_e              fb_st_q;
    logic [1:0]            fb_map_q;
    logic                  fb_op16_q;
    logic [2:0]            fb_pimm_q;
    logic                  fb_a2allow_q;
    logic                  fb_a2cond4_q;
    logic [3:0]            fb_a2disp_q;
    logic                  fb_vtwo_q;
    logic [3:0]            fb_vpost_q;
    logic [3:0]            fb_vcnt_q;

    // Registered Stage D0b outputs
    logic                        resp_v_q;
    logic [LANES-1:0]            out_v_q;
    logic                        fb_had_bndry_q;
    logic [LANES-1:0][63:0]      out_pc_q;
    logic [LANES-1:0][3:0]       out_len_q;
    logic [LANES-1:0][127:0]     out_raw_q;
    logic [LANES-1:0][127:0]     out_post_q;
    logic [LANES-1:0][1:0]       out_map_q;
    logic [LANES-1:0][7:0]       out_flags_q;
    logic [LANES-1:0][2:0]       out_pfx_q;
    logic [LANES-1:0][7:0]       out_key_q;
    logic [LANES-1:0]            out_br_tgt_q;
    logic [LANES-1:0]            out_fault_q;
    logic [6:0]                  next_off_q;
    logic                        line_done_q;
    logic                        strad_v_q;
    logic [119:0]                strad_bytes_q;
    logic [3:0]                  strad_len_q;
    logic [63:0]                 strad_pc_q;
    logic                        strad_pmp_q;
    logic                        repair_v_q;
    logic [63:0]                 repair_bits_q;

    function automatic logic [127:0] extract_16b(
        input logic [511:0] line512,
        input logic [5:0]   off
    );
      logic [127:0] w;
      w = 128'd0;
      for (int unsigned b = 0; b < 16; b = b + 1) begin
        if ((int'(off) + b) < 64) begin
          w[b*8 +: 8] = line512[(int'(off) + b)*8 +: 8];
        end
      end
      return w;
    endfunction

    // Stitch previous line's straddle tail (1..15B) + head of new 64B line into 16B window
    function automatic logic [127:0] stitch_strad_16b(
        input logic [119:0] prev_b,
        input logic [3:0]   prev_len,
        input logic [511:0] new_line
    );
      logic [127:0] w;
      w = 128'd0;
      for (int unsigned b = 0; b < 16; b = b + 1) begin
        if ((b < 15) && (b < int'(prev_len))) begin
          w[b*8 +: 8] = prev_b[b*8 +: 8];
        end else if (b >= int'(prev_len)) begin
          w[b*8 +: 8] = new_line[(b - int'(prev_len))*8 +: 8];
        end
      end
      return w;
    endfunction

    logic is_var_mode_c;
    assign is_var_mode_c = (mode_i == V32_MODE_VAR_LUT);

    logic out_can_accept_c;
    assign out_can_accept_c = !resp_v_q || resp_ready_i;

    // Fast-path 4-wide slicing (II=1) with cross-line straddle awareness
    logic [LANES-1:0]        fp_v_c;
    logic [LANES-1:0][5:0]   fp_off_c;
    logic [LANES-1:0][3:0]   fp_len_c;
    logic [6:0]              fp_next_off_c;
    logic                    fp_line_done_c;
    logic                    fp_emit_strad_c;
    logic [5:0]              fp_strad_off_c;

    always_comb begin : comb_omni_fast_slice
      logic [6:0] cur;
      logic [3:0] flen;
      logic       found_nxt;
      logic       hit_eol;
      logic [4:0] ilen5;

      fp_v_c          = '0;
      fp_off_c        = '0;
      fp_len_c        = '0;
      cur             = {1'b0, pc_off_i};
      flen            = 4'd4;
      found_nxt       = 1'b0;
      hit_eol         = 1'b0;
      ilen5           = 5'd1;
      fp_next_off_c   = cur;
      fp_line_done_c  = 1'b0;
      fp_emit_strad_c = 1'b0;
      fp_strad_off_c  = 6'd0;

      if (!is_var_mode_c) begin
        flen = (mode_i == V32_MODE_FIXED16) ? 4'd2 : 4'd4;
        for (int unsigned l = 0; l < LANES; l = l + 1) begin
          if ((cur + {3'b000, flen}) <= 7'd64) begin
            fp_v_c[l]   = 1'b1;
            fp_off_c[l] = cur[5:0];
            fp_len_c[l] = flen;
            cur         = cur + {3'b000, flen};
          end
        end
        fp_next_off_c  = cur;
        fp_line_done_c = (cur >= 7'd64);
      end else begin
        for (int unsigned l = 0; l < LANES; l = l + 1) begin
          found_nxt = 1'b0;
          hit_eol   = 1'b0;
          ilen5     = 5'd1;
          if (!fp_emit_strad_c && (cur < 7'd64) && bndry_bits_i[cur[5:0]]) begin
            for (int unsigned d = 1; d <= 16; d = d + 1) begin
              if (!found_nxt) begin
                if ((int'(cur) + d) == 64) begin
                  found_nxt = 1'b1;
                  hit_eol   = 1'b1;
                  ilen5     = 5'(d);
                end else if (((int'(cur) + d) < 64) && bndry_bits_i[int'(cur) + d]) begin
                  found_nxt = 1'b1;
                  ilen5     = 5'(d);
                end
              end
            end
            if (found_nxt && hit_eol && line_tail_strad_i) begin
              // P0-FE-4: tail instruction straddles 64B boundary -> stash residue, NEVER truncate!
              fp_emit_strad_c = 1'b1;
              fp_strad_off_c  = cur[5:0];
              cur             = 7'd64;
            end else if (found_nxt && ((cur + {2'b00, ilen5}) <= 7'd64)) begin
              fp_v_c[l]   = 1'b1;
              fp_off_c[l] = cur[5:0];
              fp_len_c[l] = (ilen5 == 5'd16) ? 4'd0 : ilen5[3:0];
              cur         = cur + {2'b00, ilen5};
            end
          end
        end
        fp_next_off_c  = cur;
        fp_line_done_c = (cur >= 7'd64);
      end
    end

    // P0-FE-4: fast_bndry_hit_c NEVER accepts a zero-progress bundle (eliminates livelock!)
    logic fast_bndry_hit_c;
    assign fast_bndry_hit_c = !prev_strad_valid_i &&
                              (!is_var_mode_c ||
                               (bndry_valid_i && bndry_bits_i[pc_off_i] && (|fp_v_c || fp_emit_strad_c)));

    // Cold fallback / straddle stitcher LenLUT & AUX_LEN_TBL probes
    logic [7:0] fb_b0_c, fb_b1_c;
    always_comb begin : comb_fb_bytes
      logic [3:0] sp0, sp1;
      sp0     = fb_cur_off_q[3:0];
      sp1     = (sp0 < 4'd14) ? (sp0 + 4'd1) : 4'd14;
      fb_b0_c = 8'd0;
      fb_b1_c = 8'd0;
      if (fb_is_strad_q) begin
        fb_b0_c = fb_strad_win_q[{sp0, 3'b000} +: 8];
        fb_b1_c = fb_strad_win_q[{sp1, 3'b000} +: 8];
      end else begin
        fb_b0_c = fb_line_data_q[{fb_cur_off_q, 3'b000} +: 8];
        fb_b1_c = (fb_cur_off_q < 6'd63) ?
                  fb_line_data_q[{(fb_cur_off_q + 6'd1), 3'b000} +: 8] : 8'd0;
      end
    end

    assign lut_rd_map_o   = fb_map_q;
    assign lut_rd_addr0_o = fb_b0_c;
    assign lut_rd_addr1_o = fb_b1_c;
    assign aux_rd_addr_o  = {fb_b0_c[7:6], fb_b0_c[2:0]};

    v32_len_lut_entry_t fb_lde0_c;
    v32_aux_len_entry_t fb_ade0_c;
    assign fb_lde0_c = v32_len_lut_entry_t'(lut_rd_desc0_i);
    assign fb_ade0_c = v32_aux_len_entry_t'(aux_rd_desc_i);

    logic [LANES-1:0][127:0] fp_norm_c, fp_post_c;
    logic [LANES-1:0][1:0]   fp_map_c;
    logic [LANES-1:0][7:0]   fp_flags_c, fp_key_c;
    logic [LANES-1:0][2:0]   fp_pfx_c;

    for (genvar l = 0; l < int'(LANES); l = l + 1) begin : g_fp_pfx
      always_comb begin : comb_fp_pfx
        logic [127:0] raw16;
        raw16 = extract_16b(line_data_i, fp_off_c[l]);
        run_pfx_walker(
            raw16, fp_len_c[l],
            endian_swap_i || (mode_i == V32_MODE_FIXED32_BE),
            fp_norm_c[l], fp_post_c[l], fp_map_c[l], fp_flags_c[l], fp_pfx_c[l], fp_key_c[l]
        );
      end
    end

    always_ff @(posedge clk_i) begin : ff_omni_d0
      if (!rst_n_i || flush_i) begin
        fb_active_q         <= 1'b0;
        fb_is_strad_q       <= 1'b0;
        fb_strad_pc_q       <= 64'd0;
        fb_strad_prev_len_q <= 4'd0;
        fb_strad_win_q      <= 128'd0;
        fb_line_pc_hi_q     <= 58'd0;
        fb_line_data_q      <= 512'd0;
        fb_pmp_ok_q         <= 1'b1;
        fb_had_bndry_q      <= 1'b0;
        fb_orig_bndry_q     <= 64'd0;
        fb_br_tgt_q         <= 64'd0;
        fb_start_off_q      <= 6'd0;
        fb_cur_off_q        <= 6'd0;
        fb_st_q             <= CS_START;
        fb_map_q            <= 2'd0;
        fb_op16_q           <= 1'b0;
        fb_pimm_q           <= 3'd0;
        fb_a2allow_q        <= 1'b0;
        fb_a2cond4_q        <= 1'b0;
        fb_a2disp_q         <= 4'd0;
        fb_vtwo_q           <= 1'b0;
        fb_vpost_q          <= 4'd0;
        fb_vcnt_q           <= 4'd0;
        resp_v_q            <= 1'b0;
        out_v_q             <= '0;
        out_pc_q            <= '0;
        out_len_q           <= '0;
        out_raw_q           <= '0;
        out_post_q          <= '0;
        out_map_q           <= '0;
        out_flags_q         <= '0;
        out_pfx_q           <= '0;
        out_key_q           <= '0;
        out_br_tgt_q        <= '0;
        out_fault_q         <= '0;
        next_off_q          <= 7'd0;
        line_done_q         <= 1'b0;
        strad_v_q           <= 1'b0;
        strad_bytes_q       <= 120'd0;
        strad_len_q         <= 4'd0;
        strad_pc_q          <= 64'd0;
        strad_pmp_q         <= 1'b1;
        repair_v_q          <= 1'b0;
        repair_bits_q       <= 64'd0;
      end else begin
        repair_v_q <= 1'b0;

        if (fb_active_q) begin
          logic       fb_emit;
          logic       fb_force_strad;
          logic [4:0] fb_len5;
          logic [3:0] fb_len4;
          logic [5:0] max_off;
          logic       can_strad_more;
          fb_emit        = 1'b0;
          fb_force_strad = 1'b0;
          fb_len5        = 5'd1;
          fb_len4        = 4'd1;
          max_off        = fb_is_strad_q ? 6'd14 : 6'd63;
          can_strad_more = !fb_is_strad_q && ((fb_cur_off_q - fb_start_off_q) < 6'd14);

          unique case (fb_st_q)
            CS_START, CS_PFX: begin
              unique case (fb_lde0_c.len_class)
                V32_LEN_PFX: begin
                  if ((fb_cur_off_q < max_off) && ((fb_cur_off_q - fb_start_off_q) < 6'd14)) begin
                    fb_st_q      <= CS_PFX;
                    fb_cur_off_q <= fb_cur_off_q + 6'd1;
                    fb_op16_q    <= fb_op16_q | fb_lde0_c.param[2];
                    if (fb_lde0_c.param[4]) begin
                      fb_map_q <= fb_lde0_c.param[1:0];
                    end
                  end else begin
                    // P0-FE-7: if prefix hits end of 64B line below 15B cap, stash straddle!
                    fb_emit        = 1'b1;
                    fb_force_strad = can_strad_more && (fb_cur_off_q >= max_off);
                    fb_len5        = 5'((fb_cur_off_q - fb_start_off_q) + 6'd1);
                  end
                end
                V32_LEN_FIXED, V32_LEN_FIXED_OPSIZE: begin
                  if ((fb_st_q == CS_START) && (fb_lde0_c.len_class == V32_LEN_FIXED) && (fb_lde0_c.param == 5'd16)) begin
                    fb_emit = 1'b1;
                    fb_len5 = 5'd16;
                  end else begin
                    logic [3:0] bf;
                    logic [6:0] tot7;
                    bf = (fb_lde0_c.param[3:0] == 4'd0) ? 4'd1 : fb_lde0_c.param[3:0];
                    if ((fb_lde0_c.len_class == V32_LEN_FIXED_OPSIZE) && fb_op16_q && (bf >= 4'd3)) begin
                      bf = bf - 4'd2;
                    end
                    tot7    = {1'b0, (fb_cur_off_q - fb_start_off_q)} + {3'b000, bf};
                    fb_emit = 1'b1;
                    fb_len5 = (tot7 >= 7'd15) ? 5'd15 : tot7[4:0];
                  end
                end
                V32_LEN_AUX_MOD: begin
                  logic [2:0] eimm;
                  eimm = fb_lde0_c.param[2:0];
                  if (fb_lde0_c.param[3] && fb_op16_q && (eimm == 3'd4)) begin
                    eimm = 3'd2;
                  end
                  if (fb_cur_off_q < max_off) begin
                    fb_st_q      <= CS_AUX1;
                    fb_cur_off_q <= fb_cur_off_q + 6'd1;
                    fb_pimm_q    <= eimm;
                    fb_a2allow_q <= fb_lde0_c.param[4];
                  end else begin
                    // Straddles past end-of-line: stash residue via strad_valid_o
                    fb_emit        = 1'b1;
                    fb_force_strad = can_strad_more;
                    fb_len5        = 5'((fb_cur_off_q - fb_start_off_q) + 6'd2);
                  end
                end
                V32_LEN_VARINT_1, V32_LEN_VARINT_2: begin
                  if (fb_cur_off_q < max_off) begin
                    fb_st_q      <= CS_VARINT;
                    fb_cur_off_q <= fb_cur_off_q + 6'd1;
                    fb_vtwo_q    <= (fb_lde0_c.len_class == V32_LEN_VARINT_2);
                    fb_vpost_q   <= fb_lde0_c.param[3:0];
                    fb_vcnt_q    <= 4'd0;
                  end else begin
                    fb_emit        = 1'b1;
                    fb_force_strad = can_strad_more;
                    fb_len5        = 5'((fb_cur_off_q - fb_start_off_q) + 6'd2);
                  end
                end
                V32_LEN_HALFWORD_ESC: begin
                  // P0-FE-4: inspect byte 1 in target map
                  if (fb_cur_off_q < max_off) begin
                    fb_st_q      <= CS_HW_ESC;
                    fb_cur_off_q <= fb_cur_off_q + 6'd1;
                    fb_map_q     <= fb_lde0_c.param[1:0];
                  end else begin
                    fb_emit        = 1'b1;
                    fb_force_strad = can_strad_more;
                    fb_len5        = 5'((fb_cur_off_q - fb_start_off_q) + 6'd2);
                  end
                end
                default: begin
                  logic [6:0] tot7;
                  tot7    = {1'b0, (fb_cur_off_q - fb_start_off_q)} + 7'd1;
                  fb_emit = 1'b1;
                  fb_len5 = (tot7 >= 7'd15) ? 5'd15 : tot7[4:0];
                end
              endcase
            end

            CS_HW_ESC: begin
              logic [3:0] hwl;
              logic [6:0] tot7;
              hwl     = (fb_lde0_c.param[3:0] >= 4'd2) ? fb_lde0_c.param[3:0] : 4'd2;
              tot7    = {1'b0, (fb_cur_off_q - fb_start_off_q - 6'd1)} + {3'b000, hwl};
              fb_emit = 1'b1;
              fb_len5 = (tot7 >= 7'd15) ? 5'd15 : tot7[4:0];
            end

            CS_AUX1: begin
              if (fb_a2allow_q && fb_ade0_c.has_aux2) begin
                if (fb_cur_off_q < max_off) begin
                  fb_st_q      <= CS_AUX2;
                  fb_cur_off_q <= fb_cur_off_q + 6'd1;
                  fb_a2cond4_q <= fb_ade0_c.aux2_cond_disp4;
                  fb_a2disp_q  <= fb_ade0_c.disp_bytes;
                end else begin
                  // P0-FE-7: AUX2 byte lies on next 64B line -> force straddle!
                  fb_emit        = 1'b1;
                  fb_force_strad = can_strad_more;
                  fb_len5        = 5'((fb_cur_off_q - fb_start_off_q) + 6'd2);
                end
              end else begin
                logic [6:0] tot7;
                tot7    = {1'b0, (fb_cur_off_q - fb_start_off_q)} + 7'd1 +
                          {3'b000, fb_ade0_c.disp_bytes} + {4'b0000, fb_pimm_q};
                fb_emit = 1'b1;
                fb_len5 = (tot7 >= 7'd15) ? 5'd15 : tot7[4:0];
              end
            end

            CS_AUX2: begin
              logic [3:0] ed4;
              logic [6:0] tot7;
              ed4     = (fb_a2cond4_q && (fb_b0_c[2:0] == aux2_disp4_code_i)) ? 4'd4 : 4'd0;
              tot7    = {1'b0, (fb_cur_off_q - fb_start_off_q)} + 7'd1 +
                        {3'b000, fb_a2disp_q} + {3'b000, ed4} + {4'b0000, fb_pimm_q};
              fb_emit = 1'b1;
              fb_len5 = (tot7 >= 7'd15) ? 5'd15 : tot7[4:0];
            end

            CS_VARINT: begin
              logic b0_want, b1_want, b0_c, b1_c;
              b0_want = fb_b0_c[7] && (fb_vcnt_q < 4'd9);
              b1_want = fb_b1_c[7] && (fb_vcnt_q < 4'd8);
              b0_c    = b0_want && (fb_cur_off_q < max_off);
              b1_c    = b1_want && ({1'b0, fb_cur_off_q} + 7'd1 < {1'b0, max_off});
              if (b0_c && b1_c) begin
                fb_cur_off_q <= fb_cur_off_q + 6'd2;
                fb_vcnt_q    <= fb_vcnt_q + 4'd2;
              end else if (b0_c && !b1_c) begin
                if (b1_want && ({1'b0, fb_cur_off_q} + 7'd1 >= {1'b0, max_off})) begin
                  // P0-FE-7: Byte 1 continues onto next 64B line -> force straddle!
                  fb_emit        = 1'b1;
                  fb_force_strad = can_strad_more;
                  fb_len5        = 5'd15;
                end else if (fb_vtwo_q && ({1'b0, fb_cur_off_q} + 7'd1 < {1'b0, max_off})) begin
                  fb_cur_off_q <= fb_cur_off_q + 6'd2;
                  fb_vtwo_q    <= 1'b0;
                  fb_vcnt_q    <= 4'd0;
                end else if (fb_vtwo_q) begin
                  // P0-FE-7: Second varint starts on next 64B line -> force straddle!
                  fb_emit        = 1'b1;
                  fb_force_strad = can_strad_more;
                  fb_len5        = 5'd15;
                end else begin
                  logic [6:0] tot7;
                  tot7    = {1'b0, (fb_cur_off_q - fb_start_off_q)} + 7'd2 + {3'b000, fb_vpost_q};
                  fb_emit = 1'b1;
                  fb_len5 = (tot7 >= 7'd15) ? 5'd15 : tot7[4:0];
                end
              end else if (b0_want && (fb_cur_off_q >= max_off)) begin
                // P0-FE-7: Byte 0 continues onto next 64B line -> force straddle!
                fb_emit        = 1'b1;
                fb_force_strad = can_strad_more;
                fb_len5        = 5'd15;
              end else if (fb_vtwo_q && (fb_cur_off_q < max_off)) begin
                fb_cur_off_q <= fb_cur_off_q + 6'd1;
                fb_vtwo_q    <= 1'b0;
                fb_vcnt_q    <= 4'd0;
              end else if (fb_vtwo_q) begin
                // P0-FE-7: Second varint starts on next 64B line -> force straddle!
                fb_emit        = 1'b1;
                fb_force_strad = can_strad_more;
                fb_len5        = 5'd15;
              end else begin
                logic [6:0] tot7;
                tot7    = {1'b0, (fb_cur_off_q - fb_start_off_q)} + 7'd1 + {3'b000, fb_vpost_q};
                fb_emit = 1'b1;
                fb_len5 = (tot7 >= 7'd15) ? 5'd15 : tot7[4:0];
              end
            end

            default: begin
              fb_emit = 1'b1;
              fb_len5 = 5'd1;
            end
          endcase

          fb_len4 = (fb_len5 == 5'd16) ? 4'd0 : fb_len5[3:0];

          if (fb_emit && out_can_accept_c) begin
            logic [127:0] raw16, nrm16, pst16;
            logic [1:0]   fmap;
            logic [7:0]   fflg, fkey;
            logic [2:0]   fpfx;
            logic [6:0]   nxt7;
            logic [63:0]  rep;

            if (fb_is_strad_q) begin
              // Cross-line stitched instruction completed!
              logic [4:0] consumed_new5;
              raw16 = fb_strad_win_q;
              run_pfx_walker(
                  raw16, fb_len4,
                  endian_swap_i || (mode_i == V32_MODE_FIXED32_BE),
                  nrm16, pst16, fmap, fflg, fpfx, fkey
              );
              consumed_new5  = (fb_len5 > {1'b0, fb_strad_prev_len_q}) ? (fb_len5 - {1'b0, fb_strad_prev_len_q}) : 5'd0;
              fb_active_q    <= 1'b0;
              fb_is_strad_q  <= 1'b0;
              resp_v_q       <= 1'b1;
              out_v_q        <= '0;
              out_v_q[0]     <= 1'b1;
              out_pc_q[0]    <= fb_strad_pc_q;
              out_len_q[0]   <= fb_len4;
              out_raw_q[0]   <= nrm16;
              out_post_q[0]  <= pst16;
              out_map_q[0]   <= fmap;
              out_flags_q[0] <= fflg;
              out_pfx_q[0]   <= fpfx;
              out_key_q[0]   <= fkey;
              out_br_tgt_q   <= '0;
              out_fault_q    <= '0;
              out_fault_q[0] <= !fb_pmp_ok_q;
              next_off_q     <= {2'b00, consumed_new5};
              line_done_q    <= 1'b0;
              strad_v_q      <= 1'b0;
            end else if (fb_force_strad || (({1'b0, fb_start_off_q} + {2'b00, fb_len5}) > 7'd64)) begin
              // P0-FE-4 & P0-FE-7: Cold fallback crossed 64B end-of-line -> stash residue, NEVER truncate!
              /* verilator lint_off UNUSEDSIGNAL */
              logic [127:0] tail16;
              /* verilator lint_on UNUSEDSIGNAL */
              tail16        = extract_16b(fb_line_data_q, fb_start_off_q);
              fb_active_q   <= 1'b0;
              resp_v_q      <= 1'b1;
              out_v_q       <= '0;
              next_off_q    <= 7'd64;
              line_done_q   <= 1'b1;
              strad_v_q     <= 1'b1;
              strad_bytes_q <= tail16[119:0];
              strad_len_q   <= 4'(7'd64 - {1'b0, fb_start_off_q});
              strad_pc_q    <= {fb_line_pc_hi_q, fb_start_off_q};
              strad_pmp_q   <= fb_pmp_ok_q;
            end else begin
              logic rep_converged;
              raw16 = extract_16b(fb_line_data_q, fb_start_off_q);
              run_pfx_walker(
                  raw16, fb_len4,
                  endian_swap_i || (mode_i == V32_MODE_FIXED32_BE),
                  nrm16, pst16, fmap, fflg, fpfx, fkey
              );
              nxt7          = {1'b0, fb_start_off_q} + {2'b00, fb_len5};
              // Sound P0-1 boundary repair invariant: repair ONLY on exact convergence onto
              // an existing boundary suffix `fb_orig_bndry_q[nxt7]` (preserving tail_strad),
              // and clear preceding bits within 16B so no predecessor can falsely truncate!
              rep_converged = (nxt7 < 7'd64) && fb_orig_bndry_q[nxt7[5:0]];

              rep = fb_orig_bndry_q;
              for (int unsigned p = 0; p < 64; p = p + 1) begin
                if ((p < int'(fb_start_off_q)) && ((p + 16) >= int'(fb_start_off_q))) begin
                  rep[p] = 1'b0;
                end
              end
              rep[fb_start_off_q] = 1'b1;
              for (int unsigned b = 1; b < 16; b = b + 1) begin
                if ((b < int'(fb_len5)) && ((int'(fb_start_off_q) + b) < 64)) begin
                  rep[int'(fb_start_off_q) + b] = 1'b0;
                end
              end

              fb_active_q     <= 1'b0;
              resp_v_q        <= 1'b1;
              out_v_q         <= '0;
              out_v_q[0]      <= 1'b1;
              out_pc_q[0]     <= {fb_line_pc_hi_q, fb_start_off_q};
              out_len_q[0]    <= fb_len4;
              out_raw_q[0]    <= nrm16;
              out_post_q[0]   <= pst16;
              out_map_q[0]    <= fmap;
              out_flags_q[0]  <= fflg;
              out_pfx_q[0]    <= fpfx;
              out_key_q[0]    <= fkey;
              out_br_tgt_q    <= '0;
              out_br_tgt_q[0] <= fb_br_tgt_q[fb_start_off_q];
              out_fault_q     <= '0;
              out_fault_q[0]  <= !fb_pmp_ok_q;
              next_off_q      <= nxt7;
              line_done_q     <= (nxt7 >= 7'd64);
              strad_v_q       <= 1'b0;
              // P0-TOP-8(a) + Sound P0-1: repair only when started from valid entry AND converged!
              repair_v_q      <= fb_had_bndry_q && rep_converged;
              repair_bits_q   <= rep;
            end
          end else if (resp_v_q && resp_ready_i) begin
            resp_v_q <= 1'b0;
            out_v_q  <= '0;
          end
        end else if (req_valid_i && out_can_accept_c) begin
          if (fast_bndry_hit_c) begin
            resp_v_q    <= 1'b1;
            out_v_q     <= fp_v_c;
            next_off_q  <= fp_next_off_c;
            line_done_q <= fp_line_done_c;
            strad_v_q   <= fp_emit_strad_c;
            if (fp_emit_strad_c) begin
              /* verilator lint_off UNUSEDSIGNAL */
              logic [127:0] st16;
              /* verilator lint_on UNUSEDSIGNAL */
              st16          = extract_16b(line_data_i, fp_strad_off_c);
              strad_bytes_q <= st16[119:0];
              strad_len_q   <= 4'(7'd64 - {1'b0, fp_strad_off_c});
              strad_pc_q    <= {line_pc_i[63:6], fp_strad_off_c};
              strad_pmp_q   <= line_pmp_x_ok_i;
            end
            for (int unsigned l = 0; l < LANES; l = l + 1) begin
              out_pc_q[l]     <= {line_pc_i[63:6], fp_off_c[l]};
              out_len_q[l]    <= fp_len_c[l];
              out_raw_q[l]    <= fp_norm_c[l];
              out_post_q[l]   <= fp_post_c[l];
              out_map_q[l]    <= fp_map_c[l];
              out_flags_q[l]  <= fp_flags_c[l];
              out_pfx_q[l]    <= fp_pfx_c[l];
              out_key_q[l]    <= fp_key_c[l];
              out_br_tgt_q[l] <= br_tgt_bits_i[fp_off_c[l]];
              out_fault_q[l]  <= !line_pmp_x_ok_i;
            end
          end else if (prev_strad_valid_i) begin
            // Enter cross-line straddle stitcher (P0-CORE-01 requires BOTH lines X=1!)
            fb_active_q         <= 1'b1;
            fb_is_strad_q       <= 1'b1;
            fb_strad_pc_q       <= prev_strad_pc_i;
            fb_strad_prev_len_q <= prev_strad_len_i;
            fb_strad_win_q      <= stitch_strad_16b(prev_strad_bytes_i, prev_strad_len_i, line_data_i);
            fb_line_pc_hi_q     <= line_pc_i[63:6];
            fb_line_data_q      <= line_data_i;
            fb_pmp_ok_q         <= prev_strad_pmp_x_ok_i && line_pmp_x_ok_i;
            fb_start_off_q      <= 6'd0;
            fb_cur_off_q        <= 6'd0;
            fb_st_q             <= CS_START;
            fb_map_q            <= 2'd0;
            fb_op16_q           <= 1'b0;
            fb_pimm_q           <= 3'd0;
            fb_a2allow_q        <= 1'b0;
            fb_a2cond4_q        <= 1'b0;
            fb_a2disp_q         <= 4'd0;
            fb_vtwo_q           <= 1'b0;
            fb_vpost_q          <= 4'd0;
            fb_vcnt_q           <= 4'd0;
            if (resp_v_q && resp_ready_i) begin
              resp_v_q <= 1'b0;
              out_v_q  <= '0;
            end
          end else begin
            fb_active_q     <= 1'b1;
            fb_is_strad_q   <= 1'b0;
            fb_line_pc_hi_q <= line_pc_i[63:6];
            fb_line_data_q  <= line_data_i;
            fb_pmp_ok_q     <= line_pmp_x_ok_i;
            fb_had_bndry_q  <= bndry_valid_i;
            fb_orig_bndry_q <= bndry_valid_i ? bndry_bits_i : 64'd0;
            fb_br_tgt_q     <= br_tgt_bits_i;
            fb_start_off_q  <= pc_off_i;
            fb_cur_off_q    <= pc_off_i;
            fb_st_q         <= CS_START;
            fb_map_q        <= 2'd0;
            fb_op16_q       <= 1'b0;
            fb_pimm_q       <= 3'd0;
            fb_a2allow_q    <= 1'b0;
            fb_a2cond4_q    <= 1'b0;
            fb_a2disp_q     <= 4'd0;
            fb_vtwo_q       <= 1'b0;
            fb_vpost_q      <= 4'd0;
            fb_vcnt_q       <= 4'd0;
            if (resp_v_q && resp_ready_i) begin
              resp_v_q <= 1'b0;
              out_v_q  <= '0;
            end
          end
        end else if (resp_v_q && resp_ready_i) begin
          resp_v_q <= 1'b0;
          out_v_q  <= '0;
        end
      end
    end

    assign busy_o               = fb_active_q;
    assign resp_valid_o         = resp_v_q;
    assign out_valid_o          = out_v_q;
    assign out_pc_o             = out_pc_q;
    assign out_len_o            = out_len_q;
    assign out_bytes_o          = out_raw_q;
    assign out_post_pfx_bytes_o = out_post_q;
    assign out_map_id_o         = out_map_q;
    assign out_pfx_flags_o      = out_flags_q;
    assign out_pfx_len_o        = out_pfx_q;
    assign out_op_key_o         = out_key_q;
    assign out_br_tgt_o         = out_br_tgt_q;
    assign out_fetch_fault_o    = out_fault_q;
    // P0-TOP-9(b): Never expose sticky previous-line next_off_q/line_done_q when resp_v_q==0!
    assign next_off_o           = resp_v_q ? next_off_q : {1'b0, pc_off_i};
    assign line_done_o          = resp_v_q && line_done_q;
    assign strad_valid_o        = strad_v_q;
    assign strad_bytes_o        = strad_bytes_q;
    assign strad_len_o          = strad_len_q;
    assign strad_pc_o           = strad_pc_q;
    assign strad_pmp_x_ok_o     = strad_pmp_q;
    assign repair_valid_o       = repair_v_q;
    assign repair_bndry_bits_o  = repair_bits_q;
  end

endmodule : mosaic_chimera_d0_slicer_v32

`default_nettype wire
`endif // MOSAIC_CHIMERA_D0_SLICER_V32_SV_
