// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w26_core_svadu_cas.cpp
// Wave 26 Track 2B (P1-CORE-03a) Live Core-Level Svadu Atomic PTE A/D CAS
// Verification on canonical `w4_chimera_mpu_top` (SKU=W4_STD_PROD):
//   T1: Positive Svadu (menvcfg.ADUE=1) atomic 2-beat CAS A/D update for both
//       S-mode load (A=0->1, D=0) and store (A=1, D=0->1); asserts every Svadu
//       PTE beat carries `amo=1, amo_op=AMO_OP_CAS(9), aq=1, rl=1` with zero
//       non-atomic PTE writes.
//   T2: Concurrent peer PTE remap + RSW modification contention (peer hart
//       rewrites leaf PTE PPN=A->B & RSW=2'b11 between walk read and CAS beat):
//       proves core emits ZERO clobbering writes, re-walks from root, preserves
//       peer's PPN=B and RSW=2'b11 while setting A=1, and loads B's sentinel!
//   T3: Concurrent peer PTE invalidation (V=1 -> V=0 + RSW=2'b10 swap cookie):
//       proves core emits ZERO writes (never resurrecting V=1), preserves the
//       invalidated PTE word verbatim, and traps exact Load Page Fault (13).
//   T4: Late concurrent peer snoop invalidation arriving mid-ST_AD_CMP (bus
//       read races ahead of peer write, snoop invalidates PTE cache line):
//       proves `ptw_cas_snoop_hit_c` aborts the CAS write, re-walks from root,
//       preserves peer's PPN=C and RSW=2'b01, and loads C's sentinel!
//   T5: Mandatory Svade (menvcfg.ADUE=0) unbroken: exact cause=13, 0 PTE writes.
//   T6: Instruction-side I-PTW Svadu atomic CAS + concurrent peer RSW contention
//       (A=0 -> A=1 on executable page while preserving peer RSW=2'b11).
//
// Negative Control:
//   Recompiling DUT with `-DMOSAIC_PTW_MUTANT_SVADU_NONATOMIC` MUST FAIL T1-T4
//   and T6 (blind non-atomic write destroys peer PTE remap/RSW & resurrects V=1).
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <memory>
#include <unordered_map>

#include "Vw4_chimera_mpu_top.h"

double sc_time_stamp() { return 0.0; }

namespace {

constexpr uint64_t kProgM       = 0x80000000ULL;
constexpr uint64_t kTrapM       = 0x80004000ULL;
constexpr uint64_t kToHost      = 0x80005000ULL;
constexpr uint64_t kTrapLog     = 0x80005100ULL;
constexpr uint64_t kResBase     = 0x80005800ULL;

constexpr uint32_t CSR_SATP     = 0x180;
constexpr uint32_t CSR_MSTATUS  = 0x300;
constexpr uint32_t CSR_MEDELEG  = 0x302;
constexpr uint32_t CSR_MTVEC    = 0x305;
constexpr uint32_t CSR_MENVCFG  = 0x30A;
constexpr uint32_t CSR_MEPC     = 0x341;
constexpr uint32_t CSR_MCAUSE   = 0x342;
constexpr uint32_t CSR_MTVAL    = 0x343;
constexpr uint32_t CSR_PMPCFG0  = 0x3A0;
constexpr uint32_t CSR_PMPADDR0 = 0x3B0;

constexpr uint64_t PTE_V        = 1ULL << 0;
constexpr uint64_t PTE_R        = 1ULL << 1;
constexpr uint64_t PTE_W        = 1ULL << 2;
constexpr uint64_t PTE_X        = 1ULL << 3;
constexpr uint64_t PTE_A        = 1ULL << 6;
constexpr uint64_t PTE_D        = 1ULL << 7;
constexpr uint64_t PTE_RSW_SH   = 8ULL;

constexpr uint32_t kAmoOpCas    = 9u; // mosaic_uop_pkg::AMO_OP_CAS

constexpr uint64_t MakePte(uint64_t pa, uint64_t flags) {
  return (((pa >> 12) & 0xFFFFFFFFFFFULL) << 10) | flags;
}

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
constexpr uint32_t Fence()                                        { return 0x0FF0000Fu; }
constexpr uint32_t FenceI()                                       { return 0x0000100Fu; }
constexpr uint32_t CboFlush(uint32_t rs1)                         { return EncI(0x002, rs1, 2, 0, 0x0F); }
constexpr uint32_t Nop()                                          { return Addi(0, 0, 0); }

class SparseBusMem {
 public:
  void Clear() {
    words_.clear();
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

  uint64_t Read64(uint64_t addr) const {
    const uint64_t base = addr & ~7ULL;
    auto it = words_.find(base);
    return (it == words_.end()) ? 0ULL : it->second;
  }

  uint64_t tohost() const { return tohost_; }

 private:
  std::unordered_map<uint64_t, uint64_t> words_;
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

void EmitPmpAllowAll(Asm& a) {
  a.Li(10, 0x003FFFFFFFFFFFFFULL);
  a.W(Csrrw(0, CSR_PMPADDR0, 10));
  a.Li32(10, 0x1Fu); // NAPOT | R | W | X
  a.W(Csrrw(0, CSR_PMPCFG0, 10));
}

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
  a.W(Sd(29, 31, 8));
  a.W(Csrrs(29, CSR_MTVAL, 0));
  a.W(Sd(29, 31, 16));
  a.W(Csrrs(29, CSR_MEPC, 0));
  a.W(Sd(29, 31, 24));
  a.W(Addi(30, 30, 1));
  a.W(Sd(30, 28, 0));
  a.W(CboFlush(28));
  a.W(CboFlush(31));

  // If x26 != 0 return to M-mode at x27, else skip faulting insn (+4)
  const uint64_t br_resume = a.pc; a.W(Nop());
  a.W(Addi(26, 0, 0));
  a.W(Jal(0, static_cast<int32_t>(lbl_ret_m - a.pc)));

  const uint64_t lbl_resume = a.pc;
  ram->Write32(br_resume, Beq(26, 0, static_cast<int32_t>(lbl_resume - br_resume)));
  a.W(Addi(29, 29, 4));
  a.W(Csrrw(0, CSR_MEPC, 29));
  a.W(Mret());
}

void EmitEnterS(Asm& a, uint64_t s_entry, uint64_t ret_m_pc) {
  a.Li(27, ret_m_pc);
  a.Li(10, s_entry);
  a.W(Csrrw(0, CSR_MEPC, 10));
  a.Li(10, (3ULL << 11) | (1ULL << 39));
  a.W(Csrrc(0, CSR_MSTATUS, 10));
  a.Li32(10, 0x0800);
  a.W(Csrrs(0, CSR_MSTATUS, 10));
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

enum class PeerMode {
  kNone,
  kMutateAfterOrdRead,   // Peer mutates watched PTE right after 1st ordinary (!we && !amo) read
  kSnoopDuringCasCmp,    // Peer pulses snoop_inv on watched PTE during 1st ST_AD_CMP response & mutates RAM
};

struct WatchCfg {
  uint64_t pte_pa          = 0;
  PeerMode mode            = PeerMode::kNone;
  uint64_t peer_new_pte    = 0;
  uint64_t max_cycles      = 80000;
};

struct WatchStats {
  bool     halted_ok          = false;
  uint64_t cycles             = 0;
  uint64_t ord_reads          = 0;
  uint64_t cas_cmp_reads      = 0;
  uint64_t cas_writes         = 0;
  uint64_t nonatomic_writes   = 0;
  uint64_t peer_injections    = 0;
  uint64_t clobber_writes     = 0;
  uint64_t last_written_pte   = 0;
};

class SvaduCoreHarness {
 public:
  SvaduCoreHarness() : dut_(std::make_unique<Vw4_chimera_mpu_top>()) {}

  WatchStats Run(SparseBusMem* ram, const WatchCfg& cfg) {
    dut_->clk_i                 = 0;
    dut_->rst_ni                = 0;
    dut_->cache_en_i            = 1;
    dut_->fab_dyn_i             = 1;
    dut_->fab_sched_mode_i      = 0;
    dut_->fe_bpu_en_i           = 1;
    dut_->fe_fast_fetch_en_i    = 1;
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

    bool     imem_pend  = false;
    uint64_t imem_rdata = 0;
    uint8_t  imem_id    = 0;
    uint8_t  imem_len   = 4;
    uint16_t imem_epoch = 0;

    bool     dmem_pend  = false;
    uint64_t dmem_rdata = 0;

    bool     peer_mutated      = false;
    bool     pulse_snoop_next  = false;

    WatchStats st;
    int drain = 0;

    for (uint64_t cyc = 0; cyc < cfg.max_cycles; ++cyc) {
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

      // Snoop pulse aligned with the ST_AD_CMP response cycle (or peer mutation cycle)
      dut_->snoop_inv_valid_i = (!in_rst && pulse_snoop_next) ? 1 : 0;
      dut_->snoop_inv_all_i   = 0;
      dut_->snoop_inv_pa_i    = pulse_snoop_next ? cfg.pte_pa : 0ULL;
      pulse_snoop_next        = false;

      dut_->clk_i = 0;
      dut_->eval();

      if (!in_rst) {
        if (imem_pend && dut_->imem_rsp_valid_i && dut_->imem_rsp_ready_o) {
          imem_pend = false;
        }
        if (!imem_pend && dut_->imem_req_valid_o && dut_->imem_req_ready_i) {
          const uint64_t a = dut_->imem_req_addr_o;
          if (dut_->imem_req_size_o >= 3u) {
            imem_rdata = ram->Read64(a);
            imem_len   = 4;
          } else {
            const uint64_t w64 = ram->Read64(a & ~7ULL);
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
          const uint64_t a     = dut_->dmem_req_addr_o;
          const bool     we    = dut_->dmem_req_we_o != 0;
          const bool     amo   = dut_->dmem_req_amo_o != 0;
          const uint32_t amoOp = dut_->dmem_req_amo_op_o;
          const bool     aq    = dut_->dmem_req_aq_o != 0;
          const bool     rl    = dut_->dmem_req_rl_o != 0;
          const bool     isCas = amo && (amoOp == kAmoOpCas) && aq && rl;
          const bool     watch = (cfg.pte_pa != 0) && ((a & ~7ULL) == (cfg.pte_pa & ~7ULL));

          if (we) {
            const uint64_t wdata = dut_->dmem_req_wdata_o;
            if (watch) {
              st.last_written_pte = wdata;
              if (isCas) st.cas_writes++;
              else       st.nonatomic_writes++;
              if (peer_mutated) {
                // Any write after peer mutation MUST preserve peer's V/PPN/RSW bits!
                const uint64_t kPeerMask = ~static_cast<uint64_t>(PTE_A | PTE_D);
                if ((cfg.peer_new_pte & PTE_V) == 0ULL ||
                    ((wdata & kPeerMask) != (cfg.peer_new_pte & kPeerMask))) {
                  st.clobber_writes++;
                }
              }
            }
            ram->Write64(a, wdata, dut_->dmem_req_wstrb_o);
            dmem_rdata = 0;
          } else {
            dmem_rdata = ram->Read64(a);
            if (watch) {
              if (isCas) {
                st.cas_cmp_reads++;
                if (cfg.mode == PeerMode::kSnoopDuringCasCmp && !peer_mutated) {
                  // Bus read returns pre-mutation PTE, while peer hart concurrently writes
                  // new PTE and broadcasts coherence snoop on the response cycle!
                  ram->Write64(cfg.pte_pa, cfg.peer_new_pte);
                  peer_mutated     = true;
                  pulse_snoop_next = true;
                  st.peer_injections++;
                }
              } else {
                st.ord_reads++;
                if (cfg.mode == PeerMode::kMutateAfterOrdRead && !peer_mutated) {
                  // Peer hart modifies RAM[pte_pa] AFTER ordinary leaf read returns old PTE
                  // and BEFORE Svadu ST_AD_CMP (or mutant blind write) arrives!
                  ram->Write64(cfg.pte_pa, cfg.peer_new_pte);
                  peer_mutated = true;
                  st.peer_injections++;
                }
              }
            }
          }
          dmem_pend = true;
        }
      }

      dut_->clk_i = 1;
      dut_->eval();
      dut_->clk_i = 0;
      dut_->eval();

      if (ram->tohost() != 0 && ++drain >= 8) {
        st.halted_ok = true;
        st.cycles    = cyc + 1;
        return st;
      }
    }

    std::fprintf(stderr,
                 "  [TIMEOUT] cyc=%llu arch_pc=0x%llx priv=%u traps=%llu cause=%llu\n",
                 (unsigned long long)cfg.max_cycles,
                 (unsigned long long)dut_->arch_pc_o,
                 static_cast<unsigned>(dut_->priv_mode_o),
                 (unsigned long long)ram->Read64(kTrapLog),
                 (unsigned long long)ram->Read64(kTrapLog + 8));
    st.cycles = cfg.max_cycles;
    return st;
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
// T1: Positive Svadu Atomic CAS (Load A=0->1, Store D=0->1) + Bus AMO_OP_CAS
// ============================================================================
void TestT1_PositiveAtomicCas(SvaduCoreHarness& h) {
  std::printf("=== T1: Svadu Positive Atomic 2-Beat CAS A/D Update ===\n");
  SparseBusMem ram;
  EmitTrapHandler(&ram);

  const uint64_t kL3 = 0x80100000ULL, kL2 = 0x80101000ULL, kL1Hi = 0x80102000ULL;
  const uint64_t kL0Code = 0x80103000ULL, kL1Lo = 0x80104000ULL, kL0Data = 0x80105000ULL;
  const uint64_t kSCodePa = 0x80020000ULL;
  const uint64_t kDataPa  = 0x80021000ULL;
  const uint64_t kDataVa  = 0x0000000000020000ULL;

  ram.Write64(kDataPa, 0xCAFEBABE11223344ULL);
  MapSv48_4k(&ram, kL3, kL2, kL1Hi, kL0Code, kSCodePa, kSCodePa, PTE_V | PTE_R | PTE_X | PTE_A | PTE_D);
  MapSv48_4k(&ram, kL3, kL2, kL1Lo, kL0Data, kDataVa,  kDataPa,  PTE_V | PTE_R | PTE_W); // A=0, D=0
  const uint64_t kDataPtePa = kL0Data + ((kDataVa >> 12) & 0x1FFULL) * 8ULL;

  {
    Asm s1{&ram, kSCodePa};
    s1.Li(10, kDataVa);
    s1.W(Ld(11, 10, 0));
    s1.W(Ecall());
  }
  {
    Asm s2{&ram, kSCodePa + 0x40};
    s2.Li(10, kDataVa);
    s2.Li(12, 0x0123456789ABCDEFULL);
    s2.W(Sd(12, 10, 0));
    s2.W(Fence());
    s2.W(Ecall());
  }

  Asm m{&ram, kProgM};
  m.Li(10, kTrapM);
  m.W(Csrrw(0, CSR_MTVEC, 10));
  m.W(Csrrw(0, CSR_MEDELEG, 0));
  EmitPmpAllowAll(m);
  m.W(Addi(26, 0, 0));
  m.Li(20, kResBase);
  m.Li(10, 1ULL << 61); // menvcfg.ADUE = 1
  m.W(Csrrw(0, CSR_MENVCFG, 10));
  m.Li(10, (9ULL << 60) | (kL3 >> 12)); // Sv48
  m.W(Csrrw(0, CSR_SATP, 10));
  m.W(SfenceVma(0, 0));
  EmitEnterS(m, kSCodePa, 0x80000200ULL);

  {
    Asm m2{&ram, 0x80000200ULL};
    m2.W(Sd(11, 20, 0));
    m2.Li(10, kDataPtePa);
    m2.W(Ld(13, 10, 0));
    m2.W(Sd(13, 20, 8)); // PTE after load: A=1, D=0
    EmitEnterS(m2, kSCodePa + 0x40, 0x80000300ULL);
  }
  {
    Asm m3{&ram, 0x80000300ULL};
    m3.Li(10, kDataPtePa);
    m3.W(Ld(13, 10, 0));
    m3.W(Sd(13, 20, 16)); // PTE after store: A=1, D=1
    m3.Li(10, kDataPa);
    m3.W(Ld(14, 10, 0));
    m3.W(Sd(14, 20, 24));
    m3.ExitToHost(1);
  }

  WatchCfg cfg{};
  cfg.pte_pa = kDataPtePa;
  cfg.mode   = PeerMode::kNone;
  const WatchStats st = h.Run(&ram, cfg);

  CHECK(st.halted_ok, "T1 completed (cycles=%llu)", (unsigned long long)st.cycles);
  CHECK(ram.Read64(kTrapLog) == 0ULL, "T1: zero traps (got %llu)", (unsigned long long)ram.Read64(kTrapLog));
  CHECK(st.cas_cmp_reads >= 2ULL && st.cas_writes == 2ULL && st.nonatomic_writes == 0ULL,
        "T1: all Svadu PTE updates used 2-beat AMO_OP_CAS (cmp=%llu cas_wr=%llu nonatom_wr=%llu)",
        (unsigned long long)st.cas_cmp_reads, (unsigned long long)st.cas_writes, (unsigned long long)st.nonatomic_writes);
  CHECK(ram.Read64(kResBase + 0) == 0xCAFEBABE11223344ULL,
        "T1: S-mode load value exact (0x%llx)", (unsigned long long)ram.Read64(kResBase + 0));
  CHECK((ram.Read64(kResBase + 8) & (PTE_A | PTE_D)) == PTE_A,
        "T1: coherent PTE after load has A=1,D=0 (0x%llx)", (unsigned long long)ram.Read64(kResBase + 8));
  CHECK((ram.Read64(kResBase + 16) & (PTE_A | PTE_D)) == (PTE_A | PTE_D),
        "T1: coherent PTE after store has A=1,D=1 (0x%llx)", (unsigned long long)ram.Read64(kResBase + 16));
  CHECK(ram.Read64(kResBase + 24) == 0x0123456789ABCDEFULL,
        "T1: S-mode store wrote RAM exact (0x%llx)", (unsigned long long)ram.Read64(kResBase + 24));
}

// ============================================================================
// T2: Concurrent Peer PTE Remap (PA_A -> PA_B) + RSW=2'b11 Contention
// ============================================================================
void TestT2_PeerRemapContention(SvaduCoreHarness& h) {
  std::printf("=== T2: Concurrent Peer PTE Remap + RSW Contention (Re-Walk Preserves Peer Mod) ===\n");
  SparseBusMem ram;
  EmitTrapHandler(&ram);

  const uint64_t kL3 = 0x80100000ULL, kL2 = 0x80101000ULL, kL1Hi = 0x80102000ULL;
  const uint64_t kL0Code = 0x80103000ULL, kL1Lo = 0x80104000ULL, kL0Data = 0x80105000ULL;
  const uint64_t kSCodePa = 0x80020000ULL;
  const uint64_t kDataPaA = 0x80021000ULL;
  const uint64_t kDataPaB = 0x80022000ULL;
  const uint64_t kDataVa  = 0x0000000000020000ULL;

  ram.Write64(kDataPaA, 0xAAAA111122223333ULL);
  ram.Write64(kDataPaB, 0xBBBB444455556666ULL);
  MapSv48_4k(&ram, kL3, kL2, kL1Hi, kL0Code, kSCodePa, kSCodePa, PTE_V | PTE_R | PTE_X | PTE_A | PTE_D);
  MapSv48_4k(&ram, kL3, kL2, kL1Lo, kL0Data, kDataVa,  kDataPaA, PTE_V | PTE_R | PTE_W); // Initial A=0, RSW=0
  const uint64_t kDataPtePa = kL0Data + ((kDataVa >> 12) & 0x1FFULL) * 8ULL;
  const uint64_t kPeerPteB  = MakePte(kDataPaB, PTE_V | PTE_R | PTE_W | (3ULL << PTE_RSW_SH)); // PPN=B, RSW=3, A=0

  {
    Asm s1{&ram, kSCodePa};
    s1.Li(10, kDataVa);
    s1.W(Ld(11, 10, 0));
    s1.W(Ecall());
  }

  Asm m{&ram, kProgM};
  m.Li(10, kTrapM);
  m.W(Csrrw(0, CSR_MTVEC, 10));
  m.W(Csrrw(0, CSR_MEDELEG, 0));
  EmitPmpAllowAll(m);
  m.W(Addi(26, 0, 0));
  m.Li(20, kResBase);
  m.Li(10, 1ULL << 61); // ADUE=1
  m.W(Csrrw(0, CSR_MENVCFG, 10));
  m.Li(10, (9ULL << 60) | (kL3 >> 12));
  m.W(Csrrw(0, CSR_SATP, 10));
  m.W(SfenceVma(0, 0));
  EmitEnterS(m, kSCodePa, 0x80000200ULL);

  {
    Asm m2{&ram, 0x80000200ULL};
    m2.W(Sd(11, 20, 0));
    m2.Li(10, kDataPtePa);
    m2.W(Ld(13, 10, 0));
    m2.W(Sd(13, 20, 8));
    m2.ExitToHost(1);
  }

  WatchCfg cfg{};
  cfg.pte_pa       = kDataPtePa;
  cfg.mode         = PeerMode::kMutateAfterOrdRead;
  cfg.peer_new_pte = kPeerPteB;
  const WatchStats st = h.Run(&ram, cfg);

  const uint64_t expected_final_pte = kPeerPteB | PTE_A;
  CHECK(st.halted_ok, "T2 completed (cycles=%llu)", (unsigned long long)st.cycles);
  CHECK(st.peer_injections == 1ULL, "T2: peer contention injected once (got %llu)", (unsigned long long)st.peer_injections);
  CHECK(st.clobber_writes == 0ULL && st.nonatomic_writes == 0ULL,
        "T2: ZERO clobbering/non-atomic writes on peer remap (clobber=%llu nonatom=%llu)",
        (unsigned long long)st.clobber_writes, (unsigned long long)st.nonatomic_writes);
  CHECK(st.cas_cmp_reads >= 2ULL && st.cas_writes == 1ULL,
        "T2: CAS retried after mismatch then committed once (cmp=%llu cas_wr=%llu)",
        (unsigned long long)st.cas_cmp_reads, (unsigned long long)st.cas_writes);
  CHECK(ram.Read64(kDataPtePa) == expected_final_pte && ram.Read64(kResBase + 8) == expected_final_pte,
        "T2: final PTE preserved peer PPN=B & RSW=3 with A=1 (ram=0x%llx cpu=0x%llx exp=0x%llx)",
        (unsigned long long)ram.Read64(kDataPtePa), (unsigned long long)ram.Read64(kResBase + 8),
        (unsigned long long)expected_final_pte);
  CHECK(ram.Read64(kResBase + 0) == 0xBBBB444455556666ULL,
        "T2: S-mode load observed peer's remapped page B (got 0x%llx)",
        (unsigned long long)ram.Read64(kResBase + 0));
}

// ============================================================================
// T3: Concurrent Peer PTE Invalidation (V=1 -> V=0 + RSW=2'b10)
// ============================================================================
void TestT3_PeerInvalidateContention(SvaduCoreHarness& h) {
  std::printf("=== T3: Concurrent Peer PTE Invalidation (V=1 -> V=0 Never Resurrected) ===\n");
  SparseBusMem ram;
  EmitTrapHandler(&ram);

  const uint64_t kL3 = 0x80100000ULL, kL2 = 0x80101000ULL, kL1Hi = 0x80102000ULL;
  const uint64_t kL0Code = 0x80103000ULL, kL1Lo = 0x80104000ULL, kL0Data = 0x80105000ULL;
  const uint64_t kSCodePa = 0x80020000ULL;
  const uint64_t kDataPaA = 0x80021000ULL;
  const uint64_t kDataVa  = 0x0000000000020000ULL;

  ram.Write64(kDataPaA, 0xAAAA111122223333ULL);
  MapSv48_4k(&ram, kL3, kL2, kL1Hi, kL0Code, kSCodePa, kSCodePa, PTE_V | PTE_R | PTE_X | PTE_A | PTE_D);
  MapSv48_4k(&ram, kL3, kL2, kL1Lo, kL0Data, kDataVa,  kDataPaA, PTE_V | PTE_R | PTE_W);
  const uint64_t kDataPtePa = kL0Data + ((kDataVa >> 12) & 0x1FFULL) * 8ULL;
  const uint64_t kPeerUnmap = (0x12345ULL << 10) | (2ULL << PTE_RSW_SH); // V=0, RSW=2, swap cookie

  {
    Asm s1{&ram, kSCodePa};
    s1.Li(10, kDataVa);
    s1.W(Addi(11, 0, 0));
    s1.W(Ld(11, 10, 0)); // Expects cause=13 after peer unmaps PTE!
    s1.W(Ecall());
  }

  Asm m{&ram, kProgM};
  m.Li(10, kTrapM);
  m.W(Csrrw(0, CSR_MTVEC, 10));
  m.W(Csrrw(0, CSR_MEDELEG, 0));
  EmitPmpAllowAll(m);
  m.W(Addi(26, 0, 1)); // On cause=13 trap, jump directly to M-mode at x27
  m.Li(20, kResBase);
  m.Li(10, 1ULL << 61); // ADUE=1
  m.W(Csrrw(0, CSR_MENVCFG, 10));
  m.Li(10, (9ULL << 60) | (kL3 >> 12));
  m.W(Csrrw(0, CSR_SATP, 10));
  m.W(SfenceVma(0, 0));
  EmitEnterS(m, kSCodePa, 0x80000200ULL);

  {
    Asm m2{&ram, 0x80000200ULL};
    m2.W(Sd(11, 20, 0));
    m2.ExitToHost(1);
  }

  WatchCfg cfg{};
  cfg.pte_pa       = kDataPtePa;
  cfg.mode         = PeerMode::kMutateAfterOrdRead;
  cfg.peer_new_pte = kPeerUnmap;
  const WatchStats st = h.Run(&ram, cfg);

  CHECK(st.halted_ok, "T3 completed (cycles=%llu)", (unsigned long long)st.cycles);
  CHECK(st.peer_injections == 1ULL, "T3: peer unmap injected once");
  CHECK(st.cas_writes == 0ULL && st.nonatomic_writes == 0ULL && st.clobber_writes == 0ULL,
        "T3: ZERO writes to invalidated PTE (cas_wr=%llu nonatom=%llu clobber=%llu)",
        (unsigned long long)st.cas_writes, (unsigned long long)st.nonatomic_writes, (unsigned long long)st.clobber_writes);
  CHECK(ram.Read64(kDataPtePa) == kPeerUnmap,
        "T3: unmapped PTE (V=0, RSW=2) preserved verbatim, never resurrected (got 0x%llx exp 0x%llx)",
        (unsigned long long)ram.Read64(kDataPtePa), (unsigned long long)kPeerUnmap);
  CHECK(ram.Read64(kTrapLog + 0) == 1ULL && ram.Read64(kTrapLog + 8) == 13ULL &&
        ram.Read64(kTrapLog + 16) == kDataVa,
        "T3: raised exact Load Page Fault cause=13 at kDataVa (cnt=%llu cause=%llu tval=0x%llx)",
        (unsigned long long)ram.Read64(kTrapLog + 0), (unsigned long long)ram.Read64(kTrapLog + 8),
        (unsigned long long)ram.Read64(kTrapLog + 16));
  CHECK(ram.Read64(kResBase + 0) == 0ULL,
        "T3: destination register untouched after fault (got 0x%llx)", (unsigned long long)ram.Read64(kResBase + 0));
}

// ============================================================================
// T4: Late Peer Snoop Invalidation Mid-ST_AD_CMP (Raced Read Aborted by Snoop)
// ============================================================================
void TestT4_SnoopMidCasAbort(SvaduCoreHarness& h) {
  std::printf("=== T4: Concurrent Peer Snoop Mid-ST_AD_CMP Aborts Locked Write & Re-Walks ===\n");
  SparseBusMem ram;
  EmitTrapHandler(&ram);

  const uint64_t kL3 = 0x80100000ULL, kL2 = 0x80101000ULL, kL1Hi = 0x80102000ULL;
  const uint64_t kL0Code = 0x80103000ULL, kL1Lo = 0x80104000ULL, kL0Data = 0x80105000ULL;
  const uint64_t kSCodePa = 0x80020000ULL;
  const uint64_t kDataPaA = 0x80021000ULL;
  const uint64_t kDataPaC = 0x80023000ULL;
  const uint64_t kDataVa  = 0x0000000000020000ULL;

  ram.Write64(kDataPaA, 0xAAAA111122223333ULL);
  ram.Write64(kDataPaC, 0xCCCC777788889999ULL);
  MapSv48_4k(&ram, kL3, kL2, kL1Hi, kL0Code, kSCodePa, kSCodePa, PTE_V | PTE_R | PTE_X | PTE_A | PTE_D);
  MapSv48_4k(&ram, kL3, kL2, kL1Lo, kL0Data, kDataVa,  kDataPaA, PTE_V | PTE_R | PTE_W);
  const uint64_t kDataPtePa = kL0Data + ((kDataVa >> 12) & 0x1FFULL) * 8ULL;
  const uint64_t kPeerPteC  = MakePte(kDataPaC, PTE_V | PTE_R | PTE_W | (1ULL << PTE_RSW_SH)); // PPN=C, RSW=1, A=0

  {
    Asm s1{&ram, kSCodePa};
    s1.Li(10, kDataVa);
    s1.W(Ld(11, 10, 0));
    s1.W(Ecall());
  }

  Asm m{&ram, kProgM};
  m.Li(10, kTrapM);
  m.W(Csrrw(0, CSR_MTVEC, 10));
  m.W(Csrrw(0, CSR_MEDELEG, 0));
  EmitPmpAllowAll(m);
  m.W(Addi(26, 0, 0));
  m.Li(20, kResBase);
  m.Li(10, 1ULL << 61); // ADUE=1
  m.W(Csrrw(0, CSR_MENVCFG, 10));
  m.Li(10, (9ULL << 60) | (kL3 >> 12));
  m.W(Csrrw(0, CSR_SATP, 10));
  m.W(SfenceVma(0, 0));
  EmitEnterS(m, kSCodePa, 0x80000200ULL);

  {
    Asm m2{&ram, 0x80000200ULL};
    m2.W(Sd(11, 20, 0));
    m2.Li(10, kDataPtePa);
    m2.W(Ld(13, 10, 0));
    m2.W(Sd(13, 20, 8));
    m2.ExitToHost(1);
  }

  WatchCfg cfg{};
  cfg.pte_pa       = kDataPtePa;
  cfg.mode         = PeerMode::kSnoopDuringCasCmp;
  cfg.peer_new_pte = kPeerPteC;
  const WatchStats st = h.Run(&ram, cfg);

  const uint64_t expected_final_pte = kPeerPteC | PTE_A;
  CHECK(st.halted_ok, "T4 completed (cycles=%llu)", (unsigned long long)st.cycles);
  CHECK(st.peer_injections == 1ULL && st.cas_cmp_reads >= 2ULL,
        "T4: mid-ST_AD_CMP snoop fired & caused CAS re-walk (inj=%llu cmp=%llu)",
        (unsigned long long)st.peer_injections, (unsigned long long)st.cas_cmp_reads);
  CHECK(st.clobber_writes == 0ULL && st.nonatomic_writes == 0ULL && st.cas_writes == 1ULL,
        "T4: ZERO clobbering writes; single clean CAS write on new PTE (clob=%llu nonatom=%llu cas_wr=%llu)",
        (unsigned long long)st.clobber_writes, (unsigned long long)st.nonatomic_writes, (unsigned long long)st.cas_writes);
  CHECK(ram.Read64(kDataPtePa) == expected_final_pte && ram.Read64(kResBase + 8) == expected_final_pte,
        "T4: final PTE preserved peer PPN=C & RSW=1 with A=1 (ram=0x%llx cpu=0x%llx exp=0x%llx)",
        (unsigned long long)ram.Read64(kDataPtePa), (unsigned long long)ram.Read64(kResBase + 8),
        (unsigned long long)expected_final_pte);
  CHECK(ram.Read64(kResBase + 0) == 0xCCCC777788889999ULL,
        "T4: S-mode load observed peer's page C sentinel (got 0x%llx)",
        (unsigned long long)ram.Read64(kResBase + 0));
}

// ============================================================================
// T5: Mandatory Svade (menvcfg.ADUE=0) Preserved Intact
// ============================================================================
void TestT5_MandatorySvade(SvaduCoreHarness& h) {
  std::printf("=== T5: Mandatory Svade (menvcfg.ADUE=0) Preserved Intact ===\n");
  SparseBusMem ram;
  EmitTrapHandler(&ram);

  const uint64_t kL3 = 0x80100000ULL, kL2 = 0x80101000ULL, kL1Hi = 0x80102000ULL;
  const uint64_t kL0Code = 0x80103000ULL, kL1Lo = 0x80104000ULL, kL0Data = 0x80105000ULL;
  const uint64_t kSCodePa = 0x80020000ULL;
  const uint64_t kDataPa  = 0x80021000ULL;
  const uint64_t kDataVa  = 0x0000000000020000ULL;

  ram.Write64(kDataPa, 0xCAFEBABE11223344ULL);
  MapSv48_4k(&ram, kL3, kL2, kL1Hi, kL0Code, kSCodePa, kSCodePa, PTE_V | PTE_R | PTE_X | PTE_A | PTE_D);
  MapSv48_4k(&ram, kL3, kL2, kL1Lo, kL0Data, kDataVa,  kDataPa,  PTE_V | PTE_R | PTE_W); // A=0, D=0
  const uint64_t kDataPtePa = kL0Data + ((kDataVa >> 12) & 0x1FFULL) * 8ULL;

  {
    Asm s1{&ram, kSCodePa};
    s1.Li(10, kDataVa);
    s1.W(Ld(11, 10, 0));
    s1.W(Ecall());
  }

  Asm m{&ram, kProgM};
  m.Li(10, kTrapM);
  m.W(Csrrw(0, CSR_MTVEC, 10));
  m.W(Csrrw(0, CSR_MEDELEG, 0));
  EmitPmpAllowAll(m);
  m.W(Addi(26, 0, 1));
  m.Li(20, kResBase);
  m.W(Csrrw(0, CSR_MENVCFG, 0)); // ADUE = 0 (Svade)
  m.Li(10, (9ULL << 60) | (kL3 >> 12));
  m.W(Csrrw(0, CSR_SATP, 10));
  m.W(SfenceVma(0, 0));
  EmitEnterS(m, kSCodePa, 0x80000200ULL);

  {
    Asm m2{&ram, 0x80000200ULL};
    m2.ExitToHost(1);
  }

  WatchCfg cfg{};
  cfg.pte_pa = kDataPtePa;
  cfg.mode   = PeerMode::kNone;
  const WatchStats st = h.Run(&ram, cfg);

  CHECK(st.halted_ok, "T5 completed (cycles=%llu)", (unsigned long long)st.cycles);
  CHECK(st.cas_cmp_reads == 0ULL && st.cas_writes == 0ULL && st.nonatomic_writes == 0ULL,
        "T5: Svade (ADUE=0) issued ZERO CAS or write beats (cmp=%llu wr=%llu)",
        (unsigned long long)st.cas_cmp_reads, (unsigned long long)(st.cas_writes + st.nonatomic_writes));
  CHECK((ram.Read64(kDataPtePa) & (PTE_A | PTE_D)) == 0ULL,
        "T5: Svade left A=0,D=0 intact (0x%llx)", (unsigned long long)ram.Read64(kDataPtePa));
  CHECK(ram.Read64(kTrapLog + 0) == 1ULL && ram.Read64(kTrapLog + 8) == 13ULL,
        "T5: Svade raised exact Load Page Fault cause=13 (cnt=%llu cause=%llu)",
        (unsigned long long)ram.Read64(kTrapLog + 0), (unsigned long long)ram.Read64(kTrapLog + 8));
}

// ============================================================================
// T6: I-PTW Svadu Atomic CAS + Concurrent Peer RSW Modification Contention
// ============================================================================
void TestT6_IptwSvaduContention(SvaduCoreHarness& h) {
  std::printf("=== T6: I-PTW Svadu Atomic CAS + Concurrent Peer RSW Modification ===\n");
  SparseBusMem ram;
  EmitTrapHandler(&ram);

  const uint64_t kL3 = 0x80100000ULL, kL2 = 0x80101000ULL, kL1Hi = 0x80102000ULL;
  const uint64_t kL0Code = 0x80103000ULL;
  const uint64_t kSCodePaA = 0x80020000ULL;
  const uint64_t kSCodePaB = 0x80024000ULL;
  const uint64_t kSCodeVa  = 0x80020000ULL;

  // Code page A returns 0x1111; peer's remapped code page B returns 0x2222!
  {
    Asm sa{&ram, kSCodePaA};
    sa.Li32(11, 0x1111u);
    sa.W(Ecall());
  }
  {
    Asm sb{&ram, kSCodePaB};
    sb.Li32(11, 0x2222u);
    sb.W(Ecall());
  }

  MapSv48_4k(&ram, kL3, kL2, kL1Hi, kL0Code, kSCodeVa, kSCodePaA, PTE_V | PTE_R | PTE_X); // A=0!
  const uint64_t kExecPtePa = kL0Code + ((kSCodeVa >> 12) & 0x1FFULL) * 8ULL;
  const uint64_t kPeerExecB = MakePte(kSCodePaB, PTE_V | PTE_R | PTE_X | (3ULL << PTE_RSW_SH)); // PPN=B, RSW=3, A=0

  Asm m{&ram, kProgM};
  m.Li(10, kTrapM);
  m.W(Csrrw(0, CSR_MTVEC, 10));
  m.W(Csrrw(0, CSR_MEDELEG, 0));
  EmitPmpAllowAll(m);
  m.W(Addi(26, 0, 0));
  m.Li(20, kResBase);
  m.Li(10, 1ULL << 61); // ADUE=1
  m.W(Csrrw(0, CSR_MENVCFG, 10));
  m.Li(10, (9ULL << 60) | (kL3 >> 12));
  m.W(Csrrw(0, CSR_SATP, 10));
  m.W(SfenceVma(0, 0));
  EmitEnterS(m, kSCodeVa, 0x80000200ULL);

  {
    Asm m2{&ram, 0x80000200ULL};
    m2.W(Sd(11, 20, 0));
    m2.ExitToHost(1);
  }

  WatchCfg cfg{};
  cfg.pte_pa       = kExecPtePa;
  cfg.mode         = PeerMode::kMutateAfterOrdRead;
  cfg.peer_new_pte = kPeerExecB;
  const WatchStats st = h.Run(&ram, cfg);

  const uint64_t expected_final_pte = kPeerExecB | PTE_A;
  CHECK(st.halted_ok, "T6 completed (cycles=%llu)", (unsigned long long)st.cycles);
  CHECK(st.peer_injections == 1ULL && st.clobber_writes == 0ULL && st.nonatomic_writes == 0ULL,
        "T6: I-PTW emitted ZERO clobber/non-atomic writes (inj=%llu clob=%llu nonatom=%llu)",
        (unsigned long long)st.peer_injections, (unsigned long long)st.clobber_writes, (unsigned long long)st.nonatomic_writes);
  CHECK(st.cas_cmp_reads >= 2ULL && st.cas_writes == 1ULL,
        "T6: I-PTW retried CAS after mismatch & committed once (cmp=%llu cas_wr=%llu)",
        (unsigned long long)st.cas_cmp_reads, (unsigned long long)st.cas_writes);
  CHECK(ram.Read64(kExecPtePa) == expected_final_pte,
        "T6: I-PTW final PTE preserved peer PPN=B & RSW=3 with A=1 (got 0x%llx exp 0x%llx)",
        (unsigned long long)ram.Read64(kExecPtePa), (unsigned long long)expected_final_pte);
  CHECK(ram.Read64(kResBase + 0) == 0x2222ULL,
        "T6: S-mode executed peer's remapped code page B (x11=0x%llx)",
        (unsigned long long)ram.Read64(kResBase + 0));
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  SvaduCoreHarness h;
  TestT1_PositiveAtomicCas(h);
  TestT2_PeerRemapContention(h);
  TestT3_PeerInvalidateContention(h);
  TestT4_SnoopMidCasAbort(h);
  TestT5_MandatorySvade(h);
  TestT6_IptwSvaduContention(h);

  std::printf("tb_w26_core_svadu_cas: %d PASS, %d FAIL\n", g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}
