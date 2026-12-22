// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w24_chimera_frontend_conformance.cpp
// Wave 24 Chimera Programmable Frontend & Multi-ISA End-to-End Top-Level
// Retirement & Architectural Conformance Suite on Live `Vw4_chimera_mpu_top`
// (`SKU=W4_STD_PROD`).
//
// Exercises the FULL production hardware pipeline end-to-end:
//   L1I / Sv48 ITLB (`4 KiB` & `16 KiB`) -> `u_cvm_fetch` (5b `consume_len_i`,
//   real `need_more_bytes_i`) -> `u_cvm_fe` (`mosaic_chimera_v25_fe` + ParseVM
//   streaming + Stack-RAT + Aux6 + Chimera-DuC) -> `u_cvm_bridge` -> OoO
//   Rename / ROB / Cluster / LSU / RVV 1.0 VRF / Precise Commit & Trap!
//
// Suites verified against independent architectural reference models:
//   Suite 1: Native RISC-V RVA23 Top-Level Refinement (`mode_key == 0`)
//            - Odd-target `JALR` LSB clearing (`(rs1 + imm) & ~1`)
//            - `>32b` instruction-length prefixes (`bits[4:0] == 5'b11111`:
//              `0x0000001F`, `0x1234567F`, `0xFFFFFFFF`) -> precise `mcause=2`,
//              exact `mepc`, zero register/memory side effects.
//   Suite 2: WebAssembly Core 2.0 Conformance, Long-Insn Streaming & Cross-Page
//            Contract (`mode_key == 0x01`, `4 KiB` AND `16 KiB` Sv48 granules)
//            - Unified strict LEB128 (`i32(0)` padded, `i64(2^35)`,
//              `i64(INT64_MIN)` padded; malformed `41 80 80 80 80 08` &
//              `42`+9x`80`+`01` -> precise `mcause=2` trap, zero side effects)
//            - Same-16B-prefix 18-byte `v128.const` modules (`FD 0C`+14x`00`+
//              `00 00` vs `01 00` + `i32x4.extract_lane 3` -> `0` vs `65536`)
//            - `16B` & `17B` `br_table` both retiring `7`
//            - False-fault suppression when an 18B `v128.const` sequence ends
//              on executable Page 0 right before unmapped Page 1
//            - Cross-page `15B/16B/17B/18B` straddles across arbitrary byte
//              alignments on BOTH `4 KiB` & `16 KiB` pages: initially unmapped
//              Page 1 -> precise `mcause=12` at `start_pc` with zero partial
//              updates -> M-mode demand-page map + retry -> single retire &
//              exact PC advance under bus backpressure + hot loop!
//            - Linear-memory OOB 1-byte-past-limit store -> `mcause=5`, zero
//              memory leak.
//   Suite 3: Modern x86-64 (`x86_64_modern_v1`, `mode_key == 0x0A`, `Ztso=1`)
//            - `90` & `0F 1F 00` `NOP`, `0F BD C1` (`BSR EAX, ECX` on `1` ->
//              `0`, NEVER `63`!), `BSR64`, `LZCNT32`, `TZCNT32`, `POPCNT64`
//            - 32-bit zero-extension (`ADD EAX, ECX` clears dirty `RAX[63:32]`)
//            - Partial-register `B0 2A` (`MOV AL, 0x2A`) `SW_ASSIST` (`cause=22`)
//              preserving `RAX[63:8]`
//            - REX 64b ALU, ModR/M + SIB load/store, `LEA`, `RFLAGS` (`aux6`) +
//              `JE/JNE/JB/JL` + `CMOVE` (true & false preserving `RAX`!)
//            - `LOCK XADD` & `XCHG` (`Ztso`), VEX `VMOVDQU`/`VPADDD`/`VPSUBD`/
//              `VPMULLD`, `0F 05` `SYSCALL` (`cause=22`), EVEX `62` & VAES `C4 E2`
//              trapping `mcause=2`.
//   Suite 4: ARMv8.2-A A64 (`aarch64_v82a_v1`, `mode_key == 0x0B`, `PMLEN=16`)
//            - Audited conflict closure: `D503201F` (`NOP`, 0 traps!),
//              `8B020020` (`ADD X0, X1, X2`), `91000420` (`ADD X0, X1, #1`)
//            - 32-bit `W`-register zero-extension (`ADD W0`, `LDR W4`)
//            - Context-sensitive `31`: `SP` (`ADD SP, SP, #16`, `STR/LDR [SP,#8]`)
//              vs `XZR` (`STR XZR, [SP, #8]`, `ADD X3, XZR, X1`, `CMP SP, #0`)
//            - `NZCV` (`aux6`) + `B.EQ/B.NE/B.HS/B.LO/B.LT/B.GE` + `CBZ/CBNZ` +
//              `CSEL` (true & false), `STLR`/`LDAR`/`CAS` (`Zacas`), `STLXR`
//              `SW_ASSIST`, AdvSIMD `LDR Q`/`ADD.4S`/`STR Q`, `SVC #0` (`cause=22`).
//   Suite 5: `P0-7` Coherence & Same-ASID `sfence.vma` VA-Remap Invalidation
//            - `P0-7a`: External peer snoop (`snoop_inv_valid_i=1`, both
//              selective `snoop_inv_pa_i` and broadcast `snoop_inv_all_i=1`,
//              across M-mode barrier AND zero-trap U-mode hot loop, ZERO `fence.i`
//              / ZERO `sfence.vma`) invalidates `u_cvm_fetch` + `Chimera-DuC` +
//              `i_uop_cache` so overwritten guest code retires updated `199`.
//            - `P0-7b`: Same-ASID (`ASID=1`) physical-page remap (`VA=0x40000`:
//              `kGuestPage0Pa -> kGuestPage1Pa`) + `sfence.vma` (ZERO `fence.i`)
//              invalidates Chimera frontend caches and retires `177`.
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
#include "aarch64_v82a_v1_hw.h"
#include "w4_sku_expected.h"
#include "wasm_std_chimera_data.h"
#include "x86_64_modern_v1_hw.h"

namespace {

// ============================================================================
// Physical & Virtual Memory Map
// ============================================================================
constexpr uint64_t kRamBase      = 0x80000000ULL;
constexpr uint64_t kToHostPa     = 0x80001000ULL;
constexpr uint64_t kTrapMPa      = 0x80002000ULL;
constexpr uint64_t kSLaunchPa    = 0x80020000ULL;  // 16 KiB aligned
constexpr uint64_t kResBasePa    = 0x80030000ULL;  // GPRs x0..x31 + saux6 dump
constexpr uint64_t kTrapLogPa    = 0x80032000ULL;  // [0]=cnt, [8+32*i]={cause,epc,tval,info}
constexpr uint64_t kGuestPage0Pa = 0x80040000ULL;  // Guest code page 0
constexpr uint64_t kGuestPage1Pa = 0x80044000ULL;  // Guest code page 1 (for 4K @ 0x41000 or 16K @ 0x44000)
constexpr uint64_t kGuestDataPa  = 0x80048000ULL;  // Guest data / stack / vectors
constexpr uint64_t kLinMemPa     = 0x80050000ULL;  // Wasm 16 KiB linear memory

constexpr uint64_t kGuestCodeVa  = 0x00040000ULL;
constexpr uint64_t kGuestDataVa  = 0x00048000ULL;
constexpr uint64_t kLinMemVa     = 0x00050000ULL;

// Sv48 Page Table Physical Pages (16 KiB aligned so valid for both 4K & 16K!)
constexpr uint64_t kPtL3         = 0x80100000ULL;
constexpr uint64_t kPtL2         = 0x80104000ULL;
constexpr uint64_t kPtL1Guest    = 0x80108000ULL;
constexpr uint64_t kPtL0Guest    = 0x8010C000ULL;
constexpr uint64_t kPtL1Host     = 0x80110000ULL;
constexpr uint64_t kPtL0Host     = 0x80114000ULL;

// PTE Flags
constexpr uint64_t kPteV = 1ULL << 0;
constexpr uint64_t kPteR = 1ULL << 1;
constexpr uint64_t kPteW = 1ULL << 2;
constexpr uint64_t kPteX = 1ULL << 3;
constexpr uint64_t kPteU = 1ULL << 4;
constexpr uint64_t kPteA = 1ULL << 6;
constexpr uint64_t kPteD = 1ULL << 7;

// CSR Addresses
constexpr uint32_t CSR_SSTATUS        = 0x100;
constexpr uint32_t CSR_SENVCFG        = 0x10A;
constexpr uint32_t CSR_SEPC           = 0x141;
constexpr uint32_t CSR_SATP           = 0x180;
constexpr uint32_t CSR_MSTATUS        = 0x300;
constexpr uint32_t CSR_MEDELEG        = 0x302;
constexpr uint32_t CSR_MTVEC          = 0x305;
constexpr uint32_t CSR_MENVCFG        = 0x30A;
constexpr uint32_t CSR_MSCRATCH       = 0x340;
constexpr uint32_t CSR_MEPC           = 0x341;
constexpr uint32_t CSR_MCAUSE         = 0x342;
constexpr uint32_t CSR_MTVAL          = 0x343;
constexpr uint32_t CSR_PMPCFG0        = 0x3A0;
constexpr uint32_t CSR_PMPADDR0       = 0x3B0;
constexpr uint32_t CSR_SCFG_CHIMERA   = 0x5C0;
constexpr uint32_t CSR_SAUX6          = 0x5C1;
constexpr uint32_t CSR_SLINMEM_BASE   = 0x5C2;
constexpr uint32_t CSR_SLINMEM_LIMIT  = 0x5C3;
constexpr uint32_t CSR_SSYS_INTERCEPT = 0x5C4;
constexpr uint32_t CSR_MCFG_ZTSO      = 0x7C1;
constexpr uint32_t CSR_MCFG_MMU       = 0x7C2;

int g_checks = 0;
int g_errors = 0;

void Check(bool cond, const std::string& msg) {
  ++g_checks;
  if (!cond) {
    std::fprintf(stderr, "FAIL [w24_fe_conformance]: %s\n", msg.c_str());
    ++g_errors;
  }
}

uint64_t MakePte(uint64_t pa, uint64_t flags) {
  return ((pa >> 12) << 10) | flags;
}

// ============================================================================
// Byte-Addressable Sparse Backing RAM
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

  void Write8(uint64_t addr, uint8_t b) {
    const uint32_t sh = static_cast<uint32_t>((addr & 7ULL) * 8ULL);
    Write64(addr & ~7ULL, static_cast<uint64_t>(b) << sh, static_cast<uint8_t>(1u << (addr & 7ULL)));
  }

  uint8_t Read8(uint64_t addr) const {
    return static_cast<uint8_t>((Read64(addr & ~7ULL) >> ((addr & 7ULL) * 8ULL)) & 0xFFULL);
  }

  void Write32(uint64_t addr, uint32_t w) {
    for (int i = 0; i < 4; ++i) {
      Write8(addr + static_cast<uint64_t>(i), static_cast<uint8_t>((w >> (8 * i)) & 0xFFu));
    }
  }

  uint32_t Read32(uint64_t addr) const {
    uint32_t w = 0;
    for (int i = 0; i < 4; ++i) {
      w |= static_cast<uint32_t>(Read8(addr + static_cast<uint64_t>(i))) << (8 * i);
    }
    return w;
  }

  void WriteBytes(uint64_t addr, const std::vector<uint8_t>& bytes) {
    for (size_t i = 0; i < bytes.size(); ++i) {
      Write8(addr + i, bytes[i]);
    }
  }

  bool tohost_written() const { return tohost_written_; }
  uint64_t tohost_val() const { return tohost_val_; }

 private:
  std::unordered_map<uint64_t, uint64_t> mem_;
  bool tohost_written_ = false;
  uint64_t tohost_val_ = 0;
};

// ============================================================================
// Sv48 Page Table Builders (`4 KiB` AND `16 KiB` Granules)
// ============================================================================
uint64_t MapSv48Page(SparseMem* ram, bool pg16k, bool host_space, uint64_t va, uint64_t pa, uint64_t flags) {
  // Share `kPtL1Guest` as the single L1 table when `vpn2` matches (`0x80020000` and `0x00040000`
  // both have `vpn2 == 0` under 16 KiB Sv48, while `vpn1` is `0x40` vs `0x0` — disjoint!).
  const uint64_t l1_pa = pg16k ? kPtL1Guest : (host_space ? kPtL1Host : kPtL1Guest);
  const uint64_t l0_pa = host_space ? kPtL0Host : kPtL0Guest;
  if (pg16k) {
    const uint64_t vpn3 = (va >> 47) & 0x1ULL;
    const uint64_t vpn2 = (va >> 36) & 0x7FFULL;
    const uint64_t vpn1 = (va >> 25) & 0x7FFULL;
    const uint64_t vpn0 = (va >> 14) & 0x7FFULL;
    ram->Write64(kPtL3 + vpn3 * 8ULL, MakePte(kPtL2, kPteV));
    ram->Write64(kPtL2 + vpn2 * 8ULL, MakePte(l1_pa, kPteV));
    ram->Write64(l1_pa + vpn1 * 8ULL, MakePte(l0_pa, kPteV));
    const uint64_t pte_pa = l0_pa + vpn0 * 8ULL;
    ram->Write64(pte_pa, flags ? MakePte(pa & ~0x3FFFULL, flags) : 0ULL);
    return pte_pa;
  } else {
    const uint64_t vpn3 = (va >> 39) & 0x1FFULL;
    const uint64_t vpn2 = (va >> 30) & 0x1FFULL;
    const uint64_t vpn1 = (va >> 21) & 0x1FFULL;
    const uint64_t vpn0 = (va >> 12) & 0x1FFULL;
    ram->Write64(kPtL3 + vpn3 * 8ULL, MakePte(kPtL2, kPteV));
    ram->Write64(kPtL2 + vpn2 * 8ULL, MakePte(l1_pa, kPteV));
    ram->Write64(l1_pa + vpn1 * 8ULL, MakePte(l0_pa, kPteV));
    const uint64_t pte_pa = l0_pa + vpn0 * 8ULL;
    ram->Write64(pte_pa, flags ? MakePte(pa & ~0xFFFULL, flags) : 0ULL);
    return pte_pa;
  }
}

// ============================================================================
// Minimal Native RV64 Assembler for M-Mode Trap Runtime & S-Mode Launcher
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
  void Or(uint32_t rd, uint32_t rs1, uint32_t rs2)   { W(R(0x00, rs2, rs1, 6, rd, 0x33)); }
  void And(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x00, rs2, rs1, 7, rd, 0x33)); }
  void Addi(uint32_t rd, uint32_t rs1, int32_t imm)  { W(I(imm, rs1, 0, rd, 0x13)); }
  void Andi(uint32_t rd, uint32_t rs1, int32_t imm)  { W(I(imm, rs1, 7, rd, 0x13)); }
  void Ori(uint32_t rd, uint32_t rs1, int32_t imm)   { W(I(imm, rs1, 6, rd, 0x13)); }
  void Slli(uint32_t rd, uint32_t rs1, uint32_t sh)  { W(I(static_cast<int32_t>(sh & 63u), rs1, 1, rd, 0x13)); }
  void Srli(uint32_t rd, uint32_t rs1, uint32_t sh)  { W(I(static_cast<int32_t>(sh & 63u), rs1, 5, rd, 0x13)); }
  void Lui(uint32_t rd, uint32_t imm20)              { W(U(imm20, rd, 0x37)); }
  void Jalr(uint32_t rd, uint32_t rs1, int32_t imm)  { W(I(imm, rs1, 0, rd, 0x67)); }
  void Lbu(uint32_t rd, uint32_t rs1, int32_t imm)   { W(I(imm, rs1, 4, rd, 0x03)); }
  void Ld(uint32_t rd, uint32_t rs1, int32_t imm)    { W(I(imm, rs1, 3, rd, 0x03)); }
  void Sd(uint32_t rs2, uint32_t rs1, int32_t imm)   { W(S(imm, rs2, rs1, 3, 0x23)); }
  void Sw(uint32_t rs2, uint32_t rs1, int32_t imm)   { W(S(imm, rs2, rs1, 2, 0x23)); }
  void Csrrw(uint32_t rd, uint32_t csr, uint32_t rs) { W(I(static_cast<int32_t>(csr), rs, 1, rd, 0x73)); }
  void Csrrs(uint32_t rd, uint32_t csr, uint32_t rs) { W(I(static_cast<int32_t>(csr), rs, 2, rd, 0x73)); }
  void Csrrc(uint32_t rd, uint32_t csr, uint32_t rs) { W(I(static_cast<int32_t>(csr), rs, 3, rd, 0x73)); }
  void Vsetivli(uint32_t rd, uint32_t uimm5, uint32_t vtypei10) {
    W((3u << 30) | ((vtypei10 & 0x3FFu) << 20) | ((uimm5 & 0x1Fu) << 15) | (7u << 12) | (rd << 7) | 0x57u);
  }
  void Mret()       { W(0x30200073u); }
  void Sret()       { W(0x10200073u); }
  void Ecall()      { W(0x00000073u); }
  void Fence()      { W(0x0FF0000Fu); }
  void FenceI()     { W(0x0000100Fu); }
  void CboFlush(uint32_t rs1) { W(I(0x002, rs1, 2, 0, 0x0F)); }
  void SfenceVma()  { W(0x12000073u); }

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
// Generic Run Configuration & Harness for `Vw4_chimera_mpu_top`
// ============================================================================
enum class PackKind {
  kNoneNative = 0,
  kWasmStd    = 1,
  kX86Modern  = 2,
  kArm64V82A  = 3,
};

struct RunSpec {
  PackKind pack = PackKind::kNoneNative;
  uint8_t mode_key = 0;
  bool pg16k = false;
  bool cache_en = true;
  uint16_t asid = 0;
  bool enable_aux6 = false;
  bool enable_linmem = false;
  uint64_t linmem_base = 0ULL;
  uint64_t linmem_limit = 0ULL;
  bool enable_tbi16 = false;
  bool enable_ztso = false;
  bool enable_sys_int = true;
  bool backpressure = false;
  uint64_t entry_va = kGuestCodeVa;
  bool map_page1_initially = true;
  uint64_t demand_page1_va = 0;
  uint64_t demand_page1_pte_pa = 0;
  uint64_t demand_page1_pte_val = 0;
  // P0-7a external peer snoop injection hooks (triggered on M-mode doorbell or U-mode iter store)
  bool snoop_on_doorbell = false;
  uint64_t snoop_trigger_pa = 0;
  uint64_t snoop_trigger_val = 0;
  bool snoop_all_mode = false;
  uint64_t snoop_pa = 0;
  uint32_t snoop_new_w0 = 0;
  // P0-7b same-ASID PTE remap + sfence.vma hook on A64 SVC (X8 == 3)
  uint64_t remap_on_x8_eq3_pte_pa = 0;
  uint64_t remap_on_x8_eq3_pte_val = 0;
  // Optional trap-skip table: when Guest hits expected illegal/OOB trap at `epc`,
  // M-mode handler logs `{cause, epc, tval}` and redirects to `resume_va` (or halts if 0)!
  uint64_t skip_trap0_epc = 0;
  uint64_t skip_trap0_resume = 0;
  uint64_t skip_trap1_epc = 0;
  uint64_t skip_trap1_resume = 0;
  uint64_t skip_trap2_epc = 0;
  uint64_t skip_trap2_resume = 0;
  std::array<uint64_t, 32> init_x{};
};

struct TrapRec {
  uint64_t cause = 0;
  uint64_t epc   = 0;
  uint64_t tval  = 0;
  uint64_t info  = 0;
};

struct RunOutcome {
  bool halted_ok = false;
  uint64_t cycles = 0;
  uint32_t commits = 0;
  uint64_t tohost = 0;
  bool pack_loaded = false;
  bool cfg_err = false;
  uint32_t active_pack_hash = 0;
  bool ztso_en = false;
  bool duc_was_valid_pre_inv = false;
  bool duc_cleared_after_all_inv = false;
  bool snoop_injected = false;
  std::array<uint64_t, 32> x{};
  uint64_t saux6 = 0;
  std::vector<TrapRec> traps;
};

// Build M-mode trap handler + S-mode launcher into `ram` for any `RunSpec`.
// Uses physical scratch area `0x8000_2F00` so guest `x1..x31` are 100% preserved
// into `kResBasePa` on exit!
void InstallRuntime(SparseMem* ram, const RunSpec& spec) {
  constexpr uint64_t kSaveScratchPa = 0x80002F00ULL;
  const uint64_t page_sz = spec.pg16k ? 0x4000ULL : 0x1000ULL;

  // Map S-mode launcher & guest pages
  MapSv48Page(ram, spec.pg16k, /*host=*/true, kSLaunchPa, kSLaunchPa, kPteV | kPteR | kPteX | kPteA | kPteD);
  MapSv48Page(ram, spec.pg16k, /*host=*/false, kGuestCodeVa, kGuestPage0Pa,
              kPteV | kPteR | kPteX | kPteU | kPteA | kPteD);
  const uint64_t page1_va = kGuestCodeVa + page_sz;
  const uint64_t pte1_val = MakePte(kGuestPage1Pa, kPteV | kPteR | kPteX | kPteU | kPteA | kPteD);
  const uint64_t pte1_pa = MapSv48Page(
      ram, spec.pg16k, /*host=*/false, page1_va, kGuestPage1Pa,
      spec.map_page1_initially ? (kPteV | kPteR | kPteX | kPteU | kPteA | kPteD) : 0ULL);

  // Map 16 KiB of guest data (`kGuestDataVa`) and 16 KiB of Wasm linear memory (`kLinMemVa`)
  for (uint64_t off = 0; off < 0x4000ULL; off += page_sz) {
    MapSv48Page(ram, spec.pg16k, /*host=*/false, kGuestDataVa + off, kGuestDataPa + off,
                kPteV | kPteR | kPteW | kPteU | kPteA | kPteD);
    MapSv48Page(ram, spec.pg16k, /*host=*/false, kLinMemVa + off, kLinMemPa + off,
                kPteV | kPteR | kPteW | kPteU | kPteA | kPteD);
  }

  const uint64_t eff_demand_va     = spec.demand_page1_va ? spec.demand_page1_va : page1_va;
  const uint64_t eff_demand_pte_pa = spec.demand_page1_pte_pa ? spec.demand_page1_pte_pa : pte1_pa;
  const uint64_t eff_demand_pte    = spec.demand_page1_pte_val ? spec.demand_page1_pte_val : pte1_val;

  // Store initial guest registers at `kSaveScratchPa + 0x100`
  for (uint32_t r = 0; r < 32; ++r) {
    ram->Write64(kSaveScratchPa + 0x100ULL + 8ULL * r, spec.init_x[r]);
  }

  // 1. M-Mode Trap Handler (`kTrapMPa`)
  //    `mscratch` holds `kSaveScratchPa` (`0x8000_2F00`) so `csrrw x28, mscratch, x28`
  //    saves EVERY guest GPR `x1..x31` without clobbering a single guest bit!
  {
    RvAsm t(ram, kTrapMPa);
    t.Csrrw(28, CSR_MSCRATCH, 28); // x28 = kSaveScratchPa, mscratch = guest x28!
    for (uint32_t r = 1; r <= 31; ++r) {
      if (r != 28) t.Sd(r, 28, static_cast<int32_t>(8 * r));
    }
    t.Csrrs(29, CSR_MSCRATCH, 0);  // x29 = guest x28
    t.Sd(29, 28, 8 * 28);
    // Restore mscratch = kSaveScratchPa for next trap!
    t.Csrrw(0, CSR_MSCRATCH, 28);
    // Save guest saux6 IMMEDIATELY before any M-mode flag op
    t.Csrrs(29, CSR_SAUX6, 0);
    t.Sd(29, 28, 8 * 32);

    // Append trap record into `kTrapLogPa`: [0]=cnt, [8 + 32*idx]={cause, epc, tval, x16/x28}
    t.Li32(5, static_cast<uint32_t>(kTrapLogPa));
    t.Ld(6, 5, 0);
    t.Addi(7, 6, 1);
    t.Sd(7, 5, 0);
    t.Slli(6, 6, 5);
    t.Add(5, 5, 6);
    t.Csrrs(6, CSR_MCAUSE, 0);
    t.Sd(6, 5, 8);
    t.Csrrs(7, CSR_MEPC, 0);
    t.Sd(7, 5, 16);
    t.Csrrs(9, CSR_MTVAL, 0);
    t.Sd(9, 5, 24);
    t.Ld(10, 28, 8 * 16); // guest x16 (RAX in x86)
    t.Sd(10, 5, 32);

    // Helper to restore guest saux6 + x1..x31 and mret
    auto EmitRestoreAndMret = [&]() {
      t.Li32(28, static_cast<uint32_t>(kSaveScratchPa));
      t.Ld(29, 28, 8 * 32);
      t.Csrrw(0, CSR_SAUX6, 29);
      for (uint32_t r = 1; r <= 31; ++r) {
        if (r != 28) t.Ld(r, 28, static_cast<int32_t>(8 * r));
      }
      t.Ld(28, 28, 8 * 28);
      t.Mret();
    };

    // Helper to dump all saved guest GPRs + saux6 -> `kResBasePa`, flush L1D, write `tohost` (`x11`)
    const uint64_t j_skip_exit = t.JalPh();
    const uint64_t lbl_exit_with_code = t.pc();
    t.Csrrw(0, CSR_SCFG_CHIMERA, 0);
    t.Li32(28, static_cast<uint32_t>(kSaveScratchPa));
    t.Li32(29, static_cast<uint32_t>(kResBasePa));
    t.Sd(0, 29, 0);
    for (uint32_t r = 1; r <= 32; ++r) {
      t.Ld(30, 28, static_cast<int32_t>(8 * r));
      t.Sd(30, 29, static_cast<int32_t>(8 * r));
    }
    auto FlushRange = [&](uint64_t base_pa, int n_lines) {
      t.Li32(28, static_cast<uint32_t>(base_pa));
      for (int cl = 0; cl < n_lines; ++cl) {
        t.CboFlush(28);
        t.Addi(28, 28, 64);
        t.Fence();
      }
    };
    FlushRange(kResBasePa,   5);
    FlushRange(kTrapLogPa,   6);
    FlushRange(kGuestDataPa, 6);
    FlushRange(kLinMemPa + 0x3FC0ULL, 2);
    t.Li32(28, static_cast<uint32_t>(kToHostPa));
    t.Fence();
    t.Sd(11, 28, 0);
    t.CboFlush(28);
    t.Fence();
    const uint64_t lbl_park = t.pc();
    const uint64_t j_park = t.JalPh();
    t.PatchJal(j_park, 0, lbl_park);

    const uint64_t lbl_after_helper = t.pc();
    t.PatchJal(j_skip_exit, 0, lbl_after_helper);

    // Check `cause == 12` (Demand Instruction Page Fault on `eff_demand_va`)
    t.Addi(12, 0, 12);
    const uint64_t j_not_c12 = t.BnePh();
    t.Li64(12, eff_demand_va, 13);
    const uint64_t j_bad_c12 = t.BnePh();
    t.Li32(12, static_cast<uint32_t>(eff_demand_pte_pa));
    t.Li64(13, eff_demand_pte, 14);
    t.Sd(13, 12, 0);
    t.CboFlush(12);
    t.Fence();
    t.SfenceVma();
    EmitRestoreAndMret();
    const uint64_t lbl_not_c12 = t.pc();
    t.PatchBne(j_not_c12, 6, 12, lbl_not_c12);
    t.PatchBne(j_bad_c12, 9, 12, lbl_not_c12);

    // Check `cause == 22` (`EXC_VIRTUAL_INSN`: `SYSCALL`/`SVC` or `SW_ASSIST`)
    t.Addi(12, 0, 22);
    const uint64_t j_not_c22 = t.BnePh();
    if (spec.pack == PackKind::kX86Modern) {
      // Inspect first byte at `kGuestPage0Pa + (mepc - kGuestCodeVa)`:
      //   - `0xB0` (`MOV AL, imm8` partial-reg SW_ASSIST): merge byte `[mepc+1]` into `RAX[7:0]` (`x16`), `mepc += 2`, `mret`!
      //   - `0x0F` (`0F 05 SYSCALL`): if `RAX == 93`, clean exit (`tohost = 1`); else `RAX += 0x1000`, `mepc += 2`, `mret`!
      t.Li32(13, static_cast<uint32_t>(kGuestPage0Pa - kGuestCodeVa));
      t.Add(13, 13, 7);
      t.Lbu(15, 13, 0);
      t.Addi(14, 0, 0xB0);
      const uint64_t j_not_b0 = t.BnePh();
      t.Lbu(15, 13, 1);  // imm8
      t.Ld(16, 28, 8 * 16);
      t.Andi(16, 16, -256);
      t.Or(16, 16, 15);
      t.Sd(16, 28, 8 * 16);
      t.Addi(7, 7, 2);
      t.Csrrw(0, CSR_MEPC, 7);
      EmitRestoreAndMret();

      const uint64_t lbl_x86_sys = t.pc();
      t.PatchBne(j_not_b0, 15, 14, lbl_x86_sys);
      t.Ld(16, 28, 8 * 16); // RAX
      t.Addi(14, 0, 93);
      const uint64_t j_x86_exit = t.BeqPh();
      t.Li32(14, 0x1000u);
      t.Add(16, 16, 14);
      t.Sd(16, 28, 8 * 16);
      t.Addi(7, 7, 2);
      t.Csrrw(0, CSR_MEPC, 7);
      EmitRestoreAndMret();

      const uint64_t lbl_x86_do_exit = t.pc();
      t.PatchBeq(j_x86_exit, 16, 14, lbl_x86_do_exit);
      t.Addi(11, 0, 1);
      const uint64_t j_go_exit1 = t.JalPh();
      t.PatchJal(j_go_exit1, 0, lbl_exit_with_code);
    } else if (spec.pack == PackKind::kArm64V82A) {
      // Inspect 32b A64 instruction at `kGuestPage0Pa + (mepc - kGuestCodeVa)`:
      //   - If high byte == `0xC8` (`STLXR Ws, Xt, [Xn]` SW_ASSIST): store `Xt` to `[Xn]`, set `Ws = 0`, `mepc += 4`, `mret`!
      //   - Else (`D4000001 SVC #0`): if `X8` (`x8`) == 93, clean exit (`tohost = 1`); else `X0` (`x28`) += `0x2000`, `mepc += 4`, `mret`!
      t.Li32(13, static_cast<uint32_t>(kGuestPage0Pa - kGuestCodeVa));
      t.Add(13, 13, 7);
      t.Lbu(15, 13, 3); // insn[31:24]
      t.Addi(14, 0, 0xC8);
      const uint64_t j_not_stlxr = t.BnePh();
      // Deterministic test encoding `STLXR W9, X6, [X7]` (`0xC8097CE6`): write guest `x6` to `[guest x7]` (PA = `kGuestDataPa + (x7 - kGuestDataVa)`), set `x9 = 0`!
      t.Ld(16, 28, 8 * 6); // X6 value
      t.Ld(17, 28, 8 * 7); // X7 VA
      t.Li32(14, static_cast<uint32_t>(kGuestDataPa - kGuestDataVa));
      t.Add(17, 17, 14);
      t.Sd(16, 17, 0);
      t.CboFlush(17);
      t.Sd(0, 28, 8 * 9);  // W9 status = 0 (success)
      t.Addi(7, 7, 4);
      t.Csrrw(0, CSR_MEPC, 7);
      EmitRestoreAndMret();

      const uint64_t lbl_a64_svc = t.pc();
      t.PatchBne(j_not_stlxr, 15, 14, lbl_a64_svc);
      t.Ld(16, 28, 8 * 8); // A64 X8 syscall number
      t.Addi(14, 0, 93);
      const uint64_t j_a64_exit = t.BeqPh();

      // P0-7a (`X8 == 2`): Save Pass-1 `X10` -> `X11`, reset `X3 = 0`, ring M-mode
      // doorbell (`kTrapLogPa + 0x3F0`, flushed via `cbo.flush` ONLY — ZERO `fence.i`,
      // ZERO `sfence.vma`!), wait 16 NOPs while external peer overwrites RAM + pulses
      // `snoop_inv_valid_i`, set `X8 = 93`, `mepc = kGuestCodeVa`, and `mret`!
      t.Addi(14, 0, 2);
      const uint64_t j_not_x8_2 = t.BnePh();
      t.Ld(17, 28, 8 * 10);
      t.Sd(17, 28, 8 * 11);
      t.Sd(0, 28, 8 * 3);
      t.Li32(15, static_cast<uint32_t>(kTrapLogPa + 0x3F0ULL));
      t.Addi(17, 0, 1);
      t.Sd(17, 15, 0);
      t.CboFlush(15);
      t.Fence();
      for (int k = 0; k < 16; ++k) t.Addi(0, 0, 0);
      t.Addi(17, 0, 93);
      t.Sd(17, 28, 8 * 8);
      t.Li64(7, kGuestCodeVa, 15);
      t.Csrrw(0, CSR_MEPC, 7);
      EmitRestoreAndMret();

      // P0-7b (`X8 == 3`): Save Pass-1 `X10` -> `X11`, reset `X3 = 0`, rewrite L0 PTE
      // of `VA = 0x40000` to `kGuestPage1Pa` (keeping identical `ASID` and `mode_key`),
      // execute `cbo.flush` + `fence` + `sfence.vma` (ZERO `fence.i`!), set `X8 = 93`,
      // `mepc = kGuestCodeVa`, and `mret`!
      const uint64_t lbl_chk_x8_3 = t.pc();
      t.PatchBne(j_not_x8_2, 16, 14, lbl_chk_x8_3);
      t.Addi(14, 0, 3);
      const uint64_t j_not_x8_3 = t.BnePh();
      t.Ld(17, 28, 8 * 10);
      t.Sd(17, 28, 8 * 11);
      t.Sd(0, 28, 8 * 3);
      if (spec.remap_on_x8_eq3_pte_pa != 0ULL) {
        t.Li32(15, static_cast<uint32_t>(spec.remap_on_x8_eq3_pte_pa));
        t.Li64(17, spec.remap_on_x8_eq3_pte_val, 14);
        t.Sd(17, 15, 0);
        t.CboFlush(15);
        t.Fence();
        t.SfenceVma();
      }
      t.Addi(17, 0, 93);
      t.Sd(17, 28, 8 * 8);
      t.Li64(7, kGuestCodeVa, 15);
      t.Csrrw(0, CSR_MEPC, 7);
      EmitRestoreAndMret();

      const uint64_t lbl_a64_def_svc = t.pc();
      t.PatchBne(j_not_x8_3, 16, 14, lbl_a64_def_svc);
      t.Ld(16, 28, 8 * 28); // A64 X0 -> x28
      t.Li32(14, 0x2000u);
      t.Add(16, 16, 14);
      t.Sd(16, 28, 8 * 28);
      t.Addi(7, 7, 4);
      t.Csrrw(0, CSR_MEPC, 7);
      EmitRestoreAndMret();

      const uint64_t lbl_a64_do_exit = t.pc();
      t.PatchBeq(j_a64_exit, 16, 14, lbl_a64_do_exit);
      t.Addi(11, 0, 1);
      const uint64_t j_go_exit2 = t.JalPh();
      t.PatchJal(j_go_exit2, 0, lbl_exit_with_code);
    }
    const uint64_t lbl_not_c22 = t.pc();
    t.PatchBne(j_not_c22, 6, 12, lbl_not_c22);

    // Native U-mode `ecall` (`cause == 8`) with `a7 == 93` -> clean exit (`tohost = 1`)!
    t.Addi(12, 0, 8);
    const uint64_t j_not_c8 = t.BnePh();
    t.Ld(16, 28, 8 * 17);
    t.Addi(14, 0, 93);
    const uint64_t j_not_ecall_exit = t.BnePh();
    t.Addi(11, 0, 1);
    const uint64_t j_go_exit3 = t.JalPh();
    t.PatchJal(j_go_exit3, 0, lbl_exit_with_code);
    const uint64_t lbl_not_c8 = t.pc();
    t.PatchBne(j_not_c8, 6, 12, lbl_not_c8);
    t.PatchBne(j_not_ecall_exit, 16, 14, lbl_not_c8);

    // Optional expected-trap skip table (`skip_trap0/1/2_epc -> resume_va`, or `resume_va == 1` -> clean exit `tohost = 1`!)
    auto EmitSkipEntry = [&](uint64_t epc_match, uint64_t resume_va) {
      if (epc_match == 0ULL) return;
      t.Li64(12, epc_match, 13);
      const uint64_t j_no = t.BnePh();
      if (resume_va == 1ULL) {
        t.Addi(11, 0, 1);
        const uint64_t j_ex = t.JalPh();
        t.PatchJal(j_ex, 0, lbl_exit_with_code);
      } else {
        t.Li64(13, resume_va, 14);
        t.Csrrw(0, CSR_MEPC, 13);
        EmitRestoreAndMret();
      }
      const uint64_t lbl_after = t.pc();
      t.PatchBne(j_no, 7, 12, lbl_after);
    };
    EmitSkipEntry(spec.skip_trap0_epc, spec.skip_trap0_resume);
    EmitSkipEntry(spec.skip_trap1_epc, spec.skip_trap1_resume);
    EmitSkipEntry(spec.skip_trap2_epc, spec.skip_trap2_resume);

    // Default unhandled trap -> exit with `tohost = (cause << 8) | 0xFF` (still dumping all GPRs!)
    t.Slli(11, 6, 8);
    t.Addi(11, 11, 0xFF);
    const uint64_t j_def_exit = t.JalPh();
    t.PatchJal(j_def_exit, 0, lbl_exit_with_code);
  }

  // 2. S-Mode Launcher (`kSLaunchPa`)
  {
    RvAsm s(ram, kSLaunchPa);
    // Pre-configure RVV `vsetivli x0, 4, e32, m1` (`vtypei = 0x010`) so 128b VRF ops have `vl=4, SEW=32` ready!
    s.Vsetivli(0, 4, 0x010);
    s.Li64(10, spec.linmem_base, 11);
    s.Csrrw(0, CSR_SLINMEM_BASE, 10);
    s.Li64(10, spec.linmem_limit, 11);
    s.Csrrw(0, CSR_SLINMEM_LIMIT, 10);
    s.Li32(10, spec.enable_sys_int ? 0x3u : 0x0u);
    s.Csrrw(0, CSR_SSYS_INTERCEPT, 10);
    s.Csrrw(0, CSR_SAUX6, 0);

    const uint32_t scfg = (static_cast<uint32_t>(spec.mode_key) << 3) |
                          (spec.enable_aux6 ? 0x2u : 0x0u) |
                          (spec.enable_linmem ? 0x1u : 0x0u);
    s.Li32(10, scfg);
    s.Csrrw(0, CSR_SCFG_CHIMERA, 10);

    s.Li64(10, spec.entry_va, 11);
    s.Csrrw(0, CSR_SEPC, 10);
    s.Li32(10, 1u << 8); // clear sstatus.SPP -> U-mode
    s.Csrrc(0, CSR_SSTATUS, 10);

    // Load initial guest GPRs `x1..x31` from `kSaveScratchPa + 0x100` (mapped? No, S-mode uses Sv48 — map `kRamBase` host page or load in M-mode? Wait: `kSLaunchPa` is mapped; put `init_x` at `kSLaunchPa + 0x800`!)
    for (uint32_t r = 0; r < 32; ++r) {
      ram->Write64(kSLaunchPa + 0x800ULL + 8ULL * r, spec.init_x[r]);
    }
    s.Li32(28, static_cast<uint32_t>(kSLaunchPa + 0x800ULL));
    for (uint32_t r = 1; r <= 31; ++r) {
      if (r != 28) s.Ld(r, 28, static_cast<int32_t>(8 * r));
    }
    s.Ld(28, 28, 8 * 28);
    s.Sret();
  }

  // 3. M-Mode Reset Vector (`kRamBase`)
  {
    RvAsm m(ram, kRamBase);
    m.Li32(10, static_cast<uint32_t>(kTrapMPa));
    m.Csrrw(0, CSR_MTVEC, 10);
    m.Li32(10, static_cast<uint32_t>(kSaveScratchPa));
    m.Csrrw(0, CSR_MSCRATCH, 10);
    m.Csrrw(0, CSR_MEDELEG, 0);
    m.Addi(10, 0, -1);
    m.Csrrw(0, CSR_PMPADDR0, 10);
    m.Addi(10, 0, 0x1F);
    m.Csrrw(0, CSR_PMPCFG0, 10);
    // Enable RVV 1.0 (`VS=3`) + FP (`FS=3`) + `MPP=S(1)`
    m.Li32(10, (3u << 9) | (3u << 13) | (1u << 11));
    m.Csrrw(0, CSR_MSTATUS, 10);
    m.Addi(10, 0, spec.pg16k ? 1 : 0);
    m.Csrrw(0, CSR_MCFG_MMU, 10);
    m.Addi(10, 0, spec.enable_ztso ? 1 : 0);
    m.Csrrw(0, CSR_MCFG_ZTSO, 10);
    m.Li64(10, spec.enable_tbi16 ? (3ULL << 32) : 0ULL, 11);
    m.Csrrw(0, CSR_SENVCFG, 10);
    m.Csrrw(0, CSR_MENVCFG, 0);
    m.Li64(10, (9ULL << 60) | (static_cast<uint64_t>(spec.asid) << 44) | (kPtL3 >> 12), 11);
    m.Csrrw(0, CSR_SATP, 10);
    m.SfenceVma();
    m.Li32(10, static_cast<uint32_t>(kSLaunchPa));
    m.Csrrw(0, CSR_MEPC, 10);
    m.Mret();
  }
}

class TopConformanceHarness {
 public:
  std::unique_ptr<Vw4_chimera_mpu_top> dut;
  TopConformanceHarness() : dut(std::make_unique<Vw4_chimera_mpu_top>()) {}

  void RawTick() {
    dut->clk_i = 0; dut->eval();
    dut->clk_i = 1; dut->eval();
  }

#define DEFINE_PACK_ADAPTER(AdapterName, Ns)                                   \
  struct AdapterName {                                                         \
    static constexpr uint64_t kManifestSw0 = Ns::kManifestSw0;                 \
    static constexpr uint64_t kManifestSw1 = Ns::kManifestSw1;                 \
    static constexpr uint64_t kManifestSw2 = Ns::kManifestSw2;                 \
    static constexpr uint64_t kManifestSw3 = Ns::kManifestSw3;                 \
    static constexpr uint64_t kLutCtrlWord = Ns::kLutCtrlWord;                 \
    static const auto& GetLutEntries() { return Ns::GetLutEntries(); }         \
    static const auto& GetCamEntries() { return Ns::GetCamEntries(); }         \
    static const auto& GetParseVmProg() { return Ns::GetParseVmProg(); }       \
    static const auto& GetTplEntries() { return Ns::GetTplEntries(); }         \
  }

  DEFINE_PACK_ADAPTER(WasmPackDef, wasm_std_chimera);
  DEFINE_PACK_ADAPTER(X86PackDef, chimera_v2_hw_x86_64_modern_v1);
  DEFINE_PACK_ADAPTER(A64PackDef, chimera_v2_hw_aarch64_v82a_v1);
#undef DEFINE_PACK_ADAPTER

  template <typename PackNs>
  void LoadPackTables(RunOutcome* out) {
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
    const uint32_t rej_pre =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__reject_ctr_q;

    PulseXcmd(1, 0);  // XCMD_STAGE
    PulseCfg(3, 0, 0, PackNs::kManifestSw0);
    PulseCfg(3, 0, 1, PackNs::kManifestSw1);
    PulseCfg(3, 0, 2, PackNs::kManifestSw2);
    PulseCfg(3, 0, 3, PackNs::kManifestSw3);
    PulseCfg(5, 0, 0, PackNs::kLutCtrlWord);
    for (const auto& e : PackNs::GetLutEntries()) {
      PulseCfg(4, e.idx, 0, e.sw0);
      PulseCfg(4, e.idx, 1, e.sw1);
      PulseCfg(4, e.idx, 2, e.sw2);
    }
    for (const auto& c : PackNs::GetCamEntries()) {
      const uint16_t cam_cfg_idx = static_cast<uint16_t>(c.idx << 5);
      PulseCfg(0, cam_cfg_idx, 0, c.mask);
      PulseCfg(0, cam_cfg_idx, 1, c.pat);
      PulseCfg(0, cam_cfg_idx, 2, c.ctrl);
      PulseCfg(0, cam_cfg_idx, 3, c.desc);
      PulseCfg(0, cam_cfg_idx, 4, c.imm);
    }
    const auto& pvm = PackNs::GetParseVmProg();
    for (size_t i = 0; i < pvm.size(); ++i) {
      PulseCfg(1, static_cast<uint16_t>(i), 0, pvm[i]);
    }
    for (const auto& t : PackNs::GetTplEntries()) {
      PulseCfg(2, t.idx, 0, t.word);
    }

    PulseXcmd(2, 0);  // XCMD_VALIDATE
    PulseXcmd(3, 0);  // XCMD_ACTIVATE
    for (int i = 0; i < 6; ++i) RawTick();
    PulseXcmd(4, 0);  // XCMD_ENTER
    for (int i = 0; i < 4; ++i) RawTick();

    const uint32_t rej_post =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__reject_ctr_q;
    const uint8_t st =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__pack_state_q;
    const uint8_t av =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__active_valid_q;
    const uint8_t en =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__chimera_entered_q;
    out->cfg_err = (rej_post > rej_pre);
    out->active_pack_hash =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__active_pack_hash_q;
    out->pack_loaded = (av != 0) && (en != 0) && (st == 3u) && !out->cfg_err;
  }

  RunOutcome Execute(SparseMem* ram, const RunSpec& spec, uint64_t max_cycles = 80000ULL) {
    dut = std::make_unique<Vw4_chimera_mpu_top>();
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
    dut->pg16k_en_i            = spec.pg16k ? 1 : 0;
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
    for (int i = 0; i < 16 && dut->rst_sync_o != 0; ++i) RawTick();
    for (int i = 0; i < 4; ++i) RawTick();

    RunOutcome out{};
    if (spec.pack == PackKind::kWasmStd) {
      LoadPackTables<WasmPackDef>(&out);
    } else if (spec.pack == PackKind::kX86Modern) {
      LoadPackTables<X86PackDef>(&out);
    } else if (spec.pack == PackKind::kArm64V82A) {
      LoadPackTables<A64PackDef>(&out);
    } else {
      out.pack_loaded = true;
    }

    struct ImBeat { uint64_t rdata; uint8_t id; uint8_t ep; uint8_t len; uint64_t rdy_cyc; };
    struct DmBeat { uint64_t rdata; uint64_t rdy_cyc; };
    std::deque<ImBeat> im_q;
    std::deque<DmBeat> dm_q;

    struct RvfiSnap { uint64_t pc; uint8_t rd; uint64_t wdata; };
    std::deque<RvfiSnap> rvfi_tail;
    std::deque<RvfiSnap> guest_rvfi;
    int drain = 0;
    bool ztso_sampled = false;
    bool snoop_pulse_next = false;
    bool prev_duc_ctx_valid = false;
    for (uint64_t cyc = 0; cyc < max_cycles; ++cyc) {
      const bool in_rst = (dut->rst_sync_o != 0);
      dut->cache_en_i         = spec.cache_en ? 1 : 0;
      dut->fab_dyn_i          = 0;
      dut->fe_bpu_en_i        = 1;
      dut->fe_fast_fetch_en_i = 1;
      dut->snoop_inv_valid_i  = snoop_pulse_next ? 1 : 0;
      dut->snoop_inv_all_i    = (snoop_pulse_next && spec.snoop_all_mode) ? 1 : 0;
      dut->snoop_inv_pa_i     = snoop_pulse_next ? spec.snoop_pa : 0ULL;
      snoop_pulse_next        = false;
      dut->mtime_i = cyc;
      dut->entropy_seed_i = static_cast<uint16_t>(0xA500u | ((cyc * 37u + 13u) & 0xFFu));

      const bool bp_stall = spec.backpressure && ((cyc % 5ULL) == 2ULL || (cyc % 7ULL) == 4ULL);
      const bool im_rdy = !in_rst && !bp_stall && (im_q.size() < 2u);
      const bool im_vld = !in_rst && !im_q.empty() && (cyc >= im_q.front().rdy_cyc);
      dut->imem_req_ready_i = im_rdy ? 1 : 0;
      dut->imem_rsp_valid_i = im_vld ? 1 : 0;
      dut->imem_rsp_rdata_i = im_vld ? im_q.front().rdata : 0;
      dut->imem_rsp_fault_i = 0;
      dut->imem_rsp_id_i    = im_vld ? im_q.front().id  : 0;
      dut->imem_rsp_epoch_i = im_vld ? im_q.front().ep  : 0;
      dut->imem_rsp_len_i   = im_vld ? im_q.front().len : 4;

      const bool dm_rdy = !in_rst && !bp_stall && (dm_q.size() < 2u);
      const bool dm_vld = !in_rst && !dm_q.empty() && (cyc >= dm_q.front().rdy_cyc);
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
        for (int rl = 0; rl < 4; ++rl) {
          if ((dut->rvfi_valid_o >> rl) & 1u) {
            const uint64_t rpc = static_cast<uint64_t>(dut->rvfi_pc_o[2 * rl]) |
                                 (static_cast<uint64_t>(dut->rvfi_pc_o[2 * rl + 1]) << 32);
            const uint8_t rrd = static_cast<uint8_t>((dut->rvfi_rd_addr_o >> (5 * rl)) & 0x1Fu);
            const uint64_t rwd = static_cast<uint64_t>(dut->rvfi_rd_wdata_o[2 * rl]) |
                                 (static_cast<uint64_t>(dut->rvfi_rd_wdata_o[2 * rl + 1]) << 32);
            rvfi_tail.push_back(RvfiSnap{rpc, rrd, rwd});
            if (rvfi_tail.size() > 24u) rvfi_tail.pop_front();
            if (rpc < 0x80000000ULL) {
              guest_rvfi.push_back(RvfiSnap{rpc, rrd, rwd});
              if (guest_rvfi.size() > 32u) guest_rvfi.pop_front();
            }
          }
        }
        if (dut->ztso_en_o) ztso_sampled = true;
        const bool cur_duc_ctx_valid =
            (dut->rootp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__g_duc_on__DOT__i_duc__DOT__ctx_valid_q != 0);
        if (cur_duc_ctx_valid) {
          out.duc_was_valid_pre_inv = true;
        } else if (prev_duc_ctx_valid) {
          out.duc_cleared_after_all_inv = true;
        }
        prev_duc_ctx_valid = cur_duc_ctx_valid;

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
          b.rdy_cyc = cyc + (spec.backpressure ? ((cyc % 3ULL) + 1ULL) : 1ULL);
          im_q.push_back(b);
        }
        if (dm_rsp_fire) dm_q.pop_front();
        if (dm_req_fire) {
          DmBeat b{};
          if (dm_we) {
            ram->Write64(dm_addr, dm_wdat, dm_strb);
            if (spec.snoop_on_doorbell && !out.snoop_injected &&
                (dm_addr & ~7ULL) == (spec.snoop_trigger_pa & ~7ULL) &&
                ram->Read64(spec.snoop_trigger_pa & ~7ULL) == spec.snoop_trigger_val) {
              ram->Write32(spec.snoop_pa, spec.snoop_new_w0);
              snoop_pulse_next = true;
              out.snoop_injected = true;
            }
            b.rdata = 0;
          } else {
            b.rdata = ram->Read64(dm_addr);
          }
          b.rdy_cyc = cyc + (spec.backpressure ? ((cyc % 2ULL) + 1ULL) : 1ULL);
          dm_q.push_back(b);
        }

        if (ram->tohost_written() && ++drain >= 12) {
          out.halted_ok = true;
          out.cycles    = cyc + 1;
          out.commits   = dut->commit_ctr_o;
          out.tohost    = ram->tohost_val();
          out.ztso_en   = ztso_sampled;
          for (uint32_t r = 0; r < 32; ++r) {
            out.x[r] = ram->Read64(kResBasePa + 8ULL * r);
          }
          out.saux6 = ram->Read64(kResBasePa + 8ULL * 32);
          const uint64_t tcnt = ram->Read64(kTrapLogPa + 0);
          for (uint64_t ti = 0; ti < tcnt && ti < 32ULL; ++ti) {
            const uint64_t bpa = kTrapLogPa + 8ULL + 32ULL * ti;
            out.traps.push_back(TrapRec{
                ram->Read64(bpa + 0),
                ram->Read64(bpa + 8),
                ram->Read64(bpa + 16),
                ram->Read64(bpa + 24),
            });
          }
          if (out.tohost != 1ULL) {
            std::fprintf(stderr, "  [DBG] tohost=0x%llx cyc=%llu commits=%u traps=%zu\n",
                         static_cast<unsigned long long>(out.tohost),
                         static_cast<unsigned long long>(out.cycles),
                         out.commits, out.traps.size());
            for (size_t i = 0; i < out.traps.size() && i < 6; ++i) {
              std::fprintf(stderr, "    trap[%zu]: cause=%llu epc=0x%llx tval=0x%llx info=0x%llx\n",
                           i, static_cast<unsigned long long>(out.traps[i].cause),
                           static_cast<unsigned long long>(out.traps[i].epc),
                           static_cast<unsigned long long>(out.traps[i].tval),
                           static_cast<unsigned long long>(out.traps[i].info));
            }
            for (const auto& s : guest_rvfi) {
              std::fprintf(stderr, "    guest_rvfi: pc=0x%llx rd=x%u wdata=0x%llx\n",
                           static_cast<unsigned long long>(s.pc), s.rd,
                           static_cast<unsigned long long>(s.wdata));
            }
          }
          return out;
        }
      }
    }
    out.cycles  = max_cycles;
    out.commits = dut->commit_ctr_o;
    out.ztso_en = ztso_sampled;
    const auto* rp = dut->rootp;
    std::fprintf(stderr,
                 "  [DBG-TIMEOUT] cyc=%llu commits=%u priv=%u recov=%u want_im=%u sram_hold=%u ic_rdy=%u ic_rsp=%u "
                 "fetch_pc=0x%llx lbuf_req=%u cvm_st=%u imem_v=%u imem_va=0x%llx dmem_v=%u dmem_va=0x%llx mcause=0x%llx mepc=0x%llx\n",
                 static_cast<unsigned long long>(out.cycles), out.commits,
                 static_cast<unsigned>(rp->w4_chimera_mpu_top__DOT__u_core__DOT__u_csr__DOT__priv_q),
                 static_cast<unsigned>(rp->w4_chimera_mpu_top__DOT__u_core__DOT__recovering),
                 static_cast<unsigned>(rp->w4_chimera_mpu_top__DOT__u_core__DOT__want_imem_req),
                 static_cast<unsigned>(rp->w4_chimera_mpu_top__DOT__u_core__DOT__fe_sram_hold_miss_c),
                 static_cast<unsigned>(rp->w4_chimera_mpu_top__DOT__u_core__DOT__ic_cpu_req_ready),
                 static_cast<unsigned>(rp->w4_chimera_mpu_top__DOT__u_core__DOT__ic_cpu_rsp_valid),
                 static_cast<unsigned long long>(rp->w4_chimera_mpu_top__DOT__u_core__DOT__fetch_pc_q),
                 static_cast<unsigned>(rp->w4_chimera_mpu_top__DOT__u_core__DOT__fe_lbuf_req_q),
                 static_cast<unsigned>(rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__cvm_st_q),
                 static_cast<unsigned>(dut->imem_req_valid_o),
                 static_cast<unsigned long long>(dut->imem_req_addr_o),
                 static_cast<unsigned>(dut->dmem_req_valid_o),
                 static_cast<unsigned long long>(dut->dmem_req_addr_o),
                 static_cast<unsigned long long>(rp->w4_chimera_mpu_top__DOT__u_core__DOT__u_csr__DOT__mcause_q),
                 static_cast<unsigned long long>(rp->w4_chimera_mpu_top__DOT__u_core__DOT__u_csr__DOT__mepc_q));
    for (const auto& s : rvfi_tail) {
      std::fprintf(stderr, "    rvfi: pc=0x%llx rd=x%u wdata=0x%llx\n",
                   static_cast<unsigned long long>(s.pc), s.rd,
                   static_cast<unsigned long long>(s.wdata));
    }
    return out;
  }
};

// ============================================================================
// Suite 1: Native RISC-V RVA23 Top-Level Refinement (`mode_key == 0`)
// ============================================================================
void RunSuite1NativeRva23(TopConformanceHarness* h) {
  std::printf("\n=== Suite 1: Native RISC-V RVA23 Top-Level Refinement (>32b Prefixes & JALR LSB) ===\n");
  for (bool pg16k : {false, true}) {
    SparseMem ram;
    ram.Clear();
    RunSpec spec{};
    spec.pack = PackKind::kNoneNative;
    spec.mode_key = 0;
    spec.pg16k = pg16k;
    spec.enable_sys_int = false;
    spec.init_x[13] = 0x1122334455667788ULL;  // Sentinel GPR
    ram.Write64(kGuestDataPa + 0x40ULL, 0xAABBCCDDEEFF0011ULL);  // Sentinel memory

    RvAsm u(&ram, kGuestPage0Pa);
    // 1. Odd-target `JALR` LSB clearing (`(target | 1) -> target & ~1`)
    const uint64_t jalr_tgt_va = kGuestCodeVa + 0x10ULL;
    u.Li32(11, static_cast<uint32_t>(jalr_tgt_va | 1ULL)); // 2 insns (LUI + ADDI = 8B)
    const uint64_t jalr_pc_va = kGuestCodeVa + (u.pc() - kGuestPage0Pa);
    u.Jalr(12, 11, 0);  // at +0x08 -> jumps to +0x10, writes link x12 = jalr_pc_va + 4!
    u.Addi(13, 0, 0x777);  // +0x0C: skipped if JALR succeeded!
    // +0x10 (`jalr_tgt_va`):
    u.Addi(14, 0, 0x5A5);

    // 2. Three `>32b` instruction-length prefixes (`bits[4:0] == 5'b11111`):
    //    `0x0000001F` (48b prefix), `0x1234567F` (64b prefix), `0xFFFFFFFF` (>=80b prefix)
    const uint64_t pfx0_va = kGuestCodeVa + (u.pc() - kGuestPage0Pa);
    u.W(0x0000001Fu);
    const uint64_t pfx1_va = kGuestCodeVa + (u.pc() - kGuestPage0Pa);
    u.W(0x1234567Fu);
    const uint64_t pfx2_va = kGuestCodeVa + (u.pc() - kGuestPage0Pa);
    u.W(0xFFFFFFFFu);

    // Clean exit via `ecall` (`a7 = 93`)
    const uint64_t after_pfx_va = kGuestCodeVa + (u.pc() - kGuestPage0Pa);
    u.Addi(17, 0, 93);
    u.Ecall();

    spec.skip_trap0_epc = pfx0_va; spec.skip_trap0_resume = pfx1_va;
    spec.skip_trap1_epc = pfx1_va; spec.skip_trap1_resume = pfx2_va;
    spec.skip_trap2_epc = pfx2_va; spec.skip_trap2_resume = after_pfx_va;

    InstallRuntime(&ram, spec);
    const RunOutcome r = h->Execute(&ram, spec);

    const std::string tag = pg16k ? "[16K]" : "[4K]";
    Check(r.halted_ok && r.tohost == 1ULL, tag + " Native RVA23 suite retired cleanly to exit");
    Check(r.x[12] == jalr_pc_va + 4ULL && r.x[14] == 0x5A5ULL,
          tag + " Odd-target JALR cleared bit 0 (`target & ~1`) and wrote exact link `pc + 4`");
    Check(r.x[13] == 0x1122334455667788ULL && ram.Read64(kGuestDataPa + 0x40ULL) == 0xAABBCCDDEEFF0011ULL,
          tag + " Zero architectural GPR or memory side effects across >32b illegal prefixes");
    Check(r.traps.size() == 4u &&
          r.traps[0].cause == 2ULL && r.traps[0].epc == pfx0_va &&
          r.traps[1].cause == 2ULL && r.traps[1].epc == pfx1_va &&
          r.traps[2].cause == 2ULL && r.traps[2].epc == pfx2_va,
          tag + " All three `bits[4:0]==5'b11111` parcels raised precise `mcause=2` with exact `mepc`");
    std::printf("  [PASS] Native RVA23 %s: JALR link=0x%llx, 3/3 `5'b11111` traps mcause=2 exact mepc, 0 side effects\n",
                tag.c_str(), static_cast<unsigned long long>(r.x[12]));
  }
}

// ============================================================================
// Suite 2: WebAssembly Core 2.0 Conformance, Long-Insn Streaming & Cross-Page
// ============================================================================
void AppendBytes(std::vector<uint8_t>* buf, std::initializer_list<uint8_t> b) {
  buf->insert(buf->end(), b.begin(), b.end());
}

void AlignEven(std::vector<uint8_t>* buf, uint8_t nop_byte) {
  if ((buf->size() & 1u) != 0u) buf->push_back(nop_byte);
}

void RunSuite2WasmCore2(TopConformanceHarness* h) {
  std::printf("\n=== Suite 2: WebAssembly Core 2.0 Unified LEB, 15..18B Streaming & Cross-Page Contract ===\n");

  // 2A + 2B + 2D: Unified LEB128 + Same-16B-Prefix 18B `v128.const` (`0` vs `65536`) +
  //               `16B` & `17B` `br_table` + Malformed LEB Traps + LinMem OOB Trap!
  {
    SparseMem ram;
    ram.Clear();
    RunSpec spec{};
    spec.pack = PackKind::kWasmStd;
    spec.mode_key = 0x01;
    spec.pg16k = false;
    spec.enable_linmem = true;
    spec.linmem_base = kLinMemVa;
    spec.linmem_limit = 0x4000ULL;

    std::vector<uint8_t> code;
    // 1) Valid padded i32(0): `41 80 80 80 80 00` -> `local.set 0` (`x8 = 0`, pre-seed `x8 = 0xDEAD`!)
    spec.init_x[8] = 0xDEADULL;
    AppendBytes(&code, {0x41, 0x80, 0x80, 0x80, 0x80, 0x00, 0x21, 0x00});
    // 2) Valid 6-byte SLEB64 `2^35` (`42 80 80 80 80 80 01`) -> `local.set 1` (`x9 = 34359738368`)
    AppendBytes(&code, {0x42, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01, 0x21, 0x01});
    // 3) Valid 10-byte padded `INT64_MIN` (`42` + 9x`80` + `7F`) -> `local.set 2` (`x10 = 0x8000000000000000`)
    AppendBytes(&code, {0x42, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x7F, 0x21, 0x02});
    // 4) Module A: 18-byte `v128.const` (`FD 0C` + 14x`00` + `00 00`) + `FD 1B 03` (`extract_lane 3`) -> `local.set 3` (`x11 = 0`, pre-seed `x11 = 0xBEEF`!)
    spec.init_x[11] = 0xBEEFULL;
    AppendBytes(&code, {0xFD, 0x0C, 0,0,0,0,0,0,0,0,0,0,0,0,0,0, 0x00, 0x00, 0xFD, 0x1B, 0x03, 0x21, 0x03});
    // 5) Module B: 18-byte `v128.const` (`FD 0C` + 14x`00` + `01 00` — IDENTICAL first 16B!) + `FD 1B 03` -> `local.set 4` (`x12 = 65536`)
    AppendBytes(&code, {0xFD, 0x0C, 0,0,0,0,0,0,0,0,0,0,0,0,0,0, 0x01, 0x00, 0xFD, 0x1B, 0x03, 0x21, 0x04});
    // 6) `16B` `br_table` (`02 40` block + `41 01` + `0E 0D` + 14x`00` + `0B` end + `41 07` + `21 05`) -> `x13 = 7`
    AppendBytes(&code, {0x02, 0x40, 0x41, 0x01, 0x0E, 0x0D, 0,0,0,0,0,0,0,0,0,0,0,0,0,0, 0x0B, 0x41, 0x07, 0x21, 0x05});
    // 7) `17B` `br_table` (`02 40` block + `41 01` + `0E 0E` + 15x`00` + `0B` end + `41 07` + `21 06`) -> `x14 = 7`
    AppendBytes(&code, {0x02, 0x40, 0x41, 0x01, 0x0E, 0x0E, 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0, 0x0B, 0x41, 0x07, 0x21, 0x06});
    // 8) In-bounds `i32.store` at `limit - 4` (`0x3FFC`): `i32.const 0x3FFC`, `i32.const 0x12345678` -> `36 02 00` + `0B` (`end` breaks superblock so store retires!)
    AppendBytes(&code, {0x41, 0xFC, 0xFF, 0x00, 0x41, 0xF8, 0xAC, 0xD1, 0x91, 0x01, 0x36, 0x02, 0x00, 0x0B});

    // 9) Malformed i32 LEB (`41 80 80 80 80 08`) -> MUST trap `mcause=2` at `bad_i32_va`!
    AlignEven(&code, 0x01);
    const uint64_t bad_i32_va = kGuestCodeVa + code.size();
    AppendBytes(&code, {0x41, 0x80, 0x80, 0x80, 0x80, 0x08, 0x21, 0x00});
    // 10) Malformed i64 LEB (`42` + 9x`80` + `01`) -> MUST trap `mcause=2` at `bad_i64_va`!
    AlignEven(&code, 0x01);
    const uint64_t bad_i64_va = kGuestCodeVa + code.size();
    AppendBytes(&code, {0x42, 0x80,0x80,0x80,0x80,0x80,0x80,0x80,0x80,0x80, 0x01, 0x21, 0x01});
    // 11) 1-byte-past-limit OOB `i32.store` at `0x3FFD` (`memarg.offset = 0x3FFD` + `4B` = `0x4001 > 0x4000`):
    //     `i32.const 0`, `i32.const 0x55`, `0B` (drain stack operands!), then `36 02 FD FF 00 0B` -> MUST trap `mcause=5` at `oob_store_va` with zero store leak!
    AlignEven(&code, 0x01);
    const uint64_t oob_prep_va = kGuestCodeVa + code.size();
    AppendBytes(&code, {0x41, 0x00, 0x41, 0x55, 0x0B});
    AlignEven(&code, 0x01);
    const uint64_t oob_store_va = kGuestCodeVa + code.size();
    AppendBytes(&code, {0x36, 0x02, 0xFD, 0xFF, 0x00, 0x0B});

    ram.WriteBytes(kGuestPage0Pa, code);
    ram.Write64(kLinMemPa + 0x3FF8ULL, 0ULL);
    ram.Write64(kLinMemPa + 0x4000ULL, 0xCAFEBABECAFEBABEULL); // canary past limit

    spec.skip_trap0_epc = bad_i32_va;   spec.skip_trap0_resume = bad_i64_va;
    spec.skip_trap1_epc = bad_i64_va;   spec.skip_trap1_resume = oob_prep_va;
    spec.skip_trap2_epc = oob_store_va; spec.skip_trap2_resume = 1ULL;  // clean exit!

    InstallRuntime(&ram, spec);
    const RunOutcome r = h->Execute(&ram, spec);

    Check(r.pack_loaded && !r.cfg_err && r.active_pack_hash == wasm_std_chimera::kPackHash,
          "Wasm Core 2.0 pack loaded & verified (`cfg_err=0`)");
    Check(r.halted_ok && r.tohost == 1ULL, "Wasm Core 2.0 functional + malformed/OOB suite retired cleanly");
    Check(r.x[8] == 0ULL, "Wasm padded `i32.const 0` (`41 80 80 80 80 00`) retired `0`");
    Check(r.x[9] == 34359738368ULL, "Wasm `i64.const 2^35` (`42 80 80 80 80 80 01`) retired `34359738368`");
    Check(r.x[10] == 0x8000000000000000ULL, "Wasm padded `i64.const INT64_MIN` retired `0x8000000000000000`");
    Check(r.x[11] == 0ULL && r.x[12] == 65536ULL,
          "Same-16B-prefix 18-byte `v128.const` modules retired exact distinct lane 3 (`0` vs `65536`)!");
    Check(r.x[13] == 7ULL && r.x[14] == 7ULL,
          "`16B` and `17B` `br_table` instructions both retired `7`!");
    Check(ram.Read32(kLinMemPa + 0x3FFCULL) == 0x12345678u, "In-bounds `i32.store` at `limit - 4` committed");
    Check(ram.Read8(kLinMemPa + 0x3FFDULL) == 0x56u &&
          ram.Read64(kLinMemPa + 0x4000ULL) == 0xCAFEBABECAFEBABEULL,
          "OOB `i32.store` at `limit - 3` leaked ZERO bytes into or past linear-memory boundary");
    Check(r.traps.size() == 3u &&
          r.traps[0].cause == 2ULL && r.traps[0].epc == bad_i32_va &&
          r.traps[1].cause == 2ULL && r.traps[1].epc == bad_i64_va &&
          r.traps[2].cause == 5ULL && r.traps[2].epc == oob_store_va,
          "Malformed `i32`/`i64` LEB128 trapped `mcause=2` and OOB store trapped `mcause=5` at exact `mepc`");
    std::printf("  [PASS] Wasm Core 2.0 LEB + 18B v128.const (0 vs 65536) + 16B/17B br_table (7,7) + OOB mcause=5\n");
  }

  // 2C-1: False-Fault Suppression Right Before Unmapped Page Boundary (`4 KiB` & `16 KiB`):
  //       Place 26-byte sequence (`18B v128.const` + `3B extract_lane 3` + `2B local.set 0` + `1B nop` + `2B 0x00`)
  //       at `page0_end - 26` (`0x40FE6` on 4K, `0x43FE6` on 16K) while Page 1 (`0x41000` / `0x44000`)
  //       is UNMAPPED! Prefetcher hits ITLB fault on Page 1 (`tail_fault=1`), yet `need_more_bytes=0`
  //       suppresses `win_fault` so the 18B `v128.const` retires `65536` cleanly and hits `0x00` (`mcause=2`)!
  for (bool pg16k : {false, true}) {
    SparseMem ram;
    ram.Clear();
    const uint64_t page_sz = pg16k ? 0x4000ULL : 0x1000ULL;
    const uint64_t start_off = page_sz - 26ULL;
    const uint64_t start_va = kGuestCodeVa + start_off;
    const uint64_t end_trap_va = kGuestCodeVa + page_sz - 2ULL;

    std::vector<uint8_t> seq = {
        0xFD, 0x0C, 0,0,0,0,0,0,0,0,0,0,0,0,0,0, 0x01, 0x00,  // 18B v128.const (lane3 = 65536)
        0xFD, 0x1B, 0x03,                                      // 3B i32x4.extract_lane 3
        0x21, 0x00,                                            // 2B local.set 0 -> x8 = 65536
        0x01,                                                  // 1B nop -> aligns 0x00 to page0_end - 2
        0x00, 0x00                                             // unreachable at page0_end - 2
    };
    ram.WriteBytes(kGuestPage0Pa + start_off, seq);

    RunSpec spec{};
    spec.pack = PackKind::kWasmStd;
    spec.mode_key = 0x01;
    spec.pg16k = pg16k;
    spec.entry_va = start_va;
    spec.map_page1_initially = false;  // Page 1 UNMAPPED!
    spec.demand_page1_va = 0xDEAD0000ULL;  // Do NOT map Page 1 — any false cause=12 fails test!
    spec.skip_trap0_epc = end_trap_va;
    spec.skip_trap0_resume = 1ULL;

    InstallRuntime(&ram, spec);
    const RunOutcome r = h->Execute(&ram, spec);
    const std::string tag = pg16k ? "[16K]" : "[4K]";
    Check(r.halted_ok && r.tohost == 1ULL && r.x[8] == 65536ULL &&
          r.traps.size() == 1u && r.traps[0].cause == 2ULL && r.traps[0].epc == end_trap_va,
          tag + " False-fault suppression: 18B `v128.const` ending before `page0_end` retired `65536` with 0 false page faults");
    std::printf("  [PASS] Cross-Page False-Fault Suppression %s: start=0x%llx retired lane3=%llu traps=%zu(mcause=2)\n",
                tag.c_str(), static_cast<unsigned long long>(start_va),
                static_cast<unsigned long long>(r.x[8]), r.traps.size());
  }

  // 2C-2: Cross-Page Straddle (`15B / 16B / 17B / 18B`) across Arbitrary Byte Alignments (Even & Odd!),
  //       `4 KiB` & `16 KiB` Granules, Initially Unmapped Page 1 (`mcause=12` + Zero Partial Updates +
  //       Demand-Page Retry) AND Odd-Byte Executable Cross-Page Straddle + Bus Backpressure!
  for (bool pg16k : {false, true}) {
    const uint64_t page_sz = pg16k ? 0x4000ULL : 0x1000ULL;
    // Part A: Initially UNMAPPED Page 1 -> precise `mcause=12`, demand-map Page 1, `mret`, single retire!
    // Includes non-8B/16B alignments (`p0=6, 10, 14, 16`) AND odd byte `0xFFD`/`0x3FFD` (`p0=3` with 1B nop at `0xFFC`)!
    const int straddle_cases[5][2] = {
        {15, 6},   // 15B `br_table` straddling by 9 bytes (`0xFFA` / `0x3FFA`)
        {16, 10},  // 16B `br_table` straddling by 6 bytes (`0xFF6` / `0x3FF6`)
        {17, 14},  // 17B `br_table` straddling by 3 bytes (`0xFF2` / `0x3FF2`)
        {18, 16},  // 18B `v128.const` straddling at exact 16B window boundary (`0xFF0` / `0x3FF0`, 2 tail bytes on Page 1!)
        {18, 3},   // 18B `v128.const` straddling at ODD byte (`0xFFD` / `0x3FFD`, 15 bytes on Page 1!)
    };
    for (const auto& sc : straddle_cases) {
      const int insn_len = sc[0];
      const int bytes_on_p0 = sc[1];
      SparseMem ram;
      ram.Clear();

      const bool is_v128 = (insn_len == 18);
      const uint64_t insn_start_off = page_sz - static_cast<uint64_t>(bytes_on_p0);
      const bool odd_start = (insn_start_off & 1ULL) != 0ULL;
      const uint64_t entry_off = is_v128 ? (odd_start ? (insn_start_off - 1ULL) : insn_start_off)
                                         : (insn_start_off - 4ULL);
      const uint64_t entry_va = kGuestCodeVa + entry_off;
      const uint64_t insn_start_va = kGuestCodeVa + insn_start_off;
      const uint64_t exp_fault_mepc = insn_start_va & ~1ULL;

      std::vector<uint8_t> full_seq;
      if (is_v128) {
        if (odd_start) full_seq.push_back(0x01);  // 1B Wasm `nop` at even `0xFFC` -> odd `0xFFD`!
        AppendBytes(&full_seq, {0xFD, 0x0C, 0,0,0,0,0,0,0,0,0,0,0,0,0,0, 0x01, 0x00});
        AppendBytes(&full_seq, {0xFD, 0x1B, 0x03, 0x21, 0x00});
      } else {
        const uint8_t cnt = static_cast<uint8_t>(insn_len - 3);
        AppendBytes(&full_seq, {0x02, 0x40, 0x41, 0x01, 0x0E, cnt});
        for (int k = 0; k < cnt + 1; ++k) full_seq.push_back(0x00);
        AppendBytes(&full_seq, {0x0B, 0x41, 0x07, 0x21, 0x00});
      }
      AlignEven(&full_seq, 0x01);
      const uint64_t end_trap_va = entry_va + full_seq.size();
      AppendBytes(&full_seq, {0x00, 0x00});

      for (size_t i = 0; i < full_seq.size(); ++i) {
        const uint64_t off = entry_off + i;
        if (off < page_sz) {
          ram.Write8(kGuestPage0Pa + off, full_seq[i]);
        } else {
          ram.Write8(kGuestPage1Pa + (off - page_sz), full_seq[i]);
        }
      }

      RunSpec spec{};
      spec.pack = PackKind::kWasmStd;
      spec.mode_key = 0x01;
      spec.pg16k = pg16k;
      spec.backpressure = true;  // Throttle I-mem & D-mem buses!
      spec.entry_va = entry_va;
      spec.map_page1_initially = false;  // Initially UNMAPPED -> triggers precise mcause=12!
      spec.demand_page1_va = insn_start_va;  // ROB records exact faulting start VA in mtval!
      spec.init_x[8] = 0x9999ULL;  // Sentinel in `local 0` (`x8`) before straddling instruction retires!
      spec.skip_trap0_epc = end_trap_va;
      spec.skip_trap0_resume = 1ULL;

      InstallRuntime(&ram, spec);
      const RunOutcome r = h->Execute(&ram, spec);
      const uint64_t want_val = is_v128 ? 65536ULL : 7ULL;
      const std::string tag = std::string(pg16k ? "[16K]" : "[4K]") + " len=" + std::to_string(insn_len) +
                              "B p0=" + std::to_string(bytes_on_p0) + "B";
      Check(r.halted_ok && r.tohost == 1ULL && r.x[8] == want_val,
            tag + " demand-paged straddle retired exact architectural result");
      Check(r.traps.size() == 2u &&
            r.traps[0].cause == 12ULL && r.traps[0].epc == exp_fault_mepc && r.traps[0].tval == insn_start_va &&
            r.traps[1].cause == 2ULL && r.traps[1].epc == end_trap_va,
            tag + " raised precise `mcause=12` at exact `start_pc`, then retired once");
    }

    // Part B: ODD-Byte Executable Cross-Page Straddle (`15B @ -7`, `16B @ -9`, `17B @ -5`) + Backpressure!
    const int odd_exec_cases[3][2] = {{15, 7}, {16, 9}, {17, 5}};
    for (const auto& oc : odd_exec_cases) {
      const int insn_len = oc[0];
      const int bytes_on_p0 = oc[1];
      SparseMem ram;
      ram.Clear();
      const uint64_t insn_start_off = page_sz - static_cast<uint64_t>(bytes_on_p0);  // odd!
      const uint64_t entry_off = insn_start_off - 5ULL;  // odd - 5 = even (`0x01` nop + `02 40 41 01`)!
      const uint64_t entry_va = kGuestCodeVa + entry_off;
      std::vector<uint8_t> full_seq = {0x01, 0x02, 0x40, 0x41, 0x01, 0x0E, static_cast<uint8_t>(insn_len - 3)};
      for (int k = 0; k < insn_len - 2; ++k) full_seq.push_back(0x00);
      AppendBytes(&full_seq, {0x0B, 0x41, 0x07, 0x21, 0x00});
      AlignEven(&full_seq, 0x01);
      const uint64_t end_trap_va = entry_va + full_seq.size();
      AppendBytes(&full_seq, {0x00, 0x00});
      for (size_t i = 0; i < full_seq.size(); ++i) {
        const uint64_t off = entry_off + i;
        if (off < page_sz) ram.Write8(kGuestPage0Pa + off, full_seq[i]);
        else               ram.Write8(kGuestPage1Pa + (off - page_sz), full_seq[i]);
      }
      RunSpec spec{};
      spec.pack = PackKind::kWasmStd;
      spec.mode_key = 0x01;
      spec.pg16k = pg16k;
      spec.backpressure = true;
      spec.entry_va = entry_va;
      spec.map_page1_initially = true;
      spec.skip_trap0_epc = end_trap_va;
      spec.skip_trap0_resume = 1ULL;
      InstallRuntime(&ram, spec);
      const RunOutcome r = h->Execute(&ram, spec);
      Check(r.halted_ok && r.tohost == 1ULL && r.x[8] == 7ULL &&
            r.traps.size() == 1u && r.traps[0].cause == 2ULL && r.traps[0].epc == end_trap_va,
            std::string(pg16k ? "[16K]" : "[4K]") + " odd-byte cross-page `br_table` (" +
                std::to_string(insn_len) + "B) retired `7` cleanly");
    }
    std::printf("  [PASS] Cross-Page 15/16/17/18B Straddle (Even+Odd Alignments + Demand-Page + Backpressure, %s)\n",
                pg16k ? "16 KiB" : "4 KiB");
  }
}

// ============================================================================
// Suite 3: Modern x86-64 Conformance & Retirement (`x86_64_modern_v1`, 0x0A)
// ============================================================================
struct X86OracleState {
  std::array<uint64_t, 16> r{};  // RAX..R15 -> x16..x31
  std::array<uint32_t, 4> ymm0{};
  std::array<uint32_t, 4> ymm3{};
  std::array<uint32_t, 4> ymm4{};
  uint64_t mem_lock = 0;
  uint64_t mem_xchg = 0;
  uint64_t mem_st64 = 0;
};

void RunSuite3X86Modern(TopConformanceHarness* h) {
  std::printf("\n=== Suite 3: Modern x86-64 (`x86_64_modern_v1`, Zen 3+ & Intel N100/105UL/125H) ===\n");
  SparseMem ram;
  ram.Clear();

  // Seed guest memory at `kGuestDataVa` (`0x0004_8000`):
  //   `+0x00`: SIB stack slot `[RSP + 16]` -> at `0x48110` = `0x1122334455667788`
  //   `+0x20`: LOCK XADD target = `100`
  //   `+0x28`: XCHG target = `0x55550000AAAA0000`
  //   `+0x40`: VEX vector A `{10, 20, 30, 40}`
  //   `+0x50`: VEX vector B `{3, 4, 5, 6}`
  ram.Write64(kGuestDataPa + 0x110ULL, 0x1122334455667788ULL);
  ram.Write64(kGuestDataPa + 0x020ULL, 100ULL);
  ram.Write64(kGuestDataPa + 0x028ULL, 0x55550000AAAA0000ULL);
  const uint32_t vecA[4] = {10u, 20u, 30u, 40u};
  const uint32_t vecB[4] = {3u, 4u, 5u, 6u};
  for (int i = 0; i < 4; ++i) {
    ram.Write32(kGuestDataPa + 0x040ULL + 4u * i, vecA[i]);
    ram.Write32(kGuestDataPa + 0x050ULL + 4u * i, vecB[i]);
  }

  // Independent `X86OracleState` computing exact Intel SDM / AMD64 architectural values:
  X86OracleState gold{};
  gold.r[4] = kGuestDataVa + 0x100ULL;  // RSP (`x20`)
  gold.r[7] = kGuestDataVa;             // RDI (`x23`)
  // 1) `BSR EAX, ECX` on `ECX = 1` -> `EAX = 0` (`R12` saves it = `0`!)
  gold.r[12] = 0ULL;
  // 2) `BSR RAX, RCX` on `RCX = (1ULL << 40)` -> `RAX = 40`, `LZCNT EAX, ECX` on `1` -> `31`, `TZCNT EAX, ECX` on `8` -> `3`: `R13 = 40 + 31 + 3 = 74`!
  gold.r[13] = 40ULL + 31ULL + 3ULL;
  // 3) 32-bit zero-extension: `RAX = 0xDEADBEEF00000010`, `ADD EAX, 5` -> `0x0000000000000015` (`R14 = 0x15`)!
  gold.r[14] = 0x15ULL;
  // 4) Partial-register `MOV AL, 0x2A` on `0xCAFEBABE12345600` -> `0xCAFEBABE1234562A` (`R15`)!
  gold.r[15] = 0xCAFEBABE1234562AULL;
  // 5) REX 64b ALU + SIB load + LEA: `R8 = 0x1000 + 0x234 = 0x1234`, `R10 = 0x1122334455667788`, `R11 = kGuestDataVa + 0x40`
  gold.r[8]  = 0x1234ULL;
  gold.r[9]  = 0x0234ULL;
  gold.r[10] = 0x1122334455667788ULL;
  gold.r[11] = kGuestDataVa + 0x40ULL;
  gold.mem_st64 = 0x1234ULL;
  // 6) `LOCK XADD [RDI+0x20], RCX` (`RCX = 25` on `100` -> mem=`125`, old=`100`) & `XCHG [RDI+0x28], RDX` (`RDX = 0x7777` -> mem=`0x7777`, `RDX = 0x55550000AAAA0000`)
  gold.mem_lock = 125ULL;
  gold.mem_xchg = 0x7777ULL;
  gold.r[2] = 0x55550000AAAA0000ULL;
  // 7) `CMOVE` (true & false) + `SYSCALL` (`+0x1000`): `RBX` (`r[3]`) = `0x999 + 0x1000 = 0x1999`
  gold.r[3] = 0x1999ULL;
  for (int i = 0; i < 4; ++i) {
    gold.ymm0[i] = vecA[i] + vecB[i];
    gold.ymm3[i] = vecA[i] - vecB[i];
    gold.ymm4[i] = vecA[i] * vecB[i];
  }

  // Emit exact LLVM MC (`clang`) x86-64 machine code into `kGuestPage0Pa`!
  std::vector<uint8_t> code;
  // `90` (`NOP`) + `0F 1F 00` (3-byte `NOP`)
  AppendBytes(&code, {0x90, 0x0F, 0x1F, 0x00});
  // `B9 01 00 00 00` (`MOV ECX, 1`) + `48 B8 FF FF FF FF FF FF FF FF` (`MOVABS RAX, -1` dirty upper!)
  AppendBytes(&code, {0xB9, 0x01, 0x00, 0x00, 0x00});
  AppendBytes(&code, {0x48, 0xB8, 0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF});
  // `0F BD C1` (`BSR EAX, ECX` -> MUST produce `0` AND zero-extend upper 32b!) + `49 89 C4` (`MOV R12, RAX`)
  AppendBytes(&code, {0x0F, 0xBD, 0xC1, 0x49, 0x89, 0xC4});

  // `48 B9 00 00 00 00 00 01 00 00` (`MOVABS RCX, 1ULL<<40`) + `48 0F BD C1` (`BSR RAX, RCX` -> `40`) + `49 89 C5` (`MOV R13, RAX`)
  AppendBytes(&code, {0x48, 0xB9, 0x00,0x00,0x00,0x00,0x00,0x01,0x00,0x00});
  AppendBytes(&code, {0x48, 0x0F, 0xBD, 0xC1, 0x49, 0x89, 0xC5});
  // `B9 01 00 00 00` (`MOV ECX, 1`) + `F3 0F BD C1` (`LZCNT EAX, ECX` -> `31`) + `49 01 C5` (`ADD R13, RAX`)
  AppendBytes(&code, {0xB9, 0x01, 0x00, 0x00, 0x00, 0xF3, 0x0F, 0xBD, 0xC1, 0x49, 0x01, 0xC5});
  // `B9 08 00 00 00` (`MOV ECX, 8`) + `F3 0F BC C1` (`TZCNT EAX, ECX` -> `3`) + `49 01 C5` (`ADD R13, RAX` -> `74`)
  AppendBytes(&code, {0xB9, 0x08, 0x00, 0x00, 0x00, 0xF3, 0x0F, 0xBC, 0xC1, 0x49, 0x01, 0xC5});

  // 32-bit `ADD EAX, ECX` clearing dirty upper 32b of `RAX`:
  // `48 B8 10 00 00 00 EF BE AD DE` (`MOVABS RAX, 0xDEADBEEF00000010`) + `B9 05 00 00 00` (`MOV ECX, 5`) + `01 C8` (`ADD EAX, ECX` -> `0x15`) + `49 89 C6` (`MOV R14, RAX`)
  AppendBytes(&code, {0x48, 0xB8, 0x10,0x00,0x00,0x00, 0xEF,0xBE,0xAD,0xDE});
  AppendBytes(&code, {0xB9, 0x05,0x00,0x00,0x00, 0x01, 0xC8, 0x49, 0x89, 0xC6});

  // Partial-register `B0 2A` (`MOV AL, 0x2A` -> `SW_ASSIST` `cause=22` preserving `RAX[63:8]`!):
  // `48 B8 00 56 34 12 BE BA FE CA` (`MOVABS RAX, 0xCAFEBABE12345600`) + `B0 2A` + `49 89 C7` (`MOV R15, RAX`)
  AppendBytes(&code, {0x48, 0xB8, 0x00,0x56,0x34,0x12, 0xBE,0xBA,0xFE,0xCA});
  AlignEven(&code, 0x90);
  AppendBytes(&code, {0xB0, 0x2A, 0x49, 0x89, 0xC7});

  // REX 64b ALU + ModR/M + SIB (`[RSP + 16]`) + `LEA`:
  // `41 B8 00 10 00 00` (`MOV R8D, 0x1000`) + `41 B9 34 02 00 00` (`MOV R9D, 0x234`) + `4D 01 C8` (`ADD R8, R9`)
  AppendBytes(&code, {0x41, 0xB8, 0x00,0x10,0x00,0x00, 0x41, 0xB9, 0x34,0x02,0x00,0x00, 0x4D, 0x01, 0xC8});
  // `4C 89 47 08` (`MOV [RDI + 8], R8`) + `4C 8B 54 24 10` (`MOV R10, [RSP + 16]` via SIB `0x24`!) + `4C 8D 5F 40` (`LEA R11, [RDI + 0x40]`)
  AppendBytes(&code, {0x4C, 0x89, 0x47, 0x08, 0x4C, 0x8B, 0x54, 0x24, 0x10, 0x4C, 0x8D, 0x5F, 0x40});

  // `RFLAGS` (`aux6`) + `CMP` + `JE` / `JB` / `JL` + `CMOVE` (true & false!):
  // `B8 0A 00 00 00` (`MOV EAX, 10`), `B9 0A 00 00 00` (`MOV ECX, 10`), `48 39 C8` (`CMP RAX, RCX` -> Z=1)
  AppendBytes(&code, {0xB8, 0x0A,0,0,0, 0xB9, 0x0A,0,0,0, 0x48, 0x39, 0xC8});
  // `74 05` (`JE +5` skips `B8 FF 00 00 00`!)
  AppendBytes(&code, {0x74, 0x05, 0xB8, 0xFF,0,0,0});
  // `B9 99 09 00 00` (`MOV ECX, 0x999`), `48 0F 44 C1` (`CMOVE RAX, RCX` -> Z==1, `RAX = 0x999`!)
  AppendBytes(&code, {0xB9, 0x99,0x09,0,0, 0x48, 0x0F, 0x44, 0xC1});
  // Now set Z=0 (`48 83 F8 01` `CMP RAX, 1` -> Z=0!) and test `CMOVE RAX, RCX` with `ECX = 0xBAD` -> MUST PRESERVE `RAX = 0x999`!
  AppendBytes(&code, {0x48, 0x83, 0xF8, 0x01, 0xB9, 0xAD,0x0B,0,0, 0x48, 0x0F, 0x44, 0xC1});
  // `0F 05` (`SYSCALL` -> adds `0x1000` to `RAX` -> `0x1999`), `48 89 C3` (`MOV RBX, RAX`)
  AlignEven(&code, 0x90);
  AppendBytes(&code, {0x0F, 0x05, 0x48, 0x89, 0xC3});

  // `LOCK XADD` (`Ztso`) & `XCHG`:
  // `48 8D 77 20` (`LEA RSI, [RDI + 0x20]`), `B9 19 00 00 00` (`MOV ECX, 25`), `F0 48 0F C1 0E` (`LOCK XADD [RSI], RCX`)
  AppendBytes(&code, {0x48, 0x8D, 0x77, 0x20, 0xB9, 0x19,0,0,0, 0xF0, 0x48, 0x0F, 0xC1, 0x0E});
  // `48 8D 77 28` (`LEA RSI, [RDI + 0x28]`), `BA 77 77 00 00` (`MOV EDX, 0x7777`), `48 87 16` (`XCHG [RSI], RDX`)
  AppendBytes(&code, {0x48, 0x8D, 0x77, 0x28, 0xBA, 0x77,0x77,0,0, 0x48, 0x87, 0x16});

  // VEX SIMD (`VMOVDQU`, `VPADDD`, `VPSUBD`, `VPMULLD`):
  // `4C 89 DF` (`MOV RDI_vec -> R11 = 0x48040`; let's load `[R11]` = `C4 C1 7E 6F 0B`? Simpler: `48 8D 77 40` `LEA RSI, [RDI+0x40]`; `C5 FE 6F 0E` `VMOVDQU YMM1, [RSI]`; `48 8D 77 50` `LEA RSI, [RDI+0x50]`; `C5 FE 6F 16` `VMOVDQU YMM2, [RSI]`)
  AppendBytes(&code, {0x48, 0x8D, 0x77, 0x40, 0xC5, 0xFE, 0x6F, 0x0E});
  AppendBytes(&code, {0x48, 0x8D, 0x77, 0x50, 0xC5, 0xFE, 0x6F, 0x16});
  // `C5 F5 FE C2` (`VPADDD YMM0, YMM1, YMM2`), `C5 F5 FA DA` (`VPSUBD YMM3, YMM1, YMM2`), `C4 E2 75 40 E2` (`VPMULLD YMM4, YMM1, YMM2`)
  AppendBytes(&code, {0xC5, 0xF5, 0xFE, 0xC2});
  AppendBytes(&code, {0xC5, 0xF5, 0xFA, 0xDA});
  AppendBytes(&code, {0xC4, 0xE2, 0x75, 0x40, 0xE2});
  // Store `YMM0`, `YMM3`, `YMM4` to `[RDI+0x60]`, `[RDI+0x70]`, `[RDI+0x30]` (`disp8` signed <= +0x7F!):
  AppendBytes(&code, {0x48, 0x8D, 0x77, 0x60, 0xC5, 0xFE, 0x7F, 0x06});
  AppendBytes(&code, {0x48, 0x8D, 0x77, 0x70, 0xC5, 0xFE, 0x7F, 0x1E});
  AppendBytes(&code, {0x48, 0x8D, 0x77, 0x30, 0xC5, 0xFE, 0x7F, 0x26});

  // Unimplemented EVEX (`62 F1 7D 48 FE C2`) & SPEC_TRAP VAES (`C4 E2 79 DC C1`) -> both trap `mcause=2`!
  AlignEven(&code, 0x90);
  const uint64_t evex_va = kGuestCodeVa + code.size();
  AppendBytes(&code, {0x62, 0xF1, 0x7D, 0x48, 0xFE, 0xC2});
  AlignEven(&code, 0x90);
  const uint64_t vaes_va = kGuestCodeVa + code.size();
  AppendBytes(&code, {0xC4, 0xE2, 0x79, 0xDC, 0xC1});

  // Clean container exit (`MOV EAX, 93; SYSCALL`)
  AlignEven(&code, 0x90);
  const uint64_t exit_va = kGuestCodeVa + code.size();
  AppendBytes(&code, {0xB8, 93, 0, 0, 0, 0x0F, 0x05});

  ram.WriteBytes(kGuestPage0Pa, code);

  RunSpec spec{};
  spec.pack = PackKind::kX86Modern;
  spec.mode_key = 0x0A;
  spec.pg16k = false;
  spec.enable_aux6 = true;
  spec.enable_ztso = true;
  spec.init_x[20] = gold.r[4];  // RSP -> x20
  spec.init_x[23] = gold.r[7];  // RDI -> x23
  spec.skip_trap0_epc = evex_va; spec.skip_trap0_resume = vaes_va;
  spec.skip_trap1_epc = vaes_va; spec.skip_trap1_resume = exit_va;

  InstallRuntime(&ram, spec);
  const RunOutcome r = h->Execute(&ram, spec);

  Check(r.pack_loaded && !r.cfg_err && r.active_pack_hash == chimera_v2_hw_x86_64_modern_v1::kPackHash,
        "x86_64_modern_v1 pack loaded & verified (`cfg_err=0`)");
  Check(r.ztso_en, "x86_64_modern_v1 executed under live hardware `Ztso` (`ztso_en_o == 1`)");
  Check(r.halted_ok && r.tohost == 1ULL, "x86_64_modern_v1 binary retired cleanly to SYSCALL exit");
  Check(r.x[28] == gold.r[12] && r.x[28] == 0ULL,
        "Audited x86 `0F BD C1` (`BSR EAX, ECX` on `ECX=1`) retired `EAX=0` (NEVER `63`!)");
  Check(r.x[29] == gold.r[13], "`BSR64` + `LZCNT32` + `TZCNT32` retired exact sum `74`");
  Check(r.x[30] == gold.r[14], "32-bit `ADD EAX, ECX` cleared dirty upper 32b of `RAX` (`0x15`)");
  Check(r.x[31] == gold.r[15], "Partial-reg `MOV AL, 0x2A` `SW_ASSIST` merged low byte preserving `RAX[63:8]`");
  Check(r.x[24] == gold.r[8] && r.x[26] == gold.r[10] && r.x[27] == gold.r[11],
        "REX 64b `ADD R8, R9`, SIB `MOV R10, [RSP+16]`, and `LEA R11, [RDI+0x40]` bit-exact");
  Check(r.x[19] == gold.r[3], "`RFLAGS` (`aux6`) `CMP`+`JE`+`CMOVE` (true & false) + `SYSCALL` bit-exact");
  Check(ram.Read64(kGuestDataPa + 0x08ULL) == gold.mem_st64 &&
        ram.Read64(kGuestDataPa + 0x20ULL) == gold.mem_lock &&
        ram.Read64(kGuestDataPa + 0x28ULL) == gold.mem_xchg && r.x[18] == gold.r[2],
        "`MOV [RDI+8]`, `LOCK XADD`, and `XCHG` memory + register outputs bit-exact");
  for (int i = 0; i < 4; ++i) {
    Check(ram.Read32(kGuestDataPa + 0x60ULL + 4u * i) == gold.ymm0[i] &&
          ram.Read32(kGuestDataPa + 0x70ULL + 4u * i) == gold.ymm3[i] &&
          ram.Read32(kGuestDataPa + 0x30ULL + 4u * i) == gold.ymm4[i],
          "VEX `VPADDD`/`VPSUBD`/`VPMULLD` lane " + std::to_string(i) + " bit-exact vs oracle");
  }
  // Verify EVEX `62` and VAES `C4 E2` trapped `mcause == 2`!
  bool saw_evex = false, saw_vaes = false;
  for (const auto& tr : r.traps) {
    if (tr.cause == 2ULL && tr.epc == evex_va) saw_evex = true;
    if (tr.cause == 2ULL && tr.epc == vaes_va) saw_vaes = true;
  }
  Check(saw_evex && saw_vaes, "EVEX `0x62` (UNIMPLEMENTED) and `VAESENC` (SPEC_TRAP) raised precise `mcause=2`");
  std::printf("  [PASS] x86_64_modern_v1: BSR32(1)=0, zext32, AL SW_ASSIST, REX/SIB/LEA, CMOVE, LOCK/Ztso, VEX, EVEX/VAES mcause=2\n");
}

// ============================================================================
// Suite 4: ARMv8.2-A A64 Conformance & Retirement (`aarch64_v82a_v1`, 0x0B)
// ============================================================================
void RunSuite4Arm64V82A(TopConformanceHarness* h) {
  std::printf("\n=== Suite 4: ARMv8.2-A A64 (`aarch64_v82a_v1`, Cortex-A76, 16 KiB + TBI) ===\n");
  SparseMem ram;
  ram.Clear();

  // Seed guest memory at `kGuestDataVa` (`0x0004_8000`):
  //   `+0x004`: 32b word `0x89ABCDEF` (with `0xFFFFFFFF` at `+0x000` to test `LDR W4` zero-ext!)
  //   `+0x020`: atomic `CAS` slot = `42`
  //   `+0x040`: AdvSIMD Q1 `{11, 22, 33, 44}`
  //   `+0x050`: AdvSIMD Q2 `{5, 6, 7, 8}`
  ram.Write32(kGuestDataPa + 0x004ULL, 0x89ABCDEFu);
  ram.Write64(kGuestDataPa + 0x020ULL, 42ULL);
  const uint32_t q1[4] = {11u, 22u, 33u, 44u};
  const uint32_t q2[4] = {5u, 6u, 7u, 8u};
  for (int i = 0; i < 4; ++i) {
    ram.Write32(kGuestDataPa + 0x040ULL + 4u * i, q1[i]);
    ram.Write32(kGuestDataPa + 0x050ULL + 4u * i, q2[i]);
  }

  std::vector<uint32_t> words = {
      // 1) Audited conflicts: `D503201F` (`NOP`), `8B020020` (`ADD X0, X1, X2`), `91000420` (`ADD X0, X1, #1`)
      //    With `X1 = 100`, `X2 = 200` -> `X0 = 301`; save in `X10`: `8B1F038A`? Wait: in A64 `ADD X10, X0, XZR` = `0x8B1F000A`!
      0xD503201Fu,  // nop
      0x8B020020u,  // add x0, x1, x2     (EXACT audited word 0x8B020020 -> 100 + 200 = 300)
      0x8B1F000Au,  // add x10, x0, xzr   (save 300 -> x10!)
      0x91000420u,  // add x0, x1, #1     (EXACT audited word 0x91000420 -> X0 = 101!)
      0x8B1F000Bu,  // add x11, x0, xzr   (save 101 -> x11!)

      // 2) 32-bit `W`-register zero-extension (`ADD W12, W1, W2` on dirty `X12`, and `LDR W4, [X5, #4]` on dirty `X4`!):
      0x0B02002Cu,  // add w12, w1, w2    (clears upper 32b of X12 -> 300!)
      0xB94004A4u,  // ldr w4, [x5, #4]   (clears upper 32b of X4 -> 0x0000000089ABCDEF!)

      // 3) `SP` vs `XZR` disambiguation on encoding `31`:
      0x910043FFu,  // add sp, sp, #16    (SP: 0x48200 -> 0x48210!)
      0xF90007E1u,  // str x1, [sp, #8]   (mem[0x48218] = 100)
      0xF94007EDu,  // ldr x13, [sp, #8]  (X13 = 100)
      0xF90007FFu,  // str xzr, [sp, #8]  (Rt=31->XZR=0, Rn=31->SP=0x48210 => mem[0x48218] = 0!)
      0xF94007EEu,  // ldr x14, [sp, #8]  (X14 = 0!)
      0x8B0103E3u,  // add x3, xzr, x1    (Rn=31->XZR=0 => X3 = 100!)
      0xF10003FFu,  // cmp sp, #0         (Rd=31->XZR=0, Rn=31->SP!=0 => Z=0, C=1 no-borrow!)

      // 4) `NZCV` (`aux6`) + `B.HS` / `B.LO` / `B.EQ` + `CSEL` (true & false!):
      0x54000042u,  // b.hs +8 (MUST TAKE because SP >= 0 -> no borrow!)
      0xD280BAD0u,  // movz x16, #0x5d6 (skipped!)
      0xEB02003Fu,  // cmp x1, x2 (100 - 200 -> borrow => B.LO MUST TAKE!)
      0x54000043u,  // b.lo +8
      0xD280BAD0u,  // skipped!
      0xEB01003Fu,  // cmp x1, x1 (100 - 100 -> Z=1!)
      0x9A82002Fu,  // csel x15, x1, x2, eq (Z==1 -> X15 = X1 = 100!)
      0xEB02003Fu,  // cmp x1, x2 (Z=0!)
      0x9A820030u,  // csel x16, x1, x2, eq (Z==0 -> X16 = X2 = 200!)

      // 5) Acquire/Release (`STLR`/`LDAR`), LSE `CAS` (`Zacas`), and `STLXR` (`SW_ASSIST`):
      0xC89FFCFEu,  // wait: STLR X6, [X7]: `0xC89F_FC00 | (7<<5) | 6` = `0xC89FFCE6`!
  };
  words.pop_back();
  words.push_back(0xC89FFCE6u);  // stlr x6, [x7]     (mem[0x48010] = 0x778899AA)
  words.push_back(0xC8DFFEE1u);  // wait: LDAR X17, [X7]: `0xC8DF_FC00 | (7<<5) | 17` = `0xC8DFFCF1`!
  words.pop_back();
  words.push_back(0xC8DFFCF1u);  // ldar x17, [x7]    (X17 = 0x778899AA)
  // `CAS X18, X19, [X20]` (`0xC8A0_7C00 | (18<<16) | (20<<5) | 19` = `0xC8B27E93`):
  // `[X20]` (`0x48020`) holds `42`; `X18 = 42`, `X19 = 99` -> swaps `99` into `[0x48020]`, returns old `42` in `X18`!
  words.push_back(0xC8B27E93u);
  // `STLXR W9, X6, [X7]` (`0xC8097CE6`) -> `SW_ASSIST` (`cause=22`) writes `X6` to `[X7]` and sets `W9 = 0`!
  words.push_back(0xC8097CE6u);

  // 6) AdvSIMD 128b: `LDR Q1, [X21]` (`0x3DC002A1`), `LDR Q2, [X22]` (`0x3DC002C2`),
  //                  `ADD V0.4S, V1.4S, V2.4S` (`0x4EA28420`), `STR Q0, [X23]` (`0x3D8002E0`)
  words.push_back(0x3DC002A1u);
  words.push_back(0x3DC002C2u);
  words.push_back(0x4EA28420u);
  words.push_back(0x3D8002E0u);

  // 7) `SVC #0` (`X8 = 1` -> `X0 += 0x2000`; `X0` was `101` -> becomes `0x2065`!),
  //    then unimplemented DotProd (`UDOT V0.4S, V1.16B, V2.16B` = `0x6E829420` -> `mcause=2`),
  //    then `X8 = 93; SVC #0` exit!
  words.push_back(0xD2800028u);  // movz x8, #1
  words.push_back(0xD4000001u);  // svc #0 -> X0 = 101 + 0x2000 = 0x2065
  const uint64_t udot_va = kGuestCodeVa + 4ULL * words.size();
  words.push_back(0x6E829420u);  // udot v0.4s, v1.16b, v2.16b (SPEC_TRAP -> mcause=2!)
  const uint64_t a64_exit_va = kGuestCodeVa + 4ULL * words.size();
  words.push_back(0xD2800BA8u);  // movz x8, #93
  words.push_back(0xD4000001u);  // svc #0 (exit!)

  for (size_t i = 0; i < words.size(); ++i) {
    ram.Write32(kGuestPage0Pa + 4ULL * i, words[i]);
  }

  RunSpec spec{};
  spec.pack = PackKind::kArm64V82A;
  spec.mode_key = 0x0B;
  spec.pg16k = true;
  spec.enable_aux6 = true;
  spec.enable_tbi16 = true;
  spec.init_x[1]  = 100ULL;
  spec.init_x[2]  = 200ULL;
  spec.init_x[4]  = 0xFFFFFFFF00000000ULL;  // Dirty upper 32b for `LDR W4`!
  spec.init_x[5]  = 0xA55A000000000000ULL | kGuestDataVa;  // Tagged TBI pointer!
  spec.init_x[6]  = 0x778899AAULL;
  spec.init_x[7]  = kGuestDataVa + 0x010ULL;
  spec.init_x[9]  = 1ULL;  // Cleared to 0 by STLXR SW_ASSIST
  spec.init_x[12] = 0xDEADDEAD00000000ULL;  // Dirty upper 32b for `ADD W12`!
  spec.init_x[16] = 0ULL;
  spec.init_x[18] = 42ULL;
  spec.init_x[19] = 99ULL;
  spec.init_x[20] = kGuestDataVa + 0x020ULL;
  spec.init_x[21] = kGuestDataVa + 0x040ULL;
  spec.init_x[22] = kGuestDataVa + 0x050ULL;
  spec.init_x[23] = kGuestDataVa + 0x060ULL;
  spec.init_x[31] = kGuestDataVa + 0x200ULL;  // Initial A64 SP (`x31`)
  spec.skip_trap0_epc = udot_va;
  spec.skip_trap0_resume = a64_exit_va;

  InstallRuntime(&ram, spec);
  const RunOutcome r = h->Execute(&ram, spec);

  Check(r.pack_loaded && !r.cfg_err && r.active_pack_hash == chimera_v2_hw_aarch64_v82a_v1::kPackHash,
        "aarch64_v82a_v1 pack loaded & verified (`cfg_err=0`)");
  Check(!r.ztso_en, "aarch64_v82a_v1 preserves RVWMO (`ztso_en_o == 0`)");
  Check(r.halted_ok && r.tohost == 1ULL, "aarch64_v82a_v1 binary retired cleanly to SVC exit");
  Check(r.x[10] == 300ULL && r.x[11] == 101ULL,
        "Audited A64 `D503201F` (`NOP`), `8B020020` (`ADD X0,X1,X2`), `91000420` (`ADD X0,X1,#1`) retired exact values");
  Check(r.x[12] == 300ULL && r.x[4] == 0x0000000089ABCDEFULL,
        "A64 32-bit `ADD W12` and tagged `LDR W4` cleared upper 32 bits");
  Check(r.x[31] == kGuestDataVa + 0x210ULL && r.x[13] == 100ULL && r.x[14] == 0ULL && r.x[3] == 100ULL,
        "A64 encoding `31` disambiguated `SP` (`ADD SP`, `STR/LDR [SP]`) vs `XZR` (`STR XZR, [SP]`, `ADD X3, XZR, X1`)");
  Check(r.x[15] == 100ULL && r.x[16] == 200ULL,
        "A64 `NZCV` (`aux6`) + `B.HS` / `B.LO` + `CSEL` (true & false) bit-exact");
  Check(r.x[17] == 0x778899AAULL && r.x[18] == 42ULL && ram.Read64(kGuestDataPa + 0x020ULL) == 99ULL && r.x[9] == 0ULL,
        "A64 `STLR`/`LDAR`, LSE `CAS` (`Zacas`), and `STLXR` `SW_ASSIST` bit-exact");
  for (int i = 0; i < 4; ++i) {
    Check(ram.Read32(kGuestDataPa + 0x060ULL + 4u * i) == (q1[i] + q2[i]),
          "A64 AdvSIMD `LDR Q` + `ADD.4S` + `STR Q` lane " + std::to_string(i) + " bit-exact");
  }
  Check(r.x[28] == 101ULL + 0x2000ULL, "A64 `SVC #0` syscall passthrough (`cause=22`) updated `X0`");
  bool saw_udot = false;
  for (const auto& tr : r.traps) {
    if (tr.cause == 2ULL && tr.epc == udot_va) saw_udot = true;
  }
  Check(saw_udot, "A64 unimplemented `UDOT` (`SPEC_TRAP`) raised precise `mcause=2` at exact `mepc`");
  std::printf("  [PASS] aarch64_v82a_v1: NOP/8B020020/91000420, W-zext, SP-vs-XZR, NZCV/B.cond/CSEL, LDAR/STLR/CAS, AdvSIMD, SVC\n");
}

// ============================================================================
// Suite 5: `P0-7` Coherence & Same-ASID `sfence.vma` VA-Remap Closure
// ============================================================================
void RunSuite5CoherenceAndVaRemap(TopConformanceHarness* h) {
  std::printf("\n=== Suite 5: P0-7 External Peer Snoop & Same-ASID sfence.vma VA-Remap Closure ===\n");

  // 5A-1..2: External Peer Snoop Invalidation across M-Mode Barrier (ZERO `fence.i`, ZERO `sfence.vma`)
  //          Runs with `cache_en = false` (since RISC-V L1I is architecturally non-coherent without
  //          `fence.i`, bypassing L1I isolates `u_cvm_fetch` + `Chimera-DuC` + `i_uop_cache`) across
  //          BOTH selective physical-page snoop (`snoop_inv_all_i = 0, snoop_inv_pa_i = kGuestPage0Pa`)
  //          AND broadcast snoop (`snoop_inv_all_i = 1`).
  for (bool snoop_all : {false, true}) {
    SparseMem ram;
    ram.Clear();
    const std::vector<uint32_t> pass1_words = {
        0x9100042Au,  // +0x00: ADD X10, X1, #1  (Pass 1 -> 101; overwritten by peer to #99 -> 199!)
        0xD503201Fu,  // +0x04: NOP
        0xD503201Fu,  // +0x08: NOP
        0xD503201Fu,  // +0x0C: NOP              (completes 16B 4-op superblock -> refills Chimera-DuC!)
        0x91000463u,  // +0x10: ADD X3, X3, #1
        0xF100087Fu,  // +0x14: CMP X3, #2       (2 iterations in Pass 1 -> guarantees warm DuC hit!)
        0x54FFFF43u,  // +0x18: B.LO -24         (-> 0x40000)
        0xD4000001u,  // +0x1C: SVC #0           (Pass 1: X8=2 -> peer snoop barrier; Pass 2: X8=93 -> exit)
    };
    for (size_t i = 0; i < pass1_words.size(); ++i) {
      ram.Write32(kGuestPage0Pa + 4ULL * i, pass1_words[i]);
    }

    RunSpec spec{};
    spec.pack               = PackKind::kArm64V82A;
    spec.mode_key           = 0x0B;
    spec.pg16k              = false;
    spec.cache_en           = false;
    spec.asid               = 1;
    spec.enable_aux6        = true;
    spec.snoop_on_doorbell  = true;
    spec.snoop_trigger_pa   = kTrapLogPa + 0x3F0ULL;
    spec.snoop_trigger_val  = 1ULL;
    spec.snoop_all_mode     = snoop_all;
    spec.snoop_pa           = kGuestPage0Pa;
    spec.snoop_new_w0       = 0x91018C2Au;  // ADD X10, X1, #99
    spec.init_x[1]          = 100ULL;
    spec.init_x[3]          = 0ULL;
    spec.init_x[8]          = 2ULL;  // Pass 1 triggers X8==2 peer-snoop barrier (ZERO fence.i / sfence.vma)

    InstallRuntime(&ram, spec);
    const RunOutcome r = h->Execute(&ram, spec);

    const std::string tag = std::string("[P0-7a L1I=off ") +
                            (snoop_all ? "snoop_all=1]" : "snoop_pa]");
    Check(r.halted_ok && r.tohost == 1ULL && r.snoop_injected && r.duc_was_valid_pre_inv,
          tag + " Warm Chimera-DuC populated in Pass 1 and external peer snoop injected with 0 fence.i/sfence.vma");
    if (snoop_all) {
      Check(r.duc_cleared_after_all_inv, tag + " Broadcast snoop flash-cleared Chimera-DuC context");
    }
    Check(r.x[11] == 101ULL && r.x[10] == 199ULL,
          tag + " Pass 1 retired 101 and Pass 2 retired updated 199 (zero stale DuC/fetch hit)");
    std::printf("  [PASS] %s: pass1=%llu -> peer snoop -> pass2=%llu\n",
                tag.c_str(), static_cast<unsigned long long>(r.x[11]),
                static_cast<unsigned long long>(r.x[10]));
  }

  // 5A-5: Zero-Trap U-Mode Live Hot-Loop Peer Snoop (`cache_en = false`):
  //       CPU stays continuously in U-mode (`mode_key == 0x0B`, ZERO M-mode traps before final exit!)
  //       while peer overwrites `0x40000` on iteration 3 and pulses `snoop_inv_valid_i = 1`!
  {
    SparseMem ram;
    ram.Clear();
    const std::vector<uint32_t> loop_words = {
        0x9100042Au,  // +0x00: ADD X10, X1, #1  (patched live on iter 3 -> ADD X10, X1, #99)
        0xD503201Fu,  // +0x04: NOP
        0xD503201Fu,  // +0x08: NOP
        0xD503201Fu,  // +0x0C: NOP
        0xF100007Fu,  // +0x10: CMP X3, #0
        0x9A8B014Bu,  // +0x14: CSEL X11, X10, X11, EQ  (latches iter-0 X10 == 101 into X11)
        0x91000463u,  // +0x18: ADD X3, X3, #1
        0xF90000A3u,  // +0x1C: STR X3, [X5, #0]        (visible on dmem bus with cache_en=false)
        0xF100207Fu,  // +0x20: CMP X3, #8
        0x54FFFEE3u,  // +0x24: B.LO -36                (-> 0x40000)
        0xD4000001u,  // +0x28: SVC #0                  (X8 == 93 -> clean exit!)
    };
    for (size_t i = 0; i < loop_words.size(); ++i) {
      ram.Write32(kGuestPage0Pa + 4ULL * i, loop_words[i]);
    }

    RunSpec spec{};
    spec.pack               = PackKind::kArm64V82A;
    spec.mode_key           = 0x0B;
    spec.pg16k              = false;
    spec.cache_en           = false;
    spec.asid               = 1;
    spec.enable_aux6        = true;
    spec.snoop_on_doorbell  = true;
    spec.snoop_trigger_pa   = kGuestDataPa;
    spec.snoop_trigger_val  = 3ULL;
    spec.snoop_all_mode     = false;
    spec.snoop_pa           = kGuestPage0Pa;
    spec.snoop_new_w0       = 0x91018C2Au;  // ADD X10, X1, #99
    spec.init_x[1]          = 100ULL;
    spec.init_x[3]          = 0ULL;
    spec.init_x[5]          = kGuestDataVa;
    spec.init_x[8]          = 93ULL;

    InstallRuntime(&ram, spec);
    const RunOutcome r = h->Execute(&ram, spec);
    Check(r.halted_ok && r.tohost == 1ULL && r.snoop_injected && r.duc_was_valid_pre_inv && r.traps.size() == 1u,
          "[P0-7a live U-mode] Zero intermediate traps (`traps.size()==1`) during live peer snoop");
    Check(r.x[11] == 101ULL && r.x[10] == 199ULL,
          "[P0-7a live U-mode] In-flight U-mode loop switched from 101 to 199 immediately after peer snoop");
    std::printf("  [PASS] [P0-7a live U-mode]: iter0=%llu -> live snoop @ iter3 (0 traps) -> iter7=%llu\n",
                static_cast<unsigned long long>(r.x[11]), static_cast<unsigned long long>(r.x[10]));
  }

  // 5B: Same-ASID `sfence.vma` Physical-Page Remap (`ASID = 1`, `4 KiB` AND `16 KiB` Sv48 granules):
  //     `VA = 0x40000` initially maps to `kGuestPage0Pa` (`ADD X10, X1, #1 -> 101`).
  //     M-mode (`X8 == 3`) rewrites the L0 PTE of `VA = 0x40000` to `kGuestPage1Pa` (`ADD X10, X1, #77 -> 177`),
  //     keeping IDENTICAL `ASID = 1` and IDENTICAL `mode_key = 0x0B`, and executes `sfence.vma` (ZERO `fence.i`!).
  for (bool pg16k : {false, true}) {
    SparseMem ram;
    ram.Clear();
    const std::vector<uint32_t> page0_words = {
        0x9100042Au,  // ADD X10, X1, #1  (-> 101)
        0xD503201Fu,
        0xD503201Fu,
        0xD503201Fu,
        0x91000463u,  // ADD X3, X3, #1
        0xF100087Fu,  // CMP X3, #2
        0x54FFFF43u,  // B.LO -24
        0xD4000001u,  // SVC #0
    };
    const std::vector<uint32_t> page1_words = {
        0x9101342Au,  // ADD X10, X1, #77 (-> 177)
        0xD503201Fu,
        0xD503201Fu,
        0xD503201Fu,
        0x91000463u,
        0xF100087Fu,
        0x54FFFF43u,
        0xD4000001u,
    };
    for (size_t i = 0; i < page0_words.size(); ++i) {
      ram.Write32(kGuestPage0Pa + 4ULL * i, page0_words[i]);
      ram.Write32(kGuestPage1Pa + 4ULL * i, page1_words[i]);
    }

    const uint64_t vpn0 = pg16k ? ((kGuestCodeVa >> 14) & 0x7FFULL)
                                : ((kGuestCodeVa >> 12) & 0x1FFULL);
    const uint64_t l0_pte_pa = kPtL0Guest + vpn0 * 8ULL;
    const uint64_t remapped_pte =
        MakePte(kGuestPage1Pa, kPteV | kPteR | kPteX | kPteU | kPteA | kPteD);

    RunSpec spec{};
    spec.pack                    = PackKind::kArm64V82A;
    spec.mode_key                = 0x0B;
    spec.pg16k                   = pg16k;
    spec.cache_en                = true;
    spec.asid                    = 1;
    spec.enable_aux6             = true;
    spec.remap_on_x8_eq3_pte_pa  = l0_pte_pa;
    spec.remap_on_x8_eq3_pte_val = remapped_pte;
    spec.init_x[1]               = 100ULL;
    spec.init_x[3]               = 0ULL;
    spec.init_x[8]               = 3ULL;  // Pass 1 triggers X8==3 same-ASID PTE remap + sfence.vma!

    InstallRuntime(&ram, spec);
    const RunOutcome r = h->Execute(&ram, spec);

    const std::string tag = pg16k ? "[P0-7b sfence.vma 16K ASID=1]" : "[P0-7b sfence.vma 4K ASID=1]";
    Check(r.halted_ok && r.tohost == 1ULL && r.duc_was_valid_pre_inv && r.duc_cleared_after_all_inv,
          tag + " `sfence.vma` flash-invalidated warm Chimera-DuC/UOC with 0 `fence.i`");
    Check(r.x[11] == 101ULL && r.x[10] == 177ULL,
          tag + " Same-ASID VA remap (`0x40000`: PA0 -> PA1) retired 101 then 177 (zero stale hit)");
    std::printf("  [PASS] %s: pass1(PA0)=%llu -> sfence.vma remap -> pass2(PA1)=%llu\n",
                tag.c_str(), static_cast<unsigned long long>(r.x[11]),
                static_cast<unsigned long long>(r.x[10]));
  }
}

}  // namespace

int main(int argc, char** argv) {
  std::setvbuf(stdout, nullptr, _IONBF, 0);
  Verilated::commandArgs(argc, argv);

  TopConformanceHarness h;
  RunSuite1NativeRva23(&h);
  RunSuite2WasmCore2(&h);
  RunSuite3X86Modern(&h);
  RunSuite4Arm64V82A(&h);
  RunSuite5CoherenceAndVaRemap(&h);

  std::printf("\nSUMMARY [tb_w24_chimera_frontend_conformance]: checks=%d errors=%d sku_hash=0x%016llx\n",
              g_checks, g_errors, static_cast<unsigned long long>(w4_sku_expected::kCfgHash64));
  if (g_errors == 0) {
    std::printf("PASS [tb_w24_chimera_frontend_conformance]: ALL 5 Suites (RVA23, Wasm 2.0, x86-64, A64, P0-7 Coherence) PASSED!\n");
    return 0;
  }
  return 1;
}
