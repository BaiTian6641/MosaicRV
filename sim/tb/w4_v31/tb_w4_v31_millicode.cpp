// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/w4_v31/tb_w4_v31_millicode.cpp -- W4 Chimera-Omni v3.1 Phase 5A
// Live Full-Core Verification Testbench for <= 16 KiB Write-Locked Native
// RV64 Millicode ROM on canonical `Vw4_chimera_mpu_top` (`SKU=W4_STD_PROD`),
// verified on BOTH `H0` (`USE_ICS55_HARD_SRAM=0`) and `H1`
// (`USE_ICS55_HARD_SRAM=1`, real official ICsprout55 `.v` SRAM models under
// `--timing`) with bit-exact 0-byte `H0 == H1` parity!
//
// Proves LIVE on fresh `Vw4_chimera_mpu_top`:
//   Suite 0: <= 16 KiB Millicode ROM Header, Dispatch Table, On-Core Castagnoli
//            CRC-32C Self-Check (Positive + 1-Bit Tamper Negative Control),
//            and PMP Write-Lock Protection (S-mode store to ROM -> mcause=7!).
//   Suite 1: Pillar 1 -- All 600 Diverse FP80 x87 Transcendental & Remainder
//            Vectors (FSIN, FCOS, FSINCOS, FPTAN, FPATAN, F2XM1, FYL2X,
//            FYL2XP1, FPREM, FPREM1) + Multi-Step Partial FPREM Convergence
//            + Live Cold & Warm L1I/L1D Cycle Benchmarks!
//   Suite 2: Pillar 2 -- RVV 1.0 Hardware-Accelerated x86 String Ops
//            (REP MOVSB DF=0/1 & Overlap, REP STOSB DF=0/1, REPE/REPNE CMPSB
//            DF=0/1, REPE/REPNE SCASB DF=0/1) across 0B, 1B, unaligned
//            7/15/31/63B, 256B, 4096B + Live Bytes/Cycle!
//   Suite 3: Pillar 3 -- Fast-Path HS-Mode Guest IDT / Virtual Interrupt
//            Injection (HS->VS 40B frame, HS->VU 48B frame + err code, 4x
//            fault-safe stack bounds/underflow/align rejections, live hardware
//            hvip -> VS interrupt delivery, and exact round-trip cycle count!).
// ============================================================================

#include <verilated.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <iomanip>
#include <memory>
#include <sstream>
#include <string>
#include <unordered_map>
#include <vector>

#include "Vw4_chimera_mpu_top.h"
#include "millicode_abi.h"
#include "millicode_v31_rom.h"
#include "fp80_test_vectors.h"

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
// CSRs & Physical Memory Map
// ============================================================================
constexpr uint16_t CSR_SSTATUS    = 0x100;
constexpr uint16_t CSR_SIE        = 0x104;
constexpr uint16_t CSR_STVEC      = 0x105;
constexpr uint16_t CSR_SCOUNTEREN = 0x106;
constexpr uint16_t CSR_SEPC       = 0x141;
constexpr uint16_t CSR_SCAUSE     = 0x142;
constexpr uint16_t CSR_STVAL      = 0x143;
constexpr uint16_t CSR_SIP        = 0x144;
constexpr uint16_t CSR_VSSTATUS   = 0x200;
constexpr uint16_t CSR_VSIE       = 0x204;
constexpr uint16_t CSR_VSTVEC     = 0x205;
constexpr uint16_t CSR_VSEPC      = 0x241;
constexpr uint16_t CSR_VSCAUSE    = 0x242;
constexpr uint16_t CSR_VSTVAL     = 0x243;
constexpr uint16_t CSR_VSIP       = 0x244;
constexpr uint16_t CSR_MSTATUS    = 0x300;
constexpr uint16_t CSR_MEDELEG    = 0x302;
constexpr uint16_t CSR_MIDELEG    = 0x303;
constexpr uint16_t CSR_MTVEC      = 0x305;
constexpr uint16_t CSR_MCOUNTEREN = 0x306;
constexpr uint16_t CSR_MEPC       = 0x341;
constexpr uint16_t CSR_MCAUSE     = 0x342;
constexpr uint16_t CSR_MTVAL      = 0x343;
constexpr uint16_t CSR_PMPCFG0    = 0x3A0;
constexpr uint16_t CSR_PMPADDR0   = 0x3B0;
constexpr uint16_t CSR_PMPADDR1   = 0x3B1;
constexpr uint16_t CSR_PMPADDR2   = 0x3B2;
constexpr uint16_t CSR_HSTATUS    = 0x600;
constexpr uint16_t CSR_HEDELEG    = 0x602;
constexpr uint16_t CSR_HIDELEG    = 0x603;
constexpr uint16_t CSR_HIE        = 0x604;
constexpr uint16_t CSR_HCOUNTEREN = 0x606;
constexpr uint16_t CSR_HVIP       = 0x645;
constexpr uint16_t CSR_MCYCLE     = 0xB00;
constexpr uint16_t CSR_CYCLE      = 0xC00;

constexpr uint64_t kResetPa       = 0x80000000ULL;
constexpr uint64_t kTrapMPa       = 0x80004000ULL;
constexpr uint64_t kRomPa         = 0x80008000ULL; // 16 KiB write-locked ROM [0x80008000, 0x8000C000)
constexpr uint64_t kRomCopyPa     = 0x8000C000ULL; // Copy for 1-bit tamper negative control
constexpr uint64_t kResultPa      = 0x80010000ULL;
constexpr uint64_t kTohostPa      = 0x80018000ULL;
constexpr uint64_t kStackTopPa    = 0x80030000ULL;
constexpr uint64_t kVecInPa       = 0x80040000ULL; // 600 * 40B = 24,000 B
constexpr uint64_t kVecOutPa      = 0x80050000ULL; // 600 * 40B = 24,000 B
constexpr uint64_t kStrBufAPa     = 0x80060000ULL;
constexpr uint64_t kStrBufBPa     = 0x80064000ULL;
constexpr uint64_t kIdtCodeHsPa   = 0x80070000ULL;
constexpr uint64_t kIdtCodeVsPa   = 0x80071000ULL;
constexpr uint64_t kIdtCodeVuPa   = 0x80072000ULL;
constexpr uint64_t kIdtVsIrqPa    = 0x80073000ULL;
constexpr uint64_t kIdtDescPa     = 0x80074000ULL;
constexpr uint64_t kIdtHsIrqPa    = 0x80075000ULL;
constexpr uint64_t kGuestStkLoPa  = 0x80078000ULL;
constexpr uint64_t kGuestStkHiPa  = 0x8007A000ULL;

constexpr uint64_t kJumpBasePa    = kRomPa + MILLICODE_JUMP_TABLE_OFF;

// ============================================================================
// Sparse Backing RAM + Minimal RV64 Assembler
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
    // Support arbitrary 2-byte aligned RVC fetches crossing 4B/8B boundaries!
    uint32_t v = 0;
    for (int b = 0; b < 4; ++b) {
      v |= static_cast<uint32_t>(Read8(addr + static_cast<uint64_t>(b))) << (8 * b);
    }
    return v;
  }
  uint8_t Read8(uint64_t addr) const {
    const uint64_t w = Read64(addr & ~7ULL);
    return static_cast<uint8_t>((w >> ((addr & 7ULL) * 8ULL)) & 0xFFULL);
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
  void LoadBytes(uint64_t base, const uint8_t* data, size_t len) {
    for (size_t i = 0; i < len; ++i) {
      Write8(base + i, data[i]);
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

  void Add(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x00, rs2, rs1, 0, rd, 0x33)); }
  void Sub(uint32_t rd, uint32_t rs1, uint32_t rs2)  { W(R(0x20, rs2, rs1, 0, rd, 0x33)); }
  void Or(uint32_t rd, uint32_t rs1, uint32_t rs2)   { W(R(0x00, rs2, rs1, 6, rd, 0x33)); }
  void Andi(uint32_t rd, uint32_t rs1, int32_t imm)  { W(I(imm, rs1, 7, rd, 0x13)); }
  void Addi(uint32_t rd, uint32_t rs1, int32_t imm)  { W(I(imm, rs1, 0, rd, 0x13)); }
  void Slli(uint32_t rd, uint32_t rs1, uint32_t sh)  { W(I(static_cast<int32_t>(sh & 63u), rs1, 1, rd, 0x13)); }
  void Srli(uint32_t rd, uint32_t rs1, uint32_t sh)  { W(I(static_cast<int32_t>(sh & 63u), rs1, 5, rd, 0x13)); }
  void Lui(uint32_t rd, uint32_t imm20)              { W(U(imm20, rd, 0x37)); }
  void Lwu(uint32_t rd, uint32_t rs1, int32_t imm)   { W(I(imm, rs1, 6, rd, 0x03)); }
  void Ld(uint32_t rd, uint32_t rs1, int32_t imm)    { W(I(imm, rs1, 3, rd, 0x03)); }
  void Sd(uint32_t rs2, uint32_t rs1, int32_t imm)   { W(S(imm, rs2, rs1, 3, 0x23)); }
  void Beq(uint32_t rs1, uint32_t rs2, int32_t off)  { W(B(off, rs2, rs1, 0)); }
  void Bne(uint32_t rs1, uint32_t rs2, int32_t off)  { W(B(off, rs2, rs1, 1)); }
  void Bltu(uint32_t rs1, uint32_t rs2, int32_t off) { W(B(off, rs2, rs1, 6)); }
  void Jal(uint32_t rd, int32_t off)                 { W(J(off, rd)); }
  void Jalr(uint32_t rd, uint32_t rs1, int32_t imm)  { W(I(imm, rs1, 0, rd, 0x67)); }
  void Csrrw(uint32_t rd, uint32_t csr, uint32_t rs) { W(I(static_cast<int32_t>(csr), rs, 1, rd, 0x73)); }
  void Csrrs(uint32_t rd, uint32_t csr, uint32_t rs) { W(I(static_cast<int32_t>(csr), rs, 2, rd, 0x73)); }
  void Csrrc(uint32_t rd, uint32_t csr, uint32_t rs) { W(I(static_cast<int32_t>(csr), rs, 3, rd, 0x73)); }
  void Ecall()       { W(0x00000073u); }
  void Mret()        { W(0x30200073u); }
  void Sret()        { W(0x10200073u); }
  void Wfi()         { W(0x10500073u); }
  void Fence()       { W(0x0FF0000Fu); }
  void CboFlush(uint32_t rs1) { W(I(0x002, rs1, 2, 0, 0x0F)); }
  void Nop()         { Addi(0, 0, 0); }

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

  void EmitEnableFpVec() {
    // Enable mstatus.FS = Initial (1<<13) and mstatus.VS = Initial (1<<9)
    Li32(5, (1u << 13) | (1u << 9));
    Csrrs(0, CSR_MSTATUS, 5);
    Li32(2, static_cast<uint32_t>(kStackTopPa)); // sp
  }

  void EmitCallMilli(uint32_t entry_id, uint32_t tmp = 30) {
    Li32(tmp, static_cast<uint32_t>(kJumpBasePa + 4u * entry_id));
    Jalr(1, tmp, 0);
  }

  void EmitFlushRange(uint64_t base, uint32_t n_lines) {
    Fence();
    Li32(28, static_cast<uint32_t>(base));
    Li32(29, n_lines);
    const uint64_t lbl = pc_;
    CboFlush(28);
    Addi(28, 28, 64);
    Addi(29, 29, -1);
    Bne(29, 0, static_cast<int32_t>(lbl - pc_));
    Fence();
  }

  void EmitTohostExit(uint64_t code = 1) {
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
// Canonical `Vw4_chimera_mpu_top` Timing-Safe Runner (H0 == H1)
// ============================================================================
struct SimRes {
  bool     halted         = false;
  bool     seip_triggered = false;
  uint64_t cycles         = 0;
  uint64_t tohost         = 0;
  uint64_t trap_cnt       = 0;
  uint64_t commits        = 0;
  uint64_t im_reqs        = 0;
  uint64_t im_byp         = 0;
  uint64_t dm_reqs        = 0;
};

SimRes RunCoreSim(SparseRam* ram, uint64_t max_cycles = 2000000ULL, bool trace_window = false,
                  uint64_t seip_trigger_pc = 0ULL) {
  auto ctx = std::make_unique<VerilatedContext>();
  auto dut = std::make_unique<Vw4_chimera_mpu_top>(ctx.get());

  auto Advance = [&](uint64_t delta) {
    const uint64_t target = ctx->time() + delta;
    while (dut->eventsPending()) {
      const uint64_t nxt = dut->nextTimeSlot();
      if (nxt > target) break;
      ctx->time(nxt);
      dut->eval();
    }
    ctx->time(target);
  };

  auto RawTick = [&]() {
    dut->clk_i = 0;
    dut->eval();
    Advance(200);
    dut->clk_i = 1;
    dut->eval();
    Advance(300);
    dut->clk_i = 0;
    dut->eval();
    Advance(100);
  };

  dut->clk_i = 0;
  dut->rst_ni = 0;
  dut->cache_en_i = 1;
  dut->fab_dyn_i = 1;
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
  dut->coh_cmo_ready_i = 1;
  dut->l2uoc_mem_req_ready_i = 1;
  dut->l2uoc_mem_rsp_valid_i = 0;
  dut->eval();
  Advance(200);
  for (int i = 0; i < 6; ++i) RawTick();
  dut->rst_ni = 1;
  for (int i = 0; i < 16 && dut->rst_sync_o != 0; ++i) RawTick();

  struct ImBeat { uint64_t rdata; uint8_t id, ep, len; uint64_t rdy; };
  struct DmBeat { uint64_t rdata; uint64_t rdy; };
  std::deque<ImBeat> im_q;
  std::deque<DmBeat> dm_q;
  SimRes res{};
  int drain = 0;
  uint64_t last_im_a = 0;
  bool seip_latched = false;

  for (uint64_t cyc = 0; cyc < max_cycles; ++cyc) {
    dut->clk_i = 0;
    dut->rst_ni = 1;
    dut->cache_en_i = 1;
    dut->fab_dyn_i = 1;
    dut->fab_sched_mode_i = 0;
    dut->fe_bpu_en_i = 1;
    dut->fe_fast_fetch_en_i = 1;
    dut->coh_cmo_ready_i = 1;
    dut->l2uoc_mem_req_ready_i = 1;
    dut->mtime_i = 0x100000000ULL + cyc;
    if (seip_trigger_pc != 0ULL && dut->arch_pc_o == seip_trigger_pc) {
      seip_latched = true;
      res.seip_triggered = true;
    }
    dut->irq_seip_i = seip_latched ? 1 : 0;
    dut->imem_req_ready_i = (im_q.size() < 4u) ? 1 : 0;
    dut->dmem_req_ready_i = (dm_q.size() < 4u) ? 1 : 0;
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
    Advance(200);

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

    dut->clk_i = 1;
    dut->eval();
    Advance(300);

    dut->clk_i = 0;
    dut->eval();
    Advance(100);

    (void)trace_window;
    if (trap_now) ++res.trap_cnt;

    if (im_rsp) im_q.pop_front();
    if (im_req) {
      last_im_a = im_a;
      ++res.im_reqs;
      ImBeat b{};
      if (im_sz >= 3u) {
        b.rdata = ram->Read64(im_a & ~7ULL);
        b.len   = 4;
      } else {
        ++res.im_byp;
        const uint32_t w = ram->Read32(im_a);
        b.rdata = w;
        b.len   = ((w & 3u) == 3u) ? 4 : 2;
      }
      b.id = im_id; b.ep = im_ep; b.rdy = cyc + 1ULL;
      im_q.push_back(b);
    }

    if (dm_rsp) dm_q.pop_front();
    if (dm_req) {
      ++res.dm_reqs;
      DmBeat b{};
      if (dm_we) {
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

    res.cycles = cyc + 1ULL;
    res.commits = dut->commit_ctr_o;
    if (drain > 0) {
      if (--drain == 0) {
        res.halted = true;
        break;
      }
    }
  }
  if (!res.halted) {
    std::fprintf(stderr, "  [TIMEOUT] cycles=%llu commits=%llu traps=%llu im=%llu(byp=%llu) dm=%llu pc=0x%016llx last_im_a=0x%016llx\n",
                 static_cast<unsigned long long>(res.cycles),
                 static_cast<unsigned long long>(res.commits),
                 static_cast<unsigned long long>(res.trap_cnt),
                 static_cast<unsigned long long>(res.im_reqs),
                 static_cast<unsigned long long>(res.im_byp),
                 static_cast<unsigned long long>(res.dm_reqs),
                 static_cast<unsigned long long>(dut->arch_pc_o),
                 static_cast<unsigned long long>(last_im_a));
  }
  return res;
}

uint32_t HostCrc32c(const uint8_t* data, size_t len) {
  uint32_t crc = 0xFFFFFFFFU;
  for (size_t i = 0; i < len; ++i) {
    uint8_t b = (i >= 16 && i < 20) ? 0u : data[i];
    crc ^= b;
    for (int k = 0; k < 8; ++k) {
      crc = (crc >> 1) ^ ((crc & 1u) ? 0x82F63B78U : 0u);
    }
  }
  return ~crc;
}

// Collected metrics for JSON output
struct Fp80OutRec {
  uint64_t m0, se0, m1, se1, st;
};
std::vector<Fp80OutRec> g_fp80_outs;
struct OpCycleRec {
  std::string name;
  uint64_t cold_cyc;
  uint64_t warm_cyc_x8;
  double   warm_cyc;
};
std::vector<OpCycleRec> g_fp80_cycles;
struct StrMetricRec {
  std::string name;
  uint64_t bytes;
  uint64_t cycles;
  double   bytes_per_cycle;
};
std::vector<StrMetricRec> g_str_metrics;
uint64_t g_idt_vs_cycles = 0;
uint64_t g_idt_vu_cycles = 0;
uint64_t g_idt_vs_warm_cycles = 0;
uint64_t g_idt_vu_warm_cycles = 0;

// ============================================================================
// Suite 0: <= 16 KiB ROM Header, On-Core CRC-32C & PMP Write-Lock Protection
// ============================================================================
void RunSuite0_RomIntegrityAndWriteLock() {
  std::printf("[SUITE 0] <= 16 KiB Millicode ROM CRC-32C Self-Check, 1-Bit Tamper Control & PMP Write-Lock\n");

  Check(MILLICODE_V31_ROM_SIZE_BYTES <= MILLICODE_MAX_BYTES, "S0: ROM size <= 16,384 bytes");
  const uint32_t host_crc = HostCrc32c(kMillicodeV31Rom, MILLICODE_V31_ROM_SIZE_BYTES);
  CheckEq(host_crc, MILLICODE_V31_ROM_CRC32C, "S0: Host Castagnoli CRC-32C matches header");

  SparseRam ram;
  ram.LoadBytes(kRomPa, kMillicodeV31Rom, MILLICODE_V31_ROM_SIZE_BYTES);
  // Tampered copy: flip 1 bit in middle of ROM
  ram.LoadBytes(kRomCopyPa, kMillicodeV31Rom, MILLICODE_V31_ROM_SIZE_BYTES);
  ram.Write8(kRomCopyPa + 0x1234, static_cast<uint8_t>(ram.Read8(kRomCopyPa + 0x1234) ^ 0x08u));

  // M-mode trap handler at kTrapMPa: exit cleanly on S-ecall (mcause=9), else record faulting store & advance
  {
    RvAsm t(&ram, kTrapMPa);
    t.Csrrs(29, CSR_MCAUSE, 0);
    t.Addi(30, 0, 9);
    const uint64_t bne_pos = t.pc();
    t.Bne(29, 30, 0);
    t.EmitFlushRange(kResultPa, 4);
    t.EmitTohostExit(1);
    t.Patch(bne_pos, RvAsm::B(static_cast<int32_t>(t.pc() - bne_pos), 30, 29, 1));
    t.Li32(28, static_cast<uint32_t>(kResultPa));
    t.Sd(29, 28, 32);              // result[4] = trap mcause (expect 7 = Store Access Fault!)
    t.Csrrs(29, CSR_MTVAL, 0);
    t.Sd(29, 28, 40);              // result[5] = trap mtval  (expect kRomPa)
    t.Csrrs(29, CSR_MEPC, 0);
    t.Addi(29, 29, 4);             // advance past faulting store
    t.Csrrw(0, CSR_MEPC, 29);
    t.Mret();
  }

  // S-mode write-lock probe at 0x80006000: tries to write to kRomPa (PMP R+X, W=0 -> faults mcause=7!)
  constexpr uint64_t kSProbePa = 0x80006000ULL;
  {
    RvAsm s(&ram, kSProbePa);
    s.Li32(10, static_cast<uint32_t>(kRomPa));
    s.Li32(11, 0xDEADBEEFu);
    s.Sd(11, 10, 0);               // MUST TRAP mcause=7 (Store Access Fault)!
    // Read back ROM word 0 to confirm untouched
    s.Lwu(12, 10, 0);
    s.Li32(13, static_cast<uint32_t>(kResultPa));
    s.Sd(12, 13, 48);              // result[6] == MILLICODE_MAGIC
    s.Ecall();                     // S-mode ecall -> M-mode clean exit
  }

  // Main M-mode driver at kResetPa
  {
    RvAsm a(&ram, kResetPa);
    a.EmitEnableFpVec();
    a.Li32(5, static_cast<uint32_t>(kTrapMPa));
    a.Csrrw(0, CSR_MTVEC, 5);

    // 1. Positive CRC-32C verification on real kRomPa
    a.Li32(10, static_cast<uint32_t>(kRomPa));
    a.EmitCallMilli(MILLI_ID_VERIFY_CRC32C);
    a.Li32(18, static_cast<uint32_t>(kResultPa));
    a.Sd(10, 18, 0);               // result[0] = 0 (PASS)
    a.Sd(11, 18, 8);               // result[1] = computed CRC-32C

    // 2. Negative control: 1-bit tampered ROM copy
    a.Li32(10, static_cast<uint32_t>(kRomCopyPa));
    a.EmitCallMilli(MILLI_ID_VERIFY_CRC32C);
    a.Sd(10, 18, 16);              // result[2] = 1 (CAUGHT!)
    a.Sd(11, 18, 24);              // result[3] = bad CRC != expected

    // 3. Configure PMP Write-Lock:
    //    PMP0 = NAPOT 16 KiB [0x80008000, 0x8000C000) -> R=1, W=0, X=1 (0x1D)!
    //    PMP1 = NAPOT all physical memory             -> R=1, W=1, X=1 (0x1F)
    //    NAPOT encoding for 16 KiB (2^14): (base >> 2) | ((16384/8) - 1) = (base >> 2) | 0x7FF
    const uint64_t pmp0_addr = (kRomPa >> 2) | 0x7FFULL;
    a.Li64(5, pmp0_addr);
    a.Csrrw(0, CSR_PMPADDR0, 5);
    a.Li64(5, 0x3FFFFFFFFFFFFFULL);
    a.Csrrw(0, CSR_PMPADDR1, 5);
    // pmpcfg0: entry0 = 0x1D (A=NAPOT(3), X=1, W=0, R=1), entry1 = 0x1F (A=NAPOT(3), R|W|X)
    a.Li32(5, (0x1Fu << 8) | 0x1Du);
    a.Csrrw(0, CSR_PMPCFG0, 5);

    // Drop into S-mode (MPP=1) at kSProbePa to prove hardware write-lock!
    a.Li32(5, static_cast<uint32_t>(kSProbePa));
    a.Csrrw(0, CSR_MEPC, 5);
    a.Li32(5, 3u << 11);
    a.Csrrc(0, CSR_MSTATUS, 5);
    a.Li32(5, 1u << 11);           // MPP = S (1)
    a.Csrrs(0, CSR_MSTATUS, 5);
    a.Mret();
  }

  auto res = RunCoreSim(&ram, 600000ULL);
  if (!res.halted) {
    std::fprintf(stderr, "  [DIAG] S0 timeout: cycles=%llu traps=%llu tohost=%llu\n",
                 static_cast<unsigned long long>(res.cycles),
                 static_cast<unsigned long long>(res.trap_cnt),
                 static_cast<unsigned long long>(res.tohost));
  }
  Check(res.halted && res.tohost == 1, "S0: ROM integrity & PMP write-lock sim completed");
  CheckEq(ram.Read64(kResultPa + 0),  0ULL,                      "S0: On-core CRC-32C valid ROM returns 0");
  CheckEq(ram.Read64(kResultPa + 8),  MILLICODE_V31_ROM_CRC32C,  "S0: On-core computed CRC-32C matches exact ROM CRC");
  CheckEq(ram.Read64(kResultPa + 16), 1ULL,                      "S0: 1-bit tamper NEGATIVE CONTROL caught (ret=1)");
  Check(ram.Read64(kResultPa + 24) != MILLICODE_V31_ROM_CRC32C,  "S0: Tampered CRC differs from golden");
  CheckEq(ram.Read64(kResultPa + 32), 7ULL,                      "S0: PMP write-lock traps S-mode write to ROM (mcause=7)");
  CheckEq(ram.Read64(kResultPa + 40), kRomPa,                    "S0: PMP write-lock exact faulting mtval == kRomPa");
  CheckEq(ram.Read64(kResultPa + 48), MILLICODE_MAGIC,           "S0: Write-locked ROM magic intact after blocked write");

  // P1-2 Regressions: Hostile header / NULL / alignment / truncation / 32b-wrap checks
  auto RunCrcNeg = [&](const std::vector<uint8_t>& img, uint64_t arg_addr) -> uint64_t {
    SparseRam nram;
    nram.LoadBytes(kRomPa, kMillicodeV31Rom, MILLICODE_V31_ROM_SIZE_BYTES);
    if (!img.empty()) nram.LoadBytes(kRomCopyPa, img.data(), img.size());
    RvAsm na(&nram, kResetPa);
    na.EmitEnableFpVec();
    na.Li64(10, arg_addr);
    na.EmitCallMilli(MILLI_ID_VERIFY_CRC32C);
    na.Li32(18, static_cast<uint32_t>(kResultPa));
    na.Sd(10, 18, 0);
    na.EmitFlushRange(kResultPa, 2);
    na.EmitTohostExit(1);
    auto nres = RunCoreSim(&nram, 200000ULL);
    Check(nres.halted && nres.tohost == 1 && nres.trap_cnt == 0, "S0-P1-2: CRC negative sim completed cleanly");
    return nram.Read64(kResultPa + 0);
  };
  auto PatchU32 = [](std::vector<uint8_t>& v, size_t off, uint32_t val) {
    v[off + 0] = static_cast<uint8_t>(val & 0xFFu);
    v[off + 1] = static_cast<uint8_t>((val >> 8) & 0xFFu);
    v[off + 2] = static_cast<uint8_t>((val >> 16) & 0xFFu);
    v[off + 3] = static_cast<uint8_t>((val >> 24) & 0xFFu);
  };
  std::vector<uint8_t> base_img(kMillicodeV31Rom, kMillicodeV31Rom + MILLICODE_V31_ROM_SIZE_BYTES);
  CheckEq(RunCrcNeg({}, 0ULL), 4ULL, "S0-P1-2: NULL rom_base explicitly rejected (ret=4)");
  {
    auto v = base_img;
    PatchU32(v, 4, 0xDEAD0001u);
    PatchU32(v, 16, HostCrc32c(v.data(), v.size()));
    CheckEq(RunCrcNeg(v, kRomCopyPa), 4ULL, "S0-P1-2: Bad version with valid CRC rejected (ret=4)");
  }
  {
    std::vector<uint8_t> v(base_img.begin(), base_img.begin() + 0xC1);
    PatchU32(v, 8, 0xC1u);
    PatchU32(v, 16, HostCrc32c(v.data(), v.size()));
    CheckEq(RunCrcNeg(v, kRomCopyPa), 3ULL, "S0-P1-2: Unaligned size_bytes with valid CRC rejected (ret=3)");
  }
  {
    std::vector<uint8_t> v(base_img.begin(), base_img.begin() + 0xC0);
    PatchU32(v, 8, 0xC0u);
    PatchU32(v, 16, HostCrc32c(v.data(), v.size()));
    CheckEq(RunCrcNeg(v, kRomCopyPa), 3ULL, "S0-P1-2: Truncated 0xC0 image with valid CRC rejected (ret=3)");
  }
  {
    auto v = base_img;
    PatchU32(v, 12, 15u);
    PatchU32(v, 16, HostCrc32c(v.data(), v.size()));
    CheckEq(RunCrcNeg(v, kRomCopyPa), 4ULL, "S0-P1-2: Bad entry_count with valid CRC rejected (ret=4)");
  }
  {
    std::vector<uint8_t> v(base_img.begin(), base_img.begin() + 0xC0);
    PatchU32(v, 8, 0xC0u);
    PatchU32(v, 32, 0xFFFFFF00u);
    PatchU32(v, 36, 0x00000100u);
    PatchU32(v, 16, HostCrc32c(v.data(), v.size()));
    CheckEq(RunCrcNeg(v, kRomCopyPa), 3ULL, "S0-P1-2: 32-bit code+rodata wrap attempt rejected (ret=3)");
  }

  std::printf("  ROM size=%u/16384 B | CRC-32C=0x%08X | S0 cycles=%llu (commits=%llu) | Tamper + 6x P1-2 Header Checks + PMP write-lock verified!\n",
              MILLICODE_V31_ROM_SIZE_BYTES, MILLICODE_V31_ROM_CRC32C,
              static_cast<unsigned long long>(res.cycles),
              static_cast<unsigned long long>(res.commits));
}

// ============================================================================
// Suite 1: Pillar 1 -- All 600 FP80 x87 Vectors + Cold/Warm Cycle Benchmarks
// ============================================================================
void RunSuite1_Fp80Transcendentals(bool run_600 = true) {
  std::printf("[SUITE 1] Pillar 1: 600 FP80 x87 Vectors + Partial FPREM Convergence + Live Cold/Warm Cycles\n");

  // Part 1A: Run all 600 vectors in one live W4 simulation + multi-step partial FPREM convergence
  if (run_600) {
    SparseRam ram;
    ram.LoadBytes(kRomPa, kMillicodeV31Rom, MILLICODE_V31_ROM_SIZE_BYTES);

    // Pack 600 input vectors (40 bytes each: op, a_m, a_se, b_m, b_se)
    for (uint32_t i = 0; i < FP80_TEST_VEC_COUNT; ++i) {
      const uint64_t base = kVecInPa + static_cast<uint64_t>(i) * 40ULL;
      ram.Write64(base + 0,  kFp80TestVecs[i].op);
      ram.Write64(base + 8,  kFp80TestVecs[i].a_m);
      ram.Write64(base + 16, kFp80TestVecs[i].a_se);
      ram.Write64(base + 24, kFp80TestVecs[i].b_m);
      ram.Write64(base + 32, kFp80TestVecs[i].b_se);
    }

    RvAsm a(&ram, kResetPa);
    a.EmitEnableFpVec();
    // s2 (x18) = in_ptr, s3 (x19) = out_ptr, s4 (x20) = count, s5 (x21) = jump_base
    a.Li32(18, static_cast<uint32_t>(kVecInPa));
    a.Li32(19, static_cast<uint32_t>(kVecOutPa));
    a.Li32(20, FP80_TEST_VEC_COUNT);
    a.Li32(21, static_cast<uint32_t>(kJumpBasePa));

    const uint64_t loop_pc = a.pc();
    a.Ld(5, 18, 0);                // t0 = op
    a.Ld(10, 18, 8);               // a0 = a_m
    a.Ld(11, 18, 16);              // a1 = a_se
    // Check 1-arg ops (op <= 3 || op == 5) vs 2-arg ops (op == 4 || op >= 6)
    a.Addi(6, 0, 4);
    const uint64_t br_is_atan = a.pc();
    a.Beq(5, 6, 0);
    a.Addi(6, 0, 6);
    const uint64_t br_is_1arg = a.pc();
    a.Bltu(5, 6, 0);               // op < 6 && op != 4 -> 1-arg!

    // 2-arg call: a2=b_m, a3=b_se, a4=out_ptr
    const uint64_t lbl_2arg = a.pc();
    a.Patch(br_is_atan, RvAsm::B(static_cast<int32_t>(lbl_2arg - br_is_atan), 6, 5, 0));
    a.Ld(12, 18, 24);              // a2 = b_m
    a.Ld(13, 18, 32);              // a3 = b_se
    a.Addi(14, 19, 0);             // a4 = out_ptr
    const uint64_t j_do_call = a.pc();
    a.Jal(0, 0);

    // 1-arg call: a2=out_ptr
    const uint64_t lbl_1arg = a.pc();
    a.Patch(br_is_1arg, RvAsm::B(static_cast<int32_t>(lbl_1arg - br_is_1arg), 6, 5, 6));
    a.Addi(12, 19, 0);             // a2 = out_ptr

    const uint64_t lbl_call = a.pc();
    a.Patch(j_do_call, RvAsm::J(static_cast<int32_t>(lbl_call - j_do_call), 0));
    a.Slli(5, 5, 2);               // op * 4
    a.Add(5, 21, 5);               // kJumpBasePa + 4*op
    a.Jalr(1, 5, 0);               // call millicode entry!

    a.Addi(18, 18, 40);
    a.Addi(19, 19, 40);
    a.Addi(20, 20, -1);
    a.Bne(20, 0, static_cast<int32_t>(loop_pc - a.pc()));

    // Multi-step partial FPREM convergence loop: 2^500 * 1.5 mod 3.0 == 0.0 (exact, 9 steps!)
    // a = 3 * 2^499 = {0xC000000000000000, 16383 + 499}, b = 3.0 = {0xC000000000000000, 16383 + 1}
    // Wait: use 2^500 + 2.25 = exact? Better: 2^500 mod 7.0!
    // 2^3 == 1 mod 7, 500 = 3*166 + 2 -> 2^500 mod 7 == 4.0 EXACT! And Q mod 8:
    // (2^500 - 4) / 7 = 4 * (2^498 - 1) / 7 -> 2^498 - 1 is odd, so *4 == 4 mod 8 -> Q mod 8 == 4 (C0=1,C3=0,C1=0)!
    a.Li64(22, 0x8000000000000000ULL);         // s6 = cur_a_m (2^500)
    a.Li32(23, 16383u + 500u);                 // s7 = cur_a_se
    a.Li64(24, 0xE000000000000000ULL);         // s8 = b_m (7.0 = 1.75 * 2^2)
    a.Li32(25, 16383u + 2u);                   // s9 = b_se
    a.Li32(26, 0);                             // s10 = step counter
    a.Li32(27, static_cast<uint32_t>(kResultPa));
    const uint64_t prem_loop = a.pc();
    a.Addi(10, 22, 0);
    a.Addi(11, 23, 0);
    a.Addi(12, 24, 0);
    a.Addi(13, 25, 0);
    a.Addi(14, 27, 0);
    a.EmitCallMilli(MILLI_ID_FPREM);
    a.Addi(26, 26, 1);
    a.Ld(22, 27, 0);                           // new a_m
    a.Ld(23, 27, 8);                           // new a_se
    a.Ld(5,  27, 32);                          // status
    a.Andi(5, 5, 4);                           // C2 bit
    a.Bne(5, 0, static_cast<int32_t>(prem_loop - a.pc()));
    a.Sd(26, 27, 40);                          // step count

    a.EmitFlushRange(kVecOutPa, (FP80_TEST_VEC_COUNT * 40u + 63u) / 64u);
    a.EmitFlushRange(kResultPa, 4);
    a.EmitTohostExit(1);

    auto res = RunCoreSim(&ram, 800000ULL);
    std::printf("  S1a %u-vec sim: halted=%d cycles=%llu traps=%llu tohost=%llu\n",
                FP80_TEST_VEC_COUNT, res.halted ? 1 : 0, static_cast<unsigned long long>(res.cycles),
                static_cast<unsigned long long>(res.trap_cnt),
                static_cast<unsigned long long>(res.tohost));
    Check(res.halted && res.tohost == 1, "S1: All FP80 vectors + partial FPREM loop completed");
    CheckEq(res.trap_cnt, 0ULL, "S1: Zero traps across all FP80 vectors");

    g_fp80_outs.clear();
    g_fp80_outs.reserve(FP80_TEST_VEC_COUNT);
    for (uint32_t i = 0; i < FP80_TEST_VEC_COUNT; ++i) {
      const uint64_t base = kVecOutPa + static_cast<uint64_t>(i) * 40ULL;
      Fp80OutRec r{
          ram.Read64(base + 0),
          ram.Read64(base + 8),
          ram.Read64(base + 16),
          ram.Read64(base + 24),
          ram.Read64(base + 32),
      };
      g_fp80_outs.push_back(r);
      g_parity = Fnv1a64(g_parity, r.m0);
      g_parity = Fnv1a64(g_parity, r.se0);
      g_parity = Fnv1a64(g_parity, r.m1);
      g_parity = Fnv1a64(g_parity, r.se1);
      g_parity = Fnv1a64(g_parity, r.st);
    }

    // Verify 2^500 mod 7.0 == 4.0 (0x8000000000000000, 16383+2), Q mod 8 == 4 -> C0=1,C1=0,C2=0,C3=0!
    CheckEq(ram.Read64(kResultPa + 0),  0x8000000000000000ULL, "S1: Multi-step FPREM(2^500, 7) mant == 4.0");
    CheckEq(ram.Read64(kResultPa + 8),  16383ULL + 2ULL,       "S1: Multi-step FPREM(2^500, 7) exp == 2");
    CheckEq(ram.Read64(kResultPa + 32) & 0xFULL, 1ULL,         "S1: Multi-step FPREM(2^500, 7) Q%8==4 (C0=1,C3=0,C1=0,C2=0)");
    Check(ram.Read64(kResultPa + 40) == 9ULL,                  "S1: Multi-step FPREM(2^500, 7) converged in 9 steps");
  }

  // Part 1B: Dedicated Cold & Warm L1I/L1D Real W4 RTL Cycle Benchmarks for all 10 entries!
  struct BenchSpec {
    uint32_t    op;
    const char* name;
    bool        two_arg;
    uint64_t    am, ase, bm, bse;
  };
  const BenchSpec benches[] = {
      // Representative hot-range arguments
      { MILLI_ID_FSIN,    "FSIN",    false, 0xB333333333333333ULL, 0x3FFE, 0, 0 }, // 0.7
      { MILLI_ID_FCOS,    "FCOS",    false, 0xB333333333333333ULL, 0x3FFE, 0, 0 }, // 0.7
      { MILLI_ID_FSINCOS, "FSINCOS", false, 0xB333333333333333ULL, 0x3FFE, 0, 0 }, // 0.7
      { MILLI_ID_FPTAN,   "FPTAN",   false, 0xB333333333333333ULL, 0x3FFE, 0, 0 }, // 0.7
      { MILLI_ID_FPATAN,  "FPATAN",  true,  0xB333333333333333ULL, 0x3FFE, 0x8CCCCCCCCCCCCCCDULL, 0x3FFF }, // atan2(0.7, 1.1)
      { MILLI_ID_F2XM1,   "F2XM1",   false, 0xB333333333333333ULL, 0x3FFD, 0, 0 }, // 0.35
      { MILLI_ID_FYL2X,   "FYL2X",   true,  0xC000000000000000ULL, 0x3FFF, 0xD99999999999999AULL, 0x3FFF }, // 1.5*log2(1.7)
      { MILLI_ID_FYL2XP1, "FYL2XP1", true,  0xC000000000000000ULL, 0x3FFF, 0xCCCCCCCCCCCCCCCDULL, 0x3FFA }, // 1.5*log2(1+0.05)
      { MILLI_ID_FPREM,   "FPREM",   true,  0xAC00000000000000ULL, 0x4002, 0xD000000000000000ULL, 0x4000 }, // 10.75 mod 3.25
      { MILLI_ID_FPREM1,  "FPREM1",  true,  0xAC00000000000000ULL, 0x4002, 0xD000000000000000ULL, 0x4000 }, // 10.75 rem 3.25
  };

  g_fp80_cycles.clear();
  for (const auto& bs : benches) {
    SparseRam ram;
    ram.LoadBytes(kRomPa, kMillicodeV31Rom, MILLICODE_V31_ROM_SIZE_BYTES);
    RvAsm a(&ram, kResetPa);
    a.EmitEnableFpVec();
    a.Li32(18, static_cast<uint32_t>(kResultPa));       // out struct
    a.Li32(19, static_cast<uint32_t>(kJumpBasePa + 4u * bs.op));
    a.Li64(20, bs.am);
    a.Li32(21, static_cast<uint32_t>(bs.ase));
    a.Li64(22, bs.bm);
    a.Li32(23, static_cast<uint32_t>(bs.bse));

    // --- COLD measurement (1st call from cold L1I/L1D) ---
    a.Addi(10, 20, 0);
    a.Addi(11, 21, 0);
    if (bs.two_arg) { a.Addi(12, 22, 0); a.Addi(13, 23, 0); a.Addi(14, 18, 0); }
    else            { a.Addi(12, 18, 0); }
    a.Csrrs(24, CSR_MCYCLE, 0);
    a.Jalr(1, 19, 0);
    a.Csrrs(25, CSR_MCYCLE, 0);
    a.Sub(25, 25, 24);
    a.Sd(25, 18, 64);                                   // cold_cyc

    // --- WARM measurement (8 back-to-back calls after L1I/L1D warm!) ---
    a.Li32(26, 8);
    a.Csrrs(24, CSR_MCYCLE, 0);
    const uint64_t wloop = a.pc();
    a.Addi(10, 20, 0);
    a.Addi(11, 21, 0);
    if (bs.two_arg) { a.Addi(12, 22, 0); a.Addi(13, 23, 0); a.Addi(14, 18, 0); }
    else            { a.Addi(12, 18, 0); }
    a.Jalr(1, 19, 0);
    a.Addi(26, 26, -1);
    a.Bne(26, 0, static_cast<int32_t>(wloop - a.pc()));
    a.Csrrs(25, CSR_MCYCLE, 0);
    a.Sub(25, 25, 24);
    a.Sd(25, 18, 72);                                   // warm_cyc_x8

    a.EmitFlushRange(kResultPa, 4);
    a.EmitTohostExit(1);

    auto res = RunCoreSim(&ram, 200000ULL, bs.op == MILLI_ID_FSIN);
    Check(res.halted && res.tohost == 1, std::string("S1b: Benchmark completed for ") + bs.name);
    const uint64_t cold_c = ram.Read64(kResultPa + 64);
    const uint64_t warm8  = ram.Read64(kResultPa + 72);
    const double   warm_c = static_cast<double>(warm8) / 8.0;
    g_fp80_cycles.push_back({bs.name, cold_c, warm8, warm_c});
    std::printf("  %-8s: cold=%4llu cyc | warm=%6.1f cyc/call | tot_cyc=%llu commits=%llu im=%llu(byp=%llu) dm=%llu\n",
                bs.name, static_cast<unsigned long long>(cold_c), warm_c,
                static_cast<unsigned long long>(res.cycles),
                static_cast<unsigned long long>(res.commits),
                static_cast<unsigned long long>(res.im_reqs),
                static_cast<unsigned long long>(res.im_byp),
                static_cast<unsigned long long>(res.dm_reqs));
  }
}

// ============================================================================
// Suite 2: Pillar 2 -- RVV 1.0 x86 String Ops (MOVSB/STOSB/CMPSB/SCASB)
// ============================================================================
void RunSuite2_RvvStringOps() {
  std::printf("[SUITE 2] Pillar 2: RVV 1.0 x86 String Ops (MOVSB/STOSB/CMPSB/SCASB) Correctness & Throughput\n");
  g_str_metrics.clear();

  const std::vector<uint64_t> sizes = {0, 1, 7, 15, 31, 63, 256, 4096};
  const uint8_t kGuard = 0xEEu;

  // --- 2A: REP MOVSB (DF=0 & DF=1, unaligned offsets, guard sentinels) ---
  for (int df = 0; df <= 1; ++df) {
    for (uint64_t sz : sizes) {
      SparseRam ram;
      ram.LoadBytes(kRomPa, kMillicodeV31Rom, MILLICODE_V31_ROM_SIZE_BYTES);
      const uint64_t off_s = (sz <= 63) ? (sz & 7ULL) : 3ULL;
      const uint64_t off_d = (sz <= 63) ? ((sz + 3ULL) & 7ULL) : 5ULL;
      const uint64_t src_lo = kStrBufAPa + 16ULL + off_s;
      const uint64_t dst_lo = kStrBufBPa + 16ULL + off_d;

      // Fill guards & source pattern
      for (uint64_t i = 0; i < sz + 64ULL; ++i) {
        ram.Write8(kStrBufBPa + i, kGuard);
      }
      for (uint64_t i = 0; i < sz; ++i) {
        ram.Write8(src_lo + i, static_cast<uint8_t>((i * 37ULL + 13ULL + df * 5ULL) & 0xFFULL));
      }
      const uint64_t rdi_in = df ? (dst_lo + (sz > 0 ? sz - 1 : 0)) : dst_lo;
      const uint64_t rsi_in = df ? (src_lo + (sz > 0 ? sz - 1 : 0)) : src_lo;

      RvAsm a(&ram, kResetPa);
      a.EmitEnableFpVec();
      a.Li32(18, static_cast<uint32_t>(kResultPa));
      a.Li32(19, static_cast<uint32_t>(kJumpBasePa + 4u * MILLI_ID_REP_MOVSB));
      // Warmup call on 4096B for clean throughput measurement? Measure live single call too!
      a.Li64(10, rdi_in);
      a.Li64(11, rsi_in);
      a.Li64(12, sz);
      a.Li32(13, static_cast<uint32_t>(df));
      a.Csrrs(24, CSR_MCYCLE, 0);
      a.Jalr(1, 19, 0);
      a.Csrrs(25, CSR_MCYCLE, 0);
      a.Sub(25, 25, 24);
      a.Sd(10, 18, 0);
      a.Sd(11, 18, 8);
      a.Sd(12, 18, 16);
      a.Sd(25, 18, 24);
      a.EmitFlushRange(kStrBufBPa, static_cast<uint32_t>((sz + 127ULL) / 64ULL) + 2u);
      a.EmitFlushRange(kResultPa, 2);
      a.EmitTohostExit(1);

      auto res = RunCoreSim(&ram, 200000ULL);
      const std::string tag = "MOVSB_df" + std::to_string(df) + "_" + std::to_string(sz) + "B";
      Check(res.halted && res.tohost == 1 && res.trap_cnt == 0, tag + " completed cleanly");
      const uint64_t exp_rdi = df ? (rdi_in - sz) : (rdi_in + sz);
      const uint64_t exp_rsi = df ? (rsi_in - sz) : (rsi_in + sz);
      CheckEq(ram.Read64(kResultPa + 0),  exp_rdi, tag + " final RDI");
      CheckEq(ram.Read64(kResultPa + 8),  exp_rsi, tag + " final RSI");
      CheckEq(ram.Read64(kResultPa + 16), 0ULL,    tag + " final RCX == 0");

      bool bytes_ok = (ram.Read8(dst_lo - 1) == kGuard) && (ram.Read8(dst_lo + sz) == kGuard);
      for (uint64_t i = 0; i < sz && bytes_ok; ++i) {
        if (ram.Read8(dst_lo + i) != ram.Read8(src_lo + i)) bytes_ok = false;
      }
      Check(bytes_ok, tag + " exact payload & guard sentinels");

      if (df == 0 && (sz == 256 || sz == 4096)) {
        const uint64_t cyc = ram.Read64(kResultPa + 24);
        const double bpc = static_cast<double>(sz) / static_cast<double>(cyc);
        g_str_metrics.push_back({tag, sz, cyc, bpc});
        std::printf("  %-18s: %4llu cyc (%.2f bytes/cycle)\n", tag.c_str(),
                    static_cast<unsigned long long>(cyc), bpc);
      }
    }
  }

  // --- 2A-al: Co-aligned 8B REP MOVSB 4096B (full e64, m8 peak bandwidth) ---
  {
    SparseRam ram;
    ram.LoadBytes(kRomPa, kMillicodeV31Rom, MILLICODE_V31_ROM_SIZE_BYTES);
    constexpr uint64_t sz = 4096ULL;
    const uint64_t src_lo = kStrBufAPa + 64ULL;
    const uint64_t dst_lo = kStrBufBPa + 64ULL;
    for (uint64_t i = 0; i < sz + 128ULL; ++i) ram.Write8(kStrBufBPa + i, kGuard);
    for (uint64_t i = 0; i < sz; ++i) ram.Write8(src_lo + i, static_cast<uint8_t>((i * 53ULL + 7ULL) & 0xFFULL));

    RvAsm a(&ram, kResetPa);
    a.EmitEnableFpVec();
    a.Li32(18, static_cast<uint32_t>(kResultPa));
    a.Li32(19, static_cast<uint32_t>(kJumpBasePa + 4u * MILLI_ID_REP_MOVSB));
    a.Li64(10, dst_lo); a.Li64(11, src_lo); a.Li64(12, sz); a.Li32(13, 0);
    a.Csrrs(24, CSR_MCYCLE, 0);
    a.Jalr(1, 19, 0);
    a.Csrrs(25, CSR_MCYCLE, 0);
    a.Sub(25, 25, 24);
    a.Sd(10, 18, 0); a.Sd(11, 18, 8); a.Sd(12, 18, 16); a.Sd(25, 18, 24);
    a.EmitFlushRange(kStrBufBPa, (sz + 192ULL) / 64ULL);
    a.EmitFlushRange(kResultPa, 2);
    a.EmitTohostExit(1);

    auto res = RunCoreSim(&ram, 200000ULL);
    Check(res.halted && res.tohost == 1 && res.trap_cnt == 0, "MOVSB_4096B_al8 completed");
    CheckEq(ram.Read64(kResultPa + 0), dst_lo + sz, "MOVSB_4096B_al8 final RDI");
    CheckEq(ram.Read64(kResultPa + 8), src_lo + sz, "MOVSB_4096B_al8 final RSI");
    CheckEq(ram.Read64(kResultPa + 16), 0ULL, "MOVSB_4096B_al8 final RCX == 0");
    bool ok = (ram.Read8(dst_lo - 1) == kGuard) && (ram.Read8(dst_lo + sz) == kGuard);
    for (uint64_t i = 0; i < sz && ok; ++i) if (ram.Read8(dst_lo + i) != ram.Read8(src_lo + i)) ok = false;
    Check(ok, "MOVSB_4096B_al8 exact payload");
    const uint64_t cyc = ram.Read64(kResultPa + 24);
    const double bpc = static_cast<double>(sz) / static_cast<double>(cyc);
    g_str_metrics.push_back({"MOVSB_4096B_al8", sz, cyc, bpc});
    std::printf("  %-18s: %4llu cyc (%.2f bytes/cycle)\n", "MOVSB_4096B_al8",
                static_cast<unsigned long long>(cyc), bpc);
  }

  // --- 2B: Overlapping REP MOVSB (DF=0 & DF=1, dist = 1, 3, 7, 16, 64) ---
  const std::vector<uint64_t> ovl_dists = {1, 3, 7, 16, 64};
  for (int df = 0; df <= 1; ++df) {
    for (uint64_t dist : ovl_dists) {
      constexpr uint64_t kOvlLen = 193ULL;
      SparseRam ram;
      ram.LoadBytes(kRomPa, kMillicodeV31Rom, MILLICODE_V31_ROM_SIZE_BYTES);
      std::vector<uint8_t> ref(512, kGuard);
      for (size_t i = 0; i < ref.size(); ++i) {
        ref[i] = static_cast<uint8_t>((i * 29u + 7u) & 0xFFu);
        ram.Write8(kStrBufAPa + i, ref[i]);
      }
      uint64_t s_off, d_off;
      if (df == 0) {
        s_off = 32;
        d_off = 32 + dist;
        for (uint64_t i = 0; i < kOvlLen; ++i) ref[d_off + i] = ref[s_off + i];
      } else {
        s_off = 350;
        d_off = 350 - dist;
        for (uint64_t i = 0; i < kOvlLen; ++i) ref[d_off - i] = ref[s_off - i];
      }

      RvAsm a(&ram, kResetPa);
      a.EmitEnableFpVec();
      a.Li32(18, static_cast<uint32_t>(kResultPa));
      a.Li64(10, kStrBufAPa + d_off);
      a.Li64(11, kStrBufAPa + s_off);
      a.Li64(12, kOvlLen);
      a.Li32(13, static_cast<uint32_t>(df));
      a.EmitCallMilli(MILLI_ID_REP_MOVSB);
      a.Sd(10, 18, 0);
      a.Sd(11, 18, 8);
      a.Sd(12, 18, 16);
      a.EmitFlushRange(kStrBufAPa, 10);
      a.EmitFlushRange(kResultPa, 2);
      a.EmitTohostExit(1);

      auto res = RunCoreSim(&ram, 200000ULL);
      const std::string tag = "MOVSB_ovl_df" + std::to_string(df) + "_d" + std::to_string(dist);
      Check(res.halted && res.tohost == 1 && res.trap_cnt == 0, tag + " completed");
      bool ok = true;
      for (size_t i = 0; i < ref.size(); ++i) {
        if (ram.Read8(kStrBufAPa + i) != ref[i]) { ok = false; break; }
      }
      Check(ok, tag + " 100% byte-exact x86 overlap semantics");
    }
  }

  // --- 2C: REP STOSB (DF=0 & DF=1, all sizes) ---
  for (int df = 0; df <= 1; ++df) {
    for (uint64_t sz : sizes) {
      SparseRam ram;
      ram.LoadBytes(kRomPa, kMillicodeV31Rom, MILLICODE_V31_ROM_SIZE_BYTES);
      const uint64_t off_d = (sz <= 63) ? ((sz + 5ULL) & 7ULL) : 1ULL;
      const uint64_t dst_lo = kStrBufBPa + 16ULL + off_d;
      const uint8_t fill = static_cast<uint8_t>(0xA5u ^ (df * 0x3Cu));
      for (uint64_t i = 0; i < sz + 64ULL; ++i) ram.Write8(kStrBufBPa + i, kGuard);
      const uint64_t rdi_in = df ? (dst_lo + (sz > 0 ? sz - 1 : 0)) : dst_lo;

      RvAsm a(&ram, kResetPa);
      a.EmitEnableFpVec();
      a.Li32(18, static_cast<uint32_t>(kResultPa));
      a.Li32(19, static_cast<uint32_t>(kJumpBasePa + 4u * MILLI_ID_REP_STOSB));
      a.Li64(10, rdi_in);
      a.Li32(11, fill);
      a.Li64(12, sz);
      a.Li32(13, static_cast<uint32_t>(df));
      a.Csrrs(24, CSR_MCYCLE, 0);
      a.Jalr(1, 19, 0);
      a.Csrrs(25, CSR_MCYCLE, 0);
      a.Sub(25, 25, 24);
      a.Sd(10, 18, 0);
      a.Sd(11, 18, 8);
      a.Sd(25, 18, 16);
      a.EmitFlushRange(kStrBufBPa, static_cast<uint32_t>((sz + 127ULL) / 64ULL) + 2u);
      a.EmitFlushRange(kResultPa, 2);
      a.EmitTohostExit(1);

      auto res = RunCoreSim(&ram, 200000ULL);
      const std::string tag = "STOSB_df" + std::to_string(df) + "_" + std::to_string(sz) + "B";
      Check(res.halted && res.tohost == 1 && res.trap_cnt == 0, tag + " completed");
      CheckEq(ram.Read64(kResultPa + 0), df ? (rdi_in - sz) : (rdi_in + sz), tag + " final RDI");
      CheckEq(ram.Read64(kResultPa + 8), 0ULL, tag + " final RCX == 0");
      bool ok = (ram.Read8(dst_lo - 1) == kGuard) && (ram.Read8(dst_lo + sz) == kGuard);
      for (uint64_t i = 0; i < sz && ok; ++i) {
        if (ram.Read8(dst_lo + i) != fill) ok = false;
      }
      Check(ok, tag + " exact fill & guard sentinels");
      if (df == 0 && (sz == 256 || sz == 4096)) {
        const uint64_t cyc = ram.Read64(kResultPa + 16);
        const double bpc = static_cast<double>(sz) / static_cast<double>(cyc);
        g_str_metrics.push_back({tag, sz, cyc, bpc});
        std::printf("  %-18s: %4llu cyc (%.2f bytes/cycle)\n", tag.c_str(),
                    static_cast<unsigned long long>(cyc), bpc);
      }
    }
  }

  // --- 2D: REPE/REPNE CMPSB (DF=0 & DF=1, match/mismatch/boundaries/4096B) ---
  struct CmpCase { const char* name; uint64_t sz; int df; int repne; int64_t diff_at; };
  const CmpCase cmp_cases[] = {
      {"CMPSB_0B",           0,    0, 0, -1},
      {"CMPSB_1B_eq",        1,    0, 0, -1},
      {"CMPSB_1B_ne",        1,    0, 0,  0},
      {"CMPSB_7B_ne3",       7,    0, 0,  3},
      {"CMPSB_15B_eq",       15,   0, 0, -1},
      {"CMPSB_31B_bwd_ne5",  31,   1, 0,  5},
      {"CMPSB_63B_ne62",     63,   0, 0, 62},
      {"CMPSB_256B_eq",      256,  0, 0, -1},
      {"CMPSB_256B_bwd_eq",  256,  1, 0, -1},
      {"CMPSB_256B_repne99", 256,  0, 1, 99},
      {"CMPSB_256B_bwd_rne", 256,  1, 1, 77},
      {"CMPSB_4096B_eq",     4096, 0, 0, -1},
      {"CMPSB_4096B_ne3000", 4096, 0, 0, 3000},
  };
  for (const auto& cc : cmp_cases) {
    SparseRam ram;
    ram.LoadBytes(kRomPa, kMillicodeV31Rom, MILLICODE_V31_ROM_SIZE_BYTES);
    const uint64_t s_lo = kStrBufAPa + 19ULL;
    const uint64_t d_lo = kStrBufBPa + 21ULL;
    for (uint64_t i = 0; i < cc.sz; ++i) {
      uint8_t bs = static_cast<uint8_t>((i * 17u + 3u) & 0xFFu);
      uint8_t bd = cc.repne ? static_cast<uint8_t>(bs ^ 0x55u) : bs;
      ram.Write8(s_lo + i, bs);
      ram.Write8(d_lo + i, bd);
    }
    const uint64_t rsi_in = cc.df ? (s_lo + (cc.sz > 0 ? cc.sz - 1 : 0)) : s_lo;
    const uint64_t rdi_in = cc.df ? (d_lo + (cc.sz > 0 ? cc.sz - 1 : 0)) : d_lo;
    if (cc.diff_at >= 0) {
      const uint64_t pos_s = cc.df ? (rsi_in - static_cast<uint64_t>(cc.diff_at))
                                   : (rsi_in + static_cast<uint64_t>(cc.diff_at));
      const uint64_t pos_d = cc.df ? (rdi_in - static_cast<uint64_t>(cc.diff_at))
                                   : (rdi_in + static_cast<uint64_t>(cc.diff_at));
      if (cc.repne) {
        ram.Write8(pos_d, ram.Read8(pos_s)); // trigger match!
      } else {
        ram.Write8(pos_d, static_cast<uint8_t>(ram.Read8(pos_s) ^ 0x01u)); // trigger mismatch!
      }
    }

    // Exact x86 byte-loop golden
    uint64_t g_rsi = rsi_in, g_rdi = rdi_in, g_rcx = cc.sz, g_zf = 2;
    int64_t  g_diff = 0;
    while (g_rcx > 0) {
      const uint8_t bs = ram.Read8(g_rsi);
      const uint8_t bd = ram.Read8(g_rdi);
      g_diff = static_cast<int64_t>(bs) - static_cast<int64_t>(bd);
      g_zf   = (bs == bd) ? 1ULL : 0ULL;
      g_rsi  = cc.df ? (g_rsi - 1) : (g_rsi + 1);
      g_rdi  = cc.df ? (g_rdi - 1) : (g_rdi + 1);
      g_rcx--;
      if ((cc.repne == 0 && g_zf == 0) || (cc.repne == 1 && g_zf == 1)) break;
    }

    RvAsm a(&ram, kResetPa);
    a.EmitEnableFpVec();
    a.Li32(18, static_cast<uint32_t>(kResultPa));
    a.Li32(19, static_cast<uint32_t>(kJumpBasePa + 4u * MILLI_ID_REP_CMPSB));
    a.Li64(10, rsi_in);
    a.Li64(11, rdi_in);
    a.Li64(12, cc.sz);
    a.Li32(13, static_cast<uint32_t>(cc.df));
    a.Li32(14, static_cast<uint32_t>(cc.repne));
    a.Csrrs(24, CSR_MCYCLE, 0);
    a.Jalr(1, 19, 0);
    a.Csrrs(25, CSR_MCYCLE, 0);
    a.Sub(25, 25, 24);
    a.Sd(10, 18, 0);
    a.Sd(11, 18, 8);
    a.Sd(12, 18, 16);
    a.Sd(13, 18, 24);
    a.Sd(14, 18, 32);
    a.Sd(25, 18, 40);
    a.EmitFlushRange(kResultPa, 2);
    a.EmitTohostExit(1);

    auto res = RunCoreSim(&ram, 200000ULL);
    Check(res.halted && res.tohost == 1 && res.trap_cnt == 0, std::string(cc.name) + " completed");
    CheckEq(ram.Read64(kResultPa + 0),  g_rsi,  std::string(cc.name) + " final RSI");
    CheckEq(ram.Read64(kResultPa + 8),  g_rdi,  std::string(cc.name) + " final RDI");
    CheckEq(ram.Read64(kResultPa + 16), g_rcx,  std::string(cc.name) + " final RCX");
    CheckEq(ram.Read64(kResultPa + 24), g_zf,   std::string(cc.name) + " ZF");
    CheckEq(ram.Read64(kResultPa + 32), static_cast<uint64_t>(g_diff), std::string(cc.name) + " diff");

    if (cc.df == 0 && cc.diff_at == -1 && (cc.sz == 256 || cc.sz == 4096)) {
      const uint64_t cyc = ram.Read64(kResultPa + 40);
      const double bpc = static_cast<double>(cc.sz) / static_cast<double>(cyc);
      g_str_metrics.push_back({cc.name, cc.sz, cyc, bpc});
      std::printf("  %-18s: %4llu cyc (%.2f bytes/cycle)\n", cc.name,
                  static_cast<unsigned long long>(cyc), bpc);
    }
  }

  // --- 2E: REPE/REPNE SCASB (DF=0 & DF=1, all sizes + hit/miss) ---
  struct ScasCase { const char* name; uint64_t sz; int df; int repne; int64_t hit_at; };
  const ScasCase scas_cases[] = {
      {"SCASB_0B",           0,    0, 1, -1},
      {"SCASB_1B_hit",       1,    0, 1,  0},
      {"SCASB_7B_hit6",      7,    0, 1,  6},
      {"SCASB_15B_miss",     15,   0, 1, -1},
      {"SCASB_31B_bwd_hit4", 31,   1, 1,  4},
      {"SCASB_63B_repe_ne",  63,   0, 0, 50},
      {"SCASB_256B_miss",    256,  0, 1, -1},
      {"SCASB_256B_bwd_hit", 256,  1, 1, 130},
      {"SCASB_4096B_miss",   4096, 0, 1, -1},
      {"SCASB_4096B_hit2k",  4096, 0, 1, 2049},
  };
  for (const auto& sc : scas_cases) {
    SparseRam ram;
    ram.LoadBytes(kRomPa, kMillicodeV31Rom, MILLICODE_V31_ROM_SIZE_BYTES);
    const uint64_t d_lo = kStrBufBPa + 23ULL;
    const uint8_t target = 0x5Au;
    const uint8_t bg     = sc.repne ? 0x33u : target;
    for (uint64_t i = 0; i < sc.sz; ++i) ram.Write8(d_lo + i, bg);
    const uint64_t rdi_in = sc.df ? (d_lo + (sc.sz > 0 ? sc.sz - 1 : 0)) : d_lo;
    if (sc.hit_at >= 0) {
      const uint64_t pos = sc.df ? (rdi_in - static_cast<uint64_t>(sc.hit_at))
                                 : (rdi_in + static_cast<uint64_t>(sc.hit_at));
      ram.Write8(pos, sc.repne ? target : static_cast<uint8_t>(target ^ 0xFFu));
    }

    uint64_t g_rdi = rdi_in, g_rcx = sc.sz, g_zf = 2;
    int64_t  g_diff = 0;
    while (g_rcx > 0) {
      const uint8_t bd = ram.Read8(g_rdi);
      g_diff = static_cast<int64_t>(target) - static_cast<int64_t>(bd);
      g_zf   = (target == bd) ? 1ULL : 0ULL;
      g_rdi  = sc.df ? (g_rdi - 1) : (g_rdi + 1);
      g_rcx--;
      if ((sc.repne == 0 && g_zf == 0) || (sc.repne == 1 && g_zf == 1)) break;
    }

    RvAsm a(&ram, kResetPa);
    a.EmitEnableFpVec();
    a.Li32(18, static_cast<uint32_t>(kResultPa));
    a.Li32(19, static_cast<uint32_t>(kJumpBasePa + 4u * MILLI_ID_REP_SCASB));
    a.Li64(10, rdi_in);
    a.Li32(11, target);
    a.Li64(12, sc.sz);
    a.Li32(13, static_cast<uint32_t>(sc.df));
    a.Li32(14, static_cast<uint32_t>(sc.repne));
    a.Csrrs(24, CSR_MCYCLE, 0);
    a.Jalr(1, 19, 0);
    a.Csrrs(25, CSR_MCYCLE, 0);
    a.Sub(25, 25, 24);
    a.Sd(10, 18, 0);
    a.Sd(11, 18, 8);
    a.Sd(12, 18, 16);
    a.Sd(13, 18, 24);
    a.Sd(25, 18, 32);
    a.EmitFlushRange(kResultPa, 2);
    a.EmitTohostExit(1);

    auto res = RunCoreSim(&ram, 200000ULL);
    Check(res.halted && res.tohost == 1 && res.trap_cnt == 0, std::string(sc.name) + " completed");
    CheckEq(ram.Read64(kResultPa + 0),  g_rdi,  std::string(sc.name) + " final RDI");
    CheckEq(ram.Read64(kResultPa + 8),  g_rcx,  std::string(sc.name) + " final RCX");
    CheckEq(ram.Read64(kResultPa + 16), g_zf,   std::string(sc.name) + " ZF");
    CheckEq(ram.Read64(kResultPa + 24), static_cast<uint64_t>(g_diff), std::string(sc.name) + " diff");

    if (sc.df == 0 && sc.hit_at == -1 && (sc.sz == 256 || sc.sz == 4096)) {
      const uint64_t cyc = ram.Read64(kResultPa + 32);
      const double bpc = static_cast<double>(sc.sz) / static_cast<double>(cyc);
      g_str_metrics.push_back({sc.name, sc.sz, cyc, bpc});
      std::printf("  %-18s: %4llu cyc (%.2f bytes/cycle)\n", sc.name,
                  static_cast<unsigned long long>(cyc), bpc);
    }
  }
}

// ============================================================================
// Suite 3: Pillar 3 -- Fast-Path HS-Mode Guest IDT / Virtual Interrupt Injection
// ============================================================================
void RunSuite3_HsIdtInjection() {
  std::printf("[SUITE 3] Pillar 3: Fast-Path HS-Mode Guest IDT Injection (VS/VU SRET, Bounds, HVIP IRQ)\n");

  // Helper lambda to initialize PMP allow-all + counter enables + M-mode trap capture
  // If x26 (s10) > 0 on trap, decrement x26 and bounce back to HS-mode at kIdtCodeHsPa for warm run!
  auto SetupBase = [&](SparseRam* ram) {
    ram->LoadBytes(kRomPa, kMillicodeV31Rom, MILLICODE_V31_ROM_SIZE_BYTES);
    RvAsm t(ram, kTrapMPa);
    const uint64_t beq_exit = t.pc();
    t.Beq(26, 0, 0);
    t.Addi(26, 26, -1);
    t.Li32(5, static_cast<uint32_t>(kIdtCodeHsPa));
    t.Csrrw(0, CSR_MEPC, 5);
    t.Li64(5, (3ULL << 11) | (1ULL << 39)); // clear MPP & MPV
    t.Csrrc(0, CSR_MSTATUS, 5);
    t.Li32(5, 1u << 11);                    // MPP = S (1), MPV = 0 -> HS-mode
    t.Csrrs(0, CSR_MSTATUS, 5);
    t.Mret();
    t.Patch(beq_exit, RvAsm::B(static_cast<int32_t>(t.pc() - beq_exit), 0, 26, 0));

    t.Li32(28, static_cast<uint32_t>(kResultPa));
    t.Csrrs(29, CSR_MCAUSE, 0);  t.Sd(29, 28, 128);
    t.Csrrs(29, CSR_MSTATUS, 0); t.Sd(29, 28, 136);
    t.Csrrs(29, CSR_MEPC, 0);    t.Sd(29, 28, 176);
    t.Csrrs(29, CSR_MTVAL, 0);   t.Sd(29, 28, 184);
    t.Csrrs(29, CSR_VSEPC, 0);   t.Sd(29, 28, 144);
    t.Csrrs(29, CSR_VSCAUSE, 0); t.Sd(29, 28, 152);
    t.Csrrs(29, CSR_VSTVAL, 0);  t.Sd(29, 28, 160);
    t.Csrrs(29, CSR_HVIP, 0);    t.Sd(29, 28, 168);
    t.EmitFlushRange(kResultPa, 8);
    t.EmitFlushRange(kGuestStkLoPa, 128);
    t.EmitFlushRange(kIdtDescPa, 4);
    t.EmitTohostExit(1);
  };

  auto EmitBootToHs = [&](RvAsm& a, uint64_t hs_entry_pa, uint32_t extra_warm_iters = 0) {
    a.EmitEnableFpVec();
    a.Li32(26, extra_warm_iters);           // s10 = extra warm bounce count
    a.Li64(5, 0x3FFFFFFFFFFFFFULL);
    a.Csrrw(0, CSR_PMPADDR0, 5);
    a.Li32(5, 0x1Fu);
    a.Csrrw(0, CSR_PMPCFG0, 5);
    // Enable cycle/time/instret in HS, VS, and VU!
    a.Li32(5, 7u);
    a.Csrrw(0, CSR_MCOUNTEREN, 5);
    a.Csrrw(0, CSR_HCOUNTEREN, 5);
    a.Csrrw(0, CSR_SCOUNTEREN, 5);
    a.Li32(5, static_cast<uint32_t>(kTrapMPa));
    a.Csrrw(0, CSR_MTVEC, 5);
    // Enter HS-mode (MPP=1, MPV=0) via MRET
    a.Li32(5, static_cast<uint32_t>(hs_entry_pa));
    a.Csrrw(0, CSR_MEPC, 5);
    a.Li64(5, (3ULL << 11) | (1ULL << 39)); // clear MPP & MPV
    a.Csrrc(0, CSR_MSTATUS, 5);
    a.Li32(5, 1u << 11);                    // MPP = S (1)
    a.Csrrs(0, CSR_MSTATUS, 5);
    a.Mret();
  };

  // --- Test 3a: HS -> VS Injection (40B frame, HAS_ERR=0, TARGET_VS=1, SET_HVIP=1) ---
  {
    SparseRam ram;
    SetupBase(&ram);
    constexpr uint64_t kGuestRsp0 = kGuestStkHiPa - 64ULL;
    constexpr uint64_t kExpNewRsp = kGuestRsp0 - 40ULL;

    // Populate millicode_idt_desc_t at kIdtDescPa
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_GUEST_RIP,    0x00007FFF12345678ULL);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_GUEST_CS,     0x0000000000000033ULL);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_GUEST_RFLAGS, 0x0000000000000246ULL);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_GUEST_RSP,    kGuestRsp0);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_GUEST_SS,     0x000000000000002BULL);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_ERROR_CODE,   0ULL);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_STACK_LO,     kGuestStkLoPa);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_STACK_HI,     kGuestStkHiPa);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_HANDLER_PC,   kIdtCodeVsPa);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_VSCAUSE,      14ULL); // Page fault / guest vector
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_VSTVAL,       0x0000DEADCAFEBABEULL);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_HVIP_SET,     (1ULL << 2)); // VSSIP
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_FLAGS,        MILLI_IDT_FLAG_TARGET_VS | MILLI_IDT_FLAG_SET_HVIP);

    // VS guest handler at kIdtCodeVsPa:
    // FIRST instruction reads cycle CSR -> exact round-trip latency!
    {
      RvAsm vs(&ram, kIdtCodeVsPa);
      vs.Csrrs(25, CSR_CYCLE, 0);   // FIRST guest instruction!
      vs.Sub(25, 25, 24);           // delta cycles (s8/x24 holds HS entry cycle!)
      vs.Li32(18, static_cast<uint32_t>(kResultPa));
      // When x26 == 1 (first/cold run), save at [0]; when x26 == 0 (warm run), save at [192]!
      const uint64_t beq_warm = vs.pc();
      vs.Beq(26, 0, 0);
      vs.Sd(25, 18, 0);             // cold round-trip cycles
      const uint64_t j_after = vs.pc();
      vs.Jal(0, 0);
      vs.Patch(beq_warm, RvAsm::B(static_cast<int32_t>(vs.pc() - beq_warm), 0, 26, 0));
      vs.Sd(25, 18, 192);           // warm round-trip cycles
      vs.Patch(j_after, RvAsm::J(static_cast<int32_t>(vs.pc() - j_after), 0));
      vs.Sd(10, 18, 8);             // a0 == new_guest_rsp
      vs.Sd(11, 18, 16);            // a1 == vscause_val
      // Inside VS-mode (V=1, S): sepc/scause/stval/sip transparently read vsepc/vscause/vstval/vsip!
      vs.Csrrs(5, CSR_SEPC, 0);    vs.Sd(5, 18, 24);
      vs.Csrrs(5, CSR_SCAUSE, 0);  vs.Sd(5, 18, 32);
      vs.Csrrs(5, CSR_STVAL, 0);   vs.Sd(5, 18, 40);
      vs.Csrrs(5, CSR_SIP, 0);     vs.Sd(5, 18, 48);
      // Read back all 5 pushed frame qwords from guest stack [a0 + 0..32]
      for (int q = 0; q < 5; ++q) {
        vs.Ld(5, 10, q * 8);
        vs.Sd(5, 18, 56 + q * 8);
      }
      vs.Ecall();                   // VS-mode ecall -> mcause == 10!
    }

    // HS-mode caller at kIdtCodeHsPa
    {
      RvAsm hs(&ram, kIdtCodeHsPa);
      hs.Li32(10, static_cast<uint32_t>(kIdtDescPa));
      hs.Li32(19, static_cast<uint32_t>(kJumpBasePa + 4u * MILLI_ID_HS_IDT_INJECT));
      hs.Csrrs(24, CSR_CYCLE, 0);   // entry cycle timestamp in x24 (preserved across millicode!)
      hs.Jalr(0, 19, 0);            // jump into milli_hs_idt_inject -> SRET -> kIdtCodeVsPa!
    }

    RvAsm boot(&ram, kResetPa);
    // Keep vsstatus.SIE=0 so direct IDT handler runs immediately at kIdtCodeVsPa while inspecting sip!
    boot.Csrrw(0, CSR_VSSTATUS, 0);
    boot.Li32(5, 1u << 2);          // hideleg.VSSIP = 1 so hvip.VSSIP reflects into VS sip.SSIP!
    boot.Csrrw(0, CSR_HIDELEG, 5);
    EmitBootToHs(boot, kIdtCodeHsPa, 1);

    auto res = RunCoreSim(&ram, 200000ULL);
    Check(res.halted && res.tohost == 1, "S3a: HS->VS IDT injection completed");
    g_idt_vs_cycles = ram.Read64(kResultPa + 0);
    g_idt_vs_warm_cycles = ram.Read64(kResultPa + 192);
    Check(g_idt_vs_cycles > 5 && g_idt_vs_cycles < 300, "S3a: Cold round-trip HS->VS cycles measured live");
    Check(g_idt_vs_warm_cycles > 5 && g_idt_vs_warm_cycles < 150, "S3a: Warm round-trip HS->VS cycles measured live");
    CheckEq(ram.Read64(kResultPa + 8),   kExpNewRsp,              "S3a: VS handler received exact new_guest_rsp");
    CheckEq(ram.Read64(kResultPa + 16),  14ULL,                   "S3a: VS handler received exact vscause in a1");
    CheckEq(ram.Read64(kResultPa + 24),  0x00007FFF12345678ULL,   "S3a: VS sepc == vsepc == guest_rip");
    CheckEq(ram.Read64(kResultPa + 32),  14ULL,                   "S3a: VS scause == vscause == 14");
    CheckEq(ram.Read64(kResultPa + 40),  0x0000DEADCAFEBABEULL,   "S3a: VS stval == vstval");
    CheckEq(ram.Read64(kResultPa + 48) & (1ULL << 1), (1ULL << 1),"S3a: VS sip.SSIP reflects hvip.VSSIP!");
    CheckEq(ram.Read64(kResultPa + 56),  0x00007FFF12345678ULL,   "S3a: Frame[0] == guest_rip");
    CheckEq(ram.Read64(kResultPa + 64),  0x0000000000000033ULL,   "S3a: Frame[1] == guest_cs");
    CheckEq(ram.Read64(kResultPa + 72),  0x0000000000000246ULL,   "S3a: Frame[2] == guest_rflags");
    CheckEq(ram.Read64(kResultPa + 80),  kGuestRsp0,              "S3a: Frame[3] == old guest_rsp");
    CheckEq(ram.Read64(kResultPa + 88),  0x000000000000002BULL,   "S3a: Frame[4] == guest_ss");
    CheckEq(ram.Read64(kResultPa + 128), 10ULL,                   "S3a: Hardware mcause == 10 (EXC_VS_ECALL proves V=1,S!)");
    if (ram.Read64(kResultPa + 128) != 10ULL) {
      std::fprintf(stderr, "  [DIAG S3a] mepc=0x%016llx mtval=0x%016llx\n",
                   static_cast<unsigned long long>(ram.Read64(kResultPa + 176)),
                   static_cast<unsigned long long>(ram.Read64(kResultPa + 184)));
    }
    CheckEq(ram.Read64(kIdtDescPa + MILLI_IDT_OFF_OUT_RSP), kExpNewRsp, "S3a: desc.out_guest_rsp updated");
    std::printf("  HS -> VS 40B IDT injection round-trip: cold=%llu cyc | warm=%llu cyc (V=1,S hardware-verified!)\n",
                static_cast<unsigned long long>(g_idt_vs_cycles),
                static_cast<unsigned long long>(g_idt_vs_warm_cycles));
  }

  // --- Test 3b: HS -> VU Injection (48B frame + error code, HAS_ERR=1, TARGET_VS=0) ---
  {
    SparseRam ram;
    SetupBase(&ram);
    constexpr uint64_t kGuestRsp0 = kGuestStkHiPa - 128ULL;
    constexpr uint64_t kExpNewRsp = kGuestRsp0 - 48ULL;

    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_GUEST_RIP,    0x0000555500401000ULL);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_GUEST_CS,     0x0000000000000033ULL);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_GUEST_RFLAGS, 0x0000000000010202ULL);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_GUEST_RSP,    kGuestRsp0);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_GUEST_SS,     0x000000000000002BULL);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_ERROR_CODE,   0x0000000000000006ULL); // x86 #PF write+user
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_STACK_LO,     kGuestStkLoPa);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_STACK_HI,     kGuestStkHiPa);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_HANDLER_PC,   kIdtCodeVuPa);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_VSCAUSE,      15ULL);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_VSTVAL,       0x0000123400005678ULL);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_FLAGS,        MILLI_IDT_FLAG_HAS_ERR); // TARGET_VS=0 -> VU!

    {
      RvAsm vu(&ram, kIdtCodeVuPa);
      vu.Csrrs(25, CSR_CYCLE, 0);   // FIRST VU guest instruction!
      vu.Sub(25, 25, 24);
      vu.Li32(18, static_cast<uint32_t>(kResultPa));
      // P0-1 Regression: Dump ALL 14 caller-saved/temp GPRs BEFORE touching any temp reg!
      const uint32_t scrub_regs[14] = {1, 5, 6, 7, 12, 13, 14, 15, 16, 17, 28, 29, 30, 31};
      for (int r = 0; r < 14; ++r) {
        vu.Sd(scrub_regs[r], 18, 256 + r * 8);
      }
      const uint64_t beq_warm = vu.pc();
      vu.Beq(26, 0, 0);
      vu.Sd(25, 18, 0);             // cold round-trip cycles
      const uint64_t j_after = vu.pc();
      vu.Jal(0, 0);
      vu.Patch(beq_warm, RvAsm::B(static_cast<int32_t>(vu.pc() - beq_warm), 0, 26, 0));
      vu.Sd(25, 18, 192);           // warm round-trip cycles
      vu.Patch(j_after, RvAsm::J(static_cast<int32_t>(vu.pc() - j_after), 0));
      vu.Sd(10, 18, 8);
      vu.Sd(11, 18, 200);           // a1 == vscause_val
      for (int q = 0; q < 6; ++q) {
        vu.Ld(5, 10, q * 8);
        vu.Sd(5, 18, 16 + q * 8);
      }
      vu.Ecall();                   // VU-mode ecall -> mcause == 8, mstatus.MPV==1, MPP==0!
    }
    {
      RvAsm hs(&ram, kIdtCodeHsPa);
      // Poison caller-saved/temp GPRs with HS secrets & set non-zero ra via jalr ra
      hs.Li64(5,  0xDEADBEEFCAFE0005ULL, 7);
      hs.Li64(6,  0xDEADBEEFCAFE0006ULL, 7);
      hs.Li64(7,  0xDEADBEEFCAFE0007ULL, 12);
      hs.Li64(12, 0xDEADBEEFCAFE000CULL, 13);
      hs.Li64(13, 0xDEADBEEFCAFE000DULL, 14);
      hs.Li64(14, 0xDEADBEEFCAFE000EULL, 15);
      hs.Li64(15, 0xDEADBEEFCAFE000FULL, 16);
      hs.Li64(16, 0xDEADBEEFCAFE0010ULL, 17);
      hs.Li64(17, 0xDEADBEEFCAFE0011ULL, 28);
      hs.Li64(28, 0xDEADBEEFCAFE001CULL, 29);
      hs.Li64(29, 0xDEADBEEFCAFE001DULL, 30);
      hs.Li64(30, 0xDEADBEEFCAFE001EULL, 31);
      hs.Li64(31, 0xDEADBEEFCAFE001FULL, 10);
      hs.Li32(10, static_cast<uint32_t>(kIdtDescPa));
      hs.Li32(19, static_cast<uint32_t>(kJumpBasePa + 4u * MILLI_ID_HS_IDT_INJECT));
      hs.Csrrs(24, CSR_CYCLE, 0);
      hs.Jalr(1, 19, 0);            // sets non-zero HS ra!
    }

    RvAsm boot(&ram, kResetPa);
    EmitBootToHs(boot, kIdtCodeHsPa, 1);

    auto res = RunCoreSim(&ram, 200000ULL);
    Check(res.halted && res.tohost == 1, "S3b: HS->VU 48B IDT injection completed");
    g_idt_vu_cycles = ram.Read64(kResultPa + 0);
    g_idt_vu_warm_cycles = ram.Read64(kResultPa + 192);
    CheckEq(ram.Read64(kResultPa + 8),  kExpNewRsp,              "S3b: VU handler received exact new_guest_rsp");
    CheckEq(ram.Read64(kResultPa + 16), 0x0000000000000006ULL,   "S3b: 48B Frame[0] == error_code");
    CheckEq(ram.Read64(kResultPa + 24), 0x0000555500401000ULL,   "S3b: 48B Frame[1] == guest_rip");
    CheckEq(ram.Read64(kResultPa + 32), 0x0000000000000033ULL,   "S3b: 48B Frame[2] == guest_cs");
    CheckEq(ram.Read64(kResultPa + 40), 0x0000000000010202ULL,   "S3b: 48B Frame[3] == guest_rflags");
    CheckEq(ram.Read64(kResultPa + 48), kGuestRsp0,              "S3b: 48B Frame[4] == old guest_rsp");
    CheckEq(ram.Read64(kResultPa + 56), 0x000000000000002BULL,   "S3b: 48B Frame[5] == guest_ss");
    CheckEq(ram.Read64(kResultPa + 128), 8ULL,                   "S3b: Hardware mcause == 8 (VU ecall)");
    const uint64_t mst = ram.Read64(kResultPa + 136);
    CheckEq((mst >> 39) & 1ULL, 1ULL,                            "S3b: Hardware mstatus.MPV == 1 (proves V=1!)");
    CheckEq((mst >> 11) & 3ULL, 0ULL,                            "S3b: Hardware mstatus.MPP == 0 (proves U-mode VU!)");
    CheckEq(ram.Read64(kResultPa + 200), 15ULL,                  "S3b-P0-1: VU received exact a1 == vscause_val");
    bool gpr_scrub_ok = true;
    for (int r = 0; r < 14; ++r) {
      if (ram.Read64(kResultPa + 256 + r * 8) != 0ULL) gpr_scrub_ok = false;
    }
    Check(gpr_scrub_ok, "S3b-P0-1: Zero HS->VU GPR secret leak across all 14 caller-saved/temp regs (ra,t0..t6,a2..a7)");
    std::printf("  HS -> VU 48B IDT injection round-trip: cold=%llu cyc | warm=%llu cyc (V=1,U + 14-GPR scrub verified!)\n",
                static_cast<unsigned long long>(g_idt_vu_cycles),
                static_cast<unsigned long long>(g_idt_vu_warm_cycles));
  }

  // --- Test 3c: 4x Fault-Safe Stack Bounds/Underflow/Alignment Rejections ---
  {
    SparseRam ram;
    SetupBase(&ram);
    constexpr uint64_t kSentinel = 0xCAFEBABE11223344ULL;
    for (uint64_t p = kGuestStkLoPa; p < kGuestStkLoPa + 256ULL; p += 8) {
      ram.Write64(p, kSentinel);
    }

    // 4 bad descriptors at kIdtDescPa + 0*0x80 .. 3*0x80
    // [0]: underflow (guest_rsp = 16 < 40) -> MILLI_IDT_ERR_STACK_UNDER (-2)
    ram.Write64(kIdtDescPa + 0x00 + MILLI_IDT_OFF_GUEST_RSP, 16ULL);
    ram.Write64(kIdtDescPa + 0x00 + MILLI_IDT_OFF_STACK_LO,  0ULL);
    ram.Write64(kIdtDescPa + 0x00 + MILLI_IDT_OFF_STACK_HI,  kGuestStkHiPa);
    // [1]: below stack_limit_lo (guest_rsp = lo + 16 -> new_rsp < lo) -> MILLI_IDT_ERR_STACK_OOB (-3)
    ram.Write64(kIdtDescPa + 0x80 + MILLI_IDT_OFF_GUEST_RSP, kGuestStkLoPa + 16ULL);
    ram.Write64(kIdtDescPa + 0x80 + MILLI_IDT_OFF_STACK_LO,  kGuestStkLoPa);
    ram.Write64(kIdtDescPa + 0x80 + MILLI_IDT_OFF_STACK_HI,  kGuestStkHiPa);
    // [2]: above stack_limit_hi (guest_rsp = hi + 64) -> MILLI_IDT_ERR_STACK_OOB (-3)
    ram.Write64(kIdtDescPa + 0x100 + MILLI_IDT_OFF_GUEST_RSP, kGuestStkHiPa + 64ULL);
    ram.Write64(kIdtDescPa + 0x100 + MILLI_IDT_OFF_STACK_LO,  kGuestStkLoPa);
    ram.Write64(kIdtDescPa + 0x100 + MILLI_IDT_OFF_STACK_HI,  kGuestStkHiPa);
    // [3]: unaligned RSP (lo + 124) -> MILLI_IDT_ERR_STACK_ALIGN (-4)
    ram.Write64(kIdtDescPa + 0x180 + MILLI_IDT_OFF_GUEST_RSP, kGuestStkLoPa + 124ULL);
    ram.Write64(kIdtDescPa + 0x180 + MILLI_IDT_OFF_STACK_LO,  kGuestStkLoPa);
    ram.Write64(kIdtDescPa + 0x180 + MILLI_IDT_OFF_STACK_HI,  kGuestStkHiPa);
    // [4] (P2-1): valid stack bounds, non-zero reserved flags[63:3] -> MILLI_IDT_ERR_BAD_FLAGS (-5)
    ram.Write64(kIdtDescPa + 0x200 + MILLI_IDT_OFF_GUEST_RSP, kGuestStkHiPa - 64ULL);
    ram.Write64(kIdtDescPa + 0x200 + MILLI_IDT_OFF_STACK_LO,  kGuestStkLoPa);
    ram.Write64(kIdtDescPa + 0x200 + MILLI_IDT_OFF_STACK_HI,  kGuestStkHiPa);
    ram.Write64(kIdtDescPa + 0x200 + MILLI_IDT_OFF_HANDLER_PC, kIdtCodeVuPa);
    ram.Write64(kIdtDescPa + 0x200 + MILLI_IDT_OFF_FLAGS,     (1ULL << 3) | 0xDEAD000000000000ULL);

    {
      RvAsm hs(&ram, kIdtCodeHsPa);
      hs.Li32(18, static_cast<uint32_t>(kResultPa));
      // Case 0: NULL desc -> -1
      hs.Li32(10, 0);
      hs.EmitCallMilli(MILLI_ID_HS_IDT_INJECT);
      hs.Sd(10, 18, 0);
      // Cases 1..5: bad descriptors -> -2, -3, -3, -4, -5
      for (int c = 0; c < 5; ++c) {
        hs.Li32(10, static_cast<uint32_t>(kIdtDescPa + c * 0x80));
        hs.EmitCallMilli(MILLI_ID_HS_IDT_INJECT);
        hs.Sd(10, 18, (c + 1) * 8);
      }
      hs.Ecall();                   // HS-mode ecall -> mcause == 9!
    }

    RvAsm boot(&ram, kResetPa);
    EmitBootToHs(boot, kIdtCodeHsPa);

    auto res = RunCoreSim(&ram, 200000ULL);
    Check(res.halted && res.tohost == 1, "S3c: All 6 fault-safe rejections completed cleanly in HS-mode");
    CheckEq(ram.Read64(kResultPa + 0),  static_cast<uint64_t>(MILLI_IDT_ERR_NULL_DESC),   "S3c: NULL desc -> -1");
    CheckEq(ram.Read64(kResultPa + 8),  static_cast<uint64_t>(MILLI_IDT_ERR_STACK_UNDER), "S3c: Underflow -> -2");
    CheckEq(ram.Read64(kResultPa + 16), static_cast<uint64_t>(MILLI_IDT_ERR_STACK_OOB),   "S3c: Below limit_lo -> -3");
    CheckEq(ram.Read64(kResultPa + 24), static_cast<uint64_t>(MILLI_IDT_ERR_STACK_OOB),   "S3c: Above limit_hi -> -3");
    CheckEq(ram.Read64(kResultPa + 32), static_cast<uint64_t>(MILLI_IDT_ERR_STACK_ALIGN), "S3c: Unaligned RSP -> -4");
    CheckEq(ram.Read64(kResultPa + 40), static_cast<uint64_t>(MILLI_IDT_ERR_BAD_FLAGS),   "S3c-P2-1: Reserved flags[63:3] -> -5");
    CheckEq(ram.Read64(kResultPa + 128), 9ULL, "S3c: Stayed in HS-mode without SRET (mcause == 9)");
    bool untouched = true;
    for (uint64_t p = kGuestStkLoPa; p < kGuestStkLoPa + 256ULL; p += 8) {
      if (ram.Read64(p) != kSentinel) untouched = false;
    }
    Check(untouched, "S3c: Zero bytes clobbered on guest stack across all 6 rejections");
  }

  // --- Test 3d: Live Hardware VS-Mode Virtual Interrupt Delivery via HVIP ---
  {
    SparseRam ram;
    SetupBase(&ram);
    constexpr uint64_t kGuestRsp0 = kGuestStkHiPa - 64ULL;
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_GUEST_RIP,    0x0000000080071000ULL);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_GUEST_RSP,    kGuestRsp0);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_STACK_LO,     kGuestStkLoPa);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_STACK_HI,     kGuestStkHiPa);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_HANDLER_PC,   kIdtCodeVsPa);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_VSCAUSE,      0ULL);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_HVIP_SET,     (1ULL << 2)); // VSSIP
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_FLAGS,        MILLI_IDT_FLAG_TARGET_VS | MILLI_IDT_FLAG_SET_HVIP);

    // Normal VS code at kIdtCodeVsPa (interrupted immediately by hardware hvip.VSSIP!)
    {
      RvAsm vs(&ram, kIdtCodeVsPa);
      vs.Nop();
      vs.Nop();
      vs.Nop();
      vs.Ecall(); // Should NOT be reached before vstvec IRQ handler!
    }
    // Hardware VS interrupt vector at kIdtVsIrqPa: records scause & exits via VS ecall
    {
      RvAsm irq(&ram, kIdtVsIrqPa);
      irq.Li32(18, static_cast<uint32_t>(kResultPa));
      irq.Csrrs(5, CSR_SCAUSE, 0);  irq.Sd(5, 18, 0);   // expect (1<<63) | 1 (translated VS SSI!)
      irq.Csrrs(5, CSR_SEPC, 0);    irq.Sd(5, 18, 8);   // expect kIdtCodeVsPa
      irq.Li32(5, 1u);              irq.Sd(5, 18, 16);  // marker: real hardware IRQ taken!
      irq.Ecall();
    }
    {
      RvAsm hs(&ram, kIdtCodeHsPa);
      hs.Li32(10, static_cast<uint32_t>(kIdtDescPa));
      hs.Li32(19, static_cast<uint32_t>(kJumpBasePa + 4u * MILLI_ID_HS_IDT_INJECT));
      hs.Jalr(0, 19, 0);
    }

    RvAsm boot(&ram, kResetPa);
    // Delegate VSSIP (bit 2) to VS-mode, enable vsie.SSIE (bit 1 in VS view = bit 2 in H view),
    // set vsstatus.SIE = 1 (bit 1), and point vstvec = kIdtVsIrqPa!
    boot.Li32(5, 1u << 2);
    boot.Csrrw(0, CSR_MIDELEG, 5);
    boot.Csrrw(0, CSR_HIDELEG, 5);
    boot.Li32(5, 1u << 1);
    boot.Csrrw(0, CSR_VSIE, 5);
    boot.Csrrw(0, CSR_VSSTATUS, 5); // vsstatus.SIE = 1
    boot.Li32(5, static_cast<uint32_t>(kIdtVsIrqPa));
    boot.Csrrw(0, CSR_VSTVEC, 5);
    EmitBootToHs(boot, kIdtCodeHsPa);

    auto res = RunCoreSim(&ram, 200000ULL);
    Check(res.halted && res.tohost == 1, "S3d: Hardware HVIP -> VS interrupt delivery completed");
    CheckEq(ram.Read64(kResultPa + 16), 1ULL, "S3d: Hardware VS interrupt vector vstvec executed!");
    CheckEq(ram.Read64(kResultPa + 0),  (1ULL << 63) | 1ULL, "S3d: VS scause == (1<<63)|1 (translated VSSIP)");
    CheckEq(ram.Read64(kResultPa + 8),  kIdtCodeVsPa,        "S3d: VS sepc == interrupted handler entry PC");
  }

  // --- Test 3e (P1-1 Regression): Atomic HS-Mode SRET Trampoline Under Live SEIP + sstatus.SIE=1 ---
  {
    SparseRam ram;
    SetupBase(&ram);
    constexpr uint64_t kGuestRsp0 = kGuestStkHiPa - 64ULL;
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_GUEST_RIP,    0x00007FFFABCD1234ULL);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_GUEST_RSP,    kGuestRsp0);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_STACK_LO,     kGuestStkLoPa);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_STACK_HI,     kGuestStkHiPa);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_HANDLER_PC,   kIdtCodeVuPa);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_VSCAUSE,      13ULL);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_VSTVAL,       0x0000112233445566ULL);
    ram.Write64(kIdtDescPa + MILLI_IDT_OFF_FLAGS,        0ULL);

    // Dynamically locate `csrw sepc, t3` (0x141E1073) inside milli_hs_idt_inject!
    const uint32_t idt_off =
        static_cast<uint32_t>(kMillicodeV31Rom[MILLICODE_OFFSET_TABLE_OFF + 4u * MILLI_ID_HS_IDT_INJECT + 0]) |
        (static_cast<uint32_t>(kMillicodeV31Rom[MILLICODE_OFFSET_TABLE_OFF + 4u * MILLI_ID_HS_IDT_INJECT + 1]) << 8) |
        (static_cast<uint32_t>(kMillicodeV31Rom[MILLICODE_OFFSET_TABLE_OFF + 4u * MILLI_ID_HS_IDT_INJECT + 2]) << 16) |
        (static_cast<uint32_t>(kMillicodeV31Rom[MILLICODE_OFFSET_TABLE_OFF + 4u * MILLI_ID_HS_IDT_INJECT + 3]) << 24);
    uint64_t csrw_sepc_pa = 0ULL;
    for (uint32_t off = idt_off; off + 4u <= MILLICODE_V31_ROM_SIZE_BYTES && off < idt_off + 260u; off += 2u) {
      const uint32_t w =
          static_cast<uint32_t>(kMillicodeV31Rom[off + 0]) |
          (static_cast<uint32_t>(kMillicodeV31Rom[off + 1]) << 8) |
          (static_cast<uint32_t>(kMillicodeV31Rom[off + 2]) << 16) |
          (static_cast<uint32_t>(kMillicodeV31Rom[off + 3]) << 24);
      if (w == 0x141E1073u) {
        csrw_sepc_pa = kRomPa + off;
        break;
      }
    }
    Check(csrw_sepc_pa != 0ULL, "S3e-P1-1: Located csrw sepc, t3 inside milli_hs_idt_inject");

    // HS-mode SEIP trap vector: record sepc/scause/hstatus if SEIP fires
    {
      RvAsm hirq(&ram, kIdtHsIrqPa);
      hirq.Li32(18, static_cast<uint32_t>(kResultPa));
      hirq.Li32(5, 1u);               hirq.Sd(5, 18, 0);
      hirq.Csrrs(5, CSR_SEPC, 0);     hirq.Sd(5, 18, 8);
      hirq.Csrrs(5, CSR_SCAUSE, 0);   hirq.Sd(5, 18, 16);
      hirq.Csrrs(5, CSR_HSTATUS, 0);  hirq.Sd(5, 18, 24);
      hirq.Ecall();
    }
    { RvAsm vu(&ram, kIdtCodeVuPa); vu.Ecall(); }
    {
      RvAsm hs(&ram, kIdtCodeHsPa);
      hs.Li32(5, static_cast<uint32_t>(kIdtHsIrqPa)); hs.Csrrw(0, CSR_STVEC, 5);
      hs.Li32(5, 1u << 9); hs.Csrrs(0, CSR_SIE, 5);      // enable SEIE
      hs.Li32(5, 1u << 1); hs.Csrrs(0, CSR_SSTATUS, 5);  // sstatus.SIE = 1 on entry!
      hs.Li32(10, static_cast<uint32_t>(kIdtDescPa));
      hs.EmitCallMilli(MILLI_ID_HS_IDT_INJECT);
      hs.Ecall();
    }
    RvAsm boot(&ram, kResetPa);
    boot.Li32(5, 1u << 9);
    boot.Csrrw(0, CSR_MIDELEG, 5);   // delegate SEIP to HS-mode
    EmitBootToHs(boot, kIdtCodeHsPa);

    auto res = RunCoreSim(&ram, 200000ULL, false, csrw_sepc_pa);
    Check(res.halted && res.tohost == 1, "S3e-P1-1: Atomic HS trampoline under live SEIP completed");
    Check(res.seip_triggered, "S3e-P1-1: irq_seip_i actually triggered mid-trampoline at csrw sepc, t3");
    const uint64_t hirq_taken = ram.Read64(kResultPa + 0);
    const uint64_t hirq_sepc  = ram.Read64(kResultPa + 8);
    const uint64_t hirq_hst   = ram.Read64(kResultPa + 24);
    // Must NEVER be hijacked inside ROM [kRomPa, kRomPa+16384): if SEIP fired at all, it MUST
    // only fire AFTER atomic SRET entered VU at kIdtCodeVuPa (with hstatus.SPV == 1)!
    const bool hijacked_in_rom = (hirq_taken != 0ULL) &&
                                 ((hirq_sepc != kIdtCodeVuPa) || (((hirq_hst >> 7) & 1ULL) == 0ULL));
    Check(!hijacked_in_rom, "S3e-P1-1: Zero HS-mode trampoline hijack (csrci sstatus,2 kept SRET atomic!)");
    CheckEq(ram.Read64(kResultPa + 144), 0x00007FFFABCD1234ULL, "S3e-P1-1: vsepc committed atomically");
    CheckEq(ram.Read64(kResultPa + 152), 13ULL,                 "S3e-P1-1: vscause committed atomically");
    CheckEq(ram.Read64(kResultPa + 160), 0x0000112233445566ULL, "S3e-P1-1: vstval committed atomically");
    CheckEq(ram.Read64(kGuestRsp0 - 40ULL), 0x00007FFFABCD1234ULL, "S3e-P1-1: Guest stack frame committed atomically");
    std::printf("  S3e-P1-1 Atomic Trampoline: seip_fired=%d hirq_taken=%llu sepc=0x%08llx SPV=%llu (0 hijacks!)\n",
                res.seip_triggered ? 1 : 0,
                static_cast<unsigned long long>(hirq_taken),
                static_cast<unsigned long long>(hirq_sepc),
                static_cast<unsigned long long>((hirq_hst >> 7) & 1ULL));
  }
}

void WriteJsonDump(const std::string& path, const std::string& variant) {
  std::ofstream out(path);
  out << "{\n";
  out << "  \"variant\": \"" << variant << "\",\n";
  out << "  \"rom_size_bytes\": " << MILLICODE_V31_ROM_SIZE_BYTES << ",\n";
  out << "  \"rom_crc32c\": \"0x" << std::hex << std::setw(8) << std::setfill('0')
      << MILLICODE_V31_ROM_CRC32C << std::dec << "\",\n";
  out << "  \"pass\": " << g_pass << ",\n";
  out << "  \"fail\": " << g_fail << ",\n";
  out << "  \"parity_hash\": \"0x" << std::hex << std::setw(16) << std::setfill('0')
      << g_parity << std::dec << "\",\n";
  out << "  \"idt_roundtrip_cycles\": { \"hs_to_vs_40b_cold\": " << g_idt_vs_cycles
      << ", \"hs_to_vs_40b_warm\": " << g_idt_vs_warm_cycles
      << ", \"hs_to_vu_48b_cold\": " << g_idt_vu_cycles
      << ", \"hs_to_vu_48b_warm\": " << g_idt_vu_warm_cycles << " },\n";

  out << "  \"fp80_cycles\": [\n";
  for (size_t i = 0; i < g_fp80_cycles.size(); ++i) {
    const auto& c = g_fp80_cycles[i];
    out << "    {\"op\": \"" << c.name << "\", \"cold\": " << c.cold_cyc
        << ", \"warm_x8\": " << c.warm_cyc_x8
        << ", \"warm\": " << std::fixed << std::setprecision(2) << c.warm_cyc << "}"
        << (i + 1 < g_fp80_cycles.size() ? "," : "") << "\n";
  }
  out << "  ],\n";

  out << "  \"rvv_string_metrics\": [\n";
  for (size_t i = 0; i < g_str_metrics.size(); ++i) {
    const auto& m = g_str_metrics[i];
    out << "    {\"name\": \"" << m.name << "\", \"bytes\": " << m.bytes
        << ", \"cycles\": " << m.cycles
        << ", \"bytes_per_cycle\": " << std::fixed << std::setprecision(3) << m.bytes_per_cycle << "}"
        << (i + 1 < g_str_metrics.size() ? "," : "") << "\n";
  }
  out << "  ],\n";

  out << "  \"fp80_results\": [\n";
  for (size_t i = 0; i < g_fp80_outs.size(); ++i) {
    const auto& r = g_fp80_outs[i];
    out << "    {\"m0\": \"0x" << std::hex << std::setw(16) << std::setfill('0') << r.m0
        << "\", \"se0\": \"0x" << std::setw(4) << (r.se0 & 0xFFFFULL)
        << "\", \"m1\": \"0x" << std::setw(16) << r.m1
        << "\", \"se1\": \"0x" << std::setw(4) << (r.se1 & 0xFFFFULL)
        << "\", \"st\": \"0x" << std::setw(4) << r.st << "\"}" << std::dec
        << (i + 1 < g_fp80_outs.size() ? "," : "") << "\n";
  }
  out << "  ]\n";
  out << "}\n";
}

}  // namespace

int main(int argc, char** argv) {
  std::string out_path;
  std::string variant = "H0";
  int only_suite = -1;
  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--out") == 0 && i + 1 < argc) {
      out_path = argv[++i];
    } else if (std::strcmp(argv[i], "--variant") == 0 && i + 1 < argc) {
      variant = argv[++i];
    } else if (std::strcmp(argv[i], "--suite") == 0 && i + 1 < argc) {
      only_suite = std::atoi(argv[++i]);
    }
  }

  std::setvbuf(stdout, nullptr, _IONBF, 0);
  std::printf("========================================================================\n");
  std::printf("W4 Chimera-Omni v3.1 Phase 5A <= 16 KiB Millicode ROM Live RTL Suite (%s)\n",
              variant.c_str());
  std::printf("========================================================================\n");

  if (only_suite < 0 || only_suite == 0) RunSuite0_RomIntegrityAndWriteLock();
  if (only_suite < 0 || only_suite == 1 || only_suite == 11) RunSuite1_Fp80Transcendentals(only_suite != 11);
  if (only_suite < 0 || only_suite == 2) RunSuite2_RvvStringOps();
  if (only_suite < 0 || only_suite == 3) RunSuite3_HsIdtInjection();

  if (!out_path.empty()) {
    WriteJsonDump(out_path, variant);
  }

  std::printf("========================================================================\n");
  std::printf("SUMMARY (%s): %d PASS, %d FAIL | parity_hash=0x%016llx\n",
              variant.c_str(), g_pass, g_fail,
              static_cast<unsigned long long>(g_parity));
  std::printf("========================================================================\n");
  return (g_fail == 0) ? 0 : 1;
}
