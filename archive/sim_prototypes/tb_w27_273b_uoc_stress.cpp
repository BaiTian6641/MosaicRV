// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w27_273b_uoc_stress.cpp
// Wave 27 Phase 27.3 Track 27.3B:
//   Chimera UOC Set-Alias, Layout Stagger, & `UOC_WAY4_HI_XOR_EN` Stress Matrix
//
// Executes LIVE on production `Vw4_chimera_mpu_top` (`W4_STD_PROD`,
// `ENABLE_TILE_L0=1`), compiled for both `UOC_WAY4_HI_XOR_EN=0` (stock) and
// `UOC_WAY4_HI_XOR_EN=1` (parallel Way-4 `PC[26:20]` XOR):
//   S1: Astra's 5-block A64 dot-product stride sweep:
//       128K, 256K, 512K, 1M, 2M, 4M, 8M, 16M (including 16 MiB `0x16FFFFFE`!),
//       + SW stagger `+36*i` (Astra) + SW minimal stagger `+4*i` (`uoc_layout_stagger.py`)
//       + Adversarial Way-4 XOR-cancellation layout + UOC OFF control.
//   S2: Randomized ASLR sweep (`16` seeds, 1 MiB module-aligned + `16` seeds
//       fully random 4 KiB-page base addresses), comparing unstaggered vs SW stagger.
//   S3: Realistic skewed hotspot distribution (6 hot A64 loops of varying sizes
//       20B..60B -> 15 superblocks, Zipf-skewed weights 40%..4% across 1 MiB pages),
//       comparing unstaggered vs `uoc_layout_stagger.py` offsets.
//   S4: Cross-page SMC invalidation (live patch of Block 3 + `fence.i`) &
//       Multi-context (`XCMD_SWITCH_BANK` A64<->x86 + `satp.ASID 1->2->1`
//       different-code isolation at identical VA).
//
// Verifies exact architectural results & retired uop counts on EVERY point!
// ============================================================================

#include <verilated.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <memory>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

#include "Vw4_chimera_mpu_top.h"
#include "Vw4_chimera_mpu_top___024root.h"

#include "aarch64_v82a_v1_hw.h"
#include "x86_64_modern_v1_hw.h"

namespace {

int g_pass = 0;
int g_fail = 0;

void Check(bool ok, const std::string& msg) {
  if (ok) {
    ++g_pass;
  } else {
    ++g_fail;
    std::fprintf(stderr, "  [FAIL] %s\n", msg.c_str());
  }
}

std::string JsonEsc(const std::string& s) {
  std::string out;
  for (char c : s) {
    if (c == '"') out += "\\\"";
    else if (c == '\\') out += "\\\\";
    else out.push_back(c);
  }
  return out;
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
// Second ASID page-table root (ASID=2) so same VA maps to distinct code PA!
constexpr uint64_t kPt2L3        = 0x80500000ULL;
constexpr uint64_t kPt2L2        = 0x80504000ULL;
constexpr uint64_t kPt2L1Guest   = 0x80510000ULL;
constexpr uint64_t kPt2L0Guest   = 0x80514000ULL;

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
  void Write32(uint64_t addr, uint32_t w) {
    for (int i = 0; i < 4; ++i) Write8(addr + uint64_t(i), uint8_t((w >> (8 * i)) & 0xFFu));
  }
  uint32_t Read32(uint64_t addr) const {
    uint32_t w = 0;
    for (int i = 0; i < 4; ++i) {
      const uint64_t a = addr + uint64_t(i);
      const uint8_t b = static_cast<uint8_t>((Read64(a & ~7ULL) >> ((a & 7ULL) * 8ULL)) & 0xFFULL);
      w |= uint32_t(b) << (8 * i);
    }
    return w;
  }
  void WriteBytes(uint64_t addr, const std::vector<uint8_t>& v) {
    for (size_t i = 0; i < v.size(); ++i) Write8(addr + uint64_t(i), v[i]);
  }
 private:
  std::unordered_map<uint64_t, uint64_t> mem_;
};

class RvAsm {
 public:
  RvAsm(SparseRam* ram, uint64_t base) : ram_(ram), pc_(base) {}
  uint64_t pc() const { return pc_; }
  void W(uint32_t insn) { ram_->Write32(pc_, insn); pc_ += 4; }
  void Patch(uint64_t at, uint32_t insn) { ram_->Write32(at, insn); }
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
  static uint32_t J(int32_t off, uint32_t rd) {
    const uint32_t u = static_cast<uint32_t>(off);
    return (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) | (((u >> 11) & 1u) << 20) |
           (((u >> 12) & 0xFFu) << 12) | (rd << 7) | 0x6Fu;
  }
  static uint32_t U(uint32_t imm20, uint32_t rd, uint32_t op) {
    return ((imm20 & 0xFFFFFu) << 12) | (rd << 7) | op;
  }
  void Or(uint32_t rd, uint32_t rs1, uint32_t rs2)    { W(R(0x00, rs2, rs1, 6, rd, 0x33)); }
  void Addi(uint32_t rd, uint32_t rs1, int32_t imm)   { W(I(imm, rs1, 0, rd, 0x13)); }
  void Slli(uint32_t rd, uint32_t rs1, uint32_t sh)   { W(I(int32_t(sh & 63u), rs1, 1, rd, 0x13)); }
  void Srli(uint32_t rd, uint32_t rs1, uint32_t sh)   { W(I(int32_t(sh & 63u), rs1, 5, rd, 0x13)); }
  void Lui(uint32_t rd, uint32_t imm20)               { W(U(imm20, rd, 0x37)); }
  void Ld(uint32_t rd, uint32_t rs1, int32_t imm)     { W(I(imm, rs1, 3, rd, 0x03)); }
  void Sw(uint32_t rs2, uint32_t rs1, int32_t imm)    { W(S(imm, rs2, rs1, 2, 0x23)); }
  void Sd(uint32_t rs2, uint32_t rs1, int32_t imm)    { W(S(imm, rs2, rs1, 3, 0x23)); }
  void Beq(uint32_t rs1, uint32_t rs2, int32_t off)   { W(B(off, rs2, rs1, 0)); }
  void Bne(uint32_t rs1, uint32_t rs2, int32_t off)   { W(B(off, rs2, rs1, 1)); }
  void Jal(uint32_t rd, int32_t off)                  { W(J(off, rd)); }
  void Csrrw(uint32_t rd, uint32_t csr, uint32_t rs)  { W(I(int32_t(csr), rs, 1, rd, 0x73)); }
  void Csrrs(uint32_t rd, uint32_t csr, uint32_t rs)  { W(I(int32_t(csr), rs, 2, rd, 0x73)); }
  void Csrrc(uint32_t rd, uint32_t csr, uint32_t rs)  { W(I(int32_t(csr), rs, 3, rd, 0x73)); }
  void Mret()      { W(0x30200073u); }
  void Sret()      { W(0x10200073u); }
  void Wfi()       { W(0x10500073u); }
  void Fence()     { W(0x0FF0000Fu); }
  void FenceI()    { W(0x0000100Fu); }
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

struct GenericPack {
  struct LutE { uint16_t idx; uint64_t sw0, sw1, sw2; };
  struct CamE { uint16_t idx; uint64_t mask, pat, ctrl, desc, imm; };
  struct TplE { uint16_t idx; uint64_t word; };
  std::string name;
  uint8_t mode_key = 0;
  uint32_t pack_hash = 0;
  uint32_t omni_cfg = 0;
  uint64_t sw0 = 0, sw1 = 0, sw2 = 0, sw3 = 0;
  uint64_t lut_ctrl = 0;
  std::vector<LutE> luts;
  std::vector<CamE> cams;
  std::vector<uint64_t> pvm;
  std::vector<TplE> tpls;
};

#define FROM_HW_PACK(Ns, NameStr)                                                  \
  ([&]() {                                                                         \
    GenericPack p;                                                                 \
    p.name      = NameStr;                                                         \
    p.mode_key  = Ns::kModeVal;                                                    \
    p.pack_hash = Ns::kPackHash;                                                   \
    p.omni_cfg  = Ns::kOmniCfgWord;                                                \
    p.sw0       = Ns::kManifestSw0;                                                \
    p.sw1       = Ns::kManifestSw1;                                                \
    p.sw2       = Ns::kManifestSw2;                                                \
    p.sw3       = Ns::kManifestSw3;                                                \
    p.lut_ctrl  = Ns::kLutCtrlWord;                                                \
    for (const auto& e : Ns::GetLutEntries()) p.luts.push_back({e.idx, e.sw0, e.sw1, e.sw2}); \
    for (const auto& c : Ns::GetCamEntries()) p.cams.push_back({c.idx, c.mask, c.pat, c.ctrl, c.desc, c.imm}); \
    p.pvm = Ns::GetParseVmProg();                                                  \
    for (const auto& t : Ns::GetTplEntries()) p.tpls.push_back({t.idx, t.word});   \
    return p;                                                                      \
  }())

uint32_t EncodeA64B(uint64_t src_pc, uint64_t dst_pc) {
  const int64_t off = (static_cast<int64_t>(dst_pc) - static_cast<int64_t>(src_pc)) >> 2;
  return 0x14000000u | (static_cast<uint32_t>(off) & 0x03FFFFFFu);
}
uint32_t EncodeA64AddImm(uint32_t rd, uint32_t rn, uint32_t imm12) {
  return 0x91000000u | ((imm12 & 0xFFFu) << 10) | ((rn & 0x1Fu) << 5) | (rd & 0x1Fu);
}
uint32_t EncodeA64AddX(uint32_t rd, uint32_t rn, uint32_t rm) {
  return 0x8B000000u | ((rm & 0x1Fu) << 16) | ((rn & 0x1Fu) << 5) | (rd & 0x1Fu);
}
uint32_t EncodeA64SubsImm(uint32_t rd, uint32_t rn, uint32_t imm12) {
  return 0xF1000000u | ((imm12 & 0xFFFu) << 10) | ((rn & 0x1Fu) << 5) | (rd & 0x1Fu);
}
uint32_t EncodeA64Bne(int32_t byte_off) {
  return 0x54000001u | ((static_cast<uint32_t>(byte_off >> 2) & 0x7FFFFu) << 5);
}

void Map4KOnRoot(SparseRam* ram, uint64_t pt_l3, uint64_t pt_l2, uint64_t pt_l1_g, uint64_t pt_l0_g,
                 bool host, uint64_t va, uint64_t pa, uint64_t flags) {
  const uint64_t vpn3 = (va >> 39) & 0x1FFULL;
  const uint64_t vpn2 = (va >> 30) & 0x1FFULL;
  const uint64_t vpn1 = (va >> 21) & 0x1FFULL;
  const uint64_t vpn0 = (va >> 12) & 0x1FFULL;
  const uint64_t l1_pa = host ? kPtL1Host : pt_l1_g;
  const uint64_t l0_pa = host ? kPtL0Host : (pt_l0_g + vpn1 * 0x1000ULL);
  ram->Write64(pt_l3 + vpn3 * 8ULL, MakePte(pt_l2, kPteV));
  ram->Write64(pt_l2 + vpn2 * 8ULL, MakePte(l1_pa, kPteV));
  ram->Write64(l1_pa + vpn1 * 8ULL, MakePte(l0_pa, kPteV));
  ram->Write64(l0_pa + vpn0 * 8ULL, MakePte(pa & ~0xFFFULL, flags));
}

void Map4K(SparseRam* ram, bool host, uint64_t va, uint64_t pa, uint64_t flags) {
  Map4KOnRoot(ram, kPtL3, kPtL2, kPtL1Guest, kPtL0Guest, host, va, pa, flags);
}

uint32_t SeedDotArrays(SparseRam* ram, uint64_t base_pa, int n) {
  uint32_t sum = 0;
  for (int i = 0; i < n; ++i) {
    const uint32_t a = static_cast<uint32_t>((i * 7 + 3) & 0xFF);
    const uint32_t b = static_cast<uint32_t>((i * 11 + 1) & 0x3F);
    ram->Write32(base_pa + 0x000ULL + 4ULL * i, a);
    ram->Write32(base_pa + 0x400ULL + 4ULL * i, b);
    sum += a * b;
  }
  return sum;
}

void ResetDut(Vw4_chimera_mpu_top* dut) {
  auto Tick = [&]() { dut->clk_i = 0; dut->eval(); dut->clk_i = 1; dut->eval(); };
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
  for (int i = 0; i < 6; ++i) Tick();
  dut->rst_ni = 1;
  for (int i = 0; i < 16 && dut->rst_sync_o != 0; ++i) Tick();
}

bool LoadPackIntoDut(Vw4_chimera_mpu_top* dut, const GenericPack& pack) {
  auto Tick = [&]() { dut->clk_i = 0; dut->eval(); dut->clk_i = 1; dut->eval(); };
  auto SendCfg = [&](uint8_t op, uint16_t idx, uint8_t sw, uint64_t data) {
    dut->chimera_cfg_valid_i = 1; dut->chimera_cfg_op_i = op;
    dut->chimera_cfg_idx_i = idx; dut->chimera_cfg_subword_i = sw; dut->chimera_cfg_data_i = data;
    for (int w = 0; w < 64; ++w) {
      dut->clk_i = 0; dut->eval();
      const bool rdy = dut->chimera_cfg_ready_o != 0;
      dut->clk_i = 1; dut->eval();
      if (rdy) break;
    }
    dut->chimera_cfg_valid_i = 0;
  };
  auto SendXcmd = [&](uint8_t op, uint64_t arg = 0) {
    dut->chimera_xcmd_valid_i = 1; dut->chimera_xcmd_op_i = op; dut->chimera_xcmd_arg_i = arg;
    for (int w = 0; w < 64; ++w) {
      dut->clk_i = 0; dut->eval();
      const bool rdy = dut->chimera_xcmd_ready_o != 0;
      dut->clk_i = 1; dut->eval();
      if (rdy) break;
    }
    dut->chimera_xcmd_valid_i = 0;
  };
  SendXcmd(1, 0);
  SendCfg(3, 0, 0, pack.sw0); SendCfg(3, 0, 1, pack.sw1);
  SendCfg(3, 0, 2, pack.sw2); SendCfg(3, 0, 3, pack.sw3);
  SendCfg(6, 0, 0, static_cast<uint64_t>(pack.omni_cfg));
  SendCfg(5, 0, 0, pack.lut_ctrl);
  for (const auto& e : pack.luts) { SendCfg(4, e.idx, 0, e.sw0); SendCfg(4, e.idx, 1, e.sw1); SendCfg(4, e.idx, 2, e.sw2); }
  for (const auto& c : pack.cams) {
    const uint16_t ci = static_cast<uint16_t>(c.idx << 5);
    SendCfg(0, ci, 0, c.mask); SendCfg(0, ci, 1, c.pat); SendCfg(0, ci, 2, c.ctrl);
    SendCfg(0, ci, 3, c.desc); SendCfg(0, ci, 4, c.imm);
  }
  for (size_t i = 0; i < pack.pvm.size(); ++i) SendCfg(1, static_cast<uint16_t>(i), 0, pack.pvm[i]);
  for (const auto& t : pack.tpls) SendCfg(2, t.idx, 0, t.word);
  SendXcmd(2, 0); SendXcmd(3, 0);
  for (int i = 0; i < 6; ++i) Tick();
  SendXcmd(4, 0);
  for (int i = 0; i < 4; ++i) Tick();
  return dut->chimera_pack_state_o == 3u;
}

struct StressRec {
  std::string group;
  std::string name;
  uint64_t guest_cycles = 0;
  uint64_t retired_uops = 0;
  uint64_t uc_hits = 0;
  uint64_t uc_misses = 0;
  uint64_t uc_fills = 0;
  uint64_t result_val = 0;
  uint64_t expected_val = 0;
  uint64_t expected_uops = 0;
  uint64_t trap_cause = 0;
  bool ok = false;
};

struct RunCfg {
  const GenericPack* pack = nullptr;
  uint64_t entry_va = kGuestCodeVa;
  bool uoc_dis = false;
  bool enable_ztso = false;
  uint64_t max_cycles = 260000ULL;
  std::array<uint64_t, 32> init_x{};
  std::vector<std::pair<uint64_t, uint64_t>> extra_pages;
};

struct RunRes {
  bool halted = false;
  uint64_t guest_cycles = 0;
  uint64_t retired_uops = 0;
  uint64_t uc_hits = 0;
  uint64_t uc_misses = 0;
  uint64_t uc_fills = 0;
  uint64_t trap_cause = 0;
  uint64_t trap_epc = 0;
  std::array<uint64_t, 32> x{};
};

RunRes ExecuteSingle(SparseRam* ram, const RunCfg& cfg) {
  const uint64_t kHostLeaf  = kPteV | kPteR | kPteW | kPteX | kPteA | kPteD;
  const uint64_t kGuestCode = kPteV | kPteR | kPteX | kPteU | kPteA | kPteD;
  const uint64_t kGuestData = kPteV | kPteR | kPteW | kPteU | kPteA | kPteD;

  Map4K(ram, true, kSLaunchPa,   kSLaunchPa,   kHostLeaf);
  Map4K(ram, true, kRegDumpPa,   kRegDumpPa,   kHostLeaf);
  Map4K(ram, true, kGuestDataPa, kGuestDataPa, kHostLeaf);
  for (uint64_t off = 0; off < 0x2000ULL; off += 0x1000ULL) {
    Map4K(ram, false, kGuestDataVa + off, kGuestDataPa + off, kGuestData);
  }
  for (const auto& ep : cfg.extra_pages) {
    Map4K(ram, false, ep.first & ~0xFFFULL, ep.second & ~0xFFFULL, kGuestCode);
  }

  {
    RvAsm mt(ram, kTrapMPa);
    mt.Csrrw(28, CSR_MSCRATCH, 28);
    for (uint32_t r = 1; r <= 31; ++r) if (r != 28) mt.Sd(r, 28, static_cast<int32_t>(8 * r));
    mt.Csrrw(5, CSR_MSCRATCH, 28); mt.Sd(5, 28, 8 * 28);
    mt.Csrrs(6, CSR_MCAUSE, 0); mt.Sd(6, 28, 0x100);
    mt.Csrrs(7, CSR_MTVAL, 0);  mt.Sd(7, 28, 0x108);
    mt.Csrrs(8, CSR_MEPC, 0);   mt.Sd(8, 28, 0x110);
    mt.Csrrw(0, CSR_SCFG_CHIMERA, 0);
    for (int i = 0; i < 6; ++i) { mt.Addi(13, 28, 64 * i); mt.CboFlush(13); }
    mt.Fence();
    mt.Addi(10, 0, 1); mt.Li32(11, static_cast<uint32_t>(kTohostPa));
    mt.Sd(10, 11, 0); mt.CboFlush(11); mt.Fence(); mt.Wfi();
  }
  {
    RvAsm s(ram, kSLaunchPa);
    s.Csrrw(0, CSR_SLINMEM_BASE, 0); s.Csrrw(0, CSR_SLINMEM_LIMIT, 0);
    s.Csrrw(0, CSR_SSYS_INTERCEPT, 0); s.Csrrw(0, CSR_SAUX6, 0);
    const uint32_t scfg = (cfg.uoc_dis ? (1u << 11) : 0u) |
                          (static_cast<uint32_t>(cfg.pack->mode_key) << 3) | 0x2u;
    s.Li32(10, scfg); s.Csrrw(0, CSR_SCFG_CHIMERA, 10);
    s.Li64(10, cfg.entry_va, 11); s.Csrrw(0, CSR_SEPC, 10);
    s.Li32(10, 1u << 8); s.Csrrc(0, CSR_SSTATUS, 10);
    for (int r = 0; r < 32; ++r) ram->Write64(kSLaunchPa + 0x800ULL + 8ULL * r, cfg.init_x[r]);
    s.Li32(28, static_cast<uint32_t>(kSLaunchPa + 0x800ULL));
    for (uint32_t r = 1; r <= 31; ++r) if (r != 28) s.Ld(r, 28, static_cast<int32_t>(8 * r));
    s.Ld(28, 28, 8 * 28);
    s.Sret();
  }
  {
    RvAsm m(ram, kResetPa);
    m.Li32(10, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 10);
    m.Li32(10, static_cast<uint32_t>(kRegDumpPa)); m.Csrrw(0, CSR_MSCRATCH, 10);
    m.Csrrw(0, CSR_MEDELEG, 0);
    m.Addi(10, 0, 7); m.Csrrw(0, CSR_MCOUNTEREN, 10);
    m.Addi(10, 0, -1); m.Csrrw(0, CSR_PMPADDR0, 10);
    m.Addi(10, 0, 0x1F); m.Csrrw(0, CSR_PMPCFG0, 10);
    m.Li32(10, (3u << 9) | (3u << 13) | (1u << 11)); m.Csrrw(0, CSR_MSTATUS, 10);
    m.Addi(10, 0, cfg.enable_ztso ? 1 : 0); m.Csrrw(0, CSR_MCFG_ZTSO, 10);
    m.Csrrw(0, CSR_MCFG_MMU, 0); m.Csrrw(0, CSR_SENVCFG, 0); m.Csrrw(0, CSR_MENVCFG, 0);
    m.Li64(10, (9ULL << 60) | (1ULL << 44) | (kPtL3 >> 12), 11); m.Csrrw(0, CSR_SATP, 10);
    m.SfenceVma();
    m.Li32(10, static_cast<uint32_t>(kSLaunchPa)); m.Csrrw(0, CSR_MEPC, 10);
    m.Mret();
  }

  auto ctx = std::make_unique<VerilatedContext>();
  auto dut = std::make_unique<Vw4_chimera_mpu_top>(ctx.get());
  ResetDut(dut.get());
  LoadPackIntoDut(dut.get(), *cfg.pack);

  struct ImBeat { uint64_t rdata; uint8_t id, ep, len; uint64_t rdy; };
  struct DmBeat { uint64_t rdata; uint64_t rdy; };
  std::deque<ImBeat> im_q;
  std::deque<DmBeat> dm_q;
  RunRes res{};
  bool entered = false, exited = false;
  uint32_t c_ent = 0, c_ext = 0;
  int drain = 0;

  for (uint64_t cyc = 0; cyc < cfg.max_cycles; ++cyc) {
    dut->clk_i = 0;
    dut->imem_req_ready_i = (im_q.size() < 4u) ? 1 : 0;
    dut->dmem_req_ready_i = (dm_q.size() < 4u) ? 1 : 0;
    if (!im_q.empty() && im_q.front().rdy <= cyc) {
      dut->imem_rsp_valid_i = 1; dut->imem_rsp_rdata_i = im_q.front().rdata;
      dut->imem_rsp_id_i = im_q.front().id; dut->imem_rsp_epoch_i = im_q.front().ep;
      dut->imem_rsp_len_i = im_q.front().len;
    } else dut->imem_rsp_valid_i = 0;
    if (!dm_q.empty() && dm_q.front().rdy <= cyc) {
      dut->dmem_rsp_valid_i = 1; dut->dmem_rsp_rdata_i = dm_q.front().rdata;
    } else dut->dmem_rsp_valid_i = 0;
    dut->eval();

    const bool im_req = dut->imem_req_valid_o && dut->imem_req_ready_i;
    const uint64_t im_a = dut->imem_req_addr_o;
    const uint8_t im_sz = dut->imem_req_size_o, im_id = dut->imem_req_id_o, im_ep = dut->imem_req_epoch_o;
    const bool im_rsp = dut->imem_rsp_valid_i && dut->imem_rsp_ready_o;
    const bool dm_req = dut->dmem_req_valid_o && dut->dmem_req_ready_i;
    const bool dm_we  = dut->dmem_req_we_o != 0;
    const uint64_t dm_a = dut->dmem_req_addr_o, dm_w = dut->dmem_req_wdata_o;
    const uint8_t dm_s  = dut->dmem_req_wstrb_o;
    const bool dm_rsp = dut->dmem_rsp_valid_i && dut->dmem_rsp_ready_o;

    const auto* rp = dut->rootp;
    const bool uc_hit = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__guest_uc_hit_fire_c != 0u;
    const bool uc_fill = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__af_commit_q != 0u;
    const bool uc_miss =
        (rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__cvm_uoc_probing_q != 0u) &&
        (rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__uoc_hit_o == 0u) &&
        (rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__cvm_uoc_lk_hold_c == 0u) &&
        (rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__cvm_redir_valid_c == 0u);

    dut->clk_i = 1;
    dut->eval();

    if (dut->priv_mode_o == 0u) {
      if (!entered) { entered = true; c_ent = dut->commit_ctr_o; }
      if (!exited) {
        ++res.guest_cycles;
        if (uc_hit) ++res.uc_hits;
        if (uc_miss) ++res.uc_misses;
        if (uc_fill) ++res.uc_fills;
      }
    } else if (entered && !exited) {
      exited = true;
      c_ext = dut->commit_ctr_o;
    }

    if (im_rsp) im_q.pop_front();
    if (im_req) {
      ImBeat b{};
      if (im_sz >= 3u) { b.rdata = ram->Read64(im_a & ~7ULL); b.len = 4; }
      else             { const uint32_t w = ram->Read32(im_a); b.rdata = w; b.len = ((w & 3u) == 3u) ? 4 : 2; }
      b.id = im_id; b.ep = im_ep; b.rdy = cyc + 1ULL; im_q.push_back(b);
    }
    if (dm_rsp) dm_q.pop_front();
    if (dm_req) {
      DmBeat b{};
      if (dm_we) { ram->Write64(dm_a, dm_w, dm_s); b.rdata = 0; }
      else       { b.rdata = ram->Read64(dm_a & ~7ULL); }
      b.rdy = cyc + 1ULL; dm_q.push_back(b);
    }
    if (ram->Read64(kTohostPa) != 0ULL && ++drain >= 12) { res.halted = true; break; }
  }
  if (!exited) c_ext = dut->commit_ctr_o;
  res.retired_uops = (c_ext >= c_ent) ? uint64_t(c_ext - c_ent) : 0ULL;
  for (int r = 1; r < 32; ++r) res.x[r] = ram->Read64(kRegDumpPa + 8ULL * r);
  res.trap_cause = ram->Read64(kRegDumpPa + 0x100ULL);
  res.trap_epc   = ram->Read64(kRegDumpPa + 0x110ULL);
  return res;
}

RunRes RunFiveBlockDotAt(const GenericPack& pack_a64, const std::array<uint64_t, 5>& blk_va,
                         bool uoc_dis, int n_iters = 128) {
  SparseRam ram;
  SeedDotArrays(&ram, kGuestDataPa, n_iters);
  const std::array<uint64_t, 5> blk_pa = {
      0x80060000ULL, 0x80061000ULL, 0x80062000ULL, 0x80063000ULL, 0x80064000ULL};
  auto PaFor = [&](int b, uint64_t byte_off) -> uint64_t {
    return blk_pa[b] + (blk_va[b] & 0xFFFULL) + byte_off;
  };
  ram.Write32(PaFor(0, 0), 0xB94000A1u);
  ram.Write32(PaFor(0, 4), 0xB94000C2u);
  ram.Write32(PaFor(0, 8), EncodeA64B(blk_va[0] + 8, blk_va[1]));

  ram.Write32(PaFor(1, 0), 0x1B027C23u);
  ram.Write32(PaFor(1, 4), 0x0B030000u);
  ram.Write32(PaFor(1, 8), EncodeA64B(blk_va[1] + 8, blk_va[2]));

  ram.Write32(PaFor(2, 0), 0x910010A5u);
  ram.Write32(PaFor(2, 4), EncodeA64B(blk_va[2] + 4, blk_va[3]));

  ram.Write32(PaFor(3, 0), 0x910010C6u);
  ram.Write32(PaFor(3, 4), EncodeA64B(blk_va[3] + 4, blk_va[4]));

  ram.Write32(PaFor(4, 0), 0xF10004E7u);
  ram.Write32(PaFor(4, 4), 0x54000040u);
  ram.Write32(PaFor(4, 8), EncodeA64B(blk_va[4] + 8, blk_va[0]));
  ram.Write32(PaFor(4, 12), 0xD4000001u);

  RunCfg cfg{};
  cfg.pack = &pack_a64;
  cfg.entry_va = blk_va[0];
  cfg.uoc_dis = uoc_dis;
  cfg.init_x[28] = 0ULL;
  cfg.init_x[5]  = kGuestDataVa;
  cfg.init_x[6]  = kGuestDataVa + 0x400ULL;
  cfg.init_x[7]  = static_cast<uint64_t>(n_iters);
  for (int b = 0; b < 5; ++b) cfg.extra_pages.push_back({blk_va[b] & ~0xFFFULL, blk_pa[b]});
  return ExecuteSingle(&ram, cfg);
}

// Realistic 6-function skewed hotspot workload across 1 MiB pages (varying sizes 20B..60B)
// Each function i does `rep[i]` ALU steps on X1..X4 (x1..x4) and branches to next;
// outer loop runs `outer_n` times, and hotter functions execute more inner iterations
// so execution distribution is realistically skewed (~40/24/16/10/6/4%)!
struct HotspotGold {
  uint64_t x1_sum = 0;
  uint64_t retired_uops = 0;
};

HotspotGold ComputeHotspotGolden(const std::array<int, 6>& body_adds,
                                 const std::array<int, 6>& inner_iters, int outer_n) {
  uint64_t a = 1ULL, b = 2ULL;
  uint64_t uops = 0ULL;
  for (int o = 0; o < outer_n; ++o) {
    for (int f = 0; f < 6; ++f) {
      // init inner counter (1 op)
      uops += 1ULL;
      for (int k = 0; k < inner_iters[f]; ++k) {
        for (int s = 0; s < body_adds[f]; ++s) {
          if (s & 1) b += uint64_t(f + 1 + s);
          else       a += uint64_t(f + 2 + s);
        }
        // body_adds + subs + b.ne
        uops += static_cast<uint64_t>(body_adds[f] + 2);
      }
      // b next_fn
      uops += 1ULL;
    }
    // outer subs + b.eq + (b fn0 on all non-final outer iterations)
    uops += (o + 1 < outer_n) ? 3ULL : 2ULL;
  }
  // final add x1, x1, x2 + svc (#0 commits on trap entry)
  uops += 2ULL;
  return {(a + b) & 0xFFFFFFFFULL, uops};
}

RunRes RunSkewedHotspot(const GenericPack& pack_a64, const std::array<uint64_t, 6>& fn_va,
                        const std::array<int, 6>& body_adds,
                        const std::array<int, 6>& inner_iters, int outer_n) {
  SparseRam ram;
  const std::array<uint64_t, 6> fn_pa = {
      0x80070000ULL, 0x80071000ULL, 0x80072000ULL,
      0x80073000ULL, 0x80074000ULL, 0x80075000ULL};
  const uint64_t tail_va = fn_va[5] + 0x100ULL;
  const uint64_t tail_pa = fn_pa[5] + (tail_va & 0xFFFULL);

  for (int f = 0; f < 6; ++f) {
    uint64_t pc_va = fn_va[f];
    uint64_t pc_pa = fn_pa[f] + (fn_va[f] & 0xFFFULL);
    auto Emit = [&](uint32_t insn) {
      ram.Write32(pc_pa, insn);
      pc_va += 4; pc_pa += 4;
    };
    // mov/add x8, xzr, #inner_iters[f] -> ADDI x8, x0(xzr=31), #inner
    Emit(EncodeA64AddImm(8, 31, static_cast<uint32_t>(inner_iters[f])));
    const uint64_t loop_va = pc_va;
    for (int s = 0; s < body_adds[f]; ++s) {
      if (s & 1) Emit(EncodeA64AddImm(2, 2, static_cast<uint32_t>(f + 1 + s)));
      else       Emit(EncodeA64AddImm(1, 1, static_cast<uint32_t>(f + 2 + s)));
    }
    Emit(EncodeA64SubsImm(8, 8, 1));
    Emit(EncodeA64Bne(static_cast<int32_t>(loop_va - pc_va)));
    const uint64_t next_va = (f < 5) ? fn_va[f + 1] : tail_va;
    Emit(EncodeA64B(pc_va, next_va));
  }
  // Outer loop tail at tail_va (same page as fn 5)
  {
    uint64_t pc_va = tail_va, pc_pa = tail_pa;
    auto Emit = [&](uint32_t insn) { ram.Write32(pc_pa, insn); pc_va += 4; pc_pa += 4; };
    Emit(EncodeA64SubsImm(7, 7, 1));
    Emit(0x54000040u);  // b.eq +8 (-> merge+svc)
    Emit(EncodeA64B(pc_va, fn_va[0]));
    Emit(EncodeA64AddX(1, 1, 2));
    Emit(0xD4000001u);  // svc #0
  }

  RunCfg cfg{};
  cfg.pack = &pack_a64;
  cfg.entry_va = fn_va[0];
  cfg.max_cycles = 400000ULL;
  cfg.init_x[1] = 1ULL;
  cfg.init_x[2] = 2ULL;
  cfg.init_x[7] = static_cast<uint64_t>(outer_n);
  for (int f = 0; f < 6; ++f) cfg.extra_pages.push_back({fn_va[f] & ~0xFFFULL, fn_pa[f]});
  return ExecuteSingle(&ram, cfg);
}

// ============================================================================
// S4: Live SMC (Self-Modifying Code on Way-3 Block) + Multi-Context Switch
//     (XCMD_SWITCH_BANK A64<->x86 + ASID 1->2->1 distinct-code VA isolation)
// ============================================================================
struct S4Out {
  bool smc_ok = false;
  uint32_t smc_pass0_sum = 0;
  uint32_t smc_pass1_sum = 0;
  uint32_t smc_pass1_exp = 0;
  uint64_t smc_pass0_cyc = 0;
  uint64_t smc_pass1_cyc = 0;

  bool ctx_ok = false;
  uint64_t sw_bank_cyc = 0;
  uint64_t sw_bank_fills = 0;
  uint64_t sw_bank_hits = 0;
  uint32_t asid2_sum = 0;
  uint32_t asid2_exp = 0;
  uint32_t asid1_ret_sum = 0;
  uint64_t asid1_ret_cyc = 0;
};

S4Out RunSmcAndMultiContext(const GenericPack& pack_a64, const GenericPack& pack_x86) {
  S4Out out{};
  constexpr int kSmcN = 8;
  constexpr int kDotN = 128;
  constexpr uint64_t kMboxReqPa  = 0x80030C00ULL;
  constexpr uint64_t kMboxAckPa  = 0x80030C40ULL;
  constexpr uint64_t kStepCfgPa  = 0x80030D00ULL;
  constexpr uint64_t kStepRegsPa = 0x80030E00ULL;
  const uint64_t kHostLeaf  = kPteV | kPteR | kPteW | kPteX | kPteA | kPteD;
  const uint64_t kGuestCode = kPteV | kPteR | kPteX | kPteU | kPteA | kPteD;
  const uint64_t kGuestData = kPteV | kPteR | kPteW | kPteU | kPteA | kPteD;

  // 5-block 1 MiB stride A64 dot (`0x040000 .. 0x440000`) -> forces Way 3 occupancy!
  const std::array<uint64_t, 5> blk_va = {0x040000ULL, 0x140000ULL, 0x240000ULL, 0x340000ULL, 0x440000ULL};
  const std::array<uint64_t, 5> blk_pa = {0x80060000ULL, 0x80061000ULL, 0x80062000ULL, 0x80063000ULL, 0x80064000ULL};
  // Distinct code PA for ASID=2 at identical VA `0x340000` (adds +8 instead of +4 to ptrB -> different sum!)
  const uint64_t blk3_asid2_pa = 0x80065000ULL;
  const uint64_t x86_va = 0x00041000ULL;
  const uint64_t x86_pa = 0x80041000ULL;

  SparseRam ram;
  const uint32_t gold_n8   = SeedDotArrays(&ram, kGuestDataPa, kSmcN);
  const uint32_t gold_n128 = SeedDotArrays(&ram, kGuestDataPa, kDotN);
  // Compute expected sum when Block 3 steps ptrB by +8 instead of +4 for N=8 (reads B[0], B[2], ..., B[14])!
  uint32_t gold_stride8_n8 = 0;
  for (int i = 0; i < kSmcN; ++i) {
    const uint32_t a = ram.Read32(kGuestDataPa + 4ULL * i);
    const uint32_t b = ram.Read32(kGuestDataPa + 0x400ULL + 8ULL * i);
    gold_stride8_n8 += a * b;
  }
  out.smc_pass1_exp = gold_stride8_n8;
  out.asid2_exp = gold_stride8_n8;

  // Populate 5-block A64 dot in PA
  ram.Write32(blk_pa[0] + 0, 0xB94000A1u);
  ram.Write32(blk_pa[0] + 4, 0xB94000C2u);
  ram.Write32(blk_pa[0] + 8, EncodeA64B(blk_va[0] + 8, blk_va[1]));
  ram.Write32(blk_pa[1] + 0, 0x1B027C23u);
  ram.Write32(blk_pa[1] + 4, 0x0B030000u);
  ram.Write32(blk_pa[1] + 8, EncodeA64B(blk_va[1] + 8, blk_va[2]));
  ram.Write32(blk_pa[2] + 0, 0x910010A5u);
  ram.Write32(blk_pa[2] + 4, EncodeA64B(blk_va[2] + 4, blk_va[3]));
  ram.Write32(blk_pa[3] + 0, 0x910010C6u);  // add x6, x6, #4
  ram.Write32(blk_pa[3] + 4, EncodeA64B(blk_va[3] + 4, blk_va[4]));
  ram.Write32(blk_pa[4] + 0, 0xF10004E7u);
  ram.Write32(blk_pa[4] + 4, 0x54000040u);
  ram.Write32(blk_pa[4] + 8, EncodeA64B(blk_va[4] + 8, blk_va[0]));
  ram.Write32(blk_pa[4] + 12, 0xD4000001u);

  // ASID=2 Block 3 page (`blk3_asid2_pa`): `add x6, x6, #8` (`0x910020C6u`)!
  ram.Write32(blk3_asid2_pa + 0, 0x910020C6u);
  ram.Write32(blk3_asid2_pa + 4, EncodeA64B(blk_va[3] + 4, blk_va[4]));

  // x86 dot at `x86_pa`
  const std::vector<uint8_t> x86_dot = {
      0x8B, 0x06, 0x8B, 0x17, 0x0F, 0xAF, 0xC2, 0x48, 0x01, 0xC3,
      0x48, 0x83, 0xC6, 0x04, 0x48, 0x83, 0xC7, 0x04,
      0x48, 0x83, 0xE9, 0x01, 0x75, 0xE8, 0xB8, 93, 0, 0, 0, 0x0F, 0x05,
  };
  ram.WriteBytes(x86_pa, x86_dot);

  // Map both ASID=1 (kPtL3) and ASID=2 (kPt2L3) page tables
  auto MapBoth = [&](bool host, uint64_t va, uint64_t pa1, uint64_t pa2, uint64_t fl) {
    Map4KOnRoot(&ram, kPtL3,  kPtL2,  kPtL1Guest,  kPtL0Guest,  host, va, pa1, fl);
    Map4KOnRoot(&ram, kPt2L3, kPt2L2, kPt2L1Guest, kPt2L0Guest, host, va, pa2, fl);
  };
  MapBoth(true, kSLaunchPa,   kSLaunchPa,   kSLaunchPa,   kHostLeaf);
  MapBoth(true, kRegDumpPa,   kRegDumpPa,   kRegDumpPa,   kHostLeaf);
  MapBoth(true, kGuestDataPa, kGuestDataPa, kGuestDataPa, kHostLeaf);
  MapBoth(false, kGuestDataVa, kGuestDataPa, kGuestDataPa, kGuestData);
  MapBoth(false, x86_va,       x86_pa,       x86_pa,       kGuestCode);
  for (int b = 0; b < 5; ++b) {
    MapBoth(false, blk_va[b], blk_pa[b], (b == 3) ? blk3_asid2_pa : blk_pa[b], kGuestCode);
  }
  ram.Write64(kMboxReqPa, 0ULL); ram.Write64(kMboxAckPa, 0ULL); ram.Write64(kTohostPa, 0ULL);

  // S-mode launcher
  {
    RvAsm s(&ram, kSLaunchPa);
    s.Li32(28, static_cast<uint32_t>(kStepCfgPa)); s.CboFlush(28); s.Fence();
    s.Csrrw(0, CSR_SLINMEM_BASE, 0); s.Csrrw(0, CSR_SLINMEM_LIMIT, 0);
    s.Csrrw(0, CSR_SSYS_INTERCEPT, 0); s.Csrrw(0, CSR_SAUX6, 0);
    s.Ld(10, 28, 16); s.Csrrw(0, CSR_SCFG_CHIMERA, 10);
    s.Ld(10, 28, 24); s.Csrrw(0, CSR_SEPC, 10);
    s.Li32(10, 1u << 8); s.Csrrc(0, CSR_SSTATUS, 10);
    s.Li32(28, static_cast<uint32_t>(kStepRegsPa));
    for (int ln = 0; ln < 4; ++ln) { s.Addi(11, 28, 64 * ln); s.CboFlush(11); }
    s.Fence();
    for (uint32_t r = 1; r <= 31; ++r) if (r != 28) s.Ld(r, 28, static_cast<int32_t>(8 * r));
    s.Ld(28, 28, 8 * 28); s.Sret();
  }
  // M-mode trap + dispatcher with optional SMC patch + fence.i (offset +48 = smc_pa, +56 = smc_word)
  constexpr uint64_t kDispPa = kTrapMPa + 0x200ULL;
  {
    RvAsm mt(&ram, kTrapMPa);
    mt.Csrrw(28, CSR_MSCRATCH, 28);
    for (uint32_t r = 1; r <= 31; ++r) if (r != 28) mt.Sd(r, 28, static_cast<int32_t>(8 * r));
    mt.Csrrw(5, CSR_MSCRATCH, 28); mt.Sd(5, 28, 8 * 28);
    mt.Csrrs(6, CSR_MCAUSE, 0); mt.Sd(6, 28, 0x100);
    mt.Csrrw(0, CSR_SCFG_CHIMERA, 0);
    for (int i = 0; i < 6; ++i) { mt.Addi(13, 28, 64 * i); mt.CboFlush(13); }
    mt.Fence();
    mt.Jal(0, static_cast<int32_t>(kDispPa - mt.pc()));
  }
  {
    RvAsm dl(&ram, kDispPa);
    dl.Li32(28, static_cast<uint32_t>(kRegDumpPa));
    dl.Ld(18, 28, 0x180); dl.Addi(18, 18, 1); dl.Sd(18, 28, 0x180);
    dl.Li32(19, static_cast<uint32_t>(kMboxReqPa));
    dl.Sd(18, 19, 0); dl.CboFlush(19); dl.Fence();
    dl.Li32(20, static_cast<uint32_t>(kMboxAckPa));
    const uint64_t poll_pc = dl.pc();
    dl.CboFlush(20); dl.Fence(); dl.Ld(21, 20, 0);
    dl.Bne(21, 18, static_cast<int32_t>(poll_pc - dl.pc()));
    dl.Li32(22, static_cast<uint32_t>(kStepCfgPa));
    dl.CboFlush(22); dl.Fence(); dl.Ld(10, 22, 0);
    const uint64_t bnh = dl.pc(); dl.Beq(10, 0, 0);
    dl.Addi(10, 0, 1); dl.Li32(11, static_cast<uint32_t>(kTohostPa));
    dl.Sd(10, 11, 0); dl.CboFlush(11); dl.Fence(); dl.Wfi();
    const uint64_t cont_pc = dl.pc();
    dl.Patch(bnh, RvAsm::B(static_cast<int32_t>(cont_pc - bnh), 0, 10, 0));
    // Optional in-core SMC store + cbo.flush + fence.i
    dl.Ld(14, 22, 48);  // smc_pa
    const uint64_t bnsmc = dl.pc(); dl.Beq(14, 0, 0);
    dl.Ld(15, 22, 56);  // smc_word32
    dl.Sw(15, 14, 0);
    dl.CboFlush(14);
    dl.Fence();
    dl.FenceI();
    const uint64_t asmc = dl.pc();
    dl.Patch(bnsmc, RvAsm::B(static_cast<int32_t>(asmc - bnsmc), 0, 14, 0));
    dl.Ld(10, 22, 32); dl.Csrrw(0, CSR_MCFG_ZTSO, 10);
    dl.Ld(10, 22, 8);  dl.Csrrw(0, CSR_SATP, 10);
    dl.Ld(10, 22, 40);
    const uint64_t bnsf = dl.pc(); dl.Beq(10, 0, 0);
    dl.SfenceVma();
    const uint64_t asf = dl.pc();
    dl.Patch(bnsf, RvAsm::B(static_cast<int32_t>(asf - bnsf), 0, 10, 0));
    dl.Li32(10, (3u << 9) | (3u << 13) | (1u << 11)); dl.Csrrw(0, CSR_MSTATUS, 10);
    dl.Li32(10, static_cast<uint32_t>(kSLaunchPa)); dl.Csrrw(0, CSR_MEPC, 10);
    dl.Mret();
  }
  {
    RvAsm m(&ram, kResetPa);
    m.Li32(10, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 10);
    m.Li32(10, static_cast<uint32_t>(kRegDumpPa)); m.Csrrw(0, CSR_MSCRATCH, 10);
    m.Sd(0, 10, 0x180);
    m.Addi(10, 0, 7); m.Csrrw(0, CSR_MCOUNTEREN, 10);
    m.Addi(10, 0, -1); m.Csrrw(0, CSR_PMPADDR0, 10);
    m.Addi(10, 0, 0x1F); m.Csrrw(0, CSR_PMPCFG0, 10);
    m.Csrrw(0, CSR_MCFG_MMU, 0); m.Csrrw(0, CSR_SENVCFG, 0); m.Csrrw(0, CSR_MENVCFG, 0);
    m.Jal(0, static_cast<int32_t>(kDispPa - m.pc()));
  }

  // 6-step sequence on ONE live DUT:
  //   0: Load A64 (Bank 0), ASID=1, N=8 -> warms all 5 blocks (incl. Way 3!) -> gold_n8
  //   1: Load x86 (Bank 1), ASID=1, N=8 -> warms Bank 1 x86
  //   2: XCMD_SWITCH_BANK -> Bank 0 A64, ASID=1, N=128 -> preserves Bank 0 -> gold_n128
  //   3: ASID=2 (no sfence, same VA 0x340000 -> blk3_asid2_pa add #8!), N=8 -> gold_stride8_n8 (0 cross-ASID leak!)
  //   4: ASID=1 return, N=8 -> gold_n8 (still original add #4!)
  //   5: Live SMC write to blk_pa[3] (`add x6,x6,#8`) + cbo.flush + fence.i, ASID=1, N=8 -> gold_stride8_n8 (0 stale UOC!)
  struct Step {
    int action;  // 0=none, 1=loadA64, 2=loadX86, 3=switchBank
    uint8_t mode_key;
    bool ztso;
    uint64_t asid;
    uint64_t pt_root;
    uint64_t va;
    uint64_t smc_pa;
    uint32_t smc_word;
    std::array<uint64_t, 32> ix{};
  };
  std::array<uint64_t, 32> ia8{}, ia128{}, ix8{};
  ia8[5] = kGuestDataVa; ia8[6] = kGuestDataVa + 0x400ULL; ia8[7] = kSmcN;
  ia128[5] = kGuestDataVa; ia128[6] = kGuestDataVa + 0x400ULL; ia128[7] = kDotN;
  ix8[22] = kGuestDataVa; ix8[23] = kGuestDataVa + 0x400ULL; ix8[17] = kSmcN;
  const std::vector<Step> steps = {
      {1, pack_a64.mode_key, false, 1, kPtL3,  blk_va[0], 0ULL,      0u,          ia8},
      {2, pack_x86.mode_key, true,  1, kPtL3,  x86_va,    0ULL,      0u,          ix8},
      {3, pack_a64.mode_key, false, 1, kPtL3,  blk_va[0], 0ULL,      0u,          ia128},
      {0, pack_a64.mode_key, false, 2, kPt2L3, blk_va[0], 0ULL,      0u,          ia8},
      {0, pack_a64.mode_key, false, 1, kPtL3,  blk_va[0], 0ULL,      0u,          ia8},
      {0, pack_a64.mode_key, false, 1, kPtL3,  blk_va[0], blk_pa[3], 0x910020C6u, ia8},
  };

  auto ctx = std::make_unique<VerilatedContext>();
  auto dut = std::make_unique<Vw4_chimera_mpu_top>(ctx.get());
  ResetDut(dut.get());
  auto Tick = [&]() { dut->clk_i = 0; dut->eval(); dut->clk_i = 1; dut->eval(); };
  auto SendXcmd = [&](uint8_t op, uint64_t arg) {
    dut->chimera_xcmd_valid_i = 1; dut->chimera_xcmd_op_i = op; dut->chimera_xcmd_arg_i = arg;
    for (int w = 0; w < 64; ++w) {
      dut->clk_i = 0; dut->eval();
      const bool rdy = dut->chimera_xcmd_ready_o != 0;
      dut->clk_i = 1; dut->eval();
      if (rdy) break;
    }
    dut->chimera_xcmd_valid_i = 0;
  };

  std::vector<RunRes> sres(steps.size());
  size_t cur = 0;
  bool running = false, entered = false, exited = false;
  uint32_t c_ent = 0, c_ext = 0;
  uint64_t last_mreq = 0;
  struct ImBeat { uint64_t rdata; uint8_t id, ep, len; uint64_t rdy; };
  struct DmBeat { uint64_t rdata; uint64_t rdy; };
  std::deque<ImBeat> im_q; std::deque<DmBeat> dm_q;
  int drain = 0;

  for (uint64_t cyc = 0; cyc < 500000ULL; ++cyc) {
    dut->clk_i = 0; dut->imem_req_ready_i = 1; dut->dmem_req_ready_i = 1;
    if (!im_q.empty() && im_q.front().rdy <= cyc) {
      dut->imem_rsp_valid_i = 1; dut->imem_rsp_rdata_i = im_q.front().rdata;
      dut->imem_rsp_id_i = im_q.front().id; dut->imem_rsp_epoch_i = im_q.front().ep; dut->imem_rsp_len_i = im_q.front().len;
    } else dut->imem_rsp_valid_i = 0;
    if (!dm_q.empty() && dm_q.front().rdy <= cyc) {
      dut->dmem_rsp_valid_i = 1; dut->dmem_rsp_rdata_i = dm_q.front().rdata;
    } else dut->dmem_rsp_valid_i = 0;
    dut->eval();

    const bool im_req = dut->imem_req_valid_o && dut->imem_req_ready_i;
    const uint64_t im_a = dut->imem_req_addr_o;
    const uint8_t im_sz = dut->imem_req_size_o, im_id = dut->imem_req_id_o, im_ep = dut->imem_req_epoch_o;
    const bool im_rsp = dut->imem_rsp_valid_i && dut->imem_rsp_ready_o;
    const bool dm_req = dut->dmem_req_valid_o && dut->dmem_req_ready_i;
    const bool dm_we = dut->dmem_req_we_o != 0;
    const uint64_t dm_a = dut->dmem_req_addr_o, dm_w = dut->dmem_req_wdata_o;
    const uint8_t dm_s = dut->dmem_req_wstrb_o;
    const bool dm_rsp = dut->dmem_rsp_valid_i && dut->dmem_rsp_ready_o;

    const auto* rp = dut->rootp;
    const bool uc_hit = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__guest_uc_hit_fire_c != 0u;
    const bool uc_fill = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__af_commit_q != 0u;

    dut->clk_i = 1; dut->eval();

    if (running && cur < steps.size()) {
      if (dut->priv_mode_o == 0u) {
        if (!entered) { entered = true; c_ent = dut->commit_ctr_o; }
        if (!exited) { ++sres[cur].guest_cycles; if (uc_hit) ++sres[cur].uc_hits; if (uc_fill) ++sres[cur].uc_fills; }
      } else if (entered && !exited) {
        exited = true; c_ext = dut->commit_ctr_o;
      }
    }

    if (im_rsp) im_q.pop_front();
    if (im_req) {
      ImBeat b{};
      if (im_sz >= 3u) { b.rdata = ram.Read64(im_a & ~7ULL); b.len = 4; }
      else             { const uint32_t w = ram.Read32(im_a); b.rdata = w; b.len = ((w & 3u) == 3u) ? 4 : 2; }
      b.id = im_id; b.ep = im_ep; b.rdy = cyc + 1ULL; im_q.push_back(b);
    }
    if (dm_rsp) dm_q.pop_front();
    if (dm_req) {
      DmBeat b{};
      if (dm_we) { ram.Write64(dm_a, dm_w, dm_s); b.rdata = 0; }
      else       { b.rdata = ram.Read64(dm_a & ~7ULL); }
      b.rdy = cyc + 1ULL; dm_q.push_back(b);
    }

    const uint64_t mreq = ram.Read64(kMboxReqPa);
    if (mreq != last_mreq && dut->priv_mode_o == 3u) {
      last_mreq = mreq;
      const size_t nxt = static_cast<size_t>(mreq - 1ULL);
      if (running && cur < steps.size()) {
        sres[cur].halted = true;
        if (!exited) c_ext = dut->commit_ctr_o;
        sres[cur].retired_uops = (c_ext >= c_ent) ? uint64_t(c_ext - c_ent) : 0ULL;
        for (int r = 1; r < 32; ++r) sres[cur].x[r] = ram.Read64(kRegDumpPa + 8ULL * r);
      }
      if (nxt >= steps.size()) {
        ram.Write64(kStepCfgPa, 1ULL); ram.Write64(kMboxAckPa, mreq); running = false;
      } else {
        cur = nxt;
        const auto& sc = steps[cur];
        dut->imem_req_ready_i = 0; dut->dmem_req_ready_i = 0;
        dut->imem_rsp_valid_i = 0; dut->dmem_rsp_valid_i = 0;
        if (sc.action == 1) LoadPackIntoDut(dut.get(), pack_a64);
        else if (sc.action == 2) LoadPackIntoDut(dut.get(), pack_x86);
        else if (sc.action == 3) {
          SendXcmd(7, 2); for (int i = 0; i < 8; ++i) Tick();
          SendXcmd(4, 0); for (int i = 0; i < 4; ++i) Tick();
        }
        const uint64_t satp_v = (9ULL << 60) | ((sc.asid & 0xFFFFULL) << 44) | (sc.pt_root >> 12);
        const uint64_t scfg_v = (static_cast<uint64_t>(sc.mode_key) << 3) | 0x2ULL;
        ram.Write64(kStepCfgPa + 0ULL,  0ULL);
        ram.Write64(kStepCfgPa + 8ULL,  satp_v);
        ram.Write64(kStepCfgPa + 16ULL, scfg_v);
        ram.Write64(kStepCfgPa + 24ULL, sc.va);
        ram.Write64(kStepCfgPa + 32ULL, sc.ztso ? 1ULL : 0ULL);
        ram.Write64(kStepCfgPa + 40ULL, (cur == 0) ? 1ULL : 0ULL);
        ram.Write64(kStepCfgPa + 48ULL, sc.smc_pa);
        ram.Write64(kStepCfgPa + 56ULL, static_cast<uint64_t>(sc.smc_word));
        for (int r = 0; r < 32; ++r) ram.Write64(kStepRegsPa + 8ULL * r, sc.ix[r]);
        ram.Write64(kMboxAckPa, mreq);
        running = true; entered = false; exited = false;
      }
    }
    if (ram.Read64(kTohostPa) != 0ULL && ++drain >= 12) break;
  }

  out.sw_bank_cyc   = sres[2].guest_cycles;
  out.sw_bank_fills = sres[2].uc_fills;
  out.sw_bank_hits  = sres[2].uc_hits;
  out.asid2_sum     = static_cast<uint32_t>(sres[3].x[28]);
  out.asid1_ret_sum = static_cast<uint32_t>(sres[4].x[28]);
  out.asid1_ret_cyc = sres[4].guest_cycles;
  out.smc_pass0_sum = static_cast<uint32_t>(sres[4].x[28]);
  out.smc_pass0_cyc = sres[4].guest_cycles;
  out.smc_pass1_sum = static_cast<uint32_t>(sres[5].x[28]);
  out.smc_pass1_cyc = sres[5].guest_cycles;

  out.ctx_ok = sres[0].halted && uint32_t(sres[0].x[28]) == gold_n8 &&
               sres[1].halted && uint32_t(sres[1].x[19]) == gold_n8 &&
               sres[2].halted && uint32_t(sres[2].x[28]) == gold_n128 &&
               sres[3].halted && out.asid2_sum == gold_stride8_n8 &&
               sres[4].halted && out.asid1_ret_sum == gold_n8;
  out.smc_ok = sres[5].halted && out.smc_pass1_sum == gold_stride8_n8;
  return out;
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::string json_out = "build/w27_273b/uoc_stress.json";
  std::string variant_label = "stock_xor0";
  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--json-out") == 0 && i + 1 < argc) json_out = argv[++i];
    else if ((std::strcmp(argv[i], "--label") == 0 || std::strcmp(argv[i], "--variant") == 0) && i + 1 < argc)
      variant_label = argv[++i];
  }

  const GenericPack pack_a64 = FROM_HW_PACK(chimera_v2_hw_aarch64_v82a_v1, "aarch64_v82a_v1");
  const GenericPack pack_x86 = FROM_HW_PACK(chimera_v2_hw_x86_64_modern_v1, "x86_64_modern_v1");

  SparseRam tmp_gold_ram;
  const uint32_t kDotGold128 = SeedDotArrays(&tmp_gold_ram, kGuestDataPa, 128);
  constexpr uint64_t kDotUops128 = 1920ULL;
  std::vector<StressRec> recs;

  std::printf("=== W27.3B UOC Stress Matrix [%s] ===\n", variant_label.c_str());

  // --------------------------------------------------------------------------
  // S1: Astra's Full 5-Block A64 Stride Sweep (128K..16M) + SW Stagger + Adv
  // --------------------------------------------------------------------------
  std::printf("\n--- [S1] 5-Block A64 Dot Stride Sweep (128K..16M) + SW Stagger + Adv ---\n");
  struct StrideCase { std::string name; std::array<uint64_t, 5> va; bool uoc_dis; };
  std::vector<StrideCase> s1_cases;
  const uint32_t strides_kib[] = {128, 256, 512, 1024, 2048, 4096, 8192, 16384};
  for (uint32_t kib : strides_kib) {
    std::array<uint64_t, 5> va{};
    for (int b = 0; b < 5; ++b) va[b] = 0x00040000ULL + uint64_t(b) * uint64_t(kib) * 1024ULL;
    s1_cases.push_back({"stride_" + std::to_string(kib) + "KiB", va, false});
  }
  {
    // Astra SW stagger +36*i on 1 MiB
    std::array<uint64_t, 5> va{};
    for (int b = 0; b < 5; ++b) va[b] = 0x00040000ULL + uint64_t(b) * 0x100000ULL + uint64_t(b) * 36ULL;
    s1_cases.push_back({"stagger_1MiB_36B", va, false});
  }
  {
    // uoc_layout_stagger.py minimal +4*i stagger on 1 MiB (40B total padding!)
    std::array<uint64_t, 5> va{};
    for (int b = 0; b < 5; ++b) va[b] = 0x00040000ULL + uint64_t(b) * 0x100000ULL + uint64_t(b) * 4ULL;
    s1_cases.push_back({"stagger_1MiB_4B_min", va, false});
  }
  {
    // uoc_layout_stagger.py minimal +4*i stagger on 16 MiB
    std::array<uint64_t, 5> va{};
    for (int b = 0; b < 5; ++b) va[b] = 0x00040000ULL + uint64_t(b) * 0x1000000ULL + uint64_t(b) * 4ULL;
    s1_cases.push_back({"stagger_16MiB_4B_min", va, false});
  }
  {
    // Exact adversarial Way-4 XOR-cancellation ring: PC[17:0]==0 (collides Ways 0..2 to set 0),
    // PC[26:25]==PC[19:18] (cancels in Way-3 XOR -> collides all 5 blocks to set 0 when UOC_WAY4_HI_XOR_EN=1!),
    // while keeping every branch jump <= 64.5 MiB (inside ±128 MiB A64 B-imm26!).
    const std::array<uint64_t, 5> va = {
        0x02040000ULL, 0x060C0000ULL, 0x0A040000ULL, 0x08000000ULL, 0x04080000ULL};
    s1_cases.push_back({"adv_way4_cancel", va, false});
    std::array<uint64_t, 5> va_stag{};
    for (int b = 0; b < 5; ++b) va_stag[b] = va[b] + uint64_t(b) * 4ULL;
    s1_cases.push_back({"adv_way4_cancel_stag", va_stag, false});
  }
  {
    // UOC OFF control at 1 MiB
    std::array<uint64_t, 5> va{};
    for (int b = 0; b < 5; ++b) va[b] = 0x00040000ULL + uint64_t(b) * 0x100000ULL;
    s1_cases.push_back({"uoc_off_1MiB", va, true});
  }

  for (const auto& c : s1_cases) {
    const RunRes r = RunFiveBlockDotAt(pack_a64, c.va, c.uoc_dis, 128);
    StressRec rec{"S1_stride", c.name, r.guest_cycles, r.retired_uops, r.uc_hits, r.uc_misses, r.uc_fills,
                  uint32_t(r.x[28]), kDotGold128, kDotUops128, r.trap_cause, false};
    rec.ok = r.halted && r.trap_cause == 8ULL && rec.result_val == kDotGold128 && r.retired_uops == kDotUops128;
    Check(rec.ok, "S1 " + c.name);
    std::printf("  [%-4s] %-22s cyc=%6llu uops=%4llu hits=%3llu miss=%3llu fills=%3llu x28=%u\n",
                rec.ok ? "PASS" : "FAIL", c.name.c_str(),
                (unsigned long long)rec.guest_cycles, (unsigned long long)rec.retired_uops,
                (unsigned long long)rec.uc_hits, (unsigned long long)rec.uc_misses,
                (unsigned long long)rec.uc_fills, uint32_t(rec.result_val));
    recs.push_back(rec);
  }

  // --------------------------------------------------------------------------
  // S2: Randomized ASLR Sweep (16 Seeds 1 MiB-module + 16 Seeds random pages)
  // --------------------------------------------------------------------------
  std::printf("\n--- [S2] Randomized ASLR Sweep (16 seeds x {1MiB-raw, 1MiB-stagger, rand-page}) ---\n");
  auto XorShift = [](uint64_t& s) -> uint64_t {
    s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s;
  };
  uint64_t rng = 0x273B20261213ULL;
  uint64_t aslr_raw_sum = 0, aslr_stag_sum = 0, aslr_rand_sum = 0;
  for (int seed = 0; seed < 16; ++seed) {
    // Base VA in [0x00100000 .. 0x03600000] 4KiB-aligned so +4 MiB stays well within 128 MiB B-imm26
    const uint64_t base_pg = (1ULL + (XorShift(rng) % 50ULL)) << 20;
    const uint64_t sub_pg  = (XorShift(rng) & 0xFFULL) << 12;
    const uint64_t base_va = base_pg | sub_pg;

    std::array<uint64_t, 5> va_raw{}, va_stag{}, va_rand{};
    for (int b = 0; b < 5; ++b) {
      va_raw[b]  = base_va + uint64_t(b) * 0x100000ULL;
      va_stag[b] = base_va + uint64_t(b) * 0x100000ULL + uint64_t(b) * 4ULL;
      // Independent random 4 KiB page per block inside [0x00100000 .. 0x03F00000]
      // Avoid duplicate page VAs across the 5 blocks!
      uint64_t cand = 0;
      for (;;) {
        cand = ((1ULL + (XorShift(rng) % 60ULL)) << 20) | ((XorShift(rng) & 0xFFULL) << 12);
        bool dup = false;
        for (int p = 0; p < b; ++p) if ((va_rand[p] & ~0xFFFULL) == cand) dup = true;
        if (!dup) break;
      }
      va_rand[b] = cand;
    }

    auto RunAslr = [&](const std::string& grp, const std::string& nm, const std::array<uint64_t, 5>& va) {
      const RunRes r = RunFiveBlockDotAt(pack_a64, va, false, 128);
      StressRec rec{grp, nm, r.guest_cycles, r.retired_uops, r.uc_hits, r.uc_misses, r.uc_fills,
                    uint32_t(r.x[28]), kDotGold128, kDotUops128, r.trap_cause, false};
      rec.ok = r.halted && r.trap_cause == 8ULL && rec.result_val == kDotGold128 && r.retired_uops == kDotUops128;
      Check(rec.ok, grp + " " + nm);
      recs.push_back(rec);
      return rec;
    };
    const auto r_raw  = RunAslr("S2_aslr_1mib_raw",  "seed_" + std::to_string(seed), va_raw);
    const auto r_stag = RunAslr("S2_aslr_1mib_stag", "seed_" + std::to_string(seed), va_stag);
    const auto r_rand = RunAslr("S2_aslr_rand_page", "seed_" + std::to_string(seed), va_rand);
    aslr_raw_sum  += r_raw.guest_cycles;
    aslr_stag_sum += r_stag.guest_cycles;
    aslr_rand_sum += r_rand.guest_cycles;
  }
  std::printf("  [PASS] S2 ASLR 16-seed avg cycles: 1MiB_raw=%.1f  1MiB_stagger=%.1f  rand_page=%.1f\n",
              double(aslr_raw_sum) / 16.0, double(aslr_stag_sum) / 16.0, double(aslr_rand_sum) / 16.0);

  // --------------------------------------------------------------------------
  // S3: Realistic Skewed 6-Function Hotspot Distribution (Varying Sizes)
  // --------------------------------------------------------------------------
  std::printf("\n--- [S3] Skewed 6-Function Hotspot Distribution (Varying Sizes 20B..60B) ---\n");
  const std::array<int, 6> body_adds   = {10, 8, 6, 4, 3, 2};    // 56B, 48B, 40B, 32B, 28B, 24B
  const std::array<int, 6> inner_iters = {16, 10, 7, 5, 3, 2};   // heavily skewed Zipf execution weights!
  constexpr int kOuterN = 24;
  const HotspotGold hgold = ComputeHotspotGolden(body_adds, inner_iters, kOuterN);

  // Unstaggered 1 MiB pages (`0x100000 .. 0x600000`) vs uoc_layout_stagger.py exact optimal offsets (`0, 4, 8, 12, 44, 52`)
  const std::array<uint64_t, 6> hot_raw  = {0x100000ULL, 0x200000ULL, 0x300000ULL, 0x400000ULL, 0x500000ULL, 0x600000ULL};
  const std::array<uint64_t, 6> hot_stag = {0x100000ULL, 0x200004ULL, 0x300008ULL, 0x40000CULL, 0x50002CULL, 0x600034ULL};
  for (int mode = 0; mode < 2; ++mode) {
    const std::string nm = (mode == 0) ? "hotspot_6fn_1mib_raw" : "hotspot_6fn_1mib_stagger";
    const RunRes r = RunSkewedHotspot(pack_a64, (mode == 0) ? hot_raw : hot_stag, body_adds, inner_iters, kOuterN);
    StressRec rec{"S3_hotspot", nm, r.guest_cycles, r.retired_uops, r.uc_hits, r.uc_misses, r.uc_fills,
                  uint32_t(r.x[1]), hgold.x1_sum, hgold.retired_uops, r.trap_cause, false};
    rec.ok = r.halted && r.trap_cause == 8ULL && rec.result_val == hgold.x1_sum && r.retired_uops == hgold.retired_uops;
    Check(rec.ok, "S3 " + nm);
    std::printf("  [%-4s] %-26s cyc=%6llu uops=%5llu (exp=%5llu) hits=%4llu miss=%4llu fills=%4llu sum=%u\n",
                rec.ok ? "PASS" : "FAIL", nm.c_str(),
                (unsigned long long)rec.guest_cycles, (unsigned long long)rec.retired_uops,
                (unsigned long long)hgold.retired_uops,
                (unsigned long long)rec.uc_hits, (unsigned long long)rec.uc_misses,
                (unsigned long long)rec.uc_fills, uint32_t(rec.result_val));
    recs.push_back(rec);
  }

  // --------------------------------------------------------------------------
  // S4: Cross-Page SMC Invalidation + Multi-Context (SWITCH_BANK + ASID 1->2->1)
  // --------------------------------------------------------------------------
  std::printf("\n--- [S4] Live SMC (Block 3 Way-3 Patch) + Multi-Context (SWITCH_BANK + ASID) ---\n");
  const S4Out s4 = RunSmcAndMultiContext(pack_a64, pack_x86);
  Check(s4.ctx_ok, "S4 multi-context (Bank0<->Bank1 SWITCH_BANK + ASID 1->2->1 0 cross-ASID leak)");
  Check(s4.smc_ok, "S4 live SMC (Block 3 patched add #4->#8 + fence.i -> 0 stale UOC hit)");
  std::printf("  [%-4s] S4 Multi-Context: sw_bank_cyc=%llu sw_hits=%llu sw_fills=%llu asid2=%u(exp=%u) asid1_ret=%u\n",
              s4.ctx_ok ? "PASS" : "FAIL",
              (unsigned long long)s4.sw_bank_cyc, (unsigned long long)s4.sw_bank_hits,
              (unsigned long long)s4.sw_bank_fills, s4.asid2_sum, s4.asid2_exp, s4.asid1_ret_sum);
  std::printf("  [%-4s] S4 Live SMC:      pass0=%u(%lluc) -> patched pass1=%u(exp=%u, %lluc)\n",
              s4.smc_ok ? "PASS" : "FAIL", s4.smc_pass0_sum, (unsigned long long)s4.smc_pass0_cyc,
              s4.smc_pass1_sum, s4.smc_pass1_exp, (unsigned long long)s4.smc_pass1_cyc);

  // Emit JSON
  {
    std::ofstream jf(json_out);
    jf << "{\n  \"variant\": \"" << JsonEsc(variant_label) << "\",\n";
    jf << "  \"passed\": " << g_pass << ",\n  \"failed\": " << g_fail << ",\n";
    jf << "  \"s4_smc_and_ctx\": {\n";
    jf << "    \"ctx_ok\": " << (s4.ctx_ok ? "true" : "false") << ",\n";
    jf << "    \"smc_ok\": " << (s4.smc_ok ? "true" : "false") << ",\n";
    jf << "    \"sw_bank_cyc\": " << s4.sw_bank_cyc << ",\n";
    jf << "    \"sw_bank_hits\": " << s4.sw_bank_hits << ",\n";
    jf << "    \"sw_bank_fills\": " << s4.sw_bank_fills << ",\n";
    jf << "    \"asid2_sum\": " << s4.asid2_sum << ",\n";
    jf << "    \"asid2_exp\": " << s4.asid2_exp << ",\n";
    jf << "    \"asid1_ret_sum\": " << s4.asid1_ret_sum << ",\n";
    jf << "    \"smc_pass0_sum\": " << s4.smc_pass0_sum << ",\n";
    jf << "    \"smc_pass1_sum\": " << s4.smc_pass1_sum << ",\n";
    jf << "    \"smc_pass1_exp\": " << s4.smc_pass1_exp << "\n";
    jf << "  },\n";
    jf << "  \"records\": [\n";
    for (size_t i = 0; i < recs.size(); ++i) {
      const auto& r = recs[i];
      jf << "    {\"group\": \"" << JsonEsc(r.group) << "\", \"name\": \"" << JsonEsc(r.name)
         << "\", \"guest_cycles\": " << r.guest_cycles
         << ", \"retired_uops\": " << r.retired_uops
         << ", \"uc_hits\": " << r.uc_hits
         << ", \"uc_misses\": " << r.uc_misses
         << ", \"uc_fills\": " << r.uc_fills
         << ", \"result_val\": " << r.result_val
         << ", \"expected_val\": " << r.expected_val
         << ", \"ok\": " << (r.ok ? "true" : "false") << "}"
         << ((i + 1 < recs.size()) ? ",\n" : "\n");
    }
    jf << "  ]\n}\n";
  }

  std::printf("\nWrote %s\nRESULT (tb_w27_273b_uoc_stress [%s]): %d passed, %d failed\n",
              json_out.c_str(), variant_label.c_str(), g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}
