// ============================================================================
// tb_v041_formal_rvfi_scalar.cpp -- V-041 (CASE=formal.rvfi_scalar)
//
// Verifies the scalar RVFI bridge, the 5 hardware RVFI formal properties
// (order monotonicity, x0 immutability, PC causality, register read-after-write
// causality, and instruction-level functional specification against
// mosaic_alu / mosaic_branch_cmp / mosaic_branch_target), non-intrusive
// trace-wrapper equivalence between u_core_plain and u_core_rvfi, and all 8
// reachability covers.
// ============================================================================

#include "Vmosaic_formal_coverage_tb.h"
#include "formal_coverage_common.h"

namespace {

using namespace mosaic_formal_cov;

void RunRvfiScalarSuite(FormalCoverageHarness& h) {
  // 1. Setup trap vector mtvec = 0x80000200
  h.Check(h.RunScalarInsn(EncodeU(0x80000000u, 1, 0x37)),
          "V-041: LUI x1, 0x80000000 retires");
  h.Check(h.RunScalarInsn(EncodeI(0x200, 1, 0x0, 1, 0x13)),
          "V-041: ADDI x1, x1, 0x200 retires");
  h.Check(h.RunScalarInsn(EncodeI(0x305, 1, 0x1, 0, 0x73)),
          "V-041: CSRRW x0, mtvec, x1 retires");

  // 2. Exercise x0 writes across ALU-imm, ALU-reg, LUI, AUIPC
  h.Check(h.RunScalarInsn(EncodeI(123, 0, 0x0, 0, 0x13)),
          "V-041: ADDI x0, x0, 123 retires");
  h.Check(h.RunScalarInsn(EncodeU(0x12345000u, 0, 0x37)),
          "V-041: LUI x0, 0x12345000 retires");

  // 3. Exercise all OP-IMM & OP-IMM-32 instructions + register causality chains
  h.Check(h.RunScalarInsn(EncodeI(100, 0, 0x0, 2, 0x13)),
          "V-041: ADDI x2, x0, 100");
  h.Check(h.RunScalarInsn(EncodeI(-50, 2, 0x0, 3, 0x13)),
          "V-041: ADDI x3, x2, -50 (RAW x2->x3)");
  h.Check(h.RunScalarInsn(EncodeI(60, 3, 0x2, 4, 0x13)),
          "V-041: SLTI x4, x3, 60");
  h.Check(h.RunScalarInsn(EncodeI(60, 3, 0x3, 5, 0x13)),
          "V-041: SLTIU x5, x3, 60");
  h.Check(h.RunScalarInsn(EncodeI(0x55, 3, 0x4, 6, 0x13)),
          "V-041: XORI x6, x3, 0x55");
  h.Check(h.RunScalarInsn(EncodeI(0x0F, 6, 0x6, 7, 0x13)),
          "V-041: ORI x7, x6, 0x0F");
  h.Check(h.RunScalarInsn(EncodeI(0x3F, 7, 0x7, 8, 0x13)),
          "V-041: ANDI x8, x7, 0x3F");
  h.Check(h.RunScalarInsn(EncodeI(4, 8, 0x1, 9, 0x13)),
          "V-041: SLLI x9, x8, 4");
  h.Check(h.RunScalarInsn(EncodeI(2, 9, 0x5, 10, 0x13)),
          "V-041: SRLI x10, x9, 2");
  h.Check(h.RunScalarInsn(EncodeI((0x20 << 5) | 2, 9, 0x5, 11, 0x13)),
          "V-041: SRAI x11, x9, 2");
  h.Check(h.RunScalarInsn(EncodeI(15, 11, 0x0, 12, 0x1B)),
          "V-041: ADDIW x12, x11, 15");
  h.Check(h.RunScalarInsn(EncodeI(3, 12, 0x1, 13, 0x1B)),
          "V-041: SLLIW x13, x12, 3");
  h.Check(h.RunScalarInsn(EncodeI(1, 13, 0x5, 14, 0x1B)),
          "V-041: SRLIW x14, x13, 1");
  h.Check(h.RunScalarInsn(EncodeI((0x20 << 5) | 1, 14, 0x5, 15, 0x1B)),
          "V-041: SRAIW x15, x14, 1");

  // 4. Exercise OP & OP-32 register instructions
  h.Check(h.RunScalarInsn(EncodeR(0x00, 3, 2, 0x0, 16, 0x33)),
          "V-041: ADD x16, x2, x3");
  h.Check(h.RunScalarInsn(EncodeR(0x20, 3, 16, 0x0, 17, 0x33)),
          "V-041: SUB x17, x16, x3");
  h.Check(h.RunScalarInsn(EncodeR(0x00, 4, 17, 0x1, 18, 0x33)),
          "V-041: SLL x18, x17, x4");
  h.Check(h.RunScalarInsn(EncodeR(0x00, 16, 3, 0x2, 19, 0x33)),
          "V-041: SLT x19, x3, x16");
  h.Check(h.RunScalarInsn(EncodeR(0x00, 16, 3, 0x3, 20, 0x33)),
          "V-041: SLTU x20, x3, x16");
  h.Check(h.RunScalarInsn(EncodeR(0x00, 7, 6, 0x4, 21, 0x33)),
          "V-041: XOR x21, x6, x7");
  h.Check(h.RunScalarInsn(EncodeR(0x00, 4, 18, 0x5, 22, 0x33)),
          "V-041: SRL x22, x18, x4");
  h.Check(h.RunScalarInsn(EncodeR(0x20, 4, 18, 0x5, 23, 0x33)),
          "V-041: SRA x23, x18, x4");
  h.Check(h.RunScalarInsn(EncodeR(0x00, 8, 7, 0x6, 24, 0x33)),
          "V-041: OR x24, x7, x8");
  h.Check(h.RunScalarInsn(EncodeR(0x00, 8, 7, 0x7, 25, 0x33)),
          "V-041: AND x25, x7, x8");
  h.Check(h.RunScalarInsn(EncodeR(0x00, 3, 2, 0x0, 26, 0x3B)),
          "V-041: ADDW x26, x2, x3");
  h.Check(h.RunScalarInsn(EncodeR(0x20, 3, 2, 0x0, 27, 0x3B)),
          "V-041: SUBW x27, x2, x3");
  h.Check(h.RunScalarInsn(EncodeR(0x00, 4, 26, 0x1, 28, 0x3B)),
          "V-041: SLLW x28, x26, x4");
  h.Check(h.RunScalarInsn(EncodeR(0x00, 4, 28, 0x5, 29, 0x3B)),
          "V-041: SRLW x29, x28, x4");
  h.Check(h.RunScalarInsn(EncodeR(0x20, 4, 28, 0x5, 30, 0x3B)),
          "V-041: SRAW x30, x28, x4");

  // 5. Exercise AUIPC, branches (taken & not-taken), JAL, JALR
  h.Check(h.RunScalarInsn(EncodeU(0x00010000u, 31, 0x17)),
          "V-041: AUIPC x31, 0x10");
  // Taken branch: BEQ x2, x2, +8
  h.Check(h.RunScalarInsn(EncodeB(8, 2, 2, 0x0)),
          "V-041: BEQ x2, x2, +8 (taken)");
  // Not-taken branch: BNE x2, x2, +8
  h.Check(h.RunScalarInsn(EncodeB(8, 2, 2, 0x1)),
          "V-041: BNE x2, x2, +8 (not-taken)");
  // BLT taken: BLT x3(50), x2(100), +12
  h.Check(h.RunScalarInsn(EncodeB(12, 2, 3, 0x4)),
          "V-041: BLT x3, x2, +12 (taken)");
  // BGE taken: BGE x2(100), x3(50), +8
  h.Check(h.RunScalarInsn(EncodeB(8, 3, 2, 0x5)),
          "V-041: BGE x2, x3, +8 (taken)");
  // JAL and JALR
  h.Check(h.RunScalarInsn(EncodeJ(16, 1)),
          "V-041: JAL x1, +16");
  h.Check(h.RunScalarInsn(EncodeI(5, 1, 0x0, 1, 0x67)),
          "V-041: JALR x1, 5(x1) clears bit 0");

  // 6. Exercise Load and Store
  h.Check(h.RunScalarInsn(EncodeU(0x80001000u, 10, 0x37)),
          "V-041: LUI x10, 0x80001000");
  h.Check(h.RunScalarMemInsn(EncodeS(0, 2, 10, 0x3), 0ULL, false),
          "V-041: SD x2, 0(x10)");
  h.Check(h.RunScalarMemInsn(EncodeI(0, 10, 0x3, 11, 0x03), 0xCAFEBABE12345678ULL, false),
          "V-041: LD x11, 0(x10)");
  // Read x11 in next ALU instruction to verify load-to-use register causality
  h.Check(h.RunScalarInsn(EncodeI(1, 11, 0x0, 12, 0x13)),
          "V-041: ADDI x12, x11, 1 (load-to-use causality)");

  // 7. Exercise synchronous trap (illegal instruction) and post-trap instruction
  h.Check(h.RunScalarInsn(0xFFFFFFFFu),
          "V-041: illegal instruction traps cleanly to mtvec");
  h.Check(h.RunScalarInsn(EncodeI(7, 0, 0x0, 13, 0x13)),
          "V-041: first trap-handler instruction at mtvec retires with exact PC causality");
}

}  // namespace

int main(int argc, char** argv) {
  FormalCoverageHarness h(argc, argv, "formal.rvfi_scalar");
  h.Reset();

  RunRvfiScalarSuite(h);

  const uint8_t inv_fail = h.dut->rvfi_inv_fail_mask_o;
  h.Check(h.dut->rvfi_equiv_fail_o == 0,
          "V-041: RVFI_EQUIV: RVFI trace wrapper is strictly non-intrusive (u_core_plain == u_core_rvfi)");
  h.Check((inv_fail & 0x01u) == 0,
          "V-041: RVFI_INV_1_ORDER: rvfi_order is strictly unique and contiguous (0, 1, 2, ...)");
  h.Check((inv_fail & 0x02u) == 0,
          "V-041: RVFI_INV_2_X0: x0 reads/writes are hardwired 0 and traps never write rd");
  h.Check((inv_fail & 0x04u) == 0,
          "V-041: RVFI_INV_3_PC_CAUSALITY: rvfi_pc_rdata matches previous rvfi_pc_wdata across sequential/branch/jump/trap");
  h.Check((inv_fail & 0x08u) == 0,
          "V-041: RVFI_INV_4_REG_CAUSALITY: rvfi_rs1_rdata/rvfi_rs2_rdata match exact architectural register state");
  h.Check((inv_fail & 0x10u) == 0,
          "V-041: RVFI_INV_5_INSN_SPEC: retired rd/pc match reference mosaic_alu, mosaic_branch_cmp, and mosaic_branch_target");
  h.Check(h.dut->rvfi_cover_hits_o == 0xFFu,
          "V-041: RVFI_COVER: all 8 scalar instruction & trap reachability covers hit (0xFF)");
  h.Check(h.dut->rvfi_retire_ctr_o >= 40u,
          "V-041: retired at least 40 instructions through RVFI monitor");

  char detail[256];
  std::snprintf(
      detail, sizeof(detail),
      "cycles=%llu checks=%llu retires=%u rvfi_checks=%u cover_mask=0x%02x",
      static_cast<unsigned long long>(h.cycle),
      static_cast<unsigned long long>(h.checks),
      static_cast<unsigned>(h.dut->rvfi_retire_ctr_o),
      static_cast<unsigned>(h.dut->rvfi_check_ctr_o),
      static_cast<unsigned>(h.dut->rvfi_cover_hits_o));
  return h.FinishPass(detail);
}
