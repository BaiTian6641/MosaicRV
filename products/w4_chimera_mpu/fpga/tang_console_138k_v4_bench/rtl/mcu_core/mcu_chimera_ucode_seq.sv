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
    input  logic [31:0]               pcrel_off_i,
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

  // Generic Custom-0 descriptor fields (R01 == 0)
  wire [2:0] c0_f3_c  = cur_ir_i[14:12];
  wire [4:0] c0_sub_c = cur_ir_i[19:15];
  wire [6:0] c0_f7_c  = cur_ir_i[31:25];

  // Register-bank (`c0_f3 == 6`) generic format unpack (`cur_ir_i[7] == 1` = fill-time DFE flag suppress!)
  wire [2:0] g_fmt_c    = cur_ir_i[27:25];
  wire       g_usesub_c = cur_ir_i[29];
  wire       g_setfl_c  = !cur_ir_i[7] && (g_usesub_c ? gsubop_entry_i[4] : cur_ir_i[20]);
  wire       g_wrrd_c   = g_usesub_c ? gsubop_entry_i[5]   : cur_ir_i[28];
  wire [3:0] g_fn_c     = g_usesub_c ? gsubop_entry_i[3:0]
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
            g_imm32_c = pcrel_off_i;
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
                if (is_stream_i) begin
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
        unique case (c0_sub_c)
          // c0_sub == 0: ALU / Flag-ALU / Shift / Mul
          5'd0: begin
            uop_valid_o     = 1'b1;
            uop_sb_o.zext32 = 1'b1;
            unique case (g_fn_c)
              4'd0: begin // MOV / ADR
                uop_sb_o.r1_bank      = g_uimm_c ? BANK_WORK : BANK_GREG;
                uop_sb_o.rd_bank      = g_dst_bank_v;
                uop_sb_o.imm_override = g_uimm_c;
                uop_sb_o.imm_val      = {32'd0, g_imm32_c};
                uop_sb_o.wr_nzcv      = g_setfl_c ? 3'd3 : 3'd0;
                uop_insn32_o          = rv_enc_i(12'd0, g_uimm_c ? REG_ZERO : g_rb_c, 3'b000, g_dst_v, mosaic_pkg::OP_IMM);
                uop_sb_o.guest_commit = !g_wr_pc_v;
                uop_cap_pc_o          = g_wr_pc_v;
              end

              4'd1, 4'd13: begin // ADD / ADDS / CMN / ADCS (1-cyc exact 4-flag in stream; Flag-Tap for ADCS/slow!)
                uop_sb_o.r1_bank      = BANK_GREG;
                uop_sb_o.r2_bank      = BANK_GREG;
                uop_sb_o.imm_override = g_uimm_c;
                uop_sb_o.imm_val      = {32'd0, g_imm32_c};
                if (is_stream_i && (g_fn_c == 4'd1)) begin
                  uop_sb_o.rd_bank      = g_dst_bank_v;
                  uop_sb_o.wr_nzcv      = g_setfl_c ? 3'd7 : 3'd0;
                  uop_insn32_o          = g_uimm_c
                                        ? rv_enc_i(12'd0, g_ra_c, 3'b000, g_dst_v, mosaic_pkg::OP_IMM)
                                        : rv_enc_r(7'b0000000, g_rb_c, g_ra_c, 3'b000, g_dst_v, mosaic_pkg::OP_MUL_DIV);
                  uop_is_last_o         = 1'b1;
                  uop_sb_o.guest_commit = !g_wr_pc_v;
                  uop_cap_pc_o          = g_wr_pc_v;
                end else if (g_setfl_c && (step_i == 4'd0)) begin
                  uop_sb_o.rd_bank      = BANK_WORK;
                  uop_sb_o.alu_ext_v    = 1'b1;
                  uop_sb_o.alu_ext_op   = ALU_EXT_ALU_FLAGS_ADD;
                  uop_sb_o.alu_cin      = (g_fn_c == 4'd13) ? nzcv_i[1] : 1'b0;
                  uop_sb_o.wr_nzcv      = 3'd1;
                  uop_insn32_o          = g_uimm_c
                                        ? rv_enc_i(12'd0, g_ra_c, 3'b000, REG_ZERO, mosaic_pkg::OP_IMM)
                                        : rv_enc_r(7'b0000000, g_rb_c, g_ra_c, 3'b000, REG_ZERO, mosaic_pkg::OP_MUL_DIV);
                  uop_is_last_o         = !g_wrrd_c;
                  uop_sb_o.guest_commit = !g_wrrd_c;
                end else begin
                  uop_sb_o.rd_bank      = g_dst_bank_v;
                  uop_sb_o.alu_ext_v    = (g_fn_c == 4'd13);
                  uop_sb_o.alu_ext_op   = ALU_EXT_ADD_CARRY;
                  uop_sb_o.alu_cin      = g_setfl_c ? saved_cin_i : nzcv_i[1];
                  uop_insn32_o          = g_uimm_c
                                        ? rv_enc_i(12'd0, g_ra_c, 3'b000, g_dst_v, mosaic_pkg::OP_IMM)
                                        : rv_enc_r(7'b0000000, g_rb_c, g_ra_c, 3'b000, g_dst_v, mosaic_pkg::OP_MUL_DIV);
                  uop_is_last_o         = 1'b1;
                  uop_sb_o.guest_commit = !g_wr_pc_v;
                  uop_cap_pc_o          = g_wr_pc_v;
                end
              end

              4'd2, 4'd14: begin // SUB / SUBS / CMP / SBCS (1-cyc exact 4-flag in stream; Flag-Tap for SBCS/slow!)
                uop_sb_o.r1_bank      = BANK_GREG;
                uop_sb_o.r2_bank      = BANK_GREG;
                uop_sb_o.imm_override = g_uimm_c;
                uop_sb_o.imm_val      = {32'd0, g_imm32_c};
                if (is_stream_i && (g_fn_c == 4'd2)) begin
                  uop_sb_o.rd_bank      = g_dst_bank_v;
                  uop_sb_o.wr_nzcv      = g_setfl_c ? 3'd7 : 3'd0;
                  uop_insn32_o          = rv_enc_r(7'b0100000, g_rb_c, g_ra_c, 3'b000, g_dst_v, mosaic_pkg::OP_MUL_DIV);
                  uop_is_last_o         = 1'b1;
                  uop_sb_o.guest_commit = !g_wr_pc_v;
                  uop_cap_pc_o          = g_wr_pc_v;
                end else if (g_setfl_c && (step_i == 4'd0)) begin
                  uop_sb_o.rd_bank      = BANK_WORK;
                  uop_sb_o.alu_ext_v    = 1'b1;
                  uop_sb_o.alu_ext_op   = ALU_EXT_ALU_FLAGS_SUB;
                  uop_sb_o.alu_cin      = (g_fn_c == 4'd14) ? !nzcv_i[1] : 1'b0;
                  uop_sb_o.wr_nzcv      = 3'd2;
                  uop_insn32_o          = g_uimm_c
                                        ? rv_enc_i(12'd0, g_ra_c, 3'b000, REG_ZERO, mosaic_pkg::OP_IMM)
                                        : rv_enc_r(7'b0100000, g_rb_c, g_ra_c, 3'b000, REG_ZERO, mosaic_pkg::OP_MUL_DIV);
                  uop_is_last_o         = !g_wrrd_c;
                  uop_sb_o.guest_commit = !g_wrrd_c;
                end else begin
                  uop_sb_o.rd_bank      = g_dst_bank_v;
                  uop_sb_o.alu_ext_v    = (g_fn_c == 4'd14) || g_uimm_c;
                  uop_sb_o.alu_ext_op   = ALU_EXT_SUB_BORROW;
                  uop_sb_o.alu_cin      = (g_fn_c == 4'd14) ? !(g_setfl_c ? saved_cin_i : nzcv_i[1]) : 1'b0;
                  uop_insn32_o          = g_uimm_c
                                        ? rv_enc_i(12'd0, g_ra_c, 3'b000, g_dst_v, mosaic_pkg::OP_IMM)
                                        : rv_enc_r(7'b0100000, g_rb_c, g_ra_c, 3'b000, g_dst_v, mosaic_pkg::OP_MUL_DIV);
                  uop_is_last_o         = 1'b1;
                  uop_sb_o.guest_commit = !g_wr_pc_v;
                  uop_cap_pc_o          = g_wr_pc_v;
                end
              end

              4'd11: begin // RSBS / NEG (0 - rb -> 1-cyc exact 4-flag in stream!)
                uop_sb_o.r1_bank = BANK_WORK;
                uop_sb_o.r2_bank = BANK_GREG;
                if (is_stream_i) begin
                  uop_sb_o.rd_bank      = g_dst_bank_v;
                  uop_sb_o.wr_nzcv      = g_setfl_c ? 3'd7 : 3'd0;
                  uop_insn32_o          = rv_enc_r(7'b0100000, g_rb_c, REG_ZERO, 3'b000, g_dst_v, mosaic_pkg::OP_MUL_DIV);
                  uop_is_last_o         = 1'b1;
                  uop_sb_o.guest_commit = 1'b1;
                end else if (g_setfl_c && (step_i == 4'd0)) begin
                  uop_sb_o.rd_bank    = BANK_WORK;
                  uop_sb_o.alu_ext_v  = 1'b1;
                  uop_sb_o.alu_ext_op = ALU_EXT_ALU_FLAGS_SUB;
                  uop_sb_o.alu_cin    = 1'b0;
                  uop_sb_o.wr_nzcv    = 3'd2;
                  uop_insn32_o        = rv_enc_r(7'b0100000, g_rb_c, REG_ZERO, 3'b000, REG_ZERO, mosaic_pkg::OP_MUL_DIV);
                  uop_is_last_o       = !g_wrrd_c;
                  uop_sb_o.guest_commit = !g_wrrd_c;
                end else begin
                  uop_sb_o.rd_bank      = g_dst_bank_v;
                  uop_insn32_o          = rv_enc_r(7'b0100000, g_rb_c, REG_ZERO, 3'b000, g_dst_v, mosaic_pkg::OP_MUL_DIV);
                  uop_is_last_o         = 1'b1;
                  uop_sb_o.guest_commit = 1'b1;
                end
              end

              4'd3, 4'd4, 4'd5, 4'd10, 4'd12: begin // AND/TST, ORR, EOR, MVN (XNOR), BIC (ANDN)
                uop_sb_o.r1_bank      = (g_fn_c == 4'd10) ? BANK_WORK : BANK_GREG;
                uop_sb_o.r2_bank      = BANK_GREG;
                uop_sb_o.rd_bank      = g_dst_bank_v;
                uop_sb_o.wr_nzcv      = g_setfl_c ? 3'd3 : 3'd0;
                uop_sb_o.guest_commit = 1'b1;
                unique case (g_fn_c)
                  4'd3:    uop_insn32_o = rv_enc_r(7'b0000000, g_rb_c, g_ra_c,   3'b111, g_dst_v, mosaic_pkg::OP_MUL_DIV); // AND
                  4'd4:    uop_insn32_o = rv_enc_r(7'b0000000, g_rb_c, g_ra_c,   3'b110, g_dst_v, mosaic_pkg::OP_MUL_DIV); // OR
                  4'd5:    uop_insn32_o = rv_enc_r(7'b0000000, g_rb_c, g_ra_c,   3'b100, g_dst_v, mosaic_pkg::OP_MUL_DIV); // XOR
                  4'd10:   uop_insn32_o = rv_enc_r(7'b0100000, g_rb_c, REG_ZERO, 3'b100, g_dst_v, mosaic_pkg::OP_MUL_DIV); // XNOR (0 ~^ rb = ~rb)
                  default: uop_insn32_o = rv_enc_r(7'b0100000, g_rb_c, g_ra_c,   3'b111, g_dst_v, mosaic_pkg::OP_MUL_DIV); // ANDN (ra & ~rb)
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
                if (!g_uimm_c && is_stream_i) begin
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
                    if (is_c_step_v && is_stream_i) begin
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
          end

          // c0_sub == 1: Register-Bank Load / Store (Inline I08 + Shared u_lsu_1p5!)
          5'd1: begin
            m_f3_v = cur_ir_i[20] ? {1'b0, m_sz2_v} : {!cur_ir_i[21], m_sz2_v};
            unique case (cur_ir_i[26:24])
              3'd0:    m_imm32_v = {27'd0, greg_word_i[10:6]} << m_sz2_v;
              3'd2:    m_imm32_v = {22'd0, greg_word_i[7:0], 2'b00};
              3'd3:    m_imm32_v = pcrel_off_i;
              default: m_imm32_v = 32'd0;
            endcase
            uop_valid_o = 1'b1;
            if ((cur_ir_i[26:24] == 3'd1) && OPT1_AGU_EN && is_stream_i) begin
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
            end else begin
              bbank_v = (cur_ir_i[26:24] == 3'd1) || (cur_ir_i[26:24] == 3'd3) ? BANK_WORK : BANK_GREG;
              breg_v  = (cur_ir_i[26:24] == 3'd1) ? REG_T0
                      : (cur_ir_i[26:24] == 3'd3) ? REG_ZERO : g_ra_c;
              uop_sb_o.r1_bank      = bbank_v;
              uop_sb_o.r2_bank      = BANK_GREG;
              uop_sb_o.rd_bank      = BANK_GREG;
              uop_sb_o.is_linmem    = 1'b1;
              uop_sb_o.imm_override = 1'b1;
              uop_sb_o.imm_val      = {32'd0, m_imm32_v};
              uop_sb_o.zext32       = 1'b1;
              uop_sb_o.guest_commit = 1'b1;
              uop_is_last_o         = 1'b1;
              uop_insn32_o          = cur_ir_i[20]
                                    ? rv_enc_s(12'd0, g_rd_c, breg_v, m_f3_v, mosaic_pkg::OP_STORE)
                                    : rv_enc_i(12'd0, breg_v, m_f3_v, g_rd_c, mosaic_pkg::OP_LOAD);
            end
          end

          // c0_sub == 2: BL link write (`ADDI r14, x0, lr_val`) or BX reg read (`ADDI x0, Rm, 0`)
          5'd2: begin
            if (cur_ir_i[21:20] == 2'd2) begin // BL -> write LR (r14)
              uop_valid_o           = 1'b1;
              uop_sb_o.r1_bank      = BANK_WORK;
              uop_sb_o.rd_bank      = BANK_GREG;
              uop_sb_o.imm_override = 1'b1;
              uop_sb_o.imm_val      = {32'd0, cur_lr_val_i};
              uop_sb_o.zext32       = 1'b1;
              uop_insn32_o          = rv_enc_i(12'd0, REG_ZERO, 3'b000, 5'd14, mosaic_pkg::OP_IMM);
              uop_sb_o.guest_commit = 1'b1;
            end else if (cur_ir_i[21:20] == 2'd3) begin // BX Rm -> read Rm
              uop_valid_o      = 1'b1;
              uop_sb_o.r1_bank = BANK_GREG;
              uop_sb_o.rd_bank = BANK_WORK;
              uop_insn32_o     = rv_enc_i(12'd0, {1'b0, greg_word_i[6:3]}, 3'b000, REG_ZERO, mosaic_pkg::OP_IMM);
              uop_cap_pc_o     = 1'b1;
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

          default: ;
        endcase
      end

      default: ;
    endcase
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_seq_ok_w = &{1'b0, cur_ir_i, greg_word_i, nzcv_i};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mcu_chimera_ucode_seq

`default_nettype wire
`endif // MCU_CHIMERA_UCODE_SEQ_SV_
