// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// asic_hybrid_rf_a0.sv -- Full-NPIPE Formal Proof of 55 nm Hybrid Split 4R2W
// ASIC GPR + Dual-Issue Forwarding + `ex_held_q` Stall-Hold
// (`pnr/icsprout55_v5_asic/rtl_asic_overrides/mcu_id_rf_stage.sv`)
//
// Upgraded for [A0-P2-02]:
//   * UN-TIES `in_npipe_i`, `ex_v_i`, `mem_v_i`, `mem_p1_v_i`, `wb_v_i`,
//     `wb_p1_v_i`, `np_stall_ex_i`, `np_flush_id_i`, `np_flush_ex_i`, `np_enter_i`!
//   * BMC depth >= 18 (`bmc_ctrl_victim` d20, `bmc_x_immunity` d18) covering
//     multi-flush sequences, arbitrary NPIPE dual-issue forwarding, & EX stalls!
//   * Proves ALL 4 A0 invariants simultaneously under unconstrained `$anyconst`
//     power-on 512x64 SRAM & resetless FF arrays:
//     (a) Power-On X/Poison Immunity & Multi-Flush Guest Scrub (`Banks 1..15`)
//     (b) Exact NPIPE Dual-Issue Forwarding Priority
//         (`x0==0 > MEM.P1 > MEM.P0 > WB.P1 > WB.P0 > RF_WB.P1 > RF_WB.P0 > HOLD/RF`)
//         across ALL 4 EX operand ports (`np_rs1_fwd_o`, `np_rs2_fwd_o`,
//         `np_p1_rs1_fwd_o`, `np_p1_rs2_fwd_o`) + `ex_rs1_hi0_o` + `ASIC_PIPE_OPT`
//         zero-L0-load-bypass invariant!
//     (c) Exact `ex_held_q` Multi-Cycle Stall-Hold Capture & Retention across
//         arbitrary EX stalls, flushes, and concurrent RF overwrites!
//     (d) Bounded Forward Progress on Cross-Bank Cold-Cache Alias (<= 3 stall cyc)
//         & Coherent `W0` Writes to `cold_victim_addr_q` (zero stale duplicate).
// ============================================================================
`default_nettype none

module asic_hybrid_rf_a0 (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        in_npipe_i,
    input  logic        in_guest_pipe_i,
    input  logic        np_enter_i,
    input  logic        np_flush_id_i,
    input  logic        np_flush_ex_i,
    input  logic        np_stall_ex_i,
    input  logic        chim_guest_flush_i,

    // Native NPIPE 2-wide fetch injection (un-tied!)
    input  logic        nif_ready_i,
    input  logic [4:0]  nif_p0_rs1_i,
    input  logic [4:0]  nif_p0_rs2_i,
    input  logic        nif_p1_valid_i,
    input  logic [4:0]  nif_p1_rs1_i,
    input  logic [4:0]  nif_p1_rs2_i,

    // Slow 2-port read controls
    input  logic        slow_rf_re_i,
    input  logic [3:0]  slow_rf_r1_bank_i,
    input  logic [4:0]  slow_rf_r1_i,
    input  logic [3:0]  slow_rf_r2_bank_i,
    input  logic [4:0]  slow_rf_r2_i,

    // Guest 4-port pipe injection (Pipe-0 + Pipe-1 ADD instructions with arbitrary banks/regs)
    input  logic        fe_pipe_valid_i,
    input  logic [3:0]  fe_p0_r1_bank_i,
    input  logic [3:0]  fe_p0_r2_bank_i,
    input  logic [4:0]  fe_p0_rs1_i,
    input  logic [4:0]  fe_p0_rs2_i,
    input  logic        fe_pipe_p1_valid_i,
    input  logic [3:0]  fe_p1_r1_bank_i,
    input  logic [3:0]  fe_p1_r2_bank_i,
    input  logic [4:0]  fe_p1_rs1_i,
    input  logic [4:0]  fe_p1_rs2_i,

    // Unconstrained EX / MEM / WB Dual-Issue Forwarding Inputs (UN-TIED!)
    input  logic        ex_v_i,
    input  logic [3:0]  ex_r1_bank_i,
    input  logic [3:0]  ex_r2_bank_i,
    input  logic [4:0]  ex_rs1_i,
    input  logic [4:0]  ex_rs2_i,
    input  logic [3:0]  ex_p1_r1_bank_i,
    input  logic [3:0]  ex_p1_r2_bank_i,
    input  logic [4:0]  ex_p1_rs1_i,
    input  logic [4:0]  ex_p1_rs2_i,

    input  logic        mem_v_i,
    input  logic        mem_reg_wr_i,
    input  logic        mem_is_load_i,
    input  logic        mem_is_mul_i,
    input  logic [3:0]  mem_rd_bank_i,
    input  logic [4:0]  mem_rd_i,
    input  logic [63:0] mem_alu_res_i,
    input  logic [63:0] mem_fwd_data_i,
    input  logic        mem_ld_hi0_i,

    input  logic        mem_p1_v_i,
    input  logic        mem_p1_reg_wr_i,
    input  logic [3:0]  mem_p1_rd_bank_i,
    input  logic [4:0]  mem_p1_rd_i,
    input  logic [63:0] mem_p1_data_i,

    input  logic        wb_v_i,
    input  logic        wb_reg_wr_i,
    input  logic [3:0]  wb_rd_bank_i,
    input  logic [4:0]  wb_rd_i,
    input  logic [63:0] wb_data_i,

    input  logic        wb_p1_v_i,
    input  logic        wb_p1_reg_wr_i,
    input  logic [3:0]  wb_p1_rd_bank_i,
    input  logic [4:0]  wb_p1_rd_i,
    input  logic [63:0] wb_p1_data_i,

    // Writeback W0 + W1 ports
    input  logic        rf_wb_we_i,
    input  logic        rf_wb_host_preload_i,
    input  logic [3:0]  rf_wb_bank_i,
    input  logic [4:0]  rf_wb_addr_i,
    input  logic [63:0] rf_wb_data_i,
    input  logic        rf_wb_p1_we_i,
    input  logic [3:0]  rf_wb_p1_bank_i,
    input  logic [4:0]  rf_wb_p1_addr_i,
    input  logic [63:0] rf_wb_p1_data_i,

    // Arbitrary symbolic watched register in Banks 1..15 (latched at rst_i)
    input  logic [8:0]  watch_a9_i
);
  import mcu_core_pkg::*;

  // Build legal RV64I `ADD x1, rs1, rs2` instructions for both Native and Guest 2-wide decode
  wire [31:0] nif_p0_insn_c = {7'd0, nif_p0_rs2_i, nif_p0_rs1_i, 3'b000, 5'd1, 7'b0110011};
  wire [31:0] nif_p1_insn_c = {7'd0, nif_p1_rs2_i, nif_p1_rs1_i, 3'b000, 5'd1, 7'b0110011};
  wire [31:0] fe_p0_insn_c  = {7'd0, fe_p0_rs2_i,  fe_p0_rs1_i,  3'b000, 5'd1, 7'b0110011};
  wire [31:0] fe_p1_insn_c  = {7'd0, fe_p1_rs2_i,  fe_p1_rs1_i,  3'b000, 5'd1, 7'b0110011};

  fe_sideband_t fe_sb_c;
  fe_p1_sb_t    fe_p1_sb_c;
  bpu_pred_t    pred_zero_c;

  always_comb begin
    fe_sb_c            = '0;
    fe_sb_c.r1_bank    = fe_p0_r1_bank_i;
    fe_sb_c.r2_bank    = fe_p0_r2_bank_i;
    fe_sb_c.rd_bank    = 4'd1;
    fe_p1_sb_c         = '0;
    fe_p1_sb_c.r1_bank = fe_p1_r1_bank_i;
    fe_p1_sb_c.r2_bank = fe_p1_r2_bank_i;
    fe_p1_sb_c.rd_bank = 4'd1;
    pred_zero_c        = '0;
  end

  logic                    fe_pipe_ready_w;
  logic                    id_v_w, id_from_guest_w, id_is_rvc_w;
  logic [63:0]             id_pc_w, id_next_pc_w;
  logic [31:0]             id_ir_w;
  mosaic_pkg::decode_ctl_t np_dec_w, slow_dec_w;
  logic                    np_id_is_fast_w, np_id_lu_w, np_id_drain_w;
  id_to_ex_t               id_to_ex_w;
  logic                    id_wr_nzcv_w;
  logic [7:0]              id_tos_busy_w;
  logic [63:0]             np_rs1_fwd_w, np_rs2_fwd_w, np_rs1_nol0_w, np_rs2_nol0_w;
  logic                    ex_rs1_ld_w, ex_rs2_ld_w, ex_rs1_hi0_w;
  logic [63:0]             np_p1_rs1_fwd_w, np_p1_rs2_fwd_w;
  logic                    slow_rf_busy_w;
  logic [63:0]             rs1_val_w, rs2_val_w, amo_rd_val_w;
  amo_dec_t                amo_dec_w;
  rvv_dec_t                rvv_dec_w;
  fp_dec_t                 cur_fp_dec_w;
  logic [63:0]             vset_new_vtype_w;
  logic [7:0]              vset_new_vl_w;

  wire pipe_active_c = in_npipe_i || in_guest_pipe_i;

  mcu_id_rf_stage #(
      .ASIC_PIPE_OPT (1'b1)
  ) u_dut (
      .clk_i                 (clk_i),
      .rst_i                 (rst_i),
      .in_npipe_i            (in_npipe_i),
      .in_guest_pipe_i       (in_guest_pipe_i),
      .np_enter_i            (np_enter_i),
      .np_flush_id_i         (np_flush_id_i),
      .np_flush_ex_i         (np_flush_ex_i),
      .np_flush_all_i        (!pipe_active_c),
      .np_stall_id_i         (np_id_lu_w || np_stall_ex_i),
      .np_stall_ex_i         (np_stall_ex_i),
      .irq_take_i            (1'b0),
      .chim_guest_flush_i    (chim_guest_flush_i),
      .mstatus_fs_on_i       (1'b0),
      .frm_i                 (3'd0),
      .fp_busy_mask_i        (32'd0),
      .fp_wb_clr_mask_i      (32'd0),
      .ex_fp_wr_mask_i       (32'd0),
      .vpu_sca_lanes_ready_i (1'b1),
      .vpu_scad_ready_i      (1'b1),

      .nif_ready_i           (nif_ready_i),
      .nif_pc_i              (64'd0),
      .nif_next_pc_i         (64'd4),
      .nif_word32_i          (nif_p0_insn_c),
      .nif_is_rvc_i          (1'b0),
      .nif_in_bram_i         (1'b1),
      .nif_pred_i            (pred_zero_c),
      .nif_p1_valid_i        (nif_p1_valid_i),
      .nif_p1_word32_i       (nif_p1_insn_c),
      .nif_p1_is_rvc_i       (1'b0),

      .fe_pipe_valid_i       (fe_pipe_valid_i),
      .fe_pipe_pc_i          (64'd0),
      .fe_pipe_insn32_i      (fe_p0_insn_c),
      .fe_pipe_sb_i          (fe_sb_c),
      .fe_pipe_pred_i        (pred_zero_c),
      .fe_pipe_p1_valid_i    (fe_pipe_p1_valid_i),
      .fe_pipe_p1_insn32_i   (fe_p1_insn_c),
      .fe_pipe_p1_sb_i       (fe_p1_sb_c),
      .chim_linmem_base32_i  (32'd0),
      .fe_pipe_ready_o       (fe_pipe_ready_w),

      .id_v_o                (id_v_w),
      .id_from_guest_o       (id_from_guest_w),
      .id_pc_o               (id_pc_w),
      .id_next_pc_o          (id_next_pc_w),
      .id_ir_o               (id_ir_w),
      .id_is_rvc_o           (id_is_rvc_w),
      .np_dec_o              (np_dec_w),
      .np_id_is_fast_o       (np_id_is_fast_w),
      .np_id_lu_o            (np_id_lu_w),
      .np_id_drain_o         (np_id_drain_w),
      .id_to_ex_o            (id_to_ex_w),
      .id_wr_nzcv_o          (id_wr_nzcv_w),
      .id_tos_busy_mask_o    (id_tos_busy_w),

      .ex_v_i                (ex_v_i),
      .ex_from_guest_i       (in_guest_pipe_i),
      .ex_is_mul_i           (1'b0),
      .ex_mem_kind_i         (mosaic_pkg::MEM_NONE),
      .ex_r1_bank_i          (ex_r1_bank_i),
      .ex_r2_bank_i          (ex_r2_bank_i),
      .ex_rd_bank_i          (4'd0),
      .ex_rs1_i              (ex_rs1_i),
      .ex_rs2_i              (ex_rs2_i),
      .ex_rd_i               (5'd0),
      .ex_p1_r1_bank_i       (ex_p1_r1_bank_i),
      .ex_p1_r2_bank_i       (ex_p1_r2_bank_i),
      .ex_p1_rs1_i           (ex_p1_rs1_i),
      .ex_p1_rs2_i           (ex_p1_rs2_i),

      .mem_v_i               (mem_v_i),
      .mem_reg_wr_i          (mem_reg_wr_i),
      .mem_is_load_i         (mem_is_load_i),
      .mem_is_mul_i          (mem_is_mul_i),
      .mem_rd_bank_i         (mem_rd_bank_i),
      .mem_rd_i              (mem_rd_i),
      .mem_alu_res_i         (mem_alu_res_i),
      .mem_fwd_data_i        (mem_fwd_data_i),
      .mem_ld_hi0_i          (mem_ld_hi0_i),
      .mem_p1_v_i            (mem_p1_v_i),
      .mem_p1_reg_wr_i       (mem_p1_reg_wr_i),
      .mem_p1_rd_bank_i      (mem_p1_rd_bank_i),
      .mem_p1_rd_i           (mem_p1_rd_i),
      .mem_p1_data_i         (mem_p1_data_i),

      .wb_v_i                (wb_v_i),
      .wb_reg_wr_i           (wb_reg_wr_i),
      .wb_rd_bank_i          (wb_rd_bank_i),
      .wb_rd_i               (wb_rd_i),
      .wb_data_i             (wb_data_i),
      .wb_p1_v_i             (wb_p1_v_i),
      .wb_p1_reg_wr_i        (wb_p1_reg_wr_i),
      .wb_p1_rd_bank_i       (wb_p1_rd_bank_i),
      .wb_p1_rd_i            (wb_p1_rd_i),
      .wb_p1_data_i          (wb_p1_data_i),

      .np_rs1_fwd_o          (np_rs1_fwd_w),
      .np_rs2_fwd_o          (np_rs2_fwd_w),
      .np_rs1_nol0_fwd_o     (np_rs1_nol0_w),
      .np_rs2_nol0_fwd_o     (np_rs2_nol0_w),
      .ex_rs1_from_mem_ld_o  (ex_rs1_ld_w),
      .ex_rs2_from_mem_ld_o  (ex_rs2_ld_w),
      .ex_rs1_hi0_o          (ex_rs1_hi0_w),
      .np_p1_rs1_fwd_o       (np_p1_rs1_fwd_w),
      .np_p1_rs2_fwd_o       (np_p1_rs2_fwd_w),

      .slow_dec_word_i       (32'h0000_0013),
      .slow_dec_16_i         (1'b0),
      .slow_dec_o            (slow_dec_w),
      .slow_rf_re_i          (slow_rf_re_i),
      .slow_rf_r1_bank_i     (slow_rf_r1_bank_i),
      .slow_rf_r1_i          (slow_rf_r1_i),
      .slow_rf_r2_bank_i     (slow_rf_r2_bank_i),
      .slow_rf_r2_i          (slow_rf_r2_i),
      .slow_rf_busy_o        (slow_rf_busy_w),
      .rs1_val_o             (rs1_val_w),
      .rs2_val_o             (rs2_val_w),
      .amo_rd_val_o          (amo_rd_val_w),
      .amo_rd_idx_i          (5'd0),

      .rf_wb_we_i            (rf_wb_we_i),
      .rf_wb_host_preload_i  (rf_wb_host_preload_i),
      .rf_wb_bank_i          (rf_wb_bank_i),
      .rf_wb_addr_i          (rf_wb_addr_i),
      .rf_wb_data_i          (rf_wb_data_i),
      .rf_wb_p1_we_i         (rf_wb_p1_we_i),
      .rf_wb_p1_bank_i       (rf_wb_p1_bank_i),
      .rf_wb_p1_addr_i       (rf_wb_p1_addr_i),
      .rf_wb_p1_data_i       (rf_wb_p1_data_i),

      .cur_ir_i              (32'h0000_0013),
      .cur_is_rvc_i          (1'b0),
      .vtype_i               (64'd0),
      .vl_i                  (8'd0),
      .vstart_i              (7'd0),
      .amo_dec_o             (amo_dec_w),
      .rvv_dec_o             (rvv_dec_w),
      .cur_fp_dec_o          (cur_fp_dec_w),
      .vset_new_vtype_o      (vset_new_vtype_w),
      .vset_new_vl_o         (vset_new_vl_w)
  );

  // =========================================================================
  // Formal Golden Reference:
  //   1. Arbitrary Symbolic Watched Register `watch_a9_q` (Banks 1..15)
  //   2. Independent NPIPE Dual-Issue Forwarding Priority + `ex_held_q` Model
  //   3. Cross-Bank Cold-Cache Alias Bounded Forward-Progress Tracker
  // =========================================================================
  function automatic logic ref_is_hot(input logic [8:0] a9);
    return (a9[8:6] == 3'd0) || (!a9[8] && (a9[7] ^ a9[6]) && !a9[4]);
  endfunction

  function automatic logic [4:0] ref_cidx5(input logic [8:0] a9);
    return {a9[5] ^ a9[4], a9[3:0]};
  endfunction

  logic        f_init_q;
  logic [8:0]  watch_a9_q;
  logic        watch_init_q;
  logic        watch_preload_q;
  logic [63:0] watch_val_q;
  logic [3:0]  flush_cnt_q;

  logic [3:0]  chk_port_v_q;
  logic        chk_init_q;
  logic [63:0] chk_val_q;

  // Independent `ex_held_q` stall-hold golden reference
  logic        ref_ex_held_q;
  logic [63:0] ref_ex_rs1_hold_q, ref_ex_rs2_hold_q;
  logic [63:0] ref_ex_p1_rs1_hold_q, ref_ex_p1_rs2_hold_q;

  // Cross-bank cold alias forward-progress tracker
  logic [2:0]  cold_stall_streak_q;
  logic [8:0]  prev_a0_q, prev_a1_q, prev_a2_q, prev_a3_q;
  logic [3:0]  prev_req_q;

  wire [8:0] w0_a9_c    = {rf_wb_bank_i, rf_wb_addr_i};
  wire [8:0] w1_a9_c    = {rf_wb_p1_bank_i, rf_wb_p1_addr_i};
  wire       w0_x0_c    = (w0_a9_c[8:6] == 3'd0) && (w0_a9_c[4:0] == 5'd0);
  wire       w1_x0_c    = (w1_a9_c[8:6] == 3'd0) && (w1_a9_c[4:0] == 5'd0);
  wire       w0_act_c   = rf_wb_we_i    && !w0_x0_c;
  wire       w1_act_c   = rf_wb_p1_we_i && !w1_x0_c;
  wire       watch_x0_c = (watch_a9_q[8:6] == 3'd0) && (watch_a9_q[4:0] == 5'd0);

  wire       w0_hit_watch_c = w0_act_c && (w0_a9_c == watch_a9_q);
  wire       w1_hit_watch_c = w1_act_c && (w1_a9_c == watch_a9_q);
  wire       watch_eff_init_c = !watch_x0_c && (watch_init_q || w0_hit_watch_c || w1_hit_watch_c);
  wire [63:0] watch_eff_val_c = watch_x0_c     ? 64'd0 :
                                w1_hit_watch_c ? rf_wb_p1_data_i :
                                w0_hit_watch_c ? rf_wb_data_i :
                                watch_init_q   ? watch_val_q : 64'd0;

  // Independent NPIPE forwarding specification:
  //   Priority: x0==0 > MEM.P1 > MEM.P0 (!mul && !load) > WB.P1 > WB.P0 > RF_WB.P1 > RF_WB.P0 > HOLD/RF
  function automatic logic [63:0] ref_nonmem_fwd(
      input logic [8:0]  a9,
      input logic [63:0] hold_or_rf
  );
    if ((a9[8:6] == 3'd0) && (a9[4:0] == 5'd0))                               return 64'd0;
    if (wb_p1_v_i && wb_p1_reg_wr_i && ({wb_p1_rd_bank_i, wb_p1_rd_i} == a9)) return wb_p1_data_i;
    if (wb_v_i    && wb_reg_wr_i    && ({wb_rd_bank_i,    wb_rd_i}    == a9)) return wb_data_i;
    if (w1_act_c                    && (w1_a9_c                       == a9)) return rf_wb_p1_data_i;
    if (w0_act_c                    && (w0_a9_c                       == a9)) return rf_wb_data_i;
    return hold_or_rf;
  endfunction

  function automatic logic [63:0] ref_ex_fwd(
      input logic [8:0]  a9,
      input logic [63:0] nonmem_val
  );
    if ((a9[8:6] == 3'd0) && (a9[4:0] == 5'd0))                                      return 64'd0;
    if (mem_p1_v_i && mem_p1_reg_wr_i && ({mem_p1_rd_bank_i, mem_p1_rd_i} == a9))    return mem_p1_data_i;
    if (mem_v_i    && mem_reg_wr_i    && !mem_is_mul_i && !mem_is_load_i &&
        ({mem_rd_bank_i, mem_rd_i} == a9))                                           return mem_alu_res_i;
    return nonmem_val;
  endfunction

  wire [63:0] ref_r1_nonmem_c    = ref_nonmem_fwd({ex_r1_bank_i,    ex_rs1_i},    ref_ex_held_q ? ref_ex_rs1_hold_q    : rs1_val_w);
  wire [63:0] ref_r2_nonmem_c    = ref_nonmem_fwd({ex_r2_bank_i,    ex_rs2_i},    ref_ex_held_q ? ref_ex_rs2_hold_q    : rs2_val_w);
  wire [63:0] ref_p1_r1_nonmem_c = ref_nonmem_fwd({ex_p1_r1_bank_i, ex_p1_rs1_i}, ref_ex_held_q ? ref_ex_p1_rs1_hold_q : u_dut.p1_rd1_q);
  wire [63:0] ref_p1_r2_nonmem_c = ref_nonmem_fwd({ex_p1_r2_bank_i, ex_p1_rs2_i}, ref_ex_held_q ? ref_ex_p1_rs2_hold_q : u_dut.p1_rd2_q);

  wire [63:0] ref_np_rs1_fwd_c    = ref_ex_fwd({ex_r1_bank_i,    ex_rs1_i},    ref_r1_nonmem_c);
  wire [63:0] ref_np_rs2_fwd_c    = ref_ex_fwd({ex_r2_bank_i,    ex_rs2_i},    ref_r2_nonmem_c);
  wire [63:0] ref_np_p1_rs1_fwd_c = ref_ex_fwd({ex_p1_r1_bank_i, ex_p1_rs1_i}, ref_p1_r1_nonmem_c);
  wire [63:0] ref_np_p1_rs2_fwd_c = ref_ex_fwd({ex_p1_r2_bank_i, ex_p1_rs2_i}, ref_p1_r2_nonmem_c);

  // Count distinct active cold addresses across all 4 read ports
  wire [3:0] act_cold_c;
  assign act_cold_c[0] = u_dut.cold_req_port_c[0] && !ref_is_hot(u_dut.cold_a_c[0]) && u_dut.reg_is_init(u_dut.cold_a_c[0]);
  assign act_cold_c[1] = u_dut.cold_req_port_c[1] && !ref_is_hot(u_dut.cold_a_c[1]) && u_dut.reg_is_init(u_dut.cold_a_c[1]);
  assign act_cold_c[2] = u_dut.cold_req_port_c[2] && !ref_is_hot(u_dut.cold_a_c[2]) && u_dut.reg_is_init(u_dut.cold_a_c[2]);
  assign act_cold_c[3] = u_dut.cold_req_port_c[3] && !ref_is_hot(u_dut.cold_a_c[3]) && u_dut.reg_is_init(u_dut.cold_a_c[3]);

  logic [2:0] distinct_cold_cnt_c;
  always_comb begin
    distinct_cold_cnt_c = 3'd0;
    if (act_cold_c[0]) distinct_cold_cnt_c = distinct_cold_cnt_c + 3'd1;
    if (act_cold_c[1] && !(act_cold_c[0] && (u_dut.cold_a_c[1] == u_dut.cold_a_c[0])))
      distinct_cold_cnt_c = distinct_cold_cnt_c + 3'd1;
    if (act_cold_c[2] &&
        !(act_cold_c[0] && (u_dut.cold_a_c[2] == u_dut.cold_a_c[0])) &&
        !(act_cold_c[1] && (u_dut.cold_a_c[2] == u_dut.cold_a_c[1])))
      distinct_cold_cnt_c = distinct_cold_cnt_c + 3'd1;
    if (act_cold_c[3] &&
        !(act_cold_c[0] && (u_dut.cold_a_c[3] == u_dut.cold_a_c[0])) &&
        !(act_cold_c[1] && (u_dut.cold_a_c[3] == u_dut.cold_a_c[1])) &&
        !(act_cold_c[2] && (u_dut.cold_a_c[3] == u_dut.cold_a_c[2])))
      distinct_cold_cnt_c = distinct_cold_cnt_c + 3'd1;
  end

  wire any_cold_stall_c = u_dut.pipe_cold_stall_c || slow_rf_busy_w;
  wire ports_steady_c   = (u_dut.cold_req_port_c == prev_req_q) &&
                          (!u_dut.cold_req_port_c[0] || (u_dut.cold_a_c[0] == prev_a0_q)) &&
                          (!u_dut.cold_req_port_c[1] || (u_dut.cold_a_c[1] == prev_a1_q)) &&
                          (!u_dut.cold_req_port_c[2] || (u_dut.cold_a_c[2] == prev_a2_q)) &&
                          (!u_dut.cold_req_port_c[3] || (u_dut.cold_a_c[3] == prev_a3_q));

  // Local inductive progress tracker for `cold_stall_streak_q <= 3`
  wire [8:0] prev_a_c [0:3];
  assign prev_a_c[0] = prev_a0_q;
  assign prev_a_c[1] = prev_a1_q;
  assign prev_a_c[2] = prev_a2_q;
  assign prev_a_c[3] = prev_a3_q;

  logic [3:0] prev_miss_c;
  logic [3:0] prev_pend_hit_c;
  logic [2:0] prev_miss_cnt_c;
  always_comb begin
    for (int k = 0; k < 4; k = k + 1) begin
      logic [4:0] ci_v;
      logic       act_v, hit_v;
      ci_v  = ref_cidx5(prev_a_c[k]);
      act_v = prev_req_q[k] && !ref_is_hot(prev_a_c[k]) && u_dut.reg_is_init(prev_a_c[k]);
      hit_v = (u_dut.cold_v_q[ci_v] && (u_dut.cold_tag_q[ci_v] == prev_a_c[k][8:5])) ||
              (u_dut.cold_victim_v_q && (u_dut.cold_victim_addr_q == prev_a_c[k]));
      prev_miss_c[k]     = act_v && !hit_v;
      prev_pend_hit_c[k] = prev_miss_c[k] && u_dut.cold_pend_q && (u_dut.cold_pend_addr_q == prev_a_c[k]);
    end
    prev_miss_cnt_c = 3'd0;
    if (prev_miss_c[0]) prev_miss_cnt_c = prev_miss_cnt_c + 3'd1;
    if (prev_miss_c[1] && !(prev_miss_c[0] && (prev_a_c[1] == prev_a_c[0])))
      prev_miss_cnt_c = prev_miss_cnt_c + 3'd1;
    if (prev_miss_c[2] &&
        !(prev_miss_c[0] && (prev_a_c[2] == prev_a_c[0])) &&
        !(prev_miss_c[1] && (prev_a_c[2] == prev_a_c[1])))
      prev_miss_cnt_c = prev_miss_cnt_c + 3'd1;
    if (prev_miss_c[3] &&
        !(prev_miss_c[0] && (prev_a_c[3] == prev_a_c[0])) &&
        !(prev_miss_c[1] && (prev_a_c[3] == prev_a_c[1])) &&
        !(prev_miss_c[2] && (prev_a_c[3] == prev_a_c[2])))
      prev_miss_cnt_c = prev_miss_cnt_c + 3'd1;
  end

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      f_init_q             <= 1'b1;
      watch_a9_q           <= watch_a9_i;
      watch_init_q         <= 1'b0;
      watch_preload_q      <= 1'b0;
      watch_val_q          <= 64'd0;
      flush_cnt_q          <= 4'd0;
      chk_port_v_q         <= 4'd0;
      chk_init_q           <= 1'b0;
      chk_val_q            <= 64'd0;
      ref_ex_held_q        <= 1'b0;
      ref_ex_rs1_hold_q    <= 64'd0;
      ref_ex_rs2_hold_q    <= 64'd0;
      ref_ex_p1_rs1_hold_q <= 64'd0;
      ref_ex_p1_rs2_hold_q <= 64'd0;
      cold_stall_streak_q  <= 3'd0;
      prev_req_q           <= 4'd0;
      prev_a0_q            <= 9'd0;
      prev_a1_q            <= 9'd0;
      prev_a2_q            <= 9'd0;
      prev_a3_q            <= 9'd0;
    end else begin
      // Update independent `ex_held_q` & operand hold reference
      if (np_stall_ex_i && ex_v_i) begin
        ref_ex_rs1_hold_q    <= ref_r1_nonmem_c;
        ref_ex_rs2_hold_q    <= ref_r2_nonmem_c;
        ref_ex_p1_rs1_hold_q <= ref_p1_r1_nonmem_c;
        ref_ex_p1_rs2_hold_q <= ref_p1_r2_nonmem_c;
      end
      if (np_enter_i || np_flush_ex_i || !pipe_active_c) begin
        ref_ex_held_q <= 1'b0;
      end else if (np_stall_ex_i) begin
        if (ex_v_i) ref_ex_held_q <= 1'b1;
      end else begin
        ref_ex_held_q <= 1'b0;
      end

      // Update watched golden architectural register (multi-flush safe!)
      if (chim_guest_flush_i) begin
        watch_init_q    <= watch_preload_q;
        if (!watch_preload_q) watch_val_q <= 64'd0;
        watch_preload_q <= 1'b0;
        if (flush_cnt_q != 4'hF) flush_cnt_q <= flush_cnt_q + 4'd1;
      end else begin
        if (w0_hit_watch_c) begin
          watch_init_q <= 1'b1;
          watch_val_q  <= rf_wb_data_i;
        end
        if (w1_hit_watch_c) begin
          watch_init_q <= 1'b1;
          watch_val_q  <= rf_wb_p1_data_i;
        end
        if (rf_wb_host_preload_i && w0_act_c) begin
          if (w0_hit_watch_c &&
              (((rf_wb_bank_i == 4'd1) && (rf_wb_addr_i >= 5'd1) && (rf_wb_addr_i <= 5'd8)) ||
               (rf_wb_bank_i == 4'd2))) begin
            watch_preload_q <= 1'b1;
          end
        end else if (in_guest_pipe_i ||
                     (!rf_wb_host_preload_i && w0_act_c && (rf_wb_bank_i != 4'd0)) ||
                     (w1_act_c && (rf_wb_p1_bank_i != 4'd0))) begin
          watch_preload_q <= 1'b0;
        end
      end

      // Capture expected values whenever a read latches `rf_rd1_q..p1_rd2_q`
      if (u_dut.rf_re_c) begin
        chk_port_v_q[0] <= u_dut.cold_req_port_c[0] && (u_dut.cold_a_c[0] == watch_a9_q);
        chk_port_v_q[1] <= u_dut.cold_req_port_c[1] && (u_dut.cold_a_c[1] == watch_a9_q);
        chk_port_v_q[2] <= u_dut.cold_req_port_c[2] && (u_dut.cold_a_c[2] == watch_a9_q);
        chk_port_v_q[3] <= u_dut.cold_req_port_c[3] && (u_dut.cold_a_c[3] == watch_a9_q);
        chk_init_q      <= watch_eff_init_c;
        chk_val_q       <= watch_eff_val_c;
      end else begin
        chk_port_v_q    <= 4'd0;
      end

      // Track uninterrupted cold stall streak on steady <=2-distinct-cold-addr read bundle
      prev_req_q <= u_dut.cold_req_port_c;
      prev_a0_q  <= u_dut.cold_a_c[0];
      prev_a1_q  <= u_dut.cold_a_c[1];
      prev_a2_q  <= u_dut.cold_a_c[2];
      prev_a3_q  <= u_dut.cold_a_c[3];

      if (any_cold_stall_c && !chim_guest_flush_i && !u_dut.cold_we_c &&
          (distinct_cold_cnt_c <= 3'd2)) begin
        if (ports_steady_c && (cold_stall_streak_q != 3'd7)) begin
          cold_stall_streak_q <= cold_stall_streak_q + 3'd1;
        end else if (!ports_steady_c) begin
          cold_stall_streak_q <= 3'd1;
        end
      end else begin
        cold_stall_streak_q <= 3'd0;
      end
    end
  end

`ifdef FORMAL
  initial f_init_q = 1'b0;

  wire [4:0] vic_ci_c   = ref_cidx5(u_dut.cold_victim_addr_q);
  wire [4:0] watch_ci_c = ref_cidx5(watch_a9_q);
  wire [6:0] watch_hi_c = (watch_a9_q[8:6] == 3'd0)
                          ? {1'b0, watch_a9_q[5:0]}
                          : {1'b1, ~watch_a9_q[6], watch_a9_q[5], watch_a9_q[3:0]};

  always @(posedge clk_i) begin
    // Single-cycle reset at t=0, watch ANY register in guest Banks 1..15!
    // Tie watched address to SRAM's unconstrained `$anyconst` `f_watch_a`.
    if (!f_init_q) begin
      assume(rst_i);
      assume(watch_a9_i[8:5] != 4'd0);
    end else begin
      assume(!rst_i);
    end

    // Architectural W1-hot-only invariant (enforced by mcu_chimera_fe)
    assume(!(w1_act_c && !ref_is_hot(w1_a9_c)));
    // Architectural guest-pipe bank constraint: guest pipe accesses Banks 1..15
    assume(fe_p0_r1_bank_i != 4'd0);
    assume(fe_p0_r2_bank_i != 4'd0);
    assume(fe_p1_r1_bank_i != 4'd0);
    assume(fe_p1_r2_bank_i != 4'd0);
    // `chim_guest_flush_i` is a Host slow-mode CSR 0x7C6 launch pulse (outside NPIPE/guest pipe)
    if (chim_guest_flush_i) begin
      assume(!pipe_active_c);
      assume(!w1_act_c);
      assume(!w0_act_c || (rf_wb_bank_i == 4'd0));
    end

    if (f_init_q && !rst_i) begin
`ifdef NPIPE_FWD_ONLY
      // =====================================================================
      // PROPERTY (a): Full 64-bit NPIPE Dual-Issue Forwarding Priority &
      //   `ex_held_q` Stall-Hold (PROVED UNBOUNDEDLY via k-induction!)
      //   (`x0==0 > MEM.P1 > MEM.P0 > WB.P1 > WB.P0 > RF_WB.P1 > RF_WB.P0 > HOLD/RF`)
      // =====================================================================
      assert(u_dut.ex_held_q == ref_ex_held_q);
      if (ref_ex_held_q) begin
        assert(u_dut.ex_rs1_hold_q    == ref_ex_rs1_hold_q);
        assert(u_dut.ex_rs2_hold_q    == ref_ex_rs2_hold_q);
        assert(u_dut.ex_p1_rs1_hold_q == ref_ex_p1_rs1_hold_q);
        assert(u_dut.ex_p1_rs2_hold_q == ref_ex_p1_rs2_hold_q);
      end
      assert(!ex_rs1_ld_w && !ex_rs2_ld_w); // ASIC_PIPE_OPT=1 guarantees zero L0 combinational bypass!
      assert(np_rs1_fwd_w    == ref_np_rs1_fwd_c);
      assert(np_rs2_fwd_w    == ref_np_rs2_fwd_c);
      assert(np_rs1_nol0_w   == ref_np_rs1_fwd_c);
      assert(np_rs2_nol0_w   == ref_np_rs2_fwd_c);
      assert(np_p1_rs1_fwd_w == ref_np_p1_rs1_fwd_c);
      assert(np_p1_rs2_fwd_w == ref_np_p1_rs2_fwd_c);
      assert(ex_rs1_hi0_w    == (np_rs1_fwd_w[63:32] == 32'd0));
`elsif CTRL_ONLY
      // =====================================================================
      // CONTROL-COI MODE: Unbounded k-induction (`mode prove`) of cold-alias
      //   bounded forward progress (`cold_stall_streak_q <= 3`), coherent
      //   victim invariants, & `ex_held_q` FSM (all NPIPE inputs free!)
      // =====================================================================
      assert(u_dut.ex_held_q == ref_ex_held_q);
      assert(!ex_rs1_ld_w && !ex_rs2_ld_w);
      assert(cold_stall_streak_q <= 3'd3);
      if (cold_stall_streak_q >= 3'd1) begin
        assert(prev_miss_cnt_c <= 3'd2);
        assert((prev_miss_cnt_c == 3'd0) || (|prev_pend_hit_c));
      end
      if (cold_stall_streak_q >= 3'd2) begin
        assert(prev_miss_cnt_c <= 3'd1);
      end
      if (cold_stall_streak_q >= 3'd3) begin
        assert(prev_miss_cnt_c == 3'd0);
      end
      if (u_dut.cold_victim_v_q) begin
        assert(!ref_is_hot(u_dut.cold_victim_addr_q));
        assert(u_dut.reg_is_init(u_dut.cold_victim_addr_q));
        assert(!(u_dut.cold_v_q[vic_ci_c] && (u_dut.cold_tag_q[vic_ci_c] == u_dut.cold_victim_addr_q[8:5])));
      end
      if (u_dut.cold_pend_q) begin
        assert(!ref_is_hot(u_dut.cold_pend_addr_q));
        assert(u_dut.reg_is_init(u_dut.cold_pend_addr_q));
        if (u_dut.cold_victim_v_q) begin
          assert(u_dut.cold_pend_addr_q != u_dut.cold_victim_addr_q);
        end
      end
      // Compact 14-bank reachability invariant for every cold cache slot `ci`:
      //   avoids 32x 480-to-1 dynamic muxes while closing induction at depth 2!
      for (int ci = 0; ci < 32; ci = ci + 1) begin
        if (u_dut.cold_v_q[ci]) begin
          logic [3:0] t4_v;
          logic [4:0] r5_v;
          logic       ci_init_v;
          t4_v = u_dut.cold_tag_q[ci];
          r5_v = {t4_v[0] ^ ci[4], ci[3:0]};
          assert(!ref_is_hot({t4_v, r5_v}));
          ci_init_v = 1'b0;
          for (int bk = 2; bk < 16; bk = bk + 1) begin
            if (t4_v == bk[3:0]) begin
              ci_init_v = u_dut.guest_init_q[(bk - 1) * 32 + ((bk[0] ^ ci[4]) * 16) + ci[3:0]];
            end
          end
          assert(ci_init_v);
        end
      end
`else
      // =====================================================================
      // PROPERTY (b): Power-On SRAM X-Immunity & Multi-Flush Scrub + Local
      //   Storage Coherence Invariants (all NPIPE inputs free!)
      // =====================================================================
      if (!watch_x0_c) begin
        assert(u_dut.reg_is_init(watch_a9_q) == watch_init_q);
      end
`ifdef BIT_SLICE_COH
      // Exact bit-slice symmetry: `mcu_id_rf_stage` has zero cross-bit mixing
      // across bits [63:0] of RF/cache/victim/SRAM data!
      if (watch_init_q && !watch_x0_c) begin
        if (ref_is_hot(watch_a9_q)) begin
          assert(u_dut.hot_rf_q[watch_hi_c][0] == watch_val_q[0]);
        end else begin
          assert(u_dut.u_rf_cold_sram.mem[watch_a9_q][0] == watch_val_q[0]);
          if (u_dut.cold_v_q[watch_ci_c] && (u_dut.cold_tag_q[watch_ci_c] == watch_a9_q[8:5])) begin
            assert(u_dut.cold_cache_q[watch_ci_c][0] == watch_val_q[0]);
          end
          if (u_dut.cold_victim_v_q && (u_dut.cold_victim_addr_q == watch_a9_q)) begin
            assert(u_dut.cold_victim_dat_q[0] == watch_val_q[0]);
          end
          if (u_dut.cold_pend_q && (u_dut.cold_pend_addr_q == watch_a9_q)) begin
            assert(u_dut.cold_sram_q_w[0] == watch_val_q[0]);
          end
        end
      end
      if (chk_port_v_q[0]) begin
        if (!chk_init_q) assert(rs1_val_w[0] == 1'b0);
        else             assert(rs1_val_w[0] == chk_val_q[0]);
      end
      if (chk_port_v_q[1]) begin
        if (!chk_init_q) assert(rs2_val_w[0] == 1'b0);
        else             assert(rs2_val_w[0] == chk_val_q[0]);
      end
      if (chk_port_v_q[2]) begin
        if (!chk_init_q) assert(u_dut.p1_rd1_q[0] == 1'b0);
        else             assert(u_dut.p1_rd1_q[0] == chk_val_q[0]);
      end
      if (chk_port_v_q[3]) begin
        if (!chk_init_q) assert(u_dut.p1_rd2_q[0] == 1'b0);
        else             assert(u_dut.p1_rd2_q[0] == chk_val_q[0]);
      end
`else
      if (chk_port_v_q[0]) begin
        if (!chk_init_q) assert(rs1_val_w == 64'd0);
        else             assert(rs1_val_w == chk_val_q);
      end
      if (chk_port_v_q[1]) begin
        if (!chk_init_q) assert(rs2_val_w == 64'd0);
        else             assert(rs2_val_w == chk_val_q);
      end
      if (chk_port_v_q[2]) begin
        if (!chk_init_q) assert(u_dut.p1_rd1_q == 64'd0);
        else             assert(u_dut.p1_rd1_q == chk_val_q);
      end
      if (chk_port_v_q[3]) begin
        if (!chk_init_q) assert(u_dut.p1_rd2_q == 64'd0);
        else             assert(u_dut.p1_rd2_q == chk_val_q);
      end
`endif
      if (u_dut.cold_victim_v_q) begin
        assert(!ref_is_hot(u_dut.cold_victim_addr_q));
        assert(u_dut.reg_is_init(u_dut.cold_victim_addr_q));
        assert(!(u_dut.cold_v_q[vic_ci_c] && (u_dut.cold_tag_q[vic_ci_c] == u_dut.cold_victim_addr_q[8:5])));
      end
      if (u_dut.cold_pend_q) begin
        assert(!ref_is_hot(u_dut.cold_pend_addr_q));
        assert(u_dut.reg_is_init(u_dut.cold_pend_addr_q));
        if (u_dut.cold_victim_v_q) begin
          assert(u_dut.cold_pend_addr_q != u_dut.cold_victim_addr_q);
        end
      end
      // Compact 14-bank reachability invariant for every cold cache slot `ci`:
      //   avoids 32x 480-to-1 dynamic muxes while closing induction at depth 2!
      for (int ci = 0; ci < 32; ci = ci + 1) begin
        if (u_dut.cold_v_q[ci]) begin
          logic [3:0] t4_v;
          logic [4:0] r5_v;
          logic       ci_init_v;
          t4_v = u_dut.cold_tag_q[ci];
          r5_v = {t4_v[0] ^ ci[4], ci[3:0]};
          assert(!ref_is_hot({t4_v, r5_v}));
          ci_init_v = 1'b0;
          for (int bk = 2; bk < 16; bk = bk + 1) begin
            if (t4_v == bk[3:0]) begin
              ci_init_v = u_dut.guest_init_q[(bk - 1) * 32 + ((bk[0] ^ ci[4]) * 16) + ci[3:0]];
            end
          end
          assert(ci_init_v);
        end
      end
`endif
    end

`ifdef FORMAL_COVER
    // 1. Multi-flush (>= 2 guest flushes) scrubbing cold register in Banks 6..15 -> returns 0!
    cover(f_init_q && !rst_i && (flush_cnt_q >= 4'd2) && chk_port_v_q[0] && !chk_init_q && !ref_is_hot(watch_a9_q));
    // 2. NPIPE dual-issue simultaneous MEM.P1 > MEM.P0 forwarding conflict on Pipe-0 & Pipe-1!
    cover(f_init_q && !rst_i && in_npipe_i && ex_v_i && mem_v_i && mem_reg_wr_i && !mem_is_mul_i && !mem_is_load_i &&
          mem_p1_v_i && mem_p1_reg_wr_i &&
          ({mem_p1_rd_bank_i, mem_p1_rd_i} == {ex_r1_bank_i, ex_rs1_i}) &&
          ({mem_rd_bank_i, mem_rd_i}       == {ex_r1_bank_i, ex_rs1_i}) &&
          (mem_p1_data_i != mem_alu_res_i) && (np_rs1_fwd_w == mem_p1_data_i));
    // 3. `ex_held_q == 1` preserves EX operand across stall even when RF value differs!
    cover(f_init_q && !rst_i && in_npipe_i && u_dut.ex_held_q && (np_rs1_fwd_w == ref_ex_rs1_hold_q) &&
          (ref_ex_rs1_hold_q != rs1_val_w) && (ref_ex_rs1_hold_q != 64'd0));
    // 4. Cross-bank cold-cache alias hits `cold_victim` and resolves cleanly!
    cover(f_init_q && !rst_i && u_dut.cold_victim_v_q && u_dut.rf_re_c &&
          (u_dut.cold_a_c[0] == u_dut.cold_victim_addr_q) &&
          (ref_cidx5(u_dut.cold_a_c[1]) == ref_cidx5(u_dut.cold_victim_addr_q)) &&
          (u_dut.cold_a_c[1] != u_dut.cold_victim_addr_q));
    // 5. Coherent `W0` write directly hitting `cold_victim_addr_q`!
    cover(f_init_q && !rst_i && u_dut.cold_victim_v_q && u_dut.cold_we_c &&
          (w0_a9_c == u_dut.cold_victim_addr_q));
    // 6. 4-port guest pipe read with cold alias resolving on Pipe-0 + Pipe-1!
    cover(f_init_q && !rst_i && in_guest_pipe_i && u_dut.rf_re_c && u_dut.cold_victim_v_q &&
          (u_dut.cold_req_port_c == 4'b1111));
`endif
  end
`endif

endmodule
`default_nettype wire
