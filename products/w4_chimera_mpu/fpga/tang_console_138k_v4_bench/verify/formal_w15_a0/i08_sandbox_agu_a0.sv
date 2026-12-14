// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// i08_sandbox_agu_a0.sv -- Formal Proof of 66-Bit Wrap-Safe `I08` Sandbox AGU
//
// Instantiates the REAL canonical `mosaic_chimera_nano_mcu_fe` 66-bit `I08`
// bounds comparator wired directly to the exact `mcu_ex_stage` indexed/scaled
// AGU formula (`eff_off = idx_en ? {32'd0, rs1[31:0] + (idx << sh)} : rs1`),
// proving NO 32-bit/64-bit `eff_off`, `idx`, `scale`, `static_off`,
// `access_sz in {0,1,2,4,8}`, or `limit` can EVER wrap around or allow any
// byte of an access to reach or exceed `limit` without asserting `i08_oob`!
// ============================================================================
`default_nettype none

module i08_sandbox_agu_a0 (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        check_valid_i,
    input  logic        idx_en_i,
    input  logic [1:0]  idx_sh_i,
    input  logic [63:0] rs1_val_i,
    input  logic [31:0] idx_raw_i,
    input  logic [31:0] static_off_i,
    input  logic [3:0]  access_sz_i,
    input  logic [63:0] linmem_base_i,
    input  logic [63:0] linmem_limit_i
);
  // Exact `mcu_ex_stage.sv:450-455` Opt 1 Scaled-Index Sandbox AGU formula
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

  // Independent 67-bit wide non-wrapping mathematical specification
  wire [66:0] eff_ext67_c  = {3'b000, ex_i08_eff_c};
  wire [66:0] stat_ext67_c = {35'd0,  static_off_i};
  wire [66:0] sz_ext67_c   = {63'd0,  access_sz_i};
  wire [66:0] lim_ext67_c  = {3'b000, linmem_limit_i};
  wire [66:0] start67_c    = eff_ext67_c + stat_ext67_c;
  wire [66:0] end67_c      = start67_c + sz_ext67_c;
  wire [66:0] last_byte67_c= end67_c - 67'd1;

`ifdef FORMAL
  always_comb begin
    // Architectural access sizes (including illegal 0 to prove fail-closed trap!)
    assume((access_sz_i == 4'd0) || (access_sz_i == 4'd1) || (access_sz_i == 4'd2) ||
           (access_sz_i == 4'd4) || (access_sz_i == 4'd8));

    // 1. Exact I08 specification equivalence
    assert(dut_oob_trap_w == (check_valid_i && ((access_sz_i == 4'd0) || (end67_c > lim_ext67_c))));

    // 2. Wrap-safety & byte-level confinement invariant for every permitted access
    if (check_valid_i && !dut_oob_trap_w) begin
      assert(access_sz_i != 4'd0);
      assert(start67_c[66:64] == 3'd0);         // NO 64-bit wrap in eff_off + static_off!
      assert(end67_c[66:64]   == 3'd0);         // NO 64-bit wrap in end address!
      assert(start67_c        <  lim_ext67_c);  // First byte strictly < limit!
      assert(last_byte67_c    <  lim_ext67_c);  // Last byte strictly < limit!
      assert(last_byte67_c    >= start67_c);    // Monotonic non-wrapping byte span!
      assert(dut_host_addr_w  == (linmem_base_i + start67_c[63:0]));

      // 3. Verify EX-stage L0 fast-PA shortcut matches canonical host PA mod 2^30 whenever
      //    base[31:0] + static_off does not overflow 32b and host PA lands in 1 GiB DDR3!
      if ((ex_i08_eff_c[63:32] == 32'd0) &&
          (({1'b0, linmem_base_i[31:0]} + {1'b0, static_off_i}) < 33'h1_0000_0000)) begin
        assert(ex_guest_l0_sum_c[29:0] == dut_host_addr_w[29:0]);
      end
    end

`ifdef FORMAL_COVER
    // Non-vacuity covers: boundary pass, 1-byte over trap, 64-bit wrap trap, 32-bit scaled-index trap
    cover(check_valid_i && !dut_oob_trap_w && idx_en_i && (idx_sh_i == 2'd2) && (access_sz_i == 4'd8) && (end67_c == lim_ext67_c));
    cover(check_valid_i &&  dut_oob_trap_w && (access_sz_i == 4'd8) && (end67_c == (lim_ext67_c + 67'd1)));
    cover(check_valid_i &&  dut_oob_trap_w && !idx_en_i && (rs1_val_i == 64'hFFFF_FFFF_FFFF_FFF8) && (static_off_i == 32'd16) && (access_sz_i == 4'd4) && (linmem_limit_i == 64'h0000_0000_0000_1000));
    cover(check_valid_i &&  dut_oob_trap_w &&  idx_en_i && (ex_linmem_eff32_c == 32'hFFFF_FFFC) && (static_off_i == 32'd8) && (access_sz_i == 4'd4) && (linmem_limit_i == 64'h0000_0000_0000_1000));
    cover(check_valid_i &&  dut_oob_trap_w && (access_sz_i == 4'd0) && (linmem_limit_i == 64'hFFFF_FFFF_FFFF_FFFF));
`endif
  end
`endif

endmodule
`default_nettype wire
