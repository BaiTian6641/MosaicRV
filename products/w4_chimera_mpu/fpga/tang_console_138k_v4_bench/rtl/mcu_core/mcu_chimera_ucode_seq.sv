// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_chimera_ucode_seq.sv -- Pure `R01 == 0` Chimera-Nano Microcode Sequencer
// (W1-Chimera-MCU Shared-Backend Architecture).
//
// ZERO execution units inside this module (no ALUs, no shifters, no multipliers,
// no comparators, no bit-counters, no flag-ALUs, no AGUs)!
//
// Translates generic pack-programmed Custom-0 micro-descriptors (from canonical
// `mosaic_chimera_nano_mcu_fe` or `mcu_bsram_uoc`) into a deterministic stream
// of standard 32-bit Native RV64IMACBV instructions (`uop_insn32_o`) plus a
// minimal architectural sideband (`uop_sb_o`) that executes 100% through the
// ONE unified shared RV64 backend (`u_id_rf` -> `u_ex_stage` -> `u_lsu_1p5`).
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef MCU_CHIMERA_UCODE_SEQ_SV_
`define MCU_CHIMERA_UCODE_SEQ_SV_

`default_nettype none

module mcu_chimera_ucode_seq #(
    parameter bit OPT1_AGU_EN = 1'b1
) (
    // Generic Decoded Pack Descriptor
    input  logic [31:0]               cur_ir_i,
    input  logic [31:0]               greg_word_i,
    input  logic [5:0]                gsubop_entry_i,
    input  logic [63:0]               const_val_i,
    input  logic [33:0]               pcrel_off_i,
    input  logic [31:0]               cur_lr_val_i,
    input  logic [15:0]               mem_pages_i,

    // Shared Banked RF & 4-Slot Hardware Stack-RAT Context
    input  logic [3:0]                frame_bank_i,   // 2..15 (Guest Call Frames 0..13)
    input  logic [4:0]                tos_r_i,        // Bank 1 x24..x27
    input  logic [4:0]                nos_r_i,
    input  logic [4:0]                ths_r_i,
    input  logic [4:0]                push_r_i,
    input  logic [3:0]                nzcv_i,         // {N, Z, C, V}
    input  logic                      saved_cin_i,    // Carry captured before flag-tap uop
    input  logic                      in_pred_blk_i,  // 1=inside predicated block (suppress implicit 16b flag writes)

    // Micro-Sequencer Step & Dynamic Helper Context
    input  logic                      is_stream_i,    // 1=FE_STREAM (1-cyc flags + dual-pipe P1), 0=slow fallback
    input  logic [3:0]                step_i,
    input  logic [7:0]                sh_amt_i,       // Captured 8b shift count (reg shifts)
    input  logic [1:0]                imm_fn_ov_i,    // 0=normal, 1=grow_ok, 2=grow_fail

    // Emitted Native RV64IMACBV Micro-Op Stream -> Unified Shared Backend (Pipe-0 + optional Pipe-1!)
    output logic                      uop_valid_o,
    output logic [31:0]               uop_insn32_o,
    output mcu_core_pkg::fe_sideband_t uop_sb_o,
    output logic                      p1_valid_o,
    output logic [31:0]               p1_insn32_o,
    output mcu_core_pkg::fe_p1_sb_t   p1_sb_o,
    output logic [1:0]                step_inc_o,
    output logic                      uop_is_last_o,
    output logic                      uop_cap_sh_o,   // Capture backend_res[7:0] into sh_amt_q
    output logic                      uop_cap_grow_o, // Capture backend_res for memory.grow check
    output logic                      uop_cap_pc_o,   // Capture backend_res as PC write (r15)
    output logic [1:0]                need_ops_o,     // 0..3 live Stack-RAT operands required
    output logic                      need_push_o,    // 1 if macro pushes a net new stack slot
    output logic signed [2:0]         stack_delta_o   // Net Stack-RAT depth delta on commit
);

  import mcu_core_pkg::*;

  localparam logic [3:0] BANK_WORK = 4'd1;
  localparam logic [3:0] BANK_GREG = 4'd2;
  localparam logic [4:0] REG_ZERO  = 5'd0;
  localparam logic [4:0] REG_T0    = 5'd28;
  localparam logic [4:0] REG_T1    = 5'd29;

`ifdef GOWIN_FPGA_FIT
  // GW5AST-138B FPGA-Fit: single-issue Pipe-0 (disable Pipe-1 ucode pairs; keep 1-cyc Pipe-0 flags!)
  wire p1_stream_en_c = 1'b0;
`else
  wire p1_stream_en_c = is_stream_i;
`endif

  // Generic Custom-0 descriptor fields (R01 == 0)
  wire [2:0] c0_f3_c  = cur_ir_i[14:12];
  wire [4:0] c0_sub_c = cur_ir_i[19:15];
  wire [6:0] c0_f7_c  = cur_ir_i[31:25];

  // Register-bank (`c0_f3 == 6`) generic format unpack (`cur_ir_i[7] == 1` = fill-time DFE flag suppress!)
  wire [15:0] g_hw0_c    = greg_word_i[15:0];
  wire [15:0] g_hw1_c    = greg_word_i[31:16];
  wire [2:0]  g_fmt_c    = cur_ir_i[27:25];
  wire        g_usesub_c = cur_ir_i[29];

  // Generic 32-bit register-bank instruction classification (`c0_sub == 5..10`, R01 == 0)
  wire        g32_sr_alu_c   = (c0_sub_c == 5'd5);
  wire        g32_mi_alu_c   = (c0_sub_c == 5'd6) && !g_hw1_c[15] && !g_hw0_c[9];
  wire        g32_pl_imm_c   = (c0_sub_c == 5'd6) && !g_hw1_c[15] &&  g_hw0_c[9];
  wire        g32_rsh_c      = (c0_sub_c == 5'd8) && !g_hw0_c[7] && !g_hw1_c[7];
  wire        g32_alu_uni_c  = (c0_sub_c == 5'd0) || g32_sr_alu_c || g32_mi_alu_c || g32_rsh_c;
  wire [3:0]  g32_op4_c      = g_hw0_c[8:5];
  wire        g32_rn15_c     = (g_hw0_c[3:0] == 4'd15);
  wire        g32_rd15_c     = (g_hw1_c[11:8] == 4'd15);
  wire [4:0]  g32_sh5_c      = {g_hw1_c[14:12], g_hw1_c[7:6]};
  wire [1:0]  g32_st2_c      = g_hw1_c[5:4];
  wire        g32_sr_movsh_c = g32_sr_alu_c && g32_rn15_c && (g32_op4_c == 4'd2);
  wire        g32_is_rotx_c  = g32_sr_alu_c && (g32_st2_c == 2'd3) && (g32_sh5_c == 5'd0);
  wire        g32_sr_zba_c   = g32_sr_alu_c && !g32_sr_movsh_c && (g32_op4_c == 4'd8) && !g_hw0_c[4] &&
                               !g32_rd15_c && (g32_st2_c == 2'd0) && (g32_sh5_c >= 5'd1) && (g32_sh5_c <= 5'd3);
  wire        g32_sr_has_sh_c= g32_sr_alu_c && !g32_sr_movsh_c && !g32_sr_zba_c && ((g32_sh5_c != 5'd0) || (g32_st2_c != 2'd0));
  wire        g32_is_rsb_c   = (g32_sr_alu_c || g32_mi_alu_c) && (g32_op4_c == 4'd14);
  wire        g32_is_orn_c   = (g32_sr_alu_c || g32_mi_alu_c) && (g32_op4_c == 4'd3) && !g32_rn15_c;
  wire [11:0] g32_imm12_c    = {g_hw0_c[10], g_hw1_c[14:12], g_hw1_c[7:0]};
  wire [31:0] g32_mod_imm_c  = greg32_mod_imm(g32_imm12_c);
  wire        g32_mi_rsb_nz_c= g32_mi_alu_c && g32_is_rsb_c && (g32_mod_imm_c != 32'd0);
  wire        g32_mi_rot_c   = g32_mi_alu_c && g_hw0_c[4] &&
                               (g32_imm12_c[11:10] != 2'b00) && (g32_op4_c <= 4'd4);

  logic [3:0] g32_alu_fn_c;
  always_comb begin : comb_g32_fn
    if (g32_rsh_c) begin
      unique case (g_hw0_c[6:5])
        2'd0:    g32_alu_fn_c = 4'd6;
        2'd1:    g32_alu_fn_c = 4'd7;
        2'd2:    g32_alu_fn_c = 4'd8;
        default: g32_alu_fn_c = 4'd15;
      endcase
    end else if (g32_sr_movsh_c) begin
      unique case (g32_st2_c)
        2'd0:    g32_alu_fn_c = (g32_sh5_c == 5'd0) ? 4'd0 : 4'd6;
        2'd1:    g32_alu_fn_c = 4'd7;
        2'd2:    g32_alu_fn_c = 4'd8;
        default: g32_alu_fn_c = 4'd15;
      endcase
    end else begin
      case (g32_op4_c)
        4'd0:    g32_alu_fn_c = 4'd3;
        4'd1:    g32_alu_fn_c = 4'd12;
        4'd2:    g32_alu_fn_c = g32_rn15_c ? 4'd0  : 4'd4;
        4'd3:    g32_alu_fn_c = g32_rn15_c ? 4'd10 : 4'd4;
        4'd4:    g32_alu_fn_c = 4'd5;
        4'd8:    g32_alu_fn_c = 4'd1;
        4'd10:   g32_alu_fn_c = 4'd13;
        4'd11:   g32_alu_fn_c = 4'd14;
        4'd13:   g32_alu_fn_c = 4'd2;
        4'd14:   g32_alu_fn_c = (g32_mi_alu_c && (g32_mod_imm_c == 32'd0)) ? 4'd11 : 4'd2;
        default: g32_alu_fn_c = 4'd0;
      endcase
    end
  end

  wire       g_wrrd_16_c= g_usesub_c ? gsubop_entry_i[5] : cur_ir_i[28];
  wire       g_wrrd_c   = (c0_sub_c == 5'd0) ? g_wrrd_16_c
                        : g32_rsh_c          ? 1'b1
                                             : !g32_rd15_c;
  // Lossless Opt 2 DFE hint (`cur_ir_i[7]`): single-issue always updates architectural flags;
  // suppression happens ONLY in `mcu_chimera_fe` when atomically dual-issued with next flag-writer!
  wire       g_setfl_c  = (c0_sub_c == 5'd0)
                        ? (!(in_pred_blk_i && g_wrrd_16_c) && (g_usesub_c ? gsubop_entry_i[4] : cur_ir_i[20]))
                        : g_hw0_c[4];
  wire [3:0] g_fn_c     = (c0_sub_c != 5'd0) ? g32_alu_fn_c
                        : g_usesub_c ? gsubop_entry_i[3:0]
                        : ((g_fmt_c == 3'd6) ? (greg_word_i[7] ? 4'd2 : 4'd1)
                        : ((g_fmt_c == 3'd7) && cur_ir_i[30]) ? 4'd0
                        : cur_ir_i[24:21]);

  logic [4:0]  g_rd_c, g_ra_c, g_rb_c;
  logic        g_uimm_c;
  logic [31:0] g_imm32_c;

  always_comb begin : comb_greg_unpack
    g_rd_c    = 5'd0;
    g_ra_c    = 5'd0;
    g_rb_c    = 5'd0;
    g_uimm_c  = 1'b0;
    g_imm32_c = 32'd0;
    if (c0_sub_c == 5'd0) begin
      unique case (g_fmt_c)
        3'd0: begin g_rd_c = {2'd0, greg_word_i[2:0]};  g_ra_c = {2'd0, greg_word_i[5:3]};  g_uimm_c = 1'b1; g_imm32_c = {27'd0, greg_word_i[10:6]}; end
        3'd1: begin g_rd_c = {2'd0, greg_word_i[2:0]};  g_ra_c = {2'd0, greg_word_i[5:3]};  g_rb_c   = {2'd0, greg_word_i[8:6]}; end
        3'd2: begin g_rd_c = {2'd0, greg_word_i[2:0]};  g_ra_c = {2'd0, greg_word_i[5:3]};  g_uimm_c = 1'b1; g_imm32_c = {29'd0, greg_word_i[8:6]}; end
        3'd3: begin g_rd_c = {2'd0, greg_word_i[10:8]}; g_ra_c = {2'd0, greg_word_i[10:8]}; g_uimm_c = 1'b1; g_imm32_c = {24'd0, greg_word_i[7:0]}; end
        3'd4: begin g_rd_c = {2'd0, greg_word_i[2:0]};  g_ra_c = {2'd0, greg_word_i[2:0]};  g_rb_c   = {2'd0, greg_word_i[5:3]}; end
        3'd5: begin g_rd_c = {1'b0, greg_word_i[7], greg_word_i[2:0]}; g_ra_c = {1'b0, greg_word_i[7], greg_word_i[2:0]}; g_rb_c = {1'b0, greg_word_i[6:3]}; end
        3'd6: begin g_rd_c = 5'd13; g_ra_c = 5'd13; g_uimm_c = 1'b1; g_imm32_c = {23'd0, greg_word_i[6:0], 2'b00}; end
        default: begin
          g_rd_c   = {2'd0, greg_word_i[10:8]};
          g_uimm_c = 1'b1;
          if (cur_ir_i[30]) begin
            g_ra_c    = 5'd0;
            g_imm32_c = pcrel_off_i[31:0];
          end else begin
            g_ra_c    = 5'd13;
            g_imm32_c = {22'd0, greg_word_i[7:0], 2'b00};
          end
        end
      endcase
    end else if (c0_sub_c == 5'd1) begin
      g_rd_c = (cur_ir_i[26:24] >= 3'd2) ? {2'd0, greg_word_i[10:8]} : {2'd0, greg_word_i[2:0]};
      g_ra_c = (cur_ir_i[26:24] == 3'd2) ? 5'd13 : {2'd0, greg_word_i[5:3]};
      g_rb_c = {2'd0, greg_word_i[8:6]};
    end else if (c0_sub_c == 5'd4) begin
      g_rd_c = {2'd0, greg_word_i[2:0]};
      g_ra_c = {2'd0, greg_word_i[5:3]};
    end else if (g32_sr_alu_c) begin
      g_rd_c = {1'b0, g_hw1_c[11:8]};
      if (g32_sr_movsh_c) begin
        g_ra_c    = {1'b0, g_hw1_c[3:0]};
        g_rb_c    = {1'b0, g_hw1_c[3:0]};
        g_uimm_c  = !((g32_st2_c == 2'd0) && (g32_sh5_c == 5'd0));
        g_imm32_c = ((g32_sh5_c == 5'd0) && ((g32_st2_c == 2'd1) || (g32_st2_c == 2'd2)))
                  ? 32'd32 : {27'd0, g32_sh5_c};
      end else if (g32_is_rsb_c && !g32_sr_has_sh_c) begin
        g_ra_c = {1'b0, g_hw1_c[3:0]};
        g_rb_c = {1'b0, g_hw0_c[3:0]};
      end else begin
        g_ra_c = {1'b0, g_hw0_c[3:0]};
        g_rb_c = {1'b0, g_hw1_c[3:0]};
      end
    end else if (g32_mi_alu_c) begin
      g_rd_c    = {1'b0, g_hw1_c[11:8]};
      g_ra_c    = {1'b0, g_hw0_c[3:0]};
      g_rb_c    = {1'b0, g_hw0_c[3:0]};
      g_uimm_c  = !(g32_is_rsb_c && (g32_mod_imm_c == 32'd0));
      g_imm32_c = g32_mod_imm_c;
    end else if (g32_rsh_c) begin
      g_rd_c = {1'b0, g_hw1_c[11:8]};
      g_ra_c = {1'b0, g_hw0_c[3:0]};
      g_rb_c = {1'b0, g_hw1_c[3:0]};
    end
  end

  // Helper: map mosaic_pkg::alu_op_e (0..14) to standard RV64I R-type encoding
  function automatic logic [31:0] enc_alu_op_r(
      input logic [5:0] aop, input logic [4:0] rd, input logic [4:0] rs1, input logic [4:0] rs2
  );
    case (aop)
      6'd0:  enc_alu_op_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b000, rd, mosaic_pkg::OP_MUL_DIV); // ADD
      6'd1:  enc_alu_op_r = rv_enc_r(7'b0100000, rs2, rs1, 3'b000, rd, mosaic_pkg::OP_MUL_DIV); // SUB
      6'd2:  enc_alu_op_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b001, rd, mosaic_pkg::OP_MUL_DIV); // SLL
      6'd3:  enc_alu_op_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b010, rd, mosaic_pkg::OP_MUL_DIV); // SLT
      6'd4:  enc_alu_op_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b011, rd, mosaic_pkg::OP_MUL_DIV); // SLTU
      6'd5:  enc_alu_op_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b100, rd, mosaic_pkg::OP_MUL_DIV); // XOR
      6'd6:  enc_alu_op_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b101, rd, mosaic_pkg::OP_MUL_DIV); // SRL
      6'd7:  enc_alu_op_r = rv_enc_r(7'b0100000, rs2, rs1, 3'b101, rd, mosaic_pkg::OP_MUL_DIV); // SRA
      6'd8:  enc_alu_op_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b110, rd, mosaic_pkg::OP_MUL_DIV); // OR
      6'd9:  enc_alu_op_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b111, rd, mosaic_pkg::OP_MUL_DIV); // AND
      6'd10: enc_alu_op_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b000, rd, mosaic_pkg::OP_32);      // ADDW
      6'd11: enc_alu_op_r = rv_enc_r(7'b0100000, rs2, rs1, 3'b000, rd, mosaic_pkg::OP_32);      // SUBW
      6'd12: enc_alu_op_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b001, rd, mosaic_pkg::OP_32);      // SLLW
      6'd13: enc_alu_op_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b101, rd, mosaic_pkg::OP_32);      // SRLW
      6'd14: enc_alu_op_r = rv_enc_r(7'b0100000, rs2, rs1, 3'b101, rd, mosaic_pkg::OP_32);      // SRAW
      default: enc_alu_op_r = rv_enc_i(12'd0, rs2, 3'b000, rd, mosaic_pkg::OP_IMM);
    endcase
  endfunction

  // =========================================================================
  // Pure Combinational Micro-Op Generator (Zero Execution Logic!)
  // =========================================================================
  always_comb begin : comb_ucode_emit
    logic [7:0]  sh_eff_v;
    logic [4:0]  sh5_v, sh_cpos_v;
    logic [4:0]  g_dst_v;
    logic [3:0]  g_dst_bank_v;
    logic        g_wr_pc_v;
    logic [1:0]  m_sz2_v;
    logic [2:0]  m_f3_v;
    logic [31:0] m_imm32_v;
    logic        is_c_step_v;
    logic [3:0]  bbank_v;
    logic [4:0]  breg_v;
    logic [3:0]  alu_step_v;
    logic [3:0]  alu_r1_bk_v, alu_r2_bk_v;
    logic [4:0]  alu_ra_v, alu_rb_v;
    logic        alu_uimm_v, alu_is_log_v;
    logic [31:0] alu_imm32_v;
    logic        pcrel_hi_v;
    logic [4:0]  pl_op5_v, pl_rd_v, pl_rn_v, bf_lsb_v, bf_w_v, bf_shl_v, bf_shr_v;
    logic [15:0] pl_imm16_v;
    logic [31:0] bf_fmask_v, bf_cmask_v;
    logic        ld32_ld_v, ld32_u12_v, ld32_sgn_v, ld32_wrpc_v;
    logic        ld32_p_v, ld32_u_v, ld32_w_v;
    logic [1:0]  ld32_sz2_v, ld32_sh2_v;
    logic [2:0]  ld32_f3_v;
    logic [4:0]  ld32_rn_v, ld32_rt_v, ld32_rm_v, ld32_dst_v;
    logic [3:0]  ld32_dst_bk_v;
    logic [31:0] ld32_wb_off_v;
    logic        pcrel32_hi_v, post_ld_tmp_v, neg_p1_wb_v, neg_fin_v;
    logic [4:0]  e32_rn_v, e32_rd_v, e32_rm_v;
    logic [1:0]  e32_rot2_v;
    logic        ext_do_rot_v, ext_do_add_v;
    logic [3:0]  ext_src_bk_v, ext_dst_bk_v;
    logic [4:0]  ext_src_r_v, ext_dst_r_v;
    logic [4:0]  m32_rn_v, m32_ra_v, m32_rd_v, m32_rm_v;
    logic        dd_p_v, dd_u_v, dd_w_v, dd_ld_v, dd_fast_v, dd_p1_wb_v;
    logic [4:0]  dd_rn_v, dd_rt_v, dd_rt2_v;
    logic [31:0] dd_imm10_v, dd_signed_off_v;

    pcrel_hi_v     = 1'b0;
    pl_op5_v = 5'd0; pl_rd_v = 5'd0; pl_rn_v = 5'd0; bf_lsb_v = 5'd0; bf_w_v = 5'd0; bf_shl_v = 5'd0; bf_shr_v = 5'd0;
    pl_imm16_v = 16'd0; bf_fmask_v = 32'd0; bf_cmask_v = 32'd0;
    ld32_ld_v = 1'b0; ld32_u12_v = 1'b0; ld32_sgn_v = 1'b0; ld32_wrpc_v = 1'b0;
    ld32_p_v = 1'b0; ld32_u_v = 1'b0; ld32_w_v = 1'b0;
    ld32_sz2_v = 2'd0; ld32_sh2_v = 2'd0; ld32_f3_v = 3'd0;
    ld32_rn_v = 5'd0; ld32_rt_v = 5'd0; ld32_rm_v = 5'd0; ld32_dst_v = 5'd0;
    ld32_dst_bk_v = 4'd0; ld32_wb_off_v = 32'd0;
    pcrel32_hi_v = 1'b0; post_ld_tmp_v = 1'b0; neg_p1_wb_v = 1'b0; neg_fin_v = 1'b0;
    e32_rn_v = 5'd0; e32_rd_v = 5'd0; e32_rm_v = 5'd0; e32_rot2_v = 2'd0;
    ext_do_rot_v = 1'b0; ext_do_add_v = 1'b0;
    ext_src_bk_v = 4'd0; ext_dst_bk_v = 4'd0; ext_src_r_v = 5'd0; ext_dst_r_v = 5'd0;
    m32_rn_v = 5'd0; m32_ra_v = 5'd0; m32_rd_v = 5'd0; m32_rm_v = 5'd0;
    dd_p_v = 1'b0; dd_u_v = 1'b0; dd_w_v = 1'b0; dd_ld_v = 1'b0; dd_fast_v = 1'b0; dd_p1_wb_v = 1'b0;
    dd_rn_v = 5'd0; dd_rt_v = 5'd0; dd_rt2_v = 5'd0; dd_imm10_v = 32'd0; dd_signed_off_v = 32'd0;
    uop_valid_o    = 1'b0;
    uop_insn32_o   = 32'h0000_0013; // ADDI x0, x0, 0 (NOP)
    uop_sb_o       = '0;
    uop_sb_o.r1_bank = BANK_WORK;
    uop_sb_o.r2_bank = BANK_WORK;
    uop_sb_o.rd_bank = BANK_WORK;
    p1_valid_o     = 1'b0;
    p1_insn32_o    = 32'h0000_0013;
    p1_sb_o        = '0;
    p1_sb_o.r1_bank= BANK_WORK;
    p1_sb_o.r2_bank= BANK_WORK;
    p1_sb_o.rd_bank= BANK_WORK;
    step_inc_o     = 2'd1;
    uop_is_last_o  = 1'b1;
    uop_cap_sh_o   = 1'b0;
    uop_cap_grow_o = 1'b0;
    uop_cap_pc_o   = 1'b0;
    need_ops_o     = 2'd0;
    need_push_o    = 1'b0;
    stack_delta_o  = 3'sd0;

    sh_eff_v     = g_uimm_c ? g_imm32_c[7:0] : sh_amt_i;
    sh5_v        = sh_eff_v[4:0];
    sh_cpos_v    = 5'd0;
    g_dst_v      = g_wrrd_c ? g_rd_c : REG_ZERO;
    g_dst_bank_v = g_wrrd_c ? BANK_GREG : BANK_WORK;
    g_wr_pc_v    = g_wrrd_c && (g_rd_c == 5'd15);
    m_sz2_v      = cur_ir_i[23:22];
    m_f3_v       = {1'b0, m_sz2_v};
    m_imm32_v    = 32'd0;
    alu_step_v   = (g32_sr_has_sh_c && g32_is_rotx_c) ? (step_i - 4'd2)
                 : (g32_sr_has_sh_c || g32_mi_rsb_nz_c || g32_mi_rot_c) ? (step_i - 4'd1) : step_i;
    alu_r1_bk_v  = (g32_is_rsb_c && (g32_sr_has_sh_c || g32_mi_rsb_nz_c)) ? BANK_WORK : BANK_GREG;
    alu_r2_bk_v  = (!g32_is_rsb_c && g32_sr_has_sh_c) ? BANK_WORK : BANK_GREG;
    alu_ra_v     = (g32_is_rsb_c && (g32_sr_has_sh_c || g32_mi_rsb_nz_c)) ? REG_T0 : g_ra_c;
    alu_rb_v     = (g32_is_rsb_c && (g32_sr_has_sh_c || g32_mi_rsb_nz_c)) ? g_ra_c
                 : g32_sr_has_sh_c ? REG_T0 : g_rb_c;
    alu_uimm_v   = g32_mi_rsb_nz_c ? 1'b0 : g_uimm_c;
    alu_imm32_v  = g_imm32_c;
    alu_is_log_v = (g32_op4_c <= 4'd4);
    is_c_step_v  = 1'b0;
    bbank_v      = BANK_WORK;
    breg_v       = REG_ZERO;

    unique case (c0_f3_c)
      // ---------------------------------------------------------------------
      // c0_f3 == 0: Stack ALU, MulDiv, Compare, Select, Cast, Bit-Manip
      // ---------------------------------------------------------------------
      3'd0: begin
        unique case (c0_sub_c)
          5'd0: begin // Binary Stack ALU -> 1 standard RV64I R-type uop
            need_ops_o           = 2'd2;
            stack_delta_o        = -3'sd1;
            uop_valid_o          = 1'b1;
            uop_insn32_o         = enc_alu_op_r(c0_f7_c[5:0], nos_r_i, nos_r_i, tos_r_i);
            uop_sb_o.zext32      = !c0_f7_c[6];
            uop_sb_o.guest_commit= 1'b1;
          end

          5'd1: begin // Binary Stack MulDiv -> 1 standard RV64M R-type uop (16-DSP u_muldiv!)
            need_ops_o           = 2'd2;
            stack_delta_o        = -3'sd1;
            uop_valid_o          = 1'b1;
            uop_insn32_o         = rv_enc_r(7'b0000001, tos_r_i, nos_r_i, c0_f7_c[2:0], nos_r_i,
                                            c0_f7_c[3] ? mosaic_pkg::OP_32 : mosaic_pkg::OP_MUL_DIV);
            uop_sb_o.zext32      = !c0_f7_c[6];
            uop_sb_o.guest_commit= 1'b1;
          end

          5'd2: begin // Stack Compare -> 1 uop directly on shared mosaic_branch_cmp!
            uop_valid_o          = 1'b1;
            uop_sb_o.cmp_to_rd   = 1'b1;
            uop_sb_o.cmp32       = !c0_f7_c[6];
            uop_sb_o.guest_commit= 1'b1;
            if (c0_f7_c[3:0] == 4'd0) begin // eqz
              need_ops_o    = 2'd1;
              stack_delta_o = 3'sd0;
              uop_insn32_o  = {7'd0, REG_ZERO, tos_r_i, 3'b000, tos_r_i, mosaic_pkg::OP_BRANCH};
            end else begin
              need_ops_o    = 2'd2;
              stack_delta_o = -3'sd1;
              case (c0_f7_c[3:0])
                4'd1:    uop_insn32_o = {7'd0, tos_r_i, nos_r_i, 3'b000, nos_r_i, mosaic_pkg::OP_BRANCH}; // eq
                4'd2:    uop_insn32_o = {7'd0, tos_r_i, nos_r_i, 3'b001, nos_r_i, mosaic_pkg::OP_BRANCH}; // ne
                4'd3:    uop_insn32_o = {7'd0, tos_r_i, nos_r_i, 3'b100, nos_r_i, mosaic_pkg::OP_BRANCH}; // lt_s
                4'd4:    uop_insn32_o = {7'd0, tos_r_i, nos_r_i, 3'b110, nos_r_i, mosaic_pkg::OP_BRANCH}; // lt_u
                4'd5:    uop_insn32_o = {7'd0, nos_r_i, tos_r_i, 3'b100, nos_r_i, mosaic_pkg::OP_BRANCH}; // gt_s (swap)
                4'd6:    uop_insn32_o = {7'd0, nos_r_i, tos_r_i, 3'b110, nos_r_i, mosaic_pkg::OP_BRANCH}; // gt_u (swap)
                4'd7:    uop_insn32_o = {7'd0, nos_r_i, tos_r_i, 3'b101, nos_r_i, mosaic_pkg::OP_BRANCH}; // le_s (swap)
                4'd8:    uop_insn32_o = {7'd0, nos_r_i, tos_r_i, 3'b111, nos_r_i, mosaic_pkg::OP_BRANCH}; // le_u (swap)
                4'd9:    uop_insn32_o = {7'd0, tos_r_i, nos_r_i, 3'b101, nos_r_i, mosaic_pkg::OP_BRANCH}; // ge_s
                default: uop_insn32_o = {7'd0, tos_r_i, nos_r_i, 3'b111, nos_r_i, mosaic_pkg::OP_BRANCH}; // ge_u
              endcase
            end
          end

          5'd3: begin // Select (cond=TOS, val2=NOS, val1=THS) -> 2-cyc dual-pipe Zicond in stream, 3-cyc slow!
            need_ops_o    = 2'd3;
            stack_delta_o = -3'sd2;
            uop_valid_o   = 1'b1;
            unique case (step_i)
              4'd0: begin // CZERO.EQZ t0, THS, TOS (+ parallel P1 CZERO.NEZ t1, NOS, TOS in stream!)
                uop_insn32_o  = rv_enc_r(7'b0000111, tos_r_i, ths_r_i, 3'b101, REG_T0, mosaic_pkg::OP_MUL_DIV);
                uop_is_last_o = 1'b0;
                if (p1_stream_en_c) begin
                  p1_valid_o  = 1'b1;
                  p1_insn32_o = rv_enc_r(7'b0000111, tos_r_i, nos_r_i, 3'b111, REG_T1, mosaic_pkg::OP_MUL_DIV);
                  step_inc_o  = 2'd2;
                end
              end
              4'd1: begin // CZERO.NEZ t1, NOS, TOS (slow fallback path)
                uop_insn32_o  = rv_enc_r(7'b0000111, tos_r_i, nos_r_i, 3'b111, REG_T1, mosaic_pkg::OP_MUL_DIV);
                uop_is_last_o = 1'b0;
              end
              default: begin // OR THS, t0, t1
                uop_insn32_o          = rv_enc_r(7'b0000000, REG_T1, REG_T0, 3'b110, ths_r_i, mosaic_pkg::OP_MUL_DIV);
                uop_sb_o.guest_commit = 1'b1;
                uop_is_last_o         = 1'b1;
              end
            endcase
          end

          5'd5: begin // i64.extend_i32_s/u -> ADDIW or ADD.UW
            need_ops_o            = 2'd1;
            stack_delta_o         = 3'sd0;
            uop_valid_o           = 1'b1;
            uop_insn32_o          = c0_f7_c[0]
                                  ? rv_enc_i(12'd0, tos_r_i, 3'b000, tos_r_i, mosaic_pkg::OP_IMM_32)
                                  : rv_enc_r(7'b0000100, REG_ZERO, tos_r_i, 3'b000, tos_r_i, mosaic_pkg::OP_32);
            uop_sb_o.guest_commit = 1'b1;
          end

          5'd6: begin // i32.wrap_i64 -> ADD.UW (zext32)
            need_ops_o            = 2'd1;
            stack_delta_o         = 3'sd0;
            uop_valid_o           = 1'b1;
            uop_insn32_o          = rv_enc_r(7'b0000100, REG_ZERO, tos_r_i, 3'b000, tos_r_i, mosaic_pkg::OP_32);
            uop_sb_o.zext32       = 1'b1;
            uop_sb_o.guest_commit = 1'b1;
          end

          5'd7: begin // Bit-Manip -> 1 standard RV64B Zbb uop on shared mosaic_alu!
            uop_valid_o           = 1'b1;
            uop_sb_o.zext32       = 1'b1;
            uop_sb_o.guest_commit = 1'b1;
            unique case (c0_f7_c[2:0])
              3'd0: begin // ROLW
                need_ops_o = 2'd2; stack_delta_o = -3'sd1;
                uop_insn32_o = rv_enc_r(7'b0110000, tos_r_i, nos_r_i, 3'b001, nos_r_i, mosaic_pkg::OP_32);
              end
              3'd1: begin // RORW
                need_ops_o = 2'd2; stack_delta_o = -3'sd1;
                uop_insn32_o = rv_enc_r(7'b0110000, tos_r_i, nos_r_i, 3'b101, nos_r_i, mosaic_pkg::OP_32);
              end
              3'd2: begin // CLZW
                need_ops_o = 2'd1; stack_delta_o = 3'sd0;
                uop_insn32_o = rv_enc_i(12'h600, tos_r_i, 3'b001, tos_r_i, mosaic_pkg::OP_IMM_32);
              end
              3'd3: begin // CTZW
                need_ops_o = 2'd1; stack_delta_o = 3'sd0;
                uop_insn32_o = rv_enc_i(12'h601, tos_r_i, 3'b001, tos_r_i, mosaic_pkg::OP_IMM_32);
              end
              3'd4: begin // CPOPW
                need_ops_o = 2'd1; stack_delta_o = 3'sd0;
                uop_insn32_o = rv_enc_i(12'h602, tos_r_i, 3'b001, tos_r_i, mosaic_pkg::OP_IMM_32);
              end
              3'd5: begin // SEXT.B
                need_ops_o = 2'd1; stack_delta_o = 3'sd0;
                uop_insn32_o = rv_enc_i(12'h604, tos_r_i, 3'b001, tos_r_i, mosaic_pkg::OP_IMM);
              end
              default: begin // SEXT.H
                need_ops_o = 2'd1; stack_delta_o = 3'sd0;
                uop_insn32_o = rv_enc_i(12'h605, tos_r_i, 3'b001, tos_r_i, mosaic_pkg::OP_IMM);
              end
            endcase
          end

          default: ;
        endcase
      end

      // ---------------------------------------------------------------------
      // c0_f3 == 1: LEB128 Constant Push -> 1 ADDI (imm_override) uop
      // ---------------------------------------------------------------------
      3'd1: begin
        need_push_o           = 1'b1;
        stack_delta_o         = 3'sd1;
        uop_valid_o           = 1'b1;
        uop_insn32_o          = rv_enc_i(12'd0, REG_ZERO, 3'b000, push_r_i, mosaic_pkg::OP_IMM);
        uop_sb_o.imm_override = 1'b1;
        uop_sb_o.imm_val      = const_val_i;
        uop_sb_o.zext32       = !cur_ir_i[25];
        uop_sb_o.guest_commit = 1'b1;
      end

      // ---------------------------------------------------------------------
      // c0_f3 == 2: Banked Locals, Globals, Linear Memory Size / Grow
      // ---------------------------------------------------------------------
      3'd2: begin
        unique case (c0_sub_c[2:0])
          3'd0: begin // local.get -> ADDI push_r, frame_bank[idx], 0
            need_push_o           = 1'b1;
            stack_delta_o         = 3'sd1;
            uop_valid_o           = 1'b1;
            uop_insn32_o          = rv_enc_i(12'd0, cur_ir_i[24:20], 3'b000, push_r_i, mosaic_pkg::OP_IMM);
            uop_sb_o.r1_bank      = frame_bank_i;
            uop_sb_o.rd_bank      = BANK_WORK;
            uop_sb_o.guest_commit = 1'b1;
          end
          3'd1: begin // local.set -> ADDI frame_bank[idx], TOS, 0 (pop 1)
            need_ops_o            = 2'd1;
            stack_delta_o         = -3'sd1;
            uop_valid_o           = 1'b1;
            uop_insn32_o          = rv_enc_i(12'd0, tos_r_i, 3'b000, cur_ir_i[24:20], mosaic_pkg::OP_IMM);
            uop_sb_o.r1_bank      = BANK_WORK;
            uop_sb_o.rd_bank      = frame_bank_i;
            uop_sb_o.guest_commit = 1'b1;
          end
          3'd2: begin // local.tee -> ADDI frame_bank[idx], TOS, 0 (pop 0)
            need_ops_o            = 2'd1;
            stack_delta_o         = 3'sd0;
            uop_valid_o           = 1'b1;
            uop_insn32_o          = rv_enc_i(12'd0, tos_r_i, 3'b000, cur_ir_i[24:20], mosaic_pkg::OP_IMM);
            uop_sb_o.r1_bank      = BANK_WORK;
            uop_sb_o.rd_bank      = frame_bank_i;
            uop_sb_o.guest_commit = 1'b1;
          end
          3'd4: begin // global.get -> ADDI push_r, Bank1[1 + gidx], 0
            need_push_o           = 1'b1;
            stack_delta_o         = 3'sd1;
            uop_valid_o           = 1'b1;
            uop_insn32_o          = rv_enc_i(12'd0, 5'd1 + {2'd0, const_val_i[2:0]}, 3'b000, push_r_i, mosaic_pkg::OP_IMM);
            uop_sb_o.guest_commit = 1'b1;
          end
          3'd5: begin // global.set -> ADDI Bank1[1 + gidx], TOS, 0
            need_ops_o            = 2'd1;
            stack_delta_o         = -3'sd1;
            uop_valid_o           = 1'b1;
            uop_insn32_o          = rv_enc_i(12'd0, tos_r_i, 3'b000, 5'd1 + {2'd0, const_val_i[2:0]}, mosaic_pkg::OP_IMM);
            uop_sb_o.guest_commit = 1'b1;
          end
          3'd6: begin // memory.size -> ADDI push_r, x0, mem_pages
            need_push_o           = 1'b1;
            stack_delta_o         = 3'sd1;
            uop_valid_o           = 1'b1;
            uop_insn32_o          = rv_enc_i(12'd0, REG_ZERO, 3'b000, push_r_i, mosaic_pkg::OP_IMM);
            uop_sb_o.imm_override = 1'b1;
            uop_sb_o.imm_val      = {48'd0, mem_pages_i};
            uop_sb_o.guest_commit = 1'b1;
          end
          3'd7: begin // memory.grow: step 0 reads TOS, step 1 writes old_pages or -1
            need_ops_o    = 2'd1;
            stack_delta_o = 3'sd0;
            uop_valid_o   = 1'b1;
            if (step_i == 4'd0) begin
              uop_insn32_o   = rv_enc_i(12'd0, tos_r_i, 3'b000, REG_ZERO, mosaic_pkg::OP_IMM);
              uop_is_last_o  = 1'b0;
              uop_cap_grow_o = 1'b1;
            end else begin
              uop_insn32_o          = rv_enc_i(12'd0, REG_ZERO, 3'b000, tos_r_i, mosaic_pkg::OP_IMM);
              uop_sb_o.imm_override = 1'b1;
              uop_sb_o.imm_val      = (imm_fn_ov_i == 2'd1) ? {48'd0, const_val_i[15:0]} : 64'h0000_0000_FFFF_FFFF;
              uop_sb_o.guest_commit = 1'b1;
              uop_is_last_o         = 1'b1;
            end
          end
          default: ;
        endcase
      end

      // ---------------------------------------------------------------------
      // c0_f3 == 3: Linear Memory Load / Store -> 1 RV64I Load/Store + Inline I08!
      // ---------------------------------------------------------------------
      3'd3: begin
        uop_valid_o           = 1'b1;
        uop_sb_o.is_linmem    = 1'b1;
        uop_sb_o.imm_override = 1'b1;
        uop_sb_o.imm_val      = {32'd0, const_val_i[31:0]};
        uop_sb_o.guest_commit = 1'b1;
        if (cur_ir_i[15]) begin // Store: NOS=eff_off, TOS=wval
          need_ops_o    = 2'd2;
          stack_delta_o = -3'sd2;
          uop_insn32_o  = rv_enc_s(12'd0, tos_r_i, nos_r_i, {1'b0, cur_ir_i[18:17]}, mosaic_pkg::OP_STORE);
        end else begin // Load: TOS=eff_off -> TOS
          need_ops_o      = 2'd1;
          stack_delta_o   = 3'sd0;
          uop_sb_o.zext32 = !cur_ir_i[20];
          uop_insn32_o    = rv_enc_i(12'd0, tos_r_i, {!cur_ir_i[16] && (cur_ir_i[19:17] != 3'd3), cur_ir_i[18:17]},
                                     tos_r_i, mosaic_pkg::OP_LOAD);
        end
      end

      // ---------------------------------------------------------------------
      // c0_f3 == 6: Register-Bank Guest ISA (Bank 2 = r0..r15, Shared mosaic_alu + Flag-Taps!)
      // ---------------------------------------------------------------------
      3'd6: begin
        if (g32_alu_uni_c) begin
          // Unified 16-bit (`c0_sub=0`) + 32-bit Shifted-Reg (`5`), Mod-Imm (`6`), Reg-Shift (`8`) ALU/Shift!
          uop_valid_o     = 1'b1;
          uop_sb_o.zext32 = 1'b1;
          if (g32_sr_movsh_c && g32_is_rotx_c) begin
            // Standalone 32b rotate-right-with-carry (`st2==3, sh5==0`): {saved_cin_i, Rm[31:1]}, C_out=Rm[0] when S=1!
            if (step_i == 4'd0) begin
              uop_sb_o.r1_bank = BANK_GREG;
              uop_sb_o.rd_bank = BANK_WORK;
              uop_sb_o.wr_nzcv = g_setfl_c ? 3'd5 : 3'd0; // SRLIW #1 sets C = Rm[0] (exact!)
              uop_insn32_o     = rv_enc_i({7'b0000000, 5'd1}, {1'b0, g_hw1_c[3:0]}, 3'b101, REG_T0, mosaic_pkg::OP_IMM_32);
              uop_is_last_o    = 1'b0;
            end else begin
              uop_sb_o.r1_bank      = BANK_WORK;
              uop_sb_o.rd_bank      = g_dst_bank_v;
              uop_sb_o.imm_override = 1'b1;
              uop_sb_o.imm_val      = {32'd0, saved_cin_i, 31'd0};
              uop_sb_o.wr_nzcv      = g_setfl_c ? 3'd3 : 3'd0; // Exact N/Z on final {C_in, Rm[31:1]}, preserves C=Rm[0]!
              uop_insn32_o          = rv_enc_i(12'd0, REG_T0, 3'b110, g_dst_v, mosaic_pkg::OP_IMM); // ORI
              uop_is_last_o         = 1'b1;
              uop_sb_o.guest_commit = !g_wr_pc_v;
              uop_cap_pc_o          = g_wr_pc_v;
            end
          end else if (g32_sr_has_sh_c && g32_is_rotx_c && (step_i < 4'd2)) begin
            // Steps 0..1 of 32b Shifted-Register ALU with rotate-right-with-carry (`st2==3, sh5==0`):
            //   Step 0: SRLIW REG_T0, Rm, 1 (sets C=Rm[0] ONLY for logical S=1; leaves C_in intact for ADC/SBC!)
            //   Step 1: ORI   REG_T0, REG_T0, {saved_cin_i, 31'd0}
            uop_is_last_o = 1'b0;
            if (step_i == 4'd0) begin
              uop_sb_o.r1_bank = BANK_GREG;
              uop_sb_o.rd_bank = BANK_WORK;
              uop_sb_o.wr_nzcv = (g_setfl_c && alu_is_log_v) ? 3'd5 : 3'd0;
              uop_insn32_o     = rv_enc_i({7'b0000000, 5'd1}, {1'b0, g_hw1_c[3:0]}, 3'b101, REG_T0, mosaic_pkg::OP_IMM_32);
            end else begin
              uop_sb_o.r1_bank      = BANK_WORK;
              uop_sb_o.rd_bank      = BANK_WORK;
              uop_sb_o.imm_override = 1'b1;
              uop_sb_o.imm_val      = {32'd0, saved_cin_i, 31'd0};
              uop_sb_o.wr_nzcv      = 3'd0;
              uop_insn32_o          = rv_enc_i(12'd0, REG_T0, 3'b110, REG_T0, mosaic_pkg::OP_IMM); // ORI
            end
          end else if (g32_sr_has_sh_c && (step_i == 4'd0)) begin
            // Step 0 of 32b Shifted-Register ALU: shift Rm -> REG_T0 (with exact logical shifter C-out if S=1!)
            uop_sb_o.r1_bank = BANK_GREG;
            uop_sb_o.rd_bank = BANK_WORK;
            uop_is_last_o    = 1'b0;
            if ((g32_st2_c == 2'd1) && (g32_sh5_c == 5'd0)) begin // LSR #32 -> 0, C=Rm[31]
              if (g_setfl_c && alu_is_log_v && p1_stream_en_c) begin
                uop_sb_o.wr_nzcv = 3'd4;
                uop_insn32_o     = rv_enc_i(12'd31, {1'b0, g_hw1_c[3:0]}, 3'b101, REG_ZERO, mosaic_pkg::OP_IMM_32);
                p1_valid_o       = 1'b1;
                p1_sb_o.r1_bank  = BANK_WORK;
                p1_sb_o.rd_bank  = BANK_WORK;
                p1_insn32_o      = rv_enc_i(12'd0, REG_ZERO, 3'b000, REG_T0, mosaic_pkg::OP_IMM);
              end else begin
                uop_sb_o.r1_bank = BANK_WORK;
                uop_insn32_o     = rv_enc_i(12'd0, REG_ZERO, 3'b000, REG_T0, mosaic_pkg::OP_IMM);
              end
            end else if ((g32_st2_c == 2'd2) && (g32_sh5_c == 5'd0)) begin // ASR #32 -> SRAIW 31, C=Rm[31]
              uop_sb_o.wr_nzcv = (g_setfl_c && alu_is_log_v) ? 3'd6 : 3'd0;
              uop_insn32_o     = rv_enc_i({7'b0100000, 5'd31}, {1'b0, g_hw1_c[3:0]}, 3'b101, REG_T0, mosaic_pkg::OP_IMM_32);
            end else if (g32_st2_c == 2'd3) begin // ROR #1..31 -> RORIW, C=res[31]
              uop_sb_o.wr_nzcv = (g_setfl_c && alu_is_log_v) ? 3'd6 : 3'd0;
              uop_insn32_o     = rv_enc_i({7'b0110000, g32_sh5_c}, {1'b0, g_hw1_c[3:0]}, 3'b101, REG_T0, mosaic_pkg::OP_IMM_32);
            end else begin // LSL/LSR/ASR #1..31 -> SLLIW/SRLIW/SRAIW, exact shift C-out!
              uop_sb_o.wr_nzcv = (g_setfl_c && alu_is_log_v) ? 3'd5 : 3'd0;
              uop_insn32_o     = (g32_st2_c == 2'd0)
                               ? rv_enc_i({7'b0000000, g32_sh5_c}, {1'b0, g_hw1_c[3:0]}, 3'b001, REG_T0, mosaic_pkg::OP_IMM_32)
                               : (g32_st2_c == 2'd1)
                               ? rv_enc_i({7'b0000000, g32_sh5_c}, {1'b0, g_hw1_c[3:0]}, 3'b101, REG_T0, mosaic_pkg::OP_IMM_32)
                               : rv_enc_i({7'b0100000, g32_sh5_c}, {1'b0, g_hw1_c[3:0]}, 3'b101, REG_T0, mosaic_pkg::OP_IMM_32);
            end
          end else if (g32_mi_rsb_nz_c && (step_i == 4'd0)) begin
            // Step 0 of 32b RSB Rd, Rn, #imm (imm != 0): load imm -> REG_T0
            uop_sb_o.r1_bank      = BANK_WORK;
            uop_sb_o.rd_bank      = BANK_WORK;
            uop_sb_o.imm_override = 1'b1;
            uop_sb_o.imm_val      = {32'd0, g32_mod_imm_c};
            uop_insn32_o          = rv_enc_i(12'd0, REG_ZERO, 3'b000, REG_T0, mosaic_pkg::OP_IMM);
            uop_is_last_o         = 1'b0;
          end else if (g32_mi_rot_c && (step_i == 4'd0)) begin
            // Step 0 of 32b rotated mod-imm logical with S=1: set C = mod_imm[31]
            uop_sb_o.r1_bank      = BANK_WORK;
            uop_sb_o.rd_bank      = BANK_WORK;
            uop_sb_o.imm_override = 1'b1;
            uop_sb_o.imm_val      = {63'd0, g32_mod_imm_c[31]};
            uop_sb_o.wr_nzcv      = 3'd4;
            uop_insn32_o          = rv_enc_i(12'd0, REG_ZERO, 3'b000, REG_ZERO, mosaic_pkg::OP_IMM);
            uop_is_last_o         = 1'b0;
          end else unique case (g_fn_c)
              4'd0: begin // MOV / ADR
                uop_sb_o.r1_bank      = alu_uimm_v ? BANK_WORK : alu_r2_bk_v;
                uop_sb_o.rd_bank      = g_dst_bank_v;
                uop_sb_o.imm_override = alu_uimm_v;
                uop_sb_o.imm_val      = {32'd0, alu_imm32_v};
                uop_sb_o.wr_nzcv      = g_setfl_c ? 3'd3 : 3'd0;
                uop_insn32_o          = rv_enc_i(12'd0, alu_uimm_v ? REG_ZERO : alu_rb_v, 3'b000, g_dst_v, mosaic_pkg::OP_IMM);
                uop_sb_o.guest_commit = !g_wr_pc_v;
                uop_cap_pc_o          = g_wr_pc_v;
              end

              4'd1, 4'd13: begin // ADD / ADDS / CMN / ADCS (1-cyc exact 4-flag in stream; Flag-Tap for ADCS/slow!)
                uop_sb_o.r1_bank      = alu_r1_bk_v;
                uop_sb_o.r2_bank      = alu_r2_bk_v;
                uop_sb_o.imm_override = alu_uimm_v;
                uop_sb_o.imm_val      = {32'd0, alu_imm32_v};
                if (g32_sr_zba_c) begin
                  // 1-cycle Zba SH1ADD/SH2ADD/SH3ADD: (Rm << sh) + Rn with zext32!
                  uop_sb_o.r1_bank      = BANK_GREG;
                  uop_sb_o.r2_bank      = BANK_GREG;
                  uop_sb_o.rd_bank      = BANK_GREG;
                  uop_sb_o.imm_override = 1'b0;
                  uop_insn32_o          = rv_enc_r(7'b0010000, g_ra_c, g_rb_c,
                                                   (g32_sh5_c == 5'd1) ? 3'b010 : (g32_sh5_c == 5'd2) ? 3'b100 : 3'b110,
                                                   g_rd_c, mosaic_pkg::OP_MUL_DIV);
                  uop_is_last_o         = 1'b1;
                  uop_sb_o.guest_commit = 1'b1;
                end else if (is_stream_i && (g_fn_c == 4'd1)) begin
                  uop_sb_o.rd_bank      = g_dst_bank_v;
                  uop_sb_o.wr_nzcv      = g_setfl_c ? 3'd7 : 3'd0;
                  uop_insn32_o          = alu_uimm_v
                                        ? rv_enc_i(12'd0, alu_ra_v, 3'b000, g_dst_v, mosaic_pkg::OP_IMM)
                                        : rv_enc_r(7'b0000000, alu_rb_v, alu_ra_v, 3'b000, g_dst_v, mosaic_pkg::OP_MUL_DIV);
                  uop_is_last_o         = 1'b1;
                  uop_sb_o.guest_commit = !g_wr_pc_v;
                  uop_cap_pc_o          = g_wr_pc_v;
                end else if (g_setfl_c && (alu_step_v == 4'd0)) begin
                  uop_sb_o.rd_bank      = BANK_WORK;
                  uop_sb_o.alu_ext_v    = 1'b1;
                  uop_sb_o.alu_ext_op   = ALU_EXT_ALU_FLAGS_ADD;
                  uop_sb_o.alu_cin      = (g_fn_c == 4'd13) ? nzcv_i[1] : 1'b0;
                  uop_sb_o.wr_nzcv      = 3'd1;
                  uop_insn32_o          = alu_uimm_v
                                        ? rv_enc_i(12'd0, alu_ra_v, 3'b000, REG_ZERO, mosaic_pkg::OP_IMM)
                                        : rv_enc_r(7'b0000000, alu_rb_v, alu_ra_v, 3'b000, REG_ZERO, mosaic_pkg::OP_MUL_DIV);
                  uop_is_last_o         = !g_wrrd_c;
                  uop_sb_o.guest_commit = !g_wrrd_c;
                end else begin
                  uop_sb_o.rd_bank      = g_dst_bank_v;
                  uop_sb_o.alu_ext_v    = (g_fn_c == 4'd13);
                  uop_sb_o.alu_ext_op   = ALU_EXT_ADD_CARRY;
                  uop_sb_o.alu_cin      = g_setfl_c ? saved_cin_i : nzcv_i[1];
                  uop_insn32_o          = alu_uimm_v
                                        ? rv_enc_i(12'd0, alu_ra_v, 3'b000, g_dst_v, mosaic_pkg::OP_IMM)
                                        : rv_enc_r(7'b0000000, alu_rb_v, alu_ra_v, 3'b000, g_dst_v, mosaic_pkg::OP_MUL_DIV);
                  uop_is_last_o         = 1'b1;
                  uop_sb_o.guest_commit = !g_wr_pc_v;
                  uop_cap_pc_o          = g_wr_pc_v;
                end
              end

              4'd2, 4'd14: begin // SUB / SUBS / CMP / SBCS (1-cyc exact 4-flag in stream; Flag-Tap for SBCS/slow!)
                uop_sb_o.r1_bank      = alu_r1_bk_v;
                uop_sb_o.r2_bank      = alu_r2_bk_v;
                uop_sb_o.imm_override = alu_uimm_v;
                uop_sb_o.imm_val      = {32'd0, alu_imm32_v};
                if (is_stream_i && (g_fn_c == 4'd2)) begin
                  uop_sb_o.rd_bank      = g_dst_bank_v;
                  uop_sb_o.wr_nzcv      = g_setfl_c ? 3'd7 : 3'd0;
                  uop_insn32_o          = rv_enc_r(7'b0100000, alu_rb_v, alu_ra_v, 3'b000, g_dst_v, mosaic_pkg::OP_MUL_DIV);
                  uop_is_last_o         = 1'b1;
                  uop_sb_o.guest_commit = !g_wr_pc_v;
                  uop_cap_pc_o          = g_wr_pc_v;
                end else if (g_setfl_c && (alu_step_v == 4'd0)) begin
                  uop_sb_o.rd_bank      = BANK_WORK;
                  uop_sb_o.alu_ext_v    = 1'b1;
                  uop_sb_o.alu_ext_op   = ALU_EXT_ALU_FLAGS_SUB;
                  uop_sb_o.alu_cin      = (g_fn_c == 4'd14) ? !nzcv_i[1] : 1'b0;
                  uop_sb_o.wr_nzcv      = 3'd2;
                  uop_insn32_o          = alu_uimm_v
                                        ? rv_enc_i(12'd0, alu_ra_v, 3'b000, REG_ZERO, mosaic_pkg::OP_IMM)
                                        : rv_enc_r(7'b0100000, alu_rb_v, alu_ra_v, 3'b000, REG_ZERO, mosaic_pkg::OP_MUL_DIV);
                  uop_is_last_o         = !g_wrrd_c;
                  uop_sb_o.guest_commit = !g_wrrd_c;
                end else begin
                  uop_sb_o.rd_bank      = g_dst_bank_v;
                  uop_sb_o.alu_ext_v    = (g_fn_c == 4'd14) || alu_uimm_v;
                  uop_sb_o.alu_ext_op   = ALU_EXT_SUB_BORROW;
                  uop_sb_o.alu_cin      = (g_fn_c == 4'd14) ? !(g_setfl_c ? saved_cin_i : nzcv_i[1]) : 1'b0;
                  uop_insn32_o          = alu_uimm_v
                                        ? rv_enc_i(12'd0, alu_ra_v, 3'b000, g_dst_v, mosaic_pkg::OP_IMM)
                                        : rv_enc_r(7'b0100000, alu_rb_v, alu_ra_v, 3'b000, g_dst_v, mosaic_pkg::OP_MUL_DIV);
                  uop_is_last_o         = 1'b1;
                  uop_sb_o.guest_commit = !g_wr_pc_v;
                  uop_cap_pc_o          = g_wr_pc_v;
                end
              end

              4'd11: begin // RSBS / NEG (0 - rb -> 1-cyc exact 4-flag in stream!)
                uop_sb_o.r1_bank = BANK_WORK;
                uop_sb_o.r2_bank = alu_r2_bk_v;
                if (is_stream_i) begin
                  uop_sb_o.rd_bank      = g_dst_bank_v;
                  uop_sb_o.wr_nzcv      = g_setfl_c ? 3'd7 : 3'd0;
                  uop_insn32_o          = rv_enc_r(7'b0100000, alu_rb_v, REG_ZERO, 3'b000, g_dst_v, mosaic_pkg::OP_MUL_DIV);
                  uop_is_last_o         = 1'b1;
                  uop_sb_o.guest_commit = 1'b1;
                end else if (g_setfl_c && (alu_step_v == 4'd0)) begin
                  uop_sb_o.rd_bank    = BANK_WORK;
                  uop_sb_o.alu_ext_v  = 1'b1;
                  uop_sb_o.alu_ext_op = ALU_EXT_ALU_FLAGS_SUB;
                  uop_sb_o.alu_cin    = 1'b0;
                  uop_sb_o.wr_nzcv    = 3'd2;
                  uop_insn32_o        = rv_enc_r(7'b0100000, alu_rb_v, REG_ZERO, 3'b000, REG_ZERO, mosaic_pkg::OP_MUL_DIV);
                  uop_is_last_o       = !g_wrrd_c;
                  uop_sb_o.guest_commit = !g_wrrd_c;
                end else begin
                  uop_sb_o.rd_bank      = g_dst_bank_v;
                  uop_insn32_o          = rv_enc_r(7'b0100000, alu_rb_v, REG_ZERO, 3'b000, g_dst_v, mosaic_pkg::OP_MUL_DIV);
                  uop_is_last_o         = 1'b1;
                  uop_sb_o.guest_commit = 1'b1;
                end
              end

              4'd3, 4'd4, 4'd5, 4'd10, 4'd12: begin // AND/TST, ORR/ORN, EOR/TEQ, MVN (XNOR), BIC (ANDN)
                uop_sb_o.r1_bank      = (g_fn_c == 4'd10) ? BANK_WORK : alu_r1_bk_v;
                uop_sb_o.r2_bank      = alu_r2_bk_v;
                uop_sb_o.rd_bank      = g_dst_bank_v;
                uop_sb_o.imm_override = alu_uimm_v;
                uop_sb_o.imm_val      = {32'd0, alu_imm32_v};
                uop_sb_o.wr_nzcv      = g_setfl_c ? 3'd3 : 3'd0;
                uop_sb_o.guest_commit = 1'b1;
                unique case (g_fn_c)
                  4'd3:    uop_insn32_o = rv_enc_r(7'b0000000, alu_rb_v, alu_ra_v, 3'b111, g_dst_v, mosaic_pkg::OP_MUL_DIV); // AND
                  4'd4:    uop_insn32_o = g32_is_orn_c
                                        ? rv_enc_r(7'b0100000, alu_rb_v, alu_ra_v, 3'b110, g_dst_v, mosaic_pkg::OP_MUL_DIV)  // ORN
                                        : rv_enc_r(7'b0000000, alu_rb_v, alu_ra_v, 3'b110, g_dst_v, mosaic_pkg::OP_MUL_DIV); // OR
                  4'd5:    uop_insn32_o = rv_enc_r(7'b0000000, alu_rb_v, alu_ra_v, 3'b100, g_dst_v, mosaic_pkg::OP_MUL_DIV); // XOR
                  4'd10:   uop_insn32_o = rv_enc_r(7'b0100000, alu_rb_v, REG_ZERO, 3'b100, g_dst_v, mosaic_pkg::OP_MUL_DIV); // XNOR
                  default: uop_insn32_o = rv_enc_r(7'b0100000, alu_rb_v, alu_ra_v, 3'b111, g_dst_v, mosaic_pkg::OP_MUL_DIV); // ANDN
                endcase
              end

              4'd9: begin // MULS -> Shared 16-DSP u_muldiv (MULW)!
                uop_sb_o.r1_bank      = BANK_GREG;
                uop_sb_o.r2_bank      = BANK_GREG;
                uop_sb_o.rd_bank      = g_dst_bank_v;
                uop_sb_o.wr_nzcv      = g_setfl_c ? 3'd3 : 3'd0;
                uop_insn32_o          = rv_enc_r(7'b0000001, g_rb_c, g_ra_c, 3'b000, g_dst_v, mosaic_pkg::OP_32);
                uop_sb_o.guest_commit = 1'b1;
              end

              // Shifts & Rotate (6=LSL, 7=LSR, 8=ASR, 15=ROR) -> Shared mosaic_alu funnel shifter!
              // v4.6:
              //   * Immediate shifts #1..31 in stream: 1 single Pipe-0 uop (`wr_nzcv=3'd5`, Pipe-1 FREE for T2/T2-Swap/F2!)
              //   * Variable reg-shifts in stream: ZERO `FE_CAP_SH` stall!
              //       - ROR reg: 1-cyc `RORW` (`wr_nzcv=6` preserves C on sh8==0)
              //       - LSL/LSR reg: 2-cyc `SLLW/SRLW` (exact C via `wr_nzcv=5`) + P1 `ANDI 0xE0` -> `CZERO.NEZ` (exact NZ)
              //       - ASR reg: 3-cyc `SRAW x0` (exact C via `wr_nzcv=5`) + P1 `ANDI 0xFF` -> `MINU 31` -> `SRAW` (exact NZ)
              4'd6, 4'd7, 4'd8, 4'd15: begin
                if (!g_uimm_c && p1_stream_en_c) begin
                  if (g_fn_c == 4'd15) begin // Variable RORS: 1-cycle RORW!
                    uop_sb_o.r1_bank      = BANK_GREG;
                    uop_sb_o.r2_bank      = BANK_GREG;
                    uop_sb_o.rd_bank      = g_dst_bank_v;
                    uop_sb_o.wr_nzcv      = g_setfl_c ? 3'd6 : 3'd0;
                    uop_insn32_o          = rv_enc_r(7'b0110000, g_rb_c, g_ra_c, 3'b101, g_dst_v, mosaic_pkg::OP_32);
                    uop_is_last_o         = 1'b1;
                    uop_sb_o.guest_commit = 1'b1;
                  end else if ((g_fn_c == 4'd6) || (g_fn_c == 4'd7)) begin // Variable LSLS / LSRS: 2 cycles!
                    if (step_i == 4'd0) begin
                      uop_sb_o.r1_bank = BANK_GREG;
                      uop_sb_o.r2_bank = BANK_GREG;
                      uop_sb_o.rd_bank = BANK_WORK;
                      uop_sb_o.wr_nzcv = g_setfl_c ? 3'd5 : 3'd0;
                      uop_insn32_o     = (g_fn_c == 4'd6)
                                       ? rv_enc_r(7'b0000000, g_rb_c, g_ra_c, 3'b001, REG_T0, mosaic_pkg::OP_32)
                                       : rv_enc_r(7'b0000000, g_rb_c, g_ra_c, 3'b101, REG_T0, mosaic_pkg::OP_32);
                      p1_valid_o       = 1'b1;
                      p1_sb_o.r1_bank  = BANK_GREG;
                      p1_sb_o.rd_bank  = BANK_WORK;
                      p1_sb_o.zext32   = 1'b1;
                      p1_insn32_o      = rv_enc_i(12'h0E0, g_rb_c, 3'b111, REG_T1, mosaic_pkg::OP_IMM);
                      uop_is_last_o    = 1'b0;
                      step_inc_o       = 2'd2;
                    end else begin
                      uop_sb_o.r1_bank      = BANK_WORK;
                      uop_sb_o.r2_bank      = BANK_WORK;
                      uop_sb_o.rd_bank      = g_dst_bank_v;
                      uop_sb_o.wr_nzcv      = g_setfl_c ? 3'd3 : 3'd0;
                      uop_insn32_o          = rv_enc_r(7'b0000111, REG_T1, REG_T0, 3'b111, g_dst_v, mosaic_pkg::OP_MUL_DIV); // CZERO.NEZ
                      uop_is_last_o         = 1'b1;
                      uop_sb_o.guest_commit = 1'b1;
                    end
                  end else begin // Variable ASRS (g_fn_c == 4'd8): 3 cycles!
                    if (step_i == 4'd0) begin
                      uop_sb_o.r1_bank = BANK_GREG;
                      uop_sb_o.r2_bank = BANK_GREG;
                      uop_sb_o.rd_bank = BANK_WORK;
                      uop_sb_o.wr_nzcv = g_setfl_c ? 3'd5 : 3'd0;
                      uop_insn32_o     = rv_enc_r(7'b0100000, g_rb_c, g_ra_c, 3'b101, REG_ZERO, mosaic_pkg::OP_32);
                      p1_valid_o       = 1'b1;
                      p1_sb_o.r1_bank  = BANK_GREG;
                      p1_sb_o.rd_bank  = BANK_WORK;
                      p1_sb_o.zext32   = 1'b1;
                      p1_insn32_o      = rv_enc_i(12'h0FF, g_rb_c, 3'b111, REG_T0, mosaic_pkg::OP_IMM);
                      uop_is_last_o    = 1'b0;
                      step_inc_o       = 2'd2;
                    end else if (step_i == 4'd2) begin
                      uop_sb_o.r1_bank      = BANK_WORK;
                      uop_sb_o.r2_bank      = BANK_WORK;
                      uop_sb_o.rd_bank      = BANK_WORK;
                      uop_sb_o.imm_override = 1'b1;
                      uop_sb_o.imm_val      = 64'd31;
                      uop_insn32_o          = rv_enc_r(7'b0000101, REG_ZERO, REG_T0, 3'b101, REG_T0, mosaic_pkg::OP_MUL_DIV); // MINU t0, t0, 31
                      uop_is_last_o         = 1'b0;
                      step_inc_o            = 2'd1;
                    end else begin
                      uop_sb_o.r1_bank      = BANK_GREG;
                      uop_sb_o.r2_bank      = BANK_WORK;
                      uop_sb_o.rd_bank      = g_dst_bank_v;
                      uop_sb_o.wr_nzcv      = g_setfl_c ? 3'd3 : 3'd0;
                      uop_insn32_o          = rv_enc_r(7'b0100000, REG_T0, g_ra_c, 3'b101, g_dst_v, mosaic_pkg::OP_32); // SRAW
                      uop_is_last_o         = 1'b1;
                      uop_sb_o.guest_commit = 1'b1;
                    end
                  end
                end else if (!g_uimm_c && (step_i == 4'd0)) begin
                  // Slow non-stream fallback: capture sh8 = rb[7:0] via ANDI x0, rb, 0xFF
                  uop_sb_o.r1_bank = BANK_GREG;
                  uop_sb_o.rd_bank = BANK_WORK;
                  uop_insn32_o     = rv_enc_i(12'h0FF, g_rb_c, 3'b111, REG_ZERO, mosaic_pkg::OP_IMM);
                  uop_is_last_o    = 1'b0;
                  uop_cap_sh_o     = 1'b1;
                end else begin
                  // Immediate shift execution (or slow fallback step 1+)
                  is_c_step_v = g_setfl_c && (g_uimm_c ? (step_i == 4'd0) : (step_i == 4'd1));
                  uop_sb_o.r1_bank = BANK_GREG;
                  if (sh_eff_v == 8'd0) begin
                    // sh == 0: result = ga, C unchanged, update NZ
                    uop_sb_o.rd_bank      = g_dst_bank_v;
                    uop_sb_o.wr_nzcv      = g_setfl_c ? 3'd3 : 3'd0;
                    uop_insn32_o          = rv_enc_i(12'd0, g_ra_c, 3'b000, g_dst_v, mosaic_pkg::OP_IMM);
                    uop_is_last_o         = 1'b1;
                    uop_sb_o.guest_commit = 1'b1;
                  end else if (g_fn_c == 4'd15) begin // RORS imm
                    if (sh5_v == 5'd0) begin
                      if (is_c_step_v && is_stream_i) begin
                        uop_sb_o.rd_bank      = g_dst_bank_v;
                        uop_sb_o.wr_nzcv      = 3'd6; // res = ga, N/Z + C=res[31]=ga[31] in 1 single uop!
                        uop_insn32_o          = rv_enc_i(12'd0, g_ra_c, 3'b000, g_dst_v, mosaic_pkg::OP_IMM);
                        uop_is_last_o         = 1'b1;
                        uop_sb_o.guest_commit = 1'b1;
                      end else if (is_c_step_v) begin
                        uop_sb_o.rd_bank = BANK_WORK;
                        uop_sb_o.wr_nzcv = 3'd4;
                        uop_insn32_o     = rv_enc_i(12'd31, g_ra_c, 3'b101, REG_ZERO, mosaic_pkg::OP_IMM_32);
                        uop_is_last_o    = 1'b0;
                      end else begin
                        uop_sb_o.rd_bank      = g_dst_bank_v;
                        uop_sb_o.wr_nzcv      = g_setfl_c ? 3'd3 : 3'd0;
                        uop_insn32_o          = rv_enc_i(12'd0, g_ra_c, 3'b000, g_dst_v, mosaic_pkg::OP_IMM);
                        uop_is_last_o         = 1'b1;
                        uop_sb_o.guest_commit = 1'b1;
                      end
                    end else begin
                      uop_sb_o.rd_bank      = g_dst_bank_v;
                      uop_sb_o.wr_nzcv      = g_setfl_c ? 3'd6 : 3'd0;
                      uop_insn32_o          = rv_enc_i({7'b0110000, sh5_v}, g_ra_c, 3'b101, g_dst_v, mosaic_pkg::OP_IMM_32);
                      uop_is_last_o         = 1'b1;
                      uop_sb_o.guest_commit = 1'b1;
                    end
                  end else if (sh_eff_v < 8'd32) begin // LSL/LSR/ASR with 1..31 -> 1-uop P0 in stream (Pipe-1 FREE!)
                    sh_cpos_v = (g_fn_c == 4'd6) ? (5'd0 - sh5_v) : (sh5_v - 5'd1);
                    if (is_stream_i) begin
                      uop_sb_o.rd_bank      = g_dst_bank_v;
                      uop_sb_o.wr_nzcv      = g_setfl_c ? 3'd5 : 3'd0;
                      uop_insn32_o          = (g_fn_c == 4'd6)
                                            ? rv_enc_i({7'b0000000, sh5_v}, g_ra_c, 3'b001, g_dst_v, mosaic_pkg::OP_IMM_32)
                                            : (g_fn_c == 4'd7)
                                            ? rv_enc_i({7'b0000000, sh5_v}, g_ra_c, 3'b101, g_dst_v, mosaic_pkg::OP_IMM_32)
                                            : rv_enc_i({7'b0100000, sh5_v}, g_ra_c, 3'b101, g_dst_v, mosaic_pkg::OP_IMM_32);
                      uop_is_last_o         = 1'b1;
                      uop_sb_o.guest_commit = 1'b1;
                    end else if (is_c_step_v) begin
                      uop_sb_o.rd_bank = BANK_WORK;
                      uop_sb_o.wr_nzcv = 3'd4;
                      uop_insn32_o     = rv_enc_i({7'b0000000, sh_cpos_v}, g_ra_c, 3'b101, REG_ZERO, mosaic_pkg::OP_IMM_32);
                      uop_is_last_o    = 1'b0;
                    end else begin
                      uop_sb_o.rd_bank      = g_dst_bank_v;
                      uop_sb_o.wr_nzcv      = g_setfl_c ? 3'd3 : 3'd0;
                      uop_insn32_o          = (g_fn_c == 4'd6)
                                            ? rv_enc_i({7'b0000000, sh5_v}, g_ra_c, 3'b001, g_dst_v, mosaic_pkg::OP_IMM_32)
                                            : (g_fn_c == 4'd7)
                                            ? rv_enc_i({7'b0000000, sh5_v}, g_ra_c, 3'b101, g_dst_v, mosaic_pkg::OP_IMM_32)
                                            : rv_enc_i({7'b0100000, sh5_v}, g_ra_c, 3'b101, g_dst_v, mosaic_pkg::OP_IMM_32);
                      uop_is_last_o         = 1'b1;
                      uop_sb_o.guest_commit = 1'b1;
                    end
                  end else if (g_fn_c == 4'd8) begin // ASR >= 32 -> SRAIW rd, ga, 31 (C = res[31] = ga[31] + NZ!)
                    uop_sb_o.rd_bank      = g_dst_bank_v;
                    uop_sb_o.wr_nzcv      = g_setfl_c ? (is_stream_i ? 3'd6 : 3'd5) : 3'd0;
                    uop_insn32_o          = rv_enc_i({7'b0100000, 5'd31}, g_ra_c, 3'b101, g_dst_v, mosaic_pkg::OP_IMM_32);
                    uop_is_last_o         = 1'b1;
                    uop_sb_o.guest_commit = 1'b1;
                  end else if (sh_eff_v == 8'd32) begin // LSL/LSR == 32: res = 0, C = ga[0] (LSL) or ga[31] (LSR)
                    if (is_c_step_v && p1_stream_en_c) begin
                      uop_sb_o.rd_bank      = BANK_WORK;
                      uop_sb_o.wr_nzcv      = 3'd4;
                      uop_insn32_o          = (g_fn_c == 4'd6)
                                            ? rv_enc_i(12'd0,  g_ra_c, 3'b101, REG_ZERO, mosaic_pkg::OP_IMM_32)
                                            : rv_enc_i(12'd31, g_ra_c, 3'b101, REG_ZERO, mosaic_pkg::OP_IMM_32);
                      uop_is_last_o         = 1'b1;
                      uop_sb_o.guest_commit = 1'b1;
                      p1_valid_o            = 1'b1;
                      p1_sb_o.r1_bank       = BANK_WORK;
                      p1_sb_o.rd_bank       = g_dst_bank_v;
                      p1_sb_o.zext32        = 1'b1;
                      p1_sb_o.wr_nzcv       = 3'd3;
                      p1_insn32_o           = rv_enc_i(12'd0, REG_ZERO, 3'b000, g_dst_v, mosaic_pkg::OP_IMM);
                    end else if (is_c_step_v) begin
                      uop_sb_o.rd_bank = BANK_WORK;
                      uop_sb_o.wr_nzcv = 3'd4;
                      uop_insn32_o     = (g_fn_c == 4'd6)
                                       ? rv_enc_i(12'd0,  g_ra_c, 3'b101, REG_ZERO, mosaic_pkg::OP_IMM_32)
                                       : rv_enc_i(12'd31, g_ra_c, 3'b101, REG_ZERO, mosaic_pkg::OP_IMM_32);
                      uop_is_last_o    = 1'b0;
                    end else begin
                      uop_sb_o.r1_bank      = BANK_WORK;
                      uop_sb_o.rd_bank      = g_dst_bank_v;
                      uop_sb_o.wr_nzcv      = g_setfl_c ? 3'd3 : 3'd0;
                      uop_insn32_o          = rv_enc_i(12'd0, REG_ZERO, 3'b000, g_dst_v, mosaic_pkg::OP_IMM);
                      uop_is_last_o         = 1'b1;
                      uop_sb_o.guest_commit = 1'b1;
                    end
                  end else begin // LSL/LSR > 32: res = 0, C = 0
                    uop_sb_o.r1_bank      = BANK_WORK;
                    uop_sb_o.rd_bank      = g_dst_bank_v;
                    uop_sb_o.wr_nzcv      = g_setfl_c ? (is_stream_i ? 3'd6 : 3'd5) : 3'd0;
                    uop_insn32_o          = rv_enc_i(12'd0, REG_ZERO, 3'b000, g_dst_v, mosaic_pkg::OP_IMM);
                    uop_is_last_o         = 1'b1;
                    uop_sb_o.guest_commit = 1'b1;
                  end
                end
              end

              default: begin
                uop_insn32_o          = 32'h0000_0013;
                uop_sb_o.guest_commit = 1'b1;
              end
            endcase
        end else unique case (c0_sub_c)
          // c0_sub == 1: 16-bit Register-Bank Load / Store (Inline I08 + Shared u_lsu_1p5!)
          5'd1: begin
            m_f3_v = cur_ir_i[20] ? {1'b0, m_sz2_v} : {!cur_ir_i[21], m_sz2_v};
            unique case (cur_ir_i[26:24])
              3'd0:    m_imm32_v = {27'd0, greg_word_i[10:6]} << m_sz2_v;
              3'd2:    m_imm32_v = {22'd0, greg_word_i[7:0], 2'b00};
              3'd3:    m_imm32_v = pcrel_off_i[31:0];
              default: m_imm32_v = 32'd0;
            endcase
            uop_valid_o = 1'b1;
            if ((cur_ir_i[26:24] == 3'd1) && OPT1_AGU_EN && is_stream_i && (!cur_ir_i[20] || p1_stream_en_c)) begin
              // Opt 1 Single-Cycle Indexed Sandbox AGU [Rn, Rm]: 1 uop with inline I08 bounds check!
              uop_sb_o.r1_bank       = BANK_GREG;
              uop_sb_o.r2_bank       = BANK_GREG;
              uop_sb_o.rd_bank       = BANK_GREG;
              uop_sb_o.is_linmem     = 1'b1;
              uop_sb_o.linmem_idx_en = 1'b1;
              uop_sb_o.linmem_idx_p1 = cur_ir_i[20];
              uop_sb_o.linmem_idx_sh = 2'd0;
              uop_sb_o.imm_override  = 1'b1;
              uop_sb_o.imm_val       = 64'd0;
              uop_sb_o.zext32        = 1'b1;
              uop_sb_o.guest_commit  = 1'b1;
              uop_is_last_o          = 1'b1;
              if (cur_ir_i[20]) begin
                // Indexed Store: rs1=Rn, rs2=Rt (store data), Pipe-1 rs1=Rm (index reg, p1_valid=0)
                uop_insn32_o    = rv_enc_s(12'd0, g_rd_c, g_ra_c, m_f3_v, mosaic_pkg::OP_STORE);
                p1_insn32_o     = rv_enc_i(12'd0, g_rb_c, 3'b000, REG_ZERO, mosaic_pkg::OP_IMM);
                p1_sb_o.r1_bank = BANK_GREG;
              end else begin
                // Indexed Load: rs1=Rn, rs2=Rm (index reg in bits [24:20]), rd=Rt (Pipe-1 stays 100% free!)
                uop_insn32_o    = rv_enc_i({7'd0, g_rb_c}, g_ra_c, m_f3_v, g_rd_c, mosaic_pkg::OP_LOAD);
              end
            end else if ((cur_ir_i[26:24] == 3'd1) && (step_i == 4'd0)) begin
              // Slow / non-Opt1 fallback: step 0 ADDW t0, Rn, Rm (zext32) on shared mosaic_alu!
              uop_sb_o.r1_bank = BANK_GREG;
              uop_sb_o.r2_bank = BANK_GREG;
              uop_sb_o.rd_bank = BANK_WORK;
              uop_sb_o.zext32  = 1'b1;
              uop_insn32_o     = rv_enc_r(7'b0000000, g_rb_c, g_ra_c, 3'b000, REG_T0, mosaic_pkg::OP_32);
              uop_is_last_o    = 1'b0;
            end else if ((cur_ir_i[26:24] == 3'd3) && (pcrel_off_i[33:32] != 2'b00) && (step_i == 4'd0)) begin
              // [R3-A0-P2-01]: Preserve 64-bit signed/overflow PC-rel offset in REG_T0 (`zext32=0`) for 66-bit I08!
              uop_sb_o.r1_bank      = BANK_WORK;
              uop_sb_o.rd_bank      = BANK_WORK;
              uop_sb_o.imm_override = 1'b1;
              uop_sb_o.imm_val      = {{30{pcrel_off_i[33]}}, pcrel_off_i};
              uop_sb_o.zext32       = 1'b0;
              uop_insn32_o          = rv_enc_i(12'd0, REG_ZERO, 3'b000, REG_T0, mosaic_pkg::OP_IMM);
              uop_is_last_o         = 1'b0;
            end else begin
              pcrel_hi_v = (cur_ir_i[26:24] == 3'd3) && (pcrel_off_i[33:32] != 2'b00);
              bbank_v = (cur_ir_i[26:24] == 3'd1) || (cur_ir_i[26:24] == 3'd3) ? BANK_WORK : BANK_GREG;
              breg_v  = ((cur_ir_i[26:24] == 3'd1) || pcrel_hi_v) ? REG_T0
                      : (cur_ir_i[26:24] == 3'd3) ? REG_ZERO : g_ra_c;
              uop_sb_o.r1_bank      = bbank_v;
              uop_sb_o.r2_bank      = BANK_GREG;
              uop_sb_o.rd_bank      = BANK_GREG;
              uop_sb_o.is_linmem    = 1'b1;
              uop_sb_o.imm_override = 1'b1;
              uop_sb_o.imm_val      = pcrel_hi_v ? 64'd0 : {32'd0, m_imm32_v};
              uop_sb_o.zext32       = 1'b1;
              uop_sb_o.guest_commit = 1'b1;
              uop_is_last_o         = 1'b1;
              uop_insn32_o          = cur_ir_i[20]
                                    ? rv_enc_s(12'd0, g_rd_c, breg_v, m_f3_v, mosaic_pkg::OP_STORE)
                                    : rv_enc_i(12'd0, breg_v, m_f3_v, g_rd_c, mosaic_pkg::OP_LOAD);
            end
          end

          // c0_sub == 2: Link-Call write (`ADDI r14, x0, lr_val`) or Indirect Branch/Call (`BX` / `BLX Rm`)
          5'd2: begin
            if (cur_ir_i[21:20] == 2'd2) begin // Direct link call -> write LR (r14)
              uop_valid_o           = 1'b1;
              uop_sb_o.r1_bank      = BANK_WORK;
              uop_sb_o.rd_bank      = BANK_GREG;
              uop_sb_o.imm_override = 1'b1;
              uop_sb_o.imm_val      = {32'd0, cur_lr_val_i};
              uop_sb_o.zext32       = 1'b1;
              uop_insn32_o          = rv_enc_i(12'd0, REG_ZERO, 3'b000, 5'd14, mosaic_pkg::OP_IMM);
              uop_sb_o.guest_commit = 1'b1;
            end else if (cur_ir_i[21:20] == 2'd3) begin // Indirect jump / link-call (`hw0[7]==1` writes r14!)
              uop_valid_o = 1'b1;
              if (greg_word_i[7] && p1_stream_en_c) begin
                uop_sb_o.r1_bank      = BANK_GREG;
                uop_sb_o.rd_bank      = BANK_WORK;
                uop_insn32_o          = rv_enc_i(12'd0, {1'b0, greg_word_i[6:3]}, 3'b000, REG_ZERO, mosaic_pkg::OP_IMM);
                uop_cap_pc_o          = 1'b1;
                p1_valid_o            = 1'b1;
                p1_sb_o.r1_bank       = BANK_WORK;
                p1_sb_o.rd_bank       = BANK_GREG;
                p1_sb_o.imm_override  = 1'b1;
                p1_sb_o.imm_val       = cur_lr_val_i;
                p1_sb_o.zext32        = 1'b1;
                p1_insn32_o           = rv_enc_i(12'd0, REG_ZERO, 3'b000, 5'd14, mosaic_pkg::OP_IMM);
              end else if (greg_word_i[7] && (step_i == 4'd0)) begin
                uop_sb_o.r1_bank = BANK_GREG;
                uop_sb_o.rd_bank = BANK_WORK;
                uop_sb_o.zext32  = 1'b1;
                uop_insn32_o     = rv_enc_i(12'd0, {1'b0, greg_word_i[6:3]}, 3'b000, REG_T0, mosaic_pkg::OP_IMM);
                uop_is_last_o    = 1'b0;
              end else if (greg_word_i[7] && (step_i == 4'd1)) begin
                uop_sb_o.r1_bank      = BANK_WORK;
                uop_sb_o.rd_bank      = BANK_GREG;
                uop_sb_o.imm_override = 1'b1;
                uop_sb_o.imm_val      = {32'd0, cur_lr_val_i};
                uop_sb_o.zext32       = 1'b1;
                uop_insn32_o          = rv_enc_i(12'd0, REG_ZERO, 3'b000, 5'd14, mosaic_pkg::OP_IMM);
                uop_is_last_o         = 1'b0;
              end else begin
                uop_sb_o.r1_bank = greg_word_i[7] ? BANK_WORK : BANK_GREG;
                uop_sb_o.rd_bank = BANK_WORK;
                uop_insn32_o     = rv_enc_i(12'd0, greg_word_i[7] ? REG_T0 : {1'b0, greg_word_i[6:3]},
                                            3'b000, REG_ZERO, mosaic_pkg::OP_IMM);
                uop_cap_pc_o     = 1'b1;
              end
            end
          end

          // c0_sub == 4: Sign/Zero Extend & Byte-Reverse -> Standard RV64B Zbb uops!
          5'd4: begin
            uop_valid_o      = 1'b1;
            uop_sb_o.zext32  = 1'b1;
            if (!cur_ir_i[20]) begin
              uop_sb_o.r1_bank      = BANK_GREG;
              uop_sb_o.rd_bank      = BANK_GREG;
              uop_sb_o.guest_commit = 1'b1;
              unique case (greg_word_i[7:6])
                2'b00: uop_insn32_o = rv_enc_i(12'h605, g_ra_c, 3'b001, g_rd_c, mosaic_pkg::OP_IMM); // SEXT.H
                2'b01: uop_insn32_o = rv_enc_i(12'h604, g_ra_c, 3'b001, g_rd_c, mosaic_pkg::OP_IMM); // SEXT.B
                2'b10: uop_insn32_o = rv_enc_r(7'b0000100, REG_ZERO, g_ra_c, 3'b100, g_rd_c, mosaic_pkg::OP_32); // ZEXT.H
                2'b11: uop_insn32_o = rv_enc_i(12'h0FF, g_ra_c, 3'b111, g_rd_c, mosaic_pkg::OP_IMM); // ANDI 0xFF
              endcase
            end else begin
              // Byte-reverse via REV8 + SRLI/SRAI/RORIW on shared mosaic_alu!
              if (step_i == 4'd0) begin // REV8 t0, ra (all 64b reversed -> low 32b now in [63:32]!)
                uop_sb_o.r1_bank = BANK_GREG;
                uop_sb_o.rd_bank = BANK_WORK;
                uop_sb_o.zext32  = 1'b0; // keep full 64b!
                uop_insn32_o     = rv_enc_i(12'h6B8, g_ra_c, 3'b101, REG_T0, mosaic_pkg::OP_IMM);
                uop_is_last_o    = 1'b0;
              end else if (greg_word_i[7:6] == 2'b00) begin // REV: SRLI rd, t0, 32
                uop_sb_o.r1_bank      = BANK_WORK;
                uop_sb_o.rd_bank      = BANK_GREG;
                uop_insn32_o          = rv_enc_i({6'b000000, 6'd32}, REG_T0, 3'b101, g_rd_c, mosaic_pkg::OP_IMM);
                uop_sb_o.guest_commit = 1'b1;
                uop_is_last_o         = 1'b1;
              end else if (greg_word_i[7:6] == 2'b01) begin // REV16: step 1 SRLI t0, t0, 32; step 2 RORIW rd, t0, 16
                uop_sb_o.r1_bank = BANK_WORK;
                if (step_i == 4'd1) begin
                  uop_sb_o.rd_bank = BANK_WORK;
                  uop_insn32_o     = rv_enc_i({6'b000000, 6'd32}, REG_T0, 3'b101, REG_T0, mosaic_pkg::OP_IMM);
                  uop_is_last_o    = 1'b0;
                end else begin
                  uop_sb_o.rd_bank      = BANK_GREG;
                  uop_insn32_o          = rv_enc_i({7'b0110000, 5'd16}, REG_T0, 3'b101, g_rd_c, mosaic_pkg::OP_IMM_32);
                  uop_sb_o.guest_commit = 1'b1;
                  uop_is_last_o         = 1'b1;
                end
              end else begin // REVSH: SRAI rd, t0, 48
                uop_sb_o.r1_bank      = BANK_WORK;
                uop_sb_o.rd_bank      = BANK_GREG;
                uop_insn32_o          = rv_enc_i({6'b010000, 6'd48}, REG_T0, 3'b101, g_rd_c, mosaic_pkg::OP_IMM);
                uop_sb_o.guest_commit = 1'b1;
                uop_is_last_o         = 1'b1;
              end
            end
          end

          // c0_sub == 6 (non-mod-imm): 32b Link Call, Wide Imm Load/Top, Plain Add/Sub, Bitfield Ext/Ins
          5'd6: begin
            if (g_hw1_c[15] && g_hw1_c[14] && g_hw1_c[12]) begin
              // 32-bit direct link call -> write LR (r14)
              uop_valid_o           = 1'b1;
              uop_sb_o.r1_bank      = BANK_WORK;
              uop_sb_o.rd_bank      = BANK_GREG;
              uop_sb_o.imm_override = 1'b1;
              uop_sb_o.imm_val      = {32'd0, cur_lr_val_i};
              uop_sb_o.zext32       = 1'b1;
              uop_insn32_o          = rv_enc_i(12'd0, REG_ZERO, 3'b000, 5'd14, mosaic_pkg::OP_IMM);
              uop_sb_o.guest_commit = 1'b1;
            end else if (g32_pl_imm_c) begin
              pl_op5_v   = g_hw0_c[8:4];
              pl_rd_v    = {1'b0, g_hw1_c[11:8]};
              pl_rn_v    = {1'b0, g_hw0_c[3:0]};
              pl_imm16_v = {g_hw0_c[3:0], g_hw0_c[10], g_hw1_c[14:12], g_hw1_c[7:0]};
              bf_lsb_v   = {g_hw1_c[14:12], g_hw1_c[7:6]};
              bf_w_v     = g_hw1_c[4:0];
              bf_shl_v   = 5'd31 - bf_lsb_v - bf_w_v;
              bf_shr_v   = 5'd31 - bf_w_v;
              bf_fmask_v = (32'hFFFF_FFFF >> (5'd31 - (bf_w_v - bf_lsb_v))) << bf_lsb_v;
              bf_cmask_v = ~bf_fmask_v;
              uop_valid_o     = 1'b1;
              uop_sb_o.zext32 = 1'b1;
              unique case (pl_op5_v)
                5'b00000: begin // Wide 12b Add / PC-rel Addr (+)
                  uop_sb_o.r1_bank      = (pl_rn_v == 5'd15) ? BANK_WORK : BANK_GREG;
                  uop_sb_o.rd_bank      = BANK_GREG;
                  uop_sb_o.imm_override = 1'b1;
                  uop_sb_o.imm_val      = {32'd0, (pl_rn_v == 5'd15) ? pcrel_off_i[31:0] : {20'd0, g32_imm12_c}};
                  uop_insn32_o          = rv_enc_i(12'd0, (pl_rn_v == 5'd15) ? REG_ZERO : pl_rn_v,
                                                   3'b000, pl_rd_v, mosaic_pkg::OP_IMM);
                  uop_sb_o.guest_commit = 1'b1;
                end
                5'b01010: begin // Wide 12b Sub / PC-rel Addr (-)
                  uop_sb_o.r1_bank      = (pl_rn_v == 5'd15) ? BANK_WORK : BANK_GREG;
                  uop_sb_o.rd_bank      = BANK_GREG;
                  uop_sb_o.imm_override = 1'b1;
                  uop_sb_o.imm_val      = {32'd0, (pl_rn_v == 5'd15) ? pcrel_off_i[31:0] : {20'd0, g32_imm12_c}};
                  uop_insn32_o          = (pl_rn_v == 5'd15)
                                        ? rv_enc_i(12'd0, REG_ZERO, 3'b000, pl_rd_v, mosaic_pkg::OP_IMM)
                                        : rv_enc_r(7'b0100000, REG_ZERO, pl_rn_v, 3'b000, pl_rd_v, mosaic_pkg::OP_MUL_DIV);
                  uop_sb_o.guest_commit = 1'b1;
                end
                5'b00100: begin // Wide 16b Imm Load (low half)
                  uop_sb_o.r1_bank      = BANK_WORK;
                  uop_sb_o.rd_bank      = BANK_GREG;
                  uop_sb_o.imm_override = 1'b1;
                  uop_sb_o.imm_val      = {48'd0, pl_imm16_v};
                  uop_insn32_o          = rv_enc_i(12'd0, REG_ZERO, 3'b000, pl_rd_v, mosaic_pkg::OP_IMM);
                  uop_sb_o.guest_commit = 1'b1;
                end
                5'b01100: begin // Wide 16b Imm Merge (high half): ZEXT.H -> OR
                  if (step_i == 4'd0) begin
                    uop_sb_o.r1_bank = BANK_GREG;
                    uop_sb_o.rd_bank = BANK_WORK;
                    uop_insn32_o     = rv_enc_r(7'b0000100, REG_ZERO, pl_rd_v, 3'b100, REG_T0, mosaic_pkg::OP_32);
                    uop_is_last_o    = 1'b0;
                  end else begin
                    uop_sb_o.r1_bank      = BANK_WORK;
                    uop_sb_o.rd_bank      = BANK_GREG;
                    uop_sb_o.imm_override = 1'b1;
                    uop_sb_o.imm_val      = {32'd0, pl_imm16_v, 16'd0};
                    uop_insn32_o          = rv_enc_r(7'b0000000, REG_ZERO, REG_T0, 3'b110, pl_rd_v, mosaic_pkg::OP_MUL_DIV);
                    uop_sb_o.guest_commit = 1'b1;
                  end
                end
                5'b10100, 5'b11100: begin // Signed / Unsigned Bitfield Extract (1-cyc fast path when lsb==0 or top-aligned!)
                  if (bf_shl_v == 5'd0) begin
                    uop_sb_o.r1_bank      = BANK_GREG;
                    uop_sb_o.rd_bank      = BANK_GREG;
                    uop_insn32_o          = pl_op5_v[3]
                                          ? rv_enc_i({7'b0000000, bf_shr_v}, pl_rn_v, 3'b101, pl_rd_v, mosaic_pkg::OP_IMM_32)
                                          : rv_enc_i({7'b0100000, bf_shr_v}, pl_rn_v, 3'b101, pl_rd_v, mosaic_pkg::OP_IMM_32);
                    uop_sb_o.guest_commit = 1'b1;
                  end else if (pl_op5_v[3] && (bf_lsb_v == 5'd0)) begin
                    uop_sb_o.r1_bank      = BANK_GREG;
                    uop_sb_o.rd_bank      = BANK_GREG;
                    uop_sb_o.imm_override = 1'b1;
                    uop_sb_o.imm_val      = {32'd0, (32'hFFFF_FFFF >> bf_shr_v)};
                    uop_insn32_o          = rv_enc_r(7'b0000000, REG_ZERO, pl_rn_v, 3'b111, pl_rd_v, mosaic_pkg::OP_MUL_DIV);
                    uop_sb_o.guest_commit = 1'b1;
                  end else if (step_i == 4'd0) begin
                    uop_sb_o.r1_bank = BANK_GREG;
                    uop_sb_o.rd_bank = BANK_WORK;
                    uop_insn32_o     = rv_enc_i({7'b0000000, bf_shl_v}, pl_rn_v, 3'b001, REG_T0, mosaic_pkg::OP_IMM_32);
                    uop_is_last_o    = 1'b0;
                  end else begin
                    uop_sb_o.r1_bank      = BANK_WORK;
                    uop_sb_o.rd_bank      = BANK_GREG;
                    uop_insn32_o          = pl_op5_v[3]
                                          ? rv_enc_i({7'b0000000, bf_shr_v}, REG_T0, 3'b101, pl_rd_v, mosaic_pkg::OP_IMM_32)
                                          : rv_enc_i({7'b0100000, bf_shr_v}, REG_T0, 3'b101, pl_rd_v, mosaic_pkg::OP_IMM_32);
                    uop_sb_o.guest_commit = 1'b1;
                  end
                end
                5'b10110: begin // Bitfield Clear (rn==15, 1-cyc) / Bitfield Insert (rn!=15, 4-cyc)
                  if (pl_rn_v == 5'd15) begin
                    uop_sb_o.r1_bank      = BANK_GREG;
                    uop_sb_o.rd_bank      = BANK_GREG;
                    uop_sb_o.imm_override = 1'b1;
                    uop_sb_o.imm_val      = {32'd0, bf_cmask_v};
                    uop_insn32_o          = rv_enc_r(7'b0000000, REG_ZERO, pl_rd_v, 3'b111, pl_rd_v, mosaic_pkg::OP_MUL_DIV);
                    uop_sb_o.guest_commit = 1'b1;
                  end else if (step_i == 4'd0) begin
                    uop_sb_o.r1_bank = BANK_GREG;
                    uop_sb_o.rd_bank = BANK_WORK;
                    uop_insn32_o     = (bf_lsb_v == 5'd0)
                                     ? rv_enc_i(12'd0, pl_rn_v, 3'b000, REG_T0, mosaic_pkg::OP_IMM)
                                     : rv_enc_i({7'b0000000, bf_lsb_v}, pl_rn_v, 3'b001, REG_T0, mosaic_pkg::OP_IMM_32);
                    uop_is_last_o    = 1'b0;
                  end else if (step_i == 4'd1) begin
                    uop_sb_o.r1_bank      = BANK_WORK;
                    uop_sb_o.rd_bank      = BANK_WORK;
                    uop_sb_o.imm_override = 1'b1;
                    uop_sb_o.imm_val      = {32'd0, bf_fmask_v};
                    uop_insn32_o          = rv_enc_r(7'b0000000, REG_ZERO, REG_T0, 3'b111, REG_T0, mosaic_pkg::OP_MUL_DIV);
                    uop_is_last_o         = 1'b0;
                  end else if (step_i == 4'd2) begin
                    uop_sb_o.r1_bank      = BANK_GREG;
                    uop_sb_o.rd_bank      = BANK_WORK;
                    uop_sb_o.imm_override = 1'b1;
                    uop_sb_o.imm_val      = {32'd0, bf_cmask_v};
                    uop_insn32_o          = rv_enc_r(7'b0000000, REG_ZERO, pl_rd_v, 3'b111, REG_T1, mosaic_pkg::OP_MUL_DIV);
                    uop_is_last_o         = 1'b0;
                  end else begin
                    uop_sb_o.r1_bank      = BANK_WORK;
                    uop_sb_o.r2_bank      = BANK_WORK;
                    uop_sb_o.rd_bank      = BANK_GREG;
                    uop_insn32_o          = rv_enc_r(7'b0000000, REG_T1, REG_T0, 3'b110, pl_rd_v, mosaic_pkg::OP_MUL_DIV);
                    uop_sb_o.guest_commit = 1'b1;
                  end
                end
                default: begin
                  uop_insn32_o          = 32'h0000_0013;
                  uop_sb_o.guest_commit = 1'b1;
                end
              endcase
            end
          end

          // c0_sub == 7: 32-bit Single Load / Store (Literal, Imm12, Scaled-Index Opt1 AGU, Pre/Post-Inc P0+P1!)
          5'd7: begin
            ld32_ld_v     = g_hw0_c[4];
            ld32_sz2_v    = g_hw0_c[6:5];
            ld32_u12_v    = g_hw0_c[7];
            ld32_sgn_v    = g_hw0_c[8];
            ld32_rn_v     = {1'b0, g_hw0_c[3:0]};
            ld32_rt_v     = {1'b0, g_hw1_c[15:12]};
            ld32_rm_v     = {1'b0, g_hw1_c[3:0]};
            ld32_sh2_v    = g_hw1_c[5:4];
            ld32_f3_v     = !ld32_ld_v ? {1'b0, ld32_sz2_v} : {!ld32_sgn_v, ld32_sz2_v};
            ld32_wrpc_v   = ld32_ld_v && (ld32_rt_v == 5'd15);
            ld32_dst_v    = ld32_wrpc_v ? REG_ZERO  : ld32_rt_v;
            ld32_dst_bk_v = ld32_wrpc_v ? BANK_WORK : BANK_GREG;
            ld32_p_v      = g_hw1_c[10];
            ld32_u_v      = g_hw1_c[9];
            ld32_w_v      = g_hw1_c[8];
            ld32_wb_off_v = ld32_u_v ? {24'd0, g_hw1_c[7:0]} : (32'd0 - {24'd0, g_hw1_c[7:0]});
            uop_valid_o   = 1'b1;

            if (ld32_rn_v == 5'd15) begin // PC-relative literal load
              if ((pcrel_off_i[33:32] != 2'b00) && (step_i == 4'd0)) begin
                // [R3-A0-P2-01]: Preserve 64-bit signed/overflow PC-rel offset in REG_T0 (`zext32=0`) for 66-bit I08!
                uop_sb_o.r1_bank      = BANK_WORK;
                uop_sb_o.rd_bank      = BANK_WORK;
                uop_sb_o.imm_override = 1'b1;
                uop_sb_o.imm_val      = {{30{pcrel_off_i[33]}}, pcrel_off_i};
                uop_sb_o.zext32       = 1'b0;
                uop_insn32_o          = rv_enc_i(12'd0, REG_ZERO, 3'b000, REG_T0, mosaic_pkg::OP_IMM);
                uop_is_last_o         = 1'b0;
              end else begin
                pcrel32_hi_v          = (pcrel_off_i[33:32] != 2'b00);
                uop_sb_o.r1_bank      = BANK_WORK;
                uop_sb_o.rd_bank      = ld32_dst_bk_v;
                uop_sb_o.is_linmem    = 1'b1;
                uop_sb_o.imm_override = 1'b1;
                uop_sb_o.imm_val      = pcrel32_hi_v ? 64'd0 : {32'd0, pcrel_off_i[31:0]};
                uop_sb_o.zext32       = 1'b1;
                uop_sb_o.guest_commit = !ld32_wrpc_v;
                uop_cap_pc_o          = ld32_wrpc_v;
                uop_insn32_o          = rv_enc_i(12'd0, pcrel32_hi_v ? REG_T0 : REG_ZERO, ld32_f3_v, ld32_dst_v, mosaic_pkg::OP_LOAD);
              end
            end else if (ld32_u12_v) begin // [Rn, #imm12]
              uop_sb_o.r1_bank      = BANK_GREG;
              uop_sb_o.r2_bank      = BANK_GREG;
              uop_sb_o.rd_bank      = ld32_dst_bk_v;
              uop_sb_o.is_linmem    = 1'b1;
              uop_sb_o.imm_override = 1'b1;
              uop_sb_o.imm_val      = {52'd0, g_hw1_c[11:0]};
              uop_sb_o.zext32       = 1'b1;
              uop_sb_o.guest_commit = !ld32_wrpc_v;
              uop_cap_pc_o          = ld32_wrpc_v;
              uop_insn32_o          = ld32_ld_v
                                    ? rv_enc_i(12'd0, ld32_rn_v, ld32_f3_v, ld32_dst_v, mosaic_pkg::OP_LOAD)
                                    : rv_enc_s(12'd0, ld32_rt_v, ld32_rn_v, ld32_f3_v, mosaic_pkg::OP_STORE);
            end else if (!g_hw1_c[11]) begin // Scaled-Index [Rn, Rm, LSL #sh2]
              if (OPT1_AGU_EN && is_stream_i && !ld32_wrpc_v && (ld32_ld_v || p1_stream_en_c)) begin
                uop_sb_o.r1_bank       = BANK_GREG;
                uop_sb_o.r2_bank       = BANK_GREG;
                uop_sb_o.rd_bank       = BANK_GREG;
                uop_sb_o.is_linmem     = 1'b1;
                uop_sb_o.linmem_idx_en = 1'b1;
                uop_sb_o.linmem_idx_p1 = !ld32_ld_v;
                uop_sb_o.linmem_idx_sh = ld32_sh2_v;
                uop_sb_o.imm_override  = 1'b1;
                uop_sb_o.imm_val       = 64'd0;
                uop_sb_o.zext32        = 1'b1;
                uop_sb_o.guest_commit  = 1'b1;
                if (!ld32_ld_v) begin
                  uop_insn32_o    = rv_enc_s(12'd0, ld32_rt_v, ld32_rn_v, ld32_f3_v, mosaic_pkg::OP_STORE);
                  p1_insn32_o     = rv_enc_i(12'd0, ld32_rm_v, 3'b000, REG_ZERO, mosaic_pkg::OP_IMM);
                  p1_sb_o.r1_bank = BANK_GREG;
                end else begin
                  uop_insn32_o    = rv_enc_i({7'd0, ld32_rm_v}, ld32_rn_v, ld32_f3_v, ld32_rt_v, mosaic_pkg::OP_LOAD);
                end
              end else if (step_i == 4'd0) begin
                uop_sb_o.r1_bank = BANK_GREG;
                uop_sb_o.rd_bank = BANK_WORK;
                uop_sb_o.zext32  = 1'b1;
                uop_insn32_o     = (ld32_sh2_v == 2'd0)
                                 ? rv_enc_i(12'd0, ld32_rm_v, 3'b000, REG_T0, mosaic_pkg::OP_IMM)
                                 : rv_enc_i({7'b0000000, 3'd0, ld32_sh2_v}, ld32_rm_v, 3'b001, REG_T0, mosaic_pkg::OP_IMM_32);
                uop_is_last_o    = 1'b0;
              end else if (step_i == 4'd1) begin
                uop_sb_o.r1_bank = BANK_GREG;
                uop_sb_o.r2_bank = BANK_WORK;
                uop_sb_o.rd_bank = BANK_WORK;
                uop_sb_o.zext32  = 1'b1;
                uop_insn32_o     = rv_enc_r(7'b0000000, REG_T0, ld32_rn_v, 3'b000, REG_T0, mosaic_pkg::OP_32);
                uop_is_last_o    = 1'b0;
              end else begin
                uop_sb_o.r1_bank      = BANK_WORK;
                uop_sb_o.r2_bank      = BANK_GREG;
                uop_sb_o.rd_bank      = ld32_dst_bk_v;
                uop_sb_o.is_linmem    = 1'b1;
                uop_sb_o.imm_override = 1'b1;
                uop_sb_o.imm_val      = 64'd0;
                uop_sb_o.zext32       = 1'b1;
                uop_sb_o.guest_commit = !ld32_wrpc_v;
                uop_cap_pc_o          = ld32_wrpc_v;
                uop_insn32_o          = ld32_ld_v
                                      ? rv_enc_i(12'd0, REG_T0, ld32_f3_v, ld32_dst_v, mosaic_pkg::OP_LOAD)
                                      : rv_enc_s(12'd0, ld32_rt_v, REG_T0, ld32_f3_v, mosaic_pkg::OP_STORE);
              end
            end else if (ld32_p_v && ld32_u_v && !ld32_w_v) begin // Positive imm8 no-wb (LDRT/STRT)
              uop_sb_o.r1_bank      = BANK_GREG;
              uop_sb_o.r2_bank      = BANK_GREG;
              uop_sb_o.rd_bank      = ld32_dst_bk_v;
              uop_sb_o.is_linmem    = 1'b1;
              uop_sb_o.imm_override = 1'b1;
              uop_sb_o.imm_val      = {56'd0, g_hw1_c[7:0]};
              uop_sb_o.zext32       = 1'b1;
              uop_sb_o.guest_commit = !ld32_wrpc_v;
              uop_cap_pc_o          = ld32_wrpc_v;
              uop_insn32_o          = ld32_ld_v
                                    ? rv_enc_i(12'd0, ld32_rn_v, ld32_f3_v, ld32_dst_v, mosaic_pkg::OP_LOAD)
                                    : rv_enc_s(12'd0, ld32_rt_v, ld32_rn_v, ld32_f3_v, mosaic_pkg::OP_STORE);
            end else if ((!ld32_p_v && ld32_w_v) || (ld32_p_v && ld32_u_v && ld32_w_v)) begin
              // Post-index [Rn], #+/-imm8 OR Positive Pre-index [Rn, #+imm8]! ([R3-A0-P2-02]: I08/LSU trap-atomic!)
              if (p1_stream_en_c && !(ld32_ld_v && (ld32_rt_v == ld32_rn_v))) begin
                // 1-Cycle Atomic Dual-Issue: P0 Load/Store (incl. PC-cap!) + P1 Base Writeback (squashed on P0 fault!)
                uop_sb_o.r1_bank      = BANK_GREG;
                uop_sb_o.r2_bank      = BANK_GREG;
                uop_sb_o.rd_bank      = ld32_dst_bk_v;
                uop_sb_o.is_linmem    = 1'b1;
                uop_sb_o.imm_override = 1'b1;
                uop_sb_o.imm_val      = ld32_p_v ? {56'd0, g_hw1_c[7:0]} : 64'd0;
                uop_sb_o.zext32       = 1'b1;
                uop_sb_o.guest_commit = !ld32_wrpc_v;
                uop_cap_pc_o          = ld32_wrpc_v;
                uop_insn32_o          = ld32_ld_v
                                      ? rv_enc_i(12'd0, ld32_rn_v, ld32_f3_v, ld32_dst_v, mosaic_pkg::OP_LOAD)
                                      : rv_enc_s(12'd0, ld32_rt_v, ld32_rn_v, ld32_f3_v, mosaic_pkg::OP_STORE);
                p1_valid_o            = 1'b1;
                p1_sb_o.r1_bank       = BANK_GREG;
                p1_sb_o.rd_bank       = BANK_GREG;
                p1_sb_o.imm_override  = 1'b1;
                p1_sb_o.imm_val       = ld32_wb_off_v;
                p1_sb_o.zext32        = 1'b1;
                p1_insn32_o           = rv_enc_i(12'd0, ld32_rn_v, 3'b000, ld32_rn_v, mosaic_pkg::OP_IMM);
              end else if (ld32_p_v) begin // Positive pre-index atomic fallback (T0=Rn+imm8 -> LD/ST -> Rn=T0 [-> CAP_PC])
                if (step_i == 4'd0) begin
                  uop_sb_o.r1_bank      = BANK_GREG;
                  uop_sb_o.rd_bank      = BANK_WORK;
                  uop_sb_o.imm_override = 1'b1;
                  uop_sb_o.imm_val      = {56'd0, g_hw1_c[7:0]};
                  uop_sb_o.zext32       = 1'b0;
                  uop_insn32_o          = rv_enc_i(12'd0, ld32_rn_v, 3'b000, REG_T0, mosaic_pkg::OP_IMM);
                  uop_is_last_o         = 1'b0;
                end else if (step_i == 4'd1) begin
                  uop_sb_o.r1_bank      = BANK_WORK;
                  uop_sb_o.r2_bank      = BANK_GREG;
                  uop_sb_o.rd_bank      = ld32_wrpc_v ? BANK_WORK : BANK_GREG;
                  uop_sb_o.is_linmem    = 1'b1;
                  uop_sb_o.imm_override = 1'b1;
                  uop_sb_o.imm_val      = 64'd0;
                  uop_sb_o.zext32       = 1'b1;
                  uop_insn32_o          = ld32_ld_v
                                        ? rv_enc_i(12'd0, REG_T0, ld32_f3_v, ld32_wrpc_v ? REG_T1 : ld32_rt_v, mosaic_pkg::OP_LOAD)
                                        : rv_enc_s(12'd0, ld32_rt_v, REG_T0, ld32_f3_v, mosaic_pkg::OP_STORE);
                  uop_is_last_o         = 1'b0;
                end else if (step_i == 4'd2) begin
                  uop_sb_o.r1_bank      = BANK_WORK;
                  uop_sb_o.rd_bank      = BANK_GREG;
                  uop_sb_o.zext32       = 1'b1;
                  uop_insn32_o          = rv_enc_i(12'd0, REG_T0, 3'b000, ld32_rn_v, mosaic_pkg::OP_IMM);
                  uop_is_last_o         = !ld32_wrpc_v;
                  uop_sb_o.guest_commit = !ld32_wrpc_v;
                end else begin
                  uop_sb_o.r1_bank      = BANK_WORK;
                  uop_sb_o.rd_bank      = BANK_WORK;
                  uop_sb_o.zext32       = 1'b1;
                  uop_insn32_o          = rv_enc_i(12'd0, REG_T1, 3'b000, REG_ZERO, mosaic_pkg::OP_IMM);
                  uop_cap_pc_o          = 1'b1;
                end
              end else begin // Post-index atomic fallback (LD/ST [Rn] -> Rn=Rn+/-imm8 [-> CAP_PC])
                if (step_i == 4'd0) begin
                  post_ld_tmp_v         = ld32_wrpc_v || (ld32_ld_v && (ld32_rt_v == ld32_rn_v));
                  uop_sb_o.r1_bank      = BANK_GREG;
                  uop_sb_o.r2_bank      = BANK_GREG;
                  uop_sb_o.rd_bank      = post_ld_tmp_v ? BANK_WORK : BANK_GREG;
                  uop_sb_o.is_linmem    = 1'b1;
                  uop_sb_o.imm_override = 1'b1;
                  uop_sb_o.imm_val      = 64'd0;
                  uop_sb_o.zext32       = 1'b1;
                  uop_insn32_o          = ld32_ld_v
                                        ? rv_enc_i(12'd0, ld32_rn_v, ld32_f3_v, post_ld_tmp_v ? REG_T1 : ld32_rt_v, mosaic_pkg::OP_LOAD)
                                        : rv_enc_s(12'd0, ld32_rt_v, ld32_rn_v, ld32_f3_v, mosaic_pkg::OP_STORE);
                  uop_is_last_o         = 1'b0;
                end else if (step_i == 4'd1) begin
                  uop_sb_o.r1_bank      = BANK_GREG;
                  uop_sb_o.rd_bank      = BANK_GREG;
                  uop_sb_o.imm_override = 1'b1;
                  uop_sb_o.imm_val      = {{32{ld32_wb_off_v[31]}}, ld32_wb_off_v};
                  uop_sb_o.zext32       = 1'b1;
                  uop_insn32_o          = rv_enc_i(12'd0, ld32_rn_v, 3'b000, ld32_rn_v, mosaic_pkg::OP_IMM);
                  uop_is_last_o         = !ld32_wrpc_v;
                  uop_sb_o.guest_commit = !ld32_wrpc_v;
                end else begin
                  uop_sb_o.r1_bank      = BANK_WORK;
                  uop_sb_o.rd_bank      = BANK_WORK;
                  uop_sb_o.zext32       = 1'b1;
                  uop_insn32_o          = rv_enc_i(12'd0, REG_T1, 3'b000, REG_ZERO, mosaic_pkg::OP_IMM);
                  uop_cap_pc_o          = 1'b1;
                end
              end
            end else begin // Negative pre-index [Rn, #-imm8] or [Rn, #-imm8]! ([R3-A0-P2-01]: signed 64b I08 + PC-safe!)
              if (step_i == 4'd0) begin
                uop_sb_o.r1_bank      = BANK_GREG;
                uop_sb_o.rd_bank      = BANK_WORK;
                uop_sb_o.imm_override = 1'b1;
                uop_sb_o.imm_val      = {{32{ld32_wb_off_v[31]}}, ld32_wb_off_v};
                uop_sb_o.zext32       = 1'b0;
                uop_insn32_o          = rv_enc_i(12'd0, ld32_rn_v, 3'b000, REG_T0, mosaic_pkg::OP_IMM);
                uop_is_last_o         = 1'b0;
              end else if (step_i == 4'd1) begin
                neg_p1_wb_v = ld32_w_v && p1_stream_en_c && !(ld32_ld_v && (ld32_rt_v == ld32_rn_v));
                neg_fin_v   = !ld32_w_v || neg_p1_wb_v;
                uop_sb_o.r1_bank      = BANK_WORK;
                uop_sb_o.r2_bank      = BANK_GREG;
                uop_sb_o.rd_bank      = ld32_wrpc_v ? BANK_WORK : BANK_GREG;
                uop_sb_o.is_linmem    = 1'b1;
                uop_sb_o.imm_override = 1'b1;
                uop_sb_o.imm_val      = 64'd0;
                uop_sb_o.zext32       = 1'b1;
                uop_is_last_o         = neg_fin_v;
                uop_sb_o.guest_commit = neg_fin_v && !ld32_wrpc_v;
                uop_cap_pc_o          = ld32_wrpc_v && neg_fin_v;
                uop_insn32_o          = ld32_ld_v
                                      ? rv_enc_i(12'd0, REG_T0, ld32_f3_v, (ld32_wrpc_v && !neg_fin_v) ? REG_T1 : ld32_dst_v, mosaic_pkg::OP_LOAD)
                                      : rv_enc_s(12'd0, ld32_rt_v, REG_T0, ld32_f3_v, mosaic_pkg::OP_STORE);
                if (neg_p1_wb_v) begin
                  p1_valid_o      = 1'b1;
                  p1_sb_o.r1_bank = BANK_WORK;
                  p1_sb_o.rd_bank = BANK_GREG;
                  p1_sb_o.zext32  = 1'b1;
                  p1_insn32_o     = rv_enc_i(12'd0, REG_T0, 3'b000, ld32_rn_v, mosaic_pkg::OP_IMM);
                end
              end else if (step_i == 4'd2) begin
                uop_sb_o.r1_bank      = BANK_WORK;
                uop_sb_o.rd_bank      = BANK_GREG;
                uop_sb_o.zext32       = 1'b1;
                uop_insn32_o          = rv_enc_i(12'd0, REG_T0, 3'b000, ld32_rn_v, mosaic_pkg::OP_IMM);
                uop_is_last_o         = !ld32_wrpc_v;
                uop_sb_o.guest_commit = !ld32_wrpc_v;
              end else begin
                uop_sb_o.r1_bank      = BANK_WORK;
                uop_sb_o.rd_bank      = BANK_WORK;
                uop_sb_o.zext32       = 1'b1;
                uop_insn32_o          = rv_enc_i(12'd0, REG_T1, 3'b000, REG_ZERO, mosaic_pkg::OP_IMM);
                uop_cap_pc_o          = 1'b1;
              end
            end
          end

          // c0_sub == 8 (non-regshift): 32b Extend (+rot/add), Byte-Rev, Count-Leading-Zeros (Zbb CLZW!)
          5'd8: begin
            e32_rn_v   = {1'b0, g_hw0_c[3:0]};
            e32_rd_v   = {1'b0, g_hw1_c[11:8]};
            e32_rm_v   = {1'b0, g_hw1_c[3:0]};
            e32_rot2_v = g_hw1_c[5:4];
            uop_valid_o     = 1'b1;
            uop_sb_o.zext32 = 1'b1;
            if (!g_hw0_c[7] && g_hw1_c[7]) begin // Sign/Zero Extend (+ optional rot & Rn add)
              ext_do_rot_v = (e32_rot2_v != 2'd0);
              ext_do_add_v = (e32_rn_v != 5'd15);
              if (ext_do_rot_v && (step_i == 4'd0)) begin
                uop_sb_o.r1_bank = BANK_GREG;
                uop_sb_o.rd_bank = BANK_WORK;
                uop_insn32_o     = rv_enc_i({7'b0110000, e32_rot2_v, 3'b000}, e32_rm_v, 3'b101, REG_T0, mosaic_pkg::OP_IMM_32);
                uop_is_last_o    = 1'b0;
              end else if ((ext_do_rot_v && (step_i == 4'd1)) || (!ext_do_rot_v && (step_i == 4'd0))) begin
                ext_src_bk_v = ext_do_rot_v ? BANK_WORK : BANK_GREG;
                ext_src_r_v  = ext_do_rot_v ? REG_T0    : e32_rm_v;
                ext_dst_bk_v = ext_do_add_v ? BANK_WORK : BANK_GREG;
                ext_dst_r_v  = ext_do_add_v ? REG_T0    : e32_rd_v;
                uop_sb_o.r1_bank      = ext_src_bk_v;
                uop_sb_o.rd_bank      = ext_dst_bk_v;
                uop_is_last_o         = !ext_do_add_v;
                uop_sb_o.guest_commit = !ext_do_add_v;
                unique case ({g_hw0_c[6], g_hw0_c[4]})
                  2'b00: uop_insn32_o = rv_enc_i(12'h605, ext_src_r_v, 3'b001, ext_dst_r_v, mosaic_pkg::OP_IMM);
                  2'b01: uop_insn32_o = rv_enc_r(7'b0000100, REG_ZERO, ext_src_r_v, 3'b100, ext_dst_r_v, mosaic_pkg::OP_32);
                  2'b10: uop_insn32_o = rv_enc_i(12'h604, ext_src_r_v, 3'b001, ext_dst_r_v, mosaic_pkg::OP_IMM);
                  2'b11: uop_insn32_o = rv_enc_i(12'h0FF, ext_src_r_v, 3'b111, ext_dst_r_v, mosaic_pkg::OP_IMM);
                endcase
              end else begin
                uop_sb_o.r1_bank      = BANK_GREG;
                uop_sb_o.r2_bank      = BANK_WORK;
                uop_sb_o.rd_bank      = BANK_GREG;
                uop_insn32_o          = rv_enc_r(7'b0000000, REG_T0, e32_rn_v, 3'b000, e32_rd_v, mosaic_pkg::OP_32);
                uop_sb_o.guest_commit = 1'b1;
              end
            end else if (g_hw0_c[7:4] == 4'b1011) begin // Count-Leading-Zeros -> 1-cyc Zbb CLZW!
              uop_sb_o.r1_bank      = BANK_GREG;
              uop_sb_o.rd_bank      = BANK_GREG;
              uop_insn32_o          = rv_enc_i(12'h600, e32_rm_v, 3'b001, e32_rd_v, mosaic_pkg::OP_IMM_32);
              uop_sb_o.guest_commit = 1'b1;
            end else if (g_hw0_c[7:4] == 4'b1001) begin // 32b Byte-Reverse (REV / REV16 / REVSH)
              if (step_i == 4'd0) begin
                uop_sb_o.r1_bank = BANK_GREG;
                uop_sb_o.rd_bank = BANK_WORK;
                uop_sb_o.zext32  = 1'b0;
                uop_insn32_o     = rv_enc_i(12'h6B8, e32_rm_v, 3'b101, REG_T0, mosaic_pkg::OP_IMM);
                uop_is_last_o    = 1'b0;
              end else if (e32_rot2_v == 2'd0) begin
                uop_sb_o.r1_bank      = BANK_WORK;
                uop_sb_o.rd_bank      = BANK_GREG;
                uop_insn32_o          = rv_enc_i({6'b000000, 6'd32}, REG_T0, 3'b101, e32_rd_v, mosaic_pkg::OP_IMM);
                uop_sb_o.guest_commit = 1'b1;
              end else if (e32_rot2_v == 2'd1) begin
                if (step_i == 4'd1) begin
                  uop_sb_o.r1_bank = BANK_WORK;
                  uop_sb_o.rd_bank = BANK_WORK;
                  uop_insn32_o     = rv_enc_i({6'b000000, 6'd32}, REG_T0, 3'b101, REG_T0, mosaic_pkg::OP_IMM);
                  uop_is_last_o    = 1'b0;
                end else begin
                  uop_sb_o.r1_bank      = BANK_WORK;
                  uop_sb_o.rd_bank      = BANK_GREG;
                  uop_insn32_o          = rv_enc_i({7'b0110000, 5'd16}, REG_T0, 3'b101, e32_rd_v, mosaic_pkg::OP_IMM_32);
                  uop_sb_o.guest_commit = 1'b1;
                end
              end else begin
                uop_sb_o.r1_bank      = BANK_WORK;
                uop_sb_o.rd_bank      = BANK_GREG;
                uop_insn32_o          = rv_enc_i({6'b010000, 6'd48}, REG_T0, 3'b101, e32_rd_v, mosaic_pkg::OP_IMM);
                uop_sb_o.guest_commit = 1'b1;
              end
            end else begin
              uop_insn32_o          = 32'h0000_0013;
              uop_sb_o.guest_commit = 1'b1;
            end
          end

          // c0_sub == 9: 32b Multiply, Mul-Add/Sub, Signed/Unsigned Divide, 64b Widening Multiply!
          5'd9: begin
            m32_rn_v = {1'b0, g_hw0_c[3:0]};
            m32_ra_v = {1'b0, g_hw1_c[15:12]};
            m32_rd_v = {1'b0, g_hw1_c[11:8]};
            m32_rm_v = {1'b0, g_hw1_c[3:0]};
            uop_valid_o     = 1'b1;
            uop_sb_o.zext32 = 1'b1;
            if (g_hw0_c[7:4] == 4'b0000) begin // MUL / MLA / MLS
              if ((g_hw1_c[7:4] == 4'b0000) && (m32_ra_v == 5'd15)) begin // MUL (1-cyc)
                uop_sb_o.r1_bank      = BANK_GREG;
                uop_sb_o.r2_bank      = BANK_GREG;
                uop_sb_o.rd_bank      = BANK_GREG;
                uop_insn32_o          = rv_enc_r(7'b0000001, m32_rm_v, m32_rn_v, 3'b000, m32_rd_v, mosaic_pkg::OP_32);
                uop_sb_o.guest_commit = 1'b1;
              end else if (step_i == 4'd0) begin // MLA/MLS step 0: MULW t0, Rn, Rm
                uop_sb_o.r1_bank = BANK_GREG;
                uop_sb_o.r2_bank = BANK_GREG;
                uop_sb_o.rd_bank = BANK_WORK;
                uop_insn32_o     = rv_enc_r(7'b0000001, m32_rm_v, m32_rn_v, 3'b000, REG_T0, mosaic_pkg::OP_32);
                uop_is_last_o    = 1'b0;
              end else begin // step 1: ADDW/SUBW Rd, Ra, t0
                uop_sb_o.r1_bank      = BANK_GREG;
                uop_sb_o.r2_bank      = BANK_WORK;
                uop_sb_o.rd_bank      = BANK_GREG;
                uop_insn32_o          = g_hw1_c[4]
                                      ? rv_enc_r(7'b0100000, REG_T0, m32_ra_v, 3'b000, m32_rd_v, mosaic_pkg::OP_32)
                                      : rv_enc_r(7'b0000000, REG_T0, m32_ra_v, 3'b000, m32_rd_v, mosaic_pkg::OP_32);
                uop_sb_o.guest_commit = 1'b1;
              end
            end else if ((g_hw0_c[7:4] == 4'b1001) || (g_hw0_c[7:4] == 4'b1011)) begin // SDIV / UDIV (1-issue!)
              uop_sb_o.r1_bank      = BANK_GREG;
              uop_sb_o.r2_bank      = BANK_GREG;
              uop_sb_o.rd_bank      = BANK_GREG;
              uop_insn32_o          = g_hw0_c[5]
                                    ? rv_enc_r(7'b0000001, m32_rm_v, m32_rn_v, 3'b101, m32_rd_v, mosaic_pkg::OP_32)
                                    : rv_enc_r(7'b0000001, m32_rm_v, m32_rn_v, 3'b100, m32_rd_v, mosaic_pkg::OP_32);
              uop_sb_o.guest_commit = 1'b1;
            end else if (g_hw0_c[7:4] == 4'b1010) begin // UMULL RdLo(Ra), RdHi(Rd), Rn, Rm (2-cyc!)
              if (step_i == 4'd0) begin
                uop_sb_o.r1_bank = BANK_GREG;
                uop_sb_o.r2_bank = BANK_GREG;
                uop_sb_o.rd_bank = BANK_WORK;
                uop_sb_o.zext32  = 1'b0;
                uop_insn32_o     = rv_enc_r(7'b0000001, m32_rm_v, m32_rn_v, 3'b000, REG_T0, mosaic_pkg::OP_MUL_DIV);
                uop_is_last_o    = 1'b0;
              end else if ((step_i == 4'd1) && p1_stream_en_c) begin
                uop_sb_o.r1_bank      = BANK_WORK;
                uop_sb_o.rd_bank      = BANK_GREG;
                uop_insn32_o          = rv_enc_i(12'd0, REG_T0, 3'b000, m32_ra_v, mosaic_pkg::OP_IMM);
                uop_sb_o.guest_commit = 1'b1;
                p1_valid_o            = 1'b1;
                p1_sb_o.r1_bank       = BANK_WORK;
                p1_sb_o.rd_bank       = BANK_GREG;
                p1_sb_o.zext32        = 1'b1;
                p1_insn32_o           = rv_enc_i({6'b000000, 6'd32}, REG_T0, 3'b101, m32_rd_v, mosaic_pkg::OP_IMM);
              end else if (step_i == 4'd1) begin
                uop_sb_o.r1_bank = BANK_WORK;
                uop_sb_o.rd_bank = BANK_GREG;
                uop_insn32_o     = rv_enc_i(12'd0, REG_T0, 3'b000, m32_ra_v, mosaic_pkg::OP_IMM);
                uop_is_last_o    = 1'b0;
              end else begin
                uop_sb_o.r1_bank      = BANK_WORK;
                uop_sb_o.rd_bank      = BANK_GREG;
                uop_insn32_o          = rv_enc_i({6'b000000, 6'd32}, REG_T0, 3'b101, m32_rd_v, mosaic_pkg::OP_IMM);
                uop_sb_o.guest_commit = 1'b1;
              end
            end else if (g_hw0_c[7:4] == 4'b1000) begin // SMULL RdLo(Ra), RdHi(Rd), Rn, Rm (3-cyc!)
              if (step_i == 4'd0) begin
                uop_sb_o.r1_bank = BANK_GREG;
                uop_sb_o.rd_bank = BANK_WORK;
                uop_sb_o.zext32  = 1'b0;
                uop_insn32_o     = rv_enc_i(12'd0, m32_rn_v, 3'b000, REG_T0, mosaic_pkg::OP_IMM_32);
                uop_is_last_o    = 1'b0;
                if (p1_stream_en_c) begin
                  p1_valid_o      = 1'b1;
                  p1_sb_o.r1_bank = BANK_GREG;
                  p1_sb_o.rd_bank = BANK_WORK;
                  p1_insn32_o     = rv_enc_i(12'd0, m32_rm_v, 3'b000, REG_T1, mosaic_pkg::OP_IMM_32);
                  step_inc_o      = 2'd2;
                end
              end else if (step_i == 4'd1) begin
                uop_sb_o.r1_bank = BANK_GREG;
                uop_sb_o.rd_bank = BANK_WORK;
                uop_sb_o.zext32  = 1'b0;
                uop_insn32_o     = rv_enc_i(12'd0, m32_rm_v, 3'b000, REG_T1, mosaic_pkg::OP_IMM_32);
                uop_is_last_o    = 1'b0;
              end else if (step_i == 4'd2) begin
                uop_sb_o.r1_bank = BANK_WORK;
                uop_sb_o.r2_bank = BANK_WORK;
                uop_sb_o.rd_bank = BANK_WORK;
                uop_sb_o.zext32  = 1'b0;
                uop_insn32_o     = rv_enc_r(7'b0000001, REG_T1, REG_T0, 3'b000, REG_T0, mosaic_pkg::OP_MUL_DIV);
                uop_is_last_o    = 1'b0;
              end else if ((step_i == 4'd3) && p1_stream_en_c) begin
                uop_sb_o.r1_bank      = BANK_WORK;
                uop_sb_o.rd_bank      = BANK_GREG;
                uop_insn32_o          = rv_enc_i(12'd0, REG_T0, 3'b000, m32_ra_v, mosaic_pkg::OP_IMM);
                uop_sb_o.guest_commit = 1'b1;
                p1_valid_o            = 1'b1;
                p1_sb_o.r1_bank       = BANK_WORK;
                p1_sb_o.rd_bank       = BANK_GREG;
                p1_sb_o.zext32        = 1'b1;
                p1_insn32_o           = rv_enc_i({6'b000000, 6'd32}, REG_T0, 3'b101, m32_rd_v, mosaic_pkg::OP_IMM);
              end else if (step_i == 4'd3) begin
                uop_sb_o.r1_bank = BANK_WORK;
                uop_sb_o.rd_bank = BANK_GREG;
                uop_insn32_o     = rv_enc_i(12'd0, REG_T0, 3'b000, m32_ra_v, mosaic_pkg::OP_IMM);
                uop_is_last_o    = 1'b0;
              end else begin
                uop_sb_o.r1_bank      = BANK_WORK;
                uop_sb_o.rd_bank      = BANK_GREG;
                uop_insn32_o          = rv_enc_i({6'b000000, 6'd32}, REG_T0, 3'b101, m32_rd_v, mosaic_pkg::OP_IMM);
                uop_sb_o.guest_commit = 1'b1;
              end
            end else begin
              uop_insn32_o          = 32'h0000_0013;
              uop_sb_o.guest_commit = 1'b1;
            end
          end

          // c0_sub == 10 (`hw0[6]==1`): 32b Dual-Word Load / Store (LDRD / STRD, 2..3 cycles!)
          5'd10: begin
            if (g_hw0_c[6]) begin
              dd_p_v          = g_hw0_c[8];
              dd_u_v          = g_hw0_c[7];
              dd_w_v          = g_hw0_c[5];
              dd_ld_v         = g_hw0_c[4];
              dd_rn_v         = {1'b0, g_hw0_c[3:0]};
              dd_rt_v         = {1'b0, g_hw1_c[15:12]};
              dd_rt2_v        = {1'b0, g_hw1_c[11:8]};
              dd_imm10_v      = {22'd0, g_hw1_c[7:0], 2'b00};
              dd_signed_off_v = dd_u_v ? dd_imm10_v : (32'd0 - dd_imm10_v);
              dd_fast_v       = dd_p_v && dd_u_v && !dd_w_v && (dd_rn_v != 5'd15) &&
                                !(dd_ld_v && ((dd_rt_v == dd_rn_v) || (dd_rt2_v == dd_rn_v) || (dd_rt_v == dd_rt2_v)));
              uop_valid_o     = 1'b1;
              if (dd_fast_v) begin
                // [R2-A0-P2-03]: Issue Word 1 (+4) first so straddling OOB traps before mutating Rt or Word 0!
                uop_sb_o.r1_bank      = BANK_GREG;
                uop_sb_o.r2_bank      = BANK_GREG;
                uop_sb_o.rd_bank      = BANK_GREG;
                uop_sb_o.is_linmem    = 1'b1;
                uop_sb_o.imm_override = 1'b1;
                uop_sb_o.imm_val      = (step_i == 4'd0) ? ({32'd0, dd_imm10_v} + 64'd4) : {32'd0, dd_imm10_v};
                uop_sb_o.zext32       = 1'b1;
                uop_is_last_o         = (step_i != 4'd0);
                uop_sb_o.guest_commit = (step_i != 4'd0);
                uop_insn32_o          = dd_ld_v
                                      ? rv_enc_i(12'd0, dd_rn_v, 3'b110, (step_i == 4'd0) ? dd_rt2_v : dd_rt_v, mosaic_pkg::OP_LOAD)
                                      : rv_enc_s(12'd0, (step_i == 4'd0) ? dd_rt2_v : dd_rt_v, dd_rn_v, 3'b010, mosaic_pkg::OP_STORE);
              end else if (step_i == 4'd0) begin
                // [R2-A0-P2-03]: Preserve 64-bit sign-extension on negative offset (`zext32=0`) into 66-bit I08!
                uop_sb_o.r1_bank      = (dd_rn_v == 5'd15) ? BANK_WORK : BANK_GREG;
                uop_sb_o.rd_bank      = BANK_WORK;
                uop_sb_o.imm_override = 1'b1;
                uop_sb_o.imm_val      = (dd_rn_v == 5'd15) ? {{30{pcrel_off_i[33]}}, pcrel_off_i}
                                      : (dd_p_v ? {{32{dd_signed_off_v[31]}}, dd_signed_off_v} : 64'd0);
                uop_sb_o.zext32       = 1'b0;
                uop_insn32_o          = rv_enc_i(12'd0, (dd_rn_v == 5'd15) ? REG_ZERO : dd_rn_v, 3'b000, REG_T0, mosaic_pkg::OP_IMM);
                uop_is_last_o         = 1'b0;
              end else if (step_i == 4'd1) begin
                // [R2-A0-P2-03]: Upfront 66-bit I08 check on [T0 + 4, sz=4] before overwriting Rt (Rt==Rn safe!)
                uop_sb_o.r1_bank      = BANK_WORK;
                uop_sb_o.rd_bank      = BANK_WORK;
                uop_sb_o.is_linmem    = 1'b1;
                uop_sb_o.imm_override = 1'b1;
                uop_sb_o.imm_val      = 64'd4;
                uop_insn32_o          = rv_enc_i(12'd0, REG_T0, 3'b000, REG_ZERO, mosaic_pkg::OP_IMM);
                uop_is_last_o         = 1'b0;
              end else if (step_i == 4'd2) begin
                uop_sb_o.r1_bank      = BANK_WORK;
                uop_sb_o.r2_bank      = BANK_GREG;
                uop_sb_o.rd_bank      = BANK_GREG;
                uop_sb_o.is_linmem    = 1'b1;
                uop_sb_o.imm_override = 1'b1;
                uop_sb_o.imm_val      = 64'd0;
                uop_sb_o.zext32       = 1'b1;
                uop_insn32_o          = dd_ld_v
                                      ? rv_enc_i(12'd0, REG_T0, 3'b110, dd_rt_v, mosaic_pkg::OP_LOAD)
                                      : rv_enc_s(12'd0, dd_rt_v, REG_T0, 3'b010, mosaic_pkg::OP_STORE);
                uop_is_last_o         = 1'b0;
              end else if (step_i == 4'd3) begin
                dd_p1_wb_v = dd_w_v && p1_stream_en_c && !(dd_ld_v && (dd_rt2_v == dd_rn_v));
                uop_sb_o.r1_bank      = BANK_WORK;
                uop_sb_o.r2_bank      = BANK_GREG;
                uop_sb_o.rd_bank      = BANK_GREG;
                uop_sb_o.is_linmem    = 1'b1;
                uop_sb_o.imm_override = 1'b1;
                uop_sb_o.imm_val      = 64'd4;
                uop_sb_o.zext32       = 1'b1;
                uop_is_last_o         = !dd_w_v || dd_p1_wb_v;
                uop_sb_o.guest_commit = !dd_w_v || dd_p1_wb_v;
                uop_insn32_o          = dd_ld_v
                                      ? rv_enc_i(12'd0, REG_T0, 3'b110, dd_rt2_v, mosaic_pkg::OP_LOAD)
                                      : rv_enc_s(12'd0, dd_rt2_v, REG_T0, 3'b010, mosaic_pkg::OP_STORE);
                if (dd_p1_wb_v) begin
                  p1_valid_o           = 1'b1;
                  p1_sb_o.r1_bank      = BANK_WORK;
                  p1_sb_o.rd_bank      = BANK_GREG;
                  p1_sb_o.imm_override = 1'b1;
                  p1_sb_o.imm_val      = dd_p_v ? 32'd0 : dd_signed_off_v;
                  p1_sb_o.zext32       = 1'b1;
                  p1_insn32_o          = rv_enc_i(12'd0, REG_T0, 3'b000, dd_rn_v, mosaic_pkg::OP_IMM);
                end
              end else begin
                uop_sb_o.r1_bank      = BANK_WORK;
                uop_sb_o.rd_bank      = BANK_GREG;
                uop_sb_o.imm_override = 1'b1;
                uop_sb_o.imm_val      = dd_p_v ? 64'd0 : {{32{dd_signed_off_v[31]}}, dd_signed_off_v};
                uop_sb_o.zext32       = 1'b1;
                uop_insn32_o          = rv_enc_i(12'd0, REG_T0, 3'b000, dd_rn_v, mosaic_pkg::OP_IMM);
                uop_sb_o.guest_commit = 1'b1;
              end
            end
          end

          default: ;
        endcase
      end

      default: ;
    endcase
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_seq_ok_w = &{1'b0, cur_ir_i, greg_word_i, g_hw0_c, nzcv_i};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mcu_chimera_ucode_seq

`default_nettype wire
`endif // MCU_CHIMERA_UCODE_SEQ_SV_
