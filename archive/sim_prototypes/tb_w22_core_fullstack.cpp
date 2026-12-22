// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w22_core_fullstack.cpp
// Wave 22 Phase 2 Live Core-Level Full-Stack End-to-End Verification on
// canonical `w4_chimera_mpu_top` (SKU=W4_STD_PROD, ENABLE_W22_CSRS=1,
// ENABLE_AUX6_RENAME=1, ENABLE_CHIMERA_VM_FETCH=1, ENABLE_PG16K=1):
//   T1: Hybrid 4KB HS <-> 16KB VS & 16KB HS <-> 4KB VS two-stage V=1 64-entry
//       TLB hit (0-PTE-read), hcfg_mmu (0x6C0) delegation & VS trap, plus
//       selective HFENCE.VVMA / HFENCE.GVMA invalidation
//   T2: Live Svadu (menvcfg.ADUE=1) hardware PTE A/D atomic writeback + L1D/L0
//       coherence vs ADUE=0 Svade load page fault (0 PTE writes)
//   T3: Live Smepmp (mseccfg 0x747 MML/MMWP/RLB) sticky-bit enforcement,
//       M-mode fail-closed/S-only deny, and PMP-in-TLB invalidation
//   T4: Live Zkr (seed 0x015 ES16 + RO trap + sseed gate) + in-core NIST-exact
//       Zvkng (FIPS-197 AES-128 enc/dec, SP 800-38D GCM, FIPS-180-4 SHA-256) +
//       live Zicfilp (LPAD pass & missing-LPAD cause=18/tval=2) & Zicfiss
//       (ssp 0x011, ssrdp, sspush, sspopchk pass & mismatch cause=18/tval=3,
//       and ssamoswap.d)
//   T5: Live S-mode Chimera context-switch CSRs (0x5C0..0x5C4) + ssys_intercept
//       cause=22 + mosaic_aux6_rename ALU flag write & 1-cycle branch-mispredict
//       rollback + ENABLE_CHIMERA_VM_FETCH=1 live Sv48 L1I+I-TLB guest fetch &
//       cross-page cause=12 return to 0-cycle native bypass
//   T6: Live Sv48 back-to-back uncached device MMIO sw->lwu & sd->ld WITHOUT
//       fence rw, rw (proving mosaic_core.sv ordinary_pool_drained deadlock fix)
// ============================================================================

#include <verilated.h>

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

#include "Vw4_chimera_mpu_top.h"
#include "os_packs_data.h"

double sc_time_stamp() { return 0.0; }

namespace {

// Physical memory map (canonical W4_STD_PROD addresses)
constexpr uint64_t kProgM       = 0x80000000ULL;
constexpr uint64_t kTrapM       = 0x80004000ULL;
constexpr uint64_t kToHost      = 0x80005000ULL;
constexpr uint64_t kTrapLog     = 0x80005100ULL; // [0]=cnt, [1+4*k]={mcause,mtval,mepc,priv_aux}
constexpr uint64_t kResBase     = 0x80005800ULL;
constexpr uint64_t kPtWinLo     = 0x80080000ULL; // Page-table observation window (inside 2 MiB PMA RAM!)
constexpr uint64_t kPtWinHi     = 0x801F0000ULL;
constexpr uint64_t kUartBasePa  = 0x00100000ULL; // MOSAIC_UART_BASE (is_device_addr == 1)
constexpr uint64_t kClintBasePa = 0x02000000ULL; // MOSAIC_CLINT_BASE (is_device_addr == 1)

// CSR addresses
constexpr uint32_t CSR_SSP            = 0x011;
constexpr uint32_t CSR_SEED           = 0x015;
constexpr uint32_t CSR_SSTATUS        = 0x100;
constexpr uint32_t CSR_STVEC          = 0x105;
constexpr uint32_t CSR_SENVCFG        = 0x10A;
constexpr uint32_t CSR_SEPC           = 0x141;
constexpr uint32_t CSR_SCAUSE         = 0x142;
constexpr uint32_t CSR_STVAL          = 0x143;
constexpr uint32_t CSR_SATP           = 0x180;
constexpr uint32_t CSR_VSATP          = 0x280;
constexpr uint32_t CSR_MSTATUS        = 0x300;
constexpr uint32_t CSR_MEDELEG        = 0x302;
constexpr uint32_t CSR_MTVEC          = 0x305;
constexpr uint32_t CSR_MENVCFG        = 0x30A;
constexpr uint32_t CSR_MSTATEEN0      = 0x30C;
constexpr uint32_t CSR_MEPC           = 0x341;
constexpr uint32_t CSR_MCAUSE         = 0x342;
constexpr uint32_t CSR_MTVAL          = 0x343;
constexpr uint32_t CSR_PMPCFG0        = 0x3A0;
constexpr uint32_t CSR_PMPADDR0       = 0x3B0;
constexpr uint32_t CSR_PMPADDR1       = 0x3B1;
constexpr uint32_t CSR_PMPADDR2       = 0x3B2;
constexpr uint32_t CSR_PMPADDR3       = 0x3B3;
constexpr uint32_t CSR_PMPADDR4       = 0x3B4;
constexpr uint32_t CSR_SCFG_CHIMERA   = 0x5C0;
constexpr uint32_t CSR_SAUX6          = 0x5C1;
constexpr uint32_t CSR_SLINMEM_BASE   = 0x5C2;
constexpr uint32_t CSR_SLINMEM_LIMIT  = 0x5C3;
constexpr uint32_t CSR_SSYS_INTERCEPT = 0x5C4;
constexpr uint32_t CSR_HSTATUS        = 0x600;
constexpr uint32_t CSR_HGATP          = 0x680;
constexpr uint32_t CSR_HCFG_MMU       = 0x6C0;
constexpr uint32_t CSR_MSECCFG        = 0x747;
constexpr uint32_t CSR_MCFG_MMU       = 0x7C2;

// PTE flags
constexpr uint64_t PTE_V       = 1ULL << 0;
constexpr uint64_t PTE_R       = 1ULL << 1;
constexpr uint64_t PTE_W       = 1ULL << 2;
constexpr uint64_t PTE_X       = 1ULL << 3;
constexpr uint64_t PTE_U       = 1ULL << 4;
constexpr uint64_t PTE_A       = 1ULL << 6;
constexpr uint64_t PTE_D       = 1ULL << 7;
constexpr uint64_t PTE_PBMT_IO = 2ULL << 61;

constexpr uint64_t MakePte(uint64_t pa, uint64_t flags) {
  return (((pa >> 12) & 0xFFFFFFFFFFFULL) << 10) | flags;
}

// RV64 instruction encoders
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
constexpr uint32_t EncVp(uint32_t f6, uint32_t vs2, uint32_t vs1, uint32_t vd) {
  return ((f6 & 0x3Fu) << 26) | (1u << 25) | ((vs2 & 0x1Fu) << 20) |
         ((vs1 & 0x1Fu) << 15) | (2u << 12) | ((vd & 0x1Fu) << 7) | 0x77u;
}

constexpr uint32_t Add(uint32_t rd, uint32_t rs1, uint32_t rs2)  { return EncR(0x00, rs2, rs1, 0, rd, 0x33); }
constexpr uint32_t Sub(uint32_t rd, uint32_t rs1, uint32_t rs2)  { return EncR(0x20, rs2, rs1, 0, rd, 0x33); }
constexpr uint32_t Or(uint32_t rd, uint32_t rs1, uint32_t rs2)   { return EncR(0x00, rs2, rs1, 6, rd, 0x33); }
constexpr uint32_t And(uint32_t rd, uint32_t rs1, uint32_t rs2)  { return EncR(0x00, rs2, rs1, 7, rd, 0x33); }
constexpr uint32_t Addi(uint32_t rd, uint32_t rs1, int32_t imm)  { return EncI(imm, rs1, 0, rd, 0x13); }
constexpr uint32_t Slli(uint32_t rd, uint32_t rs1, uint32_t sh)  { return EncI(static_cast<int32_t>(sh & 0x3Fu), rs1, 1, rd, 0x13); }
constexpr uint32_t Srli(uint32_t rd, uint32_t rs1, uint32_t sh)  { return EncI(static_cast<int32_t>(sh & 0x3Fu), rs1, 5, rd, 0x13); }
constexpr uint32_t Lui(uint32_t rd, uint32_t imm20)              { return EncU(imm20, rd, 0x37); }
constexpr uint32_t Lpad(uint32_t imm20)                          { return EncU(imm20, 0, 0x17); }
constexpr uint32_t Ld(uint32_t rd, uint32_t rs1, int32_t imm)    { return EncI(imm, rs1, 3, rd, 0x03); }
constexpr uint32_t Lwu(uint32_t rd, uint32_t rs1, int32_t imm)   { return EncI(imm, rs1, 6, rd, 0x03); }
constexpr uint32_t Sw(uint32_t rs2, uint32_t rs1, int32_t imm)   { return EncS(imm, rs2, rs1, 2, 0x23); }
constexpr uint32_t Sd(uint32_t rs2, uint32_t rs1, int32_t imm)   { return EncS(imm, rs2, rs1, 3, 0x23); }
constexpr uint32_t Beq(uint32_t rs1, uint32_t rs2, int32_t off)  { return EncB(off, rs2, rs1, 0); }
constexpr uint32_t Bne(uint32_t rs1, uint32_t rs2, int32_t off)  { return EncB(off, rs2, rs1, 1); }
constexpr uint32_t Jal(uint32_t rd, int32_t off)                 { return EncJ(off, rd); }
constexpr uint32_t Jalr(uint32_t rd, uint32_t rs1, int32_t imm)  { return EncI(imm, rs1, 0, rd, 0x67); }
constexpr uint32_t Csrrw(uint32_t rd, uint32_t csr, uint32_t rs1){ return EncI(static_cast<int32_t>(csr), rs1, 1, rd, 0x73); }
constexpr uint32_t Csrrs(uint32_t rd, uint32_t csr, uint32_t rs1){ return EncI(static_cast<int32_t>(csr), rs1, 2, rd, 0x73); }
constexpr uint32_t Csrrc(uint32_t rd, uint32_t csr, uint32_t rs1){ return EncI(static_cast<int32_t>(csr), rs1, 3, rd, 0x73); }
constexpr uint32_t SfenceVma(uint32_t rs1 = 0, uint32_t rs2 = 0) { return EncR(0x09, rs2, rs1, 0, 0, 0x73); }
constexpr uint32_t HfenceVvma(uint32_t rs1 = 0, uint32_t rs2 = 0){ return EncR(0x11, rs2, rs1, 0, 0, 0x73); }
constexpr uint32_t HfenceGvma(uint32_t rs1 = 0, uint32_t rs2 = 0){ return EncR(0x31, rs2, rs1, 0, 0, 0x73); }
constexpr uint32_t Sspush(uint32_t rs2)                          { return EncR(0x67, rs2, 0, 4, 0, 0x73); }
constexpr uint32_t Sspopchk(uint32_t rs1)                        { return EncI(0xCDC, rs1, 4, 0, 0x73); }
constexpr uint32_t Ssrdp(uint32_t rd)                            { return EncI(0xCDC, 0, 4, rd, 0x73); }
constexpr uint32_t SsamoswapD(uint32_t rd, uint32_t rs2, uint32_t rs1) { return EncR(0x24, rs2, rs1, 3, rd, 0x2F); }

// RVV + Zvkng encoders
constexpr uint32_t Vsetivli(uint32_t rd, uint32_t uimm5, uint32_t vtypei10) {
  return (0x3u << 30) | ((vtypei10 & 0x3FFu) << 20) | ((uimm5 & 0x1Fu) << 15) | (0x7u << 12) | (rd << 7) | 0x57u;
}
constexpr uint32_t Vle32(uint32_t vd, uint32_t rs1)  { return 0x02000000u | (rs1 << 15) | (6u << 12) | (vd << 7) | 0x07u; }
constexpr uint32_t Vse32(uint32_t vs3, uint32_t rs1) { return 0x02000000u | (rs1 << 15) | (6u << 12) | (vs3 << 7) | 0x27u; }
constexpr uint32_t VaddVv(uint32_t vd, uint32_t vs2, uint32_t vs1) { return 0x02000000u | (vs2 << 20) | (vs1 << 15) | (vd << 7) | 0x57u; }
constexpr uint32_t VaesdmVs(uint32_t vd, uint32_t vs2) { return EncVp(0x29, vs2, 0, vd); }
constexpr uint32_t VaesdfVs(uint32_t vd, uint32_t vs2) { return EncVp(0x29, vs2, 1, vd); }
constexpr uint32_t VaesemVs(uint32_t vd, uint32_t vs2) { return EncVp(0x29, vs2, 2, vd); }
constexpr uint32_t VaesefVs(uint32_t vd, uint32_t vs2) { return EncVp(0x29, vs2, 3, vd); }
constexpr uint32_t VaeszVs(uint32_t vd, uint32_t vs2)  { return EncVp(0x29, vs2, 7, vd); }
constexpr uint32_t Vaeskf1Vi(uint32_t vd, uint32_t vs2, uint32_t r) { return EncVp(0x22, vs2, r & 31u, vd); }
constexpr uint32_t VgmulVv(uint32_t vd, uint32_t vs2)  { return EncVp(0x28, vs2, 17, vd); }
constexpr uint32_t VghshVv(uint32_t vd, uint32_t vs2, uint32_t vs1) { return EncVp(0x2C, vs2, vs1, vd); }
constexpr uint32_t Vsha2msVv(uint32_t vd, uint32_t vs2, uint32_t vs1) { return EncVp(0x2D, vs2, vs1, vd); }
constexpr uint32_t Vsha2chVv(uint32_t vd, uint32_t vs2, uint32_t vs1) { return EncVp(0x2E, vs2, vs1, vd); }
constexpr uint32_t Vsha2clVv(uint32_t vd, uint32_t vs2, uint32_t vs1) { return EncVp(0x2F, vs2, vs1, vd); }

constexpr uint32_t Ecall()  { return 0x00000073u; }
constexpr uint32_t Mret()   { return 0x30200073u; }
constexpr uint32_t Sret()   { return 0x10200073u; }
constexpr uint32_t Fence()  { return 0x0FF0000Fu; }
constexpr uint32_t FenceI() { return 0x0000100Fu; }
constexpr uint32_t CboFlush(uint32_t rs1) { return EncI(0x002, rs1, 2, 0, 0x0F); }
constexpr uint32_t Nop()    { return Addi(0, 0, 0); }

class SparseBusMem {
 public:
  void Clear() {
    words_.clear();
    dev_regs_.clear();
    tohost_       = 0;
    pt_reads_     = 0;
    pt_writes_    = 0;
    dev_reads_    = 0;
    dev_writes_   = 0;
    imem_reads_   = 0;
  }

  static bool IsDevPa(uint64_t addr) {
    return ((addr >= kUartBasePa && addr < kUartBasePa + 0x1000ULL) ||
            (addr >= kClintBasePa && addr < kClintBasePa + 0x10000ULL));
  }

  void Write64(uint64_t addr, uint64_t val, uint8_t strb = 0xFFu, bool from_cpu = false) {
    const uint64_t base = addr & ~7ULL;
    auto& map = IsDevPa(base) ? dev_regs_ : words_;
    uint64_t cur = 0;
    auto it = map.find(base);
    if (it != map.end()) cur = it->second;
    for (int b = 0; b < 8; ++b) {
      if ((strb >> b) & 1u) {
        const uint64_t m = 0xFFULL << (8 * b);
        cur = (cur & ~m) | (((val >> (8 * b)) & 0xFFULL) << (8 * b));
      }
    }
    map[base] = cur;
    if (from_cpu) {
      if (IsDevPa(base)) dev_writes_++;
      if (base >= kPtWinLo && base < kPtWinHi) pt_writes_++;
    }
    if (base == kToHost && (strb & 1u) && (val != 0)) {
      tohost_ = val;
    }
  }

  void Write32(uint64_t addr, uint32_t val) {
    const uint64_t shift = (addr & 4ULL) ? 32ULL : 0ULL;
    const uint8_t  strb  = (addr & 4ULL) ? 0xF0u : 0x0Fu;
    Write64(addr & ~7ULL, static_cast<uint64_t>(val) << shift, strb, false);
  }

  uint64_t Read64(uint64_t addr, bool from_cpu = false, bool is_imem = false) {
    const uint64_t base = addr & ~7ULL;
    if (from_cpu) {
      if (is_imem) imem_reads_++;
      if (IsDevPa(base)) dev_reads_++;
      if (base >= kPtWinLo && base < kPtWinHi) pt_reads_++;
    }
    const auto& map = IsDevPa(base) ? dev_regs_ : words_;
    auto it = map.find(base);
    return (it == map.end()) ? 0ULL : it->second;
  }

  uint64_t Peek64(uint64_t addr) const {
    const uint64_t base = addr & ~7ULL;
    const auto& map = IsDevPa(base) ? dev_regs_ : words_;
    auto it = map.find(base);
    return (it == map.end()) ? 0ULL : it->second;
  }

  uint64_t tohost() const     { return tohost_; }
  uint64_t pt_reads() const   { return pt_reads_; }
  uint64_t pt_writes() const  { return pt_writes_; }
  uint64_t dev_reads() const  { return dev_reads_; }
  uint64_t dev_writes() const { return dev_writes_; }
  uint64_t imem_reads() const { return imem_reads_; }
  void ResetCounters() { pt_reads_ = pt_writes_ = dev_reads_ = dev_writes_ = imem_reads_ = 0; }

 private:
  std::unordered_map<uint64_t, uint64_t> words_;
  std::unordered_map<uint64_t, uint64_t> dev_regs_;
  uint64_t tohost_     = 0;
  uint64_t pt_reads_   = 0;
  uint64_t pt_writes_  = 0;
  uint64_t dev_reads_  = 0;
  uint64_t dev_writes_ = 0;
  uint64_t imem_reads_ = 0;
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
    // Flush kTrapLog..kResBase+0x300 (40 cache lines x 64B) so backing RAM sees all dirty L1D lines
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

// Configure catch-all PMP entry 0 (NAPOT full 56-bit PA space, R|W|X) required before entering S/HS/VS/U
void EmitPmpAllowAll(Asm& a) {
  a.Li(10, 0x003FFFFFFFFFFFFFULL);
  a.W(Csrrw(0, CSR_PMPADDR0, 10));
  a.Li32(10, 0x1Fu); // NAPOT | R | W | X
  a.W(Csrrw(0, CSR_PMPCFG0, 10));
}

// Standard M-mode trap handler at kTrapM:
//   - x27: return PC in M-mode when returning from S/U/VS ecall or when x26 != 0
//   - x26: if != 0, ANY non-ecall trap logs {mcause, mtval, mepc} AND returns to M-mode at x27
//          (clears x26 = 0 so subsequent traps resume normally)
//   - If mcause == 8 (U-ecall), 9 (HS-ecall), or 10 (VS-ecall): returns to M-mode at x27.
//   - Otherwise: appends {mcause, mtval, mepc} at kTrapLog, advances mepc+4 (or returns to x27
//     if x26 != 0), MRET.
void EmitTrapHandler(SparseBusMem* ram) {
  Asm a{ram, kTrapM};
  a.W(Csrrs(29, CSR_MCAUSE, 0));
  a.W(Addi(30, 0, 8));
  const uint64_t br_u  = a.pc; a.W(Nop());
  a.W(Addi(30, 0, 9));
  const uint64_t br_s  = a.pc; a.W(Nop());
  a.W(Addi(30, 0, 10));
  const uint64_t br_vs = a.pc; a.W(Nop());
  const uint64_t br_log = a.pc; a.W(Nop());

  const uint64_t lbl_ret_m = a.pc;
  a.W(Csrrw(0, CSR_MEPC, 27));
  a.Li32(30, 0x1800);
  a.W(Csrrs(0, CSR_MSTATUS, 30)); // MPP = M (MRET forces V=0)
  a.W(Mret());

  const uint64_t lbl_log = a.pc;
  ram->Write32(br_u,   Beq(29, 30, static_cast<int32_t>(lbl_ret_m - br_u)));   // patched below!
  // Fix branch targets cleanly:
  ram->Write32(br_u,   Beq(29, 30, static_cast<int32_t>(lbl_ret_m - br_u)));
  ram->Write32(br_s,   Beq(29, 30, static_cast<int32_t>(lbl_ret_m - br_s)));
  ram->Write32(br_vs,  Beq(29, 30, static_cast<int32_t>(lbl_ret_m - br_vs)));
  ram->Write32(br_log, Jal(0,      static_cast<int32_t>(lbl_log   - br_log)));

  a.Li(28, kTrapLog);
  a.W(Ld(30, 28, 0));        // idx
  a.W(Addi(31, 0, 31));
  a.W(And(31, 30, 31));      // clamp slot to [0..31] so kTrapLog never overflows into kResBase
  a.W(Slli(31, 31, 5));      // slot * 32
  a.W(Add(31, 28, 31));
  a.W(Sd(29, 31, 8));        // [8]  = mcause
  a.W(Csrrs(29, CSR_MTVAL, 0));
  a.W(Sd(29, 31, 16));       // [16] = mtval
  a.W(Csrrs(29, CSR_MEPC, 0));
  a.W(Sd(29, 31, 24));       // [24] = mepc
  a.W(Addi(30, 30, 1));
  a.W(Sd(30, 28, 0));        // cnt++
  a.W(CboFlush(28));
  a.W(CboFlush(31));

  // If x26 != 0, clear x26 and return to M-mode at x27
  const uint64_t br_resume = a.pc; a.W(Nop());
  a.W(Addi(26, 0, 0));
  a.W(Jal(0, static_cast<int32_t>(lbl_ret_m - a.pc)));

  const uint64_t lbl_resume = a.pc;
  ram->Write32(br_resume, Beq(26, 0, static_cast<int32_t>(lbl_resume - br_resume)));
  a.W(Addi(29, 29, 4));
  a.W(Csrrw(0, CSR_MEPC, 29));
  a.W(Mret());
}

// Page table helpers
void MapSv39_4k(SparseBusMem* ram, uint64_t root_pa, uint64_t l1_pa, uint64_t l0_pa,
                uint64_t va, uint64_t pa, uint64_t flags, bool gstage = false) {
  const uint64_t vpn2 = gstage ? ((va >> 30) & 0x7FFULL) : ((va >> 30) & 0x1FFULL);
  const uint64_t vpn1 = (va >> 21) & 0x1FFULL;
  const uint64_t vpn0 = (va >> 12) & 0x1FFULL;
  ram->Write64(root_pa + vpn2 * 8ULL, MakePte(l1_pa, PTE_V));
  ram->Write64(l1_pa   + vpn1 * 8ULL, MakePte(l0_pa, PTE_V));
  ram->Write64(l0_pa   + vpn0 * 8ULL, MakePte(pa, flags));
}

void MapSv39_16k(SparseBusMem* ram, uint64_t root_pa, uint64_t l1_pa, uint64_t l0_pa,
                 uint64_t va, uint64_t pa, uint64_t flags, bool gstage = false) {
  const uint64_t vpn2  = gstage ? ((va >> 36) & 0x1FULL) : ((va >> 36) & 0x7ULL);
  const uint64_t vpn1  = (va >> 25) & 0x7FFULL;
  const uint64_t vpn0  = (va >> 14) & 0x7FFULL;
  const uint64_t rbase = root_pa & ~0x3FFFULL;
  const uint64_t l1b   = l1_pa   & ~0x3FFFULL;
  const uint64_t l0b   = l0_pa   & ~0x3FFFULL;
  ram->Write64(rbase + vpn2 * 8ULL, MakePte(l1b, PTE_V));
  ram->Write64(l1b   + vpn1 * 8ULL, MakePte(l0b, PTE_V));
  ram->Write64(l0b   + vpn0 * 8ULL, MakePte(pa, flags));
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

void MapSv48_16k(SparseBusMem* ram, uint64_t l3_pa, uint64_t l2_pa, uint64_t l1_pa, uint64_t l0_pa,
                 uint64_t va, uint64_t pa, uint64_t flags) {
  const uint64_t vpn3 = (va >> 47) & 0x1ULL;
  const uint64_t vpn2 = (va >> 36) & 0x7FFULL;
  const uint64_t vpn1 = (va >> 25) & 0x7FFULL;
  const uint64_t vpn0 = (va >> 14) & 0x7FFULL;
  ram->Write64((l3_pa & ~0x3FFFULL) + vpn3 * 8ULL, MakePte(l2_pa & ~0x3FFFULL, PTE_V));
  ram->Write64((l2_pa & ~0x3FFFULL) + vpn2 * 8ULL, MakePte(l1_pa & ~0x3FFFULL, PTE_V));
  ram->Write64((l1_pa & ~0x3FFFULL) + vpn1 * 8ULL, MakePte(l0_pa & ~0x3FFFULL, PTE_V));
  ram->Write64((l0_pa & ~0x3FFFULL) + vpn0 * 8ULL, MakePte(pa & ~0x3FFFULL, flags));
}

struct RunOpts {
  bool cache_en        = true;
  bool bpu_en          = true;
  bool fast_fetch_en   = true;
  bool load_dbt_pack   = false;
  uint64_t max_cycles  = 80000;
};

struct RunResult {
  bool halted_ok       = false;
  uint64_t cycles      = 0;
  uint64_t commits     = 0;
  uint64_t tohost      = 0;
  uint64_t pt_reads    = 0;
  uint64_t pt_writes   = 0;
  uint64_t dev_reads   = 0;
  uint64_t dev_writes  = 0;
};

class CoreHarness {
 public:
  CoreHarness() : dut_(std::make_unique<Vw4_chimera_mpu_top>()) {}

  void Reset(const RunOpts& opt) {
    dut_->clk_i                 = 0;
    dut_->rst_ni                = 0;
    dut_->cache_en_i            = opt.cache_en ? 1 : 0;
    dut_->fab_dyn_i             = 1;
    dut_->fab_sched_mode_i      = 0;
    dut_->fe_bpu_en_i           = opt.bpu_en ? 1 : 0;
    dut_->fe_fast_fetch_en_i    = opt.fast_fetch_en ? 1 : 0;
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
  }

  // Load R01 compiled DBT pack into in-core mosaic_chimera_v25_fe via cfg/xcmd ports
  void LoadDbtPack() {
    auto PulseCfg = [&](uint8_t op, uint16_t idx, uint8_t sw, uint64_t data) {
      dut_->chimera_cfg_valid_i   = 1;
      dut_->chimera_cfg_op_i      = op;
      dut_->chimera_cfg_idx_i     = idx;
      dut_->chimera_cfg_subword_i = sw;
      dut_->chimera_cfg_data_i    = data;
      RawTick();
      dut_->chimera_cfg_valid_i   = 0;
    };
    auto PulseXcmd = [&](uint8_t op, uint64_t arg = 0) {
      dut_->chimera_xcmd_valid_i = 1;
      dut_->chimera_xcmd_op_i    = op;
      dut_->chimera_xcmd_arg_i   = arg;
      RawTick();
      dut_->chimera_xcmd_valid_i = 0;
    };

    PulseXcmd(1, 0); // XCMD_STAGE
    PulseCfg(3, 0, 0, os_packs_data::dbt_pack::kManifestSw0);
    PulseCfg(3, 0, 1, os_packs_data::dbt_pack::kManifestSw1);
    PulseCfg(3, 0, 2, os_packs_data::dbt_pack::kManifestSw2);
    PulseCfg(3, 0, 3, os_packs_data::dbt_pack::kManifestSw3);
    PulseCfg(5, 0, 0, os_packs_data::dbt_pack::kLutCtrlWord);
    for (const auto& e : os_packs_data::dbt_pack::GetLutEntries()) {
      PulseCfg(4, e.idx, 0, e.sw0);
      PulseCfg(4, e.idx, 1, e.sw1);
      PulseCfg(4, e.idx, 2, e.sw2);
    }
    const auto& pvm = os_packs_data::dbt_pack::GetParseVmProg();
    for (size_t i = 0; i < pvm.size(); ++i) {
      PulseCfg(1, static_cast<uint16_t>(i), 0, pvm[i]);
    }
    for (const auto& t : os_packs_data::dbt_pack::GetTplEntries()) {
      PulseCfg(2, t.idx, 0, t.word);
    }
    PulseXcmd(2, 0); // XCMD_VALIDATE
    PulseXcmd(3, 0); // XCMD_ACTIVATE
    for (int i = 0; i < 6; ++i) RawTick();
    PulseXcmd(4, 0); // XCMD_ENTER
    for (int i = 0; i < 4; ++i) RawTick();
  }

  RunResult Run(SparseBusMem* ram, const RunOpts& opt) {
    ram->ResetCounters();
    Reset(opt);

    bool     imem_pend  = false;
    uint64_t imem_rdata = 0;
    uint8_t  imem_id    = 0;
    uint8_t  imem_len   = 4;
    uint16_t imem_epoch = 0;

    bool     dmem_pend  = false;
    uint64_t dmem_rdata = 0;

    // Optional pack load right after reset release (before first instruction retires!)
    if (opt.load_dbt_pack) {
      dut_->imem_req_ready_i = 0;
      dut_->dmem_req_ready_i = 0;
      LoadDbtPack();
    }

    RunResult res;
    int drain = 0;
    for (uint64_t cyc = 0; cyc < opt.max_cycles; ++cyc) {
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

      dut_->clk_i = 0;
      dut_->eval();

      if (!in_rst) {
        if (imem_pend && dut_->imem_rsp_valid_i && dut_->imem_rsp_ready_o) {
          imem_pend = false;
        }
        if (!imem_pend && dut_->imem_req_valid_o && dut_->imem_req_ready_i) {
          const uint64_t a = dut_->imem_req_addr_o;
          if (dut_->imem_req_size_o >= 3u) {
            imem_rdata = ram->Read64(a, true, true);
            imem_len   = 4;
          } else {
            const uint64_t w64 = ram->Read64(a & ~7ULL, true, true);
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
          const uint64_t a = dut_->dmem_req_addr_o;
          if (dut_->dmem_req_we_o) {
            ram->Write64(a, dut_->dmem_req_wdata_o, dut_->dmem_req_wstrb_o, true);
            dmem_rdata = 0;
          } else {
            dmem_rdata = ram->Read64(a, true, false);
          }
          dmem_pend = true;
        }
      }

      dut_->clk_i = 1;
      dut_->eval();
      dut_->clk_i = 0;
      dut_->eval();

      if (ram->tohost() != 0 && ++drain >= 8) {
        res.halted_ok  = true;
        res.cycles     = cyc + 1;
        res.commits    = dut_->commit_ctr_o;
        res.tohost     = ram->tohost();
        res.pt_reads   = ram->pt_reads();
        res.pt_writes  = ram->pt_writes();
        res.dev_reads  = ram->dev_reads();
        res.dev_writes = ram->dev_writes();
        return res;
      }
    }

    std::fprintf(stderr,
                 "  [TIMEOUT] cyc=%llu arch_pc=0x%llx priv=%u commits=%u busy=%u traps=%llu last_cause=%llu last_tval=0x%llx\n",
                 (unsigned long long)opt.max_cycles,
                 (unsigned long long)dut_->arch_pc_o,
                 static_cast<unsigned>(dut_->priv_mode_o),
                 dut_->commit_ctr_o, dut_->inflight_busy_o,
                 (unsigned long long)ram->Peek64(kTrapLog),
                 (unsigned long long)ram->Peek64(kTrapLog + 8),
                 (unsigned long long)ram->Peek64(kTrapLog + 16));
    res.halted_ok  = false;
    res.cycles     = opt.max_cycles;
    res.commits    = dut_->commit_ctr_o;
    res.tohost     = ram->tohost();
    res.pt_reads   = ram->pt_reads();
    res.pt_writes  = ram->pt_writes();
    res.dev_reads  = ram->dev_reads();
    res.dev_writes = ram->dev_writes();
    return res;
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

// Helper: emit code that enters S-mode (V=0, MPP=1) at target_pc, returning to ret_m_pc on ecall
void EmitEnterS(Asm& a, uint64_t s_entry, uint64_t ret_m_pc) {
  a.Li(27, ret_m_pc);
  a.Li(10, s_entry);
  a.W(Csrrw(0, CSR_MEPC, 10));
  // Clear MPP (bits 12:11) and MPV (bit 39), set MPP=1 (0x800)
  a.Li(10, (3ULL << 11) | (1ULL << 39));
  a.W(Csrrc(0, CSR_MSTATUS, 10));
  a.Li32(10, 0x0800);
  a.W(Csrrs(0, CSR_MSTATUS, 10));
  a.W(Mret());
}

// Helper: emit code in HS-mode that enters VS-mode (V=1, SPV=1, SPP=1) at vs_entry
void EmitEnterVSFromHS(Asm& a, uint64_t vs_entry) {
  a.Li(10, vs_entry);
  a.W(Csrrw(0, CSR_SEPC, 10));
  a.Li32(10, 1u << 7);  // hstatus.SPV = 1
  a.W(Csrrs(0, CSR_HSTATUS, 10));
  a.Li32(10, 1u << 8);  // sstatus.SPP = 1 (VS-mode)
  a.W(Csrrs(0, CSR_SSTATUS, 10));
  a.W(Sret());
}

// ============================================================================
// T1: Hybrid 4KB/16KB Virtualization + 64-Entry V=1 TLB Hit + HFENCE.VVMA/GVMA
// ============================================================================
void TestT1_HybridVirtTlbHfence(CoreHarness& h) {
  std::printf("=== T1: Hybrid 4KB/16KB Virtualization, V=1 TLB Hit, hcfg_mmu, HFENCE ===\n");
  SparseBusMem ram;
  EmitTrapHandler(&ram);

  // Physical backing pages (strictly inside 2 MiB W4_STD_PROD PMA RAM: 0x8000_0000..0x801F_FFFF!)
  const uint64_t kVsCodePa  = 0x80020000ULL;
  const uint64_t kDataPaA   = 0x80030000ULL;
  const uint64_t kDataPaB   = 0x80040000ULL;
  const uint64_t kDataPaC   = 0x80050000ULL;
  const uint64_t kDataPaD   = 0x80060000ULL; // For T1b (16KB G <-> 4KB VS)

  const uint64_t kGvaCode   = 0x0000000000010000ULL; // 64KB aligned (both 4KB & 16KB aligned!)
  const uint64_t kGvaData   = 0x0000000000040000ULL;
  const uint64_t kGpaCode   = 0x0000000080020000ULL;
  const uint64_t kGpaDataA  = 0x0000000080030000ULL;
  const uint64_t kGpaDataB  = 0x0000000080040000ULL;

  // Page tables inside kPtWinLo..kPtWinHi (16KB aligned!)
  // T1a: VS = 16KB Sv39, G = 4KB Sv39x4 (VMID=1)
  const uint64_t kVs16Root  = 0x80100000ULL;
  const uint64_t kVs16L1    = 0x80104000ULL;
  const uint64_t kVs16L0    = 0x80108000ULL;
  const uint64_t kG4Root    = 0x80110000ULL;
  const uint64_t kG4L1      = 0x80114000ULL;
  const uint64_t kG4L0      = 0x80118000ULL;

  // T1b: VS = 4KB Sv39, G = 16KB Sv39x4 (VMID=2)
  const uint64_t kVs4Root   = 0x80120000ULL;
  const uint64_t kVs4L1     = 0x80124000ULL;
  const uint64_t kVs4L0     = 0x80128000ULL;
  const uint64_t kG16Root   = 0x80130000ULL;
  const uint64_t kG16L1     = 0x80134000ULL;
  const uint64_t kG16L0     = 0x80138000ULL;

  ram.Write64(kDataPaA, 0x1122334455667788ULL);
  ram.Write64(kDataPaB, 0xAABBCCDDEEFF0011ULL);
  ram.Write64(kDataPaC, 0xDEADBEEFCAFE1234ULL);
  ram.Write64(kDataPaD, 0x5566778899AABBCCULL);

  // T1a page tables:
  // Map VS tables (identity GPA==HPA inside G-stage 4KB table!)
  const uint64_t kGF_RW  = PTE_V | PTE_R | PTE_W | PTE_U | PTE_A | PTE_D;
  const uint64_t kGF_RWX = PTE_V | PTE_R | PTE_W | PTE_X | PTE_U | PTE_A | PTE_D;
  const uint64_t kVF_RW  = PTE_V | PTE_R | PTE_W | PTE_A | PTE_D;
  const uint64_t kVF_RWX = PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D;

  // Map VS16 page table pages (each 16KB = 4x 4KB pages in G-stage)
  for (uint64_t p : {kVs16Root, kVs16L1, kVs16L0}) {
    for (uint64_t off = 0; off < 0x4000ULL; off += 0x1000ULL) {
      MapSv39_4k(&ram, kG4Root, kG4L1, kG4L0, p + off, p + off, kGF_RW, true);
    }
  }
  MapSv39_4k(&ram, kG4Root, kG4L1, kG4L0, kGpaCode,  kVsCodePa, kGF_RWX, true);
  MapSv39_4k(&ram, kG4Root, kG4L1, kG4L0, kGpaDataA, kDataPaA,  kGF_RW,  true);
  MapSv39_4k(&ram, kG4Root, kG4L1, kG4L0, kGpaDataB, kDataPaB,  kGF_RW,  true);

  MapSv39_16k(&ram, kVs16Root, kVs16L1, kVs16L0, kGvaCode, kGpaCode,  kVF_RWX, false);
  MapSv39_16k(&ram, kVs16Root, kVs16L1, kVs16L0, kGvaData, kGpaDataA, kVF_RW,  false);

  // T1b page tables: G-stage 16KB maps VS4 tables + code + dataD; VS4 4KB maps GVA->GPA
  for (uint64_t p : {kVs4Root, kVs4L1, kVs4L0}) {
    MapSv39_16k(&ram, kG16Root, kG16L1, kG16L0, p, p, kGF_RW, true);
  }
  MapSv39_16k(&ram, kG16Root, kG16L1, kG16L0, kGpaCode,  kVsCodePa, kGF_RWX, true);
  MapSv39_16k(&ram, kG16Root, kG16L1, kG16L0, kGpaDataA, kDataPaD,  kGF_RW,  true);

  MapSv39_4k(&ram, kVs4Root, kVs4L1, kVs4L0, kGvaCode, kGpaCode,  kVF_RWX, false);
  MapSv39_4k(&ram, kVs4Root, kVs4L1, kVs4L0, kGvaData, kGpaDataA, kVF_RW,  false);

  // VS-mode guest code at kVsCodePa (executed at GVA kGvaCode):
  //   Loads [kGvaData] twice into x11 & x12, then if x15 != 0 tries csrr x13, hcfg_mmu (expects cause=22!),
  //   then executes ecall (cause=10) to return to M-mode!
  {
    Asm v{&ram, kVsCodePa};
    v.Li(10, kGvaData);
    v.W(Ld(11, 10, 0));       // 1st load (walk or TLB hit)
    v.W(Ld(12, 10, 0));       // 2nd load (V=1 TLB hit!)
    const uint64_t br_skip = v.pc; v.W(Nop());
    v.W(Csrrs(13, CSR_HCFG_MMU, 0)); // Should trap cause=22 from VS-mode!
    const uint64_t lbl_done = v.pc;
    ram.Write32(br_skip, Beq(15, 0, static_cast<int32_t>(lbl_done - br_skip)));
    v.W(Ecall());
  }

  // HS-mode helper routines at 0x8000_1000..0x8000_13FF (zero overlap with M-mode phases 0x8000_0000..0x8000_07FF!)
  const uint64_t kHsT1aEnter   = 0x80001000ULL;
  const uint64_t kHsT1aVvma    = 0x80001100ULL;
  const uint64_t kHsT1aGvma    = 0x80001200ULL;
  const uint64_t kHsT1bEnter   = 0x80001300ULL;

  // HS T1a Enter: writes hcfg_mmu = 0x1 (vs_pg16k=1, g_pg16k=0), reads back into x14, enters VS!
  {
    Asm hs{&ram, kHsT1aEnter};
    hs.Li32(10, 0x1);
    hs.W(Csrrw(0, CSR_HCFG_MMU, 10));
    hs.W(Csrrs(14, CSR_HCFG_MMU, 0)); // verify delegated readback == 1
    hs.Li(10, (8ULL << 60) | (1ULL << 44) | (kG4Root >> 12)); // Sv39x4 VMID=1
    hs.W(Csrrw(0, CSR_HGATP, 10));
    hs.Li(10, (8ULL << 60) | (kVs16Root >> 12));              // Sv39 VS 16KB
    hs.W(Csrrw(0, CSR_VSATP, 10));
    EmitEnterVSFromHS(hs, kGvaCode);
  }
  // HS T1a HFENCE.VVMA(rs1=kGvaData, rs2=0) then re-enter VS!
  {
    Asm hs{&ram, kHsT1aVvma};
    hs.Li(10, kGvaData);
    hs.W(HfenceVvma(10, 0));
    EmitEnterVSFromHS(hs, kGvaCode);
  }
  // HS T1a HFENCE.GVMA(rs1=kGpaDataB>>2, rs2=VMID=1) then re-enter VS!
  {
    Asm hs{&ram, kHsT1aGvma};
    hs.Li(10, kGpaDataB >> 2);
    hs.Li32(11, 1);
    hs.W(HfenceGvma(10, 11));
    EmitEnterVSFromHS(hs, kGvaCode);
  }
  // HS T1b Enter: writes hcfg_mmu = 0x2 (vs_pg16k=0, g_pg16k=1), sets VMID=2 + Sv39 VS 4KB, enters VS!
  {
    Asm hs{&ram, kHsT1bEnter};
    hs.Li32(10, 0x2);
    hs.W(Csrrw(0, CSR_HCFG_MMU, 10));
    hs.W(Csrrs(14, CSR_HCFG_MMU, 0));
    hs.Li(10, (8ULL << 60) | (2ULL << 44) | (kG16Root >> 12)); // Sv39x4 VMID=2 16KB G-stage
    hs.W(Csrrw(0, CSR_HGATP, 10));
    hs.Li(10, (8ULL << 60) | (kVs4Root >> 12));                // Sv39 VS 4KB
    hs.W(Csrrw(0, CSR_VSATP, 10));
    EmitEnterVSFromHS(hs, kGvaCode);
  }

  // M-mode main driver at kProgM
  Asm m{&ram, kProgM};
  m.Li(10, kTrapM);
  m.W(Csrrw(0, CSR_MTVEC, 10));
  m.W(Csrrw(0, CSR_MEDELEG, 0));
  EmitPmpAllowAll(m);
  m.W(Addi(26, 0, 0));
  m.Li(20, kResBase);
  m.Li32(10, 0x18); // split=1, deleg=1, hs=0
  m.W(Csrrw(0, CSR_MCFG_MMU, 10));
  m.Li32(15, 1);    // VS probes hcfg_mmu -> trap cause=22
  EmitEnterS(m, kHsT1aEnter, 0x80000200ULL);

  // Phase 2 at 0x80000200: Save T1a first results, remap VS leaf PTE to kGpaDataB WITHOUT HFENCE,
  // re-enter VS (x15=0) to prove V=1 TLB hit still returns stale kDataPaA!
  {
    Asm m2{&ram, 0x80000200ULL};
    m2.W(Sd(14, 20, 0));   // [0]  = hcfg_mmu readback (expect 1)
    m2.W(Sd(11, 20, 8));   // [8]  = T1a 1st ld (expect kDataPaA)
    m2.W(Sd(12, 20, 16));  // [16] = T1a 2nd ld (expect kDataPaA)
    // Remap VS16 leaf for kGvaData -> kGpaDataB in RAM (NO HFENCE yet!) + cbo.flush to RAM
    const uint64_t vs16_leaf_pa = kVs16L0 + ((kGvaData >> 14) & 0x7FFULL) * 8ULL;
    m2.Li(10, vs16_leaf_pa);
    m2.Li(11, MakePte(kGpaDataB, kVF_RW));
    m2.W(Sd(11, 10, 0));
    m2.W(CboFlush(10));
    m2.W(Fence());
    m2.Li32(15, 0);
    // Re-enter VS directly via MRET with MPP=S, MPV=1 (no HFENCE!)
    m2.Li(27, 0x80000300ULL);
    m2.Li(10, kGvaCode);
    m2.W(Csrrw(0, CSR_MEPC, 10));
    m2.Li(10, (3ULL << 11) | (1ULL << 39));
    m2.W(Csrrc(0, CSR_MSTATUS, 10));
    m2.Li(10, (1ULL << 11) | (1ULL << 39)); // MPP=S, MPV=1 -> V=1 VS-mode!
    m2.W(Csrrs(0, CSR_MSTATUS, 10));
    m2.W(Mret());
  }

  // Phase 3 at 0x80000300: Save stale V=1 TLB hit result, run HS HFENCE.VVMA -> re-enter VS!
  {
    Asm m3{&ram, 0x80000300ULL};
    m3.W(Sd(11, 20, 24));  // [24] = stale V=1 TLB hit (MUST still be kDataPaA!)
    EmitEnterS(m3, kHsT1aVvma, 0x80000400ULL);
  }

  // Phase 4 at 0x80000400: Save post-HFENCE.VVMA result (kDataPaB), remap G-stage kGpaDataB -> kDataPaC,
  // run HS HFENCE.GVMA -> re-enter VS!
  {
    Asm m4{&ram, 0x80000400ULL};
    m4.W(Sd(11, 20, 32));  // [32] = post-HFENCE.VVMA (MUST be kDataPaB!)
    const uint64_t g4_leaf_pa = kG4L0 + ((kGpaDataB >> 12) & 0x1FFULL) * 8ULL;
    m4.Li(10, g4_leaf_pa);
    m4.Li(11, MakePte(kDataPaC, kGF_RW));
    m4.W(Sd(11, 10, 0));
    m4.W(CboFlush(10));
    m4.W(Fence());
    EmitEnterS(m4, kHsT1aGvma, 0x80000500ULL);
  }

  // Phase 5 at 0x80000500: Save post-HFENCE.GVMA result (kDataPaC), switch mcfg_mmu to 0x19
  // (hs_pg16k=1, split=1, deleg=1), enter HS T1b (16KB G <-> 4KB VS, VMID=2)!
  {
    Asm m5{&ram, 0x80000500ULL};
    m5.W(Sd(11, 20, 40));  // [40] = post-HFENCE.GVMA (MUST be kDataPaC!)
    m5.Li32(10, 0x19);     // hs=1, split=1, deleg=1
    m5.W(Csrrw(0, CSR_MCFG_MMU, 10));
    EmitEnterS(m5, kHsT1bEnter, 0x80000600ULL);
  }

  // Phase 6 at 0x80000600: Save T1b results & exit!
  {
    Asm m6{&ram, 0x80000600ULL};
    m6.W(Sd(14, 20, 48));  // [48] = hcfg_mmu readback (expect 2)
    m6.W(Sd(11, 20, 56));  // [56] = T1b 1st ld (expect kDataPaD)
    m6.W(Sd(12, 20, 64));  // [64] = T1b 2nd ld (expect kDataPaD)
    m6.ExitToHost(1);
  }

  RunOpts opt{};
  opt.cache_en = true;
  const RunResult r = h.Run(&ram, opt);
  CHECK(r.halted_ok, "T1 completed without timeout (cycles=%llu commits=%llu)",
        (unsigned long long)r.cycles, (unsigned long long)r.commits);
  CHECK(ram.Peek64(kResBase + 0)  == 1ULL, "T1a: hcfg_mmu delegated readback == 1 (got 0x%llx)", (unsigned long long)ram.Peek64(kResBase + 0));
  CHECK(ram.Peek64(kResBase + 8)  == 0x1122334455667788ULL, "T1a: 4KB G <-> 16KB VS load 1 exact (got 0x%llx)", (unsigned long long)ram.Peek64(kResBase + 8));
  CHECK(ram.Peek64(kResBase + 16) == 0x1122334455667788ULL, "T1a: 4KB G <-> 16KB VS load 2 exact (got 0x%llx)", (unsigned long long)ram.Peek64(kResBase + 16));
  CHECK(ram.Peek64(kTrapLog + 0)  == 1ULL && ram.Peek64(kTrapLog + 8) == 22ULL,
        "T1a: VS-mode hcfg_mmu access raised cause=22 (cnt=%llu cause=%llu)",
        (unsigned long long)ram.Peek64(kTrapLog + 0), (unsigned long long)ram.Peek64(kTrapLog + 8));
  CHECK(ram.Peek64(kResBase + 24) == 0x1122334455667788ULL, "T1a: V=1 64-entry TLB cached stale translation pre-HFENCE (got 0x%llx)", (unsigned long long)ram.Peek64(kResBase + 24));
  CHECK(ram.Peek64(kResBase + 32) == 0xAABBCCDDEEFF0011ULL, "T1a: HFENCE.VVMA invalidated V=1 TLB -> new VS target (got 0x%llx)", (unsigned long long)ram.Peek64(kResBase + 32));
  CHECK(ram.Peek64(kResBase + 40) == 0xDEADBEEFCAFE1234ULL, "T1a: HFENCE.GVMA invalidated V=1 TLB -> new G target (got 0x%llx)", (unsigned long long)ram.Peek64(kResBase + 40));
  CHECK(ram.Peek64(kResBase + 48) == 2ULL, "T1b: hcfg_mmu readback == 2 (got 0x%llx)", (unsigned long long)ram.Peek64(kResBase + 48));
  CHECK(ram.Peek64(kResBase + 56) == 0x5566778899AABBCCULL && ram.Peek64(kResBase + 64) == 0x5566778899AABBCCULL,
        "T1b: 16KB G <-> 4KB VS loads exact (got 0x%llx / 0x%llx)",
        (unsigned long long)ram.Peek64(kResBase + 56), (unsigned long long)ram.Peek64(kResBase + 64));
}

// ============================================================================
// T2: Live Svadu (menvcfg.ADUE=1) Hardware PTE A/D Update vs Svade (ADUE=0)
// ============================================================================
void TestT2_SvaduVsSvade(CoreHarness& h) {
  std::printf("=== T2: Live Svadu (menvcfg.ADUE=1) vs Svade (ADUE=0) ===\n");
  SparseBusMem ram;
  EmitTrapHandler(&ram);

  const uint64_t kL3 = 0x80100000ULL, kL2 = 0x80101000ULL, kL1 = 0x80102000ULL;
  const uint64_t kL0Code = 0x80103000ULL, kL0Data = 0x80104000ULL;
  const uint64_t kSCodePa = 0x80020000ULL;
  const uint64_t kDataPa  = 0x80021000ULL;
  const uint64_t kDataVa  = 0x0000000000020000ULL;

  ram.Write64(kDataPa, 0xCAFEBABE11223344ULL);

  // Identity-map S-mode code page (A=1, D=1) and map kDataVa -> kDataPa with A=0, D=0!
  // Both 0x0002_0000 (vpn2=0) and 0x8002_0000 (vpn2=2) share vpn3=0 -> MUST share kL2!
  const uint64_t kL1Lo = 0x80106000ULL;
  MapSv48_4k(&ram, kL3, kL2, kL1,   kL0Code, kSCodePa, kSCodePa, PTE_V | PTE_R | PTE_X | PTE_A | PTE_D);
  MapSv48_4k(&ram, kL3, kL2, kL1Lo, kL0Data, kDataVa,  kDataPa,  PTE_V | PTE_R | PTE_W); // A=0, D=0!
  const uint64_t kDataPtePa = kL0Data + ((kDataVa >> 12) & 0x1FFULL) * 8ULL;

  // S-mode routines:
  //   kSCodePa + 0x00: load [kDataVa] -> x11, ecall
  //   kSCodePa + 0x40: store x12 -> [kDataVa], ecall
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

  // M-mode driver
  Asm m{&ram, kProgM};
  m.Li(10, kTrapM);
  m.W(Csrrw(0, CSR_MTVEC, 10));
  m.W(Csrrw(0, CSR_MEDELEG, 0));
  EmitPmpAllowAll(m);
  m.W(Addi(26, 0, 0));
  m.Li(20, kResBase);
  m.Li(10, (9ULL << 60) | (kL3 >> 12)); // Sv48
  m.W(Csrrw(0, CSR_SATP, 10));
  m.W(SfenceVma(0, 0));

  // T2a: menvcfg.ADUE = 0 (Svade) -> load from A=0 page MUST fault (cause=13)!
  m.W(Csrrw(0, CSR_MENVCFG, 0));
  EmitEnterS(m, kSCodePa, 0x80000200ULL);

  // Phase 2 at 0x80000200: sample PTE (still A=0,D=0), enable menvcfg.ADUE (bit 61), re-run S load!
  {
    Asm m2{&ram, 0x80000200ULL};
    m2.Li(10, kDataPtePa);
    m2.W(Ld(13, 10, 0));
    m2.W(Sd(13, 20, 0)); // [0] = PTE after ADUE=0 (must have A=0,D=0)
    m2.Li(10, 1ULL << 61); // ADUE=1
    m2.W(Csrrw(0, CSR_MENVCFG, 10));
    m2.W(Csrrs(14, CSR_MENVCFG, 0));
    m2.W(Sd(14, 20, 8)); // [8] = menvcfg readback (bit 61 == 1)
    m2.W(SfenceVma(0, 0));
    EmitEnterS(m2, kSCodePa, 0x80000300ULL);
  }

  // Phase 3 at 0x80000300: sample loaded val & PTE (must have A=1,D=0!), then run S store!
  {
    Asm m3{&ram, 0x80000300ULL};
    m3.W(Sd(11, 20, 16)); // [16] = loaded data under ADUE=1
    m3.Li(10, kDataPtePa);
    m3.W(Ld(13, 10, 0));  // CPU ld exercises L1D/L0 coherent invalidation of Svadu write!
    m3.W(Sd(13, 20, 24)); // [24] = PTE after ADUE=1 load (A=1, D=0)
    EmitEnterS(m3, kSCodePa + 0x40, 0x80000400ULL);
  }

  // Phase 4 at 0x80000400: sample PTE after ADUE=1 store (A=1, D=1) and stored RAM word!
  {
    Asm m4{&ram, 0x80000400ULL};
    m4.Li(10, kDataPtePa);
    m4.W(Ld(13, 10, 0));
    m4.W(Sd(13, 20, 32)); // [32] = PTE after ADUE=1 store (A=1, D=1)
    m4.Li(10, kDataPa);
    m4.W(Ld(14, 10, 0));
    m4.W(Sd(14, 20, 40)); // [40] = RAM value written by S store
    m4.ExitToHost(1);
  }

  RunOpts opt{};
  opt.cache_en = true; // Live L1D ON to prove Svadu L1D/L0 coherent snoop invalidation!
  const RunResult r = h.Run(&ram, opt);
  CHECK(r.halted_ok, "T2 completed without timeout (cycles=%llu)", (unsigned long long)r.cycles);
  CHECK(ram.Peek64(kTrapLog + 0) == 1ULL && ram.Peek64(kTrapLog + 8) == 13ULL,
        "T2a: ADUE=0 Svade raised exact 1 Load Page Fault cause=13 (cnt=%llu cause=%llu)",
        (unsigned long long)ram.Peek64(kTrapLog + 0), (unsigned long long)ram.Peek64(kTrapLog + 8));
  CHECK((ram.Peek64(kResBase + 0) & (PTE_A | PTE_D)) == 0ULL,
        "T2a: ADUE=0 left PTE A=0,D=0 (pte=0x%llx)", (unsigned long long)ram.Peek64(kResBase + 0));
  CHECK(((ram.Peek64(kResBase + 8) >> 61) & 1ULL) == 1ULL,
        "T2b: menvcfg.ADUE writable & readable (0x%llx)", (unsigned long long)ram.Peek64(kResBase + 8));
  CHECK(ram.Peek64(kResBase + 16) == 0xCAFEBABE11223344ULL,
        "T2b: ADUE=1 Svadu load succeeded without fault (got 0x%llx)", (unsigned long long)ram.Peek64(kResBase + 16));
  CHECK((ram.Peek64(kResBase + 24) & (PTE_A | PTE_D)) == PTE_A,
        "T2b: ADUE=1 Svadu set A=1,D=0 & CPU ld observed coherent PTE (0x%llx)", (unsigned long long)ram.Peek64(kResBase + 24));
  CHECK((ram.Peek64(kResBase + 32) & (PTE_A | PTE_D)) == (PTE_A | PTE_D),
        "T2c: ADUE=1 Svadu store set A=1,D=1 coherently (0x%llx)", (unsigned long long)ram.Peek64(kResBase + 32));
  CHECK(ram.Peek64(kResBase + 40) == 0x0123456789ABCDEFULL,
        "T2c: ADUE=1 Svadu store wrote exact RAM word (0x%llx)", (unsigned long long)ram.Peek64(kResBase + 40));
}

// ============================================================================
// T3: Live Smepmp (mseccfg 0x747 MML/MMWP/RLB) + Sticky Bits + PMP-in-TLB Flush
// ============================================================================
void TestT3_Smepmp(CoreHarness& h) {
  std::printf("=== T3: Live Smepmp (mseccfg 0x747 MML/MMWP/RLB) & PMP-in-TLB ===\n");
  SparseBusMem ram;
  EmitTrapHandler(&ram);

  const uint64_t kSuOnlyPa  = 0x80040000ULL; // 4KB NAPOT region: L=0, R=1, W=1, X=0 (S/U-only under MML=1!)
  const uint64_t kUnmatchPa = 0x80050000ULL; // Inside 2 MiB PMA RAM, outside PMP0/PMP1 -> denied under MMWP=1!
  ram.Write64(kSuOnlyPa,  0x3333444455556666ULL);
  ram.Write64(kUnmatchPa, 0x777788889999AAAAULL);

  Asm m{&ram, kProgM};
  m.Li(10, kTrapM);
  m.W(Csrrw(0, CSR_MTVEC, 10));
  m.W(Addi(26, 0, 0));
  m.Li(20, kResBase);

  // Set mseccfg = 0x4 (RLB=1) BEFORE locking PMP0, configure PMP0 (covering kProgM..kResBase!) & PMP1,
  // THEN enable MMWP=1 (0x6) so code/trap handler stay cleanly covered by PMP0!
  m.Li32(10, 0x4);
  m.W(Csrrw(0, CSR_MSECCFG, 10));

  // Configure ratified Smepmp W^X entries (valid both before and after MML=1!):
  //   PMP0: TOR [0 .. 0x8000_5000)         L=1, TOR, R=1, W=0, X=1 (0x8D) -> Locked M-mode RX (kProgM, kTrapM)
  //   PMP1: TOR [0x8000_5000 .. 0x8004_0000) L=1, TOR, R=1, W=1, X=0 (0x8B) -> Locked M-mode RW (kToHost, kTrapLog, kResBase)
  //   PMP2: NAPOT 4KB at 0x8004_0000       L=0, NAPOT, R=1, W=1, X=0 (0x1B) -> S/U-only RW under MML=1!
  m.Li(10, 0x80005000ULL >> 2);
  m.W(Csrrw(0, CSR_PMPADDR0, 10));
  m.Li(10, 0x80040000ULL >> 2);
  m.W(Csrrw(0, CSR_PMPADDR1, 10));
  // 4KB NAPOT encoding: (base >> 2) | ((4096 >> 3) - 1) = (base >> 2) | 0x1FF
  m.Li(10, (kSuOnlyPa >> 2) | 0x1FFULL);
  m.W(Csrrw(0, CSR_PMPADDR2, 10));
  m.Li32(10, 0x001B8B8Du); // pmp0cfg=0x8D (L=1,TOR,RX), pmp1cfg=0x8B (L=1,TOR,RW), pmp2cfg=0x1B (L=0,NAPOT,RW)
  m.W(Csrrw(0, CSR_PMPCFG0, 10));

  // Now set MMWP=1 while keeping RLB=1 (0x6) and verify readback == 0x6!
  m.Li32(10, 0x6);
  m.W(Csrrw(0, CSR_MSECCFG, 10));
  m.W(Csrrs(11, CSR_MSECCFG, 0));
  m.W(Sd(11, 20, 0)); // [0] = mseccfg == 0x6

  // Verify MMWP=1 sticky: attempt to clear MMWP (write 0x4 = RLB=1, MMWP=0) -> MMWP MUST stay 1!
  m.Li32(10, 0x4);
  m.W(Csrrw(0, CSR_MSECCFG, 10));
  m.W(Csrrs(11, CSR_MSECCFG, 0));
  m.W(Sd(11, 20, 8)); // [8] = must still have MMWP=1 (0x6)

  // T3a: M-mode load to unmatched PA (kUnmatchPa >= 0x8032_1000) under MMWP=1 -> Load Access Fault (cause=5)!
  m.Li(10, kUnmatchPa);
  m.W(Ld(12, 10, 0)); // trap #0: cause=5!

  // Under MML=0, M-mode load to kSuOnlyPa (L=0, RW) SUCCEEDS!
  m.Li(10, kSuOnlyPa);
  m.W(Ld(13, 10, 0));
  m.W(Sd(13, 20, 16)); // [16] = kSuOnlyPa value pre-MML

  // Now set MML=1 AND clear RLB=0 (write 0x3 -> MML=1, MMWP=1, RLB=0); since PMP0 is locked (L=1),
  // RLB MUST become sticky-0 and MML MUST become sticky-1!
  m.Li32(10, 0x3);
  m.W(Csrrw(0, CSR_MSECCFG, 10));
  // Attempt to re-enable RLB=1 and clear MML=0 (write 0x4) -> MUST stay 0x3!
  m.Li32(10, 0x4);
  m.W(Csrrw(0, CSR_MSECCFG, 10));
  m.W(Csrrs(11, CSR_MSECCFG, 0));
  m.W(Sd(11, 20, 24)); // [24] = must be 0x3 (MML=1 sticky, MMWP=1 sticky, RLB=0 sticky!)

  // T3b: Under MML=1, kSuOnlyPa has L=0,R=1,W=1,X=0 (S/U-only!) -> M-mode load MUST trap cause=5!
  m.Li(10, kSuOnlyPa);
  m.W(Ld(14, 10, 0)); // trap #1: cause=5!

  m.ExitToHost(1);

  RunOpts opt{};
  const RunResult r = h.Run(&ram, opt);
  CHECK(r.halted_ok, "T3 completed without timeout (cycles=%llu)", (unsigned long long)r.cycles);
  CHECK(ram.Peek64(kResBase + 0)  == 0x6ULL, "T3: mseccfg initial RLB|MMWP == 0x6 (got 0x%llx)", (unsigned long long)ram.Peek64(kResBase + 0));
  CHECK(ram.Peek64(kResBase + 8)  == 0x6ULL, "T3: mseccfg.MMWP sticky once set (got 0x%llx)", (unsigned long long)ram.Peek64(kResBase + 8));
  CHECK(ram.Peek64(kResBase + 16) == 0x3333444455556666ULL, "T3: M-mode reads L=0 region before MML=1 (got 0x%llx)", (unsigned long long)ram.Peek64(kResBase + 16));
  CHECK(ram.Peek64(kResBase + 24) == 0x3ULL, "T3: MML=1 sticky & RLB=0 sticky with locked PMP0 (got 0x%llx)", (unsigned long long)ram.Peek64(kResBase + 24));
  CHECK(ram.Peek64(kTrapLog + 0)  == 2ULL, "T3: exact 2 Smepmp traps recorded (cnt=%llu)", (unsigned long long)ram.Peek64(kTrapLog + 0));
  CHECK(ram.Peek64(kTrapLog + 8)  == 5ULL && ram.Peek64(kTrapLog + 16) == kUnmatchPa,
        "T3a: MMWP=1 unmatched M-mode load raised cause=5 at 0x%llx (got cause=%llu tval=0x%llx)",
        (unsigned long long)kUnmatchPa, (unsigned long long)ram.Peek64(kTrapLog + 8), (unsigned long long)ram.Peek64(kTrapLog + 16));
  CHECK(ram.Peek64(kTrapLog + 40) == 5ULL && ram.Peek64(kTrapLog + 48) == kSuOnlyPa,
        "T3b: MML=1 S/U-only region denied to M-mode cause=5 at 0x%llx (got cause=%llu tval=0x%llx)",
        (unsigned long long)kSuOnlyPa, (unsigned long long)ram.Peek64(kTrapLog + 40), (unsigned long long)ram.Peek64(kTrapLog + 48));
}

// ============================================================================
// T4: Live Zkr (seed 0x015) + In-Core NIST Zvkng (AES-128/GCM/SHA-256) +
//     Live Zicfilp & Zicfiss
// ============================================================================
void WriteU128(SparseBusMem* ram, uint64_t pa, const std::array<uint32_t, 4>& w) {
  ram->Write64(pa + 0, static_cast<uint64_t>(w[0]) | (static_cast<uint64_t>(w[1]) << 32));
  ram->Write64(pa + 8, static_cast<uint64_t>(w[2]) | (static_cast<uint64_t>(w[3]) << 32));
}

std::string ReadU128Hex(const SparseBusMem& ram, uint64_t pa) {
  uint64_t lo = ram.Peek64(pa + 0);
  uint64_t hi = ram.Peek64(pa + 8);
  uint8_t bytes[16];
  for (int i = 0; i < 8; ++i) {
    bytes[i]     = static_cast<uint8_t>((lo >> (8 * i)) & 0xFFu);
    bytes[8 + i] = static_cast<uint8_t>((hi >> (8 * i)) & 0xFFu);
  }
  char out[33];
  for (int i = 0; i < 16; ++i) std::snprintf(out + i * 2, 3, "%02x", bytes[i]);
  return std::string(out);
}

std::array<uint32_t, 4> HexToU128(const char* hex) {
  uint8_t b[16]{};
  for (int i = 0; i < 16; ++i) {
    unsigned int v = 0;
    std::sscanf(hex + 2 * i, "%02x", &v);
    b[i] = static_cast<uint8_t>(v);
  }
  std::array<uint32_t, 4> w{};
  for (int i = 0; i < 4; ++i) {
    w[i] = uint32_t(b[4*i+0]) | (uint32_t(b[4*i+1]) << 8) |
           (uint32_t(b[4*i+2]) << 16) | (uint32_t(b[4*i+3]) << 24);
  }
  return w;
}

void TestT4_ZkrZvkngZicfi(CoreHarness& h) {
  std::printf("=== T4: Live Zkr (seed) + In-Core NIST Zvkng (AES/GCM/SHA-256) + Zicfilp/Zicfiss ===\n");
  SparseBusMem ram;
  EmitTrapHandler(&ram);

  // Input data arena strictly inside 2 MiB PMA RAM (0x8002_0000..0x8005_FFFF)
  const uint64_t kVecIn   = 0x80020000ULL;
  const uint64_t kVecOut  = 0x80021000ULL;
  const uint64_t kSsBase  = 0x80030000ULL; // Shadow stack memory (64B aligned)
  const uint64_t kAmoPa   = 0x80030200ULL;

  // AES-128 key & plaintext (NIST FIPS-197 Appendix C.1)
  WriteU128(&ram, kVecIn + 0x00, HexToU128("000102030405060708090a0b0c0d0e0f"));
  WriteU128(&ram, kVecIn + 0x10, HexToU128("00112233445566778899aabbccddeeff"));
  // SP 800-38D AES-GCM Test Case 2 (H, C, len, 0)
  WriteU128(&ram, kVecIn + 0x20, HexToU128("66e94bd4ef8a2c3b884cfa59ca342b2e")); // H
  WriteU128(&ram, kVecIn + 0x30, HexToU128("0388dace60b6a392f328c2b971b2fe78")); // C
  WriteU128(&ram, kVecIn + 0x40, HexToU128("00000000000000000000000000000080")); // len(C)=128b
  WriteU128(&ram, kVecIn + 0x50, {0, 0, 0, 0});
  // FIPS-180-4 SHA-256("abc"): W[0..15] + K256[0..63] + init abef/cdgh
  static const uint32_t kK256[64] = {
      0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
      0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
      0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
      0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
      0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
      0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
      0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
      0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2
  };
  const uint64_t kShaW    = kVecIn + 0x100; // W[0..63] (256B)
  const uint64_t kShaK    = kVecIn + 0x200; // K256[0..63] (256B)
  const uint64_t kShaInit = kVecIn + 0x300; // abef (16B), cdgh (16B)
  // Padded "abc" block (big-endian 32-bit words)
  uint32_t w_init[16] = {};
  w_init[0]  = 0x61626380u;
  w_init[15] = 24u;
  for (int i = 0; i < 16; ++i) ram.Write32(kShaW + 4u * i, w_init[i]);
  for (int i = 0; i < 64; ++i) ram.Write32(kShaK + 4u * i, kK256[i]);
  WriteU128(&ram, kShaInit + 0x00, {0x9b05688cu, 0x510e527fu, 0xbb67ae85u, 0x6a09e667u}); // abef = {f,e,b,a}
  WriteU128(&ram, kShaInit + 0x10, {0x5be0cd19u, 0x1f83d9abu, 0xa54ff53au, 0x3c6ef372u}); // cdgh = {h,g,d,c}

  ram.Write64(kAmoPa, 0x1111222233334444ULL);

  // S-mode Zicfilp/Zicfiss/Zkr-sseed test code at 0x8004_0000
  const uint64_t kSCfiCode  = 0x80040000ULL;
  const uint64_t kLpadOkTgt = 0x80040200ULL;
  const uint64_t kLpadBadTgt= 0x80040240ULL;

  // Target 1: valid LPAD with label 0x12345 -> returns cleanly via jalr x0, ra, 0
  {
    Asm t1{&ram, kLpadOkTgt};
    t1.W(Lpad(0x12345u));
    t1.W(Addi(15, 0, 0x55)); // marker proving we executed body
    t1.W(Jalr(0, 1, 0));     // ret
  }
  // Target 2: missing LPAD (plain addi!) -> MUST trap cause=18, tval=2!
  {
    Asm t2{&ram, kLpadBadTgt};
    t2.W(Addi(16, 0, 0x77)); // Trap #2 (missing LPAD! skipped by trap handler -> lands on lpad 0)
    t2.W(Lpad(0));           // Clears ELP if MRET restored MPELP=1
    t2.W(Jalr(0, 1, 0));     // ret
  }
  // S-mode CFI + Zkr sseed routine at kSCfiCode:
  {
    Asm sc{&ram, kSCfiCode};
    // 1) Zkr seed in S-mode with mseccfg.sseed=1 -> MUST succeed!
    sc.W(Csrrw(11, CSR_SEED, 0));
    sc.W(Sd(11, 20, 24)); // [24] = S-mode seed (ES16 valid!)
    // 2) Zicfilp: x7[31:12] = 0x12345, indirect call to kLpadOkTgt -> PASS!
    sc.W(Lui(7, 0x12345u));
    sc.Li(6, kLpadOkTgt);
    sc.W(Jalr(1, 6, 0));  // indirect call (rs1=t1!=ra/t0 -> sets ELP=1!)
    sc.W(Sd(15, 20, 32)); // [32] = 0x55
    // 3) Zicfilp: indirect call to kLpadBadTgt (no LPAD!) -> trap cause=18, tval=2!
    sc.Li(6, kLpadBadTgt);
    sc.W(Jalr(1, 6, 0));
    // 4) Zicfiss: ssp = kSsBase + 0x100, ssrdp, sspush ra, sspopchk ra (match),
    //    sspush + corrupt + sspopchk (trap cause=18, tval=3), ssamoswap.d!
    sc.Li(6, kSsBase + 0x100ULL);
    sc.W(Csrrw(0, CSR_SSP, 6));
    sc.W(Ssrdp(12));
    sc.W(Sd(12, 20, 40)); // [40] = ssrdp initial ssp
    sc.Li(1, 0xCAFEBEEF12345678ULL);
    sc.W(Sspush(1));      // pushes ra to [kSsBase + 0xF8], ssp -> kSsBase + 0xF8
    sc.W(Ssrdp(12));
    sc.W(Sd(12, 20, 48)); // [48] = ssp after sspush
    sc.W(Sspopchk(1));    // matching popchk -> PASS, ssp -> kSsBase + 0x100
    sc.W(Ssrdp(12));
    sc.W(Sd(12, 20, 56)); // [56] = ssp after matching sspopchk
    // Mismatch sspopchk -> trap cause=18, tval=3!
    sc.W(Sspush(1));
    sc.Li(1, 0xBAD0BAD0BAD0BAD0ULL);
    sc.W(Sspopchk(1));    // Trap: cause=18, tval=3!
    // SSAMOSWAP.D at kAmoPa: swap 0x1111222233334444 -> 0x9988776655443322
    sc.Li(6, kAmoPa);
    sc.Li(13, 0x9988776655443322ULL);
    sc.W(SsamoswapD(14, 13, 6));
    sc.W(Sd(14, 20, 64)); // [64] = old value 0x1111222233334444
    sc.W(Ecall());
  }

  // M-mode main driver at kProgM
  Asm m{&ram, kProgM};
  m.Li(10, kTrapM);
  m.W(Csrrw(0, CSR_MTVEC, 10));
  m.W(Csrrw(0, CSR_MEDELEG, 0));
  EmitPmpAllowAll(m);
  m.W(Addi(26, 0, 0));
  m.Li(20, kResBase);

  // --- T4a: Zkr seed in M-mode ---
  m.W(Csrrw(11, CSR_SEED, 0));
  m.W(Sd(11, 20, 0));  // [0] = seed read 1
  m.W(Nop()); m.W(Nop()); m.W(Nop());
  m.W(Csrrw(12, CSR_SEED, 0));
  m.W(Sd(12, 20, 8));  // [8] = seed read 2 (fresh entropy!)
  m.W(Csrrs(13, CSR_SEED, 0)); // Read-only seed (rs1=x0) -> MUST trap Illegal Instruction (cause=2)!

  // --- T4b: In-Core NIST Zvkng (AES-128 + GCM + SHA-256) ---
  // Enable mstatus.VS = Dirty (bits 10:9 = 2'b11 -> 0x600)
  m.Li32(10, 0x0600);
  m.W(Csrrs(0, CSR_MSTATUS, 10));
  // vsetivli x0, 4, e32/m1 (vsew=2 -> bits[5:3]=010 -> 0x10)
  m.W(Vsetivli(0, 4, 0x10));

  // AES-128 Encrypt + Decrypt (FIPS-197 Appendix C.1):
  // v1..v11 = RK[0..10], v12 = state
  m.Li(10, kVecIn);
  m.W(Vle32(1, 10));       // v1 = RK[0]
  m.W(Addi(10, 10, 16));
  m.W(Vle32(12, 10));      // v12 = plaintext
  for (uint32_t r = 1; r <= 10; ++r) {
    m.W(Vaeskf1Vi(1 + r, r, r)); // v[1+r] = RK[r]
  }
  m.W(VaeszVs(12, 1));
  for (uint32_t r = 1; r <= 9; ++r) {
    m.W(VaesemVs(12, 1 + r));
  }
  m.W(VaesefVs(12, 11));   // v12 = AES-128 ciphertext
  m.Li(10, kVecOut + 0x00);
  m.W(Vse32(12, 10));      // Store CT at kVecOut+0x00
  // Decrypt v12 back to plaintext!
  m.W(VaeszVs(12, 11));
  for (int r = 9; r >= 1; --r) {
    m.W(VaesdmVs(12, static_cast<uint32_t>(1 + r)));
  }
  m.W(VaesdfVs(12, 1));    // v12 = recovered plaintext
  m.Li(10, kVecOut + 0x10);
  m.W(Vse32(12, 10));      // Store recovered PT at kVecOut+0x10

  // SP 800-38D AES-GCM Test Case 2 (vgmul.vv + vghsh.vv):
  m.Li(10, kVecIn + 0x20);
  m.W(Vle32(1, 10));       // v1 = H
  m.W(Addi(10, 10, 16));
  m.W(Vle32(2, 10));       // v2 = C
  m.W(Addi(10, 10, 16));
  m.W(Vle32(3, 10));       // v3 = len
  m.W(Addi(10, 10, 16));
  m.W(Vle32(4, 10));       // v4 = 0
  // vgmul.vv v5, v1 with v5 = C
  m.Li(10, kVecIn + 0x30);
  m.W(Vle32(5, 10));
  m.W(VgmulVv(5, 1));      // v5 = X1 (vgmul)
  m.W(VghshVv(4, 1, 2));   // v4 = X1 (vghsh)
  m.W(VghshVv(4, 1, 3));   // v4 = X2 (vghsh)
  m.Li(10, kVecOut + 0x20);
  m.W(Vse32(5, 10));       // Store X1 at kVecOut+0x20
  m.W(Addi(10, 10, 16));
  m.W(Vse32(4, 10));       // Store X2 at kVecOut+0x30

  // FIPS-180-4 SHA-256("abc") in-core (vsha2ms.vv + vsha2cl.vv + vsha2ch.vv)!
  // Compute W[16..63] in memory at kShaW using vsha2ms.vv (4 words/iter, 12 iterations)
  const uint64_t kScr = kVecIn + 0x400;
  m.Li(10, kShaW);
  m.Li(11, kScr);
  for (uint32_t t = 16; t < 64; t += 4) {
    m.W(Lwu(12, 10, static_cast<int32_t>(4 * (t - 12)))); m.W(Sw(12, 11, 0));
    m.W(Lwu(12, 10, static_cast<int32_t>(4 * (t - 7))));  m.W(Sw(12, 11, 4));
    m.W(Lwu(12, 10, static_cast<int32_t>(4 * (t - 6))));  m.W(Sw(12, 11, 8));
    m.W(Lwu(12, 10, static_cast<int32_t>(4 * (t - 5))));  m.W(Sw(12, 11, 12));
    m.W(Lwu(12, 10, static_cast<int32_t>(4 * (t - 4))));  m.W(Sw(12, 11, 16));
    m.W(Sw(0, 11, 20));
    m.W(Lwu(12, 10, static_cast<int32_t>(4 * (t - 2))));  m.W(Sw(12, 11, 24));
    m.W(Lwu(12, 10, static_cast<int32_t>(4 * (t - 1))));  m.W(Sw(12, 11, 28));
    m.W(Addi(12, 10, static_cast<int32_t>(4 * (t - 16))));
    m.W(Vle32(1, 12));         // v1 = W[t-16..t-13]
    m.W(Vle32(2, 11));         // v2 = vs2
    m.W(Addi(13, 11, 16));
    m.W(Vle32(3, 13));         // v3 = vs1
    m.W(Vsha2msVv(1, 2, 3));   // v1 = W[t..t+3]
    m.W(Addi(12, 10, static_cast<int32_t>(4 * t)));
    m.W(Vse32(1, 12));
  }
  // 64-round compression: v1 = abef, v2 = cdgh, v5/v6 = initial abef/cdgh
  m.Li(10, kShaInit);
  m.W(Vle32(1, 10)); m.W(Vle32(5, 10));
  m.W(Addi(10, 10, 16));
  m.W(Vle32(2, 10)); m.W(Vle32(6, 10));
  m.Li(10, kShaW);
  m.Li(11, kShaK);
  for (uint32_t t = 0; t < 64; t += 4) {
    m.W(Vle32(3, 10));
    m.W(Vle32(4, 11));
    m.W(VaddVv(3, 3, 4));     // v3 = W[t..t+3] + K[t..t+3]
    m.W(Vsha2clVv(2, 1, 3));  // cdgh = vsha2cl(cdgh, abef, wk)
    m.W(Vsha2chVv(1, 2, 3));  // abef = vsha2ch(abef, cdgh, wk)
    m.W(Addi(10, 10, 16));
    m.W(Addi(11, 11, 16));
  }
  m.W(VaddVv(1, 1, 5)); // final abef
  m.W(VaddVv(2, 2, 6)); // final cdgh
  m.Li(10, kVecOut + 0x40);
  m.W(Vse32(1, 10));    // Store final abef = {H5,H4,H1,H0}
  m.W(Addi(10, 10, 16));
  m.W(Vse32(2, 10));    // Store final cdgh = {H7,H6,H3,H2}

  // --- T4c: Enable mseccfg.sseed (bit 9) + menvcfg.LPE (bit 2) + menvcfg.SSE (bit 3) and enter S-mode ---
  m.Li32(10, 1u << 9); // sseed = 1
  m.W(Csrrw(0, CSR_MSECCFG, 10));
  m.Li32(10, (1u << 2) | (1u << 3)); // LPE=1, SSE=1
  m.W(Csrrw(0, CSR_MENVCFG, 10));
  const uint64_t kT4EndM = 0x80003800ULL;
  EmitEnterS(m, kSCfiCode, kT4EndM);

  // Back in M-mode at kT4EndM: read kAmoPa & shadow stack top, flush kVecOut, and exit!
  {
    Asm me{&ram, kT4EndM};
    me.Li(10, kAmoPa);
    me.W(Ld(11, 10, 0));
    me.W(Sd(11, 20, 72)); // [72] = new kAmoPa value (0x9988776655443322)
    me.Li(10, kSsBase + 0xF8ULL);
    me.W(Ld(11, 10, 0));
    me.W(Sd(11, 20, 80)); // [80] = shadow stack pushed link word
    me.Li(10, kVecOut);
    me.W(CboFlush(10));
    me.W(Addi(10, 10, 64));
    me.W(CboFlush(10));
    me.ExitToHost(1);
  }

  RunOpts opt{};
  opt.max_cycles = 120000;
  const RunResult r = h.Run(&ram, opt);
  CHECK(r.halted_ok, "T4 completed without timeout (cycles=%llu commits=%llu)",
        (unsigned long long)r.cycles, (unsigned long long)r.commits);

  // Zkr checks (ratified RISC-V Zkr spec: OPST bits [31:30] == 2'b10 == ES16!)
  const uint64_t s1 = ram.Peek64(kResBase + 0);
  const uint64_t s2 = ram.Peek64(kResBase + 8);
  const uint64_t ss = ram.Peek64(kResBase + 24);
  CHECK(((s1 >> 30) & 3ULL) == 2ULL && ((s2 >> 30) & 3ULL) == 2ULL && (s1 & 0xFFFFULL) != (s2 & 0xFFFFULL),
        "T4a: Zkr M-mode seed ES16 valid & rotating entropy (s1=0x%llx s2=0x%llx)",
        (unsigned long long)s1, (unsigned long long)s2);
  CHECK(((ss >> 30) & 3ULL) == 2ULL,
        "T4a: Zkr S-mode seed permitted when mseccfg.sseed=1 (ss=0x%llx)", (unsigned long long)ss);

  // NIST Zvkng checks
  const std::string aes_ct  = ReadU128Hex(ram, kVecOut + 0x00);
  const std::string aes_rec = ReadU128Hex(ram, kVecOut + 0x10);
  const std::string gcm_x1  = ReadU128Hex(ram, kVecOut + 0x20);
  const std::string gcm_x2  = ReadU128Hex(ram, kVecOut + 0x30);
  CHECK(aes_ct  == "69c4e0d86a7b0430d8cdb78070b4c55a", "T4b: NIST FIPS-197 AES-128 Encrypt exact (%s)", aes_ct.c_str());
  CHECK(aes_rec == "00112233445566778899aabbccddeeff", "T4b: NIST FIPS-197 AES-128 Decrypt exact (%s)", aes_rec.c_str());
  CHECK(gcm_x1  == "5e2ec746917062882c85b0685353deb7", "T4b: NIST SP 800-38D GCM X1 vgmul exact (%s)", gcm_x1.c_str());
  CHECK(gcm_x2  == "f38cbb1ad69223dcc3457ae5b6b0f885", "T4b: NIST SP 800-38D GCM X2 vghsh exact (%s)", gcm_x2.c_str());

  // Reconstruct SHA-256 digest from {f,e,b,a} and {h,g,d,c}
  const uint64_t abef_lo = ram.Peek64(kVecOut + 0x40), abef_hi = ram.Peek64(kVecOut + 0x48);
  const uint64_t cdgh_lo = ram.Peek64(kVecOut + 0x50), cdgh_hi = ram.Peek64(kVecOut + 0x58);
  const uint32_t H[8] = {
      static_cast<uint32_t>(abef_hi >> 32), static_cast<uint32_t>(abef_hi & 0xFFFFFFFFu),
      static_cast<uint32_t>(cdgh_hi >> 32), static_cast<uint32_t>(cdgh_hi & 0xFFFFFFFFu),
      static_cast<uint32_t>(abef_lo >> 32), static_cast<uint32_t>(abef_lo & 0xFFFFFFFFu),
      static_cast<uint32_t>(cdgh_lo >> 32), static_cast<uint32_t>(cdgh_lo & 0xFFFFFFFFu)
  };
  char sha_hex[65];
  for (int i = 0; i < 8; ++i) std::snprintf(sha_hex + i * 8, 9, "%08x", H[i]);
  CHECK(std::string(sha_hex) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        "T4b: NIST FIPS-180-4 SHA-256(\"abc\") in-core exact (%s)", sha_hex);

  // Zicfilp & Zicfiss checks
  CHECK(ram.Peek64(kResBase + 32) == 0x55ULL, "T4c: Zicfilp valid LPAD target passed cleanly");
  CHECK(ram.Peek64(kResBase + 40) == kSsBase + 0x100ULL &&
        ram.Peek64(kResBase + 48) == kSsBase + 0xF8ULL &&
        ram.Peek64(kResBase + 56) == kSsBase + 0x100ULL,
        "T4c: Zicfiss ssp/ssrdp/sspush/sspopchk pointer tracking exact (0x%llx -> 0x%llx -> 0x%llx)",
        (unsigned long long)ram.Peek64(kResBase + 40),
        (unsigned long long)ram.Peek64(kResBase + 48),
        (unsigned long long)ram.Peek64(kResBase + 56));
  CHECK(ram.Peek64(kResBase + 80) == 0xCAFEBEEF12345678ULL,
        "T4c: Zicfiss sspush committed link value to memory (0x%llx)", (unsigned long long)ram.Peek64(kResBase + 80));
  CHECK(ram.Peek64(kResBase + 64) == 0x1111222233334444ULL &&
        ram.Peek64(kResBase + 72) == 0x9988776655443322ULL,
        "T4c: Zicfiss ssamoswap.d atomic read/write exact (old=0x%llx new=0x%llx)",
        (unsigned long long)ram.Peek64(kResBase + 64), (unsigned long long)ram.Peek64(kResBase + 72));
  CHECK(ram.Peek64(kTrapLog + 0)  == 3ULL,
        "T4: exact 3 security traps (Zkr RO + Zicfilp missing LPAD + Zicfiss mismatch; cnt=%llu)",
        (unsigned long long)ram.Peek64(kTrapLog + 0));
  CHECK(ram.Peek64(kTrapLog + 8)  == 2ULL,
        "T4a: Zkr RO csrrs raised Illegal Instruction cause=2 (got %llu)", (unsigned long long)ram.Peek64(kTrapLog + 8));
  CHECK(ram.Peek64(kTrapLog + 40) == 18ULL && ram.Peek64(kTrapLog + 48) == 2ULL,
        "T4c: Zicfilp missing LPAD raised cause=18 tval=2 (got cause=%llu tval=%llu)",
        (unsigned long long)ram.Peek64(kTrapLog + 40), (unsigned long long)ram.Peek64(kTrapLog + 48));
  CHECK(ram.Peek64(kTrapLog + 72) == 18ULL && ram.Peek64(kTrapLog + 80) == 3ULL,
        "T4c: Zicfiss mismatch raised cause=18 tval=3 (got cause=%llu tval=%llu)",
        (unsigned long long)ram.Peek64(kTrapLog + 72), (unsigned long long)ram.Peek64(kTrapLog + 80));
}

// ============================================================================
// T5: S-Mode Chimera Context-Switch CSRs + mosaic_aux6_rename Rollback +
//     ENABLE_CHIMERA_VM_FETCH=1 Live Sv48 L1I+I-TLB Guest Fetch
// ============================================================================
void TestT5_ChimeraVmAux6Csrs(CoreHarness& h) {
  std::printf("=== T5: S-Mode Chimera CSRs, aux6 Rename Rollback, & Virtual-Memory Chimera Fetch ===\n");
  SparseBusMem ram;
  EmitTrapHandler(&ram);

  // Sv48 tables for T5c virtual-memory Chimera guest fetch:
  // Map Guest VA 0x0040_0000 -> PA 0x8038_0000 (4KB, U=1, R=1, X=1, A=1, D=1)
  // Leave Guest VA 0x0040_1000 UNMAPPED -> exact cross-page cause=12 fault returning to M-mode!
  // Also identity-map S-mode helper at 0x8029_0000 (R=1, X=1, A=1, D=1) and kResBase (R=1, W=1, A=1, D=1)!
  // Both 0x0040_0000 (vpn2=0) and 0x8002_0000 (vpn2=2) share vpn3=0 -> MUST share kL2!
  const uint64_t kL3 = 0x80100000ULL, kL2 = 0x80101000ULL, kL1Lo = 0x80102000ULL, kL0Guest = 0x80103000ULL;
  const uint64_t kL1Hi = 0x80105000ULL, kL0Hi = 0x80106000ULL;

  const uint64_t kGuestVa   = 0x0000000000400000ULL;
  const uint64_t kGuestPa   = 0x0000000080030000ULL;
  const uint64_t kSCodePa   = 0x0000000080020000ULL;
  const uint64_t kUCodeVa   = 0x0000000000402000ULL;
  const uint64_t kUCodePa   = 0x0000000080032000ULL;

  MapSv48_4k(&ram, kL3, kL2, kL1Lo, kL0Guest, kGuestVa, kGuestPa, PTE_V | PTE_R | PTE_X | PTE_U | PTE_A | PTE_D);
  MapSv48_4k(&ram, kL3, kL2, kL1Lo, kL0Guest, kUCodeVa, kUCodePa, PTE_V | PTE_R | PTE_X | PTE_U | PTE_A | PTE_D);
  MapSv48_4k(&ram, kL3, kL2, kL1Hi, kL0Hi,    kSCodePa, kSCodePa, PTE_V | PTE_R | PTE_X | PTE_A | PTE_D);
  MapSv48_4k(&ram, kL3, kL2, kL1Hi, kL0Hi,    kResBase, kResBase, PTE_V | PTE_R | PTE_W | PTE_A | PTE_D);

  // Native U-mode ecall snippet at kUCodePa (tests T5a ssys_intercept cause=22!)
  {
    Asm u{&ram, kUCodePa};
    u.W(Ecall());
  }

  // Compiled DBT guest bytecode at kGuestPa + 0xFF0 (VA 0x0040_0FF0, 16 bytes right before unmapped 0x0040_1000!):
  //   0x0040_0FF0: dbt_add_f (opc=0x10, rd=a0(10), rs1=a1(11), rs2=a2(12)) -> a0 = a1 + a2
  //   0x0040_0FF8: dbt_add_f (opc=0x10, rd=a3(13), rs1=a0(10), rs2=a2(12)) -> a3 = a0 + a2
  //   0x0040_1000: UNMAPPED page -> exact Instruction Page Fault (cause=12, mtval=0x0040_1000)!
  const uint64_t kDbtAdd1 = 0x10ULL | (10ULL << 8) | (11ULL << 16) | (12ULL << 24);
  const uint64_t kDbtAdd2 = 0x10ULL | (13ULL << 8) | (10ULL << 16) | (12ULL << 24);
  ram.Write64(kGuestPa + 0xFF0ULL, kDbtAdd1);
  ram.Write64(kGuestPa + 0xFF8ULL, kDbtAdd2);

  // S-mode T5a + T5b + T5c launcher at kSCodePa:
  {
    Asm s{&ram, kSCodePa};
    // T5a: Write & read back all 5 S-mode Chimera context-switch CSRs
    s.Li(10, 0x0000000080030000ULL);
    s.W(Csrrw(0, CSR_SLINMEM_BASE, 10));
    s.W(Csrrs(11, CSR_SLINMEM_BASE, 0));
    s.W(Sd(11, 20, 0)); // [0] = slinmem_base

    s.Li32(10, 0x00010000u);
    s.W(Csrrw(0, CSR_SLINMEM_LIMIT, 10));
    s.W(Csrrs(11, CSR_SLINMEM_LIMIT, 0));
    s.W(Sd(11, 20, 8)); // [8] = slinmem_limit

    s.Li32(10, 0x2Au);
    s.W(Csrrw(0, CSR_SAUX6, 10));
    s.W(Csrrs(11, CSR_SAUX6, 0));
    s.W(Sd(11, 20, 16)); // [16] = saux6 direct write/readback (0x2A)

    // T5b: Enable aux6_en=1 (scfg_chimera = 0x2), execute ALU op setting Z=1, then train BPU branch
    // and force a real mispredict with a speculative younger ALU op that would clear Z=0!
    s.Li32(10, 0x2); // mode_key=0, aux6_en=1
    s.W(Csrrw(0, CSR_SCFG_CHIMERA, 10));
    s.W(Csrrs(11, CSR_SCFG_CHIMERA, 0));
    s.W(Sd(11, 20, 24)); // [24] = scfg_chimera readback (0x2)

    // First verify live ALU flag write: sub x12, x11, x11 == 0 -> Z bit (bit 3) == 1!
    s.Li32(11, 42);
    s.W(Sub(12, 11, 11));
    s.W(Csrrs(13, CSR_SAUX6, 0));
    s.W(Sd(13, 20, 32)); // [32] = saux6 after zero sub (bit 3 Z == 1)

    // Train BPU on loop counter x14 = 8..0 (taken 8 times, then NOT-TAKEN mispredict on 9th!)
    s.Li32(14, 8);
    s.Li32(15, 1);
    const uint64_t lbl_loop = s.pc;
    s.W(Addi(16, 0, -1));       // speculative target path clobbers aux6 (N=1, Z=0)!
    s.W(Sub(14, 14, 15));       // x14-- (on last iter: x14 becomes 0 -> Z=1, N=0!)
    s.W(Bne(14, 0, static_cast<int32_t>(lbl_loop - s.pc))); // BPU predicts TAKEN -> mispredicts on last iter!
    // Immediately read saux6 after mispredicted fallthrough:
    // MUST still see Z=1, N=0 from `sub x14, x14, x15` (NOT the speculative `addi x16, x0, -1`!)
    s.W(Csrrs(17, CSR_SAUX6, 0));
    s.W(Sd(17, 20, 40)); // [40] = saux6 after BPU mispredict rollback (Z=1, N=0!)

    // Now test T5a ssys_intercept: set bit 0 (intercept ecall -> cause=22!), enter U-mode at kUCodeVa!
    s.Li32(10, 0x1);
    s.W(Csrrw(0, CSR_SSYS_INTERCEPT, 10));
    s.W(Addi(26, 0, 1)); // Trap handler logs cause=22 and returns to M-mode at x27!
    s.Li(10, kUCodeVa);
    s.W(Csrrw(0, CSR_SEPC, 10));
    s.Li32(10, 1u << 8); // clear sstatus.SPP -> U-mode!
    s.W(Csrrc(0, CSR_SSTATUS, 10));
    s.W(Sret());
  }

  // S-mode T5c launcher at kSCodePa + 0x200: enters U-mode Chimera VM fetch at kGuestVa + 0xFF0!
  {
    Asm s2{&ram, kSCodePa + 0x200ULL};
    s2.W(Csrrw(0, CSR_SSYS_INTERCEPT, 0));
    // mode_key = dbt_pack::kModeVal (4) << 3 | aux6_en(1<<1) = 0x22
    s2.Li32(10, (static_cast<uint32_t>(os_packs_data::dbt_pack::kModeVal) << 3) | 0x2u);
    s2.W(Csrrw(0, CSR_SCFG_CHIMERA, 10));
    // Preload guest operands a1(x11)=0x12340000, a2(x12)=0x00005678, clear a0(x10), a3(x13)
    s2.Li32(10, 0);
    s2.Li32(11, 0x12340000u);
    s2.Li32(12, 0x00005678u);
    s2.Li32(13, 0);
    s2.W(Addi(26, 0, 1)); // Trap handler catches cross-page cause=12 at 0x0040_1000 & returns to M-mode!
    s2.Li(14, kGuestVa + 0xFF0ULL);
    s2.W(Csrrw(0, CSR_SEPC, 14));
    s2.Li32(14, 1u << 8); // SPP=0 -> U-mode!
    s2.W(Csrrc(0, CSR_SSTATUS, 14));
    s2.W(Sret());
  }

  // M-mode driver at kProgM
  Asm m{&ram, kProgM};
  m.Li(10, kTrapM);
  m.W(Csrrw(0, CSR_MTVEC, 10));
  m.W(Csrrw(0, CSR_MEDELEG, 0));
  EmitPmpAllowAll(m);
  m.W(Addi(26, 0, 0));
  m.Li(20, kResBase);
  m.Li(10, (9ULL << 60) | (kL3 >> 12)); // Sv48
  m.W(Csrrw(0, CSR_SATP, 10));
  m.W(SfenceVma(0, 0));

  // Run T5a + T5b + ssys_intercept -> returns to M-mode at 0x80000200!
  EmitEnterS(m, kSCodePa, 0x80000200ULL);

  // Phase 2 at 0x80000200: Enter S-mode T5c (Chimera VM fetch!) -> returns to M-mode at 0x80000280!
  {
    Asm m2{&ram, 0x80000200ULL};
    EmitEnterS(m2, kSCodePa + 0x200ULL, 0x80000280ULL);
  }

  // Phase 3 at 0x80000280: Native RVA23 M-mode saves guest results a0(x10), a3(x13) & exits!
  {
    Asm m3{&ram, 0x80000280ULL};
    m3.W(Sd(10, 20, 48)); // [48] = guest a0 == 0x12345678!
    m3.W(Sd(13, 20, 56)); // [56] = guest a3 == 0x1234ACF0!
    m3.W(Csrrs(14, CSR_SAUX6, 0));
    m3.W(Sd(14, 20, 64)); // [64] = guest aux6 preserved across trap to native!
    m3.W(Csrrw(0, CSR_SCFG_CHIMERA, 0)); // return cleanly to mode_key=0
    m3.ExitToHost(1);
  }

  RunOpts opt{};
  opt.load_dbt_pack = true;
  opt.cache_en      = true;
  opt.bpu_en        = true;
  opt.fast_fetch_en = true;
  const RunResult r = h.Run(&ram, opt);
  CHECK(r.halted_ok, "T5 completed without timeout (cycles=%llu commits=%llu)",
        (unsigned long long)r.cycles, (unsigned long long)r.commits);

  CHECK(ram.Peek64(kResBase + 0)  == 0x80030000ULL, "T5a: slinmem_base CSR R/W exact (0x%llx)", (unsigned long long)ram.Peek64(kResBase + 0));
  CHECK(ram.Peek64(kResBase + 8)  == 0x10000ULL,    "T5a: slinmem_limit CSR R/W exact (0x%llx)", (unsigned long long)ram.Peek64(kResBase + 8));
  CHECK(ram.Peek64(kResBase + 16) == 0x2AULL,       "T5a: saux6 context-switch CSR R/W exact (0x%llx)", (unsigned long long)ram.Peek64(kResBase + 16));
  CHECK(ram.Peek64(kResBase + 24) == 0x2ULL,        "T5a: scfg_chimera CSR R/W exact (0x%llx)", (unsigned long long)ram.Peek64(kResBase + 24));
  // aux6 bit layout: {C[5], V[4], Z[3], N[2], P[1], A[0]}
  const uint64_t f_sub0 = ram.Peek64(kResBase + 32);
  const uint64_t f_misp = ram.Peek64(kResBase + 40);
  CHECK(((f_sub0 >> 3) & 1ULL) == 1ULL && ((f_sub0 >> 2) & 1ULL) == 0ULL,
        "T5b: mosaic_aux6_rename captured live ALU sub==0 Z=1,N=0 (aux6=0x%llx)", (unsigned long long)f_sub0);
  CHECK(((f_misp >> 3) & 1ULL) == 1ULL && ((f_misp >> 2) & 1ULL) == 0ULL,
        "T5b: mosaic_aux6_rename rolled back speculative mispredict flags -> exact Z=1,N=0 (aux6=0x%llx)",
        (unsigned long long)f_misp);
  CHECK(ram.Peek64(kTrapLog + 0)  == 2ULL,
        "T5: exact 2 traps (ssys_intercept cause=22 + Chimera VM cross-page cause=12; cnt=%llu)",
        (unsigned long long)ram.Peek64(kTrapLog + 0));
  CHECK(ram.Peek64(kTrapLog + 8)  == 22ULL,
        "T5a: ssys_intercept triggered precise cause=22 on U-mode ecall (got %llu)",
        (unsigned long long)ram.Peek64(kTrapLog + 8));
  CHECK(ram.Peek64(kResBase + 48) == 0x12345678ULL && ram.Peek64(kResBase + 56) == 0x1234ACF0ULL,
        "T5c: Chimera VM L1I+I-TLB guest executed dbt_add_f x2 (a0=0x%llx a3=0x%llx)",
        (unsigned long long)ram.Peek64(kResBase + 48), (unsigned long long)ram.Peek64(kResBase + 56));
  CHECK(ram.Peek64(kTrapLog + 40) == 12ULL && ram.Peek64(kTrapLog + 48) == (kGuestVa + 0x1000ULL),
        "T5c: Chimera VM cross-page unmapped fetch trapped exact cause=12 at 0x%llx (got cause=%llu tval=0x%llx)",
        (unsigned long long)(kGuestVa + 0x1000ULL),
        (unsigned long long)ram.Peek64(kTrapLog + 40), (unsigned long long)ram.Peek64(kTrapLog + 48));
}

// ============================================================================
// T6: Live Sv48 Back-to-Back Uncached Device MMIO sw->lwu & sd->ld WITHOUT
//     fence rw, rw (Proves mosaic_core.sv ordinary_pool_drained Deadlock Fix!)
// ============================================================================
void TestT6_Sv48UncachedMmioNoFence(CoreHarness& h) {
  std::printf("=== T6: Live Sv48 Uncached Device MMIO sw->lwu WITHOUT fence rw, rw ===\n");
  SparseBusMem ram;
  EmitTrapHandler(&ram);

  const uint64_t kL3 = 0x80100000ULL, kL2Code = 0x80101000ULL, kL1Code = 0x80102000ULL, kL0Code = 0x80103000ULL;
  const uint64_t kL1Dev = 0x80105000ULL, kL0Dev = 0x80106000ULL;

  // Also test Sv48+16KB for CLINT sd->ld!
  // Note: 0x8002_4000, 0x8000_5800, & 0x1001_0000 ALL share vpn3=0, vpn2=0 (since bits [46:36] == 0 < 64GB!),
  // so they MUST share k16L2 AND k16L1C (with distinct vpn1: 64 for 0x800x_xxxx vs 8 for 0x1001_0000)!
  const uint64_t k16L3 = 0x80140000ULL, k16L2 = 0x80144000ULL, k16L1C = 0x80148000ULL, k16L0C = 0x8014C000ULL;
  const uint64_t k16L0D = 0x80154000ULL;

  const uint64_t kSCodePa  = 0x80020000ULL;
  const uint64_t kSCode16  = 0x80024000ULL;
  const uint64_t kMmioVa   = 0x0000000010000000ULL; // Maps -> kUartBasePa (0x0010_0000, is_device_addr==1 + PBMT_IO!)
  const uint64_t kClintVa  = 0x0000000010010000ULL; // Maps -> kClintBasePa + 0x4000 (is_device_addr==1 + PBMT_IO!)

  // Note: 0x8002_0000 & 0x8000_5800 share vpn3=0, vpn2=2, vpn1=0 -> same kL2Code/kL1Code/kL0Code!
  // 0x1000_0000 has vpn3=0, vpn2=0 -> shares kL2Code (vpn2=0 vs vpn2=2)!
  MapSv48_4k(&ram, kL3, kL2Code, kL1Code, kL0Code, kSCodePa, kSCodePa,   PTE_V | PTE_R | PTE_X | PTE_A | PTE_D);
  MapSv48_4k(&ram, kL3, kL2Code, kL1Code, kL0Code, kResBase, kResBase,   PTE_V | PTE_R | PTE_W | PTE_A | PTE_D);
  MapSv48_4k(&ram, kL3, kL2Code, kL1Dev,  kL0Dev,  kMmioVa,  kUartBasePa, PTE_V | PTE_R | PTE_W | PTE_A | PTE_D | PTE_PBMT_IO);

  MapSv48_16k(&ram, k16L3, k16L2, k16L1C, k16L0C, kSCode16, kSCode16,            PTE_V | PTE_R | PTE_X | PTE_A | PTE_D);
  MapSv48_16k(&ram, k16L3, k16L2, k16L1C, k16L0C, kResBase, kResBase,            PTE_V | PTE_R | PTE_W | PTE_A | PTE_D);
  MapSv48_16k(&ram, k16L3, k16L2, k16L1C, k16L0D, kClintVa, kClintBasePa+0x4000, PTE_V | PTE_R | PTE_W | PTE_A | PTE_D | PTE_PBMT_IO);

  // S-mode T6a (Sv48 4KB): 16 consecutive back-to-back uncached device sw -> lwu WITHOUT fence rw, rw!
  {
    Asm s{&ram, kSCodePa};
    s.Li(10, kMmioVa);
    s.Li32(11, 0xA5000001u);
    for (int i = 0; i < 16; ++i) {
      const int32_t off = (i & 3) * 4;
      s.W(Sw(11, 10, off));          // Uncached device store
      s.W(Lwu(12, 10, off));         // IMMEDIATELY followed by uncached device lwu (ZERO fence!)
      s.W(Sd(12, 20, i * 8));        // Save readback to kResBase[i]
      s.W(Addi(11, 11, 1));
    }
    s.W(Ecall());
  }

  // S-mode T6b (Sv48 16KB): 4 consecutive back-to-back uncached device sd -> ld WITHOUT fence rw, rw!
  {
    Asm s{&ram, kSCode16};
    s.Li(10, kClintVa);
    s.Li(11, 0xF00DCAFE00000001ULL);
    for (int i = 0; i < 4; ++i) {
      s.W(Sd(11, 10, i * 8));
      s.W(Ld(12, 10, i * 8));        // IMMEDIATELY followed by uncached device ld (ZERO fence!)
      s.W(Sd(12, 20, 128 + i * 8));
      s.W(Addi(11, 11, 1));
    }
    s.W(Ecall());
  }

  Asm m{&ram, kProgM};
  m.Li(10, kTrapM);
  m.W(Csrrw(0, CSR_MTVEC, 10));
  m.W(Csrrw(0, CSR_MEDELEG, 0));
  EmitPmpAllowAll(m);
  m.W(Addi(26, 0, 0));
  m.Li(20, kResBase);
  m.Li(10, 1ULL << 62); // menvcfg.PBMTE = 1
  m.W(Csrrw(0, CSR_MENVCFG, 10));

  // Run T6a (Sv48 4KB)
  m.W(Csrrw(0, CSR_MCFG_MMU, 0));
  m.Li(10, (9ULL << 60) | (kL3 >> 12));
  m.W(Csrrw(0, CSR_SATP, 10));
  m.W(SfenceVma(0, 0));
  EmitEnterS(m, kSCodePa, 0x80000200ULL);

  // Run T6b (Sv48 16KB)
  {
    Asm m2{&ram, 0x80000200ULL};
    m2.Li32(10, 0x1); // mcfg_mmu.hs_pg16k_en = 1
    m2.W(Csrrw(0, CSR_MCFG_MMU, 10));
    m2.Li(10, (9ULL << 60) | (k16L3 >> 12));
    m2.W(Csrrw(0, CSR_SATP, 10));
    m2.W(SfenceVma(0, 0));
    EmitEnterS(m2, kSCode16, 0x800002C0ULL);
  }
  {
    Asm m3{&ram, 0x800002C0ULL};
    m3.ExitToHost(1);
  }

  RunOpts opt{};
  opt.cache_en      = true;
  opt.bpu_en        = true;
  opt.fast_fetch_en = true;
  opt.max_cycles    = 40000;
  const RunResult r = h.Run(&ram, opt);
  CHECK(r.halted_ok, "T6 completed WITHOUT Sv48 sw->lwu deadlock (cycles=%llu dev_wr=%llu dev_rd=%llu)",
        (unsigned long long)r.cycles, (unsigned long long)r.dev_writes, (unsigned long long)r.dev_reads);
  CHECK(r.dev_writes >= 20ULL && r.dev_reads >= 20ULL,
        "T6: all 20 uncached device MMIO writes & reads reached device bus (wr=%llu rd=%llu)",
        (unsigned long long)r.dev_writes, (unsigned long long)r.dev_reads);
  bool all_sw_ok = true;
  for (int i = 0; i < 16; ++i) {
    const uint64_t exp = 0xA5000001ULL + static_cast<uint64_t>(i);
    if (ram.Peek64(kResBase + 8u * i) != exp) all_sw_ok = false;
  }
  CHECK(all_sw_ok, "T6a: all 16 back-to-back Sv48 sw->lwu MMIO readbacks bit-exact");
  bool all_sd_ok = true;
  for (int i = 0; i < 4; ++i) {
    const uint64_t exp = 0xF00DCAFE00000001ULL + static_cast<uint64_t>(i);
    if (ram.Peek64(kResBase + 128u + 8u * i) != exp) all_sd_ok = false;
  }
  CHECK(all_sd_ok, "T6b: all 4 back-to-back Sv48-16KB sd->ld MMIO readbacks bit-exact");
}

// ============================================================================
// T7 (Wave 23 P0-1): Live Dirty-L1D Cached-PTE `sd -> Svadu` + Sibling-PTE
//     Preservation in the Exact Same 64B Cache Line (ZERO `cbo.flush`!)
// ============================================================================
void TestT7_P0_1_SvaduDirtyL1dCoherence(CoreHarness& h) {
  std::printf("=== T7 (P0-1): Dirty-L1D Cached-PTE sd->Svadu + Sibling-PTE Preservation (No cbo.flush) ===\n");
  SparseBusMem ram;
  EmitTrapHandler(&ram);

  const uint64_t kL3       = 0x80100000ULL;
  const uint64_t kL2       = 0x80101000ULL;
  const uint64_t kL1       = 0x80102000ULL;
  const uint64_t kL0       = 0x80103000ULL;
  const uint64_t kSCodePa  = 0x80020000ULL;
  const uint64_t kDataPa0  = 0x80030000ULL; // vpn0=0x30 -> L0 PTE at kL0+0x180 (same 64B line!)
  const uint64_t kDataPa1  = 0x80031000ULL; // vpn0=0x31 -> L0 PTE at kL0+0x188 (sibling in same 64B line!)
  const uint64_t kPte0Pa   = kL0 + (0x30ULL * 8ULL);
  const uint64_t kPte1Pa   = kL0 + (0x31ULL * 8ULL);
  const uint64_t kCanaryPa = kL0 + (0x32ULL * 8ULL); // 3rd word in exact same 64B cache line!

  // Map S-mode code & kResBase statically; LEAVE kPte0Pa, kPte1Pa, kCanaryPa = 0 in backing RAM!
  MapSv48_4k(&ram, kL3, kL2, kL1, kL0, kSCodePa, kSCodePa, PTE_V | PTE_R | PTE_X | PTE_A | PTE_D);
  MapSv48_4k(&ram, kL3, kL2, kL1, kL0, kResBase, kResBase, PTE_V | PTE_R | PTE_W | PTE_A | PTE_D);
  ram.Write64(kPte0Pa,   0ULL);
  ram.Write64(kPte1Pa,   0ULL);
  ram.Write64(kCanaryPa, 0ULL);
  ram.Write64(kDataPa0,  0x11223344AABBCCDDULL);
  ram.Write64(kDataPa1,  0x55667788EEFF0011ULL);

  // S-mode workload: reads kDataPa0 (Svadu A=1), writes kDataPa0 (Svadu D=1), reads sibling kDataPa1 (Svadu A=1)
  {
    Asm s{&ram, kSCodePa};
    s.Li(10, kDataPa0);
    s.W(Ld(11, 10, 0)); // Triggers PTW on dirty L1D PTE0 -> MUST flush dirty line & set A=1!
    s.Li(13, 0x9988776655443322ULL);
    s.W(Sd(13, 10, 0)); // Triggers Svadu D=1 writeback on PTE0!
    s.Li(10, kDataPa1);
    s.W(Ld(12, 10, 0)); // Triggers PTW on sibling PTE1 in same 64B line -> MUST survive & set A=1!
    s.W(Ecall());
  }

  Asm m{&ram, kProgM};
  m.Li(10, kTrapM);
  m.W(Csrrw(0, CSR_MTVEC, 10));
  m.W(Csrrw(0, CSR_MEDELEG, 0));
  EmitPmpAllowAll(m);
  m.W(Addi(26, 0, 0));
  m.Li(20, kResBase);
  m.Li(10, 1ULL << 61); // menvcfg.ADUE = 1 (Svadu)
  m.W(Csrrw(0, CSR_MENVCFG, 10));
  m.Li(10, (9ULL << 60) | (kL3 >> 12)); // Sv48
  m.W(Csrrw(0, CSR_SATP, 10));

  // Warm the 64B L0 PTE line into write-back L1D, then write PTE0, sibling PTE1, and sibling canary
  // via ordinary cached `sd` with ZERO `cbo.flush`!
  m.Li(10, kPte0Pa);
  m.W(Ld(14, 10, 0)); // Fill 64B line kL0+0x180 into L1D
  m.Li(14, MakePte(kDataPa0, PTE_V | PTE_R | PTE_W)); // A=0, D=0!
  m.W(Sd(14, 10, 0));
  m.Li(14, MakePte(kDataPa1, PTE_V | PTE_R | PTE_W)); // A=0, D=0 sibling in same 64B line!
  m.W(Sd(14, 10, 8));
  m.Li(14, 0xDEADBEEFCAFEBABEULL); // Unrelated dirty sibling word in same 64B line!
  m.W(Sd(14, 10, 16));
  m.W(SfenceVma(0, 0)); // NO cbo.flush! PTW MUST drain dirty L1D before reading/updating PTEs!

  EmitEnterS(m, kSCodePa, 0x80000280ULL);

  {
    Asm m2{&ram, 0x80000280ULL};
    m2.W(Sd(11, 20, 0));  // [0] = loaded data from kDataPa0
    m2.W(Sd(12, 20, 8));  // [8] = loaded data from sibling kDataPa1
    m2.Li(10, kPte0Pa);
    m2.W(Ld(14, 10, 0));
    m2.W(Sd(14, 20, 16)); // [16] = PTE0 (must have A=1, D=1)
    m2.W(Ld(14, 10, 8));
    m2.W(Sd(14, 20, 24)); // [24] = sibling PTE1 (must have A=1, D=0)
    m2.W(Ld(14, 10, 16));
    m2.W(Sd(14, 20, 32)); // [32] = sibling canary (must be 0xDEADBEEFCAFEBABE!)
    m2.Li(10, kDataPa0);
    m2.W(Ld(14, 10, 0));
    m2.W(Sd(14, 20, 40)); // [40] = stored data at kDataPa0
    m2.ExitToHost(1);
  }

  RunOpts opt{};
  opt.cache_en = true;
  const RunResult r = h.Run(&ram, opt);
  CHECK(r.halted_ok, "T7 completed without timeout (cycles=%llu)", (unsigned long long)r.cycles);
  CHECK(ram.Peek64(kTrapLog + 0) == 0ULL,
        "T7: ZERO page faults on dirty-L1D cached PTEs without cbo.flush (traps=%llu cause=%llu)",
        (unsigned long long)ram.Peek64(kTrapLog + 0), (unsigned long long)ram.Peek64(kTrapLog + 8));
  CHECK(ram.Peek64(kResBase + 0) == 0x11223344AABBCCDDULL,
        "T7: PTW read fresh dirty-L1D PTE0 -> exact data (got 0x%llx)", (unsigned long long)ram.Peek64(kResBase + 0));
  CHECK(ram.Peek64(kResBase + 8) == 0x55667788EEFF0011ULL,
        "T7: dirty sibling PTE1 in same 64B line survived & translated (got 0x%llx)", (unsigned long long)ram.Peek64(kResBase + 8));
  CHECK(ram.Peek64(kResBase + 16) == MakePte(kDataPa0, PTE_V | PTE_R | PTE_W | PTE_A | PTE_D),
        "T7: Svadu atomically updated PTE0 A=1,D=1 coherently (got 0x%llx)", (unsigned long long)ram.Peek64(kResBase + 16));
  CHECK(ram.Peek64(kResBase + 24) == MakePte(kDataPa1, PTE_V | PTE_R | PTE_W | PTE_A),
        "T7: Svadu atomically updated sibling PTE1 A=1,D=0 coherently (got 0x%llx)", (unsigned long long)ram.Peek64(kResBase + 24));
  CHECK(ram.Peek64(kResBase + 32) == 0xDEADBEEFCAFEBABEULL,
        "T7: unrelated dirty sibling word in same 64B L1D line 100%% preserved (got 0x%llx)", (unsigned long long)ram.Peek64(kResBase + 32));
  CHECK(ram.Peek64(kResBase + 40) == 0x9988776655443322ULL,
        "T7: S-mode store through dirty-L1D PTE0 committed exact word (got 0x%llx)", (unsigned long long)ram.Peek64(kResBase + 40));
}

// ============================================================================
// T8 (Wave 23 P0-2A & P0-2B): Zicfiss Bare-Mode PMP Enforcement + Real Paged
//     Shadow-Stack PTE (R=0,W=1,X=0) Mutual Exclusion (Ordinary Store Faults
//     on SS Page, SS Ops Fault on Normal RW Page, Ordinary Load Succeeds!)
// ============================================================================
void TestT8_P0_2_ZicfissBarePmpAndPagedPteSs(CoreHarness& h) {
  std::printf("=== T8 (P0-2A/2B): Zicfiss Bare-Mode PMP Deny + Real Paged SS PTE Enforcement ===\n");
  SparseBusMem ram;
  EmitTrapHandler(&ram);

  const uint64_t kL3         = 0x80100000ULL;
  const uint64_t kL2         = 0x80101000ULL;
  const uint64_t kL1         = 0x80102000ULL;
  const uint64_t kL0         = 0x80103000ULL;
  const uint64_t kSCodeBare  = 0x80020000ULL;
  const uint64_t kSCodePaged = 0x80021000ULL;
  const uint64_t kSsVa       = 0x80032000ULL; // Paged REAL SS page (R=0, W=1, X=0)
  const uint64_t kNormVa     = 0x80033000ULL; // Paged normal RW page (R=1, W=1, X=0)
  const uint64_t kSsDeniedPa = 0x80038000ULL; // PMP1 TOR [0x80038000..0x80039000): R=0,W=0,X=0!

  ram.Write64(kSsDeniedPa + 0xF8,  0x1111222233334444ULL);
  ram.Write64(kSsDeniedPa + 0x200, 0x5555666677778888ULL);
  ram.Write64(kSsVa + 0x200,       0xAAAA0000BBBB1111ULL);
  ram.Write64(kSsVa + 0x300,       0xFACEFEED12345678ULL);

  MapSv48_4k(&ram, kL3, kL2, kL1, kL0, kSCodePaged, kSCodePaged, PTE_V | PTE_R | PTE_X | PTE_A | PTE_D);
  MapSv48_4k(&ram, kL3, kL2, kL1, kL0, kResBase,    kResBase,    PTE_V | PTE_R | PTE_W | PTE_A | PTE_D);
  MapSv48_4k(&ram, kL3, kL2, kL1, kL0, kSsVa,       kSsVa,       PTE_V | PTE_W | PTE_A | PTE_D);         // REAL SS PTE!
  MapSv48_4k(&ram, kL3, kL2, kL1, kL0, kNormVa,     kNormVa,     PTE_V | PTE_R | PTE_W | PTE_A | PTE_D); // Normal RW!

  // Part A (Bare mode): sspush, sspopchk, ssamoswap.d targeting PMP-denied PA MUST trap cause=7!
  {
    Asm sb{&ram, kSCodeBare};
    sb.Li(1, 0xDEADC0DE11223344ULL);
    sb.Li(6, kSsDeniedPa + 0x100ULL);
    sb.W(Csrrw(0, CSR_SSP, 6));
    sb.W(Sspush(1));                 // Trap #0: cause=7, mtval=kSsDeniedPa+0xF8
    sb.W(Ssrdp(11));
    sb.W(Sd(11, 20, 0));             // [0] = ssp MUST remain kSsDeniedPa+0x100!
    sb.Li(6, kSsDeniedPa + 0xF8ULL);
    sb.W(Csrrw(0, CSR_SSP, 6));
    sb.W(Sspopchk(1));               // Trap #1: cause=7, mtval=kSsDeniedPa+0xF8
    sb.Li(6, kSsDeniedPa + 0x200ULL);
    sb.Li(13, 0x9999888877776666ULL);
    sb.W(SsamoswapD(14, 13, 6));     // Trap #2: cause=7, mtval=kSsDeniedPa+0x200
    sb.W(Ecall());
  }

  // Part B (Paged Sv48): SS ops succeed on SS page, ordinary ld succeeds on SS page,
  // ordinary sd FAULTS on SS page (cause=15), and SS ops FAULT on normal RW page (cause=15)!
  {
    Asm sp{&ram, kSCodePaged};
    sp.Li(1, 0xDEADC0DE87654321ULL);
    sp.Li(6, kSsVa + 0x100ULL);
    sp.W(Csrrw(0, CSR_SSP, 6));
    sp.W(Sspush(1));                 // OK on real SS page!
    sp.Li(7, kSsVa + 0xF8ULL);
    sp.W(Ld(12, 7, 0));              // Ordinary load on SS page -> OK!
    sp.W(Sd(12, 20, 8));             // [8] = 0xDEADC0DE87654321
    sp.W(Sspopchk(1));               // OK on real SS page!
    sp.W(Ssrdp(12));
    sp.W(Sd(12, 20, 16));            // [16] = kSsVa+0x100
    sp.Li(6, kSsVa + 0x200ULL);
    sp.Li(13, 0x13572468ACE0BDF1ULL);
    sp.W(SsamoswapD(14, 13, 6));     // OK on real SS page!
    sp.W(Sd(14, 20, 24));            // [24] = old 0xAAAA0000BBBB1111
    // Ordinary store to real SS page -> MUST trap Store Page Fault (cause=15)!
    sp.Li(6, kSsVa + 0x300ULL);
    sp.W(Sd(13, 6, 0));              // Trap #3: cause=15, mtval=kSsVa+0x300!
    // SS ops on normal RW page -> MUST trap Store Page Fault (cause=15)!
    sp.Li(6, kNormVa + 0x100ULL);
    sp.W(Csrrw(0, CSR_SSP, 6));
    sp.W(Sspush(1));                 // Trap #4: cause=15, mtval=kNormVa+0xF8!
    sp.W(Sspopchk(1));               // Trap #5: cause=15, mtval=kNormVa+0x100!
    sp.Li(6, kNormVa + 0x200ULL);
    sp.W(SsamoswapD(15, 13, 6));     // Trap #6: cause=15, mtval=kNormVa+0x200!
    sp.W(Ecall());
  }

  Asm m{&ram, kProgM};
  m.Li(10, kTrapM);
  m.W(Csrrw(0, CSR_MTVEC, 10));
  m.W(Csrrw(0, CSR_MEDELEG, 0));
  // PMP0: TOR [0 .. kSsDeniedPa) R|W|X (0x0F)
  // PMP1: TOR [kSsDeniedPa .. kSsDeniedPa+0x1000) DENIED (0x08)
  // PMP2: NAPOT full-space catch-all R|W|X (0x1F)
  m.Li(10, kSsDeniedPa >> 2);
  m.W(Csrrw(0, CSR_PMPADDR0, 10));
  m.Li(10, (kSsDeniedPa + 0x1000ULL) >> 2);
  m.W(Csrrw(0, CSR_PMPADDR1, 10));
  m.Li(10, 0x003FFFFFFFFFFFFFULL);
  m.W(Csrrw(0, CSR_PMPADDR2, 10));
  m.Li32(10, 0x001F080Fu);
  m.W(Csrrw(0, CSR_PMPCFG0, 10));
  m.W(Addi(26, 0, 0));
  m.Li(20, kResBase);
  m.Li(10, 1ULL << 3); // menvcfg.SSE = 1
  m.W(Csrrw(0, CSR_MENVCFG, 10));
  m.W(Csrrw(0, CSR_SATP, 0)); // Bare mode for Part A
  EmitEnterS(m, kSCodeBare, 0x80000400ULL);

  {
    Asm m2{&ram, 0x80000400ULL};
    m2.Li(10, (9ULL << 60) | (kL3 >> 12)); // Sv48 for Part B
    m2.W(Csrrw(0, CSR_SATP, 10));
    m2.W(SfenceVma(0, 0));
    EmitEnterS(m2, kSCodePaged, 0x80000600ULL);
  }
  {
    Asm m3{&ram, 0x80000600ULL};
    m3.Li(10, kSsDeniedPa + 0xF8ULL);
    m3.W(Ld(11, 10, 0));
    m3.W(Sd(11, 20, 32)); // [32] = denied RAM+0xF8 untouched
    m3.Li(10, kSsDeniedPa + 0x200ULL);
    m3.W(Ld(11, 10, 0));
    m3.W(Sd(11, 20, 40)); // [40] = denied RAM+0x200 untouched
    m3.Li(10, kSsVa + 0x200ULL);
    m3.W(Ld(11, 10, 0));
    m3.W(Sd(11, 20, 48)); // [48] = ssamoswap.d new value on SS page
    m3.Li(10, kSsVa + 0x300ULL);
    m3.W(Ld(11, 10, 0));
    m3.W(Sd(11, 20, 56)); // [56] = SS page word untouched by faulting ordinary sd!
    m3.ExitToHost(1);
  }

  RunOpts opt{};
  opt.cache_en = true;
  const RunResult r = h.Run(&ram, opt);
  CHECK(r.halted_ok, "T8 completed without timeout (cycles=%llu)", (unsigned long long)r.cycles);
  CHECK(ram.Peek64(kTrapLog + 0) == 7ULL,
        "T8: exact 7 traps recorded (3 Bare PMP + 1 ord-sd-on-SS + 3 SS-on-normal; got %llu)",
        (unsigned long long)ram.Peek64(kTrapLog + 0));
  CHECK(ram.Peek64(kTrapLog + 8) == 7ULL && ram.Peek64(kTrapLog + 16) == (kSsDeniedPa + 0xF8ULL),
        "T8a: Bare sspush PMP deny -> cause=7 tval=0x%llx (got cause=%llu tval=0x%llx)",
        (unsigned long long)(kSsDeniedPa + 0xF8ULL),
        (unsigned long long)ram.Peek64(kTrapLog + 8), (unsigned long long)ram.Peek64(kTrapLog + 16));
  CHECK(ram.Peek64(kTrapLog + 40) == 7ULL && ram.Peek64(kTrapLog + 48) == (kSsDeniedPa + 0xF8ULL),
        "T8a: Bare sspopchk PMP deny -> cause=7 tval=0x%llx (got cause=%llu tval=0x%llx)",
        (unsigned long long)(kSsDeniedPa + 0xF8ULL),
        (unsigned long long)ram.Peek64(kTrapLog + 40), (unsigned long long)ram.Peek64(kTrapLog + 48));
  CHECK(ram.Peek64(kTrapLog + 72) == 7ULL && ram.Peek64(kTrapLog + 80) == (kSsDeniedPa + 0x200ULL),
        "T8a: Bare ssamoswap.d PMP deny -> cause=7 tval=0x%llx (got cause=%llu tval=0x%llx)",
        (unsigned long long)(kSsDeniedPa + 0x200ULL),
        (unsigned long long)ram.Peek64(kTrapLog + 72), (unsigned long long)ram.Peek64(kTrapLog + 80));
  CHECK(ram.Peek64(kResBase + 0) == (kSsDeniedPa + 0x100ULL) &&
        ram.Peek64(kResBase + 32) == 0x1111222233334444ULL &&
        ram.Peek64(kResBase + 40) == 0x5555666677778888ULL,
        "T8a: Bare PMP deny left ssp & denied RAM untouched");
  CHECK(ram.Peek64(kResBase + 8) == 0xDEADC0DE87654321ULL &&
        ram.Peek64(kResBase + 16) == (kSsVa + 0x100ULL) &&
        ram.Peek64(kResBase + 24) == 0xAAAA0000BBBB1111ULL &&
        ram.Peek64(kResBase + 48) == 0x13572468ACE0BDF1ULL,
        "T8b: Paged SS PTE (R=0,W=1,X=0) allowed sspush/ld/sspopchk/ssamoswap.d bit-exact");
  CHECK(ram.Peek64(kTrapLog + 104) == 15ULL && ram.Peek64(kTrapLog + 112) == (kSsVa + 0x300ULL) &&
        ram.Peek64(kResBase + 56) == 0xFACEFEED12345678ULL,
        "T8b: ordinary sd to SS page faulted cause=15 tval=0x%llx & left RAM untouched (got cause=%llu tval=0x%llx)",
        (unsigned long long)(kSsVa + 0x300ULL),
        (unsigned long long)ram.Peek64(kTrapLog + 104), (unsigned long long)ram.Peek64(kTrapLog + 112));
  CHECK(ram.Peek64(kTrapLog + 136) == 15ULL && ram.Peek64(kTrapLog + 144) == (kNormVa + 0xF8ULL),
        "T8b: sspush on normal RW page faulted cause=15 tval=0x%llx (got cause=%llu tval=0x%llx)",
        (unsigned long long)(kNormVa + 0xF8ULL),
        (unsigned long long)ram.Peek64(kTrapLog + 136), (unsigned long long)ram.Peek64(kTrapLog + 144));
  CHECK(ram.Peek64(kTrapLog + 168) == 15ULL && ram.Peek64(kTrapLog + 176) == (kNormVa + 0x100ULL),
        "T8b: sspopchk on normal RW page faulted cause=15 tval=0x%llx (got cause=%llu tval=0x%llx)",
        (unsigned long long)(kNormVa + 0x100ULL),
        (unsigned long long)ram.Peek64(kTrapLog + 168), (unsigned long long)ram.Peek64(kTrapLog + 176));
  CHECK(ram.Peek64(kTrapLog + 200) == 15ULL && ram.Peek64(kTrapLog + 208) == (kNormVa + 0x200ULL),
        "T8b: ssamoswap.d on normal RW page faulted cause=15 tval=0x%llx (got cause=%llu tval=0x%llx)",
        (unsigned long long)(kNormVa + 0x200ULL),
        (unsigned long long)ram.Peek64(kTrapLog + 200), (unsigned long long)ram.Peek64(kTrapLog + 208));
}

// ============================================================================
// T9 (Wave 23 P0-2C): Zicfilp Synchronous Trap `mstatus.MPELP` (bit 41) &
//     `sstatus.SPELP` (bit 23) Preservation Across Page Fault -> `mret`/`sret`
// ============================================================================
void TestT9_P0_2c_ZicfilpSyncTrapPelp(CoreHarness& h) {
  std::printf("=== T9 (P0-2C): Zicfilp Sync-Trap mstatus.MPELP & sstatus.SPELP Preservation ===\n");
  SparseBusMem ram;

  const uint64_t kL3          = 0x80100000ULL;
  const uint64_t kL2          = 0x80101000ULL;
  const uint64_t kL1          = 0x80102000ULL;
  const uint64_t kL0          = 0x80103000ULL;
  const uint64_t kT9TrapM     = 0x80004000ULL;
  const uint64_t kSCodePa     = 0x80020000ULL;
  const uint64_t kSCodeB      = 0x80021000ULL;
  const uint64_t kT9TrapS     = 0x80022000ULL;
  const uint64_t kLpadPg1Va   = 0x80030000ULL; // Initially UNMAPPED! Starts with LPAD 0x54321
  const uint64_t kLpadPg2Va   = 0x80031000ULL; // Initially UNMAPPED! NO LPAD (plain addi!)
  const uint64_t kUCodePa     = 0x80032000ULL; // U-mode caller for Part B (delegated to S-mode)
  const uint64_t kULpadBadVa  = 0x80034000ULL; // Initially UNMAPPED! U-mode target with NO LPAD!

  // Map active pages; intentionally LEAVE kLpadPg1Va, kLpadPg2Va, kULpadBadVa UNMAPPED!
  MapSv48_4k(&ram, kL3, kL2, kL1, kL0, kSCodePa, kSCodePa, PTE_V | PTE_R | PTE_X | PTE_A | PTE_D);
  MapSv48_4k(&ram, kL3, kL2, kL1, kL0, kSCodeB,  kSCodeB,  PTE_V | PTE_R | PTE_X | PTE_A | PTE_D);
  MapSv48_4k(&ram, kL3, kL2, kL1, kL0, kT9TrapS, kT9TrapS, PTE_V | PTE_R | PTE_X | PTE_A | PTE_D);
  MapSv48_4k(&ram, kL3, kL2, kL1, kL0, kResBase, kResBase, PTE_V | PTE_R | PTE_W | PTE_A | PTE_D);
  MapSv48_4k(&ram, kL3, kL2, kL1, kL0, kUCodePa, kUCodePa, PTE_V | PTE_R | PTE_X | PTE_U | PTE_A | PTE_D);
  // Also map L0 page table itself RW in S-mode so kT9TrapS can dynamically map kULpadBadVa!
  // Note: 0x80103000 has vpn3=0, vpn2=2, vpn1=0, vpn0=0x103 -> same kL3/kL2/kL1/kL0!
  MapSv48_4k(&ram, kL3, kL2, kL1, kL0, kL0,      kL0,      PTE_V | PTE_R | PTE_W | PTE_A | PTE_D);

  // Target 1 (kLpadPg1Va): valid LPAD 0x54321
  {
    Asm t1{&ram, kLpadPg1Va};
    t1.W(Lpad(0x54321u));
    t1.W(Addi(15, 0, 0x5A));
    t1.W(Jalr(0, 1, 0));
  }
  // Target 2 (kLpadPg2Va): NO LPAD -> MUST trap cause=18, tval=2 after mret restores MPELP=1!
  {
    Asm t2{&ram, kLpadPg2Va};
    t2.W(Addi(16, 0, 0x7B));
    t2.W(Lpad(0));
    t2.W(Jalr(0, 1, 0));
  }
  // Target 3 (kULpadBadVa): U-mode NO LPAD -> MUST trap scause=18, stval=2 after sret restores SPELP=1!
  {
    Asm t3{&ram, kULpadBadVa};
    t3.W(Addi(17, 0, 0x6C));
    t3.W(Lpad(0));
    t3.W(Jalr(0, 1, 0));
  }

  // Custom M-mode trap handler at kT9TrapM:
  //   - mcause 8/9: return to M-mode at x27
  //   - logs {mcause, mtval, mepc, mstatus} at kTrapLog + 8 + slot*32 (cnt at kTrapLog+0)
  //   - mcause == 12: maps mtval (S-mode RX) into kL0, sfence.vma, MRET to SAME mepc (restoring MPELP!)
  //   - mcause == 18: advances mepc += 4 (lands on Lpad(0)), MRET
  {
    Asm tm{&ram, kT9TrapM};
    tm.W(Csrrs(29, CSR_MCAUSE, 0));
    tm.W(Addi(30, 0, 8));
    const uint64_t br_u = tm.pc; tm.W(Nop());
    tm.W(Addi(30, 0, 9));
    const uint64_t br_s = tm.pc; tm.W(Nop());
    const uint64_t br_log = tm.pc; tm.W(Nop());

    const uint64_t lbl_ret_m = tm.pc;
    tm.W(Csrrw(0, CSR_MEPC, 27));
    tm.Li32(30, 0x1800);
    tm.W(Csrrs(0, CSR_MSTATUS, 30)); // MPP = M
    tm.W(Mret());

    const uint64_t lbl_log = tm.pc;
    ram.Write32(br_u,   Beq(29, 30, static_cast<int32_t>(lbl_ret_m - br_u)));
    ram.Write32(br_s,   Beq(29, 30, static_cast<int32_t>(lbl_ret_m - br_s)));
    ram.Write32(br_log, Jal(0,      static_cast<int32_t>(lbl_log   - br_log)));

    // Log {mcause, mtval, mepc, mstatus} (stride 32B, clamped to 32 slots so kResBase is safe)
    tm.Li(28, kTrapLog);
    tm.W(Ld(30, 28, 0));      // idx
    tm.Li32(31, 0x1Fu);
    tm.W(And(31, 30, 31));    // idx & 31
    tm.W(Slli(31, 31, 5));    // (idx & 31) * 32
    tm.W(Add(31, 28, 31));
    tm.W(Sd(29, 31, 8));      // [8]  = mcause
    tm.W(Csrrs(28, CSR_MTVAL, 0));
    tm.W(Sd(28, 31, 16));     // [16] = mtval
    tm.W(Csrrs(28, CSR_MEPC, 0));
    tm.W(Sd(28, 31, 24));     // [24] = mepc
    tm.W(Csrrs(28, CSR_MSTATUS, 0));
    tm.W(Sd(28, 31, 32));     // [32] = mstatus (bit 41 = MPELP!)
    tm.Li(28, kTrapLog);
    tm.W(Addi(30, 30, 1));
    tm.W(Sd(30, 28, 0));      // cnt++

    // If mcause == 12: map page at mtval -> PA=mtval (V|R|X|A|D), sfence.vma, MRET to SAME mepc!
    tm.W(Addi(30, 0, 12));
    const uint64_t br_not12 = tm.pc; tm.W(Nop());
    tm.W(Csrrs(28, CSR_MTVAL, 0)); // mtval = page VA == PA
    tm.W(Srli(29, 28, 12));        // PPN
    tm.W(Slli(30, 29, 10));        // PPN << 10
    tm.Li32(31, static_cast<uint32_t>(PTE_V | PTE_R | PTE_X | PTE_A | PTE_D));
    tm.W(Or(30, 30, 31));          // PTE value
    tm.Li32(31, 0x1FFu);
    tm.W(And(29, 29, 31));         // vpn0
    tm.W(Slli(29, 29, 3));         // vpn0 * 8
    tm.Li(28, kL0);
    tm.W(Add(28, 28, 29));
    tm.W(Sd(30, 28, 0));           // Write L0 PTE (exercises P0-1 dirty-L1D I-PTW coherence too!)
    tm.W(SfenceVma(0, 0));
    tm.W(Mret());

    // Else (mcause == 18): advance mepc += 4 (lands on Lpad(0)) and MRET!
    const uint64_t lbl_skip = tm.pc;
    ram.Write32(br_not12, Bne(29, 30, static_cast<int32_t>(lbl_skip - br_not12)));
    tm.W(Csrrs(28, CSR_MEPC, 0));
    tm.W(Addi(28, 28, 4));
    tm.W(Csrrw(0, CSR_MEPC, 28));
    tm.W(Mret());
  }

  // Custom S-mode trap handler at kT9TrapS (for Part B delegated U-mode sync traps):
  //   - logs {scause, stval, sepc, sstatus} at kResBase + 64 + idx*32 (cnt at kResBase + 56)
  //   - scause == 12: maps stval (V|R|X|U|A|D) into kL0, sfence.vma, SRET to SAME sepc (restoring SPELP!)
  //   - scause == 18: advances sepc += 4 (lands on Lpad(0)), SRET
  {
    Asm ts{&ram, kT9TrapS};
    ts.W(Csrrs(29, CSR_SCAUSE, 0));
    ts.W(Ld(30, 20, 56));          // idx = kResBase[56]
    ts.W(Slli(31, 30, 5));         // idx * 32
    ts.W(Add(31, 20, 31));
    ts.W(Sd(29, 31, 64));          // [64] = scause
    ts.W(Csrrs(28, CSR_STVAL, 0));
    ts.W(Sd(28, 31, 72));          // [72] = stval
    ts.W(Csrrs(28, CSR_SEPC, 0));
    ts.W(Sd(28, 31, 80));          // [80] = sepc
    ts.W(Csrrs(28, CSR_SSTATUS, 0));
    ts.W(Sd(28, 31, 88));          // [88] = sstatus (bit 23 = SPELP!)
    ts.W(Addi(30, 30, 1));
    ts.W(Sd(30, 20, 56));          // cnt++

    ts.W(Addi(30, 0, 12));
    const uint64_t br_s_not12 = ts.pc; ts.W(Nop());
    ts.W(Csrrs(28, CSR_STVAL, 0));
    ts.W(Srli(29, 28, 12));
    ts.W(Slli(30, 29, 10));
    ts.Li32(31, static_cast<uint32_t>(PTE_V | PTE_R | PTE_X | PTE_U | PTE_A | PTE_D));
    ts.W(Or(30, 30, 31));
    ts.Li32(31, 0x1FFu);
    ts.W(And(29, 29, 31));
    ts.W(Slli(29, 29, 3));
    ts.Li(28, kL0);
    ts.W(Add(28, 28, 29));
    ts.W(Sd(30, 28, 0));
    ts.W(SfenceVma(0, 0));
    ts.W(Sret());

    const uint64_t lbl_s_skip = ts.pc;
    ram.Write32(br_s_not12, Bne(29, 30, static_cast<int32_t>(lbl_s_skip - br_s_not12)));
    ts.W(Csrrs(28, CSR_SEPC, 0));
    ts.W(Addi(28, 28, 4));
    ts.W(Csrrw(0, CSR_SEPC, 28));
    ts.W(Sret());
  }

  // S-mode Part A: indirect calls to unmapped kLpadPg1Va (LPAD) & kLpadPg2Va (no LPAD)
  {
    Asm sa{&ram, kSCodePa};
    sa.W(Addi(15, 0, 0));
    sa.W(Addi(16, 0, 0));
    sa.W(Lui(7, 0x54321u));
    sa.Li(6, kLpadPg1Va);
    sa.W(Jalr(1, 6, 0)); // Sets ELP=1 -> sync cause=12 -> M-mode maps & mret restores ELP=1 -> LPAD passes!
    sa.Li(6, kLpadPg2Va);
    sa.W(Jalr(1, 6, 0)); // Sets ELP=1 -> sync cause=12 -> M-mode maps & mret restores ELP=1 -> cause=18/tval=2!
    sa.W(Sd(15, 20, 0)); // [0] = 0x5A
    sa.W(Sd(16, 20, 8)); // [8] = 0 (skipped Addi!)
    sa.W(Ecall());
  }

  // S-mode Part B launcher: sets stvec=kT9TrapS, senvcfg.LPE=1, enters U-mode at kUCodePa
  {
    Asm sb{&ram, kSCodeB};
    sb.W(Addi(17, 0, 0));
    sb.Li(10, kT9TrapS);
    sb.W(Csrrw(0, CSR_STVEC, 10));
    sb.Li32(10, 1u << 2); // senvcfg.LPE = 1 (U-mode Zicfilp enabled!)
    sb.W(Csrrw(0, CSR_SENVCFG, 10));
    sb.Li(10, kUCodePa);
    sb.W(Csrrw(0, CSR_SEPC, 10));
    sb.Li32(10, 1u << 8); // clear SPP -> U-mode
    sb.W(Csrrc(0, CSR_SSTATUS, 10));
    sb.W(Sret());
  }

  // U-mode Part B: indirect call to unmapped non-LPAD kULpadBadVa -> delegated to S-mode!
  {
    Asm u{&ram, kUCodePa};
    u.Li(6, kULpadBadVa);
    u.W(Jalr(1, 6, 0)); // Sets ELP=1 -> sync scause=12 -> S-mode maps & sret restores ELP=1 -> scause=18/stval=2!
    u.W(Ecall());       // cause=8 (not delegated -> returns to M-mode at x27!)
  }

  Asm m{&ram, kProgM};
  m.Li(10, kT9TrapM);
  m.W(Csrrw(0, CSR_MTVEC, 10));
  m.W(Csrrw(0, CSR_MEDELEG, 0)); // Part A: M-mode catches cause=12 & cause=18
  EmitPmpAllowAll(m);
  m.Li(20, kResBase);
  m.Li32(10, 1u << 2); // menvcfg.LPE = 1 (S-mode Zicfilp enabled!)
  m.W(Csrrw(0, CSR_MENVCFG, 10));
  m.Li(10, (9ULL << 60) | (kL3 >> 12)); // Sv48
  m.W(Csrrw(0, CSR_SATP, 10));
  m.W(SfenceVma(0, 0));
  EmitEnterS(m, kSCodePa, 0x80000400ULL);

  // Part B: delegate cause=12 & cause=18 to S-mode, allow S-mode senvcfg (mstateen0.ENVCFG=1)!
  {
    Asm m2{&ram, 0x80000400ULL};
    m2.Li(10, 1ULL << 62); // mstateen0.ENVCFG = 1
    m2.W(Csrrs(0, CSR_MSTATEEN0, 10));
    m2.Li(10, (1ULL << 12) | (1ULL << 18));
    m2.W(Csrrw(0, CSR_MEDELEG, 10));
    EmitEnterS(m2, kSCodeB, 0x80000600ULL);
  }
  {
    Asm m3{&ram, 0x80000600ULL};
    m3.W(Sd(17, 20, 16)); // [16] = x17 (must stay 0!)
    m3.ExitToHost(1);
  }

  RunOpts opt{};
  opt.cache_en = true;
  const RunResult r = h.Run(&ram, opt);
  CHECK(r.halted_ok, "T9 completed without timeout (cycles=%llu)", (unsigned long long)r.cycles);
  CHECK(ram.Peek64(kTrapLog + 0) == 3ULL,
        "T9a: exact 3 M-mode traps (2x sync cause=12 + 1x cause=18; got %llu)",
        (unsigned long long)ram.Peek64(kTrapLog + 0));
  CHECK(ram.Peek64(kTrapLog + 8) == 12ULL && ram.Peek64(kTrapLog + 16) == kLpadPg1Va &&
        (((ram.Peek64(kTrapLog + 32) >> 41) & 1ULL) == 1ULL) &&
        ram.Peek64(kResBase + 0) == 0x5AULL,
        "T9a: sync cause=12 on LPAD page saved mstatus.MPELP=1 & mret passed LPAD (mpelp=%llu x15=0x%llx)",
        (unsigned long long)((ram.Peek64(kTrapLog + 32) >> 41) & 1ULL),
        (unsigned long long)ram.Peek64(kResBase + 0));
  CHECK(ram.Peek64(kTrapLog + 40) == 12ULL && ram.Peek64(kTrapLog + 48) == kLpadPg2Va &&
        (((ram.Peek64(kTrapLog + 64) >> 41) & 1ULL) == 1ULL),
        "T9a: sync cause=12 on non-LPAD page saved mstatus.MPELP=1 (mpelp=%llu)",
        (unsigned long long)((ram.Peek64(kTrapLog + 64) >> 41) & 1ULL));
  CHECK(ram.Peek64(kTrapLog + 72) == 18ULL && ram.Peek64(kTrapLog + 80) == 2ULL &&
        ram.Peek64(kTrapLog + 88) == kLpadPg2Va && ram.Peek64(kResBase + 8) == 0ULL,
        "T9a: mret restored ELP=1 from MPELP -> non-LPAD trapped cause=18 tval=2 (cause=%llu tval=%llu x16=%llu)",
        (unsigned long long)ram.Peek64(kTrapLog + 72),
        (unsigned long long)ram.Peek64(kTrapLog + 80),
        (unsigned long long)ram.Peek64(kResBase + 8));
  CHECK(ram.Peek64(kResBase + 56) == 2ULL,
        "T9b: exact 2 delegated S-mode traps (scause=12 + scause=18; got %llu)",
        (unsigned long long)ram.Peek64(kResBase + 56));
  CHECK(ram.Peek64(kResBase + 64) == 12ULL && ram.Peek64(kResBase + 72) == kULpadBadVa &&
        (((ram.Peek64(kResBase + 88) >> 23) & 1ULL) == 1ULL),
        "T9b: delegated sync scause=12 saved sstatus.SPELP=1 (spelp=%llu)",
        (unsigned long long)((ram.Peek64(kResBase + 88) >> 23) & 1ULL));
  CHECK(ram.Peek64(kResBase + 96) == 18ULL && ram.Peek64(kResBase + 104) == 2ULL &&
        ram.Peek64(kResBase + 112) == kULpadBadVa && ram.Peek64(kResBase + 16) == 0ULL,
        "T9b: sret restored ELP=1 from SPELP -> U-mode non-LPAD trapped scause=18 stval=2 (cause=%llu tval=%llu x17=%llu)",
        (unsigned long long)ram.Peek64(kResBase + 96),
        (unsigned long long)ram.Peek64(kResBase + 104),
        (unsigned long long)ram.Peek64(kResBase + 16));
}

// ============================================================================
// T10 (Wave 23 P1-6): Live `mosaic_aux6_rename` Speculative Read Ports
//      (Zero-CSR Back-to-Back `wr_aux6 -> rd_aux6` Carry/Borrow/Cmov/Branch
//       Chain + Real BPU Mispredict Rollback in Chimera VM Mode!)
// ============================================================================
void TestT10_P1_6_Aux6SpeculativeReadChainAndRollback(CoreHarness& h) {
  std::printf("=== T10 (P1-6): Live mosaic_aux6_rename Speculative Read Chain + Mispredict Rollback ===\n");
  SparseBusMem ram;
  EmitTrapHandler(&ram);

  auto DbtInsn = [](uint8_t op, uint8_t rd, uint8_t rs1, uint8_t rs2, int32_t imm32 = 0) -> uint64_t {
    const uint32_t w0 = static_cast<uint32_t>(op) |
                        (static_cast<uint32_t>(rd  & 0x3Fu) << 8)  |
                        (static_cast<uint32_t>(rs1 & 0x3Fu) << 16) |
                        (static_cast<uint32_t>(rs2 & 0x3Fu) << 24);
    return static_cast<uint64_t>(w0) | (static_cast<uint64_t>(static_cast<uint32_t>(imm32)) << 32);
  };

  const uint64_t kL3       = 0x80100000ULL;
  const uint64_t kL2       = 0x80101000ULL;
  const uint64_t kL1Lo     = 0x80102000ULL;
  const uint64_t kL0Guest  = 0x80103000ULL;
  const uint64_t kL1Hi     = 0x80105000ULL;
  const uint64_t kL0Hi     = 0x80106000ULL;
  const uint64_t kGuestVa  = 0x0000000000400000ULL;
  const uint64_t kGuestPa  = 0x0000000080030000ULL;
  const uint64_t kSCodePa  = 0x0000000080020000ULL;

  MapSv48_4k(&ram, kL3, kL2, kL1Lo, kL0Guest, kGuestVa, kGuestPa, PTE_V | PTE_R | PTE_X | PTE_U | PTE_A | PTE_D);
  MapSv48_4k(&ram, kL3, kL2, kL1Hi, kL0Hi,    kSCodePa, kSCodePa, PTE_V | PTE_R | PTE_X | PTE_A | PTE_D);
  MapSv48_4k(&ram, kL3, kL2, kL1Hi, kL0Hi,    kResBase, kResBase, PTE_V | PTE_R | PTE_W | PTE_A | PTE_D);

  // Guest DBT bytecode at kGuestVa + 0xF80..0xFFF (0x1000 unmapped -> clean cause=12 return!)
  // Inputs preloaded: x10=-1, x11=1, x12=10, x13=0, x14=0x1234, x23=0 (poison canary)
  uint64_t gp = kGuestPa + 0xF80ULL;
  auto EmitG = [&](uint64_t w64) { ram.Write64(gp, w64); gp += 8; };
  EmitG(DbtInsn(0x10, 15, 10, 11, 0)); // 0xF80: dbt_add_f  x15 = -1 + 1 = 0 -> C=1, Z=1
  EmitG(DbtInsn(0x02, 16, 12, 11, 0)); // 0xF88: dbt_add    x16 = 10 + 1 = 11 (non-flag -> preserves C=1, Z=1!)
  EmitG(DbtInsn(0x15, 17, 12, 13, 0)); // 0xF90: dbt_adc_f  x17 = 10 + 0 + C(1) = 11 -> C=0, Z=0
  EmitG(DbtInsn(0x15, 18, 12, 13, 0)); // 0xF98: dbt_adc_f  x18 = 10 + 0 + C(0) = 10 -> C=0, Z=0
  EmitG(DbtInsn(0x12, 19, 13, 11, 0)); // 0xFA0: dbt_sub_f  x19 = 0 - 1 = -1 -> C=1 (borrow!), Z=0
  EmitG(DbtInsn(0x16, 21, 12, 13, 0)); // 0xFA8: dbt_sbb_f  x21 = 10 - 0 - C(1) = 9 -> C=0, Z=0
  EmitG(DbtInsn(0x12, 22, 11, 11, 0)); // 0xFB0: dbt_sub_f  x22 = 1 - 1 = 0 -> Z=1, C=0
  EmitG(DbtInsn(0x17, 8,  14, 11, 0)); // 0xFB8: dbt_cmov_f x8  = (Z==1 ? 0 : x14) = 0! (rs2=x11=1!)
  EmitG(DbtInsn(0x12, 9,  12, 11, 0)); // 0xFC0: dbt_sub_f  x9  = 10 - 1 = 9 -> C=0, Z=0
  EmitG(DbtInsn(0x30, 0,  0,  0,  static_cast<int32_t>(kGuestVa + 0xFE8ULL))); // 0xFC8: dbt_br_cc_f (!Z -> TAKEN!)
  // Wrong-path speculative fallthrough (MUST be squashed & aux6 rolled back to C=0!):
  EmitG(DbtInsn(0x10, 23, 10, 12, 0)); // 0xFD0: dbt_add_f x23 = -1 + 10 = 9, C=1 (SQUASHED!)
  EmitG(DbtInsn(0x10, 23, 10, 12, 0)); // 0xFD8: dbt_add_f x23 = -1 + 10 = 9, C=1 (SQUASHED!)
  EmitG(DbtInsn(0x10, 23, 10, 12, 0)); // 0xFE0: dbt_add_f x23 = -1 + 10 = 9, C=1 (SQUASHED!)
  // Branch target 0xFE8: consumes rolled-back C=0 from 0xFC0!
  EmitG(DbtInsn(0x15, 24, 11, 11, 0)); // 0xFE8: dbt_adc_f x24 = 1 + 1 + C(0) = 2! (would be 3 if C=1 leaked!)
  EmitG(DbtInsn(0x12, 25, 11, 11, 0)); // 0xFF0: dbt_sub_f x25 = 1 - 1 = 0 -> Z=1
  EmitG(DbtInsn(0x30, 0,  0,  0,  static_cast<int32_t>(kGuestVa + 0xF80ULL))); // 0xFF8: dbt_br_cc_f (Z==1 -> NOT TAKEN!)
  // 0x1000: UNMAPPED -> cause=12 returns cleanly to M-mode!

  // S-mode launcher into Chimera VM U-mode at kGuestVa + 0xF80
  {
    Asm s{&ram, kSCodePa};
    s.W(Csrrw(0, CSR_SSYS_INTERCEPT, 0));
    s.Li32(10, (static_cast<uint32_t>(os_packs_data::dbt_pack::kModeVal) << 3) | 0x2u);
    s.W(Csrrw(0, CSR_SCFG_CHIMERA, 10));
    s.Li(10, 0xFFFFFFFFFFFFFFFFULL);
    s.Li32(11, 1);
    s.Li32(12, 10);
    s.Li32(13, 0);
    s.Li32(14, 0x1234u);
    s.Li32(23, 0);
    s.Li32(8, 0xBEEFu);
    s.W(Addi(26, 0, 1)); // Trap handler catches cross-page cause=12 & returns to M-mode!
    s.Li(5, kGuestVa + 0xF80ULL);
    s.W(Csrrw(0, CSR_SEPC, 5));
    s.Li32(5, 1u << 8); // SPP=0 -> U-mode
    s.W(Csrrc(0, CSR_SSTATUS, 5));
    s.W(Sret());
  }

  Asm m{&ram, kProgM};
  m.Li(10, kTrapM);
  m.W(Csrrw(0, CSR_MTVEC, 10));
  m.W(Csrrw(0, CSR_MEDELEG, 0));
  EmitPmpAllowAll(m);
  m.W(Addi(26, 0, 0));
  m.Li(20, kResBase);
  m.Li(10, (9ULL << 60) | (kL3 >> 12)); // Sv48
  m.W(Csrrw(0, CSR_SATP, 10));
  m.W(SfenceVma(0, 0));
  EmitEnterS(m, kSCodePa, 0x80000240ULL);

  {
    Asm m2{&ram, 0x80000240ULL};
    m2.W(Sd(15, 20, 0));   // [0]  = 0
    m2.W(Sd(16, 20, 8));   // [8]  = 11
    m2.W(Sd(17, 20, 16));  // [16] = 11 (adc with C=1!)
    m2.W(Sd(18, 20, 24));  // [24] = 10 (adc with C=0!)
    m2.W(Sd(19, 20, 32));  // [32] = -1ULL
    m2.W(Sd(21, 20, 40));  // [40] = 9 (sbb with borrow C=1!)
    m2.W(Sd(8,  20, 48));  // [48] = 0 (cmov_f zeroed on Z==1!)
    m2.W(Sd(23, 20, 56));  // [56] = 0 (wrong-path squashed!)
    m2.W(Sd(24, 20, 64));  // [64] = 2 (adc after mispredict rollback saw C=0!)
    m2.W(Sd(25, 20, 72));  // [72] = 0
    m2.W(Csrrw(0, CSR_SCFG_CHIMERA, 0));
    m2.ExitToHost(1);
  }

  RunOpts opt{};
  opt.load_dbt_pack = true;
  opt.cache_en      = true;
  opt.bpu_en        = true;
  opt.fast_fetch_en = true;
  const RunResult r = h.Run(&ram, opt);
  CHECK(r.halted_ok, "T10 completed without timeout (cycles=%llu commits=%llu)",
        (unsigned long long)r.cycles, (unsigned long long)r.commits);
  CHECK(ram.Peek64(kTrapLog + 0) == 1ULL && ram.Peek64(kTrapLog + 8) == 12ULL &&
        ram.Peek64(kTrapLog + 16) == (kGuestVa + 0x1000ULL),
        "T10: exact 1 cross-page exit cause=12 at 0x%llx (cnt=%llu cause=%llu tval=0x%llx)",
        (unsigned long long)(kGuestVa + 0x1000ULL),
        (unsigned long long)ram.Peek64(kTrapLog + 0),
        (unsigned long long)ram.Peek64(kTrapLog + 8),
        (unsigned long long)ram.Peek64(kTrapLog + 16));
  CHECK(ram.Peek64(kResBase + 0) == 0ULL && ram.Peek64(kResBase + 8) == 11ULL &&
        ram.Peek64(kResBase + 16) == 11ULL && ram.Peek64(kResBase + 24) == 10ULL,
        "T10: back-to-back speculative dbt_add_f -> non-flag -> dbt_adc_f(C=1)->dbt_adc_f(C=0) exact (17=%llu 18=%llu)",
        (unsigned long long)ram.Peek64(kResBase + 16), (unsigned long long)ram.Peek64(kResBase + 24));
  CHECK(ram.Peek64(kResBase + 32) == 0xFFFFFFFFFFFFFFFFULL && ram.Peek64(kResBase + 40) == 9ULL,
        "T10: speculative dbt_sub_f -> dbt_sbb_f borrow chain exact (x21=%llu)",
        (unsigned long long)ram.Peek64(kResBase + 40));
  CHECK(ram.Peek64(kResBase + 48) == 0ULL,
        "T10: speculative dbt_cmov_f consumed renamed Z=1 (x8=0x%llx)",
        (unsigned long long)ram.Peek64(kResBase + 48));
  CHECK(ram.Peek64(kResBase + 56) == 0ULL && ram.Peek64(kResBase + 64) == 2ULL && ram.Peek64(kResBase + 72) == 0ULL,
        "T10: speculative dbt_br_cc_f taken mispredict rolled back wrong-path C=1 -> x24=2, x23=0 (got x24=%llu x23=%llu)",
        (unsigned long long)ram.Peek64(kResBase + 64), (unsigned long long)ram.Peek64(kResBase + 56));
}

// ============================================================================
// T11 (Wave 23 P2-11): Paged Sv48 S-Mode Smepmp Defense-in-Depth with Live L1D
//      (Verifies st0/ep/l0 TLB Hit Paths Enforce Locked M-Only PMP Under MML=1!)
// ============================================================================
void TestT11_P2_11_SmepmpPagedDefenseInDepth(CoreHarness& h) {
  std::printf("=== T11 (P2-11): Paged Sv48 Smepmp Defense-in-Depth (cache_en=1, MML=1, MMWP=1) ===\n");
  SparseBusMem ram;
  EmitTrapHandler(&ram);

  const uint64_t kL3       = 0x80100000ULL;
  const uint64_t kL2       = 0x80101000ULL;
  const uint64_t kL1       = 0x80102000ULL;
  const uint64_t kL0       = 0x80103000ULL;
  const uint64_t kSCodePa  = 0x80020000ULL;
  const uint64_t kMOnlyPa  = 0x80030000ULL; // PMP3: L=1, R=1, W=1, X=0 -> M-ONLY under MML=1!
  const uint64_t kSuDataPa = 0x80031000ULL; // PMP4: L=0, R=1, W=1, X=0 -> S/U RW under MML=1!

  ram.Write64(kMOnlyPa,  0xDEAD0000BEEF1111ULL);
  ram.Write64(kSuDataPa, 0xCAFE2222BABE3333ULL);

  MapSv48_4k(&ram, kL3, kL2, kL1, kL0, kSCodePa,  kSCodePa,  PTE_V | PTE_R | PTE_X | PTE_A | PTE_D);
  MapSv48_4k(&ram, kL3, kL2, kL1, kL0, kMOnlyPa,  kMOnlyPa,  PTE_V | PTE_R | PTE_W | PTE_A | PTE_D);
  MapSv48_4k(&ram, kL3, kL2, kL1, kL0, kSuDataPa, kSuDataPa, PTE_V | PTE_R | PTE_W | PTE_A | PTE_D);

  // S-mode workload (Sv48 paged, cache_en=1, MML=1):
  //   - Allowed S/U RW page kSuDataPa succeeds (load -> store -> reload via L1D!)
  //   - Locked M-only page kMOnlyPa MUST trap cause=5 (ld) & cause=7 (sd) even though Sv48 PTE is RW!
  {
    Asm s{&ram, kSCodePa};
    s.Li(10, kSuDataPa);
    s.W(Ld(11, 10, 0));              // Allowed: 0xCAFE2222BABE3333
    s.Li(12, 0x1122334455667788ULL);
    s.W(Sd(12, 10, 0));              // Allowed write to S/U page
    s.W(Ld(13, 10, 0));              // Reload from L1D: 0x1122334455667788
    s.Li(10, kMOnlyPa);
    s.W(Addi(14, 0, 0));
    s.W(Ld(14, 10, 0));              // Trap #0: Load Access Fault (cause=5, mtval=kMOnlyPa)!
    s.W(Sd(12, 10, 0));              // Trap #1: Store Access Fault (cause=7, mtval=kMOnlyPa)!
    s.W(Ecall());
  }

  Asm m{&ram, kProgM};
  m.Li(10, kTrapM);
  m.W(Csrrw(0, CSR_MTVEC, 10));
  m.W(Csrrw(0, CSR_MEDELEG, 0));
  m.W(Addi(26, 0, 0));
  m.Li(20, kResBase);

  // Set RLB=1 while building W^X-compliant Smepmp entries:
  //   PMP0: TOR [0 .. 0x80005000)         L=1, RX (0x8D) -> M-mode code (kProgM, kTrapM)
  //   PMP1: TOR [0x80005000 .. 0x80020000) L=1, RW (0x8B) -> M-mode data (kToHost, kTrapLog, kResBase)
  //   PMP2: TOR [0x80020000 .. 0x80030000) L=0, RX (0x0D) -> S/U code (kSCodePa)
  //   PMP3: TOR [0x80030000 .. 0x80031000) L=1, RW (0x8B) -> Locked M-ONLY RW (kMOnlyPa)!
  //   PMP4: TOR [0x80031000 .. 0x80180000) L=0, RW (0x0B) -> S/U RW (kSuDataPa + Sv48 tables!)
  m.Li32(10, 0x4); // RLB=1
  m.W(Csrrw(0, CSR_MSECCFG, 10));
  m.Li(10, 0x80005000ULL >> 2); m.W(Csrrw(0, CSR_PMPADDR0, 10));
  m.Li(10, 0x80020000ULL >> 2); m.W(Csrrw(0, CSR_PMPADDR1, 10));
  m.Li(10, 0x80030000ULL >> 2); m.W(Csrrw(0, CSR_PMPADDR2, 10));
  m.Li(10, 0x80031000ULL >> 2); m.W(Csrrw(0, CSR_PMPADDR3, 10));
  m.Li(10, 0x80180000ULL >> 2); m.W(Csrrw(0, CSR_PMPADDR4, 10));
  m.Li(10, 0x0000000B8B0D8B8DULL); // pmp0=8D, pmp1=8B, pmp2=0D, pmp3=8B, pmp4=0B
  m.W(Csrrw(0, CSR_PMPCFG0, 10));

  // Warm kMOnlyPa into L1D from M-mode BEFORE entering S-mode!
  m.Li(10, kMOnlyPa);
  m.W(Ld(15, 10, 0));
  m.W(Sd(15, 20, 0)); // [0] = M-mode warm load (0xDEAD0000BEEF1111)

  // Activate MML=1, MMWP=1, RLB=0 (0x3) + Sv48!
  m.Li32(10, 0x3);
  m.W(Csrrw(0, CSR_MSECCFG, 10));
  m.Li(10, (9ULL << 60) | (kL3 >> 12));
  m.W(Csrrw(0, CSR_SATP, 10));
  m.W(SfenceVma(0, 0));
  EmitEnterS(m, kSCodePa, 0x800002C0ULL);

  {
    Asm m2{&ram, 0x800002C0ULL};
    m2.W(Sd(11, 20, 8));  // [8]  = S-mode read kSuDataPa (0xCAFE2222BABE3333)
    m2.W(Sd(13, 20, 16)); // [16] = S-mode reload kSuDataPa (0x1122334455667788)
    m2.W(Sd(14, 20, 24)); // [24] = x14 (must remain 0!)
    m2.Li(10, kMOnlyPa);
    m2.W(Ld(15, 10, 0));
    m2.W(Sd(15, 20, 32)); // [32] = kMOnlyPa still 0xDEAD0000BEEF1111!
    m2.ExitToHost(1);
  }

  RunOpts opt{};
  opt.cache_en = true;
  const RunResult r = h.Run(&ram, opt);
  CHECK(r.halted_ok, "T11 completed without timeout (cycles=%llu)", (unsigned long long)r.cycles);
  CHECK(ram.Peek64(kResBase + 0) == 0xDEAD0000BEEF1111ULL &&
        ram.Peek64(kResBase + 8) == 0xCAFE2222BABE3333ULL &&
        ram.Peek64(kResBase + 16) == 0x1122334455667788ULL,
        "T11: M-mode warmed kMOnlyPa & paged S-mode RW to kSuDataPa succeeded with L1D ON");
  CHECK(ram.Peek64(kTrapLog + 0) == 2ULL,
        "T11: exact 2 paged Smepmp access-fault traps recorded (got %llu)",
        (unsigned long long)ram.Peek64(kTrapLog + 0));
  CHECK(ram.Peek64(kTrapLog + 8) == 5ULL && ram.Peek64(kTrapLog + 16) == kMOnlyPa &&
        ram.Peek64(kResBase + 24) == 0ULL,
        "T11: paged S-mode ld to locked M-only PA trapped cause=5 (cause=%llu tval=0x%llx x14=0x%llx)",
        (unsigned long long)ram.Peek64(kTrapLog + 8),
        (unsigned long long)ram.Peek64(kTrapLog + 16),
        (unsigned long long)ram.Peek64(kResBase + 24));
  CHECK(ram.Peek64(kTrapLog + 40) == 7ULL && ram.Peek64(kTrapLog + 48) == kMOnlyPa &&
        ram.Peek64(kResBase + 32) == 0xDEAD0000BEEF1111ULL,
        "T11: paged S-mode sd to locked M-only PA trapped cause=7 & left RAM untouched (cause=%llu tval=0x%llx)",
        (unsigned long long)ram.Peek64(kTrapLog + 40),
        (unsigned long long)ram.Peek64(kTrapLog + 48));
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  CoreHarness harness;
  TestT1_HybridVirtTlbHfence(harness);
  TestT2_SvaduVsSvade(harness);
  TestT3_Smepmp(harness);
  TestT4_ZkrZvkngZicfi(harness);
  TestT5_ChimeraVmAux6Csrs(harness);
  TestT6_Sv48UncachedMmioNoFence(harness);
  TestT7_P0_1_SvaduDirtyL1dCoherence(harness);
  TestT8_P0_2_ZicfissBarePmpAndPagedPteSs(harness);
  TestT9_P0_2c_ZicfilpSyncTrapPelp(harness);
  TestT10_P1_6_Aux6SpeculativeReadChainAndRollback(harness);
  TestT11_P2_11_SmepmpPagedDefenseInDepth(harness);

  std::printf("\n===========================================================\n");
  std::printf("tb_w22_core_fullstack: %d PASS, %d FAIL\n", g_pass, g_fail);
  std::printf("===========================================================\n");
  return (g_fail == 0) ? 0 : 1;
}
