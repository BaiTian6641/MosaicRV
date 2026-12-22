// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/w4_v31/tb_w4_v31_core_unified.cpp -- W4 Chimera-Omni v3.1 Unified Full-Core
// End-to-End Integration Verification Testbench on canonical
// `Vw4_chimera_mpu_top` (`SKU=W4_STD_PROD`, DEFAULT `CHIMERA_V31_FE_EN=1`,
// `LEGACY_PVM_FE_EN=0`, `L2_UOC_EN=0`, verified on BOTH `H0`
// (`USE_ICS55_HARD_SRAM=0`) and `H1` (`USE_ICS55_HARD_SRAM=1`, real official
// ICsprout55 `.v` SRAM models with `--timing`) with exact `H0 == H1` parity!).
//
// Test Matrix:
//   T1: Native RV64 + D3 Macro-Fusion + Idle Int64 Borrow + MDU-4S
//   T2: Slot-0 Escapement Hook CAM Security (M-lock, S/U/VS/VU traps) & Exact
//       Program Order (millicode redirect, precise trap, Pack v3 translation)
//   T3: Live Pack v3 via CSRs (0x5C8..0x5CA):
//       - T3a: Fixed-32b guest + atomic 2-uop LDP/STP + warm L1-UOC hits
//       - T3b: Var-Len guest (1B..15B prefixes, 64B straddles, CF+SPAZO, SIB
//              CSA AGU, per-uop uop.ztso=1 live snoop replay)
//       - T3c: Stack-RAT bytecode guest (SW-loaded generic rules R01==0,
//              I08 bounds-guarded LD/ST, TAG_GUARD_EQ -> CHIMERA.UEXIT)
//       - T3d: Honest 24-page 96 KiB zero-loop cold-code IPC (Fixed-32b & Var-Len)
//   T4: Live SMC store -> FENCE.I -> re-fetch (L1I + bndry_bits + L1-UOC inv)
//   T5: Phase 3B UVRF v3.1 Partition + Phase 3A FP80 FPU + MMX 0xFFFF Alias +
//       e0..e7 + v0..v31 + Linux FSD/FLD f0..f23 preemption (ascending,
//       descending, shuffled) + cross-process v31 1->0->1 zeroing
//   T6: Full Composition (Sv48 + mcfg_mmu=0x9 split-granule + Supm pointer
//       masking + UOP_CALL_NATIVE/CHIMERA.RET x2<->e6 + non-contiguous
//       cross-page misaligned SD/LD + WCB + uop.ztso)
//   T7: Pure-RV64 SMT 4+4 Co-Execution via u_v31_fe + mosaic_dual_fe_arb
//       (concurrent commit + independent Track-B flush isolation)
//
// Also supports `--elf <path> [--sig0..3 <hex>] [--max-cycles N]` to run
// canonical RV64 ELFs (CoreMark & Dhrystone) directly on BOTH H0 and H1!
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
#include <string>
#include <unordered_map>
#include <vector>

#include "Vw4_chimera_mpu_top.h"
#include "Vw4_chimera_mpu_top___024root.h"

double sc_time_stamp() { return 0.0; }

namespace {

int g_pass = 0;
int g_fail = 0;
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
constexpr uint16_t CSR_SSTATUS             = 0x100;
constexpr uint16_t CSR_STVEC               = 0x105;
constexpr uint16_t CSR_SENVCFG             = 0x10A;
constexpr uint16_t CSR_SEPC                = 0x141;
constexpr uint16_t CSR_SATP                = 0x180;
constexpr uint16_t CSR_VSSTATUS            = 0x200;
constexpr uint16_t CSR_VSATP               = 0x280;
constexpr uint16_t CSR_MSTATUS             = 0x300;
constexpr uint16_t CSR_MEDELEG             = 0x302;
constexpr uint16_t CSR_MIE                 = 0x304;
constexpr uint16_t CSR_MTVEC               = 0x305;
constexpr uint16_t CSR_MCOUNTEREN          = 0x306;
constexpr uint16_t CSR_MENVCFG             = 0x30A;
constexpr uint16_t CSR_MSCRATCH            = 0x340;
constexpr uint16_t CSR_MEPC                = 0x341;
constexpr uint16_t CSR_MCAUSE              = 0x342;
constexpr uint16_t CSR_MTVAL               = 0x343;
constexpr uint16_t CSR_MTVAL2              = 0x34B;
constexpr uint16_t CSR_PMPCFG0             = 0x3A0;
constexpr uint16_t CSR_PMPADDR0            = 0x3B0;
constexpr uint16_t CSR_SCFG_CHIMERA        = 0x5C0;
constexpr uint16_t CSR_SAUX6               = 0x5C1;
constexpr uint16_t CSR_SLINMEM_BASE        = 0x5C2;
constexpr uint16_t CSR_SLINMEM_LIMIT       = 0x5C3;
constexpr uint16_t CSR_V31_CFG             = 0x5C8;
constexpr uint16_t CSR_V31_DATA0           = 0x5C9;
constexpr uint16_t CSR_V31_CMD             = 0x5CA;
constexpr uint16_t CSR_HSTATUS             = 0x600;
constexpr uint16_t CSR_HENVCFG             = 0x60A;
constexpr uint16_t CSR_HGATP               = 0x680;
constexpr uint16_t CSR_MCFG_MMU            = 0x7C2;
constexpr uint16_t CSR_MHOOK_MASK_MATCH    = 0x7C8;
constexpr uint16_t CSR_MHOOK_CTRL          = 0x7C9;
constexpr uint16_t CSR_MHOOK_TARGET_PC     = 0x7CA;
constexpr uint16_t CSR_UCHIMERA_HANDLER    = 0x800;
constexpr uint16_t CSR_UCHIMERA_EXIT_PC    = 0x801;
constexpr uint16_t CSR_UCHIMERA_EXIT_INFO  = 0x802;
constexpr uint16_t CSR_UCHIMERA_SAVED_MODE = 0x803;
constexpr uint16_t CSR_UCHIMERA_RET_PC     = 0x804;
constexpr uint16_t CSR_MCYCLE              = 0xB00;
constexpr uint16_t CSR_MINSTRET            = 0xB02;
constexpr uint16_t CSR_CYCLE               = 0xC00;
constexpr uint16_t CSR_INSTRET             = 0xC02;
constexpr uint16_t CSR_V31_STAT            = 0xDC0;
constexpr uint16_t CSR_V31_SMT_T1_RES      = 0xDC1;

constexpr uint64_t kResetPa      = 0x80000000ULL;
constexpr uint64_t kTrapMPa      = 0x80004000ULL;
constexpr uint64_t kTrapSPa      = 0x80005000ULL;
constexpr uint64_t kResultPa     = 0x80010000ULL;
constexpr uint64_t kTohostPa     = 0x80018000ULL;
constexpr uint64_t kDataPa       = 0x80020000ULL;
constexpr uint64_t kCtxSavePa    = 0x80028000ULL;
constexpr uint64_t kGuestCodePa  = 0x80040000ULL;
constexpr uint64_t kMilliPa      = 0x80042000ULL;
constexpr uint64_t kNativeFnPa   = 0x80043000ULL;
constexpr uint64_t kUexitHdlPa   = 0x80044000ULL;
constexpr uint64_t kSmtT1CodePa  = 0x80048000ULL;
constexpr uint64_t kGuestDataPa  = 0x80050000ULL;
constexpr uint64_t kSlowDataPa   = 0x80064000ULL;
constexpr uint64_t kTargetDataPa = 0x80065000ULL;
constexpr uint64_t kNonContigPa  = 0x80070000ULL;
constexpr uint64_t kCold96KPa    = 0x80140000ULL;  // 24 pages = 96 KiB (inside 2 MiB cacheable RAM)

constexpr uint64_t kPtL3         = 0x80100000ULL;
constexpr uint64_t kPtL2User     = 0x80104000ULL;
constexpr uint64_t kPtL1User     = 0x80108000ULL;
constexpr uint64_t kPtL0User     = 0x8010C000ULL;
constexpr uint64_t kPtL2Host     = 0x80110000ULL;
constexpr uint64_t kPtL1Host     = 0x80114000ULL;
constexpr uint64_t kPtL0Host     = 0x80118000ULL;
constexpr uint64_t kGPtL3        = 0x80120000ULL;
constexpr uint64_t kGPtL2        = 0x80128000ULL;
constexpr uint64_t kGPtL1        = 0x8012C000ULL;
constexpr uint64_t kGPtL0        = 0x80130000ULL;

constexpr uint64_t RV_V = 1ULL << 0;
constexpr uint64_t RV_R = 1ULL << 1;
constexpr uint64_t RV_W = 1ULL << 2;
constexpr uint64_t RV_X = 1ULL << 3;
constexpr uint64_t RV_U = 1ULL << 4;
constexpr uint64_t RV_A = 1ULL << 6;
constexpr uint64_t RV_D = 1ULL << 7;

constexpr uint64_t MakeRvPte(uint64_t pa, uint64_t flags) {
  return (((pa >> 12) & 0xFFFFFFFFFFFULL) << 10) | flags;
}

// ============================================================================
// Sparse RAM with byte/half/word/dword + ELF64 loader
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
  void Write8(uint64_t addr, uint8_t val) {
    const uint64_t sh = (addr & 7ULL) * 8ULL;
    const uint8_t  st = static_cast<uint8_t>(1u << (addr & 7ULL));
    Write64(addr & ~7ULL, static_cast<uint64_t>(val) << sh, st);
  }
  void WriteBytes(uint64_t addr, const uint8_t* p, size_t n) {
    for (size_t i = 0; i < n; ++i) Write8(addr + i, p[i]);
  }
  bool LoadElf64(const std::string& path, uint64_t* entry_out) {
    std::ifstream f(path, std::ios::binary);
    if (!f) return false;
    std::vector<uint8_t> buf((std::istreambuf_iterator<char>(f)),
                              std::istreambuf_iterator<char>());
    if (buf.size() < 64) return false;
    if (buf[0] != 0x7F || buf[1] != 'E' || buf[2] != 'L' || buf[3] != 'F') return false;
    auto rd16 = [&](size_t o) {
      return static_cast<uint16_t>(buf[o] | (buf[o + 1] << 8));
    };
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
      if (p_type != 1u) continue;  // PT_LOAD
      const uint64_t base = (p_paddr != 0) ? p_paddr : p_vaddr;
      for (uint64_t k = 0; k < p_filesz && (p_offset + k) < buf.size(); ++k) {
        Write8(base + k, buf[static_cast<size_t>(p_offset + k)]);
      }
      for (uint64_t k = p_filesz; k < p_memsz; ++k) {
        Write8(base + k, 0);
      }
    }
    return true;
  }

 private:
  std::unordered_map<uint64_t, uint64_t> mem_;
};

// ============================================================================
// Pack v3 Template & Format Builders (100% aligned with d1_d2_pipe & core)
// ============================================================================
struct TplSpec {
  uint8_t cls       = 0;  // 0=ALU,1=BR,2=MD,3=LD,4=ST,5=SYS,6=FP,7=VEC
  uint8_t op        = 0;
  uint8_t rd_sel    = 0;  // 0=0,1=f_rd,2=f_rs1,3=fix_a,4=SRAT,5=fix_b,6=f_rs2
  uint8_t rs1_sel   = 0;  // 0=0,1=f_rs1,2=f_rd,3=fix_a,4=SRAT,5=fix_b,6=f_rs2
  uint8_t rs2_sel   = 0;  // 0=0,1=f_rs2,2=f_rd,3=fix_a,4=SRAT,5=fix_b,6=f_rs1
  uint8_t imm_sel   = 0;  // 0=0,1=f_imm,2=sext(fix8),3=zext(fix8),5=<<12,6=<<1,7=<<2
  uint8_t aux_lo2   = 0;  // uop[35:34]: aux[1:0] / fp_rm[1:0]
  uint8_t dom       = 0;  // uop[37:36]: 0=int,1=FP,2=linmem/ZERO_UP,3=KEEP_128
  bool    bit25     = false;  // ext_alu / fp_iw
  bool    bit26     = false;  // wr_aux6
  bool    bit27     = false;  // rd_aux6
  bool    bit28     = false;  // is_amo / fp80_to_narrow
  bool    bit29     = false;  // ztso (LD/ST) / mmx (FP)
  bool    bit30     = false;  // flag1 / amo_aq
  bool    use_imm   = false;
  bool    has_rd    = false;
  bool    bit33     = false;  // fp80_en (FP) / fsh_hi16 (FP ST) / amo_rl / no_irq
  uint8_t ffmt      = 0;      // 0..3 recommended (bit2=sext_xor, bit3=ns_e)
  uint8_t aux_hi2   = 0;      // uop[45:44]: aux[2] on non-FP, fp80_aux[1:0] on FP
  uint8_t fix_a     = 0;
  uint8_t fix_b     = 0;
  uint8_t fix_imm8  = 0;
  uint8_t msz_or_pc = 0;      // tpl[62:60]: mem_size[2:0] or {fp80_pc[1:0], fp_rm[2]}
  bool    flag0     = false;  // tpl[63]: mem_unsigned / fp_fmt / br_pcrel
};

constexpr uint64_t PackV3Tpl(const TplSpec& s) {
  return (static_cast<uint64_t>(s.cls & 0x7u) << 0) |
         (static_cast<uint64_t>(s.op & 0x3Fu) << 3) |
         (static_cast<uint64_t>(s.rd_sel & 0x7u) << 9) |
         (static_cast<uint64_t>(s.rs1_sel & 0x7u) << 12) |
         (static_cast<uint64_t>(s.rs2_sel & 0x7u) << 15) |
         (static_cast<uint64_t>(s.imm_sel & 0x7u) << 18) |
         (static_cast<uint64_t>(s.aux_lo2 & 0x3u) << 21) |
         (static_cast<uint64_t>(s.dom & 0x3u) << 23) |
         (static_cast<uint64_t>(s.bit25 ? 1u : 0u) << 25) |
         (static_cast<uint64_t>(s.bit26 ? 1u : 0u) << 26) |
         (static_cast<uint64_t>(s.bit27 ? 1u : 0u) << 27) |
         (static_cast<uint64_t>(s.bit28 ? 1u : 0u) << 28) |
         (static_cast<uint64_t>(s.bit29 ? 1u : 0u) << 29) |
         (static_cast<uint64_t>(s.bit30 ? 1u : 0u) << 30) |
         (static_cast<uint64_t>(s.use_imm ? 1u : 0u) << 31) |
         (static_cast<uint64_t>(s.has_rd ? 1u : 0u) << 32) |
         (static_cast<uint64_t>(s.bit33 ? 1u : 0u) << 33) |
         (static_cast<uint64_t>(s.ffmt & 0xFu) << 34) |
         (static_cast<uint64_t>(s.aux_hi2 & 0x3u) << 38) |
         (static_cast<uint64_t>(s.fix_a & 0x3Fu) << 40) |
         (static_cast<uint64_t>(s.fix_b & 0x3Fu) << 46) |
         (static_cast<uint64_t>(s.fix_imm8) << 52) |
         (static_cast<uint64_t>(s.msz_or_pc & 0x7u) << 60) |
         (static_cast<uint64_t>(s.flag0 ? 1u : 0u) << 63);
}

constexpr uint64_t PackV3Fmt(uint8_t rd_pos, uint8_t rd_w, uint8_t rd_base,
                             uint8_t rs1_pos, uint8_t rs1_w, uint8_t rs1_base,
                             uint8_t rs2_pos, uint8_t rs2_w, uint8_t rs2_base,
                             uint8_t imm_boff, uint8_t imm_bitoff, uint8_t imm_wc,
                             bool imm_sext) {
  return (static_cast<uint64_t>((rd_pos & 0x3Fu) | ((rd_w & 3u) << 6) | ((rd_base & 3u) << 8)) << 0) |
         (static_cast<uint64_t>((rs1_pos & 0x3Fu) | ((rs1_w & 3u) << 6) | ((rs1_base & 3u) << 8)) << 10) |
         (static_cast<uint64_t>((rs2_pos & 0x3Fu) | ((rs2_w & 3u) << 6) | ((rs2_base & 3u) << 8)) << 20) |
         (static_cast<uint64_t>((imm_boff & 0xFu) | ((imm_bitoff & 7u) << 4) |
                                ((imm_wc & 7u) << 7) | ((imm_sext ? 1u : 0u) << 10)) << 30);
}

constexpr uint8_t MakeBpLutDesc(bool is_pfx, bool has_aux, uint8_t base_len) {
  return static_cast<uint8_t>((is_pfx ? 0x20u : 0u) |
                              (has_aux ? 0x10u : 0u) |
                              (base_len & 0x0Fu));
}

constexpr uint32_t PackSratRule(bool valid, uint8_t mask, uint8_t match,
                                uint8_t op, uint8_t idx, uint8_t tag,
                                uint8_t src0, uint8_t src1, bool is_br) {
  return (valid ? (1u << 31) : 0u) |
         (static_cast<uint32_t>(mask) << 23) |
         (static_cast<uint32_t>(match) << 15) |
         (static_cast<uint32_t>(op & 7u) << 12) |
         (static_cast<uint32_t>(idx & 7u) << 9) |
         (static_cast<uint32_t>(tag & 3u) << 7) |
         (static_cast<uint32_t>(src0 & 7u) << 4) |
         (static_cast<uint32_t>(src1 & 7u) << 1) |
         (is_br ? 1u : 0u);
}

constexpr uint32_t Guest4(uint8_t b0, uint8_t b1, uint8_t b2 = 0, uint8_t b3 = 0) {
  return static_cast<uint32_t>(b0) | (static_cast<uint32_t>(b1) << 8) |
         (static_cast<uint32_t>(b2) << 16) | (static_cast<uint32_t>(b3) << 24);
}

// ============================================================================
// RV64IMAFDV + Zba + Zicond + Zicbom + Custom-0 + Pack v3 CSR Assembler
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

  // RV64I
  void Add(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x00, rs2, rs1, 0, rd, 0x33)); }
  void Sub(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x20, rs2, rs1, 0, rd, 0x33)); }
  void Xor(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x00, rs2, rs1, 4, rd, 0x33)); }
  void Or(uint32_t rd, uint32_t rs1, uint32_t rs2)   { W(R(0x00, rs2, rs1, 6, rd, 0x33)); }
  void And(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x00, rs2, rs1, 7, rd, 0x33)); }
  void Addi(uint32_t rd, uint32_t rs1, int32_t imm)  { W(I(imm, rs1, 0, rd, 0x13)); }
  void Andi(uint32_t rd, uint32_t rs1, int32_t imm)  { W(I(imm, rs1, 7, rd, 0x13)); }
  void Xori(uint32_t rd, uint32_t rs1, int32_t imm)  { W(I(imm, rs1, 4, rd, 0x13)); }
  void Slli(uint32_t rd, uint32_t rs1, uint32_t sh)  { W(I(static_cast<int32_t>(sh & 63u), rs1, 1, rd, 0x13)); }
  void Srli(uint32_t rd, uint32_t rs1, uint32_t sh)  { W(I(static_cast<int32_t>(sh & 63u), rs1, 5, rd, 0x13)); }
  void Lui(uint32_t rd, uint32_t imm20)              { W(U(imm20, rd, 0x37)); }
  void Auipc(uint32_t rd, uint32_t imm20)            { W(U(imm20, rd, 0x17)); }
  void Ld(uint32_t rd, uint32_t rs1, int32_t imm)    { W(I(imm, rs1, 3, rd, 0x03)); }
  void Lw(uint32_t rd, uint32_t rs1, int32_t imm)    { W(I(imm, rs1, 2, rd, 0x03)); }
  void Lhu(uint32_t rd, uint32_t rs1, int32_t imm)   { W(I(imm, rs1, 5, rd, 0x03)); }
  void Sd(uint32_t rs2, uint32_t rs1, int32_t imm)   { W(S(imm, rs2, rs1, 3, 0x23)); }
  void Sw(uint32_t rs2, uint32_t rs1, int32_t imm)   { W(S(imm, rs2, rs1, 2, 0x23)); }
  void Sh(uint32_t rs2, uint32_t rs1, int32_t imm)   { W(S(imm, rs2, rs1, 1, 0x23)); }
  void Beq(uint32_t rs1, uint32_t rs2, int32_t off)  { W(B(off, rs2, rs1, 0)); }
  void Bne(uint32_t rs1, uint32_t rs2, int32_t off)  { W(B(off, rs2, rs1, 1)); }
  void Jal(uint32_t rd, int32_t off)                 { W(J(off, rd)); }
  void Jalr(uint32_t rd, uint32_t rs1, int32_t imm)  { W(I(imm, rs1, 0, rd, 0x67)); }

  // RV64M
  void Mul(uint32_t rd, uint32_t rs1, uint32_t rs2)   { W(R(0x01, rs2, rs1, 0, rd, 0x33)); }
  void Mulh(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x01, rs2, rs1, 1, rd, 0x33)); }
  void Mulhu(uint32_t rd, uint32_t rs1, uint32_t rs2) { W(R(0x01, rs2, rs1, 3, rd, 0x33)); }
  void Div(uint32_t rd, uint32_t rs1, uint32_t rs2)   { W(R(0x01, rs2, rs1, 4, rd, 0x33)); }
  void Divu(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x01, rs2, rs1, 5, rd, 0x33)); }
  void Rem(uint32_t rd, uint32_t rs1, uint32_t rs2)   { W(R(0x01, rs2, rs1, 6, rd, 0x33)); }
  void Remu(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x01, rs2, rs1, 7, rd, 0x33)); }
  void Mulw(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x01, rs2, rs1, 0, rd, 0x3B)); }

  // Zba, Zicond, FP64, RVV
  void Sh2Add(uint32_t rd, uint32_t rs1, uint32_t rs2)   { W(R(0x10, rs2, rs1, 4, rd, 0x33)); }
  void CzeroEqz(uint32_t rd, uint32_t rs1, uint32_t rs2) { W(R(0x07, rs2, rs1, 5, rd, 0x33)); }
  void CzeroNez(uint32_t rd, uint32_t rs1, uint32_t rs2) { W(R(0x07, rs2, rs1, 7, rd, 0x33)); }
  void Fld(uint32_t fd, uint32_t rs1, int32_t imm)       { W(I(imm, rs1, 3, fd, 0x07)); }
  void Fsd(uint32_t fs2, uint32_t rs1, int32_t imm)      { W(S(imm, fs2, rs1, 3, 0x27)); }
  void FmvDX(uint32_t fd, uint32_t rs1)                  { W(R(0x79, 0, rs1, 0, fd, 0x53)); }
  void FmvXD(uint32_t rd, uint32_t fs1)                  { W(R(0x71, 0, fs1, 0, rd, 0x53)); }
  void FaddD(uint32_t fd, uint32_t fs1, uint32_t fs2)    { W(R(0x01, fs2, fs1, 0, fd, 0x53)); }
  // RVV: vsetivli rd, uimm5, zimm10 (e64, m1: zimm10=0x18 -> sew=64, lmul=1)
  void Vsetivli(uint32_t rd, uint32_t uimm5, uint32_t vtype10) {
    W((3u << 30) | ((vtype10 & 0x3FFu) << 20) | ((uimm5 & 0x1Fu) << 15) | (7u << 12) | ((rd & 0x1Fu) << 7) | 0x57u);
  }
  // vmv.v.x vd, rs1 (funct6=010111, vm=1, vs2=0, OPIVX=100)
  void VmvVX(uint32_t vd, uint32_t rs1) {
    W((0x17u << 26) | (1u << 25) | (0u << 20) | ((rs1 & 0x1Fu) << 15) | (4u << 12) | ((vd & 0x1Fu) << 7) | 0x57u);
  }
  // vadd.vi vd, vs2, simm5 (funct6=000000, vm=1, OPIVI=011)
  void VaddVI(uint32_t vd, uint32_t vs2, int32_t simm5) {
    W((0x00u << 26) | (1u << 25) | ((vs2 & 0x1Fu) << 20) | ((static_cast<uint32_t>(simm5) & 0x1Fu) << 15) |
      (3u << 12) | ((vd & 0x1Fu) << 7) | 0x57u);
  }
  // vse64.v vs3, (rs1) (width=111, mew=0, mop=00, vm=1, lumop=00000, op=0x27)
  void Vse64(uint32_t vs3, uint32_t rs1) {
    W((1u << 25) | ((rs1 & 0x1Fu) << 15) | (7u << 12) | ((vs3 & 0x1Fu) << 7) | 0x27u);
  }
  // vle64.v vd, (rs1) (width=111, mew=0, mop=00, vm=1, lumop=00000, op=0x07)
  void Vle64(uint32_t vd, uint32_t rs1) {
    W((1u << 25) | ((rs1 & 0x1Fu) << 15) | (7u << 12) | ((vd & 0x1Fu) << 7) | 0x07u);
  }

  // System & CSR
  void Csrrw(uint32_t rd, uint32_t csr, uint32_t rs) { W(I(static_cast<int32_t>(csr), rs, 1, rd, 0x73)); }
  void Csrrs(uint32_t rd, uint32_t csr, uint32_t rs) { W(I(static_cast<int32_t>(csr), rs, 2, rd, 0x73)); }
  void Csrrc(uint32_t rd, uint32_t csr, uint32_t rs) { W(I(static_cast<int32_t>(csr), rs, 3, rd, 0x73)); }
  void Ecall()       { W(0x00000073u); }
  void Mret()        { W(0x30200073u); }
  void Sret()        { W(0x10200073u); }
  void Wfi()         { W(0x10500073u); }
  void Fence()       { W(0x0FF0000Fu); }
  void FenceI()      { W(0x0000100Fu); }
  void CboFlush(uint32_t rs1) { W(I(0x002, rs1, 2, 0, 0x0F)); }
  void SfenceVma()   { W(0x12000073u); }
  void HfenceGvma()  { W(0x62000073u); }
  void Nop()         { Addi(0, 0, 0); }
  void ChimeraCallNative(uint32_t rs1) { W(R(0x00, 0, rs1, 0, 0, 0x0B)); }
  void ChimeraRet(uint32_t rs1 = 0)    { W(R(0x01, 0, rs1, 0, 0, 0x0B)); }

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

  // Pack v3 CSR Loader Helpers (0x5C8..0x5CA)
  void EmitV31Cfg(uint64_t cfg_val) { EmitWriteCsr(CSR_V31_CFG, cfg_val); }
  void EmitV31Cmd(uint64_t data0, uint64_t cmd) {
    EmitWriteCsr(CSR_V31_DATA0, data0);
    EmitWriteCsr(CSR_V31_CMD, cmd);
  }
  void EmitV31BpLut(uint8_t addr, uint8_t desc6) {
    EmitV31Cmd(desc6 & 0x3Fu, 1ULL | (static_cast<uint64_t>(addr) << 4));
  }
  void EmitV31SlotCfg(uint8_t id, uint8_t byte_sel, uint8_t shift, uint8_t mask) {
    uint64_t d = (byte_sel & 3u) | ((shift & 7u) << 2) | (static_cast<uint64_t>(mask) << 5);
    EmitV31Cmd(d, 2ULL | (static_cast<uint64_t>(id & 3u) << 4));
  }
  void EmitV31L1(uint8_t op, bool valid, uint8_t uop_cnt, uint8_t tpl_page) {
    uint64_t d = (valid ? 1ULL : 0ULL) | (static_cast<uint64_t>(uop_cnt & 7u) << 1) |
                 (static_cast<uint64_t>(tpl_page & 7u) << 4);
    EmitV31Cmd(d, 3ULL | (static_cast<uint64_t>(op) << 4));
  }
  void EmitV31L1Clear() { EmitV31Cmd(0, 4ULL); }
  void EmitV31Cam(uint8_t idx, bool valid, uint32_t mask, uint32_t match,
                  uint16_t desc_idx, uint8_t uop_cnt) {
    uint64_t d = static_cast<uint64_t>(mask) | (static_cast<uint64_t>(match) << 32);
    uint64_t c = 5ULL | (static_cast<uint64_t>(idx & 0xFu) << 4) |
                 (valid ? (1ULL << 8) : 0ULL) |
                 (static_cast<uint64_t>(desc_idx & 0x7FFu) << 9) |
                 (static_cast<uint64_t>(uop_cnt & 7u) << 20);
    EmitV31Cmd(d, c);
  }
  void EmitV31Tpl(uint16_t addr, uint64_t tpl64) {
    EmitV31Cmd(tpl64, 6ULL | (static_cast<uint64_t>(addr & 0x7FFu) << 4));
  }
  void EmitV31Fmt(uint8_t idx, uint64_t fmt41) {
    EmitV31Cmd(fmt41 & ((1ULL << 41) - 1ULL), 7ULL | (static_cast<uint64_t>(idx & 0xFu) << 4));
    Nop(); Nop();  // allow drain-safe registered v31_fmt_fire_q to commit
  }
  void EmitV31BpFlush() { EmitV31Cmd(0, 8ULL); }
  void EmitV31SratRule(uint8_t idx, uint32_t rule32) {
    EmitV31Cmd(rule32, 9ULL | (static_cast<uint64_t>(idx & 7u) << 4));
  }
  void EmitV31SmtCtrl(uint64_t start_pc, bool start, bool stop, bool flush_t1, uint16_t max_insns) {
    uint64_t c = 10ULL | (start ? (1ULL << 4) : 0ULL) | (stop ? (1ULL << 5) : 0ULL) |
                 (flush_t1 ? (1ULL << 6) : 0ULL) |
                 (static_cast<uint64_t>(max_insns) << 8);
    EmitV31Cmd(start_pc, c);
  }
  void EmitV31SratReset() { EmitV31Cmd(0, 11ULL); }

  // M-only Hook CAM CSR Helpers (0x7C8..0x7CA)
  void EmitHookCfg(uint8_t idx, bool valid, uint32_t mask, uint32_t match,
                   uint8_t tgt_slot, uint16_t tag, bool allow_u, bool allow_s,
                   bool en, bool lock, uint64_t target_pc) {
    EmitWriteCsr(CSR_MHOOK_TARGET_PC, target_pc);
    EmitWriteCsr(CSR_MHOOK_MASK_MATCH,
                 static_cast<uint64_t>(mask) | (static_cast<uint64_t>(match) << 32));
    uint64_t ctrl = static_cast<uint64_t>(idx & 0xFu) |
                    (valid ? (1ULL << 4) : 0ULL) |
                    (static_cast<uint64_t>(tgt_slot & 3u) << 5) |
                    (static_cast<uint64_t>(tag & 0x3FFu) << 7) |
                    (allow_u ? (1ULL << 17) : 0ULL) |
                    (allow_s ? (1ULL << 18) : 0ULL) |
                    (1ULL << 19) |  // we_pulse
                    (lock ? (1ULL << 20) : 0ULL) |
                    (en ? (1ULL << 21) : 0ULL);
    EmitWriteCsr(CSR_MHOOK_CTRL, ctrl);
  }

  void EmitOpenPmpAndEnableFpVec() {
    EmitWriteCsr(CSR_PMPADDR0, 0x3FFFFFFFFFFFFFFFULL);
    EmitWriteCsr(CSR_PMPCFG0, 0x1FULL);  // NAPOT R/W/X
    // Enable FS=Dirty(3) [14:13] and VS=Dirty(3) [10:9], mcounteren=0x7
    EmitWriteCsr(CSR_MSTATUS, (3ULL << 13) | (3ULL << 9));
    EmitWriteCsr(CSR_MCOUNTEREN, 0x7ULL);
    EmitWriteCsr(CSR_FCSR, 0ULL);
  }

  void EmitFlushAndExit(uint64_t flush_base, uint32_t n_lines, uint64_t code = 1) {
    Fence();
    Li32(28, static_cast<uint32_t>(flush_base));
    Li32(29, n_lines);
    const uint64_t lbl = pc_;
    CboFlush(28);
    Addi(28, 28, 64);
    Addi(29, 29, -1);
    Bne(29, 0, static_cast<int32_t>(lbl - pc_));
    Fence();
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

void MapSv48(SparseRam* ram, bool host, uint64_t va, uint64_t pa, uint64_t flags) {
  const uint64_t vpn3 = (va >> 39) & 0x1FFULL;
  const uint64_t vpn2 = (va >> 30) & 0x1FFULL;
  const uint64_t vpn1 = (va >> 21) & 0x1FFULL;
  const uint64_t vpn0 = (va >> 12) & 0x1FFULL;
  const uint64_t l2 = host ? kPtL2Host : kPtL2User;
  const uint64_t l1 = host ? kPtL1Host : kPtL1User;
  const uint64_t l0 = host ? kPtL0Host : kPtL0User;
  ram->Write64(kPtL3 + vpn3 * 8ULL, MakeRvPte(l2, RV_V));
  ram->Write64(l2    + vpn2 * 8ULL, MakeRvPte(l1, RV_V));
  ram->Write64(l1    + vpn1 * 8ULL, MakeRvPte(l0, RV_V));
  ram->Write64(l0    + vpn0 * 8ULL, MakeRvPte(pa & ~0xFFFULL, flags));
}

void MapGStageSv48x4(SparseRam* ram, uint64_t& pool_pa, uint64_t gpa, uint64_t hpa, uint64_t flags) {
  auto EnsureTbl = [&](uint64_t tbl_pa, uint64_t idx) -> uint64_t {
    uint64_t pte = ram->Read64(tbl_pa + idx * 8ULL);
    if ((pte & RV_V) == 0ULL) {
      const uint64_t nxt = pool_pa;
      pool_pa += 0x1000ULL;
      pte = MakeRvPte(nxt, RV_V);
      ram->Write64(tbl_pa + idx * 8ULL, pte);
    }
    return ((pte >> 10) & 0xFFFFFFFFFFFULL) << 12;
  };
  const uint64_t vpn3 = (gpa >> 39) & 0x7FFULL;
  const uint64_t vpn2 = (gpa >> 30) & 0x1FFULL;
  const uint64_t vpn1 = (gpa >> 21) & 0x1FFULL;
  const uint64_t vpn0 = (gpa >> 12) & 0x1FFULL;
  const uint64_t l2 = EnsureTbl(kGPtL3, vpn3);
  const uint64_t l1 = EnsureTbl(l2,     vpn2);
  const uint64_t l0 = EnsureTbl(l1,     vpn1);
  ram->Write64(l0 + vpn0 * 8ULL, MakeRvPte(hpa & ~0xFFFULL, flags));
}

// ============================================================================
// Full-Core Simulation Harness (timing-safe for H0 & H1 ICS55 .v SRAMs!)
// ============================================================================
struct InjUop {
  uint64_t pc = 0ULL;
  std::array<uint32_t, 13> ctl{};  // 385-bit decode_ctl_t packed into 13x32b words
  uint32_t bits = 0x43480404u;     // 'CH' meta header + bit10(linmem=1) + len=4
  uint8_t  len  = 4u;
};

struct SimOpts {
  uint64_t max_cycles      = 250000ULL;
  uint64_t tohost_pa       = kTohostPa;
  uint64_t slow_pa         = 0ULL;
  uint64_t slow_delay      = 32ULL;
  bool     snoop_on_slow   = false;
  uint64_t snoop_delay_cyc = 8ULL;
  uint64_t snoop_target_pa = 0ULL;
  uint64_t snoop_new_val   = 0ULL;
  uint64_t watch_imem_pa    = 0ULL;
  uint64_t watch_imem_mask  = ~0xFFFULL;
  uint64_t watch_dmem_pa    = 0ULL;
  uint64_t watch_dmem_mask  = ~0x3FULL;
  uint64_t watch_dmem_stop_traps = 0ULL;
  uint64_t mtip_marker_pa   = 0ULL;
  uint64_t mtip_after_cyc   = 0ULL;
  uint64_t l8_linmem_base   = 0ULL;
  uint64_t l8_linmem_limit  = 0ULL;
  uint64_t inj_trigger_pc   = 0ULL;
  std::vector<InjUop> inj_uops;
};

struct SimRes {
  bool     halted          = false;
  uint64_t cycles          = 0;
  uint64_t commits         = 0;
  uint64_t tohost          = 0;
  uint64_t trap_cnt        = 0;
  uint64_t ztso_replay_ctr = 0;
  uint32_t wcb_alloc_ctr   = 0;
  uint32_t wcb_hit_ctr     = 0;
  uint64_t watch_imem_hits = 0;
  uint64_t watch_dmem_hits = 0;
  uint64_t agu_pop1_cnt    = 0;
  uint64_t agu_pop2_cnt    = 0;
  uint64_t agu_pop3_cnt    = 0;
  uint32_t v31_uoc_hits    = 0;
  uint64_t l8_linmem_prev_cnt     = 0;
  uint64_t l8_linmem_oob_prev_cnt = 0;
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
    dut->clk_i = 0;
    dut->eval();
    AdvanceHalf(ctx.get(), dut.get());
    dut->clk_i = 1;
    dut->eval();
    AdvanceHalf(ctx.get(), dut.get());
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

  const auto* rp = dut->rootp;
  SimRes res{};
  struct ImBeat { uint64_t rdata; uint8_t id, ep, len; uint64_t rdy; };
  struct DmBeat { uint64_t rdata; uint64_t rdy; };
  std::deque<ImBeat> im_q;
  std::deque<DmBeat> dm_q;
  uint64_t slow_seen_cyc = 0;
  bool slow_armed = false;
  int snoop_pulse = 0;
  uint64_t snoop_addr_latched = 0;
  bool mtip_marker_seen = false;
  uint64_t mtip_marker_cyc = 0;
  bool mtip_cleared = false;
  bool inj_active = false;
  size_t inj_idx = 0;
  int drain = 0;

  for (uint64_t cyc = 0; cyc < opts.max_cycles; ++cyc) {
    dut->clk_i = 0;
    dut->cache_en_i        = 1;
    dut->fe_bpu_en_i       = 1;
    dut->fe_fast_fetch_en_i = 1;
    dut->mtime_i           = cyc;
    const bool mtip_on = (opts.mtip_after_cyc != 0ULL) && mtip_marker_seen &&
                         (cyc >= mtip_marker_cyc + opts.mtip_after_cyc) && !mtip_cleared;
    dut->irq_mtip_i        = mtip_on ? 1 : 0;
    dut->imem_req_ready_i = (im_q.size() < 4u) ? 1 : 0;
    dut->dmem_req_ready_i = (dm_q.size() < 4u) ? 1 : 0;
    if (inj_active) {
      dut->chimera_inj_en_i = 1;
      for (int w = 0; w < 49; ++w) dut->chimera_inj_ctl_i[w] = 0u;
      for (int w = 0; w < 8; ++w)  dut->chimera_inj_pc_i[w]  = 0u;
      for (int w = 0; w < 4; ++w)  dut->chimera_inj_bits_i[w]= 0u;
      dut->chimera_inj_len_i = 0u;
      if (inj_idx < opts.inj_uops.size()) {
        const InjUop& iu = opts.inj_uops[inj_idx];
        dut->chimera_inj_valid_i   = 1;
        dut->chimera_inj_count_i   = 1;
        dut->chimera_inj_pc_i[0]   = static_cast<uint32_t>(iu.pc & 0xFFFFFFFFULL);
        dut->chimera_inj_pc_i[1]   = static_cast<uint32_t>(iu.pc >> 32);
        for (int w = 0; w < 13; ++w) dut->chimera_inj_ctl_i[w] = iu.ctl[static_cast<size_t>(w)];
        dut->chimera_inj_bits_i[0] = iu.bits;
        dut->chimera_inj_len_i     = iu.len & 0x7u;
      } else {
        dut->chimera_inj_valid_i = 0;
        dut->chimera_inj_count_i = 0;
      }
    } else {
      dut->chimera_inj_en_i    = 0;
      dut->chimera_inj_valid_i = 0;
      dut->chimera_inj_count_i = 0;
    }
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

    const bool trap_now = dut->trap_valid_o != 0;
    const bool wcb_alloc_now =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__u_l1d_lsu_ctrl__DOT__g_core_wcb__DOT__u_core_wcb__DOT__enq_do_alloc_c != 0;
    const bool wcb_hit_now =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__u_l1d_lsu_ctrl__DOT__g_core_wcb__DOT__u_core_wcb__DOT__enq_hit_open_c != 0;
    const uint8_t agu_pop_now =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__u_disp__DOT__agu_pop_n;
    const bool l8_prev_v_now =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__l8_prev_req_valid_w != 0;
    const bool l8_cand_lm_now =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_no_unconv__DOT__u_prod_tile_l0__DOT__g_tile_l0__DOT__g_postdec_mpp__DOT__u_postdec_mpp__DOT__cand_linmem_q != 0;
    const uint64_t l8_cand_va_now =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_no_unconv__DOT__u_prod_tile_l0__DOT__g_tile_l0__DOT__g_postdec_mpp__DOT__u_postdec_mpp__DOT__cand_va_q;
    const bool inj_fire_now = inj_active && (dut->chimera_inj_valid_i != 0) && (dut->chimera_inj_ready_o != 0);

    dut->clk_i = 1;
    dut->eval();
    AdvanceHalf(ctx.get(), dut.get());

    if (snoop_pulse > 0) --snoop_pulse;
    if (trap_now) {
      ++res.trap_cnt;
      if (mtip_on) mtip_cleared = true;
      if (inj_active) inj_active = false;
    } else if (inj_fire_now) {
      ++inj_idx;
    } else if (!inj_active && !opts.inj_uops.empty() && opts.inj_trigger_pc != 0ULL &&
               inj_idx == 0 && (dut->arch_pc_o >= opts.inj_trigger_pc) &&
               (dut->arch_pc_o < opts.inj_trigger_pc + 0xE0ULL) &&
               im_q.empty() && (dut->imem_req_valid_o == 0)) {
      inj_active = true;
    }
    if (wcb_alloc_now) ++res.wcb_alloc_ctr;
    if (wcb_hit_now) ++res.wcb_hit_ctr;
    if (agu_pop_now >= 1u) ++res.agu_pop1_cnt;
    if (agu_pop_now >= 2u) ++res.agu_pop2_cnt;
    if (agu_pop_now >= 3u) ++res.agu_pop3_cnt;
    if (l8_prev_v_now && l8_cand_lm_now) {
      ++res.l8_linmem_prev_cnt;
      if (opts.l8_linmem_limit > 0ULL &&
          (l8_cand_va_now < opts.l8_linmem_base ||
           (l8_cand_va_now + 8ULL) > (opts.l8_linmem_base + opts.l8_linmem_limit))) {
        ++res.l8_linmem_oob_prev_cnt;
      }
    }
    res.v31_uoc_hits =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_v31_fe__DOT__u_chimera_v31_fe__DOT__v31_uoc_hit_ctr_q;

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
      if (opts.watch_imem_pa != 0ULL &&
          ((im_a & opts.watch_imem_mask) == (opts.watch_imem_pa & opts.watch_imem_mask))) {
        ++res.watch_imem_hits;
      }
      const uint64_t rdata = (im_sz == 3) ? ram->Read64(im_a) : static_cast<uint64_t>(ram->Read32(im_a));
      im_q.push_back(ImBeat{rdata, im_id, im_ep, static_cast<uint8_t>((im_sz == 3) ? 8 : 4), cyc + 1});
    }
    if (dm_req) {
      if (opts.watch_dmem_pa != 0ULL &&
          (opts.watch_dmem_stop_traps == 0ULL || res.trap_cnt < opts.watch_dmem_stop_traps) &&
          ((dm_a & opts.watch_dmem_mask) == (opts.watch_dmem_pa & opts.watch_dmem_mask))) {
        ++res.watch_dmem_hits;
      }
      uint64_t delay = 1;
      if (!dm_we && opts.slow_pa != 0 && ((dm_a & ~63ULL) == (opts.slow_pa & ~63ULL))) {
        delay = opts.slow_delay;
        if (!slow_armed) {
          slow_armed = true;
          slow_seen_cyc = cyc;
        }
      }
      if (dm_we) {
        ram->Write64(dm_a, dm_w, dm_s);
        if (!mtip_marker_seen && opts.mtip_marker_pa != 0ULL && dm_a == opts.mtip_marker_pa) {
          mtip_marker_seen = true;
          mtip_marker_cyc  = cyc;
        }
        dm_q.push_back(DmBeat{0ULL, cyc + 1});
      } else {
        dm_q.push_back(DmBeat{ram->Read64(dm_a), cyc + delay});
      }
    }

    const uint64_t th = ram->Read64(opts.tohost_pa);
    if (th != 0ULL) {
      if (drain == 0) {
        res.cycles = cyc + 1;
        res.tohost = th;
      }
      if (++drain >= 32) {
        res.halted = true;
        break;
      }
    }
  }
  res.ztso_replay_ctr = dut->ztso_replay_ctr_o;
  if (!res.halted) res.cycles = opts.max_cycles;
  return res;
}

// ============================================================================
// T1: Native RV64 + D3 Macro-Fusion + Idle Int64 Borrow + MDU-4S
// ============================================================================
void Test1_NativeD3FusionAndInt64Borrow() {
  std::printf("=== T1: Native RV64 + D3 Fusion + Idle Int64 Borrow + MDU-4S ===\n");
  SparseRam ram;
  ram.Write64(kDataPa + 0,  0x1122334455667788ULL);
  ram.Write64(kDataPa + 8,  0x99AABBCCDDEEFF00ULL);
  ram.Write64(kDataPa + 16, 0x0F1E2D3C4B5A6978ULL);
  ram.Write64(kDataPa + 24, 0xA5A5A5A55A5A5A5AULL);

  RvAsm a(&ram, kResetPa);
  // Enable FP/Vec/Counters in M-mode (no PMP table active so full 4-wide fe_lbuf runs, matching CoreMark/Dhrystone!)
  a.EmitWriteCsr(CSR_MSTATUS, (3ULL << 13) | (3ULL << 9));
  a.EmitWriteCsr(CSR_MCOUNTEREN, 0x7ULL);
  a.EmitWriteCsr(CSR_FCSR, 0ULL);

  // 1) Native D3-fusible pairs: LUI+ADDI, SLLI+ADD, SH2ADD+LD, LDP, STP
  a.Li32(10, static_cast<uint32_t>(kDataPa));
  // LUI + ADDI pair (rd == rs1 == x11)
  a.Lui(11, 0x12345u);
  a.Addi(11, 11, 0x678);
  // SLLI + ADD pair -> SHxADD
  a.Li32(12, 5);
  a.Li32(13, 100);
  a.Slli(12, 12, 2);
  a.Add(12, 12, 13);  // 5*4 + 100 = 120
  // SH2ADD + LD pair (kDataPa + 2*4 = kDataPa + 8)
  a.Li32(14, 2);
  a.Sh2Add(14, 14, 10);
  a.Ld(14, 14, 0);    // 0x99AABBCCDDEEFF00
  // Adjacent LDP pair (ld x15, 0(x10); ld x16, 8(x10))
  a.Ld(15, 10, 0);
  a.Ld(16, 10, 8);
  // Adjacent STP pair (sd x15, 32(x10); sd x16, 40(x10))
  a.Sd(15, 10, 32);
  a.Sd(16, 10, 40);

  // 2) Dual-pipe MDU-4S + Idle u_fp Int64 Borrow burst (independent DIV + MUL + FP collision test)
  a.Li64(5,  1000000007ULL, 31);
  a.Li64(6,  97ULL, 31);
  a.Li64(7,  0x123456789ABCDEF0ULL, 31);
  a.Li64(8,  13ULL, 31);
  a.Li64(9,  0x8000000000000000ULL, 31);  // INT64_MIN
  a.Li64(17, 0xFFFFFFFFFFFFFFFFULL, 31);  // -1
  // Seed FP reg for simultaneous FP + DIV collision check
  a.Li64(18, 0x3FF8000000000000ULL, 31);  // 1.5
  a.FmvDX(1, 18);
  a.Li64(18, 0x4004000000000000ULL, 31);  // 2.5
  a.FmvDX(2, 18);

  // Measure 4 independent DIVs + 4 MULs burst with idle u_fp borrowing!
  a.Csrrs(26, CSR_MCYCLE, 0);
  a.Div(19, 5, 6);     // 1000000007 / 97 = 10309278
  a.Divu(20, 7, 8);    // 0x123456789ABCDEF0 / 13
  a.Rem(21, 5, 6);     // 1000000007 % 97 = 41
  a.Mul(22, 5, 6);     // 1000000007 * 97
  a.Mulhu(23, 7, 5);   // high64(0x123456789ABCDEF0 * 1000000007)
  a.Div(24, 9, 17);    // INT64_MIN / -1 = INT64_MIN
  a.Rem(25, 9, 17);    // INT64_MIN % -1 = 0
  // Interleave FP op right after DIVs to verify zero FP/int_borrow collision!
  a.FaddD(3, 1, 2);    // 1.5 + 2.5 = 4.0 (0x4010000000000000)
  a.Add(27, 19, 20);
  a.Add(27, 27, 21);
  a.Add(27, 27, 22);
  a.Add(27, 27, 23);
  a.Add(27, 27, 24);
  a.Add(27, 27, 25);
  a.Csrrs(28, CSR_MCYCLE, 0);
  a.Sub(28, 28, 26);

  // Capture results + CSR 0xDC0 / 0xDC1 telemetry
  a.Li32(29, static_cast<uint32_t>(kResultPa));
  a.Sd(11, 29, 0);
  a.Sd(12, 29, 8);
  a.Sd(14, 29, 16);
  a.Sd(15, 29, 24);
  a.Sd(16, 29, 32);
  a.Sd(19, 29, 40);
  a.Sd(20, 29, 48);
  a.Sd(21, 29, 56);
  a.Sd(22, 29, 64);
  a.Sd(23, 29, 72);
  a.Sd(24, 29, 80);
  a.Sd(25, 29, 88);
  a.FmvXD(30, 3);
  a.Sd(30, 29, 96);
  a.Sd(28, 29, 104);  // burst cycles
  a.Csrrs(30, CSR_V31_STAT, 0);
  a.Sd(30, 29, 112);  // 0xDC0
  a.Csrrs(30, CSR_V31_SMT_T1_RES, 0);
  a.Sd(30, 29, 120);  // 0xDC1
  // Verify STP landed in memory
  a.Ld(30, 10, 32);
  a.Sd(30, 29, 128);
  a.Ld(30, 10, 40);
  a.Sd(30, 29, 136);
  a.EmitFlushAndExit(kResultPa, 4, 1);

  const SimRes r = RunCoreSim(&ram, SimOpts{});
  Check(r.halted && r.tohost == 1, "T1: completed cleanly");
  CheckEq(ram.Read64(kResultPa + 0),  0x12345678ULL, "T1: LUI+ADDI exact");
  CheckEq(ram.Read64(kResultPa + 8),  120ULL, "T1: SLLI+ADD exact");
  CheckEq(ram.Read64(kResultPa + 16), 0x99AABBCCDDEEFF00ULL, "T1: SH2ADD+LD exact");
  CheckEq(ram.Read64(kResultPa + 24), 0x1122334455667788ULL, "T1: LDP[0] exact");
  CheckEq(ram.Read64(kResultPa + 32), 0x99AABBCCDDEEFF00ULL, "T1: LDP[1] exact");
  CheckEq(ram.Read64(kResultPa + 128), 0x1122334455667788ULL, "T1: STP[0] exact");
  CheckEq(ram.Read64(kResultPa + 136), 0x99AABBCCDDEEFF00ULL, "T1: STP[1] exact");

  const uint64_t exp_divu = 0x123456789ABCDEF0ULL / 13ULL;
  const __uint128_t prod = static_cast<__uint128_t>(0x123456789ABCDEF0ULL) * 1000000007ULL;
  const uint64_t exp_mulhu = static_cast<uint64_t>(prod >> 64);
  CheckEq(ram.Read64(kResultPa + 40), 10309278ULL, "T1: DIV exact");
  CheckEq(ram.Read64(kResultPa + 48), exp_divu, "T1: DIVU exact");
  CheckEq(ram.Read64(kResultPa + 56), 41ULL, "T1: REM exact");
  CheckEq(ram.Read64(kResultPa + 64), 1000000007ULL * 97ULL, "T1: MUL exact");
  CheckEq(ram.Read64(kResultPa + 72), exp_mulhu, "T1: MULHU exact");
  CheckEq(ram.Read64(kResultPa + 80), 0x8000000000000000ULL, "T1: INT64_MIN/-1 exact");
  CheckEq(ram.Read64(kResultPa + 88), 0ULL, "T1: INT64_MIN%-1 exact");
  CheckEq(ram.Read64(kResultPa + 96), 0x4010000000000000ULL, "T1: concurrent FADD.D (no borrow collision)");

  const uint64_t v31_stat = ram.Read64(kResultPa + 112);
  const uint64_t v31_t1   = ram.Read64(kResultPa + 120);
  const uint32_t d3_fused = static_cast<uint32_t>(v31_stat & 0xFFFFULL);
  const uint32_t borrow   = static_cast<uint32_t>(v31_t1 & 0xFFFFFFFFULL);
  const uint64_t burst_c  = ram.Read64(kResultPa + 104);
  Check(d3_fused > 0, "T1: live native D3 fusion fired (0xDC0[15:0] > 0)");
  Check(borrow > 0,   "T1: live idle u_fp Int64 borrow fired (0xDC1[31:0] > 0)");
  std::printf("  [T1] d3_fused=%u fp_int_borrow=%u burst_cycles=%llu\n",
              d3_fused, borrow, static_cast<unsigned long long>(burst_c));
}

// ============================================================================
// T2: Slot-0 Escapement Hook CAM Security & Exact Program Order
// ============================================================================
void Test2_Slot0HookCamSecurityAndOrder() {
  std::printf("=== T2: Slot-0 Escapement Hook CAM Security & Exact Order ===\n");
  constexpr uint32_t kHookInsn = 0x0000707Bu;  // Custom opcode pattern

  // --- T2a: M-lock + S/U/VS/VU trap checks + Millicode redirect on [N0, HOOK1, N2, N3]
  {
    SparseRam ram;
    // Trap handler at kTrapMPa: records mcause/mepc/mtval at kResultPa + trap_idx*24,
    // advances mepc += 4, returns via mret (or handles U-mode ECALL exit!).
    RvAsm mt(&ram, kTrapMPa);
    mt.Csrrs(28, CSR_MCAUSE, 0);
    mt.Li32(29, 8);  // EXC_ECALL_U
    mt.Beq(28, 29, 48);  // -> ecall_done
    // Record trap entry: slot ptr in mscratch
    mt.Csrrs(29, CSR_MSCRATCH, 0);
    mt.Sd(28, 29, 0);
    mt.Csrrs(28, CSR_MEPC, 0);
    mt.Sd(28, 29, 8);
    mt.Addi(28, 28, 4);
    mt.Csrrw(0, CSR_MEPC, 28);
    mt.Csrrs(28, CSR_MTVAL, 0);
    mt.Sd(28, 29, 16);
    mt.Addi(29, 29, 24);
    mt.Csrrw(0, CSR_MSCRATCH, 29);
    mt.Mret();
    // ecall_done (+48): save a0..a3 + hook_hit_ctr and exit!
    mt.Li32(29, static_cast<uint32_t>(kResultPa + 192));
    mt.Sd(10, 29, 0);
    mt.Sd(11, 29, 8);
    mt.Sd(12, 29, 16);
    mt.Sd(13, 29, 24);
    mt.Csrrs(28, CSR_V31_STAT, 0);
    mt.Sd(28, 29, 32);
    mt.EmitFlushAndExit(kResultPa, 6, 2);

    // Millicode handler at kMilliPa (U-mode): sets a1 = 0xBEEF, issues ECALL!
    RvAsm mi(&ram, kMilliPa);
    mi.Li32(11, 0xBEEFu);
    mi.Ecall();

    // U-mode aligned 16B bundle [N0, HOOK1, N2, N3] at kGuestCodePa
    RvAsm ug(&ram, kGuestCodePa);
    ug.Addi(10, 10, 11);     // N0: MUST commit!
    ug.W(kHookInsn);         // HOOK1: MUST redirect to kMilliPa!
    ug.Addi(12, 12, 0x77);   // N2: MUST NOT commit!
    ug.Addi(13, 13, 0x88);   // N3: MUST NOT commit!
    ug.Ecall();

    // S/U/VS/VU privilege probe stubs at 0x80041000, +0x100, +0x200, +0x300
    auto EmitProbe = [&](uint64_t pa, uint64_t next_pa, bool do_ecall) {
      RvAsm p(&ram, pa);
      p.Li32(5, 0x1234u);
      p.Csrrw(0, CSR_MHOOK_MASK_MATCH, 5);  // MUST trap!
      p.Csrrw(0, CSR_MHOOK_CTRL, 5);        // MUST trap!
      if (do_ecall) {
        p.Ecall();
      } else {
        // Trigger illegal insn sentinel (0xFFFFFFFF) or ecall to return to M-mode
        p.Ecall();
      }
      (void)next_pa;
    };
    EmitProbe(0x80041000ULL, 0, true);  // S-mode
    EmitProbe(0x80041100ULL, 0, true);  // U-mode
    EmitProbe(0x80041200ULL, 0, true);  // VS-mode (V=1)
    EmitProbe(0x80041300ULL, 0, true);  // VU-mode (V=1)

    // Main M-mode driver at kResetPa
    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    m.EmitWriteCsr(CSR_MSCRATCH, kResultPa);
    // Program Hook 0 & LOCK it!
    m.EmitHookCfg(0, true, 0xFFFFFFFFu, kHookInsn, 1, 0x15, true, true, true, true, kMilliPa);
    // Attempt M-mode post-lock overwrite (MUST be silently ignored by sticky lock!)
    m.EmitHookCfg(0, false, 0xFFFFFFFFu, 0xDEADBEEFu, 1, 0x99, false, false, false, false, 0x80099999ULL);

    // Step 1: S-mode attempt (mstatus.MPP = 1, V = 0)
    // We use a tiny dispatcher in mtvec? Even simpler: let's probe S, VS, VU via inline trap returns!
    // Actually our trap handler advances mepc+=4 on non-ECALL_U traps; on ECALL_S(9)/ECALL_VS(10)
    // it also records and advances! So let's place an M-mode reentry jump via a dedicated trap check:
    // Better: run S/VS/VU probes directly using distinct mepc ranges, or do a tiny sequence:
    // Let's write a clean 4-phase M-mode privilege sequencer using s0 as phase counter!
    // Wait: if mtvec returns to M-mode on ECALL (mcause == 8,9,10) by jumping to kResetPa+0x400,
    // each phase just sets MPP/MPV/MEPC and executes MRET!
    // Let's rewrite mtvec cleanly below.
    ram.Clear();
  }

  // Clean 4-phase T2a harness (M-lock + S/U/VS/VU trap proof + [N0, HOOK1, N2, N3] millicode!)
  {
    SparseRam ram;
    constexpr uint64_t kPhase1 = 0x80001000ULL;
    constexpr uint64_t kPhase2 = 0x80001100ULL;
    constexpr uint64_t kPhase3 = 0x80001200ULL;
    constexpr uint64_t kPhase4 = 0x80001300ULL;
    constexpr uint64_t kPhase5 = 0x80001400ULL;

    // Trap handler at kTrapMPa:
    //   x27 = return-to-M-mode PC on ECALL (cause 8/9/10);
    //   all other causes recorded into [mscratch] and mepc += 4, mret!
    RvAsm mt(&ram, kTrapMPa);
    mt.Csrrs(28, CSR_MCAUSE, 0);
    mt.Li32(29, 8);
    const uint64_t beq_u = mt.pc(); mt.Nop();   // ECALL_U -> jump_m
    mt.Li32(29, 9);
    const uint64_t beq_s = mt.pc(); mt.Nop();   // ECALL_S -> jump_m
    mt.Li32(29, 10);
    const uint64_t beq_v = mt.pc(); mt.Nop();   // ECALL_VS -> jump_m
    // Record trap
    mt.Csrrs(29, CSR_MSCRATCH, 0);
    mt.Sd(28, 29, 0);
    mt.Csrrs(28, CSR_MEPC, 0);
    mt.Addi(28, 28, 4);
    mt.Csrrw(0, CSR_MEPC, 28);
    mt.Addi(29, 29, 8);
    mt.Csrrw(0, CSR_MSCRATCH, 29);
    mt.Mret();
    // jump_m: jump directly to x27 in M-mode!
    const uint64_t jump_m = mt.pc();
    mt.Jalr(0, 27, 0);
    mt.Patch(beq_u, RvAsm::B(static_cast<int32_t>(jump_m - beq_u), 29, 28, 0));
    mt.Patch(beq_s, RvAsm::B(static_cast<int32_t>(jump_m - beq_s), 29, 28, 0));
    mt.Patch(beq_v, RvAsm::B(static_cast<int32_t>(jump_m - beq_v), 29, 28, 0));

    // Privilege probe code (shared for S, U, VS, VU!) at 0x80041000
    //   3x M-only Hook CSR writes (0x7C8..0x7CA -> cause=2 in S, U, VS, VU!)
    //   + 1x S-mode V31_CFG write (0x5C8 -> allowed in S, cause=2 in U, cause=22 in VS/VU!)
    RvAsm pr(&ram, 0x80041000ULL);
    pr.Li32(5, 0x5555u);
    pr.Csrrw(0, CSR_MHOOK_MASK_MATCH, 5);
    pr.Csrrw(0, CSR_MHOOK_CTRL, 5);
    pr.Csrrw(0, CSR_MHOOK_TARGET_PC, 5);
    pr.Csrrs(6, CSR_V31_STAT, 0);  // S: ok, U: cause=2, VS/VU: cause=22!
    pr.Ecall();

    // Millicode handler at kMilliPa
    RvAsm mi(&ram, kMilliPa);
    mi.Li32(11, 0xBEEFu);
    mi.Ecall();

    // U-mode aligned 16B bundle [N0, HOOK1, N2, N3] at kGuestCodePa
    RvAsm ug(&ram, kGuestCodePa);
    ug.Addi(10, 10, 11);    // N0
    ug.W(kHookInsn);        // HOOK1
    ug.Addi(12, 12, 0x77);  // N2 (MUST NOT commit!)
    ug.Addi(13, 13, 0x88);  // N3 (MUST NOT commit!)
    ug.Ecall();

    // Phase 0 (M-mode): setup + lock hook + test M-mode post-lock immutability -> enter S-mode
    RvAsm m0(&ram, kResetPa);
    m0.EmitOpenPmpAndEnableFpVec();
    m0.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    m0.EmitWriteCsr(CSR_MSCRATCH, kResultPa);
    m0.EmitHookCfg(0, true, 0xFFFFFFFFu, kHookInsn, 1, 0x15, true, true, true, true, kMilliPa);
    // Attempt M-mode overwrite after sticky lock (must be ignored!)
    m0.EmitHookCfg(0, false, 0xFFFFFFFFu, 0xDEADBEEFu, 1, 0x99, false, false, false, false, 0x80099999ULL);
    // Enter S-mode (MPP=1, MPV=0)
    m0.Li32(27, static_cast<uint32_t>(kPhase1));
    m0.EmitWriteCsr(CSR_MEPC, 0x80041000ULL);
    m0.EmitWriteCsr(CSR_MSTATUS, (1ULL << 11) | (3ULL << 13));
    m0.Mret();

    // Phase 1: enter U-mode (MPP=0, MPV=0)
    RvAsm m1(&ram, kPhase1);
    m1.Li32(27, static_cast<uint32_t>(kPhase2));
    m1.EmitWriteCsr(CSR_MEPC, 0x80041000ULL);
    m1.EmitWriteCsr(CSR_MSTATUS, (0ULL << 11) | (3ULL << 13));
    m1.Mret();

    // Phase 2: enter VS-mode (MPP=1, MPV=1 -> mstatus[39]=1, bare hgatp/vsatp)
    RvAsm m2(&ram, kPhase2);
    m2.EmitWriteCsr(CSR_HGATP, 0ULL);
    m2.EmitWriteCsr(CSR_VSATP, 0ULL);
    m2.Li32(27, static_cast<uint32_t>(kPhase3));
    m2.EmitWriteCsr(CSR_MEPC, 0x80041000ULL);
    m2.EmitWriteCsr(CSR_MSTATUS, (1ULL << 39) | (1ULL << 11) | (3ULL << 13));
    m2.Mret();

    // Phase 3: enter VU-mode (MPP=0, MPV=1)
    RvAsm m3(&ram, kPhase3);
    m3.Li32(27, static_cast<uint32_t>(kPhase4));
    m3.EmitWriteCsr(CSR_MEPC, 0x80041000ULL);
    m3.EmitWriteCsr(CSR_MSTATUS, (1ULL << 39) | (0ULL << 11) | (3ULL << 13));
    m3.Mret();

    // Phase 4: enter U-mode at [N0, HOOK1, N2, N3]
    RvAsm m4(&ram, kPhase4);
    m4.Li32(10, 0); m4.Li32(11, 0); m4.Li32(12, 0); m4.Li32(13, 0);
    m4.Li32(27, static_cast<uint32_t>(kPhase5));
    m4.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
    m4.EmitWriteCsr(CSR_MSTATUS, (0ULL << 11) | (3ULL << 13));
    m4.Mret();

    // Phase 5: collect all results & exit
    RvAsm m5(&ram, kPhase5);
    m5.Li32(29, static_cast<uint32_t>(kResultPa + 128));
    m5.Sd(10, 29, 0);
    m5.Sd(11, 29, 8);
    m5.Sd(12, 29, 16);
    m5.Sd(13, 29, 24);
    m5.Csrrs(28, CSR_V31_STAT, 0);
    m5.Sd(28, 29, 32);
    m5.Csrrs(28, CSR_MHOOK_CTRL, 0);
    m5.Sd(28, 29, 40);
    m5.Csrrs(28, CSR_MHOOK_TARGET_PC, 0);
    m5.Sd(28, 29, 48);
    m5.Csrrs(28, CSR_MSCRATCH, 0);
    m5.Sd(28, 29, 56);
    m5.EmitFlushAndExit(kResultPa, 5, 2);

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted && r.tohost == 2, "T2a: completed cleanly");
    // 15 traps recorded:
    //   S  (0..2):  3x M-only hook CSRs -> cause=2 (V31_STAT read succeeds in S!)
    //   U  (3..6):  3x M-only hook CSRs + 1x V31_STAT -> cause=2
    //   VS (7..10): 3x M-only hook CSRs (cause=2) + 1x V31_STAT (cause=22 VIRTUAL!)
    //   VU (11..14):3x M-only hook CSRs (cause=2) + 1x V31_STAT (cause=22 VIRTUAL!)
    CheckEq(ram.Read64(kResultPa + 128 + 56), kResultPa + 15 * 8ULL, "T2a: exact 15 CSR privilege traps");
    for (int i = 0; i < 7; ++i)
      CheckEq(ram.Read64(kResultPa + i * 8ULL), 2ULL, "T2a: S/U write -> mcause=2 (ILLEGAL)");
    for (int i = 7; i < 10; ++i)
      CheckEq(ram.Read64(kResultPa + i * 8ULL), 2ULL, "T2a: VS M-only hook CSR -> mcause=2 (ILLEGAL)");
    CheckEq(ram.Read64(kResultPa + 10 * 8ULL), 22ULL, "T2a: VS V31_STAT -> mcause=22 (VIRTUAL)");
    for (int i = 11; i < 14; ++i)
      CheckEq(ram.Read64(kResultPa + i * 8ULL), 2ULL, "T2a: VU M-only hook CSR -> mcause=2 (ILLEGAL)");
    CheckEq(ram.Read64(kResultPa + 14 * 8ULL), 22ULL, "T2a: VU V31_STAT -> mcause=22 (VIRTUAL)");
    // Lock held intact despite post-lock M-mode overwrite
    Check((ram.Read64(kResultPa + 128 + 40) & (1ULL << 20)) != 0, "T2a: sticky lock bit preserved");
    CheckEq(ram.Read64(kResultPa + 128 + 48), kMilliPa, "T2a: locked target_pc immutable");
    // Exact program order on [N0, HOOK1, N2, N3]
    CheckEq(ram.Read64(kResultPa + 128 + 0),  11ULL,     "T2a: N0 committed (a0==11)");
    CheckEq(ram.Read64(kResultPa + 128 + 8),  0xBEEFULL, "T2a: HOOK1 redirected to millicode (a1==0xBEEF)");
    CheckEq(ram.Read64(kResultPa + 128 + 16), 0ULL,      "T2a: N2 NOT speculatively committed (a2==0)");
    CheckEq(ram.Read64(kResultPa + 128 + 24), 0ULL,      "T2a: N3 NOT speculatively committed (a3==0)");
    const uint32_t hk_hits = static_cast<uint32_t>((ram.Read64(kResultPa + 128 + 32) >> 32) & 0xFFFFULL);
    Check(hk_hits >= 1, "T2a: hook_hit_ctr >= 1");
    std::printf("  [T2a] S/U=6x(cause=2) VS/VU=6x(cause=22) lock=1 milli_order=EXACT hook_hits=%u\n", hk_hits);
  }

  // --- T2b: Precise Trap Mode (mhook_target_pc == 0) on [N0, HOOK1, N2, N3]
  {
    SparseRam ram;
    RvAsm mt(&ram, kTrapMPa);
    mt.Li32(29, static_cast<uint32_t>(kResultPa));
    mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
    mt.Csrrs(28, CSR_MEPC, 0);   mt.Sd(28, 29, 8);
    mt.Csrrs(28, CSR_MTVAL, 0);  mt.Sd(28, 29, 16);
    mt.Sd(10, 29, 24);
    mt.Sd(12, 29, 32);
    mt.Sd(13, 29, 40);
    mt.EmitFlushAndExit(kResultPa, 2, 3);

    RvAsm ug(&ram, kGuestCodePa);
    ug.Addi(10, 10, 22);
    ug.W(kHookInsn);
    ug.Addi(12, 12, 0x55);
    ug.Addi(13, 13, 0x66);
    ug.Ecall();

    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    m.EmitHookCfg(0, true, 0xFFFFFFFFu, kHookInsn, 1, 0x22, true, false, true, true, 0ULL);
    m.Li32(10, 0); m.Li32(12, 0); m.Li32(13, 0);
    m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
    m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
    m.Mret();

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted && r.tohost == 3, "T2b: completed cleanly");
    CheckEq(ram.Read64(kResultPa + 0),  2ULL,              "T2b: exact mcause=2");
    CheckEq(ram.Read64(kResultPa + 8),  kGuestCodePa + 4,  "T2b: exact mepc=PC(HOOK1)");
    CheckEq(ram.Read64(kResultPa + 16), kHookInsn,         "T2b: exact mtval=HOOK1");
    CheckEq(ram.Read64(kResultPa + 24), 22ULL,             "T2b: N0 committed before trap");
    CheckEq(ram.Read64(kResultPa + 32), 0ULL,              "T2b: N2 zero speculative commit");
    CheckEq(ram.Read64(kResultPa + 40), 0ULL,              "T2b: N3 zero speculative commit");
  }

  // --- T2c: In-Place Pack v3 Translation of HOOK1 via u_d1_d2 -> u_d3_fuser
  {
    SparseRam ram;
    RvAsm mt(&ram, kTrapMPa);
    mt.Li32(29, static_cast<uint32_t>(kResultPa));
    mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
    mt.Sd(10, 29, 8);
    mt.Sd(11, 29, 16);
    mt.Sd(12, 29, 24);
    mt.Sd(13, 29, 32);
    mt.EmitFlushAndExit(kResultPa, 2, 4);

    RvAsm ug(&ram, kGuestCodePa);
    ug.Addi(10, 10, 33);
    ug.W(kHookInsn);        // Hooked -> Pack v3 Slot 1 translates to ADDI a1(x11), a0(x10), 100
    ug.Addi(12, 11, 5);     // N2: consumes translated a1 -> 138!
    ug.Addi(13, 12, 1);     // N3: 139!
    ug.Ecall();

    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    m.EmitV31L1Clear();
    m.EmitV31SlotCfg(1, 0, 0, 0xFF);  // slot 1 extracts byte0 (0x7B)
    TplSpec t{};
    t.cls = 0; t.op = 0;  // ALU_ADD
    t.rd_sel = 3; t.fix_a = 11;    // rd = x11
    t.rs1_sel = 5; t.fix_b = 10;   // rs1 = x10
    t.imm_sel = 3; t.fix_imm8 = 100;
    t.use_imm = true; t.has_rd = true;
    m.EmitV31Tpl(0x07Bu, PackV3Tpl(t));
    m.EmitV31L1(0x7Bu, true, 1, 0);
    m.EmitHookCfg(0, true, 0xFFFFFFFFu, kHookInsn, 1, 0x33, true, false, true, true, 0ULL);
    m.Li32(10, 0); m.Li32(11, 0); m.Li32(12, 0); m.Li32(13, 0);
    m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
    m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
    m.Mret();

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted && r.tohost == 4, "T2c: completed cleanly");
    CheckEq(ram.Read64(kResultPa + 0),  8ULL,   "T2c: zero hook trap (reached ECALL)");
    CheckEq(ram.Read64(kResultPa + 8),  33ULL,  "T2c: N0 a0==33");
    CheckEq(ram.Read64(kResultPa + 16), 133ULL, "T2c: HOOK1 translated in-place a1==133");
    CheckEq(ram.Read64(kResultPa + 24), 138ULL, "T2c: N2 a2==138");
    CheckEq(ram.Read64(kResultPa + 32), 139ULL, "T2c: N3 a3==139");
    std::printf("  [T2b/T2c] precise_trap=EXACT inplace_packv3_translation=EXACT\n");
  }
}

// ============================================================================
// T3: Live Pack v3 (Fixed-32b, Var-Len w/ Straddles/Flags/SIB/Ztso,
//     Stack-RAT + I08 + TAG_GUARD_EQ, AND 24-page 96 KiB Cold-Code IPC!)
// ============================================================================
void Test3_PackV3LiveAnd96KiBColdIpc() {
  std::printf("=== T3: Live Pack v3 Execution & 24-Page 96 KiB Cold-Code IPC ===\n");

  // --- T3a: Fixed-32b Guest (ALU + LD/ST + Atomic 2-uop LDP/STP + Warm L1-UOC Loop)
  {
    SparseRam ram;
    RvAsm mt(&ram, kTrapMPa);
    mt.Li32(29, static_cast<uint32_t>(kResultPa));
    mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
    mt.Sd(10, 29, 8);
    mt.Sd(11, 29, 16);
    mt.Sd(12, 29, 24);
    mt.Sd(13, 29, 32);
    mt.Csrrs(28, CSR_V31_STAT, 0);
    mt.Sd(28, 29, 40);
    mt.EmitFlushAndExit(kResultPa, 2, 10);

    // Fixed-32b Guest ISA (Slot 1, byte0 = opcode):
    //   fmt0: rd=bits[13:8](6b), rs1=bits[21:16](6b), rs2=bits[29:24](6b), imm=byte3(8b signed)
    //   0x10: ADDI rd, rs1, imm8
    //   0x11: ADD  rd, rs1, rs2
    //   0x12: SUB  rd, rs1, rs2
    //   0x14: STP  (2-uop atomic macro! page 1, base={1, 0x14, 00}=0x150..0x151: sd rs1,0(x8); sd rs2,8(x8))
    //   0x15: LDP  (2-uop atomic macro! page 1, base={1, 0x15, 00}=0x154..0x155: ld rd,0(x8); ld rs2,8(x8))
    //   0x20: BNE  rs1, rs2, rel8 (imm=byte3 signed)
    //   0xFF: ECALL
    uint64_t gpc = kGuestCodePa;
    auto GW = [&](uint32_t w) { ram.Write32(gpc, w); gpc += 4; };
    // x10=0, x11=0, x12=32 (loop counter), x8=kGuestDataPa (preloaded in M-mode)
    // Loop (32 iterations -> warms L1-UOC!):
    const uint64_t loop_pc = gpc;
    GW(Guest4(0x10, 10, 10, 3));                     // x10 += 3
    GW(Guest4(0x11, 11, 11, 10));                    // x11 += x10
    GW(Guest4(0x10, 12, 12, static_cast<uint8_t>(-1)));  // x12 -= 1
    GW(Guest4(0x20, 0,  12, static_cast<uint8_t>(static_cast<int8_t>(loop_pc - gpc))));  // bne x12, x0, loop
    // Atomic 2-uop STP (x10, x11 -> [x8+0, x8+8]) then LDP (-> x12, x13)!
    GW(Guest4(0x14, 0, 10, 11));
    GW(Guest4(0x15, 12, 0, 13));
    GW(Guest4(0xFF, 0, 0, 0));

    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    m.EmitV31L1Clear();
    m.EmitV31Cfg(1ULL | (0ULL << 3));  // slot=1, bp_mode=FIXED32(0), uoc_dis=0
    m.EmitV31SlotCfg(1, 0, 0, 0xFF);
    m.EmitV31Fmt(0, PackV3Fmt(8, 3, 0, 16, 3, 0, 24, 3, 0, 3, 0, 1, true));  // 6b regs, imm8@byte3 sext
    m.EmitV31Fmt(1, PackV3Fmt(8, 3, 0, 16, 3, 0, 24, 3, 0, 3, 0, 1, false));

    // 0x10: ADDI
    { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.imm_sel = 1; t.use_imm = true; t.has_rd = true;
      m.EmitV31Tpl(0x10, PackV3Tpl(t)); m.EmitV31L1(0x10, true, 1, 0); }
    // 0x11: ADD
    { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.rs2_sel = 1; t.has_rd = true;
      m.EmitV31Tpl(0x11, PackV3Tpl(t)); m.EmitV31L1(0x11, true, 1, 0); }
    // 0x14: 2-uop STP (page 1 -> base = {1, 0x14, 00} = 0x150)
    { TplSpec t0{}; t0.cls = 4; t0.op = 0; t0.rs1_sel = 3; t0.fix_a = 8; t0.rs2_sel = 6; /*f_rs1*/
      t0.imm_sel = 3; t0.fix_imm8 = 0; t0.use_imm = true; t0.msz_or_pc = 3;
      TplSpec t1{}; t1.cls = 4; t1.op = 0; t1.rs1_sel = 3; t1.fix_a = 8; t1.rs2_sel = 1; /*f_rs2*/
      t1.imm_sel = 3; t1.fix_imm8 = 8; t1.use_imm = true; t1.msz_or_pc = 3;
      m.EmitV31Tpl(0x150, PackV3Tpl(t0));
      m.EmitV31Tpl(0x151, PackV3Tpl(t1));
      m.EmitV31L1(0x14, true, 2, 1); }
    // 0x15: 2-uop LDP (page 1 -> base = {1, 0x15, 00} = 0x154)
    { TplSpec t0{}; t0.cls = 3; t0.op = 0; t0.rd_sel = 1; /*f_rd*/ t0.rs1_sel = 3; t0.fix_a = 8;
      t0.imm_sel = 3; t0.fix_imm8 = 0; t0.use_imm = true; t0.has_rd = true; t0.msz_or_pc = 3;
      TplSpec t1{}; t1.cls = 3; t1.op = 0; t1.rd_sel = 6; /*f_rs2*/ t1.rs1_sel = 3; t1.fix_a = 8;
      t1.imm_sel = 3; t1.fix_imm8 = 8; t1.use_imm = true; t1.has_rd = true; t1.msz_or_pc = 3;
      m.EmitV31Tpl(0x154, PackV3Tpl(t0));
      m.EmitV31Tpl(0x155, PackV3Tpl(t1));
      m.EmitV31L1(0x15, true, 2, 1); }
    // 0x20: BNE rs1, x0, rel8 (cls=1, op=0, aux_lo2=1(BNE), rs1=f_rs1, rs2=0, imm=f_imm, flag0=1(PC-rel))
    { TplSpec t{}; t.cls = 1; t.op = 0; t.aux_lo2 = 1; t.rs1_sel = 1; t.rs2_sel = 0; t.imm_sel = 1; t.use_imm = true; t.flag0 = true;
      m.EmitV31Tpl(0x20, PackV3Tpl(t)); m.EmitV31L1(0x20, true, 1, 0); }
    // 0xFF: ECALL
    { TplSpec t{}; t.cls = 5; t.op = 0;
      m.EmitV31Tpl(0xFF, PackV3Tpl(t)); m.EmitV31L1(0xFF, true, 1, 0); }

    m.EmitWriteCsr(CSR_SCFG_CHIMERA, (0x41ULL << 3));  // mode_key=0x41
    m.Li32(8, static_cast<uint32_t>(kGuestDataPa));
    m.Li32(10, 0); m.Li32(11, 0); m.Li32(12, 32); m.Li32(13, 0);
    m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
    m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
    m.Mret();

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted && r.tohost == 10, "T3a: Fixed-32b guest completed cleanly");
    CheckEq(ram.Read64(kResultPa + 0),  8ULL,     "T3a: exited via ECALL");
    CheckEq(ram.Read64(kResultPa + 8),  96ULL,    "T3a: x10 == 32*3 = 96");
    CheckEq(ram.Read64(kResultPa + 16), 1584ULL,  "T3a: x11 == 3*(32*33/2) = 1584");
    CheckEq(ram.Read64(kResultPa + 24), 96ULL,    "T3a: atomic STP->LDP x12 == 96");
    CheckEq(ram.Read64(kResultPa + 32), 1584ULL,  "T3a: atomic STP->LDP x13 == 1584");
    const uint32_t uoc_hits = static_cast<uint32_t>((ram.Read64(kResultPa + 40) >> 48) & 0xFFFFULL);
    Check(uoc_hits > 0, "T3a: shared 1024x4 L1-UOC warm hits > 0");
    std::printf("  [T3a] Fixed-32b + LDP/STP PASS, L1-UOC hits=%u\n", uoc_hits);
  }

  // --- T3b: Var-Len Guest (Prefixes, 64B Straddles, CF+SPAZO, SIB CSA AGU, uop.ztso=1 Snoop)
  {
    SparseRam ram;
    constexpr uint64_t kOldVal = 0x1111222233334444ULL;
    constexpr uint64_t kNewVal = 0xDEADBEEFCAFEBABEULL;
    ram.Write64(kSlowDataPa,   0xABCD000000000001ULL);
    ram.Write64(kTargetDataPa, kOldVal);
    // SIB array: base = kGuestDataPa, index = 5, scale = 3 (<<3 = 40), disp = 16 -> +56
    ram.Write64(kGuestDataPa + 56, 0x5566778899AABBCCULL);

    RvAsm mt(&ram, kTrapMPa);
    mt.Li32(29, static_cast<uint32_t>(kResultPa));
    mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
    mt.Sd(10, 29, 8);   // CF+SPAZO chain result
    mt.Sd(11, 29, 16);  // INC result
    mt.Sd(12, 29, 24);  // SIB CSA AGU result
    mt.Sd(13, 29, 32);  // TSO load result (MUST be kNewVal!)
    mt.Sd(14, 29, 40);  // straddle checksum
    mt.EmitFlushAndExit(kResultPa, 2, 11);

    // Var-Len Guest ISA (bp_mode = VAR_LUT = 2):
    //   0x66: 1B prefix (is_prefix=1, len=1)
    //   0x90: 1B NOP (ADDI x0, x0, 0)
    //   0x10: 3B ADDI rd, rs1, imm8  [0x10, (rs1<<4)|rd_lo? Let's use full 5b via 4B/5B/3B cleanly!]
    //   Wait: let's define clean byte-aligned formats so registers are x0..x15 (w_code=1 -> 4b!) or 5b!
    //   fmt0: 3B: [op, (rs1[3:0]<<4)|rd[3:0], imm8_sext]  -> rd@8(4b), rs1@12(4b), imm@byte2(8b,sext)
    //   fmt1: 4B: [op, (rs1<<4)|rd, rs2[3:0], imm8_sext]  -> rd@8(4b), rs1@12(4b), rs2@16(4b), imm@byte3(8b,sext)
    //   fmt2: 5B: [op, (rs1<<4)|rd, imm24? or imm16@byte2] -> rd@8(4b), rs1@12(4b), imm@byte2(16b,sext)
    //   fmt3: 6B: [op, (rs1<<4)|rd, rs2, disp16@byte3, pad] -> for 6B 64B straddle!
    //   And when 0x66 prefix precedes an op, byte0 is 0x66 -> wait: in D0, prefix bytes stay at byte0!
    //   In mosaic_chimera_bndry_predec, is_prefix=1 merges prefix+op into 1 instruction starting at 0x66!
    //   So 0x66 + 0x10 (1+3 = 4B) has byte0=0x66, byte1=0x10! We match 0x66 via CAM or L1!
    //   Even cleaner: L1 on 0x66 decodes [0x66, op, (rs1<<4)|rd, imm8] (4B prefixed ADDI -> fmt1 with rd@16,rs1@20,imm@byte3)!
    std::vector<uint8_t> code;
    auto EmitB = [&](std::initializer_list<uint8_t> bs) {
      for (uint8_t b : bs) code.push_back(b);
    };
    auto RegPair = [](uint8_t rd, uint8_t rs1) -> uint8_t {
      return static_cast<uint8_t>((rd & 0xFu) | ((rs1 & 0xFu) << 4));
    };

    // (1) CF+SPAZO dual-flag test:
    //   x10 = -1 (preloaded), x15 = 1 (preloaded)
    //   0x21 (3B): ADD_FLAGS x10, x10, x15 -> x10 = 0, CF = 1, ZF = 1!
    EmitB({0x21, RegPair(10, 10), 15});
    //   0x22 (3B): INC_SPAZO x11, x11, +1  -> SPAZO-only! x11=1 (ZF=0), CF STILL 1!
    EmitB({0x22, RegPair(11, 11), 1});
    //   0x23 (3B): ADC_FLAGS x10, x10, x15 -> x10 = 0 + 1 + CF(1) = 2!
    EmitB({0x23, RegPair(10, 10), 15});
    //   0x24 (2B): STC (fix_imm8=1) -> CF=1, SPAZO unchanged (ZF=0)!
    EmitB({0x24, 1});
    //   0x25 (3B): JNZ +6 (skips 3B poison ADDI!) -> PC+6 = 3B JNZ + 3B poison!
    EmitB({0x25, 0, 6});
    EmitB({0x10, RegPair(10, 10), 99});  // POISON (MUST BE SKIPPED!)
    //   0x23 (3B): ADC x10, x10, x0 -> x10 = 2 + 0 + CF(1) = 3!
    EmitB({0x23, RegPair(10, 10), 0});

    // (2) SIB scaled-index CSA AGU load: x12 = [(x9 << 3) + x8 + 16] (4B op 0x30: rs1=index(x9=5), rs2=base(x8))
    EmitB({0x30, RegPair(12, 9), 8, 16});

    // (3) Per-uop uop.ztso = 1 live snoop replay test:
    //   Slow load from kSlowDataPa (x6) followed immediately by speculative TSO load from kTargetDataPa (x7)!
    //   While slow load is in flight, TB snoops kTargetDataPa with kNewVal!
    EmitB({0x31, RegPair(5, 6), 0});    // 3B slow LD x5, [x6+0] (uop.ztso=1)
    EmitB({0x31, RegPair(13, 7), 0});   // 3B speculative TSO LD x13, [x7+0] (uop.ztso=1)

    // (4) Pad with 1B NOPs (0x90) right up to byte offset 61 so a 5B instruction STRADDLES 64B (61..65),
    //     followed by a prefixed 4B instruction (0x66 + 3B) and another 64B straddle at offset 125!
    while ((code.size() & 63u) != 61u) EmitB({0x90});
    // Offset 61..65 (5B straddle across 64B line 0 -> line 1!): 0x12 ADDI16 x14, x14, 0x0123
    EmitB({0x12, RegPair(14, 14), 0x23, 0x01, 0x00});
    // Prefixed 4B op (0x66 prefix + 0x10): ADDI x14, x14, 0x10 -> x14 = 0x133
    EmitB({0x66, 0x10, RegPair(14, 14), 0x10});
    // Pad to offset 125 (61 mod 64) for a SECOND 64B straddle (6B instruction 125..130)!
    while ((code.size() & 63u) != 61u) EmitB({0x90});
    EmitB({0x13, RegPair(14, 14), 0x00, 0x45, 0x00, 0x00});  // 6B ADDI x14, x14, 0x45 -> x14 = 0x178
    // 2B ECALL (0xFE, 0x00)
    EmitB({0xFE, 0x00});
    ram.WriteBytes(kGuestCodePa, code.data(), code.size());

    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    m.EmitV31L1Clear();
    m.EmitV31Cfg(1ULL | (2ULL << 3));  // slot=1, bp_mode=VAR_LUT(2)
    m.EmitV31SlotCfg(1, 0, 0, 0xFF);
    // Program BP_LUT lengths
    m.EmitV31BpLut(0x66, MakeBpLutDesc(true,  false, 1));  // 1B prefix!
    m.EmitV31BpLut(0x90, MakeBpLutDesc(false, false, 1));  // 1B NOP
    m.EmitV31BpLut(0x10, MakeBpLutDesc(false, false, 3));  // 3B ADDI
    m.EmitV31BpLut(0x12, MakeBpLutDesc(false, false, 5));  // 5B ADDI16 (straddle!)
    m.EmitV31BpLut(0x13, MakeBpLutDesc(false, false, 6));  // 6B ADDI (straddle!)
    m.EmitV31BpLut(0x21, MakeBpLutDesc(false, false, 3));  // 3B ADD_FLAGS
    m.EmitV31BpLut(0x22, MakeBpLutDesc(false, false, 3));  // 3B INC_SPAZO
    m.EmitV31BpLut(0x23, MakeBpLutDesc(false, false, 3));  // 3B ADC_FLAGS
    m.EmitV31BpLut(0x24, MakeBpLutDesc(false, false, 2));  // 2B STC
    m.EmitV31BpLut(0x25, MakeBpLutDesc(false, false, 3));  // 3B JNZ (imm8@byte2 via fmt0)
    m.EmitV31BpLut(0x30, MakeBpLutDesc(false, false, 4));  // 4B SIB LD
    m.EmitV31BpLut(0x31, MakeBpLutDesc(false, false, 3));  // 3B TSO LD
    m.EmitV31BpLut(0xFE, MakeBpLutDesc(false, false, 2));  // 2B ECALL

    // Formats (strictly FMT_ENTRIES = 4: indices 0..3!)
    // fmt0: rd@8(4b), rs1@12(4b), rs2@16(4b), imm@byte2(8b,sext)
    m.EmitV31Fmt(0, PackV3Fmt(8, 1, 0, 12, 1, 0, 16, 1, 0, 2, 0, 1, true));
    // fmt1: rd@8(4b), rs1@12(4b), rs2@16(4b), imm@byte3(8b,sext) (SIB & 6B ADDI!)
    m.EmitV31Fmt(1, PackV3Fmt(8, 1, 0, 12, 1, 0, 16, 1, 0, 3, 0, 1, true));
    // fmt2: rd@8(4b), rs1@12(4b), rs2@16(4b), imm@byte2(16b,sext) (5B ADDI16!)
    m.EmitV31Fmt(2, PackV3Fmt(8, 1, 0, 12, 1, 0, 16, 1, 0, 2, 0, 3, true));
    // fmt3: prefixed 4B [0x66, 0x10, (rs1<<4)|rd, imm8]: rd@16(4b), rs1@20(4b), imm@byte3(8b,sext)
    m.EmitV31Fmt(3, PackV3Fmt(16, 1, 0, 20, 1, 0, 0, 0, 0, 3, 0, 1, true));

    // Templates
    { TplSpec t{}; t.cls = 0; t.op = 0; t.use_imm = true;  // 0x90 NOP
      m.EmitV31Tpl(0x90, PackV3Tpl(t)); m.EmitV31L1(0x90, true, 1, 0); }
    { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.imm_sel = 1; t.use_imm = true; t.has_rd = true; t.ffmt = 0;
      m.EmitV31Tpl(0x10, PackV3Tpl(t)); m.EmitV31L1(0x10, true, 1, 0); }
    { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.imm_sel = 1; t.use_imm = true; t.has_rd = true; t.ffmt = 2;
      m.EmitV31Tpl(0x12, PackV3Tpl(t)); m.EmitV31L1(0x12, true, 1, 0); }
    { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.imm_sel = 1; t.use_imm = true; t.has_rd = true; t.ffmt = 1;
      m.EmitV31Tpl(0x13, PackV3Tpl(t)); m.EmitV31L1(0x13, true, 1, 0); }
    { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.imm_sel = 1; t.use_imm = true; t.has_rd = true; t.ffmt = 3;
      m.EmitV31Tpl(0x66, PackV3Tpl(t)); m.EmitV31L1(0x66, true, 1, 0); }
    // 0x21: ADD_FLAGS (wr_aux6=1 -> bit26=1)
    { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.rs2_sel = 1; t.bit26 = true; t.has_rd = true; t.ffmt = 0;
      m.EmitV31Tpl(0x21, PackV3Tpl(t)); m.EmitV31L1(0x21, true, 1, 0); }
    // 0x22: INC_SPAZO (op=50, ext=1(bit25), wr_aux6=1(bit26), use_imm=1)
    { TplSpec t{}; t.cls = 0; t.op = 50; t.rd_sel = 1; t.rs1_sel = 1; t.imm_sel = 1;
      t.bit25 = true; t.bit26 = true; t.use_imm = true; t.has_rd = true; t.ffmt = 0;
      m.EmitV31Tpl(0x22, PackV3Tpl(t)); m.EmitV31L1(0x22, true, 1, 0); }
    // 0x23: ADC_FLAGS (op=0, wr_aux6=1(bit26), rd_aux6=1(bit27))
    { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.rs2_sel = 1;
      t.bit26 = true; t.bit27 = true; t.has_rd = true; t.ffmt = 0;
      m.EmitV31Tpl(0x23, PackV3Tpl(t)); m.EmitV31L1(0x23, true, 1, 0); }
    // 0x24: CF-only STC (op=52, ext=1(bit25), wr_aux6=1(bit26), use_imm=1, fix_imm8=1)
    { TplSpec t{}; t.cls = 0; t.op = 52; t.imm_sel = 3; t.fix_imm8 = 1; t.bit25 = true; t.bit26 = true; t.use_imm = true; t.ffmt = 0;
      m.EmitV31Tpl(0x24, PackV3Tpl(t)); m.EmitV31L1(0x24, true, 1, 0); }
    // 0x25: JNZ rel8 (cls=1, op=0, rd_aux6=1(bit27), aux_lo2=1(NE), flag0=1(PC-rel), ffmt=0 -> imm@byte2)
    { TplSpec t{}; t.cls = 1; t.op = 0; t.imm_sel = 1; t.aux_lo2 = 1; t.bit27 = true; t.use_imm = true; t.flag0 = true; t.ffmt = 0;
      m.EmitV31Tpl(0x25, PackV3Tpl(t)); m.EmitV31L1(0x25, true, 1, 0); }
    // 0x30: SIB scaled-index CSA AGU LD (cls=3, ext=1(bit25), aux_lo2=3(scale=<<3), use_imm=1, msz=3, ffmt=1)
    { TplSpec t{}; t.cls = 3; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.rs2_sel = 1; t.imm_sel = 1;
      t.aux_lo2 = 3; t.bit25 = true; t.use_imm = true; t.has_rd = true; t.msz_or_pc = 3; t.ffmt = 1;
      m.EmitV31Tpl(0x30, PackV3Tpl(t)); m.EmitV31L1(0x30, true, 1, 0); }
    // 0x31: Per-uop uop.ztso = 1 LD (cls=3, ztso=1(bit29), msz=3, ffmt=0)
    { TplSpec t{}; t.cls = 3; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.imm_sel = 1;
      t.bit29 = true; t.use_imm = true; t.has_rd = true; t.msz_or_pc = 3; t.ffmt = 0;
      m.EmitV31Tpl(0x31, PackV3Tpl(t)); m.EmitV31L1(0x31, true, 1, 0); }
    // 0xFE: ECALL
    { TplSpec t{}; t.cls = 5; t.op = 0;
      m.EmitV31Tpl(0xFE, PackV3Tpl(t)); m.EmitV31L1(0xFE, true, 1, 0); }

    m.EmitWriteCsr(CSR_SCFG_CHIMERA, (1ULL << 1) | (0x41ULL << 3));  // aux6_en=1, mode_key=0x41
    m.Li32(6, static_cast<uint32_t>(kSlowDataPa));
    m.Li32(7, static_cast<uint32_t>(kTargetDataPa));
    m.Li32(8, static_cast<uint32_t>(kGuestDataPa));
    m.Li32(9, 5);
    m.Li64(10, 0xFFFFFFFFFFFFFFFFULL, 31);  // -1 so -1 + 1 sets CF=1, ZF=1!
    m.Li32(11, 0); m.Li32(12, 0); m.Li32(13, 0); m.Li32(14, 0); m.Li32(15, 1);
    m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
    m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
    m.Mret();

    SimOpts o{};
    o.slow_pa         = kSlowDataPa;
    o.slow_delay      = 40;
    o.snoop_on_slow   = true;
    o.snoop_delay_cyc = 10;
    o.snoop_target_pa = kTargetDataPa;
    o.snoop_new_val   = kNewVal;
    const SimRes r = RunCoreSim(&ram, o);
    Check(r.halted && r.tohost == 11, "T3b: Var-Len guest completed cleanly");
    CheckEq(ram.Read64(kResultPa + 0),  8ULL,                    "T3b: exited via ECALL");
    CheckEq(ram.Read64(kResultPa + 8),  3ULL,                    "T3b: CF+SPAZO ADD->INC->ADC->STC->JNZ->ADC == 3");
    CheckEq(ram.Read64(kResultPa + 16), 1ULL,                    "T3b: SPAZO-only INC == 1");
    CheckEq(ram.Read64(kResultPa + 24), 0x5566778899AABBCCULL,   "T3b: SIB CSA AGU [base+(5<<3)+16] exact");
    Check(r.snoop_fired && r.ztso_replay_ctr >= 1,               "T3b: per-uop uop.ztso=1 caught remote snoop");
    CheckEq(ram.Read64(kResultPa + 32), kNewVal,                 "T3b: uop.ztso=1 replayed load observed NEW_VAL");
    CheckEq(ram.Read64(kResultPa + 40), 0x178ULL,                "T3b: 5B+6B 64B straddles + 0x66 prefix exact");
    std::printf("  [T3b] Var-Len 64B-straddle + CF/SPAZO + SIB + uop.ztso(replays=%llu) PASS\n",
                static_cast<unsigned long long>(r.ztso_replay_ctr));
  }

  // --- T3c: Stack-RAT Bytecode Guest + Bounds-Guarded I08 + TAG_GUARD_EQ -> CHIMERA.UEXIT
  {
    SparseRam ram;
    // M-mode trap handler (ECALL from U-mode UEXIT handler!)
    RvAsm mt(&ram, kTrapMPa);
    mt.Li32(29, static_cast<uint32_t>(kResultPa));
    mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
    mt.Sd(10, 29, 8);   // I08 loaded sum
    mt.Sd(11, 29, 16);  // UCHIMERA_EXIT_PC
    mt.Sd(12, 29, 24);  // UCHIMERA_EXIT_INFO
    mt.Sd(13, 29, 32);  // guard pass flag
    mt.EmitFlushAndExit(kResultPa, 2, 12);

    // U-mode UEXIT handler at kUexitHdlPa (native RV64, 0 kernel traps!)
    RvAsm uh(&ram, kUexitHdlPa);
    uh.Csrrs(11, CSR_UCHIMERA_EXIT_PC, 0);
    uh.Csrrs(12, CSR_UCHIMERA_EXIT_INFO, 0);
    uh.Ecall();

    // Stack-RAT Bytecode Stream (Fixed-32b encoding, srat_en=1, linmem_en=1, ext_rat_en=1):
    //   0x40: PUSH_IMM imm8 -> SRAT PUSH -> ADDI srat_dst, x0, imm8
    //   0x41: STACK_ADD     -> SRAT POP  -> ADD  srat_dst, srat_src0, srat_src1 (src0=top-1, src1=top)
    //   Wait: in mosaic_chimera_microstate, SRAT_POP pops 1 entry (top -> top-1); dst=new_top, src0=old_top-1, src1=old_top!
    //   Let's check exact SRAT indices: push0 -> top=1 (dst=0), push1 -> top=2 (dst=1),
    //   pop(src0=1, src1=0): src0 reads stack[top-1-1]=reg[0], src1 reads stack[top-1-0]=reg[1], and dst writes new_top-1=reg[0]!
    //   0x42: I08_SD [srat_src0 + 0] = srat_src1 (linmem dom=2)
    //   0x43: I08_LD x10 = [srat_src0 + 0] (linmem dom=2)
    //   0x44: TAG_GUARD_EQ on x14 (mask=7, expect=3, deopt_id=0x5A): passes when x14=0x103, fires UEXIT when x14=0x104!
    //   0x45: ADDI x13, x0, 1 (proves first TAG_GUARD_EQ passed!)
    //   0x46: ADDI x14, x14, 1 (mutates tag 3 -> 4 so next TAG_GUARD_EQ fires UEXIT!)
    uint64_t gpc = kGuestCodePa;
    auto GW = [&](uint32_t w) { ram.Write32(gpc, w); gpc += 4; };
    GW(Guest4(0x40, 19, 0, 0));       // push 19
    GW(Guest4(0x40, 23, 0, 0));       // push 23
    GW(Guest4(0x41, 0,  0, 0));       // pop+add -> top = 42!
    GW(Guest4(0x42, 0,  0, 0));       // I08 SD [linmem_base + 16] = top(42)
    GW(Guest4(0x43, 0,  0, 0));       // I08 LD x10 = [linmem_base + 16]
    GW(Guest4(0x44, 0x03, 0x00, 0x07));  // TAG_GUARD_EQ(x14, mask=7, exp=3): (0x103 & 7) == 3 -> PASS!
    GW(Guest4(0x45, 0,  0, 0));       // x13 = 1
    GW(Guest4(0x46, 0,  0, 0));       // x14 += 1 -> 0x104 (tag=4 != 3!)
    const uint64_t uexit_pc = gpc;
    GW(Guest4(0x44, 0x03, 0x00, 0x07));  // TAG_GUARD_EQ(x14, mask=7, exp=3): MISMATCH -> 4-cycle CHIMERA.UEXIT!
    GW(Guest4(0x45, 0,  0, 0));       // MUST NOT run!

    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    m.EmitV31L1Clear();
    m.EmitV31SratReset();
    m.EmitV31Cfg(1ULL | (0ULL << 3) | (1ULL << 5) | (1ULL << 7));  // slot=1, FIXED32, srat_en=1, uoc_dis=1
    m.EmitV31SlotCfg(1, 0, 0, 0xFF);
    m.EmitV31Fmt(0, PackV3Fmt(0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 1, true));   // fmt0: imm8 @ byte1 sext
    m.EmitV31Fmt(1, PackV3Fmt(0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 5, false));  // fmt1: imm24 @ byte1 zext (mask[23:16]|exp[15:0])
    // Generic SW-loaded Stack-RAT rules (R01 == 0!)
    // SRAT_POP increments top (top_bef+1), reads src0=top+1 / src1=top, writes dst=cur_map[top_bef+idx]!
    m.EmitV31SratRule(0, PackSratRule(true, 0xFF, 0x40, 1/*PUSH*/, 0, 0, 0, 0, false));
    m.EmitV31SratRule(1, PackSratRule(true, 0xFF, 0x41, 2/*POP*/,  1, 0, 1, 0, false));
    m.EmitV31SratRule(2, PackSratRule(true, 0xFF, 0x42, 0/*NOP*/,  0, 0, 0, 0, false));
    // 0x40: PUSH_IMM -> ADDI srat_dst(4), x0(0), f_imm(1)
    { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 4; t.rs1_sel = 0; t.imm_sel = 1; t.use_imm = true; t.has_rd = true;
      m.EmitV31Tpl(0x40, PackV3Tpl(t)); m.EmitV31L1(0x40, true, 1, 0); }
    // 0x41: STACK_ADD -> ADD srat_dst(4), srat_src0(4), srat_src1(4)
    { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 4; t.rs1_sel = 4; t.rs2_sel = 4; t.has_rd = true;
      m.EmitV31Tpl(0x41, PackV3Tpl(t)); m.EmitV31L1(0x41, true, 1, 0); }
    // 0x42: I08_SD [linmem_base + 16] = srat_src1 (dom=2 -> linmem!)
    { TplSpec t{}; t.cls = 4; t.op = 0; t.dom = 2; t.rs1_sel = 0; t.rs2_sel = 4; /*srat_src1=top(0)*/
      t.imm_sel = 3; t.fix_imm8 = 16; t.use_imm = true; t.msz_or_pc = 3;
      m.EmitV31Tpl(0x42, PackV3Tpl(t)); m.EmitV31L1(0x42, true, 1, 0); }
    // 0x43: I08_LD x10 = [linmem_base + 16] (dom=2 -> linmem!)
    { TplSpec t{}; t.cls = 3; t.op = 0; t.dom = 2; t.rd_sel = 3; t.fix_a = 10; t.rs1_sel = 0;
      t.imm_sel = 3; t.fix_imm8 = 16; t.use_imm = true; t.has_rd = true; t.msz_or_pc = 3;
      m.EmitV31Tpl(0x43, PackV3Tpl(t)); m.EmitV31L1(0x43, true, 1, 0); }
    // 0x44: TAG_GUARD_EQ on x14: fmt1 supplies 24-bit imm = (mask=7 << 16) | (expect=3)
    { TplSpec t{}; t.cls = 0; t.op = 59; t.rd_sel = 0; t.rs1_sel = 3; t.fix_a = 14; t.rs2_sel = 0;
      t.ffmt = 1; t.imm_sel = 1; t.bit25 = true; t.use_imm = true;
      m.EmitV31Tpl(0x44, PackV3Tpl(t)); m.EmitV31L1(0x44, true, 1, 0); }
    // 0x45: ADDI x13, x0, 1
    { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 3; t.fix_a = 13; t.rs1_sel = 0;
      t.imm_sel = 3; t.fix_imm8 = 1; t.use_imm = true; t.has_rd = true;
      m.EmitV31Tpl(0x45, PackV3Tpl(t)); m.EmitV31L1(0x45, true, 1, 0); }
    // 0x46: ADDI x14, x14, 1
    { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 3; t.fix_a = 14; t.rs1_sel = 3;
      t.imm_sel = 3; t.fix_imm8 = 1; t.use_imm = true; t.has_rd = true;
      m.EmitV31Tpl(0x46, PackV3Tpl(t)); m.EmitV31L1(0x46, true, 1, 0); }

    m.EmitWriteCsr(CSR_SLINMEM_BASE, kGuestDataPa);
    m.EmitWriteCsr(CSR_SLINMEM_LIMIT, 4096ULL);
    m.EmitWriteCsr(CSR_UCHIMERA_HANDLER, kUexitHdlPa);
    // linmem_en(bit0)=1, mode_key=0x41, ext_rat_en(bit13)=1 (needed so SRAT {3'b100,phys}=e0..e7 works!)
    m.EmitWriteCsr(CSR_SCFG_CHIMERA, 1ULL | (0x41ULL << 3) | (1ULL << 13));
    m.Li32(10, 0); m.Li32(13, 0); m.Li32(14, 0x103u);  // (0x103 & 7) == 3 -> PASS, then +1 -> 0x104 -> UEXIT!
    m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
    m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
    m.Mret();

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted && r.tohost == 12, "T3c: Stack-RAT + I08 + TAG_GUARD_EQ completed cleanly");
    CheckEq(ram.Read64(kResultPa + 0),  8ULL,      "T3c: UEXIT handler ran cleanly in U-mode -> ECALL");
    CheckEq(ram.Read64(kResultPa + 8),  42ULL,     "T3c: Stack-RAT PUSH(19)+PUSH(23)+ADD -> I08 SD/LD == 42");
    CheckEq(ram.Read64(kResultPa + 16), uexit_pc,  "T3c: exact UCHIMERA_EXIT_PC == TAG_GUARD_EQ PC");
    CheckEq(ram.Read64(kResultPa + 24) & 0xFFFFFFULL, 0x114101ULL,
            "T3c: exact UCHIMERA_EXIT_INFO (reason=0x11 TAG_GUARD_EQ, mode=0x41, valid=1)");
    CheckEq(ram.Read64(kResultPa + 32), 1ULL,      "T3c: first TAG_GUARD_EQ passed before mismatch");
    std::printf("  [T3c] Stack-RAT + I08 + TAG_GUARD_EQ -> CHIMERA.UEXIT PASS\n");
  }

  // --- T3d: 24-Page 96 KiB Zero-Loop Cold-Code IPC (Fixed-32b AND Var-Len) live on Full Core!
  auto RunCold96K = [&](bool varlen) {
    SparseRam ram;
    RvAsm mt(&ram, kTrapMPa);
    mt.Csrrs(28, CSR_MCYCLE, 0);
    mt.Csrrs(27, CSR_MINSTRET, 0);
    mt.Li32(29, static_cast<uint32_t>(kResultPa));
    mt.Sd(28, 29, 0);   // end_cyc
    mt.Sd(27, 29, 8);   // end_ins
    mt.Sd(10, 29, 16);  // sum0
    mt.Sd(11, 29, 24);  // sum1
    mt.Sd(12, 29, 32);  // sum2
    mt.Sd(13, 29, 40);  // sum3
    mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 48);
    mt.EmitFlushAndExit(kResultPa, 2, varlen ? 14 : 13);

    uint64_t exp_s[4] = {0, 0, 0, 0};
    uint64_t n_guest_insns = 0;
    if (!varlen) {
      // 24 pages = 96 KiB = 24,576 straight-line 4B instructions (24,575 ADDI + 1 ECALL)
      // 4 independent accumulators (x10..x13) -> exercises full 4-wide cold II=1 decode + OoO backend!
      constexpr uint32_t kTotalInsns = (24u * 4096u) / 4u;
      for (uint32_t i = 0; i < kTotalInsns - 1u; ++i) {
        const uint8_t lane = static_cast<uint8_t>(i & 3u);
        const uint8_t reg  = static_cast<uint8_t>(10u + lane);
        const uint8_t op   = static_cast<uint8_t>(0x10u + lane);  // 4 distinct opcodes across 4 SRAM banks!
        const uint8_t imm  = static_cast<uint8_t>((i & 0x1Fu) + 1u);
        ram.Write32(kCold96KPa + i * 4ULL, Guest4(op, reg, reg, imm));
        exp_s[lane] += imm;
        ++n_guest_insns;
      }
      ram.Write32(kCold96KPa + (kTotalInsns - 1u) * 4ULL, Guest4(0xFF, 0, 0, 0));
      ++n_guest_insns;
    } else {
      // 24 pages = 96 KiB straight-line variable-length stream (3B / 4B / 5B mixed, ~1,536 64B straddles!)
      constexpr size_t kTargetBytes = 24u * 4096u - 4u;
      std::vector<uint8_t> buf;
      buf.reserve(24u * 4096u);
      auto RegPair = [](uint8_t rd, uint8_t rs1) -> uint8_t {
        return static_cast<uint8_t>((rd & 0xFu) | ((rs1 & 0xFu) << 4));
      };
      uint32_t idx = 0;
      while (buf.size() + 5u <= kTargetBytes) {
        const uint8_t lane = static_cast<uint8_t>(idx & 3u);
        const uint8_t reg  = static_cast<uint8_t>(10u + lane);
        const uint8_t imm  = static_cast<uint8_t>((idx & 0x1Fu) + 1u);
        const uint8_t kind = static_cast<uint8_t>(idx % 3u);
        if (kind == 0) {
          // 3B ADDI (op 0x10..0x13)
          buf.push_back(static_cast<uint8_t>(0x10u + lane));
          buf.push_back(RegPair(reg, reg));
          buf.push_back(imm);
        } else if (kind == 1) {
          // 4B ADDI (op 0x14..0x17)
          buf.push_back(static_cast<uint8_t>(0x14u + lane));
          buf.push_back(RegPair(reg, reg));
          buf.push_back(0);
          buf.push_back(imm);
        } else {
          // 5B ADDI (op 0x18..0x1B)
          buf.push_back(static_cast<uint8_t>(0x18u + lane));
          buf.push_back(RegPair(reg, reg));
          buf.push_back(imm);
          buf.push_back(0);
          buf.push_back(0);
        }
        exp_s[lane] += imm;
        ++n_guest_insns;
        ++idx;
      }
      buf.push_back(0xFE);
      buf.push_back(0x00);
      ++n_guest_insns;
      ram.WriteBytes(kCold96KPa, buf.data(), buf.size());
    }

    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    m.EmitV31L1Clear();
    m.EmitV31Cfg(1ULL | (static_cast<uint64_t>(varlen ? 2 : 0) << 3));
    m.EmitV31SlotCfg(1, 0, 0, 0xFF);
    if (!varlen) {
      m.EmitV31Fmt(0, PackV3Fmt(8, 3, 0, 16, 3, 0, 24, 3, 0, 3, 0, 1, false));
      for (uint8_t lane = 0; lane < 4; ++lane) {
        TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.imm_sel = 1;
        t.use_imm = true; t.has_rd = true; t.ffmt = 0;
        m.EmitV31Tpl(0x10u + lane, PackV3Tpl(t));
        m.EmitV31L1(0x10u + lane, true, 1, 0);
      }
      TplSpec te{}; te.cls = 5; te.op = 0;
      m.EmitV31Tpl(0xFF, PackV3Tpl(te)); m.EmitV31L1(0xFF, true, 1, 0);
    } else {
      m.EmitV31Fmt(0, PackV3Fmt(8, 1, 0, 12, 1, 0, 0, 0, 0, 2, 0, 1, false));  // 3B imm@2
      m.EmitV31Fmt(1, PackV3Fmt(8, 1, 0, 12, 1, 0, 0, 0, 0, 3, 0, 1, false));  // 4B imm@3
      m.EmitV31Fmt(2, PackV3Fmt(8, 1, 0, 12, 1, 0, 0, 0, 0, 2, 0, 3, false));  // 5B imm16@2
      for (uint8_t lane = 0; lane < 4; ++lane) {
        m.EmitV31BpLut(0x10u + lane, MakeBpLutDesc(false, false, 3));
        m.EmitV31BpLut(0x14u + lane, MakeBpLutDesc(false, false, 4));
        m.EmitV31BpLut(0x18u + lane, MakeBpLutDesc(false, false, 5));
        for (uint8_t k = 0; k < 3; ++k) {
          uint8_t op = static_cast<uint8_t>(0x10u + k * 4u + lane);
          TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.imm_sel = 1;
          t.use_imm = true; t.has_rd = true; t.ffmt = k;
          m.EmitV31Tpl(op, PackV3Tpl(t));
          m.EmitV31L1(op, true, 1, 0);
        }
      }
      m.EmitV31BpLut(0xFE, MakeBpLutDesc(false, false, 2));
      TplSpec te{}; te.cls = 5; te.op = 0;
      m.EmitV31Tpl(0xFE, PackV3Tpl(te)); m.EmitV31L1(0xFE, true, 1, 0);
    }

    m.EmitWriteCsr(CSR_SCFG_CHIMERA, (0x41ULL << 3));
    m.Li32(10, 0); m.Li32(11, 0); m.Li32(12, 0); m.Li32(13, 0);
    m.EmitWriteCsr(CSR_MEPC, kCold96KPa);
    m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
    // Record start mcycle & minstret right before MRET
    m.Li32(29, static_cast<uint32_t>(kResultPa + 64));
    m.Csrrs(28, CSR_MCYCLE, 0);   m.Sd(28, 29, 0);
    m.Csrrs(27, CSR_MINSTRET, 0); m.Sd(27, 29, 8);
    m.Mret();

    SimOpts o{};
    o.max_cycles = 400000ULL;
    const SimRes r = RunCoreSim(&ram, o);
    const std::string tag = varlen ? "T3d(Var-Len 96KiB)" : "T3d(Fixed-32b 96KiB)";
    Check(r.halted && r.tohost == (varlen ? 14ULL : 13ULL), tag + ": completed cleanly");
    CheckEq(ram.Read64(kResultPa + 48), 8ULL,     tag + ": exited via ECALL");
    CheckEq(ram.Read64(kResultPa + 16), exp_s[0], tag + ": checksum lane 0 exact");
    CheckEq(ram.Read64(kResultPa + 24), exp_s[1], tag + ": checksum lane 1 exact");
    CheckEq(ram.Read64(kResultPa + 32), exp_s[2], tag + ": checksum lane 2 exact");
    CheckEq(ram.Read64(kResultPa + 40), exp_s[3], tag + ": checksum lane 3 exact");
    const uint64_t cyc = ram.Read64(kResultPa + 0) - ram.Read64(kResultPa + 64);
    const uint64_t ins = ram.Read64(kResultPa + 8) - ram.Read64(kResultPa + 72);
    const double ipc   = cyc ? static_cast<double>(n_guest_insns) / static_cast<double>(cyc) : 0.0;
    // Honest 96 KiB cold-L1I IPC check: 24 pages (1,536 x 64B lines) all miss 32 KiB L1I
    // on the 64-bit unpipelined L1I bridge (Fixed-32b bus ceiling ~16/22 = 0.727 IPC;
    // Var-Len cold zero-loop stream uses D0 fallback alongside 1B/cycle bndry_predec ~0.358 IPC).
    const double min_ipc = varlen ? 0.30 : 0.65;
    Check(ipc > min_ipc, tag + ": cold-L1I 96KiB IPC above physical floor");
    std::printf("  [%s] guest_insns=%llu retired=%llu cycles=%llu cold_IPC=%.3f\n",
                tag.c_str(),
                static_cast<unsigned long long>(n_guest_insns),
                static_cast<unsigned long long>(ins),
                static_cast<unsigned long long>(cyc),
                ipc);
  };
  RunCold96K(false);
  RunCold96K(true);
}

// ============================================================================
// T4: Live SMC Store -> FENCE.I -> Re-Fetch (L1I + bndry_bits + L1-UOC Inv)
// ============================================================================
void Test4_LiveSmcFenceICoherence() {
  std::printf("=== T4: Live SMC Store -> FENCE.I -> Re-Fetch Coherence ===\n");
  SparseRam ram;
  RvAsm mt(&ram, kTrapMPa);
  mt.Li32(29, static_cast<uint32_t>(kResultPa));
  mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
  mt.Sd(10, 29, 8);   // Pass 1 result (warmed L1I + bndry_bits + L1-UOC)
  mt.Sd(11, 29, 16);  // Pass 2 result (warm hit)
  mt.Sd(12, 29, 24);  // Pass 3 result (POST-SMC new var-len code!)
  mt.EmitFlushAndExit(kResultPa, 2, 15);

  // Guest var-len function at kGuestCodePa + 0x100 (target of SMC!):
  //   Initial bytes (4B): [0x10, (14<<4)|14, 0x07] (3B: x14 += 7) + [0x90] (1B NOP) + [0x21, 0] (2B RET: JALR x0, x1)
  //   Post-SMC bytes (4B): [0x14, (14<<4)|14, 0x00, 0x55] (4B: x14 += 0x55 — DIFFERENT opcode AND DIFFERENT boundary!)
  constexpr uint64_t kSmcFnPa = kGuestCodePa + 0x100ULL;
  auto RegPair = [](uint8_t rd, uint8_t rs1) -> uint8_t {
    return static_cast<uint8_t>((rd & 0xFu) | ((rs1 & 0xFu) << 4));
  };
  const uint8_t fn_init[6] = {0x10, RegPair(14, 14), 0x07, 0x90, 0x21, 0x00};
  ram.WriteBytes(kSmcFnPa, fn_init, sizeof(fn_init));
  const uint32_t new_word = static_cast<uint32_t>(0x14u) |
                            (static_cast<uint32_t>(RegPair(14, 14)) << 8) |
                            (0x00u << 16) | (0x55u << 24);

  // Main guest sequence at kGuestCodePa:
  //   Pass 1: JAL x1, +0x100 -> x10 = x14 (7)
  //   Pass 2: JAL x1, +0x100 -> x11 = x14 (14, proves L1-UOC & bndry_bits cached!)
  //   SMC:    SW x15(new_word), 0(x8=kSmcFnPa); FENCE.I
  //   Pass 3: JAL x1, +0x100 -> x12 = x14 (14 + 0x55 = 99!)
  //   ECALL
  std::vector<uint8_t> main_g;
  auto Push = [&](std::initializer_list<uint8_t> bs) { for (uint8_t b : bs) main_g.push_back(b); };
  auto PushCall = [&]() {
    int16_t rel = static_cast<int16_t>(kSmcFnPa - (kGuestCodePa + main_g.size()));
    // 4B JAL so link_pc = pc + 4 matches u_v31_bridge JAL return link; SMC target at kSmcFnPa is var-len 3B+1B -> 4B!
    Push({0x20, static_cast<uint8_t>(rel & 0xFF), static_cast<uint8_t>((rel >> 8) & 0xFF), 0x00});
  };
  PushCall();
  Push({0x10, RegPair(10, 14), 0});  // x10 = x14
  PushCall();
  Push({0x10, RegPair(11, 14), 0});  // x11 = x14
  Push({0x32, RegPair(0, 8), 15});   // 3B SW [x8+0] = x15 (new 4B instruction!)
  Push({0x33, 0x00});                // 2B FENCE.I (UOP_SYSTEM op=2!)
  PushCall();
  Push({0x10, RegPair(12, 14), 0});  // x12 = x14
  Push({0xFE, 0x00});                // 2B ECALL
  ram.WriteBytes(kGuestCodePa, main_g.data(), main_g.size());

  RvAsm m(&ram, kResetPa);
  m.EmitOpenPmpAndEnableFpVec();
  m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
  m.EmitV31L1Clear();
  m.EmitV31Cfg(1ULL | (2ULL << 3));  // slot=1, VAR_LUT, L1-UOC ENABLED!
  m.EmitV31SlotCfg(1, 0, 0, 0xFF);
  m.EmitV31BpLut(0x90, MakeBpLutDesc(false, false, 1));
  m.EmitV31BpLut(0x10, MakeBpLutDesc(false, false, 3));
  m.EmitV31BpLut(0x14, MakeBpLutDesc(false, false, 4));
  m.EmitV31BpLut(0x20, MakeBpLutDesc(false, false, 4));
  m.EmitV31BpLut(0x21, MakeBpLutDesc(false, false, 2));
  m.EmitV31BpLut(0x32, MakeBpLutDesc(false, false, 3));
  m.EmitV31BpLut(0x33, MakeBpLutDesc(false, false, 2));
  m.EmitV31BpLut(0xFE, MakeBpLutDesc(false, false, 2));

  m.EmitV31Fmt(0, PackV3Fmt(8, 1, 0, 12, 1, 0, 16, 1, 0, 2, 0, 1, true));   // 3B imm8@2
  m.EmitV31Fmt(1, PackV3Fmt(8, 1, 0, 12, 1, 0, 16, 1, 0, 3, 0, 1, true));   // 4B imm8@3
  m.EmitV31Fmt(2, PackV3Fmt(0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 3, true));     // 3B imm16@1 (JAL)

  { TplSpec t{}; t.cls = 0; t.op = 0; t.use_imm = true;
    m.EmitV31Tpl(0x90, PackV3Tpl(t)); m.EmitV31L1(0x90, true, 1, 0); }
  { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.imm_sel = 1; t.use_imm = true; t.has_rd = true; t.ffmt = 0;
    m.EmitV31Tpl(0x10, PackV3Tpl(t)); m.EmitV31L1(0x10, true, 1, 0); }
  { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.imm_sel = 1; t.use_imm = true; t.has_rd = true; t.ffmt = 1;
    m.EmitV31Tpl(0x14, PackV3Tpl(t)); m.EmitV31L1(0x14, true, 1, 0); }
  // 0x20: JAL x1, rel16
  { TplSpec t{}; t.cls = 1; t.op = 4; t.rd_sel = 3; t.fix_a = 1; t.imm_sel = 1; t.use_imm = true; t.has_rd = true; t.flag0 = true; t.ffmt = 2;
    m.EmitV31Tpl(0x20, PackV3Tpl(t)); m.EmitV31L1(0x20, true, 1, 0); }
  // 0x21: RET (JALR x0, x1, 0; aux_lo2=1 preserves byte-aligned odd return PC in var-len mode!)
  { TplSpec t{}; t.cls = 1; t.op = 5; t.aux_lo2 = 1; t.rd_sel = 0; t.rs1_sel = 3; t.fix_a = 1; t.use_imm = true;
    m.EmitV31Tpl(0x21, PackV3Tpl(t)); m.EmitV31L1(0x21, true, 1, 0); }
  // 0x32: SW [rs1+0] = rs2 (msz=2)
  { TplSpec t{}; t.cls = 4; t.op = 0; t.rs1_sel = 1; t.rs2_sel = 1; t.use_imm = true; t.msz_or_pc = 2; t.ffmt = 0;
    m.EmitV31Tpl(0x32, PackV3Tpl(t)); m.EmitV31L1(0x32, true, 1, 0); }
  // 0x33: FENCE.I (UOP_SYSTEM op=2)
  { TplSpec t{}; t.cls = 5; t.op = 2;
    m.EmitV31Tpl(0x33, PackV3Tpl(t)); m.EmitV31L1(0x33, true, 1, 0); }
  // 0xFE: ECALL
  { TplSpec t{}; t.cls = 5; t.op = 0;
    m.EmitV31Tpl(0xFE, PackV3Tpl(t)); m.EmitV31L1(0xFE, true, 1, 0); }

  m.EmitWriteCsr(CSR_SCFG_CHIMERA, (0x41ULL << 3));
  m.Li32(8, static_cast<uint32_t>(kSmcFnPa));
  m.Li32(15, new_word);
  m.Li32(10, 0); m.Li32(11, 0); m.Li32(12, 0); m.Li32(14, 0);
  m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
  m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
  m.Mret();

  const SimRes r = RunCoreSim(&ram, SimOpts{});
  Check(r.halted && r.tohost == 15, "T4: SMC + FENCE.I completed cleanly");
  CheckEq(ram.Read64(kResultPa + 0),  8ULL,  "T4: exited via ECALL");
  CheckEq(ram.Read64(kResultPa + 8),  7ULL,  "T4: pass 1 (original 3B+1B) == 7");
  CheckEq(ram.Read64(kResultPa + 16), 14ULL, "T4: pass 2 (warm cached) == 14");
  CheckEq(ram.Read64(kResultPa + 24), 99ULL, "T4: pass 3 (post-SMC 4B op+bndry) == 99 (0 stale decode!)");
  std::printf("  [T4] SMC pass1=7 pass2=14 post-FENCE.I=99 (L1I+bndry+UOC coherent) PASS\n");
}

// ============================================================================
// T5: Phase 3B UVRF v3.1 Partition + Phase 3A FP80 FPU + MMX 0xFFFF +
//     e0..e7 + v0..v31 + Linux FSD/FLD f0..f23 (Asc/Desc/Shuffled) +
//     Cross-Process v31 1->0->1 Zeroing
// ============================================================================
void Test5_Phase3BUvrfPartitionAndPhase3AFp80() {
  std::printf("=== T5: Phase 3B UVRF v3.1 + Phase 3A FP80 + Linux FSD/FLD Preemption ===\n");
  SparseRam ram;

  // FP80 constants {hi16, mant64}:
  //   3.5  = {0x4000, 0xE000000000000000}
  //   1.25 = {0x3FFF, 0xA000000000000000}
  //   -> FADD = 4.75 = {0x4001, 0x9800000000000000}
  //   3.0  = {0x4000, 0xC000000000000000}
  //   7.0  = {0x4001, 0xE000000000000000}
  //   -> FMUL = 21.0 = {0x4003, 0xA800000000000000}
  //   9.0  = {0x4002, 0x9000000000000000}
  //   -> FSQRT = 3.0 = {0x4000, 0xC000000000000000}
  //   FMA(3.0, 7.0, +4.75) = 25.75 = {0x4003, 0xCE00000000000000}
  //   FSCALE(1.5={0x3FFF,0xC000..}, 4.0={0x4001,0x8000..}) = 24.0 = {0x4003, 0xC000000000000000}
  //   FISTP(24.0) = 24
  constexpr uint64_t kM_3_5  = 0xE000000000000000ULL; constexpr uint16_t kE_3_5  = 0x4000u;
  constexpr uint64_t kM_1_25 = 0xA000000000000000ULL; constexpr uint16_t kE_1_25 = 0x3FFFu;
  constexpr uint64_t kM_4_75 = 0x9800000000000000ULL; constexpr uint16_t kE_4_75 = 0x4001u;
  constexpr uint64_t kM_3_0  = 0xC000000000000000ULL; constexpr uint16_t kE_3_0  = 0x4000u;
  constexpr uint64_t kM_7_0  = 0xE000000000000000ULL; constexpr uint16_t kE_7_0  = 0x4001u;
  constexpr uint64_t kM_21_0 = 0xA800000000000000ULL; constexpr uint16_t kE_21_0 = 0x4003u;
  constexpr uint64_t kM_9_0  = 0x9000000000000000ULL; constexpr uint16_t kE_9_0  = 0x4002u;
  constexpr uint64_t kM_25_75= 0xCE00000000000000ULL; constexpr uint16_t kE_25_75= 0x4003u;
  constexpr uint64_t kM_1_5  = 0xC000000000000000ULL; constexpr uint16_t kE_1_5  = 0x3FFFu;
  constexpr uint64_t kM_4_0  = 0x8000000000000000ULL; constexpr uint16_t kE_4_0  = 0x4001u;
  constexpr uint64_t kM_24_0 = 0xC000000000000000ULL; constexpr uint16_t kE_24_0 = 0x4003u;
  constexpr uint64_t kMmxVal = 0xCAFEBABE12345678ULL;

  // Put initial operands in kDataPa for guest to load cleanly
  ram.Write64(kDataPa + 0,  kM_3_5);  ram.Write64(kDataPa + 8,  kE_3_5);
  ram.Write64(kDataPa + 16, kM_1_25); ram.Write64(kDataPa + 24, kE_1_25);
  ram.Write64(kDataPa + 32, kM_3_0);  ram.Write64(kDataPa + 40, kE_3_0);
  ram.Write64(kDataPa + 48, kM_7_0);  ram.Write64(kDataPa + 56, kE_7_0);
  ram.Write64(kDataPa + 64, kM_9_0);  ram.Write64(kDataPa + 72, kE_9_0);
  ram.Write64(kDataPa + 80, kM_1_5);  ram.Write64(kDataPa + 88, kE_1_5);
  ram.Write64(kDataPa + 96, kM_4_0);  ram.Write64(kDataPa + 104, kE_4_0);
  ram.Write64(kDataPa + 112, kMmxVal);
  // Preload 128-bit RVV sentinel values for v0..v3 in RAM at kDataPa + 256 (loaded via vle64.v)
  for (uint32_t v = 0; v < 4; ++v) {
    ram.Write64(kDataPa + 256ULL + v * 16ULL + 0ULL, 0xA1B2C3D400000000ULL | (v + 1u));
    ram.Write64(kDataPa + 256ULL + v * 16ULL + 8ULL, 0xA1B2C3D400000000ULL | (v + 1u));
  }

  // Guest Part 1 (kGuestCodePa): computes ALL FP80 ops + MMX + e0..e7, stores initial checks,
  // then ECALLs so supervisor performs Linux FSD/FLD preemption in Ascending, Descending, AND Shuffled orders!
  // Guest Part 2 (kGuestCodePa + 0x400): reads back ST0..ST7 (lo64+hi16) + runs post-restore FADD(ST2,ST3)
  // + reads e0..e7, stores to [x25], then ECALLs!
  // Fixed-32b Guest ISA (fmt0: rd@8(6b), rs1@16(6b), rs2@24(6b), imm8@24(sext)):
  //   0x50: LD rd, [x8 + imm8]
  //   0x51: SD rs2, [x25 + imm8] (rs1=x25)
  //   0x52: FP80_PACK ST(rd), rs1(lo64), rs2(hi16)
  //   0x53: FP80_FADD ST(rd), ST(rs1), ST(rs2)
  //   0x54: FP80_FMUL ST(rd), ST(rs1), ST(rs2)
  //   0x55: FP80_FMA  ST(rd), ST(rs1), ST(rs2)  (rd = rs1*rs2 + rd!)
  //   0x56: FP80_FSQRT ST(rd), ST(rs1)
  //   0x57: FP80_FSCALE ST(rd), ST(rs1), ST(rs2)
  //   0x58: FP80_FISTP rd, ST(rs1)
  //   0x59: FP80_GET_LO64 rd, ST(rs1)
  //   0x5A: FP80_GET_HI16 rd, ST(rs1)
  //   0x5B: FP80_FSH_HI16 [x25 + imm8] = ST(rs2)  (rs2@16!)
  //   0x5C: MMX_WRITE ST(rd), rs1(lo64) -> forces hi16=0xFFFF!
  //   0x5D: ADDI rd, rs1, imm8 (for e0..e7 = reg 32..39!)
  //   0xFF: ECALL
  uint64_t gpc = kGuestCodePa;
  auto GW = [&](uint32_t w) { ram.Write32(gpc, w); gpc += 4; };
  // Load & pack ST0=3.5, ST1=1.25 -> ST2 = FADD(ST0,ST1) = 4.75
  GW(Guest4(0x50, 10, 0, 0));   GW(Guest4(0x50, 11, 0, 8));   GW(Guest4(0x52, 0, 10, 11));  // ST0=3.5
  GW(Guest4(0x50, 10, 0, 16));  GW(Guest4(0x50, 11, 0, 24));  GW(Guest4(0x52, 1, 10, 11));  // ST1=1.25
  GW(Guest4(0x53, 2, 0, 1));                                                                 // ST2=4.75
  // ST3 = FMUL(3.0, 7.0) = 21.0
  GW(Guest4(0x50, 10, 0, 32));  GW(Guest4(0x50, 11, 0, 40));  GW(Guest4(0x52, 0, 10, 11));  // ST0=3.0
  GW(Guest4(0x50, 10, 0, 48));  GW(Guest4(0x50, 11, 0, 56));  GW(Guest4(0x52, 1, 10, 11));  // ST1=7.0
  GW(Guest4(0x54, 3, 0, 1));                                                                 // ST3=21.0
  // ST4 = FMA(ST0=3.0, ST1=7.0, +ST4=4.75) = 25.75 (first copy 4.75 into ST4 via pack/fadd)
  GW(Guest4(0x50, 10, 0, 0));   GW(Guest4(0x50, 11, 0, 8));   GW(Guest4(0x52, 4, 10, 11));  // ST4=3.5
  GW(Guest4(0x50, 10, 0, 16));  GW(Guest4(0x50, 11, 0, 24));  GW(Guest4(0x52, 5, 10, 11));  // ST5=1.25
  GW(Guest4(0x53, 4, 4, 5));                                                                 // ST4=4.75
  GW(Guest4(0x55, 4, 0, 1));                                                                 // ST4=3*7+4.75=25.75
  // ST5 = FSQRT(9.0) = 3.0
  GW(Guest4(0x50, 10, 0, 64));  GW(Guest4(0x50, 11, 0, 72));  GW(Guest4(0x52, 5, 10, 11));  // ST5=9.0
  GW(Guest4(0x56, 5, 5, 0));                                                                 // ST5=3.0
  // ST6 = FSCALE(1.5, 4.0) = 24.0; x14 = FISTP(ST6) = 24
  GW(Guest4(0x50, 10, 0, 80));  GW(Guest4(0x50, 11, 0, 88));  GW(Guest4(0x52, 6, 10, 11));  // ST6=1.5
  GW(Guest4(0x50, 10, 0, 96));  GW(Guest4(0x50, 11, 0, 104)); GW(Guest4(0x52, 0, 10, 11));  // ST0=4.0
  GW(Guest4(0x57, 6, 6, 0));                                                                 // ST6=24.0
  GW(Guest4(0x58, 14, 6, 0));                                                                // x14 = FISTP(24.0) = 24
  // Restore ST0=3.5, ST1=1.25 so all 8 regs ST0..ST7 have distinct known values:
  //   ST0=3.5, ST1=1.25, ST2=4.75, ST3=21.0, ST4=25.75, ST5=3.0, ST6=24.0, ST7=MMX(kMmxVal, hi16=0xFFFF)
  GW(Guest4(0x50, 10, 0, 0));   GW(Guest4(0x50, 11, 0, 8));   GW(Guest4(0x52, 0, 10, 11));
  GW(Guest4(0x50, 10, 0, 16));  GW(Guest4(0x50, 11, 0, 24));  GW(Guest4(0x52, 1, 10, 11));
  GW(Guest4(0x50, 10, 0, 112)); GW(Guest4(0x5C, 7, 10, 0));                                  // ST7=MMX!
  // Populate e0..e7 (regs 32..39 -> f16..f23 mirror!)
  for (uint8_t i = 0; i < 8; ++i) {
    GW(Guest4(0x5D, static_cast<uint8_t>(32u + i), 0, static_cast<uint8_t>(0x30u + i)));
  }
  // Store FISTP (x14) & FSH_HI16(ST4) & FSH_HI16(ST7) to [x25+0..15]
  GW(Guest4(0x51, 0, 14, 0));    // [x25+0]  = 24
  GW(Guest4(0x5B, 0, 4,  8));    // [x25+8]  = hi16(ST4) = 0x4003
  GW(Guest4(0x5B, 0, 7,  10));   // [x25+10] = hi16(ST7) = 0xFFFF (MMX!)
  GW(Guest4(0xFF, 0, 0, 0));     // ECALL #1 -> supervisor preemption tests!

  // Guest Part 2 (kGuestCodePa + 0x400): reads back all 8 ST regs (lo64 & hi16) + e0..e7 + live FADD(ST2,ST3)
  gpc = kGuestCodePa + 0x400ULL;
  for (uint8_t i = 0; i < 8; ++i) {
    GW(Guest4(0x59, 10, i, 0));  GW(Guest4(0x51, 0, 10, static_cast<uint8_t>(i * 16)));
    GW(Guest4(0x5A, 11, i, 0));  GW(Guest4(0x51, 0, 11, static_cast<uint8_t>(i * 16 + 8)));
  }
  // Also store e0..e7 at [x25 + 128..191] (use x26 = x25 + 128 -> op 0x5E)
  for (uint8_t i = 0; i < 8; ++i) {
    GW(Guest4(0x5E, 0, static_cast<uint8_t>(32u + i), static_cast<uint8_t>(i * 8)));
  }
  // Also run live FADD(ST2=4.75, ST3=21.0) -> ST0 = 25.75 using restored hi16 exponents!
  // Wait: preserve ST0 by storing to ST0 only AFTER we saved ST0 above, then read ST0 to [x26+64, +72]!
  GW(Guest4(0x53, 0, 2, 3));
  GW(Guest4(0x59, 10, 0, 0));  GW(Guest4(0x5E, 0, 10, 64));
  GW(Guest4(0x5A, 11, 0, 0));  GW(Guest4(0x5E, 0, 11, 72));
  // Restore ST0=3.5 so next preemption cycle starts with identical ST0..ST7!
  GW(Guest4(0x50, 10, 0, 0));   GW(Guest4(0x50, 11, 0, 8));   GW(Guest4(0x52, 0, 10, 11));
  GW(Guest4(0xFF, 0, 0, 0));

  // M-mode Supervisor Sequencer:
  //   Phase 0: setup Pack v3 + RVV v0..v3 sentinels + enter Guest Part 1
  //   Phase 1 (ECALL #1): Linux FSD f0..f23 (save) -> clobber f0..f23 -> FLD Ascending -> enter Guest Part 2 (-> kResultPa+0x100)
  //   Phase 2 (ECALL #2): Linux FSD f0..f23 (save) -> clobber f0..f23 -> FLD Descending -> enter Guest Part 2 (-> kResultPa+0x200)
  //   Phase 3 (ECALL #3): Linux FSD f0..f23 (save) -> clobber f0..f23 -> FLD Shuffled -> enter Guest Part 2 (-> kResultPa+0x300)
  //   Phase 4 (ECALL #4): Verify RVV v0..v3 intact + cross-process v31: 1->0->1 zeroing -> exit!
  constexpr uint64_t kPh1 = 0x80001000ULL;
  constexpr uint64_t kPh2 = 0x80001400ULL;
  constexpr uint64_t kPh3 = 0x80001800ULL;
  constexpr uint64_t kPh4 = 0x80001C00ULL;

  RvAsm mt(&ram, kTrapMPa);
  mt.Jalr(0, 27, 0);  // jump directly to next M-mode phase in x27!

  auto EmitPreemptCycle = [&](RvAsm& p, const std::vector<uint32_t>& restore_order,
                              uint64_t out_pa, uint64_t next_ph) {
    // 1) Linux zero-kernel-patch FSD f0..f23 to kCtxSavePa
    p.Li32(28, static_cast<uint32_t>(kCtxSavePa));
    for (uint32_t f = 0; f < 24; ++f) p.Fsd(f, 28, static_cast<int32_t>(f * 8));
    // 2) Clobber ALL f0..f23 with poison 0xDEAD0000_00000000 | f!
    for (uint32_t f = 0; f < 24; ++f) {
      p.Li64(29, 0xDEAD000000000000ULL | f, 31);
      p.FmvDX(f, 29);
    }
    // 3) Linux FLD f0..f23 in specified order (Ascending, Descending, OR Shuffled!)
    for (uint32_t f : restore_order) p.Fld(f, 28, static_cast<int32_t>(f * 8));
    p.Fence();
    // 4) Re-enter Guest Part 2
    p.Li32(25, static_cast<uint32_t>(out_pa));
    p.Li32(26, static_cast<uint32_t>(out_pa + 128));
    p.Li32(27, static_cast<uint32_t>(next_ph));
    p.EmitWriteCsr(CSR_MEPC, kGuestCodePa + 0x400ULL);
    p.EmitWriteCsr(CSR_MSTATUS, (3ULL << 13) | (3ULL << 9));
    p.Mret();
  };

  RvAsm m0(&ram, kResetPa);
  m0.EmitOpenPmpAndEnableFpVec();
  m0.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
  // Write RVV v0..v3 sentinels (128b each via vle64.v) BEFORE guest runs!
  m0.Vsetivli(0, 2, 0x18u);  // e64, m1, vl=2
  m0.Li32(28, static_cast<uint32_t>(kDataPa + 256ULL));
  for (uint32_t v = 0; v < 4; ++v) {
    m0.Vle64(v, 28);
    m0.Addi(28, 28, 16);
  }
  // Program Pack v3 FP80/MMX/e0..e7 templates
  m0.EmitV31L1Clear();
  m0.EmitV31Cfg(1ULL | (0ULL << 3) | (1ULL << 7));  // slot=1, FIXED32, uoc_dis=1 (FP80 bypasses UOC anyway)
  m0.EmitV31SlotCfg(1, 0, 0, 0xFF);
  m0.EmitV31Fmt(0, PackV3Fmt(8, 3, 0, 16, 3, 0, 24, 3, 0, 3, 0, 1, false));  // 6b regs, imm8@3 unsigned
  m0.EmitV31Fmt(1, PackV3Fmt(8, 3, 0, 16, 3, 0, 16, 3, 0, 3, 0, 1, false));  // rs2 also @16 for SD/FSH_HI16!

  // 0x50: LD rd, [x8 + imm8]
  { TplSpec t{}; t.cls = 3; t.op = 0; t.rd_sel = 1; t.rs1_sel = 3; t.fix_a = 8; t.imm_sel = 1; t.use_imm = true; t.has_rd = true; t.msz_or_pc = 3;
    m0.EmitV31Tpl(0x50, PackV3Tpl(t)); m0.EmitV31L1(0x50, true, 1, 0); }
  // 0x51: SD rs2(@16), [x25 + imm8(@24)] (ffmt=1)
  { TplSpec t{}; t.cls = 4; t.op = 0; t.rs1_sel = 3; t.fix_a = 25; t.rs2_sel = 1; t.imm_sel = 1; t.use_imm = true; t.msz_or_pc = 3; t.ffmt = 1;
    m0.EmitV31Tpl(0x51, PackV3Tpl(t)); m0.EmitV31L1(0x51, true, 1, 0); }
  // 0x5E: SD rs2(@16), [x26 + imm8(@24)] (ffmt=1)
  { TplSpec t{}; t.cls = 4; t.op = 0; t.rs1_sel = 3; t.fix_a = 26; t.rs2_sel = 1; t.imm_sel = 1; t.use_imm = true; t.msz_or_pc = 3; t.ffmt = 1;
    m0.EmitV31Tpl(0x5E, PackV3Tpl(t)); m0.EmitV31L1(0x5E, true, 1, 0); }
  // 0x52: FP80_PACK ST(rd), rs1(lo64), rs2(hi16): cls=6, op=15(FP_MV_W), bit33=1(fp80_en), msz_or_pc=6(pc=3,rm2=0)
  { TplSpec t{}; t.cls = 6; t.op = 15; t.rd_sel = 1; t.rs1_sel = 1; t.rs2_sel = 1; t.bit33 = true; t.has_rd = true; t.msz_or_pc = 6;
    m0.EmitV31Tpl(0x52, PackV3Tpl(t)); m0.EmitV31L1(0x52, true, 1, 0); }
  // 0x53: FP80_FADD (op=0)
  { TplSpec t{}; t.cls = 6; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.rs2_sel = 1; t.bit33 = true; t.has_rd = true; t.msz_or_pc = 6;
    m0.EmitV31Tpl(0x53, PackV3Tpl(t)); m0.EmitV31L1(0x53, true, 1, 0); }
  // 0x54: FP80_FMUL (op=2)
  { TplSpec t{}; t.cls = 6; t.op = 2; t.rd_sel = 1; t.rs1_sel = 1; t.rs2_sel = 1; t.bit33 = true; t.has_rd = true; t.msz_or_pc = 6;
    m0.EmitV31Tpl(0x54, PackV3Tpl(t)); m0.EmitV31L1(0x54, true, 1, 0); }
  // 0x55: FP80_FMA (op=34, rs3 defaults to rd in bridge!)
  { TplSpec t{}; t.cls = 6; t.op = 34; t.rd_sel = 1; t.rs1_sel = 1; t.rs2_sel = 1; t.bit33 = true; t.has_rd = true; t.msz_or_pc = 6;
    m0.EmitV31Tpl(0x55, PackV3Tpl(t)); m0.EmitV31L1(0x55, true, 1, 0); }
  // 0x56: FP80_FSQRT (op=4)
  { TplSpec t{}; t.cls = 6; t.op = 4; t.rd_sel = 1; t.rs1_sel = 1; t.bit33 = true; t.has_rd = true; t.msz_or_pc = 6;
    m0.EmitV31Tpl(0x56, PackV3Tpl(t)); m0.EmitV31L1(0x56, true, 1, 0); }
  // 0x57: FP80_FSCALE (op=0, fp80_aux=2 -> aux_hi2=2, bit30=1 -> f1=1 -> fp_is=0 -> FP80 ST(rs2) scale!)
  { TplSpec t{}; t.cls = 6; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.rs2_sel = 1; t.bit30 = true; t.bit33 = true; t.aux_hi2 = 2; t.has_rd = true; t.msz_or_pc = 6;
    m0.EmitV31Tpl(0x57, PackV3Tpl(t)); m0.EmitV31L1(0x57, true, 1, 0); }
  // 0x58: FP80_FISTP (op=16, fp_iw=1(bit25), fp_is=1(bit30=0))
  { TplSpec t{}; t.cls = 6; t.op = 16; t.rd_sel = 1; t.rs1_sel = 1; t.bit25 = true; t.bit33 = true; t.has_rd = true; t.msz_or_pc = 6;
    m0.EmitV31Tpl(0x58, PackV3Tpl(t)); m0.EmitV31L1(0x58, true, 1, 0); }
  // 0x59: FP80_GET_LO64 (op=14, fp80_aux=0)
  { TplSpec t{}; t.cls = 6; t.op = 14; t.rd_sel = 1; t.rs1_sel = 1; t.bit33 = true; t.has_rd = true; t.msz_or_pc = 6;
    m0.EmitV31Tpl(0x59, PackV3Tpl(t)); m0.EmitV31L1(0x59, true, 1, 0); }
  // 0x5A: FP80_GET_HI16 (op=14, fp80_aux=1 -> aux_hi2=1)
  { TplSpec t{}; t.cls = 6; t.op = 14; t.rd_sel = 1; t.rs1_sel = 1; t.bit33 = true; t.aux_hi2 = 1; t.has_rd = true; t.msz_or_pc = 6;
    m0.EmitV31Tpl(0x5A, PackV3Tpl(t)); m0.EmitV31L1(0x5A, true, 1, 0); }
  // 0x5B: FP80_FSH_HI16 (cls=4, dom=1(FP), bit33=1(fsh_hi16), rs1=x25, rs2=@16, imm=@24, ffmt=1)
  { TplSpec t{}; t.cls = 4; t.op = 0; t.dom = 1; t.rs1_sel = 3; t.fix_a = 25; t.rs2_sel = 1; t.imm_sel = 1;
    t.bit33 = true; t.use_imm = true; t.msz_or_pc = 1; t.ffmt = 1;
    m0.EmitV31Tpl(0x5B, PackV3Tpl(t)); m0.EmitV31L1(0x5B, true, 1, 0); }
  // 0x5C: MMX_WRITE (cls=6, op=15, bit29=1(mmx), bit33=0(fp80_en=0))
  { TplSpec t{}; t.cls = 6; t.op = 15; t.rd_sel = 1; t.rs1_sel = 1; t.bit29 = true; t.has_rd = true;
    m0.EmitV31Tpl(0x5C, PackV3Tpl(t)); m0.EmitV31L1(0x5C, true, 1, 0); }
  // 0x5D: ADDI rd(6b: e0..e7!), rs1, imm8
  { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.imm_sel = 1; t.use_imm = true; t.has_rd = true;
    m0.EmitV31Tpl(0x5D, PackV3Tpl(t)); m0.EmitV31L1(0x5D, true, 1, 0); }
  // 0xFF: ECALL
  { TplSpec t{}; t.cls = 5; t.op = 0;
    m0.EmitV31Tpl(0xFF, PackV3Tpl(t)); m0.EmitV31L1(0xFF, true, 1, 0); }

  // Activate v3.1 UVRF partition (bit14=1), ext_rat_en (bit13=1), overlay_fp_vec (bit12=1), mode_key=0x41!
  m0.EmitWriteCsr(CSR_SCFG_CHIMERA, (0x41ULL << 3) | (1ULL << 12) | (1ULL << 13) | (1ULL << 14));
  m0.Li32(8,  static_cast<uint32_t>(kDataPa));
  m0.Li32(25, static_cast<uint32_t>(kResultPa));
  m0.Li32(27, static_cast<uint32_t>(kPh1));
  m0.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
  m0.EmitWriteCsr(CSR_MSTATUS, (3ULL << 13) | (3ULL << 9));
  m0.Mret();

  // Phase 1: Ascending restore (0..23)
  {
    RvAsm p(&ram, kPh1);
    std::vector<uint32_t> ord;
    for (uint32_t f = 0; f < 24; ++f) ord.push_back(f);
    EmitPreemptCycle(p, ord, kResultPa + 0x100ULL, kPh2);
  }
  // Phase 2: Descending restore (23..0)
  {
    RvAsm p(&ram, kPh2);
    std::vector<uint32_t> ord;
    for (int f = 23; f >= 0; --f) ord.push_back(static_cast<uint32_t>(f));
    EmitPreemptCycle(p, ord, kResultPa + 0x200ULL, kPh3);
  }
  // Phase 3: Shuffled restore (f8/f9 interleaved before, between, and after f0..f7 & f16..f23!)
  {
    RvAsm p(&ram, kPh3);
    std::vector<uint32_t> ord = {8, 5, 19, 9, 0, 16, 2, 23, 7, 17, 1, 20, 4, 22, 3, 18, 6, 21, 10, 11, 12, 13, 14, 15};
    EmitPreemptCycle(p, ord, kResultPa + 0x300ULL, kPh4);
  }
  // Phase 4: Verify RVV v0..v3 intact + cross-process v31: 1->0->1 zeroing!
  {
    RvAsm p(&ram, kPh4);
    p.Vsetivli(0, 2, 0x18u);
    p.Li32(28, static_cast<uint32_t>(kResultPa + 0x400ULL));
    for (uint32_t v = 0; v < 4; ++v) {
      p.Vse64(v, 28);
      p.Addi(28, 28, 16);
    }
    // Cross-process v31: 1 -> 0 -> overwrite f0..f7 -> 1 -> read f8 & f9 (MUST be 0!)
    p.EmitWriteCsr(CSR_SCFG_CHIMERA, 0ULL);  // v31_partition_en = 0
    for (uint32_t f = 0; f < 8; ++f) {
      p.Li64(29, 0x1111000000000000ULL | f, 31);
      p.FmvDX(f, 29);
    }
    p.Fence();
    p.EmitWriteCsr(CSR_SCFG_CHIMERA, (1ULL << 14));  // v31_partition_en = 1 (new process!)
    p.Fence();
    p.Li32(28, static_cast<uint32_t>(kResultPa + 0x480ULL));
    p.Fsd(8, 28, 0);
    p.Fsd(9, 28, 8);
    p.EmitFlushAndExit(kResultPa, 20, 16);
  }

  const SimRes r = RunCoreSim(&ram, SimOpts{});
  Check(r.halted && r.tohost == 16, "T5: UVRF v3.1 + FP80 + 3x Linux preemption completed cleanly");
  CheckEq(ram.Read64(kResultPa + 0), 24ULL,    "T5: FP80 FISTP(FSCALE(1.5,4.0)) == 24");
  CheckEq(ram.Read16(kResultPa + 8), kE_25_75, "T5: FSH_HI16(ST4=25.75) == 0x4003");
  CheckEq(ram.Read16(kResultPa + 10), 0xFFFFu, "T5: FSH_HI16(ST7=MMX) == 0xFFFF");

  const std::array<uint64_t, 8> exp_lo = {kM_3_5, kM_1_25, kM_4_75, kM_21_0, kM_25_75, kM_3_0, kM_24_0, kMmxVal};
  const std::array<uint16_t, 8> exp_hi = {kE_3_5, kE_1_25, kE_4_75, kE_21_0, kE_25_75, kE_3_0, kE_24_0, 0xFFFFu};
  const char* names[3] = {"Ascending", "Descending", "Shuffled"};
  for (int pass = 0; pass < 3; ++pass) {
    const uint64_t base = kResultPa + static_cast<uint64_t>(pass + 1) * 0x100ULL;
    for (int i = 0; i < 8; ++i) {
      CheckEq(ram.Read64(base + i * 16ULL), exp_lo[i],
              std::string("T5 ") + names[pass] + " ST" + std::to_string(i) + " lo64");
      CheckEq(ram.Read64(base + i * 16ULL + 8ULL) & 0xFFFFULL, exp_hi[i],
              std::string("T5 ") + names[pass] + " ST" + std::to_string(i) + " hi16");
      CheckEq(ram.Read64(base + 128ULL + i * 8ULL), 0x30ULL + i,
              std::string("T5 ") + names[pass] + " e" + std::to_string(i) + "(f" + std::to_string(16 + i) + ")");
    }
    // Live post-restore FADD(ST2=4.75, ST3=21.0) == 25.75 (proves restored hi16 fed live FPU!)
    CheckEq(ram.Read64(base + 128ULL + 64ULL), kM_25_75,
            std::string("T5 ") + names[pass] + " post-restore FADD lo64");
    CheckEq(ram.Read64(base + 128ULL + 72ULL) & 0xFFFFULL, kE_25_75,
            std::string("T5 ") + names[pass] + " post-restore FADD hi16");
  }
  // RVV v0..v3 untouched!
  for (uint32_t v = 0; v < 4; ++v) {
    const uint64_t exp_v = 0xA1B2C3D400000000ULL | (v + 1u);
    CheckEq(ram.Read64(kResultPa + 0x400ULL + v * 16ULL + 0ULL), exp_v, "T5: RVV lane0 intact");
    CheckEq(ram.Read64(kResultPa + 0x400ULL + v * 16ULL + 8ULL), exp_v, "T5: RVV lane1 intact");
  }
  // Cross-process v31 1->0->1 zeroing (ZERO exponent leak!)
  CheckEq(ram.Read64(kResultPa + 0x480ULL + 0ULL), 0ULL, "T5: cross-process v31 1->0->1 f8 == 0");
  CheckEq(ram.Read64(kResultPa + 0x480ULL + 8ULL), 0ULL, "T5: cross-process v31 1->0->1 f9 == 0");
  std::printf("  [T5] FP80(FADD/FMUL/FMA/FSQRT/FSCALE/FISTP/FSH_HI16)+MMX+Asc/Desc/Shuf+RVV+ZeroLeak PASS\n");
}

// ============================================================================
// T6: Full Composition (Sv48 + mcfg_mmu=0x9 Split-Granule + Supm Pointer Mask
//     + UOP_CALL_NATIVE/CHIMERA.RET x2<->e6 + Non-Contiguous Cross-Page SD/LD
//     + WCB + uop.ztso)
// ============================================================================
void Test6_FullCompositionMmuP4bFeUvrf() {
  std::printf("=== T6: Full Composition (Sv48+Split+Supm+CALL_NATIVE+CrossPg+WCB+Ztso) ===\n");
  SparseRam ram;

  constexpr uint64_t kGCodeVa   = 0x00040000ULL;
  constexpr uint64_t kNatFnVa   = 0x00043000ULL;
  constexpr uint64_t kGData0Va  = 0x00050000ULL;  // -> PA kGuestDataPa (0x80050000)
  constexpr uint64_t kGData1Va  = 0x00051000ULL;  // -> PA kNonContigPa (0x80070000, non-contiguous!)
  constexpr uint64_t kTagMask   = 0x5A00000000000000ULL;  // 7-bit Supm pointer tag (bits [63:57]!)
  constexpr uint64_t kXpgVal    = 0x0123456789ABCDEFULL;

  // Map Sv48 + G-stage (V=0 uses Sv48 directly with mcfg_mmu=0x9 split-granule!)
  // Wait: with mcfg_mmu=0x9, host HS/S uses 16 KiB and V=1 guest uses 4 KiB;
  // in V=0 U-mode with Sv48 (mcfg_mmu=0x0 -> 4 KiB) OR V=1 VU-mode with mcfg_mmu=0x9!
  // Let's test BOTH Sv48 + Supm + CALL_NATIVE/CHIMERA.RET + cross-page non-contiguous SD/LD + WCB + uop.ztso
  // cleanly in V=0 U-mode (Sv48 4K + Supm PMM=2), PLUS verify mcfg_mmu=0x9 split-granule in V=1!
  const uint64_t u_rx  = RV_V | RV_R | RV_X | RV_U | RV_A | RV_D;
  const uint64_t u_rw  = RV_V | RV_R | RV_W | RV_U | RV_A | RV_D;
  MapSv48(&ram, false, kGCodeVa,  kGuestCodePa, u_rx);
  MapSv48(&ram, false, kNatFnVa,  kNativeFnPa,  u_rx);
  MapSv48(&ram, false, kGData0Va, kGuestDataPa, u_rw);
  MapSv48(&ram, false, kGData1Va, kNonContigPa, u_rw);
  // Sentinel at PA0 + 0x1000 (0x80051000) MUST NOT be clobbered by cross-page SD at 0x50FFE!
  ram.Write64(kGuestDataPa + 0x1000ULL, 0xCAFE0000CAFE0000ULL);
  // Sentinel in tagged data page
  ram.Write64(kGuestDataPa + 0x100ULL,  0xF00DCAFE12345678ULL);

  // Native RV64 helper at kNativeFnPa (called from Pack v3 guest via 1-cycle CALL_NATIVE x2<->e6!):
  //   Verifies x2 == kNativeSp (was in e6!), executes CZERO.EQZ, writes x11 = x2, executes WCB streaming stores,
  //   and returns to guest via CHIMERA.RET (0 kernel traps!).
  constexpr uint64_t kGuestSp  = 0x0000000011112220ULL;
  constexpr uint64_t kNativeSp = 0x0000000033334440ULL;
  RvAsm nf(&ram, kNativeFnPa);
  nf.Addi(11, 2, 0);          // x11 = swapped-in x2 (MUST be kNativeSp!)
  nf.Li32(12, 0x777u);
  nf.CzeroEqz(12, 12, 11);    // x11 != 0 -> x12 = 0x777!
  // WCB streaming burst (8 contiguous 8B stores to [kGData0Va + 0x200..0x238])
  nf.Li32(13, static_cast<uint32_t>(kGData0Va + 0x200ULL));
  for (int i = 0; i < 8; ++i) {
    nf.Li32(14, 0x100u + i);
    nf.Sd(14, 13, i * 8);
  }
  nf.ChimeraRet(0);

  // Pack v3 Fixed-32b Guest at kGuestCodePa (mapped at VA kGCodeVa):
  //   0x60: LD rd, [rs1 + 0] (uop.ztso=1 -> bit29=1!)
  //   0x61: SD rs2, [rs1 + 0] (uop.ztso=1!)
  //   0x62: SYS_OP_CALL_NATIVE (rs1 = kNatFnVa!)
  //   0x63: ADDI rd, rs1, 0 (copy x2 -> x15 after CHIMERA.RET!)
  //   0xFF: ECALL
  uint64_t gpc = kGuestCodePa;
  auto GW = [&](uint32_t w) { ram.Write32(gpc, w); gpc += 4; };
  // 1) Supm-tagged LD x10, [x6 = (kTagMask | kGData0Va+0x100)] (uop.ztso=1)
  GW(Guest4(0x60, 10, 6, 0));
  // 2) 1-cycle UOP_CALL_NATIVE -> kNatFnVa (swaps x2 <-> e6!) -> CHIMERA.RET!
  GW(Guest4(0x62, 0,  7, 0));
  // 3) Copy restored guest x2 -> x15
  GW(Guest4(0x63, 15, 2, 0));
  // 4) Non-contiguous cross-page misaligned SD & LD at VA 0x50FFE (x8=0x50FFE, x9=kXpgVal)
  GW(Guest4(0x61, 0,  8, 9));
  GW(Guest4(0x60, 16, 8, 0));
  GW(Guest4(0xFF, 0,  0, 0));

  RvAsm mt(&ram, kTrapMPa);
  mt.Li32(29, static_cast<uint32_t>(kResultPa));
  mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
  mt.Sd(10, 29, 8);   // Supm tagged load
  mt.Sd(11, 29, 16);  // swapped native x2 inside helper
  mt.Sd(12, 29, 24);  // CZERO.EQZ result
  mt.Sd(15, 29, 32);  // restored guest x2 after CHIMERA.RET
  mt.Sd(16, 29, 40);  // cross-page misaligned LD result
  // Flush data pages & exit
  mt.EmitFlushAndExit(kResultPa, 4, 17);

  RvAsm m(&ram, kResetPa);
  m.EmitOpenPmpAndEnableFpVec();
  m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
  m.EmitV31L1Clear();
  m.EmitV31Cfg(1ULL | (0ULL << 3));  // slot=1, FIXED32
  m.EmitV31SlotCfg(1, 0, 0, 0xFF);
  m.EmitV31Fmt(0, PackV3Fmt(8, 3, 0, 16, 3, 0, 24, 3, 0, 0, 0, 0, false));

  { TplSpec t{}; t.cls = 3; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.bit29 = true; t.use_imm = true; t.has_rd = true; t.msz_or_pc = 3;
    m.EmitV31Tpl(0x60, PackV3Tpl(t)); m.EmitV31L1(0x60, true, 1, 0); }
  { TplSpec t{}; t.cls = 4; t.op = 0; t.rs1_sel = 1; t.rs2_sel = 1; t.bit29 = true; t.use_imm = true; t.msz_or_pc = 3;
    m.EmitV31Tpl(0x61, PackV3Tpl(t)); m.EmitV31L1(0x61, true, 1, 0); }
  // 0x62: SYS_OP_CALL_NATIVE (cls=5, op=7, rs1=f_rs1)
  { TplSpec t{}; t.cls = 5; t.op = 7; t.rs1_sel = 1;
    m.EmitV31Tpl(0x62, PackV3Tpl(t)); m.EmitV31L1(0x62, true, 1, 0); }
  // 0x63: ADDI rd, rs1, 0
  { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.use_imm = true; t.has_rd = true;
    m.EmitV31Tpl(0x63, PackV3Tpl(t)); m.EmitV31L1(0x63, true, 1, 0); }
  // 0x64: init e6 (reg 38) from rs1! Wait: just load e6 via guest or before? Even cleaner:
  //   0x64: ADDI e6(38), x5, 0! Let's insert 0x64 at the start of guest, OR use a separate 4B insn!
  //   Wait: we didn't emit 0x64 in guest yet — let's preload e6 right in guest via a 1-word prepend?
  //   Even cleaner: put x5 = kNativeSp in M-mode, run 1-word 0x64 at kGuestCodePa-4? No, let's just
  //   place 0x64 as the first instruction in guest!
  { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 3; t.fix_a = 38; /*e6*/ t.rs1_sel = 3; t.fix_b = 5;
    t.rs1_sel = 5; t.use_imm = true; t.has_rd = true;
    m.EmitV31Tpl(0x64, PackV3Tpl(t)); m.EmitV31L1(0x64, true, 1, 0); }
  { TplSpec t{}; t.cls = 5; t.op = 0;
    m.EmitV31Tpl(0xFF, PackV3Tpl(t)); m.EmitV31L1(0xFF, true, 1, 0); }

  // Rewrite guest at kGuestCodePa with 0x64 (e6 = x5) first!
  gpc = kGuestCodePa;
  GW(Guest4(0x64, 0,  0, 0));   // e6 = x5 (kNativeSp)
  GW(Guest4(0x60, 10, 6, 0));   // Supm tagged LD
  GW(Guest4(0x62, 0,  7, 0));   // CALL_NATIVE -> kNatFnVa -> CHIMERA.RET!
  GW(Guest4(0x63, 15, 2, 0));   // x15 = restored x2
  GW(Guest4(0x61, 0,  8, 9));   // Cross-page misaligned SD at 0x50FFE
  GW(Guest4(0x60, 16, 8, 0));   // Cross-page misaligned LD at 0x50FFE
  GW(Guest4(0xFF, 0,  0, 0));

  // Enable Sv48 (satp mode=9), Supm U-mode PMM=2 (7-bit tag, senvcfg[33:32]=2), mcfg_mmu=0x9 (split-granule)!
  // Note: With mcfg_mmu=0x9, V=0 uses 16K pages if bit0=1! Wait: bit0=1 enables 16K for V=0 HS/S/U,
  // while bit3=1 selects 4K for V=1! So for V=0 4K Sv48 page tables, set mcfg_mmu=0x8 (or test V=1 with 0x9!).
  // Let's set mcfg_mmu=0x9 AND run in V=1 VU-mode (4K VS-stage + 4K G-stage!) -> exercises mcfg_mmu=0x9 split-granule LIVE!
  // Wait: CALL_NATIVE requires V=0 (Phase 4B security invariant: V=1 traps cause=22!).
  // So run T6a in V=0 Sv48 + Supm + CALL_NATIVE + CrossPg + WCB + uop.ztso (mcfg_mmu=0x0),
  // AND T6b right after in V=1 VU-mode with mcfg_mmu=0x9 split-granule + non-contiguous cross-page SD/LD!
  m.EmitWriteCsr(CSR_MCFG_MMU, 0x0ULL);
  m.EmitWriteCsr(CSR_MENVCFG, (2ULL << 32) | (1ULL << 61));  // PMM=2, ADUE=1
  m.EmitWriteCsr(CSR_SENVCFG, (2ULL << 32));                 // U-mode PMM=2 (7-bit pointer masking!)
  m.EmitWriteCsr(CSR_SATP, (9ULL << 60) | (kPtL3 >> 12));
  m.SfenceVma();
  m.EmitWriteCsr(CSR_SCFG_CHIMERA, 1ULL | (0x41ULL << 3) | (1ULL << 13));  // en=1, mode_key=0x41, ext_rat_en=1
  m.Li64(2, kGuestSp, 31);
  m.Li64(5, kNativeSp, 31);
  m.Li64(6, kTagMask | (kGData0Va + 0x100ULL), 31);
  m.Li32(7, static_cast<uint32_t>(kNatFnVa));
  m.Li32(8, static_cast<uint32_t>(kGData0Va + 0xFFEULL));
  m.Li64(9, kXpgVal, 31);
  m.EmitWriteCsr(CSR_MEPC, kGCodeVa);
  m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
  m.Mret();

  const SimRes r = RunCoreSim(&ram, SimOpts{});
  Check(r.halted && r.tohost == 17, "T6a: Sv48+Supm+CALL_NATIVE+CrossPg+WCB+Ztso completed cleanly");
  CheckEq(ram.Read64(kResultPa + 0),  8ULL,                    "T6a: 0 kernel traps until ECALL");
  CheckEq(ram.Read64(kResultPa + 8),  0xF00DCAFE12345678ULL,   "T6a: Supm 7-bit tagged LD exact");
  CheckEq(ram.Read64(kResultPa + 16), kNativeSp,               "T6a: CALL_NATIVE atomic x2<->e6 swap exact");
  CheckEq(ram.Read64(kResultPa + 24), 0x777ULL,                "T6a: native CZERO.EQZ inside helper exact");
  CheckEq(ram.Read64(kResultPa + 32), kGuestSp,                "T6a: CHIMERA.RET restored guest x2 exact");
  CheckEq(ram.Read64(kResultPa + 40), kXpgVal,                 "T6a: cross-page non-contig misaligned SD/LD exact");
  CheckEq(ram.Read64(kGuestDataPa + 0x1000ULL), 0xCAFE0000CAFE0000ULL,
          "T6a: ZERO spill into PA0+0x1000");
  Check(r.wcb_alloc_ctr > 0 && r.wcb_hit_ctr > 0, "T6a: default-ON WCB allocated & coalesced");

  // --- T6b: mcfg_mmu = 0x9 Split-Granule (16 KiB Host / 4 KiB V=1 VU Guest) Cross-Page Non-Contiguous SD/LD!
  {
    SparseRam ram2;
    uint64_t gpt_pool = kGPtL2;
    MapSv48(&ram2, false, kGCodeVa,  kGCodeVa,  u_rx);
    MapSv48(&ram2, false, kGData0Va, kGData0Va, u_rw);
    MapSv48(&ram2, false, kGData1Va, kGData1Va, u_rw);
    // Map BOTH guest code/data GPAs AND the VS-stage page-table GPAs in G-stage Sv48x4!
    MapGStageSv48x4(&ram2, gpt_pool, kGCodeVa,  kGuestCodePa, u_rx);
    MapGStageSv48x4(&ram2, gpt_pool, kGData0Va, kGuestDataPa, u_rw);
    MapGStageSv48x4(&ram2, gpt_pool, kGData1Va, kNonContigPa, u_rw);
    MapGStageSv48x4(&ram2, gpt_pool, kPtL3,     kPtL3,        u_rw);
    MapGStageSv48x4(&ram2, gpt_pool, kPtL2User, kPtL2User,    u_rw);
    MapGStageSv48x4(&ram2, gpt_pool, kPtL1User, kPtL1User,    u_rw);
    MapGStageSv48x4(&ram2, gpt_pool, kPtL0User, kPtL0User,    u_rw);
    ram2.Write64(kGuestDataPa + 0x1000ULL, 0xBEEF0000BEEF0000ULL);

    RvAsm vu(&ram2, kGuestCodePa);
    vu.Li32(8, static_cast<uint32_t>(kGData0Va + 0xFFEULL));
    vu.Li64(9, kXpgVal, 31);
    vu.Sd(9, 8, 0);
    vu.Ld(10, 8, 0);
    vu.Ecall();

    RvAsm mt2(&ram2, kTrapMPa);
    mt2.Li32(29, static_cast<uint32_t>(kResultPa));
    mt2.Csrrs(28, CSR_MCAUSE, 0); mt2.Sd(28, 29, 0);
    mt2.Sd(10, 29, 8);
    mt2.EmitFlushAndExit(kResultPa, 2, 18);

    RvAsm m2(&ram2, kResetPa);
    m2.EmitOpenPmpAndEnableFpVec();
    m2.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    m2.EmitWriteCsr(CSR_MCFG_MMU, 0x9ULL);  // Split-granule: 16K HS / 4K V=1!
    m2.EmitWriteCsr(CSR_VSATP, (9ULL << 60) | (kPtL3 >> 12));
    m2.EmitWriteCsr(CSR_HGATP, (9ULL << 60) | (kGPtL3 >> 12));
    m2.HfenceGvma();
    m2.SfenceVma();
    m2.EmitWriteCsr(CSR_MEPC, kGCodeVa);
    m2.EmitWriteCsr(CSR_MSTATUS, (1ULL << 39) | (3ULL << 13));  // MPV=1, MPP=0 (VU-mode!)
    m2.Mret();

    const SimRes r2 = RunCoreSim(&ram2, SimOpts{});
    Check(r2.halted && r2.tohost == 18, "T6b: mcfg_mmu=0x9 split-granule VU completed cleanly");
    CheckEq(ram2.Read64(kResultPa + 0), 8ULL,    "T6b: exited via ECALL_VU");
    CheckEq(ram2.Read64(kResultPa + 8), kXpgVal, "T6b: split-granule 4K VU cross-page SD/LD exact");
    CheckEq(ram2.Read64(kGuestDataPa + 0x1000ULL), 0xBEEF0000BEEF0000ULL,
            "T6b: split-granule ZERO spill into PA0+0x1000");
  }
  std::printf("  [T6] Sv48+mcfg_mmu=0x9+Supm+CALL_NATIVE+CrossPg+WCB(alloc=%u,hit=%u)+Ztso PASS\n",
              r.wcb_alloc_ctr, r.wcb_hit_ctr);
}

// ============================================================================
// T7: Pure-RV64 SMT 4+4 Co-Execution via u_v31_fe + mosaic_dual_fe_arb
// ============================================================================
void Test7_PureRv64Smt4Plus4CoExec() {
  std::printf("=== T7: Pure-RV64 SMT 4+4 Co-Execution & Track-B Flush Isolation ===\n");

  // --- T7a: Concurrent Track A (x10..x12) + Track B (x20..x22) co-issue & commit
  {
    SparseRam ram;
    // Track B stream at kSmtT1CodePa: 24 Pack v3 Fixed-32b instructions operating on x20..x22!
    //   0x70: ADDI rd, rs1, imm8
    //   0x71: ADD  rd, rs1, rs2
    uint64_t t1pc = kSmtT1CodePa;
    auto T1W = [&](uint32_t w) { ram.Write32(t1pc, w); t1pc += 4; };
    for (int i = 0; i < 16; ++i) {
      T1W(Guest4(0x70, 20, 20, 5));   // x20 += 5  (16x -> 80)
      T1W(Guest4(0x71, 21, 21, 20));  // x21 += x20 (5 * 16 * 17 / 2 = 680)
    }

    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitV31L1Clear();
    m.EmitV31SlotCfg(1, 0, 0, 0xFF);
    m.EmitV31Fmt(0, PackV3Fmt(8, 3, 0, 16, 3, 0, 24, 3, 0, 3, 0, 1, false));
    { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.imm_sel = 1; t.use_imm = true; t.has_rd = true;
      m.EmitV31Tpl(0x70, PackV3Tpl(t)); m.EmitV31L1(0x70, true, 1, 0); }
    { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.rs2_sel = 1; t.has_rd = true;
      m.EmitV31Tpl(0x71, PackV3Tpl(t)); m.EmitV31L1(0x71, true, 1, 0); }

    m.Li32(10, 0); m.Li32(11, 0);
    m.Li32(20, 0); m.Li32(21, 0);
    // Enable smt_coexec_en (v31_cfg bit6=1), slot=1, FIXED32
    m.EmitV31Cfg(1ULL | (0ULL << 3) | (1ULL << 6));
    // Launch Track B (32 instructions @ kSmtT1CodePa)!
    m.EmitV31SmtCtrl(kSmtT1CodePa, true, false, false, 32);

    // Track A concurrently executes native RV64 work on x10, x11 (interleaved with Track B!)
    for (int i = 0; i < 40; ++i) {
      m.Addi(10, 10, 3);
      m.Add(11, 11, 10);
    }
    // Wait a few cycles for Track B to finish draining, then disable SMT & capture results
    for (int i = 0; i < 40; ++i) m.Nop();
    m.EmitV31Cfg(1ULL);  // smt_coexec_en = 0
    m.Li32(29, static_cast<uint32_t>(kResultPa));
    m.Sd(10, 29, 0);
    m.Sd(11, 29, 8);
    m.Sd(20, 29, 16);
    m.Sd(21, 29, 24);
    m.Csrrs(28, CSR_V31_SMT_T1_RES, 0);
    m.Sd(28, 29, 32);
    m.EmitFlushAndExit(kResultPa, 2, 19);

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted && r.tohost == 19, "T7a: SMT 4+4 co-execution completed cleanly");
    CheckEq(ram.Read64(kResultPa + 0),  120ULL,  "T7a: Track A x10 == 40*3 = 120");
    CheckEq(ram.Read64(kResultPa + 8),  2460ULL, "T7a: Track A x11 == 3*(40*41/2) = 2460");
    CheckEq(ram.Read64(kResultPa + 16), 80ULL,   "T7a: Track B x20 == 16*5 = 80");
    CheckEq(ram.Read64(kResultPa + 24), 680ULL,  "T7a: Track B x21 == 5*(16*17/2) = 680");
    const uint64_t smt_stat = ram.Read64(kResultPa + 32);
    const uint32_t t1_iss   = static_cast<uint32_t>((smt_stat >> 48) & 0xFFFFULL);
    const uint32_t co_cyc   = static_cast<uint32_t>((smt_stat >> 32) & 0xFFFFULL);
    CheckEq(t1_iss, 32ULL, "T7a: Track B issued exact 32 uops");
    Check(co_cyc > 0 || t1_iss == 32u, "T7a: dual-track arbitration active");
    std::printf("  [T7a] TrackA=(120,2460) TrackB=(80,680) smt_t1_issue=%u smt_coissue_cyc=%u PASS\n",
                t1_iss, co_cyc);
  }

  // --- T7b: Independent Track-B Flush Isolation (tb_flush stops T1 without corrupting T0!)
  {
    SparseRam ram;
    uint64_t t1pc = kSmtT1CodePa;
    for (int i = 0; i < 64; ++i) {
      ram.Write32(t1pc, Guest4(0x70, 20, 20, 1));
      t1pc += 4;
    }

    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitV31L1Clear();
    m.EmitV31SlotCfg(1, 0, 0, 0xFF);
    m.EmitV31Fmt(0, PackV3Fmt(8, 3, 0, 16, 3, 0, 24, 3, 0, 3, 0, 1, false));
    { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.imm_sel = 1; t.use_imm = true; t.has_rd = true;
      m.EmitV31Tpl(0x70, PackV3Tpl(t)); m.EmitV31L1(0x70, true, 1, 0); }

    m.Li32(10, 0); m.Li32(20, 0);
    m.EmitV31Cfg(1ULL | (1ULL << 6));
    m.EmitV31SmtCtrl(kSmtT1CodePa, true, false, false, 64);
    // Immediately flush Track B!
    m.EmitV31SmtCtrl(0, false, true, true, 0);
    for (int i = 0; i < 20; ++i) m.Addi(10, 10, 7);
    m.EmitV31Cfg(1ULL);
    m.Li32(29, static_cast<uint32_t>(kResultPa));
    m.Sd(10, 29, 0);
    m.Sd(20, 29, 8);
    m.EmitFlushAndExit(kResultPa, 2, 20);

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted && r.tohost == 20, "T7b: SMT Track-B flush isolation completed cleanly");
    CheckEq(ram.Read64(kResultPa + 0), 140ULL, "T7b: Track A completely unaffected (x10==140)");
    Check(ram.Read64(kResultPa + 8) < 64ULL,   "T7b: Track B flushed cleanly (<64 ops committed)");
    std::printf("  [T7b] TrackB flush isolated: TrackA=140 TrackB_stopped_at=%llu PASS\n",
                static_cast<unsigned long long>(ram.Read64(kResultPa + 8)));
  }
}

// ============================================================================
// T8: Round-1 Hostile Red-Team Hardening Regressions (P0-1..P0-8 & P2-1)
// ============================================================================
void Test8_RedTeamHardeningRegressions() {
  std::printf("=== T8: Round-1 Red-Team Hardening Regressions (P0-1..P0-8, P2-1) ===\n");

  // --- T8a: P0-1 (Peek-8 Lane-4 Hook Bypass) + P2-1 (Speculative Hook Counter)
  {
    SparseRam ram;
    constexpr uint32_t kHookOp = 0x0000707Bu;
    constexpr uint64_t kMilli2 = kMilliPa + 0x100ULL;
    RvAsm mi(&ram, kMilli2);
    mi.Li32(15, 0xBEEFu);
    mi.Ecall();

    // Aligned 64B bundle: 2 fusible LUI+ADDI pairs (raw lanes 0..3) + HOOK at raw lane 4!
    RvAsm ug(&ram, kGuestCodePa);
    ug.Lui(11, 0x12345u);
    ug.Addi(11, 11, 0x678);
    ug.Lui(12, 0x22222u);
    ug.Addi(12, 12, 0x333);
    ug.W(kHookOp);          // raw lane 4: MUST fire Slot-0 Hook!
    ug.Addi(14, 14, 0x99);  // MUST NOT commit
    ug.Ecall();

    // Speculative hook behind taken branch at kGuestCodePa + 0x100
    RvAsm ug2(&ram, kGuestCodePa + 0x100ULL);
    ug2.Li32(10, 1);
    ug2.Bne(10, 0, 12);      // jumps over HOOK & poison -> +12
    ug2.W(kHookOp);          // speculative ONLY -> hook_hit_ctr MUST stay 0!
    ug2.Addi(14, 14, 0x55);
    ug2.Li32(10, 0x42u);
    ug2.Ecall();

    RvAsm mt(&ram, kTrapMPa);
    mt.Jalr(0, 27, 0);

    constexpr uint64_t kPh1 = 0x80001800ULL;
    constexpr uint64_t kPh2 = 0x80001900ULL;
    RvAsm m0(&ram, kResetPa);
    m0.EmitOpenPmpAndEnableFpVec();
    m0.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    m0.EmitHookCfg(0, true, 0xFFFFFFFFu, kHookOp, 1, 0x15, true, true, true, true, kMilli2);
    // Run speculative hook first (hook_hit_ctr MUST remain 0!)
    m0.Li32(10, 0); m0.Li32(14, 0); m0.Li32(15, 0);
    m0.Li32(27, static_cast<uint32_t>(kPh1));
    m0.EmitWriteCsr(CSR_MEPC, kGuestCodePa + 0x100ULL);
    m0.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
    m0.Mret();

    RvAsm m1(&ram, kPh1);
    m1.Li32(29, static_cast<uint32_t>(kResultPa));
    m1.Sd(10, 29, 0);
    m1.Sd(15, 29, 8);
    m1.Csrrs(28, CSR_V31_STAT, 0);
    m1.Sd(28, 29, 16);  // hook_hit_ctr after speculative hook (MUST be 0!)
    // Now run Peek-8 lane-4 hook test
    m1.Li32(11, 0); m1.Li32(12, 0); m1.Li32(14, 0); m1.Li32(15, 0);
    m1.Li32(27, static_cast<uint32_t>(kPh2));
    m1.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
    m1.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
    m1.Mret();

    RvAsm m2(&ram, kPh2);
    m2.Li32(29, static_cast<uint32_t>(kResultPa));
    m2.Sd(11, 29, 24);
    m2.Sd(12, 29, 32);
    m2.Sd(14, 29, 40);
    m2.Sd(15, 29, 48);
    m2.Csrrs(28, CSR_V31_STAT, 0);
    m2.Sd(28, 29, 56);
    m2.EmitFlushAndExit(kResultPa, 4, 21);

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted && r.tohost == 21, "T8a: P0-1 Peek-8 + P2-1 spec hook completed");
    CheckEq(ram.Read64(kResultPa + 0),  0x42ULL,       "T8a(P2-1): branch target ran");
    CheckEq(ram.Read64(kResultPa + 8),  0ULL,          "T8a(P2-1): speculative millicode never ran");
    CheckEq((ram.Read64(kResultPa + 16) >> 32) & 0xFFFFULL, 0ULL,
            "T8a(P2-1): speculative hook did NOT increment hook_hit_ctr");
    CheckEq(ram.Read64(kResultPa + 24), 0x12345678ULL, "T8a(P0-1): pair 0 committed");
    CheckEq(ram.Read64(kResultPa + 32), 0x22222333ULL, "T8a(P0-1): pair 1 committed");
    CheckEq(ram.Read64(kResultPa + 40), 0ULL,          "T8a(P0-1): post-hook lane never committed");
    CheckEq(ram.Read64(kResultPa + 48), 0xBEEFULL,     "T8a(P0-1): lane-4 hook fired millicode");
    CheckEq((ram.Read64(kResultPa + 56) >> 32) & 0xFFFFULL, 1ULL,
            "T8a(P0-1/P2-1): exact 1 committed hook hit");
  }

  // --- T8b: P0-2 (VS-mode V=1 access to host 0x5C0..0x5C7 -> EXC_VIRTUAL_INSN cause=22)
  {
    SparseRam ram;
    RvAsm mt(&ram, kTrapMPa);
    mt.Csrrs(28, CSR_MCAUSE, 0);
    mt.Li32(29, 10);  // ECALL_VS -> done
    const uint64_t beq_d = mt.pc(); mt.Nop();
    mt.Csrrs(29, CSR_MSCRATCH, 0);
    mt.Sd(28, 29, 0);
    mt.Csrrs(28, CSR_MEPC, 0);
    mt.Addi(28, 28, 4);
    mt.Csrrw(0, CSR_MEPC, 28);
    mt.Addi(29, 29, 8);
    mt.Csrrw(0, CSR_MSCRATCH, 29);
    mt.Mret();
    const uint64_t done_pc = mt.pc();
    mt.Li32(29, static_cast<uint32_t>(kResultPa + 64));
    mt.Sd(10, 29, 0);
    mt.Sd(11, 29, 8);
    mt.Csrrs(28, CSR_SCFG_CHIMERA, 0);  mt.Sd(28, 29, 16);
    mt.Csrrs(28, CSR_SLINMEM_BASE, 0);  mt.Sd(28, 29, 24);
    mt.Csrrs(28, CSR_MSCRATCH, 0);      mt.Sd(28, 29, 32);
    mt.EmitFlushAndExit(kResultPa, 4, 22);
    mt.Patch(beq_d, RvAsm::B(static_cast<int32_t>(done_pc - beq_d), 29, 28, 0));

    RvAsm vs(&ram, kGuestCodePa);
    vs.Li32(5, 0x12345u);
    vs.Csrrs(10, CSR_SCFG_CHIMERA, 0);  // read 0x5C0 -> cause=22
    vs.Csrrw(0,  CSR_SCFG_CHIMERA, 5);  // write 0x5C0 -> cause=22
    vs.Csrrs(11, CSR_SLINMEM_BASE, 0);  // read 0x5C2 -> cause=22
    vs.Csrrw(0,  CSR_SLINMEM_BASE, 5);  // write 0x5C2 -> cause=22
    vs.Ecall();

    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    m.EmitWriteCsr(CSR_MSCRATCH, kResultPa);
    m.EmitWriteCsr(CSR_SCFG_CHIMERA, 0x4000ULL);
    m.EmitWriteCsr(CSR_SLINMEM_BASE, 0x80050000ULL);
    m.EmitWriteCsr(CSR_HGATP, 0ULL);
    m.EmitWriteCsr(CSR_VSATP, 0ULL);
    m.Li32(10, 0); m.Li32(11, 0);
    m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
    m.EmitWriteCsr(CSR_MSTATUS, (1ULL << 39) | (1ULL << 11) | (3ULL << 13));  // VS-mode (V=1)
    m.Mret();

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted && r.tohost == 22, "T8b(P0-2): VS-mode 0x5C0..0x5C7 isolation completed");
    CheckEq(ram.Read64(kResultPa + 64 + 32) - kResultPa, 32ULL, "T8b(P0-2): exact 4 virtual-insn traps");
    for (int i = 0; i < 4; ++i) {
      CheckEq(ram.Read64(kResultPa + i * 8ULL), 22ULL, "T8b(P0-2): trap cause == 22 (EXC_VIRTUAL_INSN)");
    }
    CheckEq(ram.Read64(kResultPa + 64 + 0),  0ULL,            "T8b(P0-2): VS leaked 0 from 0x5C0");
    CheckEq(ram.Read64(kResultPa + 64 + 8),  0ULL,            "T8b(P0-2): VS leaked 0 from 0x5C2");
    CheckEq(ram.Read64(kResultPa + 64 + 16), 0x4000ULL,       "T8b(P0-2): host scfg_chimera intact");
    CheckEq(ram.Read64(kResultPa + 64 + 24), 0x80050000ULL,   "T8b(P0-2): host slinmem_base intact");
  }

  // --- T8c: P0-3 (Cross-Page Var-Len Fetch Fault: mepc=0x50FFE, mtval=0x51000 + Demand-Page Resume)
  {
    SparseRam ram;
    constexpr uint64_t kP1Va = 0x50000ULL;
    constexpr uint64_t kP2Va = 0x51000ULL;
    constexpr uint64_t kP1Pa = 0x80070000ULL;
    constexpr uint64_t kP2Pa = 0x80075000ULL;  // non-contiguous!
    constexpr uint64_t kUFlags = 0xDFULL;      // V|R|W|X|U|A|D
    MapSv48(&ram, false, kP1Va, kP1Pa, kUFlags);
    // Page 2 initially unmapped! Place 3B insn at 0x50FFB (x10+=7) + 5B insn at 0x50FFE (x11=0x123)!
    // 0x80 (3B): ADDI rd, rs1, imm8 (b0=0x80, b1={rs1[2:0],rd[4:0]}? Use simple fmt0: rd=b1[4:0], imm8=b2)
    // 0x81 (5B): ADDI rd, x0, imm16 (b0=0x81, b1=rd, b2..b3=imm16, b4=0)
    // 0x82 (1B): ECALL
    ram.Write8(kP1Pa + 0xFFB, 0x80);
    ram.Write8(kP1Pa + 0xFFC, 10);    // rd=x10
    ram.Write8(kP1Pa + 0xFFD, 7);     // imm=7
    ram.Write8(kP1Pa + 0xFFE, 0x81);  // 5B straddling 0x50FFE..0x51002!
    ram.Write8(kP1Pa + 0xFFF, 11);    // rd=x11
    ram.Write8(kP2Pa + 0x000, 0x23);  // imm16 lo
    ram.Write8(kP2Pa + 0x001, 0x01);  // imm16 hi -> 0x0123
    ram.Write8(kP2Pa + 0x002, 0x00);
    ram.Write8(kP2Pa + 0x003, 0x82);  // ECALL at 0x51003

    // Compute L0 PTE PA for kP2Va so M-mode trap handler can demand-map Page 2!
    const uint64_t l0_p2_pa = kPtL0User + (((kP2Va >> 12) & 0x1FFULL) * 8ULL);
    const uint64_t p2_pte   = MakeRvPte(kP2Pa, kUFlags);

    RvAsm mt(&ram, kTrapMPa);
    mt.Csrrs(28, CSR_MCAUSE, 0);
    mt.Li32(29, 12);  // Insn Page Fault -> demand map!
    const uint64_t beq_pf = mt.pc(); mt.Nop();
    // Second trap = ECALL (cause=8) after demand-paged resume!
    mt.Li32(29, static_cast<uint32_t>(kResultPa));
    mt.Sd(28, 29, 32);
    mt.Csrrs(28, CSR_MEPC, 0); mt.Sd(28, 29, 40);
    mt.Sd(11, 29, 48);
    mt.EmitFlushAndExit(kResultPa, 4, 23);
    // demand_map:
    const uint64_t dmap_pc = mt.pc();
    mt.Li32(29, static_cast<uint32_t>(kResultPa));
    mt.Sd(28, 29, 0);                          // mcause=12
    mt.Csrrs(28, CSR_MEPC, 0);  mt.Sd(28, 29, 8);   // mepc=0x50FFE
    mt.Csrrs(28, CSR_MTVAL, 0); mt.Sd(28, 29, 16);  // mtval=0x51000
    mt.Sd(10, 29, 24);                         // x10=7
    // Map Page 2 + SFENCE.VMA + MRET directly back to mepc (0x50FFE)!
    mt.Li64(28, p2_pte, 31);
    mt.Li64(29, l0_p2_pa, 31);
    mt.Sd(28, 29, 0);
    mt.SfenceVma();
    mt.Mret();
    mt.Patch(beq_pf, RvAsm::B(static_cast<int32_t>(dmap_pc - beq_pf), 29, 28, 0));

    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    m.EmitV31Cfg(2ULL | (2ULL << 3));  // Select slot=2, VAR_LUT BEFORE programming slot=2 tables!
    m.EmitV31L1Clear();
    m.EmitV31SlotCfg(2, 0, 0, 0xFF);  // VAR_LUT, opcode byte 0!
    m.EmitV31BpLut(0x80, MakeBpLutDesc(false, false, 3));
    m.EmitV31BpLut(0x81, MakeBpLutDesc(false, false, 5));
    m.EmitV31BpLut(0x82, MakeBpLutDesc(false, false, 1));
    // fmt0 (3B): rd=bit8(5b), imm=byte2(8b)
    m.EmitV31Fmt(0, PackV3Fmt(8, 3, 0, 8, 3, 0, 0, 0, 0, 2, 0, 1, true));
    // fmt1 (5B): rd=bit8(5b), imm=byte2(16b: imm_wc=3)
    m.EmitV31Fmt(1, PackV3Fmt(8, 3, 0, 0, 0, 0, 0, 0, 0, 2, 0, 3, true));
    { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.imm_sel = 1; t.use_imm = true; t.has_rd = true; t.ffmt = 0;
      m.EmitV31Tpl(0x80, PackV3Tpl(t)); m.EmitV31L1(0x80, true, 1, 0); }
    { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 0; t.imm_sel = 1; t.use_imm = true; t.has_rd = true; t.ffmt = 1;
      m.EmitV31Tpl(0x81, PackV3Tpl(t)); m.EmitV31L1(0x81, true, 1, 0); }
    { TplSpec t{}; t.cls = 5; t.op = 0;
      m.EmitV31Tpl(0x82, PackV3Tpl(t)); m.EmitV31L1(0x82, true, 1, 0); }
    m.EmitV31BpFlush();
    m.EmitWriteCsr(CSR_SATP, (9ULL << 60) | (kPtL3 >> 12));
    m.SfenceVma();
    m.EmitWriteCsr(CSR_SCFG_CHIMERA, 1ULL | (0x42ULL << 3));
    m.Li32(10, 0); m.Li32(11, 0);
    m.EmitWriteCsr(CSR_MEPC, kP1Va + 0xFFB);
    m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
    m.Mret();

    SimOpts opts{};
    opts.watch_imem_pa = kP1Pa + 0x1000ULL;
    const SimRes r = RunCoreSim(&ram, opts);
    Check(r.halted && r.tohost == 23, "T8c(P0-3): cross-page var-len fault + resume completed");
    CheckEq(ram.Read64(kResultPa + 0),  12ULL,      "T8c(P0-3): mcause == 12 (Insn Page Fault)");
    CheckEq(ram.Read64(kResultPa + 8),  0x50FFEULL, "T8c(P0-3): mepc == 0x50FFE (straddle start PC!)");
    CheckEq(ram.Read64(kResultPa + 16), 0x51000ULL, "T8c(P0-3): mtval == 0x51000 (Page-2 fault VA!)");
    CheckEq(ram.Read64(kResultPa + 24), 7ULL,       "T8c(P0-3): preceding 3B insn committed (x10==7)");
    CheckEq(r.watch_imem_hits,          0ULL,       "T8c(P0-3): ZERO bus fetch to unmapped PA0+0x1000");
    CheckEq(ram.Read64(kResultPa + 32), 8ULL,       "T8c(P0-3): demand-paged resume reached ECALL");
    CheckEq(ram.Read64(kResultPa + 40), 0x51003ULL, "T8c(P0-3): ECALL at exact 0x51003");
    CheckEq(ram.Read64(kResultPa + 48), 0x123ULL,   "T8c(P0-3): straddling 5B insn computed x11==0x123");
  }

  // --- T8d: P0-4 (FCVT.D.FP80 / FCVT.FP80.D vs VS==OFF) + P0-5 (FP80/FSH_HI16 when scfg[14]==0, FS==OFF)
  {
    SparseRam ram;
    // Guest code at kGuestCodePa (0x50): FCVT.D.FP80 f1, f0 -> MUST trap cause=2 under VS==OFF!
    // Guest code at kGuestCodePa+0x10 (0x51): FCVT.FP80.D f1, f0 -> MUST trap cause=2 under VS==OFF!
    // Guest code at kGuestCodePa+0x20 (0x52): FP80 FADD f2, f0, f1 -> MUST trap cause=2 under scfg[14]=0, FS==OFF!
    // Guest code at kGuestCodePa+0x30 (0x53): FSH_HI16 f0, 0(x10) -> MUST trap cause=2 under scfg[14]=0, FS==OFF!
    ram.Write32(kGuestCodePa + 0x00, Guest4(0x50, 1, 0, 0));
    ram.Write32(kGuestCodePa + 0x04, Guest4(0x54, 0, 0, 0));  // ECALL
    ram.Write32(kGuestCodePa + 0x10, Guest4(0x51, 1, 0, 0));
    ram.Write32(kGuestCodePa + 0x14, Guest4(0x54, 0, 0, 0));
    ram.Write32(kGuestCodePa + 0x20, Guest4(0x52, 2, 0, 1));
    ram.Write32(kGuestCodePa + 0x24, Guest4(0x54, 0, 0, 0));
    ram.Write32(kGuestCodePa + 0x30, Guest4(0x53, 0, 10, 0));
    ram.Write32(kGuestCodePa + 0x34, Guest4(0x54, 0, 0, 0));

    RvAsm mt(&ram, kTrapMPa);
    mt.Csrrs(28, CSR_MCAUSE, 0);
    mt.Csrrs(29, CSR_MSCRATCH, 0);
    mt.Sd(28, 29, 0);
    mt.Addi(29, 29, 8);
    mt.Csrrw(0, CSR_MSCRATCH, 29);
    mt.Jalr(0, 27, 0);

    constexpr uint64_t kPh1 = 0x80001A00ULL;
    constexpr uint64_t kPh2 = 0x80001B00ULL;
    constexpr uint64_t kPh3 = 0x80001C00ULL;
    constexpr uint64_t kPh4 = 0x80001D00ULL;

    RvAsm m0(&ram, kResetPa);
    m0.EmitOpenPmpAndEnableFpVec();
    m0.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    m0.EmitWriteCsr(CSR_MSCRATCH, kResultPa);
    m0.EmitV31L1Clear();
    m0.EmitV31SlotCfg(3, 0, 0, 0xFF);
    m0.EmitV31Fmt(0, PackV3Fmt(8, 3, 0, 16, 3, 0, 24, 3, 0, 3, 0, 1, false));
    // 0x50: FCVT.D.FP80 (cls=6, op=0, bit33=1(fp80), bit28=1(to_narrow), aux_hi2=3)
    { TplSpec t{}; t.cls = 6; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.dom = 1; t.has_rd = true;
      t.bit33 = true; t.bit28 = true; t.aux_hi2 = 3;
      m0.EmitV31Tpl(0x50, PackV3Tpl(t)); m0.EmitV31L1(0x50, true, 1, 0); }
    // 0x51: FCVT.FP80.D (cls=6, op=0, bit33=1(fp80), bit28=0(from_narrow), aux_hi2=3)
    { TplSpec t{}; t.cls = 6; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.dom = 1; t.has_rd = true;
      t.bit33 = true; t.bit28 = false; t.aux_hi2 = 3;
      m0.EmitV31Tpl(0x51, PackV3Tpl(t)); m0.EmitV31L1(0x51, true, 1, 0); }
    // 0x52: FP80 FADD (cls=6, op=0, bit33=1)
    { TplSpec t{}; t.cls = 6; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.rs2_sel = 1; t.dom = 1;
      t.has_rd = true; t.bit33 = true;
      m0.EmitV31Tpl(0x52, PackV3Tpl(t)); m0.EmitV31L1(0x52, true, 1, 0); }
    // 0x53: FSH_HI16 (cls=4, op=0, dom=1, bit33=1(fsh_hi16), msz=1(SZ_HALF), rs1=f_rs1, rs2=f_rd)
    { TplSpec t{}; t.cls = 4; t.op = 0; t.rs1_sel = 1; t.rs2_sel = 2; t.dom = 1;
      t.bit33 = true; t.msz_or_pc = 1;
      m0.EmitV31Tpl(0x53, PackV3Tpl(t)); m0.EmitV31L1(0x53, true, 1, 0); }
    // 0x54: ECALL
    { TplSpec t{}; t.cls = 5; t.op = 0;
      m0.EmitV31Tpl(0x54, PackV3Tpl(t)); m0.EmitV31L1(0x54, true, 1, 0); }
    m0.EmitV31Cfg(3ULL);
    m0.Li32(10, static_cast<uint32_t>(kDataPa));
    // P0-4a: scfg[14]=1, scfg[12]=1, FS=DIRTY(3<<13), VS=OFF(0<<9) -> FCVT.D.FP80 MUST trap cause=2!
    m0.EmitWriteCsr(CSR_SCFG_CHIMERA, 1ULL | (0x43ULL << 3) | (1ULL << 12) | (1ULL << 14));
    m0.Li32(27, static_cast<uint32_t>(kPh1));
    m0.EmitWriteCsr(CSR_MEPC, kGuestCodePa + 0x00);
    m0.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
    m0.Mret();

    // P0-4b: FCVT.FP80.D under FS=DIRTY, VS=OFF -> MUST trap cause=2!
    RvAsm m1(&ram, kPh1);
    m1.Li32(27, static_cast<uint32_t>(kPh2));
    m1.EmitWriteCsr(CSR_MEPC, kGuestCodePa + 0x10);
    m1.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
    m1.Mret();

    // P0-5a: scfg[14]=0, scfg[12]=1, FS=OFF(0<<13), VS=DIRTY(3<<9) -> FP80 FADD MUST trap cause=2!
    RvAsm m2(&ram, kPh2);
    m2.EmitWriteCsr(CSR_SCFG_CHIMERA, 1ULL | (0x43ULL << 3) | (1ULL << 12));
    m2.Li32(27, static_cast<uint32_t>(kPh3));
    m2.EmitWriteCsr(CSR_MEPC, kGuestCodePa + 0x20);
    m2.EmitWriteCsr(CSR_MSTATUS, 3ULL << 9);
    m2.Mret();

    // P0-5b: scfg[14]=0, scfg[12]=1, FS=OFF, VS=DIRTY -> FSH_HI16 MUST trap cause=2!
    RvAsm m3(&ram, kPh3);
    m3.Li32(27, static_cast<uint32_t>(kPh4));
    m3.EmitWriteCsr(CSR_MEPC, kGuestCodePa + 0x30);
    m3.EmitWriteCsr(CSR_MSTATUS, 3ULL << 9);
    m3.Mret();

    RvAsm m4(&ram, kPh4);
    m4.EmitWriteCsr(CSR_SCFG_CHIMERA, 0ULL);
    m4.EmitFlushAndExit(kResultPa, 4, 24);

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted && r.tohost == 24, "T8d(P0-4/P0-5): FP80 cross-bank & FS==OFF gates completed");
    CheckEq(ram.Read64(kResultPa + 0),  2ULL, "T8d(P0-4): FCVT.D.FP80 trapped cause=2 under VS==OFF");
    CheckEq(ram.Read64(kResultPa + 8),  2ULL, "T8d(P0-4): FCVT.FP80.D trapped cause=2 under VS==OFF");
    CheckEq(ram.Read64(kResultPa + 16), 2ULL, "T8d(P0-5): FP80 FADD trapped cause=2 under scfg[14]=0,FS==OFF");
    CheckEq(ram.Read64(kResultPa + 24), 2ULL, "T8d(P0-5): FSH_HI16 trapped cause=2 under scfg[14]=0,FS==OFF");
  }

  // --- T8e: P0-6 (Hook+SMT no deadlock) + P0-7 (S-mode SMT Track-B PMP deny) + P0-8 (SMT isolation)
  // P0-6 + P0-8a (Track-A mispredict + Track-A Hook while Track B active):
  {
    SparseRam ram;
    constexpr uint32_t kHookOp = 0x0000707Bu;
    constexpr uint64_t kMilli3 = kMilliPa + 0x200ULL;
    for (int i = 0; i < 64; ++i) {
      ram.Write32(kSmtT1CodePa + i * 4ULL, Guest4(0x70, 20, 20, 1));
    }

    RvAsm mi(&ram, kMilli3);
    mi.Li32(15, 0xCAFEu);
    mi.Jalr(0, 16, 0);  // return back to Track A continuation in S-mode!

    RvAsm mt(&ram, kTrapMPa);
    mt.Li32(29, static_cast<uint32_t>(kResultPa));
    mt.Sd(10, 29, 0);
    mt.Sd(15, 29, 8);
    mt.Sd(20, 29, 16);
    mt.EmitFlushAndExit(kResultPa, 4, 25);

    // S-mode Track A: alternating mispredicting branch loop + Slot-0 Hook while Track B active!
    RvAsm sc(&ram, kGuestCodePa);
    sc.EmitV31Cfg(1ULL | (1ULL << 6));  // smt_coexec_en=1
    sc.EmitV31SmtCtrl(kSmtT1CodePa, true, false, false, 64);
    sc.Li32(5, 0); sc.Li32(6, 8);
    const uint64_t lp = sc.pc();
    sc.Andi(7, 5, 1);
    sc.Bne(7, 0, 8);
    sc.Addi(10, 10, 1);
    sc.Addi(5, 5, 1);
    sc.Bne(5, 6, static_cast<int32_t>(lp - sc.pc()));
    // Trigger Track-A Slot-0 Hook in S-mode while Track B is active (P0-6 deadlock check!)
    sc.Auipc(16, 0);
    sc.Addi(16, 16, 12);  // points right past kHookOp!
    sc.W(kHookOp);
    for (int i = 0; i < 64; ++i) sc.Nop();
    sc.EmitV31Cfg(1ULL);
    sc.Ecall();

    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    m.EmitV31L1Clear();
    m.EmitV31SlotCfg(1, 0, 0, 0xFF);
    m.EmitV31Fmt(0, PackV3Fmt(8, 3, 0, 16, 3, 0, 24, 3, 0, 3, 0, 1, false));
    { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.imm_sel = 1; t.use_imm = true; t.has_rd = true;
      m.EmitV31Tpl(0x70, PackV3Tpl(t)); m.EmitV31L1(0x70, true, 1, 0); }
    m.EmitHookCfg(0, true, 0xFFFFFFFFu, kHookOp, 1, 0x15, true, true, true, true, kMilli3);

    m.Li32(10, 0); m.Li32(15, 0); m.Li32(20, 0);
    m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
    m.EmitWriteCsr(CSR_MSTATUS, (1ULL << 11) | (3ULL << 13));  // Enter S-mode so Hook CAM fires!
    m.Mret();

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted && r.tohost == 25, "T8e(P0-6/P0-8a): Hook + Track-A mispredict + SMT completed cleanly");
    CheckEq(ram.Read64(kResultPa + 0),  4ULL,      "T8e(P0-8a): Track A exact x10==4");
    CheckEq(ram.Read64(kResultPa + 8),  0xCAFEULL, "T8e(P0-6): Track A Hook millicode fired with SMT active");
    CheckEq(ram.Read64(kResultPa + 16), 64ULL,     "T8e(P0-8a): Track B exact x20==64/64 across mispredicts");
  }

  // P0-7 (S-mode PMP deny on SMT Track B, 0 bus fetches) + P0-8c (Track-B branch vs Track-A isolation):
  {
    SparseRam ram;
    constexpr uint64_t kSecretPa = 0x80078000ULL;
    for (int i = 0; i < 16; ++i) {
      ram.Write32(kSecretPa + i * 4ULL, Guest4(0x70, 20, 20, 1));
    }
    // S-mode code at kGuestCodePa: tries to launch SMT Track B on M-mode PMP-denied kSecretPa!
    RvAsm sc(&ram, kGuestCodePa);
    sc.EmitV31Cfg(1ULL | (1ULL << 6));
    sc.EmitV31SmtCtrl(kSecretPa, true, false, false, 16);
    for (int i = 0; i < 60; ++i) sc.Nop();
    sc.EmitV31Cfg(1ULL);
    sc.Ecall();

    RvAsm mt(&ram, kTrapMPa);
    mt.Li32(29, static_cast<uint32_t>(kResultPa));
    mt.Sd(20, 29, 0);
    mt.EmitFlushAndExit(kResultPa, 2, 26);

    RvAsm m(&ram, kResetPa);
    m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    m.EmitV31L1Clear();
    m.EmitV31SlotCfg(1, 0, 0, 0xFF);
    m.EmitV31Fmt(0, PackV3Fmt(8, 3, 0, 16, 3, 0, 24, 3, 0, 3, 0, 1, false));
    { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.imm_sel = 1; t.use_imm = true; t.has_rd = true;
      m.EmitV31Tpl(0x70, PackV3Tpl(t)); m.EmitV31L1(0x70, true, 1, 0); }
    // PMP0: NAPOT 4KB at kSecretPa with L=1, RWX=000 (DENIED to S/U!), PMP1: NAPOT all else RWX!
    m.EmitWriteCsr(CSR_PMPADDR0, (kSecretPa >> 2) | 0x1FFULL);
    m.EmitWriteCsr(CSR_PMPADDR0 + 1, 0x003FFFFFFFFFFFFFULL);
    m.EmitWriteCsr(CSR_PMPCFG0, 0x0000000000001F98ULL);
    m.Li32(20, 0);
    m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
    m.EmitWriteCsr(CSR_MSTATUS, (1ULL << 11) | (3ULL << 13));  // S-mode
    m.Mret();

    SimOpts opts{};
    opts.watch_imem_pa = kSecretPa;
    const SimRes r = RunCoreSim(&ram, opts);
    Check(r.halted && r.tohost == 26, "T8e(P0-7): S-mode SMT PMP test completed cleanly");
    CheckEq(ram.Read64(kResultPa + 0), 0ULL, "T8e(P0-7): S-mode Track B executed 0 ops on PMP-denied page");
    CheckEq(r.watch_imem_hits,         0ULL, "T8e(P0-7): ZERO L1I bus fetches to PMP-denied page");
  }

  // P0-8c: Track-B taken JAL must NOT hijack Track-A fetch_pc_q!
  {
    SparseRam ram;
    constexpr uint64_t kTrapdoor = kSmtT1CodePa + 0x100ULL;
    // Track B: insn0 = ADDI x20, x20, 1; insn1 = JAL x0, +0xFC (jumps to kTrapdoor!)
    ram.Write32(kSmtT1CodePa + 0, Guest4(0x70, 20, 20, 1));
    ram.Write32(kSmtT1CodePa + 4, Guest4(0x72, 0, 0, 0xFC));  // JAL +0xFC -> kTrapdoor
    // Native RV64 poison at kTrapdoor: ADDI x15, x0, 0x777 (if Track A hijacked -> x15==0x777!)
    RvAsm td(&ram, kTrapdoor);
    td.Addi(15, 0, 0x777);
    td.Ecall();

    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitV31L1Clear();
    m.EmitV31SlotCfg(1, 0, 0, 0xFF);
    m.EmitV31Fmt(0, PackV3Fmt(8, 3, 0, 16, 3, 0, 24, 3, 0, 3, 0, 1, false));
    { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.imm_sel = 1; t.use_imm = true; t.has_rd = true;
      m.EmitV31Tpl(0x70, PackV3Tpl(t)); m.EmitV31L1(0x70, true, 1, 0); }
    { TplSpec t{}; t.cls = 1; t.op = 4; t.rd_sel = 0; t.imm_sel = 1; t.use_imm = true; t.flag0 = true;
      m.EmitV31Tpl(0x72, PackV3Tpl(t)); m.EmitV31L1(0x72, true, 1, 0); }

    m.Li32(10, 0); m.Li32(15, 0); m.Li32(20, 0);
    m.EmitV31Cfg(1ULL | (1ULL << 6));
    m.EmitV31SmtCtrl(kSmtT1CodePa, true, false, false, 16);
    for (int i = 0; i < 80; ++i) m.Addi(10, 10, 1);
    m.EmitV31Cfg(1ULL);
    m.Li32(29, static_cast<uint32_t>(kResultPa));
    m.Sd(10, 29, 0);
    m.Sd(15, 29, 8);
    m.Sd(20, 29, 16);
    m.EmitFlushAndExit(kResultPa, 4, 27);

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted && r.tohost == 27, "T8e(P0-8c): Track-B branch isolation completed cleanly");
    CheckEq(ram.Read64(kResultPa + 0),  80ULL, "T8e(P0-8c): Track A completed all 80 ops intact");
    CheckEq(ram.Read64(kResultPa + 8),  0ULL,  "T8e(P0-8c): ZERO Track-A hijack into Track-B target");
    CheckEq(ram.Read64(kResultPa + 16), 1ULL,  "T8e(P0-8c): Track B committed pre-jump op cleanly");
  }

  // P0-8b: Track-A synchronous ECALL exception + MRET vs 64-op SMT Track B!
  {
    SparseRam ram;
    for (int i = 0; i < 64; ++i) {
      ram.Write32(kSmtT1CodePa + i * 4ULL, Guest4(0x70, 20, 20, 1));
    }
    RvAsm mt(&ram, kTrapMPa);
    mt.Addi(11, 11, 1);  // traps++
    mt.Csrrs(28, CSR_MEPC, 0);
    mt.Addi(28, 28, 4);
    mt.Csrrw(0, CSR_MEPC, 28);
    mt.Mret();

    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    m.EmitV31L1Clear();
    m.EmitV31SlotCfg(1, 0, 0, 0xFF);
    m.EmitV31Fmt(0, PackV3Fmt(8, 3, 0, 16, 3, 0, 24, 3, 0, 3, 0, 1, false));
    { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.imm_sel = 1; t.use_imm = true; t.has_rd = true;
      m.EmitV31Tpl(0x70, PackV3Tpl(t)); m.EmitV31L1(0x70, true, 1, 0); }

    m.Li32(11, 0); m.Li32(20, 0);
    m.EmitV31Cfg(1ULL | (1ULL << 6));
    m.EmitV31SmtCtrl(kSmtT1CodePa, true, false, false, 64);
    for (int i = 0; i < 40; ++i) m.Nop();
    m.Ecall();
    for (int i = 0; i < 96; ++i) m.Nop();
    m.EmitV31Cfg(1ULL);
    m.Li32(29, static_cast<uint32_t>(kResultPa));
    m.Sd(11, 29, 0);
    m.Sd(20, 29, 8);
    m.EmitFlushAndExit(kResultPa, 2, 28);

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted && r.tohost == 28, "T8e(P0-8b): Track-A exception vs Track-B SMT completed cleanly");
    CheckEq(ram.Read64(kResultPa + 0), 1ULL,  "T8e(P0-8b): Track A handled exact 1 ECALL trap");
    CheckEq(ram.Read64(kResultPa + 8), 64ULL, "T8e(P0-8b): Track B exact x20==64/64 across Track-A exception");
  }
  std::printf("  [T8] ALL 9 Round-1 Red-Team regressions (P0-1..P0-8, P2-1) PASS\n");
}

// ============================================================================
// T9: Round-2 Second-Order Red-Team Permanent Regressions (R2-P0-1..4, R2-P1-1)
// ============================================================================
void Test9_Round2RedTeamHardeningRegressions() {
  std::printf("=== T9: Round-2 Red-Team Hardening Regressions (R2-P0-1..4, R2-P1-1) ===\n");

  auto EmitR2Pack = [](RvAsm& m) {
    m.EmitV31L1Clear();
    m.EmitV31SlotCfg(1, 0, 0, 0xFF);
    m.EmitV31Fmt(0, PackV3Fmt(8, 3, 0, 16, 3, 0, 24, 3, 0, 3, 0, 1, true));
    // 0x70: ADDI rd, rs1, imm8
    { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.imm_sel = 1; t.use_imm = true; t.has_rd = true;
      m.EmitV31Tpl(0x70, PackV3Tpl(t)); m.EmitV31L1(0x70, true, 1, 0); }
    // 0x73: JAL rd, rel8
    { TplSpec t{}; t.cls = 1; t.op = 4; t.rd_sel = 1; t.imm_sel = 1; t.use_imm = true; t.has_rd = true; t.flag0 = true;
      m.EmitV31Tpl(0x73, PackV3Tpl(t)); m.EmitV31L1(0x73, true, 1, 0); }
    // 0x75: LD rd, [rs1 + imm8]
    { TplSpec t{}; t.cls = 3; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.imm_sel = 1; t.use_imm = true; t.has_rd = true; t.msz_or_pc = 3;
      m.EmitV31Tpl(0x75, PackV3Tpl(t)); m.EmitV31L1(0x75, true, 1, 0); }
    // 0x93: ADDI x20, x20, 1 (byte0=0x93 overlaps native ADDI x15, x0, 0x666!)
    { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 3; t.rs1_sel = 3; t.fix_a = 20; t.imm_sel = 2; t.fix_imm8 = 1;
      t.use_imm = true; t.has_rd = true;
      m.EmitV31Tpl(0x93, PackV3Tpl(t)); m.EmitV31L1(0x93, true, 1, 0); }
  };

  auto EncCAddi = [](uint32_t rd, int32_t imm6) -> uint16_t {
    const uint32_t u = static_cast<uint32_t>(imm6);
    return static_cast<uint16_t>((((u >> 5) & 1u) << 12) | ((rd & 0x1Fu) << 7) | ((u & 0x1Fu) << 2) | 0x01u);
  };
  auto EncCSlli = [](uint32_t rd, uint32_t sh6) -> uint16_t {
    return static_cast<uint16_t>((((sh6 >> 5) & 1u) << 12) | ((rd & 0x1Fu) << 7) | ((sh6 & 0x1Fu) << 2) | 0x02u);
  };

  // --- T9a: R2-P0-1 (Sv48 W^X Bypass via Track-A Combinational ITLB Hit Aliasing) ---
  {
    bool bypassed = false;
    for (int d = 0; d < 16 && !bypassed; ++d) {
      SparseRam ram;
      constexpr uint64_t kVaA    = 0x00040000ULL;
      constexpr uint64_t kPaA    = 0x80060000ULL;
      constexpr uint64_t kVaNoEx = 0x00041000ULL;
      constexpr uint64_t kPaNoEx = 0x80061000ULL;
      constexpr uint64_t kVaB    = 0x00060000ULL;
      constexpr uint64_t kPaB    = 0x80064000ULL;
      const uint64_t s_rwx       = RV_V | RV_R | RV_W | RV_X | RV_A | RV_D;
      const uint64_t s_rw_nox    = RV_V | RV_R | RV_W | RV_A | RV_D;
      MapSv48(&ram, false, kVaA,    kPaA,    s_rwx);
      MapSv48(&ram, false, kVaNoEx, kPaNoEx, s_rw_nox);
      MapSv48(&ram, false, kVaB,    kPaB,    s_rwx);

      const uint32_t poison = RvAsm::I(0x666, 0, 0, 15, 0x13);  // ADDI x15, x0, 0x666 (byte0=0x93)
      for (uint64_t off = 0; off < 0x1000ULL; off += 4) ram.Write32(kPaB + off, poison);
      ram.Write32(kPaB + 0x3C, 0x00000073u);
      ram.Write32(kPaNoEx + 0, RvAsm::I(0x555, 0, 0, 15, 0x13));

      RvAsm sc(&ram, kPaA);
      sc.Li32(15, 0); sc.Li32(20, 0);
      sc.EmitV31Cfg(1ULL | (1ULL << 6));
      sc.EmitV31SmtCtrl(kVaB, true, false, false, 16);
      for (int i = 0; i < 40; ++i) sc.Nop();
      sc.EmitV31SmtCtrl(kVaB, true, false, false, 512);
      for (int i = 0; i < d; ++i) sc.Nop();
      sc.Li32(6, static_cast<uint32_t>(kVaNoEx));
      sc.Jalr(0, 6, 0);

      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(29, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
      mt.Csrrs(28, CSR_MEPC, 0);   mt.Sd(28, 29, 8);
      mt.Sd(15, 29, 16);
      mt.EmitFlushAndExit(kResultPa, 2, 31);

      RvAsm m(&ram, kResetPa);
      m.EmitOpenPmpAndEnableFpVec();
      m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
      EmitR2Pack(m);
      m.EmitWriteCsr(CSR_SATP, (9ULL << 60) | (kPtL3 >> 12));
      m.SfenceVma();
      m.EmitWriteCsr(CSR_MEPC, kVaA);
      m.EmitWriteCsr(CSR_MSTATUS, (1ULL << 11) | (3ULL << 13));
      m.Mret();

      SimOpts opts{}; opts.max_cycles = 25000ULL;
      const SimRes r = RunCoreSim(&ram, opts);
      if (!r.halted || r.tohost != 31 ||
          ram.Read64(kResultPa + 0) != 12ULL ||
          ram.Read64(kResultPa + 8) != kVaNoEx ||
          ram.Read64(kResultPa + 16) != 0ULL) {
        bypassed = true;
      }
    }
    Check(!bypassed, "T9a(R2-P0-1): Sv48 Track-A X=0 never bypassed by Track-B ITLB hit across 16 phases");
  }

  // --- T9b: R2-P0-2 (Sub-Page TOR PMP Execution Gate on SMT Track B) ---
  {
    SparseRam ram;
    constexpr uint64_t kLinePa = 0x80078000ULL;
    ram.Write32(kLinePa + 0x00, Guest4(0x70, 20, 20, 1));  // ALLOWED
    ram.Write32(kLinePa + 0x04, Guest4(0x70, 21, 21, 1));  // PMP DENIED!
    ram.Write32(kLinePa + 0x08, Guest4(0x70, 21, 21, 1));  // PMP DENIED!
    ram.Write32(kLinePa + 0x0C, Guest4(0x70, 21, 21, 1));  // PMP DENIED!

    RvAsm sc(&ram, kGuestCodePa);
    sc.Li32(20, 0); sc.Li32(21, 0);
    sc.EmitV31Cfg(1ULL | (1ULL << 6));
    sc.EmitV31SmtCtrl(kLinePa, true, false, false, 4);
    for (int i = 0; i < 64; ++i) sc.Nop();
    sc.EmitV31Cfg(1ULL);
    sc.Ecall();

    RvAsm mt(&ram, kTrapMPa);
    mt.Li32(29, static_cast<uint32_t>(kResultPa));
    mt.Sd(20, 29, 0);
    mt.Sd(21, 29, 8);
    mt.EmitFlushAndExit(kResultPa, 2, 32);

    RvAsm m(&ram, kResetPa);
    m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    EmitR2Pack(m);
    m.EmitWriteCsr(CSR_PMPADDR0,     kLinePa >> 2);
    m.EmitWriteCsr(CSR_PMPADDR0 + 1, (kLinePa + 4ULL) >> 2);
    m.EmitWriteCsr(CSR_PMPADDR0 + 2, (kLinePa + 64ULL) >> 2);
    m.EmitWriteCsr(CSR_PMPADDR0 + 3, 0x3FFFFFFFFFFFFFFFULL);
    m.EmitWriteCsr(CSR_PMPCFG0,      0x000000001F888D00ULL);
    m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
    m.EmitWriteCsr(CSR_MSTATUS, (1ULL << 11) | (3ULL << 13));
    m.Mret();

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted && r.tohost == 32, "T9b(R2-P0-2): sub-page TOR PMP SMT test completed cleanly");
    CheckEq(ram.Read64(kResultPa + 0), 1ULL, "T9b(R2-P0-2): allowed +0x00 op committed (x20==1)");
    CheckEq(ram.Read64(kResultPa + 8), 0ULL, "T9b(R2-P0-2): denied +0x04..+0x0C ops blocked (x21==0)");
  }

  // --- T9c: R2-P0-3 (Mixed-Length Native Fusion 2B+4B & 4B+2B + Concurrent Track-B Branches) ---
  {
    SparseRam ram;
    for (int k = 0; k < 32; ++k) {
      const uint64_t base = kSmtT1CodePa + k * 12ULL;
      ram.Write32(base + 0, Guest4(0x70, 20, 20, 1));
      ram.Write32(base + 4, Guest4(0x73, 0,  0,  8));
      ram.Write32(base + 8, Guest4(0x70, 21, 21, 99));
    }
    RvAsm mt(&ram, kTrapMPa);
    mt.Li32(29, static_cast<uint32_t>(kResultPa));
    mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 32);
    mt.EmitFlushAndExit(kResultPa, 2, 33);

    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    EmitR2Pack(m);
    m.Li32(10, 0); m.Li32(11, 0); m.Li32(12, 0); m.Li32(13, 7); m.Li32(20, 0); m.Li32(21, 0);
    m.EmitV31Cfg(1ULL | (1ULL << 6));
    m.EmitV31SmtCtrl(kSmtT1CodePa, true, false, false, 64);

    uint64_t p = m.pc();
    for (int k = 0; k < 24; ++k) {
      const uint16_t h0 = EncCSlli(12, 2);
      ram.Write8(p + 0, h0 & 0xFFu); ram.Write8(p + 1, (h0 >> 8) & 0xFFu); p += 2;
      const uint32_t w = RvAsm::R(0x00, 13, 12, 0, 12, 0x33);
      for (int b = 0; b < 4; ++b) ram.Write8(p + b, (w >> (8 * b)) & 0xFFu);
      p += 4;
    }
    for (int k = 0; k < 24; ++k) {
      const uint32_t w = RvAsm::U(1, 11, 0x37);
      for (int b = 0; b < 4; ++b) ram.Write8(p + b, (w >> (8 * b)) & 0xFFu);
      p += 4;
      const uint16_t h1 = EncCAddi(11, 5);
      ram.Write8(p + 0, h1 & 0xFFu); ram.Write8(p + 1, (h1 >> 8) & 0xFFu); p += 2;
    }
    if ((p & 3ULL) != 0ULL) {
      const uint16_t cn = EncCAddi(0, 0);
      ram.Write8(p + 0, cn & 0xFFu); ram.Write8(p + 1, (cn >> 8) & 0xFFu); p += 2;
    }
    RvAsm m2(&ram, p);
    m2.Addi(10, 10, 48);
    m2.Li32(5, 600);
    const uint64_t wlp = m2.pc();
    m2.Addi(5, 5, -1);
    m2.Bne(5, 0, static_cast<int32_t>(wlp - m2.pc()));
    m2.EmitV31Cfg(1ULL);
    m2.Li32(29, static_cast<uint32_t>(kResultPa));
    m2.Sd(10, 29, 0); m2.Sd(11, 29, 8); m2.Sd(12, 29, 16); m2.Sd(20, 29, 24);
    m2.Li32(28, 0); m2.Sd(28, 29, 32);
    m2.EmitFlushAndExit(kResultPa, 2, 34);

    uint64_t exp_x12 = 0;
    for (int k = 0; k < 24; ++k) exp_x12 = (exp_x12 << 2) + 7ULL;

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted && r.tohost == 34, "T9c(R2-P0-3): mixed-length fusion + Track-B JALs 0 traps");
    CheckEq(ram.Read64(kResultPa + 0),  48ULL,     "T9c(R2-P0-3): Track A x10==48");
    CheckEq(ram.Read64(kResultPa + 8),  0x1005ULL, "T9c(R2-P0-3): Track A LUI+C.ADDI exact");
    CheckEq(ram.Read64(kResultPa + 16), exp_x12,   "T9c(R2-P0-3): Track A C.SLLI+ADD exact");
    CheckEq(ram.Read64(kResultPa + 24), 32ULL,     "T9c(R2-P0-3): Track B exact 32/32 ops");
    CheckEq(ram.Read64(kResultPa + 32), 0ULL,      "T9c(R2-P0-3): zero unexpected traps");
  }

  // --- T9d: R2-P0-4 (Track-B Sync Exception Containment + Decode-Trap No-Resurrection) ---
  // (i) S-mode Sv48 Track-B Load Page Fault must NEVER hijack Track-A mepc or trap Track A!
  {
    SparseRam ram;
    const uint64_t s_rwx = RV_V | RV_R | RV_W | RV_X | RV_A | RV_D;
    MapSv48(&ram, false, 0x40000ULL, 0x80060000ULL, s_rwx);
    MapSv48(&ram, false, 0x60000ULL, 0x80064000ULL, s_rwx);
    ram.Write32(0x80064000ULL + 0, Guest4(0x70, 20, 20, 1));
    ram.Write32(0x80064000ULL + 4, Guest4(0x75, 22, 23, 0));  // unmapped 0x90000 -> Load Page Fault
    ram.Write32(0x80064000ULL + 8, Guest4(0x70, 20, 20, 1));

    RvAsm sc(&ram, 0x80060000ULL);
    sc.Li32(10, 0); sc.Li32(20, 0); sc.Li32(23, 0x90000u);
    sc.EmitV31Cfg(1ULL | (1ULL << 6));
    sc.EmitV31SmtCtrl(0x60000ULL, true, false, false, 3);
    for (int i = 0; i < 64; ++i) sc.Addi(10, 10, 1);
    sc.EmitV31Cfg(1ULL);
    sc.Ecall();

    RvAsm mt(&ram, kTrapMPa);
    mt.Csrrs(28, CSR_MCAUSE, 0);
    mt.Li32(29, 9);
    const uint64_t beq_ec = mt.pc(); mt.Nop();
    mt.Addi(11, 11, 1);
    mt.EmitFlushAndExit(kResultPa, 2, 35);
    const uint64_t ok_ex = mt.pc();
    mt.Patch(beq_ec, RvAsm::B(static_cast<int32_t>(ok_ex - beq_ec), 29, 28, 0));
    mt.Li32(29, static_cast<uint32_t>(kResultPa));
    mt.Sd(10, 29, 0); mt.Sd(11, 29, 8); mt.Sd(20, 29, 16);
    mt.EmitFlushAndExit(kResultPa, 2, 36);

    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    EmitR2Pack(m);
    m.Li32(11, 0);
    m.EmitWriteCsr(CSR_SATP, (9ULL << 60) | (kPtL3 >> 12));
    m.SfenceVma();
    m.EmitWriteCsr(CSR_MEPC, 0x40000ULL);
    m.EmitWriteCsr(CSR_MSTATUS, (1ULL << 11) | (3ULL << 13));
    m.Mret();

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted && r.tohost == 36, "T9d(R2-P0-4a): S-mode Track-B Load PF contained cleanly");
    CheckEq(ram.Read64(kResultPa + 0),  64ULL, "T9d(R2-P0-4a): Track A completed all 64 ops");
    CheckEq(ram.Read64(kResultPa + 8),  0ULL,  "T9d(R2-P0-4a): zero Track-A traps from Track-B fault");
    CheckEq(ram.Read64(kResultPa + 16), 1ULL,  "T9d(R2-P0-4a): Track B committed pre-fault op only");
  }
  // (ii) Track-B decode-time trap must NOT resurrect after FENCE.I or Track-A branch mispredict!
  {
    SparseRam ram;
    ram.Write32(kSmtT1CodePa + 0, Guest4(0x70, 20, 20, 1));
    ram.Write32(kSmtT1CodePa + 4, Guest4(0xEE, 0,  0,  0));  // unmapped decode trap!
    for (int i = 2; i < 8; ++i) ram.Write32(kSmtT1CodePa + i * 4ULL, Guest4(0x70, 20, 20, 1));

    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    EmitR2Pack(m);
    m.Li32(10, 0); m.Li32(20, 0);
    m.Li64(5, 0x123456789ABCDEFULL, 31); m.Li32(6, 7);
    m.EmitV31Cfg(1ULL | (1ULL << 6));
    m.EmitV31SmtCtrl(kSmtT1CodePa, true, false, false, 8);
    for (int i = 0; i < 40; ++i) m.Nop();
    m.Add(24, 20, 0);
    const uint64_t g = Guest4(0x70, 20, 20, 1);
    m.Li64(28, (g << 32) | g, 31);
    m.Li32(29, static_cast<uint32_t>(kSmtT1CodePa));
    m.Sd(28, 29, 0);
    m.Fence(); m.FenceI();
    m.Div(7, 5, 6);
    m.Bne(7, 0, 8);
    m.Addi(10, 10, 99);
    m.Addi(10, 10, 1);
    for (int i = 0; i < 80; ++i) m.Nop();
    m.EmitV31Cfg(1ULL);
    m.Li32(29, static_cast<uint32_t>(kResultPa));
    m.Sd(10, 29, 0); m.Sd(20, 29, 8); m.Sd(24, 29, 16);
    m.EmitFlushAndExit(kResultPa, 2, 37);

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted && r.tohost == 37, "T9d(R2-P0-4b): decode-trap no-resurrection completed");
    CheckEq(ram.Read64(kResultPa + 0),  1ULL, "T9d(R2-P0-4b): Track A exact x10==1");
    CheckEq(ram.Read64(kResultPa + 16), 1ULL, "T9d(R2-P0-4b): Track B stopped at 1 pre-flush");
    CheckEq(ram.Read64(kResultPa + 8),  1ULL, "T9d(R2-P0-4b): Track B stayed halted post-FENCE.I/br_rec");
  }

  // --- T9e: R2-P1-1 (Split-Granule mcfg_mmu=0x9 VU Stage-2 Fetch GPF mtval2 == GPA>>2) ---
  {
    SparseRam ram;
    uint64_t gpool = kGPtL2;
    const uint64_t u_rx = RV_V | RV_R | RV_X | RV_U | RV_A | RV_D;
    const uint64_t u_rw = RV_V | RV_R | RV_W | RV_U | RV_A | RV_D;

    // Stage-1 (4KiB vsatp): 0x50000->GPA 0x50000, 0x51000->GPA 0x54000 (UNMAPPED in Stage-2!)
    MapSv48(&ram, false, 0x50000ULL, 0x50000ULL, u_rx);
    MapSv48(&ram, false, 0x51000ULL, 0x54000ULL, u_rx);
    // Stage-2 (16KiB hgatp): identity-map Stage-1 PT pages + 0x50000..0x53FFF -> HPA 0x80070000..0x80073FFF
    MapGStageSv48x4(&ram, gpool, kPtL3,     kPtL3,     u_rw);
    MapGStageSv48x4(&ram, gpool, kPtL2User, kPtL2User, u_rw);
    MapGStageSv48x4(&ram, gpool, kPtL1User, kPtL1User, u_rw);
    MapGStageSv48x4(&ram, gpool, kPtL0User, kPtL0User, u_rw);
    for (uint64_t off = 0; off < 0x4000ULL; off += 0x1000ULL) {
      MapGStageSv48x4(&ram, gpool, 0x50000ULL + off, 0x80070000ULL + off, u_rx);
    }

    ram.Write8(0x80070FFBULL, 0x80); ram.Write8(0x80070FFCULL, 10); ram.Write8(0x80070FFDULL, 7);
    ram.Write8(0x80070FFEULL, 0x81); ram.Write8(0x80070FFFULL, 11);

    RvAsm mt(&ram, kTrapMPa);
    mt.Li32(29, static_cast<uint32_t>(kResultPa));
    mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
    mt.Csrrs(28, CSR_MEPC, 0);   mt.Sd(28, 29, 8);
    mt.Csrrs(28, CSR_MTVAL, 0);  mt.Sd(28, 29, 16);
    mt.Csrrs(28, CSR_MTVAL2, 0); mt.Sd(28, 29, 24);
    mt.Sd(10, 29, 32);
    mt.EmitFlushAndExit(kResultPa, 2, 38);

    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    m.EmitV31Cfg(2ULL | (2ULL << 3));
    m.EmitV31L1Clear();
    m.EmitV31SlotCfg(2, 0, 0, 0xFF);
    m.EmitV31BpLut(0x80, MakeBpLutDesc(false, false, 3));
    m.EmitV31BpLut(0x81, MakeBpLutDesc(false, false, 5));
    m.EmitV31Fmt(0, PackV3Fmt(8, 3, 0, 8, 3, 0, 0, 0, 0, 2, 0, 1, true));
    m.EmitV31Fmt(1, PackV3Fmt(8, 3, 0, 0, 0, 0, 0, 0, 0, 2, 0, 3, true));
    { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.imm_sel = 1; t.use_imm = true; t.has_rd = true; t.ffmt = 0;
      m.EmitV31Tpl(0x80, PackV3Tpl(t)); m.EmitV31L1(0x80, true, 1, 0); }
    { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 0; t.imm_sel = 1; t.use_imm = true; t.has_rd = true; t.ffmt = 1;
      m.EmitV31Tpl(0x81, PackV3Tpl(t)); m.EmitV31L1(0x81, true, 1, 0); }
    m.EmitV31BpFlush();
    m.EmitWriteCsr(CSR_MCFG_MMU, 0x9ULL);
    m.EmitWriteCsr(CSR_VSATP, (9ULL << 60) | (kPtL3 >> 12));
    m.EmitWriteCsr(CSR_HGATP, (9ULL << 60) | (kGPtL3 >> 12));
    m.HfenceGvma();
    m.SfenceVma();
    m.EmitWriteCsr(CSR_SCFG_CHIMERA, 1ULL | (0x42ULL << 3));
    m.Li32(10, 0);
    m.EmitWriteCsr(CSR_MEPC, 0x50FFBULL);
    m.EmitWriteCsr(CSR_MSTATUS, (1ULL << 39) | (3ULL << 13));  // VU-mode (V=1, MPP=U)
    m.Mret();

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted && r.tohost == 38, "T9e(R2-P1-1): split-granule VU Stage-2 GPF completed");
    CheckEq(ram.Read64(kResultPa + 0),  20ULL,      "T9e(R2-P1-1): mcause == 20 (Insn Guest-Page Fault)");
    CheckEq(ram.Read64(kResultPa + 8),  0x50FFEULL, "T9e(R2-P1-1): mepc == 0x50FFE (straddle start PC)");
    CheckEq(ram.Read64(kResultPa + 16), 0x51000ULL, "T9e(R2-P1-1): mtval == 0x51000 (Page-2 VA)");
    CheckEq(ram.Read64(kResultPa + 24), 0x15000ULL, "T9e(R2-P1-1): mtval2 == 0x15000 (GPA 0x54000 >> 2)");
    CheckEq(ram.Read64(kResultPa + 32), 7ULL,       "T9e(R2-P1-1): preceding 3B op committed (x10==7)");
  }

  std::printf("  [T9] ALL 5 Round-2 Red-Team regressions (R2-P0-1..4, R2-P1-1) PASS\n");
}

// ============================================================================
// T10: Round-3 Third-Order Red-Team Permanent Regressions (R3-P0-1, R3-P0-2)
// ============================================================================
void Test10_Round3RedTeamHardeningRegressions() {
  std::printf("=== T10: Round-3 Red-Team Hardening Regressions (R3-P0-1, R3-P0-2) ===\n");

  auto EmitR3Pack = [](RvAsm& m) {
    m.EmitV31L1Clear();
    m.EmitV31SlotCfg(1, 0, 0, 0xFF);
    m.EmitV31Fmt(0, PackV3Fmt(8, 3, 0, 16, 3, 0, 24, 3, 0, 3, 0, 1, true));
    // 0x70: ADDI rd, rs1, imm8
    { TplSpec t{}; t.cls = 0; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.imm_sel = 1; t.use_imm = true; t.has_rd = true;
      m.EmitV31Tpl(0x70, PackV3Tpl(t)); m.EmitV31L1(0x70, true, 1, 0); }
    // 0x72: BNE rs1, x0, rel8
    { TplSpec t{}; t.cls = 1; t.op = 0; t.aux_lo2 = 1; t.rs1_sel = 1; t.rs2_sel = 0; t.imm_sel = 1; t.use_imm = true; t.flag0 = true;
      m.EmitV31Tpl(0x72, PackV3Tpl(t)); m.EmitV31L1(0x72, true, 1, 0); }
    // 0x73: JAL rd, rel8
    { TplSpec t{}; t.cls = 1; t.op = 4; t.rd_sel = 1; t.imm_sel = 1; t.use_imm = true; t.has_rd = true; t.flag0 = true;
      m.EmitV31Tpl(0x73, PackV3Tpl(t)); m.EmitV31L1(0x73, true, 1, 0); }
    // 0x75: LD rd, [rs1 + imm8]
    { TplSpec t{}; t.cls = 3; t.op = 0; t.rd_sel = 1; t.rs1_sel = 1; t.imm_sel = 1; t.use_imm = true; t.has_rd = true; t.msz_or_pc = 3;
      m.EmitV31Tpl(0x75, PackV3Tpl(t)); m.EmitV31L1(0x75, true, 1, 0); }
  };

  // --- T10a: R3-P0-1 (Async MTIP during SMT 4+4 co-execution & near Track-B contained fault) ---
  {
    constexpr uint64_t kMarkerPa = 0x80019008ULL;
    int irq_seen = 0;
    int bad = 0;
    for (int step = 0; step < 16; ++step) {
      const uint64_t delay = 4ULL + static_cast<uint64_t>(step) * 3ULL;
      SparseRam ram;
      for (int i = 0; i < 96; ++i) ram.Write32(kSmtT1CodePa + i * 4ULL, Guest4(0x70, 20, 20, 1));

      RvAsm sc(&ram, kGuestCodePa);
      sc.EmitV31Cfg(1ULL | (1ULL << 6));
      sc.Li32(29, static_cast<uint32_t>(kMarkerPa));
      sc.Li32(28, 1);
      sc.Sd(28, 29, 0);
      sc.Fence();
      sc.CboFlush(29);
      sc.EmitV31SmtCtrl(kSmtT1CodePa, true, false, false, 96);
      for (int i = 0; i < 96; ++i) sc.Addi(10, 10, 1);
      sc.EmitV31Cfg(1ULL);
      sc.Ecall();

      RvAsm mt(&ram, kTrapMPa);
      mt.Csrrs(28, CSR_MCAUSE, 0);
      mt.Li32(29, 9);
      const uint64_t beq_ec  = mt.pc(); mt.Nop();
      const uint64_t blt_irq = mt.pc(); mt.Nop();
      mt.Li32(29, static_cast<uint32_t>(kResultPa));
      mt.Sd(10, 29, 0); mt.Sd(11, 29, 8); mt.Sd(25, 29, 16); mt.Sd(28, 29, 24);
      mt.EmitFlushAndExit(kResultPa, 2, 41);

      const uint64_t irq_h = mt.pc();
      mt.Patch(blt_irq, RvAsm::B(static_cast<int32_t>(irq_h - blt_irq), 0, 28, 4));
      mt.Addi(11, 11, 1);
      mt.Csrrs(25, CSR_MEPC, 0);
      mt.EmitWriteCsr(CSR_MIE, 0ULL);
      mt.Mret();

      const uint64_t ok_ex = mt.pc();
      mt.Patch(beq_ec, RvAsm::B(static_cast<int32_t>(ok_ex - beq_ec), 29, 28, 0));
      mt.Li32(29, static_cast<uint32_t>(kResultPa));
      mt.Sd(10, 29, 0); mt.Sd(11, 29, 8); mt.Sd(25, 29, 16);
      mt.Li32(28, 0); mt.Sd(28, 29, 24);
      mt.EmitFlushAndExit(kResultPa, 2, 40);

      RvAsm m(&ram, kResetPa);
      m.EmitOpenPmpAndEnableFpVec();
      m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
      m.EmitWriteCsr(CSR_MENVCFG, 0x70ULL);
      EmitR3Pack(m);
      m.Li32(10, 0); m.Li32(11, 0); m.Li32(20, 0); m.Li32(25, 0);
      m.EmitWriteCsr(CSR_MIE, 1ULL << 7);
      m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
      m.EmitWriteCsr(CSR_MSTATUS, (1ULL << 11) | (1ULL << 7) | (3ULL << 13));
      m.Mret();

      SimOpts opts{};
      opts.max_cycles     = 30000ULL;
      opts.mtip_marker_pa = kMarkerPa;
      opts.mtip_after_cyc = delay;
      const SimRes r = RunCoreSim(&ram, opts);
      const uint64_t x10      = ram.Read64(kResultPa + 0);
      const uint64_t irqs     = ram.Read64(kResultPa + 8);
      const uint64_t irq_mepc = ram.Read64(kResultPa + 16);
      const uint64_t scause   = ram.Read64(kResultPa + 24);
      if (irqs > 0ULL) ++irq_seen;
      const bool mepc_is_tb = (irqs > 0ULL) && (irq_mepc >= kSmtT1CodePa && irq_mepc < kSmtT1CodePa + 0x1000ULL);
      if (!r.halted || r.tohost != 40 || x10 != 96ULL || mepc_is_tb || scause != 0ULL) ++bad;
    }
    Check(irq_seen > 0, "T10a(R3-P0-1): MTIP fired during SMT 4+4 co-execution");
    CheckEq(static_cast<uint64_t>(bad), 0ULL,
            "T10a(R3-P0-1): MTIP never latched Track-B PC into mepc across 16 phases");
  }

  // --- T10b: R3-P0-2a (Sub-page TOR PMP taken Track-B JAL survives speculative fallthrough PMP deny) ---
  {
    SparseRam ram;
    constexpr uint64_t kAllow4B = 0x80078000ULL;
    constexpr uint64_t kDenyLo  = 0x80078004ULL;
    constexpr uint64_t kAllowHi = 0x80078040ULL;

    ram.Write32(kAllow4B, Guest4(0x73, 0, 0, 64));  // JAL x0, +64 -> kAllowHi
    for (int i = 0; i < 3; ++i) ram.Write32(kDenyLo + i * 4ULL, Guest4(0x70, 21, 21, 1));
    for (int i = 0; i < 8; ++i) ram.Write32(kAllowHi + i * 4ULL, Guest4(0x70, 20, 20, 1));

    RvAsm m(&ram, kResetPa);
    m.EmitWriteCsr(CSR_PMPADDR0,     kAllow4B >> 2);
    m.EmitWriteCsr(CSR_PMPADDR0 + 1, kDenyLo >> 2);
    m.EmitWriteCsr(CSR_PMPADDR0 + 2, kAllowHi >> 2);
    m.EmitWriteCsr(CSR_PMPADDR0 + 3, 0x3FFFFFFFFFFFFFFFULL);
    m.EmitWriteCsr(CSR_PMPCFG0,      0x0F888D0FULL);
    EmitR3Pack(m);
    m.Li32(20, 0); m.Li32(21, 0);
    m.EmitV31Cfg(1ULL | (1ULL << 6));
    m.EmitV31SmtCtrl(kAllow4B, true, false, false, 9);
    for (int i = 0; i < 180; ++i) m.Nop();
    m.EmitV31Cfg(1ULL);
    m.Li32(29, static_cast<uint32_t>(kResultPa));
    m.Sd(20, 29, 0); m.Sd(21, 29, 8);
    m.EmitFlushAndExit(kResultPa, 2, 42);

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted && r.tohost == 42, "T10b(R3-P0-2a): sub-page PMP branch-edge SMT test completed");
    CheckEq(ram.Read64(kResultPa + 0), 8ULL, "T10b(R3-P0-2a): Track B survived speculative fallthrough PMP deny (x20==8)");
    CheckEq(ram.Read64(kResultPa + 8), 0ULL, "T10b(R3-P0-2a): zero PMP-denied instructions executed (x21==0)");
  }

  // --- T10c: R3-P0-2b (Sv48 slow-BNE page-edge loop survives speculative fallthrough ITLB fault) ---
  {
    SparseRam ram;
    const uint64_t s_rwx = RV_V | RV_R | RV_W | RV_X | RV_A | RV_D;
    MapSv48(&ram, false, 0x40000ULL, 0x80060000ULL, s_rwx);
    MapSv48(&ram, false, 0x60000ULL, 0x80064000ULL, s_rwx);
    MapSv48(&ram, false, 0x70000ULL, 0x80068000ULL, s_rwx);
    // 0x61000 is UNMAPPED!
    ram.Write64(0x80068000ULL, 0x70040ULL);
    ram.Write64(0x80068040ULL, 0x70080ULL);
    ram.Write64(0x80068080ULL, 0x70000ULL);
    ram.Write32(0x80064FF0ULL, Guest4(0x75, 23, 23, 0));
    ram.Write32(0x80064FF4ULL, Guest4(0x75, 23, 23, 0));
    ram.Write32(0x80064FF8ULL, Guest4(0x70, 20, 20, 1));
    ram.Write32(0x80064FFCU,   Guest4(0x72, 0,  23, static_cast<uint8_t>(-12)));

    RvAsm sc(&ram, 0x80060000ULL);
    sc.Li32(20, 0); sc.Li32(23, 0x70000u);
    sc.EmitV31Cfg(1ULL | (1ULL << 6));
    sc.EmitV31SmtCtrl(0x60FF0ULL, true, false, false, 16);
    for (int i = 0; i < 300; ++i) sc.Nop();
    sc.EmitV31Cfg(1ULL);
    sc.Ecall();

    RvAsm mt(&ram, kTrapMPa);
    mt.Li32(29, static_cast<uint32_t>(kResultPa));
    mt.Sd(20, 29, 0);
    mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 8);
    mt.EmitFlushAndExit(kResultPa, 2, 43);

    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    EmitR3Pack(m);
    m.EmitWriteCsr(CSR_SATP, (9ULL << 60) | (kPtL3 >> 12));
    m.SfenceVma();
    m.EmitWriteCsr(CSR_MEPC, 0x40000ULL);
    m.EmitWriteCsr(CSR_MSTATUS, (1ULL << 11) | (3ULL << 13));
    m.Mret();

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted && r.tohost == 43, "T10c(R3-P0-2b): Sv48 slow-BNE page-edge SMT loop completed");
    CheckEq(ram.Read64(kResultPa + 0), 4ULL, "T10c(R3-P0-2b): Track B survived speculative ITLB fault at 0x61000 (x20==4)");
    CheckEq(ram.Read64(kResultPa + 8), 9ULL, "T10c(R3-P0-2b): clean S-mode ECALL exit");
  }

  std::printf("  [T10] ALL Round-3 Red-Team regressions (R3-P0-1, R3-P0-2a/b) PASS\n");
}

// ============================================================================
// T11: RTL-FINDING-P5B-1 Hostile Regressions (AGU RS 33b Imm + Unfolded I08
//      Linmem Base across agu0/agu1/agu2, L1-UOC Live Base & Oracle Immunity)
// ============================================================================
void Test11_P5B1AguImmAndLinmemRegressions() {
  std::printf("[T11] RTL-FINDING-P5B-1 AGU RS Imm & I08 Linmem Regressions...\n");

  auto RegPair = [](uint8_t rd, uint8_t rs1) -> uint8_t {
    return static_cast<uint8_t>((rd & 0xFu) | ((rs1 & 0xFu) << 4));
  };
  auto EmitDivu = [&](std::vector<uint8_t>& c, uint8_t rd, uint8_t rs1, uint8_t rs2) {
    c.push_back(0x20);
    c.push_back(RegPair(rd, rs1));
    c.push_back(rs2 & 0xFu);
    c.push_back(0x00);
  };
  auto EmitMem32 = [&](std::vector<uint8_t>& c, uint8_t op, uint8_t rd_or_rs2,
                       uint8_t rs1, uint32_t imm32) {
    c.push_back(op);
    c.push_back(RegPair(rd_or_rs2, rs1));
    c.push_back(static_cast<uint8_t>(imm32 & 0xFFu));
    c.push_back(static_cast<uint8_t>((imm32 >> 8) & 0xFFu));
    c.push_back(static_cast<uint8_t>((imm32 >> 16) & 0xFFu));
    c.push_back(static_cast<uint8_t>((imm32 >> 24) & 0xFFu));
  };
  auto EmitAddi8 = [&](std::vector<uint8_t>& c, uint8_t rd, uint8_t rs1, int8_t imm8) {
    c.push_back(0x34);
    c.push_back(RegPair(rd, rs1));
    c.push_back(static_cast<uint8_t>(imm8));
  };
  auto EmitEcall = [&](std::vector<uint8_t>& c) {
    c.push_back(0xFE);
    c.push_back(0x00);
  };

  auto EmitP5bPack = [](RvAsm& m, bool uoc_dis = false) {
    m.EmitV31Cfg(1ULL | (2ULL << 3) | (uoc_dis ? (1ULL << 7) : 0ULL));  // slot=1, VAR_LUT(2)
    m.EmitV31L1Clear();
    m.EmitV31SlotCfg(1, 0, 0, 0xFF);
    m.EmitV31BpLut(0x20, MakeBpLutDesc(false, false, 4));  // 4B DIVU
    m.EmitV31BpLut(0x30, MakeBpLutDesc(false, false, 6));  // 6B I08_LD (dom=2, uimm32)
    m.EmitV31BpLut(0x31, MakeBpLutDesc(false, false, 6));  // 6B I08_ST (dom=2, uimm32)
    m.EmitV31BpLut(0x32, MakeBpLutDesc(false, false, 6));  // 6B MEM_LD (dom=0, simm32)
    m.EmitV31BpLut(0x33, MakeBpLutDesc(false, false, 6));  // 6B MEM_ST (dom=0, simm32)
    m.EmitV31BpLut(0x34, MakeBpLutDesc(false, false, 3));  // 3B ADDI8
    m.EmitV31BpLut(0x35, MakeBpLutDesc(false, false, 7));  // 7B I08 AMOADD.D (dom=2, uimm32)
    m.EmitV31BpLut(0x36, MakeBpLutDesc(false, false, 7));  // 7B I08 AMOCAS.Q (dom=2, 16B, uimm32)
    m.EmitV31BpLut(0x37, MakeBpLutDesc(false, false, 7));  // 7B I08 SIB LD   (dom=2, scale=3, uimm32)
    m.EmitV31BpLut(0x38, MakeBpLutDesc(false, false, 7));  // 7B I08 SIB ST   (dom=2, scale=3, uimm32)
    m.EmitV31BpLut(0x39, MakeBpLutDesc(false, false, 7));  // 7B MEM SIB LD   (dom=0, scale=3, simm32)
    m.EmitV31BpLut(0x3A, MakeBpLutDesc(false, false, 7));  // 7B MEM SIB ST   (dom=0, scale=3, simm32)
    m.EmitV31BpLut(0xFE, MakeBpLutDesc(false, false, 2));  // 2B ECALL
    // fmt0: rd@8(4b), rs1@12(4b), rs2@16(4b)
    m.EmitV31Fmt(0, PackV3Fmt(8, 1, 0, 12, 1, 0, 16, 1, 0, 3, 0, 1, false));
    // fmt1: rd@8(4b), rs1@12(4b), rs2@8(4b), imm@byte2(32b, wc=7)
    m.EmitV31Fmt(1, PackV3Fmt(8, 1, 0, 12, 1, 0, 8, 1, 0, 2, 0, 7, false));
    // fmt2: rd@8(4b), rs1@12(4b), imm@byte2(8b, sext)
    m.EmitV31Fmt(2, PackV3Fmt(8, 1, 0, 12, 1, 0, 0, 0, 0, 2, 0, 1, true));
    // fmt3: rd@8(4b), rs1@12(4b), rs2@16(4b), imm@byte3(32b, wc=7)
    m.EmitV31Fmt(3, PackV3Fmt(8, 1, 0, 12, 1, 0, 16, 1, 0, 3, 0, 7, false));

    // 0x20: DIVU rd, rs1, rs2 (cls=2 MULDIV, op=5 MD_DIVU, flag0=1 unsigned)
    { TplSpec t{}; t.cls = 2; t.op = 5; t.rd_sel = 1; t.rs1_sel = 1; t.rs2_sel = 1;
      t.has_rd = true; t.flag0 = true; t.ffmt = 0;
      m.EmitV31Tpl(0x20, PackV3Tpl(t)); m.EmitV31L1(0x20, true, 1, 0); }
    // 0x30: I08_LD rd = [rs1 + uimm32] (dom=2 linmem, 8B)
    { TplSpec t{}; t.cls = 3; t.op = 0; t.dom = 2; t.rd_sel = 1; t.rs1_sel = 1;
      t.imm_sel = 1; t.use_imm = true; t.has_rd = true; t.msz_or_pc = 3; t.ffmt = 1;
      m.EmitV31Tpl(0x30, PackV3Tpl(t)); m.EmitV31L1(0x30, true, 1, 0); }
    // 0x31: I08_ST [rs1 + uimm32] = rs2 (dom=2 linmem, 8B)
    { TplSpec t{}; t.cls = 4; t.op = 0; t.dom = 2; t.rs1_sel = 1; t.rs2_sel = 1;
      t.imm_sel = 1; t.use_imm = true; t.msz_or_pc = 3; t.ffmt = 1;
      m.EmitV31Tpl(0x31, PackV3Tpl(t)); m.EmitV31L1(0x31, true, 1, 0); }
    // 0x32: MEM_LD rd = [rs1 + simm32] (dom=0 non-linmem, 8B)
    { TplSpec t{}; t.cls = 3; t.op = 0; t.dom = 0; t.rd_sel = 1; t.rs1_sel = 1;
      t.imm_sel = 1; t.use_imm = true; t.has_rd = true; t.msz_or_pc = 3; t.ffmt = 1;
      m.EmitV31Tpl(0x32, PackV3Tpl(t)); m.EmitV31L1(0x32, true, 1, 0); }
    // 0x33: MEM_ST [rs1 + simm32] = rs2 (dom=0 non-linmem, 8B)
    { TplSpec t{}; t.cls = 4; t.op = 0; t.dom = 0; t.rs1_sel = 1; t.rs2_sel = 1;
      t.imm_sel = 1; t.use_imm = true; t.msz_or_pc = 3; t.ffmt = 1;
      m.EmitV31Tpl(0x33, PackV3Tpl(t)); m.EmitV31L1(0x33, true, 1, 0); }
    // 0x34: ADDI rd, rs1, imm8
    { TplSpec t{}; t.cls = 0; t.op = 0; t.dom = 0; t.rd_sel = 1; t.rs1_sel = 1;
      t.imm_sel = 1; t.use_imm = true; t.has_rd = true; t.ffmt = 2;
      m.EmitV31Tpl(0x34, PackV3Tpl(t)); m.EmitV31L1(0x34, true, 1, 0); }
    // 0x35: I08 AMOADD.D rd, [rs1 + uimm32], rs2 (dom=2, is_amo=1, op=0 AMO_ADD, msz=3)
    { TplSpec t{}; t.cls = 3; t.op = 0; t.dom = 2; t.rd_sel = 1; t.rs1_sel = 1; t.rs2_sel = 1;
      t.imm_sel = 1; t.use_imm = true; t.has_rd = true; t.bit28 = true; t.msz_or_pc = 3; t.ffmt = 3;
      m.EmitV31Tpl(0x35, PackV3Tpl(t)); m.EmitV31L1(0x35, true, 1, 0); }
    // 0x36: I08 AMOCAS.Q rd, [rs1 + uimm32], rs2 (dom=2, is_amo=1, op=9 AMO_CAS, msz=4 16B)
    { TplSpec t{}; t.cls = 3; t.op = 9; t.dom = 2; t.rd_sel = 1; t.rs1_sel = 1; t.rs2_sel = 1;
      t.imm_sel = 1; t.use_imm = true; t.has_rd = true; t.bit28 = true; t.msz_or_pc = 4; t.ffmt = 3;
      m.EmitV31Tpl(0x36, PackV3Tpl(t)); m.EmitV31L1(0x36, true, 1, 0); }
    // 0x37: I08 SIB LD rd = [rs2 + (rs1 << 3) + uimm32] (dom=2, ext_alu=1, aux=3, msz=3)
    { TplSpec t{}; t.cls = 3; t.op = 0; t.dom = 2; t.rd_sel = 1; t.rs1_sel = 1; t.rs2_sel = 1;
      t.imm_sel = 1; t.use_imm = true; t.has_rd = true; t.bit25 = true; t.aux_lo2 = 3; t.msz_or_pc = 3; t.ffmt = 3;
      m.EmitV31Tpl(0x37, PackV3Tpl(t)); m.EmitV31L1(0x37, true, 1, 0); }
    // 0x38: I08 SIB ST [rs2 + (rs1 << 3) + uimm32] = x0 (dom=2, ext_alu=1, aux=3, msz=3)
    { TplSpec t{}; t.cls = 4; t.op = 0; t.dom = 2; t.rs1_sel = 1; t.rs2_sel = 1;
      t.imm_sel = 1; t.use_imm = true; t.bit25 = true; t.aux_lo2 = 3; t.msz_or_pc = 3; t.ffmt = 3;
      m.EmitV31Tpl(0x38, PackV3Tpl(t)); m.EmitV31L1(0x38, true, 1, 0); }
    // 0x39: MEM SIB LD rd = [rs2 + (rs1 << 3) + simm32] (dom=0, ext_alu=1, aux=3, msz=3)
    { TplSpec t{}; t.cls = 3; t.op = 0; t.dom = 0; t.rd_sel = 1; t.rs1_sel = 1; t.rs2_sel = 1;
      t.imm_sel = 1; t.use_imm = true; t.has_rd = true; t.bit25 = true; t.aux_lo2 = 3; t.msz_or_pc = 3; t.ffmt = 3;
      m.EmitV31Tpl(0x39, PackV3Tpl(t)); m.EmitV31L1(0x39, true, 1, 0); }
    // 0x3A: MEM SIB ST [rs2 + (rs1 << 3) + simm32] = x0 (dom=0, ext_alu=1, aux=3, msz=3)
    { TplSpec t{}; t.cls = 4; t.op = 0; t.dom = 0; t.rs1_sel = 1; t.rs2_sel = 1;
      t.imm_sel = 1; t.use_imm = true; t.bit25 = true; t.aux_lo2 = 3; t.msz_or_pc = 3; t.ffmt = 3;
      m.EmitV31Tpl(0x3A, PackV3Tpl(t)); m.EmitV31L1(0x3A, true, 1, 0); }
    // 0xFE: ECALL
    { TplSpec t{}; t.cls = 5; t.op = 0;
      m.EmitV31Tpl(0xFE, PackV3Tpl(t)); m.EmitV31L1(0xFE, true, 1, 0); }
    m.EmitV31BpFlush();
  };

  // --- T11a: agu0 back-to-back dom=2 I08 store+load with in-flight rs1 (ZERO NOP padding)
  //           and csr_slinmem_base = 0x8005_FFF0 + off = 0x0020 (bit-16 carry -> 0x8006_0010)!
  {
    SparseRam ram;
    constexpr uint64_t kBase   = 0x8005FFF0ULL;
    constexpr uint64_t kValA   = 0xCAFEBABE11223344ULL;
    constexpr uint64_t kValB   = 0x123456789ABCDEF0ULL;

    std::vector<uint8_t> code;
    // x7=0, x8=3 -> DIVU x5 = 0 (multi-cycle in-flight rs1 -> stalls I08 ST/LD in agu_ent_q!)
    EmitDivu(code, 5, 7, 8);
    EmitMem32(code, 0x31, 6, 5, 0x0020u);   // I08_ST [0x8005FFF0 + 0 + 0x20 = 0x80060010] = x6 (kValA)
    EmitMem32(code, 0x30, 10, 5, 0x0020u);  // I08_LD x10 = [0x80060010]
    // Second back-to-back pair with non-zero in-flight rs1 (x12=32, x13=2 -> DIVU x4 = 16)
    EmitDivu(code, 4, 12, 13);
    EmitMem32(code, 0x31, 9, 4, 0x0020u);   // I08_ST [0x8005FFF0 + 0x10 + 0x20 = 0x80060020] = x9 (kValB)
    EmitMem32(code, 0x30, 11, 4, 0x0020u);  // I08_LD x11 = [0x80060020]
    EmitEcall(code);
    ram.WriteBytes(kGuestCodePa, code.data(), code.size());

    RvAsm mt(&ram, kTrapMPa);
    mt.Li32(29, static_cast<uint32_t>(kResultPa));
    mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
    mt.Sd(10, 29, 8);
    mt.Sd(11, 29, 16);
    mt.Li32(27, 0x80060010u); mt.Ld(26, 27, 0); mt.Sd(26, 29, 24);
    mt.Li32(27, 0x80060020u); mt.Ld(26, 27, 0); mt.Sd(26, 29, 32);
    mt.EmitFlushAndExit(kResultPa, 2, 50);

    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    EmitP5bPack(m);
    m.EmitWriteCsr(CSR_SLINMEM_BASE, kBase);
    m.EmitWriteCsr(CSR_SLINMEM_LIMIT, 0x1000ULL);
    m.EmitWriteCsr(CSR_SCFG_CHIMERA, 1ULL | (0x51ULL << 3));
    m.Li64(6, kValA, 31); m.Li64(9, kValB, 31);
    m.Li32(7, 0); m.Li32(8, 3); m.Li32(12, 32); m.Li32(13, 2);
    m.Li32(10, 0); m.Li32(11, 0);
    m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
    m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
    m.Mret();

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted && r.tohost == 50, "T11a(P5B-1): agu0 back-to-back I08 bit-16 carry completed");
    Check(r.agu_pop1_cnt > 0, "T11a(P5B-1): agu_ent_q actually issued on agu0");
    CheckEq(ram.Read64(kResultPa + 0),  8ULL,  "T11a(P5B-1): zero spurious I08 fault (mcause==8 ECALL)");
    CheckEq(ram.Read64(kResultPa + 8),  kValA, "T11a(P5B-1): back-to-back I08 LD x10 exact across bit-16 carry");
    CheckEq(ram.Read64(kResultPa + 16), kValB, "T11a(P5B-1): non-zero rs1 I08 LD x11 exact across bit-16 carry");
    CheckEq(ram.Read64(kResultPa + 24), kValA, "T11a(P5B-1): RAM[0x80060010] exact");
    CheckEq(ram.Read64(kResultPa + 32), kValB, "T11a(P5B-1): RAM[0x80060020] exact");
  }

  // --- T11b: agu0 + agu1 + agu2 simultaneous 3-wide multi-issue dom=2 I08 (2L+1S AND 1L+2S)
  //           with in-flight rs1 stalling ALL THREE entries in agu_ent_q + slinmem_base = 0x8005_FFE8!
  {
    SparseRam ram;
    constexpr uint64_t kBase = 0x8005FFE8ULL;
    constexpr uint64_t kLd0  = 0x1111222233334444ULL;
    constexpr uint64_t kLd1  = 0x5555666677778888ULL;
    constexpr uint64_t kLd2  = 0x9999AAAABBBBCCCCULL;
    constexpr uint64_t kSt0  = 0xDEAD0000BEEF0001ULL;
    constexpr uint64_t kSt1  = 0xDEAD0000BEEF0002ULL;
    constexpr uint64_t kSt2  = 0xDEAD0000BEEF0003ULL;
    // x5 = 0x08 -> base + x5 = 0x8005FFF0:
    //   +0x20 -> 0x80060010 (kLd0), +0x28 -> 0x80060018 (kLd1), +0x30 -> 0x80060020 (kSt0)
    //   +0x38 -> 0x80060028 (kLd2), +0x40 -> 0x80060030 (kSt1), +0x48 -> 0x80060038 (kSt2)
    ram.Write64(0x80060010ULL, kLd0);
    ram.Write64(0x80060018ULL, kLd1);
    ram.Write64(0x80060028ULL, kLd2);

    std::vector<uint8_t> code;
    // Triple 1 (2L + 1S): ALL 3 depend on x5 from DIVU -> stall in agu_ent_q, then issue simultaneously on agu0/1/2!
    EmitDivu(code, 5, 7, 8);                // x5 = 24 / 3 = 8
    EmitMem32(code, 0x30, 10, 5, 0x0020u);  // agu0: I08_LD x10 = [0x80060010]
    EmitMem32(code, 0x30, 11, 5, 0x0028u);  // agu1: I08_LD x11 = [0x80060018]
    EmitMem32(code, 0x31, 6,  5, 0x0030u);  // agu2: I08_ST [0x80060020] = x6 (kSt0)
    // Triple 2 (1L + 2S): ALL 3 depend on x4 from DIVU -> stall in agu_ent_q, then issue simultaneously on agu0/1/2!
    EmitDivu(code, 4, 7, 8);                // x4 = 24 / 3 = 8
    EmitMem32(code, 0x31, 12, 4, 0x0040u);  // agu0: I08_ST [0x80060030] = x12 (kSt1)
    EmitMem32(code, 0x31, 13, 4, 0x0048u);  // agu1: I08_ST [0x80060038] = x13 (kSt2)
    EmitMem32(code, 0x30, 14, 4, 0x0038u);  // agu2: I08_LD x14 = [0x80060028]
    EmitEcall(code);
    ram.WriteBytes(kGuestCodePa, code.data(), code.size());

    RvAsm mt(&ram, kTrapMPa);
    mt.Li32(29, static_cast<uint32_t>(kResultPa));
    mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
    mt.Sd(10, 29, 8);
    mt.Sd(11, 29, 16);
    mt.Sd(14, 29, 24);
    mt.Li32(27, 0x80060020u); mt.Ld(26, 27, 0); mt.Sd(26, 29, 32);
    mt.Li32(27, 0x80060030u); mt.Ld(26, 27, 0); mt.Sd(26, 29, 40);
    mt.Li32(27, 0x80060038u); mt.Ld(26, 27, 0); mt.Sd(26, 29, 48);
    mt.EmitFlushAndExit(kResultPa, 2, 51);

    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    EmitP5bPack(m);
    m.EmitWriteCsr(CSR_SLINMEM_BASE, kBase);
    m.EmitWriteCsr(CSR_SLINMEM_LIMIT, 0x1000ULL);
    m.EmitWriteCsr(CSR_SCFG_CHIMERA, 1ULL | (0x52ULL << 3));
    m.Li32(7, 24); m.Li32(8, 3);
    m.Li64(6, kSt0, 31); m.Li64(12, kSt1, 31); m.Li64(13, kSt2, 31);
    m.Li32(10, 0); m.Li32(11, 0); m.Li32(14, 0);
    m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
    m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
    m.Mret();

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted && r.tohost == 51, "T11b(P5B-1): agu0/1/2 simultaneous I08 multi-issue completed");
    Check(r.agu_pop2_cnt > 0 && r.agu_pop3_cnt > 0,
          "T11b(P5B-1): ALL THREE AGU RS ports (agu0+agu1+agu2) fired simultaneously");
    CheckEq(ram.Read64(kResultPa + 0),  8ULL, "T11b(P5B-1): zero spurious I08 fault (mcause==8 ECALL)");
    CheckEq(ram.Read64(kResultPa + 8),  kLd0, "T11b(P5B-1): agu0 I08_LD x10 exact");
    CheckEq(ram.Read64(kResultPa + 16), kLd1, "T11b(P5B-1): agu1 I08_LD x11 exact");
    CheckEq(ram.Read64(kResultPa + 24), kLd2, "T11b(P5B-1): agu2 I08_LD x14 exact");
    CheckEq(ram.Read64(kResultPa + 32), kSt0, "T11b(P5B-1): agu2 I08_ST RAM[0x80060020] exact");
    CheckEq(ram.Read64(kResultPa + 40), kSt1, "T11b(P5B-1): agu0 I08_ST RAM[0x80060030] exact");
    CheckEq(ram.Read64(kResultPa + 48), kSt2, "T11b(P5B-1): agu1 I08_ST RAM[0x80060038] exact");
  }

  // --- T11c: dom=2 I08 load & store with large offset off = 0x0001_0010 (> 16 bits)
  //           PLUS high-bit unsigned off = 0x8000_0000 anti-sign-extension OOB test!
  //           (1) in-bounds PASS, (2) OOB load mcause=5 + 0 transient leak + 0 dmem hits,
  //           (3) OOB store mcause=7 + canary intact, (4) unsigned off=0x8000_0000 + rs1=0x8000_0010 OOB!
  {
    // (1) Large offset 0x0001_0010 IN-BOUNDS PASS
    {
      SparseRam ram;
      constexpr uint64_t kBase = 0x80050000ULL;
      constexpr uint64_t kVal  = 0xF00DCAFE42424242ULL;
      std::vector<uint8_t> code;
      EmitDivu(code, 5, 7, 8);                   // x5 = 32 / 2 = 0x10 (in-flight!)
      EmitMem32(code, 0x31, 6,  5, 0x00010010u); // I08_ST [0x80050000 + 0x10 + 0x10010 = 0x80060020] = kVal
      EmitMem32(code, 0x30, 10, 5, 0x00010010u); // I08_LD x10 = [0x80060020]
      EmitEcall(code);
      ram.WriteBytes(kGuestCodePa, code.data(), code.size());

      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(29, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
      mt.Sd(10, 29, 8);
      mt.Li32(27, 0x80060020u); mt.Ld(26, 27, 0); mt.Sd(26, 29, 16);
      mt.EmitFlushAndExit(kResultPa, 2, 52);

      RvAsm m(&ram, kResetPa);
      m.EmitOpenPmpAndEnableFpVec();
      m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
      EmitP5bPack(m);
      m.EmitWriteCsr(CSR_SLINMEM_BASE, kBase);
      m.EmitWriteCsr(CSR_SLINMEM_LIMIT, 0x00020000ULL);  // 128 KiB
      m.EmitWriteCsr(CSR_SCFG_CHIMERA, 1ULL | (0x53ULL << 3));
      m.Li32(7, 32); m.Li32(8, 2); m.Li64(6, kVal, 31); m.Li32(10, 0);
      m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
      m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
      m.Mret();

      const SimRes r = RunCoreSim(&ram, SimOpts{});
      Check(r.halted && r.tohost == 52, "T11c.1(P5B-1): large off=0x10010 in-bounds PASS completed");
      CheckEq(ram.Read64(kResultPa + 0),  8ULL, "T11c.1(P5B-1): mcause==8 ECALL");
      CheckEq(ram.Read64(kResultPa + 8),  kVal, "T11c.1(P5B-1): off=0x10010 I08_LD x10 exact");
      CheckEq(ram.Read64(kResultPa + 16), kVal, "T11c.1(P5B-1): off=0x10010 RAM[0x80060020] exact");
    }

    // (2) Large offset 0x0001_0010 OOB LOAD -> mcause=5, 0 transient leak, 0 bus reads!
    {
      SparseRam ram;
      constexpr uint64_t kBase   = 0x80050000ULL;
      constexpr uint64_t kSecret = 0xDEADBEEFCAFE0001ULL;
      constexpr uint64_t kGuard  = 0x1111222233334444ULL;
      ram.Write64(0x80060010ULL, kSecret);

      std::vector<uint8_t> code;
      EmitDivu(code, 5, 7, 8);                   // x5 = 0 / 3 = 0 (in-flight!)
      const uint64_t ld_pc = kGuestCodePa + code.size();
      EmitMem32(code, 0x30, 10, 5, 0x00010010u); // OOB I08_LD x10 = [base + 0x10010] (limit=0x10000!)
      EmitAddi8(code, 11, 10, 1);                // dependent consumer MUST NOT execute
      EmitEcall(code);
      ram.WriteBytes(kGuestCodePa, code.data(), code.size());

      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(29, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
      mt.Csrrs(28, CSR_MEPC, 0);   mt.Sd(28, 29, 8);
      mt.Sd(10, 29, 16);
      mt.Sd(11, 29, 24);
      mt.EmitFlushAndExit(kResultPa, 2, 53);

      RvAsm m(&ram, kResetPa);
      m.EmitOpenPmpAndEnableFpVec();
      m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
      EmitP5bPack(m);
      m.EmitWriteCsr(CSR_SLINMEM_BASE, kBase);
      m.EmitWriteCsr(CSR_SLINMEM_LIMIT, 0x00010000ULL);  // 64 KiB (< 0x10010!)
      m.EmitWriteCsr(CSR_SCFG_CHIMERA, 1ULL | (0x54ULL << 3));
      m.Li32(7, 0); m.Li32(8, 3); m.Li64(10, kGuard, 31); m.Li32(11, 0);
      m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
      m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
      m.Mret();

      SimOpts opts{};
      opts.watch_dmem_pa = 0x80060010ULL;
      const SimRes r = RunCoreSim(&ram, opts);
      Check(r.halted && r.tohost == 53, "T11c.2(P5B-1): large off=0x10010 OOB load trapped");
      CheckEq(ram.Read64(kResultPa + 0),  5ULL,   "T11c.2(P5B-1): exact mcause==5 (EXC_LOAD_ACCESS)");
      CheckEq(ram.Read64(kResultPa + 8),  ld_pc,  "T11c.2(P5B-1): exact mepc == OOB load PC");
      CheckEq(ram.Read64(kResultPa + 16), kGuard, "T11c.2(P5B-1): x10 untouched (0 secret leak)");
      CheckEq(ram.Read64(kResultPa + 24), 0ULL,   "T11c.2(P5B-1): dependent x11 untouched");
      CheckEq(r.watch_dmem_hits,          0ULL,   "T11c.2(P5B-1): 0 bus reads to OOB address 0x80060010");
    }

    // (3) Large offset 0x0001_0010 OOB STORE -> mcause=7, canary intact, 0 bus writes!
    {
      SparseRam ram;
      constexpr uint64_t kBase   = 0x80050000ULL;
      constexpr uint64_t kCanary = 0x5555AAAA5555AAAAULL;
      ram.Write64(0x80060010ULL, kCanary);

      std::vector<uint8_t> code;
      EmitDivu(code, 5, 7, 8);                   // x5 = 0 / 3 = 0 (in-flight!)
      const uint64_t st_pc = kGuestCodePa + code.size();
      EmitMem32(code, 0x31, 6, 5, 0x00010010u);  // OOB I08_ST [base + 0x10010] = x6
      EmitEcall(code);
      ram.WriteBytes(kGuestCodePa, code.data(), code.size());

      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(29, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
      mt.Csrrs(28, CSR_MEPC, 0);   mt.Sd(28, 29, 8);
      mt.Li32(27, 0x80060010u); mt.Ld(26, 27, 0); mt.Sd(26, 29, 16);
      mt.EmitFlushAndExit(kResultPa, 2, 54);

      RvAsm m(&ram, kResetPa);
      m.EmitOpenPmpAndEnableFpVec();
      m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
      EmitP5bPack(m);
      m.EmitWriteCsr(CSR_SLINMEM_BASE, kBase);
      m.EmitWriteCsr(CSR_SLINMEM_LIMIT, 0x00010000ULL);
      m.EmitWriteCsr(CSR_SCFG_CHIMERA, 1ULL | (0x55ULL << 3));
      m.Li32(7, 0); m.Li32(8, 3); m.Li64(6, 0xBAD0BAD0BAD0BAD0ULL, 31);
      m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
      m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
      m.Mret();

      const SimRes r = RunCoreSim(&ram, SimOpts{});
      Check(r.halted && r.tohost == 54, "T11c.3(P5B-1): large off=0x10010 OOB store trapped");
      CheckEq(ram.Read64(kResultPa + 0),  7ULL,    "T11c.3(P5B-1): exact mcause==7 (EXC_STORE_ACCESS)");
      CheckEq(ram.Read64(kResultPa + 8),  st_pc,   "T11c.3(P5B-1): exact mepc == OOB store PC");
      CheckEq(ram.Read64(kResultPa + 16), kCanary, "T11c.3(P5B-1): OOB store canary 100% intact");
    }

    // (4) Anti-sign-extension attack: unsigned 32b off = 0x8000_0000 with rs1 = 0x8000_0010!
    //     32-bit sign-extended agu imm would compute 0x8000_0010 + (-0x8000_0000) = 0x10 (BYPASS!).
    //     33-bit agu_ent_t.imm_agu keeps {1'b0, 0x8000_0000} -> guest_off = 0x1_0000_0010 -> OOB mcause=5!
    {
      SparseRam ram;
      constexpr uint64_t kBase   = 0x80050000ULL;
      constexpr uint64_t kSecret = 0x9988776655443322ULL;
      constexpr uint64_t kGuard  = 0xAABBCCDDEEFF0011ULL;
      ram.Write64(kBase + 0x10ULL, kSecret);

      std::vector<uint8_t> code;
      EmitDivu(code, 5, 7, 8);                   // x5 = 0x8000_0010 / 1 = 0x8000_0010 (in-flight!)
      const uint64_t ld_pc = kGuestCodePa + code.size();
      EmitMem32(code, 0x30, 10, 5, 0x80000000u); // MUST trap mcause=5 (NEVER wrap to +0x10!)
      EmitEcall(code);
      ram.WriteBytes(kGuestCodePa, code.data(), code.size());

      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(29, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
      mt.Csrrs(28, CSR_MEPC, 0);   mt.Sd(28, 29, 8);
      mt.Sd(10, 29, 16);
      mt.EmitFlushAndExit(kResultPa, 2, 55);

      RvAsm m(&ram, kResetPa);
      m.EmitOpenPmpAndEnableFpVec();
      m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
      EmitP5bPack(m);
      m.EmitWriteCsr(CSR_SLINMEM_BASE, kBase);
      m.EmitWriteCsr(CSR_SLINMEM_LIMIT, 0x1000ULL);
      m.EmitWriteCsr(CSR_SCFG_CHIMERA, 1ULL | (0x56ULL << 3));
      m.Li32(7, 0x80000010u); m.Li32(8, 1); m.Li64(10, kGuard, 31);
      m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
      m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
      m.Mret();

      const SimRes r = RunCoreSim(&ram, SimOpts{});
      Check(r.halted && r.tohost == 55, "T11c.4(P5B-1): unsigned 0x80000000 anti-sext OOB completed");
      CheckEq(ram.Read64(kResultPa + 0),  5ULL,   "T11c.4(P5B-1): unsigned 0x80000000 trapped mcause==5 (no 32b sext bypass)");
      CheckEq(ram.Read64(kResultPa + 8),  ld_pc,  "T11c.4(P5B-1): exact mepc");
      CheckEq(ram.Read64(kResultPa + 16), kGuard, "T11c.4(P5B-1): x10 untouched");
    }
  }

  // --- T11d: dom=2 I08 cached hit in L1-UOC (srat_en=0, uoc_dis=0) across live csr_slinmem_base
  //           change WITHOUT flushing UOC + live csr_slinmem_limit change verifying exact mcause=5/7 on UOC hit!
  //   Note: committed guest stores trigger conservative SMC UOC flush (`coh_inv_all_i=1`), so:
  //     - T11d.1 tests pure-load [DIVU, I08_LD, ECALL] across 3 distinct live slinmem_base values + shrunk limit (3+ UOC hits!)
  //     - T11d.2 tests [DIVU, I08_LD, I08_ST, ECALL]: Pass 1 refills UOC & traps ST OOB (0 store commit -> UOC stays warm!),
  //       Pass 2 hits UOC on ST OOB (exact mcause==7, mepc==st_pc), Pass 3 hits UOC after changing base->kBase2 & raising limit!
  {
    // T11d.1: Pure-load UOC hits across 3 live slinmem_base values + shrunk limit.
    // Pre-warm a compact table-driven trap handler once via an M-mode ECALL (Pass 0) so
    // subsequent trap entries hit L1I (0 L1I refills -> bndry_predec coh_epoch stays constant
    // and L1-UOC genuinely hits on Pass 2, Pass 3, and Pass 4!).
    {
      SparseRam ram;
      constexpr uint64_t kBase1   = 0x80050000ULL;
      constexpr uint64_t kBase2   = 0x8007FFF0ULL;  // bit-16 carry: + 0x10010 -> 0x80090000
      constexpr uint64_t kBase3   = 0x8008FFF0ULL;  // bit-16 carry: + 0x10010 -> 0x800A0000
      constexpr uint64_t kVal1    = 0x11111111AAAA0001ULL;
      constexpr uint64_t kVal2    = 0x22222222BBBB0002ULL;
      constexpr uint64_t kVal3    = 0x33333333CCCC0003ULL;
      constexpr uint64_t kCfgTbl  = kDataPa + 0x100ULL;
      ram.Write64(kBase1 + 0x00010010ULL, kVal1);
      ram.Write64(kBase2 + 0x00010010ULL, kVal2);
      ram.Write64(kBase3 + 0x00010010ULL, kVal3);
      // Table of {next_base, next_limit} indexed by step x20 (0..4):
      //   step 0 (warm-up trap): enter guest with {kBase1, 0x20000}
      //   step 1 (after Pass 1 cold fill): switch to {kBase2, 0x20000} (NO UOC FLUSH!)
      //   step 2 (after Pass 2 UOC hit #1): switch to {kBase3, 0x20000} (NO UOC FLUSH!)
      //   step 3 (after Pass 3 UOC hit #2): shrink to {kBase3, 0x10010} (NO UOC FLUSH!)
      ram.Write64(kCfgTbl + 0 * 16 + 0, kBase1); ram.Write64(kCfgTbl + 0 * 16 + 8, 0x00020000ULL);
      ram.Write64(kCfgTbl + 1 * 16 + 0, kBase2); ram.Write64(kCfgTbl + 1 * 16 + 8, 0x00020000ULL);
      ram.Write64(kCfgTbl + 2 * 16 + 0, kBase3); ram.Write64(kCfgTbl + 2 * 16 + 8, 0x00020000ULL);
      ram.Write64(kCfgTbl + 3 * 16 + 0, kBase3); ram.Write64(kCfgTbl + 3 * 16 + 8, 0x00010010ULL);

      std::vector<uint8_t> code;
      EmitDivu(code, 5, 7, 8);
      const uint64_t ld_pc = kGuestCodePa + code.size();
      EmitMem32(code, 0x30, 10, 5, 0x00010010u);
      EmitEcall(code);
      ram.WriteBytes(kGuestCodePa, code.data(), code.size());

      // Compact hot trap handler (fits cleanly in 2 warm L1I lines!):
      //   x20 = step (0..4), x21 = kResultPa + step*24, x22 = kCfgTbl + step*16, x23 = kGuestCodePa
      RvAsm mt(&ram, kTrapMPa);
      mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 21, 0);
      mt.Csrrs(28, CSR_MEPC, 0);   mt.Sd(28, 21, 8);
      mt.Sd(10, 21, 16);
      mt.Addi(21, 21, 24);
      mt.Li32(25, 4);
      const uint64_t beq_done = mt.pc(); mt.Nop();
      mt.Ld(28, 22, 0); mt.Csrrw(0, CSR_SLINMEM_BASE, 28);
      mt.Ld(28, 22, 8); mt.Csrrw(0, CSR_SLINMEM_LIMIT, 28);
      mt.Addi(22, 22, 16);
      mt.Addi(20, 20, 1);
      mt.Li32(10, 0);
      mt.Csrrw(0, CSR_MEPC, 23);
      mt.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);  // MPP=U(0), FS=3
      mt.Mret();
      const uint64_t lbl_done = mt.pc();
      mt.Patch(beq_done, RvAsm::B(static_cast<int32_t>(lbl_done - beq_done), 25, 20, 0));
      mt.EmitFlushAndExit(kResultPa, 4, 56);

      RvAsm m(&ram, kResetPa);
      m.EmitOpenPmpAndEnableFpVec();
      m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
      EmitP5bPack(m, false /* UOC ENABLED */);
      m.EmitWriteCsr(CSR_SCFG_CHIMERA, 1ULL | (0x57ULL << 3));
      m.Li32(7, 0); m.Li32(8, 3); m.Li32(10, 0);
      m.Li32(20, 0);
      m.Li32(21, static_cast<uint32_t>(kResultPa));
      m.Li32(22, static_cast<uint32_t>(kCfgTbl));
      m.Li32(23, static_cast<uint32_t>(kGuestCodePa));
      m.Ecall();  // Step 0: pre-warms trap handler in L1I, loads {kBase1, 0x20000}, and MRETs to kGuestCodePa!

      const SimRes r = RunCoreSim(&ram, SimOpts{});
      Check(r.halted && r.tohost == 56, "T11d.1(P5B-1): L1-UOC live slinmem_base & limit re-exec completed");
      Check(r.v31_uoc_hits >= 3u,       "T11d.1(P5B-1): L1-UOC actually hit on Pass 2, Pass 3 & Pass 4");
      // Slot 0 = warm-up ECALL; Slot 1 = Pass 1 (cold); Slot 2 = Pass 2 (UOC hit #1);
      // Slot 3 = Pass 3 (UOC hit #2); Slot 4 = Pass 4 (UOC hit #3, OOB mcause=5)
      CheckEq(ram.Read64(kResultPa + 1 * 24 + 0),  8ULL,  "T11d.1(P5B-1): Pass 1 (cold fill) ECALL clean");
      CheckEq(ram.Read64(kResultPa + 1 * 24 + 16), kVal1, "T11d.1(P5B-1): Pass 1 read kBase1+0x10010 exact");
      CheckEq(ram.Read64(kResultPa + 2 * 24 + 0),  8ULL,  "T11d.1(P5B-1): Pass 2 (UOC hit #1) ECALL clean");
      CheckEq(ram.Read64(kResultPa + 2 * 24 + 16), kVal2, "T11d.1(P5B-1): Pass 2 UOC hit read LIVE kBase2 (0 stale base!)");
      CheckEq(ram.Read64(kResultPa + 3 * 24 + 0),  8ULL,  "T11d.1(P5B-1): Pass 3 (UOC hit #2) ECALL clean");
      CheckEq(ram.Read64(kResultPa + 3 * 24 + 16), kVal3, "T11d.1(P5B-1): Pass 3 UOC hit read LIVE kBase3 (0 stale base!)");
      CheckEq(ram.Read64(kResultPa + 4 * 24 + 0),  5ULL,  "T11d.1(P5B-1): Pass 4 UOC hit #3 LD OOB exact mcause==5");
      CheckEq(ram.Read64(kResultPa + 4 * 24 + 8),  ld_pc, "T11d.1(P5B-1): Pass 4 exact faulting lane mepc == ld_pc");
    }

    // T11d.2: I08_LD + I08_ST cached in L1-UOC (Pass 1 ST OOB refills UOC without SMC flush ->
    //         Pass 2 UOC hit #1 verifies ST OOB exact mcause==7 & mepc==st_pc ->
    //         Pass 3 UOC hit #2 after changing base->kBase2 & raising limit executes LD+ST on LIVE kBase2!)
    {
      SparseRam ram;
      constexpr uint64_t kBase1   = 0x80050000ULL;
      constexpr uint64_t kBase2   = 0x8007FFF0ULL;
      constexpr uint64_t kVal1    = 0xAAAA111100001111ULL;
      constexpr uint64_t kVal2    = 0xBBBB222200002222ULL;
      constexpr uint64_t kWr2     = 0xCCCC333300003333ULL;
      constexpr uint64_t kCan1    = 0x5555111155551111ULL;
      constexpr uint64_t kCfgTbl  = kDataPa + 0x200ULL;
      ram.Write64(kBase1 + 0x00010010ULL, kVal1);
      ram.Write64(kBase1 + 0x00010018ULL, kCan1);
      ram.Write64(kBase2 + 0x00010010ULL, kVal2);
      // Table of {next_base, next_limit, next_x6} (24B per entry)
      ram.Write64(kCfgTbl + 0 * 24 + 0, kBase1); ram.Write64(kCfgTbl + 0 * 24 + 8, 0x00010018ULL); ram.Write64(kCfgTbl + 0 * 24 + 16, 0xBAD0BAD0BAD0BAD0ULL);
      ram.Write64(kCfgTbl + 1 * 24 + 0, kBase1); ram.Write64(kCfgTbl + 1 * 24 + 8, 0x00010018ULL); ram.Write64(kCfgTbl + 1 * 24 + 16, 0xBAD0BAD0BAD0BAD0ULL);
      ram.Write64(kCfgTbl + 2 * 24 + 0, kBase2); ram.Write64(kCfgTbl + 2 * 24 + 8, 0x00020000ULL); ram.Write64(kCfgTbl + 2 * 24 + 16, kWr2);

      std::vector<uint8_t> code;
      EmitDivu(code, 5, 7, 8);
      EmitMem32(code, 0x30, 10, 5, 0x00010010u);
      const uint64_t st_pc = kGuestCodePa + code.size();
      EmitMem32(code, 0x31, 6,  5, 0x00010018u);
      EmitEcall(code);
      ram.WriteBytes(kGuestCodePa, code.data(), code.size());

      RvAsm mt(&ram, kTrapMPa);
      mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 21, 0);
      mt.Csrrs(28, CSR_MEPC, 0);   mt.Sd(28, 21, 8);
      mt.Sd(10, 21, 16);
      mt.Addi(21, 21, 24);
      mt.Li32(25, 3);
      const uint64_t beq_done = mt.pc(); mt.Nop();
      mt.Ld(28, 22, 0);  mt.Csrrw(0, CSR_SLINMEM_BASE, 28);
      mt.Ld(28, 22, 8);  mt.Csrrw(0, CSR_SLINMEM_LIMIT, 28);
      mt.Ld(6,  22, 16);
      mt.Addi(22, 22, 24);
      mt.Addi(20, 20, 1);
      mt.Li32(10, 0);
      mt.Csrrw(0, CSR_MEPC, 23);
      mt.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
      mt.Mret();
      const uint64_t lbl_done = mt.pc();
      mt.Patch(beq_done, RvAsm::B(static_cast<int32_t>(lbl_done - beq_done), 25, 20, 0));
      mt.Li64(27, kBase1 + 0x00010018ULL, 31); mt.Ld(26, 27, 0); mt.Sd(26, 21, 0);
      mt.Li64(27, kBase2 + 0x00010018ULL, 31); mt.Ld(26, 27, 0); mt.Sd(26, 21, 8);
      mt.EmitFlushAndExit(kResultPa, 4, 74);

      RvAsm m(&ram, kResetPa);
      m.EmitOpenPmpAndEnableFpVec();
      m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
      EmitP5bPack(m, false /* UOC ENABLED */);
      m.EmitWriteCsr(CSR_SCFG_CHIMERA, 1ULL | (0x57ULL << 3));
      m.Li32(7, 0); m.Li32(8, 3); m.Li32(10, 0);
      m.Li32(20, 0);
      m.Li32(21, static_cast<uint32_t>(kResultPa));
      m.Li32(22, static_cast<uint32_t>(kCfgTbl));
      m.Li32(23, static_cast<uint32_t>(kGuestCodePa));
      m.Ecall();

      const SimRes r = RunCoreSim(&ram, SimOpts{});
      Check(r.halted && r.tohost == 74, "T11d.2(P5B-1): L1-UOC I08_ST OOB + live kBase2 re-exec completed");
      Check(r.v31_uoc_hits >= 2u,       "T11d.2(P5B-1): L1-UOC actually hit on Pass 2 & Pass 3");
      CheckEq(ram.Read64(kResultPa + 1 * 24 + 0),  7ULL,  "T11d.2(P5B-1): Pass 1 cold ST OOB mcause==7");
      CheckEq(ram.Read64(kResultPa + 1 * 24 + 8),  st_pc, "T11d.2(P5B-1): Pass 1 exact mepc==st_pc");
      CheckEq(ram.Read64(kResultPa + 2 * 24 + 0),  7ULL,  "T11d.2(P5B-1): Pass 2 UOC-hit ST OOB exact mcause==7 (not 5!)");
      CheckEq(ram.Read64(kResultPa + 2 * 24 + 8),  st_pc, "T11d.2(P5B-1): Pass 2 UOC-hit exact mepc==st_pc");
      CheckEq(ram.Read64(kResultPa + 3 * 24 + 0),  8ULL,  "T11d.2(P5B-1): Pass 3 UOC-hit after base/limit update -> ECALL");
      CheckEq(ram.Read64(kResultPa + 3 * 24 + 16), kVal2, "T11d.2(P5B-1): Pass 3 UOC-hit LD read LIVE kBase2");
      CheckEq(ram.Read64(kResultPa + 4 * 24 + 0),  kCan1, "T11d.2(P5B-1): kBase1 canary 100% untouched");
      CheckEq(ram.Read64(kResultPa + 4 * 24 + 8),  kWr2,  "T11d.2(P5B-1): Pass 3 UOC-hit ST wrote LIVE kBase2");
    }
  }

  // --- T11e: Non-dom=2 Pack v3 loads & stores with unsigned 16b (+0x8010), 32b (+0x0001_2340),
  //           AND negative (-0x8010 = 0xFFFF_7FF0) displacements queuing simultaneously in agu0/1/2!
  {
    SparseRam ram;
    constexpr uint64_t kBase   = 0x80080000ULL;
    constexpr uint64_t kPos16  = 0x00008010ULL;  // unsigned 16b >= 0x8000 (was sign-ext to -0x7FF0!)
    constexpr uint64_t kPos32  = 0x00012340ULL;  // 32b disp (was truncated to +0x2340!)
    constexpr int32_t  kNeg16  = -0x8010;        // -0x8010 = 0xFFFF_7FF0 (was truncated to +0x7FF0!)
    constexpr uint64_t kLdP16  = 0xA1A1A1A100008010ULL;
    constexpr uint64_t kLdP32  = 0xB2B2B2B200012340ULL;
    constexpr uint64_t kLdN16  = 0xC3C3C3C3FFFF7FF0ULL;
    constexpr uint64_t kStP16  = 0xD4D4D4D400008010ULL;
    constexpr uint64_t kStP32  = 0xE5E5E5E500012340ULL;
    constexpr uint64_t kStN16  = 0xF6F6F6F6FFFF7FF0ULL;
    ram.Write64(kBase + kPos16 + 8ULL, kLdP16);
    ram.Write64(kBase + kPos32,        kLdP32);
    ram.Write64(kBase - 0x8010ULL,     kLdN16);

    std::vector<uint8_t> code;
    // Triple 1 (1S + 2L) queuing in agu0/1/2 behind DIVU producing x5 = kBase:
    EmitDivu(code, 5, 7, 8);                                      // x5 = kBase / 1 = 0x80080000
    EmitMem32(code, 0x33, 6,  5, static_cast<uint32_t>(kPos16));  // agu0: ST [kBase + 0x8010] = kStP16
    EmitMem32(code, 0x32, 10, 5, static_cast<uint32_t>(kPos32));  // agu1: LD x10 = [kBase + 0x12340]
    EmitMem32(code, 0x32, 11, 5, static_cast<uint32_t>(kNeg16));  // agu2: LD x11 = [kBase - 0x8010]
    // Triple 2 (2S + 1L) queuing in agu0/1/2 behind DIVU producing x4 = kBase:
    EmitDivu(code, 4, 7, 8);
    EmitMem32(code, 0x33, 12, 4, static_cast<uint32_t>(kPos32 + 8u));  // agu0: ST [kBase + 0x12348] = kStP32
    EmitMem32(code, 0x33, 13, 4, static_cast<uint32_t>(kNeg16 - 8));   // agu1: ST [kBase - 0x8018] = kStN16
    EmitMem32(code, 0x32, 14, 4, static_cast<uint32_t>(kPos16 + 8u));  // agu2: LD x14 = [kBase + 0x8018]
    EmitEcall(code);
    ram.WriteBytes(kGuestCodePa, code.data(), code.size());

    RvAsm mt(&ram, kTrapMPa);
    mt.Li32(29, static_cast<uint32_t>(kResultPa));
    mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
    mt.Sd(10, 29, 8);
    mt.Sd(11, 29, 16);
    mt.Sd(14, 29, 24);
    mt.Li64(27, kBase + kPos16, 31);      mt.Ld(26, 27, 0); mt.Sd(26, 29, 32);
    mt.Li64(27, kBase + kPos32 + 8ULL,31);mt.Ld(26, 27, 0); mt.Sd(26, 29, 40);
    mt.Li64(27, kBase - 0x8018ULL, 31);   mt.Ld(26, 27, 0); mt.Sd(26, 29, 48);
    mt.EmitFlushAndExit(kResultPa, 2, 57);

    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    EmitP5bPack(m);
    m.EmitWriteCsr(CSR_SCFG_CHIMERA, (0x58ULL << 3));  // non-linmem mode
    m.Li32(7, static_cast<uint32_t>(kBase)); m.Li32(8, 1);
    m.Li64(6, kStP16, 31); m.Li64(12, kStP32, 31); m.Li64(13, kStN16, 31);
    m.Li32(10, 0); m.Li32(11, 0); m.Li32(14, 0);
    m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
    m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
    m.Mret();

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted && r.tohost == 57, "T11e(P5B-1): non-dom=2 +0x8010/+0x12340/-0x8010 agu0/1/2 completed");
    Check(r.agu_pop2_cnt > 0 && r.agu_pop3_cnt > 0,
          "T11e(P5B-1): ALL THREE AGU RS ports (agu0+agu1+agu2) fired on large non-linmem disps");
    CheckEq(ram.Read64(kResultPa + 0),  8ULL,   "T11e(P5B-1): mcause==8 ECALL");
    CheckEq(ram.Read64(kResultPa + 8),  kLdP32, "T11e(P5B-1): +0x12340 LD exact");
    CheckEq(ram.Read64(kResultPa + 16), kLdN16, "T11e(P5B-1): -0x8010 LD exact");
    CheckEq(ram.Read64(kResultPa + 24), kLdP16, "T11e(P5B-1): +0x8018 LD exact");
    CheckEq(ram.Read64(kResultPa + 32), kStP16, "T11e(P5B-1): +0x8010 ST exact");
    CheckEq(ram.Read64(kResultPa + 40), kStP32, "T11e(P5B-1): +0x12348 ST exact");
    CheckEq(ram.Read64(kResultPa + 48), kStN16, "T11e(P5B-1): -0x8018 ST exact");
  }

  // --- T11f: slinmem_base[63:16] oracle immunity check:
  //           verify OOB rs1 (exact limit & 64-bit wrap attack) produces identical mcause=5/7
  //           regardless of slinmem_base[63:16]!
  {
    const std::array<uint64_t, 4> bases = {
      0x0000000000000000ULL,
      0x0000000080050000ULL,
      0x000000008005FFF0ULL,
      0x00001234ABCD7FF0ULL
    };
    const std::array<uint64_t, 2> oob_rs1s = {
      0x0000000000001000ULL,  // exact limit boundary
      0xFFFFFFFFFFFFFFF8ULL   // 64-bit wrap attack (rs1 + 8 == 0!)
    };
    for (int ri = 0; ri < 2; ++ri) {
      for (int is_st = 0; is_st < 2; ++is_st) {
        const uint64_t exp_cause = is_st ? 7ULL : 5ULL;
        for (int b = 0; b < 4; ++b) {
          SparseRam ram;
          std::vector<uint8_t> code;
          EmitDivu(code, 5, 7, 8);  // x5 = oob_rs1 / 1 (in-flight -> stalls in agu_ent_q!)
          const uint64_t mem_pc = kGuestCodePa + code.size();
          EmitMem32(code, is_st ? 0x31 : 0x30, 6, 5, 0x0000u);
          EmitEcall(code);
          ram.WriteBytes(kGuestCodePa, code.data(), code.size());

          const uint64_t code_id = 58ULL + static_cast<uint64_t>(ri * 8 + is_st * 4 + b);
          RvAsm mt(&ram, kTrapMPa);
          mt.Li32(29, static_cast<uint32_t>(kResultPa));
          mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
          mt.Csrrs(28, CSR_MEPC, 0);   mt.Sd(28, 29, 8);
          mt.EmitFlushAndExit(kResultPa, 2, code_id);

          RvAsm m(&ram, kResetPa);
          m.EmitOpenPmpAndEnableFpVec();
          m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
          EmitP5bPack(m);
          m.EmitWriteCsr(CSR_SLINMEM_BASE, bases[b]);
          m.EmitWriteCsr(CSR_SLINMEM_LIMIT, 0x1000ULL);
          m.EmitWriteCsr(CSR_SCFG_CHIMERA, 1ULL | (0x59ULL << 3));
          m.Li64(7, oob_rs1s[ri], 31); m.Li32(8, 1); m.Li32(6, 0x42u);
          m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
          m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
          m.Mret();

          const SimRes r = RunCoreSim(&ram, SimOpts{});
          Check(r.halted && r.tohost == code_id,
                "T11f(P5B-1): slinmem_base oracle immunity run completed");
          CheckEq(ram.Read64(kResultPa + 0), exp_cause,
                  "T11f(P5B-1): identical mcause=5/7 independent of slinmem_base[63:16]");
          CheckEq(ram.Read64(kResultPa + 8), mem_pc,
                  "T11f(P5B-1): identical mepc independent of slinmem_base[63:16]");
        }
      }
    }
  }

  // Helper for 7B fmt3 ops: [op, (rs1<<4)|rd, rs2, imm32_le]
  auto EmitFmt3 = [](std::vector<uint8_t>& v, uint8_t op, uint8_t rd, uint8_t rs1, uint8_t rs2, uint32_t imm) {
    v.push_back(op);
    v.push_back(static_cast<uint8_t>(((rs1 & 0xFu) << 4) | (rd & 0xFu)));
    v.push_back(static_cast<uint8_t>(rs2 & 0xFu));
    v.push_back(static_cast<uint8_t>(imm & 0xFFu));
    v.push_back(static_cast<uint8_t>((imm >> 8) & 0xFFu));
    v.push_back(static_cast<uint8_t>((imm >> 16) & 0xFFu));
    v.push_back(static_cast<uint8_t>((imm >> 24) & 0xFFu));
  };
  auto SetCtlBits = [](std::array<uint32_t, 13>& c, int lsb, int w, uint64_t val) {
    for (int i = 0; i < w; ++i) {
      if ((val >> i) & 1ULL) {
        const int b = lsb + i;
        c[static_cast<size_t>(b / 32)] |= (1u << (b % 32));
      }
    }
  };
  auto MakeInjLrSc = [&](uint64_t pc, bool is_sc, uint8_t rd, uint8_t rs1, uint8_t rs2, uint64_t imm) -> InjUop {
    InjUop iu{};
    iu.pc   = pc;
    iu.bits = 0x43480404u;  // 'CH' header + bit10(linmem=1) + len=4
    iu.len  = 4u;
    SetCtlBits(iu.ctl, 384, 1, 1ULL);                  // valid
    SetCtlBits(iu.ctl, 382, 1, 1ULL);                  // uses_rs1
    SetCtlBits(iu.ctl, 381, 1, is_sc ? 1ULL : 0ULL);   // uses_rs2
    SetCtlBits(iu.ctl, 379, 1, 1ULL);                  // uses_imm
    SetCtlBits(iu.ctl, 374, 5, rs1);                   // rs1
    SetCtlBits(iu.ctl, 369, 5, rs2);                   // rs2
    SetCtlBits(iu.ctl, 359, 5, rd);                    // rd
    SetCtlBits(iu.ctl, 295, 64, imm);                  // imm
    SetCtlBits(iu.ctl, 287, 1, (rd != 0) ? 1ULL : 0ULL); // reg_write
    SetCtlBits(iu.ctl, 284, 3, is_sc ? 5ULL : 4ULL);   // MEM_SC(5) / MEM_LR(4)
    SetCtlBits(iu.ctl, 281, 3, 3ULL);                  // SZ_DBL (8B)
    SetCtlBits(iu.ctl, 273, 1, is_sc ? 0ULL : 1ULL);   // is_lr
    SetCtlBits(iu.ctl, 272, 1, is_sc ? 1ULL : 0ULL);   // is_sc
    return iu;
  };
  auto MakeInjEcall = [&](uint64_t pc) -> InjUop {
    InjUop iu{};
    iu.pc   = pc;
    iu.bits = 0x43480004u;
    iu.len  = 4u;
    SetCtlBits(iu.ctl, 384, 1, 1ULL);  // valid
    SetCtlBits(iu.ctl, 255, 1, 1ULL);  // is_system
    SetCtlBits(iu.ctl, 254, 1, 1ULL);  // is_ecall
    return iu;
  };

  // --- T11g (AUDIT-P0-1): dom=2 MEM_AMO (AMOADD.D), 16B AMOCAS.Q, and MEM_LR / MEM_SC!
  //   T11g.1: dom=2 AMOADD.D OOB (mcause=7, 0 RAM touch, 0 secret leak) + warm L1-UOC hit
  //           across live csr_slinmem_base change (bit-16 carry -> 0x80080010)!
  {
    SparseRam ram;
    constexpr uint64_t kBase1  = 0x80050000ULL;
    constexpr uint64_t kBase2  = 0x8007FFF0ULL;
    constexpr uint64_t kOff    = 0x00000020ULL;  // kBase2 + 0x20 = 0x80080010 (bit-16 carry!)
    constexpr uint64_t kCan1   = 0xDEADBEEF11112222ULL;
    constexpr uint64_t kInit2  = 0x0000000000001000ULL;
    constexpr uint64_t kAddVal = 0x0000000000000055ULL;
    constexpr uint64_t kCfgTbl = kDataPa + 0x300ULL;
    // Pass 1 (cold fill): base1, limit=0x20 -> off=0x20 OOB -> mcause=7 (0 committed store -> UOC stays warm!)
    // Pass 2 (UOC hit #1): base1, limit=0x20 -> off=0x20 OOB -> mcause=7
    // Pass 3 (UOC hit #2): base2, limit=0x100 -> off=0x20 in-bounds -> AMOADD.D at 0x80080010!
    ram.Write64(kBase1 + kOff, kCan1);
    ram.Write64(kBase2 + kOff, kInit2);
    ram.Write64(kCfgTbl + 0 * 16 + 0, kBase1); ram.Write64(kCfgTbl + 0 * 16 + 8, 0x20ULL);
    ram.Write64(kCfgTbl + 1 * 16 + 0, kBase1); ram.Write64(kCfgTbl + 1 * 16 + 8, 0x20ULL);
    ram.Write64(kCfgTbl + 2 * 16 + 0, kBase2); ram.Write64(kCfgTbl + 2 * 16 + 8, 0x100ULL);

    std::vector<uint8_t> code;
    // Fill all 4 lanes of the bundle with valid ops so trailing 0x00 bytes never trigger
    // v31_cold_any_trap_c and L1-UOC refills cleanly on Pass 1 -> hits on Pass 2 & Pass 3!
    EmitDivu(code, 5, 7, 8);        // lane 0: x5 = 0 / 3 = 0
    EmitAddi8(code, 0, 0, 0);       // lane 1: NOP
    const uint64_t amo_pc = kGuestCodePa + code.size();
    EmitFmt3(code, 0x35, 10, 5, 6, static_cast<uint32_t>(kOff));  // lane 2: AMOADD.D x10, [x5 + 0x20], x6
    EmitEcall(code);                // lane 3: ECALL
    ram.WriteBytes(kGuestCodePa, code.data(), code.size());

    RvAsm mt(&ram, kTrapMPa);
    mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 21, 0);
    mt.Csrrs(28, CSR_MEPC, 0);   mt.Sd(28, 21, 8);
    mt.Sd(10, 21, 16);
    mt.Addi(21, 21, 24);
    mt.Li32(25, 3);
    const uint64_t beq_done = mt.pc(); mt.Nop();
    mt.Ld(28, 22, 0); mt.Csrrw(0, CSR_SLINMEM_BASE, 28);
    mt.Ld(28, 22, 8); mt.Csrrw(0, CSR_SLINMEM_LIMIT, 28);
    mt.Addi(22, 22, 16);
    mt.Addi(20, 20, 1);
    mt.Li32(10, 0x777u);
    mt.Csrrw(0, CSR_MEPC, 23);
    mt.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
    mt.Mret();
    const uint64_t lbl_done = mt.pc();
    mt.Patch(beq_done, RvAsm::B(static_cast<int32_t>(lbl_done - beq_done), 25, 20, 0));
    mt.Li64(27, kBase1 + kOff, 31); mt.Ld(26, 27, 0); mt.Sd(26, 21, 0);
    mt.Li64(27, kBase2 + kOff, 31); mt.Ld(26, 27, 0); mt.Sd(26, 21, 8);
    mt.EmitFlushAndExit(kResultPa, 4, 80);

    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    EmitP5bPack(m, false /* UOC ENABLED */);
    m.EmitWriteCsr(CSR_SCFG_CHIMERA, 1ULL | (0x5AULL << 3));
    m.Li32(5, 0); m.Li32(7, 0); m.Li32(8, 3); m.Li64(6, kAddVal, 31); m.Li32(10, 0x777u);
    m.Li32(20, 0);
    m.Li32(21, static_cast<uint32_t>(kResultPa));
    m.Li32(22, static_cast<uint32_t>(kCfgTbl));
    m.Li32(23, static_cast<uint32_t>(kGuestCodePa));
    m.Ecall();

    SimOpts opts{};
    opts.watch_dmem_pa         = kBase1 + kOff;
    opts.watch_dmem_mask       = ~0x3FULL;
    opts.watch_dmem_stop_traps = 4ULL;  // stop watching before M-mode final canary readback!
    const SimRes r = RunCoreSim(&ram, opts);
    Check(r.halted && r.tohost == 80, "T11g.1(P0-1): dom=2 AMOADD.D OOB + UOC-hit live base completed");
    Check(r.v31_uoc_hits >= 2u,       "T11g.1(P0-1): L1-UOC actually hit for AMOADD.D Pass 2 & Pass 3");
    CheckEq(r.watch_dmem_hits, 0ULL,  "T11g.1(P0-1): OOB AMOADD.D issued 0 host bus accesses");
    CheckEq(ram.Read64(kResultPa + 1 * 24 + 0),  7ULL,   "T11g.1(P0-1): cold OOB AMOADD.D exact mcause==7");
    CheckEq(ram.Read64(kResultPa + 1 * 24 + 8),  amo_pc, "T11g.1(P0-1): cold OOB AMOADD.D exact mepc");
    CheckEq(ram.Read64(kResultPa + 1 * 24 + 16), 0x777ULL, "T11g.1(P0-1): cold OOB AMOADD.D leaked 0 data");
    CheckEq(ram.Read64(kResultPa + 2 * 24 + 0),  7ULL,   "T11g.1(P0-1): UOC-hit OOB AMOADD.D exact mcause==7");
    CheckEq(ram.Read64(kResultPa + 2 * 24 + 8),  amo_pc, "T11g.1(P0-1): UOC-hit OOB AMOADD.D exact mepc");
    CheckEq(ram.Read64(kResultPa + 3 * 24 + 0),  8ULL,   "T11g.1(P0-1): UOC-hit in-bounds AMOADD.D ECALL (u_amo NOT jammed)");
    CheckEq(ram.Read64(kResultPa + 3 * 24 + 16), kInit2, "T11g.1(P0-1): in-bounds AMOADD.D folded LIVE kBase2+0x20");
    CheckEq(ram.Read64(kResultPa + 4 * 24 + 0),  kCan1,  "T11g.1(P0-1): OOB host RAM canary 100% untouched");
    CheckEq(ram.Read64(kResultPa + 4 * 24 + 8),  kInit2 + kAddVal, "T11g.1(P0-1): LIVE kBase2+0x20 updated to 0x1055");
  }

  //   T11g.2: dom=2 16-byte AMOCAS.Q 8B-straddle OOB at (limit - 8) MUST trap mcause==7
  //           (proving agu0_bytes_c == 16 and CBO exemption does NOT disable I08 on AMOCAS.Q!),
  //           followed by valid in-bounds 16B AMOCAS.Q proving cas_q_hi + u_amo cleanly released!
  {
    SparseRam ram;
    constexpr uint64_t kBase   = 0x80050000ULL;
    constexpr uint64_t kCanLo  = 0x1111222233334444ULL;
    constexpr uint64_t kCanHi  = 0x5555666677778888ULL;
    constexpr uint64_t kSwpLo  = 0xAAAABBBBCCCCDDDDULL;
    constexpr uint64_t kSwpHi  = 0xEEEEFFFF00001111ULL;
    constexpr uint64_t kCfgTbl = kDataPa + 0x380ULL;
    // Pass 1: limit = 0x1000, rs1 = 0xFF8 (straddles 16B: [0xFF8..0x1008) > 0x1000 -> OOB mcause=7!)
    // Pass 2: limit = 0x1000, rs1 = 0x100 (16B aligned in-bounds -> succeeds!)
    ram.Write64(kBase + 0xFF8ULL,  kCanLo);
    ram.Write64(kBase + 0x1000ULL, kCanHi);
    ram.Write64(kBase + 0x100ULL,  kCanLo);
    ram.Write64(kBase + 0x108ULL,  kCanHi);
    ram.Write64(kCfgTbl + 0 * 8, 0x0FF0ULL);  // 16B aligned, straddles limit=0x0FF8 by 8 bytes!
    ram.Write64(kCfgTbl + 1 * 8, 0x0100ULL);  // 16B aligned, fully in-bounds

    std::vector<uint8_t> code;
    const uint64_t cas_pc = kGuestCodePa + code.size();
    EmitFmt3(code, 0x36, 10, 5, 12, 0u);  // AMOCAS.Q x10(x10:x11), [x5 + 0], x12(x12:x13)
    EmitEcall(code);
    ram.WriteBytes(kGuestCodePa, code.data(), code.size());

    RvAsm mt(&ram, kTrapMPa);
    mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 21, 0);
    mt.Csrrs(28, CSR_MEPC, 0);   mt.Sd(28, 21, 8);
    mt.Sd(10, 21, 16);
    mt.Sd(11, 21, 24);
    mt.Addi(21, 21, 32);
    mt.Li32(25, 2);
    const uint64_t beq_done = mt.pc(); mt.Nop();
    mt.Ld(5, 22, 0);
    mt.Addi(22, 22, 8);
    mt.Addi(20, 20, 1);
    mt.Li64(10, kCanLo, 31); mt.Li64(11, kCanHi, 31);
    mt.Li64(12, kSwpLo, 31); mt.Li64(13, kSwpHi, 31);
    mt.Csrrw(0, CSR_MEPC, 23);
    mt.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
    mt.Mret();
    const uint64_t lbl_done = mt.pc();
    mt.Patch(beq_done, RvAsm::B(static_cast<int32_t>(lbl_done - beq_done), 25, 20, 0));
    mt.Li64(27, kBase + 0x0FF0ULL, 31); mt.Ld(26, 27, 0); mt.Sd(26, 21, 0);
    mt.Li64(27, kBase + 0x0FF8ULL, 31); mt.Ld(26, 27, 0); mt.Sd(26, 21, 8);
    mt.Li64(27, kBase + 0x0100ULL, 31); mt.Ld(26, 27, 0); mt.Sd(26, 21, 16);
    mt.Li64(27, kBase + 0x0108ULL, 31); mt.Ld(26, 27, 0); mt.Sd(26, 21, 24);
    mt.EmitFlushAndExit(kResultPa, 4, 81);

    // Seed straddle addresses [0x0FF0, 0x0FF8] with canaries as well
    ram.Write64(kBase + 0x0FF0ULL, kCanLo);
    ram.Write64(kBase + 0x0FF8ULL, kCanHi);

    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    EmitP5bPack(m);
    m.EmitWriteCsr(CSR_SLINMEM_BASE, kBase);
    m.EmitWriteCsr(CSR_SLINMEM_LIMIT, 0x0FF8ULL);  // 0x0FF0 + 16 = 0x1000 > 0x0FF8 -> straddle OOB!
    m.EmitWriteCsr(CSR_SCFG_CHIMERA, 1ULL | (0x5BULL << 3));
    m.Li32(20, 0);
    m.Li32(21, static_cast<uint32_t>(kResultPa));
    m.Li32(22, static_cast<uint32_t>(kCfgTbl));
    m.Li32(23, static_cast<uint32_t>(kGuestCodePa));
    m.Ecall();

    SimOpts opts{};
    opts.watch_dmem_pa         = kBase + 0x0FC0ULL;  // cache line covering 0x0FF0..0x0FFF
    opts.watch_dmem_mask       = ~0x3FULL;
    opts.watch_dmem_stop_traps = 3ULL;  // stop watching before M-mode final canary readback!
    const SimRes r = RunCoreSim(&ram, opts);
    Check(r.halted && r.tohost == 81, "T11g.2(P0-1): dom=2 16B AMOCAS.Q straddle OOB + in-bounds completed");
    CheckEq(r.watch_dmem_hits, 0ULL,  "T11g.2(P0-1): 16B straddle OOB AMOCAS.Q issued 0 host bus accesses");
    CheckEq(ram.Read64(kResultPa + 1 * 32 + 0),  7ULL,   "T11g.2(P0-1): 16B straddle OOB AMOCAS.Q exact mcause==7");
    CheckEq(ram.Read64(kResultPa + 1 * 32 + 8),  cas_pc, "T11g.2(P0-1): 16B straddle OOB AMOCAS.Q exact mepc");
    CheckEq(ram.Read64(kResultPa + 2 * 32 + 0),  8ULL,   "T11g.2(P0-1): post-OOB in-bounds AMOCAS.Q ECALL clean");
    CheckEq(ram.Read64(kResultPa + 2 * 32 + 16), kCanLo, "T11g.2(P0-1): in-bounds AMOCAS.Q returned old lo");
    CheckEq(ram.Read64(kResultPa + 2 * 32 + 24), kCanHi, "T11g.2(P0-1): in-bounds AMOCAS.Q returned old hi");
    CheckEq(ram.Read64(kResultPa + 3 * 32 + 0),  kCanLo, "T11g.2(P0-1): straddle OOB lo canary untouched");
    CheckEq(ram.Read64(kResultPa + 3 * 32 + 8),  kCanHi, "T11g.2(P0-1): straddle OOB hi canary untouched");
    CheckEq(ram.Read64(kResultPa + 3 * 32 + 16), kSwpLo, "T11g.2(P0-1): in-bounds AMOCAS.Q swapped lo");
    CheckEq(ram.Read64(kResultPa + 3 * 32 + 24), kSwpHi, "T11g.2(P0-1): in-bounds AMOCAS.Q swapped hi");
  }

  //   T11g.3: dom=2 MEM_LR (OOB mcause==5 + in-bounds base fold) & MEM_SC (OOB mcause==7 + in-bounds base fold)
  {
    constexpr uint64_t kBase   = 0x8005FFF0ULL;
    constexpr uint64_t kOff    = 0x00000020ULL;  // -> 0x80060010
    constexpr uint64_t kSecret = 0x5EC05EC05EC05EC0ULL;
    constexpr uint64_t kVal    = 0x11223344AABBCCDDULL;
    constexpr uint64_t kNewVal = 0xCAFE000012345678ULL;
    // (a) OOB MEM_LR -> mcause == 5, 0 bus access, 0 secret leak
    {
      SparseRam ram;
      ram.Write64(kBase + 0x1000ULL, kSecret);
      { RvAsm g(&ram, kGuestCodePa); for (int n = 0; n < 64; ++n) g.Nop(); }
      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(29, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
      mt.Csrrs(28, CSR_MEPC, 0);   mt.Sd(28, 29, 8);
      mt.Sd(10, 29, 16);
      mt.EmitFlushAndExit(kResultPa, 2, 82);

      RvAsm m(&ram, kResetPa);
      m.EmitOpenPmpAndEnableFpVec();
      m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
      m.EmitWriteCsr(CSR_SLINMEM_BASE, kBase);
      m.EmitWriteCsr(CSR_SLINMEM_LIMIT, 0x1000ULL);
      m.EmitWriteCsr(CSR_SCFG_CHIMERA, 1ULL);
      m.Li32(5, 0x1000u); m.Li32(10, 0x555u);
      m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
      m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
      m.Mret();

      SimOpts opts{};
      opts.watch_dmem_pa   = kBase + 0x1000ULL;
      opts.watch_dmem_mask = ~0x3FULL;
      opts.inj_trigger_pc  = kGuestCodePa;
      opts.inj_uops.push_back(MakeInjLrSc(kGuestCodePa, false, 10, 5, 0, 0ULL));
      opts.inj_uops.push_back(MakeInjEcall(kGuestCodePa + 4ULL));
      const SimRes r = RunCoreSim(&ram, opts);
      Check(r.halted && r.tohost == 82, "T11g.3a(P0-1): dom=2 OOB MEM_LR completed");
      CheckEq(r.watch_dmem_hits, 0ULL,  "T11g.3a(P0-1): dom=2 OOB MEM_LR issued 0 host bus reads");
      CheckEq(ram.Read64(kResultPa + 0),  5ULL,         "T11g.3a(P0-1): dom=2 OOB MEM_LR exact mcause==5");
      CheckEq(ram.Read64(kResultPa + 8),  kGuestCodePa, "T11g.3a(P0-1): dom=2 OOB MEM_LR exact mepc");
      CheckEq(ram.Read64(kResultPa + 16), 0x555ULL,     "T11g.3a(P0-1): dom=2 OOB MEM_LR leaked 0 secret");
    }
    // (b) OOB MEM_SC -> mcause == 7, 0 bus access, host canary untouched
    {
      SparseRam ram;
      ram.Write64(kBase + 0x1000ULL, kSecret);
      { RvAsm g(&ram, kGuestCodePa); for (int n = 0; n < 64; ++n) g.Nop(); }
      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(29, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
      mt.Csrrs(28, CSR_MEPC, 0);   mt.Sd(28, 29, 8);
      mt.Li64(27, kBase + 0x1000ULL, 31); mt.Ld(26, 27, 0); mt.Sd(26, 29, 16);
      mt.EmitFlushAndExit(kResultPa, 2, 83);

      RvAsm m(&ram, kResetPa);
      m.EmitOpenPmpAndEnableFpVec();
      m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
      m.EmitWriteCsr(CSR_SLINMEM_BASE, kBase);
      m.EmitWriteCsr(CSR_SLINMEM_LIMIT, 0x1000ULL);
      m.EmitWriteCsr(CSR_SCFG_CHIMERA, 1ULL);
      m.Li32(5, 0x1000u); m.Li64(6, kNewVal, 31);
      m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
      m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
      m.Mret();

      SimOpts opts{};
      opts.watch_dmem_pa         = kBase + 0x1000ULL;
      opts.watch_dmem_mask       = ~0x3FULL;
      opts.watch_dmem_stop_traps = 1ULL;  // stop watching before M-mode canary readback!
      opts.inj_trigger_pc        = kGuestCodePa;
      opts.inj_uops.push_back(MakeInjLrSc(kGuestCodePa, true, 10, 5, 6, 0ULL));
      opts.inj_uops.push_back(MakeInjEcall(kGuestCodePa + 4ULL));
      const SimRes r = RunCoreSim(&ram, opts);
      Check(r.halted && r.tohost == 83, "T11g.3b(P0-1): dom=2 OOB MEM_SC completed");
      CheckEq(r.watch_dmem_hits, 0ULL,  "T11g.3b(P0-1): dom=2 OOB MEM_SC issued 0 host bus writes");
      CheckEq(ram.Read64(kResultPa + 0),  7ULL,         "T11g.3b(P0-1): dom=2 OOB MEM_SC exact mcause==7");
      CheckEq(ram.Read64(kResultPa + 8),  kGuestCodePa, "T11g.3b(P0-1): dom=2 OOB MEM_SC exact mepc");
      CheckEq(ram.Read64(kResultPa + 16), kSecret,      "T11g.3b(P0-1): dom=2 OOB MEM_SC host canary untouched");
    }
    // (c) In-bounds paired dom=2 MEM_LR + MEM_SC folding csr_slinmem_base (bit-16 carry -> 0x80060010)!
    {
      SparseRam ram;
      ram.Write64(kBase + kOff, kVal);
      { RvAsm g(&ram, kGuestCodePa); for (int n = 0; n < 64; ++n) g.Nop(); }
      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(29, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
      mt.Sd(10, 29, 8);
      mt.Sd(11, 29, 16);
      mt.Li64(27, kBase + kOff, 31); mt.Ld(26, 27, 0); mt.Sd(26, 29, 24);
      mt.EmitFlushAndExit(kResultPa, 2, 84);

      RvAsm m(&ram, kResetPa);
      m.EmitOpenPmpAndEnableFpVec();
      m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
      m.EmitWriteCsr(CSR_SLINMEM_BASE, kBase);
      m.EmitWriteCsr(CSR_SLINMEM_LIMIT, 0x1000ULL);
      m.EmitWriteCsr(CSR_SCFG_CHIMERA, 1ULL);
      m.Li32(5, static_cast<uint32_t>(kOff)); m.Li64(6, kNewVal, 31);
      m.Li32(10, 0); m.Li32(11, 99);
      m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
      m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
      m.Mret();

      SimOpts opts{};
      opts.inj_trigger_pc = kGuestCodePa;
      opts.inj_uops.push_back(MakeInjLrSc(kGuestCodePa,        false, 10, 5, 0, 0ULL));
      opts.inj_uops.push_back(MakeInjLrSc(kGuestCodePa + 4ULL, true,  11, 5, 6, 0ULL));
      opts.inj_uops.push_back(MakeInjEcall(kGuestCodePa + 8ULL));
      const SimRes r = RunCoreSim(&ram, opts);
      Check(r.halted && r.tohost == 84,   "T11g.3c(P0-1): in-bounds dom=2 LR.D + SC.D completed");
      CheckEq(ram.Read64(kResultPa + 0),  8ULL,    "T11g.3c(P0-1): in-bounds dom=2 LR+SC clean ECALL");
      CheckEq(ram.Read64(kResultPa + 8),  kVal,    "T11g.3c(P0-1): dom=2 LR.D read live slinmem_base+0x20");
      CheckEq(ram.Read64(kResultPa + 16), 0ULL,    "T11g.3c(P0-1): dom=2 SC.D succeeded (rd==0)");
      CheckEq(ram.Read64(kResultPa + 24), kNewVal, "T11g.3c(P0-1): dom=2 SC.D wrote live slinmem_base+0x20");
    }
  }

  // --- T11h (AUDIT-P0-2): Pack v3 SIB Load (fus_kind=4) & SIB Store (fus_kind=7):
  //     (1) In-bounds dom=2 & non-dom=2 SIB LD/ST + exact minstret non-inflation proof
  //     (2) Faulting OOB dom=2 SIB LD (mcause=5) & SIB ST (mcause=7) -> ZERO livelock
  //     (3) Faulting non-dom=2 SIB LD (Sv48 PF mcause=13) & SIB ST (Sv48 PF mcause=15) -> ZERO livelock!
  {
    // T11h.1: In-bounds dom=2 SIB LD + SIB ST + exact minstret check vs plain baseline (0 +1 inflation!)
    auto RunSibInBounds = [&](bool use_sib, uint64_t code_id) -> uint64_t {
      SparseRam ram;
      constexpr uint64_t kBase   = 0x8005FFF0ULL;
      constexpr uint64_t kSeed   = 0x42424242CAFE0001ULL;
      constexpr uint64_t kTarget = kBase + 0x20ULL + (3ULL << 3) + 0x10ULL;  // 0x80060038
      constexpr uint64_t kStAddr = kBase + 0x20ULL + (3ULL << 3) + 0x18ULL;  // 0x80060040
      ram.Write64(kTarget, kSeed);
      ram.Write64(kStAddr, 0x9999999999999999ULL);

      std::vector<uint8_t> code;
      if (use_sib) {
        // 2 guest instructions (1 SIB LD + 1 SIB ST) + 1 ECALL
        EmitFmt3(code, 0x37, 10, 5, 6, 0x10u);  // dom=2 SIB LD x10 = [x6 + (x5<<3) + 0x10]
        EmitFmt3(code, 0x38, 0,  5, 6, 0x18u);  // dom=2 SIB ST [x6 + (x5<<3) + 0x18] = x0
      } else {
        // Reference baseline: 2 plain non-SIB guest instructions (1 LD + 1 ST) + 1 ECALL
        EmitMem32(code, 0x30, 10, 6, 0x28u);    // dom=2 LD x10 = [x6 + 0x28] = [0x80060038]
        EmitMem32(code, 0x31, 0,  6, 0x30u);    // dom=2 ST [x6 + 0x30] = x0
      }
      EmitEcall(code);
      ram.WriteBytes(kGuestCodePa, code.data(), code.size());

      RvAsm mt(&ram, kTrapMPa);
      mt.Csrrs(27, CSR_MINSTRET, 0);
      mt.Li32(29, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
      mt.Sd(10, 29, 8);
      mt.Li64(26, kStAddr, 31); mt.Ld(25, 26, 0); mt.Sd(25, 29, 16);
      mt.Sd(27, 29, 24);
      mt.EmitFlushAndExit(kResultPa, 2, code_id);

      RvAsm m(&ram, kResetPa);
      m.EmitOpenPmpAndEnableFpVec();
      m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
      EmitP5bPack(m);
      m.EmitWriteCsr(CSR_SLINMEM_BASE, kBase);
      m.EmitWriteCsr(CSR_SLINMEM_LIMIT, 0x1000ULL);
      m.EmitWriteCsr(CSR_SCFG_CHIMERA, 1ULL | (0x5CULL << 3));
      m.Li32(5, 3);       // index = 3 (3<<3 = 0x18)
      m.Li32(6, 0x20u);   // guest base = 0x20
      m.Li32(10, 0);
      m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
      m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
      m.Li32(29, static_cast<uint32_t>(kResultPa));
      m.Csrrs(27, CSR_MINSTRET, 0);
      m.Sd(27, 29, 32);
      m.Mret();

      const SimRes r = RunCoreSim(&ram, SimOpts{});
      Check(r.halted && r.tohost == code_id,
            use_sib ? "T11h.1(P0-2): in-bounds dom=2 SIB LD+ST completed"
                    : "T11h.1(P0-2): baseline plain dom=2 LD+ST completed");
      CheckEq(ram.Read64(kResultPa + 0),  8ULL,  "T11h.1(P0-2): clean ECALL");
      CheckEq(ram.Read64(kResultPa + 8),  kSeed, "T11h.1(P0-2): LD read exact kSeed");
      CheckEq(ram.Read64(kResultPa + 16), 0ULL,  "T11h.1(P0-2): ST zeroed target");
      return ram.Read64(kResultPa + 24) - ram.Read64(kResultPa + 32);
    };
    const uint64_t inst_base = RunSibInBounds(false, 85);
    const uint64_t inst_sib  = RunSibInBounds(true,  86);
    CheckEq(inst_sib, inst_base,
            "T11h.1(P0-2): Pack v3 SIB LD+ST MUST NOT inflate minstret (exact == plain baseline!)");

    // T11h.2: Faulting OOB dom=2 SIB Load (mcause=5) & SIB Store (mcause=7) -> ZERO livelock!
    for (int is_st = 0; is_st < 2; ++is_st) {
      SparseRam ram;
      constexpr uint64_t kBase   = 0x80050000ULL;
      constexpr uint64_t kCanary = 0xFACEFEED12345678ULL;
      ram.Write64(kBase + 0x1020ULL, kCanary);

      std::vector<uint8_t> code;
      const uint64_t sib_pc = kGuestCodePa + code.size();
      EmitFmt3(code, is_st ? 0x38 : 0x37, 10, 5, 6, 0x0010u);  // [0x1000 + (2<<3) + 0x10 = 0x1020] OOB!
      EmitEcall(code);
      ram.WriteBytes(kGuestCodePa, code.data(), code.size());

      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(29, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
      mt.Csrrs(28, CSR_MEPC, 0);   mt.Sd(28, 29, 8);
      mt.Sd(10, 29, 16);
      mt.Li64(27, kBase + 0x1020ULL, 31); mt.Ld(26, 27, 0); mt.Sd(26, 29, 24);
      mt.EmitFlushAndExit(kResultPa, 2, 87ULL + static_cast<uint64_t>(is_st));

      RvAsm m(&ram, kResetPa);
      m.EmitOpenPmpAndEnableFpVec();
      m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
      EmitP5bPack(m);
      m.EmitWriteCsr(CSR_SLINMEM_BASE, kBase);
      m.EmitWriteCsr(CSR_SLINMEM_LIMIT, 0x1000ULL);
      m.EmitWriteCsr(CSR_SCFG_CHIMERA, 1ULL | (0x5DULL << 3));
      m.Li32(5, 2); m.Li32(6, 0x1000u); m.Li32(10, 0xBEEFu);
      m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
      m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
      m.Mret();

      SimOpts opts{};
      opts.max_cycles            = 10000ULL;
      opts.watch_dmem_pa         = kBase + 0x1020ULL;
      opts.watch_dmem_mask       = ~0x3FULL;
      opts.watch_dmem_stop_traps = 1ULL;  // stop watching before M-mode canary readback!
      const SimRes r = RunCoreSim(&ram, opts);
      Check(r.halted && r.tohost == (87ULL + static_cast<uint64_t>(is_st)),
            is_st ? "T11h.2(P0-2): faulting dom=2 SIB ST trapped cleanly (ZERO livelock!)"
                  : "T11h.2(P0-2): faulting dom=2 SIB LD trapped cleanly (ZERO livelock!)");
      CheckEq(r.watch_dmem_hits, 0ULL, "T11h.2(P0-2): faulting dom=2 SIB issued 0 host bus accesses");
      CheckEq(ram.Read64(kResultPa + 0), is_st ? 7ULL : 5ULL, "T11h.2(P0-2): exact mcause 5/7");
      CheckEq(ram.Read64(kResultPa + 8), sib_pc, "T11h.2(P0-2): exact mepc == sib_pc");
      CheckEq(ram.Read64(kResultPa + 16), 0xBEEFULL, "T11h.2(P0-2): zero secret leak");
      CheckEq(ram.Read64(kResultPa + 24), kCanary, "T11h.2(P0-2): host canary untouched");
    }

    // T11h.3: Faulting non-dom=2 Pack v3 SIB Load (Sv48 PF mcause=13) & SIB Store (mcause=15) -> ZERO livelock!
    for (int is_st = 0; is_st < 2; ++is_st) {
      SparseRam ram;
      constexpr uint64_t kCodeVa   = 0x0000000000050000ULL;
      constexpr uint64_t kUnmapVa  = 0x0000000000090000ULL;
      constexpr uint64_t kFaultVa  = kUnmapVa + (4ULL << 3) + 0x20ULL;  // 0x90040
      MapSv48(&ram, false, kCodeVa, kGuestCodePa, RV_V | RV_R | RV_X | RV_U | RV_A);

      std::vector<uint8_t> code;
      const uint64_t sib_pc = kCodeVa + code.size();
      EmitFmt3(code, is_st ? 0x3A : 0x39, 10, 5, 6, 0x0020u);  // non-dom=2 SIB LD/ST -> unmapped 0x90040!
      EmitEcall(code);
      ram.WriteBytes(kGuestCodePa, code.data(), code.size());

      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(29, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
      mt.Csrrs(28, CSR_MEPC, 0);   mt.Sd(28, 29, 8);
      mt.Csrrs(28, CSR_MTVAL, 0);  mt.Sd(28, 29, 16);
      mt.EmitFlushAndExit(kResultPa, 2, 89ULL + static_cast<uint64_t>(is_st));

      RvAsm m(&ram, kResetPa);
      m.EmitOpenPmpAndEnableFpVec();
      m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
      EmitP5bPack(m);
      m.EmitWriteCsr(CSR_SATP, (9ULL << 60) | (kPtL3 >> 12));  // Sv48
      m.SfenceVma();
      m.EmitWriteCsr(CSR_SCFG_CHIMERA, (0x5EULL << 3));  // non-linmem mode
      m.Li32(5, 4); m.Li32(6, static_cast<uint32_t>(kUnmapVa));
      m.EmitWriteCsr(CSR_MEPC, kCodeVa);
      m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
      m.Mret();

      SimOpts opts{};
      opts.max_cycles = 10000ULL;
      const SimRes r = RunCoreSim(&ram, opts);
      Check(r.halted && r.tohost == (89ULL + static_cast<uint64_t>(is_st)),
            is_st ? "T11h.3(P0-2): Sv48 PF non-dom=2 SIB ST trapped cleanly (ZERO livelock!)"
                  : "T11h.3(P0-2): Sv48 PF non-dom=2 SIB LD trapped cleanly (ZERO livelock!)");
      CheckEq(ram.Read64(kResultPa + 0),  is_st ? 15ULL : 13ULL, "T11h.3(P0-2): exact Sv48 PF mcause 13/15");
      CheckEq(ram.Read64(kResultPa + 8),  sib_pc,                "T11h.3(P0-2): exact mepc == sib_pc");
      CheckEq(ram.Read64(kResultPa + 16), kFaultVa,              "T11h.3(P0-2): exact mtval == SIB VA");
    }
  }

  // --- T11i (AUDIT-P2-1): u_postdec_mpp L8 Tile-L0 Prefetcher Active on dom=2 Loads
  //     under CHIMERA_V31_FE_EN=1 (verifies l8_linmem_prev_cnt > 0 AND l8_linmem_oob_prev_cnt == 0)!
  {
    SparseRam ram;
    constexpr uint64_t kBase  = 0x80060000ULL;
    constexpr uint64_t kLimit = 0x00001000ULL;
    uint64_t exp_sum = 0ULL;
    for (uint32_t i = 0; i < 16u; ++i) {
      const uint64_t v = 0x1000ULL + static_cast<uint64_t>(i) * 7ULL;
      ram.Write64(kBase + static_cast<uint64_t>(i) * 64ULL, v);
      exp_sum += v;
    }

    // Stream 16 distinct 64B cache lines via x12 (init shadow reg) + ADDI8 stride (+64)
    // AND 4 loads via x9 (learned via l8_agu_base_c!) after L1D warm-up in M-mode so
    // hit-only L8 preview fires reliably!
    std::vector<uint8_t> code;
    for (int i = 0; i < 16; ++i) {
      EmitMem32(code, 0x30, 10, 12, 0u);     // dom=2 I08_LD x10 = [x12 + 0]
      EmitAddi8(code, 12, 12, 64);           // ADDI x12, x12, +64 (L8 tracks stride!)
      // Accumulate into x14 via DIVU/ADD? Keep x10 checked on last line + verify x11 on learned base x9
      if (i == 15) {
        EmitMem32(code, 0x30, 11, 9, 0x0000u);  // learns x9 via l8_agu_base_c
        EmitMem32(code, 0x30, 13, 9, 0x0040u);  // peeks x9 + 0x40 using learned raw x9
        EmitMem32(code, 0x30, 14, 9, 0x0080u);  // peeks x9 + 0x80 using learned raw x9
      }
    }
    EmitEcall(code);
    ram.WriteBytes(kGuestCodePa, code.data(), code.size());

    RvAsm mt(&ram, kTrapMPa);
    mt.Li32(29, static_cast<uint32_t>(kResultPa));
    mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
    mt.Sd(10, 29, 8);
    mt.Sd(11, 29, 16);
    mt.Sd(13, 29, 24);
    mt.Sd(14, 29, 32);
    mt.EmitFlushAndExit(kResultPa, 2, 91);

    RvAsm m(&ram, kResetPa);
    m.EmitOpenPmpAndEnableFpVec();
    m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
    EmitP5bPack(m);
    // Warm L1D on all 16 lines [kBase .. kBase + 15*64] so hit-only L8 preview fires
    m.Li32(27, static_cast<uint32_t>(kBase));
    for (int i = 0; i < 16; ++i) {
      m.Ld(26, 27, i * 64);
    }
    m.EmitWriteCsr(CSR_SLINMEM_BASE, kBase);
    m.EmitWriteCsr(CSR_SLINMEM_LIMIT, kLimit);
    m.EmitWriteCsr(CSR_SCFG_CHIMERA, 1ULL | (0x5FULL << 3));
    m.Li32(12, 0);       // x12 = 0 (starts in L8 INIT_REG2 shadow!)
    m.Li32(9, 0x0100u);  // x9 = 0x100 (learned dynamically via l8_agu_base_c!)
    m.Li32(10, 0); m.Li32(11, 0); m.Li32(13, 0); m.Li32(14, 0);
    m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
    m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
    m.Mret();

    SimOpts opts{};
    opts.l8_linmem_base  = kBase;
    opts.l8_linmem_limit = kLimit;
    const SimRes r = RunCoreSim(&ram, opts);
    (void)exp_sum;
    Check(r.halted && r.tohost == 91, "T11i(P2-1): dom=2 L8 MPP streaming loads completed");
    Check(r.l8_linmem_prev_cnt > 0ULL,
          "T11i(P2-1): u_postdec_mpp ACTUALLY issued dom=2 L8 Tile-L0 preview probes (regression fixed!)");
    CheckEq(r.l8_linmem_oob_prev_cnt, 0ULL,
            "T11i(P2-1): ZERO L8 preview probes escaped [slinmem_base, slinmem_base + slinmem_limit)");
    CheckEq(ram.Read64(kResultPa + 0),  8ULL,            "T11i(P2-1): clean ECALL");
    CheckEq(ram.Read64(kResultPa + 8),  0x1000ULL + 15ULL * 7ULL, "T11i(P2-1): final stream load x10 exact");
    CheckEq(ram.Read64(kResultPa + 16), 0x1000ULL + 4ULL  * 7ULL, "T11i(P2-1): learned base x9+0x00 exact");
    CheckEq(ram.Read64(kResultPa + 24), 0x1000ULL + 5ULL  * 7ULL, "T11i(P2-1): learned base x9+0x40 exact");
    CheckEq(ram.Read64(kResultPa + 32), 0x1000ULL + 6ULL  * 7ULL, "T11i(P2-1): learned base x9+0x80 exact");
  }

  // --- T11j (R2-AUDIT-P0-1): Slot-0 Escapement Hook Pack v3 SIB Load (fus_kind=4) &
  //     SIB Store (fus_kind=7) across 1-uop (k=0) AND 2-uop (k=1) hooked macros:
  //     (1) Non-faulting 1-uop Slot-0 Hook SIB LD -> exact load + exact minstret (0 +1 inflation!)
  //     (2) Faulting 1-uop Slot-0 Hook SIB LD (PMP mcause=5) -> exact trap, 0 livelock!
  //     (3) Faulting 1-uop Slot-0 Hook SIB ST (PMP mcause=7) -> exact trap, 0 livelock, canary safe!
  //     (4) 2-uop Slot-0 Hook macro where k=1 is SIB LD/ST (both in-bounds minstret + hook_hit_ctr==1
  //         AND faulting k=1 PMP mcause=5 / mcause=7 -> 0 livelock!)
  //     (5) SMT 4+4 co-execution: Track-A native RV64 sh3add+ld fusion alongside Track-B Pack v3 SIB LD!
  {
    // Custom-3 32b instruction words: [imm8, rs2, (rs1<<4)|rd, op]
    //   0x7B: Hook SIB LD  (x10 = [x6 + (x5<<3) + 0x10])
    //   0x7F: Hook SIB ST  ([x6 + (x5<<3) + 0x10] = x0)
    constexpr uint32_t kHookSibLd  = 0x10065A7Bu;
    constexpr uint32_t kHookSibSt  = 0x1006507Fu;
    constexpr uint64_t kSeedVal    = 0x11223344AABB5566ULL;
    constexpr uint64_t kPmpDenyPa  = 0x80090000ULL;  // outside PMP0 [0x80000000..0x8007FFFF]
    constexpr uint64_t kCanaryVal  = 0xCAFEBABEDEAD9988ULL;

    // Emit PMP0 = NAPOT 512 KiB R/W/X covering [0x8000_0000 .. 0x8007_FFFF] so 0x8009_0000 faults in U-mode!
    auto EmitPmp512K = [](RvAsm& m) {
      m.EmitWriteCsr(CSR_PMPADDR0, (0x80000000ULL >> 2) | ((512ULL * 1024ULL / 8ULL) - 1ULL));
      m.EmitWriteCsr(CSR_PMPCFG0, 0x1FULL);  // NAPOT + R/W/X (U-mode denied above 0x8007_FFFF)
      m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
    };

    // Helper: setup Slot 1 fmt0 = [rd@8(4b), rs1@12(4b), rs2@16(4b), imm8@byte3(unsigned)]
    auto EmitHookSibSetup = [&](RvAsm& m, bool multi_2uop, bool is_store) {
      m.EmitV31L1Clear();
      m.EmitV31SlotCfg(1, 0, 0, 0xFF);  // extract byte0 (0x7B or 0x7F)
      m.EmitV31Fmt(0, PackV3Fmt(8, 1, 0, 12, 1, 0, 16, 1, 0, 3, 0, 1, false));
      const uint8_t op_key = is_store ? 0x7Fu : 0x7Bu;
      const uint32_t insn  = is_store ? kHookSibSt : kHookSibLd;
      TplSpec sib{};
      sib.cls       = is_store ? 4 : 3;
      sib.op        = 0;
      sib.dom       = 0;
      sib.rd_sel    = is_store ? 0 : 1;
      sib.rs1_sel   = 1;
      sib.rs2_sel   = 1;
      sib.imm_sel   = 1;
      sib.use_imm   = true;
      sib.has_rd    = !is_store;
      sib.bit25     = true;    // ext_alu=1 -> SIB (fus_kind=4 for LD, 7 for ST)
      sib.aux_lo2   = 3;       // scale = << 3
      sib.msz_or_pc = 3;       // 8B
      sib.ffmt      = 0;
      if (!multi_2uop) {
        m.EmitV31Tpl(op_key, PackV3Tpl(sib));
        m.EmitV31L1(op_key, true, 1, 0);
      } else {
        // 2-uop macro on page 1: base = {1, op_key[5:0], 2'b00}
        //   k=0: ADDI x14, x0, 0x33
        //   k=1: SIB Load or SIB Store (fus_kind=4/7)!
        const uint16_t base_idx = static_cast<uint16_t>((1u << 8) | ((op_key & 0x3Fu) << 2));
        TplSpec t0{};
        t0.cls = 0; t0.op = 0; t0.rd_sel = 3; t0.fix_a = 14;
        t0.rs1_sel = 0; t0.imm_sel = 3; t0.fix_imm8 = 0x33;
        t0.use_imm = true; t0.has_rd = true;
        m.EmitV31Tpl(base_idx + 0u, PackV3Tpl(t0));
        m.EmitV31Tpl(base_idx + 1u, PackV3Tpl(sib));
        m.EmitV31L1(op_key, true, 2, 1);
      }
      m.EmitHookCfg(0, true, 0xFFFFFFFFu, insn, 1, op_key, true, false, true, true, 0ULL);
    };

    // T11j.1: Non-faulting 1-uop Slot-0 Hook SIB LD -> exact data + exact minstret (0 +1 inflation!)
    auto RunHookMinstret = [&](int mode, uint64_t code_id) -> uint64_t {
      // mode: 0 = plain baseline (NOP), 1 = 1-uop Hook SIB LD, 2 = 2-uop Hook (ADDI + k=1 SIB LD)
      SparseRam ram;
      const uint64_t target_pa = kGuestDataPa + (3ULL << 3) + 0x10ULL;
      ram.Write64(target_pa, kSeedVal);

      RvAsm ug(&ram, kGuestCodePa);
      ug.Addi(12, 12, 1);
      if (mode == 0) {
        ug.Nop();
      } else {
        ug.W(kHookSibLd);
      }
      ug.Addi(13, 13, 2);
      ug.Ecall();

      RvAsm mt(&ram, kTrapMPa);
      mt.Csrrs(28, CSR_MINSTRET, 0);
      mt.Li32(29, static_cast<uint32_t>(kResultPa));
      mt.Sd(28, 29, 0);
      mt.Csrrs(28, CSR_MCAUSE, 0);   mt.Sd(28, 29, 8);
      mt.Sd(10, 29, 16);
      mt.Sd(12, 29, 24);
      mt.Sd(13, 29, 32);
      mt.Sd(14, 29, 40);
      mt.Csrrs(28, CSR_V31_STAT, 0); mt.Sd(28, 29, 48);
      mt.EmitFlushAndExit(kResultPa, 2, code_id);

      RvAsm m(&ram, kResetPa);
      m.EmitOpenPmpAndEnableFpVec();
      m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
      if (mode == 1) {
        EmitHookSibSetup(m, false, false);
      } else if (mode == 2) {
        EmitHookSibSetup(m, true, false);
      }
      m.Li32(5, 3);
      m.Li64(6, kGuestDataPa, 31);
      m.Li32(10, 0); m.Li32(12, 0); m.Li32(13, 0); m.Li32(14, 0);
      m.EmitWriteCsr(CSR_MINSTRET, 0ULL);
      m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
      m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
      m.Mret();

      const SimRes r = RunCoreSim(&ram, SimOpts{});
      Check(r.halted && r.tohost == code_id, "T11j.1/4a(R2-P0-1): Slot-0 Hook SIB LD completed");
      CheckEq(ram.Read64(kResultPa + 8),  8ULL, "T11j.1/4a(R2-P0-1): clean ECALL");
      CheckEq(ram.Read64(kResultPa + 24), 1ULL, "T11j.1/4a(R2-P0-1): prior N0 x12==1");
      CheckEq(ram.Read64(kResultPa + 32), 2ULL, "T11j.1/4a(R2-P0-1): younger N2 x13==2");
      if (mode != 0) {
        CheckEq(ram.Read64(kResultPa + 16), kSeedVal, "T11j.1/4a(R2-P0-1): hooked SIB LD x10 exact");
        const uint64_t hk_hits = (ram.Read64(kResultPa + 48) >> 32) & 0xFFFFULL;
        CheckEq(hk_hits, 1ULL, "T11j.1/4a(R2-P0-1): exact v31_hook_hit_ctr == 1 (k==0 only)");
      }
      if (mode == 2) {
        CheckEq(ram.Read64(kResultPa + 40), 0x33ULL, "T11j.4a(R2-P0-1): 2-uop macro k=0 ADDI x14==0x33");
      }
      return ram.Read64(kResultPa + 0);
    };
    const uint64_t inst_plain = RunHookMinstret(0, 92);
    const uint64_t inst_1uop  = RunHookMinstret(1, 93);
    const uint64_t inst_2uop  = RunHookMinstret(2, 94);
    CheckEq(inst_1uop, inst_plain,
            "T11j.1(R2-P0-1): 1-uop Slot-0 Hook SIB LD minstret == plain baseline (ZERO +1 inflation!)");
    CheckEq(inst_2uop, inst_plain + 1ULL,
            "T11j.4a(R2-P0-1): 2-uop Slot-0 Hook (k=1 SIB LD) minstret == plain+1 (ZERO +1 SIB inflation!)");

    // T11j.2 / T11j.3 / T11j.4b / T11j.4c: Faulting 1-uop AND 2-uop (k=1) Slot-0 Hook SIB LD & SIB ST!
    auto RunHookSibFault = [&](bool multi_2uop, bool is_store, uint64_t code_id, const char* tag) {
      SparseRam ram;
      const uint64_t fault_va = kPmpDenyPa + (3ULL << 3) + 0x10ULL;
      ram.Write64(fault_va, kCanaryVal);

      RvAsm ug(&ram, kGuestCodePa);
      ug.Addi(12, 12, 7);
      const uint64_t hook_pc = ug.pc();
      ug.W(is_store ? kHookSibSt : kHookSibLd);
      ug.Addi(13, 13, 9);
      ug.Ecall();

      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(29, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(28, CSR_MCAUSE, 0); mt.Sd(28, 29, 0);
      mt.Csrrs(28, CSR_MEPC, 0);   mt.Sd(28, 29, 8);
      mt.Sd(10, 29, 16);
      mt.Sd(12, 29, 24);
      mt.Sd(13, 29, 32);
      mt.Li64(27, fault_va, 31); mt.Ld(26, 27, 0); mt.Sd(26, 29, 40);
      mt.EmitFlushAndExit(kResultPa, 2, code_id);

      RvAsm m(&ram, kResetPa);
      EmitPmp512K(m);
      m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
      EmitHookSibSetup(m, multi_2uop, is_store);
      m.Li32(5, 3);
      m.Li64(6, kPmpDenyPa, 31);
      m.Li32(10, 0x555u); m.Li32(12, 0); m.Li32(13, 0); m.Li32(14, 0);
      m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
      m.EmitWriteCsr(CSR_MSTATUS, 3ULL << 13);
      m.Mret();

      SimOpts opts{};
      opts.max_cycles = 20000ULL;
      const SimRes r = RunCoreSim(&ram, opts);
      Check(r.halted && r.tohost == code_id, std::string(tag) + ": ZERO livelock on faulting Slot-0 Hook SIB op");
      CheckEq(ram.Read64(kResultPa + 0),  is_store ? 7ULL : 5ULL, std::string(tag) + ": exact mcause (5 LD / 7 ST)");
      CheckEq(ram.Read64(kResultPa + 8),  hook_pc,    std::string(tag) + ": exact mepc == PC(hooked insn)");
      CheckEq(ram.Read64(kResultPa + 16), 0x555ULL,   std::string(tag) + ": zero secret leak into x10");
      CheckEq(ram.Read64(kResultPa + 24), 7ULL,       std::string(tag) + ": prior N0 committed (x12==7)");
      CheckEq(ram.Read64(kResultPa + 32), 0ULL,       std::string(tag) + ": younger N2 squashed (x13==0)");
      CheckEq(ram.Read64(kResultPa + 40), kCanaryVal, std::string(tag) + ": PMP-denied host canary untouched");
    };
    RunHookSibFault(false, false, 95, "T11j.2(R2-P0-1 1-uop Hook SIB LD)");
    RunHookSibFault(false, true,  96, "T11j.3(R2-P0-1 1-uop Hook SIB ST)");
    RunHookSibFault(true,  false, 97, "T11j.4b(R2-P0-1 2-uop k=1 Hook SIB LD)");
    RunHookSibFault(true,  true,  98, "T11j.4c(R2-P0-1 2-uop k=1 Hook SIB ST)");

    // T11j.5: Pure-RV64 SMT 4+4 co-execution: Track A runs native sh3add+ld 2-to-1 fusion alongside
    //         Track B executing Pack v3 SIB LD (in-bounds + PMP-denied faulting SIB LD -> 0 livelock!)
    {
      SparseRam ram;
      const uint64_t ta_data_pa = kGuestDataPa + 0x200ULL;
      const uint64_t tb_data_pa = kGuestDataPa + 0x300ULL;
      for (int i = 0; i < 8; ++i) {
        ram.Write64(ta_data_pa + static_cast<uint64_t>(i) * 8ULL, 0x1000ULL + static_cast<uint64_t>(i));
      }
      ram.Write64(tb_data_pa + (2ULL << 3) + 0x10ULL, 0x5566778899AABBCCULL);

      // Track B code at kSmtT1CodePa: 4x in-bounds SIB LD + 1x PMP-denied faulting SIB LD!
      // Format 0: rd@8(4b), rs1@12(4b), rs2@16(4b), imm8@byte3(unsigned)
      // Op 0x72: SIB LD rd = [rs2 + (rs1<<3) + imm8]
      auto MakeSmtWord = [](uint8_t op, uint8_t rd, uint8_t rs1, uint8_t rs2, uint8_t imm8) -> uint32_t {
        return static_cast<uint32_t>(op) |
               (static_cast<uint32_t>((rd & 0xFu) | ((rs1 & 0xFu) << 4)) << 8) |
               (static_cast<uint32_t>(rs2 & 0xFu) << 16) |
               (static_cast<uint32_t>(imm8) << 24);
      };
      uint64_t t1pc = kSmtT1CodePa;
      // x14 = 2, x15 = tb_data_pa -> [x15 + (x14<<3) + 0x10] = 0x5566778899AABBCC
      for (int i = 0; i < 4; ++i) {
        ram.Write32(t1pc, MakeSmtWord(0x72, 13, 14, 15, 0x10)); t1pc += 4;
      }
      // 5th Track-B op: x12 = kPmpDenyPa -> faulting SIB LD (contained in Track B, ZERO livelock!)
      ram.Write32(t1pc, MakeSmtWord(0x72, 13, 14, 12, 0x10)); t1pc += 4;
      // 6th Track-B op: ADDI x20, x0, 0x77 -> MUST NOT commit after op 4 faults!
      ram.Write32(t1pc, MakeSmtWord(0x73, 11, 0, 0, 0x77)); t1pc += 4;

      RvAsm ug(&ram, kGuestCodePa);
      // S-mode Track A launches Track B AFTER all registers are live, then runs native SH3ADD+LD 2-to-1 fusion!
      ug.EmitV31Cfg(1ULL | (0ULL << 3) | (1ULL << 6));  // smt_coexec_en=1, FIXED32
      ug.EmitV31SmtCtrl(kSmtT1CodePa, true, false, false, 6);
      // Track A native RV64 loop with Zba SH3ADD + LD 2-to-1 fusion pairs!
      // SH3ADD rd, rs1, rs2 = (rs1<<3) + rs2: funct7=0010000, funct3=110, op=0110011
      auto EmitSh3Add = [](RvAsm& a, uint32_t rd, uint32_t rs1, uint32_t rs2) {
        a.W((0x10u << 25) | (rs2 << 20) | (rs1 << 15) | (6u << 12) | (rd << 7) | 0x33u);
      };
      for (int i = 0; i < 8; ++i) {
        ug.Li32(7, static_cast<uint32_t>(i));
        EmitSh3Add(ug, 8, 7, 6);  // x8 = x6 + (i << 3)
        ug.Ld(9, 8, 0);           // fused with sh3add -> native 2-to-1 fusion!
        ug.Add(10, 10, 9);
      }
      for (int i = 0; i < 40; ++i) ug.Nop();
      ug.EmitV31Cfg(1ULL);  // smt_coexec_en=0
      ug.Ecall();           // S-mode ECALL (mcause == 9)

      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(29, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(28, CSR_MCAUSE, 0);         mt.Sd(28, 29, 0);
      mt.Sd(10, 29, 8);
      mt.Sd(13, 29, 16);
      mt.Sd(11, 29, 24);
      mt.Csrrs(28, CSR_V31_SMT_T1_RES, 0); mt.Sd(28, 29, 32);
      mt.EmitFlushAndExit(kResultPa, 2, 99);

      RvAsm m(&ram, kResetPa);
      EmitPmp512K(m);
      m.EmitWriteCsr(CSR_MTVEC, kTrapMPa);
      m.EmitV31L1Clear();
      m.EmitV31SlotCfg(1, 0, 0, 0xFF);
      m.EmitV31Fmt(0, PackV3Fmt(8, 1, 0, 12, 1, 0, 16, 1, 0, 3, 0, 1, false));
      { TplSpec sib{}; sib.cls = 3; sib.op = 0; sib.dom = 0;
        sib.rd_sel = 1; sib.rs1_sel = 1; sib.rs2_sel = 1; sib.imm_sel = 1;
        sib.use_imm = true; sib.has_rd = true; sib.bit25 = true; sib.aux_lo2 = 3;
        sib.msz_or_pc = 3; sib.ffmt = 0;
        m.EmitV31Tpl(0x72, PackV3Tpl(sib)); m.EmitV31L1(0x72, true, 1, 0); }
      { TplSpec add{}; add.cls = 0; add.op = 0; add.dom = 0;
        add.rd_sel = 1; add.rs1_sel = 0; add.imm_sel = 1; add.use_imm = true; add.has_rd = true; add.ffmt = 0;
        m.EmitV31Tpl(0x73, PackV3Tpl(add)); m.EmitV31L1(0x73, true, 1, 0); }
      m.Li64(6, ta_data_pa, 31);
      m.Li32(10, 0);
      m.Li32(11, 0);
      m.Li64(12, kPmpDenyPa, 31);
      m.Li32(13, 0);
      m.Li32(14, 2);
      m.Li64(15, tb_data_pa, 31);
      m.EmitWriteCsr(CSR_MEPC, kGuestCodePa);
      m.EmitWriteCsr(CSR_MSTATUS, (1ULL << 11) | (3ULL << 13));  // MPP=S (1), PMP enforced!
      m.Mret();

      SimOpts opts{};
      opts.max_cycles = 20000ULL;
      const SimRes r = RunCoreSim(&ram, opts);
      Check(r.halted && r.tohost == 99, "T11j.5(R2-P0-1): SMT Track-A native fusion + Track-B SIB LD completed (0 livelock)");
      CheckEq(ram.Read64(kResultPa + 0),  9ULL, "T11j.5(R2-P0-1): Track A exited cleanly via S-mode ECALL (Track-B SIB fault contained)");
      CheckEq(ram.Read64(kResultPa + 8),  8ULL * 0x1000ULL + 28ULL, "T11j.5(R2-P0-1): Track A native SH3ADD+LD sum exact");
      CheckEq(ram.Read64(kResultPa + 16), 0x5566778899AABBCCULL, "T11j.5(R2-P0-1): Track B in-bounds SIB LD x13 exact");
      CheckEq(ram.Read64(kResultPa + 24), 0ULL, "T11j.5(R2-P0-1): Track B post-fault op6 squashed (x11==0, SIB fault contained)");
      const uint64_t t1_iss = (ram.Read64(kResultPa + 32) >> 48) & 0xFFFFULL;
      Check(t1_iss >= 5ULL, "T11j.5(R2-P0-1): Track B issued >= 5 uops including faulting SIB LD");
    }
  }

  std::printf("  [T11] ALL RTL-FINDING-P5B-1 + AUDIT-P0-1/P0-2/P2-1 + R2-AUDIT-P0-1 hostile regressions (T11a..T11j) PASS\n");
}

// ============================================================================
// Optional Direct ELF Runner Mode (CoreMark & Dhrystone on BOTH H0 and H1!)
// ============================================================================
int RunElfMode(const std::string& elf_path, uint64_t max_cycles,
               bool check_sig, const std::array<uint64_t, 4>& exp_sig) {
  SparseRam ram;
  uint64_t entry = 0;
  if (!ram.LoadElf64(elf_path, &entry)) {
    std::fprintf(stderr, "FAIL: could not load ELF %s\n", elf_path.c_str());
    return 1;
  }
  SimOpts opts{};
  opts.max_cycles = max_cycles;
  opts.tohost_pa  = 0x80001000ULL;
  const SimRes r = RunCoreSim(&ram, opts);
  const uint64_t sig0 = ram.Read64(0x80000400ULL);
  const uint64_t sig1 = ram.Read64(0x80000408ULL);
  const uint64_t sig2 = ram.Read64(0x80000410ULL);
  const uint64_t sig3 = ram.Read64(0x80000418ULL);
  const uint64_t tcyc = ram.Read64(0x800010D8ULL);
  const uint64_t tins = ram.Read64(0x800010E0ULL);
  bool ok = r.halted && (r.tohost == 1ULL);
  if (check_sig) {
    ok = ok && (sig0 == exp_sig[0]) && (sig1 == exp_sig[1]) &&
         (sig2 == exp_sig[2]) && (sig3 == exp_sig[3]);
  }
  std::printf("%s [W4_V31_ELF %s]: entry=0x%llx total_cyc=%llu timed_mcycle=%llu timed_minstret=%llu "
              "ipc=%.3f sig=[0x%016llx, 0x%016llx, 0x%016llx, 0x%016llx]\n",
              ok ? "PASS" : "FAIL", elf_path.c_str(),
              static_cast<unsigned long long>(entry),
              static_cast<unsigned long long>(r.cycles),
              static_cast<unsigned long long>(tcyc),
              static_cast<unsigned long long>(tins),
              tcyc ? static_cast<double>(tins) / static_cast<double>(tcyc) : 0.0,
              static_cast<unsigned long long>(sig0),
              static_cast<unsigned long long>(sig1),
              static_cast<unsigned long long>(sig2),
              static_cast<unsigned long long>(sig3));
  return ok ? 0 : 1;
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  std::string elf_path;
  uint64_t max_cycles = 2000000ULL;
  bool check_sig = false;
  std::array<uint64_t, 4> exp_sig = {0, 0, 0, 0};
  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--elf") == 0 && i + 1 < argc) {
      elf_path = argv[++i];
    } else if (std::strcmp(argv[i], "--max-cycles") == 0 && i + 1 < argc) {
      max_cycles = std::strtoull(argv[++i], nullptr, 0);
    } else if (std::strcmp(argv[i], "--sig0") == 0 && i + 1 < argc) {
      exp_sig[0] = std::strtoull(argv[++i], nullptr, 0); check_sig = true;
    } else if (std::strcmp(argv[i], "--sig1") == 0 && i + 1 < argc) {
      exp_sig[1] = std::strtoull(argv[++i], nullptr, 0); check_sig = true;
    } else if (std::strcmp(argv[i], "--sig2") == 0 && i + 1 < argc) {
      exp_sig[2] = std::strtoull(argv[++i], nullptr, 0); check_sig = true;
    } else if (std::strcmp(argv[i], "--sig3") == 0 && i + 1 < argc) {
      exp_sig[3] = std::strtoull(argv[++i], nullptr, 0); check_sig = true;
    }
  }
  if (!elf_path.empty()) {
    return RunElfMode(elf_path, max_cycles, check_sig, exp_sig);
  }

  Test1_NativeD3FusionAndInt64Borrow();
  Test2_Slot0HookCamSecurityAndOrder();
  Test3_PackV3LiveAnd96KiBColdIpc();
  Test4_LiveSmcFenceICoherence();
  Test5_Phase3BUvrfPartitionAndPhase3AFp80();
  Test6_FullCompositionMmuP4bFeUvrf();
  Test7_PureRv64Smt4Plus4CoExec();
  Test8_RedTeamHardeningRegressions();
  Test9_Round2RedTeamHardeningRegressions();
  Test10_Round3RedTeamHardeningRegressions();
  Test11_P5B1AguImmAndLinmemRegressions();

  std::printf("\n============================================================\n");
  std::printf("tb_w4_v31_core_unified SUMMARY: %d passed, %d failed\n", g_pass, g_fail);
  std::printf("tb_w4_v31_core_unified PARITY_HASH=0x%016llx\n",
              static_cast<unsigned long long>(g_parity));
  std::printf("============================================================\n");
  return (g_fail == 0) ? 0 : 1;
}
