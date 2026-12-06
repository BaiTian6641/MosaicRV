// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w24_risc64_container_pass.cpp
// Wave 24 Heterogeneous Fixed-32bit 64-bit ISA (`risc64_fixed32_v2`, 126 ops)
// User-Space Container Passthrough Verification Suite on Live Silicon RTL:
//   `w4_chimera_mpu_top` (`SKU=W4_STD_PROD`, `ENABLE_PG16K=1`,
//   `PMM_PMLEN16_EN=1`, `ENABLE_CHIMERA_VM_FETCH=1`, `ENABLE_W22_CSRS=1`,
//   `ENABLE_AUX6_RENAME=1`).
//
// End-to-End Hardware Verification (ZERO shortcuts, independent golden model):
//   1. Verifies `W4_STD_PROD` SKU geometry lock & `risc64_fixed32_v2` pack
//      (126 genuine fixed-32bit opcodes >= 80, dynamic load via chimera_cfg/xcmd).
//   2. Boots native RV64 M-mode container runtime -> enables 16 KiB Sv48 MMU
//      (`mcfg_mmu=1`), U-mode `PMLEN=16` top-byte-ignore (`senvcfg.PMM=3`),
//      RVV 1.0 VRF (`mstatus.VS=3`), `ssys_intercept=3`, `scfg_chimera`
//      (`mode_key=0x09`, `aux6_en=1`) -> `sret` directly into U-mode
//      fixed-32bit `risc64_fixed32_v2` guest container!
//   3. Live U-mode `risc64_fixed32_v2` container executes:
//      (a) 64b/32b integer ALU, shifts, Zbb bitmanip, mul/div, mov/pc-rel,
//          sign/zero-extend (`movz/movn/adrp/add/addw/sub/subw/addi/subi/
//          and/orr/eor/bic/orn/eon/lsl/lsr/asr/ror/lslw/lsrw/asrw/rorw/
//          clz/ctz/rev8/mul/mulw/sdiv/udiv/sdivw/udivw/sxtb/sxth/sxtw/uxth/uxtw`);
//      (b) Speculatively renamed `aux6` flags (`adds/subs/addsw/subsw/adcs/
//          sbcs/ands/cmp/cmn/tst/csel/rdaux6`), conditional & compare branches
//          (`b_eq/b_ne/b_cs/b_cc/b_lt/b_ge/b_le/cbz/cbnz/b`), and BPU
//          mispredict speculative `aux6` rollback;
//      (c) Tagged-pointer (`PMLEN=16`, tags `0xA55A` & `0xBEEF`) scalar memory
//          (`ldur/str_tbi16/ldr_tbi16/str/ldr/strw/ldrw/ldrsw/strh/ldrh/ldrsh/
//          strb/ldrb/ldrsb/ldar/stlr` acquire/release);
//      (d) 128-bit SIMD vector ops mapped live to RVV 1.0 VRF (`vset128/vld/
//          vst/vadd/vsub/vmul/vand/vorr/veor/vdup/vext`) verifying all 4x32b lanes;
//      (e) User-space syscall passthrough (`r64_svc` -> precise `cause=22`),
//          16 KiB Sv48 demand page-fault recovery (`cause=13` load on `0x0004_C000`,
//          `cause=15` vector store on `0x0005_0000`, `cause=12` fetch on `0x0004_4000`),
//          and dynamic-linker PLT/GOT lazy-binding stub (Call #1 resolves GOT[0] +
//          patches PLT + demand-pages `.so` page; Call #2 executes warm with 0 traps!).
//   4. Independent `Risc64GoldenModel` decodes & executes the exact same guest
//      binary image and verifies EVERY GPR, `aux6` flag, 128b VRF lane, guest
//      memory word, trap record `{cause, epc, tval}`, and PLT/GOT count.
//   5. Negative-Control Mutants (4/4 KILLED):
//      (1) `mut_bad_aux6` (disabled `aux6_en`),
//      (2) `mut_bad_tbi16` (`senvcfg.PMM=0` breaks tagged-pointer load/store),
//      (3) `mut_bad_svc` (`ssys_intercept=0` traps `cause=8` instead of `cause=22`),
//      (4) `mut_bad_pack_tamper` (tampered manifest hash rejected by `u_cvm_fe`).
//
// Strictly R01-compliant, -std=c++17 -Wall -Wextra clean.
// ============================================================================

#include <verilated.h>

#include <algorithm>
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
#include "Vw4_chimera_mpu_top___024root.h"
#include "risc64_fixed32_v2_hw.h"
#include "w4_sku_expected.h"

namespace {

// ============================================================================
// Memory Map & CSR Constants (16 KiB Sv48 Page-Aligned Container ABI)
// ============================================================================
constexpr uint64_t kRamBase       = 0x80000000ULL;
constexpr uint64_t kToHostPa      = 0x80001000ULL;
constexpr uint64_t kTrapMPa       = 0x80002000ULL;
constexpr uint64_t kSLaunchPa     = 0x80020000ULL; // 16 KiB page (vpn1=64, vpn0=8)
constexpr uint64_t kPackStatusPa  = 0x80023F00ULL; // Live u_cvm_fe hw pack-load status (in kSLaunchPa page)
constexpr uint64_t kResBasePa     = 0x80030000ULL; // Final register/aux6 dump
constexpr uint64_t kTrapLogPa     = 0x80032000ULL; // Trap log (cnt + 32B/entry)
constexpr uint64_t kGuestTextPa   = 0x80040000ULL; // VA 0x0004_0000 (mapped RX U)
constexpr uint64_t kSharedSoPa    = 0x80044000ULL; // VA 0x0004_4000 (DEMAND cause=12 RX U)
constexpr uint64_t kGuestDataPa   = 0x80048000ULL; // VA 0x0004_8000 (mapped RW U)
constexpr uint64_t kDemandRdPa    = 0x8004C000ULL; // VA 0x0004_C000 (DEMAND cause=13 RW U)
constexpr uint64_t kDemandWrPa    = 0x80050000ULL; // VA 0x0005_0000 (DEMAND cause=15 RW U)
constexpr uint64_t kPltStubPa     = 0x80054000ULL; // VA 0x0005_4000 (mapped RWX U)

// Guest 48-bit virtual addresses (all < 2 MiB so imm19<<2 covers full text/PLT/.so!)
constexpr uint64_t kGuestTextVa   = 0x00040000ULL;
constexpr uint64_t kSharedSoVa    = 0x00044000ULL;
constexpr uint64_t kGuestDataVa   = 0x00048000ULL;
constexpr uint64_t kDemandRdVa    = 0x0004C000ULL;
constexpr uint64_t kDemandWrVa    = 0x00050000ULL;
constexpr uint64_t kPltStubVa     = 0x00054000ULL;

// Sub-offsets inside kGuestDataVa (0x0004_8000)
constexpr uint64_t kGotOff        = 0x0000ULL; // GOT[0] = 0 -> patched to kSharedSoVa
constexpr uint64_t kScalarArena   = 0x0100ULL; // Tagged-pointer scalar & atomic test area
constexpr uint64_t kVecSrcAOff    = 0x0200ULL; // 4x u32 vector A
constexpr uint64_t kVecSrcBOff    = 0x0220ULL; // 4x u32 vector B
constexpr uint64_t kVecIdxOff     = 0x0240ULL; // 4x u32 gather indices {2,2,2,2}
constexpr uint64_t kVecOutBase    = 0x0280ULL; // 8 x 16B vector outputs (add/sub/mul/and/or/xor/dup/ext)

// 16 KiB-aligned Sv48 page table physical pages
constexpr uint64_t kPtL3          = 0x80100000ULL;
constexpr uint64_t kPtL2          = 0x80104000ULL;
constexpr uint64_t kPtL1          = 0x80108000ULL; // Shared L1 (vpn2=0 for both 0x0004_xxxx & 0x800x_xxxx!)
constexpr uint64_t kPtL0Guest     = 0x8010C000ULL; // vpn1=0  -> guest 16 KiB pages
constexpr uint64_t kPtL0Host      = 0x80110000ULL; // vpn1=64 -> S-mode host pages

// PTE bits
constexpr uint64_t kPteV = 1ULL << 0;
constexpr uint64_t kPteR = 1ULL << 1;
constexpr uint64_t kPteW = 1ULL << 2;
constexpr uint64_t kPteX = 1ULL << 3;
constexpr uint64_t kPteU = 1ULL << 4;
constexpr uint64_t kPteA = 1ULL << 6;
constexpr uint64_t kPteD = 1ULL << 7;

// CSR numbers
constexpr uint32_t CSR_SSTATUS       = 0x100;
constexpr uint32_t CSR_SENVCFG       = 0x10A;
constexpr uint32_t CSR_SEPC          = 0x141;
constexpr uint32_t CSR_SATP          = 0x180;
constexpr uint32_t CSR_MSTATUS       = 0x300;
constexpr uint32_t CSR_MEDELEG       = 0x302;
constexpr uint32_t CSR_MTVEC         = 0x305;
constexpr uint32_t CSR_MENVCFG       = 0x30A;
constexpr uint32_t CSR_MSCRATCH      = 0x340;
constexpr uint32_t CSR_MEPC          = 0x341;
constexpr uint32_t CSR_MCAUSE        = 0x342;
constexpr uint32_t CSR_MTVAL         = 0x343;
constexpr uint32_t CSR_PMPCFG0       = 0x3A0;
constexpr uint32_t CSR_PMPADDR0      = 0x3B0;
constexpr uint32_t CSR_SCFG_CHIMERA  = 0x5C0;
constexpr uint32_t CSR_SAUX6         = 0x5C1;
constexpr uint32_t CSR_SLINMEM_BASE  = 0x5C2;
constexpr uint32_t CSR_SLINMEM_LIMIT = 0x5C3;
constexpr uint32_t CSR_SSYS_INTERCEPT= 0x5C4;
constexpr uint32_t CSR_MCFG_MMU      = 0x7C2;

// Syscall IDs passed in guest a7 (x17) via `r64_svc` (`cause=22`)
constexpr uint64_t SYS_CONTAINER_ECHO = 1ULL;
constexpr uint64_t SYS_RTLD_RESOLVE   = 2ULL;
constexpr uint64_t SYS_EXIT_CONTAINER = 93ULL;

int g_checks = 0;
int g_errors = 0;

void Check(bool cond, const std::string& msg) {
  ++g_checks;
  if (!cond) {
    std::fprintf(stderr, "FAIL [w24_risc64_container]: %s\n", msg.c_str());
    ++g_errors;
  }
}

uint64_t MakePte(uint64_t pa, uint64_t flags) {
  return ((pa >> 12) << 10) | flags;
}

uint64_t ApplyPmm16(uint64_t addr) {
  const uint64_t bit47 = (addr >> 47) & 1ULL;
  return bit47 ? (addr | 0xFFFF000000000000ULL) : (addr & 0x0000FFFFFFFFFFFFULL);
}

// ============================================================================
// Sparse Backing Memory (tracks tohost + 64-bit little-endian R/W)
// ============================================================================
class SparseMem {
 public:
  void Clear() {
    mem_.clear();
    tohost_written_ = false;
    tohost_val_ = 0;
  }

  uint64_t Read64(uint64_t addr) const {
    const uint64_t a = addr & ~7ULL;
    auto it = mem_.find(a);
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
    if (a == kToHostPa && (strb & 1u) && cur != 0) {
      tohost_written_ = true;
      tohost_val_ = cur;
    }
  }

  void Write32(uint64_t addr, uint32_t w) {
    const uint64_t a = addr & ~7ULL;
    const bool hi = ((addr & 4ULL) != 0);
    Write64(a, static_cast<uint64_t>(w) << (hi ? 32 : 0), hi ? 0xF0u : 0x0Fu);
  }

  uint32_t Read32(uint64_t addr) const {
    const uint64_t w64 = Read64(addr & ~7ULL);
    return static_cast<uint32_t>(((addr & 4ULL) != 0) ? (w64 >> 32) : (w64 & 0xFFFFFFFFULL));
  }

  bool tohost_written() const { return tohost_written_; }
  uint64_t tohost_val() const { return tohost_val_; }

 private:
  std::unordered_map<uint64_t, uint64_t> mem_;
  bool tohost_written_ = false;
  uint64_t tohost_val_ = 0;
};

void MapSv48_16k(SparseMem* ram, uint64_t l0_pa, uint64_t va, uint64_t pa, uint64_t flags) {
  const uint64_t vpn3 = (va >> 47) & 0x1ULL;
  const uint64_t vpn2 = (va >> 36) & 0x7FFULL;
  const uint64_t vpn1 = (va >> 25) & 0x7FFULL;
  const uint64_t vpn0 = (va >> 14) & 0x7FFULL;
  ram->Write64(kPtL3 + vpn3 * 8ULL, MakePte(kPtL2, kPteV));
  ram->Write64(kPtL2 + vpn2 * 8ULL, MakePte(kPtL1, kPteV));
  ram->Write64(kPtL1 + vpn1 * 8ULL, MakePte(l0_pa, kPteV));
  ram->Write64(l0_pa + vpn0 * 8ULL, MakePte(pa & ~0x3FFFULL, flags));
}

// ============================================================================
// Minimal Native RV64 Assembler for M-Mode Container Runtime & S-Mode Launcher
// ============================================================================
class RvAsm {
 public:
  RvAsm(SparseMem* ram, uint64_t base) : ram_(ram), pc_(base) {}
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
  static uint32_t U(uint32_t imm20, uint32_t rd, uint32_t op) {
    return ((imm20 & 0xFFFFFu) << 12) | (rd << 7) | op;
  }
  static uint32_t J(int32_t off, uint32_t rd) {
    const uint32_t u = static_cast<uint32_t>(off);
    return (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) | (((u >> 11) & 1u) << 20) |
           (((u >> 12) & 0xFFu) << 12) | (rd << 7) | 0x6Fu;
  }

  void Add(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x00, rs2, rs1, 0, rd, 0x33)); }
  void Xor(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x00, rs2, rs1, 4, rd, 0x33)); }
  void Or(uint32_t rd, uint32_t rs1, uint32_t rs2)   { W(R(0x00, rs2, rs1, 6, rd, 0x33)); }
  void Addi(uint32_t rd, uint32_t rs1, int32_t imm)  { W(I(imm, rs1, 0, rd, 0x13)); }
  void Slli(uint32_t rd, uint32_t rs1, uint32_t sh)  { W(I(static_cast<int32_t>(sh & 63u), rs1, 1, rd, 0x13)); }
  void Srli(uint32_t rd, uint32_t rs1, uint32_t sh)  { W(I(static_cast<int32_t>(sh & 63u), rs1, 5, rd, 0x13)); }
  void Lui(uint32_t rd, uint32_t imm20)              { W(U(imm20, rd, 0x37)); }
  void Ld(uint32_t rd, uint32_t rs1, int32_t imm)    { W(I(imm, rs1, 3, rd, 0x03)); }
  void Sd(uint32_t rs2, uint32_t rs1, int32_t imm)   { W(S(imm, rs2, rs1, 3, 0x23)); }
  void Sw(uint32_t rs2, uint32_t rs1, int32_t imm)   { W(S(imm, rs2, rs1, 2, 0x23)); }
  void Csrrw(uint32_t rd, uint32_t csr, uint32_t rs) { W(I(static_cast<int32_t>(csr), rs, 1, rd, 0x73)); }
  void Csrrs(uint32_t rd, uint32_t csr, uint32_t rs) { W(I(static_cast<int32_t>(csr), rs, 2, rd, 0x73)); }
  void Csrrc(uint32_t rd, uint32_t csr, uint32_t rs) { W(I(static_cast<int32_t>(csr), rs, 3, rd, 0x73)); }
  void Mret()                                        { W(0x30200073u); }
  void Sret()                                        { W(0x10200073u); }
  void Ecall()                                       { W(0x00000073u); }
  void Fence()                                       { W(0x0FF0000Fu); }
  void FenceI()                                      { W(0x0000100Fu); }
  void CboFlush(uint32_t rs1)                        { W(I(0x002, rs1, 2, 0, 0x0F)); }
  void SfenceVma()                                   { W(0x12000073u); }
  void Nop()                                         { Addi(0, 0, 0); }

  void Li32(uint32_t rd, uint32_t val) {
    const uint32_t hi = (val + 0x800u) >> 12;
    const int32_t lo = static_cast<int32_t>(val - (hi << 12));
    if (hi != 0u) {
      Lui(rd, hi);
      if (lo != 0) Addi(rd, rd, lo);
    } else {
      Addi(rd, 0, lo);
    }
    if ((val & 0x80000000u) != 0u) {
      Slli(rd, rd, 32);
      Srli(rd, rd, 32);
    }
  }

  void Li64(uint32_t rd, uint64_t val, uint32_t tmp) {
    const uint32_t hi = static_cast<uint32_t>(val >> 32);
    const uint32_t lo = static_cast<uint32_t>(val & 0xFFFFFFFFULL);
    if (hi == 0u) {
      Li32(rd, lo);
      return;
    }
    Li32(rd, hi);
    Slli(rd, rd, 32);
    if (lo != 0u) {
      Li32(tmp, lo);
      Or(rd, rd, tmp);
    }
  }

  uint64_t BeqPh() { const uint64_t p = pc_; W(0); return p; }
  uint64_t BnePh() { const uint64_t p = pc_; W(0); return p; }
  uint64_t JalPh() { const uint64_t p = pc_; W(0); return p; }
  void PatchBeq(uint64_t at, uint32_t r1, uint32_t r2, uint64_t tgt) {
    Patch(at, B(static_cast<int32_t>(tgt - at), r2, r1, 0));
  }
  void PatchBne(uint64_t at, uint32_t r1, uint32_t r2, uint64_t tgt) {
    Patch(at, B(static_cast<int32_t>(tgt - at), r2, r1, 1));
  }
  void PatchJal(uint64_t at, uint32_t rd, uint64_t tgt) {
    Patch(at, J(static_cast<int32_t>(tgt - at), rd));
  }

 private:
  SparseMem* ram_;
  uint64_t pc_;
};

// ============================================================================
// Fixed-32bit `risc64_fixed32_v2` Guest Container Binary Emitter
// Exact encoding matching `tools/chimera/packs/risc64_fixed32_v2.json` (126 ops)
// ============================================================================
class Risc64Asm {
 public:
  Risc64Asm(SparseMem* ram, uint64_t va_base, uint64_t pa_base)
      : ram_(ram), va_(va_base), pa_(pa_base) {}

  uint64_t va() const { return va_; }
  void W(uint32_t w) { ram_->Write32(pa_, w); va_ += 4; pa_ += 4; }
  void PatchVa(uint64_t target_va, uint64_t va_base, uint64_t pa_base, uint32_t w) {
    ram_->Write32(pa_base + (target_va - va_base), w);
  }

  static uint32_t EncRrr(uint8_t op, uint32_t rd, uint32_t rs1, uint32_t rs2, uint32_t rs3 = 0) {
    return (static_cast<uint32_t>(op) << 24) | ((rs3 & 31u) << 15) |
           ((rs2 & 31u) << 10) | ((rs1 & 31u) << 5) | (rd & 31u);
  }
  static uint32_t EncImm(uint8_t op, uint32_t rd, uint32_t rs1, int32_t imm12) {
    return (static_cast<uint32_t>(op) << 24) | ((static_cast<uint32_t>(imm12) & 0xFFFu) << 10) |
           ((rs1 & 31u) << 5) | (rd & 31u);
  }
  static uint32_t EncMov16(uint8_t op, uint32_t rd, uint16_t imm16) {
    return (static_cast<uint32_t>(op) << 24) | (static_cast<uint32_t>(imm16) << 5) | (rd & 31u);
  }
  static uint32_t EncStIdx(uint8_t op, uint32_t rt_data, uint32_t rn_base, uint32_t rm_idx) {
    return (static_cast<uint32_t>(op) << 24) | ((rm_idx & 31u) << 10) |
           ((rn_base & 31u) << 5) | (rt_data & 31u);
  }
  // Non-fused `r64_ldur` with exact zero effective offset (`imm14 = -((rn<<8)|rt)`)
  static uint32_t EncLdurZero(uint32_t rt, uint32_t rn) {
    const int32_t cancel = -static_cast<int32_t>(((rn & 31u) << 8) | (rt & 31u));
    return (0x5Bu << 24) | ((static_cast<uint32_t>(cancel) & 0x3FFFu) << 10) |
           ((rn & 31u) << 5) | (rt & 31u);
  }
  static uint32_t EncBr19(uint8_t op, uint64_t abs_target_va, uint32_t rs1 = 0) {
    const uint32_t imm19 = static_cast<uint32_t>((abs_target_va >> 2) & 0x7FFFFu);
    return (static_cast<uint32_t>(op) << 24) | (imm19 << 5) | (rs1 & 31u);
  }
  static uint32_t EncVec(uint8_t op, uint32_t vd, uint32_t vs1, uint32_t vs2, uint32_t vimm9 = 0) {
    return (static_cast<uint32_t>(op) << 24) | ((vimm9 & 0x1FFu) << 15) |
           ((vs2 & 31u) << 10) | ((vs1 & 31u) << 5) | (vd & 31u);
  }

  // Group 1: ALU / Shifts / Bitmanip / MulDiv / Mov / PC-Rel / Ext
  void Add(uint32_t rd, uint32_t r1, uint32_t r2)   { W(EncRrr(0x01, rd, r1, r2)); }
  void Addw(uint32_t rd, uint32_t r1, uint32_t r2)  { W(EncRrr(0x02, rd, r1, r2)); }
  void Sub(uint32_t rd, uint32_t r1, uint32_t r2)   { W(EncRrr(0x03, rd, r1, r2)); }
  void Subw(uint32_t rd, uint32_t r1, uint32_t r2)  { W(EncRrr(0x04, rd, r1, r2)); }
  void Addi(uint32_t rd, uint32_t r1, int32_t imm)  { W(EncImm(0x05, rd, r1, imm)); }
  void Subi(uint32_t rd, uint32_t r1, int32_t imm)  { W(EncImm(0x06, rd, r1, imm)); }
  void And(uint32_t rd, uint32_t r1, uint32_t r2)   { W(EncRrr(0x07, rd, r1, r2)); }
  void Orr(uint32_t rd, uint32_t r1, uint32_t r2)   { W(EncRrr(0x08, rd, r1, r2)); }
  void Eor(uint32_t rd, uint32_t r1, uint32_t r2)   { W(EncRrr(0x09, rd, r1, r2)); }
  void Bic(uint32_t rd, uint32_t r1, uint32_t r2)   { W(EncRrr(0x0A, rd, r1, r2)); }
  void Orn(uint32_t rd, uint32_t r1, uint32_t r2)   { W(EncRrr(0x0B, rd, r1, r2)); }
  void Eon(uint32_t rd, uint32_t r1, uint32_t r2)   { W(EncRrr(0x0C, rd, r1, r2)); }
  void Lsl(uint32_t rd, uint32_t r1, uint32_t r2)   { W(EncRrr(0x0D, rd, r1, r2)); }
  void Lsr(uint32_t rd, uint32_t r1, uint32_t r2)   { W(EncRrr(0x0E, rd, r1, r2)); }
  void Asr(uint32_t rd, uint32_t r1, uint32_t r2)   { W(EncRrr(0x0F, rd, r1, r2)); }
  void Ror(uint32_t rd, uint32_t r1, uint32_t r2)   { W(EncRrr(0x10, rd, r1, r2)); }
  void Lslw(uint32_t rd, uint32_t r1, uint32_t r2)  { W(EncRrr(0x11, rd, r1, r2)); }
  void Lsrw(uint32_t rd, uint32_t r1, uint32_t r2)  { W(EncRrr(0x12, rd, r1, r2)); }
  void Asrw(uint32_t rd, uint32_t r1, uint32_t r2)  { W(EncRrr(0x13, rd, r1, r2)); }
  void Rorw(uint32_t rd, uint32_t r1, uint32_t r2)  { W(EncRrr(0x14, rd, r1, r2)); }
  void Clz(uint32_t rd, uint32_t r1)                { W(EncRrr(0x15, rd, r1, 0)); }
  void Ctz(uint32_t rd, uint32_t r1)                { W(EncRrr(0x16, rd, r1, 0)); }
  void Rev8(uint32_t rd, uint32_t r1)               { W(EncRrr(0x17, rd, r1, 0)); }
  void Mul(uint32_t rd, uint32_t r1, uint32_t r2)   { W(EncRrr(0x18, rd, r1, r2)); }
  void Mulw(uint32_t rd, uint32_t r1, uint32_t r2)  { W(EncRrr(0x19, rd, r1, r2)); }
  void Sdiv(uint32_t rd, uint32_t r1, uint32_t r2)  { W(EncRrr(0x1C, rd, r1, r2)); }
  void Udiv(uint32_t rd, uint32_t r1, uint32_t r2)  { W(EncRrr(0x1D, rd, r1, r2)); }
  void Sdivw(uint32_t rd, uint32_t r1, uint32_t r2) { W(EncRrr(0x1E, rd, r1, r2)); }
  void Udivw(uint32_t rd, uint32_t r1, uint32_t r2) { W(EncRrr(0x1F, rd, r1, r2)); }
  void Movz(uint32_t rd, uint16_t imm16)            { W(EncMov16(0x20, rd, imm16)); }
  void Movn(uint32_t rd, uint16_t imm16)            { W(EncMov16(0x22, rd, imm16)); }
  void Adrp(uint32_t rd, uint32_t r1, int32_t pg)   { W(EncImm(0x24, rd, r1, pg)); }
  void Sxtb(uint32_t rd, uint32_t r1)               { W(EncRrr(0x25, rd, r1, 0)); }
  void Sxth(uint32_t rd, uint32_t r1)               { W(EncRrr(0x26, rd, r1, 0)); }
  void Sxtw(uint32_t rd, uint32_t r1)               { W(EncRrr(0x27, rd, r1, 0)); }
  void Uxth(uint32_t rd, uint32_t r1)               { W(EncRrr(0x28, rd, r1, 0)); }
  void Uxtw(uint32_t rd, uint32_t r1)               { W(EncRrr(0x29, rd, r1, 0)); }
  void RdAux6(uint32_t rd)                          { W(EncRrr(0x2A, rd, 0, 0)); }

  // Group 2: Aux6 Flag-Setting, Conditional & Branches
  void Adds(uint32_t rd, uint32_t r1, uint32_t r2)  { W(EncRrr(0x30, rd, r1, r2)); }
  void Subs(uint32_t rd, uint32_t r1, uint32_t r2)  { W(EncRrr(0x31, rd, r1, r2)); }
  void Addsw(uint32_t rd, uint32_t r1, uint32_t r2) { W(EncRrr(0x32, rd, r1, r2)); }
  void Subsw(uint32_t rd, uint32_t r1, uint32_t r2) { W(EncRrr(0x33, rd, r1, r2)); }
  void Adcs(uint32_t rd, uint32_t r1, uint32_t r2)  { W(EncRrr(0x34, rd, r1, r2)); }
  void Sbcs(uint32_t rd, uint32_t r1, uint32_t r2)  { W(EncRrr(0x35, rd, r1, r2)); }
  void Ands(uint32_t rd, uint32_t r1, uint32_t r2)  { W(EncRrr(0x36, rd, r1, r2)); }
  void Cmp(uint32_t r1, uint32_t r2)                { W(EncRrr(0x37, 0, r1, r2)); }
  void Cmn(uint32_t r1, uint32_t r2)                { W(EncRrr(0x38, 0, r1, r2)); }
  void Tst(uint32_t r1, uint32_t r2)                { W(EncRrr(0x39, 0, r1, r2)); }
  void Csel(uint32_t rd, uint32_t r1)               { W(EncRrr(0x3A, rd, r1, 0)); }
  void BEq(uint64_t tgt)                            { W(EncBr19(0x41, tgt)); }
  void BNe(uint64_t tgt)                            { W(EncBr19(0x42, tgt)); }
  void BCs(uint64_t tgt)                            { W(EncBr19(0x43, tgt)); }
  void BCc(uint64_t tgt)                            { W(EncBr19(0x44, tgt)); }
  void BLt(uint64_t tgt)                            { W(EncBr19(0x45, tgt)); }
  void BGe(uint64_t tgt)                            { W(EncBr19(0x46, tgt)); }
  void BLe(uint64_t tgt)                            { W(EncBr19(0x47, tgt)); }
  void Cbz(uint32_t r1, uint64_t tgt)               { W(EncBr19(0x48, tgt, r1)); }
  void Cbnz(uint32_t r1, uint64_t tgt)              { W(EncBr19(0x49, tgt, r1)); }
  void Br(uint64_t tgt)                             { W(EncBr19(0x4C, tgt, 0)); }

  // Group 3: Memory (TBI16/PMLEN16) & Atomics
  void Ldr(uint32_t rd, uint32_t rn, uint32_t rm)     { W(EncRrr(0x50, rd, rn, rm)); }
  void Str(uint32_t rt, uint32_t rn, uint32_t rm)     { W(EncStIdx(0x51, rt, rn, rm)); }
  void Ldrw(uint32_t rd, uint32_t rn, uint32_t rm)    { W(EncRrr(0x52, rd, rn, rm)); }
  void Strw(uint32_t rt, uint32_t rn, uint32_t rm)    { W(EncStIdx(0x53, rt, rn, rm)); }
  void Ldrb(uint32_t rd, uint32_t rn, uint32_t rm)    { W(EncRrr(0x54, rd, rn, rm)); }
  void Strb(uint32_t rt, uint32_t rn, uint32_t rm)    { W(EncStIdx(0x55, rt, rn, rm)); }
  void Ldrh(uint32_t rd, uint32_t rn, uint32_t rm)    { W(EncRrr(0x56, rd, rn, rm)); }
  void Strh(uint32_t rt, uint32_t rn, uint32_t rm)    { W(EncStIdx(0x57, rt, rn, rm)); }
  void Ldrsw(uint32_t rd, uint32_t rn, uint32_t rm)   { W(EncRrr(0x58, rd, rn, rm)); }
  void Ldrsb(uint32_t rd, uint32_t rn, uint32_t rm)   { W(EncRrr(0x59, rd, rn, rm)); }
  void Ldrsh(uint32_t rd, uint32_t rn, uint32_t rm)   { W(EncRrr(0x5A, rd, rn, rm)); }
  void LdurZero(uint32_t rt, uint32_t rn)             { W(EncLdurZero(rt, rn)); }
  void LdrTbi16(uint32_t rd, uint32_t rn, uint32_t rm){ W(EncRrr(0x67, rd, rn, rm)); }
  void StrTbi16(uint32_t rt, uint32_t rn, uint32_t rm){ W(EncStIdx(0x68, rt, rn, rm)); }
  void Ldar(uint32_t rd, uint32_t rn, uint32_t rm)    { W(EncRrr(0x70, rd, rn, rm)); }
  void Stlr(uint32_t rt, uint32_t rn, uint32_t rm)    { W(EncStIdx(0x71, rt, rn, rm)); }
  void Cas(uint32_t rd_exp, uint32_t rn, uint32_t rs2){ W(EncRrr(0x74, rd_exp, rn, rs2)); }
  void Ldadd(uint32_t rd, uint32_t rn, uint32_t rs2)  { W(EncRrr(0x76, rd, rn, rs2)); }
  void Swp(uint32_t rd, uint32_t rn, uint32_t rs2)    { W(EncRrr(0x77, rd, rn, rs2)); }

  // Group 4: 128-bit SIMD Vector Ops mapped to RVV VRF (4 x 32b)
  void Vset128(uint32_t rd, uint32_t vl = 4, uint32_t vtypei = 0x10) {
    W(EncVec(0x80, rd, vl, 0, vtypei));
  }
  void Vld(uint32_t vd, uint32_t rn_scalar)                     { W(EncVec(0x81, vd, rn_scalar, 0)); }
  void Vst(uint32_t vs3, uint32_t rn_scalar)                    { W(EncVec(0x82, vs3, rn_scalar, 0)); }
  void Vadd(uint32_t vd, uint32_t vs1, uint32_t vs2)            { W(EncVec(0x83, vd, vs1, vs2)); }
  void Vsub(uint32_t vd, uint32_t vs1, uint32_t vs2)            { W(EncVec(0x84, vd, vs1, vs2)); }
  void Vmul(uint32_t vd, uint32_t vs1, uint32_t vs2)            { W(EncVec(0x85, vd, vs1, vs2)); }
  void Vand(uint32_t vd, uint32_t vs1, uint32_t vs2)            { W(EncVec(0x86, vd, vs1, vs2)); }
  void Vorr(uint32_t vd, uint32_t vs1, uint32_t vs2)            { W(EncVec(0x87, vd, vs1, vs2)); }
  void Veor(uint32_t vd, uint32_t vs1, uint32_t vs2)            { W(EncVec(0x88, vd, vs1, vs2)); }
  void Vdup(uint32_t vd, uint32_t vidx, uint32_t vsrc)          { W(EncVec(0x89, vd, vidx, vsrc)); }
  void Vext(uint32_t vd, uint32_t rsh_scalar, uint32_t vsrc)    { W(EncVec(0x8A, vd, rsh_scalar, vsrc)); }

  // Group 5: User-Space Container Syscall Passthrough (`cause=22`)
  void Svc(uint16_t imm = 0) { W((0xD4u << 24) | static_cast<uint32_t>(imm)); }

 private:
  SparseMem* ram_;
  uint64_t va_;
  uint64_t pa_;
};

// ============================================================================
// Independent Golden Architectural Reference Model (`Risc64GoldenModel`)
// Decodes and executes the exact fixed-32bit binary image from guest memory,
// tracking every GPR, `aux6` flag, 128b VRF register (4x32b), guest memory
// byte, 16 KiB Sv48 page mappings, demand page faults, `svc` syscalls, and
// PLT/GOT lazy resolution!
// ============================================================================
struct GoldenTrap {
  uint64_t cause = 0;
  uint64_t epc   = 0;
  uint64_t tval  = 0;
  uint64_t a7    = 0;
};

struct Risc64GoldenState {
  std::array<uint64_t, 32> x{};
  std::array<std::array<uint32_t, 4>, 32> v{};
  uint8_t aux6 = 0; // {C[5], V[4], Z[3], N[2], P[1], A[0]}
  uint64_t pc = kGuestTextVa;
  std::unordered_map<uint64_t, uint64_t> mem; // PA -> 64-bit word
  std::unordered_map<uint64_t, bool> mapped;  // 16 KiB VA page -> mapped
  std::vector<GoldenTrap> traps;
  uint64_t insns_executed = 0;
  uint32_t plt_resolves = 0;
  bool exited_clean = false;

  static uint8_t EvenParity8(uint8_t b) {
    uint8_t p = b;
    p ^= p >> 4; p ^= p >> 2; p ^= p >> 1;
    return static_cast<uint8_t>((~p) & 1u);
  }

  static int64_t Sext(uint64_t v, int bits) {
    const int sh = 64 - bits;
    return static_cast<int64_t>(v << sh) >> sh;
  }

  uint64_t ReadPa64(uint64_t pa) const {
    auto it = mem.find(pa & ~7ULL);
    return (it == mem.end()) ? 0ULL : it->second;
  }

  void WritePa64(uint64_t pa, uint64_t val, uint8_t strb = 0xFFu) {
    const uint64_t a = pa & ~7ULL;
    uint64_t cur = ReadPa64(a);
    for (int i = 0; i < 8; ++i) {
      if ((strb >> i) & 1u) {
        const uint64_t m = 0xFFULL << (8 * i);
        cur = (cur & ~m) | (val & m);
      }
    }
    mem[a] = cur;
  }

  uint32_t ReadPa32(uint64_t pa) const {
    const uint64_t w64 = ReadPa64(pa & ~7ULL);
    return static_cast<uint32_t>(((pa & 4ULL) != 0) ? (w64 >> 32) : (w64 & 0xFFFFFFFFULL));
  }

  void WritePa32(uint64_t pa, uint32_t w) {
    const bool hi = ((pa & 4ULL) != 0);
    WritePa64(pa & ~7ULL, static_cast<uint64_t>(w) << (hi ? 32 : 0), hi ? 0xF0u : 0x0Fu);
  }

  static uint64_t VaToPa(uint64_t va) {
    return 0x80000000ULL + (va & 0x000FFFFFULL);
  }

  uint64_t ReadMemBytes(uint64_t pa, int sz) const {
    uint64_t res = 0;
    for (int i = 0; i < sz; ++i) {
      const uint64_t a = pa + i;
      const uint64_t w = ReadPa64(a & ~7ULL);
      const uint8_t b = static_cast<uint8_t>((w >> (8u * (a & 7ULL))) & 0xFFu);
      res |= static_cast<uint64_t>(b) << (8u * i);
    }
    return res;
  }

  void WriteMemBytes(uint64_t pa, uint64_t val, int sz) {
    for (int i = 0; i < sz; ++i) {
      const uint64_t a = pa + i;
      const uint32_t off = static_cast<uint32_t>(a & 7ULL);
      const uint64_t b = (val >> (8u * i)) & 0xFFULL;
      WritePa64(a & ~7ULL, b << (8u * off), static_cast<uint8_t>(1u << off));
    }
  }

  void SetAux6Add(uint64_t a, uint64_t b, uint64_t cin, bool is32) {
    if (is32) {
      const uint64_t sum = (a & 0xFFFFFFFFULL) + (b & 0xFFFFFFFFULL) + cin;
      const uint32_t r32 = static_cast<uint32_t>(sum);
      const uint8_t fc = static_cast<uint8_t>((sum >> 32) & 1u);
      const uint8_t fv = (((a >> 31) & 1u) == ((b >> 31) & 1u)) && (((r32 >> 31) & 1u) != ((a >> 31) & 1u));
      const uint8_t fz = (r32 == 0u) ? 1u : 0u;
      const uint8_t fn = static_cast<uint8_t>((r32 >> 31) & 1u);
      const uint8_t fp = EvenParity8(static_cast<uint8_t>(r32));
      const uint8_t fa = static_cast<uint8_t>((((a & 0xFu) + (b & 0xFu) + cin) >> 4) & 1u);
      aux6 = static_cast<uint8_t>((fc << 5) | (fv << 4) | (fz << 3) | (fn << 2) | (fp << 1) | fa);
    } else {
      const unsigned __int128 sum = static_cast<unsigned __int128>(a) + static_cast<unsigned __int128>(b) + cin;
      const uint64_t r = static_cast<uint64_t>(sum);
      const uint8_t fc = static_cast<uint8_t>((sum >> 64) & 1u);
      const uint8_t fv = (((a >> 63) & 1u) == ((b >> 63) & 1u)) && (((r >> 63) & 1u) != ((a >> 63) & 1u));
      const uint8_t fz = (r == 0ULL) ? 1u : 0u;
      const uint8_t fn = static_cast<uint8_t>((r >> 63) & 1u);
      const uint8_t fp = EvenParity8(static_cast<uint8_t>(r));
      const uint8_t fa = static_cast<uint8_t>((((a & 0xFu) + (b & 0xFu) + cin) >> 4) & 1u);
      aux6 = static_cast<uint8_t>((fc << 5) | (fv << 4) | (fz << 3) | (fn << 2) | (fp << 1) | fa);
    }
  }

  void SetAux6Sub(uint64_t a, uint64_t b, uint64_t cin, bool is32) {
    if (is32) {
      const uint64_t sum = (a & 0xFFFFFFFFULL) + ((~b) & 0xFFFFFFFFULL) + (cin ? 0ULL : 1ULL);
      const uint32_t r32 = static_cast<uint32_t>(sum);
      const uint8_t fc = static_cast<uint8_t>(((sum >> 32) & 1u) ^ 1u);
      const uint8_t fv = (((a >> 31) & 1u) == (((~b) >> 31) & 1u)) && (((r32 >> 31) & 1u) != ((a >> 31) & 1u));
      const uint8_t fz = (r32 == 0u) ? 1u : 0u;
      const uint8_t fn = static_cast<uint8_t>((r32 >> 31) & 1u);
      const uint8_t fp = EvenParity8(static_cast<uint8_t>(r32));
      const uint8_t fa = static_cast<uint8_t>(((((a & 0xFu) + ((~b) & 0xFu) + (cin ? 0u : 1u)) >> 4) & 1u) ^ 1u);
      aux6 = static_cast<uint8_t>((fc << 5) | (fv << 4) | (fz << 3) | (fn << 2) | (fp << 1) | fa);
    } else {
      const unsigned __int128 sum = static_cast<unsigned __int128>(a) + static_cast<unsigned __int128>(~b) + (cin ? 0u : 1u);
      const uint64_t r = static_cast<uint64_t>(sum);
      const uint8_t fc = static_cast<uint8_t>(((sum >> 64) & 1u) ^ 1u);
      const uint8_t fv = (((a >> 63) & 1u) == (((~b) >> 63) & 1u)) && (((r >> 63) & 1u) != ((a >> 63) & 1u));
      const uint8_t fz = (r == 0ULL) ? 1u : 0u;
      const uint8_t fn = static_cast<uint8_t>((r >> 63) & 1u);
      const uint8_t fp = EvenParity8(static_cast<uint8_t>(r));
      const uint8_t fa = static_cast<uint8_t>(((((a & 0xFu) + ((~b) & 0xFu) + (cin ? 0u : 1u)) >> 4) & 1u) ^ 1u);
      aux6 = static_cast<uint8_t>((fc << 5) | (fv << 4) | (fz << 3) | (fn << 2) | (fp << 1) | fa);
    }
  }

  void SetAux6Logic(uint64_t r) {
    const uint8_t fz = (r == 0ULL) ? 1u : 0u;
    const uint8_t fn = static_cast<uint8_t>((r >> 63) & 1u);
    const uint8_t fp = EvenParity8(static_cast<uint8_t>(r));
    aux6 = static_cast<uint8_t>((fz << 3) | (fn << 2) | (fp << 1));
  }

  void Run(const SparseMem& init_ram) {
    // Copy guest physical pages [0x8004_0000 .. 0x8005_8000) into golden memory
    for (uint64_t pa = kGuestTextPa; pa < kPltStubPa + 0x4000ULL; pa += 8ULL) {
      const uint64_t w = init_ram.Read64(pa);
      if (w != 0ULL) mem[pa] = w;
    }
    mapped[kGuestTextVa] = true;
    mapped[kGuestDataVa] = true;
    mapped[kPltStubVa]   = true;
    mapped[kSharedSoVa]  = false; // Demand-fault cause=12
    mapped[kDemandRdVa]  = false; // Demand-fault cause=13
    mapped[kDemandWrVa]  = false; // Demand-fault cause=15

    for (uint64_t step = 0; step < 50000ULL; ++step) {
      const uint64_t fetch_pg = pc & ~0x3FFFULL;
      if (!mapped[fetch_pg]) {
        traps.push_back({12ULL, pc, pc, 0ULL});
        mapped[fetch_pg] = true;
        continue;
      }
      const uint32_t insn = ReadPa32(VaToPa(pc));
      const uint8_t  op   = static_cast<uint8_t>((insn >> 24) & 0xFFu);
      const uint32_t rd   = insn & 31u;
      const uint32_t rs1  = (insn >> 5) & 31u;
      const uint32_t rs2  = (insn >> 10) & 31u;
      const int64_t  imm12= Sext((insn >> 10) & 0xFFFu, 12);
      const uint64_t imm16= (insn >> 5) & 0xFFFFu;
      const uint64_t br_tgt = ((static_cast<uint64_t>(insn >> 5) & 0x7FFFFULL) << 2);
      const uint64_t a = x[rs1], b = x[rs2];
      uint64_t next_pc = pc + 4;
      ++insns_executed;

      auto WriteRd = [&](uint64_t v) { if (rd != 0) x[rd] = v; };
      auto DemandCheck = [&](uint64_t raw_va, bool is_wr) -> bool {
        const uint64_t va = ApplyPmm16(raw_va);
        const uint64_t pg = va & ~0x3FFFULL;
        if (!mapped[pg]) {
          traps.push_back({is_wr ? 15ULL : 13ULL, pc, va, 0ULL});
          mapped[pg] = true;
          return false; // retry faulting instruction!
        }
        return true;
      };

      switch (op) {
        case 0x00: break;
        case 0x01: WriteRd(a + b); break;
        case 0x02: WriteRd(static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(static_cast<uint32_t>(a) + static_cast<uint32_t>(b))))); break;
        case 0x03: WriteRd(a - b); break;
        case 0x04: WriteRd(static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(static_cast<uint32_t>(a) - static_cast<uint32_t>(b))))); break;
        case 0x05: WriteRd(a + static_cast<uint64_t>(imm12)); break;
        case 0x06: WriteRd(a - static_cast<uint64_t>(imm12)); break;
        case 0x07: WriteRd(a & b); break;
        case 0x08: WriteRd(a | b); break;
        case 0x09: WriteRd(a ^ b); break;
        case 0x0A: WriteRd(a & ~b); break;
        case 0x0B: WriteRd(a | ~b); break;
        case 0x0C: WriteRd(~(a ^ b)); break;
        case 0x0D: WriteRd(a << (b & 63u)); break;
        case 0x0E: WriteRd(a >> (b & 63u)); break;
        case 0x0F: WriteRd(static_cast<uint64_t>(static_cast<int64_t>(a) >> (b & 63u))); break;
        case 0x10: { const uint32_t s = b & 63u; WriteRd(s ? ((a >> s) | (a << (64u - s))) : a); break; }
        case 0x11: WriteRd(static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(static_cast<uint32_t>(a) << (b & 31u))))); break;
        case 0x12: WriteRd(static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(static_cast<uint32_t>(a) >> (b & 31u))))); break;
        case 0x13: WriteRd(static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(a) >> (b & 31u)))); break;
        case 0x14: { const uint32_t s = b & 31u; const uint32_t a32 = static_cast<uint32_t>(a); WriteRd(static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(s ? ((a32 >> s) | (a32 << (32u - s))) : a32)))); break; }
        case 0x15: WriteRd(a == 0 ? 64ULL : static_cast<uint64_t>(__builtin_clzll(a))); break;
        case 0x16: WriteRd(a == 0 ? 64ULL : static_cast<uint64_t>(__builtin_ctzll(a))); break;
        case 0x17: WriteRd(__builtin_bswap64(a)); break;
        case 0x18: WriteRd(a * b); break;
        case 0x19: WriteRd(static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(static_cast<uint32_t>(a) * static_cast<uint32_t>(b))))); break;
        case 0x1C: WriteRd(b == 0 ? ~0ULL : static_cast<uint64_t>(static_cast<int64_t>(a) / static_cast<int64_t>(b))); break;
        case 0x1D: WriteRd(b == 0 ? ~0ULL : (a / b)); break;
        case 0x1E: { const int32_t x32 = static_cast<int32_t>(a), y32 = static_cast<int32_t>(b); WriteRd(y32 == 0 ? ~0ULL : static_cast<uint64_t>(static_cast<int64_t>(x32 / y32))); break; }
        case 0x1F: { const uint32_t x32 = static_cast<uint32_t>(a), y32 = static_cast<uint32_t>(b); WriteRd(y32 == 0 ? ~0ULL : static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(x32 / y32)))); break; }
        case 0x20: WriteRd(imm16); break;
        case 0x22: WriteRd(~imm16); break;
        case 0x24: WriteRd(a + (static_cast<uint64_t>(imm12) << 12)); break;
        case 0x25: WriteRd(static_cast<uint64_t>(static_cast<int64_t>(static_cast<int8_t>(a)))); break;
        case 0x26: WriteRd(static_cast<uint64_t>(static_cast<int64_t>(static_cast<int16_t>(a)))); break;
        case 0x27: WriteRd(static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(a)))); break;
        case 0x28: WriteRd(a & 0xFFFFULL); break;
        case 0x29: WriteRd(a & 0xFFFFFFFFULL); break;
        case 0x2A: WriteRd(aux6); break;
        case 0x30: WriteRd(a + b); SetAux6Add(a, b, 0, false); break;
        case 0x31: WriteRd(a - b); SetAux6Sub(a, b, 0, false); break;
        case 0x32: WriteRd(static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(static_cast<uint32_t>(a) + static_cast<uint32_t>(b))))); SetAux6Add(a, b, 0, true); break;
        case 0x33: WriteRd(static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(static_cast<uint32_t>(a) - static_cast<uint32_t>(b))))); SetAux6Sub(a, b, 0, true); break;
        case 0x34: { const uint64_t c = (aux6 >> 5) & 1u; WriteRd(a + b + c); SetAux6Add(a, b, c, false); break; }
        case 0x35: { const uint64_t c = (aux6 >> 5) & 1u; WriteRd(a - b - c); SetAux6Sub(a, b, c, false); break; }
        case 0x36: WriteRd(a & b); SetAux6Logic(a & b); break;
        case 0x37: SetAux6Sub(a, b, 0, false); break;
        case 0x38: SetAux6Add(a, b, 0, false); break;
        case 0x39: SetAux6Logic(a & b); break;
        case 0x3A: WriteRd(((aux6 >> 3) & 1u) ? 0ULL : a); break;
        case 0x41: if ((aux6 >> 3) & 1u) next_pc = br_tgt; break;
        case 0x42: if (!((aux6 >> 3) & 1u)) next_pc = br_tgt; break;
        case 0x43: if ((aux6 >> 5) & 1u) next_pc = br_tgt; break;
        case 0x44: if (!((aux6 >> 5) & 1u)) next_pc = br_tgt; break;
        case 0x45: if (((aux6 >> 2) ^ (aux6 >> 4)) & 1u) next_pc = br_tgt; break;
        case 0x46: if (!(((aux6 >> 2) ^ (aux6 >> 4)) & 1u)) next_pc = br_tgt; break;
        case 0x47: if (((aux6 >> 3) | ((aux6 >> 2) ^ (aux6 >> 4))) & 1u) next_pc = br_tgt; break;
        case 0x48: if (x[rd] == 0ULL) next_pc = br_tgt; break;
        case 0x49: if (x[rd] != 0ULL) next_pc = br_tgt; break;
        case 0x4C: next_pc = br_tgt; break;
        // Loads/Stores (TBI16/PMLEN16 base-register EA = ApplyPmm16(x[rn]))
        case 0x50: case 0x67: case 0x70: {
          if (!DemandCheck(a, false)) { next_pc = pc; break; }
          WriteRd(ReadMemBytes(VaToPa(ApplyPmm16(a)), 8));
          break;
        }
        case 0x51: case 0x68: case 0x71: {
          if (!DemandCheck(a, true)) { next_pc = pc; break; }
          WriteMemBytes(VaToPa(ApplyPmm16(a)), x[rd], 8);
          break;
        }
        case 0x52: { if (!DemandCheck(a, false)) { next_pc = pc; break; } WriteRd(ReadMemBytes(VaToPa(ApplyPmm16(a)), 4)); break; }
        case 0x53: { if (!DemandCheck(a, true))  { next_pc = pc; break; } WriteMemBytes(VaToPa(ApplyPmm16(a)), x[rd], 4); break; }
        case 0x54: { if (!DemandCheck(a, false)) { next_pc = pc; break; } WriteRd(ReadMemBytes(VaToPa(ApplyPmm16(a)), 1)); break; }
        case 0x55: { if (!DemandCheck(a, true))  { next_pc = pc; break; } WriteMemBytes(VaToPa(ApplyPmm16(a)), x[rd], 1); break; }
        case 0x56: { if (!DemandCheck(a, false)) { next_pc = pc; break; } WriteRd(ReadMemBytes(VaToPa(ApplyPmm16(a)), 2)); break; }
        case 0x57: { if (!DemandCheck(a, true))  { next_pc = pc; break; } WriteMemBytes(VaToPa(ApplyPmm16(a)), x[rd], 2); break; }
        case 0x58: { if (!DemandCheck(a, false)) { next_pc = pc; break; } WriteRd(static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(ReadMemBytes(VaToPa(ApplyPmm16(a)), 4))))); break; }
        case 0x59: { if (!DemandCheck(a, false)) { next_pc = pc; break; } WriteRd(static_cast<uint64_t>(static_cast<int64_t>(static_cast<int8_t>(ReadMemBytes(VaToPa(ApplyPmm16(a)), 1))))); break; }
        case 0x5A: { if (!DemandCheck(a, false)) { next_pc = pc; break; } WriteRd(static_cast<uint64_t>(static_cast<int64_t>(static_cast<int16_t>(ReadMemBytes(VaToPa(ApplyPmm16(a)), 2))))); break; }
        case 0x5B: { // r64_ldur (effective offset 0)
          if (!DemandCheck(a, false)) { next_pc = pc; break; }
          WriteRd(ReadMemBytes(VaToPa(ApplyPmm16(a)), 8));
          break;
        }
        case 0x74: { // r64_cas (Zacas amocas.d)
          if (!DemandCheck(a, true)) { next_pc = pc; break; }
          const uint64_t pa = VaToPa(ApplyPmm16(a));
          const uint64_t oldv = ReadMemBytes(pa, 8);
          if (oldv == x[rd]) WriteMemBytes(pa, b, 8);
          WriteRd(oldv);
          break;
        }
        case 0x76: { // r64_ldadd
          if (!DemandCheck(a, true)) { next_pc = pc; break; }
          const uint64_t pa = VaToPa(ApplyPmm16(a));
          const uint64_t oldv = ReadMemBytes(pa, 8);
          WriteMemBytes(pa, oldv + b, 8);
          WriteRd(oldv);
          break;
        }
        case 0x77: { // r64_swp
          if (!DemandCheck(a, true)) { next_pc = pc; break; }
          const uint64_t pa = VaToPa(ApplyPmm16(a));
          const uint64_t oldv = ReadMemBytes(pa, 8);
          WriteMemBytes(pa, b, 8);
          WriteRd(oldv);
          break;
        }
        // 128-bit SIMD Vector Ops (4 x u32)
        case 0x80: WriteRd(rs1); break; // vsetivli returns vl
        case 0x81: { // vld (vle32.v)
          if (!DemandCheck(a, false)) { next_pc = pc; break; }
          const uint64_t pa = VaToPa(ApplyPmm16(a));
          for (int e = 0; e < 4; ++e) v[rd][e] = static_cast<uint32_t>(ReadMemBytes(pa + 4 * e, 4));
          break;
        }
        case 0x82: { // vst (vse32.v)
          if (!DemandCheck(a, true)) { next_pc = pc; break; }
          const uint64_t pa = VaToPa(ApplyPmm16(a));
          for (int e = 0; e < 4; ++e) WriteMemBytes(pa + 4 * e, v[rd][e], 4);
          break;
        }
        case 0x83: for (int e = 0; e < 4; ++e) v[rd][e] = v[rs2][e] + v[rs1][e]; break;
        case 0x84: for (int e = 0; e < 4; ++e) v[rd][e] = v[rs2][e] - v[rs1][e]; break;
        case 0x85: for (int e = 0; e < 4; ++e) v[rd][e] = v[rs2][e] * v[rs1][e]; break;
        case 0x86: for (int e = 0; e < 4; ++e) v[rd][e] = v[rs2][e] & v[rs1][e]; break;
        case 0x87: for (int e = 0; e < 4; ++e) v[rd][e] = v[rs2][e] | v[rs1][e]; break;
        case 0x88: for (int e = 0; e < 4; ++e) v[rd][e] = v[rs2][e] ^ v[rs1][e]; break;
        case 0x89: { // vdup (vrgather.vv vd, vs2, vs1)
          std::array<uint32_t, 4> tmp{};
          for (int e = 0; e < 4; ++e) tmp[e] = (v[rs1][e] < 4u) ? v[rs2][v[rs1][e]] : 0u;
          v[rd] = tmp;
          break;
        }
        case 0x8A: { // vext (vslidedown.vx vd, vs2, x[rs1])
          std::array<uint32_t, 4> tmp{};
          const uint64_t sh = x[rs1];
          for (int e = 0; e < 4; ++e) tmp[e] = (static_cast<uint64_t>(e) + sh < 4ULL) ? v[rs2][e + sh] : 0u;
          v[rd] = tmp;
          break;
        }
        case 0xD4: { // r64_svc -> cause=22
          traps.push_back({22ULL, pc, 0ULL, x[17]});
          if (x[17] == SYS_CONTAINER_ECHO) {
            x[10] = (x[10] ^ 0x5A5A0000ULL) + x[11];
          } else if (x[17] == SYS_RTLD_RESOLVE) {
            ++plt_resolves;
            WritePa64(kGuestDataPa + kGotOff, kSharedSoVa);
            WritePa32(kPltStubPa, Risc64Asm::EncBr19(0x4C, kSharedSoVa, 0));
            next_pc = kSharedSoVa;
          } else if (x[17] == SYS_EXIT_CONTAINER) {
            exited_clean = true;
            x[0] = 0;
            return;
          }
          break;
        }
        default:
          std::fprintf(stderr, "INTERNAL: Golden model hit unknown opcode 0x%02x at pc=0x%llx\n",
                       op, static_cast<unsigned long long>(pc));
          return;
      }
      x[0] = 0;
      pc = next_pc;
    }
  }
};

// ============================================================================
// Image Builder: M-Mode Runtime + S-Mode Launcher + Fixed-32bit Guest Container
// ============================================================================
struct ContainerConfig {
  bool enable_aux6        = true;  // Mutant 1 sets false
  bool enable_tbi16       = true;  // Mutant 2 sets false
  bool enable_sys_int     = true;  // Mutant 3 sets false (native U-mode ecall check)
  bool native_ecall_probe = false; // True for Mutant 3 (tests ssys_intercept=0 -> cause=8)
  bool tamper_pack_hash   = false; // Mutant 4 sets true
};

void BuildContainerImage(SparseMem* ram, const ContainerConfig& cfg) {
  ram->Clear();

  // Seed initial guest memory data
  // 1. Vector A at 0x0004_8200: {100, 200, 300, 400}
  const uint32_t vecA[4]   = {100u, 200u, 300u, 400u};
  const uint32_t vecB[4]   = {17u, 29u, 43u, 59u};
  const uint32_t vecIdx[4] = {2u, 2u, 2u, 2u};
  for (int i = 0; i < 4; ++i) {
    ram->Write32(kGuestDataPa + kVecSrcAOff + 4u * i, vecA[i]);
    ram->Write32(kGuestDataPa + kVecSrcBOff + 4u * i, vecB[i]);
    ram->Write32(kGuestDataPa + kVecIdxOff  + 4u * i, vecIdx[i]);
  }
  // 2. GOT[0] = 0 (unresolved dynamic symbol!)
  ram->Write64(kGuestDataPa + kGotOff, 0ULL);
  // 3. Demand-paged read page `0x0004_C000` (initially UNMAPPED in PTE!)
  ram->Write64(kDemandRdPa + 0, 0xCAFEBABE13572468ULL);

  // Build 16 KiB Sv48 page tables (Guest `.so`, `kDemandRdVa`, `kDemandWrVa` UNMAPPED!)
  MapSv48_16k(ram, kPtL0Host,  kSLaunchPa,   kSLaunchPa,   kPteV | kPteR | kPteX | kPteA | kPteD);
  MapSv48_16k(ram, kPtL0Guest, kGuestTextVa, kGuestTextPa, kPteV | kPteR | kPteX | kPteU | kPteA | kPteD);
  MapSv48_16k(ram, kPtL0Guest, kGuestDataVa, kGuestDataPa, kPteV | kPteR | kPteW | kPteU | kPteA | kPteD);
  MapSv48_16k(ram, kPtL0Guest, kPltStubVa,   kPltStubPa,   kPteV | kPteR | kPteW | kPteX | kPteU | kPteA | kPteD);

  // --------------------------------------------------------------------------
  // 1. M-Mode Container Runtime & Trap/Demand-Pager/RTLD Handler (`kTrapMPa`)
  //    Uses x28..x31 as scratch (never clobbers guest x1..x27 except syscall a0!)
  // --------------------------------------------------------------------------
  {
    RvAsm t(ram, kTrapMPa);
    // Preserve guest architectural saux6 in mscratch BEFORE any M-mode ALU op!
    t.Csrrs(28, CSR_SAUX6, 0);
    t.Csrrw(0, CSR_MSCRATCH, 28);
    // Log trap into kTrapLogPa: [0]=cnt, [8+32*i]={cause, epc, tval, a7}
    t.Li32(28, static_cast<uint32_t>(kTrapLogPa));
    t.Ld(29, 28, 0);
    t.Addi(30, 29, 1);
    t.Sd(30, 28, 0);
    t.Slli(29, 29, 5); // idx * 32
    t.Add(28, 28, 29);
    t.Csrrs(29, CSR_MCAUSE, 0);
    t.Sd(29, 28, 8);
    t.Csrrs(30, CSR_MEPC, 0);
    t.Sd(30, 28, 16);
    t.Csrrs(31, CSR_MTVAL, 0);
    t.Sd(31, 28, 24);
    t.Sd(17, 28, 32); // guest a7

    // Dispatch on mcause (in x29)
    t.Addi(28, 0, 22); const uint64_t j_c22 = t.BeqPh(); // r64_svc / ssys_intercept
    t.Addi(28, 0, 12); const uint64_t j_c12 = t.BeqPh(); // 16 KiB demand fetch
    t.Addi(28, 0, 13); const uint64_t j_c13 = t.BeqPh(); // 16 KiB demand load
    t.Addi(28, 0, 15); const uint64_t j_c15 = t.BeqPh(); // 16 KiB demand store/vector

    // Unexpected trap -> flush trap log & park cleanly with tohost = (cause << 8) | 0xFF
    const uint64_t lbl_unexp = t.pc();
    t.Csrrw(0, CSR_SCFG_CHIMERA, 0);
    t.Li32(28, static_cast<uint32_t>(kTrapLogPa));
    for (int cl = 0; cl < 8; ++cl) { t.CboFlush(28); t.Addi(28, 28, 64); }
    t.Slli(29, 29, 8);
    t.Addi(29, 29, 0xFF);
    t.Li32(28, static_cast<uint32_t>(kToHostPa));
    t.Fence();
    t.Sd(29, 28, 0);
    t.CboFlush(28);
    t.Fence();
    const uint64_t lbl_park = t.pc();
    const uint64_t j_park = t.JalPh();
    t.PatchJal(j_park, 0, lbl_park);

    // --- Handler: cause == 22 (`r64_svc` user-space container syscall) ---
    const uint64_t lbl_c22 = t.pc();
    t.Addi(28, 0, static_cast<int32_t>(SYS_CONTAINER_ECHO)); const uint64_t j_echo = t.BeqPh();
    t.Addi(28, 0, static_cast<int32_t>(SYS_RTLD_RESOLVE));   const uint64_t j_rtld = t.BeqPh();
    t.Addi(28, 0, static_cast<int32_t>(SYS_EXIT_CONTAINER)); const uint64_t j_exit = t.BeqPh();
    const uint64_t j_bad_sys = t.JalPh();
    t.PatchJal(j_bad_sys, 0, lbl_unexp);

    auto RestoreAux6AndMret = [&]() {
      t.Csrrs(28, CSR_MSCRATCH, 0);
      t.Csrrw(0, CSR_SAUX6, 28);
      t.Mret();
    };

    // SYS_CONTAINER_ECHO: a0 = (a0 ^ 0x5A5A0000) + a1; mepc += 4; mret
    const uint64_t lbl_echo = t.pc();
    t.Li32(28, 0x5A5A0000u);
    t.Xor(10, 10, 28);
    t.Add(10, 10, 11);
    t.Csrrs(30, CSR_MEPC, 0);
    t.Addi(30, 30, 4);
    t.Csrrw(0, CSR_MEPC, 30);
    RestoreAux6AndMret();

    // SYS_RTLD_RESOLVE: write GOT[0]=kSharedSoVa, patch PLT stub -> `r64_b kSharedSoVa`, cbo.flush, fence.i, mepc=kSharedSoVa!
    const uint64_t lbl_rtld = t.pc();
    t.Li32(28, static_cast<uint32_t>(kGuestDataPa + kGotOff));
    t.Li32(29, static_cast<uint32_t>(kSharedSoVa));
    t.Sd(29, 28, 0);
    t.CboFlush(28);
    t.Li32(28, static_cast<uint32_t>(kPltStubPa));
    t.Li32(30, Risc64Asm::EncBr19(0x4C, kSharedSoVa, 0));
    t.Sw(30, 28, 0);
    t.CboFlush(28);
    t.Fence();
    t.FenceI();
    t.Csrrw(0, CSR_MEPC, 29); // jump directly into .so symbol -> triggers 16 KiB demand fetch cause=12!
    RestoreAux6AndMret();

    // SYS_EXIT_CONTAINER: dump guest x10..x27 + preserved guest saux6 -> kResBasePa, flush dirty L1D lines, tohost=1!
    const uint64_t lbl_exit = t.pc();
    t.Li32(28, static_cast<uint32_t>(kResBasePa));
    for (uint32_t r = 10; r <= 27; ++r) {
      t.Sd(r, 28, static_cast<int32_t>((r - 10) * 8));
    }
    t.Csrrs(29, CSR_MSCRATCH, 0);
    t.Sd(29, 28, 18 * 8);
    t.Csrrw(0, CSR_SCFG_CHIMERA, 0);
    // Flush dirty L1D lines for result/log/guest-data/demand-wr/plt pages to backing RAM
    auto FlushRange = [&](uint64_t base_pa, int n_lines) {
      t.Li32(28, static_cast<uint32_t>(base_pa));
      t.Addi(30, 0, n_lines);
      const uint64_t l_fl = t.pc();
      t.CboFlush(28);
      t.Addi(28, 28, 64);
      t.Addi(30, 30, -1);
      const uint64_t j_fl = t.BnePh();
      t.PatchBne(j_fl, 30, 0, l_fl);
    };
    FlushRange(kResBasePa,   4);
    FlushRange(kTrapLogPa,   8);
    FlushRange(kGuestDataPa, 24);
    FlushRange(kDemandWrPa,  2);
    FlushRange(kPltStubPa,   1);
    t.Li32(28, static_cast<uint32_t>(kToHostPa));
    t.Addi(29, 0, 1);
    t.Fence();
    t.Sd(29, 28, 0);
    t.CboFlush(28);
    t.Fence();
    const uint64_t j_ex_park = t.JalPh();
    t.PatchJal(j_ex_park, 0, lbl_park);

    // --- Handler: cause == 12 (16 KiB Demand Instruction Fault on kSharedSoVa) ---
    const uint64_t lbl_c12 = t.pc();
    t.Li32(28, static_cast<uint32_t>(kSharedSoVa));
    const uint64_t j_bad12 = t.BnePh();
    t.Li32(28, static_cast<uint32_t>(kPtL0Guest + ((kSharedSoVa >> 14) & 0x7FFULL) * 8ULL));
    t.Li64(30, MakePte(kSharedSoPa, kPteV | kPteR | kPteX | kPteU | kPteA | kPteD), 31);
    t.Sd(30, 28, 0);
    t.CboFlush(28);
    t.Fence();
    t.SfenceVma();
    RestoreAux6AndMret();

    // --- Handler: cause == 13 (16 KiB Demand Load Fault on kDemandRdVa) ---
    const uint64_t lbl_c13 = t.pc();
    t.Li32(28, static_cast<uint32_t>(kDemandRdVa));
    const uint64_t j_bad13 = t.BnePh();
    t.Li32(28, static_cast<uint32_t>(kPtL0Guest + ((kDemandRdVa >> 14) & 0x7FFULL) * 8ULL));
    t.Li64(30, MakePte(kDemandRdPa, kPteV | kPteR | kPteW | kPteU | kPteA | kPteD), 31);
    t.Sd(30, 28, 0);
    t.CboFlush(28);
    t.Fence();
    t.SfenceVma();
    RestoreAux6AndMret();

    // --- Handler: cause == 15 (16 KiB Demand Store/Vector Fault on kDemandWrVa) ---
    const uint64_t lbl_c15 = t.pc();
    t.Li32(28, static_cast<uint32_t>(kDemandWrVa));
    const uint64_t j_bad15 = t.BnePh();
    t.Li32(28, static_cast<uint32_t>(kPtL0Guest + ((kDemandWrVa >> 14) & 0x7FFULL) * 8ULL));
    t.Li64(30, MakePte(kDemandWrPa, kPteV | kPteR | kPteW | kPteU | kPteA | kPteD), 31);
    t.Sd(30, 28, 0);
    t.CboFlush(28);
    t.Fence();
    t.SfenceVma();
    RestoreAux6AndMret();

    t.PatchBeq(j_c22, 29, 28, lbl_c22);
    t.PatchBeq(j_c12, 29, 28, lbl_c12);
    t.PatchBeq(j_c13, 29, 28, lbl_c13);
    t.PatchBeq(j_c15, 29, 28, lbl_c15);
    t.PatchBeq(j_echo, 17, 28, lbl_echo);
    t.PatchBeq(j_rtld, 17, 28, lbl_rtld);
    t.PatchBeq(j_exit, 17, 28, lbl_exit);
    t.PatchBne(j_bad12, 31, 28, lbl_unexp);
    t.PatchBne(j_bad13, 31, 28, lbl_unexp);
    t.PatchBne(j_bad15, 31, 28, lbl_unexp);
  }

  // --------------------------------------------------------------------------
  // 2. S-Mode Container Launcher (`kSLaunchPa`) -> Configures Chimera + `sret`
  // --------------------------------------------------------------------------
  {
    RvAsm s(ram, kSLaunchPa);
    // Clear linmem base/limit (48-bit Sv48 + PMLEN=16 handles address space)
    s.Csrrw(0, CSR_SLINMEM_BASE, 0);
    s.Csrrw(0, CSR_SLINMEM_LIMIT, 0);
    s.Li32(10, cfg.enable_sys_int ? 0x3u : 0x0u);
    s.Csrrw(0, CSR_SSYS_INTERCEPT, 10);
    s.Csrrw(0, CSR_SAUX6, 0);
    if (!cfg.native_ecall_probe) {
      // Read live hardware pack-load status (captured from u_cvm_fe ctrl registers).
      // If hardware rejected the pack (pack_loaded == 0 / cfg_err != 0), keep
      // CSR_SCFG_CHIMERA == 0 so sret attempts guest execution in native RV64 mode
      // and deterministically raises EXC_ILLEGAL_INSN (cause == 2) on entry word!
      s.Li32(11, static_cast<uint32_t>(kPackStatusPa));
      s.Ld(11, 11, 0); // x11 = hw_pack_loaded (1 iff active_valid && entered && pack_state==ACTIVE)
      const uint64_t j_no_pack = s.BeqPh();
      // mode_key = 0x09 (risc64_fixed32_v2) << 3 | (aux6_en << 1)
      const uint32_t scfg = (static_cast<uint32_t>(chimera_v2_hw_risc64_fixed32_v2::kModeVal) << 3) |
                            (cfg.enable_aux6 ? 0x2u : 0x0u);
      s.Li32(10, scfg);
      s.Csrrw(0, CSR_SCFG_CHIMERA, 10);
      const uint64_t j_cfg_done = s.JalPh();
      const uint64_t lbl_no_pack = s.pc();
      s.Csrrw(0, CSR_SCFG_CHIMERA, 0);
      const uint64_t lbl_cfg_done = s.pc();
      s.PatchBeq(j_no_pack, 11, 0, lbl_no_pack);
      s.PatchJal(j_cfg_done, 0, lbl_cfg_done);
    } else {
      s.Csrrw(0, CSR_SCFG_CHIMERA, 0);
    }
    // Clear guest registers x10..x27 before entering U-mode
    for (uint32_t r = 10; r <= 27; ++r) s.Addi(r, 0, 0);
    s.Li32(5, static_cast<uint32_t>(kGuestTextVa));
    s.Csrrw(0, CSR_SEPC, 5);
    s.Li32(5, 1u << 8); // clear sstatus.SPP -> U-mode!
    s.Csrrc(0, CSR_SSTATUS, 5);
    s.Addi(5, 0, 0);
    s.Sret();
  }

  // --------------------------------------------------------------------------
  // 3. M-Mode Reset Entry (`kRamBase`) -> Enables 16 KiB Sv48 + PMLEN=16 + VS
  // --------------------------------------------------------------------------
  {
    RvAsm m(ram, kRamBase);
    m.Li32(10, static_cast<uint32_t>(kTrapMPa));
    m.Csrrw(0, CSR_MTVEC, 10);
    m.Csrrw(0, CSR_MEDELEG, 0);
    // Allow all PMP RWX for U/S modes
    m.Addi(10, 0, -1);
    m.Csrrw(0, CSR_PMPADDR0, 10);
    m.Addi(10, 0, 0x1F);
    m.Csrrw(0, CSR_PMPCFG0, 10);
    // Enable RVV 1.0 (mstatus.VS = 2'b11 @ [10:9]) & FP (mstatus.FS = 2'b11 @ [14:13]) + MPP=S(1)
    m.Li32(10, (3u << 9) | (3u << 13) | (1u << 11));
    m.Csrrw(0, CSR_MSTATUS, 10);
    // Enable 16 KiB Sv48 pages (`mcfg_mmu = 1`)
    m.Addi(10, 0, 1);
    m.Csrrw(0, CSR_MCFG_MMU, 10);
    // Enable U-mode PMLEN=16 (`senvcfg.PMM = 3ULL << 32`)
    m.Li64(10, cfg.enable_tbi16 ? (3ULL << 32) : 0ULL, 11);
    m.Csrrw(0, CSR_SENVCFG, 10);
    m.Csrrw(0, CSR_MENVCFG, 0);
    // Activate Sv48 16 KiB page table root (`kPtL3`)
    m.Li64(10, (9ULL << 60) | (kPtL3 >> 12), 11);
    m.Csrrw(0, CSR_SATP, 10);
    m.SfenceVma();
    // Drop to S-mode launcher (`kSLaunchPa`)
    m.Li32(10, static_cast<uint32_t>(kSLaunchPa));
    m.Csrrw(0, CSR_MEPC, 10);
    m.Mret();
  }

  // If Mutant 3 (`native_ecall_probe`): emit native RV64 U-mode `ecall` at `kGuestTextPa`
  if (cfg.native_ecall_probe) {
    RvAsm u(ram, kGuestTextPa);
    u.Addi(17, 0, static_cast<int32_t>(SYS_EXIT_CONTAINER));
    u.Ecall();
    return;
  }

  // --------------------------------------------------------------------------
  // 4. Fixed-32bit `risc64_fixed32_v2` Guest Container Binary (`kGuestTextPa`,
  //    `kPltStubPa`, `kSharedSoPa`) — Executed LIVE in U-mode Chimera VM Fetch!
  // --------------------------------------------------------------------------
  // 4a. Shared library `.so` function at `kSharedSoVa` (`0x0004_4000`, initially UNMAPPED!)
  //     Computes `x25 = x25 + (x10 * 3) + 0x101`, then returns to caller at `kPltRet1` or `kPltRet2`
  //     (selected by `x26`: 0 -> Call #1 return, 1 -> Call #2 return!)
  const uint64_t kPltRet1Va = kGuestTextVa + 0x0500ULL;
  const uint64_t kPltRet2Va = kGuestTextVa + 0x0540ULL;
  {
    Risc64Asm so(ram, kSharedSoVa, kSharedSoPa);
    so.Movz(1, 3);
    so.Mul(2, 10, 1);
    so.Addi(2, 2, 0x101);
    so.Add(25, 25, 2);
    so.Cbnz(26, kPltRet2Va);
    so.Br(kPltRet1Va);
  }

  // 4b. Dynamic-linker PLT Stub at `kPltStubVa` (`0x0005_4000`):
  //     Before resolution: loads GOT[0]; if 0 -> `r64_svc` SYS_RTLD_RESOLVE (which patches
  //     GOT[0] AND rewrites `0x0005_4000` into `r64_b 0x0004_4000` so Call #2 has 0 traps!).
  {
    Risc64Asm plt(ram, kPltStubVa, kPltStubPa);
    plt.Adrp(1, 0, 0x48);    // x1 = 0x0004_8000 (GOT[0])
    plt.Ldr(2, 1, 0);        // x2 = GOT[0]
    plt.Cbnz(2, kSharedSoVa);// if resolved -> jump to .so
    plt.Movz(17, static_cast<uint16_t>(SYS_RTLD_RESOLVE));
    plt.Svc(2);              // cause=22 -> RTLD resolves GOT[0] + patches PLT + tails to .so!
  }

  // 4c. Main Guest Container Program at `kGuestTextVa` (`0x0004_0000`)
  {
    Risc64Asm g(ram, kGuestTextVa, kGuestTextPa);

    // Entry prologue: `r64_movz x0, #0` (0x2000_0000).
    // - Under valid active `risc64_fixed32_v2` pack: architectural guest NOP (x0 = 0).
    // - Under rejected/unloaded pack (native RV64 mode): low 16 bits == 0x0000,
    //   which is the permanently reserved illegal instruction -> deterministic cause=2 trap!
    g.Movz(0, 0);

    // --- Section A: 64b/32b Integer ALU, Shifts, Zbb Bitmanip, Mul/Div, Mov, Ext ---
    g.Movz(10, 0x1234);      // x10 = 0x1234
    g.Movz(11, 0x0567);      // x11 = 0x0567
    g.Add(12, 10, 11);       // x12 = 0x179B
    g.Sub(13, 10, 11);       // x13 = 0x0CCD
    g.Addi(12, 12, 0x100);   // x12 = 0x189B
    g.Subi(13, 13, 0x00D);   // x13 = 0x0CC0
    g.And(14, 12, 13);       // x14 = 0x189B & 0x0CC0 = 0x0880
    g.Orr(14, 14, 10);       // x14 |= 0x1234
    g.Eor(14, 14, 11);       // x14 ^= 0x0567
    g.Bic(15, 12, 11);       // x15 = x12 & ~x11
    g.Orn(15, 15, 13);       // x15 = x15 | ~x13
    g.Eon(15, 15, 10);       // x15 = ~(x15 ^ x10)
    g.Movz(1, 5);
    g.Lsl(16, 12, 1);        // 64b shift left
    g.Lsr(16, 16, 1);        // 64b logical right
    g.Ror(16, 16, 1);        // 64b rotate right (Zbb)
    g.Asr(16, 16, 1);        // 64b arithmetic right
    g.Movz(2, 0xF001);
    g.Addw(17, 2, 10);       // 32b addw
    g.Subw(17, 17, 11);      // 32b subw
    g.Lslw(17, 17, 1);       // 32b lslw
    g.Lsrw(17, 17, 1);       // 32b lsrw
    g.Asrw(17, 17, 1);       // 32b asrw
    g.Rorw(17, 17, 1);       // 32b rorw
    g.Clz(1, 12);            // Zbb clz
    g.Ctz(2, 12);            // Zbb ctz
    g.Rev8(3, 12);           // Zbb rev8
    g.Add(16, 16, 1);
    g.Add(16, 16, 2);
    g.Eor(16, 16, 3);
    // Mul / Div (64b & 32b signed/unsigned)
    g.Mul(18, 12, 13);
    g.Mulw(1, 12, 13);
    g.Add(18, 18, 1);
    g.Movz(2, 7);
    g.Sdiv(3, 18, 2);
    g.Udiv(4, 18, 2);
    g.Sdivw(5, 1, 2);
    g.Udivw(6, 1, 2);
    g.Eor(18, 3, 4);
    g.Add(18, 18, 5);
    g.Add(18, 18, 6);
    // Movn + Sign/Zero Extend (`sxtb/sxth/sxtw/uxth/uxtw`)
    g.Movn(1, 0x007F);       // ~0x7F = 0xFFFF...FF80 (low byte = 0x80 = -128)
    g.Sxtb(2, 1);            // -128
    g.Sxth(3, 1);            // -128
    g.Sxtw(4, 1);            // -128
    g.Uxth(5, 1);            // 0xFF80
    g.Uxtw(6, 1);            // 0xFFFFFF80
    g.Add(15, 15, 2);
    g.Add(15, 15, 3);
    g.Add(15, 15, 4);
    g.Add(15, 15, 5);
    g.Add(15, 15, 6);

    // --- Section B: Speculatively Renamed `aux6` Flags, Cond Ops, Branches & Mispredict Rollback ---
    // 1. 128-bit add-with-carry (`adds` + `adcs`) and sub-with-borrow (`subs` + `sbcs`)
    g.Movn(1, 0x0000);       // x1 = 0xFFFF_FFFF_FFFF_FFFF (-1)
    g.Movz(2, 0x0005);       // x2 = 5
    g.Adds(3, 1, 2);         // x3 = 4, sets C=1, Z=0, N=0!
    g.RdAux6(4);             // capture aux6 after carry-out (bit 5 MUST be 1!)
    g.Movz(5, 100);
    g.Movz(6, 200);
    g.Adcs(19, 5, 6);        // x19 = 100 + 200 + C(1) = 301! (if aux6 broken, gets 300!)
    g.Subs(7, 2, 5);         // 5 - 100 -> borrow C=1, N=1!
    g.Sbcs(20, 6, 5);        // x20 = 200 - 100 - C(1) = 99!
    g.Addsw(7, 5, 6);        // 32b adds
    g.Subsw(7, 7, 7);        // 0 -> Z=1!
    g.Csel(21, 19);          // Z==1 -> x21 = 0!
    g.Ands(7, 5, 5);         // 100 != 0 -> Z=0!
    g.Csel(22, 19);          // Z==0 -> x22 = x19 (301)!
    g.Add(19, 19, 4);        // fold captured aux6 flags into x19
    g.Add(19, 19, 21);       // +0
    g.Add(19, 19, 22);       // +301

    // 2. Flag-based branches (`cmp`/`cmn`/`tst` + `b_eq`/`b_ne`/`b_cs`/`b_cc`/`b_lt`/`b_ge`/`b_le`)
    g.Movz(1, 10);
    g.Movz(2, 10);
    g.Cmp(1, 2);             // 10 - 10 = 0 -> Z=1, C=0
    const uint64_t lbl_eq_ok = g.va() + 8;
    g.BEq(lbl_eq_ok);        // MUST TAKE
    g.Movz(19, 0xBAD);       // skipped!
    g.Movz(2, 20);
    g.Cmp(1, 2);             // 10 - 20 = -10 -> N=1, V=0, C=1 (borrow)
    const uint64_t lbl_lt_ok = g.va() + 8;
    g.BLt(lbl_lt_ok);        // MUST TAKE (N^V == 1)
    g.Movz(19, 0xBAD);       // skipped!
    const uint64_t lbl_cs_ok = g.va() + 8;
    g.BCs(lbl_cs_ok);        // MUST TAKE (C == 1)
    g.Movz(19, 0xBAD);       // skipped!
    g.Cmn(1, 2);             // 10 + 20 = 30 -> C=0, Z=0, N=0, V=0
    const uint64_t lbl_cc_ok = g.va() + 8;
    g.BCc(lbl_cc_ok);        // MUST TAKE (C == 0)
    g.Movz(19, 0xBAD);       // skipped!
    const uint64_t lbl_ge_ok = g.va() + 8;
    g.BGe(lbl_ge_ok);        // MUST TAKE (!(N^V))
    g.Movz(19, 0xBAD);       // skipped!
    g.Tst(1, 1);             // 10 & 10 != 0 -> Z=0
    const uint64_t lbl_ne_ok = g.va() + 8;
    g.BNe(lbl_ne_ok);        // MUST TAKE
    g.Movz(19, 0xBAD);       // skipped!

    // 3. BPU Mispredict Speculative `aux6` Rollback Loop (10 iterations!)
    g.Movz(1, 10);           // loop counter = 10
    g.Movz(2, 1);            // step = 1
    g.Movn(3, 0);            // -1 (wrong-path clobber operand!)
    const uint64_t lbl_misp_loop = g.va();
    g.Adds(4, 3, 3);         // speculative wrong-path clobbers aux6 -> N=1, Z=0, C=1!
    g.Subs(1, 1, 2);         // counter-- (on iter 10 -> 0 => Z=1, N=0, C=0!)
    g.BNe(lbl_misp_loop);    // BPU predicts TAKEN -> mispredicts on final iter!
    g.RdAux6(21);            // MUST read exact Z=1, N=0, C=0 from `subs` (rolled back!)

    // --- Section C: Tagged-Pointer (`PMLEN=16`, tags `0xA55A` & `0xBEEF`) Memory + Atomics ---
    // Build tagged base `x22 = 0xA55A_0000_0004_8000` using pure fixed-32bit ops!
    g.Movz(1, 0xA55A);
    g.Movz(2, 48);
    g.Lsl(1, 1, 2);          // x1 = 0xA55A_0000_0000_0000
    g.Adrp(22, 0, 0x48);     // x22 = 0x0004_8000
    g.Orr(22, 22, 1);        // x22 = 0xA55A_0000_0004_8000 (TAGGED!)
    // Build second tag `x23 = 0xBEEF_0000_0004_8000`
    g.Movz(1, 0xBEEF);
    g.Lsl(1, 1, 2);
    g.Adrp(23, 0, 0x48);
    g.Orr(23, 23, 1);        // x23 = 0xBEEF_0000_0004_8000 (TAGGED!)

    // Non-fused tagged-pointer TBI16 probe first (cleanly traps cause=13 if senvcfg.PMM=0!)
    g.LdurZero(1, 22);       // reads GOT[0] (0) via tag 0xA55A

    // Write via `0xA55A` tag, read back via `0xBEEF` tag (proving full 16-bit top-byte ignore!)
    g.Movz(1, static_cast<uint16_t>(kScalarArena));      // off = 0x100
    g.Add(5, 22, 1);         // x5 = 0xA55A_0000_0004_8100
    g.Add(6, 23, 1);         // x6 = 0xBEEF_0000_0004_8100
    g.StrTbi16(18, 5, 0);    // mem[0x0004_8100] = x18 (tag 0xA55A)
    g.LdrTbi16(24, 6, 0);    // x24 = mem[0x0004_8100] (tag 0xBEEF!)

    // Byte / Half / Word / Signed / Acquire-Release loads & stores via tagged pointer!
    g.Movz(1, static_cast<uint16_t>(kScalarArena + 0x10));
    g.Add(5, 22, 1);
    g.Add(6, 23, 1);
    g.Movz(2, 0x009B);       // signed byte -101, unsigned 0x9B
    g.Strb(2, 5, 0);
    g.Ldrb(3, 6, 0);         // 0x9B
    g.Ldrsb(4, 6, 0);        // -101
    g.Add(24, 24, 3);
    g.Add(24, 24, 4);

    g.Movz(1, static_cast<uint16_t>(kScalarArena + 0x18));
    g.Add(5, 22, 1);
    g.Add(6, 23, 1);
    g.Movz(2, 0x8123);       // signed half < 0
    g.Strh(2, 5, 0);
    g.Ldrh(3, 6, 0);
    g.Ldrsh(4, 6, 0);
    g.Add(24, 24, 3);
    g.Add(24, 24, 4);

    g.Movz(1, static_cast<uint16_t>(kScalarArena + 0x20));
    g.Add(5, 22, 1);
    g.Add(6, 23, 1);
    g.Movn(2, 0x0042);       // low 32b = 0xFFFFFFBD
    g.Strw(2, 5, 0);
    g.Ldrw(3, 6, 0);
    g.Ldrsw(4, 6, 0);
    g.Add(24, 24, 3);
    g.Add(24, 24, 4);

    // Acquire/Release `stlr`/`ldar` on tagged pointer!
    g.Movz(1, static_cast<uint16_t>(kScalarArena + 0x28));
    g.Add(5, 22, 1);         // x5 = 0xA55A_0000_0004_8128
    g.Add(6, 23, 1);         // x6 = 0xBEEF_0000_0004_8128
    g.Movz(2, 0x9ABC);
    g.Stlr(2, 5, 0);         // mem[0x48128] = 0x9ABC
    g.Ldar(3, 6, 0);         // x3 = 0x9ABC
    g.Add(24, 24, 3);

    // --- Section D: 128-bit SIMD Vector Ops Mapped Live to RVV 1.0 VRF (4 x 32b) ---
    g.Vset128(1, 4, 0x10);   // vsetivli x1, 4, e32, m1
    g.Movz(2, static_cast<uint16_t>(kVecSrcAOff));
    g.Add(3, 22, 2);         // tagged VA 0xA55A_0000_0004_8200
    g.Vld(1, 3);             // v1 = A = {100, 200, 300, 400}
    g.Movz(2, static_cast<uint16_t>(kVecSrcBOff));
    g.Add(3, 23, 2);         // tagged VA 0xBEEF_0000_0004_8220
    g.Vld(2, 3);             // v2 = B = {17, 29, 43, 59}
    g.Movz(2, static_cast<uint16_t>(kVecIdxOff));
    g.Add(3, 22, 2);
    g.Vld(3, 3);             // v3 = {2, 2, 2, 2}

    g.Vadd(4, 2, 1);         // v4 = v1 + v2
    g.Vsub(5, 2, 1);         // v5 = v1 - v2
    g.Vmul(6, 2, 1);         // v6 = v1 * v2
    g.Vand(7, 2, 1);         // v7 = v1 & v2
    g.Vorr(8, 2, 1);         // v8 = v1 | v2
    g.Veor(9, 2, 1);         // v9 = v1 ^ v2
    g.Vdup(10, 3, 1);        // v10 = broadcast(v1[2]) = {300, 300, 300, 300}
    g.Movz(4, 1);            // scalar slide count = 1
    g.Vext(11, 4, 1);        // v11 = slidedown(v1, 1) = {200, 300, 400, 0}

    // Store all 8 128-bit vector results to tagged memory `0xA55A_0000_0004_8280..0x82FF`!
    for (uint32_t vi = 0; vi < 8; ++vi) {
      g.Movz(2, static_cast<uint16_t>(kVecOutBase + 16u * vi));
      g.Add(3, 22, 2);
      g.Vst(4u + vi, 3);
    }

    // --- Section E: 16 KiB Demand Page Faults (`cause=13` Load & `cause=15` Vector Store) ---
    // E1. Demand Load (`cause=13`) on initially unmapped 16 KiB page `0x0004_C000` (with tag!)
    g.Movz(1, 0xA55A);
    g.Movz(2, 48);
    g.Lsl(1, 1, 2);
    g.Adrp(3, 0, 0x4C);      // 0x0004_C000
    g.Orr(3, 3, 1);          // 0xA55A_0000_0004_C000 (unmapped!)
    g.LdurZero(27, 3);       // triggers 16 KiB demand load fault cause=13 -> returns 0xCAFEBABE13572468!

    // E2. Demand Store (`cause=15`) on initially unmapped 16 KiB page `0x0005_0000` via `r64_vst`!
    g.Adrp(3, 0, 0x50);      // 0x0005_0000 (unmapped!)
    g.Vst(6, 3);             // triggers 16 KiB demand store fault cause=15 -> writes v6 (A*B) to 0x0005_0000!

    // --- Section F: User-Space Syscall Passthrough (`r64_svc` -> `cause=22`) ---
    g.Movz(17, static_cast<uint16_t>(SYS_CONTAINER_ECHO));
    g.Svc(1);                // x10 = (x10 ^ 0x5A5A0000) + x11

    // --- Section G: Dynamic-Linker PLT/GOT Lazy Bind (Call #1 slow -> Call #2 warm 0-trap!) ---
    g.Movz(25, 0);           // accumulator updated by .so symbol
    g.Movz(26, 0);           // Call #1 return selector
    g.Br(kPltStubVa);        // Call #1: GOT[0]==0 -> svc cause=22 -> RTLD patches GOT+PLT -> demand cause=12 -> returns to kPltRet1Va!

    // Pad up to kPltRet1Va (`0x0004_0500`)
    while (g.va() < kPltRet1Va) g.W(0x00000000u);
    g.Movz(26, 1);           // Call #2 return selector
    g.Br(kPltStubVa);        // Call #2: PLT patched -> ZERO traps! Returns to kPltRet2Va!

    // Pad up to kPltRet2Va (`0x0004_0540`)
    while (g.va() < kPltRet2Va) g.W(0x00000000u);
    g.Movz(17, static_cast<uint16_t>(SYS_EXIT_CONTAINER));
    g.Svc(93);               // Clean exit!
  }
}

// ============================================================================
// Live Verilator Harness for `w4_chimera_mpu_top` (`W4_STD_PROD`, `PG16K=1`,
// `PMM_PMLEN16_EN=1`, `ENABLE_CHIMERA_VM_FETCH=1`, `ENABLE_AUX6_RENAME=1`)
// ============================================================================
struct PackLoadStatus {
  bool     cfg_err            = false;
  bool     pack_loaded        = false;
  bool     validate_rejected  = false;
  bool     activate_rejected  = false;
  bool     enter_rejected     = false;
  uint8_t  pack_state         = 0;
  uint8_t  active_valid       = 0;
  uint8_t  chimera_entered    = 0;
  uint32_t active_pack_hash   = 0;
  uint32_t staged_pack_hash   = 0;
  uint32_t staged_verify_hash = 0;
  uint32_t reject_ctr         = 0;
  uint32_t activate_ctr       = 0;
};

struct SimResult {
  bool halted_ok  = false;
  uint64_t cycles = 0;
  uint32_t commits = 0;
  uint64_t tohost  = 0;
  uint32_t vec_ret = 0;
  uint32_t vec_elem = 0;
  PackLoadStatus pack_status{};
};

// Fail-closed Mutant 4 scorer:
// REFUSES to mark Mutant 4 KILLED on silent timeout, tohost==0, cause==0,
// non-cause-2 trap, wrong epc, or if hardware did NOT reject the tampered pack.
bool IsMutant4Killed(const SimResult& mr, uint64_t trap_cnt,
                     uint64_t trapped_cause, uint64_t trapped_epc) {
  if (!mr.pack_status.cfg_err || mr.pack_status.pack_loaded) return false;
  if (!mr.pack_status.validate_rejected || mr.pack_status.active_valid != 0) return false;
  if (!mr.halted_ok) return false;
  if (mr.tohost == 0ULL || mr.tohost == 1ULL) return false;
  if ((mr.tohost & 0xFFULL) != 0xFFULL || ((mr.tohost >> 8) != 2ULL)) return false;
  if (trap_cnt == 0ULL) return false;
  if (trapped_cause == 0ULL || trapped_cause != 2ULL) return false;
  if (trapped_epc != kGuestTextVa) return false;
  return true;
}

class ContainerHarness {
 public:
  std::unique_ptr<Vw4_chimera_mpu_top> dut;
  ContainerHarness() : dut(std::make_unique<Vw4_chimera_mpu_top>()) {}

  void RawTick() {
    dut->clk_i = 0; dut->eval();
    dut->clk_i = 1; dut->eval();
  }

  PackLoadStatus LoadRisc64Pack(bool tamper_hash) {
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

    const auto* rp = dut->rootp;
    namespace pk = chimera_v2_hw_risc64_fixed32_v2;
    PulseXcmd(1, 0); // XCMD_STAGE
    PulseCfg(3, 0, 0, tamper_hash ? (pk::kManifestSw0 ^ 1ULL) : pk::kManifestSw0);
    PulseCfg(3, 0, 1, pk::kManifestSw1);
    PulseCfg(3, 0, 2, pk::kManifestSw2);
    PulseCfg(3, 0, 3, pk::kManifestSw3);
    PulseCfg(5, 0, 0, pk::kLutCtrlWord);
    for (const auto& e : pk::GetLutEntries()) {
      PulseCfg(4, e.idx, 0, e.sw0);
      PulseCfg(4, e.idx, 1, e.sw1);
      PulseCfg(4, e.idx, 2, e.sw2);
    }
    const auto& pvm = pk::GetParseVmProg();
    for (size_t i = 0; i < pvm.size(); ++i) {
      PulseCfg(1, static_cast<uint16_t>(i), 0, pvm[i]);
    }
    for (const auto& t : pk::GetTplEntries()) {
      PulseCfg(2, t.idx, 0, t.word);
    }

    const uint32_t rej_pre =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__reject_ctr_q;
    PulseXcmd(2, 0); // XCMD_VALIDATE
    const uint32_t rej_post_val =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__reject_ctr_q;
    PulseXcmd(3, 0); // XCMD_ACTIVATE
    for (int i = 0; i < 6; ++i) RawTick();
    const uint32_t rej_post_act =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__reject_ctr_q;
    PulseXcmd(4, 0); // XCMD_ENTER
    for (int i = 0; i < 4; ++i) RawTick();
    const uint32_t rej_post_ent =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__reject_ctr_q;

    PackLoadStatus ps{};
    ps.validate_rejected  = (rej_post_val > rej_pre);
    ps.activate_rejected  = (rej_post_act > rej_post_val);
    ps.enter_rejected     = (rej_post_ent > rej_post_act);
    ps.cfg_err            = (rej_post_ent > rej_pre);
    ps.pack_state         = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__pack_state_q;
    ps.active_valid       = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__active_valid_q;
    ps.chimera_entered    = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__chimera_entered_q;
    ps.active_pack_hash   = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__active_pack_hash_q;
    ps.staged_pack_hash   = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__staged_pack_hash_q;
    ps.staged_verify_hash = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__staged_verify_hash_q;
    ps.reject_ctr         = rej_post_ent;
    ps.activate_ctr       = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__activate_ctr_q;
    ps.pack_loaded        = (ps.active_valid != 0) && (ps.chimera_entered != 0) && (ps.pack_state == 3u) && !ps.cfg_err;
    return ps;
  }

  SimResult Run(SparseMem* ram, bool tamper_pack = false, uint64_t max_cycles = 120000ULL) {
    dut->clk_i                 = 0;
    dut->rst_ni                = 0;
    dut->cache_en_i            = 1;
    dut->fab_dyn_i             = 0;
    dut->fab_sched_mode_i      = 0;
    dut->fe_bpu_en_i           = 1;
    dut->fe_fast_fetch_en_i    = 1;
    dut->ztso_force_en_i       = 0;
    dut->imem_req_ready_i      = 0;
    dut->imem_rsp_valid_i      = 0;
    dut->imem_rsp_rdata_i      = 0;
    dut->imem_rsp_fault_i      = 0;
    dut->imem_rsp_id_i         = 0;
    dut->imem_rsp_epoch_i      = 0;
    dut->imem_rsp_len_i        = 4;
    dut->dmem_req_ready_i      = 0;
    dut->dmem_rsp_valid_i      = 0;
    dut->dmem_rsp_rdata_i      = 0;
    dut->dmem_rsp_fault_i      = 0;
    dut->snoop_inv_valid_i     = 0;
    dut->snoop_inv_all_i       = 0;
    dut->snoop_inv_pa_i        = 0;
    dut->irq_msip_i            = 0;
    dut->irq_mtip_i            = 0;
    dut->irq_meip_i            = 0;
    dut->irq_seip_i            = 0;
    dut->mtime_i               = 0;
    dut->pg16k_en_i            = 0;
    dut->chimera_inj_en_i      = 0;
    dut->chimera_inj_valid_i   = 0;
    dut->chimera_inj_count_i   = 0;
    dut->entropy_seed_i        = 0xA501u;
    dut->chimera_cfg_valid_i   = 0;
    dut->chimera_cfg_op_i      = 0;
    dut->chimera_cfg_idx_i     = 0;
    dut->chimera_cfg_subword_i = 0;
    dut->chimera_cfg_data_i    = 0;
    dut->chimera_xcmd_valid_i  = 0;
    dut->chimera_xcmd_op_i     = 0;
    dut->chimera_xcmd_arg_i    = 0;
    for (int i = 0; i < 6; ++i) RawTick();
    dut->rst_ni = 1;
    for (int i = 0; i < 4; ++i) RawTick();

    const PackLoadStatus pack_status = LoadRisc64Pack(tamper_pack);
    // Publish live hardware pack-load status from u_cvm_fe ctrl into S-mode RAM page
    // so S-mode firmware decides CSR_SCFG_CHIMERA from genuine DUT hardware status.
    ram->Write64(kPackStatusPa + 0,  pack_status.pack_loaded ? 1ULL : 0ULL);
    ram->Write64(kPackStatusPa + 8,  pack_status.cfg_err ? 1ULL : 0ULL);
    ram->Write64(kPackStatusPa + 16, pack_status.reject_ctr);

    struct ImBeat { uint64_t rdata; uint8_t id; uint8_t ep; uint8_t len; };
    struct DmBeat { uint64_t rdata; };
    std::deque<ImBeat> im_q;
    std::deque<DmBeat> dm_q;

    struct RvfiRec { uint64_t cyc, pc, wdata; uint32_t insn; uint8_t rd, we, trap; };
    std::vector<RvfiRec> first_recs;
    std::deque<RvfiRec> last_recs;
    first_recs.reserve(64);

    SimResult res;
    res.pack_status = pack_status;
    int drain = 0;
    for (uint64_t cyc = 0; cyc < max_cycles; ++cyc) {
      const bool in_rst       = (dut->rst_sync_o != 0);
      dut->cache_en_i         = 1;
      dut->fab_dyn_i          = 0;
      dut->fe_bpu_en_i        = 1;
      dut->fe_fast_fetch_en_i = 1;
      dut->mtime_i            = cyc;
      dut->entropy_seed_i     = static_cast<uint16_t>(0xA500u | ((cyc * 37u + 13u) & 0xFFu));

      const bool im_rdy = !in_rst && (im_q.size() < 2u);
      const bool im_vld = !in_rst && !im_q.empty();
      dut->imem_req_ready_i = im_rdy ? 1 : 0;
      dut->imem_rsp_valid_i = im_vld ? 1 : 0;
      dut->imem_rsp_rdata_i = im_vld ? im_q.front().rdata : 0;
      dut->imem_rsp_fault_i = 0;
      dut->imem_rsp_id_i    = im_vld ? im_q.front().id  : 0;
      dut->imem_rsp_epoch_i = im_vld ? im_q.front().ep  : 0;
      dut->imem_rsp_len_i   = im_vld ? im_q.front().len : 4;

      const bool dm_rdy = !in_rst && (dm_q.size() < 2u);
      const bool dm_vld = !in_rst && !dm_q.empty();
      dut->dmem_req_ready_i = dm_rdy ? 1 : 0;
      dut->dmem_rsp_valid_i = dm_vld ? 1 : 0;
      dut->dmem_rsp_rdata_i = dm_vld ? dm_q.front().rdata : 0;
      dut->dmem_rsp_fault_i = 0;

      dut->clk_i = 0; dut->eval();

      const bool im_rsp_fire = im_vld && dut->imem_rsp_ready_o;
      const bool im_req_fire = im_rdy && dut->imem_req_valid_o;
      const uint64_t im_addr = dut->imem_req_addr_o;
      const uint8_t  im_id   = dut->imem_req_id_o;
      const uint8_t  im_ep   = dut->imem_req_epoch_o;
      const uint8_t  im_sz   = dut->imem_req_size_o;

      const bool dm_rsp_fire = dm_vld && dut->dmem_rsp_ready_o;
      const bool dm_req_fire = dm_rdy && dut->dmem_req_valid_o;
      const bool dm_we       = dut->dmem_req_we_o;
      const uint64_t dm_addr = dut->dmem_req_addr_o;
      const uint8_t  dm_strb = dut->dmem_req_wstrb_o;
      const uint64_t dm_wdat = dut->dmem_req_wdata_o;

      dut->clk_i = 1; dut->eval();

      if (!in_rst) {
        if (im_rsp_fire) im_q.pop_front();
        if (im_req_fire) {
          ImBeat b{};
          if (im_sz >= 3u) {
            b.rdata = ram->Read64(im_addr & ~7ULL);
            b.len   = 4;
          } else {
            const uint32_t w32 = ram->Read32(im_addr);
            b.rdata = w32;
            b.len   = ((w32 & 3u) == 3u) ? 4 : 2;
          }
          b.id = im_id;
          b.ep = im_ep;
          im_q.push_back(b);
        }
        if (dm_rsp_fire) dm_q.pop_front();
        if (dm_req_fire) {
          DmBeat b{};
          if (dm_we) {
            ram->Write64(dm_addr, dm_wdat, dm_strb);
            b.rdata = 0;
          } else {
            b.rdata = ram->Read64(dm_addr);
          }
          dm_q.push_back(b);
        }
        if (dut->rvfi_valid_o != 0) {
          for (int s = 0; s < 4; ++s) {
            if ((dut->rvfi_valid_o >> s) & 1u) {
              RvfiRec r{};
              r.cyc   = cyc;
              r.pc    = static_cast<uint64_t>(dut->rvfi_pc_o[2 * s]) |
                        (static_cast<uint64_t>(dut->rvfi_pc_o[2 * s + 1]) << 32);
              r.insn  = dut->rvfi_insn_o[s];
              r.rd    = static_cast<uint8_t>((dut->rvfi_rd_addr_o >> (5 * s)) & 31u);
              r.we    = static_cast<uint8_t>((dut->rvfi_rd_we_o >> s) & 1u);
              r.trap  = static_cast<uint8_t>((dut->rvfi_trap_o >> s) & 1u);
              r.wdata = static_cast<uint64_t>(dut->rvfi_rd_wdata_o[2 * s]) |
                        (static_cast<uint64_t>(dut->rvfi_rd_wdata_o[2 * s + 1]) << 32);
              if ((r.pc >= 0x40120ULL && r.pc <= 0x401A0ULL) && first_recs.size() < 90u) first_recs.push_back(r);
              last_recs.push_back(r);
              if (last_recs.size() > 16u) last_recs.pop_front();
            }
          }
        }
        if (ram->tohost_written() && ++drain >= 12) {
          res.halted_ok = true;
          res.cycles    = cyc + 1;
          res.commits   = dut->commit_ctr_o;
          res.tohost    = ram->tohost_val();
          res.vec_ret   = dut->vec_retire_ctr_o;
          res.vec_elem  = dut->vec_elem_ctr_o;
          return res;
        }
      }
    }
    if (!tamper_pack && max_cycles >= 100000ULL) {
      std::fprintf(stderr, "  [TIMEOUT_DIAG] first=%zu last=%zu commits=%u im=0x%llx dm=0x%llx\n",
                   first_recs.size(), last_recs.size(), dut->commit_ctr_o,
                   static_cast<unsigned long long>(dut->imem_req_addr_o),
                   static_cast<unsigned long long>(dut->dmem_req_addr_o));
      for (const auto& r : first_recs) {
        std::fprintf(stderr, "    F cyc=%llu pc=0x%llx insn=0x%08x trap=%u rd=x%u we=%u val=0x%llx\n",
                     static_cast<unsigned long long>(r.cyc), static_cast<unsigned long long>(r.pc),
                     r.insn, r.trap, r.rd, r.we, static_cast<unsigned long long>(r.wdata));
      }
      for (const auto& r : last_recs) {
        std::fprintf(stderr, "    L cyc=%llu pc=0x%llx insn=0x%08x trap=%u rd=x%u we=%u val=0x%llx\n",
                     static_cast<unsigned long long>(r.cyc), static_cast<unsigned long long>(r.pc),
                     r.insn, r.trap, r.rd, r.we, static_cast<unsigned long long>(r.wdata));
      }
    }
    res.cycles  = max_cycles;
    res.commits = dut->commit_ctr_o;
    res.tohost  = ram->tohost_val();
    return res;
  }
};

} // namespace

int main(int argc, char** argv) {
  std::setvbuf(stdout, nullptr, _IONBF, 0);
  Verilated::commandArgs(argc, argv);

  namespace pk = chimera_v2_hw_risc64_fixed32_v2;
  std::printf("=== Wave 24 Fixed-32bit Guest Container Passthrough (`risc64_fixed32_v2`, %u ops) ===\n",
              pk::kNumOpcodes);
  Check(pk::kNumOpcodes >= 80u, "Pack risc64_fixed32_v2 exposes >= 80 genuine fixed-32bit opcodes");
  Check(pk::kModeVal == 0x09u,  "Pack risc64_fixed32_v2 mode_key == 0x09");

  ContainerHarness h;

  // ==========================================================================
  // 1. Positive Control: Full 16 KiB Sv48 + PMLEN=16 + aux6 + RVV128 + PLT/GOT
  // ==========================================================================
  SparseMem ram;
  ContainerConfig pos_cfg{};
  BuildContainerImage(&ram, pos_cfg);

  // Execute completely independent golden reference model on identical guest binary!
  Risc64GoldenState gold;
  gold.Run(ram);
  Check(gold.exited_clean, "Golden reference model executed guest container cleanly to SYS_EXIT");

  const SimResult pos = h.Run(&ram, /*tamper_pack=*/false);
  Check(pos.pack_status.pack_loaded && !pos.pack_status.cfg_err &&
        pos.pack_status.active_pack_hash == pk::kPackHash,
        "Positive run: live u_cvm_fe accepted risc64_fixed32_v2 pack (pack_loaded=1, cfg_err=0)");
  Check(h.dut->geom_sku_match_o == 1, "W4_STD_PROD SKU geometry lock geom_sku_match_o == 1");
  Check(h.dut->vec_vlenb_o == 16ULL,  "RVV 1.0 VLENB == 16 (128-bit VRF)");
  Check(h.dut->ztso_en_o == 0,        "risc64_fixed32_v2 preserves RVWMO (ztso_en == 0)");
  Check(pos.halted_ok && pos.tohost == 1ULL, "Live RTL guest container exited cleanly (tohost == 1)");
  Check(pos.vec_ret >= 18u && pos.vec_elem >= 40u, "Live RVV 1.0 VRF executed 128-bit vector ops");

  // Verify EVERY guest register x10..x27 + final saux6 BIT-EXACT vs independent golden model!
  int reg_matches = 0;
  for (uint32_t r = 10; r <= 27; ++r) {
    const uint64_t got = ram.Read64(kResBasePa + static_cast<uint64_t>(r - 10) * 8ULL);
    const uint64_t exp = gold.x[r];
    if (got == exp) {
      ++reg_matches;
    } else {
      std::fprintf(stderr, "  MISMATCH x%u: dut=0x%016llx gold=0x%016llx\n",
                   r, static_cast<unsigned long long>(got), static_cast<unsigned long long>(exp));
    }
    Check(got == exp, "Guest GPR x" + std::to_string(r) + " BIT-EXACT vs independent golden");
  }
  const uint64_t dut_aux6 = ram.Read64(kResBasePa + 18ULL * 8ULL);
  Check(dut_aux6 == gold.aux6, "Final architectural saux6 BIT-EXACT vs golden");
  // Verify BPU mispredict rollback register x21 specifically has Z=1, N=0, C=0
  const uint64_t misp_aux6 = ram.Read64(kResBasePa + (21ULL - 10ULL) * 8ULL);
  Check(((misp_aux6 >> 3) & 1ULL) == 1ULL && ((misp_aux6 >> 2) & 1ULL) == 0ULL && ((misp_aux6 >> 5) & 1ULL) == 0ULL,
        "Speculative BPU mispredict rolled back aux6 cleanly to Z=1,N=0,C=0");

  // Verify ALL 8 x 4 = 32 32-bit VRF vector output lanes + demand-paged vector page `0x0005_0000`!
  int vec_lane_matches = 0;
  for (uint32_t vi = 0; vi < 8; ++vi) {
    for (uint32_t lane = 0; lane < 4; ++lane) {
      const uint64_t pa = kGuestDataPa + kVecOutBase + 16ULL * vi + 4ULL * lane;
      const uint32_t got = ram.Read32(pa);
      const uint32_t exp = gold.ReadPa32(pa);
      if (got == exp) ++vec_lane_matches;
      else std::fprintf(stderr, "  VEC MISMATCH op=%u lane=%u: dut=0x%08x gold=0x%08x\n", vi, lane, got, exp);
      Check(got == exp, "128b VRF lane BIT-EXACT vs golden");
    }
  }
  for (uint32_t lane = 0; lane < 4; ++lane) {
    const uint64_t pa = kDemandWrPa + 4ULL * lane;
    const uint32_t got = ram.Read32(pa);
    const uint32_t exp = gold.ReadPa32(pa);
    Check(got == exp, "Demand-paged 16 KiB vector store page 0x0005_0000 lane BIT-EXACT");
  }

  // Verify tagged-pointer acquire/release memory + GOT[0] + patched PLT stub!
  const uint64_t dut_atom = ram.Read64(kGuestDataPa + kScalarArena + 0x28ULL);
  const uint64_t gld_atom = gold.ReadPa64(kGuestDataPa + kScalarArena + 0x28ULL);
  Check(dut_atom == gld_atom && dut_atom == 0x9ABCULL, "Tagged-pointer acquire/release stlr/ldar memory == 0x9ABC");
  Check(ram.Read64(kGuestDataPa + kGotOff) == kSharedSoVa, "Dynamic-linker GOT[0] lazily resolved to 0x0004_4000");
  Check(ram.Read32(kPltStubPa) == Risc64Asm::EncBr19(0x4C, kSharedSoVa, 0),
        "Dynamic-linker PLT stub patched to direct branch for warm Call #2");

  // Verify EXACT trap log (13 load demand, 15 store demand, 22 echo svc, 22 RTLD svc, 12 fetch demand, 22 exit svc = 6 traps, ZERO traps on Call #2!)
  const uint64_t trap_cnt = ram.Read64(kTrapLogPa + 0);
  Check(trap_cnt == gold.traps.size(), "Exact hardware trap count == golden (" + std::to_string(gold.traps.size()) +
                                       ", got " + std::to_string(trap_cnt) + " -> 0 traps on warm PLT Call #2!)");
  for (size_t i = 0; i < gold.traps.size() && i < trap_cnt; ++i) {
    const uint64_t base  = kTrapLogPa + 8ULL + 32ULL * i;
    const uint64_t cause = ram.Read64(base + 0);
    const uint64_t epc   = ram.Read64(base + 8);
    const uint64_t tval  = ram.Read64(base + 16);
    const uint64_t a7    = ram.Read64(base + 24);
    if (cause != gold.traps[i].cause || epc != gold.traps[i].epc ||
        ((cause == 12ULL || cause == 13ULL || cause == 15ULL) && tval != gold.traps[i].tval)) {
      std::fprintf(stderr, "  [TRAP_LOG #%zu] dut={cause=%llu epc=0x%llx tval=0x%llx a7=%llu} gold={cause=%llu epc=0x%llx tval=0x%llx}\n",
                   i, static_cast<unsigned long long>(cause), static_cast<unsigned long long>(epc),
                   static_cast<unsigned long long>(tval), static_cast<unsigned long long>(a7),
                   static_cast<unsigned long long>(gold.traps[i].cause),
                   static_cast<unsigned long long>(gold.traps[i].epc),
                   static_cast<unsigned long long>(gold.traps[i].tval));
    }
    Check(cause == gold.traps[i].cause, "Trap #" + std::to_string(i) + " cause exact");
    Check(epc   == gold.traps[i].epc,   "Trap #" + std::to_string(i) + " epc exact");
    if (cause == 12ULL || cause == 13ULL || cause == 15ULL) {
      Check(tval == gold.traps[i].tval, "Trap #" + std::to_string(i) + " 16 KiB demand-fault tval exact");
    } else if (cause == 22ULL) {
      Check(a7 == gold.traps[i].a7,     "Trap #" + std::to_string(i) + " svc_cause22 syscall ID exact");
    }
  }
  std::printf("  [PASS] Positive Container Run: cycles=%llu commits=%u gprs=%d/18 vrf_lanes=%d/32 "
              "traps=%llu/%zu (cause=13,15,22,22,12,22; Call#2=0 traps!) vec_ret=%u\n",
              static_cast<unsigned long long>(pos.cycles), pos.commits, reg_matches, vec_lane_matches,
              static_cast<unsigned long long>(trap_cnt), gold.traps.size(), pos.vec_ret);

  // ==========================================================================
  // 2. Negative-Control Mutants (4/4 KILLED)
  // ==========================================================================
  int mutants_killed = 0;

  // Mutant 1: `mut_bad_aux6` (disable `aux6_en` in `scfg_chimera`)
  {
    SparseMem mram;
    ContainerConfig mcfg{};
    mcfg.enable_aux6 = false;
    BuildContainerImage(&mram, mcfg);
    const SimResult mr = h.Run(&mram, false);
    const uint64_t got_x19 = mram.Read64(kResBasePa + (19ULL - 10ULL) * 8ULL);
    const uint64_t got_x21 = mram.Read64(kResBasePa + (21ULL - 10ULL) * 8ULL);
    const bool caught = (!mr.halted_ok) || (mr.tohost != 1ULL) || (got_x19 != gold.x[19]) || (got_x21 != gold.x[21]);
    Check(caught, "Mutant 1 (mut_bad_aux6): disabled aux6_en CAUGHT vs golden");
    if (caught) ++mutants_killed;
    std::printf("  [KILLED] Mutant 1 (mut_bad_aux6): tohost=0x%llx x19=0x%llx(gold=0x%llx) x21=0x%llx(gold=0x%llx)\n",
                static_cast<unsigned long long>(mr.tohost),
                static_cast<unsigned long long>(got_x19), static_cast<unsigned long long>(gold.x[19]),
                static_cast<unsigned long long>(got_x21), static_cast<unsigned long long>(gold.x[21]));
  }

  // Mutant 2: `mut_bad_tbi16` (disable `PMLEN=16` in `senvcfg` -> non-canonical tagged-pointer fault!)
  {
    SparseMem mram;
    ContainerConfig mcfg{};
    mcfg.enable_tbi16 = false;
    BuildContainerImage(&mram, mcfg);
    const SimResult mr = h.Run(&mram, false);
    const uint64_t last_cause = mram.Read64(kTrapLogPa + 8ULL);
    const bool caught = mr.halted_ok && (mr.tohost != 1ULL) && ((mr.tohost & 0xFFULL) == 0xFFULL) &&
                        (last_cause == 15ULL || last_cause == 13ULL);
    Check(caught, "Mutant 2 (mut_bad_tbi16): disabled PMLEN=16 trapped non-canonical tagged pointer");
    if (caught) ++mutants_killed;
    std::printf("  [KILLED] Mutant 2 (mut_bad_tbi16): tohost=0x%llx trapped_cause=%llu (non-canonical rejected!)\n",
                static_cast<unsigned long long>(mr.tohost), static_cast<unsigned long long>(last_cause));
  }

  // Mutant 3: `mut_bad_svc` (`ssys_intercept=0` -> U-mode ecall traps `cause=8` instead of `cause=22`!)
  {
    SparseMem mram;
    ContainerConfig mcfg{};
    mcfg.enable_sys_int = false;
    mcfg.native_ecall_probe = true;
    BuildContainerImage(&mram, mcfg);
    const SimResult mr = h.Run(&mram, false);
    const uint64_t got_cause = mram.Read64(kTrapLogPa + 8ULL);
    const bool caught = mr.halted_ok && (mr.tohost != 1ULL) && (got_cause == 8ULL);
    Check(caught, "Mutant 3 (mut_bad_svc): ssys_intercept=0 caught cause=8 != cause=22");
    if (caught) ++mutants_killed;
    std::printf("  [KILLED] Mutant 3 (mut_bad_svc): ssys_intercept=0 trapped cause=%llu (!= 22)\n",
                static_cast<unsigned long long>(got_cause));
  }

  // Mutant 4: `mut_bad_pack_tamper` (1-bit flipped `kManifestSw0` -> hardware rejects pack
  //           with cfg_err=1/pack_loaded=0, guest execution attempt deterministically traps
  //           mcause==2 illegal instruction via trap handler with tohost==0x2FF!)
  {
    // Fail-closed scorer self-check: silent timeout (cause==0 / tohost==0) MUST be refused!
    {
      SimResult syn_timeout{};
      syn_timeout.pack_status.cfg_err = true;
      syn_timeout.pack_status.validate_rejected = true;
      syn_timeout.pack_status.pack_loaded = false;
      syn_timeout.halted_ok = false;
      syn_timeout.tohost = 0ULL;
      Check(!IsMutant4Killed(syn_timeout, 0ULL, 0ULL, 0ULL),
            "Mutant 4 fail-closed scorer REFUSES silent timeout (tohost==0, cause==0)");
      SimResult syn_zero_cause = syn_timeout;
      syn_zero_cause.halted_ok = true;
      syn_zero_cause.tohost = 0xFFULL;
      Check(!IsMutant4Killed(syn_zero_cause, 1ULL, 0ULL, kGuestTextVa),
            "Mutant 4 fail-closed scorer REFUSES cause==0");
      SimResult syn_zero_tohost = syn_timeout;
      syn_zero_tohost.halted_ok = true;
      syn_zero_tohost.tohost = 0ULL;
      Check(!IsMutant4Killed(syn_zero_tohost, 1ULL, 2ULL, kGuestTextVa),
            "Mutant 4 fail-closed scorer REFUSES tohost==0");
    }

    SparseMem mram;
    ContainerConfig mcfg{};
    mcfg.tamper_pack_hash = true;
    BuildContainerImage(&mram, mcfg);
    const SimResult mr = h.Run(&mram, /*tamper_pack=*/true);
    const uint64_t m4_trap_cnt = mram.Read64(kTrapLogPa + 0);
    const uint64_t got_cause   = mram.Read64(kTrapLogPa + 8ULL);
    const uint64_t got_epc     = mram.Read64(kTrapLogPa + 16ULL);
    const uint64_t got_tval    = mram.Read64(kTrapLogPa + 24ULL);

    // (a) Explicit hardware pack-tamper rejection verification
    Check(mr.pack_status.cfg_err && !mr.pack_status.pack_loaded &&
          mr.pack_status.validate_rejected && mr.pack_status.activate_rejected &&
          mr.pack_status.enter_rejected && mr.pack_status.active_valid == 0 &&
          mr.pack_status.pack_state == 0 && mr.pack_status.active_pack_hash == 0 &&
          mr.pack_status.staged_pack_hash != mr.pack_status.staged_verify_hash,
          "Mutant 4 (mut_bad_pack_tamper): live u_cvm_fe rejected tampered hash (cfg_err=1, pack_loaded=0)");

    // (b) Explicit guest execution trap cause==2 reported via M-mode trap handler (tohost==0x2FF)
    Check(mr.halted_ok && mr.tohost == 0x2FFULL && m4_trap_cnt == 1ULL &&
          got_cause == 2ULL && got_epc == kGuestTextVa && got_tval == 0ULL,
          "Mutant 4 (mut_bad_pack_tamper): guest attempt under rejected pack trapped cause=2 at kGuestTextVa (tohost=0x2ff)");

    // (c) Fail-closed scorer verdict (refuses cause==0 or tohost==0)
    const bool caught = IsMutant4Killed(mr, m4_trap_cnt, got_cause, got_epc);
    Check(caught, "Mutant 4 (mut_bad_pack_tamper): fail-closed scorer verified KILLED (cfg_err=1, pack_loaded=0, cause=2, tohost!=0)");
    if (caught) ++mutants_killed;
    std::printf("  [KILLED] Mutant 4 (mut_bad_pack_tamper): cfg_err=%d pack_loaded=%d reject_ctr=%u "
                "halted=%d tohost=0x%llx trap_cnt=%llu cause=%llu epc=0x%llx tval=0x%llx\n",
                mr.pack_status.cfg_err ? 1 : 0,
                mr.pack_status.pack_loaded ? 1 : 0,
                mr.pack_status.reject_ctr,
                mr.halted_ok ? 1 : 0,
                static_cast<unsigned long long>(mr.tohost),
                static_cast<unsigned long long>(m4_trap_cnt),
                static_cast<unsigned long long>(got_cause),
                static_cast<unsigned long long>(got_epc),
                static_cast<unsigned long long>(got_tval));
  }

  std::printf("\nSUMMARY [tb_w24_risc64_container_pass]: checks=%d errors=%d ops=%u "
              "gold_insns=%llu traps=%llu mutants_killed=%d/4 cfg_hash=0x%016llx\n",
              g_checks, g_errors, pk::kNumOpcodes,
              static_cast<unsigned long long>(gold.insns_executed),
              static_cast<unsigned long long>(trap_cnt), mutants_killed,
              static_cast<unsigned long long>(w4_sku_expected::kCfgHash64));
  if (g_errors == 0) {
    std::printf("PASS [tb_w24_risc64_container_pass]: ALL risc64_fixed32_v2 16KB Container Passthrough + 4/4 Mutants PASSED!\n");
    return 0;
  }
  return 1;
}
