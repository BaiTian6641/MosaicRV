// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_w4_v31_hier_mmu.cpp -- W4 Chimera-Omni v3.1 Phase 1A Hierarchical MMU
// Directed + Stress Unit Testbench & H0 == H1 Bit-Exact Parity Verifier.
//
// Compiles against `mosaic_hier_mmu` BOTH:
//   - H0: behavioral 1-cycle sync-read SRAM (`w4_sram_1rw_ics55` fallback)
//   - H1: `-DUSE_ICS55_SRAM_MACROS` linked with unmodified official vendor
//         `ics55_ecos_sram_128x64_m4_vt2.v` under Verilator `--timing`
// and emits a cycle-exact FNV-1a signature over all responses & counters to
// prove 100% bit-exact H0 == H1 parity.
// ============================================================================

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <unordered_map>
#include <vector>

#include "Vmosaic_hier_mmu.h"
#include "verilated.h"

namespace {

// Encodings matching rtl/common/mosaic_htlb_pkg.sv
constexpr uint8_t KIND_LOAD  = 0;
constexpr uint8_t KIND_STORE = 1;
constexpr uint8_t KIND_FETCH = 2;

constexpr uint8_t PRIV_U = 0;
constexpr uint8_t PRIV_S = 1;
constexpr uint8_t PRIV_M = 3;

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

uint64_t pg_size_bytes(uint8_t pg_sz) {
  switch (pg_sz) {
    case PG_4K:   return 1ULL << 12;
    case PG_16K:  return 1ULL << 14;
    case PG_64K:  return 1ULL << 16;
    case PG_2M:   return 1ULL << 21;
    case PG_32M:  return 1ULL << 25;
    case PG_1G:   return 1ULL << 30;
    case PG_512M: return 1ULL << 29;
    case PG_512G: return 1ULL << 39;
    default:      return 1ULL << 12;
  }
}

uint64_t compose_expected_pa(uint64_t base_pa, uint64_t va, uint8_t pg_sz) {
  uint64_t mask = pg_size_bytes(pg_sz) - 1ULL;
  return ((base_pa & ~mask) | (va & mask)) & ((1ULL << 56) - 1ULL);
}

struct PtwEntry {
  uint64_t pa_base   = 0;
  uint64_t gpa_base  = 0;
  uint8_t  pg_sz     = PG_4K;
  uint8_t  g_pg_sz   = PG_4K;
  uint8_t  perms     = 0xF; // {X,W,R,U}
  uint8_t  attr      = 0x3; // {G=0,A=1,D=1}
  uint8_t  pbmt      = 0;
  uint8_t  g_perms   = 0xF;
  uint8_t  g_attr    = 0x3;
  uint8_t  g_pbmt    = 0;
  bool     fault     = false;
  uint8_t  cause     = 0;
  bool     guest     = false;
  uint64_t htval     = 0;
  uint64_t htinst    = 0;
  bool     pmp_valid = true;
  uint8_t  pmp_rwx   = 0x7;
  bool     pmp_l     = false;
  bool     pmp_m     = true;
};

struct ReqCfg {
  uint64_t va         = 0;
  uint8_t  kind       = KIND_LOAD;
  uint8_t  perm_kind  = 3; // same as kind
  uint8_t  priv       = PRIV_U;
  bool     v          = false;
  bool     vs_paged   = true;
  bool     g_paged    = false;
  uint8_t  va_width   = VAW_39B;
  uint8_t  g_va_width = VAW_39B;
  uint16_t asid       = 1;
  uint16_t vmid       = 0;
  bool     tid        = false;
  bool     pg16k      = false;
  bool     g_pg16k    = false;
  bool     sum        = false;
  bool     mxr        = false;
  bool     vs_sum     = false;
  bool     vs_mxr     = false;
  bool     pbmte      = true;
  bool     vs_pbmte   = true;
  bool     sse_en     = true;
  bool     vs_sse_en  = true;
  bool     bypass_pbmt = false;
};

struct RspInfo {
  bool     valid     = false;
  uint64_t pa        = 0;
  bool     fault     = false;
  uint8_t  cause     = 0;
  uint8_t  pbmt      = 0;
  uint8_t  perms     = 0;
  bool     bare      = false;
  bool     pte_ss    = false;
  bool     guest     = false;
  uint64_t htval     = 0;
  uint8_t  pg_sz     = 0;
  bool     pmp_known = false;
  bool     pmp_allow = false;
  uint8_t  hit_level = 0;
  int      cycles    = 0;
  int      l2_lat    = -1;
  bool     l2_sup    = false;
};

struct Harness {
  VerilatedContext ctx;
  Vmosaic_hier_mmu dut;
  int checks = 0;
  int fails  = 0;
  uint64_t cycle = 0;
  uint64_t sig_hash = 0xcbf29ce484222325ULL;

  // Programmable mock PTW
  bool ptw_auto = true;
  int  ptw_delay = 2;
  bool ptw_inflight = false;
  int  ptw_cnt = 0;
  PtwEntry ptw_pending;
  uint64_t ptw_req_va = 0;
  uint8_t  ptw_req_kind = 0;
  PtwEntry ptw_override;
  bool     use_ptw_override = false;
  int      ptw_launches = 0;

  Harness(int argc, char** argv) : dut(&ctx) {
    ctx.commandArgs(argc, argv);
    clear_inputs();
    dut.clk = 0;
    dut.rst = 1;
    dut.eval();
    advance(200);
  }

  void hash_mix(uint64_t v) {
    sig_hash ^= v;
    sig_hash *= 0x100000001b3ULL;
  }

  void clear_inputs() {
    dut.i_req_valid_i = 0;
    dut.i_va_i = 0;
    dut.i_priv_i = PRIV_U;
    dut.i_v_i = 0;
    dut.i_vs_paged_i = 1;
    dut.i_g_paged_i = 0;
    dut.i_va_width_i = VAW_39B;
    dut.i_g_va_width_i = VAW_39B;
    dut.i_asid_i = 0;
    dut.i_vmid_i = 0;
    dut.i_tid_i = 0;
    dut.i_pg16k_i = 0;
    dut.i_g_pg16k_i = 0;
    dut.i_sum_i = 0;
    dut.i_mxr_i = 0;
    dut.i_vs_sum_i = 0;
    dut.i_vs_mxr_i = 0;
    dut.i_pbmte_i = 1;
    dut.i_vs_pbmte_i = 1;
    dut.i_sse_en_i = 1;
    dut.i_vs_sse_en_i = 1;
    dut.i_bypass_pbmt_chk_i = 0;
    dut.i_cancel_i = 0;
    dut.i_rsp_ready_i = 1;

    dut.d0_req_valid_i = 0;
    dut.d0_va_i = 0;
    dut.d0_kind_i = KIND_LOAD;
    dut.d0_perm_kind_i = 3;
    dut.d0_priv_i = PRIV_U;
    dut.d0_v_i = 0;
    dut.d0_vs_paged_i = 1;
    dut.d0_g_paged_i = 0;
    dut.d0_va_width_i = VAW_39B;
    dut.d0_g_va_width_i = VAW_39B;
    dut.d0_asid_i = 0;
    dut.d0_vmid_i = 0;
    dut.d0_tid_i = 0;
    dut.d0_pg16k_i = 0;
    dut.d0_g_pg16k_i = 0;
    dut.d0_sum_i = 0;
    dut.d0_mxr_i = 0;
    dut.d0_vs_sum_i = 0;
    dut.d0_vs_mxr_i = 0;
    dut.d0_pbmte_i = 1;
    dut.d0_vs_pbmte_i = 1;
    dut.d0_sse_en_i = 1;
    dut.d0_vs_sse_en_i = 1;
    dut.d0_bypass_pbmt_chk_i = 0;
    dut.d0_cancel_i = 0;
    dut.d0_rsp_ready_i = 1;

    dut.d1_req_valid_i = 0;
    dut.d1_va_i = 0;
    dut.d1_kind_i = KIND_LOAD;
    dut.d1_perm_kind_i = 3;
    dut.d1_priv_i = PRIV_U;
    dut.d1_v_i = 0;
    dut.d1_vs_paged_i = 1;
    dut.d1_g_paged_i = 0;
    dut.d1_va_width_i = VAW_39B;
    dut.d1_g_va_width_i = VAW_39B;
    dut.d1_asid_i = 0;
    dut.d1_vmid_i = 0;
    dut.d1_tid_i = 0;
    dut.d1_pg16k_i = 0;
    dut.d1_g_pg16k_i = 0;
    dut.d1_sum_i = 0;
    dut.d1_mxr_i = 0;
    dut.d1_vs_sum_i = 0;
    dut.d1_vs_mxr_i = 0;
    dut.d1_pbmte_i = 1;
    dut.d1_vs_pbmte_i = 1;
    dut.d1_sse_en_i = 1;
    dut.d1_vs_sse_en_i = 1;
    dut.d1_bypass_pbmt_chk_i = 0;

    dut.ptw_req_ready_i = 1;
    dut.ptw_rsp_valid_i = 0;
    dut.ptw_rsp_pa_i = 0;
    dut.ptw_rsp_fault_i = 0;
    dut.ptw_rsp_cause_i = 0;
    dut.ptw_rsp_tval_i = 0;
    dut.ptw_rsp_bare_i = 0;
    dut.ptw_rsp_pg_sz_i = PG_4K;
    dut.ptw_rsp_g_pg_sz_i = PG_4K;
    dut.ptw_rsp_gpa_i = 0;
    dut.ptw_rsp_perms_i = 0xF;
    dut.ptw_rsp_attr_i = 0x3;
    dut.ptw_rsp_pbmt_i = 0;
    dut.ptw_rsp_g_perms_i = 0xF;
    dut.ptw_rsp_g_attr_i = 0x3;
    dut.ptw_rsp_g_pbmt_i = 0;
    dut.ptw_rsp_guest_i = 0;
    dut.ptw_rsp_htval_i = 0;
    dut.ptw_rsp_htinst_i = 0;
    dut.ptw_rsp_pmp_valid_i = 1;
    dut.ptw_rsp_pmp_rwx_i = 0x7;
    dut.ptw_rsp_pmp_l_i = 0;
    dut.ptw_rsp_pmp_m_i = 1;

    dut.tid_tag_en_i = 0;
    dut.sfence_valid_i = 0;
    dut.sfence_va_i = 0;
    dut.sfence_has_va_i = 0;
    dut.sfence_asid_i = 0;
    dut.sfence_has_asid_i = 0;
    dut.sfence_va_width_i = VAW_39B;

    dut.hfence_vvma_valid_i = 0;
    dut.hfence_vvma_va_i = 0;
    dut.hfence_vvma_has_va_i = 0;
    dut.hfence_vvma_asid_i = 0;
    dut.hfence_vvma_has_asid_i = 0;
    dut.hfence_vvma_vmid_i = 0;
    dut.hfence_vvma_va_width_i = VAW_39B;

    dut.hfence_gvma_valid_i = 0;
    dut.hfence_gvma_gpa_i = 0;
    dut.hfence_gvma_has_gpa_i = 0;
    dut.hfence_gvma_vmid_i = 0;
    dut.hfence_gvma_has_vmid_i = 0;
    dut.hfence_gvma_va_width_i = VAW_39B;

    dut.satp_write_i = 0;
    dut.pmp_csr_flush_i = 0;
    dut.tid_flush_valid_i = 0;
    dut.tid_flush_id_i = 0;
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

  void service_mock_ptw_pre_edge() {
    if (!ptw_auto) return;
    if (ptw_inflight && ptw_cnt == 0) {
      dut.ptw_rsp_valid_i    = 1;
      dut.ptw_rsp_pa_i       = compose_expected_pa(ptw_pending.pa_base, ptw_req_va, ptw_pending.pg_sz);
      dut.ptw_rsp_fault_i    = ptw_pending.fault ? 1 : 0;
      dut.ptw_rsp_cause_i    = ptw_pending.cause;
      dut.ptw_rsp_tval_i     = ptw_req_va;
      dut.ptw_rsp_bare_i     = 0;
      dut.ptw_rsp_pg_sz_i    = ptw_pending.pg_sz;
      dut.ptw_rsp_g_pg_sz_i  = ptw_pending.g_pg_sz;
      dut.ptw_rsp_gpa_i      = ptw_pending.gpa_base;
      dut.ptw_rsp_perms_i    = ptw_pending.perms;
      dut.ptw_rsp_attr_i     = ptw_pending.attr;
      dut.ptw_rsp_pbmt_i     = ptw_pending.pbmt;
      dut.ptw_rsp_g_perms_i  = ptw_pending.g_perms;
      dut.ptw_rsp_g_attr_i   = ptw_pending.g_attr;
      dut.ptw_rsp_g_pbmt_i   = ptw_pending.g_pbmt;
      dut.ptw_rsp_guest_i    = ptw_pending.guest ? 1 : 0;
      dut.ptw_rsp_htval_i    = ptw_pending.htval;
      dut.ptw_rsp_htinst_i   = ptw_pending.htinst;
      dut.ptw_rsp_pmp_valid_i = ptw_pending.pmp_valid ? 1 : 0;
      dut.ptw_rsp_pmp_rwx_i  = ptw_pending.pmp_rwx;
      dut.ptw_rsp_pmp_l_i    = ptw_pending.pmp_l ? 1 : 0;
      dut.ptw_rsp_pmp_m_i    = ptw_pending.pmp_m ? 1 : 0;
    } else {
      dut.ptw_rsp_valid_i = 0;
    }
    dut.ptw_req_ready_i = ptw_inflight ? 0 : 1;
  }

  void tick() {
    service_mock_ptw_pre_edge();
    dut.eval();

    bool ptw_acc  = ptw_auto && dut.ptw_req_valid_o && dut.ptw_req_ready_i;
    bool ptw_done = ptw_auto && dut.ptw_rsp_valid_i && dut.ptw_rsp_ready_o;
    bool ptw_canc = ptw_auto && dut.ptw_cancel_o;
    uint64_t req_va_snap   = dut.ptw_req_va_o;
    uint16_t req_asid_snap = dut.ptw_req_asid_o;
    uint16_t req_vmid_snap = dut.ptw_req_vmid_o;
    uint8_t  req_v_snap    = dut.ptw_req_v_o;
    uint8_t  req_kind_snap = dut.ptw_req_kind_o;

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

    if (ptw_auto) {
      if (ptw_canc) {
        ptw_inflight = false;
        ptw_cnt = 0;
      } else if (ptw_done) {
        ptw_inflight = false;
        ptw_cnt = 0;
      } else if (ptw_inflight && ptw_cnt > 0) {
        --ptw_cnt;
      }
      if (ptw_acc) {
        ptw_inflight = true;
        ptw_cnt = ptw_delay;
        ptw_req_va = req_va_snap;
        ptw_req_kind = req_kind_snap;
        ++ptw_launches;
        if (use_ptw_override) {
          ptw_pending = ptw_override;
        } else {
          PtwEntry e;
          uint64_t salt = (static_cast<uint64_t>(req_v_snap) << 36) |
                          (static_cast<uint64_t>(req_vmid_snap & 0x3FF) << 26) |
                          (static_cast<uint64_t>(req_asid_snap & 0xFF) << 18);
          e.pa_base  = 0x0000000100000000ULL + salt + (req_va_snap & 0x00000000FFFFF000ULL);
          e.gpa_base = (req_va_snap & 0x00000000FFFFF000ULL) ^ 0x0000000020000000ULL;
          e.pg_sz    = PG_4K;
          e.g_pg_sz  = PG_4K;
          e.perms    = 0xF;
          e.attr     = 0x3;
          ptw_pending = e;
        }
      }
    }

    // Fold observable outputs into cycle-exact H0 == H1 parity signature
    if (!dut.rst) {
      uint64_t obs = (static_cast<uint64_t>(dut.i_rsp_valid_o) << 0) |
                     (static_cast<uint64_t>(dut.i_rsp_fault_o) << 1) |
                     (static_cast<uint64_t>(dut.i_rsp_hit_level_o) << 2) |
                     (static_cast<uint64_t>(dut.d0_rsp_valid_o) << 4) |
                     (static_cast<uint64_t>(dut.d0_rsp_fault_o) << 5) |
                     (static_cast<uint64_t>(dut.d0_rsp_hit_level_o) << 6) |
                     (static_cast<uint64_t>(dut.d1_rsp_valid_o) << 8) |
                     (static_cast<uint64_t>(dut.d1_rsp_hit_o) << 9) |
                     (static_cast<uint64_t>(dut.o_l2_rsp_valid) << 10) |
                     (static_cast<uint64_t>(dut.o_l2_rsp_hit) << 11) |
                     (static_cast<uint64_t>(dut.o_l2_rsp_from_sup) << 12) |
                     (static_cast<uint64_t>(dut.o_inv_busy) << 13);
      hash_mix(obs);
      if (dut.i_rsp_valid_o)  hash_mix(dut.i_rsp_pa_o ^ (static_cast<uint64_t>(dut.i_rsp_cause_o) << 56));
      if (dut.d0_rsp_valid_o) hash_mix(dut.d0_rsp_pa_o ^ (static_cast<uint64_t>(dut.d0_rsp_cause_o) << 56));
      if (dut.d1_rsp_valid_o) hash_mix(dut.d1_rsp_pa_o ^ (static_cast<uint64_t>(dut.d1_rsp_cause_o) << 56));
    }
  }

  void reset_dut() {
    clear_inputs();
    ptw_inflight = false;
    ptw_cnt = 0;
    use_ptw_override = false;
    dut.rst = 1;
    for (int i = 0; i < 4; ++i) tick();
    dut.rst = 0;
    tick();
  }

  void check(bool cond, const char* msg) {
    ++checks;
    if (!cond) {
      ++fails;
      std::fprintf(stderr, "FAIL [%d] (cyc=%llu): %s\n", fails,
                   static_cast<unsigned long long>(cycle), msg);
    }
  }

  void drive_i(const ReqCfg& r, bool valid) {
    dut.i_req_valid_i       = valid ? 1 : 0;
    dut.i_va_i              = r.va;
    dut.i_priv_i            = r.priv;
    dut.i_v_i               = r.v ? 1 : 0;
    dut.i_vs_paged_i        = r.vs_paged ? 1 : 0;
    dut.i_g_paged_i         = r.g_paged ? 1 : 0;
    dut.i_va_width_i        = r.va_width;
    dut.i_g_va_width_i      = r.g_va_width;
    dut.i_asid_i            = r.asid;
    dut.i_vmid_i            = r.vmid;
    dut.i_tid_i             = r.tid ? 1 : 0;
    dut.i_pg16k_i           = r.pg16k ? 1 : 0;
    dut.i_g_pg16k_i         = r.g_pg16k ? 1 : 0;
    dut.i_sum_i             = r.sum ? 1 : 0;
    dut.i_mxr_i             = r.mxr ? 1 : 0;
    dut.i_vs_sum_i          = r.vs_sum ? 1 : 0;
    dut.i_vs_mxr_i          = r.vs_mxr ? 1 : 0;
    dut.i_pbmte_i           = r.pbmte ? 1 : 0;
    dut.i_vs_pbmte_i        = r.vs_pbmte ? 1 : 0;
    dut.i_sse_en_i          = r.sse_en ? 1 : 0;
    dut.i_vs_sse_en_i       = r.vs_sse_en ? 1 : 0;
    dut.i_bypass_pbmt_chk_i = r.bypass_pbmt ? 1 : 0;
  }

  void drive_d0(const ReqCfg& r, bool valid) {
    dut.d0_req_valid_i       = valid ? 1 : 0;
    dut.d0_va_i              = r.va;
    dut.d0_kind_i            = r.kind;
    dut.d0_perm_kind_i       = r.perm_kind;
    dut.d0_priv_i            = r.priv;
    dut.d0_v_i               = r.v ? 1 : 0;
    dut.d0_vs_paged_i        = r.vs_paged ? 1 : 0;
    dut.d0_g_paged_i         = r.g_paged ? 1 : 0;
    dut.d0_va_width_i        = r.va_width;
    dut.d0_g_va_width_i      = r.g_va_width;
    dut.d0_asid_i            = r.asid;
    dut.d0_vmid_i            = r.vmid;
    dut.d0_tid_i             = r.tid ? 1 : 0;
    dut.d0_pg16k_i           = r.pg16k ? 1 : 0;
    dut.d0_g_pg16k_i         = r.g_pg16k ? 1 : 0;
    dut.d0_sum_i             = r.sum ? 1 : 0;
    dut.d0_mxr_i             = r.mxr ? 1 : 0;
    dut.d0_vs_sum_i          = r.vs_sum ? 1 : 0;
    dut.d0_vs_mxr_i          = r.vs_mxr ? 1 : 0;
    dut.d0_pbmte_i           = r.pbmte ? 1 : 0;
    dut.d0_vs_pbmte_i        = r.vs_pbmte ? 1 : 0;
    dut.d0_sse_en_i          = r.sse_en ? 1 : 0;
    dut.d0_vs_sse_en_i       = r.vs_sse_en ? 1 : 0;
    dut.d0_bypass_pbmt_chk_i = r.bypass_pbmt ? 1 : 0;
  }

  void drive_d1(const ReqCfg& r, bool valid) {
    dut.d1_req_valid_i       = valid ? 1 : 0;
    dut.d1_va_i              = r.va;
    dut.d1_kind_i            = r.kind;
    dut.d1_perm_kind_i       = r.perm_kind;
    dut.d1_priv_i            = r.priv;
    dut.d1_v_i               = r.v ? 1 : 0;
    dut.d1_vs_paged_i        = r.vs_paged ? 1 : 0;
    dut.d1_g_paged_i         = r.g_paged ? 1 : 0;
    dut.d1_va_width_i        = r.va_width;
    dut.d1_g_va_width_i      = r.g_va_width;
    dut.d1_asid_i            = r.asid;
    dut.d1_vmid_i            = r.vmid;
    dut.d1_tid_i             = r.tid ? 1 : 0;
    dut.d1_pg16k_i           = r.pg16k ? 1 : 0;
    dut.d1_g_pg16k_i         = r.g_pg16k ? 1 : 0;
    dut.d1_sum_i             = r.sum ? 1 : 0;
    dut.d1_mxr_i             = r.mxr ? 1 : 0;
    dut.d1_vs_sum_i          = r.vs_sum ? 1 : 0;
    dut.d1_vs_mxr_i          = r.vs_mxr ? 1 : 0;
    dut.d1_pbmte_i           = r.pbmte ? 1 : 0;
    dut.d1_vs_pbmte_i        = r.vs_pbmte ? 1 : 0;
    dut.d1_sse_en_i          = r.sse_en ? 1 : 0;
    dut.d1_vs_sse_en_i       = r.vs_sse_en ? 1 : 0;
    dut.d1_bypass_pbmt_chk_i = r.bypass_pbmt ? 1 : 0;
  }

  RspInfo run_d0(const ReqCfg& r, const PtwEntry* ov = nullptr) {
    use_ptw_override = (ov != nullptr);
    if (ov) ptw_override = *ov;

    drive_d0(r, true);
    dut.eval();
    int guard = 0;
    while (!dut.d0_req_ready_o && guard < 200) {
      tick();
      ++guard;
    }
    uint64_t t_acc = cycle;
    tick();
    drive_d0(r, false);

    RspInfo out;
    int l2_acc_cyc = -1;
    for (int i = 0; i < 200; ++i) {
      if (dut.o_l2_c1_accept && l2_acc_cyc < 0) l2_acc_cyc = static_cast<int>(cycle);
      if (dut.o_l2_rsp_valid && dut.o_l2_rsp_client == 1 && l2_acc_cyc >= 0 && out.l2_lat < 0) {
        out.l2_lat = static_cast<int>(cycle) - l2_acc_cyc;
        out.l2_sup = (dut.o_l2_rsp_from_sup != 0);
      }
      if (dut.d0_rsp_valid_o) {
        out.valid     = true;
        out.pa        = dut.d0_rsp_pa_o;
        out.fault     = (dut.d0_rsp_fault_o != 0);
        out.cause     = dut.d0_rsp_cause_o;
        out.pbmt      = dut.d0_rsp_pbmt_o;
        out.perms     = dut.d0_rsp_perms_o;
        out.bare      = (dut.d0_rsp_bare_o != 0);
        out.pte_ss    = (dut.d0_rsp_pte_ss_o != 0);
        out.guest     = (dut.d0_rsp_guest_o != 0);
        out.htval     = dut.d0_rsp_htval_o;
        out.pg_sz     = dut.d0_rsp_pg_sz_o;
        out.pmp_known = (dut.d0_rsp_pmp_known_o != 0);
        out.pmp_allow = (dut.d0_rsp_pmp_allow_o != 0);
        out.hit_level = dut.d0_rsp_hit_level_o;
        out.cycles    = static_cast<int>(cycle - t_acc);
        tick(); // consume response
        use_ptw_override = false;
        return out;
      }
      tick();
    }
    use_ptw_override = false;
    check(false, "run_d0 timed out");
    return out;
  }

  RspInfo run_i(const ReqCfg& r, const PtwEntry* ov = nullptr) {
    use_ptw_override = (ov != nullptr);
    if (ov) ptw_override = *ov;

    drive_i(r, true);
    dut.eval();
    int guard = 0;
    while (!dut.i_req_ready_o && guard < 200) {
      tick();
      ++guard;
    }
    uint64_t t_acc = cycle;
    tick();
    drive_i(r, false);

    RspInfo out;
    int l2_acc_cyc = -1;
    for (int i = 0; i < 200; ++i) {
      if (dut.o_l2_c0_accept && l2_acc_cyc < 0) l2_acc_cyc = static_cast<int>(cycle);
      if (dut.o_l2_rsp_valid && dut.o_l2_rsp_client == 0 && l2_acc_cyc >= 0 && out.l2_lat < 0) {
        out.l2_lat = static_cast<int>(cycle) - l2_acc_cyc;
        out.l2_sup = (dut.o_l2_rsp_from_sup != 0);
      }
      if (dut.i_rsp_valid_o) {
        out.valid     = true;
        out.pa        = dut.i_rsp_pa_o;
        out.fault     = (dut.i_rsp_fault_o != 0);
        out.cause     = dut.i_rsp_cause_o;
        out.pbmt      = dut.i_rsp_pbmt_o;
        out.perms     = dut.i_rsp_perms_o;
        out.bare      = (dut.i_rsp_bare_o != 0);
        out.pte_ss    = (dut.i_rsp_pte_ss_o != 0);
        out.guest     = (dut.i_rsp_guest_o != 0);
        out.htval     = dut.i_rsp_htval_o;
        out.pg_sz     = dut.i_rsp_pg_sz_o;
        out.pmp_known = (dut.i_rsp_pmp_known_o != 0);
        out.pmp_allow = (dut.i_rsp_pmp_allow_o != 0);
        out.hit_level = dut.i_rsp_hit_level_o;
        out.cycles    = static_cast<int>(cycle - t_acc);
        tick();
        use_ptw_override = false;
        return out;
      }
      tick();
    }
    use_ptw_override = false;
    check(false, "run_i timed out");
    return out;
  }

  // Fires SFENCE.VMA and returns total cycles until o_inv_busy == 0 (minimum 1)
  int fire_sfence(bool has_va, uint64_t va, bool has_asid, uint16_t asid, uint8_t vaw = VAW_39B) {
    dut.sfence_valid_i    = 1;
    dut.sfence_has_va_i   = has_va ? 1 : 0;
    dut.sfence_va_i       = va;
    dut.sfence_has_asid_i = has_asid ? 1 : 0;
    dut.sfence_asid_i     = asid;
    dut.sfence_va_width_i = vaw;
    tick();
    dut.sfence_valid_i = 0;
    int cyc = 1;
    while (dut.o_inv_busy && cyc < 300) {
      tick();
      ++cyc;
    }
    return cyc;
  }

  int fire_hfence_vvma(bool has_va, uint64_t va, bool has_asid, uint16_t asid,
                       uint16_t vmid, uint8_t vaw = VAW_39B) {
    dut.hfence_vvma_valid_i    = 1;
    dut.hfence_vvma_has_va_i   = has_va ? 1 : 0;
    dut.hfence_vvma_va_i       = va;
    dut.hfence_vvma_has_asid_i = has_asid ? 1 : 0;
    dut.hfence_vvma_asid_i     = asid;
    dut.hfence_vvma_vmid_i     = vmid;
    dut.hfence_vvma_va_width_i = vaw;
    tick();
    dut.hfence_vvma_valid_i = 0;
    int cyc = 1;
    while (dut.o_inv_busy && cyc < 300) {
      tick();
      ++cyc;
    }
    return cyc;
  }

  int fire_hfence_gvma(bool has_gpa, uint64_t gpa, bool has_vmid, uint16_t vmid,
                       uint8_t vaw = VAW_39B) {
    dut.hfence_gvma_valid_i    = 1;
    dut.hfence_gvma_has_gpa_i  = has_gpa ? 1 : 0;
    dut.hfence_gvma_gpa_i      = gpa;
    dut.hfence_gvma_has_vmid_i = has_vmid ? 1 : 0;
    dut.hfence_gvma_vmid_i     = vmid;
    dut.hfence_gvma_va_width_i = vaw;
    tick();
    dut.hfence_gvma_valid_i = 0;
    int cyc = 1;
    while (dut.o_inv_busy && cyc < 300) {
      tick();
      ++cyc;
    }
    return cyc;
  }

  // ------------------------------------------------------------------------
  // T1: 1-Cycle L1-ITLB & Parallel Dual-Port L1-DTLB Hits + 1-IPC Streaming
  // ------------------------------------------------------------------------
  void test_t1_l1_fast_and_dual_port() {
    reset_dut();

    // Warm I-TLB entry
    ReqCfg ri;
    ri.va = 0x0000000000401234ULL;
    ri.asid = 3;
    PtwEntry pi;
    pi.pa_base = 0x0000000200801000ULL;
    pi.perms   = 0xF;
    auto r0 = run_i(ri, &pi);
    check(r0.valid && !r0.fault && r0.hit_level == HIT_PTW, "T1: I cold walk");
    check(r0.pa == 0x0000000200801234ULL, "T1: I cold PA");

    // Subsequent I-TLB hit must be 1 cycle, 0 PTW walks
    int walks_before = ptw_launches;
    ri.va = 0x0000000000401ABCULL;
    auto r1 = run_i(ri);
    check(r1.valid && !r1.fault && r1.hit_level == HIT_L1, "T1: I warm L1 hit");
    check(r1.cycles == 1, "T1: I L1 hit latency == 1 cycle");
    check(r1.pa == 0x0000000200801ABCULL, "T1: I L1 hit PA");
    check(ptw_launches == walks_before, "T1: I L1 hit 0 PTW walks");

    // Warm 2 D-TLB entries A and B
    ReqCfg rda, rdb;
    rda.va = 0x0000000010001010ULL; rda.asid = 5; rda.kind = KIND_LOAD;
    rdb.va = 0x0000000010002020ULL; rdb.asid = 5; rdb.kind = KIND_LOAD;
    PtwEntry pa, pb;
    pa.pa_base = 0x0000000300010000ULL;
    pb.pa_base = 0x0000000300020000ULL;
    (void)run_d0(rda, &pa);
    (void)run_d0(rdb, &pb);

    // Issue D0 (A) and D1 (B) SIMULTANEOUSLY in the exact same cycle!
    walks_before = ptw_launches;
    rda.va = 0x0000000010001128ULL;
    rdb.va = 0x0000000010002340ULL;
    drive_d0(rda, true);
    drive_d1(rdb, true);
    tick();
    drive_d0(rda, false);
    drive_d1(rdb, false);

    check(dut.d0_rsp_valid_o && !dut.d0_rsp_fault_o && dut.d0_rsp_hit_level_o == HIT_L1,
          "T1: dual-port D0 1-cycle hit");
    check(dut.d0_rsp_pa_o == 0x0000000300010128ULL, "T1: dual-port D0 PA");
    check(dut.d1_rsp_valid_o && dut.d1_rsp_hit_o && !dut.d1_rsp_miss_o,
          "T1: dual-port D1 1-cycle parallel hit");
    check(dut.d1_rsp_pa_o == 0x0000000300020340ULL, "T1: dual-port D1 PA");
    check(ptw_launches == walks_before, "T1: dual-port 0 PTW walks");
    tick();

    // Back-to-back streaming L1 hits on D0 (1.0 hit/cycle sustained)
    rda.va = 0x0000000010001040ULL;
    drive_d0(rda, true);
    tick();
    check(dut.d0_rsp_valid_o && dut.d0_rsp_pa_o == 0x0000000300010040ULL, "T1: stream beat 0");
    check(dut.d0_req_ready_o == 1, "T1: stream ready during CH_RSP");
    rdb.va = 0x0000000010002080ULL;
    drive_d0(rdb, true);
    tick();
    drive_d0(rdb, false);
    check(dut.d0_rsp_valid_o && dut.d0_rsp_pa_o == 0x0000000300020080ULL, "T1: stream beat 1");
    tick();
  }

  // ------------------------------------------------------------------------
  // T2: 3-Cycle L2-STLB 4-Way SRAM Hit + L1 Refill + 16K Base Granule
  // ------------------------------------------------------------------------
  void test_t2_l2_sram_3cyc_and_4way() {
    reset_dut();

    // Install 40 distinct 4K pages (exceeds 32-entry L1-DTLB, all fit in 512-entry L2)
    for (int i = 0; i < 40; ++i) {
      ReqCfg r;
      r.va = 0x0000000020000000ULL + (static_cast<uint64_t>(i) << 12) + 0x10;
      r.asid = 7;
      PtwEntry p;
      p.pa_base = 0x0000000400000000ULL + (static_cast<uint64_t>(i) << 12);
      auto res = run_d0(r, &p);
      check(res.valid && !res.fault && res.hit_level == HIT_PTW, "T2: fill 40 pages");
    }

    // Oldest page (i=0) was evicted from 32-entry L1-DTLB by Tree-PLRU, must HIT L2 SRAM in 3 cycles!
    int walks_before = ptw_launches;
    ReqCfg r0;
    r0.va = 0x0000000020000000ULL + 0x550;
    r0.asid = 7;
    auto l2h = run_d0(r0);
    check(l2h.valid && !l2h.fault && l2h.hit_level == HIT_L2, "T2: evicted page hits L2 SRAM");
    check(l2h.l2_lat == 3, "T2: L2-STLB hit latency == EXACT 3 cycles");
    check(!l2h.l2_sup, "T2: 4K hit came from SRAM (not superpage CAM)");
    check(l2h.pa == 0x0000000400000550ULL, "T2: L2 SRAM hit exact PA");
    check(ptw_launches == walks_before, "T2: L2 SRAM hit 0 PTW walks");

    // Re-access same page -> must now hit L1 in 1 cycle (proving L2->L1 refill!)
    r0.va = 0x0000000020000000ULL + 0x770;
    auto l1h = run_d0(r0);
    check(l1h.valid && !l1h.fault && l1h.hit_level == HIT_L1 && l1h.cycles == 1,
          "T2: L2->L1 refill gives 1-cycle L1 hit");
    check(l1h.pa == 0x0000000400000770ULL, "T2: refilled L1 PA");

    // Test 4-way associativity within ONE L2 set (set 5 = 0x5000, stride 128*4K = 0x80000)
    reset_dut();
    for (int w = 0; w < 4; ++w) {
      ReqCfg rw;
      rw.va = 0x0000000030005000ULL + (static_cast<uint64_t>(w) << 19);
      rw.asid = 9;
      PtwEntry pw;
      pw.pa_base = 0x0000000500000000ULL + (static_cast<uint64_t>(w) << 16);
      (void)run_d0(rw, &pw);
    }
    // Flush L1-DTLB completely (64 fills sweeps all 32 Tree-PLRU leaves) using non-set-5 pages
    for (int j = 0; j < 64; ++j) {
      ReqCfg rf;
      rf.va = 0x0000000040000000ULL + (static_cast<uint64_t>(j + 16) << 12);
      rf.asid = 9;
      PtwEntry pf;
      pf.pa_base = 0x0000000600000000ULL + (static_cast<uint64_t>(j) << 12);
      (void)run_d0(rf, &pf);
    }
    walks_before = ptw_launches;
    for (int w = 0; w < 4; ++w) {
      ReqCfg rw;
      rw.va = 0x0000000030005000ULL + (static_cast<uint64_t>(w) << 19) + 0x88;
      rw.asid = 9;
      auto rh = run_d0(rw);
      check(rh.valid && !rh.fault && rh.hit_level == HIT_L2 && rh.l2_lat == 3,
            "T2: all 4 ways in same L2 set hit in 3 cycles");
      check(rh.pa == (0x0000000500000000ULL + (static_cast<uint64_t>(w) << 16) + 0x88),
            "T2: 4-way set PA exact");
    }
    check(ptw_launches == walks_before, "T2: 4-way L2 hits 0 PTW walks");

    // Test 16 KiB base granule (pg16k=1, pg_sz=PG_16K) in L2 SRAM
    reset_dut();
    ReqCfg r16;
    r16.va = 0x0000000050004000ULL;
    r16.asid = 11;
    r16.pg16k = true;
    PtwEntry p16;
    p16.pa_base = 0x0000000700010000ULL;
    p16.pg_sz   = PG_16K;
    (void)run_d0(r16, &p16);
    // Evict from L1 completely (64 fills sweeps all 32 Tree-PLRU leaves)
    for (int j = 1; j <= 64; ++j) {
      ReqCfg rx;
      rx.va = 0x0000000050100000ULL + (static_cast<uint64_t>(j) << 14);
      rx.asid = 11;
      rx.pg16k = true;
      PtwEntry px;
      px.pa_base = 0x0000000710000000ULL + (static_cast<uint64_t>(j) << 14);
      px.pg_sz   = PG_16K;
      (void)run_d0(rx, &px);
    }
    walks_before = ptw_launches;
    r16.va = 0x0000000050007ABCULL; // +0x3ABC inside same 16K page!
    auto r16h = run_d0(r16);
    check(r16h.valid && !r16h.fault && r16h.hit_level == HIT_L2 && r16h.l2_lat == 3 && !r16h.l2_sup,
          "T2: 16K base page hits L2 SRAM in 3 cycles");
    check(r16h.pa == 0x0000000700013ABCULL, "T2: 16K base page exact PA offset [13:0]");
    check(ptw_launches == walks_before, "T2: 16K base hit 0 PTW walks");
  }

  // ------------------------------------------------------------------------
  // T3: All 8 Native Superpage Sizes (4K..512G) + ZERO 4KB Cracking + Bypass CAM
  // ------------------------------------------------------------------------
  void test_t3_native_superpages_all_8() {
    struct SpCase {
      uint8_t  pg_sz;
      uint8_t  vaw;
      uint64_t va_base;
      uint64_t pa_base;
      uint64_t off1;
      uint64_t off2;
      const char* name;
    };
    const SpCase cases[] = {
      {PG_4K,   VAW_39B, 0x0000000010000000ULL, 0x0000000100000000ULL, 0x0000000000000123ULL, 0x0000000000000F80ULL, "4K"},
      {PG_16K,  VAW_39B, 0x0000000010010000ULL, 0x0000000100040000ULL, 0x0000000000001456ULL, 0x0000000000003FF0ULL, "16K"},
      {PG_64K,  VAW_39B, 0x0000000010100000ULL, 0x0000000100200000ULL, 0x0000000000005678ULL, 0x000000000000F120ULL, "64K"},
      {PG_2M,   VAW_39B, 0x0000000040000000ULL, 0x0000000200000000ULL, 0x0000000000003000ULL, 0x00000000001FF800ULL, "2M"},
      {PG_32M,  VAW_48B, 0x0000000100000000ULL, 0x0000000300000000ULL, 0x0000000000801000ULL, 0x0000000001FFF400ULL, "32M"},
      {PG_512M, VAW_48B, 0x0000000800000000ULL, 0x0000000400000000ULL, 0x000000000F002000ULL, 0x000000001FFFE200ULL, "512M"},
      {PG_1G,   VAW_48B, 0x0000004000000000ULL, 0x0000000800000000ULL, 0x0000000012345000ULL, 0x000000003FFFF100ULL, "1G"},
      {PG_512G, VAW_57B, 0x0000010000000000ULL, 0x0000020000000000ULL, 0x0000001234567000ULL, 0x0000007FFFFFF800ULL, "512G"},
    };

    for (const auto& c : cases) {
      reset_dut();
      ReqCfg r;
      r.va       = c.va_base + c.off1;
      r.va_width = c.vaw;
      r.asid     = 4;
      PtwEntry p;
      p.pa_base = c.pa_base;
      p.pg_sz   = c.pg_sz;
      auto r_cold = run_d0(r, &p);
      check(r_cold.valid && !r_cold.fault && r_cold.hit_level == HIT_PTW, "T3: superpage cold walk");
      check(r_cold.pa == compose_expected_pa(c.pa_base, r.va, c.pg_sz), "T3: superpage cold PA");

      // Access DIFFERENT 4KB offset inside the SAME superpage -> ZERO PTW walks, 1-cycle L1 hit!
      int walks_before = ptw_launches;
      r.va = c.va_base + c.off2;
      auto r_l1 = run_d0(r);
      check(r_l1.valid && !r_l1.fault && r_l1.hit_level == HIT_L1 && r_l1.cycles == 1,
            "T3: superpage offset2 hits L1 in 1 cycle (ZERO 4KB cracking)");
      check(r_l1.pa == compose_expected_pa(c.pa_base, r.va, c.pg_sz),
            "T3: superpage L1 PA exact offset composition");
      check(r_l1.pg_sz == c.pg_sz, "T3: superpage pg_sz preserved");
      check(ptw_launches == walks_before, "T3: superpage L1 hit 0 PTW walks");

      // Verify adjacent VA OUTSIDE superpage boundary misses (catches SUPERPAGE_MASK mutant!)
      ReqCfg r_adj = r;
      r_adj.va = c.va_base + pg_size_bytes(c.pg_sz) + 0x100;
      PtwEntry p_adj;
      p_adj.pa_base = c.pa_base + pg_size_bytes(c.pg_sz) + 0x10000000ULL;
      p_adj.pg_sz   = PG_4K;
      auto r_out = run_d0(r_adj, &p_adj);
      check(r_out.valid && !r_out.fault && r_out.hit_level == HIT_PTW,
            "T3: adjacent VA outside superpage boundary misses (exact mask)");

      // Stream 64 4K pages to sweep all 32 leaves of L1-DTLB Tree-PLRU
      for (int j = 0; j < 64; ++j) {
        ReqCfg rf;
        rf.va       = 0x0000000001000000ULL + (static_cast<uint64_t>(j) << 12);
        rf.va_width = c.vaw;
        rf.asid     = 4;
        PtwEntry pf;
        pf.pa_base = 0x0000000900000000ULL + (static_cast<uint64_t>(j) << 12);
        pf.pg_sz   = PG_4K;
        (void)run_d0(rf, &pf);
      }

      // Re-access superpage -> must hit L2 Superpage Bypass CAM (for >=16K in 4K mode) in 3 cycles!
      walks_before = ptw_launches;
      r.va = c.va_base + ((c.off1 ^ c.off2) & (pg_size_bytes(c.pg_sz) - 1ULL));
      auto r_l2 = run_d0(r);
      check(r_l2.valid && !r_l2.fault && r_l2.hit_level == HIT_L2 && r_l2.l2_lat == 3,
            "T3: superpage hits L2 in 3 cycles after L1 eviction");
      if (c.pg_sz >= PG_16K) {
        check(r_l2.l2_sup, "T3: superpage served from 16-entry L2 Superpage Bypass CAM");
      }
      check(r_l2.pa == compose_expected_pa(c.pa_base, r.va, c.pg_sz),
            "T3: superpage L2 PA exact offset composition");
      check(ptw_launches == walks_before, "T3: superpage L2 hit 0 PTW walks");
    }
  }

  // ------------------------------------------------------------------------
  // T4: Canonical VA Checks across 39b / 48b / 57b / 32b Unsigned
  // ------------------------------------------------------------------------
  void test_t4_canonical_va_all_widths() {
    struct CanonCase {
      uint8_t  vaw;
      uint64_t good_pos;
      uint64_t good_neg;
      uint64_t bad_alias;
    };
    const CanonCase cases[] = {
      {VAW_39B,  0x0000000000012000ULL, 0xFFFFFFC000012000ULL, 0x0000008000012000ULL},
      {VAW_48B,  0x0000000000012000ULL, 0xFFFF800000012000ULL, 0x0001000000012000ULL},
      {VAW_57B,  0x0000000000012000ULL, 0xFF00000000012000ULL, 0x0200000000012000ULL},
      {VAW_32BU, 0x0000000080012000ULL, 0x00000000F0012000ULL, 0x0000000180012000ULL},
    };

    for (const auto& c : cases) {
      reset_dut();
      ReqCfg r;
      r.va = c.good_pos;
      r.va_width = c.vaw;
      r.asid = 2;
      PtwEntry p;
      p.pa_base = 0x0000000111000000ULL;
      auto r_pos = run_d0(r, &p);
      check(r_pos.valid && !r_pos.fault, "T4: canonical positive VA walk");

      r.va = c.good_neg;
      p.pa_base = 0x0000000122000000ULL;
      auto r_neg = run_d0(r, &p);
      check(r_neg.valid && !r_neg.fault, "T4: canonical negative/hi VA walk");

      // Non-canonical alias matching lower bits of warmed entry MUST fault (0 PTW walks, 0 hits)
      int walks_before = ptw_launches;
      r.va = c.bad_alias;
      auto r_bad = run_d0(r);
      check(r_bad.valid && r_bad.fault && r_bad.cause == 13,
            "T4: non-canonical VA rejected with Load Page Fault (cause 13)");
      check(ptw_launches == walks_before, "T4: non-canonical VA issues 0 PTW walks");
    }
  }

  // ------------------------------------------------------------------------
  // T5: V=0 & V=1 Isolation + Dynamic Perms / A/D / PBMT / Zicfiss / PMP / TID
  // ------------------------------------------------------------------------
  void test_t5_isolation_and_dynamic_perms() {
    reset_dut();

    // 1. ASID isolation & Global survival
    ReqCfg r1; r1.va = 0x0000000000080000ULL; r1.asid = 10;
    PtwEntry p1; p1.pa_base = 0x0000000A00010000ULL; p1.attr = 0x3; // G=0, A=1, D=1
    (void)run_d0(r1, &p1);

    ReqCfg r2 = r1; r2.asid = 20;
    PtwEntry p2; p2.pa_base = 0x0000000A00020000ULL; p2.attr = 0x3;
    auto res2 = run_d0(r2, &p2);
    check(res2.valid && !res2.fault && res2.hit_level == HIT_PTW && res2.pa == 0x0000000A00020000ULL,
          "T5: ASID 20 misses ASID 10 non-global entry");

    // Global entry (G=1) shared across ASID 10 and ASID 99
    ReqCfg rg; rg.va = 0x0000000000090000ULL; rg.asid = 10;
    PtwEntry pg; pg.pa_base = 0x0000000A00090000ULL; pg.attr = 0x7; // G=1, A=1, D=1
    (void)run_d0(rg, &pg);
    int walks_before = ptw_launches;
    rg.asid = 99;
    auto rg_hit = run_d0(rg);
    check(rg_hit.valid && !rg_hit.fault && rg_hit.hit_level == HIT_L1 && rg_hit.pa == 0x0000000A00090000ULL,
          "T5: Global (G=1) hits across different ASID");
    check(ptw_launches == walks_before, "T5: Global hit 0 PTW walks");

    // 2. V=1 VMID isolation
    ReqCfg rv1; rv1.va = 0x00000000000A0000ULL; rv1.v = true; rv1.vs_paged = true; rv1.g_paged = true;
    rv1.vmid = 5; rv1.asid = 1;
    PtwEntry pv1; pv1.pa_base = 0x0000000B00050000ULL; pv1.gpa_base = 0x0000000080050000ULL;
    (void)run_d0(rv1, &pv1);

    ReqCfg rv2 = rv1; rv2.vmid = 6;
    PtwEntry pv2; pv2.pa_base = 0x0000000B00060000ULL; pv2.gpa_base = 0x0000000080060000ULL;
    auto resv2 = run_d0(rv2, &pv2);
    check(resv2.valid && !resv2.fault && resv2.hit_level == HIT_PTW && resv2.pa == 0x0000000B00060000ULL,
          "T5: V=1 VMID 6 misses VMID 5 entry");

    // 3. Dynamic SUM / MXR / D=0 / Svpbmt / Zicfiss / PMP-in-TLB
    reset_dut();
    // U-page R+X, D=0, PBMT=1 (NC)
    ReqCfg rp; rp.va = 0x00000000000B0000ULL; rp.priv = PRIV_U; rp.kind = KIND_LOAD; rp.asid = 3;
    PtwEntry pp;
    pp.pa_base = 0x0000000C00010000ULL;
    pp.perms   = 0xF; // X=1, W=1, R=1, U=1
    pp.attr    = 0x2; // G=0, A=1, D=0!
    pp.pbmt    = 1;   // NC
    (void)run_d0(rp, &pp);

    // S-mode SUM=0 on U-page -> immediate Page Fault (0 PTW walks)
    walks_before = ptw_launches;
    rp.priv = PRIV_S; rp.sum = false;
    auto r_sum0 = run_d0(rp);
    check(r_sum0.valid && r_sum0.fault && r_sum0.cause == 13 && ptw_launches == walks_before,
          "T5: S-mode SUM=0 on U-page raises Load Page Fault from TLB");

    // S-mode SUM=1 -> L1 hit with PBMT=1!
    rp.sum = true;
    auto r_sum1 = run_d0(rp);
    check(r_sum1.valid && !r_sum1.fault && r_sum1.hit_level == HIT_L1 && r_sum1.pbmt == 1,
          "T5: S-mode SUM=1 hits L1 with PBMT=1");

    // pbmte=0 with cached PBMT=1 -> Page Fault!
    rp.pbmte = false;
    auto r_pbmt0 = run_d0(rp);
    check(r_pbmt0.valid && r_pbmt0.fault && r_pbmt0.cause == 13,
          "T5: pbmte=0 rejects cached non-zero PBMT");
    rp.pbmte = true;

    // Store to D=0 cached entry MUST MISS to PTW! (kills STORE_IGNORES_DIRTY)
    rp.kind = KIND_STORE;
    pp.attr = 0x3; // PTW upgrades to D=1
    walks_before = ptw_launches;
    auto r_st_d0 = run_d0(rp, &pp);
    check(r_st_d0.valid && !r_st_d0.fault && r_st_d0.hit_level == HIT_PTW &&
          ptw_launches == walks_before + 1,
          "T5: Store to D=0 cached entry misses to PTW");
    // Now D=1 is installed -> second store hits L1 in 1 cycle!
    walks_before = ptw_launches;
    auto r_st_d1 = run_d0(rp);
    check(r_st_d1.valid && !r_st_d1.fault && r_st_d1.hit_level == HIT_L1 &&
          ptw_launches == walks_before,
          "T5: Store after D=1 refill hits L1");

    // MXR dynamic check on X-only page (perms = 4'b1001: X=1, W=0, R=0, U=1)
    ReqCfg rx; rx.va = 0x00000000000C0000ULL; rx.priv = PRIV_U; rx.kind = KIND_LOAD; rx.mxr = true; rx.asid = 3;
    PtwEntry px; px.pa_base = 0x0000000C00020000ULL; px.perms = 0x9; px.attr = 0x3;
    (void)run_d0(rx, &px);
    rx.mxr = false;
    auto r_mxr0 = run_d0(rx);
    check(r_mxr0.valid && r_mxr0.fault && r_mxr0.cause == 13, "T5: MXR=0 faults on X-only load");
    rx.mxr = true;
    auto r_mxr1 = run_d0(rx);
    check(r_mxr1.valid && !r_mxr1.fault && r_mxr1.hit_level == HIT_L1, "T5: MXR=1 hits on X-only load");

    // Zicfiss shadow-stack PTE (X=0, W=1, R=0, U=1 -> 4'b0101)
    ReqCfg rss; rss.va = 0x00000000000D0000ULL; rss.priv = PRIV_U; rss.kind = KIND_LOAD; rss.sse_en = true; rss.asid = 3;
    PtwEntry pss; pss.pa_base = 0x0000000C00030000ULL; pss.perms = 0x5; pss.attr = 0x3;
    (void)run_d0(rss, &pss);
    auto r_ss1 = run_d0(rss);
    check(r_ss1.valid && !r_ss1.fault && r_ss1.hit_level == HIT_L1 && r_ss1.pte_ss,
          "T5: Zicfiss SSE=1 hits with pte_ss=1");
    rss.sse_en = false;
    auto r_ss0 = run_d0(rss);
    check(r_ss0.valid && r_ss0.fault && r_ss0.cause == 13, "T5: Zicfiss SSE=0 rejects shadow-stack PTE");

    // PMP-in-TLB: read-only PMP (rwx=3'b001) allows load, faults store with Access Fault (7)
    ReqCfg rpmp; rpmp.va = 0x00000000000E0000ULL; rpmp.priv = PRIV_U; rpmp.kind = KIND_LOAD; rpmp.asid = 3;
    PtwEntry ppmp; ppmp.pa_base = 0x0000000C00040000ULL; ppmp.perms = 0xF; ppmp.attr = 0x3;
    ppmp.pmp_valid = true; ppmp.pmp_m = true; ppmp.pmp_rwx = 0x1; // R-only
    (void)run_d0(rpmp, &ppmp);
    auto r_pmp_ld = run_d0(rpmp);
    check(r_pmp_ld.valid && !r_pmp_ld.fault && r_pmp_ld.pmp_known && r_pmp_ld.pmp_allow,
          "T5: PMP-in-TLB allows R-only load");
    rpmp.kind = KIND_STORE;
    auto r_pmp_st = run_d0(rpmp);
    check(r_pmp_st.valid && r_pmp_st.fault && r_pmp_st.cause == 7 && !r_pmp_st.pmp_allow,
          "T5: PMP-in-TLB raises Store Access Fault (cause 7) on R-only region");

    // pmp_csr_flush_i clears in 1 cycle
    dut.pmp_csr_flush_i = 1;
    tick();
    dut.pmp_csr_flush_i = 0;
    check(dut.o_inv_busy == 0, "T5: pmp_csr_flush completes in 1 cycle");
    rpmp.kind = KIND_LOAD;
    walks_before = ptw_launches;
    auto r_after_pmp = run_d0(rpmp, &ppmp);
    check(r_after_pmp.hit_level == HIT_PTW && ptw_launches == walks_before + 1,
          "T5: entry misses after pmp_csr_flush");

    // SMT TID isolation & targeted TID flush
    reset_dut();
    dut.tid_tag_en_i = 1;
    ReqCfg rt0; rt0.va = 0x00000000000F0000ULL; rt0.asid = 1; rt0.tid = false;
    ReqCfg rt1 = rt0; rt1.tid = true;
    PtwEntry pt0; pt0.pa_base = 0x0000000D00000000ULL;
    PtwEntry pt1; pt1.pa_base = 0x0000000D00010000ULL;
    (void)run_d0(rt0, &pt0);
    auto r_t1 = run_d0(rt1, &pt1);
    check(r_t1.hit_level == HIT_PTW && r_t1.pa == 0x0000000D00010000ULL, "T5: TID 1 misses TID 0");
    // Targeted TID 0 flush
    dut.tid_flush_valid_i = 1;
    dut.tid_flush_id_i    = 0;
    tick();
    dut.tid_flush_valid_i = 0;
    int guard = 0;
    while (dut.o_inv_busy && guard < 300) { tick(); ++guard; }
    walks_before = ptw_launches;
    auto r_t1_surv = run_d0(rt1);
    check(r_t1_surv.hit_level == HIT_L1 && ptw_launches == walks_before,
          "T5: TID 1 survives TID 0 flush");
    auto r_t0_gone = run_d0(rt0, &pt0);
    check(r_t0_gone.hit_level == HIT_PTW, "T5: TID 0 invalidated by TID 0 flush");
    dut.tid_tag_en_i = 0;

    // V=1 G-stage permission fail misses to PTW for exact guest-page fault htval
    reset_dut();
    ReqCfg rgp; rgp.va = 0x0000000000100000ULL; rgp.v = true; rgp.vs_paged = true; rgp.g_paged = true;
    rgp.vmid = 3; rgp.asid = 1; rgp.kind = KIND_LOAD;
    PtwEntry pgp;
    pgp.pa_base = 0x0000000E00010000ULL; pgp.gpa_base = 0x0000000040010000ULL;
    pgp.perms   = 0xF; // VS allows R/W/X
    pgp.g_perms = 0xB; // G allows R/X/U, NO W!
    (void)run_d0(rgp, &pgp);
    rgp.kind = KIND_STORE;
    PtwEntry pgp_fault;
    pgp_fault.fault = true; pgp_fault.cause = 23; pgp_fault.guest = true;
    pgp_fault.htval = 0x0000000040010000ULL >> 2;
    auto r_gf = run_d0(rgp, &pgp_fault);
    check(r_gf.valid && r_gf.fault && r_gf.guest && r_gf.cause == 23 &&
          r_gf.htval == (0x0000000040010000ULL >> 2),
          "T5: V=1 G-stage W=0 misses to PTW for exact guest store fault + htval");
  }

  // ------------------------------------------------------------------------
  // T6: All 4 SFENCE.VMA Forms, HFENCE.VVMA, HFENCE.GVMA (Superpage GPA), satp_write
  // ------------------------------------------------------------------------
  void test_t6_exact_invalidations() {
    // 6A: Single-VA SFENCE.VMA (Form 3: has_va=1, has_asid=0) -> 2 cycles!
    reset_dut();
    ReqCfg ra, rb;
    ra.va = 0x0000000000201000ULL; ra.asid = 1;
    rb.va = 0x0000000000202000ULL; rb.asid = 1;
    PtwEntry pa, pb;
    pa.pa_base = 0x0000000F00010000ULL; pa.attr = 0x7; // Global G=1
    pb.pa_base = 0x0000000F00020000ULL; pb.attr = 0x3; // Non-global
    (void)run_d0(ra, &pa);
    (void)run_d0(rb, &pb);

    // Non-canonical SFENCE.VMA -> NO-OP!
    (void)fire_sfence(true, 0x0000008000201000ULL, false, 0, VAW_39B);
    int walks_before = ptw_launches;
    check(run_d0(ra).hit_level == HIT_L1 && ptw_launches == walks_before,
          "T6: non-canonical SFENCE.VMA is a NO-OP");

    // Exact single-VA SFENCE on ra (must complete in 2 cycles, kill even G=1 ra, keep rb!)
    int cyc_va = fire_sfence(true, ra.va, false, 0, VAW_39B);
    check(cyc_va == 2, "T6: single-VA SFENCE.VMA completes in EXACT 2 cycles");
    walks_before = ptw_launches;
    check(run_d0(rb).hit_level == HIT_L1 && ptw_launches == walks_before,
          "T6: other VA rb preserved after single-VA SFENCE");
    check(run_d0(ra, &pa).hit_level == HIT_PTW,
          "T6: target VA ra (even G=1) invalidated by Form-3 SFENCE");

    // 6B: Form 4 (has_va=1, has_asid=1) -> 2 cycles, preserves G=1 & other ASID!
    ReqCfg r_asid1 = rb; r_asid1.asid = 1;
    ReqCfg r_asid2 = rb; r_asid2.asid = 2;
    PtwEntry p_asid2; p_asid2.pa_base = 0x0000000F00030000ULL; p_asid2.attr = 0x3;
    (void)run_d0(r_asid2, &p_asid2);
    // Also install a global entry at ra
    int cyc_f4 = fire_sfence(true, rb.va, true, 1, VAW_39B);
    check(cyc_f4 == 2, "T6: Form-4 SFENCE.VMA (va+asid) completes in 2 cycles");
    walks_before = ptw_launches;
    check(run_d0(r_asid2).hit_level == HIT_L1 && ptw_launches == walks_before,
          "T6: ASID 2 preserved by ASID 1 Form-4 SFENCE");
    check(run_d0(r_asid1, &pb).hit_level == HIT_PTW,
          "T6: ASID 1 target VA invalidated by Form-4 SFENCE");
    // Verify G=1 excluded when has_asid=1
    int cyc_g = fire_sfence(true, ra.va, true, 1, VAW_39B);
    check(cyc_g == 2, "T6: Form-4 SFENCE on global VA completes in 2 cycles");
    walks_before = ptw_launches;
    check(run_d0(ra).hit_level == HIT_L1 && ptw_launches == walks_before,
          "T6: Global (G=1) EXCLUDED by rs2!=0 SFENCE.VMA");

    // 6C: Form 2 (has_va=0, has_asid=1) -> exact 128-set L2 sweep, preserves G=1, other ASID, V=1!
    reset_dut();
    ReqCfg r_a1, r_a2, r_gl, r_v1;
    r_a1.va = 0x0000000000301000ULL; r_a1.asid = 1;
    r_a2.va = 0x0000000000302000ULL; r_a2.asid = 2;
    r_gl.va = 0x0000000000303000ULL; r_gl.asid = 1;
    r_v1.va = 0x0000000000304000ULL; r_v1.v = true; r_v1.vs_paged = true; r_v1.g_paged = true;
    r_v1.vmid = 4; r_v1.asid = 1;
    PtwEntry pa1; pa1.pa_base = 0x0000001000010000ULL; pa1.attr = 0x3;
    PtwEntry pa2; pa2.pa_base = 0x0000001000020000ULL; pa2.attr = 0x3;
    PtwEntry pgl; pgl.pa_base = 0x0000001000030000ULL; pgl.attr = 0x7; // G=1
    PtwEntry pv1; pv1.pa_base = 0x0000001000040000ULL; pv1.gpa_base = 0x0000000040040000ULL;
    (void)run_d0(r_a1, &pa1);
    (void)run_d0(r_a2, &pa2);
    (void)run_d0(r_gl, &pgl);
    (void)run_d0(r_v1, &pv1);
    // Evict all 4 from L1 completely (64 fills in sets 16..79 so sets 1..4 stay in L2!)
    for (int j = 0; j < 64; ++j) {
      ReqCfg rf; rf.va = 0x0000000000510000ULL + (static_cast<uint64_t>(j) << 12); rf.asid = 99;
      PtwEntry pf; pf.pa_base = 0x0000001100000000ULL + (static_cast<uint64_t>(j) << 12);
      (void)run_d0(rf, &pf);
    }
    int cyc_sweep = fire_sfence(false, 0, true, 1, VAW_39B);
    check(cyc_sweep == 129, "T6: per-ASID SFENCE.VMA runs deterministic 128-set sweep (129 cyc)");
    walks_before = ptw_launches;
    check(run_d0(r_a2).hit_level == HIT_L2 && ptw_launches == walks_before,
          "T6: L2 SRAM ASID 2 preserved after ASID 1 sweep");
    check(run_d0(r_gl).hit_level == HIT_L2 && ptw_launches == walks_before,
          "T6: L2 SRAM Global (G=1) preserved after ASID 1 sweep");
    check(run_d0(r_v1).hit_level == HIT_L2 && ptw_launches == walks_before,
          "T6: L2 SRAM V=1 entry preserved after V=0 SFENCE sweep");
    check(run_d0(r_a1, &pa1).hit_level == HIT_PTW,
          "T6: L2 SRAM ASID 1 entry invalidated by ASID 1 sweep");

    // 6D: Form 1 (Global SFENCE.VMA: has_va=0, has_asid=0) -> 1 cycle, preserves V=1!
    int cyc_glob = fire_sfence(false, 0, false, 0, VAW_39B);
    check(cyc_glob == 1, "T6: Global SFENCE.VMA completes in EXACT 1 cycle");
    walks_before = ptw_launches;
    check(run_d0(r_v1).hit_level == HIT_L1 && ptw_launches == walks_before,
          "T6: V=1 survives global V=0 SFENCE.VMA");
    check(run_d0(r_gl, &pgl).hit_level == HIT_PTW,
          "T6: Global (G=1) invalidated by Form-1 global SFENCE.VMA");

    // 6E: HFENCE.VVMA & HFENCE.GVMA (including 2M G-stage GPA superpage mask!)
    reset_dut();
    ReqCfg r_v0, r_g1, r_g2;
    r_v0.va = 0x0000000000600000ULL; r_v0.asid = 1; r_v0.v = false;
    r_g1.va = 0x0000000000610000ULL; r_g1.v = true; r_g1.vs_paged = true; r_g1.g_paged = true;
    r_g1.vmid = 7; r_g1.asid = 3;
    r_g2.va = 0x0000000000620000ULL; r_g2.v = true; r_g2.vs_paged = true; r_g2.g_paged = true;
    r_g2.vmid = 8; r_g2.asid = 3;
    PtwEntry pv0; pv0.pa_base = 0x0000001200000000ULL;
    PtwEntry pg1; pg1.pa_base = 0x0000001200200000ULL; pg1.gpa_base = 0x0000000080200000ULL;
    pg1.pg_sz = PG_4K; pg1.g_pg_sz = PG_2M; // 4K VS leaf on 2M G-stage superpage!
    PtwEntry pg2; pg2.pa_base = 0x0000001200400000ULL; pg2.gpa_base = 0x0000000080400000ULL;
    pg2.pg_sz = PG_4K; pg2.g_pg_sz = PG_2M;
    (void)run_d0(r_v0, &pv0);
    (void)run_d0(r_g1, &pg1);
    (void)run_d0(r_g2, &pg2);

    // HFENCE.GVMA targeting a DIFFERENT 4KB offset inside pg1's 2M GPA superpage (VMID 7)!
    int cyc_gvma = fire_hfence_gvma(true, 0x00000000803FF000ULL, true, 7, VAW_39B);
    check(cyc_gvma == 129, "T6: targeted HFENCE.GVMA runs deterministic 128-set sweep");
    walks_before = ptw_launches;
    check(run_d0(r_v0).hit_level == HIT_L1 && ptw_launches == walks_before,
          "T6: V=0 preserved after HFENCE.GVMA");
    check(run_d0(r_g2).hit_level == HIT_L1 && ptw_launches == walks_before,
          "T6: VMID 8 preserved after VMID 7 HFENCE.GVMA");
    check(run_d0(r_g1, &pg1).hit_level == HIT_PTW,
          "T6: VMID 7 entry invalidated via 2M GPA superpage mask in HFENCE.GVMA");

    // HFENCE.VVMA targeted VA on VMID 8 -> 2 cycles!
    int cyc_vvma = fire_hfence_vvma(true, r_g2.va, true, 3, 8, VAW_39B);
    check(cyc_vvma == 2, "T6: single-VA HFENCE.VVMA completes in 2 cycles");
    walks_before = ptw_launches;
    check(run_d0(r_g1).hit_level == HIT_L1 && ptw_launches == walks_before,
          "T6: VMID 7 preserved after VMID 8 HFENCE.VVMA");
    check(run_d0(r_g2, &pg2).hit_level == HIT_PTW,
          "T6: VMID 8 invalidated by HFENCE.VVMA");

    // Global HFENCE.GVMA (has_gpa=0, has_vmid=0) -> 1 cycle, preserves V=0!
    int cyc_gvma_all = fire_hfence_gvma(false, 0, false, 0, VAW_39B);
    check(cyc_gvma_all == 1, "T6: Global HFENCE.GVMA completes in 1 cycle");
    walks_before = ptw_launches;
    check(run_d0(r_v0).hit_level == HIT_L1 && ptw_launches == walks_before,
          "T6: V=0 preserved after global HFENCE.GVMA");
    check(run_d0(r_g1, &pg1).hit_level == HIT_PTW,
          "T6: V=1 invalidated by global HFENCE.GVMA");

    // satp_write_i -> 1 cycle full flush
    dut.satp_write_i = 1;
    tick();
    dut.satp_write_i = 0;
    check(dut.o_inv_busy == 0, "T6: satp_write flushes in 1 cycle");
    check(run_d0(r_v0, &pv0).hit_level == HIT_PTW, "T6: V=0 cleared by satp_write");
  }

  // ------------------------------------------------------------------------
  // T7: Generation-Safe Stale-Walk Rejection & xl_cancel_i (PTW + L2)
  // ------------------------------------------------------------------------
  void test_t7_stale_walk_and_cancel() {
    reset_dut();
    ptw_delay = 6; // Hold PTW walk in flight so we can fence mid-walk!

    ReqCfg r; r.va = 0x0000000000701000ULL; r.asid = 4;
    PtwEntry p; p.pa_base = 0x0000001300010000ULL;
    use_ptw_override = true;
    ptw_override = p;

    drive_d0(r, true);
    tick();
    drive_d0(r, false);

    // Wait until PTW walk is launched
    int guard = 0;
    while (!ptw_inflight && guard < 30) { tick(); ++guard; }
    check(ptw_inflight, "T7: PTW walk in flight");

    // Fire SFENCE.VMA while PTW walk is in flight!
    uint32_t stale_before = dut.o_stale_drop_ctr;
    dut.sfence_valid_i = 1;
    tick();
    dut.sfence_valid_i = 0;

    // Let PTW finish and deliver response to requester
    guard = 0;
    while (!dut.d0_rsp_valid_o && guard < 30) { tick(); ++guard; }
    check(dut.d0_rsp_valid_o && !dut.d0_rsp_fault_o && dut.d0_rsp_hit_level_o == HIT_PTW,
          "T7: stale walk still delivers response to requester");
    check(dut.o_stale_drop_ctr == stale_before + 1,
          "T7: o_stale_drop_ctr incremented");
    tick();
    use_ptw_override = false;
    ptw_delay = 2;

    // Subsequent lookup to SAME VA MUST MISS both L1 and L2! (kills STALE_INSTALL mutant!)
    int walks_before = ptw_launches;
    auto r_re = run_d0(r, &p);
    check(r_re.hit_level == HIT_PTW && ptw_launches == walks_before + 1,
          "T7: stale walk did NOT install into L1 or L2");

    // Cancel mid-PTW walk via d0_cancel_i
    reset_dut();
    ptw_delay = 6;
    use_ptw_override = true;
    ptw_override = p;
    drive_d0(r, true);
    tick();
    drive_d0(r, false);
    guard = 0;
    while (!ptw_inflight && guard < 30) { tick(); ++guard; }
    check(ptw_inflight, "T7: cancel test PTW walk launched");

    uint32_t canc_before = dut.o_cancel_ctr;
    dut.d0_cancel_i = 1;
    dut.eval();
    check(dut.ptw_cancel_o == 1, "T7: ptw_cancel_o asserted on d0_cancel_i");
    tick();
    dut.d0_cancel_i = 0;
    check(dut.o_cancel_ctr == canc_before + 1, "T7: o_cancel_ctr incremented");
    check(dut.d0_req_ready_o == 1, "T7: D0 ready immediately after cancel");
    use_ptw_override = false;
    ptw_delay = 2;

    // Verify cancelled walk installed NOTHING
    walks_before = ptw_launches;
    check(run_d0(r, &p).hit_level == HIT_PTW && ptw_launches == walks_before + 1,
          "T7: cancelled walk installed nothing");

    // Cancel Channel I mid-L2-WAIT and immediately issue a different I request
    reset_dut();
    ReqCfg ri1, ri2;
    ri1.va = 0x0000000000801000ULL; ri1.asid = 2;
    ri2.va = 0x0000000000802000ULL; ri2.asid = 2;
    PtwEntry pi1; pi1.pa_base = 0x0000001400010000ULL;
    PtwEntry pi2; pi2.pa_base = 0x0000001400020000ULL;
    // Warm both in L2 then evict from L1-ITLB
    (void)run_i(ri1, &pi1);
    (void)run_i(ri2, &pi2);
    for (int j = 0; j < 64; ++j) {
      ReqCfg rf; rf.va = 0x0000000000910000ULL + (static_cast<uint64_t>(j) << 12); rf.asid = 2;
      PtwEntry pf; pf.pa_base = 0x0000001500000000ULL + (static_cast<uint64_t>(j) << 12);
      (void)run_i(rf, &pf);
    }
    // Issue ri1 (misses L1 -> enters L2)
    drive_i(ri1, true);
    tick();
    drive_i(ri1, false);
    tick(); // now in CH_L2_WAIT (L2 accepted)
    // Cancel ri1 mid-L2-WAIT!
    dut.i_cancel_i = 1;
    tick();
    dut.i_cancel_i = 0;
    // Immediately issue ri2 -> must ignore old ri1 L2 response and return ri2's exact PA!
    auto r_i2 = run_i(ri2);
    check(r_i2.valid && !r_i2.fault && r_i2.pa == 0x0000001400020000ULL,
          "T7: I cancel mid-L2-WAIT safely discards stale L2 rsp via seq_id");
  }

  // ------------------------------------------------------------------------
  // T8: Simultaneous L1I + L1D Miss Arbitration + 500-Op Stress (H0 == H1 Hash)
  // ------------------------------------------------------------------------
  void test_t8_dual_miss_arb_and_stress() {
    reset_dut();
    // Warm 8 I pages and 8 D pages into L2 SRAM, then evict both L1s
    for (int k = 0; k < 8; ++k) {
      ReqCfg ri; ri.va = 0x0000000001000000ULL + (static_cast<uint64_t>(k) << 12); ri.asid = 1;
      PtwEntry pi; pi.pa_base = 0x0000002000000000ULL + (static_cast<uint64_t>(k) << 12);
      (void)run_i(ri, &pi);

      ReqCfg rd; rd.va = 0x0000000002000000ULL + (static_cast<uint64_t>(k) << 12); rd.asid = 1;
      PtwEntry pd; pd.pa_base = 0x0000003000000000ULL + (static_cast<uint64_t>(k) << 12);
      (void)run_d0(rd, &pd);
    }
    // Evict L1I and L1D completely (64 fills in disjoint sets 64..127 so sets 0..7 stay in L2!)
    for (int j = 0; j < 64; ++j) {
      ReqCfg rf; rf.va = 0x0000000003040000ULL + (static_cast<uint64_t>(j) << 12); rf.asid = 1;
      PtwEntry pf; pf.pa_base = 0x0000004000000000ULL + (static_cast<uint64_t>(j) << 12);
      (void)run_i(rf, &pf);
      (void)run_d0(rf, &pf);
    }

    // Launch SIMULTANEOUS L1I + L1D misses across all 8 pairs -> verify round-robin fairness!
    int i_first = 0, d_first = 0;
    for (int k = 0; k < 8; ++k) {
      ReqCfg ri; ri.va = 0x0000000001000000ULL + (static_cast<uint64_t>(k) << 12) + 0x4; ri.asid = 1;
      ReqCfg rd; rd.va = 0x0000000002000000ULL + (static_cast<uint64_t>(k) << 12) + 0x8; rd.asid = 1;
      drive_i(ri, true);
      drive_d0(rd, true);
      tick();
      drive_i(ri, false);
      drive_d0(rd, false);

      bool got_i = false, got_d = false;
      int first = -1;
      for (int c = 0; c < 40 && !(got_i && got_d); ++c) {
        if (dut.o_l2_c0_accept && first < 0) first = 0;
        if (dut.o_l2_c1_accept && first < 0) first = 1;
        if (dut.i_rsp_valid_o && !got_i) {
          got_i = true;
          check(!dut.i_rsp_fault_o && dut.i_rsp_hit_level_o == HIT_L2 &&
                dut.i_rsp_pa_o == (0x0000002000000000ULL + (static_cast<uint64_t>(k) << 12) + 0x4),
                "T8: concurrent I miss hits L2 with exact PA");
        }
        if (dut.d0_rsp_valid_o && !got_d) {
          got_d = true;
          check(!dut.d0_rsp_fault_o && dut.d0_rsp_hit_level_o == HIT_L2 &&
                dut.d0_rsp_pa_o == (0x0000003000000000ULL + (static_cast<uint64_t>(k) << 12) + 0x8),
                "T8: concurrent D0 miss hits L2 with exact PA");
        }
        tick();
      }
      check(got_i && got_d, "T8: both simultaneous I and D0 misses completed");
      if (first == 0) ++i_first;
      if (first == 1) ++d_first;
    }
    check(i_first == 4 && d_first == 4, "T8: strict 50/50 fair round-robin arbitration (4 I, 4 D)");

    // Deterministic 300-op mixed stress loop exercising L1I, L1D0, L1D1, L2 SRAM, Superpage CAM, fences
    reset_dut();
    uint64_t rng = 0x123456789ABCDEF1ULL;
    auto next_rng = [&]() -> uint64_t {
      rng ^= rng << 13;
      rng ^= rng >> 7;
      rng ^= rng << 17;
      return rng;
    };

    for (int step = 0; step < 300; ++step) {
      uint64_t rv = next_rng();
      uint32_t op = static_cast<uint32_t>(rv & 0xF);
      uint16_t asid = static_cast<uint16_t>((rv >> 4) & 0x3) + 1;
      bool     v    = ((rv >> 6) & 0x3) == 0;
      uint16_t vmid = v ? (static_cast<uint16_t>((rv >> 8) & 0x3) + 1) : 0;
      uint64_t pg   = (rv >> 10) & 0x3F;
      uint64_t off  = (rv >> 16) & 0xFF8;

      if (op == 0 && (step % 25 == 0)) {
        (void)fire_sfence(true, 0x0000000010000000ULL + (pg << 12), (rv & 0x10000000ULL) != 0, asid);
        continue;
      }
      if (op == 1 && (step % 60 == 0)) {
        (void)fire_sfence(false, 0, true, asid);
        continue;
      }

      ReqCfg r;
      r.v        = v;
      r.vs_paged = true;
      r.g_paged  = v;
      r.asid     = asid;
      r.vmid     = vmid;
      r.va       = 0x0000000010000000ULL + (pg << 12) + off;
      r.kind     = (op & 1) ? KIND_STORE : KIND_LOAD;

      PtwEntry p;
      uint64_t salt = (static_cast<uint64_t>(v ? 1 : 0) << 36) |
                      (static_cast<uint64_t>(vmid) << 26) |
                      (static_cast<uint64_t>(asid) << 18);
      if ((pg & 0x7) == 7) {
        // 2M superpage
        uint64_t sbase = 0x0000000060000000ULL + ((pg & 0x3) << 21);
        r.va      = sbase + ((rv >> 16) & 0x1FFFF8ULL);
        p.pg_sz   = PG_2M;
        p.pa_base = 0x0000005000000000ULL + salt + ((pg & 0x3) << 21);
      } else {
        p.pg_sz   = PG_4K;
        p.pa_base = 0x0000000100000000ULL + salt + (pg << 12);
      }
      p.gpa_base = (r.va & ~0xFFFULL) ^ 0x20000000ULL;

      // Also exercise D1 parallel probe alongside D0
      if ((op & 3) == 2) {
        drive_d1(r, true);
        auto res = run_d0(r, &p);
        drive_d1(r, false);
        uint64_t exp_pa = compose_expected_pa(p.pa_base, r.va, p.pg_sz);
        check(res.valid && !res.fault && res.pa == exp_pa, "T8: stress D0+D1 exact PA");
      } else if ((op & 3) == 3) {
        auto res = run_i(r, &p);
        uint64_t exp_pa = compose_expected_pa(p.pa_base, r.va, p.pg_sz);
        check(res.valid && !res.fault && res.pa == exp_pa, "T8: stress I exact PA");
      } else {
        auto res = run_d0(r, &p);
        uint64_t exp_pa = compose_expected_pa(p.pa_base, r.va, p.pg_sz);
        check(res.valid && !res.fault && res.pa == exp_pa, "T8: stress D0 exact PA");
      }
    }

    // Fold final architectural counters into signature hash
    hash_mix(dut.o_l1i_hit_ctr);
    hash_mix(dut.o_l1d_hit_ctr);
    hash_mix(dut.o_l2_hit_ctr);
    hash_mix(dut.o_l2_sup_hit_ctr);
    hash_mix(dut.o_l2_miss_ctr);
    hash_mix(dut.o_ptw_walk_ctr);
    hash_mix(dut.o_stale_drop_ctr);
    hash_mix(dut.o_cancel_ctr);
    hash_mix(dut.o_sfence_ctr);
  }
};

} // namespace

int main(int argc, char** argv) {
  Harness h(argc, argv);

  h.test_t1_l1_fast_and_dual_port();
  h.test_t2_l2_sram_3cyc_and_4way();
  h.test_t3_native_superpages_all_8();
  h.test_t4_canonical_va_all_widths();
  h.test_t5_isolation_and_dynamic_perms();
  h.test_t6_exact_invalidations();
  h.test_t7_stale_walk_and_cancel();
  h.test_t8_dual_miss_arb_and_stress();

  std::printf("W4_V31_HIER_MMU: checks=%d fails=%d cycles=%llu parity_hash=0x%016llx\n",
              h.checks, h.fails,
              static_cast<unsigned long long>(h.cycle),
              static_cast<unsigned long long>(h.sig_hash));
  return (h.fails == 0) ? 0 : 1;
}
