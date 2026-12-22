// ============================================================================
// tb_two_stage.cpp -- CASE=hypervisor.two_stage.
//
// The hypervisor extension's two-stage address translation, driven against the
// shipped translation cache and the two-stage walker it now wraps
// (`sim/tb/unit_sv/mosaic_mmu_tb.sv`, which instantiates `mosaic_tlb` -> `mosaic_ptw2`
// -> `mosaic_ptw` twice). The driver owns the physical PTE port.
//
// Source (RISC-V Privileged Spec v1.12, tag Priv-v1.12, commit
// 98964261c931d51884f733664b22efe43de93033):
//
//   * sec:two-stage-translation (src/hypervisor.tex L2457-L2482): "Whenever the
//     current virtualization mode V is 1, two-stage address translation and
//     protection is in effect. For any virtual memory access, the original
//     virtual address is converted in the first stage by VS-level address
//     translation, as controlled by the vsatp register, into a guest physical
//     address. The guest physical address is then converted in the second stage
//     ... as controlled by the hgatp register, into a supervisor physical
//     address."; "either stage of translation can be effectively disabled by
//     zeroing the corresponding vsatp or hgatp register"; "When V=1, memory
//     accesses that would normally bypass address translation are subject to
//     G-stage address translation alone. This includes memory accesses made in
//     support of VS-stage address translation, such as reads and writes of
//     VS-level page tables."
//
//   * sec:guest-addr-translation (L2496-L2553): for Sv39x4 "an incoming guest
//     physical address is partitioned ... with 2 more bits at the high end in
//     VPN[2]. Address bits 63:41 must all be zeros, or else a guest-page-fault
//     exception occurs."; the root page table "is expanded by a factor of four
//     to be 16 KiB ... and must be aligned to a 16-KiB boundary". The walk is
//     "the same algorithm used for Sv32, Sv39, Sv48, or Sv57 ... except that
//     hgatp substitutes for the usual satp; for the translation to begin, the
//     effective privilege mode must be VS-mode or VU-mode; when checking the U
//     bit, the current privilege mode is always taken to be U-mode; and
//     guest-page-fault exceptions are raised instead of regular page-fault
//     exceptions." (L2676-L2687); "For a memory access made to support VS-stage
//     address translation ... permissions are checked as though for a load or
//     store, not for the original access type. However, any exception is always
//     reported for the original access type." (L2688-L2696)
//
//   * sec:tinst-vals / htval (L1032-L1057): on a guest-page fault htval is
//     "written with either zero or the guest physical address that faulted,
//     shifted right by 2 bits"; for an implicit VS-stage access it is "the
//     address of a VS-level page table entry that could not be read"; the GPA
//     "corresponding to the original virtual address is unknown when VS-stage
//     translation fails to complete", so zero is permitted there.
//
// Each scenario has two independent statements -- a hand expectation written
// from those clauses, and an independent model of the walk (`Model`) written
// from the same step list -- and the driver requires them to agree before it
// compares the DUT to either. The observed PTE-read address trace is a third,
// structural statement: it shows whether the VS-level page-table reads were
// themselves G-stage translated, which is the one thing a final-address check
// cannot distinguish from an identity mapping.
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <functional>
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

constexpr int kExcInsnAccess  = 1;
constexpr int kExcLoadAccess  = 5;
constexpr int kExcStoreAccess = 7;
constexpr int kExcInsnPage    = 12;
constexpr int kExcLoadPage    = 13;
constexpr int kExcStorePage   = 15;

constexpr int kKindLoad = 0, kKindStore = 1, kKindFetch = 2;
constexpr int kPrivU = 0, kPrivS = 1, kPrivM = 3;

constexpr uint64_t kBare   = 0;
constexpr uint64_t kSv39   = 8;   // satp.MODE=8 / vsatp.MODE=8 / hgatp.MODE=8 (Sv39x4)

// ------------------------------------------------------------- physical layout
constexpr uint64_t kRamBase = MOSAIC_RAM_BASE;          // 0x8000_0000
// G-stage tables, host physical.
constexpr uint64_t kGRoot   = kRamBase + 0x00080000;    // 16 KiB aligned
constexpr uint64_t kGL1     = kRamBase + 0x00084000;
constexpr uint64_t kGL0     = kRamBase + 0x00088000;
// The VS-stage tables of the two-stage scenarios, in *guest physical* space
// (GPA 0x4000_0000..) mapped by the G stage to these host pages.
constexpr uint64_t kVsRootHost = kRamBase + 0x00100000;
constexpr uint64_t kVsL1Host   = kRamBase + 0x00101000;
constexpr uint64_t kVsL0Host   = kRamBase + 0x00102000;
constexpr uint64_t kDataHost   = kRamBase + 0x00103000;
constexpr uint64_t kVsRootGpa  = 0x40000000ull;
constexpr uint64_t kVsL1Gpa    = 0x40001000ull;
constexpr uint64_t kVsL0Gpa    = 0x40002000ull;
constexpr uint64_t kDataGpa    = 0x40003000ull;
// A second VS-stage set placed where its GPAs are already host physical, used
// for the hgatp=Bare scenarios (so no G translation is needed). Deliberately
// away from MOSAIC_TOHOST/FROMHOST (0x8000_1000/0x8000_1008), which the memory
// model intercepts.
constexpr uint64_t kVsRootPhys = kRamBase + 0x00140000;
constexpr uint64_t kVsL1Phys   = kRamBase + 0x00141000;
constexpr uint64_t kVsL0Phys   = kRamBase + 0x00142000;
constexpr uint64_t kDataPhys   = kRamBase + 0x00143000;
// A host physical address outside RAM: a physical read of it is an access fault.
constexpr uint64_t kBadHost    = 0x90000000ull;

// The virtual address the scenarios translate: VPN[2]=0, VPN[1]=0, VPN[0]=3, so
// it selects VS L0 entry 3 and G L0 entry 3.
constexpr uint64_t kVa = 0x0000000000003000ull;
constexpr uint64_t kOff = 0xABC;
constexpr uint64_t kVaFull = kVa + kOff;

uint64_t Pp(uint64_t page_addr) { return page_addr >> 12; }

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
bool MemWrite8(MemoryModel* mem, uint64_t addr, uint64_t value) {
  uint64_t window = 0;
  if (!MemRead8(mem, addr, &window)) return false;
  return mem->Write(addr, 8, value) == AccessStatus::kOk;
}

// ============================================================================
// The independent model: the specification's two-stage algorithm, written from
// the clauses quoted above and not from the RTL.
// ============================================================================
struct Res {
  bool page = false;      // a page-class fault (12/13/15 or guest 20/21/23)
  bool access = false;    // an access fault (1/5/7)
  bool guest = false;     // the page fault is a guest-page fault
  int cause = 0;          // the class: 1/5/7 or 12/13/15
  uint64_t pa = 0;
  uint64_t htval = 0;
  uint64_t htinst = 0;    // 0x3000 for an implicit VS-stage guest-page fault
};

int PageCause(int kind) { return kind == kKindStore ? 15 : (kind == kKindFetch ? 12 : 13); }
int AccessCause(int kind) { return kind == kKindStore ? 7 : (kind == kKindFetch ? 1 : 5); }

bool PermOk(uint64_t pte, int priv, int kind, int perm_kind, bool sum, bool mxr) {
  const bool u = (pte & 0x10) != 0;
  const bool r = (pte & 0x2) != 0, w = (pte & 0x4) != 0, x = (pte & 0x8) != 0;
  if (priv == kPrivU) {
    if (!u) return false;
  } else {
    if (u) {
      if (kind == kKindFetch) return false;   // no S-mode fetch of a U page
      if (!sum) return false;
    }
  }
  if (perm_kind == kKindStore) return w;
  if (perm_kind == kKindFetch) return x;
  return r || (mxr && x);
}

bool Reserved(uint64_t pte, bool leaf) {
  if ((pte & 0x4) && !(pte & 0x2)) return true;          // W=1, R=0
  if (leaf) {
    if (((pte >> 54) & 0x7Full) != 0) return true;        // bits 60:54
    if (((pte >> 61) & 0x3ull) == 3) return true;         // PBMT reserved
  } else {
    if (((pte >> 54) & 0x3FFull) != 0) return true;       // bits 63:54
  }
  return false;
}

Res GWalk(MemoryModel* mem, uint64_t gpa, int kind, int perm_kind, uint64_t hg_mode,
          uint64_t hg_ppn, bool hs_mxr);

// One Sv39 / Sv39x4 page-table walk. `g_active` is "this is a VS-stage walk and
// the G stage is on", in which case every PTE access is G-translated first.
// `kind` is the fault class (load/store/fetch) and `perm_kind` the permission
// the access needs; they differ only for HLVX (load class, execute permission).
Res WalkGeneric(MemoryModel* mem, uint64_t addr, uint64_t root_ppn, bool gstage,
                bool g_active, uint64_t hg_mode, uint64_t hg_ppn, bool hs_mxr,
                int kind, int perm_kind, int priv, bool sum, bool mxr) {
  Res r;
  const int root_bits = gstage ? 11 : 9;
  uint64_t idx[3];
  idx[2] = (addr >> 30) & ((1ull << root_bits) - 1);
  idx[1] = (addr >> 21) & 0x1FF;
  idx[0] = (addr >> 12) & 0x1FF;

  uint64_t ppn = root_ppn;
  for (int lvl = 2; lvl >= 0; lvl--) {
    const uint64_t pte_gpa = (ppn << 12) | (idx[lvl] << 3);
    uint64_t hpa = pte_gpa;
    if (!gstage && g_active) {
      Res g = GWalk(mem, pte_gpa, kKindLoad, kKindLoad, hg_mode, hg_ppn, hs_mxr);
      if (g.page || g.access) {
        // The implicit access's own translation failed. A G-stage *page* fault
        // is a guest-page fault carrying that GPA; a refused physical read is
        // an access fault of the original access type. A nonzero htval makes
        // htinst the VS-stage read pseudoinstruction (0x3000 on RV64).
        if (g.page) {
          r.page = true;
          r.guest = true;
          r.cause = PageCause(kind);
          r.htval = g.htval;
          r.htinst = (g.htval != 0) ? UINT64_C(0x3000) : 0;
        } else {
          r.access = true;
          r.guest = false;
          r.cause = AccessCause(kind);
        }
        return r;
      }
      hpa = g.pa;
    }
    uint64_t pte = 0;
    if (!MemRead8(mem, hpa, &pte)) {
      r.access = true;
      r.cause = AccessCause(kind);
      return r;
    }
    if (!(pte & 1) || Reserved(pte, (pte & 0xA) != 0)) {
      r.page = true;
      r.cause = PageCause(kind);
      return r;
    }
    const bool leaf = (pte & 0xA) != 0;
    if (leaf) {
      if (!PermOk(pte, priv, kind, perm_kind, sum, mxr)) {
        r.page = true;
        r.cause = PageCause(kind);
        return r;
      }
      const uint64_t leaf_ppn = (pte >> 10) & ((1ull << 44) - 1);
      uint64_t eff_ppn;
      if (lvl == 2) {
        if ((leaf_ppn & ((1ull << 18) - 1)) != 0) { r.page = true; r.cause = PageCause(kind); return r; }
        eff_ppn = (leaf_ppn & ~((1ull << 18) - 1)) | ((addr >> 12) & ((1ull << 18) - 1));
      } else if (lvl == 1) {
        if ((leaf_ppn & 0x1FF) != 0) { r.page = true; r.cause = PageCause(kind); return r; }
        eff_ppn = (leaf_ppn & ~0x1FFull) | ((addr >> 12) & 0x1FF);
      } else {
        eff_ppn = leaf_ppn;
      }
      if (!(pte & (1ull << 6))) { r.page = true; r.cause = PageCause(kind); return r; }
      if (kind == kKindStore && !(pte & (1ull << 7))) { r.page = true; r.cause = PageCause(kind); return r; }
      r.pa = (eff_ppn << 12) | (addr & 0xFFF);
      return r;
    }
    if (lvl == 0) { r.page = true; r.cause = PageCause(kind); return r; }
    ppn = (pte >> 10) & ((1ull << 44) - 1);
  }
  r.page = true;
  r.cause = PageCause(kind);
  return r;
}

Res GWalk(MemoryModel* mem, uint64_t gpa, int kind, int perm_kind, uint64_t hg_mode,
          uint64_t hg_ppn, bool hs_mxr) {
  Res r;
  if (hg_mode == kBare) {
    r.pa = gpa;
    return r;
  }
  if ((gpa >> 41) != 0) {
    // Sv39x4 requires GPA bits 63:41 to be zero.
    r.page = true;
    r.cause = PageCause(kind);
    return r;
  }
  r = WalkGeneric(mem, gpa, hg_ppn & ~UINT64_C(3), true, false, hg_mode, hg_ppn,
                  hs_mxr, kind, perm_kind, kPrivU, false, hs_mxr);
  if (r.page) r.htval = gpa >> 2;
  return r;
}

// The full V=1 translation.
Res Model(MemoryModel* mem, uint64_t va, int kind, int perm_kind, int priv,
          uint64_t vs_mode, uint64_t vs_ppn, uint64_t hg_mode, uint64_t hg_ppn,
          bool vs_sum, bool vs_mxr, bool hs_mxr) {
  Res r;
  uint64_t gpa;
  if (vs_mode == kBare) {
    gpa = va;                       // the VA *is* the GPA; no VS canonical check
  } else {
    // Sv39 canonicality (sign extension from bit 38), before any access.
    if ((va >> 39) != ((va & (UINT64_C(1) << 38)) ? ((1ull << 25) - 1) : 0)) {
      r.page = true;
      r.cause = PageCause(kind);
      return r;
    }
    const bool g_active = (hg_mode != kBare);
    r = WalkGeneric(mem, va, vs_ppn, false, g_active, hg_mode, hg_ppn, hs_mxr,
                    kind, perm_kind, priv, vs_sum, vs_mxr || hs_mxr);
    if (r.page || r.access) return r; // Only an actual G-stage failure is guest.
    gpa = r.pa;
    r = Res{};
  }
  if (hg_mode == kBare) {
    r.pa = gpa;
    return r;
  }
  Res g = GWalk(mem, gpa, kind, perm_kind, hg_mode, hg_ppn, hs_mxr);
  if (g.page) g.guest = true;
  return g;
}

// ============================================================================
// The harness
// ============================================================================
struct Obs {
  bool ready = false, rsp_valid = false, fault = false, bare = false, guest = false;
  uint64_t pa = 0, tval = 0, htval = 0;
  uint64_t htinst = 0;
  uint8_t cause = 0, perms = 0, pbmt = 0;
};

struct Cfg {
  uint64_t va = kVaFull;
  int kind = kKindLoad;
  int priv = kPrivS;
  uint64_t satp_mode = kBare;   // the HS satp; unused when v=1
  uint64_t satp_ppn = 0;
  bool v = true;
  uint64_t vs_mode = kSv39;
  uint64_t vs_ppn = 0;
  uint64_t hg_mode = kSv39;
  uint64_t hg_ppn = Pp(kGRoot);
  bool sum = false, mxr = false, vs_sum = false, vs_mxr = false;
  // The permission kind when it differs from the cause kind (HLVX). -1 = the
  // same as `kind`, which the harness drives as the 2'b11 sentinel.
  int perm_kind = -1;
};

class Bench {
 public:
  Bench(Vmosaic_mmu_tb* dut, MemoryModel* mem) : dut_(dut), mem_(mem) {}

  uint64_t pte_reads() const { return reads_; }
  const std::vector<uint64_t>& read_addrs() const { return read_addrs_; }

  void Idle() {
    // The standalone walker this wrapper also carries is not this case's DUT.
    dut_->ptw_xl_valid_i = 0; dut_->ptw_xl_va_i = 0; dut_->ptw_xl_kind_i = 0;
    dut_->ptw_xl_priv_i = 0; dut_->ptw_xl_mode_i = 0; dut_->ptw_xl_ppn_i = 0;
    dut_->ptw_xl_sum_i = 0; dut_->ptw_xl_mxr_i = 0; dut_->ptw_xl_cancel_i = 0;
    dut_->ptw_xl_pbmte_i = 1;
    dut_->ptw_xl_rsp_ready_i = 1; dut_->ptw_mem_req_ready_i = 1;
    dut_->ptw_mem_rsp_valid_i = 0; dut_->ptw_mem_rsp_rdata_i = 0;
    dut_->ptw_mem_rsp_fault_i = 0;

    dut_->tlb_xl_valid_i = 0;
    dut_->tlb_xl_va_i = 0;
    dut_->tlb_xl_kind_i = 0;
    dut_->tlb_xl_perm_kind_i = 3;   // 2'b11: the same as the cause kind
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

  Obs Request(const Cfg& c) {
    reads_ = 0;
    read_addrs_.clear();
    dut_->tlb_xl_valid_i = 1;
    dut_->tlb_xl_va_i = c.va;
    dut_->tlb_xl_kind_i = static_cast<uint8_t>(c.kind);
    dut_->tlb_xl_perm_kind_i = (c.perm_kind < 0) ? 3 : static_cast<uint8_t>(c.perm_kind);
    dut_->tlb_xl_priv_i = static_cast<uint8_t>(c.priv);
    dut_->tlb_xl_mode_i = static_cast<uint8_t>(c.satp_mode);
    dut_->tlb_xl_ppn_i = c.satp_ppn;
    dut_->tlb_xl_v_i = c.v ? 1 : 0;
    dut_->tlb_xl_vsatp_mode_i = static_cast<uint8_t>(c.vs_mode);
    dut_->tlb_xl_vsatp_ppn_i = c.vs_ppn;
    dut_->tlb_xl_hgatp_mode_i = static_cast<uint8_t>(c.hg_mode);
    dut_->tlb_xl_hgatp_ppn_i = c.hg_ppn;
    dut_->tlb_xl_vs_sum_i = c.vs_sum ? 1 : 0;
    dut_->tlb_xl_vs_mxr_i = c.vs_mxr ? 1 : 0;
    dut_->tlb_xl_sum_i = c.sum ? 1 : 0;
    dut_->tlb_xl_mxr_i = c.mxr ? 1 : 0;
    bool accepted = false;
    for (int i = 0; i < 16 && !accepted; i++) {
      Cycle();
      accepted = observed_.ready;
    }
    if (!accepted) Fail("two-stage", "the cache did not accept the request");
    dut_->tlb_xl_valid_i = 0;
    return RunUntilResponse();
  }

  Obs Cycle() {
    dut_->tlb_mem_rsp_valid_i = ready_.empty() ? 0 : 1;
    if (!ready_.empty()) {
      dut_->tlb_mem_rsp_rdata_i = ready_.front().rdata;
      dut_->tlb_mem_rsp_fault_i = ready_.front().fault ? 1 : 0;
    }
    dut_->clk = 0;
    dut_->eval();
    Obs o;
    o.ready = dut_->tlb_xl_ready_o != 0;
    o.rsp_valid = dut_->tlb_xl_rsp_valid_o != 0;
    o.fault = dut_->tlb_xl_fault_o != 0;
    o.bare = dut_->tlb_xl_bare_o != 0;
    o.guest = dut_->tlb_xl_guest_o != 0;
    o.pa = dut_->tlb_xl_pa_o;
    o.cause = static_cast<uint8_t>(dut_->tlb_xl_cause_o);
    o.tval = dut_->tlb_xl_tval_o;
    o.htval = dut_->tlb_xl_htval_o;
    o.htinst = dut_->tlb_xl_htinst_o;
    o.perms = static_cast<uint8_t>(dut_->tlb_xl_perms_o);
    o.pbmt = static_cast<uint8_t>(dut_->tlb_xl_pbmt_o);
    observed_ = o;

    const bool mem_accept = dut_->tlb_mem_req_valid_o != 0;
    const bool mem_we = dut_->tlb_mem_req_we_o != 0;
    const uint64_t mem_addr = dut_->tlb_mem_req_addr_o;
    const bool rsp_taken = !ready_.empty();

    dut_->clk = 1;
    dut_->eval();
    dut_->clk = 0;
    dut_->eval();

    if (rsp_taken) ready_.pop_front();
    if (mem_accept) {
      if (!mem_we) {
        reads_++;
        read_addrs_.push_back(mem_addr);
      }
      Rsp rsp;
      if (!mem_we) {
        rsp.fault = !MemRead8(mem_, mem_addr, &rsp.rdata);
        if (rsp.fault) rsp.rdata = 0;
      } else {
        rsp.fault = !MemWrite8(mem_, mem_addr, dut_->tlb_mem_req_wdata_o);
        rsp.rdata = 0;
      }
      ready_.push_back(rsp);
    }
    return o;
  }

  Obs RunUntilResponse(uint64_t limit = 400) {
    for (uint64_t i = 0; i < limit; i++) {
      const Obs o = Cycle();
      if (o.rsp_valid) return o;
    }
    Fail("two-stage", "no response within " + Dec(limit) + " cycles");
  }

 private:
  struct Rsp { uint64_t rdata = 0; bool fault = false; };
  Vmosaic_mmu_tb* dut_;
  MemoryModel* mem_;
  uint64_t reads_ = 0;
  std::vector<uint64_t> read_addrs_;
  std::deque<Rsp> ready_;
  Obs observed_;
};

// ============================================================================
// The page tables
// ============================================================================
void Put(MemoryModel* mem, uint64_t table, unsigned index, uint64_t value) {
  if (!MemWrite8(mem, table + 8ull * index, value)) {
    Fail("build", "could not write a PTE at " + U64(table + 8ull * index));
  }
}

// The G-stage tables: a 2048-entry Sv39x4 root (only entry 1 used), one L1 and
// one L0 mapping the four guest physical pages of the VS-stage table set to
// their host pages, with U=1 (the G-stage check is always U-mode).
void BuildGstage(MemoryModel* mem, bool data_u = true, uint64_t vs_l1_host = kVsL1Host) {
  Put(mem, kGRoot, 1, PteNonleaf(kGL1));
  Put(mem, kGL1, 0, PteNonleaf(kGL0));
  Put(mem, kGL0, 0, Pte(Pp(kVsRootHost), true, true, true, true, true, false, true, true));
  Put(mem, kGL0, 1, Pte(Pp(vs_l1_host), true, true, true, true, true, false, true, true));
  Put(mem, kGL0, 2, Pte(Pp(kVsL0Host), true, true, true, true, true, false, true, true));
  Put(mem, kGL0, 3, Pte(Pp(kDataHost), true, true, true, true, data_u, false, true, true));
}

// The VS-stage tables in guest physical space (GPA 0x4000_0000..), hosted at
// kVs*Host. The leaf maps VPN[0]=3 to the data GPA with R/W/X and U=0.
void BuildVsGpa(MemoryModel* mem, bool leaf_v = true, bool leaf_u = false,
                bool leaf_r = true, bool leaf_w = true, bool leaf_x = true,
                bool leaf_xonly = false) {
  Put(mem, kVsRootHost, 0, PteNonleaf(kVsL1Gpa));
  Put(mem, kVsL1Host, 0, PteNonleaf(kVsL0Gpa));
  bool r = leaf_r, w = leaf_w, x = leaf_x;
  if (leaf_xonly) { r = false; w = false; x = true; }
  Put(mem, kVsL0Host, 3,
      Pte(Pp(kDataGpa), leaf_v, r, w, x, leaf_u, false, true, true));
}

// The VS-stage tables placed where their GPAs are physical (used when hgatp is
// Bare), so a VS walk needs no G-stage translation.
void BuildVsPhys(MemoryModel* mem, bool leaf_u = false) {
  Put(mem, kVsRootPhys, 0, PteNonleaf(kVsL1Phys));
  Put(mem, kVsL1Phys, 0, PteNonleaf(kVsL0Phys));
  Put(mem, kVsL0Phys, 3,
      Pte(Pp(kDataPhys), true, true, true, true, leaf_u, false, true, true));
}

uint64_t Stats = 0;
uint64_t Comparisons = 0;

void CheckEq(const std::string& where, uint64_t got, uint64_t want) {
  Comparisons++;
  if (got != want) {
    Fail(where, "expected " + U64(want) + ", got " + U64(got));
  }
}
void CheckTrue(const std::string& where, bool cond) {
  Comparisons++;
  if (!cond) Fail(where, "expected the condition to hold");
}

// Compare one DUT result against the model and the hand expectation.
void Check(const std::string& name, const Obs& o, const Cfg& c, const Res& model,
           bool expect_fault, uint64_t expect_pa, int expect_cause, bool expect_guest,
           bool expect_bare) {
  Stats++;
  CheckEq(name + "/model-vs-hand-fault", model.page || model.access, expect_fault);
  CheckEq(name + "/model-vs-hand-cause",
          static_cast<uint64_t>(model.cause + (model.guest ? 8 : 0)),
          static_cast<uint64_t>(expect_cause));
  if (expect_fault) {
    CheckTrue(name + "/fault", o.fault);
    CheckEq(name + "/cause-class",
            static_cast<uint64_t>(o.cause + (o.guest ? 8 : 0)),
            static_cast<uint64_t>(expect_cause));
    CheckEq(name + "/guest", o.guest ? 1 : 0, expect_guest ? 1 : 0);
    CheckEq(name + "/htval", o.htval, model.htval);
    CheckEq(name + "/htinst", o.htinst, model.htinst);
    CheckEq(name + "/tval", o.tval, c.va);
  } else {
    CheckTrue(name + "/no-fault", !o.fault);
    CheckEq(name + "/pa", o.pa, expect_pa);
    CheckEq(name + "/model-pa", model.pa, expect_pa);
    CheckEq(name + "/bare", o.bare ? 1 : 0, expect_bare ? 1 : 0);
    CheckEq(name + "/htinst", o.htinst, 0);
    CheckEq(name + "/guest", o.guest ? 1 : 0, 0);
  }
}

Res Predict(const Cfg& c, MemoryModel* mem) {
  const int perm_kind = (c.perm_kind < 0) ? c.kind : c.perm_kind;
  return Model(mem, c.va, c.kind, perm_kind, c.priv, c.vs_mode, c.vs_ppn, c.hg_mode,
               c.hg_ppn, c.vs_sum, c.vs_mxr, c.mxr);
}

}  // namespace

// ============================================================================
// Scenarios
// ============================================================================
namespace {

void RunScenarios(Vmosaic_mmu_tb* dut, std::map<std::string, int>* cov) {
  // --- 1. both stages Bare: identity, no PTE read -----------------------------
  {
    MemoryModel mem;
    Bench b(dut, &mem);
    b.Reset(4);
    Cfg c;
    c.vs_mode = kBare;
    c.hg_mode = kBare;
    const Res m = Predict(c, &mem);
    const Obs o = b.Request(c);
    Check("both-bare", o, c, m, false, kVaFull, 0, false, true);
    CheckEq("both-bare/pte-reads", b.pte_reads(), 0);
    (*cov)["two-stage/both-bare"]++;
  }

  // --- 2. vsatp Bare, hgatp Sv39x4: only the G stage walks -------------------
  {
    MemoryModel mem;
    BuildGstage(&mem);
    Bench b(dut, &mem);
    b.Reset(4);
    Cfg c;
    c.va = kDataGpa + kOff;       // the VA is the GPA when vsatp is Bare
    c.vs_mode = kBare;
    c.hg_mode = kSv39;
    const Res m = Predict(c, &mem);
    const Obs o = b.Request(c);
    Check("gstage-only", o, c, m, false, kDataHost + kOff, 0, false, false);
    // G root, G L1, G L0 -> three physical reads, all host physical.
    CheckEq("gstage-only/pte-reads", b.pte_reads(), 3);
    for (uint64_t a : b.read_addrs()) {
      CheckTrue("gstage-only/host-read", a >= kRamBase && a < kRamBase + MOSAIC_RAM_SIZE);
    }
    (*cov)["two-stage/gstage-only"]++;
  }

  // --- 3. vsatp Sv39, hgatp Bare: only the VS stage walks --------------------
  {
    MemoryModel mem;
    BuildVsPhys(&mem);
    Bench b(dut, &mem);
    b.Reset(4);
    Cfg c;
    c.vs_mode = kSv39;
    c.vs_ppn = Pp(kVsRootPhys);
    c.hg_mode = kBare;
    const Res m = Predict(c, &mem);
    const Obs o = b.Request(c);
    Check("vsstage-only", o, c, m, false, kDataPhys + kOff, 0, false, false);
    CheckEq("vsstage-only/pte-reads", b.pte_reads(), 3);
    (*cov)["two-stage/vsstage-only"]++;
  }

  // --- 4. both stages paged: the full VA -> GPA -> HPA chain -----------------
  {
    MemoryModel mem;
    BuildGstage(&mem);
    BuildVsGpa(&mem);
    Bench b(dut, &mem);
    b.Reset(4);
    Cfg c;
    c.vs_ppn = Pp(kVsRootGpa);
    const Res m = Predict(c, &mem);
    const Obs o = b.Request(c);
    Check("two-stage-load", o, c, m, false, kDataHost + kOff, 0, false, false);

    // Three VS-stage PTE reads, each preceded by a G-stage walk of that PTE's
    // guest physical address (root, L1, L0 tables); then the G-stage walk of
    // the data GPA. The exact read sequence is the structural proof that the
    // implicit VS-stage accesses were G-translated: without it, the VS PTE
    // reads would be at kVsRootGpa/kVsL1Gpa/kVsL0Gpa, which are not RAM.
    const std::vector<uint64_t> want = {
        kGRoot + 8 * 1, kGL1, kGL0 + 8 * 0,   // G walk of the VS root GPA
        kVsRootHost,                          // the VS root PTE itself
        kGRoot + 8 * 1, kGL1, kGL0 + 8 * 1,   // G walk of the VS L1 GPA
        kVsL1Host,                            // the VS L1 PTE itself
        kGRoot + 8 * 1, kGL1, kGL0 + 8 * 2,   // G walk of the VS L0 GPA
        kVsL0Host + 3 * 8,                    // the VS L0 PTE itself (VPN[0]=3)
        kGRoot + 8 * 1, kGL1, kGL0 + 8 * 3,   // G walk of the data GPA
    };
    CheckEq("two-stage-load/pte-reads", b.pte_reads(), want.size());
    const std::vector<uint64_t>& got = b.read_addrs();
    for (size_t i = 0; i < want.size() && i < got.size(); i++) {
      CheckEq("two-stage-load/read" + Dec(i), got[i], want[i]);
    }
    (*cov)["two-stage/both-paged"]++;
  }

  // --- 5. the full chain for a store and a fetch -----------------------------
  {
    MemoryModel mem;
    BuildGstage(&mem);
    BuildVsGpa(&mem);
    Bench b(dut, &mem);
    b.Reset(4);
    Cfg c;
    c.vs_ppn = Pp(kVsRootGpa);
    c.kind = kKindStore;
    const Obs o = b.Request(c);
    Check("two-stage-store", o, c, Predict(c, &mem), false, kDataHost + kOff, 0, false, false);
    (*cov)["two-stage/store"]++;
  }
  {
    MemoryModel mem;
    BuildGstage(&mem);
    BuildVsGpa(&mem);
    Bench b(dut, &mem);
    b.Reset(4);
    Cfg c;
    c.vs_ppn = Pp(kVsRootGpa);
    c.kind = kKindFetch;
    const Obs o = b.Request(c);
    Check("two-stage-fetch", o, c, Predict(c, &mem), false, kDataHost + kOff, 0, false, false);
    (*cov)["two-stage/fetch"]++;
  }

  // --- 6. a G-stage page fault on the data GPA: guest-page fault, htval ------
  {
    MemoryModel mem;
    BuildGstage(&mem);
    BuildVsGpa(&mem);
    // Remove the G mapping of the data GPA.
    Put(&mem, kGL0, 3, 0);
    Bench b(dut, &mem);
    b.Reset(4);
    Cfg c;
    c.vs_ppn = Pp(kVsRootGpa);
    const Res m = Predict(c, &mem);
    const Obs o = b.Request(c);
    Check("gstage-data-fault", o, c, m, true, 0, 8 + kExcLoadPage, true, false);
    CheckEq("gstage-data-fault/htval-hand", o.htval, (kDataGpa + kOff) >> 2);
    // A data-access guest-page fault carries no transformed instruction here.
    CheckEq("gstage-data-fault/htinst", o.htinst, 0);
    (*cov)["two-stage/gstage-data-fault"]++;
  }

  // --- 7. VS faults retain ordinary page-fault classes for every access -----
  for (int kind : {kKindLoad, kKindStore, kKindFetch}) {
    MemoryModel mem;
    BuildGstage(&mem);
    BuildVsGpa(&mem, /*leaf_v=*/false);
    Bench b(dut, &mem);
    b.Reset(4);
    Cfg c;
    c.vs_ppn = Pp(kVsRootGpa);
    c.kind = kind;
    const Res m = Predict(c, &mem);
    const Obs o = b.Request(c);
    const std::string name = "vsstage-fault-kind" + Dec(kind);
    Check(name, o, c, m, true, 0, PageCause(kind), false, false);
    CheckEq(name + "/htval-hand", o.htval, 0);
    (*cov)["two-stage/vsstage-fault"]++;
  }

  // --- 8. an implicit VS-PTE G-stage fault: htval is that PTE's GPA ----------
  {
    MemoryModel mem;
    BuildGstage(&mem);
    BuildVsGpa(&mem);
    // Remove the G mapping of the VS L1 table's GPA. The first VS PTE read (the
    // root) still resolves; the second (L1) is the implicit access that faults.
    Put(&mem, kGL0, 1, 0);
    Bench b(dut, &mem);
    b.Reset(4);
    Cfg c;
    c.vs_ppn = Pp(kVsRootGpa);
    const Res m = Predict(c, &mem);
    const Obs o = b.Request(c);
    Check("implicit-gstage-fault", o, c, m, true, 0, 8 + kExcLoadPage, true, false);
    CheckEq("implicit-gstage-fault/htval-hand", o.htval, kVsL1Gpa >> 2);
    // The implicit VS-stage access guest-page-faulted with a nonzero htval, so
    // htinst must be the RV64 VS-stage read pseudoinstruction, not zero.
    CheckEq("implicit-gstage-fault/htinst", o.htinst, UINT64_C(0x3000));
    (*cov)["two-stage/implicit-gstage-fault"]++;
  }

  // --- 9. a G-stage permission fault (U=0): guest-page fault -----------------
  {
    MemoryModel mem;
    BuildGstage(&mem, /*data_u=*/false);
    BuildVsGpa(&mem);
    Bench b(dut, &mem);
    b.Reset(4);
    Cfg c;
    c.vs_ppn = Pp(kVsRootGpa);
    const Res m = Predict(c, &mem);
    const Obs o = b.Request(c);
    Check("gstage-perm-fault", o, c, m, true, 0, 8 + kExcLoadPage, true, false);
    CheckEq("gstage-perm-fault/htval-hand", o.htval, (kDataGpa + kOff) >> 2);
    (*cov)["two-stage/gstage-perm-fault"]++;
  }

  // --- 10. a VS-stage permission fault: U-leaf in VS-mode, htval zero --------
  {
    MemoryModel mem;
    BuildGstage(&mem);
    BuildVsGpa(&mem, true, /*leaf_u=*/true);
    Bench b(dut, &mem);
    b.Reset(4);
    Cfg c;
    c.vs_ppn = Pp(kVsRootGpa);
    const Res m = Predict(c, &mem);
    const Obs o = b.Request(c);
    Check("vsstage-perm-fault", o, c, m, true, 0, kExcLoadPage, false, false);
    CheckEq("vsstage-perm-fault/htval-hand", o.htval, 0);
    (*cov)["two-stage/vsstage-perm-fault"]++;
  }

  // --- 11. VU-mode on a U leaf succeeds; SUM lets VS-mode data reach it ------
  {
    MemoryModel mem;
    BuildGstage(&mem);
    BuildVsGpa(&mem, true, /*leaf_u=*/true);
    Bench b(dut, &mem);
    b.Reset(4);
    Cfg c;
    c.vs_ppn = Pp(kVsRootGpa);
    c.priv = kPrivU;
    const Obs o = b.Request(c);
    Check("vu-mode", o, c, Predict(c, &mem), false, kDataHost + kOff, 0, false, false);
    (*cov)["two-stage/vu-mode"]++;
  }
  {
    MemoryModel mem;
    BuildGstage(&mem);
    BuildVsGpa(&mem, true, /*leaf_u=*/true);
    Bench b(dut, &mem);
    b.Reset(4);
    Cfg c;
    c.vs_ppn = Pp(kVsRootGpa);
    c.priv = kPrivS;              // VS-mode
    c.kind = kKindLoad;
    c.vs_sum = true;              // vsstatus.SUM lets it read the U page
    const Obs o = b.Request(c);
    Check("vs-sum", o, c, Predict(c, &mem), false, kDataHost + kOff, 0, false, false);
    (*cov)["two-stage/vs-sum"]++;
  }

  // --- 12. HS-level MXR overrides an execute-only VS leaf for a load ---------
  {
    MemoryModel mem;
    BuildGstage(&mem);
    BuildVsGpa(&mem, true, false, true, true, true, /*leaf_xonly=*/true);
    Bench b(dut, &mem);
    b.Reset(4);
    Cfg c;
    c.vs_ppn = Pp(kVsRootGpa);
    c.kind = kKindLoad;
    c.vs_mxr = false;
    c.mxr = true;                 // mstatus.MXR (HS level)
    const Obs o = b.Request(c);
    Check("mxr-hs-override", o, c, Predict(c, &mem), false, kDataHost + kOff, 0, false, false);
    (*cov)["two-stage/mxr-hs-override"]++;
  }
  // --- 12b. an execute-only VS leaf with neither MXR faults ------------------
  {
    MemoryModel mem;
    BuildGstage(&mem);
    BuildVsGpa(&mem, true, false, true, true, true, /*leaf_xonly=*/true);
    Bench b(dut, &mem);
    b.Reset(4);
    Cfg c;
    c.vs_ppn = Pp(kVsRootGpa);
    c.kind = kKindLoad;
    const Obs o = b.Request(c);
    Check("xonly-no-mxr", o, c, Predict(c, &mem), true, 0, kExcLoadPage, false, false);
    (*cov)["two-stage/xonly-no-mxr"]++;
  }
  // --- 12c. vsstatus.MXR overrides the VS stage too --------------------------
  {
    MemoryModel mem;
    BuildGstage(&mem);
    BuildVsGpa(&mem, true, false, true, true, true, /*leaf_xonly=*/true);
    Bench b(dut, &mem);
    b.Reset(4);
    Cfg c;
    c.vs_ppn = Pp(kVsRootGpa);
    c.kind = kKindLoad;
    c.vs_mxr = true;
    const Obs o = b.Request(c);
    Check("mxr-vs-override", o, c, Predict(c, &mem), false, kDataHost + kOff, 0, false, false);
    (*cov)["two-stage/mxr-vs-override"]++;
  }

  // HLVX changes R/X permissions, not the access's load privilege rules. SUM
  // permits a VS load from an executable U page; a real S fetch still cannot.
  {
    MemoryModel mem;
    BuildGstage(&mem);
    BuildVsGpa(&mem, true, true, true, true, true, /*leaf_xonly=*/true);
    Bench b(dut, &mem);
    b.Reset(4);
    Cfg c;
    c.vs_ppn = Pp(kVsRootGpa);
    c.kind = kKindLoad;
    c.perm_kind = kKindFetch;
    c.vs_sum = true;
    Check("hlvx-vs-u-sum", b.Request(c), c, Predict(c, &mem),
          false, kDataHost + kOff, 0, false, false);
    c.vs_sum = false;
    Check("hlvx-vs-u-no-sum", b.Request(c), c, Predict(c, &mem),
          true, 0, kExcLoadPage, false, false);
    c.kind = kKindFetch;
    c.vs_sum = true;
    Check("vs-fetch-u-even-with-sum", b.Request(c), c, Predict(c, &mem),
          true, 0, kExcInsnPage, false, false);
    (*cov)["two-stage/hlvx-sum"]++;
  }

  // --- 13. an access fault on an implicit VS-PTE physical read ---------------
  {
    MemoryModel mem;
    BuildGstage(&mem, /*data_u=*/true, /*vs_l1_host=*/kBadHost);
    BuildVsGpa(&mem);
    Bench b(dut, &mem);
    b.Reset(4);
    Cfg c;
    c.vs_ppn = Pp(kVsRootGpa);
    const Res m = Predict(c, &mem);
    const Obs o = b.Request(c);
    // The G walk of the VS L1 GPA succeeds (its leaf maps to kBadHost); the
    // physical read there faults, which is an access fault of the original
    // access type and NOT a guest-page fault.
    Check("implicit-access-fault", o, c, m, true, 0, kExcLoadAccess, false, false);
    CheckEq("implicit-access-fault/htval-hand", o.htval, 0);
    (*cov)["two-stage/implicit-access-fault"]++;
  }

  // --- 13b. HLVX: execute permission replaces read, the class stays load -----
  {
    MemoryModel mem;
    BuildGstage(&mem);
    // An execute-only VS leaf (R=0, W=0, X=1). A plain load would fault; HLVX
    // asks for execute permission in both stages while its faults stay load
    // faults, so this must translate.
    BuildVsGpa(&mem, true, false, /*leaf_r=*/false, /*leaf_w=*/false,
               /*leaf_x=*/true);
    Bench b(dut, &mem);
    b.Reset(4);
    Cfg c;
    c.vs_ppn = Pp(kVsRootGpa);
    c.kind = kKindLoad;
    c.perm_kind = kKindFetch;   // HLVX
    const Obs o = b.Request(c);
    Check("hlvx-exec-perm", o, c, Predict(c, &mem), false, kDataHost + kOff, 0,
          false, false);
    (*cov)["two-stage/hlvx-exec-perm"]++;
  }
  // --- 13c. HLVX is not satisfied by read permission ------------------------
  {
    MemoryModel mem;
    BuildGstage(&mem);
    // A read-only VS leaf (R=1, X=0): read permission is not enough, and the
    // fault keeps the *load* page class (13), not fetch (12) or guest (21).
    BuildVsGpa(&mem, true, false, /*leaf_r=*/true, /*leaf_w=*/false,
               /*leaf_x=*/false);
    Bench b(dut, &mem);
    b.Reset(4);
    Cfg c;
    c.vs_ppn = Pp(kVsRootGpa);
    c.kind = kKindLoad;
    c.perm_kind = kKindFetch;
    const Obs o = b.Request(c);
    Check("hlvx-not-readable", o, c, Predict(c, &mem), true, 0, kExcLoadPage,
          false, false);
    CheckEq("hlvx-not-readable/cause-not-fetch",
            static_cast<uint64_t>(o.cause), static_cast<uint64_t>(kExcLoadPage));
    (*cov)["two-stage/hlvx-not-readable"]++;
  }

  // --- 14. an out-of-range GPA: Sv39x4's bits 63:41 must be zero -------------
  {
    MemoryModel mem;
    BuildGstage(&mem);
    Bench b(dut, &mem);
    b.Reset(4);
    Cfg c;
    // Bit 41 set: out of the Sv39x4 guest physical space. The low 41 bits are
    // chosen so that, *if* the canonical check were removed, the walk would
    // take the same root/L1/L0 indices as the valid kDataGpa and succeed -- so
    // this check distinguishes a real Sv39x4 range test from one that merely
    // falls off the tables.
    c.va = (UINT64_C(1) << 41) | kDataGpa;
    c.vs_mode = kBare;
    c.hg_mode = kSv39;
    const Res m = Predict(c, &mem);
    const Obs o = b.Request(c);
    Check("gpa-out-of-range", o, c, m, true, 0, 8 + kExcLoadPage, true, false);
    CheckEq("gpa-out-of-range/htval-hand", o.htval, 0);
    (*cov)["two-stage/gpa-out-of-range"]++;
  }

  // --- 15. the Sv39x4 root is 16 KiB aligned: PPN[1:0] are ignored ----------
  {
    MemoryModel mem;
    BuildGstage(&mem);
    BuildVsGpa(&mem);
    Bench b(dut, &mem);
    b.Reset(4);
    Cfg c;
    c.vs_ppn = Pp(kVsRootGpa);
    c.hg_ppn = Pp(kGRoot) | 0x3;   // the low two bits of hgatp.PPN read as zero
    const Res m = Predict(c, &mem);
    const Obs o = b.Request(c);
    // The model masks the same way, so the translation still succeeds.
    Check("hgatp-root-align", o, c, m, false, kDataHost + kOff, 0, false, false);
    (*cov)["two-stage/hgatp-root-align"]++;
  }

  // --- 16. an unsupported hgatp MODE is a defensive guest-page fault --------
  {
    MemoryModel mem;
    BuildGstage(&mem);
    Bench b(dut, &mem);
    b.Reset(4);
    Cfg c;
    c.vs_mode = kBare;
    c.hg_mode = 9;                  // Sv48x4 -- not implemented
    const Obs o = b.Request(c);
    CheckTrue("hgatp-unsupported/fault", o.fault);
    CheckEq("hgatp-unsupported/guest", o.guest ? 1 : 0, 1);
    CheckEq("hgatp-unsupported/cause",
            static_cast<uint64_t>(o.cause) + 8, static_cast<uint64_t>(8 + kExcLoadPage));
    (*cov)["two-stage/hgatp-unsupported"]++;
  }
}

void AssertCoverage(std::map<std::string, int>* cov) {
  static const char* kReq[] = {
      "two-stage/both-bare",       "two-stage/gstage-only",
      "two-stage/vsstage-only",    "two-stage/both-paged",
      "two-stage/store",           "two-stage/fetch",
      "two-stage/gstage-data-fault","two-stage/vsstage-fault",
      "two-stage/implicit-gstage-fault","two-stage/gstage-perm-fault",
      "two-stage/vsstage-perm-fault","two-stage/vu-mode",
      "two-stage/vs-sum",          "two-stage/mxr-hs-override",
      "two-stage/mxr-vs-override", "two-stage/xonly-no-mxr",
      "two-stage/implicit-access-fault","two-stage/gpa-out-of-range",
      "two-stage/hgatp-root-align","two-stage/hgatp-unsupported",
      "two-stage/hlvx-exec-perm","two-stage/hlvx-not-readable",
  };
  for (const char* k : kReq) {
    if (cov->count(k) == 0) Fail("coverage", std::string("no scenario covered ") + k);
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
  try {
    dut.clk = 0;
    dut.rst = 0;
    dut.eval();

    RunScenarios(&dut, &coverage);
    AssertCoverage(&coverage);

    std::printf("  scenarios=%llu comparisons=%llu checks=%d\n",
                static_cast<unsigned long long>(Stats),
                static_cast<unsigned long long>(Comparisons), reporter.checks());
    detail = "scenarios=" + Dec(Stats) + " comparisons=" + Dec(Comparisons) +
             " checks=" + Dec(reporter.checks()) + " seed=" + Dec(options.seed);
  } catch (const std::exception& f) {
    // Naming the failing check as the mismatch's location is what makes the
    // control script's "the first MISMATCH is the check this mutant breaks"
    // requirement meaningful.
    reporter.Mismatch(std::string(f.what()),
                      "VS-stage and G-stage translate VA->GPA->HPA, guest-page faults "
                      "carry the faulting GPA, and the two stages compose",
                      "contract violated");
    passed = false;
    detail = "contract violated: " + std::string(f.what());
  }

  dut.final();
  reporter.Check(passed, "no contract violation");
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
