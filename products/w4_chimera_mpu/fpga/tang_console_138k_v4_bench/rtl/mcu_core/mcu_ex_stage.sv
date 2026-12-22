// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_ex_stage.sv -- Unified High-IPC Scalar Execution Unit (EX/AGU +
// Canonical `mosaic_alu` [RV64I + RV64B Zba/Zbb/Zbs + Zicond + Chimera
// Flag-Taps] + Canonical `mosaic_branch_cmp` / `mosaic_branch_target` +
// In-Pipeline 2-Cycle 16-DSP MulDiv + EX-Stage Branch Resolution + Inline I08).
//
// v4.1 Upgrades:
//   * EX-Stage Branch Resolution: 2-cycle mispredict penalty (down from 4!),
//     false-BTB-hit self-heal (`is_ctrl=0, mispred=1`).
//   * In-Pipeline `MUL/DIV/REM` inside `CORE_NPIPE` EX: ZERO pipeline flush,
//     ZERO STB drain, 2-cycle hard-DSP `MUL`!
//   * Full Pipelined Chimera-Nano Shared-Backend Execution inside `CORE_NPIPE`
//     EX: flag-tap ALU extensions, `cmp32`/`cmp_to_rd`, `zext32`, inline `I08`
//     bounds check (`ex_i08_oob_o`), and live `EX -> FE` `NZCV` update!
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef MCU_EX_STAGE_SV_
`define MCU_EX_STAGE_SV_

`default_nettype none

module mcu_ex_stage #(
    parameter logic [63:0] RESET_PC    = 64'h0000_0000_8000_0000,
    parameter bit          PIPE_MUL_EN = 1'b1,
    parameter bit          OPT1_AGU_EN = 1'b1
) (
    input  logic                     clk_i,
    input  logic                     rst_i,

    // NPIPE Control & ID -> EX Input (serves BOTH Native and Pipelined Guest!)
    input  logic                     in_npipe_i,
    input  logic                     np_enter_i,
    input  logic                     np_flush_ex_i,
    input  logic                     np_flush_all_i,
    input  logic                     np_stall_ex_i,
    input  logic                     np_stall_mem_i,
    input  mcu_core_pkg::id_to_ex_t  id_to_ex_i,

    // Forwarded EX Operands (Pipe-0 + Pure-FF No-L0 Bypass + W1.5 Sidecar Pipe-1!)
    input  logic [63:0]              np_rs1_fwd_i,
    input  logic [63:0]              np_rs2_fwd_i,
    input  logic [63:0]              np_rs1_nol0_fwd_i,
    input  logic [63:0]              np_rs2_nol0_fwd_i,
    input  logic                     ex_rs1_from_mem_ld_i,
    input  logic                     ex_rs2_from_mem_ld_i,
    input  logic                     ex_rs1_hi0_i,
    input  logic [63:0]              mem_ld_fin_i,
    input  logic [63:0]              np_p1_rs1_fwd_i,
    input  logic [63:0]              np_p1_rs2_fwd_i,

    // Exposed EX Reg Fields (for ID load-use hazard, bank-aware fwd & Chimera snoop)
    output logic                     ex_v_o,
    output logic                     ex_from_guest_o,
    output logic                     ex_is_mul_o,
    output logic [63:0]              ex_pc_o,
    output logic [63:0]              ex_next_pc_o,
    output logic [3:0]               ex_r1_bank_o,
    output logic [3:0]               ex_r2_bank_o,
    output logic [3:0]               ex_rd_bank_o,
    output logic [4:0]               ex_rs1_o,
    output logic [4:0]               ex_rs2_o,
    output logic [4:0]               ex_rd_o,
    output logic [3:0]               ex_p1_r1_bank_o,
    output logic [3:0]               ex_p1_r2_bank_o,
    output logic [4:0]               ex_p1_rs1_o,
    output logic [4:0]               ex_p1_rs2_o,
    output mosaic_pkg::mem_kind_e    ex_mem_kind_o,
    output logic                     ex_wr_nzcv_o,
    output logic                     ex_tos_fwd_v_o,
    output logic [31:0]              ex_tos_fwd_dat_o,
    output logic [7:0]               ex_tos_busy_mask_o,
    output logic [2:0]               mem_mul_nz_o,

    // EX-Stage Branch Resolution (Unified Native + Speculative Guest!) & In-Pipeline MulDiv Stall
    output logic                     ex_squash_o,
    output logic                     ex_redir_o,
    output logic [63:0]              ex_redir_tgt_o,
    input  logic [3:0]               fe_live_nzcv_i,
    input  logic [63:0]              fe_spec_br_tgt_i,
    input  logic                     fe_spec_force_mispred_i,
    output logic                     g_ex_squash_o,
    output logic                     g_ex_br_ok_o,
    output logic                     g_ex_redir_o,
    output logic                     g_ex_redir_taken_o,
    output logic [63:0]              g_ex_redir_tgt_o,
    output mcu_core_pkg::bpu_upd_t   bpu_upd_o,
    output logic                     ex_md_stall_o,

    // Pipelined Chimera-FE Live NZCV Update (8-FF Pre-Computed Mask/Val!) & Inline I08 Bounds Check
    output logic [3:0]               ex_nzcv_mask_o,
    output logic [3:0]               ex_nzcv_val_o,
    output logic                     np_i08_chk_v_o,
    output logic [63:0]              np_i08_eff_o,
    output logic [31:0]              np_i08_stat_o,
    output logic                     np_i08_stat_neg_o,
    output logic [3:0]               np_i08_sz_o,
    input  logic                     np_i08_oob_i,
    input  logic [63:0]              np_i08_host_adr_i,
    output logic                     ex_i08_oob_o,
    output logic                     ex_i08_defer_o,
    output logic [63:0]              ex_i08_pc_o,
    output logic [63:0]              ex_i08_tval_o,
    input  logic                     g_div_trap_en_i = 1'b0,
    output logic                     ex_div_trap_o,

    // NPIPE EX -> MEM Output + Direct EX-Launched Tile-L0 Fast Lookup + MEM Fast-MUL Result
    input  logic                     d_xl_active_i = 1'b0,
    output logic                     ex_l0_likely_o,
    output logic                     ex_l0_req_v_o,
    output logic [63:0]              ex_l0_req_pa_o,
    output logic [1:0]               ex_l0_req_sz_o,
    input  logic                     ex_l0_launched_i,
    input  logic                     ex_l0_hit_i,
    output logic [63:0]              np_mul_res_o,
    output mcu_core_pkg::ex_to_mem_t ex_to_mem_o,

    // Disaggregated Scalar FPU Dispatch & Scoreboard Sideband (Pipe-0 -> Lane 0 / DivSqrt; Pipe-1 -> Lane 1!)
    input  logic [31:0]              ex_fp_st_data_i,
    output logic [31:0]              ex_fp_wr_mask_o,
    output logic                     ex_sca0_fire_o,
    output logic                     ex_sca1_fire_o,
    output logic                     ex_scad_fire_o,
    output logic                     ex_fp_ld_fire_o,
    output logic                     ex_fp_st_fire_o,
    output logic                     ex_fp_dual2_o,
    output logic                     ex_fp_dual_mix_o,
    output logic [4:0]               ex_fp_op_o,
    output logic [1:0]               ex_fp_sfmt_o,
    output logic [1:0]               ex_fp_dfmt_o,
    output logic [2:0]               ex_fp_rm_o,
    output logic [4:0]               ex_fp_rd_o,
    output logic [4:0]               ex_fp_rs1_o,
    output logic [4:0]               ex_fp_rs2_o,
    output logic [4:0]               ex_fp_rs3_o,
    output logic                     ex_fp_dst_fp_o,
    output logic                     ex_fp_mod_fs_o,
    output logic                     ex_fp_cvt_is64_o,
    output logic                     ex_fp_cvt_signed_o,
    output logic                     ex_fp_ds_sqrt_o,
    output logic [63:0]              ex_fp_int_a_o,
    output logic [4:0]               ex_p1_fp_op_o,
    output logic [1:0]               ex_p1_fp_fmt_o,
    output logic [2:0]               ex_p1_fp_rm_o,
    output logic [4:0]               ex_p1_fp_rd_o,
    output logic [4:0]               ex_p1_fp_rs1_o,
    output logic [4:0]               ex_p1_fp_rs2_o,
    output logic [4:0]               ex_p1_fp_rs3_o,

    // Shared CORE_EXEC Scalar Path (Native Slow + Slow Guest Micro-Ops; registered output!)
    input  logic                     slow_exec_cap_i,
    input  logic [63:0]              slow_pc_i,
    input  logic                     slow_is_rvc_i,
    input  mosaic_pkg::decode_ctl_t  slow_dec_i,
    input  logic [63:0]              slow_rs1_i,
    input  logic [63:0]              slow_rs2_i,
    input  logic                     slow_imm_ov_i,
    input  logic [63:0]              slow_imm_val_i,
    input  logic                     slow_cmp32_i,
    input  logic                     slow_alu_ext_v_i,
    input  logic [4:0]               slow_alu_ext_op_i,
    input  logic                     slow_alu_cin_i,
    output logic [63:0]              slow_alu_res_o,
    output logic                     slow_br_taken_o,
    output logic                     slow_btgt_taken_o,
    output logic [63:0]              slow_btgt_target_o,

    // Shared 16-DSP MulDiv Unit (Slow CORE_EXEC Port)
    input  logic                     md_req_v_i,
    output logic                     md_req_r_o,
    input  mosaic_pkg::md_op_e       md_op_i,
    input  logic                     md_w_i,
    input  logic [63:0]              md_a_i,
    input  logic [63:0]              md_b_i,
    input  logic                     md_flush_i = 1'b0,
    output logic                     md_res_v_o,
    input  logic                     md_res_r_i,
    output logic [63:0]              md_res_data_o
);

  import mcu_core_pkg::*;

  // =========================================================================
  // 1. NPIPE EX Pipeline Register + In-Pipeline MulDiv State
  // =========================================================================
  logic        ex_v_q;
  /* verilator lint_off UNUSEDSIGNAL */
  id_to_ex_t   ex_d_q;
  /* verilator lint_on UNUSEDSIGNAL */
  id_to_ex_t   ex_q;
  logic        ex_md_sent_q;
  logic [3:0]  mem_nzcv_mask_q;
  logic [3:0]  mem_nzcv_val_q;
  logic        mem_mul_nz_v_q;
  logic        ex_i08_oob_q;
  logic        ex_i08_defer_q;
  logic        ex_div_trap_q;
  logic        ex_i08_oob_c;
  logic        ex_div_trap_c;
  logic [63:0] ex_i08_pc_q;
  logic [63:0] ex_i08_tval_q;

  always_comb begin : comb_ex_q_pack
    ex_q       = ex_d_q;
    ex_q.valid = ex_v_q;
  end

  // Reset-free 650+ bit EX pipeline payload (strictly gated by resettable 1-bit `ex_v_q`!)
  always_ff @(posedge clk_i) begin : ff_ex_data
    if (!np_stall_ex_i) begin
      ex_d_q <= id_to_ex_i;
    end
  end

  always_ff @(posedge clk_i) begin : ff_ex_reg
    if (rst_i) begin
      ex_v_q <= 1'b0;
    end else if (np_enter_i || np_flush_ex_i || !in_npipe_i || ex_i08_oob_c || ex_i08_defer_q || ex_i08_oob_q || ex_div_trap_c || ex_div_trap_q) begin
      ex_v_q <= 1'b0;
    end else if (!np_stall_ex_i) begin
      ex_v_q <= id_to_ex_i.valid;
    end
  end

  assign ex_v_o          = ex_q.valid;
  assign ex_from_guest_o = ex_q.from_guest;
  assign ex_is_mul_o     = ex_q.valid && ex_q.is_mul;
  assign ex_pc_o         = ex_q.pc;
  assign ex_next_pc_o    = ex_q.next_pc;
  assign ex_r1_bank_o    = ex_q.r1_bank;
  assign ex_r2_bank_o    = ex_q.r2_bank;
  assign ex_rd_bank_o    = ex_q.rd_bank;
  assign ex_rs1_o        = ex_q.rs1;
  assign ex_rs2_o        = ex_q.rs2;
  assign ex_rd_o         = ex_q.rd;
  assign ex_p1_r1_bank_o = ex_q.p1_r1_bank;
  assign ex_p1_r2_bank_o = ex_q.p1_r2_bank;
  assign ex_p1_rs1_o     = ex_q.p1_rs1;
  assign ex_p1_rs2_o     = ex_q.p1_rs2;
  assign ex_mem_kind_o   = ex_q.mem_kind;
  // Registered MEM-stage NZCV & TOS forwarding (pure-FF outputs into u_chimera_fe!)
  assign ex_wr_nzcv_o    = ex_q.valid && ex_q.from_guest &&
                           ((ex_q.wr_nzcv != 3'd0) || (ex_q.p1_valid && (ex_q.p1_wr_nzcv != 3'd0)));

  wire ex_tos_wr_c       = ex_q.valid && ex_q.from_guest && ex_q.reg_write &&
                           (ex_q.rd_bank == 4'd1) && (ex_q.rd[4:3] == 2'b10);
  wire ex_p1_tos_wr_c    = ex_q.valid && ex_q.from_guest && ex_q.p1_valid && ex_q.p1_reg_write &&
                           (ex_q.p1_rd_bank == 4'd1) && (ex_q.p1_rd[4:3] == 2'b10);
  assign ex_tos_fwd_v_o  = 1'b0;

  always_comb begin : comb_ex_tos_busy
    ex_tos_busy_mask_o = 8'd0;
    if (ex_tos_wr_c)    ex_tos_busy_mask_o[ex_q.rd[2:0]]    = 1'b1;
    if (ex_p1_tos_wr_c) ex_tos_busy_mask_o[ex_q.p1_rd[2:0]] = 1'b1;
  end

  // =========================================================================
  // 2. ONE SINGLE Canonical `mosaic_alu` (RV64I + RV64B + Zicond + Flag-Taps)
  //    Direct 1-Mux MEM-Load Bypass (`mem_ld_fin_i`) right at ALU inputs!
  // =========================================================================
  wire [63:0] slow_eff_imm_c = slow_imm_ov_i ? slow_imm_val_i : slow_dec_i.imm;
  wire [63:0] np_alu_a_ff_c  = ex_q.is_auipc ? ex_q.pc : (ex_q.uses_rs1 ? np_rs1_nol0_fwd_i : 64'd0);
  wire [63:0] np_alu_b_ff_c  = ex_q.uses_imm ? ex_q.imm : np_rs2_nol0_fwd_i;
  wire [63:0] slow_alu_a_c   = slow_dec_i.is_auipc ? slow_pc_i : (slow_dec_i.uses_rs1 ? slow_rs1_i : 64'd0);
  wire [63:0] slow_alu_b_c   = (slow_dec_i.uses_imm || slow_imm_ov_i) ? slow_eff_imm_c : slow_rs2_i;

  wire [63:0] pre_alu_a_c    = in_npipe_i ? np_alu_a_ff_c : slow_alu_a_c;
  wire [63:0] pre_alu_b_c    = in_npipe_i ? np_alu_b_ff_c : slow_alu_b_c;
  // v4.6: Enable 0-cycle MEM-load bypass for Native AND Guest Pipe-0 ALU (incl. flag-ALU & shifts)!
  // Keeps `L0 -> I08` and `L0 -> g_ex_squash_c` STA paths physically severed (`!ex_q.g_br_chk`)!
  wire        ex_alu_byp_ok_c = !ex_q.from_guest ||
                                (!ex_q.is_linmem && !ex_q.g_br_chk && !ex_q.alu_ext_v);
  wire        ld_byp_alu_a_c  = in_npipe_i && ex_alu_byp_ok_c && !ex_q.is_auipc && ex_q.uses_rs1 && ex_rs1_from_mem_ld_i;
  wire        ld_byp_alu_b_c  = in_npipe_i && ex_alu_byp_ok_c && !ex_q.uses_imm && ex_rs2_from_mem_ld_i;

  wire [63:0] shared_alu_a_c  = ld_byp_alu_a_c ? mem_ld_fin_i : pre_alu_a_c;
  wire [63:0] shared_alu_b_c  = ld_byp_alu_b_c ? mem_ld_fin_i : pre_alu_b_c;
  wire [5:0]  shared_alu_op_c = in_npipe_i ? 6'(ex_q.alu_op) : 6'(slow_dec_i.alu_op);
  wire        shared_ext_v_c  = in_npipe_i ? ex_q.alu_ext_v : slow_alu_ext_v_i;
  wire [4:0]  shared_ext_op_c = in_npipe_i ? ex_q.alu_ext_op : slow_alu_ext_op_i;
  wire        shared_cin_c    = in_npipe_i ? ex_q.alu_cin    : slow_alu_cin_i;

  logic [63:0] shared_alu_res_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        shared_alu_zero_w;
  /* verilator lint_on UNUSEDSIGNAL */

  mosaic_alu #(
      .XLEN             (64),
      .ENABLE_ZBC       (1'b1),
      .ENABLE_ZBKB      (1'b0),
      .ENABLE_ZBKX      (1'b0),
      .ENABLE_FLAG_TAPS (1'b1)
  ) u_shared_alu (
      .a           (shared_alu_a_c),
      .b           (shared_alu_b_c),
      .op          (shared_alu_op_c),
      .result      (shared_alu_res_w),
      .zero        (shared_alu_zero_w),
      .ext_valid_i (shared_ext_v_c),
      .ext_op_i    (shared_ext_op_c),
      .cin_i       (shared_cin_c),
      .flag_sz_i   (2'd2)
  );

  // =========================================================================
  // 2B. Canonical W1.5 Sidecar Pipe-1 ALU (UNMODIFIED `rtl/core/mosaic_alu`!)
  // =========================================================================
`ifdef GOWIN_FPGA_FIT
  // GW5AST-138B FPGA-Fit: Pipe-1 disabled (single-issue canonical Pipe-0 `u_shared_alu`)
  wire [63:0] p1_a_c = 64'd0;
  wire [63:0] p1_b_c = 64'd0;
  wire [5:0]  p1_op_c = 6'd0;
  logic [63:0] p1_alu_res_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        p1_alu_zero_w;
  wire         unused_ex_p1_fit_w = &{1'b0, np_p1_rs1_fwd_i, np_p1_rs2_fwd_i, p1_a_c, p1_b_c, p1_op_c};
  /* verilator lint_on UNUSEDSIGNAL */
  assign p1_alu_res_w  = 64'd0;
  assign p1_alu_zero_w = 1'b1;
`else
  wire [63:0] p1_a_c  = ex_q.p1_is_auipc ? ex_q.next_pc : (ex_q.p1_uses_rs1 ? np_p1_rs1_fwd_i : 64'd0);
  wire [63:0] p1_b_c  = ex_q.p1_uses_imm ? ex_q.p1_imm : np_p1_rs2_fwd_i;
  wire [5:0]  p1_op_c = ex_q.p1_alu_op;
  logic [63:0] p1_alu_res_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        p1_alu_zero_w;
  /* verilator lint_on UNUSEDSIGNAL */

  mosaic_alu #(
      .XLEN             (64),
      .ENABLE_ZBC       (1'b0),
      .ENABLE_ZBKB      (1'b0),
      .ENABLE_ZBKX      (1'b0),
      .ENABLE_FLAG_TAPS (1'b0)
  ) u_p1_alu (
      .a           (p1_a_c),
      .b           (p1_b_c),
      .op          (p1_op_c),
      .result      (p1_alu_res_w),
      .zero        (p1_alu_zero_w),
      .ext_valid_i (1'b0),
      .ext_op_i    (5'd0),
      .cin_i       (1'b0),
      .flag_sz_i   (2'd2)
  );
`endif

  // =========================================================================
  // 3. ONE SINGLE Canonical `mosaic_branch_cmp` (Serves NPIPE + Slow + Guest!)
  // =========================================================================
  wire        np_cmp32_sgn_c   = !ex_q.branch_funct[1];
  wire        np_use_cmp32_c   = ex_q.from_guest && ex_q.cmp32;
  // Non-branch guest `cmp_to_rd` enjoys 0-cycle MEM-load bypass; `g_br_chk` stays strictly pure-FF (zero L0 -> squash path!)
  wire        ex_cmp_byp_ok_c  = ex_q.from_guest && ex_q.cmp_to_rd && !ex_q.g_br_chk;
  wire [63:0] g_cmp_rs1_c      = (ex_cmp_byp_ok_c && ex_rs1_from_mem_ld_i) ? mem_ld_fin_i : np_rs1_nol0_fwd_i;
  wire [63:0] g_cmp_rs2_c      = (ex_cmp_byp_ok_c && ex_rs2_from_mem_ld_i) ? mem_ld_fin_i : np_rs2_nol0_fwd_i;
  wire [63:0] g_cmp_a_raw_c    = (ex_q.uses_imm &&  ex_q.cmp_imm_swap) ? ex_q.imm : g_cmp_rs1_c;
  wire [63:0] g_cmp_b_raw_c    = (ex_q.uses_imm && !ex_q.cmp_imm_swap) ? ex_q.imm : g_cmp_rs2_c;
  wire [63:0] np_cmp_a_c       = np_use_cmp32_c
                               ? (np_cmp32_sgn_c ? {{32{g_cmp_a_raw_c[31]}}, g_cmp_a_raw_c[31:0]} : {32'd0, g_cmp_a_raw_c[31:0]})
                               : (ex_q.from_guest ? g_cmp_a_raw_c : np_rs1_fwd_i);
  wire [63:0] np_cmp_b_c       = np_use_cmp32_c
                               ? (np_cmp32_sgn_c ? {{32{g_cmp_b_raw_c[31]}}, g_cmp_b_raw_c[31:0]} : {32'd0, g_cmp_b_raw_c[31:0]})
                               : (ex_q.from_guest ? g_cmp_b_raw_c : np_rs2_fwd_i);

  wire        slow_cmp32_sgn_c = !slow_dec_i.branch_funct[1];
  wire [63:0] slow_cmp_a_c     = slow_cmp32_i
                               ? (slow_cmp32_sgn_c ? {{32{slow_rs1_i[31]}}, slow_rs1_i[31:0]} : {32'd0, slow_rs1_i[31:0]})
                               : slow_rs1_i;
  wire [63:0] slow_cmp_b_c     = slow_cmp32_i
                               ? (slow_cmp32_sgn_c ? {{32{slow_rs2_i[31]}}, slow_rs2_i[31:0]} : {32'd0, slow_rs2_i[31:0]})
                               : slow_rs2_i;

  wire [63:0] br_cmp_a_c       = in_npipe_i ? np_cmp_a_c       : slow_cmp_a_c;
  wire [63:0] br_cmp_b_c       = in_npipe_i ? np_cmp_b_c       : slow_cmp_b_c;
  wire [2:0]  br_cmp_f3_c      = in_npipe_i ? ex_q.branch_funct : slow_dec_i.branch_funct;
  logic       br_taken_w;

  mosaic_branch_cmp #(.XLEN(64)) u_br_cmp (
      .rs1_value    (br_cmp_a_c),
      .rs2_value    (br_cmp_b_c),
      .branch_funct (br_cmp_f3_c),
      .taken        (br_taken_w)
  );

  // =========================================================================
  // 4. ONE Shared 16-DSP Zero-Stall Pipelined Multiplier + Iterative Divider
  // =========================================================================
  logic        md_req_r_w, md_res_v_w;
  logic [63:0] md_res_data_w;

  // [A0-P1-04]: Stack-mode guest integer DIV/REM divide-by-zero & signed DIV INT_MIN/-1 trap (R01 == 0!)
  wire ex_rs2_lo0_c   = (np_rs2_fwd_i[31:0]  == 32'd0);
  wire ex_rs2_hi0_c   = (np_rs2_fwd_i[63:32] == 32'd0);
  wire ex_rs2_lo1_c   = &np_rs2_fwd_i[31:0];
  wire ex_rs2_hi1_c   = &np_rs2_fwd_i[63:32];
  wire ex_rs1_lo31z_c = (np_rs1_fwd_i[30:0]  == 31'd0);
  wire ex_rs1_hi31z_c = (np_rs1_fwd_i[62:32] == 31'd0);
  wire ex_div_b0_c    = ex_rs2_lo0_c && (ex_q.md_w || ex_rs2_hi0_c);
  wire ex_div_ovf_c   = (ex_q.md_op == mosaic_pkg::MD_DIV) && ex_rs1_lo31z_c && ex_rs2_lo1_c &&
                        (ex_q.md_w ? np_rs1_fwd_i[31] : (!np_rs1_fwd_i[31] && ex_rs1_hi31z_c && np_rs1_fwd_i[63] && ex_rs2_hi1_c));
  assign ex_div_trap_c = in_npipe_i && !np_stall_mem_i && !ex_i08_oob_q && !ex_i08_defer_q && !ex_div_trap_q &&
                         ex_q.valid && ex_q.from_guest && g_div_trap_en_i && ex_q.is_muldiv && ex_q.md_op[2] &&
                         (ex_div_b0_c || ex_div_ovf_c);
  assign ex_div_trap_o = ex_div_trap_q;

  wire ex_md_need_c   = in_npipe_i && ex_q.valid && ex_q.is_muldiv && !ex_div_trap_c && !ex_div_trap_q;
  wire ex_md_done_c   = ex_md_need_c && ex_md_sent_q && md_res_v_w;
  wire ex_md_stall_c  = ex_md_need_c && !ex_md_done_c;
  wire np_mul_fire_c  = in_npipe_i && ex_q.valid && ex_q.is_mul && !np_stall_mem_i;

  // Issue to shared u_muldiv from either NPIPE EX (DIV/REM or fast MUL) or slow CORE_EXEC
  wire md_mux_req_v_c  = in_npipe_i ? (ex_md_need_c && !ex_md_sent_q && !np_stall_mem_i) : md_req_v_i;
  wire mosaic_pkg::md_op_e md_mux_op_c = in_npipe_i ? ex_q.md_op : md_op_i;
  wire        md_mux_w_c      = in_npipe_i ? ex_q.md_w        : md_w_i;
  wire [63:0] md_mux_a_c      = in_npipe_i ? np_rs1_fwd_i     : md_a_i;
  wire [63:0] md_mux_b_c      = in_npipe_i ? np_rs2_fwd_i     : md_b_i;
  // Consume result on EX advance, slow CORE_WAIT_MD, or stale orphaned result drain!
  wire md_mux_res_r_c  = in_npipe_i ? (ex_md_sent_q ? !np_stall_mem_i : 1'b1)
                                    : (md_res_r_i || !md_req_v_i);

  always_ff @(posedge clk_i) begin : ff_ex_md_sent
    if (rst_i || np_enter_i || np_flush_ex_i || !in_npipe_i) begin
      ex_md_sent_q <= 1'b0;
    end else if (ex_md_need_c) begin
      if (!ex_md_sent_q) begin
        if (md_mux_req_v_c && md_req_r_w) ex_md_sent_q <= 1'b1;
      end else if (md_res_v_w && !np_stall_mem_i) begin
        ex_md_sent_q <= 1'b0;
      end
    end else begin
      ex_md_sent_q <= 1'b0;
    end
  end

  mcu_muldiv_dsp #(
      .PIPE_MUL_EN   (PIPE_MUL_EN),
      .FAST_MUL_2CYC (1'b0)
  ) u_muldiv (
      .clk_i         (clk_i),
      .rst_i         (rst_i),
      .req_valid_i   (md_mux_req_v_c),
      .req_ready_o   (md_req_r_w),
      .req_op_i      (md_mux_op_c),
      .req_w_i       (md_mux_w_c),
      .req_a_i       (md_mux_a_c),
      .req_b_i       (md_mux_b_c),
      .flush_i       (md_flush_i),
      .res_valid_o   (md_res_v_w),
      .res_ready_i   (md_mux_res_r_c),
      .res_data_o    (md_res_data_w),
      .np_mul_fire_i (np_mul_fire_c),
      .np_mul_res_o  (np_mul_res_o)
  );

  assign ex_md_stall_o = ex_md_stall_c;
  assign md_req_r_o    = md_req_r_w;
  assign md_res_v_o    = md_res_v_w;
  assign md_res_data_o = md_res_data_w;

  // =========================================================================
  // 5. NPIPE AGU, Inline I08 Bounds Check, EX Branch Resolver & EX -> MEM
  // =========================================================================
  wire        np_ex_is_mem_c  = (ex_q.mem_kind == mosaic_pkg::MEM_LOAD) ||
                                (ex_q.mem_kind == mosaic_pkg::MEM_STORE);
  // Pure ex_q FF qualification into I08 (severs chim_mode_key_q -> in_pipe_c -> np_stall_mem_i -> I08!)
  // [A0-P1-05]: Allow zero-side-effect check-only uops (`is_linmem && !np_ex_is_mem_c`) to validate block-transfer spans!
  wire        np_i08_chk_v_c  = ex_q.valid && ex_q.from_guest && ex_q.is_linmem;
  wire [63:0] np_raw_agu_c    = np_rs1_fwd_i + ex_q.imm;
  wire [63:0] np_agu_addr_c   = (ex_q.from_guest && ex_q.is_linmem) ? np_i08_host_adr_i : np_raw_agu_c;
  assign      ex_i08_oob_c    = in_npipe_i && !np_stall_mem_i && !ex_i08_oob_q && !ex_i08_defer_q &&
                                np_i08_chk_v_c && np_i08_oob_i;
`ifdef GOWIN_FPGA_FIT
  wire        ex_i08_swap_c   = 1'b0;
`else
  wire        ex_i08_swap_c   = ex_i08_oob_c && ex_q.p0_is_younger_swap && ex_q.p1_valid;
`endif

  // Tightly-Coupled EX -> Tile-L0 Fast Lookup for Native + Non-Linmem Guest loads!
  // (Bit-exact theorem for all 12-bit signed load immediates `imm in [-4096, +4095]`:
  //    `(rs1 + imm)[63:30] == 34'd1  <==>  (rs1[63:32] == 32'd0) && ((rs1 + imm)[31:30] == 2'b01)`
  //  Evaluates `ex_rs1_hi0_i` IN PARALLEL with lower-32b AGU carry chain, cutting ~9 ns off
  //  the `mem_ld_fin_c -> AGU -> Tile-L0` STA critical path with 0 cycle penalty!)
  // Local EX-Stage Guest LinMem L0 PA (1 adder using ID-precomputed `linmem_off = base + stat`,
  // ZERO cross-die boomerang through `u_chimera_nano`; canonical I08 still traps OOB before MEM!)
  // Opt 1 (OPT1_AGU_EN): Single-cycle indexed/scaled-index sandbox AGU (`base + zext32(rn + (rm << sh)) + stat`)!
  wire        ex_guest_linmem_c = ex_q.from_guest && ex_q.is_linmem;
  wire        ex_idx_en_c       = OPT1_AGU_EN && ex_guest_linmem_c && ex_q.linmem_idx_en;
  wire [31:0] ex_idx_raw_c      = ex_q.linmem_idx_p1 ? np_p1_rs1_fwd_i[31:0] : np_rs2_nol0_fwd_i[31:0];
  wire [31:0] ex_idx_scaled_c   = ex_idx_en_c ? (ex_idx_raw_c << ex_q.linmem_idx_sh) : 32'd0;
  wire [31:0] ex_linmem_eff32_c = np_rs1_nol0_fwd_i[31:0] + ex_idx_scaled_c;
  wire [63:0] ex_i08_eff_c      = ex_idx_en_c ? {32'd0, ex_linmem_eff32_c} : np_rs1_nol0_fwd_i;
  wire [32:0] ex_guest_l0_sum_c = {1'b0, ex_linmem_eff32_c} + {1'b0, ex_q.linmem_off};
  wire [29:0] ex_l0_pa30_c      = ex_guest_linmem_c ? ex_guest_l0_sum_c[29:0] : np_raw_agu_c[29:0];
  wire        ex_imm_small_c    = (ex_q.imm[63:12] == 52'd0) || (&ex_q.imm[63:12]);
  wire        ex_l0_split_c     = (({1'b0, ex_l0_pa30_c[2:0]} + size_to_bytes(ex_q.mem_size)) > 4'd8);
  wire        ex_l0_ddr_ok_c    = ex_guest_linmem_c
                                ? (!ex_q.imm[32] && (ex_guest_l0_sum_c[32:30] == 3'b001))
                                : (ex_rs1_hi0_i && (np_raw_agu_c[31:30] == 2'b01));
  assign ex_l0_likely_o = in_npipe_i && !d_xl_active_i && ex_q.valid && (ex_q.mem_kind == mosaic_pkg::MEM_LOAD) &&
                          (ex_guest_linmem_c || ex_imm_small_c);
  assign ex_l0_req_v_o  = ex_l0_likely_o && !np_stall_mem_i && !ex_md_stall_c && !ex_i08_oob_c && !ex_i08_oob_q && !ex_i08_defer_q &&
                          !ex_l0_split_c && ex_l0_ddr_ok_c;
  assign ex_l0_req_pa_o = {34'd1, ex_l0_pa30_c};
  assign ex_l0_req_sz_o = ex_q.mem_size[1:0];

  assign np_i08_chk_v_o = np_i08_chk_v_c;
  assign np_i08_eff_o   = ex_i08_eff_c;
  assign np_i08_stat_o     = ex_q.imm[31:0];
  assign np_i08_stat_neg_o = ex_q.imm[32];
  assign np_i08_sz_o       = np_ex_is_mem_c ? size_to_bytes(ex_q.mem_size) : 4'd4;
  assign ex_i08_oob_o   = ex_i08_oob_q;
  assign ex_i08_defer_o = ex_i08_defer_q;
  assign ex_i08_pc_o    = ex_i08_pc_q;
  assign ex_i08_tval_o  = ex_i08_tval_q;

  // =========================================================================
  // 5A. Exact 6-LUT 1-Cycle 32-Bit ADD/SUB NZCV Evaluator (Pipe-0 + Pipe-1!)
  // =========================================================================
  function automatic logic [3:0] eval_fast_nzcv32(
      input logic        a31,
      input logic        b31,
      input logic [31:0] res32,
      input logic        is_sub
  );
    logic n_v, z_v, c_v, v_v;
    n_v = res32[31];
    z_v = (res32 == 32'd0);
    if (is_sub) begin
      c_v = (a31 & ~b31) | (~(a31 ^ b31) & ~res32[31]); // Exact not-borrow (a >=u b)
      v_v = (a31 ^ b31) & (res32[31] ^ a31);
    end else begin
      c_v = (a31 & b31) | ((a31 ^ b31) & ~res32[31]);   // Exact 32-bit carry-out
      v_v = ~(a31 ^ b31) & (res32[31] ^ a31);
    end
    return {n_v, z_v, c_v, v_v};
  endfunction

  // Pure-FF 32-bit Guest F2 Flag Evaluator (ONLY ADD/SUB/AND/OR/XOR/ANDN/XNOR — zero barrel shifters!
  // Physically severs `Tile-L0 -> u_shared_alu -> ex_fused_nzcv_c -> g_ex_squash` STA chain!)
`ifdef GOWIN_FPGA_FIT
  // GW5AST-138B FPGA-Fit (10 MHz): reuse canonical `u_shared_alu` directly (zero duplicate 32b ALU!).
  wire [31:0] g_ff_a32_c     = shared_alu_a_c[31:0];
  wire [4:0]  g_ff_sh5_c     = shared_alu_b_c[4:0];
  wire [31:0] g_ff_alu32_c   = shared_alu_res_w[31:0];
  wire [3:0]  p0_shared_nzcv_c = eval_fast_nzcv32(shared_alu_a_c[31], shared_alu_b_c[31], shared_alu_res_w[31:0],
                                                  (ex_q.alu_op == mosaic_pkg::ALU_SUB));
  wire [3:0]  p0_fast_nzcv_c   = p0_shared_nzcv_c;
  wire [3:0]  p1_fast_nzcv_c   = 4'd0;
  wire        g_ff_srl_c_c     = shared_alu_res_w[0];
  wire        g_ff_alu_z_c     = (shared_alu_res_w[31:0] == 32'd0);
`else
  wire [31:0]  g_ff_a32_c = np_alu_a_ff_c[31:0];
  wire [31:0]  g_ff_b32_c = np_alu_b_ff_c[31:0];
  wire [4:0]   g_ff_sh5_c = np_alu_b_ff_c[4:0];
  logic [31:0] g_ff_alu32_c;
  always_comb begin : comb_g_ff_alu32
    unique case (ex_q.alu_op)
      mosaic_pkg::ALU_SUB,
      mosaic_pkg::ALU_SUBW: g_ff_alu32_c = g_ff_a32_c - g_ff_b32_c;
      mosaic_pkg::ALU_AND:  g_ff_alu32_c = g_ff_a32_c & g_ff_b32_c;
      mosaic_pkg::ALU_OR:   g_ff_alu32_c = g_ff_a32_c | g_ff_b32_c;
      mosaic_pkg::ALU_XOR:  g_ff_alu32_c = g_ff_a32_c ^ g_ff_b32_c;
      mosaic_pkg::ALU_ANDN: g_ff_alu32_c = g_ff_a32_c & ~g_ff_b32_c;
      mosaic_pkg::ALU_XNOR: g_ff_alu32_c = ~(g_ff_a32_c ^ g_ff_b32_c);
      default:              g_ff_alu32_c = g_ff_a32_c + g_ff_b32_c;
    endcase
  end

  wire [3:0] p0_fast_nzcv_c   = eval_fast_nzcv32(g_ff_a32_c[31], g_ff_b32_c[31], g_ff_alu32_c,
                                                 (ex_q.alu_op == mosaic_pkg::ALU_SUB));
  wire [3:0] p0_shared_nzcv_c = eval_fast_nzcv32(shared_alu_a_c[31], shared_alu_b_c[31], shared_alu_res_w[31:0],
                                                 (ex_q.alu_op == mosaic_pkg::ALU_SUB));
  wire [3:0] p1_fast_nzcv_c   = eval_fast_nzcv32(p1_a_c[31], p1_b_c[31], p1_alu_res_w[31:0],
                                                 (ex_q.p1_alu_op == mosaic_pkg::ALU_SUB));
  wire       g_ff_srl_c_c     = g_ff_a32_c[g_ff_sh5_c];
  wire       g_ff_alu_z_c     = (g_ff_alu32_c == 32'd0);
`endif

  // Zero-stall EX-stage predication (pure-FF fe_live_nzcv_i -> 4-LUT eval_cond4, 0 memory/timing impact!)
  wire ex_pred_pass_c = !(ex_q.from_guest && ex_q.pred_en) || eval_cond4(ex_q.pred_cc, fe_live_nzcv_i);

  logic [3:0] ex_p0_nz_mask_c, ex_p0_nz_val_c, ex_p0_f2_mask_c, ex_p0_f2_val_c;
  logic [3:0] ex_p1_nz_mask_c, ex_p1_nz_val_c;
  logic [3:0] ex_fused_nzcv_c;

  always_comb begin : comb_ex_nzcv
    logic [4:0] p0_cpos_v, p0_ff_cpos_v;
`ifndef GOWIN_FPGA_FIT
    logic [4:0] p1_cpos_v;
`endif
    logic [7:0] p0_sh8_v;
    logic       p0_reg_c_v, p0_res_z_v;
    p0_cpos_v       = 5'd0;
    p0_ff_cpos_v    = 5'd0;
`ifndef GOWIN_FPGA_FIT
    p1_cpos_v       = 5'd0;
`endif
    p0_sh8_v        = shared_alu_b_c[7:0];
    p0_reg_c_v      = 1'b0;
    p0_res_z_v      = (shared_alu_res_w[31:0] == 32'd0);
    ex_p0_nz_mask_c = 4'b0000;
    ex_p0_nz_val_c  = 4'b0000;
    ex_p0_f2_mask_c = 4'b0000;
    ex_p0_f2_val_c  = 4'b0000;
    if (ex_q.from_guest && !ex_q.is_mul && ex_pred_pass_c) begin
      unique case (ex_q.wr_nzcv)
        3'd1: begin
          ex_p0_nz_mask_c = 4'b1111;
          ex_p0_nz_val_c  = {shared_alu_res_w[2], shared_alu_res_w[3],  shared_alu_res_w[5], shared_alu_res_w[4]};
        end
        3'd2: begin
          ex_p0_nz_mask_c = 4'b1111;
          ex_p0_nz_val_c  = {shared_alu_res_w[2], shared_alu_res_w[3], ~shared_alu_res_w[5], shared_alu_res_w[4]};
        end
        3'd3: begin
          ex_p0_nz_mask_c = 4'b1100;
          ex_p0_nz_val_c  = {shared_alu_res_w[31], p0_res_z_v, 2'b00};
          ex_p0_f2_mask_c = 4'b1100;
          ex_p0_f2_val_c  = {g_ff_alu32_c[31], g_ff_alu_z_c, 2'b00};
        end
        3'd4: begin
          ex_p0_nz_mask_c = 4'b0010;
          ex_p0_nz_val_c  = {2'b00, shared_alu_res_w[0], 1'b0};
          ex_p0_f2_mask_c = 4'b0010;
          ex_p0_f2_val_c  = {2'b00, g_ff_srl_c_c, 1'b0};
        end
        3'd5: begin
          // Single-uop immediate shift #1..31 (N,Z,C) OR variable reg-shift carry-out (C only when sh8 != 0)!
          p0_cpos_v    = (ex_q.alu_op == mosaic_pkg::ALU_SLLW) ? (5'd0 - p0_sh8_v[4:0]) : (p0_sh8_v[4:0] - 5'd1);
          p0_ff_cpos_v = (ex_q.alu_op == mosaic_pkg::ALU_SLLW) ? (5'd0 - g_ff_sh5_c)    : (g_ff_sh5_c    - 5'd1);
          if (ex_q.uses_imm) begin
            ex_p0_nz_mask_c = 4'b1110;
            ex_p0_nz_val_c  = {shared_alu_res_w[31], p0_res_z_v, shared_alu_a_c[{1'b0, p0_cpos_v}], 1'b0};
            ex_p0_f2_mask_c = 4'b1110;
            ex_p0_f2_val_c  = {shared_alu_res_w[31], p0_res_z_v, g_ff_a32_c[p0_ff_cpos_v], 1'b0};
          end else if (p0_sh8_v != 8'd0) begin
            p0_reg_c_v      = (p0_sh8_v < 8'd32)  ? shared_alu_a_c[{1'b0, p0_cpos_v}]
                            : (p0_sh8_v == 8'd32) ? ((ex_q.alu_op == mosaic_pkg::ALU_SLLW) ? shared_alu_a_c[0] : shared_alu_a_c[31])
                                                  : ((ex_q.alu_op == mosaic_pkg::ALU_SRAW) ? shared_alu_a_c[31] : 1'b0);
            ex_p0_nz_mask_c = 4'b0010;
            ex_p0_nz_val_c  = {2'b00, p0_reg_c_v, 1'b0};
          end
        end
        3'd6: begin
          // RORIW/RORW (sh8==0 preserves C!), ASR>=32 (SRAIW #31), LSL/LSR>32 (ADDI 0): N=res[31], Z=(res==0), C=res[31]!
          if (!ex_q.uses_imm && (p0_sh8_v == 8'd0)) begin
            ex_p0_nz_mask_c = 4'b1100;
            ex_p0_nz_val_c  = {shared_alu_res_w[31], p0_res_z_v, 2'b00};
            ex_p0_f2_mask_c = 4'b1100;
            ex_p0_f2_val_c  = ex_p0_nz_val_c;
          end else begin
            ex_p0_nz_mask_c = 4'b1110;
            ex_p0_nz_val_c  = {shared_alu_res_w[31], p0_res_z_v, shared_alu_res_w[31], 1'b0};
            ex_p0_f2_mask_c = 4'b1110;
            ex_p0_f2_val_c  = ex_p0_nz_val_c;
          end
        end
        3'd7: begin
          ex_p0_nz_mask_c = 4'b1111;
          ex_p0_nz_val_c  = p0_shared_nzcv_c;
          ex_p0_f2_mask_c = 4'b1111;
          ex_p0_f2_val_c  = p0_fast_nzcv_c;
        end
        default: ;
      endcase
    end

    ex_p1_nz_mask_c = 4'b0000;
    ex_p1_nz_val_c  = 4'b0000;
`ifndef GOWIN_FPGA_FIT
    if (ex_q.from_guest && ex_q.p1_valid && ex_pred_pass_c) begin
      unique case (ex_q.p1_wr_nzcv)
        3'd3: begin ex_p1_nz_mask_c = 4'b1100; ex_p1_nz_val_c = {p1_alu_res_w[31], (p1_alu_res_w[31:0] == 32'd0), 2'b00}; end
        3'd5: begin
          p1_cpos_v       = (ex_q.p1_alu_op == mosaic_pkg::ALU_SLLW) ? (5'd0 - p1_b_c[4:0]) : (p1_b_c[4:0] - 5'd1);
          ex_p1_nz_mask_c = 4'b1110;
          ex_p1_nz_val_c  = {p1_alu_res_w[31], (p1_alu_res_w[31:0] == 32'd0), p1_a_c[{1'b0, p1_cpos_v}], 1'b0};
        end
        3'd7: begin ex_p1_nz_mask_c = 4'b1111; ex_p1_nz_val_c = p1_fast_nzcv_c; end
        default: ;
      endcase
    end
`endif

    // `ex_fused_nzcv_c` uses strictly pure-FF `ex_p0_f2_*` + non-guarded `ex_p1_nz_*` (0 comb loop!).
    for (int b = 0; b < 4; b = b + 1) begin
      ex_fused_nzcv_c[b]  = (!ex_q.p1_spec_guard && ex_p1_nz_mask_c[b]) ? ex_p1_nz_val_c[b]
                          : ex_p0_f2_mask_c[b] ? ex_p0_f2_val_c[b]
                                               : fe_live_nzcv_i[b];
    end
  end

  // =========================================================================
  // 5B. EX-Stage Branch Resolution (Unified Native + Speculative Guest -> Shared u_bpu!)
  // =========================================================================
  wire        np_ex_is_ctrl_c      = ex_q.is_branch || ex_q.is_jal || ex_q.is_jalr;
  wire        np_ex_actual_taken_c = ex_q.is_jal || ex_q.is_jalr || (ex_q.is_branch && br_taken_w);
  wire [63:0] np_ex_tgt_c          = ex_q.is_jalr ? {np_raw_agu_c[63:1], 1'b0} : ex_q.br_tgt;
  wire [63:0] np_ex_actual_next_c  = np_ex_actual_taken_c ? np_ex_tgt_c : ex_q.next_pc;
  wire        np_ex_mispred_c      = (np_ex_actual_taken_c != ex_q.pred_taken) ||
                                     (np_ex_actual_taken_c && (np_ex_tgt_c != ex_q.pred_tgt));
  wire        np_ex_rd_link_c      = (ex_q.rd == 5'd1) || (ex_q.rd == 5'd5);
  wire        np_ex_rs1_link_c     = (ex_q.rs1 == 5'd1) || (ex_q.rs1 == 5'd5);
  wire        np_ex_is_call_c      = (ex_q.is_jal || ex_q.is_jalr) && np_ex_rd_link_c;
  wire        np_ex_is_ret_c       = ex_q.is_jalr && !np_ex_rd_link_c && np_ex_rs1_link_c && (ex_q.imm == 64'd0);
  // Native EX fire is strictly independent of guest I08 bounds check (severs I08 -> ex_squash -> pipeline CE!)
  wire        np_ex_native_fire_c  = in_npipe_i && ex_q.valid && !ex_q.from_guest && !np_stall_mem_i && !ex_md_stall_c;
  wire        np_ex_guest_alu_c    = in_npipe_i && ex_q.valid &&  ex_q.from_guest && !np_stall_mem_i && !ex_md_stall_c;

  // Guest EX-Stage Conditional & Direct/Indirect Branch Resolution (zero bubbles on hit, registered redirect on miss!)
`ifdef GOWIN_FPGA_FIT
  // GW5AST-138B FPGA-Fit: Compact guest branch resolution supporting static BTFNT/JAL prediction!
  wire        g_ex_br_fire_c       = np_ex_guest_alu_c && ex_q.g_br_chk;
  wire        g_ex_actual_taken_c  = ex_q.is_jal || ex_q.is_jalr || br_taken_w;
  wire [63:0] g_ex_tgt_c           = ex_q.is_jalr ? {np_raw_agu_c[63:1], 1'b0} : ex_q.br_tgt;
  wire [63:0] g_ex_actual_next_c   = g_ex_actual_taken_c ? g_ex_tgt_c : ex_q.next_pc;
  wire        g_ex_mispred_c       = (g_ex_actual_taken_c != ex_q.pred_taken);
  wire        g_ex_squash_c        = g_ex_br_fire_c &&  g_ex_mispred_c;
  wire        g_ex_br_ok_c         = g_ex_br_fire_c && !g_ex_mispred_c;
  wire        ex_p1_guard_ok_c     = 1'b0;
  wire [3:0]  ex_comb_nz_mask_c    = ex_p0_nz_mask_c;
  wire [3:0]  ex_comb_nz_val_c     = ex_p0_nz_val_c;

  // EX-Stage Local Squash (`ID`/`EX`) + Registered 1-Cycle `IF1`/`FE` Redirect
  wire        ex_squash_c = np_ex_native_fire_c && np_ex_mispred_c;
  logic       ex_redir_q, g_ex_redir_q, g_ex_redir_taken_q;
  logic [63:0] ex_redir_tgt_q, g_ex_redir_tgt_q;

  always_ff @(posedge clk_i) begin : ff_ex_redir
    if (rst_i || np_enter_i || np_flush_all_i || !in_npipe_i) begin
      ex_redir_q         <= 1'b0;
      ex_redir_tgt_q     <= RESET_PC;
      g_ex_redir_q       <= 1'b0;
      g_ex_redir_taken_q <= 1'b0;
      g_ex_redir_tgt_q   <= RESET_PC;
    end else begin
      if (ex_squash_c) begin
        ex_redir_q     <= 1'b1;
        ex_redir_tgt_q <= np_ex_actual_next_c;
      end else begin
        ex_redir_q     <= 1'b0;
      end
      if (g_ex_squash_c) begin
        g_ex_redir_q       <= 1'b1;
        g_ex_redir_taken_q <= g_ex_actual_taken_c;
        g_ex_redir_tgt_q   <= g_ex_actual_next_c;
      end else begin
        g_ex_redir_q       <= 1'b0;
      end
    end
  end

  assign ex_squash_o        = ex_squash_c;
  assign ex_redir_o         = ex_redir_q;
  assign ex_redir_tgt_o     = ex_redir_tgt_q;
  assign g_ex_squash_o      = g_ex_squash_c;
  assign g_ex_br_ok_o       = g_ex_br_ok_c;
  assign g_ex_redir_o       = g_ex_redir_q;
  assign g_ex_redir_taken_o = g_ex_redir_taken_q;
  assign g_ex_redir_tgt_o   = g_ex_redir_tgt_q;
`else
  wire        g_ex_br_fire_c       = np_ex_guest_alu_c && ex_q.g_br_chk;
  wire        g_ex_actual_taken_c  = (ex_q.is_jal || ex_q.is_jalr) ? 1'b1
                                   : ((ex_q.g_br_kind == GBR_CMP) || (ex_q.g_br_kind == GBR_RAS))
                                   ? (ex_q.g_br_inv ? !br_taken_w : br_taken_w)
                                   : (ex_q.g_br_kind == GBR_EX_NZCV)  ? eval_cond4(ex_q.g_br_cc, ex_fused_nzcv_c)
                                                                      : eval_cond4(ex_q.g_br_cc, fe_live_nzcv_i);
  wire [63:0] g_ex_tgt_c           = ex_q.is_jalr ? {np_raw_agu_c[63:1], 1'b0}
                                   : (ex_q.g_br_use_fe_tgt ? fe_spec_br_tgt_i : ex_q.br_tgt);
  wire [63:0] g_ex_actual_next_c   = g_ex_actual_taken_c ? g_ex_tgt_c : ex_q.next_pc;
  wire        g_ex_mispred_c       = (g_ex_actual_taken_c != ex_q.pred_taken) ||
                                     (g_ex_actual_taken_c && ex_q.g_br_use_fe_tgt &&
                                      ((g_ex_tgt_c[31:0] != ex_q.pred_tgt[31:0]) || fe_spec_force_mispred_i));
  wire        g_ex_squash_c        = g_ex_br_fire_c &&  g_ex_mispred_c;
  wire        g_ex_br_ok_c         = g_ex_br_fire_c && !g_ex_mispred_c;
  wire        ex_p1_guard_ok_c     = !(ex_q.from_guest && ex_q.p1_spec_guard && g_ex_mispred_c);
  wire [3:0]  ex_comb_nz_mask_c    = ex_p0_nz_mask_c | (ex_p1_guard_ok_c ? ex_p1_nz_mask_c : 4'b0000);
  wire [3:0]  ex_comb_nz_val_c     = {(ex_p1_guard_ok_c && ex_p1_nz_mask_c[3]) ? ex_p1_nz_val_c[3] : ex_p0_nz_val_c[3],
                                      (ex_p1_guard_ok_c && ex_p1_nz_mask_c[2]) ? ex_p1_nz_val_c[2] : ex_p0_nz_val_c[2],
                                      (ex_p1_guard_ok_c && ex_p1_nz_mask_c[1]) ? ex_p1_nz_val_c[1] : ex_p0_nz_val_c[1],
                                      (ex_p1_guard_ok_c && ex_p1_nz_mask_c[0]) ? ex_p1_nz_val_c[0] : ex_p0_nz_val_c[0]};

  // EX-Stage Local Squash (`ID`/`EX`) + Registered 1-Cycle `IF1`/`FE` Redirect
  wire        ex_squash_c = np_ex_native_fire_c && np_ex_mispred_c;
  logic       ex_redir_q, g_ex_redir_q, g_ex_redir_taken_q;
  logic [63:0] ex_redir_tgt_q, g_ex_redir_tgt_q;

  always_ff @(posedge clk_i) begin : ff_ex_redir
    if (rst_i || np_enter_i || np_flush_all_i || !in_npipe_i) begin
      ex_redir_q         <= 1'b0;
      ex_redir_tgt_q     <= RESET_PC;
      g_ex_redir_q       <= 1'b0;
      g_ex_redir_taken_q <= 1'b0;
      g_ex_redir_tgt_q   <= RESET_PC;
    end else begin
      if (ex_squash_c) begin
        ex_redir_q     <= 1'b1;
        ex_redir_tgt_q <= np_ex_actual_next_c;
      end else begin
        ex_redir_q     <= 1'b0;
      end
      if (g_ex_squash_c) begin
        g_ex_redir_q       <= 1'b1;
        g_ex_redir_taken_q <= g_ex_actual_taken_c;
        g_ex_redir_tgt_q   <= g_ex_actual_next_c;
      end else begin
        g_ex_redir_q       <= 1'b0;
      end
    end
  end

  assign ex_squash_o        = ex_squash_c;
  assign ex_redir_o         = ex_redir_q;
  assign ex_redir_tgt_o     = ex_redir_tgt_q;
  assign g_ex_squash_o      = g_ex_squash_c;
  assign g_ex_br_ok_o       = g_ex_br_ok_c;
  assign g_ex_redir_o       = g_ex_redir_q;
  assign g_ex_redir_taken_o = g_ex_redir_taken_q;
  assign g_ex_redir_tgt_o   = g_ex_redir_tgt_q;
`endif

  // Registered EX -> Canonical MCU_PRED BPU Resolution Update (Unified Native + Guest!)
  always_ff @(posedge clk_i) begin : ff_bpu_upd
    if (rst_i) begin
      bpu_upd_o <= '0;
    end else begin
      bpu_upd_o.valid    <= (np_ex_native_fire_c && (np_ex_is_ctrl_c || ex_q.pred_taken)) || g_ex_br_fire_c;
      bpu_upd_o.is_guest <= g_ex_br_fire_c;
      bpu_upd_o.pc       <= ex_q.pc;
      bpu_upd_o.target   <= g_ex_br_fire_c ? g_ex_tgt_c          : np_ex_tgt_c;
      bpu_upd_o.link_pc  <= ex_q.next_pc;
      bpu_upd_o.taken    <= g_ex_br_fire_c ? g_ex_actual_taken_c : np_ex_actual_taken_c;
      bpu_upd_o.is_ctrl  <= g_ex_br_fire_c ? 1'b1                : np_ex_is_ctrl_c;
      bpu_upd_o.is_cond  <= g_ex_br_fire_c ? (ex_q.g_br_kind != GBR_RAS) : ex_q.is_branch;
      bpu_upd_o.is_call  <= g_ex_br_fire_c ? 1'b0                        : np_ex_is_call_c;
      bpu_upd_o.is_ret   <= g_ex_br_fire_c ? (ex_q.g_br_kind == GBR_RAS) : np_ex_is_ret_c;
      bpu_upd_o.is_indir <= g_ex_br_fire_c ? 1'b0                : (ex_q.is_jalr && !np_ex_is_ret_c);
      bpu_upd_o.mispred  <= g_ex_br_fire_c ? g_ex_mispred_c      : np_ex_mispred_c;
      bpu_upd_o.ghr      <= ex_q.pred_ghr;
      bpu_upd_o.btb_hit  <= ex_q.pred_btb_hit;
      bpu_upd_o.btb_way  <= ex_q.pred_btb_way;
      bpu_upd_o.old_bht  <= ex_q.pred_cnt;
      bpu_upd_o.prov     <= ex_q.pred_prov;
      bpu_upd_o.alt_diff <= ex_q.pred_alt_diff;
      bpu_upd_o.t1_ctr   <= ex_q.pred_t1_ctr;
      bpu_upd_o.t2_ctr   <= ex_q.pred_t2_ctr;
      bpu_upd_o.t1_u     <= ex_q.pred_t1_u;
      bpu_upd_o.t2_u     <= ex_q.pred_t2_u;
    end
  end

  // Unified EX Result (ALU / MulDiv / Guest CMP / Link + zext32)
  wire [63:0] ex_raw_res_c = ex_q.is_muldiv                     ? md_res_data_w
                           : (ex_q.from_guest && ex_q.cmp_to_rd) ? {63'd0, br_taken_w}
                           : ex_q.writes_link                   ? ex_q.next_pc
                                                                : shared_alu_res_w;
  wire [63:0] ex_fin_res_c = (ex_q.from_guest && ex_q.zext32) ? {32'd0, ex_raw_res_c[31:0]} : ex_raw_res_c;
  wire [63:0] p1_fin_res_c = (ex_q.from_guest && ex_q.p1_zext32) ? {32'd0, p1_alu_res_w[31:0]} : p1_alu_res_w;

  // Registered MEM-Stage NZCV, MUL NZ & I08 OOB Pipeline (100% pure-FF into u_chimera_fe!
  // NOTE: Cleared ONLY on np_flush_all_i, NEVER on g_ex_squash_c so retiring fused flag-ALU+Bcc keeps its NZCV!)
  always_ff @(posedge clk_i) begin : ff_ex_fe_pipe
    if (rst_i || np_enter_i || np_flush_all_i || !in_npipe_i) begin
      mem_nzcv_mask_q <= 4'd0;
      mem_nzcv_val_q  <= 4'd0;
      mem_mul_nz_v_q  <= 1'b0;
      ex_i08_oob_q    <= 1'b0;
      ex_i08_defer_q  <= 1'b0;
      ex_div_trap_q   <= 1'b0;
      ex_i08_pc_q     <= RESET_PC;
      ex_i08_tval_q   <= 64'd0;
    end else begin
      if (np_ex_guest_alu_c && ex_i08_swap_c && (ex_p1_nz_mask_c != 4'd0)) begin
        mem_nzcv_mask_q <= ex_p1_nz_mask_c;
        mem_nzcv_val_q  <= ex_p1_nz_val_c;
      end else if (np_ex_guest_alu_c && !ex_i08_oob_c && !ex_i08_defer_q && !ex_i08_oob_q && !ex_div_trap_c && !ex_div_trap_q && (ex_comb_nz_mask_c != 4'd0)) begin
        mem_nzcv_mask_q <= ex_comb_nz_mask_c;
        mem_nzcv_val_q  <= ex_comb_nz_val_c;
      end else begin
        mem_nzcv_mask_q <= 4'd0;
      end
      mem_mul_nz_v_q <= np_ex_guest_alu_c && ex_pred_pass_c && ex_q.is_mul && (ex_q.wr_nzcv != 3'd0);

      if (ex_i08_oob_c) begin
        // Opt 3 T2-SWAP: allow older Pipe-1 (op0) 1 cycle to reach WB while holding faulting op1_pc/tval!
        ex_i08_defer_q <= ex_i08_swap_c;
        ex_i08_oob_q   <= !ex_i08_swap_c;
        ex_div_trap_q  <= 1'b0;
        ex_i08_pc_q    <= ex_q.pc;
        ex_i08_tval_q  <= ex_i08_eff_c + {32'd0, ex_q.imm[31:0]};
      end else if (ex_i08_defer_q) begin
        if (!np_stall_mem_i) begin
          ex_i08_defer_q <= 1'b0;
          ex_i08_oob_q   <= 1'b1;
        end
        ex_div_trap_q <= 1'b0;
      end else if (ex_div_trap_c) begin
        ex_i08_oob_q  <= 1'b0;
        ex_div_trap_q <= 1'b1;
        ex_i08_pc_q   <= ex_q.pc;
      end else begin
        ex_i08_oob_q  <= 1'b0;
        ex_div_trap_q <= 1'b0;
      end
    end
  end

  assign ex_nzcv_mask_o   = mem_nzcv_mask_q;
  assign ex_nzcv_val_o    = mem_nzcv_val_q;
  assign ex_tos_fwd_dat_o = 32'd0;
  assign mem_mul_nz_o     = {mem_mul_nz_v_q, np_mul_res_o[31], (np_mul_res_o[31:0] == 32'd0)};

  // Disaggregated Scalar FPU Dispatch Triggers & Scoreboard Mask (Zero OoO!)
  wire ex_p0_fp_any_c  = ex_q.is_fp_ld || ex_q.is_fp_st || ex_q.is_fp_alu || ex_q.is_fp_ds;
`ifdef GOWIN_FPGA_FIT
  wire ex_p1_fp_fire_c = 1'b0;
  assign ex_sca0_fire_o    = np_ex_native_fire_c && ex_q.is_fp_alu;
  assign ex_sca1_fire_o    = 1'b0;
  assign ex_scad_fire_o    = np_ex_native_fire_c && ex_q.is_fp_ds;
  assign ex_fp_ld_fire_o   = np_ex_native_fire_c && ex_q.is_fp_ld;
  assign ex_fp_st_fire_o   = np_ex_native_fire_c && ex_q.is_fp_st;
  assign ex_fp_dual2_o     = 1'b0;
  assign ex_fp_dual_mix_o  = 1'b0;
`else
  wire ex_p1_fp_fire_c = np_ex_native_fire_c && ex_q.p1_valid && ex_q.p1_is_fp && !np_ex_mispred_c;
  assign ex_sca0_fire_o    = np_ex_native_fire_c && ex_q.is_fp_alu;
  assign ex_sca1_fire_o    = ex_p1_fp_fire_c;
  assign ex_scad_fire_o    = np_ex_native_fire_c && ex_q.is_fp_ds;
  assign ex_fp_ld_fire_o   = np_ex_native_fire_c && ex_q.is_fp_ld;
  assign ex_fp_st_fire_o   = np_ex_native_fire_c && ex_q.is_fp_st;
  assign ex_fp_dual2_o     = np_ex_native_fire_c && ex_q.p1_valid && !np_ex_mispred_c &&
                             (ex_q.is_fp_alu || ex_q.is_fp_ds) && ex_q.p1_is_fp;
  assign ex_fp_dual_mix_o  = np_ex_native_fire_c && ex_q.p1_valid && !np_ex_mispred_c &&
                             ((ex_p0_fp_any_c && !ex_q.p1_is_fp) ||
                              (!ex_q.is_fp_alu && !ex_q.is_fp_ds && ex_q.p1_is_fp));
`endif

  always_comb begin : comb_ex_fp_wr_mask
    ex_fp_wr_mask_o = 32'd0;
    if (in_npipe_i && ex_q.valid && !ex_q.from_guest) begin
      if (ex_q.is_fp_ld || ex_q.is_fp_ds || (ex_q.is_fp_alu && ex_q.fp_dst_fp)) begin
        ex_fp_wr_mask_o[ex_q.fp_rd] = 1'b1;
      end
      if (ex_q.p1_valid && ex_q.p1_is_fp) begin
        ex_fp_wr_mask_o[ex_q.p1_fp_rd] = 1'b1;
      end
    end
  end

  assign ex_fp_op_o         = ex_q.fp_op;
  assign ex_fp_sfmt_o       = ex_q.fp_src_fmt;
  assign ex_fp_dfmt_o       = ex_q.fp_dst_fmt;
  assign ex_fp_rm_o         = ex_q.fp_rm;
  assign ex_fp_rd_o         = ex_q.fp_rd;
  assign ex_fp_rs1_o        = ex_q.fp_rs1;
  assign ex_fp_rs2_o        = ex_q.fp_rs2;
  assign ex_fp_rs3_o        = ex_q.fp_rs3;
  assign ex_fp_dst_fp_o     = ex_q.fp_dst_fp;
  assign ex_fp_mod_fs_o     = ex_q.fp_mod_fs;
  assign ex_fp_cvt_is64_o   = ex_q.fp_cvt_is64;
  assign ex_fp_cvt_signed_o = ex_q.fp_cvt_signed;
  assign ex_fp_ds_sqrt_o    = ex_q.fp_ds_sqrt;
  assign ex_fp_int_a_o      = np_rs1_nol0_fwd_i;
  assign ex_p1_fp_op_o      = ex_q.p1_fp_op;
  assign ex_p1_fp_fmt_o     = ex_q.p1_fp_fmt;
  assign ex_p1_fp_rm_o      = ex_q.p1_fp_rm;
  assign ex_p1_fp_rd_o      = ex_q.p1_fp_rd;
  assign ex_p1_fp_rs1_o     = ex_q.p1_fp_rs1;
  assign ex_p1_fp_rs2_o     = ex_q.p1_fp_rs2;
  assign ex_p1_fp_rs3_o     = ex_q.p1_fp_rs3;

  always_comb begin : comb_ex_to_mem
    ex_to_mem_o                 = '0;
    ex_to_mem_o.valid           = ex_q.valid && !ex_md_stall_c && !ex_div_trap_c && !ex_div_trap_q &&
                                  ((!ex_i08_oob_c && !ex_i08_defer_q && !ex_i08_oob_q) || ex_i08_swap_c);
    ex_to_mem_o.is_mul          = ex_i08_swap_c ? 1'b0 : ex_q.is_mul;
    ex_to_mem_o.l0_probed       = ex_i08_swap_c ? 1'b0 : ex_l0_launched_i;
    ex_to_mem_o.l0_hit          = ex_i08_swap_c ? 1'b0 : (ex_l0_launched_i && ex_l0_hit_i);
    ex_to_mem_o.pc              = ex_q.pc;
    ex_to_mem_o.alu_res         = ex_fin_res_c;
    ex_to_mem_o.agu_addr        = np_agu_addr_c;
    ex_to_mem_o.st_data         = ex_q.is_fp_st ? {32'd0, ex_fp_st_data_i}
                                : (ex_q.from_guest && ex_q.is_linmem && ex_q.cmp_imm_swap) ? {32'd0, ex_q.imm[63:32]}
                                : np_rs2_fwd_i;
    ex_to_mem_o.st_sel          = size_to_wstrb8(ex_q.mem_size, np_agu_addr_c[2:0]);
    ex_to_mem_o.is_load         = ex_i08_swap_c ? 1'b0 : (ex_q.mem_kind == mosaic_pkg::MEM_LOAD);
    ex_to_mem_o.is_store        = ex_i08_swap_c ? 1'b0 : (ex_q.mem_kind == mosaic_pkg::MEM_STORE);
    ex_to_mem_o.is_fp_ld        = ex_i08_swap_c ? 1'b0 : ex_q.is_fp_ld;
    ex_to_mem_o.fp_is_h         = ex_q.fp_is_h;
    ex_to_mem_o.mem_size        = ex_q.mem_size;
    ex_to_mem_o.mem_signed      = ex_q.mem_signed;
    ex_to_mem_o.reg_write       = ex_i08_swap_c ? 1'b0 : (ex_q.reg_write && ex_pred_pass_c);
    ex_to_mem_o.rd_bank         = ex_q.rd_bank;
    ex_to_mem_o.rd              = ex_q.rd;
    // Unified Native + Guest Sidecar Pipe-1 Retire Payload (0 I08 dependency; Opt 5 inline branch-guard!)
`ifdef GOWIN_FPGA_FIT
    ex_to_mem_o.p1_valid           = 1'b0;
    ex_to_mem_o.p1_reg_write       = 1'b0;
    ex_to_mem_o.p1_rd_bank         = 4'd0;
    ex_to_mem_o.p1_rd              = 5'd0;
    ex_to_mem_o.p1_alu_res         = 64'd0;
    ex_to_mem_o.p1_guest_commit    = 1'b0;
    ex_to_mem_o.p1_guest_extra_ret = 2'd0;
`else
    ex_to_mem_o.p1_valid        = ex_q.valid && !ex_md_stall_c && !ex_i08_defer_q && !ex_i08_oob_q && !ex_div_trap_c && !ex_div_trap_q && ex_q.p1_valid &&
                                  (ex_q.from_guest ? ex_p1_guard_ok_c : !np_ex_mispred_c);
    ex_to_mem_o.p1_reg_write    = ex_q.p1_reg_write && ex_pred_pass_c;
    ex_to_mem_o.p1_rd_bank      = ex_q.p1_rd_bank;
    ex_to_mem_o.p1_rd           = ex_q.p1_rd;
    ex_to_mem_o.p1_alu_res         = p1_fin_res_c;
    ex_to_mem_o.p1_guest_commit    = ex_q.from_guest && ex_q.p1_guest_commit;
    ex_to_mem_o.p1_guest_extra_ret = ex_q.from_guest ? ex_q.p1_guest_extra_ret : 2'd0;
`endif
    ex_to_mem_o.from_guest         = ex_q.from_guest;
    ex_to_mem_o.zext32             = ex_q.zext32;
    ex_to_mem_o.guest_commit       = ex_i08_swap_c ? 1'b0 : ex_q.guest_commit;
    ex_to_mem_o.guest_commit2      = ex_i08_swap_c ? 1'b0 : ex_q.guest_commit2;
    ex_to_mem_o.guest_commit3      = ex_i08_swap_c ? 1'b0 : ex_q.guest_commit3;
    ex_to_mem_o.guest_extra_ret    = (ex_q.from_guest && !ex_i08_swap_c) ? ex_q.guest_extra_ret : 3'd0;
    ex_to_mem_o.cap_kind           = (ex_q.from_guest && !ex_i08_swap_c) ? ex_q.cap_kind : 2'd0;
    ex_to_mem_o.p0_is_younger_swap = ex_q.from_guest && ex_q.p0_is_younger_swap && !ex_i08_swap_c;
  end

  // =========================================================================
  // 6. Canonical Slow-Path Branch Target + Registered Slow-Path Output Stage
  //    (Physically severs `u_shared_alu -> u_cpu/rf_wb_data_q` `-6.75ns` path!)
  // =========================================================================
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] btgt_link_w;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] slow_btgt_target_w;
  logic        slow_btgt_taken_w;

  mosaic_branch_target #(.XLEN(64)) u_br_tgt (
      .pc           (slow_dec_i.is_jalr ? slow_rs1_i : slow_pc_i),
      .insn_len     (slow_is_rvc_i ? 3'd2 : 3'd4),
      .imm          (slow_eff_imm_c),
      .is_branch    (slow_dec_i.is_branch),
      .is_jal       (slow_dec_i.is_jal),
      .is_jalr      (slow_dec_i.is_jalr),
      .branch_taken (br_taken_w),
      .link         (btgt_link_w),
      .target       (slow_btgt_target_w),
      .is_taken     (slow_btgt_taken_w)
  );

  logic [63:0] slow_alu_res_q, slow_btgt_target_q;
  logic        slow_br_taken_q, slow_btgt_taken_q;

  // Resetless slow-path write-before-read capture registers (removes 130 FFs from rst_i!)
  always_ff @(posedge clk_i) begin : ff_slow_exec_out
    if (slow_exec_cap_i) begin
      slow_alu_res_q     <= shared_alu_res_w;
      slow_br_taken_q    <= br_taken_w;
      slow_btgt_taken_q  <= slow_btgt_taken_w;
      slow_btgt_target_q <= slow_btgt_target_w;
    end
  end

  assign slow_alu_res_o     = slow_alu_res_q;
  assign slow_br_taken_o    = slow_br_taken_q;
  assign slow_btgt_taken_o  = slow_btgt_taken_q;
  assign slow_btgt_target_o = slow_btgt_target_q;

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_ex_ok_w = &{1'b0, shared_alu_zero_w, p1_alu_zero_w, p1_fin_res_c, btgt_link_w, slow_dec_i,
                          p1_fast_nzcv_c, ex_p0_fp_any_c, ex_p1_fp_fire_c, g_ff_alu32_c,
`ifdef GOWIN_FPGA_FIT
                          np_ex_guest_alu_c, ex_fused_nzcv_c, fe_spec_br_tgt_i, fe_spec_force_mispred_i,
                          ex_p1_nz_mask_c, ex_p1_nz_val_c, g_ex_squash_c, g_ex_br_ok_c, ex_p1_guard_ok_c,
`endif
                          ex_q.fp_src1_fp, ex_q.fp_src2_fp, ex_q.fp_src3_fp,
                          ex_q.p1_fp_src2_fp, ex_q.p1_fp_src3_fp, ex_q};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mcu_ex_stage

`default_nettype wire
`endif // MCU_EX_STAGE_SV_
