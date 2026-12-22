// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/w4_v31/tb_w4_v31_core_mmu_fp80.cpp -- W4 Chimera-Omni v3.1 Phase 1D + 3A-Core
// Live Full-Core Verification Testbench on canonical `Vw4_chimera_mpu_top`
// (`SKU=W4_STD_PROD`, verified on BOTH `H0` (`USE_ICS55_HARD_SRAM=0`) and
// `H1` (`USE_ICS55_HARD_SRAM=1`, real official ICsprout55 `.v` SRAM models)
// with bit-exact 0-byte `H0 == H1` parity!).
//
// Proves LIVE on fresh `Vw4_chimera_mpu_top`:
//   Test 1: Native RV64 Sv39 / Sv48 / Sv57 4K + 2M + 1G Superpages + L1/L2-STLB
//           - Exact 0 extra PTW walks across 4 distinct offsets inside 2M & 1G
//             superpages in Sv39, Sv48, and Sv57 (5-level high canonical VA!).
//           - Live 48-page (>32 L1-DTLB entries!) working-set L2-STLB proof:
//             Pass 1 fills L1-DTLB + 512-entry 4-way SRAM L2-STLB; Pass 2 re-reads
//             all 48 pages with EXACT 0 extra PTW walks on `dmem`!
//   Test 2: Live RVA23 Supm/Ssnpm/Smmpm Pointer Masking (PMLEN=7/16) +
//           M-mode Fetch Non-Masking + 0x6C2..0x6C4 Privilege Isolation Traps
//           - U-mode (`senvcfg.PMM=10/11`) & S-mode (`menvcfg.PMM=10/11`) tagged
//             loads/stores + invalid bit outside PMLEN -> Load Page Fault (13).
//           - M-mode fetch NEVER masked even with `mseccfg.PMM=11` & guest TBI=1.
//           - U-mode access to `0x6C2..0x6C4` -> Illegal Insn (`cause=2`);
//             V=1 VS-mode access to `0x6C2..0x6C4` -> Virtual Insn (`cause=22`).
//   Test 3: Live Multi-Radix Guest Walks (`0x6C2..0x6C4`) + V=1 `min_pg_sz(VS,G)`
//           - T3a: x86-64 PML5 (5-level high VA) + CR0.WP (1 faults, 0 writes)
//                  + PAT -> live `dmem_req_pbmt_o` (NC=1, IO=2).
//           - T3b: x86-32 PAE32 (4K + 2M superpage + >=4 GiB non-canonical fault).
//           - T3c: ARMv8 16K granule + TTBR0/TTBR1 split + 8-bit TBI + MAIR->PBMT.
//           - T3d: LoongArch64 PWCL/PWCH 3-level walk + MAT->PBMT.
//           - T3e: V=1 two-stage `min_pg_sz(VS, G)` clamping: 2M VS over 4K G
//                  succeeds at +0 and faults (`mcause=21`, exact `mtval2`) at +4K!
//   Test 4: Live Svadu CAS Atomicity under BOTH PA-matched AND Broadcast
//           `snoop_inv_all_i=1` (`cache_en=1`) through unified `u_mmu_v31`
//           - V=0 DTLB (PA-matched & broadcast), V=0 ITLB (broadcast), and
//             V=1 G-walk (broadcast): 0 peer PTE clobbers, clean restart.
//   Test 5: Live `PIPE_MUL_4S=1` + `FP80_EN=1` (`PIPE_FMA_DEEP=1`) Core Sanity
//           - Back-to-back dependent & independent MUL/MULH/MULHSU/MULHU/MULW/
//             MAC/DIV/DIVU/REM/REMU/DIVW/REMW + edge cases (`INT64_MIN/-1`, `/0`).
//           - Back-to-back FP64/FP32/FP16 (`fadd`/`fmul`/`fmadd`/`fdiv`/`fsqrt`/
//             `fcvt.s.h`/`fcvt.h.s`/`fcvt.d.h`/`fcvt.h.d`) exact IEEE-754 bits
//             and `fflags`.
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

#include "Vw4_chimera_mpu_top.h"

double sc_time_stamp() { return 0.0; }

namespace {

int g_pass = 0;
int g_fail = 0;
uint64_t g_parity = 14695981039346656037ULL;
uint64_t g_total_cycles = 0;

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
// CSRs & Physical Memory Map
// ============================================================================
constexpr uint16_t CSR_FFLAGS         = 0x001;
constexpr uint16_t CSR_FCSR           = 0x003;
constexpr uint16_t CSR_SSP            = 0x011;
constexpr uint16_t CSR_SENVCFG        = 0x10A;
constexpr uint16_t CSR_SATP           = 0x180;
constexpr uint16_t CSR_VSATP          = 0x280;
constexpr uint16_t CSR_MSTATUS        = 0x300;
constexpr uint16_t CSR_MTVEC          = 0x305;
constexpr uint16_t CSR_MENVCFG        = 0x30A;
constexpr uint16_t CSR_MSCRATCH       = 0x340;
constexpr uint16_t CSR_MEPC           = 0x341;
constexpr uint16_t CSR_MCAUSE         = 0x342;
constexpr uint16_t CSR_MTVAL          = 0x343;
constexpr uint16_t CSR_MTVAL2         = 0x34B;
constexpr uint16_t CSR_PMPCFG0        = 0x3A0;
constexpr uint16_t CSR_PMPADDR0       = 0x3B0;
constexpr uint16_t CSR_PMPADDR1       = 0x3B1;
constexpr uint16_t CSR_PMPADDR2       = 0x3B2;
constexpr uint16_t CSR_PMPADDR3       = 0x3B3;
constexpr uint16_t CSR_HENVCFG        = 0x60A;
constexpr uint16_t CSR_HGATP          = 0x680;
constexpr uint16_t CSR_HPTW_CFG       = 0x6C2;
constexpr uint16_t CSR_HPTW_TTBR1     = 0x6C3;
constexpr uint16_t CSR_HPTW_LA_PWC    = 0x6C4;
constexpr uint16_t CSR_MSECCFG        = 0x747;

constexpr uint64_t kResetPa   = 0x80000000ULL;
constexpr uint64_t kTrapMPa   = 0x80004000ULL;
constexpr uint64_t kCodePa    = 0x80008000ULL;
constexpr uint64_t kResultPa  = 0x80010000ULL;
constexpr uint64_t kTohostPa  = 0x80018000ULL;
constexpr uint64_t kDataPa    = 0x80020000ULL;

// Page-table region [0x80100000, 0x80200000) monitored for exact PTW walk counting
constexpr uint64_t kPtBasePa  = 0x80100000ULL;
constexpr uint64_t kPtEndPa   = 0x80200000ULL;

// RISC-V PTE flags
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

// x86 PTE flags
constexpr uint64_t X86_P      = 1ULL << 0;
constexpr uint64_t X86_RW     = 1ULL << 1;
constexpr uint64_t X86_US     = 1ULL << 2;
constexpr uint64_t X86_PWT    = 1ULL << 3;
constexpr uint64_t X86_PCD    = 1ULL << 4;
constexpr uint64_t X86_A      = 1ULL << 5;
constexpr uint64_t X86_D      = 1ULL << 6;
constexpr uint64_t X86_PS     = 1ULL << 7;
constexpr uint64_t MakeX86Entry(uint64_t pa, uint64_t flags) {
  return (pa & 0x000FFFFFFFFFF000ULL) | flags;
}

// ARMv8 VMSA descriptor helpers
constexpr uint64_t ARM_TBL_PAGE = 3ULL << 0;
constexpr uint64_t ARM_BLOCK    = 1ULL << 0;
constexpr uint64_t ARM_AP_SRW   = 0ULL << 6;
constexpr uint64_t ARM_AP_USRW  = 1ULL << 6;
constexpr uint64_t ARM_AF       = 1ULL << 10;
constexpr uint64_t ARM_NG       = 1ULL << 11;
constexpr uint64_t MakeArmTable(uint64_t pa) {
  return (pa & 0x0000FFFFFFFFF000ULL) | ARM_TBL_PAGE;
}
constexpr uint64_t MakeArmLeaf(uint64_t pa, bool is_block, uint64_t ap,
                               uint64_t attr_indx = 0, uint64_t extra = ARM_AF | ARM_NG) {
  return (pa & 0x0000FFFFFFFFF000ULL) | (is_block ? ARM_BLOCK : ARM_TBL_PAGE) |
         ((attr_indx & 0x7ULL) << 2) | ap | extra;
}

// LoongArch64 PTE helpers
constexpr uint64_t LA_V      = 1ULL << 0;
constexpr uint64_t LA_D      = 1ULL << 1;
constexpr uint64_t LA_PLV3   = 3ULL << 2;
constexpr uint64_t LA_MAT_IO = 0ULL << 4;
constexpr uint64_t LA_MAT_CC = 1ULL << 4;
constexpr uint64_t LA_MAT_NC = 2ULL << 4;
constexpr uint64_t LA_P      = 1ULL << 7;
constexpr uint64_t LA_W      = 1ULL << 8;
constexpr uint64_t MakeLaDir(uint64_t pa) { return pa & 0x0000FFFFFFFFF000ULL; }
constexpr uint64_t MakeLaLeaf(uint64_t pa, uint64_t flags) {
  return (pa & 0x0000FFFFFFFFF000ULL) | flags;
}
constexpr uint32_t MakePwcl(uint32_t pt_b, uint32_t pt_w,
                            uint32_t d1_b, uint32_t d1_w,
                            uint32_t d2_b, uint32_t d2_w,
                            uint32_t pte_w = 0) {
  return (pt_b & 0x1Fu) | ((pt_w & 0x1Fu) << 5) |
         ((d1_b & 0x1Fu) << 10) | ((d1_w & 0x1Fu) << 15) |
         ((d2_b & 0x1Fu) << 20) | ((d2_w & 0x1Fu) << 25) |
         ((pte_w & 0x3u) << 30);
}
constexpr uint16_t MakeAttrLut(uint8_t a0, uint8_t a1, uint8_t a2, uint8_t a3,
                               uint8_t a4, uint8_t a5, uint8_t a6, uint8_t a7) {
  return static_cast<uint16_t>((a0 & 3u) | ((a1 & 3u) << 2) | ((a2 & 3u) << 4) |
                               ((a3 & 3u) << 6) | ((a4 & 3u) << 8) | ((a5 & 3u) << 10) |
                               ((a6 & 3u) << 12) | ((a7 & 3u) << 14));
}

// CSR_HPTW_CFG (0x6C2) builder matching rtl/core/backend/mosaic_csr.sv
constexpr uint64_t MakeHptwCfg(uint8_t fmt_ext, bool cr0_wp_dis = false,
                               uint8_t arm_gran = 0, bool arm_ttbr1_en = false,
                               bool attr_lut_en = false, uint8_t guest_pmm = 0,
                               bool tval_preserve = false,
                               uint8_t arm_t0sz = 0, uint8_t arm_t1sz = 0,
                               uint16_t attr_lut = 0) {
  return (static_cast<uint64_t>(fmt_ext & 7u)) |
         (cr0_wp_dis ? (1ULL << 3) : 0ULL) |
         (static_cast<uint64_t>(arm_gran & 3u) << 4) |
         (arm_ttbr1_en ? (1ULL << 6) : 0ULL) |
         (attr_lut_en ? (1ULL << 7) : 0ULL) |
         (static_cast<uint64_t>(guest_pmm & 3u) << 8) |
         (tval_preserve ? (1ULL << 10) : 0ULL) |
         (static_cast<uint64_t>(arm_t0sz & 0x3Fu) << 11) |
         (static_cast<uint64_t>(arm_t1sz & 0x3Fu) << 17) |
         (static_cast<uint64_t>(attr_lut) << 24);
}

// ============================================================================
// Sparse Backing RAM + Minimal RV64IMAFD + Zfhmin Assembler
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
 private:
  std::unordered_map<uint64_t, uint64_t> mem_;
};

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
  void Addi(uint32_t rd, uint32_t rs1, int32_t imm)  { W(I(imm, rs1, 0, rd, 0x13)); }
  void Slli(uint32_t rd, uint32_t rs1, uint32_t sh)  { W(I(static_cast<int32_t>(sh & 63u), rs1, 1, rd, 0x13)); }
  void Srli(uint32_t rd, uint32_t rs1, uint32_t sh)  { W(I(static_cast<int32_t>(sh & 63u), rs1, 5, rd, 0x13)); }
  void Lui(uint32_t rd, uint32_t imm20)              { W(U(imm20, rd, 0x37)); }
  void Ld(uint32_t rd, uint32_t rs1, int32_t imm)    { W(I(imm, rs1, 3, rd, 0x03)); }
  void Sd(uint32_t rs2, uint32_t rs1, int32_t imm)   { W(S(imm, rs2, rs1, 3, 0x23)); }
  void Beq(uint32_t rs1, uint32_t rs2, int32_t off)  { W(B(off, rs2, rs1, 0)); }
  void Bne(uint32_t rs1, uint32_t rs2, int32_t off)  { W(B(off, rs2, rs1, 1)); }
  void Bltu(uint32_t rs1, uint32_t rs2, int32_t off) { W(B(off, rs2, rs1, 6)); }
  void Jal(uint32_t rd, int32_t off)                 { W(J(off, rd)); }
  void Jalr(uint32_t rd, uint32_t rs1, int32_t imm)  { W(I(imm, rs1, 0, rd, 0x67)); }
  void Csrrw(uint32_t rd, uint32_t csr, uint32_t rs) { W(I(static_cast<int32_t>(csr), rs, 1, rd, 0x73)); }
  void Csrrs(uint32_t rd, uint32_t csr, uint32_t rs) { W(I(static_cast<int32_t>(csr), rs, 2, rd, 0x73)); }
  void Ecall()       { W(0x00000073u); }
  void Mret()        { W(0x30200073u); }
  void Wfi()         { W(0x10500073u); }
  void Fence()       { W(0x0FF0000Fu); }
  void CboFlush(uint32_t rs1) { W(I(0x002, rs1, 2, 0, 0x0F)); }
  void SfenceVma(uint32_t rs1 = 0, uint32_t rs2 = 0)  { W(R(0x09, rs2, rs1, 0, 0, 0x73)); }
  void HfenceVvma(uint32_t rs1 = 0, uint32_t rs2 = 0) { W(R(0x11, rs2, rs1, 0, 0, 0x73)); }
  void HfenceGvma(uint32_t rs1 = 0, uint32_t rs2 = 0) { W(R(0x31, rs2, rs1, 0, 0, 0x73)); }
  void LrD(uint32_t rd, uint32_t rs1)                 { W(R(0x02 << 2, 0, rs1, 3, rd, 0x2F)); }
  void ScD(uint32_t rd, uint32_t rs2, uint32_t rs1)   { W(R(0x03 << 2, rs2, rs1, 3, rd, 0x2F)); }
  void Sspush(uint32_t rs2)                           { W(R(0x67, rs2, 0, 4, 0, 0x73)); }
  void Sspopchk(uint32_t rs1)                         { W(I(0xCDC, rs1, 4, 0, 0x73)); }
  void Nop()         { Addi(0, 0, 0); }

  // RV64M (PIPE_MUL_4S=1)
  void Mul(uint32_t rd, uint32_t rs1, uint32_t rs2)    { W(R(0x01, rs2, rs1, 0, rd, 0x33)); }
  void Mulh(uint32_t rd, uint32_t rs1, uint32_t rs2)   { W(R(0x01, rs2, rs1, 1, rd, 0x33)); }
  void Mulhsu(uint32_t rd, uint32_t rs1, uint32_t rs2) { W(R(0x01, rs2, rs1, 2, rd, 0x33)); }
  void Mulhu(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x01, rs2, rs1, 3, rd, 0x33)); }
  void Div(uint32_t rd, uint32_t rs1, uint32_t rs2)    { W(R(0x01, rs2, rs1, 4, rd, 0x33)); }
  void Divu(uint32_t rd, uint32_t rs1, uint32_t rs2)   { W(R(0x01, rs2, rs1, 5, rd, 0x33)); }
  void Rem(uint32_t rd, uint32_t rs1, uint32_t rs2)    { W(R(0x01, rs2, rs1, 6, rd, 0x33)); }
  void Remu(uint32_t rd, uint32_t rs1, uint32_t rs2)   { W(R(0x01, rs2, rs1, 7, rd, 0x33)); }
  void Mulw(uint32_t rd, uint32_t rs1, uint32_t rs2)   { W(R(0x01, rs2, rs1, 0, rd, 0x3B)); }
  void Divw(uint32_t rd, uint32_t rs1, uint32_t rs2)   { W(R(0x01, rs2, rs1, 4, rd, 0x3B)); }
  void Remw(uint32_t rd, uint32_t rs1, uint32_t rs2)   { W(R(0x01, rs2, rs1, 6, rd, 0x3B)); }

  // RV64FD + Zfhmin (FP80_EN=1, PIPE_FMA_DEEP=1)
  void FaddS(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x00, rs2, rs1, 0, rd, 0x53)); }
  void FaddD(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x01, rs2, rs1, 0, rd, 0x53)); }
  void FmulS(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x08, rs2, rs1, 0, rd, 0x53)); }
  void FmulD(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x09, rs2, rs1, 0, rd, 0x53)); }
  void FdivS(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x0C, rs2, rs1, 0, rd, 0x53)); }
  void FdivD(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x0D, rs2, rs1, 0, rd, 0x53)); }
  void FsqrtS(uint32_t rd, uint32_t rs1)               { W(R(0x2C, 0,   rs1, 0, rd, 0x53)); }
  void FsqrtD(uint32_t rd, uint32_t rs1)               { W(R(0x2D, 0,   rs1, 0, rd, 0x53)); }
  void FmaddS(uint32_t rd, uint32_t rs1, uint32_t rs2, uint32_t rs3) {
    W((rs3 << 27) | (0u << 25) | (rs2 << 20) | (rs1 << 15) | (0u << 12) | (rd << 7) | 0x43u);
  }
  void FmaddD(uint32_t rd, uint32_t rs1, uint32_t rs2, uint32_t rs3) {
    W((rs3 << 27) | (1u << 25) | (rs2 << 20) | (rs1 << 15) | (0u << 12) | (rd << 7) | 0x43u);
  }
  void FcvtSH(uint32_t rd, uint32_t rs1) { W(R(0x20, 2, rs1, 0, rd, 0x53)); }
  void FcvtHS(uint32_t rd, uint32_t rs1) { W(R(0x22, 0, rs1, 0, rd, 0x53)); }
  void FcvtDH(uint32_t rd, uint32_t rs1) { W(R(0x21, 2, rs1, 0, rd, 0x53)); }
  void FcvtHD(uint32_t rd, uint32_t rs1) { W(R(0x22, 1, rs1, 0, rd, 0x53)); }
  void FmvXW(uint32_t rd, uint32_t rs1)  { W(R(0x70, 0, rs1, 0, rd, 0x53)); }
  void FmvWX(uint32_t rd, uint32_t rs1)  { W(R(0x78, 0, rs1, 0, rd, 0x53)); }
  void FmvXD(uint32_t rd, uint32_t rs1)  { W(R(0x71, 0, rs1, 0, rd, 0x53)); }
  void FmvDX(uint32_t rd, uint32_t rs1)  { W(R(0x79, 0, rs1, 0, rd, 0x53)); }
  void FmvXH(uint32_t rd, uint32_t rs1)  { W(R(0x72, 0, rs1, 0, rd, 0x53)); }
  void FmvHX(uint32_t rd, uint32_t rs1)  { W(R(0x7A, 0, rs1, 0, rd, 0x53)); }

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

  void EmitPmpAllowAll() {
    Li64(1, 0x3FFFFFFFFFFFFFULL);
    Csrrw(0, CSR_PMPADDR0, 1);
    Addi(1, 0, 0x1F); // NAPOT + R|W|X across full physical address space
    Csrrw(0, CSR_PMPCFG0, 1);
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

// Emit an M-mode trap handler at kTrapMPa that logs up to 16 traps into
// kResultPa + 0x400 (slot i: [cause, epc, tval, tval2]), skips the trapping
// 4-byte instruction (or halts via tohost on ECALL from S/U/VS if stop_on_ecall).
void EmitTrapHandler(SparseRam* ram, uint64_t log_pa, bool stop_on_ecall = true,
                     uint64_t ecall_resume_pa = 0) {
  RvAsm t(ram, kTrapMPa);
  // x30 = log_pa, x31 = count = [log_pa + 0]
  t.Li32(30, static_cast<uint32_t>(log_pa));
  t.Ld(31, 30, 0);
  t.Csrrs(28, CSR_MCAUSE, 0);
  uint64_t br_ecall[4] = {};
  if (stop_on_ecall) {
    // causes 8 (U-ecall), 9 (S-ecall), 10 (VS-ecall), 11 (M-ecall)
    for (int i = 0; i < 4; ++i) {
      t.Addi(29, 0, 8 + i);
      br_ecall[i] = t.pc();
      t.Beq(28, 29, 0);
    }
  }
  // slot addr = log_pa + 64 + count * 32
  t.Slli(29, 31, 5);
  t.Add(29, 29, 30);
  t.Addi(29, 29, 64);
  t.Sd(28, 29, 0);
  t.Csrrs(28, CSR_MEPC, 0);
  t.Sd(28, 29, 8);
  t.Csrrs(27, CSR_MTVAL, 0);
  t.Sd(27, 29, 16);
  t.Csrrs(27, CSR_MTVAL2, 0);
  t.Sd(27, 29, 24);
  t.Addi(31, 31, 1);
  t.Sd(31, 30, 0);
  // Skip 4-byte faulting insn and mret
  t.Addi(28, 28, 4);
  t.Csrrw(0, CSR_MEPC, 28);
  t.Mret();
  // ecall_done:
  const uint64_t ecall_lbl = t.pc();
  if (stop_on_ecall) {
    for (int i = 0; i < 4; ++i) {
      t.Patch(br_ecall[i], RvAsm::B(static_cast<int32_t>(ecall_lbl - br_ecall[i]), 29, 28, 0));
    }
  }
  if (ecall_resume_pa != 0ULL) {
    // Jump directly to M-mode continuation
    t.Li32(28, static_cast<uint32_t>(ecall_resume_pa));
    t.Csrrw(0, CSR_MEPC, 28);
    // Force MPP=M(3), MPV=0
    t.Li64(29, (3ULL << 11) | (1ULL << 13), 27); // MPP=M, FS=Initial
    t.Csrrw(0, CSR_MSTATUS, 29);
    t.Mret();
  } else {
    t.EmitFlushAndExit(kResultPa, 32, 1);
  }
}

struct SimOpts {
  uint64_t max_cycles           = 120000ULL;
  uint64_t watch_pte_pa_a       = 0ULL;
  uint64_t watch_pte_pa_b       = 0ULL;
  uint64_t phase_marker_pa      = 0ULL; // write to this PA snapshots ptw_reads
  uint64_t pbmt_watch_pa_a      = 0ULL;
  uint64_t pbmt_watch_pa_b      = 0ULL;
  bool     snoop_on_v0_upd      = false;
  bool     snoop_between_v1_cas = false;
  bool     snoop_use_all        = false;
  uint64_t snoop_target_pte_pa  = 0ULL;
  uint64_t snoop_peer_pte_val   = 0ULL;
  uint64_t watch_denied_pa_lo   = 0ULL;
  uint64_t watch_denied_pa_hi   = 0ULL;
};

struct SimRes {
  bool     halted             = false;
  uint64_t cycles             = 0;
  uint64_t tohost             = 0;
  uint64_t trap_cnt           = 0;
  uint64_t pt_reads_total     = 0;
  uint64_t pt_reads_at_mark   = 0;
  uint64_t watch_pte_a_reads  = 0;
  uint64_t watch_pte_b_reads  = 0;
  uint8_t  pbmt_seen_a        = 0xFFu;
  uint8_t  pbmt_seen_b        = 0xFFu;
  uint64_t cas_reads          = 0;
  uint64_t cas_writes         = 0;
  bool     snoop_injected     = false;
  bool     cas_clobbered_peer = false;
  uint64_t denied_bus_reads   = 0;
};

SimRes RunCoreSim(SparseRam* ram, const SimOpts& opts) {
  auto ctx = std::make_unique<VerilatedContext>();
  auto dut = std::make_unique<Vw4_chimera_mpu_top>(ctx.get());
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
  dut->l2uoc_mem_req_ready_i = 1;
  dut->l2uoc_mem_rsp_valid_i = 0;
  for (int i = 0; i < 6; ++i) RawTick();
  dut->rst_ni = 1;
  for (int i = 0; i < 16 && dut->rst_sync_o != 0; ++i) RawTick();

  struct ImBeat { uint64_t rdata; uint8_t id, ep, len; uint64_t rdy; };
  struct DmBeat { uint64_t rdata; uint64_t rdy; bool is_cas_rd; uint64_t pa; };
  std::deque<ImBeat> im_q;
  std::deque<DmBeat> dm_q;
  SimRes res{};
  int drain = 0;
  bool seen_cas_rd_target = false;
  int stall_dmem_cyc = 0;
  int snoop_pulse_cyc = 0;

  for (uint64_t cyc = 0; cyc < opts.max_cycles; ++cyc) {
    dut->clk_i = 0;
    dut->imem_req_ready_i = (im_q.size() < 4u) ? 1 : 0;
    dut->dmem_req_ready_i = (stall_dmem_cyc > 0) ? 0 : ((dm_q.size() < 4u) ? 1 : 0);
    if (snoop_pulse_cyc > 0) {
      dut->snoop_inv_valid_i = 1;
      dut->snoop_inv_all_i   = opts.snoop_use_all ? 1 : 0;
      dut->snoop_inv_pa_i    = opts.snoop_use_all ? 0ULL : (opts.snoop_target_pte_pa & ~63ULL);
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

    const bool im_req    = dut->imem_req_valid_o && dut->imem_req_ready_i;
    const uint64_t im_a  = dut->imem_req_addr_o;
    const uint8_t im_sz  = dut->imem_req_size_o;
    const uint8_t im_id  = dut->imem_req_id_o;
    const uint8_t im_ep  = dut->imem_req_epoch_o;
    const bool im_rsp    = dut->imem_rsp_valid_i && dut->imem_rsp_ready_o;

    const bool dm_req    = dut->dmem_req_valid_o && dut->dmem_req_ready_i;
    const bool dm_we     = dut->dmem_req_we_o != 0;
    const bool dm_amo    = dut->dmem_req_amo_o != 0;
    const uint8_t dm_aop = dut->dmem_req_amo_op_o;
    const uint64_t dm_a  = dut->dmem_req_addr_o;
    const uint64_t dm_w  = dut->dmem_req_wdata_o;
    const uint8_t dm_s   = dut->dmem_req_wstrb_o;
    const uint8_t dm_p   = dut->dmem_req_pbmt_o;
    const bool dm_rsp    = dut->dmem_rsp_valid_i && dut->dmem_rsp_ready_o;
    const bool dm_rsp_was_cas_rd = dm_rsp && dm_q.front().is_cas_rd &&
                                   ((dm_q.front().pa & ~7ULL) == (opts.snoop_target_pte_pa & ~7ULL));
    const bool trap_now  = dut->trap_valid_o != 0;

    dut->clk_i = 1;
    dut->eval();

    if (snoop_pulse_cyc > 0) --snoop_pulse_cyc;
    if (stall_dmem_cyc > 0)  --stall_dmem_cyc;
    if (trap_now) ++res.trap_cnt;

    if (opts.snoop_on_v0_upd && !res.snoop_injected && dm_rsp_was_cas_rd) {
      ram->Write64(opts.snoop_target_pte_pa, opts.snoop_peer_pte_val);
      snoop_pulse_cyc    = 2;
      stall_dmem_cyc     = 2;
      res.snoop_injected = true;
    }

    if (im_rsp) im_q.pop_front();
    if (im_req) {
      ImBeat b{};
      if (im_sz >= 3u) {
        b.rdata = ram->Read64(im_a & ~7ULL);
        b.len   = 4;
      } else {
        const uint32_t w = ram->Read32(im_a);
        b.rdata = w;
        b.len   = ((w & 3u) == 3u) ? 4 : 2;
      }
      b.id = im_id; b.ep = im_ep; b.rdy = cyc + 1ULL;
      im_q.push_back(b);
    }

    if (dm_rsp) dm_q.pop_front();
    if (dm_req) {
      if (!dm_we && opts.watch_denied_pa_hi > opts.watch_denied_pa_lo &&
          dm_a >= opts.watch_denied_pa_lo && dm_a < opts.watch_denied_pa_hi) {
        ++res.denied_bus_reads;
      }
      if (!dm_we && dm_a >= kPtBasePa && dm_a < kPtEndPa) {
        ++res.pt_reads_total;
      }
      if (!dm_we && opts.watch_pte_pa_a != 0ULL && (dm_a & ~7ULL) == (opts.watch_pte_pa_a & ~7ULL)) {
        ++res.watch_pte_a_reads;
      }
      if (!dm_we && opts.watch_pte_pa_b != 0ULL && (dm_a & ~7ULL) == (opts.watch_pte_pa_b & ~7ULL)) {
        ++res.watch_pte_b_reads;
      }
      if (opts.pbmt_watch_pa_a != 0ULL && (dm_a & ~63ULL) == (opts.pbmt_watch_pa_a & ~63ULL)) {
        res.pbmt_seen_a = dm_p;
      }
      if (opts.pbmt_watch_pa_b != 0ULL && (dm_a & ~63ULL) == (opts.pbmt_watch_pa_b & ~63ULL)) {
        res.pbmt_seen_b = dm_p;
      }
      if (opts.phase_marker_pa != 0ULL && dm_we && (dm_a & ~7ULL) == (opts.phase_marker_pa & ~7ULL)) {
        res.pt_reads_at_mark = res.pt_reads_total;
      }
      if (opts.snoop_between_v1_cas && seen_cas_rd_target && !res.snoop_injected && !dm_amo && !dm_we) {
        ram->Write64(opts.snoop_target_pte_pa, opts.snoop_peer_pte_val);
        snoop_pulse_cyc    = 2;
        res.snoop_injected = true;
      }

      DmBeat b{};
      b.pa        = dm_a;
      b.is_cas_rd = false;
      if (dm_amo && dm_aop == 9u) {
        if (!dm_we) {
          ++res.cas_reads;
          b.is_cas_rd = true;
          if ((dm_a & ~7ULL) == (opts.snoop_target_pte_pa & ~7ULL)) seen_cas_rd_target = true;
          b.rdata = ram->Read64(dm_a & ~7ULL);
        } else {
          ++res.cas_writes;
          if ((dm_a & ~7ULL) == (opts.snoop_target_pte_pa & ~7ULL) && res.snoop_injected) {
            res.cas_clobbered_peer = true;
          }
          ram->Write64(dm_a, dm_w, dm_s);
          b.rdata = 0ULL;
        }
      } else if (dm_we) {
        ram->Write64(dm_a, dm_w, dm_s);
        b.rdata = 0ULL;
        if ((dm_a & ~7ULL) == kTohostPa && dm_w != 0ULL && drain == 0) {
          res.tohost = dm_w;
          drain = 16;
        }
      } else {
        b.rdata = ram->Read64(dm_a & ~7ULL);
      }
      b.rdy = cyc + 1ULL;
      dm_q.push_back(b);
    }

    if (drain > 0 && --drain == 0) {
      res.halted = true;
      res.cycles = cyc + 1ULL;
      g_total_cycles += res.cycles;
      g_parity = Fnv1a64(g_parity, res.cycles);
      return res;
    }
  }
  res.cycles = opts.max_cycles;
  g_total_cycles += res.cycles;
  return res;
}

// ============================================================================
// Test 1: Native RV64 Sv39 / Sv48 / Sv57 4K + 2M + 1G + 48-Page L2-STLB Proof
// ============================================================================
void Test1_NativeSv39Sv48Sv57AndL2Stlb() {
  std::printf("[T1] Native RV64 Sv39/Sv48/Sv57 4K+2M+1G Superpages + 48-Page L2-STLB SRAM Proof...\n");

  // --- T1a: Sv39 4K + 2M + 1G superpages (0 extra PTW walks across offsets) ---
  {
    SparseRam ram;
    const uint64_t l2 = 0x80100000ULL, l1 = 0x80104000ULL, l0 = 0x80108000ULL;
    const uint64_t fl = RV_V | RV_R | RV_W | RV_X | RV_A | RV_D;
    // Map identity code/result/tohost in VA 0x8000_0000.. via 1G leaf at L2[2] -> PA 0x8000_0000!
    // AND map VA 0x4000_0000 (L2[1]) -> 1G superpage PA 0x8000_0000!
    // AND map VA 0x0040_0000 (L2[0]->L1[2]) -> 2M superpage PA 0x8040_0000!
    // AND map VA 0x0000_8000 (L2[0]->L1[0]->L0[8]) -> 4K code PA 0x8000_8000!
    ram.Write64(l2 + 0 * 8, MakeRvPte(l1, RV_V));
    ram.Write64(l2 + 1 * 8, MakeRvPte(0x80000000ULL, RV_V | RV_R | RV_W | RV_A | RV_D)); // 1G superpage!
    ram.Write64(l2 + 2 * 8, MakeRvPte(0x80000000ULL, fl)); // identity 1G for S-mode code/result
    ram.Write64(l1 + 0 * 8, MakeRvPte(l0, RV_V));
    ram.Write64(l1 + 2 * 8, MakeRvPte(0x80400000ULL, RV_V | RV_R | RV_W | RV_A | RV_D)); // 2M superpage!
    ram.Write64(l0 + 8 * 8, MakeRvPte(kCodePa, fl));

    // Seed 4 offsets inside 2M superpage (PA 0x8040_0000 + {0, 0x1000, 0x25000, 0x1FF000})
    const uint64_t off2m[4] = {0x00000ULL, 0x01000ULL, 0x25000ULL, 0x1FF000ULL};
    const uint64_t val2m[4] = {0x3920000000000001ULL, 0x3920000000000002ULL,
                               0x3920000000000003ULL, 0x3920000000000004ULL};
    for (int i = 0; i < 4; ++i) ram.Write64(0x80400000ULL + off2m[i], val2m[i]);

    // Seed 4 offsets inside 1G superpage (PA 0x8000_0000 + {0x30000, 0x230000, 0x1030000, 0x2030000})
    const uint64_t off1g[4] = {0x0030000ULL, 0x0230000ULL, 0x1030000ULL, 0x2030000ULL};
    const uint64_t val1g[4] = {0x39100000000000A1ULL, 0x39100000000000B2ULL,
                               0x39100000000000C3ULL, 0x39100000000000D4ULL};
    for (int i = 0; i < 4; ++i) ram.Write64(0x80000000ULL + off1g[i], val1g[i]);

    EmitTrapHandler(&ram, kResultPa + 0x400, true);
    RvAsm a(&ram, kResetPa);
    a.EmitPmpAllowAll();
    a.Li32(1, static_cast<uint32_t>(kTrapMPa));
    a.Csrrw(0, CSR_MTVEC, 1);
    a.Li64(1, (8ULL << 60) | (1ULL << 44) | (l2 >> 12)); // Sv39, ASID=1
    a.Csrrw(0, CSR_SATP, 1);
    a.SfenceVma();
    a.Li32(1, static_cast<uint32_t>(kCodePa));
    a.Csrrw(0, CSR_MEPC, 1);
    a.Li32(1, (1u << 11)); // MPP=S
    a.Csrrw(0, CSR_MSTATUS, 1);
    a.Mret();

    RvAsm s(&ram, kCodePa);
    s.Li32(10, static_cast<uint32_t>(kResultPa));
    for (int i = 0; i < 4; ++i) {
      s.Li32(11, static_cast<uint32_t>(0x00400000ULL + off2m[i]));
      s.Ld(12, 11, 0);
      s.Sd(12, 10, i * 8);
    }
    for (int i = 0; i < 4; ++i) {
      s.Li32(11, static_cast<uint32_t>(0x40000000ULL + off1g[i]));
      s.Ld(12, 11, 0);
      s.Sd(12, 10, 32 + i * 8);
    }
    s.Ecall();

    SimOpts opts;
    opts.watch_pte_pa_a = l1 + 2 * 8; // 2M superpage PTE
    opts.watch_pte_pa_b = l2 + 1 * 8; // 1G superpage PTE
    auto res = RunCoreSim(&ram, opts);
    Check(res.halted && res.tohost == 1, "T1a: Sv39 4K+2M+1G completed");
    for (int i = 0; i < 4; ++i) CheckEq(ram.Read64(kResultPa + i * 8), val2m[i], "T1a: Sv39 2M offset");
    for (int i = 0; i < 4; ++i) CheckEq(ram.Read64(kResultPa + 32 + i * 8), val1g[i], "T1a: Sv39 1G offset");
    CheckEq(res.watch_pte_a_reads, 1ULL, "T1a: Sv39 2M superpage walked EXACTLY once (0 extra PTW walks)");
    CheckEq(res.watch_pte_b_reads, 1ULL, "T1a: Sv39 1G superpage walked EXACTLY once (0 extra PTW walks)");
  }

  // --- T1b: Sv48 48-page (>32 L1-DTLB) working set proving 512-entry SRAM L2-STLB ---
  {
    SparseRam ram;
    const uint64_t l3 = 0x80100000ULL, l1 = 0x80108000ULL, l0 = 0x8010C000ULL;
    const uint64_t l2h = 0x80110000ULL;
    const uint64_t fl = RV_V | RV_R | RV_W | RV_X | RV_A | RV_D;
    ram.Write64(l3 + 0 * 8, MakeRvPte(l2h, RV_V));
    ram.Write64(l2h + 0 * 8, MakeRvPte(l1, RV_V));
    ram.Write64(l2h + 2 * 8, MakeRvPte(0x80000000ULL, fl)); // 1G identity for code/result
    ram.Write64(l1 + 0 * 8, MakeRvPte(l0, RV_V));
    // Map 48 distinct 4K pages at VA 0x0001_0000 + i*0x1000 -> PA 0x8030_0000 + i*0x1000
    uint64_t exp_sum = 0ULL;
    for (uint64_t i = 0; i < 48; ++i) {
      const uint64_t pa = 0x80300000ULL + i * 0x1000ULL;
      const uint64_t vpn0 = 0x10ULL + i;
      const uint64_t magic = 0x4800000000000000ULL | (i * 0x10001ULL + 0x55ULL);
      ram.Write64(l0 + vpn0 * 8, MakeRvPte(pa, RV_V | RV_R | RV_W | RV_A | RV_D));
      ram.Write64(pa, magic);
      exp_sum += magic;
    }
    const uint64_t kMarkPa = 0x80019000ULL;

    EmitTrapHandler(&ram, kResultPa + 0x400, true);
    RvAsm a(&ram, kResetPa);
    a.EmitPmpAllowAll();
    a.Li32(1, static_cast<uint32_t>(kTrapMPa));
    a.Csrrw(0, CSR_MTVEC, 1);
    a.Li64(1, 1ULL << 6); // menvcfg.CBCFE=1 for S-mode cbo.flush phase marker
    a.Csrrw(0, CSR_MENVCFG, 1);
    a.Li64(1, (9ULL << 60) | (2ULL << 44) | (l3 >> 12)); // Sv48, ASID=2
    a.Csrrw(0, CSR_SATP, 1);
    a.SfenceVma();
    a.Li32(1, static_cast<uint32_t>(kCodePa));
    a.Csrrw(0, CSR_MEPC, 1);
    a.Li32(1, (1u << 11)); // MPP=S
    a.Csrrw(0, CSR_MSTATUS, 1);
    a.Mret();

    RvAsm s(&ram, kCodePa);
    // Pass 1 (cold): sum 48 pages
    s.Addi(10, 0, 0);
    s.Li32(11, 0x00010000u);
    s.Li32(12, 48u);
    const uint64_t lp1 = s.pc();
    s.Ld(13, 11, 0);
    s.Add(10, 10, 13);
    s.Li32(14, 0x1000u);
    s.Add(11, 11, 14);
    s.Addi(12, 12, -1);
    s.Bne(12, 0, static_cast<int32_t>(lp1 - s.pc()));
    s.Li32(15, static_cast<uint32_t>(kResultPa));
    s.Sd(10, 15, 0);
    // Flush phase marker to dmem so TB snapshots exact pt_reads after Pass 1!
    // (Enable CBCFE=1 in menvcfg so S-mode cbo.flush is legal.)
    s.Fence();
    s.Li32(16, static_cast<uint32_t>(kMarkPa));
    s.Addi(17, 0, 1);
    s.Sd(17, 16, 0);
    s.CboFlush(16);
    s.Fence();
    // Pass 2 (warm L2-STLB): re-read all 48 pages (first 16+ were evicted from 32-entry L1-DTLB!)
    s.Addi(10, 0, 0);
    s.Li32(11, 0x00010000u);
    s.Li32(12, 48u);
    const uint64_t lp2 = s.pc();
    s.Ld(13, 11, 0);
    s.Add(10, 10, 13);
    s.Li32(14, 0x1000u);
    s.Add(11, 11, 14);
    s.Addi(12, 12, -1);
    s.Bne(12, 0, static_cast<int32_t>(lp2 - s.pc()));
    s.Sd(10, 15, 8);
    s.Ecall();

    SimOpts opts;
    opts.phase_marker_pa = kMarkPa;
    auto res = RunCoreSim(&ram, opts);
    Check(res.halted && res.tohost == 1, "T1b: Sv48 48-page L2-STLB working set completed");
    CheckEq(ram.Read64(kResultPa + 0), exp_sum, "T1b: Pass 1 cold sum of 48 pages");
    CheckEq(ram.Read64(kResultPa + 8), exp_sum, "T1b: Pass 2 warm L2-STLB sum of 48 pages");
    Check(res.pt_reads_at_mark >= 48ULL, "T1b: Pass 1 performed real Sv48 PTW walks");
    CheckEq(res.pt_reads_total - res.pt_reads_at_mark, 0ULL,
            "T1b: Pass 2 (48 pages > 32 L1-DTLB) hit SRAM L2-STLB with EXACT 0 extra PTW walks");
  }

  // --- T1c: Sv57 5-level high canonical VA + 2M + 1G superpages ---
  {
    SparseRam ram;
    const uint64_t l4 = 0x80100000ULL;
    const uint64_t l3_id = 0x80104000ULL, l2_id = 0x80108000ULL;
    const uint64_t l3_hi = 0x8010C000ULL, l2_hi = 0x80110000ULL, l1_hi = 0x80114000ULL, l0_hi = 0x80118000ULL;
    const uint64_t l3_ng = 0x8011C000ULL, l2_ng = 0x80120000ULL, l1_ng = 0x80124000ULL, l0_ng = 0x80128000ULL;
    const uint64_t fl = RV_V | RV_R | RV_W | RV_X | RV_A | RV_D;
    // Identity 1G for code/result at VA 0x8000_0000 (vpn4=0, vpn3=0, vpn2=2)
    ram.Write64(l4 + 0 * 8, MakeRvPte(l3_id, RV_V));
    ram.Write64(l3_id + 0 * 8, MakeRvPte(l2_id, RV_V));
    ram.Write64(l2_id + 2 * 8, MakeRvPte(0x80000000ULL, fl));

    // Positive high 57-bit canonical VA: 0x00FF_0000_0005_0000 (vpn4=255, vpn3=0, vpn2=0, vpn1=0, vpn0=0x50)
    // Plus 2M superpage at 0x00FF_0000_0040_0000 (vpn4=255, vpn1=2)
    // Plus 1G superpage at 0x00FF_0000_4000_0000 (vpn4=255, vpn2=1)
    ram.Write64(l4 + 255 * 8, MakeRvPte(l3_hi, RV_V));
    ram.Write64(l3_hi + 0 * 8, MakeRvPte(l2_hi, RV_V));
    ram.Write64(l2_hi + 0 * 8, MakeRvPte(l1_hi, RV_V));
    ram.Write64(l2_hi + 1 * 8, MakeRvPte(0x80000000ULL, RV_V | RV_R | RV_W | RV_A | RV_D)); // 1G
    ram.Write64(l1_hi + 0 * 8, MakeRvPte(l0_hi, RV_V));
    ram.Write64(l1_hi + 2 * 8, MakeRvPte(0x80400000ULL, RV_V | RV_R | RV_W | RV_A | RV_D)); // 2M
    ram.Write64(l0_hi + 0x50 * 8, MakeRvPte(0x80050000ULL, RV_V | RV_R | RV_W | RV_A | RV_D));

    // Negative high 57-bit canonical VA: 0xFF00_0000_0005_0000 (vpn4=256, vpn3=0, vpn2=0, vpn1=0, vpn0=0x50)
    ram.Write64(l4 + 256 * 8, MakeRvPte(l3_ng, RV_V));
    ram.Write64(l3_ng + 0 * 8, MakeRvPte(l2_ng, RV_V));
    ram.Write64(l2_ng + 0 * 8, MakeRvPte(l1_ng, RV_V));
    ram.Write64(l1_ng + 0 * 8, MakeRvPte(l0_ng, RV_V));
    ram.Write64(l0_ng + 0x50 * 8, MakeRvPte(0x80054000ULL, RV_V | RV_R | RV_W | RV_A | RV_D));

    ram.Write64(0x80050000ULL, 0x5757000000000001ULL);
    ram.Write64(0x80054000ULL, 0x5757FFFFFFFFFF02ULL);
    ram.Write64(0x80400000ULL + 0x1000ULL, 0x5720000000000003ULL);
    ram.Write64(0x80400000ULL + 0x123000ULL, 0x5720000000000004ULL);
    ram.Write64(0x80000000ULL + 0x050000ULL, 0x5757000000000001ULL);
    ram.Write64(0x80000000ULL + 0x250000ULL, 0x5710000000000005ULL);

    EmitTrapHandler(&ram, kResultPa + 0x400, true);
    RvAsm a(&ram, kResetPa);
    a.EmitPmpAllowAll();
    a.Li32(1, static_cast<uint32_t>(kTrapMPa));
    a.Csrrw(0, CSR_MTVEC, 1);
    a.Li64(1, (10ULL << 60) | (3ULL << 44) | (l4 >> 12)); // Sv57 (MODE=10)
    a.Csrrw(0, CSR_SATP, 1);
    a.Csrrs(2, CSR_SATP, 0);
    a.Li32(3, static_cast<uint32_t>(kResultPa));
    a.Sd(2, 3, 48); // record satp readback
    a.SfenceVma();
    a.Li32(1, static_cast<uint32_t>(kCodePa));
    a.Csrrw(0, CSR_MEPC, 1);
    a.Li32(1, (1u << 11)); // MPP=S
    a.Csrrw(0, CSR_MSTATUS, 1);
    a.Mret();

    RvAsm s(&ram, kCodePa);
    s.Li32(10, static_cast<uint32_t>(kResultPa));
    s.Li64(11, 0x00FF000000050000ULL); s.Ld(12, 11, 0); s.Sd(12, 10, 0);
    s.Li64(11, 0xFF00000000050000ULL); s.Ld(12, 11, 0); s.Sd(12, 10, 8);
    s.Li64(11, 0x00FF000000401000ULL); s.Ld(12, 11, 0); s.Sd(12, 10, 16);
    s.Li64(11, 0x00FF000000523000ULL); s.Ld(12, 11, 0); s.Sd(12, 10, 24);
    s.Li64(11, 0x00FF000040050000ULL); s.Ld(12, 11, 0); s.Sd(12, 10, 32);
    s.Li64(11, 0x00FF000040250000ULL); s.Ld(12, 11, 0); s.Sd(12, 10, 40);
    s.Ecall();

    SimOpts opts;
    opts.watch_pte_pa_a = l1_hi + 2 * 8; // Sv57 2M PTE
    opts.watch_pte_pa_b = l2_hi + 1 * 8; // Sv57 1G PTE
    auto res = RunCoreSim(&ram, opts);
    Check(res.halted && res.tohost == 1, "T1c: Sv57 5-level + 2M + 1G completed");
    CheckEq(ram.Read64(kResultPa + 48) >> 60, 10ULL, "T1c: satp.MODE reads back Sv57 (10)");
    CheckEq(ram.Read64(kResultPa + 0),  0x5757000000000001ULL, "T1c: Sv57 positive 57b VA 4K");
    CheckEq(ram.Read64(kResultPa + 8),  0x5757FFFFFFFFFF02ULL, "T1c: Sv57 negative 57b VA 4K");
    CheckEq(ram.Read64(kResultPa + 16), 0x5720000000000003ULL, "T1c: Sv57 2M offset 1");
    CheckEq(ram.Read64(kResultPa + 24), 0x5720000000000004ULL, "T1c: Sv57 2M offset 2");
    CheckEq(ram.Read64(kResultPa + 32), 0x5757000000000001ULL, "T1c: Sv57 1G offset 1");
    CheckEq(ram.Read64(kResultPa + 40), 0x5710000000000005ULL, "T1c: Sv57 1G offset 2");
    CheckEq(res.watch_pte_a_reads, 1ULL, "T1c: Sv57 2M superpage walked EXACTLY once");
    CheckEq(res.watch_pte_b_reads, 1ULL, "T1c: Sv57 1G superpage walked EXACTLY once");
  }
}

// ============================================================================
// Test 2: Live RVA23 Supm/Ssnpm/Smmpm Pointer Masking + M-Fetch Non-Mask +
//         0x6C2..0x6C4 Privilege Isolation Traps
// ============================================================================
void Test2_PointerMaskingAndCsrTraps() {
  std::printf("[T2] RVA23 Supm/Ssnpm Pointer Masking (PMLEN=7/16) + M-Fetch Non-Mask + 0x6C2..0x6C4 Traps...\n");

  SparseRam ram;
  const uint64_t l3 = 0x80100000ULL, l2 = 0x80104000ULL;
  const uint64_t fl_u = RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D;
  const uint64_t fl_s = RV_V | RV_R | RV_W | RV_X | RV_A | RV_D;
  // Sv48 1G identity: VA 0x8000_0000.. -> PA 0x8000_0000.. (U+S accessible for U-mode test)
  // Plus S-only 1G at VA 0x4000_0000 -> PA 0x8000_0000
  ram.Write64(l3 + 0 * 8, MakeRvPte(l2, RV_V));
  ram.Write64(l2 + 1 * 8, MakeRvPte(0x80000000ULL, fl_s)); // S-only
  ram.Write64(l2 + 2 * 8, MakeRvPte(0x80000000ULL, fl_u)); // U+S
  ram.Write64(kDataPa + 0, 0x1122334455667788ULL);
  ram.Write64(kDataPa + 8, 0xAABBCCDDEEFF0011ULL);

  const uint64_t kUCodePa  = 0x80008000ULL;
  const uint64_t kSCodePa  = 0x80009000ULL;
  const uint64_t kVsCodePa = 0x8000A000ULL;
  const uint64_t kStage2Pa = 0x8000B000ULL;
  const uint64_t kStage3Pa = 0x8000C000ULL;
  const uint64_t kStage4Pa = 0x8000D000ULL;
  const uint64_t kTrapLog  = kResultPa + 0x400;

  // Trap handler with stage dispatcher via mscratch
  {
    RvAsm t(&ram, kTrapMPa);
    t.Csrrs(28, CSR_MCAUSE, 0);
    // ECALL (8/9/10) -> jump to mscratch continuation!
    uint64_t br_ec[3] = {};
    for (int i = 0; i < 3; ++i) {
      t.Addi(29, 0, 8 + i);
      br_ec[i] = t.pc();
      t.Beq(28, 29, 0);
    }
    // Log non-ecall trap (slot = log_pa + 64 + cnt*32)
    t.Li32(30, static_cast<uint32_t>(kTrapLog));
    t.Ld(31, 30, 0);
    t.Slli(29, 31, 5);
    t.Add(29, 29, 30);
    t.Addi(29, 29, 64);
    t.Sd(28, 29, 0);
    t.Csrrs(28, CSR_MEPC, 0);
    t.Sd(28, 29, 8);
    t.Csrrs(27, CSR_MTVAL, 0);
    t.Sd(27, 29, 16);
    t.Addi(31, 31, 1);
    t.Sd(31, 30, 0);
    t.Addi(28, 28, 4);
    t.Csrrw(0, CSR_MEPC, 28);
    t.Mret();
    // ecall continuation:
    const uint64_t ec_lbl = t.pc();
    for (int i = 0; i < 3; ++i) {
      t.Patch(br_ec[i], RvAsm::B(static_cast<int32_t>(ec_lbl - br_ec[i]), 29, 28, 0));
    }
    t.Csrrs(28, CSR_MSCRATCH, 0);
    t.Csrrw(0, CSR_MEPC, 28);
    t.Li32(29, 3u << 11); // MPP=M, MPV=0
    t.Csrrw(0, CSR_MSTATUS, 29);
    t.Mret();
  }

  // Stage 1 (M -> U-mode): Supm PMLEN=7, then 0x6C2..0x6C4 U-mode illegal insn traps
  {
    RvAsm a(&ram, kResetPa);
    a.EmitPmpAllowAll();
    a.Li32(1, static_cast<uint32_t>(kTrapMPa));
    a.Csrrw(0, CSR_MTVEC, 1);
    a.Li64(1, (9ULL << 60) | (4ULL << 44) | (l3 >> 12)); // Sv48
    a.Csrrw(0, CSR_SATP, 1);
    a.SfenceVma();
    // Enable senvcfg.PMM = 2'b10 (PMLEN=7) for U-mode
    a.Li64(1, 2ULL << 32);
    a.Csrrw(0, CSR_SENVCFG, 1);
    a.Li32(1, static_cast<uint32_t>(kStage2Pa));
    a.Csrrw(0, CSR_MSCRATCH, 1);
    a.Li32(1, static_cast<uint32_t>(kUCodePa));
    a.Csrrw(0, CSR_MEPC, 1);
    a.Addi(1, 0, 0); // MPP=U
    a.Csrrw(0, CSR_MSTATUS, 1);
    a.Mret();
  }
  {
    RvAsm u(&ram, kUCodePa);
    u.Li32(10, static_cast<uint32_t>(kResultPa));
    // Valid 7-bit tag (bits [63:57] = 0x5A) -> masks cleanly to kDataPa
    u.Li64(11, (0x5AULL << 57) | kDataPa);
    u.Ld(12, 11, 0);
    u.Sd(12, 10, 0);
    // Tagged store under PMLEN=7
    u.Li64(13, 0xCAFE0007DEADBEEFULL);
    u.Li64(14, (0x3FULL << 57) | (kDataPa + 16));
    u.Sd(13, 14, 0);
    // Out-of-tag-width non-canonical bit 55 set under PMLEN=7 -> MUST trap cause=13!
    u.Li64(15, (1ULL << 55) | kDataPa);
    u.Ld(16, 15, 0); // Trap #0: cause=13
    // U-mode privilege isolation traps on 0x6C2, 0x6C3, 0x6C4 -> Trap #1, #2, #3: cause=2
    u.Csrrs(16, CSR_HPTW_CFG, 0);
    u.Csrrs(16, CSR_HPTW_TTBR1, 0);
    u.Csrrs(16, CSR_HPTW_LA_PWC, 0);
    u.Ecall();
  }

  // Stage 2 (M -> U-mode PMLEN=16, then M -> S-mode Ssnpm PMLEN=16)
  {
    RvAsm m(&ram, kStage2Pa);
    // senvcfg.PMM = 2'b11 (PMLEN=16), menvcfg.PMM = 2'b11 (PMLEN=16 for S-mode)
    m.Li64(1, 3ULL << 32);
    m.Csrrw(0, CSR_SENVCFG, 1);
    m.Csrrw(0, CSR_MENVCFG, 1);
    m.Li32(1, static_cast<uint32_t>(kStage3Pa));
    m.Csrrw(0, CSR_MSCRATCH, 1);
    // Execute S-mode code through S-only 1G alias (0x4000_9000 -> PA 0x8000_9000, U=0!)
    m.Li32(1, static_cast<uint32_t>(kSCodePa - 0x40000000ULL));
    m.Csrrw(0, CSR_MEPC, 1);
    m.Li32(1, 1u << 11); // MPP=S
    m.Csrrw(0, CSR_MSTATUS, 1);
    m.Mret();
  }
  {
    RvAsm s(&ram, kSCodePa);
    // Write results through S-only 1G alias (0x4001_0000 -> PA 0x8001_0000)
    s.Li32(10, static_cast<uint32_t>(kResultPa - 0x40000000ULL));
    // S-mode tagged load & store with 16-bit tag 0xBEEF << 48 on S-only 1G alias (0x4002_0000 -> PA 0x8002_0000)
    s.Li64(11, (0xBEEFULL << 48) | 0x40020008ULL);
    s.Ld(12, 11, 0);
    s.Sd(12, 10, 8);
    s.Li64(13, 0xCAFE001612345678ULL);
    s.Li64(14, (0x55AAULL << 48) | 0x40020018ULL);
    s.Sd(13, 14, 0);
    s.Ecall();
  }

  // Stage 3 (M -> VS-mode V=1): 0x6C2..0x6C4 MUST trap EXC_VIRTUAL_INSN (cause=22)!
  {
    RvAsm m(&ram, kStage3Pa);
    m.Addi(1, 0, 0);
    m.Csrrw(0, CSR_VSATP, 1);
    m.Csrrw(0, CSR_HGATP, 1); // Bare VS & G so VS fetch runs directly at kVsCodePa
    m.Li32(1, static_cast<uint32_t>(kStage4Pa));
    m.Csrrw(0, CSR_MSCRATCH, 1);
    m.Li32(1, static_cast<uint32_t>(kVsCodePa));
    m.Csrrw(0, CSR_MEPC, 1);
    // mstatus: MPV=1 (bit 39), MPP=S (1 << 11)
    m.Li64(1, (1ULL << 39) | (1ULL << 11));
    m.Csrrw(0, CSR_MSTATUS, 1);
    m.Mret();
  }
  {
    RvAsm vs(&ram, kVsCodePa);
    vs.Csrrs(16, CSR_HPTW_CFG, 0);    // Trap #4: cause=22 (EXC_VIRTUAL_INSN)
    vs.Csrrs(16, CSR_HPTW_TTBR1, 0);  // Trap #5: cause=22
    vs.Csrrs(16, CSR_HPTW_LA_PWC, 0); // Trap #6: cause=22
    vs.Ecall();
  }

  // Stage 4 (M-mode): Set mseccfg.PMM=11 (PMLEN=16) AND guest TBI=01, verify M-mode fetch NEVER masked!
  {
    RvAsm m(&ram, kStage4Pa);
    m.Li64(1, 3ULL << 32); // mseccfg.PMM = 11 (PMLEN=16)
    m.Csrrw(0, CSR_MSECCFG, 1);
    m.Csrrs(2, CSR_MSECCFG, 0);
    m.Li64(3, MakeHptwCfg(0, false, 0, false, false, 1 /*guest TBI=8b*/));
    m.Csrrw(0, CSR_HPTW_CFG, 3);
    // Execute loop & branch in M-mode (proves M-mode fetch unaffected!)
    m.Addi(4, 0, 0);
    m.Addi(5, 0, 10);
    const uint64_t mlp = m.pc();
    m.Add(4, 4, 5);
    m.Addi(5, 5, -1);
    m.Bne(5, 0, static_cast<int32_t>(mlp - m.pc()));
    m.Li32(10, static_cast<uint32_t>(kResultPa));
    m.Sd(2, 10, 16); // mseccfg readback
    m.Sd(4, 10, 24); // M-mode loop sum == 55
    // Cleanly reset mseccfg/hptw_cfg, flush kDataPa line, & exit
    m.Csrrw(0, CSR_MSECCFG, 0);
    m.Csrrw(0, CSR_HPTW_CFG, 0);
    m.Li32(28, static_cast<uint32_t>(kDataPa));
    m.CboFlush(28);
    m.EmitFlushAndExit(kResultPa, 48, 1);
  }

  SimOpts opts;
  auto res = RunCoreSim(&ram, opts);
  Check(res.halted && res.tohost == 1, "T2: Pointer masking + M-fetch + CSR traps completed");
  CheckEq(ram.Read64(kResultPa + 0), 0x1122334455667788ULL, "T2a: U-mode Supm PMLEN=7 tagged load");
  CheckEq(ram.Read64(kDataPa + 16),  0xCAFE0007DEADBEEFULL, "T2a: U-mode Supm PMLEN=7 tagged store");
  CheckEq(ram.Read64(kResultPa + 8), 0xAABBCCDDEEFF0011ULL, "T2b: S-mode Ssnpm PMLEN=16 tagged load");
  CheckEq(ram.Read64(kDataPa + 24),  0xCAFE001612345678ULL, "T2b: S-mode Ssnpm PMLEN=16 tagged store");
  CheckEq((ram.Read64(kResultPa + 16) >> 32) & 3ULL, 3ULL,  "T2c: mseccfg.PMM[33:32] writable (11)");
  CheckEq(ram.Read64(kResultPa + 24), 55ULL,                "T2c: M-mode fetch unmasked under mseccfg.PMM=11 + TBI");
  CheckEq(ram.Read64(kTrapLog + 0), 7ULL, "T2d: Exact 7 expected traps logged");
  CheckEq(ram.Read64(kTrapLog + 64 + 0 * 32), 13ULL, "T2a: Invalid bit55 under PMLEN=7 -> Load Page Fault (13)");
  CheckEq(ram.Read64(kTrapLog + 64 + 1 * 32),  2ULL, "T2d: U-mode CSR 0x6C2 -> Illegal Insn (2)");
  CheckEq(ram.Read64(kTrapLog + 64 + 2 * 32),  2ULL, "T2d: U-mode CSR 0x6C3 -> Illegal Insn (2)");
  CheckEq(ram.Read64(kTrapLog + 64 + 3 * 32),  2ULL, "T2d: U-mode CSR 0x6C4 -> Illegal Insn (2)");
  CheckEq(ram.Read64(kTrapLog + 64 + 4 * 32), 22ULL, "T2d: V=1 VS-mode CSR 0x6C2 -> Virtual Insn (22)");
  CheckEq(ram.Read64(kTrapLog + 64 + 5 * 32), 22ULL, "T2d: V=1 VS-mode CSR 0x6C3 -> Virtual Insn (22)");
  CheckEq(ram.Read64(kTrapLog + 64 + 6 * 32), 22ULL, "T2d: V=1 VS-mode CSR 0x6C4 -> Virtual Insn (22)");
}

// ============================================================================
// Test 3: Live Multi-Radix Guest Walks + V=1 min_pg_sz(VS, G) Clamping
// ============================================================================
void Test3_MultiRadixAndTwoStageClamp() {
  std::printf("[T3] Multi-Radix Guest Walks (PML5/PAE32/ARMv8-16K-TTBR1-TBI/LA64) + V=1 min_pg_sz Clamp...\n");

  // --- T3a: x86-64 PML5 + CR0.WP (1 faults, 0 writes) + PAT -> Svpbmt (NC=1, IO=2) ---
  {
    SparseRam ram;
    const uint64_t pml5 = 0x80100000ULL, pml4 = 0x80104000ULL, pdpt = 0x80108000ULL;
    const uint64_t pd = 0x8010C000ULL, pt = 0x80110000ULL;
    const uint64_t pml4_hi = 0x80114000ULL, pdpt_hi = 0x80118000ULL, pd_hi = 0x8011C000ULL, pt_hi = 0x80120000ULL;
    const uint64_t dir_f = X86_P | X86_RW | X86_US | X86_A;
    // Identity code/result at VA 0x8000_0000 (pml5[0], pml4[0], pdpt[2] -> 1G PS=1)
    ram.Write64(pml5 + 0 * 8, MakeX86Entry(pml4, dir_f));
    ram.Write64(pml4 + 0 * 8, MakeX86Entry(pdpt, dir_f));
    ram.Write64(pdpt + 2 * 8, MakeX86Entry(0x80000000ULL, X86_P | X86_RW | X86_PS | X86_A | X86_D));
    // Also map 3 test pages under high 57-bit PML5 VA (pml5[1] = 1<<48 -> 0x0001_0000_0000_0000):
    //   pt_hi[0] (VA 0x0001_0000_0000_0000 -> PA 0x80050000): S-RO (RW=0, US=0), PAT=0 (WB)
    //   pt_hi[1] (VA 0x0001_0000_0000_1000 -> PA 0x80051000): RW, PAT idx 2 (PCD=1 -> NC=1)
    //   pt_hi[2] (VA 0x0001_0000_0000_2000 -> PA 0x80052000): RW, PAT idx 3 (PCD|PWT -> IO=2)
    (void)pd; (void)pt;
    ram.Write64(pml5 + 1 * 8, MakeX86Entry(pml4_hi, dir_f));
    ram.Write64(pml4_hi + 0 * 8, MakeX86Entry(pdpt_hi, dir_f));
    ram.Write64(pdpt_hi + 0 * 8, MakeX86Entry(pd_hi, dir_f));
    ram.Write64(pd_hi + 0 * 8, MakeX86Entry(pt_hi, dir_f));
    ram.Write64(pt_hi + 0 * 8, MakeX86Entry(0x80050000ULL, X86_P | X86_A | X86_D)); // S-RO
    ram.Write64(pt_hi + 1 * 8, MakeX86Entry(0x80051000ULL, X86_P | X86_RW | X86_PCD | X86_A | X86_D)); // PAT=2->NC
    ram.Write64(pt_hi + 2 * 8, MakeX86Entry(0x80052000ULL, X86_P | X86_RW | X86_PCD | X86_PWT | X86_A | X86_D)); // PAT=3->IO

    ram.Write64(0x80050000ULL, 0x5555111122223333ULL);
    ram.Write64(0x80051000ULL, 0x5555AAAA00000001ULL);
    ram.Write64(0x80052000ULL, 0x5555BBBB00000002ULL);

    const uint64_t kTrapLog = kResultPa + 0x400;
    const uint64_t kStage2  = 0x80009000ULL;
    const uint64_t kCode2   = 0x8000A000ULL;
    EmitTrapHandler(&ram, kTrapLog, true, kStage2);

    const uint16_t pat_lut = MakeAttrLut(0, 0, 1 /*idx2->NC*/, 2 /*idx3->IO*/, 0, 0, 0, 0);
    RvAsm a(&ram, kResetPa);
    a.EmitPmpAllowAll();
    a.Li32(1, static_cast<uint32_t>(kTrapMPa));
    a.Csrrw(0, CSR_MTVEC, 1);
    a.Li64(1, (1ULL << 62) | (1ULL << 61) | (1ULL << 6)); // menvcfg.PBMTE + ADUE + CBCFE
    a.Csrrw(0, CSR_MENVCFG, 1);
    a.Li64(1, MakeHptwCfg(3 /*PML5*/, false /*CR0.WP=1*/, 0, false, true, 0, false, 0, 0, pat_lut));
    a.Csrrw(0, CSR_HPTW_CFG, 1);
    a.Li64(1, (10ULL << 60) | (5ULL << 44) | (pml5 >> 12)); // Sv57 mode for 57b PML5
    a.Csrrw(0, CSR_SATP, 1);
    a.SfenceVma();
    a.Li32(1, static_cast<uint32_t>(kCodePa));
    a.Csrrw(0, CSR_MEPC, 1);
    a.Li32(1, 1u << 11); // MPP=S
    a.Csrrw(0, CSR_MSTATUS, 1);
    a.Mret();

    // S-mode phase 1 (CR0.WP=1): read PML5 high VAs (NC & IO), then store to S-RO -> MUST FAULT cause=15!
    RvAsm s1(&ram, kCodePa);
    s1.Li32(10, static_cast<uint32_t>(kResultPa));
    s1.Li64(11, 0x0001000000000000ULL); s1.Ld(12, 11, 0); s1.Sd(12, 10, 0);
    s1.Li64(11, 0x0001000000001000ULL); s1.Ld(12, 11, 0); s1.Sd(12, 10, 8);
    s1.Li64(11, 0x0001000000002000ULL); s1.Ld(12, 11, 0); s1.Sd(12, 10, 16);
    s1.Li64(11, 0x0001000000000000ULL);
    s1.Li64(13, 0xDEAD000000000001ULL);
    s1.Sd(13, 11, 0); // Fault #0 under CR0.WP=1 (cause=15)!
    s1.Ecall();

    // M-mode stage 2: flip CR0.WP=0 (x86_cr0_wp_dis=1, auto-flushes TLB!), re-enter S-mode at kCode2
    RvAsm m2(&ram, kStage2);
    m2.Li64(1, MakeHptwCfg(3 /*PML5*/, true /*CR0.WP=0*/, 0, false, true, 0, false, 0, 0, pat_lut));
    m2.Csrrw(0, CSR_HPTW_CFG, 1);
    // Re-aim ECALL handler to final flush/exit
    m2.Li32(1, static_cast<uint32_t>(kCode2));
    m2.Csrrw(0, CSR_MEPC, 1);
    m2.Li32(1, 1u << 11);
    m2.Csrrw(0, CSR_MSTATUS, 1);
    m2.Mret();

    // S-mode phase 2 (CR0.WP=0): store to S-RO MUST SUCCEED with 0 faults!
    RvAsm s2(&ram, kCode2);
    s2.Li64(11, 0x0001000000000000ULL);
    s2.Li64(13, 0x6400C0DE12345678ULL);
    s2.Sd(13, 11, 0);
    s2.Ld(14, 11, 0);
    s2.Li32(10, static_cast<uint32_t>(kResultPa));
    s2.Sd(14, 10, 24);
    s2.EmitFlushAndExit(kResultPa, 48, 1);

    SimOpts opts;
    opts.pbmt_watch_pa_a = 0x80051000ULL;
    opts.pbmt_watch_pa_b = 0x80052000ULL;
    auto res = RunCoreSim(&ram, opts);
    Check(res.halted && res.tohost == 1, "T3a: x86-64 PML5 + CR0.WP + PAT completed");
    CheckEq(ram.Read64(kResultPa + 0),  0x5555111122223333ULL, "T3a: PML5 57b VA S-RO load");
    CheckEq(ram.Read64(kResultPa + 8),  0x5555AAAA00000001ULL, "T3a: PML5 PAT=2 (NC) load");
    CheckEq(ram.Read64(kResultPa + 16), 0x5555BBBB00000002ULL, "T3a: PML5 PAT=3 (IO) load");
    CheckEq(res.pbmt_seen_a, 1u, "T3a: Live dmem_req_pbmt_o == 1 (NC) from x86 PAT LUT");
    CheckEq(res.pbmt_seen_b, 2u, "T3a: Live dmem_req_pbmt_o == 2 (IO) from x86 PAT LUT");
    CheckEq(ram.Read64(kTrapLog + 0), 1ULL, "T3a: Exact 1 trap (CR0.WP=1 S-RO store)");
    CheckEq(ram.Read64(kTrapLog + 64), 15ULL, "T3a: CR0.WP=1 S-RO store -> Store Page Fault (15)");
    CheckEq(ram.Read64(kResultPa + 24), 0x6400C0DE12345678ULL, "T3a: CR0.WP=0 S-RO store succeeded");
  }

  // --- T3b: x86-32 PAE32 (4K + 2M superpage + >=4GiB non-canonical fault) ---
  {
    SparseRam ram;
    const uint64_t pdpt = 0x80100000ULL, pd2 = 0x80104000ULL, pt0 = 0x80108000ULL;
    // PAE32: PDPT[2] covers 0x8000_0000..0xBFFF_FFFF (P=1 only, reserved bits 0!)
    ram.Write64(pdpt + 2 * 8, MakeX86Entry(pd2, X86_P));
    // PD2[0] -> 2M identity for 0x8000_0000..0x801F_FFFF (code/result/tohost)
    ram.Write64(pd2 + 0 * 8, MakeX86Entry(0x80000000ULL, X86_P | X86_RW | X86_PS | X86_A | X86_D));
    // PD2[2] -> 2M superpage at VA 0x8040_0000 -> PA 0x8040_0000
    ram.Write64(pd2 + 2 * 8, MakeX86Entry(0x80400000ULL, X86_P | X86_RW | X86_PS | X86_A | X86_D));
    // PD2[1] -> PT0 covering 0x8020_0000.. (4K page at VA 0x8020_3000 -> PA 0x80053000)
    ram.Write64(pd2 + 1 * 8, MakeX86Entry(pt0, X86_P | X86_RW | X86_A));
    ram.Write64(pt0 + 3 * 8, MakeX86Entry(0x80053000ULL, X86_P | X86_RW | X86_A | X86_D));

    ram.Write64(0x80053000ULL, 0x3232000000004000ULL);
    ram.Write64(0x80412000ULL, 0x3232000000200000ULL);

    const uint64_t kTrapLog = kResultPa + 0x400;
    EmitTrapHandler(&ram, kTrapLog, true);
    RvAsm a(&ram, kResetPa);
    a.EmitPmpAllowAll();
    a.Li32(1, static_cast<uint32_t>(kTrapMPa));
    a.Csrrw(0, CSR_MTVEC, 1);
    a.Li64(1, MakeHptwCfg(4 /*PAE32*/));
    a.Csrrw(0, CSR_HPTW_CFG, 1);
    a.Li64(1, (8ULL << 60) | (6ULL << 44) | (pdpt >> 12));
    a.Csrrw(0, CSR_SATP, 1);
    a.SfenceVma();
    a.Li32(1, static_cast<uint32_t>(kCodePa));
    a.Csrrw(0, CSR_MEPC, 1);
    a.Li32(1, (1u << 11) | (1u << 18)); // MPP=S, SUM=1 (PAN=0 for ARM_AP_USRW TTBR0 load)
    a.Csrrw(0, CSR_MSTATUS, 1);
    a.Mret();

    RvAsm s(&ram, kCodePa);
    s.Li32(10, static_cast<uint32_t>(kResultPa));
    s.Li32(11, 0x80203000u); s.Ld(12, 11, 0); s.Sd(12, 10, 0); // PAE32 4K
    s.Li32(11, 0x80412000u); s.Ld(12, 11, 0); s.Sd(12, 10, 8); // PAE32 2M
    // >=4GiB VA MUST fault (cause=13) in PAE32!
    s.Li64(11, 0x0000000180203000ULL);
    s.Ld(12, 11, 0);
    s.Ecall();

    SimOpts opts;
    auto res = RunCoreSim(&ram, opts);
    Check(res.halted && res.tohost == 1, "T3b: x86-32 PAE32 completed");
    CheckEq(ram.Read64(kResultPa + 0), 0x3232000000004000ULL, "T3b: PAE32 4K load");
    CheckEq(ram.Read64(kResultPa + 8), 0x3232000000200000ULL, "T3b: PAE32 2M superpage load");
    CheckEq(ram.Read64(kTrapLog + 0), 1ULL, "T3b: PAE32 >=4GiB non-canonical trapped");
    CheckEq(ram.Read64(kTrapLog + 64), 13ULL, "T3b: PAE32 >=4GiB cause == Load Page Fault (13)");
  }

  // --- T3c: ARMv8 16K Granule + TTBR0/TTBR1 + 8-bit TBI + MAIR -> Svpbmt ---
  {
    SparseRam ram;
    // 16K granule (T0SZ=16, T1SZ=16 -> 48b): L0[47], L1[46:36], L2[35:25], L3[24:14], off[13:0]
    // All 16K tables 16K-aligned!
    const uint64_t t0_l0 = 0x80100000ULL, t0_l1 = 0x80104000ULL, t0_l2 = 0x80108000ULL, t0_l3 = 0x8010C000ULL;
    const uint64_t t1_l0 = 0x80110000ULL, t1_l1 = 0x80114000ULL, t1_l2 = 0x80118000ULL, t1_l3 = 0x8011C000ULL;
    // TTBR0: VA 0x8000_0000 -> L0[0], L1[0], L2[0x40] (0x8000_0000 >> 25 = 64 = 0x40) -> 32M block!
    // And VA 0x0004_0000 -> L0[0], L1[0], L2[0], L3[0x10] (0x40000 >> 14 = 16) -> 16K page PA 0x80054000 (MAIR idx 1 -> NC)
    ram.Write64(t0_l0 + 0 * 8, MakeArmTable(t0_l1));
    ram.Write64(t0_l1 + 0 * 8, MakeArmTable(t0_l2));
    ram.Write64(t0_l2 + 64 * 8, MakeArmLeaf(0x80000000ULL, true, ARM_AP_SRW, 0)); // 32M identity for code/result
    ram.Write64(t0_l2 + 0 * 8,  MakeArmTable(t0_l3));
    ram.Write64(t0_l3 + 16 * 8, MakeArmLeaf(0x80054000ULL, false, ARM_AP_USRW, 1)); // MAIR idx 1 -> NC(1)

    // TTBR1: VA 0xFFFF_0000_0004_0000 -> L0[0], L1[0], L2[0], L3[16] -> 16K page PA 0x80058000 (MAIR idx 2 -> IO)
    ram.Write64(t1_l0 + 0 * 8, MakeArmTable(t1_l1));
    ram.Write64(t1_l1 + 0 * 8, MakeArmTable(t1_l2));
    ram.Write64(t1_l2 + 0 * 8, MakeArmTable(t1_l3));
    ram.Write64(t1_l3 + 16 * 8, MakeArmLeaf(0x80058000ULL, false, ARM_AP_SRW, 2)); // MAIR idx 2 -> IO(2)

    ram.Write64(0x80054000ULL + 0x200ULL, 0xA816000000000001ULL);
    ram.Write64(0x80058000ULL + 0x300ULL, 0xA816FFFFFFFFFF02ULL);

    const uint16_t mair_lut = MakeAttrLut(0, 1 /*idx1->NC*/, 2 /*idx2->IO*/, 0, 0, 0, 0, 0);
    EmitTrapHandler(&ram, kResultPa + 0x400, true);
    RvAsm a(&ram, kResetPa);
    a.EmitPmpAllowAll();
    a.Li32(1, static_cast<uint32_t>(kTrapMPa));
    a.Csrrw(0, CSR_MTVEC, 1);
    a.Li64(1, (1ULL << 62) | (1ULL << 61)); // PBMTE + ADUE
    a.Csrrw(0, CSR_MENVCFG, 1);
    a.Li64(1, t1_l0 >> 12);
    a.Csrrw(0, CSR_HPTW_TTBR1, 1);
    a.Li64(1, MakeHptwCfg(1 /*ARMv8*/, false, 1 /*16K*/, true /*ttbr1_en*/,
                          true /*lut_en*/, 1 /*guest TBI=8b*/, false, 16, 16, mair_lut));
    a.Csrrw(0, CSR_HPTW_CFG, 1);
    a.Li64(1, (9ULL << 60) | (7ULL << 44) | (t0_l0 >> 12));
    a.Csrrw(0, CSR_SATP, 1);
    a.SfenceVma();
    a.Li32(1, static_cast<uint32_t>(kCodePa));
    a.Csrrw(0, CSR_MEPC, 1);
    a.Li32(1, (1u << 11) | (1u << 18)); // MPP=S, SUM=1 (PAN=0 for ARM_AP_USRW TTBR0 load)
    a.Csrrw(0, CSR_MSTATUS, 1);
    a.Mret();

    RvAsm s(&ram, kCodePa);
    s.Li32(10, static_cast<uint32_t>(kResultPa));
    // TTBR0 with 8-bit TBI tag 0x5A (bit 55=0 -> masks to 0x0000_0000_0004_0200)
    s.Li64(11, 0x5A00000000040200ULL); s.Ld(12, 11, 0); s.Sd(12, 10, 0);
    // TTBR1 with 8-bit TBI tag 0xA5 (bit 55=1 -> masks to 0xFFFF_0000_0004_0300)
    s.Li64(11, 0xA5FF000000040300ULL); s.Ld(12, 11, 0); s.Sd(12, 10, 8);
    s.Ecall();

    SimOpts opts;
    opts.pbmt_watch_pa_a = 0x80054200ULL;
    opts.pbmt_watch_pa_b = 0x80058300ULL;
    auto res = RunCoreSim(&ram, opts);
    Check(res.halted && res.tohost == 1, "T3c: ARMv8 16K + TTBR0/TTBR1 + TBI + MAIR completed");
    CheckEq(ram.Read64(kResultPa + 0), 0xA816000000000001ULL, "T3c: ARMv8 16K TTBR0 + TBI(0x5A) load");
    CheckEq(ram.Read64(kResultPa + 8), 0xA816FFFFFFFFFF02ULL, "T3c: ARMv8 16K TTBR1 + TBI(0xA5) load");
    CheckEq(res.pbmt_seen_a, 1u, "T3c: Live dmem_req_pbmt_o == 1 (NC) from ARMv8 MAIR");
    CheckEq(res.pbmt_seen_b, 2u, "T3c: Live dmem_req_pbmt_o == 2 (IO) from ARMv8 MAIR");
  }

  // --- T3d: LoongArch64 PWCL/PWCH 3-level walk + MAT->PBMT ---
  {
    SparseRam ram;
    const uint64_t d2 = 0x80100000ULL, d1 = 0x80104000ULL, pt = 0x80108000ULL;
    const uint64_t d1_id = 0x8010C000ULL;
    // PWCL: 4K 3-level (PT=12/9, Dir1=21/9, Dir2=30/9)
    const uint32_t pwcl = MakePwcl(12, 9, 21, 9, 30, 9, 0);
    // Identity 2M huge page for code/result at VA 0x8000_0000 (d2[2]->d1_id[0])
    ram.Write64(d2 + 2 * 8, MakeLaDir(d1_id));
    ram.Write64(d1_id + 0 * 8, MakeLaLeaf(0x80000000ULL, LA_V | LA_P | LA_D | LA_W | LA_PLV3 | (1ULL << 6) | LA_MAT_CC));
    // Data pages at VA 0x4000_0000 (d2[1]->d1[0]->pt[0/1]): pt[0]=MAT_NC, pt[1]=MAT_IO
    ram.Write64(d2 + 1 * 8, MakeLaDir(d1));
    ram.Write64(d1 + 0 * 8, MakeLaDir(pt));
    ram.Write64(pt + 0 * 8, MakeLaLeaf(0x8005A000ULL, LA_V | LA_P | LA_D | LA_W | LA_PLV3 | LA_MAT_NC));
    ram.Write64(pt + 1 * 8, MakeLaLeaf(0x8005B000ULL, LA_V | LA_P | LA_D | LA_W | LA_PLV3 | LA_MAT_IO));

    ram.Write64(0x8005A000ULL, 0x1A64000000000001ULL);
    ram.Write64(0x8005B000ULL, 0x1A64000000000002ULL);

    EmitTrapHandler(&ram, kResultPa + 0x400, true);
    RvAsm a(&ram, kResetPa);
    a.EmitPmpAllowAll();
    a.Li32(1, static_cast<uint32_t>(kTrapMPa));
    a.Csrrw(0, CSR_MTVEC, 1);
    a.Li64(1, (1ULL << 62) | (1ULL << 61));
    a.Csrrw(0, CSR_MENVCFG, 1);
    a.Li64(1, static_cast<uint64_t>(pwcl));
    a.Csrrw(0, CSR_HPTW_LA_PWC, 1);
    a.Li64(1, MakeHptwCfg(5 /*LA64*/));
    a.Csrrw(0, CSR_HPTW_CFG, 1);
    a.Li64(1, (8ULL << 60) | (8ULL << 44) | (d2 >> 12));
    a.Csrrw(0, CSR_SATP, 1);
    a.SfenceVma();
    a.Li32(1, static_cast<uint32_t>(kCodePa));
    a.Csrrw(0, CSR_MEPC, 1);
    a.Li32(1, (1u << 11) | (1u << 18)); // MPP=S, SUM=1 (PAN=0 for ARM_AP_USRW TTBR0 load)
    a.Csrrw(0, CSR_MSTATUS, 1);
    a.Mret();

    RvAsm s(&ram, kCodePa);
    s.Li32(10, static_cast<uint32_t>(kResultPa));
    s.Li32(11, 0x40000000u); s.Ld(12, 11, 0); s.Sd(12, 10, 0);
    s.Li32(11, 0x40001000u); s.Ld(12, 11, 0); s.Sd(12, 10, 8);
    s.Ecall();

    SimOpts opts;
    opts.pbmt_watch_pa_a = 0x8005A000ULL;
    opts.pbmt_watch_pa_b = 0x8005B000ULL;
    auto res = RunCoreSim(&ram, opts);
    Check(res.halted && res.tohost == 1, "T3d: LoongArch64 PWCL/PWCH completed");
    CheckEq(ram.Read64(kResultPa + 0), 0x1A64000000000001ULL, "T3d: LA64 MAT_NC load");
    CheckEq(ram.Read64(kResultPa + 8), 0x1A64000000000002ULL, "T3d: LA64 MAT_IO load");
    CheckEq(res.pbmt_seen_a, 1u, "T3d: Live dmem_req_pbmt_o == 1 (NC) from LA64 MAT_NC");
    CheckEq(res.pbmt_seen_b, 2u, "T3d: Live dmem_req_pbmt_o == 2 (IO) from LA64 MAT_IO");
  }

  // --- T3e: V=1 Two-Stage min_pg_sz(VS=2M, G=4K) Clamping ---
  {
    SparseRam ram;
    // VS-stage (Sv48):
    //   - Identity 1G at VA 0x8000_0000 -> GPA 0x8000_0000
    //   - 2M superpage at VA 0x0040_0000 -> GPA 0x0040_0000
    // G-stage (Sv48x4, 16KB aligned root):
    //   - Identity 1G at GPA 0x8000_0000 -> HPA 0x8000_0000 (U=1!)
    //   - ONLY 4K page at GPA 0x0040_0000 -> HPA 0x8040_0000 (GPA 0x0040_1000 UNMAPPED!)
    const uint64_t g_l3 = 0x80100000ULL, g_l2 = 0x80104000ULL, g_l1 = 0x80108000ULL, g_l0 = 0x8010C000ULL;
    const uint64_t v_l3 = 0x80110000ULL, v_l2 = 0x80114000ULL, v_l1 = 0x80118000ULL;
    const uint64_t fl_g = RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D;
    const uint64_t fl_v = RV_V | RV_R | RV_W | RV_X | RV_A | RV_D;

    ram.Write64(g_l3 + 0 * 8, MakeRvPte(g_l2, RV_V));
    ram.Write64(g_l2 + 2 * 8, MakeRvPte(0x80000000ULL, fl_g)); // 1G identity for VS code/tables/result
    ram.Write64(g_l2 + 0 * 8, MakeRvPte(g_l1, RV_V));
    ram.Write64(g_l1 + 2 * 8, MakeRvPte(g_l0, RV_V));
    ram.Write64(g_l0 + 0 * 8, MakeRvPte(0x80400000ULL, fl_g)); // ONLY +0K mapped; +4K is 0 (UNMAPPED!)

    ram.Write64(v_l3 + 0 * 8, MakeRvPte(v_l2, RV_V));
    ram.Write64(v_l2 + 2 * 8, MakeRvPte(0x80000000ULL, fl_v)); // 1G identity
    ram.Write64(v_l2 + 0 * 8, MakeRvPte(v_l1, RV_V));
    ram.Write64(v_l1 + 2 * 8, MakeRvPte(0x00400000ULL, RV_V | RV_R | RV_W | RV_A | RV_D)); // 2M VS superpage!

    ram.Write64(0x80400000ULL, 0xC1A0000000002400ULL);
    ram.Write64(0x80401000ULL, 0xBAD000000000BAD0ULL);

    const uint64_t kTrapLog = kResultPa + 0x400;
    EmitTrapHandler(&ram, kTrapLog, true);
    RvAsm a(&ram, kResetPa);
    a.EmitPmpAllowAll();
    a.Li32(1, static_cast<uint32_t>(kTrapMPa));
    a.Csrrw(0, CSR_MTVEC, 1);
    a.Li64(1, (9ULL << 60) | (1ULL << 44) | (g_l3 >> 12)); // Sv48x4, VMID=1
    a.Csrrw(0, CSR_HGATP, 1);
    a.Li64(1, (9ULL << 60) | (1ULL << 44) | (v_l3 >> 12)); // Sv48, ASID=1
    a.Csrrw(0, CSR_VSATP, 1);
    a.HfenceGvma();
    a.HfenceVvma();
    a.Li32(1, static_cast<uint32_t>(kCodePa));
    a.Csrrw(0, CSR_MEPC, 1);
    a.Li64(1, (1ULL << 39) | (1ULL << 11)); // MPV=1, MPP=S -> VS-mode!
    a.Csrrw(0, CSR_MSTATUS, 1);
    a.Mret();

    RvAsm vs(&ram, kCodePa);
    vs.Li32(10, static_cast<uint32_t>(kResultPa));
    vs.Li32(11, 0x00400000u);
    vs.Ld(12, 11, 0); // MUST succeed (+0K, clamped to 4K!)
    vs.Sd(12, 10, 0);
    vs.Li32(13, 0x00401000u);
    vs.Ld(14, 13, 0); // +4K inside 2M VS superpage -> MUST fault Load Guest-Page Fault (21)!
    vs.Ecall();

    SimOpts opts;
    auto res = RunCoreSim(&ram, opts);
    Check(res.halted && res.tohost == 1, "T3e: V=1 min_pg_sz(2M VS, 4K G) clamping completed");
    CheckEq(ram.Read64(kResultPa + 0), 0xC1A0000000002400ULL, "T3e: +0K page translated cleanly");
    CheckEq(ram.Read64(kTrapLog + 0), 1ULL, "T3e: +4K unmapped GPA triggered exact 1 fault (NO 2M false TLB hit!)");
    CheckEq(ram.Read64(kTrapLog + 64 + 0),  21ULL, "T3e: +4K fault cause == Load Guest-Page Fault (21)");
    CheckEq(ram.Read64(kTrapLog + 64 + 24), 0x00401000ULL >> 2, "T3e: +4K fault exact mtval2 == GPA >> 2");
  }
}

// ============================================================================
// Test 4: Live Svadu CAS Atomicity under PA-matched & Broadcast Snoop (cache_en=1)
// ============================================================================
void Test4_SvaduCasSnoopThroughMmuV31() {
  std::printf("[T4] Svadu CAS Atomicity (PA-matched & broadcast snoop_inv_all_i=1, V=0 D/I & V=1 G, cache_en=1)...\n");

  // T4a (V=0 DTLB PA-matched) & T4b (V=0 DTLB broadcast snoop_inv_all_i=1)
  for (int mode = 0; mode < 2; ++mode) {
    const bool bcast = (mode == 1);
    SparseRam ram;
    const uint64_t l3 = 0x80100000ULL, l2 = 0x80104000ULL, l1 = 0x80108000ULL, l0 = 0x8010C000ULL;
    const uint64_t fl = RV_V | RV_R | RV_W | RV_X | RV_A | RV_D;
    ram.Write64(l3 + 0 * 8, MakeRvPte(l2, RV_V));
    ram.Write64(l2 + 2 * 8, MakeRvPte(0x80000000ULL, fl)); // 1G identity
    ram.Write64(l2 + 0 * 8, MakeRvPte(l1, RV_V));
    ram.Write64(l1 + 0 * 8, MakeRvPte(l0, RV_V));
    // Target VA 0x0005_0000 -> initially PA 0x80050000 with A=0 (triggers Svadu CAS!)
    const uint64_t pte_pa = l0 + 0x50 * 8;
    ram.Write64(pte_pa, MakeRvPte(0x80050000ULL, RV_V | RV_R | RV_W)); // A=0, D=0!
    // Peer replaces PTE during CAS window with PA 0x80054000 (A=1, D=1)
    const uint64_t peer_pte = MakeRvPte(0x80054000ULL, RV_V | RV_R | RV_W | RV_A | RV_D);
    ram.Write64(0x80050000ULL, 0x01D0000000000001ULL);
    ram.Write64(0x80054000ULL, 0xFEE0000000000002ULL);

    EmitTrapHandler(&ram, kResultPa + 0x400, true);
    RvAsm a(&ram, kResetPa);
    a.EmitPmpAllowAll();
    a.Li32(1, static_cast<uint32_t>(kTrapMPa));
    a.Csrrw(0, CSR_MTVEC, 1);
    a.Li64(1, 1ULL << 61); // menvcfg.ADUE=1
    a.Csrrw(0, CSR_MENVCFG, 1);
    a.Li64(1, (9ULL << 60) | (10ULL << 44) | (l3 >> 12));
    a.Csrrw(0, CSR_SATP, 1);
    a.SfenceVma();
    a.Li32(1, static_cast<uint32_t>(kCodePa));
    a.Csrrw(0, CSR_MEPC, 1);
    a.Li32(1, (1u << 11) | (1u << 18)); // MPP=S, SUM=1 (PAN=0 for ARM_AP_USRW TTBR0 load)
    a.Csrrw(0, CSR_MSTATUS, 1);
    a.Mret();

    RvAsm s(&ram, kCodePa);
    s.Li32(10, static_cast<uint32_t>(kResultPa));
    s.Li32(11, 0x00050000u);
    s.Ld(12, 11, 0);
    s.Sd(12, 10, 0);
    s.Ecall();

    SimOpts opts;
    opts.snoop_on_v0_upd     = true;
    opts.snoop_use_all       = bcast;
    opts.snoop_target_pte_pa = pte_pa;
    opts.snoop_peer_pte_val  = peer_pte;
    auto res = RunCoreSim(&ram, opts);
    const std::string tag = bcast ? "T4b(V=0 DTLB bcast)" : "T4a(V=0 DTLB PA-match)";
    Check(res.halted && res.tohost == 1, tag + ": completed cleanly");
    Check(res.snoop_injected, tag + ": snoop injected during Svadu CAS");
    Check(!res.cas_clobbered_peer, tag + ": CAS aborted cleanly (0 peer clobber)");
    CheckEq(ram.Read64(pte_pa), peer_pte, tag + ": peer PTE preserved intact");
    CheckEq(ram.Read64(kResultPa + 0), 0xFEE0000000000002ULL, tag + ": restarted walk observed peer mapping");
  }

  // T4c: V=0 ITLB A=0 + broadcast snoop_inv_all_i=1 through unified u_mmu_v31
  {
    SparseRam ram;
    const uint64_t l3 = 0x80100000ULL, l2 = 0x80104000ULL, l1 = 0x80108000ULL, l0 = 0x8010C000ULL;
    const uint64_t fl = RV_V | RV_R | RV_W | RV_X | RV_A | RV_D;
    ram.Write64(l3 + 0 * 8, MakeRvPte(l2, RV_V));
    ram.Write64(l2 + 2 * 8, MakeRvPte(0x80000000ULL, fl)); // 1G identity for result
    ram.Write64(l2 + 0 * 8, MakeRvPte(l1, RV_V));
    ram.Write64(l1 + 0 * 8, MakeRvPte(l0, RV_V));
    // Target fetch VA 0x0004_0000: initially PA 0x80040000 with A=0; peer updates to PA 0x80044000 with A=1
    const uint64_t pte_pa = l0 + 0x40 * 8;
    ram.Write64(pte_pa, MakeRvPte(0x80040000ULL, RV_V | RV_R | RV_X)); // A=0!
    const uint64_t peer_pte = MakeRvPte(0x80044000ULL, RV_V | RV_R | RV_X | RV_A);
    {
      RvAsm old_c(&ram, 0x80040000ULL);
      old_c.Li32(10, static_cast<uint32_t>(kResultPa));
      old_c.Li32(11, 0xBAD01111u);
      old_c.Sd(11, 10, 0);
      old_c.Ecall();
    }
    {
      RvAsm new_c(&ram, 0x80044000ULL);
      new_c.Li32(10, static_cast<uint32_t>(kResultPa));
      new_c.Li32(11, 0x600D2222u);
      new_c.Sd(11, 10, 0);
      new_c.Ecall();
    }

    EmitTrapHandler(&ram, kResultPa + 0x400, true);
    RvAsm a(&ram, kResetPa);
    a.EmitPmpAllowAll();
    a.Li32(1, static_cast<uint32_t>(kTrapMPa));
    a.Csrrw(0, CSR_MTVEC, 1);
    a.Li64(1, 1ULL << 61); // menvcfg.ADUE=1
    a.Csrrw(0, CSR_MENVCFG, 1);
    a.Li64(1, (9ULL << 60) | (11ULL << 44) | (l3 >> 12));
    a.Csrrw(0, CSR_SATP, 1);
    a.SfenceVma();
    a.Li32(1, 0x00040000u); // Jump to VA 0x0004_0000 (ITLB walk with A=0!)
    a.Csrrw(0, CSR_MEPC, 1);
    a.Li32(1, 1u << 11);
    a.Csrrw(0, CSR_MSTATUS, 1);
    a.Mret();

    SimOpts opts;
    opts.snoop_on_v0_upd     = true;
    opts.snoop_use_all       = true;
    opts.snoop_target_pte_pa = pte_pa;
    opts.snoop_peer_pte_val  = peer_pte;
    auto res = RunCoreSim(&ram, opts);
    Check(res.halted && res.tohost == 1, "T4c(V=0 ITLB bcast): completed cleanly");
    Check(res.snoop_injected, "T4c(V=0 ITLB bcast): snoop injected during I-channel Svadu CAS");
    Check(!res.cas_clobbered_peer, "T4c(V=0 ITLB bcast): I-channel CAS aborted cleanly (0 peer clobber)");
    CheckEq(ram.Read64(pte_pa), peer_pte, "T4c(V=0 ITLB bcast): peer PTE preserved intact");
    CheckEq(ram.Read64(kResultPa + 0), 0x600D2222ULL, "T4c(V=0 ITLB bcast): fetch executed peer page");
  }

  // T4d: V=1 G-stage A=0 + broadcast snoop_inv_all_i=1 through unified u_mmu_v31
  {
    SparseRam ram;
    const uint64_t g_l3 = 0x80100000ULL, g_l2 = 0x80104000ULL, g_l1 = 0x80108000ULL, g_l0 = 0x8010C000ULL;
    const uint64_t fl_g = RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D;
    ram.Write64(g_l3 + 0 * 8, MakeRvPte(g_l2, RV_V));
    ram.Write64(g_l2 + 2 * 8, MakeRvPte(0x80000000ULL, fl_g)); // 1G identity for VS code/result
    ram.Write64(g_l2 + 0 * 8, MakeRvPte(g_l1, RV_V));
    ram.Write64(g_l1 + 0 * 8, MakeRvPte(g_l0, RV_V));
    const uint64_t gpte_pa  = g_l0 + 0x50 * 8;
    ram.Write64(gpte_pa, MakeRvPte(0x80050000ULL, RV_V | RV_R | RV_W | RV_U)); // A=0 in G-stage!
    const uint64_t peer_gpte = MakeRvPte(0x80054000ULL, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D);
    ram.Write64(0x80050000ULL, 0x01D0999900000001ULL);
    ram.Write64(0x80054000ULL, 0xFEE0999900000002ULL);

    EmitTrapHandler(&ram, kResultPa + 0x400, true);
    RvAsm a(&ram, kResetPa);
    a.EmitPmpAllowAll();
    a.Li32(1, static_cast<uint32_t>(kTrapMPa));
    a.Csrrw(0, CSR_MTVEC, 1);
    a.Li64(1, 1ULL << 61); // menvcfg.ADUE=1
    a.Csrrw(0, CSR_MENVCFG, 1);
    a.Csrrw(0, CSR_HENVCFG, 1);
    a.Li64(1, (9ULL << 60) | (2ULL << 44) | (g_l3 >> 12)); // Sv48x4
    a.Csrrw(0, CSR_HGATP, 1);
    a.Csrrw(0, CSR_VSATP, 0); // VS=Bare, G=Sv48x4
    a.HfenceGvma();
    a.Li32(1, static_cast<uint32_t>(kCodePa));
    a.Csrrw(0, CSR_MEPC, 1);
    a.Li64(1, (1ULL << 39) | (1ULL << 11)); // MPV=1, MPP=S
    a.Csrrw(0, CSR_MSTATUS, 1);
    a.Mret();

    RvAsm vs(&ram, kCodePa);
    vs.Li32(10, static_cast<uint32_t>(kResultPa));
    vs.Li32(11, 0x00050000u);
    vs.Ld(12, 11, 0);
    vs.Sd(12, 10, 0);
    vs.Ecall();

    SimOpts opts;
    opts.snoop_on_v0_upd     = true;
    opts.snoop_use_all       = true;
    opts.snoop_target_pte_pa = gpte_pa;
    opts.snoop_peer_pte_val  = peer_gpte;
    auto res = RunCoreSim(&ram, opts);
    Check(res.halted && res.tohost == 1, "T4d(V=1 G-walk bcast): completed cleanly");
    Check(res.snoop_injected, "T4d(V=1 G-walk bcast): snoop injected during G-stage Svadu CAS");
    Check(!res.cas_clobbered_peer, "T4d(V=1 G-walk bcast): G-stage CAS aborted cleanly (0 peer clobber)");
    CheckEq(ram.Read64(gpte_pa), peer_gpte, "T4d(V=1 G-walk bcast): peer G-PTE preserved intact");
    CheckEq(ram.Read64(kResultPa + 0), 0xFEE0999900000002ULL, "T4d(V=1 G-walk bcast): restarted walk observed peer HPA");
  }
}

// ============================================================================
// Test 5: Live PIPE_MUL_4S=1 + FP80_EN=1 (PIPE_FMA_DEEP=1) Core Sanity
// ============================================================================
void Test5_PipeMul4sAndFp80CoreSanity() {
  std::printf("[T5] Live PIPE_MUL_4S=1 (MUL/MULH*/MULW/MAC/DIV) + FP80_EN=1 (PIPE_FMA_DEEP=1) FP64/FP32/FP16...\n");

  SparseRam ram;
  RvAsm a(&ram, kResetPa);
  // Enable mstatus.FS = Initial (1 << 13)
  a.Li32(1, 1u << 13);
  a.Csrrs(0, CSR_MSTATUS, 1);
  a.Li32(10, static_cast<uint32_t>(kResultPa));

  // --- T5a: PIPE_MUL_4S=1 back-to-back dependent & independent MDU chains ---
  const int64_t  sa = 0x7FFFFFFFFFFFFFFFULL;
  const int64_t  sb = static_cast<int64_t>(0x8000000000000001ULL);
  const uint64_t ua = static_cast<uint64_t>(sa);
  const uint64_t ub = static_cast<uint64_t>(sb);
  const __int128 prod_ss = static_cast<__int128>(sa) * static_cast<__int128>(sb);
  const __int128 prod_su = static_cast<__int128>(sa) * static_cast<unsigned __int128>(ub);
  const unsigned __int128 prod_uu = static_cast<unsigned __int128>(ua) * static_cast<unsigned __int128>(ub);

  a.Li64(1, ua);
  a.Li64(2, ub);
  a.Mul(3, 1, 2);
  a.Mulh(4, 1, 2);
  a.Mulhsu(5, 1, 2);
  a.Mulhu(6, 1, 2);
  a.Mulw(7, 1, 2);
  // Dependent back-to-back MAC chain (4 iterations)
  a.Li64(8, 0x123456789ULL);
  a.Li64(9, 0x987654321ULL);
  a.Addi(11, 0, 7);
  uint64_t mac_acc = 7ULL;
  for (int k = 0; k < 4; ++k) {
    a.Mul(12, 8, 9);
    a.Add(11, 11, 12);
    a.Mul(8, 11, 9);
    const uint64_t p = (k == 0 ? 0x123456789ULL : 0ULL);
    (void)p;
  }
  // Compute exact golden for the 4-step dependent chain
  {
    uint64_t r8 = 0x123456789ULL, r9 = 0x987654321ULL, r11 = 7ULL;
    for (int k = 0; k < 4; ++k) {
      uint64_t r12 = r8 * r9;
      r11 = r11 + r12;
      r8  = r11 * r9;
    }
    mac_acc = r8 ^ r11;
  }
  a.Xor(13, 8, 11);

  // DIV / DIVU / REM / REMU / edge cases (INT64_MIN / -1, div by 0)
  a.Li64(14, 0x8000000000000000ULL);
  a.Addi(15, 0, -1);
  a.Div(16, 14, 15);  // INT64_MIN / -1 == INT64_MIN
  a.Rem(17, 14, 15);  // INT64_MIN % -1 == 0
  a.Divu(18, 14, 0);  // x / 0 == -1
  a.Remu(19, 14, 0);  // x % 0 == x
  a.Li32(20, 1000003u);
  a.Li32(21, 97u);
  a.Divw(22, 20, 21); // 10309
  a.Remw(23, 20, 21); // 30

  a.Sd(3,  10, 0);
  a.Sd(4,  10, 8);
  a.Sd(5,  10, 16);
  a.Sd(6,  10, 24);
  a.Sd(7,  10, 32);
  a.Sd(13, 10, 40);
  a.Sd(16, 10, 48);
  a.Sd(17, 10, 56);
  a.Sd(18, 10, 64);
  a.Sd(19, 10, 72);
  a.Sd(22, 10, 80);
  a.Sd(23, 10, 88);

  // --- T5b: FP80_EN=1 (PIPE_FMA_DEEP=1) FP64 / FP32 / FP16 (Zfhmin) ---
  a.Csrrw(0, CSR_FCSR, 0); // RNE, clear fflags
  // FP64: 1.5 * 2.5 + 0.25 = 4.0; sqrt(4.0) = 2.0; 7.0 / 2.0 = 3.5; 3.5 + 1.5 = 5.0 (all exact!)
  a.Li64(1, 0x3FF8000000000000ULL); a.FmvDX(1, 1); // f1 = 1.5
  a.Li64(2, 0x4004000000000000ULL); a.FmvDX(2, 2); // f2 = 2.5
  a.Li64(3, 0x3FD0000000000000ULL); a.FmvDX(3, 3); // f3 = 0.25
  a.Li64(4, 0x401C000000000000ULL); a.FmvDX(4, 4); // f4 = 7.0
  a.FmaddD(5, 1, 2, 3); // f5 = 4.0 (0x4010_0000_0000_0000)
  a.FsqrtD(6, 5);       // f6 = 2.0 (0x4000_0000_0000_0000)
  a.FdivD(7, 4, 6);     // f7 = 3.5 (0x400C_0000_0000_0000)
  a.FaddD(8, 7, 1);     // f8 = 5.0 (0x4014_0000_0000_0000)
  a.FmulD(9, 8, 2);     // f9 = 12.5 (0x4029_0000_0000_0000)
  a.FmvXD(24, 5); a.Sd(24, 10, 96);
  a.FmvXD(24, 6); a.Sd(24, 10, 104);
  a.FmvXD(24, 7); a.Sd(24, 10, 112);
  a.FmvXD(24, 9); a.Sd(24, 10, 120);

  // FP32: fmadd.s(1.5f, 3.0f, 0.5f) = 5.0f; fdiv.s(15.0f, 5.0f) = 3.0f; fsqrt.s(9.0f) = 3.0f
  a.Li32(1, 0x3FC00000u); a.FmvWX(10, 1); // f10 = 1.5f
  a.Li32(2, 0x40400000u); a.FmvWX(11, 2); // f11 = 3.0f
  a.Li32(3, 0x3F000000u); a.FmvWX(12, 3); // f12 = 0.5f
  a.Li32(4, 0x41700000u); a.FmvWX(13, 4); // f13 = 15.0f
  a.FmaddS(14, 10, 11, 12); // f14 = 5.0f (0x40A00000)
  a.FdivS(15, 13, 14);      // f15 = 3.0f (0x40400000)
  a.FmulS(16, 15, 11);      // f16 = 9.0f (0x41100000)
  a.FsqrtS(17, 16);         // f17 = 3.0f (0x40400000)
  a.FmvXW(24, 14); a.Sd(24, 10, 128);
  a.FmvXW(24, 17); a.Sd(24, 10, 136);

  // FP16 (Zfhmin): fcvt.h.s(5.0f -> 0x4500), fcvt.s.h(0x4500 -> 5.0f), fcvt.h.d(12.5 -> 0x4A40), fcvt.d.h(0x4A40 -> 12.5)
  a.FcvtHS(18, 14); // 5.0h = 0x4500
  a.FmvXH(24, 18); a.Sd(24, 10, 144);
  a.FcvtSH(19, 18); // 5.0f = 0x40A00000
  a.FmvXW(24, 19); a.Sd(24, 10, 152);
  a.FcvtHD(20, 9);  // 12.5h = 0x4A40
  a.FmvXH(24, 20); a.Sd(24, 10, 160);
  a.FcvtDH(21, 20); // 12.5d = 0x4029_0000_0000_0000
  a.FmvXD(24, 21); a.Sd(24, 10, 168);

  // Verify exact 0 fflags for all exact ops above, then do 1.0 / 3.0 -> NX=1!
  a.Csrrs(25, CSR_FFLAGS, 0); a.Sd(25, 10, 176);
  a.Li64(1, 0x3FF0000000000000ULL); a.FmvDX(22, 1); // 1.0
  a.Li64(2, 0x4008000000000000ULL); a.FmvDX(23, 2); // 3.0
  a.FdivD(24, 22, 23); // 0x3FD5555555555555, NX=1
  a.FmvXD(26, 24); a.Sd(26, 10, 184);
  a.Csrrs(25, CSR_FFLAGS, 0); a.Sd(25, 10, 192);

  a.EmitFlushAndExit(kResultPa, 16, 1);

  SimOpts opts;
  auto res = RunCoreSim(&ram, opts);
  Check(res.halted && res.tohost == 1, "T5: PIPE_MUL_4S=1 + FP80_EN=1 sanity completed");
  CheckEq(ram.Read64(kResultPa + 0),  static_cast<uint64_t>(prod_ss),        "T5a: MUL");
  CheckEq(ram.Read64(kResultPa + 8),  static_cast<uint64_t>(prod_ss >> 64),  "T5a: MULH");
  CheckEq(ram.Read64(kResultPa + 16), static_cast<uint64_t>(prod_su >> 64),  "T5a: MULHSU");
  CheckEq(ram.Read64(kResultPa + 24), static_cast<uint64_t>(prod_uu >> 64),  "T5a: MULHU");
  CheckEq(ram.Read64(kResultPa + 32), static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(static_cast<uint32_t>(ua) * static_cast<uint32_t>(ub)))), "T5a: MULW");
  CheckEq(ram.Read64(kResultPa + 40), mac_acc,                               "T5a: 4-step dependent PIPE_MUL_4S MAC chain");
  CheckEq(ram.Read64(kResultPa + 48), 0x8000000000000000ULL,                 "T5a: DIV INT64_MIN / -1");
  CheckEq(ram.Read64(kResultPa + 56), 0ULL,                                  "T5a: REM INT64_MIN % -1");
  CheckEq(ram.Read64(kResultPa + 64), 0xFFFFFFFFFFFFFFFFULL,                 "T5a: DIVU / 0");
  CheckEq(ram.Read64(kResultPa + 72), 0x8000000000000000ULL,                 "T5a: REMU % 0");
  CheckEq(ram.Read64(kResultPa + 80), 10309ULL,                              "T5a: DIVW 1000003 / 97");
  CheckEq(ram.Read64(kResultPa + 88), 30ULL,                                 "T5a: REMW 1000003 % 97");

  CheckEq(ram.Read64(kResultPa + 96),  0x4010000000000000ULL, "T5b: FP64 FMADD.D (PIPE_FMA_DEEP=1)");
  CheckEq(ram.Read64(kResultPa + 104), 0x4000000000000000ULL, "T5b: FP64 FSQRT.D");
  CheckEq(ram.Read64(kResultPa + 112), 0x400C000000000000ULL, "T5b: FP64 FDIV.D");
  CheckEq(ram.Read64(kResultPa + 120), 0x4029000000000000ULL, "T5b: FP64 FADD.D + FMUL.D");
  CheckEq(ram.Read64(kResultPa + 128), 0x0000000040A00000ULL, "T5b: FP32 FMADD.S");
  CheckEq(ram.Read64(kResultPa + 136), 0x0000000040400000ULL, "T5b: FP32 FDIV.S + FMUL.S + FSQRT.S");
  CheckEq(ram.Read64(kResultPa + 144), 0x0000000000004500ULL, "T5b: FP16 FCVT.H.S (5.0)");
  CheckEq(ram.Read64(kResultPa + 152), 0x0000000040A00000ULL, "T5b: FP16 FCVT.S.H (5.0)");
  CheckEq(ram.Read64(kResultPa + 160), 0x0000000000004A40ULL, "T5b: FP16 FCVT.H.D (12.5)");
  CheckEq(ram.Read64(kResultPa + 168), 0x4029000000000000ULL, "T5b: FP16 FCVT.D.H (12.5)");
  CheckEq(ram.Read64(kResultPa + 176), 0ULL,                  "T5b: Exact ops fflags == 0");
  CheckEq(ram.Read64(kResultPa + 184), 0x3FD5555555555555ULL, "T5b: FP64 FDIV.D 1.0/3.0 exact RNE");
  CheckEq(ram.Read64(kResultPa + 192), 1ULL,                  "T5b: FP64 FDIV.D 1.0/3.0 fflags == NX(1)");
}

// ============================================================================
// Test 6: Permanent Regressions for All 8 Round-1 Red-Team Findings
//         (P0-1..3, P1-1..4, P2-1) on Pure Top-Level Vw4_chimera_mpu_top
// ============================================================================
void EmitTrapLogAndExit(SparseRam* ram) {
  RvAsm t(ram, kTrapMPa);
  t.Li32(28, static_cast<uint32_t>(kResultPa));
  t.Csrrs(29, CSR_MCAUSE, 0); t.Sd(29, 28, 0);
  t.Csrrs(29, CSR_MEPC,   0); t.Sd(29, 28, 8);
  t.Csrrs(29, CSR_MTVAL,  0); t.Sd(29, 28, 16);
  t.Csrrs(29, CSR_MTVAL2, 0); t.Sd(29, 28, 24);
  t.Sd(10, 28, 32);
  t.Sd(11, 28, 40);
  t.Sd(12, 28, 48);
  t.Sd(13, 28, 56);
  t.EmitFlushAndExit(kResultPa, 4, 1);
}

void MapSv48Page(SparseRam* ram, uint64_t va, uint64_t pa, uint64_t flags,
                 uint64_t l3, uint64_t l2, uint64_t l1, uint64_t l0) {
  ram->Write64(l3 + ((va >> 39) & 0x1FFULL) * 8, MakeRvPte(l2, RV_V));
  ram->Write64(l2 + ((va >> 30) & 0x1FFULL) * 8, MakeRvPte(l1, RV_V));
  ram->Write64(l1 + ((va >> 21) & 0x1FFULL) * 8, MakeRvPte(l0, RV_V));
  ram->Write64(l0 + ((va >> 12) & 0x1FFULL) * 8, MakeRvPte(pa, flags));
}

void MapSv57x4Page(SparseRam* ram, uint64_t gpa, uint64_t hpa, uint64_t flags,
                   uint64_t l4, uint64_t l3, uint64_t l2, uint64_t l1, uint64_t l0) {
  ram->Write64(l4 + ((gpa >> 48) & 0x7FFULL) * 8, MakeRvPte(l3, RV_V));
  ram->Write64(l3 + ((gpa >> 39) & 0x1FFULL) * 8, MakeRvPte(l2, RV_V));
  ram->Write64(l2 + ((gpa >> 30) & 0x1FFULL) * 8, MakeRvPte(l1, RV_V));
  ram->Write64(l1 + ((gpa >> 21) & 0x1FFULL) * 8, MakeRvPte(l0, RV_V));
  ram->Write64(l0 + ((gpa >> 12) & 0x1FFULL) * 8, MakeRvPte(hpa, flags));
}

void Test6_RedTeamR1Regressions() {
  std::printf("[T6] Round-1 Red-Team Permanent Regressions (P0-1..3, P1-1..4, P2-1)...\n");

  constexpr uint64_t kL3 = 0x80100000ULL, kL2 = 0x80104000ULL;
  constexpr uint64_t kL1 = 0x80108000ULL, kL0 = 0x8010C000ULL;
  constexpr uint64_t kCodeVa = 0x0000000000040000ULL;
  constexpr uint64_t kDataVa = 0x0000000000050000ULL;
  constexpr uint64_t kData2Pa = 0x80054000ULL;
  constexpr uint64_t kSecretPa = 0x80050800ULL;
  constexpr uint64_t kSecretVal = 0xDEAD5EC0DE112233ULL;

  // --- T6.1a (P0-1): Non-uniform 4K PMP boundary blocks speculative L8 & traps cause=5 ---
  {
    SparseRam ram;
    EmitTrapLogAndExit(&ram);
    MapSv48Page(&ram, kCodeVa, kCodePa, RV_V | RV_R | RV_X | RV_A, kL3, kL2, kL1, kL0);
    MapSv48Page(&ram, 0x48000ULL, 0x80048000ULL, RV_V | RV_R | RV_W | RV_A | RV_D, kL3, kL2, kL1, kL0);
    MapSv48Page(&ram, kDataVa, 0x80050000ULL, RV_V | RV_R | RV_W | RV_A | RV_D, kL3, kL2, kL1, kL0);
    ram.Write64(0x80048000ULL, 0x1111222233334444ULL);
    ram.Write64(0x80050000ULL, 0xAAAA0000BBBB0000ULL);
    ram.Write64(kSecretPa, kSecretVal);

    RvAsm m(&ram, kResetPa);
    m.Li32(1, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 1);
    // PMP TOR: [0, 0x80050800)=RWX(0x0F), [0x80050800, 0x80051000)=DENY(0x08), [0x80051000, inf)=RWX(0x0F)
    m.Li64(1, 0x80050800ULL >> 2); m.Csrrw(0, CSR_PMPADDR0, 1);
    m.Li64(1, 0x80051000ULL >> 2); m.Csrrw(0, CSR_PMPADDR1, 1);
    m.Li64(1, 0x003FFFFFFFFFFFFFULL); m.Csrrw(0, CSR_PMPADDR2, 1);
    m.Li64(1, (0x0FULL << 16) | (0x08ULL << 8) | 0x0FULL); m.Csrrw(0, CSR_PMPCFG0, 1);
    m.Li64(1, (9ULL << 60) | (kL3 >> 12)); m.Csrrw(0, CSR_SATP, 1);
    m.SfenceVma();
    m.Li32(1, 1u << 11); m.Csrrw(0, CSR_MSTATUS, 1); // MPP=S
    m.Li64(1, kCodeVa); m.Csrrw(0, CSR_MEPC, 1);
    m.Mret();

    RvAsm s(&ram, kCodePa);
    s.Li64(10, kDataVa);
    s.Li64(11, 0x48000ULL);
    s.Li64(12, 0x7777ULL);
    for (int i = 0; i < 4; ++i) s.Ld(13, 11, 0); // Warm L8 on uniform 4K page
    s.Ld(13, 10, 0x00); // Allowed half of non-uniform 4K page
    s.Li64(14, kDataVa + 0x800ULL);
    s.Ld(12, 14, 0); // Denied half -> MUST trap cause=5 with 0 bus reads!
    s.Ecall();

    SimOpts opts;
    opts.watch_denied_pa_lo = 0x80050800ULL;
    opts.watch_denied_pa_hi = 0x80051000ULL;
    auto res = RunCoreSim(&ram, opts);
    Check(res.halted && res.tohost == 1, "T6.1a(P0-1): non-uniform 4K PMP boundary halted");
    CheckEq(ram.Read64(kResultPa + 0), 5ULL, "T6.1a(P0-1): denied half traps Load Access Fault (5)");
    CheckEq(ram.Read64(kResultPa + 16), kDataVa + 0x800ULL, "T6.1a(P0-1): exact mtval on denied half");
    CheckEq(ram.Read64(kResultPa + 48), 0x7777ULL, "T6.1a(P0-1): x12 untouched (no secret leak)");
    CheckEq(res.denied_bus_reads, 0ULL, "T6.1a(P0-1): ZERO speculative bus reads to PMP-denied half");
  }

  // --- T6.1b (P0-1): 2M superpage with 4K PMP hole blocks speculative L8 & traps cause=5 ---
  {
    SparseRam ram;
    EmitTrapLogAndExit(&ram);
    MapSv48Page(&ram, kCodeVa, kCodePa, RV_V | RV_R | RV_X | RV_A, kL3, kL2, kL1, kL0);
    // 2M superpage at VA 0x0020_0000 -> PA 0x8040_0000
    ram.Write64(kL1 + 1 * 8, MakeRvPte(0x80400000ULL, RV_V | RV_R | RV_W | RV_A | RV_D));
    ram.Write64(0x80470000ULL, 0x2222333344445555ULL);
    ram.Write64(0x80471000ULL, kSecretVal);

    RvAsm m(&ram, kResetPa);
    m.Li32(1, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 1);
    m.Li64(1, 0x80471000ULL >> 2); m.Csrrw(0, CSR_PMPADDR0, 1);
    m.Li64(1, 0x80472000ULL >> 2); m.Csrrw(0, CSR_PMPADDR1, 1);
    m.Li64(1, 0x003FFFFFFFFFFFFFULL); m.Csrrw(0, CSR_PMPADDR2, 1);
    m.Li64(1, (0x0FULL << 16) | (0x08ULL << 8) | 0x0FULL); m.Csrrw(0, CSR_PMPCFG0, 1);
    m.Li64(1, (9ULL << 60) | (kL3 >> 12)); m.Csrrw(0, CSR_SATP, 1);
    m.SfenceVma();
    m.Li32(1, 1u << 11); m.Csrrw(0, CSR_MSTATUS, 1);
    m.Li64(1, kCodeVa); m.Csrrw(0, CSR_MEPC, 1);
    m.Mret();

    RvAsm s(&ram, kCodePa);
    s.Li64(10, 0x00270000ULL);
    s.Li64(11, 0x00271000ULL);
    s.Li64(12, 0x8888ULL);
    for (int i = 0; i < 4; ++i) s.Ld(13, 10, 0); // Warm 2M superpage + L8 on allowed 4K sub-page
    s.Ld(12, 11, 0); // Denied 4K PMP hole inside 2M superpage!
    s.Ecall();

    SimOpts opts;
    opts.watch_denied_pa_lo = 0x80471000ULL;
    opts.watch_denied_pa_hi = 0x80472000ULL;
    auto res = RunCoreSim(&ram, opts);
    Check(res.halted && res.tohost == 1, "T6.1b(P0-1): 2M superpage PMP hole halted");
    CheckEq(ram.Read64(kResultPa + 0), 5ULL, "T6.1b(P0-1): 2M PMP hole traps Load Access Fault (5)");
    CheckEq(ram.Read64(kResultPa + 48), 0x8888ULL, "T6.1b(P0-1): x12 untouched on 2M PMP hole");
    CheckEq(res.denied_bus_reads, 0ULL, "T6.1b(P0-1): ZERO speculative bus reads to 2M PMP hole");
  }

  // --- T6.2 (P0-2): M-mode MPRV=1, MPV=1, MPP=S reads VS guest PA (ZERO V=0 host leak) ---
  {
    SparseRam ram;
    EmitTrapLogAndExit(&ram);
    constexpr uint64_t kVsL3 = 0x80120000ULL, kVsL2 = 0x80124000ULL;
    constexpr uint64_t kVsL1 = 0x80128000ULL, kVsL0 = 0x8012C000ULL;
    MapSv48Page(&ram, kDataVa, 0x80050000ULL, RV_V | RV_R | RV_W | RV_A | RV_D, kL3, kL2, kL1, kL0);
    MapSv48Page(&ram, kDataVa, kData2Pa,      RV_V | RV_R | RV_W | RV_A | RV_D, kVsL3, kVsL2, kVsL1, kVsL0);
    ram.Write64(0x80050000ULL, 0xB0575EC0DE112233ULL); // Host V=0 secret
    ram.Write64(kData2Pa,      0x60E57000CAFEBABEULL); // Guest V=1 data

    RvAsm m(&ram, kResetPa);
    m.EmitPmpAllowAll();
    m.Li32(1, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 1);
    m.Li64(1, (9ULL << 60) | (kL3 >> 12));   m.Csrrw(0, CSR_SATP, 1);
    m.Li64(1, (9ULL << 60) | (kVsL3 >> 12)); m.Csrrw(0, CSR_VSATP, 1);
    m.Csrrw(0, CSR_HGATP, 0);
    m.SfenceVma(); m.HfenceVvma(); m.HfenceGvma();
    m.Li64(20, kDataVa);
    // Warm V=0 L1-DTLB + L8 via MPRV=1, MPV=0, MPP=S
    m.Li64(1, (1ULL << 17) | (1ULL << 11)); m.Csrrw(0, CSR_MSTATUS, 1);
    m.Ld(10, 20, 0);
    m.Ld(10, 20, 0);
    // Immediately switch to MPRV=1, MPV=1, MPP=S (NO sfence!) -> MUST read VS guest PA!
    m.Li64(1, (1ULL << 39) | (1ULL << 17) | (1ULL << 11)); m.Csrrw(0, CSR_MSTATUS, 1);
    m.Ld(11, 20, 0);
    m.Csrrw(0, CSR_MSTATUS, 0); // Restore MPRV=0
    m.Li32(28, static_cast<uint32_t>(kResultPa));
    m.Sd(10, 28, 0);
    m.Sd(11, 28, 8);
    m.EmitFlushAndExit(kResultPa, 4, 1);

    auto res = RunCoreSim(&ram, SimOpts{});
    Check(res.halted && res.tohost == 1, "T6.2(P0-2): MPRV=1 MPV=0->1 transition completed");
    CheckEq(ram.Read64(kResultPa + 0), 0xB0575EC0DE112233ULL, "T6.2(P0-2): MPV=0 read host PA");
    CheckEq(ram.Read64(kResultPa + 8), 0x60E57000CAFEBABEULL, "T6.2(P0-2): MPV=1 read VS guest PA (0 host leak)");
  }

  // --- T6.3 (P0-3): MPRV=1, MPV=1, MPP=S uses henvcfg.PMM (never menvcfg.PMM) ---
  {
    // T6.3a: menvcfg.PMM=11, henvcfg.PMM=0 -> tagged MPRV+MPV load MUST fault cause=13!
    SparseRam ram;
    EmitTrapLogAndExit(&ram);
    MapSv48Page(&ram, kDataVa, 0x80050000ULL, RV_V | RV_R | RV_W | RV_A | RV_D, kL3, kL2, kL1, kL0);
    ram.Write64(0x80050000ULL, 0xFEEDFACECAFE1234ULL);

    RvAsm m(&ram, kResetPa);
    m.EmitPmpAllowAll();
    m.Li32(1, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 1);
    m.Li64(1, 3ULL << 32); m.Csrrw(0, CSR_MENVCFG, 1); // menvcfg.PMM=11
    m.Csrrw(0, CSR_HENVCFG, 0);                        // henvcfg.PMM=00!
    m.Li64(1, (9ULL << 60) | (kL3 >> 12)); m.Csrrw(0, CSR_VSATP, 1);
    m.Csrrw(0, CSR_HGATP, 0);
    m.HfenceVvma(); m.HfenceGvma();
    m.Li64(1, (1ULL << 39) | (1ULL << 17) | (1ULL << 11)); m.Csrrw(0, CSR_MSTATUS, 1);
    m.Li64(20, 0xAA55000000000000ULL | kDataVa);
    m.Ld(10, 20, 0); // MUST trap mcause=13!
    m.Csrrw(0, CSR_MSTATUS, 0);
    m.EmitFlushAndExit(kResultPa, 4, 2);

    auto res = RunCoreSim(&ram, SimOpts{});
    Check(res.halted && res.tohost == 1, "T6.3a(P0-3): MPRV+MPV menvcfg bleed check trapped cleanly");
    CheckEq(ram.Read64(kResultPa + 0), 13ULL, "T6.3a(P0-3): menvcfg.PMM did NOT bleed into MPV=1 (mcause=13)");
  }
  {
    // T6.3b: menvcfg.PMM=0, henvcfg.PMM=11, vsatp=Bare -> tagged MPRV+MPV Bare load succeeds!
    SparseRam ram;
    EmitTrapLogAndExit(&ram);
    ram.Write64(0x80050000ULL, 0xFEEDFACECAFE1234ULL);

    RvAsm m(&ram, kResetPa);
    m.EmitPmpAllowAll();
    m.Li32(1, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 1);
    m.Csrrw(0, CSR_MENVCFG, 0);
    m.Li64(1, 3ULL << 32); m.Csrrw(0, CSR_HENVCFG, 1); // henvcfg.PMM=11
    m.Csrrw(0, CSR_VSATP, 0);
    m.Csrrw(0, CSR_HGATP, 0);
    m.Li64(1, (1ULL << 39) | (1ULL << 17) | (1ULL << 11)); m.Csrrw(0, CSR_MSTATUS, 1);
    m.Li64(20, 0xAA55000000000000ULL | 0x80050000ULL);
    m.Ld(10, 20, 0);
    m.Csrrw(0, CSR_MSTATUS, 0);
    m.Li32(28, static_cast<uint32_t>(kResultPa));
    m.Sd(10, 28, 0);
    m.EmitFlushAndExit(kResultPa, 4, 1);

    auto res = RunCoreSim(&ram, SimOpts{});
    Check(res.halted && res.tohost == 1, "T6.3b(P0-3): MPRV+MPV henvcfg.PMM=11 Bare load completed");
    CheckEq(ram.Read64(kResultPa + 0), 0xFEEDFACECAFE1234ULL, "T6.3b(P0-3): henvcfg.PMM=11 masked Bare MPRV+MPV load");
  }

  // --- T6.4 (P1-1): V=1 vsatp=Bare + hgatp=Sv48x4 zero-extends bit-47=1 GPA (not sign-extends) ---
  {
    SparseRam ram;
    EmitTrapLogAndExit(&ram);
    constexpr uint64_t kHighGpa = 0x0000800000050000ULL; // bit 47 = 1!
    // Sv48x4 G-stage root (16 KiB aligned at 0x80100000, vpn3 = gpa[49:39] = 0x100 for kHighGpa!)
    ram.Write64(kL3 + ((kCodeVa >> 39) & 0x7FFULL) * 8, MakeRvPte(kL2, RV_V));
    ram.Write64(kL2 + ((kCodeVa >> 30) & 0x1FFULL) * 8, MakeRvPte(kL1, RV_V));
    ram.Write64(kL1 + ((kCodeVa >> 21) & 0x1FFULL) * 8, MakeRvPte(kL0, RV_V));
    ram.Write64(kL0 + ((kCodeVa >> 12) & 0x1FFULL) * 8, MakeRvPte(kCodePa, RV_V | RV_R | RV_X | RV_U | RV_A));
    constexpr uint64_t kHL2 = 0x80114000ULL, kHL1 = 0x80118000ULL, kHL0 = 0x8011C000ULL;
    ram.Write64(kL3 + ((kHighGpa >> 39) & 0x7FFULL) * 8, MakeRvPte(kHL2, RV_V));
    ram.Write64(kHL2 + ((kHighGpa >> 30) & 0x1FFULL) * 8, MakeRvPte(kHL1, RV_V));
    ram.Write64(kHL1 + ((kHighGpa >> 21) & 0x1FFULL) * 8, MakeRvPte(kHL0, RV_V));
    ram.Write64(kHL0 + ((kHighGpa >> 12) & 0x1FFULL) * 8, MakeRvPte(0x80050000ULL, RV_V | RV_R | RV_W | RV_U | RV_A | RV_D));

    RvAsm m(&ram, kResetPa);
    m.Li32(1, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 1);
    m.Li64(1, 0x80050800ULL >> 2); m.Csrrw(0, CSR_PMPADDR0, 1);
    m.Li64(1, 0x80051000ULL >> 2); m.Csrrw(0, CSR_PMPADDR1, 1);
    m.Li64(1, 0x003FFFFFFFFFFFFFULL); m.Csrrw(0, CSR_PMPADDR2, 1);
    m.Li64(1, (0x0FULL << 16) | (0x08ULL << 8) | 0x0FULL); m.Csrrw(0, CSR_PMPCFG0, 1);
    m.Li64(1, 3ULL << 32); m.Csrrw(0, CSR_HENVCFG, 1); // henvcfg.PMM=11
    m.Csrrw(0, CSR_VSATP, 0);                          // vsatp=Bare!
    m.Li64(1, (9ULL << 60) | (kL3 >> 12)); m.Csrrw(0, CSR_HGATP, 1); // Sv48x4
    m.HfenceGvma(); m.HfenceVvma();
    m.Li64(1, (1ULL << 39) | (1ULL << 11)); m.Csrrw(0, CSR_MSTATUS, 1);
    m.Li64(1, kCodeVa); m.Csrrw(0, CSR_MEPC, 1);
    m.Mret();

    RvAsm vs(&ram, kCodePa);
    vs.Li64(10, 0xAA00000000000000ULL | (kHighGpa + 0x800ULL));
    vs.Li32(11, 0x1234);
    vs.Sd(11, 10, 0); // Store Access Fault (7) at PMP -> mtval MUST be zero-extended 0x0000800000050800!
    vs.Ecall();

    auto res = RunCoreSim(&ram, SimOpts{});
    Check(res.halted && res.tohost == 1, "T6.4(P1-1): V=1 vsatp=Bare+hgatp=Sv48x4 fault completed");
    CheckEq(ram.Read64(kResultPa + 0), 7ULL, "T6.4(P1-1): PMP Store Access Fault (cause=7)");
    CheckEq(ram.Read64(kResultPa + 16), kHighGpa + 0x800ULL, "T6.4(P1-1): mtval zero-extended (not 0xFFFF8000...)");
  }

  // --- T6.5 (P1-2): Zicfiss sspush/sspopchk Bare-mode tagged ssp under senvcfg.PMM=11 ---
  {
    SparseRam ram;
    EmitTrapLogAndExit(&ram);
    constexpr uint64_t kSsPa = 0x80060000ULL;

    RvAsm m(&ram, kResetPa);
    m.EmitPmpAllowAll();
    m.Li32(1, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 1);
    m.Li64(1, 1ULL << 3); m.Csrrw(0, CSR_MENVCFG, 1); // menvcfg.SSE=1
    m.Li64(1, (3ULL << 32) | (1ULL << 3)); m.Csrrw(0, CSR_SENVCFG, 1); // senvcfg.PMM=11 + SSE=1
    m.Li64(1, 0xAA55000000000000ULL | (kSsPa + 0x100ULL)); m.Csrrw(0, CSR_SSP, 1);
    m.Csrrw(0, CSR_SATP, 0); // Bare mode!
    m.Csrrw(0, CSR_MSTATUS, 0); // MPP=U
    m.Li64(1, kCodePa); m.Csrrw(0, CSR_MEPC, 1);
    m.Mret();

    RvAsm u(&ram, kCodePa);
    u.Li64(1, 0x1122334455667788ULL);
    u.Sspush(1);
    u.Sspopchk(1);
    u.Li32(10, 0x777);
    u.Ecall();

    auto res = RunCoreSim(&ram, SimOpts{});
    Check(res.halted && res.tohost == 1, "T6.5(P1-2): Zicfiss Bare-mode tagged ssp completed");
    CheckEq(ram.Read64(kResultPa + 0), 8ULL, "T6.5(P1-2): reached U-mode ecall (0 CFI/access faults)");
    CheckEq(ram.Read64(kResultPa + 32), 0x777ULL, "T6.5(P1-2): sspush/sspopchk matched in Bare mode");
  }

  // --- T6.6 (P1-3): Guest 0x6C2[9:8]=01 (8-bit TBI) Bare-mode STLF & LR/SC ---
  {
    SparseRam ram;
    EmitTrapLogAndExit(&ram);
    ram.Write64(0x80050000ULL, 0x0000000000001111ULL);
    ram.Write64(0x80050010ULL, 0x0000000000000055ULL);

    RvAsm m(&ram, kResetPa);
    m.EmitPmpAllowAll();
    m.Li32(1, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 1);
    m.Csrrw(0, CSR_SENVCFG, 0);
    m.Csrrw(0, CSR_MENVCFG, 0);
    m.Li64(1, 1ULL << 8); m.Csrrw(0, CSR_HPTW_CFG, 1); // 0x6C2[9:8]=01 (8b TBI)
    m.Csrrw(0, CSR_SATP, 0); // Bare mode!
    m.Csrrw(0, CSR_MSTATUS, 0); // MPP=U
    m.Li64(1, kCodePa); m.Csrrw(0, CSR_MEPC, 1);
    m.Mret();

    RvAsm u(&ram, kCodePa);
    u.Li64(20, 0xAA00000080050000ULL);
    u.Li64(21, 0xBB00000080050000ULL);
    u.Ld(5, 20, 0);
    u.Li64(6, 0xCAFEBABE12345678ULL);
    u.Sd(6, 20, 0);
    u.Ld(10, 21, 0); // STLF across 0xAA/0xBB top-byte tags in Bare mode!
    u.Addi(22, 20, 16);
    u.Addi(23, 21, 16);
    u.LrD(8, 22);
    u.Li32(7, 0x77);
    u.ScD(11, 7, 23); // LR(0xAA)/SC(0xBB) in Bare mode!
    u.Ecall();

    auto res = RunCoreSim(&ram, SimOpts{});
    Check(res.halted && res.tohost == 1, "T6.6(P1-3): 0x6C2[9:8]=01 Bare-mode TBI completed");
    CheckEq(ram.Read64(kResultPa + 0), 8ULL, "T6.6(P1-3): zero faults under Bare TBI");
    CheckEq(ram.Read64(kResultPa + 32), 0xCAFEBABE12345678ULL, "T6.6(P1-3): Bare TBI STLF across 0xAA/0xBB");
    CheckEq(ram.Read64(kResultPa + 40), 0ULL, "T6.6(P1-3): Bare TBI LR/SC across 0xAA/0xBB");
  }

  // --- T6.7 (P1-4): Fetch Page Fault mtval honors u_mmu_v31.i_rsp_tval_o (masked when tval_preserve=0) ---
  {
    SparseRam ram;
    EmitTrapLogAndExit(&ram);
    MapSv48Page(&ram, kCodeVa, kCodePa, RV_V | RV_R | RV_X | RV_A, kL3, kL2, kL1, kL0);

    RvAsm m(&ram, kResetPa);
    m.EmitPmpAllowAll();
    m.Li32(1, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 1);
    // 0x6C2[9:8]=01 (8b TBI), bit 10=0 (tval_preserve_tag=0 -> mask fetch fault tval!)
    m.Li64(1, 1ULL << 8); m.Csrrw(0, CSR_HPTW_CFG, 1);
    m.Li64(1, (9ULL << 60) | (kL3 >> 12)); m.Csrrw(0, CSR_SATP, 1);
    m.SfenceVma();
    m.Li32(1, 1u << 11); m.Csrrw(0, CSR_MSTATUS, 1); // MPP=S
    m.Li64(1, kCodeVa); m.Csrrw(0, CSR_MEPC, 1);
    m.Mret();

    RvAsm s(&ram, kCodePa);
    s.Li64(14, 0xAA00000000059000ULL);
    s.Jalr(0, 14, 0); // Unmapped tagged fetch -> cause=12, mtval=0x0000000000059000!

    auto res = RunCoreSim(&ram, SimOpts{});
    Check(res.halted && res.tohost == 1, "T6.7(P1-4): tagged fetch page fault completed");
    CheckEq(ram.Read64(kResultPa + 0), 12ULL, "T6.7(P1-4): Instruction Page Fault (cause=12)");
    CheckEq(ram.Read64(kResultPa + 16), 0x0000000000059000ULL, "T6.7(P1-4): mtval honors i_rsp_tval_o (masked)");
  }

  // --- T6.8 (P2-1): Targeted 59-bit HFENCE.GVMA (rs1 != x0) keeps unrelated L2-STLB entry hot ---
  {
    SparseRam ram;
    EmitTrapLogAndExit(&ram);
    constexpr uint64_t kGL4 = 0x80100000ULL, kGL3 = 0x80108000ULL;
    constexpr uint64_t kGL2 = 0x8010C000ULL, kGL1 = 0x80110000ULL, kGL0 = 0x80114000ULL;
    constexpr uint64_t kGpaA = 0x0700000000050000ULL; // gpa[58:55] = 0xE
    constexpr uint64_t kGpaB = 0x0600000000050000ULL; // gpa[58:55] = 0xC (same lower 55b!)
    constexpr uint64_t kFlG  = RV_V | RV_R | RV_W | RV_U | RV_A | RV_D;
    MapSv57x4Page(&ram, kCodeVa, kCodePa, RV_V | RV_R | RV_X | RV_U | RV_A, kGL4, kGL3, kGL2, kGL1, kGL0);
    // 36 eviction pages so kGpaA and kGpaB are pushed from 32-entry L1-DTLB into 512-entry L2-STLB!
    for (int i = 0; i < 36; ++i) {
      MapSv57x4Page(&ram, 0x00200000ULL + static_cast<uint64_t>(i) * 0x1000ULL, 0x80058000ULL, kFlG,
                    kGL4, kGL3, kGL2, kGL1, 0x80164000ULL);
    }
    constexpr uint64_t kPtAL0 = 0x8018C000ULL;
    constexpr uint64_t kPtBL0 = 0x8019C000ULL;
    MapSv57x4Page(&ram, kGpaA, 0x80050000ULL, kFlG, kGL4, 0x80180000ULL, 0x80184000ULL, 0x80188000ULL, kPtAL0);
    MapSv57x4Page(&ram, kGpaB, 0x80050000ULL, kFlG, kGL4, 0x80190000ULL, 0x80194000ULL, 0x80198000ULL, kPtBL0);
    // Also map kPtAL0 & kPtBL0 into VS-accessible low GPA? Easier: patch in M-mode via ECALL continuation!
    ram.Write64(0x80050000ULL, 0x1111111111111111ULL);
    ram.Write64(kData2Pa,      0x2222222222222222ULL);
    ram.Write64(0x8005C000ULL, 0x3333333333333333ULL);

    // Custom M-mode handler: first ECALL (from VS) patches both G-PTEs, runs targeted HFENCE.GVMA(kGpaA>>2), returns to VS!
    constexpr uint64_t kVsPhase2Va = kCodeVa + 0x100ULL;
    {
      RvAsm t(&ram, kTrapMPa);
      t.Csrrs(28, CSR_MCAUSE, 0);
      t.Addi(29, 0, 10); // VS-mode ECALL
      const uint64_t br_non_ec = t.pc();
      t.Bne(28, 29, 0);
      t.Csrrs(28, CSR_MSCRATCH, 0);
      const uint64_t br_done = t.pc();
      t.Bne(28, 0, 0);
      // Phase 1 -> 2 in M-mode: mark mscratch=1, patch BOTH G-PTEs, run targeted HFENCE.GVMA(kGpaA >> 2, x0)
      t.Addi(28, 0, 1); t.Csrrw(0, CSR_MSCRATCH, 28);
      t.Li64(28, kPtAL0 + ((kGpaA >> 12) & 0x1FFULL) * 8);
      t.Li64(29, MakeRvPte(kData2Pa, kFlG));
      t.Sd(29, 28, 0); t.CboFlush(28);
      t.Li64(28, kPtBL0 + ((kGpaB >> 12) & 0x1FFULL) * 8);
      t.Li64(29, MakeRvPte(0x8005C000ULL, kFlG));
      t.Sd(29, 28, 0); t.CboFlush(28);
      t.Fence();
      t.Li64(28, kGpaA >> 2);
      t.HfenceGvma(28, 0); // Targeted 59-bit HFENCE.GVMA on kGpaA ONLY!
      t.Li64(28, kVsPhase2Va); t.Csrrw(0, CSR_MEPC, 28);
      t.Mret();
      const uint64_t done_lbl = t.pc();
      t.Patch(br_non_ec, RvAsm::B(static_cast<int32_t>(done_lbl - br_non_ec), 29, 28, 1));
      t.Patch(br_done,   RvAsm::B(static_cast<int32_t>(done_lbl - br_done),   0,  28, 1));
      t.Li32(28, static_cast<uint32_t>(kResultPa));
      t.Csrrs(29, CSR_MCAUSE, 0); t.Sd(29, 28, 0);
      t.Sd(10, 28, 8);
      t.Sd(11, 28, 16);
      t.Sd(12, 28, 24);
      t.EmitFlushAndExit(kResultPa, 4, 1);
    }

    RvAsm m(&ram, kResetPa);
    m.EmitPmpAllowAll();
    m.Li32(1, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 1);
    m.Csrrw(0, CSR_MSCRATCH, 0);
    m.Csrrw(0, CSR_VSATP, 0);
    m.Li64(1, (10ULL << 60) | (kGL4 >> 12)); m.Csrrw(0, CSR_HGATP, 1); // Sv57x4!
    m.HfenceGvma(); m.HfenceVvma();
    m.Li64(1, (1ULL << 39) | (1ULL << 11)); m.Csrrw(0, CSR_MSTATUS, 1);
    m.Li64(1, kCodeVa); m.Csrrw(0, CSR_MEPC, 1);
    m.Mret();

    // VS phase 1: warm kGpaA & kGpaB, evict L1-DTLB with 36 pages -> ECALL to M-mode
    RvAsm vs1(&ram, kCodePa);
    vs1.Li64(20, kGpaA); vs1.Ld(10, 20, 0);
    vs1.Li64(21, kGpaB); vs1.Ld(13, 21, 0);
    vs1.Li64(22, 0x00200000ULL);
    vs1.Li32(23, 36);
    const uint64_t ev_lp = vs1.pc();
    vs1.Ld(24, 22, 0);
    vs1.Li32(25, 0x1000u);
    vs1.Add(22, 22, 25);
    vs1.Addi(23, 23, -1);
    vs1.Bne(23, 0, static_cast<int32_t>(ev_lp - vs1.pc()));
    vs1.Ecall();

    // VS phase 2: kGpaB MUST stay hot (0x1111...), kGpaA MUST re-walk (0x2222...)!
    RvAsm vs2(&ram, kCodePa + 0x100ULL);
    vs2.Ld(11, 21, 0); // kGpaB (untouched by targeted HFENCE.GVMA!)
    vs2.Ld(12, 20, 0); // kGpaA (invalidated by targeted 59-bit HFENCE.GVMA!)
    vs2.Ecall();

    auto res = RunCoreSim(&ram, SimOpts{});
    Check(res.halted && res.tohost == 1, "T6.8(P2-1): targeted 59-bit HFENCE.GVMA completed");
    CheckEq(ram.Read64(kResultPa + 0), 10ULL, "T6.8(P2-1): clean VS-ecall exit");
    CheckEq(ram.Read64(kResultPa + 8),  0x1111111111111111ULL, "T6.8(P2-1): initial kGpaA load");
    CheckEq(ram.Read64(kResultPa + 16), 0x1111111111111111ULL, "T6.8(P2-1): kGpaB stayed hot in L2-STLB (sfence_has_va=1)");
    CheckEq(ram.Read64(kResultPa + 24), 0x2222222222222222ULL, "T6.8(P2-1): kGpaA invalidated & re-walked cleanly");
  }

  // --- T6.9a/b (R2-P1-1): Non-MMU PMP Fetch Access Fault (mcause=1) behind slow DIVU NOT poisoned by younger FX_FAULT ---
  for (int v_mode = 0; v_mode < 2; ++v_mode) {
    SparseRam ram;
    EmitTrapLogAndExit(&ram);
    if (v_mode == 0) {
      MapSv48Page(&ram, kCodeVa, kCodePa, RV_V | RV_R | RV_X | RV_A, kL3, kL2, kL1, kL0);
    } else {
      ram.Write64(kL3 + ((kCodeVa >> 39) & 0x7FFULL) * 8, MakeRvPte(kL2, RV_V));
      ram.Write64(kL2 + ((kCodeVa >> 30) & 0x1FFULL) * 8, MakeRvPte(kL1, RV_V));
      ram.Write64(kL1 + ((kCodeVa >> 21) & 0x1FFULL) * 8, MakeRvPte(kL0, RV_V));
      ram.Write64(kL0 + ((kCodeVa >> 12) & 0x1FFULL) * 8, MakeRvPte(kCodePa, RV_V | RV_R | RV_X | RV_U | RV_A));
    }

    RvAsm m(&ram, kResetPa);
    m.Li32(1, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 1);
    // PMP: [0 .. kCodePa+0x800) RWX, [kCodePa+0x800 .. kCodePa+0x1000) DENIED, [..max) RWX
    m.Li64(1, (kCodePa + 0x800ULL) >> 2);  m.Csrrw(0, CSR_PMPADDR0, 1);
    m.Li64(1, (kCodePa + 0x1000ULL) >> 2); m.Csrrw(0, CSR_PMPADDR1, 1);
    m.Li64(1, 0x003FFFFFFFFFFFFFULL);      m.Csrrw(0, CSR_PMPADDR2, 1);
    m.Li64(1, 0x00000000000F080FULL);      m.Csrrw(0, CSR_PMPCFG0, 1);
    if (v_mode == 0) {
      m.Li64(1, (9ULL << 60) | (kL3 >> 12)); m.Csrrw(0, CSR_SATP, 1);
      m.SfenceVma();
      m.Li64(1, 1ULL << 11); m.Csrrw(0, CSR_MSTATUS, 1); // MPP=S
    } else {
      m.Csrrw(0, CSR_VSATP, 0);
      m.Li64(1, (9ULL << 60) | (kL3 >> 12)); m.Csrrw(0, CSR_HGATP, 1); // Sv48x4
      m.HfenceGvma();
      m.Li64(1, (1ULL << 39) | (1ULL << 11)); m.Csrrw(0, CSR_MSTATUS, 1); // MPV=1, MPP=S
    }
    m.Li64(1, kCodeVa); m.Csrrw(0, CSR_MEPC, 1);
    m.Mret();

    // 4 slow DIVUs hold ROB head while frontend jumps to 0x40FFC (PMP denied -> cause=1)
    // and speculatively fetches unmapped 0x41000 (FX_FAULT -> must NOT poison mtval or mtval2!).
    RvAsm s(&ram, kCodePa);
    s.Li64(5, 0x123456789ABCDEF0ULL);
    s.Li64(6, 0x17ULL);
    s.Divu(7, 5, 6);
    s.Divu(7, 7, 6);
    s.Divu(7, 7, 6);
    s.Divu(7, 7, 6);
    const int32_t off = static_cast<int32_t>(0xFFCULL - (s.pc() - kCodePa));
    s.Jal(0, off);

    auto res = RunCoreSim(&ram, SimOpts{});
    const std::string pfx = v_mode ? "T6.9b(R2-P1-1 V=1)" : "T6.9a(R2-P1-1 V=0)";
    Check(res.halted && res.tohost == 1, pfx + ": PMP fetch access fault halted");
    CheckEq(ram.Read64(kResultPa + 0),  1ULL,             pfx + ": mcause == 1 (Insn Access Fault)");
    CheckEq(ram.Read64(kResultPa + 8),  kCodeVa + 0xFFCULL, pfx + ": mepc == 0x40FFC");
    CheckEq(ram.Read64(kResultPa + 16), kCodeVa + 0xFFCULL, pfx + ": mtval NOT poisoned by younger 0x41000 FX_FAULT");
    CheckEq(ram.Read64(kResultPa + 24), 0ULL,             pfx + ": mtval2 == 0 on mcause=1");
  }

  // --- T6.10 (R2-P1-2): V=1 vsatp=Bare + hgatp=Sv48x4 + 0x6C2[9:8]=01 + 0x6C2[10]=1 preserves tag in mtval ---
  {
    SparseRam ram;
    EmitTrapLogAndExit(&ram);
    ram.Write64(kL3 + ((kCodeVa >> 39) & 0x7FFULL) * 8, MakeRvPte(kL2, RV_V));
    ram.Write64(kL2 + ((kCodeVa >> 30) & 0x1FFULL) * 8, MakeRvPte(kL1, RV_V));
    ram.Write64(kL1 + ((kCodeVa >> 21) & 0x1FFULL) * 8, MakeRvPte(kL0, RV_V));
    ram.Write64(kL0 + ((kCodeVa >> 12) & 0x1FFULL) * 8, MakeRvPte(kCodePa, RV_V | RV_R | RV_X | RV_U | RV_A));

    RvAsm m(&ram, kResetPa);
    m.EmitPmpAllowAll();
    m.Li32(1, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 1);
    m.Li64(1, (1ULL << 10) | (1ULL << 8)); m.Csrrw(0, CSR_HPTW_CFG, 1); // 8b TBI + tval_preserve_tag=1
    m.Csrrw(0, CSR_VSATP, 0);                                            // vsatp=Bare!
    m.Li64(1, (9ULL << 60) | (kL3 >> 12)); m.Csrrw(0, CSR_HGATP, 1);     // hgatp=Sv48x4!
    m.HfenceGvma();
    m.Li64(1, (1ULL << 39) | (1ULL << 11)); m.Csrrw(0, CSR_MSTATUS, 1);  // MPV=1, MPP=S
    m.Li64(1, kCodeVa); m.Csrrw(0, CSR_MEPC, 1);
    m.Mret();

    RvAsm vs(&ram, kCodePa);
    vs.Li64(10, 0xAA00000000059000ULL); // Unmapped GPA with top tag byte 0xAA
    vs.Ld(11, 10, 0);                   // Guest Load Page Fault (cause=21)
    vs.Ecall();

    auto res = RunCoreSim(&ram, SimOpts{});
    Check(res.halted && res.tohost == 1, "T6.10(R2-P1-2): V=1 vsatp=Bare+hgatp=Sv48x4 TBI pres=1 completed");
    CheckEq(ram.Read64(kResultPa + 0),  21ULL,                 "T6.10(R2-P1-2): Guest Load Page Fault (cause=21)");
    CheckEq(ram.Read64(kResultPa + 16), 0xAA00000000059000ULL, "T6.10(R2-P1-2): mtval preserves 0xAA top tag byte");
  }
}

} // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  Test1_NativeSv39Sv48Sv57AndL2Stlb();
  Test2_PointerMaskingAndCsrTraps();
  Test3_MultiRadixAndTwoStageClamp();
  Test4_SvaduCasSnoopThroughMmuV31();
  Test5_PipeMul4sAndFp80CoreSanity();
  Test6_RedTeamR1Regressions();

  std::printf("SUMMARY: tb_w4_v31_core_mmu_fp80 pass=%d fail=%d cycles=%llu parity_hash=0x%016llx\n",
              g_pass, g_fail,
              static_cast<unsigned long long>(g_total_cycles),
              static_cast<unsigned long long>(g_parity));
  return (g_fail == 0) ? 0 : 1;
}
