// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w26_core_fetch_pmp.cpp
// Wave 26 Track 2B (P0-CORE-01) Live Core-Level Fetch Final-PA PMP/PMA
// Execution Authorization Verification on canonical `w4_chimera_mpu_top`
// (SKU=W4_STD_PROD, ENABLE_CHIMERA_VM_FETCH=1):
//   T1a/T1b: Native fetch (BOTH Legacy fe_fast_fetch_en_i=0 AND Fast
//            fe_fast_fetch_en_i=1):
//            - U-mode Bare PMP X=1 allow vs PMP X=0 deny (exact mcause=1,
//              0 unauthorized IMEM reads to denied PA)
//            - S-mode Sv48 PMA device PA deny (mcause=1, 0 IMEM reads to UART)
//            - S-mode Sv48 PBMT=IO deny (mcause=1)
//   T2:      Chimera-VM Bare mode pre-warmed L1I + dynamic PMP revoke
//            (X=1 -> X=0 WITHOUT fence.i):
//            - Run 1 executes guest DBT at kGuestPa+0xFF8 (warms L1I, a0=0x12345678)
//              and traps mcause=1 on next page (PMP X=0).
//            - M-mode revokes PMP X=0 on kGuestPa WITHOUT flushing L1I, resets a0=0,
//              re-enters U-mode Chimera-VM -> MUST trap exact mcause=1 at kGuestPa+0xFF8
//              with a0==0 untouched!
//   T3:      Chimera-VM Sv48 paged ITLB->PA execute authorization & trap recovery:
//            - kGuestVaOk -> kGuestPaOk (PMP X=1, RAM): executes dbt_add_f cleanly
//            - kGuestVaNoX -> kGuestPaNoX (PTE X=1, PMP X=0): exact mcause=1,
//              a0==0, 0 IMEM fetches to kGuestPaNoX!
//            - kGuestVaSplit -> kGuestPaSplit (same 4KB page split into 256B PMP X=1
//              followed by 256B PMP X=0): executes at +0xF8, traps exact mcause=1
//              at +0x100 (proves cvm_pmp_page_uni_q blocks unsafe uOp-stream skip!)
//            - kGuestVaDev -> kUartBasePa (PTE X=1, PMP X=1, PMA device): exact mcause=1,
//              0 IMEM fetches to kUartBasePa!
//            - kGuestVaIo -> kGuestPaOk (PTE X=1|PBMT_IO, PMP X=1): exact mcause=1!
//            - Trap recovery: M-mode recovers cleanly and re-enters authorized
//              Chimera-VM at kGuestVaOk+0xFF8 -> computes new a0 == 0xABCD00EF!
//
// Negative Control:
//   Recompiling DUT with `-DMOSAIC_CORE_MUTANT_CVM_SKIP_FETCH_PMP` MUST FAIL
//   T2 and T3 (Chimera-VM bypasses final-PA PMP/PMA check and executes denied
//   guest code!).
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <memory>
#include <unordered_map>
#include <vector>

#include "Vw4_chimera_mpu_top.h"
#include "os_packs_data.h"

double sc_time_stamp() { return 0.0; }

namespace {

constexpr uint64_t kProgM       = 0x80000000ULL;
constexpr uint64_t kTrapM       = 0x80004000ULL;
constexpr uint64_t kToHost      = 0x80005000ULL;
constexpr uint64_t kTrapLog     = 0x80005100ULL;
constexpr uint64_t kResBase     = 0x80005800ULL;
constexpr uint64_t kUartBasePa  = 0x00100000ULL;

constexpr uint32_t CSR_SSTATUS        = 0x100;
constexpr uint32_t CSR_SEPC           = 0x141;
constexpr uint32_t CSR_SATP           = 0x180;
constexpr uint32_t CSR_MSTATUS        = 0x300;
constexpr uint32_t CSR_MEDELEG        = 0x302;
constexpr uint32_t CSR_MTVEC          = 0x305;
constexpr uint32_t CSR_MENVCFG        = 0x30A;
constexpr uint32_t CSR_MEPC           = 0x341;
constexpr uint32_t CSR_MCAUSE         = 0x342;
constexpr uint32_t CSR_MTVAL          = 0x343;
constexpr uint32_t CSR_PMPCFG0        = 0x3A0;
constexpr uint32_t CSR_PMPADDR0       = 0x3B0;
constexpr uint32_t CSR_PMPADDR1       = 0x3B1;
constexpr uint32_t CSR_PMPADDR2       = 0x3B2;
constexpr uint32_t CSR_PMPADDR3       = 0x3B3;
constexpr uint32_t CSR_SCFG_CHIMERA   = 0x5C0;
constexpr uint32_t CSR_SSYS_INTERCEPT = 0x5C4;

constexpr uint64_t PTE_V       = 1ULL << 0;
constexpr uint64_t PTE_R       = 1ULL << 1;
constexpr uint64_t PTE_W       = 1ULL << 2;
constexpr uint64_t PTE_X       = 1ULL << 3;
constexpr uint64_t PTE_U       = 1ULL << 4;
constexpr uint64_t PTE_A       = 1ULL << 6;
constexpr uint64_t PTE_D       = 1ULL << 7;
constexpr uint64_t PTE_PBMT_IO = 2ULL << 61;

constexpr uint64_t MakePte(uint64_t pa, uint64_t flags) {
  return (((pa >> 12) & 0xFFFFFFFFFFFULL) << 10) | flags;
}
constexpr uint64_t Napot4k(uint64_t base)  { return (base >> 2) | 0x1FFULL; }
constexpr uint64_t Napot256(uint64_t base) { return (base >> 2) | 0x1FULL; }

constexpr uint32_t EncR(uint32_t f7, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
  return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
}
constexpr uint32_t EncI(int32_t imm, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
  return (static_cast<uint32_t>(imm & 0xFFF) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
}
constexpr uint32_t EncS(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t op) {
  const uint32_t u = static_cast<uint32_t>(imm) & 0xFFFu;
  return ((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | ((u & 0x1Fu) << 7) | op;
}
constexpr uint32_t EncB(int32_t off, uint32_t rs2, uint32_t rs1, uint32_t f3) {
  const uint32_t u = static_cast<uint32_t>(off);
  return (((u >> 12) & 1u) << 31) | (((u >> 5) & 0x3Fu) << 25) | (rs2 << 20) |
         (rs1 << 15) | (f3 << 12) | (((u >> 1) & 0xFu) << 8) | (((u >> 11) & 1u) << 7) | 0x63u;
}
constexpr uint32_t EncU(uint32_t imm20, uint32_t rd, uint32_t op) {
  return ((imm20 & 0xFFFFFu) << 12) | (rd << 7) | op;
}
constexpr uint32_t EncJ(int32_t off, uint32_t rd) {
  const uint32_t u = static_cast<uint32_t>(off);
  return (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) | (((u >> 11) & 1u) << 20) |
         (((u >> 12) & 0xFFu) << 12) | (rd << 7) | 0x6Fu;
}

constexpr uint32_t Add(uint32_t rd, uint32_t rs1, uint32_t rs2)   { return EncR(0x00, rs2, rs1, 0, rd, 0x33); }
constexpr uint32_t Or(uint32_t rd, uint32_t rs1, uint32_t rs2)    { return EncR(0x00, rs2, rs1, 6, rd, 0x33); }
constexpr uint32_t And(uint32_t rd, uint32_t rs1, uint32_t rs2)   { return EncR(0x00, rs2, rs1, 7, rd, 0x33); }
constexpr uint32_t Addi(uint32_t rd, uint32_t rs1, int32_t imm)   { return EncI(imm, rs1, 0, rd, 0x13); }
constexpr uint32_t Slli(uint32_t rd, uint32_t rs1, uint32_t sh)   { return EncI(static_cast<int32_t>(sh & 0x3Fu), rs1, 1, rd, 0x13); }
constexpr uint32_t Srli(uint32_t rd, uint32_t rs1, uint32_t sh)   { return EncI(static_cast<int32_t>(sh & 0x3Fu), rs1, 5, rd, 0x13); }
constexpr uint32_t Lui(uint32_t rd, uint32_t imm20)               { return EncU(imm20, rd, 0x37); }
constexpr uint32_t Ld(uint32_t rd, uint32_t rs1, int32_t imm)     { return EncI(imm, rs1, 3, rd, 0x03); }
constexpr uint32_t Sd(uint32_t rs2, uint32_t rs1, int32_t imm)    { return EncS(imm, rs2, rs1, 3, 0x23); }
constexpr uint32_t Beq(uint32_t rs1, uint32_t rs2, int32_t off)   { return EncB(off, rs2, rs1, 0); }
constexpr uint32_t Bne(uint32_t rs1, uint32_t rs2, int32_t off)   { return EncB(off, rs2, rs1, 1); }
constexpr uint32_t Jal(uint32_t rd, int32_t off)                  { return EncJ(off, rd); }
constexpr uint32_t Csrrw(uint32_t rd, uint32_t csr, uint32_t rs1) { return EncI(static_cast<int32_t>(csr), rs1, 1, rd, 0x73); }
constexpr uint32_t Csrrs(uint32_t rd, uint32_t csr, uint32_t rs1) { return EncI(static_cast<int32_t>(csr), rs1, 2, rd, 0x73); }
constexpr uint32_t Csrrc(uint32_t rd, uint32_t csr, uint32_t rs1) { return EncI(static_cast<int32_t>(csr), rs1, 3, rd, 0x73); }
constexpr uint32_t SfenceVma(uint32_t rs1 = 0, uint32_t rs2 = 0)  { return EncR(0x09, rs2, rs1, 0, 0, 0x73); }
constexpr uint32_t Ecall()                                        { return 0x00000073u; }
constexpr uint32_t Mret()                                         { return 0x30200073u; }
constexpr uint32_t Sret()                                         { return 0x10200073u; }
constexpr uint32_t Fence()                                        { return 0x0FF0000Fu; }
constexpr uint32_t FenceI()                                       { return 0x0000100Fu; }
constexpr uint32_t CboFlush(uint32_t rs1)                         { return EncI(0x002, rs1, 2, 0, 0x0F); }
constexpr uint32_t Nop()                                          { return Addi(0, 0, 0); }

class SparseBusMem {
 public:
  void Clear() {
    words_.clear();
    imem_addrs_.clear();
    tohost_ = 0;
  }

  void Write64(uint64_t addr, uint64_t val, uint8_t strb = 0xFFu) {
    const uint64_t base = addr & ~7ULL;
    uint64_t cur = 0;
    auto it = words_.find(base);
    if (it != words_.end()) cur = it->second;
    for (int b = 0; b < 8; ++b) {
      if ((strb >> b) & 1u) {
        const uint64_t m = 0xFFULL << (8 * b);
        cur = (cur & ~m) | (((val >> (8 * b)) & 0xFFULL) << (8 * b));
      }
    }
    words_[base] = cur;
    if (base == kToHost && (strb & 1u) && (val != 0)) tohost_ = val;
  }

  void Write32(uint64_t addr, uint32_t val) {
    const uint64_t shift = (addr & 4ULL) ? 32ULL : 0ULL;
    const uint8_t  strb  = (addr & 4ULL) ? 0xF0u : 0x0Fu;
    Write64(addr & ~7ULL, static_cast<uint64_t>(val) << shift, strb);
  }

  uint64_t Read64(uint64_t addr, bool record_imem = false) {
    if (record_imem) imem_addrs_.push_back(addr);
    const uint64_t base = addr & ~7ULL;
    auto it = words_.find(base);
    return (it == words_.end()) ? 0ULL : it->second;
  }

  uint64_t Peek64(uint64_t addr) const {
    const uint64_t base = addr & ~7ULL;
    auto it = words_.find(base);
    return (it == words_.end()) ? 0ULL : it->second;
  }

  uint64_t CountImemInRange(uint64_t lo, uint64_t hi) const {
    uint64_t c = 0;
    for (uint64_t a : imem_addrs_) {
      if (a >= lo && a < hi) ++c;
    }
    return c;
  }

  uint64_t tohost() const { return tohost_; }

 private:
  std::unordered_map<uint64_t, uint64_t> words_;
  std::vector<uint64_t> imem_addrs_;
  uint64_t tohost_ = 0;
};

struct Asm {
  SparseBusMem* ram;
  uint64_t pc;

  void W(uint32_t insn) {
    ram->Write32(pc, insn);
    pc += 4;
  }

  void Li32(uint32_t rd, uint32_t v) {
    const uint32_t hi = (v + 0x800u) >> 12;
    const int32_t lo = static_cast<int32_t>(v & 0xFFFu) - ((v & 0x800u) ? 0x1000 : 0);
    W(Lui(rd, hi & 0xFFFFFu));
    W(Addi(rd, rd, lo));
    W(Slli(rd, rd, 32));
    W(Srli(rd, rd, 32));
  }

  void Li(uint32_t rd, uint64_t v) {
    if (v <= 0xFFFFFFFFULL) {
      Li32(rd, static_cast<uint32_t>(v));
      return;
    }
    Li32(rd, static_cast<uint32_t>(v >> 32));
    W(Slli(rd, rd, 32));
    Li32(31, static_cast<uint32_t>(v & 0xFFFFFFFFULL));
    W(Or(rd, rd, 31));
  }

  void ExitToHost(uint32_t code = 1) {
    W(Fence());
    Li(5, kTrapLog);
    Li32(6, 40);
    const uint64_t lbl_fl = pc;
    W(CboFlush(5));
    W(Addi(5, 5, 64));
    W(Addi(6, 6, -1));
    W(Bne(6, 0, static_cast<int32_t>(lbl_fl - pc)));
    W(Fence());
    W(FenceI());
    Li(5, kToHost);
    Li32(6, code);
    W(Sd(6, 5, 0));
    W(CboFlush(5));
    W(Fence());
    W(FenceI());
    W(Jal(0, 0));
  }
};

void EmitTrapHandler(SparseBusMem* ram) {
  Asm a{ram, kTrapM};
  a.W(Csrrs(29, CSR_MCAUSE, 0));
  a.W(Addi(30, 0, 8));
  const uint64_t br_u  = a.pc; a.W(Nop());
  a.W(Addi(30, 0, 9));
  const uint64_t br_s  = a.pc; a.W(Nop());
  const uint64_t br_log = a.pc; a.W(Nop());

  const uint64_t lbl_ret_m = a.pc;
  a.W(Csrrw(0, CSR_MEPC, 27));
  a.Li32(30, 0x1800);
  a.W(Csrrs(0, CSR_MSTATUS, 30)); // MPP = M
  a.W(Mret());

  const uint64_t lbl_log = a.pc;
  ram->Write32(br_u,   Beq(29, 30, static_cast<int32_t>(lbl_ret_m - br_u)));
  ram->Write32(br_s,   Beq(29, 30, static_cast<int32_t>(lbl_ret_m - br_s)));
  ram->Write32(br_log, Jal(0,      static_cast<int32_t>(lbl_log   - br_log)));

  a.Li(28, kTrapLog);
  a.W(Ld(30, 28, 0));
  a.W(Addi(31, 0, 31));
  a.W(And(31, 30, 31));
  a.W(Slli(31, 31, 5));
  a.W(Add(31, 28, 31));
  a.W(Sd(29, 31, 8));          // [8]  = mcause
  a.W(Csrrs(29, CSR_MTVAL, 0));
  a.W(Sd(29, 31, 16));         // [16] = mtval
  a.W(Csrrs(29, CSR_MEPC, 0));
  a.W(Sd(29, 31, 24));         // [24] = mepc
  a.W(Addi(30, 30, 1));
  a.W(Sd(30, 28, 0));
  a.W(CboFlush(28));
  a.W(CboFlush(31));

  // If x26 != 0, clear x26 and return to M-mode at x27
  const uint64_t br_resume = a.pc; a.W(Nop());
  a.W(Addi(26, 0, 0));
  a.W(Jal(0, static_cast<int32_t>(lbl_ret_m - a.pc)));

  const uint64_t lbl_resume = a.pc;
  ram->Write32(br_resume, Beq(26, 0, static_cast<int32_t>(lbl_resume - br_resume)));
  a.W(Addi(29, 29, 4));
  a.W(Csrrw(0, CSR_MEPC, 29));
  a.W(Mret());
}

void EmitEnterPriv(Asm& a, uint32_t mpp, uint64_t entry_pc, uint64_t ret_m_pc) {
  a.Li(27, ret_m_pc);
  a.Li(10, entry_pc);
  a.W(Csrrw(0, CSR_MEPC, 10));
  a.Li(10, (3ULL << 11) | (1ULL << 39));
  a.W(Csrrc(0, CSR_MSTATUS, 10));
  if (mpp != 0) {
    a.Li32(10, (mpp & 3u) << 11);
    a.W(Csrrs(0, CSR_MSTATUS, 10));
  }
  a.W(Mret());
}

void MapSv48_4k(SparseBusMem* ram, uint64_t l3_pa, uint64_t l2_pa, uint64_t l1_pa, uint64_t l0_pa,
                uint64_t va, uint64_t pa, uint64_t flags) {
  const uint64_t vpn3 = (va >> 39) & 0x1FFULL;
  const uint64_t vpn2 = (va >> 30) & 0x1FFULL;
  const uint64_t vpn1 = (va >> 21) & 0x1FFULL;
  const uint64_t vpn0 = (va >> 12) & 0x1FFULL;
  ram->Write64(l3_pa + vpn3 * 8ULL, MakePte(l2_pa, PTE_V));
  ram->Write64(l2_pa + vpn2 * 8ULL, MakePte(l1_pa, PTE_V));
  ram->Write64(l1_pa + vpn1 * 8ULL, MakePte(l0_pa, PTE_V));
  ram->Write64(l0_pa + vpn0 * 8ULL, MakePte(pa, flags));
}

struct RunOpts {
  bool     fast_fetch_en = true;
  bool     load_dbt_pack = false;
  uint64_t max_cycles    = 90000;
};

struct RunResult {
  bool     halted_ok = false;
  uint64_t cycles    = 0;
};

class FetchCoreHarness {
 public:
  FetchCoreHarness() : dut_(std::make_unique<Vw4_chimera_mpu_top>()) {}

  void LoadDbtPack() {
    auto PulseCfg = [&](uint8_t op, uint16_t idx, uint8_t sw, uint64_t data) {
      dut_->chimera_cfg_valid_i   = 1;
      dut_->chimera_cfg_op_i      = op;
      dut_->chimera_cfg_idx_i     = idx;
      dut_->chimera_cfg_subword_i = sw;
      dut_->chimera_cfg_data_i    = data;
      RawTick();
      dut_->chimera_cfg_valid_i   = 0;
    };
    auto PulseXcmd = [&](uint8_t op, uint64_t arg = 0) {
      dut_->chimera_xcmd_valid_i = 1;
      dut_->chimera_xcmd_op_i    = op;
      dut_->chimera_xcmd_arg_i   = arg;
      RawTick();
      dut_->chimera_xcmd_valid_i = 0;
    };

    PulseXcmd(1, 0);
    PulseCfg(3, 0, 0, os_packs_data::dbt_pack::kManifestSw0);
    PulseCfg(3, 0, 1, os_packs_data::dbt_pack::kManifestSw1);
    PulseCfg(3, 0, 2, os_packs_data::dbt_pack::kManifestSw2);
    PulseCfg(3, 0, 3, os_packs_data::dbt_pack::kManifestSw3);
    PulseCfg(5, 0, 0, os_packs_data::dbt_pack::kLutCtrlWord);
    for (const auto& e : os_packs_data::dbt_pack::GetLutEntries()) {
      PulseCfg(4, e.idx, 0, e.sw0);
      PulseCfg(4, e.idx, 1, e.sw1);
      PulseCfg(4, e.idx, 2, e.sw2);
    }
    const auto& pvm = os_packs_data::dbt_pack::GetParseVmProg();
    for (size_t i = 0; i < pvm.size(); ++i) {
      PulseCfg(1, static_cast<uint16_t>(i), 0, pvm[i]);
    }
    for (const auto& t : os_packs_data::dbt_pack::GetTplEntries()) {
      PulseCfg(2, t.idx, 0, t.word);
    }
    PulseXcmd(2, 0);
    PulseXcmd(3, 0);
    for (int i = 0; i < 6; ++i) RawTick();
    PulseXcmd(4, 0);
    for (int i = 0; i < 4; ++i) RawTick();
  }

  RunResult Run(SparseBusMem* ram, const RunOpts& opt) {
    dut_->clk_i                 = 0;
    dut_->rst_ni                = 0;
    dut_->cache_en_i            = 1;
    dut_->fab_dyn_i             = 1;
    dut_->fab_sched_mode_i      = 0;
    dut_->fe_bpu_en_i           = 1;
    dut_->fe_fast_fetch_en_i    = opt.fast_fetch_en ? 1 : 0;
    dut_->ztso_force_en_i       = 0;
    dut_->imem_req_ready_i      = 1;
    dut_->imem_rsp_valid_i      = 0;
    dut_->imem_rsp_rdata_i      = 0;
    dut_->imem_rsp_fault_i      = 0;
    dut_->imem_rsp_id_i         = 0;
    dut_->imem_rsp_epoch_i      = 0;
    dut_->imem_rsp_len_i        = 0;
    dut_->dmem_req_ready_i      = 1;
    dut_->dmem_rsp_valid_i      = 0;
    dut_->dmem_rsp_rdata_i      = 0;
    dut_->dmem_rsp_fault_i      = 0;
    dut_->snoop_inv_valid_i     = 0;
    dut_->snoop_inv_all_i       = 0;
    dut_->snoop_inv_pa_i        = 0;
    dut_->irq_msip_i            = 0;
    dut_->irq_mtip_i            = 0;
    dut_->irq_meip_i            = 0;
    dut_->irq_seip_i            = 0;
    dut_->mtime_i               = 0;
    dut_->pg16k_en_i            = 0;
    dut_->chimera_inj_en_i      = 0;
    dut_->chimera_inj_valid_i   = 0;
    dut_->chimera_inj_count_i   = 0;
    dut_->entropy_seed_i        = 0xA501u;
    dut_->chimera_cfg_valid_i   = 0;
    dut_->chimera_cfg_op_i      = 0;
    dut_->chimera_cfg_idx_i     = 0;
    dut_->chimera_cfg_subword_i = 0;
    dut_->chimera_cfg_data_i    = 0;
    dut_->chimera_xcmd_valid_i  = 0;
    dut_->chimera_xcmd_op_i     = 0;
    dut_->chimera_xcmd_arg_i    = 0;

    for (int i = 0; i < 6; ++i) RawTick();
    dut_->rst_ni = 1;
    for (int i = 0; i < 4; ++i) RawTick();

    if (opt.load_dbt_pack) {
      dut_->imem_req_ready_i = 0;
      dut_->dmem_req_ready_i = 0;
      LoadDbtPack();
    }

    bool     imem_pend  = false;
    uint64_t imem_rdata = 0;
    uint8_t  imem_id    = 0;
    uint8_t  imem_len   = 4;
    uint16_t imem_epoch = 0;

    bool     dmem_pend  = false;
    uint64_t dmem_rdata = 0;

    RunResult res;
    int drain = 0;
    for (uint64_t cyc = 0; cyc < opt.max_cycles; ++cyc) {
      dut_->mtime_i        = cyc;
      dut_->entropy_seed_i = static_cast<uint16_t>(0xA500u | ((cyc * 37u + 13u) & 0xFFu));

      const bool in_rst      = dut_->rst_sync_o != 0;
      dut_->imem_req_ready_i = (!in_rst && !imem_pend) ? 1 : 0;
      dut_->imem_rsp_valid_i = (!in_rst && imem_pend)  ? 1 : 0;
      dut_->imem_rsp_rdata_i = imem_rdata;
      dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i    = imem_id;
      dut_->imem_rsp_epoch_i = imem_epoch;
      dut_->imem_rsp_len_i   = imem_len;

      dut_->dmem_req_ready_i = (!in_rst && !dmem_pend) ? 1 : 0;
      dut_->dmem_rsp_valid_i = (!in_rst && dmem_pend)  ? 1 : 0;
      dut_->dmem_rsp_rdata_i = dmem_rdata;
      dut_->dmem_rsp_fault_i = 0;

      dut_->clk_i = 0;
      dut_->eval();

      if (!in_rst) {
        if (imem_pend && dut_->imem_rsp_valid_i && dut_->imem_rsp_ready_o) {
          imem_pend = false;
        }
        if (!imem_pend && dut_->imem_req_valid_o && dut_->imem_req_ready_i) {
          const uint64_t a = dut_->imem_req_addr_o;
          if (dut_->imem_req_size_o >= 3u) {
            imem_rdata = ram->Read64(a, true);
            imem_len   = 4;
          } else {
            const uint64_t w64 = ram->Read64(a & ~7ULL, true);
            const uint32_t w32 = static_cast<uint32_t>((a & 4ULL) ? (w64 >> 32) : (w64 & 0xFFFFFFFFULL));
            imem_rdata = w32;
            imem_len   = ((w32 & 3u) == 3u) ? 4 : 2;
          }
          imem_id    = dut_->imem_req_id_o;
          imem_epoch = dut_->imem_req_epoch_o;
          imem_pend  = true;
        }

        if (dmem_pend && dut_->dmem_rsp_valid_i && dut_->dmem_rsp_ready_o) {
          dmem_pend = false;
        }
        if (!dmem_pend && dut_->dmem_req_valid_o && dut_->dmem_req_ready_i) {
          const uint64_t a = dut_->dmem_req_addr_o;
          if (dut_->dmem_req_we_o) {
            ram->Write64(a, dut_->dmem_req_wdata_o, dut_->dmem_req_wstrb_o);
            dmem_rdata = 0;
          } else {
            dmem_rdata = ram->Read64(a, false);
          }
          dmem_pend = true;
        }
      }

      dut_->clk_i = 1;
      dut_->eval();
      dut_->clk_i = 0;
      dut_->eval();

      if (ram->tohost() != 0 && ++drain >= 8) {
        res.halted_ok = true;
        res.cycles    = cyc + 1;
        return res;
      }
    }

    std::fprintf(stderr,
                 "  [TIMEOUT] cyc=%llu arch_pc=0x%llx priv=%u traps=%llu last_cause=%llu last_tval=0x%llx\n",
                 (unsigned long long)opt.max_cycles,
                 (unsigned long long)dut_->arch_pc_o,
                 static_cast<unsigned>(dut_->priv_mode_o),
                 (unsigned long long)ram->Peek64(kTrapLog),
                 (unsigned long long)ram->Peek64(kTrapLog + 8),
                 (unsigned long long)ram->Peek64(kTrapLog + 16));
    res.cycles = opt.max_cycles;
    return res;
  }

 private:
  void RawTick() {
    dut_->clk_i = 0;
    dut_->eval();
    dut_->clk_i = 1;
    dut_->eval();
  }

  std::unique_ptr<Vw4_chimera_mpu_top> dut_;
};

int g_pass = 0;
int g_fail = 0;

#define CHECK(cond, fmt, ...) do {                                             \
  if (cond) {                                                                  \
    ++g_pass;                                                                  \
  } else {                                                                     \
    ++g_fail;                                                                  \
    std::fprintf(stderr, "  [FAIL] " fmt "\n", ##__VA_ARGS__);                 \
  }                                                                            \
} while (0)

// ============================================================================
// T1: Native Fetch Final-PA PMP & PMA Execute Auth (Legacy & Fast Fetch)
// ============================================================================
void TestT1_NativeFetchAuth(FetchCoreHarness& h, bool fast_en) {
  std::printf("=== T1%s: Native Fetch (%s) Final-PA PMP + PMA Device + PBMT=IO ===\n",
              fast_en ? "b" : "a", fast_en ? "Fast Line-Buffer" : "Legacy");
  SparseBusMem ram;
  EmitTrapHandler(&ram);

  const uint64_t kL3 = 0x80100000ULL, kL2 = 0x80101000ULL;
  const uint64_t kL1Lo = 0x80102000ULL, kL0Lo = 0x80103000ULL;
  const uint64_t kUOkPa   = 0x80020000ULL;
  const uint64_t kUNoXPa  = 0x80021000ULL;
  const uint64_t kVaDev   = 0x0000000000040000ULL;
  const uint64_t kVaIo    = 0x0000000000041000ULL;

  // Authorized native U-mode code: x15 = 0x55; ecall
  {
    Asm u1{&ram, kUOkPa};
    u1.W(Addi(15, 0, 0x55));
    u1.W(Ecall());
  }
  // Denied native U-mode code (PMP X=0): poison x15 = 0xBAD if ever executed!
  {
    Asm u2{&ram, kUNoXPa};
    u2.Li32(15, 0xBADu);
    u2.W(Ecall());
  }
  // Poison code placed at UART device PA (must NEVER be fetched!)
  {
    Asm ud{&ram, kUartBasePa};
    ud.Li32(15, 0xDEADu);
    ud.W(Ecall());
  }

  MapSv48_4k(&ram, kL3, kL2, kL1Lo, kL0Lo, kVaDev, kUartBasePa, PTE_V | PTE_R | PTE_X | PTE_A | PTE_D);
  MapSv48_4k(&ram, kL3, kL2, kL1Lo, kL0Lo, kVaIo,  kUOkPa,      PTE_V | PTE_R | PTE_X | PTE_A | PTE_D | PTE_PBMT_IO);

  Asm m{&ram, kProgM};
  m.Li(10, kTrapM);
  m.W(Csrrw(0, CSR_MTVEC, 10));
  m.W(Csrrw(0, CSR_MEDELEG, 0));
  m.Li(20, kResBase);

  // PMP0: 4KB NAPOT kUNoXPa -> R|W (X=0 = 0x1B)
  // PMP1: catch-all full PA -> R|W|X (0x1F)
  m.Li(10, Napot4k(kUNoXPa));
  m.W(Csrrw(0, CSR_PMPADDR0, 10));
  m.Li(10, 0x003FFFFFFFFFFFFFULL);
  m.W(Csrrw(0, CSR_PMPADDR1, 10));
  m.Li32(10, 0x00001F1Bu);
  m.W(Csrrw(0, CSR_PMPCFG0, 10));

  // Phase 1: Bare U-mode at kUOkPa (allowed -> x15 = 0x55)
  m.W(Addi(15, 0, 0));
  m.W(Addi(26, 0, 0));
  EmitEnterPriv(m, 0, kUOkPa, 0x80000200ULL);

  // Phase 2: Bare U-mode at kUNoXPa (PMP X=0 -> mcause=1, x15 stays 0!)
  {
    Asm m2{&ram, 0x80000200ULL};
    m2.W(Sd(15, 20, 0)); // [0] = 0x55
    m2.W(Addi(15, 0, 0));
    m2.W(Addi(26, 0, 1));
    EmitEnterPriv(m2, 0, kUNoXPa, 0x80000300ULL);
  }

  // Phase 3: Sv48 S-mode at kVaDev -> kUartBasePa (PMA device -> mcause=1!)
  {
    Asm m3{&ram, 0x80000300ULL};
    m3.W(Sd(15, 20, 8)); // [8] = 0
    m3.Li(10, 1ULL << 62); // menvcfg.PBMTE = 1 so PTE_PBMT_IO translates to pbmt=2'd2!
    m3.W(Csrrw(0, CSR_MENVCFG, 10));
    m3.Li(10, (9ULL << 60) | (kL3 >> 12));
    m3.W(Csrrw(0, CSR_SATP, 10));
    m3.W(SfenceVma(0, 0));
    m3.W(Addi(15, 0, 0));
    m3.W(Addi(26, 0, 1));
    EmitEnterPriv(m3, 1, kVaDev, 0x80000400ULL);
  }

  // Phase 4: Sv48 S-mode at kVaIo -> kUOkPa with PBMT=IO (PMA IO -> mcause=1!)
  {
    Asm m4{&ram, 0x80000400ULL};
    m4.W(Sd(15, 20, 16)); // [16] = 0
    m4.W(Addi(15, 0, 0));
    m4.W(Addi(26, 0, 1));
    EmitEnterPriv(m4, 1, kVaIo, 0x80000500ULL);
  }

  {
    Asm m5{&ram, 0x80000500ULL};
    m5.W(Sd(15, 20, 24)); // [24] = 0
    m5.ExitToHost(1);
  }

  RunOpts opt{};
  opt.fast_fetch_en = fast_en;
  const RunResult r = h.Run(&ram, opt);
  const char* tag = fast_en ? "T1b(Fast)" : "T1a(Legacy)";

  CHECK(r.halted_ok, "%s completed (cycles=%llu)", tag, (unsigned long long)r.cycles);
  CHECK(ram.Peek64(kResBase + 0) == 0x55ULL,
        "%s: allowed U-mode execute succeeded (x15=0x%llx)", tag, (unsigned long long)ram.Peek64(kResBase + 0));
  CHECK(ram.Peek64(kTrapLog + 0) == 3ULL,
        "%s: exact 3 Instruction Access Faults (got %llu)", tag, (unsigned long long)ram.Peek64(kTrapLog + 0));
  CHECK(ram.Peek64(kTrapLog + 8) == 1ULL && ram.Peek64(kTrapLog + 16) == kUNoXPa && ram.Peek64(kResBase + 8) == 0ULL,
        "%s: PMP X=0 raised mcause=1 at kUNoXPa (cause=%llu tval=0x%llx x15=0x%llx)",
        tag, (unsigned long long)ram.Peek64(kTrapLog + 8), (unsigned long long)ram.Peek64(kTrapLog + 16),
        (unsigned long long)ram.Peek64(kResBase + 8));
  CHECK(ram.CountImemInRange(kUNoXPa, kUNoXPa + 0x1000ULL) == 0ULL,
        "%s: ZERO IMEM bus fetches to PMP-denied kUNoXPa (got %llu)",
        tag, (unsigned long long)ram.CountImemInRange(kUNoXPa, kUNoXPa + 0x1000ULL));
  CHECK(ram.Peek64(kTrapLog + 40) == 1ULL && ram.Peek64(kTrapLog + 48) == kVaDev && ram.Peek64(kResBase + 16) == 0ULL,
        "%s: PMA device PA raised mcause=1 at kVaDev (cause=%llu tval=0x%llx)",
        tag, (unsigned long long)ram.Peek64(kTrapLog + 40), (unsigned long long)ram.Peek64(kTrapLog + 48));
  CHECK(ram.CountImemInRange(kUartBasePa, kUartBasePa + 0x1000ULL) == 0ULL,
        "%s: ZERO IMEM bus fetches to PMA-denied UART PA (got %llu)",
        tag, (unsigned long long)ram.CountImemInRange(kUartBasePa, kUartBasePa + 0x1000ULL));
  CHECK(ram.Peek64(kTrapLog + 72) == 1ULL && ram.Peek64(kTrapLog + 80) == kVaIo && ram.Peek64(kResBase + 24) == 0ULL,
        "%s: Svpbmt PBMT=IO raised mcause=1 at kVaIo (cause=%llu tval=0x%llx)",
        tag, (unsigned long long)ram.Peek64(kTrapLog + 72), (unsigned long long)ram.Peek64(kTrapLog + 80));
}

// ============================================================================
// T2: Chimera-VM Bare Mode Pre-Warmed L1I + Dynamic PMP Revoke (No fence.i!)
// ============================================================================
void TestT2_ChimeraVmBarePrewarmedRevoke(FetchCoreHarness& h) {
  std::printf("=== T2: Chimera-VM Bare Pre-Warmed L1I + Dynamic PMP X=1->X=0 Revoke ===\n");
  SparseBusMem ram;
  EmitTrapHandler(&ram);

  const uint64_t kGuestPa = 0x80030000ULL;
  const uint64_t kNextPa  = 0x80031000ULL; // PMP X=0 boundary for clean Phase-A exit
  // dbt_add_f rd=a0(10), rs1=a1(11), rs2=a2(12)
  const uint64_t kDbtAdd  = 0x10ULL | (10ULL << 8) | (11ULL << 16) | (12ULL << 24);
  ram.Write64(kGuestPa + 0xFF8ULL, kDbtAdd);

  Asm m{&ram, kProgM};
  m.Li(10, kTrapM);
  m.W(Csrrw(0, CSR_MTVEC, 10));
  m.W(Csrrw(0, CSR_MEDELEG, 0));
  m.Li(20, kResBase);
  m.W(Csrrw(0, CSR_SATP, 0)); // Bare mode!
  m.W(Csrrw(0, CSR_SSYS_INTERCEPT, 0));
  // Enable Chimera-VM DBT pack mode in U-mode
  m.Li32(10, (static_cast<uint32_t>(os_packs_data::dbt_pack::kModeVal) << 3) | 0x2u);
  m.W(Csrrw(0, CSR_SCFG_CHIMERA, 10));

  // PMP0 = kGuestPa (4KB NAPOT, X=1 = 0x1F)
  // PMP1 = kNextPa  (4KB NAPOT, X=0 = 0x1B)
  // PMP2 = catch-all (X=1 = 0x1F)
  m.Li(10, Napot4k(kGuestPa));
  m.W(Csrrw(0, CSR_PMPADDR0, 10));
  m.Li(10, Napot4k(kNextPa));
  m.W(Csrrw(0, CSR_PMPADDR1, 10));
  m.Li(10, 0x003FFFFFFFFFFFFFULL);
  m.W(Csrrw(0, CSR_PMPADDR2, 10));
  m.Li32(10, 0x001F1B1Fu);
  m.W(Csrrw(0, CSR_PMPCFG0, 10));

  // Phase A: Preload a1=0x12340000, a2=0x5678, a0=0 -> enter U-mode Chimera-VM at kGuestPa+0xFF8!
  m.Li32(11, 0x12340000u);
  m.Li32(12, 0x00005678u);
  m.W(Addi(26, 0, 1));
  m.Li(27, 0x80000240ULL);
  m.Li(14, kGuestPa + 0xFF8ULL);
  m.W(Csrrw(0, CSR_MEPC, 14));
  m.Li(14, (3ULL << 11) | (1ULL << 39));
  m.W(Csrrc(0, CSR_MSTATUS, 14)); // MPP = U (0)
  m.Li32(10, 0);                  // a0 = 0 right before mret!
  m.W(Mret());

  // Phase B at 0x80000240: Save Phase-A a0, revoke PMP0 X=0 WITHOUT fence.i, re-enter kGuestPa+0xFF8!
  {
    Asm m2{&ram, 0x80000240ULL};
    m2.W(Sd(10, 20, 0));           // [0] = 0x12345678 (proves Phase A ran & warmed L1I!)
    m2.Li32(14, 0x001F1B1Bu);      // PMP0 changed 0x1F -> 0x1B (X=0)! NO fence.i!
    m2.W(Csrrw(0, CSR_PMPCFG0, 14));
    m2.W(Addi(26, 0, 1));
    m2.Li(27, 0x80000320ULL);
    m2.Li(14, kGuestPa + 0xFF8ULL);
    m2.W(Csrrw(0, CSR_MEPC, 14));
    m2.Li(14, (3ULL << 11) | (1ULL << 39));
    m2.W(Csrrc(0, CSR_MSTATUS, 14)); // MPP = U
    m2.Li32(10, 0);                  // reset a0 = 0
    m2.W(Mret());
  }

  // Phase C at 0x80000320: Save Phase-B a0 (must remain 0!) & exit
  {
    Asm m3{&ram, 0x80000320ULL};
    m3.W(Sd(10, 20, 8));           // [8] = MUST be 0 (denied pre-warmed L1I!)
    m3.W(Csrrw(0, CSR_SCFG_CHIMERA, 0));
    m3.ExitToHost(1);
  }

  RunOpts opt{};
  opt.fast_fetch_en = true;
  opt.load_dbt_pack = true;
  const RunResult r = h.Run(&ram, opt);

  CHECK(r.halted_ok, "T2 completed (cycles=%llu)", (unsigned long long)r.cycles);
  CHECK(ram.Peek64(kResBase + 0) == 0x12345678ULL,
        "T2a: authorized Bare Chimera-VM executed & warmed L1I (a0=0x%llx)",
        (unsigned long long)ram.Peek64(kResBase + 0));
  CHECK(ram.Peek64(kTrapLog + 0) == 2ULL,
        "T2: exact 2 Instruction Access Faults (got %llu)", (unsigned long long)ram.Peek64(kTrapLog + 0));
  CHECK(ram.Peek64(kTrapLog + 8) == 1ULL && ram.Peek64(kTrapLog + 16) == kNextPa,
        "T2a: cross-page into PMP X=0 raised mcause=1 at kNextPa (cause=%llu tval=0x%llx)",
        (unsigned long long)ram.Peek64(kTrapLog + 8), (unsigned long long)ram.Peek64(kTrapLog + 16));
  CHECK(ram.Peek64(kTrapLog + 40) == 1ULL && ram.Peek64(kTrapLog + 48) == (kGuestPa + 0xFF8ULL) &&
        ram.Peek64(kTrapLog + 56) == (kGuestPa + 0xFF8ULL),
        "T2b: revoked PMP X=0 on pre-warmed L1I raised mcause=1 at kGuestPa+0xFF8 (cause=%llu tval=0x%llx mepc=0x%llx)",
        (unsigned long long)ram.Peek64(kTrapLog + 40), (unsigned long long)ram.Peek64(kTrapLog + 48),
        (unsigned long long)ram.Peek64(kTrapLog + 56));
  CHECK(ram.Peek64(kResBase + 8) == 0ULL,
        "T2b: pre-warmed guest instruction did NOT execute after PMP revoke (a0=0x%llx)",
        (unsigned long long)ram.Peek64(kResBase + 8));
}

// ============================================================================
// T3: Chimera-VM Sv48 Paged ITLB->PA PMP/Sub-Page/PMA/PBMT=IO + Recovery
// ============================================================================
void TestT3_ChimeraVmSv48PmpPmaRecovery(FetchCoreHarness& h) {
  std::printf("=== T3: Chimera-VM Sv48 ITLB->PA PMP + Sub-Page PMP + PMA Device/IO + Recovery ===\n");
  SparseBusMem ram;
  EmitTrapHandler(&ram);

  const uint64_t kL3 = 0x80100000ULL, kL2 = 0x80101000ULL;
  const uint64_t kL1Lo = 0x80102000ULL, kL0Guest = 0x80103000ULL;
  const uint64_t kL1Hi = 0x80105000ULL, kL0Hi = 0x80106000ULL;

  const uint64_t kSCodePa      = 0x80020000ULL;
  const uint64_t kGuestPaOk    = 0x80030000ULL;
  const uint64_t kGuestPaNoX   = 0x80031000ULL;
  const uint64_t kGuestPaSplit = 0x80032000ULL;

  const uint64_t kGuestVaOk    = 0x0000000000400000ULL;
  const uint64_t kGuestVaNoX   = 0x0000000000402000ULL;
  const uint64_t kGuestVaSplit = 0x0000000000404000ULL;
  const uint64_t kGuestVaDev   = 0x0000000000406000ULL;
  const uint64_t kGuestVaIo    = 0x0000000000408000ULL;

  const uint64_t kGF = PTE_V | PTE_R | PTE_X | PTE_U | PTE_A | PTE_D;
  MapSv48_4k(&ram, kL3, kL2, kL1Lo, kL0Guest, kGuestVaOk,    kGuestPaOk,    kGF);
  MapSv48_4k(&ram, kL3, kL2, kL1Lo, kL0Guest, kGuestVaNoX,   kGuestPaNoX,   kGF);
  MapSv48_4k(&ram, kL3, kL2, kL1Lo, kL0Guest, kGuestVaSplit, kGuestPaSplit, kGF);
  MapSv48_4k(&ram, kL3, kL2, kL1Lo, kL0Guest, kGuestVaDev,   kUartBasePa,   kGF);
  MapSv48_4k(&ram, kL3, kL2, kL1Lo, kL0Guest, kGuestVaIo,    kGuestPaOk,    kGF | PTE_PBMT_IO);
  MapSv48_4k(&ram, kL3, kL2, kL1Hi, kL0Hi,    kSCodePa,      kSCodePa,      PTE_V | PTE_R | PTE_X | PTE_A | PTE_D);

  // Guest DBT instruction: dbt_add_f a0(10), a1(11), a2(12)
  const uint64_t kDbtAdd = 0x10ULL | (10ULL << 8) | (11ULL << 16) | (12ULL << 24);
  ram.Write64(kGuestPaOk    + 0xFF8ULL, kDbtAdd); // +0x1000 is unmapped -> cause=12
  ram.Write64(kGuestPaNoX   + 0x000ULL, kDbtAdd); // PMP X=0 -> MUST NEVER EXECUTE!
  ram.Write64(kGuestPaSplit + 0x0F8ULL, kDbtAdd); // First 256B has PMP X=1 -> runs!
  ram.Write64(kGuestPaSplit + 0x100ULL, kDbtAdd); // Second 256B has PMP X=0 -> MUST trap mcause=1!
  ram.Write64(kUartBasePa   + 0x000ULL, kDbtAdd); // PMA device -> MUST NEVER FETCH!

  // Reusable S-mode launcher at kSCodePa: enters U-mode Chimera-VM at sepc = x21,
  // with preloaded a1(x11), a2(x12), and clears a0(x10) = 0!
  {
    Asm s{&ram, kSCodePa};
    s.W(Csrrw(0, CSR_SSYS_INTERCEPT, 0));
    s.Li32(14, (static_cast<uint32_t>(os_packs_data::dbt_pack::kModeVal) << 3) | 0x2u);
    s.W(Csrrw(0, CSR_SCFG_CHIMERA, 14));
    s.W(Addi(26, 0, 1));
    s.W(Csrrw(0, CSR_SEPC, 21));
    s.Li32(14, 1u << 8); // clear SPP -> U-mode
    s.W(Csrrc(0, CSR_SSTATUS, 14));
    s.Li32(10, 0);
    s.W(Sret());
  }

  Asm m{&ram, kProgM};
  m.Li(10, kTrapM);
  m.W(Csrrw(0, CSR_MTVEC, 10));
  m.W(Csrrw(0, CSR_MEDELEG, 0));
  m.Li(20, kResBase);

  // PMP layout (lowest matching entry wins!):
  //   PMP0: 4KB NAPOT kGuestPaNoX             -> R|W (X=0 = 0x1B)
  //   PMP1: 256B NAPOT kGuestPaSplit + 0x000  -> R|W|X (0x1F)
  //   PMP2: 256B NAPOT kGuestPaSplit + 0x100  -> R|W (X=0 = 0x1B)
  //   PMP3: catch-all full PA                 -> R|W|X (0x1F)
  m.Li(10, Napot4k(kGuestPaNoX));
  m.W(Csrrw(0, CSR_PMPADDR0, 10));
  m.Li(10, Napot256(kGuestPaSplit));
  m.W(Csrrw(0, CSR_PMPADDR1, 10));
  m.Li(10, Napot256(kGuestPaSplit + 0x100ULL));
  m.W(Csrrw(0, CSR_PMPADDR2, 10));
  m.Li(10, 0x003FFFFFFFFFFFFFULL);
  m.W(Csrrw(0, CSR_PMPADDR3, 10));
  m.Li32(10, 0x1F1B1F1Bu);
  m.W(Csrrw(0, CSR_PMPCFG0, 10));

  m.Li(10, 1ULL << 62); // menvcfg.PBMTE = 1 so PTE_PBMT_IO translates to pbmt=2'd2!
  m.W(Csrrw(0, CSR_MENVCFG, 10));
  m.Li(10, (9ULL << 60) | (kL3 >> 12)); // Sv48
  m.W(Csrrw(0, CSR_SATP, 10));
  m.W(SfenceVma(0, 0));

  // Subtest 3A: Authorized kGuestVaOk+0xFF8 (runs dbt_add_f -> a0=0x12345678, exits via unmapped cause=12)
  m.Li32(11, 0x12340000u);
  m.Li32(12, 0x00005678u);
  m.Li(21, kGuestVaOk + 0xFF8ULL);
  EmitEnterPriv(m, 1, kSCodePa, 0x80000240ULL);

  // Subtest 3B: PMP-denied kGuestVaNoX -> kGuestPaNoX (expects mcause=1, a0=0)
  {
    Asm m2{&ram, 0x80000240ULL};
    m2.W(Sd(10, 20, 0)); // [0] = 0x12345678
    m2.Li(21, kGuestVaNoX);
    EmitEnterPriv(m2, 1, kSCodePa, 0x80000300ULL);
  }

  // Subtest 3C: Sub-page split PMP kGuestVaSplit+0xF8 (runs at +0xF8 -> a0=0x12345678, traps mcause=1 at +0x100!)
  {
    Asm m3{&ram, 0x80000300ULL};
    m3.W(Sd(10, 20, 8)); // [8] = 0
    m3.Li(21, kGuestVaSplit + 0x0F8ULL);
    EmitEnterPriv(m3, 1, kSCodePa, 0x800003C0ULL);
  }

  // Subtest 3D: PMA device PA kGuestVaDev -> kUartBasePa (expects mcause=1, a0=0)
  {
    Asm m4{&ram, 0x800003C0ULL};
    m4.W(Sd(10, 20, 16)); // [16] = 0x12345678
    m4.Li(21, kGuestVaDev);
    EmitEnterPriv(m4, 1, kSCodePa, 0x80000480ULL);
  }

  // Subtest 3E: PBMT=IO kGuestVaIo -> kGuestPaOk (expects mcause=1, a0=0)
  {
    Asm m5{&ram, 0x80000480ULL};
    m5.W(Sd(10, 20, 24)); // [24] = 0
    m5.Li(21, kGuestVaIo + 0xFF8ULL);
    EmitEnterPriv(m5, 1, kSCodePa, 0x80000540ULL);
  }

  // Subtest 3F: Trap Recovery — re-enter authorized kGuestVaOk+0xFF8 with new operands (0xABCD0000+0xEF)
  {
    Asm m6{&ram, 0x80000540ULL};
    m6.W(Sd(10, 20, 32)); // [32] = 0
    m6.Li32(11, 0xABCD0000u);
    m6.Li32(12, 0x000000EFu);
    m6.Li(21, kGuestVaOk + 0xFF8ULL);
    EmitEnterPriv(m6, 1, kSCodePa, 0x80000600ULL);
  }

  {
    Asm m7{&ram, 0x80000600ULL};
    m7.W(Sd(10, 20, 40)); // [40] = 0xABCD00EF
    m7.W(Csrrw(0, CSR_SCFG_CHIMERA, 0));
    m7.ExitToHost(1);
  }

  RunOpts opt{};
  opt.fast_fetch_en = true;
  opt.load_dbt_pack = true;
  const RunResult r = h.Run(&ram, opt);

  CHECK(r.halted_ok, "T3 completed (cycles=%llu)", (unsigned long long)r.cycles);
  CHECK(ram.Peek64(kTrapLog + 0) == 6ULL,
        "T3: exact 6 traps (cause=12 + 4x mcause=1 + recovery cause=12; got %llu)",
        (unsigned long long)ram.Peek64(kTrapLog + 0));
  // Trap 0: 3A cross-page cause=12
  CHECK(ram.Peek64(kResBase + 0) == 0x12345678ULL &&
        ram.Peek64(kTrapLog + 8) == 12ULL && ram.Peek64(kTrapLog + 16) == (kGuestVaOk + 0x1000ULL),
        "T3a: authorized Sv48 Chimera-VM ran (a0=0x%llx cause=%llu tval=0x%llx)",
        (unsigned long long)ram.Peek64(kResBase + 0),
        (unsigned long long)ram.Peek64(kTrapLog + 8), (unsigned long long)ram.Peek64(kTrapLog + 16));
  // Trap 1: 3B PMP X=0 deny
  CHECK(ram.Peek64(kResBase + 8) == 0ULL &&
        ram.Peek64(kTrapLog + 40) == 1ULL && ram.Peek64(kTrapLog + 48) == kGuestVaNoX,
        "T3b: Sv48 ITLB->PA PMP X=0 raised mcause=1 at kGuestVaNoX (a0=0x%llx cause=%llu tval=0x%llx)",
        (unsigned long long)ram.Peek64(kResBase + 8),
        (unsigned long long)ram.Peek64(kTrapLog + 40), (unsigned long long)ram.Peek64(kTrapLog + 48));
  CHECK(ram.CountImemInRange(kGuestPaNoX, kGuestPaNoX + 0x1000ULL) == 0ULL,
        "T3b: ZERO IMEM bus fetches to PMP-denied kGuestPaNoX (got %llu)",
        (unsigned long long)ram.CountImemInRange(kGuestPaNoX, kGuestPaNoX + 0x1000ULL));
  // Trap 2: 3C sub-page PMP split
  CHECK(ram.Peek64(kResBase + 16) == 0x12345678ULL &&
        ram.Peek64(kTrapLog + 72) == 1ULL && ram.Peek64(kTrapLog + 80) == (kGuestVaSplit + 0x100ULL),
        "T3c: sub-page PMP boundary executed +0xF8 then trapped mcause=1 at +0x100 (a0=0x%llx cause=%llu tval=0x%llx)",
        (unsigned long long)ram.Peek64(kResBase + 16),
        (unsigned long long)ram.Peek64(kTrapLog + 72), (unsigned long long)ram.Peek64(kTrapLog + 80));
  // Trap 3: 3D PMA device deny
  CHECK(ram.Peek64(kResBase + 24) == 0ULL &&
        ram.Peek64(kTrapLog + 104) == 1ULL && ram.Peek64(kTrapLog + 112) == kGuestVaDev,
        "T3d: Sv48 ITLB->PA device UART raised mcause=1 at kGuestVaDev (a0=0x%llx cause=%llu tval=0x%llx)",
        (unsigned long long)ram.Peek64(kResBase + 24),
        (unsigned long long)ram.Peek64(kTrapLog + 104), (unsigned long long)ram.Peek64(kTrapLog + 112));
  CHECK(ram.CountImemInRange(kUartBasePa, kUartBasePa + 0x1000ULL) == 0ULL,
        "T3d: ZERO IMEM bus fetches to PMA-denied UART PA (got %llu)",
        (unsigned long long)ram.CountImemInRange(kUartBasePa, kUartBasePa + 0x1000ULL));
  // Trap 4: 3E PBMT=IO deny
  CHECK(ram.Peek64(kResBase + 32) == 0ULL &&
        ram.Peek64(kTrapLog + 136) == 1ULL && ram.Peek64(kTrapLog + 144) == (kGuestVaIo + 0xFF8ULL),
        "T3e: Sv48 PBMT=IO raised mcause=1 at kGuestVaIo+0xFF8 (a0=0x%llx cause=%llu tval=0x%llx)",
        (unsigned long long)ram.Peek64(kResBase + 32),
        (unsigned long long)ram.Peek64(kTrapLog + 136), (unsigned long long)ram.Peek64(kTrapLog + 144));
  // Trap 5: 3F Trap recovery
  CHECK(ram.Peek64(kResBase + 40) == 0xABCD00EFULL &&
        ram.Peek64(kTrapLog + 168) == 12ULL && ram.Peek64(kTrapLog + 176) == (kGuestVaOk + 0x1000ULL),
        "T3f: trap recovery cleanly resumed authorized Chimera-VM (a0=0x%llx cause=%llu)",
        (unsigned long long)ram.Peek64(kResBase + 40), (unsigned long long)ram.Peek64(kTrapLog + 168));
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  FetchCoreHarness h;
  TestT1_NativeFetchAuth(h, false);
  TestT1_NativeFetchAuth(h, true);
  TestT2_ChimeraVmBarePrewarmedRevoke(h);
  TestT3_ChimeraVmSv48PmpPmaRecovery(h);

  std::printf("tb_w26_core_fetch_pmp: %d PASS, %d FAIL\n", g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}
