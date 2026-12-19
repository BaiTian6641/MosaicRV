// SPDX-License-Identifier: Apache-2.0
// W4 v2.7.1 Permanent SMC Coherence Hostile Red-Team Regression Suite
// Verifies closure of RTL-P0-1, RTL-P0-2, RTL-P0-3, RTL-P0-4 (Vec + AMO own-CL
// exact-once + self-patch), and RTL-P0-5 on real Verilator RTL (USE_ICS55_HARD_SRAM=0 & 1).
#include <verilated.h>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <memory>
#include <string>
#include <vector>

#include "Vw4_chimera_mpu_top.h"
#include "Vw4_chimera_mpu_top___024root.h"
#include "aarch64_omni_v2_hw.h"
#include "x86_64_omni_v2_hw.h"
#if __has_include("x86_64_modern_v1_hw.h")
#include "x86_64_modern_v1_hw.h"
#define W4_HAS_X64_MODERN_V1 1
#else
#define W4_HAS_X64_MODERN_V1 0
#endif

double sc_time_stamp() { return 0.0; }

namespace {

constexpr uint64_t kResetPa      = 0x80000000ULL;
constexpr uint64_t kTrapMPa      = 0x80002000ULL;
constexpr uint64_t kSLaunchPa    = 0x80020000ULL;
constexpr uint64_t kTrapSPa      = 0x80024000ULL;
constexpr uint64_t kRegDumpPa    = 0x80030000ULL;
constexpr uint64_t kTohostPa     = 0x80030800ULL;
constexpr uint64_t kGuestBaseVa  = 0x00000000ULL;
constexpr uint64_t kGuestBasePa  = 0x80040000ULL;
constexpr uint64_t kGuestMapSize = 0x00100000ULL;
constexpr uint64_t kPtL3         = 0x80280000ULL;
constexpr uint64_t kPtL2         = 0x80284000ULL;
constexpr uint64_t kPtL1Host     = 0x80288000ULL;
constexpr uint64_t kPtL0Host     = 0x8028C000ULL;
constexpr uint64_t kPtL1Guest    = 0x80290000ULL;
constexpr uint64_t kPtL0Guest    = 0x80294000ULL;
constexpr uint64_t kFlatSigOutVa = 0x000FC000ULL;
constexpr uint64_t kFlatExitVa   = 0x00000F00ULL;
constexpr uint64_t kFlatCodeVa   = 0x00001000ULL;
constexpr uint64_t kFlatStackVa  = 0x000F8000ULL;

constexpr uint64_t kPteV = 1ULL << 0;
constexpr uint64_t kPteR = 1ULL << 1;
constexpr uint64_t kPteW = 1ULL << 2;
constexpr uint64_t kPteX = 1ULL << 3;
constexpr uint64_t kPteU = 1ULL << 4;
constexpr uint64_t kPteA = 1ULL << 6;
constexpr uint64_t kPteD = 1ULL << 7;

constexpr uint16_t CSR_SSTATUS       = 0x100;
constexpr uint16_t CSR_STVEC         = 0x105;
constexpr uint16_t CSR_SENVCFG       = 0x10A;
constexpr uint16_t CSR_SEPC          = 0x141;
constexpr uint16_t CSR_SATP          = 0x180;
constexpr uint16_t CSR_MSTATUS       = 0x300;
constexpr uint16_t CSR_MEDELEG       = 0x302;
constexpr uint16_t CSR_MTVEC         = 0x305;
constexpr uint16_t CSR_MCOUNTEREN    = 0x306;
constexpr uint16_t CSR_MENVCFG       = 0x30A;
constexpr uint16_t CSR_MSCRATCH      = 0x340;
constexpr uint16_t CSR_MEPC          = 0x341;
constexpr uint16_t CSR_MCAUSE        = 0x342;
constexpr uint16_t CSR_MTVAL         = 0x343;
constexpr uint16_t CSR_PMPCFG0       = 0x3A0;
constexpr uint16_t CSR_PMPADDR0      = 0x3B0;
constexpr uint16_t CSR_SCFG_CHIMERA  = 0x5C0;
constexpr uint16_t CSR_SAUX6         = 0x5C1;
constexpr uint16_t CSR_SLINMEM_BASE  = 0x5C2;
constexpr uint16_t CSR_SLINMEM_LIMIT = 0x5C3;
constexpr uint16_t CSR_SSYS_INTERCEPT = 0x5C4;
constexpr uint16_t CSR_MCFG_ZTSO     = 0x7C1;
constexpr uint16_t CSR_MCFG_MMU      = 0x7C2;

constexpr uint64_t MakePte(uint64_t pa, uint64_t flags) {
  return ((pa >> 12) << 10) | flags;
}

class FastRam16M {
 public:
  static constexpr uint64_t kBase = 0x80000000ULL;
  static constexpr size_t   kSize = 0x01000000ULL;
  FastRam16M() : mem_(kSize, 0) {}

  uint64_t Read64(uint64_t addr) const {
    const uint64_t a = addr & ~7ULL;
    if (a < kBase || (a - kBase + 8) > kSize) return 0ULL;
    uint64_t v = 0;
    std::memcpy(&v, mem_.data() + (a - kBase), 8);
    return v;
  }
  uint32_t Read32(uint64_t addr) const {
    if (addr < kBase || (addr - kBase + 4) > kSize) return 0u;
    uint32_t v = 0;
    std::memcpy(&v, mem_.data() + (addr - kBase), 4);
    return v;
  }
  void Write64(uint64_t addr, uint64_t val, uint8_t strb = 0xFFu) {
    const uint64_t a = addr & ~7ULL;
    if (a < kBase || (a - kBase + 8) > kSize) return;
    uint8_t* p = mem_.data() + (a - kBase);
    if (strb == 0xFFu) {
      std::memcpy(p, &val, 8);
      return;
    }
    for (int b = 0; b < 8; ++b) {
      if ((strb >> b) & 1u) p[b] = uint8_t((val >> (8 * b)) & 0xFFULL);
    }
  }
  void Write32(uint64_t addr, uint32_t val) {
    if (addr < kBase || (addr - kBase + 4) > kSize) return;
    std::memcpy(mem_.data() + (addr - kBase), &val, 4);
  }
  void WriteBytes(uint64_t addr, const void* src, size_t len) {
    if (len == 0 || addr < kBase || (addr - kBase + len) > kSize) return;
    std::memcpy(mem_.data() + (addr - kBase), src, len);
  }

 private:
  std::vector<uint8_t> mem_;
};

class RvAsm {
 public:
  RvAsm(FastRam16M* ram, uint64_t base_pa) : ram_(ram), pc_(base_pa) {}
  uint64_t pc() const { return pc_; }
  void W(uint32_t insn) {
    ram_->Write32(pc_, insn);
    pc_ += 4;
  }
  static uint32_t R(uint32_t f7, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
    return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
  }
  static uint32_t I(int32_t imm, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
    return ((uint32_t(imm) & 0xFFFu) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
  }
  static uint32_t S(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t op) {
    uint32_t u = uint32_t(imm) & 0xFFFu;
    return ((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | ((u & 0x1Fu) << 7) | op;
  }
  static uint32_t B(int32_t off, uint32_t rs2, uint32_t rs1, uint32_t f3) {
    uint32_t u = uint32_t(off);
    return (((u >> 12) & 1u) << 31) | (((u >> 5) & 0x3Fu) << 25) |
           (rs2 << 20) | (rs1 << 15) | (f3 << 12) |
           (((u >> 1) & 0xFu) << 8) | (((u >> 11) & 1u) << 7) | 0x63u;
  }
  static uint32_t U(uint32_t imm20, uint32_t rd, uint32_t op) {
    return ((imm20 & 0xFFFFFu) << 12) | (rd << 7) | op;
  }
  void Or(uint32_t rd, uint32_t rs1, uint32_t rs2) { W(R(0, rs2, rs1, 6, rd, 0x33)); }
  void Addi(uint32_t rd, uint32_t rs1, int32_t imm) { W(I(imm, rs1, 0, rd, 0x13)); }
  void Slli(uint32_t rd, uint32_t rs1, uint32_t sh) { W(I(int32_t(sh & 63u), rs1, 1, rd, 0x13)); }
  void Srli(uint32_t rd, uint32_t rs1, uint32_t sh) { W(I(int32_t(sh & 63u), rs1, 5, rd, 0x13)); }
  void Lui(uint32_t rd, uint32_t imm20) { W(U(imm20, rd, 0x37)); }
  void Ld(uint32_t rd, uint32_t rs1, int32_t imm) { W(I(imm, rs1, 3, rd, 0x03)); }
  void Sd(uint32_t rs2, uint32_t rs1, int32_t imm) { W(S(imm, rs2, rs1, 3, 0x23)); }
  void Bne(uint32_t rs1, uint32_t rs2, int32_t off) { W(B(off, rs2, rs1, 1)); }
  void Csrrw(uint32_t rd, uint32_t csr, uint32_t rs) { W(I(int32_t(csr), rs, 1, rd, 0x73)); }
  void Csrrs(uint32_t rd, uint32_t csr, uint32_t rs) { W(I(int32_t(csr), rs, 2, rd, 0x73)); }
  void Csrrc(uint32_t rd, uint32_t csr, uint32_t rs) { W(I(int32_t(csr), rs, 3, rd, 0x73)); }
  void Mret() { W(0x30200073u); }
  void Sret() { W(0x10200073u); }
  void Wfi() { W(0x10500073u); }
  void Fence() { W(0x0FF0000Fu); }
  void CboFlush(uint32_t rs1) { W(I(0x002, rs1, 2, 0, 0x0F)); }
  void SfenceVma() { W(0x12000073u); }
  void Vsetivli4E32M1() { W(0xC1027057u); }
  void Li32(uint32_t rd, uint32_t val) {
    uint32_t hi = (val + 0x800u) >> 12;
    int32_t lo = int32_t(val - (hi << 12));
    if (hi) {
      Lui(rd, hi);
      if (lo) Addi(rd, rd, lo);
    } else {
      Addi(rd, 0, lo);
    }
    if (val & 0x80000000u) {
      Slli(rd, rd, 32);
      Srli(rd, rd, 32);
    }
  }
  void Li64(uint32_t rd, uint64_t val, uint32_t tmp) {
    uint32_t hi = uint32_t(val >> 32);
    uint32_t lo = uint32_t(val);
    if (!hi) {
      Li32(rd, lo);
      return;
    }
    Li32(rd, hi);
    Slli(rd, rd, 32);
    if (lo) {
      Li32(tmp, lo);
      Or(rd, rd, tmp);
    }
  }

 private:
  FastRam16M* ram_;
  uint64_t pc_;
};

struct GenericLut { uint16_t idx; uint64_t sw0, sw1, sw2; };
struct GenericCam { uint16_t idx; uint64_t mask, pat, ctrl, desc, imm; };
struct GenericTpl { uint16_t idx; uint64_t word; };
struct GenericPackCfg {
  std::string name;
  uint8_t mode_key = 0;
  uint32_t omni_cfg = 0;
  uint64_t sw0 = 0, sw1 = 0, sw2 = 0, sw3 = 0, lut_ctrl = 0;
  std::vector<GenericLut> luts;
  std::vector<GenericCam> cams;
  std::vector<uint64_t> pvm;
  std::vector<GenericTpl> tpls;
};

#define LOAD_HW_HEADER_PACK(Ns, PackName) ([&]() { \
  GenericPackCfg p; \
  p.name = (PackName); p.mode_key = Ns::kModeVal; p.omni_cfg = Ns::kOmniCfgWord; \
  p.sw0 = Ns::kManifestSw0; p.sw1 = Ns::kManifestSw1; \
  p.sw2 = Ns::kManifestSw2; p.sw3 = Ns::kManifestSw3; p.lut_ctrl = Ns::kLutCtrlWord; \
  for (const auto& e : Ns::GetLutEntries()) p.luts.push_back({e.idx, e.sw0, e.sw1, e.sw2}); \
  for (const auto& c : Ns::GetCamEntries()) p.cams.push_back({c.idx, c.mask, c.pat, c.ctrl, c.desc, c.imm}); \
  p.pvm = Ns::GetParseVmProg(); \
  for (const auto& t : Ns::GetTplEntries()) p.tpls.push_back({t.idx, t.word}); \
  return p; }())

GenericPackCfg MakeAArch64Pack() {
  return LOAD_HW_HEADER_PACK(chimera_v2_hw_aarch64_omni_v2, "aarch64_omni_v2");
}
GenericPackCfg MakeX8664Pack() {
  return LOAD_HW_HEADER_PACK(chimera_v2_hw_x86_64_omni_v2, "x86_64_omni_v2");
}
#if W4_HAS_X64_MODERN_V1
GenericPackCfg MakeX86ModernPack() {
  return LOAD_HW_HEADER_PACK(chimera_v2_hw_x86_64_modern_v1, "x86_64_modern_v1");
}
#endif

void ResetDut(Vw4_chimera_mpu_top* dut) {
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
}

bool LoadGenericPack(Vw4_chimera_mpu_top* dut, const GenericPackCfg& pack) {
  auto RawTick = [&]() { dut->clk_i = 0; dut->eval(); dut->clk_i = 1; dut->eval(); };
  auto PulseCfg = [&](uint8_t op, uint16_t idx, uint8_t sw, uint64_t data) {
    dut->chimera_cfg_valid_i = 1; dut->chimera_cfg_op_i = op;
    dut->chimera_cfg_idx_i = idx; dut->chimera_cfg_subword_i = sw;
    dut->chimera_cfg_data_i = data;
    RawTick();
    dut->chimera_cfg_valid_i = 0;
  };
  auto PulseXcmd = [&](uint8_t op, uint64_t arg = 0) {
    dut->chimera_xcmd_valid_i = 1; dut->chimera_xcmd_op_i = op; dut->chimera_xcmd_arg_i = arg;
    RawTick();
    dut->chimera_xcmd_valid_i = 0;
  };
  PulseXcmd(1, 0);
  PulseCfg(3, 0, 0, pack.sw0); PulseCfg(3, 0, 1, pack.sw1);
  PulseCfg(3, 0, 2, pack.sw2); PulseCfg(3, 0, 3, pack.sw3);
  PulseCfg(6, 0, 0, pack.omni_cfg); PulseCfg(5, 0, 0, pack.lut_ctrl);
  for (const auto& e : pack.luts) {
    PulseCfg(4, e.idx, 0, e.sw0); PulseCfg(4, e.idx, 1, e.sw1); PulseCfg(4, e.idx, 2, e.sw2);
  }
  for (const auto& c : pack.cams) {
    uint16_t ci = uint16_t(c.idx << 5);
    PulseCfg(0, ci, 0, c.mask); PulseCfg(0, ci, 1, c.pat); PulseCfg(0, ci, 2, c.ctrl);
    PulseCfg(0, ci, 3, c.desc); PulseCfg(0, ci, 4, c.imm);
  }
  for (size_t i = 0; i < pack.pvm.size(); ++i) {
    PulseCfg(1, uint16_t(i & 0x3FFu), uint8_t((i >> 10) & 1u), pack.pvm[i]);
  }
  for (const auto& t : pack.tpls) PulseCfg(2, t.idx, 0, t.word);
  PulseXcmd(2, 0); PulseXcmd(3, 0);
  for (int i = 0; i < 6; ++i) RawTick();
  PulseXcmd(4, 0);
  for (int i = 0; i < 4; ++i) RawTick();
  return dut->rootp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__active_valid_q != 0;
}

void Map4K(FastRam16M* ram, bool host, uint64_t va, uint64_t pa, uint64_t flags) {
  uint64_t vpn3 = (va >> 39) & 0x1FFULL;
  uint64_t vpn2 = (va >> 30) & 0x1FFULL;
  uint64_t vpn1 = (va >> 21) & 0x1FFULL;
  uint64_t vpn0 = (va >> 12) & 0x1FFULL;
  uint64_t l1 = host ? kPtL1Host : kPtL1Guest;
  uint64_t l0 = host ? kPtL0Host : (kPtL0Guest + vpn1 * 0x1000ULL);
  ram->Write64(kPtL3 + vpn3 * 8ULL, MakePte(kPtL2, kPteV));
  ram->Write64(kPtL2 + vpn2 * 8ULL, MakePte(l1, kPteV));
  ram->Write64(l1 + vpn1 * 8ULL, MakePte(l0, kPteV));
  ram->Write64(l0 + vpn0 * 8ULL, MakePte(pa & ~0xFFFULL, flags));
}

struct RunOpts {
  bool is_x64 = false;
  bool syscall_sfence = false;
  bool syscall_resume = false;
  bool init_vtype = false;
  bool slow_dmem_on_write = false;
  uint64_t entry_va = kFlatCodeVa;
  uint64_t imem_lat = 1;
  uint64_t dmem_lat = 1;
  uint64_t ptw_lat = 1;
  uint64_t hold_imem_beat_pa = 0;
  uint64_t hold_imem_max_wait = 500;
  uint64_t slow_dmem_pa_lo = 0;
  uint64_t slow_dmem_pa_hi = 0;
  uint64_t slow_dmem_lat = 1;
  uint64_t watch_imem_pa = 0;
  uint64_t dump_mem_pa = 0;
  uint64_t max_cycles = 30000;
  std::array<uint64_t, 32> init_x{};
};

struct RunRes {
  bool halted = false;
  uint64_t cycles = 0;
  uint64_t sig = 0;
  uint64_t dump_mem = 0;
  uint64_t cause = 0;
  uint64_t epc = 0;
  uint64_t coh_inv_cnt = 0;
  uint64_t retired = 0;
  uint64_t pmp_deny_cnt = 0;
  uint64_t send_flt_cnt = 0;
  uint64_t hrep_cnt = 0;
  uint64_t uoc_hit_cnt = 0;
  std::array<uint64_t, 32> reg_dump{};
  bool hit_imem_during_smc = false;
  bool hit_imem_rsp_during_smc = false;
};

RunRes RunScenario(FastRam16M* ram, const GenericPackCfg& pack, const RunOpts& opt) {
  const uint64_t kHostLeaf = kPteV | kPteR | kPteW | kPteX | kPteA | kPteD;
  const uint64_t kGuestAll = kPteV | kPteR | kPteW | kPteX | kPteU | kPteA | kPteD;
  Map4K(ram, true, kSLaunchPa, kSLaunchPa, kHostLeaf);
  Map4K(ram, true, kTrapSPa, kTrapSPa, kHostLeaf);
  Map4K(ram, true, kRegDumpPa, kRegDumpPa, kHostLeaf);
  for (uint64_t off = 0; off < kGuestMapSize; off += 0x1000ULL) {
    Map4K(ram, false, kGuestBaseVa + off, kGuestBasePa + off, kGuestAll);
  }
  const uint32_t scfg = (uint32_t(pack.mode_key) << 3) | 0x2u;

  {
    RvAsm mt(ram, kTrapMPa);
    mt.Csrrw(28, CSR_MSCRATCH, 28);
    for (uint32_t r = 1; r <= 31; ++r) if (r != 28) mt.Sd(r, 28, int32_t(8 * r));
    mt.Csrrw(5, CSR_MSCRATCH, 28); mt.Sd(5, 28, 8 * 28);
    mt.Csrrs(6, CSR_MCAUSE, 0); mt.Sd(6, 28, 0x100);
    mt.Csrrs(7, CSR_MTVAL, 0);  mt.Sd(7, 28, 0x108);
    mt.Csrrs(8, CSR_MEPC, 0);   mt.Sd(8, 28, 0x110);
    mt.Csrrw(0, CSR_SCFG_CHIMERA, 0);
    if (opt.syscall_resume) {
      mt.Addi(13, 0, 22);
      uint64_t br = mt.pc();
      mt.Bne(6, 13, 0);
      if (opt.syscall_sfence) mt.SfenceVma();
      mt.Addi(8, 8, 4); mt.Csrrw(0, CSR_MEPC, 8);
      mt.Li32(10, scfg); mt.Csrrw(0, CSR_SCFG_CHIMERA, 10);
      mt.Li32(10, (3u << 9) | (3u << 13)); mt.Csrrw(0, CSR_MSTATUS, 10);
      mt.Csrrw(0, CSR_MSCRATCH, 28);
      for (uint32_t r = 1; r <= 31; ++r) if (r != 28) mt.Ld(r, 28, int32_t(8 * r));
      mt.Ld(28, 28, 8 * 28);
      mt.Mret();
      ram->Write32(br, RvAsm::B(int32_t(mt.pc() - br), 13, 6, 1));
    }
    mt.Li32(11, uint32_t(kGuestBasePa + kFlatSigOutVa));
    mt.Ld(12, 11, 0); mt.Sd(12, 28, 0x118);
    if (opt.dump_mem_pa != 0) {
      mt.Li32(11, uint32_t(opt.dump_mem_pa));
      mt.Ld(12, 11, 0); mt.Sd(12, 28, 0x120);
    }
    mt.Li32(13, uint32_t(kRegDumpPa));
    for (int i = 0; i < 16; ++i) { mt.CboFlush(13); mt.Addi(13, 13, 64); }
    mt.Li32(13, uint32_t(kGuestBasePa + kFlatSigOutVa));
    for (int i = 0; i < 4; ++i) { mt.CboFlush(13); mt.Addi(13, 13, 64); }
    if (opt.dump_mem_pa != 0) {
      mt.Li32(13, uint32_t(opt.dump_mem_pa & ~63ULL));
      mt.CboFlush(13);
    }
    mt.Fence();
    mt.Addi(10, 0, 1); mt.Li32(11, uint32_t(kTohostPa));
    mt.Sd(10, 11, 0); mt.CboFlush(11); mt.Fence(); mt.Wfi();
  }
  {
    RvAsm s(ram, kSLaunchPa);
    s.Csrrw(0, CSR_SLINMEM_BASE, 0); s.Csrrw(0, CSR_SLINMEM_LIMIT, 0);
    s.Li32(10, 3); s.Csrrw(0, CSR_SSYS_INTERCEPT, 10); s.Csrrw(0, CSR_SAUX6, 0);
    if (opt.init_vtype) s.Vsetivli4E32M1();
    s.Li32(10, scfg); s.Csrrw(0, CSR_SCFG_CHIMERA, 10);
    s.Li64(10, opt.entry_va, 11); s.Csrrw(0, CSR_SEPC, 10);
    s.Li32(10, 1u << 8); s.Csrrc(0, CSR_SSTATUS, 10);
    for (int r = 0; r < 32; ++r) ram->Write64(kSLaunchPa + 0x800ULL + 8ULL * r, opt.init_x[r]);
    s.Li32(28, uint32_t(kSLaunchPa + 0x800ULL));
    for (uint32_t r = 1; r <= 31; ++r) if (r != 28) s.Ld(r, 28, int32_t(8 * r));
    s.Ld(28, 28, 8 * 28);
    s.Sret();
  }
  {
    RvAsm m(ram, kResetPa);
    m.Li32(10, uint32_t(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 10);
    m.Li32(10, uint32_t(kRegDumpPa)); m.Csrrw(0, CSR_MSCRATCH, 10);
    m.Li32(10, uint32_t(kTrapSPa)); m.Csrrw(0, CSR_STVEC, 10);
    m.Csrrw(0, CSR_MEDELEG, 0); m.Addi(10, 0, 7); m.Csrrw(0, CSR_MCOUNTEREN, 10);
    m.Addi(10, 0, -1); m.Csrrw(0, CSR_PMPADDR0, 10);
    m.Addi(10, 0, 0x1F); m.Csrrw(0, CSR_PMPCFG0, 10);
    m.Li32(10, (3u << 9) | (3u << 13) | (1u << 11)); m.Csrrw(0, CSR_MSTATUS, 10);
    m.Addi(10, 0, opt.is_x64 ? 1 : 0); m.Csrrw(0, CSR_MCFG_ZTSO, 10);
    m.Csrrw(0, CSR_MCFG_MMU, 0); m.Csrrw(0, CSR_SENVCFG, 0); m.Csrrw(0, CSR_MENVCFG, 0);
    m.Li64(10, (9ULL << 60) | (1ULL << 44) | (kPtL3 >> 12), 11);
    m.Csrrw(0, CSR_SATP, 10); m.SfenceVma();
    m.Li32(10, uint32_t(kSLaunchPa)); m.Csrrw(0, CSR_MEPC, 10); m.Mret();
  }

  auto ctx = std::make_unique<VerilatedContext>();
  auto dut = std::make_unique<Vw4_chimera_mpu_top>(ctx.get());
  ResetDut(dut.get());
  dut->cache_en_i = 1;
  if (!LoadGenericPack(dut.get(), pack)) {
    std::fprintf(stderr, "FATAL: failed to load Chimera pack %s\n", pack.name.c_str());
    std::exit(2);
  }

  struct ImBeat { uint64_t rdata; uint8_t id, ep, len; uint64_t rdy, pa; };
  struct DmBeat { uint64_t rdata; uint64_t rdy; };
  std::deque<ImBeat> im_q;
  std::deque<DmBeat> dm_q;
  const auto* rp = dut->rootp;
  RunRes res{};
  int drain = 0;
  uint32_t c0 = 0;
  bool seen_u = false;

  for (uint64_t cyc = 0; cyc < opt.max_cycles; ++cyc) {
    dut->clk_i = 0;
    dut->imem_req_ready_i = (im_q.size() < 8u) ? 1 : 0;
    dut->dmem_req_ready_i = (dm_q.size() < 8u) ? 1 : 0;
    const uint8_t smc_st_pre =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__cvm_smc_st_q;
    bool allow_im_rsp = !im_q.empty() && im_q.front().rdy <= cyc;
    if (allow_im_rsp && opt.hold_imem_beat_pa != 0 &&
        im_q.front().pa == opt.hold_imem_beat_pa) {
      if (!(smc_st_pre >= 1 && smc_st_pre <= 12) &&
          cyc < im_q.front().rdy + opt.hold_imem_max_wait) {
        allow_im_rsp = false;
      }
    }
    if (allow_im_rsp) {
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

    bool im_req = dut->imem_req_valid_o && dut->imem_req_ready_i;
    uint64_t im_a = dut->imem_req_addr_o;
    uint8_t im_sz = dut->imem_req_size_o;
    uint8_t im_id = dut->imem_req_id_o;
    uint8_t im_ep = dut->imem_req_epoch_o;
    bool im_rsp = dut->imem_rsp_valid_i && dut->imem_rsp_ready_o;
    bool dm_req = dut->dmem_req_valid_o && dut->dmem_req_ready_i;
    bool dm_we  = dut->dmem_req_we_o != 0;
    uint64_t dm_a = dut->dmem_req_addr_o;
    uint64_t dm_w = dut->dmem_req_wdata_o;
    uint8_t dm_s  = dut->dmem_req_wstrb_o;
    bool dm_rsp   = dut->dmem_rsp_valid_i && dut->dmem_rsp_ready_o;
    bool coh_inv =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__cvm_uoc_coh_inv_c != 0u;
    uint8_t smc_st =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__cvm_smc_st_q;
    bool pmpd =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__cvm_pmp_deny_rsp_c != 0u;
    bool sflt =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__cvm_send_fault_c != 0u;
    bool hrep = rp->w4_chimera_mpu_top__DOT__u_core__DOT__rob_head_replay_c != 0u;
    bool uoc_h =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__guest_uc_hit_fire_c != 0u;

    if (opt.watch_imem_pa != 0 && im_req && im_a == opt.watch_imem_pa &&
        ((smc_st >= 1 && smc_st <= 12) || coh_inv)) {
      res.hit_imem_during_smc = true;
    }
    if (opt.hold_imem_beat_pa != 0 && im_rsp && !im_q.empty() &&
        im_q.front().pa == opt.hold_imem_beat_pa &&
        (smc_st >= 1 && smc_st <= 12)) {
      res.hit_imem_rsp_during_smc = true;
    }

    dut->clk_i = 1;
    dut->eval();
    if (dut->priv_mode_o == 0) {
      if (!seen_u) { seen_u = true; c0 = dut->commit_ctr_o; }
      if (coh_inv) ++res.coh_inv_cnt;
      if (pmpd)    ++res.pmp_deny_cnt;
      if (sflt)    ++res.send_flt_cnt;
      if (hrep)    ++res.hrep_cnt;
      if (uoc_h)   ++res.uoc_hit_cnt;
    }
    if (im_rsp) im_q.pop_front();
    if (im_req) {
      ImBeat b{};
      if (im_sz >= 3u) {
        b.rdata = ram->Read64(im_a & ~7ULL);
        b.len = 4;
      } else {
        uint32_t w = ram->Read32(im_a);
        b.rdata = w;
        b.len = ((w & 3u) == 3u) ? 4 : 2;
      }
      b.id = im_id; b.ep = im_ep; b.pa = im_a;
      b.rdy = cyc + ((im_a >= kGuestBasePa) ? opt.imem_lat : 1ULL);
      im_q.push_back(b);
    }
    if (dm_rsp) dm_q.pop_front();
    if (dm_req) {
      DmBeat b{};
      if (dm_we) { ram->Write64(dm_a, dm_w, dm_s); b.rdata = 0; }
      else       { b.rdata = ram->Read64(dm_a & ~7ULL); }
      uint64_t dl = 1;
      if (opt.slow_dmem_pa_hi > opt.slow_dmem_pa_lo &&
          (opt.slow_dmem_on_write || !dm_we) &&
          dm_a >= opt.slow_dmem_pa_lo && dm_a < opt.slow_dmem_pa_hi) {
        dl = opt.slow_dmem_lat;
      } else if (dm_a >= kPtL3 && dm_a < kPtL0Guest + 0x40000ULL) {
        dl = opt.ptw_lat;
      } else if (dm_a >= kGuestBasePa) {
        dl = opt.dmem_lat;
      }
      b.rdy = cyc + dl;
      dm_q.push_back(b);
    }
    res.cycles = cyc + 1;
    if (ram->Read64(kTohostPa) != 0ULL && ++drain >= 16) {
      res.halted = true;
      break;
    }
  }
  res.retired = uint32_t(dut->commit_ctr_o - c0);
  for (int r = 1; r <= 31; ++r) res.reg_dump[r] = ram->Read64(kRegDumpPa + 8ULL * r);
  res.cause    = ram->Read64(kRegDumpPa + 0x100ULL);
  res.epc      = ram->Read64(kRegDumpPa + 0x110ULL);
  res.sig      = ram->Read64(kRegDumpPa + 0x118ULL);
  res.dump_mem = ram->Read64(kRegDumpPa + 0x120ULL);
  return res;
}

static inline uint32_t EncB(uint64_t f, uint64_t t) {
  return 0x14000000u | ((uint32_t(int64_t(t) - int64_t(f)) >> 2) & 0x03FFFFFFu);
}
static inline uint32_t EncBL(uint64_t f, uint64_t t) {
  return 0x94000000u | ((uint32_t(int64_t(t) - int64_t(f)) >> 2) & 0x03FFFFFFu);
}
static inline uint32_t EncCBZ(uint32_t rt, uint64_t f, uint64_t t) {
  return 0xB4000000u | (((uint32_t(int64_t(t) - int64_t(f)) >> 2) & 0x7FFFFu) << 5) | (rt & 31u);
}

// 1. RTL-P0-1: SFENCE.VMA between execution and PBMT=0 SMC patch must preserve PIPT L1I tracking.
bool Test_RTL_P0_1(bool do_sfence) {
  FastRam16M ram;
  auto pack = MakeAArch64Pack();
  ram.Write32(kGuestBasePa + kFlatExitVa, 0);
  ram.Write32(kGuestBasePa + 0x4000ULL, 0x11002C00u);  // add w0, w0, #11
  ram.Write32(kGuestBasePa + 0x4004ULL, 0xD65F03C0u);  // ret
  uint64_t va = kFlatCodeVa;
  auto E = [&](uint32_t i) { ram.Write32(kGuestBasePa + va, i); va += 4; };
  E(0x52807D00u); E(EncBL(va, 0x4000ULL)); E(0x2A0003F3u); E(0xD4000001u);  // svc #0
  E(0xD2880001u); E(0x52868002u); E(0x72A22022u); E(0xB9000022u);           // patch -> #77
  E(0x52807D00u); E(EncBL(va, 0x4000ULL)); E(0x2A0003F4u);
  E(0xD2A001F5u); E(0xF2980015u); E(0xD3607E73u); E(0xAA140273u); E(0xF90002B3u);
  E(EncB(va, kFlatExitVa));
  RunOpts opt;
  opt.syscall_resume = true;
  opt.syscall_sfence = do_sfence;
  opt.init_x[24] = kFlatStackVa;
  auto r = RunScenario(&ram, pack, opt);
  bool ok = r.halted && r.coh_inv_cnt >= 1 && uint32_t(r.sig >> 32) == 1011u && uint32_t(r.sig) == 1077u;
  std::printf("[RTL-P0-1 %s] halted=%d cyc=%llu coh_inv=%llu r1=%u r2=%u -> %s\n",
              do_sfence ? "SFENCE_ATTACK " : "NO_SFENCE_CTRL", r.halted,
              (unsigned long long)r.cycles, (unsigned long long)r.coh_inv_cnt,
              uint32_t(r.sig >> 32), uint32_t(r.sig), ok ? "PASS" : "FAIL");
  return ok;
}

// 2. RTL-P0-2: Speculative L1I refill of CL1 (0x5040) completing during SMC of CL0 (0x501C) stays tracked.
bool Test_RTL_P0_2(bool hold_for_smc) {
  FastRam16M ram;
  auto pack = MakeAArch64Pack();
  ram.Write32(kGuestBasePa + kFlatExitVa, 0);
  ram.Write32(kGuestBasePa + 0x5040ULL, 0x11008400u);  // add w0, w0, #33 (stale)
  ram.Write32(kGuestBasePa + 0x5044ULL, 0xD65F03C0u);  // ret
  ram.Write32(kGuestBasePa + kFlatCodeVa, EncB(kFlatCodeVa, 0x5000ULL));
  {
    uint64_t va = 0x5000ULL;
    auto E = [&](uint32_t i) { ram.Write32(kGuestBasePa + va, i); va += 4; };
    uint32_t b_6000 = EncB(0x501CULL, 0x6000ULL);
    E(0xD28A0381u);                                      // movz x1, #0x501C (CL0)
    E(0x52800002u | ((b_6000 & 0xFFFFu) << 5));
    E(0x72A00002u | (((b_6000 >> 16) & 0xFFFFu) << 5));
    E(0xD2A00046u);                                      // movz x6, #0x20000
    E(0xF94000C5u);                                      // slow load (400c)
    E(0x8B050021u);
    E(0xB9000022u);                                      // str w2, [0x501C] (SMC on CL0)
    E(0x91000529u);                                      // 0x501C: patched -> b 0x6000
    E(0x91000529u); E(0x91000529u); E(0x91000529u); E(0x91000529u);
    E(0x00000000u); E(0x00000000u); E(0x00000000u); E(0x00000000u);
  }
  {
    uint64_t va = 0x6000ULL;
    auto E = [&](uint32_t i) { ram.Write32(kGuestBasePa + va, i); va += 4; };
    E(0xD28A0801u); E(0x528C0002u); E(0x72A22022u); E(0xB9000022u);  // patch 0x5040 -> #88
    E(0x52807D00u); E(EncBL(va, 0x5040ULL)); E(0x2A0003F4u);
    E(0xD2A001F5u); E(0xF2980015u); E(0xF90002B4u); E(EncB(va, kFlatExitVa));
  }
  RunOpts opt;
  opt.init_x[24] = kFlatStackVa;
  opt.slow_dmem_pa_lo = kGuestBasePa + 0x20000ULL;
  opt.slow_dmem_pa_hi = kGuestBasePa + 0x20040ULL;
  opt.slow_dmem_lat   = 400ULL;
  if (hold_for_smc) opt.hold_imem_beat_pa = kGuestBasePa + 0x5078ULL;
  auto r = RunScenario(&ram, pack, opt);
  bool ok = r.halted && uint32_t(r.sig) == 1088u && r.coh_inv_cnt >= 2 &&
            (!hold_for_smc || r.hit_imem_rsp_during_smc);
  std::printf("[RTL-P0-2 %s] halted=%d cyc=%llu coh_inv=%llu rsp_in_smc=%d r2=%u -> %s\n",
              hold_for_smc ? "REFILL_IN_SMC_CL2" : "FAST_REFILL_CTRL ", r.halted,
              (unsigned long long)r.cycles, (unsigned long long)r.coh_inv_cnt,
              r.hit_imem_rsp_during_smc, uint32_t(r.sig), ok ? "PASS" : "FAIL");
  return ok;
}

// 3. RTL-P0-3: Dirty-L1D JIT line refilled during unrelated SMC escalates to full L1D+L1I/UOC flush.
bool Test_RTL_P0_3_Sweep() {
  bool all_ok = true;
  bool saw_race = false;
  auto pack = MakeAArch64Pack();
  for (uint64_t load_lat = 374; load_lat <= 382; ++load_lat) {
    FastRam16M ram;
    ram.Write32(kGuestBasePa + kFlatExitVa, 0);
    ram.Write32(kGuestBasePa + 0x5080ULL, 0x11002C00u);  // stale RAM: add w0, w0, #11
    ram.Write32(kGuestBasePa + 0x5084ULL, 0xD65F03C0u);  // ret
    {
      uint64_t va = kFlatCodeVa;
      auto E = [&](uint32_t i) { ram.Write32(kGuestBasePa + va, i); va += 4; };
      E(0xD28A1003u); E(0xB9400067u);                    // warm DTLB 0x5080
      E(0xD2A00046u); E(0xF94008C7u);                    // warm DTLB 0x20000
      E(0x52918004u); E(0x72A22024u);                    // w4 = add w0, w0, #99
      E(EncB(va, 0x5000ULL));
    }
    {
      uint64_t va = 0x5000ULL;
      auto E = [&](uint32_t i) { ram.Write32(kGuestBasePa + va, i); va += 4; };
      E(0xB9000064u); E(EncB(va, 0x5040ULL));            // dirty CL2 (0x5080) in L1D
    }
    {
      uint64_t va = 0x5040ULL;
      auto E = [&](uint32_t i) { ram.Write32(kGuestBasePa + va, i); va += 4; };
      uint32_t b_6000 = EncB(0x505CULL, 0x6000ULL);
      E(0xD28A0B81u);
      E(0x52800002u | ((b_6000 & 0xFFFFu) << 5));
      E(0x72A00002u | (((b_6000 >> 16) & 0xFFFFu) << 5));
      E(0xF94020C5u); E(0x8B050021u); E(0xB9000022u);    // SMC on CL1 (0x505C)
      E(0x91000529u); E(0x91000529u);
      E(0x91000529u); E(0x91000529u); E(0x91000529u); E(0x91000529u);
      E(0x00000000u); E(0x00000000u); E(0x00000000u); E(0x00000000u);
    }
    {
      uint64_t va = 0x6000ULL;
      auto E = [&](uint32_t i) { ram.Write32(kGuestBasePa + va, i); va += 4; };
      E(0x52807D00u); E(EncBL(va, 0x5080ULL)); E(0x2A0003F4u);
      E(0xD2A001F5u); E(0xF2980015u); E(0xF90002B4u); E(EncB(va, kFlatExitVa));
    }
    RunOpts opt;
    opt.init_x[24] = kFlatStackVa;
    opt.slow_dmem_pa_lo = kGuestBasePa + 0x20040ULL;
    opt.slow_dmem_pa_hi = kGuestBasePa + 0x20080ULL;
    opt.slow_dmem_lat   = load_lat;
    opt.watch_imem_pa   = kGuestBasePa + 0x5080ULL;
    auto r = RunScenario(&ram, pack, opt);
    bool ok = r.halted && r.sig == 1099ULL;
    if (r.hit_imem_during_smc) saw_race = true;
    std::printf("[RTL-P0-3 load_lat=%3llu] halted=%d cyc=%llu im_in_smc=%d r2=%llu -> %s\n",
                (unsigned long long)load_lat, r.halted, (unsigned long long)r.cycles,
                r.hit_imem_during_smc, (unsigned long long)r.sig, ok ? "PASS" : "FAIL");
    if (!ok) all_ok = false;
  }
  if (!saw_race) {
    std::printf("[RTL-P0-3 SUMMARY] FAIL: sniper race window never triggered\n");
    return false;
  }
  return all_ok;
}

// 4a. RTL-P0-4 (Vector): Pre-retire vector store to own CL retires cleanly once with zero livelock.
bool Test_RTL_P0_4_Vec() {
  auto pack = MakeX8664Pack();
  auto RunOne = [&](bool own_cl) {
    FastRam16M ram;
    uint64_t tgt = own_cl ? 0x1020ULL : 0x10000ULL;
    std::vector<uint8_t> code = {
        0xBF, uint8_t(tgt), uint8_t(tgt >> 8), uint8_t(tgt >> 16), uint8_t(tgt >> 24),
        0xBE, uint8_t(kFlatSigOutVa), uint8_t(kFlatSigOutVa >> 8),
        uint8_t(kFlatSigOutVa >> 16), uint8_t(kFlatSigOutVa >> 24),
        0xC5, 0xFA, 0x7F, 0x07,                          // vmovdqu [rdi], xmm0 -> RVV vse32
        0x48, 0xC7, 0xC0, 0x77, 0x07, 0x00, 0x00,        // mov rax, 0x777
        0x48, 0x89, 0x06,                                // mov [rsi], rax
        0x0F, 0x0B                                       // ud2
    };
    ram.WriteBytes(kGuestBasePa + kFlatCodeVa, code.data(), code.size());
    RunOpts opt;
    opt.is_x64 = true; opt.init_vtype = true; opt.max_cycles = 25000;
    return RunScenario(&ram, pack, opt);
  };
  auto ctrl = RunOne(false);
  auto atk  = RunOne(true);
  bool ok = ctrl.halted && ctrl.sig == 0x777ULL &&
            atk.halted  && atk.sig  == 0x777ULL &&
            atk.coh_inv_cnt >= 1 && atk.retired == ctrl.retired;
  std::printf("[RTL-P0-4 VEC_ST_DATA_CTRL] halted=%d cyc=%llu retired=%llu coh_inv=%llu sig=0x%llx\n",
              ctrl.halted, (unsigned long long)ctrl.cycles, (unsigned long long)ctrl.retired,
              (unsigned long long)ctrl.coh_inv_cnt, (unsigned long long)ctrl.sig);
  std::printf("[RTL-P0-4 VEC_ST_OWN_CL   ] halted=%d cyc=%llu retired=%llu coh_inv=%llu sig=0x%llx -> %s\n",
              atk.halted, (unsigned long long)atk.cycles, (unsigned long long)atk.retired,
              (unsigned long long)atk.coh_inv_cnt, (unsigned long long)atk.sig, ok ? "PASS" : "FAIL");
  return ok;
}

#if W4_HAS_X64_MODERN_V1
// 4b. RTL-P0-4 (AMO): Pre-retire `lock xaddq %rcx, (%rdi)` (RV64 amoadd.d) into own CL
//     must execute EXACTLY ONCE (no double-increment, no livelock) AND patch the
//     immediately following instruction in the same CL (`addq` -> `subq`)!
bool Test_RTL_P0_4_Amo() {
  auto pack = MakeX86ModernPack();
  // x86_64_modern_v1 GPR mapping: RAX(0)..R15(15) -> RV64 x16..x31 (0x10 | reg4)
  // RCX=1 -> x17, RDI=7 -> x23, R8=8 -> x24, R9=9 -> x25.
  auto RunAmo = [&](bool self_patch_next) {
    FastRam16M ram;
    // Place code at 0x1000 (CL0: 0x1000..0x103F).
    // 0x1000: F0 48 0F C1 0F   lock xaddq %rcx, (%rdi)  (5 bytes -> 0x1005)
    // 0x1005: 90 90 90         nop; nop; nop            (3 bytes -> 0x1008, 8-byte aligned!)
    // 0x1008: 4D 01 C8         addq %r9, %r8            (3 bytes; byte[1]=0x01; +0x28 -> 0x29 = subq %r9, %r8!)
    // 0x100B: 0F 05            syscall                  (2 bytes -> trap to M-mode, dump regs & mem)
    // 0x1028: uint64_t counter = 10 (inside CL0 for counter-increment test)
    std::vector<uint8_t> code = {
        0xF0, 0x48, 0x0F, 0xC1, 0x0F,
        0x90, 0x90, 0x90,
        0x4D, 0x01, 0xC8,
        0x0F, 0x05
    };
    ram.WriteBytes(kGuestBasePa + kFlatCodeVa, code.data(), code.size());
    ram.Write64(kGuestBasePa + 0x1028ULL, 10ULL);

    RunOpts opt;
    opt.is_x64 = true;
    opt.max_cycles = 25000;
    opt.init_x[24] = 100ULL;  // R8 = 100
    opt.init_x[25] = 23ULL;   // R9 = 23
    if (self_patch_next) {
      opt.init_x[23] = 0x1008ULL;         // RDI = &insn(addq %r9, %r8) inside CL0!
      opt.init_x[17] = 0x0000000000002800ULL;  // +0x28 on byte 1: 0x01(addq) -> 0x29(subq)!
      opt.dump_mem_pa = kGuestBasePa + 0x1008ULL;
    } else {
      opt.init_x[23] = 0x1028ULL;         // RDI = &counter inside CL0!
      opt.init_x[17] = 7ULL;              // RCX = +7 -> 10 + 7 == 17 (NOT 24!)
      opt.dump_mem_pa = kGuestBasePa + 0x1028ULL;
    }
    return RunScenario(&ram, pack, opt);
  };

  auto r_cnt   = RunAmo(false);
  bool ok_cnt  = r_cnt.halted && r_cnt.coh_inv_cnt >= 1 &&
                 r_cnt.reg_dump[17] == 10ULL && r_cnt.dump_mem == 17ULL &&
                 r_cnt.reg_dump[24] == 123ULL;
  std::printf("[RTL-P0-4 AMO_OWN_CL_CTR  ] halted=%d cyc=%llu coh_inv=%llu old=%llu mem=%llu r8=%llu (exp 10/17/123) -> %s\n",
              r_cnt.halted, (unsigned long long)r_cnt.cycles, (unsigned long long)r_cnt.coh_inv_cnt,
              (unsigned long long)r_cnt.reg_dump[17], (unsigned long long)r_cnt.dump_mem,
              (unsigned long long)r_cnt.reg_dump[24], ok_cnt ? "PASS" : "FAIL");

  auto r_patch  = RunAmo(true);
  uint8_t new_b1 = uint8_t((r_patch.dump_mem >> 8) & 0xFFu);
  uint8_t old_b1 = uint8_t((r_patch.reg_dump[17] >> 8) & 0xFFu);
  bool ok_patch = r_patch.halted && r_patch.coh_inv_cnt >= 1 &&
                  old_b1 == 0x01u && new_b1 == 0x29u && r_patch.reg_dump[24] == 77ULL;
  std::printf("[RTL-P0-4 AMO_OWN_CL_PATCH] halted=%d cyc=%llu coh_inv=%llu old_b1=0x%02x new_b1=0x%02x r8=%llu (exp 0x01/0x29/77) -> %s\n",
              r_patch.halted, (unsigned long long)r_patch.cycles, (unsigned long long)r_patch.coh_inv_cnt,
              old_b1, new_b1, (unsigned long long)r_patch.reg_dump[24], ok_patch ? "PASS" : "FAIL");
  return ok_cnt && ok_patch;
}
#endif

// 5. RTL-P0-5: SMC store immediately before taken branch must never delete the branch.
bool Test_RTL_P0_5(bool do_smc_str) {
  FastRam16M ram;
  auto pack = MakeAArch64Pack();
  ram.Write32(kGuestBasePa + kFlatExitVa, 0);
  ram.Write32(kGuestBasePa + 0x4000ULL, 0x11000400u);
  ram.Write32(kGuestBasePa + 0x4004ULL, 0xD65F03C0u);
  uint64_t va = kFlatCodeVa;
  auto E = [&](uint32_t i) { ram.Write32(kGuestBasePa + va, i); va += 4; };
  E(0x52807D00u); E(EncBL(va, 0x4000ULL));
  E(0xD2880001u); E(0x52810002u); E(0x72A22002u); E(0xD2800005u);
  E(do_smc_str ? 0xB9000022u : 0xD503201Fu);
  E(EncCBZ(5, va, 0x6000ULL));
  E(0xD29BD5B3u); E(0xD2A001F5u); E(0xF2980015u); E(0xF90002B3u); E(EncB(va, kFlatExitVa));
  va = 0x6000ULL;
  E(0xD28C01B3u); E(0xD2A001F5u); E(0xF2980015u); E(0xF90002B3u); E(EncB(va, kFlatExitVa));
  RunOpts opt;
  opt.init_x[24] = kFlatStackVa;
  auto r = RunScenario(&ram, pack, opt);
  bool ok = r.halted && r.sig == 0x600DULL && (!do_smc_str || r.coh_inv_cnt >= 1);
  std::printf("[RTL-P0-5 %s] halted=%d cyc=%llu coh_inv=%llu sig=0x%llx -> %s\n",
              do_smc_str ? "SMC_BEFORE_CBZ" : "NO_SMC_CTRL   ", r.halted,
              (unsigned long long)r.cycles, (unsigned long long)r.coh_inv_cnt,
              (unsigned long long)r.sig, ok ? "PASS" : "FAIL");
  return ok;
}

void EmitBytes(std::vector<uint8_t>& buf, std::initializer_list<uint8_t> b) {
  buf.insert(buf.end(), b.begin(), b.end());
}
void EmitU32(std::vector<uint8_t>& buf, uint32_t v) {
  for (int i = 0; i < 4; ++i) buf.push_back(uint8_t((v >> (8 * i)) & 0xFFu));
}

// 6. R2-P0-1 KILL-1: x86-64 CALL rel32 pushing return addr into OWN CL or TRACKED CL.
bool Test_R2_P0_1_Call() {
  auto x64 = MakeX8664Pack();
  bool all_ok = true;
  const char* names[3] = {"NO_SMC_CTRL    ", "OWN_CL_CALL    ", "TRACKED_CL_CALL"};
  for (int kind = 0; kind < 3; ++kind) {
    FastRam16M ram;
    const uint8_t ud2[] = {0x0F, 0x0B};
    ram.WriteBytes(kGuestBasePa + kFlatExitVa, ud2, sizeof(ud2));
    const uint8_t callee[] = {0x48, 0x83, 0xC0, 0x70, 0xC3};  // addq $0x70,%rax; retq
    ram.WriteBytes(kGuestBasePa + 0x4000ULL, callee, sizeof(callee));
    std::vector<uint8_t> code;
    if (kind == 2) {
      EmitBytes(code, {0xE8});
      EmitU32(code, uint32_t(0x4000ULL - (0x1000ULL + code.size() + 4ULL)));
      EmitBytes(code, {0xBC, 0x38, 0x40, 0x00, 0x00});  // movl $0x4038, %esp
    } else if (kind == 1) {
      EmitBytes(code, {0xBC, 0x38, 0x10, 0x00, 0x00});  // movl $0x1038, %esp
    } else {
      EmitBytes(code, {0xBC, 0x00, 0x80, 0x0F, 0x00});  // movl $0xF8000, %esp
    }
    EmitBytes(code, {0xE8});
    EmitU32(code, uint32_t(0x4000ULL - (0x1000ULL + code.size() + 4ULL)));
    EmitBytes(code, {0x48, 0x83, 0xC0, 0x05});        // addq $5, %rax
    EmitBytes(code, {0x48, 0x89, 0x07});              // movq %rax, (%rdi)
    EmitBytes(code, {0x48, 0x89, 0x67, 0x08});        // movq %rsp, 8(%rdi)
    EmitBytes(code, {0xE9});
    EmitU32(code, uint32_t(kFlatExitVa - (0x1000ULL + code.size() + 4ULL)));
    ram.WriteBytes(kGuestBasePa + kFlatCodeVa, code.data(), code.size());

    RunOpts opt;
    opt.is_x64 = true;
    opt.init_x[8]  = 0x1000ULL;
    opt.init_x[12] = kFlatStackVa;
    opt.init_x[15] = kFlatSigOutVa;
    opt.dump_mem_pa = kGuestBasePa + kFlatSigOutVa + 8ULL;
    auto r = RunScenario(&ram, x64, opt);
    uint64_t exp_rax = (kind == 2) ? 0x10E5ULL : 0x1075ULL;
    uint64_t exp_rsp = (kind == 2) ? 0x4038ULL : (kind == 1 ? 0x1038ULL : 0xF8000ULL);
    bool ok = r.halted && r.cause == 2 && r.epc == kFlatExitVa &&
              r.sig == exp_rax && r.dump_mem == exp_rsp &&
              r.pmp_deny_cnt == 0 && r.send_flt_cnt == 0 &&
              (kind == 0 ? r.coh_inv_cnt == 0 : r.coh_inv_cnt >= 1);
    all_ok &= ok;
    std::printf("[R2-P0-1 KILL-1 %s] halted=%d cyc=%llu coh=%llu rax=0x%llx rsp=0x%llx -> %s\n",
                names[kind], r.halted, (unsigned long long)r.cycles,
                (unsigned long long)r.coh_inv_cnt, (unsigned long long)r.sig,
                (unsigned long long)r.dump_mem, ok ? "PASS" : "FAIL");
  }
  return all_ok;
}

// 7. R2-P0-1 KILL-2: AArch64 post-index STP x2, x3, [x1], #16 to OWN CL / TRACKED CL.
bool Test_R2_P0_1_Stp() {
  auto a64 = MakeAArch64Pack();
  bool all_ok = true;
  const char* names[3] = {"NO_SMC_CTRL    ", "TRACKED_CL_STP ", "OWN_CL_STP     "};
  for (int kind = 0; kind < 3; ++kind) {
    FastRam16M ram;
    ram.Write32(kGuestBasePa + 0x4000ULL, 0x91000400u);  // add x0, x0, #1
    ram.Write32(kGuestBasePa + 0x4004ULL, 0xD65F03C0u);  // ret
    uint64_t pc = kFlatCodeVa;
    auto W = [&](uint32_t i) { ram.Write32(kGuestBasePa + pc, i); pc += 4; };
    if (kind == 1) W(EncBL(pc, 0x4000ULL));
    uint32_t tgt = (kind == 0) ? 0x20000u : (kind == 1 ? 0x4020u : 0x1028u);
    if (tgt >= 0x10000u) {
      W(0xD2A00001u | (((tgt >> 16) & 0xFFFFu) << 5));
      if (tgt & 0xFFFFu) W(0xF2800001u | ((tgt & 0xFFFFu) << 5));
    } else {
      W(0xD2800001u | ((tgt & 0xFFFFu) << 5));
    }
    W(0xD2802222u);  // movz x2, #0x111
    W(0xD2804443u);  // movz x3, #0x222
    W(0xA8810C22u);  // stp x2, x3, [x1], #16
    W(0xD2A001E4u); W(0xF2980004u); W(0xF9000081u);  // str x1, [0xFC000]
    W(EncB(pc, kFlatExitVa));

    RunOpts opt;
    opt.dump_mem_pa = kGuestBasePa + tgt;
    auto r = RunScenario(&ram, a64, opt);
    uint64_t exp_x1 = tgt + 16ULL;
    bool ok = r.halted && r.cause == 2 && r.epc == kFlatExitVa &&
              r.sig == exp_x1 && r.dump_mem == 0x111ULL &&
              r.pmp_deny_cnt == 0 && r.send_flt_cnt == 0 &&
              (kind == 0 ? r.coh_inv_cnt == 0 : r.coh_inv_cnt >= 1);
    all_ok &= ok;
    std::printf("[R2-P0-1 KILL-2 %s] halted=%d cyc=%llu coh=%llu x1=0x%llx mem=0x%llx -> %s\n",
                names[kind], r.halted, (unsigned long long)r.cycles,
                (unsigned long long)r.coh_inv_cnt, (unsigned long long)r.sig,
                (unsigned long long)r.dump_mem, ok ? "PASS" : "FAIL");
  }
  return all_ok;
}

// 8. R2-P0-1 / R2-P1-1 KILL-4: AArch64 STP to CL+1 (0x1040) across 48 (imlat, dmlat) pairs
//    must pass 48/48 with zero spurious mcause=1, pmp_deny==0, send_flt==0.
bool Test_R2_P1_1_Kill4Sweep() {
  auto a64 = MakeAArch64Pack();
  int pass_cnt = 0;
  uint64_t pmpd_tot = 0, sflt_tot = 0;
  for (uint64_t imlat = 1; imlat <= 12; ++imlat) {
    for (uint64_t dmlat = 1; dmlat <= 12; dmlat += 3) {
      FastRam16M ram;
      uint64_t pc = kFlatCodeVa;
      auto W = [&](uint32_t i) { ram.Write32(kGuestBasePa + pc, i); pc += 4; };
      W(0xD2820801u);  // movz x1, #0x1040
      W(0xD2802222u);  // movz x2, #0x111
      W(0xD2804443u);  // movz x3, #0x222
      for (int i = 0; i < 4; ++i) W(0xD503201Fu);
      W(0xA8810C22u);  // stp x2, x3, [x1], #16 -> CL+1
      W(EncB(pc, 0x1060ULL));
      pc = 0x1060ULL;
      W(0xD2A001E4u); W(0xF2980004u); W(0xF9000081u);
      W(EncB(pc, kFlatExitVa));

      RunOpts opt;
      opt.imem_lat = imlat;
      opt.dmem_lat = dmlat;
      opt.max_cycles = 12000;
      auto r = RunScenario(&ram, a64, opt);
      pmpd_tot += r.pmp_deny_cnt;
      sflt_tot += r.send_flt_cnt;
      if (r.halted && r.cause == 2 && r.epc == kFlatExitVa && r.sig == 0x1050ULL) {
        ++pass_cnt;
      }
    }
  }
  bool ok = (pass_cnt == 48) && (pmpd_tot == 0) && (sflt_tot == 0);
  std::printf("[R2-P1-1 KILL-4 SWEEP         ] pass=%d/48 pmpd=%llu sflt=%llu -> %s\n",
              pass_cnt, (unsigned long long)pmpd_tot, (unsigned long long)sflt_tot,
              ok ? "PASS" : "FAIL");
  return ok;
}

// 9. R2-P0-2: Single-uop SMC store immediately before glen!=4 branch (cold RET/JE8/JMP32/JE32,
//    KILL-5 B2B vmovdqu + JE32, AND warm UOC JE8/JE32 superblock hit!).
bool Test_R2_P0_2_VarLenBranchReplay() {
  auto x64 = MakeX8664Pack();
  bool all_ok = true;
  const char* bnames[4] = {"RET(1B)      ", "JE_REL8(2B)  ", "JMP_REL32(5B)", "JE_REL32(6B) "};
  for (int bkind = 0; bkind < 4; ++bkind) {
    FastRam16M ram;
    const uint8_t ud2[] = {0x0F, 0x0B};
    ram.WriteBytes(kGuestBasePa + kFlatExitVa, ud2, sizeof(ud2));
    uint64_t tgt_va = (bkind == 1) ? 0x1020ULL : 0x2000ULL;
    {
      std::vector<uint8_t> tgt;
      EmitBytes(tgt, {0xB8, 0x77, 0x77, 0x00, 0x00, 0x48, 0x89, 0x07, 0xE9});
      EmitU32(tgt, uint32_t(kFlatExitVa - (tgt_va + tgt.size() + 4ULL)));
      ram.WriteBytes(kGuestBasePa + tgt_va, tgt.data(), tgt.size());
    }
    ram.Write64(kGuestBasePa + kFlatStackVa, 0x2000ULL);
    std::vector<uint8_t> code;
    EmitBytes(code, {0xB9, 0x38, 0x10, 0x00, 0x00});  // movl $0x1038, %ecx (own CL)
    EmitBytes(code, {0x48, 0x39, 0xC0});              // cmpq %rax, %rax (ZF=1)
    EmitBytes(code, {0x48, 0x89, 0x01});              // movq %rax, (%rcx) (SMC!)
    uint64_t br_va = 0x1000ULL + code.size();
    if (bkind == 0)      EmitBytes(code, {0xC3});
    else if (bkind == 1) EmitBytes(code, {0x74, uint8_t(int8_t(int64_t(tgt_va) - int64_t(br_va + 2)))});
    else if (bkind == 2) { EmitBytes(code, {0xE9}); EmitU32(code, uint32_t(tgt_va - (br_va + 5))); }
    else                 { EmitBytes(code, {0x0F, 0x84}); EmitU32(code, uint32_t(tgt_va - (br_va + 6))); }
    EmitBytes(code, {0x0F, 0x0B});
    ram.WriteBytes(kGuestBasePa + kFlatCodeVa, code.data(), code.size());

    RunOpts opt;
    opt.is_x64 = true;
    opt.init_x[8] = 0x1234ULL; opt.init_x[12] = kFlatStackVa; opt.init_x[15] = kFlatSigOutVa;
    auto r = RunScenario(&ram, x64, opt);
    bool ok = r.halted && r.cause == 2 && r.epc == kFlatExitVa && r.sig == 0x7777ULL &&
              r.coh_inv_cnt >= 1 && r.hrep_cnt >= 1;
    all_ok &= ok;
    std::printf("[R2-P0-2 COLD %s  ] halted=%d cyc=%llu coh=%llu hrep=%llu sig=0x%llx -> %s\n",
                bnames[bkind], r.halted, (unsigned long long)r.cycles,
                (unsigned long long)r.coh_inv_cnt, (unsigned long long)r.hrep_cnt,
                (unsigned long long)r.sig, ok ? "PASS" : "FAIL");
  }

  // KILL-5: Back-to-back vmovdqu own-CL + immediately followed by taken JE_REL32(6B)
  {
    FastRam16M ram;
    const uint8_t ud2[] = {0x0F, 0x0B};
    ram.WriteBytes(kGuestBasePa + kFlatExitVa, ud2, sizeof(ud2));
    std::vector<uint8_t> tgt;
    EmitBytes(tgt, {0xB8, 0x0D, 0x60, 0x00, 0x00, 0x48, 0x89, 0x07, 0xE9});
    EmitU32(tgt, uint32_t(kFlatExitVa - (0x2000ULL + tgt.size() + 4ULL)));
    ram.WriteBytes(kGuestBasePa + 0x2000ULL, tgt.data(), tgt.size());
    std::vector<uint8_t> code;
    EmitBytes(code, {0xB9, 0x20, 0x10, 0x00, 0x00});
    EmitBytes(code, {0xBA, 0x30, 0x10, 0x00, 0x00});
    EmitBytes(code, {0x48, 0x39, 0xC0});
    EmitBytes(code, {0xC5, 0xFA, 0x7F, 0x01});
    EmitBytes(code, {0xC5, 0xFA, 0x7F, 0x02});
    EmitBytes(code, {0x0F, 0x84});
    EmitU32(code, uint32_t(0x2000ULL - (0x1000ULL + code.size() + 4ULL)));
    EmitBytes(code, {0xB8, 0xAD, 0xDE, 0x00, 0x00, 0x48, 0x89, 0x07, 0xE9});
    EmitU32(code, uint32_t(kFlatExitVa - (0x1000ULL + code.size() + 4ULL)));
    ram.WriteBytes(kGuestBasePa + kFlatCodeVa, code.data(), code.size());

    RunOpts opt;
    opt.is_x64 = true; opt.init_vtype = true; opt.init_x[15] = kFlatSigOutVa;
    auto r = RunScenario(&ram, x64, opt);
    bool ok = r.halted && r.cause == 2 && r.epc == kFlatExitVa && r.sig == 0x600DULL && r.coh_inv_cnt >= 2;
    all_ok &= ok;
    std::printf("[R2-P0-2 KILL-5 B2B_VMOVDQU_JE] halted=%d cyc=%llu coh=%llu hrep=%llu sig=0x%llx -> %s\n",
                r.halted, (unsigned long long)r.cycles, (unsigned long long)r.coh_inv_cnt,
                (unsigned long long)r.hrep_cnt, (unsigned long long)r.sig, ok ? "PASS" : "FAIL");
  }

  // Warm UOC glen!=4 branch replay: iter 0 warms UOC at 0x1040 (movq + JE_REL8/JE_REL32),
  // iter 1 hits Warm UOC and triggers own-CL1 SMC store right before the warm JE!
  for (int warm_je32 = 0; warm_je32 < 2; ++warm_je32) {
    FastRam16M ram;
    const uint8_t ud2[] = {0x0F, 0x0B};
    ram.WriteBytes(kGuestBasePa + kFlatExitVa, ud2, sizeof(ud2));
    // Entry at 0x1000: rax=0, rcx=0x20000 (safe on iter 0), cmp rax,rax (ZF=1), jmp 0x1040
    {
      std::vector<uint8_t> ent;
      EmitBytes(ent, {0x31, 0xC0});                    // xorl %eax, %eax
      EmitBytes(ent, {0xB9, 0x00, 0x00, 0x02, 0x00});  // movl $0x20000, %ecx
      EmitBytes(ent, {0x48, 0x39, 0xC0});              // cmpq %rax, %rax (ZF=1)
      EmitBytes(ent, {0xE9});
      EmitU32(ent, uint32_t(0x1040ULL - (0x1000ULL + ent.size() + 4ULL)));
      ram.WriteBytes(kGuestBasePa + 0x1000ULL, ent.data(), ent.size());
    }
    // Warm UOC block at 0x1040 (CL1: 0x1040..0x107F): movq %rax, (%rcx); je 0x1080; ud2
    {
      std::vector<uint8_t> blk;
      EmitBytes(blk, {0x48, 0x89, 0x01});              // 0x1040: movq %rax, (%rcx) (3B)
      uint64_t br_va = 0x1040ULL + blk.size();
      if (!warm_je32) {
        EmitBytes(blk, {0x74, uint8_t(int8_t(int64_t(0x1080ULL) - int64_t(br_va + 2)))});
      } else {
        EmitBytes(blk, {0x0F, 0x84});
        EmitU32(blk, uint32_t(0x1080ULL - (br_va + 6ULL)));
      }
      EmitBytes(blk, {0x0F, 0x0B});
      ram.WriteBytes(kGuestBasePa + 0x1040ULL, blk.data(), blk.size());
    }
    // Dispatcher at 0x1080: rax++; if rax==2 goto 0x10C0; rcx=0x1078 (CL1 SMC!); cmp rax,rax; jmp 0x1040
    {
      std::vector<uint8_t> d;
      EmitBytes(d, {0x48, 0x83, 0xC0, 0x01});          // addq $1, %rax
      EmitBytes(d, {0x48, 0x83, 0xF8, 0x02});          // cmpq $2, %rax
      EmitBytes(d, {0x0F, 0x84});                      // je 0x10C0
      EmitU32(d, uint32_t(0x10C0ULL - (0x1080ULL + d.size() + 4ULL)));
      EmitBytes(d, {0xB9, 0x78, 0x10, 0x00, 0x00});    // movl $0x1078, %ecx (CL1 own-CL!)
      EmitBytes(d, {0x48, 0x39, 0xC0});                // cmpq %rax, %rax (ZF=1)
      EmitBytes(d, {0xE9});
      EmitU32(d, uint32_t(0x1040ULL - (0x1080ULL + d.size() + 4ULL)));
      ram.WriteBytes(kGuestBasePa + 0x1080ULL, d.data(), d.size());
    }
    // Done at 0x10C0: write 0x7777 -> (%rdi), jmp 0xF00
    {
      std::vector<uint8_t> dn;
      EmitBytes(dn, {0xB8, 0x77, 0x77, 0x00, 0x00, 0x48, 0x89, 0x07, 0xE9});
      EmitU32(dn, uint32_t(kFlatExitVa - (0x10C0ULL + dn.size() + 4ULL)));
      ram.WriteBytes(kGuestBasePa + 0x10C0ULL, dn.data(), dn.size());
    }

    RunOpts opt;
    opt.is_x64 = true; opt.init_x[15] = kFlatSigOutVa;
    auto r = RunScenario(&ram, x64, opt);
    bool ok = r.halted && r.cause == 2 && r.epc == kFlatExitVa && r.sig == 0x7777ULL &&
              r.uoc_hit_cnt >= 1 && r.coh_inv_cnt >= 1 && r.hrep_cnt >= 1;
    all_ok &= ok;
    std::printf("[R2-P0-2 WARM_UOC %s  ] halted=%d cyc=%llu uoc_hit=%llu coh=%llu hrep=%llu sig=0x%llx -> %s\n",
                warm_je32 ? "JE_REL32(6B)" : "JE_REL8(2B) ", r.halted,
                (unsigned long long)r.cycles, (unsigned long long)r.uoc_hit_cnt,
                (unsigned long long)r.coh_inv_cnt, (unsigned long long)r.hrep_cnt,
                (unsigned long long)r.sig, ok ? "PASS" : "FAIL");
  }
  return all_ok;
}

}  // namespace

int main() {
  std::printf("=== W4 v2.7.1 Permanent SMC Coherence Red-Team Regression ===\n");
  bool ok = true;
  ok &= Test_RTL_P0_1(false);
  ok &= Test_RTL_P0_1(true);
  ok &= Test_RTL_P0_2(false);
  ok &= Test_RTL_P0_2(true);
  ok &= Test_RTL_P0_3_Sweep();
  ok &= Test_RTL_P0_4_Vec();
#if W4_HAS_X64_MODERN_V1
  ok &= Test_RTL_P0_4_Amo();
#endif
  ok &= Test_RTL_P0_5(false);
  ok &= Test_RTL_P0_5(true);
  ok &= Test_R2_P0_1_Call();
  ok &= Test_R2_P0_1_Stp();
  ok &= Test_R2_P1_1_Kill4Sweep();
  ok &= Test_R2_P0_2_VarLenBranchReplay();
  std::printf("=== SUMMARY: %s ===\n", ok ? "ALL_PASS" : "FAIL");
  return ok ? 0 : 1;
}
