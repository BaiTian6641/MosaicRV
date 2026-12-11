// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_id_rf_stage.sv -- Instruction Decode, Register File (2R1W SDP BSRAM),
// RV64A/Zabha/Zacas & RVV 1.0 Decode Overlays, Hazard & Forwarding Network.
//
// Reuses unmodified canonical `rtl/core/mosaic_decoder.sv` (two instances:
// `u_np_decoder` for 6-stage `CORE_NPIPE` ID and `u_decoder` for slow/guest
// decode) and maps the 32x64b integer GPR file cleanly onto 4 x GW5A SDPX9B
// synchronous BSRAMs with pure-FF registered writeback and zero-register flag.
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef MCU_ID_RF_STAGE_SV_
`define MCU_ID_RF_STAGE_SV_

`default_nettype none

module mcu_id_rf_stage #(
    parameter logic [63:0] RESET_PC = 64'h0000_0000_8000_0000
) (
    input  logic                    clk_i,
    input  logic                    rst_i,

    // Pipeline Mode & Stall/Flush Controls
    input  logic                    in_npipe_i,
    input  logic                    np_enter_i,
    input  logic                    np_flush_id_i,
    input  logic                    np_stall_id_i,
    input  logic                    np_stall_ex_i,
    input  logic                    irq_take_i,

    // IF2 -> ID Inputs (NPIPE)
    input  logic                    nif_ready_i,
    input  logic [63:0]             nif_pc_i,
    input  logic [63:0]             nif_next_pc_i,
    input  logic [31:0]             nif_word32_i,
    input  logic                    nif_is_rvc_i,
    input  logic                    nif_in_bram_i,

    // BPU Prediction Input (valid 1 cycle after nif_consume)
    input  mcu_core_pkg::bpu_pred_t bpu_pred_i,
    output logic                    bpu_id_redir_o,
    output logic [63:0]             bpu_id_tgt_o,
    output logic                    bpu_spec_fire_o,

    // ID Stage Outputs (to EX and Core Top Drain Handoff)
    output logic                    id_v_o,
    output logic [63:0]             id_pc_o,
    output logic [63:0]             id_next_pc_o,
    output logic [31:0]             id_ir_o,
    output logic                    id_is_rvc_o,
    output mosaic_pkg::decode_ctl_t np_dec_o,
    output logic                    np_id_is_fast_o,
    output logic                    np_id_lu_o,
    output logic                    np_id_drain_o,
    output mcu_core_pkg::id_to_ex_t id_to_ex_o,

    // EX Load-Use Hazard Check + Forwarding Inputs
    input  logic                    ex_v_i,
    input  mosaic_pkg::mem_kind_e   ex_mem_kind_i,
    input  logic [4:0]              ex_rs1_i,
    input  logic [4:0]              ex_rs2_i,
    input  logic [4:0]              ex_rd_i,
    input  logic                    mem_v_i,
    input  logic                    mem_reg_wr_i,
    input  logic                    mem_is_load_i,
    input  logic [4:0]              mem_rd_i,
    input  logic [63:0]             mem_alu_res_i,
    input  logic                    wb_v_i,
    input  logic                    wb_reg_wr_i,
    input  logic [4:0]              wb_rd_i,
    input  logic [63:0]             wb_data_i,

    output logic [63:0]             np_rs1_fwd_o,
    output logic [63:0]             np_rs2_fwd_o,

    // Slow / Non-NPIPE Decode & GPR Read Interface
    input  logic [31:0]             slow_dec_word_i,
    input  logic                    slow_dec_16_i,
    output mosaic_pkg::decode_ctl_t slow_dec_o,

    input  logic                    slow_rf_re_i,
    input  logic [3:0]              slow_rf_r1_bank_i,
    input  logic [4:0]              slow_rf_r1_i,
    input  logic [3:0]              slow_rf_r2_bank_i,
    input  logic [4:0]              slow_rf_r2_i,
    output logic [63:0]             rs1_val_o,
    output logic [63:0]             rs2_val_o,
    output logic [63:0]             amo_rd_val_o,
    input  logic [4:0]              amo_rd_idx_i,

    // Registered Banked GPR Writeback Port (driven from WB / EXEC / MD / LSU / VPU / Host CSR)
    input  logic                    rf_wb_we_i,
    input  logic [3:0]              rf_wb_bank_i,
    input  logic [4:0]              rf_wb_addr_i,
    input  logic [63:0]             rf_wb_data_i,

    // RV64A/Zabha/Zacas + RVV 1.0 Decode Overlays on Current Slow EXEC Instruction
    input  logic [31:0]             cur_ir_i,
    input  logic                    cur_is_rvc_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]             vtype_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [7:0]              vl_i,
    input  logic [6:0]              vstart_i,
    output mcu_core_pkg::amo_dec_t  amo_dec_o,
    output mcu_core_pkg::rvv_dec_t  rvv_dec_o,
    output logic [63:0]             vset_new_vtype_o,
    output logic [7:0]              vset_new_vl_o
);

  import mcu_core_pkg::*;

  // =========================================================================
  // 1. NPIPE ID Stage Registers + BPU Stall Hold
  // =========================================================================
  logic        id_v_q;
  logic [63:0] id_pc_q;
  logic [63:0] id_next_pc_q;
  logic [31:0] id_ir_q;
  logic        id_is_rvc_q;
  logic        id_bpu_held_q;
  logic        id_bpu_taken_q;
  logic [63:0] id_bpu_tgt_q;
  logic [7:0]  id_bpu_ghr_q;
  logic [1:0]  id_bpu_cnt_q;

  logic        ex_held_q;
  logic [63:0] ex_rs1_hold_q;
  logic [63:0] ex_rs2_hold_q;

  // Canonical Decoders
  mosaic_pkg::decode_ctl_t np_dec_w;
  mosaic_pkg::decode_ctl_t slow_dec_w;

  mosaic_decoder u_decoder (
      .insn_raw (slow_dec_word_i),
      .insn16   (slow_dec_16_i),
      .ctl      (slow_dec_w)
  );

  // Compact RV64B (Zba/Zbb/Zbs) + Zicond Decode Overlay (executes on canonical mosaic_alu!)
  mosaic_pkg::decode_ctl_t slow_dec_ext_c;
  always_comb begin : comb_rvb_zicond_dec
    logic [6:0] opc_v, f7_v;
    logic [2:0] f3_v;
    logic [4:0] rs1_v, rs2_v, rd_v;
    slow_dec_ext_c = slow_dec_w;
    opc_v          = slow_dec_word_i[6:0];
    f7_v           = slow_dec_word_i[31:25];
    f3_v           = slow_dec_word_i[14:12];
    rs1_v          = slow_dec_word_i[19:15];
    rs2_v          = slow_dec_word_i[24:20];
    rd_v           = slow_dec_word_i[11:7];

    if (!slow_dec_16_i && !slow_dec_w.valid) begin
      if (opc_v == mosaic_pkg::OP_IMM) begin
        if ((f3_v == 3'b001) && (f7_v == 7'b0110000)) begin
          if ((rs2_v == 5'd0) || (rs2_v == 5'd1) || (rs2_v == 5'd2) || (rs2_v == 5'd4) || (rs2_v == 5'd5)) begin
            slow_dec_ext_c.valid     = 1'b1;
            slow_dec_ext_c.illegal   = 1'b0;
            slow_dec_ext_c.rs1       = rs1_v;
            slow_dec_ext_c.rd        = rd_v;
            slow_dec_ext_c.uses_rs1  = 1'b1;
            slow_dec_ext_c.reg_write = 1'b1;
            unique case (rs2_v)
              5'd0:    slow_dec_ext_c.alu_op = mosaic_pkg::ALU_CLZ;
              5'd1:    slow_dec_ext_c.alu_op = mosaic_pkg::ALU_CTZ;
              5'd2:    slow_dec_ext_c.alu_op = mosaic_pkg::ALU_CPOP;
              5'd4:    slow_dec_ext_c.alu_op = mosaic_pkg::ALU_SEXT_B;
              default: slow_dec_ext_c.alu_op = mosaic_pkg::ALU_SEXT_H;
            endcase
          end
        end else if ((f3_v == 3'b101) && (slow_dec_word_i[31:20] == 12'h6B8)) begin
          slow_dec_ext_c.valid     = 1'b1;
          slow_dec_ext_c.illegal   = 1'b0;
          slow_dec_ext_c.rs1       = rs1_v;
          slow_dec_ext_c.rd        = rd_v;
          slow_dec_ext_c.uses_rs1  = 1'b1;
          slow_dec_ext_c.reg_write = 1'b1;
          slow_dec_ext_c.alu_op    = mosaic_pkg::ALU_REV8;
        end else if ((f3_v == 3'b101) && (slow_dec_word_i[31:26] == 6'b011000)) begin
          slow_dec_ext_c.valid     = 1'b1;
          slow_dec_ext_c.illegal   = 1'b0;
          slow_dec_ext_c.rs1       = rs1_v;
          slow_dec_ext_c.rd        = rd_v;
          slow_dec_ext_c.uses_rs1  = 1'b1;
          slow_dec_ext_c.uses_imm  = 1'b1;
          slow_dec_ext_c.reg_write = 1'b1;
          slow_dec_ext_c.imm       = {58'd0, slow_dec_word_i[25:20]};
          slow_dec_ext_c.alu_op    = mosaic_pkg::ALU_RORI;
        end
      end else if (opc_v == mosaic_pkg::OP_IMM_32) begin
        if ((f3_v == 3'b001) && (f7_v == 7'b0110000) && (rs2_v <= 5'd2)) begin
          slow_dec_ext_c.valid     = 1'b1;
          slow_dec_ext_c.illegal   = 1'b0;
          slow_dec_ext_c.rs1       = rs1_v;
          slow_dec_ext_c.rd        = rd_v;
          slow_dec_ext_c.uses_rs1  = 1'b1;
          slow_dec_ext_c.reg_write = 1'b1;
          slow_dec_ext_c.alu_op    = (rs2_v == 5'd0) ? mosaic_pkg::ALU_CLZW
                                   : (rs2_v == 5'd1) ? mosaic_pkg::ALU_CTZW
                                                     : mosaic_pkg::ALU_CPOPW;
        end else if ((f3_v == 3'b101) && (f7_v == 7'b0110000)) begin
          slow_dec_ext_c.valid     = 1'b1;
          slow_dec_ext_c.illegal   = 1'b0;
          slow_dec_ext_c.rs1       = rs1_v;
          slow_dec_ext_c.rd        = rd_v;
          slow_dec_ext_c.uses_rs1  = 1'b1;
          slow_dec_ext_c.uses_imm  = 1'b1;
          slow_dec_ext_c.reg_write = 1'b1;
          slow_dec_ext_c.imm       = {59'd0, rs2_v};
          slow_dec_ext_c.alu_op    = mosaic_pkg::ALU_RORIW;
        end
      end else if (opc_v == mosaic_pkg::OP_MUL_DIV) begin // R-type 0110011
        if ((f7_v == 7'b0100000) && ((f3_v == 3'b100) || (f3_v == 3'b110) || (f3_v == 3'b111))) begin
          slow_dec_ext_c.valid     = 1'b1;
          slow_dec_ext_c.illegal   = 1'b0;
          slow_dec_ext_c.rs1       = rs1_v;
          slow_dec_ext_c.rs2       = rs2_v;
          slow_dec_ext_c.rd        = rd_v;
          slow_dec_ext_c.uses_rs1  = 1'b1;
          slow_dec_ext_c.uses_rs2  = 1'b1;
          slow_dec_ext_c.reg_write = 1'b1;
          slow_dec_ext_c.alu_op    = (f3_v == 3'b111) ? mosaic_pkg::ALU_ANDN
                                   : (f3_v == 3'b110) ? mosaic_pkg::ALU_ORN
                                                      : mosaic_pkg::ALU_XNOR;
        end else if ((f7_v == 7'b0110000) && ((f3_v == 3'b001) || (f3_v == 3'b101))) begin
          slow_dec_ext_c.valid     = 1'b1;
          slow_dec_ext_c.illegal   = 1'b0;
          slow_dec_ext_c.rs1       = rs1_v;
          slow_dec_ext_c.rs2       = rs2_v;
          slow_dec_ext_c.rd        = rd_v;
          slow_dec_ext_c.uses_rs1  = 1'b1;
          slow_dec_ext_c.uses_rs2  = 1'b1;
          slow_dec_ext_c.reg_write = 1'b1;
          slow_dec_ext_c.alu_op    = (f3_v == 3'b001) ? mosaic_pkg::ALU_ROL : mosaic_pkg::ALU_ROR;
        end else if ((f7_v == 7'b0000111) && ((f3_v == 3'b101) || (f3_v == 3'b111))) begin
          slow_dec_ext_c.valid     = 1'b1;
          slow_dec_ext_c.illegal   = 1'b0;
          slow_dec_ext_c.rs1       = rs1_v;
          slow_dec_ext_c.rs2       = rs2_v;
          slow_dec_ext_c.rd        = rd_v;
          slow_dec_ext_c.uses_rs1  = 1'b1;
          slow_dec_ext_c.uses_rs2  = 1'b1;
          slow_dec_ext_c.reg_write = 1'b1;
          slow_dec_ext_c.alu_op    = (f3_v == 3'b101) ? mosaic_pkg::ALU_CZERO_EQZ : mosaic_pkg::ALU_CZERO_NEZ;
        end
      end else if (opc_v == mosaic_pkg::OP_32) begin // OP-32 0111011
        if ((f7_v == 7'b0000100) && (f3_v == 3'b000)) begin
          slow_dec_ext_c.valid     = 1'b1;
          slow_dec_ext_c.illegal   = 1'b0;
          slow_dec_ext_c.rs1       = rs1_v;
          slow_dec_ext_c.rs2       = rs2_v;
          slow_dec_ext_c.rd        = rd_v;
          slow_dec_ext_c.uses_rs1  = 1'b1;
          slow_dec_ext_c.uses_rs2  = 1'b1;
          slow_dec_ext_c.reg_write = 1'b1;
          slow_dec_ext_c.alu_op    = mosaic_pkg::ALU_ADD_UW;
        end else if ((f7_v == 7'b0000100) && (f3_v == 3'b100) && (rs2_v == 5'd0)) begin
          slow_dec_ext_c.valid     = 1'b1;
          slow_dec_ext_c.illegal   = 1'b0;
          slow_dec_ext_c.rs1       = rs1_v;
          slow_dec_ext_c.rd        = rd_v;
          slow_dec_ext_c.uses_rs1  = 1'b1;
          slow_dec_ext_c.reg_write = 1'b1;
          slow_dec_ext_c.alu_op    = mosaic_pkg::ALU_ZEXT_H;
        end else if ((f7_v == 7'b0110000) && ((f3_v == 3'b001) || (f3_v == 3'b101))) begin
          slow_dec_ext_c.valid     = 1'b1;
          slow_dec_ext_c.illegal   = 1'b0;
          slow_dec_ext_c.rs1       = rs1_v;
          slow_dec_ext_c.rs2       = rs2_v;
          slow_dec_ext_c.rd        = rd_v;
          slow_dec_ext_c.uses_rs1  = 1'b1;
          slow_dec_ext_c.uses_rs2  = 1'b1;
          slow_dec_ext_c.reg_write = 1'b1;
          slow_dec_ext_c.alu_op    = (f3_v == 3'b001) ? mosaic_pkg::ALU_ROLW : mosaic_pkg::ALU_RORW;
        end
      end
    end
  end

  (* syn_hier = "hard" *) mosaic_decoder u_np_decoder (
      .insn_raw (id_ir_q),
      .insn16   (id_is_rvc_q),
      .ctl      (np_dec_w)
  );

  assign np_dec_o   = np_dec_w;
  assign slow_dec_o = slow_dec_ext_c;

  assign id_v_o       = id_v_q;
  assign id_pc_o      = id_pc_q;
  assign id_next_pc_o = id_next_pc_q;
  assign id_ir_o      = id_ir_q;
  assign id_is_rvc_o  = id_is_rvc_q;

  // NPIPE Fast-Path Classification & Load-Use Hazard Detection
  logic [9:0] np_id_rs12_c;
  logic       np_id_is_fast_c;
  logic       np_id_lu_c;
  logic       np_id_drain_c;

  assign np_id_is_fast_c = np_dec_w.valid && !np_dec_w.illegal &&
                           !np_dec_w.is_muldiv && !np_dec_w.is_system &&
                           !np_dec_w.is_miscmem && !np_dec_w.csr_reads && !np_dec_w.csr_writes &&
                           (id_is_rvc_q || (
                             (id_ir_q[6:0] != mosaic_pkg::OP_V) &&
                             (id_ir_q[6:0] != mosaic_pkg::OP_LOAD_FP) &&
                             (id_ir_q[6:0] != mosaic_pkg::OP_STORE_FP) &&
                             (id_ir_q[6:0] != mosaic_pkg::OP_AMO) &&
                             (id_ir_q[6:0] != OP_CUSTOM0))) &&
                           ((np_dec_w.mem_kind == mosaic_pkg::MEM_NONE) ||
                            (np_dec_w.mem_kind == mosaic_pkg::MEM_LOAD) ||
                            (np_dec_w.mem_kind == mosaic_pkg::MEM_STORE));
  assign np_id_rs12_c    = pre_extract_rs1_rs2(id_ir_q[24:0]);
  assign np_id_lu_c      = id_v_q && ex_v_i &&
                           (ex_mem_kind_i == mosaic_pkg::MEM_LOAD) && (ex_rd_i != 5'd0) &&
                           ((np_id_rs12_c[4:0] == ex_rd_i) || (np_id_rs12_c[9:5] == ex_rd_i));
  assign np_id_drain_c   = irq_take_i || (id_v_q && !np_id_is_fast_c) || (!id_v_q && !nif_in_bram_i);

  assign np_id_is_fast_o = np_id_is_fast_c;
  assign np_id_lu_o      = np_id_lu_c;
  assign np_id_drain_o   = np_id_drain_c;

  // BPU Prediction Hold & ID-Stage Redirect Qualification
  logic        id_bpu_taken_c;
  logic [63:0] id_bpu_tgt_c;
  logic [7:0]  id_bpu_ghr_c;
  logic [1:0]  id_bpu_cnt_c;
  logic        id_bpu_tgt_bram_c;
  logic        id_is_ctrl_c;

  assign id_bpu_taken_c    = id_bpu_held_q ? id_bpu_taken_q : bpu_pred_i.taken;
  assign id_bpu_tgt_c      = id_bpu_held_q ? id_bpu_tgt_q   : bpu_pred_i.target;
  assign id_bpu_ghr_c      = id_bpu_held_q ? id_bpu_ghr_q   : bpu_pred_i.ghr;
  assign id_bpu_cnt_c      = id_bpu_held_q ? id_bpu_cnt_q   : bpu_pred_i.bht_cnt;
  assign id_bpu_tgt_bram_c = (id_bpu_tgt_c[63:14] == 50'h0000_0000_20000) || // 16 KiB Stage-0 BRAM
                             (id_bpu_tgt_c[63:23] == 41'h0000_0000_040)   || // 8 MiB SPI Flash XIP
                             (id_bpu_tgt_c[63:30] == 34'h0000_0000_1);       // 1 GiB DDR3
  assign id_is_ctrl_c      = np_dec_w.is_branch || np_dec_w.is_jal || np_dec_w.is_jalr;

  assign bpu_id_redir_o  = in_npipe_i && id_v_q && np_id_is_fast_c && id_is_ctrl_c &&
                           !np_stall_id_i && !np_flush_id_i &&
                           id_bpu_taken_c && id_bpu_tgt_bram_c;
  assign bpu_id_tgt_o    = id_bpu_tgt_c;
  assign bpu_spec_fire_o = bpu_id_redir_o && !id_bpu_held_q;

  // Pack ID -> EX Payload
  always_comb begin : comb_id_to_ex
    id_to_ex_o              = '0;
    id_to_ex_o.valid        = id_v_q && np_id_is_fast_c && !np_id_lu_c && !irq_take_i;
    id_to_ex_o.pc           = id_pc_q;
    id_to_ex_o.next_pc      = id_next_pc_q;
    id_to_ex_o.pred_taken   = id_is_ctrl_c && id_bpu_taken_c && id_bpu_tgt_bram_c;
    id_to_ex_o.pred_tgt     = id_bpu_tgt_c;
    id_to_ex_o.pred_ghr     = id_bpu_ghr_c;
    id_to_ex_o.pred_cnt     = id_bpu_cnt_c;
    id_to_ex_o.rs1          = np_dec_w.rs1;
    id_to_ex_o.rs2          = np_dec_w.rs2;
    id_to_ex_o.rd           = np_dec_w.rd;
    id_to_ex_o.reg_write    = np_dec_w.reg_write;
    id_to_ex_o.uses_rs1     = np_dec_w.uses_rs1;
    id_to_ex_o.uses_imm     = np_dec_w.uses_imm;
    id_to_ex_o.is_auipc     = np_dec_w.is_auipc;
    id_to_ex_o.writes_link  = np_dec_w.writes_link;
    id_to_ex_o.is_branch    = np_dec_w.is_branch;
    id_to_ex_o.is_jal       = np_dec_w.is_jal;
    id_to_ex_o.is_jalr      = np_dec_w.is_jalr;
    id_to_ex_o.branch_funct = np_dec_w.branch_funct;
    id_to_ex_o.alu_op       = np_dec_w.alu_op;
    id_to_ex_o.mem_kind     = np_dec_w.mem_kind;
    id_to_ex_o.mem_size     = np_dec_w.mem_size;
    id_to_ex_o.mem_signed   = np_dec_w.mem_signed;
    id_to_ex_o.imm          = np_dec_w.imm;
    id_to_ex_o.br_tgt       = id_pc_q + np_dec_w.imm;
  end

  // =========================================================================
  // 2. Single Shared 16-Bank 2R1W SDP BSRAM Register File (512x64b = 4 SDPX9B!)
  //    * Bank 0      : Host M-Mode / FreeRTOS RV64 x0..x31 (x0 hardwired 0)
  //    * Bank 1      : Guest Working / Globals (x1..x8) / 4-Slot Stack-RAT (x24..x27) / Temps (x28..x31) (x0 = 0)
  //    * Banks 2..15 : Guest Call Frames 0..13 (32 writable locals/frame; Bank 2 [0..15] = guest GP regs r0..r15)
  // =========================================================================
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [63:0] regs_rs1_mem [0:511];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [63:0] regs_rs2_mem [0:511];

  logic        rf_re_c;
  logic [8:0]  rf_r1_addr9_c, rf_r2_addr9_c, rf_wb_addr9_c;
  logic        rf_r1_is_x0_c, rf_r2_is_x0_c, rf_wb_is_x0_c;
  logic [63:0] rf_rd1_q, rf_rd2_q;
  (* syn_maxfan = 32 *) logic rf_byp1_q, rf_byp2_q;
  (* syn_maxfan = 32 *) logic rf_zero1_q, rf_zero2_q;
  logic [63:0] rf_byp_data_q;

  assign rf_re_c       = in_npipe_i ? (!np_stall_ex_i && !np_id_lu_c) : slow_rf_re_i;
  assign rf_r1_addr9_c = in_npipe_i ? {4'd0, np_id_rs12_c[4:0]} : {slow_rf_r1_bank_i, slow_rf_r1_i};
  assign rf_r2_addr9_c = in_npipe_i ? {4'd0, np_id_rs12_c[9:5]} : {slow_rf_r2_bank_i, slow_rf_r2_i};
  assign rf_wb_addr9_c = {rf_wb_bank_i, rf_wb_addr_i};
  // x0 is hardwired zero in Bank 0 (Host RV64) and Bank 1 (Guest Working Bank); Banks 2..15 are 32 writable locals!
  assign rf_r1_is_x0_c = (rf_r1_addr9_c[8:6] == 3'd0) && (rf_r1_addr9_c[4:0] == 5'd0);
  assign rf_r2_is_x0_c = (rf_r2_addr9_c[8:6] == 3'd0) && (rf_r2_addr9_c[4:0] == 5'd0);
  assign rf_wb_is_x0_c = (rf_wb_addr9_c[8:6] == 3'd0) && (rf_wb_addr9_c[4:0] == 5'd0);

  always_ff @(posedge clk_i) begin : ff_bsram_rf_rs1
    if (rf_wb_we_i && !rf_wb_is_x0_c) regs_rs1_mem[rf_wb_addr9_c] <= rf_wb_data_i;
    if (rf_re_c)                      rf_rd1_q                    <= regs_rs1_mem[rf_r1_addr9_c];
  end

  always_ff @(posedge clk_i) begin : ff_bsram_rf_rs2
    if (rf_wb_we_i && !rf_wb_is_x0_c) regs_rs2_mem[rf_wb_addr9_c] <= rf_wb_data_i;
    if (rf_re_c)                      rf_rd2_q                    <= regs_rs2_mem[rf_r2_addr9_c];
  end

  always_ff @(posedge clk_i) begin : ff_bsram_rf_byp
    if (rst_i) begin
      rf_byp1_q     <= 1'b0;
      rf_byp2_q     <= 1'b0;
      rf_zero1_q    <= 1'b1;
      rf_zero2_q    <= 1'b1;
      rf_byp_data_q <= 64'd0;
    end else if (rf_re_c) begin
      rf_byp1_q     <= rf_wb_we_i && !rf_wb_is_x0_c && (rf_wb_addr9_c == rf_r1_addr9_c);
      rf_byp2_q     <= rf_wb_we_i && !rf_wb_is_x0_c && (rf_wb_addr9_c == rf_r2_addr9_c);
      rf_zero1_q    <= rf_r1_is_x0_c;
      rf_zero2_q    <= rf_r2_is_x0_c;
      rf_byp_data_q <= rf_wb_data_i;
    end
  end

  assign rs1_val_o    = rf_zero1_q ? 64'd0 : (rf_byp1_q ? rf_byp_data_q : rf_rd1_q);
  assign rs2_val_o    = rf_zero2_q ? 64'd0 : (rf_byp2_q ? rf_byp_data_q : rf_rd2_q);
  assign amo_rd_val_o = (amo_rd_idx_i == 5'd0) ? 64'd0
                      : (rf_byp1_q ? rf_byp_data_q : rf_rd1_q);

  // NPIPE EX-Stage Forwarding Network (Host Bank 0: MEM -> WB -> RF_WB -> BSRAM)
  logic [63:0] np_rs1_raw_c, np_rs2_raw_c;
  assign np_rs1_raw_c = (ex_rs1_i == 5'd0) ? 64'd0
                      : (mem_v_i && mem_reg_wr_i && !mem_is_load_i && (mem_rd_i == ex_rs1_i)) ? mem_alu_res_i
                      : (wb_v_i  && wb_reg_wr_i  && (wb_rd_i  == ex_rs1_i))                   ? wb_data_i
                      : (rf_wb_we_i && (rf_wb_bank_i == 4'd0) && (rf_wb_addr_i == ex_rs1_i))  ? rf_wb_data_i
                      : (rf_byp1_q ? rf_byp_data_q : rf_rd1_q);
  assign np_rs2_raw_c = (ex_rs2_i == 5'd0) ? 64'd0
                      : (mem_v_i && mem_reg_wr_i && !mem_is_load_i && (mem_rd_i == ex_rs2_i)) ? mem_alu_res_i
                      : (wb_v_i  && wb_reg_wr_i  && (wb_rd_i  == ex_rs2_i))                   ? wb_data_i
                      : (rf_wb_we_i && (rf_wb_bank_i == 4'd0) && (rf_wb_addr_i == ex_rs2_i))  ? rf_wb_data_i
                      : (rf_byp2_q ? rf_byp_data_q : rf_rd2_q);

  assign np_rs1_fwd_o = ex_held_q ? ex_rs1_hold_q : np_rs1_raw_c;
  assign np_rs2_fwd_o = ex_held_q ? ex_rs2_hold_q : np_rs2_raw_c;

  // =========================================================================
  // 3. RV64A + Zabha + Zacas & RVV 1.0 Decode Overlays (Slow EXEC Path)
  // =========================================================================
  always_comb begin : comb_amo_dec
    logic [2:0] f3_v;
    logic [4:0] f5_v;
    amo_dec_o       = '0;
    amo_dec_o.size  = mosaic_pkg::SZ_WORD;
    amo_dec_o.op    = mosaic_pkg::AMO_ADD;
    f3_v            = cur_ir_i[14:12];
    f5_v            = cur_ir_i[31:27];

    if (!cur_is_rvc_i && (cur_ir_i[6:0] == mosaic_pkg::OP_AMO) && (f3_v <= 3'b011)) begin
      amo_dec_o.size = f3_v;
      case (f5_v)
        5'b00010: if ((cur_ir_i[24:20] == 5'd0) && (f3_v >= 3'b010)) begin
          amo_dec_o.valid = 1'b1; amo_dec_o.is_lr = 1'b1;
        end
        5'b00011: if (f3_v >= 3'b010) begin
          amo_dec_o.valid = 1'b1; amo_dec_o.is_sc = 1'b1;
        end
        5'b00101: begin
          amo_dec_o.valid = 1'b1; amo_dec_o.is_cas = 1'b1; amo_dec_o.op = mosaic_pkg::AMO_SWAP;
        end
        5'b00001: begin amo_dec_o.valid = 1'b1; amo_dec_o.op = mosaic_pkg::AMO_SWAP; end
        5'b00000: begin amo_dec_o.valid = 1'b1; amo_dec_o.op = mosaic_pkg::AMO_ADD;  end
        5'b00100: begin amo_dec_o.valid = 1'b1; amo_dec_o.op = mosaic_pkg::AMO_XOR;  end
        5'b01100: begin amo_dec_o.valid = 1'b1; amo_dec_o.op = mosaic_pkg::AMO_AND;  end
        5'b01000: begin amo_dec_o.valid = 1'b1; amo_dec_o.op = mosaic_pkg::AMO_OR;   end
        5'b10000: begin amo_dec_o.valid = 1'b1; amo_dec_o.op = mosaic_pkg::AMO_MIN;  end
        5'b10100: begin amo_dec_o.valid = 1'b1; amo_dec_o.op = mosaic_pkg::AMO_MAX;  end
        5'b11000: begin amo_dec_o.valid = 1'b1; amo_dec_o.op = mosaic_pkg::AMO_MINU; end
        5'b11100: begin amo_dec_o.valid = 1'b1; amo_dec_o.op = mosaic_pkg::AMO_MAXU; end
        default: ;
      endcase
    end
  end

  always_comb begin : comb_rvv_dec
    logic [6:0] opc_v;
    logic [2:0] f3_v;
    logic [5:0] f6_v;
    logic [1:0] mop_v;
    logic [4:0] vs1_v, vs2_v;

    rvv_dec_o          = '0;
    rvv_dec_o.ldst_eew = 2'd2;
    rvv_dec_o.fp_fmt   = (vtype_i[5:3] == 3'd3) ? 2'd0 : ((vtype_i[5:3] == 3'd1) ? 2'd2 : 2'd1);
    rvv_dec_o.mask_en  = !cur_ir_i[25];

    opc_v = cur_ir_i[6:0];
    f3_v  = cur_ir_i[14:12];
    f6_v  = cur_ir_i[31:26];
    mop_v = cur_ir_i[27:26];
    vs1_v = cur_ir_i[19:15];
    vs2_v = cur_ir_i[24:20];

    if (!cur_is_rvc_i && ((opc_v == mosaic_pkg::OP_LOAD_FP) || (opc_v == mosaic_pkg::OP_STORE_FP))) begin
      if (((f3_v == 3'b000) || (f3_v == 3'b101) || (f3_v == 3'b110) || (f3_v == 3'b111)) &&
          ((mop_v == 2'b00) || (mop_v == 2'b10))) begin
        rvv_dec_o.is_ldst      = 1'b1;
        rvv_dec_o.ldst_we      = (opc_v == mosaic_pkg::OP_STORE_FP);
        rvv_dec_o.ldst_strided = (mop_v == 2'b10);
        rvv_dec_o.ldst_whole   = (mop_v == 2'b00) && (cur_ir_i[24:20] == 5'b01000);
        unique case (f3_v)
          3'b000:  rvv_dec_o.ldst_eew = 2'd0;
          3'b101:  rvv_dec_o.ldst_eew = 2'd1;
          3'b110:  rvv_dec_o.ldst_eew = 2'd2;
          default: rvv_dec_o.ldst_eew = 2'd3;
        endcase
      end
    end else if (!cur_is_rvc_i && (opc_v == mosaic_pkg::OP_V)) begin
      if (f3_v == 3'b111) begin
        rvv_dec_o.is_vset = 1'b1;
      end else if ((f3_v == 3'b000) || (f3_v == 3'b100) || (f3_v == 3'b011)) begin
        rvv_dec_o.form      = (f3_v == 3'b100) ? 2'd1 : ((f3_v == 3'b011) ? 2'd2 : 2'd0);
        rvv_dec_o.need_vs1  = (f3_v == 3'b000);
        rvv_dec_o.need_src3 = rvv_dec_o.mask_en || (vstart_i != 7'd0) || (vl_i < compute_vlmax(vtype_i[5:3]));
        case (f6_v)
          6'b000000: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd0;  end
          6'b000010: if (f3_v != 3'b011) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd1;  end
          6'b000011: if (f3_v != 3'b000) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd2;  end
          6'b000100: if (f3_v != 3'b011) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd13; end
          6'b000101: if (f3_v != 3'b011) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd14; end
          6'b000110: if (f3_v != 3'b011) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd15; end
          6'b000111: if (f3_v != 3'b011) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd16; end
          6'b001001: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd3;  end
          6'b001010: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd4;  end
          6'b001011: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd5;  end
          6'b001100: begin
            rvv_dec_o.is_op = 1'b1; rvv_dec_o.aux_class = 3'd5;
            rvv_dec_o.aux_sub = (f3_v == 3'b000) ? 3'd0 : 3'd1;
            rvv_dec_o.need_src3 = 1'b1;
          end
          6'b001110: if (f3_v != 3'b000) begin
            rvv_dec_o.is_op = 1'b1; rvv_dec_o.aux_class = 3'd3; rvv_dec_o.aux_sub = 3'd0;
            rvv_dec_o.need_vs1 = 1'b0; rvv_dec_o.need_src3 = 1'b1;
          end
          6'b001111: if (f3_v != 3'b000) begin
            rvv_dec_o.is_op = 1'b1; rvv_dec_o.aux_class = 3'd4; rvv_dec_o.aux_sub = 3'd0;
            rvv_dec_o.need_vs1 = 1'b0; rvv_dec_o.need_src3 = 1'b1;
          end
          6'b010111: begin
            if (!rvv_dec_o.mask_en && (vs2_v == 5'd0)) begin
              rvv_dec_o.is_op     = 1'b1;
              rvv_dec_o.aux_class = 3'd1;
              rvv_dec_o.aux_sub   = (f3_v == 3'b000) ? 3'd0 : ((f3_v == 3'b100) ? 3'd1 : 3'd2);
              rvv_dec_o.need_vs1  = (f3_v == 3'b000);
              rvv_dec_o.need_src3 = 1'b1;
            end else begin
              rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd53;
            end
          end
          6'b011000: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd17; rvv_dec_o.need_src3 = 1'b1; end
          6'b011001: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd18; rvv_dec_o.need_src3 = 1'b1; end
          6'b011010: if (f3_v != 3'b011) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd19; rvv_dec_o.need_src3 = 1'b1; end
          6'b011011: if (f3_v != 3'b011) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd20; rvv_dec_o.need_src3 = 1'b1; end
          6'b011100: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd21; rvv_dec_o.need_src3 = 1'b1; end
          6'b011101: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd22; rvv_dec_o.need_src3 = 1'b1; end
          6'b011110: if (f3_v != 3'b000) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd23; rvv_dec_o.need_src3 = 1'b1; end
          6'b011111: if (f3_v != 3'b000) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd24; rvv_dec_o.need_src3 = 1'b1; end
          6'b100101: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd8;  end
          6'b101000: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd9;  end
          6'b101001: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd10; end
          6'b100111: if (f3_v == 3'b011) begin
            rvv_dec_o.is_op     = 1'b1;
            rvv_dec_o.aux_class = 3'd1;
            rvv_dec_o.aux_sub   = 3'd0;
            rvv_dec_o.need_vs1  = 1'b1;
            rvv_dec_o.need_src3 = 1'b0;
          end
          default: ;
        endcase
      end else if ((f3_v == 3'b010) || (f3_v == 3'b110)) begin
        rvv_dec_o.form      = (f3_v == 3'b110) ? 2'd1 : 2'd0;
        rvv_dec_o.need_vs1  = (f3_v == 3'b010);
        rvv_dec_o.need_src3 = rvv_dec_o.mask_en || (vstart_i != 7'd0) || (vl_i < compute_vlmax(vtype_i[5:3]));
        case (f6_v)
          6'b000000: if (f3_v == 3'b010) begin
            rvv_dec_o.is_op = 1'b1; rvv_dec_o.aux_class = 3'd2;
            rvv_dec_o.need_vs1 = 1'b1; rvv_dec_o.need_src3 = 1'b1;
          end
          6'b001110: if (f3_v == 3'b110) begin
            rvv_dec_o.is_op = 1'b1; rvv_dec_o.aux_class = 3'd3; rvv_dec_o.aux_sub = 3'd1;
            rvv_dec_o.need_vs1 = 1'b0; rvv_dec_o.need_src3 = 1'b1;
          end
          6'b001111: if (f3_v == 3'b110) begin
            rvv_dec_o.is_op = 1'b1; rvv_dec_o.aux_class = 3'd4; rvv_dec_o.aux_sub = 3'd1;
            rvv_dec_o.need_vs1 = 1'b0; rvv_dec_o.need_src3 = 1'b1;
          end
          6'b010000: begin
            if ((f3_v == 3'b010) && (vs1_v == 5'd0)) begin
              rvv_dec_o.is_op = 1'b1; rvv_dec_o.aux_class = 3'd1; rvv_dec_o.aux_sub = 3'd3;
              rvv_dec_o.need_vs1 = 1'b0; rvv_dec_o.need_src3 = 1'b0; rvv_dec_o.writes_rd = 1'b1;
            end else if ((f3_v == 3'b110) && (vs2_v == 5'd0)) begin
              rvv_dec_o.is_op = 1'b1; rvv_dec_o.aux_class = 3'd1; rvv_dec_o.aux_sub = 3'd4;
              rvv_dec_o.need_vs1 = 1'b0; rvv_dec_o.need_src3 = 1'b1;
            end
          end
          6'b100100: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd35; end
          6'b100101: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd33; end
          6'b100110: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd36; end
          6'b100111: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd34; end
          6'b101001: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd39; rvv_dec_o.need_src3 = 1'b1; end
          6'b101011: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd40; rvv_dec_o.need_src3 = 1'b1; end
          6'b101101: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd37; rvv_dec_o.need_src3 = 1'b1; end
          6'b101111: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd38; rvv_dec_o.need_src3 = 1'b1; end
          default: ;
        endcase
      end else if ((f3_v == 3'b001) || (f3_v == 3'b101)) begin
        rvv_dec_o.is_fp     = 1'b1;
        rvv_dec_o.form      = (f3_v == 3'b101) ? 2'd1 : 2'd0;
        rvv_dec_o.need_vs1  = (f3_v == 3'b001);
        rvv_dec_o.need_src3 = rvv_dec_o.mask_en;
        case (f6_v)
          6'b000000: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd0;  end
          6'b000010: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd1;  end
          6'b100100: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd3;  end
          6'b101100: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd18; rvv_dec_o.need_src3 = 1'b1; end
          default: ;
        endcase
      end
    end
  end

  always_comb begin : comb_vset_calc
    logic [63:0] raw_vt_v;
    logic [8:0]  vt_res_v;
    logic        vt_ok_v;
    logic [7:0]  vlmax_v;
    logic [63:0] avl_v;
    if (cur_ir_i[31] == 1'b0) begin
      raw_vt_v = {53'd0, cur_ir_i[30:20]};
      avl_v    = (cur_ir_i[19:15] == 5'd0) ? ((cur_ir_i[11:7] == 5'd0) ? {56'd0, vl_i} : 64'd255) : rs1_val_o;
    end else if (cur_ir_i[30] == 1'b1) begin
      raw_vt_v = {54'd0, cur_ir_i[29:20]};
      avl_v    = {59'd0, cur_ir_i[19:15]};
    end else begin
      raw_vt_v = rs2_val_o;
      avl_v    = (cur_ir_i[19:15] == 5'd0) ? ((cur_ir_i[11:7] == 5'd0) ? {56'd0, vl_i} : 64'd255) : rs1_val_o;
    end
    vt_res_v = compute_vtype_vlmax(raw_vt_v);
    vt_ok_v  = vt_res_v[8];
    vlmax_v  = vt_res_v[7:0];
    if (vt_ok_v) begin
      vset_new_vtype_o = raw_vt_v;
      vset_new_vl_o    = (avl_v > {56'd0, vlmax_v}) ? vlmax_v : avl_v[7:0];
    end else begin
      vset_new_vtype_o = 64'h8000_0000_0000_0000; // vill = 1
      vset_new_vl_o    = 8'd0;
    end
  end

  // =========================================================================
  // 4. ID Stage & Forwarding Hold Registers
  // =========================================================================
  always_ff @(posedge clk_i) begin : ff_id_stage
    if (rst_i) begin
      id_v_q         <= 1'b0;
      id_pc_q        <= RESET_PC;
      id_next_pc_q   <= RESET_PC;
      id_ir_q        <= 32'h0000_0013;
      id_is_rvc_q    <= 1'b0;
      id_bpu_held_q  <= 1'b0;
      id_bpu_taken_q <= 1'b0;
      id_bpu_tgt_q   <= RESET_PC;
      id_bpu_ghr_q   <= 8'd0;
      id_bpu_cnt_q   <= 2'b01;
      ex_held_q      <= 1'b0;
      ex_rs1_hold_q  <= 64'd0;
      ex_rs2_hold_q  <= 64'd0;
    end else if (np_enter_i || np_flush_id_i) begin
      id_v_q        <= 1'b0;
      id_bpu_held_q <= 1'b0;
      ex_held_q     <= 1'b0;
    end else if (in_npipe_i) begin
      // EX operand hold across MEM stalls
      if (np_stall_ex_i) begin
        if (ex_v_i && !ex_held_q) begin
          ex_rs1_hold_q <= np_rs1_raw_c;
          ex_rs2_hold_q <= np_rs2_raw_c;
          ex_held_q     <= 1'b1;
        end
      end else begin
        ex_held_q <= 1'b0;
      end

      // ID stage advance + BPU prediction hold across ID stalls
      if (np_stall_id_i) begin
        if (id_v_q && !id_bpu_held_q) begin
          id_bpu_held_q  <= 1'b1;
          id_bpu_taken_q <= bpu_pred_i.taken;
          id_bpu_tgt_q   <= bpu_pred_i.target;
          id_bpu_ghr_q   <= bpu_pred_i.ghr;
          id_bpu_cnt_q   <= bpu_pred_i.bht_cnt;
        end
      end else begin
        id_bpu_held_q <= 1'b0;
        if (bpu_id_redir_o) begin
          id_v_q <= 1'b0;
        end else if (nif_ready_i) begin
          id_v_q       <= 1'b1;
          id_pc_q      <= nif_pc_i;
          id_next_pc_q <= nif_next_pc_i;
          id_ir_q      <= nif_word32_i;
          id_is_rvc_q  <= nif_is_rvc_i;
        end else begin
          id_v_q <= 1'b0;
        end
      end
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_id_ok_w = &{1'b0, bpu_pred_i.valid, bpu_pred_i.is_call, bpu_pred_i.is_ret, np_dec_w};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mcu_id_rf_stage

`default_nettype wire
`endif // MCU_ID_RF_STAGE_SV_
