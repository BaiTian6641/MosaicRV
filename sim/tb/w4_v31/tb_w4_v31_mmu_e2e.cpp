// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/w4_v31/tb_w4_v31_mmu_e2e.cpp -- W4 Chimera-Omni v3.1 Phase 1C End-to-End
// 4-Architecture Unified MMU Testbench & H0 == H1 Bit-Exact Parity Verifier.
//
// Exercises `mosaic_mmu_v31` (u_pmask_i/d0/d1 + u_hier_mmu + u_ptw2) with a
// real memory-backed page-table walker port (including Svadu atomic CAS) on:
//   - H0: behavioral 1-cycle sync-read SRAM (`w4_sram_1rw_ics55` fallback)
//   - H1: `-DUSE_ICS55_SRAM_MACROS` linked with unmodified official vendor
//         `ics55_ecos_sram_128x64_m4_vt2.v` under Verilator `--timing`
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <unordered_map>

#include "Vmosaic_mmu_v31.h"

namespace {

constexpr uint8_t KIND_LOAD  = 0;
constexpr uint8_t KIND_STORE = 1;
constexpr uint8_t KIND_FETCH = 2;

constexpr uint8_t PRIV_U = 0;
constexpr uint8_t PRIV_S = 1;
constexpr uint8_t PRIV_M = 3;

constexpr uint8_t MODE_BARE = 0;
constexpr uint8_t MODE_SV39 = 8;
constexpr uint8_t MODE_SV48 = 9;
constexpr uint8_t MODE_SV57 = 10;

constexpr uint8_t FMT_RV   = 0;
constexpr uint8_t FMT_ARM8 = 1;
constexpr uint8_t FMT_X64  = 2;

constexpr uint8_t FEXT_LEGACY = 0;
constexpr uint8_t FEXT_ARMV8  = 1;
constexpr uint8_t FEXT_PML4   = 2;
constexpr uint8_t FEXT_PML5   = 3;
constexpr uint8_t FEXT_PAE32  = 4;
constexpr uint8_t FEXT_LA64   = 5;

constexpr uint8_t PG_4K   = 0;
constexpr uint8_t PG_16K  = 1;
constexpr uint8_t PG_64K  = 2;
constexpr uint8_t PG_2M   = 3;
constexpr uint8_t PG_32M  = 4;
constexpr uint8_t PG_1G   = 5;
constexpr uint8_t PG_512M = 6;
constexpr uint8_t PG_512G = 7;

constexpr uint8_t VAW_39B  = 0;
constexpr uint8_t VAW_48B  = 1;
constexpr uint8_t VAW_57B  = 2;
constexpr uint8_t VAW_32BU = 3;

constexpr uint8_t HIT_L1     = 0;
constexpr uint8_t HIT_L2     = 1;
constexpr uint8_t HIT_PTW    = 2;
constexpr uint8_t HIT_BYPASS = 3;

// RISC-V PTE flags
constexpr uint64_t RV_V       = 1ull << 0;
constexpr uint64_t RV_R       = 1ull << 1;
constexpr uint64_t RV_W       = 1ull << 2;
constexpr uint64_t RV_X       = 1ull << 3;
constexpr uint64_t RV_U       = 1ull << 4;
constexpr uint64_t RV_G       = 1ull << 5;
constexpr uint64_t RV_A       = 1ull << 6;
constexpr uint64_t RV_D       = 1ull << 7;
constexpr uint64_t RV_PBMT_NC = 1ull << 61;
constexpr uint64_t RV_PBMT_IO = 2ull << 61;
constexpr uint64_t RV_NAPOT   = 1ull << 63;

inline uint64_t MakeRvPte(uint64_t pa, uint64_t flags) {
  return (((pa >> 12) & 0xFFFFFFFFFFFull) << 10) | flags;
}

// x86 PTE flags
constexpr uint64_t X86_P      = 1ull << 0;
constexpr uint64_t X86_RW     = 1ull << 1;
constexpr uint64_t X86_US     = 1ull << 2;
constexpr uint64_t X86_PWT    = 1ull << 3;
constexpr uint64_t X86_PCD    = 1ull << 4;
constexpr uint64_t X86_A      = 1ull << 5;
constexpr uint64_t X86_D      = 1ull << 6;
constexpr uint64_t X86_PS     = 1ull << 7;
constexpr uint64_t X86_PAT_4K = 1ull << 7;
constexpr uint64_t X86_G      = 1ull << 8;
constexpr uint64_t X86_PAT_PS = 1ull << 12;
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
constexpr uint64_t ARM_NG       = 1ull << 11;
constexpr uint64_t ARM_DBM      = 1ull << 51;
constexpr uint64_t ARM_PXN      = 1ull << 53;
constexpr uint64_t ARM_UXN      = 1ull << 54;
constexpr uint64_t ARM_APT_RO   = 1ull << 62;

inline uint64_t MakeArmTable(uint64_t next_pa, uint64_t tbl_flags = 0) {
  return (next_pa & 0x0000FFFFFFFFF000ull) | ARM_TBL_PAGE | tbl_flags;
}

inline uint64_t MakeArmLeaf(uint64_t pa, bool is_block, uint64_t ap,
                            uint64_t attr_indx = 0, uint64_t extra = ARM_AF | ARM_NG) {
  return (pa & 0x0000FFFFFFFFF000ull) | (is_block ? ARM_BLOCK : ARM_TBL_PAGE) |
         ((attr_indx & 0x7ull) << 2) | ap | extra;
}

// LoongArch64 PTE helpers
constexpr uint64_t LA_V      = 1ull << 0;
constexpr uint64_t LA_D      = 1ull << 1;
constexpr uint64_t LA_PLV0   = 0ull << 2;
constexpr uint64_t LA_PLV3   = 3ull << 2;
constexpr uint64_t LA_MAT_IO = 0ull << 4;
constexpr uint64_t LA_MAT_CC = 1ull << 4;
constexpr uint64_t LA_MAT_NC = 2ull << 4;
constexpr uint64_t LA_G_4K   = 1ull << 6;
constexpr uint64_t LA_HUGE   = 1ull << 6;
constexpr uint64_t LA_P      = 1ull << 7;
constexpr uint64_t LA_W      = 1ull << 8;
constexpr uint64_t LA_G_HUGE = 1ull << 12;
constexpr uint64_t LA_NR     = 1ull << 61;
constexpr uint64_t LA_NX     = 1ull << 62;
constexpr uint64_t LA_RPLV   = 1ull << 63;

inline uint64_t MakeLaDir(uint64_t next_pa) {
  return next_pa & 0x0000FFFFFFFFF000ull;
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

struct CsrState {
  uint8_t  satp_mode = MODE_SV48;
  uint64_t satp_root_pa = 0;
  uint16_t satp_asid = 1;
  uint8_t  vsatp_mode = MODE_BARE;
  uint64_t vsatp_root_pa = 0;
  uint16_t vsatp_asid = 1;
  uint8_t  hgatp_mode = MODE_BARE;
  uint64_t hgatp_root_pa = 0;
  uint16_t hgatp_vmid = 1;
  bool     pg16k_en = false;
  bool     pg16k_split = false;
  bool     hs_pg16k = false;
  bool     vs_pg16k = false;
  bool     g_pg16k = false;
  bool     adue = false;
  bool     vs_adue = false;
  bool     sse_en = false;
  bool     vs_sse_en = false;
  uint8_t  guest_fmt = FMT_RV;
  uint8_t  fmt_ext = FEXT_LEGACY;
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
  bool     tval_preserve_tag = false;
};

struct Req {
  uint64_t va = 0;
  uint8_t  kind = KIND_LOAD;
  uint8_t  perm_kind = 3; // same as kind
  uint8_t  priv = PRIV_U;
  bool     v = false;
  bool     tid = false;
  bool     sum = false;
  bool     mxr = false;
  bool     vs_sum = false;
  bool     vs_mxr = false;
  bool     pbmte = true;
  bool     vs_pbmte = true;
  bool     ss_op = false;
  bool     pmask_en = false;
  uint8_t  pmlen = 0;
};

struct Rsp {
  bool     valid = false;
  uint64_t pa = 0;
  bool     fault = false;
  uint8_t  cause = 0;
  uint64_t tval = 0;
  uint64_t raw_va = 0;
  uint64_t masked_va = 0;
  bool     va_masked = false;
  uint8_t  pbmt = 0;
  uint8_t  perms = 0;
  bool     bare = false;
  bool     pte_ss = false;
  bool     guest = false;
  uint64_t htval = 0;
  uint64_t htinst = 0;
  uint8_t  pg_sz = 0;
  uint8_t  va_width = 0;
  uint8_t  hit_level = 0;
  int      cycles = 0;
  int      l2_lat = -1;
  bool     l2_sup = false;
  uint32_t pte_reads = 0;
  uint32_t pte_writes = 0;
  uint32_t cas_cmps = 0;
};

struct Harness {
  VerilatedContext ctx;
  Vmosaic_mmu_v31 dut;
  std::unordered_map<uint64_t, uint64_t> ram;

  int checks = 0;
  int fails = 0;
  uint64_t cycle = 0;
  uint64_t sig_hash = 0xcbf29ce484222325ULL;

  // Real memory-backed PTE responder with configurable latency & CAS peer fault hook
  int      mem_lat = 1;
  bool     mem_inflight = false;
  int      mem_cnt = 0;
  bool     mem_is_we = false;
  uint64_t mem_addr = 0;
  uint64_t mem_wdata = 0;
  uint8_t  mem_wstrb = 0;
  uint32_t total_pte_reads = 0;
  uint32_t total_pte_writes = 0;
  uint32_t total_cas_cmps = 0;

  // Optional one-shot peer modification injected right before a CAS compare-read
  bool     inject_peer_race = false;
  uint64_t peer_race_addr = 0;
  uint64_t peer_race_val = 0;

  // Optional PTE-port backpressure & continuous valid/ready protocol monitor
  bool     force_pte_ready_low = false;
  bool     prev_pte_valid = false;
  bool     prev_pte_ready = false;
  bool     prev_pte_we = false;
  uint64_t prev_pte_addr = 0;
  uint64_t prev_pte_wdata = 0;
  uint8_t  prev_pte_wstrb = 0;
  uint32_t proto_violations = 0;

  Harness(int argc, char** argv) : ctx(), dut(&ctx) {
    ctx.commandArgs(argc, argv);
    reset_dut();
  }

  void hash_mix(uint64_t v) {
    sig_hash ^= v;
    sig_hash *= 0x100000001b3ULL;
  }

  void check(bool cond, const std::string& msg) {
    ++checks;
    if (!cond) {
      ++fails;
      std::fprintf(stderr, "FAIL [cyc=%llu]: %s\n",
                   static_cast<unsigned long long>(cycle), msg.c_str());
    }
  }

  void Write64(uint64_t addr, uint64_t val) { ram[addr & ~7ull] = val; }
  uint64_t Read64(uint64_t addr) const {
    auto it = ram.find(addr & ~7ull);
    return (it == ram.end()) ? 0ull : it->second;
  }

  void apply_csrs(const CsrState& c) {
    dut.satp_mode_i       = c.satp_mode;
    dut.satp_ppn_i        = (c.satp_root_pa >> 12) & 0xFFFFFFFFFFFull;
    dut.satp_asid_i       = c.satp_asid;
    dut.vsatp_mode_i      = c.vsatp_mode;
    dut.vsatp_ppn_i       = (c.vsatp_root_pa >> 12) & 0xFFFFFFFFFFFull;
    dut.vsatp_asid_i      = c.vsatp_asid;
    dut.hgatp_mode_i      = c.hgatp_mode;
    dut.hgatp_ppn_i       = (c.hgatp_root_pa >> 12) & 0xFFFFFFFFFFFull;
    dut.hgatp_vmid_i      = c.hgatp_vmid;
    dut.pg16k_en_i        = c.pg16k_en ? 1 : 0;
    dut.pg16k_split_en_i  = c.pg16k_split ? 1 : 0;
    dut.hs_pg16k_en_i     = c.hs_pg16k ? 1 : 0;
    dut.vs_pg16k_en_i     = c.vs_pg16k ? 1 : 0;
    dut.g_pg16k_en_i      = c.g_pg16k ? 1 : 0;
    dut.adue_en_i         = c.adue ? 1 : 0;
    dut.vs_adue_en_i      = c.vs_adue ? 1 : 0;
    dut.svvptc_en_i       = 1;
    dut.sse_en_i          = c.sse_en ? 1 : 0;
    dut.vs_sse_en_i       = c.vs_sse_en ? 1 : 0;
    dut.hptw_guest_fmt_i  = c.guest_fmt;
    dut.hptw_fmt_ext_i    = c.fmt_ext;
    dut.x86_cr0_wp_i      = c.x86_cr0_wp ? 1 : 0;
    dut.arm_granule_i     = c.arm_granule;
    dut.arm_ttbr1_en_i    = c.arm_ttbr1_en ? 1 : 0;
    dut.arm_ttbr1_ppn_i   = (c.arm_ttbr1_root_pa >> 12) & 0xFFFFFFFFFFFull;
    dut.arm_t0sz_i        = c.arm_t0sz;
    dut.arm_t1sz_i        = c.arm_t1sz;
    dut.mem_attr_lut_i    = c.mem_attr_lut;
    dut.mem_attr_lut_en_i = c.mem_attr_lut_en ? 1 : 0;
    dut.la_pwcl_i         = c.la_pwcl;
    dut.la_pwch_i         = c.la_pwch;
    dut.tval_preserve_tag_i = c.tval_preserve_tag ? 1 : 0;
  }

  void clear_inputs() {
    apply_csrs(CsrState{});

    dut.i_req_valid_i = 0; dut.i_va_i = 0; dut.i_priv_i = PRIV_U; dut.i_v_i = 0;
    dut.i_tid_i = 0; dut.i_sum_i = 0; dut.i_mxr_i = 0; dut.i_vs_sum_i = 0;
    dut.i_vs_mxr_i = 0; dut.i_pbmte_i = 1; dut.i_vs_pbmte_i = 1;
    dut.i_pmask_en_i = 0; dut.i_pmlen_i = 0; dut.i_cancel_i = 0;
    dut.i_rsp_ready_i = 1;

    dut.d0_req_valid_i = 0; dut.d0_va_i = 0; dut.d0_kind_i = KIND_LOAD;
    dut.d0_perm_kind_i = 3; dut.d0_priv_i = PRIV_U; dut.d0_v_i = 0;
    dut.d0_tid_i = 0; dut.d0_sum_i = 0; dut.d0_mxr_i = 0; dut.d0_vs_sum_i = 0;
    dut.d0_vs_mxr_i = 0; dut.d0_pbmte_i = 1; dut.d0_vs_pbmte_i = 1;
    dut.d0_ss_op_i = 0; dut.d0_pmask_en_i = 0; dut.d0_pmlen_i = 0;
    dut.d0_cancel_i = 0; dut.d0_rsp_ready_i = 1;

    dut.d1_req_valid_i = 0; dut.d1_va_i = 0; dut.d1_kind_i = KIND_LOAD;
    dut.d1_perm_kind_i = 3; dut.d1_priv_i = PRIV_U; dut.d1_v_i = 0;
    dut.d1_tid_i = 0; dut.d1_sum_i = 0; dut.d1_mxr_i = 0; dut.d1_vs_sum_i = 0;
    dut.d1_vs_mxr_i = 0; dut.d1_pbmte_i = 1; dut.d1_vs_pbmte_i = 1;
    dut.d1_pmask_en_i = 0; dut.d1_pmlen_i = 0;

    dut.pmp_fill_valid_i = 1; dut.pmp_fill_rwx_i = 7;
    dut.pmp_fill_l_i = 0; dut.pmp_fill_m_i = 1;

    dut.pte_req_ready_i = 1;
    dut.pte_rsp_valid_i = 0;
    dut.pte_rsp_rdata_i = 0;
    dut.pte_rsp_fault_i = 0;

    dut.tid_tag_en_i = 0;
    dut.sfence_valid_i = 0; dut.sfence_va_i = 0; dut.sfence_has_va_i = 0;
    dut.sfence_asid_i = 0; dut.sfence_has_asid_i = 0;
    dut.hfence_vvma_valid_i = 0; dut.hfence_vvma_va_i = 0;
    dut.hfence_vvma_has_va_i = 0; dut.hfence_vvma_asid_i = 0;
    dut.hfence_vvma_has_asid_i = 0; dut.hfence_vvma_vmid_i = 0;
    dut.hfence_gvma_valid_i = 0; dut.hfence_gvma_gpa_i = 0;
    dut.hfence_gvma_has_gpa_i = 0; dut.hfence_gvma_vmid_i = 0;
    dut.hfence_gvma_has_vmid_i = 0;
    dut.satp_write_i = 0; dut.pmp_csr_flush_i = 0;
    dut.tid_flush_valid_i = 0; dut.tid_flush_id_i = 0;
    dut.flush_all_i = 0;
  }

  void advance(uint64_t delta) {
    uint64_t target = ctx.time() + delta;
    while (dut.eventsPending()) {
      uint64_t nxt = dut.nextTimeSlot();
      if (nxt > target) break;
      ctx.time(nxt);
      dut.eval();
    }
    ctx.time(target);
    dut.eval();
  }

  void tick() {
    // Pre-edge PTE memory port servicing
    if (mem_inflight && mem_cnt == 0) {
      dut.pte_rsp_valid_i = 1;
      dut.pte_rsp_fault_i = 0;
      if (mem_is_we) {
        dut.pte_rsp_rdata_i = 0;
      } else {
        dut.pte_rsp_rdata_i = Read64(mem_addr);
      }
    } else {
      dut.pte_rsp_valid_i = 0;
      dut.pte_rsp_rdata_i = 0;
      dut.pte_rsp_fault_i = 0;
    }
    dut.pte_req_ready_i = (mem_inflight || force_pte_ready_low) ? 0 : 1;
    dut.eval();

    if (!dut.rst && prev_pte_valid && !prev_pte_ready) {
      if (!dut.pte_req_valid_o ||
          (dut.pte_req_we_o != (prev_pte_we ? 1 : 0)) ||
          (dut.pte_req_addr_o != prev_pte_addr) ||
          (dut.pte_req_wdata_o != prev_pte_wdata) ||
          (dut.pte_req_wstrb_o != prev_pte_wstrb)) {
        ++proto_violations;
      }
    }
    prev_pte_valid = !dut.rst && (dut.pte_req_valid_o != 0);
    prev_pte_ready = (dut.pte_req_ready_i != 0);
    prev_pte_we    = (dut.pte_req_we_o != 0);
    prev_pte_addr  = dut.pte_req_addr_o;
    prev_pte_wdata = dut.pte_req_wdata_o;
    prev_pte_wstrb = dut.pte_req_wstrb_o;

    bool req_acc  = dut.pte_req_valid_o && dut.pte_req_ready_i;
    bool rsp_done = dut.pte_rsp_valid_i && dut.pte_rsp_ready_o;
    bool     s_we    = dut.pte_req_we_o;
    uint64_t s_addr  = dut.pte_req_addr_o;
    uint64_t s_wdata = dut.pte_req_wdata_o;
    uint8_t  s_wstrb = dut.pte_req_wstrb_o;

    dut.clk = 0;
    dut.eval();
    advance(200);
    dut.clk = 1;
    dut.eval();
    advance(300); // > Trcqx (77.4ps) for official ICS55 SRAM behavioral .v
    dut.clk = 0;
    dut.eval();
    advance(100);
    ++cycle;

    if (rsp_done) {
      if (mem_is_we) {
        Write64(mem_addr, mem_wdata);
      }
      mem_inflight = false;
      mem_cnt = 0;
    } else if (mem_inflight && mem_cnt > 0) {
      --mem_cnt;
    }

    if (req_acc) {
      mem_inflight = true;
      mem_cnt      = (mem_lat > 0) ? (mem_lat - 1) : 0;
      mem_is_we    = s_we;
      mem_addr     = s_addr;
      mem_wdata    = s_wdata;
      mem_wstrb    = s_wstrb;
      if (s_we) {
        ++total_pte_writes;
      } else if (s_wstrb == 0xFF) {
        ++total_cas_cmps;
        if (inject_peer_race && ((s_addr & ~7ull) == (peer_race_addr & ~7ull))) {
          Write64(peer_race_addr, peer_race_val);
          inject_peer_race = false;
        }
      } else {
        ++total_pte_reads;
      }
    }
  }

  void reset_dut() {
    clear_inputs();
    mem_inflight = false;
    mem_cnt = 0;
    inject_peer_race = false;
    force_pte_ready_low = false;
    prev_pte_valid = false;
    prev_pte_ready = false;
    dut.rst = 1;
    for (int i = 0; i < 3; ++i) tick();
    dut.rst = 0;
    tick();
  }

  void drive_i(const Req& r, bool valid) {
    dut.i_req_valid_i = valid ? 1 : 0;
    dut.i_va_i        = r.va;
    dut.i_priv_i      = r.priv;
    dut.i_v_i         = r.v ? 1 : 0;
    dut.i_tid_i       = r.tid ? 1 : 0;
    dut.i_sum_i       = r.sum ? 1 : 0;
    dut.i_mxr_i       = r.mxr ? 1 : 0;
    dut.i_vs_sum_i    = r.vs_sum ? 1 : 0;
    dut.i_vs_mxr_i    = r.vs_mxr ? 1 : 0;
    dut.i_pbmte_i     = r.pbmte ? 1 : 0;
    dut.i_vs_pbmte_i  = r.vs_pbmte ? 1 : 0;
    dut.i_pmask_en_i  = r.pmask_en ? 1 : 0;
    dut.i_pmlen_i     = r.pmlen;
  }

  void drive_d0(const Req& r, bool valid) {
    dut.d0_req_valid_i = valid ? 1 : 0;
    dut.d0_va_i        = r.va;
    dut.d0_kind_i      = r.kind;
    dut.d0_perm_kind_i = r.perm_kind;
    dut.d0_priv_i      = r.priv;
    dut.d0_v_i         = r.v ? 1 : 0;
    dut.d0_tid_i       = r.tid ? 1 : 0;
    dut.d0_sum_i       = r.sum ? 1 : 0;
    dut.d0_mxr_i       = r.mxr ? 1 : 0;
    dut.d0_vs_sum_i    = r.vs_sum ? 1 : 0;
    dut.d0_vs_mxr_i    = r.vs_mxr ? 1 : 0;
    dut.d0_pbmte_i     = r.pbmte ? 1 : 0;
    dut.d0_vs_pbmte_i  = r.vs_pbmte ? 1 : 0;
    dut.d0_ss_op_i     = r.ss_op ? 1 : 0;
    dut.d0_pmask_en_i  = r.pmask_en ? 1 : 0;
    dut.d0_pmlen_i     = r.pmlen;
  }

  void drive_d1(const Req& r, bool valid) {
    dut.d1_req_valid_i = valid ? 1 : 0;
    dut.d1_va_i        = r.va;
    dut.d1_kind_i      = r.kind;
    dut.d1_perm_kind_i = r.perm_kind;
    dut.d1_priv_i      = r.priv;
    dut.d1_v_i         = r.v ? 1 : 0;
    dut.d1_tid_i       = r.tid ? 1 : 0;
    dut.d1_sum_i       = r.sum ? 1 : 0;
    dut.d1_mxr_i       = r.mxr ? 1 : 0;
    dut.d1_vs_sum_i    = r.vs_sum ? 1 : 0;
    dut.d1_vs_mxr_i    = r.vs_mxr ? 1 : 0;
    dut.d1_pbmte_i     = r.pbmte ? 1 : 0;
    dut.d1_vs_pbmte_i  = r.vs_pbmte ? 1 : 0;
    dut.d1_pmask_en_i  = r.pmask_en ? 1 : 0;
    dut.d1_pmlen_i     = r.pmlen;
  }

  Rsp run_d0(const Req& r, int max_cyc = 300) {
    Rsp out;
    uint32_t r0 = total_pte_reads, w0 = total_pte_writes, c0 = total_cas_cmps;
    drive_d0(r, true);
    int wait = 0;
    while (wait < 40) {
      dut.eval();
      if (dut.d0_req_ready_o) break;
      tick();
      ++wait;
    }
    tick();
    drive_d0(r, false);

    int cyc = 1;
    int l2_start = -1;
    while (cyc <= max_cyc) {
      dut.eval();
      if (dut.o_l2_c1_accept && l2_start < 0) l2_start = cyc;
      if (dut.o_l2_rsp_valid && dut.o_l2_rsp_client == 1 && l2_start >= 0 && out.l2_lat < 0) {
        out.l2_lat = cyc - l2_start;
        out.l2_sup = (dut.o_l2_rsp_from_sup != 0);
      }
      if (dut.d0_rsp_valid_o) {
        out.valid      = true;
        out.pa         = dut.d0_rsp_pa_o;
        out.fault      = (dut.d0_rsp_fault_o != 0);
        out.cause      = dut.d0_rsp_cause_o;
        out.tval       = dut.d0_rsp_tval_o;
        out.raw_va     = dut.d0_rsp_raw_va_o;
        out.masked_va  = dut.d0_rsp_masked_va_o;
        out.va_masked  = (dut.d0_rsp_va_masked_o != 0);
        out.pbmt       = dut.d0_rsp_pbmt_o;
        out.perms      = dut.d0_rsp_perms_o;
        out.bare       = (dut.d0_rsp_bare_o != 0);
        out.pte_ss     = (dut.d0_rsp_pte_ss_o != 0);
        out.guest      = (dut.d0_rsp_guest_o != 0);
        out.htval      = dut.d0_rsp_htval_o;
        out.htinst     = dut.d0_rsp_htinst_o;
        out.pg_sz      = dut.d0_rsp_pg_sz_o;
        out.va_width   = dut.d0_rsp_va_width_o;
        out.hit_level  = dut.d0_rsp_hit_level_o;
        out.cycles     = cyc;
        out.pte_reads  = total_pte_reads - r0;
        out.pte_writes = total_pte_writes - w0;
        out.cas_cmps   = total_cas_cmps - c0;
        hash_mix(out.pa);
        hash_mix(out.tval);
        hash_mix(out.raw_va);
        hash_mix(out.masked_va);
        hash_mix(out.htval ^ (static_cast<uint64_t>(out.htinst) << 8));
        hash_mix((static_cast<uint64_t>(out.fault) << 0) |
                 (static_cast<uint64_t>(out.cause) << 1) |
                 (static_cast<uint64_t>(out.pbmt) << 8) |
                 (static_cast<uint64_t>(out.pg_sz) << 12) |
                 (static_cast<uint64_t>(out.va_width) << 16) |
                 (static_cast<uint64_t>(out.hit_level) << 20) |
                 (static_cast<uint64_t>(out.guest) << 24) |
                 (static_cast<uint64_t>(out.bare) << 25));
        tick(); // consume response
        return out;
      }
      tick();
      ++cyc;
    }
    return out;
  }

  Rsp run_i(const Req& r, int max_cyc = 300) {
    Rsp out;
    uint32_t r0 = total_pte_reads, w0 = total_pte_writes, c0 = total_cas_cmps;
    drive_i(r, true);
    int wait = 0;
    while (wait < 40) {
      dut.eval();
      if (dut.i_req_ready_o) break;
      tick();
      ++wait;
    }
    tick();
    drive_i(r, false);

    int cyc = 1;
    int l2_start = -1;
    while (cyc <= max_cyc) {
      dut.eval();
      if (dut.o_l2_c0_accept && l2_start < 0) l2_start = cyc;
      if (dut.o_l2_rsp_valid && dut.o_l2_rsp_client == 0 && l2_start >= 0 && out.l2_lat < 0) {
        out.l2_lat = cyc - l2_start;
        out.l2_sup = (dut.o_l2_rsp_from_sup != 0);
      }
      if (dut.i_rsp_valid_o) {
        out.valid      = true;
        out.pa         = dut.i_rsp_pa_o;
        out.fault      = (dut.i_rsp_fault_o != 0);
        out.cause      = dut.i_rsp_cause_o;
        out.tval       = dut.i_rsp_tval_o;
        out.raw_va     = dut.i_rsp_raw_va_o;
        out.masked_va  = dut.i_rsp_masked_va_o;
        out.va_masked  = (dut.i_rsp_va_masked_o != 0);
        out.pbmt       = dut.i_rsp_pbmt_o;
        out.perms      = dut.i_rsp_perms_o;
        out.bare       = (dut.i_rsp_bare_o != 0);
        out.pte_ss     = (dut.i_rsp_pte_ss_o != 0);
        out.guest      = (dut.i_rsp_guest_o != 0);
        out.htval      = dut.i_rsp_htval_o;
        out.htinst     = dut.i_rsp_htinst_o;
        out.pg_sz      = dut.i_rsp_pg_sz_o;
        out.va_width   = dut.i_rsp_va_width_o;
        out.hit_level  = dut.i_rsp_hit_level_o;
        out.cycles     = cyc;
        out.pte_reads  = total_pte_reads - r0;
        out.pte_writes = total_pte_writes - w0;
        out.cas_cmps   = total_cas_cmps - c0;
        hash_mix(out.pa ^ 0xA5A5A5A5ULL);
        hash_mix((static_cast<uint64_t>(out.fault) << 0) |
                 (static_cast<uint64_t>(out.cause) << 1) |
                 (static_cast<uint64_t>(out.pg_sz) << 8) |
                 (static_cast<uint64_t>(out.hit_level) << 12));
        tick();
        return out;
      }
      tick();
      ++cyc;
    }
    return out;
  }

  int fire_sfence(bool has_va, uint64_t va, bool has_asid, uint16_t asid) {
    dut.sfence_valid_i    = 1;
    dut.sfence_has_va_i   = has_va ? 1 : 0;
    dut.sfence_va_i       = va;
    dut.sfence_has_asid_i = has_asid ? 1 : 0;
    dut.sfence_asid_i     = asid;
    tick();
    dut.sfence_valid_i = 0;
    int cyc = 1;
    while (dut.o_inv_busy && cyc < 300) { tick(); ++cyc; }
    return cyc;
  }

  int fire_hfence_vvma(bool has_va, uint64_t va, bool has_asid, uint16_t asid, uint16_t vmid) {
    dut.hfence_vvma_valid_i    = 1;
    dut.hfence_vvma_has_va_i   = has_va ? 1 : 0;
    dut.hfence_vvma_va_i       = va;
    dut.hfence_vvma_has_asid_i = has_asid ? 1 : 0;
    dut.hfence_vvma_asid_i     = asid;
    dut.hfence_vvma_vmid_i     = vmid;
    tick();
    dut.hfence_vvma_valid_i = 0;
    int cyc = 1;
    while (dut.o_inv_busy && cyc < 300) { tick(); ++cyc; }
    return cyc;
  }

  int fire_hfence_gvma(bool has_gpa, uint64_t gpa, bool has_vmid, uint16_t vmid) {
    dut.hfence_gvma_valid_i    = 1;
    dut.hfence_gvma_has_gpa_i  = has_gpa ? 1 : 0;
    dut.hfence_gvma_gpa_i      = gpa;
    dut.hfence_gvma_has_vmid_i = has_vmid ? 1 : 0;
    dut.hfence_gvma_vmid_i     = vmid;
    tick();
    dut.hfence_gvma_valid_i = 0;
    int cyc = 1;
    while (dut.o_inv_busy && cyc < 300) { tick(); ++cyc; }
    return cyc;
  }

  // Helper: map 64 disjoint 4K RV Sv57 pages to sweep all 32 leaves of L1-DTLB
  // Tree-PLRU cleanly while keeping L2 Superpage CAM & sets 0..63 intact!
  void evict_l1d_rv_sv57(uint64_t l4_root, uint64_t l3_ev, uint64_t l2_ev,
                         uint64_t l1_ev, uint64_t l0_ev, uint64_t idx4 = 50) {
    Write64(l4_root + idx4 * 8, MakeRvPte(l3_ev, RV_V));
    Write64(l3_ev + 0 * 8,      MakeRvPte(l2_ev, RV_V));
    Write64(l2_ev + 0 * 8,      MakeRvPte(l1_ev, RV_V));
    Write64(l1_ev + 0 * 8,      MakeRvPte(l0_ev, RV_V));
    for (uint64_t j = 0; j < 64; ++j) {
      Write64(l0_ev + (64 + j) * 8, MakeRvPte(0x90000000ull + (j << 12),
                                               RV_V | RV_R | RV_W | RV_U | RV_A | RV_D));
      Req rf;
      rf.va = (idx4 << 48) | ((64 + j) << 12);
      rf.priv = PRIV_U; rf.kind = KIND_LOAD;
      (void)run_d0(rf);
    }
  }

  // ==========================================================================
  // Suite 1: RV Sv57 (4K/2M/1G/512G), Svnapot 64K, PG16K, Svadu CAS, Supm/Ssnpm
  // ==========================================================================
  void suite1_riscv_sv57_and_pmask() {
    reset_dut();
    ram.clear();

    const uint64_t l4 = 0x00100000ull;
    const uint64_t l3 = 0x00101000ull;
    const uint64_t l2 = 0x00102000ull;
    const uint64_t l1 = 0x00103000ull;
    const uint64_t l0 = 0x00104000ull;
    const uint64_t l3_e = 0x00105000ull, l2_e = 0x00106000ull;
    const uint64_t l1_e = 0x00107000ull, l0_e = 0x00108000ull;

    // L4[0] -> L3
    Write64(l4 + 0 * 8, MakeRvPte(l3, RV_V));
    // L3[0] -> L2
    Write64(l3 + 0 * 8, MakeRvPte(l2, RV_V));
    // L3[1] -> 512G superpage leaf (PA base 0x0080_0000_0000, aligned to 512G = 1<<39)
    Write64(l3 + 1 * 8, MakeRvPte(0x008000000000ull, RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D));
    // L2[0] -> L1
    Write64(l2 + 0 * 8, MakeRvPte(l1, RV_V));
    // L2[2] -> 1G superpage leaf (PA base 0x01_4000_0000, aligned to 1G, NC)
    Write64(l2 + 2 * 8, MakeRvPte(0x0140000000ull, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D | RV_PBMT_NC));
    // L1[0] -> L0
    Write64(l1 + 0 * 8, MakeRvPte(l0, RV_V));
    // L1[3] -> 2M superpage leaf (PA base 0x02_0060_0000, aligned to 2M, IO)
    Write64(l1 + 3 * 8, MakeRvPte(0x0200600000ull, RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D | RV_PBMT_IO));
    // L0[1] -> 4K leaf (clean A=0, D=0 for Svadu CAS test!)
    Write64(l0 + 1 * 8, MakeRvPte(0x0300001000ull, RV_V | RV_R | RV_W | RV_X | RV_U));
    // L0[16..31] -> Svnapot 64K leaf (N=1, ppn[3:0]=4'b1000 -> PA base 0x03_0001_0000 + 0x8000)
    for (uint64_t k = 0; k < 16; ++k) {
      Write64(l0 + (16 + k) * 8,
              MakeRvPte(0x0300018000ull, RV_NAPOT | RV_V | RV_R | RV_W | RV_U | RV_A | RV_D));
    }
    // L0[32] -> Reserved Svnapot (N=1, ppn[3:0]=4'b0100 -> must fault & never install!)
    Write64(l0 + 32 * 8, MakeRvPte(0x0300024000ull, RV_NAPOT | RV_V | RV_R | RV_U | RV_A | RV_D));

    CsrState c;
    c.satp_mode = MODE_SV57;
    c.satp_root_pa = l4;
    c.satp_asid = 1;
    c.adue = true;
    apply_csrs(c);

    // 1A: 512G, 1G, 2M, Svnapot 64K superpages: 1 walk -> L1 1-cyc -> L2 SupCAM 3-cyc!
    struct SupCase {
      const char* name;
      uint64_t va0, va1, va2;
      uint64_t pa0, pa1, pa2;
      uint8_t  pg_sz;
      uint8_t  pbmt;
      uint32_t exp_reads;
    };
    const SupCase scases[] = {
      {"Sv57 512G", (1ull << 39) + 0x00123ull, (1ull << 39) + 0x123456789ull, (1ull << 39) + 0x7A5BC0456ull,
                    0x008000000123ull,          0x008123456789ull,             0x0087A5BC0456ull, PG_512G, 0, 2},
      {"Sv57 1G",   (2ull << 30) + 0x00011ull, (2ull << 30) + 0x23456789ull,  (2ull << 30) + 0x3FFF0999ull,
                    0x0140000011ull,            0x0163456789ull,               0x017FFF0999ull,   PG_1G,   1, 3},
      {"Sv57 2M",   (3ull << 21) + 0x00077ull, (3ull << 21) + 0x00123456ull,  (3ull << 21) + 0x001FE888ull,
                    0x0200600077ull,            0x0200723456ull,               0x02007FE888ull,   PG_2M,   2, 4},
      {"Sv57 64K",  (16ull << 12) + 0x00010ull,(16ull << 12) + 0x00007123ull, (16ull << 12) + 0x0000F456ull,
                    0x0300010010ull,            0x0300017123ull,               0x030001F456ull,   PG_64K,  0, 5},
    };
    for (const auto& sc : scases) {
      Req r; r.priv = PRIV_U; r.kind = KIND_LOAD; r.va = sc.va0;
      auto r0 = run_d0(r);
      check(r0.valid && !r0.fault && r0.hit_level == HIT_PTW && r0.pa == sc.pa0 &&
            r0.pg_sz == sc.pg_sz && r0.va_width == VAW_57B && r0.pbmt == sc.pbmt &&
            r0.pte_reads == sc.exp_reads,
            std::string("S1 ") + sc.name + ": initial PTW walk exact PA/pg_sz/va_width/pbmt");

      uint32_t walks_before = dut.o_ptw_walk_ctr;
      r.va = sc.va1;
      auto r1 = run_d0(r);
      check(r1.valid && !r1.fault && r1.hit_level == HIT_L1 && r1.cycles == 1 &&
            r1.pa == sc.pa1 && r1.pg_sz == sc.pg_sz && r1.pbmt == sc.pbmt &&
            dut.o_ptw_walk_ctr == walks_before,
            std::string("S1 ") + sc.name + ": offset 1 hits L1 in 1 cyc with 0 extra PTW walks");
    }

    // Evict L1-DTLB completely while preserving L2 Superpage CAM, then hit ALL 4 in L2 SupCAM in 3 cycles!
    evict_l1d_rv_sv57(l4, l3_e, l2_e, l1_e, l0_e);
    for (const auto& sc : scases) {
      uint32_t walks_before = dut.o_ptw_walk_ctr;
      uint32_t sup_before   = dut.o_l2_sup_hit_ctr;
      Req r; r.priv = PRIV_U; r.kind = KIND_LOAD; r.va = sc.va2;
      auto r2 = run_d0(r);
      check(r2.valid && !r2.fault && r2.hit_level == HIT_L2 && r2.l2_lat == 3 &&
            r2.l2_sup && r2.pa == sc.pa2 && r2.pg_sz == sc.pg_sz && r2.pbmt == sc.pbmt &&
            dut.o_ptw_walk_ctr == walks_before && dut.o_l2_sup_hit_ctr == sup_before + 1,
            std::string("S1 ") + sc.name + ": offset 2 hits L2 SupCAM in 3 cyc with 0 extra walks");
    }

    // Reserved Svnapot -> Page Fault, NEVER installed into L1/L2!
    {
      Req rb; rb.priv = PRIV_U; rb.kind = KIND_LOAD; rb.va = 32ull << 12;
      auto rf1 = run_d0(rb);
      auto rf2 = run_d0(rb);
      check(rf1.valid && rf1.fault && rf1.cause == 13 && rf2.fault && rf2.hit_level == HIT_PTW,
            "S1: reserved Svnapot faults and is NEVER cached");
    }

    // 1B: Svadu atomic A/D CAS + concurrent peer modification re-walk!
    {
      Req ra; ra.priv = PRIV_U; ra.kind = KIND_LOAD; ra.va = (1ull << 12) + 0x100;
      // Inject a concurrent peer change (sets G=1) right before CAS compare-read!
      inject_peer_race = true;
      peer_race_addr   = l0 + 1 * 8;
      peer_race_val    = MakeRvPte(0x0300001000ull, RV_V | RV_R | RV_W | RV_X | RV_U | RV_G);
      auto r_ld = run_d0(ra);
      check(r_ld.valid && !r_ld.fault && r_ld.pa == 0x0300001100ull &&
            r_ld.cas_cmps >= 2 && r_ld.pte_writes == 1 &&
            (Read64(l0 + 1 * 8) & (RV_G | RV_A | RV_D)) == (RV_G | RV_A),
            "S1: Svadu CAS re-walks on peer race, preserves peer G=1, sets A=1 only");

      // Store to same page (D=0 in L1/L2) MUST miss to PTW, set D=1 via CAS, then next store hits L1!
      ra.kind = KIND_STORE;
      auto r_st1 = run_d0(ra);
      check(r_st1.valid && !r_st1.fault && r_st1.hit_level == HIT_PTW &&
            r_st1.cas_cmps == 1 && r_st1.pte_writes == 1 &&
            (Read64(l0 + 1 * 8) & (RV_A | RV_D)) == (RV_A | RV_D),
            "S1: Svadu store to D=0 cached entry misses to PTW and atomically sets D=1");
      uint32_t w_before = dut.o_ptw_walk_ctr;
      auto r_st2 = run_d0(ra);
      check(r_st2.valid && !r_st2.fault && r_st2.hit_level == HIT_L1 && r_st2.cycles == 1 &&
            dut.o_ptw_walk_ctr == w_before,
            "S1: second store after D=1 refill hits L1 in 1 cycle");
    }

    // 1C: Supm / Ssnpm Pointer Masking (PMLEN=7/16, paged sign-ext vs Bare zero-ext, tval!)
    {
      // Paged Sv57 + PMLEN=7: tag 0xA8 in top 7 bits, bit 56=0 -> masks to 0x0000_0000_0000_1100 -> L1 hit!
      Req rp; rp.priv = PRIV_U; rp.kind = KIND_LOAD; rp.pmask_en = true; rp.pmlen = 7;
      rp.va = 0xA800000000001100ull;
      auto r_pm7 = run_d0(rp);
      check(r_pm7.valid && !r_pm7.fault && r_pm7.hit_level == HIT_L1 &&
            r_pm7.pa == 0x0300001100ull && r_pm7.va_masked &&
            r_pm7.raw_va == 0xA800000000001100ull &&
            r_pm7.masked_va == 0x0000000000001100ull &&
            r_pm7.tval == 0x0000000000001100ull,
            "S1: Supm PMLEN=7 paged sign-ext hits L1 & preserves raw_va vs masked tval");

      // Paged Sv48 + PMLEN=16 with negative kernel VA (bit 47=1, tag 0x5A3C -> 0xFFFF_8000_...):
      const uint64_t l3_48 = 0x00110000ull, l2_48 = 0x00111000ull;
      const uint64_t l1_48 = 0x00112000ull, l0_48 = 0x00113000ull;
      Write64(l3_48 + 256 * 8, MakeRvPte(l2_48, RV_V));
      Write64(l2_48 + 0 * 8,   MakeRvPte(l1_48, RV_V));
      Write64(l1_48 + 0 * 8,   MakeRvPte(l0_48, RV_V));
      Write64(l0_48 + 5 * 8,   MakeRvPte(0x0400005000ull, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D));
      CsrState c48 = c; c48.satp_mode = MODE_SV48; c48.satp_root_pa = l3_48; c48.satp_asid = 2;
      apply_csrs(c48);

      Req rp16; rp16.priv = PRIV_U; rp16.kind = KIND_LOAD; rp16.pmask_en = true; rp16.pmlen = 16;
      rp16.va = 0x5A3C800000005222ull; // bit 47=1 -> sign-extends to 0xFFFF_8000_0000_5222
      auto r_pm16 = run_d0(rp16);
      check(r_pm16.valid && !r_pm16.fault && r_pm16.pa == 0x0400005222ull &&
            r_pm16.masked_va == 0xFFFF800000005222ull &&
            r_pm16.raw_va == 0x5A3C800000005222ull &&
            r_pm16.tval == 0xFFFF800000005222ull,
            "S1: Supm PMLEN=16 paged sign-ext translates negative canonical Sv48 VA");

      // Non-canonical AFTER PMLEN=7 masking under Sv48 (bit 56=0, bit 47=1 -> 0x0000_8000_... non-canon!)
      Req rnc = rp16; rnc.pmlen = 7; rnc.va = 0xBC00800000005222ull;
      auto r_nc = run_d0(rnc);
      check(r_nc.valid && r_nc.fault && r_nc.cause == 13 && r_nc.pte_reads == 0 &&
            r_nc.masked_va == 0x0000800000005222ull &&
            r_nc.tval == 0x0000800000005222ull &&
            r_nc.raw_va == 0xBC00800000005222ull,
            "S1: non-canonical after PMLEN=7 mask faults with 0 PTE reads & Zjpm masked tval");

      // Bare mode + PMLEN=7/16: ZERO-extend (even when bit 56 or bit 47 is 1!) & NEVER install!
      CsrState cb = c48; cb.satp_mode = MODE_BARE;
      apply_csrs(cb);
      Req rbare; rbare.priv = PRIV_U; rbare.kind = KIND_LOAD; rbare.pmask_en = true; rbare.pmlen = 16;
      rbare.va = 0xDEADBEEF12345678ull; // bit 47=1 -> Bare ZERO-extends to 0x0000_BEEF_1234_5678!
      auto r_b = run_d0(rbare);
      check(r_b.valid && !r_b.fault && r_b.bare && r_b.hit_level == HIT_BYPASS &&
            r_b.pa == 0x0000BEEF12345678ull && r_b.pte_reads == 0,
            "S1: Bare mode + PMLEN=16 zero-extends (not sign-ext) & bypasses TLB");
    }

    // 1D: RISC-V PG16K (16K base in L2 SRAM + 32M superpage in L2 SupCAM)
    {
      reset_dut();
      ram.clear();
      const uint64_t r16_l2 = 0x00200000ull; // 16K aligned
      const uint64_t r16_l1 = 0x00204000ull;
      const uint64_t r16_l0 = 0x00208000ull;
      Write64(r16_l2 + 0 * 8, MakeRvPte(r16_l1, RV_V));
      Write64(r16_l1 + 0 * 8, MakeRvPte(r16_l0, RV_V));
      // 32M superpage at L1[2] (aligned to 32M = 1<<25)
      Write64(r16_l1 + 2 * 8, MakeRvPte(0x06000000ull, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D));
      // 16K base page at L0[5] (aligned to 16K = 1<<14)
      Write64(r16_l0 + 5 * 8, MakeRvPte(0x05004000ull, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D));
      // 64 eviction 16K pages at L0[64..127] (sets 64..127 don't collide with set 5!)
      for (uint64_t j = 0; j < 64; ++j) {
        Write64(r16_l0 + (64 + j) * 8, MakeRvPte(0x05100000ull + (j << 14),
                                                  RV_V | RV_R | RV_U | RV_A | RV_D));
      }
      CsrState c16; c16.satp_mode = MODE_SV39; c16.satp_root_pa = r16_l2;
      c16.pg16k_en = true; c16.satp_asid = 3;
      apply_csrs(c16);

      Req r_base; r_base.priv = PRIV_U; r_base.kind = KIND_LOAD; r_base.va = (5ull << 14) + 0x2345;
      auto b0 = run_d0(r_base);
      check(b0.valid && !b0.fault && b0.pa == 0x05006345ull && b0.pg_sz == PG_16K,
            "S1: PG16K 16K base page walk exact PA & pg_sz=16K");

      Req r_32m; r_32m.priv = PRIV_U; r_32m.kind = KIND_LOAD; r_32m.va = (2ull << 25) + 0x00123456;
      auto m0 = run_d0(r_32m);
      check(m0.valid && !m0.fault && m0.pa == 0x06123456ull && m0.pg_sz == PG_32M,
            "S1: PG16K 32M superpage walk exact PA & pg_sz=32M");

      for (uint64_t j = 0; j < 64; ++j) {
        Req re; re.priv = PRIV_U; re.kind = KIND_LOAD; re.va = ((64 + j) << 14);
        (void)run_d0(re);
      }
      uint32_t w0 = dut.o_ptw_walk_ctr;
      r_base.va = (5ull << 14) + 0x3ABC;
      auto b1 = run_d0(r_base);
      check(b1.valid && !b1.fault && b1.hit_level == HIT_L2 && !b1.l2_sup && b1.l2_lat == 3 &&
            b1.pa == 0x05007ABCull && dut.o_ptw_walk_ctr == w0,
            "S1: PG16K 16K base hits L2 512-entry SRAM (not SupCAM) in 3 cyc");
      r_32m.va = (2ull << 25) + 0x01FEDCBA;
      auto m1 = run_d0(r_32m);
      check(m1.valid && !m1.fault && m1.hit_level == HIT_L2 && m1.l2_sup && m1.l2_lat == 3 &&
            m1.pa == 0x07FEDCBAull && dut.o_ptw_walk_ctr == w0,
            "S1: PG16K 32M superpage hits L2 SupCAM in 3 cyc");
    }
  }

  // ==========================================================================
  // Suite 2: x86-64 PML5 & x86-32 PAE32
  // ==========================================================================
  void suite2_x86_pml5_and_pae32() {
    reset_dut();
    ram.clear();

    // ---- 2A: x86-64 PML5 (5-level 57-bit) ----
    const uint64_t pml5 = 0x00300000ull;
    const uint64_t pml4 = 0x00301000ull;
    const uint64_t pdpt = 0x00302000ull;
    const uint64_t pd   = 0x00303000ull;
    const uint64_t pt   = 0x00304000ull;

    // Non-leaf entries deliberately start with A=0 to verify deferred atomic A update!
    Write64(pml5 + 1 * 8, MakeX86Entry(pml4, X86_P | X86_RW | X86_US));
    Write64(pml4 + 2 * 8, MakeX86Entry(pdpt, X86_P | X86_RW | X86_US));
    Write64(pdpt + 3 * 8, MakeX86Entry(pd,   X86_P | X86_RW | X86_US));
    Write64(pd   + 4 * 8, MakeX86Entry(pt,   X86_P | X86_RW | X86_US));
    // PT[5]: 4K RO page (RW=0, US=1, PAT4K=1+PWT=1 -> PAT idx 5 -> LUT->IO(2)), A=0, D=0
    Write64(pt + 5 * 8, MakeX86Entry(0x0A00005000ull, X86_P | X86_US | X86_PAT_4K | X86_PWT));
    // PD[6]: 2M superpage (PS=1, PAT_PS=bit12=1+PCD=1 -> PAT idx 6 -> LUT->NC(1)), RW=1, US=1, A=1, D=1
    Write64(pd + 6 * 8, MakeX86Entry(0x0B00200000ull,
                                     X86_P | X86_RW | X86_US | X86_PS | X86_PAT_PS | X86_PCD | X86_A | X86_D));

    CsrState c;
    c.satp_mode = MODE_SV57;
    c.satp_root_pa = pml5;
    c.satp_asid = 10;
    c.fmt_ext = FEXT_PML5;
    c.adue = true;
    c.x86_cr0_wp = false; // CR0.WP=0: S-mode allowed to write RO page!
    c.mem_attr_lut_en = true;
    c.mem_attr_lut = MakeAttrLut(0, 0, 0, 0, 0, 2 /*idx5->IO*/, 1 /*idx6->NC*/, 0);
    apply_csrs(c);

    const uint64_t va_4k = (1ull << 48) | (2ull << 39) | (3ull << 30) | (4ull << 21) | (5ull << 12) | 0x333ull;
    const uint64_t va_2m = (1ull << 48) | (2ull << 39) | (3ull << 30) | (6ull << 21) | 0x00112233ull;

    // S-mode store to RO page with CR0.WP=0 -> succeeds, sets non-leaf A + leaf A/D atomically, PAT->IO(2)!
    Req rx; rx.priv = PRIV_S; rx.kind = KIND_STORE; rx.sum = true; rx.va = va_4k;
    auto r1 = run_d0(rx);
    check(r1.valid && !r1.fault && r1.pa == 0x0A00005333ull && r1.pg_sz == PG_4K &&
          r1.va_width == VAW_57B && r1.pbmt == 2 && r1.pte_writes == 5 &&
          (Read64(pml5 + 1 * 8) & X86_A) != 0 && (Read64(pt + 5 * 8) & (X86_A | X86_D)) == (X86_A | X86_D),
          "S2: x86-64 PML5 CR0.WP=0 S-mode store to RO sets 5 A/D bits + PAT->IO(2)");

    // Second S-mode store with CR0.WP=0 MUST HIT L1 in 1 cycle!
    uint32_t w_before = dut.o_ptw_walk_ctr;
    auto r2 = run_d0(rx);
    check(r2.valid && !r2.fault && r2.hit_level == HIT_L1 && r2.cycles == 1 && r2.pbmt == 2 &&
          dut.o_ptw_walk_ctr == w_before,
          "S2: x86-64 PML5 CR0.WP=0 cached S-mode store hits L1 in 1 cycle");

    // U-mode store to SAME cached RO page MUST STILL FAULT even with CR0.WP=0!
    rx.priv = PRIV_U;
    auto r3 = run_d0(rx);
    check(r3.valid && r3.fault && r3.cause == 15 && r3.pte_writes == 0,
          "S2: x86-64 U-mode store to cached RO page faults even when CR0.WP=0");

    // Switching CR0.WP=1 causes S-mode store to SAME cached RO page to FAULT immediately!
    c.x86_cr0_wp = true;
    apply_csrs(c);
    rx.priv = PRIV_S;
    auto r4 = run_d0(rx);
    check(r4.valid && r4.fault && r4.cause == 15 && r4.pte_writes == 0,
          "S2: x86-64 CR0.WP=1 rejects S-mode store on cached RO entry");

    // 2M PML5 superpage + PAT bit 12 -> NC(1): 1 walk -> L1 1-cyc hit at distinct offset!
    Req rx2m; rx2m.priv = PRIV_U; rx2m.kind = KIND_LOAD; rx2m.va = va_2m;
    auto rm1 = run_d0(rx2m);
    check(rm1.valid && !rm1.fault && rm1.pa == 0x0B00312233ull && rm1.pg_sz == PG_2M &&
          rm1.pbmt == 1 && rm1.hit_level == HIT_PTW,
          "S2: x86-64 PML5 2M superpage + PAT_PS(bit 12)->NC(1)");
    w_before = dut.o_ptw_walk_ctr;
    rx2m.va = (1ull << 48) | (2ull << 39) | (3ull << 30) | (6ull << 21) | 0x001FF888ull;
    auto rm2 = run_d0(rx2m);
    check(rm2.valid && !rm2.fault && rm2.hit_level == HIT_L1 && rm2.cycles == 1 &&
          rm2.pa == 0x0B003FF888ull && rm2.pbmt == 1 && dut.o_ptw_walk_ctr == w_before,
          "S2: x86-64 PML5 2M superpage offset 2 hits L1 in 1 cyc with 0 extra walks");

    // ---- 2B: x86-32 PAE32 (3-level 2+9+9, 32-bit unsigned VA) ----
    reset_dut();
    ram.clear();
    const uint64_t pae_pdpt = 0x00320000ull;
    const uint64_t pae_pd   = 0x00321000ull;
    const uint64_t pae_pt   = 0x00322000ull;
    Write64(pae_pdpt + 2 * 8, MakeX86Entry(pae_pd, X86_P)); // PDPT has NO A/RW/US/NX!
    Write64(pae_pd   + 3 * 8, MakeX86Entry(pae_pt, X86_P | X86_RW | X86_US)); // A=0
    Write64(pae_pt   + 7 * 8, MakeX86Entry(0x0C00007000ull, X86_P | X86_RW | X86_US | X86_PAT_4K));
    Write64(pae_pd   + 5 * 8, MakeX86Entry(0x0C00400000ull, X86_P | X86_RW | X86_US | X86_PS | X86_A | X86_D));

    CsrState cp;
    cp.satp_mode = MODE_SV39;
    cp.satp_root_pa = pae_pdpt;
    cp.satp_asid = 11;
    cp.fmt_ext = FEXT_PAE32;
    cp.adue = true;
    cp.mem_attr_lut_en = true;
    cp.mem_attr_lut = MakeAttrLut(0, 0, 0, 0, 2 /*idx4->IO*/, 0, 0, 0);
    apply_csrs(cp);

    // Upper-32b nonzero MUST fault in 1 cycle with 0 PTE reads & 0 TLB install!
    Req rbad; rbad.priv = PRIV_U; rbad.kind = KIND_LOAD; rbad.va = 0x0000000180607000ull;
    auto rb = run_d0(rbad);
    check(rb.valid && rb.fault && rb.cause == 13 && rb.cycles == 1 && rb.pte_reads == 0,
          "S2: PAE32 VA[63:32]!=0 faults in 1 cycle with 0 PTE reads");

    // Valid PAE32 4K store: PDE + PT get A/D writes, PDPT NEVER written!
    Req rpae; rpae.priv = PRIV_U; rpae.kind = KIND_STORE;
    rpae.va = (2ull << 30) | (3ull << 21) | (7ull << 12) | 0x444ull;
    auto rp1 = run_d0(rpae);
    check(rp1.valid && !rp1.fault && rp1.pa == 0x0C00007444ull && rp1.va_width == VAW_32BU &&
          rp1.pbmt == 2 && rp1.pte_writes == 2 && (Read64(pae_pdpt + 2 * 8) & X86_A) == 0,
          "S2: PAE32 4K store sets PDE+PT A/D, never writes PDPT, PAT->IO(2), va_width=32bU");

    // Valid PAE32 2M superpage: 1 walk -> L1 1-cyc hit at distinct offset!
    rpae.va = (2ull << 30) | (5ull << 21) | 0x00012345ull;
    auto rp2 = run_d0(rpae);
    check(rp2.valid && !rp2.fault && rp2.pa == 0x0C00412345ull && rp2.pg_sz == PG_2M &&
          rp2.va_width == VAW_32BU,
          "S2: PAE32 2M superpage walk exact PA & pg_sz=2M");
    w_before = dut.o_ptw_walk_ctr;
    rpae.va = (2ull << 30) | (5ull << 21) | 0x001AB000ull;
    auto rp3 = run_d0(rpae);
    check(rp3.valid && !rp3.fault && rp3.hit_level == HIT_L1 && rp3.cycles == 1 &&
          rp3.pa == 0x0C005AB000ull && dut.o_ptw_walk_ctr == w_before,
          "S2: PAE32 2M superpage offset 2 hits L1 in 1 cyc");
  }

  // ==========================================================================
  // Suite 3: ARMv8-A 16K (32M) & 64K (512M) + TTBR0/TTBR1 + TBI + AF/DBM + MAIR
  // ==========================================================================
  void suite3_armv8_granules_ttbr1_tbi_dbm() {
    reset_dut();
    ram.clear();

    // ---- 3A: ARMv8 16K granule (T0SZ=25 -> 39b TTBR0; T1SZ=16 -> 48b TTBR1) ----
    // 16K granule index bits: L0=[47], L1=[46:36], L2=[35:25], L3=[24:14]
    // For T0SZ=25 (ia_bits=39 > 36): starts at L1 (level 2)!
    // For T1SZ=16 (ia_bits=48 > 47): starts at L0 (level 3)!
    const uint64_t t0_l1 = 0x00400000ull; // 16K aligned
    const uint64_t t0_l2 = 0x00404000ull;
    const uint64_t t0_l3 = 0x00408000ull;
    const uint64_t t1_l0 = 0x00410000ull;
    const uint64_t t1_l1 = 0x00414000ull;
    const uint64_t t1_l2 = 0x00418000ull;
    const uint64_t t1_l3 = 0x0041C000ull;

    // TTBR0 (39b, bit 38=1 -> L1 index = 4 is VALID in unsigned 39b TTBR0!)
    Write64(t0_l1 + 4 * 8, MakeArmTable(t0_l2));
    // L2[1]: 32M block leaf (aligned to 32M = 1<<25), AttrIndx=3 -> LUT->NC(1), AF=0 (atomic AF!)
    Write64(t0_l2 + 1 * 8, MakeArmLeaf(0x12000000ull, true, ARM_AP_USRW, 3, ARM_NG));
    // L2[2] -> L3 (normal)
    Write64(t0_l2 + 2 * 8, MakeArmTable(t0_l3));
    // L3[3]: 16K page, AP=USRO (AP[2]=1 clean) + DBM=1 + AF=1 -> load ok (D=0), store sets dirty via CAS!
    Write64(t0_l3 + 3 * 8, MakeArmLeaf(0x1000C000ull, false, ARM_AP_USRO, 5, ARM_AF | ARM_DBM | ARM_NG));
    // L2[3] -> L3 with APTable[1]=1 (hierarchical RO!) -> blocks DBM store with 0 writes!
    const uint64_t t0_l3_ro = 0x0040C000ull;
    Write64(t0_l2 + 3 * 8, MakeArmTable(t0_l3_ro, ARM_APT_RO));
    Write64(t0_l3_ro + 0 * 8, MakeArmLeaf(0x10010000ull, false, ARM_AP_USRO, 0, ARM_AF | ARM_DBM | ARM_NG));

    // TTBR1 (48b, bit 47=0 -> 0xFFFF_0000_... is VALID in ARMv8 TTBR1!)
    Write64(t1_l0 + 0 * 8, MakeArmTable(t1_l1));
    Write64(t1_l1 + 1 * 8, MakeArmTable(t1_l2));
    Write64(t1_l2 + 0 * 8, MakeArmTable(t1_l3));
    Write64(t1_l3 + 2 * 8, MakeArmLeaf(0x14008000ull, false, ARM_AP_SRW, 5, ARM_AF));

    CsrState c;
    c.satp_mode = MODE_SV48;
    c.satp_root_pa = t0_l1;
    c.satp_asid = 20;
    c.fmt_ext = FEXT_ARMV8;
    c.arm_granule = 1; // 16K
    c.arm_ttbr1_en = true;
    c.arm_ttbr1_root_pa = t1_l0;
    c.arm_t0sz = 25; // 39b TTBR0
    c.arm_t1sz = 16; // 48b TTBR1
    c.adue = true;
    c.mem_attr_lut_en = true;
    c.mem_attr_lut = MakeAttrLut(0, 0, 0, 1 /*idx3->NC*/, 0, 2 /*idx5->IO*/, 0, 0);
    c.tval_preserve_tag = true; // ARMv8 FAR_EL1 preserves TBI top-byte tag!
    apply_csrs(c);

    // TBI (PMLEN=8) on TTBR0 with bit 38=1 (L1 idx 4 -> 0x0000_0040_...) + 32M block + atomic AF!
    Req ra; ra.priv = PRIV_U; ra.kind = KIND_LOAD; ra.pmask_en = true; ra.pmlen = 8;
    ra.va = 0xDE00004002123456ull; // top byte 0xDE -> masks to 0x0000_0040_0212_3456
    auto a1 = run_d0(ra);
    check(a1.valid && !a1.fault && a1.pa == 0x12123456ull && a1.pg_sz == PG_32M &&
          a1.pbmt == 1 && a1.pte_writes == 1 && (Read64(t0_l2 + 1 * 8) & ARM_AF) != 0 &&
          a1.raw_va == 0xDE00004002123456ull && a1.masked_va == 0x0000004002123456ull &&
          a1.tval == 0xDE00004002123456ull,
          "S3: ARMv8 16K 32M block + TBI(8) + bit38=1 TTBR0 + atomic AF + MAIR->NC");

    // Different offset in SAME 32M block with different TBI tag -> hits L1 in 1 cycle!
    uint32_t w0 = dut.o_ptw_walk_ctr;
    ra.va = 0x7A00004003FEDCBAull;
    auto a2 = run_d0(ra);
    check(a2.valid && !a2.fault && a2.hit_level == HIT_L1 && a2.cycles == 1 &&
          a2.pa == 0x13FEDCBAull && a2.pbmt == 1 && dut.o_ptw_walk_ctr == w0,
          "S3: ARMv8 32M block offset 2 with new TBI tag hits L1 in 1 cyc");

    // ARMv8 16K DBM: load succeeds with D=0, store misses to PTW & clears AP[2] atomically, next store hits L1!
    ra.va = 0xAB0000400400C777ull; // L1[4], L2[2], L3[3]
    auto dbm_ld = run_d0(ra);
    check(dbm_ld.valid && !dbm_ld.fault && dbm_ld.pa == 0x1000C777ull && dbm_ld.pbmt == 2 &&
          dbm_ld.pte_writes == 0 && (Read64(t0_l3 + 3 * 8) & (1ull << 7)) != 0,
          "S3: ARMv8 DBM load succeeds without clearing AP[2], MAIR->IO(2)");
    ra.kind = KIND_STORE;
    auto dbm_st1 = run_d0(ra);
    check(dbm_st1.valid && !dbm_st1.fault && dbm_st1.hit_level == HIT_PTW &&
          dbm_st1.pte_writes == 1 && (Read64(t0_l3 + 3 * 8) & (1ull << 7)) == 0,
          "S3: ARMv8 DBM store misses cached D=0 & atomically clears AP[2]");
    w0 = dut.o_ptw_walk_ctr;
    auto dbm_st2 = run_d0(ra);
    check(dbm_st2.valid && !dbm_st2.fault && dbm_st2.hit_level == HIT_L1 && dbm_st2.cycles == 1 &&
          dut.o_ptw_walk_ctr == w0,
          "S3: ARMv8 DBM second store hits L1 in 1 cyc");

    // Hierarchical APTable[1]=1 blocks DBM store with 0 writes!
    ra.va = 0x0000004006000100ull; // L1[4], L2[3], L3[0]
    auto apt_f = run_d0(ra);
    check(apt_f.valid && apt_f.fault && apt_f.cause == 15 && apt_f.pte_writes == 0,
          "S3: ARMv8 APTable[1]=1 blocks DBM store with 0 writes");

    // TTBR1 split with bit 47=0 + TBI tag 0x55 -> masks to 0xFFFF_0010_0000_8123!
    Req rt1; rt1.priv = PRIV_S; rt1.kind = KIND_LOAD; rt1.pmask_en = true; rt1.pmlen = 8;
    rt1.va = 0x55FF001000008123ull; // bit 55=1 -> masks to 0xFFFF_0010_0000_8123 (L0[0],L1[1],L2[0],L3[2])
    auto t1_r = run_d0(rt1);
    check(t1_r.valid && !t1_r.fault && t1_r.pa == 0x14008123ull && t1_r.pbmt == 2 &&
          t1_r.masked_va == 0xFFFF001000008123ull && t1_r.tval == 0x55FF001000008123ull,
          "S3: ARMv8 TTBR1 bit47=0 + TBI(8) walks TTBR1 root cleanly");
    w0 = dut.o_ptw_walk_ctr;
    auto t1_h = run_d0(rt1);
    check(t1_h.valid && !t1_h.fault && t1_h.hit_level == HIT_L1 && t1_h.cycles == 1 &&
          dut.o_ptw_walk_ctr == w0,
          "S3: ARMv8 TTBR1 cached entry hits L1 in 1 cyc");

    // Out-of-range TTBR0 (bit 39=1 for T0SZ=25) -> 0 PTE reads!
    Req roor; roor.priv = PRIV_U; roor.kind = KIND_LOAD; roor.va = 0x0000008000004000ull;
    auto r_oor = run_d0(roor);
    check(r_oor.valid && r_oor.fault && r_oor.cause == 13 && r_oor.pte_reads == 0,
          "S3: ARMv8 out-of-range TTBR0 (bit39=1 for T0SZ=25) faults with 0 PTE reads");

    // ---- 3B: ARMv8 64K granule (512M block) ----
    reset_dut();
    ram.clear();
    // 64K granule: L1=[47:42], L2=[41:29], L3=[28:16]
    const uint64_t a64_l1 = 0x00440000ull;
    const uint64_t a64_l2 = 0x00450000ull; // 64K aligned!
    Write64(a64_l1 + 0 * 8, MakeArmTable(a64_l2));
    // L2[3]: 512M block leaf (aligned to 512M = 1<<29 -> 0x4000_0000)
    Write64(a64_l2 + 3 * 8, MakeArmLeaf(0x40000000ull, true, ARM_AP_USRW, 3, ARM_AF | ARM_NG));

    CsrState c64;
    c64.satp_mode = MODE_SV48; c64.satp_root_pa = a64_l1; c64.satp_asid = 21;
    c64.fmt_ext = FEXT_ARMV8; c64.arm_granule = 2; // 64K
    c64.mem_attr_lut_en = true;
    c64.mem_attr_lut = MakeAttrLut(0, 0, 0, 1, 0, 0, 0, 0);
    apply_csrs(c64);

    Req r64; r64.priv = PRIV_U; r64.kind = KIND_LOAD; r64.va = (3ull << 29) + 0x01234567ull;
    auto g1 = run_d0(r64);
    check(g1.valid && !g1.fault && g1.pa == 0x41234567ull && g1.pg_sz == PG_512M && g1.pbmt == 1,
          "S3: ARMv8 64K 512M block walk exact PA & pg_sz=512M");
    w0 = dut.o_ptw_walk_ctr;
    r64.va = (3ull << 29) + 0x1FEDCBA0ull;
    auto g2 = run_d0(r64);
    check(g2.valid && !g2.fault && g2.hit_level == HIT_L1 && g2.cycles == 1 &&
          g2.pa == 0x5FEDCBA0ull && dut.o_ptw_walk_ctr == w0,
          "S3: ARMv8 512M block offset 2 hits L1 in 1 cyc with 0 extra walks");
  }

  // ==========================================================================
  // Suite 4: LoongArch64 PWCL/PWCH Variable-Radix + Huge + MAT + Atomic D
  // ==========================================================================
  void suite4_loongarch64() {
    reset_dut();
    ram.clear();

    const uint32_t pwcl = MakePwcl(12, 9, 21, 9, 30, 9);
    const uint32_t pwch = MakePwch(0, 0, 0, 0);
    const uint64_t d2 = 0x00500000ull;
    const uint64_t d1 = 0x00501000ull;
    const uint64_t pt = 0x00502000ull;
    Write64(d2 + 1 * 8, MakeLaDir(d1));
    Write64(d1 + 2 * 8, MakeLaDir(pt));
    // PT[0]: PLV=3, RPLV=0, W=1, D=0, MAT=CC(1->PMA) -> atomic D on store, S-mode allowed!
    Write64(pt + 0 * 8, MakeLaLeaf(0x21000000ull, LA_V | LA_P | LA_W | LA_PLV3 | LA_MAT_CC | LA_G_4K));
    // PT[1]: PLV=3, RPLV=1 (U-only!), W=1, D=1, MAT=IO(0->IO) -> U ok, S DENIED!
    Write64(pt + 1 * 8, MakeLaLeaf(0x21001000ull, LA_V | LA_P | LA_D | LA_W | LA_PLV3 | LA_RPLV | LA_MAT_IO));
    // PT[2]: NR=1, NX=1, W=1, D=1 (write-only!), MAT=NC(2->NC) -> store hits L1, load FAULTS!
    Write64(pt + 2 * 8, MakeLaLeaf(0x21002000ull, LA_V | LA_P | LA_D | LA_W | LA_PLV3 | LA_NR | LA_NX | LA_MAT_NC));
    // D1[3]: 2M Huge leaf (H=1, G=bit12), MAT=NC(2->NC)
    Write64(d1 + 3 * 8, MakeLaLeaf(0x22200000ull, LA_V | LA_P | LA_D | LA_W | LA_PLV3 | LA_HUGE | LA_G_HUGE | LA_MAT_NC));

    CsrState c;
    c.satp_mode = MODE_SV39; c.satp_root_pa = d2; c.satp_asid = 30;
    c.fmt_ext = FEXT_LA64; c.la_pwcl = pwcl; c.la_pwch = pwch; c.adue = true;
    apply_csrs(c);

    const uint64_t base = (1ull << 30) | (2ull << 21);

    // 4A: PT[0] D=0 load -> cached D=0 -> store misses & atomically sets D=1 -> next store hits L1!
    Req r; r.priv = PRIV_U; r.kind = KIND_LOAD; r.va = base | (0ull << 12) | 0x111ull;
    auto l0 = run_d0(r);
    check(l0.valid && !l0.fault && l0.pa == 0x21000111ull && l0.pbmt == 0 && l0.va_width == VAW_39B,
          "S4: LA64 3-level 4K load (MAT=CC->PMA, va_width=39b)");
    r.kind = KIND_STORE;
    auto s1 = run_d0(r);
    check(s1.valid && !s1.fault && s1.hit_level == HIT_PTW && s1.pte_writes == 1 &&
          (Read64(pt + 0 * 8) & LA_D) != 0,
          "S4: LA64 D=0 store misses to PTW and atomically sets D=1");
    uint32_t w0 = dut.o_ptw_walk_ctr;
    auto s2 = run_d0(r);
    check(s2.valid && !s2.fault && s2.hit_level == HIT_L1 && s2.cycles == 1 &&
          dut.o_ptw_walk_ctr == w0,
          "S4: LA64 second store hits L1 in 1 cyc");
    // S-mode access to PT[0] (PLV=3, RPLV=0) succeeds!
    r.priv = PRIV_S; r.kind = KIND_LOAD;
    auto s_ok = run_d0(r);
    check(s_ok.valid && !s_ok.fault && s_ok.pa == 0x21000111ull,
          "S4: LA64 PLV=3 RPLV=0 allows S-mode access");

    // 4B: PT[1] RPLV=1 (U-only): U caches in L1, S-mode STILL DENIED (zero privilege leak)!
    r.va = base | (1ull << 12) | 0x222ull; r.priv = PRIV_U; r.kind = KIND_LOAD;
    auto u_rplv = run_d0(r);
    check(u_rplv.valid && !u_rplv.fault && u_rplv.pa == 0x21001222ull && u_rplv.pbmt == 2,
          "S4: LA64 RPLV=1 allows U-mode + MAT=SUC->IO(2)");
    r.priv = PRIV_S; r.sum = true; // even with sum=1, LA64 RPLV=1 must deny S-mode!
    auto s_rplv = run_d0(r);
    check(s_rplv.valid && s_rplv.fault && s_rplv.cause == 13,
          "S4: LA64 RPLV=1 denies S-mode even after U-mode cached entry in L1");

    // 4C: PT[2] write-only (NR=1, NX=1, W=1): store caches & hits L1, load FAULTS!
    r.va = base | (2ull << 12) | 0x333ull; r.priv = PRIV_U; r.kind = KIND_STORE;
    auto wo1 = run_d0(r);
    check(wo1.valid && !wo1.fault && wo1.pa == 0x21002333ull && wo1.pbmt == 1,
          "S4: LA64 NR=1 NX=1 W=1 write-only store succeeds (MAT=WUC->NC)");
    w0 = dut.o_ptw_walk_ctr;
    auto wo2 = run_d0(r);
    check(wo2.valid && !wo2.fault && wo2.hit_level == HIT_L1 && wo2.cycles == 1 &&
          dut.o_ptw_walk_ctr == w0,
          "S4: LA64 write-only second store hits L1 in 1 cyc (not confused with Zicfiss)");
    r.kind = KIND_LOAD;
    auto wo_ld = run_d0(r);
    check(wo_ld.valid && wo_ld.fault && wo_ld.cause == 13,
          "S4: LA64 NR=1 write-only cached entry rejects load with cause=13");

    // 4D: 2M Huge page: 1 walk -> L1 1-cyc hit at distinct offset (G=bit12 not in PA!)
    r.va = (1ull << 30) | (3ull << 21) | 0x00012345ull; r.priv = PRIV_U; r.kind = KIND_LOAD;
    auto h1 = run_d0(r);
    check(h1.valid && !h1.fault && h1.pa == 0x22212345ull && h1.pg_sz == PG_2M && h1.pbmt == 1,
          "S4: LA64 2M Huge walk exact PA & pg_sz=2M");
    w0 = dut.o_ptw_walk_ctr;
    r.va = (1ull << 30) | (3ull << 21) | 0x001FE999ull;
    auto h2 = run_d0(r);
    check(h2.valid && !h2.fault && h2.hit_level == HIT_L1 && h2.cycles == 1 &&
          h2.pa == 0x223FE999ull && dut.o_ptw_walk_ctr == w0,
          "S4: LA64 2M Huge offset 2 hits L1 in 1 cyc with 0 extra walks");
  }

  // ==========================================================================
  // Suite 5: V=1 Two-Stage Superpage Clamping Attack Test (x86 / ARM / RV)
  //          + G-RO Atomic A/D Trap + 512M vs 1G Min-Clamp!
  // ==========================================================================
  void suite5_v1_clamping_attack_and_gro_trap() {
    // Shared G-stage Sv48x4 layout (16K-aligned 2048-entry root at 0x00600000):
    //   GPA 0x0040_0000 (page 0, +0K) -> HPA 0x8000_0000 (RWX, A=1, D=1, IO)
    //   GPA 0x0040_1000 (page 1, +4K) -> UNMAPPED (V=0) -> Guest Load Fault (21)
    //   GPA 0x0040_2000 (page 2, +8K) -> HPA 0x8000_2000 (RO: R=1, W=0) -> Guest Store Fault (23)
    //   GPA 0x0010_0000..0x0010_FFFF  -> Identity-mapped RW for VS page tables
    //   GPA 0x0012_0000               -> Identity-mapped RO (G.W=0) for G-RO atomic A/D trap!
    auto build_gstage = [&](uint64_t g_l3, uint64_t g_l2, uint64_t g_l1, uint64_t g_l0_pt, uint64_t g_l0_dat) {
      Write64(g_l3 + 0 * 8, MakeRvPte(g_l2, RV_V));
      Write64(g_l2 + 0 * 8, MakeRvPte(g_l1, RV_V));
      // GPA 0x0000_0000..0x001F_FFFF -> g_l0_pt (VS page tables live at 0x0010_0000..0x0012_F000)
      Write64(g_l1 + 0 * 8, MakeRvPte(g_l0_pt, RV_V));
      for (uint64_t p = 0x100; p < 0x120; ++p) {
        Write64(g_l0_pt + p * 8, MakeRvPte(p << 12, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D));
      }
      // GPA 0x0012_0000 -> G-stage READ-ONLY page for VS PTE!
      Write64(g_l0_pt + 0x120 * 8, MakeRvPte(0x00120000ull, RV_V | RV_R | RV_U | RV_A | RV_D));

      // GPA 0x0040_0000..0x005F_FFFF -> g_l0_dat (4K pages under a 2M VS superpage!)
      Write64(g_l1 + 2 * 8, MakeRvPte(g_l0_dat, RV_V));
      Write64(g_l0_dat + 0 * 8, MakeRvPte(0x80000000ull, RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D | RV_PBMT_IO));
      Write64(g_l0_dat + 1 * 8, 0ull); // UNMAPPED!
      Write64(g_l0_dat + 2 * 8, MakeRvPte(0x80002000ull, RV_V | RV_R | RV_U | RV_A | RV_D)); // RO!
    };

    const uint64_t g_l3 = 0x00600000ull; // 16K aligned
    const uint64_t g_l2 = 0x00604000ull;
    const uint64_t g_l1 = 0x00605000ull;
    const uint64_t g_l0_pt  = 0x00606000ull;
    const uint64_t g_l0_dat = 0x00607000ull;

    // ---- 5A: x86-64 PML4 2M VS superpage over 4K G-stage pages ----
    {
      reset_dut();
      ram.clear();
      build_gstage(g_l3, g_l2, g_l1, g_l0_pt, g_l0_dat);

      const uint64_t vs_pml4 = 0x00100000ull;
      const uint64_t vs_pdpt = 0x00101000ull;
      const uint64_t vs_pd   = 0x00102000ull;
      const uint64_t vs_pt_ro = 0x00120000ull; // lives inside G-RO page!
      Write64(vs_pml4 + 0 * 8, MakeX86Entry(vs_pdpt, X86_P | X86_RW | X86_US | X86_A));
      Write64(vs_pdpt + 0 * 8, MakeX86Entry(vs_pd,   X86_P | X86_RW | X86_US | X86_A));
      // VS PD[1]: 2M superpage VA 0x0020_0000..0x003F_FFFF -> GPA 0x0040_0000 (NC via PAT -> IO wins over NC!)
      Write64(vs_pd + 1 * 8, MakeX86Entry(0x00400000ull, X86_P | X86_RW | X86_US | X86_PS | X86_PCD | X86_A | X86_D));
      // VS PD[2] -> vs_pt_ro (G-RO!), PT[0]: A=0 leaf for G-RO atomic A/D trap!
      Write64(vs_pd + 2 * 8, MakeX86Entry(vs_pt_ro, X86_P | X86_RW | X86_US | X86_A));
      Write64(vs_pt_ro + 0 * 8, MakeX86Entry(0x00400000ull, X86_P | X86_RW | X86_US)); // A=0, D=0!

      CsrState c;
      c.vsatp_mode = MODE_SV48; c.vsatp_root_pa = vs_pml4; c.vsatp_asid = 1;
      c.hgatp_mode = MODE_SV48; c.hgatp_root_pa = g_l3;    c.hgatp_vmid = 5;
      c.guest_fmt  = FMT_X64;   c.fmt_ext = FEXT_PML4;
      c.vs_adue = true; c.adue = true;
      apply_csrs(c);

      // Access Page 0 (+0x123): succeeds, CLAMPED to PG_4K, combined PBMT = max(NC=1, IO=2) = IO(2)!
      Req r; r.v = true; r.priv = PRIV_U; r.kind = KIND_LOAD; r.va = 0x00200123ull;
      auto p0 = run_d0(r);
      check(p0.valid && !p0.fault && p0.pa == 0x80000123ull && p0.pg_sz == PG_4K && p0.pbmt == 2,
            "S5(x86): 2M VS over 4K G page 0 clamps to 4K + strongest PBMT IO(2)");

      // Second access to Page 0 (+0x456): hits L1 in 1 cycle!
      uint32_t w0 = dut.o_ptw_walk_ctr;
      r.va = 0x00200456ull;
      auto p0h = run_d0(r);
      check(p0h.valid && !p0h.fault && p0h.hit_level == HIT_L1 && p0h.cycles == 1 &&
            p0h.pa == 0x80000456ull && p0h.pbmt == 2 && dut.o_ptw_walk_ctr == w0,
            "S5(x86): page 0 offset 2 hits L1 in 1 cyc with clamped 4K & IO(2)");

      // ATTACK: Access Page 1 (+4 KiB = 0x0020_1000, inside same 2M VS superpage, UNMAPPED in G-stage!)
      w0 = dut.o_ptw_walk_ctr;
      r.va = 0x00201000ull; r.kind = KIND_LOAD;
      auto p1 = run_d0(r);
      check(p1.valid && p1.fault && p1.guest && p1.cause == 21 &&
            p1.htval == (0x00401000ull >> 2) && dut.o_ptw_walk_ctr == w0 + 1,
            "S5(x86): +4KiB unmapped G-page MISSES TLB & raises Guest Load Fault (21)!");

      // ATTACK: Store Page 2 (+8 KiB = 0x0020_2000, RO in G-stage!)
      r.va = 0x00202000ull; r.kind = KIND_STORE;
      auto p2 = run_d0(r);
      check(p2.valid && p2.fault && p2.guest && p2.cause == 23 &&
            p2.htval == (0x00402000ull >> 2),
            "S5(x86): +8KiB RO G-page MISSES TLB & raises Guest Store Fault (23)!");

      // G-RO Atomic A/D Trap: VS PTE in G-RO page with A=0 -> cause=23, htinst=0x3020, ZERO writes!
      uint64_t pte_before = Read64(vs_pt_ro + 0 * 8);
      r.va = 0x00400000ull; r.kind = KIND_LOAD; // PD[2], PT[0]
      auto gro = run_d0(r);
      check(gro.valid && gro.fault && gro.guest && gro.cause == 23 &&
            gro.htval == (vs_pt_ro >> 2) && gro.htinst == 0x3020ull &&
            gro.pte_writes == 0 && Read64(vs_pt_ro + 0 * 8) == pte_before,
            "S5(x86): G-RO guest PTE atomic A/D traps cause=23 htinst=0x3020 with 0 writes!");
    }

    // ---- 5B: ARMv8 4K 2M VS block over 4K G-stage pages ----
    {
      reset_dut();
      ram.clear();
      build_gstage(g_l3, g_l2, g_l1, g_l0_pt, g_l0_dat);

      const uint64_t a_l0 = 0x00100000ull, a_l1 = 0x00101000ull, a_l2 = 0x00102000ull;
      Write64(a_l0 + 0 * 8, MakeArmTable(a_l1));
      Write64(a_l1 + 0 * 8, MakeArmTable(a_l2));
      Write64(a_l2 + 1 * 8, MakeArmLeaf(0x00400000ull, true, ARM_AP_USRW, 1 /*NC*/, ARM_AF | ARM_NG));

      CsrState c;
      c.vsatp_mode = MODE_SV48; c.vsatp_root_pa = a_l0; c.vsatp_asid = 2;
      c.hgatp_mode = MODE_SV48; c.hgatp_root_pa = g_l3; c.hgatp_vmid = 6;
      c.fmt_ext = FEXT_ARMV8; c.arm_granule = 0;
      apply_csrs(c);

      Req r; r.v = true; r.priv = PRIV_U; r.kind = KIND_LOAD; r.va = 0x00200222ull;
      auto p0 = run_d0(r);
      check(p0.valid && !p0.fault && p0.pa == 0x80000222ull && p0.pg_sz == PG_4K && p0.pbmt == 2,
            "S5(ARM): 2M VS block over 4K G page 0 clamps to 4K + IO(2)");
      r.va = 0x00201000ull;
      auto p1 = run_d0(r);
      check(p1.valid && p1.fault && p1.guest && p1.cause == 21 && p1.htval == (0x00401000ull >> 2),
            "S5(ARM): +4KiB unmapped G-page MISSES TLB & raises Guest Load Fault (21)!");
    }

    // ---- 5C: RV Sv48 2M VS superpage over 4K G-stage pages ----
    {
      reset_dut();
      ram.clear();
      build_gstage(g_l3, g_l2, g_l1, g_l0_pt, g_l0_dat);

      const uint64_t rv_l3 = 0x00100000ull, rv_l2 = 0x00101000ull, rv_l1 = 0x00102000ull;
      Write64(rv_l3 + 0 * 8, MakeRvPte(rv_l2, RV_V));
      Write64(rv_l2 + 0 * 8, MakeRvPte(rv_l1, RV_V));
      Write64(rv_l1 + 1 * 8, MakeRvPte(0x00400000ull, RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D));

      CsrState c;
      c.vsatp_mode = MODE_SV48; c.vsatp_root_pa = rv_l3; c.vsatp_asid = 3;
      c.hgatp_mode = MODE_SV48; c.hgatp_root_pa = g_l3;  c.hgatp_vmid = 7;
      apply_csrs(c);

      Req r; r.v = true; r.priv = PRIV_U; r.kind = KIND_LOAD; r.va = 0x00200333ull;
      auto p0 = run_d0(r);
      check(p0.valid && !p0.fault && p0.pa == 0x80000333ull && p0.pg_sz == PG_4K && p0.pbmt == 2,
            "S5(RV): 2M VS superpage over 4K G page 0 clamps to 4K + G-PBMT IO(2)");
      r.va = 0x00201000ull;
      auto p1 = run_d0(r);
      check(p1.valid && p1.fault && p1.guest && p1.cause == 21 && p1.htval == (0x00401000ull >> 2),
            "S5(RV): +4KiB unmapped G-page MISSES TLB & raises Guest Load Fault (21)!");
      r.va = 0x00202000ull; r.kind = KIND_STORE;
      auto p2 = run_d0(r);
      check(p2.valid && p2.fault && p2.guest && p2.cause == 23 && p2.htval == (0x00402000ull >> 2),
            "S5(RV): +8KiB RO G-page MISSES TLB & raises Guest Store Fault (23)!");
    }

    // ---- 5D: ARMv8 64K 512M VS block over 1G G-stage superpage -> clamps to 512M (29b < 30b)! ----
    {
      reset_dut();
      ram.clear();
      const uint64_t gl3 = 0x00600000ull, gl2 = 0x00604000ull, gl1 = 0x00605000ull, gl0 = 0x00606000ull;
      Write64(gl3 + 0 * 8, MakeRvPte(gl2, RV_V));
      Write64(gl2 + 0 * 8, MakeRvPte(gl1, RV_V));
      Write64(gl1 + 0 * 8, MakeRvPte(gl0, RV_V));
      for (uint64_t p = 0x100; p < 0x130; ++p) {
        Write64(gl0 + p * 8, MakeRvPte(p << 12, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D));
      }
      // G-stage 1G superpage at GPA 0x4000_0000 (L2[1]) -> HPA 0x8000_0000
      Write64(gl2 + 1 * 8, MakeRvPte(0x80000000ull, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D));

      const uint64_t al1 = 0x00100000ull, al2 = 0x00110000ull; // 64K aligned
      Write64(al1 + 0 * 8, MakeArmTable(al2));
      Write64(al2 + 1 * 8, MakeArmLeaf(0x40000000ull, true, ARM_AP_USRW, 0, ARM_AF | ARM_NG)); // 512M block

      CsrState c;
      c.vsatp_mode = MODE_SV48; c.vsatp_root_pa = al1; c.vsatp_asid = 4;
      c.hgatp_mode = MODE_SV48; c.hgatp_root_pa = gl3; c.hgatp_vmid = 8;
      c.fmt_ext = FEXT_ARMV8; c.arm_granule = 2;
      apply_csrs(c);

      Req r; r.v = true; r.priv = PRIV_U; r.kind = KIND_LOAD; r.va = (1ull << 29) + 0x01234567ull;
      auto r512 = run_d0(r);
      check(r512.valid && !r512.fault && r512.pa == 0x81234567ull && r512.pg_sz == PG_512M,
            "S5(512M<1G): min_pg_sz(512M, 1G) == 512M (29b < 30b)");
      uint32_t w0 = dut.o_ptw_walk_ctr;
      r.va = (1ull << 29) + 0x1ABCD000ull;
      auto r512h = run_d0(r);
      check(r512h.valid && !r512h.fault && r512h.hit_level == HIT_L1 && r512h.cycles == 1 &&
            r512h.pa == 0x9ABCD000ull && dut.o_ptw_walk_ctr == w0,
            "S5(512M<1G): offset 2 hits L1 in 1 cyc with 512M superpage");
    }
  }

  // ==========================================================================
  // Suite 6: SFENCE / HFENCE + Stale-Walk Rejection + Cancel (V=0 & V=1) +
  //          Simultaneous I/D Miss + Dual-Port D0+D1 Hit
  // ==========================================================================
  void suite6_fences_stale_cancel_dualport() {
    reset_dut();
    ram.clear();

    // Build V=0 Sv39 tables (code + data + 2M superpage + global) and V=1 Sv39+Sv39x4 tables
    const uint64_t h_l2 = 0x00700000ull, h_l1 = 0x00701000ull, h_l0 = 0x00702000ull;
    Write64(h_l2 + 0 * 8, MakeRvPte(h_l1, RV_V));
    Write64(h_l1 + 0 * 8, MakeRvPte(h_l0, RV_V));
    // 4K pages: 0 (code I), 1 (data D0), 2 (data D1), 3 (global G=1)
    Write64(h_l0 + 0 * 8, MakeRvPte(0x30000000ull, RV_V | RV_R | RV_X | RV_U | RV_A | RV_D));
    Write64(h_l0 + 1 * 8, MakeRvPte(0x30001000ull, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D));
    Write64(h_l0 + 2 * 8, MakeRvPte(0x30002000ull, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D));
    Write64(h_l0 + 3 * 8, MakeRvPte(0x30003000ull, RV_V | RV_R | RV_W | RV_U | RV_G | RV_A | RV_D));
    // 2M superpage at L1[2]
    Write64(h_l1 + 2 * 8, MakeRvPte(0x32000000ull, RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D));

    // V=1 tables (hgatp Sv39x4 root 16K-aligned at 0x00720000)
    const uint64_t vg_l2 = 0x00720000ull, vg_l1 = 0x00724000ull, vg_l0 = 0x00725000ull;
    const uint64_t vs_l2 = 0x00100000ull, vs_l1 = 0x00101000ull, vs_l0 = 0x00102000ull;
    Write64(vg_l2 + 0 * 8, MakeRvPte(vg_l1, RV_V));
    Write64(vg_l1 + 0 * 8, MakeRvPte(vg_l0, RV_V));
    for (uint64_t p = 0x100; p < 0x108; ++p) {
      Write64(vg_l0 + p * 8, MakeRvPte(p << 12, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D));
    }
    // G-stage 2M superpage at GPA 0x0040_0000 (L1[2]) -> HPA 0x4400_0000
    Write64(vg_l1 + 2 * 8, MakeRvPte(0x44000000ull, RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D));
    Write64(vs_l2 + 0 * 8, MakeRvPte(vs_l1, RV_V));
    Write64(vs_l1 + 0 * 8, MakeRvPte(vs_l0, RV_V));
    Write64(vs_l0 + 1 * 8, MakeRvPte(0x00405000ull, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D));

    CsrState c;
    c.satp_mode  = MODE_SV39; c.satp_root_pa  = h_l2;  c.satp_asid  = 5;
    c.vsatp_mode = MODE_SV39; c.vsatp_root_pa = vs_l2; c.vsatp_asid = 2;
    c.hgatp_mode = MODE_SV39; c.hgatp_root_pa = vg_l2; c.hgatp_vmid = 9;
    apply_csrs(c);

    // 6A: Warm I, D0, D1, Global, 2M superpage, and V=1 entry
    Req ri;  ri.va  = 0x00000040ull; ri.kind  = KIND_FETCH; ri.priv = PRIV_U;
    Req rd0; rd0.va = 0x00001080ull; rd0.kind = KIND_LOAD;  rd0.priv = PRIV_U;
    Req rd1; rd1.va = 0x000020C0ull; rd1.kind = KIND_LOAD;  rd1.priv = PRIV_U;
    Req rgl; rgl.va = 0x00003010ull; rgl.kind = KIND_LOAD;  rgl.priv = PRIV_U;
    Req rsp; rsp.va = 0x00400100ull; rsp.kind = KIND_LOAD;  rsp.priv = PRIV_U;
    Req rv1; rv1.va = 0x00001020ull; rv1.kind = KIND_LOAD;  rv1.priv = PRIV_U; rv1.v = true;

    check(run_i(ri).pa   == 0x30000040ull, "S6: warm I-channel 4K page");
    check(run_d0(rd0).pa == 0x30001080ull, "S6: warm D0-channel 4K page");
    check(run_d0(rd1).pa == 0x300020C0ull, "S6: warm D1 target 4K page");
    check(run_d0(rgl).pa == 0x30003010ull, "S6: warm Global G=1 page");
    check(run_d0(rsp).pa == 0x32000100ull, "S6: warm 2M superpage");
    check(run_d0(rv1).pa == 0x44005020ull, "S6: warm V=1 4K-over-2M-G page");

    // 6B: Simultaneous Dual-Port D0 + D1 1-cycle hits (with PMLEN=7 tag on D1!)
    {
      Req rd1_tag = rd1;
      rd1_tag.pmask_en = true; rd1_tag.pmlen = 7;
      rd1_tag.va = 0x6A000000000020C0ull;
      drive_d0(rd0, true);
      drive_d1(rd1_tag, true);
      tick();
      drive_d0(rd0, false);
      drive_d1(rd1_tag, false);
      dut.eval();
      check(dut.d0_rsp_valid_o && !dut.d0_rsp_fault_o && dut.d0_rsp_hit_level_o == HIT_L1 &&
            dut.d0_rsp_pa_o == 0x30001080ull &&
            dut.d1_rsp_valid_o && dut.d1_rsp_hit_o && dut.d1_rsp_pa_o == 0x300020C0ull &&
            dut.d1_rsp_raw_va_o == 0x6A000000000020C0ull &&
            dut.d1_rsp_masked_va_o == 0x00000000000020C0ull,
            "S6: simultaneous D0 + pointer-masked D1 dual-port 1-cycle L1-DTLB hits");
      tick();
    }

    // 6C: Per-ASID SFENCE.VMA kills ASID 5 non-global (I, D0, 2M SupCAM), preserves G=1 & V=1!
    int cyc_asid = fire_sfence(false, 0, true, 5);
    check(cyc_asid == 129, "S6: per-ASID SFENCE.VMA completes 128-set sweep in 129 cyc");
    uint32_t w0 = dut.o_ptw_walk_ctr;
    check(run_d0(rgl).hit_level == HIT_L1 && dut.o_ptw_walk_ctr == w0,
          "S6: Global (G=1) preserved by per-ASID SFENCE");
    check(run_d0(rv1).hit_level == HIT_L1 && dut.o_ptw_walk_ctr == w0,
          "S6: V=1 preserved by V=0 per-ASID SFENCE");
    check(run_i(ri).hit_level   == HIT_PTW, "S6: L1I ASID 5 invalidated");
    check(run_d0(rd0).hit_level == HIT_PTW, "S6: L1D/L2 ASID 5 invalidated");
    check(run_d0(rsp).hit_level == HIT_PTW, "S6: L2 Superpage CAM ASID 5 invalidated");

    // 6D: HFENCE.GVMA targeting a different 4K offset inside the 2M G-stage superpage!
    int cyc_gvma = fire_hfence_gvma(true, 0x005FF000ull, true, 9);
    check(cyc_gvma == 129, "S6: targeted HFENCE.GVMA runs 128-set sweep");
    w0 = dut.o_ptw_walk_ctr;
    check(run_d0(rd0).hit_level == HIT_L1 && dut.o_ptw_walk_ctr == w0,
          "S6: V=0 preserved by HFENCE.GVMA");
    check(run_d0(rv1).hit_level == HIT_PTW,
          "S6: V=1 entry invalidated via 2M G-stage GPA superpage mask");

    // 6E: HFENCE.VVMA targeted VA on VMID 9
    int cyc_vvma = fire_hfence_vvma(true, rv1.va, true, 2, 9);
    check(cyc_vvma == 2, "S6: single-VA HFENCE.VVMA completes in 2 cycles");
    check(run_d0(rv1).hit_level == HIT_PTW, "S6: V=1 invalidated by HFENCE.VVMA");

    // 6F: Simultaneous L1I + L1D cold miss (both walk PTW sequentially without deadlock!)
    {
      (void)fire_sfence(false, 0, false, 0);
      drive_i(ri, true);
      drive_d0(rd0, true);
      tick();
      drive_i(ri, false);
      drive_d0(rd0, false);
      bool got_i = false, got_d = false;
      for (int k = 0; k < 120 && !(got_i && got_d); ++k) {
        dut.eval();
        if (dut.i_rsp_valid_o && !got_i) {
          got_i = true;
          check(!dut.i_rsp_fault_o && dut.i_rsp_pa_o == 0x30000040ull,
                "S6: simultaneous I+D miss -> I completes with exact PA");
        }
        if (dut.d0_rsp_valid_o && !got_d) {
          got_d = true;
          check(!dut.d0_rsp_fault_o && dut.d0_rsp_pa_o == 0x30001080ull,
                "S6: simultaneous I+D miss -> D0 completes with exact PA");
        }
        tick();
      }
      check(got_i && got_d, "S6: simultaneous I+D miss both completed cleanly");
    }

    // 6G: Generation-Safe Stale-Walk Rejection (SFENCE mid-walk -> never installs!)
    {
      (void)fire_sfence(false, 0, false, 0);
      mem_lat = 5; // slow memory so walk stays in flight while we fire SFENCE
      drive_d0(rd0, true);
      tick();
      drive_d0(rd0, false);
      // Wait until PTW is actively walking memory
      int g = 0;
      while (!dut.o_ptw_busy && g < 30) { tick(); ++g; }
      check(dut.o_ptw_busy != 0, "S6: PTW walk active for stale-walk test");

      // Update PTE in RAM and fire SFENCE mid-walk!
      Write64(h_l0 + 1 * 8, MakeRvPte(0x30009000ull, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D));
      uint32_t stale0 = dut.o_stale_drop_ctr;
      dut.sfence_valid_i = 1;
      tick();
      dut.sfence_valid_i = 0;

      // Wait for stale walk response
      g = 0;
      while (!dut.d0_rsp_valid_o && g < 80) { tick(); ++g; }
      check(dut.d0_rsp_valid_o && !dut.d0_rsp_fault_o && dut.o_stale_drop_ctr == stale0 + 1,
            "S6: mid-walk SFENCE increments o_stale_drop_ctr without deadlock");
      tick();
      mem_lat = 1;

      // Next lookup MUST MISS TLB and observe new PA 0x30009080!
      auto r_new = run_d0(rd0);
      check(r_new.valid && !r_new.fault && r_new.hit_level == HIT_PTW &&
            r_new.pa == 0x30009080ull,
            "S6: stale walk NEVER installed -> next lookup fetches updated PA 0x30009080");
    }

    // 6H: Mid-walk Cancellation in BOTH V=0 and V=1 (during G-stage walk) -> ZERO deadlock!
    for (int mode = 0; mode < 2; ++mode) {
      bool is_v1 = (mode == 1);
      dut.flush_all_i = 1; tick(); dut.flush_all_i = 0;
      mem_lat = 5;
      Req rc = is_v1 ? rv1 : rd0;
      drive_d0(rc, true);
      tick();
      drive_d0(rc, false);
      int g = 0;
      while (!mem_inflight && g < 40) { tick(); ++g; }
      // For V=1, step a couple cycles into the G-stage implicit walk
      if (is_v1) { tick(); tick(); }
      dut.d0_cancel_i = 1;
      tick();
      dut.d0_cancel_i = 0;
      mem_lat = 1;
      // Immediately issue a real lookup -> must drain cancelled beat cleanly and succeed!
      auto r_after = run_d0(rc);
      uint64_t exp_pa = is_v1 ? 0x44005020ull : 0x30009080ull;
      check(r_after.valid && !r_after.fault && r_after.hit_level == HIT_PTW && r_after.pa == exp_pa,
            std::string("S6: mid-walk cancel (") + (is_v1 ? "V=1" : "V=0") +
                ") drains PTE beat cleanly with 0 deadlock & 0 install");
    }
  }

  // ==========================================================================
  // Suite 7: Permanent Red-Team Remediation Regressions (All 11 Findings)
  //   P0-1: S_VPTE_RD cancel-on-entry, post-offer stalled-ready cancel, cancelled Svadu write
  //   P0-2: 59-bit Sv57x4 GPA[58:55]!=0 L2->L1 refill + HFENCE.GVMA
  //   P0-3: Sv57x4 + PG16K bit-58 full 59-bit GPA (zero aliasing + upper-half translation)
  //   P0-4: Clamped superpages non-install (64G PG16K, 256T Sv57, oversized LA64 Huge)
  //   P0-5: LoongArch64 PWCL/PWCH monotonicity & contiguity (reversed/overlap/gap fault)
  //   P1-1: x86-32 PAE32 PDPTE reserved bits (all 7 + PS fault)
  //   P1-2: M-mode instruction fetch pointer masking bypass
  //   P1-3: Global G=1 cross-ASID & V=1 VS-Bare fill dedup (zero D=0 shadow thrash)
  //   P2-1: x86-64 PML4 2M & 1G _PAGE_PAT_LARGE (bit 12) valid with LUT=0
  //   P2-2: PTW-completion PMP denial consistency (cold store/fetch access faults)
  //   P2-3: mem_attr_lut_en_i=0 override with nonzero mem_attr_lut_i
  // ==========================================================================
  void suite7_redteam_regressions() {
    // --- R1 (P0-1): S_VPTE_RD entry cancel, post-offer stalled-ready cancel, cancelled Svadu write ---
    {
      // 1a & 1b: entry cancel (post_offer=false) AND post-offer stalled-ready cancel (post_offer=true)
      for (int post_offer = 0; post_offer < 2; ++post_offer) {
        ram.clear();
        reset_dut();
        mem_lat = 5;
        const uint64_t g_l2  = 0x01000000ull;
        const uint64_t vs_l2 = 0x00100000ull;
        const uint64_t hs_l2 = 0x00200000ull;
        const uint64_t pa_secret = 0x0000000080000000ull;
        const uint64_t pa_legit  = 0x0000000040000000ull;
        Write64(g_l2,  MakeRvPte(0x00000000ull, RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D));
        Write64(vs_l2, MakeRvPte(pa_secret,     RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D));
        Write64(hs_l2, MakeRvPte(pa_legit,      RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D));

        CsrState c;
        c.satp_mode = MODE_SV39; c.satp_root_pa = hs_l2; c.satp_asid = 1;
        c.vsatp_mode = MODE_SV39; c.vsatp_root_pa = vs_l2; c.vsatp_asid = 1;
        c.hgatp_mode = MODE_SV39; c.hgatp_root_pa = g_l2; c.hgatp_vmid = 1;
        apply_csrs(c);

        Req ri; ri.va = 0x1000ull; ri.kind = KIND_FETCH; ri.priv = PRIV_U; ri.v = true;
        Req rd; rd.va = 0x5000ull; rd.kind = KIND_LOAD;  rd.priv = PRIV_U; rd.v = false;
        drive_i(ri, true); tick(); drive_i(ri, false);
        drive_d0(rd, true); tick(); drive_d0(rd, false);

        bool cancelled = false;
        bool d0_done = false;
        uint64_t d0_pa = 0;
        bool d0_fault = true;
        for (int k = 0; k < 120; ++k) {
          dut.eval();
          if (!cancelled && dut.pte_req_valid_o && dut.pte_req_addr_o == vs_l2) {
            if (post_offer) {
              // First cycle: stall ready so vpte_req_offered_q latches 1
              force_pte_ready_low = true;
              tick();
              // Next cycle: cancel while ready stays low for 2 cycles, then release!
              dut.i_cancel_i = 1;
              tick();
              dut.i_cancel_i = 0;
              tick();
              force_pte_ready_low = false;
            } else {
              dut.i_cancel_i = 1;
              tick();
              dut.i_cancel_i = 0;
            }
            cancelled = true;
            continue;
          }
          if (dut.d0_rsp_valid_o) {
            d0_done = true;
            d0_pa = dut.d0_rsp_pa_o;
            d0_fault = (dut.d0_rsp_fault_o != 0);
            tick();
            break;
          }
          tick();
        }
        mem_lat = 1;
        force_pte_ready_low = false;
        check(cancelled && d0_done && !d0_fault && d0_pa == (pa_legit + 0x5000ull),
              std::string("S7-P0-1: S_VPTE_RD cancel (") +
                  (post_offer ? "post-offer stalled-ready" : "entry-cycle") +
                  ") has zero orphan cross-channel poisoning");
      }

      // 1c: Entry-cycle cancel on V=1 Svadu PTE write beat -> 0 writes, A bit untouched
      ram.clear();
      reset_dut();
      mem_lat = 2;
      const uint64_t g_l2 = 0x01000000ull, vs_l2 = 0x00100000ull;
      Write64(g_l2,  MakeRvPte(0x00000000ull, RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D));
      Write64(vs_l2, MakeRvPte(0x00000000ull, RV_V | RV_R | RV_W | RV_X | RV_U)); // A=0
      CsrState c;
      c.vsatp_mode = MODE_SV39; c.vsatp_root_pa = vs_l2;
      c.hgatp_mode = MODE_SV39; c.hgatp_root_pa = g_l2;
      c.adue = true; c.vs_adue = true;
      apply_csrs(c);

      uint32_t wr0 = total_pte_writes;
      Req rd; rd.va = 0x1000ull; rd.kind = KIND_LOAD; rd.priv = PRIV_U; rd.v = true;
      drive_d0(rd, true); tick(); drive_d0(rd, false);
      bool saw_we = false;
      for (int k = 0; k < 80; ++k) {
        dut.eval();
        if (!saw_we && dut.pte_req_valid_o && dut.pte_req_we_o && dut.pte_req_addr_o == vs_l2) {
          saw_we = true;
          dut.d0_cancel_i = 1;
          tick();
          dut.d0_cancel_i = 0;
          break;
        }
        tick();
      }
      for (int k = 0; k < 10; ++k) tick();
      mem_lat = 1;
      check(saw_we && total_pte_writes == wr0 && (Read64(vs_l2) & RV_A) == 0,
            "S7-P0-1: cancelled S_VPTE_RD Svadu write issues 0 memory writes");
    }

    // --- R2 (P0-2): 59-bit Sv57x4 GPA[58:55]!=0 L2->L1 refill + HFENCE.GVMA ---
    {
      ram.clear();
      reset_dut();
      const uint64_t va = 0x3000ull;
      const uint64_t gpa = 0x0080000000003000ull; // bit 55=1 (gpa[58:55]=1)
      const uint64_t pa_old = 0x40003000ull, pa_new = 0x50003000ull;
      const uint64_t g_l4 = 0x01000000ull, g_l3_lo = 0x01010000ull, g_l2_lo = 0x01020000ull;
      const uint64_t g_l3_hi = 0x01030000ull, g_l2_hi = 0x01040000ull;
      const uint64_t g_l1_hi = 0x01050000ull, g_l0_hi = 0x01060000ull;
      Write64(g_l4 + 0, MakeRvPte(g_l3_lo, RV_V));
      Write64(g_l3_lo + 0, MakeRvPte(g_l2_lo, RV_V));
      Write64(g_l2_lo + 0, MakeRvPte(0x0ull, RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D));
      uint64_t gv4 = (gpa >> 48) & 0x7FFull;
      Write64(g_l4 + gv4 * 8, MakeRvPte(g_l3_hi, RV_V));
      Write64(g_l3_hi + 0, MakeRvPte(g_l2_hi, RV_V));
      Write64(g_l2_hi + 0, MakeRvPte(g_l1_hi, RV_V));
      Write64(g_l1_hi + 0, MakeRvPte(g_l0_hi, RV_V));
      Write64(g_l0_hi + 3 * 8, MakeRvPte(pa_old, RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D));

      const uint64_t vs_l4 = 0x00100000ull, vs_l3 = 0x00110000ull, vs_l2 = 0x00120000ull;
      const uint64_t vs_l1 = 0x00130000ull, vs_l0 = 0x00140000ull;
      Write64(vs_l4 + 0, MakeRvPte(vs_l3, RV_V));
      Write64(vs_l3 + 0, MakeRvPte(vs_l2, RV_V));
      Write64(vs_l2 + 0, MakeRvPte(vs_l1, RV_V));
      Write64(vs_l1 + 0, MakeRvPte(vs_l0, RV_V));
      Write64(vs_l0 + 3 * 8, MakeRvPte(gpa, RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D));

      CsrState c;
      c.vsatp_mode = MODE_SV57; c.vsatp_root_pa = vs_l4; c.vsatp_asid = 1;
      c.hgatp_mode = MODE_SV57; c.hgatp_root_pa = g_l4;  c.hgatp_vmid = 5;
      apply_csrs(c);

      Req rd; rd.va = va; rd.kind = KIND_LOAD; rd.priv = PRIV_U; rd.v = true;
      Req ri; ri.va = va; ri.kind = KIND_FETCH; ri.priv = PRIV_U; ri.v = true;
      auto r1 = run_d0(rd);
      check(r1.valid && !r1.fault && r1.pa == pa_old && r1.hit_level == HIT_PTW,
            "S7-P0-2: 59b Sv57x4 GPA[58:55]!=0 initial walk");
      auto r2 = run_i(ri);
      check(r2.valid && !r2.fault && r2.pa == pa_old && r2.hit_level == HIT_L2 && r2.l2_sup,
            "S7-P0-2: 59b Sv57x4 GPA[58:55]!=0 hits L2 SupCAM (full 47b GPA preserved)");
      Write64(g_l0_hi + 3 * 8, MakeRvPte(pa_new, RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D));
      (void)fire_hfence_gvma(true, gpa, true, 5);
      auto r3 = run_i(ri);
      check(r3.valid && !r3.fault && r3.pa == pa_new && r3.hit_level == HIT_PTW,
            "S7-P0-2: HFENCE.GVMA invalidates 59b Sv57x4 GPA refilled from L2->L1");
    }

    // --- R3 (P0-3): Sv57x4 + PG16K full 59-bit GPA bit-58 support ---
    {
      ram.clear();
      reset_dut();
      const uint64_t g_l3 = 0x01000000ull; // 32 KiB aligned root (4096 entries)
      const uint64_t g_l2_lo = 0x01010000ull, g_l1_lo = 0x01020000ull, g_l0_lo = 0x01030000ull;
      const uint64_t g_l2_hi = 0x01040000ull, g_l1_hi = 0x01050000ull, g_l0_hi = 0x01060000ull;
      Write64(g_l3 + 0 * 8, MakeRvPte(g_l2_lo, RV_V));
      Write64(g_l2_lo + 0, MakeRvPte(g_l1_lo, RV_V));
      Write64(g_l1_lo + 0, MakeRvPte(g_l0_lo, RV_V));
      Write64(g_l0_lo + 1 * 8, MakeRvPte(0x20004000ull, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D));

      CsrState c;
      c.pg16k_split = true; c.g_pg16k = true;
      c.vsatp_mode = MODE_BARE; c.hgatp_mode = MODE_SV57;
      c.hgatp_root_pa = g_l3; c.hgatp_vmid = 3;
      apply_csrs(c);

      const uint64_t gpa0 = 0x0000000000004000ull;
      const uint64_t gpa1 = 0x0400000000004000ull; // bit 58 = 1 -> root index 2048
      Req r; r.kind = KIND_LOAD; r.priv = PRIV_U; r.v = true;
      r.va = gpa0;
      auto res0 = run_d0(r);
      check(res0.valid && !res0.fault && res0.pa == 0x20004000ull,
            "S7-P0-3: Sv57x4+PG16K bit58=0 translates");
      r.va = gpa1;
      auto res1 = run_d0(r);
      check(res1.valid && res1.fault && res1.guest && res1.cause == 21 && res1.htval == (gpa1 >> 2),
            "S7-P0-3: Sv57x4+PG16K unmapped bit58=1 faults with zero aliasing");

      // Now map root index 2048 -> distinct PA 0x30004000!
      Write64(g_l3 + 2048 * 8, MakeRvPte(g_l2_hi, RV_V));
      Write64(g_l2_hi + 0, MakeRvPte(g_l1_hi, RV_V));
      Write64(g_l1_hi + 0, MakeRvPte(g_l0_hi, RV_V));
      Write64(g_l0_hi + 1 * 8, MakeRvPte(0x30004000ull, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D));
      auto res2 = run_d0(r);
      check(res2.valid && !res2.fault && res2.pa == 0x30004000ull,
            "S7-P0-3: Sv57x4+PG16K mapped bit58=1 translates via 32 KiB root index 2048");
    }

    // --- R4 (P0-4): Clamped superpages non-install (64G PG16K, 256T Sv57, 4M LA64 Huge) ---
    {
      // 4a: 64G PG16K G-stage L2 leaf
      ram.clear();
      reset_dut();
      const uint64_t g_l3 = 0x01000000ull, g_l2 = 0x01010000ull;
      Write64(g_l3 + 0, MakeRvPte(g_l2, RV_V));
      Write64(g_l2 + 0, MakeRvPte(0x0ull, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D));
      CsrState c;
      c.pg16k_split = true; c.g_pg16k = true;
      c.vsatp_mode = MODE_BARE; c.hgatp_mode = MODE_SV48;
      c.hgatp_root_pa = g_l3; c.hgatp_vmid = 4;
      apply_csrs(c);
      Req r; r.va = 0x0000000040004000ull; r.kind = KIND_LOAD; r.priv = PRIV_U; r.v = true;
      auto a1 = run_d0(r);
      check(a1.valid && !a1.fault && a1.pa == r.va && a1.hit_level == HIT_PTW,
            "S7-P0-4a: 64G PG16K G-leaf returns exact PA");
      Write64(g_l2 + 0, 0ull);
      (void)fire_hfence_gvma(true, 0ull, true, 4);
      auto a2 = run_d0(r);
      check(a2.valid && a2.fault && a2.guest && a2.cause == 21,
            "S7-P0-4a: 64G PG16K non-install prevents HFENCE.GVMA bypass");

      // 4b: 256T Sv57 L4 leaf
      ram.clear();
      reset_dut();
      const uint64_t l4 = 0x01000000ull;
      Write64(l4 + 0, MakeRvPte(0x0ull, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D));
      CsrState c2; c2.satp_mode = MODE_SV57; c2.satp_root_pa = l4; c2.satp_asid = 2;
      apply_csrs(c2);
      Req r2; r2.va = 0x0000008000001000ull; r2.kind = KIND_LOAD; r2.priv = PRIV_U;
      auto b1 = run_d0(r2);
      check(b1.valid && !b1.fault && b1.pa == r2.va && b1.hit_level == HIT_PTW,
            "S7-P0-4b: 256T Sv57 L4 leaf returns exact PA");
      Write64(l4 + 0, 0ull);
      (void)fire_sfence(true, 0ull, false, 0);
      auto b2 = run_d0(r2);
      check(b2.valid && b2.fault && b2.cause == 13,
            "S7-P0-4b: 256T Sv57 non-install prevents SFENCE.VMA bypass");

      // 4c: Oversized/non-native LA64 4 MiB Huge leaf (b1=22, clamped to 2M)
      ram.clear();
      reset_dut();
      const uint64_t la_d1 = 0x00100000ull;
      Write64(la_d1 + 0, MakeLaLeaf(0x40000000ull, LA_V | LA_P | LA_D | LA_W | LA_PLV3 | LA_HUGE | LA_MAT_CC));
      CsrState c3;
      c3.fmt_ext = FEXT_LA64; c3.satp_mode = MODE_SV39; c3.satp_root_pa = la_d1;
      c3.la_pwcl = MakePwcl(12, 10, 22, 10, 0, 0); // PT=12/10 (top=22), Dir1=22/10 (4M Huge!)
      apply_csrs(c3);
      Req r3; r3.va = 0x00201000ull; r3.kind = KIND_LOAD; r3.priv = PRIV_U; // +2M inside 4M Huge
      auto l1 = run_d0(r3);
      check(l1.valid && !l1.fault && l1.pa == 0x40201000ull,
            "S7-P0-4c: LA64 non-native 4M Huge returns exact PA");
      Write64(la_d1 + 0, 0ull);
      (void)fire_sfence(true, 0ull, false, 0);
      auto l2 = run_d0(r3);
      check(l2.valid && l2.fault && l2.cause == 13,
            "S7-P0-4c: LA64 non-native 4M Huge non-install prevents SFENCE bypass");
    }

    // --- R5 (P0-5): LoongArch64 non-monotonic / overlapping / gapped PWCL faults with 0 reads ---
    {
      ram.clear();
      reset_dut();
      CsrState c;
      c.fmt_ext = FEXT_LA64; c.satp_mode = MODE_SV39; c.satp_root_pa = 0x00100000ull;
      const uint32_t bad_pwcls[3] = {
          MakePwcl(21, 9, 12, 9, 0, 0), // reversed (b0=21 > b1=12)
          MakePwcl(12, 9, 18, 9, 0, 0), // overlapping (top0=21 > b1=18)
          MakePwcl(12, 9, 22, 9, 0, 0)  // gapped (top0=21 < b1=22)
      };
      Req r; r.va = 0x1000ull; r.kind = KIND_LOAD; r.priv = PRIV_U;
      for (int i = 0; i < 3; ++i) {
        c.la_pwcl = bad_pwcls[i];
        apply_csrs(c);
        auto res = run_d0(r);
        check(res.valid && res.fault && res.cause == 13 && res.pte_reads == 0,
              "S7-P0-5: malformed LA64 PWCL case " + std::to_string(i) + " faults with 0 PTE reads");
      }
    }

    // --- R6 (P1-1): x86-32 PAE32 PDPTE reserved bits (all 7 + PS) fault ---
    {
      ram.clear();
      reset_dut();
      const uint64_t pdpt = 0x00100000ull, pd = 0x00110000ull, pt = 0x00120000ull;
      Write64(pd + 0, MakeX86Entry(pt, X86_P | X86_RW | X86_US | X86_A));
      Write64(pt + 8, MakeX86Entry(0x00501000ull, X86_P | X86_RW | X86_US | X86_A | X86_D));
      CsrState c;
      c.fmt_ext = FEXT_PAE32; c.satp_mode = MODE_SV39; c.satp_root_pa = pdpt;
      apply_csrs(c);
      const uint64_t rsvd_bits[8] = {
          1ull << 63, 1ull << 52, 1ull << 8, 1ull << 7,
          1ull << 6,  1ull << 5,  1ull << 2, 1ull << 1
      };
      Req r; r.va = 0x1000ull; r.kind = KIND_LOAD; r.priv = PRIV_U;
      bool all_faulted = true;
      for (uint64_t m : rsvd_bits) {
        (void)fire_sfence(false, 0, false, 0);
        Write64(pdpt + 0, MakeX86Entry(pd, X86_P) | m);
        auto res = run_d0(r);
        if (!(res.valid && res.fault && res.cause == 13)) all_faulted = false;
      }
      check(all_faulted, "S7-P1-1: all 8 PAE32 PDPTE reserved bits fault cleanly");
    }

    // --- R7 (P1-2): M-mode instruction fetch pointer masking bypass ---
    {
      ram.clear();
      reset_dut();
      CsrState c; c.satp_mode = MODE_SV39; c.satp_root_pa = 0x00100000ull;
      apply_csrs(c);
      Req ri;
      ri.va = 0x8000000000001000ull; ri.kind = KIND_FETCH; ri.priv = PRIV_M;
      ri.pmask_en = true; ri.pmlen = 7;
      auto res = run_i(ri);
      check(res.valid && !res.fault && res.bare && res.pa == ri.va && !res.va_masked,
            "S7-P1-2: M-mode instruction fetch never pointer-masked");
    }

    // --- R8 (P1-3): Global G=1 cross-ASID & V=1 VS-Bare fill dedup ---
    {
      ram.clear();
      reset_dut();
      const uint64_t l2 = 0x00100000ull, l1 = 0x00110000ull, l0 = 0x00120000ull;
      Write64(l2 + 0, MakeRvPte(l1, RV_V));
      Write64(l1 + 0, MakeRvPte(l0, RV_V));
      Write64(l0 + 2 * 8, MakeRvPte(0x00502000ull, RV_V | RV_R | RV_W | RV_U | RV_G | RV_A)); // D=0
      CsrState c; c.satp_mode = MODE_SV39; c.satp_root_pa = l2; c.satp_asid = 1; c.adue = true;
      apply_csrs(c);
      Req rd; rd.va = 0x2000ull; rd.kind = KIND_LOAD; rd.priv = PRIV_U;
      auto g1 = run_d0(rd);
      check(g1.valid && !g1.fault && g1.hit_level == HIT_PTW, "S7-P1-3: initial G=1 D=0 load");
      c.satp_asid = 2; apply_csrs(c);
      rd.kind = KIND_STORE;
      auto g2 = run_d0(rd);
      check(g2.valid && !g2.fault && g2.hit_level == HIT_PTW, "S7-P1-3: ASID=2 store upgrades D=1");
      auto g3 = run_d0(rd);
      c.satp_asid = 1; apply_csrs(c);
      auto g4 = run_d0(rd);
      check(g3.valid && !g3.fault && g3.hit_level == HIT_L1 &&
            g4.valid && !g4.fault && g4.hit_level == HIT_L1,
            "S7-P1-3: Global G=1 dedup overwrites D=0 slot across ASIDs (L1 hits on ASID 2 & 1)");

      // V=1 VS-Bare + G-paged cross-ASID D=0->D=1 dedup
      const uint64_t gl2 = 0x01000000ull;
      Write64(gl2 + 0, MakeRvPte(0x40000000ull, RV_V | RV_R | RV_W | RV_U | RV_A)); // G 1G D=0
      c.vsatp_mode = MODE_BARE; c.vsatp_asid = 1;
      c.hgatp_mode = MODE_SV39; c.hgatp_root_pa = gl2; c.hgatp_vmid = 3;
      apply_csrs(c);
      Req rv; rv.va = 0x3000ull; rv.kind = KIND_LOAD; rv.priv = PRIV_U; rv.v = true;
      (void)run_d0(rv);
      c.vsatp_asid = 2; apply_csrs(c);
      rv.kind = KIND_STORE;
      (void)run_d0(rv);
      auto rv_hit = run_d0(rv);
      check(rv_hit.valid && !rv_hit.fault && rv_hit.hit_level == HIT_L1,
            "S7-P1-3: V=1 VS-Bare dedup ignores ASID and overwrites D=0 slot in place");
    }

    // --- R9 (P2-1) & R11 (P2-3): x86-64 PML4 2M/1G PAT(bit12) with LUT=0 + LUT override ---
    {
      ram.clear();
      reset_dut();
      const uint64_t pml4 = 0x00100000ull, pdpt = 0x00110000ull, pd = 0x00120000ull;
      Write64(pml4 + 0, MakeX86Entry(pdpt, X86_P | X86_RW | X86_US | X86_A));
      Write64(pdpt + 0, MakeX86Entry(pd,   X86_P | X86_RW | X86_US | X86_A));
      Write64(pd   + 0, MakeX86Entry(0x00400000ull, X86_P | X86_RW | X86_US | X86_A | X86_D | X86_PS | X86_PAT_PS));
      Write64(pdpt + 1 * 8, MakeX86Entry(0x80000000ull, X86_P | X86_RW | X86_US | X86_A | X86_D | X86_PS | X86_PAT_PS));

      CsrState c;
      c.fmt_ext = FEXT_PML4; c.satp_mode = MODE_SV48; c.satp_root_pa = pml4;
      c.mem_attr_lut_en = false;
      c.mem_attr_lut = 0xAAAAu; // ALL entries IO(2), MUST BE IGNORED when lut_en=0!
      apply_csrs(c);

      Req r; r.kind = KIND_LOAD; r.priv = PRIV_U;
      r.va = 0x00001234ull;
      auto p2m = run_d0(r);
      check(p2m.valid && !p2m.fault && p2m.pa == 0x00401234ull && p2m.pg_sz == PG_2M && p2m.pbmt == 0,
            "S7-P2-1/P2-3: x86-64 PML4 2M PAT(bit12)=1 succeeds & LUT=0xAAAA ignored when lut_en=0");
      r.va = 0x40005678ull;
      auto p1g = run_d0(r);
      check(p1g.valid && !p1g.fault && p1g.pa == 0x80005678ull && p1g.pg_sz == PG_1G && p1g.pbmt == 0,
            "S7-P2-1/P2-3: x86-64 PML4 1G PAT(bit12)=1 succeeds & LUT=0xAAAA ignored when lut_en=0");
    }

    // --- R10 (P2-2): Cold PTW-completion PMP denial consistency (Store cause=7, Fetch cause=1) ---
    {
      ram.clear();
      reset_dut();
      const uint64_t l2 = 0x00100000ull, l1 = 0x00110000ull, l0 = 0x00120000ull;
      Write64(l2 + 0, MakeRvPte(l1, RV_V));
      Write64(l1 + 0, MakeRvPte(l0, RV_V));
      Write64(l0 + 1 * 8, MakeRvPte(0x00601000ull, RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D));
      Write64(l0 + 2 * 8, MakeRvPte(0x00602000ull, RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D));
      CsrState c; c.satp_mode = MODE_SV39; c.satp_root_pa = l2; c.satp_asid = 1;
      apply_csrs(c);

      // PMP R-only (rwx=3'b001, m=1, valid=1)
      dut.pmp_fill_valid_i = 1; dut.pmp_fill_rwx_i = 1; dut.pmp_fill_m_i = 1; dut.pmp_fill_l_i = 0;
      Req rs; rs.va = 0x1000ull; rs.kind = KIND_STORE; rs.priv = PRIV_U;
      auto r_st = run_d0(rs);
      check(r_st.valid && r_st.fault && r_st.cause == 7 && r_st.hit_level == HIT_PTW,
            "S7-P2-2: cold PTW store to R-only PMP raises Store Access Fault (cause=7)");
      Req rf; rf.va = 0x2000ull; rf.kind = KIND_FETCH; rf.priv = PRIV_U;
      auto r_if = run_i(rf);
      check(r_if.valid && r_if.fault && r_if.cause == 1 && r_if.hit_level == HIT_PTW,
            "S7-P2-2: cold PTW fetch to R-only PMP raises Fetch Access Fault (cause=1)");
      // Subsequent load to page 1 hits L1 cleanly with R-only PMP!
      rs.kind = KIND_LOAD;
      auto r_ld = run_d0(rs);
      check(r_ld.valid && !r_ld.fault && r_ld.hit_level == HIT_L1 && r_ld.pa == 0x00601000ull,
            "S7-P2-2: subsequent load to cached R-only PMP entry hits L1 cleanly");
      dut.pmp_fill_rwx_i = 7;
    }

    check(proto_violations == 0, "S7: zero PTE valid/ready protocol violations across all 7 suites");

    // Fold final architectural counters into FNV-1a parity signature
    hash_mix(dut.o_l1i_hit_ctr);
    hash_mix(dut.o_l1d_hit_ctr);
    hash_mix(dut.o_l2_hit_ctr);
    hash_mix(dut.o_l2_sup_hit_ctr);
    hash_mix(dut.o_l2_miss_ctr);
    hash_mix(dut.o_ptw_walk_ctr);
    hash_mix(dut.o_ptw2_walk_ctr);
    hash_mix(dut.o_ptw2_leaf_ctr);
    hash_mix(dut.o_ptw2_fault_ctr);
    hash_mix(dut.o_ptw2_guest_fault_ctr);
    hash_mix(dut.o_stale_drop_ctr);
    hash_mix(dut.o_cancel_ctr);
    hash_mix(dut.o_sfence_ctr);
    hash_mix(total_pte_reads);
    hash_mix(total_pte_writes);
    hash_mix(total_cas_cmps);
  }
};

} // namespace

int main(int argc, char** argv) {
  Harness h(argc, argv);

  h.suite1_riscv_sv57_and_pmask();
  h.suite2_x86_pml5_and_pae32();
  h.suite3_armv8_granules_ttbr1_tbi_dbm();
  h.suite4_loongarch64();
  h.suite5_v1_clamping_attack_and_gro_trap();
  h.suite6_fences_stale_cancel_dualport();
  h.suite7_redteam_regressions();

  std::printf("W4_V31_MMU_E2E: checks=%d fails=%d cycles=%llu parity_hash=0x%016llx\n",
              h.checks, h.fails,
              static_cast<unsigned long long>(h.cycle),
              static_cast<unsigned long long>(h.sig_hash));
  return (h.fails == 0) ? 0 : 1;
}
