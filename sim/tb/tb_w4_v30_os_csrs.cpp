// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w4_v30_os_csrs.cpp -- W4 v3.0 OS-Ready CSRs & Round-3 Odd-VA
// Preemption Fix Directed Verilator Testbench (`mosaic_csr` with
// `ENABLE_W22_CSRS=1`).
//
// Proves:
//   1. Odd-VA 0x1005 preserved in mepc/sepc/vsepc (both trap entry & CSR write,
//      plus mret/sret targets) iff scfg_chimera_q[10:3] != 0; masked to 0x1004
//      in native RV64 mode (scfg_chimera_q[10:3] == 0).
//   2. ml2uoc_cfg (0x7C4) write-once sticky lock immutability across cfg/base/
//      mask until hardware reset, 4 KiB alignment of ml2uoc_base (0x7C5),
//      RO ml2uoc_mac_err (0xFC0), and strict M-mode-only trap refusal in
//      S/HS/U/VS/VU modes.
//   3. hptw_guest_fmt (0x6C1, H/M-mode R/W, virtual-insn in VS, illegal in U)
//      and sguest_base0/1/1_alt (0x5C5..0x5C7, S/M-mode 64-bit R/W, illegal U).
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "Vmosaic_csr.h"

namespace {

constexpr uint16_t CSR_MSTATUS          = 0x300;
constexpr uint16_t CSR_MEDELEG          = 0x302;
constexpr uint16_t CSR_MEPC             = 0x341;
constexpr uint16_t CSR_SEPC             = 0x141;
constexpr uint16_t CSR_HSTATUS          = 0x600;
constexpr uint16_t CSR_HEDELEG          = 0x602;
constexpr uint16_t CSR_VSEPC            = 0x241;
constexpr uint16_t CSR_SCFG_CHIMERA     = 0x5C0;
constexpr uint16_t CSR_SGUEST_BASE0     = 0x5C5;
constexpr uint16_t CSR_SGUEST_BASE1     = 0x5C6;
constexpr uint16_t CSR_SGUEST_BASE1_ALT = 0x5C7;
constexpr uint16_t CSR_HPTW_GUEST_FMT   = 0x6C1;
constexpr uint16_t CSR_ML2UOC_CFG       = 0x7C4;
constexpr uint16_t CSR_ML2UOC_BASE      = 0x7C5;
constexpr uint16_t CSR_ML2UOC_MASK      = 0x7C6;
constexpr uint16_t CSR_ML2UOC_MAC_ERR   = 0xFC0;

constexpr uint8_t CSR_RW = 1u;
constexpr uint8_t CSR_RS = 2u;
constexpr uint8_t CSR_RC = 3u;

constexpr uint8_t PRIV_U = 0u;
constexpr uint8_t PRIV_S = 1u;
constexpr uint8_t PRIV_M = 3u;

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

void CheckEq(uint64_t got, uint64_t exp, const std::string& msg) {
  if (got == exp) {
    ++g_pass;
  } else {
    ++g_fail;
    std::fprintf(stderr, "  [FAIL] %s: got 0x%llx, expected 0x%llx\n",
                 msg.c_str(), static_cast<unsigned long long>(got),
                 static_cast<unsigned long long>(exp));
  }
}

class CsrHarness {
 public:
  Vmosaic_csr dut;

  void ClearInputs() {
    dut.csr_addr_i          = 0;
    dut.csr_we_i            = 0;
    dut.csr_op_i            = 0;
    dut.csr_wdata_i         = 0;
    dut.cnt_cycle_i         = 0;
    dut.cnt_instret_i       = 0;
    dut.cnt_instret_extra_i = 0;
    dut.cnt_hpm_i           = 0;
    dut.trap_valid_i        = 0;
    dut.trap_cause_i        = 0;
    dut.trap_tval_i         = 0;
    dut.trap_epc_i          = 0;
    dut.trap_htval_i        = 0;
    dut.trap_htinst_i       = 0;
    dut.trap_gva_i          = 0;
    dut.mret_valid_i        = 0;
    dut.sret_valid_i        = 0;
    dut.pmp_rdata_i         = 0;
    dut.mip_i               = 0;
    dut.mtime_i             = 0;
    dut.fp_fflags_or_i      = 0;
    dut.fp_fs_dirty_i       = 0;
    dut.vec_vs_dirty_i      = 0;
    dut.csr_write_intent_i  = 1;
    dut.pmp_any_locked_i    = 0;
    dut.entropy_seed_i      = 0;
    dut.cfi_ssp_i           = 0;
    dut.cfi_elp_i           = 0;
    dut.aux6_rdata_i        = 0;
    dut.l2uoc_mac_err_ctr_i = 0;
  }

  void Tick() {
    dut.clk_i = 0;
    dut.eval();
    dut.clk_i = 1;
    dut.eval();
    dut.clk_i = 0;
    dut.eval();
  }

  void Reset() {
    ClearInputs();
    dut.rst_i = 1;
    for (int i = 0; i < 3; ++i) Tick();
    dut.rst_i = 0;
    Tick();
  }

  struct ReadRes {
    uint64_t data;
    bool     illegal;
    bool     virtual_insn;
  };

  ReadRes ReadCsr(uint16_t addr) {
    dut.csr_addr_i         = addr;
    dut.csr_we_i           = 0;
    dut.csr_op_i           = 0;
    dut.csr_write_intent_i = 0;
    dut.eval();
    return {dut.csr_rdata_o, dut.csr_illegal_o != 0, dut.o_virtual_insn_o != 0};
  }

  bool WriteCsr(uint16_t addr, uint64_t val, uint8_t op = CSR_RW) {
    dut.csr_addr_i         = addr;
    dut.csr_we_i           = 1;
    dut.csr_op_i           = op;
    dut.csr_wdata_i        = val;
    dut.csr_write_intent_i = 1;
    dut.eval();
    bool wr_ill = (dut.csr_wr_illegal_o != 0);
    Tick();
    dut.csr_we_i = 0;
    dut.eval();
    return !wr_ill;
  }

  void TakeTrap(uint64_t cause, uint64_t epc, uint64_t tval = 0) {
    dut.trap_valid_i = 1;
    dut.trap_cause_i = cause;
    dut.trap_epc_i   = epc;
    dut.trap_tval_i  = tval;
    Tick();
    dut.trap_valid_i = 0;
    dut.eval();
  }

  void DoMret() {
    dut.mret_valid_i = 1;
    Tick();
    dut.mret_valid_i = 0;
    dut.eval();
  }

  void DoSret() {
    dut.sret_valid_i = 1;
    Tick();
    dut.sret_valid_i = 0;
    dut.eval();
  }

  // Helper: move from M-mode into target (priv, v) cleanly via mstatus + MRET
  void EnterMode(uint8_t priv, bool v) {
    // First trap to M-mode if not already in M-mode (cause 11 = M-ecall never delegated)
    if (dut.o_priv_o != PRIV_M) {
      TakeTrap(11, 0x1000);
    }
    CheckEq(dut.o_priv_o, PRIV_M, "EnterMode reached M-mode");
    if (priv == PRIV_M) return;

    uint64_t ms = ReadCsr(CSR_MSTATUS).data;
    ms &= ~(3ull << 11);           // clear MPP
    ms &= ~(1ull << 39);           // clear MPV
    ms |= (uint64_t(priv) << 11);  // set MPP
    if (v) ms |= (1ull << 39);     // set MPV
    WriteCsr(CSR_MSTATUS, ms);
    DoMret();
    CheckEq(dut.o_priv_o, priv, "EnterMode landed in target priv");
    CheckEq(dut.o_v_o, v ? 1u : 0u, "EnterMode landed in target V");
  }
};

void TestOddVaPreemptionFix(CsrHarness& h) {
  h.Reset();
  // Delegate U-mode ECALL (cause 8) to S-mode and further to VS-mode
  Check(h.WriteCsr(CSR_MEDELEG, 1ull << 8), "Write medeleg[8]=1");
  Check(h.WriteCsr(CSR_HEDELEG, 1ull << 8), "Write hedeleg[8]=1");

  // -------------------------------------------------------------------------
  // Phase A: Native RV64 mode (scfg_chimera[10:3] == 0) -> bit[0] MUST mask to 0
  // -------------------------------------------------------------------------
  Check(h.WriteCsr(CSR_SCFG_CHIMERA, 0x000), "scfg_chimera = 0 (native RV64)");
  Check(h.WriteCsr(CSR_MEPC, 0x1005), "Native M-mode CSR write mepc=0x1005");
  CheckEq(h.dut.o_mepc_o, 0x1004, "Native mepc write masked 0x1005 -> 0x1004");
  CheckEq(h.dut.mret_target_o, 0x1004, "Native mret_target_o == 0x1004");

  Check(h.WriteCsr(CSR_SEPC, 0x1005), "Native CSR write sepc=0x1005");
  CheckEq(h.dut.o_sepc_o, 0x1004, "Native sepc write masked 0x1005 -> 0x1004");

  Check(h.WriteCsr(CSR_VSEPC, 0x1005), "Native CSR write vsepc=0x1005");
  CheckEq(h.dut.o_vsepc_o, 0x1004, "Native vsepc write masked 0x1005 -> 0x1004");

  // Native trap entry to M-mode (non-delegated cause 11)
  h.TakeTrap(11, 0x1005);
  CheckEq(h.dut.o_mepc_o, 0x1004, "Native M-trap masked 0x1005 -> 0x1004");

  // Native trap entry delegated to S-mode (from U-mode, cause 8)
  h.EnterMode(PRIV_U, false);
  h.TakeTrap(8, 0x1005);
  CheckEq(h.dut.o_priv_o, PRIV_S, "Delegated U-ecall landed in S-mode");
  CheckEq(h.dut.o_sepc_o, 0x1004, "Native S-trap masked 0x1005 -> 0x1004");

  // Native trap entry delegated to VS-mode (from VU-mode, cause 8)
  h.EnterMode(PRIV_U, true);
  h.TakeTrap(8, 0x1005);
  CheckEq(h.dut.o_priv_o, PRIV_S, "Delegated VU-ecall landed in VS-mode");
  CheckEq(h.dut.o_v_o, 1u, "Delegated VU-ecall stayed V=1");
  CheckEq(h.dut.o_vsepc_o, 0x1004, "Native VS-trap masked 0x1005 -> 0x1004");

  // -------------------------------------------------------------------------
  // Phase B: Active Chimera byte-aligned guest ISA (scfg_chimera[10:3] != 0)
  //          -> bit[0] MUST be preserved on BOTH trap entry AND CSR writes!
  // -------------------------------------------------------------------------
  h.EnterMode(PRIV_M, false);
  // Set pack_id = 1 in scfg_chimera[10:3] -> 1 << 3 = 0x008
  Check(h.WriteCsr(CSR_SCFG_CHIMERA, 0x009), "scfg_chimera = 0x009 (pack_id=1, en=1)");

  // Software writes to mepc / sepc / vsepc preserve bit[0]
  Check(h.WriteCsr(CSR_MEPC, 0x1005), "Chimera CSR write mepc=0x1005");
  CheckEq(h.dut.o_mepc_o, 0x1005, "Chimera mepc write preserved 0x1005");
  CheckEq(h.dut.mret_target_o, 0x1005, "Chimera mret_target_o preserved 0x1005");

  Check(h.WriteCsr(CSR_SEPC, 0x2007), "Chimera CSR write sepc=0x2007");
  CheckEq(h.dut.o_sepc_o, 0x2007, "Chimera sepc write preserved 0x2007");

  Check(h.WriteCsr(CSR_VSEPC, 0x3003), "Chimera CSR write vsepc=0x3003");
  CheckEq(h.dut.o_vsepc_o, 0x3003, "Chimera vsepc write preserved 0x3003");

  // Trap entry to M-mode preserves odd VA 0x1005
  h.TakeTrap(11, 0x1005);
  CheckEq(h.dut.o_mepc_o, 0x1005, "Chimera M-trap preserved odd VA 0x1005");

  // Delegated trap entry to S-mode preserves odd VA 0x1005 and sret_target_o
  h.EnterMode(PRIV_U, false);
  h.TakeTrap(8, 0x1005);
  CheckEq(h.dut.o_priv_o, PRIV_S, "Chimera S-trap entered S-mode");
  CheckEq(h.dut.o_sepc_o, 0x1005, "Chimera S-trap preserved odd VA 0x1005");
  h.DoSret();
  CheckEq(h.dut.sret_target_o, 0x1005, "Chimera SRET target preserved odd VA 0x1005");

  // Delegated trap entry to VS-mode preserves odd VA 0x1005 + V=1 sepc write + VS SRET
  h.EnterMode(PRIV_U, true);
  h.TakeTrap(8, 0x1005);
  CheckEq(h.dut.o_v_o, 1u, "Chimera VS-trap stayed V=1");
  CheckEq(h.dut.o_vsepc_o, 0x1005, "Chimera VS-trap preserved odd VA 0x1005");
  Check(h.WriteCsr(CSR_SEPC, 0x4009), "Chimera VS-mode write sepc -> vsepc=0x4009");
  CheckEq(h.dut.o_vsepc_o, 0x4009, "Chimera VS sepc alias write preserved 0x4009");
  h.DoSret();
  CheckEq(h.dut.sret_target_o, 0x4009, "Chimera VS SRET target preserved odd VA 0x4009");

  // Returning scfg_chimera[10:3] to 0 restores exact native RV64 masking
  h.EnterMode(PRIV_M, false);
  Check(h.WriteCsr(CSR_SCFG_CHIMERA, 0x007), "scfg_chimera[10:3]==0 (low bits only, native)");
  Check(h.WriteCsr(CSR_MEPC, 0x1005), "Restored native CSR write mepc=0x1005");
  CheckEq(h.dut.o_mepc_o, 0x1004, "Restored native mepc masked 0x1005 -> 0x1004");
}

void TestMl2uocCsrsAndLock(CsrHarness& h) {
  h.Reset();

  // Reset values
  CheckEq(h.ReadCsr(CSR_ML2UOC_CFG).data, 0ull, "ml2uoc_cfg reset == 0");
  CheckEq(h.ReadCsr(CSR_ML2UOC_BASE).data, 0ull, "ml2uoc_base reset == 0");
  CheckEq(h.ReadCsr(CSR_ML2UOC_MASK).data, 0ull, "ml2uoc_mask reset == 0");
  CheckEq(h.dut.o_ml2uoc_cfg_o, 0u, "o_ml2uoc_cfg_o reset == 0");

  // Unlocked M-mode programming
  Check(h.WriteCsr(CSR_ML2UOC_BASE, 0x80123FFFull), "M-mode write ml2uoc_base unlocked");
  CheckEq(h.ReadCsr(CSR_ML2UOC_BASE).data, 0x80123000ull, "ml2uoc_base 4 KiB aligned");
  CheckEq(h.dut.o_ml2uoc_base_o, 0x80123000ull, "o_ml2uoc_base_o matches");

  Check(h.WriteCsr(CSR_ML2UOC_MASK, 0xFFFFFFFFFE000000ull), "M-mode write ml2uoc_mask unlocked");
  CheckEq(h.ReadCsr(CSR_ML2UOC_MASK).data, 0xFFFFFFFFFE000000ull, "ml2uoc_mask 64-bit R/W");
  CheckEq(h.dut.o_ml2uoc_mask_o, 0xFFFFFFFFFE000000ull, "o_ml2uoc_mask_o matches");

  Check(h.WriteCsr(CSR_ML2UOC_CFG, 0xFFFDull), "M-mode write ml2uoc_cfg=en(1),lock(0)");
  CheckEq(h.ReadCsr(CSR_ML2UOC_CFG).data, 0x1ull, "ml2uoc_cfg WARL[63:2]==0, en=1, lock=0");
  // Still unlocked: can update base/mask
  Check(h.WriteCsr(CSR_ML2UOC_BASE, 0x90004ABCull), "M-mode update ml2uoc_base while unlocked");
  CheckEq(h.ReadCsr(CSR_ML2UOC_BASE).data, 0x90004000ull, "ml2uoc_base updated to 0x90004000");

  // Set write-once sticky lock=1 alongside en=1
  Check(h.WriteCsr(CSR_ML2UOC_CFG, 0x3ull), "M-mode lock ml2uoc_cfg=0x3 (en=1,lock=1)");
  CheckEq(h.ReadCsr(CSR_ML2UOC_CFG).data, 0x3ull, "ml2uoc_cfg == 0x3");
  CheckEq(h.dut.o_ml2uoc_cfg_o, 3u, "o_ml2uoc_cfg_o == 3");

  // Once lock==1, ALL writes to cfg/base/mask are IGNORED!
  Check(h.WriteCsr(CSR_ML2UOC_CFG, 0x0ull), "Attempt RW clear ml2uoc_cfg while locked");
  CheckEq(h.ReadCsr(CSR_ML2UOC_CFG).data, 0x3ull, "ml2uoc_cfg immutable after lock (RW)");
  Check(h.WriteCsr(CSR_ML2UOC_CFG, 0x3ull, CSR_RC), "Attempt RC clear ml2uoc_cfg while locked");
  CheckEq(h.ReadCsr(CSR_ML2UOC_CFG).data, 0x3ull, "ml2uoc_cfg immutable after lock (RC)");
  Check(h.WriteCsr(CSR_ML2UOC_BASE, 0xA0000000ull), "Attempt write ml2uoc_base while locked");
  CheckEq(h.ReadCsr(CSR_ML2UOC_BASE).data, 0x90004000ull, "ml2uoc_base immutable after lock");
  Check(h.WriteCsr(CSR_ML2UOC_MASK, 0x12345678ull), "Attempt write ml2uoc_mask while locked");
  CheckEq(h.ReadCsr(CSR_ML2UOC_MASK).data, 0xFFFFFFFFFE000000ull, "ml2uoc_mask immutable after lock");

  // Read-only ml2uoc_mac_err (0xFC0) bound to l2uoc_mac_err_ctr_i
  h.dut.l2uoc_mac_err_ctr_i = 0x0000002Au;
  auto mac_r = h.ReadCsr(CSR_ML2UOC_MAC_ERR);
  Check(!mac_r.illegal && mac_r.data == 0x2Aull, "M-mode read ml2uoc_mac_err returns live counter");
  Check(!h.WriteCsr(CSR_ML2UOC_MAC_ERR, 0x0ull), "M-mode write ml2uoc_mac_err is illegal (RO)");

  // Strict M-mode-only trap refusal in HS, U, VS, VU modes!
  const uint16_t m_only_csrs[4] = {
      CSR_ML2UOC_CFG, CSR_ML2UOC_BASE, CSR_ML2UOC_MASK, CSR_ML2UOC_MAC_ERR
  };
  const struct { uint8_t priv; bool v; const char* name; } modes[4] = {
      {PRIV_S, false, "HS"}, {PRIV_U, false, "U"}, {PRIV_S, true, "VS"}, {PRIV_U, true, "VU"}
  };
  for (const auto& m : modes) {
    h.EnterMode(m.priv, m.v);
    for (uint16_t addr : m_only_csrs) {
      auto r = h.ReadCsr(addr);
      Check(r.illegal && !r.virtual_insn,
            std::string("M-only CSR read refused (cause 2) in ") + m.name);
      Check(!h.WriteCsr(addr, 0x0ull),
            std::string("M-only CSR write refused in ") + m.name);
    }
  }

  // Hardware reset clears sticky lock
  h.Reset();
  CheckEq(h.ReadCsr(CSR_ML2UOC_CFG).data, 0ull, "Hardware reset clears sticky ml2uoc_cfg.lock");
  Check(h.WriteCsr(CSR_ML2UOC_BASE, 0xC0001000ull), "ml2uoc_base writable again after reset");
  CheckEq(h.ReadCsr(CSR_ML2UOC_BASE).data, 0xC0001000ull, "ml2uoc_base updated after reset");
}

void TestHptwAndSguestBaseCsrs(CsrHarness& h) {
  h.Reset();

  // M-mode R/W on hptw_guest_fmt (0x6C1)
  CheckEq(h.ReadCsr(CSR_HPTW_GUEST_FMT).data, 0ull, "hptw_guest_fmt reset == 0");
  Check(h.WriteCsr(CSR_HPTW_GUEST_FMT, 0xFFFF0001ull), "M-mode write hptw_guest_fmt=1 (ARMv8)");
  CheckEq(h.ReadCsr(CSR_HPTW_GUEST_FMT).data, 1ull, "hptw_guest_fmt WARL[63:2]==0, fmt=1");
  CheckEq(h.dut.o_hptw_guest_fmt_o, 1u, "o_hptw_guest_fmt_o == 1");

  // HS-mode R/W on hptw_guest_fmt (0x6C1)
  h.EnterMode(PRIV_S, false);
  Check(h.WriteCsr(CSR_HPTW_GUEST_FMT, 2ull), "HS-mode write hptw_guest_fmt=2 (x86-64)");
  CheckEq(h.ReadCsr(CSR_HPTW_GUEST_FMT).data, 2ull, "HS-mode read hptw_guest_fmt == 2");
  CheckEq(h.dut.o_hptw_guest_fmt_o, 2u, "o_hptw_guest_fmt_o == 2");

  // HS-mode R/W on sguest_base0/1/1_alt (0x5C5..0x5C7)
  Check(h.WriteCsr(CSR_SGUEST_BASE0,     0x00007FFF12345678ull), "HS write sguest_base0");
  Check(h.WriteCsr(CSR_SGUEST_BASE1,     0xFFFF8880AABBCCDDull), "HS write sguest_base1");
  Check(h.WriteCsr(CSR_SGUEST_BASE1_ALT, 0xFFFF9000DEADBEEFull), "HS write sguest_base1_alt");
  CheckEq(h.ReadCsr(CSR_SGUEST_BASE0).data,     0x00007FFF12345678ull, "HS read sguest_base0");
  CheckEq(h.ReadCsr(CSR_SGUEST_BASE1).data,     0xFFFF8880AABBCCDDull, "HS read sguest_base1");
  CheckEq(h.ReadCsr(CSR_SGUEST_BASE1_ALT).data, 0xFFFF9000DEADBEEFull, "HS read sguest_base1_alt");
  CheckEq(h.dut.o_sguest_base0_o,     0x00007FFF12345678ull, "o_sguest_base0_o matches");
  CheckEq(h.dut.o_sguest_base1_o,     0xFFFF8880AABBCCDDull, "o_sguest_base1_o matches");
  CheckEq(h.dut.o_sguest_base1_alt_o, 0xFFFF9000DEADBEEFull, "o_sguest_base1_alt_o matches");

  // VS-mode: hptw_guest_fmt traps as virtual instruction (cause 22); sguest_base* legal
  h.EnterMode(PRIV_S, true);
  auto hr_vs = h.ReadCsr(CSR_HPTW_GUEST_FMT);
  Check(hr_vs.illegal && hr_vs.virtual_insn, "VS-mode read hptw_guest_fmt -> virtual insn");
  Check(!h.WriteCsr(CSR_HPTW_GUEST_FMT, 0ull), "VS-mode write hptw_guest_fmt refused");
  Check(h.WriteCsr(CSR_SGUEST_BASE0, 0x0000555511112222ull), "VS-mode write sguest_base0 ok");
  CheckEq(h.ReadCsr(CSR_SGUEST_BASE0).data, 0x0000555511112222ull, "VS-mode read sguest_base0 ok");

  // U-mode: ALL 4 CSRs refused as illegal instruction
  h.EnterMode(PRIV_U, false);
  Check(h.ReadCsr(CSR_HPTW_GUEST_FMT).illegal, "U-mode read hptw_guest_fmt illegal");
  Check(h.ReadCsr(CSR_SGUEST_BASE0).illegal, "U-mode read sguest_base0 illegal");
  Check(h.ReadCsr(CSR_SGUEST_BASE1).illegal, "U-mode read sguest_base1 illegal");
  Check(h.ReadCsr(CSR_SGUEST_BASE1_ALT).illegal, "U-mode read sguest_base1_alt illegal");
  Check(!h.WriteCsr(CSR_SGUEST_BASE0, 0ull), "U-mode write sguest_base0 illegal");
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  CsrHarness h;

  TestOddVaPreemptionFix(h);
  TestMl2uocCsrsAndLock(h);
  TestHptwAndSguestBaseCsrs(h);

  std::printf("tb_w4_v30_os_csrs: %d PASS, %d FAIL\n", g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}
