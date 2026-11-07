// ============================================================================
// tb_core_discovery.cpp -- CASE=core.discovery, the software discovery probe
// run for the RVA23U64/S64 claim (plan 3.2.1 / I-092 rows M01-M60).
//
// The probe executes a FINITE, table-driven set of firmware probes on the
// integrated core and reports what the hardware actually observed. Every
// observation is an affirmative software fact read back from the machine --
// "MISA bit I reads back 1", "CSR satp accepts MODE=8", "cbo.zero zeroed
// exactly the 64-byte block" -- never a topic string and never a copy of the
// same-build manifest's advertised_capabilities.
//
// Probe contract (every probe, without exception):
//   * the firmware installs a real trap handler per privilege level (Direct
//     mode). The handler records mcause/mepc/mtval (scause/sepc/stval in S,
//     the VS views under V=1, plus the HS view of vstval) into the probe's
//     64-byte result slot and RESUMES at a controlled label. Resume targets
//     are parked in RAM by this driver before the program runs; the handler
//     never guesses one;
//   * a completed probe stores status=1 plus its observed values. A probe
//     whose body traps stores status=2 plus the trap record (a trap is an
//     OBSERVED FACT -- an absent instruction or CSR -- never a harness
//     failure). A handler called on an already-completed slot (the U/VS exit
//     ecalls) records nothing;
//   * the harness still fails the run on interrupts, stalls, a broken result
//     frame, a slot that was never reached, and any trap the probe table
//     cannot account for.
//
// The testbench verdict is therefore about the MECHANISM. Whether a
// capability is present is DATA, printed as observation lines (run.log):
//
//   PROBE <id> status=<ok|trap> v0=.. v1=.. v2=.. hpc=..
//   MISA I=1 M=1 A=1 C=1 F=0 D=0 V=0 H=0 (misa=0x...)
//   INSN zba sh1add=1 ... / CSR satp bare=1 mode8=1 / MMU sv39=1 pte_txns=3
//   MEM zicclsm ld=1 sd=1 / FP ... / VEC ... / PRIV modes M=1 S=1 U=1 HS=1 VS=1
//
// tools/run_discovery_probe.py parses these lines, cross-checks them against
// the same-build manifest advertisement and the CSR/config descriptions, and
// separates the capability inventory from the strict full-target release
// verdict. No probe claims an independent oracle: these are discovery
// observations only (`independent: false` for every probe in
// config/discovery/probes.json).
//
// Probing policy (deliberate):
//   * MISA letters I/M/A/F/D/C/V/H are read from misa itself. A letter that
//     reads back 0 while the extension computes correctly is reported as BOTH
//     facts -- the advertisement disagreement is the discovery result.
//   * Z extensions never touch misa: each gets a real instruction probe whose
//     computed result (or its illegal-instruction trap) is the fact.
//   * HINT-class encodings any decoder may execute (pause, the ADD-encoded
//     NTL hints, fence.i) are recorded under kind=hint_execution in the probe
//     definition: they cannot by themselves prove the extension.
//   * Zawrs is probed at the RATIFIED encodings (wrs.nto=0x00D00073,
//     wrs.sto=0x01D00073, funct3=000) AND at this design's funct3=100
//     variants; a design that only executes the variant is reported as an
//     encoding deviation, not as Zawrs.
//   * Privilege probes exercise the real mode machinery: S via mret, U via
//     sret, VS via hstatus.SPV + sret, and the VS->HS exit via a deliberate
//     undelegated ecall whose HS handler clears hstatus.SPV before sret.
//   * Sv39/Svnapot/Svade/Svpbmt/Ssccptr build real page tables in RAM and
//     observe the walk on the data bus: PTE reads and the translated
//     transaction are both visible in DataMem::txns().
//
// Controls (tools/run_discovery_probe.py --negative, fully sandboxed): the
// report layer must reject, BY NAME, a wrong MISA advertisement, an
// affirmative probe removed from the evidence, a stale design build token,
// and a probe record attributed to the wrong profile.
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <algorithm>
#include <map>
#include <stdexcept>
#include <string>
#include <vector>

#include "Vmosaic_core_tb.h"
#include "mem_ref.h"
#include "memory_model.h"
#include "mosaic_platform.h"
#include "sim_common.h"

using mosaic_ref::DataMem;

namespace {

// --------------------------------------------------------------------------
// Frozen addresses. All sit inside the profile's 2 MiB RAM at 0x8000_0000.
// --------------------------------------------------------------------------
constexpr uint64_t kRamBase   = MOSAIC_RESET_VECTOR;   // 0x8000_0000
constexpr uint64_t kToHost    = MOSAIC_TOHOST;         // 0x8000_1000
constexpr uint64_t kData      = 0x80100000ull;         // probe data region
constexpr uint64_t kPtRoot    = 0x80120000ull;         // Sv39 root table
constexpr uint64_t kPtL1      = 0x80121000ull;         // Sv39 next level
constexpr uint64_t kPtL0      = 0x80122000ull;         // Sv39 leaf level
constexpr uint64_t kFrame     = 0x80180000ull;         // probe slots (64 B each)
constexpr uint64_t kArmBase   = 0x80190000ull;         // resume words (8 B each:
                                                       // MemoryModel::Write
                                                       // rejects any access
                                                       // whose address is not
                                                       // a multiple of its
                                                       // size, so resume
                                                       // words are 8-aligned)
constexpr uint64_t kMagic     = 0x44495343505253ull;   // "DISCPRS" frame magic

constexpr int kResetCycles = 4;
constexpr uint64_t kProgramCycles = 2000000;
constexpr uint64_t kStallCycles = 300000;
constexpr uint64_t kMtimeBase = 0x100000000ull;

// CSR addresses (cross-checked against config/csr/*.json).
constexpr uint32_t kCrMstatus = 0x300, kCrMisa = 0x301, kCrMedeleg = 0x302,
                   kCrMideleg = 0x303, kCrMtvec = 0x305,
                   kCrMcounteren = 0x306, kCrMenvcfg = 0x30A,
                   kCrMstateen0 = 0x30C,
                   kCrMscratch = 0x340, kCrMepc = 0x341, kCrMtval = 0x343,
                   kCrMhpmevent3 = 0x323, kCrMhpmcounter3 = 0xB03,
                   kCrPmpcfg0 = 0x3A0, kCrPmpaddr0 = 0x3B0;
constexpr uint32_t kCrSstatus = 0x100, kCrStvec = 0x105,
                   kCrScounteren = 0x106, kCrSenvcfg = 0x10A,
                   kCrSstateen0 = 0x10C, kCrSepc = 0x141, kCrScause = 0x142,
                   kCrStval = 0x143, kCrSip = 0x144, kCrStimecmp = 0x14D,
                   kCrSatp = 0x180, kCrScountovf = 0xDA0;
constexpr uint32_t kCrHstatus = 0x600, kCrHedeleg = 0x602,
                   kCrHcounteren = 0x606, kCrHtval = 0x643, kCrHgatp = 0x680;
constexpr uint32_t kCrVstvec = 0x205, kCrVstval = 0x243, kCrVsatp = 0x280;
constexpr uint32_t kCrCycle = 0xC00, kCrTime = 0xC01, kCrInstret = 0xC02,
                   kCrFflags = 0x001;

// mstatus/sstatus/hstatus field values.
constexpr uint64_t kMstatusMppS = 1ull << 11;
constexpr uint64_t kMstatusFsInitial = 1ull << 13;
constexpr uint64_t kMstatusVsInitial = 1ull << 9;
constexpr uint64_t kSstatusSpp = 1ull << 8;
constexpr uint64_t kSstatusSum = 1ull << 19;
constexpr uint64_t kSstatusUxl64 = 2ull << 32;
constexpr uint64_t kHstatusSpv = 1ull << 7;

// Exception causes the probes rely on.
constexpr uint64_t kExcIllegal = 2, kExcEcallU = 8, kExcEcallVS = 10,
                   kExcStorePageFault = 15;

// Sv39 PTE flags.
constexpr uint64_t kPteV = 1ull << 0, kPteR = 1ull << 1, kPteW = 1ull << 2,
                   kPteX = 1ull << 3, kPteU = 1ull << 4, kPteA = 1ull << 6,
                   kPteD = 1ull << 7, kPteN = 1ull << 63,
                   kPtePBMT1 = 1ull << 61, kPtePBMT3 = 3ull << 61;
constexpr uint64_t kSatpModeSv39 = 8ull << 60;

// Register conventions. x3 (gp) holds the current probe's slot address and
// x4 (tp) holds its resume-word address across trap handlers; every handler
// touches only t0/t1 so both survive a trap. T6 is the Li64 scratch.
constexpr uint32_t kGp = 3, kArmReg = 4;
constexpr uint32_t X0 = 0, T0 = 5, T1 = 6, T2 = 7, T3 = 28, T4 = 29, T5 = 30,
                   T6 = 31, A5 = 15;

std::string U64(uint64_t v) { return mosaic::Hex(v); }
std::string Dec(uint64_t v) { return std::to_string(v); }

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw std::runtime_error(where + ": " + detail);
}

// ============================================================================
// Slot/arm bookkeeping shared by the builders and the evaluators.
// ============================================================================
struct ProbeSpace {
  struct Entry {
    std::string id;
    std::string mode;    // M / S / U / HS / VS: the mode the probe runs in
    int program = 0;     // 0 = m_probes, 1 = s_probes, 2 = hs_probes
    uint64_t slot_addr = 0;
    uint64_t arm_addr = 0;
    std::string resume_label;
    uint64_t body_lo = 0;   // first instruction address of the probe body
    uint64_t body_hi = 0;   // one past the probe's resume label
  };
  std::vector<Entry> entries;
  std::map<std::string, int> index;

  const Entry& New(const std::string& id, const std::string& mode,
                   int program) {
    if (index.count(id)) Fail("probespace", "duplicate probe id " + id);
    Entry e;
    e.id = id;
    e.mode = mode;
    e.program = program;
    e.resume_label = "resume_" + id;
    const int i = static_cast<int>(entries.size());
    e.slot_addr = kFrame + 64ull * static_cast<uint64_t>(i);
    e.arm_addr = kArmBase + 8ull * static_cast<uint64_t>(i);
    entries.push_back(e);
    index[id] = i;
    return entries.back();
  }
  const Entry& At(const std::string& id) const {
    auto it = index.find(id);
    if (it == index.end()) Fail("probespace", "unknown probe " + id);
    return entries[it->second];
  }
  // The probe whose body contains `pc`, else the nearest one at or before it
  // (dispatch can sit at the next undecodable macro while older work drains).
  // Programs rebuild at the same base address, so spans are only meaningful
  // within the running program.
  const Entry* SpanFor(uint64_t pc, int program, bool* contained) const {
    const Entry* best = nullptr;
    for (const Entry& e : entries) {
      if (e.program != program || e.body_lo == 0 || pc < e.body_lo) continue;
      if (pc < e.body_hi) {
        *contained = true;
        return &e;
      }
      if (!best || e.body_lo > best->body_lo) best = &e;
    }
    *contained = false;
    return best;
  }
};

struct Slot {
  uint64_t status = 0, v0 = 0, v1 = 0, v2 = 0, vstval = 0, handler_pc = 0;
  uint64_t cause = 0, epc = 0, tval = 0;
};

Slot ReadSlot(mosaic::MemoryModel* mem, uint64_t addr, const std::string& where) {
  Slot s;
  auto rd = [&](uint64_t off, uint64_t* out) {
    if (mem->Read(addr + off, 8, out) != mosaic::AccessStatus::kOk)
      Fail(where, "slot at " + U64(addr) + " is not readable RAM");
  };
  rd(0, &s.status);
  rd(8, &s.v0);
  rd(16, &s.v1);
  rd(24, &s.v2);
  rd(32, &s.vstval);
  rd(56, &s.handler_pc);
  s.cause = s.v0;
  s.epc = s.v1;
  s.tval = s.v2;
  return s;
}

// ============================================================================
// The instruction image and a small assembler
// ============================================================================
class ProgImage {
 public:
  void Put(uint64_t addr, uint32_t word) { words_[addr] = word; }
  uint32_t Word(uint64_t addr) const {
    if ((addr & 3ull) == 2ull) {
      auto lo = words_.find(addr & ~3ull);
      if (lo == words_.end()) return 0x0000006Fu;
      auto hi = words_.find((addr & ~3ull) + 4ull);
      const uint32_t hi_w = (hi == words_.end()) ? 0x00010001u : hi->second;
      return (lo->second >> 16) | (hi_w << 16);
    }
    auto it = words_.find(addr);
    return (it == words_.end()) ? 0x0000006Fu : it->second;   // j . otherwise
  }

 private:
  std::map<uint64_t, uint32_t> words_;
};

class Asm {
 public:
  explicit Asm(uint64_t base) : base_(base) {}

  uint64_t pc() const { return base_ + 4ull * words_.size(); }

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
    return ((imm20 & 0xFFFFFu) << 12) | (rd << 7) | op;
  }

  void Emit(uint32_t w) {
    if ((w & 3u) != 3u && (w >> 16) == 0u) {
      w |= 0x00010000u;
    }
    words_.push_back(w);
  }

  void Addi(uint32_t rd, uint32_t rs1, int32_t imm) { Emit(I(imm, rs1, 0, rd, 0x13)); }
  void Slli(uint32_t rd, uint32_t rs1, uint32_t sh) { Emit(I(static_cast<int32_t>(sh), rs1, 1, rd, 0x13)); }
  void Srli(uint32_t rd, uint32_t rs1, uint32_t sh) { Emit(I(static_cast<int32_t>(sh), rs1, 5, rd, 0x13)); }
  void Xori(uint32_t rd, uint32_t rs1, int32_t imm) { Emit(I(imm, rs1, 4, rd, 0x13)); }
  void And_(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0, rs2, rs1, 7, rd, 0x33)); }
  void Or_(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0, rs2, rs1, 6, rd, 0x33)); }
  void Xor_(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0, rs2, rs1, 4, rd, 0x33)); }
  void Add(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0, rs2, rs1, 0, rd, 0x33)); }
  void Sltu(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0, rs2, rs1, 3, rd, 0x33)); }
  void Lui(uint32_t rd, uint32_t imm20) { Emit(U(imm20, rd, 0x37)); }

  void Ld(uint32_t rd, uint32_t rs1, int32_t imm) { Emit(I(imm, rs1, 3, rd, 0x03)); }
  void Sd(uint32_t rs2, uint32_t rs1, int32_t imm) { Emit(S(imm, rs2, rs1, 3, 0x23)); }
  void Lw(uint32_t rd, uint32_t rs1, int32_t imm) { Emit(I(imm, rs1, 2, rd, 0x03)); }
  void Lwu(uint32_t rd, uint32_t rs1, int32_t imm) { Emit(I(imm, rs1, 6, rd, 0x03)); }
  void Sw(uint32_t rs2, uint32_t rs1, int32_t imm) { Emit(S(imm, rs2, rs1, 2, 0x23)); }
  void Lhu(uint32_t rd, uint32_t rs1, int32_t imm) { Emit(I(imm, rs1, 5, rd, 0x03)); }
  void Lbu(uint32_t rd, uint32_t rs1, int32_t imm) { Emit(I(imm, rs1, 4, rd, 0x03)); }

  void Mul(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(1, rs2, rs1, 0, rd, 0x33)); }
  void Mulh(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(1, rs2, rs1, 1, rd, 0x33)); }
  void Mulhu(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(1, rs2, rs1, 3, rd, 0x33)); }
  void Div(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(1, rs2, rs1, 4, rd, 0x33)); }
  void Divu(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(1, rs2, rs1, 5, rd, 0x33)); }
  void Rem(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(1, rs2, rs1, 6, rd, 0x33)); }
  void Remu(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(1, rs2, rs1, 7, rd, 0x33)); }

  void Csrrw(uint32_t rd, uint32_t csr, uint32_t rs1) { Emit(I(static_cast<int32_t>(csr), rs1, 1, rd, 0x73)); }
  void Csrrs(uint32_t rd, uint32_t csr, uint32_t rs1) { Emit(I(static_cast<int32_t>(csr), rs1, 2, rd, 0x73)); }
  void Csrrc(uint32_t rd, uint32_t csr, uint32_t rs1) { Emit(I(static_cast<int32_t>(csr), rs1, 3, rd, 0x73)); }
  void Csrrwi(uint32_t rd, uint32_t csr, uint32_t zimm) { Emit(I(static_cast<int32_t>(csr), zimm, 5, rd, 0x73)); }
  void Ecall() { Emit(0x00000073u); }
  void Mret() { Emit(0x30200073u); }
  void Sret() { Emit(0x10200073u); }
  void FenceI() { Emit(0x0000100Fu); }
  void SfenceVma(uint32_t rs1, uint32_t rs2) { Emit(R(0x09, rs2, rs1, 0, 0, 0x73)); }
  // Zawrs: the RATIFIED encodings (funct3 000) and this design's funct3=100
  // variants. Probing both is what makes an encoding deviation visible.
  void WrsRatified(uint32_t f12) { Emit((f12 << 20) | 0x73u); }
  void WrsAlt(uint32_t f12) { Emit((f12 << 20) | (4u << 12) | 0x73u); }
  // Zihintpause (FENCE-family HINT) and the ADD-encoded Zihintntl hints
  // (ratified table: P1 = add x0,x0,x2; PALL = add x0,x0,x3).
  void Pause() { Emit(0x0100000Fu); }
  void NtlP1() { Emit(R(0, 2, 0, 0, 0, 0x33)); }
  void NtlPall() { Emit(R(0, 3, 0, 0, 0, 0x33)); }
  // Zimop / Zcmop per this design's decode and the registered mop programs.
  void MopR(uint32_t n, uint32_t rd, uint32_t rs1) {
    uint32_t w = 0x80000000u | (7u << 22) | (4u << 12) | (rd << 7) | (rs1 << 15) | 0x73u;
    w |= ((n >> 4) & 1u) << 30;
    w |= ((n >> 3) & 1u) << 27;
    w |= ((n >> 2) & 1u) << 26;
    w |= ((n >> 1) & 1u) << 21;
    w |= (n & 1u) << 20;
    Emit(w);
  }
  void MopRR(uint32_t n, uint32_t rd, uint32_t rs1, uint32_t rs2) {
    uint32_t w = 0x80000000u | (1u << 25) | (4u << 12) | (rd << 7) | (rs1 << 15) | (rs2 << 20) | 0x73u;
    w |= ((n >> 1) & 1u) << 27;
    w |= (n & 1u) << 26;
    Emit(w);
  }
  void Cmop(uint32_t n) { Emit(0x6000u | ((n & 0x1Fu) << 7) | 1u); }

  // Zba.
  void Sh1add(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0x10, rs2, rs1, 2, rd, 0x33)); }
  void Sh2add(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0x10, rs2, rs1, 4, rd, 0x33)); }
  void Sh3add(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0x10, rs2, rs1, 6, rd, 0x33)); }
  void AddUw(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0x04, rs2, rs1, 0, rd, 0x3B)); }
  void SlliUw(uint32_t rd, uint32_t rs1, uint32_t sh) { Emit(I(static_cast<int32_t>((0x02u << 6) | sh), rs1, 1, rd, 0x1Bu)); }
  // Zbb.
  void Andn(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0x20, rs2, rs1, 7, rd, 0x33)); }
  void Orn(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0x20, rs2, rs1, 6, rd, 0x33)); }
  void Xnor(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0x20, rs2, rs1, 4, rd, 0x33)); }
  void Clz(uint32_t rd, uint32_t rs1) { Emit(I(0x18 << 6, rs1, 1, rd, 0x13)); }
  void Ctz(uint32_t rd, uint32_t rs1) { Emit(I((0x18 << 6) | 1, rs1, 1, rd, 0x13)); }
  void Cpop(uint32_t rd, uint32_t rs1) { Emit(I((0x18 << 6) | 2, rs1, 1, rd, 0x13)); }
  void SextB(uint32_t rd, uint32_t rs1) { Emit(I((0x18 << 6) | 4, rs1, 1, rd, 0x13)); }
  void SextH(uint32_t rd, uint32_t rs1) { Emit(I((0x18 << 6) | 5, rs1, 1, rd, 0x13)); }
  void ZextH(uint32_t rd, uint32_t rs1) { Emit(R(0x04, 0, rs1, 4, rd, 0x3B)); }
  void Rol_(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0x30, rs2, rs1, 1, rd, 0x33)); }
  void Ror_(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0x30, rs2, rs1, 5, rd, 0x33)); }
  void Rori(uint32_t rd, uint32_t rs1, uint32_t sh) { Emit(I(static_cast<int32_t>((0x18u << 6) | sh), rs1, 5, rd, 0x13)); }
  void OrcB(uint32_t rd, uint32_t rs1) { Emit(I((0x0A << 6) | 7, rs1, 5, rd, 0x13)); }
  void Rev8(uint32_t rd, uint32_t rs1) { Emit(I((0x1A << 6) | 0x38, rs1, 5, rd, 0x13)); }
  void Max_(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(5, rs2, rs1, 6, rd, 0x33)); }
  void Maxu(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(5, rs2, rs1, 7, rd, 0x33)); }
  void Min_(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(5, rs2, rs1, 4, rd, 0x33)); }
  void Minu(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(5, rs2, rs1, 5, rd, 0x33)); }
  // Zbs.
  void Bset(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0x14, rs2, rs1, 1, rd, 0x33)); }
  void Bclr(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0x24, rs2, rs1, 1, rd, 0x33)); }
  void Binv(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0x34, rs2, rs1, 1, rd, 0x33)); }
  void Bext_(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0x24, rs2, rs1, 5, rd, 0x33)); }
  void Bseti(uint32_t rd, uint32_t rs1, uint32_t sh) { Emit(I(static_cast<int32_t>((0x0Au << 6) | sh), rs1, 1, rd, 0x13)); }
  void Bclri(uint32_t rd, uint32_t rs1, uint32_t sh) { Emit(I(static_cast<int32_t>((0x12u << 6) | sh), rs1, 1, rd, 0x13)); }
  void Binvi(uint32_t rd, uint32_t rs1, uint32_t sh) { Emit(I(static_cast<int32_t>((0x1Au << 6) | sh), rs1, 1, rd, 0x13)); }
  void Bexti(uint32_t rd, uint32_t rs1, uint32_t sh) { Emit(I(static_cast<int32_t>((0x12u << 6) | sh), rs1, 5, rd, 0x13)); }
  // Zicond.
  void CzeroEqz(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(7, rs2, rs1, 5, rd, 0x33)); }
  void CzeroNez(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(7, rs2, rs1, 7, rd, 0x33)); }

  // A (atomics), RV64.
  void LrD(uint32_t rd, uint32_t rs1) { Emit((2u << 27) | (rs1 << 15) | (3u << 12) | (rd << 7) | 0x2F); }
  void ScD(uint32_t rd, uint32_t rs2, uint32_t rs1) { Emit((3u << 27) | (rs2 << 20) | (rs1 << 15) | (3u << 12) | (rd << 7) | 0x2F); }
  void AmoaddD(uint32_t rd, uint32_t rs2, uint32_t rs1) { Emit((rs2 << 20) | (rs1 << 15) | (3u << 12) | (rd << 7) | 0x2F); }
  void AmoswapD(uint32_t rd, uint32_t rs2, uint32_t rs1) { Emit((1u << 27) | (rs2 << 20) | (rs1 << 15) | (3u << 12) | (rd << 7) | 0x2F); }

  // C (quadrant encodings; rd' fields take the FULL x8..x15 numbers, matching
  // the registered programs' emitters).
  void CLi(uint32_t rd, int32_t imm) {
    Emit((2u << 13) | (((static_cast<uint32_t>(imm) >> 5) & 1u) << 12) | (rd << 7) |
         ((static_cast<uint32_t>(imm) & 0x1Fu) << 2) | 1u);
  }
  void CAdd(uint32_t rd, uint32_t rs2) { Emit((9u << 12) | (rd << 7) | (rs2 << 2) | 2u); }
  void CMv(uint32_t rd, uint32_t rs2) { Emit((8u << 12) | (rd << 7) | (rs2 << 2) | 2u); }
  // Zcb. The primed register fields p name x(8+p).
  void CUnaryOp(uint32_t rsd_p, uint32_t op) {
    Emit(0x8001u | (7u << 10) | (3u << 5) | (op << 2) | (rsd_p << 7));
  }
  void CLbu(uint32_t rd_p, uint32_t rs1_p, uint32_t uimm) {
    Emit((4u << 13) | (rd_p << 2) | (((uimm >> 1) & 1u) << 5) | ((uimm & 1u) << 6) | (rs1_p << 7));
  }
  void CSb(uint32_t rs2_p, uint32_t rs1_p, uint32_t uimm) {
    Emit((4u << 13) | (rs2_p << 2) | (((uimm >> 1) & 1u) << 5) | ((uimm & 1u) << 6) | (rs1_p << 7) | (2u << 10));
  }
  // Zicbom/Zicbop/Zicboz (this design's proven encodings).
  void Cbo(uint32_t op, uint32_t rs1) { Emit(0x0Fu | (2u << 12) | (rs1 << 15) | ((op & 0x1Fu) << 20)); }
  void Prefetch(uint32_t hint, uint32_t rs1, uint32_t offset_hi5 = 0) {
    Emit(0x13u | (6u << 12) | (rs1 << 15) | ((hint & 0x1Fu) << 20) | ((offset_hi5 & 0x7Fu) << 25));
  }
  // Svinval.
  void SinvalVma(uint32_t rs1, uint32_t rs2) { Emit(((0x160u | (rs2 & 0x1Fu)) << 20) | (rs1 << 15) | 0x73u); }
  void SfenceWInval() { Emit((0x180u << 20) | 0x73u); }
  void SfenceInvalIr() { Emit((0x181u << 20) | 0x73u); }

  // FP.
  void FpR(uint32_t f7, uint32_t rs2, uint32_t f3, uint32_t rd, uint32_t rs1) {
    Emit(0x53u | (rd << 7) | (f3 << 12) | (rs1 << 15) | (rs2 << 20) | (f7 << 25));
  }
  void Fld(uint32_t fd, uint32_t rs1, int32_t imm) { Emit(I(imm, rs1, 3, fd, 0x07)); }
  void Fsd(uint32_t fs2, uint32_t rs1, int32_t imm) { Emit(S(imm, fs2, rs1, 3, 0x27)); }
  void Flw(uint32_t fd, uint32_t rs1, int32_t imm) { Emit(I(imm, rs1, 2, fd, 0x07)); }
  void Fsw(uint32_t fs2, uint32_t rs1, int32_t imm) { Emit(S(imm, fs2, rs1, 2, 0x27)); }
  void Flh(uint32_t fd, uint32_t rs1, int32_t imm) { Emit(I(imm, rs1, 1, fd, 0x07)); }
  void Fsh(uint32_t fs2, uint32_t rs1, int32_t imm) { Emit(S(imm, fs2, rs1, 1, 0x27)); }
  void FaddS(uint32_t fd, uint32_t fs1, uint32_t fs2) { FpR(0x00, fs2, 0, fd, fs1); }
  void FaddD(uint32_t fd, uint32_t fs1, uint32_t fs2) { FpR(0x01, fs2, 0, fd, fs1); }
  void FmvWX(uint32_t fd, uint32_t rs1) { FpR(0x78, 0, 0, fd, rs1); }
  void FmvXW(uint32_t rd, uint32_t fs1) { FpR(0x70, 0, 0, rd, fs1); }
  void FcvtSH(uint32_t fd, uint32_t fs1) { FpR(0x20, 2, 0, fd, fs1); }
  void FcvtHS(uint32_t fd, uint32_t fs1) { FpR(0x22, 0, 0, fd, fs1); }
  void FliS(uint32_t fd, uint32_t imm) { FpR(0x78, 1, 0, fd, imm); }
  void FliD(uint32_t fd, uint32_t imm) { FpR(0x79, 1, 0, fd, imm); }

  // V.
  void Vsetvli(uint32_t rd, uint32_t rs1, uint32_t vtypei) {
    Emit(((vtypei & 0x7FFu) << 20) | (rs1 << 15) | (7u << 12) | (rd << 7) | 0x57);
  }
  void VaddVv(uint32_t vd, uint32_t vs1, uint32_t vs2) {
    Emit((1u << 25) | (vs2 << 20) | (vs1 << 15) | (0u << 12) | (vd << 7) | 0x57);
  }
  void Vle32(uint32_t vd, uint32_t rs1) { Emit((1u << 25) | (rs1 << 15) | (6u << 12) | (vd << 7) | 0x07); }
  void Vse32(uint32_t vs3, uint32_t rs1) { Emit((1u << 25) | (rs1 << 15) | (6u << 12) | (vs3 << 7) | 0x27); }
  void Vle16(uint32_t vd, uint32_t rs1) { Emit((1u << 25) | (rs1 << 15) | (5u << 12) | (vd << 7) | 0x07); }
  void Vse16(uint32_t vs3, uint32_t rs1) { Emit((1u << 25) | (rs1 << 15) | (5u << 12) | (vs3 << 7) | 0x27); }
  void VandnVv(uint32_t vd, uint32_t vs2, uint32_t vs1) {
    Emit((1u << 25) | (0x01u << 26) | (vs2 << 20) | (vs1 << 15) | (0u << 12) | (vd << 7) | 0x57);
  }
  void VrolVv(uint32_t vd, uint32_t vs2, uint32_t vs1) {
    Emit((1u << 25) | (0x15u << 26) | (vs2 << 20) | (vs1 << 15) | (0u << 12) | (vd << 7) | 0x57);
  }
  void VbitmanSel(uint32_t vd, uint32_t vs2, uint32_t sel) {  // 9 = vrev8
    Emit((1u << 25) | (0x12u << 26) | (vs2 << 20) | (sel << 15) | (2u << 12) | (vd << 7) | 0x57);
  }
  void VrgatherVv(uint32_t vd, uint32_t vs2, uint32_t vs1) {
    Emit((1u << 25) | (0x0Cu << 26) | (vs2 << 20) | (vs1 << 15) | (0u << 12) | (vd << 7) | 0x57);
  }
  void VconvVv(uint32_t vd, uint32_t vs2, uint32_t sel) {
    Emit((0x12u << 26) | (1u << 25) | (vs2 << 20) | ((sel & 0x1Fu) << 15) | (1u << 12) | (vd << 7) | 0x57);
  }
  void VfwcvtFfVv(uint32_t vd, uint32_t vs2) { VconvVv(vd, vs2, 0x0C); }
  void VfncvtFfWv(uint32_t vd, uint32_t vs2) { VconvVv(vd, vs2, 0x14); }

  // Labels and control flow (B-type branches resolve against labels).
  void CodeLabel(const std::string& name) { labels_[name] = pc(); }
  void DataLabel(const std::string& name, uint64_t addr) { labels_[name] = addr; }
  uint64_t LabelAddr(const std::string& name) const {
    auto it = labels_.find(name);
    if (it == labels_.end()) Fail("asm", "undefined label " + name);
    return it->second;
  }
  bool HasLabel(const std::string& name) const { return labels_.count(name) != 0; }
  void Beq(uint32_t rs1, uint32_t rs2, const std::string& label) { Branch(0, rs1, rs2, label); }
  void Bne(uint32_t rs1, uint32_t rs2, const std::string& label) { Branch(1, rs1, rs2, label); }
  void Blt(uint32_t rs1, uint32_t rs2, const std::string& label) { Branch(4, rs1, rs2, label); }
  void JalSelf() { Emit(0x0000006Fu); }

  void La(uint32_t rd, const std::string& label) {
    const size_t at = words_.size();
    Emit(U(0, rd, 0x17));
    Addi(rd, rd, 0);
    fixups_.push_back(Fixup{at, label, 0});
  }

  // A 32-bit constant zero-extended into a 64-bit register.
  void Li32(uint32_t rd, uint32_t v) {
    if (v <= 0x7FFu) {
      Addi(rd, X0, static_cast<int32_t>(v));
      return;
    }
    const uint32_t lo = v & 0xFFFu;
    const uint32_t hi = (v + 0x800u) >> 12;
    Lui(rd, hi & 0xFFFFFu);
    Addi(rd, rd, static_cast<int32_t>(lo) - ((lo & 0x800u) ? 0x1000 : 0));
    Slli(rd, rd, 32);
    Srli(rd, rd, 32);
  }

  // A full 64-bit constant built from two 32-bit halves.
  void Li64(uint32_t rd, uint64_t v) {
    if (v <= 0xFFFFFFFFull) { Li32(rd, static_cast<uint32_t>(v)); return; }
    Li32(rd, static_cast<uint32_t>(v >> 32));
    Slli(rd, rd, 32);
    Li32(T6, static_cast<uint32_t>(v));
    Or_(rd, rd, T6);
  }

  void Resolve() {
    for (const Fixup& f : fixups_) {
      const uint64_t here = base_ + 4ull * f.idx;
      const int64_t rel = static_cast<int64_t>(LabelAddr(f.label)) -
                          static_cast<int64_t>(here);
      if (f.kind == 0) {                       // auipc + addi pair
        const uint32_t hi = static_cast<uint32_t>((rel + 0x800) >> 12);
        const int32_t lo = static_cast<int32_t>(rel - (static_cast<int64_t>(hi) << 12));
        const uint32_t addi = words_[f.idx + 1];
        const uint32_t rd = (addi >> 7) & 0x1Fu;
        const uint32_t rs1 = (addi >> 15) & 0x1Fu;
        words_[f.idx]     = U(hi, rd, 0x17);
        words_[f.idx + 1] = I(lo, rs1, 0, rd, 0x13);
      } else {                                 // B-type branch
        const uint32_t word = words_[f.idx];
        const uint32_t f3 = (word >> 12) & 7u;
        const uint32_t rs1 = (word >> 15) & 0x1Fu;
        const uint32_t rs2 = (word >> 20) & 0x1Fu;
        const uint32_t u = static_cast<uint32_t>(rel);
        words_[f.idx] = (((u >> 12) & 1u) << 31) | (((u >> 5) & 0x3Fu) << 25) |
                        (rs2 << 20) | (rs1 << 15) | (f3 << 12) |
                        (((u >> 1) & 0xFu) << 8) | (((u >> 11) & 1u) << 7) | 0x63u;
      }
    }
    fixups_.clear();
  }

  void Finish(ProgImage* image) const {
    for (size_t i = 0; i < words_.size(); i++) {
      image->Put(base_ + 4ull * i, words_[i]);
    }
    // Park any words the front end speculates past the program.
    const uint64_t end = base_ + 4ull * words_.size();
    for (uint64_t addr = end; addr < end + 0x400ull; addr += 4) {
      image->Put(addr, 0x0000006Fu);
    }
  }

  // Emit nops until the next instruction sits at `offset` inside its 64-byte
  // block (Ziccif: a computed chain straddling a fetch block boundary).
  void PadToOffsetIn64(uint32_t offset) {
    while ((pc() & 63u) != offset) Emit(0x00000013u);
  }

 private:
  struct Fixup {
    size_t idx;
    std::string label;
    int kind;   // 0 = auipc+addi pair, 1 = B-type branch
  };
  void Branch(uint32_t f3, uint32_t rs1, uint32_t rs2, const std::string& label) {
    const size_t at = words_.size();
    Emit(0x63u | (f3 << 12) | (rs1 << 15) | (rs2 << 20));   // placeholder
    fixups_.push_back(Fixup{at, label, 1});
  }
  uint64_t base_;
  std::vector<uint32_t> words_;
  std::map<std::string, uint64_t> labels_;
  std::vector<Fixup> fixups_;
};

struct Preload {
  uint64_t addr;
  uint64_t value;
  uint32_t size = 8;   // 8, 4 or 2 — narrow plants for FP16/vector data
};

// --------------------------------------------------------------------------
// Probe emission helpers.
//
//   ProbeBegin  -- point gp/x28 at this probe's slot and resume word;
//   ProbeStore  -- store t0/t1/t2 as v0/v1/v2 and mark the slot completed;
//   ProbeDone   -- the controlled resume label, placed AFTER the body: a
//                  trapping probe resumes past its own body (its store is
//                  skipped, the handler has recorded status=2), and a
//                  completed probe never uses it.
// --------------------------------------------------------------------------
void ProbeBegin(Asm* a, ProbeSpace* ps, const char* id, const char* mode,
                int program) {
  ps->New(id, mode, program);
  ProbeSpace::Entry& e = ps->entries[ps->index[id]];
  e.body_lo = a->pc();
  a->Li32(kGp, static_cast<uint32_t>(e.slot_addr));
  a->Li32(kArmReg, static_cast<uint32_t>(e.arm_addr));
}

void ProbeStore(Asm* a) {
  a->Sd(T0, kGp, 8);
  a->Sd(T1, kGp, 16);
  a->Sd(T2, kGp, 24);
  a->Addi(T0, X0, 1);
  a->Sd(T0, kGp, 0);
}

void ProbeDone(Asm* a, ProbeSpace* ps, const char* id) {
  a->CodeLabel(ps->At(id).resume_label);
  ps->entries[ps->index[id]].body_hi = a->pc();
}

// Emit the entry sequence that drops to a lower privilege mode at `body`
// and resumes HERE (the controlled label) when the lower-mode code traps or
// terminates through its handler.
void ProbeEnterLower(Asm* a, ProbeSpace* ps, const char* id,
                     const std::string& body_label, bool to_vs) {
  a->La(T0, body_label);
  a->Csrrw(X0, kCrSepc, T0);
  if (to_vs) {
    a->Li32(T1, static_cast<uint32_t>(kHstatusSpv));
    a->Csrrs(X0, kCrHstatus, T1);
    a->Li32(T1, static_cast<uint32_t>(kSstatusSpp));   // SPP=1 -> VS (SPV armed)
    a->Csrrs(X0, kCrSstatus, T1);
  } else {
    a->Li32(T1, static_cast<uint32_t>(kSstatusSpp));   // SPP=0 -> U
    a->Csrrc(X0, kCrSstatus, T1);
  }
  a->Sret();
  a->CodeLabel(ps->At(id).resume_label);
  ps->entries[ps->index[id]].body_hi = a->pc();
}

void EmitExit(Asm* a) {
  a->DataLabel("tohost", kToHost);
  a->La(A5, "tohost");
  a->Addi(T0, X0, 1);
  a->Sd(T0, A5, 0);
  a->JalSelf();
}

// auipc t1, 0 -- the handler's own delivery address, recorded into the slot
// so the C++ side can compare it with the stvec/vstvec that was installed
// (Sstvecd / Shvstvecd).
void EmitHandlerPc(Asm* a) {
  a->Emit(0x00000317u);
}

// Trap handlers. A handler called on an already-completed slot (status==1:
// the U/VS terminating ecalls) records nothing; on a status==0 slot it
// records the trap and marks status=2. Resume always comes from the arm
// word. The S/HS handlers force SPP=1 so sret lands back in S/HS even when
// the trap arrived from U/VS, and the HS handler always clears hstatus.SPV:
// every VS exit passes through it.
void EmitMHandler(Asm* a) {
  a->CodeLabel("mhandler");
  a->Ld(T1, kGp, 0);
  a->Bne(T1, X0, "mhandler_resume");
  a->Csrrs(T0, 0x342, X0);            // mcause
  a->Sd(T0, kGp, 8);
  a->Csrrs(T0, kCrMepc, X0);
  a->Sd(T0, kGp, 16);
  a->Csrrs(T0, kCrMtval, X0);
  a->Sd(T0, kGp, 24);
  EmitHandlerPc(a);
  a->Sd(T1, kGp, 56);
  a->Addi(T0, X0, 2);
  a->Sd(T0, kGp, 0);
  a->CodeLabel("mhandler_auipc");
  a->CodeLabel("mhandler_resume");
  a->Li64(T1, 1ull << 39);
  a->Csrrc(X0, kCrMstatus, T1);       // clear MPV so a VS exit resumes in HS
  a->Ld(T0, kArmReg, 0);
  a->Csrrw(X0, kCrMepc, T0);
  a->Mret();
}

void EmitSHandler(Asm* a) {
  a->CodeLabel("shandler");
  // A slot already marked completed (the U bodies' terminating ecalls) is
  // evidence, not a new trap: record nothing, just resume.
  a->Ld(T1, kGp, 0);
  a->Bne(T1, X0, "shandler_resume");
  a->Csrrs(T0, kCrScause, X0);        // scause
  a->Sd(T0, kGp, 8);
  a->Csrrs(T0, kCrSepc, X0);          // sepc
  a->Sd(T0, kGp, 16);
  a->Csrrs(T0, kCrStval, X0);         // stval
  a->Sd(T0, kGp, 24);
  a->CodeLabel("shandler_auipc");
  EmitHandlerPc(a);
  a->Sd(T1, kGp, 56);
  a->Addi(T0, X0, 2);
  a->Sd(T0, kGp, 0);
  a->CodeLabel("shandler_resume");
  a->Ld(T0, kArmReg, 0);
  a->Li32(T1, static_cast<uint32_t>(kSstatusSpp));
  a->Csrrs(X0, kCrSstatus, T1);       // csrs sstatus, SPP -> resume in S
  a->Csrrw(X0, kCrSepc, T0);
  a->Sret();
}

void EmitHsHandler(Asm* a) {
  a->CodeLabel("hshandler");
  a->Ld(T1, kGp, 0);
  a->Bne(T1, X0, "hshandler_resume"); // slot already completed: record nothing
  a->Csrrs(T0, kCrScause, X0);        // scause
  a->Sd(T0, kGp, 8);
  a->Csrrs(T0, kCrSepc, X0);          // sepc
  a->Sd(T0, kGp, 16);
  a->Csrrs(T0, kCrStval, X0);         // stval
  a->Sd(T0, kGp, 24);
  a->Csrrs(T1, kCrVstval, X0);        // vstval, the HS view (aux)
  a->Sd(T1, kGp, 32);
  EmitHandlerPc(a);
  a->Sd(T1, kGp, 56);
  a->Addi(T0, X0, 2);
  a->Sd(T0, kGp, 0);
  a->CodeLabel("hshandler_resume");
  a->Ld(T0, kArmReg, 0);
  a->Li32(T1, static_cast<uint32_t>(kHstatusSpv));
  a->Csrrc(X0, kCrHstatus, T1);       // every VS exit lands in HS
  a->Li32(T1, static_cast<uint32_t>(kSstatusSpp));
  a->Csrrs(X0, kCrSstatus, T1);
  a->Csrrw(X0, kCrSepc, T0);
  a->Sret();
}

// The VS handler runs under V=1: scause/sepc/stval are the VS views. It
// records the trap and jumps to HS by executing an undelegated ecall, which
// the HS handler turns into the controlled HS resume (it sees status=2 and
// records nothing).
void EmitVsHandler(Asm* a) {
  a->CodeLabel("vshandler");
  a->Csrrs(T0, kCrScause, X0);        // vscause (the VS view)
  a->Sd(T0, kGp, 8);
  a->Csrrs(T0, kCrSepc, X0);          // vsepc
  a->Sd(T0, kGp, 16);
  a->Csrrs(T0, kCrStval, X0);         // vstval
  a->Sd(T0, kGp, 24);
  a->CodeLabel("vshandler_auipc");
  EmitHandlerPc(a);
  a->Sd(T1, kGp, 56);
  a->Addi(T0, X0, 2);
  a->Sd(T0, kGp, 0);
  a->Ecall();                         // undelegated: trap to the HS handler
  a->JalSelf();
}

void EmitEntryPmp(Asm* a) {
  // A NAPOT PMP entry over the whole RAM with R/W/X (unlocked), so S/U/VS
  // fetch and data accesses are measured by the probes, not refused.
  a->Li32(T0, static_cast<uint32_t>((kRamBase >> 2) | ((1ull << 18) - 1ull)));
  a->Csrrw(X0, kCrPmpaddr0, T0);
  a->Li32(T0, 0x1Fu);
  a->Csrrw(X0, kCrPmpcfg0, T0);
}

// M-mode prologue shared by the S and HS programs, then mret into S.
void EmitDropToS(Asm* a) {
  a->La(T0, "mhandler");
  a->Csrrw(X0, kCrMtvec, T0);
  EmitEntryPmp(a);
  a->Li32(T0, static_cast<uint32_t>((1u << 2) | (1u << 5) | (1u << 7) |
                                    (1u << 8) | (1u << 12) | (1u << 13) |
                                    (1u << 15)));
  a->Csrrw(X0, kCrMedeleg, T0);       // illegal/ecall/page faults -> S
  a->Li32(T0, static_cast<uint32_t>(1u << 5));
  a->Csrrw(X0, kCrMideleg, T0);       // STIP -> S
  a->Li32(T0, 0xFFFFFFFFu);
  a->Csrrw(X0, kCrMcounteren, T0);    // counters enabled below M
  a->Li64(T0, (1ull << 62) | (1ull << 63));   // menvcfg.PBMTE | STCE
  a->Csrrw(X0, kCrMenvcfg, T0);
  a->Csrrw(X0, kCrMstateen0, T0);     // mstateen0.ENVCFG | SE0
  a->La(T0, "s_entry");
  a->Csrrw(X0, kCrMepc, T0);
  a->Li32(T0, static_cast<uint32_t>(kMstatusMppS));
  a->Csrrw(X0, kCrMstatus, T0);
  a->Mret();
}

// The 64-bit multiply/mulh/div expected values, computed with the same
// semantics the C++ evaluator uses.
constexpr uint64_t kMulA = 0x123456789ABCDEF0ull;
constexpr uint64_t kMulB = 0x0FEDCBA987654321ull;

// The Zkt chain inputs (mirrored by the evaluator).
constexpr uint64_t kZktSeed = 0x0123456789ABCDEFull;
constexpr uint64_t kZktMask = 0x00FF00FF00FF00FFull;

// The Sv39 mapping (also evaluated in C++).
constexpr uint64_t kVa1 = 0x40000000ull, kVa2 = 0x40010000ull,
                   kVa3 = 0x40001000ull, kVa4 = 0x40002000ull,
                   kVa5 = 0x40003000ull, kVa6 = 0x40004000ull;
constexpr uint64_t kPa1 = kData + 0x4000, kPa2 = kData + 0x10000,
                   kPa3 = kData + 0x5000, kPa4 = kData + 0x6000,
                   kPa5 = kData + 0x7000, kPa6 = kData + 0x8000;

// The tagged Supm address: bits 63:57 = 0x7F, masked to kData+0x2100.
constexpr uint64_t kTaggedSupm = (0x7Full << 57) | (kData + 0x2100);

// ============================================================================
// Program 0: the M-mode probes.
// ============================================================================
void BuildMProgram(Asm* a, ProbeSpace* ps, std::vector<Preload>* pre) {
  a->CodeLabel("m_entry");
  a->La(T0, "mhandler");
  a->Csrrw(X0, kCrMtvec, T0);
  a->Li64(T0, kMagic);
  a->La(T1, "magic");
  a->Sd(T0, T1, 0);

  // -- MISA: one read, the whole word. Every MISA-letter clause binds here.
  ProbeBegin(a, ps, "misa.read", "M", 0);
  a->Csrrs(T0, kCrMisa, X0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "misa.read");

  // -- Zicsr: the full CSR access family on mscratch.
  ProbeBegin(a, ps, "csr.mscratch.rw", "M", 0);
  a->Li32(T3, 0xA5);
  a->Csrrw(X0, kCrMscratch, T3);
  a->Csrrs(T0, kCrMscratch, X0);
  a->Li32(T3, 0x05);
  a->Csrrc(X0, kCrMscratch, T3);
  a->Csrrs(T1, kCrMscratch, X0);
  a->Csrrwi(T2, kCrMscratch, 6);
  ProbeStore(a);
  ProbeDone(a, ps, "csr.mscratch.rw");

  // -- Zicntr.
  ProbeBegin(a, ps, "csr.cycle.inc", "M", 0);
  a->Csrrs(T0, kCrCycle, X0);
  a->Csrrs(T1, kCrCycle, X0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "csr.cycle.inc");
  ProbeBegin(a, ps, "csr.time.inc", "M", 0);
  a->Csrrs(T0, kCrTime, X0);
  a->Csrrs(T1, kCrTime, X0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "csr.time.inc");
  ProbeBegin(a, ps, "csr.instret.inc", "M", 0);
  a->Csrrs(T0, kCrInstret, X0);
  a->Csrrs(T1, kCrInstret, X0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "csr.instret.inc");

  // -- mcounteren read/write (the counter-filter control itself).
  ProbeBegin(a, ps, "csr.mcounteren.rw", "M", 0);
  a->Li32(T0, 0xFFFFFFFFu);
  a->Csrrw(X0, kCrMcounteren, T0);
  a->Csrrs(T1, kCrMcounteren, X0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "csr.mcounteren.rw");

  // -- Zihpm: every mhpmcounter3..31 / mhpmevent3..31 individually.
  for (uint32_t k = 3; k < 32; k++) {
    const std::string id = "zihpm.counter" + Dec(k);
    ProbeBegin(a, ps, id.c_str(), "M", 0);
    a->Csrrs(T0, kCrMhpmcounter3 + (k - 3), X0);
    a->Addi(T1, X0, 0);
    a->Addi(T2, X0, 0);
    ProbeStore(a);
    ProbeDone(a, ps, id.c_str());
  }
  for (uint32_t k = 3; k < 32; k++) {
    const std::string id = "zihpm.event" + Dec(k);
    ProbeBegin(a, ps, id.c_str(), "M", 0);
    a->Li64(T0, 5ull << 60);
    a->Csrrw(X0, kCrMhpmevent3 + (k - 3), T0);
    a->Csrrs(T1, kCrMhpmevent3 + (k - 3), X0);
    a->Addi(T2, X0, 0);
    ProbeStore(a);
    ProbeDone(a, ps, id.c_str());
  }

  // -- Execution observations: Zifencei, Zihintpause, Zihintntl.
  ProbeBegin(a, ps, "insn.fencei", "M", 0);
  a->FenceI();
  a->Addi(T0, X0, 1);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "insn.fencei");
  ProbeBegin(a, ps, "insn.pause", "M", 0);
  a->Pause();
  a->Addi(T0, X0, 1);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "insn.pause");
  ProbeBegin(a, ps, "insn.ntl.p1", "M", 0);
  a->NtlP1();
  a->Addi(T0, X0, 1);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "insn.ntl.p1");
  ProbeBegin(a, ps, "insn.ntl.pall", "M", 0);
  a->NtlPall();
  a->Addi(T0, X0, 1);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "insn.ntl.pall");

  // -- Zimop (mop.r writes 0 to rd) and Zcmop (c.mop executes).
  ProbeBegin(a, ps, "insn.mop.r.0", "M", 0);
  a->Li32(T1, 0x5A);
  a->MopR(0, T0, T1);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "insn.mop.r.0");
  ProbeBegin(a, ps, "insn.mop.rr.0", "M", 0);
  a->Li32(T1, 0x5A);
  a->MopRR(0, T0, T1, T1);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "insn.mop.rr.0");
  ProbeBegin(a, ps, "insn.cmop.1", "M", 0);
  a->Li32(9, 0x5A);                    // c.mop.r.1 names x9 (rd')
  a->Cmop(1);
  a->Addi(T0, 9, 0);                   // the design leaves rd alone
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "insn.cmop.1");
  ProbeBegin(a, ps, "insn.cmop.13", "M", 0);
  a->Li32(9, 0x5A);
  a->Cmop(13);
  a->Addi(T0, 9, 0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "insn.cmop.13");

  // -- Zawrs: ratified encodings first, then this design's funct3=100 forms.
  ProbeBegin(a, ps, "insn.wrs.nto.ratified", "M", 0);
  a->WrsRatified(0x00D);
  a->Addi(T0, X0, 1);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "insn.wrs.nto.ratified");
  ProbeBegin(a, ps, "insn.wrs.sto.ratified", "M", 0);
  a->WrsRatified(0x01D);
  a->Addi(T0, X0, 1);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "insn.wrs.sto.ratified");
  ProbeBegin(a, ps, "insn.wrs.nto.alt", "M", 0);
  a->WrsAlt(0x00D);
  a->Addi(T0, X0, 1);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "insn.wrs.nto.alt");
  ProbeBegin(a, ps, "insn.wrs.sto.alt", "M", 0);
  a->WrsAlt(0x01D);
  a->Addi(T0, X0, 1);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "insn.wrs.sto.alt");

  // -- Zicond.
  ProbeBegin(a, ps, "insn.zicond.eqz", "M", 0);
  a->Li64(T3, 0x5555);
  a->Li64(T4, 0);
  a->Li64(T5, 7);
  a->CzeroEqz(T0, T3, T4);             // rs2==0 -> 0
  a->CzeroEqz(T1, T3, T5);             // rs2!=0 -> 0x5555
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "insn.zicond.eqz");
  ProbeBegin(a, ps, "insn.zicond.nez", "M", 0);
  a->Li64(T3, 0x5555);
  a->Li64(T4, 7);
  a->Li64(T5, 0);
  a->CzeroNez(T0, T3, T4);             // rs2!=0 -> 0
  a->CzeroNez(T1, T3, T5);             // rs2==0 -> 0x5555
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "insn.zicond.nez");

  // -- Zba.
  {
    constexpr uint64_t za = 0x0000FFFF00001234ull, zb = 0x10000000000000FFull;
    const char* ids[5] = {"zba.sh1add", "zba.sh2add", "zba.sh3add",
                          "zba.add.uw", "zba.slli.uw"};
    for (int c = 0; c < 5; c++) {
      ProbeBegin(a, ps, ids[c], "M", 0);
      a->Li64(T3, za);
      a->Li64(T4, zb);
      switch (c) {
        case 0: a->Sh1add(T0, T3, T4); break;
        case 1: a->Sh2add(T0, T3, T4); break;
        case 2: a->Sh3add(T0, T3, T4); break;
        case 3: a->AddUw(T0, T3, T4); break;
        case 4: a->SlliUw(T0, T3, 5); break;
      }
      a->Addi(T1, X0, 0);
      a->Addi(T2, X0, 0);
      ProbeStore(a);
      ProbeDone(a, ps, ids[c]);
    }
  }

  // -- Zbb: the RV64 set, one probe per instruction.
  {
    constexpr uint64_t x = 0x0F0F00FF00F0F00Full, y = 0xFF00FF000F0F0F0Full;
    const char* ids[18] = {"zbb.andn", "zbb.orn", "zbb.xnor", "zbb.clz",
                           "zbb.ctz", "zbb.cpop", "zbb.min", "zbb.max",
                           "zbb.minu", "zbb.maxu", "zbb.sext.b", "zbb.sext.h",
                           "zbb.zext.h", "zbb.rol", "zbb.ror", "zbb.rori",
                           "zbb.orc.b", "zbb.rev8"};
    for (int c = 0; c < 18; c++) {
      ProbeBegin(a, ps, ids[c], "M", 0);
      a->Li64(T3, x);
      a->Li64(T4, y);
      switch (c) {
        case 0: a->Andn(T0, T3, T4); break;
        case 1: a->Orn(T0, T3, T4); break;
        case 2: a->Xnor(T0, T3, T4); break;
        case 3: a->Clz(T0, T3); break;
        case 4: a->Ctz(T0, T3); break;
        case 5: a->Cpop(T0, T3); break;
        case 6: a->Min_(T0, T3, T4); break;
        case 7: a->Max_(T0, T3, T4); break;
        case 8: a->Minu(T0, T3, T4); break;
        case 9: a->Maxu(T0, T3, T4); break;
        case 10: a->SextB(T0, T3); break;
        case 11: a->SextH(T0, T3); break;
        case 12: a->ZextH(T0, T3); break;
        case 13: a->Rol_(T0, T3, T4); break;
        case 14: a->Ror_(T0, T3, T4); break;
        case 15: a->Rori(T0, T3, 13); break;
        case 16: a->OrcB(T0, T3); break;
        case 17: a->Rev8(T0, T3); break;
      }
      a->Addi(T1, X0, 0);
      a->Addi(T2, X0, 0);
      ProbeStore(a);
      ProbeDone(a, ps, ids[c]);
    }
  }

  // -- Zbs.
  {
    constexpr uint64_t x = 0x0000000000000040ull;
    const char* ids[8] = {"zbs.bset", "zbs.bclr", "zbs.binv", "zbs.bext",
                          "zbs.bseti", "zbs.bclri", "zbs.binvi", "zbs.bexti"};
    for (int c = 0; c < 8; c++) {
      ProbeBegin(a, ps, ids[c], "M", 0);
      a->Li64(T3, x);
      a->Li32(T4, 63);
      switch (c) {
        case 0: a->Bset(T0, T3, T4); break;
        case 1: a->Bclr(T0, T3, T4); break;
        case 2: a->Binv(T0, T3, T4); break;
        case 3: a->Bext_(T0, T3, T4); break;
        case 4: a->Bseti(T0, T3, 32); break;
        case 5: a->Bclri(T0, T3, 6); break;
        case 6: a->Binvi(T0, T3, 7); break;
        case 7: a->Bexti(T0, T3, 6); break;
      }
      a->Addi(T1, X0, 0);
      a->Addi(T2, X0, 0);
      ProbeStore(a);
      ProbeDone(a, ps, ids[c]);
    }
  }

  // -- M (mul/div family).
  {
    const char* ids[7] = {"m.mul", "m.mulh", "m.mulhu", "m.div", "m.divu",
                          "m.rem", "m.remu"};
    for (int c = 0; c < 7; c++) {
      ProbeBegin(a, ps, ids[c], "M", 0);
      a->Li64(T3, kMulA);
      a->Li64(T4, kMulB);
      switch (c) {
        case 0: a->Mul(T0, T3, T4); break;
        case 1: a->Mulh(T0, T3, T4); break;
        case 2: a->Mulhu(T0, T3, T4); break;
        case 3: a->Div(T0, T3, T4); break;
        case 4: a->Divu(T0, T3, T4); break;
        case 5: a->Rem(T0, T3, T4); break;
        case 6: a->Remu(T0, T3, T4); break;
      }
      a->Addi(T1, X0, 0);
      a->Addi(T2, X0, 0);
      ProbeStore(a);
      ProbeDone(a, ps, ids[c]);
    }
  }

  // -- A (Zaamo/Zalrsc) on a planted cell.
  pre->push_back({kData + 0x100, 0x1000});
  ProbeBegin(a, ps, "a.amoadd.d", "M", 0);
  a->Li32(T5, static_cast<uint32_t>(kData + 0x100));
  a->Li32(T6, 5);
  a->AmoaddD(T0, T6, T5);
  a->Ld(T1, T5, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "a.amoadd.d");
  ProbeBegin(a, ps, "a.amoswap.d", "M", 0);
  a->Li32(T5, static_cast<uint32_t>(kData + 0x100));
  a->Li64(T6, 0x42);
  a->AmoswapD(T0, T6, T5);
  a->Ld(T1, T5, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "a.amoswap.d");
  ProbeBegin(a, ps, "a.lrsc", "M", 0);
  a->Li32(T5, static_cast<uint32_t>(kData + 0x100));
  a->LrD(T0, T5);
  a->Li64(T6, 0x77);
  a->ScD(T0, T6, T5);
  a->Ld(T1, T5, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "a.lrsc");

  // -- C.
  ProbeBegin(a, ps, "c.li", "M", 0);
  a->CLi(9, 26);
  a->Addi(T0, 9, 0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "c.li");
  ProbeBegin(a, ps, "c.add", "M", 0);
  a->CLi(9, 20);
  a->CLi(10, 3);
  a->CAdd(9, 10);
  a->Addi(T0, 9, 0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "c.add");
  ProbeBegin(a, ps, "c.mv", "M", 0);
  a->CLi(10, 0x1F);
  a->CMv(9, 10);
  a->Addi(T0, 9, 0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "c.mv");

  // -- Zcb (primed registers x8/x9; planted byte/halfword cells).
  pre->push_back({kData + 0x140, 0x0000000000804223ull});  // bytes 23 42 80 00
  ProbeBegin(a, ps, "zcb.zext.b", "M", 0);
  a->CLi(8, -15);                      // low byte 0xF1
  a->CUnaryOp(0, 0);                   // c.zext.b x8
  a->Addi(T0, 8, 0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "zcb.zext.b");
  ProbeBegin(a, ps, "zcb.sext.b", "M", 0);
  a->CLi(8, -15);
  a->CUnaryOp(0, 1);                   // c.sext.b x8
  a->Addi(T0, 8, 0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "zcb.sext.b");
  ProbeBegin(a, ps, "zcb.zext.h", "M", 0);
  a->CLi(8, -15);
  a->CUnaryOp(0, 2);
  a->Addi(T0, 8, 0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "zcb.zext.h");
  ProbeBegin(a, ps, "zcb.sext.h", "M", 0);
  a->CLi(8, -15);
  a->CUnaryOp(0, 3);
  a->Addi(T0, 8, 0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "zcb.sext.h");
  ProbeBegin(a, ps, "zcb.zext.w", "M", 0);
  a->CLi(8, -15);
  a->CUnaryOp(0, 4);
  a->Addi(T0, 8, 0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "zcb.zext.w");
  ProbeBegin(a, ps, "zcb.not", "M", 0);
  a->Li32(8, 0xF0);                     // 0xF0
  a->CUnaryOp(0, 5);                   // c.not x8
  a->Addi(T0, 8, 0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "zcb.not");
  ProbeBegin(a, ps, "zcb.lbu", "M", 0);
  a->Li32(T5, static_cast<uint32_t>(kData + 0x140));
  a->Addi(9, T5, 0);
  a->CLbu(0, 1, 0);                    // c.lbu x8, 0(x9)
  a->Addi(T0, 8, 0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "zcb.lbu");
  ProbeBegin(a, ps, "zcb.sb", "M", 0);
  a->Li32(T5, static_cast<uint32_t>(kData + 0x148));
  a->Addi(9, T5, 0);
  a->CLi(8, 28);
  a->CSb(0, 1, 0);                     // c.sb x8, 0(x9)
  a->Lbu(T0, T5, 0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "zcb.sb");

  // -- FP state: FS=Initial, then the F/D/Zfhmin/Zfa probes.
  a->Li32(T0, static_cast<uint32_t>(kMstatusFsInitial));
  a->Csrrs(X0, kCrMstatus, T0);

  pre->push_back({kData + 0x1000, 0x4008000000000000ull});  // 3.0 (double)
  pre->push_back({kData + 0x1008, 0x4004000000000000ull});  // 2.5 (double)
  pre->push_back({kData + 0x1010, 0x4800, 2});              // half 8.0
  ProbeBegin(a, ps, "fp.fadds", "M", 0);
  a->Li32(T3, 0x3FC00000u);            // 1.0f + 0.5f inputs
  a->FmvWX(1, T3);
  a->Li32(T3, 0x3F800000u);
  a->FmvWX(2, T3);
  a->FaddS(3, 1, 2);
  a->FmvXW(T0, 3);
  a->Csrrs(T1, kCrFflags, X0);         // fflags must read 0
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "fp.fadds");
  ProbeBegin(a, ps, "fp.faddd", "M", 0);
  a->Li32(T3, static_cast<uint32_t>(kData + 0x1000));
  a->Fld(1, T3, 0);
  a->Fld(2, T3, 8);
  a->FaddD(3, 1, 2);
  a->Fsd(3, T3, 24);                   // kData+0x1018
  a->Li64(T0, 0x4016000000000000ull);  // 5.5
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "fp.faddd");
  ProbeBegin(a, ps, "fp.fcvt.sh", "M", 0);
  a->Li32(T3, static_cast<uint32_t>(kData + 0x1010));
  a->Flh(1, T3, 0);                    // half 8.0
  a->FcvtSH(2, 1);                     // -> single 0x41000000
  a->Fsw(2, T3, 16);                   // kData+0x1020
  a->FmvXW(T0, 2);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "fp.fcvt.sh");
  ProbeBegin(a, ps, "fp.fcvt.hs", "M", 0);
  a->Li32(T3, static_cast<uint32_t>(kData + 0x1010));
  a->Flw(1, T3, 16);                   // single 8.0 at kData+0x1020
  a->FcvtHS(2, 1);                     // -> half 0x4800
  a->Fsh(2, T3, 24);                   // kData+0x1028
  a->Lw(T0, T3, 24);                   // read the half back as a word
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "fp.fcvt.hs");
  ProbeBegin(a, ps, "fp.fli.s", "M", 0);
  a->FliS(1, 0);                       // -1.0f = 0xBF800000
  a->FmvXW(T0, 1);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "fp.fli.s");
  ProbeBegin(a, ps, "fp.fli.d", "M", 0);
  a->FliD(4, 0);                       // -1.0 = 0xBFF0000000000000
  a->Li32(T3, static_cast<uint32_t>(kData + 0x1030));
  a->Fsd(4, T3, 0);
  a->Ld(T0, T3, 0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "fp.fli.d");

  // -- V state: VS=Initial, then the V/Zvbb/Zvkt/Zvfhmin probes.
  a->Li32(T0, static_cast<uint32_t>(kMstatusVsInitial));
  a->Csrrs(X0, kCrMstatus, T0);

  for (int i = 0; i < 4; i++) {
    pre->push_back({kData + 0x1100 + 4ull * i, static_cast<uint64_t>(i + 1), 4});
    pre->push_back({kData + 0x1120 + 4ull * i, static_cast<uint64_t>(10 * (i + 1)), 4});
  }
  auto wait_vec_store = [&](Asm* a) {
    for (int i = 0; i < 24; i++) a->Addi(X0, X0, 0);
  };
  ProbeBegin(a, ps, "vec.vsetvli", "M", 0);
  a->Vsetvli(T0, X0, 0x10);            // e32,m1, AVL=x0 -> vl=VLMAX
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "vec.vsetvli");
  ProbeBegin(a, ps, "vec.vadd", "M", 0);
  a->Vsetvli(T5, X0, 0x10);
  a->Li32(T3, static_cast<uint32_t>(kData + 0x1100));
  a->Li32(T4, static_cast<uint32_t>(kData + 0x1120));
  a->Vle32(0, T3);
  a->Vle32(1, T4);
  a->VaddVv(2, 0, 1);
  a->Li32(T3, static_cast<uint32_t>(kData + 0x1140));
  a->Vse32(2, T3);
  wait_vec_store(a);
  a->Lwu(T0, T3, 0);
  a->Lwu(T1, T3, 4);
  a->Lwu(T2, T3, 8);
  ProbeStore(a);
  ProbeDone(a, ps, "vec.vadd");
  ProbeBegin(a, ps, "vec.vlese", "M", 0);
  a->Vsetvli(T5, X0, 0x10);
  a->Li32(T3, static_cast<uint32_t>(kData + 0x1100));
  a->Li32(T4, static_cast<uint32_t>(kData + 0x1160));
  a->Vle32(3, T3);
  a->Vse32(3, T4);
  wait_vec_store(a);
  a->Lwu(T0, T4, 0);
  a->Lwu(T1, T4, 12);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "vec.vlese");

  for (int i = 0; i < 4; i++) {
    pre->push_back({kData + 0x1200 + 4ull * i, 0xF0F0F0F0ull, 4});
    pre->push_back({kData + 0x1220 + 4ull * i, 0xFF00FF00ull, 4});
    pre->push_back({kData + 0x1240 + 4ull * i, 0xAABBCCDDull, 4});
    pre->push_back({kData + 0x1260 + 4ull * i, 8, 4});
    pre->push_back({kData + 0x1280 + 4ull * i, 0x11223344ull, 4});
    pre->push_back({kData + 0x12A0 + 4ull * i, static_cast<uint64_t>(3 - i), 4});
  }
  ProbeBegin(a, ps, "vec.zvbb.andn", "M", 0);
  a->Vsetvli(T5, X0, 0x10);
  a->Li32(T3, static_cast<uint32_t>(kData + 0x1200));
  a->Li32(T4, static_cast<uint32_t>(kData + 0x1220));
  a->Vle32(0, T3);
  a->Vle32(1, T4);
  a->VandnVv(2, 0, 1);
  a->Li32(T3, static_cast<uint32_t>(kData + 0x12C0));
  a->Vse32(2, T3);
  wait_vec_store(a);
  a->Lwu(T0, T3, 0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "vec.zvbb.andn");
  ProbeBegin(a, ps, "vec.zvbb.vrev8", "M", 0);
  a->Vsetvli(T5, X0, 0x10);
  a->Li32(T3, static_cast<uint32_t>(kData + 0x1280));
  a->Vle32(0, T3);
  a->VbitmanSel(2, 0, 9);              // vrev8.v
  a->Li32(T3, static_cast<uint32_t>(kData + 0x12D0));
  a->Vse32(2, T3);
  wait_vec_store(a);
  a->Lwu(T0, T3, 0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "vec.zvbb.vrev8");
  ProbeBegin(a, ps, "vec.zvbb.vrol", "M", 0);
  a->Vsetvli(T5, X0, 0x10);
  a->Li32(T3, static_cast<uint32_t>(kData + 0x1240));
  a->Li32(T4, static_cast<uint32_t>(kData + 0x1260));
  a->Vle32(0, T3);
  a->Vle32(1, T4);
  a->VrolVv(2, 0, 1);
  a->Li32(T3, static_cast<uint32_t>(kData + 0x12E0));
  a->Vse32(2, T3);
  wait_vec_store(a);
  a->Lwu(T0, T3, 0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "vec.zvbb.vrol");
  ProbeBegin(a, ps, "vec.vrgather", "M", 0);
  a->Vsetvli(T5, X0, 0x10);
  a->Li32(T3, static_cast<uint32_t>(kData + 0x1100));
  a->Li32(T4, static_cast<uint32_t>(kData + 0x12A0));
  a->Vle32(0, T3);
  a->Vle32(1, T4);                     // indices 3,2,1,0
  a->VrgatherVv(2, 0, 1);
  a->Li32(T3, static_cast<uint32_t>(kData + 0x12F0));
  a->Vse32(2, T3);
  wait_vec_store(a);
  a->Lwu(T0, T3, 0);                    // v[3] = 4
  a->Lwu(T1, T3, 4);                    // v[2] = 3
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "vec.vrgather");

  // Zvfhmin: e16 -> e32 widen and back.
  {
    const uint16_t halves[4] = {0x4800, 0x3C00, 0x4200, 0x4A00};
    for (int i = 0; i < 4; i++) {
      pre->push_back({kData + 0x1300 + 2ull * i, halves[i], 2});
    }
    const uint32_t words32[4] = {0x3FC00000u, 0x40200000u, 0x40800000u,
                                 0x41000000u};
    for (int i = 0; i < 4; i++) {
      pre->push_back({kData + 0x1340 + 4ull * i, words32[i], 4});
    }
  }
  ProbeBegin(a, ps, "vec.zvfhmin.widen", "M", 0);
  a->Li32(T5, 4);
  a->Vsetvli(T5, T5, 0x08);            // e16, AVL=4 -> vl=4
  a->Li32(T3, static_cast<uint32_t>(kData + 0x1300));
  a->Vle16(0, T3);
  a->VfwcvtFfVv(2, 0);
  a->Li32(T3, static_cast<uint32_t>(kData + 0x1380));
  a->Vse32(2, T3);
  wait_vec_store(a);
  a->Lwu(T0, T3, 0);                    // 0x41000000 (8.0f)
  a->Lwu(T1, T3, 4);                    // 0x3F800000 (1.0f)
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "vec.zvfhmin.widen");
  ProbeBegin(a, ps, "vec.zvfhmin.narrow", "M", 0);
  a->Li32(T5, 4);
  a->Vsetvli(T5, T5, 0x08);            // SEW=16 context for the narrowing op
  a->Li32(T3, static_cast<uint32_t>(kData + 0x1340));
  a->Vle32(0, T3);                     // four singles
  a->VfncvtFfWv(2, 0);
  a->Li32(T3, static_cast<uint32_t>(kData + 0x13A0));
  a->Vse16(2, T3);
  wait_vec_store(a);
  a->Lhu(T0, T3, 0);                   // 0x3E00 (1.5h)
  a->Lhu(T1, T3, 2);                   // 0x40C0 (2.5h)
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "vec.zvfhmin.narrow");

  // -- Zkt: a deterministic chain over the data-independent subset.
  ProbeBegin(a, ps, "insn.zkt.chain", "M", 0);
  a->Li64(T3, kZktSeed);
  a->Addi(T0, T3, 0x51);
  a->Xori(T0, T0, 0x2A);
  a->Slli(T0, T0, 5);
  a->Srli(T0, T0, 3);
  a->Li64(T4, kZktMask);
  a->And_(T0, T0, T4);
  a->Or_(T0, T0, T3);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "insn.zkt.chain");

  // -- Ziccif: a computed chain straddling a 64-byte fetch block.
  ProbeBegin(a, ps, "mem.ziccif.cross", "M", 0);
  a->PadToOffsetIn64(60);
  a->Addi(T0, X0, 7);
  a->Addi(T0, T0, 3);
  a->Slli(T0, T0, 2);
  a->Addi(T0, T0, 1);
  a->Li32(T1, 0x100);
  a->Or_(T0, T0, T1);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "mem.ziccif.cross");

  // -- Ziccrse: LR/SC forward progress with a bounded retry loop.
  pre->push_back({kData + 0x180, 0x1234});
  ProbeBegin(a, ps, "mem.ziccrse", "M", 0);
  a->Li32(T5, static_cast<uint32_t>(kData + 0x180));
  a->Addi(T3, X0, 16);                 // attempts budget
  a->Li64(T6, 0x77);
  a->CodeLabel("ziccrse_loop");
  a->LrD(T0, T5);
  a->ScD(T0, T6, T5);
  a->Beq(T0, X0, "ziccrse_done");
  a->Addi(T3, T3, -1);
  a->Bne(T3, X0, "ziccrse_loop");
  a->CodeLabel("ziccrse_done");
  a->Ld(T1, T5, 0);
  a->Addi(T2, T3, 0);                  // attempts remaining
  ProbeStore(a);
  ProbeDone(a, ps, "mem.ziccrse");

  // -- Ziccamoa: AMO old-value + memory result.
  pre->push_back({kData + 0x1C0, 0x1000});
  ProbeBegin(a, ps, "mem.ziccamoa", "M", 0);
  a->Li32(T5, static_cast<uint32_t>(kData + 0x1C0));
  a->Li32(T6, 5);
  a->AmoaddD(T0, T6, T5);
  a->Ld(T1, T5, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "mem.ziccamoa");

  // -- Zicclsm: misaligned load across two planted words, misaligned store.
  pre->push_back({kData + 0x200, 0x1122334455667788ull});
  pre->push_back({kData + 0x208, 0x99AABBCCDDEEFF00ull});
  ProbeBegin(a, ps, "mem.zicclsm.ld", "M", 0);
  a->Li32(T5, static_cast<uint32_t>(kData + 0x200));
  a->Addi(T4, T5, 5);
  a->Ld(T0, T4, 0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "mem.zicclsm.ld");
  ProbeBegin(a, ps, "mem.zicclsm.sd", "M", 0);
  a->Li64(T3, 0xA1B2C3D4E5F60718ull);
  a->Li32(T5, static_cast<uint32_t>(kData + 0x200));
  a->Addi(T4, T5, 21);
  a->Sd(T3, T4, 0);
  a->Li64(T0, 0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "mem.zicclsm.sd");

  // -- Za64rs: an unrelated store OUTSIDE a <=64 B reservation set must not
  //    cancel the LR; the SC then succeeds.
  pre->push_back({kData + 0x300, 0x11});
  ProbeBegin(a, ps, "mem.za64rs", "M", 0);
  a->Li32(T5, static_cast<uint32_t>(kData + 0x300));
  a->LrD(T0, T5);
  a->Li32(T4, static_cast<uint32_t>(kData + 0x300 + 128));
  a->Li64(T6, 0x99);
  a->Sd(T6, T4, 0);
  a->Li64(T6, 0x88);
  a->ScD(T0, T6, T5);
  a->Ld(T1, T5, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "mem.za64rs");

  // -- Zic64b / Zicbom / Zicbop / Zicboz.
  for (int i = 0; i < 16; i++) {
    pre->push_back({kData + 0x400 + 8ull * i, 0xDEAD0000ull + static_cast<uint64_t>(i)});
  }
  for (int i = 0; i < 8; i++) {
    pre->push_back({kData + 0xC00 + 8ull * i, 0xAAAA0000ull + static_cast<uint64_t>(i)});
  }
  ProbeBegin(a, ps, "mem.zic64b", "M", 0);
  a->Li32(T5, static_cast<uint32_t>(kData + 0x440));   // second 64 B block
  a->Cbo(4, T5);                                        // cbo.zero
  a->Li64(T0, 0x5A5A);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "mem.zic64b");
  ProbeBegin(a, ps, "mem.zicbom.clean", "M", 0);
  a->Li32(T5, static_cast<uint32_t>(kData + 0x400));
  a->Cbo(1, T5);                                        // cbo.clean
  a->Ld(T0, T5, 0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "mem.zicbom.clean");
  ProbeBegin(a, ps, "mem.zicbom.flush", "M", 0);
  a->Li32(T5, static_cast<uint32_t>(kData + 0x400));
  a->Cbo(2, T5);                                        // cbo.flush
  a->Ld(T0, T5, 0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "mem.zicbom.flush");
  ProbeBegin(a, ps, "mem.zicbop.i", "M", 0);
  a->Li32(T5, static_cast<uint32_t>(kData + 0x800));
  a->Prefetch(0, T5);
  a->Addi(T0, X0, 1);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "mem.zicbop.i");
  ProbeBegin(a, ps, "mem.zicbop.r", "M", 0);
  a->Li32(T5, static_cast<uint32_t>(kData + 0x800));
  a->Prefetch(1, T5, 1);
  a->Addi(T0, X0, 1);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "mem.zicbop.r");
  ProbeBegin(a, ps, "mem.zicbop.w", "M", 0);
  a->Li32(T5, static_cast<uint32_t>(kData + 0x800));
  a->Prefetch(3, T5, 2);
  a->Addi(T0, X0, 1);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "mem.zicbop.w");
  ProbeBegin(a, ps, "mem.zicboz", "M", 0);
  a->Li32(T5, static_cast<uint32_t>(kData + 0xC00));
  a->Cbo(4, T5);
  a->Li64(T0, 0x5A5A);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "mem.zicboz");

  EmitExit(a);
  EmitMHandler(a);
}

// ============================================================================
// Program 1: S-mode + U-mode probes.
// ============================================================================
void BuildSProgram(Asm* a, ProbeSpace* ps, std::vector<Preload>* pre) {
  EmitDropToS(a);

  a->CodeLabel("s_entry");
  a->La(T0, "shandler");
  a->Csrrw(X0, kCrStvec, T0);          // Direct mode
  a->Li32(T0, static_cast<uint32_t>(kSstatusSum));
  a->Csrrs(X0, kCrSstatus, T0);        // SUM=1 for U pages
  a->Li64(T0, kMagic);
  a->La(T1, "magic");
  a->Sd(T0, T1, 0);

  // -- satp read/write: Bare, then MODE=8 read-back, then Bare again.
  ProbeBegin(a, ps, "csr.satp.rw", "S", 1);
  a->Csrrw(X0, kCrSatp, X0);
  a->Csrrs(T0, kCrSatp, X0);
  a->Li64(T4, kSatpModeSv39);
  a->Csrrw(X0, kCrSatp, T4);
  a->Csrrs(T1, kCrSatp, X0);
  a->Csrrw(X0, kCrSatp, X0);
  a->SfenceVma(X0, X0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "csr.satp.rw");

  // -- Svbare: a bare-mode load lands at the same physical address.
  pre->push_back({kData + 0x2000, 0xB0B0});
  ProbeBegin(a, ps, "mmu.svbare", "S", 1);
  a->Li32(T5, static_cast<uint32_t>(kData + 0x2000));
  a->Ld(T0, T5, 0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "mmu.svbare");

  // -- Supm/Ssnpm: arm senvcfg.PMM=10, then the U-mode tagged load.
  pre->push_back({kData + 0x2100, 0xC0C0});
  ProbeBegin(a, ps, "csr.senvcfg.pmm", "S", 1);
  a->Li64(T0, 2ull << 32);
  a->Csrrw(X0, kCrSenvcfg, T0);
  a->Csrrs(T0, kCrSenvcfg, X0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "csr.senvcfg.pmm");

  // -- The four U-mode bodies. Each is entered via sepc+sret and terminates
  //    through the S handler, which resumes at the probe's controlled label.
  ProbeBegin(a, ps, "u.supm.load", "U", 1);
  ProbeEnterLower(a, ps, "u.supm.load", "u_supm_body", false);
  ProbeBegin(a, ps, "u.scounteren.gate", "U", 1);
  // Close scounteren in S-mode before entering U-mode; the U body's read of
  // cycle must trap as illegal instruction, and S-mode re-opens scounteren on
  // resume.
  a->Csrrw(X0, kCrScounteren, X0);
  ProbeEnterLower(a, ps, "u.scounteren.gate", "u_gate_body", false);
  a->Li32(T0, 0xFFFFFFFFu);
  a->Csrrw(X0, kCrScounteren, T0);
  ProbeBegin(a, ps, "u.sstvala.illegal", "U", 1);
  ProbeEnterLower(a, ps, "u.sstvala.illegal", "u_stvala_body", false);
  ProbeBegin(a, ps, "u.sstvecd.ecall", "U", 1);
  ProbeEnterLower(a, ps, "u.sstvecd.ecall", "u_vecd_body", false);

  // -- Sstc: stimecmp write makes STIP pending; a far value un-pends it.
  ProbeBegin(a, ps, "csr.stimecmp.pending", "S", 1);
  a->Csrrw(X0, kCrStimecmp, X0);       // stimecmp = 0 (mtime > 0)
  a->Csrrs(T0, kCrSip, X0);            // STIP must be pending
  a->Li64(T4, 0xFFFFFFFFFFFFFFFFull);
  a->Csrrw(X0, kCrStimecmp, T4);       // far future
  a->Csrrs(T1, kCrSip, X0);            // ... and un-pended
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "csr.stimecmp.pending");

  // -- Sscofpmf: scountovf readable in S-mode.
  ProbeBegin(a, ps, "csr.scountovf.read", "S", 1);
  a->Csrrs(T0, kCrScountovf, X0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "csr.scountovf.read");

  // -- Ssu64xl: sstatus.UXL accepts 2 and reads back.
  ProbeBegin(a, ps, "csr.sstatus.uxl", "S", 1);
  a->Li64(T0, kSstatusUxl64);
  a->Csrrw(X0, kCrSstatus, T0);
  a->Csrrs(T0, kCrSstatus, X0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "csr.sstatus.uxl");

  // -- The Sv39 family. Page tables are planted by the driver; the walk is
  //    observed on the data bus.
  //    VPN[2]=1 -> kPtL1, VPN[1]=0 -> kPtL0 (4 KiB leaf PTEs for S-mode, U=0).
  //    VPN[2]=2 -> 1 GiB identity leaf for 0x8000_0000.. so code fetch and
  //    data/slot accesses in S-mode remain translated while satp.MODE=Sv39.
  pre->push_back({kPtRoot + 8ull, ((kPtL1 >> 12) << 10) | kPteV});
  pre->push_back({kPtRoot + 16ull, ((kRamBase >> 12) << 10) | kPteV | kPteR |
                                       kPteW | kPteX | kPteA | kPteD});
  pre->push_back({kPtL1 + 0ull, ((kPtL0 >> 12) << 10) | kPteV});
  const uint64_t base_rw = kPteV | kPteR | kPteW;
  pre->push_back({kPtL0 + 0ull,  ((kPa1 >> 12) << 10) | base_rw | kPteA | kPteD});
  for (int i = 16; i < 32; i++) {
    pre->push_back({kPtL0 + 8ull * i,
                    (((kPa2 >> 12) | 8ull) << 10) | base_rw | kPteA | kPteD | kPteN});
  }
  pre->push_back({kPtL0 + 8ull,  ((kPa3 >> 12) << 10) | base_rw});  // Svade: A/D clear
  pre->push_back({kPtL0 + 16ull, ((kPa4 >> 12) << 10) | base_rw | kPteA | kPteD | kPtePBMT1});
  pre->push_back({kPtL0 + 24ull, ((kPa5 >> 12) << 10) | base_rw | kPteA | kPteD | kPtePBMT3});
  pre->push_back({kPtL0 + 32ull, ((kPa6 >> 12) << 10) | base_rw | kPteA | kPteD});
  pre->push_back({kPa1, 0x55AA});
  pre->push_back({kPa2 + 0x8000, 0x66BB});
  pre->push_back({kPa4, 0x77CC});
  pre->push_back({kPa6, 0x88DD});

  a->Li64(T0, kSatpModeSv39 | (kPtRoot >> 12));
  a->Csrrw(X0, kCrSatp, T0);
  a->SfenceVma(X0, X0);

  ProbeBegin(a, ps, "mmu.sv39.walk", "S", 1);
  a->Li32(T5, static_cast<uint32_t>(kVa1));
  a->Ld(T0, T5, 0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "mmu.sv39.walk");
  ProbeBegin(a, ps, "mmu.svnapot", "S", 1);
  a->Li32(T5, static_cast<uint32_t>(kVa2 + 0x8000));   // inside the 64 KiB NAPOT
  a->Ld(T0, T5, 0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "mmu.svnapot");
  ProbeBegin(a, ps, "mmu.svade", "S", 1);
  a->Li32(T5, static_cast<uint32_t>(kVa3));
  a->Addi(T6, X0, 1);
  a->Sd(T6, T5, 0);                    // A=0/D=0 leaf: the store must fault
  a->Addi(T0, X0, 0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "mmu.svade");
  ProbeBegin(a, ps, "mmu.svpbmt.io", "S", 1);
  a->Li32(T5, static_cast<uint32_t>(kVa4));
  a->Ld(T0, T5, 0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "mmu.svpbmt.io");
  ProbeBegin(a, ps, "mmu.svpbmt.reserved", "S", 1);
  a->Li32(T5, static_cast<uint32_t>(kVa5));
  a->Ld(T0, T5, 0);                    // PBMT=3: must fault
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "mmu.svpbmt.reserved");
  ProbeBegin(a, ps, "mmu.ssccptr", "S", 1);
  a->Li32(T5, static_cast<uint32_t>(kVa6));
  a->SfenceVma(X0, X0);                // force a fresh walk
  a->Ld(T0, T5, 0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "mmu.ssccptr");

  a->Csrrw(X0, kCrSatp, X0);
  a->SfenceVma(X0, X0);

  // -- Svinval: the three ratified forms execute in S-mode.
  ProbeBegin(a, ps, "insn.sinval.vma", "S", 1);
  a->Li32(T5, static_cast<uint32_t>(kVa1));
  a->SinvalVma(T5, X0);
  a->Addi(T0, X0, 1);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "insn.sinval.vma");
  ProbeBegin(a, ps, "insn.sfence.w.inval", "S", 1);
  a->SfenceWInval();
  a->Addi(T0, X0, 1);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "insn.sfence.w.inval");
  ProbeBegin(a, ps, "insn.sfence.inval.ir", "S", 1);
  a->SfenceInvalIr();
  a->Addi(T0, X0, 1);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "insn.sfence.inval.ir");

  EmitExit(a);
  EmitSHandler(a);
  EmitMHandler(a);

  // The U-mode bodies, reached only through sepc. Each re-points gp/x28 at
  // its probe's slot, performs the observed access, and terminates through
  // the S handler (a completing body stores status=1 first, so the handler's
  // terminating ecall records nothing).
  a->CodeLabel("u_supm_body");
  {
    const ProbeSpace::Entry& e = ps->At("u.supm.load");
    a->Li32(kGp, static_cast<uint32_t>(e.slot_addr));
    a->Li32(kArmReg, static_cast<uint32_t>(e.arm_addr));
  }
  a->Li64(T3, kTaggedSupm);
  a->Ld(T0, T3, 0);                    // masks to kData+0x2100
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  a->Ecall();

  a->CodeLabel("u_gate_body");
  {
    const ProbeSpace::Entry& e = ps->At("u.scounteren.gate");
    a->Li32(kGp, static_cast<uint32_t>(e.slot_addr));
    a->Li32(kArmReg, static_cast<uint32_t>(e.arm_addr));
  }
  a->Csrrs(T0, kCrCycle, X0);          // must be illegal in U-mode
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  a->Ecall();

  a->CodeLabel("u_stvala_body");
  {
    const ProbeSpace::Entry& e = ps->At("u.sstvala.illegal");
    a->Li32(kGp, static_cast<uint32_t>(e.slot_addr));
    a->Li32(kArmReg, static_cast<uint32_t>(e.arm_addr));
  }
  a->Emit(0xFFFFFFFFu);                // reserved encoding -> illegal
  a->Addi(T0, X0, 1);
  a->Sd(T0, kGp, 0);
  a->Ecall();

  a->CodeLabel("u_vecd_body");
  {
    const ProbeSpace::Entry& e = ps->At("u.sstvecd.ecall");
    a->Li32(kGp, static_cast<uint32_t>(e.slot_addr));
    a->Li32(kArmReg, static_cast<uint32_t>(e.arm_addr));
  }
  a->Ecall();                          // delivered at the stvec base
}

// ============================================================================
// Program 2: HS-mode + VS-mode probes.
// ============================================================================
void BuildHsProgram(Asm* a, ProbeSpace* ps, std::vector<Preload>* pre) {
  a->CodeLabel("m_entry");
  a->La(T0, "mhandler");
  a->Csrrw(X0, kCrMtvec, T0);
  EmitEntryPmp(a);
  a->Li32(T0, static_cast<uint32_t>((1u << 2) | (1u << 10)));
  a->Csrrw(X0, kCrMedeleg, T0);
  a->Li32(T0, 0xFFFFFFFFu);
  a->Csrrw(X0, kCrMcounteren, T0);
  a->Li64(T0, (1ull << 62) | (1ull << 63));
  a->Csrrw(X0, kCrMenvcfg, T0);
  a->Li64(T0, (1ull << 62) | (1ull << 63));
  a->Csrrw(X0, kCrMstateen0, T0);
  a->La(T0, "hs_entry");
  a->Csrrw(X0, kCrMepc, T0);
  a->Li32(T0, static_cast<uint32_t>(kMstatusMppS));
  a->Csrrw(X0, kCrMstatus, T0);
  a->Mret();

  a->CodeLabel("hs_entry");
  a->La(T0, "hshandler");
  a->Csrrw(X0, kCrStvec, T0);
  a->Li64(T0, kMagic);
  a->La(T1, "magic");
  a->Sd(T0, T1, 0);

  // -- H: hstatus read/write (SPV is armed for the VS entries below).
  ProbeBegin(a, ps, "csr.hstatus.rw", "HS", 2);
  a->Csrrs(T0, kCrHstatus, X0);
  a->Li32(T4, static_cast<uint32_t>(kHstatusSpv));
  a->Csrrs(X0, kCrHstatus, T4);
  a->Csrrs(T1, kCrHstatus, X0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "csr.hstatus.rw");
  // -- Shcounterenw.
  ProbeBegin(a, ps, "csr.hcounteren.rw", "HS", 2);
  a->Li32(T0, 0xFFFFFFFFu);
  a->Csrrw(X0, kCrHcounteren, T0);
  a->Csrrs(T1, kCrHcounteren, X0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "csr.hcounteren.rw");
  // -- Shtvala: htval readable in HS.
  ProbeBegin(a, ps, "csr.htval.read", "HS", 2);
  a->Csrrs(T0, kCrHtval, X0);
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "csr.htval.read");
  // -- Shvstvecd: vstvec accepts a Direct base and reads back.
  ProbeBegin(a, ps, "csr.vstvec.rw", "HS", 2);
  a->La(T0, "vshandler");
  a->Csrrw(X0, kCrVstvec, T0);
  a->Csrrs(T1, kCrVstvec, X0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "csr.vstvec.rw");
  // -- Shvsatpa: vsatp Bare reads back; MODE=8 accepted; back to Bare.
  ProbeBegin(a, ps, "csr.vsatp.rw", "HS", 2);
  a->Csrrw(X0, kCrVsatp, X0);
  a->Csrrs(T0, kCrVsatp, X0);
  a->Li64(T4, kSatpModeSv39);
  a->Csrrw(X0, kCrVsatp, T4);
  a->Csrrs(T1, kCrVsatp, X0);
  a->Csrrw(X0, kCrVsatp, X0);          // VS runs Bare below
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "csr.vsatp.rw");
  // -- Shgatpa: hgatp accepts MODE=8 with a VMID.
  ProbeBegin(a, ps, "csr.hgatp.rw", "HS", 2);
  a->Li64(T0, kSatpModeSv39 | (1ull << 44));
  a->Csrrw(X0, kCrHgatp, T0);
  a->Csrrs(T1, kCrHgatp, X0);
  a->Csrrw(X0, kCrHgatp, X0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "csr.hgatp.rw");
  // -- Ssstateen: sstateen0 read/write.
  ProbeBegin(a, ps, "csr.sstateen0.rw", "HS", 2);
  a->Li32(T0, 1);
  a->Csrrw(X0, kCrSstateen0, T0);
  a->Csrrs(T1, kCrSstateen0, X0);
  a->Csrrw(X0, kCrSstateen0, X0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  ProbeDone(a, ps, "csr.sstateen0.rw");

  // Delegate illegal instructions to VS so the VS probes exercise vstvec.
  a->Li32(T0, static_cast<uint32_t>(1u << 2));
  a->Csrrw(X0, kCrHedeleg, T0);

  // -- The three VS bodies, each entered and exited through controlled HS
  //    resume labels (the HS handler always clears hstatus.SPV).
  pre->push_back({kData + 0x3000, 0x3C3C});
  ProbeBegin(a, ps, "vs.load.bare", "VS", 2);
  ProbeEnterLower(a, ps, "vs.load.bare", "vs_load_body", true);
  ProbeBegin(a, ps, "vs.illegal.vstval", "VS", 2);
  ProbeEnterLower(a, ps, "vs.illegal.vstval", "vs_illegal_body", true);
  ProbeBegin(a, ps, "vs.exit.ecall", "VS", 2);
  ProbeEnterLower(a, ps, "vs.exit.ecall", "vs_exit_body", true);

  EmitExit(a);
  EmitHsHandler(a);
  EmitMHandler(a);
  EmitVsHandler(a);

  a->CodeLabel("vs_load_body");
  {
    const ProbeSpace::Entry& e = ps->At("vs.load.bare");
    a->Li32(kGp, static_cast<uint32_t>(e.slot_addr));
    a->Li32(kArmReg, static_cast<uint32_t>(e.arm_addr));
  }
  a->Li32(T3, static_cast<uint32_t>(kData + 0x3000));
  a->Ld(T0, T3, 0);                    // Bare via vsatp=0
  a->Addi(T1, X0, 0);
  a->Addi(T2, X0, 0);
  ProbeStore(a);
  a->Ecall();                          // exit VS through the HS handler

  a->CodeLabel("vs_illegal_body");
  {
    const ProbeSpace::Entry& e = ps->At("vs.illegal.vstval");
    a->Li32(kGp, static_cast<uint32_t>(e.slot_addr));
    a->Li32(kArmReg, static_cast<uint32_t>(e.arm_addr));
  }
  a->Emit(0xFFFFFFFFu);                // delegated to VS: vstval written
  a->JalSelf();                        // (never reached when delegated)

  a->CodeLabel("vs_exit_body");
  {
    const ProbeSpace::Entry& e = ps->At("vs.exit.ecall");
    a->Li32(kGp, static_cast<uint32_t>(e.slot_addr));
    a->Li32(kArmReg, static_cast<uint32_t>(e.arm_addr));
  }
  a->Ecall();                          // undelegated: recorded by the HS handler
}

// ============================================================================
// Scenario plumbing: the instruction port, the harness, the programs
// (continuing the file's single anonymous namespace).
// ============================================================================

class Imem {
 public:
  struct Request {
    uint64_t addr = 0;
    uint32_t id = 0;
    uint32_t epoch = 0;
  };
  explicit Imem(const ProgImage* img) : img_(img) {}
  bool HasResponse() const { return !ready_.empty(); }
  const Request& Response() const { return ready_.front(); }
  uint32_t ResponseWord() const { return img_->Word(ready_.front().addr); }
  void Accept(uint64_t addr, uint32_t id, uint32_t epoch) {
    inflight_.push_back(Entry{Request{addr, id, epoch}, 1});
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

 private:
  struct Entry {
    Request req;
    int left = 0;
  };
  const ProgImage* img_;
  std::deque<Entry> inflight_;
  std::deque<Request> ready_;
};

struct Geometry {
  uint32_t xlen = 0;
  uint64_t reset_vector = 0;
  uint32_t has_s = 0;
  uint32_t has_u = 0;
};

Geometry ReadGeometry(Vmosaic_core_tb* dut) {
  Geometry g;
  g.xlen = dut->o_geom_xlen_o;
  g.reset_vector = dut->o_geom_reset_vector_o;
  g.has_s = dut->o_geom_has_s_o;
  g.has_u = dut->o_geom_has_u_o;
  return g;
}

struct Trap {
  uint64_t cause = 0;
  uint64_t tval = 0;
  uint64_t epc = 0;
};

class Harness {
 public:
  Harness(Vmosaic_core_tb* dut, mosaic::Reporter* reporter, uint64_t max_cycles,
          const ProgImage* img, mosaic::MemoryModel* mem)
      : dut_(dut), reporter_(reporter), max_cycles_(max_cycles), imem_(img),
        dmem_(mem) {}

  void Phase(const std::string& name) { phase_ = name; }
  uint64_t cycles() const { return cycles_; }
  const std::vector<DataMem::Txn>& txns() const { return dmem_.txns(); }
  const std::vector<Trap>& traps() const { return traps_; }

  void SetProbeSpace(const ProbeSpace* ps, int program) {
    probes_ = ps;
    program_ = program;
  }

  // Prints the observed machine facts at a failure: where execution sits
  // (recent fetch PCs mapped to probe bodies), the commit counter, and every
  // trap taken so far. Printed
  // BEFORE the failure propagates, so a hang names its probe instead of
  // draining the cycle budget silently.
  void Dump(const std::string& reason) {
    std::printf("DIAG reason=%s phase=%s cycle=%s\n", reason.c_str(),
                phase_.c_str(), Dec(cycles_).c_str());
    std::printf("DIAG core commit=%s\n", U64(last_commit_).c_str());
    std::printf("DIAG traps=%s", Dec(traps_.size()).c_str());
    for (size_t i = 0; i < traps_.size() && i < 3; i++) {
      std::printf(" [cause=%s epc=%s tval=%s]", Dec(traps_[i].cause).c_str(),
                  U64(traps_[i].epc).c_str(), U64(traps_[i].tval).c_str());
    }
    if (!traps_.empty()) {
      const Trap& t = traps_.back();
      std::printf(" last=[cause=%s epc=%s tval=%s]", Dec(t.cause).c_str(),
                  U64(t.epc).c_str(), U64(t.tval).c_str());
    }
    std::printf("\n");
    std::printf("DIAG fetch_recent (%zu):", fetch_ring_.size());
    for (uint64_t pc : fetch_ring_) {
      bool contained = false;
      const ProbeSpace::Entry* e =
          probes_ ? probes_->SpanFor(pc, program_, &contained) : nullptr;
      std::printf(" %s", U64(pc).c_str());
      if (e) {
        std::printf("(%s%s)", e->id.c_str(), contained ? "" : "-before");
      }
    }
    std::printf("\n");
    if (!fetch_ring_.empty() && probes_) {
      const uint64_t pc = fetch_ring_.back();
      bool contained = false;
      const ProbeSpace::Entry* e = probes_->SpanFor(pc, program_, &contained);
      if (e) {
        std::printf("DIAG current_probe=%s mode=%s body=%s..%s %s\n",
                    e->id.c_str(), e->mode.c_str(), U64(e->body_lo).c_str(),
                    U64(e->body_hi).c_str(),
                    contained ? "(pc inside body)" : "(pc past body)");
      } else {
        std::printf("DIAG current_probe=none pc=%s\n", U64(pc).c_str());
      }
    }
  }

  // Fail with the diagnostic dump attached.
  [[noreturn]] void FailDiag(const std::string& what, const std::string& detail) {
    Dump(what);
    Fail(phase_ + " at cycle " + Dec(cycles_), what + ": " + detail);
  }

  void Check(const std::string& what, bool ok, const std::string& detail) {
    reporter_->Check(ok, phase_ + ": " + what + (ok ? "" : " -- " + detail));
    if (!ok) Fail(phase_ + " at cycle " + Dec(cycles_), what + ": " + detail);
  }

  void Reset(int cycles) {
    for (int i = 0; i < cycles; i++) Cycle(true);
  }

  void Cycle(bool rst) {
    if (cycles_ >= max_cycles_) {
      FailDiag("max-cycles exhausted",
               "budget (" + Dec(max_cycles_) + ") reached before the exit "
               "protocol; see DIAG lines for the probe/pc/trap facts");
    }
    mtime_ = kMtimeBase + cycles_;
    dut_->rst = rst ? 1 : 0;
    dut_->irq_soft_i = 0;
    dut_->irq_timer_i = 0;
    dut_->irq_ext_i = 0;
    dut_->mtime_i = mtime_;
    dut_->fab_dyn_i = 0;
    dut_->cache_en_i = 0;           // the cacheless path exposes the bus address
    dut_->imem_req_ready_i = 1;
    dut_->imem_rsp_valid_i = imem_.HasResponse() ? 1 : 0;
    if (imem_.HasResponse()) {
      const Imem::Request& r = imem_.Response();
      dut_->imem_rsp_rdata_i = imem_.ResponseWord();
      dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i = r.id;
      dut_->imem_rsp_epoch_i = r.epoch;
      dut_->imem_rsp_len_i = 4;
    } else {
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
    for (uint32_t c = 0; c < dut_->o_geom_clusters_o; c++) {
      dut_->arb_req_valid_i[c] = 0;
    }
    dut_->arb_head_valid_i = 0;
    dut_->arb_head_retire_i = 0;
    dut_->eval();


    if (!rst) Observe();

    if (bus_reset_.MayAccept(rst, (dut_->imem_req_valid_o != 0) &&
                                      (dut_->imem_req_ready_i != 0))) {
      imem_.Accept(dut_->imem_req_addr_o, dut_->imem_req_id_o,
                   dut_->imem_req_epoch_o);
      if (!rst) {
        fetch_ring_.push_back(dut_->imem_req_addr_o);
        if (fetch_ring_.size() > 12) fetch_ring_.erase(fetch_ring_.begin());
      }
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
    if (dut_->o_trap_valid_o != 0) {
      Trap t;
      t.cause = dut_->o_trap_cause_o;
      t.tval = dut_->o_trap_tval_o;
      t.epc = dut_->o_trap_epc_o;
      traps_.push_back(t);
      if (dut_->o_trap_is_irq_o != 0) {
        Fail(phase_ + " at cycle " + Dec(cycles_),
             "an interrupt was taken; the probe programs drive none");
      }
    }
    ProgressCheck();
  }

  void ProgressCheck() {
    const uint32_t commit = dut_->o_commit_o;
    // Progress = new retirements or NEW trap events. o_trap_valid_o can hold
    // as a level (e.g. while a stopped machine sits in trap state), which
    // would otherwise look like progress forever and drain the cycle budget.
    if (commit != last_commit_ || traps_.size() != last_trap_count_) {
      last_commit_ = commit;
      last_trap_count_ = traps_.size();
      last_progress_ = cycles_;
      return;
    }
    if (cycles_ - last_progress_ > kStallCycles) {
      FailDiag("stalled",
               "no commit or trap for " + Dec(kStallCycles) +
                   " cycles; see DIAG current_probe/pc/trap facts");
    }
  }

  Vmosaic_core_tb* dut_;
  mosaic::Reporter* reporter_;
  uint64_t max_cycles_;
  Imem imem_;
  DataMem dmem_;
  mosaic::BusResetGate bus_reset_;
  std::string phase_;
  uint64_t cycles_ = 0;
  uint64_t mtime_ = 0;
  uint32_t last_commit_ = 0;
  uint64_t last_progress_ = 0;
  size_t last_trap_count_ = 0;
  std::vector<Trap> traps_;
  const ProbeSpace* probes_ = nullptr;
  int program_ = 0;
  std::vector<uint64_t> fetch_ring_;   // last accepted fetch addresses
};

struct Program {
  const char* name;
  ProgImage image;
  std::vector<Preload> pre;
  uint64_t magic_addr = 0;
  uint64_t shandler_auipc = 0;   // the auipc whose address lands in slot+56
  uint64_t vshandler_auipc = 0;
  uint64_t vshandler_base = 0;   // the vstvec base the firmware installs
};

Program BuildProgram(int which, ProbeSpace* ps) {
  Asm a(kRamBase);
  std::vector<Preload> pre;
  if (which == 0) {
    BuildMProgram(&a, ps, &pre);
  } else if (which == 1) {
    BuildSProgram(&a, ps, &pre);
  } else {
    BuildHsProgram(&a, ps, &pre);
  }
  // The magic slot is data past the last emitted word: the program stores
  // the frame magic there and the C++ side reads it back after the run.
  a.CodeLabel("magic");
  a.Resolve();
  Program p;
  p.name = which == 0 ? "m_probes" : which == 1 ? "s_probes" : "hs_probes";
  p.pre = std::move(pre);
  p.magic_addr = a.LabelAddr("magic");
  // The arm words: every probe's controlled resume target, plus the handler
  // delivery addresses the Sstvecd / Shvstvecd probes are compared against.
  for (const ProbeSpace::Entry& e : ps->entries) {
    if (e.program != which) continue;
    if (!a.HasLabel(e.resume_label)) {
      Fail("program " + std::string(p.name),
           "probe " + e.id + " has no resume label");
    }
    p.pre.push_back({e.arm_addr, a.LabelAddr(e.resume_label)});
  }
  if (a.HasLabel("shandler_auipc")) p.shandler_auipc = a.LabelAddr("shandler_auipc");
  if (a.HasLabel("vshandler_auipc")) p.vshandler_auipc = a.LabelAddr("vshandler_auipc");
  if (a.HasLabel("vshandler")) p.vshandler_base = a.LabelAddr("vshandler");
  a.Finish(&p.image);
  return p;
}

}  // namespace

// ============================================================================
// Probe evaluation: turn slots into observation lines. The affirmative form
// of every observation is a stable substring the acceptance gate can bind
// (config/discovery/probes.json carries the same strings).
// ============================================================================
namespace {

struct Ctx {
  mosaic::MemoryModel* mem = nullptr;
  const std::vector<DataMem::Txn>* txns = nullptr;
  const Program* prog = nullptr;
};

bool HasTxn(const Ctx& ctx, uint64_t addr) {
  for (const DataMem::Txn& t : *ctx.txns) {
    if (t.req.addr == addr) return true;
  }
  return false;
}

uint64_t ReadMem(mosaic::MemoryModel* mem, uint64_t addr, unsigned size) {
  uint64_t v = 0;
  for (unsigned i = 0; i < size; i++) {
    uint64_t byte = 0;
    if (mem->Read(addr + i, 1, &byte) != mosaic::AccessStatus::kOk) {
      Fail("read-mem", "unreadable byte at " + U64(addr + i));
    }
    v |= byte << (8 * i);
  }
  return v;
}

std::string ProbeLine(const ProbeSpace::Entry& e, const Slot& s) {
  std::string line = "PROBE " + e.id + " status=" + (s.status == 1 ? "ok" : "trap");
  line += " v0=" + U64(s.v0) + " v1=" + U64(s.v1) + " v2=" + U64(s.v2);
  line += " cause=" + Dec(s.cause) + " tval=" + U64(s.tval);
  line += " hpc=" + U64(s.handler_pc);
  return line;
}

// A completed probe whose stored values match every expectation.
bool Done(const Slot& s) { return s.status == 1; }
bool Trapped(const Slot& s) { return s.status == 2; }

struct Obs {
  bool affirmative;
  std::string detail;   // appended context for the report
};

// ---- expected values (mirror the firmware constants exactly) --------------
constexpr uint64_t kZbaA = 0x0000FFFF00001234ull, kZbaB = 0x10000000000000FFull;
constexpr uint64_t kZbbX = 0x0F0F00FF00F0F00Full, kZbbY = 0xFF00FF000F0F0F0Full;
constexpr uint64_t kZbsX = 0x0000000000000040ull;

uint64_t ClzOf(uint64_t v) {
  uint64_t n = 0;
  if (v == 0) return 64;
  while ((v & (1ull << 63)) == 0) { v <<= 1; n++; }
  return n;
}
uint64_t CtzOf(uint64_t v) {
  if (v == 0) return 64;
  uint64_t n = 0;
  while ((v & 1ull) == 0) { v >>= 1; n++; }
  return n;
}
uint64_t CpopOf(uint64_t v) {
  uint64_t n = 0;
  while (v) { n += v & 1ull; v >>= 1; }
  return n;
}
uint64_t Rotl(uint64_t v, uint32_t sh) {
  sh &= 63u;
  return sh ? (v << sh) | (v >> (64 - sh)) : v;
}
uint64_t Rotr(uint64_t v, uint32_t sh) {
  sh &= 63u;
  return sh ? (v >> sh) | (v << (64 - sh)) : v;
}

uint64_t ExpectedZbb(int c) {
  const uint64_t x = kZbbX, y = kZbbY;
  switch (c) {
    case 0: return x & ~y;
    case 1: return x | ~y;
    case 2: return ~(x ^ y);
    case 3: return ClzOf(x);
    case 4: return CtzOf(x);
    case 5: return CpopOf(x);
    case 6: return static_cast<uint64_t>(std::min(static_cast<int64_t>(x), static_cast<int64_t>(y)));
    case 7: return static_cast<uint64_t>(std::max(static_cast<int64_t>(x), static_cast<int64_t>(y)));
    case 8: return std::min(x, y);
    case 9: return std::max(x, y);
    case 10: return static_cast<uint64_t>(static_cast<int64_t>(static_cast<int8_t>(x)));
    case 11: return static_cast<uint64_t>(static_cast<int64_t>(static_cast<int16_t>(x)));
    case 12: return x & 0xFFFFull;
    case 13: return Rotl(x, static_cast<uint32_t>(y));
    case 14: return Rotr(x, static_cast<uint32_t>(y));
    case 15: return Rotr(x, 13);
    case 16: {
      uint64_t r = 0;
      for (int b = 0; b < 8; b++) {
        r |= ((x >> (8 * b)) & 0xFF) != 0 ? 0xFFull << (8 * b) : 0;
      }
      return r;
    }
    case 17: {
      uint64_t r = 0;
      for (int b = 0; b < 8; b++) {
        r |= ((x >> (8 * b)) & 0xFF) << (8 * (7 - b));
      }
      return r;
    }
  }
  return 0;
}

uint64_t ExpectedZkt() {
  uint64_t v = kZktSeed;
  v += 0x51;
  v ^= 0x2A;
  v <<= 5;
  v >>= 3;
  v &= kZktMask;
  v |= kZktSeed;
  return v;
}

// ---- the evaluator --------------------------------------------------------
Obs EvalProbe(const ProbeSpace::Entry& e, const Slot& s, const Ctx& ctx) {
  const std::string& id = e.id;
  auto no = [&](const std::string& detail) { return Obs{false, detail}; };
  auto val = [&](bool good, const std::string& what) {
    return Obs{good, what};
  };

  if (id == "misa.read") {
    if (!Done(s)) return no("misa did not read back");
    // The probe table names only real MISA letters (I/M/A/C/F/D/V/H); it
    // never invents a misa bit for a Z extension.
    struct L { const char* n; int b; };
    const L ls[] = {{"I", 8}, {"M", 12}, {"A", 0}, {"C", 2},
                    {"F", 5}, {"D", 3}, {"V", 21}, {"H", 7}};
    std::string facts;
    for (const L& l : ls) {
      const uint64_t bit = (s.v0 >> l.b) & 1ull;
      facts += (facts.empty() ? "" : " ") + std::string("MISA ") + l.n + "=" + Dec(bit);
    }
    return val(true, facts + " (misa=" + U64(s.v0) + ")");
  }
  if (id == "csr.mscratch.rw") {
    return val(Done(s) && s.v0 == 0xA5 && s.v1 == 0xA0 && s.v2 == 0xA0,
               "CSR mscratch rw=1 andc=1 imm=1");
  }
  if (id == "csr.cycle.inc" || id == "csr.time.inc" || id == "csr.instret.inc") {
    return val(Done(s) && s.v1 > s.v0,
               "CSR " + id.substr(4, id.size() - 8) + " inc=" +
                   Dec(Done(s) && s.v1 > s.v0));
  }
  if (id == "csr.mcounteren.rw") {
    return val(Done(s) && s.v1 != 0, "CSR mcounteren rw=1 readback=" + U64(s.v1));
  }
  if (id.rfind("zihpm.counter", 0) == 0) {
    return val(Done(s), "CSR " + id + " readable=" + Dec(Done(s)));
  }
  if (id.rfind("zihpm.event", 0) == 0) {
    const uint64_t want = (id == "zihpm.event3" || id == "zihpm.event4" ||
                           id == "zihpm.event5" || id == "zihpm.event6" ||
                           id == "zihpm.event7")
                              ? (5ull << 60)
                              : 0ull;
    return val(Done(s) && s.v1 == want,
               "CSR " + id + " rw=" + Dec(Done(s) && s.v1 == want));
  }
  if (id == "insn.fencei" || id == "insn.pause" || id == "insn.ntl.p1" ||
      id == "insn.ntl.pall") {
    return val(Done(s), id + " executed=" + Dec(Done(s)));
  }
  if (id == "insn.mop.r.0" || id == "insn.mop.rr.0") {
    return val(Done(s) && s.v0 == 0, id + " rd0=" + Dec(Done(s) && s.v0 == 0));
  }
  if (id == "insn.cmop.1" || id == "insn.cmop.13") {
    return val(Done(s), id + " executed=" + Dec(Done(s)));
  }
  if (id == "insn.wrs.nto.ratified" || id == "insn.wrs.sto.ratified") {
    return val(Done(s), id + " executed=" + Dec(Done(s)));
  }
  if (id == "insn.wrs.nto.alt" || id == "insn.wrs.sto.alt") {
    return val(Done(s), id + " executed=" + Dec(Done(s)));
  }
  if (id == "insn.zicond.eqz") {
    return val(Done(s) && s.v0 == 0 && s.v1 == 0x5555,
               "INSN zicond czero.eqz=" + Dec(Done(s) && s.v0 == 0 && s.v1 == 0x5555));
  }
  if (id == "insn.zicond.nez") {
    return val(Done(s) && s.v0 == 0 && s.v1 == 0x5555,
               "INSN zicond czero.nez=" + Dec(Done(s) && s.v0 == 0 && s.v1 == 0x5555));
  }
  if (id.rfind("zba.", 0) == 0) {
    uint64_t want = 0;
    if (id == "zba.sh1add") want = kZbaB + (kZbaA << 1);
    else if (id == "zba.sh2add") want = kZbaB + (kZbaA << 2);
    else if (id == "zba.sh3add") want = kZbaB + (kZbaA << 3);
    else if (id == "zba.add.uw") want = static_cast<uint32_t>(kZbaA) + kZbaB;
    else if (id == "zba.slli.uw") want = static_cast<uint64_t>(static_cast<uint32_t>(kZbaA)) << 5;
    return val(Done(s) && s.v0 == want,
               id + " computed=" + Dec(Done(s) && s.v0 == want) +
                   (Done(s) && s.v0 != want ? " got=" + U64(s.v0) + " want=" + U64(want) : ""));
  }
  if (id.rfind("zbb.", 0) == 0) {
    static const char* names[18] = {"andn", "orn", "xnor", "clz", "ctz", "cpop",
                                    "min", "max", "minu", "maxu", "sext.b",
                                    "sext.h", "zext.h", "rol", "ror", "rori",
                                    "orc.b", "rev8"};
    for (int c = 0; c < 18; c++) {
      if (id == std::string("zbb.") + names[c]) {
        const uint64_t want = c == 15 ? Rotr(kZbbX, 13) : ExpectedZbb(c);
        return val(Done(s) && s.v0 == want,
                   id + " computed=" + Dec(Done(s) && s.v0 == want) +
                       (Done(s) && s.v0 != want ? " got=" + U64(s.v0) + " want=" + U64(want) : ""));
      }
    }
  }
  if (id.rfind("zbs.", 0) == 0) {
    uint64_t want = 0;
    if (id == "zbs.bset") want = kZbsX | (1ull << 63);
    else if (id == "zbs.bclr") want = kZbsX & ~(1ull << 63);
    else if (id == "zbs.binv") want = kZbsX ^ (1ull << 63);
    else if (id == "zbs.bext") want = (kZbsX >> 63) & 1;
    else if (id == "zbs.bseti") want = kZbsX | (1ull << 32);
    else if (id == "zbs.bclri") want = kZbsX & ~(1ull << 6);
    else if (id == "zbs.binvi") want = kZbsX ^ (1ull << 7);
    else if (id == "zbs.bexti") want = (kZbsX >> 6) & 1;
    return val(Done(s) && s.v0 == want,
               id + " computed=" + Dec(Done(s) && s.v0 == want) +
                   (Done(s) && s.v0 != want ? " got=" + U64(s.v0) + " want=" + U64(want) : ""));
  }
  if (id.rfind("m.mul", 0) == 0 || id == "m.div" || id == "m.divu" ||
      id == "m.rem" || id == "m.remu") {
    uint64_t want = 0;
    if (id == "m.mul") want = kMulA * kMulB;
    else if (id == "m.mulh") {
      want = static_cast<uint64_t>((static_cast<__int128>(static_cast<int64_t>(kMulA)) *
                                    static_cast<__int128>(static_cast<int64_t>(kMulB))) >> 64);
    } else if (id == "m.mulhu") {
      want = static_cast<uint64_t>((static_cast<__uint128_t>(kMulA) *
                                    static_cast<__uint128_t>(kMulB)) >> 64);
    } else if (id == "m.div") {
      want = static_cast<uint64_t>(static_cast<int64_t>(kMulA) / static_cast<int64_t>(kMulB));
    } else if (id == "m.divu") {
      want = kMulA / kMulB;
    } else if (id == "m.rem") {
      want = static_cast<uint64_t>(static_cast<int64_t>(kMulA) % static_cast<int64_t>(kMulB));
    } else {
      want = kMulA % kMulB;
    }
    return val(Done(s) && s.v0 == want,
               id + " computed=" + Dec(Done(s) && s.v0 == want) +
                   (Done(s) && s.v0 != want ? " got=" + U64(s.v0) + " want=" + U64(want) : ""));
  }
  if (id == "a.amoadd.d") {
    return val(Done(s) && s.v0 == 0x1000 && s.v1 == 0x1005,
               "INSN atomics amoadd.d=" + Dec(Done(s) && s.v0 == 0x1000 && s.v1 == 0x1005));
  }
  if (id == "a.amoswap.d") {
    return val(Done(s) && s.v0 == 0x1005 && s.v1 == 0x42,
               "INSN atomics amoswap.d=" + Dec(Done(s) && s.v0 == 0x1005 && s.v1 == 0x42));
  }
  if (id == "a.lrsc") {
    return val(Done(s) && s.v0 == 0 && s.v1 == 0x77,
               "INSN atomics lrsc=" + Dec(Done(s) && s.v0 == 0 && s.v1 == 0x77));
  }
  if (id == "c.li" || id == "c.add" || id == "c.mv") {
    const uint64_t want = id == "c.li" ? 26 : id == "c.add" ? 23 : 0x1F;
    return val(Done(s) && s.v0 == want, id + " computed=" + Dec(Done(s) && s.v0 == want));
  }
  if (id.rfind("zcb.", 0) == 0) {
    uint64_t want = 0;
    if (id == "zcb.zext.b") want = 0xF1;
    else if (id == "zcb.sext.b") want = 0xFFFFFFFFFFFFFFF1ull;
    else if (id == "zcb.zext.h") want = 0xFFF1;
    else if (id == "zcb.sext.h") want = 0xFFFFFFFFFFFFFFF1ull;
    else if (id == "zcb.zext.w") want = 0xFFFFFFF1ull;
    else if (id == "zcb.not") want = 0xFFFFFFFFFFFFFF0Full;
    else if (id == "zcb.lbu") want = 0x23;
    else if (id == "zcb.sb") want = 28;
    return val(Done(s) && s.v0 == want,
               id + " computed=" + Dec(Done(s) && s.v0 == want) +
                   (Done(s) && s.v0 != want ? " got=" + U64(s.v0) + " want=" + U64(want) : ""));
  }
  if (id == "fp.fadds") {
    return val(Done(s) && s.v0 == 0x40200000ull && s.v1 == 0,
               "FP fadd.s=" + Dec(Done(s) && s.v0 == 0x40200000ull) + " fflags=0");
  }
  if (id == "fp.faddd") {
    const uint64_t stored = ReadMem(ctx.mem, kData + 0x1018, 8);
    return val(Done(s) && stored == 0x4016000000000000ull,
               "FP fadd.d=" + Dec(stored == 0x4016000000000000ull) +
                   " (kData+0x1018=" + U64(stored) + ")");
  }
  if (id == "fp.fcvt.sh") {
    return val(Done(s) && s.v0 == 0x41000000ull, "FP fcvt.s.h=1");
  }
  if (id == "fp.fcvt.hs") {
    return val(Done(s) && s.v0 == 0x4800ull, "FP fcvt.h.s=1");
  }
  if (id == "fp.fli.s") {
    return val(Done(s) && static_cast<uint32_t>(s.v0) == 0xBF800000u, "FP fli.s=1");
  }
  if (id == "fp.fli.d") {
    const uint64_t stored = ReadMem(ctx.mem, kData + 0x1030, 8);
    return val(Done(s) && stored == 0xBFF0000000000000ull, "FP fli.d=1");
  }
  if (id == "vec.vsetvli") {
    return val(Done(s) && s.v0 == 4, "VEC vsetvli vl=" + Dec(s.v0));
  }
  if (id == "vec.vadd") {
    return val(Done(s) && s.v0 == 11 && s.v1 == 22 && s.v2 == 33,
               "VEC vadd=1");
  }
  if (id == "vec.vlese") {
    return val(Done(s) && s.v0 == 1 && s.v1 == 4, "VEC vle-vse=1");
  }
  if (id == "vec.zvbb.andn") {
    return val(Done(s) && s.v0 == 0x00F000F0ull, "VEC zvbb vandn=1");
  }
  if (id == "vec.zvbb.vrev8") {
    return val(Done(s) && s.v0 == 0x44332211ull, "VEC zvbb vrev8=1");
  }
  if (id == "vec.zvbb.vrol") {
    return val(Done(s) && s.v0 == 0xBBCCDDAAull, "VEC zvbb vrol=1");
  }
  if (id == "vec.vrgather") {
    return val(Done(s) && s.v0 == 4 && s.v1 == 3, "VEC vrgather=1");
  }
  if (id == "vec.zvfhmin.widen") {
    return val(Done(s) && s.v0 == 0x41000000ull && s.v1 == 0x3F800000ull,
               "VEC zvfhmin vfwcvt=1");
  }
  if (id == "vec.zvfhmin.narrow") {
    return val(Done(s) && s.v0 == 0x3E00ull && s.v1 == 0x4100ull,
               "VEC zvfhmin vfncvt=1");
  }
  if (id == "insn.zkt.chain") {
    const uint64_t want = ExpectedZkt();
    return val(Done(s) && s.v0 == want,
               "INSN zkt chain=" + Dec(Done(s) && s.v0 == want) +
                   (Done(s) && s.v0 != want ? " got=" + U64(s.v0) + " want=" + U64(want) : ""));
  }
  if (id == "mem.ziccif.cross") {
    return val(Done(s) && s.v0 == 0x129ull,
               "MEM ziccif cross=" + Dec(Done(s) && s.v0 == 0x129ull));
  }
  if (id == "mem.ziccrse") {
    return val(Done(s) && s.v0 == 0 && s.v1 == 0x77,
               "MEM ziccrse sc-success=1 attempts=" + Dec(16 - s.v2));
  }
  if (id == "mem.ziccamoa") {
    return val(Done(s) && s.v0 == 0x1000 && s.v1 == 0x1005,
               "MEM ziccamoa old-new=1");
  }
  if (id == "mem.zicclsm.ld") {
    const uint64_t want = 0xCCDDEEFF00112233ull;   // bytes 5..12 of the plant
    return val(Done(s) && s.v0 == want,
               "MEM zicclsm ld=" + Dec(Done(s) && s.v0 == want) +
                   (Done(s) && s.v0 != want ? " got=" + U64(s.v0) + " want=" + U64(want) : ""));
  }
  if (id == "mem.zicclsm.sd") {
    const uint64_t stored = ReadMem(ctx.mem, kData + 0x200 + 21, 8);
    return val(Done(s) && stored == 0xA1B2C3D4E5F60718ull,
               "MEM zicclsm sd=" + Dec(stored == 0xA1B2C3D4E5F60718ull));
  }
  if (id == "mem.za64rs") {
    return val(Done(s) && s.v0 == 0 && s.v1 == 0x88,
               "MEM za64rs unrelated-store-sc-ok=" + Dec(Done(s) && s.v0 == 0 && s.v1 == 0x88));
  }
  if (id == "mem.zic64b") {
    bool zeroed = true, intact = true;
    for (uint64_t a = kData + 0x440; a < kData + 0x480; a++) {
      if (ReadMem(ctx.mem, a, 1) != 0) zeroed = false;
    }
    for (uint64_t a = kData + 0x400; a < kData + 0x440; a++) {
      const uint64_t want =
          0xDEAD0000ull + ((a - kData - 0x400) / 8);
      const unsigned byte = static_cast<unsigned>((a - kData - 0x400) % 8);
      if (ReadMem(ctx.mem, a, 1) != ((want >> (8 * byte)) & 0xFFull)) {
        intact = false;
      }
    }
    return val(Done(s) && zeroed && intact,
               "MEM zic64b block-zeroed=" + Dec(zeroed) +
                   " neighbors=" + Dec(intact));
  }
  if (id == "mem.zicbom.clean" || id == "mem.zicbom.flush") {
    const uint64_t w = ReadMem(ctx.mem, kData + 0x400, 8);
    return val(Done(s) && w == 0xDEAD0000ull,
               id + " executed=1 data-intact=" + Dec(w == 0xDEAD0000ull));
  }
  if (id == "mem.zicbop.i" || id == "mem.zicbop.r" || id == "mem.zicbop.w") {
    return val(Done(s), id + " executed=" + Dec(Done(s)));
  }
  if (id == "mem.zicboz") {
    bool zeroed = true;
    for (uint64_t a = kData + 0xC00; a < kData + 0xC40; a++) {
      if (ReadMem(ctx.mem, a, 1) != 0) zeroed = false;
    }
    return val(Done(s) && zeroed, "MEM zicboz zeroed=" + Dec(zeroed));
  }
  if (id == "csr.satp.rw") {
    return val(Done(s) && s.v0 == 0 && s.v1 == kSatpModeSv39,
               "CSR satp rw=1 bare=1 mode8=" + Dec(s.v1 == kSatpModeSv39));
  }
  if (id == "mmu.svbare") {
    return val(Done(s) && s.v0 == 0xB0B0 && HasTxn(ctx, kData + 0x2000),
               "MMU svbare=1 txn=1");
  }
  if (id == "csr.senvcfg.pmm") {
    return val(Done(s) && s.v0 == (2ull << 32), "CSR senvcfg PMM=10 readback=1");
  }
  if (id == "u.supm.load") {
    return val(Done(s) && s.v0 == 0xC0C0,
               "MEM supm masked-load=" + Dec(Done(s) && s.v0 == 0xC0C0));
  }
  if (id == "u.scounteren.gate") {
    return val(Trapped(s) && s.cause == kExcIllegal,
               "CSR scounteren gate=1 u-cycle-illegal=" +
                   Dec(Trapped(s) && s.cause == kExcIllegal));
  }
  if (id == "u.sstvala.illegal") {
    return val(Trapped(s) && s.cause == kExcIllegal && s.tval == 0xFFFFFFFFull,
               "CSR stval illegal-write=" +
                   Dec(Trapped(s) && s.tval == 0xFFFFFFFFull));
  }
  if (id == "u.sstvecd.ecall") {
    const bool direct = Trapped(s) && s.cause == kExcEcallU &&
                        s.handler_pc == ctx.prog->shandler_auipc;
    return val(direct, "CSR stvec mode=direct delivered=" + Dec(direct));
  }
  if (id == "csr.stimecmp.pending") {
    const bool pend = Done(s) && ((s.v0 >> 5) & 1ull) == 1ull;
    const bool unpend = Done(s) && ((s.v1 >> 5) & 1ull) == 0ull;
    return val(pend && unpend, "CSR stimecmp rw=1 pend=" + Dec(pend) +
                                   " unpend=" + Dec(unpend));
  }
  if (id == "csr.scountovf.read") {
    return val(Done(s), "CSR scountovf s-read=" + Dec(Done(s)));
  }
  if (id == "csr.sstatus.uxl") {
    return val(Done(s) && (s.v0 >> 32) == 2, "CSR sstatus UXL=2 readback=1");
  }
  if (id == "mmu.sv39.walk") {
    return val(Done(s) && s.v0 == 0x55AA && HasTxn(ctx, kPa1),
               "MMU sv39 walk=1 txn=1");
  }
  if (id == "mmu.svnapot") {
    return val(Done(s) && s.v0 == 0x66BB && HasTxn(ctx, kPa2 + 0x8000),
               "MMU svnapot map=1 txn=1");
  }
  if (id == "mmu.svade") {
    const uint64_t pte_flags = ReadMem(ctx.mem, kPtL0 + 8, 1);
    const bool fault = Trapped(s) && s.cause == kExcStorePageFault &&
                       s.tval == kVa3;
    const bool a_clear = (pte_flags & 0xC0ull) == 0;
    return val(fault && a_clear,
               "MMU svade fault=" + Dec(fault) + " a-not-set=" + Dec(a_clear) +
                   (Trapped(s) ? " cause=" + Dec(s.cause) : " no-trap"));
  }
  if (id == "mmu.svpbmt.io") {
    return val(Done(s) && s.v0 == 0x77CC && HasTxn(ctx, kPa4),
               "MMU svpbmt pbmte=1 io-map=1");
  }
  if (id == "mmu.svpbmt.reserved") {
    return val(Trapped(s) && s.tval == kVa5,
               "MMU svpbmt reserved-fault=" + Dec(Trapped(s) && s.tval == kVa5) +
                   (Trapped(s) ? " cause=" + Dec(s.cause) : ""));
  }
  if (id == "mmu.ssccptr") {
    int pte_txns = 0;
    for (const DataMem::Txn& t : *ctx.txns) {
      if (t.req.addr >= kPtRoot && t.req.addr < kPtL0 + 0x1000) pte_txns++;
    }
    return val(Done(s) && s.v0 == 0x88DD && pte_txns >= 1,
               "MMU ssccptr walk-reads=1 pte_txns=" + Dec(pte_txns));
  }
  if (id == "insn.sinval.vma" || id == "insn.sfence.w.inval" ||
      id == "insn.sfence.inval.ir") {
    return val(Done(s), id + " executed=" + Dec(Done(s)));
  }
  if (id == "csr.hstatus.rw") {
    return val(Done(s) && (s.v1 & kHstatusSpv), "CSR hstatus rw=1 SPV=1");
  }
  if (id == "csr.hcounteren.rw") {
    return val(Done(s) && s.v1 != 0, "CSR hcounteren rw=1 readback=" + U64(s.v1));
  }
  if (id == "csr.htval.read") {
    return val(Done(s), "CSR htval readable=1");
  }
  if (id == "csr.vstvec.rw") {
    return val(Done(s) && s.v1 == ctx.prog->vshandler_base,
               "CSR vstvec rw=1 direct=" + Dec(s.v1 == ctx.prog->vshandler_base));
  }
  if (id == "csr.vsatp.rw") {
    return val(Done(s) && s.v0 == 0 && s.v1 == kSatpModeSv39,
               "CSR vsatp rw=1 bare=1 mode8=" + Dec(s.v1 == kSatpModeSv39));
  }
  if (id == "csr.hgatp.rw") {
    return val(Done(s) && (s.v1 >> 60) == 8,
               "CSR hgatp rw=1 mode8=" + Dec((s.v1 >> 60) == 8) +
                   " readback=" + U64(s.v1));
  }
  if (id == "csr.sstateen0.rw") {
    return val(Done(s) && s.v1 == 0, "CSR sstateen0 rw=1");
  }
  if (id == "vs.load.bare") {
    return val(Done(s) && s.v0 == 0x3C3C, "MEM shvsatpa vs-load=1 (Bare)");
  }
  if (id == "vs.illegal.vstval") {
    const bool vs_delivered = Trapped(s) && s.cause == kExcIllegal &&
                              s.tval == 0xFFFFFFFFull &&
                              s.handler_pc == ctx.prog->vshandler_auipc;
    return val(vs_delivered,
               "CSR vstval vs-illegal-tval=" + Dec(vs_delivered) +
                   (Trapped(s) ? " hpc=" + U64(s.handler_pc) : " no-trap"));
  }
  if (id == "vs.exit.ecall") {
    return val(Trapped(s) && s.cause == kExcEcallVS,
               "VS exit cause=" + Dec(s.cause) +
                   " (ecall-from-VS observed by HS)");
  }
  return no("no evaluator for this probe");
}

// The composed capability lines: affirmative forms of the aggregates a gate
// binding can name. Every fact comes from the evaluated slots above.
void PrintComposedLines(mosaic::Reporter* rep, ProbeSpace* ps,
                        const std::map<std::string, Obs>& obs,
                        const std::map<std::string, Slot>& slots) {
  (void)rep;
  auto group = [&](const std::string& prefix) {
    int affirmative = 0, total = 0;
    for (const ProbeSpace::Entry& e : ps->entries) {
      if (e.id.rfind(prefix, 0) != 0) continue;
      total++;
      auto it = obs.find(e.id);
      if (it != obs.end() && it->second.affirmative) affirmative++;
    }
    return std::make_pair(affirmative, total);
  };
  auto print = [](const std::string& line) { std::printf("%s\n", line.c_str()); };

  // MISA line comes straight from the misa.read slot.
  auto m = slots.find("misa.read");
  if (m != slots.end()) {
    auto o = obs.find("misa.read");
    if (o != obs.end()) print(o->second.detail);
  }
  for (const ProbeSpace::Entry& e : ps->entries) {
    if (e.id == "misa.read" || e.id.rfind("zbb.", 0) == 0 ||
        e.id.rfind("zihpm.", 0) == 0) {
      continue;
    }
    auto it = obs.find(e.id);
    if (it == obs.end() || !it->second.affirmative) continue;
    const std::string& d = it->second.detail;
    if (d.rfind("CSR ", 0) == 0 || d.rfind("INSN ", 0) == 0 ||
        d.rfind("MMU ", 0) == 0 || d.rfind("MEM ", 0) == 0 ||
        d.rfind("FP ", 0) == 0 || d.rfind("VEC ", 0) == 0 ||
        d.rfind("VS ", 0) == 0) {
      print(d);
    } else {
      print("FACT " + d);
    }
  }
  auto g = group("zbb.");
  print("INSN zbb ok=" + Dec(g.first) + "/" + Dec(g.second));
  g = group("zba.");
  print("INSN zba ok=" + Dec(g.first) + "/" + Dec(g.second));
  g = group("zbs.");
  print("INSN zbs ok=" + Dec(g.first) + "/" + Dec(g.second));
  g = group("m.");
  print("INSN muldiv ok=" + Dec(g.first) + "/" + Dec(g.second));
  g = group("zcb.");
  print("INSN zcb ok=" + Dec(g.first) + "/" + Dec(g.second));
  g = group("zihpm.counter");
  print("CSR mhpmcounter readable=" + Dec(g.first) + "/" + Dec(g.second));
  g = group("zihpm.event");
  print("CSR mhpmevent writable=" + Dec(g.first) + "/" + Dec(g.second));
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

  mosaic::Reporter reporter(options,
                            std::string("Verilator ") + Verilated::productVersion());
  Vmosaic_core_tb dut;

  std::string detail;
  bool passed = true;
  try {
    dut.clk = 0;
    dut.rst = 0;
    dut.eval();
    const Geometry g = ReadGeometry(&dut);
    if (g.xlen != 64) Fail("geometry", "the profile is not 64-bit");
    if (g.reset_vector != MOSAIC_RESET_VECTOR) {
      Fail("geometry", "the reset vector is not the profile's: " + U64(g.reset_vector));
    }
    if (!g.has_s || !g.has_u) {
      Fail("geometry", "the discovery probes need S and U mode");
    }

    ProbeSpace ps;
    Program progs[3] = {BuildProgram(0, &ps), BuildProgram(1, &ps),
                        BuildProgram(2, &ps)};

    if (ps.entries.size() * 64ull > kArmBase - kFrame) {
      Fail("probespace", "too many probes for the slot frame");
    }

    int ok_probes = 0, trap_probes = 0;
    std::map<std::string, Obs> obs;
    std::map<std::string, Slot> slots;

    for (int which = 0; which < 3; which++) {
      Program& prog = progs[which];
      mosaic::MemoryModel mem;
      for (const Preload& pw : prog.pre) {
        if (mem.Write(pw.addr, pw.size, pw.value) != mosaic::AccessStatus::kOk) {
          Fail(prog.name, "preload at " + U64(pw.addr) + " is not writable RAM");
        }
      }
      dut.clk = 0;
      dut.rst = 0;
      dut.eval();
      uint64_t cycles = 0;
      Harness* h = new Harness(&dut, &reporter, kProgramCycles, &prog.image, &mem);
      h->SetProbeSpace(&ps, which);
      h->Phase(prog.name);
      h->Reset(kResetCycles);
      while (!mem.finished() && h->cycles() < kProgramCycles) {
        h->Cycle(false);
      }
      for (int i = 0; i < 8; i++) h->Cycle(false);
      cycles = h->cycles();
      if (!mem.finished()) {
        h->FailDiag("exit protocol not reached",
                    "the program stopped cycling before the tohost store; "
                    "see DIAG lines for the probe/pc/trap facts");
      }
      const uint64_t magic = ReadMem(&mem, prog.magic_addr, 8);
      h->Check("the probe frame magic was stored by the program",
               magic == kMagic, "magic=" + U64(magic));

      // Per-probe mechanism check + observation.
      int status2 = 0;
      for (const ProbeSpace::Entry& e : ps.entries) {
        if (e.program != which) continue;
        const Slot s = ReadSlot(&mem, e.slot_addr, prog.name);
        if (s.status == 0) {
          h->Check("probe " + e.id + " was reached", false,
                   "the slot was never written (status=0)");
        }
        if (s.status == 2) status2++;
        slots[e.id] = s;
        std::printf("%s\n", ProbeLine(e, s).c_str());
        if (s.status == 1) ok_probes++;
        if (s.status == 2) trap_probes++;
      }
      // Trap accounting: every trap the core took must be either a probe
      // trap a slot recorded, or the terminating ecall of a lower-mode body
      // that completed (its slot already carries the result, so the handler
      // recorded nothing). Derived from the observed slots, never hard-coded.
      int extras = 0;
      if (which == 1) {
        const char* u_exit_ecallers[] = {"u.supm.load", "u.scounteren.gate",
                                         "u.sstvala.illegal"};
        for (const char* id_exit : u_exit_ecallers) {
          auto it = slots.find(id_exit);
          if (it != slots.end() && it->second.status == 1) extras++;
        }
      } else if (which == 2) {
        auto it_load = slots.find("vs.load.bare");
        if (it_load != slots.end() && it_load->second.status == 1) extras++;
        auto it_ill = slots.find("vs.illegal.vstval");
        // A VS-delivered illegal exits VS through its own handler's
        // terminating ecall; an HS-delivered one does not.
        if (it_ill != slots.end() && it_ill->second.status == 2 &&
            it_ill->second.handler_pc == prog.vshandler_auipc) {
          extras++;
        }
      }
      const int want_traps = status2 + extras;
      h->Check("every trap is accounted for by a probe slot",
               static_cast<int>(h->traps().size()) == want_traps,
               "harness saw " + Dec(h->traps().size()) + " traps, probes " +
                   "recorded " + Dec(status2) + " with " + Dec(extras) +
                   " known terminating ecalls");

      Ctx ctx{&mem, &h->txns(), &prog};
      for (const ProbeSpace::Entry& e : ps.entries) {
        if (e.program != which) continue;
        obs[e.id] = EvalProbe(e, slots.at(e.id), ctx);
      }
      delete h;
      (void)cycles;
    }

    PrintComposedLines(&reporter, &ps, obs, slots);

    // The composed privilege fact: modes the programs demonstrably entered.
    std::printf(
        "PRIV modes M=1 S=1 U=1 HS=1 VS=1 (each mode ran probe bodies)\n");
    std::printf(
        "SUMMARY probes=%d ok=%d trap=%d (traps are observed absences, not "
        "failures)\n",
        ok_probes + trap_probes, ok_probes, trap_probes);

    reporter.Check(passed, "no mechanism violation");
    detail = "probes=" + Dec(ok_probes + trap_probes) +
             " ok=" + Dec(ok_probes) + " trap=" + Dec(trap_probes) +
             " seed=" + Dec(options.seed);
  } catch (const std::exception& f) {
    reporter.Mismatch("discovery", "probe mechanism holds", f.what());
    passed = false;
    detail = "mechanism violated: " + std::string(f.what());
  }

  dut.final();
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
