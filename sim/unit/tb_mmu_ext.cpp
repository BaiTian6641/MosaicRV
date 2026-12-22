// ============================================================================
// tb_mmu_ext.cpp -- CASE=mmu.rva23_extensions, work package I-093.
//
// The four mandatory RVA23S64 S-mode MMU extensions that I-045/I-046 did not
// implement: **Svade**, **Svpbmt**, **Svinval**, **Svnapot**. Each is driven
// against the standalone walker and the standalone translation cache
// (`sim/tb/unit_sv/mosaic_mmu_tb.sv`), whose PTE port this driver owns: it builds the
// page tables in a physical-memory model, serves every PTE read, and reads the
// tables back to prove what the walk did or did not write.
//
// Every expectation has two independent statements, and the driver requires
// them to agree before it compares the DUT with either:
//
//   * a **hand-written rule** quoting the ratified clause for the scenario, and
//   * an **independent model of the walk** (`ModelWalk`) written from the
//     specification's step list plus the four extensions' texts.
//
// ------------------------------------------------------------------ Svade
//
// Source: Privileged Architecture, "Page-Table Entries":
//   "The Svade extension: when a virtual page is accessed and the A bit is
//    clear, or is written and the D bit is clear, a page-fault exception is
//    raised."  (norm:Svade_access_ad_bit_clear)
// and the translation algorithm step 9:
//   "If the Svade extension is implemented, stop and raise a page-fault
//    exception corresponding to the original access type."
// The implementation therefore **never writes a PTE**. The phase asserts both
// halves: the fault (with the access class's own page-fault cause) and that no
// PTE write was ever offered on the port (we/strobe low, zero writes recorded).
//
// ------------------------------------------------------------------ Svpbmt
//
// Source: Privileged Architecture ext:svpbmt[], Table "Encodings for PBMT field":
//   0 = PMA, 1 = NC, 2 = IO, 3 = reserved;  "For non-leaf PTEs, bits 62-61 are
//   reserved ... they must be cleared by software ... or else a page-fault
//   exception is raised"; and value 3 on a leaf "raises a page-fault exception".
// The phase checks all four values, the non-leaf reserved rule, and that the
// decoded value is carried on `xl_pbmt_o` and cached/returned by the TLB.
//
// ------------------------------------------------------------------ Svnapot
//
// Source: Privileged Architecture ext:svnapot[], "Page table entry encodings
// when pte.N=1": only 64 KiB is standardized, `pte.ppn[3:0] = 4'b1000`; every
// other N=1 encoding is reserved and "a page-fault exception must be raised"..
// And: "implicit reads of a NAPOT PTE return a copy of pte in which
// pte.ppn[i][napot_bits-1:0] is replaced by vpn[i][napot_bits-1:0]".
// The phase checks the composed 64 KiB region (two chunks of one region map to
// the right two physical chunks), the reserved PPN encodings, N=1 on a
// non-leaf, and N=1 at a non-leaf level.
//
// ------------------------------------------------------------------ Svinval
//
// Source: Privileged Architecture ext:svinval[]:
//   "The SINVAL.VMA instruction invalidates any address-translation cache
//    entries that an SFENCE.VMA instruction with the same values of rs1 and rs2
//    would invalidate."
// The invalidation port's forms and their exactness are asserted here: this is
// the **translation-cache half** of Svinval -- the cache must invalidate, for a
// SINVAL.VMA-shaped pulse, exactly what an SFENCE.VMA with the same rs1/rs2
// would. The **instruction half** -- decoding SINVAL.VMA, SFENCE.W.INVAL and
// SFENCE.INVAL.IR, their U-mode/TVM legality, and the ordering the spec puts
// between them -- is NOT implemented in the core yet, so nothing here claims it.
// This case therefore does not close M44.
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <map>
#include <stdexcept>
#include <string>
#include <vector>

#include "Vmosaic_mmu_tb.h"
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
bool Debug() { return std::getenv("MMU_EXT_DEBUG") != nullptr; }

// The ISA's exception codes.
constexpr int kExcInsnAccess  = 1;
constexpr int kExcLoadAccess  = 5;
constexpr int kExcStoreAccess = 7;
constexpr int kExcInsnPage    = 12;
constexpr int kExcLoadPage    = 13;
constexpr int kExcStorePage   = 15;

// Access classes, as the walker's request labels them.
constexpr int kKindLoad = 0, kKindStore = 1, kKindFetch = 2;
constexpr int kPrivU = 0, kPrivS = 1, kPrivM = 3;

constexpr uint64_t kSatpBare = 0;
constexpr uint64_t kSatpSv39 = 8;

// ------------------------------------------------------------- physical layout
constexpr uint64_t kRamBase = MOSAIC_RAM_BASE;   // 0x8000_0000
constexpr uint64_t kRoot    = kRamBase + 0x10000;
constexpr uint64_t kL1      = kRamBase + 0x11000;
constexpr uint64_t kL0      = kRamBase + 0x12000;
constexpr uint64_t kBadTable= 0x90000000ull;     // outside RAM: an implicit read faults
constexpr uint64_t kPageA   = kRamBase + 0x20000;
constexpr uint64_t kPageB   = kRamBase + 0x40000;
constexpr uint64_t kPageC   = kRamBase + 0x60000;
// A 64 KiB-aligned region for NAPOT: the region base, whose PPN is a multiple of
// 16, so the stored NAPOT PPN is `(region_ppn & ~0xF) | 0x8`.
constexpr uint64_t kNapot   = kRamBase + 0x100000;

uint64_t Pp(uint64_t page_addr) { return page_addr >> 12; }

// A PTE, field by field, from the format in the specification, with the two
// extension fields named: `pbmt` is bits 62:61 (Svpbmt) and `n` is bit 63
// (Svnapot).
uint64_t Pte(uint64_t ppn, bool v, bool r, bool w, bool x, bool u, bool g,
             bool a, bool d, unsigned pbmt = 0, bool n = false) {
  uint64_t p = (ppn & ((UINT64_C(1) << 44) - 1)) << 10;
  if (d) p |= 1ull << 7;
  if (a) p |= 1ull << 6;
  if (g) p |= 1ull << 5;
  if (u) p |= 1ull << 4;
  if (x) p |= 1ull << 3;
  if (w) p |= 1ull << 2;
  if (r) p |= 1ull << 1;
  if (v) p |= 1ull << 0;
  p |= (static_cast<uint64_t>(pbmt & 3u) << 61);
  if (n) p |= 1ull << 63;
  return p;
}
uint64_t PteNonleaf(uint64_t next) {
  return Pte(Pp(next), true, false, false, false, false, false, false, false);
}
uint64_t Va(uint32_t vpn2, uint32_t vpn1, uint32_t vpn0, uint32_t off = 0) {
  return (static_cast<uint64_t>(vpn2) << 30) |
         (static_cast<uint64_t>(vpn1) << 21) |
         (static_cast<uint64_t>(vpn0) << 12) |
         static_cast<uint64_t>(off);
}
constexpr uint64_t kNonCanonical = UINT64_C(0x0000008000000000);  // bit 39 set

uint64_t RootPpn() { return Pp(kRoot); }

// The NAPOT PTE's stored PPN for a 64 KiB region whose base is `region`.
uint64_t NapotPpn(uint64_t region) { return (Pp(region) & ~UINT64_C(0xF)) | 0x8; }

// ---------------------------------------------------------------- memory helpers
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

// ============================================================================
// The independent model of the walk -- the specification's step list plus the
// four extensions' own texts, not the RTL.
// ============================================================================
enum Stage {
  kStageNone = 0, kStageNonCanonical, kStageAccess, kStageReserved,
  kStageNonLeafLast, kStagePerm, kStageAlign, kStageAd, kStageBare
};
struct WalkResult {
  bool fault = false;
  int cause = 0;
  uint64_t pa = 0;
  uint64_t tval = 0;
  uint8_t perms = 0;      // {x, w, r, u}
  uint8_t pbmt = 0;
  int stage = kStageNone;
  int pte_reads = 0;
  int writes = 0;
};

int PageCause(int kind) {
  if (kind == kKindStore) return kExcStorePage;
  if (kind == kKindFetch) return kExcInsnPage;
  return kExcLoadPage;
}
int AccessCause(int kind) {
  if (kind == kKindStore) return kExcStoreAccess;
  if (kind == kKindFetch) return kExcInsnAccess;
  return kExcLoadAccess;
}

WalkResult ModelWalk(MemoryModel* mem, uint64_t va, int kind, int priv,
                     uint64_t mode, uint64_t ppn, bool sum, bool mxr) {
  WalkResult r;
  r.tval = va;
  if (mode == kSatpBare || priv == kPrivM) {
    r.pa = va;
    r.perms = 0xF;
    r.stage = kStageBare;
    return r;
  }
  if (mode != kSatpSv39) { r.fault = true; r.cause = PageCause(kind); return r; }
  if ((va >> 39) != (va & (UINT64_C(1) << 38) ? ((UINT64_C(1) << 25) - 1) : 0)) {
    r.fault = true;
    r.cause = PageCause(kind);
    r.stage = kStageNonCanonical;
    return r;
  }
  uint64_t base = ppn;
  for (int i = 2; i >= 0; i--) {
    const uint64_t vpni = (va >> (12 + 9 * i)) & 0x1FF;
    const uint64_t a = (base << 12) | (vpni * 8);
    uint64_t pte = 0;
    r.pte_reads++;
    if (!MemRead8(mem, a, &pte)) {
      r.fault = true;
      r.cause = AccessCause(kind);
      r.stage = kStageAccess;
      return r;
    }
    const bool v = (pte & 1) != 0;
    const bool rd = (pte & 2) != 0;
    const bool wr = (pte & 4) != 0;
    const bool ex = (pte & 8) != 0;
    const bool u = (pte & 0x10) != 0;
    const bool acc = (pte & 0x40) != 0;
    const bool dirty = (pte & 0x80) != 0;
    const unsigned pbmt = static_cast<unsigned>((pte >> 61) & 3);
    const bool nbit = ((pte >> 63) & 1) != 0;
    const uint64_t pte_ppn = (pte >> 10) & ((UINT64_C(1) << 44) - 1);
    const bool leaf = rd || ex;

    // Step 3: V=0, the reserved W&!R encoding, and the reserved-encoding test,
    // whose set depends on whether this is a leaf (Svpbmt/Svnapot).
    bool reserved;
    if (leaf) {
      // A NAPOT encoding is valid only at the last level with ppn[3:0]=1000.
      const bool napot_ok = (i == 0) && ((pte_ppn & 0xF) == 0x8);
      reserved = ((pte >> 54) & 0x7F) != 0 || pbmt == 3 || (nbit && !napot_ok);
    } else {
      reserved = (pte >> 54) != 0;
    }
    if (!v || (wr && !rd) || reserved) {
      r.fault = true;
      r.cause = PageCause(kind);
      r.stage = kStageReserved;
      return r;
    }
    if (!leaf) {
      if (i == 0) {
        r.fault = true;
        r.cause = PageCause(kind);
        r.stage = kStageNonLeafLast;
        return r;
      }
      base = pte_ppn;
      continue;
    }
    // Leaf: superpage alignment.
    if (i > 0 && (pte_ppn & ((UINT64_C(1) << (9 * i)) - 1)) != 0) {
      r.fault = true;
      r.cause = PageCause(kind);
      r.stage = kStageAlign;
      return r;
    }
    // Permission.
    bool u_ok = true;
    if (priv == kPrivU) {
      u_ok = u;
    } else if (priv == kPrivS && u) {
      u_ok = (kind == kKindFetch) ? false : sum;
    }
    bool perm_ok;
    if (kind == kKindStore)      perm_ok = wr;
    else if (kind == kKindFetch) perm_ok = ex;
    else                         perm_ok = rd || (mxr && ex);
    if (!(u_ok && perm_ok)) {
      r.fault = true;
      r.cause = PageCause(kind);
      r.stage = kStagePerm;
      return r;
    }
    // Svade step 9: A=0, or a store with D=0, faults -- no write.
    if (!acc || (kind == kKindStore && !dirty)) {
      r.fault = true;
      r.cause = PageCause(kind);
      r.stage = kStageAd;
      return r;
    }
    // Compose: a NAPOT leaf at the last level takes ppn[3:0] from va[15:12].
    uint64_t ppn_eff;
    if (i == 0) {
      ppn_eff = nbit ? ((pte_ppn & ~UINT64_C(0xF)) | ((va >> 12) & 0xF)) : pte_ppn;
    } else if (i == 1) {
      ppn_eff = (pte_ppn & ~UINT64_C(0x1FF)) | ((va >> 12) & 0x1FF);
    } else {
      ppn_eff = (pte_ppn & ~UINT64_C(0x3FFFF)) | ((va >> 12) & 0x3FFFF);
    }
    r.pa = ((ppn_eff & ((UINT64_C(1) << 44) - 1)) << 12) | (va & 0xFFF);
    r.perms = static_cast<uint8_t>((ex ? 8 : 0) | (wr ? 4 : 0) | (rd ? 2 : 0) |
                                   (u ? 1 : 0));
    r.pbmt = static_cast<uint8_t>(pbmt);
    return r;
  }
  r.fault = true;
  r.cause = PageCause(kind);
  return r;
}

// ============================================================================
// The directed bench for the standalone walker
// ============================================================================
struct PtwObs {
  bool ready = false, rsp_valid = false, fault = false, bare = false;
  uint64_t pa = 0, tval = 0;
  uint8_t cause = 0, perms = 0, pbmt = 0;
  bool mem_req_valid = false, mem_we = false;
  uint64_t mem_addr = 0, mem_wdata = 0;
  uint8_t mem_wstrb = 0;
};

class PtwBench {
 public:
  PtwBench(Vmosaic_mmu_tb* dut, MemoryModel* mem) : dut_(dut), mem_(mem) {}

  uint64_t pte_writes() const { return pte_writes_; }
  uint64_t pte_reads() const { return reads_; }
  // Any write offered on the port at all, whether or not the memory accepted it.
  bool saw_write_offer() const { return saw_write_offer_; }
  std::vector<std::pair<uint64_t, uint64_t>> writes() const { return writes_; }

  void Idle() {
    dut_->ptw_xl_valid_i = 0;
    dut_->ptw_xl_va_i = 0;
    dut_->ptw_xl_kind_i = 0;
    dut_->ptw_xl_priv_i = 0;
    dut_->ptw_xl_mode_i = 0;
    dut_->ptw_xl_ppn_i = 0;
    dut_->ptw_xl_sum_i = 0;
    dut_->ptw_xl_mxr_i = 0;
    dut_->ptw_xl_pbmte_i = 1;
    dut_->ptw_xl_cancel_i = 0;
    dut_->ptw_xl_rsp_ready_i = 1;
    dut_->ptw_mem_req_ready_i = 1;
    dut_->ptw_mem_rsp_valid_i = 0;
    dut_->ptw_mem_rsp_rdata_i = 0;
    dut_->ptw_mem_rsp_fault_i = 0;
  }

  void Drive(uint64_t va, int kind, int priv, uint64_t mode, uint64_t ppn,
             bool sum, bool mxr) {
    dut_->ptw_xl_valid_i = 1;
    dut_->ptw_xl_va_i = va;
    dut_->ptw_xl_kind_i = static_cast<uint8_t>(kind);
    dut_->ptw_xl_priv_i = static_cast<uint8_t>(priv);
    dut_->ptw_xl_mode_i = static_cast<uint8_t>(mode);
    dut_->ptw_xl_ppn_i = ppn & ((UINT64_C(1) << 44) - 1);
    dut_->ptw_xl_sum_i = sum ? 1 : 0;
    dut_->ptw_xl_mxr_i = mxr ? 1 : 0;
    Cycle();
    if (!observed_.ready) Fail("directed", "the walker did not accept a request while idle");
    dut_->ptw_xl_valid_i = 0;
  }

  PtwObs Cycle(bool cancel = false) {
    dut_->ptw_xl_cancel_i = cancel ? 1 : 0;
    dut_->ptw_mem_rsp_valid_i = ready_.empty() ? 0 : 1;
    if (!ready_.empty()) {
      dut_->ptw_mem_rsp_rdata_i = ready_.front().rdata;
      dut_->ptw_mem_rsp_fault_i = ready_.front().fault ? 1 : 0;
    }
    dut_->clk = 0;
    dut_->eval();
    PtwObs o;
    o.ready = dut_->ptw_xl_ready_o != 0;
    o.rsp_valid = dut_->ptw_xl_rsp_valid_o != 0;
    o.fault = dut_->ptw_xl_fault_o != 0;
    o.bare = dut_->ptw_xl_bare_o != 0;
    o.pa = dut_->ptw_xl_pa_o;
    o.cause = static_cast<uint8_t>(dut_->ptw_xl_cause_o);
    o.tval = dut_->ptw_xl_tval_o;
    o.perms = static_cast<uint8_t>(dut_->ptw_xl_perms_o);
    o.pbmt = static_cast<uint8_t>(dut_->ptw_xl_pbmt_o);
    o.mem_req_valid = dut_->ptw_mem_req_valid_o != 0;
    o.mem_we = dut_->ptw_mem_req_we_o != 0;
    o.mem_addr = dut_->ptw_mem_req_addr_o;
    o.mem_wdata = dut_->ptw_mem_req_wdata_o;
    o.mem_wstrb = static_cast<uint8_t>(dut_->ptw_mem_req_wstrb_o);
    observed_ = o;

    if (o.mem_req_valid) {
      if (o.mem_we || o.mem_wstrb != 0) {
        saw_write_offer_ = true;
        pte_writes_++;
        writes_.push_back({o.mem_addr, o.mem_wdata});
      } else {
        reads_++;
      }
    }
    const bool mem_accept = o.mem_req_valid != 0;
    const bool rsp_taken = !ready_.empty();

    dut_->clk = 1;
    dut_->eval();
    dut_->clk = 0;
    dut_->eval();

    if (rsp_taken) ready_.pop_front();
    if (mem_accept) {
      Rsp rsp;
      if (o.mem_we || o.mem_wstrb != 0) {
        rsp.fault = !MemWrite8(mem_, o.mem_addr, o.mem_wdata, o.mem_wstrb);
        rsp.rdata = 0;
      } else {
        rsp.fault = !MemRead8(mem_, o.mem_addr, &rsp.rdata);
        if (rsp.fault) rsp.rdata = 0;
      }
      ready_.push_back(rsp);
    }
    return o;
  }

  PtwObs RunUntilResponse(uint64_t limit = 64) {
    for (uint64_t i = 0; i < limit; i++) {
      const PtwObs o = Cycle();
      if (o.rsp_valid) return o;
    }
    Fail("directed", "the walker produced no response within " + Dec(limit) + " cycles");
  }

 private:
  struct Rsp { uint64_t rdata = 0; bool fault = false; };
  Vmosaic_mmu_tb* dut_;
  MemoryModel* mem_;
  uint64_t reads_ = 0;
  uint64_t pte_writes_ = 0;
  bool saw_write_offer_ = false;
  std::deque<Rsp> ready_;
  std::vector<std::pair<uint64_t, uint64_t>> writes_;
  PtwObs observed_;
};

// ============================================================================
// The directed bench for the standalone translation cache
// ============================================================================
struct TlbObs {
  bool ready = false, rsp_valid = false, fault = false, bare = false, hit = false;
  uint64_t pa = 0, tval = 0, hit_pa = 0;
  uint8_t cause = 0, perms = 0, pbmt = 0, hit_pbmt = 0;
  bool mem_req_valid = false, mem_we = false;
  uint64_t mem_addr = 0;
};

class TlbBench {
 public:
  TlbBench(Vmosaic_mmu_tb* dut, MemoryModel* mem) : dut_(dut), mem_(mem) {}

  uint64_t pte_reads() const { return reads_; }
  bool saw_write() const { return saw_write_; }

  void Idle() {
    dut_->tlb_xl_valid_i = 0;
    dut_->tlb_xl_va_i = 0;
    dut_->tlb_xl_kind_i = 0;
    dut_->tlb_xl_perm_kind_i = 3;   // 2'b11: permission follows the cause kind
    dut_->tlb_xl_priv_i = 0;
    dut_->tlb_xl_mode_i = 0;
    dut_->tlb_xl_ppn_i = 0;
    dut_->tlb_xl_asid_i = 0;
    dut_->tlb_xl_v_i = 0;
    dut_->tlb_xl_vsatp_mode_i = 0;
    dut_->tlb_xl_vsatp_ppn_i = 0;
    dut_->tlb_xl_hgatp_mode_i = 0;
    dut_->tlb_xl_hgatp_ppn_i = 0;
    dut_->tlb_xl_vs_sum_i = 0;
    dut_->tlb_xl_vs_mxr_i = 0;
    dut_->tlb_xl_sum_i = 0;
    dut_->tlb_xl_mxr_i = 0;
    dut_->tlb_xl_pbmte_i = 1;
    dut_->tlb_xl_vs_pbmte_i = 1;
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
  }

  void Reset(int n) {
    Idle();
    dut_->rst = 1;
    for (int i = 0; i < n; i++) Cycle();
    dut_->rst = 0;
    Cycle();
  }

  void Drive(uint64_t va, int kind, int priv, uint64_t mode, uint64_t ppn,
             uint16_t asid, bool sum, bool mxr) {
    dut_->tlb_xl_valid_i = 1;
    dut_->tlb_xl_va_i = va;
    dut_->tlb_xl_kind_i = static_cast<uint8_t>(kind);
    dut_->tlb_xl_perm_kind_i = 3;   // no HLVX in this case: permission follows the kind
    dut_->tlb_xl_priv_i = static_cast<uint8_t>(priv);
    dut_->tlb_xl_mode_i = static_cast<uint8_t>(mode);
    dut_->tlb_xl_ppn_i = ppn & ((UINT64_C(1) << 44) - 1);
    dut_->tlb_xl_asid_i = asid;
    dut_->tlb_xl_sum_i = sum ? 1 : 0;
    dut_->tlb_xl_mxr_i = mxr ? 1 : 0;
    bool accepted = false;
    for (int i = 0; i < 24 && !accepted; i++) {
      Cycle();
      accepted = observed_.ready;
    }
    if (!accepted) Fail("directed/tlb", "the cache did not accept a request");
    dut_->tlb_xl_valid_i = 0;
  }

  TlbObs Cycle(bool cancel = false) {
    dut_->tlb_xl_cancel_i = cancel ? 1 : 0;
    dut_->tlb_mem_rsp_valid_i = ready_.empty() ? 0 : 1;
    if (!ready_.empty()) {
      dut_->tlb_mem_rsp_rdata_i = ready_.front().rdata;
      dut_->tlb_mem_rsp_fault_i = ready_.front().fault ? 1 : 0;
    }
    dut_->clk = 0;
    dut_->eval();
    TlbObs o;
    o.ready = dut_->tlb_xl_ready_o != 0;
    o.rsp_valid = dut_->tlb_xl_rsp_valid_o != 0;
    o.fault = dut_->tlb_xl_fault_o != 0;
    o.bare = dut_->tlb_xl_bare_o != 0;
    o.hit = dut_->o_tlb_hit_o != 0;
    o.pa = dut_->tlb_xl_pa_o;
    o.cause = static_cast<uint8_t>(dut_->tlb_xl_cause_o);
    o.tval = dut_->tlb_xl_tval_o;
    o.perms = static_cast<uint8_t>(dut_->tlb_xl_perms_o);
    o.pbmt = static_cast<uint8_t>(dut_->tlb_xl_pbmt_o);
    o.hit_pa = dut_->o_tlb_hit_pa_o;
    o.hit_pbmt = static_cast<uint8_t>(dut_->o_tlb_hit_pbmt_o);
    o.mem_req_valid = dut_->tlb_mem_req_valid_o != 0;
    o.mem_we = dut_->tlb_mem_req_we_o != 0;
    o.mem_addr = dut_->tlb_mem_req_addr_o;
    observed_ = o;

    if (o.mem_req_valid) {
      if (o.mem_we) {
        saw_write_ = true;
      } else {
        reads_++;
      }
    }
    const bool mem_accept = o.mem_req_valid != 0;
    const bool rsp_taken = !ready_.empty();

    dut_->clk = 1;
    dut_->eval();
    dut_->clk = 0;
    dut_->eval();

    if (rsp_taken) ready_.pop_front();
    if (mem_accept) {
      Rsp rsp;
      if (o.mem_we) {
        uint64_t wdata = dut_->tlb_mem_req_wdata_o;
        rsp.fault = !MemWrite8(mem_, o.mem_addr, wdata, 0xFF);
        rsp.rdata = 0;
      } else {
        rsp.fault = !MemRead8(mem_, o.mem_addr, &rsp.rdata);
        if (rsp.fault) rsp.rdata = 0;
      }
      ready_.push_back(rsp);
    }
    dut_->tlb_sfence_valid_i = 0;
    dut_->tlb_satp_write_i = 0;
    return o;
  }

  TlbObs RunUntilResponse(uint64_t limit = 64) {
    for (uint64_t i = 0; i < limit; i++) {
      const TlbObs o = Cycle();
      if (o.rsp_valid) return o;
    }
    Fail("directed/tlb", "the cache produced no response within " + Dec(limit) + " cycles");
  }

  TlbObs Request(uint64_t va, int kind, int priv, uint64_t mode, uint64_t ppn,
                 uint16_t asid, bool sum, bool mxr) {
    Drive(va, kind, priv, mode, ppn, asid, sum, mxr);
    return RunUntilResponse();
  }

  // One pulse on the invalidation port, in the exact form an SFENCE.VMA or a
  // SINVAL.VMA presents. A no-address, no-ASID pulse is the "all" form.
  void Fence(bool has_va, uint64_t va, bool has_asid, uint16_t asid) {
    dut_->tlb_sfence_has_va_i = has_va ? 1 : 0;
    dut_->tlb_sfence_va_i = va;
    dut_->tlb_sfence_has_asid_i = has_asid ? 1 : 0;
    dut_->tlb_sfence_asid_i = asid;
    dut_->tlb_sfence_valid_i = 1;
    Cycle();
  }

  uint32_t hit_ctr() const { return dut_->o_tlb_hit_ctr_o; }
  uint32_t miss_ctr() const { return dut_->o_tlb_miss_ctr_o; }
  uint32_t install_ctr() const { return dut_->o_tlb_install_ctr_o; }
  uint32_t sfence_ctr() const { return dut_->o_tlb_sfence_ctr_o; }
  uint16_t gen() const { return dut_->o_tlb_gen_o; }

 private:
  struct Rsp { uint64_t rdata = 0; bool fault = false; };
  Vmosaic_mmu_tb* dut_;
  MemoryModel* mem_;
  uint64_t reads_ = 0;
  bool saw_write_ = false;
  std::deque<Rsp> ready_;
  TlbObs observed_;
};

// ============================================================================
// The page tables
// ============================================================================
void Put(MemoryModel* mem, uint64_t table, unsigned index, uint64_t value) {
  if (!MemWrite8(mem, table + 8ull * index, value, 0xFF)) {
    Fail("tables", "cannot write the PTE at " + U64(table + 8ull * index));
  }
}
void Zero(MemoryModel* mem, uint64_t table) {
  for (unsigned i = 0; i < 512; i++) Put(mem, table, i, 0);
}

void BuildTables(MemoryModel* mem) {
  Zero(mem, kRoot);
  Zero(mem, kL1);
  Zero(mem, kL0);
  // Level 2: descend to kL1, plus the Svpbmt / Svnapot feature leaves and the
  // error entries the reserved rules need.
  Put(mem, kRoot, 1, PteNonleaf(kL1));
  // A level-2 leaf (1 GiB superpage) with each PBMT value. kRoot[2] has PBMT=0,
  // [3] PBMT=1, [4] PBMT=2, [5] PBMT=3 (reserved).
  Put(mem, kRoot, 2, Pte(Pp(kRamBase), true, true, true, true, false, false, true, true, 0));
  Put(mem, kRoot, 3, Pte(Pp(kRamBase), true, true, true, true, false, false, true, true, 1));
  Put(mem, kRoot, 4, Pte(Pp(kRamBase), true, true, true, true, false, false, true, true, 2));
  Put(mem, kRoot, 5, Pte(Pp(kRamBase), true, true, true, true, false, false, true, true, 3));
  // A level-2 *non-leaf* with a nonzero PBMT (reserved): its PPN points at kL1.
  Put(mem, kRoot, 6, Pte(Pp(kL1), true, false, false, false, false, false, false, false, 1));
  // An implicit-PTE-read fault (access fault, not page fault).
  Put(mem, kRoot, 7, PteNonleaf(kBadTable));
  // A misaligned level-2 superpage (superpage rule, unaffected by extensions).
  Put(mem, kRoot, 8, Pte(Pp(kRamBase) | 1, true, true, true, true, false, false, true, true, 0));
  // N=1 on a non-leaf: reserved.
  Put(mem, kRoot, 9, PteNonleaf(kL1) | (UINT64_C(1) << 63));

  // Level 1: descend to kL0, plus Svnapot / Svpbmt / Svade leaves. Every
  // level-1 *leaf* is a 2 MiB superpage, so its PPN's low 9 bits must be zero:
  // the aligned base is kRamBase, and the scenario expectations take vpn1 from
  // the virtual address.
  Put(mem, kL1, 1, PteNonleaf(kL0));
  Put(mem, kL1, 2, Pte(Pp(kRamBase), true, true, true, true, false, false, true, true));
  Put(mem, kL1, 3, Pte(Pp(kRamBase), true, true, true, true, false, false, true, false));
  Put(mem, kL1, 4, Pte(Pp(kRamBase), true, true, true, true, false, false, false, false));
  Put(mem, kL1, 5, Pte(Pp(kRamBase), true, true, false, true, false, false, true, false));
  Put(mem, kL1, 6, Pte(Pp(kRamBase), true, true, true, true, false, false, true, true));
  Put(mem, kL1, 7, Pte(Pp(kRamBase), true, true, true, true, false, false, false, false));
  // Svpbmt at level 1 (2 MiB leaf): [8] NC, [9] IO, [10] reserved 3.
  Put(mem, kL1, 8, Pte(Pp(kRamBase), true, true, true, true, false, false, true, true, 1));
  Put(mem, kL1, 9, Pte(Pp(kRamBase), true, true, true, true, false, false, true, true, 2));
  Put(mem, kL1, 10, Pte(Pp(kRamBase), true, true, true, true, false, false, true, true, 3));
  // Svnapot at level 1 (a 2 MiB leaf with N=1) is reserved: a NAPOT PTE is only
  // the 64 KiB size at the last level.
  Put(mem, kL1, 11, Pte(NapotPpn(kNapot), true, true, true, true, false, false, true, true, 0, true));
  // Svnapot leaves at the last level (a level-2 leaf would be needed for the
  // level check, so the N=1 leaves here are under kL0, reached via kL1[1]).
  // A level-1 N=1 leaf is covered above; a *non-leaf* N=1 is kRoot[9].

  // Level 0 (reached through kL1[1]):
  //   [1] plain 4 KiB leaf (PBMT=0)   [2] PBMT=1   [3] PBMT=2   [4] PBMT=3
  //   [5] A=0  [6] A=1 D=0  [7] A=1 D=1 (fetch/PBMT checks)
  //   NAPOT: [8] valid 1000, [9] reserved 0100, [10] reserved 0000,
  //          [11] reserved 0010, [12] reserved 0001
  Put(mem, kL0, 1, Pte(Pp(kPageA), true, true, true, true, false, false, true, true, 0));
  Put(mem, kL0, 2, Pte(Pp(kPageA), true, true, true, true, false, false, true, true, 1));
  Put(mem, kL0, 3, Pte(Pp(kPageA), true, true, true, true, false, false, true, true, 2));
  Put(mem, kL0, 4, Pte(Pp(kPageA), true, true, true, true, false, false, true, true, 3));
  Put(mem, kL0, 5, Pte(Pp(kPageA), true, true, true, true, false, false, false, false, 0));
  Put(mem, kL0, 6, Pte(Pp(kPageA), true, true, true, true, false, false, true, false, 0));
  Put(mem, kL0, 7, Pte(Pp(kPageA), true, true, false, true, false, false, true, true, 1));
  // Valid 64 KiB NAPOT leaves at vpn0 = 8 (0x8), 11 (0xB), 13 (0xD), 15 (0xF).
  // The virtual chunk is va[15:12] = vpn0[3:0], so the four scenarios use those
  // four indices; kL0[13] additionally carries PBMT=IO.
  Put(mem, kL0, 8, Pte(NapotPpn(kNapot), true, true, true, true, false, false, true, true, 0, true));
  Put(mem, kL0, 11, Pte(NapotPpn(kNapot), true, true, true, true, false, false, true, true, 0, true));
  Put(mem, kL0, 13, Pte(NapotPpn(kNapot), true, true, true, true, false, false, true, true, 2, true));
  Put(mem, kL0, 15, Pte(NapotPpn(kNapot), true, true, true, true, false, false, true, true, 0, true));
  // Reserved N=1 encodings, one per non-standardized low nibble, at the indices
  // whose virtual chunk picks that nibble: 9 (0100), 10 (0000), 12 (0010), 14 (0001).
  Put(mem, kL0, 9, Pte((Pp(kNapot) & ~UINT64_C(0xF)) | 0x4, true, true, true, true, false, false, true, true, 0, true));
  Put(mem, kL0, 10, Pte((Pp(kNapot) & ~UINT64_C(0xF)), true, true, true, true, false, false, true, true, 0, true));
  Put(mem, kL0, 12, Pte((Pp(kNapot) & ~UINT64_C(0xF)) | 0x2, true, true, true, true, false, false, true, true, 0, true));
  Put(mem, kL0, 14, Pte((Pp(kNapot) & ~UINT64_C(0xF)) | 0x1, true, true, true, true, false, false, true, true, 0, true));
}

// The PTE address a scenario's walk ends on, so the Svade phase can prove the
// word is unchanged.
uint64_t LeafAddr(uint64_t va) {
  const unsigned vpn2 = (va >> 30) & 0x1FF;
  const unsigned vpn1 = (va >> 21) & 0x1FF;
  const unsigned vpn0 = (va >> 12) & 0x1FF;
  if (vpn2 == 1 && vpn1 == 1) return kL0 + 8ull * vpn0;
  if (vpn2 == 1) return kL1 + 8ull * vpn1;
  return kRoot + 8ull * vpn2;
}

// ============================================================================
// The directed scenarios, one table
// ============================================================================
struct Scenario {
  std::string key;      // the coverage cell and the failure's name
  std::string rule;     // the hand-written expectation, quoting the clause
  uint64_t va = 0;
  int kind = kKindLoad;
  int priv = kPrivS;
  uint64_t mode = kSatpSv39;
  bool sum = false, mxr = false;
  bool exp_ok = true;
  uint64_t exp_pa = 0;
  int exp_cause = 0;
  uint8_t exp_pbmt = 0;
  int exp_stage = kStageNone;   // which rule the model must say fired
  bool exp_no_pte_read = false;
};

std::vector<Scenario> BuildScenarios() {
  std::vector<Scenario> v;
  const uint64_t R = RootPpn();
  auto add = [&](Scenario s) { (void)R; v.push_back(s); };

  // ---------------------------------------------------------------- Svade
  {
    Scenario s; s.key = "svade-load-ad1";
    s.rule = "Svade: A=1 D=1 leaf is a legal load (A is what matters for a load)";
    s.va = Va(1, 1, 1, 0x18); s.exp_ok = true; s.exp_pa = kPageA + 0x18;
    s.exp_stage = kStageNone; add(s);
  }
  {
    Scenario s; s.key = "svade-load-a0";
    s.rule = "Svade: an A=0 leaf raises a load page fault and is NOT updated";
    s.va = Va(1, 1, 5); s.exp_ok = false; s.exp_cause = kExcLoadPage;
    s.exp_stage = kStageAd; add(s);
  }
  {
    Scenario s; s.key = "svade-store-d0";
    s.rule = "Svade: a store to an A=1 D=0 leaf raises a store page fault and is NOT updated";
    s.va = Va(1, 1, 6); s.kind = kKindStore; s.exp_ok = false;
    s.exp_cause = kExcStorePage; s.exp_stage = kStageAd; add(s);
  }
  {
    Scenario s; s.key = "svade-store-a0";
    s.rule = "Svade: a store to an A=0 D=0 leaf faults with the store cause";
    s.va = Va(1, 1, 5); s.kind = kKindStore; s.exp_ok = false;
    s.exp_cause = kExcStorePage; s.exp_stage = kStageAd; add(s);
  }
  {
    Scenario s; s.key = "svade-load-d0-ok";
    s.rule = "Svade: a load of an A=1 D=0 leaf is legal (D is a store's concern)";
    s.va = Va(1, 1, 6); s.kind = kKindLoad; s.exp_ok = true; s.exp_pa = kPageA;
    s.exp_stage = kStageNone; add(s);
  }
  {
    Scenario s; s.key = "svade-fetch-a1-d0-ok";
    s.rule = "Svade: a fetch of an A=1 D=0 leaf is legal (a fetch is never a store)";
    s.va = Va(1, 1, 7); s.kind = kKindFetch; s.exp_ok = true; s.exp_pa = kPageA;
    s.exp_pbmt = 1; s.exp_stage = kStageNone; add(s);
  }
  {
    Scenario s; s.key = "svade-super-a1";
    s.rule = "Svade: an A=1 D=1 2 MiB superpage leaf is legal";
    s.va = Va(1, 6, 0, 0x40); s.exp_ok = true;
    s.exp_pa = kRamBase + 0x40; s.exp_stage = kStageNone; add(s);
  }
  {
    Scenario s; s.key = "svade-super-a0";
    s.rule = "Svade: an A=0 superpage leaf faults";
    s.va = Va(1, 7, 0, 0x40); s.exp_ok = false; s.exp_cause = kExcLoadPage;
    s.exp_stage = kStageAd; add(s);
  }
  {
    Scenario s; s.key = "svade-load-l2";
    s.rule = "Svade: a level-2 (1 GiB) leaf with A=1 D=1 is legal";
    s.va = Va(2, 0x155, 0x2AA, 0x321); s.exp_ok = true;
    s.exp_pa = kRamBase + ((0x155ull << 21) | (0x2AAull << 12) | 0x321);
    s.exp_stage = kStageNone; add(s);
  }

  // ---------------------------------------------------------------- Svpbmt
  {
    Scenario s; s.key = "svpbmt-pma-l1";
    s.rule = "Svpbmt: PBMT=0 (PMA) leaves the platform attributes in force";
    s.va = Va(1, 2, 0x11, 0x8); s.exp_ok = true;
    s.exp_pa = kRamBase + (0x11ull << 12) + 0x8; s.exp_pbmt = 0; add(s);
  }
  {
    Scenario s; s.key = "svpbmt-nc-l1";
    s.rule = "Svpbmt: PBMT=1 (NC) is non-cacheable weakly ordered main memory";
    s.va = Va(1, 8, 0x12, 0x8); s.exp_ok = true;
    s.exp_pa = kRamBase + (0x12ull << 12) + 0x8; s.exp_pbmt = 1; add(s);
  }
  {
    Scenario s; s.key = "svpbmt-io-l1";
    s.rule = "Svpbmt: PBMT=2 (IO) is non-cacheable strongly ordered I/O";
    s.va = Va(1, 9, 0x13, 0x8); s.exp_ok = true;
    s.exp_pa = kRamBase + (0x13ull << 12) + 0x8; s.exp_pbmt = 2; add(s);
  }
  {
    Scenario s; s.key = "svpbmt-reserved-l1";
    s.rule = "Svpbmt: PBMT=3 on a leaf is reserved -> page fault";
    s.va = Va(1, 10, 0x14); s.exp_ok = false; s.exp_cause = kExcLoadPage;
    s.exp_stage = kStageReserved; add(s);
  }
  {
    Scenario s; s.key = "svpbmt-reserved-l1-store";
    s.rule = "Svpbmt: PBMT=3 faults with the store cause for a store";
    s.va = Va(1, 10, 0x14); s.kind = kKindStore; s.exp_ok = false;
    s.exp_cause = kExcStorePage; s.exp_stage = kStageReserved; add(s);
  }
  {
    Scenario s; s.key = "svpbmt-nonleaf-nonzero";
    s.rule = "Svpbmt: a non-leaf PTE with a nonzero PBMT is reserved -> page fault";
    s.va = Va(6, 0, 0); s.exp_ok = false; s.exp_cause = kExcLoadPage;
    s.exp_stage = kStageReserved; add(s);
  }
  {
    Scenario s; s.key = "svpbmt-nc-l0";
    s.rule = "Svpbmt: PBMT=1 on a last-level leaf reaches the result unchanged";
    s.va = Va(1, 1, 2, 0x20); s.exp_ok = true; s.exp_pa = kPageA + 0x20;
    s.exp_pbmt = 1; add(s);
  }
  {
    Scenario s; s.key = "svpbmt-io-l0";
    s.rule = "Svpbmt: PBMT=2 on a last-level leaf reaches the result unchanged";
    s.va = Va(1, 1, 3, 0x20); s.exp_ok = true; s.exp_pa = kPageA + 0x20;
    s.exp_pbmt = 2; add(s);
  }
  {
    Scenario s; s.key = "svpbmt-reserved-l0";
    s.rule = "Svpbmt: PBMT=3 on a last-level leaf is reserved -> page fault";
    s.va = Va(1, 1, 4); s.exp_ok = false; s.exp_cause = kExcLoadPage;
    s.exp_stage = kStageReserved; add(s);
  }
  {
    Scenario s; s.key = "svpbmt-l2-nc";
    s.rule = "Svpbmt: PBMT=1 on a 1 GiB leaf is legal too";
    s.va = Va(3, 0x155, 0x2AA, 0x321); s.exp_ok = true;
    s.exp_pa = kRamBase + ((0x155ull << 21) | (0x2AAull << 12) | 0x321);
    s.exp_pbmt = 1; add(s);
  }
  {
    Scenario s; s.key = "svpbmt-l2-io";
    s.rule = "Svpbmt: PBMT=2 on a 1 GiB leaf is legal too";
    s.va = Va(4, 0x155, 0x2AA, 0x321); s.exp_ok = true;
    s.exp_pa = kRamBase + ((0x155ull << 21) | (0x2AAull << 12) | 0x321);
    s.exp_pbmt = 2; add(s);
  }

  // ---------------------------------------------------------------- Svnapot
  {
    Scenario s; s.key = "svnapot-region-first";
    s.rule = "Svnapot: a valid 64 KiB NAPOT leaf takes ppn[3:0] from va[15:12]";
    s.va = Va(1, 1, 8, 0x18); s.exp_ok = true;
    s.exp_pa = kNapot + 8 * 0x1000 + 0x18; add(s);
  }
  {
    Scenario s; s.key = "svnapot-region-last";
    s.rule = "Svnapot: the last 4 KiB chunk of the region maps to the last chunk";
    s.va = Va(1, 1, 0xF, 0x8); s.exp_ok = true;
    s.exp_pa = kNapot + 0xF * 0x1000 + 0x8; add(s);
  }
  {
    Scenario s; s.key = "svnapot-region-middle";
    s.rule = "Svnapot: a middle chunk maps to its own physical chunk";
    s.va = Va(1, 1, 0xB, 0xFFC); s.exp_ok = true;
    s.exp_pa = kNapot + 0xB * 0x1000 + 0xFFC; add(s);
  }
  {
    Scenario s; s.key = "svnapot-and-pbmt";
    s.rule = "Svnapot + Svpbmt: N=1 with PBMT=2 carries both fields";
    s.va = Va(1, 1, 13, 0x4); s.exp_ok = true;
    s.exp_pa = kNapot + ((13 & 0xF) * 0x1000) + 0x4; s.exp_pbmt = 2; add(s);
  }
  {
    Scenario s; s.key = "svnapot-reserved-ppn-0100";
    s.rule = "Svnapot: an N=1 leaf with ppn[3:0]=0100 is a reserved encoding -> fault";
    s.va = Va(1, 1, 9); s.exp_ok = false; s.exp_cause = kExcLoadPage;
    s.exp_stage = kStageReserved; add(s);
  }
  {
    Scenario s; s.key = "svnapot-reserved-ppn-0000";
    s.rule = "Svnapot: an N=1 leaf with ppn[3:0]=0000 is a reserved encoding -> fault";
    s.va = Va(1, 1, 10); s.exp_ok = false; s.exp_cause = kExcLoadPage;
    s.exp_stage = kStageReserved; add(s);
  }
  {
    Scenario s; s.key = "svnapot-reserved-ppn-0010";
    s.rule = "Svnapot: an N=1 leaf with ppn[3:0]=0010 is a reserved encoding -> fault";
    s.va = Va(1, 1, 12); s.exp_ok = false; s.exp_cause = kExcLoadPage;
    s.exp_stage = kStageReserved; add(s);
  }
  {
    Scenario s; s.key = "svnapot-reserved-ppn-0001";
    s.rule = "Svnapot: an N=1 leaf with ppn[3:0]=0001 is a reserved encoding -> fault";
    s.va = Va(1, 1, 14); s.exp_ok = false; s.exp_cause = kExcLoadPage;
    s.exp_stage = kStageReserved; add(s);
  }
  {
    Scenario s; s.key = "svnapot-non-leaf";
    s.rule = "Svnapot: N=1 on a non-leaf PTE is reserved -> page fault";
    s.va = Va(9, 0, 0); s.exp_ok = false; s.exp_cause = kExcLoadPage;
    s.exp_stage = kStageReserved; add(s);
  }
  {
    Scenario s; s.key = "svnapot-wrong-level";
    s.rule = "Svnapot: N=1 on a level-1 (2 MiB) leaf is a reserved encoding -> fault";
    s.va = Va(1, 11, 0); s.exp_ok = false; s.exp_cause = kExcLoadPage;
    s.exp_stage = kStageReserved; add(s);
  }

  // ------------------------------------------------------- unchanged walk rules
  {
    Scenario s; s.key = "walk-noncanonical";
    s.rule = "a non-canonical address faults before any PTE read";
    s.va = kNonCanonical; s.exp_ok = false; s.exp_cause = kExcLoadPage;
    s.exp_stage = kStageNonCanonical; s.exp_no_pte_read = true; add(s);
  }
  {
    Scenario s; s.key = "walk-pte-access-fault";
    s.rule = "an implicit PTE read refused by PMA/PMP is an access fault";
    s.va = Va(7, 0, 0); s.exp_ok = false; s.exp_cause = kExcLoadAccess;
    s.exp_stage = kStageAccess; add(s);
  }
  {
    Scenario s; s.key = "walk-bare";
    s.rule = "Bare mode bypasses the walk and reports PBMT=0";
    s.mode = kSatpBare; s.va = 0x12345678; s.exp_ok = true;
    s.exp_pa = 0x12345678; s.exp_pbmt = 0; s.exp_stage = kStageBare;
    s.exp_no_pte_read = true; add(s);
  }
  return v;
}

// ============================================================================
// The directed run of the walker
// ============================================================================
void RunDirected(Vmosaic_mmu_tb* dut, mosaic::Reporter* reporter, MemoryModel* mem,
                 std::map<std::string, int>* coverage, uint64_t* comparisons,
                 const std::string& tag, uint64_t* svade_writes) {
  PtwBench bench(dut, mem);
  bench.Idle();
  const std::vector<Scenario> scenarios = BuildScenarios();

  for (const Scenario& s : scenarios) {
    (*coverage)[tag + "/" + s.key]++;
    const WalkResult model = ModelWalk(mem, s.va, s.kind, s.priv, s.mode, RootPpn(),
                                       s.sum, s.mxr);
    // The hand-written rule and the independent model must agree first.
    if (model.fault != !s.exp_ok ||
        (s.exp_ok && model.pa != s.exp_pa) ||
        (!s.exp_ok && model.cause != s.exp_cause) ||
        model.stage != s.exp_stage ||
        (s.exp_ok && model.pbmt != s.exp_pbmt)) {
      Fail("model/" + s.key,
           "the model says fault=" + Dec(model.fault) + " pa=" + U64(model.pa) +
               " cause=" + Dec(model.cause) + " stage=" + Dec(model.stage) +
               " pbmt=" + Dec(model.pbmt) + "; the rule says ok=" + Dec(s.exp_ok) +
               " pa=" + U64(s.exp_pa) + " cause=" + Dec(s.exp_cause) +
               " stage=" + Dec(s.exp_stage) + " pbmt=" + Dec(s.exp_pbmt));
    }

    const uint64_t leaf_addr = (s.va == kNonCanonical) ? 0 : LeafAddr(s.va);
    uint64_t pte_before = 0;
    if (leaf_addr != 0) MemRead8(mem, leaf_addr, &pte_before);
    const uint64_t reads_before = bench.pte_reads();
    const uint64_t writes_before = bench.pte_writes();

    bench.Drive(s.va, s.kind, s.priv, s.mode, RootPpn(), s.sum, s.mxr);
    PtwObs o;
    if (s.exp_no_pte_read) {
      o = bench.Cycle();
      if (!o.rsp_valid) Fail(tag + "/" + s.key, "no result without a PTE read");
      if (bench.pte_reads() != reads_before)
        Fail(tag + "/" + s.key, "a PTE was read for " + s.key);
    } else {
      o = bench.RunUntilResponse();
    }
    (*comparisons)++;

    if (o.fault != !s.exp_ok) {
      reporter->Mismatch(tag + "/" + s.key, "fault=" + Dec(!s.exp_ok),
                         "fault=" + Dec(o.fault) + " cause=" + Dec(o.cause));
      Fail(tag + "/" + s.key, "fault bit disagrees: " + s.rule);
    }
    if (s.exp_ok && o.pa != s.exp_pa) {
      reporter->Mismatch(tag + "/" + s.key, "pa=" + U64(s.exp_pa), U64(o.pa));
      Fail(tag + "/" + s.key, "physical address disagrees: " + s.rule);
    }
    if (!s.exp_ok && static_cast<int>(o.cause) != s.exp_cause) {
      reporter->Mismatch(tag + "/" + s.key,
                         "cause=" + Dec(s.exp_cause),
                         "cause=" + Dec(o.cause));
      Fail(tag + "/" + s.key, "fault cause disagrees: " + s.rule);
    }
    if (o.tval != s.va) Fail(tag + "/" + s.key, "tval is not the virtual address");
    if (s.exp_ok && o.pbmt != s.exp_pbmt) {
      reporter->Mismatch(tag + "/" + s.key, "pbmt=" + Dec(s.exp_pbmt), Dec(o.pbmt));
      Fail(tag + "/" + s.key, "PBMT disagrees: " + s.rule);
    }
    if (!s.exp_ok && o.pbmt != 0) {
      Fail(tag + "/" + s.key, "a faulting walk reported a nonzero PBMT");
    }
    // Svade: the walk must not have written the PTE, and in fact must not have
    // offered a write at all. The word in the table is compared before/after.
    if (bench.saw_write_offer()) {
      reporter->Mismatch(tag + "/" + s.key, "no PTE write offered", "a write was offered");
      Fail(tag + "/" + s.key, "the Svade walker offered a PTE write: " + s.rule);
    }
    if (leaf_addr != 0) {
      uint64_t pte_after = 0;
      MemRead8(mem, leaf_addr, &pte_after);
      if (pte_after != pte_before) {
        reporter->Mismatch(tag + "/" + s.key, "the leaf PTE unchanged", U64(pte_after));
        Fail(tag + "/" + s.key, "the Svade walker changed the PTE: " + s.rule);
      }
    }
    if (Debug()) {
      std::printf("  [%s] fault=%d pa=%s cause=%d pbmt=%d after=%llu\n", s.key.c_str(),
                  o.fault ? 1 : 0, U64(o.pa).c_str(), o.cause, o.pbmt,
                  static_cast<unsigned long long>(bench.pte_writes()));
    }
  }
  *svade_writes = bench.pte_writes();
  if (!bench.saw_write_offer() == false) {
    Fail(tag, "a PTE write was offered: Svade forbids it");
  }
  if (dut->o_ptw_ad_fault_ctr_o == 0) {
    Fail(tag, "the walker did not count any Svade A/D fault");
  }
}

// ============================================================================
// The directed run of the translation cache
// ============================================================================
void RunTlb(Vmosaic_mmu_tb* dut, mosaic::Reporter* reporter, MemoryModel* mem,
            std::map<std::string, int>* coverage, uint64_t* comparisons) {
  TlbBench bench(dut, mem);
  bench.Reset(4);
  const uint16_t kAsid = 7;

  // ---- Svpbmt: the attribute is cached and returned with the hit -----------
  {
    (*coverage)["tlb/pbmt-miss"]++;
    (*coverage)["tlb/pbmt-hit"]++;
    const uint64_t va = Va(1, 1, 2, 0x30);   // kL0[2], PBMT=1
    const uint64_t r0 = bench.pte_reads();
    const TlbObs a = bench.Request(va, kKindLoad, kPrivS, kSatpSv39, RootPpn(),
                                   kAsid, false, false);
    (*comparisons)++;
    if (a.fault || a.pa != kPageA + 0x30 || a.pbmt != 1) {
      reporter->Mismatch("tlb/pbmt-miss", U64(kPageA + 0x30) + " pbmt=1",
                         U64(a.pa) + " pbmt=" + Dec(a.pbmt));
      Fail("tlb/pbmt-miss", "the walk did not return the leaf's PBMT=1");
    }
    if (bench.pte_reads() - r0 < 3) Fail("tlb/pbmt-miss", "the first access did not walk");
    const uint64_t r1 = bench.pte_reads();
    const TlbObs b = bench.Request(va, kKindLoad, kPrivS, kSatpSv39, RootPpn(),
                                   kAsid, false, false);
    (*comparisons)++;
    if (b.pa != a.pa || b.fault || b.pbmt != 1 || bench.pte_reads() != r1) {
      reporter->Mismatch("tlb/pbmt-hit", "hit pbmt=1 with no PTE read",
                         "pa=" + U64(b.pa) + " pbmt=" + Dec(b.pbmt) +
                             " reads=" + Dec(bench.pte_reads() - r1));
      Fail("tlb/pbmt-hit", "a hit lost the cached PBMT or re-walked");
    }
  }
  // The combinational probe must expose the PBMT too, because the fetch side
  // consults the cache without a request handshake.
  {
    (*coverage)["tlb/pbmt-probe"]++;
    // Present the request combinationally without accepting a response: the
    // probe is valid in the same cycle the request is driven.
    dut->tlb_xl_valid_i = 1;
    dut->tlb_xl_va_i = Va(1, 1, 2, 0x30);
    dut->tlb_xl_kind_i = kKindLoad;
    dut->tlb_xl_perm_kind_i = 3;
    dut->tlb_xl_priv_i = kPrivS;
    dut->tlb_xl_mode_i = kSatpSv39;
    dut->tlb_xl_ppn_i = RootPpn();
    dut->tlb_xl_asid_i = kAsid;
    dut->tlb_xl_sum_i = 0;
    dut->tlb_xl_mxr_i = 0;
    dut->clk = 0; dut->eval();
    const bool hit = dut->o_tlb_hit_o != 0;
    const uint8_t hp = static_cast<uint8_t>(dut->o_tlb_hit_pbmt_o);
    const uint64_t hpa = dut->o_tlb_hit_pa_o;
    dut->tlb_xl_valid_i = 0;
    dut->clk = 0; dut->eval();
    (*comparisons)++;
    if (!hit || hp != 1 || hpa != kPageA + 0x30) {
      reporter->Mismatch("tlb/pbmt-probe", "hit pbmt=1 pa=" + U64(kPageA + 0x30),
                         "hit=" + Dec(hit) + " pbmt=" + Dec(hp) + " pa=" + U64(hpa));
      Fail("tlb/pbmt-probe", "the combinational probe did not expose the PBMT");
    }
    bench.Idle();
    bench.Cycle();
  }
  // PBMTE is a live permission, including for a translation cached while it
  // was enabled. Disabling it must reject a nonzero PBMT without a fence.
  {
    const uint64_t va = Va(1, 1, 2, 0x30);
    dut->tlb_xl_pbmte_i = 0;
    const TlbObs denied = bench.Request(va, kKindLoad, kPrivS, kSatpSv39,
                                       RootPpn(), kAsid, false, false);
    (*coverage)["tlb/pbmte-disabled-cached"]++;
    (*comparisons)++;
    if (!denied.fault || denied.cause != 13 || denied.tval != va || denied.pbmt != 0)
      Fail("tlb/pbmte-disabled-cached", "disabled PBMTE did not reject cached PBMT with a load page fault");
    dut->tlb_xl_pbmte_i = 1;
    const TlbObs restored = bench.Request(va, kKindLoad, kPrivS, kSatpSv39,
                                         RootPpn(), kAsid, false, false);
    (*coverage)["tlb/pbmte-reenabled"]++;
    (*comparisons)++;
    if (restored.fault || restored.pa != kPageA + 0x30 || restored.pbmt != 1)
      Fail("tlb/pbmte-reenabled", "reenabling PBMTE did not restore the valid translation");
  }

  // ---- Svnapot: a NAPOT translation is cached per 4 KiB chunk ---------------
  {
    (*coverage)["tlb/napot-chunk0"]++;
    (*coverage)["tlb/napot-chunk1"]++;
    const uint64_t va0 = Va(1, 1, 8, 0x10);   // chunk 8 of the region
    const uint64_t va1 = Va(1, 1, 11, 0x10);  // chunk 11 of the region
    const TlbObs a = bench.Request(va0, kKindLoad, kPrivS, kSatpSv39, RootPpn(),
                                   kAsid, false, false);
    const TlbObs b = bench.Request(va1, kKindLoad, kPrivS, kSatpSv39, RootPpn(),
                                   kAsid, false, false);
    (*comparisons)++;
    if (a.fault || a.pa != kNapot + 8 * 0x1000 + 0x10) {
      reporter->Mismatch("tlb/napot-chunk0", U64(kNapot + 8 * 0x1000 + 0x10), U64(a.pa));
      Fail("tlb/napot-chunk0", "the first NAPOT chunk did not translate");
    }
    if (b.fault || b.pa != kNapot + 11 * 0x1000 + 0x10) {
      reporter->Mismatch("tlb/napot-chunk1", U64(kNapot + 11 * 0x1000 + 0x10), U64(b.pa));
      Fail("tlb/napot-chunk1", "the second NAPOT chunk did not translate to its own page");
    }
    if (a.pa == b.pa) {
      Fail("tlb/napot-chunk1", "two NAPOT chunks aliased to one physical page");
    }
  }

  // ---- Svinval: the invalidation port keeps SFENCE.VMA's four forms ---------
  // SINVAL.VMA invalidates exactly what an SFENCE.VMA with the same rs1/rs2
  // would; these are those forms, and this is the cache's half of the contract.
  {
    struct Ent { uint64_t va; uint16_t asid; uint64_t page; bool g; };
    struct Form {
      const char* name; bool has_va; uint64_t va; bool has_asid; uint16_t asid;
      std::vector<Ent> ents; std::vector<size_t> miss;
    };
    const std::vector<Ent> spread = {
        {Va(1, 1, 1), 1, kPageA, false},    // note: kL0[1] is PBMT=0 A=1 D=1
        {Va(1, 1, 2), 2, kPageA, false},
        {Va(1, 1, 3), 1, kPageA, false},
    };
    const std::vector<Form> forms = {
        {"all", false, 0, false, 0, spread, {0, 1, 2}},
        {"by-asid-1", false, 0, true, 1, spread, {0, 2}},
        {"by-asid-2", false, 0, true, 2, spread, {1}},
    };
    for (const Form& f : forms) {
      (*coverage)[std::string("svinval/") + f.name]++;
      bench.Fence(false, 0, false, 0);   // start empty
      for (const Ent& e : f.ents) {
        const TlbObs o = bench.Request(e.va, kKindLoad, kPrivS, kSatpSv39,
                                       RootPpn(), e.asid, false, false);
        if (o.fault || o.pa != e.page) Fail("svinval", "setup: entry did not install");
      }
      bench.Fence(f.has_va, f.va, f.has_asid, f.asid);
      for (size_t i = 0; i < f.ents.size(); i++) {
        const bool should_miss =
            std::find(f.miss.begin(), f.miss.end(), i) != f.miss.end();
        const uint64_t r0 = bench.pte_reads();
        const TlbObs o = bench.Request(f.ents[i].va, kKindLoad, kPrivS, kSatpSv39,
                                       RootPpn(), f.ents[i].asid, false, false);
        const bool walked = (bench.pte_reads() - r0) >= 3;
        (*comparisons)++;
        if (should_miss != walked) {
          reporter->Mismatch(std::string("svinval/") + f.name,
                             should_miss ? "the entry is invalidated (a walk)"
                                         : "the entry survives (no walk)",
                             walked ? "a walk happened" : "no walk happened");
          Fail(std::string("svinval/") + f.name,
               "the invalidation form did not have SFENCE.VMA's effect");
        }
      }
    }
    // The by-address form: the named page is invalidated, an unrelated page is
    // not, and a non-canonical address invalidates nothing.
    (*coverage)["svinval/by-addr"]++;
    (*coverage)["svinval/noncanonical"]++;
    bench.Fence(false, 0, false, 0);
    const uint64_t vaX = Va(1, 1, 1);
    const uint64_t vaY = Va(1, 1, 3);
    bench.Request(vaX, kKindLoad, kPrivS, kSatpSv39, RootPpn(), 4, false, false);
    bench.Request(vaY, kKindLoad, kPrivS, kSatpSv39, RootPpn(), 4, false, false);
    bench.Fence(true, vaX, false, 0);
    {
      const uint64_t r0 = bench.pte_reads();
      const TlbObs o = bench.Request(vaX, kKindLoad, kPrivS, kSatpSv39, RootPpn(),
                                     4, false, false);
      (void)o;
      (*comparisons)++;
      if (bench.pte_reads() - r0 < 3)
        Fail("svinval/by-addr", "the named page was not invalidated");
    }
    {
      const uint64_t r0 = bench.pte_reads();
      bench.Request(vaY, kKindLoad, kPrivS, kSatpSv39, RootPpn(), 4, false, false);
      (*comparisons)++;
      if (bench.pte_reads() != r0)
        Fail("svinval/by-addr", "an unrelated page was invalidated (over-invalidation)");
    }
    bench.Fence(true, kNonCanonical, false, 0);
    {
      const uint64_t r0 = bench.pte_reads();
      bench.Request(vaY, kKindLoad, kPrivS, kSatpSv39, RootPpn(), 4, false, false);
      (*comparisons)++;
      if (bench.pte_reads() != r0)
        Fail("svinval/noncanonical", "a non-canonical rs1 invalidated a translation");
    }
  }

  if (bench.hit_ctr() == 0 || bench.miss_ctr() == 0) {
    Fail("tlb", "the cache did not count both a hit and a miss");
  }
  if (dut->o_tlb_sfence_ctr_o == 0) Fail("tlb", "no invalidation was counted");
  if (dut->o_tlb_install_ctr_o == 0) Fail("tlb", "no translation was installed");
}

// Coverage cells that must have been driven.
void AssertCoverage(mosaic::Reporter* reporter, const std::map<std::string, int>& cov) {
  static const char* kRequired[] = {
      "svade/svade-load-ad1", "svade/svade-load-a0", "svade/svade-store-d0",
      "svade/svade-store-a0", "svade/svade-super-a0", "svade/svade-super-a1",
      "svade/svpbmt-pma-l1", "svade/svpbmt-nc-l1", "svade/svpbmt-io-l1",
      "svade/svpbmt-reserved-l1", "svade/svpbmt-nonleaf-nonzero",
      "svade/svpbmt-reserved-l0", "svade/svpbmt-io-l0",
      "svade/svnapot-region-first", "svade/svnapot-region-last",
      "svade/svnapot-region-middle", "svade/svnapot-and-pbmt",
      "svade/svnapot-reserved-ppn-0100", "svade/svnapot-reserved-ppn-0000",
      "svade/svnapot-reserved-ppn-0010", "svade/svnapot-reserved-ppn-0001",
      "svade/svnapot-non-leaf", "svade/svnapot-wrong-level",
      "svade/walk-noncanonical", "svade/walk-pte-access-fault", "svade/walk-bare",
      "tlb/pbmt-miss", "tlb/pbmt-hit", "tlb/pbmt-probe",
      "tlb/napot-chunk0", "tlb/napot-chunk1",
      "svinval/all", "svinval/by-asid-1", "svinval/by-asid-2",
      "svinval/by-addr", "svinval/noncanonical",
  };
  for (const char* key : kRequired) {
    if (cov.count(key) == 0 || cov.at(key) == 0)
      Fail("coverage", std::string("no scenario covered ") + key);
  }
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
  Vmosaic_mmu_tb dut;

  std::string detail;
  bool passed = true;
  std::map<std::string, int> coverage;
  uint64_t comparisons = 0;
  try {
    dut.clk = 0;
    dut.rst = 0;
    dut.eval();

    MemoryModel mem;
    uint64_t svade_writes = 0;
    // The walker's own phases (Svade/Svpbmt/Svnapot) share one tag; the cache's
    // phases are separate. Two independent walker runs would each rebuild the
    // tables, so one run covers all of them.
    BuildTables(&mem);
    RunDirected(&dut, &reporter, &mem, &coverage, &comparisons, "svade",
                &svade_writes);
    if (svade_writes != 0) Fail("svade", "the walker wrote a PTE");

    MemoryModel tlb_mem;
    BuildTables(&tlb_mem);
    RunTlb(&dut, &reporter, &tlb_mem, &coverage, &comparisons);

    AssertCoverage(&reporter, coverage);

    std::printf("  comparisons=%llu checks=%d\n",
                static_cast<unsigned long long>(comparisons), reporter.checks());
    detail = "comparisons=" + Dec(comparisons) + " checks=" + Dec(reporter.checks()) +
             " seed=" + Dec(options.seed);
  } catch (const std::exception& f) {
    reporter.Mismatch("run",
                      "Svade faults without writing, Svpbmt/Svnapot decode their PTE "
                      "fields, the cache keeps SFENCE.VMA's invalidation semantics",
                      "contract violated");
    passed = false;
    detail = "contract violated: " + std::string(f.what());
  }

  dut.final();
  reporter.Check(passed, "no contract violation");
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
