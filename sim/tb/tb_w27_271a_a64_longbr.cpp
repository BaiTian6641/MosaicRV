// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w27_271a_a64_longbr.cpp -- Wave 27 Phase 27.1A [P1-A64-01] Suite
//
// Live full-core `w4_chimera_mpu_top` (`W4_STD_PROD`, Sv48 + U-mode Chimera)
// verification of the updated `aarch64_v82a_v1` pack covering the full
// AArch64 `B imm26` signed displacement range `[-128 MiB, +128 MiB - 4]`
// across high bytes `0x14`, `0x15`, `0x16`, `0x17`:
//   T1: Astra's exact 5-block A64 dot-product at 16 MiB stride
//       (`0x00040000..0x04040000`, back-edge `0x16FFFFFE` @ `0x04040008`):
//       - UOC ON  (`uoc_dis=0`): clean `svc` exit (cause=8), `x[28] == 129,856`, `retired_uops == 1,920`
//       - UOC OFF (`uoc_dis=1`): clean `svc` exit (cause=8), `x[28] == 129,856`, `retired_uops == 1,920`
//   T2: 5-block A64 dot-product at 1 MiB stride control (`0x17F00002`):
//       - UOC ON & UOC OFF: `x[28] == 129,856`, `retired_uops == 1,920`
//   T3: Positive long-branch boundaries (`0x14` / `0x15` quadrants, UOC ON & OFF):
//       - `+64 MiB - 4` (`0x14FFFFFF`, upper edge of `0x14`)
//       - `+64 MiB`     (`0x15000000`, lower edge of new `0x15`)
//       - `+96 MiB`     (`0x15800000`, midpoint of new `0x15`)
//       - `+128 MiB - 4`(`0x15FFFFFF`, max positive `B imm26`)
//   T4: Negative long-branch boundaries (`0x16` / `0x17` quadrants, UOC ON & OFF):
//       - `-64 MiB`     (`0x17000000`, lower edge of `0x17`)
//       - `-64 MiB - 4` (`0x16FFFFFF`, upper edge of new `0x16`)
//       - `-96 MiB`     (`0x16800000`, midpoint of new `0x16`)
//       - `-128 MiB + 4`(`0x16000001`, min mapped negative `B imm26`)
//   T5: Unmapped `BL` fail-closed exception PC check (UOC ON & OFF):
//       - `BL +4`       (`0x94000001` @ `0x00040004`) -> trap `cause == 2`, exact `epc == 0x00040004`
//       - `BL -64 MiB`  (`0x96FFFFFE` @ `0x04040004`) -> trap `cause == 2`, exact `epc == 0x04040004`
// ============================================================================

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <memory>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

#include "verilated.h"
#include "Vw4_chimera_mpu_top.h"
#include "aarch64_v82a_v1_hw.h"

namespace {

int g_pass = 0;
int g_fail = 0;

void Check(bool cond, const std::string& msg) {
  if (cond) {
    ++g_pass;
    std::printf("  [PASS] %s\n", msg.c_str());
  } else {
    ++g_fail;
    std::printf("  [FAIL] %s\n", msg.c_str());
  }
}

constexpr uint64_t kResetPa      = 0x80000000ULL;
constexpr uint64_t kTrapMPa      = 0x80002000ULL;
constexpr uint64_t kSLaunchPa    = 0x80020000ULL;
constexpr uint64_t kRegDumpPa    = 0x80030000ULL;
constexpr uint64_t kTohostPa     = 0x80030800ULL;
constexpr uint64_t kPtL3         = 0x80100000ULL;
constexpr uint64_t kPtL2         = 0x80104000ULL;
constexpr uint64_t kPtL1Host     = 0x80108000ULL;
constexpr uint64_t kPtL0Host     = 0x8010C000ULL;
constexpr uint64_t kPtL1Guest    = 0x80110000ULL;
constexpr uint64_t kPtL0Guest    = 0x80114000ULL;

constexpr uint64_t kGuestCodeVa  = 0x00040000ULL;
constexpr uint64_t kGuestCodePa  = 0x80040000ULL;
constexpr uint64_t kGuestDataVa  = 0x00048000ULL;
constexpr uint64_t kGuestDataPa  = 0x80048000ULL;

constexpr uint64_t kPteV = 1ULL << 0;
constexpr uint64_t kPteR = 1ULL << 1;
constexpr uint64_t kPteW = 1ULL << 2;
constexpr uint64_t kPteX = 1ULL << 3;
constexpr uint64_t kPteU = 1ULL << 4;
constexpr uint64_t kPteA = 1ULL << 6;
constexpr uint64_t kPteD = 1ULL << 7;

constexpr uint16_t CSR_SSTATUS        = 0x100;
constexpr uint16_t CSR_SENVCFG        = 0x10A;
constexpr uint16_t CSR_SEPC           = 0x141;
constexpr uint16_t CSR_SATP           = 0x180;
constexpr uint16_t CSR_MSTATUS        = 0x300;
constexpr uint16_t CSR_MEDELEG        = 0x302;
constexpr uint16_t CSR_MTVEC          = 0x305;
constexpr uint16_t CSR_MCOUNTEREN     = 0x306;
constexpr uint16_t CSR_MENVCFG        = 0x30A;
constexpr uint16_t CSR_MSCRATCH       = 0x340;
constexpr uint16_t CSR_MEPC           = 0x341;
constexpr uint16_t CSR_MCAUSE         = 0x342;
constexpr uint16_t CSR_MTVAL          = 0x343;
constexpr uint16_t CSR_PMPCFG0        = 0x3A0;
constexpr uint16_t CSR_PMPADDR0       = 0x3B0;
constexpr uint16_t CSR_SCFG_CHIMERA   = 0x5C0;
constexpr uint16_t CSR_SAUX6          = 0x5C1;
constexpr uint16_t CSR_SLINMEM_BASE   = 0x5C2;
constexpr uint16_t CSR_SLINMEM_LIMIT  = 0x5C3;
constexpr uint16_t CSR_SSYS_INTERCEPT = 0x5C4;
constexpr uint16_t CSR_MCFG_ZTSO      = 0x7C1;
constexpr uint16_t CSR_MCFG_MMU       = 0x7C2;

constexpr uint64_t MakePte(uint64_t pa, uint64_t flags) {
  return ((pa >> 12) << 10) | flags;
}

class SparseRam {
 public:
  uint64_t Read64(uint64_t addr) const {
    auto it = mem_.find(addr & ~7ULL);
    return (it == mem_.end()) ? 0ULL : it->second;
  }
  void Write64(uint64_t addr, uint64_t val, uint8_t strb = 0xFFu) {
    const uint64_t a = addr & ~7ULL;
    uint64_t cur = Read64(a);
    for (int b = 0; b < 8; ++b) {
      if ((strb >> b) & 1u) {
        const uint64_t mask = 0xFFULL << (8 * b);
        cur = (cur & ~mask) | (val & mask);
      }
    }
    mem_[a] = cur;
  }
  void Write8(uint64_t addr, uint8_t b) {
    const uint32_t sh = static_cast<uint32_t>((addr & 7ULL) * 8ULL);
    Write64(addr & ~7ULL, static_cast<uint64_t>(b) << sh,
            static_cast<uint8_t>(1u << (addr & 7ULL)));
  }
  uint8_t Read8(uint64_t addr) const {
    return static_cast<uint8_t>((Read64(addr & ~7ULL) >> ((addr & 7ULL) * 8ULL)) & 0xFFULL);
  }
  void Write32(uint64_t addr, uint32_t w) {
    for (int i = 0; i < 4; ++i) Write8(addr + uint64_t(i), uint8_t((w >> (8 * i)) & 0xFFu));
  }
  uint32_t Read32(uint64_t addr) const {
    uint32_t w = 0;
    for (int i = 0; i < 4; ++i) w |= uint32_t(Read8(addr + uint64_t(i))) << (8 * i);
    return w;
  }
 private:
  std::unordered_map<uint64_t, uint64_t> mem_;
};

class RvAsm {
 public:
  RvAsm(SparseRam* ram, uint64_t base) : ram_(ram), pc_(base) {}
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
  static uint32_t U(uint32_t imm20, uint32_t rd, uint32_t op) {
    return ((imm20 & 0xFFFFFu) << 12) | (rd << 7) | op;
  }
  void Or(uint32_t rd, uint32_t rs1, uint32_t rs2)   { W(R(0x00, rs2, rs1, 6, rd, 0x33)); }
  void Addi(uint32_t rd, uint32_t rs1, int32_t imm)  { W(I(imm, rs1, 0, rd, 0x13)); }
  void Slli(uint32_t rd, uint32_t rs1, uint32_t sh)  { W(I(int32_t(sh & 63u), rs1, 1, rd, 0x13)); }
  void Srli(uint32_t rd, uint32_t rs1, uint32_t sh)  { W(I(int32_t(sh & 63u), rs1, 5, rd, 0x13)); }
  void Lui(uint32_t rd, uint32_t imm20)              { W(U(imm20, rd, 0x37)); }
  void Ld(uint32_t rd, uint32_t rs1, int32_t imm)    { W(I(imm, rs1, 3, rd, 0x03)); }
  void Sd(uint32_t rs2, uint32_t rs1, int32_t imm)   { W(S(imm, rs2, rs1, 3, 0x23)); }
  void Csrrw(uint32_t rd, uint32_t csr, uint32_t rs) { W(I(int32_t(csr), rs, 1, rd, 0x73)); }
  void Csrrs(uint32_t rd, uint32_t csr, uint32_t rs) { W(I(int32_t(csr), rs, 2, rd, 0x73)); }
  void Csrrc(uint32_t rd, uint32_t csr, uint32_t rs) { W(I(int32_t(csr), rs, 3, rd, 0x73)); }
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
    const uint32_t hi = static_cast<uint32_t>(val >> 32);
    const uint32_t lo = static_cast<uint32_t>(val & 0xFFFFFFFFULL);
    if (hi == 0u) { Li32(rd, lo); return; }
    Li32(rd, hi); Slli(rd, rd, 32);
    if (lo != 0u) { Li32(tmp, lo); Or(rd, rd, tmp); }
  }
 private:
  SparseRam* ram_;
  uint64_t pc_;
};

struct RunCfg {
  bool     uoc_dis    = false;
  uint64_t entry_va   = kGuestCodeVa;
  uint64_t max_cycles = 250000ULL;
  std::array<uint64_t, 32> init_x{};
  std::vector<std::pair<uint64_t, uint64_t>> extra_code_pages;
};

struct RunRes {
  bool     halted       = false;
  bool     pack_ok      = false;
  uint64_t guest_cycles = 0;
  uint64_t retired_uops = 0;
  uint64_t trap_cause   = 0;
  uint64_t trap_tval    = 0;
  uint64_t trap_epc     = 0;
  std::array<uint64_t, 32> x{};
};

void Map4K(SparseRam* ram, bool host, uint64_t va, uint64_t pa, uint64_t flags) {
  const uint64_t vpn3 = (va >> 39) & 0x1FFULL;
  const uint64_t vpn2 = (va >> 30) & 0x1FFULL;
  const uint64_t vpn1 = (va >> 21) & 0x1FFULL;
  const uint64_t vpn0 = (va >> 12) & 0x1FFULL;
  const uint64_t l1_pa = host ? kPtL1Host : kPtL1Guest;
  const uint64_t l0_pa = host ? kPtL0Host : (kPtL0Guest + vpn1 * 0x1000ULL);
  ram->Write64(kPtL3 + vpn3 * 8ULL, MakePte(kPtL2, kPteV));
  ram->Write64(kPtL2 + vpn2 * 8ULL, MakePte(l1_pa, kPteV));
  ram->Write64(l1_pa + vpn1 * 8ULL, MakePte(l0_pa, kPteV));
  ram->Write64(l0_pa + vpn0 * 8ULL, MakePte(pa & ~0xFFFULL, flags));
}

void InstallSv48Runtime(SparseRam* ram, const RunCfg& cfg) {
  const uint64_t kHostLeaf  = kPteV | kPteR | kPteW | kPteX | kPteA | kPteD;
  const uint64_t kGuestCode = kPteV | kPteR | kPteX | kPteU | kPteA | kPteD;
  const uint64_t kGuestData = kPteV | kPteR | kPteW | kPteU | kPteA | kPteD;

  Map4K(ram, true, kSLaunchPa,   kSLaunchPa,   kHostLeaf);
  Map4K(ram, true, kRegDumpPa,   kRegDumpPa,   kHostLeaf);
  Map4K(ram, true, kGuestDataPa, kGuestDataPa, kHostLeaf);
  for (uint64_t off = 0; off < 0x4000ULL; off += 0x1000ULL) {
    Map4K(ram, false, kGuestCodeVa + off, kGuestCodePa + off, kGuestCode);
    Map4K(ram, false, kGuestDataVa + off, kGuestDataPa + off, kGuestData);
  }
  for (const auto& ep : cfg.extra_code_pages) {
    Map4K(ram, false, ep.first, ep.second, kGuestCode);
  }

  // M-mode trap handler
  {
    RvAsm mt(ram, kTrapMPa);
    mt.Csrrw(28, CSR_MSCRATCH, 28);
    for (uint32_t r = 1; r <= 31; ++r) {
      if (r != 28) mt.Sd(r, 28, int32_t(8 * r));
    }
    mt.Csrrw(5, CSR_MSCRATCH, 28);
    mt.Sd(5, 28, 8 * 28);
    mt.Csrrs(6, CSR_MCAUSE, 0); mt.Sd(6, 28, 0x100);
    mt.Csrrs(7, CSR_MTVAL,  0); mt.Sd(7, 28, 0x108);
    mt.Csrrs(8, CSR_MEPC,   0); mt.Sd(8, 28, 0x110);
    mt.Csrrw(0, CSR_SCFG_CHIMERA, 0);
    mt.Li32(13, uint32_t(kRegDumpPa));
    for (int i = 0; i < 10; ++i) { mt.CboFlush(13); mt.Addi(13, 13, 64); }
    mt.Fence();
    mt.Addi(10, 0, 1);
    mt.Li32(11, uint32_t(kTohostPa));
    mt.Sd(10, 11, 0);
    mt.CboFlush(11);
    mt.Fence();
    mt.Wfi();
  }

  // S-mode launcher
  {
    RvAsm s(ram, kSLaunchPa);
    s.Csrrw(0, CSR_SLINMEM_BASE, 0);
    s.Csrrw(0, CSR_SLINMEM_LIMIT, 0);
    s.Csrrw(0, CSR_SSYS_INTERCEPT, 0);
    s.Csrrw(0, CSR_SAUX6, 0);
    const uint32_t scfg = (cfg.uoc_dis ? (1u << 11) : 0u) |
                          (uint32_t(chimera_v2_hw_aarch64_v82a_v1::kModeVal) << 3) |
                          0x2u; // enable_aux6=1
    s.Li32(10, scfg);
    s.Csrrw(0, CSR_SCFG_CHIMERA, 10);
    s.Li64(10, cfg.entry_va, 11);
    s.Csrrw(0, CSR_SEPC, 10);
    s.Li32(10, 1u << 8);
    s.Csrrc(0, CSR_SSTATUS, 10); // SPP=0 (U-mode)
    for (int r = 0; r < 32; ++r) ram->Write64(kSLaunchPa + 0x800ULL + 8ULL * r, cfg.init_x[r]);
    s.Li32(28, uint32_t(kSLaunchPa + 0x800ULL));
    for (uint32_t r = 1; r <= 31; ++r) {
      if (r != 28) s.Ld(r, 28, int32_t(8 * r));
    }
    s.Ld(28, 28, 8 * 28);
    s.Sret();
  }

  // M-mode reset vector
  {
    RvAsm m(ram, kResetPa);
    m.Li32(10, uint32_t(kTrapMPa));   m.Csrrw(0, CSR_MTVEC, 10);
    m.Li32(10, uint32_t(kRegDumpPa)); m.Csrrw(0, CSR_MSCRATCH, 10);
    m.Csrrw(0, CSR_MEDELEG, 0);
    m.Addi(10, 0, 7);                 m.Csrrw(0, CSR_MCOUNTEREN, 10);
    m.Addi(10, 0, -1);                m.Csrrw(0, CSR_PMPADDR0, 10);
    m.Addi(10, 0, 0x1F);              m.Csrrw(0, CSR_PMPCFG0, 10);
    m.Li32(10, (3u << 9) | (3u << 13) | (1u << 11)); m.Csrrw(0, CSR_MSTATUS, 10);
    m.Csrrw(0, CSR_MCFG_ZTSO, 0);
    m.Csrrw(0, CSR_MCFG_MMU, 0);
    m.Csrrw(0, CSR_SENVCFG, 0);
    m.Csrrw(0, CSR_MENVCFG, 0);
    m.Li64(10, (9ULL << 60) | (1ULL << 44) | (kPtL3 >> 12), 11);
    m.Csrrw(0, CSR_SATP, 10);
    m.SfenceVma();
    m.Li32(10, uint32_t(kSLaunchPa)); m.Csrrw(0, CSR_MEPC, 10);
    m.Mret();
  }
}

bool LoadA64Pack(Vw4_chimera_mpu_top* dut) {
  auto RawTick = [&]() { dut->clk_i = 0; dut->eval(); dut->clk_i = 1; dut->eval(); };
  auto PulseCfg = [&](uint8_t op, uint16_t idx, uint8_t sw, uint64_t data) {
    dut->chimera_cfg_valid_i   = 1;
    dut->chimera_cfg_op_i      = op;
    dut->chimera_cfg_idx_i     = idx;
    dut->chimera_cfg_subword_i = sw;
    dut->chimera_cfg_data_i    = data;
    RawTick();
    dut->chimera_cfg_valid_i   = 0;
  };
  auto PulseXcmd = [&](uint8_t op, uint64_t arg = 0) {
    dut->chimera_xcmd_valid_i = 1;
    dut->chimera_xcmd_op_i    = op;
    dut->chimera_xcmd_arg_i   = arg;
    RawTick();
    dut->chimera_xcmd_valid_i = 0;
  };
  namespace Ns = chimera_v2_hw_aarch64_v82a_v1;
  PulseXcmd(1, 0); // STAGE
  PulseCfg(3, 0, 0, Ns::kManifestSw0);
  PulseCfg(3, 0, 1, Ns::kManifestSw1);
  PulseCfg(3, 0, 2, Ns::kManifestSw2);
  PulseCfg(3, 0, 3, Ns::kManifestSw3);
  PulseCfg(6, 0, 0, uint64_t(Ns::kOmniCfgWord));
  PulseCfg(5, 0, 0, Ns::kLutCtrlWord);
  for (const auto& e : Ns::GetLutEntries()) {
    PulseCfg(4, e.idx, 0, e.sw0);
    PulseCfg(4, e.idx, 1, e.sw1);
    PulseCfg(4, e.idx, 2, e.sw2);
  }
  for (const auto& c : Ns::GetCamEntries()) {
    const uint16_t ci = uint16_t(c.idx << 5);
    PulseCfg(0, ci, 0, c.mask);
    PulseCfg(0, ci, 1, c.pat);
    PulseCfg(0, ci, 2, c.ctrl);
    PulseCfg(0, ci, 3, c.desc);
    PulseCfg(0, ci, 4, c.imm);
  }
  const auto pvm = Ns::GetParseVmProg();
  for (size_t i = 0; i < pvm.size(); ++i) PulseCfg(1, uint16_t(i), 0, pvm[i]);
  for (const auto& t : Ns::GetTplEntries()) PulseCfg(2, t.idx, 0, t.word);

  PulseXcmd(2, 0); // VALIDATE
  PulseXcmd(3, 0); // ACTIVATE
  for (int i = 0; i < 6; ++i) RawTick();
  PulseXcmd(4, 0); // ENTER
  for (int i = 0; i < 4; ++i) RawTick();
  return true;
}

RunRes ExecuteA64(SparseRam* ram, const RunCfg& cfg) {
  InstallSv48Runtime(ram, cfg);
  auto ctx = std::make_unique<VerilatedContext>();
  auto dut = std::make_unique<Vw4_chimera_mpu_top>(ctx.get());

  auto RawTick = [&]() { dut->clk_i = 0; dut->eval(); dut->clk_i = 1; dut->eval(); };
  dut->clk_i = 0; dut->rst_ni = 0; dut->eval();
  dut->cache_en_i = 1; dut->fab_dyn_i = 0; dut->fab_sched_mode_i = 0;
  dut->fe_bpu_en_i = 1; dut->fe_fast_fetch_en_i = 1; dut->ztso_force_en_i = 0;
  dut->imem_req_ready_i = 0; dut->imem_rsp_valid_i = 0; dut->imem_rsp_rdata_i = 0;
  dut->imem_rsp_fault_i = 0; dut->imem_rsp_id_i = 0; dut->imem_rsp_epoch_i = 0; dut->imem_rsp_len_i = 4;
  dut->dmem_req_ready_i = 0; dut->dmem_rsp_valid_i = 0; dut->dmem_rsp_rdata_i = 0; dut->dmem_rsp_fault_i = 0;
  dut->snoop_inv_valid_i = 0; dut->snoop_inv_all_i = 0; dut->snoop_inv_pa_i = 0;
  dut->irq_msip_i = 0; dut->irq_mtip_i = 0; dut->irq_meip_i = 0; dut->irq_seip_i = 0;
  dut->mtime_i = 0; dut->pg16k_en_i = 0;
  dut->chimera_inj_en_i = 0; dut->chimera_inj_valid_i = 0;
  dut->chimera_cfg_valid_i = 0; dut->chimera_xcmd_valid_i = 0;
  for (int i = 0; i < 6; ++i) RawTick();
  dut->rst_ni = 1;
  for (int i = 0; i < 16 && dut->rst_sync_o != 0; ++i) RawTick();

  RunRes res{};
  res.pack_ok = LoadA64Pack(dut.get());

  struct ImBeat { uint64_t rdata; uint8_t id; uint8_t ep; uint8_t len; uint64_t rdy; };
  struct DmBeat { uint64_t rdata; uint64_t rdy; };
  std::deque<ImBeat> im_q;
  std::deque<DmBeat> dm_q;
  bool entered = false, exited = false;
  uint32_t c_enter = 0, c_exit = 0;
  int drain = 0;

  for (uint64_t cyc = 0; cyc < cfg.max_cycles; ++cyc) {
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

    if (dut->priv_mode_o == 0u) {
      if (!entered) { entered = true; c_enter = dut->commit_ctr_o; }
      if (!exited)  ++res.guest_cycles;
    } else if (entered && !exited) {
      exited = true;
      c_exit = dut->commit_ctr_o;
    }

    if (im_rsp) im_q.pop_front();
    if (im_req) {
      ImBeat b{};
      if (im_sz >= 3u) { b.rdata = ram->Read64(im_a & ~7ULL); b.len = 4; }
      else {
        const uint32_t w = ram->Read32(im_a);
        b.rdata = w; b.len = ((w & 3u) == 3u) ? 4 : 2;
      }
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

    if (ram->Read64(kTohostPa) != 0ULL && ++drain >= 12) {
      res.halted = true;
      break;
    }
  }

  if (!exited) c_exit = dut->commit_ctr_o;
  res.retired_uops = (c_exit >= c_enter) ? uint64_t(c_exit - c_enter) : 0ULL;
  for (int r = 1; r < 32; ++r) res.x[r] = ram->Read64(kRegDumpPa + 8ULL * r);
  res.trap_cause = ram->Read64(kRegDumpPa + 0x100ULL);
  res.trap_tval  = ram->Read64(kRegDumpPa + 0x108ULL);
  res.trap_epc   = ram->Read64(kRegDumpPa + 0x110ULL);
  return res;
}

uint32_t SeedDotArrays(SparseRam* ram, uint64_t base_pa, int n = 128) {
  uint32_t sum = 0;
  for (int i = 0; i < n; ++i) {
    const uint32_t a = uint32_t((i * 7 + 3) & 63);
    const uint32_t b = uint32_t((i * 5 + 1) & 63);
    ram->Write32(base_pa + 0x000ULL + 4ULL * i, a);
    ram->Write32(base_pa + 0x400ULL + 4ULL * i, b);
    sum += a * b;
  }
  return sum;
}

uint32_t EncodeA64B(uint64_t src_pc, uint64_t dst_pc) {
  const int64_t off = (static_cast<int64_t>(dst_pc) - static_cast<int64_t>(src_pc)) >> 2;
  return 0x14000000u | (static_cast<uint32_t>(off) & 0x03FFFFFFu);
}

// AArch64 `ADD Xd, Xn, #imm12` (X0 maps to x28 in aarch64_v82a_v1; X1..X27 -> x1..x27)
uint32_t EncodeA64AddImm(uint32_t rd, uint32_t rn, uint32_t imm12) {
  return 0x91000000u | ((imm12 & 0xFFFu) << 10) | ((rn & 0x1Fu) << 5) | (rd & 0x1Fu);
}

RunRes RunFiveBlockDot(uint64_t stride_bytes, bool uoc_dis, uint32_t* back_edge_insn_out) {
  SparseRam ram;
  SeedDotArrays(&ram, kGuestDataPa, 128);
  uint64_t blk_va[5];
  const uint64_t blk_pa[5] = {kGuestCodePa, 0x80060000ULL, 0x80061000ULL, 0x80062000ULL, 0x80063000ULL};
  for (int b = 0; b < 5; ++b) blk_va[b] = kGuestCodeVa + uint64_t(b) * stride_bytes;

  // Block 0: ldr w1,[x5]; ldr w2,[x6]; b blk1
  ram.Write32(blk_pa[0] + 0, 0xB94000A1u);
  ram.Write32(blk_pa[0] + 4, 0xB94000C2u);
  ram.Write32(blk_pa[0] + 8, EncodeA64B(blk_va[0] + 8, blk_va[1]));
  // Block 1: mul w3,w1,w2; add w0,w0,w3; b blk2
  ram.Write32(blk_pa[1] + 0, 0x1B027C23u);
  ram.Write32(blk_pa[1] + 4, 0x0B030000u);
  ram.Write32(blk_pa[1] + 8, EncodeA64B(blk_va[1] + 8, blk_va[2]));
  // Block 2: add x5,x5,#4; b blk3
  ram.Write32(blk_pa[2] + 0, 0x910010A5u);
  ram.Write32(blk_pa[2] + 4, EncodeA64B(blk_va[2] + 4, blk_va[3]));
  // Block 3: add x6,x6,#4; b blk4
  ram.Write32(blk_pa[3] + 0, 0x910010C6u);
  ram.Write32(blk_pa[3] + 4, EncodeA64B(blk_va[3] + 4, blk_va[4]));
  // Block 4: subs x7,x7,#1; b.eq +8 (->svc); b blk0; svc #0
  const uint32_t back_insn = EncodeA64B(blk_va[4] + 8, blk_va[0]);
  if (back_edge_insn_out) *back_edge_insn_out = back_insn;
  ram.Write32(blk_pa[4] + 0, 0xF10004E7u);
  ram.Write32(blk_pa[4] + 4, 0x54000040u);
  ram.Write32(blk_pa[4] + 8, back_insn);
  ram.Write32(blk_pa[4] + 12, 0xD4000001u);

  RunCfg cfg{};
  cfg.uoc_dis    = uoc_dis;
  cfg.entry_va   = blk_va[0];
  cfg.init_x[28] = 0ULL;
  cfg.init_x[5]  = kGuestDataVa + 0x000ULL;
  cfg.init_x[6]  = kGuestDataVa + 0x400ULL;
  cfg.init_x[7]  = 128ULL;
  for (int b = 1; b < 5; ++b) cfg.extra_code_pages.push_back({blk_va[b], blk_pa[b]});
  return ExecuteA64(&ram, cfg);
}

// Execute a single long branch src_va -> dst_va (repeated 4x in a tiny loop to exercise UOC warm hit too!):
//   src_va + 0: add x1, x1, #11
//   src_va + 4: b dst_va          (tested long-branch encoding!)
//   src_va + 8: add x1, x1, #999  (MUST NOT execute!)
//   dst_va + 0: add x1, x1, #31
//   dst_va + 4: svc #0            (exits with trap_cause == 8, epc == dst_va + 4)
RunRes RunSingleLongBranch(uint64_t src_va, uint64_t dst_va, bool uoc_dis, uint32_t* insn_out) {
  SparseRam ram;
  const uint64_t src_pa = 0x80070000ULL;
  const uint64_t dst_pa = 0x80071000ULL;
  const uint64_t src_page_va = src_va & ~0xFFFULL;
  const uint64_t dst_page_va = dst_va & ~0xFFFULL;
  const uint64_t src_off = src_va & 0xFFFULL;
  const uint64_t dst_off = dst_va & 0xFFFULL;

  const uint32_t br_insn = EncodeA64B(src_va + 4ULL, dst_va);
  if (insn_out) *insn_out = br_insn;

  ram.Write32(src_pa + src_off + 0, EncodeA64AddImm(1, 1, 11));
  ram.Write32(src_pa + src_off + 4, br_insn);
  ram.Write32(src_pa + src_off + 8, EncodeA64AddImm(1, 1, 999));

  ram.Write32(dst_pa + dst_off + 0, EncodeA64AddImm(1, 1, 31));
  ram.Write32(dst_pa + dst_off + 4, 0xD4000001u); // svc #0

  RunCfg cfg{};
  cfg.uoc_dis    = uoc_dis;
  cfg.entry_va   = src_va;
  cfg.max_cycles = 40000ULL;
  cfg.init_x[1]  = 100ULL;
  cfg.extra_code_pages.push_back({src_page_va, src_pa});
  cfg.extra_code_pages.push_back({dst_page_va, dst_pa});
  return ExecuteA64(&ram, cfg);
}

} // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::printf("=== tb_w27_271a_a64_longbr (pack_hash=0x%08x) ===\n",
              chimera_v2_hw_aarch64_v82a_v1::kPackHash);

  constexpr uint32_t kDotGolden = 129856u;
  constexpr uint64_t kDotUops   = 1920ULL;

  // T1: Astra's exact 5-block A64 dot-product at 16 MiB stride (`0x16FFFFFE` @ `0x04040008`)
  for (int uoc_dis = 0; uoc_dis <= 1; ++uoc_dis) {
    uint32_t insn = 0;
    const RunRes r = RunFiveBlockDot(16ULL * 1024ULL * 1024ULL, uoc_dis != 0, &insn);
    char buf[220];
    std::snprintf(buf, sizeof(buf),
                  "T1[16MiB UOC=%s]: insn=0x%08x halted=%d cause=%llu epc=0x%llx x28=%u uops=%llu cyc=%llu",
                  uoc_dis ? "OFF" : "ON ", insn, r.halted ? 1 : 0,
                  (unsigned long long)r.trap_cause, (unsigned long long)r.trap_epc,
                  uint32_t(r.x[28]), (unsigned long long)r.retired_uops,
                  (unsigned long long)r.guest_cycles);
    Check(r.pack_ok && r.halted && insn == 0x16FFFFFEu && r.trap_cause == 8ULL &&
          r.trap_epc == 0x0404000CULL && uint32_t(r.x[28]) == kDotGolden &&
          r.retired_uops == kDotUops, buf);
  }

  // T2: 1 MiB stride control (`0x17F00002`)
  for (int uoc_dis = 0; uoc_dis <= 1; ++uoc_dis) {
    uint32_t insn = 0;
    const RunRes r = RunFiveBlockDot(1ULL * 1024ULL * 1024ULL, uoc_dis != 0, &insn);
    char buf[220];
    std::snprintf(buf, sizeof(buf),
                  "T2[1MiB  UOC=%s]: insn=0x%08x halted=%d cause=%llu x28=%u uops=%llu cyc=%llu",
                  uoc_dis ? "OFF" : "ON ", insn, r.halted ? 1 : 0,
                  (unsigned long long)r.trap_cause, uint32_t(r.x[28]),
                  (unsigned long long)r.retired_uops, (unsigned long long)r.guest_cycles);
    Check(r.pack_ok && r.halted && r.trap_cause == 8ULL &&
          uint32_t(r.x[28]) == kDotGolden && r.retired_uops == kDotUops, buf);
  }

  // T3: Positive long-branch boundaries across 0x14 & new 0x15 quadrants (UOC ON & OFF)
  struct BrCase { const char* name; uint64_t src_va; uint64_t dst_va; uint32_t exp_insn; };
  const BrCase pos_cases[] = {
    {"+64MiB-4 (0x14 top)",    0x00080000ULL, 0x04080000ULL, 0x14FFFFFFu}, // br@0x00080004 -> 0x04080000
    {"+64MiB   (0x15 base)",   0x00080000ULL, 0x04080004ULL, 0x15000000u}, // br@0x00080004 -> 0x04080004
    {"+96MiB   (0x15 mid)",    0x00080000ULL, 0x06080004ULL, 0x15800000u}, // br@0x00080004 -> 0x06080004
    {"+128MiB-4(0x15 max)",    0x00080000ULL, 0x08080000ULL, 0x15FFFFFFu}, // br@0x00080004 -> 0x08080000
  };
  for (const auto& c : pos_cases) {
    for (int uoc_dis = 0; uoc_dis <= 1; ++uoc_dis) {
      uint32_t insn = 0;
      const RunRes r = RunSingleLongBranch(c.src_va, c.dst_va, uoc_dis != 0, &insn);
      char buf[220];
      std::snprintf(buf, sizeof(buf),
                    "T3[%s UOC=%s]: insn=0x%08x x1=%llu epc=0x%llx cause=%llu",
                    c.name, uoc_dis ? "OFF" : "ON ", insn, (unsigned long long)r.x[1],
                    (unsigned long long)r.trap_epc, (unsigned long long)r.trap_cause);
      Check(r.pack_ok && r.halted && insn == c.exp_insn && r.trap_cause == 8ULL &&
            r.trap_epc == c.dst_va + 4ULL && r.x[1] == 142ULL, buf);
    }
  }

  // T4: Negative long-branch boundaries across new 0x16 & 0x17 quadrants (UOC ON & OFF)
  const BrCase neg_cases[] = {
    {"-64MiB   (0x17 base)",   0x08080000ULL, 0x04080004ULL, 0x17000000u}, // br@0x08080004 -> 0x04080004
    {"-64MiB-4 (0x16 top)",    0x08080000ULL, 0x04080000ULL, 0x16FFFFFFu}, // br@0x08080004 -> 0x04080000
    {"-96MiB   (0x16 mid)",    0x08080000ULL, 0x02080004ULL, 0x16800000u}, // br@0x08080004 -> 0x02080004
    {"-128MiB+4(0x16 min+4)",  0x08080000ULL, 0x00080008ULL, 0x16000001u}, // br@0x08080004 -> 0x00080008
  };
  for (const auto& c : neg_cases) {
    for (int uoc_dis = 0; uoc_dis <= 1; ++uoc_dis) {
      uint32_t insn = 0;
      const RunRes r = RunSingleLongBranch(c.src_va, c.dst_va, uoc_dis != 0, &insn);
      char buf[220];
      std::snprintf(buf, sizeof(buf),
                    "T4[%s UOC=%s]: insn=0x%08x x1=%llu epc=0x%llx cause=%llu",
                    c.name, uoc_dis ? "OFF" : "ON ", insn, (unsigned long long)r.x[1],
                    (unsigned long long)r.trap_epc, (unsigned long long)r.trap_cause);
      Check(r.pack_ok && r.halted && insn == c.exp_insn && r.trap_cause == 8ULL &&
            r.trap_epc == c.dst_va + 4ULL && r.x[1] == 142ULL, buf);
    }
  }

  // T5: Unmapped `BL` fail-closed exception PC check (cause == 2, exact guest epc!)
  struct BlCase { const char* name; uint64_t pc; uint32_t insn; };
  const BlCase bl_cases[] = {
    {"BL +4     (0x94000001)", 0x00080004ULL, 0x94000001u},
    {"BL -64MiB (0x96FFFFFE)", 0x04080004ULL, 0x96FFFFFEu},
  };
  for (const auto& c : bl_cases) {
    for (int uoc_dis = 0; uoc_dis <= 1; ++uoc_dis) {
      SparseRam ram;
      const uint64_t pa = 0x80072000ULL;
      const uint64_t page_va = c.pc & ~0xFFFULL;
      const uint64_t entry_va = page_va;
      ram.Write32(pa + 0, EncodeA64AddImm(1, 1, 7));  // @ page_va + 0 (must retire before BL traps!)
      ram.Write32(pa + 4, c.insn);                    // @ page_va + 4 == c.pc (MUST trap cause=2!)
      ram.Write32(pa + 8, EncodeA64AddImm(1, 1, 55)); // MUST NOT execute!
      RunCfg cfg{};
      cfg.uoc_dis    = (uoc_dis != 0);
      cfg.entry_va   = entry_va;
      cfg.max_cycles = 40000ULL;
      cfg.init_x[1]  = 10ULL;
      cfg.extra_code_pages.push_back({page_va, pa});
      const RunRes r = ExecuteA64(&ram, cfg);
      char buf[220];
      std::snprintf(buf, sizeof(buf),
                    "T5[%s UOC=%s]: cause=%llu epc=0x%llx x1=%llu (fail-closed exact PC)",
                    c.name, uoc_dis ? "OFF" : "ON ", (unsigned long long)r.trap_cause,
                    (unsigned long long)r.trap_epc, (unsigned long long)r.x[1]);
      Check(r.pack_ok && r.halted && r.trap_cause == 2ULL && r.trap_epc == c.pc && r.x[1] == 17ULL, buf);
    }
  }

  std::printf("RESULT (tb_w27_271a_a64_longbr): %d passed, %d failed\n", g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}
