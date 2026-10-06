// ============================================================================
// tb_core_v1_xlate.cpp -- CASE=hypervisor.v1_translation, work package I-097.
//
// ---------------------------------------------------------------- the claim
//
// At V=1 the access is translated through *both* stages: the VS-stage walk
// (vsatp) turns the virtual address into a guest physical address, and the
// G-stage walk (hgatp) turns that into a host physical address. Instruction
// fetch is translated the same way. A failure of either stage is a guest-page
// fault (page class + 8), and CSR htval carries the faulting guest physical
// address -- the address that could not be translated, which for a fault while
// reading a VS-stage PTE is that PTE's own GPA. That is Shtvala.
//
// The wiring exists in mosaic_core.sv (`csr_xl_paged_c`, both TLBs fed
// `xl_v_i`/`xl_vsatp_*`/`xl_hgatp_*`, the guest-fault causes and the
// `trap_htval` assembly) but no case exercised it end to end. This driver does,
// in four phases, each a fresh core reset and a fresh physical memory:
//
//   data     a VS-mode store and load through both stages. The host physical
//            page must receive the magic -- not the guest physical address and
//            not the virtual one -- and the value must load back. The
//            instruction port must carry the *host physical* code page, which
//            is the same statement for the fetch. No trap.
//   gpf      a load whose VS-stage leaf resolves to a GPA the G stage does not
//            map: guest-page fault (cause 21), stval = the VA, htval = that
//            GPA >> 2.
//   flip     a store to the same faulting VA: guest-page fault cause 23
//            (store class), so the class is the original access's.
//   implicit a load whose VS-stage *page table* lives at a GPA the G stage
//            does not map: the implicit VS-stage read faults, and htval is the
//            faulting PTE's GPA >> 2 -- the case Shtvala's wording is about.
//
// ------------------------------------------------------------- the map
//
//   VA            VS stage            GPA           G stage         PA
//   0x0000_1000 -> code leaf  ------  0x4000_4000 -> leaf -------  kVsCodeHost
//   0x0000_3000 -> data leaf  ------  0x4000_3000 -> leaf -------  kDataHost
//   0x0000_5000 -> leaf       ------  0x4000_5000 -> (invalid)     -> GPF 21/23
//   0x4000_0000 -> root[1] -> L1 at   0x4000_6000 -> (invalid)     -> GPF 21
//   VS root/L1/L0 also live at GPAs 0x4000_0000/1000/2000, mapped by the G
//   stage to their host pages.
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <map>
#include <set>
#include <stdexcept>
#include <string>
#include <vector>

#include "Vmosaic_core_tb.h"
#include "bus_reset_gate.h"
#include "mosaic_platform.h"
#include "memory_model.h"
#include "sim_common.h"

using mosaic::AccessStatus;
using mosaic::MemoryModel;

namespace {

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw std::runtime_error(where + ": " + detail);
}
std::string U64(uint64_t v) { return mosaic::Hex(v); }
std::string Dec(uint64_t v) { return std::to_string(v); }
bool Trace() { return std::getenv("V1_DEBUG") != nullptr; }

// The ISA's exception codes, and the guest-page-fault forms (class + 8).
constexpr int kExcLoadPage     = 13;
constexpr int kExcStorePage    = 15;
constexpr int kExcLoadGuestPage  = 21;
constexpr int kExcStoreGuestPage = 23;

// ------------------------------------------------------------- physical layout
constexpr uint64_t kRamBase = MOSAIC_RAM_BASE;
constexpr uint64_t kRamEnd  = kRamBase + MOSAIC_RAM_SIZE;

constexpr uint64_t kProgM   = kRamBase + 0x0000;
constexpr uint64_t kMHandler = kRamBase + 0x0100;
constexpr uint64_t kHsCode  = kRamBase + 0x0200;

constexpr uint64_t kGRoot      = kRamBase + 0x10000;   // 16 KiB aligned
constexpr uint64_t kGL1        = kRamBase + 0x14000;
constexpr uint64_t kGL0        = kRamBase + 0x18000;
constexpr uint64_t kVsRootHost = kRamBase + 0x20000;
constexpr uint64_t kVsL1Host   = kRamBase + 0x21000;
constexpr uint64_t kVsL0Host   = kRamBase + 0x22000;
constexpr uint64_t kDataHost   = kRamBase + 0x30000;
constexpr uint64_t kVsCodeHost = kRamBase + 0x31000;

// Guest physical addresses. All share VPN2=1/VPN1=0 so the G stage needs one
// L1 and one L0; entries 0..4 are mapped and 5/6 deliberately are not.
constexpr uint64_t kVsRootGpa = 0x40000000ull;
constexpr uint64_t kVsL1Gpa   = 0x40001000ull;
constexpr uint64_t kVsL0Gpa   = 0x40002000ull;
constexpr uint64_t kDataGpa   = 0x40003000ull;
constexpr uint64_t kVsCodeGpa = 0x40004000ull;
constexpr uint64_t kFaultGpa  = 0x40005000ull;   // final GPA: unmapped
constexpr uint64_t kBadL1Gpa  = 0x40006000ull;   // implicit PTE: unmapped

// Virtual addresses.
constexpr uint64_t kVsCodeVa = 0x1000ull;
constexpr uint64_t kDataVa   = 0x3000ull;
constexpr uint64_t kFaultVa  = 0x5000ull;
constexpr uint64_t kImplicitVa = 0x40000000ull;  // VPN2=1 -> root[1]

constexpr uint64_t kMagic = 0x5A1B2C3Dull;

constexpr uint64_t kSv39   = 8;
constexpr uint64_t kSv39x4 = 8;

// ------------------------------------------------------------------- CSRs
constexpr uint32_t kCsrSstatus = 0x100, kCsrSepc = 0x141, kCsrVsatp = 0x280,
                   kCsrMstatus = 0x300, kCsrMtvec = 0x305, kCsrMepc = 0x341,
                   kCsrMedeleg = 0x302, kCsrStvec = 0x105,
                   kCsrHstatus = 0x600, kCsrHgatp = 0x680,
                   kCsrPmpcfg0 = 0x3A0, kCsrPmpaddr0 = 0x3B0;

// Guest-page-fault causes 20/21/23, delegated to HS the way a hypervisor must:
// a trap from VS goes to M unless medeleg/mideleg delegate it, and only a trap
// taken into HS writes htval at all (src/hypervisor.tex L3040-L3044, L1053).
constexpr uint64_t kMedelegGuest = (1ull << 20) | (1ull << 21) | (1ull << 23);

// ------------------------------------------------------------- encoding
uint32_t EncR(uint32_t f7, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t rd,
              uint32_t op) {
  return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
}
uint32_t EncI(int32_t imm, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
  return ((static_cast<uint32_t>(imm) & 0xFFF) << 20) | (rs1 << 15) | (f3 << 12) |
         (rd << 7) | op;
}
uint32_t EncS(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t op) {
  const uint32_t u = static_cast<uint32_t>(imm) & 0xFFF;
  return ((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) |
         ((u & 0x1F) << 7) | op;
}
uint32_t Lui(uint32_t rd, uint32_t imm20) { return (imm20 << 12) | (rd << 7) | 0x37; }
uint32_t Addi(uint32_t rd, uint32_t rs1, int32_t imm) { return EncI(imm, rs1, 0, rd, 0x13); }
uint32_t Or(uint32_t rd, uint32_t rs1, uint32_t rs2) { return EncR(0, rs2, rs1, 6, rd, 0x33); }
uint32_t Slli(uint32_t rd, uint32_t rs1, uint32_t sh) { return EncI(static_cast<int32_t>(sh), rs1, 1, rd, 0x13); }
uint32_t Srli(uint32_t rd, uint32_t rs1, uint32_t sh) { return EncI(static_cast<int32_t>(sh), rs1, 5, rd, 0x13); }
uint32_t Ld(uint32_t rd, uint32_t rs1, int32_t imm) { return EncI(imm, rs1, 3, rd, 0x03); }
uint32_t Sd(uint32_t rs2, uint32_t rs1, int32_t imm) { return EncS(imm, rs2, rs1, 3, 0x23); }
uint32_t Csrrw(uint32_t rd, uint32_t csr, uint32_t rs1) { return EncI(static_cast<int32_t>(csr), rs1, 1, rd, 0x73); }
uint32_t Mret() { return EncI(0x302, 0, 0, 0, 0x73); }
uint32_t Sret() { return EncI(0x102, 0, 0, 0, 0x73); }
uint32_t Jal(uint32_t rd, int32_t off) {
  const uint32_t o = static_cast<uint32_t>(off) & 0x1FFFFF;
  return (((o >> 20) & 1) << 31) | (((o >> 1) & 0x3FF) << 21) | (((o >> 11) & 1) << 20) |
         (((o >> 12) & 0xFF) << 12) | (rd << 7) | 0x6F;
}

struct Emitter {
  std::map<uint64_t, uint32_t>* img;
  uint64_t pc;
  void W(uint32_t word) { (*img)[pc] = word; pc += 4; }
  void Li32(uint32_t rd, uint32_t v) {
    const uint32_t hi = (v + 0x800u) >> 12;
    const int32_t lo = static_cast<int32_t>(v & 0xFFFu) - ((v & 0x800u) ? 0x1000 : 0);
    W(Lui(rd, hi & 0xFFFFFu));
    W(Addi(rd, rd, lo));
    W(Slli(rd, rd, 32));
    W(Srli(rd, rd, 32));
  }
  void Li(uint32_t rd, uint64_t value) {
    if (value <= 0xFFFFFFFFull) { Li32(rd, static_cast<uint32_t>(value)); return; }
    Li32(rd, static_cast<uint32_t>(value >> 32));
    W(Slli(rd, rd, 32));
    Li32(31u, static_cast<uint32_t>(value & 0xFFFFFFFFull));
    W(Or(rd, rd, 31u));
  }
};

uint64_t Pp(uint64_t page_addr) { return page_addr >> 12; }
uint64_t Pte(uint64_t ppn, bool v, bool r, bool w, bool x, bool u, bool g, bool a,
             bool d) {
  uint64_t p = (ppn & ((UINT64_C(1) << 44) - 1)) << 10;
  if (d) p |= 1ull << 7;
  if (a) p |= 1ull << 6;
  if (g) p |= 1ull << 5;
  if (u) p |= 1ull << 4;
  if (x) p |= 1ull << 3;
  if (w) p |= 1ull << 2;
  if (r) p |= 1ull << 1;
  if (v) p |= 1ull << 0;
  return p;
}
uint64_t PteNonleaf(uint64_t next) {
  return Pte(next >> 12, true, false, false, false, false, false, false, false);
}

enum class Phase { kData, kGpf, kStore, kImplicit, kHAccess, kHAccessVu, kHVirtual, kMprv };

void BuildProgram(std::map<uint64_t, uint32_t>* img, Phase phase) {
  if (phase == Phase::kMprv) {
    const uint64_t handler = kRamBase + 0x8000;
    Emitter e{img, kProgM};
    e.Li(5, handler); e.W(Csrrw(0, kCsrMtvec, 5));
    e.Li(5, 0x0F); e.W(Csrrw(0, kCsrPmpcfg0, 5));
    e.Li(5, kRamEnd >> 2); e.W(Csrrw(0, kCsrPmpaddr0, 5));
    e.Li(5, (kSv39x4 << 60) | Pp(kGRoot)); e.W(Csrrw(0, kCsrHgatp, 5));
    e.Li(5, (kSv39 << 60) | Pp(kVsRootGpa)); e.W(Csrrw(0, kCsrVsatp, 5));
    // MPRV=1, MPP=S, MPV=1: data accesses as VS; instruction fetch stays M.
    e.Li(5, (UINT64_C(1) << 39) | (UINT64_C(1) << 17) | 0x800);
    e.W(Csrrw(0, kCsrMstatus, 5));
    e.Li(5, kDataVa);
    e.Li(6, kMagic);
    e.W(Sd(6, 5, 0));
    e.W(0x0FF0000F);  // FENCE: prove the following load reaches memory.
    e.W(Ld(7, 5, 0));
    e.W(Csrrw(0, kCsrMstatus, 0)); // ordinary M data context restored
    e.Li(5, kDataHost);
    e.W(Sd(7, 5, 8));
    e.W(Jal(0, 0));
    Emitter trap{img, handler};
    trap.W(Jal(0, 0));
    return;
  }
  // ------------------------------------------------------------------ M-mode
  {
    Emitter e{img, kProgM};
    e.Li(5, kMHandler);            e.W(Csrrw(0, kCsrMtvec, 5));
    // Delegate the guest-page-fault causes to HS, so a trap from VS is taken in
    // HS (where htval lives) rather than in M. The HS trap vector parks.
    e.Li(5, kMedelegGuest);        e.W(Csrrw(0, kCsrMedeleg, 5));
    e.Li(5, kMHandler);            e.W(Csrrw(0, kCsrStvec, 5));
    e.Li(5, 0x0F);                 e.W(Csrrw(0, kCsrPmpcfg0, 5));
    e.Li(5, kRamEnd >> 2);         e.W(Csrrw(0, kCsrPmpaddr0, 5));
    e.Li(5, kHsCode);              e.W(Csrrw(0, kCsrMepc, 5));
    e.Li(5, 0x800);                e.W(Csrrw(0, kCsrMstatus, 5));   // MPP=S
    e.W(Mret());
    e.W(Jal(0, 0));
  }
  { Emitter e{img, kMHandler}; e.W(Jal(0, 0)); }
  // -------------------------------------------------------------------- HS
  {
    Emitter e{img, kHsCode};
    e.Li(5, (kSv39x4 << 60) | Pp(kGRoot));   e.W(Csrrw(0, kCsrHgatp, 5));
    e.Li(5, (kSv39   << 60) | Pp(kVsRootGpa)); e.W(Csrrw(0, kCsrVsatp, 5));
    if (phase == Phase::kHAccess || phase == Phase::kHAccessVu) {
      // Both execute in HS with HU=0; SPVP distinguishes guest VS from VU.
      e.Li(5, phase == Phase::kHAccessVu ? 0 : 0x100);
      e.W(Csrrw(0, kCsrHstatus, 5));
      e.W(0x22000073);  // HFENCE.VVMA x0,x0
      e.W(0x62000073);  // HFENCE.GVMA x0,x0
      e.Li(5, kDataVa);
      e.Li(6, kMagic);
      e.W(EncR(0x37, 6, 5, 4, 0, 0x73));  // HSV.D x6,(x5)
      e.W(EncR(0x36, 0, 5, 4, 7, 0x73));  // HLV.D x7,(x5)
      e.Li(5, kDataHost);
      e.W(Sd(7, 5, 8));                    // ordinary HS store exposes HLV data
      e.Li(5, kVsCodeVa);
      e.W(EncR(0x34, 3, 5, 4, 7, 0x73));  // HLVX.WU x7,(x5)
      e.Li(5, kDataHost);
      e.W(Sd(7, 5, 16));                   // execute-only page, read permission absent
      e.W(Jal(0, 0));
    } else {
      e.Li(5, 0x80); e.W(Csrrw(0, kCsrHstatus, 5));  // SPV=1
      e.Li(5, 0x100); e.W(Csrrw(0, kCsrSstatus, 5)); // SPP=1
      e.Li(5, kVsCodeVa); e.W(Csrrw(0, kCsrSepc, 5));
      e.W(Sret());
      e.W(Jal(0, 0));
    }
  }
  // -------------------------------------------------------------------- VS
  // Emitted at the *host physical* page: instruction fetch at V=1 is
  // translated, so the port carries kVsCodeHost, and the harness answers there.
  {
    Emitter e{img, kVsCodeHost};
    switch (phase) {
      case Phase::kData: {
        e.Li(5, kDataVa);
        e.Li(6, kMagic);
        e.W(Sd(6, 5, 0));            // store through both stages
        e.W(Ld(7, 5, 0));            // load it back through both stages
        e.W(Sd(7, 5, 8));            // park it at +8: proof the load returned it
        e.W(Jal(0, 0));
        break;
      }
      case Phase::kGpf: {
        e.Li(5, kFaultVa);
        e.W(Ld(6, 5, 0));            // VS leaf -> unmapped GPA: GPF 21
        e.W(Jal(0, 0));
        break;
      }
      case Phase::kStore: {
        e.Li(5, kFaultVa);
        e.Li(6, kMagic);
        e.W(Sd(6, 5, 0));            // VS leaf -> unmapped GPA: GPF 23
        e.W(Jal(0, 0));
        break;
      }
      case Phase::kImplicit: {
        e.Li(5, kImplicitVa);
        e.W(Ld(6, 5, 0));            // root[1] -> unmapped L1 GPA: GPF 21
        e.W(Jal(0, 0));
        break;
      }
      case Phase::kHAccess:
      case Phase::kHAccessVu:
        e.W(Addi(9, 0, 123));
        e.W(Jal(0, 0));
        break;
      case Phase::kHVirtual:
        e.Li(5, kDataVa);
        e.Li(6, kMagic);
        e.W(EncR(0x36, 0, 5, 4, 7, 0x73)); // HLV.D while V=1 must trap
        e.W(Sd(6, 5, 0));                   // younger side effect must stay invisible
        e.W(Jal(0, 0));
        break;
      case Phase::kMprv:
        throw std::logic_error("MPRV program must use the M-mode construction");
    }
  }
}

// The two-stage page tables, plus the host data page.
void BuildTables(MemoryModel* mem) {
  auto put = [&](uint64_t table, unsigned index, uint64_t value) {
    if (mem->Write(table + 8ull * index, 8, value) != AccessStatus::kOk) {
      Fail("tables", "cannot write the PTE at " + U64(table + 8ull * index));
    }
  };
  // G stage: root[VPN2=1] -> GL1 -> GL0, entries 0..4 mapped, 5/6 invalid.
  put(kGRoot, 1, PteNonleaf(kGL1));
  put(kGL1, 0, PteNonleaf(kGL0));
  // The G-stage check is always U-mode, so its leaves carry U=1.
  put(kGL0, 0, Pte(Pp(kVsRootHost), true, true, true, true, true, false, true, true));
  put(kGL0, 1, Pte(Pp(kVsL1Host),   true, true, true, true, true, false, true, true));
  put(kGL0, 2, Pte(Pp(kVsL0Host),   true, true, true, true, true, false, true, true));
  put(kGL0, 3, Pte(Pp(kDataHost),   true, true, true, true, true, false, true, true));
  put(kGL0, 4, Pte(Pp(kVsCodeHost), true, true, true, true, true, false, true, true));
  // VS stage, hosted at kVs*Host and living at GPA 0x4000_0000/1000/2000.
  put(kVsRootHost, 0, PteNonleaf(kVsL1Gpa));
  put(kVsRootHost, 1, PteNonleaf(kBadL1Gpa));   // implicit-access trap
  put(kVsL1Host, 0, PteNonleaf(kVsL0Gpa));
  put(kVsL0Host, 1, Pte(Pp(kVsCodeGpa), true, true, true, true, false, false, true, true));
  put(kVsL0Host, 3, Pte(Pp(kDataGpa),   true, true, true, false, false, false, true, true));
  put(kVsL0Host, 5, Pte(Pp(kFaultGpa),  true, true, true, false, false, false, true, true));
}

// ------------------------------------------------------- 64-bit memory access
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
bool MemWrite8(MemoryModel* mem, uint64_t addr, uint64_t value, uint32_t wstrb) {
  uint64_t window = 0;
  if (!MemRead8(mem, addr, &window)) return false;
  for (unsigned i = 0; i < 8; i++) {
    if (((wstrb >> i) & 1u) != 0u) {
      window = (window & ~(UINT64_C(0xff) << (8 * i))) |
               (((value >> (8 * i)) & 0xffull) << (8 * i));
    }
  }
  return mem->Write(addr, 8, window) == AccessStatus::kOk;
}

uint64_t ReadInsnBytes(const std::map<uint64_t, uint32_t>& img, uint64_t addr, unsigned n) {
  uint64_t value = 0;
  for (unsigned i = 0; i < n && i < 8; i++) {
    const uint64_t byte_addr = addr + i;
    const uint64_t word_addr = byte_addr & ~UINT64_C(3);
    auto it = img.find(word_addr);
    const uint32_t word = (it == img.end()) ? 0x0000006Fu : it->second;
    value |= static_cast<uint64_t>((word >> (8 * (byte_addr & 3))) & 0xFFu) << (8 * i);
  }
  return value;
}

struct TrapObs { uint64_t cycle = 0; uint64_t cause = 0; uint64_t tval = 0;
                 uint64_t epc = 0; uint64_t htval = 0; bool htval_valid = false; };
struct Beat { uint64_t cycle = 0; uint64_t addr = 0; };

class Harness {
 public:
  Harness(Vmosaic_core_tb* dut, MemoryModel* mem, std::map<uint64_t, uint32_t>* img)
      : dut_(dut), mem_(mem), img_(img) {}

  uint64_t cycles() const { return cycles_; }
  const std::vector<TrapObs>& traps() const { return traps_; }
  const std::vector<Beat>& imem() const { return imem_; }
  const std::vector<Beat>& dmem() const { return dmem_; }
  bool imem_saw(uint64_t pa) const {
    for (const Beat& b : imem_) if (b.addr == pa) return true;
    return false;
  }
  bool dmem_saw(uint64_t pa) const {
    for (const Beat& b : dmem_) if (b.addr == pa) return true;
    return false;
  }

  void Reset(int n) { for (int i = 0; i < n; i++) Cycle(true); }

  void Cycle(bool rst) {
    dut_->rst = rst ? 1 : 0;
    dut_->cache_en_i = 0;
    dut_->fab_dyn_i = 0;
    dut_->loc_llb_en_i = 0;
    dut_->loc_pf_en_i = 0;
    dut_->loc_pf_conf_thresh_i = 0;
    dut_->loc_snoop_all_i = 0;
    dut_->lane_quota_req_i = 0;
    dut_->lane_quota_val_i = 0;
    dut_->vec_coalesce_dis_i = 0;
    dut_->irq_soft_i = 0;
    dut_->irq_timer_i = 0;
    dut_->irq_ext_i = 0;
    dut_->mtime_i = mtime_++;
    dut_->imem_req_ready_i = 1;
    dut_->imem_rsp_valid_i = !imem_ready_.empty() ? 1 : 0;
    if (!imem_ready_.empty()) {
      dut_->imem_rsp_rdata_i = imem_ready_.front().word;
      dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i = imem_ready_.front().id;
      dut_->imem_rsp_epoch_i = imem_ready_.front().epoch;
      dut_->imem_rsp_len_i = imem_ready_.front().len;
    } else {
      dut_->imem_rsp_rdata_i = 0; dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i = 0; dut_->imem_rsp_epoch_i = 0; dut_->imem_rsp_len_i = 0;
    }
    dut_->dmem_req_ready_i = 1;
    dut_->dmem_rsp_valid_i = !dmem_ready_.empty() ? 1 : 0;
    if (!dmem_ready_.empty()) {
      dut_->dmem_rsp_rdata_i = dmem_ready_.front().rdata;
      dut_->dmem_rsp_fault_i = dmem_ready_.front().fault ? 1 : 0;
    } else {
      dut_->dmem_rsp_rdata_i = 0; dut_->dmem_rsp_fault_i = 0;
    }
    // The standalone PTW and TLB DUTs beside the core are parked.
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
      dut_->arb_req_pc_i[c] = 0;
      dut_->arb_req_idx_i[c] = 0;
      dut_->arb_req_gen_i[c] = 0;
      dut_->arb_req_taken_i[c] = 0;
    }
    dut_->arb_head_valid_i = 0; dut_->arb_head_index_i = 0;
    dut_->arb_head_gen_i = 0; dut_->arb_head_occupied_i = 0;
    dut_->arb_head_retire_i = 0;
    dut_->ext_write_valid_i = 0; dut_->ext_write_addr_i = 0; dut_->ext_write_bytes_i = 0;
    dut_->cb_cpu_req_valid_i = 0; dut_->cb_cpu_req_we_i = 0; dut_->cb_cpu_req_addr_i = 0;
    dut_->cb_cpu_req_size_i = 0; dut_->cb_cpu_req_wstrb_i = 0; dut_->cb_cpu_req_wdata_i = 0;
    dut_->cb_cpu_req_amo_i = 0; dut_->cb_flush_i = 0;
    dut_->cb_mem_req_ready_i = 1; dut_->cb_mem_rsp_valid_i = 0;
    dut_->cb_mem_rsp_rdata_i = 0; dut_->cb_mem_rsp_fault_i = 0;
    dut_->cb_dbg_index_i = 0;

    dut_->clk = 0;
    dut_->eval();

    if (!rst) {
      if (dut_->o_trap_valid_o != 0) {
        TrapObs t;
        t.cycle = cycles_;
        t.cause = dut_->o_trap_cause_o;
        t.tval = dut_->o_trap_tval_o;
        t.epc = dut_->o_trap_epc_o;
        // htval is written by the CSR file on the edge this pulse precedes, so
        // it is sampled on the next cycle (pending_htval below), not here.
        traps_.push_back(t);
        pending_htval_ = true;
        if (Trace()) {
          std::printf("    [trap] cycle=%llu cause=%s tval=%s epc=%s priv=%u v=%u\n",
                      static_cast<unsigned long long>(cycles_), U64(t.cause).c_str(),
                      U64(t.tval).c_str(), U64(t.epc).c_str(),
                      static_cast<unsigned>(dut_->o_priv_o),
                      static_cast<unsigned>(dut_->o_v_o));
        }
      } else if (pending_htval_) {
        traps_.back().htval = dut_->o_htval_o;
        traps_.back().htval_valid = true;
        pending_htval_ = false;
        if (Trace()) {
          std::printf("    [htval] = %s\n", U64(dut_->o_htval_o).c_str());
        }
      }
    }

    const bool imem_accept = bus_reset_.MayAccept(
        rst, (dut_->imem_req_valid_o != 0) && (dut_->imem_req_ready_i != 0));
    const bool dmem_accept = bus_reset_.MayAccept(
        rst, (dut_->dmem_req_valid_o != 0) && (dut_->dmem_req_ready_i != 0));
    const bool imem_pop = bus_reset_.MayDeliver(rst) &&
                          (dut_->imem_rsp_valid_i != 0) && (dut_->imem_rsp_ready_o != 0);
    const bool dmem_pop = bus_reset_.MayDeliver(rst) &&
                          (dut_->dmem_rsp_valid_i != 0) && (dut_->dmem_rsp_ready_o != 0);
    const uint64_t imem_addr = dut_->imem_req_addr_o;
    const uint64_t imem_id = dut_->imem_req_id_o;
    const uint64_t imem_epoch = dut_->imem_req_epoch_o;
    const uint32_t imem_size = static_cast<uint32_t>(dut_->imem_req_size_o);
    const uint64_t dmem_addr = dut_->dmem_req_addr_o;
    const uint64_t dmem_wdata = dut_->dmem_req_wdata_o;
    const bool dmem_we = dut_->dmem_req_we_o != 0;
    const uint32_t dmem_wstrb = static_cast<uint32_t>(dut_->dmem_req_wstrb_o);
    const bool dmem_fault_in = dut_->dmem_rsp_fault_i != 0;

    dut_->clk = 1;
    dut_->eval();
    dut_->clk = 0;
    dut_->eval();
    ++cycles_;

    if (imem_pop) imem_ready_.pop_front();
    if (dmem_pop) dmem_ready_.pop_front();
    if (imem_accept) {
      imem_.push_back({cycles_, imem_addr});
      const uint64_t data = ReadInsnBytes(*img_, imem_addr, 1u << (imem_size & 7u));
      ImemRsp r;
      r.word = data;
      r.len = ((data & 3u) == 3u) ? 4 : 2;
      r.id = imem_id;
      r.epoch = imem_epoch;
      imem_ready_.push_back(r);
    }
    if (dmem_accept) {
      dmem_.push_back({cycles_, dmem_addr});
      Rsp r;
      if (dmem_we) { r.fault = !MemWrite8(mem_, dmem_addr, dmem_wdata, dmem_wstrb); r.rdata = 0; }
      else { r.fault = !MemRead8(mem_, dmem_addr, &r.rdata); if (r.fault) r.rdata = 0; }
      dmem_ready_.push_back(r);
      if (Trace()) {
        std::printf("    [dmem] cycle=%llu %s addr=%s wdata=%s fault=%d\n",
                    static_cast<unsigned long long>(cycles_), dmem_we ? "w" : "r",
                    U64(dmem_addr).c_str(), U64(dmem_wdata).c_str(),
                    (r.fault || dmem_fault_in) ? 1 : 0);
      }
    }
  }

 private:
  struct Rsp { uint64_t rdata = 0; bool fault = false; };
  struct ImemRsp { uint64_t word = 0; uint32_t len = 4; uint64_t id = 0; uint64_t epoch = 0; };
  Vmosaic_core_tb* dut_;
  mosaic::BusResetGate bus_reset_;
  MemoryModel* mem_;
  std::map<uint64_t, uint32_t>* img_;
  uint64_t cycles_ = 0;
  uint64_t mtime_ = 0;
  bool pending_htval_ = false;
  std::deque<ImemRsp> imem_ready_;
  std::deque<Rsp> dmem_ready_;
  std::vector<TrapObs> traps_;
  std::vector<Beat> imem_;
  std::vector<Beat> dmem_;
};

struct RunResult {
  bool done = false;
  uint64_t traps = 0;
  TrapObs first_trap;
  bool imem_code_pa = false;
  bool imem_code_va = false;
  bool dmem_at_pa = false;
  uint64_t data_pa = 0, data_pa8 = 0;
  uint64_t data_pa16 = 0;
  std::vector<Beat> imem_addrs;
};

RunResult RunPhase(Vmosaic_core_tb* dut, Phase phase, uint64_t stop_addr) {
  MemoryModel mem;
  std::map<uint64_t, uint32_t> img;
  BuildProgram(&img, phase);
  BuildTables(&mem);
  if (phase == Phase::kHAccess || phase == Phase::kHAccessVu) {
    const bool guest_u = phase == Phase::kHAccessVu;
    mem.Write(kGL0 + 4*8, 8, Pte(Pp(kVsCodeHost), true, false, false, true, true, false, true, true));
    mem.Write(kVsL0Host + 1*8, 8, Pte(Pp(kVsCodeGpa), true, false, false, true, guest_u, false, true, true));
    mem.Write(kVsL0Host + 3*8, 8, Pte(Pp(kDataGpa), true, true, true, false, guest_u, false, true, true));
    mem.Write(kVsCodeHost, 4, Addi(9, 0, 123));
  }
  Harness h(dut, &mem, &img);
  h.Reset(8);

  RunResult out;
  for (uint64_t i = 0; i < 20000; i++) {
    h.Cycle(false);
    if (stop_addr != 0) {
      uint64_t v = 0;
      if (MemRead8(&mem, stop_addr, &v) && v != 0) { out.done = true; break; }
    }
    if (!h.traps().empty() && phase != Phase::kData) { out.done = true; break; }
    // For the fault phases let the trap's htval sample land.
    if (!h.traps().empty() && h.traps()[0].htval_valid && phase != Phase::kData) {
      out.done = true; break;
    }
  }
  if (phase != Phase::kData) { for (int i = 0; i < 4; i++) h.Cycle(false); }

  out.traps = h.traps().size();
  if (!h.traps().empty()) out.first_trap = h.traps()[0];
  out.imem_addrs = h.imem();
  out.imem_code_pa = h.imem_saw(kVsCodeHost);
  out.imem_code_va = h.imem_saw(kVsCodeVa) || h.imem_saw(kVsCodeGpa);
  out.dmem_at_pa = h.dmem_saw(kDataHost);
  MemRead8(&mem, kDataHost, &out.data_pa);
  MemRead8(&mem, kDataHost + 8, &out.data_pa8);
  MemRead8(&mem, kDataHost + 16, &out.data_pa16);
  return out;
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
    if (dut.o_geom_has_s_o == 0) {
      detail = "profile has no supervisor mode";
      reporter.Check(true, "the profile has no S-mode: nothing to check");
      dut.final();
      return reporter.Finish("PASS", detail);
    }

    // ----------------------------------------------------------- phase data
    const RunResult data = RunPhase(&dut, Phase::kData, kDataHost + 8);
    std::printf("  ---- phase data ----\n");
    std::printf("    host data page: [0]=%s [8]=%s (want %s)\n",
                U64(data.data_pa).c_str(), U64(data.data_pa8).c_str(),
                U64(kMagic).c_str());
    std::printf("    fetch carried the host code page %s : %s\n",
                U64(kVsCodeHost).c_str(), data.imem_code_pa ? "yes" : "NO");
    std::printf("    fetch carried the VA/GPA as physical     : %s\n",
                data.imem_code_va ? "yes (wrong)" : "no");
    std::printf("    a data port access reached the host page : %s\n",
                data.dmem_at_pa ? "yes" : "no");
    std::printf("    traps: %s\n", Dec(data.traps).c_str());

    const bool data_ok = data.done && data.traps == 0 && data.data_pa == kMagic &&
                         data.data_pa8 == kMagic && data.imem_code_pa &&
                         !data.imem_code_va;
    if (data.traps != 0) {
      reporter.Mismatch("v1.data.traps", "0 traps",
                        Dec(data.traps) + " (cause " + U64(data.first_trap.cause) +
                            " tval " + U64(data.first_trap.tval) + ")");
    }
    if (data.data_pa != kMagic || data.data_pa8 != kMagic) {
      reporter.Mismatch("v1.data.pa",
                        "the host page receives " + U64(kMagic) + " twice",
                        "[0]=" + U64(data.data_pa) + " [8]=" + U64(data.data_pa8));
    }
    if (!data.imem_code_pa) {
      reporter.Mismatch("v1.fetch.pa",
                        "instruction fetch carries " + U64(kVsCodeHost),
                        "no fetch at the host code page");
    }
    if (data.imem_code_va) {
      reporter.Mismatch("v1.fetch.no_shadow", "no fetch at the VA or GPA",
                        "a fetch used the untranslated address");
    }
    reporter.Check(data_ok,
                   "a V=1 store and load reach the host physical page through both"
                   " stages, and the fetch is translated");

    // ------------------------------------------------------------ phase gpf
    const RunResult gpf = RunPhase(&dut, Phase::kGpf, 0);
    std::printf("  ---- phase gpf (load of %s) ----\n", U64(kFaultVa).c_str());
    std::printf("    cause=%s tval=%s htval=%s traps=%s\n",
                U64(gpf.first_trap.cause).c_str(), U64(gpf.first_trap.tval).c_str(),
                U64(gpf.first_trap.htval).c_str(), Dec(gpf.traps).c_str());
    const bool gpf_ok = gpf.traps == 1 &&
                        gpf.first_trap.cause == kExcLoadGuestPage &&
                        gpf.first_trap.tval == kFaultVa &&
                        gpf.first_trap.htval_valid &&
                        gpf.first_trap.htval == (kFaultGpa >> 2);
    if (!gpf_ok) {
      reporter.Mismatch("v1.gpf.load",
                        "cause 21, tval " + U64(kFaultVa) + ", htval " +
                            U64(kFaultGpa >> 2),
                        "cause " + U64(gpf.first_trap.cause) + ", tval " +
                            U64(gpf.first_trap.tval) + ", htval " +
                            U64(gpf.first_trap.htval) + " over " + Dec(gpf.traps) +
                            " trap(s)");
    }
    reporter.Check(gpf_ok,
                   "a V=1 G-stage miss is a guest-page fault (21) whose htval is the"
                   " faulting GPA, not the VA");

    // ---------------------------------------------------------- phase store
    const RunResult st = RunPhase(&dut, Phase::kStore, 0);
    std::printf("  ---- phase store (store to %s) ----\n", U64(kFaultVa).c_str());
    std::printf("    cause=%s tval=%s htval=%s traps=%s\n",
                U64(st.first_trap.cause).c_str(), U64(st.first_trap.tval).c_str(),
                U64(st.first_trap.htval).c_str(), Dec(st.traps).c_str());
    const bool store_ok = st.traps == 1 &&
                          st.first_trap.cause == kExcStoreGuestPage &&
                          st.first_trap.tval == kFaultVa &&
                          st.first_trap.htval_valid &&
                          st.first_trap.htval == (kFaultGpa >> 2);
    if (!store_ok) {
      reporter.Mismatch("v1.gpf.store",
                        "cause 23, tval " + U64(kFaultVa) + ", htval " +
                            U64(kFaultGpa >> 2),
                        "cause " + U64(st.first_trap.cause) + " over " + Dec(st.traps) +
                            " trap(s)");
    }
    reporter.Check(store_ok,
                   "the guest-page-fault class follows the original access (store"
                   " 23), and its htval is the same GPA");

    // ------------------------------------------------------- phase implicit
    const RunResult im = RunPhase(&dut, Phase::kImplicit, 0);
    std::printf("  ---- phase implicit (load of %s) ----\n", U64(kImplicitVa).c_str());
    std::printf("    cause=%s tval=%s htval=%s traps=%s\n",
                U64(im.first_trap.cause).c_str(), U64(im.first_trap.tval).c_str(),
                U64(im.first_trap.htval).c_str(), Dec(im.traps).c_str());
    const bool im_ok = im.traps == 1 &&
                       im.first_trap.cause == kExcLoadGuestPage &&
                       im.first_trap.tval == kImplicitVa &&
                       im.first_trap.htval_valid &&
                       im.first_trap.htval == (kBadL1Gpa >> 2);
    if (!im_ok) {
      reporter.Mismatch("v1.gpf.implicit",
                        "cause 21, tval " + U64(kImplicitVa) + ", htval " +
                            U64(kBadL1Gpa >> 2),
                        "cause " + U64(im.first_trap.cause) + ", tval " +
                            U64(im.first_trap.tval) + ", htval " +
                            U64(im.first_trap.htval) + " over " + Dec(im.traps) +
                            " trap(s)");
    }
    reporter.Check(im_ok,
                   "an implicit VS-stage PTE read that the G stage cannot translate"
                   " reports that PTE's GPA in htval (Shtvala)");

    const RunResult haccess = RunPhase(&dut, Phase::kHAccess, kDataHost + 16);
    const bool haccess_ok = haccess.done && haccess.traps == 0 &&
                            haccess.data_pa == kMagic && haccess.data_pa8 == kMagic &&
                            haccess.data_pa16 == Addi(9, 0, 123);
    if (!haccess_ok)
      reporter.Mismatch("h.guest.vs", "guest store/load and execute-only HLVX values",
                        "traps=" + Dec(haccess.traps) + " data=" + U64(haccess.data_pa) +
                        " load=" + U64(haccess.data_pa8) + " hlvx=" + U64(haccess.data_pa16));
    reporter.Check(haccess_ok,
                   "HS HFENCE/HSV.D/HLV.D/HLVX.WU use guest context and execute-only permissions");
    const RunResult hvu = RunPhase(&dut, Phase::kHAccessVu, kDataHost + 16);
    const bool hvu_ok = hvu.done && hvu.traps == 0 &&
                        hvu.data_pa == kMagic && hvu.data_pa8 == kMagic &&
                        hvu.data_pa16 == Addi(9, 0, 123);
    if (!hvu_ok)
      reporter.Mismatch("h.guest.vu", "VU translation with HU=0 and U-page permissions",
                        "traps=" + Dec(hvu.traps) + " data=" + U64(hvu.data_pa) +
                        " load=" + U64(hvu.data_pa8) + " hlvx=" + U64(hvu.data_pa16));
    reporter.Check(hvu_ok,
                   "HS guest VU access with HU=0 still uses vsatp and U-page permissions");
    const RunResult hvirtual = RunPhase(&dut, Phase::kHVirtual, 0);
    const bool hvirtual_ok = hvirtual.traps == 1 &&
                             hvirtual.first_trap.cause == 22 &&
                             hvirtual.first_trap.tval == 0 && hvirtual.data_pa == 0;
    if (!hvirtual_ok)
      reporter.Mismatch("h.virtual", "cause22, zero tval and no younger store",
                        "cause=" + U64(hvirtual.first_trap.cause) +
                        " tval=" + U64(hvirtual.first_trap.tval) + " data=" + U64(hvirtual.data_pa));
    reporter.Check(hvirtual_ok,
                   "HLV in VS traps as virtual instruction before a younger store can become visible");
    const RunResult mprv = RunPhase(&dut, Phase::kMprv, kDataHost + 8);
    const bool mprv_ok = mprv.done && mprv.traps == 0 &&
                         mprv.data_pa == kMagic && mprv.data_pa8 == kMagic &&
                         !mprv.imem_code_pa;
    if (!mprv_ok)
      reporter.Mismatch("h.mprv", "VS data translation with physical M fetch",
                        "traps=" + Dec(mprv.traps) + " data=" + U64(mprv.data_pa) +
                        " load=" + U64(mprv.data_pa8));
    reporter.Check(mprv_ok,
                   "MPRV/MPP/MPV translate M-mode data as VS without translating M instruction fetch");
    passed = data_ok && gpf_ok && store_ok && im_ok && haccess_ok && hvu_ok && hvirtual_ok && mprv_ok;
    detail = "data: host=" + U64(data.data_pa) + " fetch_pa=" +
             std::string(data.imem_code_pa ? "yes" : "no") + "; gpf: cause=" +
             U64(gpf.first_trap.cause) + " htval=" + U64(gpf.first_trap.htval) +
             "; store: cause=" + U64(st.first_trap.cause) + "; implicit: htval=" +
             U64(im.first_trap.htval);
  } catch (const std::exception& f) {
    reporter.Mismatch("run", "the V=1 translation experiment completes",
                      "contract violated");
    passed = false;
    detail = "contract violated: " + std::string(f.what());
  }

  dut.final();
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
