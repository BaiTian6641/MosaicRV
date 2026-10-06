// ============================================================================
// tb_core_zcb.cpp -- CASE=core.zcb_program, the I-093 Zcb scalar group.
//
// Zcb adds the compressed forms of operations the machine already has:
//
//   c.lbu / c.lhu / c.lh   byte / halfword loads (zero- and sign-extending)
//   c.sb / c.sh            byte / halfword stores
//   c.zext.b / c.sext.b    byte extensions
//   c.zext.h / c.sext.h    halfword extensions
//   c.zext.w               word zero-extension (RV64)
//   c.not                  one's complement
//   c.mul                  the M-extension multiply
//
// Every encoding is confirmed against the ratified Zcb text (riscv-isa-manual,
// src/unpriv/zcb.adoc), riscv-opcodes (`rv_zcb`, `rv64_zcb`) and LLVM's
// RISCVInstrInfoZc.td. The one encoding detail the obvious guess gets wrong is
// the load/store immediate: the spec states uimm[1] = encoding[5] and uimm[0] =
// encoding[6], so the two bits are *reversed* relative to the plain c[6:5]
// slice. The builders below place each field where the ISA puts it, so the
// expected address and the DUT see the same bits by construction.
//
// The DUT is the integrated core -- the same top CASE=core.b_program drives --
// so every instruction runs through fetch, decode, rename, issue, the cluster
// ALU or the LSU, writeback and in-order retire. The data port is serviced by
// the shared `mosaic_ref::DataMem` model, so the loads and stores really move
// bytes and the store's effect is read back from memory after the run.
//
// The case is one program plus a list of reserved single-instruction phases.
//
// ------------------------------------------------- architectural termination
//
// The program ends in `ecall`, which raises the standard ecall-from-M
// exception (cause 11): the machine takes a precise trap to the handler the
// prologue installed in `mtvec` (Direct mode). The handler records
// mcause/mepc/mtval (plus the refused encoding's destination register) into a
// RAM probe slot, writes the TOHOST pass code -- the frozen end-of-run signal
// -- and parks in a legal self-branch. The driver runs until TOHOST is written
// and then samples the trap stream, the m-mode CSRs and the probe slot; no
// case relies on an artificial STOP.
//
// Each reserved phase installs the same handler, places one reserved Zcb
// encoding in the program (a legal c.nop neighbour in the next slot, so the
// illegal count is unambiguous), and requires: one illegal-instruction trap
// (cause 2) whose mepc is the reserved encoding's own PC and whose mtval is
// its instruction bits, no register write on the trap event, the handler's
// skip-by-length `mret` resuming at the c.nop (precise recovery for a
// 2-byte encoding), and the following ECALL raising ecall-from-M before the
// handler exits through TOHOST with both probe entries recorded.
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <deque>
#include <string>
#include <utility>
#include <vector>

#include "Vmosaic_core_tb.h"
#include "event_tap.h"
#include "mem_ref.h"
#include "memory_model.h"
#include "sim_common.h"

namespace {

// ------------------------------------------------------------------ failure
struct Failure {
  std::string what;
};

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw Failure{where + ": " + detail};
}

std::string U64(uint64_t value) { return mosaic::Hex(value); }
std::string Dec(uint64_t value) { return std::to_string(value); }

// ------------------------------------------------------------- base encoders
constexpr uint32_t kOp     = 0x33;  // 0110011
constexpr uint32_t kOpImm  = 0x13;  // 0010011
constexpr uint32_t kLui    = 0x37;  // 0110111
constexpr uint32_t kEcall  = 0x00000073u;
constexpr uint32_t kMret   = 0x30200073u;

// The handler protocol's addresses (the reset vector is pinned by
// GeometryChecks, so these are constants), and the CSRs the handler reads.
constexpr uint64_t kHandlerPc = 0x80000400ull;
constexpr uint64_t kSlotBase  = 0x80000600ull;
constexpr uint32_t kCsrMtvec  = 0x305;
constexpr uint32_t kCsrMepc   = 0x341;
constexpr uint32_t kCsrMcause = 0x342;
constexpr uint32_t kCsrMtval  = 0x343;
constexpr uint64_t kExcIllegal = 2;
constexpr uint64_t kExcEcallM  = 11;

uint32_t EncAddi(uint32_t rd, uint32_t rs1, int32_t imm12) {
  return kOpImm | (rd << 7) | (rs1 << 15) |
         ((static_cast<uint32_t>(imm12) & 0xFFFu) << 20);
}
uint32_t EncSlli(uint32_t rd, uint32_t rs1, uint32_t shamt) {
  return kOpImm | (rd << 7) | (1u << 12) | (rs1 << 15) | ((shamt & 0x3Fu) << 20);
}
uint32_t EncAndi(uint32_t rd, uint32_t rs1, int32_t imm12) {
  return kOpImm | (rd << 7) | (7u << 12) | (rs1 << 15) |
         ((static_cast<uint32_t>(imm12) & 0xFFFu) << 20);
}
uint32_t EncLui(uint32_t rd, uint32_t imm20) {
  return kLui | (rd << 7) | ((imm20 & 0xFFFFFu) << 12);
}
uint32_t EncCsrr(uint32_t rd, uint32_t csr) {   // csrrs rd, csr, x0
  return 0x73u | (rd << 7) | (2u << 12) | (csr << 20);
}
uint32_t EncCsrrw(uint32_t rd, uint32_t csr, uint32_t rs1) {
  return 0x73u | (rd << 7) | (1u << 12) | (rs1 << 15) | (csr << 20);
}
uint32_t EncStore(unsigned f3, uint32_t rs2, uint32_t rs1, int32_t off) {
  const uint32_t u = static_cast<uint32_t>(off) & 0xFFFu;
  return 0x23u | (f3 << 12) | (rs1 << 15) | (rs2 << 20) |
         ((u >> 5) << 25) | ((u & 0x1Fu) << 7);
}
uint32_t EncSd(uint32_t rs2, uint32_t rs1, int32_t off) {
  return EncStore(3, rs2, rs1, off);
}
uint32_t EncBr(unsigned f3, uint32_t rs1, uint32_t rs2, int32_t off) {
  const uint32_t o = static_cast<uint32_t>(off) & 0x1FFFu;
  return 0x63u | (f3 << 12) | (rs1 << 15) | (rs2 << 20) |
         (((o >> 5) & 0x3Fu) << 25) | (((o >> 12) & 1u) << 31) |
         (((o >> 1) & 0xFu) << 8);
}
uint32_t EncBne(uint32_t rs1, uint32_t rs2, int32_t off) {
  return EncBr(1, rs1, rs2, off);
}
uint32_t EncJal(uint32_t rd, int32_t off) {
  const uint32_t o = static_cast<uint32_t>(off) & 0x1FFFFFu;
  return 0x6Fu | (rd << 7) | (((o >> 12) & 0xFFu) << 12) |
         (((o >> 11) & 1u) << 20) | (((o >> 1) & 0x3FFu) << 21) |
         (((o >> 20) & 1u) << 31);
}

// The shared trap handler at kHandlerPc (Direct-mode mtvec target). Records
// {mcause, mepc, mtval, x8} as four dwords at the probe pointer x25 (stride
// 32) and advances it; x8 is the destination register every reserved Zcb
// encoding below names, so its recorded value proves the refusal wrote
// nothing. An illegal-instruction trap (cause 2) is recovered by advancing
// mepc past the faulting instruction (mtval's low bits: 11 -> 4 bytes,
// otherwise 2) and `mret`ing; any other cause (the program's `ecall`) exits
// through TOHOST <- 1, the frozen end-of-run signal, then parks in a self-branch.
// x8/x25-x30 are handler temporaries.
std::vector<uint32_t> HandlerWords() {
  return {
      EncCsrr(26, kCsrMcause),        // 0  x26 = mcause
      EncSd(26, 25, 0),               // 4  slot[0] = mcause
      EncCsrr(27, kCsrMepc),          // 8  x27 = mepc
      EncSd(27, 25, 8),               // 12 slot[1] = mepc
      EncCsrr(28, kCsrMtval),         // 16 x28 = mtval
      EncSd(28, 25, 16),              // 20 slot[2] = mtval
      EncSd(8, 25, 24),               // 24 slot[3] = x8 (the destination)
      EncAddi(25, 25, 32),            // 28 probe pointer += 32
      EncAddi(29, 0, 2),              // 32 x29 = illegal
      EncBne(26, 29, 36),             // 36 not illegal -> exit (+36)
      EncAndi(29, 28, 3),             // 40 x29 = mtval & 3
      EncAddi(30, 0, 3),              // 44 x30 = 3 (a 32-bit encoding)
      EncBne(29, 30, 12),             // 48 compressed -> skip 2
      EncAddi(27, 27, 4),             // 52 skip 4
      EncJal(0, 8),                   // 56 -> csrw mepc
      EncAddi(27, 27, 2),             // 60 skip 2
      EncCsrrw(0, kCsrMepc, 27),      // 64 mepc <- x27
      kMret,                          // 68 resume
      EncAddi(29, 0, 1),              // 72 exit: form positive 0x80001000
      EncSlli(29, 29, 19),
      EncAddi(29, 29, 1),
      EncSlli(29, 29, 12),
      EncAddi(30, 0, 1),              // the pass code
      EncSd(30, 29, 0),               // TOHOST <- 1
      EncJal(0, 0),                   // valid park even if WFI is a no-op
  };
}

// ------------------------------------------------------------- Zcb encoders
// The primed register fields (rd', rs1', rs2') name x8..x15: field value p
// selects x(8 + p).
constexpr uint32_t kC0 = 4u << 13;  // quadrant 0, funct3 100
// quadrant 1, funct3 100, c[12:10]=111 (the Zcb register group's fixed fields)
constexpr uint32_t kC1 = 0x8001u | (7u << 10);
// c.lbu: C0 funct3=100 c[12:10]=000, uimm[1]=c[5], uimm[0]=c[6]
uint16_t CLbu(uint32_t rd_p, uint32_t rs1_p, uint32_t uimm) {
  return static_cast<uint16_t>(kC0 | (rd_p << 2) | (((uimm >> 1) & 1u) << 5) |
                               ((uimm & 1u) << 6) | (rs1_p << 7));
}
// c.lhu (c[6]=0) / c.lh (c[6]=1): C0 funct3=100 c[12:10]=001, uimm[1]=c[5]
uint16_t CLhu(uint32_t rd_p, uint32_t rs1_p, uint32_t uimm) {
  return static_cast<uint16_t>(kC0 | (rd_p << 2) | (((uimm >> 1) & 1u) << 5) |
                               (0u << 6) | (rs1_p << 7) | (1u << 10));
}
uint16_t CLh(uint32_t rd_p, uint32_t rs1_p, uint32_t uimm) {
  return static_cast<uint16_t>(kC0 | (rd_p << 2) | (((uimm >> 1) & 1u) << 5) |
                               (1u << 6) | (rs1_p << 7) | (1u << 10));
}
// c.sb: C0 funct3=100 c[12:10]=010, uimm[1]=c[5], uimm[0]=c[6]
uint16_t CSb(uint32_t rs2_p, uint32_t rs1_p, uint32_t uimm) {
  return static_cast<uint16_t>(kC0 | (rs2_p << 2) | (((uimm >> 1) & 1u) << 5) |
                               ((uimm & 1u) << 6) | (rs1_p << 7) | (2u << 10));
}
// c.sh: C0 funct3=100 c[12:10]=011 c[6]=0, uimm[1]=c[5]
uint16_t CSh(uint32_t rs2_p, uint32_t rs1_p, uint32_t uimm) {
  return static_cast<uint16_t>(kC0 | (rs2_p << 2) | (((uimm >> 1) & 1u) << 5) |
                               (rs1_p << 7) | (3u << 10));
}
// The C1 register group: funct3=100 c[12:10]=111 c[6:5]=11 c[4:2]=op.
uint16_t CUnary(uint32_t rsd_p, uint32_t op) {
  return static_cast<uint16_t>(kC1 | (3u << 5) | (op << 2) | (rsd_p << 7));
}
// c.mul: same group with c[6:5]=10 and rs2' in c[4:2].
uint16_t CMul(uint32_t rsd_p, uint32_t rs2_p) {
  return static_cast<uint16_t>(kC1 | (2u << 5) | (rs2_p << 2) | (rsd_p << 7));
}
// The reserved sub-encodings the phases below drive, built the same way.
uint16_t CReservedQuad0(uint32_t bits1210, uint32_t bit6) {
  return static_cast<uint16_t>(kC0 | (bits1210 << 10) | (bit6 << 6));
}
uint16_t CReservedUnary(uint32_t op) {
  return static_cast<uint16_t>(kC1 | (3u << 5) | (op << 2));
}
// ------------------------------------------------------------------ program
// One retired instruction: the word, a name for failure messages, the
// architectural destination (`rd < 0` means "writes no register"), and the
// value the register file must carry afterwards.
struct Insn {
  uint32_t word;
  const char* text;
  int rd;
  uint64_t value;
  uint32_t len = 4;        // 2 for a compressed instruction, 4 otherwise
  bool is_store = false;   // the retire event carries is_store for a store
  bool is_trap = false;    // the instruction raises a synchronous exception
  uint64_t trap_cause = 0;
  uint64_t trap_tval = 0;
};

// A store's effect on memory, read back after the run.
struct StoreCheck {
  const char* text;
  uint64_t addr;
  unsigned size;
  uint64_t data;
};

struct ReservedPhase {
  uint32_t word;
  const char* name;
};

struct Case {
  const char* id;
  std::vector<Insn> program;
  std::vector<ReservedPhase> reserved;
  std::vector<StoreCheck> stores;
  std::vector<std::pair<uint64_t, uint8_t>> data;   // byte preloads
};

// The data region, and the byte values the load phases read.
constexpr uint64_t kDataBase = 0x80000700ull;   // x9
constexpr uint64_t kHalfBase = 0x80000720ull;   // x10

Case BuildZcb() {
  Case c;
  c.id = "core.zcb_program";

  // Data the loads read and the stores write. Little-endian bytes:
  //   [0x80000700] = 11 80 22 33   -> lbu 1(x9)=0x80, lbu 2(x9)=0x22
  //   [0x80000720] = 00 80 00 80   -> lhu 0(x10)=0x8000, lh 2(x10)=0x8000
  c.data = {
      {kDataBase + 0, 0x11}, {kDataBase + 1, 0x80},
      {kDataBase + 2, 0x22}, {kDataBase + 3, 0x33},
      {kHalfBase + 0, 0x00}, {kHalfBase + 1, 0x80},
      {kHalfBase + 2, 0x00}, {kHalfBase + 3, 0x80},
  };

  const uint64_t kMinusOne = 0xFFFFFFFFFFFFFFFFull;

  c.program = {
      // ---- architectural startup ----
      // mtvec <- the Direct-mode trap handler at 0x80000400; x25 <- the probe
      // slot base the handler records through. The program ends in `ecall`,
      // which must raise ecall-from-M into that handler -- no artificial STOP.
      {EncAddi(28, 0, 1), "addi x28, x0, 1", 28, 1ull},
      {EncSlli(28, 28, 31), "slli x28, x28, 31", 28, 0x80000000ull},
      {EncAddi(28, 28, 0x400), "addi x28, x28, 0x400", 28, kHandlerPc},
      {EncCsrrw(0, kCsrMtvec, 28), "csrw mtvec, x28", -1, 0},
      {EncAddi(25, 0, 1), "addi x25, x0, 1", 25, 1ull},
      {EncSlli(25, 25, 31), "slli x25, x25, 31", 25, 0x80000000ull},
      {EncAddi(25, 25, 0x600), "addi x25, x25, 0x600", 25, kSlotBase},
      // ---- base registers ----
      // lui sign-extends its 32-bit result on RV64, so the base address is
      // built from a positive 1 << 31 rather than from lui 0x80000 (which would
      // give 0xffffffff80000000 and an out-of-map load address).
      {EncAddi(9, 0, 1), "addi x9, x0, 1", 9, 1ull},
      {EncSlli(9, 9, 31), "slli x9, x9, 31", 9, 0x80000000ull},
      {EncAddi(9, 9, 0x700), "addi x9, x9, 0x700", 9, kDataBase},
      {EncAddi(10, 0, 1), "addi x10, x0, 1", 10, 1ull},
      {EncSlli(10, 10, 31), "slli x10, x10, 31", 10, 0x80000000ull},
      {EncAddi(10, 10, 0x720), "addi x10, x10, 0x720", 10, kHalfBase},
      // ---- loads (before the stores overwrite the data) ----
      // uimm == 1: uimm[1]=c[5]=0, uimm[0]=c[6]=1. A c[6:5] reading would take
      // uimm == 2 and read 0x22 instead of 0x80.
      {CLbu(0, 1, 1), "c.lbu x8, 1(x9)", 8, 0x80ull, 2},
      {CLbu(3, 1, 2), "c.lbu x11, 2(x9)", 11, 0x22ull, 2},
      // zero-extending halfword load; the halfword is 0x8000.
      {CLhu(4, 2, 0), "c.lhu x12, 0(x10)", 12, 0x8000ull, 2},
      // sign-extending halfword load of the same 0x8000 at +2.
      {CLh(5, 2, 2), "c.lh x13, 2(x10)", 13, 0xFFFFFFFFFFFF8000ull, 2},
      // ---- stores ----
      {EncAddi(14, 0, 0x7E), "addi x14, x0, 0x7E", 14, 0x7Eull},
      {CSb(6, 1, 1), "c.sb x14, 1(x9)", -1, 0, 2, true},
      {EncLui(15, 0x1), "lui x15, 0x1", 15, 0x1000ull},
      {EncAddi(15, 15, 0x234), "addi x15, x15, 0x234", 15, 0x1234ull},
      {CSh(7, 2, 2), "c.sh x15, 2(x10)", -1, 0, 2, true},
      // ---- c.zext.b: high bits set, only the low byte survives ----
      // 0xFFFFFFFFFFFF02AB has every bit above 7 set, and a low byte of 0xAB
      // (so the answer 0xAB is distinguishable from a copy, from a zero, and
      // from the 16-bit mask 0x02AB).
      {EncAddi(8, 0, -1), "addi x8, x0, -1", 8, kMinusOne},
      {EncSlli(8, 8, 16), "slli x8, x8, 16", 8, 0xFFFFFFFFFFFF0000ull},
      {EncAddi(8, 8, 0x2AB), "addi x8, x8, 0x2AB", 8, 0xFFFFFFFFFFFF02ABull},
      {CUnary(0, 0), "c.zext.b x8", 8, 0xABull, 2},
      // ---- c.sext.b: bit 7 of the byte becomes every high bit ----
      {EncAddi(8, 0, 0x80), "addi x8, x0, 0x80", 8, 0x80ull},
      {CUnary(0, 1), "c.sext.b x8", 8, 0xFFFFFFFFFFFFFF80ull, 2},
      // ---- c.zext.h: high bits set, only the low halfword survives ----
      {EncAddi(11, 0, -1), "addi x11, x0, -1", 11, kMinusOne},
      {EncSlli(11, 11, 15), "slli x11, x11, 15", 11, 0xFFFFFFFFFFFF8000ull},
      {CUnary(3, 2), "c.zext.h x11", 11, 0x8000ull, 2},
      // ---- c.sext.h: bit 15 of the halfword becomes every high bit ----
      {EncAddi(12, 0, 1), "addi x12, x0, 1", 12, 1ull},
      {EncSlli(12, 12, 15), "slli x12, x12, 15", 12, 0x8000ull},
      {CUnary(4, 3), "c.sext.h x12", 12, 0xFFFFFFFFFFFF8000ull, 2},
      // ---- c.zext.w: only the low word survives, and it is zero-extended ----
      {EncAddi(13, 0, -1), "addi x13, x0, -1", 13, kMinusOne},
      {EncSlli(13, 13, 31), "slli x13, x13, 31", 13, 0xFFFFFFFF80000000ull},
      {CUnary(5, 4), "c.zext.w x13", 13, 0x0000000080000000ull, 2},
      // ---- c.not: the one's complement ----
      {EncAddi(14, 0, 0xFF), "addi x14, x0, 0xFF", 14, 0xFFull},
      {CUnary(6, 5), "c.not x14", 14, 0xFFFFFFFFFFFFFF00ull, 2},
      // ---- c.mul: a sign boundary (-1 * 3) ----
      {EncAddi(8, 0, -1), "addi x8, x0, -1", 8, kMinusOne},
      {EncAddi(15, 0, 3), "addi x15, x0, 3", 15, 3ull},
      {CMul(0, 7), "c.mul x8, x15", 8, 0xFFFFFFFFFFFFFFFDull, 2},
      // The program's compressed instructions leave it 2 mod 4; a trailing
      // c.nop lands it on a 4-byte boundary so the terminating ECALL is
      // fetched as a whole 32-bit instruction and no halfword gap can decode
      // as anything.
      {0x0001u, "c.nop (alignment pad)", -1, 0, 2},
      // The architectural termination: ecall-from-M, taken by the handler.
      {kEcall, "ecall", -1, 0, 4, false, true, kExcEcallM, 0},
  };

  c.stores = {
      {"c.sb x14, 1(x9)", kDataBase + 1, 1, 0x7E},
      {"c.sh x15, 2(x10)", kHalfBase + 2, 2, 0x1234},
  };

  c.reserved = {
      // quadrant 0, funct3 100, c[12:10] = 100 / 101 / 111: no Zcb instruction.
      {CReservedQuad0(4, 0), "quad0-f3-100-c12-10-100 (reserved)"},
      {CReservedQuad0(5, 0), "quad0-f3-100-c12-10-101 (reserved)"},
      {CReservedQuad0(7, 0), "quad0-f3-100-c12-10-111 (reserved)"},
      // quadrant 0, funct3 100, c[12:10] = 011 with c[6]=1: there is no c.sw.
      {CReservedQuad0(3, 1), "quad0-f3-100-c12-10-011-c6-1 (reserved)"},
      // quadrant 1, funct3 100, c[12:10]=111, c[6:5]=11, c[4:2]=110/111: the
      // two code points the unary group leaves undefined.
      {CReservedUnary(6), "quad1-f3-100-unary-c4-2-110 (reserved)"},
      {CReservedUnary(7), "quad1-f3-100-unary-c4-2-111 (reserved)"},
  };
  return c;
}

// ============================================================================
// Geometry, read out of the elaborated DUT
// ============================================================================
struct Geometry {
  uint32_t xlen = 0, clusters = 0, retire_width = 0, rob_entries = 0;
  uint32_t prf_entries = 0, prf_tag_w = 0, int_gen_w = 0;
  uint32_t seq_w = 0;
  uint64_t reset_vector = 0;
};

Geometry ReadGeometry(Vmosaic_core_tb* dut) {
  Geometry g;
  g.xlen = dut->o_geom_xlen_o;
  g.clusters = dut->o_geom_clusters_o;
  g.retire_width = dut->o_geom_retire_width_o;
  g.rob_entries = dut->o_geom_rob_entries_o;
  g.prf_entries = dut->o_geom_prf_entries_o;
  g.prf_tag_w = dut->o_geom_prf_tag_w_o;
  g.int_gen_w = dut->o_geom_int_gen_w_o;
  g.seq_w = dut->o_geom_seq_w_o;
  g.reset_vector = dut->o_geom_reset_vector_o;
  return g;
}

template <typename Wide>
uint64_t PayloadLane(const Wide& wide, uint32_t lane) {
  return static_cast<uint64_t>(wide[lane * 2]) |
         (static_cast<uint64_t>(wide[lane * 2 + 1]) << 32);
}



// ============================================================================
// Instruction memory
// ============================================================================
class Imem {
 public:
  struct Request {
    uint64_t addr = 0;
    uint32_t id = 0;
    uint32_t epoch = 0;
  };

  Imem(mosaic::MemoryModel* mem, int latency) : mem_(mem), latency_(latency) {}

  void Reset() {
    inflight_.clear();
    ready_.clear();
  }
  bool HasResponse() const { return !ready_.empty(); }
  const Request& Response() const { return ready_.front(); }
  uint64_t ResponseWord() { return Word(ready_.front().addr); }

  void Accept(uint64_t addr, uint32_t id, uint32_t epoch) {
    Entry entry;
    entry.req.addr = addr;
    entry.req.id = id;
    entry.req.epoch = epoch;
    entry.left = latency_;
    inflight_.push_back(entry);
  }
  void PopResponse() { ready_.pop_front(); }

  void Advance() {
    for (size_t i = 0; i < inflight_.size();) {
      if (--inflight_[i].left == 0) {
        ready_.push_back(inflight_[i].req);
        inflight_.erase(inflight_.begin() + static_cast<long>(i));
      } else {
        ++i;
      }
    }
  }

  // The four bytes at `addr`, assembled from two aligned halfword reads: the
  // memory model refuses an unaligned four-byte read, and a compressed
  // instruction at 2 mod 4 would otherwise be answered with an ECALL word.
  uint64_t Word(uint64_t addr) {
    uint64_t lo = 0, hi = 0;
    if (mem_->Read(addr, 2, &lo) != mosaic::AccessStatus::kOk ||
        mem_->Read(addr + 2, 2, &hi) != mosaic::AccessStatus::kOk) {
      ++faults_;
      return kEcall;
    }
    return ((lo & 0xffffull) | ((hi & 0xffffull) << 16)) & 0xffffffffull;
  }
  uint64_t faults() const { return faults_; }

 private:
  struct Entry {
    Request req;
    int left = 0;
  };
  mosaic::MemoryModel* mem_;
  int latency_;
  std::deque<Entry> inflight_;
  std::deque<Request> ready_;
  uint64_t faults_ = 0;
};

// The bounded observation window. A correct run retires the whole program in a
// few tens of cycles; the window is only reached if the machine stops making
// progress, and the case must say so rather than sit until --max-cycles.
constexpr int kFillerWords = 64;
constexpr int kResetCycles = 4;
constexpr int kDrainCycles = 64;
constexpr uint64_t kStallWindow = 2000;

// ============================================================================
// The driver
// ============================================================================
class Driver {
 public:
  Driver(Vmosaic_core_tb* dut, mosaic::ClockDriver* clk, mosaic::Reporter* reporter,
         const Geometry& g, mosaic::MemoryModel* mem, uint64_t window)
      : dut_(dut), clk_(clk), reporter_(reporter), g_(g), mem_(mem), imem_(mem, 1),
        dmem_(mem, 1), window_(window) {
    ret_mask_ = (g.retire_width >= 32) ? 0xffffffffu : ((1u << g.retire_width) - 1u);
  }

  void GeometryChecks() {
    Check("this case requires the RV64 instruction encodings",
          g_.xlen == 64, "XLEN=" + Dec(g_.xlen));
    Check("the program is encoded at the profile's reset vector",
          g_.reset_vector == 0x80000000ull,
          "reset vector=" + U64(g_.reset_vector));
    Check("the observation window fits the case's cycle budget",
          window_ <= 2000 && g_.retire_width >= 1, "window=" + Dec(window_));
  }

  void LoadProgram(const std::vector<Insn>& program) {
    uint64_t addr = g_.reset_vector;
    for (const Insn& insn : program) {
      // Every instruction is written as halfwords: a 32-bit instruction at a
      // 2 mod 4 address (which a compressed neighbour can produce) is not
      // writable as one aligned four-byte word, and the memory model is right
      // to refuse it.
      const mosaic::AccessStatus lo =
          mem_->Write(addr, 2, insn.word & 0xFFFFu);
      if (lo != mosaic::AccessStatus::kOk) {
        Fail("an instruction could not be written",
             "address " + U64(addr) + ": " + mosaic::AccessStatusName(lo));
      }
      if (insn.len == 4) {
        const mosaic::AccessStatus hi = mem_->Write(addr + 2, 2, insn.word >> 16);
        if (hi != mosaic::AccessStatus::kOk) {
          Fail("an instruction could not be written",
               "address " + U64(addr + 2) + ": " + mosaic::AccessStatusName(hi));
        }
      }
      addr += insn.len;
    }
    // The program must end on a 4-byte boundary so the terminating ECALL is
    // fetched as one 32-bit instruction.
    addr = (addr + 3ull) & ~3ull;
    for (int i = 0; i < kFillerWords; i++) {
      WriteWord(addr + 4ull * static_cast<uint64_t>(i), kEcall, "ECALL filler");
    }
    LoadHandler();
  }

  void Preload(const std::vector<std::pair<uint64_t, uint8_t>>& data) {
    for (const auto& byte : data) {
      const mosaic::AccessStatus status = mem_->Write(byte.first, 1, byte.second);
      if (status != mosaic::AccessStatus::kOk) {
        Fail("the data preload could not be written",
             "address " + U64(byte.first) + ": " + mosaic::AccessStatusName(status));
      }
    }
  }

  void Reset(int cycles) {
    imem_.Reset();
    dmem_.Reset();
    for (int i = 0; i < cycles; i++) Cycle(true);
  }

  // TOHOST is the architectural completion protocol. No WFI, ROB-empty or
  // rename-quiescence policy is an ISA acceptance requirement here.
  void Run() {
    traps_.clear();
    while (!mem_->finished()) {
      Cycle(false);
      if (cycles_ >= window_) {
        Fail("the program never reached its exit protocol (TOHOST) within " +
                 Dec(window_) + " cycles",
             Diagnose() + " traps=" + Dec(traps_.size()));
      }
    }
    for (int i = 0; i < 8; ++i) Cycle(false);
  }

  // The trap stream: one record per `o_trap_valid_o` pulse, sampled in the
  // cycle the pulse is visible.
  struct TrapObs {
    uint64_t cause, tval, epc, target;
  };
  const std::vector<TrapObs>& traps() const { return traps_; }

  // Let the store queue drain after the handler's TOHOST exit, then read the
  // stores back from the memory model: the store's architectural effect is the
  // bytes it leaves, not the event that announced it.
  void DrainAndCheckStores(const std::vector<StoreCheck>& stores) {
    for (int i = 0; i < kDrainCycles; i++) Cycle(false);
    Check("the data port saw the two stores", dmem_.accepted() >= stores.size(),
          "accepted=" + Dec(dmem_.accepted()) + " expected at least " +
              Dec(stores.size()));
    for (const StoreCheck& s : stores) {
      uint64_t got = 0;
      const mosaic::AccessStatus status = mem_->Read(s.addr, s.size, &got);
      Check(std::string(s.text) + " leaves the stored bytes in memory",
            status == mosaic::AccessStatus::kOk && got == s.data,
            "[" + U64(s.addr) + "]=" + U64(got) + " expected " + U64(s.data) +
                " (" + mosaic::AccessStatusName(status) + ")");
    }
  }

  void FinalChecks(const Case& c) {
    const size_t expected = c.program.size();
    // Every program instruction retires, in order, and every further retire
    // belongs to the handler (at kHandlerPc), never to the program text.
    Check("every program instruction retires, in order",
          retires_.size() >= expected,
          "retired=" + Dec(retires_.size()) + " expected=" + Dec(expected) +
              " -- " + Diagnose());

    uint64_t pc = g_.reset_vector;
    std::vector<uint64_t> pc_of(c.program.size(), 0);
    for (size_t i = 0; i < c.program.size(); i++) {
      pc_of[i] = pc;
      pc += c.program[i].len;
    }
    for (size_t i = 0; i < expected && i < retires_.size(); i++) {
      const mosaic::RetireEvent& event = retires_.events()[i];
      const Insn& want = c.program[i];
      const uint64_t want_pc = pc_of[i];
      const std::string label = std::string(want.text) + " (retire " + Dec(i) + ")";
      Check(label + " retires at its own PC", event.pc == want_pc,
            "pc=" + U64(event.pc) + " expected " + U64(want_pc));
      Check(label + " carries sequence number " + Dec(i),
            event.seq == static_cast<uint64_t>(i), "seq=" + Dec(event.seq));
      Check(label + (want.rd > 0 ? " writes a register" : " writes no register"),
            event.has_rd == (want.rd > 0),
            "has_rd=" + Dec(event.has_rd) + " expected " + Dec(want.rd > 0));
      if (want.rd > 0) {
        Check(label + " writes x" + Dec(want.rd), event.rd == static_cast<uint8_t>(want.rd),
              "rd=x" + Dec(event.rd) + " expected x" + Dec(want.rd));
        Check(label + " carries the ISA's value",
              event.rd_value == want.value,
              "x" + Dec(want.rd) + "=" + U64(event.rd_value) + " expected " +
                  U64(want.value));
      }
      if (want.is_trap) {
        // The precise-trap identity: the event retires AS a trap, carrying the
        // privilege spec's cause and tval, and writes no register.
        Check(label + " retires as the trap the ISA specifies",
              event.is_trap && !event.has_rd &&
                  event.cause == want.trap_cause && event.tval == want.trap_tval,
              "trap=" + Dec(event.is_trap) + " cause=" + U64(event.cause) +
                  " expected " + U64(want.trap_cause) + " tval=" +
                  U64(event.tval) + " expected " + U64(want.trap_tval));
      } else {
        Check(label + " is neither a trap nor a store",
              !event.is_trap && (event.is_store == want.is_store),
              "trap=" + Dec(event.is_trap) + " store=" + Dec(event.is_store) +
                  " expected store=" + Dec(want.is_store));
      }
    }
    for (size_t i = expected; i < retires_.size(); i++) {
      Check("retire " + Dec(i) + " belongs to the handler, not the program",
            retires_.events()[i].pc >= kHandlerPc,
            "pc=" + U64(retires_.events()[i].pc) + " handler=" +
                U64(kHandlerPc));
    }

    // The ECALL raised ecall-from-M: exactly one trap pulse, with the
    // privilege spec's cause, the ECALL's own PC as mepc, mtval 0, and the
    // handler (the installed Direct-mode mtvec) as the target.
    Check("the program took exactly one trap", traps_.size() == 1,
          "traps=" + Dec(traps_.size()) + " -- " + Diagnose() +
              (traps_.empty() ? "" : " first cause=" + U64(traps_[0].cause) +
                   " epc=" + U64(traps_[0].epc)) +
              (traps_.size() < 2 ? "" : " second cause=" + U64(traps_[1].cause) +
                   " epc=" + U64(traps_[1].epc)));
    if (traps_.size() == 1) {
      const uint64_t ecall_pc = pc_of[expected - 1];
      Check("the trap is ecall-from-M at the ECALL's own PC",
            traps_[0].cause == kExcEcallM && traps_[0].epc == ecall_pc &&
                traps_[0].tval == 0 && traps_[0].target == kHandlerPc,
            "cause=" + U64(traps_[0].cause) + " epc=" + U64(traps_[0].epc) +
                " expected " + U64(ecall_pc) + " tval=" + U64(traps_[0].tval) +
                " target=" + U64(traps_[0].target) + " expected " +
                U64(kHandlerPc));
    }
    Check("the m-mode CSRs carry the ecall-from-M trap: mcause 11, mepc at "
          "the ECALL, mtval 0",
          dut_->o_csr_mcause_o == kExcEcallM &&
              dut_->o_csr_mepc_o == pc_of[expected - 1] &&
              dut_->o_csr_mtval_o == 0,
          "mcause=" + U64(dut_->o_csr_mcause_o) + " mepc=" +
              U64(dut_->o_csr_mepc_o) + " mtval=" + U64(dut_->o_csr_mtval_o));
    Check("the run ended through the exit protocol: TOHOST holds the pass code",
          mem_->finished() && mem_->passed() && mem_->exit_code() == 1,
          "finished=" + Dec(mem_->finished() ? 1 : 0) + " exit_code=" +
              U64(mem_->exit_code()));
    Check("no journal overflow", dut_->o_journal_ovf_o == 0,
          "journal=" + Dec(dut_->o_journal_ovf_o));
    Check("every fetch and every retire was inside the memory map",
          imem_.faults() == 0 && mem_->access_fault_count() == 0,
          "imem faults=" + Dec(imem_.faults()) + " model faults=" +
              Dec(mem_->access_fault_count()));

    phase1_retires_ = retires_.size();
    phase1_cycles_ = cycles_;
  }

  void RunReservedChecks(const std::vector<ReservedPhase>& phases) {
    for (const ReservedPhase& phase : phases) {
      RunReservedPhase(phase);
      ++reserved_phases_;
    }
  }

  std::string Summary(const Case& c) const {
    return std::string("case=") + c.id + " retires=" + Dec(phase1_retires_) +
           " cycles=" + Dec(phase1_cycles_) + " reserved_phases=" +
           Dec(reserved_phases_) + " traps=" + Dec(traps().size()) +
           " free=" + Dec(dut_->o_free_count_o);
  }

 private:
  void Cycle(bool rst) {
    dut_->rst = rst ? 1 : 0;
    dut_->imem_req_ready_i = rst ? 0 : 1;
    if (!rst && imem_.HasResponse()) {
      const Imem::Request& request = imem_.Response();
      dut_->imem_rsp_valid_i = 1;
      dut_->imem_rsp_rdata_i = static_cast<uint32_t>(imem_.ResponseWord());
      dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i = request.id;
      dut_->imem_rsp_epoch_i = request.epoch;
      dut_->imem_rsp_len_i = 4;
    } else {
      dut_->imem_rsp_valid_i = 0;
      dut_->imem_rsp_rdata_i = 0;
      dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i = 0;
      dut_->imem_rsp_epoch_i = 0;
      dut_->imem_rsp_len_i = 0;
    }
    dut_->dmem_req_ready_i = rst ? 0 : 1;
    if (!rst && dmem_.HasResponse()) {
      const mosaic_ref::DataMem::Rsp& rsp = dmem_.CurrentResponse();
      dut_->dmem_rsp_valid_i = 1;
      dut_->dmem_rsp_rdata_i = rsp.rdata;
      dut_->dmem_rsp_fault_i = rsp.fault ? 1 : 0;
    } else {
      dut_->dmem_rsp_valid_i = 0;
      dut_->dmem_rsp_rdata_i = 0;
      dut_->dmem_rsp_fault_i = 0;
    }
    for (uint32_t c = 0; c < dut_->o_geom_clusters_o; c++) {
      dut_->arb_req_valid_i[c] = 0;
      dut_->arb_req_pc_i[c] = 0;
      dut_->arb_req_idx_i[c] = 0;
      dut_->arb_req_gen_i[c] = 0;
      dut_->arb_req_taken_i[c] = 0;
    }
    dut_->arb_head_valid_i = 0;
    dut_->arb_head_index_i = 0;
    dut_->arb_head_gen_i = 0;
    dut_->arb_head_occupied_i = 0;
    dut_->arb_head_retire_i = 0;

    dut_->eval();
    if (!rst) Observe();
    ModelStep(rst);
    Edge();
    ++cycles_;
  }

  void Edge() {
    dut_->clk = 1;
    dut_->eval();
    clk_->Tick();
    dut_->clk = 0;
    dut_->eval();
  }

  void ModelStep(bool rst) {
    if (bus_reset_.MayAccept(rst, dut_->imem_req_valid_o && dut_->imem_req_ready_i)) {
      imem_.Accept(dut_->imem_req_addr_o, static_cast<uint32_t>(dut_->imem_req_id_o),
                   static_cast<uint32_t>(dut_->imem_req_epoch_o));
    }
    if (bus_reset_.MayDeliver(rst) && dut_->imem_rsp_valid_i && dut_->imem_rsp_ready_o &&
        imem_.HasResponse()) {
      imem_.PopResponse();
    }
    imem_.Advance();

    if (bus_reset_.MayAccept(rst, dut_->dmem_req_valid_o && dut_->dmem_req_ready_i)) {
      mosaic_ref::DataMem::Request req;
      req.we = dut_->dmem_req_we_o != 0;
      req.addr = dut_->dmem_req_addr_o;
      req.size = static_cast<uint32_t>(dut_->dmem_req_size_o);
      req.wstrb = static_cast<uint32_t>(dut_->dmem_req_wstrb_o);
      req.wdata = dut_->dmem_req_wdata_o;
      dmem_.Accept(req, cycles_);
    }
    if (bus_reset_.MayDeliver(rst) && dut_->dmem_rsp_valid_i && dut_->dmem_rsp_ready_o &&
        dmem_.HasResponse()) {
      dmem_.PopResponse();
    }
    dmem_.Advance();
  }

  void Observe() {
    Check("the commit counter counts RETIRE events, never TRAP records",
          dut_->o_commit_o == committed_events_,
          "counter=" + Dec(dut_->o_commit_o) +
              " committed_events=" + Dec(committed_events_));
    Check("ROB occupancy is within the ROB",
          dut_->o_rob_occupied_o <= g_.rob_entries,
          "occupied=" + Dec(dut_->o_rob_occupied_o));

    if (dut_->o_trap_valid_o != 0) {
      // One pulse per architectural trap entry: cause, tval, the faulting PC
      // and the Direct-mode vector the hart jumps to.
      TrapObs t;
      t.cause = dut_->o_trap_cause_o;
      t.tval = dut_->o_trap_tval_o;
      t.epc = dut_->o_trap_epc_o;
      t.target = dut_->o_trap_target_o;
      traps_.push_back(t);
    }

    const uint32_t mask = static_cast<uint32_t>(dut_->ev_valid_o) & ret_mask_;
    for (uint32_t lane = 0; lane < g_.retire_width && lane < 32; lane++) {
      if ((mask & (1u << lane)) == 0) continue;
      mosaic::RetireEvent event;
      event.hart = 0;
      event.seq = mosaic::PackedField(dut_->ev_seq_o, lane, g_.seq_w);
      event.pc = PayloadLane(dut_->ev_pc_o, lane);
      event.insn_len = static_cast<uint8_t>(
          mosaic::PackedField(dut_->ev_len_o, lane, 3));
      event.has_rd = mosaic::PackedField(dut_->ev_reg_we_o, lane, 1) != 0;
      event.rd = static_cast<uint8_t>(mosaic::PackedField(dut_->ev_rd_o, lane, 5));
      event.rd_value = PayloadLane(dut_->ev_value_o, lane);
      event.is_trap = mosaic::PackedField(dut_->ev_trap_o, lane, 1) != 0;
      event.cause = PayloadLane(dut_->ev_trap_cause_o, lane);
      event.tval = PayloadLane(dut_->ev_trap_tval_o, lane);
      event.is_store = mosaic::PackedField(dut_->ev_store_o, lane, 1) != 0;
      retires_.Record(event);
      if (!event.is_trap) ++committed_events_;
    }

    const bool progressed = dut_->o_commit_o != last_commit_ ||
                            dut_->o_wb_pub_valid_o != 0 ||
                            dut_->o_dbg_alloc_ctr_o != last_alloc_;
    last_commit_ = dut_->o_commit_o;
    last_alloc_ = dut_->o_dbg_alloc_ctr_o;
    if (progressed) last_progress_ = cycles_;
  }

  void RunReservedPhase(const ReservedPhase& phase) {
    *mem_ = mosaic::MemoryModel();  // independent RAM and exit protocol per program
    retires_ = mosaic::EventTap();
    committed_events_ = 0;
    traps_.clear();
    cycles_ = 0;
    last_commit_ = 0;
    last_alloc_ = 0;
    last_progress_ = 0;
    // The phase is a fresh program: the startup (mtvec <- the handler, the
    // probe pointer, and a known sentinel in x8 -- the destination register
    // every reserved encoding below names), the reserved encoding, a legal
    // c.nop neighbour in the next slot (so the illegal count is unambiguous
    // and the handler's recovery lands on it), and ECALL filler everywhere
    // after. A mutant that legalises the reserved encoding executes it and
    // writes x8 before the filler's ECALL -- a missing cause-2 trap and a
    // clobbered sentinel, not a silent pass.
    uint64_t addr = g_.reset_vector;
    auto put32 = [&](uint32_t word) {
      const mosaic::AccessStatus st = mem_->Write(addr, 4, word);
      if (st != mosaic::AccessStatus::kOk) {
        Fail("the reserved phase image could not be written",
             "address " + U64(addr) + ": " + mosaic::AccessStatusName(st));
      }
      addr += 4;
    };
    auto put16 = [&](uint32_t half) {
      const mosaic::AccessStatus st = mem_->Write(addr, 2, half & 0xFFFFu);
      if (st != mosaic::AccessStatus::kOk) {
        Fail("the reserved phase image could not be written",
             "address " + U64(addr) + ": " + mosaic::AccessStatusName(st));
      }
      addr += 2;
    };
    put32(EncAddi(28, 0, 1));
    put32(EncSlli(28, 28, 31));
    put32(EncAddi(28, 28, 0x400));
    put32(EncCsrrw(0, kCsrMtvec, 28));  // mtvec <- the handler
    put32(EncAddi(25, 0, 1));
    put32(EncSlli(25, 25, 31));
    put32(EncAddi(25, 25, 0x600));   // the handler's probe pointer
    put32(EncAddi(8, 0, 0x5A));      // the destination sentinel
    const uint64_t reserved_pc = addr;
    put16(phase.word);               // the reserved encoding
    put16(0x0001u);                  // c.nop: the recovery target
    for (int i = 0; i < kFillerWords; i++) put32(kEcall);
    LoadHandler();
    Reset(kResetCycles);
    while (!mem_->finished()) {
      Cycle(false);
      if (cycles_ >= window_) {
        Fail("the reserved encoding never reached its exit protocol within " +
                 Dec(window_) + " cycles",
             std::string(phase.name) + ": " + Diagnose() + " traps=" + Dec(traps_.size()));
      }
    }
    for (int i = 0; i < 8; ++i) Cycle(false);

    const std::string op = phase.name;
    // Two traps: the reserved encoding as illegal-instruction, then the
    // ECALL filler the handler's recovery (through the c.nop) resumed into.
    Check(op + " takes exactly two traps (the refusal, then the post-recovery "
          "ECALL)",
          traps_.size() == 2,
          "traps=" + Dec(traps_.size()) + " -- " + Diagnose());
    if (traps_.size() == 2) {
      Check(op + " is refused as illegal-instruction (cause 2) at its own PC, "
            "with its instruction bits in mtval, vectored to the handler",
            traps_[0].cause == kExcIllegal && traps_[0].epc == reserved_pc &&
                traps_[0].tval == phase.word && traps_[0].target == kHandlerPc,
            "cause=" + U64(traps_[0].cause) + " epc=" + U64(traps_[0].epc) +
                " expected " + U64(reserved_pc) + " tval=" +
                U64(traps_[0].tval) + " expected " + U64(phase.word) +
                " target=" + U64(traps_[0].target));
      Check(op + " recovers precisely: the 2-byte skip lands on the c.nop and "
            "the following ECALL raises ecall-from-M",
            traps_[1].cause == kExcEcallM &&
                traps_[1].epc == reserved_pc + 4 && traps_[1].tval == 0,
            "cause=" + U64(traps_[1].cause) + " epc=" + U64(traps_[1].epc) +
                " expected " + U64(reserved_pc + 4) + " tval=" +
                U64(traps_[1].tval));
    }

    // Nothing was written by the refusal: the only non-handler retires are
    // the reserved encoding's trap event and the c.nop (no write), then the
    // ECALL's trap event.
    size_t non_handler = 0;
    for (const mosaic::RetireEvent& event : retires_.events()) {
      if (event.pc < reserved_pc || event.pc >= kHandlerPc) continue;
      ++non_handler;
      const bool ok =
          event.pc == reserved_pc
              ? (event.is_trap && event.cause == kExcIllegal && !event.has_rd)
              : (event.pc == reserved_pc + 2
                     ? (!event.is_trap && !event.has_rd)
                     : (event.pc == reserved_pc + 4 && event.is_trap &&
                        event.cause == kExcEcallM && !event.has_rd));
      Check(op + ": precise refusal, legal c.nop and ECALL carry no register write",
            ok, "pc=" + U64(event.pc) + " trap=" + Dec(event.is_trap) +
                    " has_rd=" + Dec(event.has_rd));
    }
    Check(op + " publishes refusal, c.nop and final ECALL exactly once",
          non_handler == 3, "non-handler events=" + Dec(non_handler));

    // The handler's own record of both entries, read back from RAM. Entry 0
    // carries the x8 sentinel: the refusal left the destination untouched.
    struct Entry { uint64_t cause, epc, tval, x8; };
    const Entry want[2] = {{kExcIllegal, reserved_pc, phase.word, 0x5A},
                           {kExcEcallM, reserved_pc + 4, 0, 0x5A}};
    for (int e = 0; e < 2; e++) {
      uint64_t cause = 0, epc = 0, tval = 0, x8 = 0;
      mem_->Read(kSlotBase + 32ull * e, 8, &cause);
      mem_->Read(kSlotBase + 32ull * e + 8, 8, &epc);
      mem_->Read(kSlotBase + 32ull * e + 16, 8, &tval);
      mem_->Read(kSlotBase + 32ull * e + 24, 8, &x8);
      Check(op + ": handler probe entry " + Dec(e) +
                " records mcause/mepc/mtval and the untouched x8",
            cause == want[e].cause && epc == want[e].epc &&
                tval == want[e].tval && x8 == want[e].x8,
            "mcause=" + U64(cause) + " mepc=" + U64(epc) + " mtval=" +
                U64(tval) + " x8=" + U64(x8) + " expected {" +
                U64(want[e].cause) + ", " + U64(want[e].epc) + ", " +
                U64(want[e].tval) + ", " + U64(want[e].x8) + "}");
    }
    Check(op + " ends through the exit protocol: TOHOST holds the pass code",
          mem_->finished() && mem_->passed() && mem_->exit_code() == 1,
          "finished=" + Dec(mem_->finished() ? 1 : 0) + " exit_code=" +
              U64(mem_->exit_code()));
    Check(op + ": the m-mode CSRs carry the final (ecall) trap",
          dut_->o_csr_mcause_o == kExcEcallM &&
              dut_->o_csr_mepc_o == reserved_pc + 4 &&
              dut_->o_csr_mtval_o == 0,
          "mcause=" + U64(dut_->o_csr_mcause_o) + " mepc=" +
              U64(dut_->o_csr_mepc_o) + " mtval=" + U64(dut_->o_csr_mtval_o));
  }

  // The handler image, written wherever a program (or phase) needs it.
  void LoadHandler() {
    const std::vector<uint32_t> words = HandlerWords();
    for (size_t i = 0; i < words.size(); i++) {
      WriteWord(kHandlerPc + 4ull * static_cast<uint64_t>(i), words[i],
                "trap handler");
    }
  }

  std::string Diagnose() const {
    return "ROB head pc=" + U64(dut_->o_dbg_head_pc_o) +
           " head_rd=x" + Dec(dut_->o_dbg_desc_rd_o[0]) +
           " retired=" + Dec(dut_->o_commit_o) +
           " allocated=" + Dec(dut_->o_dbg_alloc_ctr_o) +
           " inserted=" + Dec(dut_->o_dbg_ins_ctr_o) +
           " occupied=" + Dec(dut_->o_rob_occupied_o) +
           " illegal=" + Dec(dut_->o_illegal_o) +
           " traps=" + Dec(traps_.size()) +
           " last_progress=cycle " + Dec(last_progress_);
  }


  void Check(const std::string& what, bool ok, const std::string& detail) {
    reporter_->Check(ok, what + (ok ? "" : " -- " + detail));
    if (!ok) Fail(what, detail);
  }

  void WriteWord(uint64_t addr, uint32_t word, const char* what) {
    const mosaic::AccessStatus status = mem_->Write(addr, 4, word);
    if (status != mosaic::AccessStatus::kOk) {
      Fail("the " + std::string(what) + " image could not be written",
           "address " + U64(addr) + ": " + mosaic::AccessStatusName(status));
    }
  }

  Vmosaic_core_tb* dut_;
  mosaic::ClockDriver* clk_;
  mosaic::Reporter* reporter_;
  Geometry g_;
  mosaic::MemoryModel* mem_;
  Imem imem_;
  mosaic_ref::DataMem dmem_;
  mosaic::BusResetGate bus_reset_;
  uint64_t window_;

  uint32_t ret_mask_ = 0;
  uint64_t cycles_ = 0;
  mosaic::EventTap retires_;
  uint32_t committed_events_ = 0;
  std::vector<TrapObs> traps_;
  uint64_t last_commit_ = 0;
  uint64_t last_alloc_ = 0;
  uint64_t last_progress_ = 0;
  size_t phase1_retires_ = 0;
  uint64_t phase1_cycles_ = 0;
  uint32_t reserved_phases_ = 0;
};

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "%s\n", error.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);

  if (options.case_id != "core.zcb_program") {
    std::fprintf(stderr, "unknown case %s\n", options.case_id.c_str());
    return mosaic::kExitUsage;
  }
  const Case c = BuildZcb();

  mosaic::Reporter reporter(options,
                            std::string("Verilator ") + Verilated::productVersion());
  mosaic::ClockDriver clk;
  mosaic::MemoryModel memory;
  Vmosaic_core_tb dut;

  std::string detail;
  bool passed = true;
  try {
    dut.clk = 0;
    dut.rst = 0;
    dut.eval();
    const Geometry geometry = ReadGeometry(&dut);

    Driver driver(&dut, &clk, &reporter, geometry, &memory, kStallWindow);
    driver.GeometryChecks();
    driver.Preload(c.data);
    driver.LoadProgram(c.program);
    driver.Reset(kResetCycles);
    driver.Run();
    driver.FinalChecks(c);
    driver.DrainAndCheckStores(c.stores);
    driver.RunReservedChecks(c.reserved);
    detail = driver.Summary(c);
  } catch (const Failure& f) {
    reporter.Mismatch(f.what, "the I-093 Zcb group executes through the core",
                      "the machine stalled or produced the wrong value");
    passed = false;
    detail = "contract violated: " + f.what;
  }

  dut.final();
  reporter.Check(passed, "no contract violation");
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
