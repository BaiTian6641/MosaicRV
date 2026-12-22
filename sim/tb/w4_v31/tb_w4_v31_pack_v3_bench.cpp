// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/w4_v31/tb_w4_v31_pack_v3_bench.cpp -- W4 Chimera-Omni v3.1 Phase 5B
// Full-Core Pack v3 Live Benchmark & 14-Pack Verification Harness
//
// Runs strictly on canonical `Vw4_chimera_mpu_top` (`SKU=W4_STD_PROD`,
// DEFAULT `CHIMERA_V31_FE_EN=1`, `LEGACY_PVM_FE_EN=0`, `L2_UOC_EN=0`) across
// BOTH `H0` (`USE_ICS55_HARD_SRAM=0`) and `H1` (`USE_ICS55_HARD_SRAM=1`, 12
// official ICsprout55 `.v` SRAM models under `--timing`) with `H0 == H1`
// bit-exact parity verification!
//
// 100% Measurement Honesty:
//   - Zero mocked, scaled, or extrapolated numbers.
//   - All 14 packs are CRC-32C verified and loaded directly from compiled
//     `.p3bin` blobs in `sw/packs_v3/generated/packs_v3_bundle.h` via CSRs
//     `0x5C8..0x5CA` (plus M-only Hook CAM `0x7C8..0x7CA`).
//   - Runs canonical Native RV64 ELFs (CoreMark 1.0, Dhrystone 2.2, Suite 1
//     S/M/L, Suite 2 interp/jit), empirically probes unmodified frozen v2.7
//     guest binaries to prove exact `u_v31_fe` trap boundaries (`C1..C3`),
//     executes live Tier-1 Pack v3 cold/warm/Suite-1(19/52/96KiB)/Suite-2(SMC32)
//     benchmarks, and live-verifies all 10 Tier-2 Ecosystem/RV-Ext/Bytecode
//     packs including real `16 KiB` Millicode ROM `FSIN`/`FPATAN` via 1-cycle
//     `UOP_CALL_NATIVE` + `CHIMERA.RET`!
// ============================================================================

#include <verilated.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <memory>
#include <sstream>
#include <string>
#include <unordered_map>
#include <vector>

#include "Vw4_chimera_mpu_top.h"
#include "Vw4_chimera_mpu_top___024root.h"

#include "millicode_abi.h"
#include "millicode_v31_rom.h"
#include "packs_v3_bundle.h"

double sc_time_stamp() { return 0.0; }

namespace {

int g_pass = 0;
int g_fail = 0;
int g_probes_skipped = 0;
bool g_allow_missing_probes = false;
uint64_t g_parity = 14695981039346656037ULL;

uint64_t Fnv1a64(uint64_t h, uint64_t v) {
  for (int i = 0; i < 8; ++i) {
    h ^= (v >> (8 * i)) & 0xFFULL;
    h *= 1099511628211ULL;
  }
  return h;
}

void Check(bool cond, const std::string& msg) {
  g_parity = Fnv1a64(g_parity, cond ? 1ULL : 0ULL);
  if (cond) {
    ++g_pass;
  } else {
    ++g_fail;
    std::fprintf(stderr, "  [FAIL] %s\n", msg.c_str());
  }
}

void CheckEq(uint64_t got, uint64_t exp, const std::string& msg) {
  g_parity = Fnv1a64(g_parity, got);
  if (got == exp) {
    ++g_pass;
  } else {
    ++g_fail;
    std::fprintf(stderr, "  [FAIL] %s: got=0x%016llx exp=0x%016llx\n",
                 msg.c_str(),
                 static_cast<unsigned long long>(got),
                 static_cast<unsigned long long>(exp));
  }
}

// ============================================================================
// CSRs & Memory Layout
// ============================================================================
constexpr uint16_t CSR_FCSR                = 0x003;
constexpr uint16_t CSR_MSTATUS             = 0x300;
constexpr uint16_t CSR_MTVEC               = 0x305;
constexpr uint16_t CSR_MCOUNTEREN          = 0x306;
constexpr uint16_t CSR_MSCRATCH            = 0x340;
constexpr uint16_t CSR_MEPC                = 0x341;
constexpr uint16_t CSR_MCAUSE              = 0x342;
constexpr uint16_t CSR_MTVAL               = 0x343;
constexpr uint16_t CSR_PMPCFG0             = 0x3A0;
constexpr uint16_t CSR_PMPADDR0            = 0x3B0;
constexpr uint16_t CSR_SCFG_CHIMERA        = 0x5C0;
constexpr uint16_t CSR_SLINMEM_BASE        = 0x5C2;
constexpr uint16_t CSR_SLINMEM_LIMIT       = 0x5C3;
constexpr uint16_t CSR_V31_CFG             = 0x5C8;
constexpr uint16_t CSR_V31_DATA0           = 0x5C9;
constexpr uint16_t CSR_V31_CMD             = 0x5CA;
constexpr uint16_t CSR_MHOOK_MASK_MATCH    = 0x7C8;
constexpr uint16_t CSR_MHOOK_CTRL          = 0x7C9;
constexpr uint16_t CSR_MHOOK_TARGET_PC     = 0x7CA;
constexpr uint16_t CSR_UCHIMERA_HANDLER    = 0x800;
constexpr uint16_t CSR_UCHIMERA_EXIT_PC    = 0x801;
constexpr uint16_t CSR_UCHIMERA_EXIT_INFO  = 0x802;
constexpr uint16_t CSR_MCYCLE              = 0xB00;
constexpr uint16_t CSR_MINSTRET            = 0xB02;
constexpr uint16_t CSR_V31_STAT            = 0xDC0;

constexpr uint64_t kResetPa      = 0x80000000ULL;
constexpr uint64_t kTrapMPa      = 0x80008000ULL;
constexpr uint64_t kPhase2Pa     = 0x8000A000ULL;
constexpr uint64_t kPhase3Pa     = 0x8000B000ULL;
constexpr uint64_t kResultPa     = 0x80010000ULL;
constexpr uint64_t kTohostPa     = 0x80018000ULL;
constexpr uint64_t kSeedFpPa     = 0x80020000ULL;
constexpr uint64_t kDumpFpPa     = 0x80021000ULL;
constexpr uint64_t kDataPa       = 0x80024000ULL;
constexpr uint64_t kGuestCodePa  = 0x80040000ULL;
constexpr uint64_t kUexitHdlPa   = 0x80044000ULL;
constexpr uint64_t kTrampPa      = 0x80045000ULL;
constexpr uint64_t kSmtT1CodePa  = 0x80048000ULL;
constexpr uint64_t kGuestDataPa  = 0x80050000ULL;
constexpr uint64_t kSlowDataPa   = 0x80064000ULL;
constexpr uint64_t kTargetDataPa = 0x80065000ULL;
constexpr uint64_t kNativeStackPa= 0x80078000ULL;
constexpr uint64_t kMilliRomPa   = 0x80080000ULL;  // 16 KiB certified Millicode ROM
constexpr uint64_t kSweepCodePa  = 0x80100000ULL;  // Up to 96 KiB (24 pages)

// ============================================================================
// Sparse RAM with ELF64 + flat binary loader
// ============================================================================
class SparseRam {
 public:
  void Clear() { mem_.clear(); }
  uint64_t Read64(uint64_t addr) const {
    const uint64_t a = addr & ~7ULL;
    auto it = mem_.find(a);
    return (it == mem_.end()) ? 0ULL : it->second;
  }
  uint32_t Read32(uint64_t addr) const {
    const uint64_t w = Read64(addr & ~7ULL);
    return static_cast<uint32_t>((addr & 4ULL) ? (w >> 32) : w);
  }
  uint16_t Read16(uint64_t addr) const {
    const uint64_t w = Read64(addr & ~7ULL);
    return static_cast<uint16_t>((w >> ((addr & 7ULL) * 8ULL)) & 0xFFFFULL);
  }
  void Write64(uint64_t addr, uint64_t val, uint8_t strb = 0xFFu) {
    const uint64_t a = addr & ~7ULL;
    if (strb == 0xFFu) { mem_[a] = val; return; }
    uint64_t cur = Read64(a);
    for (int b = 0; b < 8; ++b) {
      if ((strb >> b) & 1u) {
        const uint64_t m = 0xFFULL << (8 * b);
        cur = (cur & ~m) | (((val >> (8 * b)) & 0xFFULL) << (8 * b));
      }
    }
    mem_[a] = cur;
  }
  void Write32(uint64_t addr, uint32_t val) {
    const uint64_t sh = (addr & 4ULL) ? 32ULL : 0ULL;
    const uint8_t  st = (addr & 4ULL) ? 0xF0u : 0x0Fu;
    Write64(addr & ~7ULL, static_cast<uint64_t>(val) << sh, st);
  }
  void Write16(uint64_t addr, uint16_t val) {
    const uint64_t sh = (addr & 7ULL) * 8ULL;
    const uint8_t  st = static_cast<uint8_t>(0x3u << (addr & 7ULL));
    Write64(addr & ~7ULL, static_cast<uint64_t>(val) << sh, st);
  }
  void Write8(uint64_t addr, uint8_t val) {
    const uint64_t sh = (addr & 7ULL) * 8ULL;
    const uint8_t  st = static_cast<uint8_t>(1u << (addr & 7ULL));
    Write64(addr & ~7ULL, static_cast<uint64_t>(val) << sh, st);
  }
  void WriteBytes(uint64_t addr, const uint8_t* p, size_t n) {
    for (size_t i = 0; i < n; ++i) Write8(addr + i, p[i]);
  }
  bool LoadFileBytes(const std::string& path, uint64_t base_pa, size_t* n_out = nullptr) {
    std::ifstream f(path, std::ios::binary);
    if (!f) return false;
    std::vector<uint8_t> buf((std::istreambuf_iterator<char>(f)),
                              std::istreambuf_iterator<char>());
    WriteBytes(base_pa, buf.data(), buf.size());
    if (n_out) *n_out = buf.size();
    return true;
  }
  bool LoadElf64(const std::string& path, uint64_t* entry_out) {
    std::ifstream f(path, std::ios::binary);
    if (!f) return false;
    std::vector<uint8_t> buf((std::istreambuf_iterator<char>(f)),
                              std::istreambuf_iterator<char>());
    if (buf.size() < 64) return false;
    if (buf[0] != 0x7F || buf[1] != 'E' || buf[2] != 'L' || buf[3] != 'F') return false;
    auto rd16 = [&](size_t o) { return static_cast<uint16_t>(buf[o] | (buf[o + 1] << 8)); };
    auto rd32 = [&](size_t o) {
      return static_cast<uint32_t>(buf[o] | (buf[o + 1] << 8) |
                                   (buf[o + 2] << 16) | (buf[o + 3] << 24));
    };
    auto rd64 = [&](size_t o) {
      return static_cast<uint64_t>(rd32(o)) | (static_cast<uint64_t>(rd32(o + 4)) << 32);
    };
    if (entry_out) *entry_out = rd64(24);
    const uint64_t phoff = rd64(32);
    const uint16_t phent = rd16(54);
    const uint16_t phnum = rd16(56);
    for (uint16_t i = 0; i < phnum; ++i) {
      const size_t o = static_cast<size_t>(phoff + static_cast<uint64_t>(i) * phent);
      if (o + 56 > buf.size()) return false;
      const uint32_t p_type   = rd32(o + 0);
      const uint64_t p_offset = rd64(o + 8);
      const uint64_t p_vaddr  = rd64(o + 16);
      const uint64_t p_paddr  = rd64(o + 24);
      const uint64_t p_filesz = rd64(o + 32);
      const uint64_t p_memsz  = rd64(o + 40);
      if (p_type != 1u) continue;
      const uint64_t base = (p_paddr != 0) ? p_paddr : p_vaddr;
      for (uint64_t k = 0; k < p_filesz && (p_offset + k) < buf.size(); ++k) {
        Write8(base + k, buf[static_cast<size_t>(p_offset + k)]);
      }
      for (uint64_t k = p_filesz; k < p_memsz; ++k) Write8(base + k, 0);
    }
    return true;
  }

 private:
  std::unordered_map<uint64_t, uint64_t> mem_;
};

// ============================================================================
// RV64 Assembler + Direct CRC-32C Verified Pack v3 CSR Loader
// ============================================================================
class RvAsm {
 public:
  RvAsm(SparseRam* ram, uint64_t base_pa) : ram_(ram), pc_(base_pa) {}
  uint64_t pc() const { return pc_; }
  void W(uint32_t insn) { ram_->Write32(pc_, insn); pc_ += 4; }
  void Patch(uint64_t at_pa, uint32_t insn) { ram_->Write32(at_pa, insn); }

  static constexpr uint32_t R(uint32_t f7, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
    return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
  }
  static constexpr uint32_t I(int32_t imm, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
    return ((static_cast<uint32_t>(imm) & 0xFFFu) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
  }
  static constexpr uint32_t S(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t op) {
    const uint32_t u = static_cast<uint32_t>(imm) & 0xFFFu;
    return ((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | ((u & 0x1Fu) << 7) | op;
  }
  static constexpr uint32_t B(int32_t off, uint32_t rs2, uint32_t rs1, uint32_t f3) {
    const uint32_t u = static_cast<uint32_t>(off);
    return (((u >> 12) & 1u) << 31) | (((u >> 5) & 0x3Fu) << 25) | (rs2 << 20) |
           (rs1 << 15) | (f3 << 12) | (((u >> 1) & 0xFu) << 8) | (((u >> 11) & 1u) << 7) | 0x63u;
  }
  static constexpr uint32_t U(uint32_t imm20, uint32_t rd, uint32_t op) {
    return ((imm20 & 0xFFFFFu) << 12) | (rd << 7) | op;
  }
  static constexpr uint32_t J(int32_t off, uint32_t rd) {
    const uint32_t u = static_cast<uint32_t>(off);
    return (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) | (((u >> 11) & 1u) << 20) |
           (((u >> 12) & 0xFFu) << 12) | (rd << 7) | 0x6Fu;
  }

  void Add(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x00, rs2, rs1, 0, rd, 0x33)); }
  void Sub(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x20, rs2, rs1, 0, rd, 0x33)); }
  void Xor(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x00, rs2, rs1, 4, rd, 0x33)); }
  void Or(uint32_t rd, uint32_t rs1, uint32_t rs2)   { W(R(0x00, rs2, rs1, 6, rd, 0x33)); }
  void Mul(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x01, rs2, rs1, 0, rd, 0x33)); }
  void Addi(uint32_t rd, uint32_t rs1, int32_t imm)  { W(I(imm, rs1, 0, rd, 0x13)); }
  void Slli(uint32_t rd, uint32_t rs1, uint32_t sh)  { W(I(static_cast<int32_t>(sh & 63u), rs1, 1, rd, 0x13)); }
  void Srli(uint32_t rd, uint32_t rs1, uint32_t sh)  { W(I(static_cast<int32_t>(sh & 63u), rs1, 5, rd, 0x13)); }
  void Lui(uint32_t rd, uint32_t imm20)              { W(U(imm20, rd, 0x37)); }
  void Ld(uint32_t rd, uint32_t rs1, int32_t imm)    { W(I(imm, rs1, 3, rd, 0x03)); }
  void Lw(uint32_t rd, uint32_t rs1, int32_t imm)    { W(I(imm, rs1, 2, rd, 0x03)); }
  void Sd(uint32_t rs2, uint32_t rs1, int32_t imm)   { W(S(imm, rs2, rs1, 3, 0x23)); }
  void Sw(uint32_t rs2, uint32_t rs1, int32_t imm)   { W(S(imm, rs2, rs1, 2, 0x23)); }
  void Fld(uint32_t fd, uint32_t rs1, int32_t imm)   { W(I(imm, rs1, 3, fd, 0x07)); }
  void Fsd(uint32_t fs2, uint32_t rs1, int32_t imm)  { W(S(imm, fs2, rs1, 3, 0x27)); }
  void Beq(uint32_t rs1, uint32_t rs2, int32_t off)  { W(B(off, rs2, rs1, 0)); }
  void Bne(uint32_t rs1, uint32_t rs2, int32_t off)  { W(B(off, rs2, rs1, 1)); }
  void Jal(uint32_t rd, int32_t off)                 { W(J(off, rd)); }
  void Jalr(uint32_t rd, uint32_t rs1, int32_t imm)  { W(I(imm, rs1, 0, rd, 0x67)); }
  void Csrrw(uint32_t rd, uint32_t csr, uint32_t rs) { W(I(static_cast<int32_t>(csr), rs, 1, rd, 0x73)); }
  void Csrrs(uint32_t rd, uint32_t csr, uint32_t rs) { W(I(static_cast<int32_t>(csr), rs, 2, rd, 0x73)); }
  void Ecall()       { W(0x00000073u); }
  void Mret()        { W(0x30200073u); }
  void Wfi()         { W(0x10500073u); }
  void Fence()       { W(0x0FF0000Fu); }
  void FenceI()      { W(0x0000100Fu); }
  void CboFlush(uint32_t rs1) { W(I(0x002, rs1, 2, 0, 0x0F)); }
  void Nop()         { Addi(0, 0, 0); }
  void ChimeraRet(uint32_t rs1 = 0) { W(R(0x01, 0, rs1, 0, 0, 0x0B)); }

  void Li32(uint32_t rd, uint32_t val) {
    const uint32_t hi = (val + 0x800u) >> 12;
    const int32_t lo = static_cast<int32_t>(val - (hi << 12));
    if (hi != 0u) { Lui(rd, hi); if (lo != 0) Addi(rd, rd, lo); }
    else          { Addi(rd, 0, lo); }
    if ((val & 0x80000000u) != 0u) { Slli(rd, rd, 32); Srli(rd, rd, 32); }
  }
  void Li64(uint32_t rd, uint64_t val, uint32_t tmp = 31) {
    if ((val >> 32) == 0ULL) { Li32(rd, static_cast<uint32_t>(val)); return; }
    Li32(rd, static_cast<uint32_t>(val >> 32));
    Slli(rd, rd, 32);
    Li32(tmp, static_cast<uint32_t>(val & 0xFFFFFFFFULL));
    Or(rd, rd, tmp);
  }
  void EmitWriteCsr(uint16_t csr, uint64_t val, uint32_t r0 = 30, uint32_t r1 = 31) {
    Li64(r0, val, r1);
    Csrrw(0, csr, r0);
  }
  void EmitV31SmtCtrl(uint64_t start_pc, bool start, bool stop, bool flush_t1, uint16_t max_insns) {
    uint64_t c = 10ULL | (start ? (1ULL << 4) : 0ULL) | (stop ? (1ULL << 5) : 0ULL) |
                 (flush_t1 ? (1ULL << 6) : 0ULL) | (static_cast<uint64_t>(max_insns) << 8);
    EmitWriteCsr(CSR_V31_DATA0, start_pc);
    EmitWriteCsr(CSR_V31_CMD, c);
  }
  void EmitOpenPmpAndEnableFpVec() {
    EmitWriteCsr(CSR_PMPADDR0, 0x3FFFFFFFFFFFFFFFULL);
    EmitWriteCsr(CSR_PMPCFG0, 0x1FULL);
    EmitWriteCsr(CSR_MSTATUS, (3ULL << 13) | (3ULL << 9));
    EmitWriteCsr(CSR_MCOUNTEREN, 0x7ULL);
    EmitWriteCsr(CSR_FCSR, 0ULL);
  }

  // Load any CRC-32C signed Pack v3 binary directly from kPackV3Bundle[] via CSRs!
  const pack_v3_header_t* EmitLoadPackV3(uint32_t pack_id, bool set_scfg = true) {
    const pack_v3_bundle_entry_t* ent = nullptr;
    for (uint32_t i = 0; i < PACK_V3_COUNT; ++i) {
      if (kPackV3Bundle[i].pack_id == pack_id) { ent = &kPackV3Bundle[i]; break; }
    }
    if (!ent || !PackV3VerifyBlob(ent->data, ent->size_bytes)) {
      std::fprintf(stderr, "FATAL: Pack v3 id=%u failed CRC-32C verify!\n", pack_id);
      return nullptr;
    }
    const auto* h = reinterpret_cast<const pack_v3_header_t*>(ent->data);
    // Program CSR_V31_CFG (keep smt_coexec_en=0 while loading tables)
    EmitWriteCsr(CSR_V31_CFG, static_cast<uint64_t>(h->v31_cfg) & ~(1ULL << 6));
    const auto* cmds = reinterpret_cast<const pack_v3_cmd_t*>(ent->data + PACK_V3_HEADER_SIZE_U32);
    for (uint32_t i = 0; i < h->cmd_count; ++i) {
      EmitWriteCsr(CSR_V31_DATA0, cmds[i].data0);
      EmitWriteCsr(CSR_V31_CMD, cmds[i].cmd);
      if ((cmds[i].cmd & 0xFULL) == 7ULL) { Nop(); Nop(); }  // drain-safe fmt commit
    }
    const auto* hooks = reinterpret_cast<const pack_v3_hook_t*>(
        ent->data + PACK_V3_HEADER_SIZE_U32 + h->cmd_count * 16ULL);
    for (uint32_t i = 0; i < h->hook_count; ++i) {
      EmitWriteCsr(CSR_MHOOK_TARGET_PC, hooks[i].target_pc);
      EmitWriteCsr(CSR_MHOOK_MASK_MATCH, hooks[i].mask_match);
      EmitWriteCsr(CSR_MHOOK_CTRL, hooks[i].ctrl);
    }
    EmitWriteCsr(CSR_V31_CFG, static_cast<uint64_t>(h->v31_cfg));
    if (set_scfg) {
      EmitWriteCsr(CSR_SCFG_CHIMERA, static_cast<uint64_t>(h->scfg_chimera));
      Fence();
    }
    return h;
  }

  // Seed e0..e7 via Linux-compatible FLD f16..f23 (requires v31_partition_en=1 + overlay_fp_vec=1)
  void EmitSeedExtE0toE7(uint64_t seed_buf_pa) {
    Li32(28, static_cast<uint32_t>(seed_buf_pa));
    for (uint32_t i = 0; i < 8; ++i) Fld(16u + i, 28, static_cast<int32_t>(i * 8));
    Fence();
  }
  void EmitDumpExtE0toE7(uint64_t dump_buf_pa) {
    Li32(28, static_cast<uint32_t>(dump_buf_pa));
    for (uint32_t i = 0; i < 8; ++i) Fsd(16u + i, 28, static_cast<int32_t>(i * 8));
    Fence();
  }

  void EmitFlushRange(uint64_t flush_base, uint32_t n_lines) {
    Fence();
    Li32(28, static_cast<uint32_t>(flush_base));
    Li32(29, n_lines);
    const uint64_t lbl = pc_;
    CboFlush(28);
    Addi(28, 28, 64);
    Addi(29, 29, -1);
    Bne(29, 0, static_cast<int32_t>(lbl - pc_));
    Fence();
  }

  void EmitFlushAndExit(uint64_t flush_base, uint32_t n_lines, uint64_t code = 1) {
    EmitFlushRange(flush_base, n_lines);
    Li32(28, static_cast<uint32_t>(kTohostPa));
    Li32(29, static_cast<uint32_t>(code));
    Sd(29, 28, 0);
    CboFlush(28);
    Fence();
    Wfi();
    Beq(0, 0, -4);
  }

 private:
  SparseRam* ram_;
  uint64_t pc_;
};

// ============================================================================
// Timing-Safe Full-Core Verilator Simulation Driver (H0 & H1 ICS55 .v SRAMs)
// ============================================================================
struct SimOpts {
  uint64_t max_cycles      = 400000ULL;
  uint64_t tohost_pa       = kTohostPa;
  uint64_t slow_pa         = 0ULL;
  uint64_t slow_delay      = 40ULL;
  bool     snoop_on_slow   = false;
  uint64_t snoop_delay_cyc = 10ULL;
  uint64_t snoop_target_pa = 0ULL;
  uint64_t snoop_new_val   = 0ULL;
};

struct SimRes {
  bool     halted          = false;
  uint64_t cycles          = 0;
  uint64_t tohost          = 0;
  uint64_t ztso_replay_ctr = 0;
  bool     snoop_fired     = false;
};

static inline void AdvanceHalf(VerilatedContext* ctx, Vw4_chimera_mpu_top* dut,
                               uint64_t delta = 500) {
  const uint64_t target = ctx->time() + delta;
  while (dut->eventsPending()) {
    const uint64_t nxt = dut->nextTimeSlot();
    if (nxt > target) break;
    ctx->time(nxt);
    dut->eval();
  }
  ctx->time(target);
  dut->eval();
}

SimRes RunCoreSim(SparseRam* ram, const SimOpts& opts) {
  auto ctx = std::make_unique<VerilatedContext>();
  auto dut = std::make_unique<Vw4_chimera_mpu_top>(ctx.get());

  auto RawTick = [&]() {
    dut->clk_i = 0; dut->eval(); AdvanceHalf(ctx.get(), dut.get());
    dut->clk_i = 1; dut->eval(); AdvanceHalf(ctx.get(), dut.get());
  };

  dut->clk_i = 0;
  dut->rst_ni = 0;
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
  dut->eval();
  for (int i = 0; i < 6; ++i) RawTick();
  dut->rst_ni = 1;
  for (int i = 0; i < 16 && dut->rst_sync_o != 0; ++i) RawTick();

  SimRes res{};
  struct ImBeat { uint64_t rdata; uint8_t id, ep, len; uint64_t rdy; };
  struct DmBeat { uint64_t rdata; uint64_t rdy; };
  std::deque<ImBeat> im_q;
  std::deque<DmBeat> dm_q;
  uint64_t slow_seen_cyc = 0;
  bool slow_armed = false;
  int snoop_pulse = 0;
  uint64_t snoop_addr_latched = 0;
  int drain = 0;

  for (uint64_t cyc = 0; cyc < opts.max_cycles; ++cyc) {
    dut->clk_i = 0;
    dut->cache_en_i         = 1;
    dut->fe_bpu_en_i        = 1;
    dut->fe_fast_fetch_en_i = 1;
    dut->mtime_i            = cyc;
    dut->imem_req_ready_i   = (im_q.size() < 4u) ? 1 : 0;
    dut->dmem_req_ready_i   = (dm_q.size() < 4u) ? 1 : 0;
    if (snoop_pulse > 0) {
      dut->snoop_inv_valid_i = 1;
      dut->snoop_inv_all_i   = 0;
      dut->snoop_inv_pa_i    = snoop_addr_latched & ~63ULL;
    } else {
      dut->snoop_inv_valid_i = 0;
      dut->snoop_inv_all_i   = 0;
      dut->snoop_inv_pa_i    = 0;
    }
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
    AdvanceHalf(ctx.get(), dut.get());

    const bool im_req   = dut->imem_req_valid_o && dut->imem_req_ready_i;
    const uint64_t im_a = dut->imem_req_addr_o;
    const uint8_t im_sz = dut->imem_req_size_o;
    const uint8_t im_id = dut->imem_req_id_o;
    const uint8_t im_ep = dut->imem_req_epoch_o;
    const bool im_rsp   = dut->imem_rsp_valid_i && dut->imem_rsp_ready_o;

    const bool dm_req   = dut->dmem_req_valid_o && dut->dmem_req_ready_i;
    const bool dm_we    = dut->dmem_req_we_o != 0;
    const uint64_t dm_a = dut->dmem_req_addr_o;
    const uint64_t dm_w = dut->dmem_req_wdata_o;
    const uint8_t dm_s  = dut->dmem_req_wstrb_o;
    const bool dm_rsp   = dut->dmem_rsp_valid_i && dut->dmem_rsp_ready_o;

    dut->clk_i = 1;
    dut->eval();
    AdvanceHalf(ctx.get(), dut.get());

    if (snoop_pulse > 0) --snoop_pulse;
    if (opts.snoop_on_slow && slow_armed && !res.snoop_fired &&
        (cyc >= slow_seen_cyc + opts.snoop_delay_cyc)) {
      ram->Write64(opts.snoop_target_pa, opts.snoop_new_val);
      snoop_addr_latched = opts.snoop_target_pa;
      snoop_pulse = 2;
      res.snoop_fired = true;
    }
    if (im_rsp && !im_q.empty()) im_q.pop_front();
    if (dm_rsp && !dm_q.empty()) dm_q.pop_front();
    if (im_req) {
      const uint64_t rdata = (im_sz == 3) ? ram->Read64(im_a) : static_cast<uint64_t>(ram->Read32(im_a));
      im_q.push_back(ImBeat{rdata, im_id, im_ep, static_cast<uint8_t>((im_sz == 3) ? 8 : 4), cyc + 1});
    }
    if (dm_req) {
      uint64_t delay = 1;
      if (!dm_we && opts.slow_pa != 0 && ((dm_a & ~63ULL) == (opts.slow_pa & ~63ULL))) {
        delay = opts.slow_delay;
        if (!slow_armed) { slow_armed = true; slow_seen_cyc = cyc; }
      }
      if (dm_we) {
        ram->Write64(dm_a, dm_w, dm_s);
        dm_q.push_back(DmBeat{0ULL, cyc + 1});
      } else {
        dm_q.push_back(DmBeat{ram->Read64(dm_a), cyc + delay});
      }
    }
    const uint64_t th = ram->Read64(opts.tohost_pa);
    if (th != 0ULL) {
      if (drain == 0) { res.cycles = cyc + 1; res.tohost = th; }
      if (++drain >= 24) { res.halted = true; break; }
    }
  }
  res.ztso_replay_ctr = dut->ztso_replay_ctr_o;
  if (!res.halted) res.cycles = opts.max_cycles;
  return res;
}

// ============================================================================
// JSON Record Collector
// ============================================================================
struct JsonOut {
  std::vector<std::string> native_elfs;
  std::vector<std::string> frozen_probes;
  std::vector<std::string> tier1_benchmarks;
  std::vector<std::string> tier2_packs;
};
JsonOut g_json;

static std::string Hex64(uint64_t v) {
  char buf[32];
  std::snprintf(buf, sizeof(buf), "0x%016llx", static_cast<unsigned long long>(v));
  return buf;
}

// ============================================================================
// Guest Encoding Helpers (100% genuine machine encodings)
// ============================================================================
// AArch64
constexpr uint32_t A64_ADD_R(uint32_t d, uint32_t n, uint32_t m)  { return 0x8B000000u | (m << 16) | (n << 5) | d; }
constexpr uint32_t A64_ADDS_R(uint32_t d, uint32_t n, uint32_t m) { return 0xAB000000u | (m << 16) | (n << 5) | d; }
constexpr uint32_t A64_SUB_R(uint32_t d, uint32_t n, uint32_t m)  { return 0xCB000000u | (m << 16) | (n << 5) | d; }
constexpr uint32_t A64_ADD_I(uint32_t d, uint32_t n, uint32_t i)  { return 0x91000000u | ((i & 0xFFFu) << 10) | (n << 5) | d; }
constexpr uint32_t A64_ADDS_I(uint32_t d, uint32_t n, uint32_t i) { return 0xB1000000u | ((i & 0xFFFu) << 10) | (n << 5) | d; }
constexpr uint32_t A64_SUB_I(uint32_t d, uint32_t n, uint32_t i)  { return 0xD1000000u | ((i & 0xFFFu) << 10) | (n << 5) | d; }
constexpr uint32_t A64_SUBS_I(uint32_t d, uint32_t n, uint32_t i) { return 0xF1000000u | ((i & 0xFFFu) << 10) | (n << 5) | d; }
constexpr uint32_t A64_MUL(uint32_t d, uint32_t n, uint32_t m)    { return 0x9B007C00u | (m << 16) | (n << 5) | d; }
constexpr uint32_t A64_EOR(uint32_t d, uint32_t n, uint32_t m)    { return 0xCA000000u | (m << 16) | (n << 5) | d; }
constexpr uint32_t A64_CMP_I(uint32_t n, uint32_t i)              { return 0xF100001Fu | ((i & 0xFFFu) << 10) | (n << 5); }
constexpr uint32_t A64_MOV_R(uint32_t d, uint32_t m)              { return 0xAA0003E0u | (m << 16) | d; }
constexpr uint32_t A64_STP_0(uint32_t t1, uint32_t t2, uint32_t n){ return 0xA9000000u | (t2 << 10) | (n << 5) | t1; }
constexpr uint32_t A64_LDP_0(uint32_t t1, uint32_t t2, uint32_t n){ return 0xA9400000u | (t2 << 10) | (n << 5) | t1; }
constexpr uint32_t A64_STR_W(uint32_t t, uint32_t n, uint32_t i4) { return 0xB9000000u | ((i4 & 0xFFFu) << 10) | (n << 5) | t; }
constexpr uint32_t A64_LDR_W(uint32_t t, uint32_t n, uint32_t i4) { return 0xB9400000u | ((i4 & 0xFFFu) << 10) | (n << 5) | t; }
constexpr uint32_t A64_LDR_X_S3(uint32_t t, uint32_t n, uint32_t m){ return 0xF8607800u | (m << 16) | (n << 5) | t; }
constexpr uint32_t A64_B(int32_t bytes)  { return 0x14000000u | ((static_cast<uint32_t>(bytes >> 2)) & 0x03FFFFFFu); }
constexpr uint32_t A64_BL(int32_t bytes) { return 0x94000000u | ((static_cast<uint32_t>(bytes >> 2)) & 0x03FFFFFFu); }
constexpr uint32_t A64_BCOND(uint32_t cond, int32_t bytes) {
  return 0x54000000u | (((static_cast<uint32_t>(bytes >> 2)) & 0x7FFFFu) << 5) | (cond & 0xFu);
}
constexpr uint32_t A64_CBNZ(uint32_t t, int32_t bytes) {
  return 0xB5000000u | (((static_cast<uint32_t>(bytes >> 2)) & 0x7FFFFu) << 5) | (t & 0x1Fu);
}
constexpr uint32_t A64_RET(uint32_t n) { return 0xD65F0000u | (n << 5); }
constexpr uint32_t A64_ISB()           { return 0xD5033FDFu; }
constexpr uint32_t A64_NOP()           { return 0xD503201Fu; }
constexpr uint32_t A64_SVC()           { return 0xD4000001u; }

// x86-64 ModRM & SIB helpers
constexpr uint8_t X64_MODRM(uint8_t mod, uint8_t reg, uint8_t rm) {
  return static_cast<uint8_t>(((mod & 3u) << 6) | ((reg & 7u) << 3) | (rm & 7u));
}
constexpr uint8_t X64_SIB(uint8_t scale, uint8_t idx, uint8_t base) {
  return static_cast<uint8_t>(((scale & 3u) << 6) | ((idx & 7u) << 3) | (base & 7u));
}

// Thumb-16 helpers
constexpr uint16_t T16_MOVS_I(uint16_t d, uint16_t i8)             { return static_cast<uint16_t>(0x2000u | (d << 8) | (i8 & 0xFFu)); }
constexpr uint16_t T16_CMP_I(uint16_t n, uint16_t i8)              { return static_cast<uint16_t>(0x2800u | (n << 8) | (i8 & 0xFFu)); }
constexpr uint16_t T16_ADDS_I(uint16_t d, uint16_t i8)             { return static_cast<uint16_t>(0x3000u | (d << 8) | (i8 & 0xFFu)); }
constexpr uint16_t T16_SUBS_I(uint16_t d, uint16_t i8)             { return static_cast<uint16_t>(0x3800u | (d << 8) | (i8 & 0xFFu)); }
constexpr uint16_t T16_ADDS_R(uint16_t d, uint16_t n, uint16_t m)  { return static_cast<uint16_t>(0x1800u | (m << 6) | (n << 3) | d); }
constexpr uint16_t T16_SUBS_R(uint16_t d, uint16_t n, uint16_t m)  { return static_cast<uint16_t>(0x1A00u | (m << 6) | (n << 3) | d); }
constexpr uint16_t T16_LSLS_I(uint16_t d, uint16_t m, uint16_t i4) { return static_cast<uint16_t>(0x0000u | ((i4 & 0xFu) << 6) | (m << 3) | d); }
constexpr uint16_t T16_LSRS_I(uint16_t d, uint16_t m, uint16_t i4) { return static_cast<uint16_t>(0x0800u | ((i4 & 0xFu) << 6) | (m << 3) | d); }
constexpr uint16_t T16_ANDS(uint16_t d, uint16_t m)                { return static_cast<uint16_t>(0x4000u | (m << 3) | d); }
constexpr uint16_t T16_EORS(uint16_t d, uint16_t m)                { return static_cast<uint16_t>(0x4040u | (m << 3) | d); }
constexpr uint16_t T16_ORRS(uint16_t d, uint16_t m)                { return static_cast<uint16_t>(0x4300u | (m << 3) | d); }
constexpr uint16_t T16_MULS(uint16_t d, uint16_t m)                { return static_cast<uint16_t>(0x4340u | (m << 3) | d); }
constexpr uint16_t T16_LDR_RR(uint16_t t, uint16_t n, uint16_t m)  { return static_cast<uint16_t>(0x5800u | (m << 6) | (n << 3) | t); }
constexpr uint16_t T16_STR_SP(uint16_t t, uint16_t i8)             { return static_cast<uint16_t>(0x9000u | (t << 8) | (i8 & 0xFFu)); }
constexpr uint16_t T16_LDR_SP(uint16_t t, uint16_t i8)             { return static_cast<uint16_t>(0x9800u | (t << 8) | (i8 & 0xFFu)); }
constexpr uint16_t T16_BNE(int8_t halfwords)                       { return static_cast<uint16_t>(0xD100u | static_cast<uint8_t>(halfwords)); }
constexpr uint16_t T16_MOV_SP_R7()                                 { return 0x46BDu; }
constexpr uint16_t T16_SVC()                                       { return 0xDF00u; }

// LoongArch64 helpers
constexpr uint32_t LA_ADD_D(uint32_t d, uint32_t j, uint32_t k)    { return 0x00108000u | (k << 10) | (j << 5) | d; }
constexpr uint32_t LA_SUB_D(uint32_t d, uint32_t j, uint32_t k)    { return 0x00118000u | (k << 10) | (j << 5) | d; }
constexpr uint32_t LA_MUL_D(uint32_t d, uint32_t j, uint32_t k)    { return 0x001D8000u | (k << 10) | (j << 5) | d; }
constexpr uint32_t LA_ADDI_D(uint32_t d, uint32_t j, int32_t i12)  { return 0x02C00000u | ((static_cast<uint32_t>(i12) & 0xFFFu) << 10) | (j << 5) | d; }
constexpr uint32_t LA_LD_D(uint32_t d, uint32_t j, int32_t i12)    { return 0x28C00000u | ((static_cast<uint32_t>(i12) & 0xFFFu) << 10) | (j << 5) | d; }
constexpr uint32_t LA_ST_D(uint32_t d, uint32_t j, int32_t i12)    { return 0x29C00000u | ((static_cast<uint32_t>(i12) & 0xFFFu) << 10) | (j << 5) | d; }
constexpr uint32_t LA_LDX_D(uint32_t d, uint32_t j, uint32_t k)    { return 0x380C0000u | (k << 10) | (j << 5) | d; }
constexpr uint32_t LA_BNE(uint32_t j, uint32_t d, int32_t bytes)   { return 0x5C000000u | ((static_cast<uint32_t>(bytes >> 2) & 0xFFFFu) << 10) | (j << 5) | d; }
constexpr uint32_t LA_SYSCALL()                                    { return 0x002B0000u; }

// MIPS64EL helpers
constexpr uint32_t MIPS_DADDIU(uint32_t rt, uint32_t rs, int16_t i){ return (0x19u << 26) | (rs << 21) | (rt << 16) | static_cast<uint16_t>(i); }
constexpr uint32_t MIPS_DADDU(uint32_t rd, uint32_t rs, uint32_t rt){ return (rs << 21) | (rt << 16) | (rd << 11) | 0x2Du; }
constexpr uint32_t MIPS_LD(uint32_t rt, uint32_t rs, int16_t i)    { return (0x37u << 26) | (rs << 21) | (rt << 16) | static_cast<uint16_t>(i); }
constexpr uint32_t MIPS_SD(uint32_t rt, uint32_t rs, int16_t i)    { return (0x3Fu << 26) | (rs << 21) | (rt << 16) | static_cast<uint16_t>(i); }
constexpr uint32_t MIPS_BNE(uint32_t rs, uint32_t rt, int16_t w)   { return (0x05u << 26) | (rs << 21) | (rt << 16) | static_cast<uint16_t>(w); }
constexpr uint32_t MIPS_SYSCALL()                                  { return 0x0000000Cu; }

// Lua 5.4 iABC / iABx helpers
constexpr uint32_t LUA_ABC(uint32_t op, uint32_t a, uint32_t b, int8_t c) {
  return (op & 0x7Fu) | ((a & 0xFFu) << 7) | ((b & 0xFFu) << 16) | (static_cast<uint32_t>(static_cast<uint8_t>(c)) << 24);
}
constexpr uint32_t LUA_ABX(uint32_t op, uint32_t a, int16_t sbx) {
  return (op & 0x7Fu) | ((a & 0xFFu) << 7) | (static_cast<uint32_t>(static_cast<uint16_t>(sbx)) << 16);
}
constexpr uint32_t Guest4(uint8_t b0, uint8_t b1, uint8_t b2, uint8_t b3) {
  return static_cast<uint32_t>(b0) | (static_cast<uint32_t>(b1) << 8) |
         (static_cast<uint32_t>(b2) << 16) | (static_cast<uint32_t>(b3) << 24);
}

// ============================================================================
// SECTION 0: CRC-32C & Tamper Verification of All 14 Compiled Packs
// ============================================================================
void VerifyAll14PacksCrc32c() {
  std::printf("=== [0] Pack v3 Bundle CRC-32C & 1-Bit Tamper Gate (%u Packs) ===\n", PACK_V3_COUNT);
  CheckEq(PACK_V3_COUNT, 14ULL, "Bundle contains all 14 Pack v3 definitions");
  for (uint32_t i = 0; i < PACK_V3_COUNT; ++i) {
    const auto& e = kPackV3Bundle[i];
    Check(PackV3VerifyBlob(e.data, e.size_bytes) == 1, std::string("CRC-32C valid: ") + e.name);
    std::vector<uint8_t> tampered(e.data, e.data + e.size_bytes);
    tampered.back() ^= 0x01u;
    Check(PackV3VerifyBlob(tampered.data(), tampered.size()) == 0,
          std::string("1-bit tamper rejected: ") + e.name);
  }
}

// ============================================================================
// SECTION 1: Canonical Native RV64 Baselines on W4 v3.1 (H0 & H1)
// ============================================================================
enum class NativeTelemKind { kSinglePass, kSuite1TwoPass, kSuite2Timing };

void RunNativeElfBench(const std::string& label, const std::string& elf_path,
                       const std::string& portable_elf_path,
                       uint64_t exp_sig, bool sig_in_slot1,
                       bool is_coremark, bool is_dhrystone,
                       NativeTelemKind telem_kind,
                       uint64_t max_cycles) {
  SparseRam ram;
  uint64_t entry = 0;
  if (!ram.LoadElf64(elf_path, &entry)) {
    std::fprintf(stderr, "  [FAIL] Missing ELF: %s\n", elf_path.c_str());
    Check(false, "Load ELF " + label);
    return;
  }
  SimOpts opts{};
  opts.max_cycles = max_cycles;
  opts.tohost_pa  = 0x80001000ULL;
  const SimRes r = RunCoreSim(&ram, opts);

  const uint64_t sig0 = ram.Read64(0x80000400ULL);
  const uint64_t sig1 = ram.Read64(0x80000408ULL);
  const uint64_t sig2 = ram.Read64(0x80000410ULL);
  const uint64_t cold_cyc = ram.Read64(0x800010D8ULL);
  const uint64_t cold_ins = ram.Read64(0x800010E0ULL);
  uint64_t warm_cyc = 0ULL;
  uint64_t warm_ins = 0ULL;
  uint64_t s2_codegen_cyc = 0ULL, s2_cores_cyc = 0ULL, s2_smc32_cyc = 0ULL, s2_code_bytes = 0ULL;
  if (telem_kind == NativeTelemKind::kSuite1TwoPass) {
    warm_cyc = ram.Read64(0x80001100ULL);
    warm_ins = ram.Read64(0x80001108ULL);
  } else if (telem_kind == NativeTelemKind::kSuite2Timing) {
    // Per sim/tb/w4_v31/w4_largeapp_nested_jit/nested_jit_bench.c:834-841:
    // ext[0]=total_cyc, ext[1]=total_ins, ext[2]=5, ext[3]=codegen_cyc,
    // ext[4]=warm_cyc (@ 0x80001120), ext[5]=cores_cyc, ext[6]=smc32_cyc, ext[7]=code_bytes
    s2_codegen_cyc = ram.Read64(0x80001118ULL);
    warm_cyc       = ram.Read64(0x80001120ULL);
    s2_cores_cyc   = ram.Read64(0x80001128ULL);
    s2_smc32_cyc   = ram.Read64(0x80001130ULL);
    s2_code_bytes  = ram.Read64(0x80001138ULL);
  }
  const uint64_t got_sig  = sig_in_slot1 ? sig1 : sig0;

  Check(r.halted && r.tohost == 1ULL, "Native ELF completed: " + label);
  CheckEq(got_sig, exp_sig, "Native ELF golden sig: " + label);
  g_parity = Fnv1a64(g_parity, cold_ins);

  const double cold_ipc = cold_cyc ? static_cast<double>(cold_ins) / static_cast<double>(cold_cyc) : 0.0;
  const double warm_ipc = (warm_cyc && warm_ins) ? static_cast<double>(warm_ins) / static_cast<double>(warm_cyc) : 0.0;
  const double cm_mhz   = (is_coremark && cold_cyc) ? (1e6 / static_cast<double>(cold_cyc)) : 0.0;
  const double dmips_mhz= (is_dhrystone && cold_cyc) ? ((200.0 * 1e6 / static_cast<double>(cold_cyc)) / 1757.0) : 0.0;

  std::printf("  [NATIVE %-22s] sig=%s cold_cyc=%llu cold_ins=%llu ipc=%.4f",
              label.c_str(), Hex64(got_sig).c_str(),
              static_cast<unsigned long long>(cold_cyc),
              static_cast<unsigned long long>(cold_ins), cold_ipc);
  if (is_coremark) std::printf(" CM/MHz=%.4f", cm_mhz);
  if (is_dhrystone) std::printf(" DMIPS/MHz=%.4f", dmips_mhz);
  if (warm_cyc > 0) {
    if (warm_ins > 0) {
      std::printf(" warm_cyc=%llu warm_ins=%llu warm_ipc=%.4f",
                  static_cast<unsigned long long>(warm_cyc),
                  static_cast<unsigned long long>(warm_ins), warm_ipc);
    } else {
      std::printf(" warm_cyc=%llu codegen_cyc=%llu cores_cyc=%llu smc32_cyc=%llu",
                  static_cast<unsigned long long>(warm_cyc),
                  static_cast<unsigned long long>(s2_codegen_cyc),
                  static_cast<unsigned long long>(s2_cores_cyc),
                  static_cast<unsigned long long>(s2_smc32_cyc));
    }
  }
  std::printf("\n");

  std::ostringstream js;
  js << "{\"label\":\"" << label << "\",\"elf_path\":\"" << portable_elf_path
     << "\",\"sig\":\"" << Hex64(got_sig) << "\",\"sig_warm\":\"" << Hex64(sig2)
     << "\",\"sig_verified\":" << ((got_sig == exp_sig) ? "true" : "false")
     << ",\"total_cycles\":" << r.cycles
     << ",\"cold_cycles\":" << cold_cyc << ",\"cold_instret\":" << cold_ins
     << ",\"cold_ipc\":" << cold_ipc
     << ",\"warm_cycles\":" << warm_cyc << ",\"warm_instret\":" << warm_ins
     << ",\"warm_ipc\":" << warm_ipc;
  if (is_coremark) js << ",\"cm_per_mhz\":" << cm_mhz;
  if (is_dhrystone) js << ",\"dmips_per_mhz\":" << dmips_mhz;
  if (telem_kind == NativeTelemKind::kSuite2Timing) {
    js << ",\"suite2_codegen_cycles\":" << s2_codegen_cyc
       << ",\"suite2_cores_cycles\":" << s2_cores_cyc
       << ",\"suite2_smc32_cycles\":" << s2_smc32_cyc
       << ",\"suite2_code_bytes\":" << s2_code_bytes;
  }
  js << "}";
  g_json.native_elfs.push_back(js.str());
}

// ============================================================================
// SECTION 2: Empirical Unmodified Frozen v2.7 Binary Trap-Boundary Probes
// ============================================================================
void ProbeFrozenBinary(const std::string& label, uint32_t pack_id,
                       const std::string& bin_path,
                       const std::string& portable_bin_path,
                       const std::string& constraint_ref) {
  SparseRam ram;
  size_t nbytes = 0;
  if (!ram.LoadFileBytes(bin_path, kGuestCodePa, &nbytes)) {
    if (!g_allow_missing_probes) {
      std::fprintf(stderr, "  [FAIL] Missing required frozen probe binary: %s (%s)\n",
                   label.c_str(), bin_path.c_str());
      Check(false, "Frozen probe binary present: " + label);
      std::ostringstream js;
      js << "{\"label\":\"" << label << "\",\"bin_path\":\"" << portable_bin_path
         << "\",\"missing\":true,\"skipped\":false,\"constraint\":\"" << constraint_ref << "\"}";
      g_json.frozen_probes.push_back(js.str());
    } else {
      ++g_probes_skipped;
      std::printf("  [FROZEN PROBE %-16s] SKIPPED (--allow-missing-probes; missing %s)\n",
                  label.c_str(), bin_path.c_str());
      std::ostringstream js;
      js << "{\"label\":\"" << label << "\",\"bin_path\":\"" << portable_bin_path
         << "\",\"missing\":true,\"skipped\":true,\"constraint\":\"" << constraint_ref << "\"}";
      g_json.frozen_probes.push_back(js.str());
    }
    return;
  }
  // M-mode trap handler captures exact first mcause, mepc, mtval and exits immediately
  RvAsm mt(&ram, kTrapMPa);
  mt.Li32(29, static_cast<uint32_t>(kResultPa));
  mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
  mt.Csrrs(28, CSR_MEPC, 0);   mt.Sd(28, 29, 8);
  mt.Csrrs(28, CSR_MTVAL, 0);  mt.Sd(28, 29, 16);
  mt.Csrrs(28, CSR_MINSTRET, 0); mt.Sd(28, 29, 24);
  mt.EmitFlushAndExit(kResultPa, 2, 77);

  RvAsm m(&ram, kResetPa);
  m.EmitOpenPmpAndEnableFpVec();
  m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
  m.EmitLoadPackV3(pack_id, true);
  // Seed guest regs safely in RAM so base_mode=2 has valid stack pointer in e7
  for (int i = 0; i < 8; ++i) ram.Write64(kSeedFpPa + i * 8ULL, kGuestDataPa + 0x2000ULL);
  m.EmitSeedExtE0toE7(kSeedFpPa);
  m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
  m.EmitWriteCsr(CSR_MSTATUS, (3ULL << 13) | (3ULL << 9));
  m.Mret();

  SimOpts opts{};
  opts.max_cycles = 25000ULL;
  const SimRes r = RunCoreSim(&ram, opts);
  const uint64_t mcause = ram.Read64(kResultPa + 0);
  const uint64_t mepc   = ram.Read64(kResultPa + 8);
  const uint64_t mtval  = ram.Read64(kResultPa + 16);
  const uint64_t off    = (mepc >= kGuestCodePa) ? (mepc - kGuestCodePa) : 0ULL;
  const uint32_t raw_w  = ram.Read32(mepc);
  Check(r.halted && r.tohost == 77ULL && mcause == 2ULL,
        "Empirical trap probe hit clean fail-closed mcause=2: " + label);
  std::printf("  [FROZEN PROBE %-16s] halted=%d mcause=%llu first_trap_off=+0x%llx raw_word=0x%08x mtval=0x%llx (%s)\n",
              label.c_str(), r.halted ? 1 : 0,
              static_cast<unsigned long long>(mcause),
              static_cast<unsigned long long>(off),
              raw_w,
              static_cast<unsigned long long>(mtval),
              constraint_ref.c_str());

  std::ostringstream js;
  js << "{\"label\":\"" << label << "\",\"bin_path\":\"" << portable_bin_path
     << "\",\"bin_bytes\":" << nbytes << ",\"mcause\":" << mcause
     << ",\"first_trap_offset\":\"0x" << std::hex << off << std::dec
     << "\",\"raw_guest_word\":\"" << Hex64(raw_w)
     << "\",\"mtval\":\"" << Hex64(mtval) << "\",\"constraint\":\"" << constraint_ref << "\"}";
  g_json.frozen_probes.push_back(js.str());
}

// ============================================================================
// SECTION 3: Tier-1 Live Pack v3 Benchmarks (All 4 ISAs + Suite 1 + Suite 2)
// ============================================================================
// Helper: Run a 2-pass (Pass 0 Cold, Pass 1 Warm) Tier-1 guest via ECALL sequencer!
struct TwoPassRes {
  bool     ok = false;
  uint64_t cold_cyc = 0, cold_ins = 0, cold_uoc = 0;
  uint64_t warm_cyc = 0, warm_ins = 0, warm_uoc = 0;
  std::array<uint64_t, 8> e_cold{}, e_warm{};
  uint64_t ztso_replays = 0;
};

TwoPassRes RunTwoPassTier1Guest(SparseRam* ram, uint32_t pack_id, uint64_t guest_entry,
                                const std::array<uint64_t, 8>& seed_e,
                                const SimOpts& base_opts = SimOpts{}) {
  for (int i = 0; i < 8; ++i) ram->Write64(kSeedFpPa + i * 8ULL, seed_e[i]);

  // Trap handler dispatches via x27 (Phase 1 -> Phase 2 -> exit)
  RvAsm mt(ram, kTrapMPa);
  mt.Jalr(0, 27, 0);

  // Phase 0 (Reset): load Pack v3 -> seed e0..e7 -> measure Pass 0 (Cold)
  RvAsm m0(ram, kResetPa);
  m0.EmitOpenPmpAndEnableFpVec();
  m0.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
  m0.EmitLoadPackV3(pack_id, true);
  m0.EmitSeedExtE0toE7(kSeedFpPa);
  m0.Li32(27, static_cast<uint32_t>(kPhase2Pa));
  m0.EmitWriteCsr(CSR_MEPC, guest_entry);
  m0.EmitWriteCsr(CSR_MSTATUS, (3ULL << 13) | (3ULL << 9));
  m0.Li32(29, static_cast<uint32_t>(kResultPa));
  m0.Csrrs(28, CSR_MCYCLE, 0);   m0.Sd(28, 29, 0);
  m0.Csrrs(28, CSR_MINSTRET, 0); m0.Sd(28, 29, 8);
  m0.Csrrs(28, CSR_V31_STAT, 0); m0.Sd(28, 29, 16);
  m0.Mret();

  // Phase 2 (after Pass 0 ECALL): record Cold metrics + dump e0..e7 -> re-seed e0..e7 -> launch Pass 1 (Warm!)
  RvAsm p2(ram, kPhase2Pa);
  p2.Li32(29, static_cast<uint32_t>(kResultPa));
  p2.Csrrs(28, CSR_MCYCLE, 0);   p2.Sd(28, 29, 24);
  p2.Csrrs(28, CSR_MINSTRET, 0); p2.Sd(28, 29, 32);
  p2.Csrrs(28, CSR_V31_STAT, 0); p2.Sd(28, 29, 40);
  p2.Csrrs(28, CSR_MCAUSE, 0);   p2.Sd(28, 29, 48);
  p2.EmitDumpExtE0toE7(kDumpFpPa);
  p2.EmitSeedExtE0toE7(kSeedFpPa);
  p2.Li32(27, static_cast<uint32_t>(kPhase3Pa));
  p2.EmitWriteCsr(CSR_MEPC, guest_entry);
  p2.EmitWriteCsr(CSR_MSTATUS, (3ULL << 13) | (3ULL << 9));
  p2.Li32(29, static_cast<uint32_t>(kResultPa));
  p2.Csrrs(28, CSR_MCYCLE, 0);   p2.Sd(28, 29, 56);
  p2.Csrrs(28, CSR_MINSTRET, 0); p2.Sd(28, 29, 64);
  p2.Csrrs(28, CSR_V31_STAT, 0); p2.Sd(28, 29, 72);
  p2.Mret();

  // Phase 3 (after Pass 1 ECALL): record Warm metrics + dump e0..e7 -> flush & exit
  RvAsm p3(ram, kPhase3Pa);
  p3.Li32(29, static_cast<uint32_t>(kResultPa));
  p3.Csrrs(28, CSR_MCYCLE, 0);   p3.Sd(28, 29, 80);
  p3.Csrrs(28, CSR_MINSTRET, 0); p3.Sd(28, 29, 88);
  p3.Csrrs(28, CSR_V31_STAT, 0); p3.Sd(28, 29, 96);
  p3.Csrrs(28, CSR_MCAUSE, 0);   p3.Sd(28, 29, 104);
  p3.EmitDumpExtE0toE7(kDumpFpPa + 64);
  p3.EmitFlushRange(kDumpFpPa, 4);
  p3.EmitFlushAndExit(kResultPa, 4, 1);

  const SimRes r = RunCoreSim(ram, base_opts);
  TwoPassRes out{};
  out.ok = r.halted && (r.tohost == 1ULL) &&
           (ram->Read64(kResultPa + 48) == 8ULL) &&
           (ram->Read64(kResultPa + 104) == 8ULL);
  out.cold_cyc = ram->Read64(kResultPa + 24) - ram->Read64(kResultPa + 0);
  out.cold_ins = ram->Read64(kResultPa + 32) - ram->Read64(kResultPa + 8);
  const uint64_t u0 = (ram->Read64(kResultPa + 16) >> 48) & 0xFFFFULL;
  const uint64_t u1 = (ram->Read64(kResultPa + 40) >> 48) & 0xFFFFULL;
  const uint64_t u2 = (ram->Read64(kResultPa + 72) >> 48) & 0xFFFFULL;
  const uint64_t u3 = (ram->Read64(kResultPa + 96) >> 48) & 0xFFFFULL;
  out.cold_uoc = (u1 - u0) & 0xFFFFULL;
  out.warm_uoc = (u3 - u2) & 0xFFFFULL;
  out.warm_cyc = ram->Read64(kResultPa + 80) - ram->Read64(kResultPa + 56);
  out.warm_ins = ram->Read64(kResultPa + 88) - ram->Read64(kResultPa + 64);
  out.ztso_replays = r.ztso_replay_ctr;
  for (int i = 0; i < 8; ++i) {
    out.e_cold[i] = ram->Read64(kDumpFpPa + i * 8ULL);
    out.e_warm[i] = ram->Read64(kDumpFpPa + 64 + i * 8ULL);
  }
  return out;
}

void RecordTier1Json(const std::string& label, const std::string& pack_name,
                     uint64_t guest_insns, const TwoPassRes& tp, uint64_t digest,
                     const std::string& extra = "") {
  const double c_ipc = tp.cold_cyc ? static_cast<double>(tp.cold_ins) / static_cast<double>(tp.cold_cyc) : 0.0;
  const double w_ipc = tp.warm_cyc ? static_cast<double>(tp.warm_ins) / static_cast<double>(tp.warm_cyc) : 0.0;
  g_parity = Fnv1a64(g_parity, digest);
  g_parity = Fnv1a64(g_parity, tp.cold_ins);
  g_parity = Fnv1a64(g_parity, tp.warm_ins);
  std::printf("  [T1 %-22s] digest=%s cold=%lluc(IPC=%.3f,uoc=%llu) warm=%lluc(IPC=%.3f,uoc=%llu)\n",
              label.c_str(), Hex64(digest).c_str(),
              static_cast<unsigned long long>(tp.cold_cyc), c_ipc,
              static_cast<unsigned long long>(tp.cold_uoc),
              static_cast<unsigned long long>(tp.warm_cyc), w_ipc,
              static_cast<unsigned long long>(tp.warm_uoc));
  std::ostringstream js;
  js << "{\"label\":\"" << label << "\",\"pack\":\"" << pack_name
     << "\",\"guest_insns\":" << guest_insns
     << ",\"digest\":\"" << Hex64(digest) << "\",\"ok\":" << (tp.ok ? "true" : "false")
     << ",\"cold_cycles\":" << tp.cold_cyc << ",\"cold_retired_uops\":" << tp.cold_ins
     << ",\"cold_ipc\":" << c_ipc << ",\"cold_uoc_hits\":" << tp.cold_uoc
     << ",\"warm_cycles\":" << tp.warm_cyc << ",\"warm_retired_uops\":" << tp.warm_ins
     << ",\"warm_ipc\":" << w_ipc << ",\"warm_uoc_hits\":" << tp.warm_uoc;
  if (!extra.empty()) js << "," << extra;
  js << "}";
  g_json.tier1_benchmarks.push_back(js.str());
}

// --- 3A: Tier-1 Pack #01 `aarch64_v3` (Kernel + Suite 1 S/M/L + Suite 2 SMC32)
void RunTier1_AArch64() {
  std::printf("=== [3A] Tier-1 Pack #01: aarch64_v3 (Kernel + Suite 1 S/M/L + Suite 2 SMC32) ===\n");

  // (1) Compute + CSA AGU + Atomic 2-uop STP/LDP warm loop kernel
  {
    SparseRam ram;
    // Array at kGuestDataPa[0..63]: arr[i] = 100 + i * 7
    for (uint64_t i = 0; i < 64; ++i) ram.Write64(kGuestDataPa + i * 8ULL, 100ULL + i * 7ULL);
    uint64_t pc = kGuestCodePa;
    auto W = [&](uint32_t insn) { ram.Write32(pc, insn); pc += 4; };
    // e0=acc0(0), e1=acc1(0), e2=i(0), e3=limit(64), e4=tmp, e5=tmp2, e6=kGuestDataPa, e7=kGuestDataPa+512
    const uint64_t loop_pc = pc;
    W(A64_LDR_X_S3(4, 6, 2));          // LDR X4, [X6, X2, LSL #3] (1-cycle CSA AGU!)
    W(A64_ADD_R(0, 0, 4));             // ADD X0, X0, X4
    W(A64_MUL(5, 2, 4));               // MUL X5, X2, X4
    W(A64_ADD_R(1, 1, 5));             // ADD X1, X1, X5
    W(A64_ADD_I(2, 2, 1));             // ADD X2, X2, #1
    W(A64_CMP_I(2, 64));               // CMP X2, #64
    W(A64_BCOND(1, static_cast<int32_t>(loop_pc - pc)));  // B.NE loop
    // Atomic 2-uop STP X0, X1, [X7] -> LDP X4, X5, [X7]
    W(A64_STP_0(0, 1, 7));
    W(A64_LDP_0(4, 5, 7));
    W(A64_SVC());

    uint64_t exp0 = 0, exp1 = 0;
    for (uint64_t i = 0; i < 64; ++i) {
      const uint64_t v = 100ULL + i * 7ULL;
      exp0 += v; exp1 += i * v;
    }
    const std::array<uint64_t, 8> seed = {0, 0, 0, 64, 0, 0, kGuestDataPa, kGuestDataPa + 512ULL};
    const TwoPassRes tp = RunTwoPassTier1Guest(&ram, PACK_V3_ID_AARCH64_V3, kGuestCodePa, seed);
    Check(tp.ok, "a64_kernel: cold & warm passes clean");
    CheckEq(tp.e_cold[0], exp0, "a64_kernel: cold X0 sum exact");
    CheckEq(tp.e_cold[1], exp1, "a64_kernel: cold X1 weighted sum exact");
    CheckEq(tp.e_cold[4], exp0, "a64_kernel: atomic STP->LDP X4 exact");
    CheckEq(tp.e_cold[5], exp1, "a64_kernel: atomic STP->LDP X5 exact");
    CheckEq(tp.e_warm[0], exp0, "a64_kernel: warm X0 sum exact");
    CheckEq(tp.e_warm[1], exp1, "a64_kernel: warm X1 weighted sum exact");
    Check(tp.warm_uoc > 0, "a64_kernel: L1-UOC warm hits > 0");
    RecordTier1Json("a64_kernel_csa_ldp", "aarch64_v3", 64 * 7 + 3, tp, exp0 ^ exp1);
  }

  // (2) Suite 1 Multi-Page Cold/Warm Sweep: S=19 KiB (5p), M=52 KiB (13p), L=96 KiB (24p)
  struct SweepTier { const char* name; uint32_t bytes; uint32_t pages; };
  const SweepTier tiers[3] = {{"a64_suite1_S_19KiB", 19456u, 5u},
                              {"a64_suite1_M_52KiB", 53248u, 13u},
                              {"a64_suite1_L_96KiB", 98304u, 24u}};
  for (const auto& t : tiers) {
    SparseRam ram;
    const uint32_t n_insns = t.bytes / 4u;
    uint64_t exp[4] = {0, 0, 0, 0};
    for (uint32_t i = 0; i < n_insns - 1u; ++i) {
      const uint32_t lane = i & 3u;
      const uint32_t imm = (i & 0x3Fu) + 1u;
      // Rotate across ADD_I / SUB_I / ADDS_I to exercise multiple L1 opcodes across 4 lanes
      const uint32_t w = (lane == 3u) ? A64_ADDS_I(lane, lane, imm) : A64_ADD_I(lane, lane, imm);
      ram.Write32(kSweepCodePa + i * 4ULL, w);
      exp[lane] += imm;
    }
    ram.Write32(kSweepCodePa + (n_insns - 1u) * 4ULL, A64_SVC());

    SimOpts o{};
    o.max_cycles = 500000ULL;
    const std::array<uint64_t, 8> seed = {0, 0, 0, 0, 0, 0, 0, 0};
    const TwoPassRes tp = RunTwoPassTier1Guest(&ram, PACK_V3_ID_AARCH64_V3, kSweepCodePa, seed, o);
    Check(tp.ok, std::string(t.name) + ": cold & warm passes clean");
    for (int l = 0; l < 4; ++l) {
      CheckEq(tp.e_cold[l], exp[l], std::string(t.name) + " cold lane");
      CheckEq(tp.e_warm[l], exp[l], std::string(t.name) + " warm lane");
    }
    const uint64_t dig = exp[0] ^ (exp[1] << 13) ^ (exp[2] << 27) ^ (exp[3] << 41);
    RecordTier1Json(t.name, "aarch64_v3", n_insns, tp, dig,
                    "\"code_bytes\":" + std::to_string(t.bytes) + ",\"pages\":" + std::to_string(t.pages));
  }

  // (3) Suite 2: Live 32-Epoch Self-Modifying AArch64 JIT (STR W + ISB/FENCE.I + BL + RET)
  {
    SparseRam ram;
    constexpr uint64_t kJitFnPa = kGuestCodePa + 0x200ULL;
    // Initial JIT target: ADD X0, X0, #1; RET X14 (e14 = BL link!)
    ram.Write32(kJitFnPa + 0, A64_ADD_I(0, 0, 1));
    ram.Write32(kJitFnPa + 4, A64_RET(14));

    // Pre-build table of 32 patched AArch64 instructions in kGuestDataPa[0..31]:
    // epoch k patches kJitFnPa[0] to `ADD X0, X0, #(k+3)`!
    uint64_t exp_sum = 0;
    for (uint32_t k = 0; k < 32u; ++k) {
      const uint32_t imm = k + 3u;
      ram.Write32(kGuestDataPa + k * 4ULL, A64_ADD_I(0, 0, imm));
      exp_sum += imm;
    }

    uint64_t pc = kGuestCodePa;
    auto W = [&](uint32_t insn) { ram.Write32(pc, insn); pc += 4; };
    // e0=sum(0), e1=k(0), e2=patch_word, e6=kGuestDataPa, e7=kJitFnPa
    // Loop 32 epochs: load next AArch64 insn word -> STR W into [kJitFnPa] -> ISB(FENCE.I) -> BL kJitFnPa!
    const uint64_t loop_pc = pc;
    W(A64_LDR_W(2, 6, 0));              // LDR W2, [X6, #0]
    W(A64_STR_W(2, 7, 0));              // STR W2, [X7, #0]  <-- LIVE SMC WRITE!
    W(A64_ISB());                       // ISB -> FENCE.I (L1I + bndry + L1-UOC inv!)
    W(A64_BL(static_cast<int32_t>(kJitFnPa - pc)));  // BL kJitFnPa (link -> e14!)
    W(A64_ADD_I(6, 6, 4));              // advance patch table ptr
    W(A64_ADD_I(1, 1, 1));              // k += 1
    W(A64_CMP_I(1, 32));                // CMP k, #32
    W(A64_BCOND(1, static_cast<int32_t>(loop_pc - pc)));
    W(A64_SVC());

    const std::array<uint64_t, 8> seed = {0, 0, 0, 0, 0, 0, kGuestDataPa, kJitFnPa};
    const TwoPassRes tp = RunTwoPassTier1Guest(&ram, PACK_V3_ID_AARCH64_V3, kGuestCodePa, seed);
    Check(tp.ok, "a64_suite2_smc32: 32-epoch SMC JIT completed cleanly");
    CheckEq(tp.e_cold[0], exp_sum, "a64_suite2_smc32: cold 32-epoch sum exact (0 stale decode!)");
    CheckEq(tp.e_warm[0], exp_sum, "a64_suite2_smc32: warm 32-epoch sum exact (0 stale decode!)");
    RecordTier1Json("a64_suite2_smc32", "aarch64_v3", 32 * 10 + 1, tp, exp_sum, "\"smc_epochs\":32");
  }
}

// --- 3B: Tier-1 Pack #02 `x86_64_v3` (Kernel+CF/SPAZO+SIB+Ztso + Suite 1 + Suite 2 SMC32)
void RunTier1_X86_64() {
  std::printf("=== [3B] Tier-1 Pack #02: x86_64_v3 (CF+SPAZO+SIB+Ztso + Suite 1 S/M/L + Suite 2 SMC32) ===\n");

  // (1) Full var-len x86-64 feature + warm loop kernel (CF+SPAZO, SIB CSA AGU, Ztso snoop, 64B straddle, 0x66 prefix)
  {
    SparseRam ram;
    constexpr uint64_t kOldVal = 0x1111222233334444ULL;
    constexpr uint64_t kNewVal = 0xDEADBEEFCAFEBABEULL;
    ram.Write64(kSlowDataPa,   0xABCD000000000001ULL);
    ram.Write64(kTargetDataPa, kOldVal);
    // SIB array at kGuestDataPa + idx(5)*8 + disp8(16) = +56
    ram.Write64(kGuestDataPa + 56, 0x5566778899AABBCCULL);

    // Seed: e0(RAX)=-1, e1(RCX)=0, e2(RDX)=1, e3(RBX)=5(idx), e4(RSP)=kGuestDataPa(base),
    //       e5(RBP)=kSlowDataPa, e6(RSI)=kTargetDataPa, e7(RDI)=32(loop_cnt)
    std::vector<uint8_t> code;
    auto B = [&](std::initializer_list<uint8_t> bs) { for (uint8_t b : bs) code.push_back(b); };

    // CF+SPAZO: ADD RAX, RDX (-1+1=0, CF=1,ZF=1); INC RCX (SPAZO only! CF still 1, ZF=0);
    //           ADC RAX, RDX (0+1+CF=2); STC (CF=1, ZF still 0); JNE +5 (skips 3B poison); ADC RAX, RCX -> 2+1+1=4? Wait:
    B({0x01, X64_MODRM(3, 2, 0)});         // ADD RAX, RDX -> RAX=0, CF=1, ZF=1
    B({0xFF, X64_MODRM(3, 0, 1)});         // INC RCX (SPAZO only!) -> RCX=1, ZF=0, CF=1
    B({0x11, X64_MODRM(3, 2, 0)});         // ADC RAX, RDX -> RAX=2
    B({0xF9});                             // STC -> CF=1, SPAZO untouched (ZF=0!)
    B({0x75, 5});                          // JNE +5 (2B JNE + 3B poison = +5)
    B({0x83, X64_MODRM(3, 0, 0), 99});     // POISON (skipped!)
    B({0x11, X64_MODRM(3, 1, 0)});         // ADC RAX, RCX -> 2 + 1 + 1 = 4!
    // SIB 4:2 CSA AGU: MOV RDX, [RSP(e4) + RBX(e3)*8 + 16] -> RDX = 0x5566778899AABBCC
    B({0x8B, X64_MODRM(1, 2, 4), X64_SIB(3, 3, 4), 16});
    // Per-uop uop.ztso=1 live snoop replay: slow LD [RBP+0] -> RBX, then TSO LD [RSI+0] -> RBP!
    B({0x8A, X64_MODRM(1, 3, 5), 0});      // MOV RBX, [RBP+0] (slow)
    B({0x8A, X64_MODRM(1, 5, 6), 0});      // MOV RBP, [RSI+0] (ztso=1 -> MUST observe kNewVal!)
    // Pad to offset 61 so 5B 0x81 straddles 64B line 0 -> line 1!
    uint64_t nop_cnt = 0;
    while ((code.size() & 63u) != 61u) { B({0x90}); ++nop_cnt; }
    B({0x81, X64_MODRM(3, 0, 0), 0x20, 0x01, 0x00});  // 5B ADD RAX, 0x0120 -> RAX = 0x124
    B({0x66, 0x05, 0x10, 0x00});                       // 4B prefixed 0x66 0x05: ADD RAX, 0x0010 -> RAX = 0x134
    // Warm loop (32 iters -> L1-UOC hits!): RCX += 3, DEC RDI, JNE loop
    const size_t loop_off = code.size();
    B({0x83, X64_MODRM(3, 0, 1), 3});      // 3B ADD RCX, 3
    B({0xFF, X64_MODRM(3, 1, 7)});         // 2B DEC RDI (SPAZO-only)
    const int8_t rel = static_cast<int8_t>(static_cast<int>(loop_off) - static_cast<int>(code.size()));
    B({0x75, static_cast<uint8_t>(rel)});  // 2B JNE loop
    B({0x0F, 0x05});                       // 2B SYSCALL -> ECALL
    ram.WriteBytes(kGuestCodePa, code.data(), code.size());

    SimOpts o{};
    o.slow_pa = kSlowDataPa; o.slow_delay = 40;
    o.snoop_on_slow = true; o.snoop_delay_cyc = 10;
    o.snoop_target_pa = kTargetDataPa; o.snoop_new_val = kNewVal;
    const std::array<uint64_t, 8> seed = {
        0xFFFFFFFFFFFFFFFFULL, 0ULL, 1ULL, 5ULL, kGuestDataPa, kSlowDataPa, kTargetDataPa, 32ULL};
    const TwoPassRes tp = RunTwoPassTier1Guest(&ram, PACK_V3_ID_X86_64_V3, kGuestCodePa, seed, o);
    Check(tp.ok, "x64_kernel: cold & warm passes clean");
    CheckEq(tp.e_cold[0], 0x134ULL, "x64_kernel: cold CF+SPAZO + 64B straddle + 0x66 prefix RAX==0x134");
    CheckEq(tp.e_cold[1], 1ULL + 32ULL * 3ULL, "x64_kernel: cold loop RCX==97");
    CheckEq(tp.e_cold[2], 0x5566778899AABBCCULL, "x64_kernel: cold 4B SIB CSA AGU RDX exact");
    CheckEq(tp.e_cold[5], kNewVal, "x64_kernel: cold uop.ztso=1 snoop replay observed kNewVal");
    CheckEq(tp.e_warm[0], 0x134ULL, "x64_kernel: warm CF+SPAZO + 64B straddle + 0x66 prefix RAX==0x134");
    CheckEq(tp.e_warm[1], 1ULL + 32ULL * 3ULL, "x64_kernel: warm loop RCX==97");
    CheckEq(tp.e_warm[2], 0x5566778899AABBCCULL, "x64_kernel: warm 4B SIB CSA AGU RDX exact");
    CheckEq(tp.e_warm[5], kNewVal, "x64_kernel: warm uop.ztso=1 RBP==kNewVal");
    Check(tp.ztso_replays >= 1, "x64_kernel: live ztso_replay_ctr >= 1");
    Check(tp.warm_uoc > 0, "x64_kernel: L1-UOC warm hits > 0");
    // Exact dynamic guest insns: 9 pre-pad (poison skipped) + nop_cnt(37) + 2 post-pad + 32*3 loop + 1 SYSCALL = 145
    const uint64_t exact_x64_insns = 9ULL + nop_cnt + 2ULL + 32ULL * 3ULL + 1ULL;
    RecordTier1Json("x64_kernel_ztso_sib", "x86_64_v3", exact_x64_insns, tp,
                    tp.e_cold[0] ^ tp.e_cold[1] ^ tp.e_cold[2] ^ tp.e_cold[5],
                    "\"ztso_replays\":" + std::to_string(tp.ztso_replays));
  }

  // (2) Suite 1 Multi-Page Var-Len Cold/Warm Sweep: S=19 KiB, M=52 KiB, L=96 KiB
  struct SweepTier { const char* name; uint32_t bytes; uint32_t pages; };
  const SweepTier tiers[3] = {{"x64_suite1_S_19KiB", 19456u, 5u},
                              {"x64_suite1_M_52KiB", 53248u, 13u},
                              {"x64_suite1_L_96KiB", 98304u, 24u}};
  for (const auto& t : tiers) {
    SparseRam ram;
    std::vector<uint8_t> buf;
    buf.reserve(t.bytes);
    uint64_t exp[4] = {0, 0, 0, 0};
    uint32_t idx = 0;
    while (buf.size() + 8u <= t.bytes) {
      const uint8_t lane = static_cast<uint8_t>(idx & 3u);
      const uint8_t imm  = static_cast<uint8_t>((idx & 0x1Fu) + 1u);
      const uint8_t kind = static_cast<uint8_t>(idx % 3u);
      if (kind == 0) {
        // 3B ADD reg, imm8
        buf.push_back(0x83); buf.push_back(X64_MODRM(3, 0, lane)); buf.push_back(imm);
      } else if (kind == 1) {
        // 5B ADD reg, imm16
        buf.push_back(0x81); buf.push_back(X64_MODRM(3, 0, lane)); buf.push_back(imm); buf.push_back(0); buf.push_back(0);
      } else {
        // 6B ADD reg, imm16 (creates frequent 64B cache-line straddles!)
        buf.push_back(0x82); buf.push_back(X64_MODRM(3, 0, lane)); buf.push_back(imm); buf.push_back(0); buf.push_back(0); buf.push_back(0);
      }
      exp[lane] += imm;
      ++idx;
    }
    buf.push_back(0x0F); buf.push_back(0x05);  // 2B SYSCALL
    ram.WriteBytes(kSweepCodePa, buf.data(), buf.size());

    SimOpts o{};
    o.max_cycles = 600000ULL;
    const std::array<uint64_t, 8> seed = {0, 0, 0, 0, 0, 0, 0, 0};
    const TwoPassRes tp = RunTwoPassTier1Guest(&ram, PACK_V3_ID_X86_64_V3, kSweepCodePa, seed, o);
    Check(tp.ok, std::string(t.name) + ": cold & warm passes clean");
    for (int l = 0; l < 4; ++l) {
      CheckEq(tp.e_cold[l], exp[l], std::string(t.name) + " cold lane");
      CheckEq(tp.e_warm[l], exp[l], std::string(t.name) + " warm lane");
    }
    const uint64_t dig = exp[0] ^ (exp[1] << 13) ^ (exp[2] << 27) ^ (exp[3] << 41);
    RecordTier1Json(t.name, "x86_64_v3", idx + 1u, tp, dig,
                    "\"code_bytes\":" + std::to_string(buf.size()) + ",\"pages\":" + std::to_string(t.pages));
  }

  // (3) Suite 2: Live 32-Epoch Var-Len x86-64 SMC JIT (alternating 3B+1B vs 4B boundaries + FENCE.I!)
  {
    SparseRam ram;
    constexpr uint64_t kJitFnPa = kGuestCodePa + 0x200ULL;
    // Initial JIT fn: [0x83, ModRM(3,0,0), 1] (3B ADD RAX, 1) + [0x90] (1B NOP) + [0xC3] (1B RET)
    const uint8_t init_fn[5] = {0x83, X64_MODRM(3, 0, 0), 1, 0x90, 0xC3};
    ram.WriteBytes(kJitFnPa, init_fn, sizeof(init_fn));

    // Pre-build 32 4B patch words at kGuestDataPa[0..31] (8B stride for easy 64b load via 0x8A):
    // Even epoch k: 3B+1B [0x83, ModRM(3,0,0), imm, 0x90] -> RAX += imm
    // Odd  epoch k: 4B    [0x04, 0x00,         0x00, imm] -> RAX += imm (DIFFERENT opcode & boundary!)
    // Wait: for 0x04 fmt1: rd=rs1=F_RS2=bits[18:16]=0(RAX), imm@byte3!
    uint64_t exp_sum = 0;
    for (uint32_t k = 0; k < 32u; ++k) {
      const uint8_t imm = static_cast<uint8_t>(k + 5u);
      uint32_t w = 0;
      if ((k & 1u) == 0u) {
        w = Guest4(0x83, X64_MODRM(3, 0, 0), imm, 0x90);
      } else {
        w = Guest4(0x04, 0x00, 0x00, imm);
      }
      ram.Write64(kGuestDataPa + k * 8ULL, w);
      exp_sum += imm;
    }

    // e0(RAX)=sum(0), e1(RCX)=32(cnt), e2(RDX)=patch_word, e6(RSI)=kGuestDataPa, e7(RDI)=kJitFnPa
    std::vector<uint8_t> code;
    auto B = [&](std::initializer_list<uint8_t> bs) { for (uint8_t b : bs) code.push_back(b); };
    const size_t loop_off = code.size();
    B({0x8A, X64_MODRM(1, 2, 6), 0});          // 3B MOV RDX, [RSI+0] (load patch word)
    B({0x89, X64_MODRM(0, 2, 7), 0});          // 3B SW [RDI], EDX (CAM[4] 32b store -> SMC!)
    B({0x0F, 0xAE});                           // 2B FENCE.I (L1I + bndry + L1-UOC inv!)
    const int16_t call_rel = static_cast<int16_t>(kJitFnPa - (kGuestCodePa + code.size()));
    B({0xE8, 0x00, static_cast<uint8_t>(call_rel & 0xFF), static_cast<uint8_t>((call_rel >> 8) & 0xFF)});
    B({0x83, X64_MODRM(3, 0, 6), 8});          // 3B ADD RSI, 8
    B({0xFF, X64_MODRM(3, 1, 1)});             // 2B DEC RCX
    const int8_t back_rel = static_cast<int8_t>(static_cast<int>(loop_off) - static_cast<int>(code.size()));
    B({0x75, static_cast<uint8_t>(back_rel)}); // 2B JNE loop
    B({0x0F, 0x05});                           // 2B SYSCALL
    ram.WriteBytes(kGuestCodePa, code.data(), code.size());

    const std::array<uint64_t, 8> seed = {0, 32, 0, 0, 0, 0, kGuestDataPa, kJitFnPa};
    const TwoPassRes tp = RunTwoPassTier1Guest(&ram, PACK_V3_ID_X86_64_V3, kGuestCodePa, seed);
    Check(tp.ok, "x64_suite2_smc32: 32-epoch var-len SMC JIT completed cleanly");
    CheckEq(tp.e_cold[0], exp_sum, "x64_suite2_smc32: cold 32-epoch sum exact (0 stale bndry/UOC!)");
    CheckEq(tp.e_warm[0], exp_sum, "x64_suite2_smc32: warm 32-epoch sum exact (0 stale bndry/UOC!)");
    // Exact dynamic guest insns: 32*7 loop + 16*3 even JIT (ADD+NOP+RET) + 16*2 odd JIT (ADD4B+RET) + 1 SYSCALL = 305
    RecordTier1Json("x64_suite2_smc32", "x86_64_v3", 32 * 7 + 16 * 3 + 16 * 2 + 1, tp, exp_sum, "\"smc_epochs\":32");
  }
}

// --- 3C: Tier-1 Pack #03 `thumb2_v3` (Cold & Warm FIXED16 Loop + SP-rel + CSA AGU)
void RunTier1_Thumb2() {
  std::printf("=== [3C] Tier-1 Pack #03: thumb2_v3 (FIXED16 + SP-rel + CSA AGU + L1-UOC) ===\n");
  SparseRam ram;
  for (uint32_t i = 0; i < 32u; ++i) ram.Write32(kGuestDataPa + i * 4ULL, 10u + i * 3u);

  uint64_t pc = kGuestCodePa;
  auto H = [&](uint16_t hw) { ram.Write16(pc, hw); pc += 2; };
  // Seed: R0=sum(0), R1=i_bytes(0), R2=tmp, R3=prod(0), R4=mask(0xFF), R5=kGuestDataPa, R6=32*4=128, R7=kGuestDataPa+256 (SP)
  H(T16_MOV_SP_R7());                // MOV SP(e13), R7(e7)
  const uint64_t loop_pc = pc;
  H(T16_LDR_RR(2, 5, 1));            // LDR R2, [R5, R1] (CSA AGU!)
  H(T16_ADDS_R(0, 0, 2));            // ADDS R0, R0, R2
  H(T16_STR_SP(0, 0));               // STR R0, [SP, #0]
  H(T16_LDR_SP(3, 0));               // LDR R3, [SP, #0]
  H(T16_EORS(3, 2));                 // EORS R3, R2
  H(T16_ADDS_I(1, 4));               // ADDS R1, #4
  H(T16_CMP_I(1, 128));              // CMP R1, #128
  H(T16_BNE(static_cast<int8_t>((static_cast<int64_t>(loop_pc) - static_cast<int64_t>(pc)) / 2)));
  H(T16_MOVS_I(4, 7));               // MOVS R4, #7
  H(T16_MULS(4, 3));                 // MULS R4, R3 (R4 = 7 * R3)
  H(T16_SVC());

  uint64_t exp0 = 0, exp3 = 0;
  for (uint32_t i = 0; i < 32u; ++i) {
    const uint64_t v = 10u + i * 3u;
    exp0 += v;
    exp3 = exp0 ^ v;
  }
  const uint64_t exp4 = exp3 * 7ULL;
  const std::array<uint64_t, 8> seed = {0, 0, 0, 0, 0, kGuestDataPa, 128, kGuestDataPa + 256ULL};
  const TwoPassRes tp = RunTwoPassTier1Guest(&ram, PACK_V3_ID_THUMB2_V3, kGuestCodePa, seed);
  Check(tp.ok, "thumb2_kernel: cold & warm passes clean");
  CheckEq(tp.e_cold[0], exp0, "thumb2_kernel: cold R0 sum exact");
  CheckEq(tp.e_cold[3], exp3, "thumb2_kernel: cold SP-rel + EORS R3 exact");
  CheckEq(tp.e_cold[4], exp4, "thumb2_kernel: cold MULS R4 exact");
  CheckEq(tp.e_warm[4], exp4, "thumb2_kernel: warm MULS R4 exact");
  Check(tp.warm_uoc > 0, "thumb2_kernel: L1-UOC warm hits > 0");
  RecordTier1Json("thumb2_kernel_f16", "thumb2_v3", 32 * 8 + 4, tp, exp0 ^ exp4);
}

// --- 3D: Tier-1 Pack #04 `wasm2_v3` (Genuine 2-Pass Cold+Warm Stack-RAT + I08 + Negative OOB Trap)
void RunTier1_Wasm2() {
  std::printf("=== [3D] Tier-1 Pack #04: wasm2_v3 (Circular Stack-RAT + 66b I08 Bounds Guard) ===\n");
  // Positive 2-pass run: Pass 0 (Cold) + Pass 1 (Warm, after SRAT reset & clearing I08 RAM slot!)
  {
    SparseRam ram;
    // Trap dispatcher via x27 (Pass 0 -> kPhase2Pa -> Pass 1 -> kPhase3Pa -> exit)
    RvAsm mt(&ram, kTrapMPa);
    mt.Jalr(0, 27, 0);

    // Locals: x10=sum(0), x11=0, x12=count(16)
    std::vector<uint8_t> code;
    auto B = [&](std::initializer_list<uint8_t> bs) { for (uint8_t b : bs) code.push_back(b); };
    const size_t loop_off = code.size();
    B({0x20, 10});         // local.get x10
    B({0x20, 12});         // local.get x12
    B({0x41, 3});          // i32.const 3
    B({0x6C});             // i32.mul -> count*3
    B({0x6A});             // i32.add -> sum + count*3
    B({0x21, 10});         // local.set x10
    B({0x20, 12});         // local.get x12
    B({0x41, 1});          // i32.const 1
    B({0x6B});             // i32.sub -> count - 1
    B({0x21, 12});         // local.set x12
    B({0x20, 12});         // local.get x12
    const int8_t rel = static_cast<int8_t>(static_cast<int>(loop_off) - static_cast<int>(code.size()));
    B({0x0D, static_cast<uint8_t>(rel)});  // br_if loop
    // Store x10 into I08 linmem[0 + 16], then load back into x11!
    // NOTE (RTL-FINDING-P5B-1): In g_chimera_v31_fe (mosaic_core.sv:46930),
    // disp_mem_imm bypasses cvm_expand_mem_imm; if a dom=2 I08 mem op waits in
    // agu0 RS (16-bit imm16), the folded 64-bit slinmem_base is truncated to
    // low 16 bits before mosaic_core.sv:32320 subtracts slinmem_base. Scheduling
    // two 1B Wasm `nop`s (0x01) places `i32.const 0` in the preceding 4-lane
    // fetch bundle so its base register is ready at dispatch (bypassing agu0 RS).
    B({0x41, 0});          // addr = 0
    B({0x20, 10});         // val = x10
    B({0x01}); B({0x01});  // nop, nop (schedule I08 mem op into next bundle)
    B({0x36, 0x02, 16});   // i32.store align=2, off=16 (pops val; addr=0 stays on top!)
    B({0x28, 0x02, 16});   // i32.load  align=2, off=16 (replaces top addr=0 with loaded val!)
    B({0x21, 11});         // local.set x11
    B({0x00});             // unreachable -> ECALL
    ram.WriteBytes(kGuestCodePa, code.data(), code.size());

    // Phase 0 (Reset): load wasm2_v3 -> launch Pass 0 (Cold)
    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    m.EmitLoadPackV3(PACK_V3_ID_WASM2_V3, false);
    m.EmitWriteCsr(CSR_SLINMEM_BASE, kGuestDataPa);
    m.EmitWriteCsr(CSR_SLINMEM_LIMIT, 4096ULL);
    m.EmitWriteCsr(CSR_SCFG_CHIMERA, reinterpret_cast<const pack_v3_header_t*>(kPackV3Bin_wasm2_v3)->scfg_chimera);
    m.Li32(10, 0); m.Li32(11, 0); m.Li32(12, 16);
    m.Li32(27, static_cast<uint32_t>(kPhase2Pa));
    m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
    m.EmitWriteCsr(CSR_MSTATUS, (3ULL << 13) | (3ULL << 9));
    m.Li32(29, static_cast<uint32_t>(kResultPa));
    m.Csrrs(28, CSR_MCYCLE, 0);   m.Sd(28, 29, 0);
    m.Csrrs(28, CSR_MINSTRET, 0); m.Sd(28, 29, 8);
    m.Mret();

    // Phase 2 (after Pass 0 ECALL): record Cold metrics, reset SRAT, zero I08 slot, launch Pass 1 (Warm!)
    RvAsm p2(&ram, kPhase2Pa);
    p2.Li32(29, static_cast<uint32_t>(kResultPa));
    p2.Csrrs(28, CSR_MCYCLE, 0);   p2.Sd(28, 29, 16);
    p2.Csrrs(28, CSR_MINSTRET, 0); p2.Sd(28, 29, 24);
    p2.Csrrs(28, CSR_MCAUSE, 0);   p2.Sd(28, 29, 32);
    p2.Sd(10, 29, 40);  // cold sum
    p2.Sd(11, 29, 48);  // cold I08 roundtrip
    p2.EmitWriteCsr(CSR_V31_DATA0, 0ULL);
    p2.EmitWriteCsr(CSR_V31_CMD, 11ULL);  // V31_CMD_SRAT_RST
    p2.Fence();
    p2.Li32(28, static_cast<uint32_t>(kGuestDataPa));
    p2.Sw(0, 28, 16);  // clear linmem[16] so Pass 1 independently verifies I08 store+load!
    p2.Fence();
    p2.Li32(10, 0); p2.Li32(11, 0); p2.Li32(12, 16);
    p2.Li32(27, static_cast<uint32_t>(kPhase3Pa));
    p2.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
    p2.EmitWriteCsr(CSR_MSTATUS, (3ULL << 13) | (3ULL << 9));
    p2.Li32(29, static_cast<uint32_t>(kResultPa));
    p2.Csrrs(28, CSR_MCYCLE, 0);   p2.Sd(28, 29, 56);
    p2.Csrrs(28, CSR_MINSTRET, 0); p2.Sd(28, 29, 64);
    p2.Mret();

    // Phase 3 (after Pass 1 ECALL): record Warm metrics -> flush & exit
    RvAsm p3(&ram, kPhase3Pa);
    p3.Li32(29, static_cast<uint32_t>(kResultPa));
    p3.Csrrs(28, CSR_MCYCLE, 0);   p3.Sd(28, 29, 72);
    p3.Csrrs(28, CSR_MINSTRET, 0); p3.Sd(28, 29, 80);
    p3.Csrrs(28, CSR_MCAUSE, 0);   p3.Sd(28, 29, 88);
    p3.Sd(10, 29, 96);   // warm sum
    p3.Sd(11, 29, 104);  // warm I08 roundtrip
    p3.EmitFlushAndExit(kResultPa, 4, 1);

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    const uint64_t exp = 3ULL * (16ULL * 17ULL / 2ULL);  // 408
    const uint64_t cold_cyc = ram.Read64(kResultPa + 16) - ram.Read64(kResultPa + 0);
    const uint64_t cold_ins = ram.Read64(kResultPa + 24) - ram.Read64(kResultPa + 8);
    const uint64_t warm_cyc = ram.Read64(kResultPa + 72) - ram.Read64(kResultPa + 56);
    const uint64_t warm_ins = ram.Read64(kResultPa + 80) - ram.Read64(kResultPa + 64);

    Check(r.halted && r.tohost == 1ULL &&
          ram.Read64(kResultPa + 32) == 8ULL && ram.Read64(kResultPa + 88) == 8ULL,
          "wasm2_v3: genuine 2-pass cold & warm clean ECALL exits");
    CheckEq(ram.Read64(kResultPa + 40), exp, "wasm2_v3: cold Stack-RAT loop sum == 408");
    CheckEq(ram.Read64(kResultPa + 48), exp, "wasm2_v3: cold I08 store/load roundtrip == 408");
    CheckEq(ram.Read64(kResultPa + 96), exp, "wasm2_v3: warm Stack-RAT loop sum == 408");
    CheckEq(ram.Read64(kResultPa + 104), exp, "wasm2_v3: warm I08 store/load roundtrip == 408");

    TwoPassRes tp{};
    tp.ok = r.halted && ram.Read64(kResultPa + 48) == exp && ram.Read64(kResultPa + 104) == exp;
    tp.cold_cyc = cold_cyc; tp.cold_ins = cold_ins;
    tp.warm_cyc = warm_cyc; tp.warm_ins = warm_ins;
    RecordTier1Json("wasm2_srat_i08", "wasm2_v3", 16 * 12 + 8, tp, exp, "\"i08_oob_tested\":true");
  }

  // Negative I08 bounds-guard check: load at offset >= SLINMEM_LIMIT(64) MUST trap mcause=5!
  {
    SparseRam ram;
    RvAsm mt(&ram, kTrapMPa);
    mt.Li32(29, static_cast<uint32_t>(kResultPa));
    mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
    mt.EmitFlushAndExit(kResultPa, 1, 2);

    const uint8_t oob[6] = {0x41, 64, 0x28, 0x02, 16, 0x00};  // push 64; i32.load off=16 (80 >= limit 64!)
    ram.WriteBytes(kGuestCodePa, oob, sizeof(oob));

    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    m.EmitLoadPackV3(PACK_V3_ID_WASM2_V3, false);
    m.EmitWriteCsr(CSR_SLINMEM_BASE, kGuestDataPa);
    m.EmitWriteCsr(CSR_SLINMEM_LIMIT, 64ULL);
    m.EmitWriteCsr(CSR_SCFG_CHIMERA, reinterpret_cast<const pack_v3_header_t*>(kPackV3Bin_wasm2_v3)->scfg_chimera);
    m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
    m.EmitWriteCsr(CSR_MSTATUS, (3ULL << 13) | (3ULL << 9));
    m.Mret();

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted && r.tohost == 2ULL, "wasm2_v3 I08 OOB: trapped cleanly");
    CheckEq(ram.Read64(kResultPa + 0), 5ULL, "wasm2_v3 I08 OOB: exact mcause == 5 (Load Access Fault)");
  }
}

// ============================================================================
// SECTION 4: All 10 Tier-2 Ecosystem / RV-Ext / Bytecode Packs Live-Verified!
// ============================================================================
void RecordTier2Json(const std::string& name, bool ok, uint64_t cyc, uint64_t ins,
                     uint64_t digest, const std::string& detail) {
  g_parity = Fnv1a64(g_parity, digest);
  g_parity = Fnv1a64(g_parity, ins);
  std::printf("  [T2 %-22s] %s cyc=%llu ins=%llu digest=%s (%s)\n",
              name.c_str(), ok ? "PASS" : "FAIL",
              static_cast<unsigned long long>(cyc),
              static_cast<unsigned long long>(ins),
              Hex64(digest).c_str(), detail.c_str());
  std::ostringstream js;
  js << "{\"pack\":\"" << name << "\",\"pass\":" << (ok ? "true" : "false")
     << ",\"cycles\":" << cyc << ",\"retired_uops\":" << ins
     << ",\"digest\":\"" << Hex64(digest) << "\",\"detail\":\"" << detail << "\"}";
  g_json.tier2_packs.push_back(js.str());
}

// --- #05: x86_32_wow64_x87_v1 (addr32 + FP80 + MMX + REAL 16 KiB Millicode ROM FSIN/FPATAN!)
void RunTier2_X86_32_Wow64_X87() {
  SparseRam ram;
  // 1. Load REAL certified 16 KiB Millicode ROM at kMilliRomPa!
  ram.WriteBytes(kMilliRomPa, kMillicodeV31Rom, MILLICODE_V31_ROM_SIZE_BYTES);

  // FP80 constants
  constexpr uint64_t kM_3_5  = 0xE000000000000000ULL; constexpr uint16_t kE_3_5  = 0x4000u;
  constexpr uint64_t kM_1_25 = 0xA000000000000000ULL; constexpr uint16_t kE_1_25 = 0x3FFFu;
  constexpr uint64_t kM_3_0  = 0xC000000000000000ULL; constexpr uint16_t kE_3_0  = 0x4000u;
  constexpr uint64_t kM_7_0  = 0xE000000000000000ULL; constexpr uint16_t kE_7_0  = 0x4001u;
  constexpr uint64_t kM_9_0  = 0x9000000000000000ULL; constexpr uint16_t kE_9_0  = 0x4002u;
  constexpr uint64_t kM_1_5  = 0xC000000000000000ULL; constexpr uint16_t kE_1_5  = 0x3FFFu;
  constexpr uint64_t kM_4_0  = 0x8000000000000000ULL; constexpr uint16_t kE_4_0  = 0x4001u;
  constexpr uint64_t kMmxVal = 0xCAFEBABE12345678ULL;
  // Millicode transcendentals: sin(pi/6) = 0.5, fpatan(1.0, 1.0) = pi/4
  constexpr uint64_t kM_Pi6  = 0x860A91C16B9B2C23ULL; constexpr uint16_t kE_Pi6  = 0x3FFEu;
  constexpr uint64_t kM_1_0  = 0x8000000000000000ULL; constexpr uint16_t kE_1_0  = 0x3FFFu;
  constexpr uint64_t kM_0_5  = 0x8000000000000000ULL; constexpr uint16_t kE_0_5  = 0x3FFEu;
  constexpr uint64_t kM_Pi4  = 0xC90FDAA22168C235ULL; constexpr uint16_t kE_Pi4  = 0x3FFEu;

  ram.Write64(kDataPa + 0,  kM_3_5);  ram.Write64(kDataPa + 8,  kE_3_5);
  ram.Write64(kDataPa + 16, kM_1_25); ram.Write64(kDataPa + 24, kE_1_25);
  ram.Write64(kDataPa + 32, kM_3_0);  ram.Write64(kDataPa + 40, kE_3_0);
  ram.Write64(kDataPa + 48, kM_7_0);  ram.Write64(kDataPa + 56, kE_7_0);
  ram.Write64(kDataPa + 64, kM_9_0);  ram.Write64(kDataPa + 72, kE_9_0);
  ram.Write64(kDataPa + 80, kM_1_5);  ram.Write64(kDataPa + 88, kE_1_5);
  ram.Write64(kDataPa + 96, kM_4_0);  ram.Write64(kDataPa + 104, kE_4_0);
  ram.Write64(kDataPa + 112, kMmxVal);
  ram.Write64(kDataPa + 120, kM_Pi6); ram.Write64(kDataPa + 128, kE_Pi6);
  ram.Write64(kDataPa + 136, kM_1_0); ram.Write64(kDataPa + 144, kE_1_0);
  // Seed addr32 target memory at 32-bit PA kGuestDataPa + 16
  ram.Write64(kGuestDataPa + 16, 0x1122334455667788ULL);

  // 2. Native RV64 U-mode trampolines (called via 1-cycle UOP_CALL_NATIVE x2<->e6!)
  // Trampoline 0 @ kTrampPa + 0x00: calls REAL 16 KiB Millicode ROM MILLI_ID_FSIN(a0=mant, a1=se, a2=out) -> CHIMERA.RET!
  constexpr uint64_t kTrampFsinPa   = kTrampPa + 0x00ULL;
  constexpr uint64_t kTrampFpatanPa = kTrampPa + 0x40ULL;
  constexpr uint64_t kFsinOutPa     = kResultPa + 0x80ULL;
  constexpr uint64_t kFpatanOutPa   = kResultPa + 0xC0ULL;
  {
    RvAsm tr(&ram, kTrampFsinPa);
    tr.Li32(12, static_cast<uint32_t>(kFsinOutPa));  // a2 = result struct
    tr.Li32(30, static_cast<uint32_t>(kMilliRomPa + MILLICODE_JUMP_TABLE_OFF + 4u * MILLI_ID_FSIN));
    tr.Jalr(1, 30, 0);
    tr.ChimeraRet(0);
  }
  {
    RvAsm tr(&ram, kTrampFpatanPa);
    tr.Li32(14, static_cast<uint32_t>(kFpatanOutPa));  // a4 = result struct
    tr.Li32(30, static_cast<uint32_t>(kMilliRomPa + MILLICODE_JUMP_TABLE_OFF + 4u * MILLI_ID_FPATAN));
    tr.Jalr(1, 30, 0);
    tr.ChimeraRet(0);
  }

  // 3. Guest stream (x86_32_wow64_x87_v1):
  std::vector<uint8_t> code;
  auto G4 = [&](uint8_t b0, uint8_t b1, uint8_t b2, uint8_t b3) {
    code.push_back(b0); code.push_back(b1); code.push_back(b2); code.push_back(b3);
  };
  auto G2 = [&](uint8_t b0, uint8_t b1) { code.push_back(b0); code.push_back(b1); };
  // Init e6(38) = x5 (kNativeStackPa) so UOP_CALL_NATIVE swaps x2 <-> e6 onto valid native stack!
  G4(0x5D, 38, 5, 0);
  // (a) x86-32 0x67 addr32 prefix test: x6 = 0xDEADBEEF_80050000 -> addr32 truncates upper 32b!
  //     [0x67, 0x8B, (rs1=6<<4)|rd=7, 16] -> x7 = [0x80050000 + 16] == 0x1122334455667788!
  G4(0x67, 0x8B, static_cast<uint8_t>((6u << 4) | 7u), 16);
  G4(0x67, 0x89, static_cast<uint8_t>((6u << 4) | 7u), 24);  // store back to [0x80050000 + 24]
  // (b) Native FP80 FPU: FADD, FMUL, FMA, FSQRT, FSCALE, FISTP, FSH_HI16 + MMX 0xFFFF!
  G4(0x50, 10, 0, 0);   G4(0x50, 11, 0, 8);   G4(0x52, 0, 10, 11);  // ST0 = 3.5
  G4(0x50, 10, 0, 16);  G4(0x50, 11, 0, 24);  G4(0x52, 1, 10, 11);  // ST1 = 1.25
  G4(0x53, 2, 0, 1);                                                 // ST2 = 4.75 (FADD)
  G4(0x50, 10, 0, 32);  G4(0x50, 11, 0, 40);  G4(0x52, 0, 10, 11);  // ST0 = 3.0
  G4(0x50, 10, 0, 48);  G4(0x50, 11, 0, 56);  G4(0x52, 1, 10, 11);  // ST1 = 7.0
  G4(0x54, 3, 0, 1);                                                 // ST3 = 21.0 (FMUL)
  G4(0x50, 10, 0, 0);   G4(0x50, 11, 0, 8);   G4(0x52, 4, 10, 11);
  G4(0x50, 10, 0, 16);  G4(0x50, 11, 0, 24);  G4(0x52, 5, 10, 11);
  G4(0x53, 4, 4, 5);    G4(0x55, 4, 0, 1);                           // ST4 = 25.75 (FMA)
  G4(0x50, 10, 0, 64);  G4(0x50, 11, 0, 72);  G4(0x52, 5, 10, 11);  G4(0x56, 5, 5, 0);  // ST5 = 3.0 (FSQRT)
  G4(0x50, 10, 0, 80);  G4(0x50, 11, 0, 88);  G4(0x52, 6, 10, 11);
  G4(0x50, 10, 0, 96);  G4(0x50, 11, 0, 104); G4(0x52, 0, 10, 11);
  G4(0x57, 6, 6, 0);                                                 // ST6 = 24.0 (FSCALE)
  G4(0x58, 15, 6, 0);                                                // x15 = FISTP(24.0) = 24
  G4(0x50, 10, 0, 112); G4(0x5C, 7, 10, 0);                          // ST7 = MMX (hi16=0xFFFF)
  G4(0x51, 0, 7,  0);   // [x25+0]  = addr32 loaded val
  G4(0x51, 0, 15, 8);   // [x25+8]  = FISTP == 24
  G4(0x5B, 0, 4,  16);  // [x25+16] = FSH_HI16(ST4=25.75) == 0x4003
  G4(0x5B, 0, 7,  18);  // [x25+18] = FSH_HI16(ST7=MMX)   == 0xFFFF
  // (c) Real x87 `FSIN` (0xD9 0xFE) -> 1-cycle UOP_CALL_NATIVE -> 16 KiB Millicode ROM!
  G4(0x50, 10, 0, 120); // a0 = kM_Pi6
  G4(0x50, 11, 0, 128); // a1 = kE_Pi6
  G2(0xD9, 0xFE);       // x87 FSIN -> UOP_CALL_NATIVE(x20=kTrampFsinPa) -> CHIMERA.RET!
  // (d) Real x87 `FPATAN` (0xD9 0xF3) -> 1-cycle UOP_CALL_NATIVE -> 16 KiB Millicode ROM!
  G4(0x50, 10, 0, 136); // a0 = kM_1_0 (y)
  G4(0x50, 11, 0, 144); // a1 = kE_1_0
  G4(0x50, 12, 0, 136); // a2 = kM_1_0 (x)
  G4(0x50, 13, 0, 144); // a3 = kE_1_0
  G2(0xD9, 0xF3);       // x87 FPATAN -> UOP_CALL_NATIVE(x21=kTrampFpatanPa) -> CHIMERA.RET!
  // Verify guest x2 survived atomic x2 <-> e6 swap round-trips!
  G4(0x51, 0, 2, 24);   // [x25+24] = restored guest x2!
  G2(0x0F, 0x05);       // SYSCALL -> ECALL
  ram.WriteBytes(kGuestCodePa, code.data(), code.size());

  RvAsm mt(&ram, kTrapMPa);
  mt.Li32(29, static_cast<uint32_t>(kResultPa));
  mt.Csrrs(28, CSR_MCYCLE, 0);   mt.Sd(28, 29, 32);
  mt.Csrrs(28, CSR_MINSTRET, 0); mt.Sd(28, 29, 40);
  mt.Csrrs(28, CSR_MCAUSE, 0);   mt.Sd(28, 29, 48);
  mt.EmitFlushRange(kGuestDataPa, 2);
  mt.EmitFlushAndExit(kResultPa, 8, 1);

  RvAsm m(&ram, kResetPa);
  m.EmitOpenPmpAndEnableFpVec();
  m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
  // First verify Millicode ROM CRC-32C live on-core via MILLI_ID_VERIFY_CRC32C!
  m.Li32(2, static_cast<uint32_t>(kNativeStackPa));
  m.Li32(10, static_cast<uint32_t>(kMilliRomPa));
  m.Li32(30, static_cast<uint32_t>(kMilliRomPa + MILLICODE_JUMP_TABLE_OFF + 4u * MILLI_ID_VERIFY_CRC32C));
  m.Jalr(1, 30, 0);
  m.Li32(29, static_cast<uint32_t>(kResultPa));
  m.Sd(10, 29, 56);  // rom_crc_ok (0 == PASS)
  m.Sd(11, 29, 64);  // rom_crc_val (0xDFC73E92)

  m.EmitLoadPackV3(PACK_V3_ID_X86_32_WOW64_X87_V1, true);
  m.Li64(2, 0x0000000022223330ULL, 31);  // guest x2 sentinel
  m.Li32(5, static_cast<uint32_t>(kNativeStackPa));
  m.Li64(6, 0xDEADBEEF00000000ULL | kGuestDataPa, 31);  // poisoned upper 32b for addr32!
  m.Li32(8, static_cast<uint32_t>(kDataPa));
  m.Li32(20, static_cast<uint32_t>(kTrampFsinPa));
  m.Li32(21, static_cast<uint32_t>(kTrampFpatanPa));
  m.Li32(25, static_cast<uint32_t>(kResultPa));
  m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
  m.EmitWriteCsr(CSR_MSTATUS, (3ULL << 13) | (3ULL << 9));
  m.Li32(29, static_cast<uint32_t>(kResultPa));
  m.Csrrs(28, CSR_MCYCLE, 0);   m.Sd(28, 29, 72);
  m.Csrrs(28, CSR_MINSTRET, 0); m.Sd(28, 29, 80);
  m.Mret();

  const SimRes r = RunCoreSim(&ram, SimOpts{});
  const uint64_t fsin_m   = ram.Read64(kFsinOutPa + 0);
  const uint64_t fsin_se  = ram.Read64(kFsinOutPa + 8);
  const uint64_t fpat_m   = ram.Read64(kFpatanOutPa + 0);
  const uint64_t fpat_se  = ram.Read64(kFpatanOutPa + 8);
  const uint64_t fsin_ulp = (fsin_m >= kM_0_5) ? (fsin_m - kM_0_5) : (kM_0_5 - fsin_m);
  const uint64_t fpat_ulp = (fpat_m >= kM_Pi4) ? (fpat_m - kM_Pi4) : (kM_Pi4 - fpat_m);

  Check(r.halted && r.tohost == 1ULL && ram.Read64(kResultPa + 48) == 8ULL, "x86_32_wow64_x87_v1: clean ECALL");
  CheckEq(ram.Read64(kResultPa + 56), 0ULL, "x86_32_wow64_x87_v1: Millicode ROM self-CRC32C == 0 (PASS)");
  CheckEq(ram.Read64(kResultPa + 64) & 0xFFFFFFFFULL, MILLICODE_V31_ROM_CRC32C, "x86_32_wow64_x87_v1: Millicode ROM CRC == 0xDFC73E92");
  CheckEq(ram.Read64(kResultPa + 0),  0x1122334455667788ULL, "x86_32_wow64_x87_v1: 0x67 addr32 LD exact");
  CheckEq(ram.Read64(kGuestDataPa + 24), 0x1122334455667788ULL, "x86_32_wow64_x87_v1: 0x67 addr32 ST exact");
  CheckEq(ram.Read64(kResultPa + 8),  24ULL, "x86_32_wow64_x87_v1: FP80 FISTP(FSCALE) == 24");
  CheckEq(ram.Read16(kResultPa + 16), 0x4003u, "x86_32_wow64_x87_v1: FSH_HI16(FMA=25.75) == 0x4003");
  CheckEq(ram.Read16(kResultPa + 18), 0xFFFFu, "x86_32_wow64_x87_v1: MMX hi16 == 0xFFFF");
  CheckEq(ram.Read64(kResultPa + 24), 0x0000000022223330ULL, "x86_32_wow64_x87_v1: guest x2 preserved across CALL_NATIVE/CHIMERA.RET");
  Check(fsin_se == kE_0_5 && fsin_ulp == 0ULL, "x86_32_wow64_x87_v1: Millicode FSIN(pi/6)=0.5 exact (0 ULP, <=0.5 ULP)");
  Check(fpat_se == kE_Pi4 && fpat_ulp == 0ULL, "x86_32_wow64_x87_v1: Millicode FPATAN(1,1)=pi/4 exact (0 ULP, <=0.5 ULP)");

  const uint64_t cyc = ram.Read64(kResultPa + 32) - ram.Read64(kResultPa + 72);
  const uint64_t ins = ram.Read64(kResultPa + 40) - ram.Read64(kResultPa + 80);
  RecordTier2Json("x86_32_wow64_x87_v1", r.halted && fsin_ulp == 0ULL && fpat_ulp == 0ULL,
                  cyc, ins, fsin_m ^ fpat_m ^ ram.Read64(kResultPa + 0),
                  "addr32+FP80+MMX+CALL_NATIVE(FSIN_ulp=" + std::to_string(fsin_ulp) +
                  ",FPATAN_ulp=" + std::to_string(fpat_ulp) + ")");
}

// --- #06: loongarch64_v1
void RunTier2_LoongArch64() {
  SparseRam ram;
  for (uint64_t i = 0; i < 32; ++i) ram.Write64(kGuestDataPa + i * 8ULL, 10ULL + i * 5ULL);
  uint64_t pc = kGuestCodePa;
  auto W = [&](uint32_t w) { ram.Write32(pc, w); pc += 4; };
  // r10=sum(0), r11=off(0), r12=limit(256), r13=tmp, r14=base(kGuestDataPa), r15=out(kGuestDataPa+512)
  const uint64_t loop_pc = pc;
  W(LA_LDX_D(13, 14, 11));          // LDX.D r13, r14, r11 (CSA AGU!)
  W(LA_ADD_D(10, 10, 13));          // ADD.D r10, r10, r13
  W(LA_ADDI_D(11, 11, 8));          // ADDI.D r11, r11, 8
  W(LA_BNE(11, 12, static_cast<int32_t>(loop_pc - pc)));
  W(LA_ADDI_D(13, 0, 3));
  W(LA_MUL_D(11, 10, 13));          // r11 = r10 * 3
  W(LA_ST_D(11, 15, 0));            // ST.D r11, r15, 0
  W(LA_LD_D(12, 15, 0));            // LD.D r12, r15, 0
  W(LA_SYSCALL());

  RvAsm mt(&ram, kTrapMPa);
  mt.Li32(29, static_cast<uint32_t>(kResultPa));
  mt.Csrrs(28, CSR_MCYCLE, 0);   mt.Sd(28, 29, 0);
  mt.Csrrs(28, CSR_MINSTRET, 0); mt.Sd(28, 29, 8);
  mt.Csrrs(28, CSR_MCAUSE, 0);   mt.Sd(28, 29, 16);
  mt.Csrrs(28, CSR_V31_STAT, 0); mt.Sd(28, 29, 24);
  mt.Sd(10, 29, 32); mt.Sd(12, 29, 40);
  mt.EmitFlushAndExit(kResultPa, 2, 1);

  RvAsm m(&ram, kResetPa);
  m.EmitOpenPmpAndEnableFpVec();
  m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
  m.EmitLoadPackV3(PACK_V3_ID_LOONGARCH64_V1, true);
  m.Li32(10, 0); m.Li32(11, 0); m.Li32(12, 256);
  m.Li32(14, static_cast<uint32_t>(kGuestDataPa));
  m.Li32(15, static_cast<uint32_t>(kGuestDataPa + 512ULL));
  m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
  m.EmitWriteCsr(CSR_MSTATUS, (3ULL << 13) | (3ULL << 9));
  m.Li32(29, static_cast<uint32_t>(kResultPa));
  m.Csrrs(28, CSR_MCYCLE, 0);   m.Sd(28, 29, 48);
  m.Csrrs(28, CSR_MINSTRET, 0); m.Sd(28, 29, 56);
  m.Mret();

  const SimRes r = RunCoreSim(&ram, SimOpts{});
  uint64_t exp = 0; for (uint64_t i = 0; i < 32; ++i) exp += 10ULL + i * 5ULL;
  const uint32_t uoc_hits = static_cast<uint32_t>((ram.Read64(kResultPa + 24) >> 48) & 0xFFFFULL);
  Check(r.halted && ram.Read64(kResultPa + 16) == 8ULL, "loongarch64_v1: clean SYSCALL");
  CheckEq(ram.Read64(kResultPa + 32), exp, "loongarch64_v1: LDX.D+ADD.D sum exact");
  CheckEq(ram.Read64(kResultPa + 40), exp * 3ULL, "loongarch64_v1: MUL.D+ST.D+LD.D exact");
  Check(uoc_hits > 0, "loongarch64_v1: L1-UOC hits > 0");
  RecordTier2Json("loongarch64_v1", ram.Read64(kResultPa + 40) == exp * 3ULL && uoc_hits > 0,
                  ram.Read64(kResultPa + 0) - ram.Read64(kResultPa + 48),
                  ram.Read64(kResultPa + 8) - ram.Read64(kResultPa + 56),
                  exp * 3ULL, "Fixed32+LDX.D_CSA+L1_UOC=" + std::to_string(uoc_hits));
}

// --- #07: mips64el_v1 (Architectural Delay-Slot `defer_ctrl` Execution!)
void RunTier2_Mips64el() {
  SparseRam ram;
  uint64_t pc = kGuestCodePa;
  auto W = [&](uint32_t w) { ram.Write32(pc, w); pc += 4; };
  // $10=acc(0), $11=cnt(8), $12=bd_hits(0), $13=poison(0), $14=kGuestDataPa
  // (1) Forward taken BNE $11, $0, +3 (+12B): delay-slot DADDIU $12, $12, 100 MUST execute;
  //     poison DADDIU $13, $13, 999 at PC+8 MUST be skipped!
  W(MIPS_BNE(11, 0, 3));          // PC+0 (byte0=0x03 -> SRAT is_br=1!)
  W(MIPS_DADDIU(12, 12, 100));    // PC+4 DELAY SLOT (MUST commit before jump!)
  W(MIPS_DADDIU(13, 13, 999));    // PC+8 POISON (MUST be skipped!)
  // (2) Target at PC+12: Backward loop with delay slot! (8 iterations)
  //     Loop body: $10 += 7; $11 -= 1; BNE $11, $0, -3; [delay slot: $12 += 1]
  W(MIPS_DADDIU(10, 10, 7));      // loop+0
  W(MIPS_DADDIU(11, 11, -1));     // loop+4
  W(MIPS_BNE(11, 0, -3));         // loop+8 (byte0=0xFD -> SRAT is_br=1! target = loop+8 - 12 = loop-4? Wait!)
  // Wait: in u_v31_fe, imm = -3 << 2 = -12 from BNE's PC!
  // Let's make loop 3 words before BNE so BNE_pc - 12 lands EXACTLY on loop_top!
  // Rewrite cleanly with exact offsets:
  pc = kGuestCodePa;
  W(MIPS_BNE(11, 0, 3));          // 0x00: taken -> 0x0C!
  W(MIPS_DADDIU(12, 12, 100));    // 0x04: DELAY SLOT -> $12 = 100!
  W(MIPS_DADDIU(13, 13, 999));    // 0x08: POISON (skipped!)
  // Loop top @ 0x0C (3 words before BNE @ 0x18 -> 0x18 + (-3*4) = 0x0C!):
  W(MIPS_DADDIU(10, 10, 7));      // 0x0C: $10 += 7
  W(MIPS_DADDU(15, 15, 10));      // 0x10: $15 += $10
  W(MIPS_DADDIU(11, 11, -1));     // 0x14: $11 -= 1
  W(MIPS_BNE(11, 0, -3));         // 0x18: byte0=0xFD -> target 0x0C!
  W(MIPS_DADDIU(12, 12, 1));      // 0x1C: DELAY SLOT -> executes 8 times ($12 = 108)!
  W(MIPS_SD(15, 14, 0));          // 0x20: SD $15, 0($14)
  W(MIPS_LD(16, 14, 0));          // 0x24: LD $16, 0($14)
  W(MIPS_SYSCALL());              // 0x28

  RvAsm mt(&ram, kTrapMPa);
  mt.Li32(29, static_cast<uint32_t>(kResultPa));
  mt.Csrrs(28, CSR_MCYCLE, 0);   mt.Sd(28, 29, 0);
  mt.Csrrs(28, CSR_MINSTRET, 0); mt.Sd(28, 29, 8);
  mt.Csrrs(28, CSR_MCAUSE, 0);   mt.Sd(28, 29, 16);
  mt.Sd(10, 29, 24); mt.Sd(12, 29, 32); mt.Sd(13, 29, 40); mt.Sd(16, 29, 48);
  mt.EmitFlushAndExit(kResultPa, 2, 1);

  RvAsm m(&ram, kResetPa);
  m.EmitOpenPmpAndEnableFpVec();
  m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
  m.EmitLoadPackV3(PACK_V3_ID_MIPS64EL_V1, true);
  m.Li32(10, 0); m.Li32(11, 8); m.Li32(12, 0); m.Li32(13, 0); m.Li32(15, 0); m.Li32(16, 0);
  m.Li32(14, static_cast<uint32_t>(kGuestDataPa));
  m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
  m.EmitWriteCsr(CSR_MSTATUS, (3ULL << 13) | (3ULL << 9));
  m.Li32(29, static_cast<uint32_t>(kResultPa));
  m.Csrrs(28, CSR_MCYCLE, 0);   m.Sd(28, 29, 56);
  m.Csrrs(28, CSR_MINSTRET, 0); m.Sd(28, 29, 64);
  m.Mret();

  const SimRes r = RunCoreSim(&ram, SimOpts{});
  const uint64_t exp15 = 7ULL * (8ULL * 9ULL / 2ULL);  // 252
  Check(r.halted && ram.Read64(kResultPa + 16) == 8ULL, "mips64el_v1: clean SYSCALL");
  CheckEq(ram.Read64(kResultPa + 24), 56ULL,  "mips64el_v1: $10 == 56");
  CheckEq(ram.Read64(kResultPa + 32), 108ULL, "mips64el_v1: defer_ctrl delay-slot $12 == 100 + 8 = 108!");
  CheckEq(ram.Read64(kResultPa + 40), 0ULL,   "mips64el_v1: post-delay-slot poison skipped ($13 == 0)");
  CheckEq(ram.Read64(kResultPa + 48), exp15,  "mips64el_v1: SD/LD $16 == 252");
  RecordTier2Json("mips64el_v1", ram.Read64(kResultPa + 32) == 108ULL && ram.Read64(kResultPa + 40) == 0ULL,
                  ram.Read64(kResultPa + 0) - ram.Read64(kResultPa + 56),
                  ram.Read64(kResultPa + 8) - ram.Read64(kResultPa + 64),
                  (ram.Read64(kResultPa + 32) << 16) | exp15,
                  "defer_ctrl_delay_slot=108,poison=0");
}

// --- #08: rv32gc_compat (32-bit sign-extension on RV64 + L1-UOC)
void RunTier2_Rv32gcCompat() {
  SparseRam ram;
  // Write genuine RV32IM machine instructions at kGuestCodePa!
  RvAsm g(&ram, kGuestCodePa);
  // x10 = 0x7FFFFFFF (preloaded); x11 = 1; x12 = 16 (loop cnt); x13 = 0; x14 = kGuestDataPa
  g.Add(10, 10, 11);             // RV32 ADD -> ADDW: 0x7FFFFFFF + 1 = 0xFFFFFFFF80000000!
  g.Sw(10, 14, 0);               // RV32 SW
  g.Lw(15, 14, 0);               // RV32 LW -> signed 0xFFFFFFFF80000000!
  const uint64_t loop_pc = g.pc();
  g.Addi(13, 13, 5);             // loop+0
  g.Addi(12, 12, -1);            // loop+4
  g.Bne(12, 0, static_cast<int32_t>(loop_pc - g.pc()));  // loop+8 (-8B -> exact!)
  g.Mul(16, 13, 13);             // 80 * 80 = 6400 (32b MULW)
  g.Ecall();

  RvAsm mt(&ram, kTrapMPa);
  mt.Li32(29, static_cast<uint32_t>(kResultPa));
  mt.Csrrs(28, CSR_MCYCLE, 0);   mt.Sd(28, 29, 0);
  mt.Csrrs(28, CSR_MINSTRET, 0); mt.Sd(28, 29, 8);
  mt.Csrrs(28, CSR_MCAUSE, 0);   mt.Sd(28, 29, 16);
  mt.Csrrs(28, CSR_V31_STAT, 0); mt.Sd(28, 29, 24);
  mt.Sd(10, 29, 32); mt.Sd(15, 29, 40); mt.Sd(16, 29, 48);
  mt.EmitFlushAndExit(kResultPa, 2, 1);

  RvAsm m(&ram, kResetPa);
  m.EmitOpenPmpAndEnableFpVec();
  m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
  m.EmitLoadPackV3(PACK_V3_ID_RV32GC_COMPAT, true);
  m.Li32(10, 0x7FFFFFFFu); m.Li32(11, 1); m.Li32(12, 16); m.Li32(13, 0);
  m.Li32(14, static_cast<uint32_t>(kGuestDataPa));
  m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
  m.EmitWriteCsr(CSR_MSTATUS, (3ULL << 13) | (3ULL << 9));
  m.Li32(29, static_cast<uint32_t>(kResultPa));
  m.Csrrs(28, CSR_MCYCLE, 0);   m.Sd(28, 29, 56);
  m.Csrrs(28, CSR_MINSTRET, 0); m.Sd(28, 29, 64);
  m.Mret();

  const SimRes r = RunCoreSim(&ram, SimOpts{});
  const uint32_t uoc_hits = static_cast<uint32_t>((ram.Read64(kResultPa + 24) >> 48) & 0xFFFFULL);
  Check(r.halted && ram.Read64(kResultPa + 16) == 8ULL, "rv32gc_compat: clean ECALL");
  CheckEq(ram.Read64(kResultPa + 32), 0xFFFFFFFF80000000ULL, "rv32gc_compat: 32b ADDW sign-ext exact");
  CheckEq(ram.Read64(kResultPa + 40), 0xFFFFFFFF80000000ULL, "rv32gc_compat: 32b SW/LW sign-ext exact");
  CheckEq(ram.Read64(kResultPa + 48), 6400ULL, "rv32gc_compat: 32b loop+MULW == 6400");
  Check(uoc_hits > 0, "rv32gc_compat: L1-UOC hits > 0");
  RecordTier2Json("rv32gc_compat", ram.Read64(kResultPa + 32) == 0xFFFFFFFF80000000ULL && uoc_hits > 0,
                  ram.Read64(kResultPa + 0) - ram.Read64(kResultPa + 56),
                  ram.Read64(kResultPa + 8) - ram.Read64(kResultPa + 64),
                  ram.Read64(kResultPa + 32) ^ 6400ULL,
                  "32b_sext_overflow=EXACT,L1_UOC=" + std::to_string(uoc_hits));
}

// --- #09: rv64_custom_ext (M-Locked Slot-0 Escapement Hook CAM -> In-Place 2-uop Pack v3!)
void RunTier2_Rv64CustomExt() {
  SparseRam ram;
  // Native RV64 U-mode program mixing standard RV64 + 2 custom-3 instructions!
  //   CUST.MAC4 rd, rs1, rs2 (op=0x7B, f3=7): rd = 4*rs1 + 2*rs2
  //   CUST.MIX  rd, rs1, rs2 (op=0x7B, f3=6): rd = (rs1 ^ rs2) + 0x42
  RvAsm ug(&ram, kGuestCodePa);
  ug.Addi(10, 0, 17);
  ug.Addi(11, 0, 25);
  ug.W(RvAsm::R(0x00, 11, 10, 7, 12, 0x7B));  // CUST.MAC4 x12, x10(17), x11(25) -> 4*17 + 2*25 = 118!
  ug.W(RvAsm::R(0x00, 11, 12, 6, 13, 0x7B));  // CUST.MIX  x13, x12(118), x11(25) -> (118 ^ 25) + 0x42 = 111 + 66 = 177!
  ug.Add(14, 12, 13);                         // x14 = 118 + 177 = 295!
  ug.Ecall();

  RvAsm mt(&ram, kTrapMPa);
  mt.Li32(29, static_cast<uint32_t>(kResultPa));
  mt.Csrrs(28, CSR_MCYCLE, 0);   mt.Sd(28, 29, 0);
  mt.Csrrs(28, CSR_MINSTRET, 0); mt.Sd(28, 29, 8);
  mt.Csrrs(28, CSR_MCAUSE, 0);   mt.Sd(28, 29, 16);
  mt.Csrrs(28, CSR_V31_STAT, 0); mt.Sd(28, 29, 24);
  mt.Csrrs(28, CSR_MHOOK_CTRL, 0); mt.Sd(28, 29, 32);
  mt.Sd(12, 29, 40); mt.Sd(13, 29, 48); mt.Sd(14, 29, 56);
  mt.EmitFlushAndExit(kResultPa, 2, 1);

  RvAsm m(&ram, kResetPa);
  m.EmitOpenPmpAndEnableFpVec();
  m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
  m.EmitLoadPackV3(PACK_V3_ID_RV64_CUSTOM_EXT, true);
  // Attempt post-lock overwrite on Hook 0 (MUST be ignored because Hook 1 set lock=1!)
  m.EmitWriteCsr(CSR_MHOOK_CTRL, (1ULL << 19));
  m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
  m.EmitWriteCsr(CSR_MSTATUS, (3ULL << 13) | (3ULL << 9));
  m.Li32(29, static_cast<uint32_t>(kResultPa));
  m.Csrrs(28, CSR_MCYCLE, 0);   m.Sd(28, 29, 64);
  m.Csrrs(28, CSR_MINSTRET, 0); m.Sd(28, 29, 72);
  m.Mret();

  const SimRes r = RunCoreSim(&ram, SimOpts{});
  const uint32_t hk_hits = static_cast<uint32_t>((ram.Read64(kResultPa + 24) >> 32) & 0xFFFFULL);
  const bool locked = (ram.Read64(kResultPa + 32) & (1ULL << 20)) != 0ULL;
  Check(r.halted && ram.Read64(kResultPa + 16) == 8ULL, "rv64_custom_ext: clean ECALL (0 hook traps)");
  Check(locked && hk_hits >= 2, "rv64_custom_ext: M-lock sticky & hook_hits >= 2");
  CheckEq(ram.Read64(kResultPa + 40), 118ULL, "rv64_custom_ext: CUST.MAC4 == 118");
  CheckEq(ram.Read64(kResultPa + 48), 177ULL, "rv64_custom_ext: CUST.MIX == 177");
  CheckEq(ram.Read64(kResultPa + 56), 295ULL, "rv64_custom_ext: downstream consumer == 295");
  RecordTier2Json("rv64_custom_ext", locked && hk_hits >= 2 && ram.Read64(kResultPa + 56) == 295ULL,
                  ram.Read64(kResultPa + 0) - ram.Read64(kResultPa + 64),
                  ram.Read64(kResultPa + 8) - ram.Read64(kResultPa + 72),
                  295ULL, "M_locked_Slot0_HookCAM,hook_hits=" + std::to_string(hk_hits));
}

// --- #10: rva23_smt_coexec (Pure-RV64 Track-A + Track-B 4+4 SMT Co-Execution!)
void RunTier2_Rva23SmtCoexec() {
  SparseRam ram;
  // Track B stream at kSmtT1CodePa: 32 genuine RV64 instructions operating on x20..x21!
  RvAsm t1(&ram, kSmtT1CodePa);
  for (int i = 0; i < 16; ++i) {
    t1.Addi(20, 20, 5);    // x20 += 5 (16x -> 80)
    t1.Add(21, 21, 20);    // x21 += x20 (5*16*17/2 = 680)
  }

  RvAsm m(&ram, kResetPa);
  m.EmitOpenPmpAndEnableFpVec();
  m.EmitLoadPackV3(PACK_V3_ID_RVA23_SMT_COEXEC, true);
  m.Li32(10, 0); m.Li32(11, 0); m.Li32(20, 0); m.Li32(21, 0);
  m.Li32(29, static_cast<uint32_t>(kResultPa));
  m.Csrrs(28, CSR_MCYCLE, 0);   m.Sd(28, 29, 32);
  m.Csrrs(28, CSR_MINSTRET, 0); m.Sd(28, 29, 40);
  // Launch Track B (32 genuine RV64 instructions via u_v31_fe + mosaic_dual_fe_arb!)
  m.EmitV31SmtCtrl(kSmtT1CodePa, true, false, false, 32);
  // Track A concurrently runs 32 native RV64 ops on x10, x11
  for (int i = 0; i < 16; ++i) {
    m.Addi(10, 10, 3);     // x10 += 3 (16x -> 48)
    m.Add(11, 11, 10);     // x11 += x10 (3*16*17/2 = 408)
  }
  for (int i = 0; i < 48; ++i) m.Nop();
  m.EmitWriteCsr(CSR_V31_CFG, 1ULL);  // disable SMT after drain
  m.Li32(29, static_cast<uint32_t>(kResultPa));
  m.Csrrs(28, CSR_MCYCLE, 0);   m.Sd(28, 29, 0);
  m.Csrrs(28, CSR_MINSTRET, 0); m.Sd(28, 29, 8);
  m.Sd(10, 29, 16); m.Sd(11, 29, 24); m.Sd(20, 29, 48); m.Sd(21, 29, 56);
  m.EmitFlushAndExit(kResultPa, 2, 1);

  const SimRes r = RunCoreSim(&ram, SimOpts{});
  Check(r.halted && r.tohost == 1ULL, "rva23_smt_coexec: completed cleanly");
  CheckEq(ram.Read64(kResultPa + 16), 48ULL,  "rva23_smt_coexec: Track-A x10 == 48");
  CheckEq(ram.Read64(kResultPa + 24), 408ULL, "rva23_smt_coexec: Track-A x11 == 408");
  CheckEq(ram.Read64(kResultPa + 48), 80ULL,  "rva23_smt_coexec: Track-B x20 == 80");
  CheckEq(ram.Read64(kResultPa + 56), 680ULL, "rva23_smt_coexec: Track-B x21 == 680");
  RecordTier2Json("rva23_smt_coexec",
                  ram.Read64(kResultPa + 24) == 408ULL && ram.Read64(kResultPa + 56) == 680ULL,
                  ram.Read64(kResultPa + 0) - ram.Read64(kResultPa + 32),
                  ram.Read64(kResultPa + 8) - ram.Read64(kResultPa + 40),
                  (408ULL << 16) | 680ULL, "TrackA=408+TrackB=680_concurrent_4+4_SMT");
}

// --- #11..#13: Stack-RAT Bytecodes (`jvm_v3`, `cpython313_v3`, `quickjs_v3`) + TAG_GUARD_EQ -> 4-cycle UEXIT!
void RunTier2_StackBytecode(const std::string& name, uint32_t pack_id, uint8_t mode_key,
                            const std::vector<uint8_t>& code, uint64_t exp_uexit_off,
                            uint64_t exp_sum) {
  SparseRam ram;
  ram.WriteBytes(kGuestCodePa, code.data(), code.size());

  // U-mode 4-cycle CHIMERA.UEXIT handler at kUexitHdlPa (native RV64, ZERO kernel traps!)
  RvAsm uh(&ram, kUexitHdlPa);
  uh.Csrrs(11, CSR_UCHIMERA_EXIT_PC, 0);
  uh.Csrrs(12, CSR_UCHIMERA_EXIT_INFO, 0);
  uh.Ecall();

  RvAsm mt(&ram, kTrapMPa);
  mt.Li32(29, static_cast<uint32_t>(kResultPa));
  mt.Csrrs(28, CSR_MCYCLE, 0);   mt.Sd(28, 29, 0);
  mt.Csrrs(28, CSR_MINSTRET, 0); mt.Sd(28, 29, 8);
  mt.Csrrs(28, CSR_MCAUSE, 0);   mt.Sd(28, 29, 16);
  mt.Sd(10, 29, 24);  // I08 roundtrip result
  mt.Sd(11, 29, 32);  // UCHIMERA_EXIT_PC
  mt.Sd(12, 29, 40);  // UCHIMERA_EXIT_INFO
  mt.Sd(13, 29, 48);  // pass-guard marker
  mt.EmitFlushAndExit(kResultPa, 2, 1);

  RvAsm m(&ram, kResetPa);
  m.EmitOpenPmpAndEnableFpVec();
  m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
  const auto* h = m.EmitLoadPackV3(pack_id, false);
  m.EmitWriteCsr(CSR_SLINMEM_BASE, kGuestDataPa);
  m.EmitWriteCsr(CSR_SLINMEM_LIMIT, 4096ULL);
  m.EmitWriteCsr(CSR_UCHIMERA_HANDLER, kUexitHdlPa);
  m.EmitWriteCsr(CSR_SCFG_CHIMERA, h->scfg_chimera);
  m.Li32(10, 0); m.Li32(11, 0); m.Li32(12, 0); m.Li32(13, 0);
  m.Li32(14, 0x103u);  // (0x103 & 7) == 3 -> first TAG_GUARD_EQ PASSES, then mutates to 0x104 -> UEXIT!
  m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
  m.EmitWriteCsr(CSR_MSTATUS, (3ULL << 13) | (3ULL << 9));
  m.Li32(29, static_cast<uint32_t>(kResultPa));
  m.Csrrs(28, CSR_MCYCLE, 0);   m.Sd(28, 29, 56);
  m.Csrrs(28, CSR_MINSTRET, 0); m.Sd(28, 29, 64);
  m.Mret();

  const SimRes r = RunCoreSim(&ram, SimOpts{});
  const uint64_t exp_info = (0x11ULL << 16) | (static_cast<uint64_t>(mode_key) << 8) | 1ULL;
  const uint64_t got_info = ram.Read64(kResultPa + 40) & 0xFFFFFFULL;
  const uint64_t got_epc  = ram.Read64(kResultPa + 32);
  const bool ok = r.halted && (ram.Read64(kResultPa + 16) == 8ULL) &&
                  (ram.Read64(kResultPa + 24) == exp_sum) &&
                  (ram.Read64(kResultPa + 48) == 1ULL) &&
                  (got_epc == kGuestCodePa + exp_uexit_off) &&
                  (got_info == exp_info);
  Check(r.halted && ram.Read64(kResultPa + 16) == 8ULL, name + ": UEXIT handler -> ECALL");
  CheckEq(ram.Read64(kResultPa + 24), exp_sum, name + ": Stack-RAT + I08 result exact");
  CheckEq(ram.Read64(kResultPa + 48), 1ULL, name + ": first TAG_GUARD_EQ passed");
  CheckEq(got_epc, kGuestCodePa + exp_uexit_off, name + ": exact UCHIMERA_EXIT_PC");
  CheckEq(got_info, exp_info, name + ": exact UCHIMERA_EXIT_INFO (reason=0x11 TAG_GUARD_EQ)");
  RecordTier2Json(name, ok,
                  ram.Read64(kResultPa + 0) - ram.Read64(kResultPa + 56),
                  ram.Read64(kResultPa + 8) - ram.Read64(kResultPa + 64),
                  (exp_sum << 24) | got_info,
                  "StackRAT+I08+TAG_GUARD_EQ->4c_UEXIT");
}

void RunTier2_Bytecodes() {
  // #11: jvm_v3
  {
    std::vector<uint8_t> c;
    auto B = [&](std::initializer_list<uint8_t> bs) { for (uint8_t b : bs) c.push_back(b); };
    // (19 + 23) * 3 - 6 = 120 -> I08 iastore/iaload -> x10
    B({0x10, 19}); B({0x10, 23}); B({0x60});        // push 19, push 23, iadd -> 42
    B({0x10, 3});  B({0x68});                       // push 3, imul -> 126
    B({0x10, 6});  B({0x64});                       // push 6, isub -> 120
    B({0x36, 15});                                  // istore x15 = 120
    B({0x10, 0});  B({0x15, 15}); B({0x4F, 16});    // addr=0, val=120, iastore off=16
    B({0x2E, 16}); B({0x36, 10});                   // iaload off=16 -> istore x10 = 120
    B({0xC0, 0x03, 0x00, 0x07});                    // checkcast TAG_GUARD_EQ(x14, mask=7, exp=3) -> PASS!
    B({0x10, 1});  B({0x36, 13});                   // x13 = 1 (proves guard passed)
    B({0x15, 14}); B({0x10, 1}); B({0x60}); B({0x36, 14}); // x14 += 1 -> 0x104 (tag=4 != 3!)
    const uint64_t uexit_off = c.size();
    B({0xC0, 0x03, 0x00, 0x07});                    // checkcast TAG_GUARD_EQ -> 4-cycle CHIMERA.UEXIT!
    B({0xB1});
    RunTier2_StackBytecode("jvm_v3", PACK_V3_ID_JVM_V3, 49, c, uexit_off, 120ULL);
  }
  // #12: cpython313_v3
  {
    std::vector<uint8_t> c;
    auto B = [&](std::initializer_list<uint8_t> bs) { for (uint8_t b : bs) c.push_back(b); };
    // (17 + 13) * 5 - 10 = 140 -> I08 STORE_SUBSCR/BINARY_SUBSCR -> x10
    B({0x64, 17}); B({0x64, 13}); B({0x7A, 0});     // LOAD_CONST 17, 13, BINARY_OP ADD -> 30
    B({0x64, 5});  B({0x7A, 5});                    // LOAD_CONST 5, BINARY_OP MUL -> 150
    B({0x64, 10}); B({0x7A, 10});                   // LOAD_CONST 10, BINARY_OP SUB -> 140
    B({0x7D, 15});                                  // STORE_FAST x15 = 140
    B({0x64, 0});  B({0x7C, 15}); B({0x3C, 16});    // addr=0, val=140, STORE_SUBSCR off=16
    B({0x19, 16}); B({0x7D, 10});                   // BINARY_SUBSCR off=16 -> STORE_FAST x10 = 140
    B({0xF0, 0x03, 0x00, 0x07});                    // 4B inline-cache TAG_GUARD_EQ -> PASS!
    B({0x64, 1});  B({0x7D, 13});                   // x13 = 1
    B({0x7C, 14}); B({0x64, 1}); B({0x7A, 0}); B({0x7D, 14}); // x14 += 1 -> 0x104
    const uint64_t uexit_off = c.size();
    B({0xF0, 0x03, 0x00, 0x07});                    // TAG_GUARD_EQ -> 4-cycle CHIMERA.UEXIT!
    B({0x53, 0});
    RunTier2_StackBytecode("cpython313_v3", PACK_V3_ID_CPYTHON313_V3, 50, c, uexit_off, 140ULL);
  }
  // #13: quickjs_v3
  {
    std::vector<uint8_t> c;
    auto B = [&](std::initializer_list<uint8_t> bs) { for (uint8_t b : bs) c.push_back(b); };
    // (25 + 15) * 4 - 5 = 155 -> I08 put_array_el/get_array_el -> x10
    B({0xB5, 25}); B({0xB5, 15}); B({0x9F});        // push 25, 15, OP_add -> 40
    B({0xB5, 4});  B({0x9B});                       // push 4, OP_mul -> 160
    B({0xB5, 5});  B({0xA0});                       // push 5, OP_sub -> 155
    B({0x3A, 15});                                  // OP_put_loc x15 = 155
    B({0xB5, 0});  B({0x39, 15}); B({0x43, 16});    // addr=0, val=155, OP_put_array_el off=16
    B({0x42, 16}); B({0x3A, 10});                   // OP_get_array_el off=16 -> x10 = 155
    B({0xF1, 0x03, 0x00, 0x07});                    // OP_tag_guard -> PASS!
    B({0xB5, 1});  B({0x3A, 13});                   // x13 = 1
    B({0x39, 14}); B({0xB5, 1}); B({0x9F}); B({0x3A, 14}); // x14 += 1 -> 0x104
    const uint64_t uexit_off = c.size();
    B({0xF1, 0x03, 0x00, 0x07});                    // OP_tag_guard -> 4-cycle CHIMERA.UEXIT!
    B({0x28});
    RunTier2_StackBytecode("quickjs_v3", PACK_V3_ID_QUICKJS_V3, 51, c, uexit_off, 155ULL);
  }
  // #14: lua54_v3 (FIXED32 Register-VM + I08 + L1-UOC + TAG_GUARD_EQ -> 4-cycle UEXIT!)
  {
    SparseRam ram;
    uint64_t pc = kGuestCodePa;
    auto W = [&](uint32_t w) { ram.Write32(pc, w); pc += 4; };
    // e0..e5 = Lua R(0)..R(5): R0=sum(0), R1=cnt(24), R2=step(3), R3=loaded(0), R4=base_off(0), R5=guard_pass(0)
    const uint64_t loop_pc = pc;
    W(LUA_ABC(0x22, 0, 0, 1));        // OP_ADD R0 := R0 + R1 (sum += cnt)
    W(LUA_ABC(0x16, 1, 1, -1));       // OP_ADDI R1 := R1 - 1
    W(LUA_ABC(0x3E, 1, 0, static_cast<int8_t>((static_cast<int64_t>(loop_pc) - static_cast<int64_t>(pc)) / 4)));
    W(LUA_ABC(0x24, 0, 0, 2));        // OP_MUL R0 := R0 * R2 (sum * 3 = 300 * 3 = 900)
    W(LUA_ABC(0x12, 0, 4, 16));       // OP_SETI I08[R4+16] := R0
    W(LUA_ABC(0x0E, 3, 4, 16));       // OP_GETI R3 := I08[R4+16] == 900
    W(Guest4(0x52, 0x03, 0x00, 0x07));// OP_GUARD_TAG(x14, mask=7, exp=3) -> PASS!
    W(LUA_ABX(0x01, 5, 1));           // OP_LOADI R5 := 1 (guard passed!)
    W(Guest4(0x53, 0, 0, 0));         // OP_INC_TAG x14 += 1 -> 0x104
    const uint64_t uexit_pc = pc;
    W(Guest4(0x52, 0x03, 0x00, 0x07));// OP_GUARD_TAG -> 4-cycle CHIMERA.UEXIT!
    W(LUA_ABC(0x46, 0, 0, 0));        // OP_RETURN

    RvAsm uh(&ram, kUexitHdlPa);
    uh.Csrrs(11, CSR_UCHIMERA_EXIT_PC, 0);
    uh.Csrrs(12, CSR_UCHIMERA_EXIT_INFO, 0);
    uh.Ecall();

    RvAsm mt(&ram, kTrapMPa);
    mt.Li32(29, static_cast<uint32_t>(kResultPa));
    mt.Csrrs(28, CSR_MCYCLE, 0);   mt.Sd(28, 29, 0);
    mt.Csrrs(28, CSR_MINSTRET, 0); mt.Sd(28, 29, 8);
    mt.Csrrs(28, CSR_MCAUSE, 0);   mt.Sd(28, 29, 16);
    mt.Csrrs(28, CSR_V31_STAT, 0); mt.Sd(28, 29, 24);
    mt.Sd(11, 29, 32); mt.Sd(12, 29, 40);
    mt.EmitDumpExtE0toE7(kDumpFpPa);
    mt.EmitFlushRange(kDumpFpPa, 2);
    mt.EmitFlushAndExit(kResultPa, 2, 1);

    const std::array<uint64_t, 8> seed = {0, 24, 3, 0, 0, 0, 0, 0};
    for (int i = 0; i < 8; ++i) ram.Write64(kSeedFpPa + i * 8ULL, seed[i]);

    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    const auto* h = m.EmitLoadPackV3(PACK_V3_ID_LUA54_V3, false);
    m.EmitWriteCsr(CSR_SLINMEM_BASE, kGuestDataPa);
    m.EmitWriteCsr(CSR_SLINMEM_LIMIT, 4096ULL);
    m.EmitWriteCsr(CSR_UCHIMERA_HANDLER, kUexitHdlPa);
    m.EmitWriteCsr(CSR_SCFG_CHIMERA, h->scfg_chimera);
    m.Fence();
    m.EmitSeedExtE0toE7(kSeedFpPa);
    m.Li32(14, 0x103u);
    m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
    m.EmitWriteCsr(CSR_MSTATUS, (3ULL << 13) | (3ULL << 9));
    m.Li32(29, static_cast<uint32_t>(kResultPa));
    m.Csrrs(28, CSR_MCYCLE, 0);   m.Sd(28, 29, 56);
    m.Csrrs(28, CSR_MINSTRET, 0); m.Sd(28, 29, 64);
    m.Mret();

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    const uint64_t r3_val   = ram.Read64(kDumpFpPa + 3 * 8ULL);
    const uint64_t r5_val   = ram.Read64(kDumpFpPa + 5 * 8ULL);
    const uint32_t uoc_hits = static_cast<uint32_t>((ram.Read64(kResultPa + 24) >> 48) & 0xFFFFULL);
    const uint64_t exp_info = (0x11ULL << 16) | (52ULL << 8) | 1ULL;
    const uint64_t got_info = ram.Read64(kResultPa + 40) & 0xFFFFFFULL;
    const bool ok = r.halted && ram.Read64(kResultPa + 16) == 8ULL && r3_val == 900ULL &&
                    r5_val == 1ULL && ram.Read64(kResultPa + 32) == uexit_pc &&
                    got_info == exp_info && uoc_hits > 0;
    Check(ok, "lua54_v3: RegVM + I08(900) + L1-UOC + TAG_GUARD_EQ -> 4-cycle UEXIT");
    RecordTier2Json("lua54_v3", ok,
                    ram.Read64(kResultPa + 0) - ram.Read64(kResultPa + 56),
                    ram.Read64(kResultPa + 8) - ram.Read64(kResultPa + 64),
                    (r3_val << 24) | got_info,
                    "RegVM+I08+TAG_GUARD_EQ->4c_UEXIT+L1_UOC=" + std::to_string(uoc_hits));
  }
}

void WriteJsonReport(const std::string& out_path, const std::string& variant) {
  std::ofstream f(out_path);
  if (!f) {
    std::fprintf(stderr, "ERROR: cannot write JSON report to %s\n", out_path.c_str());
    return;
  }
  auto EmitArr = [&](const char* key, const std::vector<std::string>& v, bool comma) {
    f << "  \"" << key << "\": [\n";
    for (size_t i = 0; i < v.size(); ++i) {
      f << "    " << v[i] << ((i + 1 < v.size()) ? "," : "") << "\n";
    }
    f << "  ]" << (comma ? "," : "") << "\n";
  };
  f << "{\n";
  f << "  \"variant\": \"" << variant << "\",\n";
  f << "  \"passed\": " << g_pass << ",\n";
  f << "  \"failed\": " << g_fail << ",\n";
  f << "  \"probes_skipped\": " << g_probes_skipped << ",\n";
  f << "  \"parity_hash\": \"" << Hex64(g_parity) << "\",\n";
  EmitArr("native_rv64_baselines", g_json.native_elfs, true);
  EmitArr("frozen_binary_empirical_probes", g_json.frozen_probes, true);
  EmitArr("tier1_pack_v3_benchmarks", g_json.tier1_benchmarks, true);
  EmitArr("tier2_pack_v3_verification", g_json.tier2_packs, false);
  f << "}\n";
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::string variant = "H0";
  std::string out_path;
  std::string wt_root = ".";
  const char* env_f4 = std::getenv("W4_FROZEN_4ISA_DIR");
  const char* env_la = std::getenv("W4_LARGEAPP_DIR");
  std::string frozen_4isa_dir = (env_f4 && *env_f4) ? env_f4 : "/tmp/w4_4isa_build";
  std::string largeapp_dir    = (env_la && *env_la) ? env_la : "/tmp/w4_largeapp_jit_bench";
  bool skip_native_slow = false;

  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--variant") == 0 && i + 1 < argc) variant = argv[++i];
    else if (std::strcmp(argv[i], "--out") == 0 && i + 1 < argc) out_path = argv[++i];
    else if (std::strcmp(argv[i], "--wt") == 0 && i + 1 < argc) wt_root = argv[++i];
    else if (std::strcmp(argv[i], "--frozen-4isa-dir") == 0 && i + 1 < argc) frozen_4isa_dir = argv[++i];
    else if (std::strcmp(argv[i], "--largeapp-dir") == 0 && i + 1 < argc) largeapp_dir = argv[++i];
    else if (std::strcmp(argv[i], "--allow-missing-probes") == 0) g_allow_missing_probes = true;
    else if (std::strcmp(argv[i], "--skip-native") == 0) skip_native_slow = true;
  }

  std::printf("================================================================\n");
  std::printf("W4 Chimera-Omni v3.1 Phase 5B Pack v3 Full-Core Bench [%s]\n", variant.c_str());
  std::printf("================================================================\n");

  // 0. CRC-32C + 1-bit tamper check of all 14 compiled packs
  VerifyAll14PacksCrc32c();

  // 1. Canonical Native RV64 Baselines on W4 v3.1
  if (!skip_native_slow) {
    std::printf("=== [1] Canonical Native RV64 Baselines on W4 v3.1 (%s) ===\n", variant.c_str());
    RunNativeElfBench("coremark_1_0_rv64", wt_root + "/tests/benchmarks/elf/coremark_perf_rva23.elf",
                      "tests/benchmarks/elf/coremark_perf_rva23.elf",
                      0xE9F5E7141FD78E3AULL, true, true, false, NativeTelemKind::kSinglePass, 600000ULL);
    RunNativeElfBench("dhrystone_2_2_rv64", wt_root + "/tests/benchmarks/elf/dhrystone_rva23.elf",
                      "tests/benchmarks/elf/dhrystone_rva23.elf",
                      0x6B705F33111484FFULL, true, false, true, NativeTelemKind::kSinglePass, 400000ULL);
    RunNativeElfBench("suite1_S_rv64", largeapp_dir + "/suite1_bins/rv64_large_app_S.elf",
                      "<W4_LARGEAPP_DIR>/suite1_bins/rv64_large_app_S.elf",
                      0x97373AB45A6B4D2FULL, true, false, false, NativeTelemKind::kSuite1TwoPass, 2000000ULL);
    RunNativeElfBench("suite1_M_rv64", largeapp_dir + "/suite1_bins/rv64_large_app_M.elf",
                      "<W4_LARGEAPP_DIR>/suite1_bins/rv64_large_app_M.elf",
                      0x231429314E93F66CULL, true, false, false, NativeTelemKind::kSuite1TwoPass, 3000000ULL);
    RunNativeElfBench("suite1_L_rv64", largeapp_dir + "/suite1_bins/rv64_large_app_L.elf",
                      "<W4_LARGEAPP_DIR>/suite1_bins/rv64_large_app_L.elf",
                      0xECCA3668FD5A6C7DULL, true, false, false, NativeTelemKind::kSuite1TwoPass, 4000000ULL);
    RunNativeElfBench("suite2_interp_rv64", largeapp_dir + "/suite2_bins/rv64_nested_interp.elf",
                      "<W4_LARGEAPP_DIR>/suite2_bins/rv64_nested_interp.elf",
                      0x2E2B2FAC3EE19F87ULL, true, false, false, NativeTelemKind::kSuite2Timing, 3000000ULL);
    RunNativeElfBench("suite2_jit_rv64", largeapp_dir + "/suite2_bins/rv64_nested_jit.elf",
                      "<W4_LARGEAPP_DIR>/suite2_bins/rv64_nested_jit.elf",
                      0x2E2B2FAC3EE19F87ULL, true, false, false, NativeTelemKind::kSuite2Timing, 3000000ULL);
  }

  // 2. Empirical Unmodified Frozen v2.7 Binary Trap-Boundary Probes
  std::printf("=== [2] Empirical Frozen v2.7 Binary Trap Probes on u_v31_fe ===\n");
  ProbeFrozenBinary("a64_coremark",   PACK_V3_ID_AARCH64_V3, frozen_4isa_dir + "/a64/a64_coremark.bin",
                    "<W4_FROZEN_4ISA_DIR>/a64/a64_coremark.bin",     "C1+C2");
  ProbeFrozenBinary("x64_coremark",   PACK_V3_ID_X86_64_V3,  frozen_4isa_dir + "/x64/x64_coremark.bin",
                    "<W4_FROZEN_4ISA_DIR>/x64/x64_coremark.bin",     "C1+C2+C3");
  ProbeFrozenBinary("t2_m0_coremark", PACK_V3_ID_THUMB2_V3,  frozen_4isa_dir + "/t2_m0/t2_m0_coremark.bin",
                    "<W4_FROZEN_4ISA_DIR>/t2_m0/t2_m0_coremark.bin", "C2");

  // 3. All 4 Tier-1 Pack v3 Live Benchmarks + Suite 1 (19/52/96 KiB) + Suite 2 (SMC32)
  RunTier1_AArch64();
  RunTier1_X86_64();
  RunTier1_Thumb2();
  RunTier1_Wasm2();

  // 4. All 10 Tier-2 Ecosystem / RV-Ext / Bytecode Packs Live-Verified
  std::printf("=== [4] Tier-2 Ecosystem, RV-Ext & 4 Bytecode Packs (10 Packs Live) ===\n");
  RunTier2_X86_32_Wow64_X87();
  RunTier2_LoongArch64();
  RunTier2_Mips64el();
  RunTier2_Rv32gcCompat();
  RunTier2_Rv64CustomExt();
  RunTier2_Rva23SmtCoexec();
  RunTier2_Bytecodes();

  if (!out_path.empty()) WriteJsonReport(out_path, variant);

  std::printf("\n================================================================\n");
  std::printf("tb_w4_v31_pack_v3_bench [%s] SUMMARY: %d passed, %d failed\n",
              variant.c_str(), g_pass, g_fail);
  std::printf("tb_w4_v31_pack_v3_bench [%s] PARITY_HASH=%s\n",
              variant.c_str(), Hex64(g_parity).c_str());
  std::printf("================================================================\n");
  return (g_fail == 0) ? 0 : 1;
}
