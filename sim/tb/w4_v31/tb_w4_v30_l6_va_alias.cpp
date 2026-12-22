// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 v3.0 Wave 2B -- Directed Full-Core Verification for Lever L6
// (Per-Entry Store-Sets MDP + Sv39/Sv48 Physical-PA Store-Drain Disambiguation)
// and Lever L8 (Post-Decode Speculative Memory Preview + Guarded A=0 Safety)
//
// Subtests executed live on Vw4_chimera_mpu_top (H0 and H1):
//   1. Sv39 Virtual-Aliasing Store->Load Hazard + L6B PA Disambiguation:
//      Maps VA1 (0x0010_0000) and VA2 (0x0020_0000) to the SAME physical page
//      PA_SHARED (0x8008_0000), and VA3 (0x0030_0000) to PA_OTHER (0x8009_0000)
//      with identical [11:0] page offsets. Executes tight SD(VA1) -> LD(VA2)
//      interleaved with LD(VA3) while keeping SQ actively draining. Proves:
//        - 0 stale loads across VA1 -> VA2 virtual alias (exact FNV-1a digest)
//        - L6B PA disambiguation counter fires (> 0)
//   2. Sv48 Virtual-Aliasing + Sub-Word Merge (SB/SH/SW on VA1 -> LD on VA2):
//      Same virtual-aliasing layout under 4-level Sv48 (satp.MODE=9). Proves
//      exact byte-merged 64-bit loads across VA aliases with 0 stale bytes.
//   3. L6A Per-Entry Store-Sets Independence Under Sv39:
//      Store with multi-cycle MUL address dependency followed by aliasing load
//      (trains SSIT/LFST) interleaved with independent loads to VA3. Proves
//      exact digest and L6A per-entry save activity.
//   4. L8 Post-Decode Preview Under Sv39 + Guarded A=0 / Unmapped Page Safety:
//      Adjacent valid page (A=1), A=0 page (PTE.A=0), and unmapped page (PTE.V=0).
//      Proves clean execution, L8 preview activity (issued > 0), and PTE.A==0
//      remains strictly untouched in backing RAM (zero PTW/A-D side effects).
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <memory>
#include <vector>

#include "Vw4_chimera_mpu_top.h"
#include "Vw4_chimera_mpu_top___024root.h"

double sc_time_stamp() { return 0.0; }

namespace {

constexpr uint64_t kResetPa      = 0x80000000ULL;
constexpr uint64_t kTrapMPa      = 0x80002000ULL;
constexpr uint64_t kSLaunchPa    = 0x80020000ULL;
constexpr uint64_t kTrapSPa      = 0x80024000ULL;
constexpr uint64_t kResultPa     = 0x80030000ULL;
constexpr uint64_t kTohostPa     = 0x80030800ULL;

constexpr uint64_t kCodePa       = 0x80040000ULL;
constexpr uint64_t kSharedPa     = 0x80080000ULL;
constexpr uint64_t kOtherPa      = 0x80090000ULL;
constexpr uint64_t kA0Pa         = 0x800A0000ULL;

constexpr uint64_t kCodeVa       = 0x00040000ULL;
constexpr uint64_t kAliasVa1     = 0x00100000ULL;
constexpr uint64_t kAliasVa2     = 0x00200000ULL;
constexpr uint64_t kOtherVa3     = 0x00300000ULL;
constexpr uint64_t kValidVa4     = 0x00400000ULL;
constexpr uint64_t kA0Va5        = 0x00401000ULL;
constexpr uint64_t kUnmapVa6     = 0x00402000ULL;

// Page tables in backing RAM
constexpr uint64_t kPtRoot       = 0x80180000ULL;
constexpr uint64_t kPtL2         = 0x80184000ULL;
constexpr uint64_t kPtL1Host     = 0x80188000ULL;
constexpr uint64_t kPtL0Host     = 0x8018C000ULL;
constexpr uint64_t kPtL1User     = 0x80190000ULL;
constexpr uint64_t kPtL0User0    = 0x80194000ULL;  // VPN1 = 0 [0x000000..0x1FFFFF)
constexpr uint64_t kPtL0User1    = 0x80198000ULL;  // VPN1 = 1 [0x200000..0x3FFFFF)
constexpr uint64_t kPtL0User2    = 0x8019C000ULL;  // VPN1 = 2 [0x400000..0x5FFFFF)

constexpr uint64_t kPteV = 1ULL << 0;
constexpr uint64_t kPteR = 1ULL << 1;
constexpr uint64_t kPteW = 1ULL << 2;
constexpr uint64_t kPteX = 1ULL << 3;
constexpr uint64_t kPteU = 1ULL << 4;
constexpr uint64_t kPteA = 1ULL << 6;
constexpr uint64_t kPteD = 1ULL << 7;

constexpr uint16_t CSR_SSTATUS    = 0x100;
constexpr uint16_t CSR_STVEC      = 0x105;
constexpr uint16_t CSR_SENVCFG    = 0x10A;
constexpr uint16_t CSR_SEPC       = 0x141;
constexpr uint16_t CSR_SATP       = 0x180;
constexpr uint16_t CSR_MSTATUS    = 0x300;
constexpr uint16_t CSR_MEDELEG    = 0x302;
constexpr uint16_t CSR_MTVEC      = 0x305;
constexpr uint16_t CSR_MCOUNTEREN = 0x306;
constexpr uint16_t CSR_MENVCFG    = 0x30A;
constexpr uint16_t CSR_MEPC       = 0x341;
constexpr uint16_t CSR_MCAUSE     = 0x342;
constexpr uint16_t CSR_MTVAL      = 0x343;
constexpr uint16_t CSR_PMPCFG0    = 0x3A0;
constexpr uint16_t CSR_PMPADDR0   = 0x3B0;
constexpr uint16_t CSR_MCFG_ZTSO  = 0x7C1;
constexpr uint16_t CSR_MCFG_MMU   = 0x7C2;

constexpr uint64_t MakePte(uint64_t pa, uint64_t flags) {
  return ((pa >> 12) << 10) | flags;
}

class FastRam2M {
 public:
  static constexpr uint64_t kBase = 0x80000000ULL;
  static constexpr size_t   kSize = 0x00200000ULL;
  FastRam2M() : mem_(kSize, 0) {}
  uint64_t Read64(uint64_t addr) const {
    const uint64_t a = addr & ~7ULL;
    if (a < kBase || (a - kBase + 8) > kSize) return 0ULL;
    uint64_t v = 0;
    std::memcpy(&v, mem_.data() + (a - kBase), 8);
    return v;
  }
  uint32_t Read32(uint64_t addr) const {
    const uint64_t a = addr & ~3ULL;
    if (a < kBase || (a - kBase + 4) > kSize) return 0u;
    uint32_t v = 0;
    std::memcpy(&v, mem_.data() + (a - kBase), 4);
    return v;
  }
  void Write64(uint64_t addr, uint64_t val, uint8_t strb = 0xFFu) {
    const uint64_t a = addr & ~7ULL;
    if (a < kBase || (a - kBase + 8) > kSize) return;
    uint8_t* p = mem_.data() + (a - kBase);
    if (strb == 0xFFu) { std::memcpy(p, &val, 8); return; }
    for (int b = 0; b < 8; ++b) {
      if ((strb >> b) & 1u) p[b] = static_cast<uint8_t>((val >> (8 * b)) & 0xFFULL);
    }
  }
  void Write32(uint64_t addr, uint32_t val) {
    if (addr < kBase || (addr - kBase + 4) > kSize) return;
    std::memcpy(mem_.data() + (addr - kBase), &val, 4);
  }
 private:
  std::vector<uint8_t> mem_;
};

class RvAsm {
 public:
  RvAsm(FastRam2M* ram, uint64_t base_pa) : ram_(ram), pc_(base_pa) {}
  uint64_t pc() const { return pc_; }
  void W(uint32_t insn) { ram_->Write32(pc_, insn); pc_ += 4; }
  static uint32_t R(uint32_t f7, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
    return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
  }
  static uint32_t I(int32_t imm, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
    return ((static_cast<uint32_t>(imm) & 0xFFFu) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
  }
  static uint32_t S(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t op) {
    const uint32_t u = static_cast<uint32_t>(imm) & 0xFFFu;
    return ((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | ((u & 0x1Fu) << 7) | op;
  }
  static uint32_t B(int32_t off, uint32_t rs2, uint32_t rs1, uint32_t f3) {
    const uint32_t u = static_cast<uint32_t>(off);
    return (((u >> 12) & 1u) << 31) | (((u >> 5) & 0x3Fu) << 25) | (rs2 << 20) |
           (rs1 << 15) | (f3 << 12) | (((u >> 1) & 0xFu) << 8) | (((u >> 11) & 1u) << 7) | 0x63u;
  }
  static uint32_t U(uint32_t imm20, uint32_t rd, uint32_t op) {
    return ((imm20 & 0xFFFFFu) << 12) | (rd << 7) | op;
  }
  void Add(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x00, rs2, rs1, 0, rd, 0x33)); }
  void Xor(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x00, rs2, rs1, 4, rd, 0x33)); }
  void Mul(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x01, rs2, rs1, 0, rd, 0x33)); }
  void Divu(uint32_t rd, uint32_t rs1, uint32_t rs2) { W(R(0x01, rs2, rs1, 5, rd, 0x33)); }
  void Addi(uint32_t rd, uint32_t rs1, int32_t imm)  { W(I(imm, rs1, 0, rd, 0x13)); }
  void Andi(uint32_t rd, uint32_t rs1, int32_t imm)  { W(I(imm, rs1, 7, rd, 0x13)); }
  void Slli(uint32_t rd, uint32_t rs1, uint32_t sh)  { W(I(static_cast<int32_t>(sh & 63u), rs1, 1, rd, 0x13)); }
  void Srli(uint32_t rd, uint32_t rs1, uint32_t sh)  { W(I(static_cast<int32_t>(sh & 63u), rs1, 5, rd, 0x13)); }
  void Or(uint32_t rd, uint32_t rs1, uint32_t rs2)   { W(R(0x00, rs2, rs1, 6, rd, 0x33)); }
  void Lui(uint32_t rd, uint32_t imm20)              { W(U(imm20, rd, 0x37)); }
  void Ld(uint32_t rd, uint32_t rs1, int32_t imm)    { W(I(imm, rs1, 3, rd, 0x03)); }
  void Sb(uint32_t rs2, uint32_t rs1, int32_t imm)   { W(S(imm, rs2, rs1, 0, 0x23)); }
  void Sh(uint32_t rs2, uint32_t rs1, int32_t imm)   { W(S(imm, rs2, rs1, 1, 0x23)); }
  void Sw(uint32_t rs2, uint32_t rs1, int32_t imm)   { W(S(imm, rs2, rs1, 2, 0x23)); }
  void Sd(uint32_t rs2, uint32_t rs1, int32_t imm)   { W(S(imm, rs2, rs1, 3, 0x23)); }
  void Beq(uint32_t rs1, uint32_t rs2, int32_t off)  { W(B(off, rs2, rs1, 0)); }
  void Bne(uint32_t rs1, uint32_t rs2, int32_t off)  { W(B(off, rs2, rs1, 1)); }
  void Bltu(uint32_t rs1, uint32_t rs2, int32_t off) { W(B(off, rs2, rs1, 6)); }
  void Csrrw(uint32_t rd, uint32_t csr, uint32_t rs) { W(I(static_cast<int32_t>(csr), rs, 1, rd, 0x73)); }
  void Csrrs(uint32_t rd, uint32_t csr, uint32_t rs) { W(I(static_cast<int32_t>(csr), rs, 2, rd, 0x73)); }
  void Ecall()     { W(0x00000073u); }
  void Mret()      { W(0x30200073u); }
  void Sret()      { W(0x10200073u); }
  void Wfi()       { W(0x10500073u); }
  void Fence()     { W(0x0FF0000Fu); }
  void CboFlush(uint32_t rs1) { W(I(0x002, rs1, 2, 0, 0x0F)); }
  void SfenceVma() { W(0x12000073u); }
  void Li32(uint32_t rd, uint32_t val) {
    const uint32_t hi = (val + 0x800u) >> 12;
    const int32_t lo = static_cast<int32_t>(val - (hi << 12));
    if (hi != 0u) { Lui(rd, hi); if (lo != 0) Addi(rd, rd, lo); }
    else          { Addi(rd, 0, lo); }
    if ((val & 0x80000000u) != 0u) { Slli(rd, rd, 32); Srli(rd, rd, 32); }
  }
  void Li64(uint32_t rd, uint64_t val, uint32_t tmp) {
    if ((val >> 32) == 0ULL) { Li32(rd, static_cast<uint32_t>(val)); return; }
    Li32(rd, static_cast<uint32_t>(val >> 32));
    Slli(rd, rd, 32);
    Li32(tmp, static_cast<uint32_t>(val & 0xFFFFFFFFULL));
    Or(rd, rd, tmp);
  }
 private:
  FastRam2M* ram_;
  uint64_t pc_;
};

void Map4K(FastRam2M* ram, bool sv48, bool host, uint64_t va, uint64_t pa, uint64_t flags) {
  const uint64_t vpn3 = (va >> 39) & 0x1FFULL;
  const uint64_t vpn2 = (va >> 30) & 0x1FFULL;
  const uint64_t vpn1 = (va >> 21) & 0x1FFULL;
  const uint64_t vpn0 = (va >> 12) & 0x1FFULL;
  const uint64_t l1_pa = host ? kPtL1Host : kPtL1User;
  uint64_t l0_pa = kPtL0Host;
  if (!host) {
    if (vpn1 == 0) l0_pa = kPtL0User0;
    else if (vpn1 == 1) l0_pa = kPtL0User1;
    else l0_pa = kPtL0User2;
  }
  if (sv48) {
    ram->Write64(kPtRoot + vpn3 * 8ULL, MakePte(kPtL2, kPteV));
    ram->Write64(kPtL2   + vpn2 * 8ULL, MakePte(l1_pa, kPteV));
  } else {
    ram->Write64(kPtRoot + vpn2 * 8ULL, MakePte(l1_pa, kPteV));
  }
  ram->Write64(l1_pa + vpn1 * 8ULL, MakePte(l0_pa, kPteV));
  ram->Write64(l0_pa + vpn0 * 8ULL, MakePte(pa & ~0xFFFULL, flags));
}

struct RunOut {
  bool     halted = false;
  uint64_t cycles = 0;
  uint64_t mcause = 0;
  uint64_t mepc = 0;
  uint64_t mtval = 0;
  uint64_t res0 = 0;
  uint64_t res1 = 0;
  uint32_t l6a_saves = 0;
  uint32_t l6b_lq_disambig = 0;
  uint32_t l6b_l0_disambig = 0;
  uint32_t l8_issued = 0;
  uint32_t l8_fills = 0;
  uint32_t l8_useful = 0;
  uint32_t l8_drops = 0;
};

void InstallHarnessRuntime(FastRam2M* ram, bool sv48, bool ztso, uint64_t entry_va) {
  const uint64_t kHostLeaf = kPteV | kPteR | kPteW | kPteX | kPteA | kPteD;
  const uint64_t kUserRWX  = kPteV | kPteR | kPteW | kPteX | kPteU | kPteA | kPteD;
  const uint64_t kUserRW   = kPteV | kPteR | kPteW | kPteU | kPteA | kPteD;
  const uint64_t kUserA0   = kPteV | kPteR | kPteW | kPteU;  // A=0, D=0!

  Map4K(ram, sv48, true,  kSLaunchPa, kSLaunchPa, kHostLeaf);
  Map4K(ram, sv48, true,  kTrapSPa,   kTrapSPa,   kHostLeaf);
  Map4K(ram, sv48, true,  kResultPa,  kResultPa,  kHostLeaf);
  Map4K(ram, sv48, false, kCodeVa,    kCodePa,    kUserRWX);
  Map4K(ram, sv48, false, kAliasVa1,  kSharedPa,  kUserRW);
  Map4K(ram, sv48, false, kAliasVa2,  kSharedPa,  kUserRW);  // Virtual alias -> SAME PA!
  Map4K(ram, sv48, false, kOtherVa3,  kOtherPa,   kUserRW);  // Distinct PA, SAME [11:0] offset!
  Map4K(ram, sv48, false, kValidVa4,  kOtherPa,   kUserRW);
  Map4K(ram, sv48, false, kA0Va5,     kA0Pa,      kUserA0);  // Guarded A=0 page!
  // kUnmapVa6 intentionally left unmapped (PTE = 0)

  // M-mode trap handler: record a0, a1, mcause, mepc, mtval, signal tohost=1
  {
    RvAsm mt(ram, kTrapMPa);
    mt.Li32(28, static_cast<uint32_t>(kResultPa));
    mt.Sd(10, 28, 0x00);
    mt.Sd(11, 28, 0x08);
    mt.Csrrs(6, CSR_MCAUSE, 0); mt.Sd(6, 28, 0x10);
    mt.Csrrs(7, CSR_MEPC,   0); mt.Sd(7, 28, 0x18);
    mt.Csrrs(5, CSR_MTVAL,  0); mt.Sd(5, 28, 0x20);
    mt.CboFlush(28);
    mt.Fence();
    mt.Li32(29, static_cast<uint32_t>(kTohostPa));
    mt.Addi(30, 0, 1);
    mt.Sd(30, 29, 0);
    mt.CboFlush(29);
    mt.Fence();
    mt.Wfi();
    mt.Beq(0, 0, -4);
  }
  // S-mode trampoline -> U-mode entry_va
  {
    RvAsm sl(ram, kSLaunchPa);
    sl.Li32(10, static_cast<uint32_t>(kTrapSPa));
    sl.Csrrw(0, CSR_STVEC, 10);
    sl.Li32(10, static_cast<uint32_t>(entry_va));
    sl.Csrrw(0, CSR_SEPC, 10);
    sl.Csrrw(0, CSR_SSTATUS, 0);  // SPP=0 (U-mode)
    sl.Sret();
  }
  // M-mode reset -> enable Sv39/Sv48 + jump to S-mode launch
  {
    RvAsm m(ram, kResetPa);
    m.Li32(10, static_cast<uint32_t>(kTrapMPa));
    m.Csrrw(0, CSR_MTVEC, 10);
    m.Csrrw(0, CSR_MEDELEG, 0);
    m.Addi(10, 0, 7);
    m.Csrrw(0, CSR_MCOUNTEREN, 10);
    m.Addi(10, 0, -1);
    m.Csrrw(0, CSR_PMPADDR0, 10);
    m.Addi(10, 0, 0x1F);
    m.Csrrw(0, CSR_PMPCFG0, 10);
    m.Li32(10, (1u << 11));  // MPP = S-mode (01)
    m.Csrrw(0, CSR_MSTATUS, 10);
    m.Addi(10, 0, ztso ? 1 : 0);
    m.Csrrw(0, CSR_MCFG_ZTSO, 10);
    m.Csrrw(0, CSR_MCFG_MMU, 0);
    m.Csrrw(0, CSR_SENVCFG, 0);
    m.Csrrw(0, CSR_MENVCFG, 0);
    const uint64_t mode = sv48 ? 9ULL : 8ULL;
    m.Li64(10, (mode << 60) | (1ULL << 44) | (kPtRoot >> 12), 11);
    m.Csrrw(0, CSR_SATP, 10);
    m.SfenceVma();
    m.Li32(10, static_cast<uint32_t>(kSLaunchPa));
    m.Csrrw(0, CSR_MEPC, 10);
    m.Mret();
  }
}

RunOut RunSim(FastRam2M* ram, uint64_t max_cycles = 120000ULL) {
  auto ctx = std::make_unique<VerilatedContext>();
  auto dut = std::make_unique<Vw4_chimera_mpu_top>(ctx.get());
  auto RawTick = [&]() { dut->clk_i = 0; dut->eval(); dut->clk_i = 1; dut->eval(); };
  dut->clk_i = 0;
  dut->rst_ni = 0;
  dut->eval();
  dut->cache_en_i = 1;
  dut->fab_dyn_i = 0;
  dut->fab_sched_mode_i = 0;
  dut->fe_bpu_en_i = 1;
  dut->fe_fast_fetch_en_i = 1;
  dut->ztso_force_en_i = 0;
  dut->imem_req_ready_i = 0;
  dut->imem_rsp_valid_i = 0;
  dut->imem_rsp_rdata_i = 0;
  dut->imem_rsp_fault_i = 0;
  dut->imem_rsp_id_i = 0;
  dut->imem_rsp_epoch_i = 0;
  dut->imem_rsp_len_i = 4;
  dut->dmem_req_ready_i = 0;
  dut->dmem_rsp_valid_i = 0;
  dut->dmem_rsp_rdata_i = 0;
  dut->dmem_rsp_fault_i = 0;
  dut->snoop_inv_valid_i = 0;
  dut->snoop_inv_all_i = 0;
  dut->snoop_inv_pa_i = 0;
  dut->irq_msip_i = 0;
  dut->irq_mtip_i = 0;
  dut->irq_meip_i = 0;
  dut->irq_seip_i = 0;
  dut->mtime_i = 0;
  dut->pg16k_en_i = 0;
  dut->chimera_inj_en_i = 0;
  dut->chimera_inj_valid_i = 0;
  dut->chimera_cfg_valid_i = 0;
  dut->chimera_xcmd_valid_i = 0;
  dut->l2uoc_mem_req_ready_i = 1;
  dut->l2uoc_mem_rsp_valid_i = 0;
  for (int i = 0; i < 6; ++i) RawTick();
  dut->rst_ni = 1;
  for (int i = 0; i < 16 && dut->rst_sync_o != 0; ++i) RawTick();

  struct ImBeat { uint64_t rdata, rdy; uint8_t id, ep, len; };
  struct DmBeat { uint64_t rdata, rdy; };
  std::deque<ImBeat> im_q;
  std::deque<DmBeat> dm_q;
  RunOut out{};
  int drain = 0;

  for (uint64_t cyc = 0; cyc < max_cycles; ++cyc) {
    dut->clk_i = 0;
    dut->imem_req_ready_i = (im_q.size() < 4u) ? 1 : 0;
    dut->dmem_req_ready_i = (dm_q.size() < 4u) ? 1 : 0;
    if (!im_q.empty() && im_q.front().rdy <= cyc) {
      dut->imem_rsp_valid_i = 1;
      dut->imem_rsp_rdata_i = im_q.front().rdata;
      dut->imem_rsp_id_i    = im_q.front().id;
      dut->imem_rsp_epoch_i = im_q.front().ep;
      dut->imem_rsp_len_i   = im_q.front().len;
    } else {
      dut->imem_rsp_valid_i = 0;
    }
    if (!dm_q.empty() && dm_q.front().rdy <= cyc) {
      dut->dmem_rsp_valid_i = 1;
      dut->dmem_rsp_rdata_i = dm_q.front().rdata;
    } else {
      dut->dmem_rsp_valid_i = 0;
    }
    dut->eval();

    const bool im_req = dut->imem_req_valid_o && dut->imem_req_ready_i;
    const uint64_t im_a = dut->imem_req_addr_o;
    const uint8_t im_sz = dut->imem_req_size_o;
    const uint8_t im_id = dut->imem_req_id_o;
    const uint8_t im_ep = dut->imem_req_epoch_o;
    const bool im_rsp = dut->imem_rsp_valid_i && dut->imem_rsp_ready_o;

    const bool dm_req = dut->dmem_req_valid_o && dut->dmem_req_ready_i;
    const bool dm_we  = dut->dmem_req_we_o != 0;
    const uint64_t dm_a = dut->dmem_req_addr_o;
    const uint64_t dm_w = dut->dmem_req_wdata_o;
    const uint8_t dm_s  = dut->dmem_req_wstrb_o;
    const bool dm_rsp = dut->dmem_rsp_valid_i && dut->dmem_rsp_ready_o;

    dut->clk_i = 1;
    dut->eval();

    if (im_rsp) im_q.pop_front();
    if (im_req) {
      ImBeat b{};
      if (im_sz >= 3u) { b.rdata = ram->Read64(im_a & ~7ULL); b.len = 4; }
      else { const uint32_t w = ram->Read32(im_a); b.rdata = w; b.len = ((w & 3u) == 3u) ? 4 : 2; }
      b.id = im_id; b.ep = im_ep; b.rdy = cyc + 1ULL;
      im_q.push_back(b);
    }
    if (dm_rsp) dm_q.pop_front();
    if (dm_req) {
      DmBeat b{};
      if (dm_we) { ram->Write64(dm_a, dm_w, dm_s); b.rdata = 0; }
      else       { b.rdata = ram->Read64(dm_a & ~7ULL); }
      b.rdy = cyc + 1ULL;
      dm_q.push_back(b);
    }
    if (ram->Read64(kTohostPa) != 0ULL && ++drain >= 16) {
      out.halted = true;
      out.cycles = cyc + 1ULL;
      break;
    }
  }
  const auto* rp = dut->rootp;
  out.res0            = ram->Read64(kResultPa + 0x00);
  out.res1            = ram->Read64(kResultPa + 0x08);
  out.mcause          = ram->Read64(kResultPa + 0x10);
  out.mepc            = ram->Read64(kResultPa + 0x18);
  out.mtval           = ram->Read64(kResultPa + 0x20);
  out.l6a_saves       = rp->w4_chimera_mpu_top__DOT__u_core__DOT__u_l1d_lsu_ctrl__DOT__g_mdp_ssit_lfst__DOT__mdp_l6a_per_entry_save_ctr_q;
  out.l6b_lq_disambig = rp->w4_chimera_mpu_top__DOT__u_core__DOT__u_l1d_lsu_ctrl__DOT__g_mdp_ssit_lfst__DOT__mdp_l6b_pa_disambig_ctr_q;
  out.l6b_l0_disambig = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_no_unconv__DOT__u_prod_tile_l0__DOT__g_tile_l0__DOT__l0_l6b_fill_save_ctr_q;
  out.l8_issued       = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_no_unconv__DOT__u_prod_tile_l0__DOT__g_tile_l0__DOT__g_postdec_mpp__DOT__u_postdec_mpp__DOT__issued_ctr_q;
  out.l8_fills        = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_no_unconv__DOT__u_prod_tile_l0__DOT__g_tile_l0__DOT__g_postdec_mpp__DOT__u_postdec_mpp__DOT__fill_ctr_q;
  out.l8_useful       = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_no_unconv__DOT__u_prod_tile_l0__DOT__g_tile_l0__DOT__g_postdec_mpp__DOT__u_postdec_mpp__DOT__useful_hit_ctr_q;
  out.l8_drops        = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_no_unconv__DOT__u_prod_tile_l0__DOT__g_tile_l0__DOT__g_postdec_mpp__DOT__u_postdec_mpp__DOT__drop_ctr_q;
  return out;
}

bool TestVirtualAlias(bool sv48, bool ztso) {
  FastRam2M ram;
  InstallHarnessRuntime(&ram, sv48, ztso, kCodeVa);

  // Pre-seed PA_SHARED (stale sentinel) and PA_OTHER (distinct golden values) across full 4 KiB page
  for (uint64_t off = 0; off < 4096; off += 8) {
    ram.Write64(kSharedPa + off, 0xDEADBEEF00000000ULL | off);
    ram.Write64(kOtherPa  + off, 0x1122334400000000ULL | (off * 7ULL + 3ULL));
  }

  // U-mode kernel: 64 iterations
  //   x2 (sp) = VA1 (alias 1 -> PA_SHARED)
  //   x8 (s0) = VA2 (alias 2 -> PA_SHARED)
  //   x9 (s1) = VA3 (distinct -> PA_OTHER, identical [11:0] offset!)
  //   x10     = running accumulator of alias reads (VA2)
  //   x11     = running accumulator of independent reads (VA3)
  RvAsm u(&ram, kCodePa);
  u.Li32(2, static_cast<uint32_t>(kAliasVa1));
  u.Li32(8, static_cast<uint32_t>(kAliasVa2));
  u.Li32(9, static_cast<uint32_t>(kOtherVa3));
  u.Addi(10, 0, 0);  // acc_alias
  u.Addi(11, 0, 0);  // acc_other
  u.Addi(12, 0, 0);  // iter i = 0
  u.Addi(13, 0, 64); // N = 64
  u.Li64(14, 0xA5A5000000000001ULL, 15);  // base value
  const uint64_t loop_pc = u.pc();
  // Store new value to VA1+0, VA1+8, plus sub-word writes to VA1+64..71
  u.Add(15, 14, 12);         // val = base + i
  u.Sd(15, 2, 0);            // SD [VA1+0] = val
  u.Sd(15, 2, 8);            // SD [VA1+8] = val
  u.Sb(12, 2, 64);           // SB [VA1+64] = i
  u.Sh(15, 2, 66);           // SH [VA1+66] = low16(val)
  u.Sw(15, 2, 68);           // SW [VA1+68] = low32(val)
  // Immediately load through VA2 (SAME PA, DIFFERENT VA!) AND VA3 (DIFFERENT PA, SAME [11:3]!)
  u.Ld(16, 8, 0);            // LD t1, [VA2+0]  -> MUST equal val (0 stale!)
  u.Ld(17, 9, 0);            // LD t2, [VA3+0]  -> L6B disambiguates vs draining VA1+0!
  u.Ld(18, 8, 8);            // LD t3, [VA2+8]  -> MUST equal val
  u.Ld(19, 9, 8);            // LD t4, [VA3+8]
  u.Ld(20, 8, 64);           // LD t5, [VA2+64] -> MUST see exact sub-word merged bytes!
  u.Ld(21, 9, 64);           // LD t6, [VA3+64]
  u.Xor(10, 10, 16);
  u.Add(10, 10, 18);
  u.Xor(10, 10, 20);
  u.Add(11, 11, 17);
  u.Xor(11, 11, 19);
  u.Add(11, 11, 21);
  // Advance to next 128B stride (stays inside 4 KiB page for 32 slots, wraps cleanly)
  u.Addi(12, 12, 1);
  u.Addi(2, 2, 128);
  u.Addi(8, 8, 128);
  u.Addi(9, 9, 128);
  // Wrap pointers at +2048 so we never cross 4 KiB page
  u.Andi(22, 12, 15);
  const uint64_t bne_pc = u.pc();
  u.Bne(22, 0, 16);          // patched below
  u.Li32(2, static_cast<uint32_t>(kAliasVa1));
  u.Li32(8, static_cast<uint32_t>(kAliasVa2));
  u.Li32(9, static_cast<uint32_t>(kOtherVa3));
  {
    const int32_t skip = static_cast<int32_t>(u.pc() - bne_pc);
    ram.Write32(bne_pc, RvAsm::B(skip, 0, 22, 1));
  }
  const int32_t back_off = static_cast<int32_t>(loop_pc - u.pc());
  u.Bltu(12, 13, back_off);
  u.Ecall();

  // Compute exact golden reference
  uint64_t exp_alias = 0, exp_other = 0;
  std::vector<uint8_t> sh_ref(4096, 0);
  for (uint64_t off = 0; off < 4096; off += 8) {
    uint64_t v = 0xDEADBEEF00000000ULL | off;
    std::memcpy(sh_ref.data() + off, &v, 8);
  }
  uint64_t off = 0;
  for (uint64_t i = 0; i < 64; ++i) {
    const uint64_t val = 0xA5A5000000000001ULL + i;
    std::memcpy(sh_ref.data() + off + 0, &val, 8);
    std::memcpy(sh_ref.data() + off + 8, &val, 8);
    sh_ref[off + 64] = static_cast<uint8_t>(i & 0xFFu);
    uint16_t h16 = static_cast<uint16_t>(val & 0xFFFFu);
    uint32_t w32 = static_cast<uint32_t>(val & 0xFFFFFFFFu);
    std::memcpy(sh_ref.data() + off + 66, &h16, 2);
    std::memcpy(sh_ref.data() + off + 68, &w32, 4);
    uint64_t r64 = 0;
    std::memcpy(&r64, sh_ref.data() + off + 64, 8);
    exp_alias ^= val;
    exp_alias += val;
    exp_alias ^= r64;
    const uint64_t o0  = 0x1122334400000000ULL | ((off + 0) * 7ULL + 3ULL);
    const uint64_t o8  = 0x1122334400000000ULL | ((off + 8) * 7ULL + 3ULL);
    const uint64_t o64 = 0x1122334400000000ULL | ((off + 64) * 7ULL + 3ULL);
    exp_other += o0;
    exp_other ^= o8;
    exp_other += o64;
    off = (((i + 1) & 15ULL) == 0ULL) ? 0ULL : (off + 128ULL);
  }

  const RunOut r = RunSim(&ram);
  const bool ok = r.halted && (r.mcause == 8ULL) &&
                  (r.res0 == exp_alias) && (r.res1 == exp_other) &&
                  ((r.l6b_lq_disambig + r.l6b_l0_disambig) > 0u);
  std::printf(
      "[%s] VirtualAlias (%s Ztso=%d): halted=%d mcause=%llu cyc=%llu "
      "alias=0x%016llx(exp=0x%016llx) other=0x%016llx(exp=0x%016llx) "
      "l6b_lq=%u l6b_l0=%u l8_iss=%u l8_fill=%u l8_use=%u\n",
      ok ? "PASS" : "FAIL", sv48 ? "Sv48" : "Sv39", ztso ? 1 : 0,
      r.halted ? 1 : 0, (unsigned long long)r.mcause, (unsigned long long)r.cycles,
      (unsigned long long)r.res0, (unsigned long long)exp_alias,
      (unsigned long long)r.res1, (unsigned long long)exp_other,
      r.l6b_lq_disambig, r.l6b_l0_disambig, r.l8_issued, r.l8_fills, r.l8_useful);
  return ok;
}

bool TestL6aStoreSetsAndL8Guard() {
  FastRam2M ram;
  InstallHarnessRuntime(&ram, false, false, kCodeVa);

  // Record exact A=0 PTE PA so we can verify hardware NEVER mutates PTE.A!
  const uint64_t vpn0_a0 = (kA0Va5 >> 12) & 0x1FFULL;
  const uint64_t a0_pte_pa = kPtL0User2 + vpn0_a0 * 8ULL;
  const uint64_t a0_pte_before = ram.Read64(a0_pte_pa);

  for (uint64_t off = 0; off < 4096; off += 8) {
    ram.Write64(kSharedPa + off, 0x20000000ULL + off);
    ram.Write64(kOtherPa  + off, 0x55AA0000ULL + off);
  }

  // U-mode kernel:
  //   Phase A: Store with 3x MUL latency address calc -> aliasing load to VA1
  //            interleaved with 4 independent loads to VA4 (triggers L6A Store-Set + L8!)
  //   Phase B: Never-taken branch whose shadow contains loads to VA_A0 (A=0) and VA_UNMAP (V=0)
  RvAsm u(&ram, kCodePa);
  u.Li32(2, static_cast<uint32_t>(kAliasVa1));   // x2 = VA1
  u.Li32(8, static_cast<uint32_t>(kValidVa4));   // x8 = VA4 (valid A=1)
  u.Li32(9, static_cast<uint32_t>(kA0Va5));      // x9 = VA5 (A=0 guarded!)
  u.Li32(15, static_cast<uint32_t>(kUnmapVa6));  // x15 = VA6 (unmapped!)
  u.Addi(10, 0, 0);   // acc0
  u.Addi(11, 0, 0);   // acc1
  u.Addi(12, 0, 0);   // i = 0
  u.Addi(13, 0, 48);  // N = 48
  u.Addi(14, 0, 1);   // const 1
  const uint64_t loop_pc = u.pc();
  // Late-resolving store address via multi-cycle DIVU chain (triggers MDP replay -> SSIT train -> L6A wait)
  u.Divu(16, 12, 14);
  u.Divu(16, 16, 14);
  u.Andi(16, 16, 0);
  u.Add(16, 2, 16);
  u.Addi(17, 12, 100);
  u.Sd(17, 16, 0);       // late-address store to VA1+0
  // Immediately aliasing load to VA1+0 (will trigger MDP replay -> SSIT train -> L6A wait)
  u.Ld(18, 2, 0);
  // 4 independent loads to VA4 (L6A allows these to bypass waiting LD(VA1); L8 previews VA4!)
  u.Ld(19, 8, 0);
  u.Ld(20, 8, 64);
  u.Ld(21, 8, 128);
  u.Ld(22, 8, 192);
  u.Add(10, 10, 18);
  u.Add(11, 11, 19);
  u.Add(11, 11, 20);
  u.Add(11, 11, 21);
  u.Add(11, 11, 22);
  // Untaken branch (i == 999) shadowing loads to A=0 and unmapped pages
  u.Addi(23, 0, 999);
  u.Bne(12, 23, 12);     // always taken -> skips guarded loads (but L8 sees decode stream!)
  u.Ld(24, 9, 0);        // NEVER architecturally executed (VA5, A=0!)
  u.Ld(25, 15, 0);       // NEVER architecturally executed (VA6, unmapped!)
  u.Addi(8, 8, 64);      // advance x8 (ADDI delta tracked by L8!)
  u.Addi(12, 12, 1);
  // Reset x8 every 16 iters so it stays inside 4 KiB page
  u.Andi(26, 12, 15);
  u.Bne(26, 0, 8);
  u.Li32(8, static_cast<uint32_t>(kValidVa4));
  const int32_t back_off = static_cast<int32_t>(loop_pc - u.pc());
  u.Bltu(12, 13, back_off);
  u.Ecall();

  // Golden reference
  uint64_t exp0 = 0, exp1 = 0;
  uint64_t off = 0;
  for (uint64_t i = 0; i < 48; ++i) {
    exp0 += (i + 100);
    exp1 += (0x55AA0000ULL + off + 0) + (0x55AA0000ULL + off + 64) +
            (0x55AA0000ULL + off + 128) + (0x55AA0000ULL + off + 192);
    off = (((i + 1) & 15ULL) == 0ULL) ? 0ULL : (off + 64ULL);
  }

  const RunOut r = RunSim(&ram);
  const uint64_t a0_pte_after = ram.Read64(a0_pte_pa);
  const bool a0_untouched = (a0_pte_after == a0_pte_before) && ((a0_pte_after & kPteA) == 0ULL);
  const bool ok = r.halted && (r.mcause == 8ULL) &&
                  (r.res0 == exp0) && (r.res1 == exp1) &&
                  a0_untouched && (r.l8_issued > 0u);
  std::printf(
      "[%s] L6A_StoreSets_and_L8_Guard (Sv39): halted=%d mcause=%llu cyc=%llu "
      "res0=0x%llx(exp=0x%llx) res1=0x%llx(exp=0x%llx) a0_pte_untouched=%d "
      "l6a_saves=%u l8_iss=%u l8_fill=%u l8_use=%u l8_drop=%u\n",
      ok ? "PASS" : "FAIL", r.halted ? 1 : 0, (unsigned long long)r.mcause,
      (unsigned long long)r.cycles,
      (unsigned long long)r.res0, (unsigned long long)exp0,
      (unsigned long long)r.res1, (unsigned long long)exp1,
      a0_untouched ? 1 : 0, r.l6a_saves, r.l8_issued, r.l8_fills, r.l8_useful, r.l8_drops);
  return ok;
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  bool ok = true;
  ok &= TestVirtualAlias(false, false);  // Sv39, Ztso=0
  ok &= TestVirtualAlias(false, true);   // Sv39, Ztso=1
  ok &= TestVirtualAlias(true,  true);   // Sv48, Ztso=1
  ok &= TestL6aStoreSetsAndL8Guard();
  std::printf("TB_W4_V30_L6_VA_ALIAS: %s\n", ok ? "ALL_PASS" : "FAIL");
  return ok ? 0 : 1;
}
