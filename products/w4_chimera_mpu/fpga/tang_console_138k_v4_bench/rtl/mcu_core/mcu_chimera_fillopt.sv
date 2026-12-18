// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_chimera_fillopt.sv -- Opt 2 ISA-Agnostic Fill/Learn-Time Symbolic
// Stack-Cache, 4-Op Peephole Micro-Fuser, Multi-Marker Collapser & Dead-Flag
// Eliminator (`R01 == 0`).
//
// ZERO execution units inside this module (pure combinational descriptor
// promotion & native RV64IMACBV micro-op emission into the shared backend).
//
// Architecture:
//   * `mcu_chimera_fillopt_fold` : Runs off the execution critical path at the
//     UOC-return learn boundary (`prev_op -> next_op`). Iteratively promotes
//     2-op -> 3-op -> 4-op -> 5-op stack idioms into compact 72-bit `OP_SUPER`
//     entries stored in-place inside existing `mcu_bsram_uoc` (+0 BSRAMs!),
//     coalesces consecutive void block/end markers (`2..7` per UOC entry),
//     and sets `ir[7]` dead-flag suppression on register-bank flag-writing ALU
//     ops whose flags are unconditionally overwritten by the next op.
//   * `mcu_chimera_fillopt_emit` : Decodes `OP_SUPER` Slot-0 entries directly
//     into native 3-operand RV64 micro-ops (Pipe-0 + optional Pipe-1), plus
//     decodes `OP_SUPER` Slot-1 ALU entries for `T2-SUPER` dual-issue (up to
//     8 guest ops retired per cycle on the compact 2-wide scalar backend!).
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef MCU_CHIMERA_FILLOPT_SV_
`define MCU_CHIMERA_FILLOPT_SV_

`default_nettype none

module mcu_chimera_fillopt_fold #(
    parameter bit OPT1_AGU_EN = 1'b1
) (
    input  logic [31:0] prev_ir_i,
    input  logic [3:0]  prev_len_i,
    input  logic [31:0] prev_aux32_i,
    input  logic [3:0]  prev_msz_i,
    input  logic        prev_sext64_i,

    input  logic [31:0] next_ir_i,
    input  logic [3:0]  next_len_i,
    input  logic [31:0] next_aux32_i,
    input  logic [3:0]  next_msz_i,
    input  logic        next_sext64_i,

    input  logic [31:0] chim_vloc_mask_i,
    input  logic [95:0] gsubop_flat_i,     // 16 x 6-bit register-bank sub-op table

    output logic        sup_fold_v_o,      // 1 = promote prev in-place to OP_SUPER (clears Slot 1)
    output logic        dfe_fold_v_o,      // 1 = suppress dead flags on prev via ir[7]=1 (keeps Slot 1 pairable)
    output logic [31:0] sup_ir_o,
    output logic [3:0]  sup_len_o,
    output logic [31:0] sup_aux32_o,
    output logic [3:0]  sup_msz_o,
    output logic        in0_hold_pair_o    // 1 = next is promotable; let it promote before pairing into Slot 1
);

  import mcu_core_pkg::*;

  wire [4:0] len_sum5_c = {1'b0, prev_len_i} + {1'b0, next_len_i};
  wire       len_ok_c   = (len_sum5_c <= 5'd15);

  // Previous entry classification
  wire       p_c0_c     = (prev_ir_i[6:0] == OP_CUSTOM0);
  wire       p_sup_c    = (prev_ir_i[6:0] == OP_SUPER);
  wire [2:0] p_f3_c     = prev_ir_i[14:12];
  wire [4:0] p_sub_c    = prev_ir_i[19:15];
  wire [2:0] p_skind_c  = prev_ir_i[9:7];
  wire       p_vloc_c   = p_c0_c && (p_f3_c == 3'd2) && (p_sub_c < 5'd4) && chim_vloc_mask_i[prev_ir_i[24:20]];

  wire       p_lget_c   = p_c0_c && (p_f3_c == 3'd2) && (p_sub_c[2:0] == 3'd0) && !p_vloc_c;
  wire       p_gget_c   = p_c0_c && (p_f3_c == 3'd2) && (p_sub_c[2:0] == 3'd4);
  wire       p_rpush_c  = p_lget_c || p_gget_c;
  wire [4:0] p_rreg_c   = p_lget_c ? prev_ir_i[24:20] : {2'd0, prev_aux32_i[2:0]};
  wire       p_const_c  = p_c0_c && (p_f3_c == 3'd1) && !prev_ir_i[26] &&
                          (!prev_ir_i[25] || (prev_sext64_i == prev_aux32_i[31]));
  wire       p_ld_c     = p_c0_c && (p_f3_c == 3'd3) && !prev_ir_i[15];
  wire       p_blk_c    = p_c0_c && (p_f3_c == 3'd5) && (p_sub_c == 5'd0) &&
                          (prev_len_i == 4'd2) && !prev_aux32_i[24] && (prev_aux32_i[23:16] == 8'd0);
  wire       p_end_c    = p_c0_c && (p_f3_c == 3'd5) && (p_sub_c == 5'd4) && (prev_len_i == 4'd1);

  // Next entry classification
  wire       n_c0_c     = (next_ir_i[6:0] == OP_CUSTOM0);
  wire       n_sup_c    = (next_ir_i[6:0] == OP_SUPER);
  wire [2:0] n_f3_c     = next_ir_i[14:12];
  wire [4:0] n_sub_c    = next_ir_i[19:15];
  wire [6:0] n_f7_c     = next_ir_i[31:25];
  wire [2:0] n_skind_c  = next_ir_i[9:7];
  wire       n_vloc_c   = n_c0_c && (n_f3_c == 3'd2) && (n_sub_c < 5'd4) && chim_vloc_mask_i[next_ir_i[24:20]];

  wire       n_lget_c   = n_c0_c && (n_f3_c == 3'd2) && (n_sub_c[2:0] == 3'd0) && !n_vloc_c;
  wire       n_gget_c   = n_c0_c && (n_f3_c == 3'd2) && (n_sub_c[2:0] == 3'd4);
  wire       n_rpush_c  = n_lget_c || n_gget_c;
  wire [4:0] n_rreg_c   = n_lget_c ? next_ir_i[24:20] : {2'd0, next_aux32_i[2:0]};
  wire       n_lset_c   = n_c0_c && (n_f3_c == 3'd2) && (n_sub_c[2:0] == 3'd1) && !n_vloc_c;
  wire       n_ltee_c   = n_c0_c && (n_f3_c == 3'd2) && (n_sub_c[2:0] == 3'd2) && !n_vloc_c;
  wire       n_gset_c   = n_c0_c && (n_f3_c == 3'd2) && (n_sub_c[2:0] == 3'd5);
  wire       n_set_c    = n_lset_c || n_gset_c;
  wire [4:0] n_dreg_c   = (n_lset_c || n_ltee_c) ? next_ir_i[24:20] : {2'd0, next_aux32_i[2:0]};
  wire       n_const_c  = n_c0_c && (n_f3_c == 3'd1) && !next_ir_i[26] &&
                          (!next_ir_i[25] || (next_sext64_i == next_aux32_i[31]));
  wire       n_alu_c    = n_c0_c && (n_f3_c == 3'd0) && (n_sub_c == 5'd0);
  wire       n_mul_c    = n_c0_c && (n_f3_c == 3'd0) && (n_sub_c == 5'd1) && !n_f7_c[2]; // MUL only (zero-trap!)
  wire       n_cmp_c    = n_c0_c && (n_f3_c == 3'd0) && (n_sub_c == 5'd2) && (n_f7_c[3:0] != 4'd0);
  wire       n_eqz_c    = n_c0_c && (n_f3_c == 3'd0) && (n_sub_c == 5'd2) && (n_f7_c[3:0] == 4'd0);
  wire       n_rot_c    = n_c0_c && (n_f3_c == 3'd0) && (n_sub_c == 5'd7) && (n_f7_c[2:0] <= 3'd1);
  wire       n_ld_c     = n_c0_c && (n_f3_c == 3'd3) && !next_ir_i[15];
  wire       n_st_c     = n_c0_c && (n_f3_c == 3'd3) &&  next_ir_i[15];
  wire       n_br_if_c  = n_c0_c && (n_f3_c == 3'd5) && (n_sub_c == 5'd6) && (next_ir_i[27:25] == 3'd0);
  wire       n_if_c     = n_c0_c && (n_f3_c == 3'd5) && (n_sub_c == 5'd2);
  wire       n_blk_c    = n_c0_c && (n_f3_c == 3'd5) && (n_sub_c == 5'd0) &&
                          (next_len_i == 4'd2) && !next_aux32_i[24] && (next_aux32_i[23:16] == 8'd0);
  wire       n_end_c    = n_c0_c && (n_f3_c == 3'd5) && (n_sub_c == 5'd4) && (next_len_i == 4'd1);
  wire       n_tos_shl13_c  = n_sup_c && (n_skind_c == SUP_ALU_RI) && (next_ir_i[23:20] == 4'd0) &&
                              next_ir_i[24] && next_ir_i[14] && (next_ir_i[31:25] == 7'd12) &&
                              (next_aux32_i >= 32'd1) && (next_aux32_i <= 32'd3);
  wire       n_tos_ld_set_c = n_sup_c && (n_skind_c == SUP_MEM_LD) && !next_ir_i[29] &&
                              next_ir_i[19] && (next_ir_i[31:30] != 2'd0);

  // Hold pairing into prev.Slot1 when next is itself promotable and hasn't had a turn at Slot 0 yet
  // (v5.6: msz[3] marks entries that already evaluated at Slot 0 without folding, breaking backward Slot-1 deadlocks!)
  wire n_sup_promotable_c = n_sup_c && (
                              (n_skind_c == SUP_PAIR_RR) ||
                              (n_skind_c == SUP_PAIR_RI) ||
                              ((n_skind_c == SUP_ALU_RR)  && (next_aux32_i[3:2] == 2'd0)) ||
                              ((n_skind_c == SUP_ALU_RI)  && (next_ir_i[23:22]  == 2'd0)) ||
                              ((n_skind_c == SUP_MEM_LD)  && (next_ir_i[31:30] == 2'd0) && !(next_ir_i[29] && (next_ir_i[21:20] != 2'd0))) ||
                              ((n_skind_c == SUP_MRK_RUN) && next_ir_i[10] && (next_ir_i[13:11] < 3'd7))
                            );
  assign in0_hold_pair_o = !next_msz_i[3] && (n_rpush_c || n_const_c || n_ld_c || n_blk_c || n_end_c || n_sup_promotable_c);

  // Register-bank (`c0_f3 == 3'd6`) Dead-Flag Elimination check (100% ISA-agnostic flag-liveness!)
  wire [5:0] p_gsub_c   = gsubop_flat_i[{prev_aux32_i[9:6], 2'b00} + {2'b00, prev_aux32_i[9:6], 1'b0} +: 6];
  /* verilator lint_off UNUSEDSIGNAL */
  wire [5:0] n_gsub_c   = gsubop_flat_i[{next_aux32_i[9:6], 2'b00} + {2'b00, next_aux32_i[9:6], 1'b0} +: 6];
  wire       _unused_nir14_c = next_ir_i[14];
  /* verilator lint_on UNUSEDSIGNAL */
  wire [2:0] p_gfmt_c   = prev_ir_i[27:25];
  wire [2:0] n_gfmt_c   = next_ir_i[27:25];
  wire       p_gsetfl_c = !prev_ir_i[7] && (prev_ir_i[29] ? p_gsub_c[4] : prev_ir_i[20]);
  wire       p_gwrrd_c  = prev_ir_i[29] ? p_gsub_c[5] : prev_ir_i[28];
  wire [3:0] p_gfn_c    = prev_ir_i[29] ? p_gsub_c[3:0]
                        : ((p_gfmt_c == 3'd6) ? (prev_aux32_i[7] ? 4'd2 : 4'd1)
                        : ((p_gfmt_c == 3'd7) && prev_ir_i[30]) ? 4'd0 : prev_ir_i[24:21]);
  wire       n_gsetfl_c = !next_ir_i[7] && (next_ir_i[29] ? n_gsub_c[4] : next_ir_i[20]);
  wire [3:0] n_gfn_c    = next_ir_i[29] ? n_gsub_c[3:0]
                        : ((n_gfmt_c == 3'd6) ? (next_aux32_i[7] ? 4'd2 : 4'd1)
                        : ((n_gfmt_c == 3'd7) && next_ir_i[30]) ? 4'd0 : next_ir_i[24:21]);
  wire       p_galu_c   = p_c0_c && (p_f3_c == 3'd6) && (p_sub_c == 5'd0) && !prev_ir_i[7];
  wire       n_galu_c   = n_c0_c && (n_f3_c == 3'd6) && (n_sub_c == 5'd0);
  wire       p_no_pc_c  = !((p_gfmt_c == 3'd5) && prev_aux32_i[7] && (prev_aux32_i[2:0] == 3'd7));
  wire       p_nz_only_c= (p_gfn_c == 4'd0) || (p_gfn_c == 4'd3) || (p_gfn_c == 4'd4) ||
                          (p_gfn_c == 4'd5) || (p_gfn_c == 4'd9) || (p_gfn_c == 4'd10) || (p_gfn_c == 4'd12);
  wire       n_g32_rotx_c = (n_sub_c == 5'd5) && (next_aux32_i[21:20] == 2'b11) &&
                            ({next_aux32_i[30:28], next_aux32_i[23:22]} == 5'd0);
  wire       n_galu32_c = n_c0_c && (n_f3_c == 3'd6) &&
                          ((n_sub_c == 5'd5) || ((n_sub_c == 5'd6) && !next_aux32_i[31] && !next_aux32_i[9])) &&
                          next_aux32_i[4] && !next_ir_i[7] && !n_g32_rotx_c &&
                          ((next_aux32_i[8:5] == 4'd8) || (next_aux32_i[8:5] == 4'd13) || (next_aux32_i[8:5] == 4'd14));
  wire       n_wr_all4_c= (n_galu_c && n_gsetfl_c && ((n_gfn_c == 4'd1) || (n_gfn_c == 4'd2) || (n_gfn_c == 4'd11))) ||
                          n_galu32_c;
  wire       n_rd_fl_c  = (n_galu_c && ((n_gfn_c == 4'd13) || (n_gfn_c == 4'd14))) ||
                          (n_c0_c && (n_f3_c == 3'd6) && n_g32_rotx_c);

  wire       dfe_ok_c   = p_galu_c && p_gsetfl_c && p_gwrrd_c && p_no_pc_c &&
                          (((n_galu_c && n_gsetfl_c) || n_galu32_c) && !n_rd_fl_c && (n_wr_all4_c || p_nz_only_c));

  // Small signed 10-bit immediate check for SUP_MEM_ST ([-512..+511])
  wire       p_aux_s10_c = (prev_aux32_i[31:9] == 23'd0) || (prev_aux32_i[31:9] == 23'h7F_FFFF);

  always_comb begin : comb_fillopt_fold
    sup_fold_v_o = 1'b0;
    dfe_fold_v_o = 1'b0;
    sup_ir_o     = prev_ir_i;
    sup_len_o    = prev_len_i;
    sup_aux32_o  = prev_aux32_i;
    sup_msz_o    = prev_msz_i | 4'b1000;

    if (dfe_ok_c) begin
      dfe_fold_v_o = 1'b1;
      sup_ir_o     = prev_ir_i | 32'h0000_0080;
      sup_len_o    = prev_len_i;
      sup_aux32_o  = prev_aux32_i;
      sup_msz_o    = prev_msz_i | 4'b1000;
    end else if (len_ok_c) begin
      // ---- Stage 1: Raw OP_CUSTOM0 + OP_CUSTOM0 -> OP_SUPER ----
      if (p_rpush_c) begin
        if (n_rpush_c) begin
          sup_fold_v_o = 1'b1;
          sup_ir_o     = {10'd0, n_gget_c, p_gget_c, n_rreg_c, p_rreg_c, SUP_PAIR_RR, OP_SUPER};
          sup_aux32_o  = 32'd0;
          sup_msz_o    = 4'd0;
        end else if (n_const_c) begin
          sup_fold_v_o = 1'b1;
          sup_ir_o     = {10'd0, next_ir_i[25], p_gget_c, 5'd0, p_rreg_c, SUP_PAIR_RI, OP_SUPER};
          sup_aux32_o  = next_aux32_i;
          sup_msz_o    = 4'd0;
        end else if (p_rpush_c && n_ld_c) begin
          sup_fold_v_o = 1'b1;
          sup_ir_o     = {2'd0, 1'b0, next_ir_i[20], next_ir_i[16], next_ir_i[18:17],
                          5'd0, {1'b0, p_gget_c, 3'd0}, p_rreg_c, SUP_MEM_LD, OP_SUPER};
          sup_aux32_o  = next_aux32_i;
          sup_msz_o    = 4'd0;
        end else if (n_eqz_c) begin
          sup_fold_v_o = 1'b1;
          sup_ir_o     = {n_f7_c[6], 6'd0, p_gget_c, 2'd0, 2'd1, 5'd0, p_rreg_c, SUP_ALU_RI, OP_SUPER};
          sup_aux32_o  = 32'd0;
          sup_msz_o    = 4'd0;
        end else if (n_set_c || n_ltee_c) begin
          sup_fold_v_o = 1'b1;
          sup_ir_o     = {7'd1, p_gget_c, (n_ltee_c ? 2'd3 : n_lset_c ? 2'd1 : 2'd2), 2'd3, n_dreg_c, p_rreg_c, SUP_ALU_RI, OP_SUPER};
          sup_aux32_o  = 32'd0;
          sup_msz_o    = 4'd0;
        end else if (p_lget_c && (n_br_if_c || n_if_c)) begin
          sup_fold_v_o = 1'b1;
          sup_ir_o     = {next_ir_i[24:20], n_if_c, 1'b0, 1'b0, 4'd11, 5'd0, p_rreg_c, SUP_CMP_BR, OP_SUPER};
          sup_aux32_o  = next_aux32_i;
          sup_msz_o    = {3'd0, next_msz_i[0]};
        end else if (n_alu_c || n_mul_c || n_cmp_c || n_rot_c) begin
          // TOS-consuming reg-reg OP_SUPER: TOS op reg (r1_is_tos = aux32[9] = 1, gcnt = 2)
          sup_fold_v_o = 1'b1;
          sup_ir_o     = {n_f7_c, 5'd0, p_rreg_c, 5'd0, SUP_ALU_RR, OP_SUPER};
          sup_aux32_o  = {22'd0, 1'b1, 3'd2, p_gget_c, 1'b0, 2'd0,
                          (n_alu_c ? 2'd0 : n_mul_c ? 2'd1 : n_cmp_c ? 2'd2 : 2'd3)};
          sup_msz_o    = 4'd0;
        end
      end else if (p_const_c) begin
        if (n_set_c || n_ltee_c) begin
          sup_fold_v_o = 1'b1;
          sup_ir_o     = {prev_ir_i[25], 6'd0, 1'b0, (n_ltee_c ? 2'd3 : n_lset_c ? 2'd1 : 2'd2), 2'd3, n_dreg_c, 5'd0, SUP_ALU_RI, OP_SUPER};
          sup_aux32_o  = prev_aux32_i;
          sup_msz_o    = 4'd0;
        end else if ((n_alu_c || n_cmp_c) && (n_f7_c[6] == prev_ir_i[25])) begin
          // TOS-consuming reg-imm OP_SUPER: TOS op imm (r1_is_tos = {ir[24], ir[14]} == 2'b11, gcnt = 2)
          sup_fold_v_o = 1'b1;
          sup_ir_o     = {n_f7_c, 1'b1, 2'd0, (n_alu_c ? 2'd0 : 2'd1), 5'd0, 5'b10000, SUP_ALU_RI, OP_SUPER};
          sup_aux32_o  = prev_aux32_i;
          sup_msz_o    = 4'd0;
        end else if (n_rot_c && !prev_ir_i[25]) begin
          sup_fold_v_o = 1'b1;
          sup_ir_o     = {n_f7_c, 1'b1, 2'd0, 2'd2, 5'd0, 5'b10000, SUP_ALU_RI, OP_SUPER};
          sup_aux32_o  = prev_aux32_i;
          sup_msz_o    = 4'd0;
        end
      end else if (p_ld_c && n_set_c) begin
        // TOS-consuming linear-memory load + set: mem[TOS + off] -> reg (r1_is_tos = ir[19] = 1, gcnt = 2)
        sup_fold_v_o = 1'b1;
        sup_ir_o     = {(n_lset_c ? 2'd1 : 2'd2), 1'b0, prev_ir_i[20], prev_ir_i[16], prev_ir_i[18:17],
                        n_dreg_c, 5'b10000, 5'd0, SUP_MEM_LD, OP_SUPER};
        sup_aux32_o  = prev_aux32_i;
        sup_msz_o    = 4'd0;
      end else if (p_blk_c && n_blk_c) begin
        // Exact 2-block collapse (`SUP_BLK2`, aux32 = {blk1_end16, blk0_end16}, 0 lazy misses / 0 fake mispredicts!)
        sup_fold_v_o = 1'b1;
        sup_ir_o     = {17'd0, 4'd2, 1'b0, SUP_MRK_RUN, OP_SUPER};
        sup_aux32_o  = {next_aux32_i[15:0], prev_aux32_i[15:0]};
        sup_msz_o    = 4'd0;
      end else if (p_end_c && n_end_c) begin
        sup_fold_v_o = 1'b1;
        sup_ir_o     = {17'd0, 4'd2, 1'b1, SUP_MRK_RUN, OP_SUPER};
        sup_aux32_o  = 32'd0;
        sup_msz_o    = 4'd0;

      // ---- Stage 2..4: Iterative Promotion of Existing OP_SUPER ----
      end else if (p_sup_c) begin
        unique case (p_skind_c)
          SUP_PAIR_RR: begin
            if (prev_ir_i[23:22] != 2'd0) begin
              // Scaled-index pair {(r1 << sh), r2} + 32b ADD -> 1-uop Zba SH1ADD/SH2ADD/SH3ADD (5 ops retired!)
              if (n_alu_c && (n_f7_c == 7'd10)) begin
                sup_fold_v_o = 1'b1;
                sup_ir_o     = {1'b0, 4'd4, prev_ir_i[23:22], 5'd0, prev_ir_i[19:15], prev_ir_i[14:10], SUP_ALU_RR, OP_SUPER};
                sup_aux32_o  = {23'd0, 3'd5, prev_ir_i[21], prev_ir_i[20], 2'd0, 2'd0};
                sup_msz_o    = 4'd0;
              end
            end else if (prev_ir_i[25:24] != 2'd0) begin
              // LHS-first scaled-index pair {r1, (r2 << sh)} + 32b ADD -> 1-uop Zba SH1ADD/SH2ADD/SH3ADD (5 ops retired!)
              if (n_alu_c && (n_f7_c == 7'd10)) begin
                sup_fold_v_o = 1'b1;
                sup_ir_o     = {1'b0, 4'd4, prev_ir_i[25:24], 5'd0, prev_ir_i[14:10], prev_ir_i[19:15], SUP_ALU_RR, OP_SUPER};
                sup_aux32_o  = {23'd0, 3'd5, prev_ir_i[20], prev_ir_i[21], 2'd0, 2'd0};
                sup_msz_o    = 4'd0;
              end
            end else if (n_tos_shl13_c) begin
              // {r1, r2} + (TOS << 1..3) -> {r1, (r2 << sh)} (4 ops retired, preserves exact stack order!)
              sup_fold_v_o = 1'b1;
              sup_ir_o     = {6'd0, next_aux32_i[1:0], 2'd0, prev_ir_i[21:0]};
              sup_aux32_o  = 32'd0;
              sup_msz_o    = 4'd0;
            end else if (n_alu_c || n_mul_c || n_cmp_c || n_rot_c) begin
              sup_fold_v_o = 1'b1;
              sup_ir_o     = {n_f7_c, 5'd0, prev_ir_i[19:15], prev_ir_i[14:10], SUP_ALU_RR, OP_SUPER};
              sup_aux32_o  = {23'd0, 3'd3, prev_ir_i[21], prev_ir_i[20], 2'd0,
                              (n_alu_c ? 2'd0 : n_mul_c ? 2'd1 : n_cmp_c ? 2'd2 : 2'd3)};
              sup_msz_o    = 4'd0;
            end else if (n_st_c) begin
              sup_fold_v_o = 1'b1;
              sup_ir_o     = {5'd0, 2'd1, prev_ir_i[21], prev_ir_i[20], 1'b0, next_ir_i[18:17],
                              prev_ir_i[19:15], prev_ir_i[14:10], SUP_MEM_ST, OP_SUPER};
              sup_aux32_o  = next_aux32_i;
              sup_msz_o    = 4'd0;
            end
          end

          SUP_PAIR_RI: begin
            if ((n_alu_c || n_cmp_c) && (n_f7_c[6] == prev_ir_i[21])) begin
              sup_fold_v_o = 1'b1;
              sup_ir_o     = {n_f7_c, prev_ir_i[20], 2'd0, (n_alu_c ? 2'd0 : 2'd1),
                              5'd0, prev_ir_i[14:10], SUP_ALU_RI, OP_SUPER};
              sup_aux32_o  = prev_aux32_i;
              sup_msz_o    = 4'd0;
            end else if (n_rot_c && !prev_ir_i[21]) begin
              sup_fold_v_o = 1'b1;
              sup_ir_o     = {n_f7_c, prev_ir_i[20], 2'd0, 2'd2, 5'd0, prev_ir_i[14:10], SUP_ALU_RI, OP_SUPER};
              sup_aux32_o  = prev_aux32_i;
              sup_msz_o    = 4'd0;
            end else if (n_st_c && !prev_ir_i[21] && (next_ir_i[18:17] != 2'b11) && p_aux_s10_c) begin
              sup_fold_v_o = 1'b1;
              sup_ir_o     = {prev_aux32_i[9:5], 2'd1, 1'b0, prev_ir_i[20], 1'b1, next_ir_i[18:17],
                              prev_aux32_i[4:0], prev_ir_i[14:10], SUP_MEM_ST, OP_SUPER};
              sup_aux32_o  = next_aux32_i;
              sup_msz_o    = 4'd0;
            end
          end

          SUP_ALU_RR: begin
            if (prev_aux32_i[3:2] == 2'd0) begin
              if (n_set_c) begin
                sup_fold_v_o = 1'b1;
                sup_ir_o     = {prev_ir_i[31:25], n_dreg_c, prev_ir_i[19:0]};
                sup_aux32_o  = {prev_aux32_i[31:9], (prev_aux32_i[8:6] + 3'd1), prev_aux32_i[5:4],
                                (n_lset_c ? 2'd1 : 2'd2), prev_aux32_i[1:0]};
                sup_msz_o    = 4'd0;
              end else if (n_ltee_c && (prev_aux32_i[1:0] == 2'd0)) begin
                sup_fold_v_o = 1'b1;
                sup_ir_o     = {prev_ir_i[31:25], n_dreg_c, prev_ir_i[19:0]};
                sup_aux32_o  = {prev_aux32_i[31:9], (prev_aux32_i[8:6] + 3'd1), prev_aux32_i[5:4], 2'd3, prev_aux32_i[1:0]};
                sup_msz_o    = 4'd0;
              end else if ((prev_aux32_i[1:0] == 2'd2) && !prev_aux32_i[4] && !prev_aux32_i[5] && !prev_aux32_i[9] &&
                           (n_br_if_c || n_if_c)) begin
                sup_fold_v_o = 1'b1;
                sup_ir_o     = {next_ir_i[24:20], n_if_c, prev_ir_i[31], 1'b0, prev_ir_i[28:25],
                                prev_ir_i[19:15], prev_ir_i[14:10], SUP_CMP_BR, OP_SUPER};
                sup_aux32_o  = next_aux32_i;
                sup_msz_o    = {3'd0, next_msz_i[0]};
              end else if (OPT1_AGU_EN && (prev_aux32_i[1:0] == 2'd0) &&
                           !prev_aux32_i[4] && !prev_aux32_i[5] && !prev_aux32_i[9] &&
                           ((((prev_ir_i[31:25] == 7'd10)     && (prev_aux32_i[8:6] == 3'd3)) && (n_ld_c || n_tos_ld_set_c)) ||
                            (((prev_ir_i[31:27] == 5'b0_0100) && (prev_aux32_i[8:6] == 3'd5)) && n_ld_c))) begin
                sup_fold_v_o = 1'b1;
                sup_ir_o     = (prev_ir_i[31:27] == 5'b0_0100)
                             ? {2'd0, 1'b1, next_ir_i[20], next_ir_i[16], next_ir_i[18:17],
                                {3'd0, prev_ir_i[26:25]}, prev_ir_i[14:10], prev_ir_i[19:15], SUP_MEM_LD, OP_SUPER}
                             : n_tos_ld_set_c
                             ? {next_ir_i[31:30], 1'b1, next_ir_i[28:25],
                                next_ir_i[24:20], prev_ir_i[19:15], prev_ir_i[14:10], SUP_MEM_LD, OP_SUPER}
                             : {2'd0, 1'b1, next_ir_i[20], next_ir_i[16], next_ir_i[18:17],
                                5'd0, prev_ir_i[19:15], prev_ir_i[14:10], SUP_MEM_LD, OP_SUPER};
                sup_aux32_o  = next_aux32_i;
                sup_msz_o    = 4'd0;
              end
            end
          end

          SUP_ALU_RI: begin
            if (prev_ir_i[23:22] == 2'd0) begin
              if (n_set_c) begin
                sup_fold_v_o = 1'b1;
                sup_ir_o     = {prev_ir_i[31:24], (n_lset_c ? 2'd1 : 2'd2), prev_ir_i[21:20],
                                n_dreg_c, prev_ir_i[14:0]};
                sup_aux32_o  = prev_aux32_i;
                sup_msz_o    = 4'd0;
              end else if (n_ltee_c && (prev_ir_i[21:20] == 2'd0)) begin
                sup_fold_v_o = 1'b1;
                sup_ir_o     = {prev_ir_i[31:24], 2'd3, prev_ir_i[21:20], n_dreg_c, prev_ir_i[14:0]};
                sup_aux32_o  = prev_aux32_i;
                sup_msz_o    = 4'd0;
              end else if ((prev_ir_i[21:20] == 2'd0) && (prev_ir_i[31:25] == 7'd12) &&
                           !(prev_ir_i[24] && prev_ir_i[14]) &&
                           (prev_aux32_i >= 32'd1) && (prev_aux32_i <= 32'd3) && n_rpush_c) begin
                // (r1 << 1..3) + rpush r2 -> scaled SUP_PAIR_RR (ready for Zba SH1ADD/SH2ADD/SH3ADD!)
                sup_fold_v_o = 1'b1;
                sup_ir_o     = {8'd0, prev_aux32_i[1:0], n_gget_c, prev_ir_i[24],
                                n_rreg_c, prev_ir_i[14:10], SUP_PAIR_RR, OP_SUPER};
                sup_aux32_o  = 32'd0;
                sup_msz_o    = 4'd0;
              end else if ((prev_ir_i[21:20] == 2'd1) && (!prev_ir_i[24] || (prev_ir_i[14] && (prev_ir_i[28:25] != 4'd0))) && n_br_if_c) begin
                sup_fold_v_o = 1'b1;
                sup_ir_o     = {next_ir_i[24:20], 1'b0, prev_ir_i[31], (prev_ir_i[28:25] != 4'd0),
                                prev_ir_i[28:25], {prev_ir_i[24], 4'd0}, prev_ir_i[14:10], SUP_CMP_BR, OP_SUPER};
                sup_aux32_o  = prev_aux32_i;
                sup_msz_o    = 4'd0;
              end else if ((prev_ir_i[21:20] == 2'd1) && (prev_ir_i[28:25] == 4'd0) && !prev_ir_i[24] && n_if_c) begin
                sup_fold_v_o = 1'b1;
                sup_ir_o     = {5'd0, 1'b1, prev_ir_i[31], 1'b0, 4'd0, 5'd0, prev_ir_i[14:10], SUP_CMP_BR, OP_SUPER};
                sup_aux32_o  = next_aux32_i;
                sup_msz_o    = {3'd0, next_msz_i[0]};
              end
            end
          end

          SUP_MEM_LD: begin
            if ((prev_ir_i[31:30] == 2'd0) && !(prev_ir_i[29] && (prev_ir_i[21:20] != 2'd0)) && n_set_c) begin
              sup_fold_v_o = 1'b1;
              sup_ir_o     = {(n_lset_c ? 2'd1 : 2'd2), prev_ir_i[29:25], n_dreg_c, prev_ir_i[19:0]};
              sup_aux32_o  = prev_aux32_i;
              sup_msz_o    = 4'd0;
            end
          end

          SUP_MRK_RUN: begin
            if (prev_ir_i[10] && (prev_ir_i[14:11] < 4'd7) && n_end_c) begin
              sup_fold_v_o = 1'b1;
              sup_ir_o     = {17'd0, (prev_ir_i[14:11] + 4'd1), 1'b1, SUP_MRK_RUN, OP_SUPER};
              sup_aux32_o  = 32'd0;
              sup_msz_o    = 4'd0;
            end
          end

          default: ;
        endcase
      end
    end
    if (sup_fold_v_o) sup_len_o = len_sum5_c[3:0];
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_fold_ok_w = &{1'b0, prev_msz_i, next_msz_i, prev_sext64_i, next_sext64_i, gsubop_flat_i};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mcu_chimera_fillopt_fold


module mcu_chimera_fillopt_emit (
    // Slot-0 OP_SUPER Descriptor
    input  logic [31:0]                op0_ir_i,
    input  logic [31:0]                op0_aux32_i,
    input  logic [3:0]                 op0_msz_i,

    // Slot-1 OP_SUPER Descriptor (for T2-SUPER dual-issue on Pipe-1!)
    input  logic                       op1_v_i,
    input  logic [31:0]                op1_ir_i,
    input  logic [31:0]                op1_aux32_i,

    // Frontend Bank & Stack-RAT Context
    input  logic [3:0]                 frame_bank_i,
    input  logic [2:0]                 tos_ptr_i,
    input  logic [3:0]                 rat_cnt_i,
    input  logic [31:0]                chim_code_base_i,

    // P0 writeback target (for T2-SUPER RAW/WAW check against Slot-1 OP_SUPER!)
    input  logic                       p0_wr_v_i,
    input  logic [3:0]                 p0_wr_bank_i,
    input  logic [4:0]                 p0_wr_reg_i,
    input  logic signed [2:0]          p0_delta_i,
    // Opt 3: OP_SUPER T2-SWAP control (Slot-0 = op1 on P0, Slot-1 = op0 on P1)
    input  logic                       sup0_push_off_i,
    input  logic                       t2_sup_swap_i,

    // Slot-0 OP_SUPER Decoded Execution Outputs
    output logic                       sup0_is_uop_o,     // 1 = emits Pipe-0 (+ optional Pipe-1) uop
    output logic                       sup0_is_cmp_br_o,  // 1 = speculative EX compare-branch (SUP_CMP_BR)
    output logic                       sup0_cmp_is_if_o,
    output logic [4:0]                 sup0_br_depth_o,
    output logic [31:0]                sup0_if_tgt_o,
    output logic                       sup0_if_has_else_o,
    output logic                       sup0_if_keep_o,
    output logic                       sup0_is_mrk_o,     // 1 = SUP_MRK_RUN (0-uop multi-block / multi-end)
    output logic                       sup0_mrk_end_o,
    output logic [2:0]                 sup0_mrk_cnt_o,
    output logic [1:0]                 sup0_need_push_o,  // 0, 1, or 2 Stack-RAT free slots required
    output logic                       sup0_need_pop_o,   // 1 = consumes live TOS (requires rat_cnt >= 1)
    output logic                       sup0_can_f1_alu_o, // 1 = SUP_ALU_RR/RI(32b ADD/SUB/AND/OR/XOR, PUSH)
    output logic                       sup0_wr_v_o,
    output logic [3:0]                 sup0_wr_bank_o,
    output logic [4:0]                 sup0_wr_reg_o,
    output logic                       sup0_u1_o,
    output logic [3:0]                 sup0_r1b_o,
    output logic [4:0]                 sup0_r1_o,
    output logic                       sup0_u2_o,
    output logic [3:0]                 sup0_r2b_o,
    output logic [4:0]                 sup0_r2_o,
    output logic [31:0]                sup0_p0_insn_o,
    output mcu_core_pkg::fe_sideband_t sup0_p0_sb_o,
    output logic                       sup0_p1_v_o,
    output logic [31:0]                sup0_p1_insn_o,
    output mcu_core_pkg::fe_p1_sb_t    sup0_p1_sb_o,
    output logic signed [2:0]          sup0_delta_o,

    // Slot-1 T2-SUPER Pipe-1 Dual-Issue Outputs
    output logic                       t2_sup_ok_o,
    output logic [31:0]                t2_sup_p1_insn_o,
    output mcu_core_pkg::fe_p1_sb_t    t2_sup_p1_sb_o,
    output logic signed [2:0]          t2_sup_delta_o
);

  import mcu_core_pkg::*;

  localparam logic [3:0] BANK_WORK = 4'd1;
  localparam logic [4:0] REG_ZERO  = 5'd0;

  function automatic logic [31:0] sup_enc_alu_r(
      input logic [5:0] aop, input logic [4:0] rd, input logic [4:0] rs1, input logic [4:0] rs2
  );
    case (aop)
      6'd0:  sup_enc_alu_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b000, rd, mosaic_pkg::OP_MUL_DIV);
      6'd1:  sup_enc_alu_r = rv_enc_r(7'b0100000, rs2, rs1, 3'b000, rd, mosaic_pkg::OP_MUL_DIV);
      6'd2:  sup_enc_alu_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b001, rd, mosaic_pkg::OP_MUL_DIV);
      6'd3:  sup_enc_alu_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b010, rd, mosaic_pkg::OP_MUL_DIV);
      6'd4:  sup_enc_alu_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b011, rd, mosaic_pkg::OP_MUL_DIV);
      6'd5:  sup_enc_alu_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b100, rd, mosaic_pkg::OP_MUL_DIV);
      6'd6:  sup_enc_alu_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b101, rd, mosaic_pkg::OP_MUL_DIV);
      6'd7:  sup_enc_alu_r = rv_enc_r(7'b0100000, rs2, rs1, 3'b101, rd, mosaic_pkg::OP_MUL_DIV);
      6'd8:  sup_enc_alu_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b110, rd, mosaic_pkg::OP_MUL_DIV);
      6'd9:  sup_enc_alu_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b111, rd, mosaic_pkg::OP_MUL_DIV);
      6'd10: sup_enc_alu_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b000, rd, mosaic_pkg::OP_32);
      6'd11: sup_enc_alu_r = rv_enc_r(7'b0100000, rs2, rs1, 3'b000, rd, mosaic_pkg::OP_32);
      6'd12: sup_enc_alu_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b001, rd, mosaic_pkg::OP_32);
      6'd13: sup_enc_alu_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b101, rd, mosaic_pkg::OP_32);
      6'd14: sup_enc_alu_r = rv_enc_r(7'b0100000, rs2, rs1, 3'b101, rd, mosaic_pkg::OP_32);
      6'd17: sup_enc_alu_r = rv_enc_r(7'b0010000, rs2, rs1, 3'b010, rd, mosaic_pkg::OP_MUL_DIV);
      6'd18: sup_enc_alu_r = rv_enc_r(7'b0010000, rs2, rs1, 3'b100, rd, mosaic_pkg::OP_MUL_DIV);
      6'd19: sup_enc_alu_r = rv_enc_r(7'b0010000, rs2, rs1, 3'b110, rd, mosaic_pkg::OP_MUL_DIV);
      default: sup_enc_alu_r = rv_enc_i(12'd0, rs2, 3'b000, rd, mosaic_pkg::OP_IMM);
    endcase
  endfunction

  function automatic logic [3:0] sup_cmp_dec(input logic [3:0] cop);
    // Returns {cmp_swap, f3[2:0]}
    case (cop)
      4'd0:    return {1'b0, 3'b000}; // eqz (== 0)
      4'd1:    return {1'b0, 3'b000}; // eq
      4'd2:    return {1'b0, 3'b001}; // ne
      4'd3:    return {1'b0, 3'b100}; // lt_s
      4'd4:    return {1'b0, 3'b110}; // lt_u
      4'd5:    return {1'b1, 3'b100}; // gt_s (swap)
      4'd6:    return {1'b1, 3'b110}; // gt_u (swap)
      4'd7:    return {1'b1, 3'b101}; // le_s (swap)
      4'd8:    return {1'b1, 3'b111}; // le_u (swap)
      4'd9:    return {1'b0, 3'b101}; // ge_s
      4'd10:   return {1'b0, 3'b111}; // ge_u
      default: return {1'b0, 3'b001}; // 11 = nez (!= 0)
    endcase
  endfunction

  wire [4:0] tos_r_c   = {2'b10, tos_ptr_i};
  wire [4:0] push1_r_c = {2'b10, (tos_ptr_i + (sup0_push_off_i ? 3'd2 : 3'd1))};
  wire [4:0] push2_r_c = {2'b10, (tos_ptr_i + 3'd2)};
  wire [15:0] sup0_if_off16_c = (op0_aux32_i[31:16] != 16'd0) ? op0_aux32_i[31:16] : op0_aux32_i[15:0];

  // Slot-0 source register metadata for Opt 3 OP_SUPER T2-SWAP exact RAW/WAR/WAW check
  logic       s0_u1_c, s0_u2_c;
  logic [3:0] s0_r1b_c, s0_r2b_c;
  logic [4:0] s0_r1_c, s0_r2_c;

  // =========================================================================
  // 1. Slot-0 OP_SUPER Emitter
  // =========================================================================
  always_comb begin : comb_sup0_emit
    logic [2:0]  sk_v;
    logic [4:0]  r1_v, r2_v, rd_v;
    logic [3:0]  r1b_v, r2b_v, rdb_v;
    logic [6:0]  f7_v;
    logic [1:0]  osub_v, dmode_v;
    logic [3:0]  cdec_v;
    logic [2:0]  cf3_v;
    logic        cswp_v;
    logic [63:0] imm64_v;
    logic [9:0]  simm10_v;
    logic [31:0] simm32_v;
    logic [2:0]  gcnt_v;
    logic        alu32_f1_v, r1_tos_v;

    sup0_is_uop_o     = 1'b0;
    sup0_is_cmp_br_o  = 1'b0;
    sup0_cmp_is_if_o  = op0_ir_i[26];
    sup0_br_depth_o   = op0_ir_i[31:27];
    sup0_if_tgt_o     = chim_code_base_i + {16'd0, sup0_if_off16_c};
    sup0_if_has_else_o= (op0_aux32_i[31:16] != 16'd0);
    sup0_if_keep_o    = op0_msz_i[0];
    sup0_is_mrk_o     = 1'b0;
    sup0_mrk_end_o    = op0_ir_i[10];
    sup0_mrk_cnt_o    = op0_ir_i[13:11];
    sup0_need_push_o  = 2'd0;
    sup0_need_pop_o   = 1'b0;
    sup0_can_f1_alu_o = 1'b0;
    sup0_wr_v_o       = 1'b0;
    sup0_wr_bank_o    = BANK_WORK;
    sup0_wr_reg_o     = REG_ZERO;
    sup0_p0_insn_o    = 32'h0000_0013;
    sup0_p0_sb_o      = '0;
    sup0_p0_sb_o.r1_bank = BANK_WORK;
    sup0_p0_sb_o.r2_bank = BANK_WORK;
    sup0_p0_sb_o.rd_bank = BANK_WORK;
    sup0_p1_v_o       = 1'b0;
    sup0_p1_insn_o    = 32'h0000_0013;
    sup0_p1_sb_o      = '0;
    sup0_p1_sb_o.r1_bank = BANK_WORK;
    sup0_p1_sb_o.r2_bank = BANK_WORK;
    sup0_p1_sb_o.rd_bank = BANK_WORK;
    sup0_delta_o      = 3'sd0;
    s0_u1_c           = 1'b0;
    s0_u2_c           = 1'b0;
    s0_r1b_c          = BANK_WORK;
    s0_r2b_c          = BANK_WORK;
    s0_r1_c           = REG_ZERO;
    s0_r2_c           = REG_ZERO;

    sk_v    = op0_ir_i[9:7];
    r1_v    = op0_ir_i[14:10];
    r2_v    = op0_ir_i[19:15];
    rd_v    = op0_ir_i[24:20];
    r1b_v   = frame_bank_i;
    r2b_v   = frame_bank_i;
    rdb_v   = BANK_WORK;
    f7_v    = op0_ir_i[31:25];
    osub_v  = 2'd0;
    dmode_v = 2'd0;
    cdec_v  = 4'd0;
    cf3_v   = 3'd0;
    cswp_v  = 1'b0;
    imm64_v = f7_v[6] ? {{32{op0_aux32_i[31]}}, op0_aux32_i} : {32'd0, op0_aux32_i};
    simm10_v= {op0_ir_i[31:27], op0_ir_i[19:15]};
    simm32_v= {{22{simm10_v[9]}}, simm10_v};
    gcnt_v  = 3'd2;
    r1_tos_v= 1'b0;
    alu32_f1_v = !f7_v[6] && ((f7_v[5:0] == 6'd10) || (f7_v[5:0] == 6'd11) ||
                              (f7_v[5:0] == 6'd5)  || (f7_v[5:0] == 6'd8)  || (f7_v[5:0] == 6'd9) ||
                              (f7_v[5:2] == 4'd4));

    if (op0_ir_i[6:0] == OP_SUPER) begin
      unique case (sk_v)
        SUP_PAIR_RR: begin
          sup0_is_uop_o         = 1'b1;
          sup0_need_push_o      = 2'd2;
          sup0_delta_o          = 3'sd2;
          r1b_v                 = op0_ir_i[20] ? BANK_WORK : frame_bank_i;
          r1_v                  = op0_ir_i[20] ? (5'd1 + {2'd0, op0_ir_i[12:10]}) : op0_ir_i[14:10];
          r2b_v                 = op0_ir_i[21] ? BANK_WORK : frame_bank_i;
          r2_v                  = op0_ir_i[21] ? (5'd1 + {2'd0, op0_ir_i[17:15]}) : op0_ir_i[19:15];
          sup0_p0_sb_o.r1_bank  = r1b_v;
          sup0_p0_sb_o.rd_bank  = BANK_WORK;
          sup0_p0_sb_o.guest_commit = 1'b1;
          if (op0_ir_i[23:22] != 2'd0) begin
            sup0_p0_sb_o.zext32          = 1'b1;
            sup0_p0_sb_o.guest_extra_ret = 3'd2;
            sup0_p0_insn_o               = rv_enc_i({10'd0, op0_ir_i[23:22]}, r1_v, 3'b001, push1_r_c, mosaic_pkg::OP_IMM_32);
          end else begin
            if (op0_ir_i[25:24] != 2'd0) sup0_p0_sb_o.guest_extra_ret = 3'd2;
            sup0_p0_insn_o               = rv_enc_i(12'd0, r1_v, 3'b000, push1_r_c, mosaic_pkg::OP_IMM);
          end
          sup0_p1_v_o           = 1'b1;
          sup0_p1_sb_o.r1_bank  = r2b_v;
          sup0_p1_sb_o.rd_bank  = BANK_WORK;
          sup0_p1_sb_o.guest_commit = 1'b1;
          if (op0_ir_i[25:24] != 2'd0) begin
            sup0_p1_sb_o.imm_override = 1'b1;
            sup0_p1_sb_o.imm_val      = {30'd0, op0_ir_i[25:24]};
            sup0_p1_sb_o.zext32       = 1'b1;
            sup0_p1_insn_o            = sup_enc_alu_r(6'd12, push2_r_c, r2_v, REG_ZERO);
          end else begin
            sup0_p1_insn_o            = rv_enc_i(12'd0, r2_v, 3'b000, push2_r_c, mosaic_pkg::OP_IMM);
          end
        end

        SUP_PAIR_RI: begin
          sup0_is_uop_o            = 1'b1;
          sup0_need_push_o         = 2'd2;
          sup0_delta_o             = 3'sd2;
          r1b_v                    = op0_ir_i[20] ? BANK_WORK : frame_bank_i;
          r1_v                     = op0_ir_i[20] ? (5'd1 + {2'd0, op0_ir_i[12:10]}) : op0_ir_i[14:10];
          sup0_p0_sb_o.r1_bank     = r1b_v;
          sup0_p0_sb_o.rd_bank     = BANK_WORK;
          sup0_p0_sb_o.guest_commit= 1'b1;
          sup0_p0_insn_o           = rv_enc_i(12'd0, r1_v, 3'b000, push1_r_c, mosaic_pkg::OP_IMM);
          sup0_p1_v_o              = 1'b1;
          sup0_p1_sb_o.r1_bank     = BANK_WORK;
          sup0_p1_sb_o.rd_bank     = BANK_WORK;
          sup0_p1_sb_o.imm_override= 1'b1;
          sup0_p1_sb_o.imm_sext64  = op0_ir_i[21];
          sup0_p1_sb_o.imm_val     = op0_aux32_i;
          sup0_p1_sb_o.zext32      = !op0_ir_i[21];
          sup0_p1_sb_o.guest_commit= 1'b1;
          sup0_p1_insn_o           = rv_enc_i(12'd0, REG_ZERO, 3'b000, push2_r_c, mosaic_pkg::OP_IMM);
        end

        SUP_ALU_RR: begin
          sup0_is_uop_o  = 1'b1;
          osub_v         = op0_aux32_i[1:0];
          dmode_v        = op0_aux32_i[3:2];
          gcnt_v         = op0_aux32_i[8:6];
          r1_tos_v       = op0_aux32_i[9];
          r1b_v          = (r1_tos_v || op0_aux32_i[4]) ? BANK_WORK : frame_bank_i;
          r1_v           = r1_tos_v ? tos_r_c : (op0_aux32_i[4] ? (5'd1 + {2'd0, op0_ir_i[12:10]}) : op0_ir_i[14:10]);
          r2b_v          = op0_aux32_i[5] ? BANK_WORK : frame_bank_i;
          r2_v           = op0_aux32_i[5] ? (5'd1 + {2'd0, op0_ir_i[17:15]}) : op0_ir_i[19:15];
          rdb_v          = ((dmode_v == 2'd1) || (dmode_v == 2'd3)) ? frame_bank_i : BANK_WORK;
          rd_v           = (dmode_v == 2'd0) ? (r1_tos_v ? tos_r_c : push1_r_c)
                         : (dmode_v == 2'd2) ? (5'd1 + {2'd0, op0_ir_i[22:20]}) : op0_ir_i[24:20];
          sup0_need_pop_o  = r1_tos_v;
          sup0_need_push_o = (!r1_tos_v && ((dmode_v == 2'd0) || (dmode_v == 2'd3))) ? 2'd1 : 2'd0;
          sup0_delta_o     = r1_tos_v
                           ? (((dmode_v == 2'd0) || (dmode_v == 2'd3)) ? 3'sd0 : -3'sd1)
                           : (((dmode_v == 2'd0) || (dmode_v == 2'd3)) ? 3'sd1 :  3'sd0);
          sup0_can_f1_alu_o= !r1_tos_v && (osub_v == 2'd0) && (dmode_v == 2'd0) && alu32_f1_v;
          sup0_wr_v_o      = 1'b1;
          sup0_wr_bank_o   = rdb_v;
          sup0_wr_reg_o    = rd_v;
          s0_u1_c          = 1'b1;
          s0_r1b_c         = r1b_v;
          s0_r1_c          = r1_v;
          s0_u2_c          = 1'b1;
          s0_r2b_c         = r2b_v;
          s0_r2_c          = r2_v;
          sup0_p0_sb_o.r1_bank        = r1b_v;
          sup0_p0_sb_o.r2_bank        = r2b_v;
          sup0_p0_sb_o.rd_bank        = rdb_v;
          sup0_p0_sb_o.guest_commit   = 1'b1;
          sup0_p0_sb_o.guest_extra_ret= gcnt_v - 3'd1;
          unique case (osub_v)
            2'd0: begin // ALU
              sup0_p0_sb_o.zext32 = !f7_v[6];
              sup0_p0_insn_o      = sup_enc_alu_r(f7_v[5:0], rd_v, r1_v, r2_v);
              if (dmode_v == 2'd3) begin // LTEE -> P1 mirrors ALU into TOS / push1_r_c!
                sup0_p1_v_o          = 1'b1;
                sup0_p1_sb_o.r1_bank = r1b_v;
                sup0_p1_sb_o.r2_bank = r2b_v;
                sup0_p1_sb_o.rd_bank = BANK_WORK;
                sup0_p1_sb_o.zext32  = !f7_v[6];
                sup0_p1_insn_o       = sup_enc_alu_r(f7_v[5:0], (r1_tos_v ? tos_r_c : push1_r_c), r1_v, r2_v);
              end
            end
            2'd1: begin // MUL
              sup0_p0_sb_o.zext32 = !f7_v[6];
              sup0_p0_insn_o      = rv_enc_r(7'b0000001, r2_v, r1_v, f7_v[2:0], rd_v,
                                             f7_v[3] ? mosaic_pkg::OP_32 : mosaic_pkg::OP_MUL_DIV);
            end
            2'd2: begin // CMP
              cdec_v = sup_cmp_dec(f7_v[3:0]);
              cswp_v = cdec_v[3];
              cf3_v  = cdec_v[2:0];
              sup0_p0_sb_o.cmp_to_rd = 1'b1;
              sup0_p0_sb_o.cmp32     = !f7_v[6];
              sup0_p0_sb_o.r1_bank   = cswp_v ? r2b_v : r1b_v;
              sup0_p0_sb_o.r2_bank   = cswp_v ? r1b_v : r2b_v;
              sup0_p0_insn_o         = {7'd0, (cswp_v ? r1_v : r2_v), (cswp_v ? r2_v : r1_v),
                                        cf3_v, rd_v, mosaic_pkg::OP_BRANCH};
            end
            default: begin // ROT
              sup0_p0_sb_o.zext32 = 1'b1;
              sup0_p0_insn_o      = rv_enc_r(7'b0110000, r2_v, r1_v, f7_v[0] ? 3'b101 : 3'b001,
                                             rd_v, mosaic_pkg::OP_32);
            end
          endcase
        end

        SUP_ALU_RI: begin
          sup0_is_uop_o  = 1'b1;
          osub_v         = op0_ir_i[21:20];
          dmode_v        = op0_ir_i[23:22];
          r1_tos_v       = op0_ir_i[24] && op0_ir_i[14];
          r1b_v          = op0_ir_i[24] ? BANK_WORK : frame_bank_i;
          r1_v           = r1_tos_v ? tos_r_c : (op0_ir_i[24] ? (5'd1 + {2'd0, op0_ir_i[12:10]}) : op0_ir_i[14:10]);
          rdb_v          = ((dmode_v == 2'd1) || (dmode_v == 2'd3)) ? frame_bank_i : BANK_WORK;
          rd_v           = (dmode_v == 2'd0) ? (r1_tos_v ? tos_r_c : push1_r_c)
                         : (dmode_v == 2'd2) ? (5'd1 + {2'd0, op0_ir_i[17:15]}) : op0_ir_i[19:15];
          // Exact deterministic retired guest op count (0 msz bits needed!)
          gcnt_v         = r1_tos_v ? ((dmode_v == 2'd0) ? 3'd2 : 3'd3)
                         : (osub_v == 2'd3) ? 3'd2
                         : ((osub_v == 2'd1) && (f7_v[3:0] == 4'd0)) ? ((dmode_v == 2'd0) ? 3'd2 : 3'd3)
                         : ((dmode_v == 2'd0) ? 3'd3 : 3'd4);
          sup0_need_pop_o  = r1_tos_v;
          sup0_need_push_o = (!r1_tos_v && ((dmode_v == 2'd0) || (dmode_v == 2'd3))) ? 2'd1 : 2'd0;
          sup0_delta_o     = r1_tos_v
                           ? (((dmode_v == 2'd0) || (dmode_v == 2'd3)) ? 3'sd0 : -3'sd1)
                           : (((dmode_v == 2'd0) || (dmode_v == 2'd3)) ? 3'sd1 :  3'sd0);
          sup0_can_f1_alu_o= !r1_tos_v && (osub_v == 2'd0) && (dmode_v == 2'd0) && alu32_f1_v;
          sup0_wr_v_o      = 1'b1;
          sup0_wr_bank_o   = rdb_v;
          sup0_wr_reg_o    = rd_v;
          s0_u1_c          = (osub_v != 2'd3) || f7_v[0];
          s0_r1b_c         = r1b_v;
          s0_r1_c          = r1_v;
          sup0_p0_sb_o.r1_bank        = r1b_v;
          sup0_p0_sb_o.r2_bank        = BANK_WORK;
          sup0_p0_sb_o.rd_bank        = rdb_v;
          sup0_p0_sb_o.guest_commit   = 1'b1;
          sup0_p0_sb_o.guest_extra_ret= gcnt_v - 3'd1;
          unique case (osub_v)
            2'd0: begin // ALU with imm
              sup0_p0_sb_o.imm_override = 1'b1;
              sup0_p0_sb_o.imm_val      = imm64_v;
              sup0_p0_sb_o.zext32       = !f7_v[6];
              sup0_p0_insn_o            = sup_enc_alu_r(f7_v[5:0], rd_v, r1_v, REG_ZERO);
              if (dmode_v == 2'd3) begin // LTEE
                sup0_p1_v_o              = 1'b1;
                sup0_p1_sb_o.r1_bank     = r1b_v;
                sup0_p1_sb_o.rd_bank     = BANK_WORK;
                sup0_p1_sb_o.imm_override= 1'b1;
                sup0_p1_sb_o.imm_sext64  = f7_v[6];
                sup0_p1_sb_o.imm_val     = op0_aux32_i;
                sup0_p1_sb_o.zext32      = !f7_v[6];
                sup0_p1_insn_o           = sup_enc_alu_r(f7_v[5:0], (r1_tos_v ? tos_r_c : push1_r_c), r1_v, REG_ZERO);
              end
            end
            2'd1: begin // CMP with imm (or EQZ when f7[3:0] == 0)
              cdec_v = sup_cmp_dec(f7_v[3:0]);
              cswp_v = cdec_v[3];
              cf3_v  = cdec_v[2:0];
              sup0_p0_sb_o.cmp_to_rd = 1'b1;
              sup0_p0_sb_o.cmp32     = !f7_v[6];
              if (f7_v[3:0] == 4'd0) begin
                sup0_p0_insn_o = {7'd0, REG_ZERO, r1_v, 3'b000, rd_v, mosaic_pkg::OP_BRANCH};
              end else begin
                sup0_p0_sb_o.imm_override = 1'b1;
                sup0_p0_sb_o.imm_val      = imm64_v;
                sup0_p0_sb_o.cmp_imm_swap = cswp_v;
                sup0_p0_sb_o.r1_bank      = cswp_v ? BANK_WORK : r1b_v;
                sup0_p0_sb_o.r2_bank      = cswp_v ? r1b_v : BANK_WORK;
                sup0_p0_insn_o            = cswp_v
                                          ? {7'd0, r1_v, REG_ZERO, cf3_v, rd_v, mosaic_pkg::OP_BRANCH}
                                          : {7'd0, REG_ZERO, r1_v, cf3_v, rd_v, mosaic_pkg::OP_BRANCH};
              end
            end
            2'd2: begin // ROT with imm
              sup0_p0_sb_o.imm_override = 1'b1;
              sup0_p0_sb_o.imm_val      = imm64_v;
              sup0_p0_sb_o.zext32       = 1'b1;
              sup0_p0_insn_o            = rv_enc_r(7'b0110000, REG_ZERO, r1_v, f7_v[0] ? 3'b101 : 3'b001,
                                                   rd_v, mosaic_pkg::OP_32);
            end
            default: begin // 2'd3 = MOV (f7[0]==1: reg->reg 64b; f7[0]==0: const->reg)
              if (f7_v[0]) begin
                sup0_p0_sb_o.r1_bank = r1b_v;
                sup0_p0_sb_o.zext32  = 1'b0;
                sup0_p0_insn_o       = rv_enc_i(12'd0, r1_v, 3'b000, rd_v, mosaic_pkg::OP_IMM);
                if (dmode_v == 2'd3) begin
                  sup0_p1_v_o          = 1'b1;
                  sup0_p1_sb_o.r1_bank = r1b_v;
                  sup0_p1_sb_o.rd_bank = BANK_WORK;
                  sup0_p1_sb_o.zext32  = 1'b0;
                  sup0_p1_insn_o       = rv_enc_i(12'd0, r1_v, 3'b000, push1_r_c, mosaic_pkg::OP_IMM);
                end
              end else begin
                sup0_p0_sb_o.r1_bank      = BANK_WORK;
                sup0_p0_sb_o.imm_override = 1'b1;
                sup0_p0_sb_o.imm_val      = imm64_v;
                sup0_p0_sb_o.zext32       = !f7_v[6];
                sup0_p0_insn_o            = rv_enc_i(12'd0, REG_ZERO, 3'b000, rd_v, mosaic_pkg::OP_IMM);
                if (dmode_v == 2'd3) begin
                  sup0_p1_v_o               = 1'b1;
                  sup0_p1_sb_o.r1_bank      = BANK_WORK;
                  sup0_p1_sb_o.rd_bank      = BANK_WORK;
                  sup0_p1_sb_o.imm_override = 1'b1;
                  sup0_p1_sb_o.imm_sext64   = f7_v[6];
                  sup0_p1_sb_o.imm_val      = op0_aux32_i;
                  sup0_p1_sb_o.zext32       = !f7_v[6];
                  sup0_p1_insn_o            = rv_enc_i(12'd0, REG_ZERO, 3'b000, push1_r_c, mosaic_pkg::OP_IMM);
                end
              end
            end
          endcase
        end

        SUP_MEM_LD: begin
          sup0_is_uop_o  = 1'b1;
          dmode_v        = op0_ir_i[31:30];
          r1_tos_v       = !op0_ir_i[29] && op0_ir_i[19];
          r1b_v          = (r1_tos_v || (!op0_ir_i[29] && op0_ir_i[18])) ? BANK_WORK : frame_bank_i;
          r1_v           = r1_tos_v ? tos_r_c
                         : (!op0_ir_i[29] && op0_ir_i[18]) ? (5'd1 + {2'd0, op0_ir_i[12:10]}) : op0_ir_i[14:10];
          r2_v           = op0_ir_i[19:15];
          rdb_v          = (dmode_v == 2'd1) ? frame_bank_i : BANK_WORK;
          rd_v           = (dmode_v == 2'd0) ? push1_r_c
                         : (dmode_v == 2'd2) ? (5'd1 + {2'd0, op0_ir_i[22:20]}) : op0_ir_i[24:20];
          gcnt_v         = r1_tos_v ? 3'd2
                         : ((op0_ir_i[29] ? (((dmode_v == 2'd0) && (op0_ir_i[21:20] != 2'd0)) ? 3'd6 : 3'd4) : 3'd2) +
                            ((dmode_v != 2'd0) ? 3'd1 : 3'd0));
          sup0_need_pop_o  = r1_tos_v;
          sup0_need_push_o = (dmode_v == 2'd0) ? 2'd1 : 2'd0;
          sup0_delta_o     = r1_tos_v ? -3'sd1 : ((dmode_v == 2'd0) ? 3'sd1 : 3'sd0);
          sup0_wr_v_o      = 1'b1;
          sup0_wr_bank_o   = rdb_v;
          sup0_wr_reg_o    = rd_v;
          s0_u1_c          = 1'b1;
          s0_r1b_c         = r1b_v;
          s0_r1_c          = r1_v;
          s0_u2_c          = op0_ir_i[29];
          s0_r2b_c         = frame_bank_i;
          s0_r2_c          = r2_v;
          sup0_p0_sb_o.r1_bank        = r1b_v;
          sup0_p0_sb_o.r2_bank        = op0_ir_i[29] ? frame_bank_i : BANK_WORK;
          sup0_p0_sb_o.rd_bank        = rdb_v;
          sup0_p0_sb_o.is_linmem      = 1'b1;
          sup0_p0_sb_o.linmem_idx_en  = op0_ir_i[29];
          sup0_p0_sb_o.linmem_idx_p1  = 1'b0;
          sup0_p0_sb_o.linmem_idx_sh  = (op0_ir_i[29] && (dmode_v == 2'd0)) ? op0_ir_i[21:20] : 2'd0;
          sup0_p0_sb_o.imm_override   = 1'b1;
          sup0_p0_sb_o.imm_val        = {32'd0, op0_aux32_i};
          sup0_p0_sb_o.zext32         = !op0_ir_i[28];
          sup0_p0_sb_o.guest_commit   = 1'b1;
          sup0_p0_sb_o.guest_extra_ret= gcnt_v - 3'd1;
          sup0_p0_insn_o              = rv_enc_i({7'd0, (op0_ir_i[29] ? r2_v : REG_ZERO)}, r1_v,
                                                 {!op0_ir_i[27] && (op0_ir_i[26:25] != 2'd3), op0_ir_i[26:25]},
                                                 rd_v, mosaic_pkg::OP_LOAD);
        end

        SUP_MEM_ST: begin
          sup0_is_uop_o  = 1'b1;
          r1b_v          = op0_ir_i[23] ? BANK_WORK : frame_bank_i;
          r1_v           = op0_ir_i[23] ? (5'd1 + {2'd0, op0_ir_i[12:10]}) : op0_ir_i[14:10];
          r2b_v          = op0_ir_i[22] ? BANK_WORK : (op0_ir_i[24] ? BANK_WORK : frame_bank_i);
          r2_v           = op0_ir_i[22] ? REG_ZERO  : (op0_ir_i[24] ? (5'd1 + {2'd0, op0_ir_i[17:15]}) : op0_ir_i[19:15]);
          s0_u1_c        = 1'b1;
          s0_r1b_c       = r1b_v;
          s0_r1_c        = r1_v;
          s0_u2_c        = !op0_ir_i[22];
          s0_r2b_c       = r2b_v;
          s0_r2_c        = r2_v;
          sup0_p0_sb_o.r1_bank        = r1b_v;
          sup0_p0_sb_o.r2_bank        = r2b_v;
          sup0_p0_sb_o.rd_bank        = BANK_WORK;
          sup0_p0_sb_o.is_linmem      = 1'b1;
          sup0_p0_sb_o.imm_override   = 1'b1;
          sup0_p0_sb_o.cmp_imm_swap   = op0_ir_i[22] && (simm10_v != 10'd0);
          sup0_p0_sb_o.imm_val        = (op0_ir_i[22] && (simm10_v != 10'd0))
                                      ? {simm32_v, op0_aux32_i} : {32'd0, op0_aux32_i};
          sup0_p0_sb_o.guest_commit   = 1'b1;
          sup0_p0_sb_o.guest_extra_ret= 3'd2; // 3 ops retired!
          sup0_p0_insn_o              = rv_enc_s(12'd0, r2_v, r1_v, {1'b0, op0_ir_i[21:20]}, mosaic_pkg::OP_STORE);
        end

        SUP_CMP_BR: begin
          sup0_is_cmp_br_o = 1'b1;
          cdec_v           = sup_cmp_dec(op0_ir_i[23:20]);
          cswp_v           = cdec_v[3];
          cf3_v            = cdec_v[2:0];
          r1_tos_v         = op0_ir_i[24] && op0_ir_i[19];
          r1b_v            = r1_tos_v ? BANK_WORK : frame_bank_i;
          r1_v             = r1_tos_v ? tos_r_c   : op0_ir_i[14:10];
          r2_v             = op0_ir_i[19:15];
          imm64_v          = op0_ir_i[25] ? {{32{op0_aux32_i[31]}}, op0_aux32_i} : {32'd0, op0_aux32_i};
          gcnt_v           = r1_tos_v ? 3'd3
                           : (op0_ir_i[23:20] == 4'd11) ? 3'd2
                           : (op0_ir_i[23:20] == 4'd0)  ? 3'd3 : 3'd4;
          sup0_need_pop_o  = r1_tos_v;
          sup0_delta_o     = r1_tos_v ? -3'sd1 : 3'sd0;
          sup0_p0_sb_o.cmp32           = !op0_ir_i[25];
          sup0_p0_sb_o.guest_commit    = 1'b1;
          sup0_p0_sb_o.guest_extra_ret = gcnt_v - 3'd1;
          sup0_p0_sb_o.g_br_chk        = 1'b1;
          sup0_p0_sb_o.g_br_kind       = GBR_CMP;
          sup0_p0_sb_o.g_br_inv        = op0_ir_i[26];
          sup0_p0_sb_o.g_br_use_fe_tgt = !op0_ir_i[26];
          if ((op0_ir_i[23:20] == 4'd0) || (op0_ir_i[23:20] == 4'd11)) begin
            sup0_p0_sb_o.r1_bank = frame_bank_i;
            sup0_p0_sb_o.r2_bank = BANK_WORK;
            sup0_p0_insn_o       = {7'd0, REG_ZERO, r1_v, cf3_v, 5'd0, mosaic_pkg::OP_BRANCH};
          end else if (op0_ir_i[24]) begin // Compare vs imm32 (br_if only)
            sup0_p0_sb_o.imm_override = 1'b1;
            sup0_p0_sb_o.imm_val      = imm64_v;
            sup0_p0_sb_o.cmp_imm_swap = cswp_v;
            sup0_p0_sb_o.r1_bank      = cswp_v ? BANK_WORK : r1b_v;
            sup0_p0_sb_o.r2_bank      = cswp_v ? r1b_v     : BANK_WORK;
            sup0_p0_insn_o            = cswp_v
                                      ? {7'd0, r1_v, REG_ZERO, cf3_v, 5'd0, mosaic_pkg::OP_BRANCH}
                                      : {7'd0, REG_ZERO, r1_v, cf3_v, 5'd0, mosaic_pkg::OP_BRANCH};
          end else begin // Compare reg vs reg
            sup0_p0_sb_o.r1_bank = frame_bank_i;
            sup0_p0_sb_o.r2_bank = frame_bank_i;
            sup0_p0_insn_o       = {7'd0, (cswp_v ? r1_v : r2_v), (cswp_v ? r2_v : r1_v),
                                    cf3_v, 5'd0, mosaic_pkg::OP_BRANCH};
          end
        end

        SUP_MRK_RUN: begin
          sup0_is_mrk_o = 1'b1;
        end

        default: ;
      endcase
    end
  end

  // =========================================================================
  // 2. Slot-1 T2-SUPER Pipe-1 Emitter (Pure ALU/MOV OP_SUPER on Pipe-1!)
  // =========================================================================
  always_comb begin : comb_t2_sup_p1
    logic [2:0]  sk1_v;
    logic [1:0]  os1_v, dm1_v;
    logic [6:0]  f71_v;
    logic [3:0]  r1b_v, r2b_v, rdb_v;
    logic [4:0]  r1_v, r2_v, rd_v;
    logic        u1_v, u2_v, haz_v, rat_ok_v, elig_v, pair_rr_p0_v, pair_rr_tos_v;
    logic [3:0]  prr_yb_v;
    logic [4:0]  prr_yr_v;
    logic [2:0]  p1_slot_v;
    logic [2:0]  gcnt1_v;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [2:0]  gcnt1_m1_v;
    /* verilator lint_on UNUSEDSIGNAL */
    logic signed [4:0] rat_post_v;

    t2_sup_ok_o          = 1'b0;
    t2_sup_p1_insn_o     = 32'h0000_0013;
    t2_sup_p1_sb_o       = '0;
    t2_sup_p1_sb_o.r1_bank = BANK_WORK;
    t2_sup_p1_sb_o.r2_bank = BANK_WORK;
    t2_sup_p1_sb_o.rd_bank = BANK_WORK;
    t2_sup_delta_o       = 3'sd0;

    sk1_v      = op1_ir_i[9:7];
    f71_v      = op1_ir_i[31:25];
    os1_v      = 2'd0;
    dm1_v      = 2'd0;
    r1b_v      = frame_bank_i;
    r2b_v      = frame_bank_i;
    rdb_v      = BANK_WORK;
    r1_v       = 5'd0;
    r2_v       = 5'd0;
    rd_v       = 5'd0;
    u1_v       = 1'b0;
    u2_v       = 1'b0;
    elig_v     = 1'b0;
    pair_rr_p0_v  = !t2_sup_swap_i && (op0_ir_i[6:0] == OP_SUPER) && (op0_ir_i[9:7] == SUP_PAIR_RR);
    pair_rr_tos_v = 1'b0;
    prr_yb_v      = op0_ir_i[21] ? BANK_WORK : frame_bank_i;
    prr_yr_v      = op0_ir_i[21] ? (5'd1 + {2'd0, op0_ir_i[17:15]}) : op0_ir_i[19:15];
    gcnt1_v    = 3'd2;
    gcnt1_m1_v = 3'd1;
    p1_slot_v  = tos_ptr_i + (t2_sup_swap_i ? 3'd0 : p0_delta_i[2:0]) + 3'd1;
    rat_post_v = $signed({1'b0, rat_cnt_i}) +
                 (t2_sup_swap_i ? $signed({{2{sup0_delta_o[2]}}, sup0_delta_o})
                                : $signed({{2{p0_delta_i[2]}},   p0_delta_i}));
    rat_ok_v   = 1'b1;

    if (op1_v_i && (op1_ir_i[6:0] == OP_SUPER)) begin
      if (sk1_v == SUP_ALU_RR) begin
        os1_v = op1_aux32_i[1:0];
        dm1_v = op1_aux32_i[3:2];
        if ((os1_v == 2'd0) && (dm1_v != 2'd3) &&
            (pair_rr_p0_v ? ((op0_ir_i[25:22] == 4'd0) && op1_aux32_i[9] && (op1_aux32_i[8:6] <= 3'd3))
                          : (!op1_aux32_i[9] && (op1_aux32_i[8:6] <= 3'd4)))) begin
          elig_v        = 1'b1;
          pair_rr_tos_v = pair_rr_p0_v;
          u1_v          = 1'b1;
          u2_v          = 1'b1;
          r1b_v         = pair_rr_tos_v ? prr_yb_v : (op1_aux32_i[4] ? BANK_WORK : frame_bank_i);
          r1_v          = pair_rr_tos_v ? prr_yr_v : (op1_aux32_i[4] ? (5'd1 + {2'd0, op1_ir_i[12:10]}) : op1_ir_i[14:10]);
          r2b_v         = op1_aux32_i[5] ? BANK_WORK : frame_bank_i;
          r2_v          = op1_aux32_i[5] ? (5'd1 + {2'd0, op1_ir_i[17:15]}) : op1_ir_i[19:15];
          rdb_v         = (dm1_v == 2'd1) ? frame_bank_i : BANK_WORK;
          rd_v          = (dm1_v == 2'd0) ? {2'b10, (pair_rr_tos_v ? (tos_ptr_i + 3'd2) : p1_slot_v)}
                        : (dm1_v == 2'd2) ? (5'd1 + {2'd0, op1_ir_i[22:20]}) : op1_ir_i[24:20];
          gcnt1_v       = op1_aux32_i[8:6];
          gcnt1_m1_v    = gcnt1_v - 3'd1;
          rat_ok_v      = pair_rr_tos_v
                        ? ((dm1_v == 2'd0) ? (rat_cnt_i <= 4'd6) : (rat_cnt_i <= 4'd7))
                        : ((dm1_v != 2'd0) ? (rat_post_v <= 5'sd8) : (rat_post_v <= 5'sd7));
          t2_sup_delta_o                 = pair_rr_tos_v
                                         ? ((dm1_v == 2'd0) ? 3'sd0 : -3'sd1)
                                         : ((dm1_v == 2'd0) ? 3'sd1 :  3'sd0);
          t2_sup_p1_sb_o.r1_bank         = r1b_v;
          t2_sup_p1_sb_o.r2_bank         = r2b_v;
          t2_sup_p1_sb_o.rd_bank         = rdb_v;
          t2_sup_p1_sb_o.zext32          = !f71_v[6];
          t2_sup_p1_sb_o.guest_commit    = 1'b1;
          t2_sup_p1_sb_o.guest_extra_ret = pair_rr_tos_v ? gcnt1_v[1:0] : gcnt1_m1_v[1:0];
          t2_sup_p1_insn_o               = sup_enc_alu_r(f71_v[5:0], rd_v, r1_v, r2_v);
        end
      end else if (sk1_v == SUP_ALU_RI) begin
        os1_v = op1_ir_i[21:20];
        dm1_v = op1_ir_i[23:22];
        if ((dm1_v != 2'd3) &&
            (pair_rr_p0_v ? ((op0_ir_i[25:22] == 4'd0) && (os1_v == 2'd0) && op1_ir_i[24] && op1_ir_i[14])
                          : (((os1_v == 2'd0) || (os1_v == 2'd3)) && !(op1_ir_i[24] && op1_ir_i[14])))) begin
          elig_v        = 1'b1;
          pair_rr_tos_v = pair_rr_p0_v;
          u1_v          = (os1_v == 2'd0) || f71_v[0];
          r1b_v         = pair_rr_tos_v ? prr_yb_v : (op1_ir_i[24] ? BANK_WORK : frame_bank_i);
          r1_v          = pair_rr_tos_v ? prr_yr_v : (op1_ir_i[24] ? (5'd1 + {2'd0, op1_ir_i[12:10]}) : op1_ir_i[14:10]);
          rdb_v         = (dm1_v == 2'd1) ? frame_bank_i : BANK_WORK;
          rd_v          = (dm1_v == 2'd0) ? {2'b10, (pair_rr_tos_v ? (tos_ptr_i + 3'd2) : p1_slot_v)}
                        : (dm1_v == 2'd2) ? (5'd1 + {2'd0, op1_ir_i[17:15]}) : op1_ir_i[19:15];
          gcnt1_v       = pair_rr_tos_v ? ((dm1_v == 2'd0) ? 3'd2 : 3'd3)
                        : (os1_v == 2'd3) ? 3'd2 : ((dm1_v == 2'd0) ? 3'd3 : 3'd4);
          gcnt1_m1_v    = gcnt1_v - 3'd1;
          rat_ok_v      = pair_rr_tos_v
                        ? ((dm1_v == 2'd0) ? (rat_cnt_i <= 4'd6) : (rat_cnt_i <= 4'd7))
                        : ((dm1_v != 2'd0) ? (rat_post_v <= 5'sd8) : (rat_post_v <= 5'sd7));
          t2_sup_delta_o                 = pair_rr_tos_v
                                         ? ((dm1_v == 2'd0) ? 3'sd0 : -3'sd1)
                                         : ((dm1_v == 2'd0) ? 3'sd1 :  3'sd0);
          t2_sup_p1_sb_o.rd_bank         = rdb_v;
          t2_sup_p1_sb_o.guest_commit    = 1'b1;
          t2_sup_p1_sb_o.guest_extra_ret = pair_rr_tos_v ? gcnt1_v[1:0] : gcnt1_m1_v[1:0];
          if (os1_v == 2'd0) begin
            t2_sup_p1_sb_o.r1_bank      = r1b_v;
            t2_sup_p1_sb_o.imm_override = 1'b1;
            t2_sup_p1_sb_o.imm_sext64   = f71_v[6];
            t2_sup_p1_sb_o.imm_val      = op1_aux32_i;
            t2_sup_p1_sb_o.zext32       = !f71_v[6];
            t2_sup_p1_insn_o            = sup_enc_alu_r(f71_v[5:0], rd_v, r1_v, REG_ZERO);
          end else if (f71_v[0]) begin
            t2_sup_p1_sb_o.r1_bank      = r1b_v;
            t2_sup_p1_sb_o.zext32       = 1'b0;
            t2_sup_p1_insn_o            = rv_enc_i(12'd0, r1_v, 3'b000, rd_v, mosaic_pkg::OP_IMM);
          end else begin
            t2_sup_p1_sb_o.r1_bank      = BANK_WORK;
            t2_sup_p1_sb_o.imm_override = 1'b1;
            t2_sup_p1_sb_o.imm_sext64   = f71_v[6];
            t2_sup_p1_sb_o.imm_val      = op1_aux32_i;
            t2_sup_p1_sb_o.zext32       = !f71_v[6];
            t2_sup_p1_insn_o            = rv_enc_i(12'd0, REG_ZERO, 3'b000, rd_v, mosaic_pkg::OP_IMM);
          end
        end
      end
    end

    if (t2_sup_swap_i) begin
      // Opt 3 OP_SUPER T2-SWAP: op0 on P1 (older), op1 on P0 (younger) -> check RAW + WAR + WAW!
      haz_v = ((dm1_v != 2'd0) && (
                 (s0_u1_c && ({s0_r1b_c, s0_r1_c} == {rdb_v, rd_v})) ||
                 (s0_u2_c && ({s0_r2b_c, s0_r2_c} == {rdb_v, rd_v}))
               )) ||
              (sup0_wr_v_o && (sup0_delta_o == 3'sd0) && (
                 (u1_v && ({r1b_v, r1_v} == {sup0_wr_bank_o, sup0_wr_reg_o})) ||
                 (u2_v && ({r2b_v, r2_v} == {sup0_wr_bank_o, sup0_wr_reg_o})) ||
                 ((dm1_v != 2'd0) && ({rdb_v, rd_v} == {sup0_wr_bank_o, sup0_wr_reg_o}))
               ));
    end else begin
      haz_v = !pair_rr_tos_v && p0_wr_v_i && (
                (u1_v && ({r1b_v, r1_v} == {p0_wr_bank_i, p0_wr_reg_i})) ||
                (u2_v && ({r2b_v, r2_v} == {p0_wr_bank_i, p0_wr_reg_i})) ||
                ({rdb_v, rd_v}          == {p0_wr_bank_i, p0_wr_reg_i})
              );
    end
    t2_sup_ok_o = elig_v && rat_ok_v && !haz_v && ((rdb_v <= 4'd1) || ((rdb_v <= 4'd5) && !rd_v[4]));
  end

  assign sup0_u1_o  = s0_u1_c;
  assign sup0_r1b_o = s0_r1b_c;
  assign sup0_r1_o  = s0_r1_c;
  assign sup0_u2_o  = s0_u2_c;
  assign sup0_r2b_o = s0_r2b_c;
  assign sup0_r2_o  = s0_r2_c;

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_emit_ok_w = &{1'b0, op0_msz_i, op1_ir_i, op1_aux32_i, rat_cnt_i};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mcu_chimera_fillopt_emit

`default_nettype wire
`endif // MCU_CHIMERA_FILLOPT_SV_
