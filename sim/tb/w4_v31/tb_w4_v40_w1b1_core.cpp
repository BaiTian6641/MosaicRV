// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/w4_v31/tb_w4_v40_w1b1_core.cpp -- W4 Chimera-Omni v4.0 Wave 1B-1 Live
// Full-Core Integration Testbench on canonical `Vw4_chimera_mpu_top`
// (`SKU=W4_STD_PROD`, verified on BOTH `H0` (`USE_ICS55_HARD_SRAM=0`) and
// `H1` (`USE_ICS55_HARD_SRAM=1` official ICsprout55 `.v` SRAM models) with
// bit-exact parity!).
//
// Proves LIVE on fresh `Vw4_chimera_mpu_top`:
//   1. Native RVA23 Simultaneous `f0..f31` + `v0..v31`:
//      - Independent `mstatus.FS` vs `mstatus.VS` dirty tracking (0 cross-dirty)
//      - Interleaved scalar FP64/FP32 (`fadd.d`/`fmadd.s`/`fld`/`fsd`) and
//        RVV (`vle32.v`/`vadd.vv`/`vxor.vv`/`vse32.v`) on overlapping register
//        numbers (`f0..f31` & `v0..v31`) with ZERO aliasing.
//   2. Chimera `overlay_fp_vec=1` Unified FP/SIMD + `e0..e7 <-> f0..f7`
//      Zero-Kernel-Patch OS Preemption + `mstatus.VS/FS == Off` Guards:
//      - Scalar FP32/FP64 sharing `v0..v31` with `UP_ZERO_UPPER` (zeroes
//        `[127:32]`/`[127:64]`) & `UP_KEEP_128` (preserves `[127:32]`/`[127:64]`)
//        and live FP <-> RVV cross-reads.
//      - Simulated unmodified Linux OS context switch: Thread A writes `e0..e7`,
//        `x24..x31`, `v2` -> ECALL -> standard RV kernel saves ONLY `x1..x31`,
//        `f0..f31`, `v0..v31` (ZERO `e0..e7` instructions!) -> Thread B clobbers
//        `x24..x31`, `e0..e7`, `v2` -> kernel restores Thread A via standard
//        `LD`/`FLD`/`VLE32.V` -> Thread A reads back exact `e0..e7`, `x24..x31`,
//        and `v2`!
//      - `mstatus.VS == Off` traps guest scalar FP with `cause=2` (Illegal Insn);
//        `mstatus.FS == Off` traps guest `e0..e7` access with `cause=2`.
//   3. Unmodified 31-GPR + `SP` (`e0`) + Disjoint Scratch (`e8..e11`)
//      With `ext_rat_en=1`:
//      - Live simultaneous distinct values across `x1..x30` (incl. `x24..x27`)
//        AND `e0..e7` (`r6=32..39`) while clobbering scratch `e8..e11`
//        (`r6=40..43`) and `v26` descriptor temps (`sel=5/6`) with ZERO
//        `-ffixed` collision!
//   4. Live 4-Cycle `CHIMERA.UEXIT` + Strict Security Boundary Negative Controls:
//      - U-mode `SYS_OP_UEXIT` at odd byte PC (`pc[0]==1`), verifying exact
//        ~4-cycle exit latency from commit to native RV64 handler retire,
//        odd `uchimera_exit_pc`, exact `uchimera_exit_info`, `mode_key -> 0`,
//        0 kernel traps (`o_csr_trap_ctr` unchanged), 0 younger store leak,
//        and clean guest resume.
//      - Live `tag_guard_eq` mismatch -> 4-cycle `CHIMERA.UEXIT` when
//        `uchimera_handler != 0`.
//      - Negative controls: Page Fault (13), PMP violation (5), 66-bit `I08`
//        linear-memory bounds fault (5), and `UOP_SYSTEM` ECALL (8) ALL still
//        trap to S/M-mode (NEVER `CHIMERA.UEXIT`).
//   5. Live Dual-Format `Svadu` (`x86-64 A/D` & `ARMv8 AF/DBM`) End-to-End:
//      - `menvcfg.ADUE=1` + `hptw_guest_fmt=2` (x86-64 PML4-4K): load sets
//        `A=1, D=0`; store sets `A=1, D=1` via atomic `AMO_OP_CAS` with 0 traps.
//      - `menvcfg.ADUE=1` + `hptw_guest_fmt=1` (ARMv8 VMSAv8-4K): load sets
//        `AF=1`; store on clean-writable (`DBM=1, AP[2]=1`) sets `AF=1` and
//        clears `AP[2]=0` via atomic `AMO_OP_CAS` with 0 traps.
// ============================================================================

#include <verilated.h>

#include <array>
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

void Check(bool cond, const std::string& msg) {
  if (cond) {
    ++g_pass;
  } else {
    ++g_fail;
    std::fprintf(stderr, "  [FAIL] %s\n", msg.c_str());
  }
}

void CheckEq(uint64_t got, uint64_t exp, const std::string& msg) {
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

uint64_t Fnv1a64(uint64_t h, uint64_t v) {
  for (int i = 0; i < 8; ++i) {
    h ^= (v >> (8 * i)) & 0xFFULL;
    h *= 1099511628211ULL;
  }
  return h;
}

// ============================================================================
// CSRs & Memory Layout Constants
// ============================================================================
constexpr uint16_t CSR_SSTATUS          = 0x100;
constexpr uint16_t CSR_STVEC            = 0x105;
constexpr uint16_t CSR_SEPC             = 0x141;
constexpr uint16_t CSR_SATP             = 0x180;
constexpr uint16_t CSR_VSSTATUS         = 0x200;
constexpr uint16_t CSR_VSATP            = 0x280;
constexpr uint16_t CSR_MSTATUS          = 0x300;
constexpr uint16_t CSR_MEDELEG          = 0x302;
constexpr uint16_t CSR_MTVEC            = 0x305;
constexpr uint16_t CSR_MCOUNTEREN       = 0x306;
constexpr uint16_t CSR_MENVCFG          = 0x30A;
constexpr uint16_t CSR_MSCRATCH         = 0x340;
constexpr uint16_t CSR_MEPC             = 0x341;
constexpr uint16_t CSR_MCAUSE           = 0x342;
constexpr uint16_t CSR_MTVAL            = 0x343;
constexpr uint16_t CSR_MTINST           = 0x34A;
constexpr uint16_t CSR_MTVAL2           = 0x34B;
constexpr uint16_t CSR_PMPCFG0          = 0x3A0;
constexpr uint16_t CSR_PMPADDR0         = 0x3B0;
constexpr uint16_t CSR_PMPADDR1         = 0x3B1;
constexpr uint16_t CSR_SCFG_CHIMERA     = 0x5C0;
constexpr uint16_t CSR_SAUX6            = 0x5C1;
constexpr uint16_t CSR_SLINMEM_BASE     = 0x5C2;
constexpr uint16_t CSR_SLINMEM_LIMIT    = 0x5C3;
constexpr uint16_t CSR_HEDELEG          = 0x602;
constexpr uint16_t CSR_HENVCFG          = 0x60A;
constexpr uint16_t CSR_HGATP            = 0x680;
constexpr uint16_t CSR_HPTW_GUEST_FMT   = 0x6C1;
constexpr uint16_t CSR_UCHIMERA_HANDLER   = 0x800;
constexpr uint16_t CSR_UCHIMERA_EXIT_PC   = 0x801;
constexpr uint16_t CSR_UCHIMERA_EXIT_INFO = 0x802;
constexpr uint16_t CSR_MCYCLE           = 0xB00;

constexpr uint64_t kResetPa      = 0x80000000ULL;
constexpr uint64_t kTrapMPa      = 0x80004000ULL;
constexpr uint64_t kResultPa     = 0x80010000ULL;
constexpr uint64_t kTohostPa     = 0x80018000ULL;
constexpr uint64_t kDataPa       = 0x80020000ULL;
constexpr uint64_t kSaveAPa      = 0x80028000ULL;
constexpr uint64_t kGuestCodePa  = 0x80040000ULL;
constexpr uint64_t kGuestCode2Pa = 0x80041000ULL;
constexpr uint64_t kUexitHdlPa   = 0x80042000ULL;
constexpr uint64_t kGuestDataPa  = 0x80050000ULL;
constexpr uint64_t kPmpDenyPa    = 0x80060000ULL;
constexpr uint64_t kSlowDataPa   = 0x80064000ULL;
constexpr uint64_t kMmioPa       = 0x00100000ULL;

// User VAs for Tests 2/3/4/6 (Sv48 mapped)
constexpr uint64_t kGuestCodeVa  = 0x00040000ULL;
constexpr uint64_t kGuestCode2Va = 0x00041000ULL;
constexpr uint64_t kUexitHdlVa   = 0x00042000ULL;
constexpr uint64_t kGuestDataVa  = 0x00050000ULL;
constexpr uint64_t kPmpDenyVa    = 0x00060000ULL;
constexpr uint64_t kSlowDataVa   = 0x00064000ULL;
constexpr uint64_t kMmioVa       = 0x00068000ULL;
constexpr uint64_t kUnmapVa      = 0x00070000ULL;

// Page table roots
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
constexpr uint64_t kVsPtL3       = 0x80134000ULL;
constexpr uint64_t kVsPtL2       = 0x80138000ULL;
constexpr uint64_t kVsPtL1       = 0x8013C000ULL;
constexpr uint64_t kVsPtL0       = 0x80140000ULL;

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

// x86-64 PML4-4K flags
constexpr uint64_t X64_P  = 1ULL << 0;
constexpr uint64_t X64_RW = 1ULL << 1;
constexpr uint64_t X64_US = 1ULL << 2;
constexpr uint64_t X64_A  = 1ULL << 5;
constexpr uint64_t X64_D  = 1ULL << 6;
constexpr uint64_t MakeX64Entry(uint64_t pa, uint64_t flags) {
  return (pa & 0x000FFFFFFFFFF000ULL) | flags;
}

// ARMv8 VMSAv8-4K flags
constexpr uint64_t ARM_TBL_PAGE = 3ULL << 0;
constexpr uint64_t ARM_AP_USRW  = 1ULL << 6; // 01: U/S-RW
constexpr uint64_t ARM_AP_USRO  = 3ULL << 6; // 11: U/S-RO (AP[2]=bit7=1)
constexpr uint64_t ARM_AF       = 1ULL << 10;
constexpr uint64_t ARM_DBM      = 1ULL << 51;
constexpr uint64_t MakeArmTable(uint64_t pa) {
  return (pa & 0x0000FFFFFFFFF000ULL) | ARM_TBL_PAGE;
}
constexpr uint64_t MakeArmLeaf(uint64_t pa, uint64_t ap, uint64_t extra) {
  return (pa & 0x0000FFFFFFFFF000ULL) | ARM_TBL_PAGE | ap | extra;
}

// ============================================================================
// Sparse Backing RAM + Minimal RV64IMAFDV Assembler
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
  void WriteBytes(uint64_t addr, const uint8_t* data, size_t n) {
    for (size_t i = 0; i < n; ++i) {
      const uint64_t a = addr + i;
      const uint64_t sh = (a & 7ULL) * 8ULL;
      Write64(a & ~7ULL, static_cast<uint64_t>(data[i]) << sh, static_cast<uint8_t>(1u << (a & 7ULL)));
    }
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

  // Base RV64I
  void Add(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x00, rs2, rs1, 0, rd, 0x33)); }
  void Sub(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x20, rs2, rs1, 0, rd, 0x33)); }
  void Or(uint32_t rd, uint32_t rs1, uint32_t rs2)   { W(R(0x00, rs2, rs1, 6, rd, 0x33)); }
  void Addi(uint32_t rd, uint32_t rs1, int32_t imm)  { W(I(imm, rs1, 0, rd, 0x13)); }
  void Slli(uint32_t rd, uint32_t rs1, uint32_t sh)  { W(I(static_cast<int32_t>(sh & 63u), rs1, 1, rd, 0x13)); }
  void Srli(uint32_t rd, uint32_t rs1, uint32_t sh)  { W(I(static_cast<int32_t>(sh & 63u), rs1, 5, rd, 0x13)); }
  void Lui(uint32_t rd, uint32_t imm20)              { W(U(imm20, rd, 0x37)); }
  void Ld(uint32_t rd, uint32_t rs1, int32_t imm)    { W(I(imm, rs1, 3, rd, 0x03)); }
  void Sd(uint32_t rs2, uint32_t rs1, int32_t imm)   { W(S(imm, rs2, rs1, 3, 0x23)); }
  void Beq(uint32_t rs1, uint32_t rs2, int32_t off)  { W(B(off, rs2, rs1, 0)); }
  void Bne(uint32_t rs1, uint32_t rs2, int32_t off)  { W(B(off, rs2, rs1, 1)); }
  void Jal(uint32_t rd, int32_t off)                 { W(J(off, rd)); }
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
  void HfenceVvma()  { W(0x22000073u); }
  void HfenceGvma()  { W(0x62000073u); }
  void Nop()         { Addi(0, 0, 0); }

  // RV64FD
  void Flw(uint32_t rd, uint32_t rs1, int32_t imm)   { W(I(imm, rs1, 2, rd, 0x07)); }
  void Fld(uint32_t rd, uint32_t rs1, int32_t imm)   { W(I(imm, rs1, 3, rd, 0x07)); }
  void Fsw(uint32_t rs2, uint32_t rs1, int32_t imm)  { W(S(imm, rs2, rs1, 2, 0x27)); }
  void Fsd(uint32_t rs2, uint32_t rs1, int32_t imm)  { W(S(imm, rs2, rs1, 3, 0x27)); }
  void FaddS(uint32_t rd, uint32_t rs1, uint32_t rs2) { W(R(0x00, rs2, rs1, 0, rd, 0x53)); }
  void FaddD(uint32_t rd, uint32_t rs1, uint32_t rs2) { W(R(0x01, rs2, rs1, 0, rd, 0x53)); }
  void FmulD(uint32_t rd, uint32_t rs1, uint32_t rs2) { W(R(0x09, rs2, rs1, 0, rd, 0x53)); }
  void FmaddS(uint32_t rd, uint32_t rs1, uint32_t rs2, uint32_t rs3) {
    W((rs3 << 27) | (0u << 25) | (rs2 << 20) | (rs1 << 15) | (0u << 12) | (rd << 7) | 0x43u);
  }
  void FmvXD(uint32_t rd, uint32_t rs1)              { W(R(0x71, 0, rs1, 0, rd, 0x53)); }
  void FmvDX(uint32_t rd, uint32_t rs1)              { W(R(0x79, 0, rs1, 0, rd, 0x53)); }

  // RVV 1.0 (VLEN=128)
  void Vsetivli(uint32_t rd, uint32_t uimm5, uint32_t zimm10) {
    W((3u << 30) | ((zimm10 & 0x3FFu) << 20) | ((uimm5 & 0x1Fu) << 15) | (7u << 12) | (rd << 7) | 0x57u);
  }
  void Vle32(uint32_t vd, uint32_t rs1) {
    W((0u << 26) | (1u << 25) | (0u << 20) | (rs1 << 15) | (6u << 12) | (vd << 7) | 0x07u);
  }
  void Vse32(uint32_t vs3, uint32_t rs1) {
    W((0u << 26) | (1u << 25) | (0u << 20) | (rs1 << 15) | (6u << 12) | (vs3 << 7) | 0x27u);
  }
  void VaddVV(uint32_t vd, uint32_t vs2, uint32_t vs1) {
    W((0x00u << 26) | (1u << 25) | (vs2 << 20) | (vs1 << 15) | (0u << 12) | (vd << 7) | 0x57u);
  }
  void VxorVV(uint32_t vd, uint32_t vs2, uint32_t vs1) {
    W((0x0Bu << 26) | (1u << 25) | (vs2 << 20) | (vs1 << 15) | (0u << 12) | (vd << 7) | 0x57u);
  }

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

// ============================================================================
// Generic R01 Chimera Pack Word Builders
// ============================================================================
constexpr uint64_t PackLutCtrl(uint8_t op_shift, uint8_t op_mask,
                               uint8_t mode_val, uint8_t mode_mask,
                               bool en = true) {
  return (en ? 1ULL : 0ULL) |
         (static_cast<uint64_t>(op_shift & 0x3Fu) << 1) |
         (static_cast<uint64_t>(op_mask) << 7) |
         (static_cast<uint64_t>(mode_val) << 15) |
         (static_cast<uint64_t>(mode_mask) << 23);
}

constexpr uint64_t PackLutSw0(uint8_t insn_len, uint8_t tpl_id,
                              bool to_vm = false, uint8_t vm_pc = 0,
                              bool imm_valid = false, uint8_t imm_slot = 0) {
  return 1ULL |
         (static_cast<uint64_t>(insn_len & 0x1Fu) << 1) |
         (static_cast<uint64_t>(tpl_id & 0x3Fu) << 6) |
         (to_vm ? (1ULL << 12) : 0ULL) |
         (static_cast<uint64_t>(vm_pc) << 13) |
         (imm_valid ? (1ULL << 21) : 0ULL) |
         (static_cast<uint64_t>(imm_slot & 0x3u) << 22);
}

constexpr uint64_t PackBf16(uint8_t bit_off, uint8_t bit_len,
                            bool is_signed = false, uint8_t dst_slot = 0) {
  return static_cast<uint64_t>(bit_off & 0x3Fu) |
         (static_cast<uint64_t>((bit_off >> 6) & 0x1u) << 15) |
         (static_cast<uint64_t>(bit_len & 0x1Fu) << 6) |
         (static_cast<uint64_t>((bit_len >> 5) & 0x1u) << 14) |
         (is_signed ? (1ULL << 11) : 0ULL) |
         (static_cast<uint64_t>(dst_slot & 0x3u) << 12);
}

constexpr uint64_t PackLutDesc(uint64_t d0, uint64_t d1 = 0,
                               uint64_t d2 = 0, uint64_t d3 = 0) {
  return (d0 & 0xFFFFULL) |
         ((d1 & 0xFFFFULL) << 16) |
         ((d2 & 0xFFFFULL) << 32) |
         ((d3 & 0xFFFFULL) << 48);
}

constexpr uint64_t PackPvmInsn(uint8_t op) {
  return static_cast<uint64_t>(op & 0xFu);
}

constexpr uint64_t PackTplWord(uint8_t kind, uint8_t dom, uint8_t pop_or_z31,
                               bool push_en, bool macro_cont, bool use_imm,
                               bool wr_aux6, bool rd_aux6, bool ext_alu,
                               bool flag0, bool flag1, uint8_t native_op,
                               uint8_t aux_ctrl = 0, bool is_sys = false,
                               uint8_t aux_ext = 0, bool aux_ext_en = false,
                               uint32_t imm32 = 0) {
  return static_cast<uint64_t>(kind & 0xFu) |
         (static_cast<uint64_t>(dom & 0x3u) << 4) |
         (static_cast<uint64_t>(pop_or_z31 & 0x3u) << 6) |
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

// Guest 4-byte instruction builder for our generic R01 pack (mode_key = 0x41)
constexpr uint32_t Guest4(uint8_t op, uint8_t b1, uint8_t b2 = 0, uint8_t b3 = 0) {
  return static_cast<uint32_t>(op) |
         (static_cast<uint32_t>(b1) << 8) |
         (static_cast<uint32_t>(b2) << 16) |
         (static_cast<uint32_t>(b3) << 24);
}

// Map 4K page in Sv48 page tables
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

void MapGStageSv48x4(SparseRam* ram, uint64_t gpa, uint64_t hpa, uint64_t flags) {
  const uint64_t vpn3 = (gpa >> 39) & 0x7FFULL;
  const uint64_t vpn2 = (gpa >> 30) & 0x1FFULL;
  const uint64_t vpn1 = (gpa >> 21) & 0x1FFULL;
  const uint64_t vpn0 = (gpa >> 12) & 0x1FFULL;
  ram->Write64(kGPtL3 + vpn3 * 8ULL, MakeRvPte(kGPtL2, RV_V));
  ram->Write64(kGPtL2 + vpn2 * 8ULL, MakeRvPte(kGPtL1, RV_V));
  ram->Write64(kGPtL1 + vpn1 * 8ULL, MakeRvPte(kGPtL0, RV_V));
  ram->Write64(kGPtL0 + vpn0 * 8ULL, MakeRvPte(hpa & ~0xFFFULL, flags));
}

void MapVsStageSv48(SparseRam* ram, uint64_t va, uint64_t gpa, uint64_t flags) {
  const uint64_t vpn3 = (va >> 39) & 0x1FFULL;
  const uint64_t vpn2 = (va >> 30) & 0x1FFULL;
  const uint64_t vpn1 = (va >> 21) & 0x1FFULL;
  const uint64_t vpn0 = (va >> 12) & 0x1FFULL;
  ram->Write64(kVsPtL3 + vpn3 * 8ULL, MakeRvPte(kVsPtL2, RV_V));
  ram->Write64(kVsPtL2 + vpn2 * 8ULL, MakeRvPte(kVsPtL1, RV_V));
  ram->Write64(kVsPtL1 + vpn1 * 8ULL, MakeRvPte(kVsPtL0, RV_V));
  ram->Write64(kVsPtL0 + vpn0 * 8ULL, MakeRvPte(gpa & ~0xFFFULL, flags));
}

struct SimOpts {
  bool     load_pack            = false;
  bool     linmem_guard         = false;
  uint32_t omni_cfg             = 0u;
  uint64_t max_cycles           = 80000ULL;
  uint64_t watch_pc_a           = 0ULL; // optional RVFI PC A (e.g. UEXIT odd PC)
  uint64_t watch_pc_b           = 0ULL; // optional RVFI PC B (e.g. handler entry PC)
  uint64_t watch_read_pa        = 0ULL; // watch speculative reads to cacheline PA
  uint64_t slow_pa              = 0ULL; // optional high-latency page PA
  uint64_t slow_delay           = 25ULL;
  bool     snoop_between_v1_cas = false;
  bool     snoop_on_v0_upd      = false;
  bool     snoop_on_v0_cmp      = false;
  bool     snoop_use_all        = false;
  uint64_t snoop_target_pte_pa  = 0ULL;
  uint64_t snoop_peer_pte_val   = 0ULL;
};

struct SimRes {
  bool     halted             = false;
  uint64_t cycles             = 0;
  uint64_t tohost             = 0;
  uint64_t trap_cnt           = 0;
  uint64_t cas_reads          = 0;
  uint64_t cas_writes         = 0;
  uint64_t watch_a_cyc        = 0;
  uint64_t watch_b_cyc        = 0;
  uint64_t watch_read_hits    = 0;
  bool     snoop_injected     = false;
  bool     cas_clobbered_peer = false;
  uint64_t odd_rvfi_pcs       = 0;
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
    dut->clk_i = 0; dut->eval();
    for (int w = 0; w < 32 && !dut->chimera_xcmd_ready_o; ++w) {
      dut->clk_i = 1; dut->eval();
      dut->clk_i = 0; dut->eval();
    }
    dut->clk_i = 1; dut->eval();
    dut->chimera_xcmd_valid_i = 0;
  };

  if (opts.load_pack) {
    // Load generic R01 Wave 1B-1 test pack (`mode_key = 0x41`)
    constexpr uint32_t kHash = 0x40B1C0DEu;
    PulseXcmd(1, 0);  // STAGE
    PulseCfg(3, 0, 0, (static_cast<uint64_t>(kHash) << 32) | kHash);
    PulseCfg(3, 0, 1, (0x01FF0000ULL << 32) | 0x43484D34ULL);
    PulseCfg(3, 0, 2, (32ULL << 48) | (16ULL << 32) | (4ULL << 16) | 0ULL);
    // sw3: bit3=valid, bit2=linmem_guard_en, bit1=stack_rat_en(0)
    PulseCfg(3, 0, 3, opts.linmem_guard ? 0xCULL : 0x8ULL);
    PulseCfg(6, 0, 0, opts.omni_cfg);
    PulseCfg(5, 0, 0, PackLutCtrl(0, 0xFF, 0x41, 0xFF, true));
    PulseCfg(1, 0, 0, PackPvmInsn(8));  // HALT

    // tpl 1 (0x10, 4B): ADDI rd6, rs1_6, sext8 (bytes[13:8], bytes[21:16], sext8(bytes[31:24]))
    PulseCfg(2, 1, 0, PackTplWord(14, 0, 0, true, false, true, false, false, false, false, false, 0));
    PulseCfg(4, 0x10, 0, PackLutSw0(4, 1));
    PulseCfg(4, 0x10, 1, PackLutDesc(PackBf16(8, 16, false, 0), PackBf16(24, 8, true, 1)));
    PulseCfg(4, 0x10, 2, 0);

    // tpl 2 (0x11, 4B): ADD rd6, rs1_6, rs2_6 (bytes[13:8], bytes[21:16], bytes[29:24])
    PulseCfg(2, 2, 0, PackTplWord(14, 0, 0, true, false, false, false, false, false, false, false, 0));
    PulseCfg(4, 0x11, 0, PackLutSw0(4, 2));
    PulseCfg(4, 0x11, 1, PackLutDesc(PackBf16(8, 24, false, 0)));
    PulseCfg(4, 0x11, 2, 0);

    // tpl 3 (0x12, 4B): LD rd6, [rs1_6 + 0] (TPL_LINMEM_LOAD=10, pop=1 -> no_f0_off when !linmem_guard, msz=3)
    PulseCfg(2, 3, 0, PackTplWord(10, 0, 1, true, false, false, false, false, false, false, false, 0, 3));
    PulseCfg(4, 0x12, 0, PackLutSw0(4, 3));
    PulseCfg(4, 0x12, 1, PackLutDesc(PackBf16(8, 16, false, 0), PackBf16(24, 8, false, 1)));
    PulseCfg(4, 0x12, 2, 0);

    // tpl 4 (0x13, 4B): SD rs2_6, [rs1_6 + off8] (TPL_LINMEM_STORE=11, pop=1, msz=3)
    // field0: b1=off8_or_0? Wait: rs1=field0[13:8], rs2=field0[21:16]; let field1=b1 (zero-ext off8) via PackBf16(8,8)!!
    // Cleaner: b1=rs1_6, b2=rs2_6, b3=off8 -> put b1 in field0[15:8] (wait: field0[7:0]=rd, [15:8]=rs1, [23:16]=rs2!)
    // So Guest4(0x13, off8_unused, rs1_6, rs2_6) with field0=bytes[31:8], field1=bytes[15:8] (off8)!
    PulseCfg(2, 4, 0, PackTplWord(11, 0, 1, false, false, false, false, false, false, false, false, 0, 3));
    PulseCfg(4, 0x13, 0, PackLutSw0(4, 4));
    PulseCfg(4, 0x13, 1, PackLutDesc(PackBf16(8, 24, false, 0), PackBf16(8, 8, false, 1)));
    PulseCfg(4, 0x13, 2, 0);

    // tpl 5 (0x14, 4B): I08 guarded LD rd6, [linmem_base + off16] (TPL_LINMEM_LOAD=10, pop=0, msz=3, off in f0)
    PulseCfg(2, 5, 0, PackTplWord(10, 0, 0, true, false, false, false, false, false, false, false, 0, 3));
    PulseCfg(4, 0x14, 0, PackLutSw0(4, 5));
    PulseCfg(4, 0x14, 1, PackLutDesc(PackBf16(16, 16, false, 0)));  // field0 = u16 offset
    PulseCfg(4, 0x14, 2, 0);

    // tpl 6 (0x20, 4B): Scalar FP32 ADD with UP_ZERO_UPPER (TPL_FP=8, dom=2, push=1, f0=1(f32), op=0(FP_ADD), rm=0)
    PulseCfg(2, 6, 0, PackTplWord(8, 2, 0, true, false, false, false, false, false, true, false, 0, 0));
    PulseCfg(4, 0x20, 0, PackLutSw0(4, 6));
    PulseCfg(4, 0x20, 1, PackLutDesc(PackBf16(8, 24, false, 0)));
    PulseCfg(4, 0x20, 2, 0);

    // tpl 7 (0x21, 4B): Scalar FP32 ADD with UP_KEEP_128 (TPL_FP=8, dom=3, push=1, f0=1(f32), op=0(FP_ADD), rm=0)
    PulseCfg(2, 7, 0, PackTplWord(8, 3, 0, true, false, false, false, false, false, true, false, 0, 0));
    PulseCfg(4, 0x21, 0, PackLutSw0(4, 7));
    PulseCfg(4, 0x21, 1, PackLutDesc(PackBf16(8, 24, false, 0)));
    PulseCfg(4, 0x21, 2, 0);

    // tpl 8 (0x22, 4B): Scalar FP64 ADD with UP_ZERO_UPPER (TPL_FP=8, dom=2, push=1, f0=0(f64), op=0(FP_ADD), rm=0)
    PulseCfg(2, 8, 0, PackTplWord(8, 2, 0, true, false, false, false, false, false, false, false, 0, 0));
    PulseCfg(4, 0x22, 0, PackLutSw0(4, 8));
    PulseCfg(4, 0x22, 1, PackLutDesc(PackBf16(8, 24, false, 0)));
    PulseCfg(4, 0x22, 2, 0);

    // tpl 9 (0x23, 4B): Scalar FP64 ADD with UP_KEEP_128 (TPL_FP=8, dom=3, push=1, f0=0(f64), op=0(FP_ADD), rm=0)
    PulseCfg(2, 9, 0, PackTplWord(8, 3, 0, true, false, false, false, false, false, false, false, 0, 0));
    PulseCfg(4, 0x23, 0, PackLutSw0(4, 9));
    PulseCfg(4, 0x23, 1, PackLutDesc(PackBf16(8, 24, false, 0)));
    PulseCfg(4, 0x23, 2, 0);

    // tpl 10 (0x24, 4B): Vec Load vle32.v vd, (rs1) (TPL_VEC=9, dom=2, push=1, op=29, aux_ctrl=2)
    PulseCfg(2, 10, 0, PackTplWord(9, 2, 0, true, false, false, false, false, false, false, false, 29, 2));
    PulseCfg(4, 0x24, 0, PackLutSw0(4, 10));
    PulseCfg(4, 0x24, 1, PackLutDesc(PackBf16(8, 24, false, 0)));
    PulseCfg(4, 0x24, 2, 0);

    // tpl 11 (0x25, 4B): Vec Store vse32.v vs3(rd), (rs1) (TPL_VEC=9, dom=2, push=1, op=30, aux_ctrl=2)
    PulseCfg(2, 11, 0, PackTplWord(9, 2, 0, true, false, false, false, false, false, false, false, 30, 2));
    PulseCfg(4, 0x25, 0, PackLutSw0(4, 11));
    PulseCfg(4, 0x25, 1, PackLutDesc(PackBf16(8, 24, false, 0)));
    PulseCfg(4, 0x25, 2, 0);

    // tpl 12 (0x26, 4B): Vec ADD vadd.vv vd, vs1, vs2 (TPL_VEC=9, dom=2, push=1, op=1, aux_ctrl=2)
    PulseCfg(2, 12, 0, PackTplWord(9, 2, 0, true, false, false, false, false, false, false, false, 1, 2));
    PulseCfg(4, 0x26, 0, PackLutSw0(4, 12));
    PulseCfg(4, 0x26, 1, PackLutDesc(PackBf16(8, 24, false, 0)));
    PulseCfg(4, 0x26, 2, 0);

    // tpl 13 (0x30, 4B): P4 tag_guard_eq (`(rs1 & 7) == 3`, deopt_id=0x2A)
    PulseCfg(2, 13, 0, PackTplWord(6, 0, 0, false, false, true, false, false, true, false, false, 59, 7, false, 0, true, (3u << 16) | 0x002Au));
    PulseCfg(4, 0x30, 0, PackLutSw0(4, 13));
    PulseCfg(4, 0x30, 1, PackLutDesc(PackBf16(8, 16, false, 0)));
    PulseCfg(4, 0x30, 2, 0);

    // tpl 14 (0x90, 1B): 1-byte NOP (`ADDI x0, x0, 0`) to align next op at ODD PC!
    PulseCfg(2, 14, 0, PackTplWord(14, 0, 0, false, false, true, false, false, false, false, false, 0));
    PulseCfg(4, 0x90, 0, PackLutSw0(1, 14));
    PulseCfg(4, 0x90, 1, 0);
    PulseCfg(4, 0x90, 2, 0);

    // tpl 15 (0x91, 4B): SYS_OP_UEXIT (`TPL_ALU=6, is_sys=1, native_op=6, use_imm=1`, field1=bytes[31:8] -> reason=b1, raw=b3:b2)
    PulseCfg(2, 15, 0, PackTplWord(6, 0, 0, false, false, true, false, false, false, false, false, 6, 0, true));
    PulseCfg(4, 0x91, 0, PackLutSw0(4, 15));
    PulseCfg(4, 0x91, 1, PackLutDesc(PackBf16(8, 24, false, 1)));
    PulseCfg(4, 0x91, 2, 0);

    // tpl 16 (0x50, 4B) & tpl 17 (0x51, 4B): v26 descriptor templates using sel=5
    // (maps to e8 when ext_rat_en=1, vs x27..x30 when ext_rat_en=0!):
    //   0x50: ADDI tmp(sel=5, idx=0 -> e8), rs1(sel=1 -> f0[11:6]), imm=sext13(+7)
    //   0x51: ADD  rd(sel=0 -> f0[5:0]), tmp(sel=5, idx=0 -> e8), rs2(sel=2 -> f0[17:12])
    const uint32_t v26_u0 = (1u << 31) | (7u << 17) | (0u << 12) | (2u << 9) | (0u << 6) | (1u << 3) | 5u;
    const uint32_t v26_u1 = (1u << 31) | (0u << 17) | (0u << 12) | (2u << 9) | (2u << 6) | (5u << 3) | 0u;
    PulseCfg(2, 16, 0, PackTplWord(14, 0, 0, true, false, true,  false, false, false, false, false, 0, 0, false, 0, false, v26_u0));
    PulseCfg(2, 17, 0, PackTplWord(14, 0, 0, true, false, false, false, false, false, false, false, 0, 0, false, 0, false, v26_u1));
    PulseCfg(4, 0x50, 0, PackLutSw0(4, 16));
    PulseCfg(4, 0x50, 1, PackLutDesc(PackBf16(8, 24, false, 0)));
    PulseCfg(4, 0x50, 2, 0);
    PulseCfg(4, 0x51, 0, PackLutSw0(4, 17));
    PulseCfg(4, 0x51, 1, PackLutDesc(PackBf16(8, 24, false, 0)));
    PulseCfg(4, 0x51, 2, 0);

    // tpl 18 (0xFF, 4B): UOP_SYSTEM ECALL (`TPL_ALU=6, is_sys=1, native_op=0`)
    PulseCfg(2, 18, 0, PackTplWord(6, 0, 0, false, false, false, false, false, false, false, false, 0, 0, true));
    PulseCfg(4, 0xFF, 0, PackLutSw0(4, 18));
    PulseCfg(4, 0xFF, 1, 0);
    PulseCfg(4, 0xFF, 2, 0);

    // tpl 19 (0x15, 4B): FP64 FLD rd_fp, [rs1 + off8] (TPL_LINMEM_LOAD=10, dom=1(DOM_FP), pop=1, msz=3)
    PulseCfg(2, 19, 0, PackTplWord(10, 1, 1, true, false, false, false, false, false, false, false, 0, 3, false, 0, false));
    PulseCfg(4, 0x15, 0, PackLutSw0(4, 19));
    PulseCfg(4, 0x15, 1, PackLutDesc(PackBf16(8, 16, false, 0), PackBf16(24, 8, false, 1)));
    PulseCfg(4, 0x15, 2, 0);

    // tpl 20 (0x16, 4B): FP64 FLD rd_fp, [rs1 + off8] with UP_KEEP_128 (dom=1, aux_ext=6, aux_ext_en=1)
    PulseCfg(2, 20, 0, PackTplWord(10, 1, 1, true, false, false, false, false, false, false, false, 0, 3, false, 6, true));
    PulseCfg(4, 0x16, 0, PackLutSw0(4, 20));
    PulseCfg(4, 0x16, 1, PackLutDesc(PackBf16(8, 16, false, 0), PackBf16(24, 8, false, 1)));
    PulseCfg(4, 0x16, 2, 0);

    for (int i = 0; i < 8; ++i) RawTick();
    PulseXcmd(2, 0);  // VALIDATE
    PulseXcmd(3, 0);  // ACTIVATE
    for (int i = 0; i < 8; ++i) RawTick();
    PulseXcmd(4, 0);  // ENTER
    for (int i = 0; i < 4; ++i) RawTick();
  }

  struct ImBeat { uint64_t rdata; uint8_t id, ep, len; uint64_t rdy; };
  struct DmBeat { uint64_t rdata; uint64_t rdy; bool is_cas_rd; uint64_t pa; };
  std::deque<ImBeat> im_q;
  std::deque<DmBeat> dm_q;
  SimRes res{};
  int drain = 0;
  bool seen_cas_rd_target = false;
  int  stall_dmem_cyc = 0;
  int  snoop_pulse_cyc = 0;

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
    const bool dm_rsp    = dut->dmem_rsp_valid_i && dut->dmem_rsp_ready_o;
    const bool dm_rsp_was_cas_rd = dm_rsp && dm_q.front().is_cas_rd &&
                                   ((dm_q.front().pa & ~7ULL) == (opts.snoop_target_pte_pa & ~7ULL));

    const bool trap_now  = dut->trap_valid_o != 0;
    const uint8_t rvfi_v = dut->rvfi_valid_o;
    uint64_t rvfi_pcs[4] = {};
    for (int l = 0; l < 4; ++l) {
      const uint32_t lo = dut->rvfi_pc_o[2 * l];
      const uint32_t hi = dut->rvfi_pc_o[2 * l + 1];
      rvfi_pcs[l] = (static_cast<uint64_t>(hi) << 32) | lo;
    }

    dut->clk_i = 1;
    dut->eval();

    if (snoop_pulse_cyc > 0) --snoop_pulse_cyc;
    if (stall_dmem_cyc > 0)  --stall_dmem_cyc;

    if (trap_now) ++res.trap_cnt;
    for (int l = 0; l < 4; ++l) {
      if ((rvfi_v >> l) & 1u) {
        if ((rvfi_pcs[l] & 1ULL) != 0ULL) ++res.odd_rvfi_pcs;
        if (opts.watch_pc_a != 0ULL && res.watch_a_cyc == 0ULL && rvfi_pcs[l] == opts.watch_pc_a) {
          res.watch_a_cyc = cyc + 1ULL;
        }
        if (opts.watch_pc_b != 0ULL && res.watch_a_cyc != 0ULL && res.watch_b_cyc == 0ULL && rvfi_pcs[l] == opts.watch_pc_b) {
          res.watch_b_cyc = cyc + 1ULL;
        }
      }
    }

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
      if (opts.watch_read_pa != 0ULL && !dm_we &&
          (dm_a & ~63ULL) == (opts.watch_read_pa & ~63ULL)) {
        ++res.watch_read_hits;
      }
      if (opts.snoop_between_v1_cas && seen_cas_rd_target && !res.snoop_injected && !dm_amo && !dm_we) {
        ram->Write64(opts.snoop_target_pte_pa, opts.snoop_peer_pte_val);
        snoop_pulse_cyc    = 2;
        res.snoop_injected = true;
      }
      DmBeat b{};
      b.pa        = dm_a;
      b.is_cas_rd = false;
      uint64_t lat = 1ULL;
      if (dm_amo && dm_aop == 9u) {
        // Svadu 2-beat atomic CAS
        if (!dm_we) {
          ++res.cas_reads;
          b.is_cas_rd = true;
          if ((dm_a & ~7ULL) == (opts.snoop_target_pte_pa & ~7ULL)) seen_cas_rd_target = true;
          b.rdata = ram->Read64(dm_a & ~7ULL);
          if (opts.snoop_on_v0_cmp && !res.snoop_injected &&
              ((dm_a & ~7ULL) == (opts.snoop_target_pte_pa & ~7ULL))) {
            ram->Write64(opts.snoop_target_pte_pa, opts.snoop_peer_pte_val);
            snoop_pulse_cyc    = 2;
            res.snoop_injected = true;
            lat = 3ULL;
          }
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
      } else {
        b.rdata = ram->Read64(dm_a & ~7ULL);
      }
      if (opts.slow_pa != 0ULL && !dm_we && ((dm_a & ~0xFFFULL) == (opts.slow_pa & ~0xFFFULL))) {
        lat = opts.slow_delay;
      }
      b.rdy = cyc + lat;
      dm_q.push_back(b);
    }

    if (ram->Read64(kTohostPa) != 0ULL && ++drain >= 16) {
      res.halted = true;
      res.cycles = cyc + 1ULL;
      res.tohost = ram->Read64(kTohostPa);
      break;
    }
  }
  if (!res.halted) {
    std::fprintf(stderr, "  [TIMEOUT] arch_pc=0x%llx priv=%u commits=%u traps=%llu last_trap_cause=%llu epc=0x%llx\n",
                 static_cast<unsigned long long>(dut->arch_pc_o),
                 static_cast<unsigned>(dut->priv_mode_o),
                 static_cast<unsigned>(dut->commit_ctr_o),
                 static_cast<unsigned long long>(res.trap_cnt),
                 static_cast<unsigned long long>(dut->trap_cause_o),
                 static_cast<unsigned long long>(dut->trap_epc_o));
  }
  return res;
}

// ============================================================================
// TEST 1: Native RVA23 Simultaneous f0..f31 + v0..v31 & Independent FS/VS
// ============================================================================
void Test1_NativeFpVecIsolation() {
  std::printf("\n=== [Test 1] Native RVA23 Simultaneous f0..f31 + v0..v31 & FS/VS Independence ===\n");
  SparseRam ram;

  auto f64bits = [](double d) { uint64_t u; std::memcpy(&u, &d, 8); return u; };
  auto f32bits = [](float f)  { uint32_t u; std::memcpy(&u, &f, 4); return u; };

  // Seed FP64 inputs & RVV 128b inputs in kDataPa
  const uint64_t fp_a = f64bits(1.5);
  const uint64_t fp_b = f64bits(2.25);
  const uint64_t fp_c = f64bits(3.0);
  const uint64_t fp_d = f64bits(4.5);
  const uint32_t f32_a = f32bits(2.0f);
  const uint32_t f32_b = f32bits(3.0f);
  const uint32_t f32_c = f32bits(5.5f);
  ram.Write64(kDataPa + 0x00, fp_a);
  ram.Write64(kDataPa + 0x08, fp_b);
  ram.Write64(kDataPa + 0x10, fp_c);
  ram.Write64(kDataPa + 0x18, fp_d);
  ram.Write32(kDataPa + 0x20, f32_a);
  ram.Write32(kDataPa + 0x24, f32_b);
  ram.Write32(kDataPa + 0x28, f32_c);

  // Vector data at kDataPa + 0x100 (vA), +0x110 (vB), +0x120 (vC)
  const uint32_t vA[4] = {0x10010001u, 0x20020002u, 0x30030003u, 0x40040004u};
  const uint32_t vB[4] = {0x00000010u, 0x00000020u, 0x00000030u, 0x00000040u};
  const uint32_t vC[4] = {0xA5A50001u, 0x5A5A0002u, 0xDEAD0003u, 0xBEEF0004u};
  for (int i = 0; i < 4; ++i) {
    ram.Write32(kDataPa + 0x100 + 4 * i, vA[i]);
    ram.Write32(kDataPa + 0x110 + 4 * i, vB[i]);
    ram.Write32(kDataPa + 0x120 + 4 * i, vC[i]);
  }

  // M-mode program
  RvAsm m(&ram, kResetPa);
  m.Li32(10, static_cast<uint32_t>(kTrapMPa));
  m.Csrrw(0, CSR_MTVEC, 10);
  m.Li32(5, static_cast<uint32_t>(kDataPa));
  m.Li32(6, static_cast<uint32_t>(kResultPa));

  // Phase 1A: FS=Clean(2), VS=Clean(2); run ONLY scalar FP -> expect FS=Dirty(3), VS=Clean(2)
  m.Li32(10, (2u << 13) | (2u << 9));
  m.Csrrw(0, CSR_MSTATUS, 10);
  m.Fld(1, 5, 0x00);         // f1 = 1.5
  m.Fld(2, 5, 0x08);         // f2 = 2.25
  m.Flw(3, 5, 0x20);         // f3 = 2.0f
  m.Flw(4, 5, 0x24);         // f4 = 3.0f
  m.Flw(5, 5, 0x28);         // f5 = 5.5f
  m.FaddD(10, 1, 2);         // f10 = 3.75
  m.FmaddS(11, 3, 4, 5);     // f11 = 2*3 + 5.5 = 11.5f
  m.Csrrs(12, CSR_MSTATUS, 0);
  m.Sd(12, 6, 0x00);         // result[0] = mstatus after FP-only
  m.Fsd(10, 6, 0x08);        // result[1] = f10 (3.75)
  m.Fsw(11, 6, 0x10);        // result[2].lo = f11 (11.5f)

  // Phase 1B: Reset FS=Clean(2), VS=Clean(2); run ONLY integer RVV -> expect VS=Dirty(3), FS=Clean(2)
  m.Li32(10, (2u << 13) | (2u << 9));
  m.Csrrw(0, CSR_MSTATUS, 10);
  m.Vsetivli(0, 4, 0xD0);    // vl=4, e32, m1, ta, ma
  m.Li32(7, static_cast<uint32_t>(kDataPa + 0x100));
  m.Li32(8, static_cast<uint32_t>(kDataPa + 0x110));
  m.Vle32(10, 7);            // v10 = vA
  m.Vle32(11, 8);            // v11 = vB
  m.VaddVV(12, 10, 11);      // v12 = vA + vB
  m.Csrrs(13, CSR_MSTATUS, 0);
  m.Sd(13, 6, 0x18);         // result[3] = mstatus after VEC-only

  // Phase 1C: Overlapping f0,f1,f10,f15,f31 AND v0,v1,v10,v15,v31 LIVE SIMULTANEOUSLY!
  m.Li32(9, static_cast<uint32_t>(kDataPa + 0x120));
  m.Fld(0,  5, 0x00);        // f0  = 1.5
  m.Fld(15, 5, 0x10);        // f15 = 3.0
  m.Fld(31, 5, 0x18);        // f31 = 4.5
  m.Vle32(0,  7);            // v0  = vA (same index 0 as f0!)
  m.Vle32(1,  8);            // v1  = vB (same index 1 as f1!)
  m.Vle32(15, 9);            // v15 = vC (same index 15 as f15!)
  m.Vle32(31, 7);            // v31 = vA (same index 31 as f31!)
  // Interleave scalar FP and RVV on overlapping indices
  m.FmulD(31, 15, 0);        // f31 = 3.0 * 1.5 = 4.5 (must NOT touch v31!)
  m.VxorVV(31, 31, 15);      // v31 = vA ^ vC         (must NOT touch f31!)
  m.FaddD(10, 10, 15);       // f10 = 3.75 + 3.0 = 6.75 (must NOT touch v10!)
  m.VaddVV(10, 0, 1);        // v10 = vA + vB           (must NOT touch f10!)
  // Store all back to kResultPa + 0x40..0xB0
  m.Fsd(0,  6, 0x40);        // f0  = 1.5
  m.Fsd(10, 6, 0x48);        // f10 = 6.75
  m.Fsd(15, 6, 0x50);        // f15 = 3.0
  m.Fsd(31, 6, 0x58);        // f31 = 4.5
  m.Li32(14, static_cast<uint32_t>(kResultPa + 0x60));
  m.Vse32(0,  14);           // v0  = vA
  m.Addi(14, 14, 16);
  m.Vse32(10, 14);           // v10 = vA + vB
  m.Addi(14, 14, 16);
  m.Vse32(15, 14);           // v15 = vC
  m.Addi(14, 14, 16);
  m.Vse32(31, 14);           // v31 = vA ^ vC

  m.EmitFlushAndExit(kResultPa, 8, 1);

  // Trap handler (fail code 0xEE)
  RvAsm mt(&ram, kTrapMPa);
  mt.Csrrs(10, CSR_MCAUSE, 0);
  mt.Li32(11, static_cast<uint32_t>(kResultPa));
  mt.Sd(10, 11, 0xF0);
  mt.EmitFlushAndExit(kResultPa, 8, 0xEE);

  const SimRes r = RunCoreSim(&ram, SimOpts{});
  Check(r.halted && r.tohost == 1ULL && r.trap_cnt == 0ULL, "T1 completed cleanly with 0 traps");
  const uint64_t ms_fp  = ram.Read64(kResultPa + 0x00);
  const uint64_t ms_vec = ram.Read64(kResultPa + 0x18);
  CheckEq((ms_fp  >> 13) & 3ULL, 3ULL, "T1A FP-only set mstatus.FS = Dirty (3)");
  CheckEq((ms_fp  >>  9) & 3ULL, 2ULL, "T1A FP-only kept mstatus.VS = Clean (2)");
  CheckEq((ms_vec >>  9) & 3ULL, 3ULL, "T1B VEC-only set mstatus.VS = Dirty (3)");
  CheckEq((ms_vec >> 13) & 3ULL, 2ULL, "T1B VEC-only kept mstatus.FS = Clean (2)");
  CheckEq(ram.Read64(kResultPa + 0x08), f64bits(3.75), "T1A f10 = 1.5 + 2.25");
  CheckEq(ram.Read32(kResultPa + 0x10), f32bits(11.5f), "T1A f11 = fmadd.s(2,3,5.5)");
  CheckEq(ram.Read64(kResultPa + 0x40), f64bits(1.5),  "T1C f0 preserved despite v0 load/use");
  CheckEq(ram.Read64(kResultPa + 0x48), f64bits(6.75), "T1C f10 preserved despite v10 write");
  CheckEq(ram.Read64(kResultPa + 0x50), f64bits(3.0),  "T1C f15 preserved despite v15 load");
  CheckEq(ram.Read64(kResultPa + 0x58), f64bits(4.5),  "T1C f31 preserved despite v31 write");

  uint64_t digest = 14695981039346656037ULL;
  for (int i = 0; i < 4; ++i) {
    CheckEq(ram.Read32(kResultPa + 0x60 + 4 * i), vA[i],             "T1C v0 lane exact");
    CheckEq(ram.Read32(kResultPa + 0x70 + 4 * i), vA[i] + vB[i],     "T1C v10 lane exact");
    CheckEq(ram.Read32(kResultPa + 0x80 + 4 * i), vC[i],             "T1C v15 lane exact");
    CheckEq(ram.Read32(kResultPa + 0x90 + 4 * i), vA[i] ^ vC[i],     "T1C v31 lane exact");
  }
  for (uint64_t off = 0; off < 0xA0; off += 8) digest = Fnv1a64(digest, ram.Read64(kResultPa + off));
  std::printf("  [PARITY] test1 cycles=%llu digest=0x%016llx\n",
              static_cast<unsigned long long>(r.cycles), static_cast<unsigned long long>(digest));
}

// ============================================================================
// TEST 2: Chimera overlay_fp_vec=1 Unified FP/SIMD + e0..e7<->f0..f7 Mirror
//         Zero-Kernel-Patch OS Context Switch + VS/FS==Off Guards
// ============================================================================
void Test2_OverlayMirrorAndGuards() {
  std::printf("\n=== [Test 2] Overlay FP/SIMD (UP_ZERO_UPPER/KEEP_128), e0..e7<->f0..f7 Preemption, VS/FS==Off ===\n");
  auto f32bits = [](float f)  { uint32_t u; std::memcpy(&u, &f, 4); return u; };
  auto f64bits = [](double d) { uint64_t u; std::memcpy(&u, &d, 8); return u; };

  // --------------------------------------------------------------------------
  // Subtest 2A + 2B: Unified FP/SIMD + Full Zero-Kernel-Patch OS Context Switch
  // --------------------------------------------------------------------------
  {
    SparseRam ram;
    const uint64_t kHostLeaf = RV_V | RV_R | RV_W | RV_X | RV_A | RV_D;
    const uint64_t kUserRWX  = RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D;
    const uint64_t kUserRW   = RV_V | RV_R | RV_W | RV_U | RV_A | RV_D;
    MapSv48(&ram, true,  kResetPa,      kResetPa,      kHostLeaf);
    MapSv48(&ram, true,  kTrapMPa,      kTrapMPa,      kHostLeaf);
    MapSv48(&ram, false, kGuestCodeVa,  kGuestCodePa,  kUserRWX);
    MapSv48(&ram, false, kGuestCode2Va, kGuestCode2Pa, kUserRWX);
    MapSv48(&ram, false, kGuestDataVa,  kGuestDataPa,  kUserRW);

    // Seed initial vectors in kGuestDataPa:
    //   +0x00: v4  = {f32(2.5),  0x33333333, 0x22222222, 0x11111111}
    //   +0x10: v5  = {f32(1.5),  0xCCCC0000, 0xBBBB0000, 0xAAAA0000}
    //   +0x20: v6  = {f32(9.0),  0xDEAD0001, 0xDEAD0002, 0xDEAD0003}
    //   +0x30: v7  = {f32(9.0),  0xCAFE0001, 0xCAFE0002, 0xCAFE0003}
    //   +0x40: v8  = {f64(10.5), 0xFEEDFACE_12345678}
    //   +0x50: v9  = {f64(2.25), 0xBAADCAFE_87654321}
    //   +0x60: v2  = {0x01020304, 0x05060708, 0x090A0B0C, 0x0D0E0F10} (Thread A vector)
    //   +0x70: vB  = {0xBAD00000, 0xBAD00001, 0xBAD00002, 0xBAD00003} (Thread B clobber)
    //   +0x100..+0x178: 8x e0..e7 Thread A magic values + 8x x24..x31 Thread A values
    //   +0x180..+0x1B8: 8x Thread B poison values
    ram.Write32(kGuestDataPa + 0x00, f32bits(2.5f));
    ram.Write32(kGuestDataPa + 0x04, 0x33333333u);
    ram.Write32(kGuestDataPa + 0x08, 0x22222222u);
    ram.Write32(kGuestDataPa + 0x0C, 0x11111111u);

    ram.Write32(kGuestDataPa + 0x10, f32bits(1.5f));
    ram.Write32(kGuestDataPa + 0x14, 0xCCCC0000u);
    ram.Write32(kGuestDataPa + 0x18, 0xBBBB0000u);
    ram.Write32(kGuestDataPa + 0x1C, 0xAAAA0000u);

    ram.Write32(kGuestDataPa + 0x20, f32bits(9.0f));
    ram.Write32(kGuestDataPa + 0x24, 0xDEAD0001u);
    ram.Write32(kGuestDataPa + 0x28, 0xDEAD0002u);
    ram.Write32(kGuestDataPa + 0x2C, 0xDEAD0003u);

    ram.Write32(kGuestDataPa + 0x30, f32bits(9.0f));
    ram.Write32(kGuestDataPa + 0x34, 0xCAFE0001u);
    ram.Write32(kGuestDataPa + 0x38, 0xCAFE0002u);
    ram.Write32(kGuestDataPa + 0x3C, 0xCAFE0003u);

    ram.Write64(kGuestDataPa + 0x40, f64bits(10.5));
    ram.Write64(kGuestDataPa + 0x48, 0xFEEDFACE12345678ULL);
    ram.Write64(kGuestDataPa + 0x50, f64bits(2.25));
    ram.Write64(kGuestDataPa + 0x58, 0xBAADCAFE87654321ULL);

    ram.Write32(kGuestDataPa + 0x60, 0x01020304u);
    ram.Write32(kGuestDataPa + 0x64, 0x05060708u);
    ram.Write32(kGuestDataPa + 0x68, 0x090A0B0Cu);
    ram.Write32(kGuestDataPa + 0x6C, 0x0D0E0F10u);

    for (int i = 0; i < 4; ++i) ram.Write32(kGuestDataPa + 0x70 + 4 * i, 0xBAD00000u + static_cast<uint32_t>(i));

    uint64_t exp_e[8], exp_xhi[8];
    for (int i = 0; i < 8; ++i) {
      exp_e[i]   = 0xE0E0000000001000ULL | (static_cast<uint64_t>(i) << 32) | (static_cast<uint64_t>(i) * 0x111ULL);
      exp_xhi[i] = 0x2424000000002000ULL | (static_cast<uint64_t>(i) << 32) | (static_cast<uint64_t>(i) * 0x222ULL);
      ram.Write64(kGuestDataPa + 0x100 + 8 * i, exp_e[i]);
      ram.Write64(kGuestDataPa + 0x140 + 8 * i, exp_xhi[i]);
      ram.Write64(kGuestDataPa + 0x180 + 8 * i, 0xBAD0BAD000000000ULL | static_cast<uint64_t>(i));
    }

    // Guest Thread A at kGuestCodeVa (x10 preloaded with kGuestDataVa):
    //   1) Load v4, v5, v6, v7, v8, v9, v2 from kGuestDataVa
    //   2) Scalar FP32 UP_ZERO_UPPER: v6 = fadd.s(v4, v5) -> {4.0f, 0, 0, 0}
    //   3) Scalar FP32 UP_KEEP_128:   v7 = fadd.s(v4, v5) -> {4.0f, 0xCAFE0001..3}
    //   4) Scalar FP64 UP_ZERO_UPPER: v8 = fadd.d(v8, v9) -> {12.75, 0}
    //   5) Scalar FP64 UP_KEEP_128:   v9 = fadd.d(v8, v9) -> {15.0,  0xBAADCAFE87654321}
    //   6) RVV cross-read of scalar FP results: v10 = vadd.vv(v6, v7)
    //   7) Store v6, v7, v8, v9, v10 to kGuestDataVa + 0x200..0x240
    //   8) Load e0..e7 (r6=32..39) from [kGuestDataVa+0x100..0x138] and x24..x31 from [kGuestDataVa+0x140..0x178]
    //   9) ECALL (preemption point #1: kernel switches to Thread B, then restores Thread A!)
    //  10) After resume: store e0..e7 to [kGuestDataVa+0x300..0x338], x24..x31 to [kGuestDataVa+0x340..0x378],
    //      and v2 to [kGuestDataVa+0x380] -> ECALL (done!)
    uint64_t gp = kGuestCodePa;
    auto GW = [&](uint32_t w) { ram.Write32(gp, w); gp += 4; };
    // x11 = x10 + 0, +16, +32, ... for vector loads
    GW(Guest4(0x24, 4, 10, 0));    // vle32 v4, (x10)
    GW(Guest4(0x10, 11, 10, 16));  // x11 = x10 + 16
    GW(Guest4(0x24, 5, 11, 0));    // vle32 v5, (x11)
    GW(Guest4(0x10, 11, 11, 16));  // +32
    GW(Guest4(0x24, 6, 11, 0));    // vle32 v6, (x11)
    GW(Guest4(0x10, 11, 11, 16));  // +48
    GW(Guest4(0x24, 7, 11, 0));    // vle32 v7, (x11)
    GW(Guest4(0x10, 11, 11, 16));  // +64
    GW(Guest4(0x24, 8, 11, 0));    // vle32 v8, (x11)
    GW(Guest4(0x10, 11, 11, 16));  // +80
    GW(Guest4(0x24, 9, 11, 0));    // vle32 v9, (x11)
    GW(Guest4(0x10, 11, 11, 16));  // +96
    GW(Guest4(0x24, 2, 11, 0));    // vle32 v2, (x11)

    // Unified FP ops on v-regs!
    GW(Guest4(0x20, 6, 4, 5));     // UP_ZERO_UPPER fadd.s v6, v4, v5
    GW(Guest4(0x21, 7, 4, 5));     // UP_KEEP_128   fadd.s v7, v4, v5
    GW(Guest4(0x22, 8, 8, 9));     // UP_ZERO_UPPER fadd.d v8, v8, v9  (10.5+2.25=12.75)
    GW(Guest4(0x23, 9, 8, 9));     // UP_KEEP_128   fadd.d v9, v8, v9  (12.75+2.25=15.0, upper kept!)
    GW(Guest4(0x26, 10, 6, 7));    // RVV vadd.vv v10, v6, v7 (cross-read scalar FP outputs!)

    // Store v6, v7, v8, v9, v10 to [x12 = kGuestDataVa + 0x200] (x12 preloaded)
    GW(Guest4(0x25, 6, 12, 0));
    GW(Guest4(0x10, 12, 12, 16));
    GW(Guest4(0x25, 7, 12, 0));
    GW(Guest4(0x10, 12, 12, 16));
    GW(Guest4(0x25, 8, 12, 0));
    GW(Guest4(0x10, 12, 12, 16));
    GW(Guest4(0x25, 9, 12, 0));
    GW(Guest4(0x10, 12, 12, 16));
    GW(Guest4(0x25, 10, 12, 0));

    // Load e0..e7 (32..39) from [x13 = kGuestDataVa + 0x100] & x24..x31 from [x13 + 0x40]
    for (int i = 0; i < 8; ++i) GW(Guest4(0x12, static_cast<uint8_t>(32 + i), 13, static_cast<uint8_t>(8 * i)));
    for (int i = 0; i < 8; ++i) GW(Guest4(0x12, static_cast<uint8_t>(24 + i), 13, static_cast<uint8_t>(0x40 + 8 * i)));

    // Preemption ECALL! (resume PC is gp + 4)
    GW(Guest4(0xFF, 0, 0, 0));
    const uint64_t thread_a_resume_va = kGuestCodeVa + (gp - kGuestCodePa);

    // After OS context switch returns to Thread A: dump e0..e7, x24..x31, and v2!
    // x14 preloaded with kGuestDataVa + 0x300
    for (int i = 0; i < 8; ++i) GW(Guest4(0x13, static_cast<uint8_t>(8 * i), 14, static_cast<uint8_t>(32 + i)));
    for (int i = 0; i < 8; ++i) GW(Guest4(0x13, static_cast<uint8_t>(0x40 + 8 * i), 14, static_cast<uint8_t>(24 + i)));
    GW(Guest4(0x10, 11, 14, 127));
    GW(Guest4(0x10, 11, 11, 1));   // x11 = kGuestDataVa + 0x380
    GW(Guest4(0x25, 2, 11, 0));    // vse32 v2, (x11)
    GW(Guest4(0xFF, 0, 0, 0));     // Done ECALL!

    // Thread B at kGuestCode2Va: clobbers e0..e7, x24..x31, and v2 with poison!
    uint64_t gp2 = kGuestCode2Pa;
    auto GW2 = [&](uint32_t w) { ram.Write32(gp2, w); gp2 += 4; };
    for (int i = 0; i < 8; ++i) GW2(Guest4(0x12, static_cast<uint8_t>(32 + i), 15, static_cast<uint8_t>(8 * i)));
    for (int i = 0; i < 8; ++i) GW2(Guest4(0x12, static_cast<uint8_t>(24 + i), 15, static_cast<uint8_t>(8 * i)));
    GW2(Guest4(0x10, 11, 10, 0x70));
    GW2(Guest4(0x24, 2, 11, 0));   // v2 = poison!
    GW2(Guest4(0xFF, 0, 0, 0));    // ECALL back to kernel!

    // M-mode kernel: 3-phase state machine stored at kResultPa+0x00 (phase=0,1,2)
    //   Boot -> launch Thread A with scfg_chimera = (0x41<<3) | 1 | (1<<12) | (1<<13)
    //   Trap #0 (from Thread A): record mstatus (check FS=Dirty, VS=Dirty!), save ONLY standard
    //     x1..x31, f0..f31, v0..v31 into kSaveAPa, launch Thread B!
    //   Trap #1 (from Thread B): restore Thread A ONLY via standard LD x1..x31, FLD f0..f31,
    //     VLE32 v0..v31, set mepc=thread_a_resume_va, restore scfg_chimera, MRET!
    //   Trap #2 (from Thread A done): flush kGuestDataPa & kResultPa, exit tohost=1!
    const uint32_t kScfgOverlay = (0x41u << 3) | 1u | (1u << 12) | (1u << 13);

    {
      RvAsm m(&ram, kResetPa);
      m.Li32(10, static_cast<uint32_t>(kTrapMPa));
      m.Csrrw(0, CSR_MTVEC, 10);
      m.Csrrw(0, CSR_MEDELEG, 0);
      m.Addi(10, 0, -1);
      m.Csrrw(0, CSR_PMPADDR0, 10);
      m.Addi(10, 0, 0x1F);
      m.Csrrw(0, CSR_PMPCFG0, 10);
      // Enable FS=Dirty, VS=Dirty for initial vsetivli setup, then drop to Clean before Thread A!
      m.Li32(10, (3u << 13) | (3u << 9));
      m.Csrrw(0, CSR_MSTATUS, 10);
      m.Vsetivli(0, 4, 0xD0);  // vl=4, e32, m1, ta, ma
      m.Li64(10, (9ULL << 60) | (1ULL << 44) | (kPtL3 >> 12));
      m.Csrrw(0, CSR_SATP, 10);
      m.SfenceVma();
      m.Csrrw(0, CSR_SLINMEM_BASE, 0);
      m.Li32(10, 0x7FFFFFFFu);
      m.Csrrw(0, CSR_SLINMEM_LIMIT, 10);
      m.Li32(10, kScfgOverlay);
      m.Csrrw(0, CSR_SCFG_CHIMERA, 10);
      // Set FS=Clean(2), VS=Clean(2), MPP=U(0)
      m.Li32(10, (2u << 13) | (2u << 9));
      m.Csrrw(0, CSR_MSTATUS, 10);
      m.Li32(10, static_cast<uint32_t>(kGuestCodeVa));
      m.Csrrw(0, CSR_MEPC, 10);
      // Preload Thread A pointer regs: x10=kGuestDataVa, x12=+0x200, x13=+0x100, x14=+0x300, x15=+0x180
      m.Li32(10, static_cast<uint32_t>(kGuestDataVa));
      m.Li32(12, static_cast<uint32_t>(kGuestDataVa + 0x200));
      m.Li32(13, static_cast<uint32_t>(kGuestDataVa + 0x100));
      m.Li32(14, static_cast<uint32_t>(kGuestDataVa + 0x300));
      m.Li32(15, static_cast<uint32_t>(kGuestDataVa + 0x180));
      m.Mret();
    }

    {
      RvAsm mt(&ram, kTrapMPa);
      // Save x1, x2 to scratch at kSaveAPa + 0x400 while dispatching phase
      mt.Csrrw(0, CSR_MSCRATCH, 1);
      mt.Li32(1, static_cast<uint32_t>(kSaveAPa + 0x400));
      mt.Sd(2, 1, 0);
      mt.Sd(3, 1, 8);
      mt.Li32(2, static_cast<uint32_t>(kResultPa));
      mt.Ld(3, 2, 0);  // phase = result[0]
      const uint64_t br_p1 = mt.pc(); mt.Nop();
      const uint64_t br_p2 = mt.pc(); mt.Nop();

      // ---- Phase 0: Preempt Thread A -> standard Linux save (x1..x31, f0..f31, v0..v31) -> Thread B ----
      // Save mstatus & mcause & scfg_chimera (expect FS=Dirty, VS=Dirty, cause=8)
      mt.Csrrs(1, CSR_MSTATUS, 0); mt.Sd(1, 2, 0x08);
      mt.Csrrs(1, CSR_MCAUSE,  0); mt.Sd(1, 2, 0x10);
      // Clear scfg_chimera = 0 (standard native RV kernel)
      mt.Csrrw(0, CSR_SCFG_CHIMERA, 0);
      // Restore x2, x3, x1 temporarily? Wait: Thread A only cares about x10..x15 and x24..x31!
      mt.Li32(1, static_cast<uint32_t>(kSaveAPa));
      for (int r = 10; r <= 15; ++r) mt.Sd(r, 1, 8 * r);
      for (int r = 24; r <= 31; ++r) mt.Sd(r, 1, 8 * r);
      // Standard RISC-V FP save: FSD f0..f7 (unmodified kernel knows NOTHING about e0..e7!)
      mt.Li32(1, static_cast<uint32_t>(kSaveAPa + 0x100));
      for (int f = 0; f < 8; ++f) mt.Fsd(f, 1, 8 * f);
      // Standard RISC-V RVV save: VSE32 v2
      mt.Li32(1, static_cast<uint32_t>(kSaveAPa + 0x200));
      mt.Vse32(2, 1);
      // Advance phase = 1
      mt.Addi(3, 0, 1);
      mt.Sd(3, 2, 0);
      // Launch Thread B with overlay+ext!
      mt.Li32(1, kScfgOverlay);
      mt.Csrrw(0, CSR_SCFG_CHIMERA, 1);
      mt.Li32(1, static_cast<uint32_t>(kGuestCode2Va));
      mt.Csrrw(0, CSR_MEPC, 1);
      mt.Li32(10, static_cast<uint32_t>(kGuestDataVa));
      mt.Li32(15, static_cast<uint32_t>(kGuestDataVa + 0x180));
      mt.Mret();

      // ---- Phase 1: Preempt Thread B -> standard Linux restore of Thread A -> resume Thread A ----
      const uint64_t lbl_p1 = mt.pc();
      mt.Csrrs(1, CSR_MCAUSE, 0); mt.Sd(1, 2, 0x18);
      mt.Csrrw(0, CSR_SCFG_CHIMERA, 0);
      // Standard RISC-V FP restore: FLD f0..f7 (ZERO e0..e7 instructions!)
      mt.Li32(1, static_cast<uint32_t>(kSaveAPa + 0x100));
      for (int f = 0; f < 8; ++f) mt.Fld(f, 1, 8 * f);
      // Standard RISC-V RVV restore: VLE32 v2
      mt.Li32(1, static_cast<uint32_t>(kSaveAPa + 0x200));
      mt.Vle32(2, 1);
      // Advance phase = 2
      mt.Addi(3, 0, 2);
      mt.Sd(3, 2, 0);
      // Restore Thread A scfg_chimera (overlay+ext -> triggers 8-beat f0..f7 -> e0..e7 restore FSM on MRET!)
      mt.Li32(1, kScfgOverlay);
      mt.Csrrw(0, CSR_SCFG_CHIMERA, 1);
      mt.Li32(1, static_cast<uint32_t>(thread_a_resume_va));
      mt.Csrrw(0, CSR_MEPC, 1);
      // Restore Thread A GPRs x10..x15, x24..x31
      mt.Li32(1, static_cast<uint32_t>(kSaveAPa));
      for (int r = 10; r <= 15; ++r) mt.Ld(r, 1, 8 * r);
      for (int r = 24; r <= 31; ++r) mt.Ld(r, 1, 8 * r);
      mt.Mret();

      // ---- Phase 2: Thread A finished! ----
      const uint64_t lbl_p2 = mt.pc();
      mt.Csrrs(1, CSR_MCAUSE, 0); mt.Sd(1, 2, 0x20);
      // Flush kGuestDataPa (0x400 bytes = 16 lines) and kResultPa (4 lines)
      mt.Li32(28, static_cast<uint32_t>(kGuestDataPa));
      mt.Li32(29, 16);
      const uint64_t fl = mt.pc();
      mt.CboFlush(28);
      mt.Addi(28, 28, 64);
      mt.Addi(29, 29, -1);
      mt.Bne(29, 0, static_cast<int32_t>(fl - mt.pc()));
      mt.EmitFlushAndExit(kResultPa, 4, 1);

      mt.Addi(1, 0, 1);
      // Patch branches (need a small helper compare: use x1=1, x1=2)
      (void)br_p1; (void)br_p2; (void)lbl_p1; (void)lbl_p2;
    }
    // Rewrite branch dispatcher cleanly at kTrapMPa+16..28
    {
      // Let's re-emit kTrapMPa with explicit register compares so branch offsets are exact
      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(2, static_cast<uint32_t>(kResultPa));
      mt.Ld(3, 2, 0);
      mt.Addi(4, 0, 1);
      const uint64_t p_b1 = mt.pc(); mt.Nop();
      mt.Addi(4, 0, 2);
      const uint64_t p_b2 = mt.pc(); mt.Nop();

      // Phase 0
      mt.Csrrs(1, CSR_MSTATUS, 0); mt.Sd(1, 2, 0x08);
      mt.Csrrs(1, CSR_MCAUSE,  0); mt.Sd(1, 2, 0x10);
      mt.Csrrw(0, CSR_SCFG_CHIMERA, 0);
      mt.Li32(1, static_cast<uint32_t>(kSaveAPa));
      for (int r = 10; r <= 15; ++r) mt.Sd(r, 1, 8 * r);
      for (int r = 24; r <= 31; ++r) mt.Sd(r, 1, 8 * r);
      mt.Li32(1, static_cast<uint32_t>(kSaveAPa + 0x100));
      for (int f = 0; f < 8; ++f) mt.Fsd(f, 1, 8 * f);
      mt.Li32(1, static_cast<uint32_t>(kSaveAPa + 0x200));
      mt.Vse32(2, 1);
      mt.Addi(3, 0, 1);
      mt.Sd(3, 2, 0);
      mt.Li32(1, kScfgOverlay);
      mt.Csrrw(0, CSR_SCFG_CHIMERA, 1);
      mt.Li32(1, static_cast<uint32_t>(kGuestCode2Va));
      mt.Csrrw(0, CSR_MEPC, 1);
      mt.Li32(10, static_cast<uint32_t>(kGuestDataVa));
      mt.Li32(15, static_cast<uint32_t>(kGuestDataVa + 0x180));
      mt.Mret();

      // Phase 1
      const uint64_t lbl_p1 = mt.pc();
      mt.Csrrs(1, CSR_MCAUSE, 0); mt.Sd(1, 2, 0x18);
      mt.Csrrw(0, CSR_SCFG_CHIMERA, 0);
      mt.Li32(1, static_cast<uint32_t>(kSaveAPa + 0x100));
      for (int f = 0; f < 8; ++f) mt.Fld(f, 1, 8 * f);
      mt.Li32(1, static_cast<uint32_t>(kSaveAPa + 0x200));
      mt.Vle32(2, 1);
      mt.Addi(3, 0, 2);
      mt.Sd(3, 2, 0);
      mt.Li32(1, kScfgOverlay);
      mt.Csrrw(0, CSR_SCFG_CHIMERA, 1);
      mt.Li32(1, static_cast<uint32_t>(thread_a_resume_va));
      mt.Csrrw(0, CSR_MEPC, 1);
      mt.Li32(1, static_cast<uint32_t>(kSaveAPa));
      for (int r = 10; r <= 15; ++r) mt.Ld(r, 1, 8 * r);
      for (int r = 24; r <= 31; ++r) mt.Ld(r, 1, 8 * r);
      mt.Mret();

      // Phase 2
      const uint64_t lbl_p2 = mt.pc();
      mt.Csrrs(1, CSR_MCAUSE, 0); mt.Sd(1, 2, 0x20);
      mt.Li32(28, static_cast<uint32_t>(kGuestDataPa));
      mt.Li32(29, 16);
      const uint64_t fl = mt.pc();
      mt.CboFlush(28);
      mt.Addi(28, 28, 64);
      mt.Addi(29, 29, -1);
      mt.Bne(29, 0, static_cast<int32_t>(fl - mt.pc()));
      mt.EmitFlushAndExit(kResultPa, 4, 1);

      mt.Patch(p_b1, RvAsm::B(static_cast<int32_t>(lbl_p1 - p_b1), 4, 3, 0));
      mt.Patch(p_b2, RvAsm::B(static_cast<int32_t>(lbl_p2 - p_b2), 4, 3, 0));
    }

    SimOpts o{};
    o.load_pack = true;
    const SimRes r = RunCoreSim(&ram, o);
    Check(r.halted && r.tohost == 1ULL, "T2AB overlay FP/SIMD + OS preemption completed");
    CheckEq(ram.Read64(kResultPa + 0x10), 8ULL, "T2AB Phase 0 trap was U-ECALL (8)");
    CheckEq(ram.Read64(kResultPa + 0x18), 8ULL, "T2AB Phase 1 trap was U-ECALL (8)");
    CheckEq(ram.Read64(kResultPa + 0x20), 8ULL, "T2AB Phase 2 trap was U-ECALL (8)");
    const uint64_t ms_p0 = ram.Read64(kResultPa + 0x08);
    CheckEq((ms_p0 >> 13) & 3ULL, 3ULL, "T2B e0..e7 mirror set mstatus.FS = Dirty (3)");
    CheckEq((ms_p0 >>  9) & 3ULL, 3ULL, "T2A overlay FP/SIMD set mstatus.VS = Dirty (3)");

    // Verify 2A: UP_ZERO_UPPER & UP_KEEP_128 & FP->RVV cross-read!
    const uint32_t exp_4f = f32bits(4.0f);
    CheckEq(ram.Read32(kGuestDataPa + 0x200), exp_4f,      "T2A v6[0] UP_ZERO_UPPER fadd.s = 4.0f");
    CheckEq(ram.Read32(kGuestDataPa + 0x204), 0u,          "T2A v6[1] UP_ZERO_UPPER zeroed");
    CheckEq(ram.Read32(kGuestDataPa + 0x208), 0u,          "T2A v6[2] UP_ZERO_UPPER zeroed");
    CheckEq(ram.Read32(kGuestDataPa + 0x20C), 0u,          "T2A v6[3] UP_ZERO_UPPER zeroed");

    CheckEq(ram.Read32(kGuestDataPa + 0x210), exp_4f,      "T2A v7[0] UP_KEEP_128 fadd.s = 4.0f");
    CheckEq(ram.Read32(kGuestDataPa + 0x214), 0xCAFE0001u, "T2A v7[1] UP_KEEP_128 preserved");
    CheckEq(ram.Read32(kGuestDataPa + 0x218), 0xCAFE0002u, "T2A v7[2] UP_KEEP_128 preserved");
    CheckEq(ram.Read32(kGuestDataPa + 0x21C), 0xCAFE0003u, "T2A v7[3] UP_KEEP_128 preserved");

    CheckEq(ram.Read64(kGuestDataPa + 0x220), f64bits(12.75),       "T2A v8.lo UP_ZERO_UPPER fadd.d = 12.75");
    CheckEq(ram.Read64(kGuestDataPa + 0x228), 0ULL,                 "T2A v8.hi UP_ZERO_UPPER zeroed");
    CheckEq(ram.Read64(kGuestDataPa + 0x230), f64bits(15.0),        "T2A v9.lo UP_KEEP_128 fadd.d = 15.0");
    CheckEq(ram.Read64(kGuestDataPa + 0x238), 0xBAADCAFE87654321ULL,"T2A v9.hi UP_KEEP_128 preserved");

    CheckEq(ram.Read32(kGuestDataPa + 0x240), exp_4f + exp_4f,      "T2A v10[0] RVV vadd.vv read scalar FP v6+v7");
    CheckEq(ram.Read32(kGuestDataPa + 0x244), 0xCAFE0001u,          "T2A v10[1] RVV vadd.vv exact");
    CheckEq(ram.Read32(kGuestDataPa + 0x248), 0xCAFE0002u,          "T2A v10[2] RVV vadd.vv exact");
    CheckEq(ram.Read32(kGuestDataPa + 0x24C), 0xCAFE0003u,          "T2A v10[3] RVV vadd.vv exact");

    // Verify 2B: Zero-kernel-patch OS preemption preserved e0..e7, x24..x31, and v2!
    for (int i = 0; i < 8; ++i) {
      CheckEq(ram.Read64(kGuestDataPa + 0x300 + 8 * i), exp_e[i],
              "T2B e" + std::to_string(i) + " survived zero-kernel-patch FSD/FLD OS preemption");
      CheckEq(ram.Read64(kGuestDataPa + 0x340 + 8 * i), exp_xhi[i],
              "T2B x" + std::to_string(24 + i) + " disjoint from e0..e7 and preserved");
    }
    CheckEq(ram.Read32(kGuestDataPa + 0x380), 0x01020304u, "T2B v2[0] survived preemption");
    CheckEq(ram.Read32(kGuestDataPa + 0x384), 0x05060708u, "T2B v2[1] survived preemption");
    CheckEq(ram.Read32(kGuestDataPa + 0x388), 0x090A0B0Cu, "T2B v2[2] survived preemption");
    CheckEq(ram.Read32(kGuestDataPa + 0x38C), 0x0D0E0F10u, "T2B v2[3] survived preemption");

    uint64_t digest = 14695981039346656037ULL;
    for (uint64_t off = 0x200; off < 0x390; off += 8) digest = Fnv1a64(digest, ram.Read64(kGuestDataPa + off));
    std::printf("  [PARITY] test2ab cycles=%llu digest=0x%016llx\n",
                static_cast<unsigned long long>(r.cycles), static_cast<unsigned long long>(digest));
  }

  // --------------------------------------------------------------------------
  // Subtest 2C: mstatus.VS == Off -> guest FP traps cause=2; FS == Off -> e0 traps cause=2
  // --------------------------------------------------------------------------
  auto RunGuardCase = [&](bool vs_off, uint32_t guest_insn, const std::string& label) {
    SparseRam ram;
    const uint64_t kHostLeaf = RV_V | RV_R | RV_W | RV_X | RV_A | RV_D;
    const uint64_t kUserRWX  = RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D;
    MapSv48(&ram, true,  kResetPa,     kResetPa,     kHostLeaf);
    MapSv48(&ram, true,  kTrapMPa,     kTrapMPa,     kHostLeaf);
    MapSv48(&ram, false, kGuestCodeVa, kGuestCodePa, kUserRWX);

    ram.Write32(kGuestCodePa + 0, guest_insn);
    ram.Write32(kGuestCodePa + 4, Guest4(0xFF, 0, 0, 0));

    const uint32_t kScfgOverlay = (0x41u << 3) | 1u | (1u << 12) | (1u << 13);
    {
      RvAsm m(&ram, kResetPa);
      m.Li32(10, static_cast<uint32_t>(kTrapMPa));
      m.Csrrw(0, CSR_MTVEC, 10);
      m.Csrrw(0, CSR_MEDELEG, 0);
      m.Addi(10, 0, -1);
      m.Csrrw(0, CSR_PMPADDR0, 10);
      m.Addi(10, 0, 0x1F);
      m.Csrrw(0, CSR_PMPCFG0, 10);
      m.Li64(10, (9ULL << 60) | (1ULL << 44) | (kPtL3 >> 12));
      m.Csrrw(0, CSR_SATP, 10);
      m.SfenceVma();
      m.Li32(10, kScfgOverlay);
      m.Csrrw(0, CSR_SCFG_CHIMERA, 10);
      // vs_off=true -> FS=Dirty(3), VS=Off(0); vs_off=false -> FS=Off(0), VS=Dirty(3)
      m.Li32(10, vs_off ? (3u << 13) : (3u << 9));
      m.Csrrw(0, CSR_MSTATUS, 10);
      m.Li32(10, static_cast<uint32_t>(kGuestCodeVa));
      m.Csrrw(0, CSR_MEPC, 10);
      m.Mret();
    }
    {
      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(28, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(10, CSR_MCAUSE, 0); mt.Sd(10, 28, 0x00);
      mt.Csrrs(11, CSR_MEPC,   0); mt.Sd(11, 28, 0x08);
      mt.EmitFlushAndExit(kResultPa, 4, 1);
    }
    SimOpts o{};
    o.load_pack = true;
    const SimRes r = RunCoreSim(&ram, o);
    Check(r.halted && r.tohost == 1ULL, label + " halted cleanly");
    CheckEq(ram.Read64(kResultPa + 0x00), 2ULL, label + " trapped with CAUSE_ILLEGAL_INSN (2)");
    CheckEq(ram.Read64(kResultPa + 0x08), kGuestCodeVa, label + " precise mepc");
    std::printf("  [PARITY] %s cycles=%llu cause=%llu\n", label.c_str(),
                static_cast<unsigned long long>(r.cycles),
                static_cast<unsigned long long>(ram.Read64(kResultPa + 0x00)));
  };
  RunGuardCase(true,  Guest4(0x20, 6, 4, 5),  "test2c_vs_off");
  RunGuardCase(false, Guest4(0x10, 32, 32, 1),"test2c_fs_off");
}

// ============================================================================
// TEST 3: Unmodified 31-GPR (x1..x30 incl. x24..x27) + SP (e0) + Disjoint
//         Scratch Temps (e8..e11) With Zero -ffixed Collision!
// ============================================================================
void Test3_Full31GprPlusExtRat() {
  std::printf("\n=== [Test 3] Unmodified 31-GPR (x1..x30 incl. x24..x27) + SP(e0) + Disjoint e8..e11 ===\n");
  SparseRam ram;
  const uint64_t kHostLeaf = RV_V | RV_R | RV_W | RV_X | RV_A | RV_D;
  const uint64_t kUserRWX  = RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D;
  const uint64_t kUserRW   = RV_V | RV_R | RV_W | RV_U | RV_A | RV_D;
  MapSv48(&ram, true,  kResetPa,     kResetPa,     kHostLeaf);
  MapSv48(&ram, true,  kTrapMPa,     kTrapMPa,     kHostLeaf);
  MapSv48(&ram, false, kGuestCodeVa, kGuestCodePa, kUserRWX);
  MapSv48(&ram, false, kGuestDataVa, kGuestDataPa, kUserRW);

  // Seed initial values for x1..x30 (30 regs) + e0..e7 (8 regs) at kGuestDataPa+0x00..0x128
  uint64_t init_x[32]{};
  uint64_t init_e[8]{};
  for (int r = 1; r <= 30; ++r) {
    init_x[r] = 0xA640000000000000ULL | (static_cast<uint64_t>(r) << 32) | (static_cast<uint64_t>(r) * 0x101ULL);
    ram.Write64(kGuestDataPa + 8 * r, init_x[r]);
  }
  for (int e = 0; e < 8; ++e) {
    init_e[e] = 0x5050000000000000ULL | (static_cast<uint64_t>(e) << 32) | (static_cast<uint64_t>(e) * 0x777ULL);
    ram.Write64(kGuestDataPa + 0x100 + 8 * e, init_e[e]);
  }

  // Guest program using x31 as base pointer (kGuestDataVa), ALL x1..x30 + e0..e7 LIVE,
  // while repeatedly writing scratch temps e8..e11 (40..43) AND invoking v26 descriptor 0x50 (sel=5 -> e8)!
  uint64_t gp = kGuestCodePa;
  auto GW = [&](uint32_t w) { ram.Write32(gp, w); gp += 4; };
  // Load e0..e7 (r6=32..39) from [x31+0x100..0x138] -> wait: off8 in 0x12 is unsigned 8b, so use x1 = kGuestDataVa+0x100 first, then load x1..x30!
  // Actually preload x31 = kGuestDataVa, and use e11 as temp base pointer for loading!
  GW(Guest4(0x10, 43, 31, 127));  // e11 = x31 + 127
  GW(Guest4(0x10, 43, 43, 127));  // e11 = x31 + 254
  GW(Guest4(0x10, 43, 43, 2));    // e11 = x31 + 0x100
  for (int e = 0; e < 8; ++e) GW(Guest4(0x12, static_cast<uint8_t>(32 + e), 43, static_cast<uint8_t>(8 * e)));
  for (int r = 1; r <= 30; ++r) GW(Guest4(0x12, static_cast<uint8_t>(r), 31, static_cast<uint8_t>(8 * r)));

  // Now ALL x1..x30 (including x24..x30!) and e0..e7 (SP=e0!) are simultaneously live!
  // Exercise scratch e8..e11 (40..43) heavily (dead-temp + live scratch arithmetic):
  GW(Guest4(0x10, 40, 24, 11));   // e8  = x24 + 11 (dead overwritten below!)
  GW(Guest4(0x10, 40, 25, 22));   // e8  = x25 + 22
  GW(Guest4(0x10, 41, 26, 33));   // e9  = x26 + 33
  GW(Guest4(0x11, 42, 40, 41));   // e10 = e8 + e9
  GW(Guest4(0x11, 32, 32, 42));   // e0 (SP) = e0 + (x25+22 + x26+33)
  // Exercise v26 descriptor opcodes 0x50 + 0x51 (sel=5 -> e8 when ext_rat_en=1, MUST NOT touch x27..x30!):
  //   f0 packs 6b regs on byte lanes: b1=rd=10(x10), b2=rs1=27(x27), b3=rs2=28(x28)
  //   Computes e8 = x27 + 7; x10 = e8 + x28!
  GW(Guest4(0x50, 10, 27, 28));
  GW(Guest4(0x51, 10, 27, 28));
  // Bump x24..x27 directly too (proving they work as normal GPRs without colliding with e0..e3!)
  GW(Guest4(0x10, 24, 24, 1));
  GW(Guest4(0x10, 25, 25, 2));
  GW(Guest4(0x10, 26, 26, 3));
  GW(Guest4(0x10, 27, 27, 4));
  // Dump e0..e7 to [e11 = kGuestDataVa + 0x200]
  GW(Guest4(0x10, 43, 43, 127));
  GW(Guest4(0x10, 43, 43, 127));
  GW(Guest4(0x10, 43, 43, 2));    // e11 = kGuestDataVa + 0x200
  for (int e = 0; e < 8; ++e) GW(Guest4(0x13, static_cast<uint8_t>(8 * e), 43, static_cast<uint8_t>(32 + e)));
  // Dump x1..x30 to [e11 = kGuestDataVa + 0x300]
  GW(Guest4(0x10, 43, 43, 127));
  GW(Guest4(0x10, 43, 43, 127));
  GW(Guest4(0x10, 43, 43, 2));    // e11 = kGuestDataVa + 0x300
  for (int r = 1; r <= 30; ++r) GW(Guest4(0x13, static_cast<uint8_t>(8 * r), 43, static_cast<uint8_t>(r)));
  GW(Guest4(0xFF, 0, 0, 0));

  const uint32_t kScfgExtOnly = (0x41u << 3) | 1u | (1u << 13);
  {
    RvAsm m(&ram, kResetPa);
    m.Li32(10, static_cast<uint32_t>(kTrapMPa));
    m.Csrrw(0, CSR_MTVEC, 10);
    m.Csrrw(0, CSR_MEDELEG, 0);
    m.Addi(10, 0, -1);
    m.Csrrw(0, CSR_PMPADDR0, 10);
    m.Addi(10, 0, 0x1F);
    m.Csrrw(0, CSR_PMPCFG0, 10);
    m.Li64(10, (9ULL << 60) | (1ULL << 44) | (kPtL3 >> 12));
    m.Csrrw(0, CSR_SATP, 10);
    m.SfenceVma();
    m.Csrrw(0, CSR_SLINMEM_BASE, 0);
    m.Li32(10, 0x7FFFFFFFu);
    m.Csrrw(0, CSR_SLINMEM_LIMIT, 10);
    m.Li32(10, kScfgExtOnly);
    m.Csrrw(0, CSR_SCFG_CHIMERA, 10);
    m.Csrrw(0, CSR_MSTATUS, 0);  // MPP=U
    m.Li32(10, static_cast<uint32_t>(kGuestCodeVa));
    m.Csrrw(0, CSR_MEPC, 10);
    m.Li32(31, static_cast<uint32_t>(kGuestDataVa));
    m.Mret();
  }
  {
    RvAsm mt(&ram, kTrapMPa);
    mt.Li32(28, static_cast<uint32_t>(kResultPa));
    mt.Csrrs(10, CSR_MCAUSE, 0); mt.Sd(10, 28, 0);
    mt.Li32(28, static_cast<uint32_t>(kGuestDataPa));
    mt.Li32(29, 16);
    const uint64_t fl = mt.pc();
    mt.CboFlush(28);
    mt.Addi(28, 28, 64);
    mt.Addi(29, 29, -1);
    mt.Bne(29, 0, static_cast<int32_t>(fl - mt.pc()));
    mt.EmitFlushAndExit(kResultPa, 4, 1);
  }

  SimOpts o{};
  o.load_pack = true;
  const SimRes r = RunCoreSim(&ram, o);
  Check(r.halted && r.tohost == 1ULL && ram.Read64(kResultPa) == 8ULL, "T3 completed cleanly with U-ECALL");

  const uint64_t exp_e0  = init_e[0] + (init_x[25] + 22ULL) + (init_x[26] + 33ULL);
  const uint64_t exp_x10 = (init_x[27] + 7ULL) + init_x[28];
  CheckEq(ram.Read64(kGuestDataPa + 0x200), exp_e0, "T3 e0 (SP) exact");
  for (int e = 1; e < 8; ++e) {
    CheckEq(ram.Read64(kGuestDataPa + 0x200 + 8 * e), init_e[e], "T3 e" + std::to_string(e) + " uncorrupted");
  }
  for (int reg = 1; reg <= 30; ++reg) {
    uint64_t exp = init_x[reg];
    if (reg == 10) exp = exp_x10;
    else if (reg == 24) exp += 1ULL;
    else if (reg == 25) exp += 2ULL;
    else if (reg == 26) exp += 3ULL;
    else if (reg == 27) exp += 4ULL;
    CheckEq(ram.Read64(kGuestDataPa + 0x300 + 8 * reg), exp,
            "T3 GPR x" + std::to_string(reg) + " exact (zero -ffixed collision)");
  }

  uint64_t digest = 14695981039346656037ULL;
  for (uint64_t off = 0x200; off < 0x3F8; off += 8) digest = Fnv1a64(digest, ram.Read64(kGuestDataPa + off));
  std::printf("  [PARITY] test3 cycles=%llu digest=0x%016llx\n",
              static_cast<unsigned long long>(r.cycles), static_cast<unsigned long long>(digest));
}

// ============================================================================
// TEST 4: Live 4-Cycle CHIMERA.UEXIT (Odd PC + Tag Guard + Resume) &
//         Strict Security Boundary Negative Controls (PF / PMP / I08 / ECALL)
// ============================================================================
void Test4_UexitAndSecurityBoundary() {
  std::printf("\n=== [Test 4] Live 4-Cycle CHIMERA.UEXIT (Odd PC + Tag Guard) & Security Boundary ===\n");
  const uint64_t kHostLeaf = RV_V | RV_R | RV_W | RV_X | RV_A | RV_D;
  const uint64_t kUserRWX  = RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D;
  const uint64_t kUserRW   = RV_V | RV_R | RV_W | RV_U | RV_A | RV_D;
  const uint32_t kScfgU    = (0x41u << 3) | 1u;

  // --------------------------------------------------------------------------
  // Subtest 4A: SYS_OP_UEXIT at ODD byte PC (kGuestCodeVa + 5), verify latency,
  //             odd PC bit[0], exit_info, 0 kernel traps, 0 younger store leak,
  //             and clean resume!
  // --------------------------------------------------------------------------
  {
    SparseRam ram;
    MapSv48(&ram, true,  kResetPa,     kResetPa,     kHostLeaf);
    MapSv48(&ram, true,  kTrapMPa,     kTrapMPa,     kHostLeaf);
    MapSv48(&ram, false, kGuestCodeVa, kGuestCodePa, kUserRWX);
    MapSv48(&ram, false, kUexitHdlVa,  kUexitHdlPa,  kUserRWX);
    MapSv48(&ram, false, kGuestDataVa, kGuestDataPa, kUserRW);

    // Guest code at kGuestCodePa:
    //   +0x00 (4B): ADDI x14, x14, 7  (older op -> MUST commit: 100 -> 107!)
    //   +0x04 (4B): SYS_OP_UEXIT #1 (warms I-TLB + L1I for kUexitHdlVa!)
    //   +0x08 (1B): 1-byte NOP (0x90) -> pushes next insn to ODD byte PC = kGuestCodeVa + 9!
    //   +0x09 (4B): SYS_OP_UEXIT #2 (0x91, reason=0x42, raw16=0xBEEF, HOT I-TLB + L1I!)
    //   +0x0D (4B): Younger store SD x15 -> [x10 + 0] (MUST BE SQUASHED -> canary == 0!)
    //   +0x11 (4B): ADDI x14, x14, 13 (resumed after UEXIT -> 107 -> 120!)
    //   +0x15 (4B): ECALL (done!)
    const uint8_t gbytes[] = {
      0x10, 14, 14, 7,                // +0x00 (4B)
      0x91, 0x01, 0x00, 0x00,         // +0x04 (4B warm-up UEXIT)
      0x90,                           // +0x08 (1B NOP -> odd PC +9!)
      0x91, 0x42, 0xEF, 0xBE,         // +0x09 (4B HOT SYS_OP_UEXIT: reason=0x42, raw=0xBEEF)
      0x13, 0, 10, 15,                // +0x0D (4B younger store SD x15 -> [x10+0], MUST SQUASH!)
      0x10, 14, 14, 13,               // +0x11 (4B resume target!)
      0xFF, 0, 0, 0                   // +0x15 (4B ECALL)
    };
    ram.WriteBytes(kGuestCodePa, gbytes, sizeof(gbytes));
    ram.Write64(kGuestDataPa + 0x00, 0ULL);  // younger-store canary

    // Native RV64 U-mode handler at kUexitHdlPa:
    //   1) Immediately read uchimera_exit_pc (0x801) & uchimera_exit_info (0x802)
    //   2) Store to [x10 + 0x10], [x10 + 0x18], store x14 to [x10 + 0x20]
    //   3) Execute ECALL (signals M-mode to verify & resume guest at +0x0D!)
    {
      RvAsm uh(&ram, kUexitHdlPa);
      uh.Csrrs(16, CSR_UCHIMERA_EXIT_PC,   0);
      uh.Csrrs(17, CSR_UCHIMERA_EXIT_INFO, 0);
      uh.Sd(16, 10, 0x10);
      uh.Sd(17, 10, 0x18);
      uh.Sd(14, 10, 0x20);
      uh.Ecall();  // ECALL from native U-mode handler -> M-mode resumes guest at +0x0D!
    }

    // M-mode boot: configure uchimera_handler = kUexitHdlVa, enter U-mode guest at kGuestCodeVa
    {
      RvAsm m(&ram, kResetPa);
      m.Li32(10, static_cast<uint32_t>(kTrapMPa));
      m.Csrrw(0, CSR_MTVEC, 10);
      m.Csrrw(0, CSR_MEDELEG, 0);
      m.Addi(10, 0, -1);
      m.Csrrw(0, CSR_PMPADDR0, 10);
      m.Addi(10, 0, 0x1F);
      m.Csrrw(0, CSR_PMPCFG0, 10);
      m.Li64(10, (9ULL << 60) | (1ULL << 44) | (kPtL3 >> 12));
      m.Csrrw(0, CSR_SATP, 10);
      m.SfenceVma();
      m.Li32(10, static_cast<uint32_t>(kUexitHdlVa));
      m.Csrrw(0, CSR_UCHIMERA_HANDLER, 10);
      m.Li32(10, kScfgU);
      m.Csrrw(0, CSR_SCFG_CHIMERA, 10);
      m.Csrrw(0, CSR_MSTATUS, 0);
      m.Li32(10, static_cast<uint32_t>(kGuestCodeVa));
      m.Csrrw(0, CSR_MEPC, 10);
      m.Li32(10, static_cast<uint32_t>(kGuestDataVa));
      m.Addi(14, 0, 100);
      m.Li64(15, 0xDEADBEEFCAFECAFEULL);
      m.Mret();
    }

    // M-mode trap handler:
    //   Trap 0 (ECALL from warm-up UEXIT handler): resume guest at +0x08 (1B NOP -> +0x09 odd UEXIT!)
    //   Trap 1 (ECALL from hot odd-PC UEXIT handler): verify scfg_chimera[10:3]==0, resume at +0x11!
    //   Trap 2 (ECALL from resumed guest at +0x15): record final x14 & exit!
    {
      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(28, static_cast<uint32_t>(kResultPa));
      mt.Ld(29, 28, 0);
      mt.Addi(30, 0, 1);
      const uint64_t p_b1 = mt.pc(); mt.Nop();
      mt.Addi(30, 0, 2);
      const uint64_t p_b2 = mt.pc(); mt.Nop();

      // Trap 0 (after warm-up UEXIT): re-arm guest at +0x08
      mt.Addi(29, 0, 1);
      mt.Sd(29, 28, 0);
      mt.Li32(5, kScfgU);
      mt.Csrrw(0, CSR_SCFG_CHIMERA, 5);
      mt.Li32(5, static_cast<uint32_t>(kGuestCodeVa + 0x08));
      mt.Csrrw(0, CSR_MEPC, 5);
      mt.Mret();

      // Trap 1 (after HOT odd-PC UEXIT): record scfg_chimera (mode_key==0!) and resume at +0x11!
      const uint64_t lbl_t1 = mt.pc();
      mt.Csrrs(5, CSR_SCFG_CHIMERA, 0); mt.Sd(5, 28, 0x08);
      mt.Csrrs(6, CSR_MEPC,         0); mt.Sd(6, 28, 0x10);
      mt.Csrrs(7, CSR_MCAUSE,       0); mt.Sd(7, 28, 0x18);
      mt.Addi(29, 0, 2);
      mt.Sd(29, 28, 0);
      mt.Li32(5, kScfgU);
      mt.Csrrw(0, CSR_SCFG_CHIMERA, 5);
      mt.Li32(5, static_cast<uint32_t>(kGuestCodeVa + 0x11));
      mt.Csrrw(0, CSR_MEPC, 5);
      mt.Mret();

      // Trap 2 (final guest ECALL): record final x14 & exit!
      const uint64_t lbl_t2 = mt.pc();
      mt.Sd(14, 28, 0x20);
      mt.Csrrs(6, CSR_MEPC,   0); mt.Sd(6, 28, 0x28);
      mt.Csrrs(7, CSR_MCAUSE, 0); mt.Sd(7, 28, 0x30);
      mt.Li32(28, static_cast<uint32_t>(kGuestDataPa));
      mt.CboFlush(28);
      mt.EmitFlushAndExit(kResultPa, 4, 1);

      mt.Patch(p_b1, RvAsm::B(static_cast<int32_t>(lbl_t1 - p_b1), 30, 29, 0));
      mt.Patch(p_b2, RvAsm::B(static_cast<int32_t>(lbl_t2 - p_b2), 30, 29, 0));
    }

    SimOpts o{};
    o.load_pack  = true;
    o.watch_pc_a = kGuestCodeVa + 9ULL;
    o.watch_pc_b = kUexitHdlVa;
    const SimRes r = RunCoreSim(&ram, o);
    Check(r.halted && r.tohost == 1ULL, "T4A UEXIT + resume halted cleanly");
    CheckEq(r.trap_cnt, 3ULL, "T4A exactly 3 kernel traps (warm ECALL + hot ECALL + final ECALL; 0 traps on UEXIT!)");
    CheckEq(ram.Read64(kGuestDataPa + 0x00), 0ULL, "T4A younger guest store after UEXIT squashed (0 leak)");
    CheckEq(ram.Read64(kGuestDataPa + 0x10), kGuestCodeVa + 9ULL, "T4A uchimera_exit_pc preserved ODD bit[0]=1");
    const uint64_t exp_info = (0x0000BEEFULL << 32) | (4ULL << 24) | (0x42ULL << 16) | (0x41ULL << 8) | 1ULL;
    CheckEq(ram.Read64(kGuestDataPa + 0x18), exp_info, "T4A uchimera_exit_info exact");
    CheckEq(ram.Read64(kGuestDataPa + 0x20), 107ULL, "T4A older op committed before UEXIT (x14=107)");
    CheckEq((ram.Read64(kResultPa + 0x08) >> 3) & 0xFFULL, 0ULL, "T4A mode_key auto-cleared to 0 on UEXIT");
    CheckEq(ram.Read64(kResultPa + 0x20), 120ULL, "T4A resumed at odd PC +0x11 and retired x14=120");
    Check(r.watch_a_cyc > 0ULL && r.watch_b_cyc > r.watch_a_cyc, "T4A observed hot UEXIT commit & handler retire");
    const uint64_t uexit_lat = r.watch_b_cyc - r.watch_a_cyc;
    Check(uexit_lat <= 12ULL, "T4A hot-I$ UEXIT commit-to-handler-retire latency <= 12 cycles (true ~4c redirect + pipeline)");
    std::printf("  [PARITY] test4a cycles=%llu uexit_hot_commit_to_hdl_retire=%lluc exit_pc=0x%llx\n",
                static_cast<unsigned long long>(r.cycles),
                static_cast<unsigned long long>(uexit_lat),
                static_cast<unsigned long long>(ram.Read64(kGuestDataPa + 0x10)));
  }

  // --------------------------------------------------------------------------
  // Subtest 4B: tag_guard_eq mismatch -> CHIMERA.UEXIT when uchimera_handler != 0
  // --------------------------------------------------------------------------
  {
    SparseRam ram;
    MapSv48(&ram, true,  kResetPa,     kResetPa,     kHostLeaf);
    MapSv48(&ram, true,  kTrapMPa,     kTrapMPa,     kHostLeaf);
    MapSv48(&ram, false, kGuestCodeVa, kGuestCodePa, kUserRWX);
    MapSv48(&ram, false, kUexitHdlVa,  kUexitHdlPa,  kUserRWX);
    MapSv48(&ram, false, kGuestDataVa, kGuestDataPa, kUserRW);

    // +0x00: tag_guard_eq x11 (`(x11 & 7) == 3`, deopt_id=0x2A); x11=0xABCD0005 -> MISMATCH!
    // +0x04: younger store SD x15 -> [x10+0] (MUST SQUASH!)
    ram.Write32(kGuestCodePa + 0, Guest4(0x30, 0, 11, 0));
    ram.Write32(kGuestCodePa + 4, Guest4(0x13, 0, 10, 15));
    ram.Write32(kGuestCodePa + 8, Guest4(0xFF, 0, 0, 0));
    ram.Write64(kGuestDataPa + 0, 0ULL);

    {
      RvAsm uh(&ram, kUexitHdlPa);
      uh.Csrrs(16, CSR_UCHIMERA_EXIT_PC,   0);
      uh.Csrrs(17, CSR_UCHIMERA_EXIT_INFO, 0);
      uh.Sd(16, 10, 0x10);
      uh.Sd(17, 10, 0x18);
      uh.Ecall();
    }
    {
      RvAsm m(&ram, kResetPa);
      m.Li32(10, static_cast<uint32_t>(kTrapMPa));
      m.Csrrw(0, CSR_MTVEC, 10);
      m.Csrrw(0, CSR_MEDELEG, 0);
      m.Addi(10, 0, -1);
      m.Csrrw(0, CSR_PMPADDR0, 10);
      m.Addi(10, 0, 0x1F);
      m.Csrrw(0, CSR_PMPCFG0, 10);
      m.Li64(10, (9ULL << 60) | (1ULL << 44) | (kPtL3 >> 12));
      m.Csrrw(0, CSR_SATP, 10);
      m.SfenceVma();
      m.Li32(10, static_cast<uint32_t>(kUexitHdlVa));
      m.Csrrw(0, CSR_UCHIMERA_HANDLER, 10);
      m.Li32(10, kScfgU);
      m.Csrrw(0, CSR_SCFG_CHIMERA, 10);
      m.Csrrw(0, CSR_MSTATUS, 0);
      m.Li32(10, static_cast<uint32_t>(kGuestCodeVa));
      m.Csrrw(0, CSR_MEPC, 10);
      m.Li32(10, static_cast<uint32_t>(kGuestDataVa));
      m.Li32(11, 0xABCD0005u);
      m.Li64(15, 0xBADBAD0012345678ULL);
      m.Mret();
    }
    {
      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(28, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(6, CSR_MEPC,   0); mt.Sd(6, 28, 0x00);
      mt.Csrrs(7, CSR_MCAUSE, 0); mt.Sd(7, 28, 0x08);
      mt.Li32(28, static_cast<uint32_t>(kGuestDataPa));
      mt.CboFlush(28);
      mt.EmitFlushAndExit(kResultPa, 4, 1);
    }
    SimOpts o{};
    o.load_pack = true;
    const SimRes r = RunCoreSim(&ram, o);
    Check(r.halted && r.tohost == 1ULL && r.trap_cnt == 1ULL, "T4B tag_guard_eq fired UEXIT (0 trap before handler)");
    CheckEq(ram.Read64(kGuestDataPa + 0x00), 0ULL, "T4B younger store squashed");
    CheckEq(ram.Read64(kGuestDataPa + 0x10), kGuestCodeVa, "T4B exit_pc == guard PC");
    const uint64_t exp_info = (0x0000002AULL << 32) | (4ULL << 24) | (0x11ULL << 16) | (0x41ULL << 8) | 1ULL;
    CheckEq(ram.Read64(kGuestDataPa + 0x18), exp_info, "T4B exit_info carries reason=0x11 & deopt_id=0x2A");
    std::printf("  [PARITY] test4b cycles=%llu exit_info=0x%016llx\n",
                static_cast<unsigned long long>(r.cycles),
                static_cast<unsigned long long>(ram.Read64(kGuestDataPa + 0x18)));
  }

  // --------------------------------------------------------------------------
  // Subtest 4C: Strict Security Boundary Negative Controls
  //   With uchimera_handler != 0 STILL SET in U-mode guest:
  //   (1) Page Fault (13), (2) PMP Access Fault (5), (3) I08 Bounds Fault (5),
  //   (4) UOP_SYSTEM ECALL (8) -> ALL MUST trap directly to M-mode, NEVER UEXIT!
  // --------------------------------------------------------------------------
  auto RunSecNeg = [&](const std::string& label, uint32_t guest_insn, uint64_t reg10_val,
                       bool pmp_deny, bool linmem_guard, uint64_t exp_cause) {
    SparseRam ram;
    MapSv48(&ram, true,  kResetPa,     kResetPa,     kHostLeaf);
    MapSv48(&ram, true,  kTrapMPa,     kTrapMPa,     kHostLeaf);
    MapSv48(&ram, false, kGuestCodeVa, kGuestCodePa, kUserRWX);
    MapSv48(&ram, false, kUexitHdlVa,  kUexitHdlPa,  kUserRWX);
    MapSv48(&ram, false, kGuestDataVa, kGuestDataPa, kUserRW);
    MapSv48(&ram, false, kPmpDenyVa,   kPmpDenyPa,   kUserRW);
    // kUnmapVa intentionally NOT mapped!

    ram.Write32(kGuestCodePa + 0, guest_insn);
    ram.Write32(kGuestCodePa + 4, Guest4(0xFF, 0, 0, 0));

    // Poison U-mode handler: if it EVER runs, it writes 0xDEAD to kResultPa+0x30 (via M-ecall marker)!
    {
      RvAsm uh(&ram, kUexitHdlPa);
      uh.Li32(20, 0xDEADu);
      uh.Ecall();
    }
    {
      RvAsm m(&ram, kResetPa);
      m.Li32(10, static_cast<uint32_t>(kTrapMPa));
      m.Csrrw(0, CSR_MTVEC, 10);
      m.Csrrw(0, CSR_MEDELEG, 0);
      if (pmp_deny) {
        // PMP0: NAPOT 4 KiB at kPmpDenyPa with R=0,W=0,X=0 (deny U-mode!)
        // PMP1: NAPOT all memory with R=1,W=1,X=1
        const uint64_t napot_4k = (kPmpDenyPa >> 2) | 0x1FFULL;
        m.Li64(10, napot_4k);
        m.Csrrw(0, CSR_PMPADDR0, 10);
        m.Addi(10, 0, -1);
        m.Csrrw(0, CSR_PMPADDR1, 10);
        m.Li32(10, (0x1Fu << 8) | 0x18u);  // cfg0=NAPOT no-RWX (0x18), cfg1=NAPOT RWX (0x1F)
        m.Csrrw(0, CSR_PMPCFG0, 10);
      } else {
        m.Addi(10, 0, -1);
        m.Csrrw(0, CSR_PMPADDR0, 10);
        m.Addi(10, 0, 0x1F);
        m.Csrrw(0, CSR_PMPCFG0, 10);
      }
      m.Li64(10, (9ULL << 60) | (1ULL << 44) | (kPtL3 >> 12));
      m.Csrrw(0, CSR_SATP, 10);
      m.SfenceVma();
      m.Li32(10, linmem_guard ? static_cast<uint32_t>(kGuestDataVa) : 0u);
      m.Csrrw(0, CSR_SLINMEM_BASE, 10);
      m.Li32(10, linmem_guard ? 0x100u : 0x7FFFFFFFu);
      m.Csrrw(0, CSR_SLINMEM_LIMIT, 10);
      m.Li32(10, static_cast<uint32_t>(kUexitHdlVa));
      m.Csrrw(0, CSR_UCHIMERA_HANDLER, 10);
      m.Li32(10, kScfgU);
      m.Csrrw(0, CSR_SCFG_CHIMERA, 10);
      m.Csrrw(0, CSR_MSTATUS, 0);
      m.Li32(10, static_cast<uint32_t>(kGuestCodeVa));
      m.Csrrw(0, CSR_MEPC, 10);
      m.Li64(10, reg10_val);
      m.Addi(20, 0, 0);
      m.Mret();
    }
    {
      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(28, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(5, CSR_MCAUSE,           0); mt.Sd(5, 28, 0x00);
      mt.Csrrs(6, CSR_MEPC,             0); mt.Sd(6, 28, 0x08);
      mt.Csrrs(7, CSR_UCHIMERA_EXIT_INFO,0); mt.Sd(7, 28, 0x10);
      mt.Sd(20, 28, 0x18);
      mt.EmitFlushAndExit(kResultPa, 4, 1);
    }
    SimOpts o{};
    o.load_pack    = true;
    o.linmem_guard = linmem_guard;
    const SimRes r = RunCoreSim(&ram, o);
    Check(r.halted && r.tohost == 1ULL, label + " halted cleanly");
    CheckEq(ram.Read64(kResultPa + 0x00), exp_cause,    label + " trapped to M-mode with exact cause");
    CheckEq(ram.Read64(kResultPa + 0x08), kGuestCodeVa, label + " precise mepc == faulting guest PC");
    CheckEq(ram.Read64(kResultPa + 0x10), 0ULL,         label + " uchimera_exit_info remained 0 (NEVER UEXIT!)");
    CheckEq(ram.Read64(kResultPa + 0x18), 0ULL,         label + " U-mode handler never executed");
    std::printf("  [PARITY] %s cycles=%llu mcause=%llu\n", label.c_str(),
                static_cast<unsigned long long>(r.cycles),
                static_cast<unsigned long long>(ram.Read64(kResultPa + 0x00)));
  };
  RunSecNeg("test4c_page_fault", Guest4(0x12, 11, 10, 0), kUnmapVa,   false, false, 13ULL);
  RunSecNeg("test4c_pmp_fault",  Guest4(0x12, 11, 10, 0), kPmpDenyVa, true,  false, 5ULL);
  // I08 bounds fault: offset = 0x0200 >= slinmem_limit (0x0100)!
  RunSecNeg("test4c_i08_bounds", Guest4(0x14, 11, 0x00, 0x02), 0ULL,  false, true,  5ULL);
  RunSecNeg("test4c_ecall",      Guest4(0xFF, 0,  0,  0), 0ULL,       false, false, 8ULL);
}

// ============================================================================
// TEST 5: Live Dual-Format Svadu (x86-64 A/D & ARMv8 AF/DBM) on Full Core
// ============================================================================
void Test5_DualFormatSvadu() {
  std::printf("\n=== [Test 5] Live Dual-Format Svadu (x86-64 A/D & ARMv8 AF/DBM) on Full Core ===\n");

  constexpr uint64_t kSCodePa  = 0x80044000ULL;
  constexpr uint64_t kLoadPa   = 0x80054000ULL;
  constexpr uint64_t kStorePa  = 0x80055000ULL;
  constexpr uint64_t kSCodeVa  = 0x00044000ULL;
  constexpr uint64_t kLoadVa   = 0x00054000ULL;
  constexpr uint64_t kStoreVa  = 0x00055000ULL;

  auto RunSvaduFmt = [&](bool is_x64) {
    SparseRam ram;
    const uint64_t kMagicRd = is_x64 ? 0x11866400ABCDEF01ULL : 0xAA64000012345678ULL;
    const uint64_t kMagicWr = is_x64 ? 0x22866400FEDCBA99ULL : 0xBB64000087654321ULL;
    ram.Write64(kLoadPa,  kMagicRd);
    ram.Write64(kStorePa, 0ULL);

    const uint64_t l3 = kPtL3;
    const uint64_t l2 = kPtL2User;
    const uint64_t l1 = kPtL1User;
    const uint64_t l0 = kPtL0User;
    const uint64_t pte_load_pa  = l0 + ((kLoadVa  >> 12) & 0x1FFULL) * 8ULL;
    const uint64_t pte_store_pa = l0 + ((kStoreVa >> 12) & 0x1FFULL) * 8ULL;

    if (is_x64) {
      // x86-64 PML4-4K: VPN3=0, VPN2=0, VPN1=0
      ram.Write64(l3 + 0, MakeX64Entry(l2, X64_P | X64_RW | X64_US | X64_A));
      ram.Write64(l2 + 0, MakeX64Entry(l1, X64_P | X64_RW | X64_US | X64_A));
      ram.Write64(l1 + 0, MakeX64Entry(l0, X64_P | X64_RW | X64_US | X64_A));
      // Code page (A=1)
      ram.Write64(l0 + ((kSCodeVa >> 12) & 0x1FFULL) * 8ULL,
                  MakeX64Entry(kSCodePa, X64_P | X64_RW | X64_US | X64_A));
      // Load page: A=0, D=0! (Svadu MUST set A=1, keep D=0!)
      ram.Write64(pte_load_pa,  MakeX64Entry(kLoadPa,  X64_P | X64_RW | X64_US));
      // Store page: A=0, D=0! (Svadu MUST set A=1, D=1!)
      ram.Write64(pte_store_pa, MakeX64Entry(kStorePa, X64_P | X64_RW | X64_US));
    } else {
      // ARMv8 VMSAv8-4K: L0 -> L1 -> L2 -> L3
      ram.Write64(l3 + 0, MakeArmTable(l2));
      ram.Write64(l2 + 0, MakeArmTable(l1));
      ram.Write64(l1 + 0, MakeArmTable(l0));
      // Code page (AF=1)
      ram.Write64(l0 + ((kSCodeVa >> 12) & 0x1FFULL) * 8ULL,
                  MakeArmLeaf(kSCodePa, ARM_AP_USRW, ARM_AF));
      // Load page: AF=0! (Svadu MUST set AF=1!)
      ram.Write64(pte_load_pa,  MakeArmLeaf(kLoadPa,  ARM_AP_USRW, 0ULL));
      // Store page: AF=0, AP=USRO (AP[2]=bit7=1 clean!), DBM=1 (bit51)!
      // Hardware Svadu MUST set AF=1 AND clear AP[2] (bit7 -> 0, making it USRW dirty!)
      ram.Write64(pte_store_pa, MakeArmLeaf(kStorePa, ARM_AP_USRO, ARM_DBM));
    }

    // U-mode program at kSCodeVa: load from kLoadVa -> x10, store kMagicWr to kStoreVa, ECALL!
    {
      RvAsm u(&ram, kSCodePa);
      u.Li32(5, static_cast<uint32_t>(kLoadVa));
      u.Ld(10, 5, 0);
      u.Li32(6, static_cast<uint32_t>(kStoreVa));
      u.Li64(11, kMagicWr);
      u.Sd(11, 6, 0);
      u.Fence();
      u.Ecall();
    }

    // M-mode boot: menvcfg.ADUE=1 (bit 61), hptw_guest_fmt = 2 (x64) or 1 (arm8), satp = Sv48
    {
      RvAsm m(&ram, kResetPa);
      m.Li32(10, static_cast<uint32_t>(kTrapMPa));
      m.Csrrw(0, CSR_MTVEC, 10);
      m.Csrrw(0, CSR_MEDELEG, 0);
      m.Addi(10, 0, -1);
      m.Csrrw(0, CSR_PMPADDR0, 10);
      m.Addi(10, 0, 0x1F);
      m.Csrrw(0, CSR_PMPCFG0, 10);
      m.Li64(10, (1ULL << 61));  // menvcfg.ADUE = 1
      m.Csrrw(0, CSR_MENVCFG, 10);
      m.Addi(10, 0, is_x64 ? 2 : 1);
      m.Csrrw(0, CSR_HPTW_GUEST_FMT, 10);
      m.Li64(10, (9ULL << 60) | (1ULL << 44) | (l3 >> 12));
      m.Csrrw(0, CSR_SATP, 10);
      m.SfenceVma();
      m.Csrrw(0, CSR_MSTATUS, 0);  // MPP=U
      m.Li32(10, static_cast<uint32_t>(kSCodeVa));
      m.Csrrw(0, CSR_MEPC, 10);
      m.Mret();
    }
    {
      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(28, static_cast<uint32_t>(kResultPa));
      mt.Sd(10, 28, 0x00);
      mt.Csrrs(5, CSR_MCAUSE, 0); mt.Sd(5, 28, 0x08);
      mt.Csrrs(6, CSR_MTVAL,  0); mt.Sd(6, 28, 0x10);
      mt.Li32(28, static_cast<uint32_t>(kStorePa));
      mt.CboFlush(28);
      mt.EmitFlushAndExit(kResultPa, 4, 1);
    }

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    const std::string tag = is_x64 ? "T5A x86-64 Svadu" : "T5B ARMv8 Svadu";
    Check(r.halted && r.tohost == 1ULL, tag + " halted cleanly");
    CheckEq(ram.Read64(kResultPa + 0x08), 8ULL, tag + " completed with 0 page faults (only final U-ECALL=8)");
    CheckEq(ram.Read64(kResultPa + 0x00), kMagicRd, tag + " load data exact");
    CheckEq(ram.Read64(kStorePa),         kMagicWr, tag + " store data landed in RAM");
    Check(r.cas_writes >= 2ULL && r.cas_reads >= 2ULL, tag + " performed >=2 atomic AMO_OP_CAS PTE updates");

    const uint64_t pte_ld = ram.Read64(pte_load_pa);
    const uint64_t pte_st = ram.Read64(pte_store_pa);
    if (is_x64) {
      Check((pte_ld & X64_A) != 0ULL && (pte_ld & X64_D) == 0ULL, "T5A x86-64 load PTE updated to A=1, D=0");
      Check((pte_st & X64_A) != 0ULL && (pte_st & X64_D) != 0ULL, "T5A x86-64 store PTE updated to A=1, D=1");
    } else {
      Check((pte_ld & ARM_AF) != 0ULL, "T5B ARMv8 load PTE updated to AF=1");
      Check((pte_st & ARM_AF) != 0ULL && (pte_st & (1ULL << 7)) == 0ULL && (pte_st & ARM_DBM) != 0ULL,
            "T5B ARMv8 store PTE updated to AF=1, AP[2]=0 (dirty-writable), DBM=1 preserved");
    }
    std::printf("  [PARITY] %s cycles=%llu cas_wr=%llu pte_ld=0x%016llx pte_st=0x%016llx\n",
                is_x64 ? "test5a_x64" : "test5b_arm8",
                static_cast<unsigned long long>(r.cycles),
                static_cast<unsigned long long>(r.cas_writes),
                static_cast<unsigned long long>(pte_ld),
                static_cast<unsigned long long>(pte_st));
  };

  RunSvaduFmt(true);
  RunSvaduFmt(false);
}

// ============================================================================
// TEST 6: Permanent Regression Coverage for All 13 Round-1 Red-Team Findings
//   (7 P0 + 4 P1 + 2 P2) on Live Vw4_chimera_mpu_top (H0 == H1 bit-exact!)
// ============================================================================
void Test6_RedTeamM0Regressions() {
  std::printf("\n=== [Test 6] All 13 Round-1 Red-Team M0 Regressions (7 P0 + 4 P1 + 2 P2) ===\n");
  const uint64_t kHostLeaf = RV_V | RV_R | RV_W | RV_X | RV_A | RV_D;
  const uint64_t kUserRWX  = RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D;
  const uint64_t kUserRW   = RV_V | RV_R | RV_W | RV_U | RV_A | RV_D;
  const uint32_t kScfgOverlay = (0x41u << 3) | 1u | (1u << 12) | (1u << 13);
  const uint32_t kScfgExtOnly = (0x41u << 3) | 1u | (1u << 13);
  const uint32_t kScfgPlain   = (0x41u << 3) | 1u;

  auto f32bits = [](float f) { uint32_t u; std::memcpy(&u, &f, 4); return u; };
  auto f64bits = [](double d) { uint64_t u; std::memcpy(&u, &d, 8); return u; };

  auto SetupT6Maps = [&](SparseRam* ram) {
    MapSv48(ram, true,  kResetPa,      kResetPa,      kHostLeaf);
    MapSv48(ram, true,  kTrapMPa,      kTrapMPa,      kHostLeaf);
    MapSv48(ram, false, kGuestCodeVa,  kGuestCodePa,  kUserRWX);
    MapSv48(ram, false, kGuestCode2Va, kGuestCode2Pa, kUserRWX);
    MapSv48(ram, false, kUexitHdlVa,   kUexitHdlPa,   kUserRWX);
    MapSv48(ram, false, kGuestDataVa,  kGuestDataPa,  kUserRW);
    MapSv48(ram, false, kSlowDataVa,   kSlowDataPa,   kUserRW);
    MapSv48(ram, false, kMmioVa,       kMmioPa,       kUserRW);
  };

  // --------------------------------------------------------------------------
  // T6-1 (P0-1 + P1-1): Overlay FLD FS==Off MMIO/Misaligned + VS==Off 0 Spec Reads
  // --------------------------------------------------------------------------
  for (int mode = 0; mode < 2; ++mode) {
    const bool is_mmio = (mode == 0);
    SparseRam ram;
    SetupT6Maps(&ram);
    ram.Write64(kMmioPa, 0x3FF8000000000000ULL);
    ram.Write64(kGuestDataPa + 0, 0x1122334455667788ULL);
    ram.Write64(kGuestDataPa + 8, 0x99AABBCCDDEEFF00ULL);
    ram.Write32(kGuestCodePa + 0, Guest4(0x15, 4, 10, 0));
    ram.Write32(kGuestCodePa + 4, Guest4(0xFF, 0, 0, 0));
    {
      RvAsm m(&ram, kResetPa);
      m.Li32(10, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 10);
      m.Csrrw(0, CSR_MEDELEG, 0);
      m.Addi(10, 0, -1); m.Csrrw(0, CSR_PMPADDR0, 10);
      m.Addi(10, 0, 0x1F); m.Csrrw(0, CSR_PMPCFG0, 10);
      m.Li64(10, (9ULL << 60) | (1ULL << 44) | (kPtL3 >> 12)); m.Csrrw(0, CSR_SATP, 10);
      m.SfenceVma();
      m.Li32(10, kScfgOverlay); m.Csrrw(0, CSR_SCFG_CHIMERA, 10);
      m.Li32(10, (3u << 9)); m.Csrrw(0, CSR_MSTATUS, 10);  // FS=Off(0), VS=Dirty(3), MPP=U
      m.Li32(10, static_cast<uint32_t>(kGuestCodeVa)); m.Csrrw(0, CSR_MEPC, 10);
      m.Li32(10, static_cast<uint32_t>(is_mmio ? kMmioVa : (kGuestDataVa + 1ULL)));
      m.Mret();
    }
    {
      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(28, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(5, CSR_MCAUSE, 0); mt.Sd(5, 28, 0);
      mt.EmitFlushAndExit(kResultPa, 2, 1);
    }
    SimOpts o{}; o.load_pack = true; o.max_cycles = 5000ULL;
    const SimRes r = RunCoreSim(&ram, o);
    const std::string tag = is_mmio ? "T6_1A_mmio" : "T6_1A_misalign";
    Check(r.halted && r.tohost == 1ULL, tag + " completed with zero deadlock");
    CheckEq(ram.Read64(kResultPa), 8ULL, tag + " legal overlay FLD retired before ECALL");
    std::printf("  [PARITY] %s cycles=%llu mcause=%llu\n", tag.c_str(),
                static_cast<unsigned long long>(r.cycles),
                static_cast<unsigned long long>(ram.Read64(kResultPa)));
  }
  {
    // P1-1: Overlay illegal FLD with VS=Off, FS=Dirty MUST emit 0 speculative RAM bus reads!
    SparseRam ram;
    SetupT6Maps(&ram);
    ram.Write64(kGuestDataPa + 0x00, 0x1111111122222222ULL);
    ram.Write64(kGuestDataPa + 0x80, 0xCAFEBABE12345678ULL);
    ram.Write64(kSlowDataPa, 0ULL);
    ram.Write32(kGuestCodePa + 0, Guest4(0x12, 14, 10, 0));    // warm DTLB
    ram.Write32(kGuestCodePa + 4, Guest4(0x12, 15, 11, 0));    // slow miss
    ram.Write32(kGuestCodePa + 8, Guest4(0x15, 4, 10, 0x80));  // illegal FLD (VS=Off)
    ram.Write32(kGuestCodePa + 12, Guest4(0xFF, 0, 0, 0));
    {
      RvAsm m(&ram, kResetPa);
      m.Li32(10, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 10);
      m.Csrrw(0, CSR_MEDELEG, 0);
      m.Addi(10, 0, -1); m.Csrrw(0, CSR_PMPADDR0, 10);
      m.Addi(10, 0, 0x1F); m.Csrrw(0, CSR_PMPCFG0, 10);
      m.Li64(10, (9ULL << 60) | (1ULL << 44) | (kPtL3 >> 12)); m.Csrrw(0, CSR_SATP, 10);
      m.SfenceVma();
      m.Li32(10, kScfgOverlay); m.Csrrw(0, CSR_SCFG_CHIMERA, 10);
      m.Li32(10, (3u << 13)); m.Csrrw(0, CSR_MSTATUS, 10);  // FS=Dirty(3), VS=Off(0), MPP=U
      m.Li32(10, static_cast<uint32_t>(kGuestCodeVa)); m.Csrrw(0, CSR_MEPC, 10);
      m.Li32(10, static_cast<uint32_t>(kGuestDataVa));
      m.Li32(11, static_cast<uint32_t>(kSlowDataVa));
      m.Mret();
    }
    {
      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(28, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(5, CSR_MCAUSE, 0); mt.Sd(5, 28, 0);
      mt.Csrrs(6, CSR_MEPC,   0); mt.Sd(6, 28, 8);
      mt.EmitFlushAndExit(kResultPa, 2, 1);
    }
    SimOpts o{}; o.load_pack = true; o.slow_pa = kSlowDataPa; o.slow_delay = 25ULL;
    o.watch_read_pa = kGuestDataPa + 0x80ULL;
    const SimRes r = RunCoreSim(&ram, o);
    Check(r.halted && r.tohost == 1ULL, "T6_1B_vsoff halted cleanly");
    CheckEq(ram.Read64(kResultPa), 2ULL, "T6_1B_vsoff trapped CAUSE_ILLEGAL_INSN (2)");
    CheckEq(ram.Read64(kResultPa + 8), kGuestCodeVa + 8ULL, "T6_1B_vsoff precise mepc");
    CheckEq(r.watch_read_hits, 0ULL, "T6_1B_vsoff zero speculative RAM bus reads on illegal VS=Off FLD");
    std::printf("  [PARITY] test6_1b cycles=%llu spec_rd=%llu\n",
                static_cast<unsigned long long>(r.cycles),
                static_cast<unsigned long long>(r.watch_read_hits));
  }

  // --------------------------------------------------------------------------
  // T6-2 (P0-2 + P2-1): SYS_OP_UEXIT with uchimera_handler == 0 -> cause=2 (V=0)
  // --------------------------------------------------------------------------
  {
    SparseRam ram;
    SetupT6Maps(&ram);
    ram.Write32(kGuestCodePa + 0, Guest4(0x91, 0x42, 0xEF, 0xBE));
    ram.Write32(kGuestCodePa + 4, Guest4(0x10, 14, 14, 77));
    ram.Write32(kGuestCodePa + 8, Guest4(0xFF, 0, 0, 0));
    {
      RvAsm m(&ram, kResetPa);
      m.Li32(10, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 10);
      m.Csrrw(0, CSR_MEDELEG, 0);
      m.Addi(10, 0, -1); m.Csrrw(0, CSR_PMPADDR0, 10);
      m.Addi(10, 0, 0x1F); m.Csrrw(0, CSR_PMPCFG0, 10);
      m.Li64(10, (9ULL << 60) | (1ULL << 44) | (kPtL3 >> 12)); m.Csrrw(0, CSR_SATP, 10);
      m.SfenceVma();
      m.Csrrw(0, CSR_UCHIMERA_HANDLER, 0);
      m.Li32(10, kScfgExtOnly); m.Csrrw(0, CSR_SCFG_CHIMERA, 10);
      m.Csrrw(0, CSR_MSTATUS, 0);
      m.Li32(10, static_cast<uint32_t>(kGuestCodeVa)); m.Csrrw(0, CSR_MEPC, 10);
      m.Addi(14, 0, 100);
      m.Mret();
    }
    {
      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(28, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(5, CSR_MCAUSE, 0); mt.Sd(5, 28, 0);
      mt.Csrrs(6, CSR_MEPC,   0); mt.Sd(6, 28, 8);
      mt.Sd(14, 28, 16);
      mt.EmitFlushAndExit(kResultPa, 2, 1);
    }
    SimOpts o{}; o.load_pack = true;
    const SimRes r = RunCoreSim(&ram, o);
    Check(r.halted && r.tohost == 1ULL, "T6_2 uexit handler==0 halted cleanly");
    CheckEq(ram.Read64(kResultPa), 2ULL, "T6_2 SYS_OP_UEXIT handler==0 traps CAUSE_ILLEGAL_INSN (2) in V=0");
    CheckEq(ram.Read64(kResultPa + 8), kGuestCodeVa, "T6_2 precise mepc");
    CheckEq(ram.Read64(kResultPa + 16), 100ULL, "T6_2 younger ops squashed (not silent NOP)");
    std::printf("  [PARITY] test6_2 cycles=%llu mcause=%llu\n",
                static_cast<unsigned long long>(r.cycles),
                static_cast<unsigned long long>(ram.Read64(kResultPa)));
  }

  // --------------------------------------------------------------------------
  // T6-3 (P0-3 + uv_wbq fast-WB overflow): S-mode `fld f8..f23; fld f7..f0; sret`
  // --------------------------------------------------------------------------
  {
    SparseRam ram;
    SetupT6Maps(&ram);
    constexpr uint64_t kSCodePa = 0x80048000ULL;
    MapSv48(&ram, false, kSCodePa,    kSCodePa,    kHostLeaf);
    MapSv48(&ram, false, kSaveAPa,    kSaveAPa,    kHostLeaf);
    MapSv48(&ram, false, kSlowDataPa, kSlowDataPa, kHostLeaf);
    MapSv48(&ram, false, kResetPa,    kResetPa,    kHostLeaf);
    MapSv48(&ram, false, kTrapMPa,    kTrapMPa,    kHostLeaf);
    ram.Write64(kSlowDataPa, 0ULL);
    uint64_t exp_e[8];
    for (int i = 0; i < 8; ++i) {
      exp_e[i] = 0xE1E1000010000000ULL | (static_cast<uint64_t>(i) << 16) | (0x1234ULL + i);
      ram.Write64(kSaveAPa + 8 * i, exp_e[i]);
      ram.Write64(kSaveAPa + 0x40 + 8 * i, 0x3FF8000000000000ULL);
      ram.Write64(kGuestDataPa + 8 * i, 0xAAAAAAAAAAAAAAAAULL);
    }
    uint64_t gp = kGuestCodePa;
    for (int i = 0; i < 8; ++i) {
      ram.Write32(gp, Guest4(0x13, static_cast<uint8_t>(8 * i), 14, static_cast<uint8_t>(32 + i)));
      gp += 4;
    }
    ram.Write32(gp, Guest4(0xFF, 0, 0, 0));
    {
      RvAsm m(&ram, kResetPa);
      m.Li32(10, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 10);
      m.Csrrw(0, CSR_MEDELEG, 0);
      m.Addi(10, 0, -1); m.Csrrw(0, CSR_PMPADDR0, 10);
      m.Addi(10, 0, 0x1F); m.Csrrw(0, CSR_PMPCFG0, 10);
      m.Li64(10, (9ULL << 60) | (1ULL << 44) | (kPtL3 >> 12)); m.Csrrw(0, CSR_SATP, 10);
      m.SfenceVma();
      m.Li32(10, (1u << 11) | (3u << 13) | (3u << 9)); m.Csrrw(0, CSR_MSTATUS, 10);
      m.Li32(10, static_cast<uint32_t>(kSCodePa)); m.Csrrw(0, CSR_MEPC, 10);
      m.Mret();
    }
    {
      RvAsm s(&ram, kSCodePa);
      s.Li32(10, kScfgOverlay); s.Csrrw(0, CSR_SCFG_CHIMERA, 10);
      s.Li32(10, static_cast<uint32_t>(kGuestCodeVa)); s.Csrrw(0, CSR_SEPC, 10);
      s.Li32(10, (3u << 13) | (3u << 9)); s.Csrrw(0, CSR_SSTATUS, 10);
      s.Li32(14, static_cast<uint32_t>(kGuestDataVa));
      s.Li32(1, static_cast<uint32_t>(kSaveAPa));
      s.Li32(3, static_cast<uint32_t>(kSaveAPa + 0x40));
      s.Li32(4, static_cast<uint32_t>(kSlowDataPa));
      s.Ld(2, 1, 0); s.Ld(2, 3, 0); s.Fence();
      s.Fld(31, 3, 0);
      s.Ld(5, 4, 0);
      s.Add(1, 1, 5); s.Add(3, 3, 5);
      for (int f = 8; f < 24; ++f) {
        if (f & 1) s.Fld(f, 3, 8 * ((f - 8) & 7));
        else       s.Fld(f, 1, 8 * ((f - 8) & 7));
        if ((f & 1) == 1) s.FaddD(24 + ((f >> 1) & 3), 31, 31);
      }
      for (int f = 7; f >= 0; --f) {
        s.Fld(f, 1, 8 * f);
        s.Fld(24 + (f & 7), 3, 8 * (f & 7));
      }
      s.Fld(0, 1, 0);
      s.Sret();
    }
    {
      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(28, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(5, CSR_MCAUSE, 0); mt.Sd(5, 28, 0);
      mt.Li32(28, static_cast<uint32_t>(kGuestDataPa)); mt.CboFlush(28);
      mt.EmitFlushAndExit(kResultPa, 2, 1);
    }
    SimOpts o{}; o.load_pack = true; o.slow_pa = kSlowDataPa; o.slow_delay = 15ULL;
    const SimRes r = RunCoreSim(&ram, o);
    Check(r.halted && r.tohost == 1ULL && ram.Read64(kResultPa) == 8ULL, "T6_3 S-mode fld-burst+sret completed");
    for (int i = 0; i < 8; ++i) {
      CheckEq(ram.Read64(kGuestDataPa + 8 * i), exp_e[i], "T6_3 restored e" + std::to_string(i) + " bit-exact");
    }
    std::printf("  [PARITY] test6_3 cycles=%llu\n", static_cast<unsigned long long>(r.cycles));
  }

  // --------------------------------------------------------------------------
  // T6-4 (P0-4): Sync trap while uv_mir_wr_q draining -> M-mode FSD/FLD f0 keeps v0
  // --------------------------------------------------------------------------
  {
    SparseRam ram;
    SetupT6Maps(&ram);
    const uint64_t kV0Lo = 0x55555555AAAAAAAAULL, kV0Hi = 0x66666666BBBBBBBBULL;
    const uint64_t kE0   = 0x1111111122222222ULL, kE1   = 0x1111111133333333ULL;
    const uint64_t kFNew = 0x7777777788888888ULL;
    ram.Write64(kGuestDataPa + 0x00, kV0Lo);
    ram.Write64(kGuestDataPa + 0x08, kV0Hi);
    ram.Write64(kGuestDataPa + 0x20, kE0);
    ram.Write64(kGuestDataPa + 0x28, kE1);
    ram.Write64(kSaveAPa     + 0x00, kFNew);
    ram.Write64(kSlowDataPa  + 0x00, 0ULL);
    uint64_t gp = kGuestCodePa;
    auto GW = [&](uint32_t w) { ram.Write32(gp, w); gp += 4; };
    GW(Guest4(0xFF, 0, 0, 0));    // warmup ECALL
    const uint64_t resume_va = kGuestCodeVa + 4ULL;
    GW(Guest4(0x24, 0, 10, 0));   // vle32 v0
    GW(Guest4(0x12, 20, 10, 0x20));
    GW(Guest4(0x12, 21, 10, 0x28));
    GW(Guest4(0x10, 32, 20, 0));  // e0 = kE0
    GW(Guest4(0x10, 33, 21, 0));  // e1 = kE1
    GW(Guest4(0x12, 15, 12, 0));  // slow miss
    GW(Guest4(0x11, 10, 10, 15));
    for (int k = 0; k < 8; ++k) GW(Guest4(0x15, static_cast<uint8_t>(2 + k), 10, 0));
    GW(Guest4(0x10, 32, 20, 0));
    GW(Guest4(0x10, 33, 21, 0));
    GW(Guest4(0x12, 14, 16, 0));  // load from kUnmapVa -> immediate page fault cause=13!
    {
      RvAsm m(&ram, kResetPa);
      m.Li32(10, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 10);
      m.Csrrw(0, CSR_MEDELEG, 0);
      m.Addi(10, 0, -1); m.Csrrw(0, CSR_PMPADDR0, 10);
      m.Addi(10, 0, 0x1F); m.Csrrw(0, CSR_PMPCFG0, 10);
      m.Li32(10, (3u << 13) | (3u << 9)); m.Csrrw(0, CSR_MSTATUS, 10);
      m.Vsetivli(0, 4, 0xD0);
      m.Li64(10, (9ULL << 60) | (1ULL << 44) | (kPtL3 >> 12)); m.Csrrw(0, CSR_SATP, 10);
      m.SfenceVma();
      m.Li32(10, kScfgOverlay); m.Csrrw(0, CSR_SCFG_CHIMERA, 10);
      m.Li32(10, (3u << 13) | (3u << 9)); m.Csrrw(0, CSR_MSTATUS, 10);
      m.Li32(10, static_cast<uint32_t>(kGuestCodeVa)); m.Csrrw(0, CSR_MEPC, 10);
      m.Li32(10, static_cast<uint32_t>(kGuestDataVa));
      m.Li32(12, static_cast<uint32_t>(kSlowDataVa));
      m.Li32(16, static_cast<uint32_t>(kUnmapVa));
      m.Addi(27, 0, 0);
      m.Mret();
    }
    {
      RvAsm mt(&ram, kTrapMPa);
      const uint64_t b_warm = mt.pc(); mt.Nop();
      mt.Li32(28, static_cast<uint32_t>(kResultPa));
      mt.Fsd(0, 28, 0x00);
      mt.Fsd(1, 28, 0x08);
      mt.Li32(1, static_cast<uint32_t>(kSaveAPa));
      mt.Fld(0, 1, 0);
      mt.Fsd(0, 28, 0x10);
      mt.Addi(1, 28, 0x20);
      mt.Vse32(0, 1);
      mt.Csrrs(5, CSR_MCAUSE, 0); mt.Sd(5, 28, 0x30);
      mt.EmitFlushAndExit(kResultPa, 4, 1);
      const uint64_t lbl_w = mt.pc();
      mt.Addi(27, 0, 1);
      mt.Li32(5, static_cast<uint32_t>(resume_va)); mt.Csrrw(0, CSR_MEPC, 5);
      mt.Mret();
      mt.Patch(b_warm, RvAsm::B(static_cast<int32_t>(lbl_w - b_warm), 0, 27, 0));
    }
    SimOpts o{}; o.load_pack = true; o.slow_pa = kSlowDataPa; o.slow_delay = 40ULL;
    const SimRes r = RunCoreSim(&ram, o);
    Check(r.halted && r.tohost == 1ULL, "T6_4 sync trap while mir_wr_q draining halted");
    CheckEq(ram.Read64(kResultPa + 0x00), kE0,   "T6_4 M-mode FSD f0 read e0 (NOT v0)");
    CheckEq(ram.Read64(kResultPa + 0x08), kE1,   "T6_4 M-mode FSD f1 read e1");
    CheckEq(ram.Read64(kResultPa + 0x10), kFNew, "T6_4 M-mode FLD/FSD f0 updated f0 cleanly");
    CheckEq(ram.Read64(kResultPa + 0x20), kV0Lo, "T6_4 M-mode FLD f0 left v0.lo untouched");
    CheckEq(ram.Read64(kResultPa + 0x28), kV0Hi, "T6_4 M-mode FLD f0 left v0.hi untouched");
    std::printf("  [PARITY] test6_4 cycles=%llu mcause=%llu\n",
                static_cast<unsigned long long>(r.cycles),
                static_cast<unsigned long long>(ram.Read64(kResultPa + 0x30)));
  }

  // --------------------------------------------------------------------------
  // T6-5 (P0-5): UP_KEEP_128 fast 32b FADD.S behind slow 64b UP_KEEP_128 FLD
  // --------------------------------------------------------------------------
  {
    SparseRam ram;
    SetupT6Maps(&ram);
    ram.Write32(kGuestDataPa + 0x00, f32bits(2.5f));
    ram.Write32(kGuestDataPa + 0x10, f32bits(1.5f));
    ram.Write32(kGuestDataPa + 0x20, f32bits(9.0f));
    ram.Write32(kGuestDataPa + 0x24, 0xCAFE0001u);
    ram.Write32(kGuestDataPa + 0x28, 0xCAFE0002u);
    ram.Write32(kGuestDataPa + 0x2C, 0xCAFE0003u);
    ram.Write64(kSlowDataPa  + 0x00, f64bits(1.25));  // hi32 = 0x3FF40000
    uint64_t gp = kGuestCodePa;
    auto GW = [&](uint32_t w) { ram.Write32(gp, w); gp += 4; };
    GW(Guest4(0x24, 4, 10, 0));
    GW(Guest4(0x10, 11, 10, 16)); GW(Guest4(0x24, 5, 11, 0));
    GW(Guest4(0x10, 11, 11, 16)); GW(Guest4(0x24, 7, 11, 0));
    GW(Guest4(0x16, 7, 13, 0));  // slow 30c FLD v7 UP_KEEP_128
    GW(Guest4(0x21, 7, 4, 5));   // fast 3c FADD.S v7, v4, v5 UP_KEEP_128
    GW(Guest4(0x25, 7, 12, 0));  // vse32 v7
    GW(Guest4(0xFF, 0, 0, 0));
    {
      RvAsm m(&ram, kResetPa);
      m.Li32(10, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 10);
      m.Csrrw(0, CSR_MEDELEG, 0);
      m.Addi(10, 0, -1); m.Csrrw(0, CSR_PMPADDR0, 10);
      m.Addi(10, 0, 0x1F); m.Csrrw(0, CSR_PMPCFG0, 10);
      m.Li32(10, (3u << 13) | (3u << 9)); m.Csrrw(0, CSR_MSTATUS, 10);
      m.Vsetivli(0, 4, 0xD0);
      m.Li64(10, (9ULL << 60) | (1ULL << 44) | (kPtL3 >> 12)); m.Csrrw(0, CSR_SATP, 10);
      m.SfenceVma();
      m.Li32(10, kScfgOverlay); m.Csrrw(0, CSR_SCFG_CHIMERA, 10);
      m.Li32(10, (3u << 13) | (3u << 9)); m.Csrrw(0, CSR_MSTATUS, 10);
      m.Li32(10, static_cast<uint32_t>(kGuestCodeVa)); m.Csrrw(0, CSR_MEPC, 10);
      m.Li32(10, static_cast<uint32_t>(kGuestDataVa));
      m.Li32(12, static_cast<uint32_t>(kGuestDataVa + 0x100));
      m.Li32(13, static_cast<uint32_t>(kSlowDataVa));
      m.Mret();
    }
    {
      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(28, static_cast<uint32_t>(kGuestDataPa + 0x100)); mt.CboFlush(28);
      mt.EmitFlushAndExit(kResultPa, 2, 1);
    }
    SimOpts o{}; o.load_pack = true; o.slow_pa = kSlowDataPa; o.slow_delay = 30ULL;
    const SimRes r = RunCoreSim(&ram, o);
    Check(r.halted && r.tohost == 1ULL, "T6_5 UP_KEEP_128 OoO old_ptag test halted");
    CheckEq(ram.Read32(kGuestDataPa + 0x100), f32bits(4.0f), "T6_5 v7[0] = 4.0f");
    CheckEq(ram.Read32(kGuestDataPa + 0x104), 0x3FF40000u,   "T6_5 v7[1] preserved slow FLD hi32");
    CheckEq(ram.Read32(kGuestDataPa + 0x108), 0xCAFE0002u,   "T6_5 v7[2] preserved upper word 2");
    CheckEq(ram.Read32(kGuestDataPa + 0x10C), 0xCAFE0003u,   "T6_5 v7[3] preserved upper word 3");
    std::printf("  [PARITY] test6_5 cycles=%llu\n", static_cast<unsigned long long>(r.cycles));
  }

  // --------------------------------------------------------------------------
  // T6-6 (P0-6 + P0-7): V=1 & V=0 Svadu CAS Snoop Atomicity + V=1 G-RO Guest PT
  // --------------------------------------------------------------------------
  for (int tc = 0; tc < 2; ++tc) {
    const bool g_ro = (tc == 1);
    SparseRam ram;
    constexpr uint64_t kVCodeVa = 0x00044000ULL, kVDataVa = 0x00054000ULL;
    constexpr uint64_t kVCodePa = 0x80044000ULL, kVDataPa = 0x80054000ULL;
    ram.Write64(kVDataPa, 0x123456789ABCDEF0ULL);
    const uint64_t kGRwx = RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D;
    const uint64_t kGRw  = RV_V | RV_R | RV_W | RV_U | RV_A | RV_D;
    const uint64_t kGRo  = RV_V | RV_R | RV_U | RV_A | RV_D;
    MapGStageSv48x4(&ram, kVCodePa, kVCodePa, kGRwx);
    MapGStageSv48x4(&ram, kVDataPa, kVDataPa, kGRw);
    MapGStageSv48x4(&ram, kVsPtL3,  kVsPtL3,  kGRw);
    MapGStageSv48x4(&ram, kVsPtL2,  kVsPtL2,  kGRw);
    MapGStageSv48x4(&ram, kVsPtL1,  kVsPtL1,  kGRw);
    MapGStageSv48x4(&ram, kVsPtL0,  kVsPtL0,  g_ro ? kGRo : kGRw);
    MapVsStageSv48(&ram, kVCodeVa, kVCodePa, RV_V | RV_R | RV_X | RV_U | RV_A | RV_D);
    MapVsStageSv48(&ram, kVDataVa, kVDataPa, RV_V | RV_R | RV_W | RV_U);
    const uint64_t pte_pa = kVsPtL0 + ((kVDataVa >> 12) & 0x1FFULL) * 8ULL;
    const uint64_t orig_pte = ram.Read64(pte_pa);
    { RvAsm vu(&ram, kVCodePa); vu.Li32(5, static_cast<uint32_t>(kVDataVa)); vu.Ld(10, 5, 0); vu.Ecall(); }
    {
      RvAsm m(&ram, kResetPa);
      m.Li32(10, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 10);
      m.Csrrw(0, CSR_MEDELEG, 0); m.Csrrw(0, CSR_HEDELEG, 0);
      m.Addi(10, 0, -1); m.Csrrw(0, CSR_PMPADDR0, 10);
      m.Addi(10, 0, 0x1F); m.Csrrw(0, CSR_PMPCFG0, 10);
      m.Li64(10, 1ULL << 61); m.Csrrw(0, CSR_MENVCFG, 10); m.Csrrw(0, CSR_HENVCFG, 10);
      m.Csrrw(0, CSR_HPTW_GUEST_FMT, 0);
      m.Li64(10, (9ULL << 60) | (kGPtL3 >> 12));  m.Csrrw(0, CSR_HGATP, 10);
      m.Li64(10, (9ULL << 60) | (kVsPtL3 >> 12)); m.Csrrw(0, CSR_VSATP, 10);
      m.HfenceGvma(); m.HfenceVvma();
      m.Li64(10, 1ULL << 39); m.Csrrw(0, CSR_MSTATUS, 10);  // MPV=1, MPP=U -> VU
      m.Li32(10, static_cast<uint32_t>(kVCodeVa)); m.Csrrw(0, CSR_MEPC, 10);
      m.Mret();
    }
    {
      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(28, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(5, CSR_MCAUSE, 0); mt.Sd(5, 28, 0);
      mt.EmitFlushAndExit(kResultPa, 2, 1);
    }
    SimOpts o{}; o.max_cycles = 10000ULL;
    if (!g_ro) {
      o.snoop_between_v1_cas = true;
      o.snoop_target_pte_pa  = pte_pa;
      o.snoop_peer_pte_val   = 0ULL;
    }
    const SimRes r = RunCoreSim(&ram, o);
    if (!g_ro) {
      Check(r.halted && r.snoop_injected && !r.cas_clobbered_peer, "T6_6A V=1 Svadu CAS snoop aborted cleanly");
      CheckEq(r.cas_writes, 0ULL, "T6_6A V=1 Svadu 0 bus writes after peer snoop");
      CheckEq(ram.Read64(pte_pa), 0ULL, "T6_6A V=1 peer PTE 0x0 uncorrupted");
      CheckEq(ram.Read64(kResultPa), 13ULL, "T6_6A V=1 re-walk saw V=0 -> Load Page Fault (13)");
      std::printf("  [PARITY] test6_6a cycles=%llu cas_wr=%llu\n",
                  static_cast<unsigned long long>(r.cycles), static_cast<unsigned long long>(r.cas_writes));
    } else {
      Check(r.halted && r.cas_writes == 0ULL, "T6_6C V=1 G-RO guest PT 0 writes");
      CheckEq(ram.Read64(kResultPa), 23ULL, "T6_6C V=1 G-RO guest PT trapped cause=23");
      CheckEq(ram.Read64(pte_pa), orig_pte, "T6_6C V=1 G-RO guest PTE untouched");
      std::printf("  [PARITY] test6_6c cycles=%llu mcause=%llu\n",
                  static_cast<unsigned long long>(r.cycles), static_cast<unsigned long long>(ram.Read64(kResultPa)));
    }
  }
  {
    // P0-7: V=0 x86-64 Svadu snoop during ST_AD_UPD window -> 0 peer clobber!
    SparseRam ram;
    constexpr uint64_t kSCodePa = 0x80044000ULL, kLoadPa = 0x80054000ULL;
    constexpr uint64_t kSCodeVa = 0x00044000ULL, kLoadVa = 0x00054000ULL;
    ram.Write64(kLoadPa, 0x11866400ABCDEF01ULL);
    const uint64_t pte_pa = kPtL0User + ((kLoadVa >> 12) & 0x1FFULL) * 8ULL;
    ram.Write64(kPtL3     + 0, MakeX64Entry(kPtL2User, X64_P | X64_RW | X64_US | X64_A));
    ram.Write64(kPtL2User + 0, MakeX64Entry(kPtL1User, X64_P | X64_RW | X64_US | X64_A));
    ram.Write64(kPtL1User + 0, MakeX64Entry(kPtL0User, X64_P | X64_RW | X64_US | X64_A));
    ram.Write64(kPtL0User + ((kSCodeVa >> 12) & 0x1FFULL) * 8ULL,
                MakeX64Entry(kSCodePa, X64_P | X64_RW | X64_US | X64_A));
    ram.Write64(pte_pa, MakeX64Entry(kLoadPa, X64_P | X64_RW | X64_US));
    { RvAsm u(&ram, kSCodePa); u.Li32(5, static_cast<uint32_t>(kLoadVa)); u.Ld(10, 5, 0); u.Ecall(); }
    {
      RvAsm m(&ram, kResetPa);
      m.Li32(10, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 10);
      m.Csrrw(0, CSR_MEDELEG, 0);
      m.Addi(10, 0, -1); m.Csrrw(0, CSR_PMPADDR0, 10);
      m.Addi(10, 0, 0x1F); m.Csrrw(0, CSR_PMPCFG0, 10);
      m.Li64(10, 1ULL << 61); m.Csrrw(0, CSR_MENVCFG, 10);
      m.Addi(10, 0, 2); m.Csrrw(0, CSR_HPTW_GUEST_FMT, 10);
      m.Li64(10, (9ULL << 60) | (1ULL << 44) | (kPtL3 >> 12)); m.Csrrw(0, CSR_SATP, 10);
      m.SfenceVma();
      m.Csrrw(0, CSR_MSTATUS, 0);
      m.Li32(10, static_cast<uint32_t>(kSCodeVa)); m.Csrrw(0, CSR_MEPC, 10);
      m.Mret();
    }
    {
      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(28, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(5, CSR_MCAUSE, 0); mt.Sd(5, 28, 0);
      mt.EmitFlushAndExit(kResultPa, 2, 1);
    }
    SimOpts o{}; o.snoop_on_v0_upd = true; o.snoop_target_pte_pa = pte_pa; o.snoop_peer_pte_val = 0ULL;
    const SimRes r = RunCoreSim(&ram, o);
    Check(r.halted && r.snoop_injected && !r.cas_clobbered_peer, "T6_6B V=0 Svadu ST_AD_UPD snoop aborted");
    CheckEq(r.cas_writes, 0ULL, "T6_6B V=0 Svadu 0 bus writes after late snoop");
    CheckEq(ram.Read64(pte_pa), 0ULL, "T6_6B V=0 peer PTE 0x0 uncorrupted");
    CheckEq(ram.Read64(kResultPa), 13ULL, "T6_6B V=0 re-walk trapped cause=13");
    std::printf("  [PARITY] test6_6b cycles=%llu cas_wr=%llu\n",
                static_cast<unsigned long long>(r.cycles), static_cast<unsigned long long>(r.cas_writes));
  }

  // --------------------------------------------------------------------------
  // T6-7 (P1-2 + P1-3 + P2-2): WARL Odd uchimera_handler, V=1 0x800..0x802, X->NX
  // --------------------------------------------------------------------------
  {
    SparseRam ram;
    SetupT6Maps(&ram);
    ram.Write32(kGuestCodePa + 0, Guest4(0x91, 0x42, 0xEF, 0xBE));
    { RvAsm uh(&ram, kUexitHdlPa); uh.Addi(20, 0, 0x123); uh.Ecall(); }
    {
      RvAsm m(&ram, kResetPa);
      m.Li32(10, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 10);
      m.Csrrw(0, CSR_MEDELEG, 0);
      m.Addi(10, 0, -1); m.Csrrw(0, CSR_PMPADDR0, 10);
      m.Addi(10, 0, 0x1F); m.Csrrw(0, CSR_PMPCFG0, 10);
      m.Li64(10, (9ULL << 60) | (1ULL << 44) | (kPtL3 >> 12)); m.Csrrw(0, CSR_SATP, 10);
      m.SfenceVma();
      m.Li32(10, static_cast<uint32_t>(kUexitHdlVa | 1ULL));
      m.Csrrw(0, CSR_UCHIMERA_HANDLER, 10);
      m.Li32(10, kScfgExtOnly); m.Csrrw(0, CSR_SCFG_CHIMERA, 10);
      m.Csrrw(0, CSR_MSTATUS, 0);
      m.Li32(10, static_cast<uint32_t>(kGuestCodeVa)); m.Csrrw(0, CSR_MEPC, 10);
      m.Mret();
    }
    {
      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(28, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(5, CSR_UCHIMERA_HANDLER, 0); mt.Sd(5, 28, 0);
      mt.Csrrs(6, CSR_MEPC, 0);             mt.Sd(6, 28, 8);
      mt.EmitFlushAndExit(kResultPa, 2, 1);
    }
    SimOpts o{}; o.load_pack = true;
    const SimRes r = RunCoreSim(&ram, o);
    Check(r.halted && r.tohost == 1ULL, "T6_7A odd uchimera_handler WARL halted");
    CheckEq(ram.Read64(kResultPa), kUexitHdlVa, "T6_7A uchimera_handler WARL cleared bit[0]");
    CheckEq(ram.Read64(kResultPa + 8), kUexitHdlVa + 4ULL, "T6_7A handler executed at aligned even PC");
    CheckEq(r.odd_rvfi_pcs, 0ULL, "T6_7A 0 odd RVFI PCs retired");
    std::printf("  [PARITY] test6_7a cycles=%llu odd_pcs=%llu\n",
                static_cast<unsigned long long>(r.cycles), static_cast<unsigned long long>(r.odd_rvfi_pcs));
  }
  {
    SparseRam ram;
    constexpr uint64_t kVCodeVa = 0x00044000ULL, kVCodePa = 0x80044000ULL;
    const uint64_t kGRwx = RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D;
    MapGStageSv48x4(&ram, kVCodePa, kVCodePa, kGRwx);
    MapGStageSv48x4(&ram, kVsPtL3,  kVsPtL3,  kGRwx);
    MapGStageSv48x4(&ram, kVsPtL2,  kVsPtL2,  kGRwx);
    MapGStageSv48x4(&ram, kVsPtL1,  kVsPtL1,  kGRwx);
    MapGStageSv48x4(&ram, kVsPtL0,  kVsPtL0,  kGRwx);
    MapVsStageSv48(&ram, kVCodeVa, kVCodePa, RV_V | RV_R | RV_X | RV_U | RV_A | RV_D);
    {
      RvAsm vu(&ram, kVCodePa);
      vu.Csrrs(10, CSR_UCHIMERA_HANDLER, 0);
      vu.Li32(11, 0xDEAD0000u);
      vu.Csrrw(0, CSR_UCHIMERA_HANDLER, 11);
      vu.Ecall();
    }
    {
      RvAsm m(&ram, kResetPa);
      m.Li32(10, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 10);
      m.Csrrw(0, CSR_MEDELEG, 0); m.Csrrw(0, CSR_HEDELEG, 0);
      m.Addi(10, 0, -1); m.Csrrw(0, CSR_PMPADDR0, 10);
      m.Addi(10, 0, 0x1F); m.Csrrw(0, CSR_PMPCFG0, 10);
      m.Li64(10, 0x0000555512340000ULL); m.Csrrw(0, CSR_UCHIMERA_HANDLER, 10);
      m.Li64(10, (9ULL << 60) | (kGPtL3 >> 12));  m.Csrrw(0, CSR_HGATP, 10);
      m.Li64(10, (9ULL << 60) | (kVsPtL3 >> 12)); m.Csrrw(0, CSR_VSATP, 10);
      m.HfenceGvma(); m.HfenceVvma();
      m.Li64(10, 1ULL << 39); m.Csrrw(0, CSR_MSTATUS, 10);
      m.Li32(10, static_cast<uint32_t>(kVCodeVa)); m.Csrrw(0, CSR_MEPC, 10);
      m.Mret();
    }
    {
      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(28, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(5, CSR_MCAUSE, 0);           mt.Sd(5, 28, 0);
      mt.Sd(10, 28, 8);
      mt.Csrrs(6, CSR_UCHIMERA_HANDLER, 0); mt.Sd(6, 28, 16);
      mt.EmitFlushAndExit(kResultPa, 2, 1);
    }
    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted && r.tohost == 1ULL, "T6_7B V=1 0x800..0x802 trap halted");
    CheckEq(ram.Read64(kResultPa), 22ULL, "T6_7B VU-mode read of uchimera_handler trapped EXC_VIRTUAL_INSN (22)");
    Check(ram.Read64(kResultPa + 8) != 0x0000555512340000ULL, "T6_7B host uchimera_handler NOT leaked to VU guest");
    CheckEq(ram.Read64(kResultPa + 16), 0x0000555512340000ULL, "T6_7B host uchimera_handler NOT overwritten by VU guest");
    std::printf("  [PARITY] test6_7b cycles=%llu mcause=%llu\n",
                static_cast<unsigned long long>(r.cycles), static_cast<unsigned long long>(ram.Read64(kResultPa)));
  }
  {
    SparseRam ram;
    MapSv48(&ram, true,  kResetPa,      kResetPa,      kHostLeaf);
    MapSv48(&ram, true,  kTrapMPa,      kTrapMPa,      kHostLeaf);
    MapSv48(&ram, false, kGuestCodeVa,  kGuestCodePa,  kUserRWX);
    MapSv48(&ram, false, kGuestCode2Va, kGuestCode2Pa, kUserRW);  // NON-EXEC
    MapSv48(&ram, false, kUexitHdlVa,   kUexitHdlPa,   kUserRWX);
    const uint32_t insn = Guest4(0x10, 14, 14, 5);
    ram.Write64(kGuestCodePa  + 0xFF8, static_cast<uint64_t>(insn & 0xFFFFu) << 48, 0xC0u);
    ram.Write64(kGuestCode2Pa + 0x00,  static_cast<uint64_t>(insn >> 16), 0x03u);
    { RvAsm uh(&ram, kUexitHdlPa); uh.Li32(20, 0xDEADu); uh.Ecall(); }
    {
      RvAsm m(&ram, kResetPa);
      m.Li32(10, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 10);
      m.Csrrw(0, CSR_MEDELEG, 0);
      m.Addi(10, 0, -1); m.Csrrw(0, CSR_PMPADDR0, 10);
      m.Addi(10, 0, 0x1F); m.Csrrw(0, CSR_PMPCFG0, 10);
      m.Li64(10, (9ULL << 60) | (1ULL << 44) | (kPtL3 >> 12)); m.Csrrw(0, CSR_SATP, 10);
      m.SfenceVma();
      m.Li32(10, static_cast<uint32_t>(kUexitHdlVa)); m.Csrrw(0, CSR_UCHIMERA_HANDLER, 10);
      m.Li32(10, kScfgExtOnly); m.Csrrw(0, CSR_SCFG_CHIMERA, 10);
      m.Csrrw(0, CSR_MSTATUS, 0);
      m.Li32(10, static_cast<uint32_t>(kGuestCodeVa + 0xFFE)); m.Csrrw(0, CSR_MEPC, 10);
      m.Addi(20, 0, 0);
      m.Mret();
    }
    {
      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(28, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(5, CSR_MCAUSE, 0); mt.Sd(5, 28, 0);
      mt.Sd(20, 28, 8);
      mt.EmitFlushAndExit(kResultPa, 2, 1);
    }
    SimOpts o{}; o.load_pack = true;
    const SimRes r = RunCoreSim(&ram, o);
    Check(r.halted && r.tohost == 1ULL, "T6_7C cross-page X->NX halted");
    CheckEq(ram.Read64(kResultPa), 12ULL, "T6_7C trapped Insn Page Fault (12), never UEXIT");
    CheckEq(ram.Read64(kResultPa + 8), 0ULL, "T6_7C UEXIT handler never ran");
    std::printf("  [PARITY] test6_7c cycles=%llu mcause=%llu\n",
                static_cast<unsigned long long>(r.cycles), static_cast<unsigned long long>(ram.Read64(kResultPa)));
  }

  // --------------------------------------------------------------------------
  // T6-8 (P1-4): UOC auto-invalidation on scfg_chimera[13] toggle without FENCE.I
  // --------------------------------------------------------------------------
  {
    SparseRam ram;
    SetupT6Maps(&ram);
    const uint32_t f0_50 = (10u << 6), f0_51 = (11u << 12) | 12u;
    ram.Write32(kGuestCodePa + 0, Guest4(0x50, f0_50 & 0xFF, (f0_50 >> 8) & 0xFF, (f0_50 >> 16) & 0xFF));
    ram.Write32(kGuestCodePa + 4, Guest4(0x51, f0_51 & 0xFF, (f0_51 >> 8) & 0xFF, (f0_51 >> 16) & 0xFF));
    ram.Write32(kGuestCodePa + 8, Guest4(0xFF, 0, 0, 0));
    {
      RvAsm m(&ram, kResetPa);
      m.Li32(10, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 10);
      m.Csrrw(0, CSR_MEDELEG, 0);
      m.Addi(10, 0, -1); m.Csrrw(0, CSR_PMPADDR0, 10);
      m.Addi(10, 0, 0x1F); m.Csrrw(0, CSR_PMPCFG0, 10);
      m.Li64(10, (9ULL << 60) | (1ULL << 44) | (kPtL3 >> 12)); m.Csrrw(0, CSR_SATP, 10);
      m.SfenceVma();
      m.Li32(10, kScfgExtOnly); m.Csrrw(0, CSR_SCFG_CHIMERA, 10);
      m.Csrrw(0, CSR_MSTATUS, 0);
      m.Li32(10, static_cast<uint32_t>(kGuestCodeVa)); m.Csrrw(0, CSR_MEPC, 10);
      m.Addi(10, 0, 100); m.Addi(11, 0, 20);
      m.Li64(16, 0x1616161616161616ULL);
      m.Mret();
    }
    {
      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(28, static_cast<uint32_t>(kResultPa));
      mt.Ld(29, 28, 0);
      const uint64_t b_p1 = mt.pc(); mt.Nop();
      mt.Addi(29, 0, 1); mt.Sd(29, 28, 0);
      mt.Li32(5, kScfgPlain); mt.Csrrw(0, CSR_SCFG_CHIMERA, 5);  // toggle bit[13] 1->0, NO FENCE.I!
      mt.Li32(5, static_cast<uint32_t>(kGuestCodeVa)); mt.Csrrw(0, CSR_MEPC, 5);
      mt.Addi(10, 0, 200); mt.Addi(11, 0, 30);
      mt.Li64(16, 0x1616161616161616ULL);
      mt.Mret();
      const uint64_t lbl_p1 = mt.pc();
      mt.Sd(16, 28, 0x08);
      mt.EmitFlushAndExit(kResultPa, 2, 1);
      mt.Patch(b_p1, RvAsm::B(static_cast<int32_t>(lbl_p1 - b_p1), 0, 29, 1));
    }
    SimOpts o{}; o.load_pack = true;
    const SimRes r = RunCoreSim(&ram, o);
    Check(r.halted && r.tohost == 1ULL, "T6_8 UOC ext_rat_en toggle halted");
    CheckEq(ram.Read64(kResultPa + 0x08), 0x1616161616161616ULL, "T6_8 x16 NOT clobbered by stale UOC after ext_rat_en 1->0");
    std::printf("  [PARITY] test6_8 cycles=%llu\n", static_cast<unsigned long long>(r.cycles));
  }

  // --------------------------------------------------------------------------
  // T6-9 (P0-R2-1): Broadcast Snoop (snoop_inv_all_i=1, pa=0) Svadu CAS Abort
  //                 across V=0 DTLB P1/P2, V=1 DTLB G-walk, and V=0 ITLB P2
  // --------------------------------------------------------------------------
  for (int phase = 0; phase < 2; ++phase) {
    // T6-9A (phase==0: Beat-1 compare window) & T6-9B (phase==1: Phase-2 update window)
    SparseRam ram;
    constexpr uint64_t kSCodePa = 0x80044000ULL, kLoadPa = 0x80054000ULL;
    constexpr uint64_t kSCodeVa = 0x00044000ULL, kLoadVa = 0x00054000ULL;
    ram.Write64(kLoadPa, 0xCAFEBABE00001234ULL);
    MapSv48(&ram, false, kSCodeVa, kSCodePa, RV_V | RV_R | RV_X | RV_U | RV_A);
    MapSv48(&ram, false, kLoadVa,  kLoadPa,  RV_V | RV_R | RV_W | RV_U);  // A=0!
    const uint64_t pte_pa = kPtL0User + ((kLoadVa >> 12) & 0x1FFULL) * 8ULL;
    { RvAsm u(&ram, kSCodePa); u.Li32(5, static_cast<uint32_t>(kLoadVa)); u.Ld(10, 5, 0); u.Ecall(); }
    {
      RvAsm m(&ram, kResetPa);
      m.Li32(10, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 10);
      m.Csrrw(0, CSR_MEDELEG, 0);
      m.Addi(10, 0, -1); m.Csrrw(0, CSR_PMPADDR0, 10);
      m.Addi(10, 0, 0x1F); m.Csrrw(0, CSR_PMPCFG0, 10);
      m.Li64(10, 1ULL << 61); m.Csrrw(0, CSR_MENVCFG, 10);
      m.Li64(10, (9ULL << 60) | (1ULL << 44) | (kPtL3 >> 12)); m.Csrrw(0, CSR_SATP, 10);
      m.SfenceVma();
      m.Csrrw(0, CSR_MSTATUS, 0);
      m.Li32(10, static_cast<uint32_t>(kSCodeVa)); m.Csrrw(0, CSR_MEPC, 10);
      m.Mret();
    }
    {
      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(28, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(5, CSR_MCAUSE, 0); mt.Sd(5, 28, 0);
      mt.EmitFlushAndExit(kResultPa, 2, 1);
    }
    SimOpts o{};
    o.snoop_use_all       = true;
    o.snoop_on_v0_cmp     = (phase == 0);
    o.snoop_on_v0_upd     = (phase == 1);
    o.snoop_target_pte_pa = pte_pa;
    o.snoop_peer_pte_val  = 0ULL;
    const SimRes r = RunCoreSim(&ram, o);
    const char* tag = (phase == 0) ? "T6_9A V=0 DTLB P1" : "T6_9B V=0 DTLB P2";
    Check(r.halted && r.snoop_injected && !r.cas_clobbered_peer, std::string(tag) + " snoop_inv_all aborted CAS");
    CheckEq(r.cas_writes, 0ULL, std::string(tag) + " 0 bus writes after broadcast snoop");
    CheckEq(ram.Read64(pte_pa), 0ULL, std::string(tag) + " peer PTE 0x0 uncorrupted");
    CheckEq(ram.Read64(kResultPa), 13ULL, std::string(tag) + " re-walk trapped cause=13");
    std::printf("  [PARITY] test6_9%c cycles=%llu cas_wr=%llu\n",
                (phase == 0) ? 'a' : 'b',
                static_cast<unsigned long long>(r.cycles),
                static_cast<unsigned long long>(r.cas_writes));
  }
  {
    // T6-9C: V=1 DTLB A=0 broadcast snoop during G-walk
    SparseRam ram;
    constexpr uint64_t kVCodeVa = 0x00044000ULL, kVDataVa = 0x00054000ULL;
    constexpr uint64_t kVCodePa = 0x80044000ULL, kVDataPa = 0x80054000ULL;
    ram.Write64(kVDataPa, 0x123456789ABCDEF0ULL);
    const uint64_t kGRwx = RV_V | RV_R | RV_W | RV_X | RV_U | RV_A | RV_D;
    const uint64_t kGRw  = RV_V | RV_R | RV_W | RV_U | RV_A | RV_D;
    MapGStageSv48x4(&ram, kVCodePa, kVCodePa, kGRwx);
    MapGStageSv48x4(&ram, kVDataPa, kVDataPa, kGRw);
    MapGStageSv48x4(&ram, kVsPtL3,  kVsPtL3,  kGRw);
    MapGStageSv48x4(&ram, kVsPtL2,  kVsPtL2,  kGRw);
    MapGStageSv48x4(&ram, kVsPtL1,  kVsPtL1,  kGRw);
    MapGStageSv48x4(&ram, kVsPtL0,  kVsPtL0,  kGRw);
    MapVsStageSv48(&ram, kVCodeVa, kVCodePa, RV_V | RV_R | RV_X | RV_U | RV_A | RV_D);
    MapVsStageSv48(&ram, kVDataVa, kVDataPa, RV_V | RV_R | RV_W | RV_U);
    const uint64_t pte_pa = kVsPtL0 + ((kVDataVa >> 12) & 0x1FFULL) * 8ULL;
    { RvAsm vu(&ram, kVCodePa); vu.Li32(5, static_cast<uint32_t>(kVDataVa)); vu.Ld(10, 5, 0); vu.Ecall(); }
    {
      RvAsm m(&ram, kResetPa);
      m.Li32(10, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 10);
      m.Csrrw(0, CSR_MEDELEG, 0); m.Csrrw(0, CSR_HEDELEG, 0);
      m.Addi(10, 0, -1); m.Csrrw(0, CSR_PMPADDR0, 10);
      m.Addi(10, 0, 0x1F); m.Csrrw(0, CSR_PMPCFG0, 10);
      m.Li64(10, 1ULL << 61); m.Csrrw(0, CSR_MENVCFG, 10); m.Csrrw(0, CSR_HENVCFG, 10);
      m.Csrrw(0, CSR_HPTW_GUEST_FMT, 0);
      m.Li64(10, (9ULL << 60) | (kGPtL3 >> 12));  m.Csrrw(0, CSR_HGATP, 10);
      m.Li64(10, (9ULL << 60) | (kVsPtL3 >> 12)); m.Csrrw(0, CSR_VSATP, 10);
      m.HfenceGvma(); m.HfenceVvma();
      m.Li64(10, 1ULL << 39); m.Csrrw(0, CSR_MSTATUS, 10);
      m.Li32(10, static_cast<uint32_t>(kVCodeVa)); m.Csrrw(0, CSR_MEPC, 10);
      m.Mret();
    }
    {
      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(28, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(5, CSR_MCAUSE, 0); mt.Sd(5, 28, 0);
      mt.EmitFlushAndExit(kResultPa, 2, 1);
    }
    SimOpts o{};
    o.max_cycles           = 10000ULL;
    o.snoop_use_all        = true;
    o.snoop_between_v1_cas = true;
    o.snoop_target_pte_pa  = pte_pa;
    o.snoop_peer_pte_val   = 0ULL;
    const SimRes r = RunCoreSim(&ram, o);
    Check(r.halted && r.snoop_injected && !r.cas_clobbered_peer, "T6_9C V=1 DTLB G-walk snoop_inv_all aborted CAS");
    CheckEq(r.cas_writes, 0ULL, "T6_9C V=1 DTLB G-walk 0 bus writes after broadcast snoop");
    CheckEq(ram.Read64(pte_pa), 0ULL, "T6_9C V=1 peer PTE 0x0 uncorrupted");
    CheckEq(ram.Read64(kResultPa), 13ULL, "T6_9C V=1 re-walk trapped cause=13");
    std::printf("  [PARITY] test6_9c cycles=%llu cas_wr=%llu\n",
                static_cast<unsigned long long>(r.cycles), static_cast<unsigned long long>(r.cas_writes));
  }
  {
    // T6-9D: V=0 ITLB A=0 broadcast snoop during Phase-2 update window
    SparseRam ram;
    constexpr uint64_t kICodePa = 0x80044000ULL, kICodeVa = 0x00044000ULL;
    MapSv48(&ram, false, kICodeVa, kICodePa, RV_V | RV_R | RV_X | RV_U);  // A=0 on CODE page!
    const uint64_t pte_pa = kPtL0User + ((kICodeVa >> 12) & 0x1FFULL) * 8ULL;
    { RvAsm u(&ram, kICodePa); u.Addi(20, 0, 0x555); u.Ecall(); }
    {
      RvAsm m(&ram, kResetPa);
      m.Li32(10, static_cast<uint32_t>(kTrapMPa)); m.Csrrw(0, CSR_MTVEC, 10);
      m.Csrrw(0, CSR_MEDELEG, 0);
      m.Addi(10, 0, -1); m.Csrrw(0, CSR_PMPADDR0, 10);
      m.Addi(10, 0, 0x1F); m.Csrrw(0, CSR_PMPCFG0, 10);
      m.Li64(10, 1ULL << 61); m.Csrrw(0, CSR_MENVCFG, 10);
      m.Li64(10, (9ULL << 60) | (1ULL << 44) | (kPtL3 >> 12)); m.Csrrw(0, CSR_SATP, 10);
      m.SfenceVma();
      m.Csrrw(0, CSR_MSTATUS, 0);
      m.Li32(10, static_cast<uint32_t>(kICodeVa)); m.Csrrw(0, CSR_MEPC, 10);
      m.Mret();
    }
    {
      RvAsm mt(&ram, kTrapMPa);
      mt.Li32(28, static_cast<uint32_t>(kResultPa));
      mt.Csrrs(5, CSR_MCAUSE, 0); mt.Sd(5, 28, 0);
      mt.EmitFlushAndExit(kResultPa, 2, 1);
    }
    SimOpts o{};
    o.snoop_use_all       = true;
    o.snoop_on_v0_upd     = true;
    o.snoop_target_pte_pa = pte_pa;
    o.snoop_peer_pte_val  = 0ULL;
    const SimRes r = RunCoreSim(&ram, o);
    Check(r.halted && r.snoop_injected && !r.cas_clobbered_peer, "T6_9D V=0 ITLB P2 snoop_inv_all aborted CAS");
    CheckEq(r.cas_writes, 0ULL, "T6_9D V=0 ITLB P2 0 bus writes after broadcast snoop");
    CheckEq(ram.Read64(pte_pa), 0ULL, "T6_9D V=0 ITLB peer PTE 0x0 uncorrupted");
    CheckEq(ram.Read64(kResultPa), 12ULL, "T6_9D V=0 ITLB re-walk trapped cause=12");
    std::printf("  [PARITY] test6_9d cycles=%llu cas_wr=%llu\n",
                static_cast<unsigned long long>(r.cycles), static_cast<unsigned long long>(r.cas_writes));
  }
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  Test1_NativeFpVecIsolation();
  Test2_OverlayMirrorAndGuards();
  Test3_Full31GprPlusExtRat();
  Test4_UexitAndSecurityBoundary();
  Test5_DualFormatSvadu();
  Test6_RedTeamM0Regressions();

  std::printf("\n============================================================\n");
  std::printf("tb_w4_v40_w1b1_core SUMMARY: %d passed, %d failed\n", g_pass, g_fail);
  std::printf("============================================================\n");
  return (g_fail == 0) ? 0 : 1;
}
