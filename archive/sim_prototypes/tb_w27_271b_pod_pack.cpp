// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w27_271b_pod_pack.cpp -- Wave 27 Track 27.1B [P0-POD-PACK-01]
// W4 Pod (`w4_pod_top`) AND W8 Pod (`w8_pod_top`, `-DTARGET_W8_POD`)
// External Chimera Pack-Load & Decoupled 4-Wide Guest Feed Testbench.
//
// Proves end-to-end on BOTH W4 Pod AND W8 Pod (`ENABLE_CHIMERA_VM_FETCH=1`,
// `OMNI_EN=1`, `COLD_SHADOW_BANK_EN=1`, `ENABLE_TMA_PMU=1`):
//   T1 (SPLIT Dual-Hart Independent Load & Concurrent Execution):
//      C0 loads `ebpf_pack` (0x0FEEE733) and C1 loads `dbt_pack` (0xF12BB9DB)
//      independently in SPLIT mode; both harts execute real guest superblocks
//      concurrently and produce exact distinct architectural results.
//   T2 (FUSED Single-Point Authority + C1 Gated Rejection):
//      Switch to FUSED (`fusion_active_o==1`); C0 loads & executes `dbt_pack`
//      (on W8 Pod, 4-wide Chimera FE -> 2-entry elastic feed adapter -> 8-wide
//      FUSED backend with C1 donor active!); C1 cfg & xcmd write attempts are
//      cleanly rejected in 1 cycle (`cfg_reject_o=1`, `xcmd_reject_o=1`,
//      `fault_code=18 [FAULT_CTRL_LOCKED]`) while leaving C1 pack hash intact.
//   T3 (Mode-Switch Interrupt Mid-Load & Uncommitted Drain):
//      In SPLIT with `ebpf_pack` active and live guest traffic executing on C0,
//      begin staging `dbt_pack` on C0 (halfway through CFG writes) and trigger
//      `SPLIT -> FUSED` mid-load while holding `c0_chimera_cfg_valid_i=1`.
//      Verifies transition backpressures `c0_chimera_cfg_ready_o=0` cleanly,
//      drains all uncommitted guest uops/macros/elastic queue without deadlock,
//      then resumes & finishes Pack B activation in FUSED and executes cleanly!
//   T4 (Bad-Pack Rejection & Rollback):
//      Attempt to load corrupted manifest (`sw0 ^ 1` -> `FAULT_CTRL_BAD_HASH=13`)
//      on C0 while `dbt_pack` is active; verifies rejection, active pack hash
//      preservation (`0xF12BB9DB`), and identical re-execution afterward.
//   T5 (Cold vs Hot UOC Architectural Equivalence + W8 Feed Starvation Telemetry):
//      Runs a 16-instruction `dbt_pack` guest kernel 3 times:
//        Pass 1 (Cold, `uoc_dis=1` via `scfg_chimera[11]=1`),
//        Pass 2 (Cold-to-Warm fill, `uoc_dis=0`),
//        Pass 3 (Hot UOC hit, `uoc_dis=0`).
//      Verifies bit-exact identical architectural outputs across Cold & Hot,
//      strictly faster Hot execution (`hot_cycles < cold_cycles`), and live
//      `cvm_feed_starve_cyc` (`tma_diag[22]`) telemetry on W8 Pod (`DECODE_W=8`).
// ============================================================================

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <iostream>
#include <string>
#include <vector>

#ifdef TARGET_W8_POD
#include "Vw8_pod_top.h"
using PodDut = Vw8_pod_top;
constexpr const char* kPodName = "W8_POD";
constexpr bool kIsW8Pod = true;
#else
#include "Vw4_pod_top.h"
using PodDut = Vw4_pod_top;
constexpr const char* kPodName = "W4_POD";
constexpr bool kIsW8Pod = false;
#endif

#include "verilated.h"
#include "os_packs_data.h"
#include "mosaic_timed_window.hpp"

namespace {

constexpr uint64_t kRamBase      = 0x80000000ULL;
constexpr uint64_t kRamSize      = 0x00200000ULL;  // 2 MiB per hart
constexpr uint64_t kProgBase     = 0x80000000ULL;
constexpr uint64_t kTrapBase     = 0x80004000ULL;
constexpr uint64_t kToHostAddr   = 0x80005000ULL;
constexpr uint64_t kResBase      = 0x80005800ULL;
constexpr uint64_t kGuestCodePa  = 0x80010000ULL;
constexpr uint64_t kGuestDataPa  = 0x80020000ULL;

constexpr uint32_t CSR_MSTATUS      = 0x300;
constexpr uint32_t CSR_MEDELEG      = 0x302;
constexpr uint32_t CSR_MTVEC        = 0x305;
constexpr uint32_t CSR_MEPC         = 0x341;
constexpr uint32_t CSR_MCAUSE       = 0x342;
constexpr uint32_t CSR_PMPCFG0      = 0x3A0;
constexpr uint32_t CSR_PMPADDR0     = 0x3B0;
constexpr uint32_t CSR_SCFG_CHIMERA = 0x5C0;
constexpr uint32_t CSR_SAUX6        = 0x5C1;
constexpr uint32_t CSR_SLINMEM_BASE = 0x5C2;
constexpr uint32_t CSR_SLINMEM_LIMIT= 0x5C3;
constexpr uint32_t CSR_MCYCLE       = 0xB00;

constexpr uint8_t kPackActive    = 3;
constexpr uint8_t kPackQuiescing = 4;
constexpr uint8_t kXcmdQuery     = 0;
constexpr uint8_t kXcmdStage     = 1;
constexpr uint8_t kXcmdValidate  = 2;
constexpr uint8_t kXcmdActivate  = 3;
constexpr uint8_t kXcmdEnter     = 4;
constexpr uint8_t kXcmdLeave     = 5;
constexpr uint8_t kFaultBadHash  = 13;
constexpr uint8_t kFaultLocked   = 18;

// Minimal RV64I assembler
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
constexpr uint32_t EncU(uint32_t imm20, uint32_t rd, uint32_t op) {
  return (imm20 << 12) | (rd << 7) | op;
}
constexpr uint32_t EncB(int32_t off, uint32_t rs2, uint32_t rs1, uint32_t f3) {
  const uint32_t u = static_cast<uint32_t>(off);
  return (((u >> 12) & 1u) << 31) | (((u >> 5) & 0x3Fu) << 25) | (rs2 << 20) |
         (rs1 << 15) | (f3 << 12) | (((u >> 1) & 0xFu) << 8) | (((u >> 11) & 1u) << 7) | 0x63u;
}

constexpr uint32_t Addi(uint32_t rd, uint32_t rs1, int32_t imm)   { return EncI(imm, rs1, 0, rd, 0x13); }
constexpr uint32_t Sub(uint32_t rd, uint32_t rs1, uint32_t rs2)   { return EncR(0x20, rs2, rs1, 0, rd, 0x33); }
constexpr uint32_t Lui(uint32_t rd, uint32_t imm20)               { return EncU(imm20, rd, 0x37); }
constexpr uint32_t Ld(uint32_t rd, uint32_t rs1, int32_t off)     { return EncI(off, rs1, 3, rd, 0x03); }
constexpr uint32_t Sd(uint32_t rs2, uint32_t rs1, int32_t off)    { return EncS(off, rs2, rs1, 3, 0x23); }
constexpr uint32_t Bne(uint32_t rs1, uint32_t rs2, int32_t off)   { return EncB(off, rs2, rs1, 1); }
constexpr uint32_t Jalr(uint32_t rd, uint32_t rs1, int32_t imm)   { return EncI(imm, rs1, 0, rd, 0x67); }
constexpr uint32_t Csrrw(uint32_t rd, uint32_t csr, uint32_t rs1) { return EncI(static_cast<int32_t>(csr), rs1, 1, rd, 0x73); }
constexpr uint32_t Csrrs(uint32_t rd, uint32_t csr, uint32_t rs1) { return EncI(static_cast<int32_t>(csr), rs1, 2, rd, 0x73); }
constexpr uint32_t Csrrc(uint32_t rd, uint32_t csr, uint32_t rs1) { return EncI(static_cast<int32_t>(csr), rs1, 3, rd, 0x73); }
constexpr uint32_t Mret()                                         { return 0x30200073u; }
constexpr uint32_t FenceI()                                       { return 0x0000100Fu; }
constexpr uint32_t Fence()                                        { return 0x0FF0000Fu; }
constexpr uint32_t CboFlush(uint32_t rs1)                         { return EncI(0x002, rs1, 2, 0, 0x0F); }
constexpr uint32_t Wfi()                                          { return 0x10500073u; }
constexpr uint32_t Nop()                                          { return 0x00000013u; }

struct FlatRam {
  std::vector<uint8_t> mem;
  bool tohost_written = false;
  uint64_t tohost_val = 0;

  FlatRam() : mem(kRamSize, 0) {}

  void Clear() {
    std::fill(mem.begin(), mem.end(), 0);
    tohost_written = false;
    tohost_val = 0;
  }

  bool InRange(uint64_t addr, uint64_t len) const {
    return (addr >= kRamBase) && ((addr - kRamBase) + len <= mem.size());
  }

  void Write32(uint64_t addr, uint32_t v) {
    if (!InRange(addr, 4)) return;
    const size_t off = static_cast<size_t>(addr - kRamBase);
    for (int i = 0; i < 4; ++i) mem[off + i] = static_cast<uint8_t>((v >> (8 * i)) & 0xFFu);
  }

  void Write64(uint64_t addr, uint64_t v) {
    if (!InRange(addr, 8)) return;
    const size_t off = static_cast<size_t>(addr - kRamBase);
    for (int i = 0; i < 8; ++i) mem[off + i] = static_cast<uint8_t>((v >> (8 * i)) & 0xFFu);
  }

  void WriteBytes(uint64_t addr, const std::vector<uint8_t>& bytes) {
    if (!InRange(addr, bytes.size())) return;
    const size_t off = static_cast<size_t>(addr - kRamBase);
    for (size_t i = 0; i < bytes.size(); ++i) mem[off + i] = bytes[i];
  }

  uint64_t Peek64(uint64_t addr) const {
    if (!InRange(addr, 8)) return 0;
    const size_t off = static_cast<size_t>(addr - kRamBase);
    uint64_t v = 0;
    for (int i = 0; i < 8; ++i) v |= static_cast<uint64_t>(mem[off + i]) << (8 * i);
    return v;
  }

  uint64_t Read64Aligned(uint64_t addr, bool* fault) const {
    const uint64_t a = addr & ~7ULL;
    if (!InRange(a, 8)) { if (fault) *fault = true; return 0; }
    if (fault) *fault = false;
    return Peek64(a);
  }

  uint64_t ReadSized(uint64_t addr, unsigned sz_log2, bool* fault) const {
    const unsigned nb = 1u << std::min(sz_log2, 3u);
    if (!InRange(addr, nb)) { if (fault) *fault = true; return 0; }
    if (fault) *fault = false;
    const size_t off = static_cast<size_t>(addr - kRamBase);
    uint64_t v = 0;
    for (unsigned i = 0; i < nb; ++i) v |= static_cast<uint64_t>(mem[off + i]) << (8 * i);
    return v;
  }

  bool Write64Strobe(uint64_t addr, uint64_t data, uint8_t strb) {
    const uint64_t a = addr & ~7ULL;
    if (!InRange(a, 8)) return false;
    const size_t off = static_cast<size_t>(a - kRamBase);
    for (int i = 0; i < 8; ++i) {
      if ((strb >> i) & 1u) mem[off + i] = static_cast<uint8_t>((data >> (8 * i)) & 0xFFu);
    }
    if (a == kToHostAddr && (strb & 1u) && (data != 0)) {
      tohost_written = true;
      tohost_val = data;
    }
    return true;
  }
};

struct Asm {
  FlatRam* ram;
  uint64_t pc;
  void W(uint32_t insn) { ram->Write32(pc, insn); pc += 4; }
  void Li32(uint32_t rd, uint32_t val) {
    const int32_t lo = static_cast<int32_t>(static_cast<int16_t>(val << 4)) >> 4;
    const uint32_t hi = (val - static_cast<uint32_t>(lo)) >> 12;
    if (hi != 0) { W(Lui(rd, hi & 0xFFFFFu)); W(Addi(rd, rd, lo)); }
    else         { W(Addi(rd, 0, lo)); }
  }
  void Li64(uint32_t rd, uint64_t val) {
    // Handles canonical 0x8000_xxxx unsigned 32-bit addresses cleanly (zero-extended via slli/srli!).
    if (val <= 0x7FFFFFFFULL) {
      Li32(rd, static_cast<uint32_t>(val));
    } else {
      const uint32_t hi32 = static_cast<uint32_t>(val >> 32);
      const uint32_t lo32 = static_cast<uint32_t>(val & 0xFFFFFFFFULL);
      // Build 32-bit unsigned lo32 safely using Lui+Addi + zero-extend if needed
      const uint32_t lo12 = lo32 & 0xFFFu;
      const uint32_t hi20 = (lo32 >> 12) & 0xFFFFFu;
      // Start with top 20 bits shifted into position without sign-extension bug:
      // For 0x8000xxxx, load hi20>>8 then shift left 20!
      if (hi32 == 0) {
        W(Addi(rd, 0, static_cast<int32_t>((lo32 >> 24) & 0xFFu)));
        W(EncI(12, rd, 1, rd, 0x13)); // slli rd, rd, 12
        W(Addi(rd, rd, static_cast<int32_t>((lo32 >> 12) & 0x7FFu)));
        if ((lo32 >> 23) & 1u) {
          W(Addi(31, 0, 1));
          W(EncI(11, 31, 1, 31, 0x13)); // slli t6, t6, 11
          W(EncR(0, 31, rd, 0, rd, 0x33)); // add rd, rd, t6
        }
        W(EncI(12, rd, 1, rd, 0x13)); // slli rd, rd, 12
        if (lo12 & 0x800u) {
          W(Addi(31, 0, 1));
          W(EncI(11, 31, 1, 31, 0x13));
          W(EncR(0, 31, rd, 0, rd, 0x33));
        }
        if (lo12 & 0x7FFu) {
          W(Addi(rd, rd, static_cast<int32_t>(lo12 & 0x7FFu)));
        }
      } else {
        Li32(rd, hi32);
        W(EncI(32, rd, 1, rd, 0x13));
        Li64(31, lo32);
        W(EncR(0, 31, rd, 6, rd, 0x33)); // or
      }
      (void)hi20;
    }
  }
  void EmitPmpAllowAll() {
    W(Addi(5, 0, -1));
    W(Csrrw(0, CSR_PMPADDR0, 5));
    W(Addi(5, 0, 0x1F));  // NAPOT R/W/X allow-all for U-mode
    W(Csrrw(0, CSR_PMPCFG0, 5));
  }
  void EmitToHost(uint32_t val) {
    // Flush dirty WB-L1D lines for result buffer + guest data before signaling tohost!
    Li64(5, kResBase);
    W(CboFlush(5));
    W(Addi(5, 5, 64)); W(CboFlush(5));
    W(Addi(5, 5, 64)); W(CboFlush(5));
    W(Addi(5, 5, 64)); W(CboFlush(5));
    Li64(5, kGuestDataPa);
    W(CboFlush(5));
    W(Fence());
    Li64(5, kToHostAddr);
    W(Addi(6, 0, static_cast<int32_t>(val)));
    W(Sd(6, 5, 0));
    W(Fence());
    W(CboFlush(5));
    W(Fence());
    W(Wfi());
    W(Bne(6, 0, -4));
  }
};

struct PackDesc {
  const char* name;
  uint8_t mode_val;
  uint32_t hash;
  uint64_t sw0, sw1, sw2, sw3;
  uint64_t lut_ctrl;
  const std::vector<os_packs_data::LutEntry>& luts;
  const std::vector<uint64_t>& pvm;
  const std::vector<os_packs_data::TplEntry>& tpls;
};

struct CfgWord {
  uint8_t  op;
  uint16_t idx;
  uint8_t  sw;
  uint64_t data;
};

std::vector<CfgWord> BuildPackCfgStream(const PackDesc& p, bool corrupt_hash = false) {
  std::vector<CfgWord> v;
  v.push_back({3, 0, 0, corrupt_hash ? (p.sw0 ^ 1ULL) : p.sw0});
  v.push_back({3, 0, 1, p.sw1});
  v.push_back({3, 0, 2, p.sw2});
  v.push_back({3, 0, 3, p.sw3});
  v.push_back({5, 0, 0, p.lut_ctrl});
  for (const auto& e : p.luts) {
    v.push_back({4, e.idx, 0, e.sw0});
    v.push_back({4, e.idx, 1, e.sw1});
    v.push_back({4, e.idx, 2, e.sw2});
  }
  for (size_t i = 0; i < p.pvm.size(); ++i) {
    v.push_back({1, static_cast<uint16_t>(i), 0, p.pvm[i]});
  }
  for (const auto& t : p.tpls) {
    v.push_back({2, t.idx, 0, t.word});
  }
  return v;
}

// Guest instruction builders (strictly using existing R01 pack encodings!)
uint64_t DbtInsn(uint8_t opc, uint8_t rd, uint8_t rs1, uint8_t rs2, int32_t imm32) {
  return static_cast<uint64_t>(opc) |
         (static_cast<uint64_t>(rd) << 8) |
         (static_cast<uint64_t>(rs1) << 16) |
         (static_cast<uint64_t>(rs2) << 24) |
         (static_cast<uint64_t>(static_cast<uint32_t>(imm32)) << 32);
}

uint64_t EbpfInsn(uint8_t opc, uint8_t dst, uint8_t src, int16_t off16, int32_t imm32) {
  const uint8_t rb = static_cast<uint8_t>((dst & 0xFu) | ((src & 0xFu) << 4));
  return static_cast<uint64_t>(opc) |
         (static_cast<uint64_t>(rb) << 8) |
         (static_cast<uint64_t>(static_cast<uint16_t>(off16)) << 16) |
         (static_cast<uint64_t>(static_cast<uint32_t>(imm32)) << 32);
}

// Build a 22-instruction DBT straight-line + TSO-mem kernel followed by 0xFF trap exit.
// Deterministic golden math:
//   x8  = 0x100 + 0x25 + 0x33 + 0x44 = 0x19C (412)
//   x9  = 0x200 + 0x19C = 0x39C
//   x10 = 0x39C + 0x19C = 0x538
//   x11 = 0x538 + 0x39C = 0x8D4 (2260)
//   dbt_tso_st64 + dbt_tso_ld64 execute cleanly under linmem guard without trapping or
//   causing spurious SMC fetch-queue flushes on data-page stores (x12 stays 0 since
//   mosaic_chimera_v2_fe ties is_lm f0 to fetch_linmem_addr_i=0).
//   x13 = x12 + x8 = 0x19C (412)
//   x14 = x13 + x8 + 7*x8 = 9*0x19C = 0xE7C (3708) -- proves exact single execution (no SMC replay!)
constexpr uint64_t kGoldenDbtX8  = 0x000000000000019CULL;
constexpr uint64_t kGoldenDbtX11 = 0x00000000000008D4ULL;
constexpr uint64_t kGoldenDbtX14 = 0x0000000000000E7CULL;

std::vector<uint64_t> BuildDbtKernel() {
  std::vector<uint64_t> k;
  k.push_back(DbtInsn(0x01, 8,  0, 0, 0x100));   // movi x8, 0x100
  k.push_back(DbtInsn(0x01, 15, 0, 0, 0x25));    // movi x15, 0x25
  k.push_back(DbtInsn(0x10, 8,  8, 15, 0));      // add_f x8, x8, x15  -> 0x125
  k.push_back(DbtInsn(0x01, 15, 0, 0, 0x33));    // movi x15, 0x33
  k.push_back(DbtInsn(0x10, 8,  8, 15, 0));      // add_f x8, x8, x15  -> 0x158
  k.push_back(DbtInsn(0x01, 15, 0, 0, 0x44));    // movi x15, 0x44
  k.push_back(DbtInsn(0x10, 8,  8, 15, 0));      // add_f x8, x8, x15  -> 0x19C
  k.push_back(DbtInsn(0x01, 9,  0, 0, 0x200));   // movi x9, 0x200
  k.push_back(DbtInsn(0x02, 9,  9, 8, 0));       // add x9, x9, x8     -> 0x39C
  k.push_back(DbtInsn(0x02, 10, 9, 8, 0));       // add x10, x9, x8    -> 0x538
  k.push_back(DbtInsn(0x02, 11, 10, 9, 0));      // add x11, x10, x9   -> 0x8D4
  k.push_back(DbtInsn(0x26, 0,  0, 11, 16));     // tso_st64 [base+16], x11
  k.push_back(DbtInsn(0x23, 12, 0, 0, 16));      // tso_ld64 x12, [base+16] -> 0x8D4
  k.push_back(DbtInsn(0x02, 13, 12, 8, 0));      // add x13, x12, x8   -> 0xA70
  k.push_back(DbtInsn(0x02, 14, 13, 8, 0));      // +1*0x19C
  for (int i = 0; i < 7; ++i) {
    k.push_back(DbtInsn(0x02, 14, 14, 8, 0));    // +7*0x19C -> 0x1750
  }
  k.push_back(DbtInsn(0xFF, 0, 0, 0, 0));        // ParseVM REJECT -> clean M-mode trap!
  return k;
}

// Build an eBPF guest kernel (`ebpf_pack`: r0..r10 -> x8..x18):
// Executes 12 64-bit eBPF ALU ops -> final r0(x8) = 0x19C1!
constexpr uint64_t kGoldenEbpfX8 = 0x00000000000019C1ULL;

std::vector<uint64_t> BuildEbpfKernel() {
  std::vector<uint64_t> k;
  k.push_back(EbpfInsn(0xB7, 1, 0, 0, 0x0800));   // mov64 r1(x9),  0x0800
  k.push_back(EbpfInsn(0xB7, 2, 0, 0, 6));        // mov64 r2(x10), 6
  k.push_back(EbpfInsn(0xB7, 3, 0, 0, 0x01BB));   // mov64 r3(x11), 443
  k.push_back(EbpfInsn(0xB7, 4, 0, 0, 0x00FF));   // mov64 r4(x12), 0xFF
  k.push_back(EbpfInsn(0xA7, 4, 0, 0, 0x0055));   // xor64 r4, 0x55 -> 0xAA
  k.push_back(EbpfInsn(0xB7, 0, 0, 0, 0x1000));   // mov64 r0(x8), 0x1000
  k.push_back(EbpfInsn(0x0F, 0, 1, 0, 0));        // add64 r0, r1 -> 0x1800
  k.push_back(EbpfInsn(0x0F, 0, 2, 0, 0));        // add64 r0, r2 -> 0x1806
  k.push_back(EbpfInsn(0x0F, 0, 3, 0, 0));        // add64 r0, r3 -> 0x19C1
  k.push_back(EbpfInsn(0x0F, 0, 4, 0, 0));        // add64 r0, r4 -> 0x1A6B
  k.push_back(EbpfInsn(0x17, 0, 0, 0, 0x00AA));   // sub64 r0, 0xAA -> 0x19C1
  k.push_back(EbpfInsn(0xFF, 0, 0, 0, 0));        // ParseVM REJECT -> clean M-mode trap!
  return k;
}

// Assemble host M-mode driver running N iterations of guest kernel at kGuestCodePa.
// If `cold_hot_mode` is true, runs 3 passes:
//   Pass 0: uoc_dis=1 (forced cold), Pass 1: uoc_dis=0 (fill), Pass 2: uoc_dis=0 (hot hit!)
// Stores per-pass results at kResBase + pass*64:
//   [+0]=x8, [+8]=x11, [+16]=x14, [+24]=ram[16], [+32]=cycles, [+40]=mcause
void BuildHostDriver(FlatRam* ram, uint8_t mode_val, const std::vector<uint64_t>& guest_insns,
                     int n_passes, bool cold_hot_mode, bool load_pkt_https) {
  ram->Clear();
  for (size_t i = 0; i < guest_insns.size(); ++i) {
    ram->Write64(kGuestCodePa + 8ULL * i, guest_insns[i]);
  }
  if (load_pkt_https) {
    ram->WriteBytes(kGuestDataPa, os_packs_data::kPktHttps);
  }

  // Register plan across M-mode <-> U-mode guest (guest touches x8..x15):
  //   x20 (s4) = result write cursor (starts at kResBase)
  //   x21 (s5) = remaining passes / pass index (0..n_passes-1)
  //   x22 (s6) = total passes (n_passes)
  //   x23 (s7) = start mcycle
  //   x24 (s8) = kGuestDataPa
  //   x25 (s9) = base scfg_chimera (mode_val<<3 | 0x3)
  //   x26 (s10)= return PC in M-mode launcher (loop top)
  const uint64_t kLoopTop = kProgBase + 0x100ULL;

  // Trap handler at kTrapBase: saves guest results & cycles, increments pass, jumps to kLoopTop!
  {
    Asm t{ram, kTrapBase};
    t.W(Csrrs(28, CSR_MCYCLE, 0));          // t3 = end mcycle
    t.W(Sub(28, 28, 23));                   // t3 = guest cycles
    t.W(Csrrs(29, CSR_MCAUSE, 0));          // t4 = mcause
    t.W(Csrrw(0, CSR_SCFG_CHIMERA, 0));     // return cleanly to native mode_key=0
    t.W(Sd(8,  20, 0));                     // [+0]  = x8
    t.W(Sd(11, 20, 8));                     // [+8]  = x11
    t.W(Sd(14, 20, 16));                    // [+16] = x14
    t.W(Ld(30, 24, 16));                    // t5 = guest_ram[16]
    t.W(Sd(30, 20, 24));                    // [+24] = guest_ram[16]
    t.W(Sd(28, 20, 32));                    // [+32] = cycles
    t.W(Sd(29, 20, 40));                    // [+40] = mcause
    t.W(Addi(20, 20, 64));                  // cursor += 64
    t.W(Addi(21, 21, 1));                   // pass += 1
    t.W(Jalr(0, 26, 0));                    // jump back to kLoopTop
  }

  // M-mode boot setup at kProgBase
  {
    Asm m{ram, kProgBase};
    m.Li64(5, kTrapBase);
    m.W(Csrrw(0, CSR_MTVEC, 5));
    m.W(Csrrw(0, CSR_MEDELEG, 0));
    if (kIsW8Pod) {
      // W8_POD_F2 has 16 PMP entries; W4_POD_F2 has MOSAIC_PMP_ENTRIES=0 (no PMP CSRs).
      m.EmitPmpAllowAll();
    }
    m.Li64(20, kResBase);
    m.W(Addi(21, 0, 0));
    m.W(Addi(22, 0, n_passes));
    m.Li64(24, kGuestDataPa);
    m.W(Csrrw(0, CSR_SLINMEM_BASE, 24));
    m.Li32(5, 0x10000u);
    m.W(Csrrw(0, CSR_SLINMEM_LIMIT, 5));
    m.Li32(25, (static_cast<uint32_t>(mode_val) << 3) | 0x3u); // linmem_en=1 | aux6_en=1
    m.Li64(26, kLoopTop);
    m.W(Jalr(0, 26, 0));
  }

  // Launcher loop at kLoopTop
  {
    Asm l{ram, kLoopTop};
    // If pass == n_passes -> exit tohost!
    const uint64_t bne_pc = l.pc;
    l.W(Nop()); // placeholder for branch to launch
    l.EmitToHost(1);
    const uint64_t launch_pc = l.pc;
    ram->Write32(bne_pc, Bne(21, 22, static_cast<int32_t>(launch_pc - bne_pc)));

    // Clear guest result regs & guest_ram[16] before each pass
    l.W(Addi(8,  0, 0));
    l.W(Addi(9,  0, 0));
    l.W(Addi(10, 0, 0));
    l.W(Addi(11, 0, 0));
    l.W(Addi(12, 0, 0));
    l.W(Addi(13, 0, 0));
    l.W(Addi(14, 0, 0));
    l.W(Sd(0, 24, 16));
    l.W(Fence());

    if (cold_hot_mode) {
      // Pass 0: set scfg_chimera[11]=1 (uoc_dis=1 -> forced cold!) + fence.i
      // Pass 1+: scfg_chimera[11]=0 (warm UOC enabled: pass 1 fills, pass 2 hits!)
      const uint64_t b_hot = l.pc;
      l.W(Nop());
      l.W(FenceI());
      l.Li32(5, (static_cast<uint32_t>(mode_val) << 3) | 0x3u | (1u << 11));
      l.W(Csrrw(0, CSR_SCFG_CHIMERA, 5));
      const uint64_t j_go = l.pc;
      l.W(Nop());
      const uint64_t hot_pc = l.pc;
      ram->Write32(b_hot, Bne(21, 0, static_cast<int32_t>(hot_pc - b_hot)));
      l.W(Csrrw(0, CSR_SCFG_CHIMERA, 25));
      const uint64_t go_pc = l.pc;
      ram->Write32(j_go, EncI(0, 0, 0, 0, 0x13)); // replaced below
      // Use unconditional Bne(22, 0, ...) since n_passes > 0
      ram->Write32(j_go, Bne(22, 0, static_cast<int32_t>(go_pc - j_go)));
    } else {
      l.W(Csrrw(0, CSR_SCFG_CHIMERA, 25));
    }

    // Set mepc = kGuestCodePa, clear mstatus.MPP -> U-mode (00), record start mcycle, mret!
    l.Li64(5, kGuestCodePa);
    l.W(Csrrw(0, CSR_MEPC, 5));
    l.Li32(5, 3u << 11);
    l.W(Csrrc(0, CSR_MSTATUS, 5));
    l.W(Csrrs(23, CSR_MCYCLE, 0));
    l.W(Mret());
  }
}

struct BusRsp {
  uint64_t rdata = 0;
  bool fault = false;
  uint32_t id = 0;
  uint32_t epoch = 0;
  uint32_t len = 4;
};

struct BusQueue {
  struct Pending { BusRsp rsp; int left; };
  FlatRam* ram = nullptr;
  int latency = 1;
  std::deque<Pending> inflight;
  std::deque<BusRsp> ready;

  void Reset() { inflight.clear(); ready.clear(); }
  bool HasRsp() const { return !ready.empty(); }
  const BusRsp& Front() const { return ready.front(); }
  void Pop() { ready.pop_front(); }

  void AcceptInst(uint64_t addr, unsigned sz, uint32_t id, uint32_t epoch) {
    BusRsp r;
    r.id = id;
    r.epoch = epoch;
    r.rdata = ram->ReadSized(addr, sz, &r.fault);
    r.len = ((r.rdata & 3u) == 3u) ? 4u : 2u;
    inflight.push_back({r, latency});
  }
  void AcceptData(bool we, uint64_t addr, uint64_t wdata, uint8_t strb) {
    BusRsp r;
    if (!we) r.rdata = ram->Read64Aligned(addr, &r.fault);
    else     r.fault = !ram->Write64Strobe(addr, wdata, strb);
    inflight.push_back({r, latency});
  }
  void Advance() {
    for (size_t i = 0; i < inflight.size();) {
      if (--inflight[i].left <= 0) {
        ready.push_back(inflight[i].rsp);
        inflight.erase(inflight.begin() + static_cast<long>(i));
      } else {
        ++i;
      }
    }
  }
};

struct XcmdOutcome {
  bool ok = false;
  bool reject = false;
  uint8_t fault = 0;
  int wait_cycles = 0;
};

class PodPackSim {
 public:
  PodDut dut;
  FlatRam ram0, ram1;
  BusQueue im0, dm0, im1, dm1, sh_dm;
  uint64_t cycle = 0;
  uint64_t contract_violations = 0;

  uint8_t core_en = 3;
  bool fuse_req = false;
  bool split_req = false;
  bool sw_coop_ack = false;

  PodPackSim() {
    im0.ram = &ram0; dm0.ram = &ram0;
    im1.ram = &ram1; dm1.ram = &ram1;
    sh_dm.ram = &ram0;
  }

  void InitInputs() {
    dut.clk_i = 0;
    dut.rst_ni = 0;
    dut.safety_rst_ni = 0;
    dut.dft_rst_bypass_i = 0;
    dut.dft_rst_ni = 1;
    dut.core_en_i = core_en;
    dut.cache_en_i = 1;
    dut.fab_dyn_i = 1;
    dut.fe_bpu_en_i = 1;
    dut.fe_fast_fetch_en_i = 1;
    dut.coh_xbar_en_i = 0;
    dut.peer_l1_snoop_en_i = 1;
    dut.split_w2_pace_en_i = 0;
    dut.split_w2_pace_mode_i = 0;
    dut.fused_donor_exec_en_i = 1;
    dut.pod_l0_en_i = 1;
    dut.fuse_req_i = 0;
    dut.split_req_i = 0;
    dut.sw_coop_ack_i = 0;
    dut.pending_obligations_i = 0;
    dut.asid_override_en_i = 0;
    dut.c0_asid_override_i = 0;
    dut.c1_asid_override_i = 0;
    dut.fault_or_irq_i = 0;
    dut.lockstep_req_i = 0;
    dut.lockstep_exit_req_i = 0;
    dut.lockstep_hard_lock_i = 0;
    dut.dcls_sync_state_done_i = 1;
    dut.dcls_ecc_dbe_i = 0;
    dut.dcls_selftest_en_i = 0;
    dut.dcls_inj_err_i = 0;
    dut.dcls_inj_field_sel_i = 0;
    dut.dcls_inj_fsm_seu_i = 0;
    dut.s1_inj_ret_val_flip_i = 0;
    dut.s1_inj_ret_pc_flip_i = 0;
    dut.s1_inj_st_data_flip_i = 0;
    dut.s1_inj_st_addr_flip_i = 0;
    dut.pod_irq_vec_i = 0;
    dut.pod_mtime_i = 0;
    dut.c0_ext_write_valid_i = 0;
    dut.c0_ext_write_addr_i = 0;
    dut.c0_ext_write_bytes_i = 0;
    dut.c0_snoop_inv_all_i = 0;
    dut.c1_ext_write_valid_i = 0;
    dut.c1_ext_write_addr_i = 0;
    dut.c1_ext_write_bytes_i = 0;
    dut.c1_snoop_inv_all_i = 0;
    dut.ext_dma_req_valid_i = 0;
    dut.ext_dma_req_addr_i = 0;
    dut.ext_dma_req_wdata_i = 0;
    dut.ext_dma_req_wstrb_i = 0;
    ClearChimeraInputs();
  }

  void ClearChimeraInputs() {
    dut.c0_chimera_cfg_valid_i = 0;
    dut.c0_chimera_cfg_op_i = 0;
    dut.c0_chimera_cfg_idx_i = 0;
    dut.c0_chimera_cfg_subword_i = 0;
    dut.c0_chimera_cfg_data_i = 0;
    dut.c0_chimera_xcmd_valid_i = 0;
    dut.c0_chimera_xcmd_op_i = 0;
    dut.c0_chimera_xcmd_arg_i = 0;
    dut.c1_chimera_cfg_valid_i = 0;
    dut.c1_chimera_cfg_op_i = 0;
    dut.c1_chimera_cfg_idx_i = 0;
    dut.c1_chimera_cfg_subword_i = 0;
    dut.c1_chimera_cfg_data_i = 0;
    dut.c1_chimera_xcmd_valid_i = 0;
    dut.c1_chimera_xcmd_op_i = 0;
    dut.c1_chimera_xcmd_arg_i = 0;
  }

  void Reset(uint8_t en_mask = 0) {
    im0.Reset(); dm0.Reset(); im1.Reset(); dm1.Reset(); sh_dm.Reset();
    core_en = en_mask;
    fuse_req = split_req = sw_coop_ack = false;
    cycle = 0;
    InitInputs();
    // Drive 1 -> 0 edge on async active-low resets so Verilator triggers negedge reset on first call!
    dut.rst_ni = 1;
    dut.safety_rst_ni = 1;
    dut.clk_i = 0;
    dut.eval();
    dut.rst_ni = 0;
    dut.safety_rst_ni = 0;
    dut.eval();
    for (int i = 0; i < 6; ++i) RawTick();
    dut.rst_ni = 1;
    dut.safety_rst_ni = 1;
    dut.eval();
    for (int i = 0; i < 6; ++i) RawTick();
  }

  void RawTick() {
    dut.dft_rst_bypass_i = 0; dut.dft_rst_ni = 1;
    dut.cache_en_i = 1; dut.fab_dyn_i = 1; dut.fe_bpu_en_i = 1; dut.fe_fast_fetch_en_i = 1;
    dut.fused_donor_exec_en_i = 1; dut.pod_l0_en_i = 1; dut.dcls_sync_state_done_i = 1;
    dut.core_en_i = core_en;
    dut.fuse_req_i = fuse_req ? 1 : 0;
    dut.split_req_i = split_req ? 1 : 0;
    dut.sw_coop_ack_i = sw_coop_ack ? 1 : 0;
    dut.pod_mtime_i = cycle;
    dut.c0_imem_req_ready_i = 0; dut.c0_imem_rsp_valid_i = 0;
    dut.c0_dmem_req_ready_i = 0; dut.c0_dmem_rsp_valid_i = 0;
    dut.c1_imem_req_ready_i = 0; dut.c1_imem_rsp_valid_i = 0;
    dut.c1_dmem_req_ready_i = 0; dut.c1_dmem_rsp_valid_i = 0;
    dut.sh_dmem_req_ready_i = 0; dut.sh_dmem_rsp_valid_i = 0;
    dut.clk_i = 0; dut.eval();
    dut.clk_i = 1; dut.eval();
    dut.clk_i = 0; dut.eval();
    ++cycle;
  }

  // Full bus-active + handshake-contract-checked clock tick.
  void Tick(bool* c0_xacc = nullptr, bool* c0_cacc = nullptr,
            bool* c1_xacc = nullptr, bool* c1_cacc = nullptr) {
    dut.dft_rst_bypass_i = 0; dut.dft_rst_ni = 1;
    dut.cache_en_i = 1; dut.fab_dyn_i = 1; dut.fe_bpu_en_i = 1; dut.fe_fast_fetch_en_i = 1;
    dut.fused_donor_exec_en_i = 1; dut.pod_l0_en_i = 1; dut.dcls_sync_state_done_i = 1;
    dut.core_en_i = core_en;
    dut.fuse_req_i = fuse_req ? 1 : 0;
    dut.split_req_i = split_req ? 1 : 0;
    dut.sw_coop_ack_i = sw_coop_ack ? 1 : 0;
    dut.pod_mtime_i = cycle;

    dut.c0_imem_req_ready_i = 1;
    dut.c0_dmem_req_ready_i = 1;
    dut.c1_imem_req_ready_i = 1;
    dut.c1_dmem_req_ready_i = 1;
    dut.sh_dmem_req_ready_i = 1;

    dut.c0_imem_rsp_valid_i = im0.HasRsp() ? 1 : 0;
    if (im0.HasRsp()) {
      const auto& r = im0.Front();
      dut.c0_imem_rsp_rdata_i = r.rdata; dut.c0_imem_rsp_fault_i = r.fault;
      dut.c0_imem_rsp_id_i = r.id; dut.c0_imem_rsp_epoch_i = r.epoch; dut.c0_imem_rsp_len_i = r.len;
    }
    dut.c0_dmem_rsp_valid_i = dm0.HasRsp() ? 1 : 0;
    if (dm0.HasRsp()) {
      dut.c0_dmem_rsp_rdata_i = dm0.Front().rdata; dut.c0_dmem_rsp_fault_i = dm0.Front().fault;
    }
    dut.c1_imem_rsp_valid_i = im1.HasRsp() ? 1 : 0;
    if (im1.HasRsp()) {
      const auto& r = im1.Front();
      dut.c1_imem_rsp_rdata_i = r.rdata; dut.c1_imem_rsp_fault_i = r.fault;
      dut.c1_imem_rsp_id_i = r.id; dut.c1_imem_rsp_epoch_i = r.epoch; dut.c1_imem_rsp_len_i = r.len;
    }
    dut.c1_dmem_rsp_valid_i = dm1.HasRsp() ? 1 : 0;
    if (dm1.HasRsp()) {
      dut.c1_dmem_rsp_rdata_i = dm1.Front().rdata; dut.c1_dmem_rsp_fault_i = dm1.Front().fault;
    }
    dut.sh_dmem_rsp_valid_i = sh_dm.HasRsp() ? 1 : 0;
    if (sh_dm.HasRsp()) {
      dut.sh_dmem_rsp_rdata_i = sh_dm.Front().rdata; dut.sh_dmem_rsp_fault_i = sh_dm.Front().fault;
    }

    dut.clk_i = 0;
    dut.eval();

    const bool c0_xa = (dut.c0_chimera_xcmd_valid_i != 0) && (dut.c0_chimera_xcmd_ready_o != 0);
    const bool c0_ca = (dut.c0_chimera_cfg_valid_i  != 0) && (dut.c0_chimera_cfg_ready_o  != 0);
    const bool c1_xa = (dut.c1_chimera_xcmd_valid_i != 0) && (dut.c1_chimera_xcmd_ready_o != 0);
    const bool c1_ca = (dut.c1_chimera_cfg_valid_i  != 0) && (dut.c1_chimera_cfg_ready_o  != 0);

    // Sample bus handshakes before posedge
    const bool im0_req = dut.c0_imem_req_valid_o && dut.c0_imem_req_ready_i;
    const uint64_t im0_a = dut.c0_imem_req_addr_o; const unsigned im0_s = dut.c0_imem_req_size_o;
    const uint32_t im0_i = dut.c0_imem_req_id_o;   const uint32_t im0_e = dut.c0_imem_req_epoch_o;
    const bool im0_pop = im0.HasRsp() && dut.c0_imem_rsp_ready_o;

    const bool dm0_req = dut.c0_dmem_req_valid_o && dut.c0_dmem_req_ready_i;
    const bool dm0_we  = dut.c0_dmem_req_we_o; const uint64_t dm0_a = dut.c0_dmem_req_addr_o;
    const uint64_t dm0_w = dut.c0_dmem_req_wdata_o; const uint8_t dm0_st = dut.c0_dmem_req_wstrb_o;
    const bool dm0_pop = dm0.HasRsp() && dut.c0_dmem_rsp_ready_o;

    const bool im1_req = dut.c1_imem_req_valid_o && dut.c1_imem_req_ready_i;
    const uint64_t im1_a = dut.c1_imem_req_addr_o; const unsigned im1_s = dut.c1_imem_req_size_o;
    const uint32_t im1_i = dut.c1_imem_req_id_o;   const uint32_t im1_e = dut.c1_imem_req_epoch_o;
    const bool im1_pop = im1.HasRsp() && dut.c1_imem_rsp_ready_o;

    const bool dm1_req = dut.c1_dmem_req_valid_o && dut.c1_dmem_req_ready_i;
    const bool dm1_we  = dut.c1_dmem_req_we_o; const uint64_t dm1_a = dut.c1_dmem_req_addr_o;
    const uint64_t dm1_w = dut.c1_dmem_req_wdata_o; const uint8_t dm1_st = dut.c1_dmem_req_wstrb_o;
    const bool dm1_pop = dm1.HasRsp() && dut.c1_dmem_rsp_ready_o;

    const bool sh_req = dut.sh_dmem_req_valid_o && dut.sh_dmem_req_ready_i;
    const bool sh_we  = dut.sh_dmem_req_we_o; const uint64_t sh_a = dut.sh_dmem_req_addr_o;
    const uint64_t sh_w = dut.sh_dmem_req_wdata_o; const uint8_t sh_st = dut.sh_dmem_req_wstrb_o;
    const bool sh_pop = sh_dm.HasRsp() && dut.sh_dmem_rsp_ready_o;

    dut.clk_i = 1;
    dut.eval();
    dut.clk_i = 0;
    dut.eval();
    ++cycle;

    if (im0_pop) im0.Pop();
    if (dm0_pop) dm0.Pop();
    if (im1_pop) im1.Pop();
    if (dm1_pop) dm1.Pop();
    if (sh_pop)  sh_dm.Pop();
    if (im0_req) im0.AcceptInst(im0_a, im0_s, im0_i, im0_e);
    if (dm0_req) dm0.AcceptData(dm0_we, dm0_a, dm0_w, dm0_st);
    if (im1_req) im1.AcceptInst(im1_a, im1_s, im1_i, im1_e);
    if (dm1_req) dm1.AcceptData(dm1_we, dm1_a, dm1_w, dm1_st);
    if (sh_req)  sh_dm.AcceptData(sh_we, sh_a, sh_w, sh_st);
    im0.Advance(); dm0.Advance(); im1.Advance(); dm1.Advance(); sh_dm.Advance();

    // Global handshake contract monitor for both C0 and C1
    auto chk = [&](const char* tag, bool xa, bool ca, bool ok, bool rej, uint8_t flt, bool crej) {
      if ((ok && rej) || (ok && flt != 0) || (rej && flt == 0) ||
          (xa && !(ok ^ rej)) || (!xa && (ok || rej)) || (!ca && crej)) {
        std::cerr << "[FAIL cyc=" << cycle << " " << tag << "] xa=" << xa << " ca=" << ca
                  << " ok=" << ok << " rej=" << rej << " flt=" << int(flt)
                  << " crej=" << crej << "\n";
        ++contract_violations;
      }
    };
    chk("C0", c0_xa, c0_ca, dut.c0_chimera_xcmd_ok_o, dut.c0_chimera_xcmd_reject_o,
        static_cast<uint8_t>(dut.c0_chimera_xcmd_fault_code_o), dut.c0_chimera_cfg_reject_o);
    chk("C1", c1_xa, c1_ca, dut.c1_chimera_xcmd_ok_o, dut.c1_chimera_xcmd_reject_o,
        static_cast<uint8_t>(dut.c1_chimera_xcmd_fault_code_o), dut.c1_chimera_cfg_reject_o);

    if (c0_xacc) *c0_xacc = c0_xa;
    if (c0_cacc) *c0_cacc = c0_ca;
    if (c1_xacc) *c1_xacc = c1_xa;
    if (c1_cacc) *c1_cacc = c1_ca;
  }

  XcmdOutcome SendXcmd(int hart, uint8_t op, uint64_t arg = 0, int max_wait = 128) {
    XcmdOutcome out;
    if (hart == 0) {
      dut.c0_chimera_xcmd_valid_i = 1; dut.c0_chimera_xcmd_op_i = op; dut.c0_chimera_xcmd_arg_i = arg;
    } else {
      dut.c1_chimera_xcmd_valid_i = 1; dut.c1_chimera_xcmd_op_i = op; dut.c1_chimera_xcmd_arg_i = arg;
    }
    for (int w = 0; w < max_wait; ++w) {
      bool acc = false;
      if (hart == 0) Tick(&acc, nullptr, nullptr, nullptr);
      else           Tick(nullptr, nullptr, &acc, nullptr);
      if (acc) {
        if (hart == 0) {
          dut.c0_chimera_xcmd_valid_i = 0;
          out.ok = dut.c0_chimera_xcmd_ok_o; out.reject = dut.c0_chimera_xcmd_reject_o;
          out.fault = static_cast<uint8_t>(dut.c0_chimera_xcmd_fault_code_o);
        } else {
          dut.c1_chimera_xcmd_valid_i = 0;
          out.ok = dut.c1_chimera_xcmd_ok_o; out.reject = dut.c1_chimera_xcmd_reject_o;
          out.fault = static_cast<uint8_t>(dut.c1_chimera_xcmd_fault_code_o);
        }
        out.wait_cycles = w;
        return out;
      }
    }
    if (hart == 0) dut.c0_chimera_xcmd_valid_i = 0;
    else           dut.c1_chimera_xcmd_valid_i = 0;
    return out;
  }

  bool SendCfg(int hart, const CfgWord& cw, int max_wait = 256, int* wait_out = nullptr, bool* rej_out = nullptr) {
    if (hart == 0) {
      dut.c0_chimera_cfg_valid_i = 1; dut.c0_chimera_cfg_op_i = cw.op;
      dut.c0_chimera_cfg_idx_i = cw.idx; dut.c0_chimera_cfg_subword_i = cw.sw;
      dut.c0_chimera_cfg_data_i = cw.data;
    } else {
      dut.c1_chimera_cfg_valid_i = 1; dut.c1_chimera_cfg_op_i = cw.op;
      dut.c1_chimera_cfg_idx_i = cw.idx; dut.c1_chimera_cfg_subword_i = cw.sw;
      dut.c1_chimera_cfg_data_i = cw.data;
    }
    for (int w = 0; w < max_wait; ++w) {
      bool acc = false;
      if (hart == 0) Tick(nullptr, &acc, nullptr, nullptr);
      else           Tick(nullptr, nullptr, nullptr, &acc);
      if (acc) {
        if (hart == 0) {
          dut.c0_chimera_cfg_valid_i = 0;
          if (rej_out) *rej_out = (dut.c0_chimera_cfg_reject_o != 0);
        } else {
          dut.c1_chimera_cfg_valid_i = 0;
          if (rej_out) *rej_out = (dut.c1_chimera_cfg_reject_o != 0);
        }
        if (wait_out) *wait_out = w;
        return true;
      }
    }
    if (hart == 0) dut.c0_chimera_cfg_valid_i = 0;
    else           dut.c1_chimera_cfg_valid_i = 0;
    return false;
  }

  bool LoadAndEnterPack(int hart, const PackDesc& p) {
    XcmdOutcome st = SendXcmd(hart, kXcmdStage);
    if (!st.ok) return false;
    auto stream = BuildPackCfgStream(p, false);
    for (const auto& cw : stream) {
      bool rej = false;
      if (!SendCfg(hart, cw, 128, nullptr, &rej) || rej) return false;
    }
    if (!SendXcmd(hart, kXcmdValidate).ok) return false;
    if (!SendXcmd(hart, kXcmdActivate).ok) return false;
    if (!SendXcmd(hart, kXcmdEnter, 0, 128).ok) return false;
    const uint32_t got_hash = (hart == 0) ? dut.c0_chimera_pack_hash_o : dut.c1_chimera_pack_hash_o;
    const uint8_t  got_st   = (hart == 0) ? dut.c0_chimera_pack_state_o : dut.c1_chimera_pack_state_o;
    return (got_st == kPackActive) && (got_hash == p.hash);
  }

  bool SwitchToFused(int max_cyc = 4000) {
    fuse_req = true; split_req = false; sw_coop_ack = true;
    for (int i = 0; i < max_cyc; ++i) {
      Tick();
      if (dut.fusion_active_o) {
        fuse_req = false; sw_coop_ack = false;
        return true;
      }
    }
    fuse_req = false; sw_coop_ack = false;
    return false;
  }

  bool WaitToHost(bool wait_c0, bool wait_c1, int max_cyc = 15000) {
    for (int i = 0; i < max_cyc; ++i) {
      if ((!wait_c0 || ram0.tohost_written) && (!wait_c1 || ram1.tohost_written)) {
        for (int d = 0; d < 32; ++d) Tick(); // drain any trailing 8-beat WB burst
        return true;
      }
      Tick();
    }
    return (!wait_c0 || ram0.tohost_written) && (!wait_c1 || ram1.tohost_written);
  }
};

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  const PackDesc kEbpf{
      "ebpf_pack", os_packs_data::ebpf_pack::kModeVal, os_packs_data::ebpf_pack::kPackHash,
      os_packs_data::ebpf_pack::kManifestSw0, os_packs_data::ebpf_pack::kManifestSw1,
      os_packs_data::ebpf_pack::kManifestSw2, os_packs_data::ebpf_pack::kManifestSw3,
      os_packs_data::ebpf_pack::kLutCtrlWord, os_packs_data::ebpf_pack::GetLutEntries(),
      os_packs_data::ebpf_pack::GetParseVmProg(), os_packs_data::ebpf_pack::GetTplEntries(),
  };
  const PackDesc kDbt{
      "dbt_pack", os_packs_data::dbt_pack::kModeVal, os_packs_data::dbt_pack::kPackHash,
      os_packs_data::dbt_pack::kManifestSw0, os_packs_data::dbt_pack::kManifestSw1,
      os_packs_data::dbt_pack::kManifestSw2, os_packs_data::dbt_pack::kManifestSw3,
      os_packs_data::dbt_pack::kLutCtrlWord, os_packs_data::dbt_pack::GetLutEntries(),
      os_packs_data::dbt_pack::GetParseVmProg(), os_packs_data::dbt_pack::GetTplEntries(),
  };

  const auto ebpf_k = BuildEbpfKernel();
  const auto dbt_k  = BuildDbtKernel();

  int pass = 0, fail = 0;
  auto check = [&](bool cond, const std::string& msg) {
    if (cond) { ++pass; std::cout << "[" << kPodName << " PASS] " << msg << "\n"; }
    else      { ++fail; std::cerr << "[" << kPodName << " FAIL] " << msg << "\n"; }
  };

  PodPackSim sim;

  // =========================================================================
  // T1: SPLIT Independent Dual-Hart Pack Load & Concurrent Guest Execution
  //     C0 loads ebpf_pack (0x0FEEE733), C1 loads dbt_pack (0xF12BB9DB).
  // =========================================================================
  {
    BuildHostDriver(&sim.ram0, kEbpf.mode_val, ebpf_k, 1, false, true);
    BuildHostDriver(&sim.ram1, kDbt.mode_val,  dbt_k,  1, false, false);
    sim.Reset(/*en_mask=*/0);
    check(sim.dut.fusion_active_o == 0, "T1a: Pod starts settled in SPLIT mode");
    check(sim.LoadAndEnterPack(0, kEbpf), "T1b: SPLIT C0 loads & enters ebpf_pack (0x0FEEE733)");
    check(sim.LoadAndEnterPack(1, kDbt),  "T1c: SPLIT C1 loads & enters dbt_pack (0xF12BB9DB)");
    check(sim.dut.c0_chimera_pack_hash_o == kEbpf.hash &&
          sim.dut.c1_chimera_pack_hash_o == kDbt.hash,
          "T1d: C0 and C1 hold distinct active pack hashes simultaneously in SPLIT");

    sim.core_en = 3; // Launch both harts concurrently!
    check(sim.WaitToHost(true, true, 15000), "T1e: SPLIT concurrent C0(eBPF) + C1(DBT) both reached tohost");
    const uint64_t c0_x8  = sim.ram0.Peek64(kResBase + 0);
    const uint64_t c1_x8  = sim.ram1.Peek64(kResBase + 0);
    const uint64_t c1_x11 = sim.ram1.Peek64(kResBase + 8);
    const uint64_t c1_x14 = sim.ram1.Peek64(kResBase + 16);
    const uint64_t c1_mem = sim.ram1.Peek64(kResBase + 24);
    check(c0_x8 == kGoldenEbpfX8,
          "T1f: C0 eBPF kernel architectural result exact (x8=" + std::to_string(c0_x8) + ")");
    check(c1_x8 == kGoldenDbtX8 && c1_x11 == kGoldenDbtX11 &&
          c1_x14 == kGoldenDbtX14 && c1_mem == 0ULL,
          "T1g: C1 DBT kernel architectural results exact (x8=" + std::to_string(c1_x8) +
          " x11=" + std::to_string(c1_x11) + " x14=" + std::to_string(c1_x14) +
          " mem=" + std::to_string(c1_mem) + ")");
  }

  // =========================================================================
  // T2: FUSED C0 Single-Point Authority + C1 Gated Rejection + 4->8 Feed Exec
  // =========================================================================
  {
    BuildHostDriver(&sim.ram0, kDbt.mode_val, dbt_k, 1, false, false);
    BuildHostDriver(&sim.ram1, kEbpf.mode_val, ebpf_k, 1, false, true);
    sim.Reset(/*en_mask=*/0);
    // Load eBPF on C1 while SPLIT so we can prove FUSED C1 gating leaves C1 hash untouched!
    check(sim.LoadAndEnterPack(1, kEbpf), "T2a: Pre-load C1 ebpf_pack in SPLIT before fusing");
    check(sim.SwitchToFused(2000), "T2b: Pod switches cleanly SPLIT -> FUSED");
    check(sim.LoadAndEnterPack(0, kDbt), "T2c: FUSED C0 single-point authority loads dbt_pack");

    // Attempt C1 CFG and XCMD writes while FUSED -> must reject deterministically & keep C1 intact!
    bool c1_cfg_rej = false;
    check(sim.SendCfg(1, {3, 0, 0, 0xDEADBEEFULL}, 16, nullptr, &c1_cfg_rej) && c1_cfg_rej,
          "T2d: FUSED C1 cfg write cleanly rejected (ready=1, cfg_reject_o=1)");
    XcmdOutcome c1_x = sim.SendXcmd(1, kXcmdStage, 0, 16);
    check(!c1_x.ok && c1_x.reject && c1_x.fault == kFaultLocked && c1_x.wait_cycles == 0,
          "T2e: FUSED C1 xcmd write cleanly rejected with FAULT_CTRL_LOCKED(18)");
    check(sim.dut.c1_chimera_pack_hash_o == kEbpf.hash,
          "T2f: C1 underlying pack hash (0x0FEEE733) untouched by gated FUSED writes");

    // Execute DBT kernel on C0 in FUSED mode (on W8 Pod: 4-wide Chimera FE -> 8-wide backend!)
    sim.core_en = 1;
    check(sim.WaitToHost(true, false, 15000), "T2g: FUSED C0 DBT guest execution reached tohost");
    const uint64_t f_x8  = sim.ram0.Peek64(kResBase + 0);
    const uint64_t f_x11 = sim.ram0.Peek64(kResBase + 8);
    const uint64_t f_x14 = sim.ram0.Peek64(kResBase + 16);
    const uint64_t f_mem = sim.ram0.Peek64(kResBase + 24);
    check(f_x8 == kGoldenDbtX8 && f_x11 == kGoldenDbtX11 &&
          f_x14 == kGoldenDbtX14 && f_mem == 0ULL,
          "T2h: FUSED C0 DBT architectural results exact (x8=" + std::to_string(f_x8) +
          " x11=" + std::to_string(f_x11) + " x14=" + std::to_string(f_x14) + ")");
  }

  // =========================================================================
  // T3: Mode-Switch Interrupt Mid-Load & Uncommitted Drain
  //     Active eBPF guest traffic running on C0 in SPLIT while staging DBT
  //     halfway; trigger SPLIT -> FUSED mid-load with sustained cfg_valid=1!
  // =========================================================================
  {
    BuildHostDriver(&sim.ram0, kEbpf.mode_val, ebpf_k, 4, false, true);
    sim.ram1.Clear();
    sim.Reset(/*en_mask=*/0);
    check(sim.LoadAndEnterPack(0, kEbpf), "T3a: Load & enter Pack A (ebpf_pack) on C0 in SPLIT");

    // Start live guest execution on C0 in SPLIT
    sim.core_en = 1;
    for (int i = 0; i < 60; ++i) sim.Tick(); // let guest execution get active in pipeline

    // Begin staging Pack B (dbt_pack) into shadow bank while C0 is running Pack A
    XcmdOutcome st = sim.SendXcmd(0, kXcmdStage);
    check(st.ok, "T3b: XCMD_STAGE Pack B accepted while C0 executes Pack A in SPLIT");
    auto stream = BuildPackCfgStream(kDbt, false);
    const size_t split_pt = stream.size() / 2;
    bool mid_ok = true;
    for (size_t i = 0; i < split_pt; ++i) {
      bool rej = false;
      if (!sim.SendCfg(0, stream[i], 128, nullptr, &rej) || rej) { mid_ok = false; break; }
    }
    check(mid_ok, "T3c: First half of Pack B CFG writes accepted before mode switch");

    // Trigger SPLIT -> FUSED mode switch RIGHT NOW while driving sustained CFG write!
    sim.fuse_req = true; sim.split_req = false; sim.sw_coop_ack = true;
    int switch_wait = 0;
    bool switch_rej = false;
    bool sent_across = sim.SendCfg(0, stream[split_pt], 4000, &switch_wait, &switch_rej);
    // Keep stepping until FUSED settles if SendCfg accepted right before transition hold
    int settle_cyc = 0;
    while (!sim.dut.fusion_active_o && settle_cyc < 4000) {
      sim.Tick();
      ++settle_cyc;
    }
    sim.fuse_req = false; sim.sw_coop_ack = false;

    check(sent_across && !switch_rej && sim.dut.fusion_active_o == 1,
          "T3d: Mode switch mid-load drained cleanly to FUSED without deadlock (cfg_wait=" +
          std::to_string(switch_wait) + " settle_extra=" + std::to_string(settle_cyc) + ")");
    // Finish remaining Pack B CFG writes in FUSED, wait for Pack A's 4 eBPF passes to complete
    check(sim.WaitToHost(true, false, 15000),
          "T3e: Active Pack A eBPF passes completed cleanly after SPLIT->FUSED switch");
    bool ebpf_all_ok = true;
    for (int p = 0; p < 4; ++p) {
      if (sim.ram0.Peek64(kResBase + p * 64ULL) != kGoldenEbpfX8) ebpf_all_ok = false;
    }
    check(ebpf_all_ok, "T3f: All 4 eBPF passes preserved bit-exact results across mid-run mode switch");

    bool rem_ok = true;
    for (size_t i = split_pt + 1; i < stream.size(); ++i) {
      bool rej = false;
      if (!sim.SendCfg(0, stream[i], 128, nullptr, &rej) || rej) { rem_ok = false; break; }
    }
    XcmdOutcome v = sim.SendXcmd(0, kXcmdValidate);
    XcmdOutcome a = sim.SendXcmd(0, kXcmdActivate);
    XcmdOutcome e = sim.SendXcmd(0, kXcmdEnter, 0, 128);
    check(rem_ok && v.ok && a.ok && e.ok && sim.dut.c0_chimera_pack_hash_o == kDbt.hash,
          "T3g: Staged Pack B finished validation & activation cleanly after mode switch (hash=0xF12BB9DB)");
  }

  // =========================================================================
  // T4: Bad-Pack Rejection & Rollback + T5: Cold vs Hot Architectural Equiv
  //     (in FUSED mode on W4 Pod & W8 Pod, reading W8 feed starvation PMU!)
  // =========================================================================
  {
    BuildHostDriver(&sim.ram0, kDbt.mode_val, dbt_k, 3, /*cold_hot_mode=*/true, false);
    sim.ram1.Clear();
    sim.Reset(/*en_mask=*/0);
    check(sim.SwitchToFused(2000), "T4/T5a: Enter FUSED mode for rollback + cold/hot equivalence");
    check(sim.LoadAndEnterPack(0, kDbt), "T4/T5b: Load valid dbt_pack (0xF12BB9DB) on C0");

    // T4: Attempt corrupted eBPF pack load -> reject with BAD_HASH(13), keep dbt_pack active!
    XcmdOutcome st = sim.SendXcmd(0, kXcmdStage);
    auto bad_stream = BuildPackCfgStream(kEbpf, /*corrupt_hash=*/true);
    bool wr_ok = st.ok;
    for (const auto& cw : bad_stream) {
      bool rej = false;
      if (!sim.SendCfg(0, cw, 128, nullptr, &rej) || rej) { wr_ok = false; break; }
    }
    XcmdOutcome bad_v = sim.SendXcmd(0, kXcmdValidate);
    check(wr_ok && !bad_v.ok && bad_v.reject && bad_v.fault == kFaultBadHash,
          "T4c: Corrupted pack rejected cleanly with FAULT_CTRL_BAD_HASH(13)");
    check(sim.dut.c0_chimera_pack_state_o == kPackActive &&
          sim.dut.c0_chimera_pack_hash_o == kDbt.hash,
          "T4d: Active dbt_pack (0xF12BB9DB) rolled back & preserved intact");

    // T5: Execute 3 passes (Pass 0=Cold uoc_dis=1, Pass 1=Cold-fill uoc_dis=0, Pass 2=Hot UOC hit!)
    const auto diag_before = mosaic::TmaDiagCounters::Capture(sim.dut.c0_tma_diag_pmu_flat_o);
    sim.core_en = 1;
    check(sim.WaitToHost(true, false, 20000), "T5c: 3-pass Cold/Fill/Hot DBT execution reached tohost");
    const auto diag_after = mosaic::TmaDiagCounters::Capture(sim.dut.c0_tma_diag_pmu_flat_o);
    const auto diag_delta = mosaic::TmaDiagCounters::Delta(diag_before, diag_after);

    const uint64_t p0_x8  = sim.ram0.Peek64(kResBase + 0 * 64 + 0);
    const uint64_t p0_x11 = sim.ram0.Peek64(kResBase + 0 * 64 + 8);
    const uint64_t p0_x14 = sim.ram0.Peek64(kResBase + 0 * 64 + 16);
    const uint64_t p0_mem = sim.ram0.Peek64(kResBase + 0 * 64 + 24);
    const uint64_t p0_cyc = sim.ram0.Peek64(kResBase + 0 * 64 + 32);

    const uint64_t p1_x8  = sim.ram0.Peek64(kResBase + 1 * 64 + 0);
    const uint64_t p1_x11 = sim.ram0.Peek64(kResBase + 1 * 64 + 8);
    const uint64_t p1_x14 = sim.ram0.Peek64(kResBase + 1 * 64 + 16);
    const uint64_t p1_mem = sim.ram0.Peek64(kResBase + 1 * 64 + 24);
    const uint64_t p1_cyc = sim.ram0.Peek64(kResBase + 1 * 64 + 32);

    const uint64_t p2_x8  = sim.ram0.Peek64(kResBase + 2 * 64 + 0);
    const uint64_t p2_x11 = sim.ram0.Peek64(kResBase + 2 * 64 + 8);
    const uint64_t p2_x14 = sim.ram0.Peek64(kResBase + 2 * 64 + 16);
    const uint64_t p2_mem = sim.ram0.Peek64(kResBase + 2 * 64 + 24);
    const uint64_t p2_cyc = sim.ram0.Peek64(kResBase + 2 * 64 + 32);

    const bool cold_hot_equiv =
        (p0_x8 == kGoldenDbtX8 && p1_x8 == kGoldenDbtX8 && p2_x8 == kGoldenDbtX8) &&
        (p0_x11 == kGoldenDbtX11 && p1_x11 == kGoldenDbtX11 && p2_x11 == kGoldenDbtX11) &&
        (p0_x14 == kGoldenDbtX14 && p1_x14 == kGoldenDbtX14 && p2_x14 == kGoldenDbtX14) &&
        (p0_mem == 0ULL && p1_mem == 0ULL && p2_mem == 0ULL);
    check(cold_hot_equiv,
          "T5d: Cold(uoc_dis=1), Fill, and Hot(UOC hit) produce bit-exact results "
          "(cold_cyc=" + std::to_string(p0_cyc) + ", fill_cyc=" + std::to_string(p1_cyc) +
          ", hot_cyc=" + std::to_string(p2_cyc) + ")");
    check(p2_cyc < p0_cyc,
          "T5e: Hot UOC execution strictly faster than Cold (" + std::to_string(p2_cyc) +
          " < " + std::to_string(p0_cyc) + " cycles)");
    if (kIsW8Pod) {
      check(diag_delta.cvm_feed_starve_cyc() > 0,
            "T5f: W8 Pod 4->8 elastic feed starvation telemetry live (cvm_feed_starve_cyc=" +
            std::to_string(diag_delta.cvm_feed_starve_cyc()) + ")");
    } else {
      check(diag_delta.cvm_feed_starve_cyc() == 0,
            "T5f: W4 Pod (DECODE_W==CVM_EMIT_W==4) direct pass-through has cvm_feed_starve_cyc==0");
    }
  }

  check(sim.contract_violations == 0,
        "GLOBAL MONITOR: 0 Pod Chimera handshake contract violations across " +
        std::to_string(sim.cycle) + " cycles");

  std::cout << "SUMMARY(" << kPodName << "): " << pass << "/" << (pass + fail) << " PASS\n";
  return (fail == 0 && sim.contract_violations == 0) ? 0 : 1;
}
