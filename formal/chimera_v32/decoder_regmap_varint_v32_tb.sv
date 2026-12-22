// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Chimera v3.2 -- Formal Verification Harness for Suite 3:
// `REG_MAP` Anti-x0 Aliasing, Dual `ctx_sel` Isolation, Dual-Endian `VARINT`
// (`LSB-LEB128` / `MSB-VARUINT`) Post-Prefix Window Boundary & Value Soundness,
// and Fail-Closed Unwritten-Table Enforcement (`mosaic_chimera_d1_d2_pipe_v32.sv`).
// ============================================================================

`default_nettype none

module decoder_regmap_varint_v32_tb
  import mosaic_chimera_v32_pkg::*;
(
    input  logic         clk_i,
    input  logic         rst_n_i,
    input  logic         flush_i,
    input  logic         tables_clear_i,
    input  logic         pack_ready_i,
    input  logic         dyn_bailout_en_i,
    input  logic [5:0]   guest_sp_reg_i,
    input  logic [5:0]   guest_fp_reg_i,
    input  logic [3:0][3:0] map_tpl_page_base_i,

    // Table write ports
    input  logic         tier0_we_i,
    input  logic [9:0]   tier0_idx_i,
    input  logic [15:0]  tier0_wdata_i,
    input  logic         tier1_we_i,
    input  logic         tier1_hi_i,
    input  logic [5:0]   tier1_idx_i,
    input  logic [63:0]  tier1_wdata_i,
    input  logic         fmt_we_i,
    input  logic         fmt_hi_i,
    input  logic [3:0]   fmt_idx_i,
    input  logic [63:0]  fmt_wdata_i,
    input  logic         regmap_we_i,
    input  logic [5:0]   regmap_idx_i,
    input  logic [7:0]   regmap_wdata_i,
    input  logic         tpl_we_i,
    input  logic [6:0]   tpl_addr_i,
    input  logic [63:0]  tpl_wdata_i,
    input  logic [127:0] tpl_written_bitmap_i,

    // Lane 0 decode stream stimulus
    input  logic         in_valid_i,
    input  logic [63:0]  in_pc_i,
    input  logic [3:0]   in_len_i,
    input  logic [2:0]   in_pfx_len_i,
    input  logic [127:0] in_bytes_i,
    input  logic [127:0] in_post_pfx_bytes_i,
    input  logic [1:0]   in_map_id_i,
    input  logic [7:0]   in_pfx_flags_i,
    input  logic [7:0]   in_op_key_i,
    input  logic         in_pred_en_i,
    input  logic [3:0]   in_pred_cond_i,
    input  logic         in_pred_pol_i,
    input  logic         in_bd_slot_i,
    input  logic         in_br_tgt_i,
    input  logic         in_fetch_fault_i,
    input  logic         out_ready_i
);
  localparam int unsigned LUT_MAPS    = 2;
  localparam int unsigned CAM_ENTRIES = 2;
  localparam int unsigned FMT_ENTRIES = 4;
  localparam int unsigned TPL_DEPTH   = 128;

  logic         in_ready_o;
  logic [0:0]   out_valid_o;
  logic [0:0][111:0] out_uop_o;
  logic [0:0][63:0]  out_pc_o;
  logic [0:0][63:0]  out_imm64_o;
  logic [0:0][31:0]  out_aux_imm_o;
  logic [0:0][3:0]   out_varint_len_o;
  logic [0:0]        out_varint_oob_o;
  logic [0:0][2:0]   out_tos_pop_o;
  logic [0:0][1:0]   out_tos_push_o;
  logic [0:0]        out_mfirst_o;
  logic [0:0]        out_mlast_o;
  logic [0:0][3:0]   out_upc_o;
  logic [0:0]        out_br_tgt_o;
  logic [0:0]        out_is_arch_pc_wr_o;
  logic [0:0]        out_is_arch_pc_rd_o;
  logic [0:0]        out_is_bailout_o;
  logic [0:0][6:0]   out_bail_class_o;
  logic [0:0]        out_trap_o;
  logic [0:0][7:0]   out_fault_code_o;
  logic              busy_o;
  logic [63:0]       hook_tpl_rd_data_o;
  logic              hook_tpl_rd_written_o;

  mosaic_chimera_d1_d2_pipe_v32 #(
      .PROFILE_NANO (1'b1),
      .LANES        (1),
      .LUT_MAPS     (LUT_MAPS),
      .CAM_ENTRIES  (CAM_ENTRIES),
      .FMT_ENTRIES  (FMT_ENTRIES),
      .TPL_DEPTH    (TPL_DEPTH)
  ) dut (
      .clk_i                (clk_i),
      .rst_n_i              (rst_n_i),
      .flush_i              (flush_i),
      .tables_clear_i       (tables_clear_i),
      .pack_ready_i         (pack_ready_i),
      .dyn_bailout_en_i     (dyn_bailout_en_i),
      .guest_sp_reg_i       (guest_sp_reg_i),
      .guest_fp_reg_i       (guest_fp_reg_i),
      .map_tpl_page_base_i  (map_tpl_page_base_i),
      .tier0_we_i           (tier0_we_i),
      .tier0_idx_i          (tier0_idx_i),
      .tier0_wdata_i        (tier0_wdata_i),
      .tier1_we_i           (tier1_we_i),
      .tier1_hi_i           (tier1_hi_i),
      .tier1_idx_i          (tier1_idx_i),
      .tier1_wdata_i        (tier1_wdata_i),
      .fmt_we_i             (fmt_we_i),
      .fmt_hi_i             (fmt_hi_i),
      .fmt_idx_i            (fmt_idx_i),
      .fmt_wdata_i          (fmt_wdata_i),
      .regmap_we_i          (regmap_we_i),
      .regmap_idx_i         (regmap_idx_i),
      .regmap_wdata_i       (regmap_wdata_i),
      .tpl_we_i             (tpl_we_i),
      .tpl_addr_i           (tpl_addr_i),
      .tpl_wdata_i          (tpl_wdata_i),
      .tpl_written_bitmap_i (tpl_written_bitmap_i),
      .hook_tpl_rd_en_i     (1'b0),
      .hook_tpl_rd_addr_i   (7'd0),
      .hook_tpl_rd_data_o   (hook_tpl_rd_data_o),
      .hook_tpl_rd_written_o(hook_tpl_rd_written_o),
      .in_valid_i           (in_valid_i),
      .in_pc_i              (in_pc_i),
      .in_len_i             (in_len_i),
      .in_pfx_len_i         (in_pfx_len_i),
      .in_bytes_i           (in_bytes_i),
      .in_post_pfx_bytes_i  (in_post_pfx_bytes_i),
      .in_map_id_i          (in_map_id_i),
      .in_pfx_flags_i       (in_pfx_flags_i),
      .in_op_key_i          (in_op_key_i),
      .in_pred_en_i         (in_pred_en_i),
      .in_pred_cond_i       (in_pred_cond_i),
      .in_pred_pol_i        (in_pred_pol_i),
      .in_bd_slot_i         (in_bd_slot_i),
      .in_br_tgt_i          (in_br_tgt_i),
      .in_fetch_fault_i     (in_fetch_fault_i),
      .in_ready_o           (in_ready_o),
      .out_ready_i          (out_ready_i),
      .out_valid_o          (out_valid_o),
      .out_uop_o            (out_uop_o),
      .out_pc_o             (out_pc_o),
      .out_imm64_o          (out_imm64_o),
      .out_aux_imm_o        (out_aux_imm_o),
      .out_varint_len_o     (out_varint_len_o),
      .out_varint_oob_o     (out_varint_oob_o),
      .out_tos_pop_o        (out_tos_pop_o),
      .out_tos_push_o       (out_tos_push_o),
      .out_mfirst_o         (out_mfirst_o),
      .out_mlast_o          (out_mlast_o),
      .out_upc_o            (out_upc_o),
      .out_br_tgt_o         (out_br_tgt_o),
      .out_is_arch_pc_wr_o  (out_is_arch_pc_wr_o),
      .out_is_arch_pc_rd_o  (out_is_arch_pc_rd_o),
      .out_is_bailout_o     (out_is_bailout_o),
      .out_bail_class_o     (out_bail_class_o),
      .out_trap_o           (out_trap_o),
      .out_fault_code_o     (out_fault_code_o),
      .busy_o               (busy_o)
  );

  // --------------------------------------------------------------------------
  // Independent Reference Trackers & Golden Oracles
  // --------------------------------------------------------------------------
  reg        f_past_valid = 1'b0;
  reg [7:0]  ref_regmap_q [0:1][0:31];
  reg [31:0] ref_regmap_wr_q [0:1];
  reg [TPL_DEPTH-1:0] ref_tpl_wr_q;
  reg        cov_saw_ctx0_xzr_q;
  reg        cov_saw_ctx1_sp_q;

  function automatic logic [4:0] ref_extract_greg(
      input logic [31:0]   insn32,
      input v32_reg_desc_t rd_d,
      input logic [1:0]    ext_s,
      input logic [7:0]    pfx
  );
    logic [31:0] sh;
    sh = insn32 >> rd_d.bit_pos;
    case ({rd_d.width_m1, ext_s})
      3'b000:  return {2'b00, sh[2:0]};
      3'b001:  return {1'b0, pfx[2], sh[2:0]};
      3'b010:  return {1'b0, pfx[0], sh[2:0]};
      3'b011:  return {1'b0, pfx[1], sh[2:0]};
      3'b100:  return sh[4:0];
      3'b101:  return {1'b0, sh[3:0]};
      3'b110:  return {1'b0, insn32[7], sh[2:0]};
      default: return {pfx[3], sh[3:0]};
    endcase
  endfunction

  // Golden bounded dual-endian varint oracle (5-bit start offset, zero wrap!)
  task automatic ref_varint_oracle(
      input  logic [127:0] raw128,
      input  logic [4:0]   start_off5,
      input  logic [3:0]   valid_len,
      input  logic         use_msb,
      input  logic         is_signed,
      output logic [63:0]  val_o,
      output logic [3:0]   len_o,
      output logic         oob_o
  );
    logic [4:0]  eff_lim;
    logic        found;
    logic [3:0]  term_k;
    logic [63:0] acc;
    logic        first_s;
    logic        last_s;

    eff_lim = ({1'b0, valid_len} < 5'd15) ? {1'b0, valid_len} : 5'd15;
    found   = 1'b0;
    term_k  = 4'd0;
    acc     = 64'd0;
    first_s = 1'b0;
    last_s  = 1'b0;

    for (int unsigned k = 0; k < 10; k = k + 1) begin
      logic [4:0] idx5;
      idx5 = start_off5 + 5'(k);
      if (!found) begin
        if (idx5 < eff_lim) begin
          logic [7:0] b;
          b = raw128[{idx5[3:0], 3'b000} +: 8];
          if (k == 0) begin
            first_s = b[6];
          end
          if (use_msb) begin
            acc = (acc << 7) | {57'd0, b[6:0]};
          end else begin
            if (k < 9) begin
              acc = acc | ({57'd0, b[6:0]} << (k * 7));
            end else begin
              acc[63] = b[0];
            end
          end
          last_s = b[6];
          if (!b[7]) begin
            found  = 1'b1;
            term_k = 4'(k);
          end
        end
      end
    end

    if (!found) begin
      oob_o = 1'b1;
      len_o = 4'd0;
      val_o = 64'd0;
    end else begin
      oob_o = 1'b0;
      len_o = term_k + 4'd1;
      if (is_signed && (len_o < 4'd10)) begin
        logic [6:0] bits;
        logic       neg;
        bits = {3'b000, len_o} * 7'd7;
        neg  = use_msb ? first_s : last_s;
        if (neg && (bits < 7'd64)) begin
          acc = acc | (~((64'd1 << bits[5:0]) - 64'd1));
        end
      end
      val_o = acc;
    end
  endtask

  always @(posedge clk_i) begin
    f_past_valid <= 1'b1;
`ifdef FORMAL_INIT_RESET
    if (!f_past_valid) begin
      assume(!rst_n_i);
    end
`endif

    if (!rst_n_i) begin
      for (int c = 0; c < 2; c = c + 1) begin
        ref_regmap_wr_q[c] <= 32'd0;
        for (int r = 0; r < 32; r = r + 1) begin
          ref_regmap_q[c][r] <= 8'd0;
        end
      end
      ref_tpl_wr_q       <= '0;
      cov_saw_ctx0_xzr_q <= 1'b0;
      cov_saw_ctx1_sp_q  <= 1'b0;
    end else begin
      // Reference shadow updates
      if (tables_clear_i) begin
        ref_tpl_wr_q       <= '0;
        ref_regmap_wr_q[0] <= 32'd0;
        ref_regmap_wr_q[1] <= 32'd0;
        for (int c = 0; c < 2; c = c + 1) begin
          for (int r = 0; r < 32; r = r + 1) begin
            ref_regmap_q[c][r] <= 8'd0;
          end
        end
      end else begin
        if (regmap_we_i) begin
          ref_regmap_q[regmap_idx_i[5]][regmap_idx_i[4:0]]    <= regmap_wdata_i;
          ref_regmap_wr_q[regmap_idx_i[5]][regmap_idx_i[4:0]] <= 1'b1;
        end
        if (tpl_we_i) begin
          ref_tpl_wr_q[tpl_addr_i] <= 1'b1;
        end
      end

      // Inductive consistency between reference tables and DUT storage
      for (int c = 0; c < 2; c = c + 1) begin
        for (int r = 0; r < 32; r = r + 1) begin
          assert(dut.regmap_q[c][r] == ref_regmap_q[c][r]);
        end
      end
      assert(dut.tpl_local_written_q == ref_tpl_wr_q);

      // ----------------------------------------------------------------------
      // Formal Safety Assertions on Active Stage D2 Output
      // ----------------------------------------------------------------------
      if (out_valid_o[0]) begin
        logic [6:0]        taddr_c;
        v32_tpl_word_t     tpl_c;
        v32_fmt_entry_t    fmt_c;
        logic [3:0]        post_vlen_c;
        logic [4:0]        g_rd_c, g_rs1_c, g_rs2_c;
        v32_regmap_entry_t re_rd_c, re_rs1_c, re_rs2_c;
        logic              ctx_c;
        logic [5:0]        u_rd_c, u_rs1_c, u_rs2_c;
        logic              all_written_c;
        logic              fmt_written_c;
        logic              normal_uop_c;
        logic              rd_is_x0_bad_c, rs1_is_x0_bad_c, rs2_is_x0_bad_c;
        logic              fp64_bad_c;

        taddr_c       = dut.d2_tpl_base_q[0] + {4'd0, dut.d2_seq_idx_q[0]};
        tpl_c         = v32_tpl_word_t'(dut.tpl_sram_q[taddr_c]);
        fmt_c         = v32_fmt_entry_t'(dut.fmt_tbl_q[dut.d2_fmt_id_q[0][1:0]]);
        post_vlen_c   = (dut.d2_len_q[0] > {1'b0, dut.d2_pfx_len_q[0]}) ?
                        (dut.d2_len_q[0] - {1'b0, dut.d2_pfx_len_q[0]}) : 4'd0;
        ctx_c         = tpl_c.reg_ctx_sel;
        g_rd_c        = ref_extract_greg(dut.d2_post_bytes_q[0][31:0], fmt_c.rd_desc,  fmt_c.rd_ext_sel,  dut.d2_pfx_flags_q[0]);
        g_rs1_c       = ref_extract_greg(dut.d2_post_bytes_q[0][31:0], fmt_c.rs1_desc, fmt_c.rs1_ext_sel, dut.d2_pfx_flags_q[0]);
        g_rs2_c       = ref_extract_greg(dut.d2_post_bytes_q[0][31:0], fmt_c.rs2_desc, fmt_c.rs2_ext_sel, dut.d2_pfx_flags_q[0]);
        re_rd_c       = v32_regmap_entry_t'(dut.regmap_q[ctx_c][g_rd_c]);
        re_rs1_c      = v32_regmap_entry_t'(dut.regmap_q[ctx_c][g_rs1_c]);
        re_rs2_c      = v32_regmap_entry_t'(dut.regmap_q[ctx_c][g_rs2_c]);
        u_rd_c        = out_uop_o[0][14:9];
        u_rs1_c       = out_uop_o[0][20:15];
        u_rs2_c       = out_uop_o[0][26:21];
        all_written_c = ref_tpl_wr_q[taddr_c] && tpl_written_bitmap_i[taddr_c];
        fmt_written_c = dut.fmt_lo_written_q[dut.d2_fmt_id_q[0][1:0]] &&
                        dut.fmt_hi_written_q[dut.d2_fmt_id_q[0][1:0]];
        normal_uop_c  = !out_trap_o[0] && !out_is_bailout_o[0];
        fp64_bad_c    = v32_tpl_uses_fp64(tpl_c);

        rd_is_x0_bad_c  = !re_rd_c.zero_sink  && !re_rd_c.mem_spill_slot  && (re_rd_c.host_reg  == 6'd0);
        rs1_is_x0_bad_c = !re_rs1_c.zero_sink && !re_rs1_c.mem_spill_slot && (re_rs1_c.host_reg == 6'd0);
        rs2_is_x0_bad_c = !re_rs2_c.zero_sink && !re_rs2_c.mem_spill_slot && (re_rs2_c.host_reg == 6'd0);

        // --------------------------------------------------------------------
        // P1: Unwritten Template / Unwritten FMT / Inactive Pack Fail-Closed
        // --------------------------------------------------------------------
        if (!all_written_c || !fmt_written_c) begin
          assert(out_trap_o[0] || out_is_bailout_o[0]);
        end
        if (!pack_ready_i &&
            !dut.d2_fetch_fault_q[0] && !dut.d2_tpl_oob_q[0] && !dut.d2_is_bailout_q[0]) begin
          assert(out_trap_o[0] && (out_fault_code_o[0] == V32_FAULT_PACK_INACTIVE));
        end
        // Nano FP64 == 0: no normal uop may ever emit an FP64 template on Nano!
        if (normal_uop_c) begin
          assert(!fp64_bad_c);
        end

        // --------------------------------------------------------------------
        // P2: REG_MAP Anti-x0 Aliasing & Dual ctx_sel Isolation (CO-P0-01)
        //     Kills V32_MUTANT_REGMAP_X0_ALIAS!
        // --------------------------------------------------------------------
        if (normal_uop_c) begin
          if (tpl_c.rd_src == 3'd1) begin
            if (re_rd_c.zero_sink) begin
              assert(u_rd_c == 6'd0);
            end else if (re_rd_c.mem_spill_slot) begin
              assert(u_rd_c == re_rd_c.host_reg);
            end else if (re_rd_c.host_reg == V32_REG_ARCH_PC) begin
              assert(u_rd_c == 6'd0);
            end else begin
              assert(u_rd_c != 6'd0);
              assert(u_rd_c == re_rd_c.host_reg);
            end
          end

          if (tpl_c.rs1_src == 3'd1) begin
            if (re_rs1_c.zero_sink) begin
              assert(u_rs1_c == 6'd0);
            end else if (re_rs1_c.mem_spill_slot) begin
              assert(u_rs1_c == re_rs1_c.host_reg);
            end else if (re_rs1_c.host_reg == V32_REG_ARCH_PC) begin
              assert(u_rs1_c == 6'd0);
              assert(out_is_arch_pc_rd_o[0]);
            end else begin
              assert(u_rs1_c != 6'd0);
              assert(u_rs1_c == re_rs1_c.host_reg);
            end
          end

          if (tpl_c.rs2_src == 3'd1) begin
            if (re_rs2_c.zero_sink) begin
              assert(u_rs2_c == 6'd0);
            end else if (re_rs2_c.mem_spill_slot) begin
              assert(u_rs2_c == re_rs2_c.host_reg);
            end else if (re_rs2_c.host_reg == V32_REG_ARCH_PC) begin
              assert(u_rs2_c == 6'd0);
              assert(out_is_arch_pc_rd_o[0]);
            end else begin
              assert(u_rs2_c != 6'd0);
              assert(u_rs2_c == re_rs2_c.host_reg);
            end
          end

          if (tpl_c.rd_src == 3'd1)  assert(!rd_is_x0_bad_c);
          if (tpl_c.rs1_src == 3'd1) assert(!rs1_is_x0_bad_c);
          if (tpl_c.rs2_src == 3'd1) assert(!rs2_is_x0_bad_c);
        end else if (pack_ready_i && !dut.d2_fetch_fault_q[0] && !dut.d2_tpl_oob_q[0] &&
                     !dut.d2_is_bailout_q[0] && !dut.d2_unmapped_q[0] &&
                     all_written_c && fmt_written_c && !fp64_bad_c &&
                     (((tpl_c.rd_src == 3'd1) && rd_is_x0_bad_c) ||
                      ((tpl_c.rs1_src == 3'd1) && rs1_is_x0_bad_c) ||
                      ((tpl_c.rs2_src == 3'd1) && rs2_is_x0_bad_c))) begin
          assert(out_trap_o[0] && (out_fault_code_o[0] == V32_FAULT_REGMAP_X0_ALIAS));
        end

        // --------------------------------------------------------------------
        // P3: Dual-Endian VARINT (LSB-LEB128 & MSB-VARUINT) Post-Prefix Window
        //     Length + Value + Boundary Soundness! Kills V32_MUTANT_VARINT_OVERRUN!
        // --------------------------------------------------------------------
        if (fmt_c.operand_stream_mode == V32_OP_STREAM_VARINT_1) begin
          logic [63:0] exp_val;
          logic [3:0]  exp_len;
          logic        exp_oob;
          ref_varint_oracle(
              dut.d2_post_bytes_q[0],
              {1'b0, fmt_c.aux_param12[5:2]},
              post_vlen_c,
              fmt_c.aux_param12[0],
              fmt_c.aux_param12[1],
              exp_val, exp_len, exp_oob
          );
          assert(out_varint_oob_o[0] == exp_oob);
          if (exp_oob) begin
            // Varint overrun MUST fail closed whenever template consumes F_IMM (P0-FE-8)!
            if ((tpl_c.imm_sel == 3'd1) || (tpl_c.imm_sel >= 3'd4)) begin
              assert(out_trap_o[0] || out_is_bailout_o[0]);
            end
          end else begin
            assert(out_varint_len_o[0] == exp_len);
            assert(out_varint_len_o[0] >= 4'd1);
            assert(({1'b0, fmt_c.aux_param12[5:2]} + {1'b0, out_varint_len_o[0]}) <= {1'b0, post_vlen_c});
            assert(({1'b0, fmt_c.aux_param12[5:2]} + {1'b0, out_varint_len_o[0]}) <= 5'd15);
            if ((tpl_c.imm_sel == 3'd1) && (fmt_c.scale_lshift == 4'd0)) begin
              assert(out_imm64_o[0] == exp_val);
            end
          end
        end

        if (fmt_c.operand_stream_mode == V32_OP_STREAM_VARINT_2) begin
          logic [63:0] v0_val, v1_val;
          logic [3:0]  v0_len, v1_len;
          logic        v0_oob, v1_oob;
          logic [4:0]  off2_5;
          ref_varint_oracle(
              dut.d2_post_bytes_q[0],
              {1'b0, fmt_c.aux_param12[5:2]},
              post_vlen_c,
              fmt_c.aux_param12[0],
              1'b0,
              v0_val, v0_len, v0_oob
          );
          off2_5 = {1'b0, fmt_c.aux_param12[5:2]} + {1'b0, v0_len};
          ref_varint_oracle(
              dut.d2_post_bytes_q[0],
              off2_5,
              post_vlen_c,
              fmt_c.aux_param12[0],
              fmt_c.aux_param12[1],
              v1_val, v1_len, v1_oob
          );
          assert(out_varint_oob_o[0] == (v0_oob || v1_oob));
          if (v0_oob || v1_oob) begin
            if ((tpl_c.imm_sel == 3'd1) || (tpl_c.imm_sel >= 3'd4)) begin
              assert(out_trap_o[0] || out_is_bailout_o[0]);
            end
          end else begin
            assert(({1'b0, fmt_c.aux_param12[5:2]} + {1'b0, v0_len} + {1'b0, v1_len}) <= {1'b0, post_vlen_c});
            assert(({1'b0, fmt_c.aux_param12[5:2]} + {1'b0, v0_len} + {1'b0, v1_len}) <= 5'd15);
            assert(out_aux_imm_o[0] == v0_val[31:0]);
            if ((tpl_c.imm_sel == 3'd1) && (fmt_c.scale_lshift == 4'd0)) begin
              assert(out_imm64_o[0] == v1_val);
            end
          end
        end

        // --------------------------------------------------------------------
        // P4: Dual Little-Endian Immediate Extraction (`V32_OP_STREAM_DUAL_LE`)
        //     & 16-Byte Wide-Slot (`d2_len_q == 4'd0 -> 16B`) Bounds Soundness!
        // --------------------------------------------------------------------
        if (fmt_c.operand_stream_mode == V32_OP_STREAM_DUAL_LE) begin
          logic [4:0]  eff_len5_c, post_vlen5_c;
          logic [10:0] s0_bits_c;
          logic [3:0]  boff0_c, boff1_c;
          logic [2:0]  bcnt0_c, bcnt1_c;
          logic        sg0_c, sg1_c;
          logic        exp_dual_oob_c;
          logic [31:0] w0_c, w1_c;
          logic [63:0] exp_raw0_c, exp_sec1_c;

          eff_len5_c   = (dut.d2_len_q[0] == 4'd0) ? 5'd16 : {1'b0, dut.d2_len_q[0]};
          post_vlen5_c = (eff_len5_c > {2'b00, dut.d2_pfx_len_q[0]}) ?
                         (eff_len5_c - {2'b00, dut.d2_pfx_len_q[0]}) : 5'd0;
          s0_bits_c    = 11'(fmt_c.imm_seg0);
          boff0_c      = fmt_c.aux_param12[3:0];
          bcnt0_c      = fmt_c.aux_param12[6:4];
          sg0_c        = fmt_c.aux_param12[7];
          boff1_c      = s0_bits_c[3:0];
          bcnt1_c      = s0_bits_c[6:4];
          sg1_c        = s0_bits_c[7];
          exp_dual_oob_c = (bcnt0_c == 3'd0) || (bcnt0_c > 3'd4) ||
                           (({1'b0, boff0_c} + {2'b00, bcnt0_c}) > post_vlen5_c) ||
                           (bcnt1_c == 3'd0) || (bcnt1_c > 3'd4) ||
                           (({1'b0, boff1_c} + {2'b00, bcnt1_c}) > post_vlen5_c);

          assert(out_varint_oob_o[0] == exp_dual_oob_c);
          if (exp_dual_oob_c) begin
            if ((tpl_c.imm_sel == 3'd1) || (tpl_c.imm_sel >= 3'd4)) begin
              assert(out_trap_o[0] || out_is_bailout_o[0]);
            end
          end else begin
            w0_c = 32'd0;
            w1_c = 32'd0;
            for (int unsigned b = 0; b < 4; b = b + 1) begin
              if (b < int'(bcnt0_c)) w0_c[b*8 +: 8] = dut.d2_post_bytes_q[0][(int'(boff0_c) + b)*8 +: 8];
              if (b < int'(bcnt1_c)) w1_c[b*8 +: 8] = dut.d2_post_bytes_q[0][(int'(boff1_c) + b)*8 +: 8];
            end
            case (bcnt0_c)
              3'd1:    exp_raw0_c = sg0_c ? {{56{w0_c[7]}},  w0_c[7:0]}  : {56'd0, w0_c[7:0]};
              3'd2:    exp_raw0_c = sg0_c ? {{48{w0_c[15]}}, w0_c[15:0]} : {48'd0, w0_c[15:0]};
              3'd3:    exp_raw0_c = sg0_c ? {{40{w0_c[23]}}, w0_c[23:0]} : {40'd0, w0_c[23:0]};
              default: exp_raw0_c = sg0_c ? {{32{w0_c[31]}}, w0_c[31:0]} : {32'd0, w0_c[31:0]};
            endcase
            exp_raw0_c = exp_raw0_c << fmt_c.scale_lshift;
            case (bcnt1_c)
              3'd1:    exp_sec1_c = sg1_c ? {{56{w1_c[7]}},  w1_c[7:0]}  : {56'd0, w1_c[7:0]};
              3'd2:    exp_sec1_c = sg1_c ? {{48{w1_c[15]}}, w1_c[15:0]} : {48'd0, w1_c[15:0]};
              3'd3:    exp_sec1_c = sg1_c ? {{40{w1_c[23]}}, w1_c[23:0]} : {40'd0, w1_c[23:0]};
              default: exp_sec1_c = sg1_c ? {{32{w1_c[31]}}, w1_c[31:0]} : {32'd0, w1_c[31:0]};
            endcase
            assert(out_aux_imm_o[0] == exp_sec1_c[31:0]);
            if (tpl_c.imm_sel == 3'd1) assert(out_imm64_o[0] == exp_raw0_c);
            if (tpl_c.imm_sel == 3'd6) assert(out_imm64_o[0] == exp_sec1_c);
          end
        end

`ifdef FORMAL_COVER
        if (normal_uop_c && (tpl_c.rs1_src == 3'd1) && (g_rs1_c == 5'd31)) begin
          if ((ctx_c == 1'b0) && re_rs1_c.zero_sink && (u_rs1_c == 6'd0)) begin
            cov_saw_ctx0_xzr_q <= 1'b1;
          end
          if ((ctx_c == 1'b1) && !re_rs1_c.zero_sink && (u_rs1_c == 6'd32)) begin
            cov_saw_ctx1_sp_q <= 1'b1;
          end
        end

        // Cover 1: Guest reg 0 mapped to non-zero host reg (x10) with zero_sink=0
        cover(normal_uop_c && (tpl_c.rd_src == 3'd1) && (g_rd_c == 5'd0) &&
              !re_rd_c.zero_sink && (u_rd_c == 6'd10));
        // Cover 2: Dual ctx_sel isolation reached on same g_reg=31 (ctx0->x0, ctx1->e0)
        cover(cov_saw_ctx0_xzr_q && cov_saw_ctx1_sp_q);
        // Cover 3: Multi-byte LSB-LEB128 signed negative decode (len>=2, neg, !oob)
        cover(normal_uop_c && (fmt_c.operand_stream_mode == V32_OP_STREAM_VARINT_1) &&
              (fmt_c.aux_param12[0] == 1'b0) && (fmt_c.aux_param12[1] == 1'b1) &&
              (tpl_c.imm_sel == 3'd1) && (fmt_c.scale_lshift == 4'd0) &&
              !out_varint_oob_o[0] && (out_varint_len_o[0] >= 4'd2) && out_imm64_o[0][63]);
        // Cover 4: Multi-byte MSB-VARUINT decode (len>=2, !oob, non-zero value)
        cover(normal_uop_c && (fmt_c.operand_stream_mode == V32_OP_STREAM_VARINT_1) &&
              (fmt_c.aux_param12[0] == 1'b1) && (tpl_c.imm_sel == 3'd1) &&
              (fmt_c.scale_lshift == 4'd0) && !out_varint_oob_o[0] &&
              (out_varint_len_o[0] >= 4'd2) && (out_imm64_o[0] != 64'd0));
        // Cover 5: VARINT_1 boundary overrun caught & trapped cleanly
        cover((fmt_c.operand_stream_mode == V32_OP_STREAM_VARINT_1) &&
              out_varint_oob_o[0] && out_trap_o[0]);
        // Cover 6: VARINT_2 two-varint decode (total len>=4, !oob)
        cover(normal_uop_c && (fmt_c.operand_stream_mode == V32_OP_STREAM_VARINT_2) &&
              !out_varint_oob_o[0] && (out_varint_len_o[0] >= 4'd4));
        // Cover 7: Illegal non-zero-sink x0 REG_MAP entry trapped fail-closed
        cover(out_trap_o[0] && (out_fault_code_o[0] == V32_FAULT_REGMAP_X0_ALIAS));
        // Cover 8: 16B wide slot (`d2_len_q == 0`) DUAL_LE reading bytes 12..15 via imm_sel=6
        cover(normal_uop_c && (fmt_c.operand_stream_mode == V32_OP_STREAM_DUAL_LE) &&
              (dut.d2_len_q[0] == 4'd0) && (dut.d2_pfx_len_q[0] == 3'd0) &&
              (tpl_c.imm_sel == 3'd6) && !out_varint_oob_o[0] &&
              (out_imm64_o[0][31:24] == 8'hA5));
        // Cover 9: DUAL_LE secondary slice overrun caught & trapped fail-closed
        cover((fmt_c.operand_stream_mode == V32_OP_STREAM_DUAL_LE) &&
              (dut.d2_len_q[0] == 4'd8) && out_varint_oob_o[0] && out_trap_o[0]);
`endif
      end
    end
  end
endmodule

`default_nettype wire
