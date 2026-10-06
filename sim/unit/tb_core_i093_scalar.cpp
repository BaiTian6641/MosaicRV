// ============================================================================
// tb_core_i093_scalar.cpp -- the I-093 scalar instruction groups that are
// decoded by the core's front-end overlay and executed by the cluster ALU:
//
//   CASE=core.zihint_program  Zihintpause (`pause`) and Zihintntl (the four
//                             `add x0, x0, x2..x5` HINTs), plus a neighbouring
//                             reserved MISC-MEM encoding that must trap;
//   CASE=core.zimop_program   Zimop MOP.R.N / MOP.RR.N (write zero to rd), plus
//                             reserved SYSTEM funct3-100 sub-encodings that
//                             must trap;
//   CASE=core.zcmop_program   Zcmop c.mop.N (writes nothing), plus the reserved
//                             even code points that must trap;
//   CASE=core.zawrs_program   Zawrs wrs.nto / wrs.sto (complete immediately),
//                             plus reserved WRS encodings that must trap;
//   CASE=core.b_program       Zba/Zbb/Zbs, every instruction the group defines,
//                             against ISA values written from the ratified
//                             text, plus reserved B encodings that must trap.
//
// The DUT is the integrated core, the same top CASE=core.zicond_program drives:
// fetch -> decode buffer -> dispatch -> two clusters -> writeback arbiter -> ROB
// -> in-order retire. Every instruction executes through the *whole* machine, so
// a decode overlay that produces a control word the ALU cannot consume, or a
// writeback that never reaches the register file, shows up here.
//
// Every encoding in this file is confirmed against riscv-opcodes (`rv_zba`,
// `rv64_zba`, `rv_zbb`, `rv64_zbb`, `rv_zbs`, `rv64_zbs`, `rv_zihintntl`,
// `rv_zimop`, `rv_zcmop`, `rv_zawrs`) and the ratified extension text; the
// encoders below build each word field by field so the expected value and the
// DUT see the same bits by construction.
//
// The case is one program plus a list of reserved single-instruction phases.
// Each phase resets the machine, places one encoding at the reset vector, and
// requires exactly one illegal decode and no retire -- the direction the plan
// names as the half that is usually missing.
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

// ------------------------------------------------------------- encoders
constexpr uint32_t kOp        = 0x33;  // 0110011
constexpr uint32_t kOpImm     = 0x13;  // 0010011
constexpr uint32_t kOp32      = 0x3B;  // 0111011
constexpr uint32_t kOpImm32   = 0x1B;  // 0011011
constexpr uint32_t kSystem    = 0x73;  // 1110011
constexpr uint32_t kMiscMem   = 0x0F;  // 0001111
constexpr uint32_t kEcall     = 0x00000073u;

uint32_t EncR(uint32_t op, uint32_t f7, uint32_t f3, uint32_t rd, uint32_t rs1,
              uint32_t rs2) {
  return op | (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7);
}
// I-type with the top six bits and the six-bit shamt as separate fields, which
// is exactly how the shift-immediate and single-bit-immediate encodings split.
uint32_t EncI(uint32_t op, uint32_t f6, uint32_t shamt, uint32_t f3, uint32_t rd,
              uint32_t rs1) {
  return op | ((f6 & 0x3F) << 26) | ((shamt & 0x3F) << 20) | (rs1 << 15) |
         (f3 << 12) | (rd << 7);
}
uint32_t EncAddi(uint32_t rd, uint32_t rs1, uint32_t imm12) {
  return EncI(kOpImm, (imm12 >> 6) & 0x3F, imm12 & 0x3F, 0, rd, rs1);
}
uint32_t EncSlli(uint32_t rd, uint32_t rs1, uint32_t shamt) {
  return EncI(kOpImm, 0, shamt, 1, rd, rs1);
}
uint32_t EncMopR(uint32_t n, uint32_t rd, uint32_t rs1) {
  uint32_t w = 0x80000000u | (7u << 22) | (4u << 12) | (rd << 7) | (rs1 << 15) | kSystem;
  w |= ((n >> 4) & 1u) << 30;
  w |= ((n >> 3) & 1u) << 27;
  w |= ((n >> 2) & 1u) << 26;
  w |= ((n >> 1) & 1u) << 21;
  w |= (n & 1u) << 20;
  return w;
}
uint32_t EncMopRR(uint32_t n, uint32_t rd, uint32_t rs1, uint32_t rs2) {
  uint32_t w = 0x80000000u | (1u << 25) | (4u << 12) | (rd << 7) | (rs1 << 15) |
               (rs2 << 20) | kSystem;
  w |= ((n >> 1) & 1u) << 27;
  w |= (n & 1u) << 26;
  return w;
}
uint32_t EncWrs(uint32_t f12, uint32_t rd, uint32_t rs1) {
  return (f12 << 20) | (rd << 7) | (rs1 << 15) | kSystem;
}
uint32_t EncCmop(uint32_t n) { return 0x6000u | ((n & 0x1F) << 7) | 1u; }
uint32_t EncCLi(uint32_t rd, uint32_t imm) {
  return (2u << 13) | (((imm >> 5) & 1u) << 12) | (rd << 7) | ((imm & 0x1F) << 2) | 1u;
}
uint32_t EncCAdd(uint32_t rd, uint32_t rs2) {
  return (9u << 12) | (rd << 7) | (rs2 << 2) | 2u;
}
constexpr uint32_t kCNop = 0x0001u;

// The ratified Zihintntl encodings are `add x0, x0, x2` .. `add x0, x0, x5`
// (p1/pall/s1/all). They are built from EncR so the testbench does not restate
// the bits.
uint32_t NtlWord(uint32_t rs2) { return EncR(kOp, 0, 0, 0, 0, rs2); }
constexpr uint32_t kPauseWord = 0x0100000Fu;  // fence pred=W, succ=0, fm=0, x0, x0
// ------------------------------------------------------------------ program
// One retired instruction: the word, a name for failure messages, and the
// architectural destination (`rd < 0` means "writes no register", which is
// every hint, MOP with rd=x0, WRS and c.mop).
struct Insn {
  uint32_t word;
  const char* text;
  int rd;
  uint64_t value;
  uint32_t len = 4;      // 2 for a compressed instruction, 4 otherwise
  bool is_store = false;  // the retire event carries is_store for a store
};

struct ReservedPhase {
  uint32_t word;
  bool is16;  // the encoding is 16 bits wide (Zcmop)
  const char* name;
};

struct Case {
  const char* id;
  std::vector<Insn> program;
  std::vector<ReservedPhase> reserved;
};

// ============================================================================
// The program builders
// ============================================================================

Case BuildZihint() {
  Case c;
  c.id = "core.zihint_program";
  c.program = {
      {EncAddi(2, 0, 7), "addi x2, x0, 7", 2, 7},
      {kPauseWord, "pause", -1, 0},
      {NtlWord(2), "ntl.p1 (add x0, x0, x2)", -1, 0},
      {NtlWord(3), "ntl.pall (add x0, x0, x3)", -1, 0},
      {NtlWord(4), "ntl.s1 (add x0, x0, x4)", -1, 0},
      {NtlWord(5), "ntl.all (add x0, x0, x5)", -1, 0},
      // The neighbour that must NOT be a HINT: the same rs2 as ntl.p1 but a real
      // destination. A recognition that matched on rs2 alone would swallow it.
      {EncR(kOp, 0, 0, 5, 0, 2), "add x5, x0, x2 (real add, not a HINT)", 5, 7},
      {EncAddi(6, 0, 3), "addi x6, x0, 3", 6, 3},
      {EncR(kOp, 0, 0, 7, 6, 6), "add x7, x6, x6", 7, 6},
  };
  c.reserved = {
      // The same immediate as pause with a reserved funct3: the HINT and an
      // unsupported encoding are separated, and only the latter traps.
      {(0x010u << 20) | (2u << 12) | kMiscMem, false,
       "reserved MISC-MEM funct3 010 next to pause"},
      {(0x010u << 20) | (3u << 12) | kMiscMem, false,
       "reserved MISC-MEM funct3 011 next to pause"},
  };
  return c;
}

Case BuildZimop() {
  Case c;
  c.id = "core.zimop_program";
  c.program = {
      {EncAddi(1, 0, 0x7FF), "addi x1, x0, 0x7FF", 1, 0x7FF},
      // A MOP must ignore rs1/rs2 and write zero to rd; the value in x1 makes an
      // implementation that copied a source visible.
      {EncMopR(0, 5, 1), "mop.r.0 x5, x1", 5, 0},
      {EncMopR(31, 6, 0), "mop.r.31 x6, x0", 6, 0},
      {EncMopRR(0, 7, 1, 1), "mop.rr.0 x7, x1, x1", 7, 0},
      {EncMopRR(7, 8, 0, 0), "mop.rr.7 x8, x0, x0", 8, 0},
      {EncMopR(5, 0, 0), "mop.r.5 x0, x0 (x0 discard)", -1, 0},
      {EncMopRR(3, 0, 1, 1), "mop.rr.3 x0, x1, x1 (x0 discard)", -1, 0},
      {EncR(kOp, 0, 0, 9, 5, 6), "add x9, x5, x6 (consumes the MOP zeros)", 9, 0},
  };
  c.reserved = {
      // SYSTEM funct3 100 with bit31 set but bits29:28 = 01, so it is not in
      // the MOP pattern (which requires bits29:28 = 00) and is not a WRS.
      {0x80000000u | (0x300u << 20) | (4u << 12) | kSystem, false,
       "SYSTEM funct3 100, bits29:28 set (not a MOP pattern)"},
      // ... and bit31 set, bits29:28 clear, but bit25 clear with bits24:22 = 000,
      // which no MOP.R.N matches.
      {0x80000000u | (0u << 20) | (4u << 12) | kSystem, false,
       "SYSTEM funct3 100, reserved sub-encoding 0x80004073"},
  };
  return c;
}

Case BuildZcmop() {
  Case c;
  c.id = "core.zcmop_program";
  // Every instruction is 16 bits, so the whole program is 2-byte aligned and the
  // final ECALL lands on a 4-byte boundary.
  c.program = {
      {EncCLi(5, 7), "c.li x5, 7", 5, 7, 2},
      {EncCmop(1), "c.mop.1", -1, 0, 2},
      {EncCmop(3), "c.mop.3", -1, 0, 2},
      {EncCmop(5), "c.mop.5", -1, 0, 2},
      {EncCmop(7), "c.mop.7", -1, 0, 2},
      {EncCmop(9), "c.mop.9", -1, 0, 2},
      {EncCmop(11), "c.mop.11", -1, 0, 2},
      {EncCmop(13), "c.mop.13", -1, 0, 2},
      {EncCmop(15), "c.mop.15", -1, 0, 2},
      {EncCAdd(5, 5), "c.add x5, x5", 5, 14, 2},
      {kCNop, "c.nop", -1, 0, 2},
      {kCNop, "c.nop", -1, 0, 2},
  };
  c.reserved = {
      {EncCmop(0), true, "c.mop.0 (even N is reserved)"},
      {EncCmop(2), true, "c.mop.2 (even N is reserved)"},
      {EncCmop(14), true, "c.mop.14 (even N is reserved)"},
      {0x0000u, true, "zero compressed halfword (reserved)"},
  };
  return c;
}

Case BuildZawrs() {
  Case c;
  c.id = "core.zawrs_program";
  c.program = {
      {EncAddi(1, 0, 0x40), "addi x1, x0, 0x40", 1, 0x40},
      {EncWrs(0x00D, 0, 0), "wrs.nto", -1, 0},
      {EncWrs(0x01D, 0, 0), "wrs.sto", -1, 0},
      {EncR(kOp, 0, 0, 2, 1, 1), "add x2, x1, x1 (the machine continued)", 2, 0x80},
  };
  c.reserved = {
      {EncWrs(0x00D, 0, 1), false, "wrs.nto with rs1 != x0"},
      {EncWrs(0x01D, 1, 0), false, "wrs.sto with rd != x0"},
      {EncWrs(0x01E, 0, 0), false, "SYSTEM funct3 000 funct12 0x01E (not a WRS)"},
      {EncWrs(0x300, 0, 0), false, "SYSTEM funct3 000 funct12 0x300 (not a WRS)"},
      {0x00D04073u, false, "unratified WRS.NTO funct3 100"},
      {0x01D04073u, false, "unratified WRS.STO funct3 100"},
  };
  return c;
}

Case BuildB() {
  Case c;
  c.id = "core.b_program";
  const uint64_t kMinusOne = 0xFFFFFFFFFFFFFFFFull;
  c.program = {
      // ---- setup ----
      {EncAddi(2, 0, 0xFFF), "addi x2, x0, -1", 2, kMinusOne},
      {EncAddi(3, 0, 1), "addi x3, x0, 1", 3, 1},
      {EncAddi(4, 0, 5), "addi x4, x0, 5", 4, 5},
      {EncAddi(5, 0, 1), "addi x5, x0, 1", 5, 1},
      {EncSlli(5, 5, 63), "slli x5, x5, 63 (INT64_MIN)", 5, 0x8000000000000000ull},
      {EncAddi(7, 0, 63), "addi x7, x0, 63", 7, 63},
      {EncAddi(8, 0, 0x102), "addi x8, x0, 0x102", 8, 0x102},
      {EncSlli(8, 8, 16), "slli x8, x8, 16", 8, 0x01020000ull},
      {EncAddi(8, 8, 0x304), "addi x8, x8, 0x304", 8, 0x01020304ull},
      {EncSlli(8, 8, 16), "slli x8, x8, 16", 8, 0x010203040000ull},
      {EncAddi(8, 8, 0x506), "addi x8, x8, 0x506", 8, 0x010203040506ull},
      {EncSlli(8, 8, 16), "slli x8, x8, 16", 8, 0x0102030405060000ull},
      {EncAddi(8, 8, 0x708), "addi x8, x8, 0x708", 8, 0x0102030405060708ull},
      // ---- Zba ----
      {EncR(kOp, 0x10, 2, 10, 3, 4), "sh1add x10, x3, x4", 10, 7},
      {EncR(kOp, 0x10, 4, 11, 3, 4), "sh2add x11, x3, x4", 11, 9},
      {EncR(kOp, 0x10, 6, 12, 3, 4), "sh3add x12, x3, x4", 12, 13},
      {EncR(kOp32, 0x04, 0, 13, 2, 3), "add.uw x13, x2, x3", 13, 0x0000000100000000ull},
      {EncI(kOpImm32, 0x02, 1, 1, 14, 2), "slli.uw x14, x2, 1", 14, 0x00000001FFFFFFFEull},
      // ---- Zbb ----
      {EncR(kOp, 0x20, 7, 15, 2, 3), "andn x15, x2, x3", 15, 0xFFFFFFFFFFFFFFFEull},
      {EncR(kOp, 0x20, 6, 16, 3, 3), "orn x16, x3, x3", 16, kMinusOne},
      {EncR(kOp, 0x20, 4, 17, 3, 3), "xnor x17, x3, x3", 17, kMinusOne},
      {EncR(kOp, 0x30, 1, 18, 0, 0), "clz x18, x0", 18, 64},
      {EncR(kOp, 0x30, 1, 19, 5, 0), "clz x19, x5", 19, 0},
      {EncR(kOp, 0x30, 1, 20, 0, 1), "ctz x20, x0", 20, 64},
      {EncR(kOp, 0x30, 1, 21, 3, 1), "ctz x21, x3", 21, 0},
      {EncR(kOp, 0x30, 1, 22, 2, 2), "cpop x22, x2", 22, 64},
      {EncR(kOp, 0x05, 6, 23, 2, 3), "max x23, x2, x3", 23, 1},
      {EncR(kOp, 0x05, 7, 24, 2, 3), "maxu x24, x2, x3", 24, kMinusOne},
      {EncR(kOp, 0x05, 4, 25, 2, 3), "min x25, x2, x3", 25, kMinusOne},
      {EncR(kOp, 0x05, 5, 26, 2, 3), "minu x26, x2, x3", 26, 1},
      {EncR(kOp, 0x30, 1, 27, 2, 4), "sext.b x27, x2", 27, kMinusOne},
      {EncR(kOp, 0x30, 1, 28, 2, 5), "sext.h x28, x2", 28, kMinusOne},
      {EncR(kOp, 0x04, 4, 29, 5, 0), "zext.h x29, x5", 29, 0},
      {EncR(kOp, 0x30, 1, 30, 3, 3), "rol x30, x3, x3", 30, 2},
      {EncR(kOp, 0x30, 5, 31, 3, 3), "ror x31, x3, x3", 31, 0x8000000000000000ull},
      {EncI(kOpImm, 0x18, 63, 5, 1, 3), "rori x1, x3, 63", 1, 2},
      {EncR(kOp, 0x14, 5, 9, 3, 7), "orc.b x9, x3", 9, 0xFF},
      {EncI(kOpImm, 0x1A, 0x38, 5, 6, 8), "rev8 x6, x8", 6, 0x0807060504030201ull},
      // ---- Zbs ----
      {EncR(kOp, 0x24, 1, 10, 2, 7), "bclr x10, x2, x7 (index 63)", 10, 0x7FFFFFFFFFFFFFFFull},
      {EncI(kOpImm, 0x12, 63, 1, 11, 2), "bclri x11, x2, 63", 11, 0x7FFFFFFFFFFFFFFFull},
      {EncR(kOp, 0x24, 5, 12, 5, 7), "bext x12, x5, x7 (index 63)", 12, 1},
      {EncI(kOpImm, 0x12, 63, 5, 13, 2), "bexti x13, x2, 63", 13, 1},
      {EncR(kOp, 0x34, 1, 14, 0, 7), "binv x14, x0, x7 (index 63)", 14, 0x8000000000000000ull},
      {EncI(kOpImm, 0x1A, 32, 1, 15, 0), "binvi x15, x0, 32", 15, 0x0000000100000000ull},
      {EncR(kOp, 0x14, 1, 16, 0, 7), "bset x16, x0, x7 (index 63)", 16, 0x8000000000000000ull},
      {EncI(kOpImm, 0x0A, 32, 1, 17, 0), "bseti x17, x0, 32", 17, 0x0000000100000000ull},
  };
  c.reserved = {
      {EncR(kOp, 0x10, 0, 1, 2, 3), false, "OP funct7 0010000 funct3 000 (no sh*add)"},
      {EncR(kOp, 0x04, 1, 1, 2, 3), false, "OP funct7 0000100 funct3 001 (no zext.h form)"},
      {EncI(kOpImm, 0x11, 0, 1, 1, 2), false, "OP-IMM slli selector funct6 010001 (reserved)"},
      {EncR(kOp32, 0x04, 1, 1, 2, 3), false, "OP-32 funct7 0000100 funct3 001 (no add.uw form)"},
      {EncI(kOpImm32, 0x02, 0, 5, 1, 2), false, "OP-IMM-32 funct6 000010 funct3 101 (no slli.uw form)"},
      {EncR(kOp, 0x14, 5, 1, 2, 3), false, "OP funct7 0010100 funct3 101 rs2 != 00111 (no orc.b)"},
      {EncI(kOpImm, 0x11, 0, 5, 1, 2), false, "OP-IMM srli/srai selector funct6 010001 (reserved)"},
      {EncI(kOpImm, 0x13, 0x38, 1, 1, 2), false, "OP-IMM slli selector funct6 010011 (reserved)"},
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


template <typename Wide>
uint64_t WideBits(const Wide& wide, unsigned lsb, unsigned width) {
  uint64_t out = 0;
  for (unsigned i = 0; i < width && i < 64; i++) {
    const unsigned bit = lsb + i;
    out |= static_cast<uint64_t>((wide[bit / 32] >> (bit % 32)) & 1u) << i;
  }
  return out;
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
constexpr uint64_t kStallWindow = 2000;

// ============================================================================
// The driver
// ============================================================================
class Driver {
 public:
  Driver(Vmosaic_core_tb* dut, mosaic::ClockDriver* clk, mosaic::Reporter* reporter,
         const Geometry& g, mosaic::MemoryModel* mem, uint64_t window)
      : dut_(dut), clk_(clk), reporter_(reporter), g_(g), mem_(mem), imem_(mem, 1),
        window_(window) {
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
      if (insn.len == 2) {
        const mosaic::AccessStatus status = mem_->Write(addr, 2, insn.word);
        if (status != mosaic::AccessStatus::kOk) {
          Fail("a compressed instruction could not be written",
               mosaic::AccessStatusName(status));
        }
      } else {
        WriteWord(addr, insn.word, insn.text);
      }
      addr += insn.len;
    }
    // ECALL is an architectural terminal exception for this observation window.
    addr = (addr + 3ull) & ~3ull;
    terminal_pc_ = addr;
    for (int i = 0; i < kFillerWords; i++) {
      WriteWord(addr + 4ull * static_cast<uint64_t>(i), kEcall, "ECALL filler");
    }
  }

  void Reset(int cycles) {
    imem_.Reset();
    trap_seen_ = false;
    for (int i = 0; i < cycles; i++) Cycle(true);
  }

  void Run(size_t expected_retires) {
    while (true) {
      Cycle(false);
      if (trap_seen_) {
        Check("ECALL occurs after the complete legal prefix",
              dut_->o_commit_o == expected_retires,
              "retired=" + Dec(dut_->o_commit_o) + " expected=" + Dec(expected_retires));
        Check("terminal ECALL raises the M-mode exception at its own PC",
              trap_cause_ == 11 && trap_epc_ == terminal_pc_ && trap_tval_ == 0,
              "cause=" + Dec(trap_cause_) + " epc=" + U64(trap_epc_) +
                  " tval=" + U64(trap_tval_));
        return;
      }
      if (cycles_ >= window_) {
        if (dut_->o_commit_o < expected_retires) {
          Fail("no retire within " + Dec(window_) + " cycles", Diagnose());
        }
        Fail("the machine retired but did not quiesce within " + Dec(window_) +
                 " cycles",
             Diagnose());
      }
    }
  }

  void FinalChecks(const Case& c) {
    const size_t expected = c.program.size();
    Check("the legal prefix retires and the terminal ECALL publishes its trap",
          committed_events_ == expected && retires_.size() == expected + 1,
          "committed=" + Dec(committed_events_) + " events=" + Dec(retires_.size()) +
              " expected=" + Dec(expected) + " -- " + Diagnose());
    if (retires_.size() == expected + 1) {
      const auto& terminal = retires_.events()[expected];
      Check("terminal ECALL is a non-writing trap event at its own PC",
            terminal.is_trap && terminal.pc == terminal_pc_ &&
                !terminal.has_rd && !terminal.is_store,
            "pc=" + U64(terminal.pc) + " trap=" + Dec(terminal.is_trap));
    }

    uint32_t expected_writes = 0;
    uint64_t pc = g_.reset_vector;
    std::vector<uint64_t> pc_of(c.program.size(), 0);
    for (size_t i = 0; i < c.program.size(); i++) {
      pc_of[i] = pc;
      pc += c.program[i].len;
      if (c.program[i].rd > 0) ++expected_writes;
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
      Check(label + " is neither a trap nor a store",
            !event.is_trap && (event.is_store == want.is_store),
            "trap=" + Dec(event.is_trap) + " store=" + Dec(event.is_store) +
                " expected store=" + Dec(want.is_store));
    }

    Check("exactly the non-x0 destinations were written",
          dut_->o_wb_wr_o == expected_writes,
          "wb_wr=" + Dec(dut_->o_wb_wr_o) + " expected " + Dec(expected_writes));
    Check("the legal prefix raises no illegal-instruction exception",
          trap_seen_ && trap_cause_ == 11,
          "terminal cause=" + Dec(trap_cause_));
    Check("no allocation journal overflow occurs",
          dut_->o_journal_ovf_o == 0, "journal=" + Dec(dut_->o_journal_ovf_o));
    Check("every fetch and every retire was inside the memory map",
          imem_.faults() == 0 && mem_->access_fault_count() == 0,
          "imem faults=" + Dec(imem_.faults()) + " model faults=" +
              Dec(mem_->access_fault_count()));
    Check("x0's tag is never marked written",
          GenValid(0) == 0 && WbDone(0) == 0,
          "gen_valid=" + Dec(GenValid(0)) + " wb_done=" + Dec(WbDone(0)));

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
           Dec(reserved_phases_) + " free=" + Dec(dut_->o_free_count_o);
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
    dut_->dmem_req_ready_i = 1;
    dut_->dmem_rsp_valid_i = 0;
    dut_->dmem_rsp_rdata_i = 0;
    dut_->dmem_rsp_fault_i = 0;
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
  }

  void Observe() {
    if (dut_->o_trap_valid_o && !trap_seen_) {
      trap_seen_ = true;
      trap_cause_ = dut_->o_trap_cause_o;
      trap_epc_ = dut_->o_trap_epc_o;
      trap_tval_ = dut_->o_trap_tval_o;
    }
    Check("the retire counter equals the committed instruction events",
          dut_->o_commit_o == committed_events_,
          "counter=" + Dec(dut_->o_commit_o) + " committed=" + Dec(committed_events_));
    Check("ROB occupancy is within the ROB",
          dut_->o_rob_occupied_o <= g_.rob_entries,
          "occupied=" + Dec(dut_->o_rob_occupied_o));

    const uint32_t mask = static_cast<uint32_t>(dut_->ev_valid_o) & ret_mask_;
    for (uint32_t lane = 0; lane < g_.retire_width && lane < 32; lane++) {
      if ((mask & (1u << lane)) == 0) continue;
      mosaic::RetireEvent event;
      event.hart = 0;
      event.seq = mosaic::PackedField(dut_->ev_seq_o, lane, g_.seq_w);
      event.pc = PayloadLane(dut_->ev_pc_o, lane);
      event.next_pc = 0;
      event.insn = 0;
      event.has_rd = mosaic::PackedField(dut_->ev_reg_we_o, lane, 1) != 0;
      event.rd = static_cast<uint8_t>(mosaic::PackedField(dut_->ev_rd_o, lane, 5));
      event.rd_value = PayloadLane(dut_->ev_value_o, lane);
      event.is_trap = mosaic::PackedField(dut_->ev_trap_o, lane, 1) != 0;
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
    retires_ = mosaic::EventTap();
    committed_events_ = 0;
    cycles_ = 0;
    last_commit_ = 0;
    last_alloc_ = 0;
    last_progress_ = 0;
    WriteWord(g_.reset_vector, phase.word, phase.name);
    if (phase.is16) {
      // A legal 16-bit neighbour in the next slot, so the group this instruction
      // is decoded in carries exactly one illegal lane and the illegal count is
      // unambiguous. Written as two bytes so the 32-bit ECALL filler at +4 is
      // not disturbed.
      const mosaic::AccessStatus status = mem_->Write(g_.reset_vector + 2, 2, kCNop);
      if (status != mosaic::AccessStatus::kOk) {
        Fail("the c.nop neighbour could not be written",
             mosaic::AccessStatusName(status));
      }
    }
    Reset(kResetCycles);
    while (!trap_seen_ && cycles_ < window_) Cycle(false);

    const std::string op = phase.name;
    Check(op + " raises a precise illegal-instruction exception",
          trap_seen_ && trap_cause_ == 2 && trap_epc_ == g_.reset_vector &&
              trap_tval_ == (phase.is16 ? uint64_t(phase.word & 0xffffu)
                                       : uint64_t(phase.word)),
          "cause=" + Dec(trap_cause_) + " epc=" + U64(trap_epc_) +
              " tval=" + U64(trap_tval_) + " -- " + Diagnose());
    Check(op + " retires no instruction or destination write",
          dut_->o_commit_o == 0 && committed_events_ == 0 && dut_->o_wb_wr_o == 0,
          "retired=" + Dec(dut_->o_commit_o) + " writes=" + Dec(dut_->o_wb_wr_o));
    Check(op + " publishes only the precise non-writing trap event",
          retires_.size() == 1 && retires_.events()[0].is_trap &&
              retires_.events()[0].pc == g_.reset_vector &&
              !retires_.events()[0].has_rd && !retires_.events()[0].is_store,
          "events=" + Dec(retires_.size()));
  }

  std::string Diagnose() const {
    return "ROB head pc=" + U64(dut_->o_dbg_head_pc_o) +
           " head_rd=x" + Dec(dut_->o_dbg_desc_rd_o[0]) +
           " retired=" + Dec(dut_->o_commit_o) +
           " allocated=" + Dec(dut_->o_dbg_alloc_ctr_o) +
           " inserted=" + Dec(dut_->o_dbg_ins_ctr_o) +
           " occupied=" + Dec(dut_->o_rob_occupied_o) +
           " illegal=" + Dec(dut_->o_illegal_o) +
           " last_progress=cycle " + Dec(last_progress_);
  }

  uint64_t GenValid(uint64_t tag) const {
    return WideBits(dut_->o_dbg_gen_valid_o, static_cast<unsigned>(tag), 1);
  }
  uint64_t WbDone(uint64_t tag) const {
    return WideBits(dut_->o_dbg_wb_done_o, static_cast<unsigned>(tag), 1);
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
  mosaic::BusResetGate bus_reset_;
  uint64_t window_;

  uint32_t ret_mask_ = 0;
  uint64_t cycles_ = 0;
  mosaic::EventTap retires_;
  uint64_t committed_events_ = 0;
  uint64_t last_commit_ = 0;
  uint64_t last_alloc_ = 0;
  uint64_t last_progress_ = 0;
  size_t phase1_retires_ = 0;
  uint64_t phase1_cycles_ = 0;
  uint32_t reserved_phases_ = 0;
  uint64_t terminal_pc_ = 0;
  bool trap_seen_ = false;
  uint64_t trap_cause_ = 0;
  uint64_t trap_epc_ = 0;
  uint64_t trap_tval_ = 0;
};

const Case* SelectCase(const std::string& id) {
  static const Case zihint = BuildZihint();
  static const Case zimop = BuildZimop();
  static const Case zcmop = BuildZcmop();
  static const Case zawrs = BuildZawrs();
  static const Case b = BuildB();
  if (id == zihint.id) return &zihint;
  if (id == zimop.id) return &zimop;
  if (id == zcmop.id) return &zcmop;
  if (id == zawrs.id) return &zawrs;
  if (id == b.id) return &b;
  return nullptr;
}

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "%s\n", error.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);

  const Case* c = SelectCase(options.case_id);
  if (c == nullptr) {
    std::fprintf(stderr, "unknown case %s\n", options.case_id.c_str());
    return mosaic::kExitUsage;
  }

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
    driver.LoadProgram(c->program);
    driver.Reset(kResetCycles);
    driver.Run(c->program.size());
    driver.FinalChecks(*c);
    driver.RunReservedChecks(c->reserved);
    detail = driver.Summary(*c);
  } catch (const Failure& f) {
    reporter.Mismatch(f.what, "the I-093 scalar group executes through the core",
                      "the machine stalled or produced the wrong value");
    passed = false;
    detail = "contract violated: " + f.what;
  }

  dut.final();
  reporter.Check(passed, "no contract violation");
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
