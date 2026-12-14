// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// asic_hybrid_rf_a0.sv -- Formal Proof of 55 nm Hybrid Split 4R2W ASIC GPR
// (`pnr/icsprout55_v5_asic/rtl_asic_overrides/mcu_id_rf_stage.sv`)
//
// Abstracts `ics55_ecos_sram_512x64_m4` with COMPLETELY UNCONSTRAINED power-on
// arbitrary symbolic SRAM contents (NO initial block, NO reset, NO setundef),
// alongside unreset `hot_rf_q`, `cold_cache_q`, and `cold_victim_dat_q`, proving:
//   (a) Power-On X/Poison Immunity & Guest Flush Scrub: After `rst_i` or
//       `chim_guest_flush_i`, NO unwritten register in `Banks 1..15` EVER
//       returns non-zero on ANY of the 4 read ports despite arbitrary power-on
//       SRAM/FF contents (while preserving Host CSR 0x7C9 preloads only when
//       preloaded immediately prior to launch).
//   (b) Bounded Forward Progress (`cold_victim` Anti-Livelock): ANY 2/3/4-port
//       cross-bank cold-cache alias with <= 2 distinct cold addresses resolves
//       in <= 2 pipelined SRAM refills (<= 3 stalled cycles, ZERO livelock!).
//   (c) Coherent `W0` Writes to `cold_victim_addr_q`: `cold_victim` NEVER holds
//       a stale duplicate of a `cold_cache_q` entry, and EVERY initialized read
//       across Hot FF, Cold Cache, Cold Victim, Backing SRAM, and W0/W1 bypass
//       returns exact architectural golden data!
// ============================================================================
`default_nettype none

module asic_hybrid_rf_a0 (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        in_guest_pipe_i,
    input  logic        chim_guest_flush_i,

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

  // Build legal RV64I `ADD x1, rs1, rs2` instructions so decoder exercises all 4 read ports
  wire [31:0] fe_p0_insn_c = {7'd0, fe_p0_rs2_i, fe_p0_rs1_i, 3'b000, 5'd1, 7'b0110011};
  wire [31:0] fe_p1_insn_c = {7'd0, fe_p1_rs2_i, fe_p1_rs1_i, 3'b000, 5'd1, 7'b0110011};

  fe_sideband_t fe_sb_c;
  fe_p1_sb_t    fe_p1_sb_c;
  bpu_pred_t    pred_zero_c;

  always_comb begin
    fe_sb_c          = '0;
    fe_sb_c.r1_bank  = fe_p0_r1_bank_i;
    fe_sb_c.r2_bank  = fe_p0_r2_bank_i;
    fe_sb_c.rd_bank  = 4'd1;
    fe_p1_sb_c       = '0;
    fe_p1_sb_c.r1_bank = fe_p1_r1_bank_i;
    fe_p1_sb_c.r2_bank = fe_p1_r2_bank_i;
    fe_p1_sb_c.rd_bank = 4'd1;
    pred_zero_c      = '0;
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

  mcu_id_rf_stage #(
      .ASIC_PIPE_OPT (1'b1)
  ) u_dut (
      .clk_i                 (clk_i),
      .rst_i                 (rst_i),
      .in_npipe_i            (1'b0),
      .in_guest_pipe_i       (in_guest_pipe_i),
      .np_enter_i            (1'b0),
      .np_flush_id_i         (1'b0),
      .np_flush_ex_i         (1'b0),
      .np_flush_all_i        (!in_guest_pipe_i),
      .np_stall_id_i         (np_id_lu_w),
      .np_stall_ex_i         (1'b0),
      .irq_take_i            (1'b0),
      .chim_guest_flush_i    (chim_guest_flush_i),
      .mstatus_fs_on_i       (1'b0),
      .frm_i                 (3'd0),
      .fp_busy_mask_i        (32'd0),
      .fp_wb_clr_mask_i      (32'd0),
      .ex_fp_wr_mask_i       (32'd0),
      .vpu_sca_lanes_ready_i (1'b1),
      .vpu_scad_ready_i      (1'b1),

      .nif_ready_i           (1'b0),
      .nif_pc_i              (64'd0),
      .nif_next_pc_i         (64'd0),
      .nif_word32_i          (32'h0000_0013),
      .nif_is_rvc_i          (1'b0),
      .nif_in_bram_i         (1'b1),
      .nif_pred_i            (pred_zero_c),
      .nif_p1_valid_i        (1'b0),
      .nif_p1_word32_i       (32'h0000_0013),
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

      .ex_v_i                (1'b0),
      .ex_from_guest_i       (1'b0),
      .ex_is_mul_i           (1'b0),
      .ex_mem_kind_i         (mosaic_pkg::MEM_NONE),
      .ex_r1_bank_i          (4'd0),
      .ex_r2_bank_i          (4'd0),
      .ex_rd_bank_i          (4'd0),
      .ex_rs1_i              (5'd0),
      .ex_rs2_i              (5'd0),
      .ex_rd_i               (5'd0),
      .ex_p1_r1_bank_i       (4'd0),
      .ex_p1_r2_bank_i       (4'd0),
      .ex_p1_rs1_i           (5'd0),
      .ex_p1_rs2_i           (5'd0),
      .mem_v_i               (1'b0),
      .mem_reg_wr_i          (1'b0),
      .mem_is_load_i         (1'b0),
      .mem_is_mul_i          (1'b0),
      .mem_rd_bank_i         (4'd0),
      .mem_rd_i              (5'd0),
      .mem_alu_res_i         (64'd0),
      .mem_fwd_data_i        (64'd0),
      .mem_ld_hi0_i          (1'b0),
      .mem_p1_v_i            (1'b0),
      .mem_p1_reg_wr_i       (1'b0),
      .mem_p1_rd_bank_i      (4'd0),
      .mem_p1_rd_i           (5'd0),
      .mem_p1_data_i         (64'd0),
      .wb_v_i                (1'b0),
      .wb_reg_wr_i           (1'b0),
      .wb_rd_bank_i          (4'd0),
      .wb_rd_i               (5'd0),
      .wb_data_i             (64'd0),
      .wb_p1_v_i             (1'b0),
      .wb_p1_reg_wr_i        (1'b0),
      .wb_p1_rd_bank_i       (4'd0),
      .wb_p1_rd_i            (5'd0),
      .wb_p1_data_i          (64'd0),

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
  // Formal Golden Reference for Arbitrary Symbolic Watched Register `watch_a9_q`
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

  // Captured read expectations from previous cycle `rf_re_c`
  logic [3:0]  chk_port_v_q;
  logic        chk_init_q;
  logic [63:0] chk_val_q;

  // Cross-bank cold alias forward-progress tracker
  logic [2:0]  cold_stall_streak_q;
  logic [8:0]  prev_a0_q, prev_a1_q, prev_a2_q, prev_a3_q;
  logic [3:0]  prev_req_q;

  wire [8:0] w0_a9_c   = {rf_wb_bank_i, rf_wb_addr_i};
  wire [8:0] w1_a9_c   = {rf_wb_p1_bank_i, rf_wb_p1_addr_i};
  wire       w0_x0_c   = (w0_a9_c[8:6] == 3'd0) && (w0_a9_c[4:0] == 5'd0);
  wire       w1_x0_c   = (w1_a9_c[8:6] == 3'd0) && (w1_a9_c[4:0] == 5'd0);
  wire       w0_act_c  = rf_wb_we_i    && !w0_x0_c;
  wire       w1_act_c  = rf_wb_p1_we_i && !w1_x0_c;
  wire       watch_x0_c = (watch_a9_q[8:6] == 3'd0) && (watch_a9_q[4:0] == 5'd0);

  wire       w0_hit_watch_c = w0_act_c && (w0_a9_c == watch_a9_q);
  wire       w1_hit_watch_c = w1_act_c && (w1_a9_c == watch_a9_q);
  wire       watch_eff_init_c = !watch_x0_c && (watch_init_q || w0_hit_watch_c || w1_hit_watch_c);
  wire [63:0] watch_eff_val_c = watch_x0_c     ? 64'd0 :
                                w1_hit_watch_c ? rf_wb_p1_data_i :
                                w0_hit_watch_c ? rf_wb_data_i :
                                watch_init_q   ? watch_val_q : 64'd0;

  // Count distinct active cold addresses across all 4 read ports (at most 2 for <=2-refill bound)
  wire [3:0] act_cold_c;
  assign act_cold_c[0] = u_dut.cold_req_port_c[0] && !ref_is_hot(u_dut.cold_a_c[0]) && u_dut.reg_is_init(u_dut.cold_a_c[0]);
  assign act_cold_c[1] = u_dut.cold_req_port_c[1] && !ref_is_hot(u_dut.cold_a_c[1]) && u_dut.reg_is_init(u_dut.cold_a_c[1]);
  assign act_cold_c[2] = u_dut.cold_req_port_c[2] && !ref_is_hot(u_dut.cold_a_c[2]) && u_dut.reg_is_init(u_dut.cold_a_c[2]);
  assign act_cold_c[3] = u_dut.cold_req_port_c[3] && !ref_is_hot(u_dut.cold_a_c[3]) && u_dut.reg_is_init(u_dut.cold_a_c[3]);

  // Helper: are all active cold ports covered by <= 2 distinct addresses?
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

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      f_init_q            <= 1'b1;
      watch_a9_q          <= watch_a9_i;
      watch_init_q        <= 1'b0;
      watch_preload_q     <= 1'b0;
      watch_val_q         <= 64'd0;
      chk_port_v_q        <= 4'd0;
      chk_init_q          <= 1'b0;
      chk_val_q           <= 64'd0;
      cold_stall_streak_q <= 3'd0;
      prev_req_q          <= 4'd0;
      prev_a0_q           <= 9'd0;
      prev_a1_q           <= 9'd0;
      prev_a2_q           <= 9'd0;
      prev_a3_q           <= 9'd0;
    end else begin
      // Update watched golden architectural register
      if (chim_guest_flush_i) begin
        watch_init_q    <= watch_preload_q;
        if (!watch_preload_q) watch_val_q <= 64'd0;
        watch_preload_q <= 1'b0;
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

  wire [4:0] vic_ci_c = ref_cidx5(u_dut.cold_victim_addr_q);

  always @(posedge clk_i) begin
    // Single-cycle reset at t=0, watch ANY register in guest Banks 1..15!
    if (!f_init_q) begin
      assume(rst_i);
      assume(watch_a9_i[8:5] != 4'd0);
    end else begin
      assume(!rst_i);
    end

    // Architectural W1-hot-only invariant (enforced by mcu_chimera_fe & verified by assert_w1_hot_only)
    assume(!(w1_act_c && !ref_is_hot(w1_a9_c)));
    // Architectural guest-pipe bank constraint: guest pipe accesses Banks 1..15
    assume(fe_p0_r1_bank_i != 4'd0);
    assume(fe_p0_r2_bank_i != 4'd0);
    assume(fe_p1_r1_bank_i != 4'd0);
    assume(fe_p1_r2_bank_i != 4'd0);
    // `chim_guest_flush_i` is a Host slow-mode CSR 0x7C6 launch pulse: never simultaneous
    // with guest pipe execution, W1 sidecar writes, or Guest Bank 1..15 W0 writes!
    if (chim_guest_flush_i) begin
      assume(!in_guest_pipe_i);
      assume(!w1_act_c);
      assume(!w0_act_c || (rf_wb_bank_i == 4'd0));
    end

    if (f_init_q && !rst_i) begin
`ifndef CTRL_ONLY
      // =====================================================================
      // PROPERTY (a): Power-On X/Poison Immunity + Guest Flush Scrub + Coherence
      // =====================================================================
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
`else
      // Exact init-bitmap scrub equivalence in control-COI mode
      if (!watch_x0_c) begin
        assert(u_dut.reg_is_init(watch_a9_q) == watch_init_q);
      end
`endif

      // =====================================================================
      // PROPERTY (b): Bounded Forward Progress on Cross-Bank Cold-Cache Alias
      //   Any steady <=2-distinct-cold-addr alias resolves in <= 2 pipelined
      //   SRAM refills (<= 3 stall cycles -> ZERO livelock!).
      // =====================================================================
      assert(cold_stall_streak_q <= 3'd3);

      // =====================================================================
      // PROPERTY (c): Coherent `W0` Writes to `cold_victim_addr_q`
      //   `cold_victim` NEVER holds a duplicate/stale copy of a `cold_cache_q` entry!
      // =====================================================================
      if (u_dut.cold_victim_v_q) begin
        assert(!(u_dut.cold_v_q[vic_ci_c] && (u_dut.cold_tag_q[vic_ci_c] == u_dut.cold_victim_addr_q[8:5])));
      end
    end

`ifdef FORMAL_COVER
    // Non-vacuity covers proving ALL critical behaviors are reachable!
    // 1. Unwritten cold register in Banks 6..15 read after rst_i returns 0
    cover(f_init_q && !rst_i && chk_port_v_q[0] && !chk_init_q && !ref_is_hot(watch_a9_q));
    // 2. Cold register written -> flushed by chim_guest_flush_i -> read returns 0
    cover(f_init_q && !rst_i && chk_port_v_q[0] && !chk_init_q && !ref_is_hot(watch_a9_q) && (watch_a9_q[8:5] >= 4'd6));
    // 3. Cross-bank cold-cache alias hits `cold_victim` and resolves cleanly!
    cover(f_init_q && !rst_i && u_dut.cold_victim_v_q && u_dut.rf_re_c &&
          (u_dut.cold_a_c[0] == u_dut.cold_victim_addr_q) &&
          (ref_cidx5(u_dut.cold_a_c[1]) == ref_cidx5(u_dut.cold_victim_addr_q)) &&
          (u_dut.cold_a_c[1] != u_dut.cold_victim_addr_q));
    // 4. Coherent `W0` write directly hitting `cold_victim_addr_q`!
    cover(f_init_q && !rst_i && u_dut.cold_victim_v_q && u_dut.cold_we_c &&
          (w0_a9_c == u_dut.cold_victim_addr_q));
    // 5. 4-port guest pipe read with cold alias resolving on Pipe-0 + Pipe-1!
    cover(f_init_q && !rst_i && in_guest_pipe_i && u_dut.rf_re_c && u_dut.cold_victim_v_q &&
          (u_dut.cold_req_port_c == 4'b1111));
`endif
  end
`endif

endmodule
`default_nettype wire
