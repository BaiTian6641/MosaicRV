// ============================================================================
// tb_core_virtual_irq.cpp -- CASE=hypervisor.core_interrupt_boundary
// (work package I-093, profile p3, top mosaic_core_tb).
//
// The CSR unit test (hypervisor.csr_block) and the interrupt-unit test
// (hypervisor.interrupt_virtualisation) prove the register rules and the offer
// rules of the VS-level interrupt sources on their own tops. Neither runs a
// program. This driver is the integrated consumer-side proof: hand-assembled
// M/HS/VS/VU programs on the whole machine, where every VS-level source --
// software (hvip.VSSIP, cause 2), timer (vstimecmp, cause 6) and external
// (hvip.VSEIP, cause 10) -- must actually *enter VS-mode* while the program is
// running, and the delivery must be observable from the program and the core's
// own boundary, not from a port copy.
//
// --------------------------------------------------------------- what is proven
//
//   * VS delivery of all three sources, with the software-observed translated
//     cause: the VS handler reads vscause (1/5/9 -- the machine translates the
//     virtual codes 2/6/10 on VS entry, src/hypervisor.tex L456-L465) and
//     vsepc/vstval, and stores them to RAM; the driver compares the log with
//     the trap decision the core published (virtual cause, vstvec target,
//     V=1, privilege).
//   * VS frame isolation: a VS delivery writes vsepc/vscause/vstval and
//     vsstatus while the HS frame (sepc/scause/stval) keeps values the
//     program seeded before entering VS. The proof runs in M-mode after a
//     deliberate HS-level CSR access from VS (virtual instruction, cause 22,
//     medeleg[22]=0 so it lands in M): the M handler reads *both* frames and
//     stores them. Nothing assumes trap metadata is preserved -- the seeded
//     values and the translated VS cause are the assertions.
//   * HS delivery when hideleg is clear: the same VSEIP injection with
//     hideleg[10]=0 is taken in HS-mode instead (v=1 modes are less privileged
//     than HS, so sstatus.SIE does not gate it), with the *untranslated*
//     scause 0x800000000000000a, sepc naming the interrupted VS PC, hstatus.SPV
//     set, and vsstatus untouched -- the HS handler reads vsstatus back.
//   * VS SIE masking: vsstatus.SIE=0 holds a pending, HS-enabled VS interrupt
//     through a finite guard window (vsip/vsie reads stored, no trap), and the
//     vsstatus.SIE enable write is itself an arming boundary.
//   * hie masking: the same for the HS-level enable -- pending with
//     vsstatus.SIE=1 but hie clear holds through a window; the `csrw sie`
//     write that sets hie.VSSIE through the hideleg-selected alias is the
//     arming boundary the interrupt is taken at.
//   * VU lower-privilege delivery: the identical pending state that is masked
//     in VS-mode is unconditional in VU-mode (taken_in_vs = V & (VS ? SIE : 1)),
//     so an sret into VU with vsstatus.SIE still clear is interrupted at the
//     first VU boundary, and the trap frame shows vsstatus.SPP=0.
//   * M-mode never: with hvip/hie/hideleg fully armed and mstatus.MIE=1, M-mode
//     is never offered a VS-level interrupt (mideleg bits 2/6/10 are read-only
//     one; the offer needs a less-privileged mode). A guard window plus a hip
//     read-back prove it; zero traps is the assertion.
//   * manual injection versus the automatic virtual timer: hvip.VSTIP set with
//     the compare disarmed is pending (vsip read 0x20) and taken; afterwards
//     hvip still reads bit 6 -- the trap did not consume the software bit.
//     Then hvip.VSTIP cleared and vstimecmp written equal to the program-read
//     `time` is taken from the automatic source alone; hvip then reads 0 and
//     hip reads 0 once disarmed.
//   * the H/M STCE hierarchy: an HS vstimecmp access with menvcfg.STCE=0 is
//     illegal (cause 2, logged in M); an henvcfg.STCE write with
//     menvcfg.STCE=0 is ignored (read-back 0); with menvcfg.STCE=1 but
//     henvcfg.STCE=0 the armed compare is not pending; setting henvcfg.STCE
//     makes it pending (vsip reads in a masked VS window on both sides).
//   * htimedelta: positive (the program's `time` reads mtime+delta and the
//     equality arm is taken), negative (vstime below the compare disarms a
//     pending level) and wrapping (vstime = 2^64-1, pending under the
//     unsigned comparison, with hvip still zero -- the automatic source).
//   * the retirement boundary: each arming CSR write (a `csrw sie` that sets
//     the hie bit, a `csrw vsip` self-injection, a `csrw vstimecmp` equality
//     arm, a vsstatus.SIE enable) retires at a boundary that holds every
//     younger lane: exactly the arming instruction retires in its cycle, the
//     trap names the instruction behind it, nothing retires between the
//     arming and the trap, and the nonpending twin -- the same program with
//     one immediate changed -- retires the instruction behind it later, with
//     a resident younger entry at the boundary. Both halves of the core's
//     lane-1 predicate are exercised: the pending-gate half (a CSR write at
//     head with a VS bit already pending) by the enable boundaries, the
//     becomes-pending-at-this-edge half (hvip write, vstimecmp arm) by the
//     injection and timer boundaries.
//
// ------------------------------------------------------------------ how it runs
//
// One hand-assembled program per scenario, from the reset vector, through a
// fresh reset and a fresh memory model, exactly like tb_sstc_cofpmf.cpp. Every
// stimulus is architectural: the platform interrupt lines are held low for the
// whole run (every source here is created inside the machine by the CSR writes
// the program executes), and `mtime_i` is a driver input frozen at kMtime, so
// the timer equality `vstime == vstimecmp` is a state the case sits in rather
// than a race. Both VS-stage roots are Bare, so VS code runs untranslated and
// the only thing under test is the interrupt machinery; one unlocked TOR PMP
// entry over RAM permits VS fetches and stores.
//
// The multi-stage scenarios move between M and VS through the two transitions
// the ISA gives software: MRET with MPP/MPV into VS, and a deliberate
// HS-level CSR access from VS (virtual instruction, cause 22, taken in M
// because medeleg[22] is zero) back to M. The M handler is a marker router
// (the stage selector travels in a preserved register), so every stage's
// behaviour is program-visible and finite. Handlers write real CSR values into
// RAM -- {cause, epc, tval, vsstatus} per trap -- and every architectural
// value the checks name is either such a store, a value the retirement stream
// published (CSR read-backs, store addresses), or the core's own trap-decision
// ports. No check reads a DUT-internal signal as its oracle.
//
// ------------------------------------------------------- where the facts come from
//
//   * the translated causes 1/5/9 and the virtual causes 2/6/10 are the ISA's;
//   * the pending predicate for the automatic source is the specification's,
//     `henvcfg.STCE && menvcfg.STCE && (vstime >= vstimecmp)` with vstime the
//     driver's frozen mtime plus htimedelta, checked against *software reads*
//     (vsip in VS) and against the taken trap, never against a DUT port;
//   * expected epc/vsepc values are PCs this file assembled;
//   * the boundary facts (which lane retired where, what the trap named) come
//     from the core's own retire event stream and trap ports.
//
// ---------------------------------------------------------------- the mutants
//
// The shipping build defines none of these. Each control is built from a
// deleted build directory with exactly one -D and must exit 1 with a named
// first failure; the runner is tools/run_virtual_irq_controls.py.
//
//   MOSAIC_INTERRUPT_MUTANT_HV_NO_HIE        hip no longer needs hie
//   MOSAIC_INTERRUPT_MUTANT_HV_NO_HIDELEG    hideleg stops picking the gate
//   MOSAIC_INTERRUPT_MUTANT_HV_NO_VS_SIE     vsstatus.SIE stops masking
//   MOSAIC_INTERRUPT_MUTANT_HV_IN_M          M-mode may be offered VS bits
//   MOSAIC_INTERRUPT_MUTANT_IRQ_OUTSIDE_BOUNDARY  offers ignore the boundary
//   MOSAIC_CSR_MUTANT_VSCAUSE_NO_TRANSLATE   vscause keeps 2/6/10
//   MOSAIC_CSR_MUTANT_VSTIMECMP_SIGNED_COMPARE    signed wrap compare
//   MOSAIC_CSR_MUTANT_VSTIMECMP_IGNORE_OFFSET     htimedelta ignored
//   MOSAIC_CSR_MUTANT_VSTIMECMP_IGNORE_HGATE      henvcfg.STCE ignored
//   MOSAIC_CSR_MUTANT_VSTIMECMP_MANUAL_CLOBBER    hvip.VSTIP stops ORing in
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
#include "memory_model.h"
#include "mosaic_platform.h"
#include "sim_common.h"

using mosaic::AccessStatus;
using mosaic::MemoryModel;

namespace {

// ---------------------------------------------------------------------------
// Parameters of the run
// ---------------------------------------------------------------------------
constexpr int kResetCycles = 8;
// Each scenario is a few hundred instructions with one divide (~65 cycles) and
// at most five traps; the budget is reached only if the machine stops making
// progress, which the stall guard names instead.
constexpr uint64_t kRunCycles = 400000;
constexpr uint64_t kStallCycles = 60000;
// The drain after the exit store: with the cache disabled the TOHOST store
// reaches the memory model directly, so a short drain is enough.
constexpr int kDrainCycles = 64;

// The platform time this driver applies, frozen for the whole run. `vstime`
// (what `time` reads at V=1 and what the virtual compare consumes) is then a
// function of the program's own htimedelta/vstimecmp writes alone, which makes
// the equality arm exactly testable.
constexpr uint64_t kMtime = 4096;

// ---------------------------------------------------------------------------
// Physical layout. Every segment is 4-byte spaced and well inside RAM.
// ---------------------------------------------------------------------------
constexpr uint64_t kRamBase = MOSAIC_RAM_BASE;
constexpr uint64_t kRamEnd = kRamBase + MOSAIC_RAM_SIZE;

constexpr uint64_t kProgM = kRamBase + 0x0000;    // M-mode boot
constexpr uint64_t kMStages = kRamBase + 0x1000;
constexpr uint64_t kMStageStride = 0x100;
constexpr uint64_t kMHandler = kRamBase + 0x2000;
constexpr uint64_t kVsHandler = kRamBase + 0x2400;
constexpr uint64_t kHsHandler = kRamBase + 0x2800;
constexpr uint64_t kProgHS = kRamBase + 0x3000;
constexpr uint64_t kVsBase = kRamBase + 0x4000;
constexpr uint64_t kVuBody = kRamBase + 0x6000;
constexpr uint64_t kVsResume = kRamBase + 0x7000;
constexpr uint64_t kResAddr = kRamBase + 0x10000;
constexpr uint64_t kLogAddr = kRamBase + 0x11000;
constexpr int kLogMax = 12;
constexpr int kResMax = 16;

// Values the isolation scenario seeds into the HS frame before entering VS.
constexpr uint64_t kSeedEpc = 0x00ABCDEF00ull;
constexpr uint64_t kSeedCause = 0x1234ull;
constexpr uint64_t kSeedTval = 0x5678ull;

// ---------------------------------------------------------------------------
// CSR numbers and field positions (the ISA's, not the profile's)
// ---------------------------------------------------------------------------
constexpr uint32_t CSR_SSTATUS = 0x100, CSR_SIE = 0x104, CSR_STVEC = 0x105,
                   CSR_SEPC = 0x141, CSR_SCAUSE = 0x142, CSR_STVAL = 0x143,
                   CSR_VSSTATUS = 0x200, CSR_VSTVEC = 0x205,
                   CSR_VSEPC = 0x241, CSR_VSCAUSE = 0x242,
                   CSR_SIP = 0x144, CSR_STIMECMP = 0x14D, CSR_VSTIMECMP = 0x24D,
                   CSR_MSTATUS = 0x300, CSR_MEDELEG = 0x302,
                   CSR_MIE = 0x304, CSR_MTVEC = 0x305,
                   CSR_MCOUNTEREN = 0x306, CSR_MENVCFG = 0x30A,
                   CSR_MEPC = 0x341, CSR_MCAUSE = 0x342, CSR_MTVAL = 0x343,
                   CSR_MIP = 0x344,
                   CSR_MSTATEEN0 = 0x30C,
                   CSR_HSTATUS = 0x600,
                   CSR_HIDELEG = 0x603, CSR_HIE = 0x604,
                   CSR_HTIMEDELTA = 0x605, CSR_HCOUNTEREN = 0x606,
                   CSR_HENVCFG = 0x60A, CSR_HIP = 0x644, CSR_HVIP = 0x645,
                   CSR_TIME = 0xC01;

constexpr uint64_t BIT_SIE = 1ull << 1;       // sstatus/vsstatus.SIE, sie bit 1
constexpr uint64_t BIT_SPIE = 1ull << 5;
constexpr uint64_t BIT_SPP = 1ull << 8;
constexpr uint64_t BIT_MIE_M = 1ull << 3;     // mstatus.MIE
constexpr uint64_t BIT_MPP_S = 1ull << 11;    // mstatus.MPP = S
constexpr uint64_t BIT_MPP_M = 3ull << 11;    // mstatus.MPP = M
constexpr uint64_t BIT_MPV = 1ull << 39;      // mstatus.MPV
constexpr uint64_t BIT_HSTATUS_SPV = 1ull << 7;
constexpr uint64_t BIT_VSSIP = 1ull << 2;     // hvip/hie/hideleg/hip positions
constexpr uint64_t BIT_VSTIP = 1ull << 6;
constexpr uint64_t BIT_VSEIP = 1ull << 10;
constexpr uint64_t BIT_VSSSIP = 1ull << 1;    // vsip/vsie (supervisor) positions
constexpr uint64_t BIT_VSTIP_S = 1ull << 5;
constexpr uint64_t BIT_VSEIP_S = 1ull << 9;
constexpr uint64_t BIT_STCE = 1ull << 63;     // menvcfg/henvcfg.STCE
constexpr uint64_t BIT_MCOUNTEREN_TM = 1ull << 1;
constexpr uint64_t BIT_STATEEN_ENVCFG = 1ull << 62;  // mstateen0.ENVCFG

constexpr uint64_t kHidelegAll = BIT_VSSIP | BIT_VSTIP | BIT_VSEIP;
constexpr uint64_t kVsStatusFields = 0x1FF;    // SIE/SPIE/SPP within vsstatus
constexpr uint64_t kDisarmValue = (1ull << 63) - 1;  // above any frozen vstime

// Interrupt causes. The core publishes the *virtual* code (2/6/10) on the trap
// decision; the machine writes the translated code (1/5/9) into vscause.
constexpr uint64_t kCauseIrq = 1ull << 63;
constexpr uint64_t kTrapVssi = kCauseIrq | 2;
constexpr uint64_t kTrapVsti = kCauseIrq | 6;
constexpr uint64_t kTrapVsei = kCauseIrq | 10;
constexpr uint64_t kVsCauseSsi = kCauseIrq | 1;
constexpr uint64_t kVsCauseSti = kCauseIrq | 5;
constexpr uint64_t kVsCauseSei = kCauseIrq | 9;
constexpr uint64_t kCauseIllegal = 2;    // HS vstimecmp access with STCE off
constexpr uint64_t kCauseVirtual = 22;   // HS-level CSR access from VS

// The VS-status value a VS trap entry leaves, per the mode trapped from:
// SIE <- 0, SPIE <- old SIE, SPP <- old privilege[0].
constexpr uint64_t kVsStatusAfterTrapVs = BIT_SPIE | BIT_SPP;  // from VS, SIE was 1
constexpr uint64_t kVsStatusAfterTrapVu = 0;                   // from VU, SIE was 0

struct Failure {
  std::string what;
};

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw Failure{where + ": " + detail};
}

std::string Dec(uint64_t value) { return std::to_string(value); }
std::string U64(uint64_t value) { return mosaic::Hex(value); }

// ---------------------------------------------------------------------------
// A very small assembler, the same linear emitter the sibling core cases use
// ---------------------------------------------------------------------------
class Asm {
 public:
  explicit Asm(uint64_t base) : base_(base) {}

  uint64_t pc() const { return base_ + 4ull * words_.size(); }
  const std::vector<uint32_t>& words() const { return words_; }
  void Mark(const std::string& label) { labels_[label] = pc(); }
  uint64_t Label(const std::string& name) const {
    auto it = labels_.find(name);
    if (it == labels_.end()) Fail("assembler", "undefined label " + name);
    return it->second;
  }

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

  void Emit(uint32_t w) { words_.push_back(w); }
  void Nop() { Addi(0, 0, 0); }
  void Nops(int n) { for (int i = 0; i < n; i++) Nop(); }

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
  // A 64-bit divide: one operation in flight, ~65 cycles, so this is the long
  // latency instruction that keeps younger instructions resident and ready at
  // the arming boundary.
  void Div(uint32_t rd, uint32_t rs1, uint32_t rs2) {
    Emit(R(0x01, rs2, rs1, 4, rd, 0x33));
  }
  void Jalr(uint32_t rd, uint32_t rs1, int32_t imm) {
    Emit(I(imm, rs1, 0, rd, 0x67));
  }
  void JalSelf() { Emit(0x0000006fu); }
  void PatchBne(size_t index, uint32_t rs1, uint32_t rs2) {
    const int64_t offset = static_cast<int64_t>(pc() - (base_ + 4ull * index));
    if (offset < -4096 || offset > 4094 || (offset & 1))
      Fail("assembler", "branch target out of range");
    const uint32_t u = static_cast<uint32_t>(offset);
    words_.at(index) = ((u >> 12) & 1u) << 31 | ((u >> 5) & 0x3fu) << 25 |
                      rs2 << 20 | rs1 << 15 | 1u << 12 |
                      ((u >> 1) & 0xfu) << 8 | ((u >> 11) & 1u) << 7 | 0x63u;
  }
  void Mret() { Emit(0x30200073u); }
  void Sret() { Emit(0x10200073u); }

  void Csrrw(uint32_t rd, uint32_t csr, uint32_t rs1) {
    Emit(I(static_cast<int32_t>(csr), rs1, 1, rd, 0x73));
  }
  void Csrrs(uint32_t rd, uint32_t csr, uint32_t rs1) {
    Emit(I(static_cast<int32_t>(csr), rs1, 2, rd, 0x73));
  }
  void Csrrc(uint32_t rd, uint32_t csr, uint32_t rs1) {
    Emit(I(static_cast<int32_t>(csr), rs1, 3, rd, 0x73));
  }
  // The write-only forms a program uses to arm and disarm state. csrrs/csrrc
  // write only when rs1 != x0, which is what makes `csrr` a read.
  void Csrw(uint32_t csr, uint32_t rs1) { Csrrw(0, csr, rs1); }
  void Csrs(uint32_t csr, uint32_t rs1) { Csrrs(0, csr, rs1); }
  void Csrc(uint32_t csr, uint32_t rs1) { Csrrc(0, csr, rs1); }
  void Csrr(uint32_t rd, uint32_t csr) { Csrrs(rd, csr, 0); }

  // `li rd, value` for any 64-bit constant. x31 is scratch inside Li and must
  // not carry a live value across a Li in the same code path.
  void Li(uint32_t rd, uint64_t value) {
    if (value <= 0x7FFull) {
      Addi(rd, 0, static_cast<int32_t>(value));
      return;
    }
    if (value <= 0xFFFFFFFFull) {
      Li32(rd, static_cast<uint32_t>(value));
      return;
    }
    Li32(rd, static_cast<uint32_t>(value >> 32));
    Slli(rd, rd, 32);
    Li32(31, static_cast<uint32_t>(value & 0xFFFFFFFFull));
    Add(rd, rd, 31);
  }

  // 1 << bit for bit >= 32.
  void LiBit(uint32_t rd, uint32_t bit) {
    Addi(rd, 0, 1);
    Slli(rd, rd, bit);
  }

 private:
  void Li32(uint32_t rd, uint32_t v) {
    const uint32_t hi = (v + 0x800u) >> 12;
    const int32_t lo = static_cast<int32_t>(v & 0xFFFu) - ((v & 0x800u) ? 0x1000 : 0);
    Lui(rd, hi & 0xFFFFFu);
    Addi(rd, rd, lo);
    Slli(rd, rd, 32);
    Srli(rd, rd, 32);
  }

  uint64_t base_;
  std::vector<uint32_t> words_;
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

struct ImemRsp {
  uint64_t word = 0;
  uint32_t len = 4;
  uint64_t id = 0;
  uint64_t epoch = 0;
};

class Imem {
 public:
  explicit Imem(const ProgImage* img) : img_(img) {}

  void Reset() {
    inflight_.clear();
    ready_.clear();
  }
  bool HasResponse() const { return !ready_.empty(); }
  const ImemRsp& Response() const { return ready_.front(); }

  void Accept(uint64_t addr, uint32_t id, uint32_t epoch, uint32_t size) {
    ImemRsp r;
    // The response carries as many bytes as the request named, assembled from
    // the image little-endian; the length reports the first instruction's own
    // width (this profile executes 4-byte instructions only).
    const unsigned n = 1u << (size & 7u);
    uint64_t value = 0;
    for (unsigned i = 0; i < n && i < 8; i++) {
      value |= static_cast<uint64_t>(img_->Byte(addr + i)) << (8 * i);
    }
    r.word = value;
    r.len = ((value & 3u) == 3u) ? 4 : 2;
    r.id = id;
    r.epoch = epoch;
    inflight_.push_back(Entry{r, 1});
  }
  void PopResponse() { ready_.pop_front(); }
  void Advance() {
    for (size_t i = 0; i < inflight_.size();) {
      if (--inflight_[i].left <= 0) {
        ready_.push_back(inflight_[i].rsp);
        inflight_.erase(inflight_.begin() + static_cast<long>(i));
      } else {
        ++i;
      }
    }
  }

 private:
  struct Entry {
    ImemRsp rsp;
    int left = 0;
  };
  const ProgImage* img_;
  std::deque<Entry> inflight_;
  std::deque<ImemRsp> ready_;
};

// ============================================================================
// Geometry the checks read from the DUT rather than assume
// ============================================================================
struct Geometry {
  uint32_t retire_width = 0;
  uint32_t rob_entries = 0;
  uint32_t has_s = 0;
  uint32_t has_u = 0;
  uint64_t reset_vector = 0;
};

Geometry ReadGeometry(Vmosaic_core_tb* dut) {
  Geometry g;
  g.retire_width = dut->o_geom_retire_width_o;
  g.rob_entries = dut->o_geom_rob_entries_o;
  g.has_s = dut->o_geom_has_s_o;
  g.has_u = dut->o_geom_has_u_o;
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
  uint64_t store = 0, store_addr = 0, store_data = 0;
};

struct TrapRec {
  uint64_t cause = 0, epc = 0, tval = 0, target = 0;
  bool is_irq = false;
  uint64_t cycle = 0;
  uint64_t priv = 0, v = 0;
  uint64_t mip = 0, mstatus = 0, vsstatus = 0, hstatus = 0, irq_valid = 0;
  bool retired_in_cycle = false;
};

struct SampleRec {
  uint64_t cycle = 0;
  uint64_t priv = 0, v = 0;
  uint64_t mip = 0, mstatus = 0, vsstatus = 0, hideleg = 0, hstatus = 0;
  uint64_t irq_valid = 0, trap_valid = 0, rob_occupied = 0;
};

struct RunRec {
  std::vector<RetireRec> retires;   // in observation order (cycle, then lane)
  std::vector<TrapRec> traps;
  std::vector<SampleRec> samples;   // one per cycle after reset
  std::vector<uint64_t> res;        // the result words the program stored
  std::vector<uint64_t> log;        // {cause, epc, tval, vsstatus} per trap
  uint64_t log_count = 0;
  uint64_t irq_offered_cycles = 0;
  bool finished = false;
  bool passed = false;
  uint64_t cycles = 0;
};

// ============================================================================
// The harness
// ============================================================================
class Harness {
 public:
  Harness(Vmosaic_core_tb* dut, mosaic::Reporter* reporter, uint64_t max_cycles,
          const ProgImage* img, MemoryModel* mem, const Geometry& geometry)
      : dut_(dut), reporter_(reporter), max_cycles_(max_cycles), imem_(img),
        mem_(mem), g_(geometry) {}

  void Phase(const std::string& name) { phase_ = name; }
  uint64_t cycles() const { return cycles_; }
  const std::vector<RetireRec>& retires() const { return retires_; }
  const std::vector<TrapRec>& traps() const { return traps_; }
  const std::vector<SampleRec>& samples() const { return samples_; }
  uint64_t irq_offered_cycles() const { return irq_offered_cycles_; }

  void Check(const std::string& what, bool ok, const std::string& detail) {
    reporter_->Check(ok, phase_ + ": " + what + (ok ? "" : " -- " + detail));
    if (!ok) Fail(phase_ + " at cycle " + Dec(cycles_), what + ": " + detail);
  }

  std::string State() const {
    return "head_pc=" + U64(dut_->o_dbg_head_pc_o) +
           " occupied=" + Dec(dut_->o_rob_occupied_o) +
           " retired=" + Dec(dut_->o_commit_o) + " traps=" + Dec(traps_.size()) +
           " priv=" + Dec(dut_->o_priv_o) + " v=" + Dec(dut_->o_v_o) +
           " mstatus=" + U64(dut_->o_csr_mstatus_o) +
           " mip=" + U64(dut_->o_csr_mip_o);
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
    // The caches are off: the scenarios translate nothing (both VS-stage roots
    // are Bare) and the exit store must reach the memory model directly.
    dut_->cache_en_i = 0;
    dut_->loc_llb_en_i = 0;
    dut_->loc_pf_en_i = 0;
    dut_->loc_pf_conf_thresh_i = 0;
    dut_->loc_snoop_all_i = 0;
    dut_->vec_coalesce_dis_i = 1;
    dut_->lane_quota_req_i = 0;
    dut_->lane_quota_val_i = 0;

    // The platform interrupts: none. Every interrupt this case takes is created
    // inside the machine by the CSR writes the program executes.
    dut_->irq_soft_i = 0;
    dut_->irq_timer_i = 0;
    dut_->irq_ext_i = 0;
    dut_->mtime_i = kMtime;

    dut_->imem_req_ready_i = 1;
    if (imem_.HasResponse()) {
      const ImemRsp& r = imem_.Response();
      dut_->imem_rsp_valid_i = 1;
      dut_->imem_rsp_rdata_i = r.word;
      dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i = r.id;
      dut_->imem_rsp_epoch_i = r.epoch;
      dut_->imem_rsp_len_i = r.len;
    } else {
      dut_->imem_rsp_valid_i = 0;
      dut_->imem_rsp_rdata_i = 0;
      dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i = 0;
      dut_->imem_rsp_epoch_i = 0;
      dut_->imem_rsp_len_i = 0;
    }

    dut_->dmem_req_ready_i = 1;
    dut_->dmem_rsp_valid_i = !dmem_ready_.empty() ? 1 : 0;
    if (!dmem_ready_.empty()) {
      dut_->dmem_rsp_rdata_i = dmem_ready_.front().rdata;
      dut_->dmem_rsp_fault_i = dmem_ready_.front().fault ? 1 : 0;
    } else {
      dut_->dmem_rsp_rdata_i = 0;
      dut_->dmem_rsp_fault_i = 0;
    }

    // The standalone PTW, TLB, redirect arbiter, external-write port and
    // cache-line bridge beside the core are parked (p3 top geometry).
    dut_->ptw_xl_valid_i = 0; dut_->ptw_xl_va_i = 0; dut_->ptw_xl_kind_i = 0;
    dut_->ptw_xl_priv_i = 0; dut_->ptw_xl_mode_i = 0; dut_->ptw_xl_ppn_i = 0;
    dut_->ptw_xl_sum_i = 0; dut_->ptw_xl_mxr_i = 0; dut_->ptw_xl_cancel_i = 0;
    dut_->ptw_xl_rsp_ready_i = 1;
    dut_->ptw_mem_req_ready_i = 1; dut_->ptw_mem_rsp_valid_i = 0;
    dut_->ptw_mem_rsp_rdata_i = 0; dut_->ptw_mem_rsp_fault_i = 0;
    dut_->tlb_xl_valid_i = 0; dut_->tlb_xl_va_i = 0; dut_->tlb_xl_kind_i = 0;
    dut_->tlb_xl_priv_i = 0; dut_->tlb_xl_mode_i = 0; dut_->tlb_xl_ppn_i = 0;
    dut_->tlb_xl_asid_i = 0; dut_->tlb_xl_sum_i = 0; dut_->tlb_xl_mxr_i = 0;
    dut_->tlb_xl_cancel_i = 0; dut_->tlb_xl_rsp_ready_i = 1;
    dut_->tlb_sfence_valid_i = 0; dut_->tlb_sfence_va_i = 0;
    dut_->tlb_sfence_has_va_i = 0; dut_->tlb_sfence_asid_i = 0;
    dut_->tlb_sfence_has_asid_i = 0; dut_->tlb_satp_write_i = 0;
    dut_->tlb_mem_req_ready_i = 1; dut_->tlb_mem_rsp_valid_i = 0;
    dut_->tlb_mem_rsp_rdata_i = 0; dut_->tlb_mem_rsp_fault_i = 0;
    for (uint32_t c = 0; c < dut_->o_geom_clusters_o; c++) {
      dut_->arb_req_valid_i[c] = 0;
    }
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
    dut_->cb_mem_req_ready_i = 1;
    dut_->cb_mem_rsp_valid_i = 0;
    dut_->cb_mem_rsp_rdata_i = 0;
    dut_->cb_mem_rsp_fault_i = 0;
    dut_->cb_dbg_index_i = 0;

    dut_->eval();
    if (!rst) Observe();

    const bool imem_accept = bus_reset_.MayAccept(
        rst, (dut_->imem_req_valid_o != 0) && (dut_->imem_req_ready_i != 0));
    const bool dmem_accept = bus_reset_.MayAccept(
        rst, (dut_->dmem_req_valid_o != 0) && (dut_->dmem_req_ready_i != 0));
    const bool imem_pop = bus_reset_.MayDeliver(rst) &&
                          (dut_->imem_rsp_valid_i != 0) &&
                          (dut_->imem_rsp_ready_o != 0);
    const bool dmem_pop = bus_reset_.MayDeliver(rst) &&
                          (dut_->dmem_rsp_valid_i != 0) &&
                          (dut_->dmem_rsp_ready_o != 0);
    const uint64_t imem_addr = dut_->imem_req_addr_o;
    const uint64_t imem_id = dut_->imem_req_id_o;
    const uint64_t imem_epoch = dut_->imem_req_epoch_o;
    const uint32_t imem_size = static_cast<uint32_t>(dut_->imem_req_size_o);
    const uint64_t dmem_addr = dut_->dmem_req_addr_o;
    const uint64_t dmem_wdata = dut_->dmem_req_wdata_o;
    const bool dmem_we = dut_->dmem_req_we_o != 0;
    const uint32_t dmem_wstrb = static_cast<uint32_t>(dut_->dmem_req_wstrb_o);

    dut_->clk = 0;
    dut_->eval();
    dut_->clk = 1;
    dut_->eval();
    dut_->clk = 0;
    dut_->eval();
    ++cycles_;

    if (imem_pop) imem_.PopResponse();
    if (dmem_pop) dmem_ready_.pop_front();
    if (imem_accept) imem_.Accept(imem_addr, imem_id, imem_epoch, imem_size);
    if (dmem_accept) {
      Rsp r;
      if (dmem_we) {
        r.fault = !MemWrite8(dmem_addr, dmem_wdata, dmem_wstrb);
        r.rdata = 0;
      } else {
        r.fault = !MemRead8(dmem_addr, &r.rdata);
        if (r.fault) r.rdata = 0;
      }
      dmem_ready_.push_back(r);
    }
    imem_.Advance();
  }

 private:
  struct Rsp {
    uint64_t rdata = 0;
    bool fault = false;
  };

  bool MemRead8(uint64_t addr, uint64_t* out) {
    uint64_t value = 0;
    for (unsigned i = 0; i < 8; i++) {
      uint64_t byte = 0;
      if (mem_->Read(addr + i, 1, &byte) != AccessStatus::kOk) return false;
      value |= (byte & 0xffull) << (8 * i);
    }
    *out = value;
    return true;
  }
  bool MemWrite8(uint64_t addr, uint64_t value, uint32_t wstrb) {
    uint64_t window = 0;
    if (!MemRead8(addr, &window)) return false;
    for (unsigned i = 0; i < 8; i++) {
      if (((wstrb >> i) & 1u) != 0u) {
        window = (window & ~(UINT64_C(0xff) << (8 * i))) |
                 (((value >> (8 * i)) & 0xffull) << (8 * i));
      }
    }
    return mem_->Write(addr, 8, window) == AccessStatus::kOk;
  }

  void Observe() {
    SampleRec s;
    s.cycle = cycles_;
    s.priv = dut_->o_priv_o;
    s.v = dut_->o_v_o;
    s.mip = dut_->o_csr_mip_o;
    s.mstatus = dut_->o_csr_mstatus_o;
    s.vsstatus = dut_->o_vsstatus_o;
    s.hideleg = dut_->o_hideleg_o;
    s.hstatus = dut_->o_hstatus_o;
    s.irq_valid = dut_->o_irq_valid_o;
    s.trap_valid = dut_->o_trap_valid_o;
    s.rob_occupied = dut_->o_rob_occupied_o;
    samples_.push_back(s);
    if (dut_->o_irq_valid_o != 0) irq_offered_cycles_++;

    // Standing invariants, checked every cycle rather than at the end.
    Check("the retire counter equals the retirement events published",
          dut_->o_commit_o == retires_.size(),
          "counter=" + Dec(dut_->o_commit_o) +
              " events=" + Dec(retires_.size()));
    Check("no spurious WFI wake", dut_->o_spurious_wake_o == 0,
          "spurious=" + Dec(dut_->o_spurious_wake_o));
    Check("every exception payload was matched to its slot's generation",
          dut_->o_exc_gen_mismatch_o == 0,
          "mismatches=" + Dec(dut_->o_exc_gen_mismatch_o));

    // The retirement stream. Lane order is program order. An interrupt is not
    // an instruction: a trap decision holds every retirement lane.
    const uint32_t mask =
        (g_.retire_width >= 32) ? 0xFFFFFFFFu : ((1u << g_.retire_width) - 1u);
    const uint32_t got = static_cast<uint32_t>(dut_->ev_valid_o) & mask;
    Check("an interrupt boundary holds every retirement lane",
          !(dut_->o_trap_valid_o != 0 && dut_->o_trap_is_irq_o != 0) || got == 0,
          "ev_valid=" + Dec(got));
    for (uint32_t lane = 0; lane < g_.retire_width && lane < 32; lane++) {
      if ((got & (1u << lane)) == 0) continue;
      if (mosaic::PackedField(dut_->ev_trap_o, lane, 1) != 0) continue;
      RetireRec r;
      r.pc = PayloadLane(dut_->ev_pc_o, lane);
      r.cycle = cycles_;
      r.commit = dut_->o_commit_o;
      r.csr_we = mosaic::PackedField(dut_->ev_csr_we_o, lane, 1);
      r.csr_addr = mosaic::PackedField(dut_->ev_csr_addr_o, lane, 12);
      r.csr_value = PayloadLane(dut_->ev_csr_value_o, lane);
      r.store = mosaic::PackedField(dut_->ev_store_o, lane, 1);
      r.store_addr = PayloadLane(dut_->ev_store_addr_o, lane);
      r.store_data = PayloadLane(dut_->ev_store_data_o, lane);
      retires_.push_back(r);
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
      t.priv = dut_->o_priv_o;
      t.v = dut_->o_v_o;
      t.mip = dut_->o_csr_mip_o;
      t.mstatus = dut_->o_csr_mstatus_o;
      t.vsstatus = dut_->o_vsstatus_o;
      t.hstatus = dut_->o_hstatus_o;
      t.irq_valid = dut_->o_irq_valid_o;
      t.retired_in_cycle = !retires_.empty() && retires_.back().cycle == cycles_;
      traps_.push_back(t);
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
  MemoryModel* mem_;
  mosaic::BusResetGate bus_reset_;
  Geometry g_;
  std::string phase_;
  std::vector<RetireRec> retires_;
  std::vector<TrapRec> traps_;
  std::vector<SampleRec> samples_;
  std::deque<Rsp> dmem_ready_;
  uint64_t cycles_ = 0;
  uint64_t irq_offered_cycles_ = 0;
  uint64_t last_commit_ = 0;
  uint64_t last_alloc_ = 0;
  uint64_t last_progress_ = 0;
  friend Geometry;
};

// ---------------------------------------------------------------------------
// 64-bit memory access helpers (the model is byte-addressed)
// ---------------------------------------------------------------------------
bool MemRead8(MemoryModel* mem, uint64_t addr, uint64_t* out) {
  uint64_t value = 0;
  for (unsigned i = 0; i < 8; i++) {
    uint64_t byte = 0;
    if (mem->Read(addr + i, 1, &byte) != AccessStatus::kOk) return false;
    value |= (byte & 0xffull) << (8 * i);
  }
  *out = value;
  return true;
}

// ============================================================================
// Program emission: the pieces every scenario shares
// ============================================================================
enum class VsDisarm {
  kVsipClear,       // csrw vsip, 0   -> hvip.VSSIP (the hideleg-selected alias)
  kVstimecmpDisarm, // csrw vstimecmp, big  (the automatic source is a level)
  kSieClear,        // csrw sie, 0    -> hie bit via the alias (VSTIP cannot be
                    // cleared through vsip: hip.VSTIP is read-only there)
};

enum class MStage {
  kResumeVs4,        // mepc += 4, return into VS (MPP=S, MPV=1)
  kResumeVs4Isolate, // as above, plus reading both trap frames into RAM
  kResumeVsAt21,     // return into VS at the PC in x21
  kVsGo,             // enter VS at x21 with vsstatus <- x22 (MPP=S, MPV=1)
  kResumeHs4,        // mepc += 4, return into HS (MPP=S, MPV=0)
  kResumeMAt21,      // continue in M at the PC in x21
  kFinishHvHip,      // store hvip/hip at [x22], continue in M at x21
  kFinishHvHipTdTime,// as above plus htimedelta and `time`
  kStageCount
};

struct Program {
  Asm a{kProgM};
  std::vector<uint64_t> stage;   // kMStages + 0x40 * index, per MStage order
  uint64_t m_handler = 0, vs_handler = 0, hs_handler = 0;
};


// The exit protocol: store the pass code to TOHOST from whatever mode the
// program is in (the PMP entry covers all of RAM and both VS roots are Bare),
// then park.
void EmitExit(Asm& a) {
  a.Mark("exit");
  a.Li(5, 1);
  a.Li(6, MOSAIC_TOHOST);
  a.Sd(5, 6, 0);
  a.Mark("park");
  a.JalSelf();
}

// The M-mode boot every scenario shares: trap vector, the one unlocked TOR PMP
// entry over all of RAM (R/W/X), all global enables clear, and no delegation of
// exceptions (medeleg stays 0, so every deliberate bridge lands in M). The log
// base lives in x28; the marker router's selectors live in x20/x21/x22; traps
// preserve all of them.
void EmitBoot(Asm& a) {
  a.Li(28, kLogAddr);
  a.Csrw(CSR_MIP, 0);
  a.Csrw(CSR_MIE, 0);
  a.Csrw(CSR_MEDELEG, 0);
  a.Csrw(CSR_MSTATUS, 0);          // MIE=0, MPP=0, MPV=0
  a.Li(5, kMHandler);
  a.Csrw(CSR_MTVEC, 5);
  a.Li(5, 0x0F);                   // R|W|X, A=TOR
  a.Csrw(0x3A0, 5);
  a.Li(5, kRamEnd >> 2);
  a.Csrw(0x3B0, 5);
}


void EmitMStages(Program* p, const std::vector<MStage>& stages) {
  Asm& a = p->a;
  p->stage.assign(static_cast<size_t>(MStage::kStageCount), 0);
  for (size_t slot = 0; slot < static_cast<size_t>(MStage::kStageCount); slot++) {
    const uint64_t pc = kMStages + kMStageStride * slot;
    while (a.pc() < pc) a.Nop();
    p->stage[slot] = a.pc();
    MStage st = slot < stages.size() ? stages[slot] : MStage::kResumeVs4;
    a.Mark("m_stage_" + Dec(slot));
    switch (st) {
      case MStage::kResumeVs4:
        a.Addi(6, 6, 4);
        a.Csrw(CSR_MEPC, 6);
        a.Li(29, BIT_MPP_S | BIT_MPV);
        a.Csrw(CSR_MSTATUS, 29);
        a.Mret();
        break;
      case MStage::kResumeVs4Isolate:
        // Both trap frames, read from M (V=0): the HS frame the VS delivery
        // must not have touched, and the VS frame it must have written.
        a.Li(22, kResAddr + 16);
        a.Csrr(5, CSR_SEPC);
        a.Sd(5, 22, 0);
        a.Csrr(5, CSR_SCAUSE);
        a.Sd(5, 22, 8);
        a.Csrr(5, CSR_STVAL);
        a.Sd(5, 22, 16);
        a.Csrr(5, CSR_VSEPC);
        a.Sd(5, 22, 24);
        a.Csrr(5, CSR_VSCAUSE);
        a.Sd(5, 22, 32);
        a.Addi(6, 6, 4);
        a.Csrw(CSR_MEPC, 6);
        a.Li(29, BIT_MPP_S | BIT_MPV);
        a.Csrw(CSR_MSTATUS, 29);
        a.Mret();
        break;
      case MStage::kResumeVsAt21:
        a.Csrw(CSR_MEPC, 21);
        a.Li(29, BIT_MPP_S | BIT_MPV);
        a.Csrw(CSR_MSTATUS, 29);
        a.Mret();
        break;
      case MStage::kVsGo:
        a.Csrw(CSR_MEPC, 21);
        a.Csrw(CSR_VSSTATUS, 22);
        a.Li(29, BIT_MPP_S | BIT_MPV);
        a.Csrw(CSR_MSTATUS, 29);
        a.Mret();
        break;
      case MStage::kResumeHs4:
        a.Addi(6, 6, 4);
        a.Csrw(CSR_MEPC, 6);
        a.Li(29, BIT_MPP_S);
        a.Csrw(CSR_MSTATUS, 29);
        a.Mret();
        break;
      case MStage::kResumeMAt21:
        a.Csrw(CSR_MEPC, 21);
        a.Li(29, BIT_MPP_M);
        a.Csrw(CSR_MSTATUS, 29);
        a.Mret();
        break;
      case MStage::kFinishHvHip:
        a.Csrr(5, CSR_HVIP);
        a.Sd(5, 22, 0);
        a.Csrr(5, CSR_HIP);
        a.Sd(5, 22, 8);
        a.Csrw(CSR_MEPC, 21);
        a.Li(29, BIT_MPP_M);
        a.Csrw(CSR_MSTATUS, 29);
        a.Mret();
        break;
      case MStage::kFinishHvHipTdTime:
        a.Csrr(5, CSR_HVIP);
        a.Sd(5, 22, 0);
        a.Csrr(5, CSR_HIP);
        a.Sd(5, 22, 8);
        a.Csrr(5, CSR_HTIMEDELTA);
        a.Sd(5, 22, 16);
        a.Csrr(5, CSR_TIME);       // V=0: the host time, the driver's frozen mtime
        a.Sd(5, 22, 24);
        a.Csrw(CSR_MEPC, 21);
        a.Li(29, BIT_MPP_M);
        a.Csrw(CSR_MSTATUS, 29);
        a.Mret();
        break;
      default:
        a.Mret();
        break;
    }
    if (a.pc() > pc + kMStageStride)
      Fail("assembler", "machine resume stage exceeds its slot");
  }
  while (a.pc() < kMHandler) a.Nop();
  a.Mark("m_handler");
  a.Csrr(5, CSR_MCAUSE);
  a.Csrr(6, CSR_MEPC);
  a.Csrr(7, CSR_MTVAL);
  a.Ld(27, 28, 0);
  a.Slli(30, 27, 5);
  a.Add(30, 30, 28);
  a.Sd(5, 30, 8);
  a.Sd(6, 30, 16);
  a.Sd(7, 30, 24);
  a.Sd(0, 30, 32);
  a.Addi(27, 27, 1);
  a.Sd(27, 28, 0);
  a.Slli(30, 20, 8);
  a.Li(29, kMStages);
  a.Add(29, 29, 30);
  a.Jalr(0, 29, 0);
  p->m_handler = a.Label("m_handler");
}

// The VS-mode interrupt handler: logs {vscause, vsepc, vstval, vsstatus} -- the
// translated cause the machine wrote on VS entry -- disarms the source the way
// the ISA gives VS-mode access to it, and srets. The resume rewrite variant is
// for the VU scenario: after the VU trap the handler returns to a VS label it
// chooses, with SPP=1.
enum class VsResume { kPlain, kRewriteToResume };

void EmitVsHandler(Program* p, VsDisarm disarm, VsResume resume) {
  Asm& a = p->a;
  while (a.pc() < kVsHandler) a.Nop();
  a.Mark("vs_handler");
  a.Csrr(5, CSR_SCAUSE);
  a.Csrr(6, CSR_SEPC);
  a.Csrr(7, CSR_STVAL);
  a.Csrr(29, CSR_SSTATUS);
  a.Ld(27, 28, 0);
  a.Slli(30, 27, 5);
  a.Add(30, 30, 28);
  a.Sd(5, 30, 8);
  a.Sd(6, 30, 16);
  a.Sd(7, 30, 24);
  a.Sd(29, 30, 32);
  a.Addi(27, 27, 1);
  a.Sd(27, 28, 0);
  switch (disarm) {
    case VsDisarm::kVsipClear:
      a.Csrw(CSR_SIP, 0);
      break;
    case VsDisarm::kVstimecmpDisarm:
      a.Li(29, kDisarmValue);
      a.Csrw(CSR_STIMECMP, 29);
      break;
    case VsDisarm::kSieClear:
      a.Csrw(CSR_SIE, 0);          // V=1: the hideleg-selected hie bits
      break;
  }
  if (resume == VsResume::kRewriteToResume) {
    // Only a trap from VU redirects to the VS exit. The earlier VS interrupt
    // returns to its saved instruction so the bridge and VU transition run.
    a.Csrr(29, CSR_SSTATUS);
    a.Emit(Asm::I(BIT_SPP, 29, 7, 30, 0x13)); // andi: mode trapped from
    const size_t skip_rewrite = a.words().size();
    a.Nop();
    a.Li(29, kVsResume);
    a.Csrw(CSR_SEPC, 29);          // V=1: vsepc
    a.Li(29, BIT_SPP);
    a.Csrs(CSR_SSTATUS, 29);       // V=1: vsstatus.SPP
    a.PatchBne(skip_rewrite, 30, 0);
  }
  a.Sret();
  p->vs_handler = a.Label("vs_handler");
}

// The HS-mode handler for the hideleg-clear delivery: logs {scause, sepc,
// stval, vsstatus} -- the untranslated virtual cause, and the proof that the
// HS entry left the VS frame alone -- clears hvip.VSEIP, and srets; with
// hstatus.SPV set by the trap entry the return re-enters VS.
void EmitHsHandler(Program* p) {
  Asm& a = p->a;
  while (a.pc() < kHsHandler) a.Nop();
  a.Mark("hs_handler");
  a.Csrr(5, CSR_SCAUSE);
  a.Csrr(6, CSR_SEPC);
  a.Csrr(7, CSR_STVAL);
  a.Csrr(29, CSR_VSSTATUS);
  a.Ld(27, 28, 0);
  a.Slli(30, 27, 5);
  a.Add(30, 30, 28);
  a.Sd(5, 30, 8);
  a.Sd(6, 30, 16);
  a.Sd(7, 30, 24);
  a.Sd(29, 30, 32);
  a.Addi(27, 27, 1);
  a.Sd(27, 28, 0);
  a.Csrw(CSR_HVIP, 0);
  a.Sret();
  p->hs_handler = a.Label("hs_handler");
}


// ============================================================================
// Running one scenario
// ============================================================================
RunRec RunOnce(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
               const Geometry& g, const Program& prog, const std::string& phase,
               size_t result_words) {
  RunRec rr;
  ProgImage image;
  for (size_t i = 0; i < prog.a.words().size(); i++) {
    image.Put(kProgM + 4ull * i, prog.a.words()[i]);
  }
  // The rest of the image pages are the park loop, so a fetch that runs past
  // the program can neither fault nor execute an unwritten word.
  for (uint64_t addr = kProgM + 4ull * prog.a.words().size();
       addr < kResAddr; addr += 4) {
    image.Put(addr, 0x0000006fu);
  }

  MemoryModel mem;
  Harness harness(dut, reporter, kRunCycles, &image, &mem, g);
  harness.Phase(phase);
  dut->clk = 0;
  dut->rst = 1;
  dut->eval();
  harness.Reset(kResetCycles);
  size_t checked_traps = 0;
  while (!mem.finished() && harness.cycles() < kRunCycles) {
    harness.Cycle(false);
    const auto& traps = harness.traps();
    while (checked_traps < traps.size()) {
      const TrapRec& trap = traps[checked_traps++];
      if (!trap.is_irq) continue;
      if (trap.priv == 3 || phase == "m-mode-never") {
        Fail(phase, "HV_IRQ_M_MODE: virtual interrupt taken in M-mode");
      }
      const uint64_t handler =
          phase == "vs-ext-hs" ? prog.hs_handler : prog.vs_handler;
      if (trap.target != handler) {
        Fail(phase, "HV_IRQ_DESTINATION: target=" + U64(trap.target) +
                        " expected " + U64(handler));
      }
      if (handler == prog.vs_handler && trap.priv == 1 && trap.v == 1 &&
          (trap.vsstatus & BIT_SIE) == 0) {
        Fail(phase, "HV_IRQ_VS_SIE: VS interrupt taken with VS.SIE clear");
      }
    }
  }
  for (int i = 0; i < kDrainCycles; i++) harness.Cycle(false);

  rr.retires = harness.retires();
  rr.traps = harness.traps();
  rr.samples = harness.samples();
  rr.cycles = harness.cycles();
  rr.finished = mem.finished();
  rr.passed = mem.passed();
  rr.irq_offered_cycles = harness.irq_offered_cycles();

  uint64_t count = 0;
  if (!MemRead8(&mem, kLogAddr, &count)) {
    Fail(phase, "the handler log count is not readable");
  }
  rr.log_count = count;
  for (uint64_t i = 0; i < count && i < static_cast<uint64_t>(kLogMax); i++) {
    for (unsigned w = 0; w < 4; w++) {
      uint64_t word = 0;
      if (!MemRead8(&mem, kLogAddr + 8 + 32 * i + 8 * w, &word)) {
        Fail(phase, "the handler log record " + Dec(i) + " is not readable");
      }
      rr.log.push_back(word);
    }
  }
  for (size_t i = 0; i < result_words && i < static_cast<size_t>(kResMax); i++) {
    uint64_t word = 0;
    if (!MemRead8(&mem, kResAddr + 8 * i, &word)) {
      Fail(phase, "the result word " + Dec(i) + " is not readable");
    }
    rr.res.push_back(word);
  }
  if (!rr.finished || !rr.passed) {
    Fail(phase, "the program did not reach its exit protocol with the pass code: "
                "finished=" + Dec(rr.finished ? 1 : 0) + " passed=" +
                Dec(rr.passed ? 1 : 0) + " illegal=" + Dec(dut->o_illegal_o) +
                " cycles=" + Dec(rr.cycles));
  }
  return rr;
}

// ---------------------------------------------------------------------------
// Query helpers over one run's records
// ---------------------------------------------------------------------------
uint64_t RetireCycleOf(const RunRec& rr, uint64_t pc) {
  for (const RetireRec& r : rr.retires) {
    if (r.pc == pc) return r.cycle;
  }
  return UINT64_MAX;
}

std::vector<uint64_t> RetirePcsIn(const RunRec& rr, uint64_t cycle) {
  std::vector<uint64_t> out;
  for (const RetireRec& r : rr.retires) {
    if (r.cycle == cycle) out.push_back(r.pc);
  }
  return out;
}


std::string PcList(const std::vector<uint64_t>& pcs) {
  std::string s = "[";
  for (size_t i = 0; i < pcs.size(); i++) {
    if (i != 0) s += " ";
    s += U64(pcs[i]);
  }
  return s + "]";
}

const SampleRec* SampleAfter(const RunRec& rr, uint64_t cycle) {
  for (const SampleRec& s : rr.samples) {
    if (s.cycle >= cycle) return &s;
  }
  return nullptr;
}

// The observed trap-boundary fields, for check details: a failing predicate
// names every sampled port so no rerun is needed to see the evidence.
std::string TrapFields(const TrapRec& t) {
  return "is_irq=" + Dec(t.is_irq ? 1 : 0) + " cause=" + U64(t.cause) +
         " epc=" + U64(t.epc) + " target=" + U64(t.target) +
         " priv=" + Dec(t.priv) + " v=" + Dec(t.v);
}

// A failing check is recorded and then thrown, so the first failure is the one
// the control tables quote.
void Expect(mosaic::Reporter* reporter, const std::string& phase,
            const std::string& what, bool ok, const std::string& detail) {
  reporter->Check(ok, phase + ": " + what + (ok ? "" : " -- " + detail));
  if (!ok) Fail(phase, what + ": " + detail);
}

// The checks every taken VS-level interrupt shares: it is an interrupt with the
// virtual cause the source owns, it vectors through the VS trap vector, it is
// taken in VS-mode at V=1, it retires nothing in its own cycle, and the handler
// logged the translated cause and the same vsepc the trap decision published.
void CheckVsDelivery(mosaic::Reporter* reporter, const std::string& phase,
                     const RunRec& rr, const Program& prog, int trap_index,
                     uint64_t virtual_cause,
                     uint64_t expected_epc, const std::string& source) {
  const std::string where = phase + " trap[" + Dec(trap_index) + "]";
  bool found = false;
  for (const TrapRec& t : rr.traps) {
    if (t.is_irq && t.cause == virtual_cause) {
      found = true;
      break;
    }
  }
  Expect(reporter, where,
         "the " + source + " interrupt was taken with the virtual cause " +
             U64(virtual_cause),
         found,
         "traps=" + Dec(rr.traps.size()) +
             (rr.traps.empty()
                  ? std::string()
                  : " first cause=" + U64(rr.traps[0].cause)));
  int seen = 0;
  for (const TrapRec& t : rr.traps) {
    if (!t.is_irq || t.cause != virtual_cause) continue;
    if (seen++ != trap_index) continue;
    Expect(reporter, where,
           "HV_IRQ_EPC: the trap names the instruction it was taken before",
           t.epc == expected_epc,
           "epc=" + U64(t.epc) + " expected " + U64(expected_epc));
    Expect(reporter, where,
           "HV_IRQ_DESTINATION: the interrupt vectors through the VS trap vector",
           t.target == prog.vs_handler,
           "target=" + U64(t.target) + " vstvec=" + U64(prog.vs_handler));
    Expect(reporter, where,
           "the interrupt was taken in VS-mode at V=1",
           t.priv == 1 && t.v == 1,
           "priv=" + Dec(t.priv) + " v=" + Dec(t.v));
    Expect(reporter, where,
           "HV_IRQ_TRAP_RETIRE: nothing retires in the interrupt cycle",
           !t.retired_in_cycle,
           "retired_in_cycle=1 cycle=" + Dec(t.cycle));
    Expect(reporter, where,
           "the core was offering exactly this interrupt at the boundary",
           t.irq_valid != 0,
           "irq_valid=0 at the trap cycle");
    break;
  }
}

// Index of the trap_index'th interrupt with `virtual_cause` in the log order.
int IrqLogIndex(const RunRec& rr, uint64_t virtual_cause, int trap_index) {
  int seen = 0;
  for (size_t i = 0; i < rr.traps.size(); i++) {
    const TrapRec& t = rr.traps[i];
    if (!t.is_irq || t.cause != virtual_cause) continue;
    if (seen == trap_index) return static_cast<int>(i);
    seen++;
  }
  return -1;
}

// The handler's log record for one VS delivery (records are per trap, in trap
// order, four words each: cause, epc, tval, vsstatus).
void CheckVsHandlerLog(mosaic::Reporter* reporter, const std::string& phase,
                       const RunRec& rr, int trap_index,
                       uint64_t translated_cause, uint64_t expected_vsepc,
                       uint64_t expected_vsstatus, const std::string& source) {
  const int idx = IrqLogIndex(rr, 0, -1);  // unused; records are positional
  (void)idx;
  // Records are positional in trap order: VS interrupts and M-side bridges
  // interleave, so the caller names the record index directly. This helper
  // asserts the record at `trap_index` is the VS delivery's.
  Expect(reporter, phase,
         "HV_IRQ_TRANSLATED_CAUSE: the " + source + " handler logged cause " +
             U64(translated_cause),
         rr.log.size() > 4ull * trap_index + 3 &&
             rr.log[4ull * trap_index] == translated_cause,
         "record cause=" + (rr.log.size() > 4ull * trap_index
                                ? U64(rr.log[4ull * trap_index])
                                : std::string("(missing)")) +
             " log_count=" + Dec(rr.log_count));
  if (rr.log.size() <= 4ull * trap_index + 3) return;
  Expect(reporter, phase,
         "the " + source + " handler logged the vsepc the trap decision named",
         rr.log[4ull * trap_index + 1] == expected_vsepc,
         "logged vsepc=" + U64(rr.log[4ull * trap_index + 1]) + " expected " +
             U64(expected_vsepc));
  Expect(reporter, phase,
         "an interrupt writes zero to vstval",
         rr.log[4ull * trap_index + 2] == 0,
         "logged vstval=" + U64(rr.log[4ull * trap_index + 2]));
  Expect(reporter, phase,
         "the trap entry state in vsstatus is SIE=0, SPIE=old SIE, SPP=old priv",
         (rr.log[4ull * trap_index + 3] & kVsStatusFields) == expected_vsstatus,
         "logged vsstatus=" + U64(rr.log[4ull * trap_index + 3] & kVsStatusFields) +
             " expected " + U64(expected_vsstatus));
}

// ---------------------------------------------------------------------------
// The competing-retire boundary (the same proof tb_sstc_cofpmf runs for STI):
// CSR arming instructions are precise head-only retirements. The twin proves
// the boundary had a resident, ready, younger instruction; the pending run
// must retire exactly the arming instruction and name the instruction behind
// it. `arm_pc` is the arming CSR write, `after_pc` the instruction behind it.
// ---------------------------------------------------------------------------
void CheckArmCompetitor(mosaic::Reporter* reporter, const std::string& phase,
                        const RunRec& rr, const RunRec& twin, uint64_t arm_pc,
                        uint64_t after_pc, const std::string& source) {
  const uint64_t edge = RetireCycleOf(rr, arm_pc);
  Expect(reporter, phase,
         "the " + source + " retired, so its retire cycle is the boundary the "
         "younger-lane predicate must hold",
         edge != UINT64_MAX, "arm pc=" + U64(arm_pc) + " never retired");
  if (edge == UINT64_MAX) return;

  const uint64_t twin_edge = RetireCycleOf(twin, arm_pc);
  const std::vector<uint64_t> twin_pcs = RetirePcsIn(twin, twin_edge);
  const std::vector<uint64_t> held_pcs = RetirePcsIn(rr, edge);


  bool younger_resident = false;
  for (const SampleRec& s : twin.samples) {
    if (s.cycle == twin_edge && s.rob_occupied > 1) younger_resident = true;
  }
  Expect(reporter, phase,
         "the CSR boundary has a resident younger instruction and retires alone "
         "in the nonpending twin",
         twin_edge != UINT64_MAX && twin.traps.empty() &&
             twin_pcs.size() == 1 && twin_pcs[0] == arm_pc &&
             younger_resident && RetireCycleOf(twin, after_pc) > twin_edge &&
             RetireCycleOf(twin, after_pc) != UINT64_MAX,
         "twin traps=" + Dec(twin.traps.size()) + " boundary_cycle=" +
             Dec(edge) + " twin_retires=" + PcList(twin_pcs));

  Expect(reporter, phase,
         "HV_IRQ_ARM_ISOLATION: with the " + source +
             " pending, exactly the arming instruction retires at that "
             "boundary: every younger instruction was held (the trap is not "
             "one instruction late)",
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
  bool retired_between = false;
  uint64_t when = 0;
  for (const RetireRec& r : rr.retires) {
    if (r.cycle > edge && r.cycle < rr.traps[0].cycle) {
      retired_between = true;
      when = r.cycle;
      break;
    }
  }
  Expect(reporter, phase,
         "no younger event retires between the arming boundary and the interrupt",
         !retired_between, "pc retired in cycle " + Dec(when));
}

// No interrupt was offered before the arming instruction retired. A deliberate
// synchronous bridge may precede the arm; its exact cause/PC is checked by the
// scenario, and every other trap still fails this bounded quiet-window check.
void CheckQuietBefore(mosaic::Reporter* reporter, const std::string& phase,
                      const RunRec& rr, uint64_t arm_pc,
                      uint64_t expected_exceptions = 0) {
  const uint64_t edge = RetireCycleOf(rr, arm_pc);
  uint64_t offered = 0, trapped = 0;
  for (const SampleRec& s : rr.samples) {
    if (edge != UINT64_MAX && s.cycle >= edge) break;
    if (s.irq_valid != 0) offered++;
    if (s.trap_valid != 0) trapped++;
  }
  Expect(reporter, phase,
         "HV_IRQ_PREARM: no interrupt was offered before arm retirement: the "
         "masked window held",
         edge != UINT64_MAX && offered == 0 && trapped == expected_exceptions,
         "offered_cycles=" + Dec(offered) + " traps_before=" + Dec(trapped) +
             " expected_exceptions=" + Dec(expected_exceptions));
}

// Scenario M boot preamble shared by the VS-entry scenarios.
struct Setup {
  uint64_t hvip = 0;
  uint64_t hie = 0;
  uint64_t hideleg = kHidelegAll;
  uint64_t vsstatus = 0;
};

// ============================================================================
// Scenario A: vs-soft-enable (+ twin) -- VSSIP through the hie alias
//
// M injects hvip.VSSIP (or, in the twin, writes zero) with hie clear and
// vsstatus.SIE already set, and enters VS. The window is masked by the *HS
// enable only*: vsip reads 0x2 (pending, hideleg-selected) and vsie reads 0,
// no trap happens, and the `csrw sie` that sets hie.VSSIE through the alias is
// the arming boundary the interrupt is taken at.
// ============================================================================
Program BuildSoftEnable(bool pending) {
  Program p;
  Asm& a = p.a;
  EmitBoot(a);
  a.Csrw(CSR_HIE, 0);
  a.Li(5, pending ? BIT_VSSIP : 0);
  a.Csrw(CSR_HVIP, 5);
  a.Li(5, kVsHandler);            // vstvec written from M
  a.Csrw(CSR_VSTVEC, 5);
  a.Li(5, kHidelegAll);
  a.Csrw(CSR_HIDELEG, 5);
  a.Li(5, BIT_SIE);               // vsstatus.SIE = 1: only hie masks the window
  a.Csrw(CSR_VSSTATUS, 5);
  a.Li(5, kVsBase);
  a.Csrw(CSR_MEPC, 5);
  a.Li(5, BIT_MPP_S | BIT_MPV);
  a.Csrw(CSR_MSTATUS, 5);
  a.Mret();
  a.Mark("m_park");
  a.JalSelf();

  EmitMStages(&p, {MStage::kResumeVs4});
  EmitVsHandler(&p, VsDisarm::kVsipClear, VsResume::kPlain);
  p.m_handler = p.a.Label("m_handler");

  // VS body.
  while (a.pc() < kVsBase) a.Nop();
  a.Mark("vs_entry");
  a.Csrr(5, CSR_SIP);
  a.Li(6, kResAddr);
  a.Sd(5, 6, 0);                  // res0: pending visible through vsip (0x2 / 0)
  a.Csrr(5, CSR_SIE);
  a.Sd(5, 6, 8);                  // res1: hie clear (0) -- the window's mask
  a.Nops(12);                     // the finite masked window
  a.Li(6, 7);
  a.Div(10, 6, 6);                // ROB fill: a younger resident at the boundary
  a.Nops(4);
  a.Li(5, BIT_VSSSIP);
  a.Mark("en1");
  a.Csrw(CSR_SIE, 5);             // V=1: sie -> hie.VSSIE via the alias; TRAP
  a.Mark("after_en1");
  a.Nops(8);                      // (twin) the instruction behind it retires here
  a.Csrw(CSR_SSTATUS, 0);
  EmitExit(a);
  return p;
}

void CheckSoftEnable(mosaic::Reporter* reporter, const std::string& phase,
                     const RunRec& rr, const Program& prog, bool pending) {
  auto Res = [&](size_t i) -> uint64_t { return i < rr.res.size() ? rr.res[i] : 0; };
  Expect(reporter, phase,
         "HV_IRQ_PENDING_WINDOW: vsip showed the injected VSSIP",
         Res(0) == (pending ? BIT_VSSSIP : 0),
         "res0=" + U64(Res(0)) + " expected " + U64(pending ? BIT_VSSSIP : 0));
  Expect(reporter, phase,
         "vsie read zero in the window: the HS enable was still clear",
         Res(1) == 0, "res1=" + U64(Res(1)));
  if (!pending) {
    Expect(reporter, phase, "the twin took no interrupt", rr.traps.empty(),
           "traps=" + Dec(rr.traps.size()));
    return;
  }
  Expect(reporter, phase, "exactly one interrupt was taken",
         rr.traps.size() == 1 && rr.traps[0].is_irq,
         "traps=" + Dec(rr.traps.size()));
  if (rr.traps.empty()) return;
  CheckQuietBefore(reporter, phase, rr, prog.a.Label("en1"));
  CheckVsDelivery(reporter, phase, rr, prog, 0, kTrapVssi, prog.a.Label("after_en1"), "VSSIP");
  CheckVsHandlerLog(reporter, phase, rr, 0, kVsCauseSsi,
                    prog.a.Label("after_en1"), kVsStatusAfterTrapVs, "VSSIP");
}

// ============================================================================
// Scenario B: vs-soft-inject (+ twin) -- the hvip write itself is the arming
// event. VS-mode injects through vsip (the writable alias of hvip.VSSIP) while
// enabled and unmasked: the write's own edge makes the interrupt pending, and
// the trap must be taken at it, before the instruction behind it.
// ============================================================================
Program BuildSoftInject(bool pending) {
  Program p;
  Asm& a = p.a;
  EmitBoot(a);
  a.Li(5, BIT_VSSIP);
  a.Csrw(CSR_HIE, 5);
  a.Li(5, pending ? 0 : 0);       // hvip starts clear in both runs
  a.Csrw(CSR_HVIP, 5);
  a.Li(5, kVsHandler);
  a.Csrw(CSR_VSTVEC, 5);
  a.Li(5, kHidelegAll);
  a.Csrw(CSR_HIDELEG, 5);
  a.Li(5, BIT_SIE);               // enabled and unmasked: only pending moves
  a.Csrw(CSR_VSSTATUS, 5);
  a.Li(5, kVsBase);
  a.Csrw(CSR_MEPC, 5);
  a.Li(5, BIT_MPP_S | BIT_MPV);
  a.Csrw(CSR_MSTATUS, 5);
  a.Mret();
  a.Mark("m_park");
  a.JalSelf();

  EmitMStages(&p, {MStage::kResumeVs4});
  EmitVsHandler(&p, VsDisarm::kVsipClear, VsResume::kPlain);
  p.m_handler = p.a.Label("m_handler");

  while (a.pc() < kVsBase) a.Nop();
  a.Mark("vs_entry");
  a.Csrr(5, CSR_SIP);
  a.Li(6, kResAddr);
  a.Sd(5, 6, 0);                  // res0: nothing pending before the injection
  a.Nops(12);
  a.Li(6, 7);
  a.Div(10, 6, 6);
  a.Nops(4);
  a.Li(5, pending ? BIT_VSSSIP : 0);
  a.Mark("inj");
  a.Csrw(CSR_SIP, 5);            // the accepted hvip write; TRAP at its edge
  a.Mark("after_inj");
  a.Nops(8);
  a.Csrw(CSR_SSTATUS, 0);
  EmitExit(a);
  return p;
}

void CheckSoftInject(mosaic::Reporter* reporter, const std::string& phase,
                     const RunRec& rr, const Program& prog, bool pending) {
  auto Res = [&](size_t i) -> uint64_t { return i < rr.res.size() ? rr.res[i] : 0; };
  Expect(reporter, phase,
         "nothing was pending before the injection write",
         Res(0) == 0, "res0=" + U64(Res(0)));
  if (!pending) {
    Expect(reporter, phase, "the twin took no interrupt", rr.traps.empty(),
           "traps=" + Dec(rr.traps.size()));
    return;
  }
  Expect(reporter, phase, "exactly one interrupt was taken",
         rr.traps.size() == 1 && rr.traps[0].is_irq,
         "traps=" + Dec(rr.traps.size()));
  if (rr.traps.empty()) return;
  CheckQuietBefore(reporter, phase, rr, prog.a.Label("inj"));
  CheckVsDelivery(reporter, phase, rr, prog, 0, kTrapVssi, prog.a.Label("after_inj"), "vsip self-injection");
  CheckVsHandlerLog(reporter, phase, rr, 0, kVsCauseSsi,
                    prog.a.Label("after_inj"), kVsStatusAfterTrapVs,
                    "vsip self-injection");
}

// ============================================================================
// Scenario C: vs-soft-vu -- masking, frame isolation, VU delivery.
//
//   (i)   the pending, HS-enabled VSSIP with vsstatus.SIE=0 holds through a
//         finite window (vsip=0x2 and vsie=0x2 stored, no trap);
//   (ii)  the vsstatus.SIE enable write is the arming boundary; the trap
//         enters VS with vsstatus SIE=0/SPIE=0/SPP=1;
//   (iii) a deliberate HS-level CSR access from VS (virtual instruction,
//         cause 22, medeleg[22]=0 so it lands in M) lets the M handler read
//         *both* trap frames: the HS frame still holds the seeded values and
//         the VS frame holds the translated cause;
//   (iv)  re-armed and still vsstatus.SIE=0, an sret into VU (SPP=0) is
//         interrupted at the first VU boundary -- the same pending state that
//         was masked in VS is unconditional in VU.
// ============================================================================
Program BuildSoftVu() {
  Program p;
  Asm& a = p.a;
  EmitBoot(a);
  a.Li(5, BIT_VSSIP);
  a.Csrw(CSR_HVIP, 5);
  a.Li(5, BIT_VSSIP);
  a.Csrw(CSR_HIE, 5);
  a.Li(5, kSeedEpc);
  a.Csrw(CSR_SEPC, 5);            // the HS frame, seeded before entering VS
  a.Li(5, kSeedCause);
  a.Csrw(CSR_SCAUSE, 5);
  a.Li(5, kSeedTval);
  a.Csrw(CSR_STVAL, 5);
  a.Li(5, kVsHandler);
  a.Csrw(CSR_VSTVEC, 5);
  a.Li(5, kHidelegAll);
  a.Csrw(CSR_HIDELEG, 5);
  a.Csrw(CSR_VSSTATUS, 0);        // vsstatus.SIE = 0: the window's mask
  a.Li(5, kVsBase);
  a.Csrw(CSR_MEPC, 5);
  a.Li(5, BIT_MPP_S | BIT_MPV);
  a.Csrw(CSR_MSTATUS, 5);
  a.Mret();
  a.Mark("m_park");
  a.JalSelf();

  EmitMStages(&p, {MStage::kResumeVs4Isolate, MStage::kResumeVsAt21,
                   MStage::kVsGo, MStage::kResumeMAt21});
  EmitVsHandler(&p, VsDisarm::kVsipClear, VsResume::kRewriteToResume);
  p.m_handler = p.a.Label("m_handler");

  while (a.pc() < kVsBase) a.Nop();
  a.Mark("vs_entry");
  // (i) the masked window: pending and HS-enabled, masked by vsstatus.SIE.
  a.Csrr(5, CSR_SIP);
  a.Li(6, kResAddr);
  a.Sd(5, 6, 0);                  // res0 = 0x2
  a.Csrr(5, CSR_SIE);
  a.Sd(5, 6, 8);                  // res1 = 0x2 (hie enabled through the alias)
  a.Nops(16);
  // (ii) the global-enable boundary.
  a.Mark("en_c");
  a.Li(5, BIT_SIE);
  a.Csrs(CSR_SSTATUS, 5);         // TRAP 1 (vscause 1, vsepc = after_en_c)
  a.Mark("after_en_c");
  // The handler disarmed VSSIP; sret restored the pre-trap SIE state.
  // (iii) the isolation bridge: an HS-level CSR access from VS.
  a.Li(20, 0);                    // stage 0 = read both frames, resume +4
  a.Mark("bridge_c");
  a.Csrw(CSR_HVIP, 6);            // virtual instruction (cause 22) -> M: TRAP 2
  a.Mark("after_bridge");
  // (iv) VU: re-arm while masked, drop to VU with SPP=0.
  a.Csrw(CSR_SSTATUS, 0);         // mask before setting pending
  a.Li(5, BIT_VSSSIP);
  a.Csrw(CSR_SIP, 5);
  a.Li(5, kVuBody);
  a.Csrw(CSR_SEPC, 5);            // V=1: vsepc
  a.Csrw(CSR_SSTATUS, 0);         // SIE=0, SPIE=0, SPP=0
  a.Sret();                       // -> VU at kVuBody; (unreached here)
  a.Mark("vs_dead");
  a.JalSelf();

  while (a.pc() < kVuBody) a.Nop();
  a.Mark("vu_body");
  a.Nops(4);                      // TRAP 3 at the first VU boundary
  a.Mark("vu_dead");
  a.JalSelf();

  while (a.pc() < kVsResume) a.Nop();
  a.Mark("vs_resume");
  EmitExit(a);
  return p;
}

void CheckSoftVu(mosaic::Reporter* reporter, const std::string& phase,
                 const RunRec& rr, const Program& prog) {
  auto Res = [&](size_t i) -> uint64_t { return i < rr.res.size() ? rr.res[i] : 0; };
  Expect(reporter, phase,
         "the masked window saw the pending and enabled VS software interrupt",
         Res(0) == BIT_VSSSIP && Res(1) == BIT_VSSSIP,
         "vsip=" + U64(Res(0)) + " vsie=" + U64(Res(1)));
  Expect(reporter, phase, "three traps: the VS enable, the bridge, the VU take",
         rr.traps.size() == 3,
         "traps=" + Dec(rr.traps.size()));
  if (rr.traps.size() != 3) return;
  CheckQuietBefore(reporter, phase, rr, prog.a.Label("en_c"));

  // Trap 1: the vsstatus.SIE enable boundary, VS delivery.
  const TrapRec& t1 = rr.traps[0];
  Expect(reporter, phase,
         "the enable write took the interrupt in VS with the virtual VSSI cause",
         t1.is_irq && t1.cause == kTrapVssi && t1.epc == prog.a.Label("after_en_c") &&
             t1.target == prog.vs_handler && t1.priv == 1 && t1.v == 1,
         "cause=" + U64(t1.cause) + " epc=" + U64(t1.epc) + " priv=" +
             Dec(t1.priv) + " v=" + Dec(t1.v));
  CheckVsHandlerLog(reporter, phase, rr, 0, kVsCauseSsi,
                    prog.a.Label("after_en_c"), kVsStatusAfterTrapVs,
                    "VSSIP enable");

  // Trap 2: the bridge; the frames tell the isolation story. The trap pulse
  // is the boundary decision: it names the cause, the faulting csrw and the
  // target vector, while the privilege ports still read the mode that took
  // the trap -- the landed state commits on the rising edge, so it is the
  // next sample (the same one-cycle-later rule tb_csr_h's TrapToM follows).
  const TrapRec& t2 = rr.traps[1];
  Expect(reporter, phase,
         "the HS-level CSR access from VS raised the virtual instruction "
         "exception (cause 22): the pulse names the faulting csrw and the M "
         "handler's vector, with the trapping VS mode still on the privilege "
         "ports",
         !t2.is_irq && t2.cause == kCauseVirtual && t2.v == 1 && t2.priv == 1 &&
             t2.epc == prog.a.Label("bridge_c") &&
             t2.target == prog.m_handler,
         "cause=" + U64(t2.cause) + " epc=" + U64(t2.epc) + " target=" +
             U64(t2.target) + " priv=" + Dec(t2.priv) + " v=" + Dec(t2.v));
  const SampleRec* landed = SampleAfter(rr, t2.cycle + 1);
  Expect(reporter, phase,
         "the boundary landed in M: one cycle after the pulse the hart is in "
         "M with V cleared and the entry state records the VS mode it came "
         "from (mstatus.MPP=S, mstatus.MPV=1)",
         landed != nullptr && landed->priv == 3 && landed->v == 0 &&
             (landed->mstatus & BIT_MPP_M) == BIT_MPP_S &&
             (landed->mstatus & BIT_MPV) != 0,
         "priv=" + (landed ? Dec(landed->priv) : std::string("(no sample)")) +
             " v=" + (landed ? Dec(landed->v) : std::string("-")) +
             " mstatus=" + (landed ? U64(landed->mstatus) : std::string("-")));
  Expect(reporter, phase,
         "the HS frame kept the values seeded before VS was entered: the VS "
         "delivery wrote only the VS frame",
         Res(2) == kSeedEpc && Res(3) == kSeedCause && Res(4) == kSeedTval,
         "sepc=" + U64(Res(2)) + " scause=" + U64(Res(3)) +
             " stval=" + U64(Res(4)));
  Expect(reporter, phase,
         "the VS frame holds the translated cause 1 and the vsepc the trap "
         "named",
         Res(5) == prog.a.Label("after_en_c") && Res(6) == kVsCauseSsi,
         "vsepc=" + U64(Res(5)) + " vscause=" + U64(Res(6)));

  // Trap 3: the VU take at the first VU boundary.
  const TrapRec& t3 = rr.traps[2];
  Expect(reporter, phase,
         "the same pending state that was masked in VS is delivered in VU at "
         "the first VU boundary, with the virtual VSSI cause",
         t3.is_irq && t3.cause == kTrapVssi && t3.epc == kVuBody &&
             t3.priv == 0 && t3.v == 1,
         "cause=" + U64(t3.cause) + " epc=" + U64(t3.epc) + " priv=" +
             Dec(t3.priv) + " v=" + Dec(t3.v));
  const SampleRec* after = SampleAfter(rr, t3.cycle + 1);
  Expect(reporter, phase,
         "the VU trap entry left vsstatus.SPP=0 (the mode trapped from)",
         after != nullptr && (after->vsstatus & BIT_SPP) == 0 &&
             (after->vsstatus & BIT_SIE) == 0,
         "vsstatus=" + (after ? U64(after->vsstatus & kVsStatusFields)
                              : std::string("(no sample)")));
  // The precise return out of the bridge: the M stage MRETs with MPP=S/MPV=1,
  // so the sample stream is back in VS before the VU boundary, and t3's epc
  // (checked above) pins the resumed stream to the flow that only continues
  // at the instruction after the bridge csrw.
  bool vs_returned = false;
  for (const SampleRec& s : rr.samples) {
    if (s.cycle <= t2.cycle) continue;
    if (s.cycle >= t3.cycle) break;
    if (s.priv == 1 && s.v == 1) { vs_returned = true; break; }
  }
  Expect(reporter, phase,
         "the bridge returned precisely to VS: the sample stream shows VS "
         "again between the M landing and the VU boundary",
         vs_returned, "samples=" + Dec(rr.samples.size()));
  CheckVsHandlerLog(reporter, phase, rr, 2, kVsCauseSsi, kVuBody,
                    kVsStatusAfterTrapVu, "VU");
}

// ============================================================================
// Scenario D: vs-timer-auto (+ twin) -- the automatic virtual timer, positive
// htimedelta, equality arming. The program reads `time` (V=1: mtime +
// htimedelta), stores it, and writes vstimecmp equal to it; the write's own
// edge makes VSTIP pending and the trap must be taken at it.
// ============================================================================
Program BuildTimerAuto(bool pending) {
  Program p;
  Asm& a = p.a;
  EmitBoot(a);
  a.LiBit(5, 63);
  a.Csrw(CSR_MENVCFG, 5);         // menvcfg.STCE = 1
  a.Li(5, BIT_MCOUNTEREN_TM);
  a.Csrw(CSR_MCOUNTEREN, 5);
  a.Li(5, BIT_MCOUNTEREN_TM);
  a.Csrw(CSR_HCOUNTEREN, 5);
  a.LiBit(5, 63);
  a.Csrw(CSR_HENVCFG, 5);         // henvcfg.STCE = 1
  a.Li(5, 100);
  a.Csrw(CSR_HTIMEDELTA, 5);      // vstime = mtime + 100 (the positive delta)
  a.Li(5, BIT_VSTIP);
  a.Csrw(CSR_HIE, 5);
  a.Li(5, kVsHandler);
  a.Csrw(CSR_VSTVEC, 5);
  a.Li(5, kHidelegAll);
  a.Csrw(CSR_HIDELEG, 5);
  a.Li(5, BIT_SIE);
  a.Csrw(CSR_VSSTATUS, 5);
  a.Li(5, kVsBase);
  a.Csrw(CSR_MEPC, 5);
  a.Li(5, BIT_MPP_S | BIT_MPV);
  a.Csrw(CSR_MSTATUS, 5);
  a.Mret();
  a.Mark("m_park");
  a.JalSelf();

  EmitMStages(&p, {MStage::kResumeVs4});
  EmitVsHandler(&p, VsDisarm::kVstimecmpDisarm, VsResume::kPlain);
  p.m_handler = p.a.Label("m_handler");

  while (a.pc() < kVsBase) a.Nop();
  a.Mark("vs_entry");
  a.Csrr(6, CSR_TIME);            // V=1: mtime + htimedelta = kMtime + 100
  a.Li(7, kResAddr);
  a.Sd(6, 7, 0);                  // res0: the time the program saw
  a.Csrr(5, CSR_SIP);
  a.Sd(5, 7, 8);                  // res1: disarmed compare, no pending (0)
  a.Nops(8);
  a.Div(10, 6, 6);                // x6 = 4196 != 0: a real divide
  a.Nops(4);
  a.Addi(5, 6, pending ? 0 : 1);  // == vstime: pending / vstime+1: not
  a.Mark("arm_t");
  a.Csrw(CSR_STIMECMP, 5);       // the automatic arm; TRAP at its edge
  a.Mark("after_arm_t");
  a.Nops(12);
  EmitExit(a);
  return p;
}

void CheckTimerAuto(mosaic::Reporter* reporter, const std::string& phase,
                    const RunRec& rr, const Program& prog, bool pending) {
  auto Res = [&](size_t i) -> uint64_t { return i < rr.res.size() ? rr.res[i] : 0; };
  Expect(reporter, phase,
         "the time the program read is the driver's frozen mtime plus the "
         "htimedelta the program installed",
         Res(0) == kMtime + 100,
         "time=" + U64(Res(0)) + " expected " + U64(kMtime + 100));
  Expect(reporter, phase,
         "the compare was disarmed before the arm: nothing pending",
         Res(1) == 0, "vsip=" + U64(Res(1)));
  if (!pending) {
    Expect(reporter, phase,
           "the twin (vstimecmp = vstime + 1) took no interrupt",
           rr.traps.empty(), "traps=" + Dec(rr.traps.size()));
    return;
  }
  Expect(reporter, phase, "HV_TIMER_EQUALITY_TAKE: exactly one automatic interrupt",
         rr.traps.size() == 1 && rr.traps[0].is_irq,
         "traps=" + Dec(rr.traps.size()));
  if (rr.traps.empty()) return;
  CheckQuietBefore(reporter, phase, rr, prog.a.Label("arm_t"));
  CheckVsDelivery(reporter, phase, rr, prog, 0, kTrapVsti, prog.a.Label("after_arm_t"), "automatic vstimecmp");
  CheckVsHandlerLog(reporter, phase, rr, 0, kVsCauseSti,
                    prog.a.Label("after_arm_t"), kVsStatusAfterTrapVs,
                    "automatic vstimecmp");
}

// ============================================================================
// Scenario E: vs-stce-hierarchy -- the H/M STCE gates on the VS timer.
//
//   HS writes henvcfg.STCE with menvcfg.STCE clear: ignored (STCE reads 0);
//   HS reads vstimecmp with menvcfg.STCE clear: illegal (cause 2, logged in M);
//   menvcfg.STCE=1, henvcfg.STCE=0, compare armed: not pending (vsip read 0);
//   henvcfg.STCE=1: pending (vsip read 0x20), and the VS take follows at the
//   first boundary after vsstatus.SIE is set from M.
// ============================================================================
Program BuildStceHierarchy() {
  Program p;
  Asm& a = p.a;
  EmitBoot(a);
  // mstateen0.ENVCFG gates henvcfg (and senvcfg) for every mode below M: with
  // the bit clear, the HS henvcfg accesses below are illegal instructions and
  // the scenario would never reach the STCE hierarchy it means to test
  // (smstateen.adoc L273-L275, "The ENVCFG bit in mstateen0 controls access to
  // the henvcfg, henvcfgh, and the senvcfg CSRs"). Open it from M first; the
  // STCE gates under test are menvcfg.STCE and henvcfg.STCE themselves.
  a.LiBit(5, 62);
  a.Csrw(CSR_MSTATEEN0, 5);
  a.Li(5, kProgHS);
  a.Csrw(CSR_MEPC, 5);
  a.Li(5, BIT_MPP_S);
  a.Csrw(CSR_MSTATUS, 5);         // MPP=S, MPV=0 -> HS
  a.Mret();
  a.Mark("m_park");
  a.JalSelf();

  EmitMStages(&p, {MStage::kResumeHs4, MStage::kResumeMAt21,
                   MStage::kResumeMAt21, MStage::kVsGo});
  EmitVsHandler(&p, VsDisarm::kVstimecmpDisarm, VsResume::kPlain);
  p.m_handler = p.a.Label("m_handler");

  // ---- HS: the machine gates are closed (menvcfg.STCE=0, TM=0 by reset).
  while (a.pc() < kProgHS) a.Nop();
  a.Mark("hs_body");
  a.Mark("hs_w");
  a.LiBit(5, 63);
  a.Csrw(CSR_HENVCFG, 5);         // ignored: mgate is menvcfg.STCE=0
  a.Mark("hs_r");
  a.Csrr(5, CSR_HENVCFG);
  a.Li(6, kResAddr);
  a.Sd(5, 6, 0);                  // res0: STCE reads 0, the write did not land
  a.Mark("hs_illegal");
  a.Csrr(5, CSR_VSTIMECMP);       // TRAP 1: illegal in HS while STCE=0 (cause 2)
  a.Li(20, 1);                    // stage 1 = continue in M at kMStageE
  a.Li(21, kVsBase + 0x200);      // (label kMStageE below)
  a.Mark("hs_to_m");
  a.Csrw(CSR_MENVCFG, 5);         // TRAP 2: an M-level CSR from HS (cause 2)
  a.Mark("hs_dead");
  a.JalSelf();

  // ---- M stage E: open the machine gate, arm the compare, enter VS masked.
  while (a.pc() < kVsBase + 0x200) a.Nop();
  a.Mark("m_stage_e");
  a.LiBit(5, 63);
  a.Csrw(CSR_MENVCFG, 5);         // menvcfg.STCE = 1 (from M)
  a.Li(5, BIT_MCOUNTEREN_TM);
  a.Csrw(CSR_MCOUNTEREN, 5);
  a.Li(5, BIT_MCOUNTEREN_TM);
  a.Csrw(CSR_HCOUNTEREN, 5);
  a.Li(5, 0);
  a.Csrw(CSR_VSTIMECMP, 5);       // armed from M: vstime(=mtime) >= 0, pending
  a.Li(5, BIT_VSTIP);
  a.Csrw(CSR_HIE, 5);
  a.Li(5, kVsHandler);
  a.Csrw(CSR_VSTVEC, 5);
  a.Li(5, kHidelegAll);
  a.Csrw(CSR_HIDELEG, 5);
  a.Csrw(CSR_VSSTATUS, 0);
  a.Li(5, kVsBase + 0x400);
  a.Csrw(CSR_MEPC, 5);
  a.Li(5, BIT_MPP_S | BIT_MPV);
  a.Csrw(CSR_MSTATUS, 5);
  a.Mret();
  a.Mark("m_dead");
  a.JalSelf();

  // ---- VS entry 1: henvcfg.STCE still 0 -- the compare must NOT be pending.
  while (a.pc() < kVsBase + 0x400) a.Nop();
  a.Mark("vs_e1");
  a.Csrr(5, CSR_SIP);
  a.Li(6, kResAddr);
  a.Sd(5, 6, 16);                 // res2 = 0: henvcfg.STCE gates the level
  a.Nops(8);
  a.Li(20, 2);                    // stage 2 = continue in M at kMStageF
  a.Li(21, kVsBase + 0x600);
  a.Mark("bridge_e1");
  a.Csrw(CSR_HVIP, 6);            // TRAP 3: cause 22 -> M
  a.Mark("e1_dead");
  a.JalSelf();

  // ---- M stage F: set the guest's own bit; the level appears.
  while (a.pc() < kVsBase + 0x600) a.Nop();
  a.Mark("m_stage_f");
  a.LiBit(5, 63);
  a.Csrw(CSR_HENVCFG, 5);         // henvcfg.STCE = 1 (menvcfg.STCE now open)
  a.Csrr(5, CSR_HENVCFG);
  a.Li(6, kResAddr);
  a.Sd(5, 6, 8);                  // res1: bit 63 reads back
  a.Csrw(CSR_VSSTATUS, 0);
  a.Li(5, kVsBase + 0x800);
  a.Csrw(CSR_MEPC, 5);
  a.Li(5, BIT_MPP_S | BIT_MPV);
  a.Csrw(CSR_MSTATUS, 5);
  a.Mret();
  a.Mark("m_dead2");
  a.JalSelf();

  // ---- VS entry 2: the pending level, still masked.
  while (a.pc() < kVsBase + 0x800) a.Nop();
  a.Mark("vs_e2");
  a.Csrr(5, CSR_SIP);
  a.Li(6, kResAddr);
  a.Sd(5, 6, 24);                 // res3 = 0x20
  a.Nops(8);
  a.Li(20, 3);                    // stage 3 = enter VS at x21 with vsstatus x22
  a.Li(21, kVsBase + 0xA00);
  a.Li(22, BIT_SIE);
  a.Mark("bridge_e2");
  a.Csrw(CSR_HVIP, 6);            // TRAP 4: cause 22 -> M
  a.Mark("e2_dead");
  a.JalSelf();

  // ---- VS take: enabled and pending, so the first boundary traps.
  while (a.pc() < kVsBase + 0xA00) a.Nop();
  a.Mark("vs_go");
  EmitExit(a);
  return p;
}

void CheckStceHierarchy(mosaic::Reporter* reporter, const std::string& phase,
                        const RunRec& rr, const Program& prog) {
  auto Res = [&](size_t i) -> uint64_t { return i < rr.res.size() ? rr.res[i] : 0; };
  // The read view is the whole WARL register; only the field the program wrote
  // is pinned. The gated write's normative fact is that STCE did not land.
  Expect(reporter, phase,
         "an henvcfg.STCE write with menvcfg.STCE clear is ignored",
         (Res(0) & BIT_STCE) == 0, "henvcfg read-back=" + U64(Res(0)));
  Expect(reporter, phase,
         "with menvcfg.STCE open the same write lands: henvcfg.STCE reads back",
         (Res(1) & BIT_STCE) != 0, "henvcfg read-back=" + U64(Res(1)));
  Expect(reporter, phase,
         "HV_TIMER_HGATE: an armed vstimecmp with henvcfg.STCE=0 is not pending",
         Res(2) == 0, "vsip=" + U64(Res(2)));
  Expect(reporter, phase,
         "setting henvcfg.STCE makes the armed compare pending",
         Res(3) == BIT_VSTIP_S, "vsip=" + U64(Res(3)));
  // Each trap identity is its own named check, and the detail prints every
  // observed TrapRec field (TrapFields) so a failing predicate is visible
  // without a rerun. mepc names the faulting instruction, so each expected epc
  // is the label placed on the trapping csr itself.
  Expect(reporter, phase,
         "five traps precede the exit: two HS illegals, two bridges, the take",
         rr.traps.size() == 5,
         "traps=" + Dec(rr.traps.size()) +
             (rr.traps.empty() ? std::string()
                               : " first " + TrapFields(rr.traps[0])));
  if (rr.traps.size() != 5) return;
  Expect(reporter, phase,
         "the first trap is the HS vstimecmp access refused while "
         "menvcfg.STCE is clear",
         !rr.traps[0].is_irq && rr.traps[0].cause == kCauseIllegal &&
             rr.traps[0].epc == prog.a.Label("hs_illegal"),
         "want epc=" + U64(prog.a.Label("hs_illegal")) + " got " +
             TrapFields(rr.traps[0]));
  Expect(reporter, phase,
         "the second trap is the M-level menvcfg access refused in HS",
         !rr.traps[1].is_irq && rr.traps[1].cause == kCauseIllegal &&
             rr.traps[1].epc == prog.a.Label("hs_to_m"),
         "want epc=" + U64(prog.a.Label("hs_to_m")) + " got " +
             TrapFields(rr.traps[1]));
  Expect(reporter, phase,
         "the third trap is the bridge: the first deliberate HS-level CSR "
         "access from VS",
         !rr.traps[2].is_irq && rr.traps[2].cause == kCauseVirtual &&
             rr.traps[2].epc == prog.a.Label("bridge_e1"),
         "want epc=" + U64(prog.a.Label("bridge_e1")) + " got " +
             TrapFields(rr.traps[2]));
  Expect(reporter, phase,
         "the fourth trap is the bridge: the second deliberate HS-level CSR "
         "access from VS",
         !rr.traps[3].is_irq && rr.traps[3].cause == kCauseVirtual &&
             rr.traps[3].epc == prog.a.Label("bridge_e2"),
         "want epc=" + U64(prog.a.Label("bridge_e2")) + " got " +
             TrapFields(rr.traps[3]));
  const TrapRec& t = rr.traps[4];
  Expect(reporter, phase,
         "the armed compare interrupted VS at its first boundary with the "
         "virtual VSTI cause",
         t.is_irq && t.cause == kTrapVsti && t.epc == kVsBase + 0xA00 &&
             t.target == prog.vs_handler && t.priv == 1 && t.v == 1,
         "cause=" + U64(t.cause) + " epc=" + U64(t.epc) + " target=" +
             U64(t.target) + " priv=" + Dec(t.priv) + " v=" + Dec(t.v));
  CheckVsHandlerLog(reporter, phase, rr, 4, kVsCauseSti, kVsBase + 0xA00,
                    kVsStatusAfterTrapVs, "hierarchy VSTI");
}

// ============================================================================
// Scenario F: vs-timer-manual -- hvip.VSTIP injection versus the automatic
// source. First the manual path with the compare disarmed (pending, taken,
// hvip still shows the bit afterwards -- the trap did not consume it), then
// the automatic path with hvip.VSTIP clear (taken from the compare alone;
// hvip reads 0 afterwards and hip reads 0 once disarmed).
// ============================================================================
Program BuildTimerManual() {
  Program p;
  Asm& a = p.a;
  EmitBoot(a);
  a.LiBit(5, 63);
  a.Csrw(CSR_MENVCFG, 5);
  a.Li(5, BIT_MCOUNTEREN_TM);
  a.Csrw(CSR_MCOUNTEREN, 5);
  a.Li(5, BIT_MCOUNTEREN_TM);
  a.Csrw(CSR_HCOUNTEREN, 5);
  a.LiBit(5, 63);
  a.Csrw(CSR_HENVCFG, 5);
  a.Csrw(CSR_HTIMEDELTA, 0);      // vstime = mtime
  a.Li(5, kDisarmValue);
  a.Csrw(CSR_VSTIMECMP, 5);       // the automatic source is disarmed
  a.Li(5, BIT_VSTIP);
  a.Csrw(CSR_HIE, 5);
  a.Li(5, BIT_VSTIP);
  a.Csrw(CSR_HVIP, 5);            // the manual injection
  a.Li(5, kVsHandler);
  a.Csrw(CSR_VSTVEC, 5);
  a.Li(5, kHidelegAll);
  a.Csrw(CSR_HIDELEG, 5);
  a.Csrw(CSR_VSSTATUS, 0);
  a.Li(5, kVsBase);
  a.Csrw(CSR_MEPC, 5);
  a.Li(5, BIT_MPP_S | BIT_MPV);
  a.Csrw(CSR_MSTATUS, 5);
  a.Mret();
  a.Mark("m_park");
  a.JalSelf();

  EmitMStages(&p, {MStage::kFinishHvHip, MStage::kResumeMAt21,
                   MStage::kFinishHvHip, MStage::kResumeMAt21});
  EmitVsHandler(&p, VsDisarm::kVstimecmpDisarm, VsResume::kPlain);
  p.m_handler = p.a.Label("m_handler");

  // ---- VS 1 (masked): the manual source is visible and taken at the enable.
  while (a.pc() < kVsBase) a.Nop();
  a.Mark("vs_f1");
  a.Csrr(5, CSR_SIP);
  a.Li(6, kResAddr);
  a.Sd(5, 6, 0);                  // res0 = 0x20: manual VSTIP pending
  a.Nops(8);
  a.Li(20, 0);                    // stage 0 = store hvip/hip at [x22], M at x21
  a.Li(21, kVsBase + 0x200);
  a.Li(22, kResAddr + 8);
  a.Mark("bridge_f1");
  a.Csrw(CSR_HVIP, 6);            // TRAP 1: cause 22 -> M
  a.Mark("f1_dead");
  a.JalSelf();

  // ---- M: drop the manual bit, keep the enable, re-enter VS armed.
  while (a.pc() < kVsBase + 0x200) a.Nop();
  a.Mark("m_f2");
  a.Csrw(CSR_HVIP, 0);            // the manual source is gone
  a.Li(5, BIT_VSTIP);
  a.Csrw(CSR_HIE, 5);
  // vsstatus.SIE = 1: phase 2's automatic take happens in VS, and VS takes a
  // VS-level interrupt only through SIE (taken_in_vs = V & SIE). Phase 1 ran
  // masked so the manual source could not take early; re-enabling here is what
  // lets the arming write's own boundary take it at after_arm_f.
  a.Li(5, BIT_SIE);
  a.Csrw(CSR_VSSTATUS, 5);
  a.Li(5, kVsBase + 0x400);
  a.Csrw(CSR_MEPC, 5);
  a.Li(5, BIT_MPP_S | BIT_MPV);
  a.Csrw(CSR_MSTATUS, 5);
  a.Mret();
  a.Mark("m_dead");
  a.JalSelf();

  // ---- VS 2 (enabled): arm the compare at `time` -- the automatic take.
  while (a.pc() < kVsBase + 0x400) a.Nop();
  a.Mark("vs_f2");
  a.Csrr(6, CSR_TIME);            // V=1: mtime + 0
  a.Mark("arm_f");
  a.Csrw(CSR_STIMECMP, 6);       // TRAP 2: the automatic arm
  a.Mark("after_arm_f");
  a.Nops(8);
  a.Li(20, 2);                    // stage 2 = store hvip/hip at [x22], M at x21
  a.Li(21, kVsBase + 0x600);
  a.Li(22, kResAddr + 24);
  a.Mark("bridge_f2");
  a.Csrw(CSR_HVIP, 6);            // TRAP 3: cause 22 -> M
  a.Mark("f2_dead");
  a.JalSelf();

  // ---- M finish: read the injection state back and exit.
  while (a.pc() < kVsBase + 0x600) a.Nop();
  a.Mark("m_finish");
  EmitExit(a);
  return p;
}

void CheckTimerManual(mosaic::Reporter* reporter, const std::string& phase,
                      const RunRec& rr, const Program& prog) {
  auto Res = [&](size_t i) -> uint64_t { return i < rr.res.size() ? rr.res[i] : 0; };
  Expect(reporter, phase,
         "HV_TIMER_MANUAL_PENDING: hvip.VSTIP is pending with compare disarmed",
         Res(0) == BIT_VSTIP_S, "vsip=" + U64(Res(0)));
  Expect(reporter, phase,
         "the manual trap did not consume the software bit: hvip still reads "
         "VSTIP, and hip shows it too",
         Res(1) == BIT_VSTIP && Res(2) == BIT_VSTIP,
         "hvip=" + U64(Res(1)) + " hip=" + U64(Res(2)));
  Expect(reporter, phase,
         "the automatic take left hvip clear and, once disarmed, hip clear: "
         "the compare never wrote the software bit",
         Res(3) == 0 && Res(4) == 0,
         "hvip=" + U64(Res(3)) + " hip=" + U64(Res(4)));
  // The same named per-trap split as the hierarchy scenario: mepc names the
  // faulting instruction, so the bridge expectations are the labels on the
  // trapping csrws, and every detail carries the observed boundary fields.
  Expect(reporter, phase,
         "three traps: one bridge, the automatic take, one bridge",
         rr.traps.size() == 3,
         "traps=" + Dec(rr.traps.size()) +
             (rr.traps.empty() ? std::string()
                               : " first " + TrapFields(rr.traps[0])));
  if (rr.traps.size() != 3) return;
  Expect(reporter, phase,
         "the first trap is the bridge: the deliberate HS-level CSR access "
         "from VS",
         !rr.traps[0].is_irq && rr.traps[0].cause == kCauseVirtual &&
             rr.traps[0].epc == prog.a.Label("bridge_f1"),
         "want epc=" + U64(prog.a.Label("bridge_f1")) + " got " +
             TrapFields(rr.traps[0]));
  Expect(reporter, phase,
         "the second trap is the automatic take at the arming write with the "
         "virtual VSTI cause",
         rr.traps[1].is_irq && rr.traps[1].cause == kTrapVsti &&
             rr.traps[1].epc == prog.a.Label("after_arm_f") &&
             rr.traps[1].target == prog.vs_handler && rr.traps[1].v == 1,
         "want epc=" + U64(prog.a.Label("after_arm_f")) + " got " +
             TrapFields(rr.traps[1]));
  Expect(reporter, phase,
         "the third trap is the bridge: the second deliberate HS-level CSR "
         "access from VS",
         !rr.traps[2].is_irq && rr.traps[2].cause == kCauseVirtual &&
             rr.traps[2].epc == prog.a.Label("bridge_f2"),
         "want epc=" + U64(prog.a.Label("bridge_f2")) + " got " +
             TrapFields(rr.traps[2]));
  CheckQuietBefore(reporter, phase, rr, prog.a.Label("arm_f"), 1);
  CheckVsHandlerLog(reporter, phase, rr, 1, kVsCauseSti,
                    prog.a.Label("after_arm_f"), kVsStatusAfterTrapVs,
                    "automatic vstimecmp (manual phase 1 record)");
}

// ============================================================================
// Scenario G: vs-ext-vs -- hvip.VSEIP delivered to VS (hideleg[10]=1). The
// masked window stores vsip=0x200/vsie=0x200; the vsstatus.SIE enable is the
// arming boundary; vscause reads 9 in the handler.
// ============================================================================
Program BuildExtVs() {
  Program p;
  Asm& a = p.a;
  EmitBoot(a);
  a.Li(5, BIT_VSEIP);
  a.Csrw(CSR_HVIP, 5);
  a.Li(5, BIT_VSEIP);
  a.Csrw(CSR_HIE, 5);
  a.Li(5, kVsHandler);
  a.Csrw(CSR_VSTVEC, 5);
  a.Li(5, kHidelegAll);
  a.Csrw(CSR_HIDELEG, 5);
  a.Csrw(CSR_VSSTATUS, 0);
  a.Li(5, kVsBase);
  a.Csrw(CSR_MEPC, 5);
  a.Li(5, BIT_MPP_S | BIT_MPV);
  a.Csrw(CSR_MSTATUS, 5);
  a.Mret();
  a.Mark("m_park");
  a.JalSelf();

  EmitMStages(&p, {MStage::kResumeVs4});
  EmitVsHandler(&p, VsDisarm::kSieClear, VsResume::kPlain);
  p.m_handler = p.a.Label("m_handler");

  while (a.pc() < kVsBase) a.Nop();
  a.Mark("vs_entry");
  a.Csrr(5, CSR_SIP);
  a.Li(6, kResAddr);
  a.Sd(5, 6, 0);                  // res0 = 0x200
  a.Csrr(5, CSR_SIE);
  a.Sd(5, 6, 8);                  // res1 = 0x200
  a.Nops(12);
  a.Li(5, BIT_SIE);
  a.Mark("en_g");
  a.Csrs(CSR_SSTATUS, 5);         // TRAP: vscause 9, vsepc = after_en_g
  a.Mark("after_en_g");
  a.Nops(8);
  a.Csrw(CSR_SSTATUS, 0);
  EmitExit(a);
  return p;
}

void CheckExtVs(mosaic::Reporter* reporter, const std::string& phase,
                const RunRec& rr, const Program& prog) {
  auto Res = [&](size_t i) -> uint64_t { return i < rr.res.size() ? rr.res[i] : 0; };
  Expect(reporter, phase,
         "the injected VSEIP and its hie enable are visible through vsip/vsie",
         Res(0) == BIT_VSEIP_S && Res(1) == BIT_VSEIP_S,
         "vsip=" + U64(Res(0)) + " vsie=" + U64(Res(1)));
  Expect(reporter, phase, "exactly one interrupt was taken",
         rr.traps.size() == 1 && rr.traps[0].is_irq,
         "traps=" + Dec(rr.traps.size()));
  if (rr.traps.empty()) return;
  CheckQuietBefore(reporter, phase, rr, prog.a.Label("en_g"));
  CheckVsDelivery(reporter, phase, rr, prog, 0, kTrapVsei, prog.a.Label("after_en_g"), "VSEIP");
  CheckVsHandlerLog(reporter, phase, rr, 0, kVsCauseSei,
                    prog.a.Label("after_en_g"), kVsStatusAfterTrapVs, "VSEIP");
}

// ============================================================================
// Scenario H: vs-ext-hs -- the same injection with hideleg[10]=0 is taken in
// HS-mode instead: untranslated scause 10, sepc naming the interrupted VS PC,
// hstatus.SPV set by the entry, and vsstatus untouched (the HS handler reads
// it back). The handler clears hvip and srets; with SPV set the return
// re-enters VS at the interrupted PC.
// ============================================================================
Program BuildExtHs() {
  Program p;
  Asm& a = p.a;
  EmitBoot(a);
  a.Li(5, BIT_VSEIP);
  a.Csrw(CSR_HVIP, 5);
  a.Li(5, BIT_VSEIP);
  a.Csrw(CSR_HIE, 5);
  a.Csrw(CSR_HIDELEG, 0);         // hideleg[10] = 0: HS-destined
  a.Li(5, BIT_HSTATUS_SPV);
  a.Csrw(CSR_HSTATUS, 5);         // the HS sret re-enters VS
  a.Li(5, kHsHandler);
  a.Csrw(CSR_STVEC, 5);
  a.Li(5, BIT_SIE);
  a.Csrw(CSR_VSSTATUS, 5);
  a.Li(5, kVsBase);
  a.Csrw(CSR_MEPC, 5);
  a.Li(5, BIT_MPP_S | BIT_MPV);
  a.Csrw(CSR_MSTATUS, 5);
  a.Mret();
  a.Mark("m_park");
  a.JalSelf();

  EmitMStages(&p, {MStage::kResumeVs4});
  EmitVsHandler(&p, VsDisarm::kSieClear, VsResume::kPlain);  // (unused)
  EmitHsHandler(&p);
  p.m_handler = p.a.Label("m_handler");

  while (a.pc() < kVsBase) a.Nop();
  a.Mark("vs_entry");             // TRAP 1 at this first VS boundary -> HS
  a.Nops(8);
  EmitExit(a);
  return p;
}

void CheckExtHs(mosaic::Reporter* reporter, const std::string& phase,
                const RunRec& rr, const Program& prog) {
  Expect(reporter, phase,
         "exactly one trap: the VS-level external interrupt taken in HS",
         rr.traps.size() == 1, "traps=" + Dec(rr.traps.size()));
  if (rr.traps.empty()) return;
  const TrapRec& t = rr.traps[0];
  Expect(reporter, phase,
         "with hideleg[10] clear the interrupt is taken in HS with the "
         "*untranslated* cause 10",
         t.is_irq && t.cause == kTrapVsei,
         "cause=" + U64(t.cause) + " is_irq=" + Dec(t.is_irq ? 1 : 0));
  Expect(reporter, phase,
         "the trap names the interrupted VS PC and vectors through stvec",
         t.epc == prog.a.Label("vs_entry") && t.target == prog.hs_handler,
         "epc=" + U64(t.epc) + " target=" + U64(t.target) + " stvec=" +
             U64(prog.hs_handler));
  Expect(reporter, phase,
         "the boundary pulse carries the VS mode the interrupt interrupted "
         "(nominal S, V=1); the entry into HS clears V, which the sample scan "
         "below proves",
         t.v == 1 && t.priv == 1, "v=" + Dec(t.v) + " priv=" + Dec(t.priv));
  bool hs_seen = false, vs_again = false;
  for (const SampleRec& s : rr.samples) {
    if (s.cycle >= t.cycle && s.v == 0) hs_seen = true;
    if (s.cycle > t.cycle && s.v == 1) vs_again = true;
  }
  Expect(reporter, phase,
         "the hart observed V=0 in the HS handler and V=1 again after the "
         "SPV return",
         hs_seen && vs_again, "hs_seen=" + Dec(hs_seen ? 1 : 0) +
                                  " vs_again=" + Dec(vs_again ? 1 : 0));
  Expect(reporter, phase,
         "the HS handler logged the untranslated cause, the interrupted VS PC, "
         "and vsstatus with SIE still set: the HS entry left the VS frame alone",
         rr.log.size() >= 4 && rr.log[0] == kTrapVsei &&
             rr.log[1] == prog.a.Label("vs_entry") && rr.log[2] == 0 &&
             (rr.log[3] & kVsStatusFields) == BIT_SIE,
         "log cause=" + (rr.log.size() >= 4 ? U64(rr.log[0]) : std::string("-")) +
             " sepc=" + (rr.log.size() >= 4 ? U64(rr.log[1]) : std::string("-")) +
             " vsstatus=" +
             (rr.log.size() >= 4 ? U64(rr.log[3] & kVsStatusFields)
                                 : std::string("-")));
}

// ============================================================================
// Scenario I: m-mode-never -- with hvip/hie/hideleg fully armed and
// mstatus.MIE set, M-mode is never offered a VS-level interrupt: the three VS
// bits of mideleg are read-only one and the offer needs a less-privileged
// mode. A guard window, a hip read-back, and zero traps prove it.
// ============================================================================
Program BuildMNever() {
  Program p;
  Asm& a = p.a;
  EmitBoot(a);
  a.Li(5, kHidelegAll);
  a.Csrw(CSR_HVIP, 5);
  a.Li(5, kHidelegAll);
  a.Csrw(CSR_HIE, 5);
  a.Li(5, kHidelegAll);
  a.Csrw(CSR_HIDELEG, 5);
  a.Li(5, BIT_MIE_M);
  a.Csrs(CSR_MSTATUS, 5);         // mstatus.MIE = 1: the M global enable
  a.Li(5, kMHandler);
  a.Csrw(CSR_STVEC, 5);           // a delegated trap would land here
  a.Nops(32);                     // the guard window
  a.Csrr(5, CSR_HIP);
  a.Li(6, kResAddr);
  a.Sd(5, 6, 0);                  // res0: the pending view is 0x444
  a.Csrc(CSR_MSTATUS, 5);
  EmitExit(a);

  EmitMStages(&p, {MStage::kResumeHs4});
  EmitVsHandler(&p, VsDisarm::kVsipClear, VsResume::kPlain);  // (unused)
  p.m_handler = p.a.Label("m_handler");
  return p;
}

void CheckMNever(mosaic::Reporter* reporter, const std::string& phase,
                 const RunRec& rr) {
  auto Res = [&](size_t i) -> uint64_t { return i < rr.res.size() ? rr.res[i] : 0; };
  Expect(reporter, phase,
         "hip shows all three injected VS bits (hvip's, the compare disarmed)",
         Res(0) == kHidelegAll, "hip=" + U64(Res(0)));
  Expect(reporter, phase,
         "no interrupt was taken while executing in M-mode",
         rr.traps.empty(), "traps=" + Dec(rr.traps.size()));
  Expect(reporter, phase,
         "no interrupt was offered at any point of the M-mode run",
         rr.irq_offered_cycles == 0,
         "offered_cycles=" + Dec(rr.irq_offered_cycles));
}

// ============================================================================
// Scenario J: htimedelta-wrap -- positive, negative and wrapping vstime.
//
//   W1  htimedelta = -mtime  -> vstime = 0, compare 1: not pending (vsip 0)
//   W2  htimedelta = -mtime-1 -> vstime = 2^64-1 (wrap), compare 1: pending
//       under the unsigned comparison (vsip 0x20), and the arming htimedelta
//       write that made it pending happened in M;
//   W3  htimedelta = -mtime again -> disarmed (vsip 0);
//   W4  the wrap state re-armed with vsstatus.SIE set: the trap is taken at
//       the VS entry (vscause 5, vsepc = the entry PC), with hvip still zero
//       -- the automatic source.
// ============================================================================
Program BuildHtimedeltaWrap() {
  Program p;
  Asm& a = p.a;
  EmitBoot(a);
  a.LiBit(5, 63);
  a.Csrw(CSR_MENVCFG, 5);
  a.Li(5, BIT_MCOUNTEREN_TM);
  a.Csrw(CSR_MCOUNTEREN, 5);
  a.Li(5, BIT_MCOUNTEREN_TM);
  a.Csrw(CSR_HCOUNTEREN, 5);
  a.LiBit(5, 63);
  a.Csrw(CSR_HENVCFG, 5);
  a.Li(5, BIT_VSTIP);
  a.Csrw(CSR_HIE, 5);
  a.Li(5, kVsHandler);
  a.Csrw(CSR_VSTVEC, 5);
  a.Li(5, kHidelegAll);
  a.Csrw(CSR_HIDELEG, 5);
  a.Li(5, 1);
  a.Csrw(CSR_VSTIMECMP, 5);       // the compare sits at 1 for every phase
  // ---- W1: htimedelta = -mtime -> vstime = 0 < 1: not pending.
  a.Li(5, 0 - kMtime);
  a.Csrw(CSR_HTIMEDELTA, 5);
  a.Csrw(CSR_VSSTATUS, 0);
  a.Li(5, kVsBase);
  a.Csrw(CSR_MEPC, 5);
  a.Li(5, BIT_MPP_S | BIT_MPV);
  a.Csrw(CSR_MSTATUS, 5);
  a.Mret();
  a.Mark("m_park");
  a.JalSelf();

  EmitMStages(&p, {MStage::kResumeMAt21, MStage::kResumeMAt21,
                   MStage::kResumeMAt21, MStage::kFinishHvHipTdTime,
                   MStage::kResumeMAt21});
  EmitVsHandler(&p, VsDisarm::kSieClear, VsResume::kPlain);
  p.m_handler = p.a.Label("m_handler");

  // ---- VS W1 (masked).
  while (a.pc() < kVsBase) a.Nop();
  a.Mark("vs_w1");
  a.Csrr(5, CSR_SIP);
  a.Li(6, kResAddr);
  a.Sd(5, 6, 0);                  // res0 = 0
  a.Nops(6);
  a.Mark("bridge_w1");
  a.Li(20, 0);
  a.Li(21, kVsBase + 0x200);
  a.Csrw(CSR_HVIP, 6);            // bridge 1 -> M at kMStageW2
  a.Mark("w1_dead");
  a.JalSelf();

  // ---- M W2: wrap vstime to 2^64-1; the compare at 1 pends (unsigned).
  while (a.pc() < kVsBase + 0x200) a.Nop();
  a.Mark("m_w2");
  a.Li(5, 0 - kMtime - 1);
  a.Csrw(CSR_HTIMEDELTA, 5);
  a.Csrw(CSR_VSSTATUS, 0);
  a.Li(5, kVsBase + 0x400);
  a.Csrw(CSR_MEPC, 5);
  a.Li(5, BIT_MPP_S | BIT_MPV);
  a.Csrw(CSR_MSTATUS, 5);
  a.Mret();
  a.Mark("m_dead1");
  a.JalSelf();

  // ---- VS W2 (masked): the wrapped vstime is pending.
  while (a.pc() < kVsBase + 0x400) a.Nop();
  a.Mark("vs_w2");
  a.Csrr(5, CSR_SIP);
  a.Li(6, kResAddr);
  a.Sd(5, 6, 8);                  // res1 = 0x20
  a.Nops(6);
  a.Mark("bridge_w2");
  a.Li(20, 1);
  a.Li(21, kVsBase + 0x600);
  a.Csrw(CSR_HVIP, 6);            // bridge 2 -> M at kMStageW3
  a.Mark("w2_dead");
  a.JalSelf();

  // ---- M W3: negative delta moves vstime back below the compare.
  while (a.pc() < kVsBase + 0x600) a.Nop();
  a.Mark("m_w3");
  a.Li(5, 0 - kMtime);
  a.Csrw(CSR_HTIMEDELTA, 5);
  a.Csrw(CSR_VSSTATUS, 0);
  a.Li(5, kVsBase + 0x800);
  a.Csrw(CSR_MEPC, 5);
  a.Li(5, BIT_MPP_S | BIT_MPV);
  a.Csrw(CSR_MSTATUS, 5);
  a.Mret();
  a.Mark("m_dead2");
  a.JalSelf();

  // ---- VS W3 (masked): disarmed again.
  while (a.pc() < kVsBase + 0x800) a.Nop();
  a.Mark("vs_w3");
  a.Csrr(5, CSR_SIP);
  a.Li(6, kResAddr);
  a.Sd(5, 6, 16);                 // res2 = 0
  a.Nops(6);
  a.Mark("bridge_w3");
  a.Li(20, 2);
  a.Li(21, kVsBase + 0xA00);
  a.Csrw(CSR_HVIP, 6);            // bridge 3 -> M at kMStageW4
  a.Mark("w3_dead");
  a.JalSelf();

  // ---- M W4: the wrap state again, this time with SIE set: take it.
  while (a.pc() < kVsBase + 0xA00) a.Nop();
  a.Mark("m_w4");
  a.Li(5, 0 - kMtime - 1);
  a.Csrw(CSR_HTIMEDELTA, 5);
  a.Li(5, BIT_SIE);
  a.Csrw(CSR_VSSTATUS, 5);
  a.Li(5, kVsBase + 0xC00);
  a.Csrw(CSR_MEPC, 5);
  a.Li(5, BIT_MPP_S | BIT_MPV);
  a.Csrw(CSR_MSTATUS, 5);
  a.Mret();
  a.Mark("m_dead3");
  a.JalSelf();

  // ---- VS W4: the trap at the entry; the handler clears the enable (the
  // compare cannot be disarmed past a wrapped vstime), then the bridge reads
  // the injection state back in M.
  while (a.pc() < kVsBase + 0xC00) a.Nop();
  a.Mark("vs_w4");
  a.Nops(6);
  a.Mark("bridge_w4");
  a.Li(20, 3);
  a.Li(21, kVsBase + 0xE00);
  a.Li(22, kResAddr + 24);
  a.Csrw(CSR_HVIP, 6);            // bridge 4 -> M finish
  a.Mark("w4_dead");
  a.JalSelf();

  while (a.pc() < kVsBase + 0xE00) a.Nop();
  a.Mark("m_finish");
  EmitExit(a);
  return p;
}

void CheckHtimedeltaWrap(mosaic::Reporter* reporter, const std::string& phase,
                         const RunRec& rr, const Program& prog) {
  auto Res = [&](size_t i) -> uint64_t { return i < rr.res.size() ? rr.res[i] : 0; };
  Expect(reporter, phase,
         "HV_TIMER_OFFSET_ZERO: vstime is zero with compare1: not pending",
         Res(0) == 0, "vsip=" + U64(Res(0)));
  Expect(reporter, phase,
         "HV_TIMER_UNSIGNED_WRAP: wrapped vstime is pending under unsigned compare",
         Res(1) == BIT_VSTIP_S, "vsip=" + U64(Res(1)));
  Expect(reporter, phase,
         "the negative delta moved vstime back below the compare: disarmed",
         Res(2) == 0, "vsip=" + U64(Res(2)));
  Expect(reporter, phase,
         "the wrap take was the automatic source: hvip stayed zero, hip shows "
         "the level, htimedelta and the host time read back",
         Res(3) == 0 && Res(4) == BIT_VSTIP &&
             Res(5) == (0 - kMtime - 1) && Res(6) == kMtime,
         "hvip=" + U64(Res(3)) + " hip=" + U64(Res(4)) + " htimedelta=" +
             U64(Res(5)) + " time=" + U64(Res(6)));
  Expect(reporter, phase,
         "four bridges and exactly one interrupt, the wrap take at the VS "
         "entry",
         rr.traps.size() == 5 && rr.traps[3].is_irq &&
             rr.traps[3].cause == kTrapVsti && rr.traps[3].epc == kVsBase + 0xC00 &&
             rr.traps[3].target == prog.vs_handler && rr.traps[3].v == 1 &&
             rr.traps[3].priv == 1,
         "traps=" + Dec(rr.traps.size()) +
             (rr.traps.size() == 5
                  ? " irq cause=" + U64(rr.traps[3].cause) + " epc=" +
                        U64(rr.traps[3].epc)
                  : std::string()));
  if (rr.traps.size() != 5) return;
  // Log records: bridges at 0/1/2, the interrupt at 3, the last bridge at 4.
  CheckVsHandlerLog(reporter, phase, rr, 3, kVsCauseSti, kVsBase + 0xC00,
                    kVsStatusAfterTrapVs, "wrap VSTI");
  // The four bridges are the M-logged entries 0/1/2/4; entry 3 is the VSTI's
  // VS record, whose vscause is CheckVsHandlerLog's assertion above. An entry
  // cause sits at 4*i.
  Expect(reporter, phase,
         "every bridge logged the virtual instruction exception",
         rr.log.size() == 20 && rr.log[0] == kCauseVirtual &&
             rr.log[4] == kCauseVirtual && rr.log[8] == kCauseVirtual &&
             rr.log[16] == kCauseVirtual,
         "log_count=" + Dec(rr.log_count) +
             (rr.log.size() >= 20
                  ? " log0=" + U64(rr.log[0]) + " log4=" + U64(rr.log[4]) +
                        " log8=" + U64(rr.log[8]) + " log12=" +
                        U64(rr.log[12]) + " log16=" + U64(rr.log[16])
                  : std::string()));
}

// ============================================================================
// Scenario drivers
// ============================================================================
void RunCase(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
             const Geometry& g) {
  {
    const Program prog = BuildSoftEnable(true);
    const Program twin = BuildSoftEnable(false);
    const RunRec rr = RunOnce(dut, reporter, g, prog, "vs-soft-enable", 2);
    const RunRec rr_twin =
        RunOnce(dut, reporter, g, twin, "vs-soft-enable-twin", 2);
    CheckSoftEnable(reporter, "vs-soft-enable", rr, prog, true);
    CheckSoftEnable(reporter, "vs-soft-enable-twin", rr_twin, twin, false);
    CheckArmCompetitor(reporter, "vs-soft-enable", rr, rr_twin,
                       prog.a.Label("en1"), prog.a.Label("after_en1"),
                       "csrw sie that sets hie.VSSIE");
    std::printf("  vs-soft-enable: %s cycles=%s traps=%zu twin_traps=%zu\n",
                U64(prog.a.Label("en1")).c_str(), Dec(rr.cycles).c_str(),
                rr.traps.size(), rr_twin.traps.size());
  }
  {
    const Program prog = BuildSoftInject(true);
    const Program twin = BuildSoftInject(false);
    const RunRec rr = RunOnce(dut, reporter, g, prog, "vs-soft-inject", 1);
    const RunRec rr_twin =
        RunOnce(dut, reporter, g, twin, "vs-soft-inject-twin", 1);
    CheckSoftInject(reporter, "vs-soft-inject", rr, prog, true);
    CheckSoftInject(reporter, "vs-soft-inject-twin", rr_twin, twin, false);
    CheckArmCompetitor(reporter, "vs-soft-inject", rr, rr_twin,
                       prog.a.Label("inj"), prog.a.Label("after_inj"),
                       "vsip self-injection write");
    std::printf("  vs-soft-inject: %s cycles=%s traps=%zu twin_traps=%zu\n",
                U64(prog.a.Label("inj")).c_str(), Dec(rr.cycles).c_str(),
                rr.traps.size(), rr_twin.traps.size());
  }
  {
    const Program prog = BuildSoftVu();
    const RunRec rr = RunOnce(dut, reporter, g, prog, "vs-soft-vu", 7);
    CheckSoftVu(reporter, "vs-soft-vu", rr, prog);
    std::printf("  vs-soft-vu: cycles=%s traps=%zu\n", Dec(rr.cycles).c_str(),
                rr.traps.size());
  }
  {
    const Program prog = BuildTimerAuto(true);
    const Program twin = BuildTimerAuto(false);
    const RunRec rr = RunOnce(dut, reporter, g, prog, "vs-timer-auto", 2);
    const RunRec rr_twin =
        RunOnce(dut, reporter, g, twin, "vs-timer-auto-twin", 2);
    CheckTimerAuto(reporter, "vs-timer-auto", rr, prog, true);
    CheckTimerAuto(reporter, "vs-timer-auto-twin", rr_twin, twin, false);
    CheckArmCompetitor(reporter, "vs-timer-auto", rr, rr_twin,
                       prog.a.Label("arm_t"), prog.a.Label("after_arm_t"),
                       "vstimecmp equality arm");
    std::printf("  vs-timer-auto: %s cycles=%s traps=%zu twin_traps=%zu\n",
                U64(prog.a.Label("arm_t")).c_str(), Dec(rr.cycles).c_str(),
                rr.traps.size(), rr_twin.traps.size());
  }
  {
    const Program prog = BuildStceHierarchy();
    const RunRec rr = RunOnce(dut, reporter, g, prog, "vs-stce-hierarchy", 4);
    CheckStceHierarchy(reporter, "vs-stce-hierarchy", rr, prog);
    std::printf("  vs-stce-hierarchy: cycles=%s traps=%zu\n",
                Dec(rr.cycles).c_str(), rr.traps.size());
  }
  {
    const Program prog = BuildTimerManual();
    const RunRec rr = RunOnce(dut, reporter, g, prog, "vs-timer-manual", 5);
    CheckTimerManual(reporter, "vs-timer-manual", rr, prog);
    std::printf("  vs-timer-manual: cycles=%s traps=%zu\n",
                Dec(rr.cycles).c_str(), rr.traps.size());
  }
  {
    const Program prog = BuildExtVs();
    const RunRec rr = RunOnce(dut, reporter, g, prog, "vs-ext-vs", 2);
    CheckExtVs(reporter, "vs-ext-vs", rr, prog);
    std::printf("  vs-ext-vs: cycles=%s traps=%zu\n", Dec(rr.cycles).c_str(),
                rr.traps.size());
  }
  {
    const Program prog = BuildExtHs();
    const RunRec rr = RunOnce(dut, reporter, g, prog, "vs-ext-hs", 0);
    CheckExtHs(reporter, "vs-ext-hs", rr, prog);
    std::printf("  vs-ext-hs: cycles=%s traps=%zu\n", Dec(rr.cycles).c_str(),
                rr.traps.size());
  }
  {
    const Program prog = BuildMNever();
    const RunRec rr = RunOnce(dut, reporter, g, prog, "m-mode-never", 1);
    CheckMNever(reporter, "m-mode-never", rr);
    std::printf("  m-mode-never: cycles=%s traps=%zu\n", Dec(rr.cycles).c_str(),
                rr.traps.size());
  }
  {
    const Program prog = BuildHtimedeltaWrap();
    const RunRec rr =
        RunOnce(dut, reporter, g, prog, "htimedelta-wrap", 7);
    CheckHtimedeltaWrap(reporter, "htimedelta-wrap", rr, prog);
    std::printf("  htimedelta-wrap: cycles=%s traps=%zu\n",
                Dec(rr.cycles).c_str(), rr.traps.size());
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
    if (g.reset_vector != kProgM) {
      Fail("geometry",
           "the reset vector is not 0x80000000 but " + U64(g.reset_vector));
    }
    if (g.has_s == 0 || g.has_u == 0) {
      Fail("profile",
           "this case needs a profile with S and U modes (it is registered "
           "for p3)");
    }
    if (g.retire_width < 2) {
      Fail("profile",
           "the boundary this case proves needs a two-wide retire, the "
           "profile has " + Dec(g.retire_width));
    }
    std::printf("%s: geometry retire_width=%u rob=%u\n", case_id.c_str(),
                g.retire_width, g.rob_entries);

    if (case_id == "hypervisor.core_interrupt_boundary") {
      RunCase(&dut, &reporter, g);
    } else {
      Fail("usage",
           "this driver owns CASE=hypervisor.core_interrupt_boundary, not " +
               case_id);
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
