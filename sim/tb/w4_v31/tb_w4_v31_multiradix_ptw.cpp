// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/w4_v31/tb_w4_v31_multiradix_ptw.cpp -- W4 Chimera-Omni v3.1 Phase 1B
// Comprehensive Multi-Radix PTW + Pointer-Masking Verilator Testbench.
//
// Tests ALL 4 architecture families through `mosaic_ptw2` (V=0 and V=1 nested
// over RV Sv48 / PG16K G-stage) AND exhaustive `mosaic_pmask`:
//   1. RISC-V Sv57 (5-level 4K/2M/1G/512G/256T, Svnapot 64K, Svpbmt, Svadu,
//      non-canonical 57-bit VA rejection with 0 PTE reads)
//   2. x86-64 PML5 (5-level 4K/2M/1G, CR0.WP=0/1, atomic A/D across 5 levels,
//      PAT bit 7 on 4K vs PAT bit 12 on 2M/1G -> mem_attr_lut_i -> Svpbmt)
//   3. x86-32 PAE32 (3-level 2+9+9 4K/2M, VA[63:32]!=0 fault with 0 reads,
//      PDPT never restricts RW/US/NX and never receives A writes, CR0.WP, PAT)
//   4. ARMv8-A VMSA 4K / 16K (32M block) / 64K (512M block) + TTBR0/TTBR1
//      split & asymmetric T0SZ/T1SZ bounds + atomic AF/DBM + MAIR -> Svpbmt
//   5. LoongArch64 Variable-Radix PWCL/PWCH (3-level 4K, 4-level 4K, 3-level
//      16K, Huge pages, V/P/W/D/NR/NX/PLV/RPLV, MAT -> Svpbmt, atomic D)
//   6. Two-stage V=1 effective min_pg_sz(VS, G) (including 512M < 1G!),
//      strongest-restriction Svpbmt composition, and G-stage RO write-protect
//      traps (cause=23, htinst=0x3020/0x3000, zero dirty writes to G-RO PTE!)
//   7. Exhaustive mosaic_pmask checks (PMLEN=0/7/8/16, paged sign-ext vs
//      Bare zero-ext, enable=0 bypass, unsupported PMLEN fail-safe)
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <unordered_map>

#include "Vmosaic_pmask.h"
#include "Vmosaic_ptw2.h"

namespace {

constexpr uint8_t FMT_RV   = 0u;
constexpr uint8_t FMT_ARM8 = 1u;
constexpr uint8_t FMT_X64  = 2u;
constexpr uint8_t FMT_RSVD = 3u;

constexpr uint8_t FEXT_LEGACY = 0u;
constexpr uint8_t FEXT_ARMV8  = 1u;
constexpr uint8_t FEXT_PML4   = 2u;
constexpr uint8_t FEXT_PML5   = 3u;
constexpr uint8_t FEXT_PAE32  = 4u;
constexpr uint8_t FEXT_LA64   = 5u;
constexpr uint8_t FEXT_RSVD6  = 6u;

constexpr uint8_t PGSZ_4K   = 0u;
constexpr uint8_t PGSZ_16K  = 1u;
constexpr uint8_t PGSZ_64K  = 2u;
constexpr uint8_t PGSZ_2M   = 3u;
constexpr uint8_t PGSZ_32M  = 4u;
constexpr uint8_t PGSZ_1G   = 5u;
constexpr uint8_t PGSZ_512M = 6u;
constexpr uint8_t PGSZ_512G = 7u;

constexpr uint8_t VAW_39B   = 0u;
constexpr uint8_t VAW_48B   = 1u;
constexpr uint8_t VAW_57B   = 2u;
constexpr uint8_t VAW_32B_U = 3u;

constexpr uint8_t KIND_LOAD  = 0u;
constexpr uint8_t KIND_STORE = 1u;
constexpr uint8_t KIND_FETCH = 2u;

constexpr uint8_t PRIV_U = 0u;
constexpr uint8_t PRIV_S = 1u;

constexpr uint8_t MODE_BARE = 0u;
constexpr uint8_t MODE_SV39 = 8u;
constexpr uint8_t MODE_SV48 = 9u;
constexpr uint8_t MODE_SV57 = 10u;

// RISC-V PTE flags
constexpr uint64_t RV_V = 1ull << 0;
constexpr uint64_t RV_R = 1ull << 1;
constexpr uint64_t RV_W = 1ull << 2;
constexpr uint64_t RV_X = 1ull << 3;
constexpr uint64_t RV_U = 1ull << 4;
constexpr uint64_t RV_G = 1ull << 5;
constexpr uint64_t RV_A = 1ull << 6;
constexpr uint64_t RV_D = 1ull << 7;
constexpr uint64_t RV_PBMT_NC = 1ull << 61;
constexpr uint64_t RV_PBMT_IO = 2ull << 61;
constexpr uint64_t RV_NAPOT   = 1ull << 63;

inline uint64_t MakeRvPte(uint64_t pa, uint64_t flags) {
  return (((pa >> 12) & 0xFFFFFFFFFFFull) << 10) | flags;
}

// x86 PTE flags (PML4 / PML5 / PAE32)
constexpr uint64_t X86_P      = 1ull << 0;
constexpr uint64_t X86_RW     = 1ull << 1;
constexpr uint64_t X86_US     = 1ull << 2;
constexpr uint64_t X86_PWT    = 1ull << 3;
constexpr uint64_t X86_PCD    = 1ull << 4;
constexpr uint64_t X86_A      = 1ull << 5;
constexpr uint64_t X86_D      = 1ull << 6;
constexpr uint64_t X86_PS     = 1ull << 7;  // Also PAT on 4K leaf!
constexpr uint64_t X86_PAT_4K = 1ull << 7;
constexpr uint64_t X86_G      = 1ull << 8;
constexpr uint64_t X86_PAT_PS = 1ull << 12; // PAT on 2M / 1G PS leaf!
constexpr uint64_t X86_NX     = 1ull << 63;

inline uint64_t MakeX86Entry(uint64_t pa, uint64_t flags) {
  return (pa & 0x000FFFFFFFFFF000ull) | flags;
}

// ARMv8 VMSA descriptor helpers
constexpr uint64_t ARM_TBL_PAGE = 3ull << 0;
constexpr uint64_t ARM_BLOCK    = 1ull << 0;
constexpr uint64_t ARM_AP_SRW   = 0ull << 6;
constexpr uint64_t ARM_AP_USRW  = 1ull << 6;
constexpr uint64_t ARM_AP_SRO   = 2ull << 6;
constexpr uint64_t ARM_AP_USRO  = 3ull << 6;
constexpr uint64_t ARM_AF       = 1ull << 10;
constexpr uint64_t ARM_DBM      = 1ull << 51;
constexpr uint64_t ARM_PXN      = 1ull << 53;
constexpr uint64_t ARM_UXN      = 1ull << 54;
constexpr uint64_t ARM_APT_RO   = 1ull << 62;

inline uint64_t MakeArmTable(uint64_t next_pa, uint64_t tbl_flags = 0) {
  return (next_pa & 0x0000FFFFFFFFF000ull) | ARM_TBL_PAGE | tbl_flags;
}

inline uint64_t MakeArmLeaf(uint64_t pa, bool is_block, uint64_t ap,
                            uint64_t attr_indx = 0, uint64_t extra = ARM_AF) {
  return (pa & 0x0000FFFFFFFFF000ull) | (is_block ? ARM_BLOCK : ARM_TBL_PAGE) |
         ((attr_indx & 0x7ull) << 2) | ap | extra;
}

// LoongArch64 PTE flags & PWCL/PWCH encoders
constexpr uint64_t LA_V      = 1ull << 0;
constexpr uint64_t LA_D      = 1ull << 1;
constexpr uint64_t LA_PLV0   = 0ull << 2;
constexpr uint64_t LA_PLV3   = 3ull << 2;
constexpr uint64_t LA_MAT_IO = 0ull << 4; // SUC -> IO
constexpr uint64_t LA_MAT_CC = 1ull << 4; // CC  -> PMA
constexpr uint64_t LA_MAT_NC = 2ull << 4; // WUC -> NC
constexpr uint64_t LA_G_4K   = 1ull << 6;
constexpr uint64_t LA_HUGE   = 1ull << 6;
constexpr uint64_t LA_P      = 1ull << 7;
constexpr uint64_t LA_W      = 1ull << 8;
constexpr uint64_t LA_G_HUGE = 1ull << 12;
constexpr uint64_t LA_NR     = 1ull << 61;
constexpr uint64_t LA_NX     = 1ull << 62;
constexpr uint64_t LA_RPLV   = 1ull << 63;

inline uint64_t MakeLaDir(uint64_t next_pa) {
  return next_pa & 0x0000FFFFFFFFF000ull; // Raw PA, V=0!
}

inline uint64_t MakeLaLeaf(uint64_t pa, uint64_t flags) {
  return (pa & 0x0000FFFFFFFFF000ull) | flags;
}

inline uint32_t MakePwcl(uint32_t pt_b, uint32_t pt_w,
                         uint32_t d1_b, uint32_t d1_w,
                         uint32_t d2_b, uint32_t d2_w,
                         uint32_t pte_w = 0) {
  return (pt_b & 0x1Fu) | ((pt_w & 0x1Fu) << 5) |
         ((d1_b & 0x1Fu) << 10) | ((d1_w & 0x1Fu) << 15) |
         ((d2_b & 0x1Fu) << 20) | ((d2_w & 0x1Fu) << 25) |
         ((pte_w & 0x3u) << 30);
}

inline uint32_t MakePwch(uint32_t d3_b, uint32_t d3_w,
                         uint32_t d4_b = 0, uint32_t d4_w = 0) {
  return (d3_b & 0x3Fu) | ((d3_w & 0x3Fu) << 6) |
         ((d4_b & 0x3Fu) << 12) | ((d4_w & 0x3Fu) << 18);
}

inline uint16_t MakeAttrLut(uint8_t e0, uint8_t e1, uint8_t e2, uint8_t e3,
                            uint8_t e4, uint8_t e5, uint8_t e6, uint8_t e7) {
  return static_cast<uint16_t>(
      ((e0 & 3u) << 0)  | ((e1 & 3u) << 2)  | ((e2 & 3u) << 4)  | ((e3 & 3u) << 6) |
      ((e4 & 3u) << 8)  | ((e5 & 3u) << 10) | ((e6 & 3u) << 12) | ((e7 & 3u) << 14));
}

struct WalkResult {
  bool     ok = false;
  bool     fault = false;
  bool     bare = false;
  bool     guest = false;
  uint8_t  cause = 0;
  uint8_t  perms = 0;
  uint8_t  attr = 0;
  uint8_t  pbmt = 0;
  uint8_t  pg_sz = 0;
  uint8_t  va_width = 0;
  uint8_t  level = 0;
  uint64_t pa = 0;
  uint64_t tval = 0;
  uint64_t htval = 0;
  uint64_t htinst = 0;
  uint32_t pte_reads = 0;
  uint32_t pte_writes = 0;
};

struct WalkReq {
  uint64_t va = 0;
  uint8_t  kind = KIND_LOAD;
  uint8_t  priv = PRIV_U;
  uint8_t  fmt = FMT_RV;
  uint8_t  fmt_ext = FEXT_LEGACY;
  uint8_t  satp_mode = MODE_SV48;
  uint64_t satp_root_pa = 0;
  bool     v = false;
  uint8_t  hgatp_mode = MODE_BARE;
  uint64_t hgatp_root_pa = 0;
  bool     sum = false;
  bool     mxr = false;
  bool     pbmte = true;
  bool     adue = false;
  bool     vs_adue = false;
  bool     pg16k = false;
  bool     pg16k_split = false;
  bool     vs_pg16k = false;
  bool     g_pg16k = false;
  bool     x86_cr0_wp = true;
  uint8_t  arm_granule = 0;
  bool     arm_ttbr1_en = false;
  uint64_t arm_ttbr1_root_pa = 0;
  uint8_t  arm_t0sz = 16;
  uint8_t  arm_t1sz = 16;
  uint16_t mem_attr_lut = 0;
  bool     mem_attr_lut_en = false;
  uint32_t la_pwcl = 0;
  uint32_t la_pwch = 0;
};

int g_pass = 0;
int g_fail = 0;

void Check(bool cond, const std::string& msg) {
  if (cond) {
    ++g_pass;
  } else {
    ++g_fail;
    std::fprintf(stderr, "  [FAIL] %s\n", msg.c_str());
  }
}

class PtwHarness {
 public:
  Vmosaic_ptw2 dut;
  std::unordered_map<uint64_t, uint64_t> ram;

  void Reset() {
    dut.clk = 0;
    dut.rst = 1;
    dut.xl_req_valid_i = 0;
    dut.xl_va_i = 0;
    dut.xl_kind_i = 0;
    dut.xl_priv_i = 0;
    dut.xl_satp_mode_i = 0;
    dut.xl_satp_ppn_i = 0;
    dut.xl_v_i = 0;
    dut.xl_vsatp_mode_i = 0;
    dut.xl_vsatp_ppn_i = 0;
    dut.xl_hgatp_mode_i = 0;
    dut.xl_hgatp_ppn_i = 0;
    dut.xl_sum_i = 0;
    dut.xl_mxr_i = 0;
    dut.xl_vs_sum_i = 0;
    dut.xl_vs_mxr_i = 0;
    dut.xl_pbmte_i = 1;
    dut.xl_vs_pbmte_i = 1;
    dut.xl_cancel_i = 0;
    dut.xl_perm_kind_i = 3;
    dut.pg16k_en_i = 0;
    dut.pg16k_split_en_i = 0;
    dut.hs_pg16k_en_i = 0;
    dut.vs_pg16k_en_i = 0;
    dut.g_pg16k_en_i = 0;
    dut.adue_en_i = 0;
    dut.vs_adue_en_i = 0;
    dut.svvptc_en_i = 1;
    dut.sse_en_i = 0;
    dut.vs_sse_en_i = 0;
    dut.xl_ss_op_i = 0;
    dut.hptw_guest_fmt_i = 0;
    dut.hptw_fmt_ext_i = 0;
    dut.x86_cr0_wp_i = 1;
    dut.arm_granule_i = 0;
    dut.arm_ttbr1_en_i = 0;
    dut.arm_ttbr1_ppn_i = 0;
    dut.arm_t0sz_i = 16;
    dut.arm_t1sz_i = 16;
    dut.mem_attr_lut_i = 0;
    dut.mem_attr_lut_en_i = 0;
    dut.la_pwcl_i = 0;
    dut.la_pwch_i = 0;
    dut.xl_rsp_ready_i = 1;
    dut.pte_req_ready_i = 1;
    dut.pte_rsp_valid_i = 0;
    dut.pte_rsp_rdata_i = 0;
    dut.pte_rsp_fault_i = 0;
    for (int i = 0; i < 4; ++i) Tick();
    dut.rst = 0;
    Tick();
  }

  void Tick() {
    dut.clk = 0;
    dut.eval();
    dut.clk = 1;
    dut.eval();
  }

  void Write64(uint64_t pa, uint64_t val) { ram[pa & ~7ull] = val; }

  uint64_t Read64(uint64_t pa) const {
    auto it = ram.find(pa & ~7ull);
    return (it == ram.end()) ? 0ull : it->second;
  }

  WalkResult Walk(const WalkReq& req) {
    WalkResult res;
    dut.xl_v_i            = req.v ? 1 : 0;
    dut.xl_va_i           = req.va;
    dut.xl_kind_i         = req.kind;
    dut.xl_priv_i         = req.priv;
    dut.xl_satp_mode_i    = req.v ? MODE_BARE : req.satp_mode;
    dut.xl_satp_ppn_i     = req.v ? 0 : (req.satp_root_pa >> 12);
    dut.xl_vsatp_mode_i   = req.v ? req.satp_mode : MODE_BARE;
    dut.xl_vsatp_ppn_i    = req.v ? (req.satp_root_pa >> 12) : 0;
    dut.xl_hgatp_mode_i   = req.v ? req.hgatp_mode : MODE_BARE;
    dut.xl_hgatp_ppn_i    = req.v ? (req.hgatp_root_pa >> 12) : 0;
    dut.xl_sum_i          = req.sum ? 1 : 0;
    dut.xl_mxr_i          = req.mxr ? 1 : 0;
    dut.xl_vs_sum_i       = req.sum ? 1 : 0;
    dut.xl_vs_mxr_i       = req.mxr ? 1 : 0;
    dut.xl_pbmte_i        = req.pbmte ? 1 : 0;
    dut.xl_vs_pbmte_i     = req.pbmte ? 1 : 0;
    dut.pg16k_en_i        = req.pg16k ? 1 : 0;
    dut.pg16k_split_en_i  = req.pg16k_split ? 1 : 0;
    dut.hs_pg16k_en_i     = req.pg16k ? 1 : 0;
    dut.vs_pg16k_en_i     = req.vs_pg16k ? 1 : 0;
    dut.g_pg16k_en_i      = req.g_pg16k ? 1 : 0;
    dut.adue_en_i         = req.adue ? 1 : 0;
    dut.vs_adue_en_i      = req.vs_adue ? 1 : 0;
    dut.hptw_guest_fmt_i  = req.fmt;
    dut.hptw_fmt_ext_i    = req.fmt_ext;
    dut.x86_cr0_wp_i      = req.x86_cr0_wp ? 1 : 0;
    dut.arm_granule_i     = req.arm_granule;
    dut.arm_ttbr1_en_i    = req.arm_ttbr1_en ? 1 : 0;
    dut.arm_ttbr1_ppn_i   = req.arm_ttbr1_root_pa >> 12;
    dut.arm_t0sz_i        = req.arm_t0sz;
    dut.arm_t1sz_i        = req.arm_t1sz;
    dut.mem_attr_lut_i    = req.mem_attr_lut;
    dut.mem_attr_lut_en_i = req.mem_attr_lut_en ? 1 : 0;
    dut.la_pwcl_i         = req.la_pwcl;
    dut.la_pwch_i         = req.la_pwch;
    dut.xl_rsp_ready_i    = 1;
    dut.pte_req_ready_i   = 1;
    dut.pte_rsp_valid_i   = 0;
    dut.pte_rsp_rdata_i   = 0;
    dut.pte_rsp_fault_i   = 0;

    dut.xl_req_valid_i = 1;
    bool accepted = false;
    bool rsp_pending = false;
    uint64_t rsp_data = 0;

    for (int cyc = 0; cyc < 400; ++cyc) {
      dut.pte_rsp_valid_i = rsp_pending ? 1 : 0;
      dut.pte_rsp_rdata_i = rsp_data;
      dut.pte_rsp_fault_i = 0;

      dut.clk = 0;
      dut.eval();

      if (dut.xl_req_valid_i && dut.xl_req_ready_o) accepted = true;

      bool fire_pte = (dut.pte_req_valid_o && dut.pte_req_ready_i);
      uint64_t next_data = 0;
      if (fire_pte) {
        if (dut.pte_req_we_o) {
          ++res.pte_writes;
          Write64(dut.pte_req_addr_o, dut.pte_req_wdata_o);
        } else {
          ++res.pte_reads;
        }
        next_data = Read64(dut.pte_req_addr_o);
      }

      if (dut.xl_rsp_valid_o) {
        res.ok       = true;
        res.fault    = dut.xl_fault_o != 0;
        res.bare     = dut.xl_bare_o != 0;
        res.guest    = dut.xl_guest_o != 0;
        res.cause    = static_cast<uint8_t>(dut.xl_cause_o);
        res.perms    = static_cast<uint8_t>(dut.xl_perms_o);
        res.attr     = static_cast<uint8_t>(dut.xl_attr_o);
        res.pbmt     = static_cast<uint8_t>(dut.xl_pbmt_o);
        res.pg_sz    = static_cast<uint8_t>(dut.xl_pg_sz_o);
        res.va_width = static_cast<uint8_t>(dut.xl_va_width_o);
        res.level    = static_cast<uint8_t>(dut.xl_level_o);
        res.pa       = dut.xl_pa_o;
        res.tval     = dut.xl_tval_o;
        res.htval    = dut.xl_htval_o;
        res.htinst   = dut.xl_htinst_o;
        dut.clk = 1;
        dut.eval();
        dut.xl_req_valid_i = 0;
        dut.pte_rsp_valid_i = 0;
        Tick();
        return res;
      }

      dut.clk = 1;
      dut.eval();

      if (accepted) dut.xl_req_valid_i = 0;
      rsp_pending = fire_pte;
      rsp_data = next_data;
    }
    std::fprintf(stderr, "  [TIMEOUT] va=0x%llx fmt=%u fext=%u\n",
                 static_cast<unsigned long long>(req.va), req.fmt, req.fmt_ext);
    return res;
  }
};

// ============================================================================
// G-stage Sv48x4 helpers (both 4K and PG16K)
// ============================================================================
void MapGStageSv48_4K(PtwHarness& h, uint64_t g_l3, uint64_t g_l2, uint64_t g_l1, uint64_t g_l0,
                      uint64_t gpa, uint64_t hpa, uint64_t flags) {
  uint64_t vpn3 = (gpa >> 39) & 0x7FFull;
  uint64_t vpn2 = (gpa >> 30) & 0x1FFull;
  uint64_t vpn1 = (gpa >> 21) & 0x1FFull;
  uint64_t vpn0 = (gpa >> 12) & 0x1FFull;
  h.Write64(g_l3 + vpn3 * 8, MakeRvPte(g_l2, RV_V));
  h.Write64(g_l2 + vpn2 * 8, MakeRvPte(g_l1, RV_V));
  h.Write64(g_l1 + vpn1 * 8, MakeRvPte(g_l0, RV_V));
  h.Write64(g_l0 + vpn0 * 8, MakeRvPte(hpa, flags));
}

void MapGStageSv48_2M(PtwHarness& h, uint64_t g_l3, uint64_t g_l2, uint64_t g_l1,
                      uint64_t gpa_2m, uint64_t hpa_2m, uint64_t flags) {
  uint64_t vpn3 = (gpa_2m >> 39) & 0x7FFull;
  uint64_t vpn2 = (gpa_2m >> 30) & 0x1FFull;
  uint64_t vpn1 = (gpa_2m >> 21) & 0x1FFull;
  h.Write64(g_l3 + vpn3 * 8, MakeRvPte(g_l2, RV_V));
  h.Write64(g_l2 + vpn2 * 8, MakeRvPte(g_l1, RV_V));
  h.Write64(g_l1 + vpn1 * 8, MakeRvPte(hpa_2m, flags));
}

void MapGStageSv48_1G(PtwHarness& h, uint64_t g_l3, uint64_t g_l2,
                      uint64_t gpa_1g, uint64_t hpa_1g, uint64_t flags) {
  uint64_t vpn3 = (gpa_1g >> 39) & 0x7FFull;
  uint64_t vpn2 = (gpa_1g >> 30) & 0x1FFull;
  h.Write64(g_l3 + vpn3 * 8, MakeRvPte(g_l2, RV_V));
  h.Write64(g_l2 + vpn2 * 8, MakeRvPte(hpa_1g, flags));
}

void MapGStageSv48_PG16K(PtwHarness& h, uint64_t g_l3, uint64_t g_l2, uint64_t g_l1, uint64_t g_l0,
                         uint64_t gpa_16k, uint64_t hpa_16k, uint64_t flags) {
  uint64_t vpn3 = (gpa_16k >> 47) & 0x7ull;
  uint64_t vpn2 = (gpa_16k >> 36) & 0x7FFull;
  uint64_t vpn1 = (gpa_16k >> 25) & 0x7FFull;
  uint64_t vpn0 = (gpa_16k >> 14) & 0x7FFull;
  h.Write64(g_l3 + vpn3 * 8, MakeRvPte(g_l2, RV_V));
  h.Write64(g_l2 + vpn2 * 8, MakeRvPte(g_l1, RV_V));
  h.Write64(g_l1 + vpn1 * 8, MakeRvPte(g_l0, RV_V));
  h.Write64(g_l0 + vpn0 * 8, MakeRvPte(hpa_16k, flags));
}

// ============================================================================
// Suite 1: RISC-V Sv57 (5-level 4K/2M/1G/512G + Svnapot + Svadu + Non-Canon)
// ============================================================================
void RunRvSv57Suite(PtwHarness& h) {
  h.ram.clear();
  const uint64_t l4 = 0x100000ull;
  const uint64_t l3 = 0x101000ull;
  const uint64_t l2 = 0x102000ull;
  const uint64_t l1 = 0x103000ull;
  const uint64_t l0 = 0x104000ull;

  // Positive canonical 57-bit VA: vpn4=1, vpn3=2, vpn2=3, vpn1=4, vpn0=5
  h.Write64(l4 + 1 * 8, MakeRvPte(l3, RV_V));
  h.Write64(l3 + 2 * 8, MakeRvPte(l2, RV_V));
  h.Write64(l2 + 3 * 8, MakeRvPte(l1, RV_V));
  h.Write64(l1 + 4 * 8, MakeRvPte(l0, RV_V));
  // 4K leaf at vpn0=5 (A=0, D=0 -> test Svade and Svadu!)
  h.Write64(l0 + 5 * 8, MakeRvPte(0x80205000ull, RV_V | RV_R | RV_W | RV_X | RV_U | RV_PBMT_IO));
  // Svnapot 64K leaf at vpn0=19 (ppn[3:0]=4'b1000)
  h.Write64(l0 + 19 * 8, MakeRvPte(0x80308000ull, RV_V | RV_R | RV_U | RV_A | RV_NAPOT));
  // 2M superpage at l1[5]
  h.Write64(l1 + 5 * 8, MakeRvPte(0x90400000ull, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D));
  // 1G superpage at l2[4]
  h.Write64(l2 + 4 * 8, MakeRvPte(0xC0000000ull, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D));
  // 512G superpage at l3[3] (aligned to 512G = 0x0080_0000_0000)
  h.Write64(l3 + 3 * 8, MakeRvPte(0x010000000000ull, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D));
  // Misaligned 512G superpage at l3[4] (bit 30 set!)
  h.Write64(l3 + 4 * 8, MakeRvPte(0x010040000000ull, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D));

  // Negative canonical 57-bit kernel VA: vpn4=511 (0xFFFE_...)
  const uint64_t l3_hi = 0x105000ull;
  h.Write64(l4 + 511 * 8, MakeRvPte(l3_hi, RV_V));
  h.Write64(l3_hi + 510 * 8, MakeRvPte(0x018000000000ull, RV_V | RV_R | RV_W | RV_A | RV_D));

  WalkReq r;
  r.fmt = FMT_RV; r.satp_mode = MODE_SV57; r.satp_root_pa = l4; r.priv = PRIV_U;

  const uint64_t va4k = (1ull << 48) | (2ull << 39) | (3ull << 30) | (4ull << 21) | (5ull << 12) | 0x345ull;
  // Svade A=0 fault
  r.va = va4k; r.kind = KIND_LOAD; r.adue = false;
  auto res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13 && res.pte_writes == 0 && res.pte_reads == 5,
        "RV Sv57 5-level Svade A=0 faults with 5 reads and 0 writes");

  // Svadu store atomically sets A=1 & D=1 on 5-level 4K leaf + PBMT_IO
  r.kind = KIND_STORE; r.adue = true;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x80205345ull && res.pg_sz == PGSZ_4K &&
        res.va_width == VAW_57B && res.pbmt == 2 && res.pte_writes == 1 &&
        (h.Read64(l0 + 5 * 8) & (RV_A | RV_D)) == (RV_A | RV_D),
        "RV Sv57 5-level 4K Svadu store + PBMT_IO + pg_sz=4K + va_width=57b");

  // Svnapot 64K leaf
  r.va = (1ull << 48) | (2ull << 39) | (3ull << 30) | (4ull << 21) | (19ull << 12) | 0x222ull;
  r.kind = KIND_LOAD; r.adue = false;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x80303222ull && res.pg_sz == PGSZ_64K && res.va_width == VAW_57B,
        "RV Sv57 Svnapot 64K -> pg_sz=64K");

  // 2M superpage
  r.va = (1ull << 48) | (2ull << 39) | (3ull << 30) | (5ull << 21) | 0x1ABCDEull;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == (0x90400000ull | 0x1ABCDEull) &&
        res.pg_sz == PGSZ_2M && res.pte_reads == 4,
        "RV Sv57 2M superpage (4 reads, pg_sz=2M)");

  // 1G superpage
  r.va = (1ull << 48) | (2ull << 39) | (4ull << 30) | 0x12345678ull;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0xD2345678ull && res.pg_sz == PGSZ_1G && res.pte_reads == 3,
        "RV Sv57 1G superpage (3 reads, pg_sz=1G)");

  // 512G superpage (aligned & misaligned)
  r.va = (1ull << 48) | (3ull << 39) | 0x0012345678ull;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x010012345678ull && res.pg_sz == PGSZ_512G && res.pte_reads == 2,
        "RV Sv57 512G superpage (2 reads, pg_sz=512G)");

  r.va = (1ull << 48) | (4ull << 39) | 0x100ull;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13, "RV Sv57 misaligned 512G superpage faults");

  // Negative canonical 57-bit VA (S-mode)
  r.priv = PRIV_S;
  r.va = 0xFFFF000000000000ull | (510ull << 39) | 0x0000005678ull;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x018000005678ull && res.pg_sz == PGSZ_512G,
        "RV Sv57 negative canonical 57-bit VA 512G kernel page");

  // Non-canonical 57-bit VAs -> 0 PTE reads!
  const uint64_t bad_vas[] = {
      0x0100000000000000ull, // bit 56=1, bits [63:57]=0
      0x0200000000000000ull, // bit 56=0, bit 57=1
      0xFE00000000000000ull, // bit 56=0, bits [63:57]=0x7F
      0xFD00000000000000ull  // bit 56=1, bit 57=0
  };
  for (uint64_t bva : bad_vas) {
    r.va = bva; r.kind = KIND_LOAD;
    res = h.Walk(r);
    Check(res.ok && res.fault && res.cause == 13 && res.pte_reads == 0,
          "RV Sv57 non-canonical VA rejected with 0 PTE reads");
  }
}

// ============================================================================
// Suite 2: x86-64 PML5 (5-level 57b + CR0.WP + PAT bit7/bit12 + 5-lvl Svadu)
// ============================================================================
void RunX64Pml5Suite(PtwHarness& h) {
  h.ram.clear();
  const uint64_t pml5 = 0x200000ull;
  const uint64_t pml4 = 0x201000ull;
  const uint64_t pdpt = 0x202000ull;
  const uint64_t pd   = 0x203000ull;
  const uint64_t pt   = 0x204000ull;

  // All non-leafs start with A=0 to verify 5-level deferred atomic A updates!
  h.Write64(pml5 + 1 * 8, MakeX86Entry(pml4, X86_P | X86_RW | X86_US));
  h.Write64(pml4 + 2 * 8, MakeX86Entry(pdpt, X86_P | X86_RW | X86_US));
  h.Write64(pdpt + 3 * 8, MakeX86Entry(pd,   X86_P | X86_RW | X86_US));
  h.Write64(pd   + 4 * 8, MakeX86Entry(pt,   X86_P | X86_RW | X86_US));

  // PAT LUT:
  //   0: PMA(0), 1: NC(1), 2: IO(2), 3: RSVD(3->sanitized 0),
  //   4: NC(1),  5: IO(2), 6: PMA(0), 7: IO(2)
  const uint16_t pat_lut = MakeAttrLut(0, 1, 2, 3, 1, 2, 0, 2);

  // PT[0]: 4K RW US, A=0, D=0, PAT(bit7)=1, PCD=0, PWT=1 -> idx=5 -> IO(2)!
  h.Write64(pt + 0 * 8, MakeX86Entry(0x60010000ull, X86_P | X86_RW | X86_US | X86_PAT_4K | X86_PWT));
  // PT[1]: 4K RO (RW=0!), US=0 (supervisor), A=1, D=0 -> test CR0.WP=1 vs CR0.WP=0!
  h.Write64(pt + 1 * 8, MakeX86Entry(0x60011000ull, X86_P | X86_A));
  // PT[2]: 4K RO (RW=0), US=1 (user), A=1, D=1 -> U-mode store MUST fault even when CR0.WP=0!
  h.Write64(pt + 2 * 8, MakeX86Entry(0x60012000ull, X86_P | X86_US | X86_A | X86_D));
  // PT[3]: 4K LUT entry 3 (raw 2'b11 -> sanitized to 2'b00 PMA): PAT=0, PCD=1, PWT=1
  h.Write64(pt + 3 * 8, MakeX86Entry(0x60013000ull, X86_P | X86_RW | X86_US | X86_A | X86_PCD | X86_PWT));

  // PD[5]: 2M PS=1, PAT(bit12)=1, PCD=0, PWT=0 -> idx=4 -> NC(1)! Verify bit12 NOT misaligned & NOT in PA!
  h.Write64(pd + 5 * 8, MakeX86Entry(0x70200000ull, X86_P | X86_RW | X86_US | X86_A | X86_D | X86_PS | X86_PAT_PS));
  // PD[6]: Misaligned 2M PS=1 (bit 13 = 0x2000 set!)
  h.Write64(pd + 6 * 8, MakeX86Entry(0x70202000ull, X86_P | X86_RW | X86_US | X86_A | X86_D | X86_PS));
  // PDPT[4]: 1G PS=1, PAT(bit12)=1, PCD=1, PWT=1 -> idx=7 -> IO(2)!
  h.Write64(pdpt + 4 * 8, MakeX86Entry(0x80000000ull, X86_P | X86_RW | X86_US | X86_A | X86_D | X86_PS | X86_PAT_PS | X86_PCD | X86_PWT));
  // Reserved PML5E PS=1 at pml5[2]
  h.Write64(pml5 + 2 * 8, MakeX86Entry(0x80000000ull, X86_P | X86_RW | X86_US | X86_PS));

  const uint64_t base = (1ull << 48) | (2ull << 39) | (3ull << 30) | (4ull << 21);
  WalkReq r;
  r.fmt_ext = FEXT_PML5; r.satp_mode = MODE_SV57; r.satp_root_pa = pml5;
  r.mem_attr_lut = pat_lut; r.mem_attr_lut_en = true; r.priv = PRIV_U; r.adue = true;

  // 1. 5-level load on PT[0] sets A=1 on ALL 5 levels (4 non-leafs + 1 leaf = 5 writes!), PAT bit 7 -> IO(2)
  r.va = base | (0ull << 12) | 0x456ull; r.kind = KIND_LOAD;
  auto res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x60010456ull && res.pg_sz == PGSZ_4K &&
        res.va_width == VAW_57B && res.pbmt == 2 && res.pte_writes == 5 &&
        (h.Read64(pml5 + 1 * 8) & X86_A) && (h.Read64(pml4 + 2 * 8) & X86_A) &&
        (h.Read64(pdpt + 3 * 8) & X86_A) && (h.Read64(pd + 4 * 8) & X86_A) &&
        (h.Read64(pt + 0 * 8) & (X86_A | X86_D)) == X86_A,
        "x86-64 PML5 5-level load sets A on all 5 levels + PAT(bit7)->IO(2)");

  // 2. Store on PT[0] sets D=1 in 1 CAS write
  r.kind = KIND_STORE;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pte_writes == 1 &&
        (h.Read64(pt + 0 * 8) & (X86_A | X86_D)) == (X86_A | X86_D),
        "x86-64 PML5 store sets leaf D=1 in 1 CAS write");

  // 3. LUT entry 3 (raw 2'b11) sanitized to PMA(0)
  r.va = base | (3ull << 12) | 0x010ull; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pbmt == 0, "x86-64 PML5 PAT LUT 2'b11 sanitized to PMA(0)");

  // 4. CR0.WP=1 vs CR0.WP=0 on supervisor RO page PT[1]
  r.va = base | (1ull << 12) | 0x111ull; r.priv = PRIV_S; r.kind = KIND_STORE; r.x86_cr0_wp = true;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 15 && res.pte_writes == 0 &&
        (h.Read64(pt + 1 * 8) & X86_D) == 0,
        "x86-64 PML5 CR0.WP=1 blocks S-mode store to RO page (0 writes)");

  r.x86_cr0_wp = false;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x60011111ull && res.pte_writes == 1 &&
        (h.Read64(pt + 1 * 8) & X86_D) == X86_D,
        "x86-64 PML5 CR0.WP=0 allows S-mode store to RO page + sets D=1");

  // U-mode store to RO page PT[2] MUST STILL FAULT when CR0.WP=0!
  r.va = base | (2ull << 12) | 0x222ull; r.priv = PRIV_U; r.kind = KIND_STORE; r.x86_cr0_wp = false;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 15,
        "x86-64 PML5 CR0.WP=0 still denies U-mode store to RO page");
  r.x86_cr0_wp = true;

  // 5. 2M PS leaf with PAT bit 12 = 1 -> NC(1), bit 12 NOT in PA!
  r.va = (1ull << 48) | (2ull << 39) | (3ull << 30) | (5ull << 21) | 0x00000555ull;
  r.priv = PRIV_U; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x70200555ull && res.pg_sz == PGSZ_2M && res.pbmt == 1,
        "x86-64 PML5 2M PS leaf PAT(bit12)->NC(1), no false misalignment, bit12 excluded from PA");

  // Misaligned 2M PS leaf (bit 13 set) faults!
  r.va = (1ull << 48) | (2ull << 39) | (3ull << 30) | (6ull << 21) | 0x100ull;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13, "x86-64 PML5 misaligned 2M PS (bit13=1) faults");

  // 6. 1G PS leaf with PAT bit 12 = 1 -> IO(2), bit 12 NOT in PA!
  r.va = (1ull << 48) | (2ull << 39) | (4ull << 30) | 0x00000777ull;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x80000777ull && res.pg_sz == PGSZ_1G && res.pbmt == 2,
        "x86-64 PML5 1G PS leaf PAT(bit12)->IO(2), bit12 excluded from PA");

  // 7. Reserved PML5E PS=1 & non-canonical 57b VA
  r.va = (2ull << 48) | 0x100ull;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13, "x86-64 PML5E PS=1 reserved faults");

  r.va = 0x0100000000001000ull;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13 && res.pte_reads == 0,
        "x86-64 PML5 non-canonical 57b VA faults with 0 PTE reads");
}

// ============================================================================
// Suite 3: x86-32 PAE32 (3-level 2+9+9, 32-bit unsigned, PDPT rules, PAT, WP)
// ============================================================================
void RunX86Pae32Suite(PtwHarness& h) {
  h.ram.clear();
  const uint64_t pdpt = 0x300000ull;
  const uint64_t pd0  = 0x301000ull;
  const uint64_t pd3  = 0x302000ull;
  const uint64_t pt0  = 0x303000ull;

  // PDPT entries have ONLY P=1 (RW=0, US=0, A=0, NX=0 per Intel SDM Table 4-8!)
  h.Write64(pdpt + 0 * 8, MakeX86Entry(pd0, X86_P));
  h.Write64(pdpt + 1 * 8, MakeX86Entry(0x80000000ull, X86_P | X86_PS)); // Reserved PS=1 on PDPT!
  h.Write64(pdpt + 3 * 8, MakeX86Entry(pd3, X86_P)); // VA[31:30] == 3 (0xC000_0000..0xFFFF_FFFF)

  // PD0[2] -> PT0 (A=1 already so we test exact 1 leaf CAS write and 0 PDPT writes!)
  h.Write64(pd0 + 2 * 8, MakeX86Entry(pt0, X86_P | X86_RW | X86_US | X86_A));
  // PT0[5]: 4K U-RWX, A=0, D=0, PAT(bit7)=1 -> idx=4 -> NC(1)
  h.Write64(pt0 + 5 * 8, MakeX86Entry(0x40050000ull, X86_P | X86_RW | X86_US | X86_PAT_4K));
  // PT0[6]: 4K S-RO (RW=0, US=0), A=1, D=1 -> test CR0.WP
  h.Write64(pt0 + 6 * 8, MakeX86Entry(0x40060000ull, X86_P | X86_A | X86_D));
  // PT0[7]: 4K NX=1
  h.Write64(pt0 + 7 * 8, MakeX86Entry(0x40070000ull, X86_P | X86_RW | X86_US | X86_A | X86_NX));

  // PD3[10]: 2M superpage at VA = 0xC000_0000 | (10 << 21), PAT(bit12)=1, PWT=1 -> idx=5 -> IO(2)!
  h.Write64(pd3 + 10 * 8, MakeX86Entry(0x50600000ull, X86_P | X86_RW | X86_US | X86_PS | X86_PAT_PS | X86_PWT));

  const uint16_t pat_lut = MakeAttrLut(0, 0, 1, 2, 1, 2, 0, 0);
  WalkReq r;
  r.fmt_ext = FEXT_PAE32; r.satp_mode = MODE_SV39; r.satp_root_pa = pdpt;
  r.mem_attr_lut = pat_lut; r.mem_attr_lut_en = true; r.priv = PRIV_U; r.adue = true;

  // 1. 4K U-mode store: PDPT[0] had RW=0,US=0,A=0 -> MUST succeed & NEVER write PDPT[0]!
  r.va = (0ull << 30) | (2ull << 21) | (5ull << 12) | 0x789ull;
  r.kind = KIND_STORE;
  auto res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x40050789ull && res.pg_sz == PGSZ_4K &&
        res.va_width == VAW_32B_U && res.pbmt == 1 && res.pte_writes == 1 &&
        (h.Read64(pdpt + 0 * 8) & (X86_A | X86_D)) == 0 &&
        (h.Read64(pt0 + 5 * 8) & (X86_A | X86_D)) == (X86_A | X86_D),
        "PAE32 4K U-store succeeds despite PDPT RW/US=0, sets leaf A/D, NEVER writes PDPT");

  // 2. 2M superpage at VA[31]=1 (0xC1400ABC unsigned 32-bit!) + atomic A/D + PAT(bit12)->IO(2)
  r.va = 0xC0000000ull | (10ull << 21) | 0x00100ABCull;
  r.kind = KIND_STORE;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x50700ABCull && res.pg_sz == PGSZ_2M &&
        res.va_width == VAW_32B_U && res.pbmt == 2 && res.pte_writes == 1 &&
        (h.Read64(pdpt + 3 * 8) & X86_A) == 0 &&
        (h.Read64(pd3 + 10 * 8) & (X86_A | X86_D)) == (X86_A | X86_D),
        "PAE32 2M unsigned VA>=0xC0000000 + PAT(bit12)->IO(2) + PDPT untouched");

  // 3. Upper 32 bits nonzero -> immediate page fault with 0 PTE reads!
  const uint64_t bad_pae_vas[] = {
      0x0000000100405000ull,
      0xFFFFFFFFC1400000ull,
      0x8000000000405000ull
  };
  for (uint64_t bva : bad_pae_vas) {
    r.va = bva; r.kind = KIND_LOAD;
    res = h.Walk(r);
    Check(res.ok && res.fault && res.cause == 13 && res.pte_reads == 0,
          "PAE32 VA[63:32]!=0 faults with 0 PTE reads");
  }

  // 4. PDPT PS=1 reserved fault, NX fault, CR0.WP=1 vs CR0.WP=0
  r.va = (1ull << 30) | 0x100ull; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13, "PAE32 PDPT PS=1 faults");

  r.va = (2ull << 21) | (7ull << 12) | 0x004ull; r.kind = KIND_FETCH;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 12, "PAE32 NX=1 blocks fetch");

  r.va = (2ull << 21) | (6ull << 12) | 0x008ull; r.priv = PRIV_S; r.kind = KIND_STORE; r.x86_cr0_wp = true;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 15, "PAE32 CR0.WP=1 blocks S-mode RO store");

  r.x86_cr0_wp = false;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x40060008ull, "PAE32 CR0.WP=0 allows S-mode RO store");
}

// ============================================================================
// Suite 4: ARMv8-A 16K & 64K Granules + TTBR0/TTBR1 Split + T0SZ/T1SZ + MAIR
// ============================================================================
void RunArmv8ExtendedSuite(PtwHarness& h) {
  h.ram.clear();
  const uint16_t mair_lut = MakeAttrLut(0, 2, 1, 0, 2, 1, 3, 2);

  // ---- Part A: ARMv8 16K granule (32M L2 block + 16K L3 page + AF/DBM) ----
  const uint64_t a16_l0 = 0x400000ull;
  const uint64_t a16_l1 = 0x404000ull;
  const uint64_t a16_l2 = 0x408000ull;
  const uint64_t a16_l3 = 0x40C000ull;
  h.Write64(a16_l0 + 0 * 8, MakeArmTable(a16_l1));
  h.Write64(a16_l1 + 2 * 8, MakeArmTable(a16_l2));
  h.Write64(a16_l2 + 3 * 8, MakeArmTable(a16_l3));
  // L3[5]: 16K page, AP=11 (RO), AF=0, DBM=1, AttrIndx=4 -> IO(2)
  h.Write64(a16_l3 + 5 * 8, MakeArmLeaf(0x50014000ull, false, ARM_AP_USRO, 4, ARM_DBM));
  // L3[6]: misaligned 16K page (bit 12 set!)
  h.Write64(a16_l3 + 6 * 8, MakeArmLeaf(0x50015000ull, false, ARM_AP_USRW, 0, ARM_AF));
  // L2[4]: 32M block (aligned to 32M = 0x0200_0000), AttrIndx=5 -> NC(1)
  h.Write64(a16_l2 + 4 * 8, MakeArmLeaf(0x62000000ull, true, ARM_AP_USRW, 5, ARM_AF));
  // L2[5]: misaligned 32M block (bit 14 set!)
  h.Write64(a16_l2 + 5 * 8, MakeArmLeaf(0x62004000ull, true, ARM_AP_USRW, 0, ARM_AF));
  // L1[3]: invalid L1 block in 16K granule
  h.Write64(a16_l1 + 3 * 8, MakeArmLeaf(0x80000000ull, true, ARM_AP_USRW, 0, ARM_AF));

  WalkReq r;
  r.fmt_ext = FEXT_ARMV8; r.satp_mode = MODE_SV48; r.satp_root_pa = a16_l0;
  r.arm_granule = 1; r.mem_attr_lut = mair_lut; r.mem_attr_lut_en = true; r.priv = PRIV_U; r.adue = true;

  r.va = (2ull << 36) | (3ull << 25) | (5ull << 14) | 0x3ABCull; r.kind = KIND_STORE;
  auto res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x50017ABCull && res.pg_sz == PGSZ_16K &&
        res.pbmt == 2 && res.pte_writes == 1 &&
        (h.Read64(a16_l3 + 5 * 8) & ARM_AF) && (((h.Read64(a16_l3 + 5 * 8) >> 7) & 1) == 0),
        "ARMv8 16K leaf store promotes AF+DBM + MAIR[4]->IO(2) + pg_sz=16K");

  r.va = (2ull << 36) | (3ull << 25) | (6ull << 14) | 0x100ull; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13, "ARMv8 16K misaligned page faults");

  r.va = (2ull << 36) | (4ull << 25) | 0x01234567ull; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x63234567ull && res.pg_sz == PGSZ_32M && res.pbmt == 1,
        "ARMv8 16K 32M L2 block + MAIR[5]->NC(1) + pg_sz=32M");

  r.va = (2ull << 36) | (5ull << 25) | 0x100ull;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13, "ARMv8 16K misaligned 32M block faults");

  r.va = (3ull << 36) | 0x100ull;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13, "ARMv8 16K L1 block reserved faults");

  // ---- Part B: ARMv8 64K granule (512M L2 block + 64K L3 page + 3 levels) ----
  const uint64_t a64_l1 = 0x500000ull;
  const uint64_t a64_l2 = 0x510000ull;
  const uint64_t a64_l3 = 0x520000ull;
  h.Write64(a64_l1 + 1 * 8, MakeArmTable(a64_l2));
  h.Write64(a64_l2 + 2 * 8, MakeArmTable(a64_l3));
  // L3[7]: 64K page, AttrIndx=6 (LUT raw 2'b11 -> sanitized 00 PMA), DBM=1
  h.Write64(a64_l3 + 7 * 8, MakeArmLeaf(0x70080000ull, false, ARM_AP_USRO, 6, ARM_AF | ARM_DBM));
  // L2[3]: 512M block (aligned to 512M = 0x2000_0000), AttrIndx=1 -> IO(2)
  h.Write64(a64_l2 + 3 * 8, MakeArmLeaf(0xA0000000ull, true, ARM_AP_USRW, 1, ARM_AF));
  // L2[4]: misaligned 512M block (bit 16 set!)
  h.Write64(a64_l2 + 4 * 8, MakeArmLeaf(0xA0010000ull, true, ARM_AP_USRW, 0, ARM_AF));

  r.satp_root_pa = a64_l1; r.arm_granule = 2;
  r.va = (1ull << 42) | (2ull << 29) | (7ull << 16) | 0xF123ull; r.kind = KIND_STORE;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x7008F123ull && res.pg_sz == PGSZ_64K &&
        res.pbmt == 0 && res.pte_reads == 4 && res.pte_writes == 1,
        "ARMv8 64K 3-level leaf store + DBM + sanitized MAIR[6]->PMA + pg_sz=64K");

  r.va = (1ull << 42) | (3ull << 29) | 0x12345678ull; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0xB2345678ull && res.pg_sz == PGSZ_512M &&
        res.pbmt == 2 && res.pte_reads == 2,
        "ARMv8 64K 512M L2 block (2 reads, pg_sz=512M, MAIR[1]->IO)");

  r.va = (1ull << 42) | (4ull << 29) | 0x100ull;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13, "ARMv8 64K misaligned 512M block faults");

  // Reserved arm_granule = 3 faults with 0 PTE reads!
  r.arm_granule = 3; r.va = 0x1000ull;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13 && res.pte_reads == 0,
        "ARMv8 reserved granule=3 faults with 0 PTE reads");

  // ---- Part C: TTBR0 / TTBR1 split + asymmetric T0SZ=25 (39b) / T1SZ=16 (48b) ----
  const uint64_t ttbr0_l1 = 0x600000ull; // 3-level root for T0SZ=25 (39b)
  const uint64_t ttbr0_l2 = 0x601000ull;
  const uint64_t ttbr0_l3 = 0x602000ull;
  h.Write64(ttbr0_l1 + 1 * 8, MakeArmTable(ttbr0_l2));
  h.Write64(ttbr0_l2 + 2 * 8, MakeArmTable(ttbr0_l3));
  h.Write64(ttbr0_l3 + 3 * 8, MakeArmLeaf(0x11110000ull, false, ARM_AP_USRW, 0, ARM_AF));

  const uint64_t ttbr1_l0 = 0x610000ull; // 4-level root for T1SZ=16 (48b)
  const uint64_t ttbr1_l1 = 0x611000ull;
  const uint64_t ttbr1_l2 = 0x612000ull;
  const uint64_t ttbr1_l3 = 0x613000ull;
  h.Write64(ttbr1_l0 + 511 * 8, MakeArmTable(ttbr1_l1));
  h.Write64(ttbr1_l1 + 1 * 8,   MakeArmTable(ttbr1_l2));
  h.Write64(ttbr1_l2 + 2 * 8,   MakeArmTable(ttbr1_l3));
  h.Write64(ttbr1_l3 + 3 * 8,   MakeArmLeaf(0x22220000ull, false, ARM_AP_SRW, 0, ARM_AF));

  WalkReq tr;
  tr.fmt_ext = FEXT_ARMV8; tr.satp_mode = MODE_SV48; tr.arm_granule = 0;
  tr.arm_ttbr1_en = true;
  tr.satp_root_pa = ttbr0_l1; tr.arm_t0sz = 25; // 39-bit TTBR0
  tr.arm_ttbr1_root_pa = ttbr1_l0; tr.arm_t1sz = 16; // 48-bit TTBR1

  // Valid TTBR0 VA (va[63:39]==0): walks 3-level TTBR0!
  tr.va = (1ull << 30) | (2ull << 21) | (3ull << 12) | 0x111ull;
  tr.priv = PRIV_U; tr.kind = KIND_LOAD;
  res = h.Walk(tr);
  Check(res.ok && !res.fault && res.pa == 0x11110111ull && res.pte_reads == 3 && res.va_width == VAW_39B,
        "ARMv8 TTBR0 split (T0SZ=25 -> 3-level 39b walk)");

  // Out-of-range TTBR0 VA (bit 39 set!) -> 0 PTE reads!
  tr.va = (1ull << 39) | 0x100ull;
  res = h.Walk(tr);
  Check(res.ok && res.fault && res.cause == 13 && res.pte_reads == 0,
        "ARMv8 TTBR0 out-of-range (bit 39=1 for T0SZ=25) faults with 0 PTE reads");

  // Valid TTBR1 VA (va[63:48]==0xFFFF): walks 4-level TTBR1!
  tr.va = 0xFFFF000000000000ull | (511ull << 39) | (1ull << 30) | (2ull << 21) | (3ull << 12) | 0x222ull;
  tr.priv = PRIV_S; tr.kind = KIND_LOAD;
  res = h.Walk(tr);
  Check(res.ok && !res.fault && res.pa == 0x22220222ull && res.pte_reads == 4 && res.va_width == VAW_48B,
        "ARMv8 TTBR1 split (T1SZ=16 -> 4-level 48b walk to TTBR1 root)");

  // Out-of-range TTBR1 VA (bit 48 clear while bit 63=1!) -> 0 PTE reads!
  tr.va = 0xFFFE000000001000ull;
  res = h.Walk(tr);
  Check(res.ok && res.fault && res.cause == 13 && res.pte_reads == 0,
        "ARMv8 TTBR1 out-of-range (bit 48=0 for T1SZ=16) faults with 0 PTE reads");

  // Invalid T0SZ (<16 or >39) -> 0 PTE reads!
  tr.arm_t0sz = 12; tr.va = 0x1000ull;
  res = h.Walk(tr);
  Check(res.ok && res.fault && res.cause == 13 && res.pte_reads == 0,
        "ARMv8 invalid T0SZ=12 faults with 0 PTE reads");
}

// ============================================================================
// Suite 5: LoongArch64 Variable-Radix (PWCL / PWCH: 3-lvl 4K, 4-lvl 4K, 16K)
// ============================================================================
void RunLoongArch64Suite(PtwHarness& h) {
  h.ram.clear();

  // ---- Part A: 3-level 4K (PT=12/9, Dir1=21/9, Dir2=30/9 -> 39b VA) ----
  const uint32_t pwcl_3l_4k = MakePwcl(12, 9, 21, 9, 30, 9);
  const uint32_t pwch_3l_4k = MakePwch(0, 0, 0, 0);

  const uint64_t la_d2 = 0x700000ull;
  const uint64_t la_d1 = 0x701000ull;
  const uint64_t la_pt = 0x702000ull;
  h.Write64(la_d2 + 1 * 8, MakeLaDir(la_d1));
  h.Write64(la_d1 + 2 * 8, MakeLaDir(la_pt));
  // PT[0]: U-RWX (PLV=3, RPLV=0), V=1, P=1, W=1, D=0, MAT=CC(1->PMA)
  h.Write64(la_pt + 0 * 8, MakeLaLeaf(0x81000000ull, LA_V | LA_P | LA_W | LA_PLV3 | LA_MAT_CC | LA_G_4K));
  // PT[1]: U-only via RPLV=1 (PLV=3, RPLV=1), MAT=IO(0->IO)
  h.Write64(la_pt + 1 * 8, MakeLaLeaf(0x81001000ull, LA_V | LA_P | LA_D | LA_W | LA_PLV3 | LA_RPLV | LA_MAT_IO));
  // PT[2]: NR=1 (non-readable), W=1, D=1, MAT=NC(2->NC)
  h.Write64(la_pt + 2 * 8, MakeLaLeaf(0x81002000ull, LA_V | LA_P | LA_D | LA_W | LA_PLV3 | LA_NR | LA_MAT_NC));
  // PT[3]: NX=1 (non-executable), W=0 (read-only!)
  h.Write64(la_pt + 3 * 8, MakeLaLeaf(0x81003000ull, LA_V | LA_P | LA_PLV3 | LA_NX | LA_MAT_CC));
  // PT[4]: Kernel-only (PLV=0, RPLV=0), V=1, P=1
  h.Write64(la_pt + 4 * 8, MakeLaLeaf(0x81004000ull, LA_V | LA_P | LA_D | LA_W | LA_PLV0 | LA_MAT_CC));
  // PT[5]: V=1, P=0 (not present!)
  h.Write64(la_pt + 5 * 8, MakeLaLeaf(0x81005000ull, LA_V | LA_D | LA_W | LA_PLV3 | LA_MAT_CC));

  // Dir1[3]: 2M Huge page (H=1, G=bit12, aligned to 2M), MAT=NC(2)
  h.Write64(la_d1 + 3 * 8, MakeLaLeaf(0x82200000ull, LA_V | LA_P | LA_D | LA_W | LA_PLV3 | LA_HUGE | LA_G_HUGE | LA_MAT_NC));
  // Dir1[4]: Misaligned 2M Huge page (bit 13 set!)
  h.Write64(la_d1 + 4 * 8, MakeLaLeaf(0x82202000ull, LA_V | LA_P | LA_D | LA_W | LA_PLV3 | LA_HUGE | LA_MAT_CC));

  const uint64_t base3 = (1ull << 30) | (2ull << 21);
  WalkReq r;
  r.fmt_ext = FEXT_LA64; r.satp_mode = MODE_SV39; r.satp_root_pa = la_d2;
  r.la_pwcl = pwcl_3l_4k; r.la_pwch = pwch_3l_4k; r.priv = PRIV_U;

  // 1. PT[0]: D=0 load ok (PMA), Svade store faults, Svadu store atomically sets D=1 (bit 1)!
  r.va = base3 | (0ull << 12) | 0x123ull; r.kind = KIND_LOAD; r.adue = false;
  auto res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x81000123ull && res.pg_sz == PGSZ_4K &&
        res.va_width == VAW_39B && res.pbmt == 0 && (res.attr & 4) != 0,
        "LA64 3-level 4K load (MAT=CC->PMA, G=1, va_width=39b)");

  r.kind = KIND_STORE; r.adue = false;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 15 && res.pte_writes == 0,
        "LA64 Svade D=0 store faults with 0 writes");

  r.adue = true;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x81000123ull && res.pte_writes == 1 &&
        (h.Read64(la_pt + 0 * 8) & LA_D) == LA_D,
        "LA64 adue=1 W=1 D=0 store atomically sets D=1");

  // 2. PT[1]: RPLV=1 + PLV=3 -> U-mode OK (MAT=IO), S-mode DENIED!
  r.va = base3 | (1ull << 12) | 0x200ull; r.priv = PRIV_U; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x81001200ull && res.pbmt == 2,
        "LA64 RPLV=1 PLV=3 allows U-mode + MAT=SUC->IO(2)");
  r.priv = PRIV_S;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13, "LA64 RPLV=1 PLV=3 denies S-mode");

  // 3. PT[2]: NR=1 blocks load, allows store (MAT=WUC->NC(1))
  r.va = base3 | (2ull << 12) | 0x300ull; r.priv = PRIV_U; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13, "LA64 NR=1 blocks load");
  r.kind = KIND_STORE;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x81002300ull && res.pbmt == 1,
        "LA64 NR=1 allows store + MAT=WUC->NC(1)");

  // 4. PT[3]: NX=1 blocks fetch, W=0 blocks store even with adue=1 (0 writes!)
  r.va = base3 | (3ull << 12) | 0x400ull; r.kind = KIND_FETCH;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 12, "LA64 NX=1 blocks fetch");
  r.kind = KIND_STORE; r.adue = true;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 15 && res.pte_writes == 0 &&
        (h.Read64(la_pt + 3 * 8) & LA_D) == 0,
        "LA64 W=0 blocks store even with adue=1 (0 writes)");

  // 5. PT[4] PLV=0 blocks U-mode, allows S-mode; PT[5] P=0 faults
  r.va = base3 | (4ull << 12) | 0x500ull; r.priv = PRIV_U; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13, "LA64 PLV=0 denies U-mode");
  r.priv = PRIV_S;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x81004500ull, "LA64 PLV=0 allows S-mode");

  r.va = base3 | (5ull << 12) | 0x600ull; r.priv = PRIV_U;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13, "LA64 P=0 leaf faults");

  // 6. 2M Huge leaf (G bit at bit 12 NOT misaligned & NOT in PA!) + misaligned 2M Huge fault
  r.va = (1ull << 30) | (3ull << 21) | 0x00000555ull; r.priv = PRIV_U; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x82200555ull && res.pg_sz == PGSZ_2M &&
        res.pbmt == 1 && (res.attr & 4) != 0 && res.pte_reads == 2,
        "LA64 2M Huge leaf (H=1, G=bit12 excluded from PA, pg_sz=2M)");

  r.va = (1ull << 30) | (4ull << 21) | 0x100ull;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13, "LA64 misaligned 2M Huge leaf faults");

  // Non-canonical 39-bit VA -> 0 PTE reads
  r.va = 0x0000008000001000ull;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13 && res.pte_reads == 0,
        "LA64 3-level 39b non-canonical VA faults with 0 PTE reads");

  // ---- Part B: 4-level 4K (PT=12/9, Dir1=21/9, Dir2=30/9, Dir3=39/9 -> 48b VA) ----
  const uint32_t pwcl_4l_4k = MakePwcl(12, 9, 21, 9, 30, 9);
  const uint32_t pwch_4l_4k = MakePwch(39, 9, 0, 0);
  const uint64_t la4_d3 = 0x710000ull;
  h.Write64(la4_d3 + 511 * 8, MakeLaDir(la_d2)); // negative canonical kernel VA!
  r.satp_root_pa = la4_d3; r.la_pwcl = pwcl_4l_4k; r.la_pwch = pwch_4l_4k;
  r.mem_attr_lut = MakeAttrLut(1, 2, 0, 0, 0, 0, 0, 0); r.mem_attr_lut_en = true; // MAT=1->IO(2) via custom LUT!
  r.va = 0xFFFF800000000000ull | (511ull << 39) | (1ull << 30) | (2ull << 21) | (4ull << 12) | 0x888ull;
  r.priv = PRIV_S; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x81004888ull && res.va_width == VAW_48B &&
        res.pbmt == 2 && res.pte_reads == 4,
        "LA64 4-level 48b negative canonical walk + custom MAT LUT->IO(2)");

  // ---- Part C: 3-level 16K (PT=14/11, Dir1=25/11, Dir2=skipped, Dir3=36/11 in 6b PWCH -> 47b VA) ----
  // Per LoongArch64 Vol. 1 Table 38/39, Dir2_base in PWCL is 5 bits (max 31), so 16K 3-level
  // places the 36-bit top directory in PWCH.Dir3 (6 bits) and skips Dir2 (width=0).
  const uint32_t pwcl_3l_16k = MakePwcl(14, 11, 25, 11, 0, 0);
  const uint32_t pwch_3l_16k = MakePwch(36, 11, 0, 0);
  const uint64_t la16_d3 = 0x720000ull;
  const uint64_t la16_d1 = 0x724000ull;
  const uint64_t la16_pt = 0x728000ull;
  h.Write64(la16_d3 + 1 * 8, MakeLaDir(la16_d1));
  h.Write64(la16_d1 + 2 * 8, MakeLaDir(la16_pt));
  h.Write64(la16_pt + 3 * 8, MakeLaLeaf(0x91004000ull, LA_V | LA_P | LA_D | LA_W | LA_PLV3 | LA_MAT_CC));
  h.Write64(la16_d1 + 4 * 8, MakeLaLeaf(0x94000000ull, LA_V | LA_P | LA_D | LA_W | LA_PLV3 | LA_HUGE | LA_MAT_CC));

  r.satp_root_pa = la16_d3; r.la_pwcl = pwcl_3l_16k; r.la_pwch = pwch_3l_16k;
  r.mem_attr_lut = 0; r.mem_attr_lut_en = false; r.priv = PRIV_U; r.kind = KIND_LOAD;
  r.va = (1ull << 36) | (2ull << 25) | (3ull << 14) | 0x3456ull;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x91007456ull && res.pg_sz == PGSZ_16K &&
        res.va_width == VAW_48B && res.pte_reads == 3,
        "LA64 16K variable-radix leaf (Dir3->Dir1->PT, Dir2 skipped) -> pg_sz=16K");

  r.va = (1ull << 36) | (4ull << 25) | 0x01234567ull;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x95234567ull && res.pg_sz == PGSZ_32M && res.pte_reads == 2,
        "LA64 16K variable-radix 32M Huge leaf -> pg_sz=32M");

  // Invalid PWCL (PTwidth=0) -> faults with 0 PTE reads!
  r.la_pwcl = 0; r.va = 0x1000ull;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13 && res.pte_reads == 0,
        "LA64 invalid PWCL=0 faults with 0 PTE reads");

  // Reserved fmt_ext=6 -> faults with 0 PTE reads!
  r.fmt_ext = FEXT_RSVD6; r.va = 0x1000ull;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13 && res.pte_reads == 0,
        "Reserved hptw_fmt_ext=6 faults with 0 PTE reads");
}

// ============================================================================
// Suite 6: Two-Stage V=1 min_pg_sz(VS, G), Svpbmt Composition & G-RO Trap
// ============================================================================
void RunTwoStageV1Suite(PtwHarness& h) {
  h.ram.clear();

  // ---- Part A: VS 2M (PML5) over G 4K (Sv48x4) -> min_pg_sz = 4K! ----
  // Also VS 2M (PML5, PAT=NC) over G 4K (PBMT=IO) -> strongest PBMT = IO(2)!
  const uint64_t g_l3 = 0x800000ull; // 16K aligned
  const uint64_t g_l2 = 0x804000ull;
  const uint64_t g_l1 = 0x805000ull;
  const uint64_t g_l0 = 0x806000ull;
  // Map guest PT region GPA 0x0020_0000 (2M RW) -> HPA 0x0120_0000
  MapGStageSv48_2M(h, g_l3, g_l2, g_l1, 0x00200000ull, 0x01200000ull,
                   RV_V | RV_R | RV_W | RV_U | RV_A | RV_D);
  // Map guest PT RO region GPA 0x0040_0000 (2M RO: W=0!) -> HPA 0x0140_0000
  MapGStageSv48_2M(h, g_l3, g_l2, g_l1, 0x00400000ull, 0x01400000ull,
                   RV_V | RV_R | RV_U | RV_A);
  // Map guest data GPA 0x0060_0000 with 4K G-stage page -> HPA 0x0960_0000 + PBMT_IO!
  MapGStageSv48_4K(h, g_l3, g_l2, g_l1, g_l0, 0x00600000ull, 0x09600000ull,
                   RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D | RV_PBMT_IO);

  // Build PML5 guest tables at GPA 0x0020_0000 (HPA 0x0120_0000)
  const uint64_t gp5 = 0x00200000ull, gp4 = 0x00201000ull, gp3 = 0x00202000ull, gp2 = 0x00203000ull;
  const uint64_t gp2_ro = 0x00403000ull; // inside G-stage RO page (HPA 0x0140_3000)!
  h.Write64(0x01200000ull + 0 * 8, MakeX86Entry(gp4, X86_P | X86_RW | X86_US | X86_A));
  h.Write64(0x01201000ull + 0 * 8, MakeX86Entry(gp3, X86_P | X86_RW | X86_US | X86_A));
  h.Write64(0x01202000ull + 0 * 8, MakeX86Entry(gp2, X86_P | X86_RW | X86_US | X86_A));
  h.Write64(0x01202000ull + 1 * 8, MakeX86Entry(gp2_ro, X86_P | X86_RW | X86_US | X86_A));
  // 2M VS superpage -> GPA 0x0060_0000, PAT(bit12)=1 -> NC(1), while G-stage is 4K + IO(2)!
  h.Write64(0x01203000ull + 0 * 8, MakeX86Entry(0x00600000ull, X86_P | X86_RW | X86_US | X86_A | X86_D | X86_PS | X86_PAT_PS));
  // In G-stage RO page: A=0, D=0 -> guest load with vs_adue=1 MUST trap cause=23, htinst=0x3020, 0 writes!
  h.Write64(0x01403000ull + 0 * 8, MakeX86Entry(0x00600000ull, X86_P | X86_RW | X86_US | X86_PS));

  WalkReq gr;
  gr.v = true; gr.fmt_ext = FEXT_PML5; gr.satp_mode = MODE_SV57; gr.satp_root_pa = gp5;
  gr.hgatp_mode = MODE_SV48; gr.hgatp_root_pa = g_l3;
  gr.mem_attr_lut = MakeAttrLut(0, 0, 0, 0, 1, 0, 0, 0); gr.mem_attr_lut_en = true; // idx 4 -> NC(1)
  gr.priv = PRIV_U; gr.kind = KIND_LOAD; gr.vs_adue = true; gr.adue = false;
  gr.va = 0x0000000000000456ull;

  auto res = h.Walk(gr);
  Check(res.ok && !res.fault && res.pa == 0x09600456ull && res.pg_sz == PGSZ_4K &&
        res.va_width == VAW_57B && res.pbmt == 2,
        "V=1 PML5 2M(NC) over Sv48x4 4K(IO) -> min_pg_sz=4K, max_pbmt=IO(2)");

  // G-stage RO write-protection trap on implicit PML5 Svadu update!
  gr.va = (1ull << 30) | 0x100ull; gr.kind = KIND_LOAD;
  res = h.Walk(gr);
  Check(res.ok && res.fault && res.guest && res.cause == 23 &&
        res.htval == (gp2_ro >> 2) && res.htinst == 0x3020ull && res.pte_writes == 0 &&
        (h.Read64(0x01403000ull + 0 * 8) & X86_A) == 0,
        "V=1 PML5 Svadu on G-stage RO PT page -> cause=23, htinst=0x3020, 0 dirty writes");

  // ---- Part B: ARMv8 64K 512M block (pg_sz=6) over G-stage 1G (pg_sz=5) -> min = 512M (6)! ----
  // CRITICAL: tests pg_sz_bits(6)=29 < pg_sz_bits(5)=30 despite 6 > 5!
  h.ram.clear();
  const uint64_t g2_l3 = 0x810000ull, g2_l2 = 0x814000ull, g2_l1 = 0x815000ull;
  MapGStageSv48_2M(h, g2_l3, g2_l2, g2_l1, 0x00200000ull, 0x01200000ull,
                   RV_V | RV_R | RV_W | RV_U | RV_A | RV_D);
  // Map GPA 0x4000_0000 (1G!) -> HPA 0x8000_0000 (1G!)
  MapGStageSv48_1G(h, g2_l3, g2_l2, 0x40000000ull, 0x80000000ull,
                   RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D);

  const uint64_t ga_l1 = 0x00200000ull, ga_l2 = 0x00210000ull;
  h.Write64(0x01200000ull + 0 * 8, MakeArmTable(ga_l2));
  // 512M block mapping GPA 0x4000_0000 (inside 1G G-stage superpage!)
  h.Write64(0x01210000ull + 0 * 8, MakeArmLeaf(0x40000000ull, true, ARM_AP_USRW, 0, ARM_AF));

  WalkReq gr2;
  gr2.v = true; gr2.fmt_ext = FEXT_ARMV8; gr2.arm_granule = 2;
  gr2.satp_mode = MODE_SV48; gr2.satp_root_pa = ga_l1;
  gr2.hgatp_mode = MODE_SV48; gr2.hgatp_root_pa = g2_l3;
  gr2.priv = PRIV_U; gr2.kind = KIND_LOAD;
  gr2.va = 0x0000000012345678ull;
  res = h.Walk(gr2);
  Check(res.ok && !res.fault && res.pa == 0x92345678ull && res.pg_sz == PGSZ_512M,
        "V=1 ARMv8 512M(enc=6) over G-stage 1G(enc=5) -> exact min_pg_sz=512M(enc=6)");

  // ---- Part C: ARMv8 64K page (64K) over G-stage PG16K (16K) -> min_pg_sz = 16K! ----
  h.ram.clear();
  const uint64_t gp_l3 = 0x900000ull, gp_l2 = 0x904000ull, gp_l1 = 0x908000ull, gp_l0 = 0x90C000ull;
  // Map GPA 0x0004_0000..0x0007_FFFF (4 x 16K pages) for ARM64 guest tables -> HPA +0x0100_0000
  for (uint64_t off = 0; off < 0x40000ull; off += 0x4000ull) {
    MapGStageSv48_PG16K(h, gp_l3, gp_l2, gp_l1, gp_l0, 0x00040000ull + off, 0x01040000ull + off,
                        RV_V | RV_R | RV_W | RV_U | RV_A | RV_D);
  }
  // Map GPA 0x0010_0000 (16K G-stage page!) -> HPA 0x0510_0000
  MapGStageSv48_PG16K(h, gp_l3, gp_l2, gp_l1, gp_l0, 0x00100000ull, 0x05100000ull,
                      RV_V | RV_R | RV_W | RV_U | RV_A | RV_D);

  const uint64_t ga64_l1 = 0x00040000ull, ga64_l2 = 0x00050000ull, ga64_l3 = 0x00060000ull;
  h.Write64(0x01040000ull + 0 * 8, MakeArmTable(ga64_l2));
  h.Write64(0x01050000ull + 0 * 8, MakeArmTable(ga64_l3));
  h.Write64(0x01060000ull + 0 * 8, MakeArmLeaf(0x00100000ull, false, ARM_AP_USRW, 0, ARM_AF));

  WalkReq gr3;
  gr3.v = true; gr3.fmt_ext = FEXT_ARMV8; gr3.arm_granule = 2;
  gr3.satp_mode = MODE_SV48; gr3.satp_root_pa = ga64_l1;
  gr3.hgatp_mode = MODE_SV48; gr3.hgatp_root_pa = gp_l3;
  gr3.pg16k_split = true; gr3.vs_pg16k = false; gr3.g_pg16k = true;
  gr3.priv = PRIV_U; gr3.kind = KIND_LOAD;
  gr3.va = 0x0000000000003210ull;
  res = h.Walk(gr3);
  Check(res.ok && !res.fault && res.pa == 0x05103210ull && res.pg_sz == PGSZ_16K,
        "V=1 ARMv8 64K over RV Sv48 PG16K G-stage -> exact min_pg_sz=16K");

  // ---- Part D: LA64 2M Huge over G-stage RO PT page with vs_adue=1 -> cause=23 ----
  h.ram.clear();
  const uint64_t gl_l3 = 0x920000ull, gl_l2 = 0x924000ull, gl_l1 = 0x925000ull;
  MapGStageSv48_2M(h, gl_l3, gl_l2, gl_l1, 0x00200000ull, 0x01200000ull, RV_V | RV_R | RV_U | RV_A); // RO!
  MapGStageSv48_2M(h, gl_l3, gl_l2, gl_l1, 0x00400000ull, 0x06400000ull, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D);
  const uint32_t pwcl = MakePwcl(12, 9, 21, 9, 30, 9);
  const uint64_t gla_d2 = 0x00200000ull, gla_d1 = 0x00201000ull;
  h.Write64(0x01200000ull + 0 * 8, MakeLaDir(gla_d1));
  h.Write64(0x01201000ull + 0 * 8, MakeLaLeaf(0x00400000ull, LA_V | LA_P | LA_W | LA_PLV3 | LA_HUGE | LA_MAT_CC)); // D=0!
  // Unmapped Dir2[1] -> GPA 0x00A0_0000 -> implicit read guest-page fault with htinst=0x3000!
  h.Write64(0x01200000ull + 1 * 8, MakeLaDir(0x00A00000ull));

  WalkReq gr4;
  gr4.v = true; gr4.fmt_ext = FEXT_LA64; gr4.satp_mode = MODE_SV39; gr4.satp_root_pa = gla_d2;
  gr4.la_pwcl = pwcl; gr4.la_pwch = 0;
  gr4.hgatp_mode = MODE_SV48; gr4.hgatp_root_pa = gl_l3;
  gr4.priv = PRIV_U; gr4.vs_adue = true;

  gr4.va = 0x0000000000000123ull; gr4.kind = KIND_STORE;
  res = h.Walk(gr4);
  Check(res.ok && res.fault && res.guest && res.cause == 23 &&
        res.htval == (gla_d1 >> 2) && res.htinst == 0x3020ull && res.pte_writes == 0 &&
        (h.Read64(0x01201000ull + 0 * 8) & LA_D) == 0,
        "V=1 LA64 D-update on G-stage RO PT page -> cause=23, htinst=0x3020, 0 writes");

  gr4.va = (1ull << 30) | 0x100ull; gr4.kind = KIND_STORE;
  res = h.Walk(gr4);
  Check(res.ok && res.fault && res.guest && res.cause == 23 &&
        res.htval == (0x00A00000ull >> 2) && res.htinst == 0x3000ull && res.pte_writes == 0,
        "V=1 LA64 implicit read on unmapped GPA -> cause=23, htinst=0x3000");

  // ---- Part E: PAE32 2M over RV Sv48 PG16K (16K) -> min_pg_sz = 16K, va_width = 32b ----
  h.ram.clear();
  const uint64_t gp5_l3 = 0x940000ull, gp5_l2 = 0x944000ull, gp5_l1 = 0x948000ull, gp5_l0 = 0x94C000ull;
  MapGStageSv48_PG16K(h, gp5_l3, gp5_l2, gp5_l1, gp5_l0, 0x00020000ull, 0x01020000ull,
                      RV_V | RV_R | RV_W | RV_U | RV_A | RV_D);
  MapGStageSv48_PG16K(h, gp5_l3, gp5_l2, gp5_l1, gp5_l0, 0x00200000ull, 0x07200000ull,
                      RV_V | RV_R | RV_W | RV_U | RV_A | RV_D | RV_PBMT_NC);
  const uint64_t g_pdpt = 0x00020000ull, g_pd = 0x00021000ull;
  h.Write64(0x01020000ull + 0 * 8, MakeX86Entry(g_pd, X86_P));
  h.Write64(0x01021000ull + 0 * 8, MakeX86Entry(0x00200000ull, X86_P | X86_RW | X86_US | X86_A | X86_D | X86_PS));

  WalkReq gr5;
  gr5.v = true; gr5.fmt_ext = FEXT_PAE32; gr5.satp_mode = MODE_SV39; gr5.satp_root_pa = g_pdpt;
  gr5.hgatp_mode = MODE_SV48; gr5.hgatp_root_pa = gp5_l3;
  gr5.pg16k_split = true; gr5.vs_pg16k = false; gr5.g_pg16k = true;
  gr5.priv = PRIV_U; gr5.kind = KIND_LOAD;
  gr5.va = 0x0000000000002345ull;
  res = h.Walk(gr5);
  Check(res.ok && !res.fault && res.pa == 0x07202345ull && res.pg_sz == PGSZ_16K &&
        res.va_width == VAW_32B_U && res.pbmt == 1,
        "V=1 PAE32 2M(PMA) over Sv48x4 PG16K(NC) -> min_pg_sz=16K, va_width=32b, pbmt=NC");

  // ---- Part F: Legacy RV V=1 Svpbmt rule preserved (VS NC overrides G IO per RV spec) ----
  h.ram.clear();
  const uint64_t grv_l3 = 0x960000ull, grv_l2 = 0x964000ull, grv_l1 = 0x965000ull;
  MapGStageSv48_2M(h, grv_l3, grv_l2, grv_l1, 0x00200000ull, 0x01200000ull,
                   RV_V | RV_R | RV_W | RV_U | RV_A | RV_D);
  MapGStageSv48_2M(h, grv_l3, grv_l2, grv_l1, 0x00400000ull, 0x08400000ull,
                   RV_V | RV_R | RV_W | RV_U | RV_A | RV_D | RV_PBMT_IO);
  const uint64_t vs_l2 = 0x00200000ull, vs_l1 = 0x00201000ull;
  h.Write64(0x01200000ull + 0 * 8, MakeRvPte(vs_l1, RV_V));
  h.Write64(0x01201000ull + 0 * 8, MakeRvPte(0x00400000ull, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D | RV_PBMT_NC));

  WalkReq gr6;
  gr6.v = true; gr6.fmt = FMT_RV; gr6.fmt_ext = FEXT_LEGACY;
  gr6.satp_mode = MODE_SV39; gr6.satp_root_pa = vs_l2;
  gr6.hgatp_mode = MODE_SV48; gr6.hgatp_root_pa = grv_l3;
  gr6.priv = PRIV_U; gr6.kind = KIND_LOAD; gr6.va = 0x0000000000001234ull;
  res = h.Walk(gr6);
  Check(res.ok && !res.fault && res.pa == 0x08401234ull && res.pbmt == 1 && res.pg_sz == PGSZ_2M,
        "V=1 Legacy RV Svpbmt preserved (VS NC overrides G IO)");
}

// ============================================================================
// Suite 7: Exhaustive `mosaic_pmask.sv` Pointer-Masking Verification
// ============================================================================
void RunPmaskSuite() {
  Vmosaic_pmask pm;
  auto Eval = [&](uint64_t va, uint8_t pmlen, bool paged, bool en,
                  uint64_t exp_va, bool exp_masked, const std::string& label) {
    pm.va_in_i = va;
    pm.pmlen_i = pmlen;
    pm.paged_mode_i = paged ? 1 : 0;
    pm.enable_i = en ? 1 : 0;
    pm.eval();
    Check(pm.va_out_o == exp_va && ((pm.masked_o != 0) == exp_masked), label);
  };

  const uint64_t va_pos56 = 0xA400123456789ABCull; // bit56=0, bit55=0, bit47=0, top tags nonzero
  const uint64_t va_neg56 = 0x5B00123456789ABCull; // bit56=1, bit55=0
  const uint64_t va_neg55 = 0x4280123456789ABCull; // bit56=0, bit55=1
  const uint64_t va_neg47 = 0xCAFE800012345678ull; // bit47=1, top 16b = 0xCAFE
  const uint64_t va_pos47 = 0xCAFE7FFF12345678ull; // bit47=0, top 16b = 0xCAFE

  // PMLEN = 0 (off)
  Eval(va_pos56, 0, true,  true,  va_pos56, false, "pmask PMLEN=0 paged passthrough");
  Eval(va_neg56, 0, false, true,  va_neg56, false, "pmask PMLEN=0 bare passthrough");

  // enable_i = 0 bypasses all PMLENs
  Eval(va_neg47, 16, true,  false, va_neg47, false, "pmask enable=0 PMLEN=16 bypass");
  Eval(va_neg55, 8,  false, false, va_neg55, false, "pmask enable=0 PMLEN=8 bypass");

  // PMLEN = 7 (RV Supm/Ssnpm/Smnpm 7-bit, sign bit 56)
  Eval(va_pos56, 7, true,  true, 0x0000123456789ABCull, true, "pmask PMLEN=7 paged sign=0");
  Eval(va_neg56, 7, true,  true, 0xFF00123456789ABCull, true, "pmask PMLEN=7 paged sign=1");
  Eval(va_neg56, 7, false, true, 0x0100123456789ABCull, true, "pmask PMLEN=7 bare zero-ext (sign=1 cleared)");
  Eval(va_pos56, 7, false, true, 0x0000123456789ABCull, true, "pmask PMLEN=7 bare zero-ext (sign=0)");

  // PMLEN = 8 (ARM64 TBI 8-bit, sign bit 55)
  Eval(va_pos56, 8, true,  true, 0x0000123456789ABCull, true, "pmask PMLEN=8 TBI paged sign=0");
  Eval(va_neg55, 8, true,  true, 0xFF80123456789ABCull, true, "pmask PMLEN=8 TBI paged sign=1");
  Eval(va_neg55, 8, false, true, 0x0080123456789ABCull, true, "pmask PMLEN=8 TBI bare zero-ext");

  // PMLEN = 16 (RV 16-bit / JS-Python tag erase, sign bit 47)
  Eval(va_pos47, 16, true,  true, 0x00007FFF12345678ull, true, "pmask PMLEN=16 paged sign=0");
  Eval(va_neg47, 16, true,  true, 0xFFFF800012345678ull, true, "pmask PMLEN=16 paged sign=1");
  Eval(va_neg47, 16, false, true, 0x0000800012345678ull, true, "pmask PMLEN=16 bare zero-ext");
  Eval(va_pos47, 16, false, true, 0x00007FFF12345678ull, true, "pmask PMLEN=16 bare zero-ext sign=0");

  // Unsupported PMLEN (e.g. 12) -> fail-safe passthrough
  Eval(va_neg47, 12, true,  true, va_neg47, false, "pmask unsupported PMLEN=12 passthrough");
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  PtwHarness h;
  h.Reset();

  RunRvSv57Suite(h);
  RunX64Pml5Suite(h);
  RunX86Pae32Suite(h);
  RunArmv8ExtendedSuite(h);
  RunLoongArch64Suite(h);
  RunTwoStageV1Suite(h);
  RunPmaskSuite();

  std::printf("tb_w4_v31_multiradix_ptw: %d PASS, %d FAIL\n", g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}
