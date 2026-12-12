// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w26_nc_cluster_closure.cpp
// Wave 26 Track 2A Directed Silicon-Closure Suite on LIVE 2C/2B w4_cluster_top:
//   1. P0 Extension: L2 Multi-Beat Dirty Writeback Burst Clamp across EVERY
//      phase (before_offer, aw_held, w0..w7_wlast, wait_b, wait_b_err) +
//      second dirty line Y (same-bank & cross-bank): zero AXI4 VALID withdrawal,
//      zero stale OLD readback, exact beat accounting.
//   2. P1-L2-03(a)+(b): 2-line same-bank failure escalating to wb_poison_all_q
//      (with sentinel_en=0), blocking cached/NC/SBA reads to a 3rd Bank-0 line
//      while healthy peer Bank-1 continues returning NEW with zero collateral kills.
//   3. P1-L2-03(c)+(d): Concurrent NC + SBA quarantine lookup across banks AND
//      quarantine arriving mid-wait-R for both NC and SBA (zero stale OLD leak).
//   4. P1-L2-03(e)+(f) & P1-L2-05: SBA MMIO access & exception reporting,
//      AXI response hygiene (SLVERR/DECERR vs RID/BID/RLAST distinct counters
//      read back via live SBA MMIO), and bounded completion under finite stalls.
// ============================================================================

#include <verilated.h>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <functional>
#include <memory>
#include <string>
#include <tuple>
#include <vector>

#include "Vw4_cluster_top.h"
#include "Vw4_cluster_top___024root.h"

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

constexpr uint64_t kRamBase      = 0x80000000ULL;
constexpr size_t   kRamSize      = 2u * 1024u * 1024u;
constexpr uint64_t kCsrBase      = 0x10020000ULL;
constexpr uint64_t kMail0        = kCsrBase + 0x60ULL;
constexpr uint64_t kMail1        = kCsrBase + 0x68ULL;
constexpr uint64_t kMail2        = kCsrBase + 0x70ULL;
constexpr uint64_t kAxiSlvErrCsr = kCsrBase + 0x80ULL;
constexpr uint64_t kAxiPrtErrCsr = kCsrBase + 0x88ULL;
constexpr uint64_t kPlicPending0 = 0x0C001000ULL;
constexpr uint64_t kUnmappedMmio = 0x10050000ULL;

constexpr uint64_t kPtL2         = 0x80019000ULL; // Bank 1!
constexpr uint64_t kPtL1         = 0x8001B000ULL; // Bank 1!
constexpr uint64_t kPtL0         = 0x8001D000ULL; // Bank 1 (even 64B slots)!
constexpr uint64_t kNcPage       = 0x80021000ULL;
constexpr uint64_t kIoPage       = 0x80022000ULL;
constexpr uint64_t kSyncPage     = 0x80023000ULL; // Bank 1! (0x80023000 -> bank 1)
constexpr uint64_t kDataPage0    = 0x80041000ULL; // WB cached PA
constexpr uint64_t kDataPage1    = 0x80042000ULL; // WB cached PA
constexpr uint64_t kNcAlias0     = 0x80061000ULL; // Sv39 NC alias -> PA 0x80041000
constexpr uint64_t kNcAlias1     = 0x80062000ULL; // Sv39 NC alias -> PA 0x80042000

constexpr uint64_t kPteV      = 1ULL << 0;
constexpr uint64_t kPteR      = 1ULL << 1;
constexpr uint64_t kPteW      = 1ULL << 2;
constexpr uint64_t kPteX      = 1ULL << 3;
constexpr uint64_t kPteA      = 1ULL << 6;
constexpr uint64_t kPteD      = 1ULL << 7;
constexpr uint64_t kPtePbmtNc = 1ULL << 61;
constexpr uint64_t kPtePbmtIo = 2ULL << 61;

constexpr uint32_t kCsrMstatus  = 0x300;
constexpr uint32_t kCsrMtvec    = 0x305;
constexpr uint32_t kCsrMenvcfg  = 0x30A;
constexpr uint32_t kCsrMepc     = 0x341;
constexpr uint32_t kCsrMcause   = 0x342;
constexpr uint32_t kCsrPmpcfg0  = 0x3A0;
constexpr uint32_t kCsrPmpaddr0 = 0x3B0;
constexpr uint32_t kCsrSatp     = 0x180;
constexpr uint32_t kCsrMhartid  = 0xF14;

constexpr uint32_t X0=0, T0=5, T1=6, T2=7, S0=8, S1=9, A0=10, A1=11, S2=18, S4=20, S5=21;

static uint64_t MakePte(uint64_t pa, uint64_t flags) {
  return ((pa >> 12) << 10) | flags;
}

static unsigned ClusterBank2(uint64_t pa) {
  return static_cast<unsigned>(((pa >> 6) ^ (pa >> 12) ^ (pa >> 18)) & 1ULL);
}

static uint64_t EvictBase(uint64_t pa) {
  // Preserve bit 18 and bits [12:6] so all 8 stride-0x2000 lines hit the EXACT
  // same L1D set, L2 set, and L2 bank (0x80100000..0x8015FFFF < 2 MiB RAM).
  return 0x80100000ULL | (pa & 0x00041FC0ULL);
}

using Line64 = std::array<uint64_t, 8>;

static Line64 MakeLine(uint64_t seed) {
  Line64 l{};
  for (unsigned i = 0; i < 8; ++i)
    l[i] = (seed << 32) | (0xA5000000ULL + (i * 0x01010101ULL) + (seed & 0xFFFFULL));
  return l;
}

struct RvBuf {
  std::vector<uint8_t>* ram;
  uint64_t pc;
  bool bank1_only = false;
  void WRaw(uint32_t insn) {
    size_t off = static_cast<size_t>(pc - kRamBase);
    std::memcpy(&(*ram)[off], &insn, 4);
    pc += 4;
  }
  void EnsureSpace(unsigned insns) {
    if (!bank1_only) return;
    if ((pc & 63ULL) + static_cast<uint64_t>(insns) * 4ULL > 60ULL) {
      uint64_t next = (pc + 63ULL) & ~63ULL;
      if (ClusterBank2(next) == 0) next += 64ULL;
      WRaw(Jal(X0, static_cast<int32_t>(next - pc)));
      pc = next;
    }
  }
  void W(uint32_t insn) {
    EnsureSpace(1);
    WRaw(insn);
  }
  static uint32_t EncI(int32_t imm, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
    return ((static_cast<uint32_t>(imm) & 0xFFFu) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
  }
  static uint32_t EncS(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t op) {
    uint32_t u = static_cast<uint32_t>(imm);
    return (((u >> 5) & 0x7Fu) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | ((u & 0x1Fu) << 7) | op;
  }
  static uint32_t EncB(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3) {
    uint32_t u = static_cast<uint32_t>(imm);
    return (((u >> 12) & 1u) << 31) | (((u >> 5) & 0x3Fu) << 25) | (rs2 << 20) | (rs1 << 15) |
           (f3 << 12) | (((u >> 1) & 0xFu) << 8) | (((u >> 11) & 1u) << 7) | 0x63u;
  }
  static uint32_t EncJ(int32_t imm, uint32_t rd) {
    uint32_t u = static_cast<uint32_t>(imm);
    return (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) | (((u >> 11) & 1u) << 20) |
           (((u >> 12) & 0xFFu) << 12) | (rd << 7) | 0x6Fu;
  }
  static uint32_t Addi(uint32_t rd, uint32_t rs1, int32_t imm) { return EncI(imm, rs1, 0, rd, 0x13); }
  static uint32_t Andi(uint32_t rd, uint32_t rs1, int32_t imm) { return EncI(imm, rs1, 7, rd, 0x13); }
  static uint32_t Slli(uint32_t rd, uint32_t rs1, uint32_t sh) { return EncI(static_cast<int32_t>(sh), rs1, 1, rd, 0x13); }
  static uint32_t Srli(uint32_t rd, uint32_t rs1, uint32_t sh) { return EncI(static_cast<int32_t>(sh), rs1, 5, rd, 0x13); }
  static uint32_t Or(uint32_t rd, uint32_t rs1, uint32_t rs2) { return (rs2 << 20) | (rs1 << 15) | (6u << 12) | (rd << 7) | 0x33u; }
  static uint32_t Lui(uint32_t rd, uint32_t hi20) { return ((hi20 & 0xFFFFFu) << 12) | (rd << 7) | 0x37u; }
  static uint32_t Ld(uint32_t rd, uint32_t rs1, int32_t imm) { return EncI(imm, rs1, 3, rd, 0x03); }
  static uint32_t Lwu(uint32_t rd, uint32_t rs1, int32_t imm) { return EncI(imm, rs1, 6, rd, 0x03); }
  static uint32_t Sd(uint32_t rs2, uint32_t rs1, int32_t imm) { return EncS(imm, rs2, rs1, 3, 0x23); }
  static uint32_t Beq(uint32_t rs1, uint32_t rs2, int32_t imm) { return EncB(imm, rs2, rs1, 0); }
  static uint32_t Bne(uint32_t rs1, uint32_t rs2, int32_t imm) { return EncB(imm, rs2, rs1, 1); }
  static uint32_t Jal(uint32_t rd, int32_t imm) { return EncJ(imm, rd); }
  static uint32_t Fence() { return 0x0330000Fu; } // fence rw, rw (preserves WB-L1D dirty lines!)
  static uint32_t AmoswapD(uint32_t rd, uint32_t rs2, uint32_t rs1) {
    return (0x01u << 27) | (3u << 25) | (rs2 << 20) | (rs1 << 15) | (3u << 12) | (rd << 7) | 0x2Fu;
  }
  static uint32_t Nop() { return 0x00000013u; }
  static uint32_t Csrrw(uint32_t rd, uint32_t csr, uint32_t rs1) { return EncI(static_cast<int32_t>(csr), rs1, 1, rd, 0x73); }
  static uint32_t Csrrs(uint32_t rd, uint32_t csr, uint32_t rs1) { return EncI(static_cast<int32_t>(csr), rs1, 2, rd, 0x73); }
  static uint32_t SfenceVma() { return (0x09u << 25) | 0x73u; }
  static uint32_t CboFlush(uint32_t rs1) { return (2u << 20) | (rs1 << 15) | (2u << 12) | 0x0Fu; }
  static uint32_t Mret() { return 0x30200073u; }

  void Li32(uint32_t rd, uint32_t v) {
    uint32_t lo = v & 0xFFFu;
    uint32_t hi = (v + 0x800u) >> 12;
    W(Lui(rd, hi));
    W(Addi(rd, rd, static_cast<int32_t>(lo) - ((lo & 0x800u) ? 0x1000 : 0)));
    W(Slli(rd, rd, 32));
    W(Srli(rd, rd, 32));
  }
  void Li64(uint32_t rd, uint32_t tmp, uint64_t v) {
    Li32(rd, static_cast<uint32_t>(v >> 32));
    W(Slli(rd, rd, 32));
    Li32(tmp, static_cast<uint32_t>(v & 0xFFFFFFFFULL));
    W(Or(rd, rd, tmp));
  }
  void EmitStoreLine(uint64_t va, const Line64& line) {
    Li32(S0, static_cast<uint32_t>(va));
    // Allocate line in WB-L1D first (L1D is write-no-allocate on store miss!)
    W(Ld(T0, S0, 0));
    for (unsigned i = 0; i < 8; ++i) {
      Li64(T0, T1, line[i]);
      W(Sd(T0, S0, static_cast<int32_t>(i * 8)));
    }
  }
  uint64_t EmitVerifyLine(uint64_t va, const Line64& line, uint64_t fail_pc) {
    Li32(S0, static_cast<uint32_t>(va));
    EnsureSpace(1);
    uint64_t first = pc;
    for (unsigned i = 0; i < 8; ++i) {
      W(Ld(T0, S0, static_cast<int32_t>(i * 8)));
      Li64(T1, T2, line[i]);
      EnsureSpace(2);
      W(Beq(T0, T1, 8));
      W(Jal(X0, static_cast<int32_t>(fail_pc - pc)));
    }
    return first;
  }
  void EmitFlushLine(uint64_t va) {
    Li32(S0, static_cast<uint32_t>(va));
    W(CboFlush(S0));
    W(Fence());
  }
  void EmitEvictLine(uint64_t pa) {
    uint64_t base = EvictBase(pa);
    for (unsigned i = 0; i < 8; ++i) {
      Li32(T0, static_cast<uint32_t>(base + i * 0x2000ULL));
      W(Ld(T1, T0, 0));
    }
    W(Fence());
  }
  void EmitWaitHostStep(unsigned step) {
    Li32(T0, static_cast<uint32_t>(kPlicPending0));
    EnsureSpace(4);
    const uint64_t loop_pc = pc;
    W(Lwu(T1, T0, 0));
    W(Srli(T1, T1, 4u + step));
    W(Andi(T1, T1, 1));
    W(Beq(T1, X0, static_cast<int32_t>(loop_pc - pc)));
    W(Fence());
  }
  void EmitWaitSync(unsigned slot, uint64_t expect) {
    Li32(T0, static_cast<uint32_t>(kSyncPage + slot * 8ULL));
    Li32(T2, static_cast<uint32_t>(expect));
    EnsureSpace(2);
    const uint64_t loop_pc = pc;
    W(Ld(T1, T0, 0));
    W(Bne(T1, T2, static_cast<int32_t>(loop_pc - pc)));
    W(Fence());
  }
};

struct ClosureSim {
  std::unique_ptr<Vw4_cluster_top> dut;
  std::vector<uint8_t> ram;
  uint64_t cycle = 0;

  // Programmable AXI4 slave + strict A3.2.1 protocol monitor
  bool ar_active = false;
  uint64_t ar_addr = 0;
  uint8_t ar_len = 0, ar_burst = 0, ar_id = 0, ar_beat = 0;
  unsigned ar_stall_rem = 0, r_delay_rem = 0;

  bool aw_got = false, w_got_last = false, b_active = false;
  uint64_t aw_addr = 0;
  uint8_t aw_len = 0, aw_id = 0, w_cnt = 0;
  uint64_t w_buf[8] = {};
  uint8_t w_strb_buf[8] = {};
  unsigned aw_stall_rem = 0, w_stall_rem = 0, b_delay_rem = 0;

  // AXI4 A3.2.1 stability check
  bool hold_ar = false, hold_aw = false, hold_w = false;
  using Ax = std::tuple<uint64_t, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned>;
  using Wp = std::tuple<uint64_t, unsigned, unsigned>;
  Ax prev_ar{}, prev_aw{};
  Wp prev_w{};
  unsigned proto_errors = 0, withdrawn_aw = 0, withdrawn_w = 0;
  bool allow_drain_aw = false, allow_drain_w = false;
  bool clamp_tracked = false;

  // Configurable per-test fault / stall hooks
  std::function<void(ClosureSim&)> pre_eval_hook;
  std::function<void(ClosureSim&)> post_eval_hook;
  std::function<uint8_t(uint64_t aw_pa, uint8_t aw_id)> bresp_fn;
  std::function<uint8_t(uint64_t aw_pa, uint8_t aw_id)> bid_fn;
  std::function<uint8_t(uint64_t ar_pa, uint8_t ar_id, uint8_t beat, uint8_t len)> rresp_fn;
  std::function<uint8_t(uint64_t ar_pa, uint8_t ar_id, uint8_t beat, uint8_t len)> rid_fn;
  std::function<bool(uint64_t ar_pa, uint8_t ar_id, uint8_t beat, uint8_t len)> rlast_fn;
  std::function<bool(uint64_t ar_pa, uint8_t ar_id)> hold_r_fn;
  std::function<bool(uint64_t aw_pa, uint8_t aw_id)> hold_b_fn;
  unsigned fixed_ar_stall = 0, fixed_r_delay = 0, fixed_aw_stall = 0, fixed_w_stall = 0, fixed_b_delay = 0;

  // Counters
  bool trace_axi = false;
  unsigned cnt_ar = 0, cnt_r = 0, cnt_aw = 0, cnt_w = 0, cnt_b = 0;
  uint64_t last_retire_pc[2] = {0, 0};
  unsigned retire_hits[2] = {0, 0};
  uint64_t watch_retire_pc[2] = {0, 0};

  ClosureSim() : dut(std::make_unique<Vw4_cluster_top>()), ram(kRamSize, 0) {}

  uint64_t RamRead64(uint64_t pa) const {
    if (pa < kRamBase || pa + 8 > kRamBase + ram.size()) return 0;
    uint64_t v = 0;
    std::memcpy(&v, &ram[pa - kRamBase], 8);
    return v;
  }
  void RamWrite64(uint64_t pa, uint64_t v, uint8_t strb = 0xFF) {
    if (pa < kRamBase || pa + 8 > kRamBase + ram.size()) return;
    size_t off = static_cast<size_t>(pa - kRamBase);
    for (int b = 0; b < 8; ++b)
      if ((strb >> b) & 1u) ram[off + b] = static_cast<uint8_t>((v >> (8 * b)) & 0xFFu);
  }
  Line64 ReadLine(uint64_t pa) const {
    Line64 l{};
    for (unsigned i = 0; i < 8; ++i) l[i] = RamRead64((pa & ~63ULL) + i * 8ULL);
    return l;
  }
  void WriteLine(uint64_t pa, const Line64& l) {
    for (unsigned i = 0; i < 8; ++i) RamWrite64((pa & ~63ULL) + i * 8ULL, l[i]);
  }

  void SetupSv39() {
    std::fill(ram.begin(), ram.end(), 0);
    // L2 root at kPtL2 (Sv39, Bank 1!), L1 at kPtL1 (Bank 1!), L0 at kPtL0 (Bank 1!):
    // VPN2=0 -> gigapage MMIO at 0x0000_0000..0x3FFF_FFFF (PBMT IO)
    // VPN2=2 (0x8000_0000..0xBFFF_FFFF) -> L1 at kPtL1
    const uint64_t rw = kPteV | kPteR | kPteW | kPteA | kPteD;
    RamWrite64(kPtL2 + 0x0000, MakePte(0x00000000ULL, rw | kPtePbmtIo));
    RamWrite64(kPtL2 + 0x0010, MakePte(kPtL1, kPteV));
    // L1 entry 0 (0x8000_0000..0x801F_FFFF = 2 MiB) -> L0 at kPtL0
    RamWrite64(kPtL1 + 0x0000, MakePte(kPtL0, kPteV));
    // L0: map all 512 4KB pages (2 MiB) identity, with NC/IO/alias overrides
    for (unsigned i = 0; i < 512; ++i) {
      uint64_t va = kRamBase + static_cast<uint64_t>(i) * 4096ULL;
      uint64_t pa = va;
      uint64_t fl = rw | kPteX;
      if (va == kNcPage || va == kSyncPage) fl = rw | kPtePbmtNc;
      else if (va == kIoPage) fl = rw | kPtePbmtIo;
      else if (va == kNcAlias0) { pa = kDataPage0; fl = rw | kPtePbmtNc; }
      else if (va == kNcAlias1) { pa = kDataPage1; fl = rw | kPtePbmtNc; }
      RamWrite64(kPtL0 + i * 8ULL, MakePte(pa, fl));
    }
    // Common boot stub at 0x8000_0000: hart 0 -> +0x100, hart 1 -> +0x5000 (Bank 1!)
    RvBuf boot{&ram, kRamBase};
    boot.W(RvBuf::Csrrs(A0, kCsrMhartid, X0));
    boot.W(RvBuf::Beq(A0, X0, 8));
    boot.W(RvBuf::Jal(X0, 0x5000 - 8));
    boot.W(RvBuf::Jal(X0, 0x100 - 12));
  }

  void EmitEnterSv39(RvBuf& b, unsigned h, uint64_t trap_pc) {
    const uint64_t entry = b.pc + 0x200;
    b.Li32(T0, static_cast<uint32_t>(trap_pc));
    b.W(RvBuf::Csrrw(X0, kCsrMtvec, T0));
    b.Li64(T0, T1, 0x3fffffffffffffffULL);
    b.W(RvBuf::Csrrw(X0, kCsrPmpaddr0, T0));
    b.Li32(T0, 15);
    b.W(RvBuf::Csrrw(X0, kCsrPmpcfg0, T0));
    b.Li64(T0, T1, (1ULL << 62) | 0x70ULL); // menvcfg.PBMTE=1, CBCFE=1, CBIE=3
    b.W(RvBuf::Csrrw(X0, kCsrMenvcfg, T0));
    b.Li64(T0, T1, (8ULL << 60) | (kPtL2 >> 12)); // Sv39
    b.W(RvBuf::Csrrw(X0, kCsrSatp, T0));
    b.W(RvBuf::SfenceVma());
    b.Li32(T0, 0x800); // MPP=S
    b.W(RvBuf::Csrrw(X0, kCsrMstatus, T0));
    b.Li32(T0, static_cast<uint32_t>(entry));
    b.W(RvBuf::Csrrw(X0, kCsrMepc, T0));
    b.W(RvBuf::Mret());
    b.pc = entry;
    (void)h;
  }

  void Reset(bool sentinel_en = true, uint8_t ras_mode = 0) {
    ar_active = aw_got = w_got_last = b_active = false;
    ar_stall_rem = r_delay_rem = aw_stall_rem = w_stall_rem = b_delay_rem = 0;
    hold_ar = hold_aw = hold_w = false;
    allow_drain_aw = allow_drain_w = clamp_tracked = false;
    proto_errors = withdrawn_aw = withdrawn_w = 0;
    cnt_ar = cnt_r = cnt_aw = cnt_w = cnt_b = 0;
    retire_hits[0] = retire_hits[1] = 0;
    last_retire_pc[0] = last_retire_pc[1] = 0;
    cycle = 0;

    dut->clk_i = 0;
    dut->rst_ni = 0;
    dut->safety_rst_n_i = 0;
    dut->rtc_rst_n_i = 0;
    dut->eval(); // Trigger Verilator _eval_initial BEFORE setting inputs that have SV defaults!
    dut->rst_ni = 0;
    dut->safety_rst_n_i = 0;
    dut->rtc_rst_n_i = 0;
    dut->scan_en_i = 0;
    dut->test_mode_i = 0;
    dut->dft_rst_bypass_i = 0;
    dut->cache_en_i = 1;
    dut->fab_dyn_i = 0;
    dut->fab_sched_mode_i = 0;
    dut->fe_bpu_en_i = 1;
    dut->fe_fast_fetch_en_i = 1;
    dut->ztso_force_en_i = 0;
    dut->pg16k_en_i = 0;
    dut->ras_mode_i = ras_mode;
    dut->xver_skew_sel_i = 0;
    dut->xver_audit_check_i = 0;
    dut->xver_audit_reset_i = 0;
    dut->xver_audit_group_b_i = 0;
    dut->xver_scrub_ack_i = 0;
    dut->xver_inj_core_mask_i = 0;
    dut->xver_inj_data_xor_i = 0;
    dut->sentinel_en_i = sentinel_en ? 1 : 0;
    dut->sentinel_wdg_limit_i = 0xFFF;
    dut->sentinel_inj_en_i = 0;
    dut->sentinel_inj_sel_i = 0;
    dut->sentinel_inj_dr_seu_i = 0;
    dut->pod_fuse_req_i = 0;
    dut->pod_split_req_i = 0;
    dut->rtc_tick_i = 1;
    dut->rtc_clk_i = 0;
    dut->uart_tx_ready_i = 1;
    dut->uart_rx_valid_i = 0;
    dut->uart_rx_data_i = 0;
    dut->ext_irq_src_i = 0;
    dut->jtag_tck_i = 0; dut->jtag_trst_n_i = 0; dut->jtag_tms_i = 1; dut->jtag_tdi_i = 0;
    dut->virtio_dma_req_ready_i = 1;
    dut->virtio_dma_rsp_valid_i = 0; dut->virtio_dma_rsp_rdata_i = 0; dut->virtio_dma_rsp_err_i = 0;
    dut->virtio_desc_ready_i = 1;
    dut->virtio_used_valid_i = 0; dut->virtio_used_queue_i = 0; dut->virtio_used_id_i = 0; dut->virtio_used_len_i = 0;
    dut->ext_snoop_inv_valid_i = 0; dut->ext_snoop_inv_all_i = 0; dut->ext_snoop_inv_pa_i = 0;
    dut->l2_tpl64_wr_valid_i = 0; dut->l2_tpl64_wr_idx_i = 0; dut->l2_tpl64_wr_data_i = 0;
    dut->l2_mbist_en_i = 0; dut->l2_mbist_bank_i = 0; dut->l2_mbist_ce_i = 0; dut->l2_mbist_we_i = 0;
    dut->l2_mbist_sub_i = 0; dut->l2_mbist_way_i = 0; dut->l2_mbist_set_i = 0;
    for (int i = 0; i < 3; ++i) dut->l2_mbist_wdata_i[i] = 0;
    dut->tlc_probe_dirty_i = 0;
    for (int i = 0; i < 32; ++i) dut->tlc_probe_wb_line_i[i] = 0;
    dut->tlc_rel_req_valid_i = 0; dut->tlc_rel_req_dirty_i = 0;
    dut->tlc_rel_req_param_i = 0; dut->tlc_rel_req_size_i = 0;
    for (int i = 0; i < 4; ++i) dut->tlc_rel_req_addr_i[i] = 0;
    for (int i = 0; i < 32; ++i) dut->tlc_rel_req_line_i[i] = 0;
    dut->tlc_c_stall_i = 0;
    dut->l2_bank_par_inj_err_i = 0;
    dut->m_axi_arready_i = 0; dut->m_axi_rvalid_i = 0; dut->m_axi_rid_i = 0;
    dut->m_axi_rdata_i = 0; dut->m_axi_rresp_i = 0; dut->m_axi_rlast_i = 0;
    dut->m_axi_awready_i = 0; dut->m_axi_wready_i = 0;
    dut->m_axi_bvalid_i = 0; dut->m_axi_bid_i = 0; dut->m_axi_bresp_i = 0;

    for (int i = 0; i < 8; ++i) { dut->clk_i = 0; dut->eval(); dut->clk_i = 1; dut->eval(); }
    dut->rst_ni = 1; dut->safety_rst_n_i = 1; dut->rtc_rst_n_i = 1; dut->jtag_trst_n_i = 1;
    for (int i = 0; i < 4; ++i) Tick();
  }

  void Tick() {
    auto& d = *dut;
    // Start stall timers when new request arrives
    d.clk_i = 0;
    d.eval();

    if (!ar_active && d.m_axi_arvalid_o && ar_stall_rem == 0 && !hold_ar && fixed_ar_stall > 0) {
      ar_stall_rem = fixed_ar_stall;
    }
    if (!aw_got && !b_active && d.m_axi_awvalid_o && aw_stall_rem == 0 && !hold_aw && fixed_aw_stall > 0) {
      aw_stall_rem = fixed_aw_stall;
    }
    if (!w_got_last && !b_active && d.m_axi_wvalid_o && w_stall_rem == 0 && !hold_w && fixed_w_stall > 0) {
      w_stall_rem = fixed_w_stall;
    }

    const bool hold_r_now = ar_active && hold_r_fn && hold_r_fn(ar_addr, ar_id);
    const bool r_v = ar_active && (r_delay_rem == 0) && !hold_r_now;
    d.m_axi_arready_i = (!ar_active && (ar_stall_rem == 0)) ? 1 : 0;
    d.m_axi_rvalid_i  = r_v ? 1 : 0;
    if (r_v) {
      uint64_t beat_pa = (ar_burst == 2)
          ? ((ar_addr & ~63ULL) | ((ar_addr + static_cast<uint64_t>(ar_beat) * 8ULL) & 63ULL))
          : (ar_addr + static_cast<uint64_t>(ar_beat) * 8ULL);
      d.m_axi_rdata_i = RamRead64(beat_pa & ~7ULL);
      d.m_axi_rid_i   = rid_fn   ? rid_fn(ar_addr, ar_id, ar_beat, ar_len)   : ar_id;
      d.m_axi_rresp_i = rresp_fn ? rresp_fn(ar_addr, ar_id, ar_beat, ar_len) : 0;
      d.m_axi_rlast_i = rlast_fn ? (rlast_fn(ar_addr, ar_id, ar_beat, ar_len) ? 1 : 0)
                                 : ((ar_beat == ar_len) ? 1 : 0);
    } else {
      d.m_axi_rdata_i = 0; d.m_axi_rid_i = 0; d.m_axi_rresp_i = 0; d.m_axi_rlast_i = 0;
    }

    const bool hold_b_now = b_active && hold_b_fn && hold_b_fn(aw_addr, aw_id);
    d.m_axi_awready_i = (!aw_got && !b_active && (aw_stall_rem == 0)) ? 1 : 0;
    d.m_axi_wready_i  = (!w_got_last && !b_active && (w_stall_rem == 0)) ? 1 : 0;
    d.m_axi_bvalid_i  = (b_active && (b_delay_rem == 0) && !hold_b_now) ? 1 : 0;
    if (d.m_axi_bvalid_i) {
      d.m_axi_bid_i   = bid_fn   ? bid_fn(aw_addr, aw_id)   : aw_id;
      d.m_axi_bresp_i = bresp_fn ? bresp_fn(aw_addr, aw_id) : 0;
    } else {
      d.m_axi_bid_i = 0; d.m_axi_bresp_i = 0;
    }

    d.sentinel_inj_en_i = 0;
    if (pre_eval_hook) pre_eval_hook(*this);
    d.eval();
    if (post_eval_hook) post_eval_hook(*this);

    // Track Option 1 clamp drain permissions when cluster_bus_clamp_o first rises
    if (d.cluster_bus_clamp_o && !clamp_tracked) {
      clamp_tracked  = true;
      allow_drain_aw = hold_aw || (w_cnt > 0 && !aw_got);
      allow_drain_w  = hold_w  || (aw_got && !w_got_last) || (w_cnt > 0 && !w_got_last);
    }

    // Strict AMBA AXI4 A3.2.1 VALID & payload stability check
    const Ax cur_ar{d.m_axi_araddr_o, d.m_axi_arsize_o, d.m_axi_arlen_o, d.m_axi_arcache_o,
                    d.m_axi_arid_o, d.m_axi_arburst_o, d.m_axi_arlock_o, d.m_axi_arprot_o, d.m_axi_arqos_o};
    const Ax cur_aw{d.m_axi_awaddr_o, d.m_axi_awsize_o, d.m_axi_awlen_o, d.m_axi_awcache_o,
                    d.m_axi_awid_o, d.m_axi_awburst_o, d.m_axi_awlock_o, d.m_axi_awprot_o, d.m_axi_awqos_o};
    const Wp cur_w{d.m_axi_wdata_o, d.m_axi_wstrb_o, d.m_axi_wlast_o};
    if (hold_ar && (!d.m_axi_arvalid_o || cur_ar != prev_ar)) ++proto_errors;
    if (hold_aw && (!d.m_axi_awvalid_o || cur_aw != prev_aw)) {
      ++proto_errors;
      if (!d.m_axi_awvalid_o) ++withdrawn_aw;
    }
    if (hold_w && (!d.m_axi_wvalid_o || cur_w != prev_w)) {
      ++proto_errors;
      if (!d.m_axi_wvalid_o) ++withdrawn_w;
    }
    if (clamp_tracked) {
      if (d.m_axi_awvalid_o && !allow_drain_aw) ++proto_errors;
      if (d.m_axi_wvalid_o  && !allow_drain_w)  ++proto_errors;
    }

    hold_ar = d.m_axi_arvalid_o && !d.m_axi_arready_i;
    hold_aw = d.m_axi_awvalid_o && !d.m_axi_awready_i;
    hold_w  = d.m_axi_wvalid_o  && !d.m_axi_wready_i;
    prev_ar = cur_ar; prev_aw = cur_aw; prev_w = cur_w;

    const bool ar_fire = d.m_axi_arvalid_o && d.m_axi_arready_i;
    const bool r_fire  = d.m_axi_rvalid_i  && d.m_axi_rready_o;
    const bool aw_fire = d.m_axi_awvalid_o && d.m_axi_awready_i;
    const bool w_fire  = d.m_axi_wvalid_o  && d.m_axi_wready_i;
    const bool b_fire  = d.m_axi_bvalid_i  && d.m_axi_bready_o;

    const uint64_t s_ar_addr = d.m_axi_araddr_o;
    const uint8_t  s_ar_len = d.m_axi_arlen_o, s_ar_burst = d.m_axi_arburst_o, s_ar_id = d.m_axi_arid_o;
    const uint64_t s_aw_addr = d.m_axi_awaddr_o;
    const uint8_t  s_aw_len = d.m_axi_awlen_o, s_aw_id = d.m_axi_awid_o;
    const uint64_t s_w_data = d.m_axi_wdata_o;
    const uint8_t  s_w_strb = d.m_axi_wstrb_o;
    const bool     s_w_last = d.m_axi_wlast_o != 0;
    const uint8_t  s_bresp = d.m_axi_bresp_i;

    // Retire PC observers
    for (unsigned h = 0; h < 2; ++h) {
      if ((d.retire_valid_obs_o >> h) & 1u) {
        uint64_t rpc = static_cast<uint64_t>(d.retire_pc_obs_o[2 * h]) |
                       (static_cast<uint64_t>(d.retire_pc_obs_o[2 * h + 1]) << 32);
        last_retire_pc[h] = rpc;
        if (watch_retire_pc[h] && rpc == watch_retire_pc[h]) ++retire_hits[h];
      }
    }

    d.clk_i = 1;
    d.eval();
    ++cycle;

    if (ar_stall_rem > 0) --ar_stall_rem;
    if (r_delay_rem  > 0) --r_delay_rem;
    if (aw_stall_rem > 0) --aw_stall_rem;
    if (w_stall_rem  > 0) --w_stall_rem;
    if (b_delay_rem  > 0) --b_delay_rem;

    if (r_fire) {
      ++cnt_r;
      if (ar_beat == ar_len) ar_active = false;
      else ++ar_beat;
    }
    if (ar_fire) {
      ++cnt_ar;
      ar_active = true;
      ar_addr = s_ar_addr; ar_len = s_ar_len; ar_burst = s_ar_burst; ar_id = s_ar_id; ar_beat = 0;
      r_delay_rem = fixed_r_delay;
    }
    if (aw_fire) {
      if (trace_axi && cnt_aw < 24)
        std::printf("  [AW cyc=%llu] addr=0x%llx id=%u len=%u cache=0x%x size=%u pc0=0x%llx mb0=%llu\n",
                    (unsigned long long)cycle, (unsigned long long)s_aw_addr, s_aw_id, s_aw_len,
                    (unsigned)d.m_axi_awcache_o, (unsigned)d.m_axi_awsize_o,
                    (unsigned long long)last_retire_pc[0], (unsigned long long)d.mailbox0_o);
      ++cnt_aw;
      aw_got = true;
      aw_addr = s_aw_addr; aw_len = s_aw_len; aw_id = s_aw_id;
      allow_drain_aw = false;
    }
    if (w_fire) {
      ++cnt_w;
      if (w_cnt < 8) { w_buf[w_cnt] = s_w_data; w_strb_buf[w_cnt] = s_w_strb; ++w_cnt; }
      if (s_w_last) { w_got_last = true; allow_drain_w = false; }
      else if (fixed_w_stall > 0) w_stall_rem = fixed_w_stall;
    }
    if ((aw_fire || w_fire) && aw_got && w_got_last && !b_active) {
      uint8_t br = bresp_fn ? bresp_fn(aw_addr, aw_id) : 0;
      if (br == 0) {
        for (uint8_t i = 0; i < w_cnt; ++i)
          RamWrite64((aw_addr & ~7ULL) + static_cast<uint64_t>(i) * 8ULL, w_buf[i], w_strb_buf[i]);
      }
      b_active = true;
      b_delay_rem = fixed_b_delay;
    }
    if (b_fire) {
      if (trace_axi && cnt_b < 24)
        std::printf("  [B  cyc=%llu] addr=0x%llx bid=%u bresp=%u b0_p=%u/%u b1_p=%u/%u clamp=%u sen_en=%u sen_flt=%u cause=0x%x\n",
                    (unsigned long long)cycle, (unsigned long long)aw_addr, (unsigned)d.m_axi_bid_i,
                    (unsigned)s_bresp,
                    (unsigned)d.rootp->w4_cluster_top__DOT__i_moxor_l2__DOT__g_l2_bank__BRA__0__KET____DOT__i_l2_bank__DOT__wb_poison_valid_q,
                    (unsigned)d.rootp->w4_cluster_top__DOT__i_moxor_l2__DOT__g_l2_bank__BRA__0__KET____DOT__i_l2_bank__DOT__wb_poison_all_q,
                    (unsigned)d.rootp->w4_cluster_top__DOT__i_moxor_l2__DOT__g_l2_bank__BRA__1__KET____DOT__i_l2_bank__DOT__wb_poison_valid_q,
                    (unsigned)d.rootp->w4_cluster_top__DOT__i_moxor_l2__DOT__g_l2_bank__BRA__1__KET____DOT__i_l2_bank__DOT__wb_poison_all_q,
                    (unsigned)d.cluster_bus_clamp_o, (unsigned)d.sentinel_en_i,
                    (unsigned)d.sentinel_fault_o, (unsigned)d.sentinel_cause_mask_o);
      (void)s_bresp;
      ++cnt_b;
      b_active = false; aw_got = false; w_got_last = false; w_cnt = 0;
    }
  }

  // JTAG DMI / SBA helpers
  uint8_t JtagStep(uint8_t tms, uint8_t tdi) {
    dut->jtag_tms_i = tms & 1u;
    dut->jtag_tdi_i = tdi & 1u;
    dut->jtag_tck_i = 0;
    for (int i = 0; i < 2; ++i) Tick();
    uint8_t tdo = dut->jtag_tdo_o & 1u;
    dut->jtag_tck_i = 1;
    for (int i = 0; i < 4; ++i) Tick();
    dut->jtag_tck_i = 0;
    for (int i = 0; i < 2; ++i) Tick();
    return tdo;
  }
  void JtagInitDmi() {
    for (int i = 0; i < 6; ++i) JtagStep(1, 0);
    JtagStep(0, 0);
    // Write IR = 0x11 (DMI)
    JtagStep(1, 0); JtagStep(1, 0); JtagStep(0, 0); JtagStep(0, 0);
    for (int b = 0; b < 5; ++b) JtagStep(b == 4 ? 1 : 0, (0x11u >> b) & 1u);
    JtagStep(1, 0); JtagStep(0, 0);
    DmiTxn(0x10u, 1u, 2u); // dmactive = 1
  }
  uint32_t DmiTxn(uint8_t addr7, uint32_t data32, uint8_t op2) {
    uint64_t pkt = (static_cast<uint64_t>(addr7 & 0x7Fu) << 34) |
                   (static_cast<uint64_t>(data32) << 2) | (op2 & 3u);
    auto shift = [&](uint64_t v) {
      JtagStep(1, 0); JtagStep(0, 0); JtagStep(0, 0);
      uint64_t out = 0;
      for (int b = 0; b < 41; ++b)
        out |= static_cast<uint64_t>(JtagStep(b == 40 ? 1 : 0, (v >> b) & 1ULL)) << b;
      JtagStep(1, 0); JtagStep(0, 0);
      for (int i = 0; i < 4; ++i) JtagStep(0, 0);
      return out;
    };
    (void)shift(pkt);
    for (int i = 0; i < 24; ++i) Tick();
    return static_cast<uint32_t>((shift(0ULL) >> 2) & 0xFFFFFFFFULL);
  }
  void SbaClearErr() {
    // Write-1-to-clear sberror[14:12] = 7
    DmiTxn(0x38u, (3u << 17) | (7u << 12), 2u);
  }
  std::pair<uint64_t, uint32_t> SbaRead64WithCs(uint64_t addr) {
    SbaClearErr();
    DmiTxn(0x38u, (1u << 20) | (3u << 17), 2u); // sbreadonaddr=1, sbaccess=3 (64b)
    DmiTxn(0x3Au, static_cast<uint32_t>(addr >> 32), 2u);
    DmiTxn(0x39u, static_cast<uint32_t>(addr & 0xFFFFFFFFULL), 2u);
    uint32_t cs = 0;
    for (int i = 0; i < 64; ++i) {
      cs = DmiTxn(0x38u, 0, 1u);
      if (!((cs >> 21) & 1u)) break;
      for (int k = 0; k < 16; ++k) Tick();
    }
    uint64_t lo = DmiTxn(0x3Cu, 0, 1u);
    uint64_t hi = DmiTxn(0x3Du, 0, 1u);
    return {(hi << 32) | lo, cs};
  }
  uint32_t SbaWrite64WithCs(uint64_t addr, uint64_t data) {
    SbaClearErr();
    DmiTxn(0x38u, (3u << 17), 2u);
    DmiTxn(0x3Au, static_cast<uint32_t>(addr >> 32), 2u);
    DmiTxn(0x39u, static_cast<uint32_t>(addr & 0xFFFFFFFFULL), 2u);
    DmiTxn(0x3Du, static_cast<uint32_t>(data >> 32), 2u);
    DmiTxn(0x3Cu, static_cast<uint32_t>(data & 0xFFFFFFFFULL), 2u);
    uint32_t cs = 0;
    for (int i = 0; i < 64; ++i) {
      cs = DmiTxn(0x38u, 0, 1u);
      if (!((cs >> 21) & 1u)) break;
      for (int k = 0; k < 16; ++k) Tick();
    }
    return cs;
  }
};

// ============================================================================
// SUITE 1: P0 Extension — L2 Multi-Beat Burst Clamp Across EVERY Phase
//          + Second Dirty Line Y (same-bank & cross-bank)
// ============================================================================
void RunL2BurstClampCase(const std::string& phase, bool same_bank) {
  constexpr uint64_t x_pa = kDataPage0;                    // Bank 0
  const uint64_t y_pa = same_bank ? (kDataPage0 + 128ULL)  // Bank 0 (same)
                                  : (kDataPage0 + 64ULL);  // Bank 1 (cross)
  const Line64 old_x = MakeLine(0x1101), new_x = MakeLine(0x2202);
  const Line64 old_y = MakeLine(0x3303), new_y = MakeLine(0x4404);
  const bool is_before_offer = (phase == "before_offer");
  const bool is_b_err        = (phase == "wait_b_err");

  ClosureSim s;
  s.SetupSv39();
  s.WriteLine(x_pa, old_x);
  s.WriteLine(y_pa, old_y);
  for (unsigned i = 0; i < 8; ++i) {
    s.WriteLine(EvictBase(x_pa) + i * 0x2000ULL, MakeLine(0x7000 + i));
    s.WriteLine(EvictBase(y_pa) + i * 0x2000ULL, MakeLine(0x7100 + i));
  }

  constexpr uint64_t h0_trap = 0x80009000ULL;
  constexpr uint64_t h1_trap = 0x80007000ULL; // Bank 1!
  constexpr uint64_t h1_bad  = 0x80007200ULL; // Bank 1!
  constexpr uint64_t h1_old  = 0x80007300ULL; // Bank 1!

  // Hart 0 (M-mode Bare -> ZERO PTW flushes!): write NEW_X & NEW_Y into WB-L1D,
  // signal mbox0=1, wait step 1 -> cbo.flush X, wait step 2 -> capacity evict Y -> spin done
  RvBuf h0{&s.ram, kRamBase + 0x100};
  h0.Li32(T0, static_cast<uint32_t>(h0_trap));
  h0.W(RvBuf::Csrrw(X0, kCsrMtvec, T0));
  h0.EmitStoreLine(x_pa, new_x);
  h0.EmitStoreLine(y_pa, new_y);
  h0.W(RvBuf::Fence());
  h0.Li32(T0, static_cast<uint32_t>(kMail0));
  h0.Li32(T1, 1);
  h0.W(RvBuf::Sd(T1, T0, 0));
  h0.EmitWaitHostStep(1);
  h0.EmitFlushLine(x_pa); // deterministic L1D+L2 -> AXI 8-beat dirty writeback burst (4:4 & 4:2)
  h0.EmitWaitHostStep(2);
  h0.EmitEvictLine(y_pa); // capacity L1D eviction while clamped -> exercises clamped dirty-WB custody transfer!
  const uint64_t h0_done_pc = h0.pc;
  h0.W(RvBuf::Jal(X0, 0));

  // Hart 1 (M-mode Bare): wait step 3 -> read Y (expect exact Load Access Fault mcause=5 at y_load_pc, ZERO OLD read!)
  RvBuf h1{&s.ram, kRamBase + 0x5000, true};
  h1.Li32(T0, static_cast<uint32_t>(h1_trap));
  h1.W(RvBuf::Csrrw(X0, kCsrMtvec, T0));
  h1.EmitWaitHostStep(3);
  const uint64_t y_load_pc = h1.EmitVerifyLine(y_pa, new_y, h1_old);
  h1.W(RvBuf::Jal(X0, static_cast<int32_t>(h1_bad - h1.pc)));

  RvBuf oldb{&s.ram, h1_old, true};
  oldb.W(RvBuf::Jal(X0, 0));
  RvBuf badb{&s.ram, h1_bad, true};
  badb.W(RvBuf::Jal(X0, 0));

  RvBuf tr1{&s.ram, h1_trap, true};
  tr1.W(RvBuf::Csrrs(T0, kCsrMcause, X0));
  tr1.W(RvBuf::Addi(T1, X0, 5));
  tr1.W(RvBuf::Bne(T0, T1, static_cast<int32_t>(h1_bad - tr1.pc)));
  tr1.W(RvBuf::Csrrs(T0, kCsrMepc, X0));
  tr1.Li32(T1, static_cast<uint32_t>(y_load_pc));
  tr1.W(RvBuf::Bne(T0, T1, static_cast<int32_t>(h1_bad - tr1.pc)));
  const uint64_t h1_fault_ok_pc = tr1.pc;
  tr1.W(RvBuf::Jal(X0, 0));

  s.fixed_aw_stall = (phase == "aw_held") ? 5u : 2u;
  s.fixed_w_stall  = 2u;
  s.fixed_b_delay  = 5u;

  bool tripped = false;
  bool watching_x = false;
  unsigned x_aw_cnt = 0, x_w_cnt = 0, x_b_cnt = 0;
  unsigned y_aw_cnt = 0, y_w_cnt = 0, y_b_cnt = 0, y_deny_puts = 0, y_ar_after_clamp = 0;

  s.bresp_fn = [&](uint64_t aw_pa, uint8_t) -> uint8_t {
    if ((aw_pa & ~63ULL) == x_pa && is_b_err) return 2; // SLVERR
    return 0;
  };

  s.pre_eval_hook = [&](ClosureSim& sim) {
    auto& d = *sim.dut;
    if (!watching_x || tripped) return;
    const uint64_t cur_aw_line = d.m_axi_awaddr_o & ~63ULL;
    const bool is_x_l2_wr = (d.m_axi_awid_o < 2) && (cur_aw_line == x_pa) &&
                            (d.rootp->w4_cluster_top__DOT__axw_state_q == 1 ||
                             d.rootp->w4_cluster_top__DOT__axw_state_q == 2);
    const bool is_x_b_wait = sim.b_active && (sim.aw_id < 2) && ((sim.aw_addr & ~63ULL) == x_pa);
    bool trigger = false;
    if ((phase == "wait_b" || phase == "wait_b_err") && is_x_b_wait) {
      trigger = true;
    } else if (is_x_l2_wr) {
      const bool offer_now = (d.m_axi_awvalid_o || d.m_axi_wvalid_o);
      if (phase == "before_offer" && offer_now && !d.rootp->w4_cluster_top__DOT__axw_offered_q) trigger = true;
      else if (phase == "aw_held" && sim.hold_aw && sim.w_cnt == 0) trigger = true;
      else if (phase == "w0" && d.m_axi_wvalid_o && sim.w_cnt == 0 && d.rootp->w4_cluster_top__DOT__axw_offered_q) trigger = true;
      else if (phase == "w1" && d.m_axi_wvalid_o && sim.w_cnt == 1) trigger = true;
      else if (phase == "w2" && d.m_axi_wvalid_o && sim.w_cnt == 2) trigger = true;
      else if (phase == "w3" && d.m_axi_wvalid_o && sim.w_cnt == 3) trigger = true;
      else if (phase == "w4" && d.m_axi_wvalid_o && sim.w_cnt == 4) trigger = true;
      else if (phase == "w5" && d.m_axi_wvalid_o && sim.w_cnt == 5) trigger = true;
      else if (phase == "w6" && d.m_axi_wvalid_o && sim.w_cnt == 6) trigger = true;
      else if (phase == "w7_wlast" && d.m_axi_wvalid_o && d.m_axi_wlast_o) trigger = true;
    }
    if (trigger) {
      d.sentinel_inj_en_i = 1;
      tripped = true;
    }
  };
  s.post_eval_hook = [&](ClosureSim& sim) {
    auto& d = *sim.dut;
    if (!watching_x) return;
    if ((d.tlc_put_fire_obs_o & d.tlc_dirty_wb_obs_o & 1u) &&
        (d.tlc_a_address_obs_o[0] & ~63u) == static_cast<uint32_t>(y_pa)) {
      if (d.tlc_deny_dirty_wb_obs_o & 1u) ++y_deny_puts;
    }
    if (d.m_axi_awvalid_o && d.m_axi_awready_i) {
      if ((d.m_axi_awaddr_o & ~63ULL) == x_pa) ++x_aw_cnt;
      if ((d.m_axi_awaddr_o & ~63ULL) == y_pa) ++y_aw_cnt;
    }
    if (d.m_axi_wvalid_o && d.m_axi_wready_i) {
      if ((sim.aw_got ? (sim.aw_addr & ~63ULL) : (d.m_axi_awaddr_o & ~63ULL)) == x_pa) ++x_w_cnt;
      if ((sim.aw_got ? (sim.aw_addr & ~63ULL) : (d.m_axi_awaddr_o & ~63ULL)) == y_pa) ++y_w_cnt;
    }
    if (d.m_axi_bvalid_i && d.m_axi_bready_o) {
      if ((sim.aw_addr & ~63ULL) == x_pa) ++x_b_cnt;
      if ((sim.aw_addr & ~63ULL) == y_pa) ++y_b_cnt;
    }
    if (tripped && d.m_axi_arvalid_o && d.m_axi_arready_i && ((d.m_axi_araddr_o & ~63ULL) == y_pa)) {
      ++y_ar_after_clamp;
    }
  };

  s.watch_retire_pc[0] = h0_done_pc;
  s.watch_retire_pc[1] = h1_fault_ok_pc;
  s.Reset(true, 0);
  for (int i = 0; i < 15000 && s.dut->mailbox0_o != 1; ++i) s.Tick();
  const bool setup_ok = (s.dut->mailbox0_o == 1) && (s.ReadLine(x_pa) == old_x) && (s.ReadLine(y_pa) == old_y);

  watching_x = true;
  s.dut->ext_irq_src_i |= (1ULL << 4); // step 1: evict X
  for (int i = 0; i < 20000 && !tripped; ++i) s.Tick();
  for (int i = 0; i < 400; ++i) s.Tick(); // allow committed burst (if any) to drain B cleanly

  s.dut->ext_irq_src_i |= (1ULL << 5); // step 2: evict Y while clamped
  for (int i = 0; i < 25000 && s.retire_hits[0] < 2; ++i) s.Tick();

  s.dut->ext_irq_src_i |= (1ULL << 6); // step 3: Hart 1 loads Y
  for (int i = 0; i < 25000 && s.retire_hits[1] < 2 &&
       s.last_retire_pc[1] != h1_old && s.last_retire_pc[1] != h1_bad; ++i) s.Tick();

  const unsigned exp_x_aw = is_before_offer ? 0u : 1u;
  const unsigned exp_x_w  = is_before_offer ? 0u : 8u;
  const unsigned exp_x_b  = is_before_offer ? 0u : 1u;
  const bool ok = setup_ok && tripped && s.dut->cluster_bus_clamp_o &&
                  s.proto_errors == 0 && s.withdrawn_aw == 0 && s.withdrawn_w == 0 &&
                  x_aw_cnt == exp_x_aw && x_w_cnt == exp_x_w && x_b_cnt == exp_x_b &&
                  y_aw_cnt == 0 && y_w_cnt == 0 && y_b_cnt == 0 && y_deny_puts == 8 &&
                  y_ar_after_clamp == 0 && (s.ReadLine(y_pa) == old_y) &&
                  s.retire_hits[0] >= 2 && s.retire_hits[1] >= 2 &&
                  s.last_retire_pc[1] != h1_old && s.last_retire_pc[1] != h1_bad;
  std::printf("L2_BURST_CLAMP phase=%-12s bank=%s setup=%u mb0=%llu pc0=0x%llx pc1=0x%llx ar=%u aw=%u trip=%u x_aw=%u x_w=%u x_b=%u y_deny=%u y_aw=%u y_ar=%u drop_aw=%u drop_w=%u proto=%u ok=%u\n",
              phase.c_str(), same_bank ? "same" : "cross", setup_ok,
              (unsigned long long)s.dut->mailbox0_o,
              (unsigned long long)s.last_retire_pc[0],
              (unsigned long long)s.last_retire_pc[1],
              s.cnt_ar, s.cnt_aw, tripped, x_aw_cnt, x_w_cnt, x_b_cnt,
              y_deny_puts, y_aw_cnt, y_ar_after_clamp, s.withdrawn_aw, s.withdrawn_w, s.proto_errors, ok);
  Check(ok, "L2 multi-beat burst clamp " + phase + (same_bank ? " same-bank" : " cross-bank"));
}

// ============================================================================
// SUITE 2: P1-L2-03(a)+(b)+(c) — 2-Line Same-Bank Escalation to wb_poison_all_q,
//          Healthy Peer Bank Zero Collateral Kills, Concurrent NC+SBA Lookup
// ============================================================================
void RunQuarantineEscalationAndPeerBank() {
  constexpr uint64_t x1_pa = kDataPage0;          // Bank 0
  constexpr uint64_t x2_pa = kDataPage0 + 128ULL; // Bank 0 (2nd distinct line)
  constexpr uint64_t z_pa  = kDataPage0 + 256ULL; // Bank 0 (3rd untouched line -> poisoned by wb_poison_all_q!)
  constexpr uint64_t h_pa  = kDataPage0 + 64ULL;  // Bank 1 (healthy peer bank!)
  constexpr uint64_t z_nc  = kNcAlias0  + 256ULL;
  constexpr uint64_t h_nc  = kNcAlias0  + 64ULL;
  Check(ClusterBank2(x1_pa) == 0 && ClusterBank2(x2_pa) == 0 &&
        ClusterBank2(z_pa) == 0 && ClusterBank2(h_pa) == 1,
        "P1-L2-03: bank hash partition verified");

  const Line64 old_x1 = MakeLine(0x101), new_x1 = MakeLine(0x201);
  const Line64 old_x2 = MakeLine(0x102), new_x2 = MakeLine(0x202);
  const Line64 old_z  = MakeLine(0x103);
  const Line64 old_h  = MakeLine(0x104), new_h  = MakeLine(0x204);

  ClosureSim s;
  s.SetupSv39();
  s.WriteLine(x1_pa, old_x1); s.WriteLine(x2_pa, old_x2);
  s.WriteLine(z_pa, old_z);   s.WriteLine(h_pa, old_h);
  for (unsigned i = 0; i < 8; ++i) {
    s.WriteLine(EvictBase(x1_pa) + i * 0x2000ULL, MakeLine(0x8000 + i));
    s.WriteLine(EvictBase(x2_pa) + i * 0x2000ULL, MakeLine(0x8100 + i));
    s.WriteLine(EvictBase(h_pa)  + i * 0x2000ULL, MakeLine(0x8200 + i));
  }

  constexpr uint64_t h0_trap = 0x80009000ULL;
  constexpr uint64_t h1_trap = 0x80007000ULL; // Bank 1!
  constexpr uint64_t h1_bad  = 0x80007200ULL; // Bank 1!

  // Hart 0: write NEW to X1, X2, H; evict X1 (SLVERR), evict X2 (DECERR -> wb_poison_all_q Bank0!),
  // evict H (OKAY -> Bank1 stays healthy!) -> mbox0 = 0x55
  RvBuf h0{&s.ram, kRamBase + 0x100};
  s.EmitEnterSv39(h0, 0, h0_trap);
  h0.EmitStoreLine(x1_pa, new_x1);
  h0.EmitStoreLine(x2_pa, new_x2);
  h0.EmitStoreLine(h_pa,  new_h);
  h0.W(RvBuf::Fence());
  h0.EmitFlushLine(x1_pa);
  h0.EmitFlushLine(x2_pa);
  h0.EmitFlushLine(h_pa);
  h0.Li32(T0, static_cast<uint32_t>(kMail0));
  h0.Li32(T1, 0x55);
  h0.W(RvBuf::Sd(T1, T0, 0));
  h0.W(RvBuf::Jal(X0, 0));

  // Hart 1: 100% Bank-1 code & trap handler so Bank-0 wb_poison_all_q NEVER blocks Hart 1 fetch/PTW!
  RvBuf h1{&s.ram, kRamBase + 0x5000, true};
  s.EmitEnterSv39(h1, 1, h1_trap);
  h1.W(RvBuf::Addi(S4, X0, 0)); // trap counter
  h1.EmitWaitSync(0, 1);
  h1.Li32(S1, static_cast<uint32_t>(z_pa));
  h1.W(RvBuf::Ld(T0, S1, 0)); // trap 1: cached Z in wb_poison_all Bank 0
  h1.W(RvBuf::Fence());
  h1.Li32(S1, static_cast<uint32_t>(z_nc));
  h1.W(RvBuf::Ld(T0, S1, 0)); // trap 2: NC Z in wb_poison_all Bank 0
  h1.W(RvBuf::Fence());
  h1.EmitVerifyLine(h_pa, new_h, h1_bad);
  h1.Li32(S1, static_cast<uint32_t>(h_nc));
  h1.W(RvBuf::Ld(T0, S1, 0));
  h1.Li64(T1, T2, new_h[0]);
  h1.W(RvBuf::Bne(T0, T1, static_cast<int32_t>(h1_bad - h1.pc)));
  // Signal phase 1 complete -> mbox1 = 0x100 + trap_cnt (expect 0x102)
  h1.Li32(T0, static_cast<uint32_t>(kMail1));
  h1.W(RvBuf::Addi(T1, S4, 0x100));
  h1.W(RvBuf::Sd(T1, T0, 0));
  // Concurrent NC+SBA loop: wait step 2, issue repeated NC loads to H (Bank 1 healthy) while host runs SBA on Z (Bank 0 poisoned)
  h1.EmitWaitSync(1, 2);
  h1.Li32(S5, 16);
  h1.EnsureSpace(1);
  const uint64_t loop_h = h1.pc;
  h1.Li32(S1, static_cast<uint32_t>(h_nc));
  h1.W(RvBuf::Ld(T0, S1, 0));
  h1.Li64(T1, T2, new_h[0]);
  h1.W(RvBuf::Bne(T0, T1, static_cast<int32_t>(h1_bad - h1.pc)));
  h1.W(RvBuf::Addi(S5, S5, -1));
  h1.W(RvBuf::Bne(S5, X0, static_cast<int32_t>(loop_h - h1.pc)));
  h1.Li32(T0, static_cast<uint32_t>(kMail1));
  h1.W(RvBuf::Addi(T1, S4, 0x200));
  h1.W(RvBuf::Sd(T1, T0, 0));
  h1.W(RvBuf::Jal(X0, 0));

  RvBuf badb{&s.ram, h1_bad, true}; badb.W(RvBuf::Jal(X0, 0));
  // Trap handler for Hart 1: verify mcause==5, increment S4, skip 4 bytes, mret
  RvBuf tr1{&s.ram, h1_trap, true};
  tr1.W(RvBuf::Csrrs(T0, kCsrMcause, X0));
  tr1.W(RvBuf::Addi(T1, X0, 5));
  tr1.W(RvBuf::Bne(T0, T1, static_cast<int32_t>(h1_bad - tr1.pc)));
  tr1.W(RvBuf::Addi(S4, S4, 1));
  tr1.W(RvBuf::Csrrs(T0, kCsrMepc, X0));
  tr1.W(RvBuf::Addi(T0, T0, 4));
  tr1.W(RvBuf::Csrrw(X0, kCsrMepc, T0));
  tr1.W(RvBuf::Mret());

  unsigned z_ar_cnt = 0;
  s.bresp_fn = [&](uint64_t aw_pa, uint8_t) -> uint8_t {
    if ((aw_pa & ~63ULL) == x1_pa) return 2; // SLVERR
    if ((aw_pa & ~63ULL) == x2_pa) return 3; // DECERR
    return 0;
  };
  s.post_eval_hook = [&](ClosureSim& sim) {
    if (sim.dut->m_axi_arvalid_o && sim.dut->m_axi_arready_i &&
        ((sim.dut->m_axi_araddr_o & ~63ULL) == z_pa)) {
      ++z_ar_cnt;
    }
  };

  s.Reset(false /* sentinel_en=0! */, 0);
  for (int i = 0; i < 40000 && s.dut->mailbox0_o != 0x55; ++i) s.Tick();
  const bool b0_all = s.dut->rootp->w4_cluster_top__DOT__i_moxor_l2__DOT__g_l2_bank__BRA__0__KET____DOT__i_l2_bank__DOT__wb_poison_all_q != 0;
  const bool b1_any = (s.dut->rootp->w4_cluster_top__DOT__i_moxor_l2__DOT__g_l2_bank__BRA__1__KET____DOT__i_l2_bank__DOT__wb_poison_valid_q != 0) ||
                      (s.dut->rootp->w4_cluster_top__DOT__i_moxor_l2__DOT__g_l2_bank__BRA__1__KET____DOT__i_l2_bank__DOT__wb_poison_all_q != 0);

  s.RamWrite64(kSyncPage + 0, 1);
  for (int i = 0; i < 30000 && s.dut->mailbox1_o != 0x102 && s.last_retire_pc[1] != h1_bad; ++i) s.Tick();

  // Concurrent NC (H, Bank 1) + SBA (Z, Bank 0) AND SBA (H, Bank 1)
  s.JtagInitDmi();
  s.RamWrite64(kSyncPage + 8, 2); // Hart 1 starts 16 NC reads to healthy Bank 1
  auto [sba_z_data, sba_z_cs] = s.SbaRead64WithCs(z_pa);
  auto [sba_h_data, sba_h_cs] = s.SbaRead64WithCs(h_pa);
  for (int i = 0; i < 25000 && s.dut->mailbox1_o != 0x202 && s.last_retire_pc[1] != h1_bad; ++i) s.Tick();

  const unsigned sba_z_err = (sba_z_cs >> 12) & 7u, sba_z_busy = (sba_z_cs >> 21) & 1u;
  const unsigned sba_h_err = (sba_h_cs >> 12) & 7u, sba_h_busy = (sba_h_cs >> 21) & 1u;
  const bool ok = (s.dut->mailbox0_o == 0x55) && b0_all && !b1_any && !s.dut->cluster_bus_clamp_o &&
                  (s.dut->mailbox1_o == 0x202) && (s.last_retire_pc[1] != h1_bad) &&
                  (z_ar_cnt == 0) && (s.ReadLine(h_pa) == new_h) &&
                  (sba_z_busy == 0) && (sba_z_err == 2u) &&
                  (sba_h_busy == 0) && (sba_h_err == 0u) && (sba_h_data == new_h[0]) &&
                  (s.proto_errors == 0);
  std::printf("P1_L2_03_ESCALATION b0_all=%u b1_any=%u m1=0x%llx z_ar=%u sba_z_err=%u sba_h_err=%u sba_h_ok=%u ok=%u\n",
              b0_all, b1_any, (unsigned long long)s.dut->mailbox1_o, z_ar_cnt,
              sba_z_err, sba_h_err, (sba_h_data == new_h[0]), ok);
  Check(ok, "P1-L2-03(a)+(b)+(c): 2-line escalation, healthy peer bank NEW, concurrent NC+SBA");
}

// ============================================================================
// SUITE 3: P1-L2-03(d) — Quarantine Arriving Mid-wait-R (Both NC and SBA!)
// ============================================================================
void RunMidWaitRQuarantine(bool test_sba) {
  constexpr uint64_t q_pa  = kDataPage1 + 64ULL;  // 0x80042040 -> Bank 0
  constexpr uint64_t q_nc  = kNcAlias1  + 64ULL;
  constexpr uint64_t x_pa  = kDataPage0;          // 0x80041000 -> Bank 0
  constexpr uint64_t x2_pa = kDataPage0 + 128ULL; // 0x80041080 -> Bank 0
  const Line64 stale_q = MakeLine(0xBAD0);
  const Line64 new_x1  = MakeLine(0x3101), new_x2 = MakeLine(0x3102);

  ClosureSim s;
  s.SetupSv39();
  s.WriteLine(q_pa, stale_q);

  constexpr uint64_t h0_trap = 0x80009000ULL;
  constexpr uint64_t h1_trap = 0x80007000ULL; // Bank 1!
  constexpr uint64_t h1_bad  = 0x80007200ULL; // Bank 1!

  // Hart 0:
  //   - Always: dirty X1 (Bank 0), cbo.flush X1 -> SLVERR -> 1-line poison on X1 only.
  //   - For NC  (!test_sba): keep X2 DIRTY in Hart 0's WB-L1D (0 AXI writes!), signal
  //     mbox0=1 and park. Later TB pulses ext_snoop_inv_valid_i(X2) mid-wait-R ->
  //     Hart 0 drains dirty X2 to Bank 0 -> Bank 0 emits AXI writeback (DECERR, 0 AXI ARs!)
  //     -> wb_poison_all_q <= 1 while NC read to Q is parked in AXR_DATA!
  //   - For SBA (test_sba): pre-warm 2 Bank-1 + 2 Bank-0 scratch lines clean in L2
  //     (fits in L2_DATA_WAYS=2 on BOTH 4:4 and 4:2!), dirty X2 in Hart 0's L1D,
  //     signal mbox0=1, spin on local Cluster CSR +0x10 bit 0 (cluster_bus_clamp_c,
  //     ZERO AXI traffic!). When TB asserts clamp mid-wait-R, Hart 0 loads those 4
  //     L2-resident lines -> evicts X2 from L1D as clamped dirty Put to Bank 0 ->
  //     a_clamp_fail_c escalates wb_poison_all_q <= 1 while SBA read to Q is in AXR_DATA!
  // Hart 0 (M-mode Bare -> ZERO PTW flushes!):
  RvBuf h0{&s.ram, kRamBase + 0x100};
  h0.Li32(T0, static_cast<uint32_t>(h0_trap));
  h0.W(RvBuf::Csrrw(X0, kCsrMtvec, T0));
  h0.EmitStoreLine(x_pa, new_x1);
  h0.W(RvBuf::Fence());
  h0.EmitFlushLine(x_pa);
  if (!test_sba) {
    h0.EmitStoreLine(x2_pa, new_x2);
    h0.W(RvBuf::Fence());
    h0.Li32(T0, static_cast<uint32_t>(kMail0));
    h0.Li32(T1, 1);
    h0.W(RvBuf::Sd(T1, T0, 0));
    h0.W(RvBuf::Jal(X0, 0));
  } else {
    // Dirty X2 in Hart 0's WB-L1D, signal mbox0=1, spin on local Cluster CSR +0x10 bit 0
    // (cluster_bus_clamp_c, ZERO AXI traffic!). When TB asserts clamp mid-wait-R,
    // cbo.flush(X2) flushes dirty X2 out of WB-L1D FIRST (before cluster CMO) ->
    // hits dmem_clamp_custody_c -> Bank 0 fires a_clamp_fail_c -> wb_poison_all_q <= 1
    // with ZERO AXI ARs on BOTH 4:4 AND 4:2!
    h0.EmitStoreLine(x2_pa, new_x2);
    h0.W(RvBuf::Fence());
    h0.Li32(T0, static_cast<uint32_t>(kMail0));
    h0.Li32(T1, 1);
    h0.W(RvBuf::Sd(T1, T0, 0));
    h0.Li32(T0, static_cast<uint32_t>(kCsrBase + 0x10ULL));
    const uint64_t wait_cl = h0.pc;
    h0.W(RvBuf::Ld(T1, T0, 0));
    h0.W(RvBuf::Andi(T1, T1, 1));
    h0.W(RvBuf::Beq(T1, X0, static_cast<int32_t>(wait_cl - h0.pc)));
    h0.EmitFlushLine(x2_pa);
    h0.W(RvBuf::Jal(X0, 0));
  }

  // Hart 1: if !test_sba, wait step 2 -> issue PBMT NC load to q_nc; MUST trap mcause=5 (NOT see stale_q!)
  RvBuf h1{&s.ram, kRamBase + 0x5000, true};
  s.EmitEnterSv39(h1, 1, h1_trap);
  uint64_t nc_ld_pc = 0;
  if (!test_sba) {
    h1.EmitWaitSync(1, 2);
    h1.Li32(S1, static_cast<uint32_t>(q_nc));
    h1.EnsureSpace(1);
    nc_ld_pc = h1.pc;
    h1.W(RvBuf::Ld(A1, S1, 0));
    h1.W(RvBuf::Jal(X0, static_cast<int32_t>(h1_bad - h1.pc)));
  } else {
    h1.W(RvBuf::Jal(X0, 0));
  }
  RvBuf badb{&s.ram, h1_bad, true}; badb.W(RvBuf::Jal(X0, 0));
  RvBuf tr1{&s.ram, h1_trap, true};
  tr1.W(RvBuf::Csrrs(T0, kCsrMcause, X0));
  tr1.W(RvBuf::Addi(T1, X0, 5));
  tr1.W(RvBuf::Bne(T0, T1, static_cast<int32_t>(h1_bad - tr1.pc)));
  tr1.W(RvBuf::Csrrs(T0, kCsrMepc, X0));
  tr1.Li32(T1, static_cast<uint32_t>(nc_ld_pc));
  tr1.W(RvBuf::Bne(T0, T1, static_cast<int32_t>(h1_bad - tr1.pc)));
  const uint64_t h1_fault_ok_pc = tr1.pc;
  tr1.W(RvBuf::Jal(X0, 0));

  bool hold_target_r = true;
  bool saw_target_ar = false;
  bool pulse_ext_snoop = false;
  bool enable_clamp_now = false;
  const uint8_t target_id = test_sba ? 0xFu : 0xEu;
  s.bresp_fn = [&](uint64_t aw_pa, uint8_t) -> uint8_t {
    if ((aw_pa & ~63ULL) == x_pa)  return 2;
    if ((aw_pa & ~63ULL) == x2_pa) return 3;
    return 0;
  };
  s.hold_r_fn = [&](uint64_t ar_pa, uint8_t id) -> bool {
    if (id == target_id && (ar_pa & ~63ULL) == q_pa) {
      saw_target_ar = true;
      return hold_target_r;
    }
    return false;
  };
  s.pre_eval_hook = [&](ClosureSim& sim) {
    sim.dut->ext_snoop_inv_valid_i = pulse_ext_snoop ? 1 : 0;
    sim.dut->ext_snoop_inv_pa_i    = pulse_ext_snoop ? x2_pa : 0;
    pulse_ext_snoop = false;
    if (enable_clamp_now) {
      sim.dut->sentinel_en_i     = 1;
      sim.dut->sentinel_inj_en_i = 1;
    }
  };

  s.watch_retire_pc[1] = h1_fault_ok_pc;
  s.Reset(false /* sentinel_en=0 initially */, 0);
  for (int i = 0; i < 40000 && s.dut->mailbox0_o != 1; ++i) s.Tick();
  const bool b0_p1  = s.dut->rootp->w4_cluster_top__DOT__i_moxor_l2__DOT__g_l2_bank__BRA__0__KET____DOT__i_l2_bank__DOT__wb_poison_valid_q != 0;
  const bool pre_esc = s.dut->rootp->w4_cluster_top__DOT__i_moxor_l2__DOT__g_l2_bank__BRA__0__KET____DOT__i_l2_bank__DOT__wb_poison_all_q != 0;

  if (!test_sba) {
    s.RamWrite64(kSyncPage + 8, 2); // Hart 1 issues NC read to q_pa
    for (int i = 0; i < 15000 && !saw_target_ar; ++i) s.Tick();
    // Now NC read to q_pa is parked in AXR_DATA (wait-R)! Pulse ext_snoop_inv_valid_i(X2)!
    pulse_ext_snoop = true;
    for (int i = 0; i < 5000 &&
         !s.dut->rootp->w4_cluster_top__DOT__i_moxor_l2__DOT__g_l2_bank__BRA__0__KET____DOT__i_l2_bank__DOT__wb_poison_all_q;
         ++i) s.Tick();
    const bool escalated = s.dut->rootp->w4_cluster_top__DOT__i_moxor_l2__DOT__g_l2_bank__BRA__0__KET____DOT__i_l2_bank__DOT__wb_poison_all_q != 0;
    // Release RVALID with RRESP=OKAY and stale OLD data -> NC MUST STILL FAULT!
    hold_target_r = false;
    for (int i = 0; i < 15000 && s.retire_hits[1] < 2 && s.last_retire_pc[1] != h1_bad; ++i) s.Tick();
    const bool ok = (s.dut->mailbox0_o == 1) && b0_p1 && !pre_esc && saw_target_ar && escalated &&
                    s.retire_hits[1] >= 2 && s.last_retire_pc[1] != h1_bad && s.proto_errors == 0;
    std::printf("P1_L2_03_MID_WAIT_R src=NC p1=%u pre_esc=%u ar=%u esc=%u fault_ok=%u proto=%u ok=%u\n",
                b0_p1, pre_esc, saw_target_ar, escalated, s.retire_hits[1] >= 2, s.proto_errors, ok);
    Check(ok, "P1-L2-03(d): NC quarantine arriving mid-wait-R blocks stale OLD");
  } else {
    s.JtagInitDmi();
    s.SbaClearErr();
    s.DmiTxn(0x38u, (1u << 20) | (3u << 17), 2u);
    s.DmiTxn(0x3Au, static_cast<uint32_t>(q_pa >> 32), 2u);
    s.DmiTxn(0x39u, static_cast<uint32_t>(q_pa & 0xFFFFFFFFULL), 2u);
    for (int i = 0; i < 15000 && !saw_target_ar; ++i) s.Tick();
    // SBA read to q_pa is parked in AXR_DATA (wait-R)! Enable clamp so Hart 0 evicts dirty X2!
    enable_clamp_now = true;
    for (int i = 0; i < 10000 &&
         !s.dut->rootp->w4_cluster_top__DOT__i_moxor_l2__DOT__g_l2_bank__BRA__0__KET____DOT__i_l2_bank__DOT__wb_poison_all_q;
         ++i) s.Tick();
    const bool escalated = s.dut->rootp->w4_cluster_top__DOT__i_moxor_l2__DOT__g_l2_bank__BRA__0__KET____DOT__i_l2_bank__DOT__wb_poison_all_q != 0;
    hold_target_r = false;
    uint32_t cs = 0;
    for (int i = 0; i < 64; ++i) {
      cs = s.DmiTxn(0x38u, 0, 1u);
      if (!((cs >> 21) & 1u)) break;
      for (int k = 0; k < 16; ++k) s.Tick();
    }
    const unsigned err = (cs >> 12) & 7u, busy = (cs >> 21) & 1u;
    const bool ok = (s.dut->mailbox0_o == 1) && b0_p1 && !pre_esc && saw_target_ar && escalated &&
                    !busy && (err == 2u) && s.proto_errors == 0;
    std::printf("P1_L2_03_MID_WAIT_R src=SBA p1=%u pre_esc=%u ar=%u esc=%u busy=%u err=%u proto=%u ok=%u\n",
                b0_p1, pre_esc, saw_target_ar, escalated, busy, err, s.proto_errors, ok);
    Check(ok, "P1-L2-03(d): SBA quarantine arriving mid-wait-R blocks stale OLD");
  }
}

// ============================================================================
// SUITE 4: P1-L2-03(e)+(f) & P1-L2-05 — SBA MMIO & Exceptions, AXI RID/BID/RLAST
//          vs SLVERR/DECERR Distinct Counters, and Bounded Completion under Stalls
// ============================================================================
void RunSbaMmioAxiHygieneAndStalls() {
  ClosureSim s;
  s.SetupSv39();
  const uint64_t kRamTest = kNcPage + 0x100ULL;
  s.RamWrite64(kRamTest, 0x123456789ABCDEF0ULL);
  s.RamWrite64(kNcPage + 0x200ULL, 0xFEDCBA9876543210ULL);

  constexpr uint64_t h1_trap = 0x80007000ULL;
  constexpr uint64_t h1_bad  = 0x80007200ULL;

  // Hart 0: idle spin
  RvBuf h0{&s.ram, kRamBase + 0x100};
  h0.W(RvBuf::Jal(X0, 0));

  // Hart 1:
  //   Step 1: core unmapped MMIO load (mcause=5) + unmapped MMIO AMO store (mcause=7)
  //   Step 2: NC read with slave SLVERR (mcause=5)
  //   Step 3: NC read with bad RID (mcause=5)
  //   Step 4: NC read with missing RLAST=0 (mcause=5)
  //   Step 5: bounded completion loop under heavy 16-cycle AXI stalls (6 NC writes + 6 NC reads)
  RvBuf h1{&s.ram, kRamBase + 0x5000};
  s.EmitEnterSv39(h1, 1, h1_trap);
  h1.W(RvBuf::Addi(S4, X0, 0)); // load fault count (mcause=5)
  h1.W(RvBuf::Addi(S5, X0, 0)); // store/AMO fault count (mcause=7)

  h1.EmitWaitSync(0, 1);
  h1.Li32(S1, static_cast<uint32_t>(kUnmappedMmio));
  h1.W(RvBuf::Ld(T0, S1, 0));               // mcause=5
  h1.W(RvBuf::Fence());
  h1.W(RvBuf::AmoswapD(T0, T0, S1));        // mcause=7 (synchronous Store/AMO access fault!)
  h1.W(RvBuf::Fence());
  h1.Li32(T0, static_cast<uint32_t>(kMail0));
  h1.W(RvBuf::Slli(T1, S5, 8));
  h1.W(RvBuf::Or(T1, T1, S4));
  h1.W(RvBuf::Sd(T1, T0, 0));     // expect 0x0101

  h1.EmitWaitSync(1, 2);
  h1.Li32(S1, static_cast<uint32_t>(kNcPage + 0x100));
  h1.W(RvBuf::Ld(T0, S1, 0));     // SLVERR -> mcause=5 (S4=2)
  h1.W(RvBuf::Fence());
  h1.Li32(T0, static_cast<uint32_t>(kMail0));
  h1.W(RvBuf::Sd(S4, T0, 0));     // expect 2

  h1.EmitWaitSync(2, 3);
  h1.W(RvBuf::Ld(T0, S1, 0));     // bad RID -> mcause=5 (S4=3)
  h1.W(RvBuf::Fence());
  h1.Li32(T0, static_cast<uint32_t>(kMail0));
  h1.W(RvBuf::Sd(S4, T0, 0));     // expect 3

  h1.EmitWaitSync(3, 4);
  h1.W(RvBuf::Ld(T0, S1, 0));     // missing RLAST=0 -> mcause=5 (S4=4)
  h1.W(RvBuf::Fence());
  h1.Li32(T0, static_cast<uint32_t>(kMail0));
  h1.W(RvBuf::Sd(S4, T0, 0));     // expect 4

  h1.EmitWaitSync(4, 5);
  h1.Li32(S2, static_cast<uint32_t>(kNcPage + 0x200));
  for (unsigned k = 0; k < 6; ++k) {
    h1.Li64(T0, T1, 0x57A1100000000000ULL + k);
    h1.W(RvBuf::Sd(T0, S2, static_cast<int32_t>(k * 8)));
    h1.W(RvBuf::Ld(T2, S2, static_cast<int32_t>(k * 8)));
    h1.W(RvBuf::Bne(T2, T0, static_cast<int32_t>(h1_bad - h1.pc)));
  }
  h1.W(RvBuf::Fence());
  h1.Li32(T0, static_cast<uint32_t>(kMail1));
  h1.Li32(T1, 0x600D);
  h1.W(RvBuf::Sd(T1, T0, 0));
  h1.W(RvBuf::Jal(X0, 0));

  RvBuf badb{&s.ram, h1_bad}; badb.W(RvBuf::Jal(X0, 0));
  RvBuf tr1{&s.ram, h1_trap};
  tr1.W(RvBuf::Csrrs(T0, kCsrMcause, X0));
  tr1.W(RvBuf::Addi(T1, X0, 5));
  tr1.W(RvBuf::Bne(T0, T1, 12));
  tr1.W(RvBuf::Addi(S4, S4, 1));
  tr1.W(RvBuf::Jal(X0, 16));
  tr1.W(RvBuf::Addi(T1, X0, 7));
  tr1.W(RvBuf::Bne(T0, T1, static_cast<int32_t>(h1_bad - tr1.pc)));
  tr1.W(RvBuf::Addi(S5, S5, 1));
  tr1.W(RvBuf::Csrrs(T0, kCsrMepc, X0));
  tr1.W(RvBuf::Addi(T0, T0, 4));
  tr1.W(RvBuf::Csrrw(X0, kCsrMepc, T0));
  tr1.W(RvBuf::Mret());

  enum class InjMode { None, SlverrR, DecerrB, BadRid, MissingRlast, BadBid };
  InjMode mode = InjMode::None;
  s.rresp_fn = [&](uint64_t ar_pa, uint8_t id, uint8_t, uint8_t) -> uint8_t {
    return (mode == InjMode::SlverrR && (id == 0xEu || id == 0xFu) && ((ar_pa & ~63ULL) == kRamTest)) ? 2 : 0;
  };
  s.rid_fn = [&](uint64_t ar_pa, uint8_t id, uint8_t, uint8_t) -> uint8_t {
    return (mode == InjMode::BadRid && (id == 0xEu || id == 0xFu) && ((ar_pa & ~63ULL) == kRamTest)) ? 0x3u : id;
  };
  s.rlast_fn = [&](uint64_t ar_pa, uint8_t id, uint8_t beat, uint8_t len) -> bool {
    if (mode == InjMode::MissingRlast && (id == 0xEu || id == 0xFu) && ((ar_pa & ~63ULL) == kRamTest)) return false;
    return beat == len;
  };
  s.bresp_fn = [&](uint64_t aw_pa, uint8_t id) -> uint8_t {
    return (mode == InjMode::DecerrB && id == 0xFu && ((aw_pa & ~63ULL) == kRamTest)) ? 3 : 0;
  };
  s.bid_fn = [&](uint64_t aw_pa, uint8_t id) -> uint8_t {
    return (mode == InjMode::BadBid && id == 0xFu && ((aw_pa & ~63ULL) == kRamTest)) ? 0x5u : id;
  };

  s.Reset(true, 0);
  s.JtagInitDmi();

  // 1. SBA MMIO valid read/write + unmapped MMIO access error + recovery
  auto [id_val, id_cs] = s.SbaRead64WithCs(kCsrBase);
  uint32_t mb_w_cs = s.SbaWrite64WithCs(kMail2, 0x5BA0112233445566ULL);
  auto [mb_r_val, mb_r_cs] = s.SbaRead64WithCs(kMail2);
  auto [unm_r_val, unm_r_cs] = s.SbaRead64WithCs(kUnmappedMmio);
  uint32_t unm_w_cs = s.SbaWrite64WithCs(kUnmappedMmio, 0xDEADULL);
  auto [rec_val, rec_cs] = s.SbaRead64WithCs(kCsrBase);
  const bool sba_mmio_ok = ((id_val >> 32) == 0x5734434CULL) && (((id_cs >> 12) & 7u) == 0) &&
                           (((mb_w_cs >> 12) & 7u) == 0) && (((mb_r_cs >> 12) & 7u) == 0) &&
                           (mb_r_val == 0x5BA0112233445566ULL) &&
                           (((unm_r_cs >> 12) & 7u) == 2u) && !((unm_r_cs >> 21) & 1u) &&
                           (((unm_w_cs >> 12) & 7u) == 2u) && !((unm_w_cs >> 21) & 1u) &&
                           ((rec_val >> 32) == 0x5734434CULL) && (((rec_cs >> 12) & 7u) == 0);
  (void)unm_r_val;
  Check(sba_mmio_ok, "P1-L2-03(e): SBA MMIO valid CSR/mailbox + unmapped MMIO sberror=2 + recovery");

  // Core unmapped MMIO load & store traps
  s.RamWrite64(kSyncPage + 0, 1);
  for (int i = 0; i < 20000 && s.dut->mailbox0_o != 0x0101 && s.last_retire_pc[1] != h1_bad; ++i) s.Tick();
  Check(s.dut->mailbox0_o == 0x0101 && s.last_retire_pc[1] != h1_bad,
        "P1-L2-03(e): Core unmapped MMIO load (mcause=5) & store (mcause=7) exceptions");

  // 2. AXI Response Hygiene: distinct slave SLVERR/DECERR vs RID/BID/RLAST protocol errors
  auto [slv0, slv0_cs] = s.SbaRead64WithCs(kAxiSlvErrCsr);
  auto [prt0, prt0_cs] = s.SbaRead64WithCs(kAxiPrtErrCsr);
  Check(slv0 == 0 && prt0 == 0 && !((slv0_cs >> 12) & 7u) && !((prt0_cs >> 12) & 7u),
        "P1-L2-05: Initial AXI slave/protocol error CSRs are zero");

  // 2a. Normal slave SLVERR on NC read + DECERR on SBA write
  mode = InjMode::SlverrR;
  s.RamWrite64(kSyncPage + 8, 2);
  for (int i = 0; i < 20000 && s.dut->mailbox0_o != 2 && s.last_retire_pc[1] != h1_bad; ++i) s.Tick();
  mode = InjMode::DecerrB;
  uint32_t dec_cs = s.SbaWrite64WithCs(kRamTest, 0x1111ULL);
  mode = InjMode::None;
  auto [slv1, c1] = s.SbaRead64WithCs(kAxiSlvErrCsr);
  auto [prt1, c2] = s.SbaRead64WithCs(kAxiPrtErrCsr);
  (void)c1; (void)c2;
  Check(s.dut->mailbox0_o == 2 && (((dec_cs >> 12) & 7u) == 2u) &&
        ((slv1 & 0xFFFFu) == 1u) && (((slv1 >> 16) & 0xFFFFu) == 1u) && (prt1 == 0),
        "P1-L2-05: Normal SLVERR/DECERR increment only AXI_SLV_ERR_CNT (proto stays 0)");

  // 2b. Unexpected RID on NC read (RRESP=OKAY)
  mode = InjMode::BadRid;
  s.RamWrite64(kSyncPage + 16, 3);
  for (int i = 0; i < 20000 && s.dut->mailbox0_o != 3 && s.last_retire_pc[1] != h1_bad; ++i) s.Tick();
  mode = InjMode::None;
  auto [slv2, c3] = s.SbaRead64WithCs(kAxiSlvErrCsr);
  auto [prt2, c4] = s.SbaRead64WithCs(kAxiPrtErrCsr);
  (void)c3; (void)c4;
  Check(s.dut->mailbox0_o == 3 && (slv2 == slv1) &&
        ((prt2 & 0xFFFFu) == 1u) && (((prt2 >> 16) & 0xFFFFu) == 0u) &&
        (((prt2 >> 32) & 0xFFFFu) == 0u) && (((prt2 >> 48) & 1u) == 1u),
        "P1-L2-05: Unexpected RID increments only proto.rid counter & flag (slv unchanged)");

  // 2c. Missing RLAST=0 on single-beat NC read AND SBA read (RRESP=OKAY, valid RID)
  mode = InjMode::MissingRlast;
  s.RamWrite64(kSyncPage + 24, 4);
  for (int i = 0; i < 20000 && s.dut->mailbox0_o != 4 && s.last_retire_pc[1] != h1_bad; ++i) s.Tick();
  auto [sba_rl_val, sba_rl_cs] = s.SbaRead64WithCs(kRamTest);
  (void)sba_rl_val;
  mode = InjMode::None;
  auto [slv3, c5] = s.SbaRead64WithCs(kAxiSlvErrCsr);
  auto [prt3, c6] = s.SbaRead64WithCs(kAxiPrtErrCsr);
  (void)c5; (void)c6;
  Check(s.dut->mailbox0_o == 4 && (((sba_rl_cs >> 12) & 7u) == 2u) && (slv3 == slv1) &&
        (((prt3 >> 32) & 0xFFFFu) == 2u) && (((prt3 >> 50) & 1u) == 1u),
        "P1-L2-05: Missing RLAST on NC & SBA single-beat reads increments proto.rlast=2 (slv unchanged)");

  // 2d. Unexpected BID on SBA write (BRESP=OKAY)
  mode = InjMode::BadBid;
  uint32_t bid_cs = s.SbaWrite64WithCs(kRamTest, 0x2222ULL);
  mode = InjMode::None;
  auto [slv4, c7] = s.SbaRead64WithCs(kAxiSlvErrCsr);
  auto [prt4, c8] = s.SbaRead64WithCs(kAxiPrtErrCsr);
  (void)c7; (void)c8;
  Check((((bid_cs >> 12) & 7u) == 2u) && (slv4 == slv1) &&
        (((prt4 >> 16) & 0xFFFFu) == 1u) && (((prt4 >> 49) & 1u) == 1u),
        "P1-L2-05: Unexpected BID on SBA write increments proto.bid=1 (slv unchanged)");

  // 3. Bounded completion under heavy finite stalls (12-16 cycles on ALL 5 AXI channels!)
  s.fixed_ar_stall = 12; s.fixed_r_delay = 14; s.fixed_aw_stall = 12; s.fixed_w_stall = 10; s.fixed_b_delay = 14;
  s.RamWrite64(kSyncPage + 32, 5);
  for (int i = 0; i < 40000 && s.dut->mailbox1_o != 0x600D && s.last_retire_pc[1] != h1_bad; ++i) s.Tick();
  auto [st_sba_val, st_sba_cs] = s.SbaRead64WithCs(kNcPage + 0x200ULL + 5ULL * 8ULL);
  const bool stall_ok = (s.dut->mailbox1_o == 0x600D) && (s.last_retire_pc[1] != h1_bad) &&
                        (st_sba_val == 0x57A1100000000005ULL) && !((st_sba_cs >> 12) & 7u) &&
                        !((st_sba_cs >> 21) & 1u) && (s.proto_errors == 0);
  std::printf("P1_L2_05_HYGIENE_STALL slv_csr=0x%08llx proto_csr=0x%016llx stall_ok=%u proto_err=%u\n",
              (unsigned long long)slv4, (unsigned long long)prt4, stall_ok, s.proto_errors);
  Check(stall_ok, "P1-L2-03(f)/P1-L2-05: Bounded completion under heavy 5-channel finite stalls");
}

} // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::string only;
  for (int i = 1; i + 1 < argc; ++i) {
    if (std::string(argv[i]) == "--suite") only = argv[i + 1];
  }
  std::printf("==========================================================================\n");
  std::printf(" Wave 26 Track 2A Cluster Closure Suite (L2 Burst Clamp + P1-L2-03/05)\n");
  std::printf("==========================================================================\n");

  // Suite 1: P0 Extension — ALL 12 phases of L2 multi-beat burst clamp + same-bank & cross-bank Y
  if (only.empty() || only == "l2_burst" || only == "l2_one") {
    const std::vector<std::string> kAllPhases = (only == "l2_one")
        ? std::vector<std::string>{"aw_held"}
        : std::vector<std::string>{"before_offer", "aw_held", "w0", "w1", "w2", "w3", "w4", "w5", "w6", "w7_wlast", "wait_b", "wait_b_err"};
    for (const auto& ph : kAllPhases) {
      RunL2BurstClampCase(ph, true /* same_bank */);
    }
    if (only != "l2_one") {
      for (const char* ph : {"before_offer", "aw_held", "w3", "w7_wlast", "wait_b", "wait_b_err"}) {
        RunL2BurstClampCase(ph, false /* cross_bank */);
      }
    }
  }

  // Suite 2: P1-L2-03(a)+(b)+(c)
  if (only.empty() || only == "quarantine") RunQuarantineEscalationAndPeerBank();

  // Suite 3: P1-L2-03(d)
  if (only.empty() || only == "mid_wait_r") {
    RunMidWaitRQuarantine(false /* NC */);
    RunMidWaitRQuarantine(true  /* SBA */);
  }

  // Suite 4: P1-L2-03(e)+(f) & P1-L2-05
  if (only.empty() || only == "hygiene") RunSbaMmioAxiHygieneAndStalls();

  std::printf("==========================================================================\n");
  std::printf(" W26 TRACK 2A CLOSURE SUMMARY: %d passed, %d failed\n", g_pass, g_fail);
  std::printf("==========================================================================\n");
  return g_fail ? 1 : 0;
}
