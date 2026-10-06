// ============================================================================
// tb_pointer_masking.cpp -- CASE=pointer_mask.supm_ssnpm, work package I-094.
//
// The card implements the mandatory RVA23U64/S64 pointer-masking set: Supm
// (user-mode pointer masking as an execution environment) and Ssnpm (the
// supervisor-level control that installs it), with PMLEN=0 and PMLEN=7. The
// source is the ratified RISC-V Pointer Masking Extensions v1.0.0 in the
// RISC-V Ratified Specifications Library v20260120 (src/priv/zpm.html), read
// with src/priv/supervisor.html's senvcfg clause:
//
//   * 17.1.2.7 -- Ssnpm provides pointer masking "for the next lower privilege
//     mode (U-mode), and for VS- and VU-modes if the H extension is present",
//     controlled by senvcfg.PMM (henvcfg.PMM under H). Supm/Sspm are execution
//     environment names with no hardware of their own. (So this card does NOT
//     implement Smnpm, which is menvcfg.PMM for S/HS, or Smmpm, which is
//     mseccfg.PMM for M -- neither is in the ladder's Supm/Ssnpm obligation.)
//   * 17.1.2.2 -- the "ignore" transform: for a virtual effective address,
//     replace the upper PMLEN bits with the sign extension of bit
//     XLEN-PMLEN-1; for a physical address (including guest-physical, and every
//     case except an active satp.MODE != Bare) replace them with zero.
//   * 17.1.2.6 -- the accesses covered are explicit loads/stores/atomics/FP
//     loads-stores/compressed/vector/CMO; instruction fetch and page-table walks
//     are NOT covered. MPRV applies the effective privilege's setting. And the
//     hardware writes the *transformed* address to stval/mtval.
//
// What this driver checks, per scenario, all in M-mode with MPRV=1 and MPP=U so
// the data access is an architectural U-mode access (the effective mode the
// spec says the setting follows) with satp=Bare, where the transform is the
// physical zero-extension:
//
//   disabled  senvcfg.PMM=00. The tagged effective address 0xFE00_0000_8000_1238
//             is NOT transformed, so it falls outside the PMP-allowed RAM and
//             the load raises a load access fault whose mtval is the *tagged*
//             address. That is "masking off leaves addresses untouched,
//             including an address with nonzero upper bits that would
//             otherwise fault".
//   enabled   senvcfg.PMM=10 (PMLEN=7). The same tagged address is zero-extended
//             to 0x0000_0000_8000_1238, the load reaches RAM there and reads the
//             planted word, and the accepted data-bus transaction carries the
//             transformed address -- the effective address the CPU used. A
//             second load from the untagged 0x0000_0000_8000_1300 shows the
//             boundary: bits 63:57 already zero are untouched. A tagged store
//             shows the same transform on the store path.
//   masked_unmapped
//             senvcfg.PMM=10 and an address whose transformed value
//             0x0000_0000_DEAD_B000 lies in no region: pointer masking is a pure
//             arithmetic transform, so the access then takes an ordinary load
//             access fault and the hardware writes the *transformed* address to
//             mtval (Zpm 17.1.2.6: "pointer masking, when applicable, is applied
//             for hardware writes to a CSR (e.g., ... the transformed address to
//             stval)").
//   legality  senvcfg.PMM is WARL. Writing the reserved 01 and the
//             unimplemented PMLEN=16 encoding 11 must not read back; both
//             canonicalise to 00 (this profile implements PMLEN 0 and 7 only).
//             Writing 10 reads back 10, and 00 reads back 00.
//   vector    the spec's covered set includes "All vector load and store
//             instructions in the ratified RVV 1.0 spec" (Zpm 17.1.2.6). Under
//             the same U-mode + PMLEN=7 configuration, a vle32.v from the tagged
//             0xFE00_0000_8000_1238 reads the planted words from the masked
//             0x0000_0000_8000_1238, and a vse32.v to the tagged
//             0xFE00_0000_8000_3000 lands at the masked 0x0000_0000_8000_3000;
//             the accepted bus transactions carry the transformed beats and never
//             the tagged addresses.
//
// -------------------------------------------------------------- how it runs
//
// Three directed programs, one per scenario, each on a fresh reset. Every
// program sets mtvec to a handler that records mcause/mtval into a RAM frame, so
// an unexpected trap is observable rather than fatal; a normal run records its
// results into the same frame and writes tohost. The check reads the frame back
// and, where it matters, the data-bus transaction log (DataMem::txns()), which
// preserves the exact accepted address the CPU presented.
//
// ---------------------------------------------------------------- controls
//
// tools/run_pointer_masking_controls.py rebuilds each of these from an empty
// directory and requires exit 1 with the named check:
//
//   MOSAIC_CORE_MUTANT_PMM_IGNORE   the data path ignores senvcfg.PMM, so the
//                                   enabled case's tagged load faults instead of
//                                   reaching the masked address.
//   MOSAIC_CORE_MUTANT_PMM_ALWAYS   the data path transforms every access
//                                   regardless of PMM and privilege, so the
//                                   disabled case's tagged load stops faulting.
//   MOSAIC_CSR_MUTANT_PMM_NO_WARL   senvcfg.PMM accepts the reserved and the
//                                   unimplemented encodings, so the legality
//                                   case's read-back names an undefined PMM.
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <map>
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
// Constants: the profile's frozen platform, the scenario addresses, and the two
// planted words.
// --------------------------------------------------------------------------
constexpr uint64_t kRamBase   = MOSAIC_RESET_VECTOR;   // 0x8000_0000
constexpr uint64_t kToHost    = MOSAIC_TOHOST;         // 0x8000_1000
constexpr uint64_t kFrame     = 0x80002000;            // RAM, result frame
constexpr uint64_t kMagic1At  = 0x80001238;            // tagged load's target
constexpr uint64_t kMagic2At  = 0x80001300;            // untagged control load
constexpr uint64_t kStoreAt   = 0x80001400;            // tagged store's target
constexpr uint64_t kTagged1   = 0xFE00000080001238ull; // bits 63:57 = 0x7F
constexpr uint64_t kTagged2   = 0xFE00000080001400ull; // store: same tag
constexpr uint64_t kTagged3   = 0xFE000000DEADB000ull; // masks to unmapped
constexpr uint64_t kMasked3   = 0x00000000DEADB000ull; // no region covers this
constexpr uint64_t kMagic1    = 0x1122334455667788ull;
constexpr uint64_t kMagic2    = 0x99AABBCCDDEEFF00ull;
constexpr uint64_t kStoreVal  = 0xCAFEBABE00001234ull;
constexpr uint64_t kNoFault   = 0xDEADull;   // written when the access did not trap
constexpr uint64_t kTrapSent  = 0xBAD0ull;   // written by the handler if it ran

// Vector scenario: a tagged load base that masks to RAM, and a tagged store
// base that masks to a second RAM frame. EEW=32, m1, VLEN=128 -> vl = 4.
constexpr uint64_t kVecLoadAt       = 0x80001238;
constexpr uint64_t kVecStoreAt      = 0x80003000;
constexpr uint64_t kTaggedVecLoad   = 0xFE00000080001238ull;
constexpr uint64_t kTaggedVecStore  = 0xFE00000080003000ull;
constexpr uint32_t kVecW[4] = {0x11111111u, 0x22222222u, 0x33333333u, 0x44444444u};
constexpr uint64_t kMstatusVecInit  = (1ull << 9);            // VS = Initial
constexpr uint64_t kMstatusVecDirtyMprvU = (3ull << 9) | (1ull << 17);  // VS=Dirty, MPRV, MPP=U

// PMP entry 0: a NAPOT region covering the 2 MiB RAM at 0x8000_0000 with R/W/X
// for U-mode, so a U-mode effective access to RAM is allowed and one outside it
// is refused. (n trailing ones encode 2^(n+3) bytes; 2 MiB -> n=18.)
constexpr uint64_t kPmpAddr0 = (kRamBase >> 2) | ((1ull << 18) - 1ull);
constexpr uint64_t kPmpCfg0  = 0x1F;   // L=0, A=NAPOT(3), X|W|R

constexpr uint32_t kCrMstatus = 0x300, kCrMtvec = 0x305, kCrSenvcfg = 0x10A,
                   kCrPmpcfg0 = 0x3A0, kCrPmpaddr0 = 0x3B0,
                   kCrMcause = 0x342, kCrMtval = 0x343;
constexpr uint64_t kMstatusMprvU = (1ull << 17);   // MPRV=1, MPP=U (00)
constexpr uint64_t kExcLoadAccess = 5;

constexpr int kResetCycles = 4;
constexpr uint64_t kProgramCycles = 400000;
constexpr uint64_t kStallCycles = 40000;
constexpr uint64_t kMtimeBase = 0x100000000ull;

// Register aliases.
constexpr uint32_t X0 = 0, T0 = 5, T1 = 6, T2 = 7, A0 = 10, A1 = 11, A2 = 12,
                   A3 = 13, A4 = 14, A5 = 15, T6 = 31;

std::string U64(uint64_t v) { return mosaic::Hex(v); }
std::string Dec(uint64_t v) { return std::to_string(v); }
bool Debug() { return std::getenv("PM_DEBUG") != nullptr; }

struct Failure {
  std::string what;
};

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw Failure{where + ": " + detail};
}

// ============================================================================
// The instruction image and a small assembler
// ============================================================================
class ProgImage {
 public:
  void Put(uint64_t addr, uint32_t word) { words_[addr] = word; }
  uint32_t Word(uint64_t addr) const {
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
  static uint32_t J(int32_t imm, uint32_t rd) {
    const uint32_t u = static_cast<uint32_t>(imm);
    return (((u >> 31) & 1u) << 31) | (((u >> 12) & 0xFFu) << 12) |
           (((u >> 20) & 1u) << 20) | (((u >> 21) & 0x3FFu) << 21) | (rd << 7) |
           0x6Fu;
  }

  void Emit(uint32_t w) { words_.push_back(w); }
  void Addi(uint32_t rd, uint32_t rs1, int32_t imm) { Emit(I(imm, rs1, 0, rd, 0x13)); }
  void Or(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0, rs2, rs1, 6, rd, 0x33)); }
  void Slli(uint32_t rd, uint32_t rs1, uint32_t sh) { Emit(I(static_cast<int32_t>(sh), rs1, 1, rd, 0x13)); }
  void Srli(uint32_t rd, uint32_t rs1, uint32_t sh) { Emit(I(static_cast<int32_t>(sh), rs1, 5, rd, 0x13)); }
  void Lui(uint32_t rd, uint32_t imm20) { Emit(U(imm20, rd, 0x37)); }
  void Ld(uint32_t rd, uint32_t rs1, int32_t imm) { Emit(I(imm, rs1, 3, rd, 0x03)); }
  void Sd(uint32_t rs2, uint32_t rs1, int32_t imm) { Emit(S(imm, rs2, rs1, 3, 0x23)); }
  void Csrrw(uint32_t rd, uint32_t csr, uint32_t rs1) {
    Emit(I(static_cast<int32_t>(csr), rs1, 1, rd, 0x73));
  }
  void Csrrs(uint32_t rd, uint32_t csr, uint32_t rs1) {
    Emit(I(static_cast<int32_t>(csr), rs1, 2, rd, 0x73));
  }
  void JalSelf() { Emit(0x0000006Fu); }

  // ------------------------------------------------------------ V encodings
  // vsetvli rd, rs1, vtypei; vtypei is insn[30:20], bit 31 clear for this form.
  void Vsetvli(uint32_t rd, uint32_t rs1, uint32_t vtypei) {
    Emit(((vtypei & 0x7FFu) << 20) | (rs1 << 15) | (7u << 12) | (rd << 7) | 0x57);
  }
  // vle32.v / vse32.v: unit-stride, EEW=32 (funct3 110), unmasked (vm=1).
  void Vle32(uint32_t vd, uint32_t rs1) {
    Emit((1u << 25) | (rs1 << 15) | (6u << 12) | (vd << 7) | 0x07);
  }
  void Vse32(uint32_t vs3, uint32_t rs1) {
    Emit((1u << 25) | (rs1 << 15) | (6u << 12) | (vs3 << 7) | 0x27);
  }

  // A 32-bit constant zero-extended into a 64-bit register. `lui` sign-extends,
  // so the trailing shift pair clears bits 63:32.
  void Li32(uint32_t rd, uint32_t v) {
    if (v <= 0x7FFu) {
      Addi(rd, 0, static_cast<int32_t>(v));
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
  void Li64(uint32_t rd, uint64_t v, uint32_t scratch) {
    Li32(rd, static_cast<uint32_t>(v >> 32));
    Slli(rd, rd, 32);
    Li32(scratch, static_cast<uint32_t>(v));
    Or(rd, rd, scratch);
  }

  // Labels. A code label records its own PC; a data label records an absolute
  // address, so `la` can name either.
  void CodeLabel(const std::string& name) { labels_[name] = pc(); }
  void DataLabel(const std::string& name, uint64_t addr) { labels_[name] = addr; }
  uint64_t LabelAddr(const std::string& name) const { return labels_.at(name); }

  // `la rd, label` = auipc rd, hi(pcrel); addi rd, rd, lo(pcrel).
  void La(uint32_t rd, const std::string& label) {
    const size_t at = words_.size();
    Emit(U(0, rd, 0x17));
    Addi(rd, rd, 0);
    fixups_.push_back(Fixup{at, label, 0});
  }

  void Resolve() {
    for (const Fixup& f : fixups_) {
      const uint64_t here = base_ + 4ull * f.idx;
      const int64_t rel = static_cast<int64_t>(LabelAddr(f.label)) -
                          static_cast<int64_t>(here);
      const uint32_t hi = static_cast<uint32_t>((rel + 0x800) >> 12);
      const int32_t lo = static_cast<int32_t>(rel - (static_cast<int64_t>(hi) << 12));
      const uint32_t addi = words_[f.idx + 1];
      const uint32_t rd = (addi >> 7) & 0x1Fu;
      const uint32_t rs1 = (addi >> 15) & 0x1Fu;
      words_[f.idx]     = U(hi, rd, 0x17);
      words_[f.idx + 1] = I(lo, rs1, 0, rd, 0x13);
    }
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

 private:
  struct Fixup {
    size_t idx;
    std::string label;
    int kind;   // 0 = auipc+addi pair
  };
  uint64_t base_;
  std::vector<uint32_t> words_;
  std::map<std::string, uint64_t> labels_;
  std::vector<Fixup> fixups_;
};

// ============================================================================
// The instruction port (fixed latency 1), serving the image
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

// ============================================================================
// The harness
// ============================================================================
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

  // A failed check records the failure and aborts the run with a named first
  // failure, so the control script can require that exact text.
  void Check(const std::string& what, bool ok, const std::string& detail) {
    reporter_->Check(ok, phase_ + ": " + what + (ok ? "" : " -- " + detail));
    if (!ok) Fail(phase_ + " at cycle " + Dec(cycles_), what + ": " + detail);
  }

  void Reset(int cycles) {
    for (int i = 0; i < cycles; i++) Cycle(true);
  }

  void Cycle(bool rst) {
    if (cycles_ >= max_cycles_) {
      Fail(phase_ + " at cycle " + Dec(cycles_),
           "max-cycles (" + Dec(max_cycles_) + ") exhausted");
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
      imem_.Accept(dut_->imem_req_addr_o, dut_->imem_req_id_o, dut_->imem_req_epoch_o);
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
      TrampCapture();
    }
    ProgressCheck();
  }

  void TrampCapture() {
    Trap t;
    t.cause = dut_->o_trap_cause_o;
    t.tval = dut_->o_trap_tval_o;
    t.epc = dut_->o_trap_epc_o;
    traps_.push_back(t);
    if (dut_->o_trap_is_irq_o != 0) {
      Fail(phase_ + " at cycle " + Dec(cycles_),
           "an interrupt was taken; the case drives none");
    }
    if (Debug() && traps_.size() <= 8) {
      std::printf("    [trap %zu] cycle=%llu cause=%s tval=%s epc=%s\n",
                  traps_.size(), static_cast<unsigned long long>(cycles_),
                  U64(t.cause).c_str(), U64(t.tval).c_str(), U64(t.epc).c_str());
    }
  }

  void ProgressCheck() {
    const uint32_t commit = dut_->o_commit_o;
    if (commit != last_commit_ || dut_->o_trap_valid_o != 0) {
      last_commit_ = commit;
      last_progress_ = cycles_;
      return;
    }
    if (cycles_ - last_progress_ > kStallCycles) {
      Fail(phase_ + " at cycle " + Dec(cycles_), "stalled");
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
  std::vector<Trap> traps_;
};

// ============================================================================
// Program construction
// ============================================================================
// The shared prologue: point mtvec at the handler, install the U-mode PMP entry,
// and drop MPRV/MPP to U for the data accesses that follow.
void EmitEntry(Asm* a) {
  a->La(T2, "handler");
  a->Csrrw(X0, kCrMtvec, T2);
  a->Li32(T0, static_cast<uint32_t>(kPmpAddr0));
  a->Csrrw(X0, kCrPmpaddr0, T0);
  a->Li32(T0, static_cast<uint32_t>(kPmpCfg0));
  a->Csrrw(X0, kCrPmpcfg0, T0);
}

// Write senvcfg.PMM (the value already shifted into bits 33:32 in T0).
void EmitSetPmm(Asm* a, uint32_t value) {
  a->Li32(T0, value);
  a->Slli(T0, T0, 32);
  a->Csrrw(X0, kCrSenvcfg, T0);
}

// Drop MPRV so the exit stores are ordinary M-mode accesses.
void EmitClearMprv(Asm* a) { a->Csrrw(X0, kCrMstatus, X0); }

void EmitExit(Asm* a) {
  a->La(A5, "tohost");
  a->Li32(T0, 1);
  a->Sd(T0, A5, 0);
  a->JalSelf();
}

// The handler records mcause/mtval into the frame and exits, so an unexpected
// trap is observable as the frame's first word being the trap cause.
void EmitHandler(Asm* a) {
  a->CodeLabel("handler");
  a->Csrrw(X0, kCrMstatus, X0);        // clear MPRV; the handler is M-mode
  a->Csrrs(A2, kCrMcause, X0);
  a->Csrrs(A3, kCrMtval, X0);
  a->La(A4, "frame");
  a->Sd(A2, A4, 0);
  a->Sd(A3, A4, 8);
  EmitExit(a);
}

ProgImage BuildDisabled() {
  Asm a(kRamBase);
  a.DataLabel("frame", kFrame);
  a.DataLabel("tohost", kToHost);
  EmitEntry(&a);
  EmitSetPmm(&a, 0);                              // PMM = 00, disabled
  a.Li32(T0, static_cast<uint32_t>(kMstatusMprvU));   // MPRV=1, MPP=U
  a.Csrrw(X0, kCrMstatus, T0);
  a.Li64(A0, kTagged1, T6);                       // 0xFE00_0000_8000_1238
  a.Ld(A1, A0, 0);                                // must fault
  // No-fault path: record the sentinel so the check can tell the difference.
  a.Li32(T0, static_cast<uint32_t>(kNoFault));
  a.La(A4, "frame");
  a.Sd(T0, A4, 0);
  a.Sd(T0, A4, 8);
  EmitExit(&a);
  EmitHandler(&a);
  a.Resolve();
  ProgImage image;
  a.Finish(&image);
  return image;
}

ProgImage BuildEnabled() {
  Asm a(kRamBase);
  a.DataLabel("frame", kFrame);
  a.DataLabel("tohost", kToHost);
  EmitEntry(&a);
  EmitSetPmm(&a, 2);                              // PMM = 10, PMLEN=7
  a.Li32(T0, static_cast<uint32_t>(kMstatusMprvU));
  a.Csrrw(X0, kCrMstatus, T0);
  a.Li64(A0, kTagged1, T6);                       // tagged -> 0x8000_1238
  a.Li32(A1, static_cast<uint32_t>(kMagic2At));   // untagged control address
  a.Ld(A2, A0, 0);                                // transformed, reads MAGIC1
  a.Ld(A3, A1, 0);                                // untouched, reads MAGIC2
  a.Li64(A1, kTagged2, T6);                       // tagged store -> 0x8000_1400
  a.Li64(T1, kStoreVal, T6);
  a.Sd(T1, A1, 0);                                // transformed store
  EmitClearMprv(&a);
  a.La(A4, "frame");
  a.Sd(A2, A4, 0);
  a.Sd(A3, A4, 8);
  EmitExit(&a);
  EmitHandler(&a);
  a.Resolve();
  ProgImage image;
  a.Finish(&image);
  return image;
}

ProgImage BuildMaskedUnmapped() {
  Asm a(kRamBase);
  a.DataLabel("frame", kFrame);
  a.DataLabel("tohost", kToHost);
  EmitEntry(&a);
  EmitSetPmm(&a, 2);                              // PMM = 10, PMLEN=7
  a.Li32(T0, static_cast<uint32_t>(kMstatusMprvU));
  a.Csrrw(X0, kCrMstatus, T0);
  a.Li64(A0, kTagged3, T6);                       // masks to 0x0000_0000_DEAD_B000
  a.Ld(A1, A0, 0);                                // masked address is unmapped
  a.Li32(T0, static_cast<uint32_t>(kNoFault));
  a.La(A4, "frame");
  a.Sd(T0, A4, 0);
  a.Sd(T0, A4, 8);
  EmitExit(&a);
  EmitHandler(&a);
  a.Resolve();
  ProgImage image;
  a.Finish(&image);
  return image;
}

ProgImage BuildVector() {
  Asm a(kRamBase);
  a.DataLabel("frame", kFrame);
  a.DataLabel("tohost", kToHost);
  EmitEntry(&a);
  // Enable the vector state machine: VS = Initial, then vsetvli makes it Dirty.
  a.Li32(T0, static_cast<uint32_t>(kMstatusVecInit));
  a.Csrrw(X0, kCrMstatus, T0);
  a.Vsetvli(T1, X0, 0x10);                     // e32, m1, AVL=x0 -> vl=4, VS=Dirty
  // The U-mode effective configuration the scalar scenarios use, keeping VS.
  a.Li32(T0, static_cast<uint32_t>(kMstatusVecDirtyMprvU));
  a.Csrrw(X0, kCrMstatus, T0);
  EmitSetPmm(&a, 2);                           // PMM = 10, PMLEN=7
  a.Li64(A0, kTaggedVecLoad, T6);              // -> 0x8000_1238
  a.Vle32(0, A0);                              // v0 = RAM at the masked base
  a.Li64(A1, kTaggedVecStore, T6);             // -> 0x8000_3000
  a.Vse32(0, A1);                              // vector store under U + PMLEN=7
  a.Csrrw(X0, kCrMstatus, X0);                 // back to M-mode data accesses
  EmitExit(&a);
  EmitHandler(&a);
  a.Resolve();
  ProgImage image;
  a.Finish(&image);
  return image;
}

ProgImage BuildLegality() {
  Asm a(kRamBase);
  a.DataLabel("frame", kFrame);
  a.DataLabel("tohost", kToHost);
  EmitEntry(&a);
  a.La(A4, "frame");
  const uint32_t values[4] = {3, 1, 2, 0};   // write 11, 01, 10, 00; read back
  for (int i = 0; i < 4; i++) {
    a.Li32(T0, values[i]);
    a.Slli(T0, T0, 32);
    a.Csrrw(X0, kCrSenvcfg, T0);
    a.Csrrs(T1, kCrSenvcfg, X0);
    a.Sd(T1, A4, static_cast<int32_t>(8 * i));
  }
  EmitExit(&a);
  EmitHandler(&a);
  a.Resolve();
  ProgImage image;
  a.Finish(&image);
  return image;
}

// ============================================================================
// Running one scenario
// ============================================================================
struct Scenario {
  std::string name;
  ProgImage image;
  std::vector<uint64_t> frame;   // expected frame words (empty = read-only use)
};

// Runs one program from reset and returns the harness (which owns the trap list
// and the bus transaction log). The memory model is the caller's, so the frame
// can be read after the run.
Harness* RunProgram(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                    const Geometry& g, const ProgImage& image,
                    mosaic::MemoryModel* mem, const std::string& phase,
                    uint64_t* cycles_out) {
  static std::vector<Harness*> live;
  Harness* harness = new Harness(dut, reporter, kProgramCycles, &image, mem);
  (void)g;
  live.push_back(harness);
  harness->Phase(phase);
  dut->clk = 0;
  dut->rst = 1;
  dut->eval();
  harness->Reset(kResetCycles);
  while (!mem->finished() && harness->cycles() < kProgramCycles) {
    harness->Cycle(false);
  }
  for (int i = 0; i < 8; i++) harness->Cycle(false);
  *cycles_out = harness->cycles();
  if (!mem->finished()) {
    Fail(phase, "the program never reached the exit protocol");
  }
  return harness;
}

uint64_t ReadFrame(mosaic::MemoryModel* mem, uint64_t addr,
                   const std::string& phase) {
  uint64_t value = 0;
  if (mem->Read(addr, 8, &value) != mosaic::AccessStatus::kOk) {
    Fail(phase, "the result frame at " + U64(addr) + " is not readable RAM");
  }
  return value;
}

bool HasTxn(const std::vector<DataMem::Txn>& txns, uint64_t addr) {
  for (const DataMem::Txn& t : txns) {
    if (t.req.addr == addr) return true;
  }
  return false;
}

// ============================================================================
// The three scenarios
// ============================================================================
void RunDisabled(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                 const Geometry& g, const std::string& phase) {
  mosaic::MemoryModel mem;
  ProgImage image = BuildDisabled();
  uint64_t cycles = 0;
  Harness* h = RunProgram(dut, reporter, g, image, &mem, phase, &cycles);

  const uint64_t cause = ReadFrame(&mem, kFrame, phase);
  const uint64_t tval = ReadFrame(&mem, kFrame + 8, phase);

  h->Check("PMM=00 leaves the tagged address alone so the access faults",
           cause == kExcLoadAccess,
           "mcause=" + U64(cause) + ", want load access fault " +
               Dec(kExcLoadAccess) + " (sentinel " + U64(kNoFault) + " = no trap)");
  h->Check("the fault's mtval is the untransformed tagged effective address",
           tval == kTagged1,
           "mtval=" + U64(tval) + ", want " + U64(kTagged1));
  h->Check("the refused tagged access performed no data-bus transaction",
           !HasTxn(h->txns(), kTagged1),
           "a transaction reached the data port at " + U64(kTagged1));
}

void RunEnabled(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                const Geometry& g, const std::string& phase) {
  mosaic::MemoryModel mem;
  mem.Write(kMagic1At, 8, kMagic1);
  mem.Write(kMagic2At, 8, kMagic2);
  ProgImage image = BuildEnabled();
  uint64_t cycles = 0;
  Harness* h = RunProgram(dut, reporter, g, image, &mem, phase, &cycles);

  const uint64_t v1 = ReadFrame(&mem, kFrame, phase);
  const uint64_t v2 = ReadFrame(&mem, kFrame + 8, phase);

  const std::string pattern = " (tagged " + U64(kTagged1) + " -> " +
                              U64(kMagic1At) + ")";

  h->Check("PMM=10 masks the tagged effective address into RAM",
           v1 == kMagic1,
           "the tagged load returned " + U64(v1) + ", want the masked word " +
               U64(kMagic1) + pattern + " (sentinel " + U64(kTrapSent) +
               " = trap)");
  h->Check("PMM=10 leaves an address below the boundary untouched",
           v2 == kMagic2,
           "the untagged load returned " + U64(v2) + ", want " + U64(kMagic2));
  h->Check("the data-bus transaction carries the transformed address",
           HasTxn(h->txns(), kMagic1At),
           "no accepted transaction at the masked address " + U64(kMagic1At));
  h->Check("the untransformed tagged address never reaches the data bus",
           !HasTxn(h->txns(), kTagged1),
           "a transaction reached the data port at " + U64(kTagged1));
  h->Check("the boundary address is requested untransformed",
           HasTxn(h->txns(), kMagic2At),
           "no accepted transaction at " + U64(kMagic2At));

  const uint64_t stored = ReadFrame(&mem, kStoreAt, phase);
  h->Check("PMM=10 masks a store's tagged effective address into RAM",
           stored == kStoreVal,
           "the tagged store left " + U64(stored) + " at " + U64(kStoreAt) +
               ", want " + U64(kStoreVal));
  h->Check("the store's data-bus transaction carries the transformed address",
           HasTxn(h->txns(), kStoreAt),
           "no accepted store transaction at " + U64(kStoreAt));
  h->Check("the untransformed tagged store address never reaches the data bus",
           !HasTxn(h->txns(), kTagged2),
           "a transaction reached the data port at " + U64(kTagged2));

  h->Check("no trap is taken while PMM=10 and the masked address is permitted",
           h->traps().empty(),
           "traps=" + Dec(h->traps().size()));
}

void RunMaskedUnmapped(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                       const Geometry& g, const std::string& phase) {
  mosaic::MemoryModel mem;
  ProgImage image = BuildMaskedUnmapped();
  uint64_t cycles = 0;
  Harness* h = RunProgram(dut, reporter, g, image, &mem, phase, &cycles);

  const uint64_t cause = ReadFrame(&mem, kFrame, phase);
  const uint64_t tval = ReadFrame(&mem, kFrame + 8, phase);

  h->Check("a masked address outside every region raises a load access fault",
           cause == kExcLoadAccess,
           "mcause=" + U64(cause) + ", want " + Dec(kExcLoadAccess) +
               " (sentinel " + U64(kNoFault) + " = no trap)");
  h->Check("the unmapped access reports the transformed address in mtval",
           tval == kMasked3,
           "mtval=" + U64(tval) + ", want the masked " + U64(kMasked3) +
               " (not the tagged " + U64(kTagged3) + ")");
  h->Check("the refused masked access performed no data-bus transaction",
           !HasTxn(h->txns(), kMasked3),
           "a transaction reached the data port at " + U64(kMasked3));
}

void RunVector(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
               const Geometry& g, const std::string& phase) {
  mosaic::MemoryModel mem;
  // Plant the 16 bytes the masked vector load reads (four 32-bit words).
  mem.Write(kVecLoadAt, 8,
            static_cast<uint64_t>(kVecW[0]) | (static_cast<uint64_t>(kVecW[1]) << 32));
  mem.Write(kVecLoadAt + 8, 8,
            static_cast<uint64_t>(kVecW[2]) | (static_cast<uint64_t>(kVecW[3]) << 32));
  ProgImage image = BuildVector();
  uint64_t cycles = 0;
  Harness* h = RunProgram(dut, reporter, g, image, &mem, phase, &cycles);

  h->Check("PMM=10 masks a vector load's tagged effective address into the RAM target",
           HasTxn(h->txns(), kVecLoadAt),
           "no accepted transaction at the masked vector load address " +
               U64(kVecLoadAt) + " (tagged " + U64(kTaggedVecLoad) + ")");

  const uint64_t lo = ReadFrame(&mem, kVecStoreAt, phase);
  const uint64_t hi = ReadFrame(&mem, kVecStoreAt + 8, phase);
  const bool store_ok =
      (static_cast<uint32_t>(lo) == kVecW[0]) &&
      (static_cast<uint32_t>(lo >> 32) == kVecW[1]) &&
      (static_cast<uint32_t>(hi) == kVecW[2]) &&
      (static_cast<uint32_t>(hi >> 32) == kVecW[3]);
  h->Check("PMM=10 masks a vector store's tagged effective address into RAM",
           store_ok,
           "the masked store frame holds " + U64(hi) + ":" + U64(lo) +
               ", want 0x44444444_33333333:0x22222222_11111111 (tagged " +
               U64(kTaggedVecStore) + " -> " + U64(kVecStoreAt) + ")");
  h->Check("the vector store's data-bus transaction carries the transformed address",
           HasTxn(h->txns(), kVecStoreAt),
           "no accepted transaction at " + U64(kVecStoreAt));
  h->Check("the untransformed tagged vector addresses never reach the data bus",
           !HasTxn(h->txns(), kTaggedVecLoad) &&
               !HasTxn(h->txns(), kTaggedVecStore),
           "a transaction reached the data port at a tagged vector address");
  h->Check("no trap is taken by the vector accesses under PMLEN=7",
           h->traps().empty(),
           "traps=" + Dec(h->traps().size()));
}

void RunLegality(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                 const Geometry& g, const std::string& phase) {
  mosaic::MemoryModel mem;
  ProgImage image = BuildLegality();
  uint64_t cycles = 0;
  Harness* h = RunProgram(dut, reporter, g, image, &mem, phase, &cycles);

  const uint64_t r11 = ReadFrame(&mem, kFrame, phase);
  const uint64_t r01 = ReadFrame(&mem, kFrame + 8, phase);
  const uint64_t r10 = ReadFrame(&mem, kFrame + 16, phase);
  const uint64_t r00 = ReadFrame(&mem, kFrame + 24, phase);

  h->Check("writing PMM=11 (PMLEN=16, unimplemented) reads back disabled",
           r11 == 0, "read-back " + U64(r11) + ", want 0");
  h->Check("writing the reserved PMM=01 reads back disabled",
           r01 == 0, "read-back " + U64(r01) + ", want 0");
  h->Check("writing PMM=10 (PMLEN=7) reads back PMLEN=7",
           r10 == (2ull << 32), "read-back " + U64(r10) + ", want " + U64(2ull << 32));
  h->Check("writing PMM=00 reads back disabled",
           r00 == 0, "read-back " + U64(r00) + ", want 0");
  h->Check("no trap is taken by the CSR accesses", h->traps().empty(),
           "traps=" + Dec(h->traps().size()));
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
      Fail("geometry", "Ssnpm/Supm need S and U mode; this profile has neither");
    }

    RunDisabled(&dut, &reporter, g, "disabled");
    RunEnabled(&dut, &reporter, g, "enabled");
    RunMaskedUnmapped(&dut, &reporter, g, "masked_unmapped");
    RunLegality(&dut, &reporter, g, "legality");
    RunVector(&dut, &reporter, g, "vector");

    reporter.Check(passed, "no contract violation");
    detail = "scenarios=5 checks=" + Dec(reporter.checks()) +
             " seed=" + Dec(options.seed);
  } catch (const Failure& f) {
    reporter.Mismatch(f.what, "Supm/Ssnpm masking holds on this machine",
                      "contract violated");
    passed = false;
    detail = "contract violated: " + f.what;
  }

  dut.final();
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
