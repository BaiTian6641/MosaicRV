// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_core_decode_group -- Pure-Combinational Multi-Extension Decode Group (0 FFs)
//
// Pure structural modularization (zero behavioral, cycle, or timing changes).
// ============================================================================

`default_nettype none

`include "mosaic_core_internal_pkg.sv"
`ifndef VERILATOR
`ifndef MOSAIC_ICG_SV_
`include "mosaic_icg.sv"
`endif
`ifndef MOSAIC_WCB_SV_
`include "mosaic_wcb.sv"
`default_nettype none
`endif
`endif

module mosaic_core_decode_group
  import mosaic_core_internal_pkg::*;
#(
    parameter bit                    VEC_ENABLE = 1'b0,
    parameter bit                    ENABLE_W22_CSRS = 1'b0,
    parameter bit                    CORE_FUSION_2TO1 = 1'b0,
    parameter int unsigned           FE_PREFUS_W = 1,
    parameter bit                    CORE_UVRF_EN = 1'b0
) (
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                              chimera_inj_en_i,
    input  logic [1:0]                        csr_priv,
    input  logic [63:0]                       csr_scfg_chimera,
    input  logic [63:0]                       csr_uchimera_handler,
    input  logic                              csr_v,
    input  logic                              cvm_active_c,
    input  logic [31:0]                       cvm_active_omni_cfg_w,
    input  logic                              cvm_drain_for_hold_c,
    input  logic                              cvm_inj_has_uexit_w,
    input  logic                              dbuf_hold,
    input  logic [CORE_DBUF_CNT_W-1:0]        dbuf_occupancy,
    input  logic                              dbuf_purge,
    input  logic                              dbuf_room,
    input  logic [CORE_GRP_CNT_W-1:0]         eff_chimera_inj_count_c,
    input  logic                              eff_chimera_inj_en_c,
    input  logic                              eff_chimera_inj_valid_c,
    input  logic                              ext_admit_hold_i,
    input  logic                              fe_fast_fetch_en_i,
    input  logic [31:0]                       fe_pkt_bits_c [0:FE_PREFUS_W-1],
    input  logic [FE_PREFUS_W-1:0]            fe_pkt_fault_c,
    input  logic [FE_PREFUS_W-1:0]            fe_pkt_illegal_c,
    input  logic [2:0]                        fe_pkt_len_c [0:FE_PREFUS_W-1],
    input  logic [CORE_XLEN-1:0]              fe_pkt_pc_c [0:FE_PREFUS_W-1],
    input  logic [FE_PREFUS_W-1:0]            fe_pkt_pmp_c,
    input  logic                              fe_pkt_push_fire_c,
    input  logic [4:0]                        fe_pkt_xcause_c [0:FE_PREFUS_W-1],
    input  logic [31:0]                       fetch_deliv_bits,
    input  logic [CORE_XLEN-1:0]              fetch_next_pc,
    input  logic                              fetch_out_fault,
    input  logic                              fetch_out_illegal,
    input  logic [2:0]                        fetch_out_len,
    input  logic [CORE_XLEN-1:0]              fetch_out_pc,
    input  logic                              fetch_out_valid,
    input  logic                              fetch_pmp_deny_c,
    input  logic                              fetch_rsp_live,
    input  logic                              fetch_xl_offer_c,
    input  logic [CORE_GRP_CNT_W-1:0]         fus_iq_push_count,
    input  logic [CORE_GRP_CNT_W-1:0]         grp_cnt_q,
    input  logic [4:0]                        grp_in_xcause,
    input  logic [31:0]                       grp_lane_bits_q [0:CORE_DECODE_W-1],
    input  logic [CORE_DECODE_W-1:0]          grp_lane_fault_q,
    input  logic [CORE_DECODE_W-1:0]          grp_lane_illegal_q,
    input  logic [2:0]                        grp_lane_len_q [0:CORE_DECODE_W-1],
    input  logic [CORE_XLEN-1:0]              grp_lane_pc_q [0:CORE_DECODE_W-1],
    input  logic [CORE_DECODE_W-1:0]          grp_lane_pmp_q,
    input  logic [4:0]                        grp_lane_xcause_q [0:CORE_DECODE_W-1],
    input  logic [CORE_GRP_CNT_W-1:0]         v31_smt_coissue_cnt_c,
    input  logic                              v31_smt_coissue_valid_c,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic                              chimera_inj_ready_o,
    output logic                              cvm_ext_rat_en_c,
    output logic                              cvm_fus_en_c,
    output logic                              cvm_overlay_fp_vec_c,
    output logic                              fetch_out_ready,
    output logic                              grp_can_accept,
    output mosaic_pkg::decode_ctl_t           grp_ctl [0:FE_PREFUS_W-1],
    output logic [31:0]                       grp_in_bits,
    output logic                              grp_in_fault,
    output logic                              grp_in_illegal,
    output logic [2:0]                        grp_in_len,
    output logic [CORE_XLEN-1:0]              grp_in_pc,
    output logic                              grp_in_pmp,
    output logic [31:0]                       grp_lane_bits [0:FE_PREFUS_W-1],
    output logic [FE_PREFUS_W-1:0]            grp_lane_fault,
    output logic [FE_PREFUS_W-1:0]            grp_lane_illegal,
    output logic [2:0]                        grp_lane_len [0:FE_PREFUS_W-1],
    output logic [CORE_XLEN-1:0]              grp_lane_pc [0:FE_PREFUS_W-1],
    output logic [FE_PREFUS_W-1:0]            grp_lane_pmp,
    output logic [CORE_GRP_CNT_W-1:0]         grp_prov_cnt,
    output logic                              grp_push_fire,
    output logic                              grp_take,
    output logic [CORE_GRP_CNT_W-1:0]         iq_push_count,
    output logic                              iq_push_valid,
    output logic                              uexit_hw_en_c
);
  /* verilator lint_off UNUSEDPARAM */
  /* verilator lint_off PINCONNECTEMPTY */

  // Private internal signals moved from mosaic_core
  /* verilator lint_off UNUSEDSIGNAL */
  logic                              grp_close;
  logic                              grp_in_valid;
  logic [4:0]                        grp_lane_xcause [0:FE_PREFUS_W-1];
  logic                              grp_push;
  /* verilator lint_on UNUSEDSIGNAL */

  // ==========================================================================
  // 2. Decode buffer (2 entries, program order, lane 0 oldest)
  // ==========================================================================

  // I-041: the instruction's length is part of what the front end delivered, so
  // it is what tells the decoder which of the two encodings it is looking at,
  // and it is carried with the control word through the buffer so the retire
  // event can report it. `stopped`/`faulted` deliveries are pushed too, as a
  // fully illegal control word, so the machine stops at the instruction that
  // could not be decoded instead of dropping it and continuing.
  //
  // ---------------------------------------------------------- the group (S-1)
  // The incoming delivery. A PMP deny, or a fetch whose translation faulted,
  // stands in for a delivery the front end was refused: it carries no response,
  // so its PC is the one the request was about to be issued for and its bits are
  // the stale fetch word, exactly as the single-lane front end treated it.
  // Priority is the one the single-lane push had: the refusal wins, then
  // illegal/fault, then an instruction. `grp_in_pmp` is that refusal lane, and
  // `grp_in_xcause` is the cause it carries (1 for a PMP denial, the walker's
  // cause -- 1 or 12 -- for a translation fault).
  assign grp_in_pmp     = !fe_fast_fetch_en_i && (fetch_pmp_deny_c || fetch_xl_offer_c);
  assign grp_in_illegal = !fe_fast_fetch_en_i && !grp_in_pmp && fetch_out_illegal;
  assign grp_in_fault   = !fe_fast_fetch_en_i && !grp_in_pmp && fetch_out_fault;
  assign grp_in_valid   = !fe_fast_fetch_en_i && (grp_in_pmp || fetch_out_valid ||
                          fetch_out_illegal || fetch_out_fault);
  assign grp_in_pc      = grp_in_pmp ? fetch_next_pc : fetch_out_pc;
  assign grp_in_bits    = fetch_deliv_bits;
  assign grp_in_len     = fetch_out_len;

  // Note (Wave 1 B4): bottleneck control stop_admit must only pause speculative
  // preview/shadow admission, NEVER stall scalar decode/allocation.
  assign grp_can_accept  = !fe_fast_fetch_en_i &&
                           (grp_cnt_q < CORE_GRP_CNT_W'(CORE_DECODE_W)) &&
                           !dbuf_hold && !dbuf_purge && !ext_admit_hold_i;
  assign fetch_out_ready = fe_fast_fetch_en_i ? 1'b0 : grp_can_accept;
  assign grp_take        = !fe_fast_fetch_en_i && grp_in_valid && grp_can_accept;
  assign grp_prov_cnt = grp_cnt_q + (grp_take ? CORE_GRP_CNT_W'(1)
                                              : CORE_GRP_CNT_W'(0));
  assign grp_close     = (grp_prov_cnt == CORE_GRP_CNT_W'(CORE_DECODE_W)) ||
                         !grp_in_valid || !fetch_rsp_live ||
                         (dbuf_occupancy == {CORE_DBUF_CNT_W{1'b0}});
  assign grp_push      = !fe_fast_fetch_en_i && (grp_prov_cnt != CORE_GRP_CNT_W'(0)) &&
                         grp_close && !dbuf_hold && !dbuf_purge && !ext_admit_hold_i;
  assign grp_push_fire = grp_push && dbuf_room;
  assign chimera_inj_ready_o = chimera_inj_en_i && dbuf_room && !dbuf_hold &&
                               !dbuf_purge && !ext_admit_hold_i;
  assign cvm_overlay_fp_vec_c = CORE_UVRF_EN && cvm_active_c &&
                                (csr_scfg_chimera[12] || cvm_active_omni_cfg_w[23]);
  assign cvm_ext_rat_en_c     = (CORE_EXT_ARCH_REGS == 16) && cvm_active_c &&
                                (csr_scfg_chimera[13] || cvm_active_omni_cfg_w[24] || cvm_overlay_fp_vec_c);
  assign uexit_hw_en_c        = cvm_active_c && !csr_v &&
                                (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_U) &&
                                (csr_uchimera_handler != 64'd0);

  assign cvm_fus_en_c = CORE_FUSION_2TO1 && fe_fast_fetch_en_i &&
                        eff_chimera_inj_en_c && cvm_active_c &&
                        !chimera_inj_en_i &&
                        !cvm_ext_rat_en_c && !cvm_overlay_fp_vec_c && !cvm_inj_has_uexit_w;
  assign iq_push_valid = eff_chimera_inj_en_c
                       ? (eff_chimera_inj_valid_c && dbuf_room && !dbuf_hold &&
                          !dbuf_purge && (!ext_admit_hold_i || cvm_drain_for_hold_c))
                       : (fe_fast_fetch_en_i ? (fe_pkt_push_fire_c && !ext_admit_hold_i) : grp_push_fire);
  assign iq_push_count = eff_chimera_inj_en_c
                       ? (cvm_fus_en_c ? fus_iq_push_count : eff_chimera_inj_count_c)
                       : (fe_fast_fetch_en_i
                          ? (v31_smt_coissue_valid_c
                             ? (fus_iq_push_count + v31_smt_coissue_cnt_c)
                             : fus_iq_push_count)
                          : grp_prov_cnt);

  for (genvar gl = 0; gl < FE_PREFUS_W; gl++) begin : g_grp_lane
    if (gl < CORE_DECODE_W) begin : g_grp_lo
      assign grp_lane_pc[gl]      = fe_fast_fetch_en_i ? fe_pkt_pc_c[gl]      : ((gl < grp_cnt_q) ? grp_lane_pc_q[gl]      : grp_in_pc);
      assign grp_lane_bits[gl]    = fe_fast_fetch_en_i ? fe_pkt_bits_c[gl]    : ((gl < grp_cnt_q) ? grp_lane_bits_q[gl]    : grp_in_bits);
      assign grp_lane_len[gl]     = fe_fast_fetch_en_i ? fe_pkt_len_c[gl]     : ((gl < grp_cnt_q) ? grp_lane_len_q[gl]     : grp_in_len);
      assign grp_lane_illegal[gl] = fe_fast_fetch_en_i ? fe_pkt_illegal_c[gl] : ((gl < grp_cnt_q) ? grp_lane_illegal_q[gl] : grp_in_illegal);
      assign grp_lane_fault[gl]   = fe_fast_fetch_en_i ? fe_pkt_fault_c[gl]   : ((gl < grp_cnt_q) ? grp_lane_fault_q[gl]   : grp_in_fault);
      assign grp_lane_pmp[gl]     = fe_fast_fetch_en_i ? fe_pkt_pmp_c[gl]     : ((gl < grp_cnt_q) ? grp_lane_pmp_q[gl]     : grp_in_pmp);
      assign grp_lane_xcause[gl]  = fe_fast_fetch_en_i ? fe_pkt_xcause_c[gl]  : ((gl < grp_cnt_q) ? grp_lane_xcause_q[gl]  : grp_in_xcause);
    end else begin : g_grp_hi
      assign grp_lane_pc[gl]      = fe_pkt_pc_c[gl];
      assign grp_lane_bits[gl]    = fe_pkt_bits_c[gl];
      assign grp_lane_len[gl]     = fe_pkt_len_c[gl];
      assign grp_lane_illegal[gl] = fe_pkt_illegal_c[gl];
      assign grp_lane_fault[gl]   = fe_pkt_fault_c[gl];
      assign grp_lane_pmp[gl]     = fe_pkt_pmp_c[gl];
      assign grp_lane_xcause[gl]  = fe_pkt_xcause_c[gl];
    end
  end

  // ------------------------------------------------------- the decode lanes
  // The body below is the single-lane decode this integration always had,
  // evaluated once per lane. The names the body used at module scope are
  // declared lane-local here and bound to this lane's instruction, so the body
  // is unchanged and the width is the only thing that moved. `grp_ctl[gi]` is
  // this lane's control word.
  // The vector floating-point families, in mosaic_vec_fp's own numbering (its
  // NFAM table, I-055). They are a *different* numbering from the integer
  // ALU's, which is why `vec_kind_c` (not `vec_family_c` alone) selects the
  // unit that consumes a macro.
  // The I-051 descriptor classes those families map to. A widening FP
  // conversion has a 2*SEW destination, a narrowing one a 2*SEW source, and an
  // FP reduction writes vd[0] and may not overlap either source; the descriptor
  // already carries each of those rules, so the mapping reuses them rather than
  // duplicating them.
  // The full-family FP groups below map onto mosaic_vec_fp's families 10..14
  // (the same NFAM numbering as the families above; confirmed against
  // riscv-opcodes `rv_v`). The descriptor's class for the two scalar moves:
  // a move's destination is one register (or the f register named by the vd
  // field), never an LMUL-sized group.
  for (genvar gi = 0; gi < FE_PREFUS_W; gi++) begin : g_dec
    logic [31:0]             fetch_out_bits;
    logic                    fetch_insn16;
    mosaic_pkg::decode_ctl_t dec_ctl_comb;
    mosaic_pkg::decode_ctl_t dbuf_ctl_new;

    assign fetch_out_bits    = grp_lane_bits[gi];
    assign fetch_insn16      = (grp_lane_len[gi] == 3'd2);

  mosaic_decoder u_dec (
      .insn_raw (fetch_out_bits),
      .insn16   (fetch_insn16),
      .ctl      (dec_ctl_comb)
  );

  // A delivered instruction that fetch reported illegal or faulted does not
  // decode; it is carried as an invalid control word, which dispatch refuses
  // and counts, and the machine stops cleanly at it. Taking the trap is
  // I-019's business, not this package's.
  //
  // WFI is recognised here rather than in mosaic_decoder, and the reason is a
  // division of ownership rather than taste: CASE=decode.rv64im_reserved
  // enumerates every funct3-000 imm12 other than 000/001/302 as reserved, and
  // that enumeration belongs to the decoder's own case. Adding WFI to the
  // decoder would falsify that case's reference model, so the integration
  // recognises the one encoding it needs -- exact, from the raw word, with no
  // other field of WFI's to decode -- and leaves the decoder's illegal set as
  // its owner asserts it. `is_wfi` in the decode control is set here and
  // nowhere else; the decoder never produces it.
  localparam logic [31:0] WFI_WORD = 32'h1050_0073;
  // SRET (I-044) is recognised here for exactly the same reason WFI is: the
  // decoder's case owns the reserved-encoding enumeration and this profile would
  // otherwise have to tell it that 0x102 is legal. Funct12 0x102 with rd = rs1 =
  // 0 and funct3 000 is one word, so the recognition is a comparison against the
  // word rather than a second decode of fields that are all zero.
  localparam logic [31:0] SRET_WORD = 32'h1020_0073;

  // SFENCE.VMA (I-046) is recognised here for the same reason WFI and SRET are:
  // its funct7 (0001001) is outside the decoder's legal set, and the enumeration
  // of that set belongs to the decoder's case. The encoding is matched field by
  // field rather than as one word, because its two operands vary: rs1 is the
  // address, rs2 is the ASID, and either being x0 is the "all" form of that
  // dimension.
  logic        sfence_vma_c;
  logic        sfence_has_va_c;
  logic        sfence_has_asid_c;

  assign sfence_vma_c = (fetch_out_bits[31:25] == 7'b0001001) &&
                        (fetch_out_bits[14:12] == 3'b000) &&
                        (fetch_out_bits[11:7] == 5'd0) &&
                        (fetch_out_bits[6:0] == mosaic_pkg::OP_SYSTEM);
  assign sfence_has_va_c   = (fetch_out_bits[19:15] != 5'd0);
  assign sfence_has_asid_c = (fetch_out_bits[24:20] != 5'd0);

  // Svinval (I-092 M44) is recognised here for the same ownership reason
  // SFENCE.VMA is: the decoder's case owns the reserved-encoding enumeration,
  // and funct7 0001011/0001100 on OP-SYSTEM are outside RV64IM's set (only
  // funct12 000/001/302 with rd = rs1 = 0 are legal there).
  //
  // Encodings, from the ratified text: riscv-isa-manual, `src/priv/svinval.adoc`,
  // the wavedrom blocks for sinval.vma/sfence.w.inval/sfence.inval.ir, and
  // cross-checked against riscv/riscv-opcodes `extensions/rv_svinval`:
  //
  //   SINVAL.VMA       opcode 1110011 (SYSTEM), funct3 000, rd = 00000,
  //                    funct7 0001011, rs1 = the address, rs2 = the ASID. rs1/rs2
  //                    being x0 is the "all" form of that dimension, exactly as
  //                    for SFENCE.VMA.
  //   SFENCE.W.INVAL   SYSTEM, funct3 000, rd = 00000, funct7 0001100,
  //                    rs1 = 00000, rs2 = 00000.
  //   SFENCE.INVAL.IR  SYSTEM, funct3 000, rd = 00000, funct7 0001100,
  //                    rs1 = 00000, rs2 = 00001.
  //
  // Everything else on these funct7s -- funct7 0001100 with rs1 != x0 or with
  // rs2 >= 2, funct7 0001011 with rd != x0 -- is a reserved encoding and stays
  // illegal: the arms below are not entered, so the control word keeps the
  // decoder's fully-illegal constant. MOSAIC_CORE_MUTANT_SVINVAL_RESERVED_LEGAL
  // is the control that legalises one of them.
  logic        sinval_vma_c;
  logic        sfence_w_inval_c;
  logic        sfence_inval_ir_c;
  logic        chimera_call_native_c;
  logic        chimera_ret_c;

  assign chimera_call_native_c = CORE_W4_CHIMERA && !fetch_insn16 &&
                                 (fetch_out_bits[6:0]   == 7'b0001011) &&
                                 (fetch_out_bits[14:12] == 3'b000) &&
                                 (fetch_out_bits[11:7]  == 5'd0) &&
                                 (fetch_out_bits[24:20] == 5'd0) &&
                                 (fetch_out_bits[31:25] == 7'b0000000);
  assign chimera_ret_c         = CORE_W4_CHIMERA && !fetch_insn16 &&
                                 (fetch_out_bits[6:0]   == 7'b0001011) &&
                                 (fetch_out_bits[14:12] == 3'b000) &&
                                 (fetch_out_bits[11:7]  == 5'd0) &&
                                 (fetch_out_bits[24:20] == 5'd0) &&
                                 (fetch_out_bits[31:25] == 7'b0000001);

  assign sinval_vma_c = (fetch_out_bits[31:25] == 7'b0001011) &&
                        (fetch_out_bits[14:12] == 3'b000) &&
                        (fetch_out_bits[11:7] == 5'd0) &&
                        (fetch_out_bits[6:0] == mosaic_pkg::OP_SYSTEM);
`ifdef MOSAIC_CORE_MUTANT_SVINVAL_RESERVED_LEGAL
  // NEGATIVE CONTROL: the rs1/rs2 fields of the 0001100 group are not checked,
  // so a reserved encoding (rs2 >= 2) executes as one of the two ordering
  // instructions instead of raising an illegal instruction. The case's
  // reserved-encoding phase names it.
  assign sfence_w_inval_c = (fetch_out_bits[31:25] == 7'b0001100) &&
                            (fetch_out_bits[14:12] == 3'b000) &&
                            (fetch_out_bits[11:7] == 5'd0) &&
                            (fetch_out_bits[6:0] == mosaic_pkg::OP_SYSTEM) &&
                            (fetch_out_bits[24:20] != 5'd1);
  assign sfence_inval_ir_c = (fetch_out_bits[31:25] == 7'b0001100) &&
                             (fetch_out_bits[14:12] == 3'b000) &&
                             (fetch_out_bits[11:7] == 5'd0) &&
                             (fetch_out_bits[6:0] == mosaic_pkg::OP_SYSTEM);
`else
  assign sfence_w_inval_c = (fetch_out_bits[31:25] == 7'b0001100) &&
                            (fetch_out_bits[14:12] == 3'b000) &&
                            (fetch_out_bits[11:7] == 5'd0) &&
                            (fetch_out_bits[19:15] == 5'd0) &&
                            (fetch_out_bits[24:20] == 5'd0) &&
                            (fetch_out_bits[6:0] == mosaic_pkg::OP_SYSTEM);
  assign sfence_inval_ir_c = (fetch_out_bits[31:25] == 7'b0001100) &&
                             (fetch_out_bits[14:12] == 3'b000) &&
                             (fetch_out_bits[11:7] == 5'd0) &&
                             (fetch_out_bits[19:15] == 5'd0) &&
                             (fetch_out_bits[24:20] == 5'd1) &&
                             (fetch_out_bits[6:0] == mosaic_pkg::OP_SYSTEM);
`endif
  // H encodings are decoded structurally here; privilege is checked at the
  // architectural/memory boundary, never from speculative fetch state.
  logic hlv_c, hlvx_c, hsv_c, hfence_vvma_c, hfence_gvma_c;
  logic [1:0] h_width_c;
  assign h_width_c = fetch_out_bits[27:26];
  assign hlv_c = mosaic_csr_pkg::MOSAIC_CSR_HAS_H && !fetch_insn16 &&
      fetch_out_bits[6:0] == mosaic_pkg::OP_SYSTEM && fetch_out_bits[14:12] == 3'b100 &&
      fetch_out_bits[31:28] == 4'b0110 && !fetch_out_bits[25] &&
      (fetch_out_bits[24:20] == 0 || fetch_out_bits[24:20] == 1) &&
      !(h_width_c == 2'b11 && fetch_out_bits[20]);
  assign hlvx_c = mosaic_csr_pkg::MOSAIC_CSR_HAS_H && !fetch_insn16 &&
      fetch_out_bits[6:0] == mosaic_pkg::OP_SYSTEM && fetch_out_bits[14:12] == 3'b100 &&
      fetch_out_bits[31:28] == 4'b0110 && !fetch_out_bits[25] &&
      fetch_out_bits[24:20] == 3 && (h_width_c == 1 || h_width_c == 2);
  assign hsv_c = mosaic_csr_pkg::MOSAIC_CSR_HAS_H && !fetch_insn16 &&
      fetch_out_bits[6:0] == mosaic_pkg::OP_SYSTEM && fetch_out_bits[14:12] == 3'b100 &&
      fetch_out_bits[31:28] == 4'b0110 && fetch_out_bits[25] && fetch_out_bits[11:7] == 0;
  assign hfence_vvma_c = mosaic_csr_pkg::MOSAIC_CSR_HAS_H && !fetch_insn16 &&
      fetch_out_bits[6:0] == mosaic_pkg::OP_SYSTEM && fetch_out_bits[14:12] == 0 &&
      fetch_out_bits[11:7] == 0 && fetch_out_bits[31:25] == 7'b0010001;
  assign hfence_gvma_c = mosaic_csr_pkg::MOSAIC_CSR_HAS_H && !fetch_insn16 &&
      fetch_out_bits[6:0] == mosaic_pkg::OP_SYSTEM && fetch_out_bits[14:12] == 0 &&
      fetch_out_bits[11:7] == 0 && fetch_out_bits[31:25] == 7'b0110001;

  // A-extension decode (I-039), also done here rather than in mosaic_decoder and
  // for the same ownership reason as WFI: the decoder's case asserts every
  // opcode outside RV64IM is illegal, and opcode 0101111 is outside RV64IM. The
  // integration recognises the encoding it builds from the raw word.
  logic [4:0]          amo_f5_c;
  logic [2:0]          amo_f3_c;
  logic                amo_size_ok_c;
  logic                lrsc_size_ok_c;
  logic                amo_op_ok_c;
  mosaic_pkg::amo_op_e amo_op_c;
  // LR/SC (I-040) + Wave 13B-5 Zacas/Zabha/Zalasr share opcode 0101111 and are
  // recognised here so mosaic_decoder's RV64IM reserved set stays untouched.
  logic                lr_c;
  logic                sc_c;
  logic                cas_c;
  logic                cas_q_c;
  logic                cas_q_ok_c;
  logic                lasr_ld_c;
  logic                lasr_st_c;

  assign amo_f5_c       = fetch_out_bits[31:27];
  assign amo_f3_c       = fetch_out_bits[14:12];
  // Zabha + Zacas + Zalasr accept .b/.h/.w/.d (funct3 000..011); RV64 Zacas
  // amocas.q uses funct3=100 with even rd & even rs2 (odd traps illegal).
  // LR/SC remain restricted to .w/.d (funct3 010/011).
  assign amo_size_ok_c  = !amo_f3_c[2];
  assign lrsc_size_ok_c = (amo_f3_c == 3'b010) || (amo_f3_c == 3'b011);
  assign lr_c           = (amo_f5_c == 5'b00010);
  assign sc_c           = (amo_f5_c == 5'b00011);
  assign cas_c          = (amo_f5_c == 5'b00101);
  assign cas_q_c        = cas_c && (amo_f3_c == 3'b100);
  assign cas_q_ok_c     = cas_q_c && !fetch_out_bits[7] && !fetch_out_bits[20];
  // Ratified Zalasr: lb/lh/lw/ld.aq(.rl) requires funct5=00110, rs2=0, aq=1;
  // sb/sh/sw/sd.rl(.aq) requires funct5=00111, rd=0, rl=1.
  assign lasr_ld_c      = (amo_f5_c == 5'b00110) && (fetch_out_bits[24:20] == 5'd0) &&
                          fetch_out_bits[26] && amo_size_ok_c;
  assign lasr_st_c      = (amo_f5_c == 5'b00111) && (fetch_out_bits[11:7] == 5'd0) &&
                          fetch_out_bits[25] && amo_size_ok_c;

  // Zicbom/Zicboz (I-093), recognised here for exactly the ownership reason WFI,
  // SRET, SFENCE.VMA, AMO and LR/SC are: the encodings are outside RV64IM, so
  // CASE=decode.rv64im_reserved pins the *decoder's* illegal set to RV64IM, and
  // the integration recognises the encodings it implements from the raw word.
  //
  // Encodings, from the ratified text (riscv-isa-manual, src/unpriv/cmo.adoc,
  // the wavedrom blocks for cbo.clean/cbo.flush/cbo.inval/cbo.zero):
  //
  //   opcode 0001111 (MISC-MEM), funct3 010 (CBO), rd = 00000,
  //   imm[11:5] = 0000000, imm[4:0] (the rs2 field) = 00000 / 00001 / 00010 /
  //   00100 for cbo.inval / cbo.clean / cbo.flush / cbo.zero.
  //
  // Everything else on this opcode and funct3 -- a different rs2, a non-zero
  // imm[11:5], or a non-zero rd -- is a reserved encoding and stays illegal:
  // this arm is not entered, so the control word is the decoder's fully-illegal
  // constant rather than a half-decoded CBO. MOSAIC_CORE_MUTANT_CBO_RESERVED_LEGAL
  // is the control that legalises them.
  //
  // The operation is carried in `mem_size` (4..7) rather than in a new field so
  // that the whole path from here to the cache -- dispatch, ROB descriptor,
  // store queue, drain, endpoint -- already carries it: `size` is the one field
  // every one of those stages passes through, and it has four free codes.
  logic        cbo_c;
  logic [2:0]  cbo_size_c;
`ifdef MOSAIC_CORE_MUTANT_CBO_RESERVED_LEGAL
  // NEGATIVE CONTROL: any imm[4:0] is accepted, and a reserved code runs as
  // cbo.zero. CASE=core.cbo_program's reserved phases name it.
  assign cbo_c = (fetch_out_bits[6:0] == mosaic_pkg::OP_MISC_MEM) &&
                 (fetch_out_bits[14:12] == 3'b010) &&
                 (fetch_out_bits[11:7] == 5'd0) &&
                 (fetch_out_bits[31:25] == 7'd0);
`else
  assign cbo_c = (fetch_out_bits[6:0] == mosaic_pkg::OP_MISC_MEM) &&
                 (fetch_out_bits[14:12] == 3'b010) &&
                 (fetch_out_bits[11:7] == 5'd0) &&
                 (fetch_out_bits[31:25] == 7'd0) &&
                 ((fetch_out_bits[24:20] == 5'd0) ||
                  (fetch_out_bits[24:20] == 5'd1) ||
                  (fetch_out_bits[24:20] == 5'd2) ||
                  (fetch_out_bits[24:20] == 5'd4));
`endif
  always_comb begin
    case (fetch_out_bits[24:20])
      5'd0:    cbo_size_c = 3'd4;   // cbo.inval
      5'd1:    cbo_size_c = 3'd5;   // cbo.clean
      5'd2:    cbo_size_c = 3'd6;   // cbo.flush
      default: cbo_size_c = 3'd7;   // cbo.zero (imm[4:0] = 00100)
    endcase
  end

  always_comb begin
    amo_op_ok_c = 1'b1;
    amo_op_c    = mosaic_pkg::AMO_ADD;
    case (amo_f5_c)
      5'b00000: amo_op_c = mosaic_pkg::AMO_ADD;
      5'b00001: amo_op_c = mosaic_pkg::AMO_SWAP;
      5'b00100: amo_op_c = mosaic_pkg::AMO_XOR;
      5'b01100: amo_op_c = mosaic_pkg::AMO_AND;
      5'b01000: amo_op_c = mosaic_pkg::AMO_OR;
      5'b10000: amo_op_c = mosaic_pkg::AMO_MIN;
      5'b10100: amo_op_c = mosaic_pkg::AMO_MAX;
      5'b11000: amo_op_c = mosaic_pkg::AMO_MINU;
      5'b11100: amo_op_c = mosaic_pkg::AMO_MAXU;
      default:  amo_op_ok_c = 1'b0;
    endcase
  end

  // ---------------------------------------------------- F/D decode (I-050)
  // Recognised here rather than in mosaic_decoder for exactly the reason WFI,
  // SRET, SFENCE.VMA and AMO are: CASE=decode.rv64im_reserved enumerates every
  // opcode outside RV64IM as illegal, and that enumeration belongs to the
  // decoder's own case. The integration recognises the encodings it needs from
  // the raw word and leaves the decoder's illegal set untouched.
  //
  // OP-FP and the four R4 fused opcodes route to the shared floating-point
  // unit. OP-FP-LOAD/OP-FP-STORE are ordinary memory macros with FP register
  // operands. Reserved format, rounding and operand-field combinations remain
  // illegal.
  logic        fp_legal_c;
  logic [6:0]  fp_f7_c;
  logic [2:0]  fp_f3_c;
  logic [4:0]  fp_rs2_c;
  // The encoding fields are continuous assignments, not reads inside the block
  // below: an always_comb that reads a variable before it writes it is a
  // combinational loop, which Verilator reports as UNOPTFLAT.
  assign fp_f7_c  = fetch_out_bits[31:25];
  assign fp_f3_c  = fetch_out_bits[14:12];
  assign fp_rs2_c = fetch_out_bits[24:20];
  mosaic_pkg::fp_op_e fp_op_c;
  logic        fp_fmt_c;
  logic        fp_dst_is_fp_c;
  logic        fp_s1_is_fp_c;
  logic        fp_s2_is_fp_c;
  logic        fp_mod_c;
  logic        fp_uses_rs1_c;
  logic        fp_uses_rs2_c;
  logic        fp_uses_rs3_c;
  logic        fp_reg_write_c;
  logic [2:0]  fp_rm_c;
  logic        fp_iw_c;
  logic        fp_is_c;
  logic        fp_load_c;
  logic        fp_store_c;
  logic        fp_c_load_c;
  logic        fp_c_store_c;
  logic [4:0]  fp_c_rs1_c;
  logic [4:0]  fp_c_rs2_c;
  logic [4:0]  fp_c_rd_c;
  logic [63:0] fp_c_imm_c;
  logic [2:0]  fp_mem_size_c;
  // The rm field of an OP-FP form that *has* one. 101 and 110 are reserved and
  // must be refused (F §"Rounding Modes": the behaviour of an instruction that
  // depends on rounding mode when executed with a reserved rounding mode is
  // reserved, and this build chooses to trap rather than to pick one). 111 is
  // the dynamic mode and is resolved from fcsr.frm at execution.
  logic        fp_rm_bad_c;
  // FLI.S/FLI.D: the rs1 field is an immediate (the table index), not a
  // register, and the decoded immediate is what the FP unit needs.
  logic        fp_fli_c;
`ifdef MOSAIC_CORE_MUTANT_FP_RM_RESERVED_LEGAL
  // NEGATIVE CONTROL (I-093): the reserved rounding modes 101/110 are accepted,
  // so a form whose rm field names one executes (as RNE) instead of being
  // refused. CASE=core.zfhmin_program's "fcvt.s.h rm=101" phase and
  // CASE=core.zfa_program's "fround.s rm=101" phase name the check it breaks.
  assign fp_rm_bad_c = 1'b0;
`else
  assign fp_rm_bad_c = (fp_f3_c == 3'b101) || (fp_f3_c == 3'b110);
`endif

  always_comb begin
    fp_legal_c     = 1'b0;
    fp_op_c        = mosaic_pkg::FP_ADD;
    fp_fmt_c       = 1'b0;
    fp_dst_is_fp_c = 1'b0;
    fp_s1_is_fp_c  = 1'b0;
    fp_s2_is_fp_c  = 1'b0;
    fp_mod_c       = 1'b0;
    fp_uses_rs1_c  = 1'b0;
    fp_uses_rs2_c  = 1'b0;
    fp_uses_rs3_c  = 1'b0;
    fp_reg_write_c = 1'b0;
    fp_rm_c        = 3'b000;
    fp_iw_c        = 1'b0;
    fp_is_c        = 1'b0;
    fp_load_c      = 1'b0;
    fp_store_c     = 1'b0;
    fp_c_load_c    = 1'b0;
    fp_c_store_c   = 1'b0;
    fp_c_rs1_c     = 5'd0;
    fp_c_rs2_c     = 5'd0;
    fp_c_rd_c      = 5'd0;
    fp_c_imm_c     = 64'd0;
    fp_mem_size_c  = mosaic_pkg::SZ_WORD;
    fp_fli_c       = 1'b0;
    if (fetch_insn16 && mosaic_cfg_pkg::MOSAIC_MISA_RESET[3]) begin
      // RV64DC / Zcd compressed double-precision FP loads and stores:
      //   Q0 (00): c.fld (001), c.fsd (101)
      //   Q2 (10): c.fldsp (001), c.fsdsp (101)
      if ((fetch_out_bits[1:0] == 2'b00) && (fetch_out_bits[15:13] == 3'b001)) begin
        fp_load_c      = 1'b1;
        fp_c_load_c    = 1'b1;
        fp_mem_size_c  = mosaic_pkg::SZ_DBL;
        fp_legal_c     = 1'b1;
        fp_c_rs1_c     = {2'b01, fetch_out_bits[9:7]};
        fp_c_rd_c      = {2'b01, fetch_out_bits[4:2]};
        fp_c_imm_c     = {56'd0, fetch_out_bits[6:5], fetch_out_bits[12:10], 3'b000};
        fp_dst_is_fp_c = 1'b1;
        fp_uses_rs1_c  = 1'b1;
        fp_reg_write_c = 1'b1;
        fp_mod_c       = 1'b1;
      end else if ((fetch_out_bits[1:0] == 2'b00) && (fetch_out_bits[15:13] == 3'b101)) begin
        fp_store_c     = 1'b1;
        fp_c_store_c   = 1'b1;
        fp_mem_size_c  = mosaic_pkg::SZ_DBL;
        fp_legal_c     = 1'b1;
        fp_c_rs1_c     = {2'b01, fetch_out_bits[9:7]};
        fp_c_rs2_c     = {2'b01, fetch_out_bits[4:2]};
        fp_c_imm_c     = {56'd0, fetch_out_bits[6:5], fetch_out_bits[12:10], 3'b000};
        fp_s2_is_fp_c  = 1'b1;
        fp_uses_rs1_c  = 1'b1;
        fp_uses_rs2_c  = 1'b1;
      end else if ((fetch_out_bits[1:0] == 2'b10) && (fetch_out_bits[15:13] == 3'b001)) begin
        fp_load_c      = 1'b1;
        fp_c_load_c    = 1'b1;
        fp_mem_size_c  = mosaic_pkg::SZ_DBL;
        fp_legal_c     = 1'b1;
        fp_c_rs1_c     = 5'd2;  // x2 (sp)
        fp_c_rd_c      = fetch_out_bits[11:7];
        fp_c_imm_c     = {55'd0, fetch_out_bits[4:2], fetch_out_bits[12], fetch_out_bits[6:5], 3'b000};
        fp_dst_is_fp_c = 1'b1;
        fp_uses_rs1_c  = 1'b1;
        fp_reg_write_c = 1'b1;
        fp_mod_c       = 1'b1;
      end else if ((fetch_out_bits[1:0] == 2'b10) && (fetch_out_bits[15:13] == 3'b101)) begin
        fp_store_c     = 1'b1;
        fp_c_store_c   = 1'b1;
        fp_mem_size_c  = mosaic_pkg::SZ_DBL;
        fp_legal_c     = 1'b1;
        fp_c_rs1_c     = 5'd2;  // x2 (sp)
        fp_c_rs2_c     = fetch_out_bits[6:2];
        fp_c_imm_c     = {55'd0, fetch_out_bits[9:7], fetch_out_bits[12:10], 3'b000};
        fp_s2_is_fp_c  = 1'b1;
        fp_uses_rs1_c  = 1'b1;
        fp_uses_rs2_c  = 1'b1;
      end
    end else if (!fetch_insn16) begin
      fp_rm_c  = fp_f3_c;
      fp_iw_c  = fp_rs2_c[1];
      fp_is_c  = ~fp_rs2_c[0];
      case (fetch_out_bits[6:0])
        mosaic_pkg::OP_FMADD, mosaic_pkg::OP_FMSUB,
        mosaic_pkg::OP_FNMSUB, mosaic_pkg::OP_FNMADD: begin
          // R4 fmt is bits26:25; rs3 is31:27, never an OP-FP funct7.
          // Only S/D arithmetic is in this scalar ISA surface.
          fp_legal_c = (fetch_out_bits[26:25] < 2) && !fp_rm_bad_c;
          fp_fmt_c = fetch_out_bits[26:25] == 2'b00;
          case (fetch_out_bits[6:0])
            mosaic_pkg::OP_FMADD:  fp_op_c = mosaic_pkg::FP_MADD;
            mosaic_pkg::OP_FMSUB:  fp_op_c = mosaic_pkg::FP_MSUB;
            mosaic_pkg::OP_FNMSUB: fp_op_c = mosaic_pkg::FP_NMSUB;
            default:              fp_op_c = mosaic_pkg::FP_NMADD;
          endcase
          fp_s1_is_fp_c = 1'b1;
          fp_s2_is_fp_c = 1'b1;
          fp_dst_is_fp_c = 1'b1;
          fp_uses_rs1_c = 1'b1;
          fp_uses_rs2_c = 1'b1;
          fp_uses_rs3_c = 1'b1;
          fp_reg_write_c = 1'b1;
          fp_mod_c = 1'b1;
        end
        mosaic_pkg::OP_FP: begin
          // Arithmetic, min/max, compare, classify, move and convert all read
          // an FP register as rs1; the arithmetic and min/max forms also read
          // rs2. The destination namespace is per operation: an FP-to-integer
          // form (feq/flt/fle, fclass, fcvt.*.x, fmv.x.*) writes an integer
          // register and obeys the x0 discard rule; every other form writes an
          // f-register, where index 0 is the real register f0.
          fp_s1_is_fp_c  = 1'b1;
          fp_uses_rs1_c  = 1'b1;
          fp_dst_is_fp_c = 1'b1;
          fp_reg_write_c = 1'b1;
          fp_mod_c       = 1'b1;
          case (fp_f7_c)
            7'b0000000: begin fp_op_c = mosaic_pkg::FP_ADD;   fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b1; fp_legal_c = ~fp_rm_bad_c; end
            7'b0000001: begin fp_op_c = mosaic_pkg::FP_ADD;   fp_fmt_c = 1'b0; fp_uses_rs2_c = 1'b1; fp_legal_c = ~fp_rm_bad_c; end
            7'b0000100: begin fp_op_c = mosaic_pkg::FP_SUB;   fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b1; fp_legal_c = ~fp_rm_bad_c; end
            7'b0000101: begin fp_op_c = mosaic_pkg::FP_SUB;   fp_fmt_c = 1'b0; fp_uses_rs2_c = 1'b1; fp_legal_c = ~fp_rm_bad_c; end
            7'b0001000: begin fp_op_c = mosaic_pkg::FP_MUL;   fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b1; fp_legal_c = ~fp_rm_bad_c; end
            7'b0001001: begin fp_op_c = mosaic_pkg::FP_MUL;   fp_fmt_c = 1'b0; fp_uses_rs2_c = 1'b1; fp_legal_c = ~fp_rm_bad_c; end
            7'b0001100: begin fp_op_c = mosaic_pkg::FP_DIV;   fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b1; fp_legal_c = ~fp_rm_bad_c; end
            7'b0001101: begin fp_op_c = mosaic_pkg::FP_DIV;   fp_fmt_c = 1'b0; fp_uses_rs2_c = 1'b1; fp_legal_c = ~fp_rm_bad_c; end
            7'b0101100: begin
              fp_op_c = mosaic_pkg::FP_SQRT; fp_fmt_c = 1'b1;
              fp_legal_c = !fp_rm_bad_c && fp_rs2_c == 0;
            end
            7'b0101101: begin
              fp_op_c = mosaic_pkg::FP_SQRT; fp_fmt_c = 1'b0;
              fp_legal_c = !fp_rm_bad_c && fp_rs2_c == 0;
            end
            7'b0010000: begin
              fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b1;
              case (fp_f3_c)
                3'b000: begin fp_op_c = mosaic_pkg::FP_SGNJ;  fp_legal_c = 1'b1; end
                3'b001: begin fp_op_c = mosaic_pkg::FP_SGNJN; fp_legal_c = 1'b1; end
                3'b010: begin fp_op_c = mosaic_pkg::FP_SGNJX; fp_legal_c = 1'b1; end
                default: ;
              endcase
            end
            7'b0010001: begin
              fp_fmt_c = 1'b0; fp_uses_rs2_c = 1'b1;
              case (fp_f3_c)
                3'b000: begin fp_op_c = mosaic_pkg::FP_SGNJ;  fp_legal_c = 1'b1; end
                3'b001: begin fp_op_c = mosaic_pkg::FP_SGNJN; fp_legal_c = 1'b1; end
                3'b010: begin fp_op_c = mosaic_pkg::FP_SGNJX; fp_legal_c = 1'b1; end
                default: ;
              endcase
            end
            7'b0010100: begin
              // fmin/fmax (funct3 000/001) and, from Zfa, fminm/fmaxm
              // (funct3 010/011 -- "encoded like FMIN/FMAX but with instruction
              // bit 13 set", and bit 13 is the middle bit of funct3).
              fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b1;
              case (fp_f3_c)
                3'b000: begin fp_op_c = mosaic_pkg::FP_MIN;  fp_legal_c = 1'b1; end
                3'b001: begin fp_op_c = mosaic_pkg::FP_MAX;  fp_legal_c = 1'b1; end
                3'b010: begin fp_op_c = mosaic_pkg::FP_MINM; fp_legal_c = 1'b1; end
                3'b011: begin fp_op_c = mosaic_pkg::FP_MAXM; fp_legal_c = 1'b1; end
                default: ;
              endcase
            end
            7'b0010101: begin
              fp_fmt_c = 1'b0; fp_uses_rs2_c = 1'b1;
              case (fp_f3_c)
                3'b000: begin fp_op_c = mosaic_pkg::FP_MIN;  fp_legal_c = 1'b1; end
                3'b001: begin fp_op_c = mosaic_pkg::FP_MAX;  fp_legal_c = 1'b1; end
                3'b010: begin fp_op_c = mosaic_pkg::FP_MINM; fp_legal_c = 1'b1; end
                3'b011: begin fp_op_c = mosaic_pkg::FP_MAXM; fp_legal_c = 1'b1; end
                default: ;
              endcase
            end
            7'b1010000: begin
              // feq/flt/fle (funct3 010/001/000) and, from Zfa, fleq/fltq
              // (funct3 100/101 -- "encoded like FLE/FLT but with instruction
              // bit 14 set").
              fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b1;
              fp_dst_is_fp_c = 1'b0;   // the comparison result is an integer
              case (fp_f3_c)
                3'b010: begin fp_op_c = mosaic_pkg::FP_CMP_EQ;  fp_legal_c = 1'b1; end
                3'b001: begin fp_op_c = mosaic_pkg::FP_CMP_LT;  fp_legal_c = 1'b1; end
                3'b000: begin fp_op_c = mosaic_pkg::FP_CMP_LE;  fp_legal_c = 1'b1; end
                3'b100: begin fp_op_c = mosaic_pkg::FP_CMP_LEQ; fp_legal_c = 1'b1; end
                3'b101: begin fp_op_c = mosaic_pkg::FP_CMP_LTQ; fp_legal_c = 1'b1; end
                default: ;
              endcase
            end
            7'b1010001: begin
              fp_fmt_c = 1'b0; fp_uses_rs2_c = 1'b1;
              fp_dst_is_fp_c = 1'b0;
              case (fp_f3_c)
                3'b010: begin fp_op_c = mosaic_pkg::FP_CMP_EQ;  fp_legal_c = 1'b1; end
                3'b001: begin fp_op_c = mosaic_pkg::FP_CMP_LT;  fp_legal_c = 1'b1; end
                3'b000: begin fp_op_c = mosaic_pkg::FP_CMP_LE;  fp_legal_c = 1'b1; end
                3'b100: begin fp_op_c = mosaic_pkg::FP_CMP_LEQ; fp_legal_c = 1'b1; end
                3'b101: begin fp_op_c = mosaic_pkg::FP_CMP_LTQ; fp_legal_c = 1'b1; end
                default: ;
              endcase
            end
            7'b1110000: begin
              // fmv.x.w: a pure read of FP state; it writes no FP state, so it
              // does not dirty FS. rs2 must be 0 (the whole funct7 is the
              // instruction's).
              fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b0;
              fp_dst_is_fp_c = 1'b0; fp_mod_c = 1'b0;
              if ((fp_f3_c == 3'b000) && (fp_rs2_c == 5'b00000)) begin
                fp_op_c = mosaic_pkg::FP_MV_X; fp_legal_c = 1'b1;
              end
            end
            7'b1110001: begin
              // fmv.x.d. rs2=1 is fmvh.x.d, which the ratified Zfa text defines
              // "for RV32 only"; on this RV64 machine it is reserved and stays
              // undecoded, exactly as it is on any RV64 implementation without Q.
              fp_fmt_c = 1'b0; fp_uses_rs2_c = 1'b0;
              fp_dst_is_fp_c = 1'b0; fp_mod_c = 1'b0;
              if ((fp_f3_c == 3'b000) && (fp_rs2_c == 5'b00000)) begin
                fp_op_c = mosaic_pkg::FP_MV_X; fp_legal_c = 1'b1;
              end
            end
            7'b1110010: begin
              // fmv.x.h (Zfhmin): half -> integer, sign-extended into XLEN.
              // A pure read, like fmv.x.w. rs2=0, funct3=0.
              fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b0;
              fp_dst_is_fp_c = 1'b0; fp_mod_c = 1'b0;
              if ((fp_f3_c == 3'b000) && (fp_rs2_c == 5'b00000)) begin
                fp_op_c = mosaic_pkg::FP_MV_X_H; fp_legal_c = 1'b1;
              end
            end
            7'b1111000: begin
              // fmv.w.x (rs2=0) and, from Zfa, fli.s (rs2=1) share this funct7.
              fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b0;
              fp_s1_is_fp_c = 1'b0;   // the source is an integer register
              if (fp_f3_c == 3'b000) begin
                if (fp_rs2_c == 5'b00000) begin
                  fp_op_c = mosaic_pkg::FP_MV_W; fp_legal_c = 1'b1;
                end else if (fp_rs2_c == 5'b00001) begin
                  fp_op_c = mosaic_pkg::FP_FLI; fp_legal_c = 1'b1;
                  // fli's rs1 field is the immediate, so there is no register
                  // source; the core passes the index through `imm`.
                  fp_uses_rs1_c = 1'b0;
                  fp_fli_c      = 1'b1;
                end
              end
            end
            7'b1111001: begin
              // fmv.d.x (rs2=0) and, from Zfa, fli.d (rs2=1).
              fp_fmt_c = 1'b0; fp_uses_rs2_c = 1'b0;
              fp_s1_is_fp_c = 1'b0;
              if (fp_f3_c == 3'b000) begin
                if (fp_rs2_c == 5'b00000) begin
                  fp_op_c = mosaic_pkg::FP_MV_W; fp_legal_c = 1'b1;
                end else if (fp_rs2_c == 5'b00001) begin
                  fp_op_c = mosaic_pkg::FP_FLI; fp_legal_c = 1'b1;
                  fp_uses_rs1_c = 1'b0;
                  fp_fli_c      = 1'b1;
                end
              end
            end
            7'b1111010: begin
              // fmv.h.x (Zfhmin): integer -> half, NaN-boxed. rs2=0, funct3=0.
              fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b0;
              fp_s1_is_fp_c = 1'b0;
              if ((fp_f3_c == 3'b000) && (fp_rs2_c == 5'b00000)) begin
                fp_op_c = mosaic_pkg::FP_MV_H_X; fp_legal_c = 1'b1;
              end
            end
            7'b1100000: begin
              fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b0;
              fp_dst_is_fp_c = 1'b0;   // fp -> integer
              if ((fp_rs2_c == 5'b00000 || fp_rs2_c == 5'b00001 ||
                   fp_rs2_c == 5'b00010 || fp_rs2_c == 5'b00011) && !fp_rm_bad_c) begin
                fp_op_c = mosaic_pkg::FP_CVT_FI; fp_legal_c = 1'b1;
              end
            end
            7'b1100001: begin
              fp_fmt_c = 1'b0; fp_uses_rs2_c = 1'b0;
              fp_dst_is_fp_c = 1'b0;
              if ((fp_rs2_c == 5'b00000 || fp_rs2_c == 5'b00001 ||
                   fp_rs2_c == 5'b00010 || fp_rs2_c == 5'b00011) && !fp_rm_bad_c) begin
                fp_op_c = mosaic_pkg::FP_CVT_FI; fp_legal_c = 1'b1;
              end else if ((fp_rs2_c == 5'b01000) && (fp_f3_c == 3'b001)) begin
                // fcvtmod.w.d (Zfa): "encoded like FCVT.W.D, but with the rs2
                // field set to 8 and the rm field set to 1 (RTZ). Other rm
                // values are reserved."
                fp_op_c = mosaic_pkg::FP_CVTMOD; fp_legal_c = 1'b1;
              end
            end
            7'b1101000: begin
              fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b0;
              fp_s1_is_fp_c = 1'b0;   // integer -> fp
              if ((fp_rs2_c == 5'b00000 || fp_rs2_c == 5'b00001 ||
                   fp_rs2_c == 5'b00010 || fp_rs2_c == 5'b00011) && !fp_rm_bad_c) begin
                fp_op_c = mosaic_pkg::FP_CVT_IF; fp_legal_c = 1'b1;
              end
            end
            7'b1101001: begin
              fp_fmt_c = 1'b0; fp_uses_rs2_c = 1'b0;
              fp_s1_is_fp_c = 1'b0;
              if ((fp_rs2_c == 5'b00000 || fp_rs2_c == 5'b00001 ||
                   fp_rs2_c == 5'b00010 || fp_rs2_c == 5'b00011) && !fp_rm_bad_c) begin
                fp_op_c = mosaic_pkg::FP_CVT_IF; fp_legal_c = 1'b1;
              end
            end
            7'b0100000: begin
              // fcvt.s.d (rs2=1, double -> single), fcvt.s.h (rs2=2, half ->
              // single, Zfhmin) and fround.s/froundnx.s (rs2=4/5, Zfa). All
              // round in the single format.
              fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b0;
              if (!fp_rm_bad_c) begin
                if (fp_rs2_c == 5'b00001) begin
                  fp_op_c = mosaic_pkg::FP_CVT_FS; fp_legal_c = 1'b1;
                end else if (fp_rs2_c == 5'b00010) begin
                  fp_op_c = mosaic_pkg::FP_CVT_S_H; fp_legal_c = 1'b1;
                end else if (fp_rs2_c == 5'b00100) begin
                  fp_op_c = mosaic_pkg::FP_ROUND; fp_legal_c = 1'b1;
                end else if (fp_rs2_c == 5'b00101) begin
                  fp_op_c = mosaic_pkg::FP_ROUNDNX; fp_legal_c = 1'b1;
                end
              end
            end
            7'b0100001: begin
              // fcvt.d.s (rs2=0, single -> double), fcvt.d.h (rs2=2, half ->
              // double, Zfhmin) and fround.d/froundnx.d (rs2=4/5, Zfa).
              fp_fmt_c = 1'b0; fp_uses_rs2_c = 1'b0;
              if (!fp_rm_bad_c) begin
                if (fp_rs2_c == 5'b00000) begin
                  fp_op_c = mosaic_pkg::FP_CVT_SF; fp_legal_c = 1'b1;
                end else if (fp_rs2_c == 5'b00010) begin
                  fp_op_c = mosaic_pkg::FP_CVT_D_H; fp_legal_c = 1'b1;
                end else if (fp_rs2_c == 5'b00100) begin
                  fp_op_c = mosaic_pkg::FP_ROUND; fp_legal_c = 1'b1;
                end else if (fp_rs2_c == 5'b00101) begin
                  fp_op_c = mosaic_pkg::FP_ROUNDNX; fp_legal_c = 1'b1;
                end
              end
            end
            7'b0100010: begin
              // fcvt.h.s (rs2=0, single -> half) and fcvt.h.d (rs2=1, double ->
              // half), both Zfhmin. The destination is half; the fmt bit names
              // the *source* format, which is the side the NaN-boxing operand
              // rule applies to.
              fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b0;
              if (!fp_rm_bad_c) begin
                if (fp_rs2_c == 5'b00000) begin
                  fp_op_c = mosaic_pkg::FP_CVT_H_S; fp_legal_c = 1'b1;
                end else if (fp_rs2_c == 5'b00001) begin
                  fp_op_c = mosaic_pkg::FP_CVT_H_D; fp_fmt_c = 1'b0; fp_legal_c = 1'b1;
                end
              end
            end
            default: ;
          endcase
          // The second source of every OP-FP form that *has* one is an
          // f-register: the arithmetic, min/max, sign-injection and compare
          // families all name fs2. `fp_uses_rs2_c` is set low exactly for the
          // forms whose rs2 is a field rather than a register (the conversions,
          // whose rs2 encodes the destination type, and the moves and fclass) --
          // and for those the namespace does not matter, because dispatch
          // presents an unused source as address x0.
          //
          // Leaving this at its default (0) read fs2 from the INTEGER map, so
          // `fadd.s f3, f1, f2` added f1 to x2 -- zero in a program that never
          // touches x2, and whatever happened to be in x2 otherwise. The
          // single-source forms hid it, and so did any pair whose integer
          // registers happened to hold the right bits; it is exactly the class of
          // defect this case exists to find. CASE=fp.precise_flags_and_boxing
          // found it: two load-produced operands read as one plus zero.
          fp_s2_is_fp_c = fp_uses_rs2_c;
        end
        mosaic_pkg::OP_LOAD_FP: begin
          // flw/fld/flh. The load's address base is an integer register; its
          // result is written to an f-register. flw's 32-bit result is NaN-boxed
          // on the way in (the core ORs the upper half) and flh's 16-bit result
          // is boxed the same way with a 48-bit box (Zfhmin), so the register
          // always holds a boxed narrow value.
          if (fp_f3_c == 3'b010) begin
            fp_load_c = 1'b1; fp_mem_size_c = mosaic_pkg::SZ_WORD; fp_legal_c = 1'b1;
          end else if (fp_f3_c == 3'b011) begin
            fp_load_c = 1'b1; fp_mem_size_c = mosaic_pkg::SZ_DBL; fp_legal_c = 1'b1;
          end else if (fp_f3_c == 3'b001) begin
            fp_load_c = 1'b1; fp_mem_size_c = mosaic_pkg::SZ_HALF; fp_legal_c = 1'b1;
          end
          fp_dst_is_fp_c = 1'b1;
          fp_uses_rs1_c  = 1'b1;
          fp_reg_write_c = 1'b1;
          fp_mod_c       = 1'b1;
        end
        mosaic_pkg::OP_STORE_FP: begin
          // fsw/fsd/fsh. The stored datum is an f-register; the address base is
          // an integer register. A store reads FP state without modifying it, so
          // it does not dirty FS. fsh stores only the low 16 bits.
          if (fp_f3_c == 3'b010) begin
            fp_store_c = 1'b1; fp_mem_size_c = mosaic_pkg::SZ_WORD; fp_legal_c = 1'b1;
          end else if (fp_f3_c == 3'b011) begin
            fp_store_c = 1'b1; fp_mem_size_c = mosaic_pkg::SZ_DBL; fp_legal_c = 1'b1;
          end else if (fp_f3_c == 3'b001) begin
            fp_store_c = 1'b1; fp_mem_size_c = mosaic_pkg::SZ_HALF; fp_legal_c = 1'b1;
          end
          fp_s2_is_fp_c  = 1'b1;
          fp_uses_rs1_c  = 1'b1;
          fp_uses_rs2_c  = 1'b1;
          fp_reg_write_c = 1'b0;
          fp_mod_c       = 1'b0;
        end
        default: ;
      endcase
    end
  end

  // ==========================================================================
  // V decode (I-059)
  // ==========================================================================
  // Recognised here rather than in mosaic_decoder for exactly the reason WFI,
  // SRET, SFENCE.VMA, AMO and OP-FP are: CASE=decode.rv64im_reserved enumerates
  // every opcode outside RV64IM as illegal, and that enumeration belongs to the
  // decoder's own case. The integration recognises the encodings it needs from
  // the raw word and leaves the decoder's illegal set untouched.
  //
  // What is decoded here is the *structure* of the encoding -- which family it
  // names and which registers and immediate it carries. Its *legality* is not
  // decided here, because vtype is architectural state that vset{i}vl{i}
  // establishes, and this front end is speculative: the descriptor's legality
  // matrix is queried at the ROB head (section 7b), where the configuration in
  // effect is by construction the one every older instruction left.
  //
  // Supported: vsetvli/vsetivli/vsetvl; unit-stride vector loads and stores;
  // the integer arithmetic and logical forms vadd/vsub/vand/vor/vxor in their
  // vv/vx/vi shapes, and the full vector-FP families (arithmetic, compare,
  // conversion, reduction, sign-injection, min/max, the fused and widening
  // accumulate groups, sqrt/estimate/class, merge/splat and the two scalar
  // moves). Every other OP-V encoding -- an integer group beyond its decoded
  // lines, extension, slide, the segmented/indexed/whole/mask memory modes,
  // vector AMO, and every reserved FP field pattern -- decodes as a vector
  // macro the engine refuses, so the machine takes a precise
  // illegal-instruction trap at the ROB head rather than stopping as an
  // undecoded word; the report names each as unreachable.
  logic        vec_legal_c;
  logic [5:0]  vec_f6_c;
  logic [2:0]  vec_f3_c;
  logic [2:0]  vec_kind_c;
  logic [4:0]  vec_class_c;
  logic [1:0]  vec_vset_kind_c;
  logic [4:0]  vec_vset_uimm_c;
  logic [10:0] vec_vtypei_c;
  logic [4:0]  vec_vd_c, vec_vs1_c, vec_vs2_c;
  logic        vec_mask_en_c;
  logic [4:0]  vec_family_c;
  logic [3:0]  vec_op_c;
  logic [1:0]  vec_form_c;
  logic [3:0]  vec_lsu_mode_c;
  logic        vec_lsu_we_c;
  logic        vec_lsu_ordered_c;
  logic        vec_lsu_fof_c;
  logic [3:0]  vec_nf_c;
  logic [2:0]  vec_idx_sew_c;
  logic [2:0]  vec_eew_sew_c;
  logic [63:0] vec_imm_c;
  logic [2:0]  vec_lsu_nf_enc_c;
  logic        vec_lsu_mew_c;
  logic [1:0]  vec_lsu_mop_c;
  logic        vec_lsu_width_ok_c;
  logic [2:0]  vec_lsu_width_l2_c;


  always_comb begin
    vec_legal_c        = 1'b0;
    vec_f6_c           = fetch_out_bits[31:26];
    vec_f3_c           = fetch_out_bits[14:12];
    vec_kind_c         = 3'd0;
    vec_class_c        = 5'd16;   // VOP_VSET
    vec_vset_kind_c    = 2'd0;
    vec_vset_uimm_c    = 5'd0;
    vec_vtypei_c       = 11'd0;
    vec_vd_c           = fetch_out_bits[11:7];
    vec_vs1_c          = fetch_out_bits[19:15];
    vec_vs2_c          = fetch_out_bits[24:20];
    vec_mask_en_c      = 1'b0;
    vec_family_c       = 5'd0;
    vec_op_c           = 4'd0;
    vec_form_c         = 2'd0;
    vec_lsu_mode_c     = 4'd0;
    vec_lsu_we_c       = 1'b0;
    vec_lsu_ordered_c  = 1'b0;
    vec_lsu_fof_c      = 1'b0;
    vec_nf_c           = 4'd1;
    vec_idx_sew_c      = 3'd0;
    vec_eew_sew_c      = 3'd3;
    vec_imm_c          = 64'd0;
    vec_lsu_nf_enc_c   = fetch_out_bits[31:29];
    vec_lsu_mew_c      = fetch_out_bits[28];
    vec_lsu_mop_c      = fetch_out_bits[27:26];
    vec_lsu_width_ok_c = (vec_f3_c == 3'b000) || (vec_f3_c == 3'b101) ||
                         (vec_f3_c == 3'b110) || (vec_f3_c == 3'b111);
    vec_lsu_width_l2_c = (vec_f3_c == 3'b000) ? 3'd3
                       : (vec_f3_c == 3'b101) ? 3'd4
                       : (vec_f3_c == 3'b110) ? 3'd5 : 3'd6;
    if (VEC_ENABLE && !fetch_insn16) begin
      case (fetch_out_bits[6:0])
        mosaic_pkg::OP_V: begin
          if (vec_f3_c == 3'b111) begin
            // ---------------------------------------------------- vset{i}vl{i}
            vec_kind_c  = 3'd0;
            vec_class_c = 5'd16;   // VOP_VSET
            if (fetch_out_bits[31] == 1'b0) begin
              // vsetvli rd, rs1, vtypei: vtypei = insn[30:20].
              vec_vset_kind_c = 2'd0;
              vec_vtypei_c    = fetch_out_bits[30:20];
              vec_legal_c     = 1'b1;
            end else if (fetch_out_bits[31:30] == 2'b11) begin
              // vsetivli rd, uimm, zimm: AVL = uimm, vtypei = zimm[9:0].
              vec_vset_kind_c = 2'd1;
              vec_vset_uimm_c = fetch_out_bits[19:15];
              vec_vtypei_c    = {1'b0, fetch_out_bits[29:20]};
              vec_legal_c     = 1'b1;
            end else if (fetch_out_bits[31:30] == 2'b10) begin
              // vsetvl rd, rs1, rs2: the vtype argument is x[rs2].
              vec_vset_kind_c = 2'd2;
              vec_legal_c     = 1'b1;
            end
          end else if ((vec_f3_c == 3'b000) || (vec_f3_c == 3'b100) ||
                       (vec_f3_c == 3'b011)) begin
            // -------------------------------------- OPIVV / OPIVX / OPIVI
            // The integer families whose encodings live in OPIVV (000),
            // OPIVX (100) and OPIVI (011), from riscv-opcodes' `rv_v`
            // extension: add/sub, logic, min/max, the mask-producing compares,
            // the saturating adds/subs, the shifts, the narrowing forms,
            // gathers, slides and widening reductions. Reserved forms still
            // fall through rather than being mapped to a plausible operation.
            vec_kind_c   = 3'd1;
            vec_class_c  = 5'd0;   // VOP_IVV
            vec_mask_en_c = !fetch_out_bits[25];
            vec_form_c   = (vec_f3_c == 3'b000) ? 2'd0
                         : (vec_f3_c == 3'b100) ? 2'd1 : 2'd2;
            case (vec_f6_c)
              6'b000000: begin vec_family_c = 5'd0; vec_op_c = 4'd0; vec_legal_c = 1'b1; end  // vadd
              6'b000010: begin                                                                 // vsub
                if (vec_form_c != 2'd2) begin
                  vec_family_c = 5'd0; vec_op_c = 4'd1; vec_legal_c = 1'b1;
                end
              end
              6'b000011: if (vec_form_c != 2'd0) begin                                          // vrsub.vx/vi
                vec_family_c = 5'd0; vec_op_c = 4'd2; vec_legal_c = 1'b1;
              end
              6'b000001: if (vec_form_c != 2'd2) begin                                          // vandn (Zvbb)
                vec_family_c = 5'd6; vec_op_c = 4'd4; vec_legal_c = 1'b1;
              end
              6'b000100: if (vec_form_c != 2'd2) begin vec_family_c = 5'd7; vec_op_c = 4'd0; vec_legal_c = 1'b1; end  // vminu
              6'b000101: if (vec_form_c != 2'd2) begin vec_family_c = 5'd7; vec_op_c = 4'd1; vec_legal_c = 1'b1; end  // vmin
              6'b000110: if (vec_form_c != 2'd2) begin vec_family_c = 5'd7; vec_op_c = 4'd2; vec_legal_c = 1'b1; end  // vmaxu
              6'b000111: if (vec_form_c != 2'd2) begin vec_family_c = 5'd7; vec_op_c = 4'd3; vec_legal_c = 1'b1; end  // vmax
              6'b001001: begin vec_family_c = 5'd6; vec_op_c = 4'd0; vec_legal_c = 1'b1; end  // vand
              6'b001010: begin vec_family_c = 5'd6; vec_op_c = 4'd1; vec_legal_c = 1'b1; end  // vor
              6'b001011: begin vec_family_c = 5'd6; vec_op_c = 4'd2; vec_legal_c = 1'b1; end  // vxor
              6'b001100: begin                                                                // vrgather.vv/vx/vi
                vec_family_c = 5'd13; vec_op_c = 4'd0; vec_class_c = 5'd9; vec_legal_c = 1'b1;
              end
              6'b001110: if (vec_form_c != 2'd0) begin                                          // vslideup.vx/vi
                vec_family_c = 5'd12; vec_op_c = 4'd0; vec_class_c = 5'd9; vec_legal_c = 1'b1;
              end
              6'b001111: if (vec_form_c != 2'd0) begin                                          // vslidedown.vx/vi
                vec_family_c = 5'd12; vec_op_c = 4'd1; vec_class_c = 5'd9; vec_legal_c = 1'b1;
              end
              6'b011000, 6'b011001, 6'b011010, 6'b011011,
              6'b011100, 6'b011101, 6'b011110, 6'b011111: begin                                // vmseq..vmsgt
                if (vec_form_c != 2'd2) begin
                  vec_family_c = 5'd8; vec_op_c = {1'b0, vec_f6_c[2:0]}; vec_class_c = 5'd7;
                  vec_legal_c  = 1'b1;
                end
              end
              6'b100000: if (vec_form_c != 2'd2) begin vec_family_c = 5'd9; vec_op_c = 4'd0; vec_legal_c = 1'b1; end  // vsaddu
              6'b100001: if (vec_form_c != 2'd2) begin vec_family_c = 5'd9; vec_op_c = 4'd1; vec_legal_c = 1'b1; end  // vsadd
              6'b100010: if (vec_form_c != 2'd2) begin vec_family_c = 5'd9; vec_op_c = 4'd2; vec_legal_c = 1'b1; end  // vssubu
              6'b100011: if (vec_form_c != 2'd2) begin vec_family_c = 5'd9; vec_op_c = 4'd3; vec_legal_c = 1'b1; end  // vssub
              6'b100101: begin vec_family_c = 5'd4; vec_op_c = 4'd0; vec_legal_c = 1'b1; end  // vsll.vv/vx/vi
              6'b101000: begin vec_family_c = 5'd4; vec_op_c = 4'd1; vec_legal_c = 1'b1; end  // vsrl.vv/vx/vi
              6'b101001: begin vec_family_c = 5'd4; vec_op_c = 4'd2; vec_legal_c = 1'b1; end  // vsra.vv/vx/vi
              6'b010100: begin                                                                  // vror (Zvbb, vv/vx/vi)
                vec_family_c = 5'd4; vec_op_c = 4'd4; vec_legal_c = 1'b1;
              end
              6'b010101: if (vec_form_c != 2'd2) begin                                          // vrol (Zvbb, vv/vx)
                vec_family_c = 5'd4; vec_op_c = 4'd3; vec_legal_c = 1'b1;
              end
              6'b110101: begin                                                                  // vwsll (Zvbb, vv/vx/vi)
`ifdef MOSAIC_MUTANT_ZVBB_WIDE_OK
                // NEGATIVE CONTROL: the widening shift is given the plain
                // integer class, so the descriptor no longer sees a 2*SEW
                // destination and refuses to trap an over-wide one.
                vec_family_c = 5'd1; vec_op_c = 4'd4; vec_class_c = 5'd0; vec_legal_c = 1'b1;
`else
                vec_family_c = 5'd1; vec_op_c = 4'd4; vec_class_c = 5'd3; vec_legal_c = 1'b1;
`endif
              end
              6'b110000: if (vec_form_c == 2'd0) begin                                          // vwredsumu.vs
                vec_family_c = 5'd16; vec_op_c = 4'd0; vec_class_c = 5'd6; vec_legal_c = 1'b1;
              end
              6'b110001: if (vec_form_c == 2'd0) begin                                          // vwredsum.vs
                vec_family_c = 5'd16; vec_op_c = 4'd1; vec_class_c = 5'd6; vec_legal_c = 1'b1;
              end
              default: ;
            endcase
            if (vec_form_c == 2'd2) begin
              // Arithmetic immediates are signed; shifts and permutation
              // indices are unsigned five-bit immediates.
              vec_imm_c = {{59{fetch_out_bits[19]}}, fetch_out_bits[19:15]};
              if ((vec_family_c == 5'd4) || (vec_family_c == 5'd12) ||
                  (vec_family_c == 5'd13)) begin
                vec_imm_c = {59'd0, fetch_out_bits[19:15]};
              end
              if ((vec_family_c == 5'd4) && (vec_op_c == 4'd4)) begin
                // vror.vi (Zvbb): its shift amount is a 6-bit zimm formed from
                // the low bit of the funct6 field and the rs1 field,
                // zimm6 = {insn[26], insn[19:15]}, zero-extended.
                vec_imm_c = {58'd0, fetch_out_bits[26], fetch_out_bits[19:15]};
              end
            end
          end else if ((vec_f3_c == 3'b010) || (vec_f3_c == 3'b110)) begin
            // ------------------------------------------------ OPMVV / OPMVX
            // The families whose encodings live in OPMVV (010, vector-vector)
            // and OPMVX (110, vector-scalar), from riscv-opcodes' `rv_v`
            // extension: the integer multiply and its widening forms, the
            // widening integer add/sub, the fractional saturating add/sub, the
            // the integer reductions, vcompress.vm, integer divide/remainder,
            // viota.m/vid.v, and the two mask families. Only the operations
            // and forms with delivered unit-level evidence are decoded;
            // everything else (the multiply-accumulate forms, vzext/vsext,
            // vmv.x.s, vpopc/vfirst, the mask-logical vm=0 encodings) falls
            // through to `default` and is refused rather than mapped to
            // something plausible.
            vec_kind_c    = 3'd1;
            vec_class_c   = 5'd0;   // VOP_IVV default (overridden by widening/mul/div/mask/red/slide)
            vec_form_c    = (vec_f3_c == 3'b010) ? 2'd0 : 2'd1;  // .vv / .vx
            vec_mask_en_c = !fetch_out_bits[25];
            if (vec_f3_c == 3'b010) begin
              if (vec_f6_c == 6'b010100) begin
                // vmsbf.m / vmsof.m / vmsif.m (rs1 = 1/2/3, mask-to-mask) and
                // mandatory RVV 1.0 viota.m (rs1 = 16) / vid.v (rs1 = 17, vs2 = 0).
                // vm selects the masked form (v0.t).
                vec_class_c = 5'd8;              // VOP_VMASKMV
                case (fetch_out_bits[19:15])
                  5'd1:  begin vec_family_c = 5'd11; vec_op_c = 4'd0; vec_legal_c = 1'b1; end  // vmsbf
                  5'd2:  begin vec_family_c = 5'd11; vec_op_c = 4'd2; vec_legal_c = 1'b1; end  // vmsof
                  5'd3:  begin vec_family_c = 5'd11; vec_op_c = 4'd1; vec_legal_c = 1'b1; end  // vmsif
                  5'd16: begin
                    vec_class_c  = 5'd0;         // VOP_IVV (dst SEW/LMUL; vs2 overlap & vstart checked in VEC_FAM_VIOTA)
                    vec_family_c = 5'd19;
                    vec_op_c     = 4'd0;
                    vec_legal_c  = 1'b1;         // viota.m
                  end
                  5'd17: if (vec_vs2_c == 5'd0) begin
                    vec_class_c  = 5'd0;         // VOP_IVV (dst SEW/LMUL; vs2!=0 stays illegal)
                    vec_family_c = 5'd19;
                    vec_op_c     = 4'd1;
                    vec_legal_c  = 1'b1;         // vid.v
                  end
                  default: ;
                endcase
              end else if (vec_f6_c == 6'b010010) begin
                // Zvbb integer bit-manipulation group (OPMVV funct6 0x12): the
                // rs1 field names the operation -- it is not a register for
                // these encodings, which is why only the .vv form (form = 0,
                // uses_rs1 = false) decodes. A reserved id falls through to
                // `default`, leaves `vec_legal_c` low and is refused as an
                // illegal instruction rather than executed as the nearest
                // defined operation.
                vec_class_c  = 5'd0;             // VOP_IVV
                vec_family_c = 5'd4;             // the ALU's SHIFT family
                case (fetch_out_bits[19:15])
                  5'h08: begin vec_op_c = 4'd6;  vec_legal_c = 1'b1; end  // vbrev8
                  5'h09: begin vec_op_c = 4'd7;  vec_legal_c = 1'b1; end  // vrev8
                  5'h0A: begin vec_op_c = 4'd5;  vec_legal_c = 1'b1; end  // vbrev
                  5'h0C: begin vec_op_c = 4'd8;  vec_legal_c = 1'b1; end  // vclz
                  5'h0D: begin vec_op_c = 4'd9;  vec_legal_c = 1'b1; end  // vctz
                  5'h0E: begin vec_op_c = 4'd10; vec_legal_c = 1'b1; end  // vcpop
                  default: ;   // reserved id: the whole encoding stays illegal
                endcase
              end else if ((vec_f6_c >= 6'b011000) && (vec_f6_c <= 6'b011111) &&
                           fetch_out_bits[25]) begin
                // vmand/vmnand/vmandn/vmxor/vmor/vmnor/vmorn/vmxnor. Mask-register
                // logical ops are always unmasked: the vm=0 encodings are
                // reserved, so only vm=1 decodes.
                vec_class_c  = 5'd7;             // VOP_VMASK
                vec_family_c = 5'd10;
                vec_legal_c  = 1'b1;
                case (vec_f6_c)
                  6'b011000: vec_op_c = 4'd6;    // vmandn
                  6'b011001: vec_op_c = 4'd0;    // vmand
                  6'b011010: vec_op_c = 4'd2;    // vmor
                  6'b011011: vec_op_c = 4'd4;    // vmxor
                  6'b011100: vec_op_c = 4'd7;    // vmorn
                  6'b011101: vec_op_c = 4'd1;    // vmnand
                  6'b011110: vec_op_c = 4'd3;    // vmnor
                  default:   vec_op_c = 4'd5;    // vmxnor
                endcase
              end else if (vec_f6_c <= 6'b000111) begin
                // The integer reductions (funct6 000000..000111). The result
                // lands in vd[0]; the descriptor's VOP_VRED forbids any overlap
                // with a source group.
                vec_class_c  = 5'd6;             // VOP_VRED
                vec_family_c = 5'd15;
                vec_legal_c  = 1'b1;
                case (vec_f6_c)
                  6'b000000: vec_op_c = 4'd0;    // vredsum
                  6'b000001: vec_op_c = 4'd5;    // vredand
                  6'b000010: vec_op_c = 4'd6;    // vredor
                  6'b000011: vec_op_c = 4'd7;    // vredxor
                  6'b000100: vec_op_c = 4'd3;    // vredminu
                  6'b000101: vec_op_c = 4'd4;    // vredmin
                  6'b000110: vec_op_c = 4'd1;    // vredmaxu
                  default:   vec_op_c = 4'd2;    // vredmax
                endcase
              end else if ((vec_f6_c == 6'b010111) && fetch_out_bits[25]) begin
                // vcompress.vm (always unmasked; the vm=0 encoding is reserved).
                vec_class_c  = 5'd9;             // VOP_VSLIDE
                vec_family_c = 5'd14;
                vec_op_c     = 4'd0;
                vec_legal_c  = 1'b1;
              end else if (ENABLE_W22_CSRS && (vec_f6_c == 6'b001100) && fetch_out_bits[25]) begin
                // Zvbc vclmul.vv (Wave 22 vector crypto family 17, op 0)
                vec_class_c  = 5'd0;
                vec_family_c = 5'd17;
                vec_op_c     = 4'd0;
                vec_legal_c  = 1'b1;
              end else if (ENABLE_W22_CSRS && (vec_f6_c == 6'b001101) && fetch_out_bits[25]) begin
                // Zvbc vclmulh.vv (Wave 22 vector crypto family 17, op 1)
                vec_class_c  = 5'd0;
                vec_family_c = 5'd17;
                vec_op_c     = 4'd1;
                vec_legal_c  = 1'b1;
              end
            end
            // The multiply, divide/remainder, widening and fractional families
            // are encoded in both OPMVV (.vv) and OPMVX (.vx); their operation
            // mapping is the same for either form.
            case (vec_f6_c)
              6'b001000: begin vec_family_c = 5'd9;  vec_op_c = 4'd4; vec_legal_c = 1'b1; end  // vaaddu
              6'b001001: begin vec_family_c = 5'd9;  vec_op_c = 4'd5; vec_legal_c = 1'b1; end  // vaadd
              6'b001010: begin vec_family_c = 5'd9;  vec_op_c = 4'd6; vec_legal_c = 1'b1; end  // vasubu
              6'b001011: begin vec_family_c = 5'd9;  vec_op_c = 4'd7; vec_legal_c = 1'b1; end  // vasub
              6'b100000: begin vec_family_c = 5'd18; vec_op_c = 4'd0; vec_class_c = 5'd2; vec_legal_c = 1'b1; end  // vdivu
              6'b100001: begin vec_family_c = 5'd18; vec_op_c = 4'd1; vec_class_c = 5'd2; vec_legal_c = 1'b1; end  // vdiv
              6'b100010: begin vec_family_c = 5'd18; vec_op_c = 4'd2; vec_class_c = 5'd2; vec_legal_c = 1'b1; end  // vremu
              6'b100011: begin vec_family_c = 5'd18; vec_op_c = 4'd3; vec_class_c = 5'd2; vec_legal_c = 1'b1; end  // vrem
              6'b100100: begin vec_family_c = 5'd2;  vec_op_c = 4'd2; vec_class_c = 5'd1; vec_legal_c = 1'b1; end  // vmulhu
              6'b100101: begin vec_family_c = 5'd2;  vec_op_c = 4'd0; vec_class_c = 5'd1; vec_legal_c = 1'b1; end  // vmul
              6'b100110: begin vec_family_c = 5'd2;  vec_op_c = 4'd3; vec_class_c = 5'd1; vec_legal_c = 1'b1; end  // vmulhsu
              6'b100111: begin vec_family_c = 5'd2;  vec_op_c = 4'd1; vec_class_c = 5'd1; vec_legal_c = 1'b1; end  // vmulh
              6'b110000: begin vec_family_c = 5'd1; vec_op_c = 4'd0; vec_class_c = 5'd3; vec_legal_c = 1'b1; end  // vwaddu
              6'b110001: begin vec_family_c = 5'd1; vec_op_c = 4'd1; vec_class_c = 5'd3; vec_legal_c = 1'b1; end  // vwadd
              6'b110010: begin vec_family_c = 5'd1; vec_op_c = 4'd2; vec_class_c = 5'd3; vec_legal_c = 1'b1; end  // vwsubu
              6'b110011: begin vec_family_c = 5'd1; vec_op_c = 4'd3; vec_class_c = 5'd3; vec_legal_c = 1'b1; end  // vwsub
              6'b110100: begin vec_family_c = 5'd1; vec_op_c = 4'd5; vec_class_c = 5'd3; vec_legal_c = 1'b1; end  // vwaddu.wv/wx
              6'b110101: begin vec_family_c = 5'd1; vec_op_c = 4'd6; vec_class_c = 5'd3; vec_legal_c = 1'b1; end  // vwadd.wv/wx
              6'b110110: begin vec_family_c = 5'd1; vec_op_c = 4'd7; vec_class_c = 5'd3; vec_legal_c = 1'b1; end  // vwsubu.wv/wx
              6'b110111: begin vec_family_c = 5'd1; vec_op_c = 4'd8; vec_class_c = 5'd3; vec_legal_c = 1'b1; end  // vwsub.wv/wx
              6'b111000: begin vec_family_c = 5'd3; vec_op_c = 4'd0; vec_class_c = 5'd3; vec_legal_c = 1'b1; end  // vwmulu
              6'b111010: begin vec_family_c = 5'd3; vec_op_c = 4'd1; vec_class_c = 5'd3; vec_legal_c = 1'b1; end  // vwmulsu
              6'b111011: begin vec_family_c = 5'd3; vec_op_c = 4'd2; vec_class_c = 5'd3; vec_legal_c = 1'b1; end  // vwmul
              default: ;
            endcase
          end else if ((vec_f3_c == 3'b001) || (vec_f3_c == 3'b101)) begin
            // --------------------------------------- OPFVV / OPFVF (I-055)
            // The vector floating-point instructions, from riscv-opcodes'
            // `rv_v` extension (its `vf*` lines) and the ratified V text. The
            // family/op numbers are mosaic_vec_fp's own table, decoded here as
            // the encoding's *structure*; legality against vtype is the
            // descriptor's decision at the ROB head, and the unit's own
            // capability gate refuses a family it does not implement.
            //
            // funct3 001 = OPFVV (.vv, vector-vector) and 101 = OPFVF (.vf,
            // vector-scalar, the scalar operand f[rs1], read through the FP
            // rename map). An FP vector instruction carries *no* rounding-mode
            // field: the dynamic `frm` applies, except the fixed-`rtz`
            // conversions and the fixed round-to-odd narrowing form. So the
            // operation is selected by the funct6 alone, except the groups
            // whose rs1 field names an operation -- the conversion group
            // (funct6 0x12) and the unary group (0x13) -- for which the .vv
            // form (uses_rs1 = false) is the only legal one.
            //
            // Deliberately refused (they fall to `default`): the reserved
            // selectors inside the 0x12/0x13 groups, the OPFVF encodings of
            // 0x13, every reserved merge/move form (an OPFVV 0x17 with vm=0, an
            // OPFVF 0x17, a vfmv.v.f with vs2 != 0, any vm=0 scalar move,
            // vfmv.f.s with rs1 != 0, vfmv.s.f with vs2 != 0), and the two
            // widening reductions' OPFVF encodings. None of those is a defined
            // instruction, so none is advertised.
            vec_kind_c    = 3'd4;
            vec_class_c   = VOPC_VFP;
            vec_form_c    = (vec_f3_c == 3'b101) ? 2'd1 : 2'd0;
            vec_mask_en_c = !fetch_out_bits[25];
            case (vec_f6_c)
              6'b000000: begin vec_family_c = VECFP_ELEM; vec_op_c = 4'd0; vec_legal_c = 1'b1; end  // vfadd
              6'b000001: if (vec_f3_c == 3'b001) begin  // vfredusum.vs
                vec_family_c = VECFP_REDSUM; vec_op_c = 4'd1; vec_class_c = VOPC_VFPRED; vec_legal_c = 1'b1;
              end
              6'b000010: begin vec_family_c = VECFP_ELEM; vec_op_c = 4'd1; vec_legal_c = 1'b1; end  // vfsub
              6'b000011: if (vec_f3_c == 3'b001) begin  // vfredosum.vs
                vec_family_c = VECFP_REDSUM; vec_op_c = 4'd0; vec_class_c = VOPC_VFPRED; vec_legal_c = 1'b1;
              end
              6'b000100: begin vec_family_c = VECFP_MINMAX; vec_op_c = 4'd0; vec_legal_c = 1'b1; end  // vfmin
              6'b000101: if (vec_f3_c == 3'b001) begin  // vfredmin.vs
                vec_family_c = VECFP_REDMINMAX; vec_op_c = 4'd0; vec_class_c = VOPC_VFPRED; vec_legal_c = 1'b1;
              end
              6'b000110: begin vec_family_c = VECFP_MINMAX; vec_op_c = 4'd1; vec_legal_c = 1'b1; end  // vfmax
              6'b000111: if (vec_f3_c == 3'b001) begin  // vfredmax.vs
                vec_family_c = VECFP_REDMINMAX; vec_op_c = 4'd1; vec_class_c = VOPC_VFPRED; vec_legal_c = 1'b1;
              end
              6'b001000: begin vec_family_c = VECFP_SGNJ; vec_op_c = 4'd0; vec_legal_c = 1'b1; end  // vfsgnj
              6'b001001: begin vec_family_c = VECFP_SGNJ; vec_op_c = 4'd1; vec_legal_c = 1'b1; end  // vfsgnjn
              6'b001010: begin vec_family_c = VECFP_SGNJ; vec_op_c = 4'd2; vec_legal_c = 1'b1; end  // vfsgnjx
              6'b001110: if (vec_f3_c == 3'b101) begin
                vec_family_c = VECFP_MISC; vec_op_c = 4'd7;
                vec_class_c = 5'd9; vec_legal_c = 1'b1;  // vfslide1up.vf
              end
              6'b001111: if (vec_f3_c == 3'b101) begin
                vec_family_c = VECFP_MISC; vec_op_c = 4'd8;
                vec_class_c = 5'd9; vec_legal_c = 1'b1;  // vfslide1down.vf
              end
              6'b010010: begin
                // The narrowing/widening conversion group: funct6 0x12 with the
                // rs1 field naming the operation (rv_v's `vfcvt`/`vfwcvt`/
                // `vfncvt` lines). The selector is *not* the operation id: the
                // ids mosaic_vec_fp's table uses are dense (0..4 ordinary,
                // 5/6 rtz, 7 round-to-odd) while the selector has reserved
                // gaps (0x04/0x05, 0x0D), so each group is remapped below
                // rather than sliced. Every conversion exists in the .vv form
                // only: the OPFVF encodings of this funct6 are reserved, so
                // the whole arm is guarded to funct3 001.
                if (vec_f3_c == 3'b001) begin
                  case (vec_vs1_c)
                  5'h00: begin vec_family_c = VECFP_CVT; vec_op_c = 4'd0; vec_legal_c = 1'b1; end  // vfcvt.xu.f.v
                  5'h01: begin vec_family_c = VECFP_CVT; vec_op_c = 4'd1; vec_legal_c = 1'b1; end  // vfcvt.x.f.v
                  5'h02: begin vec_family_c = VECFP_CVT; vec_op_c = 4'd2; vec_legal_c = 1'b1; end  // vfcvt.f.xu.v
                  5'h03: begin vec_family_c = VECFP_CVT; vec_op_c = 4'd3; vec_legal_c = 1'b1; end  // vfcvt.f.x.v
                  5'h06: begin vec_family_c = VECFP_CVT; vec_op_c = 4'd4; vec_legal_c = 1'b1; end  // vfcvt.rtz.xu.f.v
                  5'h07: begin vec_family_c = VECFP_CVT; vec_op_c = 4'd5; vec_legal_c = 1'b1; end  // vfcvt.rtz.x.f.v
                  5'h08, 5'h09, 5'h0A, 5'h0B, 5'h0C, 5'h0E, 5'h0F: begin  // vfwcvt.*
                    // 0x08..0x0C name the five ordinary widening forms, whose
                    // ids are 0..4; 0x0E/0x0F name the two fixed-rtz forms, ids
                    // 5/6. The reserved selectors 0x0D and 0x04/0x05 never take
                    // this branch.
                    vec_family_c = VECFP_WIDE; vec_class_c = VOPC_VFPWIDE;
`ifdef MOSAIC_CORE_MUTANT_VEC_HALF_SEL_RAW
                    // NEGATIVE CONTROL: the pre-fix expression, restored
                    // verbatim -- the raw low selector bits are the operation
                    // id for the ordinary forms, so 0x08..0x0C name ids 8..12
                    // (outside the table) and the widening .f.f form (0x0C) is
                    // refused instead of executing as id 4.
                    vec_op_c = (vec_vs1_c == 5'h0E) ? 4'd5
                             : (vec_vs1_c == 5'h0F) ? 4'd6
                             : vec_vs1_c[3:0];
`else
                    vec_op_c = (vec_vs1_c == 5'h0E) ? 4'd5
                             : (vec_vs1_c == 5'h0F) ? 4'd6
                             : (vec_vs1_c[3:0] - 4'd8);   // 0x08..0x0C -> 0..4
`endif
                    vec_legal_c = 1'b1;
                  end
                  5'h10, 5'h11, 5'h12, 5'h13, 5'h14, 5'h15, 5'h16, 5'h17: begin  // vfncvt.*
                    // 0x10..0x14 name the five ordinary narrowing forms, ids
                    // 0..4; 0x16/0x17 name the two fixed-rtz forms, ids 5/6;
                    // 0x15 is the round-to-odd narrowing conversion, id 7.
                    vec_family_c = VECFP_NARROW; vec_class_c = VOPC_VNARROW;
`ifdef MOSAIC_CORE_MUTANT_VEC_HALF_SEL_RAW
                    // NEGATIVE CONTROL: raw selector as the id, so 0x16/0x17
                    // name 6/7 -- 7 falls off the table's end and 6 answers the
                    // wrong rtz form (x instead of xu), and 0x15 answers the
                    // wrong rtz form too instead of the round-to-odd id.
                    vec_op_c = vec_vs1_c[3:0];
`else
                    vec_op_c = (vec_vs1_c == 5'h16) ? 4'd5
                             : (vec_vs1_c == 5'h17) ? 4'd6
                             : (vec_vs1_c == 5'h15) ? 4'd7
                             : vec_vs1_c[3:0];           // 0x10..0x14 -> 0..4
`endif
                    vec_legal_c = 1'b1;
                  end
                  default: ;   // the reserved selectors (0x04/0x05, 0x0D, ...)
                endcase
                end
              end
              6'b011000: begin vec_family_c = VECFP_CMP; vec_op_c = 4'd0; vec_class_c = 5'd7; vec_legal_c = 1'b1; end  // vmfeq
              6'b011001: begin vec_family_c = VECFP_CMP; vec_op_c = 4'd3; vec_class_c = 5'd7; vec_legal_c = 1'b1; end  // vmfle
              6'b011011: begin vec_family_c = VECFP_CMP; vec_op_c = 4'd2; vec_class_c = 5'd7; vec_legal_c = 1'b1; end  // vmflt
              6'b011100: begin vec_family_c = VECFP_CMP; vec_op_c = 4'd1; vec_class_c = 5'd7; vec_legal_c = 1'b1; end  // vmfne
              6'b011101: if (vec_f3_c == 3'b101) begin  // vmfgt.vf (no .vv)
                vec_family_c = VECFP_CMP; vec_op_c = 4'd4; vec_class_c = 5'd7; vec_legal_c = 1'b1;
              end
              6'b011111: if (vec_f3_c == 3'b101) begin  // vmfge.vf (no .vv)
                vec_family_c = VECFP_CMP; vec_op_c = 4'd5; vec_class_c = 5'd7; vec_legal_c = 1'b1;
              end
              6'b100000: begin vec_family_c = VECFP_ELEM; vec_op_c = 4'd4; vec_legal_c = 1'b1; end  // vfdiv
              6'b100001: if (vec_f3_c == 3'b101) begin  // vfrdiv.vf
                vec_family_c = VECFP_ELEM; vec_op_c = 4'd5; vec_legal_c = 1'b1;
              end
              6'b100100: begin vec_family_c = VECFP_ELEM; vec_op_c = 4'd3; vec_legal_c = 1'b1; end  // vfmul
              6'b110001: if (vec_f3_c == 3'b001) begin  // vfwredusum.vs
                vec_family_c = VECFP_REDWIDE; vec_op_c = 4'd1; vec_class_c = VOPC_VFPRED; vec_legal_c = 1'b1;
              end
              6'b110011: if (vec_f3_c == 3'b001) begin  // vfwredosum.vs
                vec_family_c = VECFP_REDWIDE; vec_op_c = 4'd0; vec_class_c = VOPC_VFPRED; vec_legal_c = 1'b1;
              end
              6'b100111: if (vec_f3_c == 3'b101) begin  // vfrsub.vf
                vec_family_c = VECFP_ELEM; vec_op_c = 4'd2; vec_legal_c = 1'b1;
              end
              // -------- the fused multiply-accumulate group (rv_v, funct6
              // 1010xx / 1011xx). Family 11, whose table has the accumulate
              // forms at ops 0..3 (the old destination element is the addend)
              // and the madd forms at ops 4..7; the low two selector bits pick
              // the sign variant in both form groups. Both the .vv and the .vf
              // form exist for all eight; the scalar of a .vf is f[rs1].
              6'b101000: begin vec_family_c = VECFP_FMA; vec_op_c = 4'd4; vec_legal_c = 1'b1; end  // vfmadd
              6'b101001: begin vec_family_c = VECFP_FMA; vec_op_c = 4'd5; vec_legal_c = 1'b1; end  // vfnmadd
              6'b101010: begin vec_family_c = VECFP_FMA; vec_op_c = 4'd6; vec_legal_c = 1'b1; end  // vfmsub
              6'b101011: begin vec_family_c = VECFP_FMA; vec_op_c = 4'd7; vec_legal_c = 1'b1; end  // vfnmsub
              6'b101100: begin vec_family_c = VECFP_FMA; vec_op_c = 4'd0; vec_legal_c = 1'b1; end  // vfmacc
              6'b101101: begin vec_family_c = VECFP_FMA; vec_op_c = 4'd1; vec_legal_c = 1'b1; end  // vfnmacc
              6'b101110: begin vec_family_c = VECFP_FMA; vec_op_c = 4'd2; vec_legal_c = 1'b1; end  // vfmsac
              6'b101111: begin vec_family_c = VECFP_FMA; vec_op_c = 4'd3; vec_legal_c = 1'b1; end  // vfnmsac
              // -------- the widening arithmetic group (family 14): SEW=32
              // only at the unit (2*SEW = ELEN), destination 2*SEW / EMUL
              // 2*LMUL (VOPC_VFPWIDE). 110000/110010 are the narrow-source
              // add/sub (vs2 narrow), 110100/110110 the .w forms (vs2 already
              // wide), 111000 the multiply; each in its .vv and .vf shape.
              6'b110000: begin vec_family_c = VECFP_WIDEARITH; vec_op_c = 4'd0;
                               vec_class_c = VOPC_VFPWIDE; vec_legal_c = 1'b1; end  // vfwadd.vv/vf
              6'b110010: begin vec_family_c = VECFP_WIDEARITH; vec_op_c = 4'd1;
                               vec_class_c = VOPC_VFPWIDE; vec_legal_c = 1'b1; end  // vfwsub.vv/vf
              6'b110100: begin vec_family_c = VECFP_WIDEARITH; vec_op_c = 4'd3;
                               vec_class_c = VOPC_VFPWIDE; vec_legal_c = 1'b1; end  // vfwadd.wv/wf
              6'b110110: begin vec_family_c = VECFP_WIDEARITH; vec_op_c = 4'd4;
                               vec_class_c = VOPC_VFPWIDE; vec_legal_c = 1'b1; end  // vfwsub.wv/wf
              6'b111000: begin vec_family_c = VECFP_WIDEARITH; vec_op_c = 4'd2;
                               vec_class_c = VOPC_VFPWIDE; vec_legal_c = 1'b1; end  // vfwmul.vv/vf
              // -------- the widening fused accumulate group (family 12):
              // 111100..111111, ops 0..3, .vv and .vf, destination 2*SEW.
              6'b111100: begin vec_family_c = VECFP_WIDEFMA; vec_op_c = 4'd0;
                               vec_class_c = VOPC_VFPWIDE; vec_legal_c = 1'b1; end  // vfwmacc
              6'b111101: begin vec_family_c = VECFP_WIDEFMA; vec_op_c = 4'd1;
                               vec_class_c = VOPC_VFPWIDE; vec_legal_c = 1'b1; end  // vfwnmacc
              6'b111110: begin vec_family_c = VECFP_WIDEFMA; vec_op_c = 4'd2;
                               vec_class_c = VOPC_VFPWIDE; vec_legal_c = 1'b1; end  // vfwmsac
              6'b111111: begin vec_family_c = VECFP_WIDEFMA; vec_op_c = 4'd3;
                               vec_class_c = VOPC_VFPWIDE; vec_legal_c = 1'b1; end  // vfwnmsac
              // -------- the unary group (funct6 0x13): the vs1 field names the
              // operation, so only the .vv form exists -- the OPFVF encodings
              // of this funct6 are reserved. Reserved selectors stay illegal.
              6'b010011: if (vec_f3_c == 3'b001) begin
                case (vec_vs1_c)
                  5'h00: begin vec_family_c = VECFP_SQRT; vec_op_c = 4'd0; vec_legal_c = 1'b1; end  // vfsqrt.v
                  5'h04: begin vec_family_c = VECFP_MISC; vec_op_c = 4'd6; vec_legal_c = 1'b1; end  // vfrsqrt7.v
                  5'h05: begin vec_family_c = VECFP_MISC; vec_op_c = 4'd5; vec_legal_c = 1'b1; end  // vfrec7.v
                  5'h10: begin vec_family_c = VECFP_MISC; vec_op_c = 4'd0; vec_legal_c = 1'b1; end  // vfclass.v
                  default: ;   // reserved selector: the whole encoding stays illegal
                endcase
              end
              // -------- merge and splat (funct6 0x17, OPFVF only). The two
              // share the encoding: vfmerge.vfm is the masked form (vm = 0,
              // the v0.t form) and vfmv.v.f is vm = 1 with vs2 = v0. Both
              // take the FP scalar f[rs1]. The OPFVV encodings of this
              // funct6 are reserved, as is vm = 1 with vs2 != 0.
              6'b010111: begin
                if (vec_f3_c == 3'b101) begin
                  if (!fetch_out_bits[25]) begin
                    vec_family_c = VECFP_MISC; vec_op_c = 4'd1; vec_legal_c = 1'b1;  // vfmerge.vfm
                  end else if (vec_vs2_c == 5'd0) begin
                    vec_family_c = VECFP_MISC; vec_op_c = 4'd2; vec_legal_c = 1'b1;  // vfmv.v.f
                  end
                end
              end
              // -------- the scalar moves (funct6 0x10): always vm=1, one
              // register in, one register (or f register) out, independent of
              // LMUL. vfmv.f.s is OPFVV with rs1 = 0 and names f[rd]; vfmv.s.f
              // is OPFVF with vs2 = 0 and reads f[rs1]. Any other field
              // pattern in this funct6 is reserved.
              6'b010000: if (fetch_out_bits[25]) begin
                if ((vec_f3_c == 3'b001) && (vec_vs1_c == 5'd0)) begin
                  vec_family_c = VECFP_MISC; vec_op_c = 4'd4; vec_legal_c = 1'b1;  // vfmv.f.s
                  vec_class_c  = VOPC_VSPECIAL;
                end else if ((vec_f3_c == 3'b101) && (vec_vs2_c == 5'd0)) begin
                  vec_family_c = VECFP_MISC; vec_op_c = 4'd3; vec_legal_c = 1'b1;  // vfmv.s.f
                  vec_class_c  = VOPC_VSPECIAL;
                end
              end
              default: ;
            endcase
          end
        end
        mosaic_pkg::OP_LOAD_FP: begin
          // RVV 1.0 §7 vector load decode: nf[31:29], mew[28], mop[27:26],
          // vm[25], lumop/rs2/vs2[24:20], rs1[19:15], width[14:12], vd[11:7].
          // mew==1, reserved lumop values, illegal nf/vm/width/alignment, and
          // unsupported forms leave vec_legal_c==0 and trap mcause=2 cleanly.
          // funct3 001/010/011 belong to scalar FP loads below.
          if (!vec_lsu_mew_c && vec_lsu_width_ok_c) begin
            vec_kind_c    = 3'd2;
            vec_class_c   = 5'd13;  // VOP_VLOAD
            vec_lsu_we_c  = 1'b0;
            vec_mask_en_c = !fetch_out_bits[25];
            vec_nf_c      = {1'b0, vec_lsu_nf_enc_c} + 4'd1;
            case (vec_lsu_mop_c)
              2'b00: begin
                // Unit-stride: lumop = insn[24:20]
                case (vec_vs2_c)
                  5'b00000: begin
                    // vle<eew>.v (nf=0) / vlseg<nf>e<eew>.v (nf=1..7)
                    vec_lsu_mode_c = (vec_lsu_nf_enc_c == 3'd0) ? 4'd0 : 4'd3;
                    vec_eew_sew_c  = vec_lsu_width_l2_c;
                    vec_legal_c    = 1'b1;
                  end
                  5'b01011: begin
                    // vlm.v: ONLY legal with nf==0, vm==1, width==000 (e8)
                    if ((vec_lsu_nf_enc_c == 3'd0) && fetch_out_bits[25] &&
                        (vec_f3_c == 3'b000)) begin
                      vec_lsu_mode_c = 4'd7;  // LM_MASK
                      vec_eew_sew_c  = 3'd3;
                      vec_mask_en_c  = 1'b0;
                      vec_nf_c       = 4'd1;
                      vec_legal_c    = 1'b1;
                    end
                  end
                  5'b01000: begin
                    // vl<1,2,4,8>re<8,16,32,64>.v: vm==1, nf in {0,1,3,7}, vd aligned, vtype-free
                    if (fetch_out_bits[25] &&
                        ((vec_lsu_nf_enc_c == 3'd0) || (vec_lsu_nf_enc_c == 3'd1) ||
                         (vec_lsu_nf_enc_c == 3'd3) || (vec_lsu_nf_enc_c == 3'd7)) &&
                        ((vec_vd_c & {2'b00, vec_lsu_nf_enc_c}) == 5'd0)) begin
                      vec_class_c    = 5'd15; // VOP_VWHOLE (ignores vtype.vill & vl)
                      vec_lsu_mode_c = 4'd6;  // LM_WHOLE
                      vec_eew_sew_c  = vec_lsu_width_l2_c;
                      vec_mask_en_c  = 1'b0;
                      vec_legal_c    = 1'b1;
                    end
                  end
                  5'b10000: begin
                    // vle<eew>ff.v (unit-stride fault-only-first load, nf==0)
                    if (vec_lsu_nf_enc_c == 3'd0) begin
                      vec_lsu_mode_c = 4'd0;  // LM_UNIT
                      vec_lsu_fof_c  = 1'b1;
                      vec_eew_sew_c  = vec_lsu_width_l2_c;
                      vec_legal_c    = 1'b1;
                    end
                  end
                  default: ; // All reserved lumop encodings trap mcause=2
                endcase
              end
              2'b10: begin
                // Constant-strided: vlse<eew>.v (nf=0) / vlsseg<nf>e<eew>.v (nf=1..7)
                vec_lsu_mode_c = (vec_lsu_nf_enc_c == 3'd0) ? 4'd1 : 4'd4;
                vec_eew_sew_c  = vec_lsu_width_l2_c;
                vec_legal_c    = 1'b1;
              end
              2'b01: begin
                // Indexed-unordered: vluxei<eew>.v / vluxseg<nf>ei<eew>.v
                vec_lsu_mode_c    = (vec_lsu_nf_enc_c == 3'd0) ? 4'd2 : 4'd5;
                vec_lsu_ordered_c = 1'b0;
                vec_idx_sew_c     = vec_lsu_width_l2_c;
                vec_eew_sew_c     = 3'd0;  // Data EEW comes from vtype.SEW
                vec_legal_c       = 1'b1;
              end
              2'b11: begin
                // Indexed-ordered: vloxei<eew>.v / vloxseg<nf>ei<eew>.v
                vec_lsu_mode_c    = (vec_lsu_nf_enc_c == 3'd0) ? 4'd2 : 4'd5;
                vec_lsu_ordered_c = 1'b1;
                vec_idx_sew_c     = vec_lsu_width_l2_c;
                vec_eew_sew_c     = 3'd0;  // Data EEW comes from vtype.SEW
                vec_legal_c       = 1'b1;
              end
              default: ;
            endcase
          end
        end
        mosaic_pkg::OP_STORE_FP: begin
          // RVV 1.0 §7 vector store decode: exact symmetry with OP_LOAD_FP,
          // except sumop==10000 is reserved (no fault-only-first store) and
          // vs<nf>r.v requires width==000 (e8) per RVV 1.0 §7.9.
          if (!vec_lsu_mew_c && vec_lsu_width_ok_c) begin
            vec_kind_c    = 3'd3;
            vec_class_c   = 5'd14;  // VOP_VSTORE
            vec_lsu_we_c  = 1'b1;
            vec_mask_en_c = !fetch_out_bits[25];
            vec_nf_c      = {1'b0, vec_lsu_nf_enc_c} + 4'd1;
            case (vec_lsu_mop_c)
              2'b00: begin
                // Unit-stride: sumop = insn[24:20]
                case (vec_vs2_c)
                  5'b00000: begin
                    // vse<eew>.v (nf=0) / vsseg<nf>e<eew>.v (nf=1..7)
                    vec_lsu_mode_c = (vec_lsu_nf_enc_c == 3'd0) ? 4'd0 : 4'd3;
                    vec_eew_sew_c  = vec_lsu_width_l2_c;
                    vec_legal_c    = 1'b1;
                  end
                  5'b01011: begin
                    // vsm.v: ONLY legal with nf==0, vm==1, width==000 (e8)
                    if ((vec_lsu_nf_enc_c == 3'd0) && fetch_out_bits[25] &&
                        (vec_f3_c == 3'b000)) begin
`ifdef MOSAIC_VEC_MUTANT_BAD_VSM_LEN
                      // NEGATIVE CONTROL: forces LM_UNIT on vsm.v (reproduces
                      // the P0 16B-vs-2B overwrite bug); proved KILLED by
                      // tb_w24_rvv_lsu_mask_and_v10.
                      vec_lsu_mode_c = 4'd0;
`else
                      vec_lsu_mode_c = 4'd7;  // LM_MASK (evl = ceil(vl/8))
`endif
                      vec_eew_sew_c  = 3'd3;
                      vec_mask_en_c  = 1'b0;
                      vec_nf_c       = 4'd1;
                      vec_legal_c    = 1'b1;
                    end
                  end
                  5'b01000: begin
                    // vs<1,2,4,8>r.v: vm==1, width==000 (e8), nf in {0,1,3,7}, vs3 aligned, vtype-free
                    if (fetch_out_bits[25] && (vec_f3_c == 3'b000) &&
                        ((vec_lsu_nf_enc_c == 3'd0) || (vec_lsu_nf_enc_c == 3'd1) ||
                         (vec_lsu_nf_enc_c == 3'd3) || (vec_lsu_nf_enc_c == 3'd7)) &&
                        ((vec_vd_c & {2'b00, vec_lsu_nf_enc_c}) == 5'd0)) begin
                      vec_class_c    = 5'd15; // VOP_VWHOLE (ignores vtype.vill & vl)
                      vec_lsu_mode_c = 4'd6;  // LM_WHOLE
                      vec_eew_sew_c  = 3'd3;
                      vec_mask_en_c  = 1'b0;
                      vec_legal_c    = 1'b1;
                    end
                  end
                  default: ; // Includes sumop==10000 and all reserved encodings -> trap mcause=2
                endcase
              end
              2'b10: begin
                // Constant-strided: vsse<eew>.v (nf=0) / vssseg<nf>e<eew>.v (nf=1..7)
                vec_lsu_mode_c = (vec_lsu_nf_enc_c == 3'd0) ? 4'd1 : 4'd4;
                vec_eew_sew_c  = vec_lsu_width_l2_c;
                vec_legal_c    = 1'b1;
              end
              2'b01: begin
                // Indexed-unordered: vsuxei<eew>.v / vsuxseg<nf>ei<eew>.v
                vec_lsu_mode_c    = (vec_lsu_nf_enc_c == 3'd0) ? 4'd2 : 4'd5;
                vec_lsu_ordered_c = 1'b0;
                vec_idx_sew_c     = vec_lsu_width_l2_c;
                vec_eew_sew_c     = 3'd0;  // Data EEW comes from vtype.SEW
                vec_legal_c       = 1'b1;
              end
              2'b11: begin
                // Indexed-ordered: vsoxei<eew>.v / vsoxseg<nf>ei<eew>.v
                vec_lsu_mode_c    = (vec_lsu_nf_enc_c == 3'd0) ? 4'd2 : 4'd5;
                vec_lsu_ordered_c = 1'b1;
                vec_idx_sew_c     = vec_lsu_width_l2_c;
                vec_eew_sew_c     = 3'd0;  // Data EEW comes from vtype.SEW
                vec_legal_c       = 1'b1;
              end
              default: ;
            endcase
          end
        end
        7'b1110111: begin
          // Wave 22: Ratified RISC-V Vector Cryptography (`Zvkng` / `Zvksg`, OP-P 0x77)
          // Unmasked (`vm == 1`, `funct3 == 010`) mapped to `mosaic_vec_crypto` (family 17).
          if (ENABLE_W22_CSRS && (vec_f3_c == 3'b010) && fetch_out_bits[25]) begin
            vec_kind_c    = 3'd1;
            vec_class_c   = 5'd0;
            vec_mask_en_c = 1'b0;
            vec_family_c  = 5'd17;
            case (vec_f6_c)
              6'b101000: begin // .vv unary / AES / SM4 / GCM multiply
                vec_form_c = 2'd0;
                case (vec_vs1_c)
                  5'b00000: begin vec_op_c = 4'd11; vec_legal_c = 1'b1; end // vaesdm.vv
                  5'b00001: begin vec_op_c = 4'd4;  vec_legal_c = 1'b1; end // vaesdf.vv
                  5'b00010: begin vec_op_c = 4'd10; vec_legal_c = 1'b1; end // vaesem.vv
                  5'b00011: begin vec_op_c = 4'd3;  vec_legal_c = 1'b1; end // vaesef.vv
                  5'b10000: begin vec_op_c = 4'd8;  vec_legal_c = 1'b1; end // vsm4r.vv
                  5'b10001: begin vec_op_c = 4'd13; vec_legal_c = 1'b1; end // vgmul.vv
                  default: ;
                endcase
              end
              6'b101001: begin // .vs scalar-element-group AES / SM4
                vec_form_c = 2'd1;
                case (vec_vs1_c)
                  5'b00000: begin vec_op_c = 4'd11; vec_legal_c = 1'b1; end // vaesdm.vs
                  5'b00001: begin vec_op_c = 4'd4;  vec_legal_c = 1'b1; end // vaesdf.vs
                  5'b00010: begin vec_op_c = 4'd10; vec_legal_c = 1'b1; end // vaesem.vs
                  5'b00011: begin vec_op_c = 4'd3;  vec_legal_c = 1'b1; end // vaesef.vs
                  5'b00111: begin vec_op_c = 4'd15; vec_legal_c = 1'b1; end // vaesz.vs
                  5'b10000: begin vec_op_c = 4'd8;  vec_legal_c = 1'b1; end // vsm4r.vs
                  default: ;
                endcase
              end
              6'b100010: begin // vaeskf1.vi
                vec_form_c  = 2'd2;
                vec_op_c    = 4'd5;
                vec_imm_c   = {59'd0, fetch_out_bits[19:15]};
                vec_legal_c = 1'b1;
              end
              6'b101010: begin // vaeskf2.vi
                vec_form_c  = 2'd2;
                vec_op_c    = 4'd12;
                vec_imm_c   = {59'd0, fetch_out_bits[19:15]};
                vec_legal_c = 1'b1;
              end
              6'b101011: begin // vsm3c.vi
                vec_form_c  = 2'd2;
                vec_op_c    = 4'd9;
                vec_imm_c   = {59'd0, fetch_out_bits[19:15]};
                vec_legal_c = 1'b1;
              end
              6'b101100: begin vec_form_c = 2'd0; vec_op_c = 4'd2;  vec_legal_c = 1'b1; end // vghsh.vv
              6'b101101: begin vec_form_c = 2'd0; vec_op_c = 4'd7;  vec_legal_c = 1'b1; end // vsha2ms.vv
              6'b101110: begin vec_form_c = 2'd0; vec_op_c = 4'd6;  vec_legal_c = 1'b1; end // vsha2ch.vv
              6'b101111: begin vec_form_c = 2'd0; vec_op_c = 4'd14; vec_legal_c = 1'b1; end // vsha2cl.vv
              default: ;
            endcase
          end
        end
        default: ;
      endcase
      // A reserved or unsupported OP-V encoding does not fall to the front
      // end's undecoded stop: the full standard core raises a precise
      // illegal-instruction trap for it. The word decodes as a vector macro
      // whose family no unit implements, so the engine refuses it during
      // launch resolution -- no VRF write, no memory request, no FPU request,
      // no flag -- and the trap is taken at the ROB head with the
      // instruction's own PC. The scalar FP load/store widths (funct3 010/011
      // on OP-LOAD-FP/OP-STORE-FP) are excluded: they belong to the FP arms
      // of the control decode below.
      if (!vec_legal_c &&
          ((fetch_out_bits[6:0] == mosaic_pkg::OP_V) ||
           (((fetch_out_bits[6:0] == mosaic_pkg::OP_LOAD_FP) ||
             (fetch_out_bits[6:0] == mosaic_pkg::OP_STORE_FP)) &&
            ((vec_f3_c == 3'b000) || (vec_f3_c == 3'b101) ||
             (vec_f3_c == 3'b110) || (vec_f3_c == 3'b111))))) begin
        vec_legal_c   = 1'b1;
        vec_kind_c    = 3'd4;
        vec_family_c  = 5'd31;   // no such family in mosaic_vec_fp's NFAM table
        vec_class_c   = VOPC_VFP;
        vec_form_c    = 2'd0;
        vec_mask_en_c = 1'b0;
      end
    end
  end

  // ------------------------------------------------------- Zicond decode (I-093)
  // czero.eqz/czero.nez (funct7 0000111, funct3 101/111 on OP) are recognised
  // here rather than in mosaic_decoder for exactly the reason WFI, SRET,
  // SFENCE.VMA, AMO, OP-FP and OP-V are: CASE=decode.rv64im_reserved owns the
  // decoder's reserved-encoding enumeration and pins every OP funct7 outside
  // {0000000, 0100000, 0000001} illegal for all funct3, so teaching the decoder
  // would falsify that case's reference model. The integration recognises the
  // two encodings it builds from the raw word, per decode lane, and leaves the
  // decoder's illegal set exactly as its owner asserts it.
  //
  // The operation is a normal dispatched ALU uop (uses_alu / alu_op), so it
  // flows through rename, issue, the cluster ALU, writeback and retire like any
  // other single-register-write instruction; `reg_write` carries the x0 discard
  // rule the way every other decode arm states it, so `czero.* x0, ...` is
  // handled by the machine's existing hardwired-zero path.
  // The funct3 equality is *inside* the predicate, not a later selection: a
  // funct7 0000111 match with any funct3 other than 101/111 (000..100, 110)
  // leaves `zicond_legal_c` low, so the decoder's illegal result stands and the
  // macro is refused rather than silently executed as eqz or nez. The case
  // core.zicond_program drives each of those six reserved funct3 values and
  // requires the illegal refusal.
  logic zicond_legal_c;
  logic zicond_nez_c;
`ifdef MOSAIC_CORE_MUTANT_ZICOND_FUNCT3
  // NEGATIVE CONTROL (I-093): the recognition drops the funct3 test, so a
  // funct7 0000111 match alone is treated as Zicond and a reserved funct3
  // executes as czero.eqz instead of being refused. CASE=core.zicond_program's
  // reserved-funct3 phases name the check it breaks.
  assign zicond_legal_c = (fetch_out_bits[6:0] == mosaic_pkg::OP_MUL_DIV) &&
                          (fetch_out_bits[31:25] == 7'b0000111);
`else
  assign zicond_legal_c = (fetch_out_bits[6:0] == mosaic_pkg::OP_MUL_DIV) &&
                          (fetch_out_bits[31:25] == 7'b0000111) &&
                          ((fetch_out_bits[14:12] == 3'b101) ||
                           (fetch_out_bits[14:12] == 3'b111));
`endif
  assign zicond_nez_c   = (fetch_out_bits[14:12] == 3'b111);

  // ------------------------------------------- I-093 scalar decode overlay
  // The RVA23 mandatory scalar groups the p1 profile needs but RV64IM does not
  // contain: B (Zba/Zbb/Zbs), Zimop/Zcmop, Zawrs, and the Zihintpause /
  // Zihintntl HINTs. They are recognised here rather than in mosaic_decoder for
  // exactly the reason Zicond, WFI, SRET, SFENCE.VMA, AMO, OP-FP and OP-V are:
  // CASE=decode.rv64im_reserved owns the decoder's reserved-encoding
  // enumeration, and every one of these encodings sits inside a class that case
  // pins illegal *in the decoder*. The integration recognises the exact
  // encodings it builds from the raw word and leaves the decoder's illegal set
  // exactly as its owner asserts it.
  //
  // Every encoding below was confirmed against riscv-opcodes (`rv_zba`,
  // `rv64_zba`, `rv_zbb`, `rv64_zbb`, `rv_zbs`, `rv64_zbs`, `rv_zihintntl`,
  // `rv_zimop`, `rv_zcmop`, `rv_zawrs`) and against the ratified extension text
  // in the RISC-V ISA manual (Zba/Zbb/Zbs v1.0.0, Zimop, Zcmop, Zawrs,
  // Zihintpause, Zihintntl), not from memory. The B operation encodings and the
  // MOP/WRS/HINT patterns are stated field by field so a reserved neighbour
  // falls out of the pattern rather than through it.
  //
  // The rule the whole block rests on: each arm is entered only by an exact
  // match, and every encoding that does not match leaves `dbuf_ctl_new` at
  // `dec_ctl_comb` -- which is the decoder's illegal constant for all of these
  // classes. A reserved neighbour therefore traps; it is never silently
  // executed as the nearest defined operation.

  // The bit fields the arms below read. Named once so an edit cannot read one
  // slice for one group and a different slice for another.
  logic [6:0]  bop_f7_c;
  logic [5:0]  bop_f6_c;
  logic [2:0]  bop_f3_c;
  logic [4:0]  bop_rs2_c;
  logic [6:0]  bop_op_c;
  assign bop_f7_c  = fetch_out_bits[31:25];
  assign bop_f6_c  = fetch_out_bits[31:26];
  assign bop_f3_c  = fetch_out_bits[14:12];
  assign bop_rs2_c = fetch_out_bits[24:20];
  assign bop_op_c  = fetch_out_bits[6:0];

  // B (Zba/Zbb/Zbs). One predicate with the operation it selected, the source
  // slots it uses, and the immediate it carries (the shift-immediate forms put
  // the 6-bit shamt in the immediate, which the machine's operand fold places
  // in the ALU's second slot -- see mosaic_dispatch's `alu_b` rule).
  logic                b_legal_c;
  mosaic_pkg::alu_op_e b_alu_c;
  logic                b_rs2_c;      // the second source is a register
  logic                b_imm_c;      // ... otherwise the immediate is the shamt
  logic [63:0]         b_immval_c;

  always_comb begin
    b_legal_c  = 1'b0;
    b_alu_c    = mosaic_pkg::ALU_ADD;
    b_rs2_c    = 1'b0;
    b_imm_c    = 1'b0;
    b_immval_c = 64'd0;
    if (bop_op_c == mosaic_pkg::OP_MUL_DIV) begin
      // R-type B operations all live on OP (0110011).
      case (bop_f7_c)
        7'b0010000: begin                                   // Zba sh1add/sh2add/sh3add
          b_rs2_c = 1'b1;
          case (bop_f3_c)
            3'b010: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_SH1ADD; end
            3'b100: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_SH2ADD; end
            3'b110: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_SH3ADD; end
            default: ;
          endcase
        end
        7'b0100000: begin                                   // Zbb andn/orn/xnor
          b_rs2_c = 1'b1;
          case (bop_f3_c)
            3'b111: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_ANDN; end
            3'b110: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_ORN;  end
            3'b100: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_XNOR; end
            default: ;
          endcase
        end
        7'b0000101: begin                                   // Zbb min/minu/max/maxu
          b_rs2_c = 1'b1;
          case (bop_f3_c)
            3'b100: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_MIN;  end
            3'b101: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_MINU; end
            3'b110: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_MAX;  end
            3'b111: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_MAXU; end
            default: ;
          endcase
        end
        7'b0110000: begin                                   // Zbb register rotates
          b_rs2_c = 1'b1;
          case (bop_f3_c)
            3'b001: begin
              b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_ROL;
`ifdef MOSAIC_CORE_MUTANT_ROL_UNARY_ALIAS
              if (bop_rs2_c == '0) begin
                b_alu_c = mosaic_pkg::ALU_CLZ; b_rs2_c = 1'b0;
              end
`endif
            end
            3'b101: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_ROR; b_rs2_c = 1'b1; end
            default: ;
          endcase
        end
        7'b0010100: begin                                   // Zbs bset
          if (bop_f3_c == 3'b001) begin
            b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_BSET; b_rs2_c = 1'b1;
          end
        end
        7'b0100100: begin                                   // Zbs bclr/bext
          b_rs2_c = 1'b1;
          if (bop_f3_c == 3'b001)      begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_BCLR; end
          else if (bop_f3_c == 3'b101) begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_BEXT; end
        end
        7'b0110100: begin                                   // Zbs binv
          if (bop_f3_c == 3'b001) begin
            b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_BINV; b_rs2_c = 1'b1;
          end
        end
        default: ;
      endcase
    end else if (bop_op_c == mosaic_pkg::OP_IMM) begin
      // Immediate B operations live on OP-IMM (0010011); their 6-bit shamt is
      // insn[25:20] and is zero-extended into the immediate, so shamt=63 is a
      // legal bit-63 index and is never confused with a reserved selector.
      case (bop_f6_c)
        6'b011000: begin                                    // Zbb rori
          if (bop_f3_c == 3'b101) begin
            b_legal_c  = 1'b1; b_alu_c = mosaic_pkg::ALU_RORI; b_imm_c = 1'b1;
            b_immval_c = {58'd0, fetch_out_bits[25:20]};
          end
          if (bop_f3_c == 3'b001) begin
            case (fetch_out_bits[25:20])
              6'd0: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_CLZ; end
              6'd1: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_CTZ; end
              6'd2: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_CPOP; end
              6'd4: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_SEXT_B; end
              6'd5: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_SEXT_H; end
              default: ;
            endcase
          end
        end
        6'b001010: begin                                    // Zbs bseti
          if (bop_f3_c == 3'b001) begin
            b_legal_c  = 1'b1; b_alu_c = mosaic_pkg::ALU_BSETI; b_imm_c = 1'b1;
            b_immval_c = {58'd0, fetch_out_bits[25:20]};
          end
`ifdef MOSAIC_CORE_MUTANT_ORCB_RS2_IGNORED
          if (bop_f3_c == 3'b101) begin
`else
          if ((bop_f3_c == 3'b101) && (fetch_out_bits[25:20] == 6'd7)) begin
`endif
            b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_ORC_B;
          end
        end
        6'b010010: begin                                    // Zbs bclri/bexti
          if (bop_f3_c == 3'b001) begin
            b_legal_c  = 1'b1; b_alu_c = mosaic_pkg::ALU_BCLRI; b_imm_c = 1'b1;
            b_immval_c = {58'd0, fetch_out_bits[25:20]};
          end else if (bop_f3_c == 3'b101) begin
            b_legal_c  = 1'b1; b_alu_c = mosaic_pkg::ALU_BEXTI; b_imm_c = 1'b1;
            b_immval_c = {58'd0, fetch_out_bits[25:20]};
          end
        end
        6'b011010: begin                                    // Zbs binvi, Zbb rev8
          if (bop_f3_c == 3'b001) begin
            b_legal_c  = 1'b1; b_alu_c = mosaic_pkg::ALU_BINVI; b_imm_c = 1'b1;
            b_immval_c = {58'd0, fetch_out_bits[25:20]};
          end else if ((bop_f3_c == 3'b101) &&
                       (fetch_out_bits[31:20] == 12'h6B8)) begin
            b_legal_c  = 1'b1; b_alu_c = mosaic_pkg::ALU_REV8;
          end
        end
        default: ;
      endcase
    end else if (bop_op_c == mosaic_pkg::OP_32) begin
      b_rs2_c = 1'b1;
      case (bop_f7_c)
        7'b0000100: begin
          if (bop_f3_c == 3'b000) begin
            b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_ADD_UW;
          end else if ((bop_f3_c == 3'b100) && (bop_rs2_c == '0)) begin
            b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_ZEXT_H; b_rs2_c = 1'b0;
          end
        end
        7'b0010000: begin
          case (bop_f3_c)
            3'b010: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_SH1ADD_UW; end
            3'b100: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_SH2ADD_UW; end
            3'b110: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_SH3ADD_UW; end
            default: ;
          endcase
        end
        7'b0110000: begin
          case (bop_f3_c)
            3'b001: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_ROLW; end
            3'b101: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_RORW; end
            default: ;
          endcase
        end
        default: ;
      endcase
    end else if (bop_op_c == mosaic_pkg::OP_IMM_32) begin
      if ((bop_f6_c == 6'b000010) && (bop_f3_c == 3'b001)) begin   // Zba slli.uw
        b_legal_c  = 1'b1; b_alu_c = mosaic_pkg::ALU_SLLI_UW; b_imm_c = 1'b1;
        b_immval_c = {58'd0, fetch_out_bits[25:20]};
      end
`ifdef MOSAIC_CORE_MUTANT_RORIW_BIT5_LEGAL
      if (bop_f6_c == 6'b011000) begin
`else
      if (bop_f7_c == 7'b0110000) begin
`endif
        if (bop_f3_c == 3'b101) begin
          b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_RORIW; b_imm_c = 1'b1;
          b_immval_c = {59'd0, fetch_out_bits[24:20]};
        end else if (bop_f3_c == 3'b001) begin
          case (bop_rs2_c)
            5'd0: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_CLZW; end
            5'd1: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_CTZW; end
            5'd2: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_CPOPW; end
            default: ;
          endcase
        end
      end
    end
  end

  // Zimop (MOP.R.N / MOP.RR.N) and Zawrs (wrs.nto / wrs.sto) share the SYSTEM
  // major opcode but sit on DIFFERENT funct3 slots: a MOP is funct3 100 with
  // bit31 set, while the ratified WRS encodings are funct3 000 --
  // wrs.nto = 0x00D00073 and wrs.sto = 0x01D00073 (funct12 0x00D / 0x01D,
  // rs1 = rd = 0). They are kept apart from the Zbs/B predicates above because
  // they are in a different major opcode, and from each other because a MOP
  // always has bit31 set while a WRS never does. A SYSTEM funct3-100 word
  // without bit31 (or with reserved MOP sub-fields) and a SYSTEM funct3-000
  // word that is not one of the two WRS encodings stay refused.
  // Wave 22: Zicfiss shadow-stack encodings (MOP.RR.7 SSPUSH, MOP.R.28 SSPOPCHK/SSRDP,
  // and OP_AMO SSAMOSWAP.D). Decoded structurally as ROB-head system macros; when
  // active privilege `xenvcfg.SSE == 0`, SSPUSH/SSPOPCHK/SSRDP cleanly execute as
  // Zimop zero-writing no-ops while SSAMOSWAP.D raises illegal instruction.
  logic cfi_sspush_c, cfi_sspopchk_c, cfi_ssrdp_c, cfi_ssamoswap_c;
  assign cfi_sspush_c = ENABLE_W22_CSRS && !fetch_insn16 &&
                        (bop_op_c == mosaic_pkg::OP_SYSTEM) && (bop_f3_c == 3'b100) &&
                        (bop_f7_c == 7'b1100111) && (fetch_out_bits[19:15] == 5'd0) &&
                        (fetch_out_bits[11:7] == 5'd0) &&
                        ((fetch_out_bits[24:20] == 5'd1) || (fetch_out_bits[24:20] == 5'd5));
  assign cfi_sspopchk_c = ENABLE_W22_CSRS && !fetch_insn16 &&
                          (bop_op_c == mosaic_pkg::OP_SYSTEM) && (bop_f3_c == 3'b100) &&
                          (fetch_out_bits[31:20] == 12'hCDC) && (fetch_out_bits[11:7] == 5'd0) &&
                          ((fetch_out_bits[19:15] == 5'd1) || (fetch_out_bits[19:15] == 5'd5));
  assign cfi_ssrdp_c = ENABLE_W22_CSRS && !fetch_insn16 &&
                       (bop_op_c == mosaic_pkg::OP_SYSTEM) && (bop_f3_c == 3'b100) &&
                       (fetch_out_bits[31:20] == 12'hCDC) && (fetch_out_bits[19:15] == 5'd0) &&
                       (fetch_out_bits[11:7] != 5'd0);
  assign cfi_ssamoswap_c = ENABLE_W22_CSRS && !fetch_insn16 &&
                           (bop_op_c == mosaic_pkg::OP_AMO) && (bop_f3_c == 3'b011) &&
                           (fetch_out_bits[31:27] == 5'b01001);

  localparam logic [11:0] WRS_NTO_F12 = 12'h00D;
  localparam logic [11:0] WRS_STO_F12 = 12'h01D;
  logic mop_c;
  logic wrs_c;
`ifdef MOSAIC_CORE_MUTANT_MOP_RESERVED_LEGAL
  // NEGATIVE CONTROL (I-093): the MOP pattern check is dropped, so any SYSTEM
  // funct3-100 word with bit31 set and bits29:28 clear is executed as a MOP
  // (writing zero) instead of the reserved sub-encodings being refused.
  // CASE=core.zimop_program's reserved phase names the check it breaks.
  assign mop_c = (bop_op_c == mosaic_pkg::OP_SYSTEM) && (bop_f3_c == 3'b100) &&
                 fetch_out_bits[31] && (fetch_out_bits[29:28] == 2'b00);
`else
  // MOP.R.N: bit31=1, bits29:28=00, bits25:22=0111. MOP.RR.N: bit31=1,
  // bits29:28=00, bit25=1. Together those are exactly the 40 encodings the
  // Zimop extension defines; anything else on this funct3 is reserved.
  assign mop_c = (bop_op_c == mosaic_pkg::OP_SYSTEM) && (bop_f3_c == 3'b100) &&
                 fetch_out_bits[31] && (fetch_out_bits[29:28] == 2'b00) &&
                 ((fetch_out_bits[25] && 1'b1) ||
                  ((!fetch_out_bits[25]) && (fetch_out_bits[24:22] == 3'b111)));
`endif
`ifdef MOSAIC_CORE_MUTANT_WRS_RESERVED_LEGAL
  // NEGATIVE CONTROL (I-093): the rs1/rd-all-zero requirement is dropped, so a
  // reserved WRS encoding executes instead of being refused.
  // CASE=core.zawrs_program's reserved phase names the check it breaks.
  assign wrs_c = (bop_op_c == mosaic_pkg::OP_SYSTEM) && (bop_f3_c == 3'b000) &&
                 ((fetch_out_bits[31:20] == WRS_NTO_F12) ||
                  (fetch_out_bits[31:20] == WRS_STO_F12));
`else
  assign wrs_c = (bop_op_c == mosaic_pkg::OP_SYSTEM) && (bop_f3_c == 3'b000) &&
                 ((fetch_out_bits[31:20] == WRS_NTO_F12) ||
                  (fetch_out_bits[31:20] == WRS_STO_F12)) &&
                 (fetch_out_bits[19:15] == 5'd0) && (fetch_out_bits[11:7] == 5'd0);
`endif

  // Zihintpause is `fence pred=W, succ=0, fm=0, rd=x0, rs1=x0` and Zihintntl is
  // the four `add x0, x0, x2..x5` HINTs (p1/pall/s1/all in the ratified
  // naming). Both are HINTs: they must execute (they must not trap) and must
  // have no architectural effect. Recognising them here and decoding them as a
  // no-op that reads no register separates HINT semantics from an unsupported
  // encoding, which is the plan's explicit requirement. The pause word is
  // matched exactly; the NTL predicate matches `add` with rd=rs1=x0 and
  // rs2 in {2,3,4,5}, so the neighbouring real `add rd, x0, x2` with rd != x0
  // is NOT a hint and still writes its destination.
  localparam logic [31:0] PAUSE_WORD = 32'h0100_000F;
  logic hint_c;
  logic ntl_c;
  assign ntl_c = (bop_op_c == mosaic_pkg::OP_MUL_DIV) && (bop_f7_c == 7'b0000000) &&
                 (bop_f3_c == 3'b000) && (fetch_out_bits[19:15] == 5'd0) &&
                 (fetch_out_bits[11:7] == 5'd0) &&
                 (bop_rs2_c >= 5'd2) && (bop_rs2_c <= 5'd5);
`ifdef MOSAIC_CORE_MUTANT_HINT_RD_IGNORED
  // NEGATIVE CONTROL (I-093): the NTL recognition drops the rd = x0 test, so
  // `add x5, x0, x2` -- a real add, not a HINT -- is executed as a no-op and
  // never writes x5. CASE=core.zihint_program's neighbouring-real-add check
  // names the check it breaks.
  assign hint_c = (fetch_out_bits == PAUSE_WORD) ||
                  ((bop_op_c == mosaic_pkg::OP_MUL_DIV) && (bop_f7_c == 7'b0000000) &&
                   (bop_f3_c == 3'b000) && (fetch_out_bits[19:15] == 5'd0) &&
                   (bop_rs2_c >= 5'd2) && (bop_rs2_c <= 5'd5));
`else
  assign hint_c = (fetch_out_bits == PAUSE_WORD) || ntl_c;
`endif

  // Zcmop: c.mop.N for odd N in 1..15, encoded in the reserved c.lui xN,0 space
  // (funct3 011, bit12=0, bits[11:7]=N with bit7=1, bits[6:2]=0, op=01). It
  // writes no register. Only a 16-bit delivery can match, so at a profile with
  // IALIGN 32 the predicate is unreachable -- which is correct, because c.mop.N
  // is a Zca instruction.
  logic cmop_c;
`ifdef MOSAIC_CORE_MUTANT_ZCMOP_EVEN_LEGAL
  // NEGATIVE CONTROL (I-093): the odd-N test is dropped, so the reserved even
  // c.mop code points execute instead of being refused.
  // CASE=core.zimop_program's Zcmop reserved phase names the check it breaks.
  assign cmop_c = fetch_insn16 && (fetch_out_bits[15:13] == 3'b011) &&
                  !fetch_out_bits[12] && !fetch_out_bits[11] &&
                  (fetch_out_bits[6:2] == 5'd0) && (fetch_out_bits[1:0] == 2'b01);
`else
  assign cmop_c = fetch_insn16 && (fetch_out_bits[15:13] == 3'b011) &&
                  !fetch_out_bits[12] && !fetch_out_bits[11] &&
                  fetch_out_bits[7] &&
                  (fetch_out_bits[6:2] == 5'd0) && (fetch_out_bits[1:0] == 2'b01);
`endif

  // --------------------------------------------- Zcb compressed decode (I-093)
  // The Zcb instructions are 16-bit encodings whose base-ISA equivalents are
  // all operations this machine already has: the byte/halfword loads and stores
  // (c.lbu/c.lhu/c.lh/c.sb/c.sh), the Zbb unary extensions and the one's
  // complement (c.zext.b/c.sext.b/c.zext.h/c.sext.h/c.not), the Zba word
  // extension (c.zext.w) and the M multiply (c.mul). They are recognised from
  // the raw 16-bit word here, per lane, for the same ownership reason every
  // other overlay arm is: mosaic_decoder's RV64C expansion treats each of these
  // encodings as reserved, and CASE=decode.rv64im_reserved owns the decoder's
  // reserved set. Each arm below produces the control word the existing path
  // consumes -- an ordinary MEM_LOAD/MEM_STORE macro for the memory forms, an
  // ordinary ALU uop for the register forms, and the ordinary MUL macro for
  // c.mul -- so no second datapath is introduced.
  //
  // Encodings, from the ratified Zcb text (riscv-isa-manual, src/unpriv/zcb.adoc,
  // "Zcb Extension for Additional Compressed Instructions"), cross-checked
  // against riscv-opcodes (`rv_zcb`, `rv64_zcb`) and LLVM's
  // RISCVInstrInfoZc.td:
  //
  //   c.lbu    C0  funct3=100  c[12:10]=000            rd'=c[4:2] rs1'=c[9:7]
  //   c.lhu    C0  funct3=100  c[12:10]=001  c[6]=0    rd'       rs1'
  //   c.lh     C0  funct3=100  c[12:10]=001  c[6]=1    rd'       rs1'
  //   c.sb     C0  funct3=100  c[12:10]=010            rs2'=c[4:2] rs1'
  //   c.sh     C0  funct3=100  c[12:10]=011  c[6]=0    rs2'      rs1'
  //   c.zext.b C1  funct3=100  c[12:10]=111  c[6:5]=11 c[4:2]=000
  //   c.sext.b C1  funct3=100  c[12:10]=111  c[6:5]=11 c[4:2]=001
  //   c.zext.h C1  funct3=100  c[12:10]=111  c[6:5]=11 c[4:2]=010
  //   c.sext.h C1  funct3=100  c[12:10]=111  c[6:5]=11 c[4:2]=011
  //   c.zext.w C1  funct3=100  c[12:10]=111  c[6:5]=11 c[4:2]=100
  //   c.not    C1  funct3=100  c[12:10]=111  c[6:5]=11 c[4:2]=101
  //   c.mul    C1  funct3=100  c[12:10]=111  c[6:5]=10 c[4:2]=rs2'
  //
  // The load/store immediate is *not* a plain slice of the encoding. The
  // ratified text states uimm[1] = encoding[5] and uimm[0] = encoding[6] for
  // c.lbu/c.sb (and uimm[1] = encoding[5], uimm[0] = 0 for the halfword forms),
  // which LLVM writes as `Inst{6-5} = imm{0,1}`. Reading the field as c[6:5] --
  // the obvious guess -- reverses the two bits and addresses the wrong byte, so
  // the concatenation below is the spec's order, not the field's.
  logic        zcb_ls_c;       // C0 funct3=100: the load/store group
  logic        zcb_ls_legal_c;
  logic        zcb_store_c;
  logic        zcb_signed_c;
  logic [2:0]  zcb_size_c;
  logic [63:0] zcb_off_c;
  logic [4:0]  zcb_rs1_c;
  logic [4:0]  zcb_rsd_c;

  assign zcb_ls_c  = fetch_insn16 && (fetch_out_bits[1:0] == 2'b00) &&
                     (fetch_out_bits[15:13] == 3'b100);
  // The compressed register fields name x8..x15 (the C "primed" set).
  assign zcb_rs1_c = {2'b01, fetch_out_bits[9:7]};
  assign zcb_rsd_c = {2'b01, fetch_out_bits[4:2]};

  always_comb begin
    zcb_ls_legal_c = 1'b0;
    zcb_store_c    = 1'b0;
    zcb_signed_c   = 1'b0;
    zcb_size_c     = mosaic_pkg::SZ_BYTE;
    zcb_off_c      = 64'd0;
    if (zcb_ls_c) begin
      case (fetch_out_bits[12:10])
        3'b000: begin                                  // c.lbu
          zcb_ls_legal_c = 1'b1;
          zcb_size_c     = mosaic_pkg::SZ_BYTE;
          zcb_signed_c   = 1'b0;
`ifdef MOSAIC_CORE_MUTANT_ZCB_UIMM_SWAP
          // NEGATIVE CONTROL (I-093): the byte immediate is read as the plain
          // field slice c[6:5] instead of the spec's uimm[1]=c[5], uimm[0]=c[6],
          // so c.lbu/c.sb address the wrong byte. CASE=core.zcb_program's first
          // c.lbu names the check it breaks.
          zcb_off_c = {62'd0, fetch_out_bits[6], fetch_out_bits[5]};
`else
          zcb_off_c = {62'd0, fetch_out_bits[5], fetch_out_bits[6]};
`endif
        end
        3'b001: begin                                  // c.lhu (c[6]=0) / c.lh (c[6]=1)
          zcb_ls_legal_c = 1'b1;
          zcb_size_c     = mosaic_pkg::SZ_HALF;
`ifdef MOSAIC_CORE_MUTANT_ZCB_LH_UNSIGNED
          // NEGATIVE CONTROL (I-093): c.lh zero-extends like c.lhu, so a
          // halfword with bit 15 set loses its sign. CASE=core.zcb_program's
          // c.lh names the check it breaks.
          zcb_signed_c   = 1'b0;
`else
          zcb_signed_c   = fetch_out_bits[6];
`endif
          zcb_off_c      = {62'd0, fetch_out_bits[5], 1'b0};
        end
        3'b010: begin                                  // c.sb
          zcb_ls_legal_c = 1'b1;
          zcb_store_c    = 1'b1;
          zcb_size_c     = mosaic_pkg::SZ_BYTE;
`ifdef MOSAIC_CORE_MUTANT_ZCB_UIMM_SWAP
          zcb_off_c = {62'd0, fetch_out_bits[6], fetch_out_bits[5]};
`else
          zcb_off_c = {62'd0, fetch_out_bits[5], fetch_out_bits[6]};
`endif
        end
        3'b011: begin                                  // c.sh (c[6]=0)
          if (!fetch_out_bits[6]) begin
            zcb_ls_legal_c = 1'b1;
            zcb_store_c    = 1'b1;
            zcb_size_c     = mosaic_pkg::SZ_HALF;
            zcb_off_c      = {62'd0, fetch_out_bits[5], 1'b0};
          end
        end
        default: ;                                     // c[12:10]=100..111 reserved
      endcase
    end
  end

  // The register group: C1, funct3=100, c[12:10]=111. c[6:5] selects the unary
  // extension group (11) or c.mul (10); c[6:5]=00/01 are Zca's c.subw/c.addw,
  // which mosaic_decoder already expands, so this overlay must leave them
  // alone.
  logic        zcb_arith_c;
  logic        zcb_arith_legal_c;
  logic        zcb_mul_c;
  mosaic_pkg::alu_op_e zcb_alu_c;
  logic        zcb_imm_c;
  logic [63:0] zcb_immval_c;

  assign zcb_arith_c = fetch_insn16 && (fetch_out_bits[1:0] == 2'b01) &&
                       (fetch_out_bits[15:13] == 3'b100) &&
                       (fetch_out_bits[12:10] == 3'b111);

  always_comb begin
    zcb_arith_legal_c = 1'b0;
    zcb_mul_c         = 1'b0;
    zcb_alu_c         = mosaic_pkg::ALU_ADD;
    zcb_imm_c         = 1'b0;
    zcb_immval_c      = 64'd0;
    if (zcb_arith_c) begin
      case (fetch_out_bits[6:5])
        2'b11: begin
          case (fetch_out_bits[4:2])
            3'b000: begin  // c.zext.b -> andi rd', rd', 0xff
              zcb_arith_legal_c = 1'b1; zcb_alu_c = mosaic_pkg::ALU_AND;
              zcb_imm_c = 1'b1; zcb_immval_c = 64'h0000_0000_0000_00FF;
            end
            3'b001: begin  // c.sext.b -> Zbb sext.b
              zcb_arith_legal_c = 1'b1; zcb_alu_c = mosaic_pkg::ALU_SEXT_B;
            end
            3'b010: begin  // c.zext.h -> Zbb zext.h
              zcb_arith_legal_c = 1'b1; zcb_alu_c = mosaic_pkg::ALU_ZEXT_H;
            end
            3'b011: begin  // c.sext.h -> Zbb sext.h
              zcb_arith_legal_c = 1'b1; zcb_alu_c = mosaic_pkg::ALU_SEXT_H;
            end
            3'b100: begin  // c.zext.w -> Zba add.uw rd', rd', x0
`ifdef MOSAIC_CORE_MUTANT_ZCB_ZEXTW_16
              // NEGATIVE CONTROL (I-093): c.zext.w extends only the low halfword
              // (the zext.h operation) instead of the low word, so a value with
              // bits 31:16 set answers the wrong value. CASE=core.zcb_program's
              // c.zext.w names the check it breaks.
              zcb_arith_legal_c = 1'b1; zcb_alu_c = mosaic_pkg::ALU_ZEXT_H;
`else
              zcb_arith_legal_c = 1'b1; zcb_alu_c = mosaic_pkg::ALU_ADD_UW;
`endif
            end
            3'b101: begin  // c.not -> xori rd', rd', -1
`ifdef MOSAIC_CORE_MUTANT_ZCB_NOT_COPY
              // NEGATIVE CONTROL (I-093): c.not is a plain copy (add with a zero
              // addend) instead of the one's complement, so the value passes
              // through unchanged. CASE=core.zcb_program's c.not names the check
              // it breaks.
              zcb_arith_legal_c = 1'b1; zcb_alu_c = mosaic_pkg::ALU_ADD;
`else
              zcb_arith_legal_c = 1'b1; zcb_alu_c = mosaic_pkg::ALU_XOR;
              zcb_imm_c = 1'b1; zcb_immval_c = {64{1'b1}};
`endif
            end
`ifdef MOSAIC_CORE_MUTANT_ZCB_RESERVED_LEGAL
            // NEGATIVE CONTROL (I-093): the reserved unary code points 110/111
            // are accepted as c.not instead of being refused, so a reserved Zcb
            // sub-encoding executes. CASE=core.zcb_program's reserved phase for
            // c[4:2]=110 names the check it breaks.
            default: begin
              zcb_arith_legal_c = 1'b1; zcb_alu_c = mosaic_pkg::ALU_XOR;
              zcb_imm_c = 1'b1; zcb_immval_c = {64{1'b1}};
            end
`else
            default: ;     // c[4:2]=110/111 reserved
`endif
          endcase
        end
        2'b10: zcb_mul_c = 1'b1;   // c.mul
        default: ;                 // c[6:5]=00/01: Zca's c.subw/c.addw
      endcase
    end
  end

  always_comb begin
    dbuf_ctl_new = dec_ctl_comb;
    if (grp_lane_pmp[gi] || grp_lane_fault[gi]) begin
      // The front end was not allowed to read this address, so there is no
      // instruction to decode and no encoding to refuse: the macro is a system
      // instruction whose whole effect is an instruction access fault at its own
      // PC. It is *not* an illegal instruction (the machine has not even seen
      // the bits), which is why it does not take the refusal path above; the
      // system unit raises cause 1 with the PC as the trap value.
      dbuf_ctl_new.valid          = 1'b1;
      dbuf_ctl_new.illegal        = 1'b0;
      dbuf_ctl_new.is_system      = 1'b1;
      dbuf_ctl_new.is_fetch_fault = 1'b1;
      // The cause travels with the macro: 1 for a PMP refusal or an implicit
      // PTE-read fault, 12 for an address-translation fault. The system unit
      // raises exactly this cause when the macro reaches the ROB head.
      dbuf_ctl_new.fetch_fault_cause = grp_lane_xcause[gi];
    end else if (grp_lane_illegal[gi]) begin
      dbuf_ctl_new.valid   = 1'b0;
      dbuf_ctl_new.illegal = 1'b1;
    end else if (fetch_out_bits == WFI_WORD) begin
      // WFI has no operands, writes nothing, and reads no CSR: `ctl` starts as
      // the decoder's fully-illegal constant, and only the three fields that say
      // "a system instruction, do not stop" change.
      dbuf_ctl_new.valid     = 1'b1;
      dbuf_ctl_new.illegal   = 1'b0;
      dbuf_ctl_new.is_system = 1'b1;
      dbuf_ctl_new.is_wfi    = 1'b1;
    end else if (fetch_out_bits == SRET_WORD) begin
      // SRET is a system instruction with no operands and no destination, so it
      // is stated here the same way WFI is and for the same ownership reason.
      dbuf_ctl_new.valid     = 1'b1;
      dbuf_ctl_new.illegal   = 1'b0;
      dbuf_ctl_new.is_system = 1'b1;
      dbuf_ctl_new.is_sret   = 1'b1;
    end else if (sfence_vma_c) begin
      // SFENCE.VMA (I-046). A system instruction with two source registers and
      // no destination; the operands are captured through the ordinary rename
      // path, so a value still in flight cannot be sampled stale.
      dbuf_ctl_new.valid           = 1'b1;
      dbuf_ctl_new.illegal         = 1'b0;
      dbuf_ctl_new.is_system       = 1'b1;
      dbuf_ctl_new.is_sfence_vma   = 1'b1;
      dbuf_ctl_new.sfence_has_va   = sfence_has_va_c;
      dbuf_ctl_new.sfence_has_asid = sfence_has_asid_c;
      dbuf_ctl_new.uses_rs1        = sfence_has_va_c;
      dbuf_ctl_new.uses_rs2        = sfence_has_asid_c;
      dbuf_ctl_new.rs1             = fetch_out_bits[19:15];
      dbuf_ctl_new.rs2             = fetch_out_bits[24:20];
      dbuf_ctl_new.rd              = 5'd0;
      dbuf_ctl_new.reg_write       = 1'b0;
    end else if (sinval_vma_c) begin
      // SINVAL.VMA (I-092 M44). Functionally the invalidate half of SFENCE.VMA:
      // it carries the same rs1/rs2 operands through the same rename path, it
      // is routed to the same TLB invalidate port on both caches, and it is
      // ordered at its own point in program order exactly as SFENCE.VMA is.
      // The spec's "simpler implementations may implement SINVAL.VMA ...
      // identically to SFENCE.VMA" (svinval.adoc, NOTE) is what this machine
      // does, which is stronger than the extension requires -- it never skips
      // or reorders a SINVAL.VMA, not even inside a window.
      dbuf_ctl_new.valid           = 1'b1;
      dbuf_ctl_new.illegal         = 1'b0;
      dbuf_ctl_new.is_system       = 1'b1;
      dbuf_ctl_new.is_sinval_vma   = 1'b1;
      dbuf_ctl_new.sfence_has_va   = sfence_has_va_c;
      dbuf_ctl_new.sfence_has_asid = sfence_has_asid_c;
      dbuf_ctl_new.uses_rs1        = sfence_has_va_c;
      dbuf_ctl_new.uses_rs2        = sfence_has_asid_c;
      dbuf_ctl_new.rs1             = fetch_out_bits[19:15];
      dbuf_ctl_new.rs2             = fetch_out_bits[24:20];
      dbuf_ctl_new.rd              = 5'd0;
      dbuf_ctl_new.reg_write       = 1'b0;
    end else if (sfence_w_inval_c) begin
      // SFENCE.W.INVAL (I-092 M44). A pure ordering instruction with no
      // operands, no destination and no CSR effect; "simpler implementations
      // may implement SFENCE.W.INVAL ... as no-ops" (svinval.adoc, NOTE), which
      // is what this machine does. This machine already orders an older PTE
      // store before a younger SINVAL.VMA (both resolve at the ROB head in
      // program order), so no drain is needed here.
      dbuf_ctl_new.valid            = 1'b1;
      dbuf_ctl_new.illegal          = 1'b0;
      dbuf_ctl_new.is_system        = 1'b1;
      dbuf_ctl_new.is_sfence_w_inval = 1'b1;
      dbuf_ctl_new.rd               = 5'd0;
      dbuf_ctl_new.reg_write        = 1'b0;
    end else if (sfence_inval_ir_c) begin
      // SFENCE.INVAL.IR (I-092 M44). The other half of the ordering pair, and
      // the other no-op. It orders prior SINVAL.VMA before subsequent implicit
      // page-table references; this machine's SINVAL.VMA already resolves its
      // invalidation at its own point in program order, so the guarantee holds
      // without a drain here too.
      dbuf_ctl_new.valid             = 1'b1;
      dbuf_ctl_new.illegal           = 1'b0;
      dbuf_ctl_new.is_system         = 1'b1;
      dbuf_ctl_new.is_sfence_inval_ir = 1'b1;
      dbuf_ctl_new.rd                = 5'd0;
      dbuf_ctl_new.reg_write         = 1'b0;
    end else if (hfence_vvma_c || hfence_gvma_c) begin
      dbuf_ctl_new.valid           = 1'b1;
      dbuf_ctl_new.illegal         = 1'b0;
      dbuf_ctl_new.is_system       = 1'b1;
      dbuf_ctl_new.is_hfence_vvma  = hfence_vvma_c;
      dbuf_ctl_new.is_hfence_gvma  = hfence_gvma_c;
      dbuf_ctl_new.sfence_has_va   = sfence_has_va_c;
      dbuf_ctl_new.sfence_has_asid = sfence_has_asid_c;
      // Signal dispatch to wait for s2_val_ready (ASID/VMID in rs2); masked out of sys_sinval_vma_q at latch.
      dbuf_ctl_new.is_sinval_vma   = 1'b1;
      dbuf_ctl_new.uses_rs1        = sfence_has_va_c;
      dbuf_ctl_new.uses_rs2        = sfence_has_asid_c;
      dbuf_ctl_new.rs1             = fetch_out_bits[19:15];
      dbuf_ctl_new.rs2             = fetch_out_bits[24:20];
      dbuf_ctl_new.rd              = 5'd0;
      dbuf_ctl_new.reg_write       = 1'b0;
    end else if (chimera_call_native_c || chimera_ret_c) begin
      // W4 v3.1 Phase 4B: Same-privilege U->U 1-cycle atomic x2<->e6 mode switch.
      // Privilege (U-mode, V=0) is verified at ROB head; speculative rename swaps x2<->e6
      // in 1 cycle with O(1) branch checkpoint & flush rollback (0 tag leaks).
      dbuf_ctl_new.valid      = 1'b1;
      dbuf_ctl_new.illegal    = 1'b0;
      dbuf_ctl_new.uses_alu   = 1'b1;
      dbuf_ctl_new.alu_op     = mosaic_pkg::ALU_ADD;
      dbuf_ctl_new.uses_rs1   = (fetch_out_bits[19:15] != 5'd0);
      dbuf_ctl_new.uses_rs2   = 1'b0;
      dbuf_ctl_new.uses_imm   = 1'b1;
      dbuf_ctl_new.rs1        = fetch_out_bits[19:15];
      dbuf_ctl_new.rs2        = 5'd0;
      dbuf_ctl_new.rd         = 5'd0;
      dbuf_ctl_new.reg_write  = 1'b0;
      dbuf_ctl_new.imm        = 64'd0;
    end else if (hlv_c || hlvx_c || hsv_c) begin
      dbuf_ctl_new.valid = 1'b1;
      dbuf_ctl_new.illegal = 1'b0;
      dbuf_ctl_new.uses_rs1 = 1'b1;
      dbuf_ctl_new.uses_rs2 = hsv_c;
      dbuf_ctl_new.uses_imm = 1'b0;
      dbuf_ctl_new.rs1 = fetch_out_bits[19:15];
      dbuf_ctl_new.rs2 = hsv_c ? fetch_out_bits[24:20] : 5'd0;
      dbuf_ctl_new.rd = hsv_c ? 5'd0 : fetch_out_bits[11:7];
      dbuf_ctl_new.reg_write = !hsv_c && fetch_out_bits[11:7] != 0;
      dbuf_ctl_new.mem_kind = hsv_c ? mosaic_pkg::MEM_STORE : mosaic_pkg::MEM_LOAD;
      dbuf_ctl_new.mem_size = {1'b0, h_width_c};
      dbuf_ctl_new.mem_signed = !hsv_c && !hlvx_c && !fetch_out_bits[20];
      dbuf_ctl_new.imm = 0;
      dbuf_ctl_new.h_guest = 1'b1;
      dbuf_ctl_new.h_exec = hlvx_c;
    end else if (cbo_c) begin
      // Zicbom/Zicboz (I-093). A cache-block operation is a *store-class* macro
      // -- it behaves as a store for ordering and faults, and cbo.zero performs
      // stores -- whose single source operand is the base register in rs1 and
      // whose effective address is `rs1 + 0`. The assembly offset operand "may
      // be omitted; otherwise, any expression that computes the offset shall
      // evaluate to zero" (cmo.adoc), and the encoding carries no offset, so
      // the immediate is zero by construction.
      //
      // `mem_size` carries the operation (4..7). That is a decoding decision
      // worth stating: the block is 64 B, which does not fit the 3-bit size
      // field, and nothing downstream needs the size of a CBO -- the endpoint
      // and the wrapper both treat a size >= 4 as "the operation is the size".
      dbuf_ctl_new.valid      = 1'b1;
      dbuf_ctl_new.illegal    = 1'b0;
      dbuf_ctl_new.uses_rs1   = 1'b1;
      dbuf_ctl_new.uses_rs2   = 1'b0;
      dbuf_ctl_new.uses_imm   = 1'b0;
      dbuf_ctl_new.rs1        = fetch_out_bits[19:15];
      dbuf_ctl_new.rs2        = 5'd0;
      dbuf_ctl_new.rd         = 5'd0;
      dbuf_ctl_new.reg_write  = 1'b0;
      dbuf_ctl_new.mem_kind   = mosaic_pkg::MEM_STORE;
      dbuf_ctl_new.mem_size   = cbo_size_c;
      dbuf_ctl_new.mem_signed = 1'b0;
      dbuf_ctl_new.imm        = 64'd0;
    end else if ((fetch_out_bits[6:0] == mosaic_pkg::OP_AMO) &&
                 (amo_op_ok_c || lr_c || sc_c || cas_c || lasr_ld_c || lasr_st_c)) begin
      // A legal AMO/Zabha/Zacas/Zalasr/LR/SC overwrites the illegal constant's
      // fields; reserved widths or reserved funct5/rs2/rd/aq/rl combinations
      // stay fully illegal.
      // Scope limit (Wave 13B-5): scalar Zacas `amocas.{b,h,w,d}` (funct3=000..011)
      // is implemented; RV64 128-bit even-register-pair `amocas.q` (funct3=100,
      // 16B-aligned pair rd/rd+1, rs2/rs2+1) remains illegal as a scoped follow-on.
      if (lasr_ld_c) begin
        dbuf_ctl_new.valid      = 1'b1;
        dbuf_ctl_new.illegal    = 1'b0;
        dbuf_ctl_new.uses_rs1   = 1'b1;
        dbuf_ctl_new.uses_rs2   = 1'b0;
        dbuf_ctl_new.uses_imm   = 1'b0;
        dbuf_ctl_new.rs1        = fetch_out_bits[19:15];
        dbuf_ctl_new.rs2        = 5'd0;
        dbuf_ctl_new.rd         = fetch_out_bits[11:7];
        dbuf_ctl_new.reg_write  = (fetch_out_bits[11:7] != 5'd0);
        dbuf_ctl_new.mem_kind   = mosaic_pkg::MEM_LOAD;
        dbuf_ctl_new.amo_op     = mosaic_pkg::AMO_ADD;
        dbuf_ctl_new.mem_size   = amo_f3_c;
        dbuf_ctl_new.mem_signed = 1'b1;
        dbuf_ctl_new.amo_aq     = fetch_out_bits[26];
        dbuf_ctl_new.amo_rl     = fetch_out_bits[25];
        dbuf_ctl_new.is_lr      = 1'b0;
        dbuf_ctl_new.is_sc      = 1'b0;
        dbuf_ctl_new.imm        = 64'd0;
      end else if (lasr_st_c) begin
        dbuf_ctl_new.valid      = 1'b1;
        dbuf_ctl_new.illegal    = 1'b0;
        dbuf_ctl_new.uses_rs1   = 1'b1;
        dbuf_ctl_new.uses_rs2   = 1'b1;
        dbuf_ctl_new.uses_imm   = 1'b0;
        dbuf_ctl_new.rs1        = fetch_out_bits[19:15];
        dbuf_ctl_new.rs2        = fetch_out_bits[24:20];
        dbuf_ctl_new.rd         = 5'd0;
        dbuf_ctl_new.reg_write  = 1'b0;
        dbuf_ctl_new.mem_kind   = mosaic_pkg::MEM_STORE;
        dbuf_ctl_new.amo_op     = mosaic_pkg::AMO_ADD;
        dbuf_ctl_new.mem_size   = amo_f3_c;
        dbuf_ctl_new.mem_signed = 1'b0;
        dbuf_ctl_new.amo_aq     = fetch_out_bits[26];
        dbuf_ctl_new.amo_rl     = fetch_out_bits[25];
        dbuf_ctl_new.is_lr      = 1'b0;
        dbuf_ctl_new.is_sc      = 1'b0;
        dbuf_ctl_new.imm        = 64'd0;
      end else if (((lr_c || sc_c) && lrsc_size_ok_c) ||
                   ((amo_op_ok_c || cas_c) && amo_size_ok_c) ||
                   cas_q_ok_c) begin
        dbuf_ctl_new.valid      = 1'b1;
        dbuf_ctl_new.illegal    = 1'b0;
        dbuf_ctl_new.uses_rs1   = 1'b1;
        // `lr` has no second source: its rs2 field is reserved.
        dbuf_ctl_new.uses_rs2   = !lr_c;
        dbuf_ctl_new.uses_imm   = 1'b0;   // the address is rs1, there is no offset
        dbuf_ctl_new.rs1        = fetch_out_bits[19:15];
        dbuf_ctl_new.rs2        = fetch_out_bits[24:20];
        dbuf_ctl_new.rd         = fetch_out_bits[11:7];
        dbuf_ctl_new.reg_write  = (fetch_out_bits[11:7] != 5'd0);
        dbuf_ctl_new.mem_kind   = lr_c ? mosaic_pkg::MEM_LR
                                : sc_c ? mosaic_pkg::MEM_SC
                                : mosaic_pkg::MEM_AMO;
        dbuf_ctl_new.amo_op     = cas_c ? mosaic_uop_pkg::AMO_OP_CAS : amo_op_c;
        dbuf_ctl_new.mem_size   = amo_f3_c;
        // The old value is returned sign-extended for AMO*.{B,H,W}, amocas.{b,h,w},
        // and lr.w. An SC returns {0,1}, zero-extended.
        dbuf_ctl_new.mem_signed = !sc_c;
        dbuf_ctl_new.amo_aq     = fetch_out_bits[26];
        dbuf_ctl_new.amo_rl     = fetch_out_bits[25];
        dbuf_ctl_new.is_lr      = lr_c;
        dbuf_ctl_new.is_sc      = sc_c;
        dbuf_ctl_new.imm        = 64'd0;
      end
    end else if (VEC_ENABLE && vec_legal_c) begin
      // V (I-059). The structure is decoded; the legality of the combination
      // against vtype is decided at the ROB head by the descriptor's matrix.
      dbuf_ctl_new.valid             = 1'b1;
      dbuf_ctl_new.illegal           = 1'b0;
      dbuf_ctl_new.is_vec            = 1'b1;
      dbuf_ctl_new.vec_class         = vec_class_c;
      dbuf_ctl_new.vec_kind          = vec_kind_c;
      dbuf_ctl_new.vec_vset_kind     = vec_vset_kind_c;
      dbuf_ctl_new.vec_vset_uimm     = vec_vset_uimm_c;
      dbuf_ctl_new.vec_vtypei        = vec_vtypei_c;
      dbuf_ctl_new.vec_vd            = vec_vd_c;
      dbuf_ctl_new.vec_vs1           = vec_vs1_c;
      dbuf_ctl_new.vec_vs2           = vec_vs2_c;
      dbuf_ctl_new.vec_mask_en       = vec_mask_en_c;
      dbuf_ctl_new.vec_family        = vec_family_c;
      dbuf_ctl_new.vec_op            = vec_op_c;
      dbuf_ctl_new.vec_form          = vec_form_c;
      dbuf_ctl_new.vec_lsu_mode      = vec_lsu_mode_c;
      dbuf_ctl_new.vec_lsu_we        = vec_lsu_we_c;
      dbuf_ctl_new.vec_lsu_ordered   = vec_lsu_ordered_c;
      dbuf_ctl_new.vec_lsu_fof       = vec_lsu_fof_c;
      dbuf_ctl_new.vec_nf            = vec_nf_c;
      dbuf_ctl_new.vec_idx_sew       = vec_idx_sew_c;
      dbuf_ctl_new.vec_eew_sew       = vec_eew_sew_c;
      dbuf_ctl_new.vec_imm           = vec_imm_c;
      dbuf_ctl_new.mem_kind          = mosaic_pkg::MEM_NONE;
      dbuf_ctl_new.alu_op            = mosaic_pkg::ALU_PASSB;
      dbuf_ctl_new.is_system         = 1'b0;
      dbuf_ctl_new.is_miscmem        = 1'b0;
      dbuf_ctl_new.uses_imm          = 1'b0;
      dbuf_ctl_new.imm               = 64'd0;
      if (vec_kind_c == 3'd0) begin
        // vset{i}vl{i}: the architectural destination is the integer rd, and the
        // only integer source is the AVL in x[rs1] (vsetvli/vsetvl).
        dbuf_ctl_new.rd        = vec_vd_c;
        dbuf_ctl_new.reg_write = (vec_vd_c != 5'd0);
        dbuf_ctl_new.uses_rs1  = (vec_vset_kind_c != 2'd1);
        dbuf_ctl_new.uses_rs2  = (vec_vset_kind_c == 2'd2);
        dbuf_ctl_new.rs1       = (vec_vset_kind_c == 2'd1) ? 5'd0 : vec_vs1_c;
        dbuf_ctl_new.rs2       = vec_vs2_c;
      end else if ((vec_kind_c == 3'd1) || (vec_kind_c == 3'd4)) begin
        // Integer arithmetic or vector FP: no integer destination (the result is
        // a vector register, which the VRF owns). Only the .vx / .vf form names
        // an integer source; .vv reads two vector registers and .vi an
        // immediate. A vector FP macro modifies FP state (its fflags and its
        // vector destination), so it dirties mstatus.FS the way a scalar FP
        // operation does.
        dbuf_ctl_new.rd                = 5'd0;
        dbuf_ctl_new.reg_write         = 1'b0;
        dbuf_ctl_new.uses_rs1          = (vec_form_c == 2'd1) && (vec_family_c != 5'd17);
        dbuf_ctl_new.uses_rs2          = 1'b0;
        dbuf_ctl_new.rs1               = ((vec_form_c == 2'd1) && (vec_family_c != 5'd17)) ? vec_vs1_c : 5'd0;
        dbuf_ctl_new.rs2               = 5'd0;
        dbuf_ctl_new.fp_modifies_state = (vec_kind_c == 3'd4);
        // The scalar operand of every .vf FP macro is f[rs1], read through the
        // FP rename map -- vfmerge.vfm and vfmv.v.f included (the pinned text:
        // vd[i] = v0.mask[i] ? f[rs1] : vs2[i], and vd[i] = f[rs1] for the
        // splat). The reductions (a .vs shape, funct3 001) are form 0, so
        // their vs1 stays a vector register.
        dbuf_ctl_new.fp_src1_fp        = (vec_kind_c == 3'd4) && (vec_form_c == 2'd1);
`ifdef MOSAIC_CORE_MUTANT_VEC_SLIDE_GPR
        if ((vec_kind_c == 3'd4) && (vec_family_c == VECFP_MISC) &&
            ((vec_op_c == 4'd7) || (vec_op_c == 4'd8)))
          dbuf_ctl_new.fp_src1_fp = 1'b0;
`endif
        // vfmv.f.s: the scalar destination is the f register named by the vd
        // field. The unit reads vs2[0] through the shared VRF, NaN-boxes it and
        // publishes it on exec_acc_o; the writeback event below carries it to
        // the FP namespace. f0 is a real register, so reg_write is
        // unconditional -- the x0 discard rule belongs to the integer namespace.
        if ((vec_kind_c == 3'd4) && (vec_family_c == VECFP_MISC) &&
            (vec_op_c == 4'd4)) begin
          dbuf_ctl_new.rd        = vec_vd_c;
          dbuf_ctl_new.reg_write = 1'b1;
          dbuf_ctl_new.fp_dst_fp = 1'b1;
        end
      end else begin
        // Vector load or store: the base address is x[rs1]; strided modes
        // (LM_STRIDED=1, LM_SEG_STRIDED=4) also read byte stride x[rs2].
        // Neither writes an integer register. The element register is named by
        // the instruction's `vd` field and is owned by the VRF.
        dbuf_ctl_new.rd        = 5'd0;
        dbuf_ctl_new.reg_write = 1'b0;
        dbuf_ctl_new.uses_rs1  = 1'b1;
        dbuf_ctl_new.uses_rs2  = (vec_lsu_mode_c == 4'd1) || (vec_lsu_mode_c == 4'd4);
        dbuf_ctl_new.rs1       = vec_vs1_c;
        dbuf_ctl_new.rs2       = ((vec_lsu_mode_c == 4'd1) || (vec_lsu_mode_c == 4'd4))
                                 ? vec_vs2_c : 5'd0;
      end
    end else if (fp_load_c) begin
      // flw / fld / flh / c.fld / c.fldsp (I-050 + RV64DC Zcd). An ordinary
      // memory load whose register operand lives in the FP namespace; the
      // address base is an integer register.
      dbuf_ctl_new.valid             = 1'b1;
      dbuf_ctl_new.illegal           = 1'b0;
      dbuf_ctl_new.uses_rs1          = 1'b1;
      dbuf_ctl_new.uses_rs2          = 1'b0;
      dbuf_ctl_new.uses_imm          = 1'b1;
      dbuf_ctl_new.rs1               = fp_c_load_c ? fp_c_rs1_c : fetch_out_bits[19:15];
      dbuf_ctl_new.rs2               = 5'd0;
      dbuf_ctl_new.rd                = fp_c_load_c ? fp_c_rd_c  : fetch_out_bits[11:7];
      dbuf_ctl_new.reg_write         = 1'b1;
      dbuf_ctl_new.mem_kind          = mosaic_pkg::MEM_LOAD;
      dbuf_ctl_new.mem_size          = fp_mem_size_c;
      dbuf_ctl_new.mem_signed        = 1'b0;
      dbuf_ctl_new.imm               = fp_c_load_c
                                         ? fp_c_imm_c
                                         : {{52{fetch_out_bits[31]}}, fetch_out_bits[31:20]};
      dbuf_ctl_new.fp_dst_fp         = 1'b1;
      dbuf_ctl_new.fp_src1_fp        = 1'b0;
      dbuf_ctl_new.fp_src2_fp        = 1'b0;
      dbuf_ctl_new.fp_modifies_state = 1'b1;
    end else if (fp_store_c) begin
      // fsw / fsd / fsh / c.fsd / c.fsdsp. The stored datum is an f-register;
      // a store reads FP state without modifying it.
      dbuf_ctl_new.valid             = 1'b1;
      dbuf_ctl_new.illegal           = 1'b0;
      dbuf_ctl_new.uses_rs1          = 1'b1;
      dbuf_ctl_new.uses_rs2          = 1'b1;
      dbuf_ctl_new.uses_imm          = 1'b1;
      dbuf_ctl_new.rs1               = fp_c_store_c ? fp_c_rs1_c : fetch_out_bits[19:15];
      dbuf_ctl_new.rs2               = fp_c_store_c ? fp_c_rs2_c : fetch_out_bits[24:20];
      dbuf_ctl_new.rd                = 5'd0;
      dbuf_ctl_new.reg_write         = 1'b0;
      dbuf_ctl_new.mem_kind          = mosaic_pkg::MEM_STORE;
      dbuf_ctl_new.mem_size          = fp_mem_size_c;
      dbuf_ctl_new.mem_signed        = 1'b0;
      dbuf_ctl_new.imm               = fp_c_store_c
                                         ? fp_c_imm_c
                                         : {{52{fetch_out_bits[31]}}, fetch_out_bits[31:25],
                                            fetch_out_bits[11:7]};
      dbuf_ctl_new.fp_dst_fp         = 1'b0;
      dbuf_ctl_new.fp_src1_fp        = 1'b0;
      dbuf_ctl_new.fp_src2_fp        = 1'b1;
      dbuf_ctl_new.fp_modifies_state = 1'b0;
    end else if (fp_legal_c) begin
      // OP-FP. The reserved combinations (a bad funct7, a bad funct3 for the
      // sign-injection/min/max/compare forms, a bad rs2 for a conversion) leave
      // `fp_legal_c` low and fall out of this chain, so the control word stays
      // fully illegal rather than half-decoded.
      dbuf_ctl_new.valid             = 1'b1;
      dbuf_ctl_new.illegal           = 1'b0;
      dbuf_ctl_new.is_fp             = 1'b1;
      dbuf_ctl_new.fp_op             = fp_op_c;
      dbuf_ctl_new.fp_fmt            = fp_fmt_c;
      dbuf_ctl_new.fp_rm             = fp_rm_c;
      dbuf_ctl_new.fp_dst_fp         = fp_dst_is_fp_c;
      dbuf_ctl_new.fp_src1_fp        = fp_s1_is_fp_c;
      dbuf_ctl_new.fp_src2_fp        = fp_s2_is_fp_c;
      dbuf_ctl_new.fp_iw             = fp_iw_c;
      dbuf_ctl_new.fp_is             = fp_is_c;
      dbuf_ctl_new.fp_modifies_state = fp_mod_c;
      dbuf_ctl_new.uses_rs1          = fp_uses_rs1_c;
      dbuf_ctl_new.uses_rs2          = fp_uses_rs2_c;
      dbuf_ctl_new.uses_rs3          = fp_uses_rs3_c;
      dbuf_ctl_new.uses_imm          = 1'b0;
      dbuf_ctl_new.rs1               = fetch_out_bits[19:15];
      dbuf_ctl_new.rs2               = fetch_out_bits[24:20];
      dbuf_ctl_new.rs3               = fetch_out_bits[31:27];
      dbuf_ctl_new.rd                = fetch_out_bits[11:7];
      // An integer destination for a comparison, classify, fp-to-integer
      // conversion or fmv.x.* obeys the x0 discard rule; an FP destination does
      // not, because f0 is a real register.
      dbuf_ctl_new.reg_write         = fp_reg_write_c &&
                                        (fp_dst_is_fp_c ? 1'b1
                                         : (fetch_out_bits[11:7] != 5'd0));
      // FLI's rs1 field is the constant index, not a register: it travels to the
      // FP unit as the operation's operand (see mosaic_cluster). Every other
      // OP-FP form has no immediate.
      dbuf_ctl_new.imm               = fp_fli_c
                                        ? {59'd0, fetch_out_bits[19:15]}
                                        : 64'd0;
    end else if (zicond_legal_c) begin
      // Zicond (I-093). A normal ALU uop: both sources are register reads, there
      // is no immediate, and the destination obeys the x0 discard rule. The
      // reserved encodings on this opcode never enter this arm, so they stay
      // fully illegal rather than half-decoded.
      dbuf_ctl_new.valid     = 1'b1;
      dbuf_ctl_new.illegal   = 1'b0;
      dbuf_ctl_new.uses_alu  = 1'b1;
      dbuf_ctl_new.alu_op    = zicond_nez_c ? mosaic_pkg::ALU_CZERO_NEZ
                                            : mosaic_pkg::ALU_CZERO_EQZ;
      dbuf_ctl_new.uses_rs1  = 1'b1;
      dbuf_ctl_new.uses_rs2  = 1'b1;
      dbuf_ctl_new.uses_imm  = 1'b0;
      dbuf_ctl_new.rs1       = fetch_out_bits[19:15];
      dbuf_ctl_new.rs2       = fetch_out_bits[24:20];
      dbuf_ctl_new.rd        = fetch_out_bits[11:7];
      dbuf_ctl_new.reg_write = (fetch_out_bits[11:7] != 5'd0);
    end else if (hint_c) begin
      // Zihintpause / Zihintntl (I-093). A HINT executes and has no
      // architectural effect: an inert ALU uop that reads no register and
      // writes none. It must *not* fall into the refusal path, and the
      // neighbouring reserved encodings that this predicate does not match
      // stay fully illegal.
`ifdef MOSAIC_CORE_MUTANT_HINT_ILLEGAL
      dbuf_ctl_new.valid   = 1'b0;
      dbuf_ctl_new.illegal = 1'b1;
`else
      dbuf_ctl_new.valid     = 1'b1;
      dbuf_ctl_new.illegal   = 1'b0;
      dbuf_ctl_new.uses_alu  = 1'b1;
      dbuf_ctl_new.alu_op    = mosaic_pkg::ALU_ZERO;
      dbuf_ctl_new.uses_rs1  = 1'b0;
      dbuf_ctl_new.uses_rs2  = 1'b0;
      dbuf_ctl_new.uses_imm  = 1'b0;
      dbuf_ctl_new.rs1       = 5'd0;
      dbuf_ctl_new.rs2       = 5'd0;
      dbuf_ctl_new.rd        = 5'd0;
      dbuf_ctl_new.reg_write = 1'b0;
      dbuf_ctl_new.imm       = 64'd0;
      // The decoder classifies the pause word as a FENCE; this arm is the HINT
      // reading of it, so the memory-ordering class is cleared explicitly.
      dbuf_ctl_new.is_miscmem = 1'b0;
      dbuf_ctl_new.is_fence_i = 1'b0;
      dbuf_ctl_new.is_system  = 1'b0;
`endif
    end else if (cfi_sspush_c || cfi_sspopchk_c || cfi_ssrdp_c || cfi_ssamoswap_c) begin
      // Wave 22: Zicfiss shadow-stack operations routed as ROB-head system macros
      // (csr_op == CSR_NONE; csr_addr tag 0xF01..0xF04 identifies the exact Zicfiss op).
      // SSPUSH has no architectural rs1 (rs1==0), so route its link operand (rs2) onto
      // slot rs1 (`sys_src1_q`); SSAMOSWAP.D uses both rs1 & rs2 and piggybacks the
      // `is_sinval_vma` wait-for-s2_val_ready flag (masked out of sys_sinval_vma_q at latch).
      dbuf_ctl_new.valid         = 1'b1;
      dbuf_ctl_new.illegal       = 1'b0;
      dbuf_ctl_new.is_system     = 1'b1;
      dbuf_ctl_new.is_sinval_vma = cfi_ssamoswap_c;
      dbuf_ctl_new.csr_op        = mosaic_pkg::CSR_NONE;
      dbuf_ctl_new.csr_reads     = 1'b0;
      dbuf_ctl_new.csr_writes    = 1'b0;
      dbuf_ctl_new.csr_addr      = cfi_sspush_c    ? 12'hF01
                                 : (cfi_sspopchk_c ? 12'hF02
                                 : (cfi_ssrdp_c    ? 12'hF03 : 12'hF04));
      dbuf_ctl_new.uses_rs1      = cfi_sspush_c || cfi_sspopchk_c || cfi_ssamoswap_c;
      dbuf_ctl_new.uses_rs2      = cfi_ssamoswap_c;
      dbuf_ctl_new.rs1           = cfi_sspush_c ? fetch_out_bits[24:20]
                                 : (dbuf_ctl_new.uses_rs1 ? fetch_out_bits[19:15] : 5'd0);
      dbuf_ctl_new.rs2           = cfi_ssamoswap_c ? fetch_out_bits[24:20] : 5'd0;
      dbuf_ctl_new.rd            = (cfi_ssrdp_c || cfi_ssamoswap_c) ? fetch_out_bits[11:7] : 5'd0;
      dbuf_ctl_new.reg_write     = (cfi_ssrdp_c || cfi_ssamoswap_c) && (fetch_out_bits[11:7] != 5'd0);
    end else if (mop_c) begin
      // Zimop MOP.R.N / MOP.RR.N (I-093): write zero to x[rd]. A normal ALU uop
      // with the zero-producing operation, no source registers (the extension
      // deliberately carries no syntactic dependency from rs1/rs2), and the
      // ordinary x0 discard rule on the destination. The MOP does not trap.
      dbuf_ctl_new.valid     = 1'b1;
      dbuf_ctl_new.illegal   = 1'b0;
      dbuf_ctl_new.uses_alu  = 1'b1;
      dbuf_ctl_new.alu_op    = mosaic_pkg::ALU_ZERO;
      dbuf_ctl_new.uses_rs1  = 1'b0;
      dbuf_ctl_new.uses_rs2  = 1'b0;
      dbuf_ctl_new.uses_imm  = 1'b0;
      dbuf_ctl_new.rs1       = 5'd0;
      dbuf_ctl_new.rs2       = 5'd0;
      dbuf_ctl_new.rd        = fetch_out_bits[11:7];
      dbuf_ctl_new.reg_write = (fetch_out_bits[11:7] != 5'd0);
      dbuf_ctl_new.imm       = 64'd0;
    end else if (wrs_c) begin
      // Zawrs wrs.nto / wrs.sto (I-093): an instruction whose specified effect
      // is to stall while the reservation set is valid, and which the ratified
      // text explicitly permits to "terminate the stall and complete execution
      // for any reason". This core has no low-power wait state, so it completes
      // immediately: an inert ALU uop with no destination. It must not trap.
      dbuf_ctl_new.valid     = 1'b1;
      dbuf_ctl_new.illegal   = 1'b0;
      dbuf_ctl_new.uses_alu  = 1'b1;
      dbuf_ctl_new.alu_op    = mosaic_pkg::ALU_ZERO;
      dbuf_ctl_new.uses_rs1  = 1'b0;
      dbuf_ctl_new.uses_rs2  = 1'b0;
      dbuf_ctl_new.uses_imm  = 1'b0;
      dbuf_ctl_new.rs1       = 5'd0;
      dbuf_ctl_new.rs2       = 5'd0;
      dbuf_ctl_new.rd        = 5'd0;
      dbuf_ctl_new.reg_write = 1'b0;
      dbuf_ctl_new.imm       = 64'd0;
    end else if (cmop_c) begin
      // Zcmop c.mop.N (I-093): "defined to not write any register". An inert
      // ALU uop with no destination; it must not trap. The arm is gated on
      // fetch_insn16, so a 32-bit word can never enter this arm.
      dbuf_ctl_new.valid     = 1'b1;
      dbuf_ctl_new.illegal   = 1'b0;
      dbuf_ctl_new.uses_alu  = 1'b1;
      dbuf_ctl_new.alu_op    = mosaic_pkg::ALU_ZERO;
      dbuf_ctl_new.uses_rs1  = 1'b0;
      dbuf_ctl_new.uses_rs2  = 1'b0;
      dbuf_ctl_new.uses_imm  = 1'b0;
      dbuf_ctl_new.rs1       = 5'd0;
      dbuf_ctl_new.rs2       = 5'd0;
      dbuf_ctl_new.rd        = 5'd0;
      dbuf_ctl_new.reg_write = 1'b0;
      dbuf_ctl_new.imm       = 64'd0;
    end else if (zcb_ls_legal_c && !zcb_store_c) begin
      // c.lbu / c.lhu / c.lh (I-093): an ordinary byte/halfword load. The
      // control word is the one the decoder's own OP_LOAD arm produces -- base
      // x[rs1'], zero-extended immediate, ALU_ADD for the effective address --
      // so the existing load path performs the access and the extension.
      dbuf_ctl_new.valid      = 1'b1;
      dbuf_ctl_new.illegal    = 1'b0;
      dbuf_ctl_new.uses_rs1   = 1'b1;
      dbuf_ctl_new.uses_rs2   = 1'b0;
      dbuf_ctl_new.uses_imm   = 1'b1;
      dbuf_ctl_new.rs1        = zcb_rs1_c;
      dbuf_ctl_new.rs2        = 5'd0;
      dbuf_ctl_new.rd         = zcb_rsd_c;
      dbuf_ctl_new.reg_write  = 1'b1;
      dbuf_ctl_new.mem_kind   = mosaic_pkg::MEM_LOAD;
      dbuf_ctl_new.mem_size   = zcb_size_c;
      dbuf_ctl_new.mem_signed = zcb_signed_c;
      dbuf_ctl_new.uses_alu   = 1'b1;
      dbuf_ctl_new.alu_op     = mosaic_pkg::ALU_ADD;
      dbuf_ctl_new.imm        = zcb_off_c;
    end else if (zcb_ls_legal_c && zcb_store_c) begin
      // c.sb / c.sh (I-093): an ordinary byte/halfword store, the control word
      // the decoder's OP_STORE arm produces. rs2' is the stored datum.
      dbuf_ctl_new.valid      = 1'b1;
      dbuf_ctl_new.illegal    = 1'b0;
      dbuf_ctl_new.uses_rs1   = 1'b1;
      dbuf_ctl_new.uses_rs2   = 1'b1;
      dbuf_ctl_new.uses_imm   = 1'b1;
      dbuf_ctl_new.rs1        = zcb_rs1_c;
      dbuf_ctl_new.rs2        = zcb_rsd_c;
      dbuf_ctl_new.rd         = 5'd0;
      dbuf_ctl_new.reg_write  = 1'b0;
      dbuf_ctl_new.mem_kind   = mosaic_pkg::MEM_STORE;
      dbuf_ctl_new.mem_size   = zcb_size_c;
      dbuf_ctl_new.uses_alu   = 1'b1;
      dbuf_ctl_new.alu_op     = mosaic_pkg::ALU_ADD;
      dbuf_ctl_new.imm        = zcb_off_c;
    end else if (zcb_arith_legal_c) begin
      // c.zext.b / c.sext.b / c.zext.h / c.sext.h / c.zext.w / c.not (I-093):
      // a register-to-register ALU uop whose source and destination are the
      // same primed register (x8..x15), so rd'/rs1' is one field. Every
      // operation is one this machine already has: andi for c.zext.b, Zbb's
      // sext.b/zext.h/sext.h, Zba's add.uw with a zero addend for c.zext.w, and
      // xori with -1 for c.not. The reserved code points never enter this arm,
      // so they stay fully illegal rather than half-decoded.
      dbuf_ctl_new.valid      = 1'b1;
      dbuf_ctl_new.illegal    = 1'b0;
      dbuf_ctl_new.uses_alu   = 1'b1;
      dbuf_ctl_new.alu_op     = zcb_alu_c;
      dbuf_ctl_new.uses_rs1   = 1'b1;
      dbuf_ctl_new.uses_rs2   = 1'b0;
      dbuf_ctl_new.uses_imm   = zcb_imm_c;
      dbuf_ctl_new.rs1        = {2'b01, fetch_out_bits[9:7]};
      dbuf_ctl_new.rs2        = 5'd0;
      dbuf_ctl_new.rd         = {2'b01, fetch_out_bits[9:7]};
      dbuf_ctl_new.reg_write  = 1'b1;
      dbuf_ctl_new.imm        = zcb_immval_c;
    end else if (zcb_mul_c) begin
      // c.mul (I-093): the M extension's multiply, with rsd' as both the first
      // source and the destination and rs2' as the second source. It is the
      // ordinary MUL macro, so the existing muldiv unit executes it; no second
      // multiplier is introduced.
`ifdef MOSAIC_CORE_MUTANT_ZCB_MUL_ADD
      // NEGATIVE CONTROL (I-093): c.mul is executed as an add, so the product
      // is the sum of the operands. CASE=core.zcb_program's c.mul names the
      // check it breaks.
      dbuf_ctl_new.uses_alu   = 1'b1;
      dbuf_ctl_new.alu_op     = mosaic_pkg::ALU_ADD;
`else
      dbuf_ctl_new.is_muldiv  = 1'b1;
      dbuf_ctl_new.md_op      = mosaic_pkg::MD_MUL;
      dbuf_ctl_new.md_signed  = 1'b1;
      dbuf_ctl_new.md_w       = 1'b0;
`endif
      dbuf_ctl_new.valid      = 1'b1;
      dbuf_ctl_new.illegal    = 1'b0;
      dbuf_ctl_new.uses_rs1   = 1'b1;
      dbuf_ctl_new.uses_rs2   = 1'b1;
      dbuf_ctl_new.uses_imm   = 1'b0;
      dbuf_ctl_new.rs1        = {2'b01, fetch_out_bits[9:7]};
      dbuf_ctl_new.rs2        = {2'b01, fetch_out_bits[4:2]};
      dbuf_ctl_new.rd         = {2'b01, fetch_out_bits[9:7]};
      dbuf_ctl_new.reg_write  = 1'b1;
      dbuf_ctl_new.imm        = 64'd0;
    end else if (b_legal_c) begin
      // B (Zba/Zbb/Zbs), I-093. A normal ALU uop. The reserved encodings on the
      // three opcodes never enter this arm, so they stay fully illegal rather
      // than half-decoded; `b_rs2_c` says whether the second ALU operand is the
      // rs2 register or the shamt immediate the decoder's operand fold places
      // in the same slot.
      dbuf_ctl_new.valid     = 1'b1;
      dbuf_ctl_new.illegal   = 1'b0;
      dbuf_ctl_new.uses_alu  = 1'b1;
      dbuf_ctl_new.alu_op    = b_alu_c;
      dbuf_ctl_new.uses_rs1  = 1'b1;
      dbuf_ctl_new.uses_rs2  = b_rs2_c;
      dbuf_ctl_new.uses_imm  = b_imm_c;
      dbuf_ctl_new.rs1       = fetch_out_bits[19:15];
      dbuf_ctl_new.rs2       = fetch_out_bits[24:20];
      dbuf_ctl_new.rd        = fetch_out_bits[11:7];
      dbuf_ctl_new.reg_write = (fetch_out_bits[11:7] != 5'd0);
      dbuf_ctl_new.imm       = b_immval_c;
    end
  end

    assign grp_ctl[gi] = dbuf_ctl_new;
  end : g_dec


  /* verilator lint_on PINCONNECTEMPTY */
  /* verilator lint_on UNUSEDPARAM */
endmodule : mosaic_core_decode_group

`default_nettype wire
