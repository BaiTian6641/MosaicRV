// ============================================================================
// tb_sstc_cofpmf.cpp -- CASE=sstc.supervisor_timer and CASE=sscofpmf.count_overflow
// (work package I-093: the RVA23U64/S64 mandatory set).
//
// This driver owns the two RVA23 S-mode timer/counter cases the I-093 lane did
// not write. Both run on the integrated p1 core, because the property each one
// is for lives at the *retirement boundary* -- the place where an interrupt
// becomes pending on a cycle that is also a retirement boundary:
//
//   Sstc     the supervisor timer compare. `stimecmp` (0x14D) is an S-mode CSR
//            gated by menvcfg.STCE (bit 63) and mcounteren.TM (bit 1); mip/sip
//            STIP is the *level* `time >= stimecmp` while STCE is set, is
//            read-only in mip there, and reverts to its pre-Sstc meaning (the
//            platform timer plus the software latch) when STCE is clear. An
//            S-mode access with either gate closed is an illegal instruction
//            (cause 2, taken in M because medeleg does not delegate it).
//            Source: src/priv/sstc.adoc, src/priv/machine.adoc
//            norm:menvcfg_stce_zero_op / norm:mcounteren_tm_clr,
//            src/priv/supervisor.adoc norm:mip_sip_stip_op.
//
//   Sscofpmf an implemented hpmcounter overflowing while its OF bit is zero
//            raises a local count-overflow request; the request sets mip/sip
//            LCOFIP, which is bit 13 of the interrupt registers. OF is sticky
//            (only software clears it) and belongs to the event selector, so
//            mhpmcounter3..7 arm it through mhpmevent3..7; scountovf (0xDA0) is
//            the 32-bit read-only shadow of the OF bits, gated for S-mode by
//            mcounteren. Source: src/priv/sscofpmf.adoc
//            norm:count_overflow_interrupt / norm:mhpmevent_of_op /
//            norm:scountovf_*.
//
// ------------------------------------------------- why a *core* case, twice
//
// A CSR write that unmasks a pending interrupt is an ordinary retirement and
// can retire in the same cycle as the instruction behind it, letting that
// instruction commit past the boundary the interrupt must be taken before -- so
// mepc/sepc then names the instruction *after* the one the interrupt was taken
// before. That defect was found in this tree by CASE=irq.replay_timeline, and
// `mosaic_core.sv` carries `head_sys_irq_boundary` for it: a lane-1 suppression
// whose second half is the CSR file's `o_irq_imminent_o` ("an interrupt becomes
// pending at this edge"). Both of this driver's sources are members of that
// set -- an accepted stimecmp write whose value makes `time >= stimecmp`, and a
// counter overflow -- and neither is covered by the older `|irq_mip` half
// (`irq_mip` is the pending set *before* the edge, so it cannot see a source
// that becomes pending at the edge, and a counter overflow is not a system
// macro at all). Each case therefore has a boundary scenario that names the
// instruction after the arming event and rejects every younger retirement lane
// in the cycle the interrupt becomes pending.
//
// ------------------------------------------------------------- how it runs
//
// One hand-assembled program per scenario, from the reset vector, through a
// fresh reset and a fresh memory model. Everything is architectural and driven
// from outside the core:
//
//   * `mtime_i` is a *driver* input, and the driver holds it frozen at kMtime
//     for a whole run. `time` (0xC01) is therefore a constant the program reads
//     and the driver knows, which is what makes the `time == stimecmp` boundary
//     exactly testable rather than a race: the equality is a state the case
//     sits in and holds, not one it passes through.
//   * PMP entries are installed before any S-mode code runs (entry 0: NAPOT RX
//     over the code page; entry 1: NAPOT RW over the data page, which contains
//     TOHOST). Without them an S-mode fetch or store is denied and the case
//     would be measuring PMP rather than the timer.
//   * the interrupt is taken by the machine: the handler is architectural code,
//     it logs {cause, epc, tval} to memory, and the driver compares that log and
//     the core's own trap-decision port against the ISA.
//
// The count-overflow scenario's overflow is produced the way the profile
// produces one: hpmcounter3 counts L1D request hits (config/pmu/p1.json), so
// the program touches a cacheable line, arms mhpmcounter3 to
// 0xFFFF_FFFF_FFFF_FFFF, and touches the same line again -- one hit pulse on a
// full counter is an unsigned overflow. `fence.i` between the phases is not
// decoration: it is the only ordering primitive available in M-mode, and
// without it an out-of-order load could take its hit before the counter write
// landed, which would make the overflow -- and so the case -- a timing accident.
//
// ------------------------------------------------- where the facts come from
//
// Nothing here is the DUT's own oracle:
//
//   * the expected pending level is the specification's predicate over
//     externally known values, `STCE && (time >= stimecmp)`, with `time` the
//     driver's own frozen `mtime_i` and `stimecmp` the value the machine's own
//     retirement stream says it wrote. It is checked on *every* cycle of the
//     level scenario, so "the interrupt is a level and stays posted" is a
//     sampled equality rather than an inference from one reading.
//   * the expected causes are the ISA's (0x8000000000000005 and
//     0x800000000000000D) and the expected epc/sepc values are PCs this file
//     assembled.
//   * every other CSR value (mip, mhpmevent, scountovf, sip, sie) is read by the
//     *program* through CSRR and stored to memory; the driver reads those stores
//     back from its memory model, so a CSR read path that disagrees with the
//     core's own observability ports is a mismatch rather than a hidden one.
//   * the boundary of each interrupt is located from the DUT too: the cycle the
//     interrupt became pending is the cycle before its pending bit rose, and
//     that is the cycle in which the lane-1 predicate must have held. Each
//     boundary scenario is run twice -- once with the arming event making the
//     interrupt pending, once with a nonpending value and the same instruction
//     stream. CSR arming writes retire alone in both runs; ROB samples establish
//     a resident younger instruction and the twin must retire it later.
//     Ordinary ALU competition at a posted-store-drain overflow edge remains a
//     genuine multi-lane opportunity in the nonpending twin.
//
// ---------------------------------------------------------------- the mutants
//
// The shipping build defines none of these. Each control is built from a deleted
// build directory with exactly one `-D` and must exit 1 with a named first
// failure; the runners are tools/run_sstc_controls.py and
// tools/run_sscofpmf_controls.py, and the tables with real output are in
// results/reports/I-093-sstc.md and results/reports/I-093-sscofpmf.md.
//
//   MOSAIC_CSR_MUTANT_STCE_NO_GATE          STCE no longer gates the CSR access
//   MOSAIC_CSR_MUTANT_STIMECMP_NEVER_PENDING  the compare never becomes pending
//   MOSAIC_CSR_MUTANT_STIMECMP_STUCK_PENDING  pending, and never un-pends
//   MOSAIC_CSR_MUTANT_STIMECMP_TM_NO_GATE   mcounteren.TM no longer gates it
//   MOSAIC_INTERRUPT_MUTANT_STIP_WRITABLE   software may write mip.STIP under Sstc
//   MOSAIC_CSR_MUTANT_OF_NOT_STICKY         OF follows the overflow pulse
//   MOSAIC_CSR_MUTANT_LCOFI_ON_WRITE        a CSR write raises the request
//   MOSAIC_CSR_MUTANT_LCOFI_WHEN_OF_SET     the request ignores the previous OF
//   MOSAIC_CSR_MUTANT_SCOUNTOVF_NO_GATE     scountovf ignores mcounteren
//   MOSAIC_CSR_MUTANT_SIP_NO_LCOFI          sip/sie hide bit 13 (the defect this
//                                           driver's sip/sie check found)
//   MOSAIC_CORE_MUTANT_IRQ_IMMINENT_IGNORED the boundary predicate drops the
//                                           "becomes pending at this edge" half
//   MOSAIC_CORE_MUTANT_IRQ_CSR_BOUNDARY_IGNORED
//                                           the whole lane-1 boundary predicate
//                                           is gone (both cases now catch it)
//   MOSAIC_CORE_MUTANT_IRQ_PENDING_HALF_IGNORED
//                                           (proposed; inserted by the shared RTL
//                                           owner) only the "becomes pending at
//                                           this edge" half is kept, which
//                                           isolates the Sstc coverage that the
//                                           older pending-set half
//                                           (`sys_head && sys_csr_writes_q &&
//                                           |irq_pending_gate`) provides
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <map>
#include <string>
#include <vector>

#include "Vmosaic_core_tb.h"

#include "bus_reset_gate.h"
#include "mem_ref.h"
#include "memory_model.h"
#include "mosaic_platform.h"
#include "sim_common.h"

namespace {

using mosaic_ref::DataMem;

// ---------------------------------------------------------------------------
// Parameters of the run
// ---------------------------------------------------------------------------
constexpr int kResetCycles = 8;
// A few hundred instructions per scenario; the budget is reached only if the
// machine stops making progress, which the stall guard names instead.
constexpr uint64_t kRunCycles = 400000;
constexpr uint64_t kStallCycles = 100000;

// The address map the program is built for. RAM is 0x80000000..0x80200000 and
// cacheable (config/memory/p1.json). TOHOST is 0x80001000 and is a real RAM
// word, so the exit protocol is an ordinary store that the S-mode PMP entry must
// allow -- which is why the data page (entry 1) is RW and covers it.
constexpr uint64_t kCodeBase = 0x80000000ull;
constexpr uint64_t kCodeBytes = 0x1000ull;   // PMP entry 0: RX
constexpr uint64_t kDataBase = 0x80001000ull;
constexpr uint64_t kDataBytes = 0x1000ull;   // PMP entry 1: RW (holds TOHOST)
constexpr uint64_t kDataAddr = 0x80001200ull;   // line-aligned, cacheable
constexpr uint64_t kResAddr = 0x80001800ull;    // the result words
constexpr uint64_t kLogAddr = 0x80001900ull;    // the trap log

// The platform time this driver applies. Frozen for the whole run: the level
// `time >= stimecmp` is then a function of the program's writes alone, and the
// equality case (`stimecmp == time`) is a state the case sits in.
constexpr uint64_t kMtime = 4096;

// ---------------------------------------------------------------------------
// CSR numbers and field positions (the ISA's, not the profile's)
// ---------------------------------------------------------------------------
constexpr uint32_t CSR_SSTATUS = 0x100, CSR_SIE = 0x104, CSR_STVEC = 0x105,
                   CSR_SEPC = 0x141, CSR_SCAUSE = 0x142, CSR_STVAL = 0x143,
                   CSR_SIP = 0x144,
                   CSR_MSTATUS = 0x300, CSR_MEDELEG = 0x302,
                   CSR_MIDELEG = 0x303, CSR_MIE = 0x304, CSR_MTVEC = 0x305,
                   CSR_MCOUNTEREN = 0x306, CSR_MENVCFG = 0x30A,
                   CSR_MEPC = 0x341, CSR_MCAUSE = 0x342, CSR_MTVAL = 0x343,
                   CSR_MIP = 0x344,
                   CSR_STIMECMP = 0x14D, CSR_SCOUNTOVF = 0xDA0,
                   CSR_MHPMEVENT3 = 0x323, CSR_MHPMCOUNTER3 = 0xB03,
                   CSR_PMPCFG0 = 0x3A0, CSR_PMPADDR0 = 0x3B0,
                   CSR_TIME = 0xC01;

constexpr uint64_t BIT_MSTATUS_SIE = 1ull << 1;
constexpr uint64_t BIT_MSTATUS_MIE = 1ull << 3;
constexpr uint64_t BIT_MSTATUS_MPP_S = 1ull << 11;
constexpr uint64_t BIT_MSTATUS_MPP_M = 3ull << 11;
constexpr uint64_t BIT_STIP = 1ull << 5;    // STIP / STIE, cause 5
constexpr uint64_t BIT_LCOFIP = 1ull << 13; // LCOFIP / LCOFIE, cause 13
constexpr uint64_t BIT_MCOUNTEREN_TM = 1ull << 1;
constexpr uint64_t BIT_MENVCFG_STCE = 1ull << 63;
constexpr uint64_t BIT_OF = 1ull << 63;

constexpr uint64_t kCauseSTI = 0x8000000000000005ull;    // supervisor timer
constexpr uint64_t kCauseLCOFI = 0x800000000000000Dull;  // count overflow
constexpr uint64_t kCauseIllegal = 2ull;                 // illegal instruction

// The handler log: a 64-bit count at +0, then 32-byte records of
// {cause, epc, tval} at +8.
constexpr int kLogMax = 16;

struct Failure {
  std::string what;
};

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw Failure{where + ": " + detail};
}

std::string Dec(uint64_t value) { return std::to_string(value); }
std::string U64(uint64_t value) { return mosaic::Hex(value); }

// ---------------------------------------------------------------------------
// PMP helpers: the encoding is the ISA's (NAPOT is A=3, R/W/X in the low bits)
// ---------------------------------------------------------------------------
uint8_t CfgNapot(bool lock, bool r, bool w, bool x) {
  return static_cast<uint8_t>((lock ? 0x80u : 0u) | (3u << 3) | (x ? 4u : 0u) |
                              (w ? 2u : 0u) | (r ? 1u : 0u));
}

// NAPOT's trailing-ones encoding: n ones encode 2^(n+3) bytes.
uint64_t NapotAddr(uint64_t base, uint64_t size) {
  unsigned n = 0;
  while (n < 60 && (1ull << (n + 3)) < size) n++;
  return (base >> 2) | ((1ull << n) - 1ull);
}

// ---------------------------------------------------------------------------
// A very small assembler, the same linear emitter the sibling core cases use
// ---------------------------------------------------------------------------
class Asm {
 public:
  explicit Asm(uint64_t base) : base_(base) {}

  uint64_t pc() const { return base_ + 4ull * words_.size(); }
  const std::vector<uint32_t>& words() const { return words_; }
  void Emit(uint32_t w) { words_.push_back(w); }

  static uint32_t R(uint32_t f7, uint32_t rs2, uint32_t rs1, uint32_t f3,
                    uint32_t rd, uint32_t op) {
    return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
  }
  static uint32_t I(int32_t imm, uint32_t rs1, uint32_t f3, uint32_t rd,
                    uint32_t op) {
    return ((static_cast<uint32_t>(imm) & 0xFFFu) << 20) | (rs1 << 15) |
           (f3 << 12) | (rd << 7) | op;
  }
  static uint32_t S(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3,
                    uint32_t op) {
    const uint32_t u = static_cast<uint32_t>(imm);
    return (((u >> 5) & 0x7Fu) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) |
           ((u & 0x1Fu) << 7) | op;
  }
  static uint32_t U(uint32_t imm20, uint32_t rd, uint32_t op) {
    return (imm20 << 12) | (rd << 7) | op;
  }

  void Addi(uint32_t rd, uint32_t rs1, int32_t imm) { Emit(I(imm, rs1, 0, rd, 0x13)); }
  void Add(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0, rs2, rs1, 0, rd, 0x33)); }
  void Xori(uint32_t rd, uint32_t rs1, int32_t imm) { Emit(I(imm, rs1, 4, rd, 0x13)); }
  void Slli(uint32_t rd, uint32_t rs1, uint32_t sh) {
    Emit(I(static_cast<int32_t>(sh), rs1, 1, rd, 0x13));
  }
  void Srli(uint32_t rd, uint32_t rs1, uint32_t sh) {
    Emit(I(static_cast<int32_t>(sh), rs1, 5, rd, 0x13));
  }
  void Lui(uint32_t rd, uint32_t imm20) { Emit(U(imm20, rd, 0x37)); }
  void Ld(uint32_t rd, uint32_t rs1, int32_t imm) { Emit(I(imm, rs1, 3, rd, 0x03)); }
  void Sd(uint32_t rs2, uint32_t rs1, int32_t imm) { Emit(S(imm, rs2, rs1, 3, 0x23)); }
  void Csrrw(uint32_t rd, uint32_t csr, uint32_t rs1) {
    Emit(I(static_cast<int32_t>(csr), rs1, 1, rd, 0x73));
  }
  void Csrrs(uint32_t rd, uint32_t csr, uint32_t rs1) {
    Emit(I(static_cast<int32_t>(csr), rs1, 2, rd, 0x73));
  }
  void Csrrc(uint32_t rd, uint32_t csr, uint32_t rs1) {
    Emit(I(static_cast<int32_t>(csr), rs1, 3, rd, 0x73));
  }
  // The write-only forms a program uses to arm and disarm state. Note that
  // csrrs/csrrc write only when rs1 != x0, which is what makes `csrr` a read.
  void Csrw(uint32_t csr, uint32_t rs1) { Csrrw(0, csr, rs1); }
  void Csrs(uint32_t csr, uint32_t rs1) { Csrrs(0, csr, rs1); }
  void Csrc(uint32_t csr, uint32_t rs1) { Csrrc(0, csr, rs1); }
  void Csrr(uint32_t rd, uint32_t csr) { Csrrs(rd, csr, 0); }
  // A 64-bit divide. The MUL/DIV unit is iterative: one operation in flight,
  // ~65 cycles, so this is the long-latency instruction the boundary scenarios
  // use to hold retirement while the instructions behind it dispatch.
  void Div(uint32_t rd, uint32_t rs1, uint32_t rs2) {
    Emit(R(0x01, rs2, rs1, 4, rd, 0x33));
  }
  void FenceI() { Emit(0x0000100fu); }
  void Mret() { Emit(0x30200073u); }
  void Sret() { Emit(0x10200073u); }
  void JalSelf() { Emit(0x0000006fu); }

  // `li rd, value` for anything up to 32 bits, with the zero-extension this
  // profile's addresses need. Wider constants are built arithmetically by
  // LiBit / LiAllOnes, which is how a 1<<63 constant is expressible without
  // inventing a second pseudo-instruction form.
  void LiAbs(uint32_t rd, uint64_t value) {
    if (value <= 0x7FFull) {
      Addi(rd, 0, static_cast<int32_t>(value));
      return;
    }
    if (value > 0xFFFFFFFFull) {
      Fail("assembler",
           "li of a value wider than 32 bits is not implemented: " + U64(value));
    }
    const uint32_t lo = static_cast<uint32_t>(value) & 0xFFFu;
    const uint32_t hi = (static_cast<uint32_t>(value) + 0x800u) >> 12;
    Lui(rd, hi);
    Addi(rd, rd, static_cast<int32_t>(lo) - ((lo & 0x800u) ? 0x1000 : 0));
    Slli(rd, rd, 32);
    Srli(rd, rd, 32);
  }

  // 1 << bit for bit >= 32: `addi rd, x0, 1 ; slli rd, rd, bit`.
  void LiBit(uint32_t rd, uint32_t bit) {
    Addi(rd, 0, 1);
    Slli(rd, rd, bit);
  }
  // All ones: `addi rd, x0, -1` sign-extends to 0xFFFF_FFFF_FFFF_FFFF.
  void LiAllOnes(uint32_t rd) { Addi(rd, 0, -1); }
  // 0x7FFF_FFFF_FFFF_FFFF: all ones, shifted right by one. The largest value a
  // scenario writes into stimecmp to disarm it.
  void LiDisarm(uint32_t rd) {
    LiAllOnes(rd);
    Srli(rd, rd, 1);
  }

  void Mark(const std::string& label) { labels_[label] = pc(); }
  uint64_t Label(const std::string& name) const {
    auto it = labels_.find(name);
    return (it == labels_.end()) ? 0 : it->second;
  }
  // PC-relative address materialisation (auipc + addi), resolved after emission.
  void LaAddr(uint32_t rd, const std::string& label) {
    fixups_.push_back(LaFixup{words_.size(), rd, label});
    words_.push_back(0);
    words_.push_back(0);
  }

  void Resolve() {
    for (const LaFixup& fix : fixups_) {
      auto it = labels_.find(fix.label);
      if (it == labels_.end()) continue;
      const int64_t here = static_cast<int64_t>(base_ + 4ull * fix.at);
      const int64_t delta = static_cast<int64_t>(it->second) - here;
      const uint32_t lo = static_cast<uint32_t>(delta) & 0xFFFu;
      const uint32_t hi = static_cast<uint32_t>((delta + 0x800) >> 12) & 0xFFFFFu;
      words_[fix.at] = U(hi, fix.rd, 0x17);   // auipc rd, hi20
      words_[fix.at + 1] = I(static_cast<int32_t>(lo) - ((lo & 0x800u) ? 0x1000 : 0),
                             fix.rd, 0, fix.rd, 0x13);
    }
  }

 private:
  struct LaFixup {
    size_t at;
    uint32_t rd;
    std::string label;
  };
  uint64_t base_;
  std::vector<uint32_t> words_;
  std::vector<LaFixup> fixups_;
  std::map<std::string, uint64_t> labels_;
};

// ============================================================================
// The instruction image and the instruction port
// ============================================================================
class ProgImage {
 public:
  void Put(uint64_t addr, uint32_t word) { words_[addr & ~UINT64_C(3)] = word; }
  uint32_t Word(uint64_t addr) const {
    auto it = words_.find(addr & ~UINT64_C(3));
    // Off-image fetches answer the park loop, so a front end that runs past the
    // program can neither fault nor execute a word that was never written.
    return (it == words_.end()) ? 0x0000006fu : it->second;
  }
  uint8_t Byte(uint64_t addr) const {
    const uint32_t word = Word(addr);
    return static_cast<uint8_t>((word >> (8 * (addr & 3))) & 0xffu);
  }

 private:
  std::map<uint64_t, uint32_t> words_;
};

class Imem {
 public:
  struct Request {
    uint64_t addr = 0;
    uint32_t id = 0;
    uint32_t epoch = 0;
  };

  explicit Imem(const ProgImage* img) : img_(img) {}

  void Reset() {
    inflight_.clear();
    ready_.clear();
  }
  bool HasResponse() const { return !ready_.empty(); }
  const Request& Response() const { return ready_.front(); }

  // The response is one doubleword beat of the requested block, assembled from
  // the image little-endian. It is NOT "the word at the address": with the L1I
  // engaged the port is the line-fill beat port (mosaic_cache_line_bridge drives
  // `size = SZ_DBL`, 8-byte aligned, one beat per doubleword), so a response
  // that carried only four bytes would hand the cache four bytes of image and
  // four bytes of nothing.
  uint64_t ResponseData() const {
    const uint64_t base = ready_.front().addr & ~UINT64_C(7);
    uint64_t value = 0;
    for (unsigned i = 0; i < 8; i++) {
      value |= static_cast<uint64_t>(img_->Byte(base + i)) << (8 * i);
    }
    return value;
  }

  void Accept(uint64_t addr, uint32_t id, uint32_t epoch) {
    Request r;
    r.addr = addr;
    r.id = id;
    r.epoch = epoch;
    inflight_.push_back(Entry{r, 1});
  }
  void PopResponse() { ready_.pop_front(); }
  void Advance() {
    for (size_t i = 0; i < inflight_.size();) {
      if (--inflight_[i].left <= 0) {
        ready_.push_back(inflight_[i].req);
        inflight_.erase(inflight_.begin() + static_cast<long>(i));
      } else {
        ++i;
      }
    }
  }

 private:
  struct Entry {
    Request req;
    int left = 0;
  };
  const ProgImage* img_;
  std::deque<Entry> inflight_;
  std::deque<Request> ready_;
};

// ============================================================================
// Geometry the checks read from the DUT rather than assume
// ============================================================================
struct Geometry {
  uint32_t retire_width = 0;
  uint32_t pmp_entries = 0;
  uint32_t cache_line_bytes = 0;
  uint32_t has_s = 0;
  uint64_t reset_vector = 0;
};

Geometry ReadGeometry(Vmosaic_core_tb* dut) {
  Geometry g;
  g.retire_width = dut->o_geom_retire_width_o;
  g.pmp_entries = dut->o_geom_pmp_entries_o;
  g.cache_line_bytes = dut->o_geom_cache_line_bytes_o;
  g.has_s = dut->o_geom_has_s_o;
  g.reset_vector = dut->o_geom_reset_vector_o;
  return g;
}

template <typename Wide>
uint64_t PayloadLane(const Wide& wide, uint32_t lane) {
  return static_cast<uint64_t>(wide[lane * 2]) |
         (static_cast<uint64_t>(wide[lane * 2 + 1]) << 32);
}

// ============================================================================
// The observed records
// ============================================================================
struct RetireRec {
  uint64_t pc = 0, cycle = 0, commit = 0;
  uint64_t csr_we = 0, csr_addr = 0, csr_value = 0;
  // The destination-register write the event published, which is how a CSR
  // *read* (`csrr rd, csr`) is observed without making the program store it.
  uint64_t reg_we = 0, rd = 0, value = 0;
  // The store the event published, so a case can say exactly what the program
  // wrote where without going through the cache.
  uint64_t store = 0, store_addr = 0, store_data = 0;
};

struct TrapRec {
  uint64_t cause = 0, epc = 0, tval = 0, target = 0;
  bool is_irq = false;
  uint64_t cycle = 0;
  uint64_t boundary = 0;       // the commit count when the trap was decided
  uint64_t head_pc = 0;
  bool retired_in_cycle = false;
  bool has_pre_retire = false;
  uint64_t pre_retire_pc = 0;
  uint64_t priv = 0, mip = 0, mie = 0, mstatus = 0, irq_valid = 0;
};

// One cycle's architectural state, sampled before that cycle's rising edge.
// `mip` is what makes "the level, every cycle" and "the request rose at this
// edge" observable without trusting a single reading.
struct SampleRec {
  uint64_t cycle = 0;
  uint64_t mip = 0, mie = 0, mstatus = 0;
  uint64_t priv = 0;
  uint64_t irq_valid = 0;
  uint64_t trap_valid = 0;
  uint64_t trap_s_ctr = 0;
  uint64_t rob_occupied = 0;
};

struct RunRec {
  std::vector<RetireRec> retires;   // in observation order (cycle, then lane)
  std::vector<TrapRec> traps;
  std::vector<SampleRec> samples;   // one per cycle after reset
  std::vector<uint64_t> res;        // the result words the program stored
  std::vector<uint64_t> log;        // {cause, epc, tval} per trap the handler logged
  uint64_t log_count = 0;
  bool finished = false;
  bool passed = false;
  uint64_t cycles = 0;
  uint64_t mtime = kMtime;
};

// ============================================================================
// The harness
// ============================================================================
class Harness {
 public:
  Harness(Vmosaic_core_tb* dut, mosaic::Reporter* reporter, uint64_t max_cycles,
          const ProgImage* img, mosaic::MemoryModel* mem)
      : dut_(dut), reporter_(reporter), max_cycles_(max_cycles), imem_(img),
        dmem_(mem, 1) {}

  void Configure(const Geometry& g) { g_ = g; }
  void Phase(const std::string& name) { phase_ = name; }
  uint64_t cycles() const { return cycles_; }
  const std::vector<RetireRec>& retires() const { return retires_; }
  const std::vector<TrapRec>& traps() const { return traps_; }
  const std::vector<SampleRec>& samples() const { return samples_; }
  const std::vector<DataMem::Txn>& txns() const { return dmem_.txns(); }

  void SetMtime(uint64_t value) { mtime_ = value; }

  void Check(const std::string& what, bool ok, const std::string& detail) {
    reporter_->Check(ok, phase_ + ": " + what + (ok ? "" : " -- " + detail));
    if (!ok) Fail(phase_ + " at cycle " + Dec(cycles_), what + ": " + detail);
  }

  std::string State() const {
    return "head_pc=" + U64(dut_->o_dbg_head_pc_o) +
           " occupied=" + Dec(dut_->o_rob_occupied_o) +
           " retired=" + Dec(dut_->o_commit_o) + " traps=" + Dec(traps_.size()) +
           " mip=" + U64(dut_->o_csr_mip_o) + " mie=" + U64(dut_->o_csr_mie_o) +
           " mstatus=" + U64(dut_->o_csr_mstatus_o) + " priv=" + Dec(dut_->o_priv_o);
  }

  void Reset(int cycles) {
    for (int i = 0; i < cycles; i++) Cycle(true);
  }

  void Cycle(bool rst) {
    if (cycles_ >= max_cycles_) {
      Fail(phase_ + " at cycle " + Dec(cycles_),
           "max-cycles (" + Dec(max_cycles_) + ") exhausted: " + State());
    }
    dut_->rst = rst ? 1 : 0;
    dut_->fab_dyn_i = 0;
    // The L1D must be engaged: hpmcounter3 counts L1D request hits, and there is
    // no other implemented event this case can drive to a known overflow.
    dut_->cache_en_i = 1;
    dut_->loc_llb_en_i = 0;
    dut_->loc_pf_en_i = 0;
    dut_->loc_pf_conf_thresh_i = 0;
    dut_->loc_snoop_all_i = 0;
    dut_->vec_coalesce_dis_i = 1;
    dut_->lane_quota_req_i = 0;
    dut_->lane_quota_val_i = 0;

    dut_->imem_req_ready_i = 1;
    if (imem_.HasResponse()) {
      const Imem::Request& r = imem_.Response();
      dut_->imem_rsp_valid_i = 1;
      dut_->imem_rsp_rdata_i = imem_.ResponseData();
      dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i = r.id;
      dut_->imem_rsp_epoch_i = r.epoch;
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
    if (dmem_.HasResponse()) {
      const DataMem::Rsp& r = dmem_.CurrentResponse();
      dut_->dmem_rsp_valid_i = 1;
      dut_->dmem_rsp_rdata_i = r.rdata;
      dut_->dmem_rsp_fault_i = r.fault ? 1 : 0;
    } else {
      dut_->dmem_rsp_valid_i = 0;
      dut_->dmem_rsp_rdata_i = 0;
      dut_->dmem_rsp_fault_i = 0;
    }

    // The platform interrupts: none. Every interrupt this case takes is created
    // inside the machine by the feature under test, not by a CLINT line -- the
    // external line has no source in this platform, and asserting the platform
    // timer would test the pre-Sstc path instead of stimecmp.
    dut_->irq_soft_i = 0;
    dut_->irq_timer_i = 0;
    dut_->irq_ext_i = 0;
    dut_->mtime_i = mtime_;

    dut_->arb_req_valid0_i = 0;
    dut_->arb_req_valid1_i = 0;
    dut_->arb_head_valid_i = 0;
    dut_->arb_head_retire_i = 0;
    dut_->ext_write_valid_i = 0;
    dut_->ext_write_addr_i = 0;
    dut_->ext_write_bytes_i = 0;
    dut_->cb_cpu_req_valid_i = 0;
    dut_->cb_cpu_req_we_i = 0;
    dut_->cb_cpu_req_addr_i = 0;
    dut_->cb_cpu_req_size_i = 0;
    dut_->cb_cpu_req_wstrb_i = 0;
    dut_->cb_cpu_req_wdata_i = 0;
    dut_->cb_cpu_req_amo_i = 0;
    dut_->cb_flush_i = 0;
    dut_->cb_mem_req_ready_i = 0;
    dut_->cb_mem_rsp_valid_i = 0;
    dut_->cb_mem_rsp_rdata_i = 0;
    dut_->cb_mem_rsp_fault_i = 0;
    dut_->cb_dbg_index_i = 0;

    dut_->eval();
    if (!rst) Observe();

    if (bus_reset_.MayAccept(rst, (dut_->imem_req_valid_o != 0) &&
                                      (dut_->imem_req_ready_i != 0))) {
      imem_.Accept(dut_->imem_req_addr_o, dut_->imem_req_id_o,
                   dut_->imem_req_epoch_o);
    }
    if (bus_reset_.MayDeliver(rst) && (dut_->imem_rsp_valid_i != 0) &&
        (dut_->imem_rsp_ready_o != 0)) {
      imem_.PopResponse();
    }
    imem_.Advance();

    if (bus_reset_.MayAccept(rst, (dut_->dmem_req_valid_o != 0) &&
                                      (dut_->dmem_req_ready_i != 0))) {
      DataMem::Request r;
      r.we = dut_->dmem_req_we_o != 0;
      r.addr = dut_->dmem_req_addr_o;
      r.size = dut_->dmem_req_size_o;
      r.wstrb = dut_->dmem_req_wstrb_o;
      r.wdata = dut_->dmem_req_wdata_o;
      dmem_.Accept(r, cycles_);
    }
    if (bus_reset_.MayDeliver(rst) && (dut_->dmem_rsp_valid_i != 0) &&
        (dut_->dmem_rsp_ready_o != 0)) {
      dmem_.PopResponse();
    }
    dmem_.Advance();

    dut_->clk = 0;
    dut_->eval();
    dut_->clk = 1;
    dut_->eval();
    dut_->clk = 0;
    dut_->eval();
    ++cycles_;
  }

 private:
  void Observe() {
    SampleRec s;
    s.cycle = cycles_;
    s.mip = dut_->o_csr_mip_o;
    s.mie = dut_->o_csr_mie_o;
    s.mstatus = dut_->o_csr_mstatus_o;
    s.priv = dut_->o_priv_o;
    s.irq_valid = dut_->o_irq_valid_o;
    s.trap_valid = dut_->o_trap_valid_o;
    s.trap_s_ctr = dut_->o_csr_trap_s_ctr_o;
    s.rob_occupied = dut_->o_rob_occupied_o;
    samples_.push_back(s);

    // The retirement stream. Lane order is program order.
    const uint32_t mask =
        (g_.retire_width >= 32) ? 0xFFFFFFFFu : ((1u << g_.retire_width) - 1u);
    const uint32_t got = static_cast<uint32_t>(dut_->ev_valid_o) & mask;
    Check("an interrupt boundary holds every retirement lane",
          !(dut_->o_trap_valid_o && dut_->o_trap_is_irq_o) || got == 0,
          "ev_valid=" + Dec(got));
    for (uint32_t lane = 0; lane < g_.retire_width && lane < 32; lane++) {
      if ((got & (1u << lane)) == 0) continue;
      if (mosaic::PackedField(dut_->ev_trap_o, lane, 1) != 0) continue;   // a trap event
      RetireRec r;
      r.pc = PayloadLane(dut_->ev_pc_o, lane);
      r.cycle = cycles_;
      r.commit = dut_->o_commit_o;
      r.csr_we = mosaic::PackedField(dut_->ev_csr_we_o, lane, 1);
      r.csr_addr = mosaic::PackedField(dut_->ev_csr_addr_o, lane, 12);
      r.csr_value = PayloadLane(dut_->ev_csr_value_o, lane);
      r.reg_we = mosaic::PackedField(dut_->ev_reg_we_o, lane, 1);
      r.rd = mosaic::PackedField(dut_->ev_rd_o, lane, 5);
      r.value = PayloadLane(dut_->ev_value_o, lane);
      r.store = mosaic::PackedField(dut_->ev_store_o, lane, 1);
      r.store_addr = PayloadLane(dut_->ev_store_addr_o, lane);
      r.store_data = PayloadLane(dut_->ev_store_data_o, lane);
      retires_.push_back(r);
      if (std::getenv("SSTC_DEBUG") != nullptr) {
        std::printf("      retire cyc=%llu pc=%s csr_we=%llu csr=%s val=%s\n",
                    static_cast<unsigned long long>(r.cycle), U64(r.pc).c_str(),
                    static_cast<unsigned long long>(r.csr_we),
                    U64(r.csr_addr).c_str(), U64(r.csr_value).c_str());
      }
    }

    // The trap decision. A trap pulse is one cycle wide.
    if (dut_->o_trap_valid_o != 0) {
      TrapRec t;
      t.cause = dut_->o_trap_cause_o;
      t.epc = dut_->o_trap_epc_o;
      t.tval = dut_->o_trap_tval_o;
      t.target = dut_->o_trap_target_o;
      t.is_irq = dut_->o_trap_is_irq_o != 0;
      t.cycle = cycles_;
      t.boundary = dut_->o_commit_o;
      t.head_pc = dut_->o_dbg_head_pc_o;
      t.retired_in_cycle = !retires_.empty() && retires_.back().cycle == cycles_;
      t.has_pre_retire = !retires_.empty();
      if (t.has_pre_retire) t.pre_retire_pc = retires_.back().pc;
      t.priv = dut_->o_priv_o;
      t.mip = dut_->o_csr_mip_o;
      t.mie = dut_->o_csr_mie_o;
      t.mstatus = dut_->o_csr_mstatus_o;
      t.irq_valid = dut_->o_irq_valid_o;
      traps_.push_back(t);
    }

    if (std::getenv("SSTC_DEBUG") != nullptr) {
      std::printf("    [cyc %llu] commit=%llu head=%s priv=%llu mip=%s mie=%s "
                  "irq=%d trap=%d\n",
                  static_cast<unsigned long long>(cycles_),
                  static_cast<unsigned long long>(dut_->o_commit_o),
                  U64(dut_->o_dbg_head_pc_o).c_str(),
                  static_cast<unsigned long long>(dut_->o_priv_o),
                  U64(dut_->o_csr_mip_o).c_str(), U64(dut_->o_csr_mie_o).c_str(),
                  dut_->o_irq_valid_o, dut_->o_trap_valid_o);
    }

    const bool progressed = (dut_->o_commit_o != last_commit_) ||
                            (dut_->o_trap_valid_o != 0) ||
                            (dut_->o_dbg_alloc_ctr_o != last_alloc_);
    last_commit_ = dut_->o_commit_o;
    last_alloc_ = dut_->o_dbg_alloc_ctr_o;
    if (progressed) {
      last_progress_ = cycles_;
    } else if (cycles_ - last_progress_ > kStallCycles) {
      Fail(phase_ + " at cycle " + Dec(cycles_), "stalled: " + State());
    }
  }

  Vmosaic_core_tb* dut_;
  mosaic::Reporter* reporter_;
  uint64_t max_cycles_;
  Imem imem_;
  DataMem dmem_;
  mosaic::BusResetGate bus_reset_;
  Geometry g_;
  std::string phase_;
  std::vector<RetireRec> retires_;
  std::vector<TrapRec> traps_;
  std::vector<SampleRec> samples_;
  uint64_t cycles_ = 0;
  uint64_t mtime_ = kMtime;
  uint64_t last_commit_ = 0;
  uint64_t last_alloc_ = 0;
  uint64_t last_progress_ = 0;
};

// ============================================================================
// Program emission: the pieces every scenario shares
// ============================================================================
const uint64_t kPmpCfg =
    static_cast<uint64_t>(CfgNapot(false, true, false, true)) |
    (static_cast<uint64_t>(CfgNapot(false, true, true, false)) << 8);

struct Program {
  Asm a{kCodeBase};
  uint64_t m_handler = 0, s_handler = 0;
};

void EmitPmp(Asm& a) {
  a.LiAbs(5, NapotAddr(kCodeBase, kCodeBytes));
  a.Csrw(CSR_PMPADDR0, 5);
  a.LiAbs(5, NapotAddr(kDataBase, kDataBytes));
  a.Csrw(CSR_PMPADDR0 + 1, 5);
  a.LiAbs(5, kPmpCfg);
  a.Csrw(CSR_PMPCFG0, 5);
}

// The M-mode handler. It logs {mcause, mepc, mtval}, applies the ISA's resume
// rule -- after the faulting instruction for an exception, *at* the interrupted
// instruction for an interrupt -- and disarms every source this driver can arm,
// so a trap cannot repeat on the instruction it resumes at.
void EmitMHandler(Asm& a) {
  a.Mark("m_handler");
  a.Csrr(5, CSR_MCAUSE);
  a.Csrr(6, CSR_MEPC);
  a.Csrr(7, CSR_MTVAL);
  a.LiAbs(28, kLogAddr);
  a.Ld(29, 28, 0);
  a.Slli(30, 29, 5);
  a.Add(30, 30, 28);
  a.Sd(5, 30, 8);
  a.Sd(6, 30, 16);
  a.Sd(7, 30, 24);
  a.Addi(29, 29, 1);
  a.Sd(29, 28, 0);
  // resume PC: +4 for an exception (mcause[63] == 0), unchanged for an interrupt
  a.Srli(31, 5, 63);
  a.Xori(31, 31, 1);
  a.Slli(31, 31, 2);
  a.Add(6, 6, 31);
  a.Csrw(CSR_MEPC, 6);
  a.LiDisarm(29);
  a.Csrw(CSR_STIMECMP, 29);
  a.Csrw(CSR_MIE, 0);
  a.LiAbs(29, 8);
  a.Csrc(CSR_MSTATUS, 29);   // MIE <- 0; MPP and MPIE stay as the trap set them
  a.Mret();
}

// The S-mode handler, for the scenario that delegates STI.
void EmitSHandler(Asm& a) {
  a.Mark("s_handler");
  a.Csrr(5, CSR_SCAUSE);
  a.Csrr(6, CSR_SEPC);
  a.Csrr(7, CSR_STVAL);
  a.LiAbs(28, kLogAddr);
  a.Ld(29, 28, 0);
  a.Slli(30, 29, 5);
  a.Add(30, 30, 28);
  a.Sd(5, 30, 8);
  a.Sd(6, 30, 16);
  a.Sd(7, 30, 24);
  a.Addi(29, 29, 1);
  a.Sd(29, 28, 0);
  a.Srli(31, 5, 63);
  a.Xori(31, 31, 1);
  a.Slli(31, 31, 2);
  a.Add(6, 6, 31);
  a.Csrw(CSR_SEPC, 6);
  a.LiDisarm(29);      // legal here: this run sets STCE and mcounteren.TM
  a.Csrw(CSR_STIMECMP, 29);
  a.Csrw(CSR_SIE, 0);
  a.LiAbs(29, 2);
  a.Csrc(CSR_SSTATUS, 29);   // SIE <- 0
  a.Sret();
}

// The exit protocol: store the pass code to TOHOST from whatever mode the
// program is in, then park. From S mode the store is allowed by PMP entry 1.
//
// The `fence.i` is load-bearing, and not because of the instruction cache: with
// `cache_en_i` high the L1D is write-back, so the exit store and every result
// word the program wrote are still *in the cache* when the store retires. The
// core's FENCE.I sequence writes the data cache back to memory first (`dcache_flush`,
// mosaic_core.sv) and only then invalidates the instruction cache, so this is
// what makes the run's evidence -- and the TOHOST word the harness terminates on
// -- reach the memory model at all.
void EmitExit(Asm& a) {
  a.Mark("exit");
  a.LiAbs(5, 1);
  a.LiAbs(6, MOSAIC_TOHOST);
  a.Sd(5, 6, 0);
  a.FenceI();
  a.Mark("park");
  a.JalSelf();
}

void FinishProgram(Program* p) {
  EmitMHandler(p->a);
  EmitSHandler(p->a);
  p->a.Resolve();
  p->m_handler = p->a.Label("m_handler");
  p->s_handler = p->a.Label("s_handler");
}

// ============================================================================
// CASE=sstc.supervisor_timer
// ============================================================================
//
// Scenario "level": the pending semantics, with every interrupt disabled, so the
// level is observed rather than acted on. Every cycle's mip.STIP is compared
// against the specification's predicate `menvcfg.STCE && (time >= stimecmp)`,
// with `time` the driver's frozen mtime and `stimecmp` the value the machine's
// own retirement stream recorded. The writes are, in order:
//
//   1. stimecmp = time          -> equality: pending
//   2. stimecmp = time + 1      -> not pending (stimecmp > time clears it)
//   3. stimecmp = all ones      -> not pending (the maximum value)
//   4. stimecmp = time - 1      -> pending again
//   5. stimecmp = time + 1      -> not pending, then a software write to
//                                  mip.STIP that must be ignored (STCE is set)
//   6. menvcfg.STCE = 0         -> STIP reverts to the pre-Sstc source, so the
//                                  same software write now lands, and clearing
//                                  it clears STIP
Program BuildLevel() {
  Program p;
  Asm& a = p.a;
  EmitPmp(a);
  a.LaAddr(5, "m_handler");
  a.Csrw(CSR_MTVEC, 5);
  a.Csrw(CSR_MSTATUS, 0);   // MIE=0, MPP=M
  a.Csrw(CSR_MIE, 0);
  a.Csrw(CSR_MEDELEG, 0);
  a.Csrw(CSR_MIDELEG, 0);
  a.LiBit(5, 63);
  a.Csrw(CSR_MENVCFG, 5);   // menvcfg.STCE = 1
  a.LiAbs(5, BIT_MCOUNTEREN_TM);
  a.Csrw(CSR_MCOUNTEREN, 5);
  // The time the program sees is the driver's frozen mtime.
  a.Csrr(6, CSR_TIME);
  a.LiAbs(28, kResAddr);
  a.Sd(6, 28, 0);

  a.Csrw(CSR_STIMECMP, 6);            // 1: equality
  a.Mark("p1");
  a.Addi(0, 0, 0);
  a.Addi(7, 6, 1);
  a.Csrw(CSR_STIMECMP, 7);            // 2: clears
  a.Mark("p2");
  a.Addi(0, 0, 0);
  a.LiAllOnes(7);
  a.Srli(7, 7, 0);                    // keep the value in one register
  a.Csrw(CSR_STIMECMP, 7);            // 3: the maximum value
  a.Mark("p3");
  a.Addi(0, 0, 0);
  a.Addi(7, 6, -1);
  a.Csrw(CSR_STIMECMP, 7);            // 4: pending again
  a.Mark("p4");
  a.Addi(0, 0, 0);
  a.Addi(7, 6, 1);
  a.Csrw(CSR_STIMECMP, 7);            // 5: clears
  a.Mark("p5");
  a.Addi(0, 0, 0);
  a.LiAbs(5, BIT_STIP);               // bit 5 of mip is in the profile's write mask
  a.Csrs(CSR_MIP, 5);                 // must be ignored while STCE=1
  a.Mark("p6");
  a.Addi(0, 0, 0);
  a.Csrr(5, CSR_MIP);
  a.Sd(5, 28, 8);
  a.Csrw(CSR_MENVCFG, 0);             // 6: STCE = 0
  a.Mark("p7");
  a.Addi(0, 0, 0);
  // The write above was ignored *and left nothing behind*: with the extension
  // disabled the same bit is now the pre-Sstc software latch, so a stale latch
  // from the ignored write would surface here.
  a.Csrr(5, CSR_MIP);
  a.Sd(5, 28, 32);
  a.LiAbs(5, BIT_STIP);
  a.Csrs(CSR_MIP, 5);                 // now the pre-Sstc software latch is used
  a.Mark("p8");
  a.Addi(0, 0, 0);
  a.Csrr(5, CSR_MIP);
  a.Sd(5, 28, 16);
  a.LiAbs(5, BIT_STIP);
  a.Csrc(CSR_MIP, 5);
  a.Mark("p9");
  a.Addi(0, 0, 0);
  a.Csrr(5, CSR_MIP);
  a.Sd(5, 28, 24);
  EmitExit(a);
  FinishProgram(&p);
  return p;
}

// Scenario "take-m": the arming stimecmp write is the last instruction before
// the boundary, and the interrupt must be taken at it. The instruction after
// the write is the one the trap must name; any younger retirement in the write's
// cycle would make the trap name a later instruction instead.
//
// `pending` selects the armed value: `time` (the interrupt becomes pending, so
// the boundary is exercised) or `time + 1` (it does not, so the *same*
// instruction stream is a nonpending twin. Both use precise single-head CSR
// retirement; the programs differ only in one `addi` immediate.
//
// The divide ahead of the arm gives the front end time to allocate its younger
// instruction. Sampled ROB occupancy checks that residency at the boundary.
Program BuildTakeM(bool pending) {
  Program p;
  Asm& a = p.a;
  EmitPmp(a);
  a.LaAddr(5, "m_handler");
  a.Csrw(CSR_MTVEC, 5);
  a.Csrw(CSR_MSTATUS, 0);
  a.Csrw(CSR_MIE, 0);
  a.Csrw(CSR_MEDELEG, 0);
  a.Csrw(CSR_MIDELEG, 0);
  // Disarm before STCE is set, so the level is false from the moment it exists
  // and the only rise the checks can see is the one this scenario is about.
  a.LiDisarm(7);
  a.Csrw(CSR_STIMECMP, 7);
  a.LiAbs(5, BIT_MCOUNTEREN_TM);
  a.Csrw(CSR_MCOUNTEREN, 5);
  a.LiBit(5, 63);
  a.Csrw(CSR_MENVCFG, 5);            // STCE = 1
  a.Csrr(6, CSR_TIME);
  a.LiAbs(28, kResAddr);
  a.Sd(6, 28, 0);                    // the time the program saw
  a.LiAbs(5, BIT_STIP);              // mie.STIE
  a.Csrw(CSR_MIE, 5);
  a.LiAbs(5, BIT_MSTATUS_MIE | BIT_MSTATUS_MPP_M);
  a.Csrw(CSR_MSTATUS, 5);            // MIE=1, MPP=M
  for (int i = 0; i < 8; i++) a.Addi(0, 0, 0);
  a.Div(10, 6, 6);                   // fills the ROB: ~65 cycles to retire
  a.Addi(7, 6, pending ? 0 : 1);     // == time: pending / == time+1: not pending
  a.Mark("arm");
  a.Csrw(CSR_STIMECMP, 7);           // pending at this write's edge (or not)
  a.Mark("after_arm");
  a.Addi(0, 0, 0);
  for (int i = 0; i < 12; i++) a.Addi(0, 0, 0);
  EmitExit(a);
  FinishProgram(&p);
  return p;
}

// Scenario "take-s": the same boundary, one level down. STI is delegated by
// mideleg[5] and the hart runs in S, so the trap must be taken in S with
// scause = 0x8000000000000005, stval = 0, and sepc naming the instruction after
// the arming write. `pending` and the ROB-filling divide are exactly as in
// BuildTakeM, so the same twin argument applies one privilege level down.
Program BuildTakeS(bool pending) {
  Program p;
  Asm& a = p.a;
  EmitPmp(a);
  a.LaAddr(5, "m_handler");
  a.Csrw(CSR_MTVEC, 5);
  a.LaAddr(5, "s_handler");
  a.Csrw(CSR_STVEC, 5);
  a.Csrw(CSR_MSTATUS, 0);
  a.Csrw(CSR_MIE, 0);
  a.Csrw(CSR_MEDELEG, 0);
  a.LiAbs(5, BIT_STIP);              // mideleg.STI
  a.Csrw(CSR_MIDELEG, 5);
  a.LiDisarm(7);
  a.Csrw(CSR_STIMECMP, 7);           // disarm before the level exists
  a.LiAbs(5, BIT_MCOUNTEREN_TM);
  a.Csrw(CSR_MCOUNTEREN, 5);         // TM = 1: S may read `time`
  a.LiBit(5, 63);
  a.Csrw(CSR_MENVCFG, 5);            // STCE = 1: the S-mode accesses below are legal
  a.LaAddr(5, "s_entry");
  a.Csrw(CSR_MEPC, 5);
  a.LiAbs(5, BIT_MSTATUS_MPP_S);
  a.Csrw(CSR_MSTATUS, 5);            // MPP = S
  a.Mret();
  a.Mark("s_entry");
  a.LiAbs(5, BIT_STIP);              // sie.STIE
  a.Csrw(CSR_SIE, 5);
  a.LiAbs(5, BIT_MSTATUS_SIE);
  a.Csrw(CSR_SSTATUS, 5);            // sstatus.SIE = 1
  a.Csrr(6, CSR_TIME);
  a.LiAbs(28, kResAddr);
  a.Sd(6, 28, 0);
  a.Csrr(5, CSR_SIP);
  a.Sd(5, 28, 8);                    // sip before arming: STIP is the level
  for (int i = 0; i < 8; i++) a.Addi(0, 0, 0);
  a.Div(10, 6, 6);                   // fills the ROB: ~65 cycles to retire
  a.Addi(7, 6, pending ? 0 : 1);     // == time: pending / == time+1: not pending
  a.Mark("arm");
  a.Csrw(CSR_STIMECMP, 7);
  a.Mark("after_arm");
  a.Addi(0, 0, 0);
  for (int i = 0; i < 12; i++) a.Addi(0, 0, 0);
  EmitExit(a);
  FinishProgram(&p);
  return p;
}

// Scenario "s-gate": an S-mode access to stimecmp with one of its two gates
// closed. `stce_on` picks which: false closes menvcfg.STCE, true closes
// mcounteren.TM. The S-mode body reads and writes the CSR; both must raise
// cause 2, taken in M with the epc naming the S-mode instruction.
Program BuildSGate(bool stce_on) {
  Program p;
  Asm& a = p.a;
  EmitPmp(a);
  a.LaAddr(5, "m_handler");
  a.Csrw(CSR_MTVEC, 5);
  a.LaAddr(5, "s_handler");
  a.Csrw(CSR_STVEC, 5);
  a.Csrw(CSR_MSTATUS, 0);
  a.Csrw(CSR_MIE, 0);
  a.Csrw(CSR_MEDELEG, 0);            // cause 2 is not delegated: the trap goes to M
  a.Csrw(CSR_MIDELEG, 0);
  if (stce_on) {
    a.LiBit(5, 63);
    a.Csrw(CSR_MENVCFG, 5);          // STCE = 1, and TM stays 0
  } else {
    a.Csrw(CSR_MENVCFG, 0);          // STCE = 0, and TM = 1
    a.LiAbs(5, BIT_MCOUNTEREN_TM);
    a.Csrw(CSR_MCOUNTEREN, 5);
  }
  a.LaAddr(5, "s_entry");
  a.Csrw(CSR_MEPC, 5);
  a.LiAbs(5, BIT_MSTATUS_MPP_S);
  a.Csrw(CSR_MSTATUS, 5);
  a.Mret();
  a.Mark("s_entry");
  a.Mark("s_read");
  a.Csrr(5, CSR_STIMECMP);           // the first illegal access
  a.Mark("s_write");
  a.Csrw(CSR_STIMECMP, 5);           // the second illegal access
  a.Mark("s_done");
  a.LiAbs(5, 0x600D);
  a.LiAbs(28, kResAddr);
  a.Sd(5, 28, 0);
  EmitExit(a);
  FinishProgram(&p);
  return p;
}

// The trigger load's address, made to depend on the counter read-back so the
// load cannot execute before the write that armed the counter has committed:
//
//   x6 <- mhpmcounter3   (ordered after the csrw: CSR macros resolve in order at
//                         the ROB head, so this read sees the write)
//   x7 <- x6 >> 63        = 1 for the armed all-ones counter
//   x7 <- x7 ^ 1          = 0, and it depends on the read-back
//   x10 <- x11 + x7       = the data address
//
// The last two steps are deliberately not foldable: a decoder that folded
// `xor rd, rd, 1` or `add rd, rs, 0` away would break the ordering this exists
// for.
void ArmTriggerAddress(Asm* a, uint32_t x6, uint32_t x7, uint32_t x10,
                       uint32_t x11) {
  a->Csrr(x6, CSR_MHPMCOUNTER3);
  a->Srli(x7, x6, 63);
  a->Xori(x7, x7, 1);
  a->Add(x10, x11, x7);
}

// ============================================================================
// CASE=sscofpmf.count_overflow
// ============================================================================
//
// One program walks the whole contract, in order, with each phase's evidence
// stored to memory:
//
//   A. arm mhpmcounter3 to its maximum and take one more L1D hit -> OF is set,
//      the request sets mip.LCOFIP, and the enabled, unmasked interrupt is
//      taken with cause 0x800000000000000D and tval 0.
//   B. a second overflow while OF is already set raises no *new* request: the
//      pending bit was cleared by software first and it stays clear.
//   C. software clears OF (the only clear path the specification defines) and
//      that write raises no request -- and neither did the mhpmcounter write.
//   D. a software write that *sets* OF raises no request either, and scountovf
//      shows the bit.
//   E. with OF cleared again, a fresh overflow raises again: OF is what gates
//      the request, not a one-shot latch.
//
// ---------------------------------------------------- making the hit the only hit
//
// hpmcounter3 counts L1D request *hits*, and a counter already at its maximum
// overflows on the very next one -- so the case must know which access is the
// next one. Two rules give it that certainty, and both are needed:
//
//   * `fence.i` immediately before each armed phase. With the L1D engaged the
//     core's FENCE.I writes the data cache back to memory and invalidates it
//     (mosaic_core.sv), so after it the cache holds nothing: the two loads that
//     follow are a miss and then a hit, in that order, and nothing else in the
//     line is resident. It also drains the posted stores of the previous phase,
//     whose hits would otherwise land at an unpredictable moment.
//   * no memory access at all between the counter write and the trigger load --
//     and the trigger's *address* is made to depend on the counter read-back, so
//     the load cannot execute before the write that armed the counter has
//     committed. The counter read-back is itself ordered after the write: CSR
//     macros resolve in order at the ROB head.
//
// A load's hit is safe where a store's is not: a load completes only after its
// cache response, so a load older than the arming has already taken its hit,
// while a store is posted and may reach the cache later.
Program BuildOverflow() {
  Program p;
  Asm& a = p.a;
  const uint32_t x3 = 3, x4 = 4, x5 = 5, x6 = 6, x7 = 7, x10 = 10, x11 = 11,
                 x28 = 28, x29 = 29;
  EmitPmp(a);
  a.LaAddr(5, "m_handler");
  a.Csrw(CSR_MTVEC, 5);
  a.LaAddr(5, "s_handler");
  a.Csrw(CSR_STVEC, 5);
  a.Csrw(CSR_MSTATUS, 0);
  a.Csrw(CSR_MIE, 0);
  a.Csrw(CSR_MEDELEG, 0);
  a.Csrw(CSR_MIDELEG, 0);
  a.LiAbs(x11, kDataAddr);
  a.LiAbs(x28, kResAddr);            // the result words this scenario stores
  a.Csrw(CSR_MHPMEVENT3, 0);         // OF = 0, every xINH clear: the counter counts
  a.Ld(x3, x11, 0);                  // cold miss + refill
  a.Ld(x3, x11, 0);
  a.FenceI();
  a.Csrr(x5, CSR_SCOUNTOVF);
  a.Sd(x5, x28, 0);                  // slot 0: scountovf before, no OF bit
  a.Csrr(x5, CSR_MHPMEVENT3);
  a.Sd(x5, x28, 8);                  // slot 1: OF before, clear
  // ---- phase A: the first overflow, its request and its interrupt
  a.LiAbs(x5, 0x2000);               // mie.LCOFIE
  a.Csrw(CSR_MIE, x5);
  a.LiAbs(x5, BIT_MSTATUS_MIE | BIT_MSTATUS_MPP_M);
  a.Csrw(CSR_MSTATUS, x5);
  a.FenceI();                        // a known cache state, and the stores above drained
  a.Ld(x3, x11, 0);                  // refill
  a.Ld(x3, x11, 0);                  // resident: the counter is small, so a hit is harmless
  for (int i = 0; i < 8; i++) a.Addi(0, 0, 0);
  a.LiAllOnes(x29);
  a.Csrw(CSR_MHPMCOUNTER3, x29);     // the counter is full from here
  ArmTriggerAddress(&a, x6, x7, x10, x11);
  a.Mark("mip_a");
  a.Csrr(x5, CSR_MIP);               // evidence, read from the retire stream (no store)
  a.Mark("trig_a");
  a.Ld(x4, x10, 0);                  // the one hit that overflows
  a.Mark("after_trig_a");
  a.Addi(0, 0, 0);
  a.LiAbs(x28, kResAddr);            // the handler clobbers x28: re-materialise it
  for (int i = 0; i < 12; i++) a.Addi(0, 0, 0);
  // The handler resumes at the epc it named, so the phases below run after the
  // trap. The counter wrapped, so the stores from here on cannot overflow.
  a.Csrr(x5, CSR_MIP);
  a.Sd(x5, x28, 16);                 // slot 2: LCOFIP is pending
  a.Csrr(x5, CSR_MHPMEVENT3);
  a.Sd(x5, x28, 24);                 // slot 3: OF is set
  a.Csrr(x5, CSR_SCOUNTOVF);
  a.Sd(x5, x28, 32);                 // slot 4: scountovf bit 3
  a.LiAbs(x5, 0x2000);
  a.Csrc(CSR_MIP, x5);               // clear LCOFIP
  a.FenceI();
  a.Csrr(x5, CSR_MIP);
  a.Sd(x5, x28, 40);                 // slot 5: clear
  a.Csrr(x5, CSR_MHPMEVENT3);
  a.Sd(x5, x28, 48);                 // slot 6: OF survived the pending-bit clear
  // ---- phase B: OF is already set, so the overflow raises nothing
  a.FenceI();
  a.Ld(x3, x11, 0);
  a.Ld(x3, x11, 0);
  for (int i = 0; i < 8; i++) a.Addi(0, 0, 0);
  a.LiAllOnes(x29);
  a.Csrw(CSR_MHPMCOUNTER3, x29);
  ArmTriggerAddress(&a, x6, x7, x10, x11);
  a.Mark("mip_b");
  a.Csrr(x5, CSR_MIP);               // evidence, no store
  a.Mark("trig_b");
  a.Ld(x4, x10, 0);                  // a second overflow, OF already 1
  a.Mark("after_trig_b");
  a.LiAbs(x28, kResAddr);            // the handler clobbers x28: re-materialise it
  a.FenceI();
  a.Csrr(x5, CSR_MIP);
  a.Sd(x5, x28, 56);                 // slot 7: no new request
  a.Csrr(x5, CSR_MHPMEVENT3);
  a.Sd(x5, x28, 64);                 // slot 8: OF set
  // ---- phase C: software clears OF, and the write raises nothing
  a.Csrw(CSR_MHPMCOUNTER3, 0);       // away from the maximum: no accidental overflow
  a.FenceI();
  a.Csrw(CSR_MHPMEVENT3, 0);
  a.FenceI();
  a.Csrr(x5, CSR_MHPMEVENT3);
  a.Sd(x5, x28, 72);                 // slot 9: OF cleared by software
  a.Csrr(x5, CSR_MIP);
  a.Sd(x5, x28, 80);                 // slot 10: and no request from the write
  a.Csrr(x5, CSR_SCOUNTOVF);
  a.Sd(x5, x28, 88);                 // slot 11
  // ---- phase D: a software write that sets OF raises no request
  a.LiBit(x5, 63);
  a.Csrw(CSR_MHPMEVENT3, x5);
  a.FenceI();
  a.Csrr(x5, CSR_SCOUNTOVF);
  a.Sd(x5, x28, 96);                 // slot 12: the shadow shows it
  a.Csrr(x5, CSR_MIP);
  a.Sd(x5, x28, 104);                // slot 13: but no request
  // ---- phase E: cleared again, a fresh overflow raises again
  a.Csrw(CSR_MHPMEVENT3, 0);
  a.LiAbs(x5, 0x2000);
  a.Csrw(CSR_MIE, x5);
  a.LiAbs(x5, BIT_MSTATUS_MIE | BIT_MSTATUS_MPP_M);
  a.Csrw(CSR_MSTATUS, x5);
  a.FenceI();
  a.Ld(x3, x11, 0);
  a.Ld(x3, x11, 0);
  for (int i = 0; i < 8; i++) a.Addi(0, 0, 0);
  a.LiAllOnes(x29);
  a.Csrw(CSR_MHPMCOUNTER3, x29);
  ArmTriggerAddress(&a, x6, x7, x10, x11);
  a.Mark("mip_e");
  a.Csrr(x5, CSR_MIP);
  a.Mark("trig_e");
  a.Ld(x4, x10, 0);
  a.Mark("after_trig_e");
  a.Addi(0, 0, 0);
  a.LiAbs(x28, kResAddr);            // the handler clobbers x28: re-materialise it
  for (int i = 0; i < 12; i++) a.Addi(0, 0, 0);
  a.Csrr(x5, CSR_MIP);
  a.Sd(x5, x28, 112);                // slot 14: pending again
  a.Csrr(x5, CSR_MHPMEVENT3);
  a.Sd(x5, x28, 120);                // slot 15: OF set
  EmitExit(a);
  FinishProgram(&p);
  return p;
}

// Scenario "cof-compete": an L1D hit that overflows the counter while the ROB
// holds a full pair of ready instructions, so lane 1 is a genuine competitor.
// The overflow is a *store*'s posted drain (decoupled from the ROB head), and a
// long-latency divide ahead of it fills the ROB so lane 0 and lane 1 are both
// complete when the drain's hit pulse arrives.
Program BuildCofCompetition(bool overflow) {
  Program p;
  Asm& a = p.a;
  const uint32_t x3 = 3, x4 = 4, x5 = 5, x6 = 6, x11 = 11, x28 = 28, x29 = 29;
  EmitPmp(a);
  a.LaAddr(5, "m_handler");
  a.Csrw(CSR_MTVEC, 5);
  a.LaAddr(5, "s_handler");
  a.Csrw(CSR_STVEC, 5);
  a.Csrw(CSR_MSTATUS, 0);
  a.Csrw(CSR_MIE, 0);
  a.Csrw(CSR_MEDELEG, 0);
  a.Csrw(CSR_MIDELEG, 0);
  a.LiAbs(x11, kDataAddr);
  a.LiAbs(x28, kResAddr);
  a.Csrw(CSR_MHPMEVENT3, 0);         // OF = 0, counter enabled
  a.FenceI();                        // known cache state
  a.Ld(x3, x11, 0);                  // cold miss + refill
  a.Ld(x3, x11, 0);                  // resident: a hit, harmless (counter small)
  a.LiAbs(x5, 0x2000);               // mie.LCOFIE
  a.Csrw(CSR_MIE, x5);
  a.LiAbs(x5, BIT_MSTATUS_MIE | BIT_MSTATUS_MPP_M);
  a.Csrw(CSR_MSTATUS, x5);
  a.LiAbs(x6, 3);
  // Arm the counter to its maximum. One more hit overflows: OFF by one in the
  // twin run (arm to max-1) and the very same store's drain is a plain hit, so
  // the twin proves the drain cycle had lane 1 ready.
  a.LiAllOnes(x29);
  a.Addi(x29, x29, overflow ? 0 : -1);
  a.Csrw(CSR_MHPMCOUNTER3, x29);
  a.LiAbs(x4, 0xC0FFEE);
  a.Div(10, 6, 6);                   // fills the ROB: ~65 cycles to retire
  a.Mark("store_pc");
  a.Sd(x4, x11, 0);                  // the posting store whose drain hit overflows
  a.Mark("after_store");
  for (int i = 0; i < 24; i++) a.Addi(0, 0, 0);
  EmitExit(a);
  FinishProgram(&p);
  return p;
}

// Scenario "s-view": what S-mode may see of an overflow that already happened.
// `gate` sets mcounteren bit 3, which is the bit scountovf bit 3 is gated by in
// S. The program also reads sip and sie, which are the supervisor views of the
// same mip/mie bit the request set.
Program BuildCofView(bool gate) {
  Program p;
  Asm& a = p.a;
  const uint32_t x3 = 3, x4 = 4, x5 = 5, x6 = 6, x7 = 7, x10 = 10, x11 = 11,
                 x28 = 28, x29 = 29;
  EmitPmp(a);
  a.LaAddr(5, "m_handler");
  a.Csrw(CSR_MTVEC, 5);
  a.Csrw(CSR_MSTATUS, 0);
  a.Csrw(CSR_MIE, 0);
  a.Csrw(CSR_MEDELEG, 0);
  a.Csrw(CSR_MIDELEG, 0);
  a.LiAbs(x5, gate ? 0x8ull : 0ull);   // mcounteren bit 3
  a.Csrw(CSR_MCOUNTEREN, x5);
  a.LiAbs(x11, kDataAddr);
  a.LiAbs(x28, kResAddr);              // the result words this scenario stores
  a.Csrw(CSR_MHPMEVENT3, 0);
  // The same known-cache-state rule as the overflow scenario: a fence.i, then a
  // miss and a hit, then the counter write, then the one hit that overflows.
  a.FenceI();
  a.Ld(x3, x11, 0);
  a.Ld(x3, x11, 0);
  for (int i = 0; i < 8; i++) a.Addi(0, 0, 0);
  a.LiAllOnes(x29);
  a.Csrw(CSR_MHPMCOUNTER3, x29);
  ArmTriggerAddress(&a, x6, x7, x10, x11);
  a.Ld(x4, x10, 0);                    // the overflow: OF set, LCOFIP set
  a.FenceI();
  a.Csrr(x5, CSR_SCOUNTOVF);
  a.Sd(x5, x28, 0);                    // in M the shadow is never gated
  a.LaAddr(x5, "s_entry");
  a.Csrw(CSR_MEPC, x5);
  a.LiAbs(x5, BIT_MSTATUS_MPP_S);
  a.Csrw(CSR_MSTATUS, x5);
  a.Mret();
  a.Mark("s_entry");
  a.Csrr(x5, CSR_SCOUNTOVF);
  a.Sd(x5, x28, 8);                    // in S the shadow is gated by mcounteren
  a.Csrr(x5, CSR_SIP);
  a.Sd(x5, x28, 16);                   // sip.LCOFIP
  a.Csrw(CSR_SIP, 0);                  // clear the pending bit before enabling it
  a.FenceI();
  a.LiAbs(x5, 0x2000);
  a.Csrs(CSR_SIE, x5);                 // sie.LCOFIE
  a.FenceI();
  a.Csrr(x5, CSR_SIE);
  a.Sd(x5, x28, 24);                   // the enable reads back
  EmitExit(a);
  FinishProgram(&p);
  return p;
}

// ============================================================================
// Running one scenario
// ============================================================================
RunRec RunOnce(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
               const Geometry& g, const Program& prog, const std::string& phase,
               size_t result_words) {
  RunRec rr;
  rr.mtime = kMtime;
  ProgImage image;
  for (size_t i = 0; i < prog.a.words().size(); i++) {
    image.Put(kCodeBase + 4ull * i, prog.a.words()[i]);
  }
  // The rest of the code page is the park loop, so a fetch that runs past the
  // program can neither fault nor execute an unwritten word.
  for (uint64_t addr = kCodeBase + 4ull * prog.a.words().size();
       addr < kCodeBase + kCodeBytes; addr += 4) {
    image.Put(addr, 0x0000006fu);
  }

  mosaic::MemoryModel dut_mem;
  dut_mem.SetInputWord(0);
  // The load the overflow scenario touches starts at a known value.
  if (dut_mem.Write(kDataAddr, 8, 0x0123456789ABCDEFull) !=
      mosaic::AccessStatus::kOk) {
    Fail(phase, "cannot seed the data word at " + U64(kDataAddr));
  }

  Harness harness(dut, reporter, kRunCycles, &image, &dut_mem);
  harness.Configure(g);
  harness.Phase(phase);
  harness.SetMtime(kMtime);
  dut->clk = 0;
  dut->rst = 1;
  dut->eval();
  harness.Reset(kResetCycles);
  while (!dut_mem.finished() && harness.cycles() < kRunCycles &&
         dut->o_stopped_o == 0) {
    harness.Cycle(false);
  }
  // The exit protocol's `fence.i` writes the data cache back line by line, so
  // the TOHOST word -- which is what ends the run -- can reach memory while the
  // log and result lines are still queued behind it. Drain long enough for the
  // whole flush: 512 cycles is eight beats times the few dirty lines this
  // program can create.
  for (int i = 0; i < 512; i++) harness.Cycle(false);

  rr.retires = harness.retires();
  rr.traps = harness.traps();
  rr.samples = harness.samples();
  rr.cycles = harness.cycles();
  rr.finished = dut_mem.finished();
  rr.passed = dut_mem.passed();

  uint64_t count = 0;
  if (dut_mem.Read(kLogAddr, 8, &count) != mosaic::AccessStatus::kOk) {
    Fail(phase, "the handler log count is not readable");
  }
  rr.log_count = count;
  for (uint64_t i = 0; i < count && i < static_cast<uint64_t>(kLogMax); i++) {
    uint64_t cause = 0, epc = 0, tval = 0;
    if (dut_mem.Read(kLogAddr + 8 + 32 * i, 8, &cause) !=
            mosaic::AccessStatus::kOk ||
        dut_mem.Read(kLogAddr + 16 + 32 * i, 8, &epc) !=
            mosaic::AccessStatus::kOk ||
        dut_mem.Read(kLogAddr + 24 + 32 * i, 8, &tval) !=
            mosaic::AccessStatus::kOk) {
      Fail(phase, "the handler log record " + Dec(i) + " is not readable");
    }
    rr.log.push_back(cause);
    rr.log.push_back(epc);
    rr.log.push_back(tval);
  }
  for (size_t i = 0; i < result_words; i++) {
    uint64_t word = 0;
    if (dut_mem.Read(kResAddr + 8 * i, 8, &word) != mosaic::AccessStatus::kOk) {
      Fail(phase, "the result word " + Dec(i) + " is not readable");
    }
    rr.res.push_back(word);
  }
  if (std::getenv("SSTC_MEM_DEBUG") != nullptr) {
    std::printf("    retiring stores:\n");
    for (const RetireRec& r : rr.retires) {
      if (r.store != 0) {
        std::printf("      cyc=%llu pc=%s addr=%s data=%s\n",
                    static_cast<unsigned long long>(r.cycle), U64(r.pc).c_str(),
                    U64(r.store_addr).c_str(), U64(r.store_data).c_str());
      }
    }
    std::printf("    memory txns (post-cache):\n");
    for (const DataMem::Txn& t : harness.txns()) {
      std::printf("      cyc=%llu we=%d addr=%s wstrb=0x%02x wdata=%s\n",
                  static_cast<unsigned long long>(t.cycle), t.req.we ? 1 : 0,
                  U64(t.req.addr).c_str(), t.req.wstrb, U64(t.req.wdata).c_str());
    }
    std::printf("    result line in memory:\n");
    for (size_t i = 0; i < 16; i++) {
      uint64_t word = 0;
      dut_mem.Read(kResAddr + 8 * i, 8, &word);
      std::printf("      +%02zu %s\n", 8 * i, U64(word).c_str());
    }
  }
  if (!rr.finished || !rr.passed) {
    Fail(phase, "the program did not reach its exit protocol with the pass code: "
                "finished=" + Dec(rr.finished ? 1 : 0) + " passed=" +
                Dec(rr.passed ? 1 : 0) + " stopped=" +
                Dec(dut->o_stopped_o) + " unsupported=" +
                Dec(dut->o_unsupported_o) + " illegal=" + Dec(dut->o_illegal_o) +
                " cycles=" + Dec(rr.cycles));
  }
  return rr;
}

// ---------------------------------------------------------------------------
// Query helpers over one run's records
// ---------------------------------------------------------------------------
// The state the DUT had at the start of `cycle`, one sample per cycle. Samples
// start after reset, so a cycle inside reset has no sample; callers only ask
// about cycles after the program started.
const SampleRec* SampleAt(const RunRec& rr, uint64_t cycle) {
  for (const SampleRec& s : rr.samples) {
    if (s.cycle >= cycle) return &s;
  }
  return nullptr;
}

// The value a `csrr rd, csr` at `pc` produced, from the retirement stream: a CSR
// read is observed through the register write it publishes, so a case can read a
// CSR without a store (which would itself be an L1D access, and in this case an
// L1D access is the stimulus).
uint64_t RegValueAt(const RunRec& rr, uint64_t pc, bool* found) {
  for (const RetireRec& r : rr.retires) {
    if (r.pc == pc && r.reg_we != 0) {
      if (found != nullptr) *found = true;
      return r.value;
    }
  }
  if (found != nullptr) *found = false;
  return 0;
}

uint64_t RetireCycleOf(const RunRec& rr, uint64_t pc) {
  for (const RetireRec& r : rr.retires) {
    if (r.pc == pc) return r.cycle;
  }
  return UINT64_MAX;
}

std::vector<const RetireRec*> RetiresIn(const RunRec& rr, uint64_t cycle) {
  std::vector<const RetireRec*> out;
  for (const RetireRec& r : rr.retires) {
    if (r.cycle == cycle) out.push_back(&r);
  }
  return out;
}

// The PCs that retired in `cycle`, in program order (lane order).
std::vector<uint64_t> RetirePcsIn(const RunRec& rr, uint64_t cycle) {
  std::vector<uint64_t> out;
  for (const RetireRec& r : rr.retires) {
    if (r.cycle == cycle) out.push_back(r.pc);
  }
  return out;
}

// Every retire strictly before `cycle`, as "pc@cycle", for the twin-alignment
// check: two runs of the same program must have identical history up to the
// boundary, or comparing them is not evidence.
std::vector<std::string> RetireHistoryBefore(const RunRec& rr, uint64_t cycle) {
  std::vector<std::string> out;
  for (const RetireRec& r : rr.retires) {
    if (r.cycle >= cycle) break;
    out.push_back(U64(r.pc) + "@" + Dec(r.cycle));
  }
  return out;
}

// A PC vector as one bracketed string, for check details and the scenario log.
std::string PcList(const std::vector<uint64_t>& pcs) {
  std::string s = "[";
  for (size_t i = 0; i < pcs.size(); i++) {
    if (i != 0) s += " ";
    s += U64(pcs[i]);
  }
  return s + "]";
}

// The first cycle whose mip has `bit` set, or UINT64_MAX.
uint64_t FirstMipRise(const RunRec& rr, uint64_t bit) {
  for (const SampleRec& s : rr.samples) {
    if ((s.mip & bit) != 0) return s.cycle;
  }
  return UINT64_MAX;
}

// The first cycle in which a mip/sip write retired, or UINT64_MAX. This is the
// point after which the level scenario's software latch must be modelled.
uint64_t FirstMipWrite(const RunRec& rr) {
  for (const RetireRec& r : rr.retires) {
    if (r.csr_we != 0 && (r.csr_addr == CSR_MIP || r.csr_addr == CSR_SIP)) {
      return r.cycle;
    }
  }
  return UINT64_MAX;
}

// How a retired CSR write's effect appears in the architectural state, as the
// harness must model it: the core publishes a CSR macro's retirement event two
// cycles after the write strobe lands in the register file (the staging entry is
// freed at the end of the cycle it retires, and the value the payload carries is
// the file's read-back one cycle after the strobe). Measured on the level
// scenario's menvcfg and stimecmp writes: the strobe edge at cycle 122 is
// published as a retire event at cycle 124. So a write published at cycle w is
// in effect from cycle w-1, and the level check allows a one-cycle slack either
// side of that as well.
constexpr uint64_t kCsrPublicationSkew = 2;

// The architectural state at the start of `cycle`, derived from the writes the
// machine's own retirement stream recorded: `stimecmp` and menvcfg.STCE. `cycle`
// is a *sample* cycle, and the sample at cycle c already reflects writes whose
// strobe landed at edge c-1, i.e. publications up to c+2-kSkew.
struct StimecmpState {
  uint64_t stimecmp = 0;
  bool stce = false;
};
StimecmpState StateAt(const RunRec& rr, uint64_t cycle) {
  StimecmpState st;
  for (const RetireRec& r : rr.retires) {
    if (r.csr_we == 0) continue;
    if (r.cycle > cycle + kCsrPublicationSkew - 1) break;
    if (r.csr_addr == CSR_STIMECMP) st.stimecmp = r.csr_value;
    if (r.csr_addr == CSR_MENVCFG) st.stce = (r.csr_value & BIT_MENVCFG_STCE) != 0;
  }
  return st;
}

// The publication cycles of every write the level predicate depends on.
std::vector<uint64_t> StimecmpWriteCycles(const RunRec& rr) {
  std::vector<uint64_t> out;
  for (const RetireRec& r : rr.retires) {
    if (r.csr_we != 0 &&
        (r.csr_addr == CSR_STIMECMP || r.csr_addr == CSR_MENVCFG)) {
      out.push_back(r.cycle);
    }
  }
  return out;
}

// The first cycle the model says STIP is pending, or UINT64_MAX.
uint64_t FirstExpectedPendingCycle(const RunRec& rr) {
  const uint64_t stop = FirstMipWrite(rr);
  for (const SampleRec& s : rr.samples) {
    if (s.cycle >= stop) break;
    const StimecmpState st = StateAt(rr, s.cycle);
    if (st.stce && rr.mtime >= st.stimecmp) return s.cycle;
  }
  return UINT64_MAX;
}

// The interrupt's boundary. The pending bit rises at the end of the cycle in
// which the event that made the interrupt pending took effect -- the write
// strobe edge for a CSR write, the overflow edge for a counter overflow -- so
// that cycle (the rise minus one) is the cycle in which the lane-1 predicate
// must have held. `bit` is the pending bit the source owns; the *last* rising
// edge before `before_cycle` is the one that armed this trap.
uint64_t PendingEdge(const RunRec& rr, uint64_t bit, uint64_t before_cycle) {
  uint64_t rise = UINT64_MAX;
  bool prev = false;
  for (const SampleRec& s : rr.samples) {
    if (s.cycle >= before_cycle) break;
    const bool cur = (s.mip & bit) != 0;
    if (cur && !prev) rise = s.cycle;
    prev = cur;
  }
  if (rise == UINT64_MAX || rise == 0) return UINT64_MAX;
  return rise - 1;
}

// ============================================================================
// The checks
// ============================================================================
// A failing check is recorded and then thrown, so the first failure is the one
// the control tables quote.
void Expect(mosaic::Reporter* reporter, const std::string& phase,
            const std::string& what, bool ok, const std::string& detail) {
  reporter->Check(ok, phase + ": " + what + (ok ? "" : " -- " + detail));
  if (!ok) Fail(phase, what + ": " + detail);
}

// The boundary check both cases exist for. `edge` is the cycle in which the
// interrupt became pending; `named` is the PC the trap names.
void CheckArmBoundary(mosaic::Reporter* reporter, const std::string& phase,
                      const RunRec& rr, uint64_t edge, const TrapRec& t,
                      const std::string& source) {
  const std::vector<const RetireRec*> in_cycle = RetiresIn(rr, edge);
  std::string detail = "pending_edge=" + Dec(edge) + " retired_in_cycle=" +
                       Dec(in_cycle.size()) + " [";
  for (const RetireRec* r : in_cycle) detail += U64(r->pc) + " ";
  detail += "] trap_epc=" + U64(t.epc) + " trap_cycle=" + Dec(t.cycle);
  Expect(reporter, phase,
         "the instruction behind the " + source +
             " does not retire in the cycle it makes the interrupt pending "
             "(every younger lane is held, so the trap is not one instruction late)",
         in_cycle.size() <= 1, detail);
  // The consequence, as its own statement: the instruction the trap names must
  // not have committed in the window between the pending edge and the trap.
  bool named_retired_early = false;
  uint64_t when = 0;
  for (const RetireRec& r : rr.retires) {
    if (r.cycle < edge) continue;
    if (r.cycle >= t.cycle) break;
    if (r.pc == t.epc) {
      named_retired_early = true;
      when = r.cycle;
      break;
    }
  }
  Expect(reporter, phase,
         "the instruction the interrupt is taken before (" + U64(t.epc) +
             ") has not retired by the time the trap is taken",
         !named_retired_early,
         "it retired in cycle " + Dec(when) + ", trap cycle " + Dec(t.cycle));
  for (const RetireRec& r : rr.retires) {
    if (r.cycle > edge && r.cycle < t.cycle) {
      Expect(reporter, phase,
             "no younger event retires between the pending edge and the interrupt",
             false, "pc=" + U64(r.pc) + " cycle=" + Dec(r.cycle));
    }
  }
}

// ---------------------------------------------------------------------------
// The competing-retire boundary
// ---------------------------------------------------------------------------
// CSR arming instructions are special head-only retirements in both runs.
// The twin checks the same architectural history and the next instruction's
// later retirement; sampled ROB occupancy proves a younger entry was resident.
//
// `arm_pc` is the arming instruction, `after_pc` the instruction behind it (the
// one the trap must name), and `source` names the arming event for the log.
void CheckArmCompetitor(mosaic::Reporter* reporter, const std::string& phase,
                        const RunRec& rr, const RunRec& twin, uint64_t arm_pc,
                        uint64_t after_pc, const std::string& source) {
  const uint64_t edge = RetireCycleOf(rr, arm_pc);
  Expect(reporter, phase,
         "the " + source + " retired, so its retire cycle is the boundary the "
         "younger-lane predicate must hold",
         edge != UINT64_MAX, "arm pc=" + U64(arm_pc) + " never retired");
  if (edge == UINT64_MAX) return;

  const std::vector<uint64_t> twin_pcs = RetirePcsIn(twin, edge);
  const std::vector<uint64_t> held_pcs = RetirePcsIn(rr, edge);

  // The twin proves the two runs are the same program up to the boundary. If
  // they diverged before it, the comparison is not evidence and this fails
  // rather than silently weakening.
  Expect(reporter, phase,
         "the twin run's retirement history up to the boundary is identical to "
         "the pending run's (the two programs differ only in one immediate)",
         RetireHistoryBefore(rr, edge) == RetireHistoryBefore(twin, edge),
         "pending history=" + Dec(RetireHistoryBefore(rr, edge).size()) +
             " twin history=" + Dec(RetireHistoryBefore(twin, edge).size()));

  bool younger_resident = false;
  for (const SampleRec& s : twin.samples) {
    if (s.cycle == edge && s.rob_occupied > 1) younger_resident = true;
  }
  Expect(reporter, phase,
         "the CSR boundary has a resident younger instruction and retires alone "
         "in the nonpending twin",
         twin.traps.empty() && twin_pcs.size() == 1 &&
             twin_pcs[0] == arm_pc && younger_resident &&
             RetireCycleOf(twin, after_pc) > edge &&
             RetireCycleOf(twin, after_pc) != UINT64_MAX,
         "twin traps=" + Dec(twin.traps.size()) + " boundary_cycle=" +
             Dec(edge) + " twin_retires=" + PcList(twin_pcs));

  Expect(reporter, phase,
         "with the " + source + " pending, exactly the arming instruction "
         "retires at that boundary: every younger instruction was held "
         "(the trap is not one instruction late)",
         held_pcs.size() == 1 && held_pcs[0] == arm_pc,
         "boundary_cycle=" + Dec(edge) + " pending_retires=" + PcList(held_pcs) +
             " expected only " + U64(arm_pc));

  for (const RetireRec& r : rr.retires) {
    if (r.pc == after_pc && r.cycle <= edge) {
      Expect(reporter, phase,
             "the instruction the interrupt is taken before (" + U64(after_pc) +
                 ") has not retired at or before the boundary",
             false, "it retired in cycle " + Dec(r.cycle));
      break;
    }
  }
}

// The same competing-retire proof for the Sscofpmf count-overflow source. The
// arming event is not an instruction's retirement: it is the L1D hit a *store's*
// posted drain takes, so the boundary cycle is located from the request's rise
// (the pending edge is the cycle before mip.LCOFIP rises). The twin run arms the
// counter one short of overflow, which makes the very same drain a plain hit, so
// the twin's pair at that cycle is the competitor the pending run held.
void CheckCofCompetition(mosaic::Reporter* reporter, const RunRec& rr,
                         const RunRec& twin, const Program& prog) {
  const std::string phase = "cof-compete";
  const uint64_t store_pc = prog.a.Label("store_pc");
  const uint64_t rise = FirstMipRise(rr, BIT_LCOFIP);
  Expect(reporter, phase,
         "the store's posted L1D hit raised the count-overflow request at a "
         "located cycle",
         rise != UINT64_MAX && rise > 0,
         "mip.LCOFIP rise=" + Dec(rise));
  if (rise == UINT64_MAX || rise == 0) return;
  const uint64_t edge = rise - 1;

  const std::vector<uint64_t> twin_pcs = RetirePcsIn(twin, edge);
  const std::vector<uint64_t> held_pcs = RetirePcsIn(rr, edge);

  Expect(reporter, phase,
         "the twin run's retirement history up to the request's edge is "
         "identical to the pending run's (the two programs differ only in one "
         "immediate)",
         RetireHistoryBefore(rr, edge) == RetireHistoryBefore(twin, edge),
         "pending history=" + Dec(RetireHistoryBefore(rr, edge).size()) +
             " twin history=" + Dec(RetireHistoryBefore(twin, edge).size()));

  Expect(reporter, phase,
         "the ordinary-prefix competitor was genuine: the nonpending twin "
         "retires multiple instructions at the request's edge",
         twin.traps.empty() && twin_pcs.size() >= 2,
         "twin traps=" + Dec(twin.traps.size()) + " edge_cycle=" + Dec(edge) +
             " twin_retires=" + PcList(twin_pcs));

  Expect(reporter, phase,
         "with the count-overflow request pending, exactly lane 0 retires at "
         "the edge: every completed younger competitor was held",
         held_pcs.size() == 1 && (twin_pcs.empty() || held_pcs[0] == twin_pcs[0]),
         "edge_cycle=" + Dec(edge) + " pending_retires=" + PcList(held_pcs) +
             " twin_retires=" + PcList(twin_pcs));

  Expect(reporter, phase,
         "exactly the count-overflow interrupt was taken at the boundary after "
         "the request's edge",
         rr.traps.size() == 1 && rr.traps[0].is_irq &&
             rr.traps[0].cause == kCauseLCOFI && rr.traps[0].cycle == edge + 1,
         "traps=" + Dec(rr.traps.size()) +
             (rr.traps.empty() ? std::string()
                               : " cause=" + U64(rr.traps[0].cause) +
                                     " cycle=" + Dec(rr.traps[0].cycle) +
                                     " edge=" + Dec(edge)));
  if (rr.traps.size() != 1) return;
  const TrapRec& t = rr.traps[0];
  Expect(reporter, phase,
         "the interrupt's mepc names the instruction that was lane 1 at the "
         "count-overflow edge (the store at " + U64(store_pc) + " is older and "
         "already drained), so the lane-1 predicate held exactly the "
         "instruction the trap must be taken before",
         twin_pcs.size() >= 2 && t.epc == twin_pcs[1],
         "epc=" + U64(t.epc) + " first_younger_at_edge=" +
             (twin_pcs.size() >= 2 ? U64(twin_pcs[1]) : std::string("(none)")) +
             " store_pc=" + U64(store_pc));
  for (const RetireRec& r : rr.retires) {
    if (r.pc == t.epc && r.cycle <= edge) {
      Expect(reporter, phase,
             "the instruction the interrupt is taken before (" + U64(t.epc) +
                 ") has not retired at or before the request's edge",
             false, "it retired in cycle " + Dec(r.cycle));
      break;
    }
  }
  Expect(reporter, phase,
         "the handler logged the same cause and epc the trap decision published",
         rr.log_count == 1 && rr.log.size() >= 3 && rr.log[0] == t.cause &&
             rr.log[1] == t.epc,
         "log_count=" + Dec(rr.log_count));

  std::printf("  cof-compete: request edge=%llu (rise=%llu), pending retires=%s, "
              "twin retires=%s, trap epc=%s\n",
              static_cast<unsigned long long>(edge),
              static_cast<unsigned long long>(rise),
              PcList(held_pcs).c_str(), PcList(twin_pcs).c_str(),
              U64(t.epc).c_str());
}

// ============================================================================
// CASE=sstc.supervisor_timer: the checks
// ============================================================================
// mip.STIP is the level `menvcfg.STCE && (time >= stimecmp)`, checked on every
// cycle of the run (up to `until_cycle`, and never past the first software write
// to mip/sip, which can set the bit from its own latch). Both halves of the
// predicate come from outside the DUT: the driver's frozen mtime and the value
// the machine's own retirement stream says it wrote. The only cycles *not*
// pinned are the two either side of a CSR write's publication -- the harness's
// model of when a retiring CSR write's effect is visible -- and the number of
// pinned cycles is reported, so a check that had quietly stopped constraining
// anything would be visible in the log.
void CheckStipLevel(mosaic::Reporter* reporter, const std::string& phase,
                    const RunRec& rr, uint64_t until_cycle) {
  uint64_t limit = FirstMipWrite(rr);
  if (until_cycle < limit) limit = until_cycle;
  const std::vector<uint64_t> write_cycles = StimecmpWriteCycles(rr);
  uint64_t bad_cycle = UINT64_MAX, bad_stimecmp = 0, pinned = 0, excused = 0;
  bool expected_level = false, got_level = false, bad_stce = false;
  for (const SampleRec& s : rr.samples) {
    if (s.cycle >= limit) break;
    const StimecmpState st = StateAt(rr, s.cycle);
    expected_level = st.stce && (rr.mtime >= st.stimecmp);
    got_level = (s.mip & BIT_STIP) != 0;
    if (expected_level == got_level) {
      pinned++;
      continue;
    }
    bool near_write = false;
    for (uint64_t w : write_cycles) {
      if (s.cycle + 2 >= w && s.cycle <= w + 2) near_write = true;
    }
    if (near_write) {
      excused++;
      continue;
    }
    bad_cycle = s.cycle;
    bad_stimecmp = st.stimecmp;
    bad_stce = st.stce;
    break;
  }
  Expect(reporter, phase,
         "mip.STIP is the level menvcfg.STCE && (time >= stimecmp) on every "
         "cycle before software touches mip -- including the exact equality "
         "stimecmp == time and the maximum stimecmp",
         bad_cycle == UINT64_MAX,
         "cycle=" + Dec(bad_cycle) + " STCE=" + Dec(bad_stce ? 1 : 0) +
             " time=" + U64(rr.mtime) + " stimecmp=" + U64(bad_stimecmp) +
             " mip.STIP=" + Dec(got_level ? 1 : 0) + ", expected " +
             Dec(expected_level ? 1 : 0));
  Expect(reporter, phase,
         "the level check pinned most of the run rather than excusing it",
         pinned >= 25,
         "pinned=" + Dec(pinned) + " excused(near a CSR write)=" + Dec(excused));
}

void CheckSstcLevel(mosaic::Reporter* reporter, const RunRec& rr) {
  const std::string phase = "sstc-level";
  Expect(reporter, phase,
         "the time the program read is the driver's frozen mtime",
         !rr.res.empty() && rr.res[0] == rr.mtime,
         "read=" + (rr.res.empty() ? std::string("(none)") : U64(rr.res[0])) +
             " mtime=" + U64(rr.mtime));

  CheckStipLevel(reporter, phase, rr, UINT64_MAX);

  // The read-only rule: with STCE set, a software write to mip.STIP is ignored.
  // The program performs it at a state where the level is false, so a landed
  // write would read back as pending.
  Expect(reporter, phase,
         "a software write to mip.STIP is ignored while menvcfg.STCE=1: mip.STIP "
         "is read-only and is the stimecmp comparison",
         rr.res.size() > 1 && (rr.res[1] & BIT_STIP) == 0,
         "mip after csrs mip,STIP = " +
             (rr.res.size() > 1 ? U64(rr.res[1]) : std::string("(none)")) +
             " expected STIP clear");
  // The ignored write must leave nothing behind: once STCE is cleared the same
  // bit is the pre-Sstc software latch, and a latch the ignored write had set
  // would show up here. This is what makes the read-only rule observable at all
  // -- while STCE=1 the read is the stimecmp level whatever the latch holds.
  Expect(reporter, phase,
         "the write ignored while menvcfg.STCE=1 left no pending bit behind: "
         "after STCE is cleared, STIP is still clear",
         rr.res.size() > 4 && (rr.res[4] & BIT_STIP) == 0,
         "mip after menvcfg.STCE=0 = " +
             (rr.res.size() > 4 ? U64(rr.res[4]) : std::string("(none)")) +
             " expected STIP clear (the ignored write must not have latched)");
  // With STCE cleared the same write must land; without this the check above
  // could be passing because the write never works at all.
  Expect(reporter, phase,
         "with menvcfg.STCE=0 the same software write to mip.STIP lands: STIP "
         "reverts to its pre-Sstc source",
         rr.res.size() > 2 && (rr.res[2] & BIT_STIP) != 0,
         "mip after csrs mip,STIP with STCE=0 = " +
             (rr.res.size() > 2 ? U64(rr.res[2]) : std::string("(none)")) +
             " expected STIP set");
  Expect(reporter, phase, "and clearing it clears STIP",
         rr.res.size() > 3 && (rr.res[3] & BIT_STIP) == 0,
         "mip after csrc mip,STIP = " +
             (rr.res.size() > 3 ? U64(rr.res[3]) : std::string("(none)")) +
             " expected STIP clear");

  Expect(reporter, phase,
         "no trap was taken while every interrupt was disabled", rr.traps.empty(),
         "traps=" + Dec(rr.traps.size()));
  uint64_t writes = 0;
  for (const RetireRec& r : rr.retires) {
    if (r.csr_we != 0 && r.csr_addr == CSR_STIMECMP) writes++;
  }
  Expect(reporter, phase,
         "the program's five stimecmp writes all retired as CSR writes",
         writes == 5, "observed stimecmp writes=" + Dec(writes));
}

void CheckSstcGate(mosaic::Reporter* reporter, const RunRec& rr, bool stce_on,
                   const Program& prog) {
  const std::string phase = stce_on ? "sstc-tm-0" : "sstc-stce-0";
  const char* gate = stce_on ? "mcounteren.TM=0" : "menvcfg.STCE=0";
  Expect(reporter, phase,
         std::string("an S-mode access to stimecmp with ") + gate +
             " is an illegal instruction (cause 2), for the read and the write",
         rr.traps.size() == 2,
         "traps=" + Dec(rr.traps.size()) + " (expected exactly the read and the "
         "write)");
  if (rr.traps.size() != 2) return;
  const uint64_t pcs[2] = {prog.a.Label("s_read"), prog.a.Label("s_write")};
  const char* which[2] = {"read", "write"};
  for (int i = 0; i < 2; i++) {
    const TrapRec& t = rr.traps[size_t(i)];
    Expect(reporter, phase,
           std::string("the ") + which[i] + " of stimecmp from S with " + gate +
               " traps with cause 2",
           !t.is_irq && t.cause == kCauseIllegal,
           "is_irq=" + Dec(t.is_irq ? 1 : 0) + " cause=" + U64(t.cause));
    Expect(reporter, phase,
           std::string("the ") + which[i] +
               " trap names the S-mode instruction and is taken in M, not "
               "delegated to S",
           t.epc == pcs[i] && t.priv == 1 && t.target == prog.m_handler,
           "epc=" + U64(t.epc) + " expected " + U64(pcs[i]) + " priv=" +
               Dec(t.priv) + " target=" + U64(t.target) + " mtvec=" +
               U64(prog.m_handler));
    Expect(reporter, phase,
           std::string("the ") + which[i] +
               " trap writes mtval as this implementation's value for an "
               "illegal instruction",
           t.tval == 0, "mtval=" + U64(t.tval));
    const SampleRec* after = SampleAt(rr, t.cycle + 1);
    Expect(reporter, phase,
           std::string("the ") + which[i] +
               " trap is not counted as a supervisor trap",
           after != nullptr && after->trap_s_ctr == 0,
           "trap_s_ctr=" + Dec(after == nullptr ? 0 : after->trap_s_ctr));
  }
  Expect(reporter, phase, "the S-mode program continued after both traps",
         !rr.res.empty() && rr.res[0] == 0x600D,
         "marker=" + (rr.res.empty() ? std::string("(none)") : U64(rr.res[0])));
}

void CheckSstcTake(mosaic::Reporter* reporter, const RunRec& rr,
                   const Program& prog, bool taken_in_s) {
  const std::string phase = taken_in_s ? "sstc-take-s" : "sstc-take-m";
  const char* epc_name = taken_in_s ? "sepc" : "mepc";
  Expect(reporter, phase,
         std::string("exactly one trap was taken: the supervisor timer "
                     "interrupt, cause 5") ,
         rr.traps.size() == 1 && rr.traps[0].is_irq &&
             rr.traps[0].cause == kCauseSTI,
         "traps=" + Dec(rr.traps.size()) +
             (rr.traps.empty()
                  ? std::string()
                  : " cause=" + U64(rr.traps[0].cause) +
                        " is_irq=" + Dec(rr.traps[0].is_irq ? 1 : 0)));
  if (rr.traps.size() != 1) return;
  const TrapRec& t = rr.traps[0];
  const uint64_t arm_pc = prog.a.Label("arm");
  const uint64_t after_pc = prog.a.Label("after_arm");
  const uint64_t arm_cycle = RetireCycleOf(rr, arm_pc);
  Expect(reporter, phase,
         "the arming stimecmp write retired (it is the boundary this case is "
         "about)",
         arm_cycle != UINT64_MAX, "arm pc=" + U64(arm_pc) + " never retired");
  if (arm_cycle == UINT64_MAX) return;
  // The level check applies to this scenario too: nothing here writes mip/sip,
  // so the pending level is the stimecmp comparison for the whole run -- before
  // the arming write (false), between the write and the handler's disarm (true),
  // and after the disarm (false again).
  CheckStipLevel(reporter, phase, rr, UINT64_MAX);
  // The pending edge is the cycle in which the interrupt becomes pending. It is
  // derived from the DUT's own pending bit, and it must be the first cycle the
  // specification's predicate says the bit is pending: the arming write is what
  // creates it, and nothing else in this program can.
  const uint64_t edge = PendingEdge(rr, BIT_STIP, t.cycle);
  const uint64_t expected_pending = FirstExpectedPendingCycle(rr);
  Expect(reporter, phase,
         "the interrupt became pending at exactly the cycle the level predicate "
         "says STIP is pending: the arming stimecmp write is the only source",
         expected_pending == edge + 1,
         "pending_edge=" + Dec(edge) + " (pending bit rises at " + Dec(edge + 1) +
             ") first_expected_pending=" + Dec(expected_pending) +
             " arm_cycle=" + Dec(arm_cycle));
  CheckArmBoundary(reporter, phase, rr, edge, t,
                   "stimecmp write that makes STIP pending");
  Expect(reporter, phase,
         std::string("the interrupt's ") + epc_name +
             " names the instruction after the stimecmp write: the interrupt is "
             "taken at that boundary, not one instruction later",
         t.epc == after_pc,
         "epc=" + U64(t.epc) + " expected " + U64(after_pc) + " (arming write at " +
             U64(arm_pc) + ")");
  Expect(reporter, phase,
         "the interrupt's tval is zero (an interrupt has no informative value)",
         t.tval == 0, "tval=" + U64(t.tval));
  Expect(reporter, phase,
         std::string("the interrupt's target is the ") +
             (taken_in_s ? "supervisor" : "machine") + " trap vector",
         t.target == (taken_in_s ? prog.s_handler : prog.m_handler),
         "target=" + U64(t.target));
  Expect(reporter, phase,
         std::string("the interrupt was taken in ") + (taken_in_s ? "S" : "M") +
             " mode",
         t.priv == (taken_in_s ? 1u : 3u),
         "priv=" + Dec(t.priv) + " at the trap decision");
  const SampleRec* after = SampleAt(rr, t.cycle + 1);
  Expect(reporter, phase,
         std::string("the trap is counted as a ") +
             (taken_in_s ? "supervisor" : "non-supervisor") + " trap",
         after != nullptr && after->trap_s_ctr == (taken_in_s ? 1u : 0u),
         "trap_s_ctr=" + Dec(after == nullptr ? 0 : after->trap_s_ctr));
  Expect(reporter, phase,
         "the handler logged the same cause, epc and tval the trap decision "
         "published",
         rr.log_count == 1 && rr.log.size() >= 3 && rr.log[0] == t.cause &&
             rr.log[1] == t.epc && rr.log[2] == t.tval,
         "log=" + (rr.log.size() >= 3 ? U64(rr.log[0]) + "," + U64(rr.log[1]) +
                                            "," + U64(rr.log[2])
                                      : std::string("(short)")) +
             " machine=" + U64(t.cause) + "," + U64(t.epc) + "," + U64(t.tval));
  Expect(reporter, phase,
         "the pending bit that caused the trap is STIP (mip bit 5)",
         (t.mip & BIT_STIP) != 0, "mip=" + U64(t.mip));
}

// ============================================================================
// CASE=sscofpmf.count_overflow: the checks
// ============================================================================
void CheckOverflow(mosaic::Reporter* reporter, const RunRec& rr,
                   const Program& prog) {
  const std::string phase = "cof-overflow";
  auto Res = [&](size_t i) -> uint64_t { return i < rr.res.size() ? rr.res[i] : 0; };
  auto Reg = [&](const std::string& mark, bool* found) -> uint64_t {
    return RegValueAt(rr, prog.a.Label(mark), found);
  };

  Expect(reporter, phase, "nothing overflowed before the counter was armed",
         Res(0) == 0 && Res(1) == 0,
         "scountovf=" + U64(Res(0)) + " mhpmevent3=" + U64(Res(1)));

  const uint64_t rise = FirstMipRise(rr, BIT_LCOFIP);
  Expect(reporter, phase,
         "the overflow raised a count-overflow request: mip.LCOFIP becomes "
         "pending",
         rise != UINT64_MAX, "mip.LCOFIP never rose");

  // The arming write itself must not request: the program reads mip between the
  // counter write and the trigger load, and that read is a CSR read, so its
  // value comes from the retirement stream rather than from a store.
  bool found = false;
  const uint64_t mip_at_arm_a = Reg("mip_a", &found);
  Expect(reporter, phase,
         "a write to mhpmcounter does not raise a count-overflow request: the "
         "mip read between the counter write and the trigger has bit 13 clear",
         found && (mip_at_arm_a & BIT_LCOFIP) == 0,
         "mip after the mhpmcounter3 write = " + U64(mip_at_arm_a) +
             " (found=" + Dec(found ? 1 : 0) +
             "; only an overflow requests)");
  Expect(reporter, phase,
         "the count-overflow interrupt is taken with cause 13 and tval 0",
         rr.traps.size() == 2 && rr.traps[0].is_irq &&
             rr.traps[0].cause == kCauseLCOFI && rr.traps[0].tval == 0,
         "traps=" + Dec(rr.traps.size()) +
             (rr.traps.empty() ? std::string()
                               : " cause=" + U64(rr.traps[0].cause) +
                                     " is_irq=" + Dec(rr.traps[0].is_irq ? 1 : 0)));
  if (rr.traps.size() != 2) return;
  const TrapRec& t = rr.traps[0];
  Expect(reporter, phase,
         "an interrupt is not an instruction: nothing retires in the "
         "count-overflow interrupt's trap cycle",
         !t.retired_in_cycle,
         "retired_in_cycle=1 cycle=" + Dec(t.cycle));
  if (rise != UINT64_MAX && rise > 0) {
    CheckArmBoundary(reporter, phase, rr, rise - 1, t,
                     "counter overflow that raises the request");
  }
  Expect(reporter, phase,
         "the interrupt was offered and taken through the installed trap vector",
         t.target == prog.m_handler,
         "target=" + U64(t.target) + " mtvec=" + U64(prog.m_handler));
  Expect(reporter, phase,
         "the pending bit is LCOFIP (mip bit 13) and the trap is an interrupt",
         (t.mip & BIT_LCOFIP) != 0 && t.is_irq, "mip=" + U64(t.mip));

  Expect(reporter, phase,
         "the overflow set the OF bit: mhpmevent3 reads bit 63",
         (Res(3) & BIT_OF) != 0,
         "mhpmevent3 after the trap = " + U64(Res(3)) + " (bit 63 must be set)");
  Expect(reporter, phase,
         "scountovf is the shadow of the OF bits: bit 3 follows mhpmevent3.OF",
         Res(4) == (1ull << 3),
         "scountovf after the trap = " + U64(Res(4)) + " expected 0x8");
  Expect(reporter, phase,
         "mip.LCOFIP is set after the trap, as the request left it",
         (Res(2) & BIT_LCOFIP) != 0, "mip after the trap = " + U64(Res(2)));
  Expect(reporter, phase,
         "software may clear the pending bit: after csrc mip,LCOFIP the bit is "
         "clear",
         (Res(5) & BIT_LCOFIP) == 0,
         "mip after clearing LCOFIP = " + U64(Res(5)));
  Expect(reporter, phase,
         "the OF bit is sticky: it survives the pending-bit clear and every "
         "unrelated write, and is cleared only by a write to its own selector",
         (Res(6) & BIT_OF) != 0,
         "mhpmevent3 after clearing LCOFIP = " + U64(Res(6)));

  // ---- phase B: the request needs OF to have been zero
  bool found_b = false;
  const uint64_t mip_at_arm_b = Reg("mip_b", &found_b);
  Expect(reporter, phase,
         "the second armed counter write raises no request either",
         found_b && (mip_at_arm_b & BIT_LCOFIP) == 0,
         "mip after the second mhpmcounter3 write = " + U64(mip_at_arm_b));
  Expect(reporter, phase,
         "an overflow while OF is already set raises no new request: the "
         "request is generated only when OF was previously zero",
         (Res(7) & BIT_LCOFIP) == 0,
         "mip after the second overflow = " + U64(Res(7)) +
             " (LCOFIP must stay clear; OF is still set)");
  Expect(reporter, phase,
         "the second overflow left OF set (it is the same sticky bit)",
         (Res(8) & BIT_OF) != 0,
         "mhpmevent3 after the second overflow = " + U64(Res(8)));

  // ---- phase C: software clears OF, and that write raises nothing
  Expect(reporter, phase,
         "a write to mhpmevent clears OF (the only clear path the specification "
         "defines)",
         Res(9) == 0, "mhpmevent3 after the clear = " + U64(Res(9)));
  Expect(reporter, phase,
         "a software write to mhpmevent raises no count-overflow request",
         (Res(10) & BIT_LCOFIP) == 0,
         "mip after the mhpmevent3 clear = " + U64(Res(10)));
  Expect(reporter, phase, "scountovf follows the software clear", Res(11) == 0,
         "scountovf after the clear = " + U64(Res(11)));

  // ---- phase D: a write that sets OF is not an overflow
  Expect(reporter, phase,
         "a software write that sets OF is visible in the shadow and raises no "
         "request",
         (Res(12) & (1ull << 3)) != 0 && (Res(13) & BIT_LCOFIP) == 0,
         "scountovf=" + U64(Res(12)) + " mip=" + U64(Res(13)) +
             " (the shadow shows the bit; LCOFIP must stay clear)");

  // ---- phase E: a fresh overflow after OF is cleared raises again
  bool found_e = false;
  const uint64_t mip_at_arm_e = Reg("mip_e", &found_e);
  Expect(reporter, phase,
         "the third arming write raises no request either",
         found_e && (mip_at_arm_e & BIT_LCOFIP) == 0,
         "mip after the third mhpmcounter3 write = " + U64(mip_at_arm_e));
  Expect(reporter, phase,
         "with OF cleared a fresh overflow raises a new request: the re-armed "
         "counter's overflow is pending again",
         (Res(14) & BIT_LCOFIP) != 0 && (Res(15) & BIT_OF) != 0,
         "mip=" + U64(Res(14)) + " mhpmevent3=" + U64(Res(15)));
  Expect(reporter, phase,
         "the second count-overflow interrupt is taken with cause 13",
         rr.traps.size() == 2 && rr.traps[1].is_irq &&
             rr.traps[1].cause == kCauseLCOFI && rr.traps[1].tval == 0,
         "traps=" + Dec(rr.traps.size()));
  Expect(reporter, phase,
         "the handler logged both traps with the cause and epc the machine "
         "published",
         rr.log_count == 2 && rr.log.size() == 6 &&
             rr.log[0] == rr.traps[0].cause && rr.log[1] == rr.traps[0].epc &&
             rr.log[3] == rr.traps[1].cause && rr.log[4] == rr.traps[1].epc,
         "log_count=" + Dec(rr.log_count));
}

void CheckCofView(mosaic::Reporter* reporter, const RunRec& rr, bool gate) {
  const std::string phase = gate ? "cof-s-view-open" : "cof-s-view-closed";
  auto Res = [&](size_t i) -> uint64_t { return i < rr.res.size() ? rr.res[i] : 0; };

  Expect(reporter, phase,
         "the overflow set the OF shadow, read in M where it is never gated",
         Res(0) == (1ull << 3), "scountovf in M = " + U64(Res(0)));
  Expect(reporter, phase,
         gate ? "in S mode scountovf bit 3 is readable when mcounteren bit 3 is "
                "set"
              : "in S mode scountovf bit 3 reads as zero when mcounteren bit 3 "
                "is clear",
         gate ? Res(1) == (1ull << 3) : Res(1) == 0,
         "scountovf in S = " + U64(Res(1)) + " gate=" + Dec(gate ? 1 : 0));
  Expect(reporter, phase,
         "the S-mode read of scountovf never traps, gated or not (the gate is "
         "on the value, not on the access)",
         rr.traps.empty(), "traps=" + Dec(rr.traps.size()));
  Expect(reporter, phase,
         "LCOFIP is visible in sip: the count-overflow interrupt occupies bit 13 "
         "of mip/mie/sip/sie",
         (Res(2) & BIT_LCOFIP) != 0, "sip = " + U64(Res(2)) + " expected bit 13");
  Expect(reporter, phase,
         "LCOFIE is visible in sie: a bit sie accepts must read back",
         (Res(3) & BIT_LCOFIP) != 0, "sie = " + U64(Res(3)) + " expected bit 13");
}

// ============================================================================
// Scenario drivers
// ============================================================================
void RunSstcCase(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                 const Geometry& g) {
  {
    const Program prog = BuildLevel();
    const RunRec rr = RunOnce(dut, reporter, g, prog, "sstc-level", 5);
    CheckSstcLevel(reporter, rr);
    std::printf("  sstc-level: %llu cycles, %zu retires, %zu traps\n",
                static_cast<unsigned long long>(rr.cycles), rr.retires.size(),
                rr.traps.size());
  }
  {
    const Program prog = BuildTakeM(true);
    const Program twin = BuildTakeM(false);
    const RunRec rr = RunOnce(dut, reporter, g, prog, "sstc-take-m", 1);
    const RunRec rr_twin = RunOnce(dut, reporter, g, twin, "sstc-take-m-twin", 1);
    CheckSstcTake(reporter, rr, prog, false);
    CheckArmCompetitor(reporter, "sstc-take-m", rr, rr_twin,
                       prog.a.Label("arm"), prog.a.Label("after_arm"),
                       "stimecmp write that makes STIP pending");
    const uint64_t edge = RetireCycleOf(rr, prog.a.Label("arm"));
    std::printf("  sstc-take-m: %llu cycles, %zu retires, %zu traps, mepc=%s\n",
                static_cast<unsigned long long>(rr.cycles), rr.retires.size(),
                rr.traps.size(),
                rr.traps.empty() ? "-" : U64(rr.traps[0].epc).c_str());
    std::printf("    arm=%s after_arm=%s boundary_cycle=%llu "
                "pending@edge=%s twin@edge=%s\n",
                U64(prog.a.Label("arm")).c_str(),
                U64(prog.a.Label("after_arm")).c_str(),
                static_cast<unsigned long long>(edge),
                PcList(RetirePcsIn(rr, edge)).c_str(),
                PcList(RetirePcsIn(rr_twin, edge)).c_str());
  }
  {
    const Program prog = BuildTakeS(true);
    const Program twin = BuildTakeS(false);
    const RunRec rr = RunOnce(dut, reporter, g, prog, "sstc-take-s", 2);
    const RunRec rr_twin = RunOnce(dut, reporter, g, twin, "sstc-take-s-twin", 2);
    CheckSstcTake(reporter, rr, prog, true);
    CheckArmCompetitor(reporter, "sstc-take-s", rr, rr_twin,
                       prog.a.Label("arm"), prog.a.Label("after_arm"),
                       "S-mode stimecmp write that makes STIP pending");
    const uint64_t edge = RetireCycleOf(rr, prog.a.Label("arm"));
    std::printf("  sstc-take-s: %llu cycles, %zu retires, %zu traps, sepc=%s\n",
                static_cast<unsigned long long>(rr.cycles), rr.retires.size(),
                rr.traps.size(),
                rr.traps.empty() ? "-" : U64(rr.traps[0].epc).c_str());
    std::printf("    arm=%s after_arm=%s boundary_cycle=%llu "
                "pending@edge=%s twin@edge=%s\n",
                U64(prog.a.Label("arm")).c_str(),
                U64(prog.a.Label("after_arm")).c_str(),
                static_cast<unsigned long long>(edge),
                PcList(RetirePcsIn(rr, edge)).c_str(),
                PcList(RetirePcsIn(rr_twin, edge)).c_str());
  }
  {
    const Program prog = BuildSGate(false);
    const RunRec rr = RunOnce(dut, reporter, g, prog, "sstc-stce-0", 1);
    CheckSstcGate(reporter, rr, false, prog);
    std::printf("  sstc-stce-0: %zu traps, first epc=%s\n", rr.traps.size(),
                rr.traps.empty() ? "-" : U64(rr.traps[0].epc).c_str());
  }
  {
    const Program prog = BuildSGate(true);
    const RunRec rr = RunOnce(dut, reporter, g, prog, "sstc-tm-0", 1);
    CheckSstcGate(reporter, rr, true, prog);
    std::printf("  sstc-tm-0: %zu traps, first epc=%s\n", rr.traps.size(),
                rr.traps.empty() ? "-" : U64(rr.traps[0].epc).c_str());
  }
}

void RunCofCase(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                const Geometry& g) {
  {
    const Program prog = BuildOverflow();
    const RunRec rr = RunOnce(dut, reporter, g, prog, "cof-overflow", 16);
    std::printf("  cof-overflow: %llu cycles, %zu retires, %zu traps\n",
                static_cast<unsigned long long>(rr.cycles), rr.retires.size(),
                rr.traps.size());
    std::string slots;
    for (size_t i = 0; i < rr.res.size() && i < 16; i++) {
      slots += Dec(i) + "=" + U64(rr.res[i]) + " ";
    }
    std::printf("  cof-overflow slots: %s\n", slots.c_str());
    std::printf("  cof-overflow log: count=%llu\n", static_cast<unsigned long long>(rr.log_count));
    for (const TrapRec& t : rr.traps) {
      std::printf("    trap cyc=%llu cause=%s epc=%s priv=%llu mip=%s\n",
                  static_cast<unsigned long long>(t.cycle), U64(t.cause).c_str(),
                  U64(t.epc).c_str(), static_cast<unsigned long long>(t.priv),
                  U64(t.mip).c_str());
    }
    std::printf("    prog: mip_a=%s mip_b=%s mip_e=%s trig_a=%s trig_b=%s\n",
                U64(prog.a.Label("mip_a")).c_str(), U64(prog.a.Label("mip_b")).c_str(),
                U64(prog.a.Label("mip_e")).c_str(), U64(prog.a.Label("trig_a")).c_str(),
                U64(prog.a.Label("trig_b")).c_str());
    CheckOverflow(reporter, rr, prog);
  }
  for (int gate = 0; gate < 2; gate++) {
    const Program prog = BuildCofView(gate != 0);
    const std::string phase = gate ? "cof-s-view-open" : "cof-s-view-closed";
    const RunRec rr = RunOnce(dut, reporter, g, prog, phase, 4);
    CheckCofView(reporter, rr, gate != 0);
    std::printf("  %s: scountovf(M)=%s scountovf(S)=%s sip=%s sie=%s\n",
                phase.c_str(), U64(rr.res[0]).c_str(), U64(rr.res[1]).c_str(),
                U64(rr.res[2]).c_str(), U64(rr.res[3]).c_str());
  }
  {
    const Program prog = BuildCofCompetition(true);
    const Program twin_prog = BuildCofCompetition(false);
    const RunRec rr = RunOnce(dut, reporter, g, prog, "cof-compete", 1);
    const RunRec rr_twin =
        RunOnce(dut, reporter, g, twin_prog, "cof-compete-twin", 1);
    std::printf("  cof-compete: %llu cycles, %zu retires, %zu traps\n",
                static_cast<unsigned long long>(rr.cycles), rr.retires.size(),
                rr.traps.size());
    std::printf("    store=%s after_store=%s\n",
                U64(prog.a.Label("store_pc")).c_str(),
                U64(prog.a.Label("after_store")).c_str());
    CheckCofCompetition(reporter, rr, rr_twin, prog);
  }
}

}  // namespace

// ============================================================================
// main
// ============================================================================
int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "%s\n", error.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);

  mosaic::Reporter reporter(options,
                            std::string("Verilator ") + Verilated::productVersion());
  Vmosaic_core_tb dut;

  const std::string& case_id = options.case_id;
  std::string detail;
  bool passed = true;
  try {
    dut.clk = 0;
    dut.rst = 0;
    dut.eval();
    const Geometry g = ReadGeometry(&dut);
    if (g.reset_vector != kCodeBase) {
      Fail("geometry",
           "the reset vector is not 0x80000000 but " + U64(g.reset_vector));
    }
    if (g.has_s == 0) {
      Fail("profile",
           "this case needs a profile with S-mode (it is registered for p1)");
    }
    if (g.pmp_entries < 2) {
      Fail("profile", "this case needs two PMP entries, the profile has " +
                          Dec(g.pmp_entries));
    }
    if (g.retire_width < 2) {
      Fail("profile", "the boundary this case proves needs a two-wide retire, "
                      "the profile has " + Dec(g.retire_width));
    }
    std::printf("%s: geometry retire_width=%u pmp=%u line=%u\n",
                case_id.c_str(), g.retire_width, g.pmp_entries,
                g.cache_line_bytes);

    if (case_id == "sstc.supervisor_timer") {
      RunSstcCase(&dut, &reporter, g);
    } else if (case_id == "sscofpmf.count_overflow") {
      RunCofCase(&dut, &reporter, g);
    } else {
      Fail("usage",
           "this driver owns CASE=sstc.supervisor_timer and "
           "CASE=sscofpmf.count_overflow, not " + case_id);
    }

    detail = "checks=" + Dec(reporter.checks()) + " seed=" + Dec(options.seed);
  } catch (const Failure& f) {
    reporter.Mismatch(f.what, "the contract holds", "contract violated");
    passed = false;
    detail = "contract violated: " + f.what;
  }

  dut.final();
  reporter.Check(passed, "no contract violation");
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
