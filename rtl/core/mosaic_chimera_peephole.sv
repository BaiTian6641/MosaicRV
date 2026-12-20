// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 v3.0 — Refill-Time 4-Uop Superblock Optimizer
// (`rtl/core/mosaic_chimera_peephole.sv`, Lever L2 Peephole + Lever L3 SP-Delta)
// ============================================================================
// Strictly R01-Compliant ISA-Agnostic Combinational Refill Optimizer:
//   * ZERO hardcoded guest ISA opcodes or register names anywhere in RTL (R01).
//     Guest stack-pointer register ID is supplied solely by the software-loaded
//     pack manifest (`sp_reg_id_i[5:0]`; `6'd0` disables Lever L3 cleanly).
//   * 0 SRAM, 0 cycles added to warm 1-cycle UOC lookup critical path (runs
//     purely combinationally at cold autofill refill time, with optional 32-bit
//     running telemetry counters clocked by `clk_i` on `rf_valid_i`).
//   * Every emitted opcode is 100% native to `mosaic_chimera_uop_bridge.sv` and
//     `mosaic_alu.sv` (`ALU_ADD=0`, `ALU_SLL=2`, `ALU_PASSB=15`,
//     `ALU_SH1ADD=18`, `ALU_SH2ADD=19`, `ALU_SH3ADD=20`).
//   * Optimization Levers:
//       - Lever L2A (Temp / Dead-GPR MOV Forwarding & Elision):
//           Forwards pure register copy (`ALU_PASSB !uimm` or `ALU_ADD imm==0`
//           or `ALU_ADD reg+x0`) into adjacent consumer lane `i+1` when `rd` is
//           provably dead after `i+1` (scratch temp `rd>=32` or non-trapping
//           overwritten GPR) and compacts out lane `i`.
//       - Lever L2B (`ADDI + LD/ST` Address Folding):
//           Folds `T_tmp = rs1 + imm1` (`rd>=32` dead temp) + plain non-AMO,
//           non-linmem `LOAD`/`STORE [T_tmp + imm2]` (with `rs2 != T_tmp` on
//           stores!) into 1-uop `LD/ST [rs1 + (imm1+imm2)]` iff the sum fits
//           signed 32-bit without overflow.
//       - Lever L2C (`SLLI + ADD -> SH1ADD/SH2ADD/SH3ADD` Zba Folding):
//           Folds `T_tmp = X << {1,2,3}` (`rd>=32` dead temp) + integer `ADD`
//           consuming `T_tmp` on exactly one operand into 1-uop native Zba
//           `SH1ADD`/`SH2ADD`/`SH3ADD rd, X, Y` (properly ordering shifted `X`
//           into `rs1` and unshifted `Y` into `rs2`).
//       - Lever L3 (Hardware Stack-Pointer Delta Engine, `sp_reg_id_i != 0`):
//           Coalesces `>=2` `ADDI sp, sp, d` uops interleaved with pure non-sp
//           ALU uops or `[sp + off]` plain loads/stores into at most 1 combined
//           `ADDI sp, sp, total_delta` (or 0 `ADDI sp` uops when `total_delta
//           == 0`), enforcing 100% precise-exception safety (`retired_delta == 0`
//           at every potentially faulting memory op and at any open macro tail),
//           signed 32-bit offset overflow safety, I05 atomic-store safety, and
//           `no_irq = 1` defer guard across the folded span.
// ============================================================================

`default_nettype none

module mosaic_chimera_peephole #(
    parameter int unsigned EMIT_W                  = 4,
    parameter bit          EXT_DISJOINT_SCRATCH_EN = 1'b0
) (
    input  logic                    clk_i               = 1'b0,
    input  logic                    rst_n_i             = 1'b1,
    input  logic                    rf_valid_i          = 1'b0,

    // Pack-Manifest Generic Stack Pointer Config (0 disables Lever L3 -> R01==0)
    input  logic [5:0]              sp_reg_id_i         = 6'd0,
    input  logic                    peep_en_i           = 1'b1,
    input  logic                    sp_fold_en_i        = 1'b1,
    // Runtime 48-RAT disjoint-scratch enable (active only when EXT_DISJOINT_SCRATCH_EN==1)
    input  logic                    ext_rat_en_i        = EXT_DISJOINT_SCRATCH_EN,

    // Input 4-Uop Refill Bundle (1-to-1 with mosaic_chimera_v25_fe af_uop_*)
    input  logic [EMIT_W-1:0]       in_uop_valid_i,
    input  logic [EMIT_W*3-1:0]     in_uop_cls_i,
    input  logic [EMIT_W*2-1:0]     in_uop_dom_i,
    input  logic [EMIT_W*6-1:0]     in_uop_rd_i,
    input  logic [EMIT_W*6-1:0]     in_uop_rs1_i,
    input  logic [EMIT_W*6-1:0]     in_uop_rs2_i,
    input  logic [EMIT_W*6-1:0]     in_uop_rs3_i,
    input  logic [EMIT_W*6-1:0]     in_uop_op_i,
    input  logic [EMIT_W*3-1:0]     in_uop_msz_i,
    input  logic [EMIT_W*3-1:0]     in_uop_aux_i,
    input  logic [EMIT_W-1:0]       in_uop_use_imm_i,
    input  logic [EMIT_W-1:0]       in_uop_is_amo_i,
    input  logic [EMIT_W-1:0]       in_uop_amo_aq_i,
    input  logic [EMIT_W-1:0]       in_uop_amo_rl_i,
    input  logic [EMIT_W-1:0]       in_uop_is_linmem_i,
    input  logic [EMIT_W-1:0]       in_uop_flag0_i,
    input  logic [EMIT_W-1:0]       in_uop_flag1_i,
    input  logic [EMIT_W-1:0]       in_uop_ztso_i,
    input  logic [EMIT_W-1:0]       in_uop_wr_aux6_i,
    input  logic [EMIT_W-1:0]       in_uop_rd_aux6_i,
    input  logic [EMIT_W-1:0]       in_uop_ext_alu_i,
    input  logic [EMIT_W-1:0]       in_uop_store_auth_i,
    input  logic [EMIT_W-1:0]       in_uop_mcont_prev_i,
    input  logic [EMIT_W-1:0]       in_uop_mcont_next_i,
    input  logic [EMIT_W-1:0]       in_uop_no_irq_i,
    input  logic [EMIT_W*6-1:0]     in_uop_pcoff_i,
    input  logic [EMIT_W*64-1:0]    in_uop_imm_i,

    // Optimized 4-Uop Refill Bundle (Compacted, Architecturally Equivalent)
    output logic [EMIT_W-1:0]       out_uop_valid_o,
    output logic [EMIT_W*3-1:0]     out_uop_cls_o,
    output logic [EMIT_W*2-1:0]     out_uop_dom_o,
    output logic [EMIT_W*6-1:0]     out_uop_rd_o,
    output logic [EMIT_W*6-1:0]     out_uop_rs1_o,
    output logic [EMIT_W*6-1:0]     out_uop_rs2_o,
    output logic [EMIT_W*6-1:0]     out_uop_rs3_o,
    output logic [EMIT_W*6-1:0]     out_uop_op_o,
    output logic [EMIT_W*3-1:0]     out_uop_msz_o,
    output logic [EMIT_W*3-1:0]     out_uop_aux_o,
    output logic [EMIT_W-1:0]       out_uop_use_imm_o,
    output logic [EMIT_W-1:0]       out_uop_is_amo_o,
    output logic [EMIT_W-1:0]       out_uop_amo_aq_o,
    output logic [EMIT_W-1:0]       out_uop_amo_rl_o,
    output logic [EMIT_W-1:0]       out_uop_is_linmem_o,
    output logic [EMIT_W-1:0]       out_uop_flag0_o,
    output logic [EMIT_W-1:0]       out_uop_flag1_o,
    output logic [EMIT_W-1:0]       out_uop_ztso_o,
    output logic [EMIT_W-1:0]       out_uop_wr_aux6_o,
    output logic [EMIT_W-1:0]       out_uop_rd_aux6_o,
    output logic [EMIT_W-1:0]       out_uop_ext_alu_o,
    output logic [EMIT_W-1:0]       out_uop_store_auth_o,
    output logic [EMIT_W-1:0]       out_uop_mcont_prev_o,
    output logic [EMIT_W-1:0]       out_uop_mcont_next_o,
    output logic [EMIT_W-1:0]       out_uop_no_irq_o,
    output logic [EMIT_W*6-1:0]     out_uop_pcoff_o,
    output logic [EMIT_W*64-1:0]    out_uop_imm_o,

    // Per-Bundle Combinational Optimization Counts
    output logic [2:0]              opt_mov_elided_o,
    output logic [2:0]              opt_addi_mem_folded_o,
    output logic [2:0]              opt_shxadd_folded_o,
    output logic [2:0]              opt_sp_folded_o,

    // Running 32-bit Telemetry Counters (clocked on rf_valid_i)
    output logic [31:0]             o_mov_elided_o,
    output logic [31:0]             o_addi_mem_folded_o,
    output logic [31:0]             o_shxadd_folded_o,
    output logic [31:0]             o_sp_folded_o
`ifdef FORMAL
    , output logic [EMIT_W-1:0]     f_s1_del_o
`endif
);

    // -------------------------------------------------------------------------
    // Native W4 Micro-Op Encodings (Exact Match to mosaic_pkg & uop_bridge)
    // -------------------------------------------------------------------------
    localparam logic [2:0] UOP_ALU      = 3'd0;
    localparam logic [2:0] UOP_BRANCH   = 3'd1;
    localparam logic [2:0] UOP_MULDIV   = 3'd2;
    localparam logic [2:0] UOP_LOAD     = 3'd3;
    localparam logic [2:0] UOP_STORE    = 3'd4;

    localparam logic [5:0] ALU_ADD      = 6'd0;
    localparam logic [5:0] ALU_SLL      = 6'd2;
    localparam logic [5:0] ALU_PASSB    = 6'd15;
    localparam logic [5:0] ALU_SH1ADD   = 6'd18;
    localparam logic [5:0] ALU_SH2ADD   = 6'd19;
    localparam logic [5:0] ALU_SH3ADD   = 6'd20;
    localparam logic [5:0] ALU_ZERO     = 6'd49;

    // Negative-control formal verification mutants (all 0 in production!)
`ifdef MOSAIC_PEEPHOLE_MUTANT_SKIP_PREC_EXC
    localparam bit MUT_SKIP_PREC_EXC = 1'b1;
`else
    localparam bit MUT_SKIP_PREC_EXC = 1'b0;
`endif
`ifdef MOSAIC_PEEPHOLE_MUTANT_SKIP_OVF_CHK
    localparam bit MUT_SKIP_OVF_CHK = 1'b1;
`else
    localparam bit MUT_SKIP_OVF_CHK = 1'b0;
`endif
`ifdef MOSAIC_PEEPHOLE_MUTANT_BAD_SHXADD_ORDER
    localparam bit MUT_BAD_SHXADD_ORDER = 1'b1;
`else
    localparam bit MUT_BAD_SHXADD_ORDER = 1'b0;
`endif
`ifdef MOSAIC_PEEPHOLE_MUTANT_EXT_ELIDE_PERSIST
    localparam bit MUT_EXT_ELIDE_PERSIST = 1'b1;
`else
    localparam bit MUT_EXT_ELIDE_PERSIST = 1'b0;
`endif

    // Active 48-RAT disjoint-scratch mode: e0..e7 (32..39) are persistent guest
    // extended registers; e8..e15 (40..47) are disjoint intra-macro scratch temps.
    wire ext_disjoint_c = EXT_DISJOINT_SCRATCH_EN && ext_rat_en_i;

    // -------------------------------------------------------------------------
    // Helper Functions (Pure Combinational, 0 Latches, 0 $mul/$div/$mod)
    // -------------------------------------------------------------------------
    function automatic logic fits_s32_hi33(input logic [32:0] hi);
        fits_s32_hi33 = (hi == {33{hi[0]}});
    endfunction

    function automatic logic add35_fits_s32(input logic [34:0] a, input logic [34:0] b);
        logic [34:0] s_v;
        s_v = a + b;
        add35_fits_s32 = (s_v[34:31] == {4{s_v[31]}}) && ((s_v[30:0] == s_v[30:0]));
    endfunction

    function automatic logic is_pure_int_alu(
        input logic       v,
        input logic [2:0] cls,
        input logic [1:0] dom,
        input logic       ext,
        input logic       waux,
        input logic       raux,
        input logic       linmem,
        input logic       amo,
        input logic [2:0] aux,
        input logic       f0,
        input logic       f1
    );
        is_pure_int_alu = v && (cls == UOP_ALU) && (dom == 2'd0) &&
                          !ext && !waux && !raux && !linmem && !amo &&
                          (aux == 3'd0) && !f0 && !f1;
    endfunction

    function automatic logic is_plain_mem(
        input logic       v,
        input logic [2:0] cls,
        input logic [1:0] dom,
        input logic       ext,
        input logic       waux,
        input logic       raux,
        input logic       linmem,
        input logic       amo,
        input logic       uimm
    );
        is_plain_mem = v && ((cls == UOP_LOAD) || (cls == UOP_STORE)) && (dom == 2'd0) &&
                       !ext && !waux && !raux && !linmem && !amo && uimm;
    endfunction

    // Exact bridge physical register mapping:
    //   - Legacy 32-reg mode (`ext_disjoint == 0`):
    //       0..31 -> x0..x31; 32..39 -> x24..x31; 40..47 -> x16..x23; 48..63 -> x16..x31.
    //   - 48-RAT disjoint mode (`ext_disjoint == 1`):
    //       0..31 -> x0..x31; 32..39 -> e0..e7 (persistent); 40..47 -> e8..e15 (intra-macro scratch).
    function automatic logic [4:0] map_reg6_to_rv5(input logic [5:0] r6);
        if (!r6[5]) begin
            map_reg6_to_rv5 = r6[4:0];
        end else begin
            map_reg6_to_rv5 = r6[3] ? (5'd16 + {2'b00, r6[2:0]}) : (5'd24 + {2'b00, r6[2:0]});
        end
    endfunction

    function automatic logic [5:0] map_reg6_phys(input logic [5:0] r6, input logic ext_disj);
        if (ext_disj) begin
            map_reg6_phys = r6[5] ? {2'b10, r6[3:0]} : {1'b0, r6[4:0]};
        end else begin
            map_reg6_phys = {1'b0, map_reg6_to_rv5(r6)};
        end
    endfunction

    // Conservative register-read test: returns 1 if lane may read physical register map_reg6_phys(`r`)
    function automatic logic lane_reads_reg(
        input logic       v,
        input logic [2:0] cls,
        input logic [1:0] dom,
        input logic [5:0] rs1,
        input logic [5:0] rs2,
        input logic [5:0] rs3,
        input logic [5:0] op,
        input logic       uimm,
        input logic       ext,
        input logic       amo,
        input logic       lm,
        input logic [2:0] aux,
        input logic       f0,
        input logic       f1,
        input logic [5:0] r,
        input logic       ext_disj
    );
        logic [5:0] r6_v, r1_6_v, r2_6_v, r3_6_v;
        logic r1_v, r2_v, r3_v;
        r6_v   = map_reg6_phys(r, ext_disj);
        r1_6_v = map_reg6_phys(rs1, ext_disj);
        r2_6_v = map_reg6_phys(rs2, ext_disj);
        r3_6_v = map_reg6_phys(rs3, ext_disj);
        r1_v   = 1'b0;
        r2_v   = 1'b0;
        r3_v   = 1'b0;
        if (v && (r6_v != 6'd0)) begin
            if (dom != 2'd0) begin
                r1_v = (r1_6_v == r6_v);
                r2_v = (r2_6_v == r6_v);
                r3_v = (r3_6_v == r6_v);
            end else begin
                case (cls)
                    UOP_ALU: begin
                        if (ext || amo || lm || (aux != 3'd0) || f0 || f1) begin
                            r1_v = (r1_6_v == r6_v);
                            r2_v = (r2_6_v == r6_v);
                            r3_v = (r3_6_v == r6_v);
                        end else if (op == ALU_ZERO) begin
                            r1_v = 1'b0;
                            r2_v = 1'b0;
                        end else if (op == ALU_PASSB) begin
                            r1_v = 1'b0;
                            r2_v = !uimm && (r2_6_v == r6_v);
                        end else begin
                            r1_v = (r1_6_v == r6_v);
                            r2_v = !uimm && (r2_6_v == r6_v);
                        end
                    end
                    UOP_MULDIV: begin
                        r1_v = (r1_6_v == r6_v);
                        r2_v = (r2_6_v == r6_v);
                        r3_v = (ext || amo || lm) && (r3_6_v == r6_v);
                    end
                    UOP_BRANCH: begin
                        if (ext) begin
                            r1_v = (r1_6_v == r6_v);
                            r2_v = (r2_6_v == r6_v);
                            r3_v = (r3_6_v == r6_v);
                        end else begin
                            r1_v = (op != 6'd4) && (r1_6_v == r6_v);
                            r2_v = (op != 6'd4) && (op != 6'd5) && (r2_6_v == r6_v);
                        end
                    end
                    UOP_LOAD: begin
                        if (ext || amo || lm || !uimm) begin
                            r1_v = (r1_6_v == r6_v);
                            r2_v = (r2_6_v == r6_v);
                            r3_v = (r3_6_v == r6_v);
                        end else begin
                            r1_v = (r1_6_v == r6_v);
                        end
                    end
                    UOP_STORE: begin
                        if (ext || amo || lm || !uimm) begin
                            r1_v = (r1_6_v == r6_v);
                            r2_v = (r2_6_v == r6_v);
                            r3_v = (r3_6_v == r6_v);
                        end else begin
                            r1_v = (r1_6_v == r6_v);
                            r2_v = (r2_6_v == r6_v);
                        end
                    end
                    default: begin
                        r1_v = (r1_6_v == r6_v);
                        r2_v = (r2_6_v == r6_v);
                        r3_v = (r3_6_v == r6_v);
                    end
                endcase
            end
        end
        lane_reads_reg = r1_v || r2_v || r3_v;
    endfunction

    // True iff lane unconditionally writes full 64-bit physical integer register map_reg6_phys(`r`) with 0 trap risk
    function automatic logic lane_overwrites_reg_safe(
        input logic       v,
        input logic [2:0] cls,
        input logic [1:0] dom,
        input logic       ext,
        input logic       amo,
        input logic       linmem,
        input logic [2:0] aux,
        input logic       f0,
        input logic       f1,
        input logic [5:0] rd,
        input logic [5:0] r,
        input logic       ext_disj
    );
        logic [5:0] r6_v;
        r6_v = map_reg6_phys(r, ext_disj);
        lane_overwrites_reg_safe = v && (cls == UOP_ALU) && (dom == 2'd0) &&
                                   !ext && !amo && !linmem &&
                                   (aux == 3'd0) && !f0 && !f1 &&
                                   (r6_v != 6'd0) && (map_reg6_phys(rd, ext_disj) == r6_v);
    endfunction

    // True iff lane may synchronously trap, redirect control flow, or serialize
    function automatic logic lane_can_trap_or_ctrl(
        input logic       v,
        input logic [2:0] cls,
        input logic [1:0] dom,
        input logic       ext,
        input logic       amo,
        input logic       linmem
    );
        lane_can_trap_or_ctrl = v && !((cls == UOP_ALU) && (dom == 2'd0) && !ext && !amo && !linmem);
    endfunction

    // -------------------------------------------------------------------------
    // Stage 1: Lever L2A (MOV Forward/Elide) + L2B (ADDI+LD/ST) + L2C (SLLI+ADD)
    //          followed by Macro-Safe Compaction
    // -------------------------------------------------------------------------
    logic [EMIT_W-1:0]    s1_valid_c;
    logic [2:0]           s1_cls_c    [0:EMIT_W-1];
    logic [1:0]           s1_dom_c    [0:EMIT_W-1];
    logic [5:0]           s1_rd_c     [0:EMIT_W-1];
    logic [5:0]           s1_rs1_c    [0:EMIT_W-1];
    logic [5:0]           s1_rs2_c    [0:EMIT_W-1];
    logic [5:0]           s1_rs3_c    [0:EMIT_W-1];
    logic [5:0]           s1_op_c     [0:EMIT_W-1];
    logic [2:0]           s1_msz_c    [0:EMIT_W-1];
    logic [2:0]           s1_aux_c    [0:EMIT_W-1];
    logic [EMIT_W-1:0]    s1_uimm_c;
    logic [EMIT_W-1:0]    s1_amo_c;
    logic [EMIT_W-1:0]    s1_aq_c;
    logic [EMIT_W-1:0]    s1_rl_c;
    logic [EMIT_W-1:0]    s1_linmem_c;
    logic [EMIT_W-1:0]    s1_f0_c;
    logic [EMIT_W-1:0]    s1_f1_c;
    logic [EMIT_W-1:0]    s1_ztso_c;
    logic [EMIT_W-1:0]    s1_waux_c;
    logic [EMIT_W-1:0]    s1_raux_c;
    logic [EMIT_W-1:0]    s1_ext_c;
    logic [EMIT_W-1:0]    s1_sa_c;
    logic [EMIT_W-1:0]    s1_mprev_c;
    logic [EMIT_W-1:0]    s1_mnext_c;
    logic [EMIT_W-1:0]    s1_noirq_c;
    logic [5:0]           s1_pcoff_c  [0:EMIT_W-1];
    logic [63:0]          s1_imm_c    [0:EMIT_W-1];

    logic [2:0]           l2a_cnt_c;
    logic [2:0]           l2b_cnt_c;
    logic [2:0]           l2c_cnt_c;
`ifdef FORMAL
    logic [EMIT_W-1:0]    s1_del_c;
`endif

    always_comb begin : comb_stage1_peephole
        logic [EMIT_W-1:0] v_v, uimm_v, amo_v, aq_v, rl_v, lm_v, f0_v, f1_v;
        logic [EMIT_W-1:0] ztso_v, waux_v, raux_v, ext_v, sa_v, mprev_v, mnext_v, noirq_v;
        logic [EMIT_W-1:0] del_v, consumed_v;
        logic [2:0]        cls_v   [0:EMIT_W-1];
        logic [1:0]        dom_v   [0:EMIT_W-1];
        logic [5:0]        rd_v    [0:EMIT_W-1];
        logic [5:0]        rs1_v   [0:EMIT_W-1];
        logic [5:0]        rs2_v   [0:EMIT_W-1];
        logic [5:0]        rs3_v   [0:EMIT_W-1];
        logic [5:0]        op_v    [0:EMIT_W-1];
        logic [2:0]        msz_v   [0:EMIT_W-1];
        logic [2:0]        aux_v   [0:EMIT_W-1];
        logic [5:0]        pcoff_v [0:EMIT_W-1];
        logic [63:0]       imm_v   [0:EMIT_W-1];

        logic [2:0]        mov_c_v, addim_c_v, shx_c_v;
        logic              alu_i_v, alu_j_v, mem_j_v;
        logic [5:0]        tgt_r_v;
        logic [5:0]        tgt_r6_v, rd_j6_v, rs1_j6_v, rs2_j6_v;
        logic              j_can_trap_v;
        logic              j_same_macro_v;
        logic              ovw_by_j_alu_v, ovw_by_j_ld_v, ovw_by_j_v;
        logic              seen_rd_v, seen_ovw_v, trap_bef_ovw_v;
        logic [2:0]        ovw_idx_v;
        logic              macro_closed_v, ext_scratch_exit_dead_v;
        logic [2:0]        macro_end_idx_v, noirq_end_idx_v;
        logic              dead_after_v;
        logic              is_slli123_v, match_l2c_v, l2c_swap_v;
        logic              is_addi_v, match_l2b_v;
        logic [34:0]       sum35_v;
        logic              is_mov_v, match_l2a_v;
        logic [5:0]        mov_src_v;
        logic              j_ok_l2a_v, j_uses_rs1_v, j_uses_rs2_v;
        logic              found_nxt_v, found_prv_v;
        logic [2:0]        dst_v;

        // Default initialize ALL locals before any conditionals (0 latches!)
        v_v            = in_uop_valid_i;
        uimm_v         = in_uop_use_imm_i;
        amo_v          = in_uop_is_amo_i;
        aq_v           = in_uop_amo_aq_i;
        rl_v           = in_uop_amo_rl_i;
        lm_v           = in_uop_is_linmem_i;
        f0_v           = in_uop_flag0_i;
        f1_v           = in_uop_flag1_i;
        ztso_v         = in_uop_ztso_i;
        waux_v         = in_uop_wr_aux6_i;
        raux_v         = in_uop_rd_aux6_i;
        ext_v          = in_uop_ext_alu_i;
        sa_v           = in_uop_store_auth_i;
        mprev_v        = in_uop_mcont_prev_i;
        mnext_v        = in_uop_mcont_next_i;
        noirq_v        = in_uop_no_irq_i;
        del_v          = '0;
        consumed_v     = '0;
        mov_c_v        = 3'd0;
        addim_c_v      = 3'd0;
        shx_c_v        = 3'd0;
        alu_i_v        = 1'b0;
        alu_j_v        = 1'b0;
        mem_j_v        = 1'b0;
        tgt_r_v                 = 6'd0;
        tgt_r6_v                = 6'd0;
        rd_j6_v                 = 6'd0;
        rs1_j6_v                = 6'd0;
        rs2_j6_v                = 6'd0;
        j_can_trap_v            = 1'b0;
        j_same_macro_v          = 1'b0;
        ovw_by_j_alu_v          = 1'b0;
        ovw_by_j_ld_v           = 1'b0;
        ovw_by_j_v              = 1'b0;
        seen_rd_v               = 1'b0;
        seen_ovw_v              = 1'b0;
        trap_bef_ovw_v          = 1'b0;
        ovw_idx_v               = 3'd0;
        macro_closed_v          = 1'b0;
        ext_scratch_exit_dead_v = 1'b0;
        macro_end_idx_v         = 3'd0;
        noirq_end_idx_v         = 3'd0;
        dead_after_v            = 1'b0;
        is_slli123_v   = 1'b0;
        match_l2c_v    = 1'b0;
        l2c_swap_v     = 1'b0;
        is_addi_v      = 1'b0;
        match_l2b_v    = 1'b0;
        sum35_v        = 35'd0;
        is_mov_v       = 1'b0;
        match_l2a_v    = 1'b0;
        mov_src_v      = 6'd0;
        j_ok_l2a_v     = 1'b0;
        j_uses_rs1_v   = 1'b0;
        j_uses_rs2_v   = 1'b0;
        found_nxt_v    = 1'b0;
        found_prv_v    = 1'b0;
        dst_v          = 3'd0;

        for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
            cls_v[k]   = in_uop_cls_i[k*3 +: 3];
            dom_v[k]   = in_uop_dom_i[k*2 +: 2];
            rd_v[k]    = in_uop_rd_i[k*6 +: 6];
            rs1_v[k]   = in_uop_rs1_i[k*6 +: 6];
            rs2_v[k]   = in_uop_rs2_i[k*6 +: 6];
            rs3_v[k]   = in_uop_rs3_i[k*6 +: 6];
            op_v[k]    = in_uop_op_i[k*6 +: 6];
            msz_v[k]   = in_uop_msz_i[k*3 +: 3];
            aux_v[k]   = in_uop_aux_i[k*3 +: 3];
            pcoff_v[k] = in_uop_pcoff_i[k*6 +: 6];
            imm_v[k]   = in_uop_imm_i[k*64 +: 64];
        end

        // Greedy adjacent-pair peephole pass (handles (0,1) + (2,3) simultaneously!)
        if (peep_en_i) begin
            for (int unsigned i = 0; i < (EMIT_W - 1); i = i + 1) begin
                tgt_r_v        = rd_v[i];
                tgt_r6_v       = map_reg6_phys(rd_v[i], ext_disjoint_c);
                rd_j6_v        = map_reg6_phys(rd_v[i+1], ext_disjoint_c);
                rs1_j6_v       = map_reg6_phys(rs1_v[i+1], ext_disjoint_c);
                rs2_j6_v       = map_reg6_phys(rs2_v[i+1], ext_disjoint_c);
                alu_i_v        = is_pure_int_alu(v_v[i], cls_v[i], dom_v[i], ext_v[i], waux_v[i], raux_v[i],
                                                 lm_v[i], amo_v[i], aux_v[i], f0_v[i], f1_v[i]);
                alu_j_v        = is_pure_int_alu(v_v[i+1], cls_v[i+1], dom_v[i+1], ext_v[i+1], waux_v[i+1], raux_v[i+1],
                                                 lm_v[i+1], amo_v[i+1], aux_v[i+1], f0_v[i+1], f1_v[i+1]);
                mem_j_v        = is_plain_mem(v_v[i+1], cls_v[i+1], dom_v[i+1], ext_v[i+1], waux_v[i+1], raux_v[i+1],
                                              lm_v[i+1], amo_v[i+1], uimm_v[i+1]);
                j_can_trap_v   = lane_can_trap_or_ctrl(v_v[i+1], cls_v[i+1], dom_v[i+1],
                                                       ext_v[i+1], amo_v[i+1], lm_v[i+1]);
                j_same_macro_v = mnext_v[i] && mprev_v[i+1];

                // Exact physical liveness analysis:
                //   - Legacy 32-reg mode (`ext_disjoint_c == 0`): ALL 32 regs require explicit overwrite.
                //   - 48-RAT disjoint mode (`ext_disjoint_c == 1`): x0..x31 and persistent e0..e7 (32..39)
                //     remain 100% conservative (explicit overwrite required); disjoint intra-macro scratch
                //     temps e8..e15 (40..47) may be elided at macro exit when same-macro, closed in bundle,
                //     and unread by any subsequent lane in the bundle!
                ovw_by_j_alu_v = lane_overwrites_reg_safe(v_v[i+1], cls_v[i+1], dom_v[i+1],
                                                          ext_v[i+1], amo_v[i+1], lm_v[i+1],
                                                          aux_v[i+1], f0_v[i+1], f1_v[i+1],
                                                          rd_v[i+1], tgt_r_v, ext_disjoint_c) &&
                                 (j_same_macro_v || !mnext_v[i+1]);
                ovw_by_j_ld_v  = j_same_macro_v && mem_j_v && (cls_v[i+1] == UOP_LOAD) &&
                                 (tgt_r6_v != 6'd0) && (rd_j6_v == tgt_r6_v);
                ovw_by_j_v     = ovw_by_j_alu_v || ovw_by_j_ld_v;
                seen_rd_v      = 1'b0;
                seen_ovw_v     = ovw_by_j_v;
                // A same-macro plain LOAD fault rolls back to before lane i (so lane i's write was
                // never committed); STORE/BRANCH/cross-macro ops can trap or trigger SMC replay.
                trap_bef_ovw_v = ovw_by_j_v ? 1'b0
                               : (j_can_trap_v && !(j_same_macro_v && mem_j_v && (cls_v[i+1] == UOP_LOAD)));
                ovw_idx_v      = 3'(i + 1);

                macro_closed_v  = v_v[i+1] && !mnext_v[i+1];
                macro_end_idx_v = 3'(i + 1);
                for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
                    if ((k > (i + 1)) && v_v[k] && !macro_closed_v) begin
                        if (!mnext_v[k]) begin
                            macro_closed_v  = 1'b1;
                            macro_end_idx_v = 3'(k);
                        end
                    end
                    if ((k > (i + 1)) && v_v[k] && !seen_ovw_v) begin
                        if (lane_reads_reg(v_v[k], cls_v[k], dom_v[k], rs1_v[k], rs2_v[k], rs3_v[k],
                                           op_v[k], uimm_v[k], ext_v[k], amo_v[k], lm_v[k],
                                           aux_v[k], f0_v[k], f1_v[k], tgt_r_v, ext_disjoint_c)) begin
                            seen_rd_v = 1'b1;
                        end else if (lane_overwrites_reg_safe(v_v[k], cls_v[k], dom_v[k],
                                                              ext_v[k], amo_v[k], lm_v[k],
                                                              aux_v[k], f0_v[k], f1_v[k],
                                                              rd_v[k], tgt_r_v, ext_disjoint_c) &&
                                     !mnext_v[k]) begin
                            seen_ovw_v = 1'b1;
                            ovw_idx_v  = 3'(k);
                        end else if (lane_can_trap_or_ctrl(v_v[k], cls_v[k], dom_v[k],
                                                           ext_v[k], amo_v[k], lm_v[k])) begin
                            trap_bef_ovw_v = 1'b1;
                        end
                    end
                end

                ext_scratch_exit_dead_v = ext_disjoint_c &&
                                          tgt_r6_v[5] && (tgt_r6_v[3] || MUT_EXT_ELIDE_PERSIST) &&
                                          j_same_macro_v && macro_closed_v && !seen_rd_v;
                dead_after_v    = (tgt_r6_v != 6'd0) && !seen_rd_v &&
                                  ((seen_ovw_v && !trap_bef_ovw_v) || ext_scratch_exit_dead_v);
                noirq_end_idx_v = (seen_ovw_v && !trap_bef_ovw_v) ? ovw_idx_v : macro_end_idx_v;

                // --- Lever L2C: SLLI {1,2,3} + ADD -> SH1ADD/SH2ADD/SH3ADD ---
                is_slli123_v = alu_i_v && (op_v[i] == ALU_SLL) && uimm_v[i] &&
                               ((imm_v[i] == 64'd1) || (imm_v[i] == 64'd2) || (imm_v[i] == 64'd3));
                l2c_swap_v   = (rs2_j6_v == tgt_r6_v) && (rs1_j6_v != tgt_r6_v);
                match_l2c_v  = !consumed_v[i] && !consumed_v[i+1] && v_v[i] && v_v[i+1] &&
                               is_slli123_v && alu_j_v && (op_v[i+1] == ALU_ADD) && !uimm_v[i+1] &&
                               dead_after_v &&
                               (((rs1_j6_v == tgt_r6_v) && (rs2_j6_v != tgt_r6_v)) || l2c_swap_v);

                // --- Lever L2B: ADDI + LD/ST Address Folding ---
                is_addi_v    = alu_i_v && (op_v[i] == ALU_ADD) && uimm_v[i] &&
                               (imm_v[i] != 64'd0) && fits_s32_hi33(imm_v[i][63:31]);
                sum35_v      = {{3{imm_v[i][31]}}, imm_v[i][31:0]} + {{3{imm_v[i+1][31]}}, imm_v[i+1][31:0]};
                match_l2b_v  = !consumed_v[i] && !consumed_v[i+1] && v_v[i] && v_v[i+1] &&
                               !match_l2c_v && is_addi_v && mem_j_v &&
                               fits_s32_hi33(imm_v[i+1][63:31]) &&
                               (MUT_SKIP_OVF_CHK || (sum35_v[34:31] == {4{sum35_v[31]}})) &&
                               (rs1_j6_v == tgt_r6_v) &&
                               ((cls_v[i+1] != UOP_STORE) || (rs2_j6_v != tgt_r6_v)) &&
                               dead_after_v;

                // --- Lever L2A: Dead-Reg MOV Forwarding & Elision ---
                is_mov_v  = 1'b0;
                mov_src_v = 6'd0;
                if (alu_i_v && (tgt_r6_v != 6'd0)) begin
                    if ((op_v[i] == ALU_PASSB) && !uimm_v[i]) begin
                        is_mov_v  = 1'b1;
                        mov_src_v = rs2_v[i];
                    end else if ((op_v[i] == ALU_ADD) && uimm_v[i] && (imm_v[i] == 64'd0)) begin
                        is_mov_v  = 1'b1;
                        mov_src_v = rs1_v[i];
                    end else if ((op_v[i] == ALU_ADD) && !uimm_v[i] && (map_reg6_phys(rs2_v[i], ext_disjoint_c) == 6'd0)) begin
                        is_mov_v  = 1'b1;
                        mov_src_v = rs1_v[i];
                    end else if ((op_v[i] == ALU_ADD) && !uimm_v[i] && (map_reg6_phys(rs1_v[i], ext_disjoint_c) == 6'd0)) begin
                        is_mov_v  = 1'b1;
                        mov_src_v = rs2_v[i];
                    end
                end

                j_ok_l2a_v   = v_v[i+1] && (dom_v[i+1] == 2'd0) && !ext_v[i+1] && !amo_v[i+1] && !lm_v[i+1] &&
                               (((cls_v[i+1] == UOP_ALU) && (aux_v[i+1] == 3'd0) && !f0_v[i+1] && !f1_v[i+1]) ||
                                (cls_v[i+1] == UOP_MULDIV) ||
                                (((cls_v[i+1] == UOP_LOAD) || (cls_v[i+1] == UOP_STORE)) && uimm_v[i+1]));
                j_uses_rs1_v = 1'b0;
                j_uses_rs2_v = 1'b0;
                if (j_ok_l2a_v) begin
                    case (cls_v[i+1])
                        UOP_ALU: begin
                            j_uses_rs1_v = (op_v[i+1] != ALU_PASSB) && (op_v[i+1] != ALU_ZERO);
                            j_uses_rs2_v = !uimm_v[i+1] && (op_v[i+1] != ALU_ZERO);
                        end
                        UOP_MULDIV: begin
                            j_uses_rs1_v = 1'b1;
                            j_uses_rs2_v = 1'b1;
                        end
                        UOP_LOAD: begin
                            j_uses_rs1_v = 1'b1;
                        end
                        UOP_STORE: begin
                            j_uses_rs1_v = 1'b1;
                            j_uses_rs2_v = 1'b1;
                        end
                        default: begin
                            j_uses_rs1_v = 1'b0;
                            j_uses_rs2_v = 1'b0;
                        end
                    endcase
                end

                match_l2a_v = !consumed_v[i] && !consumed_v[i+1] && v_v[i] && v_v[i+1] &&
                              !match_l2c_v && !match_l2b_v &&
                              is_mov_v && j_ok_l2a_v && dead_after_v &&
                              ((j_uses_rs1_v && (rs1_j6_v == tgt_r6_v)) ||
                               (j_uses_rs2_v && (rs2_j6_v == tgt_r6_v)));

                if (match_l2c_v) begin
                    del_v[i]        = 1'b1;
                    consumed_v[i]   = 1'b1;
                    consumed_v[i+1] = 1'b1;
                    op_v[i+1]       = (imm_v[i][1:0] == 2'd1) ? ALU_SH1ADD
                                    : ((imm_v[i][1:0] == 2'd2) ? ALU_SH2ADD : ALU_SH3ADD);
                    if (l2c_swap_v) begin
                        if (MUT_BAD_SHXADD_ORDER) begin
                            rs2_v[i+1] = rs1_v[i];
                        end else begin
                            rs2_v[i+1] = rs1_v[i+1];
                            rs1_v[i+1] = rs1_v[i];
                        end
                    end else begin
                        rs1_v[i+1] = rs1_v[i];
                    end
                    uimm_v[i+1]  = 1'b0;
                    imm_v[i+1]   = 64'd0;
                    pcoff_v[i+1] = j_same_macro_v ? pcoff_v[i] : pcoff_v[i+1];
                    noirq_v[i+1] = 1'b1;
                    if (noirq_end_idx_v > 3'(i + 1)) begin
                        for (int unsigned m = 0; m < EMIT_W; m = m + 1) begin
                            if ((m > (i + 1)) && (m <= int'(noirq_end_idx_v)) && v_v[m]) begin
                                noirq_v[m] = 1'b1;
                            end
                        end
                    end
                    shx_c_v      = shx_c_v + 3'd1;
                end else if (match_l2b_v) begin
                    del_v[i]        = 1'b1;
                    consumed_v[i]   = 1'b1;
                    consumed_v[i+1] = 1'b1;
                    rs1_v[i+1]      = rs1_v[i];
                    imm_v[i+1]      = {{32{sum35_v[31]}}, sum35_v[31:0]};
                    pcoff_v[i+1]    = j_same_macro_v ? pcoff_v[i] : pcoff_v[i+1];
                    noirq_v[i+1]    = 1'b1;
                    if (noirq_end_idx_v > 3'(i + 1)) begin
                        for (int unsigned m = 0; m < EMIT_W; m = m + 1) begin
                            if ((m > (i + 1)) && (m <= int'(noirq_end_idx_v)) && v_v[m]) begin
                                noirq_v[m] = 1'b1;
                            end
                        end
                    end
                    addim_c_v       = addim_c_v + 3'd1;
                end else if (match_l2a_v) begin
                    del_v[i]        = 1'b1;
                    consumed_v[i]   = 1'b1;
                    consumed_v[i+1] = 1'b1;
                    if (j_uses_rs1_v && (rs1_j6_v == tgt_r6_v)) begin
                        rs1_v[i+1] = mov_src_v;
                    end
                    if (j_uses_rs2_v && (rs2_j6_v == tgt_r6_v)) begin
                        rs2_v[i+1] = mov_src_v;
                    end
                    pcoff_v[i+1] = j_same_macro_v ? pcoff_v[i] : pcoff_v[i+1];
                    noirq_v[i+1] = 1'b1;
                    if (noirq_end_idx_v > 3'(i + 1)) begin
                        for (int unsigned m = 0; m < EMIT_W; m = m + 1) begin
                            if ((m > (i + 1)) && (m <= int'(noirq_end_idx_v)) && v_v[m]) begin
                                noirq_v[m] = 1'b1;
                            end
                        end
                    end
                    mov_c_v = mov_c_v + 3'd1;
                end
            end
        end

        // Universal Macro-Boundary Repair (preserves I05: only clears 1->0!)
        for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
            if (del_v[k]) begin
                if (!mprev_v[k] && mnext_v[k]) begin
                    found_nxt_v = 1'b0;
                    for (int unsigned n = 0; n < EMIT_W; n = n + 1) begin
                        if ((n > k) && v_v[n] && !del_v[n] && !found_nxt_v) begin
                            mprev_v[n]  = 1'b0;
                            found_nxt_v = 1'b1;
                        end
                    end
                end else if (mprev_v[k] && !mnext_v[k]) begin
                    found_prv_v = 1'b0;
                    for (int p = int'(EMIT_W) - 1; p >= 0; p = p - 1) begin
                        if ((p < int'(k)) && v_v[p] && !del_v[p] && !found_prv_v) begin
                            mnext_v[p]  = 1'b0;
                            found_prv_v = 1'b1;
                        end
                    end
                end
            end
        end

        // Compact surviving Stage 1 lanes into dense s1_* slots 0..N-1
        s1_valid_c  = '0;
        s1_uimm_c   = '0;
        s1_amo_c    = '0;
        s1_aq_c     = '0;
        s1_rl_c     = '0;
        s1_linmem_c = '0;
        s1_f0_c     = '0;
        s1_f1_c     = '0;
        s1_ztso_c   = '0;
        s1_waux_c   = '0;
        s1_raux_c   = '0;
        s1_ext_c    = '0;
        s1_sa_c     = '0;
        s1_mprev_c  = '0;
        s1_mnext_c  = '0;
        s1_noirq_c  = '0;
        for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
            s1_cls_c[k]   = 3'd0;
            s1_dom_c[k]   = 2'd0;
            s1_rd_c[k]    = 6'd0;
            s1_rs1_c[k]   = 6'd0;
            s1_rs2_c[k]   = 6'd0;
            s1_rs3_c[k]   = 6'd0;
            s1_op_c[k]    = 6'd0;
            s1_msz_c[k]   = 3'd0;
            s1_aux_c[k]   = 3'd0;
            s1_pcoff_c[k] = 6'd0;
            s1_imm_c[k]   = 64'd0;
        end

        dst_v = 3'd0;
        for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
            if (v_v[k] && !del_v[k]) begin
                s1_valid_c[dst_v[1:0]]  = 1'b1;
                s1_cls_c[dst_v[1:0]]    = cls_v[k];
                s1_dom_c[dst_v[1:0]]    = dom_v[k];
                s1_rd_c[dst_v[1:0]]     = rd_v[k];
                s1_rs1_c[dst_v[1:0]]    = rs1_v[k];
                s1_rs2_c[dst_v[1:0]]    = rs2_v[k];
                s1_rs3_c[dst_v[1:0]]    = rs3_v[k];
                s1_op_c[dst_v[1:0]]     = op_v[k];
                s1_msz_c[dst_v[1:0]]    = msz_v[k];
                s1_aux_c[dst_v[1:0]]    = aux_v[k];
                s1_uimm_c[dst_v[1:0]]   = uimm_v[k];
                s1_amo_c[dst_v[1:0]]    = amo_v[k];
                s1_aq_c[dst_v[1:0]]     = aq_v[k];
                s1_rl_c[dst_v[1:0]]     = rl_v[k];
                s1_linmem_c[dst_v[1:0]] = lm_v[k];
                s1_f0_c[dst_v[1:0]]     = f0_v[k];
                s1_f1_c[dst_v[1:0]]     = f1_v[k];
                s1_ztso_c[dst_v[1:0]]   = ztso_v[k];
                s1_waux_c[dst_v[1:0]]   = waux_v[k];
                s1_raux_c[dst_v[1:0]]   = raux_v[k];
                s1_ext_c[dst_v[1:0]]    = ext_v[k];
                s1_sa_c[dst_v[1:0]]     = sa_v[k];
                s1_mprev_c[dst_v[1:0]]  = mprev_v[k];
                s1_mnext_c[dst_v[1:0]]  = mnext_v[k];
                s1_noirq_c[dst_v[1:0]]  = noirq_v[k];
                s1_pcoff_c[dst_v[1:0]]  = pcoff_v[k];
                s1_imm_c[dst_v[1:0]]    = imm_v[k];
                dst_v                   = dst_v + 3'd1;
            end
        end

        l2a_cnt_c = mov_c_v;
        l2b_cnt_c = addim_c_v;
        l2c_cnt_c = shx_c_v;
`ifdef FORMAL
        s1_del_c  = del_v;
`endif
    end

    // -------------------------------------------------------------------------
    // Stage 2: Lever L3 — Hardware Stack-Pointer Delta Engine (SP-Folding)
    //          (Enabled strictly iff `sp_fold_en_i && (sp_reg_id_i != 6'd0)`)
    // -------------------------------------------------------------------------
    logic [EMIT_W-1:0] sp_is_addi_c;
    logic [EMIT_W-1:0] sp_is_mem_c;
    logic [EMIT_W-1:0] sp_is_nonsp_alu_c;

    always_comb begin : comb_sp_classify
        logic       pure_alu_v, plain_mem_v;
        logic [5:0] sp6_v, k_rd6_v, k_rs1_6_v, k_rs2_6_v;
        pure_alu_v        = 1'b0;
        plain_mem_v       = 1'b0;
        sp6_v             = map_reg6_phys(sp_reg_id_i, ext_disjoint_c);
        k_rd6_v           = 6'd0;
        k_rs1_6_v         = 6'd0;
        k_rs2_6_v         = 6'd0;
        sp_is_addi_c      = '0;
        sp_is_mem_c       = '0;
        sp_is_nonsp_alu_c = '0;
        for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
            pure_alu_v  = is_pure_int_alu(s1_valid_c[k], s1_cls_c[k], s1_dom_c[k], s1_ext_c[k],
                                          s1_waux_c[k], s1_raux_c[k], s1_linmem_c[k], s1_amo_c[k],
                                          s1_aux_c[k], s1_f0_c[k], s1_f1_c[k]);
            plain_mem_v = is_plain_mem(s1_valid_c[k], s1_cls_c[k], s1_dom_c[k], s1_ext_c[k],
                                       s1_waux_c[k], s1_raux_c[k], s1_linmem_c[k], s1_amo_c[k],
                                       s1_uimm_c[k]);
            k_rd6_v     = map_reg6_phys(s1_rd_c[k], ext_disjoint_c);
            k_rs1_6_v   = map_reg6_phys(s1_rs1_c[k], ext_disjoint_c);
            k_rs2_6_v   = map_reg6_phys(s1_rs2_c[k], ext_disjoint_c);

            sp_is_addi_c[k]      = pure_alu_v && (s1_op_c[k] == ALU_ADD) && s1_uimm_c[k] &&
                                   (sp6_v != 6'd0) &&
                                   (k_rd6_v == sp6_v) && (k_rs1_6_v == sp6_v) &&
                                   fits_s32_hi33(s1_imm_c[k][63:31]);

            sp_is_mem_c[k]       = plain_mem_v && (sp6_v != 6'd0) &&
                                   (k_rs1_6_v == sp6_v) &&
                                   ((s1_cls_c[k] == UOP_LOAD) ? (k_rd6_v != sp6_v)
                                                              : (k_rs2_6_v != sp6_v)) &&
                                   fits_s32_hi33(s1_imm_c[k][63:31]);

            sp_is_nonsp_alu_c[k] = pure_alu_v && (sp6_v != 6'd0) &&
                                   (k_rd6_v != sp6_v) &&
                                   !lane_reads_reg(s1_valid_c[k], s1_cls_c[k], s1_dom_c[k],
                                                   s1_rs1_c[k], s1_rs2_c[k], s1_rs3_c[k],
                                                   s1_op_c[k], s1_uimm_c[k], s1_ext_c[k],
                                                   s1_amo_c[k], s1_linmem_c[k],
                                                   s1_aux_c[k], s1_f0_c[k], s1_f1_c[k],
                                                   sp_reg_id_i, ext_disjoint_c);
        end
    end

    // Stage 2 unpacked dense outputs (packed cleanly via constant genvar slices -> 0 $mul!)
    logic [EMIT_W-1:0]    s2_valid_c;
    logic [2:0]           s2_cls_c    [0:EMIT_W-1];
    logic [1:0]           s2_dom_c    [0:EMIT_W-1];
    logic [5:0]           s2_rd_c     [0:EMIT_W-1];
    logic [5:0]           s2_rs1_c    [0:EMIT_W-1];
    logic [5:0]           s2_rs2_c    [0:EMIT_W-1];
    logic [5:0]           s2_rs3_c    [0:EMIT_W-1];
    logic [5:0]           s2_op_c     [0:EMIT_W-1];
    logic [2:0]           s2_msz_c    [0:EMIT_W-1];
    logic [2:0]           s2_aux_c    [0:EMIT_W-1];
    logic [EMIT_W-1:0]    s2_uimm_c;
    logic [EMIT_W-1:0]    s2_amo_c;
    logic [EMIT_W-1:0]    s2_aq_c;
    logic [EMIT_W-1:0]    s2_rl_c;
    logic [EMIT_W-1:0]    s2_linmem_c;
    logic [EMIT_W-1:0]    s2_f0_c;
    logic [EMIT_W-1:0]    s2_f1_c;
    logic [EMIT_W-1:0]    s2_ztso_c;
    logic [EMIT_W-1:0]    s2_waux_c;
    logic [EMIT_W-1:0]    s2_raux_c;
    logic [EMIT_W-1:0]    s2_ext_c;
    logic [EMIT_W-1:0]    s2_sa_c;
    logic [EMIT_W-1:0]    s2_mprev_c;
    logic [EMIT_W-1:0]    s2_mnext_c;
    logic [EMIT_W-1:0]    s2_noirq_c;
    logic [5:0]           s2_pcoff_c  [0:EMIT_W-1];
    logic [63:0]          s2_imm_c    [0:EMIT_W-1];
    logic [2:0]           l3_cnt_c;

    always_comb begin : comb_stage2_sp_delta
        logic [EMIT_W-1:0] v_v, uimm_v, amo_v, aq_v, rl_v, lm_v, f0_v, f1_v;
        logic [EMIT_W-1:0] ztso_v, waux_v, raux_v, ext_v, sa_v, mprev_v, mnext_v, noirq_v;
        logic [EMIT_W-1:0] del_v;
        logic [2:0]        cls_v   [0:EMIT_W-1];
        logic [1:0]        dom_v   [0:EMIT_W-1];
        logic [5:0]        rd_v    [0:EMIT_W-1];
        logic [5:0]        rs1_v   [0:EMIT_W-1];
        logic [5:0]        rs2_v   [0:EMIT_W-1];
        logic [5:0]        rs3_v   [0:EMIT_W-1];
        logic [5:0]        op_v    [0:EMIT_W-1];
        logic [2:0]        msz_v   [0:EMIT_W-1];
        logic [2:0]        aux_v   [0:EMIT_W-1];
        logic [5:0]        pcoff_v [0:EMIT_W-1];
        logic [63:0]       imm_v   [0:EMIT_W-1];

        logic [5:0]        cand_ok_v;
        logic [1:0]        cand_s [0:5];
        logic [1:0]        cand_e [0:5];
        logic              sp_en_v;
        logic [2:0]        sp_fold_c_v;
        logic              ok_v;
        logic [34:0]       run_d_v, ret_d_v, cur_d_v;
        logic [1:0]        cs_v, ce_v;
        logic [1:0]        sel_mask_v;
        logic [1:0]        rA_s, rA_e, rB_s, rB_e;
        logic [1:0]        rs_v, re_v;
        logic [2:0]        n_addi_v;
        logic [31:0]       adj32_v;
        logic              found_nxt_v, found_prv_v;
        logic [2:0]        dst_v;

        // Default initialize ALL locals before any conditionals (0 latches!)
        v_v         = s1_valid_c;
        uimm_v      = s1_uimm_c;
        amo_v       = s1_amo_c;
        aq_v        = s1_aq_c;
        rl_v        = s1_rl_c;
        lm_v        = s1_linmem_c;
        f0_v        = s1_f0_c;
        f1_v        = s1_f1_c;
        ztso_v      = s1_ztso_c;
        waux_v      = s1_waux_c;
        raux_v      = s1_raux_c;
        ext_v       = s1_ext_c;
        sa_v        = s1_sa_c;
        mprev_v     = s1_mprev_c;
        mnext_v     = s1_mnext_c;
        noirq_v     = s1_noirq_c;
        del_v       = '0;
        sp_fold_c_v = 3'd0;
        ok_v        = 1'b0;
        run_d_v     = 35'd0;
        ret_d_v     = 35'd0;
        cur_d_v     = 35'd0;
        cs_v        = 2'd0;
        ce_v        = 2'd0;
        sel_mask_v  = 2'b00;
        rA_s        = 2'd0;
        rA_e        = 2'd0;
        rB_s        = 2'd0;
        rB_e        = 2'd0;
        rs_v        = 2'd0;
        re_v        = 2'd0;
        n_addi_v    = 3'd0;
        adj32_v     = 32'd0;
        found_nxt_v = 1'b0;
        found_prv_v = 1'b0;
        dst_v       = 3'd0;

        for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
            cls_v[k]   = s1_cls_c[k];
            dom_v[k]   = s1_dom_c[k];
            rd_v[k]    = s1_rd_c[k];
            rs1_v[k]   = s1_rs1_c[k];
            rs2_v[k]   = s1_rs2_c[k];
            rs3_v[k]   = s1_rs3_c[k];
            op_v[k]    = s1_op_c[k];
            msz_v[k]   = s1_msz_c[k];
            aux_v[k]   = s1_aux_c[k];
            pcoff_v[k] = s1_pcoff_c[k];
            imm_v[k]   = s1_imm_c[k];
        end

        cand_s[0] = 2'd0; cand_e[0] = 2'd3; // (0,3)
        cand_s[1] = 2'd0; cand_e[1] = 2'd2; // (0,2)
        cand_s[2] = 2'd1; cand_e[2] = 2'd3; // (1,3)
        cand_s[3] = 2'd0; cand_e[3] = 2'd1; // (0,1)
        cand_s[4] = 2'd1; cand_e[4] = 2'd2; // (1,2)
        cand_s[5] = 2'd2; cand_e[5] = 2'd3; // (2,3)

        sp_en_v   = sp_fold_en_i && (map_reg6_phys(sp_reg_id_i, ext_disjoint_c) != 6'd0);
        cand_ok_v = 6'd0;

        for (int unsigned ci = 0; ci < 6; ci = ci + 1) begin
            cs_v    = cand_s[ci];
            ce_v    = cand_e[ci];
            ok_v    = sp_en_v && sp_is_addi_c[cs_v] && sp_is_addi_c[ce_v];
            run_d_v = 35'd0;
            ret_d_v = 35'd0;
            cur_d_v = 35'd0;

            for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
                if (ok_v && (k >= int'(cs_v)) && (k <= int'(ce_v))) begin
                    if (sp_is_addi_c[k]) begin
                        run_d_v = run_d_v + {{3{s1_imm_c[k][31]}}, s1_imm_c[k][31:0]};
                        cur_d_v = cur_d_v + {{3{s1_imm_c[k][31]}}, s1_imm_c[k][31:0]};
                        if (!s1_mnext_c[k]) begin
                            ret_d_v = ret_d_v + cur_d_v;
                            cur_d_v = 35'd0;
                        end else if (k == int'(ce_v)) begin
                            if (!MUT_SKIP_PREC_EXC && (ret_d_v != 35'd0)) begin
                                ok_v = 1'b0;
                            end
                        end
                    end else if (sp_is_mem_c[k]) begin
                        if (!MUT_SKIP_OVF_CHK && !add35_fits_s32({{3{s1_imm_c[k][31]}}, s1_imm_c[k][31:0]}, run_d_v)) begin
                            ok_v = 1'b0;
                        end
                        if (!MUT_SKIP_PREC_EXC && (ret_d_v != 35'd0)) begin
                            ok_v = 1'b0;
                        end
                        // P0-2: Never defer a non-zero SP delta across a macro-ending UOP_STORE,
                        // which retires glast=1 and may trigger R2-P0-1 SMC replay of the next PC!
                        if (!MUT_SKIP_PREC_EXC && (s1_cls_c[k] == UOP_STORE) && !s1_mnext_c[k] && (cur_d_v != 35'd0)) begin
                            ok_v = 1'b0;
                        end
                        if (!s1_mnext_c[k]) begin
                            ret_d_v = ret_d_v + cur_d_v;
                            cur_d_v = 35'd0;
                        end
                    end else if (sp_is_nonsp_alu_c[k]) begin
                        if (!s1_mnext_c[k]) begin
                            ret_d_v = ret_d_v + cur_d_v;
                            cur_d_v = 35'd0;
                        end
                    end else begin
                        ok_v = 1'b0;
                    end
                end
            end

            if (ok_v && !MUT_SKIP_OVF_CHK && (run_d_v[34:31] != {4{run_d_v[31]}})) begin
                ok_v = 1'b0;
            end
            cand_ok_v[ci] = ok_v;
        end

        // Select maximal non-overlapping foldable run(s)
        if (cand_ok_v[0]) begin
            sel_mask_v = 2'b01; rA_s = 2'd0; rA_e = 2'd3;
        end else if (cand_ok_v[1]) begin
            sel_mask_v = 2'b01; rA_s = 2'd0; rA_e = 2'd2;
        end else if (cand_ok_v[2]) begin
            sel_mask_v = 2'b01; rA_s = 2'd1; rA_e = 2'd3;
        end else if (cand_ok_v[3] || cand_ok_v[5]) begin
            if (cand_ok_v[3]) begin
                sel_mask_v[0] = 1'b1; rA_s = 2'd0; rA_e = 2'd1;
            end
            if (cand_ok_v[5]) begin
                sel_mask_v[1] = 1'b1; rB_s = 2'd2; rB_e = 2'd3;
            end
        end else if (cand_ok_v[4]) begin
            sel_mask_v = 2'b01; rA_s = 2'd1; rA_e = 2'd2;
        end

        // Apply selected run(s)
        for (int unsigned ri = 0; ri < 2; ri = ri + 1) begin
            if (sel_mask_v[ri]) begin
                rs_v     = (ri == 0) ? rA_s : rB_s;
                re_v     = (ri == 0) ? rA_e : rB_e;
                run_d_v  = 35'd0;
                n_addi_v = 3'd0;

                for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
                    if ((k >= int'(rs_v)) && (k <= int'(re_v))) begin
                        if (sp_is_addi_c[k]) begin
                            run_d_v  = run_d_v + {{3{imm_v[k][31]}}, imm_v[k][31:0]};
                            n_addi_v = n_addi_v + 3'd1;
                            if (k < int'(re_v)) begin
                                del_v[k] = 1'b1;
                            end
                        end else if (sp_is_mem_c[k]) begin
                            adj32_v    = imm_v[k][31:0] + run_d_v[31:0];
                            imm_v[k]   = {{32{adj32_v[31]}}, adj32_v};
                            if (k > int'(rs_v)) begin
                                noirq_v[k] = 1'b1;
                            end
                        end else begin
                            if (k > int'(rs_v)) begin
                                noirq_v[k] = 1'b1;
                            end
                        end
                    end
                end

                if (run_d_v == 35'd0) begin
                    del_v[re_v] = 1'b1;
                    sp_fold_c_v = sp_fold_c_v + n_addi_v;
                end else begin
                    imm_v[re_v]   = {{32{run_d_v[31]}}, run_d_v[31:0]};
                    noirq_v[re_v] = 1'b1;
                    sp_fold_c_v   = sp_fold_c_v + (n_addi_v - 3'd1);
                end
            end
        end

        // Universal Macro-Boundary Repair after Stage 2 deletions (100% I05 compliant!)
        for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
            if (del_v[k]) begin
                if (!mprev_v[k] && mnext_v[k]) begin
                    found_nxt_v = 1'b0;
                    for (int unsigned n = 0; n < EMIT_W; n = n + 1) begin
                        if ((n > k) && v_v[n] && !del_v[n] && !found_nxt_v) begin
                            mprev_v[n]  = 1'b0;
                            found_nxt_v = 1'b1;
                        end
                    end
                end else if (mprev_v[k] && !mnext_v[k]) begin
                    found_prv_v = 1'b0;
                    for (int p = int'(EMIT_W) - 1; p >= 0; p = p - 1) begin
                        if ((p < int'(k)) && v_v[p] && !del_v[p] && !found_prv_v) begin
                            mnext_v[p]  = 1'b0;
                            found_prv_v = 1'b1;
                        end
                    end
                end
            end
        end

        // Stage 3: Final Dense Output Compaction into unpacked s2_* arrays (0 $mul!)
        s2_valid_c  = '0;
        s2_uimm_c   = '0;
        s2_amo_c    = '0;
        s2_aq_c     = '0;
        s2_rl_c     = '0;
        s2_linmem_c = '0;
        s2_f0_c     = '0;
        s2_f1_c     = '0;
        s2_ztso_c   = '0;
        s2_waux_c   = '0;
        s2_raux_c   = '0;
        s2_ext_c    = '0;
        s2_sa_c     = '0;
        s2_mprev_c  = '0;
        s2_mnext_c  = '0;
        s2_noirq_c  = '0;
        for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
            s2_cls_c[k]   = 3'd0;
            s2_dom_c[k]   = 2'd0;
            s2_rd_c[k]    = 6'd0;
            s2_rs1_c[k]   = 6'd0;
            s2_rs2_c[k]   = 6'd0;
            s2_rs3_c[k]   = 6'd0;
            s2_op_c[k]    = 6'd0;
            s2_msz_c[k]   = 3'd0;
            s2_aux_c[k]   = 3'd0;
            s2_pcoff_c[k] = 6'd0;
            s2_imm_c[k]   = 64'd0;
        end

        dst_v = 3'd0;
        for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
            if (v_v[k] && !del_v[k]) begin
                s2_valid_c[dst_v[1:0]]  = 1'b1;
                s2_cls_c[dst_v[1:0]]    = cls_v[k];
                s2_dom_c[dst_v[1:0]]    = dom_v[k];
                s2_rd_c[dst_v[1:0]]     = rd_v[k];
                s2_rs1_c[dst_v[1:0]]    = rs1_v[k];
                s2_rs2_c[dst_v[1:0]]    = rs2_v[k];
                s2_rs3_c[dst_v[1:0]]    = rs3_v[k];
                s2_op_c[dst_v[1:0]]     = op_v[k];
                s2_msz_c[dst_v[1:0]]    = msz_v[k];
                s2_aux_c[dst_v[1:0]]    = aux_v[k];
                s2_uimm_c[dst_v[1:0]]   = uimm_v[k];
                s2_amo_c[dst_v[1:0]]    = amo_v[k];
                s2_aq_c[dst_v[1:0]]     = aq_v[k];
                s2_rl_c[dst_v[1:0]]     = rl_v[k];
                s2_linmem_c[dst_v[1:0]] = lm_v[k];
                s2_f0_c[dst_v[1:0]]     = f0_v[k];
                s2_f1_c[dst_v[1:0]]     = f1_v[k];
                s2_ztso_c[dst_v[1:0]]   = ztso_v[k];
                s2_waux_c[dst_v[1:0]]   = waux_v[k];
                s2_raux_c[dst_v[1:0]]   = raux_v[k];
                s2_ext_c[dst_v[1:0]]    = ext_v[k];
                s2_sa_c[dst_v[1:0]]     = sa_v[k];
                s2_mprev_c[dst_v[1:0]]  = mprev_v[k];
                s2_mnext_c[dst_v[1:0]]  = mnext_v[k];
                s2_noirq_c[dst_v[1:0]]  = noirq_v[k];
                s2_pcoff_c[dst_v[1:0]]  = pcoff_v[k];
                s2_imm_c[dst_v[1:0]]    = imm_v[k];
                dst_v                   = dst_v + 3'd1;
            end
        end

        l3_cnt_c = sp_fold_c_v;
    end

    // Constant-index output packing (zero variable part-select multipliers!)
    assign out_uop_valid_o      = s2_valid_c;
    assign out_uop_use_imm_o    = s2_uimm_c;
    assign out_uop_is_amo_o     = s2_amo_c;
    assign out_uop_amo_aq_o     = s2_aq_c;
    assign out_uop_amo_rl_o     = s2_rl_c;
    assign out_uop_is_linmem_o  = s2_linmem_c;
    assign out_uop_flag0_o      = s2_f0_c;
    assign out_uop_flag1_o      = s2_f1_c;
    assign out_uop_ztso_o       = s2_ztso_c;
    assign out_uop_wr_aux6_o    = s2_waux_c;
    assign out_uop_rd_aux6_o    = s2_raux_c;
    assign out_uop_ext_alu_o    = s2_ext_c;
    assign out_uop_store_auth_o = s2_sa_c;
    assign out_uop_mcont_prev_o = s2_mprev_c;
    assign out_uop_mcont_next_o = s2_mnext_c;
    assign out_uop_no_irq_o     = s2_noirq_c;

    for (genvar go = 0; go < EMIT_W; go = go + 1) begin : g_pack_out
        assign out_uop_cls_o[go*3 +: 3]   = s2_cls_c[go];
        assign out_uop_dom_o[go*2 +: 2]   = s2_dom_c[go];
        assign out_uop_rd_o[go*6 +: 6]    = s2_rd_c[go];
        assign out_uop_rs1_o[go*6 +: 6]   = s2_rs1_c[go];
        assign out_uop_rs2_o[go*6 +: 6]   = s2_rs2_c[go];
        assign out_uop_rs3_o[go*6 +: 6]   = s2_rs3_c[go];
        assign out_uop_op_o[go*6 +: 6]    = s2_op_c[go];
        assign out_uop_msz_o[go*3 +: 3]   = s2_msz_c[go];
        assign out_uop_aux_o[go*3 +: 3]   = s2_aux_c[go];
        assign out_uop_pcoff_o[go*6 +: 6] = s2_pcoff_c[go];
        assign out_uop_imm_o[go*64 +: 64] = s2_imm_c[go];
    end

    assign opt_mov_elided_o      = l2a_cnt_c;
    assign opt_addi_mem_folded_o = l2b_cnt_c;
    assign opt_shxadd_folded_o   = l2c_cnt_c;
    assign opt_sp_folded_o       = l3_cnt_c;

    // -------------------------------------------------------------------------
    // Running 32-bit Telemetry Counters (Clocked strictly on rf_valid_i)
    // -------------------------------------------------------------------------
    logic [31:0] mov_ctr_q;
    logic [31:0] addim_ctr_q;
    logic [31:0] shx_ctr_q;
    logic [31:0] sp_ctr_q;

    always_ff @(posedge clk_i) begin : ff_peephole_telemetry
        if (!rst_n_i) begin
            mov_ctr_q   <= 32'd0;
            addim_ctr_q <= 32'd0;
            shx_ctr_q   <= 32'd0;
            sp_ctr_q    <= 32'd0;
        end else if (rf_valid_i) begin
            mov_ctr_q   <= mov_ctr_q   + {29'd0, l2a_cnt_c};
            addim_ctr_q <= addim_ctr_q + {29'd0, l2b_cnt_c};
            shx_ctr_q   <= shx_ctr_q   + {29'd0, l2c_cnt_c};
            sp_ctr_q    <= sp_ctr_q    + {29'd0, l3_cnt_c};
        end
    end

    assign o_mov_elided_o      = mov_ctr_q;
    assign o_addi_mem_folded_o = addim_ctr_q;
    assign o_shxadd_folded_o   = shx_ctr_q;
    assign o_sp_folded_o       = sp_ctr_q;
`ifdef FORMAL
    assign f_s1_del_o          = s1_del_c;
`endif

endmodule

`default_nettype wire
