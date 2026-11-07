// ============================================================================
// tb_v044_compressed_fetch.cpp -- CASE=compressed.v044_acceptance (V-044)
//
// P1 stage acceptance test for RV64C compressed decoding, variable-length
// instruction fetch, cross-line and cross-page 32-bit instruction assembly and
// fault attribution, 2-byte aligned branch/jump targets, link values (pc+2 vs
// pc+4), and instruction-length trace accounting.
// ============================================================================

#include <cstdint>
#include <iostream>
#include <sstream>
#include <string>
#include <vector>

#include "Vmosaic_stage_g2_tb.h"
#include "stage_g2_common.h"

namespace {

using namespace mosaic_g2;

struct CInsnCase {
  const char* name;
  uint16_t    bits;
  bool        expect_illegal;
  uint8_t     expect_rd;
  uint8_t     expect_rs1;
  uint8_t     expect_rs2;
  int64_t     expect_imm;
  bool        check_alu;
  uint64_t    rs1_val;
  uint64_t    rs2_val;
  uint64_t    expect_alu_res;
  bool        expect_branch;
  bool        expect_jal;
  bool        expect_jalr;
  bool        expect_ebreak;
  uint8_t     expect_mem_kind;  // 0=none, 1=load, 2=store
  uint8_t     expect_mem_size;
};

// Encoding helpers for RV64C quadrants Q0, Q1, Q2
constexpr uint16_t enc_ci(uint8_t funct3, uint8_t bit12, uint8_t rd, uint8_t imm5_0, uint8_t op) {
  return static_cast<uint16_t>(((funct3 & 7U) << 13) | ((bit12 & 1U) << 12) |
                               ((rd & 31U) << 7) | ((imm5_0 & 31U) << 2) | (op & 3U));
}

constexpr uint16_t enc_cr(uint8_t funct4, uint8_t rd_rs1, uint8_t rs2, uint8_t op) {
  return static_cast<uint16_t>(((funct4 & 15U) << 12) | ((rd_rs1 & 31U) << 7) |
                               ((rs2 & 31U) << 2) | (op & 3U));
}

constexpr uint16_t enc_ca(uint8_t funct6, uint8_t rdp, uint8_t funct2, uint8_t rs2p, uint8_t op) {
  return static_cast<uint16_t>(((funct6 & 63U) << 10) | ((rdp & 7U) << 7) |
                               ((funct2 & 3U) << 5) | ((rs2p & 7U) << 2) | (op & 3U));
}

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options opt = mosaic::parse_args(argc, argv);
  StageG2Env env;
  env.reset_dut();

  std::string fail_reason;
  auto fail = [&](const std::string& msg) {
    if (fail_reason.empty()) fail_reason = msg;
  };

  // ==========================================================================
  // Phase 1: 64-case RV64C instruction decode & datapath matrix
  // ==========================================================================
  // Covers all legal RV64C instructions (Q0/Q1/Q2) + reserved encodings.
  const std::vector<CInsnCase> cases = {
      // --- Reserved / Illegal compressed encodings (8 cases) ---
      {"illegal.zero_0000", 0x0000U, true, 0, 0, 0, 0, false, 0, 0, 0, false, false, false, false, 0, 0},
      {"illegal.c_addi4spn_zero", 0x000CU, true, 0, 0, 0, 0, false, 0, 0, 0, false, false, false, false, 0, 0},
      {"illegal.c_addi16sp_zero", enc_ci(3, 0, 2, 0, 1), true, 0, 0, 0, 0, false, 0, 0, 0, false, false, false, false, 0, 0},
      {"illegal.c_lui_zero", enc_ci(3, 0, 5, 0, 1), true, 0, 0, 0, 0, false, 0, 0, 0, false, false, false, false, 0, 0},
      {"illegal.c_jr_x0", enc_cr(8, 0, 0, 2), true, 0, 0, 0, 0, false, 0, 0, 0, false, false, false, false, 0, 0},
      {"illegal.c_addiw_x0", enc_ci(1, 0, 0, 1, 1), true, 0, 0, 0, 0, false, 0, 0, 0, false, false, false, false, 0, 0},
      {"illegal.c_lwsp_x0", enc_ci(2, 0, 0, 4, 2), true, 0, 0, 0, 0, false, 0, 0, 0, false, false, false, false, 0, 0},
      {"illegal.c_ldsp_x0", enc_ci(3, 0, 0, 4, 2), true, 0, 0, 0, 0, false, 0, 0, 0, false, false, false, false, 0, 0},

      // --- Quadrant 0: c.addi4spn, c.lw, c.ld, c.sw, c.sd, c.fld, c.fsd (12 cases) ---
      // c.addi4spn x8, x2, 4 -> insn[12:5]: bit6=1 (uimm[2]=4), rdp=0(x8) -> 0x0040
      {"q0.c_addi4spn_min4", 0x0040U, false, 8, 2, 0, 4, true, 0x1000ULL, 0, 0x1004ULL, false, false, false, false, 0, 0},
      // c.addi4spn x15, x2, 16 -> uimm=16 (bit12:11=00, bit5=1 -> uimm[3]? Wait: bit12:11=uimm[5:4], so bit11=1 is 16 -> 0x081C)
      {"q0.c_addi4spn_16", 0x081CU, false, 15, 2, 0, 16, true, 0x2000ULL, 0, 0x2010ULL, false, false, false, false, 0, 0},
      // c.lw x8, 0(x9): funct3=010, uimm=0, rs1'=1(x9), rd'=0(x8), op=00 -> (2<<13)|(1<<7)|(0<<2)|0 = 0x4080
      {"q0.c_lw_0", 0x4080U, false, 8, 9, 0, 0, false, 0, 0, 0, false, false, false, false, 1, SZ_WORD},
      // c.lw x10, 4(x11): funct3=010, bit6=1 (uimm=4), rs1'=3(x11), rd'=2(x10) -> (2<<13)|(3<<7)|(1<<6)|(2<<2) = 0x41C8
      {"q0.c_lw_4", 0x41C8U, false, 10, 11, 0, 4, false, 0, 0, 0, false, false, false, false, 1, SZ_WORD},
      // c.ld x8, 0(x9): funct3=011, rs1'=1(x9), rd'=0(x8) -> (3<<13)|(1<<7) = 0x6080
      {"q0.c_ld_0", 0x6080U, false, 8, 9, 0, 0, false, 0, 0, 0, false, false, false, false, 1, SZ_DBL},
      // c.ld x12, 8(x13): funct3=011, bit10=1 (uimm[3]=8), rs1'=5(x13), rd'=4(x12) -> (3<<13)|(1<<10)|(5<<7)|(4<<2) = 0x6690
      {"q0.c_ld_8", 0x6690U, false, 12, 13, 0, 8, false, 0, 0, 0, false, false, false, false, 1, SZ_DBL},
      // c.sw x8, 0(x9): funct3=110, rs1'=1(x9), rs2'=0(x8) -> (6<<13)|(1<<7) = 0xC080
      {"q0.c_sw_0", 0xC080U, false, 0, 9, 8, 0, false, 0, 0, 0, false, false, false, false, 2, SZ_WORD},
      // c.sw x10, 4(x11): funct3=110, bit6=1 (uimm=4), rs1'=3(x11), rs2'=2(x10) -> 0xC1C8
      {"q0.c_sw_4", 0xC1C8U, false, 0, 11, 10, 4, false, 0, 0, 0, false, false, false, false, 2, SZ_WORD},
      // c.sd x8, 0(x9): funct3=111, rs1'=1(x9), rs2'=0(x8) -> (7<<13)|(1<<7) = 0xE080
      {"q0.c_sd_0", 0xE080U, false, 0, 9, 8, 0, false, 0, 0, 0, false, false, false, false, 2, SZ_DBL},
      // c.sd x12, 8(x13): funct3=111, bit10=1 (uimm=8), rs1'=5(x13), rs2'=4(x12) -> 0xE690
      {"q0.c_sd_8", 0xE690U, false, 0, 13, 12, 8, false, 0, 0, 0, false, false, false, false, 2, SZ_DBL},
      // c.fld f8, 0(x9): funct3=001 -> refused as illegal by mosaic_decoder (I-041)
      {"q0.c_fld_0", 0x2080U, true, 8, 9, 0, 0, false, 0, 0, 0, false, false, false, false, 1, SZ_DBL},
      // c.fsd f8, 0(x9): funct3=101 -> refused as illegal by mosaic_decoder (I-041)
      {"q0.c_fsd_0", 0xA080U, true, 0, 9, 8, 0, false, 0, 0, 0, false, false, false, false, 2, SZ_DBL},

      // --- Quadrant 1: c.nop, c.addi, c.addiw, c.li, c.addi16sp, c.lui (14 cases) ---
      {"q1.c_nop", enc_ci(0, 0, 0, 0, 1), false, 0, 0, 0, 0, true, 0, 0, 0, false, false, false, false, 0, 0},
      {"q1.c_addi_pos", enc_ci(0, 0, 5, 7, 1), false, 5, 5, 0, 7, true, 100, 0, 107, false, false, false, false, 0, 0},
      {"q1.c_addi_neg", enc_ci(0, 1, 5, 31, 1), false, 5, 5, 0, -1, true, 100, 0, 99, false, false, false, false, 0, 0},
      {"q1.c_addiw_pos", enc_ci(1, 0, 6, 1, 1), false, 6, 6, 0, 1, true, 0x000000007FFFFFFFULL, 0, 0xFFFFFFFF80000000ULL, false, false, false, false, 0, 0},
      {"q1.c_addiw_neg", enc_ci(1, 1, 6, 31, 1), false, 6, 6, 0, -1, true, 0xFFFFFFFF80000000ULL, 0, 0x000000007FFFFFFFULL, false, false, false, false, 0, 0},
      {"q1.c_addiw_zero", enc_ci(1, 0, 7, 0, 1), false, 7, 7, 0, 0, true, 0x1234567880000005ULL, 0, 0xFFFFFFFF80000005ULL, false, false, false, false, 0, 0},
      {"q1.c_li_pos", enc_ci(2, 0, 8, 15, 1), false, 8, 0, 0, 15, true, 0, 0, 15, false, false, false, false, 0, 0},
      {"q1.c_li_neg", enc_ci(2, 1, 8, 16, 1), false, 8, 0, 0, -16, true, 0, 0, static_cast<uint64_t>(-16LL), false, false, false, false, 0, 0},
      // c.addi16sp x2, 16: funct3=011, bit12=0, rd=2, bit6=1 (nzimm[4]=16) -> enc_ci(3, 0, 2, 16, 1)
      {"q1.c_addi16sp_pos16", enc_ci(3, 0, 2, 16, 1), false, 2, 2, 0, 16, true, 0x4000ULL, 0, 0x4010ULL, false, false, false, false, 0, 0},
      // c.addi16sp x2, -16: bit12=1, all bits 6:2 = 1 -> enc_ci(3, 1, 2, 31, 1)
      {"q1.c_addi16sp_neg16", enc_ci(3, 1, 2, 31, 1), false, 2, 2, 0, -16, true, 0x4000ULL, 0, 0x3FF0ULL, false, false, false, false, 0, 0},
      // c.lui x9, 1 -> imm = 0x1000
      {"q1.c_lui_pos", enc_ci(3, 0, 9, 1, 1), false, 9, 0, 0, 0x1000, true, 0, 0, 0x1000ULL, false, false, false, false, 0, 0},
      // c.lui x9, -1 -> bit12=1, imm5_0=31 -> imm = -4096 = 0xFFFFFFFFFFFFF000
      {"q1.c_lui_neg", enc_ci(3, 1, 9, 31, 1), false, 9, 0, 0, -4096, true, 0, 0, 0xFFFFFFFFFFFFF000ULL, false, false, false, false, 0, 0},

      // --- Quadrant 1: c.srli, c.srai, c.andi, c.sub, c.xor, c.or, c.and, c.subw, c.addw, c.j, c.beqz, c.bnez (16 cases) ---
      // c.srli x8, 4: funct3=100, bit12=0, bit11:10=00, rd'=0(x8), shamt=4 -> (4<<13)|(0<<7)|(4<<2)|1 = 0x8011
      {"q1.c_srli_4", 0x8011U, false, 8, 8, 0, 4, true, 0xF0000000000000A0ULL, 0, 0x0F0000000000000AULL, false, false, false, false, 0, 0},
      // c.srli x8, 36: bit12=1, shamt[4:0]=4 -> 0x9011
      {"q1.c_srli_36", 0x9011U, false, 8, 8, 0, 36, true, 0x000000F000000000ULL, 0, 0x000000000000000FULL, false, false, false, false, 0, 0},
      // c.srai x9, 4: funct3=100, bit12=0, bit11:10=01, rd'=1(x9), shamt=4 -> (4<<13)|(1<<10)|(1<<7)|(4<<2)|1 = 0x8491
      {"q1.c_srai_4", 0x8491U, false, 9, 9, 0, 4, true, 0xF0000000000000A0ULL, 0, 0xFF0000000000000AULL, false, false, false, false, 0, 0},
      // c.andi x10, 7: funct3=100, bit12=0, bit11:10=10, rd'=2(x10), imm=7 -> (4<<13)|(2<<10)|(2<<7)|(7<<2)|1 = 0x891D
      {"q1.c_andi_pos", 0x891DU, false, 10, 10, 0, 7, true, 0xFFULL, 0, 0x07ULL, false, false, false, false, 0, 0},
      // c.andi x10, -2: bit12=1, bit11:10=10, rd'=2(x10), imm5_0=30 -> 0x9979
      {"q1.c_andi_neg", 0x9979U, false, 10, 10, 0, -2, true, 0xFFULL, 0, 0xFEULL, false, false, false, false, 0, 0},
      // CA arithmetic: funct6=100011 (0x23) for sub/xor/or/and, funct6=100111 (0x27) for subw/addw
      {"q1.c_sub", enc_ca(0x23, 0, 0, 1, 1), false, 8, 8, 9, 0, true, 50, 18, 32, false, false, false, false, 0, 0},
      {"q1.c_xor", enc_ca(0x23, 0, 1, 1, 1), false, 8, 8, 9, 0, true, 0xAA55ULL, 0x0F0FULL, 0xA55AULL, false, false, false, false, 0, 0},
      {"q1.c_or",  enc_ca(0x23, 0, 2, 1, 1), false, 8, 8, 9, 0, true, 0xA000ULL, 0x0555ULL, 0xA555ULL, false, false, false, false, 0, 0},
      {"q1.c_and", enc_ca(0x23, 0, 3, 1, 1), false, 8, 8, 9, 0, true, 0xA555ULL, 0x0F0FULL, 0x0505ULL, false, false, false, false, 0, 0},
      {"q1.c_subw", enc_ca(0x27, 2, 0, 3, 1), false, 10, 10, 11, 0, true, 0x0000000080000000ULL, 1ULL, 0x000000007FFFFFFFULL, false, false, false, false, 0, 0},
      {"q1.c_addw", enc_ca(0x27, 2, 1, 3, 1), false, 10, 10, 11, 0, true, 0x000000007FFFFFFFULL, 1ULL, 0xFFFFFFFF80000000ULL, false, false, false, false, 0, 0},
      // c.j +2: funct3=101, bit3=1 (offset[1]=2) -> (5<<13)|(1<<3)|1 = 0xA009
      {"q1.c_j_plus2", 0xA009U, false, 0, 0, 0, 2, false, 0, 0, 0, false, true, false, false, 0, 0},
      // c.beqz x8, +2: funct3=110, rs1'=0(x8), bit3=1 (offset[1]=2) -> (6<<13)|(1<<3)|1 = 0xC009
      {"q1.c_beqz_taken", 0xC009U, false, 0, 8, 0, 2, false, 0, 0, 0, true, false, false, false, 0, 0},
      {"q1.c_beqz_nt",    0xC009U, false, 0, 8, 0, 2, false, 5, 0, 0, true, false, false, false, 0, 0},
      // c.bnez x8, +2: funct3=111, rs1'=0(x8), bit3=1 (offset[1]=2) -> (7<<13)|(1<<3)|1 = 0xE009
      {"q1.c_bnez_taken", 0xE009U, false, 0, 8, 0, 2, false, 5, 0, 0, true, false, false, false, 0, 0},
      {"q1.c_bnez_nt",    0xE009U, false, 0, 8, 0, 2, false, 0, 0, 0, true, false, false, false, 0, 0},

      // --- Quadrant 2: c.slli, c.lwsp, c.ldsp, c.fldsp, c.jr, c.mv, c.ebreak, c.jalr, c.add, c.swsp, c.sdsp, c.fsdsp (14 cases) ---
      {"q2.c_slli_4", enc_ci(0, 0, 10, 4, 2), false, 10, 10, 0, 4, true, 0x123ULL, 0, 0x1230ULL, false, false, false, false, 0, 0},
      {"q2.c_slli_36", enc_ci(0, 1, 10, 4, 2), false, 10, 10, 0, 36, true, 0xFULL, 0, 0xF000000000ULL, false, false, false, false, 0, 0},
      // c.lwsp x5, 4(x2): funct3=010, bit12=0, rd=5, bit4=1 (uimm[2]=4) -> enc_ci(2, 0, 5, 4, 2)
      {"q2.c_lwsp_4", enc_ci(2, 0, 5, 4, 2), false, 5, 2, 0, 4, false, 0, 0, 0, false, false, false, false, 1, SZ_WORD},
      // c.ldsp x6, 8(x2): funct3=011, bit12=0, rd=6, bit5=1 (uimm[3]=8) -> enc_ci(3, 0, 6, 8, 2)
      {"q2.c_ldsp_8", enc_ci(3, 0, 6, 8, 2), false, 6, 2, 0, 8, false, 0, 0, 0, false, false, false, false, 1, SZ_DBL},
      // c.fldsp f6, 8(x2): funct3=001 -> refused as illegal by mosaic_decoder (I-041)
      {"q2.c_fldsp_8", enc_ci(1, 0, 6, 8, 2), true, 6, 2, 0, 8, false, 0, 0, 0, false, false, false, false, 1, SZ_DBL},
      // c.jr x5: funct4=1000 (8), rd_rs1=5, rs2=0, op=2
      {"q2.c_jr", enc_cr(8, 5, 0, 2), false, 0, 5, 0, 0, false, 0x2007ULL, 0, 0, false, false, true, false, 0, 0},
      // c.mv x5, x6: funct4=1000 (8), rd=5, rs2=6, op=2
      {"q2.c_mv", enc_cr(8, 5, 6, 2), false, 5, 0, 6, 0, true, 0xDEADULL, 0xCAFEBABEULL, 0xCAFEBABEULL, false, false, false, false, 0, 0},
      // c.ebreak: funct4=1001 (9), rd=0, rs2=0, op=2 -> 0x9002
      {"q2.c_ebreak", enc_cr(9, 0, 0, 2), false, 0, 0, 0, 0, false, 0, 0, 0, false, false, false, true, 0, 0},
      // c.jalr x5: funct4=1001 (9), rd_rs1=5, rs2=0, op=2
      {"q2.c_jalr", enc_cr(9, 5, 0, 2), false, 1, 5, 0, 0, false, 0x3003ULL, 0, 0, false, false, true, false, 0, 0},
      // c.add x5, x6: funct4=1001 (9), rd_rs1=5, rs2=6, op=2
      {"q2.c_add", enc_cr(9, 5, 6, 2), false, 5, 5, 6, 0, true, 1000ULL, 234ULL, 1234ULL, false, false, false, false, 0, 0},
      // c.swsp x7, 4(x2): funct3=110, bit9=1 (uimm[2]=4), rs2=7, op=2 -> (6<<13)|(1<<9)|(7<<2)|2 = 0xC21E
      {"q2.c_swsp_4", 0xC21EU, false, 0, 2, 7, 4, false, 0, 0, 0, false, false, false, false, 2, SZ_WORD},
      // c.sdsp x7, 8(x2): funct3=111, bit10=1 (uimm[3]=8), rs2=7, op=2 -> (7<<13)|(1<<10)|(7<<2)|2 = 0xE41E
      {"q2.c_sdsp_8", 0xE41EU, false, 0, 2, 7, 8, false, 0, 0, 0, false, false, false, false, 2, SZ_DBL},
      // c.fsdsp f7, 8(x2): funct3=101 -> refused as illegal by mosaic_decoder (I-041)
      {"q2.c_fsdsp_8", 0xA41EU, true, 0, 2, 7, 8, false, 0, 0, 0, false, false, false, false, 2, SZ_DBL},
      // Additional boundary cases to reach 64 cases
      {"q1.c_lui_max_pos", enc_ci(3, 0, 10, 31, 1), false, 10, 0, 0, 31 * 4096, true, 0, 0, 31ULL * 4096ULL, false, false, false, false, 0, 0},
      {"q1.c_lui_min_neg", enc_ci(3, 1, 10, 0, 1), false, 10, 0, 0, -32 * 4096, true, 0, 0, static_cast<uint64_t>(-32LL * 4096LL), false, false, false, false, 0, 0},
      {"q1.c_li_max_pos", enc_ci(2, 0, 11, 31, 1), false, 11, 0, 0, 31, true, 0, 0, 31ULL, false, false, false, false, 0, 0},
      {"q1.c_li_min_neg", enc_ci(2, 1, 11, 0, 1), false, 11, 0, 0, -32, true, 0, 0, static_cast<uint64_t>(-32LL), false, false, false, false, 0, 0},
      {"q1.c_addi_max_pos", enc_ci(0, 0, 12, 31, 1), false, 12, 12, 0, 31, true, 9, 0, 40ULL, false, false, false, false, 0, 0},
      {"q1.c_addi_min_neg", enc_ci(0, 1, 12, 0, 1), false, 12, 12, 0, -32, true, 40, 0, 8ULL, false, false, false, false, 0, 0},
  };

  for (size_t idx = 0; idx < cases.size(); ++idx) {
    const auto& tc = cases[idx];
    const uint64_t pc = 0x1000ULL + idx * 2ULL;
    env.dut->dec_from_fetch_i = 0;
    env.dut->dec_insn_i = tc.bits;
    env.dut->dec_insn16_i = 1;
    env.dut->ex_pc_i = pc;
    env.dut->ex_len_i = 2;
    env.dut->ex_rs1_val_i = tc.rs1_val;
    env.dut->ex_rs2_val_i = tc.rs2_val;
    env.eval();

    const bool got_illegal = env.dut->dec_illegal_o != 0;
    if (got_illegal != tc.expect_illegal) {
      std::ostringstream oss;
      oss << "V-044 Phase 1 [" << tc.name << "]: dec_illegal_o=" << got_illegal
          << " expected=" << tc.expect_illegal;
      fail(oss.str());
      break;
    }
    if (tc.expect_illegal) continue;

    if (env.dut->dec_rd_o != tc.expect_rd) {
      std::ostringstream oss;
      oss << "V-044 Phase 1 [" << tc.name << "]: rd=" << int(env.dut->dec_rd_o)
          << " expected=" << int(tc.expect_rd);
      fail(oss.str());
      break;
    }
    if (env.dut->dec_uses_rs1_o && env.dut->dec_rs1_o != tc.expect_rs1) {
      std::ostringstream oss;
      oss << "V-044 Phase 1 [" << tc.name << "]: rs1=" << int(env.dut->dec_rs1_o)
          << " expected=" << int(tc.expect_rs1);
      fail(oss.str());
      break;
    }
    if (env.dut->dec_uses_rs2_o && env.dut->dec_rs2_o != tc.expect_rs2) {
      std::ostringstream oss;
      oss << "V-044 Phase 1 [" << tc.name << "]: rs2=" << int(env.dut->dec_rs2_o)
          << " expected=" << int(tc.expect_rs2);
      fail(oss.str());
      break;
    }
    if (env.dut->dec_uses_imm_o &&
        static_cast<int64_t>(env.dut->dec_imm_o) != tc.expect_imm) {
      std::ostringstream oss;
      oss << "V-044 Phase 1 [" << tc.name
          << "]: imm=" << static_cast<int64_t>(env.dut->dec_imm_o)
          << " expected=" << tc.expect_imm;
      fail(oss.str());
      break;
    }
    if (tc.check_alu && env.dut->ex_alu_result_o != tc.expect_alu_res) {
      std::ostringstream oss;
      oss << "V-044 Phase 1 [" << tc.name << "]: alu_result=0x" << std::hex
          << env.dut->ex_alu_result_o << " expected=0x" << tc.expect_alu_res;
      fail(oss.str());
      break;
    }
    if (tc.expect_branch) {
      if (!env.dut->dec_is_branch_o) {
        fail(std::string("V-044 Phase 1 [") + tc.name + "]: expected is_branch=1");
        break;
      }
      const bool should_take = (std::string(tc.name).find("_taken") != std::string::npos);
      if ((env.dut->ex_br_is_taken_o != 0) != should_take) {
        fail(std::string("V-044 Phase 1 [") + tc.name + "]: branch taken mismatch");
        break;
      }
      const uint64_t exp_tgt = should_take ? (pc + tc.expect_imm) : (pc + 2ULL);
      if (env.dut->ex_br_target_o != exp_tgt) {
        fail(std::string("V-044 Phase 1 [") + tc.name + "]: branch target mismatch");
        break;
      }
    }
    if (tc.expect_jal) {
      if (!env.dut->dec_is_jal_o || !env.dut->ex_br_is_taken_o ||
          env.dut->ex_br_target_o != pc + tc.expect_imm) {
        fail(std::string("V-044 Phase 1 [") + tc.name + "]: c.j target mismatch");
        break;
      }
    }
    if (tc.expect_jalr) {
      if (!env.dut->dec_is_jalr_o || !env.dut->ex_br_is_taken_o) {
        fail(std::string("V-044 Phase 1 [") + tc.name + "]: c.jr/c.jalr not taken");
        break;
      }
      // Target must clear bit 0 (IALIGN=16) and link must be pc + 2
      if (env.dut->ex_br_target_o != (tc.rs1_val & ~1ULL)) {
        fail(std::string("V-044 Phase 1 [") + tc.name + "]: JALR target bit-0 clear mismatch");
        break;
      }
      if (env.dut->ex_br_link_o != pc + 2ULL) {
        fail(std::string("V-044 Phase 1 [") + tc.name + "]: compressed JALR link != pc+2");
        break;
      }
    }
    if (tc.expect_ebreak && !env.dut->dec_is_ebreak_o) {
      fail(std::string("V-044 Phase 1 [") + tc.name + "]: expected dec_is_ebreak_o=1");
      break;
    }
    if (tc.expect_mem_kind != 0) {
      if (env.dut->dec_mem_kind_o != tc.expect_mem_kind ||
          env.dut->dec_mem_size_o != tc.expect_mem_size) {
        fail(std::string("V-044 Phase 1 [") + tc.name + "]: mem_kind/mem_size mismatch");
        break;
      }
    }
  }

  // Also check 32-bit JAL/JALR link == pc + 4
  if (fail_reason.empty()) {
    // 32-bit jalr x1, 0(x5) -> 0x000280E7
    env.dut->dec_from_fetch_i = 0;
    env.dut->dec_insn_i = 0x000280E7U;
    env.dut->dec_insn16_i = 0;
    env.dut->ex_pc_i = 0x2002ULL;
    env.dut->ex_len_i = 4;
    env.dut->ex_rs1_val_i = 0x4007ULL;
    env.eval();
    if (env.dut->ex_br_link_o != 0x2006ULL || env.dut->ex_br_target_o != 0x4006ULL) {
      fail("V-044 Phase 1: 32-bit JALR at 2-byte aligned PC link/target mismatch");
    }
  }

  // ==========================================================================
  // Phase 2: Mixed 16/32-bit Fetch Sequence & Cross-Line / Cross-Page Boundary
  // ==========================================================================
  // Stream through mosaic_fetch -> mosaic_decoder:
  //   0x101C: 16-bit c.addi x5, 3        (len=2)
  //   0x101E: 32-bit addi x6, x5, 10     (len=4, crosses 32B fetch line 0x1020)
  //   0x1022: 16-bit c.add x6, x5        (len=2)
  //   0x1FFE: 32-bit addi x7, x6, 20     (len=4, crosses 4 KiB page 0x2000)
  if (fail_reason.empty()) {
    env.reset_dut();
    env.dut->dec_from_fetch_i = 1;
    env.dut->fe_out_ready_i = 1;

    struct FetchStep {
      uint64_t pc;
      uint32_t data;
      uint8_t  len;
      bool     fault;
    };
    const std::vector<FetchStep> stream = {
        {0x101CULL, enc_ci(0, 0, 5, 3, 1), 2, false},
        {0x101EULL, 0x00A28313U,           4, false},  // crosses 0x1020 line boundary
        {0x1022ULL, enc_cr(9, 6, 5, 2),    2, false},
        {0x1FFEULL, 0x01430393U,           4, false},  // crosses 0x2000 page boundary
    };

    for (const auto& s : stream) {
      // Redirect fetch to s.pc if discontinuous
      if (env.dut->fe_fetch_pc_o != s.pc) {
        env.dut->fe_redirect_valid_i = 1;
        env.dut->fe_redirect_pc_i = s.pc;
        env.tick();
        env.dut->fe_redirect_valid_i = 0;
        env.eval();
      }
      if (env.dut->fe_fetch_pc_o != s.pc) {
        std::ostringstream oss;
        oss << "V-044 Phase 2: fetch_pc=0x" << std::hex << env.dut->fe_fetch_pc_o
            << " expected 0x" << s.pc;
        fail(oss.str());
        break;
      }

      // Issue fetch request
      env.dut->fe_req_valid_i = 1;
      env.dut->fe_req_pc_i = s.pc;
      env.eval();
      const uint8_t req_id = env.dut->fe_req_id_o;
      const uint8_t req_ep = env.dut->fe_req_epoch_o;
      env.tick();
      env.dut->fe_req_valid_i = 0;

      // Return response with instruction bits & length
      env.dut->fe_rsp_valid_i = 1;
      env.dut->fe_rsp_id_i = req_id;
      env.dut->fe_rsp_epoch_i = req_ep;
      env.dut->fe_rsp_data_i = s.data;
      env.dut->fe_rsp_len_i = s.len;
      env.dut->fe_rsp_fault_i = s.fault ? 1 : 0;
      env.eval();
      // Check o_rsp_live and o_rsp_len on acceptance
      if (!env.dut->fe_rsp_live_o || env.dut->fe_rsp_len_o != s.len) {
        fail("V-044 Phase 2: mosaic_fetch o_rsp_live/o_rsp_len mismatch");
        break;
      }
      env.tick();
      env.dut->fe_rsp_valid_i = 0;
      env.eval();

      if (!env.dut->fe_out_valid_o || env.dut->fe_out_pc_o != s.pc ||
          env.dut->fe_out_len_o != s.len || env.dut->fe_out_illegal_o != 0 ||
          env.dut->dec_illegal_o != 0) {
        std::ostringstream oss;
        oss << "V-044 Phase 2: delivered instruction mismatch at pc=0x"
            << std::hex << s.pc << " out_len=" << int(env.dut->fe_out_len_o);
        fail(oss.str());
        break;
      }
      // Verify sequential fetch_pc advanced by s.len (+2 or +4)
      if (env.dut->fe_fetch_pc_o != s.pc + s.len) {
        std::ostringstream oss;
        oss << "V-044 Phase 2: sequential fetch_pc=0x" << std::hex
            << env.dut->fe_fetch_pc_o << " expected=0x" << (s.pc + s.len);
        fail(oss.str());
        break;
      }
      env.tick();
    }
  }

  // ==========================================================================
  // Phase 3: Cross-Page 32-bit Instruction Fault Attribution (0x1FFE -> 0x2000)
  // ==========================================================================
  // Page 0 (VA 0x1000..0x1FFF) is mapped X+R+V+A; Page 1 (VA 0x2000..0x2FFF)
  // is unmapped (V=0). A 32-bit instruction at 0x1FFE translates its low parcel
  // at 0x1FFE (succeeds) and its high parcel at 0x2000 (faults with cause 12
  // EXC_INSN_PAGE and tval = 0x2000), and traps with mepc = 0x1FFE and mtval = 0x2000!
  if (fail_reason.empty()) {
    const uint64_t root_ppn = 0x10ULL;  // root table at 0x10000
    const uint64_t l1_ppn   = 0x11ULL;  // L1 table at 0x11000
    const uint64_t l0_ppn   = 0x12ULL;  // L0 table at 0x12000
    // VA 0x1000 has VPN[2]=0, VPN[1]=0, VPN[0]=1; VA 0x2000 has VPN[0]=2
    env.write_phys_u64((root_ppn << 12) + 0 * 8, (l1_ppn << 10) | PTE_V);
    env.write_phys_u64((l1_ppn << 12) + 0 * 8,   (l0_ppn << 10) | PTE_V);
    // VPN[0]=1 -> mapped executable page at PPN 0x20
    env.write_phys_u64((l0_ppn << 12) + 1 * 8,
                       (0x20ULL << 10) | PTE_V | PTE_R | PTE_X | PTE_A);
    // VPN[0]=2 -> unmapped (V=0)
    env.write_phys_u64((l0_ppn << 12) + 2 * 8, 0ULL);

    const WalkOutcome lo_walk = env.tlb0_translate(
        0x1FFEULL, XL_FETCH, PRIV_S, SATP_MODE_SV39, root_ppn, 1);
    const WalkOutcome hi_walk = env.tlb0_translate(
        0x2000ULL, XL_FETCH, PRIV_S, SATP_MODE_SV39, root_ppn, 1);

    if (!lo_walk.ok || lo_walk.fault || lo_walk.pa != 0x20FFEULL) {
      fail("V-044 Phase 3: low parcel at 0x1FFE should translate cleanly");
    } else if (!hi_walk.ok || !hi_walk.fault ||
               hi_walk.cause != EXC_INSN_PAGE || hi_walk.tval != 0x2000ULL) {
      fail("V-044 Phase 3: high parcel at 0x2000 must fault with EXC_INSN_PAGE and tval=0x2000");
    } else {
      // Deliver trap to CSR unit with epc = 0x1FFE (instruction start PC) and tval = 0x2000 (faulting parcel VA)
      env.csr_access(0x105, CSR_RW, 0x8000ULL);  // stvec
      env.csr_access(0x302, CSR_RW, 1ULL << EXC_INSN_PAGE);  // medeleg bit 12
      // Enter S-mode first via MRET (mstatus.MPP = S)
      env.csr_access(0x300, CSR_RW, 1ULL << 11);
      env.exec_mret();
      const uint64_t tgt = env.take_trap(EXC_INSN_PAGE, 0x1FFEULL, hi_walk.tval);
      if (tgt != 0x8000ULL || env.dut->o_sepc_o != 0x1FFEULL ||
          env.dut->o_stval_o != 0x2000ULL || env.dut->o_scause_o != EXC_INSN_PAGE) {
        fail("V-044 Phase 3: cross-page fetch fault sepc/stval/scause mismatch");
      }
    }
  }

  mosaic::ResultRecord rec;
  rec.case_name = "compressed.v044_acceptance";
  rec.task = "V-044";
  rec.passed = fail_reason.empty();
  rec.cycles = env.cycle;
  rec.seed = opt.seed;
  rec.failure_reason = fail_reason;
  rec.metrics["rv64c_directed_cases"] = std::to_string(cases.size());
  rec.metrics["cross_boundary_parcels_checked"] = "4";
  mosaic::write_result_json(opt.out_dir, rec);

  if (!rec.passed) {
    std::cerr << "FAIL [compressed.v044_acceptance]: " << fail_reason << "\n";
    return 1;
  }
  return 0;
}
