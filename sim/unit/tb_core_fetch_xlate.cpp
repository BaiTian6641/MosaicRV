// ============================================================================
// tb_core_fetch_xlate.cpp -- CASE=fetch.translation_required.
//
// ------------------------------------------------------------------ the claim
//
// Sv39 is advertised in the p1/p2/p3 ISA strings, but instruction fetch appears
// not to be translated: the I-cache request carries the virtual PC
// (rtl/core/mosaic_core.sv `ic_cpu_req.addr = fetch_next_pc`), the page-table
// walker serves stores and loads only (`ptw_xl_req_valid = !ptw_busy_q &&
// (st_req_valid || lq_xl_req_valid)`), and no fetch-side TLB exists.
//
// That is an inference from the RTL. It is invisible in every existing case
// because every existing case runs its text identity-mapped, where a translated
// fetch and an untranslated one read the same bytes. This driver makes the two
// worlds differ and observes which one the machine is in.
//
// ------------------------------------------------------------- the experiment
//
// One Sv39 page table maps a virtual page to a *different* physical page:
//
//     VA 0x8000_1000  ->  PA 0x8000_2000      (the "real" S-mode code)
//     VA 0x8000_3000  ->  PA 0x8000_4000      (the data page both variants store to)
//
// The page physically at 0x8000_1000 -- the address the virtual address would
// denote if translation were ignored -- holds a second program that is
// byte-identical to the real one except for the magic value it stores:
//
//     real  (PA 0x8000_2000): stores 0xC0DE_0001 to VA 0x8000_3000
//     decoy (PA 0x8000_1000): stores 0xDEC0_0001 to VA 0x8000_3000
//
// M-mode enables Sv39, sets PMP so S-mode may fetch RAM, and `mret`s into the
// S-mode stub at *virtual* 0x8000_1000. From there the observable facts decide
// the question with no appeal to the RTL text:
//
//   * the address the core presents on its instruction port (kCodePa = the
//     fetch was translated, kCodeVa = it was not);
//   * the value that lands in physical memory at 0x8000_4000 (the real magic or
//     the decoy magic, i.e. which bytes were executed).
//
// The data page is reached through the *data* translation path in both worlds,
// which existing cases already exercise, so a store at 0x8000_4000 with a
// decoy magic is not a broken data path: it is the wrong *program* having run.
//
// A third phase runs the same experiment with the code entered at 0x9000_0000,
// a canonical Sv39 virtual address *outside* the platform's physical map,
// mapped to the same physical page. That is the shape a kernel's own text has.
// There the two worlds do not merely differ in which bytes run: a translated
// fetch reads the mapped page, while an untranslated fetch is drawn at an
// address above RAM, which PMP denies for an S-mode access -- so the untranslated
// world cannot fetch at all, and the machine takes an instruction access fault
// whose `tval` is the virtual address.
//
// The spec-correct outcome -- and therefore the case's PASS condition -- is the
// translated one: the entry fetch reads PA 0x8000_2000 and the real magic lands.
//
// --------------------------------------------------------------- what it is not
//
// This driver changes no RTL and no advertisement. It establishes the fact; the
// fix is a separate decision. It is registered `"pending": true` because the
// capability it checks is not delivered until instruction fetch is translated.
// ============================================================================

#include <verilated.h>

#include <array>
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
#include "memory_model.h"
#include "mosaic_platform.h"
#include "sim_common.h"

using mosaic::AccessStatus;
using mosaic::MemoryModel;

namespace {

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw std::runtime_error(where + ": " + detail);
}

std::string U64(uint64_t v) { return mosaic::Hex(v); }
std::string Dec(uint64_t v) { return std::to_string(v); }
bool Trace() { return std::getenv("XLATE_TRACE") != nullptr; }

// ----------------------------------------------------------------- exceptions
// The causes this experiment can produce, named for the evidence block.
const char* CauseName(uint64_t cause) {
  switch (cause) {
    case 0: return "instruction address misaligned";
    case 1: return "instruction access fault";
    case 2: return "illegal instruction";
    case 3: return "breakpoint";
    case 5: return "load access fault";
    case 7: return "store access fault";
    case 12: return "instruction page fault";
    case 13: return "load page fault";
    case 15: return "store page fault";
    default: return "other";
  }
}

// ------------------------------------------------------------------- the map
constexpr uint64_t kRamBase = MOSAIC_RAM_BASE;              // 0x8000_0000
constexpr uint64_t kRamEnd = kRamBase + MOSAIC_RAM_SIZE;    // 0x8020_0000

constexpr uint64_t kProgM = kRamBase;                       // M-mode setup code
constexpr uint64_t kProgH = kRamBase + 0x100;               // M-mode trap handler

// The virtual address the S-mode code is entered at, and the physical address
// the real code lives at. They are deliberately different pages, and the
// physical page at kCodeVa holds the decoy.
constexpr uint64_t kCodeVa = kRamBase + 0x1000;             // 0x8000_1000
constexpr uint64_t kCodePa = kRamBase + 0x2000;             // 0x8000_2000

// The data page both variants store to, and its physical backing.
constexpr uint64_t kDataVa = kRamBase + 0x3000;             // 0x8000_3000
constexpr uint64_t kDataPa = kRamBase + 0x4000;             // 0x8000_4000

// The page tables: root, level 1, level 0. Each must be page-aligned -- a PTE
// stores a page number, so a table that is not on a page boundary silently
// points the walk at the page it happens to sit in.
constexpr uint64_t kRoot = kRamBase + 0x5000;
constexpr uint64_t kL1   = kRamBase + 0x6000;
constexpr uint64_t kL0   = kRamBase + 0x7000;
constexpr uint64_t kL0b  = kRamBase + 0x8000;   // reached through kL1[128]

constexpr uint64_t kSatpSv39 = 8;
constexpr uint64_t kMagicReal = 0xC0DE0001ull;
constexpr uint64_t kMagicDecoy = 0xDEC00001ull;

// The invalidation phase: the same entry VA kCodeVa is *remapped* from kCodePa
// to a second physical page while the machine is running, under an SFENCE.VMA.
// The page kCodeVa's own physical address holds a bare ECALL; the page the
// remap sends it to holds the code that stores this second magic. A translated
// fetch that honours the fence reads the second page; a stale I-TLB entry keeps
// reading the first, and the machine loops in ECALL forever and stores nothing.
constexpr uint64_t kCodePa2   = kRamBase + 0xa000;           // 0x8000_a000
constexpr uint64_t kMagicReal2 = 0xC0DE0002ull;

// The kernel-symptom phase: a canonical Sv39 virtual address that is *outside*
// the platform's physical map, mapped to kCodePa. Under Sv39 a fetch of it must
// walk and read the mapped page; an untranslated fetch would use the virtual
// address as a physical one, which PMP denies for an S-mode access -- the
// address shape a kernel's own text is mapped at.
//   0x9000_0000: VPN2 = 2, VPN1 = 128, VPN0 = 0 (canonical: bits 63:39 = 0).
constexpr uint64_t kHighVa = 0x90000000ull;

// ------------------------------------------------------------------- CSRs
constexpr uint32_t kCsrMstatus = 0x300, kCsrMtvec = 0x305, kCsrMepc = 0x341,
                   kCsrSatp = 0x180, kCsrPmpcfg0 = 0x3A0, kCsrPmpaddr0 = 0x3B0;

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
uint32_t Addi(uint32_t rd, uint32_t rs1, int32_t imm) {
  return EncI(imm, rs1, 0, rd, 0x13);
}
uint32_t Or(uint32_t rd, uint32_t rs1, uint32_t rs2) {
  return EncR(0, rs2, rs1, 6, rd, 0x33);
}
uint32_t Slli(uint32_t rd, uint32_t rs1, uint32_t sh) {
  return EncI(static_cast<int32_t>(sh), rs1, 1, rd, 0x13);
}
uint32_t Srli(uint32_t rd, uint32_t rs1, uint32_t sh) {
  return EncI(static_cast<int32_t>(sh), rs1, 5, rd, 0x13);
}
uint32_t Sd(uint32_t rs2, uint32_t rs1, int32_t imm) {
  return EncS(imm, rs2, rs1, 3, 0x23);
}
uint32_t Csrrw(uint32_t rd, uint32_t csr, uint32_t rs1) {
  return EncI(static_cast<int32_t>(csr), rs1, 1, rd, 0x73);
}
uint32_t Mret() { return EncI(0x302, 0, 0, 0, 0x73); }
uint32_t Ecall() { return EncI(0x000, 0, 0, 0, 0x73); }
// SFENCE.VMA x0, x0: funct7 0001001, rs1 = rs2 = x0 (all address spaces, all
// addresses), rd = x0. It is the fence whose I-TLB invalidation this phase
// proves.
uint32_t SfenceVma() { return EncI(0x120, 0, 0, 0, 0x73); }
uint32_t Jal(uint32_t rd, int32_t off) {
  const uint32_t o = static_cast<uint32_t>(off) & 0x1FFFFF;
  return ((o >> 20) & 1) << 31 | ((o >> 1) & 0x3FF) << 21 | ((o >> 11) & 1) << 20 |
         ((o >> 12) & 0xFF) << 12 | (rd << 7) | 0x6F;
}

// ------------------------------------------------------------ the emitter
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
    if (value <= 0xFFFFFFFFull) {
      Li32(rd, static_cast<uint32_t>(value));
      return;
    }
    Li32(rd, static_cast<uint32_t>(value >> 32));
    W(Slli(rd, rd, 32));
    Li32(31u, static_cast<uint32_t>(value & 0xFFFFFFFFull));
    W(Or(rd, rd, 31u));
  }
};

// A PTE, field by field.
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
uint64_t Pp(uint64_t page_addr) { return page_addr >> 12; }

// The S-mode program, emitted twice: once at the real physical page and once at
// the decoy physical page. The only difference is the magic it stores.
void EmitSmode(std::map<uint64_t, uint32_t>* img, uint64_t at, uint64_t magic) {
  Emitter e{img, at};
  e.Li(5, kDataVa);      // t0 = the virtual data address
  e.Li(6, magic);        // t1 = the magic this variant stores
  e.W(Sd(6, 5, 0));      // sd t1, 0(t0)
  e.W(Jal(0, 0));        // spin
}

void BuildImage(std::map<uint64_t, uint32_t>* img, uint64_t entry_va) {
  // ------------------------------------------------------------------ M-mode
  {
    Emitter e{img, kProgM};
    e.Li(5, kProgH);                       e.W(Csrrw(0, kCsrMtvec, 5));
    // One unlocked TOR PMP entry covering [0, end of RAM) with R/W/X, so an
    // S-mode fetch of the mapped page is permitted by PMP and the experiment
    // measures translation rather than protection.
    e.Li(5, 0x0F);                         e.W(Csrrw(0, kCsrPmpcfg0, 5));
    e.Li(5, kRamEnd >> 2);                 e.W(Csrrw(0, kCsrPmpaddr0, 5));
    // satp = Sv39 | root PPN.
    e.Li(5, (kSatpSv39 << 60) | Pp(kRoot)); e.W(Csrrw(0, kCsrSatp, 5));
    // mret into the S-mode stub at its VIRTUAL address.
    e.Li(5, entry_va);                     e.W(Csrrw(0, kCsrMepc, 5));
    e.Li(5, 0x800);                        e.W(Csrrw(0, kCsrMstatus, 5));
    e.W(Mret());
    e.W(Jal(0, 0));
  }
  // The M-mode handler: the harness reads the trap stream from the tb ports, so
  // the handler only has to park the core safely if anything faults.
  {
    Emitter e{img, kProgH};
    e.W(Jal(0, 0));
  }
  // The real code, and the decoy at the virtual address's own physical page.
  EmitSmode(img, kCodePa, kMagicReal);
  EmitSmode(img, kCodeVa, kMagicDecoy);
}

// The invalidation-phase program. M-mode enables Sv39 with the same tables the
// experiment builds (kCodeVa -> kCodePa), and enters S-mode at kCodeVa, whose
// physical page holds a bare `ecall`. The trap runs an M-mode handler that
// (1) rewrites the level-0 PTE for kCodeVa to point at kCodePa2, (2) executes
// SFENCE.VMA x0, x0, and (3) returns to S-mode at the *same* virtual address.
// The next fetch must therefore use the new PTE; a stale I-TLB entry would send
// it back to kCodePa, where the `ecall` repeats forever and the second magic is
// never stored.
void BuildImageSfence(std::map<uint64_t, uint32_t>* img) {
  // ------------------------------------------------------------------ M-mode
  {
    Emitter e{img, kProgM};
    e.Li(5, kProgH);                       e.W(Csrrw(0, kCsrMtvec, 5));
    e.Li(5, 0x0F);                         e.W(Csrrw(0, kCsrPmpcfg0, 5));
    e.Li(5, kRamEnd >> 2);                 e.W(Csrrw(0, kCsrPmpaddr0, 5));
    e.Li(5, (kSatpSv39 << 60) | Pp(kRoot)); e.W(Csrrw(0, kCsrSatp, 5));
    e.Li(5, kCodeVa);                      e.W(Csrrw(0, kCsrMepc, 5));
    e.Li(5, 0x800);                        e.W(Csrrw(0, kCsrMstatus, 5));
    e.W(Mret());
    e.W(Jal(0, 0));
  }
  // ------------------------------------------------------------- the handler
  {
    Emitter e{img, kProgH};
    // Rewrite kL0[1] (VPN0 = 1) to map kCodeVa to kCodePa2, an executable leaf
    // with A=D=1 so the walk needs no further write. The tables are physical
    // here: the handler runs in M-mode, where translation is off.
    e.Li(5, kL0 + 8ull * 1);
    e.Li(6, Pte(Pp(kCodePa2), true, true, false, true, false, false, true, true));
    e.W(Sd(6, 5, 0));
    e.W(SfenceVma());
    // Return to S-mode at the virtual address whose mapping just changed.
    e.Li(5, kCodeVa);                      e.W(Csrrw(0, kCsrMepc, 5));
    e.Li(5, 0x800);                        e.W(Csrrw(0, kCsrMstatus, 5));
    e.W(Mret());
  }
  // The page at kCodeVa's physical address: one ECALL, then a park.
  {
    Emitter e{img, kCodePa};
    e.W(Ecall());
    e.W(Jal(0, 0));
  }
  // The page the remap sends kCodeVa to: stores the second magic, then parks.
  EmitSmode(img, kCodePa2, kMagicReal2);
}

// --------------------------------------------------------- 64-bit memory I/O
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

void BuildTables(MemoryModel* mem) {
  auto put = [&](uint64_t table, unsigned index, uint64_t value) {
    if (!MemWrite8(mem, table + 8ull * index, value, 0xFF)) {
      Fail("tables", "cannot write the PTE at " + U64(table + 8ull * index));
    }
  };
  // VPN2 = 2, VPN1 = 0 for both the code VA (VPN0 = 1) and the data VA (VPN0 = 3).
  put(kRoot, 2, PteNonleaf(kL1));
  put(kL1, 0, PteNonleaf(kL0));
  // VA 0x8000_1000 -> PA 0x8000_2000: readable/executable/... A=D=1 so no walk
  // writes a PTE during the measurement.
  put(kL0, 1, Pte(Pp(kCodePa), true, true, false, true, false, false, true, true));
  // VA 0x8000_3000 -> PA 0x8000_4000: read/write.
  put(kL0, 3, Pte(Pp(kDataPa), true, true, true, false, false, false, true, true));
  // VA 0x9000_0000 -> PA 0x8000_2000: the kernel-symptom page. Its virtual
  // address is outside the platform's physical map, so an untranslated fetch of
  // it cannot be backed by memory at all.
  put(kL1, 128, PteNonleaf(kL0b));
  put(kL0b, 0, Pte(Pp(kCodePa), true, true, false, true, false, false, true, true));
}

// ============================================================================
// The harness
// ============================================================================
struct Retire {
  uint64_t pc = 0;
  uint32_t insn = 0;
  uint32_t len = 0;
  bool trap = false;
  uint64_t cause = 0;
  uint64_t tval = 0;
  bool store = false;
  uint64_t store_addr = 0;
  uint64_t store_data = 0;
};

struct ImemBeat {
  uint64_t cycle = 0;
  uint64_t addr = 0;
  uint32_t priv = 0;
};

struct CoreObs {
  uint64_t trap_count = 0;
  uint64_t trap_cause[4] = {0, 0, 0, 0};
  uint64_t trap_tval[4] = {0, 0, 0, 0};
  uint64_t trap_epc[4] = {0, 0, 0, 0};
};

struct DataTxn {
  uint64_t cycle = 0;
  uint64_t addr = 0;
  bool we = false;
  uint64_t wdata = 0;
  bool fault = false;
};

template <typename Wide>
uint64_t PayloadLane(const Wide& wide, uint32_t lane) {
  return static_cast<uint64_t>(wide[lane * 2]) |
         (static_cast<uint64_t>(wide[lane * 2 + 1]) << 32);
}

uint64_t PackedLane(uint64_t packed, uint32_t lane, uint32_t width) {
  const uint64_t mask = (width >= 64) ? ~0ull : ((1ull << width) - 1ull);
  return (packed >> (lane * width)) & mask;
}

// Read `n` instruction bytes starting at `addr` out of the image. A word the
// image does not define reads as `jal x0, 0` (the sv39 driver's convention), so
// a fetch that leaves the program parks rather than executing noise. A
// cache-enabled L1I asks for 8-byte beats and a cache-disabled one for the
// 4-byte word at the PC, so the width is taken from the request.
uint64_t ReadInsnBytes(const std::map<uint64_t, uint32_t>& img, uint64_t addr,
                       unsigned n) {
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

class Harness {
 public:
  Harness(Vmosaic_core_tb* dut, MemoryModel* mem, std::map<uint64_t, uint32_t>* img)
      : dut_(dut), mem_(mem), img_(img) {}

  void SetCache(bool en) { cache_en_ = en ? 1 : 0; }
  uint64_t cycles() const { return cycles_; }
  const std::vector<ImemBeat>& imem() const { return imem_; }
  const std::vector<DataTxn>& data() const { return data_; }
  const std::vector<Retire>& retires() const { return retires_; }
  const CoreObs& obs() const { return obs_; }

  void Reset(int n) {
    for (int i = 0; i < n; i++) Cycle(true);
  }

  void Cycle(bool rst) {
    dut_->rst = rst ? 1 : 0;
    dut_->cache_en_i = cache_en_;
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
    // Instruction port.
    dut_->imem_req_ready_i = 1;
    dut_->imem_rsp_valid_i = !imem_ready_.empty() ? 1 : 0;
    if (!imem_ready_.empty()) {
      dut_->imem_rsp_rdata_i = imem_ready_.front().word;
      dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i = imem_ready_.front().id;
      dut_->imem_rsp_epoch_i = imem_ready_.front().epoch;
      dut_->imem_rsp_len_i = imem_ready_.front().len;
    } else {
      dut_->imem_rsp_rdata_i = 0;
      dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i = 0;
      dut_->imem_rsp_epoch_i = 0;
      dut_->imem_rsp_len_i = 0;
    }
    // Data port.
    dut_->dmem_req_ready_i = 1;
    dut_->dmem_rsp_valid_i = !dmem_ready_.empty() ? 1 : 0;
    if (!dmem_ready_.empty()) {
      dut_->dmem_rsp_rdata_i = dmem_ready_.front().rdata;
      dut_->dmem_rsp_fault_i = dmem_ready_.front().fault ? 1 : 0;
    } else {
      dut_->dmem_rsp_rdata_i = 0;
      dut_->dmem_rsp_fault_i = 0;
    }
    // The standalone PTW and TLB DUTs beside the core are parked.
    dut_->ptw_xl_valid_i = 0;
    dut_->ptw_xl_va_i = 0;
    dut_->ptw_xl_kind_i = 0;
    dut_->ptw_xl_priv_i = 0;
    dut_->ptw_xl_mode_i = 0;
    dut_->ptw_xl_ppn_i = 0;
    dut_->ptw_xl_sum_i = 0;
    dut_->ptw_xl_mxr_i = 0;
    dut_->ptw_xl_cancel_i = 0;
    dut_->ptw_xl_rsp_ready_i = 1;
    dut_->ptw_mem_req_ready_i = 1;
    dut_->ptw_mem_rsp_valid_i = 0;
    dut_->ptw_mem_rsp_rdata_i = 0;
    dut_->ptw_mem_rsp_fault_i = 0;
    dut_->tlb_xl_valid_i = 0;
    dut_->tlb_xl_va_i = 0;
    dut_->tlb_xl_kind_i = 0;
    dut_->tlb_xl_priv_i = 0;
    dut_->tlb_xl_mode_i = 0;
    dut_->tlb_xl_ppn_i = 0;
    dut_->tlb_xl_asid_i = 0;
    dut_->tlb_xl_sum_i = 0;
    dut_->tlb_xl_mxr_i = 0;
    dut_->tlb_xl_cancel_i = 0;
    dut_->tlb_xl_rsp_ready_i = 1;
    dut_->tlb_sfence_valid_i = 0;
    dut_->tlb_sfence_va_i = 0;
    dut_->tlb_sfence_has_va_i = 0;
    dut_->tlb_sfence_asid_i = 0;
    dut_->tlb_sfence_has_asid_i = 0;
    dut_->tlb_satp_write_i = 0;
    dut_->tlb_mem_req_ready_i = 1;
    dut_->tlb_mem_rsp_valid_i = 0;
    dut_->tlb_mem_rsp_rdata_i = 0;
    dut_->tlb_mem_rsp_fault_i = 0;
    // The redirect arbiter, the external-write port and the cache-line bridge.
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

    dut_->clk = 0;
    dut_->eval();

    // Sample the trap stream and the retire bus before the edge.
    if (dut_->o_trap_valid_o != 0 && !rst) {
      CoreObs& o = obs_;
      if (o.trap_count < 4) {
        o.trap_cause[o.trap_count] = dut_->o_trap_cause_o;
        o.trap_tval[o.trap_count] = dut_->o_trap_tval_o;
        o.trap_epc[o.trap_count] = dut_->o_trap_epc_o;
      }
      o.trap_count++;
      if (Trace()) {
        std::printf("    [trap] cycle=%llu cause=%llu tval=%s epc=%s priv=%u\n",
                    static_cast<unsigned long long>(cycles_),
                    static_cast<unsigned long long>(dut_->o_trap_cause_o),
                    U64(dut_->o_trap_tval_o).c_str(),
                    U64(dut_->o_trap_epc_o).c_str(),
                    static_cast<unsigned>(dut_->o_priv_o));
      }
    }
    const uint32_t ret_mask = static_cast<uint32_t>(dut_->ev_valid_o);
    for (uint32_t lane = 0; lane < 2; lane++) {
      if (((ret_mask >> lane) & 1u) == 0u) continue;
      Retire r;
      r.pc = PayloadLane(dut_->ev_pc_o, lane);
      r.insn = static_cast<uint32_t>(PackedLane(
          static_cast<uint64_t>(dut_->ev_insn_o), lane, 32));
      r.len = static_cast<uint32_t>(PackedLane(
          static_cast<uint64_t>(dut_->ev_len_o), lane, 3));
      r.trap = PackedLane(static_cast<uint64_t>(dut_->ev_trap_o), lane, 1) != 0;
      r.cause = PayloadLane(dut_->ev_trap_cause_o, lane);
      r.tval = PayloadLane(dut_->ev_trap_tval_o, lane);
      r.store = PackedLane(static_cast<uint64_t>(dut_->ev_store_o), lane, 1) != 0;
      r.store_addr = PayloadLane(dut_->ev_store_addr_o, lane);
      r.store_data = PayloadLane(dut_->ev_store_data_o, lane);
      retires_.push_back(r);
      if (Trace()) {
        std::printf("    [retire] cycle=%llu pc=%s insn=%08x len=%u%s%s\n",
                    static_cast<unsigned long long>(cycles_), U64(r.pc).c_str(),
                    r.insn, r.len, r.trap ? " TRAP" : "",
                    r.store ? " STORE" : "");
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
    const uint32_t priv_now = static_cast<uint32_t>(dut_->o_priv_o);

    dut_->clk = 1;
    dut_->eval();
    dut_->clk = 0;
    dut_->eval();
    ++cycles_;

    if (imem_pop) imem_ready_.pop_front();
    if (dmem_pop) dmem_ready_.pop_front();
    if (imem_accept) {
      imem_.push_back({cycles_, imem_addr, priv_now});
      if (Trace()) {
        std::printf("    [imem] cycle=%llu addr=%s priv=%u\n",
                    static_cast<unsigned long long>(cycles_), U64(imem_addr).c_str(),
                    priv_now);
      }
      // The identity and epoch travel with the word; a model that answered with
      // the newest id would have every response dropped with more than one
      // request outstanding.
      // The word (or, for a line beat, the doubleword) at the requested
      // address, and the fetched instruction's own length for the front end.
      const uint64_t data = ReadInsnBytes(*img_, imem_addr, 1u << (imem_size & 7u));
      ImemRsp r;
      r.word = data;
      r.len = ((data & 3u) == 3u) ? 4 : 2;
      r.id = imem_id;
      r.epoch = imem_epoch;
      imem_ready_.push_back(r);
    }
    if (dmem_accept) {
      Rsp r;
      if (dmem_we) {
        r.fault = !MemWrite8(mem_, dmem_addr, dmem_wdata, dmem_wstrb);
        r.rdata = 0;
      } else {
        r.fault = !MemRead8(mem_, dmem_addr, &r.rdata);
        if (r.fault) r.rdata = 0;
      }
      data_.push_back({cycles_, dmem_addr, dmem_we, dmem_wdata, r.fault});
      if (Trace()) {
        std::printf("    [dmem] cycle=%llu %s addr=%s wdata=%s fault=%d priv=%u\n",
                    static_cast<unsigned long long>(cycles_), dmem_we ? "w" : "r",
                    U64(dmem_addr).c_str(), U64(dmem_wdata).c_str(), r.fault ? 1 : 0,
                    priv_now);
      }
      dmem_ready_.push_back(r);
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
  int cache_en_ = 0;
  std::deque<ImemRsp> imem_ready_;
  std::deque<Rsp> dmem_ready_;
  std::vector<ImemBeat> imem_;
  std::vector<DataTxn> data_;
  std::vector<Retire> retires_;
  CoreObs obs_;
};

// ============================================================================
// One run of the experiment
// ============================================================================
struct RunResult {
  uint64_t entry_va = 0;
  bool store_seen = false;
  uint64_t stored_magic = 0;
  uint64_t store_addr = 0;
  bool entry_fetch_from_va = false;   // the entry fetch used the VA itself
  bool entry_fetch_from_pa = false;   // ... or the mapped physical page
  uint64_t entry_fetch_addr = 0;
  uint64_t entry_fetch_cycle = 0;
  uint64_t va_fetch_count = 0;        // fetches in [entry_va, entry_va+4KiB)
  uint64_t pa_fetch_count = 0;        // fetches in [kCodePa, kCodePa+4KiB)
  std::vector<uint64_t> fetch_addrs;  // unique, in order
  std::vector<Retire> s_retires;      // retired instructions at/above entry_va
  uint64_t trap_count = 0;
  uint64_t trap_cause0 = 0, trap_tval0 = 0, trap_epc0 = 0;
};

RunResult RunOne(Vmosaic_core_tb* dut, bool cache_en, std::map<uint64_t, uint32_t>* img,
                 uint64_t entry_va) {
  MemoryModel local;
  // Fresh tables and a fresh physical memory for every phase: nothing the
  // previous world wrote can be mistaken for this one's.
  BuildTables(&local);
  Harness h(dut, &local, img);
  h.SetCache(cache_en);
  h.Reset(8);

  RunResult out;
  auto note_store = [&out](const std::vector<Retire>& retires) {
    for (const Retire& r : retires) {
      if (r.store && (r.store_addr == kDataVa || r.store_addr == kDataPa)) {
        out.stored_magic = r.store_data;
        out.store_seen = true;
        out.store_addr = r.store_addr;
      }
    }
  };
  for (uint64_t i = 0; i < 20000; i++) {
    h.Cycle(false);
    for (const DataTxn& t : h.data()) {
      if (t.we && t.addr == kDataPa) {
        out.store_addr = t.addr;
      }
    }
    // The committed store's own data is the authoritative probe: with the L1D
    // enabled a dirty line need not reach memory before the run ends.
    note_store(h.retires());
    if (out.store_seen) break;
  }
  // Let the retire stream drain.
  for (int i = 0; i < 20; i++) h.Cycle(false);
  note_store(h.retires());

  // Fall back to the physical page both variants write, if no store retired.
  if (!out.store_seen) {
    uint64_t magic = 0;
    if (MemRead8(&local, kDataPa, &magic) && magic != 0) {
      out.store_seen = true;
      out.stored_magic = magic;
      out.store_addr = kDataPa;
    }
  }

  // The unique fetch addresses, in order.
  std::set<uint64_t> seen;
  for (const ImemBeat& b : h.imem()) {
    if (seen.insert(b.addr).second) out.fetch_addrs.push_back(b.addr);
  }
  out.entry_va = entry_va;
  // The transition under test is the first fetch of the S-mode code. M-mode
  // code lives below entry_va, so the first beat at or above it is the entry
  // fetch: no reliance on a privilege sample that may lag the redirect.
  for (const ImemBeat& b : h.imem()) {
    if (b.addr >= entry_va) {
      out.entry_fetch_addr = b.addr;
      out.entry_fetch_cycle = b.cycle;
      out.entry_fetch_from_va = (b.addr < entry_va + 0x1000);
      out.entry_fetch_from_pa = (b.addr >= kCodePa && b.addr < kCodePa + 0x1000);
      break;
    }
  }
  for (const ImemBeat& b : h.imem()) {
    if (b.addr >= entry_va && b.addr < entry_va + 0x1000) out.va_fetch_count++;
    if (b.addr >= kCodePa && b.addr < kCodePa + 0x1000) out.pa_fetch_count++;
  }
  for (const Retire& r : h.retires()) {
    if (r.pc >= entry_va && r.pc < entry_va + 0x1000) out.s_retires.push_back(r);
  }
  out.trap_count = h.obs().trap_count;
  out.trap_cause0 = h.obs().trap_cause[0];
  out.trap_tval0 = h.obs().trap_tval[0];
  out.trap_epc0 = h.obs().trap_epc[0];
  return out;
}

void ReportPhase(mosaic::Reporter* reporter, const std::string& label, bool cache_en,
                 const RunResult& r) {
  std::printf("  ---- phase %s (cache_en_i=%d) ----\n", label.c_str(), cache_en ? 1 : 0);
  std::printf("    VA the code is entered at : %s\n", U64(r.entry_va).c_str());
  std::printf("    PA the real code lives at : %s\n", U64(kCodePa).c_str());
  std::printf("    VA -> PA data page        : %s -> %s\n", U64(kDataVa).c_str(),
              U64(kDataPa).c_str());
  std::printf("    distinct instruction-fetch addresses, in order:\n");
  for (size_t i = 0; i < r.fetch_addrs.size() && i < 80; i++) {
    std::printf("      %s\n", U64(r.fetch_addrs[i]).c_str());
  }
  if (r.entry_fetch_from_pa || r.entry_fetch_from_va) {
    std::printf("    first S-mode fetch: cycle=%llu addr=%s  -> %s\n",
                static_cast<unsigned long long>(r.entry_fetch_cycle),
                U64(r.entry_fetch_addr).c_str(),
                r.entry_fetch_from_pa ? "MAPPED PHYSICAL PAGE (translated)"
                                      : "THE VIRTUAL ADDRESS ITSELF (untranslated)");
  } else {
    std::printf("    first S-mode fetch: none observed (no fetch at or above the"
                " entry VA was issued)\n");
  }
  std::printf("    fetches in the VA window: %s; in the mapped PA window: %s\n",
              Dec(r.va_fetch_count).c_str(), Dec(r.pa_fetch_count).c_str());
  std::printf("    instructions retired at or above the entry VA (pc, insn):\n");
  for (size_t i = 0; i < r.s_retires.size() && i < 16; i++) {
    std::printf("      %s  %08x%s\n", U64(r.s_retires[i].pc).c_str(),
                r.s_retires[i].insn, r.s_retires[i].trap ? "  TRAP" : "");
  }
  std::printf("    committed store at %s : %s magic=%s\n",
              U64(r.store_addr).c_str(), r.store_seen ? "observed" : "NOT observed",
              r.store_seen ? U64(r.stored_magic).c_str() : "-");
  if (r.store_seen && r.stored_magic == kMagicDecoy) {
    std::printf("      (the decoy program's LUI x6, 0xDEC00 committed)\n");
  } else if (r.store_seen && r.stored_magic == kMagicReal) {
    std::printf("      (the real program's LUI x6, 0xC0DE0 committed)\n");
  }
  std::printf("    magic expected if translated: %s\n", U64(kMagicReal).c_str());
  std::printf("    magic expected if not       : %s\n", U64(kMagicDecoy).c_str());
  std::printf("    traps: count=%s",
              Dec(r.trap_count).c_str());
  if (r.trap_count > 0) {
    std::printf(" cause=%s (%s) tval=%s epc=%s",
                Dec(r.trap_cause0).c_str(), CauseName(r.trap_cause0),
                U64(r.trap_tval0).c_str(), U64(r.trap_epc0).c_str());
  }
  std::printf("\n");
  (void)reporter;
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

    std::map<uint64_t, uint32_t> img;
    BuildImage(&img, kCodeVa);
    std::map<uint64_t, uint32_t> img_high;
    BuildImage(&img_high, kHighVa);

    const RunResult uncached = RunOne(&dut, false, &img, kCodeVa);
    ReportPhase(&reporter, "L1I path is a wire", false, uncached);
    const RunResult cached = RunOne(&dut, true, &img, kCodeVa);
    ReportPhase(&reporter, "L1I cache enabled", true, cached);
    const RunResult kernel = RunOne(&dut, false, &img_high, kHighVa);
    ReportPhase(&reporter, "kernel text outside RAM", false, kernel);
    // The invalidation phase has its own program: the entry VA is remapped
    // under an SFENCE.VMA and the machine must refetch it through the new PTE.
    std::map<uint64_t, uint32_t> img_sfence;
    BuildImageSfence(&img_sfence);
    const RunResult sfence = RunOne(&dut, false, &img_sfence, kCodeVa);
    ReportPhase(&reporter, "entry VA remapped under SFENCE.VMA", false, sfence);

    // The decisive measurement is the un-cached phase: with the L1I path a wire
    // the memory address IS the address the I-cache request carries, so it is
    // the fetch address itself. The cached phase is corroboration -- the cache
    // is downstream of that address and cannot introduce a translation.
    auto correct = [](const RunResult& r) {
      return r.store_seen && r.stored_magic == kMagicReal && r.entry_fetch_from_pa &&
             !r.entry_fetch_from_va;
    };
    // The invalidation phase: the remapped page's own magic, and never the
    // first page's (whose code loops in ECALL and stores nothing).
    auto invalidated = [](const RunResult& r) {
      return r.store_seen && r.stored_magic == kMagicReal2;
    };
    auto untranslated = [](const RunResult& r) {
      return r.entry_fetch_from_va && r.stored_magic == kMagicDecoy;
    };
    // In the kernel-shape phase the untranslated world cannot reach memory at
    // all: the fetch is drawn at a physical address above RAM, PMP denies it,
    // and the core takes an instruction access fault whose tval is the VA. In
    // the translated world the real program's magic would land instead.
    auto kernel_symptom = [](const RunResult& r) {
      return r.trap_count > 0 && r.trap_cause0 == 1 && r.trap_tval0 == kHighVa &&
             !r.store_seen;
    };
    const bool ok = correct(uncached);
    const bool xl_fence_ok = invalidated(sfence);

    std::printf("  ---- verdict ----\n");
    std::printf("    uncached phase: entry fetch addr=%s magic=%s\n",
                U64(uncached.entry_fetch_addr).c_str(),
                uncached.store_seen ? U64(uncached.stored_magic).c_str() : "-");
    std::printf("    cached   phase: entry fetch addr=%s magic=%s\n",
                U64(cached.entry_fetch_addr).c_str(),
                cached.store_seen ? U64(cached.stored_magic).c_str() : "-");
    std::printf("    kernel-shape phase: entry fetch addr=%s traps=%s",
                U64(kernel.entry_fetch_addr).c_str(), Dec(kernel.trap_count).c_str());
    if (kernel.trap_count > 0) {
      std::printf(" cause=%s (%s) tval=%s", Dec(kernel.trap_cause0).c_str(),
                  CauseName(kernel.trap_cause0), U64(kernel.trap_tval0).c_str());
    }
    std::printf("\n");
    std::printf("    invalidation phase: entry fetch addr=%s magic=%s traps=%s\n",
                U64(sfence.entry_fetch_addr).c_str(),
                sfence.store_seen ? U64(sfence.stored_magic).c_str() : "-",
                Dec(sfence.trap_count).c_str());
    if (ok) {
      std::printf("    VERDICT: instruction fetch is translated (Sv39 fetch works).\n");
    } else if (untranslated(uncached)) {
      std::printf("    VERDICT: instruction fetch is NOT translated. The entry fetch\n");
      std::printf("             used VA %s as a physical address, read the bytes\n",
                  U64(kCodeVa).c_str());
      std::printf("             there instead of the mapped PA %s, and executed\n",
                  U64(kCodePa).c_str());
      std::printf("             that program (magic %s, not %s).\n",
                  U64(kMagicDecoy).c_str(), U64(kMagicReal).c_str());
      if (untranslated(cached)) {
        std::printf("             The cache-enabled phase agrees.\n");
      } else {
        std::printf("             The cache-enabled phase was inconclusive"
                    " (entry fetch %s, magic %s).\n",
                    U64(cached.entry_fetch_addr).c_str(),
                    cached.store_seen ? U64(cached.stored_magic).c_str() : "-");
      }
      if (kernel_symptom(kernel)) {
        std::printf("             A kernel's own text at a VA outside RAM does not\n");
        std::printf("             reach memory at all: the fetch is drawn at the VA,\n");
        std::printf("             PMP denies it, and the machine takes cause %s (%s)\n",
                    Dec(kernel.trap_cause0).c_str(), CauseName(kernel.trap_cause0));
        std::printf("             with tval %s at the first instruction.\n",
                    U64(kernel.trap_tval0).c_str());
      } else {
        std::printf("             The kernel-shape phase did not produce the expected"
                    " denial (traps=%s",
                    Dec(kernel.trap_count).c_str());
        if (kernel.trap_count > 0) {
          std::printf(" cause=%s tval=%s", Dec(kernel.trap_cause0).c_str(),
                      U64(kernel.trap_tval0).c_str());
        }
        std::printf(").\n");
      }
    } else {
      std::printf("    VERDICT: instruction fetch did not complete as either world"
                  " predicts (see traps).\n");
    }

    if (!ok) {
      std::string mismatch =
          "S-mode entry fetch should read PA " + U64(kCodePa) + " and store " +
          U64(kMagicReal) + "; uncached entry fetch=" + U64(uncached.entry_fetch_addr) +
          " magic=" + (uncached.store_seen ? U64(uncached.stored_magic) : std::string("-")) +
          "; cached entry fetch=" + U64(cached.entry_fetch_addr) + " magic=" +
          (cached.store_seen ? U64(cached.stored_magic) : std::string("-"));
      reporter.Mismatch("fetch.translation", "translated fetch", mismatch);
    }
    reporter.Check(ok, "an Sv39 mapping is applied to instruction fetch");
    if (!xl_fence_ok) {
      std::string mismatch =
          "after SFENCE.VMA the remapped entry fetch should read PA " + U64(kCodePa2) +
          " and store " + U64(kMagicReal2) + "; observed magic=" +
          (sfence.store_seen ? U64(sfence.stored_magic) : std::string("-")) +
          " over " + Dec(sfence.trap_count) + " trap(s)";
      reporter.Mismatch("fetch.xlate.invalidate", "SFENCE.VMA invalidates the I-TLB",
                        mismatch);
    }
    reporter.Check(xl_fence_ok,
                   "an SFENCE.VMA invalidates the instruction TLB (a remapped code"
                   " VA is refetched)");
    detail = std::string("uncached: entry=") + U64(uncached.entry_fetch_addr) +
             " magic=" + (uncached.store_seen ? U64(uncached.stored_magic) : std::string("-")) +
             "; cached: entry=" + U64(cached.entry_fetch_addr) + " magic=" +
             (cached.store_seen ? U64(cached.stored_magic) : std::string("-")) +
             "; kernel-shape: traps=" + Dec(kernel.trap_count) + " cause=" +
             Dec(kernel.trap_cause0) + " tval=" + U64(kernel.trap_tval0) +
             "; invalidation: magic=" +
             (sfence.store_seen ? U64(sfence.stored_magic) : std::string("-")) +
             " traps=" + Dec(sfence.trap_count);
    passed = ok && xl_fence_ok;
  } catch (const std::exception& f) {
    reporter.Mismatch("run", "the experiment completes", "contract violated");
    passed = false;
    detail = "contract violated: " + std::string(f.what());
  }

  dut.final();
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
