// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/w4_v31/tb_w4_v30_dual_ptw.cpp -- W4 v3.0 Dual-Format Hardware PTW Live
// Verilator Testbench (`mosaic_ptw2` + `mosaic_ptw`).
//
// Tests real 4-level page table walks in simulated physical RAM across:
//   1. Native RISC-V Sv48 (4K/2M/1G, Svpbmt, Svnapot, Svade A/D, G-stage)
//   2. ARMv8 VMSAv8-4K (4K/2M/1G, misaligned, AF=0, UXN/PXN, AP 00/01/10/11,
//      hierarchical APTable/UXNTable/PXNTable, AttrIndx, canonical TTBR0/TTBR1,
//      invalid descriptors, nested G-stage hgatp)
//   3. x86-64 PML4-4K (4K/2M/1G, misaligned, PML4 PS=1, P=0, NX=1, R/W=0,
//      U/S=0, hierarchical U/S & R/W & NX, A=0/D=0 Svade, PCD, non-canonical,
//      canonical negative VA, nested G-stage hgatp)
//   4. Reserved format 2'b11 clean fault (0 PTE reads)
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <unordered_map>

#include "Vmosaic_ptw2.h"

namespace {

constexpr uint8_t FMT_RV   = 0u;
constexpr uint8_t FMT_ARM8 = 1u;
constexpr uint8_t FMT_X64  = 2u;
constexpr uint8_t FMT_RSVD = 3u;

constexpr uint8_t KIND_LOAD  = 0u;
constexpr uint8_t KIND_STORE = 1u;
constexpr uint8_t KIND_FETCH = 2u;

constexpr uint8_t PRIV_U = 0u;
constexpr uint8_t PRIV_S = 1u;
constexpr uint8_t PRIV_M = 3u;

constexpr uint8_t MODE_BARE = 0u;
constexpr uint8_t MODE_SV39 = 8u;
constexpr uint8_t MODE_SV48 = 9u;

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

// ARMv8 VMSAv8-4K descriptor helpers
constexpr uint64_t ARM_VALID    = 1ull << 0;
constexpr uint64_t ARM_TBL_PAGE = 3ull << 0; // Table (L0..L2) or Page (L3)
constexpr uint64_t ARM_BLOCK    = 1ull << 0; // Block (L1/L2)
constexpr uint64_t ARM_AP_SRW   = 0ull << 6; // 00: S-RW
constexpr uint64_t ARM_AP_USRW  = 1ull << 6; // 01: U/S-RW
constexpr uint64_t ARM_AP_SRO   = 2ull << 6; // 10: S-RO
constexpr uint64_t ARM_AP_USRO  = 3ull << 6; // 11: U/S-RO
constexpr uint64_t ARM_AF       = 1ull << 10;
constexpr uint64_t ARM_NG       = 1ull << 11;
constexpr uint64_t ARM_DBM      = 1ull << 51; // ARMv8.1-TTHM Hardware Dirty Bit Modifier
constexpr uint64_t ARM_PXN      = 1ull << 53;
constexpr uint64_t ARM_UXN      = 1ull << 54;
constexpr uint64_t ARM_PXN_TBL  = 1ull << 59;
constexpr uint64_t ARM_UXN_TBL  = 1ull << 60;
constexpr uint64_t ARM_APT_NOU  = 1ull << 61; // APTable[0]: force U=0
constexpr uint64_t ARM_APT_RO   = 1ull << 62; // APTable[1]: force W=0

inline uint64_t MakeArmTable(uint64_t next_pa, uint64_t tbl_flags = 0) {
  return (next_pa & 0x0000FFFFFFFFF000ull) | ARM_TBL_PAGE | tbl_flags;
}

inline uint64_t MakeArmLeaf(uint64_t pa, bool is_block, uint64_t ap,
                            uint64_t attr_indx = 0, uint64_t extra = ARM_AF) {
  return (pa & 0x0000FFFFFFFFF000ull) | (is_block ? ARM_BLOCK : ARM_TBL_PAGE) |
         ((attr_indx & 0x7ull) << 2) | ap | extra;
}

// x86-64 PML4-4K entry helpers
constexpr uint64_t X64_P   = 1ull << 0;
constexpr uint64_t X64_RW  = 1ull << 1;
constexpr uint64_t X64_US  = 1ull << 2;
constexpr uint64_t X64_PCD = 1ull << 4;
constexpr uint64_t X64_A   = 1ull << 5;
constexpr uint64_t X64_D   = 1ull << 6;
constexpr uint64_t X64_PS  = 1ull << 7;
constexpr uint64_t X64_G   = 1ull << 8;
constexpr uint64_t X64_NX  = 1ull << 63;

inline uint64_t MakeX64Entry(uint64_t pa, uint64_t flags) {
  return (pa & 0x000FFFFFFFFFF000ull) | flags;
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
    dut.xl_v_i           = req.v ? 1 : 0;
    dut.xl_va_i          = req.va;
    dut.xl_kind_i        = req.kind;
    dut.xl_priv_i        = req.priv;
    dut.xl_satp_mode_i   = req.v ? MODE_BARE : req.satp_mode;
    dut.xl_satp_ppn_i    = req.v ? 0 : (req.satp_root_pa >> 12);
    dut.xl_vsatp_mode_i  = req.v ? req.satp_mode : MODE_BARE;
    dut.xl_vsatp_ppn_i   = req.v ? (req.satp_root_pa >> 12) : 0;
    dut.xl_hgatp_mode_i  = req.v ? req.hgatp_mode : MODE_BARE;
    dut.xl_hgatp_ppn_i   = req.v ? (req.hgatp_root_pa >> 12) : 0;
    dut.xl_sum_i         = req.sum ? 1 : 0;
    dut.xl_mxr_i         = req.mxr ? 1 : 0;
    dut.xl_vs_sum_i      = req.sum ? 1 : 0;
    dut.xl_vs_mxr_i      = req.mxr ? 1 : 0;
    dut.xl_pbmte_i       = req.pbmte ? 1 : 0;
    dut.xl_vs_pbmte_i    = req.pbmte ? 1 : 0;
    dut.pg16k_en_i       = req.pg16k ? 1 : 0;
    dut.adue_en_i        = req.adue ? 1 : 0;
    dut.vs_adue_en_i     = req.vs_adue ? 1 : 0;
    dut.hptw_guest_fmt_i = req.fmt;
    dut.xl_rsp_ready_i   = 1;
    dut.pte_req_ready_i  = 1;
    dut.pte_rsp_valid_i  = 0;
    dut.pte_rsp_rdata_i  = 0;
    dut.pte_rsp_fault_i  = 0;

    dut.xl_req_valid_i = 1;
    bool accepted = false;
    bool rsp_pending = false;
    uint64_t rsp_data = 0;

    for (int cyc = 0; cyc < 200; ++cyc) {
      dut.pte_rsp_valid_i = rsp_pending ? 1 : 0;
      dut.pte_rsp_rdata_i = rsp_data;
      dut.pte_rsp_fault_i = 0;

      dut.clk = 0;
      dut.eval();

      if (dut.xl_req_valid_i && dut.xl_req_ready_o) {
        accepted = true;
      }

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
        res.ok     = true;
        res.fault  = dut.xl_fault_o != 0;
        res.bare   = dut.xl_bare_o != 0;
        res.guest  = dut.xl_guest_o != 0;
        res.cause  = static_cast<uint8_t>(dut.xl_cause_o);
        res.perms  = static_cast<uint8_t>(dut.xl_perms_o);
        res.attr   = static_cast<uint8_t>(dut.xl_attr_o);
        res.pbmt   = static_cast<uint8_t>(dut.xl_pbmt_o);
        res.level  = static_cast<uint8_t>(dut.xl_level_o);
        res.pa     = dut.xl_pa_o;
        res.tval   = dut.xl_tval_o;
        res.htval  = dut.xl_htval_o;
        res.htinst = dut.xl_htinst_o;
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
    std::fprintf(stderr, "  [TIMEOUT] Walk timed out for va=0x%llx fmt=%u\n",
                 static_cast<unsigned long long>(req.va), req.fmt);
    return res;
  }
};

// Helper: install a 4-level G-stage (Sv39x4) identity or offset mapping
// Maps 2 MiB region [gpa_2m, gpa_2m + 2M) -> [hpa_2m, hpa_2m + 2M)
void MapGStage2M(PtwHarness& h, uint64_t g_root_16k, uint64_t g_l1_base,
                 uint64_t gpa_2m, uint64_t hpa_2m, uint64_t flags) {
  uint64_t vpn2 = (gpa_2m >> 30) & 0x7FFull;
  uint64_t vpn1 = (gpa_2m >> 21) & 0x1FFull;
  h.Write64(g_root_16k + vpn2 * 8, MakeRvPte(g_l1_base, RV_V));
  h.Write64(g_l1_base + vpn1 * 8, MakeRvPte(hpa_2m, flags));
}

void RunRvSv48Suite(PtwHarness& h) {
  h.ram.clear();
  const uint64_t l3 = 0x100000ull;
  const uint64_t l2 = 0x101000ull;
  const uint64_t l1 = 0x102000ull;
  const uint64_t l0 = 0x103000ull;

  // VA = 0x0000_0080_4020_3456: vpn3=1, vpn2=1, vpn1=1, vpn0=3, off=0x456
  const uint64_t va4k = (1ull << 39) | (1ull << 30) | (1ull << 21) | (3ull << 12) | 0x456ull;
  h.Write64(l3 + 1 * 8, MakeRvPte(l2, RV_V));
  h.Write64(l2 + 1 * 8, MakeRvPte(l1, RV_V));
  h.Write64(l1 + 1 * 8, MakeRvPte(l0, RV_V));
  h.Write64(l0 + 3 * 8, MakeRvPte(0x80205000ull, RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D | RV_PBMT_NC));

  // 2 MiB superpage at vpn1=2
  const uint64_t va2m = (1ull << 39) | (1ull << 30) | (2ull << 21) | 0x12345ull;
  h.Write64(l1 + 2 * 8, MakeRvPte(0x90400000ull, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D));

  // Svade A=0 leaf at vpn0=4
  const uint64_t va_a0 = (1ull << 39) | (1ull << 30) | (1ull << 21) | (4ull << 12) | 0x010ull;
  h.Write64(l0 + 4 * 8, MakeRvPte(0x80206000ull, RV_V | RV_R | RV_U));

  // Svnapot 64 KiB leaf at vpn0=16..31 (ppn[3:0]=4'b1000)
  const uint64_t va_nap = (1ull << 39) | (1ull << 30) | (1ull << 21) | (21ull << 12) | 0x789ull;
  h.Write64(l0 + 21 * 8, MakeRvPte(0x80308000ull, RV_V | RV_R | RV_U | RV_A | RV_NAPOT));

  WalkReq r;
  r.fmt = FMT_RV; r.satp_mode = MODE_SV48; r.satp_root_pa = l3; r.priv = PRIV_U;

  r.va = va4k; r.kind = KIND_STORE;
  auto res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x80205456ull && res.pbmt == 1 && res.pte_reads == 4,
        "RV Sv48 4K store + PBMT_NC");

  r.va = va2m; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == (0x90400000ull | 0x12345ull) && res.level == 1,
        "RV Sv48 2M superpage load");

  r.va = va_nap; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x80305789ull,
        "RV Sv48 Svnapot 64K load");

  r.va = va_a0; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13 && res.pte_writes == 0,
        "RV Sv48 Svade A=0 page fault");

  r.va = 0x0001000000000000ull; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13 && res.pte_reads == 0,
        "RV Sv48 non-canonical VA fault with 0 PTE reads");
}

void RunArmv8Suite(PtwHarness& h) {
  h.ram.clear();
  const uint64_t l0 = 0x200000ull; // level 3 (root)
  const uint64_t l1 = 0x201000ull; // level 2 (1 GiB)
  const uint64_t l2 = 0x202000ull; // level 1 (2 MiB)
  const uint64_t l3 = 0x203000ull; // level 0 (4 KiB)

  // TTBR0 user canonical VA base: vpn3=2, vpn2=3, vpn1=4
  const uint64_t base_va = (2ull << 39) | (3ull << 30) | (4ull << 21);
  h.Write64(l0 + 2 * 8, MakeArmTable(l1));
  h.Write64(l1 + 3 * 8, MakeArmTable(l2));
  h.Write64(l2 + 4 * 8, MakeArmTable(l3));

  // 4K leaf entries in l3:
  // idx 0: AP=01 (U/S-RW), UXN=0, PXN=0, AF=1, AttrIndx=0 (PMA)
  h.Write64(l3 + 0 * 8, MakeArmLeaf(0x40010000ull, false, ARM_AP_USRW, 0, ARM_AF));
  // idx 1: AP=01 (U/S-RW), UXN=1, PXN=0, AF=1, AttrIndx=1 (NC)
  h.Write64(l3 + 1 * 8, MakeArmLeaf(0x40011000ull, false, ARM_AP_USRW, 1, ARM_AF | ARM_UXN));
  // idx 2: AP=00 (S-RW), UXN=0, PXN=0, AF=1, AttrIndx=2 (IO)
  h.Write64(l3 + 2 * 8, MakeArmLeaf(0x40012000ull, false, ARM_AP_SRW, 2, ARM_AF));
  // idx 3: AP=00 (S-RW), UXN=0, PXN=1, AF=1
  h.Write64(l3 + 3 * 8, MakeArmLeaf(0x40013000ull, false, ARM_AP_SRW, 0, ARM_AF | ARM_PXN));
  // idx 4: AP=10 (S-RO), PXN=0, AF=1
  h.Write64(l3 + 4 * 8, MakeArmLeaf(0x40014000ull, false, ARM_AP_SRO, 0, ARM_AF));
  // idx 5: AP=11 (U/S-RO), UXN=0, PXN=0, AF=1, AttrIndx=5 (default -> PMA)
  h.Write64(l3 + 5 * 8, MakeArmLeaf(0x40015000ull, false, ARM_AP_USRO, 5, ARM_AF | ARM_NG));
  // idx 6: AF=0 (Svade fault)
  h.Write64(l3 + 6 * 8, MakeArmLeaf(0x40016000ull, false, ARM_AP_USRW, 0, 0));
  // idx 7: Invalid L3 descriptor (pte[1:0] == 2'b01)
  h.Write64(l3 + 7 * 8, MakeArmLeaf(0x40017000ull, true, ARM_AP_USRW, 0, ARM_AF));
  // idx 8: Invalid pte[0] == 0
  h.Write64(l3 + 8 * 8, 0ull);

  // 2 MiB block at l2[5] (aligned) and l2[6] (misaligned: bit 12 set!)
  h.Write64(l2 + 5 * 8, MakeArmLeaf(0x50200000ull, true, ARM_AP_USRW, 1, ARM_AF));
  h.Write64(l2 + 6 * 8, MakeArmLeaf(0x50201000ull, true, ARM_AP_USRW, 0, ARM_AF));

  // 1 GiB block at l1[4] (aligned) and l1[5] (misaligned: bit 21 set!)
  h.Write64(l1 + 4 * 8, MakeArmLeaf(0xC0000000ull, true, ARM_AP_SRW, 0, ARM_AF));
  h.Write64(l1 + 5 * 8, MakeArmLeaf(0xC0200000ull, true, ARM_AP_SRW, 0, ARM_AF));

  // Invalid L0 block descriptor at l0[3] (pte[1:0] == 2'b01)
  h.Write64(l0 + 3 * 8, MakeArmLeaf(0x80000000ull, true, ARM_AP_SRW, 0, ARM_AF));

  // TTBR1 canonical negative VA (vpn3=511): 0xFFFF_FF80_...
  const uint64_t l1_hi = 0x204000ull;
  h.Write64(l0 + 511 * 8, MakeArmTable(l1_hi));
  h.Write64(l1_hi + 0 * 8, MakeArmLeaf(0x40000000ull, true, ARM_AP_SRW, 0, ARM_AF));

  // Hierarchical table limits branch: l0[4] -> l1_h -> l2_h -> l3_h
  const uint64_t l1_h = 0x205000ull;
  const uint64_t l2_h = 0x206000ull;
  const uint64_t l3_h = 0x207000ull;
  // l0[4] sets APTable[1]=1 (force RO), l1_h[0] sets UXNTable=1
  h.Write64(l0 + 4 * 8, MakeArmTable(l1_h, ARM_APT_RO));
  h.Write64(l1_h + 0 * 8, MakeArmTable(l2_h, ARM_UXN_TBL));
  h.Write64(l2_h + 0 * 8, MakeArmTable(l3_h));
  // Leaf has full U/S-RW + UXN=0, but parent tables force RO + UXN!
  h.Write64(l3_h + 0 * 8, MakeArmLeaf(0x40020000ull, false, ARM_AP_USRW, 0, ARM_AF));

  // Second hierarchical branch: l1_h[1] sets APTable[0]=1 (force U=0) & PXNTable=1
  const uint64_t l2_h2 = 0x208000ull;
  const uint64_t l3_h2 = 0x209000ull;
  h.Write64(l1_h + 1 * 8, MakeArmTable(l2_h2, ARM_APT_NOU | ARM_PXN_TBL));
  h.Write64(l2_h2 + 0 * 8, MakeArmTable(l3_h2));
  h.Write64(l3_h2 + 0 * 8, MakeArmLeaf(0x40021000ull, false, ARM_AP_USRW, 0, ARM_AF));

  WalkReq r;
  r.fmt = FMT_ARM8; r.satp_mode = MODE_SV48; r.satp_root_pa = l0;

  // 4K U-mode R/W/X on idx 0
  r.va = base_va | (0ull << 12) | 0x321ull; r.priv = PRIV_U; r.kind = KIND_FETCH;
  auto res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x40010321ull && res.pbmt == 0 && res.pte_reads == 4,
        "ARMv8 4K U-mode fetch (AP=01, UXN=0)");
  r.kind = KIND_STORE;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x40010321ull, "ARMv8 4K U-mode store (AP=01)");

  // S-mode fetch on U-writable page (idx 0, AP=01, PXN=0) -> MUST FAULT (implicit PXN / !U)
  r.priv = PRIV_S; r.kind = KIND_FETCH;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 12, "ARMv8 S-mode fetch on U-writable page faults");

  // S-mode load on U page with SUM=0 faults, with SUM=1 succeeds
  r.kind = KIND_LOAD; r.sum = false;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13, "ARMv8 S-mode load on U page with SUM=0 faults");
  r.sum = true;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x40010321ull, "ARMv8 S-mode load on U page with SUM=1 ok");
  r.sum = false;

  // idx 1: UXN=1 blocks U-mode fetch, allows U-mode load/store, PBMT=NC(1)
  r.va = base_va | (1ull << 12) | 0x100ull; r.priv = PRIV_U; r.kind = KIND_FETCH;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 12, "ARMv8 UXN=1 blocks U-mode fetch");
  r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x40011100ull && res.pbmt == 1,
        "ARMv8 UXN=1 allows U-mode load + AttrIndx=1 -> NC");

  // idx 2: AP=00 (S-RW), PXN=0, AttrIndx=2 -> IO
  r.va = base_va | (2ull << 12) | 0x200ull; r.priv = PRIV_S; r.kind = KIND_FETCH;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x40012200ull && res.pbmt == 2,
        "ARMv8 AP=00 S-mode fetch + AttrIndx=2 -> IO");
  r.priv = PRIV_U; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13, "ARMv8 AP=00 denies U-mode load");

  // idx 3: AP=00, PXN=1 blocks S-mode fetch, allows S-mode store
  r.va = base_va | (3ull << 12) | 0x040ull; r.priv = PRIV_S; r.kind = KIND_FETCH;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 12, "ARMv8 PXN=1 blocks S-mode fetch");
  r.kind = KIND_STORE;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x40013040ull, "ARMv8 PXN=1 allows S-mode store");

  // idx 4: AP=10 (S-RO) denies S-mode store, allows S-mode load & fetch
  r.va = base_va | (4ull << 12) | 0x080ull; r.priv = PRIV_S; r.kind = KIND_STORE;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 15, "ARMv8 AP=10 S-RO denies S-mode store");
  r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x40014080ull, "ARMv8 AP=10 S-RO allows S-mode load");

  // idx 5: AP=11 (U/S-RO) denies U-mode store, allows U-mode load & fetch, denies S-mode fetch
  r.va = base_va | (5ull << 12) | 0x0C0ull; r.priv = PRIV_U; r.kind = KIND_STORE;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 15, "ARMv8 AP=11 U/S-RO denies U-mode store");
  r.kind = KIND_FETCH;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x400150C0ull && res.pbmt == 0 && (res.attr & 4) == 0,
        "ARMv8 AP=11 U-mode fetch + nG=1 + default AttrIndx->PMA");
  r.priv = PRIV_S; r.kind = KIND_FETCH;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 12, "ARMv8 AP=11 S-mode fetch on U page faults");

  // idx 6: AF=0 -> Svade page fault (0 writes, ad_fault_ctr++)
  uint32_t ad_before = h.dut.o_ad_fault_ctr;
  r.va = base_va | (6ull << 12); r.priv = PRIV_U; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13 && res.pte_writes == 0 &&
        h.dut.o_ad_fault_ctr == ad_before + 1,
        "ARMv8 AF=0 raises Svade page fault with 0 writes");

  // idx 7 & 8: invalid descriptors at L3
  r.va = base_va | (7ull << 12); r.priv = PRIV_U; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13, "ARMv8 L3 pte[1:0]==01 invalid faults");
  r.va = base_va | (8ull << 12);
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13, "ARMv8 pte[0]==0 invalid faults");

  // 2 MiB aligned block & misaligned block
  r.va = (2ull << 39) | (3ull << 30) | (5ull << 21) | 0x1ABCDEull;
  r.priv = PRIV_U; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x503ABCDEull && res.level == 1 && res.pte_reads == 3,
        "ARMv8 2 MiB block superpage");
  r.va = (2ull << 39) | (3ull << 30) | (6ull << 21) | 0x100ull;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13, "ARMv8 misaligned 2 MiB block faults");

  // 1 GiB aligned block & misaligned block
  r.va = (2ull << 39) | (4ull << 30) | 0x12345678ull;
  r.priv = PRIV_S; r.kind = KIND_STORE;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0xD2345678ull && res.level == 2 && res.pte_reads == 2,
        "ARMv8 1 GiB block superpage");
  r.va = (2ull << 39) | (5ull << 30) | 0x100ull;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 15, "ARMv8 misaligned 1 GiB block faults");

  // Invalid L0 block descriptor
  r.va = (3ull << 39) | 0x100ull; r.priv = PRIV_S; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13, "ARMv8 L0 block descriptor faults");

  // TTBR1 canonical upper-half VA vs non-canonical VA
  r.va = 0xFFFFFF800000ABCDull; r.priv = PRIV_S; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x4000ABCDull, "ARMv8 TTBR1 canonical upper-half VA");
  r.va = 0x0001800000000000ull; r.priv = PRIV_S; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13 && res.pte_reads == 0,
        "ARMv8 non-canonical VA faults with 0 PTE reads");

  // Hierarchical table limits: APTable[1]=1 (force RO) + UXNTable=1
  const uint64_t hier_va1 = (4ull << 39) | 0x055ull;
  r.va = hier_va1; r.priv = PRIV_U; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x40020055ull, "ARMv8 APTable[1]/UXNTable allows U load");
  r.kind = KIND_STORE;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 15, "ARMv8 APTable[1]=1 forces RO on writable leaf");
  r.kind = KIND_FETCH;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 12, "ARMv8 UXNTable=1 forces UXN on executable leaf");

  // Hierarchical APTable[0]=1 (force U=0) + PXNTable=1
  const uint64_t hier_va2 = (4ull << 39) | (1ull << 30) | 0x066ull;
  r.va = hier_va2; r.priv = PRIV_U; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13, "ARMv8 APTable[0]=1 forces U=0 (denies U load)");
  r.priv = PRIV_S; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x40021066ull, "ARMv8 APTable[0]=1 allows S load");
  r.kind = KIND_FETCH;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 12, "ARMv8 PXNTable=1 blocks S fetch");

  // Nested G-stage (V=1, hgatp Sv39x4) with ARMv8 VMSAv8-4K VS-stage!
  // Guest physical pages [0x0020_0000..0x003F_FFFF] -> Host [0x0120_0000..0x013F_FFFF]
  // Guest physical data  [0x0040_0000..0x005F_FFFF] -> Host [0x0540_0000..0x055F_FFFF]
  const uint64_t g_root = 0x00800000ull; // 16 KiB aligned
  const uint64_t g_l1   = 0x00804000ull;
  MapGStage2M(h, g_root, g_l1, 0x00200000ull, 0x01200000ull, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D);
  MapGStage2M(h, g_root, g_l1, 0x00400000ull, 0x05400000ull, RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D);

  // Place ARMv8 guest tables at Host PA = GPA + 0x0100_0000
  const uint64_t g_arm_l0 = 0x00200000ull;
  const uint64_t g_arm_l1 = 0x00201000ull;
  const uint64_t g_arm_l2 = 0x00202000ull;
  const uint64_t g_arm_l3 = 0x00203000ull;
  h.Write64(0x01200000ull + 1 * 8, MakeArmTable(g_arm_l1));
  h.Write64(0x01201000ull + 2 * 8, MakeArmTable(g_arm_l2));
  h.Write64(0x01202000ull + 3 * 8, MakeArmTable(g_arm_l3));
  h.Write64(0x01203000ull + 4 * 8, MakeArmLeaf(0x00412000ull, false, ARM_AP_USRW, 0, ARM_AF));
  // Unmapped GPA leaf to trigger G-stage data fault (cause 21)
  h.Write64(0x01203000ull + 5 * 8, MakeArmLeaf(0x00A00000ull, false, ARM_AP_USRW, 0, ARM_AF));

  WalkReq gr;
  gr.v = true; gr.fmt = FMT_ARM8; gr.satp_mode = MODE_SV48; gr.satp_root_pa = g_arm_l0;
  gr.hgatp_mode = MODE_SV39; gr.hgatp_root_pa = g_root;
  gr.priv = PRIV_U; gr.kind = KIND_STORE;
  gr.va = (1ull << 39) | (2ull << 30) | (3ull << 21) | (4ull << 12) | 0x777ull;
  res = h.Walk(gr);
  Check(res.ok && !res.fault && res.pa == 0x05412777ull,
        "ARMv8 nested G-stage 4-level walk translates VA -> GPA -> HPA");

  gr.kind = KIND_LOAD;
  gr.va = (1ull << 39) | (2ull << 30) | (3ull << 21) | (5ull << 12) | 0x888ull;
  res = h.Walk(gr);
  Check(res.ok && res.fault && res.guest && res.cause == 21 && res.htval == (0x00A00888ull >> 2),
        "ARMv8 nested G-stage unmapped leaf GPA raises guest-page fault 21 + exact htval");
}

void RunX86_64Suite(PtwHarness& h) {
  h.ram.clear();
  const uint64_t pml4 = 0x300000ull; // level 3
  const uint64_t pdpt = 0x301000ull; // level 2
  const uint64_t pd   = 0x302000ull; // level 1
  const uint64_t pt   = 0x303000ull; // level 0

  const uint64_t base_va = (1ull << 39) | (2ull << 30) | (3ull << 21);
  h.Write64(pml4 + 1 * 8, MakeX64Entry(pdpt, X64_P | X64_RW | X64_US));
  h.Write64(pdpt + 2 * 8, MakeX64Entry(pd,   X64_P | X64_RW | X64_US));
  h.Write64(pd   + 3 * 8, MakeX64Entry(pt,   X64_P | X64_RW | X64_US));

  // PT leaf entries:
  // idx 0: P|RW|US|A|D (full U/S RWX), PCD=0, G=1
  h.Write64(pt + 0 * 8, MakeX64Entry(0x60010000ull, X64_P | X64_RW | X64_US | X64_A | X64_D | X64_G));
  // idx 1: NX=1, PCD=1 (NC)
  h.Write64(pt + 1 * 8, MakeX64Entry(0x60011000ull, X64_P | X64_RW | X64_US | X64_A | X64_D | X64_PCD | X64_NX));
  // idx 2: R/W=0 (read-only)
  h.Write64(pt + 2 * 8, MakeX64Entry(0x60012000ull, X64_P | X64_US | X64_A | X64_D));
  // idx 3: U/S=0 (supervisor only)
  h.Write64(pt + 3 * 8, MakeX64Entry(0x60013000ull, X64_P | X64_RW | X64_A | X64_D));
  // idx 4: P=0 (not present)
  h.Write64(pt + 4 * 8, MakeX64Entry(0x60014000ull, X64_RW | X64_US | X64_A | X64_D));
  // idx 5: A=0, D=1 (Svade A=0 fault on load/store/fetch)
  h.Write64(pt + 5 * 8, MakeX64Entry(0x60015000ull, X64_P | X64_RW | X64_US | X64_D));
  // idx 6: A=1, D=0 (load OK, store Svade fault)
  h.Write64(pt + 6 * 8, MakeX64Entry(0x60016000ull, X64_P | X64_RW | X64_US | X64_A));

  // 2 MiB large page (aligned at pd[4], misaligned at pd[5])
  h.Write64(pd + 4 * 8, MakeX64Entry(0x70200000ull, X64_P | X64_RW | X64_US | X64_A | X64_D | X64_PS));
  h.Write64(pd + 5 * 8, MakeX64Entry(0x70202000ull, X64_P | X64_RW | X64_US | X64_A | X64_D | X64_PS));

  // 1 GiB huge page (aligned at pdpt[3], misaligned at pdpt[4])
  h.Write64(pdpt + 3 * 8, MakeX64Entry(0x80000000ull, X64_P | X64_RW | X64_A | X64_D | X64_PS));
  h.Write64(pdpt + 4 * 8, MakeX64Entry(0x80400000ull, X64_P | X64_RW | X64_A | X64_D | X64_PS));

  // Reserved PML4E with PS=1 at pml4[2]
  h.Write64(pml4 + 2 * 8, MakeX64Entry(0x80000000ull, X64_P | X64_RW | X64_US | X64_PS));

  // Canonical negative kernel VA (pml4[511])
  const uint64_t pdpt_hi = 0x304000ull;
  h.Write64(pml4 + 511 * 8, MakeX64Entry(pdpt_hi, X64_P | X64_RW));
  h.Write64(pdpt_hi + 510 * 8, MakeX64Entry(0xC0000000ull, X64_P | X64_RW | X64_A | X64_D | X64_PS));

  // Hierarchical permission restriction branch: pml4[3] -> pdpt_h -> pd_h -> pt_h
  // pml4[3]: RW=0 (forces RO), US=1, NX=0
  // pdpt_h[0]: RW=1, US=1, NX=1 (forces NX!)
  // pdpt_h[1]: RW=1, US=0 (forces supervisor-only!), NX=0
  const uint64_t pdpt_h = 0x305000ull;
  const uint64_t pd_h0  = 0x306000ull;
  const uint64_t pt_h0  = 0x307000ull;
  const uint64_t pd_h1  = 0x308000ull;
  const uint64_t pt_h1  = 0x309000ull;
  h.Write64(pml4 + 3 * 8, MakeX64Entry(pdpt_h, X64_P | X64_US)); // RW=0!
  h.Write64(pdpt_h + 0 * 8, MakeX64Entry(pd_h0, X64_P | X64_RW | X64_US | X64_NX));
  h.Write64(pd_h0  + 0 * 8, MakeX64Entry(pt_h0, X64_P | X64_RW | X64_US));
  h.Write64(pt_h0  + 0 * 8, MakeX64Entry(0x60030000ull, X64_P | X64_RW | X64_US | X64_A | X64_D));
  h.Write64(pdpt_h + 1 * 8, MakeX64Entry(pd_h1, X64_P | X64_RW)); // US=0!
  h.Write64(pd_h1  + 0 * 8, MakeX64Entry(pt_h1, X64_P | X64_RW | X64_US));
  h.Write64(pt_h1  + 0 * 8, MakeX64Entry(0x60031000ull, X64_P | X64_RW | X64_US | X64_A | X64_D));

  WalkReq r;
  r.fmt = FMT_X64; r.satp_mode = MODE_SV48; r.satp_root_pa = pml4;

  // idx 0: 4K U-mode R/W/X
  r.va = base_va | (0ull << 12) | 0x456ull; r.priv = PRIV_U; r.kind = KIND_FETCH;
  auto res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x60010456ull && res.pbmt == 0 &&
        res.attr == 0x7 && res.pte_reads == 4,
        "x86-64 4K U-mode fetch + G/A/D");
  r.kind = KIND_STORE;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x60010456ull, "x86-64 4K U-mode store");

  // idx 0 from S-mode: fetch faults (SMEP), load needs SUM
  r.priv = PRIV_S; r.kind = KIND_FETCH;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 12, "x86-64 S-mode fetch on U/S=1 page faults");
  r.kind = KIND_LOAD; r.sum = false;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13, "x86-64 S-mode load on U/S=1 with SUM=0 faults");
  r.sum = true;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x60010456ull, "x86-64 S-mode load on U/S=1 with SUM=1 ok");
  r.sum = false;

  // idx 1: NX=1 blocks fetch, allows load/store, PCD=1 -> NC(1)
  r.va = base_va | (1ull << 12) | 0x111ull; r.priv = PRIV_U; r.kind = KIND_FETCH;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 12, "x86-64 NX=1 blocks fetch");
  r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x60011111ull && res.pbmt == 1,
        "x86-64 NX=1 allows load + PCD=1 -> NC");

  // idx 2: R/W=0 blocks store, allows load
  r.va = base_va | (2ull << 12) | 0x222ull; r.priv = PRIV_U; r.kind = KIND_STORE;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 15, "x86-64 R/W=0 blocks store");
  r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x60012222ull, "x86-64 R/W=0 allows load");

  // idx 3: U/S=0 blocks U-mode, allows S-mode R/W/X
  r.va = base_va | (3ull << 12) | 0x333ull; r.priv = PRIV_U; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13, "x86-64 U/S=0 blocks U-mode");
  r.priv = PRIV_S; r.kind = KIND_FETCH;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x60013333ull, "x86-64 U/S=0 allows S-mode fetch");

  // idx 4: P=0 -> page fault
  r.va = base_va | (4ull << 12); r.priv = PRIV_U; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13, "x86-64 P=0 page fault");

  // idx 5 & 6: A=0 / D=0 Svade faults
  uint32_t ad_before = h.dut.o_ad_fault_ctr;
  r.va = base_va | (5ull << 12); r.priv = PRIV_U; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13 && res.pte_writes == 0 &&
        h.dut.o_ad_fault_ctr == ad_before + 1,
        "x86-64 A=0 raises Svade fault with 0 writes");
  r.va = base_va | (6ull << 12) | 0x050ull; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x60016050ull, "x86-64 A=1 D=0 allows load");
  r.kind = KIND_STORE;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 15 && res.pte_writes == 0,
        "x86-64 A=1 D=0 raises Svade store fault");

  // 2 MiB large page & misaligned 2 MiB
  r.va = (1ull << 39) | (2ull << 30) | (4ull << 21) | 0x198765ull;
  r.priv = PRIV_U; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x70398765ull && res.level == 1 && res.pte_reads == 3,
        "x86-64 2 MiB large page");
  r.va = (1ull << 39) | (2ull << 30) | (5ull << 21) | 0x100ull;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13, "x86-64 misaligned 2 MiB large page faults");

  // 1 GiB huge page & misaligned 1 GiB
  r.va = (1ull << 39) | (3ull << 30) | 0x23456789ull;
  r.priv = PRIV_S; r.kind = KIND_STORE;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0xA3456789ull && res.level == 2 && res.pte_reads == 2,
        "x86-64 1 GiB huge page");
  r.va = (1ull << 39) | (4ull << 30) | 0x100ull;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 15, "x86-64 misaligned 1 GiB huge page faults");

  // PML4E PS=1 reserved fault
  r.va = (2ull << 39) | 0x100ull; r.priv = PRIV_U; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13, "x86-64 PML4E PS=1 reserved faults");

  // Canonical negative VA vs non-canonical VA
  r.va = 0xFFFFFFFF80001234ull; r.priv = PRIV_S; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0xC0001234ull, "x86-64 canonical negative kernel VA");
  r.va = 0x0000800000000000ull; r.priv = PRIV_U; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13 && res.pte_reads == 0,
        "x86-64 non-canonical VA faults with 0 PTE reads");

  // Hierarchical R/W=0, NX=1, U/S=0
  r.va = (3ull << 39) | 0x077ull; r.priv = PRIV_U; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x60030077ull, "x86-64 hier RW=0/NX=1 allows U load");
  r.kind = KIND_STORE;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 15, "x86-64 hier PML4 RW=0 blocks store");
  r.kind = KIND_FETCH;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 12, "x86-64 hier PDPT NX=1 blocks fetch");

  r.va = (3ull << 39) | (1ull << 30) | 0x088ull; r.priv = PRIV_U; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13, "x86-64 hier PDPT U/S=0 blocks U load");
  r.priv = PRIV_S; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x60031088ull, "x86-64 hier PDPT U/S=0 allows S load");

  // Nested G-stage (V=1, hgatp Sv39x4) with x86-64 PML4-4K VS-stage!
  const uint64_t g_root = 0x00900000ull;
  const uint64_t g_l1   = 0x00904000ull;
  MapGStage2M(h, g_root, g_l1, 0x00200000ull, 0x02200000ull, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D);
  MapGStage2M(h, g_root, g_l1, 0x00600000ull, 0x06600000ull, RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D);

  const uint64_t g_pml4 = 0x00200000ull;
  const uint64_t g_pdpt = 0x00201000ull;
  const uint64_t g_pd   = 0x00202000ull;
  const uint64_t g_pt   = 0x00203000ull;
  h.Write64(0x02200000ull + 2 * 8, MakeX64Entry(g_pdpt, X64_P | X64_RW | X64_US));
  h.Write64(0x02201000ull + 3 * 8, MakeX64Entry(g_pd,   X64_P | X64_RW | X64_US));
  h.Write64(0x02202000ull + 4 * 8, MakeX64Entry(g_pt,   X64_P | X64_RW | X64_US));
  h.Write64(0x02203000ull + 5 * 8, MakeX64Entry(0x00623000ull, X64_P | X64_RW | X64_US | X64_A | X64_D));
  // Implicit VS-PTE G-stage fault: pd[6] points to unmapped GPA 0x00B0_0000
  h.Write64(0x02202000ull + 6 * 8, MakeX64Entry(0x00B00000ull, X64_P | X64_RW | X64_US));

  WalkReq gr;
  gr.v = true; gr.fmt = FMT_X64; gr.satp_mode = MODE_SV48; gr.satp_root_pa = g_pml4;
  gr.hgatp_mode = MODE_SV39; gr.hgatp_root_pa = g_root;
  gr.priv = PRIV_U; gr.kind = KIND_FETCH;
  gr.va = (2ull << 39) | (3ull << 30) | (4ull << 21) | (5ull << 12) | 0x999ull;
  res = h.Walk(gr);
  Check(res.ok && !res.fault && res.pa == 0x06623999ull,
        "x86-64 nested G-stage 4-level walk translates VA -> GPA -> HPA");

  gr.kind = KIND_STORE;
  gr.va = (2ull << 39) | (3ull << 30) | (6ull << 21) | (7ull << 12) | 0x100ull;
  res = h.Walk(gr);
  Check(res.ok && res.fault && res.guest && res.cause == 23 &&
        res.htval == ((0x00B00000ull + 7 * 8) >> 2) && res.htinst == 0x3000ull,
        "x86-64 nested G-stage implicit VS-PTE fault -> cause 23 + exact htval + htinst=0x3000");
}

void RunReservedFormatSuite(PtwHarness& h) {
  WalkReq r;
  r.fmt = FMT_RSVD; r.satp_mode = MODE_SV48; r.satp_root_pa = 0x100000ull;
  r.va = 0x0000000000001000ull; r.priv = PRIV_U; r.kind = KIND_LOAD;
  auto res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13 && res.pte_reads == 0,
        "Reserved format 2'b11 paged load raises fault 13 with 0 PTE reads");

  r.kind = KIND_FETCH;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 12 && res.pte_reads == 0,
        "Reserved format 2'b11 paged fetch raises fault 12 with 0 PTE reads");

  r.satp_mode = MODE_BARE;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.bare && res.pa == r.va,
        "Reserved format 2'b11 Bare mode still passes through");
}

void RunDualFormatSvaduSuite(PtwHarness& h) {
  // =========================================================================
  // Part A: x86-64 PML4-4K Hardware Atomic Svadu A/D (leaf A/D + non-leaf A)
  // =========================================================================
  h.ram.clear();
  const uint64_t pml4 = 0x400000ull;
  const uint64_t pdpt = 0x401000ull;
  const uint64_t pd   = 0x402000ull;
  const uint64_t pt   = 0x403000ull;

  const uint64_t base_va = (1ull << 39) | (2ull << 30) | (3ull << 21);
  // Non-leaf entries initially have A=0!
  h.Write64(pml4 + 1 * 8, MakeX64Entry(pdpt, X64_P | X64_RW | X64_US));
  h.Write64(pdpt + 2 * 8, MakeX64Entry(pd,   X64_P | X64_RW | X64_US));
  h.Write64(pd   + 3 * 8, MakeX64Entry(pt,   X64_P | X64_RW | X64_US));

  // PT leaves (all initially A=0, D=0):
  // idx 0: full RWX U/S page
  h.Write64(pt + 0 * 8, MakeX64Entry(0x61010000ull, X64_P | X64_RW | X64_US));
  // idx 1: fresh RWX U/S page for direct store (A=0, D=0 -> A=1, D=1)
  h.Write64(pt + 1 * 8, MakeX64Entry(0x61011000ull, X64_P | X64_RW | X64_US));
  // idx 2: fresh RX U/S page (RW=0, A=0, D=0)
  h.Write64(pt + 2 * 8, MakeX64Entry(0x61012000ull, X64_P | X64_US));
  // idx 3: NX=1 page (A=0, D=0)
  h.Write64(pt + 3 * 8, MakeX64Entry(0x61013000ull, X64_P | X64_RW | X64_US | X64_NX));
  // idx 4: supervisor-only U/S=0 page (A=0, D=0)
  h.Write64(pt + 4 * 8, MakeX64Entry(0x61014000ull, X64_P | X64_RW));
  // idx 5: Svade control leaf (A=0, D=0)
  h.Write64(pt + 5 * 8, MakeX64Entry(0x61015000ull, X64_P | X64_RW | X64_US));

  // 2 MiB large page (aligned at pd[4], misaligned at pd[5]: bit 13 set, since bit 12 is PAT!), A=0, D=0
  h.Write64(pd + 4 * 8, MakeX64Entry(0x71200000ull, X64_P | X64_RW | X64_US | X64_PS));
  h.Write64(pd + 5 * 8, MakeX64Entry(0x71202000ull, X64_P | X64_RW | X64_US | X64_PS));

  // Separate faulting branch with A=0 non-leaf entries to prove faulting walk
  // NEVER touches non-leaf A or leaf A/D!
  const uint64_t pdpt_f = 0x404000ull;
  const uint64_t pd_f   = 0x405000ull;
  const uint64_t pt_f   = 0x406000ull;
  h.Write64(pml4   + 2 * 8, MakeX64Entry(pdpt_f, X64_P | X64_US)); // hier RW=0, A=0
  h.Write64(pdpt_f + 0 * 8, MakeX64Entry(pd_f,   X64_P | X64_RW | X64_US | X64_NX)); // hier NX=1, A=0
  h.Write64(pd_f   + 0 * 8, MakeX64Entry(pt_f,   X64_P | X64_RW | X64_US)); // A=0
  h.Write64(pt_f   + 0 * 8, MakeX64Entry(0x61020000ull, X64_P | X64_RW | X64_US)); // A=0, D=0
  h.Write64(pt_f   + 1 * 8, MakeX64Entry(0x61021000ull, X64_RW | X64_US)); // P=0!

  WalkReq r;
  r.fmt = FMT_X64; r.satp_mode = MODE_SV48; r.satp_root_pa = pml4;
  r.priv = PRIV_U; r.adue = true;

  // 1. Faulting branch FIRST: store (hier RW=0), fetch (hier NX=1), load (P=0)
  //    MUST all fault with 0 writes and leave ALL non-leaf A=0 and leaf A/D=0!
  r.va = (2ull << 39) | 0x100ull; r.kind = KIND_STORE;
  auto res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 15 && res.pte_writes == 0 &&
        (h.Read64(pml4 + 2 * 8) & X64_A) == 0 && (h.Read64(pt_f + 0 * 8) & (X64_A | X64_D)) == 0,
        "x86-64 Svadu store fault (hier RW=0) emits 0 PTE writes (non-leaf & leaf untouched)");

  r.kind = KIND_FETCH;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 12 && res.pte_writes == 0 &&
        (h.Read64(pdpt_f + 0 * 8) & X64_A) == 0 && (h.Read64(pt_f + 0 * 8) & X64_A) == 0,
        "x86-64 Svadu fetch fault (hier NX=1) emits 0 PTE writes");

  r.va = (2ull << 39) | (1ull << 12) | 0x010ull; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13 && res.pte_writes == 0 &&
        (h.Read64(pml4 + 2 * 8) & X64_A) == 0 && (h.Read64(pd_f + 0 * 8) & X64_A) == 0,
        "x86-64 Svadu P=0 leaf fault emits 0 PTE writes (non-leaf A remains 0)");

  // 2. Authorized x86-64 load (adue=1) sets A=1 on PML4E, PDPTE, PDE, AND leaf (D stays 0!)
  r.va = base_va | (0ull << 12) | 0x123ull; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x61010123ull && res.pte_writes == 4 &&
        (h.Read64(pml4 + 1 * 8) & (X64_A | X64_D)) == X64_A &&
        (h.Read64(pdpt + 2 * 8) & (X64_A | X64_D)) == X64_A &&
        (h.Read64(pd   + 3 * 8) & (X64_A | X64_D)) == X64_A &&
        (h.Read64(pt   + 0 * 8) & (X64_A | X64_D)) == X64_A &&
        (res.attr & 3) == 0x2,
        "x86-64 Svadu load atomically sets A=1 on PML4/PDPT/PD/PT (D=0 everywhere)");

  // 3. Subsequent store on idx 0: non-leafs already A=1 -> only 1 CAS write setting leaf D=1!
  r.kind = KIND_STORE;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x61010123ull && res.pte_writes == 1 &&
        (h.Read64(pt + 0 * 8) & (X64_A | X64_D)) == (X64_A | X64_D) &&
        (res.attr & 3) == 0x3,
        "x86-64 Svadu store sets leaf D=1 in 1 CAS write (non-leafs already A=1)");

  // 4. Direct store on fresh idx 1 (A=0, D=0) -> sets BOTH A=1 and D=1 in 1 CAS write!
  r.va = base_va | (1ull << 12) | 0x456ull; r.kind = KIND_STORE;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x61011456ull && res.pte_writes == 1 &&
        (h.Read64(pt + 1 * 8) & (X64_A | X64_D)) == (X64_A | X64_D),
        "x86-64 Svadu direct store sets A=1 & D=1 atomically");

  // 5. Leaf fault checks on authorized non-leafs: RW=0 store, NX=1 fetch, U/S=0 U-load, misaligned 2M
  r.va = base_va | (2ull << 12) | 0x020ull; r.kind = KIND_STORE;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 15 && res.pte_writes == 0 &&
        (h.Read64(pt + 2 * 8) & (X64_A | X64_D)) == 0,
        "x86-64 Svadu store to RW=0 leaf faults with 0 writes");

  r.kind = KIND_FETCH; // Authorized fetch on idx 2 (RW=0, NX=0) sets A=1, keeps D=0
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x61012020ull && res.pte_writes == 1 &&
        (h.Read64(pt + 2 * 8) & (X64_A | X64_D)) == X64_A,
        "x86-64 Svadu fetch sets A=1 and keeps D=0");

  r.va = base_va | (3ull << 12) | 0x030ull; r.kind = KIND_FETCH;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 12 && res.pte_writes == 0 &&
        (h.Read64(pt + 3 * 8) & X64_A) == 0,
        "x86-64 Svadu fetch on NX=1 leaf faults with 0 writes");

  r.va = base_va | (4ull << 12) | 0x040ull; r.priv = PRIV_U; r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13 && res.pte_writes == 0 &&
        (h.Read64(pt + 4 * 8) & X64_A) == 0,
        "x86-64 Svadu U-mode load on U/S=0 leaf faults with 0 writes");

  // 6. 2 MiB aligned store sets A/D; misaligned 2 MiB store faults with 0 writes
  r.va = (1ull << 39) | (2ull << 30) | (4ull << 21) | 0x10055ull; r.kind = KIND_STORE;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x71210055ull && res.level == 1 && res.pte_writes == 1 &&
        (h.Read64(pd + 4 * 8) & (X64_A | X64_D)) == (X64_A | X64_D),
        "x86-64 Svadu 2 MiB large page store sets A=1 & D=1");

  r.va = (1ull << 39) | (2ull << 30) | (5ull << 21) | 0x100ull; r.kind = KIND_STORE;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 15 && res.pte_writes == 0 &&
        (h.Read64(pd + 5 * 8) & (X64_A | X64_D)) == 0,
        "x86-64 Svadu misaligned 2 MiB page faults with 0 writes");

  // 7. Svade (adue=0) still faults with 0 writes on idx 5
  r.adue = false; r.va = base_va | (5ull << 12); r.kind = KIND_LOAD;
  res = h.Walk(r);
  Check(res.ok && res.fault && res.cause == 13 && res.pte_writes == 0 &&
        (h.Read64(pt + 5 * 8) & X64_A) == 0,
        "x86-64 Svade (adue=0) preserves page fault with 0 writes");

  // 8. PG16K disabled cleanly for x86-64 4K guest format even when pg16k_en_i=1!
  r.adue = true; r.pg16k = true;
  r.va = base_va | (5ull << 12) | 0x789ull; r.kind = KIND_STORE;
  res = h.Walk(r);
  Check(res.ok && !res.fault && res.pa == 0x61015789ull && res.pte_writes == 1 &&
        (h.Read64(pt + 5 * 8) & (X64_A | X64_D)) == (X64_A | X64_D),
        "x86-64 Svadu 4K walk ignores pg16k_en_i=1 cleanly");
  r.pg16k = false;

  // =========================================================================
  // Part B: ARMv8 VMSAv8-4K Hardware AF (pte[10]) & DBM (pte[51] -> AP[2]=0)
  // =========================================================================
  h.ram.clear();
  const uint64_t l0 = 0x500000ull;
  const uint64_t l1 = 0x501000ull;
  const uint64_t l2 = 0x502000ull;
  const uint64_t l3 = 0x503000ull;
  const uint64_t arm_va = (2ull << 39) | (3ull << 30) | (4ull << 21);

  h.Write64(l0 + 2 * 8, MakeArmTable(l1));
  h.Write64(l1 + 3 * 8, MakeArmTable(l2));
  h.Write64(l2 + 4 * 8, MakeArmTable(l3));

  // idx 0: AP=01 (U/S-RW), AF=0 -> load sets AF=1
  h.Write64(l3 + 0 * 8, MakeArmLeaf(0x41010000ull, false, ARM_AP_USRW, 0, 0));
  // idx 1: AP=11 (U/S-RO), AF=0, DBM=0 -> load sets AF=1 (keeps AP[2]=1); store faults!
  h.Write64(l3 + 1 * 8, MakeArmLeaf(0x41011000ull, false, ARM_AP_USRO, 0, 0));
  // idx 2: AP=11 (U/S-RO), AF=1, DBM=1 -> load leaves AP[2]=1; store clears AP[2]=0!
  h.Write64(l3 + 2 * 8, MakeArmLeaf(0x41012000ull, false, ARM_AP_USRO, 0, ARM_AF | ARM_DBM));
  // idx 3: AP=11 (U/S-RO), AF=0, DBM=1 -> direct store sets AF=1 AND clears AP[2]=0!
  h.Write64(l3 + 3 * 8, MakeArmLeaf(0x41013000ull, false, ARM_AP_USRO, 0, ARM_DBM));
  // idx 4: AP=10 (S-RO), AF=0, DBM=1 -> U-mode store faults (0 writes); S-mode store promotes!
  h.Write64(l3 + 4 * 8, MakeArmLeaf(0x41014000ull, false, ARM_AP_SRO,  0, ARM_DBM));
  // idx 5: AP=11 (U/S-RO), AF=0, DBM=1 -> fetch sets ONLY AF=1 (MUST keep AP[2]=1!)
  h.Write64(l3 + 5 * 8, MakeArmLeaf(0x41015000ull, false, ARM_AP_USRO, 0, ARM_DBM));
  // idx 6: AP=01 (U/S-RW), AF=0, UXN=1 -> U-fetch faults with 0 writes!
  h.Write64(l3 + 6 * 8, MakeArmLeaf(0x41016000ull, false, ARM_AP_USRW, 0, ARM_UXN));
  // idx 7: Svade (adue=0) control on AP=11, AF=1, DBM=1
  h.Write64(l3 + 7 * 8, MakeArmLeaf(0x41017000ull, false, ARM_AP_USRO, 0, ARM_AF | ARM_DBM));

  // Hierarchical APTable[1]=1 (forced RO) branch with DBM=1 leaf!
  const uint64_t l1_ro = 0x504000ull;
  const uint64_t l2_ro = 0x505000ull;
  const uint64_t l3_ro = 0x506000ull;
  h.Write64(l0    + 5 * 8, MakeArmTable(l1_ro, ARM_APT_RO)); // APTable[1] = 1!
  h.Write64(l1_ro + 0 * 8, MakeArmTable(l2_ro));
  h.Write64(l2_ro + 0 * 8, MakeArmTable(l3_ro));
  h.Write64(l3_ro + 0 * 8, MakeArmLeaf(0x41020000ull, false, ARM_AP_USRO, 0, ARM_DBM)); // AF=0, AP[2]=1, DBM=1!

  // Misaligned 2 MiB block with AP=11, DBM=1
  h.Write64(l2 + 5 * 8, MakeArmLeaf(0x51201000ull, true, ARM_AP_USRO, 0, ARM_AF | ARM_DBM));

  WalkReq ar;
  ar.fmt = FMT_ARM8; ar.satp_mode = MODE_SV48; ar.satp_root_pa = l0;
  ar.priv = PRIV_U; ar.adue = true;

  // 1. Hardware AF update on AP=01 (RW) load
  ar.va = arm_va | (0ull << 12) | 0x111ull; ar.kind = KIND_LOAD;
  res = h.Walk(ar);
  Check(res.ok && !res.fault && res.pa == 0x41010111ull && res.pte_writes == 1 &&
        (h.Read64(l3 + 0 * 8) & ARM_AF) == ARM_AF,
        "ARMv8 adue=1 load sets AF=1 atomically");

  // 2. Truly RO page (DBM=0): store faults with 0 writes (AF stays 0); load sets AF=1 keeping AP[2]=1
  ar.va = arm_va | (1ull << 12) | 0x222ull; ar.kind = KIND_STORE;
  res = h.Walk(ar);
  Check(res.ok && res.fault && res.cause == 15 && res.pte_writes == 0 &&
        (h.Read64(l3 + 1 * 8) & ARM_AF) == 0 && ((h.Read64(l3 + 1 * 8) >> 7) & 1) == 1,
        "ARMv8 adue=1 store on AP[2]=1, DBM=0 faults (cause 15, 0 writes)");

  ar.kind = KIND_LOAD;
  res = h.Walk(ar);
  Check(res.ok && !res.fault && res.pa == 0x41011222ull && res.pte_writes == 1 &&
        (h.Read64(l3 + 1 * 8) & ARM_AF) == ARM_AF && ((h.Read64(l3 + 1 * 8) >> 7) & 1) == 1,
        "ARMv8 adue=1 load on RO (DBM=0) sets AF=1 and preserves AP[2]=1");

  // 3. Clean DBM=1 page (idx 2, AF=1, AP[2]=1):
  //    Load -> 0 writes, AP[2] stays 1, perms.W=1, attr.D=0!
  //    S-mode store with SUM=0 -> faults with 0 writes, AP[2] stays 1!
  //    U-mode store -> 1 CAS write clearing AP[2]->0, perms.W=1, attr.D=1!
  ar.va = arm_va | (2ull << 12) | 0x333ull; ar.priv = PRIV_U; ar.kind = KIND_LOAD;
  res = h.Walk(ar);
  Check(res.ok && !res.fault && res.pa == 0x41012333ull && res.pte_writes == 0 &&
        ((h.Read64(l3 + 2 * 8) >> 7) & 1) == 1 && (res.perms & 4) != 0 && (res.attr & 1) == 0,
        "ARMv8 adue=1 load on clean DBM=1 keeps AP[2]=1 (W=1, D=0, 0 writes)");

  ar.priv = PRIV_S; ar.sum = false; ar.kind = KIND_STORE;
  res = h.Walk(ar);
  Check(res.ok && res.fault && res.cause == 15 && res.pte_writes == 0 &&
        ((h.Read64(l3 + 2 * 8) >> 7) & 1) == 1,
        "ARMv8 adue=1 S-mode store on U-page DBM=1 with SUM=0 faults (0 writes)");

  ar.priv = PRIV_U; ar.kind = KIND_STORE;
  res = h.Walk(ar);
  Check(res.ok && !res.fault && res.pa == 0x41012333ull && res.pte_writes == 1 &&
        ((h.Read64(l3 + 2 * 8) >> 7) & 1) == 0 && (h.Read64(l3 + 2 * 8) & ARM_AF) == ARM_AF &&
        (res.perms & 4) != 0 && (res.attr & 1) == 1,
        "ARMv8 adue=1 store on DBM=1 atomically clears AP[2]=0 (dirty promoted)");

  // 4. Direct store on AF=0, AP[2]=1, DBM=1 (idx 3) sets AF=1 AND clears AP[2]=0 in 1 CAS!
  ar.va = arm_va | (3ull << 12) | 0x444ull; ar.priv = PRIV_U; ar.kind = KIND_STORE;
  ar.pg16k = true; // also verify PG16K disabled for ARMv8 4K!
  res = h.Walk(ar);
  Check(res.ok && !res.fault && res.pa == 0x41013444ull && res.pte_writes == 1 &&
        (h.Read64(l3 + 3 * 8) & ARM_AF) == ARM_AF && ((h.Read64(l3 + 3 * 8) >> 7) & 1) == 0,
        "ARMv8 adue=1 direct store sets AF=1 + clears AP[2]=0 in 1 CAS (with pg16k_en=1)");
  ar.pg16k = false;

  // 5. S-RO + DBM=1 (idx 4): U-mode store faults (0 writes); S-mode store promotes!
  ar.va = arm_va | (4ull << 12) | 0x555ull; ar.priv = PRIV_U; ar.kind = KIND_STORE;
  res = h.Walk(ar);
  Check(res.ok && res.fault && res.cause == 15 && res.pte_writes == 0 &&
        ((h.Read64(l3 + 4 * 8) >> 7) & 1) == 1 && (h.Read64(l3 + 4 * 8) & ARM_AF) == 0,
        "ARMv8 adue=1 U-mode store on S-RO DBM=1 faults (0 writes)");

  ar.priv = PRIV_S; ar.kind = KIND_STORE;
  res = h.Walk(ar);
  Check(res.ok && !res.fault && res.pa == 0x41014555ull && res.pte_writes == 1 &&
        (h.Read64(l3 + 4 * 8) & ARM_AF) == ARM_AF && ((h.Read64(l3 + 4 * 8) >> 7) & 1) == 0,
        "ARMv8 adue=1 S-mode store on S-RO DBM=1 promotes AP[2]->0 & AF->1");

  // 6. Fetch on AF=0, AP[2]=1, DBM=1 (idx 5) sets ONLY AF=1 (AP[2] remains 1!)
  ar.va = arm_va | (5ull << 12) | 0x666ull; ar.priv = PRIV_U; ar.kind = KIND_FETCH;
  res = h.Walk(ar);
  Check(res.ok && !res.fault && res.pa == 0x41015666ull && res.pte_writes == 1 &&
        (h.Read64(l3 + 5 * 8) & ARM_AF) == ARM_AF && ((h.Read64(l3 + 5 * 8) >> 7) & 1) == 1,
        "ARMv8 adue=1 fetch on DBM=1 sets ONLY AF=1 and preserves AP[2]=1");

  // 7. UXN=1 fetch fault (idx 6) leaves AF=0 with 0 writes
  ar.va = arm_va | (6ull << 12) | 0x777ull; ar.priv = PRIV_U; ar.kind = KIND_FETCH;
  res = h.Walk(ar);
  Check(res.ok && res.fault && res.cause == 12 && res.pte_writes == 0 &&
        (h.Read64(l3 + 6 * 8) & ARM_AF) == 0,
        "ARMv8 adue=1 UXN=1 fetch fault emits 0 writes (AF stays 0)");

  // 8. CRITICAL: Hierarchical APTable[1]=1 (RO) MUST REFUSE DBM=1 store promotion!
  ar.va = (5ull << 39) | 0x099ull; ar.priv = PRIV_U; ar.kind = KIND_STORE;
  res = h.Walk(ar);
  Check(res.ok && res.fault && res.cause == 15 && res.pte_writes == 0 &&
        (h.Read64(l3_ro + 0 * 8) & ARM_AF) == 0 && ((h.Read64(l3_ro + 0 * 8) >> 7) & 1) == 1,
        "ARMv8 adue=1 hierarchical APTable[1]=1 REFUSES DBM=1 store promotion (cause 15, 0 writes)");

  // 9. Misaligned 2 MiB block with DBM=1 faults with 0 writes
  ar.va = (2ull << 39) | (3ull << 30) | (5ull << 21) | 0x100ull; ar.priv = PRIV_U; ar.kind = KIND_STORE;
  res = h.Walk(ar);
  Check(res.ok && res.fault && res.cause == 15 && res.pte_writes == 0 &&
        ((h.Read64(l2 + 5 * 8) >> 7) & 1) == 1,
        "ARMv8 adue=1 misaligned 2 MiB DBM=1 block faults with 0 writes");

  // 10. Svade (adue=0) control on AP[2]=1, DBM=1 -> store faults with 0 writes
  ar.adue = false; ar.va = arm_va | (7ull << 12); ar.priv = PRIV_U; ar.kind = KIND_STORE;
  res = h.Walk(ar);
  Check(res.ok && res.fault && res.cause == 15 && res.pte_writes == 0 &&
        ((h.Read64(l3 + 7 * 8) >> 7) & 1) == 1,
        "ARMv8 Svade (adue=0) store on DBM=1 faults with 0 writes");

  // =========================================================================
  // Part C: Nested G-Stage (V=1, hgatp Sv39x4) + Dual-Format Svadu/DBM
  //         including RO / Clean Host Guest-PTE Page -> Guest Store Fault 23!
  // =========================================================================
  h.ram.clear();
  const uint64_t g_root = 0x00A00000ull; // 16 KiB aligned
  const uint64_t g_l1   = 0x00A04000ull;
  // GPA 0x0020_0000 -> HPA 0x0120_0000 (RW, A=1, D=1: writable guest PT pages)
  MapGStage2M(h, g_root, g_l1, 0x00200000ull, 0x01200000ull, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D);
  // GPA 0x0040_0000 -> HPA 0x0140_0000 (RO: W=0! read-only guest PT pages!)
  MapGStage2M(h, g_root, g_l1, 0x00400000ull, 0x01400000ull, RV_V | RV_R | RV_U | RV_A);
  // GPA 0x0060_0000 -> HPA 0x0160_0000 (RW clean: W=1, D=0!)
  MapGStage2M(h, g_root, g_l1, 0x00600000ull, 0x01600000ull, RV_V | RV_R | RV_W | RV_U | RV_A);
  // GPA 0x0080_0000 -> HPA 0x0880_0000 (guest data region RWX, A=1, D=1)
  MapGStage2M(h, g_root, g_l1, 0x00800000ull, 0x08800000ull, RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D);

  // x86-64 guest tables in RW GPA 0x0020_0000 (HPA 0x0120_0000)
  const uint64_t g_pml4 = 0x00200000ull;
  const uint64_t g_pdpt = 0x00201000ull;
  const uint64_t g_pd   = 0x00202000ull;
  const uint64_t g_pt_rw = 0x00203000ull; // inside RW G-stage page (HPA 0x0120_3000)
  const uint64_t g_pt_ro = 0x00403000ull; // inside RO G-stage page (HPA 0x0140_3000)
  const uint64_t g_pt_cl = 0x00603000ull; // inside D=0 G-stage page (HPA 0x0160_3000)
  h.Write64(0x01200000ull + 1 * 8, MakeX64Entry(g_pdpt, X64_P | X64_RW | X64_US | X64_A));
  h.Write64(0x01201000ull + 2 * 8, MakeX64Entry(g_pd,   X64_P | X64_RW | X64_US | X64_A));
  h.Write64(0x01202000ull + 3 * 8, MakeX64Entry(g_pt_rw, X64_P | X64_RW | X64_US | X64_A));
  h.Write64(0x01202000ull + 4 * 8, MakeX64Entry(g_pt_ro, X64_P | X64_RW | X64_US | X64_A));
  h.Write64(0x01202000ull + 5 * 8, MakeX64Entry(g_pt_cl, X64_P | X64_RW | X64_US | X64_A));

  // RW guest PT leaf: A=0, D=0
  h.Write64(0x01203000ull + 0 * 8, MakeX64Entry(0x00810000ull, X64_P | X64_RW | X64_US));
  // RO guest PT leaves: idx 0 has A=0, D=0; idx 1 has A=1, D=0
  h.Write64(0x01403000ull + 0 * 8, MakeX64Entry(0x00811000ull, X64_P | X64_RW | X64_US));
  h.Write64(0x01403000ull + 1 * 8, MakeX64Entry(0x00812000ull, X64_P | X64_RW | X64_US | X64_A));
  // Clean (G-stage D=0) guest PT leaf: A=0, D=0
  h.Write64(0x01603000ull + 0 * 8, MakeX64Entry(0x00813000ull, X64_P | X64_RW | X64_US));

  WalkReq gr;
  gr.v = true; gr.fmt = FMT_X64; gr.satp_mode = MODE_SV48; gr.satp_root_pa = g_pml4;
  gr.hgatp_mode = MODE_SV39; gr.hgatp_root_pa = g_root;
  gr.priv = PRIV_U; gr.vs_adue = true; gr.adue = false;

  // 1. Nested x86-64 Svadu in RW guest PT page: load sets A=1, store sets D=1!
  gr.va = (1ull << 39) | (2ull << 30) | (3ull << 21) | (0ull << 12) | 0x321ull;
  gr.kind = KIND_LOAD;
  res = h.Walk(gr);
  Check(res.ok && !res.fault && res.pa == 0x08810321ull && res.pte_writes == 1 &&
        (h.Read64(0x01203000ull + 0 * 8) & (X64_A | X64_D)) == X64_A,
        "Nested G-stage x86-64 Svadu load sets guest A=1 in RW PT page");

  gr.kind = KIND_STORE;
  res = h.Walk(gr);
  Check(res.ok && !res.fault && res.pa == 0x08810321ull && res.pte_writes == 1 &&
        (h.Read64(0x01203000ull + 0 * 8) & (X64_A | X64_D)) == (X64_A | X64_D),
        "Nested G-stage x86-64 Svadu store sets guest D=1 in RW PT page");

  // 2. Nested x86-64 Svadu in G-stage READ-ONLY guest PT page:
  //    Guest LOAD on A=0 -> MUST raise Guest Store Page Fault (cause=23, htinst=0x3020, 0 writes)!
  gr.va = (1ull << 39) | (2ull << 30) | (4ull << 21) | (0ull << 12) | 0x100ull;
  gr.kind = KIND_LOAD;
  res = h.Walk(gr);
  Check(res.ok && res.fault && res.guest && res.cause == 23 &&
        res.htval == (g_pt_ro >> 2) && res.htinst == 0x3020ull && res.pte_writes == 0 &&
        (h.Read64(0x01403000ull + 0 * 8) & X64_A) == 0,
        "Nested G-stage RO PT page on x86-64 guest load (A=0) raises Guest Store Fault 23 + htinst=0x3020");

  //    Guest LOAD on A=1 (already accessed) in same RO PT page -> SUCCEEDS (0 writes)!
  gr.va = (1ull << 39) | (2ull << 30) | (4ull << 21) | (1ull << 12) | 0x200ull;
  gr.kind = KIND_LOAD;
  res = h.Walk(gr);
  Check(res.ok && !res.fault && res.pa == 0x08812200ull && res.pte_writes == 0,
        "Nested G-stage RO PT page allows x86-64 guest load when guest A=1 already set");

  //    Guest STORE on A=1, D=0 in same RO PT page -> Guest Store Page Fault 23 + htinst=0x3020!
  gr.kind = KIND_STORE;
  res = h.Walk(gr);
  Check(res.ok && res.fault && res.guest && res.cause == 23 &&
        res.htval == ((g_pt_ro + 8) >> 2) && res.htinst == 0x3020ull && res.pte_writes == 0 &&
        (h.Read64(0x01403000ull + 1 * 8) & X64_D) == 0,
        "Nested G-stage RO PT page on x86-64 guest store (D=0) raises Guest Store Fault 23");

  // 3. Nested x86-64 Svadu in G-stage CLEAN (W=1, D=0) guest PT page:
  //    Host adue=0 -> Guest Store Page Fault 23 (0 writes)!
  //    Host adue=1 -> Host sets G-stage D=1 AND guest sets A=1 -> SUCCEEDS!
  gr.va = (1ull << 39) | (2ull << 30) | (5ull << 21) | (0ull << 12) | 0x300ull;
  gr.kind = KIND_LOAD; gr.adue = false;
  res = h.Walk(gr);
  Check(res.ok && res.fault && res.guest && res.cause == 23 &&
        res.htval == (g_pt_cl >> 2) && res.htinst == 0x3020ull && res.pte_writes == 0,
        "Nested G-stage D=0 PT page (host adue=0) raises Guest Store Fault 23");

  gr.adue = true;
  res = h.Walk(gr);
  Check(res.ok && !res.fault && res.pa == 0x08813300ull && res.pte_writes == 2 &&
        (h.Read64(0x01603000ull + 0 * 8) & X64_A) == X64_A,
        "Nested G-stage D=0 PT page (host adue=1) atomically updates G-stage D=1 + guest A=1");

  // 4. Nested ARMv8 DBM in G-stage RO guest PT page -> Guest Store Page Fault 23!
  const uint64_t g_arm_l0 = 0x00208000ull;
  const uint64_t g_arm_l1 = 0x00209000ull;
  const uint64_t g_arm_l2 = 0x0020A000ull;
  const uint64_t g_arm_l3_ro = 0x00408000ull; // inside G-stage RO page (HPA 0x0140_8000)!
  h.Write64(0x01208000ull + 0 * 8, MakeArmTable(g_arm_l1));
  h.Write64(0x01209000ull + 0 * 8, MakeArmTable(g_arm_l2));
  h.Write64(0x0120A000ull + 0 * 8, MakeArmTable(g_arm_l3_ro));
  h.Write64(0x01408000ull + 0 * 8, MakeArmLeaf(0x00814000ull, false, ARM_AP_USRO, 0, ARM_AF | ARM_DBM));

  gr.fmt = FMT_ARM8; gr.satp_root_pa = g_arm_l0; gr.adue = false; gr.vs_adue = true;
  gr.va = 0x0000000000000444ull; gr.kind = KIND_STORE;
  res = h.Walk(gr);
  Check(res.ok && res.fault && res.guest && res.cause == 23 &&
        res.htval == (g_arm_l3_ro >> 2) && res.htinst == 0x3020ull && res.pte_writes == 0 &&
        ((h.Read64(0x01408000ull + 0 * 8) >> 7) & 1) == 1,
        "Nested G-stage RO PT page on ARMv8 DBM store raises Guest Store Fault 23 + htinst=0x3020");
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  PtwHarness h;
  h.Reset();

  RunRvSv48Suite(h);
  RunArmv8Suite(h);
  RunX86_64Suite(h);
  RunReservedFormatSuite(h);
  RunDualFormatSvaduSuite(h);

  std::printf("tb_w4_v30_dual_ptw: %d PASS, %d FAIL\n", g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}
