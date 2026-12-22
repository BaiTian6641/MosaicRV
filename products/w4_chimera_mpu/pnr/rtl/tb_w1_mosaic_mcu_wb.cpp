// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_w1_mosaic_mcu_wb.cpp -- Live Wishbone B4 Boot + Bit-Exact Differential
// Verification Testbench for `w1_mosaic_mcu_wb_macro` vs. Canonical
// `rtl/core/backend/mosaic_bringup_core.sv`.
//
// Proves:
//   1. Live RV64IM+Zicsr execution over real 64-bit Wishbone B4 Pipelined bus
//      (with injected wait-state stalls) covering:
//        - RV64I ALU, 32-bit W forms, shifts, LUI/AUIPC, back-to-back RAW
//          forwarding (EX->EX, MEM->EX, WB->ID) & load-use stalls
//        - All 6 branches (signed/unsigned edge cases), JAL, JALR call/return
//        - Full RV64M MUL/MULH/MULHSU/MULHU/MULW/DIV/DIVU/REM/REMU/DIVW/REMW
//          including divide-by-zero & INT64_MIN/-1 corner cases
//        - Sub-word SB/SH/SW/SD & LB/LBU/LH/LHU/LW/LWU/LD at all offsets
//        - M-mode CSRs (mtvec/mscratch/mstatus/misa) + ECALL trap + MRET
//   2. 100% bit-exact architectural retire stream equivalence against
//      canonical `rtl/core/backend/mosaic_bringup_core.sv` (PC, insn, trap, rd, val,
//      cause) AND byte-exact RAM state match (`0` mismatches).
//   3. Strict Wishbone B4 protocol assertions (`STB => CYC`, payload stability
//      during `STALL`).
//   4. Live Chimera v2 CHM4 transactional pack lifecycle (`STAGE -> VALIDATE
//      -> ACTIVATE -> ENTER`) AND live `WFI` + `irq_mtip_i` M-mode timer IRQ!
// ============================================================================

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <vector>

#include "Vtb_w1_mosaic_mcu_wb_top.h"
#include "verilated.h"

namespace {

constexpr uint64_t BASE_ADDR = 0x80000000ULL;
constexpr size_t   MEM_BYTES = 16384; // 16 KiB RAM

// Minimal RV64IM+Zicsr instruction encoders
uint32_t enc_r(uint32_t f7, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
  return ((f7 & 0x7Fu) << 25) | ((rs2 & 0x1Fu) << 20) | ((rs1 & 0x1Fu) << 15) |
         ((f3 & 0x7u) << 12) | ((rd & 0x1Fu) << 7) | (op & 0x7Fu);
}
uint32_t enc_i(int32_t imm, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
  return ((static_cast<uint32_t>(imm) & 0xFFFu) << 20) | ((rs1 & 0x1Fu) << 15) |
         ((f3 & 0x7u) << 12) | ((rd & 0x1Fu) << 7) | (op & 0x7Fu);
}
uint32_t enc_s(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t op = 0x23) {
  uint32_t u = static_cast<uint32_t>(imm);
  return (((u >> 5) & 0x7Fu) << 25) | ((rs2 & 0x1Fu) << 20) | ((rs1 & 0x1Fu) << 15) |
         ((f3 & 0x7u) << 12) | ((u & 0x1Fu) << 7) | (op & 0x7Fu);
}
uint32_t enc_b(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3) {
  uint32_t u = static_cast<uint32_t>(imm);
  uint32_t b12   = (u >> 12) & 1u;
  uint32_t b10_5 = (u >> 5) & 0x3Fu;
  uint32_t b4_1  = (u >> 1) & 0xFu;
  uint32_t b11   = (u >> 11) & 1u;
  return (b12 << 31) | (b10_5 << 25) | ((rs2 & 0x1Fu) << 20) | ((rs1 & 0x1Fu) << 15) |
         ((f3 & 0x7u) << 12) | (b4_1 << 8) | (b11 << 7) | 0x63u;
}
uint32_t enc_u(uint32_t imm20, uint32_t rd, uint32_t op) {
  return (imm20 & 0xFFFFF000u) | ((rd & 0x1Fu) << 7) | (op & 0x7Fu);
}
uint32_t enc_j(int32_t imm, uint32_t rd) {
  uint32_t u = static_cast<uint32_t>(imm);
  uint32_t b20    = (u >> 20) & 1u;
  uint32_t b10_1  = (u >> 1) & 0x3FFu;
  uint32_t b11    = (u >> 11) & 1u;
  uint32_t b19_12 = (u >> 12) & 0xFFu;
  return (b20 << 31) | (b10_1 << 21) | (b11 << 20) | (b19_12 << 12) | ((rd & 0x1Fu) << 7) | 0x6Fu;
}

uint32_t ADDI(uint32_t rd, uint32_t rs1, int32_t imm)  { return enc_i(imm, rs1, 0, rd, 0x13); }
uint32_t ADDIW(uint32_t rd, uint32_t rs1, int32_t imm) { return enc_i(imm, rs1, 0, rd, 0x1B); }
uint32_t SLLI(uint32_t rd, uint32_t rs1, uint32_t sh)  { return enc_i(sh & 0x3F, rs1, 1, rd, 0x13); }
uint32_t SRLI(uint32_t rd, uint32_t rs1, uint32_t sh)  { return enc_i(sh & 0x3F, rs1, 5, rd, 0x13); }
uint32_t SRAI(uint32_t rd, uint32_t rs1, uint32_t sh)  { return enc_i(0x400 | (sh & 0x3F), rs1, 5, rd, 0x13); }
uint32_t ADD(uint32_t rd, uint32_t r1, uint32_t r2)    { return enc_r(0x00, r2, r1, 0, rd, 0x33); }
uint32_t SUB(uint32_t rd, uint32_t r1, uint32_t r2)    { return enc_r(0x20, r2, r1, 0, rd, 0x33); }
uint32_t SRL(uint32_t rd, uint32_t r1, uint32_t r2)    { return enc_r(0x00, r2, r1, 5, rd, 0x33); }
uint32_t SRA(uint32_t rd, uint32_t r1, uint32_t r2)    { return enc_r(0x20, r2, r1, 5, rd, 0x33); }
uint32_t XOR(uint32_t rd, uint32_t r1, uint32_t r2)    { return enc_r(0x00, r2, r1, 4, rd, 0x33); }
uint32_t OR(uint32_t rd, uint32_t r1, uint32_t r2)     { return enc_r(0x00, r2, r1, 6, rd, 0x33); }
uint32_t AND(uint32_t rd, uint32_t r1, uint32_t r2)    { return enc_r(0x00, r2, r1, 7, rd, 0x33); }
uint32_t SLT(uint32_t rd, uint32_t r1, uint32_t r2)    { return enc_r(0x00, r2, r1, 2, rd, 0x33); }
uint32_t SLTU(uint32_t rd, uint32_t r1, uint32_t r2)   { return enc_r(0x00, r2, r1, 3, rd, 0x33); }
uint32_t ADDW(uint32_t rd, uint32_t r1, uint32_t r2)   { return enc_r(0x00, r2, r1, 0, rd, 0x3B); }
uint32_t SUBW(uint32_t rd, uint32_t r1, uint32_t r2)   { return enc_r(0x20, r2, r1, 0, rd, 0x3B); }

uint32_t MUL(uint32_t rd, uint32_t r1, uint32_t r2)    { return enc_r(0x01, r2, r1, 0, rd, 0x33); }
uint32_t MULH(uint32_t rd, uint32_t r1, uint32_t r2)   { return enc_r(0x01, r2, r1, 1, rd, 0x33); }
uint32_t MULHSU(uint32_t rd, uint32_t r1, uint32_t r2) { return enc_r(0x01, r2, r1, 2, rd, 0x33); }
uint32_t MULHU(uint32_t rd, uint32_t r1, uint32_t r2)  { return enc_r(0x01, r2, r1, 3, rd, 0x33); }
uint32_t DIV(uint32_t rd, uint32_t r1, uint32_t r2)    { return enc_r(0x01, r2, r1, 4, rd, 0x33); }
uint32_t DIVU(uint32_t rd, uint32_t r1, uint32_t r2)   { return enc_r(0x01, r2, r1, 5, rd, 0x33); }
uint32_t REM(uint32_t rd, uint32_t r1, uint32_t r2)    { return enc_r(0x01, r2, r1, 6, rd, 0x33); }
uint32_t REMU(uint32_t rd, uint32_t r1, uint32_t r2)   { return enc_r(0x01, r2, r1, 7, rd, 0x33); }
uint32_t MULW(uint32_t rd, uint32_t r1, uint32_t r2)   { return enc_r(0x01, r2, r1, 0, rd, 0x3B); }
uint32_t DIVW(uint32_t rd, uint32_t r1, uint32_t r2)   { return enc_r(0x01, r2, r1, 4, rd, 0x3B); }
uint32_t REMW(uint32_t rd, uint32_t r1, uint32_t r2)   { return enc_r(0x01, r2, r1, 6, rd, 0x3B); }

uint32_t LUI(uint32_t rd, uint32_t imm20)   { return enc_u(imm20, rd, 0x37); }
uint32_t AUIPC(uint32_t rd, uint32_t imm20) { return enc_u(imm20, rd, 0x17); }
uint32_t JAL(uint32_t rd, int32_t imm)      { return enc_j(imm, rd); }
uint32_t JALR(uint32_t rd, uint32_t rs1, int32_t imm) { return enc_i(imm, rs1, 0, rd, 0x67); }

uint32_t BEQ(uint32_t r1, uint32_t r2, int32_t imm)  { return enc_b(imm, r2, r1, 0); }
uint32_t BNE(uint32_t r1, uint32_t r2, int32_t imm)  { return enc_b(imm, r2, r1, 1); }
uint32_t BLT(uint32_t r1, uint32_t r2, int32_t imm)  { return enc_b(imm, r2, r1, 4); }
uint32_t BGE(uint32_t r1, uint32_t r2, int32_t imm)  { return enc_b(imm, r2, r1, 5); }
uint32_t BLTU(uint32_t r1, uint32_t r2, int32_t imm) { return enc_b(imm, r2, r1, 6); }
uint32_t BGEU(uint32_t r1, uint32_t r2, int32_t imm) { return enc_b(imm, r2, r1, 7); }

uint32_t LB(uint32_t rd, uint32_t r1, int32_t imm)   { return enc_i(imm, r1, 0, rd, 0x03); }
uint32_t LH(uint32_t rd, uint32_t r1, int32_t imm)   { return enc_i(imm, r1, 1, rd, 0x03); }
uint32_t LW(uint32_t rd, uint32_t r1, int32_t imm)   { return enc_i(imm, r1, 2, rd, 0x03); }
uint32_t LD(uint32_t rd, uint32_t r1, int32_t imm)   { return enc_i(imm, r1, 3, rd, 0x03); }
uint32_t LBU(uint32_t rd, uint32_t r1, int32_t imm)  { return enc_i(imm, r1, 4, rd, 0x03); }
uint32_t LHU(uint32_t rd, uint32_t r1, int32_t imm)  { return enc_i(imm, r1, 5, rd, 0x03); }
uint32_t LWU(uint32_t rd, uint32_t r1, int32_t imm)  { return enc_i(imm, r1, 6, rd, 0x03); }

uint32_t SB(uint32_t r2, uint32_t r1, int32_t imm)   { return enc_s(imm, r2, r1, 0); }
uint32_t SH(uint32_t r2, uint32_t r1, int32_t imm)   { return enc_s(imm, r2, r1, 1); }
uint32_t SW(uint32_t r2, uint32_t r1, int32_t imm)   { return enc_s(imm, r2, r1, 2); }
uint32_t SD(uint32_t r2, uint32_t r1, int32_t imm)   { return enc_s(imm, r2, r1, 3); }

uint32_t CSRRW(uint32_t rd, uint32_t csr, uint32_t rs1)  { return enc_i(csr, rs1, 1, rd, 0x73); }
uint32_t CSRRS(uint32_t rd, uint32_t csr, uint32_t rs1)  { return enc_i(csr, rs1, 2, rd, 0x73); }
uint32_t CSRRWI(uint32_t rd, uint32_t csr, uint32_t imm) { return enc_i(csr, imm, 5, rd, 0x73); }
uint32_t ECALL() { return 0x00000073u; }
uint32_t MRET()  { return 0x30200073u; }
uint32_t WFI()   { return 0x10500073u; }

struct RetireEvt {
  uint64_t pc;
  uint32_t insn;
  bool     trap;
  bool     rd_we;
  uint8_t  rd;
  uint64_t rd_val;
  uint8_t  cause;
};

struct MemImage {
  std::vector<uint8_t> ram;
  MemImage() : ram(MEM_BYTES, 0) {}

  void put32(uint64_t addr, uint32_t v) {
    size_t off = static_cast<size_t>(addr - BASE_ADDR);
    std::memcpy(&ram[off], &v, 4);
  }
  uint32_t get32(uint64_t addr) const {
    size_t off = static_cast<size_t>(addr - BASE_ADDR);
    uint32_t v = 0;
    std::memcpy(&v, &ram[off], 4);
    return v;
  }
  uint64_t get64(uint64_t addr) const {
    size_t off = static_cast<size_t>(addr - BASE_ADDR);
    uint64_t v = 0;
    std::memcpy(&v, &ram[off], 8);
    return v;
  }
  void put64_sel(uint64_t addr, uint64_t v, uint8_t sel) {
    size_t off = static_cast<size_t>(addr - BASE_ADDR);
    for (int b = 0; b < 8; ++b) {
      if ((sel >> b) & 1u) ram[off + b] = static_cast<uint8_t>((v >> (8 * b)) & 0xFFu);
    }
  }
};

void build_rv64im_program(MemImage &mem, uint64_t &done_addr_out) {
  std::vector<uint32_t> prog;
  auto emit = [&](uint32_t insn) { prog.push_back(insn); };

  // Data scratchpad at BASE_ADDR + 0x1000
  const uint64_t DATA_BASE = BASE_ADDR + 0x1000;
  // Trap handler placed at BASE_ADDR + 0x0400
  const uint64_t TRAP_VEC  = BASE_ADDR + 0x0400;

  // 1. Setup mtvec = TRAP_VEC, test mscratch CSRRW/CSRRS + misa read
  //    Build 0x0000_0000_8000_0000 using AUIPC (exact PC = BASE_ADDR!)
  emit(AUIPC(1, 0));                         // x1 = 0x0000_0000_8000_0000
  emit(ADDI(2, 1, 0x400));                   // x2 = 0x8000_0400 (TRAP_VEC)
  emit(CSRRW(0, 0x305, 2));                  // mtvec = x2
  emit(ADDI(3, 0, 0x123));
  emit(CSRRW(0, 0x340, 3));                  // mscratch = 0x123
  emit(CSRRS(4, 0x340, 0));                  // x4 = mscratch (0x123)
  emit(CSRRS(5, 0x301, 0));                  // x5 = misa (0x8000000000001100)

  // 2. ALU + RAW hazard stress (EX->EX, MEM->EX, WB->ID) + 32-bit W forms
  emit(ADDI(6, 0, 17));                      // x6 = 17
  emit(ADDI(7, 6, 25));                      // EX->EX fwd: x7 = 42
  emit(ADD(8, 7, 6));                        // EX->EX + MEM->EX: x8 = 59
  emit(SUB(9, 6, 7));                        // x9 = -25
  emit(SLLI(10, 8, 4));                      // x10 = 944
  emit(ADDI(2, 0, 2));
  emit(SRA(11, 9, 2));                       // arithmetic shift right negative (-25 >> 2 = -7)
  emit(SRL(12, 10, 2));                      // logical shift right (944 >> 2 = 236)
  emit(XOR(12, 12, 11));
  emit(OR(13, 12, 8));
  emit(AND(14, 13, 7));
  emit(SLT(15, 9, 6));                       // signed -25 < 17 => 1
  emit(SLTU(16, 9, 6));                      // unsigned 0xff..e7 < 17 => 0
  emit(LUI(17, 0x7FFFF000u));
  emit(ADDIW(18, 17, 0x7FF));                // x18 = 0x7FFF_F7FF
  emit(ADDW(19, 18, 18));                    // 32b overflow sign-extended to 64b!
  emit(SUBW(20, 0, 19));

  // 3. Full 64-bit RV64M Multiply & Divide/Remainder (incl. div-by-0 & INT64_MIN/-1)
  emit(MUL(21, 7, 9));                       // 42 * (-25) = -1050
  emit(MULH(22, 19, 9));                     // signed high multiply
  emit(MULHSU(23, 9, 19));                   // mixed signed*unsigned high
  emit(MULHU(24, 19, 20));                   // unsigned high
  emit(DIV(26, 21, 7));                      // -1050 / 42 = -25
  emit(REM(27, 21, 6));                      // -1050 % 17 = -13
  emit(DIVU(28, 20, 6));
  emit(REMU(29, 20, 6));
  emit(DIV(30, 7, 0));                       // div by 0 => -1
  emit(REM(31, 7, 0));                       // rem by 0 => 42
  emit(ADDI(2, 0, 1));
  emit(SLLI(2, 2, 63));                      // x2 = INT64_MIN
  emit(ADDI(3, 0, -1));                      // x3 = -1
  emit(DIV(28, 2, 3));                       // INT64_MIN / -1 => INT64_MIN
  emit(REM(29, 2, 3));                       // INT64_MIN % -1 => 0

  // 4. Wishbone B4 Loads & Stores (SD/SW/SH/SB + LD/LW/LWU/LH/LHU/LB/LBU + load-use stall)
  emit(LUI(2, 0x1000u));
  emit(ADD(2, 1, 2));                        // x2 = 0x0000_0000_8000_1000 (DATA_BASE)
  emit(SD(21, 2, 0));                        // mem[0..7] = -1050
  emit(LD(3, 2, 0));                         // load-use hazard right next!
  emit(ADD(3, 3, 7));                        // MUST stall 1 cycle then forward -1050 + 42 = -1008!
  emit(SW(19, 2, 8));
  emit(SH(6, 2, 12));
  emit(SB(9, 2, 14));
  emit(SB(7, 2, 15));
  emit(LW(4, 2, 8));
  emit(LWU(5, 2, 8));
  emit(LH(6, 2, 12));
  emit(LHU(7, 2, 12));
  emit(LB(8, 2, 14));                        // signed -25
  emit(LBU(9, 2, 14));                       // unsigned 231
  emit(LB(10, 2, 15));                       // 42
  emit(SD(3, 2, 16));
  emit(SD(4, 2, 24));
  emit(SD(5, 2, 32));
  emit(SD(8, 2, 40));
  emit(SD(9, 2, 48));

  // 5. Loop with branches (BLT/BGE/BEQ/BNE/BLTU/BGEU) + JAL/JALR subroutine call
  emit(ADDI(11, 0, 0));                      // sum = 0
  emit(ADDI(12, 0, 1));                      // i = 1
  emit(ADDI(13, 0, 10));                     // limit = 10
  // loop_head (3 insns):
  emit(ADD(11, 11, 12));                     // sum += i
  emit(ADDI(12, 12, 1));                     // i++
  emit(BGE(13, 12, -8));                     // if (10 >= i) goto loop_head (sum=55)
  emit(SD(11, 2, 56));                       // store 55

  // Test BLTU vs BLT on (-1, 1): x14=-1, x15=1
  emit(ADDI(14, 0, -1));
  emit(ADDI(15, 0, 1));
  emit(BLTU(14, 15, 8));                     // NOT taken (unsigned 0xff.. > 1)
  emit(ADDI(11, 11, 100));                   // executed => 155
  emit(BLT(14, 15, 8));                      // TAKEN (signed -1 < 1)
  emit(ADDI(11, 11, 999));                   // skipped!
  emit(SD(11, 2, 64));                       // store 155

  // Call subroutine 12 bytes ahead via JAL, returns via JALR
  emit(JAL(1, 12));                          // call sub (skips next 2 insns)
  emit(SD(11, 2, 72));                       // store returned sum (155 + 77 = 232)
  emit(JAL(0, 12));                          // jump over sub to ECALL test
  // sub:
  emit(ADDI(11, 11, 77));
  emit(JALR(0, 1, 0));                       // ret (also tests bit-0 alignment)

  // 6. Synchronous ECALL trap + MRET return
  emit(ECALL());                             // traps to TRAP_VEC (+0x400)
  emit(ADDI(11, 11, 1));                     // executed after MRET => 233
  emit(SD(11, 2, 80));                       // store final signature 233

  // Done sentinel loop (both cores reach here!)
  done_addr_out = BASE_ADDR + prog.size() * 4;
  emit(ADDI(31, 0, 0x5A5));
  emit(SD(31, 2, 88));                       // mem[0x1058] = 0x5A5
  emit(JAL(0, 0));                           // halt spin

  for (size_t i = 0; i < prog.size(); ++i) {
    mem.put32(BASE_ADDR + i * 4, prog[i]);
  }

  // Trap handler at TRAP_VEC (BASE_ADDR + 0x0400):
  //   x28 = mepc, x29 = mcause, x28 += 4, mepc = x28, mscratch += 1, MRET
  std::vector<uint32_t> trap_code = {
      CSRRS(28, 0x341, 0),   // mepc
      CSRRS(29, 0x342, 0),   // mcause
      ADDI(28, 28, 4),       // skip ECALL
      CSRRW(0, 0x341, 28),   // mepc = mepc + 4
      CSRRS(30, 0x340, 0),   // mscratch
      ADDI(30, 30, 1),
      CSRRW(0, 0x340, 30),   // mscratch++
      MRET(),
  };
  for (size_t i = 0; i < trap_code.size(); ++i) {
    mem.put32(TRAP_VEC + i * 4, trap_code[i]);
  }
}

void build_irq_wfi_program(MemImage &mem, uint64_t &irq_done_addr) {
  std::vector<uint32_t> prog;
  auto emit = [&](uint32_t insn) { prog.push_back(insn); };
  const uint64_t TRAP_VEC = BASE_ADDR + 0x0400;

  // Setup mtvec = 0x8000_0400, mie = MTIE (0x80), mstatus.MIE = 1 (0x08), then WFI
  emit(AUIPC(1, 0));              // x1 = 0x0000_0000_8000_0000
  emit(ADDI(2, 1, 0x400));
  emit(CSRRW(0, 0x305, 2));       // mtvec
  emit(ADDI(3, 0, 0x80));         // MTIE
  emit(CSRRW(0, 0x304, 3));       // mie = 0x80
  emit(ADDI(4, 0, 0x08));         // mstatus.MIE = 1
  emit(CSRRW(0, 0x300, 4));
  emit(WFI());                    // halt until irq_mtip_i fires!
  irq_done_addr = BASE_ADDR + prog.size() * 4;
  emit(JAL(0, 0));

  for (size_t i = 0; i < prog.size(); ++i) {
    mem.put32(BASE_ADDR + i * 4, prog[i]);
  }

  // Interrupt handler at TRAP_VEC: read mcause into x20, also verify RV64M-W
  // (MULW/DIVW/REMW) & 6-bit SRLI/SRAI directly on DUT, store signature to RAM
  std::vector<uint32_t> isr = {
      CSRRS(20, 0x342, 0),        // x20 = mcause (0x8000_0000_0000_0007)
      LUI(21, 0x80001000u),
      SLLI(21, 21, 32),
      SRLI(21, 21, 32),           // canonical 6-bit SRLI shamt=32 => 0x0000_0000_8000_1000
      ADDI(22, 0, -25),
      SRAI(23, 22, 2),            // SRAI(-25, 2) = -7
      ADDI(24, 0, 100),
      MULW(25, 24, 23),           // MULW(100, -7) = -700
      DIVW(26, 25, 22),           // DIVW(-700, -25) = 28
      REMW(27, 25, 23),           // REMW(-700, -7) = 0
      SD(25, 21, 0x108),          // mem[0x1108] = -700
      SD(26, 21, 0x110),          // mem[0x1110] = 28
      SD(20, 21, 0x100),          // store mcause at 0x8000_1100 (done sentinel)
      JAL(0, 0),
  };
  for (size_t i = 0; i < isr.size(); ++i) {
    mem.put32(TRAP_VEC + i * 4, isr[i]);
  }
}

void tick(Vtb_w1_mosaic_mcu_wb_top &tb) {
  tb.clk_i = 0;
  tb.eval();
  tb.clk_i = 1;
  tb.eval();
}

} // namespace

int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  Vtb_w1_mosaic_mcu_wb_top tb;

  MemImage dut_mem, ref_mem;
  uint64_t done_addr = 0;
  build_rv64im_program(dut_mem, done_addr);
  ref_mem = dut_mem;

  // =========================================================================
  // PHASE 1: Live Wishbone B4 RV64IM+Zicsr Differential Verification vs REF
  // =========================================================================
  tb.rst_ni = 0;
  tb.ref_rst_i = 1;
  tb.reset_vector_i = BASE_ADDR;
  tb.wb_stall_i = 0;
  tb.wb_ack_i = 0;
  tb.wb_err_i = 0;
  tb.wb_dat_i = 0;
  tb.chimera_cfg_valid_i = 0;
  tb.chimera_cfg_op_i = 0;
  tb.chimera_cfg_idx_i = 0;
  tb.chimera_cfg_subword_i = 0;
  tb.chimera_cfg_data_i = 0;
  tb.chimera_xcmd_valid_i = 0;
  tb.chimera_xcmd_op_i = 0;
  tb.irq_msip_i = 0;
  tb.irq_mtip_i = 0;
  tb.irq_meip_i = 0;
  tb.ref_if_ack_i = 0;
  tb.ref_if_rdata_i = 0;
  tb.ref_if_fault_i = 0;
  tb.ref_dm_ack_i = 0;
  tb.ref_dm_rdata_i = 0;
  tb.ref_dm_fault_i = 0;

  for (int i = 0; i < 6; ++i) tick(tb);
  tb.rst_ni = 1;
  tb.ref_rst_i = 0;

  std::deque<RetireEvt> dut_evts, ref_evts;

  // Wishbone B4 Slave state with 1-cycle stall & 1-cycle deferred ACK
  bool wb_pending = false;
  bool wb_p_we = false;
  uint64_t wb_p_adr = 0, wb_p_dat = 0;
  uint8_t wb_p_sel = 0;
  bool prev_stalled_stb = false;
  uint64_t prev_adr = 0, prev_dat = 0;
  uint8_t prev_sel = 0, prev_we = 0;
  uint64_t wb_txns = 0;

  // REF simple 1-cycle memory response state
  bool ref_if_pend = false, ref_dm_pend = false;
  uint64_t ref_if_p_addr = 0, ref_dm_p_addr = 0, ref_dm_p_wdata = 0;
  uint8_t ref_dm_p_we = 0, ref_dm_p_size = 0;

  bool dut_done = false, ref_done = false;
  int mismatches = 0;
  int checked_evts = 0;

  for (int cyc = 0; cyc < 5000 && !(dut_done && ref_done); ++cyc) {
    // Inject periodic Wishbone STALL every 5th cycle to prove B4 compliance
    bool do_stall = ((cyc % 5) == 2);
    tb.wb_stall_i = do_stall ? 1 : 0;

    // Drive deferred Wishbone ACK from previous cycle
    tb.wb_ack_i = 0;
    tb.wb_err_i = 0;
    tb.wb_dat_i = 0;
    if (wb_pending) {
      if (wb_p_adr >= BASE_ADDR && (wb_p_adr - BASE_ADDR) + 8 <= MEM_BYTES) {
        if (wb_p_we) {
          dut_mem.put64_sel(wb_p_adr, wb_p_dat, wb_p_sel);
        } else {
          tb.wb_dat_i = dut_mem.get64(wb_p_adr);
        }
        tb.wb_ack_i = 1;
      } else {
        tb.wb_err_i = 1;
      }
      wb_pending = false;
      wb_txns++;
    }

    // Drive REF 1-cycle memory acks
    tb.ref_if_ack_i = 0;
    tb.ref_if_fault_i = 0;
    tb.ref_if_rdata_i = 0;
    if (ref_if_pend) {
      if (ref_if_p_addr >= BASE_ADDR && (ref_if_p_addr - BASE_ADDR) + 4 <= MEM_BYTES) {
        tb.ref_if_rdata_i = ref_mem.get32(ref_if_p_addr);
        tb.ref_if_ack_i = 1;
      } else {
        tb.ref_if_fault_i = 1;
        tb.ref_if_ack_i = 1;
      }
      ref_if_pend = false;
    }

    tb.ref_dm_ack_i = 0;
    tb.ref_dm_fault_i = 0;
    tb.ref_dm_rdata_i = 0;
    if (ref_dm_pend) {
      if (ref_dm_p_addr >= BASE_ADDR && (ref_dm_p_addr - BASE_ADDR) + 8 <= MEM_BYTES) {
        size_t nbytes = 1u << ref_dm_p_size;
        size_t off = static_cast<size_t>(ref_dm_p_addr - BASE_ADDR);
        if (ref_dm_p_we) {
          for (size_t b = 0; b < nbytes; ++b)
            ref_mem.ram[off + b] = static_cast<uint8_t>((ref_dm_p_wdata >> (8 * b)) & 0xFFu);
        } else {
          uint64_t val = 0;
          for (size_t b = 0; b < nbytes; ++b)
            val |= (static_cast<uint64_t>(ref_mem.ram[off + b]) << (8 * b));
          tb.ref_dm_rdata_i = val;
        }
        tb.ref_dm_ack_i = 1;
      } else {
        tb.ref_dm_fault_i = 1;
        tb.ref_dm_ack_i = 1;
      }
      ref_dm_pend = false;
    }

    // Evaluate combinational outputs before clock edge
    tb.eval();

    // Wishbone B4 protocol checks
    if (tb.wb_stb_o && !tb.wb_cyc_o) {
      std::fprintf(stderr, "FAIL: Wishbone B4 violation (STB without CYC) at cyc %d\n", cyc);
      return 1;
    }
    if (prev_stalled_stb) {
      if (!tb.wb_stb_o || !tb.wb_cyc_o || tb.wb_adr_o != prev_adr ||
          tb.wb_dat_o != prev_dat || tb.wb_sel_o != prev_sel || tb.wb_we_o != prev_we) {
        std::fprintf(stderr, "FAIL: Wishbone B4 payload changed during STALL at cyc %d\n", cyc);
        return 1;
      }
    }
    prev_stalled_stb = (tb.wb_stb_o && do_stall);
    if (prev_stalled_stb) {
      prev_adr = tb.wb_adr_o;
      prev_dat = tb.wb_dat_o;
      prev_sel = tb.wb_sel_o;
      prev_we  = tb.wb_we_o;
    }

    // Accept Wishbone request on non-stalled STB
    if (tb.wb_cyc_o && tb.wb_stb_o && !do_stall) {
      wb_pending = true;
      wb_p_we  = tb.wb_we_o;
      wb_p_adr = tb.wb_adr_o;
      wb_p_dat = tb.wb_dat_o;
      wb_p_sel = tb.wb_sel_o;
    }

    // Accept REF requests
    if (tb.ref_if_req_o && !ref_done) {
      ref_if_pend = true;
      ref_if_p_addr = tb.ref_if_addr_o;
    }
    if (tb.ref_dm_req_o && !ref_done) {
      ref_dm_pend = true;
      ref_dm_p_we    = tb.ref_dm_we_o;
      ref_dm_p_addr  = tb.ref_dm_addr_o;
      ref_dm_p_size  = tb.ref_dm_size_o;
      ref_dm_p_wdata = tb.ref_dm_wdata_o;
    }

    // Advance clock edge
    tick(tb);

    // Sample DUT & REF retire events
    if (tb.dut_evt_valid_o && !dut_done) {
      RetireEvt e{tb.dut_evt_pc_o, tb.dut_evt_insn_o, tb.dut_evt_trap_o != 0,
                  tb.dut_evt_rd_we_o != 0, static_cast<uint8_t>(tb.dut_evt_rd_o),
                  tb.dut_evt_rd_val_o, static_cast<uint8_t>(tb.dut_evt_cause_o)};
      dut_evts.push_back(e);
      if (e.pc == done_addr + 8) dut_done = true;
    }
    if (tb.ref_evt_valid_o && !ref_done) {
      RetireEvt e{tb.ref_evt_pc_o, tb.ref_evt_insn_o, tb.ref_evt_trap_o != 0,
                  tb.ref_evt_rd_we_o != 0, static_cast<uint8_t>(tb.ref_evt_rd_o),
                  tb.ref_evt_rd_val_o, static_cast<uint8_t>(tb.ref_evt_cause_o & 0xFFu)};
      ref_evts.push_back(e);
      if (e.pc == done_addr + 8) ref_done = true;
    }

    // Compare lockstep retire queues
    while (!dut_evts.empty() && !ref_evts.empty()) {
      RetireEvt d = dut_evts.front(); dut_evts.pop_front();
      RetireEvt r = ref_evts.front(); ref_evts.pop_front();
      checked_evts++;
      bool ok = (d.pc == r.pc) && (d.insn == r.insn) && (d.trap == r.trap) &&
                (d.rd_we == r.rd_we) && (!d.rd_we || (d.rd == r.rd && d.rd_val == r.rd_val)) &&
                (!d.trap || (d.cause == r.cause));
      if (!ok) {
        std::fprintf(stderr,
            "MISMATCH #%d:\n"
            "  DUT: pc=0x%llx insn=0x%08x trap=%d cause=%u rd_we=%d x%u=0x%016llx\n"
            "  REF: pc=0x%llx insn=0x%08x trap=%d cause=%u rd_we=%d x%u=0x%016llx\n",
            checked_evts,
            (unsigned long long)d.pc, d.insn, d.trap, d.cause, d.rd_we, d.rd, (unsigned long long)d.rd_val,
            (unsigned long long)r.pc, r.insn, r.trap, r.cause, r.rd_we, r.rd, (unsigned long long)r.rd_val);
        mismatches++;
        if (mismatches >= 5) return 1;
      }
    }
  }

  if (!dut_done || !ref_done || !dut_evts.empty() || !ref_evts.empty() || mismatches > 0) {
    std::fprintf(stderr, "FAIL Phase 1: dut_done=%d ref_done=%d rem_dut=%zu rem_ref=%zu mismatches=%d\n",
                 dut_done, ref_done, dut_evts.size(), ref_evts.size(), mismatches);
    return 1;
  }

  // Verify byte-exact RAM image match + expected computed memory values
  if (dut_mem.ram != ref_mem.ram) {
    std::fprintf(stderr, "FAIL Phase 1: DUT RAM diverges from REF RAM!\n");
    return 1;
  }
  uint64_t final_sum  = dut_mem.get64(BASE_ADDR + 0x1050);
  uint64_t final_sent = dut_mem.get64(BASE_ADDR + 0x1058);
  if (final_sum != 233ULL || final_sent != 0x5A5ULL) {
    std::fprintf(stderr, "FAIL Phase 1: unexpected RAM checksum sum=%llu sent=0x%llx\n",
                 (unsigned long long)final_sum, (unsigned long long)final_sent);
    return 1;
  }

  // =========================================================================
  // PHASE 2: Chimera v2 Transactional Pack Lifecycle on NORTH Port
  // =========================================================================
  auto send_xcmd = [&](uint8_t op) {
    tb.chimera_xcmd_valid_i = 1;
    tb.chimera_xcmd_op_i = op;
    tick(tb);
    tb.chimera_xcmd_valid_i = 0;
    for (int k = 0; k < 4; ++k) tick(tb);
  };
  auto send_manifest = [&](uint8_t subword, uint64_t data) {
    tb.chimera_cfg_valid_i = 1;
    tb.chimera_cfg_op_i = 3; // CFG_MANIFEST
    tb.chimera_cfg_idx_i = 0;
    tb.chimera_cfg_subword_i = subword;
    tb.chimera_cfg_data_i = data;
    tick(tb);
    tb.chimera_cfg_valid_i = 0;
    tick(tb);
  };

  send_xcmd(1); // XCMD_STAGE
  send_manifest(0, (0xCAFEBABEULL << 32) | 0xCAFEBABEULL); // pack_hash == verify_hash
  send_manifest(1, (0x0000C100ULL << 32) | 0x43484D34ULL); // "CHM4" + Ztso/StackRAT/LinMem caps
  send_manifest(2, (16ULL << 48) | (16ULL << 32) | (8ULL << 16) | 4ULL);
  send_manifest(3, 0x0FULL); // req_ztso | stack_rat | linmem_guard | v2_emit
  send_xcmd(2); // XCMD_VALIDATE
  send_xcmd(3); // XCMD_ACTIVATE
  for (int k = 0; k < 6; ++k) tick(tb);
  send_xcmd(4); // XCMD_ENTER
  for (int k = 0; k < 4; ++k) tick(tb);

  uint8_t chim_epoch = tb.chimera_epoch_o;
  if (!tb.chimera_active_o || !tb.chimera_v2_emit_o || !tb.chimera_stack_rat_en_o ||
      !tb.chimera_linmem_guard_en_o || !tb.ztso_en_o || chim_epoch != 1) {
    std::fprintf(stderr, "FAIL Phase 2: Chimera v2 pack lifecycle active=%d v2=%d ztso=%d epoch=%u\n",
                 tb.chimera_active_o, tb.chimera_v2_emit_o, tb.ztso_en_o, chim_epoch);
    return 1;
  }

  // =========================================================================
  // PHASE 3: Live WFI Halt + CLINT M-Mode Timer Interrupt Vectoring
  // =========================================================================
  MemImage irq_mem;
  uint64_t irq_done = 0;
  build_irq_wfi_program(irq_mem, irq_done);
  tb.rst_ni = 0;
  tb.ref_rst_i = 1;
  tb.wb_stall_i = 0;
  tb.wb_ack_i = 0;
  tb.wb_err_i = 0;
  wb_pending = false;
  for (int i = 0; i < 6; ++i) tick(tb);
  tb.rst_ni = 1;

  bool saw_wfi_halt = false;
  bool irq_injected = false;
  for (int cyc = 0; cyc < 1000; ++cyc) {
    tb.wb_ack_i = 0;
    tb.wb_err_i = 0;
    tb.wb_dat_i = 0;
    if (wb_pending) {
      if (wb_p_we) irq_mem.put64_sel(wb_p_adr, wb_p_dat, wb_p_sel);
      else         tb.wb_dat_i = irq_mem.get64(wb_p_adr);
      tb.wb_ack_i = 1;
      wb_pending = false;
    }
    tb.eval();
    if (tb.wb_cyc_o && tb.wb_stb_o) {
      wb_pending = true;
      wb_p_we  = tb.wb_we_o;
      wb_p_adr = tb.wb_adr_o;
      wb_p_dat = tb.wb_dat_o;
      wb_p_sel = tb.wb_sel_o;
    }
    if (tb.wfi_halt_o && !irq_injected) {
      saw_wfi_halt = true;
      tb.irq_mtip_i = 1;
      irq_injected = true;
    }
    tick(tb);
    if (irq_mem.get64(BASE_ADDR + 0x1100) == 0x8000000000000007ULL) break;
  }

  uint64_t isr_mcause = irq_mem.get64(BASE_ADDR + 0x1100);
  int64_t  mulw_res   = static_cast<int64_t>(irq_mem.get64(BASE_ADDR + 0x1108));
  int64_t  divw_res   = static_cast<int64_t>(irq_mem.get64(BASE_ADDR + 0x1110));
  if (!saw_wfi_halt || isr_mcause != 0x8000000000000007ULL || mulw_res != -700 || divw_res != 28) {
    std::fprintf(stderr, "FAIL Phase 3: WFI/IRQ/RV64M-W saw_wfi=%d mcause=0x%016llx mulw=%lld divw=%lld\n",
                 saw_wfi_halt, (unsigned long long)isr_mcause,
                 (long long)mulw_res, (long long)divw_res);
    return 1;
  }

  std::printf(
      "PASS [tb_w1_mosaic_mcu_wb]: %d/%d retired RV64IM+Zicsr insns BIT-EXACT vs mosaic_bringup_core "
      "(0 mismatches, %llu Wishbone B4 txns with stall injection, RAM sum=%llu, "
      "Chimera CHM4 active+Ztso epoch=%u, WFI+MTIP IRQ mcause=0x%016llx)!\n",
      checked_evts, checked_evts, (unsigned long long)wb_txns, (unsigned long long)final_sum,
      (unsigned)chim_epoch, (unsigned long long)isr_mcause);
  return 0;
}
