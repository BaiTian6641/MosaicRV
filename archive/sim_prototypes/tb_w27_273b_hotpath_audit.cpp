// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w27_273b_hotpath_audit.cpp
// Wave 27 Phase 27.3 Track 27.3B:
//   Full-Lifecycle Chimera Hot-Path Profiler & 2.36x Supply-Gap Root-Cause Audit
//
// Instruments live production `Vw4_chimera_mpu_top` (`W4_STD_PROD`,
// `ENABLE_TILE_L0=1`, `ENABLE_TMA_PMU=1`) across:
//   1. 4-Chain Accumulation (`N=128`, ILP4): Native RV64, AArch64, Wasm 2.0, x86-64
//      (plus counterfactual x86-64 runs isolating AUX6 pressure vs bundle width)
//   2. Scalar Dot Product (`N=128`, `array_dot_128`): Native RV64, AArch64
//      (DuC OFF / cold / pre-warmed), Wasm 2.0 (canonical W3C `.wasm`), x86-64
//   3. Full-Lifecycle Phases:
//      (a) Pack load / validation / activation cycles per pack
//      (b) Cold start -> warm steady-state (pre-warmed N=4 -> N=128, 0 fills)
//      (c) Context switches: `XCMD_SWITCH_BANK` (0 refills), `XCMD_INVALIDATE`
//          + reload, and `satp.ASID 1 -> 2 -> 1`
//      (d) Cross-page (0xFFF->0x1000) & cross-16B-window splices (A64 + x86-64)
//      (e) Live `scause=22` deopt (`UOP_TAG_GUARD_EQ` miss & `UOP_SYSTEM` intercept)
//
// Decomposes EVERY guest cycle into mutually exclusive frontend/backend buckets
// (verified `sum == guest_cycles`) plus orthogonal AUX6, NBTB, bundle-width,
// superblock-PC, ROB/DBUF, and W27.1B TMA diagnostic telemetry, emitting JSON.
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
#include <map>
#include <memory>
#include <sstream>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

#include "Vw4_chimera_mpu_top.h"
#include "Vw4_chimera_mpu_top___024root.h"

#include "aarch64_v82a_v1_hw.h"
#include "wasm_std_chimera_data.h"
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
  out.reserve(s.size() + 8);
  for (char c : s) {
    if (c == '"') out += "\\\"";
    else if (c == '\\') out += "\\\\";
    else if (c == '\n') out += "\\n";
    else out.push_back(c);
  }
  return out;
}

// ============================================================================
// Physical & Virtual Memory Map (matches tb_w25_chimera_omni_real_workloads)
// ============================================================================
constexpr uint64_t kResetPa      = 0x80000000ULL;
constexpr uint64_t kTrapMPa      = 0x80002000ULL;
constexpr uint64_t kSLaunchPa    = 0x80020000ULL;
constexpr uint64_t kTrapSPa      = 0x80024000ULL;
constexpr uint64_t kRegDumpPa    = 0x80030000ULL;
constexpr uint64_t kDeoptDumpPa  = 0x80030400ULL;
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
constexpr uint64_t kLinMemVa     = 0x00050000ULL;
constexpr uint64_t kLinMemPa     = 0x80050000ULL;

constexpr uint64_t kPteV = 1ULL << 0;
constexpr uint64_t kPteR = 1ULL << 1;
constexpr uint64_t kPteW = 1ULL << 2;
constexpr uint64_t kPteX = 1ULL << 3;
constexpr uint64_t kPteU = 1ULL << 4;
constexpr uint64_t kPteA = 1ULL << 6;
constexpr uint64_t kPteD = 1ULL << 7;

constexpr uint16_t CSR_SSTATUS        = 0x100;
constexpr uint16_t CSR_STVEC          = 0x105;
constexpr uint16_t CSR_SENVCFG        = 0x10A;
constexpr uint16_t CSR_SSCRATCH       = 0x140;
constexpr uint16_t CSR_SEPC           = 0x141;
constexpr uint16_t CSR_SCAUSE         = 0x142;
constexpr uint16_t CSR_STVAL          = 0x143;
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
constexpr uint16_t CSR_CYCLE          = 0xC00;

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
  void Addw(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x00, rs2, rs1, 0, rd, 0x3B)); }
  void Mulw(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x01, rs2, rs1, 0, rd, 0x3B)); }
  void Or(uint32_t rd, uint32_t rs1, uint32_t rs2)    { W(R(0x00, rs2, rs1, 6, rd, 0x33)); }
  void Addi(uint32_t rd, uint32_t rs1, int32_t imm)   { W(I(imm, rs1, 0, rd, 0x13)); }
  void Slli(uint32_t rd, uint32_t rs1, uint32_t sh)   { W(I(int32_t(sh & 63u), rs1, 1, rd, 0x13)); }
  void Srli(uint32_t rd, uint32_t rs1, uint32_t sh)   { W(I(int32_t(sh & 63u), rs1, 5, rd, 0x13)); }
  void Lui(uint32_t rd, uint32_t imm20)               { W(U(imm20, rd, 0x37)); }
  void Lw(uint32_t rd, uint32_t rs1, int32_t imm)     { W(I(imm, rs1, 2, rd, 0x03)); }
  void Ld(uint32_t rd, uint32_t rs1, int32_t imm)     { W(I(imm, rs1, 3, rd, 0x03)); }
  void Sd(uint32_t rs2, uint32_t rs1, int32_t imm)    { W(S(imm, rs2, rs1, 3, 0x23)); }
  void Beq(uint32_t rs1, uint32_t rs2, int32_t off)   { W(B(off, rs2, rs1, 0)); }
  void Bne(uint32_t rs1, uint32_t rs2, int32_t off)   { W(B(off, rs2, rs1, 1)); }
  void Jal(uint32_t rd, int32_t off)                  { W(J(off, rd)); }
  void Csrrw(uint32_t rd, uint32_t csr, uint32_t rs)  { W(I(int32_t(csr), rs, 1, rd, 0x73)); }
  void Csrrs(uint32_t rd, uint32_t csr, uint32_t rs)  { W(I(int32_t(csr), rs, 2, rd, 0x73)); }
  void Csrrc(uint32_t rd, uint32_t csr, uint32_t rs)  { W(I(int32_t(csr), rs, 3, rd, 0x73)); }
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

// ============================================================================
// Generic Pack Representation
// ============================================================================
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

GenericPack FromWasmStdPack() {
  GenericPack p;
  p.name      = "wasm_core_v1";
  p.mode_key  = 0x01;
  p.pack_hash = wasm_std_chimera::kPackHash;
  p.omni_cfg  = (1u << 9);
  p.sw0       = wasm_std_chimera::kManifestSw0;
  p.sw1       = wasm_std_chimera::kManifestSw1;
  p.sw2       = wasm_std_chimera::kManifestSw2;
  p.sw3       = wasm_std_chimera::kManifestSw3;
  p.lut_ctrl  = wasm_std_chimera::kLutCtrlWord;
  for (const auto& e : wasm_std_chimera::GetLutEntries()) p.luts.push_back({e.idx, e.sw0, e.sw1, e.sw2});
  for (const auto& c : wasm_std_chimera::GetCamEntries()) p.cams.push_back({c.idx, c.mask, c.pat, c.ctrl, c.desc, c.imm});
  p.pvm = wasm_std_chimera::GetParseVmProg();
  for (const auto& t : wasm_std_chimera::GetTplEntries()) {
    uint64_t w = t.word;
    if (t.idx == 2u)      w |= (1ULL << 22);
    else if (t.idx == 3u) w |= (2ULL << 22);
    else if (t.idx == 6u) w |= (3ULL << 22);
    p.tpls.push_back({t.idx, w});
  }
  return p;
}

// Helpers to build the exact Stack-RAT live pack used by T06_ILP4 & T10 deopt
constexpr uint64_t PackLutCtrl(uint8_t op_shift, uint8_t op_mask,
                               uint8_t mode_val, uint8_t mode_mask,
                               bool en = true) {
  return (en ? 1ULL : 0ULL) |
         (static_cast<uint64_t>(op_shift & 0x3Fu) << 1) |
         (static_cast<uint64_t>(op_mask) << 7) |
         (static_cast<uint64_t>(mode_val) << 15) |
         (static_cast<uint64_t>(mode_mask) << 23);
}
constexpr uint64_t PackBf16(uint8_t bit_off, uint8_t bit_len, bool is_signed = false,
                            uint8_t /*scale*/ = 0, uint8_t dst_slot = 0) {
  return static_cast<uint64_t>(bit_off & 0x3Fu) |
         (static_cast<uint64_t>((bit_off >> 6) & 0x1u) << 15) |
         (static_cast<uint64_t>(bit_len & 0x1Fu) << 6) |
         (static_cast<uint64_t>((bit_len >> 5) & 0x1u) << 14) |
         (is_signed ? (1ULL << 11) : 0ULL) |
         (static_cast<uint64_t>(dst_slot & 0x3u) << 12);
}
constexpr uint64_t PackLutSw0(uint8_t len, uint8_t tid, bool to_vm = false, uint8_t vm_pc = 0) {
  return 1ULL |
         (static_cast<uint64_t>(len & 0x1Fu) << 1) |
         (static_cast<uint64_t>(tid & 0x3Fu) << 6) |
         (to_vm ? (1ULL << 12) : 0ULL) |
         (static_cast<uint64_t>(vm_pc) << 13);
}
constexpr uint64_t PackLutDesc(uint64_t f0, uint64_t f1 = 0, uint64_t f2 = 0, uint64_t f3 = 0) {
  return (f0 & 0xFFFFULL) | ((f1 & 0xFFFFULL) << 16) | ((f2 & 0xFFFFULL) << 32) | ((f3 & 0xFFFFULL) << 48);
}
constexpr uint64_t PackTplWord(
    uint8_t kind, uint8_t dom, uint8_t pop_cnt, bool push_en, bool macro_cont, bool use_imm,
    bool wr_aux6, bool rd_aux6, bool ext_alu, bool flag0, bool flag1,
    uint8_t native_op, uint8_t aux_ctrl = 0, bool is_sys = false,
    uint8_t aux_ext = 0, bool aux_ext_en = false, uint32_t imm32 = 0) {
  return (static_cast<uint64_t>(kind & 0xFu)) |
         (static_cast<uint64_t>(dom & 0x3u) << 4) |
         (static_cast<uint64_t>(pop_cnt & 0x3u) << 6) |
         (push_en ? (1ULL << 8) : 0ULL) |
         (macro_cont ? (1ULL << 9) : 0ULL) |
         (use_imm ? (1ULL << 10) : 0ULL) |
         (wr_aux6 ? (1ULL << 11) : 0ULL) |
         (rd_aux6 ? (1ULL << 12) : 0ULL) |
         (ext_alu ? (1ULL << 13) : 0ULL) |
         (flag0 ? (1ULL << 14) : 0ULL) |
         (flag1 ? (1ULL << 15) : 0ULL) |
         (static_cast<uint64_t>(native_op & 0x3Fu) << 16) |
         (static_cast<uint64_t>(aux_ctrl & 0x7u) << 22) |
         (is_sys ? (1ULL << 27) : 0ULL) |
         (static_cast<uint64_t>(aux_ext & 0x7u) << 28) |
         (aux_ext_en ? (1ULL << 31) : 0ULL) |
         (static_cast<uint64_t>(imm32) << 32);
}

GenericPack BuildStackRatBenchPack(const std::string& name, uint8_t mode_key,
                                   uint32_t hash, uint32_t omni_cfg,
                                   uint8_t tag_mask6 = 1u, uint16_t tag_expect = 1u, uint16_t tag_deopt_id = 0x101u) {
  GenericPack p;
  p.name      = name;
  p.mode_key  = mode_key;
  p.pack_hash = hash;
  p.omni_cfg  = omni_cfg;
  p.sw0       = (static_cast<uint64_t>(hash) << 32) | hash;
  p.sw1       = (0x01FF4000ULL << 32) | 0x43484D34ULL;  // stack_rat + full caps
  p.sw2       = (64ULL << 48) | (48ULL << 32) | (32ULL << 16) | 0ULL;
  p.sw3       = 0x1ULL | 0x2ULL | 0x8ULL;  // linmem + stack_rat + active
  p.lut_ctrl  = PackLutCtrl(0, 0xFF, mode_key, 0xFF, true);
  p.pvm.push_back(0x0000000000000008ULL);  // pc=0: ACCEPT

  p.tpls.push_back({1,  PackTplWord(1,  0, 0, true,  false, false, false, false, false, false, false, 0)});
  p.tpls.push_back({2,  PackTplWord(2,  0, 1, false, false, false, false, false, false, false, false, 0)});
  p.tpls.push_back({3,  PackTplWord(10, 0, 1, true,  false, false, false, false, false, false, false, 0, 2)});
  p.tpls.push_back({4,  PackTplWord(4,  0, 0, true,  false, true,  false, false, false, false, false, 15)});
  p.tpls.push_back({5,  PackTplWord(6,  0, 2, true,  false, false, false, false, false, false, false, 10)});
  p.tpls.push_back({6,  PackTplWord(7,  0, 2, true,  false, false, false, false, false, false, false, 8)});
  p.tpls.push_back({7,  PackTplWord(6,  0, 1, true,  false, true,  false, false, false, false, false, 6, 0, false, 0, false, 1)});
  p.tpls.push_back({8,  PackTplWord(6,  0, 0, false, false, true,  false, false, true,  false, false, 59,
                                    tag_mask6 & 7u, false, (tag_mask6 >> 3) & 7u, true,
                                    (static_cast<uint32_t>(tag_expect) << 16) | tag_deopt_id)});
  p.tpls.push_back({9,  PackTplWord(13, 0, 1, false, false, true,  false, false, false, true,  false, 0, 1)});
  p.tpls.push_back({10, PackTplWord(11, 0, 2, false, false, false, false, false, false, false, false, 0, 3)});
  p.tpls.push_back({11, PackTplWord(6,  0, 0, false, false, false, false, false, false, false, false, 0, 0, true)});
  p.tpls.push_back({12, PackTplWord(0,  0, 0, false, false, false, false, false, false, false, false, 0)});

  p.luts.push_back({0x01, PackLutSw0(1, 12), 0, 0});
  p.luts.push_back({0x20, PackLutSw0(2, 1), PackLutDesc(PackBf16(8, 8, false, 0, 0)), 0});
  p.luts.push_back({0x21, PackLutSw0(2, 2), PackLutDesc(PackBf16(8, 8, false, 0, 0)), 0});
  p.luts.push_back({0x28, PackLutSw0(3, 3), PackLutDesc(0, PackBf16(8, 16, false, 0, 1)), 0});
  p.luts.push_back({0x41, PackLutSw0(2, 4), PackLutDesc(PackBf16(8, 8, true, 0, 0)), 0});
  p.luts.push_back({0x6A, PackLutSw0(1, 5), 0, 0});
  p.luts.push_back({0x6C, PackLutSw0(1, 6), 0, 0});
  p.luts.push_back({0x76, PackLutSw0(2, 7), PackLutDesc(PackBf16(8, 8, false, 0, 0)), 0});
  p.luts.push_back({0x80, PackLutSw0(2, 8), PackLutDesc(PackBf16(8, 8, false, 0, 0)), 0});
  p.luts.push_back({0x81, PackLutSw0(2, 9), PackLutDesc(0, PackBf16(8, 8, true, 0, 1)), 0});
  p.luts.push_back({0x82, PackLutSw0(1, 10), 0, 0});
  p.luts.push_back({0xFF, PackLutSw0(1, 11), 0, 0});
  return p;
}

// ============================================================================
// Detailed Per-Cycle Hot-Path Telemetry
// ============================================================================
struct SbStat {
  uint64_t hits_accepted = 0;
  uint64_t be_stall_cyc = 0;
  uint64_t nbtb_exact = 0;
  uint64_t nbtb_miss = 0;
  uint32_t uop_cnt = 0;
  uint32_t guest_bytes = 0;
  uint32_t tail_kind = 0;
  uint32_t wr_aux6_cnt = 0;
  uint32_t rd_aux6_cnt = 0;
};

struct PackLoadStats {
  uint64_t total_cycles = 0;
  uint64_t cfg_words = 0;
  uint64_t cfg_wait_cycles = 0;
  uint64_t xcmd_cycles = 0;
  bool ok = false;
  bool cfg_err = false;
  uint32_t active_hash = 0;
};

struct AuditStats {
  std::string id;
  std::string isa;
  std::string pack_name;
  std::string notes;
  bool halted = false;
  bool golden_ok = false;

  // Lifecycle top-level
  PackLoadStats pack_load{};
  uint64_t boot_to_guest_cycles = 0;
  uint64_t guest_cycles = 0;
  uint64_t exit_to_tohost_cycles = 0;
  uint64_t total_cycles = 0;
  uint64_t retired_uops = 0;
  uint64_t guest_ops = 0;
  uint64_t trap_cause = 0;
  uint64_t trap_epc = 0;
  uint64_t trap_tval = 0;
  bool smode_deopt_taken = false;
  uint64_t scause = 0;
  uint64_t stval = 0;
  uint64_t sepc = 0;
  uint64_t c_deopt_trap_to_stvec = 0;

  // Mutually exclusive guest-cycle decomposition (sum == guest_cycles!)
  uint64_t cyc_redirect_flush = 0;
  uint64_t cyc_warm_hit_accept = 0;
  uint64_t cyc_warm_hit_be_stall = 0;
  uint64_t cyc_warm_xpage_wait = 0;
  uint64_t cyc_warm_nbtb_bubble = 0;
  uint64_t cyc_cold_decode_fill = 0;
  uint64_t cyc_cold_probe_fetch = 0;
  uint64_t cyc_trap_exit_drain = 0;

  // Sub-breakdown of warm hit-to-accept backend stalls
  uint64_t be_stall_dbuf_not_room = 0;
  uint64_t be_stall_aux6_low_free = 0;
  uint64_t be_stall_rob_or_other = 0;
  uint64_t be_stall_hi_dict = 0;

  // Sub-breakdown of cold_decode_fill (MCP2 /2 + ParseVM CAM vs VM_RUN vs LUT vs Emit)
  uint64_t cold_dec_mcp2_idle = 0;
  uint64_t cold_dec_cam_scan = 0;
  uint64_t cold_dec_vm_run = 0;
  uint64_t cold_dec_lut_eval = 0;
  uint64_t cold_dec_wait_win = 0;
  uint64_t cold_dec_idle_emit = 0;
  uint32_t pvm_cam_hits = 0;
  uint32_t pvm_vm_accepts = 0;

  // Sub-breakdown of cold_probe_fetch
  uint64_t cold_itlb_or_pmp_cyc = 0;
  uint64_t cold_ic_req_rsp_cyc = 0;
  uint64_t cold_sync_or_redir_cyc = 0;
  uint64_t cold_anchor_probe_cyc = 0;

  // Bundle width & UOC hit/miss/fill
  std::array<uint64_t, 5> warm_bundle_uops_hist{};
  std::array<uint64_t, 5> cold_bundle_uops_hist{};
  std::array<uint64_t, 5> inj_push_uops_hist{};
  std::array<uint64_t, 5> retire_uops_hist{};
  uint64_t warm_emitted_uops = 0;
  uint64_t cold_emitted_uops = 0;
  uint64_t uc_hit_fires = 0;
  uint64_t uc_probe_misses = 0;
  uint64_t uc_fills = 0;
  uint32_t uc_hw_hits = 0;
  uint32_t uc_hw_misses = 0;
  uint32_t uc_hw_fills = 0;
  uint32_t uc_hw_invs = 0;

  // Branch / NBTB / Stream / Cross-page telemetry
  uint64_t s2_branch_hits = 0;
  uint64_t s2_nbtb_exact_hits = 0;
  uint64_t s2_nbtb_misses = 0;
  uint64_t stream_enter_cnt = 0;
  uint64_t stream_exit_xpage_cnt = 0;
  uint64_t stream_exit_miss_cnt = 0;
  uint64_t xpage_16b_hits = 0;
  uint64_t br_rec_fire_cnt = 0;
  uint64_t fetch_redir_cnt = 0;
  uint64_t rob_flush_cnt = 0;
  uint64_t cvm_need_more_cyc = 0;

  // AUX6 / Flag Renamer & Backend Pressure
  uint64_t aux6_alloc_stall_cyc = 0;
  uint64_t aux6_free_lt4_cyc = 0;
  uint64_t aux6_free_zero_cyc = 0;
  uint64_t aux6_free_min = 999;
  uint64_t aux6_free_sum = 0;
  uint64_t aux6_wr_uops_alloc = 0;
  uint64_t aux6_rd_uops_alloc = 0;
  uint64_t aux6_wr_uops_ret = 0;
  uint64_t aux6_rd_stall_cyc = 0;
  uint64_t aux6_rd0_used_cyc = 0;
  uint64_t aux6_rd1_used_cyc = 0;
  uint64_t dbuf_not_room_cyc = 0;
  uint64_t dbuf_occ_sum = 0;
  uint64_t dbuf_occ_max = 0;
  uint64_t rob_occ_sum = 0;
  uint64_t rob_occ_max = 0;
  uint64_t iq_push_valid_cyc = 0;
  uint64_t fe_pf_cnt_max = 0;

  // W27.1B Orthogonal TMA diagnostic PMU deltas during guest execution
  std::array<uint32_t, 24> tma_diag{};

  // Per-PC warm superblock map
  std::map<uint64_t, SbStat> sb_map;

  std::array<uint64_t, 32> x{};
};

struct LiveCfg {
  const GenericPack* pack = nullptr;
  uint8_t mode_key = 0;
  bool enable_aux6 = false;
  bool enable_linmem = false;
  bool enable_ztso = false;
  bool enable_sys_int = true;
  bool uoc_dis = false;
  bool delegate_cause22 = false;
  uint64_t satp_asid = 1ULL;
  uint64_t entry_va = kGuestCodeVa;
  uint64_t linmem_base = kLinMemVa;
  uint64_t linmem_limit = 0x4000ULL;
  uint64_t max_cycles = 120000ULL;
  std::array<uint64_t, 32> init_x{};
  std::vector<std::pair<uint64_t, uint64_t>> extra_code_pages;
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

void InstallSv48Runtime(SparseRam* ram, const LiveCfg& cfg) {
  const uint64_t kHostLeaf  = kPteV | kPteR | kPteW | kPteX | kPteA | kPteD;
  const uint64_t kGuestCode = kPteV | kPteR | kPteX | kPteU | kPteA | kPteD;
  const uint64_t kGuestData = kPteV | kPteR | kPteW | kPteU | kPteA | kPteD;

  Map4K(ram, true, kSLaunchPa,   kSLaunchPa,   kHostLeaf);
  Map4K(ram, true, kTrapSPa,     kTrapSPa,     kHostLeaf);
  Map4K(ram, true, kRegDumpPa,   kRegDumpPa,   kHostLeaf);
  Map4K(ram, true, kGuestDataPa, kGuestDataPa, kHostLeaf);

  for (uint64_t off = 0; off < 0x4000ULL; off += 0x1000ULL) {
    Map4K(ram, false, kGuestCodeVa + off, kGuestCodePa + off, kGuestCode);
    Map4K(ram, false, kGuestDataVa + off, kGuestDataPa + off, kGuestData);
    Map4K(ram, false, kLinMemVa + off,    kLinMemPa + off,    kGuestData);
  }
  for (const auto& ep : cfg.extra_code_pages) {
    Map4K(ram, false, ep.first, ep.second, kGuestCode);
  }

  // S-Mode Delegated Deopt Handler (`kTrapSPa`)
  {
    RvAsm st(ram, kTrapSPa);
    st.Csrrw(28, CSR_SSCRATCH, 28);
    st.Csrrs(29, CSR_CYCLE, 0);
    st.Sd(29, 28, 0x18);
    st.Csrrs(30, CSR_SCAUSE, 0);
    st.Sd(30, 28, 0x00);
    st.Csrrs(31, CSR_STVAL, 0);
    st.Sd(31, 28, 0x08);
    st.Csrrs(29, CSR_SEPC, 0);
    st.Sd(29, 28, 0x10);
    st.Csrrw(28, CSR_SSCRATCH, 28);
    st.Csrrw(0, CSR_SCFG_CHIMERA, 0);
    st.Csrrw(0, CSR_SSYS_INTERCEPT, 0);
    st.Ecall();
  }

  // M-Mode Trap Handler (`kTrapMPa`)
  {
    RvAsm mt(ram, kTrapMPa);
    mt.Csrrw(28, CSR_MSCRATCH, 28);
    for (uint32_t r = 1; r <= 31; ++r) {
      if (r != 28) mt.Sd(r, 28, static_cast<int32_t>(8 * r));
    }
    mt.Csrrw(5, CSR_MSCRATCH, 28);
    mt.Sd(5, 28, 8 * 28);
    mt.Csrrs(6, CSR_MCAUSE, 0);
    mt.Sd(6, 28, 0x100);
    mt.Csrrs(7, CSR_MTVAL, 0);
    mt.Sd(7, 28, 0x108);
    mt.Csrrs(8, CSR_MEPC, 0);
    mt.Sd(8, 28, 0x110);
    mt.Csrrw(0, CSR_SCFG_CHIMERA, 0);
    auto FlushLines = [&](uint64_t pa, int n) {
      mt.Li32(13, static_cast<uint32_t>(pa));
      for (int i = 0; i < n; ++i) {
        mt.CboFlush(13);
        mt.Addi(13, 13, 64);
      }
    };
    FlushLines(kRegDumpPa, 18);
    mt.Fence();
    mt.Addi(10, 0, 1);
    mt.Li32(11, static_cast<uint32_t>(kTohostPa));
    mt.Sd(10, 11, 0);
    mt.CboFlush(11);
    mt.Fence();
    mt.Wfi();
  }

  // S-Mode Launcher (`kSLaunchPa`)
  {
    RvAsm s(ram, kSLaunchPa);
    s.Li64(10, cfg.enable_linmem ? cfg.linmem_base : 0ULL, 11);
    s.Csrrw(0, CSR_SLINMEM_BASE, 10);
    s.Li64(10, cfg.enable_linmem ? cfg.linmem_limit : 0ULL, 11);
    s.Csrrw(0, CSR_SLINMEM_LIMIT, 10);
    s.Li32(10, cfg.enable_sys_int ? 0x3u : 0x0u);
    s.Csrrw(0, CSR_SSYS_INTERCEPT, 10);
    s.Csrrw(0, CSR_SAUX6, 0);
    const uint32_t scfg = (cfg.uoc_dis ? (1u << 11) : 0u) |
                          (static_cast<uint32_t>(cfg.mode_key) << 3) |
                          (cfg.enable_aux6 ? 0x2u : 0x0u) |
                          (cfg.enable_linmem ? 0x1u : 0x0u);
    s.Li32(10, scfg);
    s.Csrrw(0, CSR_SCFG_CHIMERA, 10);
    s.Li64(10, cfg.entry_va, 11);
    s.Csrrw(0, CSR_SEPC, 10);
    s.Li32(10, 1u << 8);
    s.Csrrc(0, CSR_SSTATUS, 10);
    for (int r = 0; r < 32; ++r) ram->Write64(kSLaunchPa + 0x800ULL + 8ULL * r, cfg.init_x[r]);
    s.Li32(28, static_cast<uint32_t>(kSLaunchPa + 0x800ULL));
    for (uint32_t r = 1; r <= 31; ++r) {
      if (r != 28) s.Ld(r, 28, static_cast<int32_t>(8 * r));
    }
    s.Ld(28, 28, 8 * 28);
    s.Sret();
  }

  // M-Mode Reset Vector (`kResetPa`)
  {
    RvAsm m(ram, kResetPa);
    m.Li32(10, static_cast<uint32_t>(kTrapMPa));
    m.Csrrw(0, CSR_MTVEC, 10);
    m.Li32(10, static_cast<uint32_t>(kRegDumpPa));
    m.Csrrw(0, CSR_MSCRATCH, 10);
    m.Li32(10, static_cast<uint32_t>(kTrapSPa));
    m.Csrrw(0, CSR_STVEC, 10);
    m.Li32(10, static_cast<uint32_t>(kDeoptDumpPa));
    m.Csrrw(0, CSR_SSCRATCH, 10);
    m.Li32(10, cfg.delegate_cause22 ? (1u << 22) : 0u);
    m.Csrrw(0, CSR_MEDELEG, 10);
    m.Addi(10, 0, 7);
    m.Csrrw(0, CSR_MCOUNTEREN, 10);
    m.Addi(10, 0, -1);
    m.Csrrw(0, CSR_PMPADDR0, 10);
    m.Addi(10, 0, 0x1F);
    m.Csrrw(0, CSR_PMPCFG0, 10);
    m.Li32(10, (3u << 9) | (3u << 13) | (1u << 11));
    m.Csrrw(0, CSR_MSTATUS, 10);
    m.Addi(10, 0, cfg.enable_ztso ? 1 : 0);
    m.Csrrw(0, CSR_MCFG_ZTSO, 10);
    m.Csrrw(0, CSR_MCFG_MMU, 0);
    m.Csrrw(0, CSR_SENVCFG, 0);
    m.Csrrw(0, CSR_MENVCFG, 0);
    m.Li64(10, (9ULL << 60) | ((cfg.satp_asid & 0xFFFFULL) << 44) | (kPtL3 >> 12), 11);
    m.Csrrw(0, CSR_SATP, 10);
    m.SfenceVma();
    m.Li32(10, static_cast<uint32_t>(kSLaunchPa));
    m.Csrrw(0, CSR_MEPC, 10);
    m.Mret();
  }
}

void ResetDut(Vw4_chimera_mpu_top* dut) {
  auto RawTick = [&]() {
    dut->clk_i = 0; dut->eval();
    dut->clk_i = 1; dut->eval();
  };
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
  for (int i = 0; i < 6; ++i) RawTick();
  dut->rst_ni = 1;
  for (int i = 0; i < 16 && dut->rst_sync_o != 0; ++i) RawTick();
}

PackLoadStats LoadPackIntoDut(Vw4_chimera_mpu_top* dut, const GenericPack& pack) {
  PackLoadStats ps{};
  auto RawTick = [&]() {
    dut->clk_i = 0; dut->eval();
    dut->clk_i = 1; dut->eval();
    ++ps.total_cycles;
  };
  auto SendCfg = [&](uint8_t op, uint16_t idx, uint8_t sw, uint64_t data) {
    dut->chimera_cfg_valid_i   = 1;
    dut->chimera_cfg_op_i      = op;
    dut->chimera_cfg_idx_i     = idx;
    dut->chimera_cfg_subword_i = sw;
    dut->chimera_cfg_data_i    = data;
    for (int w = 0; w < 64; ++w) {
      dut->clk_i = 0; dut->eval();
      const bool rdy = dut->chimera_cfg_ready_o != 0;
      dut->clk_i = 1; dut->eval();
      ++ps.total_cycles;
      if (rdy) break;
      ++ps.cfg_wait_cycles;
    }
    ++ps.cfg_words;
    dut->chimera_cfg_valid_i = 0;
  };
  auto SendXcmd = [&](uint8_t op, uint64_t arg = 0) {
    dut->chimera_xcmd_valid_i = 1;
    dut->chimera_xcmd_op_i    = op;
    dut->chimera_xcmd_arg_i   = arg;
    for (int w = 0; w < 64; ++w) {
      dut->clk_i = 0; dut->eval();
      const bool rdy = dut->chimera_xcmd_ready_o != 0;
      dut->clk_i = 1; dut->eval();
      ++ps.total_cycles;
      ++ps.xcmd_cycles;
      if (rdy) break;
    }
    dut->chimera_xcmd_valid_i = 0;
  };

  const auto* rp = dut->rootp;
  const uint32_t rej_pre =
      rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__reject_ctr_q;

  SendXcmd(1, 0);  // STAGE
  SendCfg(3, 0, 0, pack.sw0);
  SendCfg(3, 0, 1, pack.sw1);
  SendCfg(3, 0, 2, pack.sw2);
  SendCfg(3, 0, 3, pack.sw3);
  SendCfg(6, 0, 0, static_cast<uint64_t>(pack.omni_cfg));
  SendCfg(5, 0, 0, pack.lut_ctrl);
  for (const auto& e : pack.luts) {
    SendCfg(4, e.idx, 0, e.sw0);
    SendCfg(4, e.idx, 1, e.sw1);
    SendCfg(4, e.idx, 2, e.sw2);
  }
  for (const auto& c : pack.cams) {
    const uint16_t cam_idx = static_cast<uint16_t>(c.idx << 5);
    SendCfg(0, cam_idx, 0, c.mask);
    SendCfg(0, cam_idx, 1, c.pat);
    SendCfg(0, cam_idx, 2, c.ctrl);
    SendCfg(0, cam_idx, 3, c.desc);
    SendCfg(0, cam_idx, 4, c.imm);
  }
  for (size_t i = 0; i < pack.pvm.size(); ++i) {
    SendCfg(1, static_cast<uint16_t>(i), 0, pack.pvm[i]);
  }
  for (const auto& t : pack.tpls) {
    SendCfg(2, t.idx, 0, t.word);
  }

  SendXcmd(2, 0);  // VALIDATE
  SendXcmd(3, 0);  // ACTIVATE
  for (int i = 0; i < 6; ++i) { RawTick(); ++ps.xcmd_cycles; }
  SendXcmd(4, 0);  // ENTER
  for (int i = 0; i < 4; ++i) { RawTick(); ++ps.xcmd_cycles; }

  const uint32_t rej_post =
      rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__reject_ctr_q;
  const uint8_t st =
      rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__pack_state_q;
  const uint8_t av =
      rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__active_valid_q;
  const uint8_t en =
      rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__chimera_entered_q;
  ps.cfg_err = (rej_post > rej_pre);
  ps.active_hash =
      rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__active_pack_hash_q;
  ps.ok = (av != 0) && (en != 0) && (st == 3u) && !ps.cfg_err;
  return ps;
}

inline std::array<uint32_t, 24> SnapshotTmaDiag(const Vw4_chimera_mpu_top* dut) {
  std::array<uint32_t, 24> out{};
  for (int i = 0; i < 24; ++i) out[i] = dut->tma_diag_pmu_flat_o[i];
  return out;
}

inline void SampleGuestCycle(const Vw4_chimera_mpu_top* dut, bool is_chimera,
                             uint8_t prev_stream_en, AuditStats* st) {
  const auto* rp = dut->rootp;
#define CORE(f) (rp->w4_chimera_mpu_top__DOT__u_core__DOT__##f)
#define CVM(f)  (rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__##f)
#define FE(f)   (rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__##f)
#define PVM(f)  (rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_parsevm__DOT__##f)
#define AUX(f)  (rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_aux6_rename__DOT__##f)

  const bool redir_br  = CORE(br_rec_fire_c) != 0u;
  const bool redir_fe  = CORE(fetch_redir_valid) != 0u;
  const bool rob_flush = CORE(rob_flush_pulse) != 0u;
  const bool dbuf_room = CORE(dbuf_room) != 0u;
  const uint32_t dbuf_occ = CORE(dbuf_occupancy);
  const uint32_t rob_occ  = CORE(rob_occupied);
  const uint32_t fe_pf    = CORE(fe_pf_cnt_q);
  const bool iq_push_v    = CORE(iq_push_valid) != 0u;
  const uint32_t iq_push_c = CORE(iq_push_count);
  const bool aux6_stall   = CORE(aux6_alloc_stall_c) != 0u;

  const uint32_t aux6_free = AUX(aux6_free_cnt_w);
  const uint32_t aux6_wr_m = AUX(aux6_alloc_wr_c);
  const uint32_t aux6_rd_m = AUX(aux6_alloc_rd_c);
  const uint32_t aux6_ret_wr_m = AUX(aux6_ret_wr_c);
  const bool aux6_rd0_u = AUX(aux6_rd0_used_c) != 0u;
  const bool aux6_rd1_u = AUX(aux6_rd1_used_c) != 0u;
  const bool aux6_rd0_r = AUX(aux6_exec_rd0_ready_w) != 0u;
  const bool aux6_rd1_r = AUX(aux6_exec_rd1_ready_w) != 0u;

  ++st->guest_cycles;
  if (redir_br) ++st->br_rec_fire_cnt;
  if (redir_fe) ++st->fetch_redir_cnt;
  if (rob_flush) ++st->rob_flush_cnt;
  if (!dbuf_room) ++st->dbuf_not_room_cyc;
  st->dbuf_occ_sum += dbuf_occ;
  if (dbuf_occ > st->dbuf_occ_max) st->dbuf_occ_max = dbuf_occ;
  st->rob_occ_sum += rob_occ;
  if (rob_occ > st->rob_occ_max) st->rob_occ_max = rob_occ;
  if (fe_pf > st->fe_pf_cnt_max) st->fe_pf_cnt_max = fe_pf;
  if (iq_push_v) {
    ++st->iq_push_valid_cyc;
    const uint32_t k = std::min<uint32_t>(4u, iq_push_c);
    ++st->inj_push_uops_hist[k];
  } else {
    ++st->inj_push_uops_hist[0];
  }

  if (aux6_stall) ++st->aux6_alloc_stall_cyc;
  if (aux6_free < 4u) ++st->aux6_free_lt4_cyc;
  if (aux6_free == 0u) ++st->aux6_free_zero_cyc;
  if (aux6_free < st->aux6_free_min) st->aux6_free_min = aux6_free;
  st->aux6_free_sum += aux6_free;
  st->aux6_wr_uops_alloc += static_cast<uint64_t>(__builtin_popcount(aux6_wr_m));
  st->aux6_rd_uops_alloc += static_cast<uint64_t>(__builtin_popcount(aux6_rd_m));
  st->aux6_wr_uops_ret   += static_cast<uint64_t>(__builtin_popcount(aux6_ret_wr_m));
  if (aux6_rd0_u) ++st->aux6_rd0_used_cyc;
  if (aux6_rd1_u) ++st->aux6_rd1_used_cyc;
  if ((aux6_rd0_u && !aux6_rd0_r) || (aux6_rd1_u && !aux6_rd1_r)) ++st->aux6_rd_stall_cyc;

  const uint32_t ret_n = static_cast<uint32_t>(__builtin_popcount(dut->rvfi_valid_o & 0xFu));
  ++st->retire_uops_hist[std::min<uint32_t>(4u, ret_n)];

  if (!is_chimera) {
    if (redir_br || redir_fe || rob_flush) ++st->cyc_redirect_flush;
    else if (iq_push_v) ++st->cyc_warm_hit_accept;
    else if (!dbuf_room) ++st->cyc_warm_hit_be_stall;
    else ++st->cyc_cold_probe_fetch;
    return;
  }

  const bool cvm_redir     = CVM(cvm_redir_valid_c) != 0u;
  const bool stream_en     = CVM(uoc_stream_en_q) != 0u;
  const bool s2_valid      = CVM(uoc_s2_valid_q) != 0u;
  const bool s2_squashed   = CVM(uoc_s2_squashed_q) != 0u;
  const bool probing       = CVM(cvm_uoc_probing_q) != 0u;
  const bool s2_hit_usable = CVM(s2_hit_usable_c) != 0u;
  const bool s2_hit_good   = CVM(s2_hit_good_c) != 0u;
  const bool s2_hold       = CVM(s2_hold_c) != 0u;
  const bool s2_short      = CVM(s2_anchor_short_c) != 0u;
  const bool s2_xpage      = CVM(s2_xpage_16b_ok_c) != 0u;
  const bool s2_has_br     = CVM(s2_has_br_c) != 0u;
  const bool s2_nbtb_exact = CVM(s2_nbtb_exact_c) != 0u;
  const bool s2_next_same  = CVM(s2_next_same_page_c) != 0u;
  const bool s2_trap_sys   = CVM(s2_trap_or_sys_c) != 0u;
  const bool uoc_miss_v    = CVM(cvm_uoc_miss_v_q) != 0u;
  const bool uoc_hit       = FE(uoc_hit_o) != 0u;
  const bool br_emit_rdy   = CVM(cvm_br_emit_ready_w) != 0u;
  const bool hi_dict_room  = CVM(cvm_hi_dict_room_c) != 0u;
  const bool stream_exit_r = CVM(cvm_stream_exit_redir_q) != 0u;
  const bool cold_sync_p   = CVM(cvm_cold_sync_pend_q) != 0u;
  const bool fault_sent    = CVM(cvm_fault_sent_q) != 0u;
  const bool oob_sent      = CVM(cvm_uoc_oob_sent_q) != 0u;
  const uint8_t cvm_st     = CVM(cvm_st_q);
  const uint8_t eff_emit_m = CVM(cvm_eff_emit_valid_c) & 0xFu;
  const uint8_t wr_aux6_m  = CVM(cvm_emit_wr_aux6_w) & 0xFu;
  const uint8_t rd_aux6_m  = CVM(cvm_emit_rd_aux6_w) & 0xFu;
  const uint64_t s2_pc     = CVM(uoc_s2_pc_q);
  const uint32_t s2_gbytes = CVM(cvm_uoc_guest_bytes_w);
  const uint32_t s2_tkind  = CVM(cvm_uoc_tail_kind_w);
  const bool need_more     = CVM(cvm_fe_need_more_w) != 0u;

  const bool uc_hit_pulse  = FE(guest_uc_hit_fire_c) != 0u;
  const bool uc_fill_pulse = FE(af_commit_q) != 0u;
  const bool uc_probe_miss = probing && !uoc_hit && !s2_hold && !cvm_redir;

  if (uc_hit_pulse) ++st->uc_hit_fires;
  if (uc_probe_miss) ++st->uc_probe_misses;
  if (uc_fill_pulse) ++st->uc_fills;
  if (need_more) ++st->cvm_need_more_cyc;
  if (stream_en && !prev_stream_en) ++st->stream_enter_cnt;

  // Mutually exclusive guest-cycle classification
  if (cvm_redir || rob_flush) {
    ++st->cyc_redirect_flush;
  } else if (s2_hit_good && !s2_hold) {
    ++st->cyc_warm_hit_accept;
    const uint32_t k = static_cast<uint32_t>(__builtin_popcount(eff_emit_m));
    ++st->warm_bundle_uops_hist[std::min<uint32_t>(4u, k)];
    st->warm_emitted_uops += k;
    if (s2_xpage) ++st->xpage_16b_hits;
    if (s2_has_br) ++st->s2_branch_hits;
    auto& sb = st->sb_map[s2_pc];
    ++sb.hits_accepted;
    sb.uop_cnt = k;
    sb.guest_bytes = s2_gbytes;
    sb.tail_kind = s2_tkind;
    sb.wr_aux6_cnt = static_cast<uint32_t>(__builtin_popcount(wr_aux6_m & eff_emit_m));
    sb.rd_aux6_cnt = static_cast<uint32_t>(__builtin_popcount(rd_aux6_m & eff_emit_m));
    if (stream_en) {
      if (!s2_next_same) {
        ++st->stream_exit_xpage_cnt;
      } else if (s2_nbtb_exact) {
        ++st->s2_nbtb_exact_hits;
        ++sb.nbtb_exact;
      } else {
        ++st->s2_nbtb_misses;
        ++sb.nbtb_miss;
      }
    }
  } else if (s2_hit_usable && !s2_short && !br_emit_rdy) {
    ++st->cyc_warm_hit_be_stall;
    ++st->sb_map[s2_pc].be_stall_cyc;
    if (!hi_dict_room) {
      ++st->be_stall_hi_dict;
    } else if (!dbuf_room) {
      ++st->be_stall_dbuf_not_room;
      if (aux6_stall || aux6_free < 4u) ++st->be_stall_aux6_low_free;
      else ++st->be_stall_rob_or_other;
    } else {
      ++st->be_stall_rob_or_other;
    }
  } else if (s2_hit_usable && s2_short) {
    ++st->cyc_warm_xpage_wait;
  } else if (fault_sent || oob_sent || (s2_hit_usable && s2_trap_sys)) {
    ++st->cyc_trap_exit_drain;
  } else if (stream_en && (!s2_valid || s2_squashed)) {
    ++st->cyc_warm_nbtb_bubble;
  } else if (stream_en && s2_valid && !s2_squashed && !s2_hit_usable) {
    // Stream miss cycle -> exits streaming to cold fetch
    ++st->stream_exit_miss_cnt;
    ++st->cyc_cold_probe_fetch;
    ++st->cold_anchor_probe_cyc;
  } else if (uoc_miss_v) {
    ++st->cyc_cold_decode_fill;
    const bool cold_tick = FE(cold_tick_c) != 0u;
    const uint8_t pvm_st = PVM(state_q);
    if (!cold_tick) {
      ++st->cold_dec_mcp2_idle;
    } else if (pvm_st == 3u || pvm_st == 4u) {
      ++st->cold_dec_cam_scan;
    } else if (pvm_st == 1u) {
      ++st->cold_dec_vm_run;
    } else if (pvm_st == 2u) {
      ++st->cold_dec_lut_eval;
    } else if (pvm_st == 5u) {
      ++st->cold_dec_wait_win;
    } else {
      ++st->cold_dec_idle_emit;
    }
    if (br_emit_rdy && eff_emit_m != 0u) {
      const uint32_t k = static_cast<uint32_t>(__builtin_popcount(eff_emit_m));
      ++st->cold_bundle_uops_hist[std::min<uint32_t>(4u, k)];
      st->cold_emitted_uops += k;
    }
  } else {
    ++st->cyc_cold_probe_fetch;
    if (cvm_st == 1u || cvm_st == 2u || cvm_st == 5u) ++st->cold_itlb_or_pmp_cyc;
    else if (cvm_st == 3u || cvm_st == 4u) ++st->cold_ic_req_rsp_cyc;
    else if (stream_exit_r || cold_sync_p) ++st->cold_sync_or_redir_cyc;
    else ++st->cold_anchor_probe_cyc;
  }

#undef CORE
#undef CVM
#undef FE
#undef PVM
#undef AUX
}

AuditStats ExecuteAuditedCore(SparseRam* ram, const LiveCfg& cfg,
                              const std::string& id, const std::string& isa,
                              uint64_t guest_ops, const std::string& notes) {
  InstallSv48Runtime(ram, cfg);
  auto ctx = std::make_unique<VerilatedContext>();
  auto dut = std::make_unique<Vw4_chimera_mpu_top>(ctx.get());
  ResetDut(dut.get());

  AuditStats st{};
  st.id = id;
  st.isa = isa;
  st.pack_name = cfg.pack ? cfg.pack->name : "native_rva23_bypass";
  st.guest_ops = guest_ops;
  st.notes = notes;
  if (cfg.pack != nullptr) {
    st.pack_load = LoadPackIntoDut(dut.get(), *cfg.pack);
  } else {
    st.pack_load.ok = true;
  }

  struct ImBeat { uint64_t rdata; uint8_t id, ep, len; uint64_t rdy; };
  struct DmBeat { uint64_t rdata; uint64_t rdy; };
  std::deque<ImBeat> im_q;
  std::deque<DmBeat> dm_q;

  bool entered_guest = false;
  bool exited_guest = false;
  uint32_t commit_enter = 0, commit_exit = 0;
  uint64_t guest_start_cyc = 0, guest_exit_cyc = 0;
  uint64_t deopt_trap_cyc = 0, stvec_first_retire_cyc = 0;
  std::array<uint32_t, 24> diag_enter{}, diag_exit{};
  uint32_t hw_hit_enter = 0, hw_miss_enter = 0, hw_fill_enter = 0, hw_inv_enter = 0;
  uint32_t pvm_cam_enter = 0, pvm_vm_enter = 0;
  uint8_t prev_stream_en = 0;
  int drain = 0;
  const bool is_chimera = (cfg.mode_key != 0u);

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

    const auto* rp = dut->rootp;
    const bool in_u_pre = (dut->priv_mode_o == 0u);
    const uint8_t cur_stream_en =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__uoc_stream_en_q;
    if (in_u_pre && entered_guest && !exited_guest) {
      SampleGuestCycle(dut.get(), is_chimera, prev_stream_en, &st);
    }
    prev_stream_en = cur_stream_en;

    dut->clk_i = 1;
    dut->eval();

    if (dut->priv_mode_o == 0u) {
      if (!entered_guest) {
        entered_guest = true;
        commit_enter = dut->commit_ctr_o;
        guest_start_cyc = cyc;
        st.boot_to_guest_cycles = cyc;
        diag_enter = SnapshotTmaDiag(dut.get());
        hw_hit_enter  = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_uop_cache__DOT__o_uc_hit_ctr_o;
        hw_miss_enter = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_uop_cache__DOT__o_uc_miss_ctr_o;
        hw_fill_enter = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_uop_cache__DOT__o_uc_fill_ctr_o;
        hw_inv_enter  = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_uop_cache__DOT__o_uc_inv_ctr_o;
        pvm_cam_enter = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_parsevm__DOT__cam_hit_ctr_q;
        pvm_vm_enter  = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_parsevm__DOT__vm_accept_ctr_q;
        // Account for the very first U-mode cycle (matching tb_w25_chimera_omni_real_workloads)
        SampleGuestCycle(dut.get(), is_chimera, 0u, &st);
      }
    } else if (entered_guest && !exited_guest) {
      exited_guest = true;
      commit_exit = dut->commit_ctr_o;
      guest_exit_cyc = cyc;
      diag_exit = SnapshotTmaDiag(dut.get());
      st.uc_hw_hits   = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_uop_cache__DOT__o_uc_hit_ctr_o - hw_hit_enter;
      st.uc_hw_misses = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_uop_cache__DOT__o_uc_miss_ctr_o - hw_miss_enter;
      st.uc_hw_fills  = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_uop_cache__DOT__o_uc_fill_ctr_o - hw_fill_enter;
      st.uc_hw_invs   = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_uop_cache__DOT__o_uc_inv_ctr_o - hw_inv_enter;
      st.pvm_cam_hits   = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_parsevm__DOT__cam_hit_ctr_q - pvm_cam_enter;
      st.pvm_vm_accepts = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_parsevm__DOT__vm_accept_ctr_q - pvm_vm_enter;
      if (deopt_trap_cyc == 0ULL && dut->priv_mode_o == 1u) deopt_trap_cyc = cyc;
    }

    if (dut->trap_valid_o && dut->trap_cause_o == 22ULL && deopt_trap_cyc == 0ULL) {
      deopt_trap_cyc = cyc;
    }
    if (stvec_first_retire_cyc == 0ULL && dut->priv_mode_o == 1u && dut->rvfi_valid_o != 0u) {
      for (int lane = 0; lane < 4; ++lane) {
        if ((dut->rvfi_valid_o >> lane) & 1u) {
          const uint64_t rpc = static_cast<uint64_t>(dut->rvfi_pc_o[2 * lane]) |
                               (static_cast<uint64_t>(dut->rvfi_pc_o[2 * lane + 1]) << 32);
          if (rpc == kTrapSPa) { stvec_first_retire_cyc = cyc; break; }
        }
      }
    }

    if (im_rsp) im_q.pop_front();
    if (im_req) {
      ImBeat b{};
      if (im_sz >= 3u) { b.rdata = ram->Read64(im_a & ~7ULL); b.len = 4; }
      else             { const uint32_t w = ram->Read32(im_a); b.rdata = w; b.len = ((w & 3u) == 3u) ? 4 : 2; }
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
      st.halted = true;
      st.total_cycles = cyc + 1ULL;
      if (guest_exit_cyc > 0ULL && st.total_cycles >= guest_exit_cyc) {
        st.exit_to_tohost_cycles = st.total_cycles - guest_exit_cyc;
      }
      break;
    }
  }

  if (!exited_guest) {
    commit_exit = dut->commit_ctr_o;
    diag_exit = SnapshotTmaDiag(dut.get());
  }
  for (int i = 0; i < 24; ++i) st.tma_diag[i] = diag_exit[i] - diag_enter[i];
  st.retired_uops = (commit_exit >= commit_enter) ? static_cast<uint64_t>(commit_exit - commit_enter) : 0ULL;
  for (int r = 1; r < 32; ++r) st.x[r] = ram->Read64(kRegDumpPa + 8ULL * r);
  st.trap_cause = ram->Read64(kRegDumpPa + 0x100ULL);
  st.trap_tval  = ram->Read64(kRegDumpPa + 0x108ULL);
  st.trap_epc   = ram->Read64(kRegDumpPa + 0x110ULL);
  st.scause     = ram->Read64(kDeoptDumpPa + 0x00ULL);
  st.stval      = ram->Read64(kDeoptDumpPa + 0x08ULL);
  st.sepc       = ram->Read64(kDeoptDumpPa + 0x10ULL);
  st.smode_deopt_taken = (st.scause == 22ULL);
  if (st.smode_deopt_taken && stvec_first_retire_cyc >= deopt_trap_cyc && deopt_trap_cyc > 0ULL) {
    st.c_deopt_trap_to_stvec = stvec_first_retire_cyc - deopt_trap_cyc;
  }
  if (st.aux6_free_min == 999u) st.aux6_free_min = 0u;
  (void)guest_start_cyc;

  // Verify exact cycle conservation across our 8 mutually exclusive buckets!
  const uint64_t bucket_sum = st.cyc_redirect_flush + st.cyc_warm_hit_accept +
                              st.cyc_warm_hit_be_stall + st.cyc_warm_xpage_wait +
                              st.cyc_warm_nbtb_bubble + st.cyc_cold_decode_fill +
                              st.cyc_cold_probe_fetch + st.cyc_trap_exit_drain;
  Check(bucket_sum == st.guest_cycles,
        id + ": cycle decomposition conservation (" + std::to_string(bucket_sum) +
            " == " + std::to_string(st.guest_cycles) + ")");
  return st;
}

// ============================================================================
// Multi-Step Live Runner (Pre-warmed, Pack A<->B SWITCH_BANK/INV, ASID 1->2->1)
// ============================================================================
struct MultiStepCfg {
  enum class Action { kNone, kLoadPack, kSwitchBank, kInvalidateAndLoad };
  Action action = Action::kNone;
  const GenericPack* pack = nullptr;
  uint8_t mode_key = 0;
  bool enable_aux6 = false;
  bool enable_ztso = false;
  uint64_t satp_asid = 1ULL;
  uint64_t code_va = kGuestCodeVa;
  std::array<uint64_t, 32> init_x{};
  std::string label;
};

struct MultiStepOut {
  AuditStats st;
  uint64_t ctrl_op_cycles = 0;
};

std::vector<MultiStepOut> ExecuteMultiStepAudited(SparseRam* ram, const std::vector<MultiStepCfg>& steps) {
  constexpr uint64_t kMboxReqPa  = 0x80030C00ULL;
  constexpr uint64_t kMboxAckPa  = 0x80030C40ULL;
  constexpr uint64_t kStepCfgPa  = 0x80030D00ULL;
  constexpr uint64_t kStepRegsPa = 0x80030E00ULL;
  const uint64_t kHostLeaf  = kPteV | kPteR | kPteW | kPteX | kPteA | kPteD;
  const uint64_t kGuestCode = kPteV | kPteR | kPteX | kPteU | kPteA | kPteD;
  const uint64_t kGuestData = kPteV | kPteR | kPteW | kPteU | kPteA | kPteD;

  Map4K(ram, true, kSLaunchPa,   kSLaunchPa,   kHostLeaf);
  Map4K(ram, true, kRegDumpPa,   kRegDumpPa,   kHostLeaf);
  Map4K(ram, true, kGuestDataPa, kGuestDataPa, kHostLeaf);
  for (uint64_t off = 0; off < 0x4000ULL; off += 0x1000ULL) {
    Map4K(ram, false, kGuestCodeVa + off, kGuestCodePa + off, kGuestCode);
    Map4K(ram, false, kGuestDataVa + off, kGuestDataPa + off, kGuestData);
    Map4K(ram, false, kLinMemVa + off,    kLinMemPa + off,    kGuestData);
  }
  ram->Write64(kMboxReqPa, 0ULL);
  ram->Write64(kMboxAckPa, 0ULL);
  ram->Write64(kTohostPa, 0ULL);

  {
    RvAsm s(ram, kSLaunchPa);
    s.Li32(28, static_cast<uint32_t>(kStepCfgPa));
    s.CboFlush(28);
    s.Fence();
    s.Csrrw(0, CSR_SLINMEM_BASE, 0);
    s.Csrrw(0, CSR_SLINMEM_LIMIT, 0);
    s.Li32(10, 0x3u);
    s.Csrrw(0, CSR_SSYS_INTERCEPT, 10);
    s.Csrrw(0, CSR_SAUX6, 0);
    s.Ld(10, 28, 16);
    s.Csrrw(0, CSR_SCFG_CHIMERA, 10);
    s.Ld(10, 28, 24);
    s.Csrrw(0, CSR_SEPC, 10);
    s.Li32(10, 1u << 8);
    s.Csrrc(0, CSR_SSTATUS, 10);
    s.Li32(28, static_cast<uint32_t>(kStepRegsPa));
    for (int ln = 0; ln < 4; ++ln) { s.Addi(11, 28, 64 * ln); s.CboFlush(11); }
    s.Fence();
    for (uint32_t r = 1; r <= 31; ++r) if (r != 28) s.Ld(r, 28, static_cast<int32_t>(8 * r));
    s.Ld(28, 28, 8 * 28);
    s.Sret();
  }
  constexpr uint64_t kDispatchLoopPa = kTrapMPa + 0x200ULL;
  {
    RvAsm mt(ram, kTrapMPa);
    mt.Csrrw(28, CSR_MSCRATCH, 28);
    for (uint32_t r = 1; r <= 31; ++r) if (r != 28) mt.Sd(r, 28, static_cast<int32_t>(8 * r));
    mt.Csrrw(5, CSR_MSCRATCH, 28);
    mt.Sd(5, 28, 8 * 28);
    mt.Csrrs(6, CSR_MCAUSE, 0); mt.Sd(6, 28, 0x100);
    mt.Csrrs(7, CSR_MTVAL, 0);  mt.Sd(7, 28, 0x108);
    mt.Csrrs(8, CSR_MEPC, 0);   mt.Sd(8, 28, 0x110);
    mt.Csrrw(0, CSR_SCFG_CHIMERA, 0);
    for (int i = 0; i < 6; ++i) { mt.Addi(13, 28, 64 * i); mt.CboFlush(13); }
    mt.Fence();
    mt.Jal(0, static_cast<int32_t>(kDispatchLoopPa - mt.pc()));
  }
  {
    RvAsm dl(ram, kDispatchLoopPa);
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
    const uint64_t beq_nh = dl.pc(); dl.Beq(10, 0, 0);
    dl.Addi(10, 0, 1); dl.Li32(11, static_cast<uint32_t>(kTohostPa));
    dl.Sd(10, 11, 0); dl.CboFlush(11); dl.Fence(); dl.Wfi();
    const uint64_t cont_pc = dl.pc();
    dl.Patch(beq_nh, RvAsm::B(static_cast<int32_t>(cont_pc - beq_nh), 0, 10, 0));
    dl.Ld(10, 22, 32); dl.Csrrw(0, CSR_MCFG_ZTSO, 10);
    dl.Ld(10, 22, 8);  dl.Csrrw(0, CSR_SATP, 10);
    dl.Ld(10, 22, 40);
    const uint64_t beq_nsf = dl.pc(); dl.Beq(10, 0, 0);
    dl.SfenceVma();
    const uint64_t after_sf = dl.pc();
    dl.Patch(beq_nsf, RvAsm::B(static_cast<int32_t>(after_sf - beq_nsf), 0, 10, 0));
    dl.Li32(10, (3u << 9) | (3u << 13) | (1u << 11));
    dl.Csrrw(0, CSR_MSTATUS, 10);
    dl.Li32(10, static_cast<uint32_t>(kSLaunchPa));
    dl.Csrrw(0, CSR_MEPC, 10);
    dl.Mret();
  }
  {
    RvAsm m(ram, kResetPa);
    m.Li32(10, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 10);
    m.Li32(10, static_cast<uint32_t>(kRegDumpPa)); m.Csrrw(0, CSR_MSCRATCH, 10);
    m.Sd(0, 10, 0x180);
    m.Addi(10, 0, 7); m.Csrrw(0, CSR_MCOUNTEREN, 10);
    m.Addi(10, 0, -1); m.Csrrw(0, CSR_PMPADDR0, 10);
    m.Addi(10, 0, 0x1F); m.Csrrw(0, CSR_PMPCFG0, 10);
    m.Csrrw(0, CSR_MCFG_MMU, 0); m.Csrrw(0, CSR_SENVCFG, 0); m.Csrrw(0, CSR_MENVCFG, 0);
    m.Jal(0, static_cast<int32_t>(kDispatchLoopPa - m.pc()));
  }

  auto ctx = std::make_unique<VerilatedContext>();
  auto dut = std::make_unique<Vw4_chimera_mpu_top>(ctx.get());
  ResetDut(dut.get());

  auto RawTick = [&]() { dut->clk_i = 0; dut->eval(); dut->clk_i = 1; dut->eval(); };
  auto SendXcmd = [&](uint8_t op, uint64_t arg, uint64_t* ctr) {
    dut->chimera_xcmd_valid_i = 1;
    dut->chimera_xcmd_op_i    = op;
    dut->chimera_xcmd_arg_i   = arg;
    for (int w = 0; w < 64; ++w) {
      dut->clk_i = 0; dut->eval();
      const bool rdy = dut->chimera_xcmd_ready_o != 0;
      dut->clk_i = 1; dut->eval();
      ++(*ctr);
      if (rdy) break;
    }
    dut->chimera_xcmd_valid_i = 0;
  };

  std::vector<MultiStepOut> out(steps.size());
  size_t cur_step = 0;
  bool step_running = false, entered = false, exited = false;
  uint32_t c_ent = 0, c_ext = 0;
  uint64_t last_mreq = 0ULL;
  uint8_t prev_stream = 0u;
  struct ImBeat { uint64_t rdata; uint8_t id, ep, len; uint64_t rdy; };
  struct DmBeat { uint64_t rdata; uint64_t rdy; };
  std::deque<ImBeat> im_q;
  std::deque<DmBeat> dm_q;
  int drain = 0;

  for (uint64_t cyc = 0; cyc < 400000ULL; ++cyc) {
    dut->clk_i = 0;
    dut->imem_req_ready_i = 1;
    dut->dmem_req_ready_i = 1;
    if (!im_q.empty() && im_q.front().rdy <= cyc) {
      dut->imem_rsp_valid_i = 1;
      dut->imem_rsp_rdata_i = im_q.front().rdata;
      dut->imem_rsp_id_i    = im_q.front().id;
      dut->imem_rsp_epoch_i = im_q.front().ep;
      dut->imem_rsp_len_i   = im_q.front().len;
    } else dut->imem_rsp_valid_i = 0;
    if (!dm_q.empty() && dm_q.front().rdy <= cyc) {
      dut->dmem_rsp_valid_i = 1;
      dut->dmem_rsp_rdata_i = dm_q.front().rdata;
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
    const uint8_t cur_stream = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__uoc_stream_en_q;
    if (step_running && cur_step < steps.size() && dut->priv_mode_o == 0u && entered && !exited) {
      SampleGuestCycle(dut.get(), steps[cur_step].mode_key != 0u, prev_stream, &out[cur_step].st);
    }
    prev_stream = cur_stream;

    dut->clk_i = 1;
    dut->eval();

    if (step_running && cur_step < steps.size()) {
      if (dut->priv_mode_o == 0u) {
        if (!entered) {
          entered = true;
          c_ent = dut->commit_ctr_o;
          SampleGuestCycle(dut.get(), steps[cur_step].mode_key != 0u, 0u, &out[cur_step].st);
        }
      } else if (entered && !exited) {
        exited = true;
        c_ext = dut->commit_ctr_o;
      }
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

    const uint64_t mreq = ram->Read64(kMboxReqPa);
    if (mreq != last_mreq && dut->priv_mode_o == 3u) {
      last_mreq = mreq;
      const size_t next_idx = static_cast<size_t>(mreq - 1ULL);
      if (step_running && cur_step < steps.size()) {
        auto& st = out[cur_step].st;
        st.halted = true;
        if (!exited) c_ext = dut->commit_ctr_o;
        st.retired_uops = (c_ext >= c_ent) ? static_cast<uint64_t>(c_ext - c_ent) : 0ULL;
        for (int r = 1; r < 32; ++r) st.x[r] = ram->Read64(kRegDumpPa + 8ULL * r);
        st.trap_cause = ram->Read64(kRegDumpPa + 0x100ULL);
        if (st.aux6_free_min == 999u) st.aux6_free_min = 0u;
      }
      if (next_idx >= steps.size()) {
        ram->Write64(kStepCfgPa, 1ULL);
        ram->Write64(kMboxAckPa, mreq);
        step_running = false;
      } else {
        cur_step = next_idx;
        const auto& sc = steps[cur_step];
        out[cur_step].st.id = sc.label;
        dut->imem_req_ready_i = 0; dut->dmem_req_ready_i = 0;
        dut->imem_rsp_valid_i = 0; dut->dmem_rsp_valid_i = 0;
        if (sc.action == MultiStepCfg::Action::kLoadPack && sc.pack != nullptr) {
          out[cur_step].st.pack_load = LoadPackIntoDut(dut.get(), *sc.pack);
          out[cur_step].ctrl_op_cycles = out[cur_step].st.pack_load.total_cycles;
        } else if (sc.action == MultiStepCfg::Action::kSwitchBank) {
          uint64_t c = 0;
          SendXcmd(7, 2, &c);  // XCMD_SWITCH_BANK
          for (int i = 0; i < 8; ++i) { RawTick(); ++c; }
          SendXcmd(4, 0, &c);  // XCMD_ENTER
          for (int i = 0; i < 4; ++i) { RawTick(); ++c; }
          out[cur_step].ctrl_op_cycles = c;
          out[cur_step].st.pack_load.ok = true;
        } else if (sc.action == MultiStepCfg::Action::kInvalidateAndLoad && sc.pack != nullptr) {
          uint64_t c = 0;
          SendXcmd(6, 0, &c);  // XCMD_INVALIDATE
          for (int i = 0; i < 8; ++i) { RawTick(); ++c; }
          out[cur_step].st.pack_load = LoadPackIntoDut(dut.get(), *sc.pack);
          out[cur_step].ctrl_op_cycles = c + out[cur_step].st.pack_load.total_cycles;
        }
        const uint64_t satp_val = (9ULL << 60) | ((sc.satp_asid & 0xFFFFULL) << 44) | (kPtL3 >> 12);
        const uint64_t scfg_val = (static_cast<uint64_t>(sc.mode_key) << 3) | (sc.enable_aux6 ? 0x2ULL : 0ULL);
        ram->Write64(kStepCfgPa + 0ULL,  0ULL);
        ram->Write64(kStepCfgPa + 8ULL,  satp_val);
        ram->Write64(kStepCfgPa + 16ULL, scfg_val);
        ram->Write64(kStepCfgPa + 24ULL, sc.code_va);
        ram->Write64(kStepCfgPa + 32ULL, sc.enable_ztso ? 1ULL : 0ULL);
        ram->Write64(kStepCfgPa + 40ULL, (cur_step == 0) ? 1ULL : 0ULL);
        for (int r = 0; r < 32; ++r) ram->Write64(kStepRegsPa + 8ULL * r, sc.init_x[r]);
        ram->Write64(kMboxAckPa, mreq);
        step_running = true;
        entered = false;
        exited = false;
      }
    }
    if (ram->Read64(kTohostPa) != 0ULL && ++drain >= 12) break;
  }
  return out;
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

void ComputeIlp4Golden(int n, std::array<uint64_t, 4>* g) {
  uint64_t a0 = 1, a1 = 2, a2 = 3, a3 = 4;
  for (int i = 0; i < n; ++i) {
    a0 = static_cast<uint32_t>(a0 + a0); a1 = static_cast<uint32_t>(a1 + a1);
    a2 = static_cast<uint32_t>(a2 + a2); a3 = static_cast<uint32_t>(a3 + a3);
    a0 = static_cast<uint32_t>(a0 + 3);  a1 = static_cast<uint32_t>(a1 + 5);
    a2 = static_cast<uint32_t>(a2 + 7);  a3 = static_cast<uint32_t>(a3 + 11);
    a0 = static_cast<uint32_t>(a0 + a0); a1 = static_cast<uint32_t>(a1 + a1);
    a2 = static_cast<uint32_t>(a2 + a2); a3 = static_cast<uint32_t>(a3 + a3);
    a0 = static_cast<uint32_t>(a0 + 13); a1 = static_cast<uint32_t>(a1 + 17);
    a2 = static_cast<uint32_t>(a2 + 19); a3 = static_cast<uint32_t>(a3 + 23);
  }
  *g = {a0, a1, a2, a3};
}

bool Match4(uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, const std::array<uint64_t, 4>& g) {
  return static_cast<uint32_t>(a0) == static_cast<uint32_t>(g[0]) &&
         static_cast<uint32_t>(a1) == static_cast<uint32_t>(g[1]) &&
         static_cast<uint32_t>(a2) == static_cast<uint32_t>(g[2]) &&
         static_cast<uint32_t>(a3) == static_cast<uint32_t>(g[3]);
}

void PrintAuditSummary(const AuditStats& s) {
  const double avg_w = (s.cyc_warm_hit_accept > 0ULL)
      ? (static_cast<double>(s.warm_emitted_uops) / static_cast<double>(s.cyc_warm_hit_accept))
      : 0.0;
  const double avg_aux6_free = (s.guest_cycles > 0ULL)
      ? (static_cast<double>(s.aux6_free_sum) / static_cast<double>(s.guest_cycles))
      : 0.0;
  std::printf(
      "[%-18s] gcyc=%5llu ret=%4llu IPC=%.2f | hit=%3llu miss=%2llu fill=%2llu avg_uops/hit=%.2f | "
      "W_acc=%4llu W_beStl=%4llu(aux6=%4llu,oth=%4llu) W_nbtbBub=%4llu W_xp=%3llu "
      "C_dec=%4llu C_prb=%4llu Redir=%3llu Exit=%2llu | "
      "aux6Stl=%4llu(minF=%2llu,avgF=%.1f,wr=%4llu,rd=%3llu,rdStl=%3llu) brRec=%llu\n",
      s.id.c_str(),
      (unsigned long long)s.guest_cycles,
      (unsigned long long)s.retired_uops,
      (s.guest_cycles > 0ULL) ? (double(s.retired_uops) / double(s.guest_cycles)) : 0.0,
      (unsigned long long)s.uc_hit_fires,
      (unsigned long long)s.uc_probe_misses,
      (unsigned long long)s.uc_fills,
      avg_w,
      (unsigned long long)s.cyc_warm_hit_accept,
      (unsigned long long)s.cyc_warm_hit_be_stall,
      (unsigned long long)s.be_stall_aux6_low_free,
      (unsigned long long)s.be_stall_rob_or_other,
      (unsigned long long)s.cyc_warm_nbtb_bubble,
      (unsigned long long)s.cyc_warm_xpage_wait,
      (unsigned long long)s.cyc_cold_decode_fill,
      (unsigned long long)s.cyc_cold_probe_fetch,
      (unsigned long long)s.cyc_redirect_flush,
      (unsigned long long)s.cyc_trap_exit_drain,
      (unsigned long long)s.aux6_alloc_stall_cyc,
      (unsigned long long)s.aux6_free_min,
      avg_aux6_free,
      (unsigned long long)s.aux6_wr_uops_alloc,
      (unsigned long long)s.aux6_rd_uops_alloc,
      (unsigned long long)s.aux6_rd_stall_cyc,
      (unsigned long long)s.br_rec_fire_cnt);
  if (s.cyc_cold_decode_fill > 0ULL) {
    std::printf("    C_dec(%llu) = mcp2_idle=%llu + cam_scan=%llu + vm_run=%llu + lut=%llu + wait_win=%llu + emit_idle=%llu | cam_hits=%u vm_acc=%u\n",
                (unsigned long long)s.cyc_cold_decode_fill,
                (unsigned long long)s.cold_dec_mcp2_idle,
                (unsigned long long)s.cold_dec_cam_scan,
                (unsigned long long)s.cold_dec_vm_run,
                (unsigned long long)s.cold_dec_lut_eval,
                (unsigned long long)s.cold_dec_wait_win,
                (unsigned long long)s.cold_dec_idle_emit,
                s.pvm_cam_hits, s.pvm_vm_accepts);
  }
  if (!s.sb_map.empty() && s.sb_map.size() <= 16u) {
    for (const auto& kv : s.sb_map) {
      const auto& b = kv.second;
      std::printf("    SB pc=0x%06llx hits=%3llu beStl=%4llu uops=%u gbytes=%2u tk=%u wrA6=%u rdA6=%u nbtb=%llu/%llu\n",
                  (unsigned long long)kv.first,
                  (unsigned long long)b.hits_accepted,
                  (unsigned long long)b.be_stall_cyc,
                  b.uop_cnt, b.guest_bytes, b.tail_kind, b.wr_aux6_cnt, b.rd_aux6_cnt,
                  (unsigned long long)b.nbtb_exact,
                  (unsigned long long)(b.nbtb_exact + b.nbtb_miss));
    }
  }
}

void WriteAuditJson(const std::string& path, const std::vector<AuditStats>& recs,
                    const std::vector<std::pair<std::string, uint64_t>>& lifecycle_ops) {
  std::ofstream jf(path);
  jf << "{\n";
  jf << "  \"lifecycle_ctrl_ops\": {\n";
  for (size_t i = 0; i < lifecycle_ops.size(); ++i) {
    jf << "    \"" << JsonEsc(lifecycle_ops[i].first) << "\": " << lifecycle_ops[i].second
       << ((i + 1 < lifecycle_ops.size()) ? ",\n" : "\n");
  }
  jf << "  },\n";
  jf << "  \"workloads\": [\n";
  for (size_t i = 0; i < recs.size(); ++i) {
    const auto& s = recs[i];
    const double avg_w = (s.cyc_warm_hit_accept > 0ULL)
        ? (double(s.warm_emitted_uops) / double(s.cyc_warm_hit_accept)) : 0.0;
    const double avg_aux6_free = (s.guest_cycles > 0ULL)
        ? (double(s.aux6_free_sum) / double(s.guest_cycles)) : 0.0;
    jf << "    {\n";
    jf << "      \"id\": \"" << JsonEsc(s.id) << "\",\n";
    jf << "      \"isa\": \"" << JsonEsc(s.isa) << "\",\n";
    jf << "      \"pack_name\": \"" << JsonEsc(s.pack_name) << "\",\n";
    jf << "      \"notes\": \"" << JsonEsc(s.notes) << "\",\n";
    jf << "      \"golden_ok\": " << (s.golden_ok ? "true" : "false") << ",\n";
    jf << "      \"pack_load_cycles\": " << s.pack_load.total_cycles << ",\n";
    jf << "      \"pack_load_cfg_words\": " << s.pack_load.cfg_words << ",\n";
    jf << "      \"pack_load_cfg_wait_cycles\": " << s.pack_load.cfg_wait_cycles << ",\n";
    jf << "      \"pack_load_xcmd_cycles\": " << s.pack_load.xcmd_cycles << ",\n";
    jf << "      \"boot_to_guest_cycles\": " << s.boot_to_guest_cycles << ",\n";
    jf << "      \"guest_cycles\": " << s.guest_cycles << ",\n";
    jf << "      \"exit_to_tohost_cycles\": " << s.exit_to_tohost_cycles << ",\n";
    jf << "      \"total_cycles\": " << s.total_cycles << ",\n";
    jf << "      \"retired_uops\": " << s.retired_uops << ",\n";
    jf << "      \"guest_ops\": " << s.guest_ops << ",\n";
    jf << "      \"ipc\": " << ((s.guest_cycles > 0ULL) ? (double(s.retired_uops) / double(s.guest_cycles)) : 0.0) << ",\n";
    jf << "      \"uc_hit_fires\": " << s.uc_hit_fires << ",\n";
    jf << "      \"uc_probe_misses\": " << s.uc_probe_misses << ",\n";
    jf << "      \"uc_fills\": " << s.uc_fills << ",\n";
    jf << "      \"uc_hw_hits\": " << s.uc_hw_hits << ",\n";
    jf << "      \"uc_hw_misses\": " << s.uc_hw_misses << ",\n";
    jf << "      \"uc_hw_fills\": " << s.uc_hw_fills << ",\n";
    jf << "      \"avg_uops_per_warm_hit\": " << avg_w << ",\n";
    jf << "      \"warm_emitted_uops\": " << s.warm_emitted_uops << ",\n";
    jf << "      \"cold_emitted_uops\": " << s.cold_emitted_uops << ",\n";
    jf << "      \"cycle_breakdown\": {\n";
    jf << "        \"warm_hit_accept\": " << s.cyc_warm_hit_accept << ",\n";
    jf << "        \"warm_hit_be_stall\": " << s.cyc_warm_hit_be_stall << ",\n";
    jf << "        \"warm_xpage_wait\": " << s.cyc_warm_xpage_wait << ",\n";
    jf << "        \"warm_nbtb_bubble\": " << s.cyc_warm_nbtb_bubble << ",\n";
    jf << "        \"cold_decode_fill\": " << s.cyc_cold_decode_fill << ",\n";
    jf << "        \"cold_probe_fetch\": " << s.cyc_cold_probe_fetch << ",\n";
    jf << "        \"redirect_flush\": " << s.cyc_redirect_flush << ",\n";
    jf << "        \"trap_exit_drain\": " << s.cyc_trap_exit_drain << "\n";
    jf << "      },\n";
    jf << "      \"be_stall_breakdown\": {\n";
    jf << "        \"dbuf_not_room\": " << s.be_stall_dbuf_not_room << ",\n";
    jf << "        \"aux6_low_free\": " << s.be_stall_aux6_low_free << ",\n";
    jf << "        \"rob_or_other\": " << s.be_stall_rob_or_other << ",\n";
    jf << "        \"hi_dict\": " << s.be_stall_hi_dict << "\n";
    jf << "      },\n";
    jf << "      \"cold_decode_breakdown\": {\n";
    jf << "        \"mcp2_idle\": " << s.cold_dec_mcp2_idle << ",\n";
    jf << "        \"cam_scan\": " << s.cold_dec_cam_scan << ",\n";
    jf << "        \"vm_run\": " << s.cold_dec_vm_run << ",\n";
    jf << "        \"lut_eval\": " << s.cold_dec_lut_eval << ",\n";
    jf << "        \"wait_win\": " << s.cold_dec_wait_win << ",\n";
    jf << "        \"idle_emit\": " << s.cold_dec_idle_emit << ",\n";
    jf << "        \"pvm_cam_hits\": " << s.pvm_cam_hits << ",\n";
    jf << "        \"pvm_vm_accepts\": " << s.pvm_vm_accepts << "\n";
    jf << "      },\n";
    jf << "      \"cold_probe_breakdown\": {\n";
    jf << "        \"itlb_or_pmp\": " << s.cold_itlb_or_pmp_cyc << ",\n";
    jf << "        \"ic_req_rsp\": " << s.cold_ic_req_rsp_cyc << ",\n";
    jf << "        \"sync_or_redir\": " << s.cold_sync_or_redir_cyc << ",\n";
    jf << "        \"anchor_probe\": " << s.cold_anchor_probe_cyc << "\n";
    jf << "      },\n";
    jf << "      \"warm_bundle_uops_hist\": ["
       << s.warm_bundle_uops_hist[0] << "," << s.warm_bundle_uops_hist[1] << ","
       << s.warm_bundle_uops_hist[2] << "," << s.warm_bundle_uops_hist[3] << ","
       << s.warm_bundle_uops_hist[4] << "],\n";
    jf << "      \"cold_bundle_uops_hist\": ["
       << s.cold_bundle_uops_hist[0] << "," << s.cold_bundle_uops_hist[1] << ","
       << s.cold_bundle_uops_hist[2] << "," << s.cold_bundle_uops_hist[3] << ","
       << s.cold_bundle_uops_hist[4] << "],\n";
    jf << "      \"retire_uops_hist\": ["
       << s.retire_uops_hist[0] << "," << s.retire_uops_hist[1] << ","
       << s.retire_uops_hist[2] << "," << s.retire_uops_hist[3] << ","
       << s.retire_uops_hist[4] << "],\n";
    jf << "      \"branch_nbtb\": {\n";
    jf << "        \"s2_branch_hits\": " << s.s2_branch_hits << ",\n";
    jf << "        \"s2_nbtb_exact_hits\": " << s.s2_nbtb_exact_hits << ",\n";
    jf << "        \"s2_nbtb_misses\": " << s.s2_nbtb_misses << ",\n";
    jf << "        \"stream_enter_cnt\": " << s.stream_enter_cnt << ",\n";
    jf << "        \"stream_exit_xpage_cnt\": " << s.stream_exit_xpage_cnt << ",\n";
    jf << "        \"stream_exit_miss_cnt\": " << s.stream_exit_miss_cnt << ",\n";
    jf << "        \"xpage_16b_hits\": " << s.xpage_16b_hits << ",\n";
    jf << "        \"br_rec_fire_cnt\": " << s.br_rec_fire_cnt << ",\n";
    jf << "        \"fetch_redir_cnt\": " << s.fetch_redir_cnt << ",\n";
    jf << "        \"rob_flush_cnt\": " << s.rob_flush_cnt << ",\n";
    jf << "        \"cvm_need_more_cyc\": " << s.cvm_need_more_cyc << "\n";
    jf << "      },\n";
    jf << "      \"aux6_backend\": {\n";
    jf << "        \"aux6_alloc_stall_cyc\": " << s.aux6_alloc_stall_cyc << ",\n";
    jf << "        \"aux6_free_lt4_cyc\": " << s.aux6_free_lt4_cyc << ",\n";
    jf << "        \"aux6_free_zero_cyc\": " << s.aux6_free_zero_cyc << ",\n";
    jf << "        \"aux6_free_min\": " << s.aux6_free_min << ",\n";
    jf << "        \"aux6_free_avg\": " << avg_aux6_free << ",\n";
    jf << "        \"aux6_wr_uops_alloc\": " << s.aux6_wr_uops_alloc << ",\n";
    jf << "        \"aux6_rd_uops_alloc\": " << s.aux6_rd_uops_alloc << ",\n";
    jf << "        \"aux6_wr_uops_ret\": " << s.aux6_wr_uops_ret << ",\n";
    jf << "        \"aux6_rd_stall_cyc\": " << s.aux6_rd_stall_cyc << ",\n";
    jf << "        \"dbuf_not_room_cyc\": " << s.dbuf_not_room_cyc << ",\n";
    jf << "        \"dbuf_occ_max\": " << s.dbuf_occ_max << ",\n";
    jf << "        \"rob_occ_max\": " << s.rob_occ_max << ",\n";
    jf << "        \"rob_occ_avg\": " << ((s.guest_cycles > 0ULL) ? (double(s.rob_occ_sum) / double(s.guest_cycles)) : 0.0) << ",\n";
    jf << "        \"fe_pf_cnt_max\": " << s.fe_pf_cnt_max << "\n";
    jf << "      },\n";
    jf << "      \"deopt\": {\n";
    jf << "        \"smode_deopt_taken\": " << (s.smode_deopt_taken ? "true" : "false") << ",\n";
    jf << "        \"scause\": " << s.scause << ",\n";
    jf << "        \"stval\": " << s.stval << ",\n";
    jf << "        \"trap_cause\": " << s.trap_cause << ",\n";
    jf << "        \"c_deopt_trap_to_stvec\": " << s.c_deopt_trap_to_stvec << "\n";
    jf << "      },\n";
    jf << "      \"tma_diag_24\": [";
    for (int j = 0; j < 24; ++j) jf << s.tma_diag[j] << ((j + 1 < 24) ? "," : "");
    jf << "],\n";
    jf << "      \"superblocks\": [\n";
    size_t si = 0;
    for (const auto& kv : s.sb_map) {
      const auto& b = kv.second;
      jf << "        {\"pc_hex\": \"0x" << std::hex << kv.first << std::dec << "\", "
         << "\"hits\": " << b.hits_accepted << ", "
         << "\"be_stall_cyc\": " << b.be_stall_cyc << ", "
         << "\"uop_cnt\": " << b.uop_cnt << ", "
         << "\"guest_bytes\": " << b.guest_bytes << ", "
         << "\"tail_kind\": " << b.tail_kind << ", "
         << "\"wr_aux6_cnt\": " << b.wr_aux6_cnt << ", "
         << "\"rd_aux6_cnt\": " << b.rd_aux6_cnt << ", "
         << "\"nbtb_exact\": " << b.nbtb_exact << ", "
         << "\"nbtb_miss\": " << b.nbtb_miss << "}"
         << ((++si < s.sb_map.size()) ? ",\n" : "\n");
    }
    jf << "      ]\n";
    jf << "    }" << ((i + 1 < recs.size()) ? ",\n" : "\n");
  }
  jf << "  ]\n}\n";
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::string json_out = "build/w27_273b/hotpath_audit.json";
  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--json-out") == 0 && i + 1 < argc) json_out = argv[++i];
  }

  constexpr int kN = 128;
  uint32_t kDotGold = 0;
  { SparseRam tmp; kDotGold = SeedDotArrays(&tmp, kGuestDataPa, kN); }
  std::array<uint64_t, 4> kIlp4Gold{};
  ComputeIlp4Golden(kN, &kIlp4Gold);

  const GenericPack pack_a64  = FROM_HW_PACK(chimera_v2_hw_aarch64_v82a_v1, "aarch64_v82a_v1");
  const GenericPack pack_x86  = FROM_HW_PACK(chimera_v2_hw_x86_64_modern_v1, "x86_64_modern_v1");
  const GenericPack pack_wasm = FromWasmStdPack();
  const GenericPack pack_srat = BuildStackRatBenchPack("wasm_core_v1_loop", 0x01, 0x25060001u, 0u);
  const GenericPack pack_py   = BuildStackRatBenchPack("python_pep659_v1_exec", 0x15, 0x25100001u, 0u, 1u, 1u, 0x101u);

  std::vector<AuditStats> recs;
  std::vector<std::pair<std::string, uint64_t>> lifecycle_ops;

  std::printf("=== W27.3B Chimera Hot-Path & 2.36x Supply-Gap Root-Cause Audit ===\n");

  // ==========================================================================
  // PART 1: 4-Chain Accumulation (N=128, ILP4) — Native, A64, Wasm, x86-64
  // ==========================================================================
  std::printf("\n--- [Part 1] 4-Chain Accumulation (ILP4, N=128) ---\n");
  // 1A. Native RV64 ILP4
  {
    SparseRam ram;
    RvAsm u(&ram, kGuestCodePa);
    const uint64_t lpc = u.pc();
    u.Addw(10, 10, 10); u.Addw(11, 11, 11); u.Addw(12, 12, 12); u.Addw(13, 13, 13);
    u.Addi(10, 10, 3);  u.Addi(11, 11, 5);  u.Addi(12, 12, 7);  u.Addi(13, 13, 11);
    u.Addw(10, 10, 10); u.Addw(11, 11, 11); u.Addw(12, 12, 12); u.Addw(13, 13, 13);
    u.Addi(10, 10, 13); u.Addi(11, 11, 17); u.Addi(12, 12, 19); u.Addi(13, 13, 23);
    u.Addi(14, 14, -1);
    u.Bne(14, 0, static_cast<int32_t>(lpc - u.pc()));
    u.Ecall();
    LiveCfg cfg{};
    cfg.mode_key = 0; cfg.enable_sys_int = false;
    cfg.init_x[10] = 1; cfg.init_x[11] = 2; cfg.init_x[12] = 3; cfg.init_x[13] = 4; cfg.init_x[14] = kN;
    auto st = ExecuteAuditedCore(&ram, cfg, "ilp4_native_rv64", "RV64", kN * 18ULL, "Native RVA23 ILP4 baseline");
    st.golden_ok = st.halted && Match4(st.x[10], st.x[11], st.x[12], st.x[13], kIlp4Gold);
    Check(st.golden_ok, "ilp4_native_rv64 golden");
    PrintAuditSummary(st);
    recs.push_back(st);
  }
  // 1B. AArch64 ILP4 (`aarch64_v82a_v1`)
  {
    auto A64AddX  = [](uint32_t rd, uint32_t rn, uint32_t rm) -> uint32_t { return 0x8B000000u | (rm << 16) | (rn << 5) | rd; };
    auto A64AddiX = [](uint32_t rd, uint32_t rn, uint32_t imm12) -> uint32_t { return 0x91000000u | ((imm12 & 0xFFFu) << 10) | (rn << 5) | rd; };
    const std::vector<uint32_t> prog = {
        A64AddX(1, 1, 1),   A64AddX(2, 2, 2),   A64AddX(3, 3, 3),   A64AddX(4, 4, 4),
        A64AddiX(1, 1, 3),  A64AddiX(2, 2, 5),  A64AddiX(3, 3, 7),  A64AddiX(4, 4, 11),
        A64AddX(1, 1, 1),   A64AddX(2, 2, 2),   A64AddX(3, 3, 3),   A64AddX(4, 4, 4),
        A64AddiX(1, 1, 13), A64AddiX(2, 2, 17), A64AddiX(3, 3, 19), A64AddiX(4, 4, 23),
        0xF10004E7u, 0x54FFFDE1u, 0xD4000001u,
    };
    SparseRam ram;
    for (size_t i = 0; i < prog.size(); ++i) ram.Write32(kGuestCodePa + 4ULL * i, prog[i]);
    LiveCfg cfg{};
    cfg.pack = &pack_a64; cfg.mode_key = pack_a64.mode_key; cfg.enable_aux6 = true;
    cfg.init_x[1] = 1; cfg.init_x[2] = 2; cfg.init_x[3] = 3; cfg.init_x[4] = 4; cfg.init_x[7] = kN;
    auto st = ExecuteAuditedCore(&ram, cfg, "ilp4_aarch64", "AArch64", kN * 18ULL, "Canonical aarch64_v82a_v1 ILP4");
    st.golden_ok = st.halted && Match4(st.x[1], st.x[2], st.x[3], st.x[4], kIlp4Gold);
    Check(st.golden_ok, "ilp4_aarch64 golden");
    PrintAuditSummary(st);
    recs.push_back(st);
  }
  // 1C. Wasm 2.0 ILP4 (Stack-RAT live pack)
  {
    std::vector<uint8_t> bc;
    auto EmitDouble = [&](uint8_t loc) { bc.insert(bc.end(), {0x20, loc, 0x20, loc, 0x6A, 0x21, loc}); };
    auto EmitAddImm = [&](uint8_t loc, uint8_t imm) { bc.insert(bc.end(), {0x20, loc, 0x41, imm, 0x6A, 0x21, loc}); };
    EmitDouble(0); EmitDouble(1); EmitDouble(2); EmitDouble(3);
    EmitAddImm(0, 3); EmitAddImm(1, 5); EmitAddImm(2, 7); EmitAddImm(3, 11);
    EmitDouble(0); EmitDouble(1); EmitDouble(2); EmitDouble(3);
    EmitAddImm(0, 13); EmitAddImm(1, 17); EmitAddImm(2, 19); EmitAddImm(3, 23);
    EmitAddImm(4, 0xFF);
    bc.push_back(0x20); bc.push_back(4);
    const int br_off = -static_cast<int>(bc.size());
    bc.push_back(0x81); bc.push_back(static_cast<uint8_t>(br_off));
    bc.insert(bc.end(), {0x01, 0x01, 0x01, 0x01, 0xFF, 0x01, 0x01, 0x01});
    SparseRam ram;
    ram.WriteBytes(kGuestCodePa, bc);
    LiveCfg cfg{};
    cfg.pack = &pack_srat; cfg.mode_key = 0x01; cfg.enable_linmem = true;
    cfg.init_x[8] = 1; cfg.init_x[9] = 2; cfg.init_x[10] = 3; cfg.init_x[11] = 4; cfg.init_x[12] = kN;
    auto st = ExecuteAuditedCore(&ram, cfg, "ilp4_wasm_srat", "Wasm", kN * 70ULL, "Stack-RAT Wasm ILP4");
    st.golden_ok = st.halted && Match4(st.x[8], st.x[9], st.x[10], st.x[11], kIlp4Gold);
    Check(st.golden_ok, "ilp4_wasm_srat golden");
    PrintAuditSummary(st);
    recs.push_back(st);
  }
  // 1D. x86-64 ILP4 (`x86_64_modern_v1`, live `Ztso=1`, `enable_aux6=1`)
  const std::vector<uint8_t> x86_ilp4_code = {
      0x48, 0x01, 0xFF, 0x48, 0x01, 0xD2, 0x48, 0x01, 0xDB, 0x48, 0x01, 0xF6,
      0x48, 0x83, 0xC7, 0x03, 0x48, 0x83, 0xC2, 0x05, 0x48, 0x83, 0xC3, 0x07, 0x48, 0x83, 0xC6, 0x0B,
      0x48, 0x01, 0xFF, 0x48, 0x01, 0xD2, 0x48, 0x01, 0xDB, 0x48, 0x01, 0xF6,
      0x48, 0x83, 0xC7, 0x0D, 0x48, 0x83, 0xC2, 0x11, 0x48, 0x83, 0xC3, 0x13, 0x48, 0x83, 0xC6, 0x17,
      0x48, 0x83, 0xE9, 0x01,
      0x75, 0xC2,
      0xB8, 93, 0, 0, 0,
      0x0F, 0x05,
  };
  {
    SparseRam ram;
    ram.WriteBytes(kGuestCodePa, x86_ilp4_code);
    LiveCfg cfg{};
    cfg.pack = &pack_x86; cfg.mode_key = pack_x86.mode_key;
    cfg.enable_aux6 = true; cfg.enable_ztso = true;
    cfg.init_x[23] = 1; cfg.init_x[18] = 2; cfg.init_x[19] = 3; cfg.init_x[22] = 4; cfg.init_x[17] = kN;
    auto st = ExecuteAuditedCore(&ram, cfg, "ilp4_x86_64", "x86-64", kN * 18ULL, "Canonical x86_64_modern_v1 ILP4 (Ztso=1, AUX6=1)");
    st.golden_ok = st.halted && Match4(st.x[23], st.x[18], st.x[19], st.x[22], kIlp4Gold);
    Check(st.golden_ok, "ilp4_x86_64 golden");
    PrintAuditSummary(st);
    recs.push_back(st);
  }
  // 1E. Counterfactual: x86-64 ILP4 with `Ztso=0` (isolates Ztso effect)
  {
    SparseRam ram;
    ram.WriteBytes(kGuestCodePa, x86_ilp4_code);
    LiveCfg cfg{};
    cfg.pack = &pack_x86; cfg.mode_key = pack_x86.mode_key;
    cfg.enable_aux6 = true; cfg.enable_ztso = false;
    cfg.init_x[23] = 1; cfg.init_x[18] = 2; cfg.init_x[19] = 3; cfg.init_x[22] = 4; cfg.init_x[17] = kN;
    auto st = ExecuteAuditedCore(&ram, cfg, "ilp4_x86_no_ztso", "x86-64", kN * 18ULL, "Counterfactual x86-64 ILP4 with Ztso=0");
    st.golden_ok = st.halted && Match4(st.x[23], st.x[18], st.x[19], st.x[22], kIlp4Gold);
    Check(st.golden_ok, "ilp4_x86_no_ztso golden");
    PrintAuditSummary(st);
    recs.push_back(st);
  }
  // 1F. Counterfactual: x86-64 ILP4 with `wr_aux6` cleared on ADD templates (ONLY SUB writes RFLAGS, matching A64!)
  {
    GenericPack pack_x86_deadflag = pack_x86;
    // Clear bit 11 (wr_aux6) on ADD templates ONLY (keep SUB/CMP/JNE intact so branch flags stay 100% architectural!)
    // Specifically: TPL_ALU with native_op == 0 (ADD) or 10 (ADDW) and !rd_aux6
    for (auto& t : pack_x86_deadflag.tpls) {
      const uint8_t kind = static_cast<uint8_t>(t.word & 0xFu);
      const uint8_t nop  = static_cast<uint8_t>((t.word >> 16) & 0x3Fu);
      const bool wr_a6   = ((t.word >> 11) & 1ULL) != 0ULL;
      const bool rd_a6   = ((t.word >> 12) & 1ULL) != 0ULL;
      if (kind == 6u && wr_a6 && !rd_a6 && (nop == 0u || nop == 10u)) {
        t.word &= ~(1ULL << 11);
      }
    }
    SparseRam ram;
    ram.WriteBytes(kGuestCodePa, x86_ilp4_code);
    LiveCfg cfg{};
    cfg.pack = &pack_x86_deadflag; cfg.mode_key = pack_x86_deadflag.mode_key;
    cfg.enable_aux6 = true; cfg.enable_ztso = true;
    cfg.init_x[23] = 1; cfg.init_x[18] = 2; cfg.init_x[19] = 3; cfg.init_x[22] = 4; cfg.init_x[17] = kN;
    auto st = ExecuteAuditedCore(&ram, cfg, "ilp4_x86_deadflag", "x86-64", kN * 18ULL,
                                 "Counterfactual x86-64 ILP4 with dead-flag elimination on ADD (SUB still writes RFLAGS)");
    st.golden_ok = st.halted && Match4(st.x[23], st.x[18], st.x[19], st.x[22], kIlp4Gold);
    Check(st.golden_ok, "ilp4_x86_deadflag golden");
    PrintAuditSummary(st);
    recs.push_back(st);
  }
  // 1G. Counterfactual: AArch64 ILP4 where every ADD is ADDS (wr_aux6=1, symmetric flag writes vs x86!)
  {
    auto A64AddsX  = [](uint32_t rd, uint32_t rn, uint32_t rm) -> uint32_t { return 0xAB000000u | (rm << 16) | (rn << 5) | rd; };
    auto A64AddsiX = [](uint32_t rd, uint32_t rn, uint32_t imm12) -> uint32_t { return 0xB1000000u | ((imm12 & 0xFFFu) << 10) | (rn << 5) | rd; };
    const std::vector<uint32_t> prog = {
        A64AddsX(1, 1, 1),   A64AddsX(2, 2, 2),   A64AddsX(3, 3, 3),   A64AddsX(4, 4, 4),
        A64AddsiX(1, 1, 3),  A64AddsiX(2, 2, 5),  A64AddsiX(3, 3, 7),  A64AddsiX(4, 4, 11),
        A64AddsX(1, 1, 1),   A64AddsX(2, 2, 2),   A64AddsX(3, 3, 3),   A64AddsX(4, 4, 4),
        A64AddsiX(1, 1, 13), A64AddsiX(2, 2, 17), A64AddsiX(3, 3, 19), A64AddsiX(4, 4, 23),
        0xF10004E7u, 0x54FFFDE1u, 0xD4000001u,
    };
    SparseRam ram;
    for (size_t i = 0; i < prog.size(); ++i) ram.Write32(kGuestCodePa + 4ULL * i, prog[i]);
    LiveCfg cfg{};
    cfg.pack = &pack_a64; cfg.mode_key = pack_a64.mode_key; cfg.enable_aux6 = true;
    cfg.init_x[1] = 1; cfg.init_x[2] = 2; cfg.init_x[3] = 3; cfg.init_x[4] = 4; cfg.init_x[7] = kN;
    auto st = ExecuteAuditedCore(&ram, cfg, "ilp4_a64_all_adds", "AArch64", kN * 18ULL,
                                 "Counterfactual AArch64 ILP4 using ADDS/ADDSI (all 17 ALU ops write NZCV like x86)");
    st.golden_ok = st.halted && Match4(st.x[1], st.x[2], st.x[3], st.x[4], kIlp4Gold);
    Check(st.golden_ok, "ilp4_a64_all_adds golden");
    PrintAuditSummary(st);
    recs.push_back(st);
  }

  // ==========================================================================
  // PART 2: Scalar Dot Product (N=128) — Native, A64 (OFF/cold), Wasm, x86-64
  // ==========================================================================
  std::printf("\n--- [Part 2] Scalar Dot Product (array_dot_128, N=128) ---\n");
  // 2A. Native RV64 dot
  {
    SparseRam ram;
    SeedDotArrays(&ram, kGuestDataPa, kN);
    RvAsm u(&ram, kGuestCodePa);
    const uint64_t lpc = u.pc();
    u.Lw(14, 11, 0); u.Lw(15, 12, 0); u.Mulw(16, 14, 15); u.Addw(10, 10, 16);
    u.Addi(11, 11, 4); u.Addi(12, 12, 4); u.Addi(13, 13, -1);
    u.Bne(13, 0, static_cast<int32_t>(lpc - u.pc())); u.Ecall();
    LiveCfg cfg{};
    cfg.mode_key = 0; cfg.enable_sys_int = false;
    cfg.init_x[10] = 0; cfg.init_x[11] = kGuestDataVa; cfg.init_x[12] = kGuestDataVa + 0x400ULL; cfg.init_x[13] = kN;
    auto st = ExecuteAuditedCore(&ram, cfg, "dot_native_rv64", "RV64", kN * 8ULL + 1ULL, "Native RVA23 scalar dot N=128");
    st.golden_ok = st.halted && static_cast<uint32_t>(st.x[10]) == kDotGold;
    Check(st.golden_ok, "dot_native_rv64 golden");
    PrintAuditSummary(st);
    recs.push_back(st);
  }
  const std::vector<uint32_t> a64_dot = {
      0xB94000A1u, 0xB94000C2u, 0x1B027C23u, 0x0B030000u,
      0x910010A5u, 0x910010C6u, 0xF10004E7u, 0x54FFFF21u, 0xD4000001u,
  };
  // 2B. AArch64 dot (UOC ON cold start + UOC OFF pure cold)
  for (int dis = 0; dis <= 1; ++dis) {
    SparseRam ram;
    SeedDotArrays(&ram, kGuestDataPa, kN);
    for (size_t i = 0; i < a64_dot.size(); ++i) ram.Write32(kGuestCodePa + 4ULL * i, a64_dot[i]);
    LiveCfg cfg{};
    cfg.pack = &pack_a64; cfg.mode_key = pack_a64.mode_key; cfg.enable_aux6 = true; cfg.uoc_dis = (dis != 0);
    cfg.init_x[28] = 0; cfg.init_x[5] = kGuestDataVa; cfg.init_x[6] = kGuestDataVa + 0x400ULL; cfg.init_x[7] = kN;
    auto st = ExecuteAuditedCore(&ram, cfg, dis ? "dot_a64_uoc_off" : "dot_a64_cold", "AArch64", kN * 8ULL,
                                 dis ? "AArch64 scalar dot DuC OFF (pure cold)" : "AArch64 scalar dot DuC ON cold start");
    st.golden_ok = st.halted && static_cast<uint32_t>(st.x[28]) == kDotGold;
    Check(st.golden_ok, st.id + " golden");
    PrintAuditSummary(st);
    recs.push_back(st);
  }
  // 2C. Wasm 2.0 canonical W3C `.wasm` dot (`wasm_core_v1`)
  {
    const std::vector<uint8_t> wasm_dot = {
        0x41, 0x00, 0x21, 0x03,
        0x03, 0x40,
        0x20, 0x01, 0x28, 0x02, 0x00,
        0x20, 0x00, 0x28, 0x02, 0x00,
        0x6C, 0x20, 0x03, 0x6A, 0x21, 0x03,
        0x20, 0x00, 0x41, 0x04, 0x6A, 0x21, 0x00,
        0x20, 0x01, 0x41, 0x04, 0x6A, 0x21, 0x01,
        0x20, 0x02, 0x41, 0x7F, 0x6A, 0x22, 0x02,
        0x0D, 0x00,
        0x0B,
        0x20, 0x03, 0x0B,
    };
    SparseRam ram;
    SeedDotArrays(&ram, kLinMemPa, kN);
    ram.WriteBytes(kGuestCodePa, wasm_dot);
    LiveCfg cfg{};
    cfg.pack = &pack_wasm; cfg.mode_key = 0x01; cfg.enable_linmem = true;
    cfg.init_x[8] = 0x000ULL; cfg.init_x[9] = 0x400ULL; cfg.init_x[10] = kN;
    auto st = ExecuteAuditedCore(&ram, cfg, "dot_wasm_clang49", "Wasm", kN * 21ULL, "Canonical wasm_core_v1 49B W3C .wasm dot");
    st.golden_ok = st.halted && static_cast<uint32_t>(st.x[24]) == kDotGold;
    Check(st.golden_ok, "dot_wasm_clang49 golden");
    PrintAuditSummary(st);
    recs.push_back(st);
  }
  // 2D. x86-64 scalar dot (`x86_64_modern_v1`, live `Ztso=1`)
  const std::vector<uint8_t> x86_dot = {
      0x8B, 0x06, 0x8B, 0x17, 0x0F, 0xAF, 0xC2, 0x48, 0x01, 0xC3,
      0x48, 0x83, 0xC6, 0x04, 0x48, 0x83, 0xC7, 0x04,
      0x48, 0x83, 0xE9, 0x01, 0x75, 0xE8, 0xB8, 93, 0, 0, 0, 0x0F, 0x05,
  };
  {
    SparseRam ram;
    SeedDotArrays(&ram, kGuestDataPa, kN);
    ram.WriteBytes(kGuestCodePa, x86_dot);
    LiveCfg cfg{};
    cfg.pack = &pack_x86; cfg.mode_key = pack_x86.mode_key;
    cfg.enable_aux6 = true; cfg.enable_ztso = true;
    cfg.init_x[17] = kN; cfg.init_x[19] = 0; cfg.init_x[22] = kGuestDataVa; cfg.init_x[23] = kGuestDataVa + 0x400ULL;
    auto st = ExecuteAuditedCore(&ram, cfg, "dot_x86_64", "x86-64", kN * 8ULL, "Canonical x86_64_modern_v1 scalar dot (Ztso=1)");
    st.golden_ok = st.halted && static_cast<uint32_t>(st.x[19]) == kDotGold;
    Check(st.golden_ok, "dot_x86_64 golden");
    PrintAuditSummary(st);
    recs.push_back(st);
  }
  // 2E. Counterfactual: x86-64 scalar dot with `Ztso=0`
  {
    SparseRam ram;
    SeedDotArrays(&ram, kGuestDataPa, kN);
    ram.WriteBytes(kGuestCodePa, x86_dot);
    LiveCfg cfg{};
    cfg.pack = &pack_x86; cfg.mode_key = pack_x86.mode_key;
    cfg.enable_aux6 = true; cfg.enable_ztso = false;
    cfg.init_x[17] = kN; cfg.init_x[19] = 0; cfg.init_x[22] = kGuestDataVa; cfg.init_x[23] = kGuestDataVa + 0x400ULL;
    auto st = ExecuteAuditedCore(&ram, cfg, "dot_x86_no_ztso", "x86-64", kN * 8ULL, "Counterfactual x86-64 scalar dot with Ztso=0");
    st.golden_ok = st.halted && static_cast<uint32_t>(st.x[19]) == kDotGold;
    Check(st.golden_ok, "dot_x86_no_ztso golden");
    PrintAuditSummary(st);
    recs.push_back(st);
  }
  // 2F. Counterfactual: x86-64 scalar dot with dead-flag elimination on ADD templates (`wr_aux6=0` on ADD)
  {
    GenericPack pack_x86_df = pack_x86;
    for (auto& t : pack_x86_df.tpls) {
      const uint8_t kind = static_cast<uint8_t>(t.word & 0xFu);
      const uint8_t nop  = static_cast<uint8_t>((t.word >> 16) & 0x3Fu);
      const bool wr_a6   = ((t.word >> 11) & 1ULL) != 0ULL;
      const bool rd_a6   = ((t.word >> 12) & 1ULL) != 0ULL;
      if (kind == 6u && wr_a6 && !rd_a6 && (nop == 0u || nop == 10u)) t.word &= ~(1ULL << 11);
    }
    SparseRam ram;
    SeedDotArrays(&ram, kGuestDataPa, kN);
    ram.WriteBytes(kGuestCodePa, x86_dot);
    LiveCfg cfg{};
    cfg.pack = &pack_x86_df; cfg.mode_key = pack_x86_df.mode_key;
    cfg.enable_aux6 = true; cfg.enable_ztso = true;
    cfg.init_x[17] = kN; cfg.init_x[19] = 0; cfg.init_x[22] = kGuestDataVa; cfg.init_x[23] = kGuestDataVa + 0x400ULL;
    auto st = ExecuteAuditedCore(&ram, cfg, "dot_x86_deadflag", "x86-64", kN * 8ULL,
                                 "Counterfactual x86-64 scalar dot with dead-flag elimination on ADD (Ztso=1)");
    st.golden_ok = st.halted && static_cast<uint32_t>(st.x[19]) == kDotGold;
    Check(st.golden_ok, "dot_x86_deadflag golden");
    PrintAuditSummary(st);
    recs.push_back(st);
  }
  // 2G. Counterfactual: x86-64 scalar dot with BOTH Ztso=0 AND dead-flag elimination on ADD (2x2 factorial completion!)
  {
    GenericPack pack_x86_df = pack_x86;
    for (auto& t : pack_x86_df.tpls) {
      const uint8_t kind = static_cast<uint8_t>(t.word & 0xFu);
      const uint8_t nop  = static_cast<uint8_t>((t.word >> 16) & 0x3Fu);
      const bool wr_a6   = ((t.word >> 11) & 1ULL) != 0ULL;
      const bool rd_a6   = ((t.word >> 12) & 1ULL) != 0ULL;
      if (kind == 6u && wr_a6 && !rd_a6 && (nop == 0u || nop == 10u)) t.word &= ~(1ULL << 11);
    }
    SparseRam ram;
    SeedDotArrays(&ram, kGuestDataPa, kN);
    ram.WriteBytes(kGuestCodePa, x86_dot);
    LiveCfg cfg{};
    cfg.pack = &pack_x86_df; cfg.mode_key = pack_x86_df.mode_key;
    cfg.enable_aux6 = true; cfg.enable_ztso = false;
    cfg.init_x[17] = kN; cfg.init_x[19] = 0; cfg.init_x[22] = kGuestDataVa; cfg.init_x[23] = kGuestDataVa + 0x400ULL;
    auto st = ExecuteAuditedCore(&ram, cfg, "dot_x86_no_ztso_deadflag", "x86-64", kN * 8ULL,
                                 "Counterfactual x86-64 scalar dot with BOTH Ztso=0 and dead-flag elimination on ADD");
    st.golden_ok = st.halted && static_cast<uint32_t>(st.x[19]) == kDotGold;
    Check(st.golden_ok, "dot_x86_no_ztso_deadflag golden");
    PrintAuditSummary(st);
    recs.push_back(st);
  }

  // ==========================================================================
  // PART 3: Cross-Page (0xFFF->0x1000) & Cross-16B-Window Splices
  // ==========================================================================
  std::printf("\n--- [Part 3] Cross-Page (4KiB) & Cross-16B Window Splices ---\n");
  // 3A. AArch64 dot loop placed across 4 KiB page boundary (`kGuestCodeVa + 0xFF4`)
  {
    SparseRam ram;
    SeedDotArrays(&ram, kGuestDataPa, kN);
    const uint64_t xoff = 0xFF4ULL;  // 3 insns before 4 KiB edge, 6 insns on next page!
    for (size_t i = 0; i < a64_dot.size(); ++i) ram.Write32(kGuestCodePa + xoff + 4ULL * i, a64_dot[i]);
    LiveCfg cfg{};
    cfg.pack = &pack_a64; cfg.mode_key = pack_a64.mode_key; cfg.enable_aux6 = true;
    cfg.entry_va = kGuestCodeVa + xoff;
    cfg.init_x[28] = 0; cfg.init_x[5] = kGuestDataVa; cfg.init_x[6] = kGuestDataVa + 0x400ULL; cfg.init_x[7] = kN;
    auto st = ExecuteAuditedCore(&ram, cfg, "xpage_a64_dot", "AArch64", kN * 8ULL,
                                 "AArch64 dot loop straddling 4KiB page boundary (0x40FF4->0x41000)");
    st.golden_ok = st.halted && static_cast<uint32_t>(st.x[28]) == kDotGold;
    Check(st.golden_ok, "xpage_a64_dot golden");
    PrintAuditSummary(st);
    recs.push_back(st);
  }
  // 3B. x86-64 dot loop crossing 4 KiB page cleanly on superblock boundary (`0x040FF8`: 1B NOP, loop @ `0x040FF9` -> SB0 7B ends at 0x40FFF, SB1 starts cleanly at 0x41000!)
  {
    SparseRam ram;
    SeedDotArrays(&ram, kGuestDataPa, kN);
    const uint64_t entry_off = 0xFF8ULL;  // even VA for RISC-V sepc[0]==0
    ram.Write8(kGuestCodePa + entry_off, 0x90u);  // 1B NOP -> loop starts at 0x40FF9; SB0 = 7B (0x40FF9..0x40FFF), SB1 starts cleanly at 0x41000!
    ram.WriteBytes(kGuestCodePa + entry_off + 1ULL, x86_dot);
    LiveCfg cfg{};
    cfg.pack = &pack_x86; cfg.mode_key = pack_x86.mode_key; cfg.enable_aux6 = true; cfg.enable_ztso = true;
    cfg.entry_va = kGuestCodeVa + entry_off;
    cfg.init_x[17] = kN; cfg.init_x[19] = 0; cfg.init_x[22] = kGuestDataVa; cfg.init_x[23] = kGuestDataVa + 0x400ULL;
    auto st = ExecuteAuditedCore(&ram, cfg, "xpage_x86_dot_clean", "x86-64", kN * 8ULL + 1ULL,
                                 "x86-64 dot loop crossing 4KiB boundary cleanly between superblocks (0x40FF9->0x41000)");
    st.golden_ok = st.halted && static_cast<uint32_t>(st.x[19]) == kDotGold;
    Check(st.golden_ok, "xpage_x86_dot_clean golden");
    PrintAuditSummary(st);
    recs.push_back(st);
  }
  // 3C. x86-64 dot loop straddling 4 KiB page boundary mid-superblock (`0x040FF6`: 1B NOP, loop @ 0x040FF7 splits 3B `add rbx, rax` across 0x040FFE..0x041000!)
  // Exposes mosaic_core.sv:34465 (`cvm_skip_probe_once_q <= 1'b1` unconditionally on cross-page stream exit, bypassing anchor `s2_xpage_16b_ok_c` UOC hit!).
  {
    SparseRam ram;
    SeedDotArrays(&ram, kGuestDataPa, kN);
    const uint64_t entry_off = 0xFF6ULL;  // even VA for RISC-V sepc[0]==0
    ram.Write8(kGuestCodePa + entry_off, 0x90u);  // 1-byte x86 NOP -> loop starts at 0x040FF7!
    ram.WriteBytes(kGuestCodePa + entry_off + 1ULL, x86_dot);
    LiveCfg cfg{};
    cfg.pack = &pack_x86; cfg.mode_key = pack_x86.mode_key; cfg.enable_aux6 = true; cfg.enable_ztso = true;
    cfg.entry_va = kGuestCodeVa + entry_off;
    cfg.max_cycles = 200000ULL;  // ~130k cycles due to forced cold re-decode on every cross-page iteration!
    cfg.init_x[17] = kN; cfg.init_x[19] = 0; cfg.init_x[22] = kGuestDataVa; cfg.init_x[23] = kGuestDataVa + 0x400ULL;
    auto st = ExecuteAuditedCore(&ram, cfg, "xpage_x86_dot_split", "x86-64", kN * 8ULL + 1ULL,
                                 "x86-64 dot loop straddling 4KiB page boundary with split 3B insn (0x40FF7->0x40FFE..0x41000)");
    st.golden_ok = st.halted && static_cast<uint32_t>(st.x[19]) == kDotGold;
    Check(st.golden_ok, "xpage_x86_dot_split golden");
    PrintAuditSummary(st);
    recs.push_back(st);
  }

  // ==========================================================================
  // PART 4: Full-Lifecycle Multi-Step (Pre-warmed, SWITCH_BANK, INVALIDATE, ASID)
  // ==========================================================================
  std::printf("\n--- [Part 4] Full-Lifecycle: Pre-Warmed, Context Switch, Bank Flip, ASID ---\n");
  // 4A. Pre-warmed AArch64 & x86-64 steady state + XCMD_SWITCH_BANK (0 refills!)
  {
    SparseRam ram;
    SeedDotArrays(&ram, kGuestDataPa, kN);
    for (size_t i = 0; i < a64_dot.size(); ++i) ram.Write32(kGuestCodePa + 4ULL * i, a64_dot[i]);
    ram.WriteBytes(kGuestCodePa + 0x1000ULL, x86_dot);
    std::array<uint64_t, 32> ix_a4{}, ix_a128{}, ix_x4{}, ix_x128{};
    ix_a4[5] = kGuestDataVa; ix_a4[6] = kGuestDataVa + 0x400ULL; ix_a4[7] = 4ULL;
    ix_a128[5] = kGuestDataVa; ix_a128[6] = kGuestDataVa + 0x400ULL; ix_a128[7] = kN;
    ix_x4[22] = kGuestDataVa; ix_x4[23] = kGuestDataVa + 0x400ULL; ix_x4[17] = 4ULL;
    ix_x128[22] = kGuestDataVa; ix_x128[23] = kGuestDataVa + 0x400ULL; ix_x128[17] = kN;
    std::vector<MultiStepCfg> steps = {
        {MultiStepCfg::Action::kLoadPack,   &pack_a64, pack_a64.mode_key, true, false, 1ULL, kGuestCodeVa, ix_a4,   "lc_a64_warm4"},
        {MultiStepCfg::Action::kNone,       nullptr,   pack_a64.mode_key, true, false, 1ULL, kGuestCodeVa, ix_a128, "lc_a64_prewarmed"},
        {MultiStepCfg::Action::kLoadPack,   &pack_x86, pack_x86.mode_key, true, true,  1ULL, kGuestCodeVa + 0x1000ULL, ix_x4,   "lc_x86_warm4"},
        {MultiStepCfg::Action::kNone,       nullptr,   pack_x86.mode_key, true, true,  1ULL, kGuestCodeVa + 0x1000ULL, ix_x128, "lc_x86_prewarmed"},
        {MultiStepCfg::Action::kSwitchBank, nullptr,   pack_a64.mode_key, true, false, 1ULL, kGuestCodeVa, ix_a128, "lc_switch_bank_a64"},
    };
    auto res = ExecuteMultiStepAudited(&ram, steps);
    auto& r_apw = res[1].st;
    r_apw.isa = "AArch64"; r_apw.pack_name = pack_a64.name; r_apw.guest_ops = kN * 8ULL;
    r_apw.golden_ok = r_apw.halted && uint32_t(r_apw.x[28]) == kDotGold && r_apw.uc_fills == 0u;
    Check(r_apw.golden_ok, "lc_a64_prewarmed (0 fills)");
    PrintAuditSummary(r_apw);
    recs.push_back(r_apw);

    auto& r_xpw = res[3].st;
    r_xpw.isa = "x86-64"; r_xpw.pack_name = pack_x86.name; r_xpw.guest_ops = kN * 8ULL;
    r_xpw.golden_ok = r_xpw.halted && uint32_t(r_xpw.x[19]) == kDotGold && r_xpw.uc_fills == 0u;
    Check(r_xpw.golden_ok, "lc_x86_prewarmed (0 fills)");
    PrintAuditSummary(r_xpw);
    recs.push_back(r_xpw);

    auto& r_sw = res[4].st;
    r_sw.isa = "AArch64"; r_sw.pack_name = pack_a64.name; r_sw.guest_ops = kN * 8ULL;
    r_sw.notes = "Dual-slot XCMD_SWITCH_BANK A64<-x86 (0 refills)";
    r_sw.golden_ok = r_sw.halted && uint32_t(r_sw.x[28]) == kDotGold && r_sw.uc_fills == 0u;
    Check(r_sw.golden_ok, "lc_switch_bank_a64 (0 fills)");
    PrintAuditSummary(r_sw);
    recs.push_back(r_sw);
    lifecycle_ops.push_back({"xcmd_switch_bank_cycles", res[4].ctrl_op_cycles});
    lifecycle_ops.push_back({"load_pack_a64_cycles", res[0].ctrl_op_cycles});
    lifecycle_ops.push_back({"load_pack_x86_cycles", res[2].ctrl_op_cycles});
  }
  // 4A2. Pre-warmed x86-64 dot counterfactuals: Ztso=0 and Ztso=0 + dead-flag elimination (0 fills!)
  {
    GenericPack pack_x86_df = pack_x86;
    for (auto& t : pack_x86_df.tpls) {
      const uint8_t kind = static_cast<uint8_t>(t.word & 0xFu);
      const uint8_t nop  = static_cast<uint8_t>((t.word >> 16) & 0x3Fu);
      const bool wr_a6   = ((t.word >> 11) & 1ULL) != 0ULL;
      const bool rd_a6   = ((t.word >> 12) & 1ULL) != 0ULL;
      if (kind == 6u && wr_a6 && !rd_a6 && (nop == 0u || nop == 10u)) t.word &= ~(1ULL << 11);
    }
    SparseRam ram;
    SeedDotArrays(&ram, kGuestDataPa, kN);
    ram.WriteBytes(kGuestCodePa, x86_dot);
    std::array<uint64_t, 32> ix_x4{}, ix_x128{};
    ix_x4[22] = kGuestDataVa; ix_x4[23] = kGuestDataVa + 0x400ULL; ix_x4[17] = 4ULL;
    ix_x128[22] = kGuestDataVa; ix_x128[23] = kGuestDataVa + 0x400ULL; ix_x128[17] = kN;
    std::vector<MultiStepCfg> steps = {
        {MultiStepCfg::Action::kLoadPack,          &pack_x86,    pack_x86.mode_key,    true, false, 1ULL, kGuestCodeVa, ix_x4,   "x86_noztso_w4"},
        {MultiStepCfg::Action::kNone,              nullptr,      pack_x86.mode_key,    true, false, 1ULL, kGuestCodeVa, ix_x128, "lc_x86_no_ztso_prewarm"},
        {MultiStepCfg::Action::kInvalidateAndLoad, &pack_x86_df, pack_x86_df.mode_key, true, false, 1ULL, kGuestCodeVa, ix_x4,   "x86_noztso_df_w4"},
        {MultiStepCfg::Action::kNone,              nullptr,      pack_x86_df.mode_key, true, false, 1ULL, kGuestCodeVa, ix_x128, "lc_x86_no_ztso_df_prewarm"},
    };
    auto res = ExecuteMultiStepAudited(&ram, steps);
    auto& r1 = res[1].st;
    r1.isa = "x86-64"; r1.pack_name = pack_x86.name; r1.guest_ops = kN * 8ULL;
    r1.notes = "Pre-warmed x86-64 scalar dot with Ztso=0 (0 fills)";
    r1.golden_ok = r1.halted && uint32_t(r1.x[19]) == kDotGold && r1.uc_fills == 0u;
    Check(r1.golden_ok, "lc_x86_no_ztso_prewarm (0 fills)");
    PrintAuditSummary(r1);
    recs.push_back(r1);

    auto& r3 = res[3].st;
    r3.isa = "x86-64"; r3.pack_name = pack_x86_df.name; r3.guest_ops = kN * 8ULL;
    r3.notes = "Pre-warmed x86-64 scalar dot with Ztso=0 + dead-flag elimination (0 fills)";
    r3.golden_ok = r3.halted && uint32_t(r3.x[19]) == kDotGold && r3.uc_fills == 0u;
    Check(r3.golden_ok, "lc_x86_no_ztso_df_prewarm (0 fills)");
    PrintAuditSummary(r3);
    recs.push_back(r3);
  }
  // 4B. Legacy XCMD_INVALIDATE + reload vs ASID 1->2->1
  {
    SparseRam ram;
    SeedDotArrays(&ram, kGuestDataPa, kN);
    for (size_t i = 0; i < a64_dot.size(); ++i) ram.Write32(kGuestCodePa + 4ULL * i, a64_dot[i]);
    ram.WriteBytes(kGuestCodePa + 0x1000ULL, x86_dot);
    std::array<uint64_t, 32> ix_a4{}, ix_a128{}, ix_x4{};
    ix_a4[5] = kGuestDataVa; ix_a4[6] = kGuestDataVa + 0x400ULL; ix_a4[7] = 4ULL;
    ix_a128[5] = kGuestDataVa; ix_a128[6] = kGuestDataVa + 0x400ULL; ix_a128[7] = kN;
    ix_x4[22] = kGuestDataVa; ix_x4[23] = kGuestDataVa + 0x400ULL; ix_x4[17] = 4ULL;
    std::vector<MultiStepCfg> steps = {
        {MultiStepCfg::Action::kLoadPack,          &pack_a64, pack_a64.mode_key, true, false, 1ULL, kGuestCodeVa, ix_a4,   "inv_a64_w4"},
        {MultiStepCfg::Action::kLoadPack,          &pack_x86, pack_x86.mode_key, true, true,  1ULL, kGuestCodeVa + 0x1000ULL, ix_x4, "inv_x86_w4"},
        {MultiStepCfg::Action::kInvalidateAndLoad, &pack_a64, pack_a64.mode_key, true, false, 1ULL, kGuestCodeVa, ix_a128, "lc_flash_inv_reload_a64"},
        {MultiStepCfg::Action::kNone,              nullptr,   pack_a64.mode_key, true, false, 2ULL, kGuestCodeVa, ix_a4,   "asid2_w4"},
        {MultiStepCfg::Action::kNone,              nullptr,   pack_a64.mode_key, true, false, 1ULL, kGuestCodeVa, ix_a128, "lc_asid_1_2_1_a64"},
    };
    auto res = ExecuteMultiStepAudited(&ram, steps);
    auto& r_inv = res[2].st;
    r_inv.isa = "AArch64"; r_inv.pack_name = pack_a64.name; r_inv.guest_ops = kN * 8ULL;
    r_inv.golden_ok = r_inv.halted && uint32_t(r_inv.x[28]) == kDotGold && r_inv.uc_fills > 0u;
    Check(r_inv.golden_ok, "lc_flash_inv_reload_a64");
    PrintAuditSummary(r_inv);
    recs.push_back(r_inv);
    lifecycle_ops.push_back({"xcmd_invalidate_plus_reload_a64_cycles", res[2].ctrl_op_cycles});

    auto& r_asid = res[4].st;
    r_asid.isa = "AArch64"; r_asid.pack_name = pack_a64.name; r_asid.guest_ops = kN * 8ULL;
    r_asid.golden_ok = r_asid.halted && uint32_t(r_asid.x[28]) == kDotGold && r_asid.uc_fills > 0u;
    Check(r_asid.golden_ok, "lc_asid_1_2_1_a64");
    PrintAuditSummary(r_asid);
    recs.push_back(r_asid);
  }
  // 4C. Pre-warmed 4-Chain ILP4 (AArch64 vs x86-64 steady-state, 0 fills!)
  {
    auto A64AddX  = [](uint32_t rd, uint32_t rn, uint32_t rm) -> uint32_t { return 0x8B000000u | (rm << 16) | (rn << 5) | rd; };
    auto A64AddiX = [](uint32_t rd, uint32_t rn, uint32_t imm12) -> uint32_t { return 0x91000000u | ((imm12 & 0xFFFu) << 10) | (rn << 5) | rd; };
    const std::vector<uint32_t> a64_ilp4 = {
        A64AddX(1, 1, 1),   A64AddX(2, 2, 2),   A64AddX(3, 3, 3),   A64AddX(4, 4, 4),
        A64AddiX(1, 1, 3),  A64AddiX(2, 2, 5),  A64AddiX(3, 3, 7),  A64AddiX(4, 4, 11),
        A64AddX(1, 1, 1),   A64AddX(2, 2, 2),   A64AddX(3, 3, 3),   A64AddX(4, 4, 4),
        A64AddiX(1, 1, 13), A64AddiX(2, 2, 17), A64AddiX(3, 3, 19), A64AddiX(4, 4, 23),
        0xF10004E7u, 0x54FFFDE1u, 0xD4000001u,
    };
    SparseRam ram;
    for (size_t i = 0; i < a64_ilp4.size(); ++i) ram.Write32(kGuestCodePa + 4ULL * i, a64_ilp4[i]);
    ram.WriteBytes(kGuestCodePa + 0x1000ULL, x86_ilp4_code);
    std::array<uint64_t, 32> ia4{}, ia128{}, ix4{}, ix128{};
    ia4[1] = 1; ia4[2] = 2; ia4[3] = 3; ia4[4] = 4; ia4[7] = 4;
    ia128[1] = 1; ia128[2] = 2; ia128[3] = 3; ia128[4] = 4; ia128[7] = kN;
    ix4[23] = 1; ix4[18] = 2; ix4[19] = 3; ix4[22] = 4; ix4[17] = 4;
    ix128[23] = 1; ix128[18] = 2; ix128[19] = 3; ix128[22] = 4; ix128[17] = kN;
    std::vector<MultiStepCfg> steps = {
        {MultiStepCfg::Action::kLoadPack, &pack_a64, pack_a64.mode_key, true, false, 1ULL, kGuestCodeVa, ia4,   "ilp4_a64_w4"},
        {MultiStepCfg::Action::kNone,     nullptr,   pack_a64.mode_key, true, false, 1ULL, kGuestCodeVa, ia128, "lc_ilp4_a64_prewarm"},
        {MultiStepCfg::Action::kLoadPack, &pack_x86, pack_x86.mode_key, true, true,  1ULL, kGuestCodeVa + 0x1000ULL, ix4,   "ilp4_x86_w4"},
        {MultiStepCfg::Action::kNone,     nullptr,   pack_x86.mode_key, true, true,  1ULL, kGuestCodeVa + 0x1000ULL, ix128, "lc_ilp4_x86_prewarm"},
    };
    auto res = ExecuteMultiStepAudited(&ram, steps);
    auto& r_a = res[1].st;
    r_a.isa = "AArch64"; r_a.pack_name = pack_a64.name; r_a.guest_ops = kN * 18ULL;
    r_a.notes = "Pre-warmed AArch64 ILP4 steady-state (0 fills)";
    r_a.golden_ok = r_a.halted && Match4(r_a.x[1], r_a.x[2], r_a.x[3], r_a.x[4], kIlp4Gold) && r_a.uc_fills == 0u;
    Check(r_a.golden_ok, "lc_ilp4_a64_prewarm (0 fills)");
    PrintAuditSummary(r_a);
    recs.push_back(r_a);

    auto& r_x = res[3].st;
    r_x.isa = "x86-64"; r_x.pack_name = pack_x86.name; r_x.guest_ops = kN * 18ULL;
    r_x.notes = "Pre-warmed x86-64 ILP4 steady-state (0 fills)";
    r_x.golden_ok = r_x.halted && Match4(r_x.x[23], r_x.x[18], r_x.x[19], r_x.x[22], kIlp4Gold) && r_x.uc_fills == 0u;
    Check(r_x.golden_ok, "lc_ilp4_x86_prewarm (0 fills)");
    PrintAuditSummary(r_x);
    recs.push_back(r_x);
  }

  // ==========================================================================
  // PART 5: Deopt (`scause=22`) Fallback Overhead (Guard-Miss + Sys-Intercept)
  // ==========================================================================
  std::printf("\n--- [Part 5] Live Deopt (scause=22) Fallback Overhead ---\n");
  // 5A. Polymorphic guard-miss deopt (`UOP_TAG_GUARD_EQ` fails on L5=2 -> scause=22, stval=0x101)
  {
    std::vector<uint8_t> bc = {
        0x80, 0x05,              // tag_guard_eq L5 (expects bit0==1, deopt_id=0x101) -> FAILS when L5=2!
        0x20, 0x00, 0x41, 0x07, 0x6A, 0x21, 0x00,
        0xFF,
    };
    SparseRam ram;
    ram.WriteBytes(kGuestCodePa, bc);
    LiveCfg cfg{};
    cfg.pack = &pack_py; cfg.mode_key = 0x15; cfg.enable_linmem = true;
    cfg.enable_sys_int = false; cfg.delegate_cause22 = true;
    cfg.init_x[8] = 42ULL; cfg.init_x[13] = 2ULL;  // bit0==0 -> triggers precise scause=22!
    auto st = ExecuteAuditedCore(&ram, cfg, "deopt_tag_guard_22", "Python-PEP659", 1ULL,
                                 "Live UOP_TAG_GUARD_EQ deopt (scause=22, stval=0x101, S-mode stvec latency)");
    st.golden_ok = st.halted && st.smode_deopt_taken && st.scause == 22ULL && st.stval == 0x101ULL && st.x[8] == 42ULL;
    Check(st.golden_ok, "deopt_tag_guard_22 (scause=22, stval=0x101, 0 younger leak)");
    std::printf("  [DEOPT] tag_guard_eq: guest=%lluc trap_to_stvec=%lluc scause=%llu stval=0x%llx sepc=0x%llx\n",
                (unsigned long long)st.guest_cycles, (unsigned long long)st.c_deopt_trap_to_stvec,
                (unsigned long long)st.scause, (unsigned long long)st.stval, (unsigned long long)st.sepc);
    recs.push_back(st);
  }
  // 5B. Warm UOP_SYSTEM intercept deopt (`scause=22` on AArch64 `svc #0` delegated to S-mode)
  {
    SparseRam ram;
    SeedDotArrays(&ram, kGuestDataPa, 4);
    for (size_t i = 0; i < a64_dot.size(); ++i) ram.Write32(kGuestCodePa + 4ULL * i, a64_dot[i]);
    LiveCfg cfg{};
    cfg.pack = &pack_a64; cfg.mode_key = pack_a64.mode_key;
    cfg.enable_aux6 = true; cfg.enable_sys_int = true; cfg.delegate_cause22 = true;
    cfg.init_x[28] = 0; cfg.init_x[5] = kGuestDataVa; cfg.init_x[6] = kGuestDataVa + 0x400ULL; cfg.init_x[7] = 4ULL;
    auto st = ExecuteAuditedCore(&ram, cfg, "deopt_a64_svc_22", "AArch64", 4ULL * 8ULL + 1ULL,
                                 "Live AArch64 svc #0 UOP_SYSTEM intercept -> delegated S-mode scause=22");
    st.golden_ok = st.halted && st.smode_deopt_taken && st.scause == 22ULL;
    Check(st.golden_ok, "deopt_a64_svc_22 (scause=22)");
    std::printf("  [DEOPT] a64_svc_int:  guest=%lluc trap_to_stvec=%lluc scause=%llu stval=0x%llx sepc=0x%llx\n",
                (unsigned long long)st.guest_cycles, (unsigned long long)st.c_deopt_trap_to_stvec,
                (unsigned long long)st.scause, (unsigned long long)st.stval, (unsigned long long)st.sepc);
    recs.push_back(st);
  }

  WriteAuditJson(json_out, recs, lifecycle_ops);
  std::printf("\nWrote %s\nRESULT (tb_w27_273b_hotpath_audit): %d passed, %d failed\n",
              json_out.c_str(), g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}
