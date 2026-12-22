// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/w4_v31/tb_w4_cluster_top.cpp -- End-to-End Live Verilator Verification Suite
// for Parameterized MosaicRV `w4_cluster_top` (2-Core & 6-Core [3-Pod Non-Pow2])
//
// Proves all 4 Wave 21 cross-track integration milestones end-to-end:
//   1. Multi-core reset & boot through `mosaic_l2_coh_dir` (MoXOR-L2) and
//      64-bit 8-beat AXI4 RAM (`m_axi_*`, WRAP CWF refills + INCR writebacks).
//   2. Cross-core coherent shared-memory producer/consumer & atomic `amoadd.d`
//      synchronization across all cores with WB-L1D enabled (`cache_en = 1`).
//   3. Live SoC peripheral & interrupt suite:
//        - ACLINT MSIP cross-core IPI & MTIMER (`mtime`/`mtimecmp`) interrupt
//        - PLIC external interrupt claim/complete routing
//        - AIA APLIC `genmsi` -> IMSIC M-file MSI delivery + atomic `mtopei`
//        - UART 16550A TX byte stream capture ("MOSAIC")
//        - VirtIO-MMIO v2 Magic/Version/DeviceID/VendorID/Status readback
//        - IEEE 1149.1 JTAG TAP -> Async CDC DTM -> Debug DM (`IDCODE`,
//          `DTMCS`, `dmstatus`, `haltreq` halt & `resumereq` resume)
//   4. Live Cluster Safety & RAS verification:
//        - `Coh-Sentinel` strictly healthy dual-rail (`2'b01`) under live SMP
//        - `PEER_CROSS_AUDIT` rolling `MISR-64` fault-injection detection &
//          dynamic faulty-core fencing (graceful degradation on 6-core!)
//        - `CLUSTER_TMR` 2-of-3 majority voter 0-stall single-slice fault
//          masking + online scrub request + RAS fault log capture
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
#include <type_traits>
#include <vector>

#include "Vw4_cluster_top.h"

#ifndef CLUSTER_NUM_CORES
#define CLUSTER_NUM_CORES 2
#endif

#ifndef CLUSTER_NUM_BANKS
#define CLUSTER_NUM_BANKS 2
#endif

double sc_time_stamp() { return 0.0; }

namespace {

constexpr int kNumCores = CLUSTER_NUM_CORES;
constexpr int kNumBanks = CLUSTER_NUM_BANKS;

// Canonical Cluster Memory Map
constexpr uint64_t kRamBase        = 0x80000000ULL;
constexpr uint64_t kRamSize        = 0x00100000ULL; // 1 MiB backing RAM
constexpr uint64_t kSharedPayload0 = 0x80004000ULL;
constexpr uint64_t kSharedPayload1 = 0x80004008ULL;
constexpr uint64_t kSharedReady    = 0x80004040ULL;
constexpr uint64_t kSharedArrCnt   = 0x80004080ULL;
constexpr uint64_t kSharedSumCnt   = 0x80004088ULL;
constexpr uint64_t kSharedIpiAck   = 0x80004100ULL;
constexpr uint64_t kSharedDoneFlag = 0x80004140ULL;

constexpr uint32_t kAclintBase     = 0x02000000U;
constexpr uint32_t kAclintMtimeCmp = 0x02004000U;
constexpr uint32_t kAclintMtime    = 0x0200BFF8U;
constexpr uint32_t kPlicBase       = 0x0C000000U;
constexpr uint32_t kPlicEnable0    = 0x0C002000U;
constexpr uint32_t kPlicCtx0       = 0x0C200000U;
constexpr uint32_t kUartBase       = 0x10000000U;
constexpr uint32_t kVirtioBase     = 0x10001000U;
constexpr uint32_t kAplicBase      = 0x10010000U;
constexpr uint32_t kAplicGenMsi    = 0x10013000U;
constexpr uint32_t kClusterCsrBase = 0x10020000U;

constexpr uint64_t kMagicPay0      = 0xCAFEBABE12345678ULL;
constexpr uint64_t kMagicPay1      = 0x55AAF00D87654321ULL;
constexpr uint64_t kDoneMagicHi    = 0x600DC0DE00000000ULL;

// Registers
constexpr uint32_t X0  = 0,  T0  = 5,  T1  = 6,  T2  = 7,
                   S0  = 8,  S1  = 9,  A0  = 10, A1  = 11,
                   A2  = 12, A3  = 13, A4  = 14, A5  = 15,
                   S2  = 18, S3  = 19, S4  = 20, S5  = 21,
                   S6  = 22, S7  = 23, S8  = 24, S9  = 25,
                   S10 = 26, S11 = 27, T3  = 28, T4  = 29,
                   T5  = 30, T6  = 31;

// CSR addresses
constexpr uint32_t kCsrMstatus = 0x300;
constexpr uint32_t kCsrMie     = 0x304;
constexpr uint32_t kCsrMtvec   = 0x305;
constexpr uint32_t kCsrMcause  = 0x342;
constexpr uint32_t kCsrMhartid = 0xF14;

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
    std::fprintf(stderr, "  [FAIL] %s: got 0x%llx, expected 0x%llx\n",
                 msg.c_str(), static_cast<unsigned long long>(got),
                 static_cast<unsigned long long>(exp));
  }
}

// ============================================================================
// Minimal Deterministic RV64IA + Zicsr Code Emitter
// ============================================================================
class CodeBuf {
 public:
  explicit CodeBuf(uint64_t base) : base_(base) {}

  uint64_t Pc() const { return base_ + words_.size() * 4ULL; }
  size_t Count() const { return words_.size(); }

  void Emit(uint32_t insn) { words_.push_back(insn); }

  void Patch(size_t idx, uint32_t insn) { words_[idx] = insn; }

  static uint32_t Lui(uint32_t rd, uint32_t imm20) {
    return ((imm20 & 0xFFFFFU) << 12) | (rd << 7) | 0x37U;
  }
  static uint32_t Addi(uint32_t rd, uint32_t rs1, int32_t imm12) {
    return ((static_cast<uint32_t>(imm12) & 0xFFFU) << 20) | (rs1 << 15) |
           (0U << 12) | (rd << 7) | 0x13U;
  }
  static uint32_t Andi(uint32_t rd, uint32_t rs1, int32_t imm12) {
    return ((static_cast<uint32_t>(imm12) & 0xFFFU) << 20) | (rs1 << 15) |
           (7U << 12) | (rd << 7) | 0x13U;
  }
  static uint32_t Ori(uint32_t rd, uint32_t rs1, int32_t imm12) {
    return ((static_cast<uint32_t>(imm12) & 0xFFFU) << 20) | (rs1 << 15) |
           (6U << 12) | (rd << 7) | 0x13U;
  }
  static uint32_t Slli(uint32_t rd, uint32_t rs1, uint32_t sh) {
    return ((sh & 0x3FU) << 20) | (rs1 << 15) | (1U << 12) | (rd << 7) | 0x13U;
  }
  static uint32_t Srli(uint32_t rd, uint32_t rs1, uint32_t sh) {
    return ((sh & 0x3FU) << 20) | (rs1 << 15) | (5U << 12) | (rd << 7) | 0x13U;
  }
  static uint32_t Add(uint32_t rd, uint32_t rs1, uint32_t rs2) {
    return (rs2 << 20) | (rs1 << 15) | (0U << 12) | (rd << 7) | 0x33U;
  }
  static uint32_t Or(uint32_t rd, uint32_t rs1, uint32_t rs2) {
    return (rs2 << 20) | (rs1 << 15) | (6U << 12) | (rd << 7) | 0x33U;
  }
  static uint32_t Lw(uint32_t rd, uint32_t rs1, int32_t imm12) {
    return ((static_cast<uint32_t>(imm12) & 0xFFFU) << 20) | (rs1 << 15) |
           (2U << 12) | (rd << 7) | 0x03U;
  }
  static uint32_t Lwu(uint32_t rd, uint32_t rs1, int32_t imm12) {
    return ((static_cast<uint32_t>(imm12) & 0xFFFU) << 20) | (rs1 << 15) |
           (6U << 12) | (rd << 7) | 0x03U;
  }
  static uint32_t Ld(uint32_t rd, uint32_t rs1, int32_t imm12) {
    return ((static_cast<uint32_t>(imm12) & 0xFFFU) << 20) | (rs1 << 15) |
           (3U << 12) | (rd << 7) | 0x03U;
  }
  static uint32_t Sw(uint32_t rs1, uint32_t rs2, int32_t imm12) {
    uint32_t u = static_cast<uint32_t>(imm12) & 0xFFFU;
    return ((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (2U << 12) |
           ((u & 0x1FU) << 7) | 0x23U;
  }
  static uint32_t Sd(uint32_t rs1, uint32_t rs2, int32_t imm12) {
    uint32_t u = static_cast<uint32_t>(imm12) & 0xFFFU;
    return ((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (3U << 12) |
           ((u & 0x1FU) << 7) | 0x23U;
  }
  static uint32_t BType(uint32_t f3, uint32_t rs1, uint32_t rs2, int32_t off) {
    uint32_t u = static_cast<uint32_t>(off);
    return (((u >> 12) & 1U) << 31) | (((u >> 5) & 0x3FU) << 25) |
           (rs2 << 20) | (rs1 << 15) | (f3 << 12) |
           (((u >> 1) & 0xFU) << 8) | (((u >> 11) & 1U) << 7) | 0x63U;
  }
  static uint32_t Beq(uint32_t rs1, uint32_t rs2, int32_t off) {
    return BType(0U, rs1, rs2, off);
  }
  static uint32_t Bne(uint32_t rs1, uint32_t rs2, int32_t off) {
    return BType(1U, rs1, rs2, off);
  }
  static uint32_t Jal(uint32_t rd, int32_t off) {
    uint32_t u = static_cast<uint32_t>(off);
    return (((u >> 20) & 1U) << 31) | (((u >> 1) & 0x3FFU) << 21) |
           (((u >> 11) & 1U) << 20) | (((u >> 12) & 0xFFU) << 12) |
           (rd << 7) | 0x6FU;
  }
  static uint32_t FenceRwRw() { return 0x0330000FU; }
  static uint32_t AmoAddD(uint32_t rd, uint32_t rs1, uint32_t rs2) {
    return (0U << 27) | (1U << 26) | (1U << 25) | (rs2 << 20) | (rs1 << 15) |
           (3U << 12) | (rd << 7) | 0x2FU;
  }
  static uint32_t Csrrw(uint32_t rd, uint32_t csr, uint32_t rs1) {
    return ((csr & 0xFFFU) << 20) | (rs1 << 15) | (1U << 12) | (rd << 7) | 0x73U;
  }
  static uint32_t Csrrs(uint32_t rd, uint32_t csr, uint32_t rs1) {
    return ((csr & 0xFFFU) << 20) | (rs1 << 15) | (2U << 12) | (rd << 7) | 0x73U;
  }
  static uint32_t Csrrsi(uint32_t rd, uint32_t csr, uint32_t zimm) {
    return ((csr & 0xFFFU) << 20) | ((zimm & 0x1FU) << 15) | (6U << 12) |
           (rd << 7) | 0x73U;
  }
  static uint32_t Csrrwi(uint32_t rd, uint32_t csr, uint32_t zimm) {
    return ((csr & 0xFFFU) << 20) | ((zimm & 0x1FU) << 15) | (5U << 12) |
           (rd << 7) | 0x73U;
  }
  static uint32_t Mret() { return 0x30200073U; }
  static uint32_t Wfi()  { return 0x10500073U; }
  static uint32_t Nop()  { return Addi(X0, X0, 0); }

  void EmitLi32(uint32_t rd, uint32_t val) {
    uint32_t hi = ((val + 0x800U) >> 12) & 0xFFFFFU;
    int32_t  lo = static_cast<int32_t>(val & 0xFFFU);
    if (lo >= 0x800) lo -= 0x1000;
    if (hi != 0U) {
      Emit(Lui(rd, hi));
      if (lo != 0) Emit(Addi(rd, rd, lo));
    } else {
      Emit(Addi(rd, X0, lo));
    }
  }

  // Zero-extended 32-bit unsigned load into 64-bit register (handles >= 0x80000000!)
  void EmitLiU32(uint32_t rd, uint32_t val) {
    EmitLi32(rd, val);
    if ((val & 0x80000000U) != 0U) {
      Emit(Slli(rd, rd, 32));
      Emit(Srli(rd, rd, 32));
    }
  }

  void EmitLi64(uint32_t rd, uint32_t tmp, uint64_t val) {
    uint32_t hi32 = static_cast<uint32_t>(val >> 32);
    uint32_t lo32 = static_cast<uint32_t>(val & 0xFFFFFFFFULL);
    if (hi32 == 0U) {
      EmitLiU32(rd, lo32);
      return;
    }
    EmitLi32(rd, hi32);
    Emit(Slli(rd, rd, 32));
    if (lo32 != 0U) {
      EmitLiU32(tmp, lo32);
      Emit(Or(rd, rd, tmp));
    }
  }

  void WriteToRam(std::vector<uint8_t>& ram, uint64_t ram_base) const {
    for (size_t i = 0; i < words_.size(); ++i) {
      uint64_t addr = base_ + i * 4ULL;
      size_t off = static_cast<size_t>(addr - ram_base);
      uint32_t w = words_[i];
      ram[off + 0] = static_cast<uint8_t>(w & 0xFFU);
      ram[off + 1] = static_cast<uint8_t>((w >> 8) & 0xFFU);
      ram[off + 2] = static_cast<uint8_t>((w >> 16) & 0xFFU);
      ram[off + 3] = static_cast<uint8_t>((w >> 24) & 0xFFU);
    }
  }

 private:
  uint64_t base_;
  std::vector<uint32_t> words_;
};

// ============================================================================
// Build Full Multi-Core SMP + SoC Peripheral Boot Program
// ============================================================================
void BuildClusterBootProgram(std::vector<uint8_t>& ram) {
  std::fill(ram.begin(), ram.end(), 0);
  CodeBuf cb(kRamBase);

  // Entry at 0x8000_0000:
  // Read mhartid -> a0; branch Core 0 vs Secondary Cores (1..NUM_CORES-1)
  cb.Emit(CodeBuf::Csrrs(A0, kCsrMhartid, X0));
  size_t br_sec_idx = cb.Count();
  cb.Emit(CodeBuf::Nop()); // patched: bne a0, x0, sec_entry

  // ========================================================================
  // CORE 0 MAIN PROGRAM
  // ========================================================================
  // Install Core 0 M-mode trap handler (patched below)
  size_t c0_mtvec_patch0 = cb.Count();
  cb.Emit(CodeBuf::Nop()); // lui t0, hi
  cb.Emit(CodeBuf::Nop()); // addi t0, t0, lo
  cb.Emit(CodeBuf::Slli(T0, T0, 32));
  cb.Emit(CodeBuf::Srli(T0, T0, 32));
  cb.Emit(CodeBuf::Csrrw(X0, kCsrMtvec, T0));

  // Clear s8 (IRQ mask), s7 (result mask), s10 (PLIC claim), s11 (IMSIC claim)
  cb.Emit(CodeBuf::Addi(S7,  X0, 0));
  cb.Emit(CodeBuf::Addi(S8,  X0, 0));
  cb.Emit(CodeBuf::Addi(S10, X0, 0));
  cb.Emit(CodeBuf::Addi(S11, X0, 0));

  // Enable M-mode interrupts: mie = MSIE(3) | MTIE(7) | MEIE(11) = 0x888
  cb.EmitLi32(T0, 0x888U);
  cb.Emit(CodeBuf::Csrrw(X0, kCsrMie, T0));
  cb.Emit(CodeBuf::Csrrsi(X0, kCsrMstatus, 8U)); // mstatus.MIE = 1

  // --- Test 1 & 2: Coherent Shared-Memory Producer + AMO Synchronization ---
  // Write kMagicPay0 -> 0x8000_4000, kMagicPay1 -> 0x8000_4008
  cb.EmitLiU32(S0, static_cast<uint32_t>(kSharedPayload0));
  cb.EmitLi64(T0, T1, kMagicPay0);
  cb.Emit(CodeBuf::Sd(S0, T0, 0));
  cb.EmitLi64(T0, T1, kMagicPay1);
  cb.Emit(CodeBuf::Sd(S0, T0, 8));
  cb.Emit(CodeBuf::FenceRwRw());

  // Publish ready_flag = 1 at 0x8000_4040
  cb.EmitLiU32(S1, static_cast<uint32_t>(kSharedReady));
  cb.Emit(CodeBuf::Addi(T0, X0, 1));
  cb.Emit(CodeBuf::Sd(S1, T0, 0));

  // Core 0 participates in AMO arrival (+1) & weighted checksum (+10)
  cb.EmitLiU32(S2, static_cast<uint32_t>(kSharedArrCnt));
  cb.Emit(CodeBuf::Addi(T0, X0, 1));
  cb.Emit(CodeBuf::AmoAddD(X0, S2, T0));
  cb.EmitLiU32(S3, static_cast<uint32_t>(kSharedSumCnt));
  cb.Emit(CodeBuf::Addi(T0, X0, 10));
  cb.Emit(CodeBuf::AmoAddD(X0, S3, T0));

  // Spin until all kNumCores have arrived in kSharedArrCnt
  cb.Emit(CodeBuf::Addi(T1, X0, kNumCores));
  uint64_t pc_wait_arr = cb.Pc();
  cb.Emit(CodeBuf::Ld(T0, S2, 0));
  cb.Emit(CodeBuf::Bne(T0, T1, static_cast<int32_t>(pc_wait_arr - cb.Pc())));

  // Verify weighted hart-ID checksum == 10 * N * (N + 1) / 2
  const int32_t exp_sum = 10 * kNumCores * (kNumCores + 1) / 2;
  cb.Emit(CodeBuf::Ld(T0, S3, 0));
  cb.Emit(CodeBuf::Addi(T1, X0, exp_sum));
  size_t skip_bit0 = cb.Count();
  cb.Emit(CodeBuf::Nop()); // bne t0, t1, skip
  cb.Emit(CodeBuf::Ori(S7, S7, 0x01)); // bit 0: Coherent SMP + AMO PASS
  cb.Patch(skip_bit0, CodeBuf::Bne(T0, T1, static_cast<int32_t>(cb.Pc() - (kRamBase + skip_bit0 * 4ULL))));

  // --- Test 3a: Live ACLINT MSIP Cross-Core IPI (Core 0 -> Core 1) ---
  cb.EmitLi32(S4, kAclintBase);
  cb.Emit(CodeBuf::Addi(T0, X0, 1));
  cb.Emit(CodeBuf::Sw(S4, T0, 4)); // msip[1] = 1
  cb.EmitLiU32(S5, static_cast<uint32_t>(kSharedIpiAck));
  uint64_t pc_wait_ipi = cb.Pc();
  cb.Emit(CodeBuf::Ld(T0, S5, 0));
  cb.Emit(CodeBuf::Beq(T0, X0, static_cast<int32_t>(pc_wait_ipi - cb.Pc())));
  cb.Emit(CodeBuf::Ori(S7, S7, 0x02)); // bit 1: ACLINT MSIP IPI PASS

  // --- Test 3b: Live ACLINT MTIMER (`mtime` / `mtimecmp[0]`) ---
  cb.EmitLi32(T2, kAclintMtime);
  cb.Emit(CodeBuf::Ld(T0, T2, 0));
  cb.Emit(CodeBuf::Addi(T0, T0, 24));
  cb.EmitLi32(T3, kAclintMtimeCmp);
  cb.Emit(CodeBuf::Sd(T3, T0, 0)); // mtimecmp[0] = mtime + 24
  uint64_t pc_wait_tmr = cb.Pc();
  cb.Emit(CodeBuf::Wfi());
  cb.Emit(CodeBuf::Andi(T0, S8, 1));
  cb.Emit(CodeBuf::Beq(T0, X0, static_cast<int32_t>(pc_wait_tmr - cb.Pc())));
  cb.Emit(CodeBuf::Ori(S7, S7, 0x04)); // bit 2: ACLINT MTIMER PASS

  // --- Test 3c: Live PLIC External Interrupt Routing (Source 4 -> Ctx 0) ---
  cb.EmitLi32(T2, kPlicBase);
  cb.Emit(CodeBuf::Addi(T0, X0, 5));
  cb.Emit(CodeBuf::Sw(T2, T0, 16)); // Source 4 priority = 5
  cb.EmitLi32(T2, kPlicEnable0);
  cb.Emit(CodeBuf::Addi(T0, X0, 16)); // Enable bit 4 (Source 4)
  cb.Emit(CodeBuf::Sw(T2, T0, 0));
  cb.EmitLi32(T2, kPlicCtx0);
  cb.Emit(CodeBuf::Sw(T2, X0, 0)); // Threshold = 0
  // Signal testbench via MAILBOX1 (+0x68) = 0x1001 to raise ext_irq_src_i[3]
  cb.EmitLi32(S6, kClusterCsrBase);
  cb.EmitLi32(T0, 0x1001U);
  cb.Emit(CodeBuf::Sd(S6, T0, 0x68));
  uint64_t pc_wait_plic = cb.Pc();
  cb.Emit(CodeBuf::Wfi());
  cb.Emit(CodeBuf::Andi(T0, S8, 2));
  cb.Emit(CodeBuf::Beq(T0, X0, static_cast<int32_t>(pc_wait_plic - cb.Pc())));
  cb.EmitLi32(T0, 0x1002U);
  cb.Emit(CodeBuf::Sd(S6, T0, 0x68)); // tell testbench to lower ext_irq_src_i[3]
  cb.Emit(CodeBuf::Addi(T1, X0, 4));
  size_t skip_bit3 = cb.Count();
  cb.Emit(CodeBuf::Nop());
  cb.Emit(CodeBuf::Ori(S7, S7, 0x08)); // bit 3: PLIC IRQ PASS
  cb.Patch(skip_bit3, CodeBuf::Bne(S10, T1, static_cast<int32_t>(cb.Pc() - (kRamBase + skip_bit3 * 4ULL))));

  // --- Test 3d: Live AIA APLIC `genmsi` -> IMSIC M-File MSI -> Core 0 MEIP ---
  // Configure Hart 0 M-file (file=0, hart=0) via Cluster CSR IMSIC bridge:
  //   eidelivery (0x070) = 1
  cb.Emit(CodeBuf::Addi(T0, X0, 1));
  cb.Emit(CodeBuf::Sd(S6, T0, 0x30)); // IMSIC_CSR_DATA = 1
  cb.EmitLi32(T0, (1U << 24) | 0x070U); // op=WRITE(1), hart=0, file=0, iselect=0x070
  cb.Emit(CodeBuf::Sd(S6, T0, 0x38));
  //   eithreshold (0x072) = 0
  cb.Emit(CodeBuf::Sd(S6, X0, 0x30));
  cb.EmitLi32(T0, (1U << 24) | 0x072U);
  cb.Emit(CodeBuf::Sd(S6, T0, 0x38));
  //   eie0 (0x0C0) = (1 << 5) = 0x20
  cb.Emit(CodeBuf::Addi(T0, X0, 0x20));
  cb.Emit(CodeBuf::Sd(S6, T0, 0x30));
  cb.EmitLi32(T0, (1U << 24) | 0x0C0U);
  cb.Emit(CodeBuf::Sd(S6, T0, 0x38));
  // Enable APLIC MSI mode (domaincfg = 0x104: IE=1, DM=1) and trigger genmsi (hart=0, eiid=5)
  cb.EmitLi32(T2, kAplicBase);
  cb.EmitLi32(T0, 0x104U);
  cb.Emit(CodeBuf::Sw(T2, T0, 0));
  cb.EmitLi32(T2, kAplicGenMsi);
  cb.Emit(CodeBuf::Addi(T0, X0, 5));
  cb.Emit(CodeBuf::Sw(T2, T0, 0));
  uint64_t pc_wait_imsic = cb.Pc();
  cb.Emit(CodeBuf::Wfi());
  cb.Emit(CodeBuf::Andi(T0, S8, 4));
  cb.Emit(CodeBuf::Beq(T0, X0, static_cast<int32_t>(pc_wait_imsic - cb.Pc())));
  cb.EmitLi32(T1, 0x00050005U);
  size_t skip_bit4 = cb.Count();
  cb.Emit(CodeBuf::Nop());
  cb.Emit(CodeBuf::Ori(S7, S7, 0x10)); // bit 4: APLIC + AIA-IMSIC MSI PASS
  cb.Patch(skip_bit4, CodeBuf::Bne(S11, T1, static_cast<int32_t>(cb.Pc() - (kRamBase + skip_bit4 * 4ULL))));

  // --- Test 3e: UART 16550A TX Stream ("MOSAIC") ---
  cb.EmitLi32(T2, kUartBase);
  const char* banner = "MOSAIC";
  for (int i = 0; banner[i] != '\0'; ++i) {
    cb.Emit(CodeBuf::Addi(T0, X0, static_cast<int32_t>(banner[i])));
    cb.Emit(CodeBuf::Sw(T2, T0, 0)); // THR at +0x00
  }
  cb.Emit(CodeBuf::Ori(S7, S7, 0x20)); // bit 5: UART TX PASS

  // --- Test 3f: VirtIO-MMIO v2 Device ID & Status Readback ---
  cb.EmitLi32(T2, kVirtioBase);
  cb.Emit(CodeBuf::Lwu(T0, T2, 0x00)); // MagicValue == 0x74726976
  cb.EmitLi32(T1, 0x74726976U);
  size_t skip_v0 = cb.Count(); cb.Emit(CodeBuf::Nop());
  cb.Emit(CodeBuf::Lwu(T0, T2, 0x04)); // Version == 2
  cb.Emit(CodeBuf::Addi(T1, X0, 2));
  size_t skip_v1 = cb.Count(); cb.Emit(CodeBuf::Nop());
  cb.Emit(CodeBuf::Lwu(T0, T2, 0x08)); // DeviceID == 2
  size_t skip_v2 = cb.Count(); cb.Emit(CodeBuf::Nop());
  cb.Emit(CodeBuf::Lwu(T0, T2, 0x0C)); // VendorID == 0x4D535256 ("MSRV")
  cb.EmitLi32(T1, 0x4D535256U);
  size_t skip_v3 = cb.Count(); cb.Emit(CodeBuf::Nop());
  cb.Emit(CodeBuf::Addi(T0, X0, 0x0F));
  cb.Emit(CodeBuf::Sw(T2, T0, 0x70));  // Status = 0x0F (ACK|DRV|FEAT_OK|DRV_OK)
  cb.Emit(CodeBuf::Lwu(T1, T2, 0x70)); // Readback Status == 0x0F
  size_t skip_v4 = cb.Count(); cb.Emit(CodeBuf::Nop());
  cb.Emit(CodeBuf::Ori(S7, S7, 0x40)); // bit 6: VirtIO-MMIO PASS
  uint64_t pc_after_virtio = cb.Pc();
  cb.Patch(skip_v0, CodeBuf::Bne(T0, T1, static_cast<int32_t>(pc_after_virtio - (kRamBase + skip_v0 * 4ULL))));
  cb.Patch(skip_v1, CodeBuf::Bne(T0, T1, static_cast<int32_t>(pc_after_virtio - (kRamBase + skip_v1 * 4ULL))));
  cb.Patch(skip_v2, CodeBuf::Bne(T0, T1, static_cast<int32_t>(pc_after_virtio - (kRamBase + skip_v2 * 4ULL))));
  cb.Patch(skip_v3, CodeBuf::Bne(T0, T1, static_cast<int32_t>(pc_after_virtio - (kRamBase + skip_v3 * 4ULL))));
  cb.Patch(skip_v4, CodeBuf::Bne(T0, T1, static_cast<int32_t>(pc_after_virtio - (kRamBase + skip_v4 * 4ULL))));

  // Release secondary cores to WFI and publish completion in MAILBOX0 (+0x60)
  cb.EmitLiU32(T2, static_cast<uint32_t>(kSharedDoneFlag));
  cb.Emit(CodeBuf::Addi(T0, X0, 1));
  cb.Emit(CodeBuf::Sd(T2, T0, 0));
  cb.Emit(CodeBuf::FenceRwRw());

  cb.EmitLi64(T0, T1, kDoneMagicHi);
  cb.Emit(CodeBuf::Or(T0, T0, S7));
  cb.Emit(CodeBuf::Sd(S6, T0, 0x60)); // MAILBOX0 = 0x600D_C0DE_0000_007F

  uint64_t pc_c0_halt = cb.Pc();
  cb.Emit(CodeBuf::Wfi());
  cb.Emit(CodeBuf::Jal(X0, static_cast<int32_t>(pc_c0_halt - cb.Pc())));

  // ========================================================================
  // CORE 0 M-MODE TRAP HANDLER (MTIMER=7, PLIC/IMSIC MEIP=11)
  // ========================================================================
  uint64_t pc_c0_handler = cb.Pc();
  {
    uint32_t v = static_cast<uint32_t>(pc_c0_handler);
    uint32_t hi = ((v + 0x800U) >> 12) & 0xFFFFFU;
    int32_t  lo = static_cast<int32_t>(v & 0xFFFU);
    if (lo >= 0x800) lo -= 0x1000;
    cb.Patch(c0_mtvec_patch0 + 0, CodeBuf::Lui(T0, hi));
    cb.Patch(c0_mtvec_patch0 + 1, CodeBuf::Addi(T0, T0, lo));
  }
  cb.Emit(CodeBuf::Csrrs(T6, kCsrMcause, X0));
  // If synchronous exception (bit 63 == 0), publish mepc -> MAILBOX0, mcause -> MAILBOX1, halt!
  size_t br_is_irq = cb.Count(); cb.Emit(CodeBuf::Nop()); // blt t6, x0, is_irq
  cb.EmitLi32(T5, kClusterCsrBase);
  cb.Emit(CodeBuf::Csrrs(T4, 0x341U, X0)); // mepc
  cb.Emit(CodeBuf::Sd(T5, T4, 0x60));      // MAILBOX0 = mepc
  cb.Emit(CodeBuf::Sd(T5, T6, 0x68));      // MAILBOX1 = mcause
  cb.Emit(CodeBuf::Wfi());
  cb.Patch(br_is_irq, CodeBuf::BType(4U, T6, X0, static_cast<int32_t>(cb.Pc() - (kRamBase + br_is_irq * 4ULL))));
  cb.Emit(CodeBuf::Andi(T6, T6, 0x1F));
  cb.Emit(CodeBuf::Addi(T5, X0, 7));
  size_t br_not_tmr = cb.Count(); cb.Emit(CodeBuf::Nop());
  // Handle MTIMER (cause 7): write mtimecmp[0] = -1, read back, set s8 |= 1
  cb.EmitLi32(T5, kAclintMtimeCmp);
  cb.Emit(CodeBuf::Addi(T4, X0, -1));
  cb.Emit(CodeBuf::Sd(T5, T4, 0));
  cb.Emit(CodeBuf::Ld(T4, T5, 0));
  cb.Emit(CodeBuf::Ori(S8, S8, 1));
  cb.Emit(CodeBuf::Mret());

  // Handle MEIP (cause 11): check PLIC Claim first, else AIA IMSIC mtopei claim
  cb.Patch(br_not_tmr, CodeBuf::Bne(T6, T5, static_cast<int32_t>(cb.Pc() - (kRamBase + br_not_tmr * 4ULL))));
  cb.EmitLi32(T5, kPlicCtx0);
  cb.Emit(CodeBuf::Lwu(T4, T5, 4)); // PLIC Claim
  size_t br_is_imsic = cb.Count(); cb.Emit(CodeBuf::Nop());
  // PLIC claimed non-zero source! Disable source 4 in enable, complete, set s8 |= 2
  cb.Emit(CodeBuf::Add(S10, T4, X0));
  cb.EmitLi32(T6, kPlicEnable0);
  cb.Emit(CodeBuf::Sw(T6, X0, 0)); // Disable all PLIC ctx0 sources so level IRQ clears
  cb.Emit(CodeBuf::Sw(T5, T4, 4)); // PLIC Complete
  cb.Emit(CodeBuf::Lwu(T4, T5, 4));
  cb.Emit(CodeBuf::Ori(S8, S8, 2));
  cb.Emit(CodeBuf::Mret());

  // AIA IMSIC atomic mtopei claim (hart=0, file=0) via Cluster CSR +0x40
  cb.Patch(br_is_imsic, CodeBuf::Beq(T4, X0, static_cast<int32_t>(cb.Pc() - (kRamBase + br_is_imsic * 4ULL))));
  cb.EmitLi32(T5, kClusterCsrBase);
  cb.Emit(CodeBuf::Sd(T5, X0, 0x40)); // Trigger claim (hart=0, file=0)
  cb.Emit(CodeBuf::Lwu(S11, T5, 0x40)); // Read claimed mtopei value (expected 0x00050005)
  cb.Emit(CodeBuf::Ori(S8, S8, 4));
  cb.Emit(CodeBuf::Mret());

  // ========================================================================
  // SECONDARY CORES (1 .. NUM_CORES-1) PROGRAM
  // ========================================================================
  uint64_t pc_sec_entry = cb.Pc();
  cb.Patch(br_sec_idx, CodeBuf::Bne(A0, X0, static_cast<int32_t>(pc_sec_entry - (kRamBase + br_sec_idx * 4ULL))));

  // If mhartid == 1, install Core 1 MSIP IPI handler & enable MSIE + MIE
  cb.Emit(CodeBuf::Addi(T0, X0, 1));
  size_t br_not_c1 = cb.Count(); cb.Emit(CodeBuf::Nop());
  size_t c1_mtvec_patch0 = cb.Count();
  cb.Emit(CodeBuf::Nop());
  cb.Emit(CodeBuf::Nop());
  cb.Emit(CodeBuf::Slli(T0, T0, 32));
  cb.Emit(CodeBuf::Srli(T0, T0, 32));
  cb.Emit(CodeBuf::Csrrw(X0, kCsrMtvec, T0));
  cb.Emit(CodeBuf::Addi(T0, X0, 8)); // mie.MSIE = bit 3 = 8
  cb.Emit(CodeBuf::Csrrw(X0, kCsrMie, T0));
  cb.Emit(CodeBuf::Csrrsi(X0, kCsrMstatus, 8U)); // mstatus.MIE = 1
  cb.Patch(br_not_c1, CodeBuf::Bne(A0, T0, static_cast<int32_t>(cb.Pc() - (kRamBase + br_not_c1 * 4ULL))));

  // Spin on shared ready_flag (0x8000_4040) via WB-L1D + MoXOR-L2
  cb.EmitLiU32(S1, static_cast<uint32_t>(kSharedReady));
  uint64_t pc_sec_spin = cb.Pc();
  cb.Emit(CodeBuf::Ld(T0, S1, 0));
  cb.Emit(CodeBuf::Beq(T0, X0, static_cast<int32_t>(pc_sec_spin - cb.Pc())));

  // Verify coherent producer payload words from Core 0
  cb.EmitLiU32(S0, static_cast<uint32_t>(kSharedPayload0));
  cb.Emit(CodeBuf::Ld(A1, S0, 0));
  cb.EmitLi64(T0, T1, kMagicPay0);
  size_t br_bad0 = cb.Count(); cb.Emit(CodeBuf::Nop());
  cb.Emit(CodeBuf::Ld(A2, S0, 8));
  cb.EmitLi64(T0, T1, kMagicPay1);
  size_t br_bad1 = cb.Count(); cb.Emit(CodeBuf::Nop());

  // Compute weight = (mhartid + 1) * 10 = (mhartid + 1) * 8 + (mhartid + 1) * 2
  cb.Emit(CodeBuf::Addi(T0, A0, 1));
  cb.Emit(CodeBuf::Slli(T1, T0, 3));
  cb.Emit(CodeBuf::Slli(T2, T0, 1));
  cb.Emit(CodeBuf::Add(T0, T1, T2));
  // Atomic add checksum to kSharedSumCnt, then arrival +1 to kSharedArrCnt
  cb.EmitLiU32(S3, static_cast<uint32_t>(kSharedSumCnt));
  cb.Emit(CodeBuf::AmoAddD(X0, S3, T0));
  cb.EmitLiU32(S2, static_cast<uint32_t>(kSharedArrCnt));
  cb.Emit(CodeBuf::Addi(T0, X0, 1));
  cb.Emit(CodeBuf::AmoAddD(X0, S2, T0));

  // Spin until Core 0 finishes peripheral tests (allowing Core 1 to take MSIP IPI!)
  cb.EmitLiU32(S4, static_cast<uint32_t>(kSharedDoneFlag));
  uint64_t pc_sec_wait = cb.Pc();
  cb.Emit(CodeBuf::Ld(T0, S4, 0));
  cb.Emit(CodeBuf::Beq(T0, X0, static_cast<int32_t>(pc_sec_wait - cb.Pc())));

  uint64_t pc_sec_halt = cb.Pc();
  cb.Patch(br_bad0, CodeBuf::Bne(A1, T0, static_cast<int32_t>(pc_sec_halt - (kRamBase + br_bad0 * 4ULL))));
  cb.Patch(br_bad1, CodeBuf::Bne(A2, T0, static_cast<int32_t>(pc_sec_halt - (kRamBase + br_bad1 * 4ULL))));
  cb.Emit(CodeBuf::Wfi());
  cb.Emit(CodeBuf::Jal(X0, static_cast<int32_t>(pc_sec_halt - cb.Pc())));

  // Core 1 M-Mode MSIP IPI Handler
  uint64_t pc_c1_handler = cb.Pc();
  {
    uint32_t v = static_cast<uint32_t>(pc_c1_handler);
    uint32_t hi = ((v + 0x800U) >> 12) & 0xFFFFFU;
    int32_t  lo = static_cast<int32_t>(v & 0xFFFU);
    if (lo >= 0x800) lo -= 0x1000;
    cb.Patch(c1_mtvec_patch0 + 0, CodeBuf::Lui(T0, hi));
    cb.Patch(c1_mtvec_patch0 + 1, CodeBuf::Addi(T0, T0, lo));
  }
  // Clear msip[1] (0x0200_0004 = 0), read back, write ipi_ack (0x8000_4100 = 1), mret
  cb.EmitLi32(T5, kAclintBase);
  cb.Emit(CodeBuf::Sw(T5, X0, 4));
  cb.Emit(CodeBuf::Lwu(T4, T5, 4));
  cb.EmitLiU32(T5, static_cast<uint32_t>(kSharedIpiAck));
  cb.Emit(CodeBuf::Addi(T4, X0, 1));
  cb.Emit(CodeBuf::Sd(T5, T4, 0));
  cb.Emit(CodeBuf::Mret());

  cb.WriteToRam(ram, kRamBase);
}

// ============================================================================
// Build Phase 3 Identical Lockstep Program (for PEER_CROSS_AUDIT & CLUSTER_TMR)
// Every core executes strictly solo-retiring `csrrwi` instructions (independent
// of mhartid and L2 refill skew) and halts in WFI so healthy MISR-64 signatures
// are 100% bit-identical across all cores!
// ============================================================================
void BuildLockstepAuditProgram(std::vector<uint8_t>& ram) {
  std::fill(ram.begin(), ram.end(), 0);
  CodeBuf cb(kRamBase);
  constexpr uint32_t kCsrMscratch = 0x340;
  // Every csrrwi retires solo in lane 0 (mosaic_retire.sv: !pay_csr_we[0] && !pay_csr_we[i])
  cb.Emit(CodeBuf::Csrrwi(T0, kCsrMscratch, 5U));
  cb.Emit(CodeBuf::Csrrwi(T1, kCsrMscratch, 9U));
  cb.Emit(CodeBuf::Csrrwi(T2, kCsrMscratch, 13U));
  cb.Emit(CodeBuf::Csrrwi(T3, kCsrMscratch, 17U));
  cb.Emit(CodeBuf::Csrrwi(T4, kCsrMscratch, 21U));
  cb.Emit(CodeBuf::Csrrwi(T5, kCsrMscratch, 25U));
  cb.Emit(CodeBuf::Csrrwi(T6, kCsrMscratch, 29U));
  uint64_t pc_wfi = cb.Pc();
  cb.Emit(CodeBuf::Wfi());
  cb.Emit(CodeBuf::Jal(X0, static_cast<int32_t>(pc_wfi - cb.Pc())));
  cb.WriteToRam(ram, kRamBase);
}

template <typename T>
uint32_t ReadFlatWord32(const T& port, int idx) {
  if constexpr (std::is_integral_v<T>) {
    return static_cast<uint32_t>((static_cast<uint64_t>(port) >> (32 * idx)) & 0xFFFFFFFFULL);
  } else {
    return static_cast<uint32_t>(port[idx]);
  }
}

// ============================================================================
// 64-Bit 8-Beat AXI4 Backing RAM + Protocol Checker (WRAP CWF & INCR)
// ============================================================================
struct Axi4RamModel {
  std::vector<uint8_t> mem;
  bool     rd_active = false;
  uint8_t  rd_id     = 0;
  uint64_t rd_addr   = 0;
  uint8_t  rd_len    = 0;
  uint8_t  rd_burst  = 1;
  uint8_t  rd_beat   = 0;

  bool     wr_aw_got = false;
  bool     wr_b_pend = false;
  uint8_t  wr_id     = 0;
  uint64_t wr_addr   = 0;
  uint8_t  wr_burst  = 1;
  uint8_t  wr_beat   = 0;

  uint64_t ar_burst8_cnt = 0;
  uint64_t ar_total_cnt  = 0;
  uint64_t aw_total_cnt  = 0;
  uint64_t proto_errs    = 0;

  bool     ar_prev_stall = false;
  uint64_t ar_prev_addr  = 0;
  uint8_t  ar_prev_len   = 0;

  Axi4RamModel() : mem(kRamSize, 0) {}

  void ResetState() {
    rd_active = wr_aw_got = wr_b_pend = ar_prev_stall = false;
    rd_beat = wr_beat = 0;
  }

  uint64_t ReadWord64(uint64_t addr) const {
    uint64_t a = addr & ~7ULL;
    if (a < kRamBase || (a - kRamBase) + 8ULL > mem.size()) return 0ULL;
    size_t off = static_cast<size_t>(a - kRamBase);
    uint64_t v = 0;
    for (int i = 0; i < 8; ++i) {
      v |= static_cast<uint64_t>(mem[off + i]) << (8 * i);
    }
    return v;
  }

  void WriteWord64(uint64_t addr, uint64_t data, uint8_t strb) {
    uint64_t a = addr & ~7ULL;
    if (a < kRamBase || (a - kRamBase) + 8ULL > mem.size()) return;
    size_t off = static_cast<size_t>(a - kRamBase);
    for (int i = 0; i < 8; ++i) {
      if ((strb >> i) & 1U) {
        mem[off + i] = static_cast<uint8_t>((data >> (8 * i)) & 0xFFU);
      }
    }
  }

  static uint64_t BeatAddr(uint64_t base_addr, uint8_t burst, uint8_t beat) {
    if (burst == 2U) {
      // AXI4 8-beat 64B WRAP (Critical-Word-First around 64B cache line)
      uint64_t line = base_addr & ~63ULL;
      uint64_t word = ((base_addr >> 3) + beat) & 7ULL;
      return line | (word << 3);
    }
    return (base_addr & ~7ULL) + static_cast<uint64_t>(beat) * 8ULL;
  }

  void DriveComb(Vw4_cluster_top& dut) {
    dut.m_axi_arready_i = rd_active ? 0 : 1;
    dut.m_axi_rvalid_i  = rd_active ? 1 : 0;
    dut.m_axi_rid_i     = rd_id;
    dut.m_axi_rdata_i   = rd_active ? ReadWord64(BeatAddr(rd_addr, rd_burst, rd_beat)) : 0ULL;
    dut.m_axi_rresp_i   = 0;
    dut.m_axi_rlast_i   = (rd_active && (rd_beat == rd_len)) ? 1 : 0;

    dut.m_axi_awready_i = (!wr_aw_got && !wr_b_pend) ? 1 : 0;
    dut.m_axi_wready_i  = (wr_aw_got && !wr_b_pend) ? 1 : 0;
    dut.m_axi_bvalid_i  = wr_b_pend ? 1 : 0;
    dut.m_axi_bid_i     = wr_id;
    dut.m_axi_bresp_i   = 0;
  }

  void StepPosedge(const Vw4_cluster_top& dut) {
    if (ar_prev_stall) {
      if (!dut.m_axi_arvalid_o || dut.m_axi_araddr_o != ar_prev_addr ||
          dut.m_axi_arlen_o != ar_prev_len) {
        ++proto_errs;
      }
    }
    ar_prev_stall = (dut.m_axi_arvalid_o && !dut.m_axi_arready_i);
    ar_prev_addr  = dut.m_axi_araddr_o;
    ar_prev_len   = dut.m_axi_arlen_o;

    if (!rd_active && dut.m_axi_arvalid_o && dut.m_axi_arready_i) {
      rd_active = true;
      rd_id     = dut.m_axi_arid_o;
      rd_addr   = dut.m_axi_araddr_o;
      rd_len    = dut.m_axi_arlen_o;
      rd_burst  = dut.m_axi_arburst_o;
      rd_beat   = 0;
      ++ar_total_cnt;
      if (rd_len == 7U) ++ar_burst8_cnt;
    } else if (rd_active && dut.m_axi_rvalid_i && dut.m_axi_rready_o) {
      if (rd_beat == rd_len) {
        rd_active = false;
      } else {
        ++rd_beat;
      }
    }

    if (!wr_aw_got && !wr_b_pend && dut.m_axi_awvalid_o && dut.m_axi_awready_i) {
      wr_aw_got = true;
      wr_id     = dut.m_axi_awid_o;
      wr_addr   = dut.m_axi_awaddr_o;
      wr_burst  = dut.m_axi_awburst_o;
      wr_beat   = 0;
      ++aw_total_cnt;
    }
    if (wr_aw_got && !wr_b_pend && dut.m_axi_wvalid_o && dut.m_axi_wready_i) {
      WriteWord64(BeatAddr(wr_addr, wr_burst, wr_beat), dut.m_axi_wdata_o, dut.m_axi_wstrb_o);
      if (dut.m_axi_wlast_o) {
        wr_aw_got = false;
        wr_b_pend = true;
      } else {
        ++wr_beat;
      }
    } else if (wr_b_pend && dut.m_axi_bvalid_i && dut.m_axi_bready_o) {
      wr_b_pend = false;
    }
  }
};

// ============================================================================
// Cluster Harness + IEEE 1149.1 JTAG TAP Driver
// ============================================================================
struct ClusterHarness {
  std::unique_ptr<Vw4_cluster_top> dut;
  Axi4RamModel ram;
  std::string uart_captured;
  uint64_t cycles = 0;

  ClusterHarness() : dut(std::make_unique<Vw4_cluster_top>()) {
    dut->clk_i                   = 0;
    dut->rst_ni                  = 0;
    dut->safety_rst_n_i          = 0;
    dut->scan_en_i               = 0;
    dut->test_mode_i             = 0;
    dut->dft_rst_bypass_i        = 0;
    dut->cache_en_i              = 1;
    dut->fab_dyn_i               = 0;
    dut->fab_sched_mode_i        = 0;
    dut->fe_bpu_en_i             = 1;
    dut->fe_fast_fetch_en_i      = 1;
    dut->ztso_force_en_i         = 0;
    dut->pg16k_en_i              = 0;
    dut->ras_mode_i              = 0;
    dut->xver_skew_sel_i         = 0;
    dut->xver_audit_check_i      = 0;
    dut->xver_audit_reset_i      = 0;
    dut->xver_audit_group_b_i    = 0;
    dut->xver_scrub_ack_i        = 0;
    dut->xver_inj_core_mask_i    = 0;
    dut->xver_inj_data_xor_i     = 0;
    dut->sentinel_en_i           = 1;
    dut->sentinel_wdg_limit_i    = 0xFFF;
    dut->sentinel_inj_en_i       = 0;
    dut->sentinel_inj_sel_i      = 0;
    dut->sentinel_inj_dr_seu_i   = 0;
    dut->pod_fuse_req_i          = 0;
    dut->pod_split_req_i         = 0;
    dut->rtc_tick_i              = 1;
    dut->rtc_clk_i               = 0;
    dut->rtc_rst_n_i             = 1;
    dut->ext_irq_src_i           = 0;
    dut->ext_irq_edge_i          = 0;
    dut->imsic_csr_req_valid_i   = 0;
    dut->imsic_csr_req_op_i      = 0;
    dut->imsic_csr_req_hart_i    = 0;
    dut->imsic_csr_req_file_i    = 0;
    dut->imsic_csr_req_iselect_i = 0;
    dut->imsic_csr_req_wdata_i   = 0;
    dut->imsic_topei_claim_valid_i = 0;
    dut->imsic_topei_claim_hart_i  = 0;
    dut->imsic_topei_claim_file_i  = 0;
    dut->imsic_vgein_flat_i      = 0;
    dut->jtag_tck_i              = 0;
    dut->jtag_trst_n_i           = 0;
    dut->jtag_tms_i              = 1;
    dut->jtag_tdi_i              = 0;
    dut->uart_tx_ready_i         = 1;
    dut->uart_rx_valid_i         = 0;
    dut->uart_rx_data_i          = 0;
    dut->virtio_dma_req_ready_i  = 1;
    dut->virtio_dma_rsp_valid_i  = 0;
    dut->virtio_dma_rsp_rdata_i  = 0;
    dut->virtio_dma_rsp_err_i    = 0;
    dut->virtio_desc_ready_i     = 1;
    dut->virtio_used_valid_i     = 0;
    dut->virtio_used_queue_i     = 0;
    dut->virtio_used_id_i        = 0;
    dut->virtio_used_len_i       = 0;
    ram.DriveComb(*dut);
    dut->eval();
  }

  void TickSys() {
    ram.DriveComb(*dut);
    dut->eval();

    // Service PLIC external IRQ trigger handshake from Core 0 via MAILBOX1
    if (dut->mailbox1_o == 0x1001ULL) {
      dut->ext_irq_src_i = (1ULL << 3); // PLIC Source 4 (index 3)
    } else if (dut->mailbox1_o == 0x1002ULL) {
      dut->ext_irq_src_i = 0ULL;
    }

    // Capture UART 16550A TX bytes
    if (dut->uart_tx_valid_o && dut->uart_tx_ready_i) {
      uart_captured.push_back(static_cast<char>(dut->uart_tx_data_o & 0xFFU));
    }

    // Advance AXI4 RAM model & system clock
    ram.StepPosedge(*dut);
    dut->clk_i = 1;
    dut->eval();
    dut->clk_i = 0;
    ram.DriveComb(*dut);
    dut->eval();
    ++cycles;
  }

  void Reset(bool reset_safety = true, bool reset_jtag = true) {
    dut->rst_ni = 0;
    if (reset_safety) dut->safety_rst_n_i = 0;
    if (reset_jtag)   dut->jtag_trst_n_i  = 0;
    dut->ext_irq_src_i = 0;
    ram.ResetState();
    for (int i = 0; i < 8; ++i) TickSys();
    dut->rst_ni = 1;
    if (reset_safety) dut->safety_rst_n_i = 1;
    if (reset_jtag)   dut->jtag_trst_n_i  = 1;
    for (int i = 0; i < 4; ++i) TickSys();
  }

  // IEEE 1149.1 JTAG TAP clock tick (4 sys cycles per TCK half-period -> async CDC!)
  uint8_t JtagStep(uint8_t tms, uint8_t tdi) {
    dut->jtag_tms_i = tms & 1U;
    dut->jtag_tdi_i = tdi & 1U;
    dut->jtag_tck_i = 0;
    for (int i = 0; i < 2; ++i) TickSys();
    uint8_t tdo_sample = dut->jtag_tdo_o & 1U;
    dut->jtag_tck_i = 1;
    for (int i = 0; i < 4; ++i) TickSys();
    dut->jtag_tck_i = 0;
    for (int i = 0; i < 2; ++i) TickSys();
    return tdo_sample;
  }

  void JtagResetToRti() {
    for (int i = 0; i < 6; ++i) JtagStep(1, 0); // -> TLR
    JtagStep(0, 0);                             // -> RTI
  }

  void JtagWriteIr(uint8_t ir5) {
    JtagStep(1, 0); // SEL_DR
    JtagStep(1, 0); // SEL_IR
    JtagStep(0, 0); // CAP_IR
    JtagStep(0, 0); // SHIFT_IR
    for (int b = 0; b < 5; ++b) {
      JtagStep((b == 4) ? 1 : 0, (ir5 >> b) & 1U);
    }
    JtagStep(1, 0); // UPDATE_IR
    JtagStep(0, 0); // RTI
  }

  uint64_t JtagShiftDr(uint64_t in_val, int bits) {
    JtagStep(1, 0); // SEL_DR
    JtagStep(0, 0); // CAP_DR
    JtagStep(0, 0); // SHIFT_DR
    uint64_t out = 0;
    for (int b = 0; b < bits; ++b) {
      uint8_t bit = JtagStep((b == (bits - 1)) ? 1 : 0,
                             static_cast<uint8_t>((in_val >> b) & 1ULL));
      out |= (static_cast<uint64_t>(bit) << b);
    }
    JtagStep(1, 0); // UPDATE_DR
    JtagStep(0, 0); // RTI
    for (int i = 0; i < 4; ++i) JtagStep(0, 0); // Idle cycles for CDC settle
    return out;
  }

  uint64_t DmiTxn(uint8_t addr7, uint32_t data32, uint8_t op2) {
    uint64_t pkt = (static_cast<uint64_t>(addr7 & 0x7FU) << 34) |
                   (static_cast<uint64_t>(data32) << 2) |
                   static_cast<uint64_t>(op2 & 3U);
    (void)JtagShiftDr(pkt, 41);
    for (int i = 0; i < 24; ++i) TickSys();
    return JtagShiftDr(0ULL, 41); // NOP scan captures response
  }
};

} // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::printf("==================================================================\n");
  std::printf(" MosaicRV w4_cluster_top E2E Verification: NUM_CORES=%d, NUM_BANKS=%d\n",
              kNumCores, kNumBanks);
  std::printf("==================================================================\n");

  ClusterHarness h;

  // ========================================================================
  // PHASE 1: Full Multi-Core Boot + MoXOR-L2 Coherence + AMO + SoC Suite
  // ========================================================================
  BuildClusterBootProgram(h.ram.mem);
  h.Reset(true, true);

  bool boot_done = false;
  constexpr uint64_t kMaxBootCycles = 50000ULL;
  for (uint64_t cyc = 0; cyc < kMaxBootCycles; ++cyc) {
    h.TickSys();
    if ((h.dut->mailbox0_o & 0xFFFFFFFF00000000ULL) == kDoneMagicHi) {
      // Drain a few extra cycles so UART TX FIFO empties completely
      for (int k = 0; k < 64; ++k) h.TickSys();
      boot_done = true;
      break;
    }
  }

  const uint64_t mb0 = h.dut->mailbox0_o;
  const uint32_t res_mask = static_cast<uint32_t>(mb0 & 0xFFFFFFFFULL);

  std::printf("[Phase 1] Boot completed=%d in %llu cycles | mailbox0=0x%016llx | mb1=0x%llx | UART=\"%s\"\n",
              boot_done ? 1 : 0,
              static_cast<unsigned long long>(h.cycles),
              static_cast<unsigned long long>(mb0),
              static_cast<unsigned long long>(h.dut->mailbox1_o),
              h.uart_captured.c_str());
  std::printf("          IRQs: msip=0x%x mtip=0x%x meip=0x%x seip=0x%x mtime=%llu\n",
              h.dut->irq_msip_o, h.dut->irq_mtip_o, h.dut->irq_meip_o, h.dut->irq_seip_o,
              static_cast<unsigned long long>(h.dut->mtime_o));
  std::printf("          AXI4 AR=%llu (8-beat=%llu, proto_errs=%llu) | L2 hits=%u misses=%u probes=%u comp16=%u\n",
              static_cast<unsigned long long>(h.ram.ar_total_cnt),
              static_cast<unsigned long long>(h.ram.ar_burst8_cnt),
              static_cast<unsigned long long>(h.ram.proto_errs),
              h.dut->l2_total_hits_o, h.dut->l2_total_misses_o,
              h.dut->l2_total_probes_o, h.dut->l2_total_comp_16b_o);

  Check(boot_done, "Phase 1 multi-core boot & peripheral suite completed within budget");
  CheckEq(h.ram.proto_errs, 0ULL, "AXI4 master protocol zero errors");
  Check(h.ram.ar_burst8_cnt > 0ULL, "8-beat AXI4 L2 refill bursts observed on m_axi_*");
  Check(h.dut->l2_total_hits_o > 0U, "MoXOR-L2 hits > 0");
  Check(h.dut->l2_total_misses_o > 0U, "MoXOR-L2 misses > 0");

  // Verify every individual core booted and retired instructions
  for (int c = 0; c < kNumCores; ++c) {
    const uint32_t c_ret = ReadFlatWord32(h.dut->core_commit_ctr_flat_o, c);
    const uint64_t c_pc  = static_cast<uint64_t>(ReadFlatWord32(h.dut->core_arch_pc_flat_o, 2 * c)) |
                           (static_cast<uint64_t>(ReadFlatWord32(h.dut->core_arch_pc_flat_o, 2 * c + 1)) << 32);
    std::printf("          Core %d retired=%u arch_pc=0x%016llx wfi=%d\n",
                c, c_ret, static_cast<unsigned long long>(c_pc),
                (h.dut->core_wfi_halt_o >> c) & 1);
    Check(c_ret >= 10U, "Core " + std::to_string(c) + " booted & retired >= 10 instructions");
  }

  // Verify all 7 software result mask bits!
  Check((res_mask & 0x01U) != 0U, "Cross-core coherent shared-memory & AMO synchronization (cache_en=1)");
  Check((res_mask & 0x02U) != 0U, "ACLINT MSIP cross-core IPI delivered & acknowledged by Core 1");
  Check((res_mask & 0x04U) != 0U, "ACLINT MTIMER (mtime/mtimecmp) interrupt fired & handled");
  Check((res_mask & 0x08U) != 0U, "PLIC external interrupt Source 4 claimed & completed");
  Check((res_mask & 0x10U) != 0U, "AIA APLIC genmsi -> IMSIC M-file MSI delivered & mtopei claimed");
  Check((res_mask & 0x20U) != 0U, "UART 16550A TX software writes completed");
  Check(h.uart_captured == "MOSAIC", "UART 16550A TX captured exact string \"MOSAIC\"");
  Check((res_mask & 0x40U) != 0U, "VirtIO-MMIO v2 Magic/Version/DeviceID/VendorID/Status readback");

  // Verify Coh-Sentinel strictly healthy during live SMP traffic
  CheckEq(h.dut->sentinel_err_dr_o, 0x1ULL, "Coh-Sentinel dual-rail strictly healthy (2'b01)");
  CheckEq(h.dut->sentinel_fault_o, 0ULL, "Coh-Sentinel zero faults");
  CheckEq(h.dut->cluster_bus_clamp_o, 0ULL, "Cluster bus_clamp deasserted under healthy SMP");

  // ========================================================================
  // PHASE 2: IEEE 1149.1 JTAG-DTM -> Async CDC -> Multi-Hart Debug DM
  // ========================================================================
  std::printf("[Phase 2] Running JTAG-DTM -> Debug DM IDCODE / dmstatus / haltreq / resumereq...\n");
  h.JtagResetToRti();

  // Reset IR is IDCODE (5'h01) -> shift 32 bits out immediately
  uint64_t idcode = h.JtagShiftDr(0ULL, 32);
  CheckEq(idcode, 0x10001F01ULL, "JTAG TAP IDCODE == 0x1000_1F01");

  // Check DTMCS (5'h10): abits=7 ([9:4]), version=1 ([3:0]), dmistat=0 ([11:10])
  h.JtagWriteIr(0x10U);
  uint64_t dtmcs = h.JtagShiftDr(0ULL, 32);
  CheckEq(dtmcs & 0xFULL, 1ULL, "DTMCS version == 1");
  CheckEq((dtmcs >> 4) & 0x3FULL, 7ULL, "DTMCS abits == 7");

  // Switch to DMI (5'h11), activate DM (dmcontrol.dmactive = 1)
  h.JtagWriteIr(0x11U);
  uint64_t r_act = h.DmiTxn(0x10U, 0x00000001U, 2U); // WRITE dmcontrol
  CheckEq(r_act & 3ULL, 0ULL, "DMI dmcontrol.dmactive write op == OK");

  // Read dmstatus (0x11): version=2 ([3:0]), authenticated=1 ([7]), allrunning=1 ([11])
  uint64_t r_st0 = h.DmiTxn(0x11U, 0U, 1U);
  uint32_t dmstatus0 = static_cast<uint32_t>((r_st0 >> 2) & 0xFFFFFFFFULL);
  CheckEq(r_st0 & 3ULL, 0ULL, "DMI dmstatus initial read op == OK");
  CheckEq(dmstatus0 & 0xFU, 2U, "dmstatus version == 2");
  Check((dmstatus0 & (1U << 11)) != 0U, "dmstatus allrunning == 1 before haltreq");

  // Assert haltreq on Hart 0 (dmcontrol = 0x8000_0001)
  (void)h.DmiTxn(0x10U, 0x80000001U, 2U);
  Check((h.dut->dbg_hart_haltreq_o & 1U) != 0U, "Debug DM asserted hart_haltreq_o[0]");
  Check((h.dut->dbg_hart_halted_o  & 1U) != 0U, "Cluster run-control latched hart_halted_o[0]");

  uint64_t r_st1 = h.DmiTxn(0x11U, 0U, 1U);
  uint32_t dmstatus1 = static_cast<uint32_t>((r_st1 >> 2) & 0xFFFFFFFFULL);
  Check((dmstatus1 & (1U << 9)) != 0U, "dmstatus allhalted == 1 after haltreq");
  Check((dmstatus1 & (1U << 8)) != 0U, "dmstatus anyhalted == 1 after haltreq");

  // Resume Hart 0 (dmcontrol = 0x4000_0001)
  (void)h.DmiTxn(0x10U, 0x40000001U, 2U);
  uint64_t r_st2 = h.DmiTxn(0x11U, 0U, 1U);
  uint32_t dmstatus2 = static_cast<uint32_t>((r_st2 >> 2) & 0xFFFFFFFFULL);
  Check((dmstatus2 & (1U << 11)) != 0U, "dmstatus allrunning == 1 after resumereq");
  Check((dmstatus2 & (1U << 17)) != 0U, "dmstatus allresumeack == 1 after resumereq");

  // Clear resumereq
  (void)h.DmiTxn(0x10U, 0x00000001U, 2U);

  // ========================================================================
  // PHASE 3: Live `PEER_CROSS_AUDIT` (MISR-64) & `CLUSTER_TMR` Fault Injection
  // ========================================================================
  std::printf("[Phase 3] Running PEER_CROSS_AUDIT & CLUSTER_TMR live fault-injection checks...\n");
  BuildLockstepAuditProgram(h.ram.mem);

  // 3a. PEER_CROSS_AUDIT Healthy Control (all cores execute identical program -> matching MISR-64!)
  h.dut->ras_mode_i           = 3U; // XVER_PEER_CROSS_AUDIT
  h.dut->xver_skew_sel_i      = 0U;
  h.dut->xver_inj_core_mask_i = 0U;
  h.dut->xver_inj_data_xor_i  = 0ULL;
  h.Reset(true, false);

  const uint32_t all_cores_mask = (1U << kNumCores) - 1U;
  bool all_wfi_healthy = false;
  for (int cyc = 0; cyc < 5000; ++cyc) {
    h.TickSys();
    if ((h.dut->core_wfi_halt_o & all_cores_mask) == all_cores_mask) {
      // Allow trailing cores' WFI retirement to commit into MISR-64
      for (int k = 0; k < 16; ++k) h.TickSys();
      all_wfi_healthy = true;
      break;
    }
  }
  Check(all_wfi_healthy, "Phase 3a healthy lockstep program reached WFI on all cores");
  h.dut->xver_audit_check_i = 1;
  h.dut->eval();
  const bool healthy_mismatch = (h.dut->xver_audit_mismatch_o != 0);
  h.TickSys();
  CheckEq(healthy_mismatch ? 1ULL : 0ULL, 0ULL, "PEER_CROSS_AUDIT healthy MISR-64 zero mismatch");
  CheckEq(h.dut->xver_core_fenced_o, 0ULL, "PEER_CROSS_AUDIT healthy zero fenced cores");
  h.dut->xver_audit_check_i = 0;
  h.TickSys();

  // 3b. PEER_CROSS_AUDIT Live Fault Injection on Core 1 -> Dynamic Fencing!
  h.dut->ras_mode_i           = 3U; // XVER_PEER_CROSS_AUDIT
  h.dut->xver_inj_core_mask_i = (1U << 1); // Corrupt Core 1 retire tap!
  h.dut->xver_inj_data_xor_i  = 0xDEADBEEF00000001ULL;
  h.Reset(true, false);

  bool all_wfi_fault = false;
  for (int cyc = 0; cyc < 5000; ++cyc) {
    h.TickSys();
    if ((h.dut->core_wfi_halt_o & all_cores_mask) == all_cores_mask) {
      for (int k = 0; k < 16; ++k) h.TickSys();
      all_wfi_fault = true;
      break;
    }
  }
  Check(all_wfi_fault, "Phase 3b fault-injected program reached WFI on all cores");
  h.dut->xver_audit_check_i = 1;
  h.dut->eval();
  bool saw_audit_mismatch = (h.dut->xver_audit_mismatch_o != 0);
  h.TickSys();
  h.dut->xver_audit_check_i = 0;
  h.TickSys();

  Check(saw_audit_mismatch, "PEER_CROSS_AUDIT detected injected MISR-64 divergence");
  Check((h.dut->xver_core_fenced_o & (1U << 1)) != 0U,
        "PEER_CROSS_AUDIT dynamically fenced faulty Core 1");
  Check(h.dut->xver_ras_log_total_o >= 1U, "RAS fault log recorded PEER_CROSS_AUDIT event");
  if constexpr (kNumCores >= 3) {
    // Graceful degradation on 6-core: ONLY Core 1 fenced, 5 healthy cores stay active!
    const uint32_t exp_active = all_cores_mask & ~(1U << 1);
    CheckEq(h.dut->xver_core_fenced_o, (1ULL << 1),
            "6-core graceful degradation: ONLY Core 1 fenced");
    CheckEq(h.dut->xver_active_core_mask_o, exp_active,
            "6-core graceful degradation: remaining 5 healthy cores stay active");
  }

  // 3c. CLUSTER_TMR 2-of-3 Majority Voter (0-Stall Single-Slice Fault Masking!)
  if constexpr (kNumCores >= 3) {
    h.dut->ras_mode_i           = 2U; // XVER_CLUSTER_TMR
    h.dut->xver_skew_sel_i      = 0U; // D=0 synchronous comparison
    h.dut->xver_inj_core_mask_i = 0U;
    h.dut->xver_inj_data_xor_i  = 0ULL;
    // Cold safety reset while all cores stay parked identically in WFI
    h.dut->safety_rst_n_i = 0;
    for (int i = 0; i < 4; ++i) h.TickSys();
    h.dut->safety_rst_n_i = 1;
    for (int i = 0; i < 4; ++i) h.TickSys();

    CheckEq(h.dut->xver_tmr_single_masked_o, 0ULL, "CLUSTER_TMR healthy zero single-slice faults");
    CheckEq(h.dut->cluster_bus_clamp_o, 0ULL, "CLUSTER_TMR healthy zero bus clamp");

    // Inject Byzantine data corruption on Slice 1 (Core 1) -> Slices 0 & 2 outvote Slice 1!
    h.dut->xver_inj_core_mask_i = (1U << 1);
    h.dut->xver_inj_data_xor_i  = 0x00FF00FF12345678ULL;
    h.dut->eval();
    bool tmr_masked_live = (h.dut->xver_tmr_single_masked_o != 0);
    uint8_t tmr_slice    = h.dut->xver_tmr_fault_slice_o;
    h.TickSys();
    h.dut->xver_inj_core_mask_i = 0U;
    h.dut->xver_inj_data_xor_i  = 0ULL;
    h.TickSys();

    Check(tmr_masked_live, "CLUSTER_TMR masked single-slice fault in 0 stall cycles");
    CheckEq(tmr_slice, 0x2ULL, "CLUSTER_TMR isolated exact faulty Slice 1 (3'b010)");
    CheckEq(h.dut->xver_tmr_scrub_req_o, 1ULL, "CLUSTER_TMR asserted online scrub request");
    Check(h.dut->xver_tmr_masked_cnt_o >= 1U, "CLUSTER_TMR masked fault counter incremented");
    CheckEq(h.dut->cluster_bus_clamp_o, 0ULL, "CLUSTER_TMR kept bus_clamp=0 on masked single fault");
    CheckEq(h.dut->sentinel_err_dr_o, 0x1ULL, "Coh-Sentinel remained healthy (2'b01) through TMR");
  }

  std::printf("==================================================================\n");
  std::printf(" SUMMARY (NUM_CORES=%d, NUM_BANKS=%d): %d PASS, %d FAIL\n",
              kNumCores, kNumBanks, g_pass, g_fail);
  std::printf("==================================================================\n");
  return (g_fail == 0) ? 0 : 1;
}
