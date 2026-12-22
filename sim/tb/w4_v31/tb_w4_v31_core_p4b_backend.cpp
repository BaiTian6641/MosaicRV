// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/w4_v31/tb_w4_v31_core_p4b_backend.cpp -- W4 Chimera-Omni v3.1 Phase 4B
// Live Full-Core Superset Backend Verification Testbench on canonical
// `Vw4_chimera_mpu_top` (`SKU=W4_STD_PROD`, verified on BOTH `H0`
// (`USE_ICS55_HARD_SRAM=0`) and `H1` (`USE_ICS55_HARD_SRAM=1`, real official
// ICsprout55 `.v` SRAM models) with 0-byte exact `H0 == H1` parity!).
//
// Proves LIVE on fresh `Vw4_chimera_mpu_top`:
//   Test 1: `UOP_CALL_NATIVE` / `CHIMERA.RET` 1-Cycle Atomic `x2 <-> e6` Swap
//           - T1a: U-mode (`V=0`) guest `SYS_OP_CALL_NATIVE` -> Native RV64 ->
//                  `CHIMERA.RET` roundtrip with 0 kernel traps, exact `x2`/`e6`
//                  swap & restore, and exact `CSR_UCHIMERA_SAVED_MODE/RET_PC`.
//           - T1b: 1,000 back-to-back speculative mispredicted `CALL_NATIVE`
//                  swaps behind LFSR branches proving ZERO PRF tag leak
//                  (`mosaic_rename.free_count` conserved) & exact `x2` recovery.
//           - T1c: Strict privilege & virtualization boundary isolation:
//                  M/S-mode -> `mcause=2` (`EXC_ILLEGAL_INSN`);
//                  VU/VS-mode (`V=1`) -> `mcause=22` (`EXC_VIRTUAL_INSN`).
//   Test 2: Dual Physical Flag Renaming (`CF(1b) + SPAZO(5b)`) & 0-Bubble IQ
//           - Partial SPAZO-only `INC` preserving `CF=1` into dependent `ADC`
//             and `JNZ`.
//           - Partial CF-only `STC`/`CLC` preserving `SPAZO` (`ZF=1`) into
//             dependent `JZ` and `ADC`.
//           - 64-iteration dependent `ADD -> INC -> ADC -> JNZ` chain proving
//             0 leaked CF/SPAZO physical flag tags.
//   Test 3: Enhanced `mosaic_alu.sv` & 3-Input 4:2 CSA AGU (`mosaic_csa_agu.sv`)
//           - T3a: `Zicond` (`czero.eqz`/`czero.nez`), guest `zext32`, and
//                  `TAG_GUARD_EQ` pass + mismatch -> 4-cycle `CHIMERA.UEXIT`.
//           - T3b: Native `sh2add + ld`, guest scaled-index SIB load
//                  (`rs1 + (rs2 << scale) + disp32`), and 66-bit `I08` wrap
//                  attack (`0xFFFF_FFFF_FFFF_FFF8 + 8`) trapping cleanly with
//                  `mcause=5` (load) / `mcause=7` (store) and 0 bus leak.
//   Test 4: Symmetric `2L2S` Paired LSU (`LDP`/`STP` + `FP80` + Trap-5) & WCB
//           - T4a: Adjacent paired `STP`/`LDP` + `FP80` 64b+16b roundtrip.
//           - T4b: Trap-5 2nd-op page fault reporting exact
//                  `mepc = pc + sec_pc_delta` (`+4`) for both load (`mcause=13`)
//                  and store (`mcause=15`).
//           - T4c: Default-ON `mosaic_wcb` (`W27_CORE_WCB_EN=1` on `W4_STD_PROD`)
//                  streaming fill + live external snoop flush coherence.
//   Test 5: Mixed-ROB Per-Uop Lockless `uop.ztso == 1` vs `uop.ztso == 0`
//           - T5a: `uop.ztso == 1` speculative TSO load catches live remote
//                  snoop (`ztso_replay_ctr_o >= 1`) and observes `NEW_VAL`.
//           - T5b: Native RV64 `uop.ztso == 0` RVWMO load is NOT spuriously
//                  replayed (`ztso_replay_ctr_o == 0`), PLUS live mixed-ROB
//                  co-resident `uop.ztso==1` + `uop.ztso==0` bundle proving
//                  selective per-uop replay inside the SAME ROB!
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
constexpr uint16_t CSR_SSTATUS             = 0x100;
constexpr uint16_t CSR_STVEC               = 0x105;
constexpr uint16_t CSR_SENVCFG             = 0x10A;
constexpr uint16_t CSR_SEPC                = 0x141;
constexpr uint16_t CSR_SATP                = 0x180;
constexpr uint16_t CSR_VSSTATUS            = 0x200;
constexpr uint16_t CSR_VSATP               = 0x280;
constexpr uint16_t CSR_MSTATUS             = 0x300;
constexpr uint16_t CSR_MEDELEG             = 0x302;
constexpr uint16_t CSR_MTVEC               = 0x305;
constexpr uint16_t CSR_MCOUNTEREN          = 0x306;
constexpr uint16_t CSR_MENVCFG             = 0x30A;
constexpr uint16_t CSR_MSCRATCH            = 0x340;
constexpr uint16_t CSR_MEPC                = 0x341;
constexpr uint16_t CSR_MCAUSE              = 0x342;
constexpr uint16_t CSR_MTVAL               = 0x343;
constexpr uint16_t CSR_PMPCFG0             = 0x3A0;
constexpr uint16_t CSR_PMPADDR0            = 0x3B0;
constexpr uint16_t CSR_PMPADDR1            = 0x3B1;
constexpr uint16_t CSR_PMPADDR2            = 0x3B2;
constexpr uint16_t CSR_SCFG_CHIMERA        = 0x5C0;
constexpr uint16_t CSR_SAUX6               = 0x5C1;
constexpr uint16_t CSR_SLINMEM_BASE        = 0x5C2;
constexpr uint16_t CSR_SLINMEM_LIMIT       = 0x5C3;
constexpr uint16_t CSR_SGUEST_BASE0        = 0x5C5;
constexpr uint16_t CSR_HSTATUS             = 0x600;
constexpr uint16_t CSR_HEDELEG             = 0x602;
constexpr uint16_t CSR_HENVCFG             = 0x60A;
constexpr uint16_t CSR_HGATP               = 0x680;
constexpr uint16_t CSR_MCFG_MMU            = 0x7C2;
constexpr uint16_t CSR_UCHIMERA_HANDLER    = 0x800;
constexpr uint16_t CSR_UCHIMERA_EXIT_PC    = 0x801;
constexpr uint16_t CSR_UCHIMERA_EXIT_INFO  = 0x802;
constexpr uint16_t CSR_UCHIMERA_SAVED_MODE = 0x803;
constexpr uint16_t CSR_UCHIMERA_RET_PC     = 0x804;

constexpr uint64_t kResetPa      = 0x80000000ULL;
constexpr uint64_t kTrapMPa      = 0x80004000ULL;
constexpr uint64_t kResultPa     = 0x80010000ULL;
constexpr uint64_t kTohostPa     = 0x80018000ULL;
constexpr uint64_t kDataPa       = 0x80020000ULL;
constexpr uint64_t kGuestCodePa  = 0x80040000ULL;
constexpr uint64_t kNativeFnPa   = 0x80042000ULL;
constexpr uint64_t kUexitHdlPa   = 0x80043000ULL;
constexpr uint64_t kGuestDataPa  = 0x80050000ULL;
constexpr uint64_t kSlowDataPa   = 0x80064000ULL;
constexpr uint64_t kTargetDataPa = 0x80065000ULL;
constexpr uint64_t kSlow2DataPa  = 0x80066000ULL;
constexpr uint64_t kTgt2DataPa   = 0x80067000ULL;
constexpr uint64_t kNonContigPa  = 0x80070000ULL;

constexpr uint64_t kGuestCodeVa  = 0x00040000ULL;
constexpr uint64_t kNativeFnVa   = 0x00042000ULL;
constexpr uint64_t kUexitHdlVa   = 0x00043000ULL;
constexpr uint64_t kGuestDataVa  = 0x00050000ULL;
constexpr uint64_t kUnmapAfterVa = 0x00051000ULL;  // Intentionally UNMAPPED!
constexpr uint64_t kSlowDataVa   = 0x00064000ULL;
constexpr uint64_t kTargetDataVa = 0x00065000ULL;
constexpr uint64_t kSlow2DataVa  = 0x00066000ULL;
constexpr uint64_t kTgt2DataVa   = 0x00067000ULL;

// Page tables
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
// Sparse RAM & RV64I + Zba + Zicond + Custom-0 CHIMERA Assembler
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
  void Ld(uint32_t rd, uint32_t rs1, int32_t imm)    { W(I(imm, rs1, 3, rd, 0x03)); }
  void Lhu(uint32_t rd, uint32_t rs1, int32_t imm)   { W(I(imm, rs1, 5, rd, 0x03)); }
  void Sd(uint32_t rs2, uint32_t rs1, int32_t imm)   { W(S(imm, rs2, rs1, 3, 0x23)); }
  void Sh(uint32_t rs2, uint32_t rs1, int32_t imm)   { W(S(imm, rs2, rs1, 1, 0x23)); }
  void Beq(uint32_t rs1, uint32_t rs2, int32_t off)  { W(B(off, rs2, rs1, 0)); }
  void Bne(uint32_t rs1, uint32_t rs2, int32_t off)  { W(B(off, rs2, rs1, 1)); }
  void Jal(uint32_t rd, int32_t off)                 { W(J(off, rd)); }
  void Csrrw(uint32_t rd, uint32_t csr, uint32_t rs) { W(I(static_cast<int32_t>(csr), rs, 1, rd, 0x73)); }
  void Csrrs(uint32_t rd, uint32_t csr, uint32_t rs) { W(I(static_cast<int32_t>(csr), rs, 2, rd, 0x73)); }
  void Ecall()       { W(0x00000073u); }
  void Mret()        { W(0x30200073u); }
  void Wfi()         { W(0x10500073u); }
  void Fence()       { W(0x0FF0000Fu); }
  void CboFlush(uint32_t rs1) { W(I(0x002, rs1, 2, 0, 0x0F)); }
  void SfenceVma()   { W(0x12000073u); }
  void HfenceGvma()  { W(0x62000073u); }
  void Nop()         { Addi(0, 0, 0); }

  // Zba & Zicond & FP move
  void Sh2Add(uint32_t rd, uint32_t rs1, uint32_t rs2)   { W(R(0x10, rs2, rs1, 4, rd, 0x33)); }
  void CzeroEqz(uint32_t rd, uint32_t rs1, uint32_t rs2) { W(R(0x07, rs2, rs1, 5, rd, 0x33)); }
  void CzeroNez(uint32_t rd, uint32_t rs1, uint32_t rs2) { W(R(0x07, rs2, rs1, 7, rd, 0x33)); }
  void FmvDX(uint32_t fd, uint32_t rs1)                  { W(R(0x79, 0, rs1, 0, fd, 0x53)); }

  // W4 v3.1 Phase 4B custom-0 atomic x2 <-> e6 stack swap mode switches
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
// Generic R01 Chimera Pack Word Builders (mode_key = 0x41)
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
constexpr uint64_t PackLutDesc(uint64_t d0, uint64_t d1 = 0, uint64_t d2 = 0, uint64_t d3 = 0) {
  return (d0 & 0xFFFFULL) | ((d1 & 0xFFFFULL) << 16) |
         ((d2 & 0xFFFFULL) << 32) | ((d3 & 0xFFFFULL) << 48);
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
constexpr uint32_t Guest4(uint8_t op, uint8_t b1, uint8_t b2 = 0, uint8_t b3 = 0) {
  return static_cast<uint32_t>(op) | (static_cast<uint32_t>(b1) << 8) |
         (static_cast<uint32_t>(b2) << 16) | (static_cast<uint32_t>(b3) << 24);
}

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

// ============================================================================
// Full-Core Simulation Harness
// ============================================================================
struct ExtraTpl {
  uint8_t  tpl_id;
  uint64_t tpl_word;
  uint8_t  op_byte;
  uint8_t  insn_len;
  uint64_t lut_desc;
  bool     imm_valid = false;
  uint8_t  imm_slot  = 0;
  uint64_t lut_sw2   = 0;
};

struct SimOpts {
  bool     load_pack          = false;
  bool     linmem_guard       = false;
  bool     stack_rat          = false;
  bool     pack_ztso          = false;
  uint32_t omni_cfg           = 0x0u;
  uint64_t max_cycles         = 120000ULL;
  uint64_t slow_pa            = 0ULL;
  uint64_t slow_delay         = 32ULL;
  bool     slow_beat0_only    = false;
  // Optional live snoop injector triggered after slow_pa read begins
  bool     snoop_on_slow      = false;
  uint64_t snoop_delay_cyc    = 8ULL;
  uint64_t snoop_target_pa    = 0ULL;
  uint64_t snoop_new_val      = 0ULL;
  // Optional second slow/snoop pair (for same-run mixed-mode uop.ztso=1 -> uop.ztso=0!)
  uint64_t slow2_pa           = 0ULL;
  uint64_t slow2_delay        = 48ULL;
  bool     snoop_on_slow2     = false;
  uint64_t snoop2_delay_cyc   = 18ULL;
  uint64_t snoop2_target_pa   = 0ULL;
  uint64_t snoop2_new_val     = 0ULL;
  // Optional WCB snoop injector triggered after N cycles of active WCB writes
  bool     snoop_on_wcb       = false;
  uint64_t wcb_snoop_pa       = 0ULL;
  // Optional dmem write-order watch & backpressure stall (P0-3 WCB TSO ordering check!)
  uint64_t stall_dmem_on_pa   = 0ULL;
  uint64_t stall_dmem_cycles  = 0ULL;
  uint64_t watch_wr_lo        = 0ULL;
  uint64_t watch_wr_hi        = 0ULL;
  // Optional watch for forbidden bus access (66b I08 wrap guard!)
  uint64_t watch_forbid_pa    = 0ULL;
  std::vector<ExtraTpl> extra_tpls;
};

struct SimRes {
  bool     halted             = false;
  uint64_t cycles             = 0;
  uint64_t tohost             = 0;
  uint64_t trap_cnt           = 0;
  uint64_t ztso_replay_ctr    = 0;
  uint64_t br_rec_cnt         = 0;
  uint64_t dual_store_cyc     = 0;
  uint64_t watch_forbid_hits  = 0;
  uint32_t ren_free_init      = 0;
  uint32_t ren_free_final     = 0;
  uint32_t df_cf_free_final   = 0;
  uint32_t df_sp_free_final   = 0;
  uint32_t wcb_alloc_ctr      = 0;
  uint32_t wcb_alloc_pre_trap = 0;
  uint32_t wcb_hit_ctr        = 0;
  uint32_t wcb_snoop_flush    = 0;
  bool     snoop_fired        = false;
  bool     snoop2_fired       = false;
  std::vector<uint64_t> dmem_wr_order;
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

  const auto* rp = dut->rootp;
  SimRes res{};
  res.ren_free_init = rp->w4_chimera_mpu_top__DOT__u_core__DOT__u_rename__DOT__g_st__DOT__g_pipe1__DOT__u_pipe1__DOT__free_count_q;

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
    constexpr uint32_t kHash = 0x4B31C0DEu;
    PulseXcmd(1, 0);  // STAGE
    PulseCfg(3, 0, 0, (static_cast<uint64_t>(kHash) << 32) | kHash);
    PulseCfg(3, 0, 1, (0x01FF0000ULL << 32) | 0x43484D34ULL);
    PulseCfg(3, 0, 2, (32ULL << 48) | (16ULL << 32) | (4ULL << 16) | 0ULL);
    // sw3: bit3=v2_emit, bit2=linmem_guard_en, bit1=stack_rat_en, bit0=pack_req_ztso
    uint64_t sw3 = 0x8ULL |
                   (opts.linmem_guard ? 0x4ULL : 0ULL) |
                   (opts.stack_rat    ? 0x2ULL : 0ULL) |
                   (opts.pack_ztso    ? 0x1ULL : 0ULL);
    PulseCfg(3, 0, 3, sw3);
    PulseCfg(6, 0, 0, opts.omni_cfg);
    PulseCfg(5, 0, 0, PackLutCtrl(0, 0xFF, 0x41, 0xFF, true));
    PulseCfg(1, 0, 0, 8ULL);  // PVM HALT

    // tpl 1 (0x10, 4B): ADDI rd6, rs1_6, sext8
    PulseCfg(2, 1, 0, PackTplWord(14, 0, 0, true, false, true, false, false, false, false, false, 0));
    PulseCfg(4, 0x10, 0, PackLutSw0(4, 1));
    PulseCfg(4, 0x10, 1, PackLutDesc(PackBf16(8, 16, false, 0), PackBf16(24, 8, true, 1)));
    PulseCfg(4, 0x10, 2, 0);

    // tpl 2 (0x11, 4B): ADD rd6, rs1_6, rs2_6 (wr_aux6=1: writes BOTH CF and SPAZO!)
    PulseCfg(2, 2, 0, PackTplWord(14, 0, 0, true, false, false, true, false, false, false, false, 0));
    PulseCfg(4, 0x11, 0, PackLutSw0(4, 2));
    PulseCfg(4, 0x11, 1, PackLutDesc(PackBf16(8, 24, false, 0)));
    PulseCfg(4, 0x11, 2, 0);

    // tpl 3 (0x12, 4B): LD rd6, [rs1_6 + off8] (TPL_LINMEM_LOAD=10, pop=1, msz=3)
    PulseCfg(2, 3, 0, PackTplWord(10, 0, 1, true, false, false, false, false, false, false, false, 0, 3));
    PulseCfg(4, 0x12, 0, PackLutSw0(4, 3));
    PulseCfg(4, 0x12, 1, PackLutDesc(PackBf16(8, 16, false, 0), PackBf16(24, 8, false, 1)));
    PulseCfg(4, 0x12, 2, 0);

    // tpl 4 (0x13, 4B): SD rs2_6, [rs1_6 + off8] (TPL_LINMEM_STORE=11, pop=1, msz=3)
    // Guest4(0x13, off8, rs1_6, rs2_6)
    PulseCfg(2, 4, 0, PackTplWord(11, 0, 1, false, false, false, false, false, false, false, false, 0, 3));
    PulseCfg(4, 0x13, 0, PackLutSw0(4, 4));
    PulseCfg(4, 0x13, 1, PackLutDesc(PackBf16(8, 24, false, 0), PackBf16(8, 8, false, 1)));
    PulseCfg(4, 0x13, 2, 0);

    // tpl 5 (0x14, 4B): Stack-mode I08 guarded LD (TPL_LINMEM_LOAD=10, pop=1, push=1, msz=3, off=0)
    PulseCfg(2, 5, 0, PackTplWord(10, 0, 1, true, false, false, false, false, false, false, false, 0, 3));
    PulseCfg(4, 0x14, 0, PackLutSw0(4, 5));
    PulseCfg(4, 0x14, 1, 0);
    PulseCfg(4, 0x14, 2, 0);

    // tpl 6 (0x15, 4B): Stack-mode I08 guarded SD (TPL_LINMEM_STORE=11, pop=2, push=0, msz=3, off=0)
    PulseCfg(2, 6, 0, PackTplWord(11, 0, 2, false, false, false, false, false, false, false, false, 0, 3));
    PulseCfg(4, 0x15, 0, PackLutSw0(4, 6));
    PulseCfg(4, 0x15, 1, 0);
    PulseCfg(4, 0x15, 2, 0);

    // tpl 18 (0x18, 4B): Stack-mode PUSH_LOCAL (TPL_PUSH_LOCAL=1, push=1, f0=local_idx -> x8+idx)
    PulseCfg(2, 18, 0, PackTplWord(1, 0, 0, true, false, false, false, false, false, false, false, 0));
    PulseCfg(4, 0x18, 0, PackLutSw0(4, 18));
    PulseCfg(4, 0x18, 1, PackLutDesc(PackBf16(8, 8, false, 0)));
    PulseCfg(4, 0x18, 2, 0);

    // tpl 7 (0x16, 4B): SIB scaled-index LD rd6, [rs1_6 + (rs2_6 << 3) + 24]
    // TPL_LINMEM_LOAD=10, pop=1, use_imm=1, ext_alu=1, aux_ctrl=3 (scale=3), imm32=24
    PulseCfg(2, 7, 0, PackTplWord(10, 0, 1, true, false, true, false, false, true, false, false, 0, 3, false, 0, false, 24));
    PulseCfg(4, 0x16, 0, PackLutSw0(4, 7));
    PulseCfg(4, 0x16, 1, PackLutDesc(PackBf16(8, 24, false, 0)));
    PulseCfg(4, 0x16, 2, 0);

    // tpl 8 (0x20, 4B): SUB rd6, rs1_6, rs2_6 (wr_aux6=1: writes BOTH CF and SPAZO!)
    PulseCfg(2, 8, 0, PackTplWord(14, 0, 0, true, false, false, true, false, false, false, false, 1));
    PulseCfg(4, 0x20, 0, PackLutSw0(4, 8));
    PulseCfg(4, 0x20, 1, PackLutDesc(PackBf16(8, 24, false, 0)));
    PulseCfg(4, 0x20, 2, 0);

    // tpl 9 (0x21, 4B): INC (SPAZO-only ADD imm, op_v=50, ext_alu=1, wr_aux6=1, rd_aux6=0!)
    // Preserves CF while updating SPAZO!
    PulseCfg(2, 9, 0, PackTplWord(14, 0, 0, true, false, true, true, false, true, false, false, 50));
    PulseCfg(4, 0x21, 0, PackLutSw0(4, 9));
    PulseCfg(4, 0x21, 1, PackLutDesc(PackBf16(8, 16, false, 0), PackBf16(24, 8, true, 1)));
    PulseCfg(4, 0x21, 2, 0);

    // tpl 10 (0x22, 4B): ADC rd6, rs1_6, rs2_6 (ALU_ADD, rd_aux6=1, wr_aux6=1 -> reads CF only!)
    PulseCfg(2, 10, 0, PackTplWord(14, 0, 0, true, false, false, true, true, false, false, false, 0));
    PulseCfg(4, 0x22, 0, PackLutSw0(4, 10));
    PulseCfg(4, 0x22, 1, PackLutDesc(PackBf16(8, 24, false, 0)));
    PulseCfg(4, 0x22, 2, 0);

    // tpl 11 (0x23, 4B): CF-only STC/CLC (op_v=52, ext_alu=1, use_imm=1, wr_aux6=1, rd_aux6=0!)
    // imm = b1 (0=CLC, 1=STC); preserves SPAZO!
    PulseCfg(2, 11, 0, PackTplWord(14, 0, 0, false, false, true, true, false, true, false, false, 52));
    PulseCfg(4, 0x23, 0, PackLutSw0(4, 11));
    PulseCfg(4, 0x23, 1, PackLutDesc(PackBf16(8, 8, false, 1)));
    PulseCfg(4, 0x23, 2, 0);

    // tpl 12 (0x24, 4B): JNZ rel8 (TPL_BRANCH=13, rd_aux6=1, flag0=1(PC-rel), aux_ctrl=1(NE/JNZ) -> reads SPAZO only!)
    PulseCfg(2, 12, 0, PackTplWord(13, 0, 0, false, false, true, false, true, false, true, false, 0, 1));
    PulseCfg(4, 0x24, 0, PackLutSw0(4, 12));
    PulseCfg(4, 0x24, 1, PackLutDesc(PackBf16(8, 8, true, 1)));
    PulseCfg(4, 0x24, 2, 0);

    // tpl 13 (0x25, 4B): JZ rel8 (TPL_BRANCH=13, rd_aux6=1, flag0=1(PC-rel), aux_ctrl=0(EQ/JZ) -> reads SPAZO only!)
    PulseCfg(2, 13, 0, PackTplWord(13, 0, 0, false, false, true, false, true, false, true, false, 0, 0));
    PulseCfg(4, 0x25, 0, PackLutSw0(4, 13));
    PulseCfg(4, 0x25, 1, PackLutDesc(PackBf16(8, 8, true, 1)));
    PulseCfg(4, 0x25, 2, 0);

    // tpl 14 (0x26, 4B): ZEXT32 rd6, rs1_6 (op_v=46, ext_alu=1 -> ALU_ADD_UW zero-extends 32b!)
    PulseCfg(2, 14, 0, PackTplWord(14, 0, 0, true, false, false, false, false, true, false, false, 46));
    PulseCfg(4, 0x26, 0, PackLutSw0(4, 14));
    PulseCfg(4, 0x26, 1, PackLutDesc(PackBf16(8, 16, false, 0)));
    PulseCfg(4, 0x26, 2, 0);

    // tpl 15 (0x30, 4B): TAG_GUARD_EQ (`(rs1 & 7) == 3`, deopt_id=0x55 -> 4-cycle UEXIT on mismatch)
    PulseCfg(2, 15, 0, PackTplWord(6, 0, 0, false, false, true, false, false, true, false, false, 59, 7, false, 0, true, (3u << 16) | 0x0055u));
    PulseCfg(4, 0x30, 0, PackLutSw0(4, 15));
    PulseCfg(4, 0x30, 1, PackLutDesc(PackBf16(8, 16, false, 0)));
    PulseCfg(4, 0x30, 2, 0);

    // tpl 16 (0x92, 4B): SYS_OP_CALL_NATIVE (TPL_ALU=6, is_sys=1, native_op=7, rs1_6=b2 -> jump to rs1, swap x2<->e6!)
    // Guest4(0x92, 0, rs1_6, 0): field0[15:8]=rs1_6
    PulseCfg(2, 16, 0, PackTplWord(6, 0, 0, false, false, false, false, false, false, false, false, 7, 0, true));
    PulseCfg(4, 0x92, 0, PackLutSw0(4, 16));
    PulseCfg(4, 0x92, 1, PackLutDesc(PackBf16(8, 16, false, 0)));
    PulseCfg(4, 0x92, 2, 0);

    // tpl 17 (0xFF, 4B): UOP_SYSTEM ECALL (TPL_ALU=6, is_sys=1, native_op=0)
    PulseCfg(2, 17, 0, PackTplWord(6, 0, 0, false, false, false, false, false, false, false, false, 0, 0, true));
    PulseCfg(4, 0xFF, 0, PackLutSw0(4, 17));
    PulseCfg(4, 0xFF, 1, 0);
    PulseCfg(4, 0xFF, 2, 0);

    // Optional test-specific extra templates (SIB scale=0, LOOP_MASK LDP/STP, chained macros, etc.)
    for (const auto& et : opts.extra_tpls) {
      PulseCfg(2, et.tpl_id, 0, et.tpl_word);
      if (et.op_byte != 0u) {
        PulseCfg(4, et.op_byte, 0, PackLutSw0(et.insn_len, et.tpl_id, false, 0, et.imm_valid, et.imm_slot));
        PulseCfg(4, et.op_byte, 1, et.lut_desc);
        PulseCfg(4, et.op_byte, 2, et.lut_sw2);
      }
    }

    for (int i = 0; i < 8; ++i) RawTick();
    PulseXcmd(2, 0);  // VALIDATE
    PulseXcmd(3, 0);  // ACTIVATE
    for (int i = 0; i < 8; ++i) RawTick();
    PulseXcmd(4, 0);  // ENTER
    for (int i = 0; i < 4; ++i) RawTick();
  }

  struct ImBeat { uint64_t rdata; uint8_t id, ep, len; uint64_t rdy; };
  struct DmBeat { uint64_t rdata; uint64_t rdy; uint64_t pa; };
  std::deque<ImBeat> im_q;
  std::deque<DmBeat> dm_q;
  int drain = 0;
  uint64_t slow_seen_cyc = 0;
  bool slow_armed = false;
  uint64_t slow2_seen_cyc = 0;
  bool slow2_armed = false;
  uint64_t dmem_stall_until = 0;
  bool dmem_stall_armed = false;
  int wcb_snoop_armed_cyc = -1;
  int snoop_pulse = 0;
  uint64_t snoop_addr_latched = 0;

  for (uint64_t cyc = 0; cyc < opts.max_cycles; ++cyc) {
    dut->clk_i = 0;
    dut->imem_req_ready_i = (im_q.size() < 4u) ? 1 : 0;
    dut->dmem_req_ready_i = ((dm_q.size() < 4u) && (cyc >= dmem_stall_until)) ? 1 : 0;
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
    const bool br_rec_now = rp->w4_chimera_mpu_top__DOT__u_core__DOT__br_rec_fire_c != 0;
    const bool wcb_alloc_now = rp->w4_chimera_mpu_top__DOT__u_core__DOT__u_l1d_lsu_ctrl__DOT__g_core_wcb__DOT__u_core_wcb__DOT__enq_do_alloc_c != 0;
    const bool wcb_hit_now   = rp->w4_chimera_mpu_top__DOT__u_core__DOT__u_l1d_lsu_ctrl__DOT__g_core_wcb__DOT__u_core_wcb__DOT__enq_hit_open_c != 0;
    const bool wcb_snoop_now = rp->w4_chimera_mpu_top__DOT__u_core__DOT__wcb_ext_snoop_hit_c != 0;
    const bool dual_st_now =
        (rp->w4_chimera_mpu_top__DOT__u_core__DOT__disp_mem_valid != 0 &&
         rp->w4_chimera_mpu_top__DOT__u_core__DOT__disp_mem_is_store != 0) &&
        ((rp->w4_chimera_mpu_top__DOT__u_core__DOT__disp_mem2_valid != 0 &&
          rp->w4_chimera_mpu_top__DOT__u_core__DOT__disp_mem2_is_store != 0) ||
         (rp->w4_chimera_mpu_top__DOT__u_core__DOT__disp_mem3_valid != 0 &&
          rp->w4_chimera_mpu_top__DOT__u_core__DOT__disp_mem3_is_store != 0));

    dut->clk_i = 1;
    dut->eval();

    if (snoop_pulse > 0) --snoop_pulse;
    if (trap_now) ++res.trap_cnt;
    if (br_rec_now) ++res.br_rec_cnt;
    if (dual_st_now) ++res.dual_store_cyc;
    if (wcb_alloc_now) {
      ++res.wcb_alloc_ctr;
      if (res.trap_cnt == 0ULL) ++res.wcb_alloc_pre_trap;
    }
    if (wcb_hit_now) ++res.wcb_hit_ctr;
    if (wcb_snoop_now) ++res.wcb_snoop_flush;

    if (opts.snoop_on_slow && slow_armed && !res.snoop_fired &&
        (cyc >= slow_seen_cyc + opts.snoop_delay_cyc)) {
      ram->Write64(opts.snoop_target_pa, opts.snoop_new_val);
      snoop_addr_latched = opts.snoop_target_pa;
      snoop_pulse = 2;
      res.snoop_fired = true;
    }
    if (opts.snoop_on_slow2 && slow2_armed && !res.snoop2_fired &&
        (cyc >= slow2_seen_cyc + opts.snoop2_delay_cyc)) {
      ram->Write64(opts.snoop2_target_pa, opts.snoop2_new_val);
      snoop_addr_latched = opts.snoop2_target_pa;
      snoop_pulse = 2;
      res.snoop2_fired = true;
    }

    if (opts.snoop_on_wcb && !res.snoop_fired) {
      if (res.wcb_alloc_ctr > 0 && res.wcb_hit_ctr > 0) {
        if (wcb_snoop_armed_cyc < 0) wcb_snoop_armed_cyc = static_cast<int>(cyc) + 2;
        if (static_cast<int>(cyc) >= wcb_snoop_armed_cyc) {
          snoop_addr_latched = opts.wcb_snoop_pa;
          snoop_pulse = 2;
          res.snoop_fired = true;
        }
      }
    }

    if (im_rsp && !im_q.empty()) im_q.pop_front();
    if (dm_rsp && !dm_q.empty()) dm_q.pop_front();

    if (im_req) {
      const uint64_t rdata = (im_sz == 3) ? ram->Read64(im_a) : static_cast<uint64_t>(ram->Read32(im_a));
      im_q.push_back(ImBeat{rdata, im_id, im_ep, static_cast<uint8_t>((im_sz == 3) ? 8 : 4), cyc + 1});
    }
    if (dm_req) {
      if (opts.watch_forbid_pa != 0 && ((dm_a & ~0xFFFULL) == (opts.watch_forbid_pa & ~0xFFFULL))) {
        ++res.watch_forbid_hits;
      }
      uint64_t delay = 1;
      if (!dm_we && opts.slow_pa != 0 &&
          (opts.slow_beat0_only ? ((dm_a & ~7ULL) == (opts.slow_pa & ~7ULL))
                                : ((dm_a & ~63ULL) == (opts.slow_pa & ~63ULL)))) {
        delay = opts.slow_delay;
        if (!slow_armed) {
          slow_armed = true;
          slow_seen_cyc = cyc;
        }
      }
      if (!dm_we && opts.slow2_pa != 0 && ((dm_a & ~63ULL) == (opts.slow2_pa & ~63ULL))) {
        delay = opts.slow2_delay;
        if (!slow2_armed) {
          slow2_armed = true;
          slow2_seen_cyc = cyc;
        }
      }
      if (dm_we && opts.stall_dmem_on_pa != 0 && !dmem_stall_armed &&
          ((dm_a & ~63ULL) == (opts.stall_dmem_on_pa & ~63ULL))) {
        dmem_stall_armed = true;
        dmem_stall_until = cyc + opts.stall_dmem_cycles;
      }
      uint64_t rdata = 0;
      if (dm_we) {
        if (opts.watch_wr_hi > opts.watch_wr_lo && dm_a >= opts.watch_wr_lo && dm_a < opts.watch_wr_hi) {
          const uint64_t line_pa = dm_a & ~63ULL;
          if (res.dmem_wr_order.empty() || res.dmem_wr_order.back() != line_pa) {
            res.dmem_wr_order.push_back(line_pa);
          }
        }
        ram->Write64(dm_a, dm_w, dm_s);
      } else {
        rdata = ram->Read64(dm_a);
      }
      dm_q.push_back(DmBeat{rdata, cyc + delay, dm_a});
    }

    const uint64_t th = ram->Read64(kTohostPa);
    if (th != 0ULL) {
      if (drain == 0) {
        res.tohost = th;
        res.cycles = cyc;
      }
      if (++drain >= 40) {
        res.halted = true;
        break;
      }
    }
  }

  res.ztso_replay_ctr  = dut->ztso_replay_ctr_o;
  res.ren_free_final   = rp->w4_chimera_mpu_top__DOT__u_core__DOT__u_rename__DOT__g_st__DOT__g_pipe1__DOT__u_pipe1__DOT__free_count_q;
  res.df_cf_free_final = static_cast<uint32_t>(__builtin_popcountll(
      rp->w4_chimera_mpu_top__DOT__u_core__DOT__u_uvrf_aux_omni__DOT__g_dual_flags_rename__DOT__u_dual_flags_rename__DOT__cf_free_mask_q));
  res.df_sp_free_final = static_cast<uint32_t>(__builtin_popcountll(
      rp->w4_chimera_mpu_top__DOT__u_core__DOT__u_uvrf_aux_omni__DOT__g_dual_flags_rename__DOT__u_dual_flags_rename__DOT__spazo_free_mask_q));
  return res;
}

// Shared Sv48 + PMP + M-mode boot helper
void SetupSv48UserEnv(SparseRam* ram, bool map_unmap_page = false) {
  MapSv48(ram, true,  kResetPa,      kResetPa,      RV_V|RV_R|RV_W|RV_X|RV_A|RV_D);
  MapSv48(ram, true,  kTrapMPa,      kTrapMPa,      RV_V|RV_R|RV_W|RV_X|RV_A|RV_D);
  MapSv48(ram, true,  kResultPa,     kResultPa,     RV_V|RV_R|RV_W|RV_A|RV_D);
  MapSv48(ram, true,  kTohostPa,     kTohostPa,     RV_V|RV_R|RV_W|RV_A|RV_D);
  MapSv48(ram, true,  kDataPa,       kDataPa,       RV_V|RV_R|RV_W|RV_A|RV_D);
  MapSv48(ram, false, kGuestCodeVa,  kGuestCodePa,  RV_V|RV_R|RV_X|RV_U|RV_A|RV_D);
  MapSv48(ram, false, kNativeFnVa,   kNativeFnPa,   RV_V|RV_R|RV_X|RV_U|RV_A|RV_D);
  MapSv48(ram, false, kUexitHdlVa,   kUexitHdlPa,   RV_V|RV_R|RV_X|RV_U|RV_A|RV_D);
  MapSv48(ram, false, kGuestDataVa,  kGuestDataPa,  RV_V|RV_R|RV_W|RV_U|RV_A|RV_D);
  MapSv48(ram, false, kSlowDataVa,   kSlowDataPa,   RV_V|RV_R|RV_W|RV_U|RV_A|RV_D);
  MapSv48(ram, false, kTargetDataVa, kTargetDataPa, RV_V|RV_R|RV_W|RV_U|RV_A|RV_D);
  MapSv48(ram, false, kSlow2DataVa,  kSlow2DataPa,  RV_V|RV_R|RV_W|RV_U|RV_A|RV_D);
  MapSv48(ram, false, kTgt2DataVa,   kTgt2DataPa,   RV_V|RV_R|RV_W|RV_U|RV_A|RV_D);
  if (map_unmap_page) {
    MapSv48(ram, false, kUnmapAfterVa, kGuestDataPa + 0x1000ULL, RV_V|RV_R|RV_W|RV_U|RV_A|RV_D);
  }
}

void EmitPmpAndSv48Boot(RvAsm& a, uint64_t scfg_chimera_val, uint64_t entry_va,
                        uint64_t mpp_bits = 0ULL, bool custom_pmp = false, bool fp_off = false) {
  if (!custom_pmp) {
    // Open all physical memory in PMP0 (NAPOT)
    a.Li64(5, 0x3FFFFFFFFFFFFFULL);
    a.Csrrw(0, CSR_PMPADDR0, 5);
    a.Li32(5, 0x1Fu);  // A=NAPOT, R=1, W=1, X=1
    a.Csrrw(0, CSR_PMPCFG0, 5);
  }
  // Set MTVEC = kTrapMPa
  a.Li32(5, static_cast<uint32_t>(kTrapMPa));
  a.Csrrw(0, CSR_MTVEC, 5);
  // Enable Sv48
  a.Li64(5, (9ULL << 60) | (kPtL3 >> 12));
  a.Csrrw(0, CSR_SATP, 5);
  a.SfenceVma();
  // Configure SCFG_CHIMERA
  a.Li64(5, scfg_chimera_val);
  a.Csrrw(0, CSR_SCFG_CHIMERA, 5);
  // Set MEPC = entry_va, MSTATUS.MPP = mpp_bits (0=U, 1=S), FS=(Off or Dirty), VS=Dirty(3)
  a.Li64(5, entry_va);
  a.Csrrw(0, CSR_MEPC, 5);
  a.Li64(5, (mpp_bits << 11) | (fp_off ? 0ULL : (3ULL << 13)) | (3ULL << 9));
  a.Csrrw(0, CSR_MSTATUS, 5);
}

// Standard M-mode trap handler recording {mcause, mepc, mtval, x2, x10..x13} into kResultPa
void EmitTrapHandlerLogAndExit(SparseRam* ram, bool flush_guest_data = false, bool flush_xpg_pages = false) {
  RvAsm t(ram, kTrapMPa);
  t.Li32(28, static_cast<uint32_t>(kResultPa));
  t.Csrrs(29, CSR_MCAUSE, 0);
  t.Sd(29, 28, 0);
  t.Csrrs(29, CSR_MEPC, 0);
  t.Sd(29, 28, 8);
  t.Csrrs(29, CSR_MTVAL, 0);
  t.Sd(29, 28, 16);
  t.Sd(2,  28, 24);  // Save x2 at trap time
  t.Sd(10, 28, 32);  // Save x10 at trap time
  t.Sd(11, 28, 40);  // Save x11 at trap time
  t.Sd(12, 28, 48);  // Save x12 at trap time
  t.Sd(13, 28, 56);  // Save x13 at trap time
  if (flush_guest_data) {
    t.Fence();
    t.Li32(28, static_cast<uint32_t>(kGuestDataPa));
    t.Li32(29, 12u);
    const uint64_t fl = t.pc();
    t.CboFlush(28);
    t.Addi(28, 28, 64);
    t.Addi(29, 29, -1);
    t.Bne(29, 0, static_cast<int32_t>(fl - t.pc()));
  }
  if (flush_xpg_pages) {
    t.Fence();
    t.Li64(28, kGuestDataPa + 0xFC0ULL); t.CboFlush(28);
    t.Li64(28, kGuestDataPa + 0x1000ULL); t.CboFlush(28);
    t.Li64(28, kNonContigPa); t.CboFlush(28);
    t.Fence();
  }
  t.EmitFlushAndExit(kResultPa, 4, 1);
}

// ============================================================================
// TEST 1: UOP_CALL_NATIVE / CHIMERA.RET 1-Cycle Atomic x2<->e6 Stack Swap
//         + 1,000 Speculative Mispredicted Swaps + V=1 / Privilege Isolation
// ============================================================================
void RunTest1CallNativeAndSwap() {
  std::printf("[TEST 1] UOP_CALL_NATIVE / CHIMERA.RET 1-Cycle x2<->e6 Swap + 1,000 Mispredicts + Priv/V=1 Isolation\n");

  // --- T1a: Live U->U Guest SYS_OP_CALL_NATIVE -> Native RV64 -> CHIMERA.RET (0 kernel traps!) ---
  {
    SparseRam ram;
    SetupSv48UserEnv(&ram);
    EmitTrapHandlerLogAndExit(&ram, /*flush_guest_data=*/true);

    // Boot in M-mode, set x2 = native SP (kGuestDataVa + 0x800), x10 = kNativeFnVa,
    // x15 = kGuestDataVa (guest output buffer), x16 = kGuestDataVa + 0xC00 (guest SP),
    // enter U-mode in guest mode_key = 0x41 (`SCFG_CHIMERA = (0x41 << 3) | 0x3 | (1 << 13)`)
    RvAsm b(&ram, kResetPa);
    EmitPmpAndSv48Boot(b, (0x41ULL << 3) | 0x3ULL | (1ULL << 13), kGuestCodeVa, 0ULL);
    b.Li64(2,  kGuestDataVa + 0x800ULL);  // Native SP in x2
    b.Li64(10, kNativeFnVa);              // Native target PC
    b.Li64(15, kGuestDataVa);             // Shared user data page
    b.Li64(16, kGuestDataVa + 0xC00ULL);  // Guest SP value to place in e6
    b.Mret();

    // Guest code @ kGuestCodeVa (mode_key = 0x41, 48-RAT: e6 = reg 38 = 0x26):
    //   +0x00: ADDI e6(38), x16(16), 0       -> e6 = 0x50C00 (guest SP!)
    //   +0x04: SYS_OP_CALL_NATIVE rs1=x10    -> swaps x2<->e6, mode_key->0, jumps to kNativeFnVa!
    //   +0x08: SD e6(38), [x15 + 0x40]       -> back in guest! store restored e6
    //   +0x0C: SD x2(2),  [x15 + 0x48]       -> store restored x2
    //   +0x10: ADDI x11, e6(38), 0           -> copy e6 -> x11 for ECALL verification
    //   +0x14: ECALL                         -> finish cleanly (1st and only kernel trap!)
    ram.Write32(kGuestCodePa + 0x00, Guest4(0x10, 38, 16, 0));
    ram.Write32(kGuestCodePa + 0x04, Guest4(0x92, 0,  10, 0));
    ram.Write32(kGuestCodePa + 0x08, Guest4(0x13, 0x40, 15, 38));
    ram.Write32(kGuestCodePa + 0x0C, Guest4(0x13, 0x48, 15, 2));
    ram.Write32(kGuestCodePa + 0x10, Guest4(0x10, 11, 38, 0));
    ram.Write32(kGuestCodePa + 0x14, Guest4(0xFF, 0,  0,  0));

    // Native RV64 function @ kNativeFnVa (runs in U-mode, mode_key = 0):
    //   After 1-cycle swap: x2 MUST be 0x50C00 (guest's e6)!
    //   Record x2, CSR_UCHIMERA_SAVED_MODE, CSR_UCHIMERA_RET_PC to [x15 + 0x00..0x18],
    //   also push/pop on x2 (modifies x2 by -16, writes 0xDEAD1234, restores +16),
    //   then execute CHIMERA.RET to return to kGuestCodeVa + 0x08 with x2<->e6 swapped back!
    RvAsm fn(&ram, kNativeFnPa);
    fn.Sd(2, 15, 0);                            // [0x00] = native-observed x2 (== 0x50C00)
    fn.Csrrs(6, CSR_UCHIMERA_SAVED_MODE, 0);
    fn.Sd(6, 15, 8);                            // [0x08] = saved mode_key (== 0x41)
    fn.Csrrs(7, CSR_UCHIMERA_RET_PC, 0);
    fn.Sd(7, 15, 16);                           // [0x10] = saved return PC (== kGuestCodeVa + 8)
    fn.Addi(2, 2, -16);
    fn.Li64(8, 0x1122334455667788ULL);
    fn.Sd(8, 2, 0);                             // Push onto swapped stack!
    fn.Ld(9, 2, 0);
    fn.Sd(9, 15, 24);                           // [0x18] = stack roundtrip
    fn.Addi(2, 2, 16);                          // Restore stack pointer
    fn.Li32(12, 0xABCDu);                       // Return value in x12
    fn.ChimeraRet(0);                           // Atomic 1-cycle x2<->e6 swap back & resume guest!

    SimOpts opts;
    opts.load_pack = true;
    opts.omni_cfg  = 0x0u;
    const SimRes r = RunCoreSim(&ram, opts);
    Check(r.halted, "T1a: halted cleanly");
    CheckEq(r.trap_cnt, 1ULL, "T1a: EXACTLY 1 kernel trap (final ECALL only; 0 traps for CALL_NATIVE/RET!)");
    CheckEq(ram.Read64(kResultPa + 0), 8ULL, "T1a: final trap cause == U-mode ECALL(8)");
    CheckEq(ram.Read64(kResultPa + 8), kGuestCodeVa + 0x14ULL, "T1a: final ECALL PC == guest+0x14");
    CheckEq(ram.Read64(kGuestDataPa + 0x00), kGuestDataVa + 0xC00ULL, "T1a: native saw swapped x2 == guest e6");
    CheckEq(ram.Read64(kGuestDataPa + 0x08), 0x41ULL, "T1a: CSR_UCHIMERA_SAVED_MODE == 0x41");
    CheckEq(ram.Read64(kGuestDataPa + 0x10), kGuestCodeVa + 0x08ULL, "T1a: CSR_UCHIMERA_RET_PC == guest+0x08");
    CheckEq(ram.Read64(kGuestDataPa + 0x18), 0x1122334455667788ULL, "T1a: swapped stack push/pop exact");
    CheckEq(ram.Read64(kResultPa + 24), kGuestDataVa + 0x800ULL, "T1a: post-RET x2 == original native SP");
    CheckEq(ram.Read64(kResultPa + 40), kGuestDataVa + 0xC00ULL, "T1a: post-RET e6 == original guest SP");
    CheckEq(ram.Read64(kResultPa + 48), 0xABCDULL, "T1a: native return value x12 preserved across RET");
    CheckEq(r.ren_free_final, r.ren_free_init, "T1a: 0 physical PRF tags leaked across CALL_NATIVE/RET");
  }

  // --- T1b: 1,000 Back-to-Back Speculative Mispredicted CHIMERA.CALL_NATIVE Swaps ---
  {
    SparseRam ram;
    SetupSv48UserEnv(&ram);
    EmitTrapHandlerLogAndExit(&ram);

    RvAsm b(&ram, kResetPa);
    EmitPmpAndSv48Boot(b, 0x0ULL, kNativeFnVa, 0ULL);
    b.Li64(2,  0x0000000000050800ULL);  // Sentinel native SP in x2
    b.Li64(10, kUexitHdlVa);            // Dummy target (never architecturally reached!)
    b.Li32(11, 1000u);                  // 1,000 iterations!
    b.Li32(12, 0xACE1u);                // 16-bit LFSR seed for unpredictable branch outcomes
    b.Li32(13, 0u);                     // Checksum of x2 across iterations
    b.Mret();

    // U-mode loop @ kNativeFnVa:
    //   Compute LFSR bit -> branch to skip over speculative CHIMERA.CALL_NATIVE + addi x2,x2,1
    //   Whenever branch is predicted NOT-TAKEN but resolves TAKEN, core speculatively
    //   renames CHIMERA.CALL_NATIVE (swapping x2<->e6) and squashes via O(1) br checkpoint!
    //   Also alternates with a taken/not-taken dummy branch so predictor oscillates and
    //   generates hundreds of real speculative CALL_NATIVE squashes!
    RvAsm u(&ram, kNativeFnPa);
    const uint64_t loop_pa = u.pc();
    // LFSR step: bit = ((s >> 0) ^ (s >> 2) ^ (s >> 3) ^ (s >> 5)) & 1
    u.Srli(14, 12, 2);
    u.Xor(14, 14, 12);
    u.Srli(15, 12, 3);
    u.Xor(14, 14, 15);
    u.Srli(15, 12, 5);
    u.Xor(14, 14, 15);
    u.Andi(14, 14, 1);
    u.Srli(12, 12, 1);
    u.Slli(15, 14, 15);
    u.Or(12, 12, 15);
    // Unpredictable branch #1 (trains BPU on random bits -> frequent mispredicts!)
    const uint64_t b1_pa = u.pc();
    u.Beq(14, 0, 0);  // patched to +8
    u.Addi(13, 13, 1);
    u.Patch(b1_pa, RvAsm::B(static_cast<int32_t>(u.pc() - b1_pa), 0, 14, 0));
    // Dependent always-taken branch over speculative CHIMERA.CALL_NATIVE (rs1=x10):
    // Compute x16 = (x14 ^ x14) + 1 = 1 (depends on LFSR so branch resolves late while
    // speculative fetch/rename races through CHIMERA.CALL_NATIVE + ADDI x2,x2,7!)
    u.Xor(16, 14, 14);
    u.Addi(16, 16, 1);
    const uint64_t b2_pa = u.pc();
    u.Bne(16, 0, 0);                    // Always taken, patched to skip swap shadow!
    u.ChimeraCallNative(10);            // Speculative 1-cycle x2<->e6 swap!
    u.Addi(2, 2, 7);                    // Speculative mutation of swapped x2!
    u.ChimeraRet(0);                    // Speculative swap back!
    u.Patch(b2_pa, RvAsm::B(static_cast<int32_t>(u.pc() - b2_pa), 0, 16, 1));
    // Verify x2 still == 0x50800 by folding x2 into x13
    u.Xor(13, 13, 2);
    u.Addi(11, 11, -1);
    u.Bne(11, 0, static_cast<int32_t>(loop_pa - u.pc()));
    u.Fence();
    u.Ecall();

    SimOpts opts;
    opts.max_cycles = 250000ULL;
    const SimRes r = RunCoreSim(&ram, opts);
    Check(r.halted, "T1b: 1,000-iteration speculative CALL_NATIVE stress halted");
    CheckEq(r.trap_cnt, 1ULL, "T1b: 0 spurious traps during 1,000 speculative swaps");
    Check(r.br_rec_cnt >= 100ULL, "T1b: real O(1) branch mispredict recoveries exercised (>=100)");
    CheckEq(ram.Read64(kResultPa + 24), 0x0000000000050800ULL, "T1b: x2 bit-exact after 1,000 speculative swaps");
    CheckEq(r.ren_free_final, r.ren_free_init, "T1b: EXACT ZERO physical PRF tags leaked after 1,000 speculative swaps!");
    std::printf("  [T1b] br_rec_cnt=%llu ren_free=%u->%u (0 leaked tags!)\n",
                static_cast<unsigned long long>(r.br_rec_cnt), r.ren_free_init, r.ren_free_final);
  }

  // --- T1c: Privilege & Virtualization Isolation Negative Controls (M, S, VU, VS) ---
  auto RunPrivNeg = [&](const char* label, bool virt, uint64_t mpp, bool is_ret, uint64_t exp_cause) {
    SparseRam ram;
    SetupSv48UserEnv(&ram);
    if (virt) {
      MapGStageSv48x4(&ram, kNativeFnPa, kNativeFnPa, RV_V|RV_R|RV_W|RV_X|RV_U|RV_A|RV_D);
      MapGStageSv48x4(&ram, kGuestDataPa, kGuestDataPa, RV_V|RV_R|RV_W|RV_U|RV_A|RV_D);
    }
    EmitTrapHandlerLogAndExit(&ram);

    RvAsm b(&ram, kResetPa);
    b.Li64(5, 0x3FFFFFFFFFFFFFULL);
    b.Csrrw(0, CSR_PMPADDR0, 5);
    b.Li32(5, 0x1Fu);
    b.Csrrw(0, CSR_PMPCFG0, 5);
    b.Li32(5, static_cast<uint32_t>(kTrapMPa));
    b.Csrrw(0, CSR_MTVEC, 5);
    if (virt) {
      b.Li64(5, (9ULL << 60) | (kGPtL3 >> 12));
      b.Csrrw(0, CSR_HGATP, 5);
      b.HfenceGvma();
    }
    b.Li64(2, 0x00000000CAFE0002ULL);  // Sentinel x2
    b.Li64(10, kUexitHdlVa);
    if (mpp == 3ULL && !virt) {
      // Execute directly in M-mode!
      if (is_ret) b.ChimeraRet(0);
      else        b.ChimeraCallNative(10);
      b.Ecall();
    } else {
      b.Li64(5, kNativeFnPa);
      b.Csrrw(0, CSR_MEPC, 5);
      // MSTATUS: MPV = bit 39 (if virt), MPP = [12:11]
      b.Li64(5, (virt ? (1ULL << 39) : 0ULL) | (mpp << 11));
      b.Csrrw(0, CSR_MSTATUS, 5);
      b.Mret();
      RvAsm fn(&ram, kNativeFnPa);
      if (is_ret) fn.ChimeraRet(0);
      else        fn.ChimeraCallNative(10);
      fn.Ecall();
    }

    SimOpts opts;
    const SimRes r = RunCoreSim(&ram, opts);
    Check(r.halted, std::string("T1c(") + label + "): halted");
    CheckEq(ram.Read64(kResultPa + 0), exp_cause, std::string("T1c(") + label + "): exact trap cause");
    CheckEq(ram.Read64(kResultPa + 24), 0x00000000CAFE0002ULL, std::string("T1c(") + label + "): x2 NOT swapped on trap");
  };
  RunPrivNeg("M-mode CALL_NATIVE", false, 3ULL, false, 2ULL);
  RunPrivNeg("S-mode CHIMERA.RET", false, 1ULL, true,  2ULL);
  RunPrivNeg("VU-mode CALL_NATIVE", true, 0ULL, false, 22ULL);
  RunPrivNeg("VS-mode CHIMERA.RET", true, 1ULL, true,  22ULL);
}

// ============================================================================
// TEST 2: Dual Physical Flag Renaming (CF + SPAZO) & 0-Bubble IQ Wakeup
// ============================================================================
void RunTest2DualFlags() {
  std::printf("[TEST 2] Dual Physical Flag Renaming (CF(1b) + SPAZO(5b)) Partial Writes & 0-Bubble Wakeup\n");
  SparseRam ram;
  SetupSv48UserEnv(&ram);
  EmitTrapHandlerLogAndExit(&ram);

  RvAsm b(&ram, kResetPa);
  EmitPmpAndSv48Boot(b, (0x41ULL << 3) | 0x3ULL, kGuestCodeVa, 0ULL);
  b.Li64(5,  0xFFFFFFFFFFFFFFFFULL);  // -1
  b.Li64(6,  1ULL);
  b.Li64(7,  10ULL);
  b.Li64(8,  20ULL);
  b.Li64(9,  5ULL);
  b.Li64(14, 100ULL);
  b.Li64(15, 200ULL);
  b.Li64(16, kGuestDataVa);
  b.Mret();

  // Guest program @ kGuestCodeVa (4B instructions):
  //   0x00: ADD  x1, x5, x6        -> 0xFFFF..FF + 1 = 0, sets CF=1, ZF=1 (SPAZO)
  //   0x04: INC  x1, x1, +1        -> op 0x21 (SPAZO-only!), x1=1 -> ZF=0, MUST preserve CF=1!
  //   0x08: ADC  x10, x7, x8       -> 10 + 20 + CF(1) = 31 (tests CF preserved across INC!)
  //   0x0C: INC  x1, x1, +1        -> x1=2 (ZF=0)
  //   0x10: JNZ  +8                -> reads SPAZO (ZF=0 -> TAKEN -> skips 0x14 to 0x18!)
  //   0x14: ADDI x10, x0, 0x77     -> MUST BE SKIPPED!
  //   0x18: SUB  x3, x9, x9        -> 5 - 5 = 0, sets ZF=1 (SPAZO), CF=0
  //   0x1C: STC  (imm=1)           -> op 0x23 (CF-only!), sets CF=1, MUST preserve ZF=1!
  //   0x20: JZ   +8                -> reads SPAZO (ZF=1 preserved -> TAKEN -> skips 0x24 to 0x28!)
  //   0x24: ADDI x14, x0, 0x66     -> MUST BE SKIPPED!
  //   0x28: ADC  x11, x14, x15     -> 100 + 200 + CF(1) = 301!
  //   0x2C: CLC  (imm=0)           -> op 0x23 (CF-only!), sets CF=0, preserves SPAZO!
  //   0x30: ADC  x12, x14, x15     -> 100 + 200 + CF(0) = 300!
  //   64-iteration back-to-back flag chain:
  //   0x34: ADDI x17, x0, 64       -> loop counter
  //   0x38: ADDI x13, x0, 0        -> accumulator
  //   0x3C: ADD  x1, x5, x6        -> CF=1, ZF=1
  //   0x40: INC  x17, x17, -1      -> SPAZO-only decrement (preserves CF=1!)
  //   0x44: ADC  x13, x13, x6      -> x13 += 1 + CF(1) = +2 per iter (64*2 = 128!)
  //   0x48: INC  x17, x17, 0       -> SPAZO-only refresh ZF from x17
  //   0x4C: JNZ  -16               -> back to 0x3C while x17 != 0!
  //   0x50: ECALL
  uint64_t g = kGuestCodePa;
  auto G = [&](uint32_t w) { ram.Write32(g, w); g += 4; };
  G(Guest4(0x11, 1,  5,  6));            // 0x00: ADD x1, x5, x6 (CF=1, ZF=1)
  G(Guest4(0x21, 1,  1,  1));            // 0x04: INC x1, x1, +1 (SPAZO-only, CF stays 1!)
  G(Guest4(0x22, 10, 7,  8));            // 0x08: ADC x10, x7, x8 -> 31
  G(Guest4(0x21, 1,  1,  1));            // 0x0C: INC x1, x1, +1 (ZF=0)
  G(Guest4(0x24, 8,  0,  0));            // 0x10: JNZ +8 -> 0x18
  G(Guest4(0x10, 10, 0,  0x77));         // 0x14: poison (skipped!)
  G(Guest4(0x20, 3,  9,  9));            // 0x18: SUB x3, x9, x9 (ZF=1, CF=0)
  G(Guest4(0x23, 1,  0,  0));            // 0x1C: STC (CF=1, SPAZO ZF=1 preserved!)
  G(Guest4(0x25, 8,  0,  0));            // 0x20: JZ +8 -> 0x28
  G(Guest4(0x10, 14, 0,  0x66));         // 0x24: poison (skipped!)
  G(Guest4(0x22, 11, 14, 15));           // 0x28: ADC x11, x14, x15 -> 301
  G(Guest4(0x23, 0,  0,  0));            // 0x2C: CLC (CF=0)
  G(Guest4(0x22, 12, 14, 15));           // 0x30: ADC x12, x14, x15 -> 300
  G(Guest4(0x10, 17, 0,  64));           // 0x34: x17 = 64
  G(Guest4(0x10, 13, 0,  0));            // 0x38: x13 = 0
  G(Guest4(0x11, 1,  5,  6));            // 0x3C: ADD x1, x5, x6 (CF=1)
  G(Guest4(0x21, 17, 17, 0xFF));         // 0x40: INC x17, x17, -1 (SPAZO-only, CF stays 1!)
  G(Guest4(0x22, 13, 13, 6));            // 0x44: ADC x13, x13, 1 -> +2
  G(Guest4(0x21, 17, 17, 0));            // 0x48: INC x17, x17, 0 (sets ZF from x17)
  G(Guest4(0x24, static_cast<uint8_t>(-16), 0, 0)); // 0x4C: JNZ -16 -> 0x3C
  G(Guest4(0xFF, 0,  0,  0));            // 0x50: ECALL

  SimOpts opts;
  opts.load_pack = true;
  opts.omni_cfg  = 0x0u;
  const SimRes r = RunCoreSim(&ram, opts);
  Check(r.halted, "T2: halted cleanly");
  CheckEq(ram.Read64(kResultPa + 0),  8ULL,   "T2: clean ECALL exit");
  CheckEq(ram.Read64(kResultPa + 32), 31ULL,  "T2: ADC after SPAZO-only INC saw preserved CF=1 (10+20+1=31) & JNZ skipped poison");
  CheckEq(ram.Read64(kResultPa + 40), 301ULL, "T2: JZ after CF-only STC saw preserved ZF=1 & ADC saw CF=1 (100+200+1=301)");
  CheckEq(ram.Read64(kResultPa + 48), 300ULL, "T2: ADC after CF-only CLC saw CF=0 (100+200+0=300)");
  CheckEq(ram.Read64(kResultPa + 56), 128ULL, "T2: 64-iter ADD->INC->ADC->JNZ chain == 128");
  CheckEq(r.df_cf_free_final, 63ULL, "T2: CF dual-flag freelist exact conservation (63/64 free, 0 leaked)");
  CheckEq(r.df_sp_free_final, 63ULL, "T2: SPAZO dual-flag freelist exact conservation (63/64 free, 0 leaked)");
}

// ============================================================================
// TEST 3: Enhanced ALU (`zext32`, `Zicond`, `TAG_GUARD_EQ`) & 4:2 CSA AGU + 66b I08
// ============================================================================
void RunTest3AluAndCsaAgu() {
  std::printf("[TEST 3] Enhanced ALU (zext32, Zicond, TAG_GUARD_EQ) & 4:2 CSA AGU + 66b I08 Wrap Guard\n");

  // --- T3a: Native Zicond + sh2add+ld + Guest zext32 + Guest SIB (rs1 + rs2<<3 + 24) + TAG_GUARD_EQ ---
  {
    SparseRam ram;
    SetupSv48UserEnv(&ram);
    EmitTrapHandlerLogAndExit(&ram, /*flush_guest_data=*/true);

    // Seed memory for native sh2add+ld (8B aligned: +0x100 + 6*4 + 16 = +0x128) and guest SIB load
    ram.Write64(kGuestDataPa + 0x100ULL + (6ULL << 2) + 16ULL, 0xAABBCCDDEEFF0011ULL);
    ram.Write64(kGuestDataPa + 0x200ULL + (7ULL << 3) + 24ULL, 0x9988776655443322ULL);

    // Native M-mode boot tests Zicond + sh2add+ld, then enters guest for zext32 + SIB + TAG_GUARD_EQ!
    RvAsm b(&ram, kResetPa);
    EmitPmpAndSv48Boot(b, (0x41ULL << 3) | 0x3ULL, kGuestCodeVa, 0ULL);
    // Test Zicond in M-mode & save to kGuestDataPa + 0x00/0x08
    b.Li64(20, 0x123456789ABCDEF0ULL);
    b.Li32(21, 0u);
    b.Li32(22, 1u);
    b.CzeroEqz(23, 20, 21);  // rs2==0 -> 0
    b.CzeroEqz(24, 20, 22);  // rs2!=0 -> rs1
    b.CzeroNez(25, 20, 21);  // rs2==0 -> rs1
    b.CzeroNez(26, 20, 22);  // rs2!=0 -> 0
    b.Li32(27, static_cast<uint32_t>(kGuestDataPa));
    b.Sd(23, 27, 0x00);
    b.Sd(24, 27, 0x08);
    b.Sd(25, 27, 0x10);
    b.Sd(26, 27, 0x18);
    // Test native sh2add + ld fused 4:2 CSA AGU: base=kGuestDataPa+0x100, idx=6, disp=16
    b.Li32(20, static_cast<uint32_t>(kGuestDataPa + 0x100ULL));
    b.Li32(21, 6u);
    b.Sh2Add(22, 21, 20);
    b.Ld(23, 22, 16);
    b.Sd(23, 27, 0x20);
    // Configure UEXIT handler for TAG_GUARD_EQ mismatch
    b.Li64(5, kUexitHdlVa);
    b.Csrrw(0, CSR_UCHIMERA_HANDLER, 5);
    // Prepare guest regs:
    //   x5 = 0xFFFF_FFFF_8000_1234 (for zext32)
    //   x6 = kGuestDataVa + 0x200 (SIB base in rs2), x7 = 7 (SIB index in rs1, scale=3, disp=24)
    //   x8 = 0x1233 (TAG_GUARD_EQ pass: (0x1233 & 7) == 3)
    //   x9 = 0x1234 (TAG_GUARD_EQ fail: (0x1234 & 7) == 4 -> 4-cycle UEXIT!)
    //   x15 = kGuestDataVa
    b.Li64(5, 0xFFFFFFFF80001234ULL);
    b.Li64(6, kGuestDataVa + 0x200ULL);
    b.Li64(7, 7ULL);
    b.Li64(8, 0x1233ULL);
    b.Li64(9, 0x1234ULL);
    b.Li64(15, kGuestDataVa);
    b.Mret();

    // Guest code @ kGuestCodeVa:
    //   +0x00: ZEXT32 x10, x5               -> 0x0000_0000_8000_1234
    //   +0x04: SIB LD x11, [x6 + x7<<3 + 24]-> 0x9988_7766_5544_3322 (rs1=idx=x7, rs2=base=x6!)
    //   +0x08: TAG_GUARD_EQ x8              -> PASS (continues!)
    //   +0x0C: ADDI x12, x0, 0x42           -> executes because guard passed!
    //   +0x10: TAG_GUARD_EQ x9              -> FAIL -> 4-cycle CHIMERA.UEXIT to kUexitHdlVa!
    //   +0x14: ADDI x12, x0, 0x77           -> MUST NOT EXECUTE (squashed by UEXIT!)
    ram.Write32(kGuestCodePa + 0x00, Guest4(0x26, 10, 5, 0));
    ram.Write32(kGuestCodePa + 0x04, Guest4(0x16, 11, 7, 6));
    ram.Write32(kGuestCodePa + 0x08, Guest4(0x30, 0,  8, 0));
    ram.Write32(kGuestCodePa + 0x0C, Guest4(0x10, 12, 0, 0x42));
    ram.Write32(kGuestCodePa + 0x10, Guest4(0x30, 0,  9, 0));
    ram.Write32(kGuestCodePa + 0x14, Guest4(0x10, 12, 0, 0x77));

    // Native UEXIT handler @ kUexitHdlVa (runs in U-mode, 0 kernel traps!)
    RvAsm uh(&ram, kUexitHdlPa);
    uh.Csrrs(13, CSR_UCHIMERA_EXIT_PC, 0);
    uh.Sd(13, 15, 0x30);
    uh.Csrrs(14, CSR_UCHIMERA_EXIT_INFO, 0);
    uh.Sd(14, 15, 0x38);
    uh.Ecall();

    SimOpts opts;
    opts.load_pack = true;
    opts.omni_cfg  = 0x0u;
    const SimRes r = RunCoreSim(&ram, opts);
    Check(r.halted, "T3a: halted cleanly");
    CheckEq(r.trap_cnt, 1ULL, "T3a: EXACTLY 1 kernel trap (TAG_GUARD_EQ fired UEXIT with 0 kernel traps!)");
    CheckEq(ram.Read64(kGuestDataPa + 0x00), 0ULL, "T3a: czero.eqz(val, 0) == 0");
    CheckEq(ram.Read64(kGuestDataPa + 0x08), 0x123456789ABCDEF0ULL, "T3a: czero.eqz(val, 1) == val");
    CheckEq(ram.Read64(kGuestDataPa + 0x10), 0x123456789ABCDEF0ULL, "T3a: czero.nez(val, 0) == val");
    CheckEq(ram.Read64(kGuestDataPa + 0x18), 0ULL, "T3a: czero.nez(val, 1) == 0");
    CheckEq(ram.Read64(kGuestDataPa + 0x20), 0xAABBCCDDEEFF0011ULL, "T3a: native sh2add+ld 4:2 CSA AGU exact");
    CheckEq(ram.Read64(kResultPa + 32), 0x0000000080001234ULL, "T3a: guest zext32 zero-extended (not sign-extended!)");
    CheckEq(ram.Read64(kResultPa + 40), 0x9988776655443322ULL, "T3a: guest 1-cycle SIB CSA AGU (rs1+rs2<<3+24) exact");
    CheckEq(ram.Read64(kResultPa + 48), 0x42ULL, "T3a: passing TAG_GUARD_EQ executed x12=0x42 & failing guard squashed poison");
    CheckEq(ram.Read64(kGuestDataPa + 0x30), kGuestCodeVa + 0x10ULL, "T3a: UEXIT exit_pc == failing TAG_GUARD_EQ PC");
    CheckEq((ram.Read64(kGuestDataPa + 0x38) >> 32) & 0xFFFFULL, 0x0055ULL, "T3a: UEXIT exit_info[47:32] carries exact deopt_id=0x55");
    CheckEq(ram.Read64(kGuestDataPa + 0x38) & 0xFFFFFFULL, 0x114101ULL, "T3a: UEXIT exit_info[23:0] carries exact reason=0x11 mode=0x41 valid=1");
  }

  // --- T3b: 66-bit I08 Wrap-Around Attack (0xFFFF_FFFF_FFFF_FFF8 + 8 -> traps cleanly!) ---
  auto RunI08Wrap = [&](bool is_store) {
    SparseRam ram;
    SetupSv48UserEnv(&ram);
    EmitTrapHandlerLogAndExit(&ram);
    ram.Write64(kGuestDataPa + 0, 0x5A5A5A5A5A5A5A5AULL);  // Canary at linmem_base+0!

    RvAsm b(&ram, kResetPa);
    EmitPmpAndSv48Boot(b, (0x41ULL << 3) | 0x3ULL, kGuestCodeVa, 0ULL);
    b.Li64(5, kGuestDataVa);
    b.Csrrw(0, CSR_SLINMEM_BASE, 5);
    b.Li64(5, 0x1000ULL);
    b.Csrrw(0, CSR_SLINMEM_LIMIT, 5);
    // Stack-mode locals: local 0 = x8 = 0xFFFF_FFFF_FFFF_FFF8 (8-byte access wraps 64b to 0 < 0x1000!)
    //                    local 1 = x9 = 0xBADBADBADBADBAD0 (poison store payload)
    b.Li64(8, 0xFFFFFFFFFFFFFFF8ULL);
    b.Li64(9, 0xBADBADBADBADBAD0ULL);
    b.Mret();

    if (!is_store) {
      // Guest stack code: PUSH_LOCAL 0 (x8 = 0xFFFF..FFF8) -> I08 guarded 8B LD (off=0, bytes=8)
      ram.Write32(kGuestCodePa + 0x00, Guest4(0x18, 0, 0, 0));
      ram.Write32(kGuestCodePa + 0x04, Guest4(0x14, 0, 0, 0));
      ram.Write32(kGuestCodePa + 0x08, Guest4(0xFF, 0, 0, 0));
    } else {
      // Guest stack code: PUSH_LOCAL 0 (addr) -> PUSH_LOCAL 1 (val) -> I08 guarded 8B SD (off=0, bytes=8)
      ram.Write32(kGuestCodePa + 0x00, Guest4(0x18, 0, 0, 0));
      ram.Write32(kGuestCodePa + 0x04, Guest4(0x18, 1, 0, 0));
      ram.Write32(kGuestCodePa + 0x08, Guest4(0x15, 0, 0, 0));
      ram.Write32(kGuestCodePa + 0x0C, Guest4(0xFF, 0, 0, 0));
    }

    SimOpts opts;
    opts.load_pack       = true;
    opts.linmem_guard    = true;
    opts.stack_rat       = true;
    opts.omni_cfg        = 0x0u;
    opts.watch_forbid_pa = kGuestDataPa;  // Must NEVER touch backing RAM at wrapped addr 0!
    const SimRes r = RunCoreSim(&ram, opts);
    Check(r.halted, is_store ? "T3b-store: I08 wrap attack halted" : "T3b-load: I08 wrap attack halted");
    CheckEq(ram.Read64(kResultPa + 0), is_store ? 7ULL : 5ULL,
            is_store ? "T3b-store: 66b I08 wrap trapped with EXC_STORE_ACCESS(7)"
                     : "T3b-load: 66b I08 wrap trapped with EXC_LOAD_ACCESS(5)");
    CheckEq(r.watch_forbid_hits, 0ULL,
            is_store ? "T3b-store: ZERO memory bus leak on 66b I08 wrap"
                     : "T3b-load: ZERO memory bus leak on 66b I08 wrap");
    CheckEq(ram.Read64(kGuestDataPa + 0), 0x5A5A5A5A5A5A5A5AULL,
            is_store ? "T3b-store: linmem_base+0 canary untouched!"
                     : "T3b-load: linmem_base+0 canary untouched!");
  };
  RunI08Wrap(false);
  RunI08Wrap(true);
}

// ============================================================================
// TEST 4: Symmetric 2L2S Paired LSU (LDP/STP + FP80 + Trap-5) & Default-ON WCB
// ============================================================================
void RunTest4PairedLsuAndWcb() {
  std::printf("[TEST 4] Symmetric 2L2S Paired STP/LDP + FP80 + Trap-5 2nd-Op Fault PC + Default-ON WCB Snoop Coherence\n");

  // --- T4a + T4c: Symmetric 2L2S Paired STP/LDP + FP80 64b+16b + Default-ON WCB Live Snoop ---
  {
    SparseRam ram;
    SetupSv48UserEnv(&ram);
    EmitTrapHandlerLogAndExit(&ram, /*flush_guest_data=*/true);

    RvAsm b(&ram, kResetPa);
    EmitPmpAndSv48Boot(b, 0x0ULL, kNativeFnVa, 0ULL);
    b.Li64(2,  kGuestDataVa);
    b.Li64(5,  0x1111222233334444ULL);
    b.Li64(6,  0x5555666677778888ULL);
    b.Li64(7,  0xFEDCBA9876543210ULL);  // FP80 64-bit significand
    b.Li32(8,  0x4005u);                // FP80 16-bit sign+exponent
    b.Mret();

    // U-mode paired 2L2S STP/LDP + streaming WCB fills across cachelines
    RvAsm u(&ram, kNativeFnPa);
    // Burst of paired stores (STP: adjacent 8B pairs + FP80 64b+16b) -> exercises symmetric 2L2S & fills WCB!
    for (int i = 0; i < 8; ++i) {
      const int off = i * 32;
      u.Sd(5, 2, off + 0);
      u.Sd(6, 2, off + 8);
      u.Sd(7, 2, off + 16);
      u.Sh(8, 2, off + 24);
    }
    // Paired loads (LDP + FP80 64b+16b reload)
    u.Ld(10, 2, 0);
    u.Ld(11, 2, 8);
    u.Ld(12, 2, 16);
    u.Lhu(13, 2, 24);
    // Extra streaming stores to trigger live WCB snoop flush at kGuestDataPa + 0x100
    for (int i = 0; i < 8; ++i) {
      u.Addi(5, 5, 1);
      u.Sd(5, 2, 0x100 + i * 8);
    }
    u.Fence();
    // Reload last written word after WCB snoop flush to verify 100% coherence!
    u.Ld(9, 2, 0x138);
    u.Sd(9, 2, 0x200);
    u.Ecall();

    SimOpts opts;
    opts.snoop_on_wcb = true;
    opts.wcb_snoop_pa = kGuestDataPa;  // Hits live open WCB line during initial streaming burst!
    const SimRes r = RunCoreSim(&ram, opts);
    Check(r.halted, "T4a/c: halted cleanly");
    CheckEq(ram.Read64(kResultPa + 0),  8ULL, "T4a/c: clean ECALL exit");
    CheckEq(ram.Read64(kResultPa + 32), 0x1111222233334444ULL, "T4a: LDP half-0 exact");
    CheckEq(ram.Read64(kResultPa + 40), 0x5555666677778888ULL, "T4a: LDP half-1 exact");
    CheckEq(ram.Read64(kResultPa + 48), 0xFEDCBA9876543210ULL, "T4a: FP80 64-bit significand exact");
    CheckEq(ram.Read64(kResultPa + 56), 0x4005ULL,             "T4a: FP80 16-bit sign+exp exact");
    Check(r.dual_store_cyc > 0ULL, "T4a: symmetric 2L2S dual-store dispatch cycles > 0");
    Check(r.wcb_alloc_ctr > 0u,    "T4c: default-ON mosaic_wcb alloc_ctr > 0 on W4_STD_PROD");
    Check(r.wcb_hit_ctr > 0u,      "T4c: default-ON mosaic_wcb coalescing hit_ctr > 0");
    Check(r.snoop_fired,           "T4c: live external snoop injected during active WCB buffering");
    CheckEq(ram.Read64(kGuestDataPa + 0x138), 0x111122223333444CULL, "T4c: WCB-cohered RAM word exact after live snoop");
    CheckEq(ram.Read64(kGuestDataPa + 0x200), 0x111122223333444CULL, "T4c: core reload after WCB snoop exact");
    std::printf("  [T4a/c] dual_store_cyc=%llu wcb_alloc=%u wcb_hit=%u wcb_snoop_flush=%u\n",
                static_cast<unsigned long long>(r.dual_store_cyc),
                r.wcb_alloc_ctr, r.wcb_hit_ctr, r.wcb_snoop_flush);
  }

  // --- T4b: Trap-5 2nd-Op Page Fault Exact `mepc = pc + 4` (Load & Store straddling page boundary) ---
  // Uses paired back-to-back memory ops straddling kGuestDataVa+0xFF8 (mapped) -> kUnmapAfterVa (unmapped)
  // AND verifies both native paired ops (`mepc = op1_pc`) and precise Trap-5 `mtval = kUnmapAfterVa`!
  auto RunTrap5PageStraddle = [&](bool is_store) {
    SparseRam ram;
    SetupSv48UserEnv(&ram, /*map_unmap_page=*/false);
    EmitTrapHandlerLogAndExit(&ram);
    ram.Write64(kGuestDataPa + 0xFF8ULL, 0xCAFE1234567890ABULL);

    RvAsm b(&ram, kResetPa);
    EmitPmpAndSv48Boot(b, 0x0ULL, kNativeFnVa, 0ULL);
    b.Li64(2, kGuestDataVa + 0xFF8ULL);
    b.Li64(5, 0x123456789ABCDEF0ULL);
    b.Li64(6, 0x0FEDCBA987654321ULL);
    b.Mret();

    RvAsm u(&ram, kNativeFnPa);
    const uint64_t op0_va = kNativeFnVa;
    const uint64_t op1_va = kNativeFnVa + 4ULL;
    if (!is_store) {
      u.Ld(10, 2, 0);   // op0 @ +0xFF8 (mapped -> succeeds!)
      u.Ld(11, 2, 8);   // op1 @ +0x1000 (UNMAPPED -> Load Page Fault, mepc == op0 + 4!)
    } else {
      u.Sd(5, 2, 0);    // op0 @ +0xFF8 (mapped -> commits!)
      u.Sd(6, 2, 8);    // op1 @ +0x1000 (UNMAPPED -> Store Page Fault, mepc == op0 + 4!)
    }
    u.Ecall();

    SimOpts opts;
    const SimRes r = RunCoreSim(&ram, opts);
    Check(r.halted, is_store ? "T4b-store: page-straddle halted" : "T4b-load: page-straddle halted");
    CheckEq(ram.Read64(kResultPa + 0), is_store ? 15ULL : 13ULL,
            is_store ? "T4b-store: exact EXC_STORE_PAGE_FAULT(15)" : "T4b-load: exact EXC_LOAD_PAGE_FAULT(13)");
    CheckEq(ram.Read64(kResultPa + 8), op1_va,
            is_store ? "T4b-store: exact Trap-5 2nd-op mepc == pc + 4" : "T4b-load: exact Trap-5 2nd-op mepc == pc + 4");
    CheckEq(ram.Read64(kResultPa + 16), kUnmapAfterVa,
            is_store ? "T4b-store: exact mtval == unmapped 2nd-half VA" : "T4b-load: exact mtval == unmapped 2nd-half VA");
    if (!is_store) {
      CheckEq(ram.Read64(kResultPa + 32), 0xCAFE1234567890ABULL, "T4b-load: 1st half committed cleanly before 2nd half faulted");
    }
    (void)op0_va;
  };
  RunTrap5PageStraddle(false);
  RunTrap5PageStraddle(true);
}

// ============================================================================
// TEST 5: Mixed-ROB Per-Uop Lockless `uop.ztso == 1` vs `uop.ztso == 0`
// ============================================================================
void RunTest5PerUopZtso() {
  std::printf("[TEST 5] Per-Uop Lockless uop.ztso == 1 (TSO Snoop Replay) vs uop.ztso == 0 (RVWMO Lockless)\n");
  constexpr uint64_t kOldVal = 0x1111222233334444ULL;
  constexpr uint64_t kNewVal = 0xCAFEBABEDEADBEEFULL;

  auto RunZtsoProbe = [&](bool ztso_en) {
    SparseRam ram;
    SetupSv48UserEnv(&ram);
    EmitTrapHandlerLogAndExit(&ram);
    ram.Write64(kSlowDataPa,   0x5555555555555555ULL);
    ram.Write64(kTargetDataPa, kOldVal);

    RvAsm b(&ram, kResetPa);
    // NOTE: csr_scfg_chimera[2]=0 (global Ztso OFF!); T5a uses pack_ztso=1 for per-uop uop.ztso==1!
    const uint64_t scfg = ztso_en ? ((0x41ULL << 3) | 0x3ULL) : 0x0ULL;
    const uint64_t entry = ztso_en ? kGuestCodeVa : kNativeFnVa;
    EmitPmpAndSv48Boot(b, scfg, entry, 0ULL);
    // Warm up kTargetDataPa into L1D using PA (M-mode has SATP inactive!), leave kSlowDataPa cold (flushed)
    // so younger load speculatively hits L1D while older load misses for 36 cycles!
    b.Li64(5, kTargetDataPa);
    b.Ld(6, 5, 0);          // Warm L1D with kOldVal at PA kTargetDataPa
    b.Li64(7, kSlowDataPa);
    b.CboFlush(7);          // Ensure kSlowDataPa misses L1D!
    b.Fence();
    b.Li64(5, kTargetDataVa);
    b.Li64(7, kSlowDataVa);
    b.Mret();

    if (ztso_en) {
      // Guest code @ kGuestCodeVa (uop.ztso == 1, global csr_ztso == 0!):
      //   Warm DTLB+L1D for kTargetDataVa (x5) and DTLB-only for kSlowDataVa page (x7+64),
      //   chain dependency into x7 so the racing pair launches together AFTER warmup:
      //   +0x00: LD  x6, [x5 + 0]     (warm DTLB + L1D for kTargetDataVa)
      //   +0x04: LD  x8, [x7 + 64]    (warm DTLB for kSlowDataVa page; line +0 stays COLD!)
      //   +0x08: ADD x6, x6, x8       (wait for both warm loads)
      //   +0x0C: SUB x6, x6, x6       (x6 = 0, data-dependent on both warm loads!)
      //   +0x10: ADD x7, x7, x6       (x7 = kSlowDataVa, released after warmup)
      //   +0x14: ADD x5, x5, x6       (x5 = kTargetDataVa, released simultaneously!)
      //   +0x18: LD  x10, [x7 + 0]    (older slow L1D miss -> blocks 48 cycles!)
      //   +0x1C: LD  x11, [x5 + 0]    (younger speculative L1D hit -> MUST TSO-replay on snoop!)
      //   +0x20: ECALL
      ram.Write32(kGuestCodePa + 0x00, Guest4(0x12, 6,  5, 0));
      ram.Write32(kGuestCodePa + 0x04, Guest4(0x12, 8,  7, 64));
      ram.Write32(kGuestCodePa + 0x08, Guest4(0x11, 6,  6, 8));
      ram.Write32(kGuestCodePa + 0x0C, Guest4(0x20, 6,  6, 6));
      ram.Write32(kGuestCodePa + 0x10, Guest4(0x11, 7,  7, 6));
      ram.Write32(kGuestCodePa + 0x14, Guest4(0x11, 5,  5, 6));
      ram.Write32(kGuestCodePa + 0x18, Guest4(0x12, 10, 7, 0));
      ram.Write32(kGuestCodePa + 0x1C, Guest4(0x12, 11, 5, 0));
      ram.Write32(kGuestCodePa + 0x20, Guest4(0xFF, 0,  0, 0));
    } else {
      // Native RV64 code @ kNativeFnVa (uop.ztso == 0 RVWMO!):
      //   Warm DTLB+L1D for kTargetDataVa (x5) and DTLB-only for kSlowDataVa page (x7+64),
      //   then launch racing pair together: older slow miss + younger speculative L1D hit!
      RvAsm u(&ram, kNativeFnPa);
      u.Ld(6, 5, 0);
      u.Ld(8, 7, 64);
      u.Add(6, 6, 8);
      u.Sub(6, 6, 6);
      u.Add(7, 7, 6);
      u.Add(5, 5, 6);
      u.Ld(10, 7, 0);
      u.Ld(11, 5, 0);
      u.Ecall();
    }

    SimOpts opts;
    opts.load_pack       = ztso_en;
    opts.pack_ztso       = ztso_en;
    opts.omni_cfg        = 0x0u;
    opts.slow_pa         = kSlowDataPa;
    opts.slow_delay      = 48ULL;
    opts.snoop_on_slow   = true;
    opts.snoop_delay_cyc = 18ULL;
    opts.snoop_target_pa = kTargetDataPa;
    opts.snoop_new_val   = kNewVal;

    const SimRes r = RunCoreSim(&ram, opts);
    Check(r.halted, ztso_en ? "T5a(uop.ztso=1): halted cleanly" : "T5b(uop.ztso=0): halted cleanly");
    Check(r.snoop_fired, ztso_en ? "T5a: live snoop fired while slow load pending" : "T5b: live snoop fired while slow load pending");
    CheckEq(ram.Read64(kResultPa + 32), 0x5555555555555555ULL,
            ztso_en ? "T5a: older slow load exact" : "T5b: older slow load exact");
    if (ztso_en) {
      Check(r.ztso_replay_ctr >= 1ULL, "T5a(uop.ztso=1): TSO snoop replay FIRED (ztso_replay_ctr >= 1)");
      CheckEq(ram.Read64(kResultPa + 40), kNewVal, "T5a(uop.ztso=1): replayed TSO load observed fresh NEW_VAL!");
    } else {
      CheckEq(r.ztso_replay_ctr, 0ULL, "T5b(uop.ztso=0): native RVWMO load NOT spuriously replayed (ztso_replay_ctr == 0)!");
      CheckEq(ram.Read64(kResultPa + 40), kOldVal, "T5b(uop.ztso=0): lockless RVWMO speculative hit kept without TSO replay!");
    }
    std::printf("  [%s] ztso_replay_ctr=%llu x11=0x%016llx\n",
                ztso_en ? "T5a uop.ztso=1" : "T5b uop.ztso=0",
                static_cast<unsigned long long>(r.ztso_replay_ctr),
                static_cast<unsigned long long>(ram.Read64(kResultPa + 40)));
  };

  RunZtsoProbe(true);
  RunZtsoProbe(false);
}

// ============================================================================
// TEST 6: Hostile Red-Team Hardening Regressions (P0-1..P0-5, P1-1..P1-6)
// ============================================================================
void RunTest6RedTeamHardening() {
  std::printf("[TEST 6] Red-Team Hardening (P0-1..P0-5, P1-3..P1-6: Mode Guards, scale=0 SIB, WCB-TSO, Paired LDP/STP, RMW Replay, PMLEN/TagGuard, Mixed-Run Ztso)\n");

  // --- T6a (P0-1 + P1-3): Invalid CALL_NATIVE/RET guards + saved_mode clear + non-sticky ovl_skip ---
  {
    // T6a-1: CALL_NATIVE in U-mode with mode_key==0 (native) MUST trap mcause=2 with ZERO x2/CSR mutation!
    SparseRam ram; SetupSv48UserEnv(&ram); EmitTrapHandlerLogAndExit(&ram);
    RvAsm b(&ram, kResetPa);
    EmitPmpAndSv48Boot(b, 0x0ULL, kNativeFnVa, 0ULL);
    b.Li64(2, 0xAAAABBBBCCCCDDDDULL);
    b.Li64(10, kUexitHdlVa);
    b.Mret();
    RvAsm u(&ram, kNativeFnPa);
    u.ChimeraCallNative(10);
    u.Ecall();
    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted, "T6a-1: halted");
    CheckEq(ram.Read64(kResultPa + 0), 2ULL, "T6a-1(P0-1): CALL_NATIVE with mode_key==0 traps mcause=2");
    CheckEq(ram.Read64(kResultPa + 24), 0xAAAABBBBCCCCDDDDULL, "T6a-1(P0-1): x2 NOT swapped");
  }
  {
    // T6a-2: Unmatched CHIMERA.RET (saved_mode==0) MUST trap mcause=2 with ZERO x2 mutation!
    SparseRam ram; SetupSv48UserEnv(&ram); EmitTrapHandlerLogAndExit(&ram);
    RvAsm b(&ram, kResetPa);
    EmitPmpAndSv48Boot(b, 0x1ULL, kNativeFnVa, 0ULL);
    b.Li64(2, 0x5555666677778888ULL);
    b.Mret();
    RvAsm u(&ram, kNativeFnPa);
    u.ChimeraRet(0);
    u.Ecall();
    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted, "T6a-2: halted");
    CheckEq(ram.Read64(kResultPa + 0), 2ULL, "T6a-2(P0-1): unmatched CHIMERA.RET traps mcause=2");
    CheckEq(ram.Read64(kResultPa + 24), 0x5555666677778888ULL, "T6a-2(P0-1): x2 NOT swapped");
  }
  {
    // T6a-3: Double-nested CALL_NATIVE (saved_mode!=0) MUST trap mcause=2 leaving saved_mode=0x41 & x2 intact!
    SparseRam ram; SetupSv48UserEnv(&ram); EmitTrapHandlerLogAndExit(&ram);
    RvAsm b(&ram, kResetPa);
    EmitPmpAndSv48Boot(b, (0x41ULL << 3) | 0x3ULL | (1ULL << 13), kGuestCodeVa, 0ULL);
    b.Li64(2,  0x1111111111111111ULL);
    b.Li64(16, 0x2222222222222222ULL);
    b.Li64(10, kNativeFnVa);
    b.Li64(11, kUexitHdlVa);
    b.Mret();
    ram.Write32(kGuestCodePa + 0x00, Guest4(0x10, 38, 16, 0));
    ram.Write32(kGuestCodePa + 0x04, Guest4(0x92, 0,  10, 0));
    ram.Write32(kGuestCodePa + 0x08, Guest4(0xFF, 0,  0,  0));
    RvAsm fn(&ram, kNativeFnPa);
    fn.ChimeraCallNative(11);  // Illegal 2nd nested CALL_NATIVE!
    fn.Ecall();
    SimOpts opts; opts.load_pack = true;
    const SimRes r = RunCoreSim(&ram, opts);
    Check(r.halted, "T6a-3: halted");
    CheckEq(ram.Read64(kResultPa + 0), 2ULL, "T6a-3(P0-1): double-nested CALL_NATIVE traps mcause=2");
    CheckEq(ram.Read64(kResultPa + 24), 0x2222222222222222ULL, "T6a-3(P0-1): swapped x2 untouched on nested trap");
  }
  {
    // T6a-4 (P0-1 + P1-3): Valid CALL_NATIVE -> CHIMERA.RET clears saved_mode==0, AND subsequent
    // entry into overlay mode properly restores f0 -> e0 (chimera_ret_ovl_skip_q did NOT stick high!).
    SparseRam ram; SetupSv48UserEnv(&ram);
    // Custom M-mode handler: on 1st ECALL (x12==1), read saved_mode -> x10, write f0=0xCAFE00F0,
    // enable overlay mode (scfg[12]=1), and MRET to kGuestCodeVa + 0x10; on 2nd ECALL, log & exit!
    RvAsm t(&ram, kTrapMPa);
    t.Li32(28, static_cast<uint32_t>(kResultPa));
    t.Li32(29, 1u);
    const uint64_t b_exit = t.pc();
    t.Bne(12, 29, 0);  // patched to exit
    t.Csrrs(29, CSR_UCHIMERA_SAVED_MODE, 0);
    t.Sd(29, 28, 64);  // [64] = saved_mode after CHIMERA.RET (MUST be 0!)
    t.Li64(29, 0x00001234CAFE00F0ULL);
    t.FmvDX(0, 29);    // f0 = sentinel!
    t.Li64(29, (1ULL << 12) | (1ULL << 13) | (0x41ULL << 3) | 0x3ULL);
    t.Csrrw(0, CSR_SCFG_CHIMERA, 29);
    t.Li64(29, kGuestCodeVa + 0x10ULL);
    t.Csrrw(0, CSR_MEPC, 29);
    t.Li32(12, 2u);
    t.Mret();
    t.Patch(b_exit, RvAsm::B(static_cast<int32_t>(t.pc() - b_exit), 29, 12, 1));
    t.Csrrs(29, CSR_MCAUSE, 0); t.Sd(29, 28, 0);
    t.Sd(10, 28, 32);
    t.EmitFlushAndExit(kResultPa, 4, 1);

    RvAsm b(&ram, kResetPa);
    EmitPmpAndSv48Boot(b, (0x41ULL << 3) | 0x3ULL | (1ULL << 13), kGuestCodeVa, 0ULL);
    b.Li64(2,  kGuestDataVa + 0x800ULL);
    b.Li64(16, kGuestDataVa + 0xC00ULL);
    b.Li64(10, kNativeFnVa);
    b.Li32(12, 1u);
    b.Mret();
    // Guest +0x00..+0x0C: CALL_NATIVE -> RET -> ECALL #1 (non-overlay!)
    ram.Write32(kGuestCodePa + 0x00, Guest4(0x10, 38, 16, 0));
    ram.Write32(kGuestCodePa + 0x04, Guest4(0x92, 0,  10, 0));
    ram.Write32(kGuestCodePa + 0x08, Guest4(0xFF, 0,  0,  0));
    ram.Write32(kGuestCodePa + 0x0C, Guest4(0x10, 0,  0,  0));
    // Guest +0x10: Now in overlay mode! Read e0 (reg 32) -> x10, ECALL #2
    ram.Write32(kGuestCodePa + 0x10, Guest4(0x10, 10, 32, 0));
    ram.Write32(kGuestCodePa + 0x14, Guest4(0xFF, 0,  0,  0));
    RvAsm fn(&ram, kNativeFnPa);
    fn.ChimeraRet(0);

    SimOpts opts; opts.load_pack = true;
    const SimRes r = RunCoreSim(&ram, opts);
    Check(r.halted, "T6a-4: halted");
    CheckEq(ram.Read64(kResultPa + 64), 0ULL, "T6a-4(P0-1): CHIMERA.RET cleared CSR_UCHIMERA_SAVED_MODE == 0");
    CheckEq(ram.Read64(kResultPa + 32), 0x00001234CAFE00F0ULL, "T6a-4(P1-3): non-sticky ovl_skip restored f0 -> e0 on later overlay entry!");
  }

  // --- T6b (P0-2): Unscaled scale=0 Guest SIB Loads (aux_v=4 and aux_v=5 zext32(idx)*1) ---
  {
    SparseRam ram; SetupSv48UserEnv(&ram); EmitTrapHandlerLogAndExit(&ram);
    ram.Write64(kGuestDataPa + 0x100ULL + 0x00ULL + 16ULL, 0xBAD00000BAD00000ULL);
    ram.Write64(kGuestDataPa + 0x100ULL + 0x40ULL + 16ULL, 0x778899AABBCCDDEEULL);
    ram.Write64(kGuestDataPa + 0x100ULL + 0x50ULL + 16ULL, 0x13572468ACE0BDF1ULL);
    RvAsm b(&ram, kResetPa);
    EmitPmpAndSv48Boot(b, (0x41ULL << 3) | 0x3ULL, kGuestCodeVa, 0ULL);
    b.Li64(6, kGuestDataVa + 0x100ULL);              // base (rs2)
    b.Li64(7, 0x40ULL);                              // idx (rs1) for aux_v=4
    b.Li64(8, 0xFFFFFFFF00000050ULL);                // hi-dirty idx for aux_v=5 (zext32 -> 0x50!)
    b.Mret();

    SimOpts opts; opts.load_pack = true;
    // tpl 20 (op 0x40): SIB scale=0 (aux_v=4, disp=16)
    opts.extra_tpls.push_back({20, PackTplWord(10, 0, 1, true, false, true, false, false, true, false, false, 0, 4, false, 0, false, 16), 0x40, 4, PackLutDesc(PackBf16(8, 24, false, 0))});
    // tpl 21 (op 0x41): SIB scale=0 zext32(idx) (aux_v=5, disp=16)
    opts.extra_tpls.push_back({21, PackTplWord(10, 0, 1, true, false, true, false, false, true, false, false, 0, 5, false, 0, false, 16), 0x41, 4, PackLutDesc(PackBf16(8, 24, false, 0))});
    ram.Write32(kGuestCodePa + 0x00, Guest4(0x40, 10, 7, 6));
    ram.Write32(kGuestCodePa + 0x04, Guest4(0x41, 11, 8, 6));
    ram.Write32(kGuestCodePa + 0x08, Guest4(0xFF, 0,  0, 0));

    const SimRes r = RunCoreSim(&ram, opts);
    Check(r.halted, "T6b: halted");
    CheckEq(ram.Read64(kResultPa + 32), 0x778899AABBCCDDEEULL, "T6b(P0-2): scale=0 SIB (aux_v=4) preserved index reg");
    CheckEq(ram.Read64(kResultPa + 40), 0x13572468ACE0BDF1ULL, "T6b(P0-2): scale=0 zext32 SIB (aux_v=5) preserved zext32(idx)");
  }

  // --- T6c (P0-3): Default-ON mosaic_wcb Must Bypass & Preserve FIFO Order for pack_ztso=1 Stores ---
  {
    SparseRam ram; SetupSv48UserEnv(&ram); EmitTrapHandlerLogAndExit(&ram);
    RvAsm b(&ram, kResetPa);
    EmitPmpAndSv48Boot(b, (0x41ULL << 3) | 0x3ULL, kGuestCodeVa, 0ULL);
    b.Li64(5, kGuestDataPa);            b.CboFlush(5);
    b.Li64(6, kGuestDataPa + 0x40ULL);  b.CboFlush(6);
    b.Li64(7, kGuestDataPa + 0x100ULL); b.CboFlush(7);
    b.Fence();
    b.Li64(5, kGuestDataVa);
    b.Li64(6, kGuestDataVa + 0x40ULL);
    b.Li64(14, kGuestDataVa + 0x100ULL);
    b.Li64(8, 0x1111222233334444ULL);
    b.Li64(9, 0x9999AAAABBBBCCCCULL);
    b.Mret();

    uint64_t pc = kGuestCodePa;
    ram.Write32(pc, Guest4(0x12, 7, 14, 0x40)); pc += 4;
    ram.Write32(pc, Guest4(0x20, 7, 7,  7));    pc += 4;
    ram.Write32(pc, Guest4(0x11, 14, 14, 7));   pc += 4;
    ram.Write32(pc, Guest4(0x11, 5,  5,  7));   pc += 4;
    ram.Write32(pc, Guest4(0x11, 6,  6,  7));   pc += 4;
    ram.Write32(pc, Guest4(0x13, 0,  14, 8));   pc += 4;  // Blocker Line 0
    ram.Write32(pc, Guest4(0x13, 8,  14, 8));   pc += 4;
    ram.Write32(pc, Guest4(0x13, 0,  5,  8));   pc += 4;  // OLDER Line A (1 word)
    for (uint8_t off = 0; off < 64; off += 8) {
      ram.Write32(pc, Guest4(0x13, off, 6, 9)); pc += 4;  // YOUNGER Line B (full 8 words)
    }
    for (int n = 0; n < 32; ++n) { ram.Write32(pc, Guest4(0x10, 0, 0, 0)); pc += 4; }
    ram.Write32(pc, Guest4(0xFF, 0, 0, 0));

    SimOpts opts;
    opts.load_pack         = true;
    opts.pack_ztso         = true;
    opts.slow_pa           = kGuestDataPa + 0x100ULL;
    opts.slow_delay        = 40ULL;
    opts.stall_dmem_on_pa  = kGuestDataPa + 0x100ULL;
    opts.stall_dmem_cycles = 36ULL;
    opts.watch_wr_lo       = kGuestDataPa;
    opts.watch_wr_hi       = kGuestDataPa + 0x80ULL;
    const SimRes r = RunCoreSim(&ram, opts);
    Check(r.halted, "T6c: halted");
    CheckEq(r.wcb_alloc_pre_trap, 0ULL, "T6c(P0-3): pack_ztso=1 stores MUST NOT allocate in mosaic_wcb");
    const bool reordered = !r.dmem_wr_order.empty() && (r.dmem_wr_order[0] == (kGuestDataPa + 0x40ULL));
    Check(!reordered, "T6c(P0-3): younger Line B MUST NOT drain before older Line A");
  }

  // --- T6d (P0-4): Single-PC Paired LDP/STP Atomicity + Live CVM sec_pc_delta ---
  {
    // T6d-1: Single-PC 2-uop paired LDP (OMNI_OP_LOOP_MASK) straddling mapped -> unmapped page
    SparseRam ram; SetupSv48UserEnv(&ram); EmitTrapHandlerLogAndExit(&ram);
    ram.Write64(kGuestDataPa + 0xFF8ULL, 0xCAFE1234567890ABULL);
    RvAsm b(&ram, kResetPa);
    EmitPmpAndSv48Boot(b, (0x41ULL << 3) | 0x3ULL, kGuestCodeVa, 0ULL);
    b.Li64(2, kGuestDataVa + 0xFF8ULL);
    b.Li64(10, 0x00000000DEADBEEFULL);
    b.Li64(11, 0x00000000CAFEBABEULL);
    b.Mret();
    SimOpts opts; opts.load_pack = true;
    opts.extra_tpls.push_back({22, PackTplWord(6, 0, 0, false, false, false, false, false, true, true, false, 62, 3), 0x50, 4, PackLutDesc(PackBf16(8, 16, false, 0)), true, 1, 0x0C00ULL});
    ram.Write32(kGuestCodePa + 0x00, Guest4(0x50, 0, 2, 0));
    ram.Write32(kGuestCodePa + 0x04, Guest4(0xFF, 0, 0, 0));
    const SimRes r = RunCoreSim(&ram, opts);
    Check(r.halted, "T6d-1: paired LDP halted");
    CheckEq(ram.Read64(kResultPa + 0), 13ULL, "T6d-1(P0-4): paired LDP mcause=13");
    CheckEq(ram.Read64(kResultPa + 8), kGuestCodeVa, "T6d-1(P0-4): paired LDP mepc == guest PC");
    CheckEq(ram.Read64(kResultPa + 16), kUnmapAfterVa, "T6d-1(P0-4): paired LDP mtval == unmapped 2nd half");
    CheckEq(ram.Read64(kResultPa + 32), 0x00000000DEADBEEFULL, "T6d-1(P0-4): paired LDP Uop 0 did NOT mutate x10!");
  }
  {
    // T6d-2: Single-PC 2-uop paired STP (OMNI_OP_LOOP_MASK) straddling mapped -> unmapped page
    SparseRam ram; SetupSv48UserEnv(&ram); EmitTrapHandlerLogAndExit(&ram, /*flush_guest_data=*/true);
    ram.Write64(kGuestDataPa + 0xFF8ULL, 0x0123456789ABCDEFULL);
    RvAsm b(&ram, kResetPa);
    EmitPmpAndSv48Boot(b, (0x41ULL << 3) | 0x3ULL, kGuestCodeVa, 0ULL);
    b.Li64(2, kGuestDataVa + 0xFF8ULL);
    b.Li64(10, 0xBAD5704EBAD5704EULL);
    b.Li64(11, 0xBAD5704E22222222ULL);
    b.Mret();
    SimOpts opts; opts.load_pack = true;
    opts.extra_tpls.push_back({24, PackTplWord(6, 0, 0, false, false, false, false, false, true, true, true, 62, 3), 0x51, 4, PackLutDesc(PackBf16(8, 16, false, 0)), true, 1, 0x0C00ULL});
    ram.Write32(kGuestCodePa + 0x00, Guest4(0x51, 0, 2, 0));
    ram.Write32(kGuestCodePa + 0x04, Guest4(0xFF, 0, 0, 0));
    const SimRes r = RunCoreSim(&ram, opts);
    Check(r.halted, "T6d-2: paired STP halted");
    CheckEq(ram.Read64(kResultPa + 0), 15ULL, "T6d-2(P0-4): paired STP mcause=15");
    CheckEq(ram.Read64(kResultPa + 8), kGuestCodeVa, "T6d-2(P0-4): paired STP mepc == guest PC");
    CheckEq(ram.Read64(kResultPa + 16), kUnmapAfterVa, "T6d-2(P0-4): paired STP mtval == unmapped 2nd half");
    CheckEq(ram.Read64(kGuestDataPa + 0xFF8ULL), 0x0123456789ABCDEFULL, "T6d-2(P0-4): paired STP Uop 0 did NOT mutate RAM!");
  }
  {
    // T6d-3: Live CVM UOP_LOAD with op_v[5:4]==2'b10 (sec_pc_delta=4 -> op_v=0x24) reports mepc == pc+4!
    SparseRam ram; SetupSv48UserEnv(&ram); EmitTrapHandlerLogAndExit(&ram);
    RvAsm b(&ram, kResetPa);
    EmitPmpAndSv48Boot(b, (0x41ULL << 3) | 0x3ULL, kGuestCodeVa, 0ULL);
    b.Li64(5, kUnmapAfterVa);
    b.Mret();
    SimOpts opts; opts.load_pack = true;
    opts.extra_tpls.push_back({25, PackTplWord(10, 0, 1, true, false, false, false, false, false, false, false, 0x24, 3), 0x52, 4, PackLutDesc(PackBf16(8, 16, false, 0))});
    ram.Write32(kGuestCodePa + 0x00, Guest4(0x52, 10, 5, 0));
    ram.Write32(kGuestCodePa + 0x04, Guest4(0xFF, 0,  0, 0));
    const SimRes r = RunCoreSim(&ram, opts);
    Check(r.halted, "T6d-3: live CVM sec_pc_delta halted");
    CheckEq(ram.Read64(kResultPa + 0), 13ULL, "T6d-3(P0-4): mcause=13");
    CheckEq(ram.Read64(kResultPa + 8), kGuestCodeVa + 4ULL, "T6d-3(P0-4): live CVM rob_sec_op_fault_q added exact +4 sec_pc_delta!");
  }

  // --- T6e (P0-5): RMW Scratch mfirst (NO double-exec!) vs Strictly Idempotent Non-RMW mfirst (speculative replay!) ---
  {
    constexpr uint64_t kOldVal = 0x1111222233334444ULL, kNewVal = 0xCAFEBABEDEADBEEFULL;
    for (int idemp = 0; idemp < 2; ++idemp) {
      SparseRam ram; SetupSv48UserEnv(&ram); EmitTrapHandlerLogAndExit(&ram);
      ram.Write64(kSlowDataPa,             0x5555555555555555ULL);
      ram.Write64(kTargetDataPa + 0x00ULL, kOldVal);
      ram.Write64(kTargetDataPa + 0x08ULL, 0xDEADC0DEDEADC0DEULL);

      RvAsm b(&ram, kResetPa);
      EmitPmpAndSv48Boot(b, (1ULL << 13) | (0x41ULL << 3) | 0x3ULL, kGuestCodeVa, 0ULL);
      b.Li64(5, kTargetDataPa); b.Ld(6, 5, 0);
      b.Li64(7, kSlowDataPa);   b.CboFlush(7); b.Fence();
      b.Li64(5, kTargetDataVa);
      b.Li64(7, kSlowDataVa);
      b.Mret();

      SimOpts opts;
      opts.load_pack       = true;
      opts.pack_ztso       = true;
      opts.omni_cfg        = (1u << 24);
      opts.slow_pa         = kSlowDataPa;
      opts.slow_delay      = 60ULL;
      opts.slow_beat0_only = true;
      opts.snoop_on_slow   = true;
      opts.snoop_delay_cyc = 50ULL;
      opts.snoop_target_pa = kTargetDataPa;
      opts.snoop_new_val   = kNewVal;
      // 2-uop single-PC macro op 0x60:
      //   idemp==0 (RMW!):    {ADDI e8, e8, +8; LD x0, [e8+0]}  -> mid_macro KEPT (no double-exec, e8==0x65000!)
      //   idemp==1 (non-RMW): {ADDI e8, x5, +0; LD e8, [e8+0]}  -> mid_macro LIFTED (replays & loads kNewVal!)
      opts.extra_tpls.push_back({26, PackTplWord(14, 0, 0, true, true, true, false, false, false, false, false, 0, 0), 0x60, 4, PackLutDesc(PackBf16(8, 16, false, 0), PackBf16(24, 8, true, 1)), true, 3, (1ULL << 20)});
      opts.extra_tpls.push_back({27, PackTplWord(10, 0, 1, (idemp == 1), false, true, false, false, false, false, false, 0, 3, false, 0, false, 0u), 0, 0, 0});

      uint64_t pc = kGuestCodePa;
      ram.Write32(pc, Guest4(0x12, 6,  5, 0));    pc += 4;
      ram.Write32(pc, Guest4(0x12, 8,  7, 64));   pc += 4;
      ram.Write32(pc, Guest4(0x11, 6,  6, 8));    pc += 4;
      ram.Write32(pc, Guest4(0x20, 6,  6, 6));    pc += 4;
      ram.Write32(pc, Guest4(0x11, 7,  7, 6));    pc += 4;
      ram.Write32(pc, Guest4(0x11, 5,  5, 6));    pc += 4;
      ram.Write32(pc, Guest4(0x10, 40, 5, 0xF8)); pc += 4;  // e8 = kTargetDataVa - 8
      ram.Write32(pc, Guest4(0x12, 10, 7, 0));    pc += 4;  // Slow miss
      ram.Write32(pc, Guest4(0x10, 0,  0, 0));    pc += 4;
      ram.Write32(pc, Guest4(0x10, 0,  0, 0));    pc += 4;
      if (idemp == 0) {
        ram.Write32(pc, Guest4(0x60, 40, 40, 8)); pc += 4;  // RMW: e8 = e8 + 8; LD x0, [e8]
      } else {
        ram.Write32(pc, Guest4(0x60, 40, 5,  0)); pc += 4;  // Non-RMW: e8 = x5 + 0; LD e8, [e8]
      }
      ram.Write32(pc, Guest4(0x10, 11, 40, 0));   pc += 4;  // x11 = e8
      ram.Write32(pc, Guest4(0xFF, 0,  0,  0));   pc += 4;

      const SimRes r = RunCoreSim(&ram, opts);
      Check(r.halted, idemp ? "T6e-idemp: halted" : "T6e-rmw: halted");
      if (idemp == 1) {
        Check(r.ztso_replay_ctr >= 1ULL, "T6e-idemp(P0-5): strictly idempotent non-RMW macro speculated & replayed cleanly!");
        CheckEq(ram.Read64(kResultPa + 40), kNewVal, "T6e-idemp(P0-5): replayed idempotent macro loaded fresh kNewVal!");
      } else {
        CheckEq(ram.Read64(kResultPa + 40), kTargetDataVa, "T6e-rmw(P0-5): RMW e8 executed ONCE (no double-exec!)");
        CheckEq(r.ztso_replay_ctr, 0ULL, "T6e-rmw(P0-5): RMW macro serialized safely at ROB head (0 double-exec replay)");
      }
    }
  }

  // --- T6f (P1-4 + P1-5): TAG_GUARD_EQ V=0 -> mcause=2 & PMLEN=7 Load/Store OOB mtval consistency ---
  {
    SparseRam ram; SetupSv48UserEnv(&ram); EmitTrapHandlerLogAndExit(&ram);
    RvAsm b(&ram, kResetPa);
    EmitPmpAndSv48Boot(b, (0x41ULL << 3) | 0x3ULL, kGuestCodeVa, 0ULL);
    b.Li64(5, 0ULL); b.Csrrw(0, CSR_UCHIMERA_HANDLER, 5);  // uexit_hw_en_c == 0!
    b.Li64(9, 0x1234ULL);
    b.Mret();
    ram.Write32(kGuestCodePa + 0x00, Guest4(0x30, 0, 9, 0));
    ram.Write32(kGuestCodePa + 0x04, Guest4(0xFF, 0, 0, 0));
    SimOpts opts; opts.load_pack = true;
    const SimRes r = RunCoreSim(&ram, opts);
    Check(r.halted, "T6f-1: halted");
    CheckEq(ram.Read64(kResultPa + 0), 2ULL, "T6f-1(P1-4): TAG_GUARD_EQ with handler==0 in V=0 raises EXC_ILLEGAL_INSN(2)");
    CheckEq(ram.Read64(kResultPa + 16), 0x55ULL, "T6f-1(P1-4): TAG_GUARD_EQ mtval == deopt_id 0x55");
  }
  {
    uint64_t tvals[2] = {0ULL, 0ULL};
    uint64_t causes[2] = {0ULL, 0ULL};
    for (int is_st = 0; is_st < 2; ++is_st) {
      SparseRam ram; SetupSv48UserEnv(&ram); EmitTrapHandlerLogAndExit(&ram);
      RvAsm b(&ram, kResetPa);
      EmitPmpAndSv48Boot(b, (0x41ULL << 3) | 0x3ULL, kGuestCodeVa, 0ULL);
      b.Li64(5, 2ULL << 32); b.Csrrw(0, CSR_SENVCFG, 5);  // PMLEN=7!
      b.Li64(5, kGuestDataVa); b.Csrrw(0, CSR_SLINMEM_BASE, 5);
      b.Li64(5, 0x1000ULL);    b.Csrrw(0, CSR_SLINMEM_LIMIT, 5);
      b.Li64(8, 0xAA00000000002000ULL);
      b.Li64(9, 0xDEADBEEFULL);
      b.Mret();
      if (!is_st) {
        ram.Write32(kGuestCodePa + 0x00, Guest4(0x18, 0, 0, 0));
        ram.Write32(kGuestCodePa + 0x04, Guest4(0x14, 0, 0, 0));
      } else {
        ram.Write32(kGuestCodePa + 0x00, Guest4(0x18, 0, 0, 0));
        ram.Write32(kGuestCodePa + 0x04, Guest4(0x18, 1, 0, 0));
        ram.Write32(kGuestCodePa + 0x08, Guest4(0x15, 0, 0, 0));
      }
      SimOpts opts; opts.load_pack = true; opts.linmem_guard = true; opts.stack_rat = true;
      const SimRes r = RunCoreSim(&ram, opts);
      Check(r.halted, is_st ? "T6f-2-st: halted" : "T6f-2-ld: halted");
      causes[is_st] = ram.Read64(kResultPa + 0);
      tvals[is_st]  = ram.Read64(kResultPa + 16);
    }
    CheckEq(causes[0], 5ULL, "T6f-2(P1-5): PMLEN=7 I08 OOB load mcause=5");
    CheckEq(causes[1], 7ULL, "T6f-2(P1-5): PMLEN=7 I08 OOB store mcause=7");
    CheckEq(tvals[0], tvals[1], "T6f-2(P1-5): PMLEN=7 I08 OOB load & store report identical masked mtval!");
    CheckEq(tvals[0], kGuestDataVa + 0x2000ULL, "T6f-2(P1-5): masked mtval stripped top 7 tag bits");
  }

  // --- T6g (P1-6 + Mixed Same-Run): Guest(uop.ztso=1, VA!=PA snoop) -> CALL_NATIVE -> Native(uop.ztso=0) -> RET ---
  {
    constexpr uint64_t kOld1 = 0x1111222233334444ULL, kNew1 = 0xCAFEBABEDEADBEEFULL;
    constexpr uint64_t kOld2 = 0x2222333344445555ULL, kNew2 = 0xFEEDFACE01234567ULL;
    SparseRam ram; SetupSv48UserEnv(&ram); EmitTrapHandlerLogAndExit(&ram);
    ram.Write64(kSlowDataPa,   0xAAAA0001ULL);
    ram.Write64(kTargetDataPa, kOld1);
    ram.Write64(kSlow2DataPa,  0xBBBB0002ULL);
    ram.Write64(kTgt2DataPa,   kOld2);

    RvAsm b(&ram, kResetPa);
    EmitPmpAndSv48Boot(b, (0x41ULL << 3) | 0x3ULL, kGuestCodeVa, 0ULL);
    b.Li64(5, kTargetDataPa); b.Ld(6, 5, 0);
    b.Li64(5, kTgt2DataPa);   b.Ld(6, 5, 0);
    b.Li64(7, kSlowDataPa);   b.CboFlush(7);
    b.Li64(7, kSlow2DataPa);  b.CboFlush(7);
    b.Fence();
    b.Li64(5,  kTargetDataVa);
    b.Li64(7,  kSlowDataVa);
    b.Li64(14, kTgt2DataVa);
    b.Li64(15, kSlow2DataVa);
    b.Li64(16, kNativeFnVa);
    b.Mret();

    uint64_t pc = kGuestCodePa;
    ram.Write32(pc, Guest4(0x12, 6,  5,  0));  pc += 4;
    ram.Write32(pc, Guest4(0x12, 8,  7,  64)); pc += 4;
    ram.Write32(pc, Guest4(0x11, 6,  6,  8));  pc += 4;
    ram.Write32(pc, Guest4(0x20, 6,  6,  6));  pc += 4;
    ram.Write32(pc, Guest4(0x11, 7,  7,  6));  pc += 4;
    ram.Write32(pc, Guest4(0x11, 5,  5,  6));  pc += 4;
    ram.Write32(pc, Guest4(0x12, 9,  7,  0));  pc += 4;  // slow1 miss
    ram.Write32(pc, Guest4(0x12, 10, 5,  0));  pc += 4;  // uop.ztso=1 -> MUST replay on PA snoop -> kNew1!
    ram.Write32(pc, Guest4(0x92, 0,  16, 0));  pc += 4;  // CALL_NATIVE(kNativeFnVa)
    ram.Write32(pc, Guest4(0xFF, 0,  0,  0));  pc += 4;

    RvAsm n(&ram, kNativeFnPa);
    n.Ld(6, 14, 0);  n.Ld(8, 15, 64);
    n.Add(6, 6, 8);  n.Sub(6, 6, 6);
    n.Add(15, 15, 6); n.Add(14, 14, 6);
    n.Ld(9,  15, 0);  // slow2 miss
    n.Ld(11, 14, 0);  // uop.ztso=0 -> MUST NOT replay -> kOld2!
    n.ChimeraRet(0);

    SimOpts opts;
    opts.load_pack        = true;
    opts.pack_ztso        = true;
    opts.slow_pa          = kSlowDataPa;   opts.slow_delay       = 48ULL;
    opts.snoop_on_slow    = true;          opts.snoop_delay_cyc  = 18ULL;
    opts.snoop_target_pa  = kTargetDataPa; opts.snoop_new_val    = kNew1;
    opts.slow2_pa         = kSlow2DataPa;  opts.slow2_delay      = 48ULL;
    opts.snoop_on_slow2   = true;          opts.snoop2_delay_cyc = 18ULL;
    opts.snoop2_target_pa = kTgt2DataPa;   opts.snoop2_new_val   = kNew2;

    const SimRes r = RunCoreSim(&ram, opts);
    Check(r.halted, "T6g: mixed-mode same-run halted");
    Check(r.snoop_fired && r.snoop2_fired, "T6g: both guest & native PA snoops fired");
    CheckEq(r.ztso_replay_ctr, 1ULL, "T6g(P1-6): EXACTLY 1 replay (guest uop.ztso=1 caught PA snoop, native uop.ztso=0 ignored!)");
    CheckEq(ram.Read64(kResultPa + 32), kNew1, "T6g(P1-6): guest TSO load observed kNew1");
    CheckEq(ram.Read64(kResultPa + 40), kOld2, "T6g(P1-6): native RVWMO load kept kOld2 locklessly");
  }
}

// ============================================================================
// TEST 7: Round-2 Red-Team Hardening (R2-P0-1, R2-P0-2, R2-P1-1)
//   - T7a (R2-P0-1): 3-reg LDM/STM + 2-op Post-Index LDP/STP fault atomicity
//                    AND clean non-faulting completion (incl. base writeback!)
//   - T7b (R2-P0-2): Unmapped cross-page SD & LD isolation + NON-CONTIGUOUS
//                    cross-page misaligned SD & LD (VA 0x50000->PA 0x80050000,
//                    VA 0x51000->PA 0x80070000 at 0x50FFE!) + Page-2 PMP deny!
//   - T7c (R2-P1-1): Paired LDP strict program-order fault priority
//                    (Load 0 slow fault beats Load 1 FP-off!).
// ============================================================================
void RunTest7Round2Hardening() {
  std::printf("[TEST 7] Round-2 Hardening (R2-P0-1 3-reg LDM/STM & PostIdx LDP/STP, R2-P0-2 Non-Contiguous Cross-Page SD/LD + PMP, R2-P1-1 Load0>Load1 Priority)\n");

  // --- T7a-1 (R2-P0-1): 3-reg LDM {x10,x11,x12} page-straddle atomicity ---
  {
    SparseRam ram; SetupSv48UserEnv(&ram); EmitTrapHandlerLogAndExit(&ram);
    ram.Write64(kGuestDataPa + 0xFF0ULL, 0x1111222233334444ULL);
    ram.Write64(kGuestDataPa + 0xFF8ULL, 0x5555666677778888ULL);
    RvAsm b(&ram, kResetPa);
    EmitPmpAndSv48Boot(b, (0x41ULL << 3) | 0x3ULL, kGuestCodeVa, 0ULL);
    b.Li64(2,  kGuestDataVa + 0xFF0ULL);
    b.Li64(10, 0xDEADBEEF00000010ULL);
    b.Li64(11, 0xDEADBEEF00000011ULL);
    b.Li64(12, 0xDEADBEEF00000012ULL);
    b.Mret();
    SimOpts opts; opts.load_pack = true;
    opts.extra_tpls.push_back({22, PackTplWord(6, 0, 0, false, false, false, false, false, true, true, false, 62, 3), 0x50, 4, PackLutDesc(PackBf16(8, 16, false, 0)), true, 1, 0x1C00ULL});
    ram.Write32(kGuestCodePa + 0x00, Guest4(0x50, 0, 2, 0));
    ram.Write32(kGuestCodePa + 0x04, Guest4(0xFF, 0, 0, 0));
    const SimRes r = RunCoreSim(&ram, opts);
    Check(r.halted, "T7a-1: 3-reg LDM fault halted");
    CheckEq(ram.Read64(kResultPa + 0),  13ULL, "T7a-1(R2-P0-1): 3-reg LDM mcause=13");
    CheckEq(ram.Read64(kResultPa + 16), kUnmapAfterVa, "T7a-1(R2-P0-1): 3-reg LDM mtval=0x51000");
    CheckEq(ram.Read64(kResultPa + 32), 0xDEADBEEF00000010ULL, "T7a-1(R2-P0-1): x10 untouched");
    CheckEq(ram.Read64(kResultPa + 40), 0xDEADBEEF00000011ULL, "T7a-1(R2-P0-1): x11 untouched");
  }

  // --- T7a-2 (R2-P0-1): 3-reg STM {x10,x11,x12} page-straddle atomicity ---
  {
    SparseRam ram; SetupSv48UserEnv(&ram); EmitTrapHandlerLogAndExit(&ram, false, true);
    ram.Write64(kGuestDataPa + 0xFF0ULL, 0x0123456789ABCDE0ULL);
    ram.Write64(kGuestDataPa + 0xFF8ULL, 0x0123456789ABCDE8ULL);
    RvAsm b(&ram, kResetPa);
    EmitPmpAndSv48Boot(b, (0x41ULL << 3) | 0x3ULL, kGuestCodeVa, 0ULL);
    b.Li64(2,  kGuestDataVa + 0xFF0ULL);
    b.Li64(10, 0xBAD5704E00000010ULL);
    b.Li64(11, 0xBAD5704E00000011ULL);
    b.Li64(12, 0xBAD5704E00000012ULL);
    b.Mret();
    SimOpts opts; opts.load_pack = true;
    opts.extra_tpls.push_back({24, PackTplWord(6, 0, 0, false, false, false, false, false, true, true, true, 62, 3), 0x51, 4, PackLutDesc(PackBf16(8, 16, false, 0)), true, 1, 0x1C00ULL});
    ram.Write32(kGuestCodePa + 0x00, Guest4(0x51, 0, 2, 0));
    ram.Write32(kGuestCodePa + 0x04, Guest4(0xFF, 0, 0, 0));
    const SimRes r = RunCoreSim(&ram, opts);
    Check(r.halted, "T7a-2: 3-reg STM fault halted");
    CheckEq(ram.Read64(kResultPa + 0), 15ULL, "T7a-2(R2-P0-1): 3-reg STM mcause=15");
    CheckEq(ram.Read64(kGuestDataPa + 0xFF0ULL), 0x0123456789ABCDE0ULL, "T7a-2(R2-P0-1): RAM[FF0] untouched");
    CheckEq(ram.Read64(kGuestDataPa + 0xFF8ULL), 0x0123456789ABCDE8ULL, "T7a-2(R2-P0-1): RAM[FF8] untouched");
  }

  // --- T7a-3 (R2-P0-1): 2-op Post-Index STP & LDP fault atomicity + clean non-faulting completion ---
  {
    // Post-index STP fault: [SD x10, SD x11, ADDI x2, x2, +16] -> zero RAM or x2 mutation!
    SparseRam ram; SetupSv48UserEnv(&ram); EmitTrapHandlerLogAndExit(&ram, false, true);
    ram.Write64(kGuestDataPa + 0xFF8ULL, 0x0123456789ABCDEFULL);
    RvAsm b(&ram, kResetPa);
    EmitPmpAndSv48Boot(b, (0x41ULL << 3) | 0x3ULL, kGuestCodeVa, 0ULL);
    b.Li64(2,  kGuestDataVa + 0xFF8ULL);
    b.Li64(10, 0xBAD5704E00000010ULL);
    b.Li64(11, 0xBAD5704E00000011ULL);
    b.Mret();
    SimOpts opts; opts.load_pack = true;
    opts.extra_tpls.push_back({24, PackTplWord(6, 0, 0, false, false, false, false, false, true, true, true, 62, 3, false, 0, false, (1u << 9)), 0x51, 4, PackLutDesc(PackBf16(8, 16, false, 0)), true, 1, 0x0C00ULL});
    ram.Write32(kGuestCodePa + 0x00, Guest4(0x51, 0, 2, 0));
    ram.Write32(kGuestCodePa + 0x04, Guest4(0xFF, 0, 0, 0));
    const SimRes r = RunCoreSim(&ram, opts);
    Check(r.halted, "T7a-3a: post-idx STP fault halted");
    CheckEq(ram.Read64(kResultPa + 0), 15ULL, "T7a-3a(R2-P0-1): post-idx STP mcause=15");
    CheckEq(ram.Read64(kResultPa + 24), kGuestDataVa + 0xFF8ULL, "T7a-3a(R2-P0-1): base x2 untouched");
    CheckEq(ram.Read64(kGuestDataPa + 0xFF8ULL), 0x0123456789ABCDEFULL, "T7a-3a(R2-P0-1): RAM[FF8] untouched");
  }
  {
    // Clean non-faulting 3-reg STM + 3-reg LDM + post-index STP + post-index LDP!
    SparseRam ram; SetupSv48UserEnv(&ram); EmitTrapHandlerLogAndExit(&ram, true, false);
    RvAsm b(&ram, kResetPa);
    EmitPmpAndSv48Boot(b, (0x41ULL << 3) | 0x3ULL, kGuestCodeVa, 0ULL);
    b.Li64(2,  kGuestDataVa + 0x40ULL);
    b.Li64(10, 0xAAA1111122223333ULL);
    b.Li64(11, 0xBBB4444455556666ULL);
    b.Li64(12, 0xCCC7777788889999ULL);
    b.Mret();
    SimOpts opts; opts.load_pack = true;
    // op 0x51: 3-reg STM {x10,x11,x12} + post-idx (+24!)
    opts.extra_tpls.push_back({24, PackTplWord(6, 0, 0, false, false, false, false, false, true, true, true,  62, 3, false, 0, false, (1u << 9)), 0x51, 4, PackLutDesc(PackBf16(8, 16, false, 0)), true, 1, 0x1C00ULL});
    // op 0x50: 3-reg LDM {x10,x11,x12} + post-idx (+24!)
    opts.extra_tpls.push_back({22, PackTplWord(6, 0, 0, false, false, false, false, false, true, true, false, 62, 3, false, 0, false, (1u << 9)), 0x50, 4, PackLutDesc(PackBf16(8, 16, false, 0)), true, 1, 0x1C00ULL});
    uint64_t pc = kGuestCodePa;
    ram.Write32(pc, Guest4(0x51, 0, 2, 0));     pc += 4;  // STM {x10..x12}, [x2]! -> x2 += 24
    ram.Write32(pc, Guest4(0x10, 10, 0, 0));    pc += 4;  // clear x10..x12
    ram.Write32(pc, Guest4(0x10, 11, 0, 0));    pc += 4;
    ram.Write32(pc, Guest4(0x10, 12, 0, 0));    pc += 4;
    ram.Write32(pc, Guest4(0x10, 2,  2, 0xE8)); pc += 4;  // x2 -= 24 (sign-ext -24 = 0xE8)
    ram.Write32(pc, Guest4(0x50, 0,  2, 0));    pc += 4;  // LDM {x10..x12}, [x2]! -> x2 += 24
    ram.Write32(pc, Guest4(0xFF, 0,  0, 0));    pc += 4;
    const SimRes r = RunCoreSim(&ram, opts);
    Check(r.halted, "T7a-3b: clean post-idx 3-reg STM/LDM halted");
    CheckEq(ram.Read64(kResultPa + 0),  8ULL, "T7a-3b(R2-P0-1): clean ECALL exit");
    CheckEq(ram.Read64(kResultPa + 24), kGuestDataVa + 0x58ULL, "T7a-3b(R2-P0-1): base x2 post-incremented +24");
    CheckEq(ram.Read64(kResultPa + 32), 0xAAA1111122223333ULL, "T7a-3b(R2-P0-1): x10 reloaded");
    CheckEq(ram.Read64(kResultPa + 40), 0xBBB4444455556666ULL, "T7a-3b(R2-P0-1): x11 reloaded");
    CheckEq(ram.Read64(kResultPa + 48), 0xCCC7777788889999ULL, "T7a-3b(R2-P0-1): x12 reloaded");
  }

  // --- T7b-1 & T7b-2 (R2-P0-2): Unmapped Cross-Page Misaligned SD & LD Isolation ---
  for (int is_st = 0; is_st < 2; ++is_st) {
    SparseRam ram; SetupSv48UserEnv(&ram, false); EmitTrapHandlerLogAndExit(&ram, false, true);
    ram.Write64(kGuestDataPa + 0xFF8ULL,  0x0123456789ABCDE8ULL);
    ram.Write64(kGuestDataPa + 0x1000ULL, 0x5E4714E100000000ULL);
    RvAsm b(&ram, kResetPa);
    EmitPmpAndSv48Boot(b, 0ULL, kNativeFnVa, 0ULL);
    b.Li64(5,  kGuestDataVa + 0xFFEULL);
    b.Li64(10, 0xBAD5704E99887766ULL);
    b.Mret();
    RvAsm u(&ram, kNativeFnPa);
    if (is_st) u.Sd(10, 5, 0);
    else       u.Ld(10, 5, 0);
    u.Ecall();
    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted, is_st ? "T7b-1: cross-page SD fault halted" : "T7b-2: cross-page LD fault halted");
    CheckEq(ram.Read64(kResultPa + 0),  is_st ? 15ULL : 13ULL, is_st ? "T7b-1(R2-P0-2): cross-page SD mcause=15" : "T7b-2(R2-P0-2): cross-page LD mcause=13");
    CheckEq(ram.Read64(kResultPa + 16), kUnmapAfterVa, is_st ? "T7b-1(R2-P0-2): SD mtval=0x51000" : "T7b-2(R2-P0-2): LD mtval=0x51000");
    CheckEq(ram.Read64(kGuestDataPa + 0xFF8ULL),  0x0123456789ABCDE8ULL, "T7b(R2-P0-2): Page 0 RAM untouched");
    CheckEq(ram.Read64(kGuestDataPa + 0x1000ULL), 0x5E4714E100000000ULL, "T7b(R2-P0-2): unmapped PA0+8 untouched");
    if (!is_st) CheckEq(ram.Read64(kResultPa + 32), 0xBAD5704E99887766ULL, "T7b-2(R2-P0-2): x10 untouched on cross-page LD fault");
  }

  // --- T7b-3 (R2-P0-2): Non-Contiguous Cross-Page Misaligned SD AND LD! ---
  // Map VA 0x50000 -> PA 0x80050000, VA 0x51000 -> PA 0x80070000 (NON-CONTIGUOUS!).
  // Leave PA 0x80051000 seeded with poison 0x5E4714E1DEADBEEFULL to prove Beat 1 hits PA 0x80070000!
  {
    SparseRam ram; SetupSv48UserEnv(&ram, false);
    MapSv48(&ram, false, kUnmapAfterVa, kNonContigPa, RV_V|RV_R|RV_W|RV_U|RV_A|RV_D);
    EmitTrapHandlerLogAndExit(&ram, false, true);
    ram.Write64(kGuestDataPa + 0xFF8ULL,  0xAAAABBBBCCCCDDDDULL);
    ram.Write64(kGuestDataPa + 0x1000ULL, 0x5E4714E1DEADBEEFULL);  // Physical adjacent page (NOT mapped!)
    ram.Write64(kNonContigPa + 0x000ULL,  0xEEEE000000000000ULL);  // Mapped non-contiguous Page 2!
    RvAsm b(&ram, kResetPa);
    EmitPmpAndSv48Boot(b, 0ULL, kNativeFnVa, 0ULL);
    b.Li64(5, 0x1122334455667788ULL);
    b.Li64(6, kGuestDataVa + 0xFFEULL);  // Cross-page 8B: 2B @ VA 0x50FFE (PA 0x80050FFE), 6B @ VA 0x51000 (PA 0x80070000)
    b.Li64(7, kGuestDataVa + 0xFF8ULL);
    b.Li64(8, kUnmapAfterVa);
    b.Mret();
    RvAsm u(&ram, kNativeFnPa);
    u.Sd(5,  6, 0);   // Non-contiguous cross-page SD!
    u.Ld(10, 6, 0);   // Non-contiguous cross-page LD -> MUST read 0x1122334455667788!
    u.Ld(11, 7, 0);   // Verify Page 0 DW == 0x7788BBBBCCCCDDDD!
    u.Ld(12, 8, 0);   // Verify Page 1 DW == 0xEEEE112233445566!
    u.Ecall();
    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted, "T7b-3: non-contiguous cross-page SD+LD halted");
    CheckEq(ram.Read64(kResultPa + 0),  8ULL, "T7b-3(R2-P0-2): clean ECALL exit");
    CheckEq(ram.Read64(kResultPa + 32), 0x1122334455667788ULL, "T7b-3(R2-P0-2): non-contiguous cross-page LD stitched PA0+PA1 exact!");
    CheckEq(ram.Read64(kResultPa + 40), 0x7788BBBBCCCCDDDDULL, "T7b-3(R2-P0-2): Page 0 low 2B written & other 6B preserved");
    CheckEq(ram.Read64(kResultPa + 48), 0xEEEE112233445566ULL, "T7b-3(R2-P0-2): Page 1 (PA 0x80070000) high 6B written & top 2B preserved");
    CheckEq(ram.Read64(kGuestDataPa + 0xFF8ULL),  0x7788BBBBCCCCDDDDULL, "T7b-3(R2-P0-2): RAM[0x80050FF8] flushed exact");
    CheckEq(ram.Read64(kNonContigPa + 0x000ULL),  0xEEEE112233445566ULL, "T7b-3(R2-P0-2): RAM[0x80070000] flushed exact");
    CheckEq(ram.Read64(kGuestDataPa + 0x1000ULL), 0x5E4714E1DEADBEEFULL, "T7b-3(R2-P0-2): unmapped adjacent PA 0x80051000 100% UNTOUCHED!");
  }

  // --- T7b-4 (R2-P0-2): Non-Contiguous Cross-Page Page-2 PMP Deny (SD -> cause 7, LD -> cause 5) ---
  for (int is_st = 0; is_st < 2; ++is_st) {
    SparseRam ram; SetupSv48UserEnv(&ram, false);
    MapSv48(&ram, false, kUnmapAfterVa, kNonContigPa, RV_V|RV_R|RV_W|RV_U|RV_A|RV_D);
    EmitTrapHandlerLogAndExit(&ram, false, true);
    ram.Write64(kGuestDataPa + 0xFF8ULL, 0x0123456789ABCDEFULL);
    ram.Write64(kNonContigPa + 0x000ULL, 0xFEDCBA9876543210ULL);
    RvAsm b(&ram, kResetPa);
    // TOR PMP: pmp0 [0, 0x80070000): RWX; pmp1 [0x80070000, 0x80071000): R-only (for SD) or 0 (for LD); pmp2 [0x80071000, 0x90000000): RWX
    b.Li64(5, kNonContigPa >> 2);             b.Csrrw(0, CSR_PMPADDR0, 5);
    b.Li64(5, (kNonContigPa + 0x1000ULL) >> 2); b.Csrrw(0, CSR_PMPADDR1, 5);
    b.Li64(5, 0x90000000ULL >> 2);            b.Csrrw(0, CSR_PMPADDR2, 5);
    b.Li64(5, is_st ? 0x000F090FULL : 0x000F080FULL); b.Csrrw(0, CSR_PMPCFG0, 5);
    EmitPmpAndSv48Boot(b, 0ULL, kNativeFnVa, 0ULL, /*custom_pmp=*/true);
    b.Li64(5,  kGuestDataVa + 0xFFEULL);
    b.Li64(10, 0xBAD5704E11223344ULL);
    b.Mret();
    RvAsm u(&ram, kNativeFnPa);
    if (is_st) u.Sd(10, 5, 0);
    else       u.Ld(10, 5, 0);
    u.Ecall();
    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted, is_st ? "T7b-4-st: cross-page Page-2 PMP deny halted" : "T7b-4-ld: cross-page Page-2 PMP deny halted");
    CheckEq(ram.Read64(kResultPa + 0),  is_st ? 7ULL : 5ULL, is_st ? "T7b-4(R2-P0-2): Page-2 PMP deny SD mcause=7" : "T7b-4(R2-P0-2): Page-2 PMP deny LD mcause=5");
    CheckEq(ram.Read64(kResultPa + 16), kUnmapAfterVa, "T7b-4(R2-P0-2): Page-2 PMP deny mtval=0x51000");
    CheckEq(ram.Read64(kGuestDataPa + 0xFF8ULL), 0x0123456789ABCDEFULL, "T7b-4(R2-P0-2): Page 0 RAM untouched");
    CheckEq(ram.Read64(kNonContigPa + 0x000ULL), 0xFEDCBA9876543210ULL, "T7b-4(R2-P0-2): Page 1 RAM untouched");
  }

  // --- T7c (R2-P1-1): Paired LDP Load 0 Slow Fault Beats Load 1 FP-Off! ---
  {
    SparseRam ram; SetupSv48UserEnv(&ram, false); EmitTrapHandlerLogAndExit(&ram);
    RvAsm b(&ram, kResetPa);
    EmitPmpAndSv48Boot(b, (0x41ULL << 3) | 0x3ULL, kGuestCodeVa, 0ULL, /*custom_pmp=*/false, /*fp_off=*/true);
    b.Li64(5, kUnmapAfterVa);   // Load 0: UNMAPPED (slow PTW -> cause=13)
    b.Li64(6, kGuestDataVa);    // Load 1: FLD f0 with FS=Off (would be cause=2 if not gated!)
    b.Mret();
    SimOpts opts; opts.load_pack = true;
    opts.extra_tpls.push_back({26, PackTplWord(10, 0, 1, true, true,  true, false, false, false, false, false, 0, 3, false, 0, false, 0u), 0x55, 4, PackLutDesc(PackBf16(8, 16, false, 0)), true, 3, (1ULL << 20)});
    opts.extra_tpls.push_back({27, PackTplWord(10, 1, 2, true, false, true, false, false, false, false, false, 0x10, 3, false, 0, false, 0u), 0, 0, 0});
    ram.Write32(kGuestCodePa + 0x00, Guest4(0x55, 10, 5, 6));
    ram.Write32(kGuestCodePa + 0x04, Guest4(0xFF, 0, 0, 0));
    const SimRes r = RunCoreSim(&ram, opts);
    Check(r.halted, "T7c: paired LDP Load0>Load1 halted");
    CheckEq(ram.Read64(kResultPa + 0),  13ULL, "T7c(R2-P1-1): Load 0 fault (cause=13) beat Load 1 FP-off (cause=2)!");
    CheckEq(ram.Read64(kResultPa + 8),  kGuestCodeVa, "T7c(R2-P1-1): exact mepc == kGuestCodeVa (NOT +2!)");
    CheckEq(ram.Read64(kResultPa + 16), kUnmapAfterVa, "T7c(R2-P1-1): exact mtval == 0x51000");
  }
}

// ============================================================================
// TEST 8: Round-3 Split-Granule Hardening (mcfg_mmu = 0x9: 16K HS / 4K VS & G)
//   - T8a (R3-P0-1): 4K VU guest cross-page SD/LD into unmapped GVA 0x51000
//                    AND non-contiguous HPA 0x80070000 (host HPA 0x80051000 safe)
//   - T8b (R3-P0-2): Bare U-mode pmp_uc sibling 4K page SD/LD/FETCH PMP deny
// ============================================================================
static void MapSv39_4K_R3(SparseRam* ram, uint64_t root_pa, uint64_t l1_pa, uint64_t l0_pa,
                          uint64_t va, uint64_t leaf_pa, uint64_t flags,
                          uint64_t l1_pte_pa = 0ULL, uint64_t l0_pte_pa = 0ULL) {
  const uint64_t vpn2 = (va >> 30) & 0x1FFULL;
  const uint64_t vpn1 = (va >> 21) & 0x1FFULL;
  const uint64_t vpn0 = (va >> 12) & 0x1FFULL;
  ram->Write64(root_pa + vpn2 * 8ULL, MakeRvPte(l1_pte_pa ? l1_pte_pa : l1_pa, RV_V));
  ram->Write64(l1_pa   + vpn1 * 8ULL, MakeRvPte(l0_pte_pa ? l0_pte_pa : l0_pa, RV_V));
  ram->Write64(l0_pa   + vpn0 * 8ULL, MakeRvPte(leaf_pa, flags));
}

void RunTest8Round3SplitGranule() {
  std::printf("[TEST 8] Round-3 Split-Granule Hardening (mcfg_mmu=0x9: R3-P0-1 VU Cross-Page SD/LD, R3-P0-2 pmp_uc Sibling 4K SD/LD/FETCH)\n");

  constexpr uint64_t kR3GRoot   = 0x80140000ULL;
  constexpr uint64_t kR3GL1     = 0x80144000ULL;
  constexpr uint64_t kR3GL0     = 0x80148000ULL;
  constexpr uint64_t kR3VsRootH = 0x80150000ULL;
  constexpr uint64_t kR3VsL1H   = 0x80151000ULL;
  constexpr uint64_t kR3VsL0H   = 0x80152000ULL;
  constexpr uint64_t kR3VsRootG = 0x00020000ULL;
  constexpr uint64_t kR3VsL1G   = 0x00021000ULL;
  constexpr uint64_t kR3VsL0G   = 0x00022000ULL;
  constexpr uint64_t kHostSec   = 0x5EC4E700CAFEBABEULL;

  // --- T8a-1/2 (R3-P0-1): VU 4K guest SD/LD @ 0x50FFE crossing into UNMAPPED 0x51000 under mcfg_mmu=0x9 ---
  for (int is_ld = 0; is_ld < 2; ++is_ld) {
    SparseRam ram;
    const uint64_t G_RWX = RV_V|RV_R|RV_W|RV_X|RV_U|RV_A|RV_D;
    const uint64_t G_RW  = RV_V|RV_R|RV_W|RV_U|RV_A|RV_D;
    MapSv39_4K_R3(&ram, kR3GRoot, kR3GL1, kR3GL0, kR3VsRootG,   kR3VsRootH,   G_RW);
    MapSv39_4K_R3(&ram, kR3GRoot, kR3GL1, kR3GL0, kR3VsL1G,     kR3VsL1H,     G_RW);
    MapSv39_4K_R3(&ram, kR3GRoot, kR3GL1, kR3GL0, kR3VsL0G,     kR3VsL0H,     G_RW);
    MapSv39_4K_R3(&ram, kR3GRoot, kR3GL1, kR3GL0, kNativeFnVa,  kNativeFnPa,  G_RWX);
    MapSv39_4K_R3(&ram, kR3GRoot, kR3GL1, kR3GL0, kGuestDataVa, kGuestDataPa, G_RW);
    MapSv39_4K_R3(&ram, kR3VsRootH, kR3VsL1H, kR3VsL0H, kNativeFnVa,  kNativeFnVa,  RV_V|RV_R|RV_X|RV_U|RV_A|RV_D, kR3VsL1G, kR3VsL0G);
    MapSv39_4K_R3(&ram, kR3VsRootH, kR3VsL1H, kR3VsL0H, kGuestDataVa, kGuestDataVa, RV_V|RV_R|RV_W|RV_U|RV_A|RV_D, kR3VsL1G, kR3VsL0G);
    EmitTrapHandlerLogAndExit(&ram, false, true);
    ram.Write64(kGuestDataPa + 0xFF8ULL,  0x0706050403020100ULL);
    ram.Write64(kGuestDataPa + 0x1000ULL, kHostSec);

    RvAsm b(&ram, kResetPa);
    b.Li64(5, 0x3FFFFFFFFFFFFFULL); b.Csrrw(0, CSR_PMPADDR0, 5);
    b.Li32(5, 0x1Fu);               b.Csrrw(0, CSR_PMPCFG0, 5);
    b.Li32(5, static_cast<uint32_t>(kTrapMPa)); b.Csrrw(0, CSR_MTVEC, 5);
    b.Li64(5, 0x9ULL);              b.Csrrw(0, CSR_MCFG_MMU, 5);  // split=1, hs=16K, vs=4K, g=4K
    b.Csrrw(0, CSR_SATP, 0);
    b.Li64(5, (8ULL << 60) | (kR3GRoot >> 12));   b.Csrrw(0, CSR_HGATP, 5);
    b.Li64(5, (8ULL << 60) | (kR3VsRootG >> 12)); b.Csrrw(0, CSR_VSATP, 5);
    b.SfenceVma();
    b.Li64(5, kNativeFnVa); b.Csrrw(0, CSR_MEPC, 5);
    b.Li64(5, (1ULL << 39) | (3ULL << 13) | (3ULL << 9));  // MPV=1, MPP=0 (VU-mode)
    b.Csrrw(0, CSR_MSTATUS, 5);
    b.Li64(5, kGuestDataVa + 0xFC0ULL);
    b.Li64(10, 0xDEADBEEF00000010ULL);
    b.Mret();

    RvAsm u(&ram, kNativeFnPa);
    if (!is_ld) {
      u.Li64(8, 0xBAD5704E11223344ULL);
      u.Sd(8, 5, 0x3E);
    } else {
      u.Ld(10, 5, 0x3E);
    }
    u.Ecall();

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted, is_ld ? "T8a-2: VU split cross-page LD halted" : "T8a-1: VU split cross-page SD halted");
    CheckEq(ram.Read64(kResultPa + 0),  is_ld ? 13ULL : 15ULL, is_ld ? "T8a-2(R3-P0-1): VU split LD mcause=13" : "T8a-1(R3-P0-1): VU split SD mcause=15");
    CheckEq(ram.Read64(kResultPa + 16), kUnmapAfterVa, "T8a(R3-P0-1): exact mtval=0x51000");
    CheckEq(ram.Read64(kGuestDataPa + 0xFF8ULL),  0x0706050403020100ULL, "T8a(R3-P0-1): guest Page 0 untouched");
    CheckEq(ram.Read64(kGuestDataPa + 0x1000ULL), kHostSec,              "T8a(R3-P0-1): adjacent host HPA 0x80051000 untouched");
    if (is_ld) CheckEq(ram.Read64(kResultPa + 32), 0xDEADBEEF00000010ULL, "T8a-2(R3-P0-1): x10 untouched on VU LD fault");
  }

  // --- T8a-3 (R3-P0-1): VU 4K guest non-contiguous cross-page SD + LD under mcfg_mmu=0x9 ---
  {
    SparseRam ram;
    const uint64_t G_RWX = RV_V|RV_R|RV_W|RV_X|RV_U|RV_A|RV_D;
    const uint64_t G_RW  = RV_V|RV_R|RV_W|RV_U|RV_A|RV_D;
    MapSv39_4K_R3(&ram, kR3GRoot, kR3GL1, kR3GL0, kR3VsRootG,    kR3VsRootH,   G_RW);
    MapSv39_4K_R3(&ram, kR3GRoot, kR3GL1, kR3GL0, kR3VsL1G,      kR3VsL1H,     G_RW);
    MapSv39_4K_R3(&ram, kR3GRoot, kR3GL1, kR3GL0, kR3VsL0G,      kR3VsL0H,     G_RW);
    MapSv39_4K_R3(&ram, kR3GRoot, kR3GL1, kR3GL0, kNativeFnVa,   kNativeFnPa,  G_RWX);
    MapSv39_4K_R3(&ram, kR3GRoot, kR3GL1, kR3GL0, kGuestDataVa,  kGuestDataPa, G_RW);
    MapSv39_4K_R3(&ram, kR3GRoot, kR3GL1, kR3GL0, kUnmapAfterVa, kNonContigPa, G_RW);  // Non-contiguous HPA!
    MapSv39_4K_R3(&ram, kR3VsRootH, kR3VsL1H, kR3VsL0H, kNativeFnVa,   kNativeFnVa,   RV_V|RV_R|RV_X|RV_U|RV_A|RV_D, kR3VsL1G, kR3VsL0G);
    MapSv39_4K_R3(&ram, kR3VsRootH, kR3VsL1H, kR3VsL0H, kGuestDataVa,  kGuestDataVa,  RV_V|RV_R|RV_W|RV_U|RV_A|RV_D, kR3VsL1G, kR3VsL0G);
    MapSv39_4K_R3(&ram, kR3VsRootH, kR3VsL1H, kR3VsL0H, kUnmapAfterVa, kUnmapAfterVa, RV_V|RV_R|RV_W|RV_U|RV_A|RV_D, kR3VsL1G, kR3VsL0G);
    EmitTrapHandlerLogAndExit(&ram, false, true);
    ram.Write64(kGuestDataPa + 0xFF8ULL,  0xAAAABBBBCCCCDDDDULL);
    ram.Write64(kGuestDataPa + 0x1000ULL, kHostSec);
    ram.Write64(kNonContigPa + 0x000ULL,  0xEEEE000000000000ULL);

    RvAsm b(&ram, kResetPa);
    b.Li64(5, 0x3FFFFFFFFFFFFFULL); b.Csrrw(0, CSR_PMPADDR0, 5);
    b.Li32(5, 0x1Fu);               b.Csrrw(0, CSR_PMPCFG0, 5);
    b.Li32(5, static_cast<uint32_t>(kTrapMPa)); b.Csrrw(0, CSR_MTVEC, 5);
    b.Li64(5, 0x9ULL);              b.Csrrw(0, CSR_MCFG_MMU, 5);
    b.Csrrw(0, CSR_SATP, 0);
    b.Li64(5, (8ULL << 60) | (kR3GRoot >> 12));   b.Csrrw(0, CSR_HGATP, 5);
    b.Li64(5, (8ULL << 60) | (kR3VsRootG >> 12)); b.Csrrw(0, CSR_VSATP, 5);
    b.SfenceVma();
    b.Li64(5, kNativeFnVa); b.Csrrw(0, CSR_MEPC, 5);
    b.Li64(5, (1ULL << 39) | (3ULL << 13) | (3ULL << 9));
    b.Csrrw(0, CSR_MSTATUS, 5);
    b.Li64(5, 0x1122334455667788ULL);
    b.Li64(6, kGuestDataVa + 0xFFEULL);
    b.Mret();

    RvAsm u(&ram, kNativeFnPa);
    u.Sd(5,  6, 0);
    u.Ld(10, 6, 0);
    u.Ecall();

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    Check(r.halted, "T8a-3: VU split non-contiguous SD+LD halted");
    CheckEq(ram.Read64(kResultPa + 0),  8ULL, "T8a-3(R3-P0-1): clean VU ECALL");
    CheckEq(ram.Read64(kResultPa + 32), 0x1122334455667788ULL, "T8a-3(R3-P0-1): VU non-contiguous stitched LD exact");
    CheckEq(ram.Read64(kGuestDataPa + 0xFF8ULL),  0x7788BBBBCCCCDDDDULL, "T8a-3(R3-P0-1): HPA0 low 2B written exact");
    CheckEq(ram.Read64(kNonContigPa + 0x000ULL),  0xEEEE112233445566ULL, "T8a-3(R3-P0-1): HPA1 (0x80070000) high 6B written exact");
    CheckEq(ram.Read64(kGuestDataPa + 0x1000ULL), kHostSec,              "T8a-3(R3-P0-1): unmapped adjacent HPA 0x80051000 untouched");
  }

  // --- T8b-1/2/3 (R3-P0-2): Bare U-mode pmp_uc sibling 4K page SD / LD / FETCH under mcfg_mmu=0x9 ---
  for (int kind = 0; kind < 3; ++kind) {
    // kind: 0=SD(cause=7), 1=LD(cause=5), 2=FETCH(cause=1)
    SparseRam ram;
    EmitTrapHandlerLogAndExit(&ram, false, true);
    constexpr uint64_t kProt = 0x5EC4E7AA55BBCCDDULL;
    ram.Write64(kGuestDataPa,             0x1111222233334444ULL);
    ram.Write64(kGuestDataPa + 0x1000ULL, kProt);
    if (kind == 2) {
      // Place ADDI x0, x0, 0 (NOP) at 0x80050FFC -> falls through to PMP-denied 0x80051000!
      ram.Write32(kGuestDataPa + 0xFFCu,  0x00000013u);
      ram.Write32(kGuestDataPa + 0x1000u, 0x00100513u);  // ADDI x10, x0, 1 (MUST NOT execute!)
      ram.Write32(kGuestDataPa + 0x1004u, 0x00000073u);  // ECALL
    }

    RvAsm b(&ram, kResetPa);
    b.Li64(5, (kGuestDataPa + 0x1000ULL) >> 2); b.Csrrw(0, CSR_PMPADDR0, 5);  // [0, 0x80051000): RWX
    b.Li64(5, (kGuestDataPa + 0x2000ULL) >> 2); b.Csrrw(0, CSR_PMPADDR1, 5);  // [0x80051000, 0x80052000): NO R/W/X
    b.Li64(5, 0x90000000ULL >> 2);              b.Csrrw(0, CSR_PMPADDR2, 5);  // [0x80052000, 0x90000000): RWX
    b.Li64(5, 0x000F080FULL);                   b.Csrrw(0, CSR_PMPCFG0, 5);
    b.Li32(5, static_cast<uint32_t>(kTrapMPa)); b.Csrrw(0, CSR_MTVEC, 5);
    b.Li64(5, 0x9ULL);                          b.Csrrw(0, CSR_MCFG_MMU, 5);  // split=1, hs=16K, pmp=4K
    b.Csrrw(0, CSR_SATP, 0);
    b.SfenceVma();
    b.Li64(5, (kind == 2) ? (kGuestDataPa + 0xFFCu) : kNativeFnPa);
    b.Csrrw(0, CSR_MEPC, 5);
    b.Li64(5, (3ULL << 13) | (3ULL << 9));  // MPP=U
    b.Csrrw(0, CSR_MSTATUS, 5);
    b.Li64(5, kGuestDataPa);
    b.Li64(6, kGuestDataPa + 0x1000ULL);
    b.Li64(10, 0xDEADBEEF00000010ULL);
    b.Mret();

    if (kind != 2) {
      RvAsm u(&ram, kNativeFnPa);
      if (kind == 0) {
        u.Li64(8, 0xAAAA111122223333ULL);
        u.Sd(8, 5, 0);   // Warm pmp_uc with allowed 4K page 0x80050000
        u.Li64(9, 0xBAD5704E99999999ULL);
        u.Sd(9, 6, 0);   // Sibling 4K page 0x80051000 -> MUST trap mcause=7!
      } else {
        u.Ld(8,  5, 0);  // Warm pmp_uc with allowed 4K page 0x80050000
        u.Ld(10, 6, 0);  // Sibling 4K page 0x80051000 -> MUST trap mcause=5!
      }
      u.Ecall();
    }

    const SimRes r = RunCoreSim(&ram, SimOpts{});
    const uint64_t exp_c = (kind == 0) ? 7ULL : ((kind == 1) ? 5ULL : 1ULL);
    Check(r.halted, (kind == 0) ? "T8b-1: split pmp_uc SD halted" : ((kind == 1) ? "T8b-2: split pmp_uc LD halted" : "T8b-3: split pmp_uc FETCH halted"));
    CheckEq(ram.Read64(kResultPa + 0),  exp_c, "T8b(R3-P0-2): sibling 4K page PMP deny cause exact");
    CheckEq(ram.Read64(kResultPa + 16), kGuestDataPa + 0x1000ULL, "T8b(R3-P0-2): exact mtval=0x80051000");
    if (kind == 0) CheckEq(ram.Read64(kGuestDataPa + 0x1000ULL), kProt, "T8b-1(R3-P0-2): protected sibling 4K RAM untouched");
    if (kind != 0) CheckEq(ram.Read64(kResultPa + 32), 0xDEADBEEF00000010ULL, "T8b-2/3(R3-P0-2): x10 untouched on PMP deny");
  }
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::printf("=== W4 Chimera-Omni v3.1 Phase 4B Full-Core Superset Backend Verification ===\n");
  RunTest1CallNativeAndSwap();
  RunTest2DualFlags();
  RunTest3AluAndCsaAgu();
  RunTest4PairedLsuAndWcb();
  RunTest5PerUopZtso();
  RunTest6RedTeamHardening();
  RunTest7Round2Hardening();
  RunTest8Round3SplitGranule();
  std::printf("=== SUMMARY: pass=%d fail=%d parity=0x%016llx ===\n",
              g_pass, g_fail, static_cast<unsigned long long>(g_parity));
  return (g_fail == 0) ? 0 : 1;
}
