// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Chimera v3.2 -- Unified R01 == 0 Hierarchical Programmable Decoder
// Pipeline (`D1 -> D2`: 4-Map Tier-0 LUT + 32/64-Entry Tier-1 CAM + 16x96b
// Multi-Segment FMT_TBL + 2x32x8b REG_MAP + Dual LSB/MSB VARINT_DEC + TPL_SRAM)
// (`rtl/core/chimera/mosaic_chimera_d1_d2_pipe_v32.sv`)
// ============================================================================
// Seals ALL Phase A & early formal/redteam findings (`#971`, `#973`, `#974`):
//   - `P0-FE-1`: Strict program-order multi-lane emission (holds lanes > m while
//     multi-uop/trapping lane m drains `uop 0..uop_cnt_m1`, full II=1 4W on
//     single-uop streams!).
//   - `P0-FE-2`: Separate `cam_lo/hi_written_q`, `fmt_lo/hi_written_q`, reset/
//     clear `regmap_q` to `8'd0`, strict `TPL_DEPTH` bounds check (zero wrap!),
//     and gated `out_tos_pop/push` on `!lane_trap && !lane_bail`.
//   - `P0-FE-3`: Wires `in_pfx_len_i` and bounds ALL post-prefix extractors
//     (`VARINT_1/2`, `AUX_2STG`, `LE_BYTES`, `BE_BYTES`) by `post_valid_len =
//     len - pfx_len`, propagating `voob` into fail-closed `lane_trap`!
//   - `#971`: 100% pack-driven 4-bit byte-lane replication masks from
//     `fmt.aux_param12[11:4]` inside `eval_mod_imm_rot` (`R01 == 0`).
//   - `#973`: Non-terminating >10B varint sets `overrun_err=1`, 5-bit `off2`
//     in `VARINT_2` prevents 4-bit wrap, out-of-range `in_map_id_i` fails closed.
//
// Active negative-control mutants (NEVER set in shipping builds):
//   - `V32_MUTANT_REGMAP_X0_ALIAS`: aliases guest reg 0 to host reg 0 even when
//     `zero_sink == 0`.
//   - `V32_MUTANT_VARINT_OVERRUN` : omits `post_valid_len` clamping in `VARINT_DEC`.
//
// Strictly R01 == 0, zero `$dlatch`, zero `$div/$mod`, Verilator `-Wall` and
// `slang -Werror` clean.
// ============================================================================

`ifndef MOSAIC_CHIMERA_D1_D2_PIPE_V32_SV_
`define MOSAIC_CHIMERA_D1_D2_PIPE_V32_SV_

`resetall
`default_nettype none

module mosaic_chimera_d1_d2_pipe_v32
  import mosaic_chimera_v32_pkg::*;
#(
    parameter bit          PROFILE_NANO = 1'b0,
    parameter int unsigned LANES        = PROFILE_NANO ? 1 : 4,
    parameter int unsigned LUT_MAPS     = PROFILE_NANO ? 2 : 4,
    parameter int unsigned CAM_ENTRIES  = PROFILE_NANO ? 32 : 64,
    parameter int unsigned FMT_ENTRIES  = 16,
    parameter int unsigned TPL_DEPTH    = PROFILE_NANO ? 512 : 2048,
    localparam int unsigned MAP_IDX_W   = (LUT_MAPS <= 1) ? 1 : $clog2(LUT_MAPS),
    localparam int unsigned CAM_IDX_W   = (CAM_ENTRIES <= 1) ? 1 : $clog2(CAM_ENTRIES),
    localparam int unsigned FMT_IDX_W   = (FMT_ENTRIES <= 1) ? 1 : $clog2(FMT_ENTRIES),
    localparam int unsigned TPL_ADDR_W  = (TPL_DEPTH <= 1) ? 1 : $clog2(TPL_DEPTH)
) (
    input  logic                            clk_i,
    input  logic                            rst_n_i,
    input  logic                            flush_i,

    // Global table clear & pack-ready gate (P0-CHIM-01)
    input  logic                            tables_clear_i        = 1'b0,
    input  logic                            pack_ready_i          = 1'b1,
    input  logic                            dyn_bailout_en_i      = 1'b1,
    input  logic [5:0]                      guest_sp_reg_i        = 6'd2,
    input  logic [5:0]                      guest_fp_reg_i        = 6'd8,
    input  logic [3:0][3:0]                 map_tpl_page_base_i   = '0,
    input  logic                            cam_hi_byte4_en_i     = 1'b0,

    // Tier-0 Direct LUT write port (`LUT_MAPS x 256 x 16b`)
    input  logic                            tier0_we_i            = 1'b0,
    input  logic [9:0]                      tier0_idx_i           = 10'd0,
    input  logic [15:0]                     tier0_wdata_i         = 16'd0,

    // Tier-1 Priority CAM write port (`CAM_ENTRIES`)
    input  logic                            tier1_we_i            = 1'b0,
    input  logic                            tier1_hi_i            = 1'b0,
    input  logic [5:0]                      tier1_idx_i           = 6'd0,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]                     tier1_wdata_i         = 64'd0,
    /* verilator lint_on UNUSEDSIGNAL */

    // 16-Entry x 96-bit FMT_TBL write port
    input  logic                            fmt_we_i              = 1'b0,
    input  logic                            fmt_hi_i              = 1'b0,
    input  logic [3:0]                      fmt_idx_i             = 4'd0,
    input  logic [63:0]                     fmt_wdata_i           = 64'd0,

    // 2-Context x 32-Entry x 8-bit REG_MAP write port
    input  logic                            regmap_we_i           = 1'b0,
    input  logic [5:0]                      regmap_idx_i          = 6'd0,
    input  logic [7:0]                      regmap_wdata_i        = 8'd0,

    // TPL_SRAM write port (`TPL_DEPTH x 64b`) + external fail-closed written bitmap
    input  logic                            tpl_we_i              = 1'b0,
    input  logic [TPL_ADDR_W-1:0]           tpl_addr_i            = '0,
    input  logic [63:0]                     tpl_wdata_i           = 64'd0,
    input  logic [TPL_DEPTH-1:0]            tpl_written_bitmap_i  = {TPL_DEPTH{1'b1}},

    // Shared Slot-0 Hook CAM read port on TPL_SRAM
    input  logic                            hook_tpl_rd_en_i      = 1'b0,
    input  logic [TPL_ADDR_W-1:0]           hook_tpl_rd_addr_i    = '0,
    output logic [63:0]                     hook_tpl_rd_data_o,
    output logic                            hook_tpl_rd_written_o,

    // Input bundle from D0_v32 / Microstate_v32
    input  logic [LANES-1:0]                in_valid_i,
    input  logic [LANES-1:0][63:0]          in_pc_i,
    input  logic [LANES-1:0][3:0]           in_len_i,
    input  logic [LANES-1:0][2:0]           in_pfx_len_i          = '0,
    input  logic [LANES-1:0][127:0]         in_bytes_i,
    input  logic [LANES-1:0][127:0]         in_post_pfx_bytes_i,
    input  logic [LANES-1:0][1:0]           in_map_id_i,
    input  logic [LANES-1:0][7:0]           in_pfx_flags_i,
    input  logic [LANES-1:0][7:0]           in_op_key_i,
    input  logic [LANES-1:0]                in_pred_en_i          = '0,
    input  logic [LANES-1:0][3:0]           in_pred_cond_i        = '0,
    input  logic [LANES-1:0]                in_pred_pol_i         = '0,
    input  logic [LANES-1:0]                in_bd_slot_i          = '0,
    input  logic [LANES-1:0]                in_br_tgt_i           = '0,
    input  logic [LANES-1:0]                in_fetch_fault_i      = '0,
    output logic                            in_ready_o,

    // Decoded 112-bit Unified Superset Uop output stream
    input  logic                            out_ready_i           = 1'b1,
    input  logic [LANES-1:0]                out_accept_mask_i     = {LANES{1'b1}},
    output logic [LANES-1:0]                out_valid_o,
    output logic [LANES-1:0][111:0]         out_uop_o,
    output logic [LANES-1:0][63:0]          out_pc_o,
    output logic [LANES-1:0][1:0]           out_map_id_o,
    output logic [LANES-1:0][7:0]           out_op_key_o,
    output logic [LANES-1:0][63:0]          out_imm64_o,
    output logic [LANES-1:0][31:0]          out_aux_imm_o,
    output logic [LANES-1:0][3:0]           out_varint_len_o,
    output logic [LANES-1:0]                out_varint_oob_o,
    output logic [LANES-1:0][2:0]           out_tos_pop_o,
    output logic [LANES-1:0][1:0]           out_tos_push_o,
    output logic [LANES-1:0]                out_mfirst_o,
    output logic [LANES-1:0]                out_mlast_o,
    output logic [LANES-1:0][3:0]           out_upc_o,
    output logic [LANES-1:0]                out_br_tgt_o,
    output logic [LANES-1:0]                out_is_arch_pc_wr_o,
    output logic [LANES-1:0]                out_is_arch_pc_rd_o,
    output logic [LANES-1:0]                out_is_back_br_o,
    output logic [LANES-1:0]                out_is_bailout_o,
    output logic [LANES-1:0][6:0]           out_bail_class_o,
    output logic [LANES-1:0]                out_trap_o,
    output logic [LANES-1:0][7:0]           out_fault_code_o,
    output logic                            busy_o
);

  // ==========================================================================
  // 1. Programmable Pack v3.2 Tables with Per-Word Fail-Closed Written Bitmaps
  // ==========================================================================
  logic [15:0]  tier0_lut_q      [0:LUT_MAPS-1][0:255];
  logic [255:0] tier0_written_q  [0:LUT_MAPS-1];

  logic [CAM_ENTRIES-1:0]       cam_valid_q;
  logic [CAM_ENTRIES-1:0]       cam_lo_written_q;
  logic [CAM_ENTRIES-1:0]       cam_hi_written_q;
  logic [CAM_ENTRIES-1:0][39:0] cam_mask_q;
  logic [CAM_ENTRIES-1:0][39:0] cam_match_q;
  logic [CAM_ENTRIES-1:0][10:0] cam_tpl_addr_q;
  logic [CAM_ENTRIES-1:0][2:0]  cam_uop_mode_q;
  logic [CAM_ENTRIES-1:0][3:0]  cam_fmt_id_q;

  logic [95:0]             fmt_tbl_q        [0:FMT_ENTRIES-1];
  logic [FMT_ENTRIES-1:0]  fmt_lo_written_q;
  logic [FMT_ENTRIES-1:0]  fmt_hi_written_q;

  logic [7:0]              regmap_q         [0:1][0:31];
  logic [63:0]             tpl_sram_q       [0:TPL_DEPTH-1];
  logic [TPL_DEPTH-1:0]    tpl_local_written_q;

  always_ff @(posedge clk_i) begin : ff_bulk_tables
    if (tier0_we_i && (int'(tier0_idx_i[9:8]) < int'(LUT_MAPS))) begin
      tier0_lut_q[tier0_idx_i[8 +: MAP_IDX_W]][tier0_idx_i[7:0]] <= tier0_wdata_i;
    end
    if (tier1_we_i && (int'(tier1_idx_i) < int'(CAM_ENTRIES))) begin
      if (!tier1_hi_i) begin
        cam_mask_q[tier1_idx_i[CAM_IDX_W-1:0]]     <= tier1_wdata_i[39:0];
        cam_fmt_id_q[tier1_idx_i[CAM_IDX_W-1:0]]   <= tier1_wdata_i[49:46];
        cam_uop_mode_q[tier1_idx_i[CAM_IDX_W-1:0]] <= tier1_wdata_i[52:50];
        cam_tpl_addr_q[tier1_idx_i[CAM_IDX_W-1:0]] <= tier1_wdata_i[63:53];
      end else begin
        cam_match_q[tier1_idx_i[CAM_IDX_W-1:0]] <= tier1_wdata_i[39:0] & cam_mask_q[tier1_idx_i[CAM_IDX_W-1:0]];
      end
    end
    if (fmt_we_i && (int'(fmt_idx_i) < int'(FMT_ENTRIES))) begin
      if (!fmt_hi_i) begin
        fmt_tbl_q[fmt_idx_i[FMT_IDX_W-1:0]][63:0]  <= fmt_wdata_i;
      end else begin
        fmt_tbl_q[fmt_idx_i[FMT_IDX_W-1:0]][95:64] <= fmt_wdata_i[31:0];
      end
    end
    if (tpl_we_i) begin
      tpl_sram_q[tpl_addr_i] <= tpl_wdata_i;
    end
  end

  // Resettable valid/written bitmaps + fail-closed regmap clear (512 FFs, #973)
  always_ff @(posedge clk_i) begin : ff_valid_bitmaps
    if (!rst_n_i || tables_clear_i) begin
      for (int unsigned m = 0; m < LUT_MAPS; m = m + 1) begin
        tier0_written_q[m] <= 256'd0;
      end
      cam_valid_q         <= '0;
      cam_lo_written_q    <= '0;
      cam_hi_written_q    <= '0;
      fmt_lo_written_q    <= '0;
      fmt_hi_written_q    <= '0;
      tpl_local_written_q <= '0;
      for (int unsigned ctx = 0; ctx < 2; ctx = ctx + 1) begin
        for (int unsigned r = 0; r < 32; r = r + 1) begin
          regmap_q[ctx][r] <= 8'd0;
        end
      end
    end else begin
      if (tier0_we_i && (int'(tier0_idx_i[9:8]) < int'(LUT_MAPS))) begin
        tier0_written_q[tier0_idx_i[8 +: MAP_IDX_W]][tier0_idx_i[7:0]] <= 1'b1;
      end
      if (tier1_we_i && (int'(tier1_idx_i) < int'(CAM_ENTRIES))) begin
        if (!tier1_hi_i) begin
          cam_lo_written_q[tier1_idx_i[CAM_IDX_W-1:0]] <= 1'b1;
        end else begin
          cam_valid_q[tier1_idx_i[CAM_IDX_W-1:0]]      <= tier1_wdata_i[63];
          cam_hi_written_q[tier1_idx_i[CAM_IDX_W-1:0]] <= 1'b1;
        end
      end
      if (fmt_we_i && (int'(fmt_idx_i) < int'(FMT_ENTRIES))) begin
        if (!fmt_hi_i) begin
          fmt_lo_written_q[fmt_idx_i[FMT_IDX_W-1:0]] <= 1'b1;
        end else begin
          fmt_hi_written_q[fmt_idx_i[FMT_IDX_W-1:0]] <= 1'b1;
        end
      end
      if (regmap_we_i) begin
        regmap_q[regmap_idx_i[5]][regmap_idx_i[4:0]] <= regmap_wdata_i;
      end
      if (tpl_we_i) begin
        tpl_local_written_q[tpl_addr_i] <= 1'b1;
      end
    end
  end

  assign hook_tpl_rd_data_o    = hook_tpl_rd_en_i ? tpl_sram_q[hook_tpl_rd_addr_i] : 64'd0;
  assign hook_tpl_rd_written_o = hook_tpl_rd_en_i &&
                                 tpl_local_written_q[hook_tpl_rd_addr_i] &&
                                 tpl_written_bitmap_i[hook_tpl_rd_addr_i];

  // ==========================================================================
  // 2. Pure Combinational Field Extraction Helpers
  // ==========================================================================
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [4:0] extract_guest_reg5(
      input logic [31:0]   insn32,
      input v32_reg_desc_t rdesc,
      input logic [1:0]    ext_sel,
      input logic [7:0]    pfx_flags
  );
    logic [31:0] sh;
    logic [4:0]  raw5;
    sh   = insn32 >> rdesc.bit_pos;
    raw5 = sh[4:0];
    case ({rdesc.width_m1, ext_sel})
      3'b000:  return {2'b00, raw5[2:0]};
      3'b001:  return {1'b0, pfx_flags[2], raw5[2:0]};
      3'b010:  return {1'b0, pfx_flags[0], raw5[2:0]};
      3'b011:  return {1'b0, pfx_flags[1], raw5[2:0]};
      3'b100:  return raw5[4:0];
      3'b101:  return {1'b0, raw5[3:0]};
      3'b110:  return {1'b0, insn32[7], raw5[2:0]};
      default: return {pfx_flags[3], raw5[3:0]};
    endcase
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  task automatic lookup_regmap(
      input  logic       ctx_sel,
      input  logic [4:0] g_reg,
      output logic [5:0] host_reg,
      output logic       is_arch_pc,
      output logic       is_spill_slot,
      output logic       alias_x0_fault
  );
    v32_regmap_entry_t re;
    re             = v32_regmap_entry_t'(regmap_q[ctx_sel][g_reg]);
    is_arch_pc     = 1'b0;
    is_spill_slot  = 1'b0;
    alias_x0_fault = 1'b0;

`ifdef V32_MUTANT_REGMAP_X0_ALIAS
    if (g_reg == 5'd0) begin
      host_reg = 6'd0;
    end else if (re.zero_sink) begin
      host_reg = 6'd0;
    end else if (re.mem_spill_slot) begin
      host_reg      = re.host_reg;
      is_spill_slot = 1'b1;
    end else begin
      host_reg = re.host_reg;
    end
`else
    if (re.zero_sink) begin
      host_reg = 6'd0;
    end else if (re.mem_spill_slot) begin
      host_reg      = re.host_reg;
      is_spill_slot = 1'b1;
    end else if (re.host_reg == 6'd0) begin
      host_reg       = 6'd0;
      alias_x0_fault = 1'b1;
    end else if (re.host_reg == V32_REG_ARCH_PC) begin
      host_reg   = 6'd0;
      is_arch_pc = 1'b1;
    end else begin
      host_reg = re.host_reg;
    end
`endif
  endtask

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [14:0] extract_seg_bits(
      input logic [63:0]  win64,
      input v32_imm_seg_t seg,
      input logic         sign_msb
  );
    logic [63:0] sh;
    logic [14:0] raw;
    logic [14:0] mask;
    sh   = win64 >> seg.bit_pos;
    mask = (seg.len == 4'd0) ? 15'd0 : ((15'd1 << seg.len) - 15'd1);
    raw  = sh[14:0] & mask;
    if (seg.xnor_sign) begin
      raw = (~(raw ^ {15{sign_msb}})) & mask;
    end
    return raw;
  endfunction

  function automatic logic [63:0] eval_bitfield_segs(
      input logic [63:0]    win64,
      input v32_fmt_entry_t fmt
  );
    v32_imm_seg_t segs [0:4];
    logic [63:0]  acc;
    logic         sign_msb;
    logic [63:0]  sext_v;

    segs[0] = fmt.imm_seg0;
    segs[1] = fmt.imm_seg1;
    segs[2] = fmt.imm_seg2;
    segs[3] = fmt.imm_seg3;
    segs[4] = v32_imm_seg_t'(fmt.aux_param12[10:0]);

    if (segs[0].len != 4'd0) begin
      logic [63:0] s0_sh;
      s0_sh    = win64 >> (segs[0].bit_pos + {2'b00, segs[0].len} - 6'd1);
      sign_msb = s0_sh[0];
    end else begin
      sign_msb = 1'b0;
    end

    acc = 64'd0;
    for (int unsigned i = 0; i < 5; i = i + 1) begin
      if (segs[i].len != 4'd0) begin
        logic [14:0] sb;
        sb  = extract_seg_bits(win64, segs[i], sign_msb);
        acc = (acc << segs[i].len) | {49'd0, sb};
      end
    end

    sext_v = acc;
    if (fmt.sext_bit != 5'd0) begin
      logic [4:0]  sidx;
      logic        sb_bit;
      logic [63:0] keep_mask;
      sidx      = fmt.sext_bit - 5'd1;
      sb_bit    = acc[{1'b0, sidx}];
      keep_mask = (64'd1 << fmt.sext_bit) - 64'd1;
      sext_v    = sb_bit ? (acc | ~keep_mask) : (acc & keep_mask);
    end

    return sext_v << fmt.scale_lshift;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // Unified Dual-Endian Hardware VARINT_DEC (LSB-first OR MSB-first, 1..10B)
  // #973 & P0-FE-3: strictly bounded by post_valid_len AND flags >10B non-terminating varint!
  task automatic decode_varint_bounded(
      input  logic [127:0] raw128,
      input  logic [3:0]   start_off,
      input  logic [3:0]   valid_len,
      input  logic         use_msb,
      input  logic         is_signed,
      output logic [63:0]  val_out,
      output logic [3:0]   bytes_used,
      output logic         overrun_err
  );
    logic [63:0] acc;
    logic        done;
    logic [3:0]  cnt;
    logic        first_sign_msb;
    logic        last_sign_lsb;

    acc            = 64'd0;
    done           = 1'b0;
    cnt            = 4'd0;
    first_sign_msb = 1'b0;
    last_sign_lsb  = 1'b0;
    overrun_err    = 1'b0;

    for (int unsigned k = 0; k < 10; k = k + 1) begin
      logic [4:0] bidx5;
      bidx5 = {1'b0, start_off} + 5'(k);
      if (!done) begin
`ifdef V32_MUTANT_VARINT_OVERRUN
        if ((bidx5 < 5'd15) || (&valid_len && 1'b0)) begin
`else
        if ((bidx5 < {1'b0, valid_len}) && (bidx5 < 5'd15)) begin
`endif
          logic [7:0] cur_b;
          cur_b = raw128[{bidx5[3:0], 3'b000} +: 8];
          if (k == 0) begin
            first_sign_msb = cur_b[6];
          end
          if (use_msb) begin
            acc = (acc << 7) | {57'd0, cur_b[6:0]};
          end else begin
            if (k < 9) begin
              acc = acc | ({57'd0, cur_b[6:0]} << (k * 7));
            end else begin
              acc[63] = cur_b[0];
            end
          end
          last_sign_lsb = cur_b[6];
          cnt           = 4'(k + 1);
          if (!cur_b[7]) begin
            done = 1'b1;
          end
        end else begin
          overrun_err = 1'b1;
          done        = 1'b1;
        end
      end
    end

    // #973: if all 10 bytes had continuation bit == 1, flag overrun_err!
    if (!done) begin
      overrun_err = 1'b1;
    end

    if (is_signed && !overrun_err && (cnt != 4'd0) && (cnt < 4'd10)) begin
      logic [6:0] total_bits;
      logic       neg;
      total_bits = {3'b000, cnt} * 7'd7;
      neg        = use_msb ? first_sign_msb : last_sign_lsb;
      if (neg && (total_bits < 7'd64)) begin
        acc = acc | (~((64'd1 << total_bits[5:0]) - 64'd1));
      end
    end

    val_out    = acc;
    bytes_used = cnt;
  endtask

  // #971 & P1-PK-6: 100% pack-driven byte-lane replication masks from fmt.aux_param12[11:4]
  // with optional 3-segment control+payload extraction when fmt.imm_seg2.len != 0.
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [63:0] eval_mod_imm_rot(
      input logic [63:0]    win64,
      input v32_fmt_entry_t fmt
  );
    logic [14:0] seg0_raw, seg1_raw, seg2_raw, seg0_sh;
    logic [3:0]  ctrl4;
    logic [7:0]  imm8;
    logic [3:0]  lane_mask;
    logic [31:0] res32;

    seg0_raw = extract_seg_bits(win64, fmt.imm_seg0, 1'b0);
    seg1_raw = extract_seg_bits(win64, fmt.imm_seg1, 1'b0);
    seg2_raw = extract_seg_bits(win64, fmt.imm_seg2, 1'b0);
    seg0_sh  = seg0_raw << fmt.imm_seg1.len;
    if (fmt.imm_seg2.len != 4'd0) begin
      ctrl4 = seg0_sh[3:0] | seg1_raw[3:0];
      imm8  = seg2_raw[7:0];
    end else begin
      ctrl4 = seg0_raw[3:0];
      imm8  = seg1_raw[7:0];
    end
    res32    = 32'd0;

    if (fmt.aux_param12[0] == 1'b0) begin
      if (ctrl4[3:2] == 2'b00) begin
        case (ctrl4[1:0])
          2'd0:    lane_mask = 4'b0001;
          2'd1:    lane_mask = fmt.aux_param12[7:4];
          2'd2:    lane_mask = fmt.aux_param12[11:8];
          default: lane_mask = 4'b1111;
        endcase
        for (int unsigned b = 0; b < 4; b = b + 1) begin
          res32[b*8 +: 8] = lane_mask[b] ? imm8 : 8'd0;
        end
      end else begin
        logic [4:0]  rot;
        logic [31:0] base32;
        rot    = {ctrl4, imm8[7]};
        base32 = {24'd0, 1'b1, imm8[6:0]};
        res32  = (base32 >> rot) | (base32 << (6'd32 - {1'b0, rot}));
      end
    end else begin
      logic [4:0]  rot2;
      logic [31:0] base32;
      rot2   = {ctrl4, 1'b0};
      base32 = {24'd0, imm8};
      res32  = (rot2 == 5'd0) ? base32 : ((base32 >> rot2) | (base32 << (6'd32 - {1'b0, rot2})));
    end
    return {32'd0, res32};
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic logic [63:0] compute_pc_bias(
      input logic [63:0]  guest_pc,
      input logic [3:0]   insn_len,
      input v32_pc_bias_e bias_mode
  );
    logic [4:0] eff_len5;
    eff_len5 = (insn_len == 4'd0) ? 5'd16 : {1'b0, insn_len};
    case (bias_mode)
      V32_PC_BIAS_NONE:          return 64'd0;
      V32_PC_BIAS_PLUS_LEN:      return guest_pc + {59'd0, eff_len5};
      V32_PC_BIAS_PLUS_2:        return guest_pc + 64'd2;
      V32_PC_BIAS_PLUS_4:        return guest_pc + 64'd4;
      V32_PC_BIAS_ALIGN4_PLUS4:  return {guest_pc[63:2], 2'b00} + 64'd4;
      V32_PC_BIAS_ALIGN_4K_PAGE: return {guest_pc[63:12], 12'd0};
      default:                   return 64'd0;
    endcase
  endfunction

  // ==========================================================================
  // 3. Stage D1 (Tier-0 LUT + Tier-1 CAM) -> D2 Strict Program-Order Sequencer
  // ==========================================================================
  logic                               d2_v_q;
  logic [LANES-1:0]                   d2_lane_v_q;
  logic [LANES-1:0]                   d2_lane_done_q;
  logic [LANES-1:0][63:0]             d2_pc_q;
  logic [LANES-1:0][3:0]              d2_len_q;
  logic [LANES-1:0][2:0]              d2_pfx_len_q;
  logic [LANES-1:0][127:0]            d2_raw_bytes_q;
  logic [LANES-1:0][127:0]            d2_post_bytes_q;
  logic [LANES-1:0][1:0]              d2_map_id_q;
  logic [LANES-1:0][7:0]              d2_pfx_flags_q;
  logic [LANES-1:0][7:0]              d2_op_key_q;
  logic [LANES-1:0]                   d2_pred_en_q;
  logic [LANES-1:0][3:0]              d2_pred_cond_q;
  logic [LANES-1:0]                   d2_pred_pol_q;
  logic [LANES-1:0]                   d2_bd_slot_q;
  logic [LANES-1:0]                   d2_br_tgt_q;
  logic [LANES-1:0]                   d2_fetch_fault_q;
  logic [LANES-1:0][TPL_ADDR_W-1:0]   d2_tpl_base_q;
  logic [LANES-1:0][3:0]              d2_fmt_id_q;
  logic [LANES-1:0][2:0]              d2_uop_cnt_m1_q;
  logic [LANES-1:0]                   d2_is_bailout_q;
  logic [LANES-1:0]                   d2_unmapped_q;
  logic [LANES-1:0]                   d2_tpl_oob_q;
  logic [LANES-1:0][2:0]              d2_seq_idx_q;

  // Stage D1 combinational lookup
  logic [LANES-1:0][TPL_ADDR_W-1:0] d1_tpl_base_c;
  logic [LANES-1:0][3:0]            d1_fmt_id_c;
  logic [LANES-1:0][2:0]            d1_uop_cnt_m1_c;
  logic [LANES-1:0]                 d1_is_bailout_c;
  logic [LANES-1:0]                 d1_unmapped_c;
  logic [LANES-1:0]                 d1_tpl_oob_c;

  for (genvar l = 0; l < int'(LANES); l = l + 1) begin : g_d1_lookup
    always_comb begin : comb_d1_lane
      logic [MAP_IDX_W-1:0] m_idx;
      v32_tier0_entry_t     t0;
      logic                 t0_written;
      logic [7:0]           cam_hi_b;
      logic [39:0]          cam_key;
      logic                 cam_hit;
      logic [10:0]          cam_tpl;
      logic [2:0]           cam_mode;
      logic [3:0]           cam_fmt;
      logic [2:0]           eff_mode;
      logic [10:0]          eff_tpl;
      logic [2:0]           eff_cnt_m1;
      logic [11:0]          end_tpl12;

      m_idx      = (int'(in_map_id_i[l]) < int'(LUT_MAPS)) ? in_map_id_i[l][MAP_IDX_W-1:0] : '0;
      t0         = v32_tier0_entry_t'(tier0_lut_q[m_idx][in_op_key_i[l]]);
      // #973: out-of-range in_map_id_i fails closed instead of aliasing Map 0!
      t0_written = (int'(in_map_id_i[l]) < int'(LUT_MAPS)) && tier0_written_q[m_idx][in_op_key_i[l]];

      // Generic upper-byte CAM guard: under pack-configured `cam_hi_byte4_en_i`, place byte[4] into key[31:24]
      // AND fold generic upper-byte non-zero summaries `{(bytes[7:5]!=0), (bytes[3]!=0)}` into
      // key[37:36] so Tier-1 CAM can fail-closed on malformed upper 16b/32b sub-fields (R01 == 0!).
      cam_hi_b = cam_hi_byte4_en_i ? in_post_pfx_bytes_i[l][39:32] : in_post_pfx_bytes_i[l][31:24];
      cam_key  = {in_map_id_i[l],
                  cam_hi_byte4_en_i ? (|in_post_pfx_bytes_i[l][63:40]) : in_pfx_flags_i[l][5],
                  cam_hi_byte4_en_i ? (|in_post_pfx_bytes_i[l][31:24]) : in_pfx_flags_i[l][4],
                  in_pfx_flags_i[l][3:0],
                  cam_hi_b,
                  in_post_pfx_bytes_i[l][23:0]};
      cam_hit  = 1'b0;
      cam_tpl  = 11'd0;
      cam_mode = 3'd0;
      cam_fmt  = 4'd0;

      // P0-FE-2: require BOTH cam_lo_written_q AND cam_hi_written_q!
      for (int unsigned c = 0; c < CAM_ENTRIES; c = c + 1) begin
        if (!cam_hit && cam_valid_q[c] && cam_lo_written_q[c] && cam_hi_written_q[c] &&
            (((cam_key ^ cam_match_q[c]) & cam_mask_q[c]) == 40'd0)) begin
          cam_hit  = 1'b1;
          cam_tpl  = cam_tpl_addr_q[c];
          cam_mode = cam_uop_mode_q[c];
          cam_fmt  = cam_fmt_id_q[c];
        end
      end

      d1_tpl_base_c[l]   = '0;
      d1_fmt_id_c[l]     = 4'd0;
      d1_uop_cnt_m1_c[l] = 3'd0;
      d1_is_bailout_c[l] = 1'b0;
      d1_unmapped_c[l]   = 1'b0;
      d1_tpl_oob_c[l]    = 1'b0;
      eff_tpl            = 11'd0;
      eff_mode           = 3'd0;
      eff_cnt_m1         = 3'd0;
      end_tpl12          = 12'd0;

      if (!pack_ready_i) begin
        d1_unmapped_c[l] = 1'b1;
      end else if (t0_written && t0.valid && !t0.use_tier1_cam) begin
        eff_tpl          = {map_tpl_page_base_i[in_map_id_i[l]], t0.tpl_base_lo};
        eff_mode         = t0.uop_cnt_or_mode;
        eff_cnt_m1       = (eff_mode == 3'd6) ? 3'd7 : eff_mode;
        end_tpl12        = {1'b0, eff_tpl} + {9'd0, eff_cnt_m1};
        d1_fmt_id_c[l]   = t0.fmt_id;
        if (eff_mode == V32_UOP_MODE_BAILOUT) begin
          d1_is_bailout_c[l] = 1'b1;
          d1_tpl_base_c[l]   = eff_tpl[TPL_ADDR_W-1:0];
        end else if (end_tpl12 >= 12'(TPL_DEPTH)) begin
          // P0-FE-2: reject out-of-range TPL_ADDR (no wrap modulo TPL_DEPTH!)
          d1_tpl_oob_c[l]    = 1'b1;
        end else begin
          d1_tpl_base_c[l]   = eff_tpl[TPL_ADDR_W-1:0];
          d1_uop_cnt_m1_c[l] = eff_cnt_m1;
        end
      end else if (cam_hit) begin
        eff_tpl          = cam_tpl;
        eff_mode         = cam_mode;
        eff_cnt_m1       = (eff_mode == 3'd6) ? 3'd7 : eff_mode;
        end_tpl12        = {1'b0, eff_tpl} + {9'd0, eff_cnt_m1};
        d1_fmt_id_c[l]   = cam_fmt;
        if (eff_mode == V32_UOP_MODE_BAILOUT) begin
          d1_is_bailout_c[l] = 1'b1;
          d1_tpl_base_c[l]   = eff_tpl[TPL_ADDR_W-1:0];
        end else if (end_tpl12 >= 12'(TPL_DEPTH)) begin
          d1_tpl_oob_c[l]    = 1'b1;
        end else begin
          d1_tpl_base_c[l]   = eff_tpl[TPL_ADDR_W-1:0];
          d1_uop_cnt_m1_c[l] = eff_cnt_m1;
        end
      end else begin
        d1_unmapped_c[l] = 1'b1;
      end
    end
  end

  // ==========================================================================
  // 4. Stage D2: Per-Lane Decode + P0-FE-1 Strict Program-Order Windowing
  // ==========================================================================
  logic [LANES-1:0][111:0] d2_uop_c;
  logic [LANES-1:0][63:0]  d2_imm64_c;
  logic [LANES-1:0][31:0]  d2_aux_imm_c;
  logic [LANES-1:0][3:0]   d2_vlen_c;
  logic [LANES-1:0]        d2_voob_c;
  logic [LANES-1:0][2:0]   d2_tpop_c;
  logic [LANES-1:0][1:0]   d2_tpush_c;
  logic [LANES-1:0]        d2_mfirst_c;
  logic [LANES-1:0]        d2_mlast_c;
  logic [LANES-1:0]        d2_pc_wr_c;
  logic [LANES-1:0]        d2_pc_rd_c;
  logic [LANES-1:0]        d2_back_br_c;
  logic [LANES-1:0]        d2_bail_c;
  logic [LANES-1:0][6:0]   d2_bcls_c;
  logic [LANES-1:0]        d2_trap_c;
  logic [LANES-1:0][7:0]   d2_fc_c;

  for (genvar l = 0; l < int'(LANES); l = l + 1) begin : g_d2_eval
    always_comb begin : comb_d2_lane
      logic [TPL_ADDR_W-1:0] taddr;
      v32_tpl_word_t         tpl;
      logic                  tpl_is_written;
      logic                  fmt_is_written;
      v32_fmt_entry_t        fmt;
      logic [3:0]            post_valid_len;
      logic [4:0]            eff_len5;
      logic [4:0]            post_valid_len5;
      logic [4:0]            g_rd, g_rs1, g_rs2;
      logic [5:0]            h_rd, h_rs1, h_rs2;
      logic                  pc_rd_w, pc_rs1_r, pc_rs2_r;
      logic                  sp_rd, sp_rs1, sp_rs2;
      logic                  ax_rd, ax_rs1, ax_rs2;
      logic [63:0]           raw_imm64;
      logic [63:0]           sec_imm64;
      logic [31:0]           aux_imm32;
      logic [3:0]            vlen4;
      logic                  voob;
      logic [63:0]           pc_bias;
      logic [63:0]           eff_imm64;
      logic [5:0]            u_rd, u_rs1, u_rs2;
      logic [111:0]          uop;
      logic                  lane_trap;
      logic [7:0]            lane_fc;
      logic                  lane_bail;
      logic [6:0]            lane_bcls;
      logic                  any_x0_fault;
      logic                  fp64_illegal;
      logic                  tpl_needs_f_imm;

      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_sp_flags;
      /* verilator lint_on UNUSEDSIGNAL */

      taddr          = d2_tpl_base_q[l] + TPL_ADDR_W'(d2_seq_idx_q[l]);
      tpl            = v32_tpl_word_t'(tpl_sram_q[taddr]);
      tpl_is_written = tpl_local_written_q[taddr] && tpl_written_bitmap_i[taddr];
      fmt_is_written = fmt_lo_written_q[d2_fmt_id_q[l][FMT_IDX_W-1:0]] &&
                       fmt_hi_written_q[d2_fmt_id_q[l][FMT_IDX_W-1:0]];
      fmt            = v32_fmt_entry_t'(fmt_tbl_q[d2_fmt_id_q[l][FMT_IDX_W-1:0]]);

      // P0-FE-3: exact remaining valid bytes after stripped prefixes
      // Keep 4-bit `post_valid_len` for VARINT_1/2 (strict <=15B, Formal Suite 3 exact);
      // decode `d2_len_q == 4'd0` as 16B wide slot into `post_valid_len5` for byte slices.
      post_valid_len  = (d2_len_q[l] > {1'b0, d2_pfx_len_q[l]}) ?
                        (d2_len_q[l] - {1'b0, d2_pfx_len_q[l]}) : 4'd0;
      eff_len5        = (d2_len_q[l] == 4'd0) ? 5'd16 : {1'b0, d2_len_q[l]};
      post_valid_len5 = (eff_len5 > {2'b00, d2_pfx_len_q[l]}) ?
                        (eff_len5 - {2'b00, d2_pfx_len_q[l]}) : 5'd0;

      g_rd  = extract_guest_reg5(d2_post_bytes_q[l][31:0], fmt.rd_desc,  fmt.rd_ext_sel,  d2_pfx_flags_q[l]);
      g_rs1 = extract_guest_reg5(d2_post_bytes_q[l][31:0], fmt.rs1_desc, fmt.rs1_ext_sel, d2_pfx_flags_q[l]);
      g_rs2 = extract_guest_reg5(d2_post_bytes_q[l][31:0], fmt.rs2_desc, fmt.rs2_ext_sel, d2_pfx_flags_q[l]);

      lookup_regmap(tpl.reg_ctx_sel, g_rd,  h_rd,  pc_rd_w,  sp_rd,  ax_rd);
      lookup_regmap(tpl.reg_ctx_sel, g_rs1, h_rs1, pc_rs1_r, sp_rs1, ax_rs1);
      lookup_regmap(tpl.reg_ctx_sel, g_rs2, h_rs2, pc_rs2_r, sp_rs2, ax_rs2);
      unused_sp_flags = sp_rd ^ sp_rs1 ^ sp_rs2;

      raw_imm64 = 64'd0;
      sec_imm64 = 64'd0;
      aux_imm32 = 32'd0;
      vlen4     = 4'd0;
      voob      = 1'b0;

      unique case (fmt.operand_stream_mode)
        V32_OP_STREAM_BITFIELD_SEGS: begin
          raw_imm64 = eval_bitfield_segs(d2_post_bytes_q[l][63:0], fmt);
        end

        V32_OP_STREAM_AUX_2STG, V32_OP_STREAM_LE_BYTES: begin
          logic [3:0]  boff;
          logic [2:0]  bcnt;
          logic        sg;
          logic [31:0] w32;
          boff = fmt.aux_param12[3:0];
          bcnt = fmt.aux_param12[6:4];
          sg   = fmt.aux_param12[7];
          w32  = 32'd0;
          if ((bcnt > 3'd4) || (({1'b0, boff} + {2'b00, bcnt}) > post_valid_len5)) begin
            voob = 1'b1;
          end
          for (int unsigned b = 0; b < 4; b = b + 1) begin
            if ((b < int'(bcnt)) && ((int'(boff) + b) < int'(post_valid_len5)) && ((int'(boff) + b) < 16)) begin
              w32[b*8 +: 8] = d2_post_bytes_q[l][(int'(boff) + b)*8 +: 8];
            end
          end
          case (bcnt)
            3'd1:    raw_imm64 = sg ? {{56{w32[7]}},  w32[7:0]}  : {56'd0, w32[7:0]};
            3'd2:    raw_imm64 = sg ? {{48{w32[15]}}, w32[15:0]} : {48'd0, w32[15:0]};
            3'd3:    raw_imm64 = sg ? {{40{w32[23]}}, w32[23:0]} : {40'd0, w32[23:0]};
            default: raw_imm64 = sg ? {{32{w32[31]}}, w32[31:0]} : {32'd0, w32[31:0]};
          endcase
          raw_imm64 = raw_imm64 << fmt.scale_lshift;
        end

        V32_OP_STREAM_VARINT_1: begin
          decode_varint_bounded(
              d2_post_bytes_q[l],
              fmt.aux_param12[5:2],
              post_valid_len,
              fmt.aux_param12[0],
              fmt.aux_param12[1],
              raw_imm64, vlen4, voob
          );
          raw_imm64 = raw_imm64 << fmt.scale_lshift;
        end

        V32_OP_STREAM_VARINT_2: begin
          /* verilator lint_off UNUSEDSIGNAL */
          logic [63:0] v0_val;
          /* verilator lint_on UNUSEDSIGNAL */
          logic [63:0] v1_val;
          logic [3:0]  v0_len, v1_len;
          logic        v0_oob, v1_oob;
          logic [4:0]  off2_5;
          logic [4:0]  vtot5;
          decode_varint_bounded(
              d2_post_bytes_q[l],
              fmt.aux_param12[5:2],
              post_valid_len,
              fmt.aux_param12[0],
              1'b0,
              v0_val, v0_len, v0_oob
          );
          off2_5 = {1'b0, fmt.aux_param12[5:2]} + {1'b0, v0_len};
          if (v0_oob || (off2_5 >= {1'b0, post_valid_len}) || (off2_5 >= 5'd15)) begin
            v1_val = 64'd0;
            v1_len = 4'd0;
            v1_oob = 1'b1;
          end else begin
            decode_varint_bounded(
                d2_post_bytes_q[l],
                off2_5[3:0],
                post_valid_len,
                fmt.aux_param12[0],
                fmt.aux_param12[1],
                v1_val, v1_len, v1_oob
            );
          end
          aux_imm32 = v0_val[31:0];
          raw_imm64 = v1_val << fmt.scale_lshift;
          vtot5     = {1'b0, v0_len} + {1'b0, v1_len};
          vlen4     = (vtot5 >= 5'd15) ? 4'd15 : vtot5[3:0];
          voob      = v0_oob || v1_oob;
        end

        V32_OP_STREAM_MOD_IMM_ROT: begin
          raw_imm64 = eval_mod_imm_rot(d2_post_bytes_q[l][63:0], fmt);
        end

        V32_OP_STREAM_OP_MINUS_BASE: begin
          logic [7:0] diff8;
          diff8     = d2_op_key_q[l] - fmt.aux_param12[7:0];
          raw_imm64 = {56'd0, diff8} << fmt.scale_lshift;
        end

        V32_OP_STREAM_BE_BYTES: begin
          logic [3:0]  boff;
          logic [2:0]  bcnt;
          logic        sg;
          logic [31:0] w32;
          boff = fmt.aux_param12[3:0];
          bcnt = fmt.aux_param12[6:4];
          sg   = fmt.aux_param12[7];
          w32  = 32'd0;
          if ((bcnt > 3'd4) || (({1'b0, boff} + {2'b00, bcnt}) > post_valid_len5)) begin
            voob = 1'b1;
          end
          for (int unsigned b = 0; b < 4; b = b + 1) begin
            if ((b < int'(bcnt)) && ((int'(boff) + b) < int'(post_valid_len5)) && ((int'(boff) + b) < 16)) begin
              w32 = (w32 << 8) | {24'd0, d2_post_bytes_q[l][(int'(boff) + b)*8 +: 8]};
            end
          end
          case (bcnt)
            3'd1:    raw_imm64 = sg ? {{56{w32[7]}},  w32[7:0]}  : {56'd0, w32[7:0]};
            3'd2:    raw_imm64 = sg ? {{48{w32[15]}}, w32[15:0]} : {48'd0, w32[15:0]};
            3'd3:    raw_imm64 = sg ? {{40{w32[23]}}, w32[23:0]} : {40'd0, w32[23:0]};
            default: raw_imm64 = sg ? {{32{w32[31]}}, w32[31:0]} : {32'd0, w32[31:0]};
          endcase
          raw_imm64 = raw_imm64 << fmt.scale_lshift;
        end

        V32_OP_STREAM_DUAL_LE: begin
          /* verilator lint_off UNUSEDSIGNAL */
          logic [10:0] seg0_bits;
          /* verilator lint_on UNUSEDSIGNAL */
          logic [3:0]  boff0, boff1;
          logic [2:0]  bcnt0, bcnt1;
          logic        sg0, sg1;
          logic [31:0] w0, w1;
          seg0_bits = 11'(fmt.imm_seg0);
          boff0     = fmt.aux_param12[3:0];
          bcnt0     = fmt.aux_param12[6:4];
          sg0       = fmt.aux_param12[7];
          boff1     = seg0_bits[3:0];
          bcnt1     = seg0_bits[6:4];
          sg1       = seg0_bits[7];
          w0        = 32'd0;
          w1        = 32'd0;
          if ((bcnt0 == 3'd0) || (bcnt0 > 3'd4) ||
              (({1'b0, boff0} + {2'b00, bcnt0}) > post_valid_len5) ||
              (bcnt1 == 3'd0) || (bcnt1 > 3'd4) ||
              (({1'b0, boff1} + {2'b00, bcnt1}) > post_valid_len5)) begin
            voob = 1'b1;
          end
          for (int unsigned b = 0; b < 4; b = b + 1) begin
            if ((b < int'(bcnt0)) && ((int'(boff0) + b) < int'(post_valid_len5)) && ((int'(boff0) + b) < 16)) begin
              w0[b*8 +: 8] = d2_post_bytes_q[l][(int'(boff0) + b)*8 +: 8];
            end
            if ((b < int'(bcnt1)) && ((int'(boff1) + b) < int'(post_valid_len5)) && ((int'(boff1) + b) < 16)) begin
              w1[b*8 +: 8] = d2_post_bytes_q[l][(int'(boff1) + b)*8 +: 8];
            end
          end
          case (bcnt0)
            3'd1:    raw_imm64 = sg0 ? {{56{w0[7]}},  w0[7:0]}  : {56'd0, w0[7:0]};
            3'd2:    raw_imm64 = sg0 ? {{48{w0[15]}}, w0[15:0]} : {48'd0, w0[15:0]};
            3'd3:    raw_imm64 = sg0 ? {{40{w0[23]}}, w0[23:0]} : {40'd0, w0[23:0]};
            default: raw_imm64 = sg0 ? {{32{w0[31]}}, w0[31:0]} : {32'd0, w0[31:0]};
          endcase
          raw_imm64 = raw_imm64 << fmt.scale_lshift;
          case (bcnt1)
            3'd1:    sec_imm64 = sg1 ? {{56{w1[7]}},  w1[7:0]}  : {56'd0, w1[7:0]};
            3'd2:    sec_imm64 = sg1 ? {{48{w1[15]}}, w1[15:0]} : {48'd0, w1[15:0]};
            3'd3:    sec_imm64 = sg1 ? {{40{w1[23]}}, w1[23:0]} : {40'd0, w1[23:0]};
            default: sec_imm64 = sg1 ? {{32{w1[31]}}, w1[31:0]} : {32'd0, w1[31:0]};
          endcase
          aux_imm32 = sec_imm64[31:0];
        end

        default: begin
          raw_imm64 = 64'd0;
        end
      endcase

      pc_bias = compute_pc_bias(d2_pc_q[l], d2_len_q[l], fmt.pc_bias_mode);

      case (tpl.rd_src)
        3'd0:    u_rd = 6'd0;
        3'd1:    u_rd = h_rd;
        3'd2:    u_rd = h_rs1;
        3'd3:    u_rd = tpl.fix_a;
        3'd4:    u_rd = V32_TOS_TOK_PUSH0;
        3'd5:    u_rd = tpl.fix_b;
        3'd6:    u_rd = h_rs2;
        default: u_rd = V32_TOS_TOK_TOP0;
      endcase

      case (tpl.rs1_src)
        3'd0:    u_rs1 = 6'd0;
        3'd1:    u_rs1 = h_rs1;
        3'd2:    u_rs1 = h_rd;
        3'd3:    u_rs1 = tpl.fix_a;
        3'd4:    u_rs1 = V32_TOS_TOK_TOP0;
        3'd5:    u_rs1 = tpl.fix_b;
        3'd6:    u_rs1 = h_rs2;
        default: u_rs1 = tpl.reg_ctx_sel ? guest_fp_reg_i : guest_sp_reg_i;
      endcase

      case (tpl.rs2_src)
        3'd0:    u_rs2 = 6'd0;
        3'd1:    u_rs2 = h_rs2;
        3'd2:    u_rs2 = h_rd;
        3'd3:    u_rs2 = tpl.fix_a;
        3'd4:    u_rs2 = V32_TOS_TOK_TOP1;
        3'd5:    u_rs2 = tpl.fix_b;
        3'd6:    u_rs2 = h_rs1;
        default: u_rs2 = V32_TOS_TOK_TOP0;
      endcase

      any_x0_fault = ((tpl.rd_src == 3'd1) && ax_rd) ||
                     ((tpl.rd_src == 3'd2) && ax_rs1) ||
                     ((tpl.rd_src == 3'd6) && ax_rs2) ||
                     ((tpl.rs1_src == 3'd1) && ax_rs1) ||
                     ((tpl.rs1_src == 3'd2) && ax_rd) ||
                     ((tpl.rs1_src == 3'd6) && ax_rs2) ||
                     ((tpl.rs2_src == 3'd1) && ax_rs2) ||
                     ((tpl.rs2_src == 3'd2) && ax_rd) ||
                     ((tpl.rs2_src == 3'd6) && ax_rs1);

      // P0-A2 defense-in-depth: Nano profile strictly rejects raw FP64 templates!
      fp64_illegal = PROFILE_NANO && v32_tpl_uses_fp64(tpl);

      case (tpl.imm_sel)
        3'd0:    eff_imm64 = 64'd0;
        3'd1:    eff_imm64 = raw_imm64;
        3'd2:    eff_imm64 = {{56{tpl.fix_imm8[7]}}, tpl.fix_imm8};
        3'd3:    eff_imm64 = {56'd0, tpl.fix_imm8};
        3'd4:    eff_imm64 = pc_bias + raw_imm64;
        3'd5:    eff_imm64 = (tpl.fix_imm8 != 8'd0) ? (pc_bias + {{56{tpl.fix_imm8[7]}}, tpl.fix_imm8}) : (raw_imm64 << 12);
        3'd6:    eff_imm64 = (fmt.operand_stream_mode == V32_OP_STREAM_DUAL_LE) ? sec_imm64 : (raw_imm64 << 1);
        default: eff_imm64 = raw_imm64 << 2;
      endcase

      lane_trap = 1'b0;
      lane_fc   = V32_FAULT_NONE;
      lane_bail = 1'b0;
      lane_bcls = V32_BAIL_UNMAPPED;

      // P0-FE-8: Only trap on varint/aux operand OOB when template actually consumes F_IMM!
      tpl_needs_f_imm = (tpl.imm_sel == 3'd1) || (tpl.imm_sel >= 3'd4);

      if (d2_fetch_fault_q[l]) begin
        lane_trap = 1'b1;
        lane_fc   = V32_FAULT_PRIV_DENIED;
      end else if (d2_tpl_oob_q[l]) begin
        lane_trap = 1'b1;
        lane_fc   = V32_FAULT_UNWRITTEN_ENTRY;
      end else if (d2_is_bailout_q[l]) begin
        lane_bail = 1'b1;
        lane_bcls = d2_tpl_base_q[l][6:0];
      end else if (!pack_ready_i || d2_unmapped_q[l] || !tpl_is_written || !fmt_is_written) begin
        if (dyn_bailout_en_i && pack_ready_i) begin
          lane_bail = 1'b1;
          lane_bcls = V32_BAIL_UNMAPPED;
        end else begin
          lane_trap = 1'b1;
          lane_fc   = !pack_ready_i ? V32_FAULT_PACK_INACTIVE : V32_FAULT_UNWRITTEN_ENTRY;
        end
      end else if (fp64_illegal) begin
        lane_trap = 1'b1;
        lane_fc   = V32_FAULT_CAPS_MISMATCH;
      end else if (any_x0_fault) begin
        lane_trap = 1'b1;
        lane_fc   = V32_FAULT_REGMAP_X0_ALIAS;
      end else if (voob && tpl_needs_f_imm) begin
        lane_trap = 1'b1;
        lane_fc   = V32_FAULT_UNKNOWN_OP;
      end else if (tpl.is_dyn_uop && (tpl.uop_op == V32_DYN_BAILOUT_HELPER)) begin
        lane_bail = 1'b1;
        lane_bcls = tpl.fix_imm8[6:0];
      end

      uop = 112'd0;
      if (!lane_trap && !lane_bail) begin
        uop[2:0]     = tpl.uop_cls;
        uop[8:3]     = tpl.uop_op;
        uop[14:9]    = u_rd;
        uop[20:15]   = u_rs1;
        uop[26:21]   = u_rs2;
        uop[32:27]   = 6'd0;
        uop[33]      = tpl.use_imm;
        uop[35:34]   = tpl.dom;
        uop[37:36]   = tpl.flag_or_tcfg;
        uop[38]      = tpl.is_fp64_req;
        uop[39]      = tpl.wr_aux6;
        uop[40]      = tpl.rd_aux6;
        uop[41]      = tpl.is_amo;
        uop[42]      = tpl.is_linmem;
        uop[43]      = tpl.ztso;
        uop[45:44]   = tpl.msz_or_subop[1:0];
        uop[46]      = tpl.is_dyn_uop;
        uop[47]      = tpl.wr_rd;
        uop[51:48]   = d2_pred_cond_q[l];
        uop[52]      = d2_pred_en_q[l];
        uop[53]      = d2_pred_pol_q[l];
        uop[57:54]   = d2_len_q[l];
        uop[61:58]   = tpl.msz_or_subop;
        uop[63:62]   = {d2_bd_slot_q[l], 1'b0};
        uop[95:64]   = eff_imm64[31:0];
        uop[96]      = eff_imm64[32];
        uop[103:97]  = tpl.fix_imm8[6:0];
        uop[107:104] = {1'b0, d2_seq_idx_q[l]};
        uop[111:108] = 4'd0;
      end else begin
        uop[2:0]     = V32_CLS_SYSTEM;
        uop[8:3]     = lane_bail ? V32_DYN_BAILOUT_HELPER : 6'd0;
        uop[46]      = lane_bail;
        uop[57:54]   = d2_len_q[l];
        uop[63:62]   = {d2_bd_slot_q[l], 1'b0};
        uop[95:64]   = d2_raw_bytes_q[l][31:0];
        uop[103:97]  = lane_bcls;
        uop[107:104] = {1'b0, d2_seq_idx_q[l]};
      end

      d2_uop_c[l]     = uop;
      d2_imm64_c[l]   = eff_imm64;
      d2_aux_imm_c[l] = aux_imm32;
      d2_vlen_c[l]    = vlen4;
      d2_voob_c[l]    = voob;
      // P0-FE-2 & P0-TOP-6(b): zero ToS deltas on trapping/bailing lanes; otherwise emit
      // each micro-op's own `tpl.tos_pop_cnt`/`tos_push_cnt` so multi-uop dynamic ops can
      // auto-fill non-destructively (`pop=N, push=N`) on guards and commit atomically on last uop!
      d2_tpop_c[l]    = (!lane_trap && !lane_bail) ? tpl.tos_pop_cnt  : 3'd0;
      d2_tpush_c[l]   = (!lane_trap && !lane_bail) ? tpl.tos_push_cnt : 2'd0;
      d2_mfirst_c[l]  = (d2_seq_idx_q[l] == 3'd0);
      d2_mlast_c[l]   = lane_trap || lane_bail || (d2_seq_idx_q[l] == d2_uop_cnt_m1_q[l]);
      d2_pc_wr_c[l]   = !lane_trap && !lane_bail && tpl.wr_rd && (tpl.rd_src == 3'd1) && pc_rd_w;
      d2_pc_rd_c[l]   = !lane_trap && !lane_bail && (((tpl.rs1_src == 3'd1) && pc_rs1_r) || ((tpl.rs2_src == 3'd1) && pc_rs2_r));
      // P0-TOP-7: Detect backward or self-loop branch for 1-cycle Safepoint Poll
      d2_back_br_c[l] = !lane_trap && !lane_bail && (tpl.uop_cls == V32_CLS_BRANCH) &&
                        ((tpl.imm_sel == 3'd4) ? (eff_imm64 <= d2_pc_q[l]) : raw_imm64[63]);
      d2_bail_c[l]    = lane_bail;
      d2_bcls_c[l]    = lane_bcls;
      d2_trap_c[l]    = lane_trap;
      d2_fc_c[l]      = lane_fc;
    end
  end

  // P0-FE-1: Strict Program-Order Multi-Lane Emission Mask!
  // Emits contiguous prefix of unfinished lanes starting from the lowest unfinished
  // lane, stopping at (and including) the FIRST lane whose `d2_mlast_c == 0` OR
  // `d2_trap_c == 1` OR `d2_bail_c == 1` so younger lanes NEVER overtake an older
  // multi-uop/trapping instruction!
  logic [LANES-1:0] d2_emit_mask_c;
  logic [LANES-1:0] d2_fin_mask_c;
  logic [LANES-1:0] d2_eff_emit_c;
  logic [LANES-1:0] d2_eff_fin_c;
  logic             d2_bundle_done_c;

  always_comb begin : comb_prog_order_window
    logic stop_younger;
    d2_emit_mask_c = '0;
    d2_fin_mask_c  = '0;
    stop_younger   = 1'b0;

    for (int unsigned l = 0; l < LANES; l = l + 1) begin
      if (d2_v_q && !flush_i && d2_lane_v_q[l] && !d2_lane_done_q[l] && !stop_younger) begin
        d2_emit_mask_c[l] = 1'b1;
        if (d2_mlast_c[l]) begin
          d2_fin_mask_c[l] = 1'b1;
          if (d2_trap_c[l] || d2_bail_c[l]) begin
            // Hold younger lanes behind trap/bailout boundary
            stop_younger = 1'b1;
          end
        end else begin
          // Older multi-uop lane still has remaining uops -> hold ALL younger lanes!
          stop_younger = 1'b1;
        end
      end
    end
  end

  // P0-TOP-4: Qualify completion with per-lane `out_accept_mask_i` in separate continuous assigns
  // (keeps `d2_emit_mask_c` 100% independent of downstream `out_accept_mask_i` — 0 UNOPTFLAT!)
  assign d2_eff_emit_c    = d2_emit_mask_c & out_accept_mask_i;
  assign d2_eff_fin_c     = d2_fin_mask_c  & out_accept_mask_i;
  assign d2_bundle_done_c = d2_v_q && (((d2_lane_done_q | d2_eff_fin_c) & d2_lane_v_q) == d2_lane_v_q);

  assign in_ready_o = !d2_v_q || (out_ready_i && d2_bundle_done_c);
  assign busy_o     = d2_v_q;

  // Pipeline Register D1 -> D2 & Strict Program-Order Advance
  always_ff @(posedge clk_i) begin : ff_d1_to_d2
    if (!rst_n_i || flush_i) begin
      d2_v_q           <= 1'b0;
      d2_lane_v_q      <= '0;
      d2_lane_done_q   <= '0;
      d2_pc_q          <= '0;
      d2_len_q         <= '0;
      d2_pfx_len_q     <= '0;
      d2_raw_bytes_q   <= '0;
      d2_post_bytes_q  <= '0;
      d2_map_id_q      <= '0;
      d2_pfx_flags_q   <= '0;
      d2_op_key_q      <= '0;
      d2_pred_en_q     <= '0;
      d2_pred_cond_q   <= '0;
      d2_pred_pol_q    <= '0;
      d2_bd_slot_q     <= '0;
      d2_br_tgt_q      <= '0;
      d2_fetch_fault_q <= '0;
      d2_tpl_base_q    <= '0;
      d2_fmt_id_q      <= '0;
      d2_uop_cnt_m1_q  <= '0;
      d2_is_bailout_q  <= '0;
      d2_unmapped_q    <= '0;
      d2_tpl_oob_q     <= '0;
      d2_seq_idx_q     <= '0;
    end else if (d2_v_q && out_ready_i && !d2_bundle_done_c) begin
      // Mark finished admitted lanes done and increment seq_idx on active multi-uop lane
      for (int unsigned l = 0; l < LANES; l = l + 1) begin
        if (d2_eff_emit_c[l]) begin
          if (d2_eff_fin_c[l]) begin
            d2_lane_done_q[l] <= 1'b1;
          end else begin
            d2_seq_idx_q[l] <= d2_seq_idx_q[l] + 3'd1;
          end
        end
      end
    end else if (in_ready_o) begin
      d2_v_q           <= |in_valid_i;
      d2_lane_v_q      <= in_valid_i;
      d2_lane_done_q   <= '0;
      d2_pc_q          <= in_pc_i;
      d2_len_q         <= in_len_i;
      d2_pfx_len_q     <= in_pfx_len_i;
      d2_raw_bytes_q   <= in_bytes_i;
      d2_post_bytes_q  <= in_post_pfx_bytes_i;
      d2_map_id_q      <= in_map_id_i;
      d2_pfx_flags_q   <= in_pfx_flags_i;
      d2_op_key_q      <= in_op_key_i;
      d2_pred_en_q     <= in_pred_en_i;
      d2_pred_cond_q   <= in_pred_cond_i;
      d2_pred_pol_q    <= in_pred_pol_i;
      d2_bd_slot_q     <= in_bd_slot_i;
      d2_br_tgt_q      <= in_br_tgt_i;
      d2_fetch_fault_q <= in_fetch_fault_i;
      d2_tpl_base_q    <= d1_tpl_base_c;
      d2_fmt_id_q      <= d1_fmt_id_c;
      d2_uop_cnt_m1_q  <= d1_uop_cnt_m1_c;
      d2_is_bailout_q  <= d1_is_bailout_c;
      d2_unmapped_q    <= d1_unmapped_c;
      d2_tpl_oob_q     <= d1_tpl_oob_c;
      d2_seq_idx_q     <= '0;
    end
  end

  // Drive outputs strictly gated by program-order `d2_emit_mask_c`
  for (genvar l = 0; l < int'(LANES); l = l + 1) begin : g_d2_out
    assign out_valid_o[l]         = d2_emit_mask_c[l];
    assign out_uop_o[l]           = d2_uop_c[l];
    assign out_pc_o[l]            = d2_pc_q[l];
    assign out_map_id_o[l]        = d2_map_id_q[l];
    assign out_op_key_o[l]        = d2_op_key_q[l];
    assign out_imm64_o[l]         = d2_imm64_c[l];
    assign out_aux_imm_o[l]       = d2_aux_imm_c[l];
    assign out_varint_len_o[l]    = d2_vlen_c[l];
    assign out_varint_oob_o[l]    = d2_voob_c[l];
    assign out_tos_pop_o[l]       = d2_emit_mask_c[l] ? d2_tpop_c[l]  : 3'd0;
    assign out_tos_push_o[l]      = d2_emit_mask_c[l] ? d2_tpush_c[l] : 2'd0;
    assign out_mfirst_o[l]        = d2_mfirst_c[l];
    assign out_mlast_o[l]         = d2_mlast_c[l];
    assign out_upc_o[l]           = {1'b0, d2_seq_idx_q[l]};
    assign out_br_tgt_o[l]        = d2_br_tgt_q[l];
    assign out_is_arch_pc_wr_o[l] = d2_pc_wr_c[l];
    assign out_is_arch_pc_rd_o[l] = d2_pc_rd_c[l];
    assign out_is_back_br_o[l]    = d2_emit_mask_c[l] && d2_back_br_c[l];
    assign out_is_bailout_o[l]    = d2_bail_c[l];
    assign out_bail_class_o[l]    = d2_bcls_c[l];
    assign out_trap_o[l]          = d2_trap_c[l];
    assign out_fault_code_o[l]    = d2_fc_c[l];
  end

endmodule : mosaic_chimera_d1_d2_pipe_v32

`default_nettype wire
`endif // MOSAIC_CHIMERA_D1_D2_PIPE_V32_SV_
