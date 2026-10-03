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
// Each reserved phase resets the machine, places one reserved Zcb encoding at
// the reset vector, and requires exactly one illegal decode and no retire -- the
// direction that is usually missing.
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

uint32_t EncAddi(uint32_t rd, uint32_t rs1, int32_t imm12) {
  return kOpImm | (rd << 7) | (rs1 << 15) |
         ((static_cast<uint32_t>(imm12) & 0xFFFu) << 20);
}
uint32_t EncSlli(uint32_t rd, uint32_t rs1, uint32_t shamt) {
  return kOpImm | (rd << 7) | (1u << 12) | (rs1 << 15) | ((shamt & 0x3Fu) << 20);
}
uint32_t EncLui(uint32_t rd, uint32_t imm20) {
  return kLui | (rd << 7) | ((imm20 & 0xFFFFFu) << 12);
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
      // c.nop lands it on a 4-byte boundary so the ECALL filler is fetched as a
      // whole 32-bit instruction and no halfword gap can decode as anything.
      {0x0001u, "c.nop (alignment pad)", -1, 0, 2},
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

uint64_t PackedLane(uint64_t packed, uint32_t lane, uint32_t width) {
  if (width >= 64) return packed;
  return (packed >> (lane * width)) & ((1ull << width) - 1ull);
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
    Check("this case runs the 64-bit two-cluster core",
          g_.xlen == 64 && g_.clusters == 2,
          "XLEN=" + Dec(g_.xlen) + " clusters=" + Dec(g_.clusters));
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
    // The program must end on a 4-byte boundary so the refused ECALL that stops
    // the machine is fetched as one 32-bit instruction.
    addr = (addr + 3ull) & ~3ull;
    for (int i = 0; i < kFillerWords; i++) {
      WriteWord(addr + 4ull * static_cast<uint64_t>(i), kEcall, "ECALL filler");
    }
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

  void Run(size_t expected_retires) {
    while (true) {
      Cycle(false);
      if (dut_->o_commit_o >= expected_retires && dut_->o_rob_occupied_o == 0 &&
          dut_->o_stopped_o != 0) {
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

  // Let the store queue drain after the machine has stopped, then read the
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
    Check("every instruction retires, and nothing else",
          retires_.size() == expected,
          "retired=" + Dec(retires_.size()) + " expected=" + Dec(expected) +
              " -- " + Diagnose());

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
    Check("the ECALL is refused, not executed",
          dut_->o_unsupported_o >= 1 && dut_->o_illegal_o == 0,
          "unsupported=" + Dec(dut_->o_unsupported_o) +
              " illegal=" + Dec(dut_->o_illegal_o));
    Check("no instruction was refused as illegal",
          dut_->o_illegal_o == 0, "illegal=" + Dec(dut_->o_illegal_o));
    Check("the machine stops at the refused ECALL", dut_->o_stopped_o != 0,
          "stopped=" + Dec(dut_->o_stopped_o));
    Check("the ROB is empty and the machine is quiescent",
          dut_->o_rob_occupied_o == 0, "occupied=" + Dec(dut_->o_rob_occupied_o));
    Check("the empty ROB is at a rename boundary",
          dut_->o_rename_boundary_o != 0 && dut_->o_desc_live_o == 0,
          "boundary=" + Dec(dut_->o_rename_boundary_o) + " desc_live=" +
              Dec(dut_->o_desc_live_o));
    Check("no squash, no journal overflow and no squashed allocation",
          dut_->o_squash_nc_o == 0 && dut_->o_squash_under_o == 0 &&
              dut_->o_journal_ovf_o == 0,
          "squash_nc=" + Dec(dut_->o_squash_nc_o) + " under=" + Dec(dut_->o_squash_under_o) +
              " journal=" + Dec(dut_->o_journal_ovf_o));
    Check("every fetch and every retire was inside the memory map",
          imem_.faults() == 0 && mem_->access_fault_count() == 0,
          "imem faults=" + Dec(imem_.faults()) + " model faults=" +
              Dec(mem_->access_fault_count()));
    Check("x0's tag is never marked written",
          GenValid(0) == 0 && WbDone(0) == 0,
          "gen_valid=" + Dec(GenValid(0)) + " wb_done=" + Dec(WbDone(0)));
    Check("the free set is back to its reset population",
          dut_->o_free_count_o == (g_.prf_entries - 32),
          "free=" + Dec(dut_->o_free_count_o) + " expected " +
              Dec(g_.prf_entries - 32));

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
           Dec(reserved_phases_) + " stopped=" + Dec(dut_->o_stopped_o) +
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
    dut_->arb_req_valid0_i = 0;
    dut_->arb_req_valid1_i = 0;
    dut_->arb_req_pc0_i = 0;
    dut_->arb_req_pc1_i = 0;
    dut_->arb_req_idx0_i = 0;
    dut_->arb_req_idx1_i = 0;
    dut_->arb_req_gen0_i = 0;
    dut_->arb_req_gen1_i = 0;
    dut_->arb_req_taken0_i = 0;
    dut_->arb_req_taken1_i = 0;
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
    Check("the retire counter equals the event stream published so far",
          dut_->o_commit_o == static_cast<uint32_t>(retires_.size()),
          "counter=" + Dec(dut_->o_commit_o) + " events=" + Dec(retires_.size()));
    Check("ROB occupancy is within the ROB",
          dut_->o_rob_occupied_o <= g_.rob_entries,
          "occupied=" + Dec(dut_->o_rob_occupied_o));

    const uint32_t mask = static_cast<uint32_t>(dut_->ev_valid_o) & ret_mask_;
    for (uint32_t lane = 0; lane < g_.retire_width && lane < 32; lane++) {
      if ((mask & (1u << lane)) == 0) continue;
      mosaic::RetireEvent event;
      event.hart = 0;
      event.seq = PackedLane(static_cast<uint64_t>(dut_->ev_seq_o), lane, g_.seq_w);
      event.pc = PayloadLane(dut_->ev_pc_o, lane);
      event.insn_len = static_cast<uint8_t>(
          PackedLane(static_cast<uint64_t>(dut_->ev_len_o), lane, 3));
      event.has_rd = PackedLane(static_cast<uint64_t>(dut_->ev_reg_we_o), lane, 1) != 0;
      event.rd = static_cast<uint8_t>(PackedLane(static_cast<uint64_t>(dut_->ev_rd_o),
                                                 lane, 5));
      event.rd_value = PayloadLane(dut_->ev_value_o, lane);
      event.is_trap = PackedLane(static_cast<uint64_t>(dut_->ev_trap_o), lane, 1) != 0;
      event.is_store = PackedLane(static_cast<uint64_t>(dut_->ev_store_o), lane, 1) != 0;
      retires_.Record(event);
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
    cycles_ = 0;
    last_commit_ = 0;
    last_alloc_ = 0;
    last_progress_ = 0;
    // The phase is a fresh program: the reserved encoding at the reset vector,
    // a legal c.nop neighbour in the next slot (so the group carries exactly one
    // illegal lane and the illegal count is unambiguous), and ECALL filler
    // everywhere after it. The filler is rewritten rather than assumed, so a
    // mutant that legalises the reserved encoding executes it and then stops at
    // the ECALL instead of running into the previous phase's program image.
    for (int i = 0; i < kFillerWords; i++) {
      WriteWord(g_.reset_vector + 4ull + 4ull * static_cast<uint64_t>(i), kEcall,
                "ECALL filler");
    }
    const mosaic::AccessStatus enc =
        mem_->Write(g_.reset_vector, 2, phase.word & 0xFFFFu);
    if (enc != mosaic::AccessStatus::kOk) {
      Fail("the reserved encoding could not be written",
           mosaic::AccessStatusName(enc));
    }
    const mosaic::AccessStatus status = mem_->Write(g_.reset_vector + 2, 2, 0x0001u);
    if (status != mosaic::AccessStatus::kOk) {
      Fail("the c.nop neighbour could not be written",
           mosaic::AccessStatusName(status));
    }
    Reset(kResetCycles);
    while (dut_->o_stopped_o == 0 && cycles_ < window_) Cycle(false);

    const std::string op = phase.name;
    Check(op + " stops the machine as an illegal instruction",
          dut_->o_stopped_o != 0,
          "stopped=" + Dec(dut_->o_stopped_o) + " -- " + Diagnose());
    Check(op + " is refused as an illegal decode",
          dut_->o_illegal_o == 1,
          "illegal=" + Dec(dut_->o_illegal_o) + " (expected exactly 1)");
    Check(op + " retires nothing", dut_->o_commit_o == 0,
          "retired=" + Dec(dut_->o_commit_o));
    Check(op + " leaves the ROB empty", dut_->o_rob_occupied_o == 0,
          "occupied=" + Dec(dut_->o_rob_occupied_o));
  }

  std::string Diagnose() const {
    return "ROB head pc=" + U64(dut_->o_dbg_head_pc_o) +
           " head_rd=x" + Dec(dut_->o_dbg_desc_rd0_o) +
           " retired=" + Dec(dut_->o_commit_o) +
           " allocated=" + Dec(dut_->o_dbg_alloc_ctr_o) +
           " inserted=" + Dec(dut_->o_dbg_ins_ctr_o) +
           " occupied=" + Dec(dut_->o_rob_occupied_o) +
           " stopped=" + Dec(dut_->o_stopped_o) +
           " illegal=" + Dec(dut_->o_illegal_o) +
           " unsupported=" + Dec(dut_->o_unsupported_o) +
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
  mosaic_ref::DataMem dmem_;
  mosaic::BusResetGate bus_reset_;
  uint64_t window_;

  uint32_t ret_mask_ = 0;
  uint64_t cycles_ = 0;
  mosaic::EventTap retires_;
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
    driver.Run(c.program.size());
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
