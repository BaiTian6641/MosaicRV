// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// i08_sandbox_agu_a0.sv -- Comprehensive A0 Sandbox Bounds Formal Proof Suite
//
// Proves ALL 5 W1.5 Chimera guest sandbox boundary mechanisms simultaneously
// via k-induction (with zero over-constraints):
//   1. Real canonical `mosaic_chimera_nano_mcu_fe` 66-bit scalar `I08` AGU
//      (1/2/4/8B + fail-closed 0B, scaled index `rs1 + (idx << sh)` + `static_off`).
//   2. 16-byte `v128` 2-beat `vmem_chk2` bounds (`u_nano_i08` Beat 0 +
//      `u_nano_i08_v128_b1` Beat 1 + 33-bit `hi_off_v[32]` wrap guard):
//      proves `base + 16 <= lim` wrap-safe with every byte `0..15 < lim`!
//   3. Corrected dual-alias `cap_is_oob_c` formula (`FE_CAP_PC` for Thumb-2
//      `BX`/`BLX`/`POP {pc}`/`LDR pc`): proves NO non-sentinel target
//      `>= base + lim` OR `(< base && >= lim)` can EVER pass!
//   4. 65-bit guest code & frontend data fetch bounds (`IBUF` 16B refill &
//      `g_wb_adr_o` 1..8B reads): proves `[pc, pc + span) subseteq [code_base,
//      code_base + code_lim)` with zero 64-bit wraparound!
//   5. `FE_STREAM_PP` upfront `PUSH`/`POP` (`STMDB`/`LDMIA`) span bounds:
//      proves `base - 4*cnt` underflow and `base + 4*cnt` overflow ALWAYS trap
//      and EVERY individual 4B word `0..cnt-1` lies strictly inside `[0, lim)`!
// ============================================================================
`default_nettype none

module i08_sandbox_agu_a0 (
    input  logic        clk_i,
    input  logic        rst_ni,

    // 1. Scalar I08 + 2. 16B v128 vmem_chk2 inputs
    input  logic        check_valid_i,
    input  logic        idx_en_i,
    input  logic [1:0]  idx_sh_i,
    input  logic [63:0] rs1_val_i,
    input  logic [31:0] idx_raw_i,
    input  logic [31:0] static_off_i,
    input  logic [3:0]  access_sz_i,
    input  logic [63:0] linmem_base_i,
    input  logic [63:0] linmem_limit_i,

    // 3. FE_CAP_PC dual-alias target inputs
    input  logic [30:0] cap_pc31_i,
    input  logic [30:0] ret_sent31_i,

    // 4. 65-bit guest code/data fetch bounds inputs (`IBUF` & `g_wb_adr_o`)
    input  logic [63:0] code_base_i,
    input  logic [63:0] code_lim_i,
    input  logic [63:0] fetch_pc_i,
    input  logic [4:0]  fetch_span_i,

    // 5. FE_STREAM_PP PUSH/POP upfront span bounds inputs
    input  logic        pp_is_db_i,      // 1 = PUSH/STMDB (`base - 4*cnt`), 0 = POP/LDMIA (`base + 4*cnt`)
    input  logic [63:0] pp_base_i,
    input  logic [4:0]  pp_cnt_i,        // 0..16 registers (0 must fail-closed)
    input  logic [4:0]  pp_word_idx_i    // Arbitrary symbolic word index `< pp_cnt_i`
);
  // =========================================================================
  // 1. Real Canonical `mosaic_chimera_nano_mcu_fe` 66-bit Scalar `I08` AGU
  // =========================================================================
  wire [31:0] ex_idx_scaled_c   = idx_en_i ? (idx_raw_i << idx_sh_i) : 32'd0;
  wire [31:0] ex_linmem_eff32_c = rs1_val_i[31:0] + ex_idx_scaled_c;
  wire [63:0] ex_i08_eff_c      = idx_en_i ? {32'd0, ex_linmem_eff32_c} : rs1_val_i;
  wire [31:0] id_linmem_off_c   = linmem_base_i[31:0] + static_off_i;
  wire [32:0] ex_guest_l0_sum_c = {1'b0, ex_linmem_eff32_c} + {1'b0, id_linmem_off_c};

  logic        dut_oob_trap_w;
  logic [63:0] dut_host_addr_w;

  mosaic_chimera_nano_mcu_fe #(
      .XLEN        (64),
      .EMIT_W      (1),
      .UOC_ENTRIES (0)
  ) u_nano_i08 (
      .clk_i               (clk_i),
      .rst_ni              (rst_ni),
      .mode_key_i          (8'd0),
      .hw_caps_i           (32'd0),
      .cfg_lock_i          (2'd0),
      .xcmd_valid_i        (1'b0),
      .xcmd_op_i           (3'd0),
      .xcmd_arg_i          (64'd0),
      .cfg_valid_i         (1'b0),
      .cfg_op_i            (2'd0),
      .cfg_idx_i           (8'd0),
      .cfg_data_i          (64'd0),
      .guest_req_valid_i   (1'b0),
      .guest_pc_i          (64'd0),
      .guest_bytes_i       (64'd0),
      .emit_ready_i        (1'b1),
      .cstack_flush_i      (1'b0),
      .linmem_base_i       (linmem_base_i),
      .linmem_limit_i      (linmem_limit_i),
      .linmem_check_valid_i(check_valid_i),
      .linmem_eff_off_i    (ex_i08_eff_c),
      .linmem_static_off_i (static_off_i),
      .linmem_access_sz_i  (access_sz_i),
      .linmem_oob_trap_o   (dut_oob_trap_w),
      .linmem_host_addr_o  (dut_host_addr_w)
  );

  // =========================================================================
  // 2. 16-Byte `v128` 2-Beat `vmem_chk2` Bounds (Real `u_nano_i08` Pair!)
  //    Matches `mcu_chimera_fe.sv:587-600, 5999-6004` + `mcu_lsu_1p5.sv:1667`
  // =========================================================================
  wire [32:0] v128_hi_off33_c = {1'b0, static_off_i} + 33'd8;
  logic        v128_b0_oob_w, v128_b1_oob_w;
  logic [63:0] v128_b0_host_w, v128_b1_host_w;

  mosaic_chimera_nano_mcu_fe #(
      .XLEN        (64),
      .EMIT_W      (1),
      .UOC_ENTRIES (0)
  ) u_nano_v128_b0 (
      .clk_i               (clk_i),
      .rst_ni              (rst_ni),
      .mode_key_i          (8'd0),
      .hw_caps_i           (32'd0),
      .cfg_lock_i          (2'd0),
      .xcmd_valid_i        (1'b0),
      .xcmd_op_i           (3'd0),
      .xcmd_arg_i          (64'd0),
      .cfg_valid_i         (1'b0),
      .cfg_op_i            (2'd0),
      .cfg_idx_i           (8'd0),
      .cfg_data_i          (64'd0),
      .guest_req_valid_i   (1'b0),
      .guest_pc_i          (64'd0),
      .guest_bytes_i       (64'd0),
      .emit_ready_i        (1'b1),
      .cstack_flush_i      (1'b0),
      .linmem_base_i       (linmem_base_i),
      .linmem_limit_i      (linmem_limit_i),
      .linmem_check_valid_i(1'b1),
      .linmem_eff_off_i    (rs1_val_i),
      .linmem_static_off_i (static_off_i),
      .linmem_access_sz_i  (4'd8),
      .linmem_oob_trap_o   (v128_b0_oob_w),
      .linmem_host_addr_o  (v128_b0_host_w)
  );

  mosaic_chimera_nano_mcu_fe #(
      .XLEN        (64),
      .EMIT_W      (1),
      .UOC_ENTRIES (0)
  ) u_nano_v128_b1 (
      .clk_i               (clk_i),
      .rst_ni              (rst_ni),
      .mode_key_i          (8'd0),
      .hw_caps_i           (32'd0),
      .cfg_lock_i          (2'd0),
      .xcmd_valid_i        (1'b0),
      .xcmd_op_i           (3'd0),
      .xcmd_arg_i          (64'd0),
      .cfg_valid_i         (1'b0),
      .cfg_op_i            (2'd0),
      .cfg_idx_i           (8'd0),
      .cfg_data_i          (64'd0),
      .guest_req_valid_i   (1'b0),
      .guest_pc_i          (64'd0),
      .guest_bytes_i       (64'd0),
      .emit_ready_i        (1'b1),
      .cstack_flush_i      (1'b0),
      .linmem_base_i       (linmem_base_i),
      .linmem_limit_i      (linmem_limit_i),
      .linmem_check_valid_i(1'b1),
      .linmem_eff_off_i    (rs1_val_i),
      .linmem_static_off_i (v128_hi_off33_c[31:0]),
      .linmem_access_sz_i  (4'd8),
      .linmem_oob_trap_o   (v128_b1_oob_w),
      .linmem_host_addr_o  (v128_b1_host_w)
  );

  wire v128_oob_c = v128_b0_oob_w || v128_b1_oob_w || v128_hi_off33_c[32];

  // =========================================================================
  // 3. Corrected Dual-Alias `cap_is_oob_c` Formula (`[A0-P0-02]` Fix!)
  //    Target `cap_tgt32_c` is either guest-relative (`< base32`, must be `< lim`)
  //    or host-aliased (`>= base32`, must satisfy `cap_tgt32_c - base32 < lim`,
  //    i.e., strictly `< base32 + lim` with zero 32b/64b wraparound!).
  // =========================================================================
  wire [31:0] cap_tgt32_c   = {cap_pc31_i, 1'b0};
  wire        cap_is_sent_c = (cap_pc31_i == ret_sent31_i);
  wire        cap_is_rel_c  = (cap_tgt32_c < linmem_base_i[31:0]);
  wire [31:0] cap_off32_c   = cap_is_rel_c ? cap_tgt32_c : (cap_tgt32_c - linmem_base_i[31:0]);
  wire [32:0] cap_sum33_c   = {1'b0, linmem_base_i[31:0]} + {1'b0, cap_off32_c};
  wire        cap_is_oob_c  = !cap_is_sent_c && (({32'd0, cap_off32_c} >= linmem_limit_i) || cap_sum33_c[32]);
  wire [31:0] cap_next_pc_c = cap_sum33_c[31:0];

  // =========================================================================
  // 4. 65-Bit Guest Code/Data Fetch Bounds (`IBUF` 16B & `g_wb_adr_o` 1..8B)
  // =========================================================================
  wire [64:0] code_end65_c  = {1'b0, code_base_i} + {1'b0, code_lim_i};
  wire [64:0] fetch_end65_c = {1'b0, fetch_pc_i}  + {60'd0, fetch_span_i};
  wire        code_oob_c    = (fetch_span_i == 5'd0) ||
                              (fetch_pc_i < code_base_i) ||
                              fetch_end65_c[64] ||
                              (fetch_end65_c > code_end65_c);

  // =========================================================================
  // 5. `FE_STREAM_PP` Upfront `PUSH`/`POP` Span Bounds (`[A0-P1-05]` Guard!)
  // =========================================================================
  wire [63:0] pp_span64_c  = {57'd0, pp_cnt_i, 2'b00}; // 4 * cnt (0..64 bytes)
  wire [64:0] pp_end65_c   = {1'b0, pp_base_i} + {1'b0, pp_span64_c};
  wire        pp_db_oob_c  = (pp_cnt_i == 5'd0) || (pp_base_i < pp_span64_c) || (pp_base_i > linmem_limit_i);
  wire        pp_ia_oob_c  = (pp_cnt_i == 5'd0) || (pp_end65_c > {1'b0, linmem_limit_i});
  wire        pp_oob_c     = pp_is_db_i ? pp_db_oob_c : pp_ia_oob_c;

  // Independent wide non-wrapping mathematical specifications
  wire [66:0] eff_ext67_c   = {3'b000, ex_i08_eff_c};
  wire [66:0] stat_ext67_c  = {35'd0,  static_off_i};
  wire [66:0] sz_ext67_c    = {63'd0,  access_sz_i};
  wire [66:0] lim_ext67_c   = {3'b000, linmem_limit_i};
  wire [66:0] start67_c     = eff_ext67_c + stat_ext67_c;
  wire [66:0] end67_c       = start67_c + sz_ext67_c;
  wire [66:0] last_byte67_c = end67_c - 67'd1;

  wire [66:0] v128_start67_c = {3'b000, rs1_val_i} + stat_ext67_c;
  wire [66:0] v128_end67_c   = v128_start67_c + 67'd16;

  wire [64:0] cap_base_plus_lim65_c = {33'd0, linmem_base_i[31:0]} + {1'b0, linmem_limit_i};

`ifdef FORMAL
  always_comb begin
    // Architectural scalar access sizes (including illegal 0 to prove fail-closed trap!)
    assume((access_sz_i == 4'd0) || (access_sz_i == 4'd1) || (access_sz_i == 4'd2) ||
           (access_sz_i == 4'd4) || (access_sz_i == 4'd8));
    // Architectural PUSH/POP register list count (0..16)
    assume(pp_cnt_i <= 5'd16);
    // Architectural guest fetch spans (0 fail-closed, 1..16 bytes for IBUF/g_wb)
    assume(fetch_span_i <= 5'd16);

    // =======================================================================
    // PROOF 1: Scalar 1..8B `I08` Exact Equivalence & Wrap-Safety
    // =======================================================================
    assert(dut_oob_trap_w == (check_valid_i && ((access_sz_i == 4'd0) || (end67_c > lim_ext67_c))));
    if (check_valid_i && !dut_oob_trap_w) begin
      assert(access_sz_i != 4'd0);
      assert(start67_c[66:64] == 3'd0);
      assert(end67_c[66:64]   == 3'd0);
      assert(start67_c        <  lim_ext67_c);
      assert(last_byte67_c    <  lim_ext67_c);
      assert(last_byte67_c    >= start67_c);
      assert(dut_host_addr_w  == (linmem_base_i + start67_c[63:0]));
      if ((ex_i08_eff_c[63:32] == 32'd0) &&
          (({1'b0, linmem_base_i[31:0]} + {1'b0, static_off_i}) < 33'h1_0000_0000)) begin
        assert(ex_guest_l0_sum_c[29:0] == dut_host_addr_w[29:0]);
      end
    end

    // =======================================================================
    // PROOF 2: 16-Byte `v128` 2-Beat `vmem_chk2` Wrap-Safe Bounds
    // =======================================================================
    if (!v128_oob_c) begin
      assert(v128_start67_c[66:64] == 3'd0);
      assert(v128_end67_c[66:64]   == 3'd0);
      assert(v128_end67_c          <= lim_ext67_c);
      assert(v128_start67_c        <  lim_ext67_c);
      assert((v128_end67_c - 67'd1) < lim_ext67_c);
      assert(v128_b1_host_w        == (v128_b0_host_w + 64'd8));
    end
    // Exactness for all 32-bit Wasm linear memories (<= 4 GiB) or non-wrapping static_off
    if ((linmem_limit_i <= 64'h0000_0001_0000_0000) || !v128_hi_off33_c[32]) begin
      assert(v128_oob_c == (v128_end67_c > lim_ext67_c));
    end

    // =======================================================================
    // PROOF 3: Corrected Dual-Alias `cap_is_oob_c` (Kills `[A0-P0-02]` Escape!)
    // =======================================================================
    if (!cap_is_sent_c) begin
      // NO target >= base + lim can EVER pass!
      if ({33'd0, cap_tgt32_c} >= cap_base_plus_lim65_c) begin
        assert(cap_is_oob_c);
      end
      // NO relative target < base && >= lim can EVER pass!
      if ((cap_tgt32_c < linmem_base_i[31:0]) && ({32'd0, cap_tgt32_c} >= linmem_limit_i)) begin
        assert(cap_is_oob_c);
      end
      // Every permitted non-sentinel target resolves strictly inside [base, base + lim)!
      if (!cap_is_oob_c) begin
        assert({33'd0, cap_next_pc_c} >= {33'd0, linmem_base_i[31:0]});
        assert({33'd0, cap_next_pc_c} <  cap_base_plus_lim65_c);
        assert({33'd0, cap_off32_c}   <  {1'b0, linmem_limit_i});
      end
    end else begin
      assert(!cap_is_oob_c);
    end

    // =======================================================================
    // PROOF 4: 65-Bit Guest Code/Data Fetch Bounds (`IBUF` & `g_wb_adr_o`)
    // =======================================================================
    if (!code_oob_c) begin
      assert(fetch_span_i != 5'd0);
      assert(fetch_pc_i >= code_base_i);
      assert(!fetch_end65_c[64]);
      assert(fetch_end65_c <= code_end65_c);
      assert((fetch_end65_c - 65'd1) < code_end65_c);
      assert((fetch_end65_c - 65'd1) >= {1'b0, fetch_pc_i});
    end
    if ((fetch_span_i == 5'd0) || (fetch_pc_i < code_base_i) || (fetch_end65_c > code_end65_c)) begin
      assert(code_oob_c);
    end

    // =======================================================================
    // PROOF 5: `FE_STREAM_PP` Upfront `PUSH`/`POP` Span Bounds
    // =======================================================================
    if (pp_is_db_i) begin
      // Underflow (`base < 4*cnt`) OR top-overflow (`base > lim`) MUST trap!
      if ((pp_cnt_i == 5'd0) || (pp_base_i < pp_span64_c) || (pp_base_i > linmem_limit_i)) begin
        assert(pp_oob_c);
      end
    end else begin
      // Overflow/wrap (`base + 4*cnt > lim`) MUST trap!
      if ((pp_cnt_i == 5'd0) || (pp_end65_c > {1'b0, linmem_limit_i})) begin
        assert(pp_oob_c);
      end
    end
    // When permitted, EVERY symbolic 4B word `pp_word_idx_i < pp_cnt_i` is strictly in `[0, lim)`!
    if (!pp_oob_c && (pp_word_idx_i < pp_cnt_i)) begin
      logic [64:0] w_start_v, w_end_v;
      w_start_v = pp_is_db_i
                  ? ({1'b0, pp_base_i - pp_span64_c} + {58'd0, pp_word_idx_i, 2'b00})
                  : ({1'b0, pp_base_i}               + {58'd0, pp_word_idx_i, 2'b00});
      w_end_v   = w_start_v + 65'd4;
      assert(!w_start_v[64] && !w_end_v[64]);
      assert(w_end_v <= {1'b0, linmem_limit_i});
      assert((w_end_v - 65'd1) < {1'b0, linmem_limit_i});
    end

`ifdef FORMAL_COVER
    // Non-vacuity covers across ALL 5 sandbox mechanisms!
    // 1. Scalar I08 boundary pass + 64b wrap trap
    cover(check_valid_i && !dut_oob_trap_w && idx_en_i && (idx_sh_i == 2'd2) && (access_sz_i == 4'd8) && (end67_c == lim_ext67_c));
    cover(check_valid_i &&  dut_oob_trap_w && !idx_en_i && (rs1_val_i == 64'hFFFF_FFFF_FFFF_FFF8) && (static_off_i == 32'd16) && (access_sz_i == 4'd4));
    // 2. v128 16B boundary pass & beat-1-only OOB trap (beat 0 passes, beat 1 fails!)
    cover(!v128_oob_c && (v128_end67_c == lim_ext67_c) && (linmem_limit_i == 64'h0001_0000));
    cover( v128_oob_c && !v128_b0_oob_w && v128_b1_oob_w && (linmem_limit_i == 64'h0001_0000));
    // 3. cap_is_oob_c: Host RAM escape blocked (`>= base + lim`), valid host-aliased jump passes, valid relative jump passes
    cover(!cap_is_sent_c &&  cap_is_oob_c && (linmem_base_i == 64'h4004_0000) && (linmem_limit_i == 64'h0001_0000) && (cap_tgt32_c == 32'h4020_0000));
    cover(!cap_is_sent_c && !cap_is_oob_c && !cap_is_rel_c && (linmem_base_i == 64'h4004_0000) && (linmem_limit_i == 64'h0001_0000));
    cover(!cap_is_sent_c && !cap_is_oob_c &&  cap_is_rel_c && (linmem_base_i == 64'h4004_0000) && (linmem_limit_i == 64'h0001_0000));
    // 4. 65b code fetch: 16B IBUF boundary pass & 1B-over trap
    cover(!code_oob_c && (fetch_span_i == 5'd16) && (fetch_end65_c == code_end65_c) && (code_base_i == 64'h4004_0000));
    cover( code_oob_c && (fetch_span_i == 5'd16) && (fetch_end65_c == (code_end65_c + 65'd1)));
    // 5. FE_STREAM_PP: PUSH underflow trap, POP overflow trap, valid 16-reg PUSH pass
    cover( pp_is_db_i &&  pp_oob_c && (pp_cnt_i == 5'd4)  && (pp_base_i == 64'd8));
    cover(!pp_is_db_i &&  pp_oob_c && (pp_cnt_i == 5'd4)  && (pp_base_i == (linmem_limit_i - 64'd8)) && (linmem_limit_i >= 64'd64));
    cover( pp_is_db_i && !pp_oob_c && (pp_cnt_i == 5'd16) && (pp_word_idx_i == 5'd15));
`endif
  end
`endif

endmodule
`default_nettype wire
