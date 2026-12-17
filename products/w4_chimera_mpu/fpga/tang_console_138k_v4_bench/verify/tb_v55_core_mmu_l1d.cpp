// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_v55_core_mmu_l1d.cpp -- Comprehensive W1.5 (Lake Wingra) v5.5 Track A
// Verification Harness (`mcu_core_top`: Micro-MMU + PMP + 16 KiB L1D + ASIC)
//
// Modes (`--mode=<name>`):
//   bare-latency : Zero-jitter Bare-mode Tile-L0 hot-loop & BootROM latency
//                  benchmark + 12 KiB L1D-hit working-set test.
//   mmu-full     : Full end-to-end RV64 architectural & security suite:
//                  T2.1 Sv39 4 KiB & 2 MiB superpages, M/S/U, SRET/MRET,
//                       ECALL(8/9/11), medeleg, TSR/TVM/TW.
//                  T2.2 ASID isolation, G=1 global pages, SFENCE.VMA all 4
//                       forms, and PTW STB-drain coherency under STB lag.
//                  T2.3 mstatus.{SUM, MXR, MPRV} + MRET clearing MPRV.
//                  T2.4 Svade A=0/D=0 (mcause=12/13/15), W^X, non-canonical
//                       VA, reserved PTE, menvcfg.PBMTE=0 reserved PBMT fault.
//                  T2.5 Svpbmt NC/IO bypassing Tile-L0 + L1D (0 hits/misses)
//                       and STB drain before IO load.
//                  T2.6 PMP NA4/NAPOT/TOR/L=1 lock, fetch/load/store/AMO-RO
//                       denies (mcause=1/5/7), and Sv39 -> PMP order.
//                  T2.7 L1D 16 KiB 2-way PIPT: 1-cycle fill256 hit into
//                       Tile-L0, 4-beat ARLEN=3 XIP Flash & QSPI PSRAM refill,
//                       write-through coherence, FENCE.I flush, CSR 0x7E5..7EA.
//                  T2.8 Chimera Security Gate (cold & warm UOC):
//                       (1) 66-bit OOB -> mcause=20 before Sv39 (0 PTW walks)
//                       (2) Sv39 fault -> mcause=13/15, 0 transient data,
//                           0 Tile-L0/L1D allocation
//                       (3) Sv39 -> PMP deny -> mcause=5, 0 bus/L0/L1D alloc
//                       (4) Sv39 valid guest VA != PA -> exact result!
//   mbist63      : 63/63 ASIC ECOS hard-SRAM MBIST sweep (58 legacy + 5 new
//                  L1D 512x64 macros at mbist_sel_i 9..13, 0 aliasing).
// ============================================================================

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <unordered_map>
#include <vector>

#include "verilated.h"
#include "Vmcu_core_top.h"
#include "../fw/thumb2/thumb2_payloads.h"

// ============================================================================
// Memory Map Constants (matches W1.5 v5.5 SoC architecture)
// ============================================================================
static constexpr uint64_t MMIO_BASE       = 0x10000000ULL;
static constexpr uint64_t REG_DONE        = 0x10000000ULL;
static constexpr uint64_t REG_PUSH        = 0x10000008ULL;
static constexpr uint64_t REG_CYC         = 0x10000010ULL;
static constexpr uint64_t REG_DMEM_AR_CNT = 0x10000018ULL;
static constexpr uint64_t REG_ARLEN3_CNT  = 0x10000020ULL;
static constexpr uint64_t REG_DMEM_AW_CNT = 0x10000028ULL;
static constexpr uint64_t REG_STB_LAG     = 0x10000030ULL;
static constexpr uint64_t REG_L0_HITS     = 0x10000038ULL;
static constexpr uint64_t REG_L0_MISSES   = 0x10000040ULL;
static constexpr uint64_t REG_L1D_HITS    = 0x10000048ULL;
static constexpr uint64_t REG_L1D_MISSES  = 0x10000050ULL;
static constexpr uint64_t REG_MMU_HITS    = 0x10000058ULL;
static constexpr uint64_t REG_MMU_MISSES  = 0x10000060ULL;
static constexpr uint64_t REG_MMU_WALKS   = 0x10000068ULL;
static constexpr uint64_t REG_MMU_FAULTS  = 0x10000070ULL;
static constexpr uint64_t REG_WATCH_ADDR  = 0x10000078ULL;
static constexpr uint64_t REG_WATCH_HITS  = 0x10000080ULL;
static constexpr uint64_t REG_WATCH_ORD   = 0x10000088ULL;
static constexpr uint64_t REG_L0_INV      = 0x10000090ULL;
static constexpr uint64_t REG_IMEM_LAG    = 0x10000098ULL;
static constexpr uint64_t REG_IMEM_PROTO  = 0x100000A0ULL;
static constexpr uint64_t REG_IMEM_AR_CNT = 0x100000A8ULL;

static constexpr uint64_t XIP_BASE        = 0x20000000ULL;
static constexpr size_t   XIP_SIZE        = 256 * 1024;    // 256 KiB XIP Flash (RO)
static constexpr uint64_t PSRAM_BASE      = 0x30000000ULL;
static constexpr size_t   PSRAM_SIZE      = 256 * 1024;    // 256 KiB QSPI PSRAM (RW)
static constexpr uint64_t SRAM_BASE       = 0x40000000ULL;
static constexpr size_t   SRAM_SIZE       = 8 * 1024 * 1024; // 8 MiB Main SRAM (covers 2 MiB superpages!)
static constexpr uint64_t BRAM_BASE       = 0x80000000ULL;
static constexpr size_t   BRAM_SIZE       = 16 * 1024;     // 16 KiB BootROM / Stage-0 BRAM

// CSR Numbers
static constexpr uint32_t CSR_SSTATUS     = 0x100;
static constexpr uint32_t CSR_SIE         = 0x104;
static constexpr uint32_t CSR_STVEC       = 0x105;
static constexpr uint32_t CSR_SCOUNTEREN  = 0x106;
static constexpr uint32_t CSR_SENVCFG     = 0x10A;
static constexpr uint32_t CSR_SSCRATCH    = 0x140;
static constexpr uint32_t CSR_SEPC        = 0x141;
static constexpr uint32_t CSR_SCAUSE      = 0x142;
static constexpr uint32_t CSR_STVAL       = 0x143;
static constexpr uint32_t CSR_SIP         = 0x144;
static constexpr uint32_t CSR_SATP        = 0x180;
static constexpr uint32_t CSR_MSTATUS     = 0x300;
static constexpr uint32_t CSR_MISA        = 0x301;
static constexpr uint32_t CSR_MEDELEG     = 0x302;
static constexpr uint32_t CSR_MIDELEG     = 0x303;
static constexpr uint32_t CSR_MTVEC       = 0x305;
static constexpr uint32_t CSR_MCOUNTEREN  = 0x306;
static constexpr uint32_t CSR_MENVCFG     = 0x30A;
static constexpr uint32_t CSR_MSCRATCH    = 0x340;
static constexpr uint32_t CSR_MEPC        = 0x341;
static constexpr uint32_t CSR_MCAUSE      = 0x342;
static constexpr uint32_t CSR_MTVAL       = 0x343;
static constexpr uint32_t CSR_PMPCFG0     = 0x3A0;
static constexpr uint32_t CSR_PMPADDR0    = 0x3B0;
static constexpr uint32_t CSR_MCYCLE      = 0xB00;
static constexpr uint32_t CSR_CHIM_MODE   = 0x7C0;
static constexpr uint32_t CSR_CHIM_XCMD   = 0x7C1;
static constexpr uint32_t CSR_CHIM_CFGA   = 0x7C2;
static constexpr uint32_t CSR_CHIM_CFGD   = 0x7C3;
static constexpr uint32_t CSR_CHIM_LMBASE = 0x7C4;
static constexpr uint32_t CSR_CHIM_LMLIM  = 0x7C5;
static constexpr uint32_t CSR_CHIM_WDT    = 0x7C6;
static constexpr uint32_t CSR_CHIM_LOCIDX = 0x7C8;
static constexpr uint32_t CSR_CHIM_LOCDAT = 0x7C9;
static constexpr uint32_t CSR_CHIM_GSUB   = 0x7D0;
static constexpr uint32_t CSR_CHIM_VSUB   = 0x7D1;
static constexpr uint32_t CSR_CHIM_VLOC   = 0x7D2;
static constexpr uint32_t CSR_CHIM_RETSNT = 0x7D3;
static constexpr uint32_t CSR_CHIM_CBASE  = 0x7DB;
static constexpr uint32_t CSR_CHIM_DTBLB  = 0x7DC;
static constexpr uint32_t CSR_CHIM_GUARD  = 0x7DE;
static constexpr uint32_t CSR_CHIM_CLIM   = 0x7E2;
static constexpr uint32_t CSR_CHIM_DTBLL  = 0x7E3;
static constexpr uint32_t CSR_L1D_HITS    = 0x7E5;
static constexpr uint32_t CSR_L1D_MISS    = 0x7E6;
static constexpr uint32_t CSR_MMU_HITS    = 0x7E7;
static constexpr uint32_t CSR_MMU_MISS    = 0x7E8;
static constexpr uint32_t CSR_MMU_WALKS   = 0x7E9;
static constexpr uint32_t CSR_MMU_FAULTS  = 0x7EA;

// Register Aliases
enum Reg : uint32_t {
  X0 = 0, RA = 1, SP = 2, GP = 3, TP = 4,
  T0 = 5, T1 = 6, T2 = 7,
  S0 = 8, S1 = 9,
  A0 = 10, A1 = 11, A2 = 12, A3 = 13, A4 = 14, A5 = 15, A6 = 16, A7 = 17,
  S2 = 18, S3 = 19, S4 = 20, S5 = 21, S6 = 22, S7 = 23, S8 = 24, S9 = 25, S10 = 26, S11 = 27,
  T3 = 28, T4 = 29, T5 = 30, T6 = 31
};

// Sv39 PTE Flags
static constexpr uint64_t PTE_V = 1ULL << 0;
static constexpr uint64_t PTE_R = 1ULL << 1;
static constexpr uint64_t PTE_W = 1ULL << 2;
static constexpr uint64_t PTE_X = 1ULL << 3;
static constexpr uint64_t PTE_U = 1ULL << 4;
static constexpr uint64_t PTE_G = 1ULL << 5;
static constexpr uint64_t PTE_A = 1ULL << 6;
static constexpr uint64_t PTE_D = 1ULL << 7;

static inline uint64_t make_pte(uint64_t pa, uint64_t flags, uint64_t pbmt = 0) {
  return ((pbmt & 3ULL) << 61) | (((pa >> 12) & ((1ULL << 44) - 1ULL)) << 10) | flags;
}

static inline uint64_t make_satp(uint16_t asid, uint64_t root_pa) {
  return (8ULL << 60) | (uint64_t(asid) << 44) | ((root_pa >> 12) & ((1ULL << 44) - 1ULL));
}

// ============================================================================
// Minimal RV64IA_Zicsr_Zifencei Assembler with Label Fixups
// ============================================================================
struct RvAsm {
  uint64_t base_pc;
  std::vector<uint32_t> code;
  std::unordered_map<std::string, size_t> labels;
  struct Fixup { size_t idx; std::string lbl; bool is_jal; uint32_t rd; uint32_t f3; uint32_t rs1; uint32_t rs2; };
  std::vector<Fixup> fixups;

  explicit RvAsm(uint64_t base) : base_pc(base) {}

  uint64_t pc() const { return base_pc + code.size() * 4ULL; }
  void emit(uint32_t w) { code.push_back(w); }
  void label(const std::string& name) { labels[name] = code.size(); }

  void resolve() {
    for (const auto& fx : fixups) {
      auto it = labels.find(fx.lbl);
      if (it == labels.end()) {
        std::fprintf(stderr, "FATAL: unresolved label '%s'\n", fx.lbl.c_str());
        std::exit(2);
      }
      int64_t off = int64_t(it->second - fx.idx) * 4LL;
      if (fx.is_jal) {
        uint32_t u = uint32_t(off);
        code[fx.idx] = (((u >> 20) & 1U) << 31) | (((u >> 1) & 0x3FFU) << 21) |
                       (((u >> 11) & 1U) << 20) | (((u >> 12) & 0xFFU) << 12) |
                       (fx.rd << 7) | 0x6FU;
      } else {
        uint32_t u = uint32_t(off);
        code[fx.idx] = (((u >> 12) & 1U) << 31) | (((u >> 5) & 0x3FU) << 25) |
                       (fx.rs2 << 20) | (fx.rs1 << 15) | (fx.f3 << 12) |
                       (((u >> 1) & 0xFU) << 8) | (((u >> 11) & 1U) << 7) | 0x63U;
      }
    }
    fixups.clear();
  }

  void lui(uint32_t rd, uint32_t imm20) { emit((imm20 << 12) | (rd << 7) | 0x37U); }
  void addi(uint32_t rd, uint32_t rs1, int32_t imm12) {
    emit(((uint32_t(imm12) & 0xFFFU) << 20) | (rs1 << 15) | (0U << 12) | (rd << 7) | 0x13U);
  }
  void ori(uint32_t rd, uint32_t rs1, int32_t imm12) {
    emit(((uint32_t(imm12) & 0xFFFU) << 20) | (rs1 << 15) | (6U << 12) | (rd << 7) | 0x13U);
  }
  void andi(uint32_t rd, uint32_t rs1, int32_t imm12) {
    emit(((uint32_t(imm12) & 0xFFFU) << 20) | (rs1 << 15) | (7U << 12) | (rd << 7) | 0x13U);
  }
  void slli(uint32_t rd, uint32_t rs1, uint32_t sh) {
    emit(((sh & 0x3FU) << 20) | (rs1 << 15) | (1U << 12) | (rd << 7) | 0x13U);
  }
  void srli(uint32_t rd, uint32_t rs1, uint32_t sh) {
    emit(((sh & 0x3FU) << 20) | (rs1 << 15) | (5U << 12) | (rd << 7) | 0x13U);
  }
  void add(uint32_t rd, uint32_t rs1, uint32_t rs2) {
    emit((0U << 25) | (rs2 << 20) | (rs1 << 15) | (0U << 12) | (rd << 7) | 0x33U);
  }
  void sub(uint32_t rd, uint32_t rs1, uint32_t rs2) {
    emit((0x20U << 25) | (rs2 << 20) | (rs1 << 15) | (0U << 12) | (rd << 7) | 0x33U);
  }
  void or_(uint32_t rd, uint32_t rs1, uint32_t rs2) {
    emit((0U << 25) | (rs2 << 20) | (rs1 << 15) | (6U << 12) | (rd << 7) | 0x33U);
  }
  void xor_(uint32_t rd, uint32_t rs1, uint32_t rs2) {
    emit((0U << 25) | (rs2 << 20) | (rs1 << 15) | (4U << 12) | (rd << 7) | 0x33U);
  }
  void ld(uint32_t rd, uint32_t rs1, int32_t imm12 = 0) {
    emit(((uint32_t(imm12) & 0xFFFU) << 20) | (rs1 << 15) | (3U << 12) | (rd << 7) | 0x03U);
  }
  void lw(uint32_t rd, uint32_t rs1, int32_t imm12 = 0) {
    emit(((uint32_t(imm12) & 0xFFFU) << 20) | (rs1 << 15) | (2U << 12) | (rd << 7) | 0x03U);
  }
  void lwu(uint32_t rd, uint32_t rs1, int32_t imm12 = 0) {
    emit(((uint32_t(imm12) & 0xFFFU) << 20) | (rs1 << 15) | (6U << 12) | (rd << 7) | 0x03U);
  }
  void sd(uint32_t rs2, uint32_t rs1, int32_t imm12 = 0) {
    uint32_t u = uint32_t(imm12) & 0xFFFU;
    emit(((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (3U << 12) | ((u & 0x1FU) << 7) | 0x23U);
  }
  void sw(uint32_t rs2, uint32_t rs1, int32_t imm12 = 0) {
    uint32_t u = uint32_t(imm12) & 0xFFFU;
    emit(((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (2U << 12) | ((u & 0x1FU) << 7) | 0x23U);
  }
  void sb(uint32_t rs2, uint32_t rs1, int32_t imm12 = 0) {
    uint32_t u = uint32_t(imm12) & 0xFFFU;
    emit(((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (0U << 12) | ((u & 0x1FU) << 7) | 0x23U);
  }
  void jal(uint32_t rd, const std::string& lbl) {
    fixups.push_back({code.size(), lbl, true, rd, 0, 0, 0});
    emit(0);
  }
  void jalr(uint32_t rd, uint32_t rs1, int32_t imm12 = 0) {
    emit(((uint32_t(imm12) & 0xFFFU) << 20) | (rs1 << 15) | (0U << 12) | (rd << 7) | 0x67U);
  }
  void bne(uint32_t rs1, uint32_t rs2, const std::string& lbl) {
    fixups.push_back({code.size(), lbl, false, 0, 1, rs1, rs2});
    emit(0);
  }
  void beq(uint32_t rs1, uint32_t rs2, const std::string& lbl) {
    fixups.push_back({code.size(), lbl, false, 0, 0, rs1, rs2});
    emit(0);
  }
  void blt(uint32_t rs1, uint32_t rs2, const std::string& lbl) {
    fixups.push_back({code.size(), lbl, false, 0, 4, rs1, rs2});
    emit(0);
  }
  void csrrw(uint32_t rd, uint32_t csr, uint32_t rs1) {
    emit(((csr & 0xFFFU) << 20) | (rs1 << 15) | (1U << 12) | (rd << 7) | 0x73U);
  }
  void csrrs(uint32_t rd, uint32_t csr, uint32_t rs1) {
    emit(((csr & 0xFFFU) << 20) | (rs1 << 15) | (2U << 12) | (rd << 7) | 0x73U);
  }
  void csrrc(uint32_t rd, uint32_t csr, uint32_t rs1) {
    emit(((csr & 0xFFFU) << 20) | (rs1 << 15) | (3U << 12) | (rd << 7) | 0x73U);
  }
  void csrr(uint32_t rd, uint32_t csr) { csrrs(rd, csr, X0); }
  void csrw(uint32_t csr, uint32_t rs1) { csrrw(X0, csr, rs1); }
  void csrs(uint32_t csr, uint32_t rs1) { csrrs(X0, csr, rs1); }
  void csrc(uint32_t csr, uint32_t rs1) { csrrc(X0, csr, rs1); }
  void ecall() { emit(0x00000073U); }
  void ebreak() { emit(0x00100073U); }
  void sret() { emit(0x10200073U); }
  void mret() { emit(0x30200073U); }
  void wfi() { emit(0x10500073U); }
  void fence() { emit(0x0FF0000FU); }
  void fence_i() { emit(0x0000100FU); }
  void sfence_vma(uint32_t rs1 = X0, uint32_t rs2 = X0) {
    emit((0x09U << 25) | (rs2 << 20) | (rs1 << 15) | 0x00000073U);
  }
  void amoadd_w(uint32_t rd, uint32_t rs2, uint32_t rs1) {
    emit((0x00U << 27) | (rs2 << 20) | (rs1 << 15) | (2U << 12) | (rd << 7) | 0x2FU);
  }
  void lr_d(uint32_t rd, uint32_t rs1) {
    emit((0x02U << 27) | (0U << 20) | (rs1 << 15) | (3U << 12) | (rd << 7) | 0x2FU);
  }
  void sc_d(uint32_t rd, uint32_t rs2, uint32_t rs1) {
    emit((0x03U << 27) | (rs2 << 20) | (rs1 << 15) | (3U << 12) | (rd << 7) | 0x2FU);
  }
  void nop() { addi(X0, X0, 0); }
  void j(const std::string& lbl) { jal(X0, lbl); }
  void jr(uint32_t rs1) { jalr(X0, rs1, 0); }
  void mv(uint32_t rd, uint32_t rs1) { addi(rd, rs1, 0); }

  void li64(uint32_t rd, uint64_t val) {
    int64_t sval = int64_t(val);
    if (sval >= -2048LL && sval <= 2047LL) {
      addi(rd, X0, int32_t(sval));
      return;
    }
    if (sval >= -0x7FFFF800LL && sval <= 0x7FFFF7FFLL) {
      int32_t lo = int32_t(val & 0xFFFULL);
      if (lo >= 2048) lo -= 4096;
      uint32_t hi = uint32_t(int32_t(val) - lo) >> 12;
      lui(rd, hi);
      if (lo != 0) addi(rd, rd, lo);
      return;
    }
    // Universal 64-bit immediate builder (100% non-negative chunks, zero sign-ext bugs)
    addi(rd, X0, int32_t((val >> 53) & 0x7FFULL));
    slli(rd, rd, 11); ori(rd, rd, int32_t((val >> 42) & 0x7FFULL));
    slli(rd, rd, 11); ori(rd, rd, int32_t((val >> 31) & 0x7FFULL));
    slli(rd, rd, 11); ori(rd, rd, int32_t((val >> 20) & 0x7FFULL));
    slli(rd, rd, 11); ori(rd, rd, int32_t((val >>  9) & 0x7FFULL));
    slli(rd, rd,  9); ori(rd, rd, int32_t( val        & 0x1FFULL));
  }

  void push_reg(uint32_t rs, uint32_t tmp_mmio) {
    li64(tmp_mmio, REG_PUSH);
    sd(rs, tmp_mmio, 0);
  }
  void finish(uint64_t code_val, uint32_t tmp0, uint32_t tmp1) {
    li64(tmp0, REG_DONE);
    li64(tmp1, code_val);
    sd(tmp1, tmp0, 0);
    label("__halt_spin_" + std::to_string(code.size()));
    emit(0x0000006FU); // j .
  }
};

// ============================================================================
// Multi-Region Cycle-Accurate SoC Harness for `mcu_core_top`
// ============================================================================
struct V55Harness {
  Vmcu_core_top        dut;
  std::vector<uint8_t> bram;
  std::vector<uint8_t> sram;
  std::vector<uint8_t> xip;
  std::vector<uint8_t> psram;

  // BRAM 1-cycle synchronous read output
  uint64_t bram_q = 0x0000001300000013ULL;

  // IMEM AXI4 Read Channel
  bool     im_busy = false;
  uint64_t im_addr = 0;
  uint8_t  im_len  = 0;
  uint8_t  im_beat = 0;
  int      im_wait = 0;
  uint8_t  im_resp = 0;
  int      imem_lag = 0;
  uint64_t imem_ar_cnt = 0;
  bool     imem_proto_ok = true;
  bool     prev_im_arvalid = false;
  bool     prev_im_arready = false;
  uint64_t prev_im_araddr  = 0;
  uint8_t  prev_im_arlen   = 0;

  // DMEM AXI4 Read Channel (supports both 1-beat fill256 and 4-beat ARLEN=3)
  bool     dr_busy      = false;
  uint64_t dr_addr      = 0;
  uint8_t  dr_len       = 0;
  uint8_t  dr_beat      = 0;
  int      dr_wait      = 0;
  bool     dr_is_mmio   = false;
  uint64_t dr_mmio_val  = 0;
  uint8_t  dr_resp      = 0;
  bool     dr_do_f256   = false;

  // DMEM AXI4 Write Channel (configurable STB lag)
  bool     dw_aw_got    = false;
  bool     dw_w_got     = false;
  uint64_t dw_addr      = 0;
  uint64_t dw_data      = 0;
  uint8_t  dw_strb      = 0;
  bool     dw_b_pend    = false;
  int      dw_b_wait    = 0;
  uint8_t  dw_b_resp    = 0;
  bool     dw_do_commit = false;

  // Telemetry & Watchpoints
  uint64_t cyc             = 0;
  uint64_t dmem_ar_cnt     = 0;
  uint64_t dmem_arlen3_cnt = 0;
  uint64_t dmem_aw_cnt     = 0;
  int      stb_lag         = 0;
  uint64_t watch_addr      = 0;
  uint64_t watch_ar_hits   = 0;
  uint64_t watch_last_wr_b = 0;
  bool     watch_ord_ok    = true;
  bool     l0_inv_pulse    = false;
  bool     done            = false;
  uint64_t done_code       = 0;
  std::vector<uint64_t> pushed;

  V55Harness() : bram(BRAM_SIZE, 0), sram(SRAM_SIZE, 0), xip(XIP_SIZE, 0), psram(PSRAM_SIZE, 0) {
    reset_state();
  }

  void reset_state() {
    std::fill(bram.begin(), bram.end(), 0);
    std::fill(sram.begin(), sram.end(), 0);
    std::fill(xip.begin(), xip.end(), 0);
    std::fill(psram.begin(), psram.end(), 0);
    bram_q          = 0x0000001300000013ULL;
    im_busy         = false;
    im_resp         = 0;
    imem_lag        = 0;
    imem_ar_cnt     = 0;
    imem_proto_ok   = true;
    prev_im_arvalid = false;
    prev_im_arready = false;
    prev_im_araddr  = 0;
    prev_im_arlen   = 0;
    dr_busy         = false;
    dw_aw_got       = false;
    dw_w_got        = false;
    dw_b_pend       = false;
    dw_do_commit    = false;
    cyc             = 0;
    dmem_ar_cnt     = 0;
    dmem_arlen3_cnt = 0;
    dmem_aw_cnt     = 0;
    stb_lag         = 0;
    watch_addr      = 0;
    watch_ar_hits   = 0;
    watch_last_wr_b = 0;
    watch_ord_ok    = true;
    l0_inv_pulse    = false;
    done            = false;
    done_code       = 0;
    pushed.clear();

    dut.clk_i                = 0;
    dut.rst_i                = 1;
    dut.imem_arready_i       = 0;
    dut.imem_rvalid_i        = 0;
    dut.imem_rdata_i         = 0;
    dut.imem_rresp_i         = 0;
    dut.imem_rlast_i         = 0;
    dut.dmem_arready_i       = 0;
    dut.dmem_rvalid_i        = 0;
    dut.dmem_rdata_i         = 0;
    dut.dmem_rresp_i         = 0;
    dut.dmem_rlast_i         = 0;
    dut.dmem_fill256_valid_i = 0;
    for (int i = 0; i < 8; ++i) dut.dmem_fill256_data_i[i] = 0;
    dut.dmem_awready_i       = 0;
    dut.dmem_wready_i        = 0;
    dut.dmem_bvalid_i        = 0;
    dut.dmem_bresp_i         = 0;
    dut.l0_en_i              = 1;
    dut.l0_dtcm_en_i         = 0;
    dut.l0_flash_inv_i       = 0;
    dut.l0_domain_id_i       = 0;
    dut.l0_clear_ctrs_i      = 0;
    dut.bram_if_dat_i        = 0x0000001300000013ULL;
    dut.irq_msip_i           = 0;
    dut.irq_mtip_i           = 0;
    dut.irq_meip_i           = 0;
    dut.mtime_i              = 0;
    dut.dft_scan_en_i        = 0;
    dut.dft_test_mode_i      = 0;
    dut.mbist_en_i           = 0;
    dut.mbist_we_i           = 0;
    dut.mbist_sel_i          = 0;
    dut.mbist_addr_i         = 0;
    for (int i = 0; i < 4; ++i) dut.mbist_din_i[i] = 0;
  }

  void write_mem64(uint64_t pa, uint64_t val, uint8_t strb = 0xFF) {
    uint64_t a = pa & ~7ULL;
    uint8_t* ptr = nullptr;
    if (a >= SRAM_BASE && (a - SRAM_BASE + 8) <= SRAM_SIZE) {
      ptr = &sram[a - SRAM_BASE];
    } else if (a >= PSRAM_BASE && (a - PSRAM_BASE + 8) <= PSRAM_SIZE) {
      ptr = &psram[a - PSRAM_BASE];
    } else if (a >= BRAM_BASE && (a - BRAM_BASE + 8) <= BRAM_SIZE) {
      ptr = &bram[a - BRAM_BASE];
    } else if (a >= XIP_BASE && (a - XIP_BASE + 8) <= XIP_SIZE) {
      ptr = &xip[a - XIP_BASE];
    }
    if (!ptr) return;
    for (int b = 0; b < 8; ++b) {
      if ((strb >> b) & 1U) ptr[b] = uint8_t((val >> (b * 8)) & 0xFFU);
    }
  }

  void write_mem32(uint64_t pa, uint32_t val) {
    uint64_t a = pa & ~3ULL;
    uint8_t* ptr = nullptr;
    if (a >= SRAM_BASE && (a - SRAM_BASE + 4) <= SRAM_SIZE)       ptr = &sram[a - SRAM_BASE];
    else if (a >= PSRAM_BASE && (a - PSRAM_BASE + 4) <= PSRAM_SIZE) ptr = &psram[a - PSRAM_BASE];
    else if (a >= BRAM_BASE && (a - BRAM_BASE + 4) <= BRAM_SIZE)    ptr = &bram[a - BRAM_BASE];
    else if (a >= XIP_BASE && (a - XIP_BASE + 4) <= XIP_SIZE)       ptr = &xip[a - XIP_BASE];
    if (ptr) std::memcpy(ptr, &val, 4);
  }

  void write_mem16(uint64_t pa, uint16_t val) {
    uint64_t a = pa & ~1ULL;
    uint8_t* ptr = nullptr;
    if (a >= SRAM_BASE && (a - SRAM_BASE + 2) <= SRAM_SIZE)       ptr = &sram[a - SRAM_BASE];
    else if (a >= PSRAM_BASE && (a - PSRAM_BASE + 2) <= PSRAM_SIZE) ptr = &psram[a - PSRAM_BASE];
    else if (a >= BRAM_BASE && (a - BRAM_BASE + 2) <= BRAM_SIZE)    ptr = &bram[a - BRAM_BASE];
    else if (a >= XIP_BASE && (a - XIP_BASE + 2) <= XIP_SIZE)       ptr = &xip[a - XIP_BASE];
    if (ptr) std::memcpy(ptr, &val, 2);
  }

  void write_mem8(uint64_t pa, uint8_t val) {
    uint8_t* ptr = nullptr;
    if (pa >= SRAM_BASE && (pa - SRAM_BASE + 1) <= SRAM_SIZE)        ptr = &sram[pa - SRAM_BASE];
    else if (pa >= PSRAM_BASE && (pa - PSRAM_BASE + 1) <= PSRAM_SIZE) ptr = &psram[pa - PSRAM_BASE];
    else if (pa >= BRAM_BASE && (pa - BRAM_BASE + 1) <= BRAM_SIZE)    ptr = &bram[pa - BRAM_BASE];
    else if (pa >= XIP_BASE && (pa - XIP_BASE + 1) <= XIP_SIZE)       ptr = &xip[pa - XIP_BASE];
    if (ptr) *ptr = val;
  }

  uint64_t read_mem64(uint64_t pa) const {
    uint64_t a = pa & ~7ULL;
    const uint8_t* ptr = nullptr;
    if (a >= SRAM_BASE && (a - SRAM_BASE + 8) <= SRAM_SIZE)       ptr = &sram[a - SRAM_BASE];
    else if (a >= PSRAM_BASE && (a - PSRAM_BASE + 8) <= PSRAM_SIZE) ptr = &psram[a - PSRAM_BASE];
    else if (a >= BRAM_BASE && (a - BRAM_BASE + 8) <= BRAM_SIZE)    ptr = &bram[a - BRAM_BASE];
    else if (a >= XIP_BASE && (a - XIP_BASE + 8) <= XIP_SIZE)       ptr = &xip[a - XIP_BASE];
    if (!ptr) return 0ULL;
    uint64_t v = 0;
    std::memcpy(&v, ptr, 8);
    return v;
  }

  void load_asm(const RvAsm& a) {
    for (size_t i = 0; i < a.code.size(); ++i) {
      write_mem32(a.base_pc + i * 4ULL, a.code[i]);
    }
  }

  void reset_pulse(int cycles = 12) {
    dut.rst_i = 1;
    for (int i = 0; i < cycles; ++i) {
      dut.clk_i = 1; dut.eval();
      dut.clk_i = 0; dut.eval();
    }
    dut.rst_i = 0;
    dut.eval();
  }

  void tick() {
    // Drive slave inputs before rising edge
    dut.bram_if_dat_i  = bram_q;
    dut.l0_flash_inv_i = l0_inv_pulse ? 1 : 0;

    dut.imem_arready_i = im_busy ? 0 : 1;
    bool im_r_now      = im_busy && (im_wait == 0);
    uint64_t im_ba     = im_addr + uint64_t(im_beat) * 8ULL;
    dut.imem_rvalid_i  = im_r_now ? 1 : 0;
    dut.imem_rdata_i   = (im_r_now && (im_resp == 0)) ? read_mem64(im_ba) : 0ULL;
    dut.imem_rresp_i   = im_r_now ? im_resp : 0;
    dut.imem_rlast_i   = (im_r_now && (im_beat == im_len)) ? 1 : 0;

    dut.dmem_arready_i = dr_busy ? 0 : 1;
    bool dr_r_now      = dr_busy && (dr_wait == 0);
    uint64_t dr_ba     = (dr_len > 0) ? ((dr_addr & ~31ULL) + uint64_t(dr_beat) * 8ULL) : (dr_addr & ~7ULL);
    dut.dmem_rvalid_i  = dr_r_now ? 1 : 0;
    dut.dmem_rdata_i   = dr_r_now ? (dr_is_mmio ? dr_mmio_val : read_mem64(dr_ba)) : 0ULL;
    dut.dmem_rresp_i   = dr_r_now ? dr_resp : 0;
    dut.dmem_rlast_i   = (dr_r_now && (dr_beat == dr_len)) ? 1 : 0;

    if (dr_r_now && dr_do_f256 && dr_resp == 0) {
      uint64_t line_base = dr_addr & ~31ULL;
      dut.dmem_fill256_valid_i = 1;
      for (int w = 0; w < 4; ++w) {
        uint64_t q = read_mem64(line_base + uint64_t(w) * 8ULL);
        dut.dmem_fill256_data_i[w * 2 + 0] = uint32_t(q & 0xFFFFFFFFULL);
        dut.dmem_fill256_data_i[w * 2 + 1] = uint32_t(q >> 32);
      }
    } else {
      dut.dmem_fill256_valid_i = 0;
      for (int i = 0; i < 8; ++i) dut.dmem_fill256_data_i[i] = 0;
    }

    dut.dmem_awready_i = (!dw_aw_got && !dw_b_pend) ? 1 : 0;
    dut.dmem_wready_i  = (!dw_w_got  && !dw_b_pend) ? 1 : 0;
    bool dw_b_now      = dw_b_pend && (dw_b_wait == 0);
    dut.dmem_bvalid_i  = dw_b_now ? 1 : 0;
    dut.dmem_bresp_i   = dw_b_now ? dw_b_resp : 0;
    dut.mtime_i        = cyc;

    dut.eval();

    // Sample master signals before rising edge
    bool     bram_en   = dut.bram_if_en_o;
    uint32_t bram_adr  = dut.bram_if_adr_o;

    bool     im_ar     = dut.imem_arvalid_o && dut.imem_arready_i;
    uint64_t im_ar_a   = dut.imem_araddr_o;
    uint8_t  im_ar_l   = dut.imem_arlen_o;
    bool     im_r      = dut.imem_rvalid_i && dut.imem_rready_o;

    // AXI4 IMEM AR-channel stability monitor (valid/addr/len must stay constant while !arready!)
    if (cyc > 0 && prev_im_arvalid && !prev_im_arready) {
      if (!dut.imem_arvalid_o || dut.imem_araddr_o != prev_im_araddr || dut.imem_arlen_o != prev_im_arlen) {
        imem_proto_ok = false;
      }
    }
    prev_im_arvalid = (dut.imem_arvalid_o != 0);
    prev_im_arready = (dut.imem_arready_i != 0);
    prev_im_araddr  = dut.imem_araddr_o;
    prev_im_arlen   = dut.imem_arlen_o;

    bool     dr_ar     = dut.dmem_arvalid_o && dut.dmem_arready_i;
    uint64_t dr_ar_a   = dut.dmem_araddr_o;
    uint8_t  dr_ar_l   = dut.dmem_arlen_o;
    bool     dr_r      = dut.dmem_rvalid_i && dut.dmem_rready_o;

    bool     dw_aw     = dut.dmem_awvalid_o && dut.dmem_awready_i;
    uint64_t dw_aw_a   = dut.dmem_awaddr_o;
    bool     dw_w      = dut.dmem_wvalid_o && dut.dmem_wready_i;
    uint64_t dw_w_d    = dut.dmem_wdata_o;
    uint8_t  dw_w_s    = dut.dmem_wstrb_o;
    bool     dw_b      = dut.dmem_bvalid_i && dut.dmem_bready_o;

    // Clock pulse
    dut.clk_i = 1; dut.eval();
    dut.clk_i = 0; dut.eval();
    ++cyc;
    l0_inv_pulse = false;

    // BRAM 1-cycle synchronous read (bram_if_adr_o is a 32-bit byte address!)
    if (bram_en) {
      uint64_t a = uint64_t(bram_adr) & ~7ULL;
      bram_q = read_mem64(a);
    }

    // Update IMEM FSM
    if (im_r) {
      if (im_beat == im_len) im_busy = false;
      else im_beat++;
    } else if (im_busy && im_wait > 0) {
      im_wait--;
    }
    if (im_ar) {
      im_busy = true;
      im_addr = im_ar_a & ~7ULL;
      im_len  = im_ar_l;
      im_beat = 0;
      im_wait = imem_lag;
      imem_ar_cnt++;
      if ((im_addr >= SRAM_BASE && im_addr < (SRAM_BASE + SRAM_SIZE)) ||
          (im_addr >= XIP_BASE  && im_addr < (XIP_BASE  + XIP_SIZE))  ||
          (im_addr >= PSRAM_BASE && im_addr < (PSRAM_BASE + PSRAM_SIZE)) ||
          (im_addr >= BRAM_BASE && im_addr < (BRAM_BASE + BRAM_SIZE))) {
        im_resp = 0;
      } else {
        im_resp = 2; // SLVERR on unmapped instruction PA
      }
    }

    // Update DMEM Read FSM
    if (dr_r) {
      if (dr_beat == dr_len) dr_busy = false;
      else dr_beat++;
    } else if (dr_busy && dr_wait > 0) {
      dr_wait--;
    }
    if (dr_ar) {
      dr_busy    = true;
      dr_addr    = dr_ar_a & ~7ULL;
      dr_len     = dr_ar_l;
      dr_beat    = 0;
      dr_wait    = 0;
      dr_resp    = 0;
      dr_is_mmio = false;
      dr_do_f256 = false;

      if (dr_addr >= MMIO_BASE && dr_addr < (MMIO_BASE + 0x10000ULL)) {
        dr_is_mmio = true;
        dr_len     = 0;
        switch (dr_addr) {
          case REG_CYC:         dr_mmio_val = cyc; break;
          case REG_DMEM_AR_CNT: dr_mmio_val = dmem_ar_cnt; break;
          case REG_ARLEN3_CNT:  dr_mmio_val = dmem_arlen3_cnt; break;
          case REG_DMEM_AW_CNT: dr_mmio_val = dmem_aw_cnt; break;
          case REG_L0_HITS:     dr_mmio_val = dut.l0_pmu_hits_o; break;
          case REG_L0_MISSES:   dr_mmio_val = dut.l0_pmu_misses_o; break;
          case REG_L1D_HITS:    dr_mmio_val = dut.l1d_pmu_hits_o; break;
          case REG_L1D_MISSES:  dr_mmio_val = dut.l1d_pmu_misses_o; break;
          case REG_MMU_HITS:    dr_mmio_val = dut.mmu_pmu_hits_o; break;
          case REG_MMU_MISSES:  dr_mmio_val = dut.mmu_pmu_misses_o; break;
          case REG_MMU_WALKS:   dr_mmio_val = dut.mmu_pmu_walks_o; break;
          case REG_MMU_FAULTS:  dr_mmio_val = dut.mmu_pmu_faults_o; break;
          case REG_WATCH_HITS:  dr_mmio_val = watch_ar_hits; break;
          case REG_WATCH_ORD:   dr_mmio_val = watch_ord_ok ? 1ULL : 0ULL; break;
          case REG_IMEM_PROTO:  dr_mmio_val = imem_proto_ok ? 1ULL : 0ULL; break;
          case REG_IMEM_AR_CNT: dr_mmio_val = imem_ar_cnt; break;
          default:              dr_mmio_val = 0ULL; break;
        }
      } else {
        dmem_ar_cnt++;
        if (dr_ar_l == 3) dmem_arlen3_cnt++;
        if (watch_addr != 0ULL && ((dr_addr & ~7ULL) == (watch_addr & ~7ULL))) {
          watch_ar_hits++;
          if (dw_b_pend && ((dw_addr & ~7ULL) == (watch_addr & ~7ULL))) {
            watch_ord_ok = false; // Read arrived BEFORE watched write finished B!
          }
          if (watch_last_wr_b != 0ULL && cyc <= watch_last_wr_b) {
            watch_ord_ok = false;
          }
        }
        if (dr_addr >= SRAM_BASE && dr_addr < (SRAM_BASE + SRAM_SIZE)) {
          // Main SRAM returns 1-cycle 256b fill256 on single-beat AR!
          dr_do_f256 = (dr_len == 0);
        } else if (dr_addr >= XIP_BASE && dr_addr < (XIP_BASE + XIP_SIZE)) {
          // XIP Flash: NO fill256, 4-beat ARLEN=3 stream!
          dr_do_f256 = false;
        } else if (dr_addr >= PSRAM_BASE && dr_addr < (PSRAM_BASE + PSRAM_SIZE)) {
          // QSPI PSRAM: NO fill256, 4-beat ARLEN=3 stream!
          dr_do_f256 = false;
        } else if (dr_addr >= BRAM_BASE && dr_addr < (BRAM_BASE + BRAM_SIZE)) {
          dr_do_f256 = false;
        } else {
          dr_resp = 2; // SLVERR on unmapped PA
        }
      }
    }

    // Update DMEM Write FSM
    if (dw_b) {
      // Commit watched write right as B response fires when STB lag is active
      if (dw_do_commit) {
        write_mem64(dw_addr, dw_data, dw_strb);
        if (watch_addr != 0ULL && ((dw_addr & ~7ULL) == (watch_addr & ~7ULL))) {
          watch_last_wr_b = cyc;
        }
        dw_do_commit = false;
      }
      dw_b_pend = false;
    } else if (dw_b_pend && dw_b_wait > 0) {
      dw_b_wait--;
    }

    if (dw_aw) { dw_aw_got = true; dw_addr = dw_aw_a & ~7ULL; }
    if (dw_w)  { dw_w_got  = true; dw_data = dw_w_d; dw_strb = dw_w_s; }
    if (dw_aw_got && dw_w_got) {
      dw_aw_got    = false;
      dw_w_got     = false;
      dw_b_pend    = true;
      dw_b_resp    = 0;
      dw_b_wait    = 0;
      dw_do_commit = false;

      if (dw_addr >= MMIO_BASE && dw_addr < (MMIO_BASE + 0x10000ULL)) {
        switch (dw_addr) {
          case REG_DONE:        done = true; done_code = dw_data; break;
          case REG_PUSH:        pushed.push_back(dw_data); break;
          case REG_DMEM_AR_CNT: dmem_ar_cnt = 0; break;
          case REG_ARLEN3_CNT:  dmem_arlen3_cnt = 0; break;
          case REG_DMEM_AW_CNT: dmem_aw_cnt = 0; break;
          case REG_STB_LAG:     stb_lag = int(dw_data & 0x3FU); break;
          case REG_WATCH_ADDR:  watch_addr = dw_data; watch_ar_hits = 0; watch_last_wr_b = 0; watch_ord_ok = true; break;
          case REG_WATCH_HITS:  watch_ar_hits = 0; break;
          case REG_L0_INV:      l0_inv_pulse = true; break;
          case REG_IMEM_LAG:    imem_lag = int(dw_data & 0x3FU); break;
          case REG_IMEM_AR_CNT: imem_ar_cnt = 0; break;
          default: break;
        }
      } else {
        dmem_aw_cnt++;
        if ((dw_addr >= SRAM_BASE && dw_addr < (SRAM_BASE + SRAM_SIZE)) ||
            (dw_addr >= PSRAM_BASE && dw_addr < (PSRAM_BASE + PSRAM_SIZE))) {
          if (stb_lag > 0) {
            dw_b_wait    = stb_lag;
            dw_do_commit = true; // Delay memory visibility until B completes!
          } else {
            write_mem64(dw_addr, dw_data, dw_strb);
            if (watch_addr != 0ULL && ((dw_addr & ~7ULL) == (watch_addr & ~7ULL))) {
              watch_last_wr_b = cyc;
            }
          }
        } else {
          dw_b_resp = 2; // SLVERR for XIP/BootROM/unmapped
        }
      }
    }
  }

  bool run_until_done(uint64_t max_cycles = 200000ULL) {
    reset_pulse(12);
    while (!done && cyc < max_cycles) tick();
    if (!done) {
      std::printf("  [DBG] TIMEOUT at cyc=%llu arch_pc=0x%016llx pushed=%zu\n",
                  (unsigned long long)cyc, (unsigned long long)dut.arch_pc_o, pushed.size());
      for (size_t i = 0; i < pushed.size(); ++i) {
        std::printf("    pushed[%zu]=0x%016llx\n", i, (unsigned long long)pushed[i]);
      }
    }
    return done;
  }
};

// ============================================================================
// Sv39 Page Table Builder inside Main SRAM (0x4010_0000 .. 0x401F_FFFF)
// ============================================================================
struct Sv39Builder {
  V55Harness& h;
  uint64_t next_pt;

  explicit Sv39Builder(V55Harness& harness, uint64_t pool_base = 0x40100000ULL)
      : h(harness), next_pt(pool_base) {}

  uint64_t alloc_pt() {
    uint64_t p = next_pt;
    next_pt += 4096ULL;
    for (uint64_t off = 0; off < 4096ULL; off += 8ULL) h.write_mem64(p + off, 0ULL);
    return p;
  }

  uint64_t get_or_alloc_next(uint64_t table_pa, uint64_t idx) {
    uint64_t pte_pa = table_pa + idx * 8ULL;
    uint64_t pte = h.read_mem64(pte_pa);
    if ((pte & PTE_V) == 0ULL) {
      uint64_t child = alloc_pt();
      h.write_mem64(pte_pa, make_pte(child, PTE_V));
      return child;
    }
    return ((pte >> 10) & ((1ULL << 44) - 1ULL)) << 12;
  }

  uint64_t map_4k(uint64_t root_pa, uint64_t va, uint64_t pa, uint64_t flags, uint64_t pbmt = 0) {
    uint64_t vpn2 = (va >> 30) & 0x1FFULL;
    uint64_t vpn1 = (va >> 21) & 0x1FFULL;
    uint64_t vpn0 = (va >> 12) & 0x1FFULL;
    uint64_t l1   = get_or_alloc_next(root_pa, vpn2);
    uint64_t l0   = get_or_alloc_next(l1, vpn1);
    uint64_t pte_pa = l0 + vpn0 * 8ULL;
    h.write_mem64(pte_pa, make_pte(pa, flags, pbmt));
    return pte_pa;
  }

  uint64_t map_2m(uint64_t root_pa, uint64_t va, uint64_t pa, uint64_t flags, uint64_t pbmt = 0) {
    uint64_t vpn2 = (va >> 30) & 0x1FFULL;
    uint64_t vpn1 = (va >> 21) & 0x1FFULL;
    uint64_t l1   = get_or_alloc_next(root_pa, vpn2);
    uint64_t pte_pa = l1 + vpn1 * 8ULL;
    h.write_mem64(pte_pa, make_pte(pa, flags, pbmt));
    return pte_pa;
  }
};

// Global Pass/Fail Counters
static int g_pass = 0;
static int g_fail = 0;

static void check(bool cond, const char* msg) {
  if (cond) {
    g_pass++;
    std::printf("  [PASS] %s\n", msg);
  } else {
    g_fail++;
    std::printf("  [FAIL] %s\n", msg);
  }
}

// ============================================================================
// SUITE 1: Bare-Mode Zero-Jitter Latency Parity & 12 KiB L1D-Hit Test
// ============================================================================
static int run_bare_latency(bool is_bypass_build) {
  std::printf("\n=== [Suite 1] Bare-Mode Zero-Jitter Latency Parity (%s) ===\n",
              is_bypass_build ? "MMU_EN=0,L1D=0" : "MMU_EN=1,L1D=1");
  V55Harness h;
  // Populate 16 KiB test array in Main SRAM at 0x4004_0000
  for (uint64_t i = 0; i < 2048; ++i) {
    h.write_mem64(0x40040000ULL + i * 8ULL, 0x100000000ULL + i);
  }

  RvAsm a(BRAM_BASE);
  // Wait for mcu_bpu's deterministic 1024-cycle POR scrubber to complete before timing!
  a.li64(T1, 1100ULL);
  a.label("wait_por");
  a.csrr(T0, CSR_MCYCLE);
  a.blt(T0, T1, "wait_por");

  // Warm up Tile-L0 with 32 consecutive qwords (256 B) at 0x4004_0000
  a.li64(S0, 0x40040000ULL);
  a.li64(S1, REG_CYC);
  a.addi(T0, X0, 32);
  a.mv(T1, S0);
  a.mv(A0, X0);
  a.label("warm_l0");
  a.ld(T2, T1, 0);
  a.add(A0, A0, T2);
  a.addi(T1, T1, 8);
  a.addi(T0, T0, -1);
  a.bne(T0, X0, "warm_l0");

  // 1A: Timed hot Tile-L0 loop (4x unrolled, 32 iterations = 128 hot L0 loads!)
  //     Uses 0-cycle internal CSR mcycle so timing measures pure core/Tile-L0 latency!
  a.fence();
  a.csrr(S2, CSR_MCYCLE); // start cyc
  a.addi(T0, X0, 32);
  a.mv(A1, X0);
  a.label("hot_l0");
  a.ld(T2, S0, 0);
  a.ld(T3, S0, 8);
  a.ld(T4, S0, 16);
  a.ld(T5, S0, 24);
  a.add(A1, A1, T2);
  a.add(A1, A1, T3);
  a.add(A1, A1, T4);
  a.add(A1, A1, T5);
  a.addi(T0, T0, -1);
  a.bne(T0, X0, "hot_l0");
  a.csrr(S3, CSR_MCYCLE); // end cyc
  a.sub(S3, S3, S2);
  a.push_reg(S3, T6); // [0] hot Tile-L0 loop cycles
  a.push_reg(A1, T6); // [1] hot Tile-L0 checksum

  // 1B: Timed pure BootROM ALU + branch loop (100 iterations)
  a.fence();
  a.csrr(S2, CSR_MCYCLE);
  a.addi(T0, X0, 100);
  a.addi(A2, X0, 1);
  a.label("alu_loop");
  a.add(A2, A2, T0);
  a.xor_(A2, A2, T0);
  a.addi(T0, T0, -1);
  a.bne(T0, X0, "alu_loop");
  a.csrr(S3, CSR_MCYCLE);
  a.sub(S3, S3, S2);
  a.push_reg(S3, T6); // [2] BootROM ALU loop cycles
  a.push_reg(A2, T6); // [3] ALU checksum

  // 1C: 12 KiB working-set stride (overflows 8 KiB Tile-L0, fits 100% in 16 KiB L1D!)
  // Pass 1 fills L1D (384 lines = 12 KiB); Pass 2 re-reads all 384 lines -> L1D HITs!
  a.li64(T0, 384);
  a.mv(T1, S0);
  a.mv(A3, X0);
  a.label("l1d_fill");
  a.ld(T2, T1, 0);
  a.add(A3, A3, T2);
  a.addi(T1, T1, 32);
  a.addi(T0, T0, -1);
  a.bne(T0, X0, "l1d_fill");

  // Reset external DMEM AR counter before Pass 2
  a.li64(T6, REG_DMEM_AR_CNT);
  a.sd(X0, T6, 0);
  a.li64(T0, 384);
  a.mv(T1, S0);
  a.mv(A4, X0);
  a.label("l1d_hit_pass");
  a.ld(T2, T1, 0);
  a.add(A4, A4, T2);
  a.addi(T1, T1, 32);
  a.addi(T0, T0, -1);
  a.bne(T0, X0, "l1d_hit_pass");

  a.li64(T6, REG_DMEM_AR_CNT);
  a.ld(S4, T6, 0);
  a.push_reg(S4, T6); // [4] Pass-2 external DMEM AR count (0 if L1D=1!)
  a.push_reg(A3, T6); // [5] Pass-1 checksum
  a.push_reg(A4, T6); // [6] Pass-2 checksum

  a.finish(0xCAFE0001ULL, T5, T6);
  a.resolve();
  h.load_asm(a);

  bool ok = h.run_until_done(100000ULL);
  check(ok && h.done_code == 0xCAFE0001ULL && h.pushed.size() == 7,
        "Bare-mode latency kernel completed cleanly");
  if (h.pushed.size() == 7) {
    uint64_t exp_l0_sum = 32ULL * (4ULL * 0x100000000ULL + 0 + 1 + 2 + 3);
    std::printf("  BARE_HOT_L0_CYC=%llu BARE_ALU_CYC=%llu L1D_PASS2_EXT_AR=%llu L0_HITS=%llu L1D_HITS=%llu MMU_WALKS=%llu MMU_FAULTS=%llu\n",
                (unsigned long long)h.pushed[0],
                (unsigned long long)h.pushed[2],
                (unsigned long long)h.pushed[4],
                (unsigned long long)h.dut.l0_pmu_hits_o,
                (unsigned long long)h.dut.l1d_pmu_hits_o,
                (unsigned long long)h.dut.mmu_pmu_walks_o,
                (unsigned long long)h.dut.mmu_pmu_faults_o);
    check(h.pushed[1] == exp_l0_sum, "Hot Tile-L0 128-load checksum exact");
    check(h.pushed[5] == h.pushed[6], "12 KiB working-set Pass-1 == Pass-2 checksum exact");
    check(h.dut.mmu_pmu_walks_o == 0 && h.dut.mmu_pmu_faults_o == 0,
          "Bare M-mode incurs ZERO MMU walks and ZERO MMU faults");
    if (!is_bypass_build) {
      check(h.pushed[4] == 0 && h.dut.l1d_pmu_hits_o >= 384,
            "12 KiB working-set overflows 8 KiB Tile-L0 and hits 100% in 16 KiB L1D (0 external AR)");
    } else {
      check(h.dut.l1d_pmu_hits_o == 0 && h.dut.l1d_pmu_misses_o == 0,
            "L1D_CACHE_EN=0 bypass has 0 L1D PMU activity");
    }
  }
  return g_fail;
}

// ============================================================================
// Helper: Emit shared M-mode Trap Handler at a fixed BootROM PC
//
// Contract for M-mode trap handler at TRAP_M_PC:
//   Stores {mcause, mepc, mtval, mstatus} into SRAM scratch `TRAP_LOG_PA`
//   (0x400F_0000: +0=mcause, +8=mepc, +16=mtval, +24=mstatus, +32=cnt)
//   Then jumps to `s11` (resume PC in M-mode, with a0=mcause, a1=mtval, a2=mepc)!
// ============================================================================
static constexpr uint64_t TRAP_LOG_PA   = 0x400F0000ULL;
static constexpr uint64_t STRAP_LOG_PA  = 0x400F0100ULL;

static void emit_m_trap_handler(RvAsm& a, const std::string& lbl) {
  // Pure register trap handler (ZERO SRAM accesses so L0/L1D deltas measure ONLY target ops!)
  a.label(lbl);
  a.csrr(A0, CSR_MCAUSE);
  a.csrr(A2, CSR_MEPC);
  a.csrr(A1, CSR_MTVAL);
  a.jr(S11);
}

// ============================================================================
// SUITE 2A (T2.1 + T2.3 + T2.4):
//   Sv39 4 KiB & 2 MiB Superpages, M/S/U, SRET/MRET, ECALL(8/9/11), medeleg,
//   TSR/TVM/TW, SUM/MXR/MPRV, Svade A/D, W^X, Non-Canonical VA, PBMTE=0 Fault
// ============================================================================
static void test_t21_t23_t24_sv39_priv_svade() {
  std::printf("\n=== [T2.1 / T2.3 / T2.4] Sv39 4K+2M, M/S/U, medeleg, SUM/MXR/MPRV, Svade, W^X ===\n");
  V55Harness h;
  Sv39Builder pt(h, 0x40100000ULL);
  uint64_t root = pt.alloc_pt();

  // Physical backing regions in Main SRAM
  const uint64_t PA_SCODE_4K  = 0x40020000ULL;
  const uint64_t PA_SDATA_4K  = 0x40030000ULL;
  const uint64_t PA_SUPER_2M  = 0x40200000ULL; // 2 MiB aligned!
  const uint64_t PA_UCODE_4K  = 0x40040000ULL;
  const uint64_t PA_UDATA_4K  = 0x40050000ULL;
  const uint64_t PA_XONLY_4K  = 0x40060000ULL;
  const uint64_t PA_AD_A0_4K  = 0x40070000ULL;
  const uint64_t PA_AD_D0_4K  = 0x40080000ULL;
  const uint64_t PA_RO_4K     = 0x40090000ULL;
  const uint64_t PA_STVEC_4K  = 0x400A0000ULL;
  const uint64_t PA_PBMT_4K   = 0x400B0000ULL;

  // Virtual Addresses (distinct VA != PA!)
  const uint64_t VA_SCODE_4K  = 0x0000000010000000ULL;
  const uint64_t VA_SDATA_4K  = 0x0000000020000000ULL;
  const uint64_t VA_SUPER_2M  = 0x0000000080000000ULL; // 2 MiB superpage (Note: VA matches BootROM addr, proves Sv39 translates VA -> 0x4020_0000 PA!)
  const uint64_t VA_UCODE_4K  = 0x0000000030000000ULL;
  const uint64_t VA_UDATA_4K  = 0x0000000030010000ULL;
  const uint64_t VA_XONLY_4K  = 0x0000000040000000ULL;
  const uint64_t VA_AD_A0_4K  = 0x0000000050000000ULL;
  const uint64_t VA_AD_D0_4K  = 0x0000000050010000ULL;
  const uint64_t VA_RO_4K     = 0x0000000050020000ULL;
  const uint64_t VA_STVEC_4K  = 0x0000000010010000ULL;
  const uint64_t VA_RSVD_WR   = 0x0000000050030000ULL;
  const uint64_t VA_PBMT_BAD  = 0x0000000050040000ULL;
  const uint64_t VA_NONCANON  = 0x0000008000000000ULL; // bit 39 != bit 38!

  // Map pages in Sv39
  pt.map_4k(root, VA_SCODE_4K,  PA_SCODE_4K, PTE_V|PTE_R|PTE_X|PTE_A);
  pt.map_4k(root, VA_STVEC_4K,  PA_STVEC_4K, PTE_V|PTE_R|PTE_X|PTE_A);
  pt.map_4k(root, VA_SDATA_4K,  PA_SDATA_4K, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D);
  pt.map_2m(root, VA_SUPER_2M,  PA_SUPER_2M, PTE_V|PTE_R|PTE_W|PTE_X|PTE_A|PTE_D);
  pt.map_4k(root, VA_UCODE_4K,  PA_UCODE_4K, PTE_V|PTE_R|PTE_X|PTE_U|PTE_A);
  pt.map_4k(root, VA_UDATA_4K,  PA_UDATA_4K, PTE_V|PTE_R|PTE_W|PTE_U|PTE_A|PTE_D);
  pt.map_4k(root, VA_XONLY_4K,  PA_XONLY_4K, PTE_V|PTE_X|PTE_A); // R=0, W=0, X=1!
  pt.map_4k(root, VA_AD_A0_4K,  PA_AD_A0_4K, PTE_V|PTE_R|PTE_W|PTE_X); // A=0, D=0!
  pt.map_4k(root, VA_AD_D0_4K,  PA_AD_D0_4K, PTE_V|PTE_R|PTE_W|PTE_A); // A=1, D=0!
  pt.map_4k(root, VA_RO_4K,     PA_RO_4K,    PTE_V|PTE_R|PTE_A|PTE_D); // R=1, W=0, X=0!
  pt.map_4k(root, VA_RSVD_WR,   PA_RO_4K,    PTE_V|PTE_W|PTE_A|PTE_D); // Reserved R=0, W=1!
  pt.map_4k(root, VA_PBMT_BAD,  PA_PBMT_4K,  PTE_V|PTE_R|PTE_A, 1 /*NC*/); // PBMT=1 with PBMTE=0!

  // Seed initial data in SRAM PAs
  h.write_mem64(PA_SDATA_4K + 0,        0x1111222233334444ULL);
  h.write_mem64(PA_SUPER_2M + 0x105000, 0x5555666677778888ULL);
  h.write_mem64(PA_UDATA_4K + 0,        0x9999AAAABBBBCCCCULL);
  h.write_mem64(PA_XONLY_4K + 0,        0xDDDDEEEEFFFF1234ULL);
  h.write_mem64(PA_AD_A0_4K + 0,        0x0000001300000013ULL);
  h.write_mem64(PA_AD_D0_4K + 0,        0xFACEFEEDCAFE0000ULL);
  h.write_mem64(PA_RO_4K    + 0,        0x7777666655554444ULL);
  h.write_mem64(PA_PBMT_4K  + 0,        0x2222333344445555ULL);

  // Build S-mode code at VA_SCODE_4K (backed by PA_SCODE_4K)
  // Expects A7 = test_id:
  //   0: 4K load/store + call into 2M superpage code at VA_SUPER_2M+0x100000 + S-mode ECALL (cause=9)
  //   1: SRET to U-mode at VA_UCODE_4K (tests U-mode exec + U-ECALL delegated to stvec -> S-ECALL!)
  //   2: Load VA_UDATA_4K (tests SUM=0 fault vs SUM=1 ok)
  //   3: Load VA_XONLY_4K (tests MXR=0 fault vs MXR=1 ok)
  //   4: Load VA_AD_A0_4K (Svade A=0 load fault=13)
  //   5: Load then Store VA_AD_D0_4K (load ok -> A5, store faults=15)
  //   6: Store VA_RO_4K (W^X RO store fault=15)
  //   7: Jump to VA_RO_4K (W^X non-X fetch fault=12)
  //   8: Jump to VA_AD_A0_4K (Svade A=0 fetch fault=12)
  //   9: Load VA_NONCANON (non-canonical VA load fault=13)
  //  10: Load VA_RSVD_WR (reserved W=1,R=0 PTE fault=13)
  //  11: Load VA_PBMT_BAD (PBMT=1 with menvcfg.PBMTE=0 fault=13)
  //  12: SRET (tests TSR=1 trap=2)
  //  13: CSRR satp (tests TVM=1 trap=2)
  //  14: SFENCE.VMA (tests TVM=1 trap=2)
  //  15: WFI (tests TW=1 trap=2)
  //  16: MRET in S-mode (tests illegal=2)
  RvAsm sc(PA_SCODE_4K);
  sc.addi(T0, X0, 0); sc.beq(A7, T0, "st_0");
  sc.addi(T0, X0, 1); sc.beq(A7, T0, "st_1");
  sc.addi(T0, X0, 2); sc.beq(A7, T0, "st_2");
  sc.addi(T0, X0, 3); sc.beq(A7, T0, "st_3");
  sc.addi(T0, X0, 4); sc.beq(A7, T0, "st_4");
  sc.addi(T0, X0, 5); sc.beq(A7, T0, "st_5");
  sc.addi(T0, X0, 6); sc.beq(A7, T0, "st_6");
  sc.addi(T0, X0, 7); sc.beq(A7, T0, "st_7");
  sc.addi(T0, X0, 8); sc.beq(A7, T0, "st_8");
  sc.addi(T0, X0, 9); sc.beq(A7, T0, "st_9");
  sc.addi(T0, X0, 10); sc.beq(A7, T0, "st_10");
  sc.addi(T0, X0, 11); sc.beq(A7, T0, "st_11");
  sc.addi(T0, X0, 12); sc.beq(A7, T0, "st_12");
  sc.addi(T0, X0, 13); sc.beq(A7, T0, "st_13");
  sc.addi(T0, X0, 14); sc.beq(A7, T0, "st_14");
  sc.addi(T0, X0, 15); sc.beq(A7, T0, "st_15");
  sc.addi(T0, X0, 16); sc.beq(A7, T0, "st_16");
  sc.ecall();

  sc.label("st_0");
  sc.li64(T1, VA_SDATA_4K);
  sc.ld(A3, T1, 0);           // 0x1111222233334444
  sc.addi(T2, A3, 0x55);
  sc.sd(T2, T1, 8);           // store to 4K page
  sc.li64(T3, VA_SUPER_2M + 0x100000ULL);
  sc.jalr(RA, T3, 0);         // execute code inside 2 MiB superpage!
  sc.ecall();                 // S-mode ECALL (cause 9)

  sc.label("st_1");
  // Set stvec = VA_STVEC_4K, sepc = VA_UCODE_4K, sstatus.SPP = 0 (U-mode), SRET!
  sc.li64(T0, VA_STVEC_4K);
  sc.csrw(CSR_STVEC, T0);
  sc.li64(T0, VA_UCODE_4K);
  sc.csrw(CSR_SEPC, T0);
  sc.li64(T0, 1ULL << 8);     // SPP bit
  sc.csrc(CSR_SSTATUS, T0);
  sc.sret();

  sc.label("st_2");
  sc.li64(T1, VA_UDATA_4K);
  sc.li64(A5, 0xBAD00002ULL); // canary
  sc.ld(A5, T1, 0);
  sc.ecall();

  sc.label("st_3");
  sc.li64(T1, VA_XONLY_4K);
  sc.li64(A5, 0xBAD00003ULL);
  sc.ld(A5, T1, 0);
  sc.ecall();

  sc.label("st_4");
  sc.li64(T1, VA_AD_A0_4K);
  sc.li64(A5, 0xBAD00004ULL);
  sc.ld(A5, T1, 0);
  sc.ecall();

  sc.label("st_5");
  sc.li64(T1, VA_AD_D0_4K);
  sc.ld(A5, T1, 0);           // MUST succeed (A=1)
  sc.li64(T2, 0x123456789ABCDEF0ULL);
  sc.sd(T2, T1, 0);           // MUST trap store page fault=15 (D=0)!
  sc.ecall();

  sc.label("st_6");
  sc.li64(T1, VA_RO_4K);
  sc.li64(T2, 0xDEAD0000DEAD0000ULL);
  sc.sd(T2, T1, 0);           // MUST trap 15
  sc.ecall();

  sc.label("st_7");
  sc.li64(T1, VA_RO_4K);
  sc.jr(T1);                  // MUST trap fetch page fault=12

  sc.label("st_8");
  sc.li64(T1, VA_AD_A0_4K);
  sc.jr(T1);                  // MUST trap fetch page fault=12 (A=0)

  sc.label("st_9");
  sc.li64(T1, VA_NONCANON);
  sc.li64(A5, 0xBAD00009ULL);
  sc.ld(A5, T1, 0);           // MUST trap load page fault=13
  sc.ecall();

  sc.label("st_10");
  sc.li64(T1, VA_RSVD_WR);
  sc.li64(A5, 0xBAD0000AULL);
  sc.ld(A5, T1, 0);           // MUST trap 13 (reserved W=1,R=0)
  sc.ecall();

  sc.label("st_11");
  sc.li64(T1, VA_PBMT_BAD);
  sc.li64(A5, 0xBAD0000BULL);
  sc.ld(A5, T1, 0);           // MUST trap 13 (PBMTE=0, PBMT=1)
  sc.ecall();

  sc.label("st_12");
  sc.sret();                  // TSR=1 -> trap 2

  sc.label("st_13");
  sc.csrr(A5, CSR_SATP);      // TVM=1 -> trap 2
  sc.ecall();

  sc.label("st_14");
  sc.sfence_vma(X0, X0);      // TVM=1 -> trap 2
  sc.ecall();

  sc.label("st_15");
  sc.wfi();                   // TW=1 -> trap 2
  sc.ecall();

  sc.label("st_16");
  sc.mret();                  // MRET in S-mode -> trap 2
  sc.resolve();
  h.load_asm(sc);

  // Build 2 MiB Superpage code at PA_SUPER_2M + 0x100000 (mapped at VA_SUPER_2M + 0x100000)
  RvAsm spc(PA_SUPER_2M + 0x100000ULL);
  spc.li64(T0, VA_SUPER_2M + 0x105000ULL);
  spc.ld(A4, T0, 0);          // 0x5555666677778888
  spc.addi(T1, A4, 0x77);
  spc.sd(T1, T0, 8);          // store into 2 MiB superpage at +0x105008
  spc.jr(RA);
  spc.resolve();
  h.load_asm(spc);

  // Build U-mode code at PA_UCODE_4K (mapped at VA_UCODE_4K)
  RvAsm uc(PA_UCODE_4K);
  uc.li64(T0, VA_UDATA_4K);
  uc.ld(A3, T0, 0);           // 0x9999AAAABBBBCCCC
  uc.addi(T1, A3, 0x11);
  uc.sd(T1, T0, 8);
  uc.ecall();                 // U-mode ECALL (cause 8) -> delegated to stvec!
  uc.resolve();
  h.load_asm(uc);

  // Build S-mode trap handler at PA_STVEC_4K (mapped at VA_STVEC_4K)
  RvAsm stv(PA_STVEC_4K);
  stv.csrr(A4, CSR_SCAUSE);   // should be 8
  stv.csrr(A5, CSR_SEPC);     // should be VA_UCODE_4K + 4*N
  stv.csrr(A6, CSR_SSTATUS);  // SPP bit 8 should be 0 (came from U)
  stv.ecall();                // S-mode ECALL (cause 9) -> traps up to M-mode!
  stv.resolve();
  h.load_asm(stv);

  // Build M-mode driver at BootROM (0x8000_0000)
  RvAsm m(BRAM_BASE);
  m.j("m_start");
  emit_m_trap_handler(m, "m_trap");

  m.label("m_start");
  // Set mtvec = m_trap
  m.li64(T0, BRAM_BASE + 4ULL); // exact PC of m_trap right after j m_start
  m.csrw(CSR_MTVEC, T0);
  // Configure catch-all PMP entry 7 = R+W+X NAPOT all memory so S/U can access under Sv39
  m.li64(T0, 0x003FFFFFFFFFFFFFULL);
  m.csrw(CSR_PMPADDR0 + 7, T0);
  m.li64(T0, 0x1FULL << 56); // entry 7: A=NAPOT(3), X=1, W=1, R=1 -> 0x1F
  m.csrw(CSR_PMPCFG0, T0);
  // Program satp = Sv39(ASID=1, root)
  m.li64(T0, make_satp(1, root));
  m.csrw(CSR_SATP, T0);
  m.sfence_vma(X0, X0);
  // Delegate U-mode ECALL (bit 8) to S-mode
  m.li64(T0, 1ULL << 8);
  m.csrw(CSR_MEDELEG, T0);

  // Helper lambda: enter S-mode with given mstatus_extra & test_id, return to resume_lbl
  auto run_s_case = [&](int tid, uint64_t mstatus_extra, const std::string& resume_lbl) {
    m.li64(A7, uint64_t(tid));
    m.li64(T0, VA_SCODE_4K);
    m.csrw(CSR_MEPC, T0);
    // mstatus: MPP=S(1<<11), FS=1<<13, VS=1<<9, plus mstatus_extra
    m.li64(T0, (1ULL << 11) | (1ULL << 13) | (1ULL << 9) | mstatus_extra);
    m.csrw(CSR_MSTATUS, T0);
    // Load resume PC into S11 using jal/auipc? Easy: use a tiny call pattern or li64!
    // We know resume label address? Use jal S11, next? Wait: emit_m_trap_handler jumps to S11!
    // We can set S11 via `jal S11, resume_lbl`? No, jal jumps! Instead place `jal S11, skip; j resume_lbl; skip:`!
    // Wait: even cleaner: `jal S11, .+8; j resume_lbl` -> S11 points to `j resume_lbl`!!
    m.emit((0x00800000U >> 12) | 0); // placeholder replaced below
    m.code.pop_back();
    std::string skip_lbl = "skip_" + resume_lbl;
    m.jal(S11, skip_lbl);
    m.j(resume_lbl);
    m.label(skip_lbl);
    // S11 now holds the PC of `j resume_lbl`!
    m.mret();
    m.label(resume_lbl);
  };

  // Case 0: Sv39 4K + 2M superpage + S-mode ECALL
  run_s_case(0, 0, "r_c0");
  m.push_reg(A0, T6); // [0] mcause == 9
  m.push_reg(A3, T6); // [1] 4K loaded data
  m.push_reg(A4, T6); // [2] 2M loaded data

  // Case 1: SRET -> U-mode -> U-ECALL (delegated to stvec) -> S-ECALL
  run_s_case(1, 0, "r_c1");
  m.push_reg(A0, T6); // [3] mcause == 9
  m.push_reg(A3, T6); // [4] U-mode loaded data
  m.push_reg(A4, T6); // [5] scause == 8
  m.push_reg(A6, T6); // [6] sstatus (SPP bit 8 == 0)

  // Case 2a: SUM=0 -> S-mode load of U=1 page traps 13, A5 stays canary
  run_s_case(2, 0, "r_c2a");
  m.push_reg(A0, T6); // [7] mcause == 13
  m.push_reg(A1, T6); // [8] mtval == VA_UDATA_4K
  m.push_reg(A5, T6); // [9] A5 == 0xBAD00002 (zero transient data!)

  // Case 2b: SUM=1 (bit 18) -> S-mode load of U=1 page succeeds!
  run_s_case(2, 1ULL << 18, "r_c2b");
  m.push_reg(A0, T6); // [10] mcause == 9
  m.push_reg(A5, T6); // [11] A5 == 0x9999AAAABBBBCCCC

  // Case 3a: MXR=0 -> S-mode load of X-only page traps 13
  run_s_case(3, 0, "r_c3a");
  m.push_reg(A0, T6); // [12] mcause == 13
  m.push_reg(A5, T6); // [13] canary 0xBAD00003

  // Case 3b: MXR=1 (bit 19) -> S-mode load of X-only page succeeds!
  run_s_case(3, 1ULL << 19, "r_c3b");
  m.push_reg(A0, T6); // [14] mcause == 9
  m.push_reg(A5, T6); // [15] 0xDDDDEEEEFFFF1234

  // Case 4: Svade A=0 load fault=13
  run_s_case(4, 0, "r_c4");
  m.push_reg(A0, T6); // [16] mcause == 13
  m.push_reg(A1, T6); // [17] mtval == VA_AD_A0_4K
  m.push_reg(A5, T6); // [18] canary 0xBAD00004

  // Case 5: Svade D=0 (load succeeds, store faults=15)
  run_s_case(5, 0, "r_c5");
  m.push_reg(A0, T6); // [19] mcause == 15
  m.push_reg(A1, T6); // [20] mtval == VA_AD_D0_4K
  m.push_reg(A5, T6); // [21] 0xFACEFEEDCAFE0000

  // Case 6: W^X RO store fault=15
  run_s_case(6, 0, "r_c6");
  m.push_reg(A0, T6); // [22] mcause == 15

  // Case 7: W^X non-X fetch fault=12
  run_s_case(7, 0, "r_c7");
  m.push_reg(A0, T6); // [23] mcause == 12
  m.push_reg(A1, T6); // [24] mtval == VA_RO_4K

  // Case 8: Svade A=0 fetch fault=12
  run_s_case(8, 0, "r_c8");
  m.push_reg(A0, T6); // [25] mcause == 12
  m.push_reg(A1, T6); // [26] mtval == VA_AD_A0_4K

  // Case 9: Non-canonical VA load fault=13
  run_s_case(9, 0, "r_c9");
  m.push_reg(A0, T6); // [27] mcause == 13
  m.push_reg(A1, T6); // [28] mtval == VA_NONCANON

  // Case 10: Reserved W=1,R=0 PTE fault=13
  run_s_case(10, 0, "r_c10");
  m.push_reg(A0, T6); // [29] mcause == 13

  // Case 11: PBMTE=0 with PTE PBMT=1 fault=13
  run_s_case(11, 0, "r_c11");
  m.push_reg(A0, T6); // [30] mcause == 13

  // Case 12: TSR=1 (bit 22) traps SRET in S-mode -> mcause=2
  run_s_case(12, 1ULL << 22, "r_c12");
  m.push_reg(A0, T6); // [31] mcause == 2

  // Case 13: TVM=1 (bit 20) traps satp read in S-mode -> mcause=2
  run_s_case(13, 1ULL << 20, "r_c13");
  m.push_reg(A0, T6); // [32] mcause == 2

  // Case 14: TVM=1 (bit 20) traps SFENCE.VMA in S-mode -> mcause=2
  run_s_case(14, 1ULL << 20, "r_c14");
  m.push_reg(A0, T6); // [33] mcause == 2

  // Case 15: TW=1 (bit 21) traps WFI in S-mode -> mcause=2
  run_s_case(15, 1ULL << 21, "r_c15");
  m.push_reg(A0, T6); // [34] mcause == 2

  // Case 16: MRET in S-mode traps illegal -> mcause=2
  run_s_case(16, 0, "r_c16");
  m.push_reg(A0, T6); // [35] mcause == 2

  // Case 17: M-mode MPRV=1, MPP=S translates VA_SDATA_4K via Sv39!
  // Plus verify MRET with MPP=S clears mstatus.MPRV!
  m.li64(T0, (1ULL << 17) | (1ULL << 11) | (1ULL << 13) | (1ULL << 9)); // MPRV=1, MPP=S
  m.csrw(CSR_MSTATUS, T0);
  m.li64(T1, VA_SDATA_4K);
  m.ld(A3, T1, 0);           // MUST translate via Sv39 -> 0x1111222233334444!
  m.li64(T2, 0x0102030405060708ULL);
  m.sd(T2, T1, 16);          // MUST store via Sv39 to PA_SDATA_4K + 16!
  m.fence();
  // Clear MPRV before MMIO push!
  m.li64(T0, 1ULL << 17);
  m.csrc(CSR_MSTATUS, T0);
  m.push_reg(A3, T6);        // [36] MPRV=1 Sv39 load data

  // Verify MRET with MPP=S clears MPRV:
  // Set MPRV=1, MPP=S, mepc=VA_SCODE_4K, A7=0 -> enters S-mode (MPRV cleared) -> ECALL back to M -> read mstatus!
  run_s_case(0, 1ULL << 17, "r_c17_mprv");
  m.csrr(T0, CSR_MSTATUS);
  m.srli(T0, T0, 17);
  m.andi(T0, T0, 1);
  m.push_reg(T0, T6);        // [37] MPRV bit == 0 after MRET(MPP=S)!

  // Case 18: M-mode ECALL -> mcause == 11
  m.jal(S11, "skip_ecall_m");
  m.j("r_ecall_m");
  m.label("skip_ecall_m");
  m.ecall();
  m.label("r_ecall_m");
  m.push_reg(A0, T6);        // [38] mcause == 11

  m.finish(0x212324ULL, T5, T6);
  m.resolve();
  h.load_asm(m);

  bool ok = h.run_until_done(250000ULL);
  check(ok && h.done_code == 0x212324ULL && h.pushed.size() == 39,
        "T2.1/T2.3/T2.4 kernel ran to completion (39 telemetry values)");
  if (h.pushed.size() == 39) {
    const auto& p = h.pushed;
    check(p[0] == 9 && p[1] == 0x1111222233334444ULL && p[2] == 0x5555666677778888ULL &&
          h.read_mem64(PA_SDATA_4K + 8) == (0x1111222233334444ULL + 0x55ULL) &&
          h.read_mem64(PA_SUPER_2M + 0x105008) == (0x5555666677778888ULL + 0x77ULL),
          "T2.1A Sv39 4 KiB & 2 MiB superpage I-fetch/load/store (VA!=PA) + S-ECALL(9)");
    check(p[3] == 9 && p[4] == 0x9999AAAABBBBCCCCULL && p[5] == 8 && ((p[6] >> 8) & 1ULL) == 0ULL &&
          h.read_mem64(PA_UDATA_4K + 8) == (0x9999AAAABBBBCCCCULL + 0x11ULL),
          "T2.1B SRET -> U-mode exec/data -> U-ECALL(8) delegated via medeleg to stvec (SPP=0)");
    check(p[7] == 13 && p[8] == VA_UDATA_4K && p[9] == 0xBAD00002ULL &&
          p[10] == 9 && p[11] == 0x9999AAAABBBBCCCCULL,
          "T2.3A mstatus.SUM=0 faults U-page(13, 0 transient) & SUM=1 succeeds");
    check(p[12] == 13 && p[13] == 0xBAD00003ULL &&
          p[14] == 9 && p[15] == 0xDDDDEEEEFFFF1234ULL,
          "T2.3B mstatus.MXR=0 faults X-only page(13, 0 transient) & MXR=1 succeeds");
    check(p[16] == 13 && p[17] == VA_AD_A0_4K && p[18] == 0xBAD00004ULL &&
          p[19] == 15 && p[20] == VA_AD_D0_4K && p[21] == 0xFACEFEEDCAFE0000ULL &&
          h.read_mem64(PA_AD_D0_4K) == 0xFACEFEEDCAFE0000ULL,
          "T2.4A Svade A=0 load fault(13) & D=0 load-ok/store-fault(15, mem intact)");
    check(p[22] == 15 && h.read_mem64(PA_RO_4K) == 0x7777666655554444ULL &&
          p[23] == 12 && p[24] == VA_RO_4K &&
          p[25] == 12 && p[26] == VA_AD_A0_4K,
          "T2.4B W^X RO store(15), non-X fetch(12) & Svade A=0 fetch(12)");
    check(p[27] == 13 && p[28] == VA_NONCANON && p[29] == 13 && p[30] == 13,
          "T2.4C Non-canonical VA(13), reserved W=1/R=0 PTE(13) & PBMTE=0 PBMT!=0 fault(13)");
    check(p[31] == 2 && p[32] == 2 && p[33] == 2 && p[34] == 2 && p[35] == 2,
          "T2.1C Trap controls TSR(SRET), TVM(satp & SFENCE.VMA), TW(WFI), & S-mode MRET -> mcause=2");
    check(p[36] == 0x1111222233334444ULL &&
          h.read_mem64(PA_SDATA_4K + 16) == 0x0102030405060708ULL &&
          p[37] == 0ULL && p[38] == 11ULL,
          "T2.3C MPRV=1(MPP=S) Sv39 load/store, MRET(MPP=S) clears MPRV, & M-ECALL(11)");
  }
}

// ============================================================================
// SUITE 2B (T2.2 + T2.5):
//   ASID Isolation, G=1 Global Pages, SFENCE.VMA All 4 Forms, PTW STB-Drain
//   Coherency under STB_LAG=12, and Svpbmt NC/IO Bypassing Tile-L0 & L1D!
// ============================================================================
static void test_t22_t25_asid_sfence_svpbmt() {
  std::printf("\n=== [T2.2 / T2.5] ASID+G, SFENCE.VMA 4 Forms, PTW STB-Drain, Svpbmt NC/IO ===\n");
  V55Harness h;
  Sv39Builder pt(h, 0x40100000ULL);
  uint64_t root1 = pt.alloc_pt();
  uint64_t root2 = pt.alloc_pt();

  const uint64_t PA_CODE   = 0x40020000ULL;
  const uint64_t PA_A      = 0x40030000ULL;
  const uint64_t PA_B      = 0x40040000ULL;
  const uint64_t PA_C      = 0x40050000ULL;
  const uint64_t PA_G1     = 0x40060000ULL;
  const uint64_t PA_G2     = 0x40070000ULL;
  const uint64_t PA_NC     = 0x40080000ULL;
  const uint64_t PA_IO     = 0x40090000ULL;

  const uint64_t VA_CODE   = 0x0000000010000000ULL; // TLB set 0
  const uint64_t VA_ALIAS  = 0x0000000020001000ULL; // TLB set 1 (distinct from code & glob!)
  const uint64_t VA_GLOB   = 0x0000000020002000ULL; // TLB set 2 (distinct from code & alias!)
  const uint64_t VA_NC     = 0x0000000020003000ULL; // TLB set 3
  const uint64_t VA_IO     = 0x0000000020004000ULL; // TLB set 4

  pt.map_4k(root1, VA_CODE,  PA_CODE, PTE_V|PTE_R|PTE_X|PTE_G|PTE_A);
  pt.map_4k(root2, VA_CODE,  PA_CODE, PTE_V|PTE_R|PTE_X|PTE_G|PTE_A);
  uint64_t pte_r1_alias = pt.map_4k(root1, VA_ALIAS, PA_A,  PTE_V|PTE_R|PTE_W|PTE_A|PTE_D);
  uint64_t pte_r2_alias = pt.map_4k(root2, VA_ALIAS, PA_B,  PTE_V|PTE_R|PTE_W|PTE_A|PTE_D);
  uint64_t pte_r1_glob  = pt.map_4k(root1, VA_GLOB,  PA_G1, PTE_V|PTE_R|PTE_G|PTE_A);
  uint64_t pte_r2_glob  = pt.map_4k(root2, VA_GLOB,  PA_G1, PTE_V|PTE_R|PTE_G|PTE_A);
  pt.map_4k(root1, VA_NC,    PA_NC,   PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, 1 /*NC*/);
  pt.map_4k(root1, VA_IO,    PA_IO,   PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, 2 /*IO*/);

  h.write_mem64(PA_A,  0xAAAA1111AAAA1111ULL);
  h.write_mem64(PA_B,  0xBBBB2222BBBB2222ULL);
  h.write_mem64(PA_C,  0xCCCC3333CCCC3333ULL);
  h.write_mem64(PA_G1, 0x610B0001610B0001ULL);
  h.write_mem64(PA_G2, 0x610B0002610B0002ULL);
  h.write_mem64(PA_NC, 0x0C0C0C0C11223344ULL);
  h.write_mem64(PA_IO, 0x1010101055667788ULL);

  // S-mode worker at VA_CODE: A7=subop
  //   0: load VA_ALIAS -> A3, load VA_GLOB -> A4, ECALL
  //   1: 4 loads from VA_NC -> A3 (checks 0 L0/L1D alloc!)
  //   2: store 0x9988776655443322 to VA_IO, immediately load VA_IO -> A3 (checks IO STB drain + 0 L0/L1D!)
  RvAsm sc(PA_CODE);
  sc.addi(T0, X0, 0); sc.beq(A7, T0, "s_0");
  sc.addi(T0, X0, 1); sc.beq(A7, T0, "s_1");
  sc.addi(T0, X0, 2); sc.beq(A7, T0, "s_2");
  sc.ecall();

  sc.label("s_0");
  sc.li64(T1, VA_ALIAS); sc.ld(A3, T1, 0);
  sc.li64(T2, VA_GLOB);  sc.ld(A4, T2, 0);
  sc.ecall();

  sc.label("s_1");
  sc.li64(T1, VA_NC);
  sc.ld(A3, T1, 0);
  sc.ld(A4, T1, 0);
  sc.ld(A5, T1, 0);
  sc.ld(A6, T1, 0);
  sc.ecall();

  sc.label("s_2");
  sc.li64(T1, VA_IO);
  sc.li64(T2, 0x9988776655443322ULL);
  sc.sd(T2, T1, 0);
  sc.ld(A3, T1, 0);
  sc.ecall();
  sc.resolve();
  h.load_asm(sc);

  RvAsm m(BRAM_BASE);
  m.j("start");
  emit_m_trap_handler(m, "m_trap");

  m.label("start");
  m.li64(T0, BRAM_BASE + 4ULL);
  m.csrw(CSR_MTVEC, T0);
  // PMP catch-all RWX
  m.li64(T0, 0x003FFFFFFFFFFFFFULL); m.csrw(CSR_PMPADDR0 + 7, T0);
  m.li64(T0, 0x1FULL << 56);         m.csrw(CSR_PMPCFG0, T0);
  // Enable menvcfg.PBMTE (bit 62)!
  m.li64(T0, 1ULL << 62);
  m.csrw(CSR_MENVCFG, T0);

  auto call_s = [&](int subop, const std::string& lbl) {
    m.li64(A7, uint64_t(subop));
    m.li64(T0, VA_CODE);
    m.csrw(CSR_MEPC, T0);
    m.li64(T0, (1ULL << 11) | (1ULL << 13) | (1ULL << 9));
    m.csrw(CSR_MSTATUS, T0);
    m.jal(S11, "sk_" + lbl);
    m.j(lbl);
    m.label("sk_" + lbl);
    m.mret();
    m.label(lbl);
  };

  // 1) ASID 1 -> PA_A, PA_G1
  m.li64(T0, make_satp(1, root1)); m.csrw(CSR_SATP, T0);
  m.sfence_vma(X0, X0);
  call_s(0, "c_a1");
  m.push_reg(A3, T6); // [0] PA_A
  m.push_reg(A4, T6); // [1] PA_G1

  // 2) Switch to ASID 2 WITHOUT SFENCE.VMA -> MUST read PA_B (ASID isolation!)
  m.li64(T0, make_satp(2, root2)); m.csrw(CSR_SATP, T0);
  call_s(0, "c_a2");
  m.push_reg(A3, T6); // [2] PA_B
  m.push_reg(A4, T6); // [3] PA_G1

  // 3) Switch back to ASID 1 WITHOUT SFENCE.VMA -> MUST hit TLB and read PA_A!
  m.li64(T0, make_satp(1, root1)); m.csrw(CSR_SATP, T0);
  call_s(0, "c_a1b");
  m.push_reg(A3, T6); // [4] PA_A

  // 4) Update BOTH ASID2's VA_ALIAS (-> PA_C) AND VA_GLOB (-> PA_G2) in RAM,
  //    then execute SFENCE.VMA x0, asid2 (Form 2: rs1=0, rs2=2)!
  //    Expected: ASID 2 VA_ALIAS sees PA_C, while G=1 VA_GLOB SURVIVES (still PA_G1)!
  m.li64(T0, pte_r2_alias); m.li64(T1, make_pte(PA_C, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D)); m.sd(T1, T0, 0);
  m.li64(T0, pte_r1_glob);  m.li64(T1, make_pte(PA_G2, PTE_V|PTE_R|PTE_G|PTE_A));      m.sd(T1, T0, 0);
  m.li64(T0, pte_r2_glob);  m.li64(T1, make_pte(PA_G2, PTE_V|PTE_R|PTE_G|PTE_A));      m.sd(T1, T0, 0);
  m.li64(T0, make_satp(2, root2)); m.csrw(CSR_SATP, T0);
  m.addi(T2, X0, 2);
  m.sfence_vma(X0, T2); // Form 2: flush ASID=2 only (preserves G=1!)
  call_s(0, "c_f2");
  m.push_reg(A3, T6); // [5] PA_C (flushed!)
  m.push_reg(A4, T6); // [6] PA_G1 (G=1 survived per-ASID flush!)

  // 5) Form 3: SFENCE.VMA va=VA_GLOB, rs2=x0 -> flushes VA_GLOB (including G=1!) -> sees PA_G2!
  m.li64(T1, VA_GLOB);
  m.sfence_vma(T1, X0); // Form 3: flush VA_GLOB across all ASIDs
  call_s(0, "c_f3");
  m.push_reg(A4, T6); // [7] PA_G2!

  // 6) Form 4 + PTW STB-Drain Coherency Proof:
  //    Set STB_LAG=12, watch pte_r1_alias, write new PTE (PA_B) with posted sd,
  //    immediately run SFENCE.VMA va=VA_ALIAS, asid=1 (Form 4) + access VA_ALIAS under ASID=1!
  m.li64(T0, REG_STB_LAG);    m.addi(T1, X0, 12); m.sd(T1, T0, 0);
  m.li64(T0, REG_WATCH_ADDR); m.li64(T1, pte_r1_alias); m.sd(T1, T0, 0);
  m.li64(T0, make_satp(1, root1)); m.csrw(CSR_SATP, T0);
  m.li64(T0, pte_r1_alias);
  m.li64(T1, make_pte(PA_B, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D));
  m.sd(T1, T0, 0); // Posted store with 12-cycle B lag!
  m.li64(T2, VA_ALIAS);
  m.addi(T3, X0, 1);
  m.sfence_vma(T2, T3); // Form 4: drains STB + flushes (VA_ALIAS, ASID=1)!
  call_s(0, "c_f4");
  m.push_reg(A3, T6); // [8] PA_B (saw newly posted PTE!)
  m.li64(T0, REG_WATCH_ORD);  m.ld(T1, T0, 0); m.push_reg(T1, T6); // [9] watch_ord_ok == 1!
  m.li64(T0, REG_WATCH_HITS); m.ld(T1, T0, 0); m.push_reg(T1, T6); // [10] watch_ar_hits >= 1!
  m.li64(T0, REG_STB_LAG);    m.sd(X0, T0, 0);

  // 7) T2.5A: Svpbmt NC (pbmt=1) -> 4 loads from VA_NC MUST bypass Tile-L0 AND L1D!
  m.li64(T0, make_satp(1, root1)); m.csrw(CSR_SATP, T0);
  m.sfence_vma(X0, X0);
  // Pre-warm VA_CODE ITLB + VA_NC DTLB? Even better: snapshot L0/L1D/AR around 4 loads!
  // Note: S-mode code fetch uses IMEM, NOT DMEM/L0/L1D!
  m.li64(T0, REG_DMEM_AR_CNT); m.sd(X0, T0, 0);
  m.li64(T0, REG_L0_HITS);   m.ld(S2, T0, 0);
  m.li64(T0, REG_L0_MISSES); m.ld(S3, T0, 0);
  m.li64(T0, REG_L1D_HITS);  m.ld(S4, T0, 0);
  m.li64(T0, REG_L1D_MISSES);m.ld(S5, T0, 0);
  call_s(1, "c_nc");
  m.li64(T0, REG_L0_HITS);   m.ld(T1, T0, 0); m.sub(S2, T1, S2);
  m.li64(T0, REG_L0_MISSES); m.ld(T1, T0, 0); m.sub(S3, T1, S3);
  m.li64(T0, REG_L1D_HITS);  m.ld(T1, T0, 0); m.sub(S4, T1, S4);
  m.li64(T0, REG_L1D_MISSES);m.ld(T1, T0, 0); m.sub(S5, T1, S5);
  m.li64(T0, REG_DMEM_AR_CNT); m.ld(S6, T0, 0);
  m.push_reg(A3, T6); // [11] PA_NC value
  m.push_reg(S2, T6); // [12] L0 hits delta == 0
  m.push_reg(S3, T6); // [13] L0 misses delta == 0
  m.push_reg(S4, T6); // [14] L1D hits delta == 0
  m.push_reg(S5, T6); // [15] L1D misses delta == 0
  m.push_reg(S6, T6); // [16] External DMEM AR >= 4 (4 NC loads + PTW walks, zero L0/L1D caching!)

  // 8) T2.5B: Svpbmt IO (pbmt=2) with STB_LAG=10 -> store then load VA_IO!
  //    MUST drain STB before IO load, return newly written value, and 0 L0/L1D activity!
  m.li64(T0, REG_STB_LAG);    m.addi(T1, X0, 10); m.sd(T1, T0, 0);
  m.li64(T0, REG_WATCH_ADDR); m.li64(T1, PA_IO);  m.sd(T1, T0, 0);
  m.li64(T0, REG_L0_HITS);    m.ld(S2, T0, 0);
  m.li64(T0, REG_L0_MISSES);  m.ld(S3, T0, 0);
  m.li64(T0, REG_L1D_HITS);   m.ld(S4, T0, 0);
  m.li64(T0, REG_L1D_MISSES); m.ld(S5, T0, 0);
  call_s(2, "c_io");
  m.li64(T0, REG_L0_HITS);    m.ld(T1, T0, 0); m.sub(S2, T1, S2);
  m.li64(T0, REG_L0_MISSES);  m.ld(T1, T0, 0); m.sub(S3, T1, S3);
  m.li64(T0, REG_L1D_HITS);   m.ld(T1, T0, 0); m.sub(S4, T1, S4);
  m.li64(T0, REG_L1D_MISSES); m.ld(T1, T0, 0); m.sub(S5, T1, S5);
  m.li64(T0, REG_WATCH_ORD);  m.ld(S6, T0, 0);
  m.li64(T0, REG_STB_LAG);    m.sd(X0, T0, 0);
  m.push_reg(A3, T6); // [17] 0x9988776655443322
  m.push_reg(S2, T6); // [18] L0 hits == 0
  m.push_reg(S3, T6); // [19] L0 misses == 0
  m.push_reg(S4, T6); // [20] L1D hits == 0
  m.push_reg(S5, T6); // [21] L1D misses == 0
  m.push_reg(S6, T6); // [22] watch_ord_ok == 1 (STB drained before IO read!)

  m.finish(0x2225ULL, T5, T6);
  m.resolve();
  h.load_asm(m);

  bool ok = h.run_until_done(250000ULL);
  check(ok && h.done_code == 0x2225ULL && h.pushed.size() == 23,
        "T2.2/T2.5 kernel ran to completion (23 telemetry values)");
  if (h.pushed.size() == 23) {
    const auto& p = h.pushed;
    check(p[0] == 0xAAAA1111AAAA1111ULL && p[2] == 0xBBBB2222BBBB2222ULL && p[4] == 0xAAAA1111AAAA1111ULL,
          "T2.2A ASID isolation (ASID 1 vs ASID 2 same VA -> distinct PAs without SFENCE)");
    bool ok_22b = (p[1] == 0x610B0001610B0001ULL && p[3] == 0x610B0001610B0001ULL &&
                   p[5] == 0xCCCC3333CCCC3333ULL && p[6] == 0x610B0001610B0001ULL &&
                   p[7] == 0x610B0002610B0002ULL);
    if (!ok_22b) {
      std::printf("  [DBG T2.2B] p1=%llx p3=%llx p5=%llx p6=%llx p7=%llx\n",
                  (unsigned long long)p[1], (unsigned long long)p[3], (unsigned long long)p[5],
                  (unsigned long long)p[6], (unsigned long long)p[7]);
    }
    check(ok_22b,
          "T2.2B G=1 survives SFENCE.VMA(x0,asid2) while ASID2 flushes; SFENCE.VMA(va,x0) flushes G=1");
    check(p[8] == 0xBBBB2222BBBB2222ULL && p[9] == 1ULL && p[10] >= 1ULL,
          "T2.2C SFENCE.VMA(va,asid) + PTW waits for posted STB drain under STB_LAG=12 (watch_ord_ok=1)");
    bool ok_25a = (p[11] == 0x0C0C0C0C11223344ULL && p[12] == 0 && p[13] == 0 && p[14] == 0 && p[15] == 0 && p[16] >= 4);
    if (!ok_25a) {
      std::printf("  [DBG T2.5A] val=%llx l0h=%llu l0m=%llu l1h=%llu l1m=%llu ar=%llu\n",
                  (unsigned long long)p[11], (unsigned long long)p[12], (unsigned long long)p[13],
                  (unsigned long long)p[14], (unsigned long long)p[15], (unsigned long long)p[16]);
    }
    check(ok_25a,
          "T2.5A Svpbmt NC (pbmt=1) bypasses Tile-L0 (0/0) AND L1D (0/0) across 4 loads");
    bool ok_25b = (p[17] == 0x9988776655443322ULL && p[18] == 0 && p[19] == 0 && p[20] == 0 && p[21] == 0 && p[22] == 1ULL);
    if (!ok_25b) {
      std::printf("  [DBG T2.5B] val=%llx l0h=%llu l0m=%llu l1h=%llu l1m=%llu ord=%llu\n",
                  (unsigned long long)p[17], (unsigned long long)p[18], (unsigned long long)p[19],
                  (unsigned long long)p[20], (unsigned long long)p[21], (unsigned long long)p[22]);
    }
    check(ok_25b,
          "T2.5B Svpbmt IO (pbmt=2) drains STB under STB_LAG=10 and bypasses Tile-L0 & L1D (0/0)");
  }
}

// ============================================================================
// SUITE 2C (T2.6 + T2.7):
//   PMP (NA4, TOR, NAPOT, L=1 Lock, AMO RO -> mcause=7, Bare PMP & Sv39->PMP)
//   + L1D 16 KiB 2-Way PIPT (XIP/PSRAM 4-beat ARLEN=3, WT, 2-way, FENCE.I, CSRs 0x7E5..0x7EA)
// ============================================================================
static void test_t26_t27_pmp_l1d() {
  std::printf("\n=== [T2.6 / T2.7] PMP Enforcement (1/5/7, AMO-RO, L=1) & L1D 16K + ARLEN=3 + CSRs ===\n");
  V55Harness h;
  Sv39Builder pt(h, 0x40100000ULL);
  uint64_t root = pt.alloc_pt();

  const uint64_t PA_CODE     = 0x40020000ULL;
  const uint64_t PA_PMP_NA4  = 0x40070000ULL; // Entry 0: NA4 RO [0x4007_0000, +4)
  const uint64_t PA_PMP_TOR0 = 0x40071000ULL; // Entry 1: OFF (TOR lower bound)
  const uint64_t PA_PMP_TOR1 = 0x40072000ULL; // Entry 2: TOR NONE [0x4007_1000, 0x4007_2000)
  const uint64_t PA_PMP_LOCK = 0x40073000ULL; // Entry 3: NAPOT 32B L=1 RO [0x4007_3000, +32)

  const uint64_t VA_CODE     = 0x0000000010000000ULL;
  const uint64_t VA_TO_TOR   = 0x0000000020000000ULL; // Sv39 RWX -> PA_PMP_TOR0 (PMP denies!)

  pt.map_4k(root, VA_CODE,   PA_CODE,     PTE_V|PTE_R|PTE_X|PTE_A);
  pt.map_4k(root, VA_TO_TOR, PA_PMP_TOR0, PTE_V|PTE_R|PTE_W|PTE_X|PTE_A|PTE_D);

  h.write_mem64(PA_PMP_NA4,  0xAABBCCDD11223344ULL);
  h.write_mem64(PA_PMP_TOR0, 0x5EC0E75EC0E70000ULL);
  h.write_mem64(PA_PMP_LOCK, 0x10C4ED0010C4ED00ULL);

  // Seed XIP Flash (0x2000_0000), QSPI PSRAM (0x3000_0000), and 3-way set-0 SRAM lines
  for (int i = 0; i < 4; ++i) {
    h.write_mem64(XIP_BASE + i * 8ULL,   0x2020000000000000ULL + uint64_t(i + 1) * 0x1111ULL);
    h.write_mem64(PSRAM_BASE + i * 8ULL, 0x3030000000000000ULL + uint64_t(i + 1) * 0x2222ULL);
  }
  h.write_mem64(0x40080000ULL, 0x0001000100010001ULL); // Set 0, Way A
  h.write_mem64(0x40082000ULL, 0x0002000200020002ULL); // Set 0, Way B (+8 KiB)
  h.write_mem64(0x40084000ULL, 0x0003000300030003ULL); // Set 0, Way C (+16 KiB -> evicts LRU!)

  // S-mode test kernel at PA_CODE (used in BOTH Bare PMP and Sv39+PMP!)
  // A7: 0=load NA4, 1=store NA4 (trap 7), 2=AMOADD.W NA4 (trap 7!), 3=load TOR0 (trap 5),
  //     4=store TOR0 (trap 7), 5=fetch TOR0 (trap 1), 6=Sv39 load VA_TO_TOR (trap 5!),
  //     7=Sv39 fetch VA_TO_TOR (trap 1!)
  RvAsm sc(PA_CODE);
  sc.addi(T0, X0, 0); sc.beq(A7, T0, "p_0");
  sc.addi(T0, X0, 1); sc.beq(A7, T0, "p_1");
  sc.addi(T0, X0, 2); sc.beq(A7, T0, "p_2");
  sc.addi(T0, X0, 3); sc.beq(A7, T0, "p_3");
  sc.addi(T0, X0, 4); sc.beq(A7, T0, "p_4");
  sc.addi(T0, X0, 5); sc.beq(A7, T0, "p_5");
  sc.addi(T0, X0, 6); sc.beq(A7, T0, "p_6");
  sc.addi(T0, X0, 7); sc.beq(A7, T0, "p_7");
  sc.ecall();

  sc.label("p_0");
  sc.li64(T1, PA_PMP_NA4); sc.lwu(A3, T1, 0); sc.ecall();

  sc.label("p_1");
  sc.li64(T1, PA_PMP_NA4); sc.li64(T2, 0xDEADBEEFULL); sc.sw(T2, T1, 0); sc.ecall();

  sc.label("p_2");
  sc.li64(T1, PA_PMP_NA4); sc.addi(T2, X0, 1); sc.li64(A3, 0xBAD00002ULL);
  sc.amoadd_w(A3, T2, T1); // AMO to RO PMP entry MUST fault cause=7!
  sc.ecall();

  sc.label("p_3");
  sc.li64(T1, PA_PMP_TOR0); sc.li64(A3, 0xBAD00003ULL); sc.ld(A3, T1, 0); sc.ecall();

  sc.label("p_4");
  sc.li64(T1, PA_PMP_TOR0); sc.li64(T2, 0x1111ULL); sc.sd(T2, T1, 0); sc.ecall();

  sc.label("p_5");
  sc.li64(T1, PA_PMP_TOR0); sc.jr(T1);

  sc.label("p_6");
  sc.li64(T1, VA_TO_TOR); sc.li64(A3, 0xBAD00006ULL); sc.ld(A3, T1, 0); sc.ecall();

  sc.label("p_7");
  sc.li64(T1, VA_TO_TOR); sc.jr(T1);
  sc.resolve();
  h.load_asm(sc);

  RvAsm m(BRAM_BASE);
  m.j("start");
  emit_m_trap_handler(m, "m_trap");

  m.label("start");
  m.li64(T0, BRAM_BASE + 4ULL); m.csrw(CSR_MTVEC, T0);

  // Program PMP entries 0..3 & 7:
  //   0: NA4 RO at PA_PMP_NA4          -> cfg = 0x11 (A=2 NA4, R=1)
  //   1: OFF bound = PA_PMP_TOR0 >> 2  -> cfg = 0x00
  //   2: TOR NONE  = PA_PMP_TOR1 >> 2  -> cfg = 0x08 (A=1 TOR, R=W=X=0)
  //   3: NAPOT 32B L=1 RO at PA_PMP_LOCK: addr = (PA>>2) | 3 -> cfg = 0x99 (L=1, A=3 NAPOT, R=1)
  //   7: NAPOT all-memory RWX          -> cfg = 0x1F
  m.li64(T0, PA_PMP_NA4 >> 2);             m.csrw(CSR_PMPADDR0 + 0, T0);
  m.li64(T0, PA_PMP_TOR0 >> 2);            m.csrw(CSR_PMPADDR0 + 1, T0);
  m.li64(T0, PA_PMP_TOR1 >> 2);            m.csrw(CSR_PMPADDR0 + 2, T0);
  m.li64(T0, (PA_PMP_LOCK >> 2) | 3ULL);   m.csrw(CSR_PMPADDR0 + 3, T0);
  m.li64(T0, 0x003FFFFFFFFFFFFFULL);       m.csrw(CSR_PMPADDR0 + 7, T0);
  uint64_t pmpcfg0_val = (0x11ULL << 0) | (0x00ULL << 8) | (0x08ULL << 16) |
                         (0x99ULL << 24) | (0x1FULL << 56);
  m.li64(T0, pmpcfg0_val);
  m.csrw(CSR_PMPCFG0, T0);

  auto call_s_pc = [&](uint64_t entry_pc, int subop, const std::string& lbl) {
    m.li64(A7, uint64_t(subop));
    m.li64(T0, entry_pc);
    m.csrw(CSR_MEPC, T0);
    m.li64(T0, (1ULL << 11) | (1ULL << 13) | (1ULL << 9));
    m.csrw(CSR_MSTATUS, T0);
    m.jal(S11, "sk_" + lbl);
    m.j(lbl);
    m.label("sk_" + lbl);
    m.mret();
    m.label(lbl);
  };

  // --- Bare S-mode PMP checks (satp = 0) ---
  m.csrw(CSR_SATP, X0);
  call_s_pc(PA_CODE, 0, "b_0"); m.push_reg(A0, T6); m.push_reg(A3, T6); // [0]=9, [1]=0x11223344
  call_s_pc(PA_CODE, 1, "b_1"); m.push_reg(A0, T6);                     // [2]=7 (store NA4 RO)
  call_s_pc(PA_CODE, 2, "b_2"); m.push_reg(A0, T6); m.push_reg(A3, T6); // [3]=7 (AMOADD.W NA4 RO!), [4]=canary

  // Watch PA_PMP_TOR0: ZERO external AR on denied PMP!
  m.li64(T0, REG_WATCH_ADDR); m.li64(T1, PA_PMP_TOR0); m.sd(T1, T0, 0);
  call_s_pc(PA_CODE, 3, "b_3"); m.push_reg(A0, T6); m.push_reg(A3, T6); // [5]=5 (load TOR), [6]=canary
  call_s_pc(PA_CODE, 4, "b_4"); m.push_reg(A0, T6);                     // [7]=7 (store TOR)
  call_s_pc(PA_CODE, 5, "b_5"); m.push_reg(A0, T6);                     // [8]=1 (fetch TOR)

  // --- Sv39 -> PMP Security Gate Order (satp = Sv39, VA_TO_TOR -> PA_PMP_TOR0) ---
  m.li64(T0, make_satp(1, root)); m.csrw(CSR_SATP, T0);
  m.sfence_vma(X0, X0);
  call_s_pc(VA_CODE, 6, "s_6"); m.push_reg(A0, T6); m.push_reg(A1, T6); m.push_reg(A3, T6); // [9]=5, [10]=VA_TO_TOR, [11]=canary
  call_s_pc(VA_CODE, 7, "s_7"); m.push_reg(A0, T6); m.push_reg(A1, T6);                     // [12]=1, [13]=VA_TO_TOR
  m.li64(T0, REG_WATCH_HITS); m.ld(T1, T0, 0); m.push_reg(T1, T6);                          // [14]=0 (ZERO bus AR to denied PA!)

  // --- M-mode L=1 Locked PMP Entry 3: M-mode store MUST trap 7 & unlock write ignored ---
  m.csrw(CSR_SATP, X0);
  m.li64(T0, 0ULL); m.csrw(CSR_PMPADDR0 + 3, T0); // MUST be ignored (L=1)!
  m.csrr(T1, CSR_PMPADDR0 + 3);
  m.push_reg(T1, T6); // [15] still == (PA_PMP_LOCK>>2)|3!
  m.jal(S11, "sk_mlock");
  m.j("r_mlock");
  m.label("sk_mlock");
  m.li64(T1, PA_PMP_LOCK); m.li64(T2, 0xBAD0BAD0ULL);
  m.sd(T2, T1, 0); // M-mode store to L=1 RO entry -> MUST trap 7!
  m.label("r_mlock");
  m.push_reg(A0, T6); // [16] == 7!

  // --- T2.7: L1D 16 KiB 2-Way PIPT + XIP/PSRAM 4-Beat ARLEN=3 + WT + FENCE.I + CSRs ---
  // 1) XIP Flash cold read -> ARLEN=3 burst -> inv L0 -> re-read -> L1D HIT (0 ext AR)!
  m.fence_i();
  m.li64(T0, REG_ARLEN3_CNT);  m.sd(X0, T0, 0);
  m.li64(T0, REG_DMEM_AR_CNT); m.sd(X0, T0, 0);
  m.li64(T1, XIP_BASE);
  m.ld(S2, T1, 0);
  m.ld(S3, T1, 24); // Same 32B line -> hits Tile-L0 via L1D's 256-bit fill256!
  m.li64(T0, REG_ARLEN3_CNT); m.ld(S4, T0, 0); // should be 1!
  // Flash-invalidate Tile-L0 ONLY (L1D stays hot? Wait: REG_L0_INV pulses l0_flash_inv_i which ALSO flushes L1D!)
  // So evict Tile-L0 cleanly by striding 4 lines in SRAM (different L1D sets, NOT L1D set 0!)
  // Wait: XIP_BASE=0x2000_0000 -> L1D set 0, Tile-L0 set 0 (8-way or 2-way? Tile-L0 is 64 sets x 4 ways? Let's check: stride 16 lines at +4 KiB stride!)
  // Even easier: Tile-L0 is 8 KiB (256 lines total, 4-way = 64 sets x 4 ways, PA[10:5] = set).
  // Stride by 0x800 (2 KiB = 64*32B = same Tile-L0 set 0!) 6 times at 0x400A_0000 + k*0x800:
  // Wait: 0x400A_0800 -> PA[12:5] = 0x40 (L1D set 64 != 0!), PA[10:5] = 0 (Tile-L0 set 0!!)!
  // Wait: PA[12:5] for +0x800 is set 0x40; +0x1000 is set 0x80; +0x1800 is set 0xC0; +0x2800 is set 0x40...
  // None of {0x400A_0800, 0x400A_1000, 0x400A_1800, 0x400A_2800, 0x400A_3000, 0x400A_3800} touch L1D set 0,
  // while ALL 6 map to Tile-L0 set 0 -> 100% evicts XIP_BASE from Tile-L0 while keeping XIP_BASE hot in L1D set 0!
  m.li64(T2, 0x400A0800ULL); m.ld(T3, T2, 0);
  m.li64(T2, 0x400A1000ULL); m.ld(T3, T2, 0);
  m.li64(T2, 0x400A1800ULL); m.ld(T3, T2, 0);
  m.li64(T2, 0x400A2800ULL); m.ld(T3, T2, 0);
  m.li64(T2, 0x400A3000ULL); m.ld(T3, T2, 0);
  m.li64(T2, 0x400A3800ULL); m.ld(T3, T2, 0);
  m.li64(T0, REG_DMEM_AR_CNT); m.sd(X0, T0, 0);
  m.csrr(S5, CSR_L1D_HITS);
  m.ld(S6, T1, 16);          // Evicted from L0 -> MUST hit L1D (0 external AR, L1D_HITS +1)!
  m.csrr(T3, CSR_L1D_HITS); m.sub(S5, T3, S5);
  m.li64(T0, REG_DMEM_AR_CNT); m.ld(S7, T0, 0);
  m.push_reg(S2, T6); // [17] XIP word 0
  m.push_reg(S3, T6); // [18] XIP word 3
  m.push_reg(S4, T6); // [19] ARLEN=3 count == 1
  m.push_reg(S6, T6); // [20] XIP word 2 (from L1D hit!)
  m.push_reg(S5, T6); // [21] L1D_HITS delta == 1!
  m.push_reg(S7, T6); // [22] External AR delta == 0!

  // 2) QSPI PSRAM 4-beat ARLEN=3 refill + Write-Through partial byte/word update-on-hit!
  m.li64(T0, REG_ARLEN3_CNT); m.sd(X0, T0, 0);
  m.li64(T1, PSRAM_BASE);
  m.ld(S2, T1, 0);             // Cold miss -> ARLEN=3 fills L1D & L0
  m.li64(T2, 0xAA); m.sb(T2, T1, 1); // Write-through byte update at +1!
  m.li64(T2, 0x55667788ULL); m.sw(T2, T1, 12); // Write-through word update at +12!
  m.fence();                   // Drain STB so write-through update completes in L1D!
  // Evict Tile-L0 set 0 without touching L1D set 0!
  m.li64(T2, 0x400A0800ULL); m.ld(T3, T2, 0);
  m.li64(T2, 0x400A1000ULL); m.ld(T3, T2, 0);
  m.li64(T2, 0x400A1800ULL); m.ld(T3, T2, 0);
  m.li64(T2, 0x400A2800ULL); m.ld(T3, T2, 0);
  m.li64(T2, 0x400A3000ULL); m.ld(T3, T2, 0);
  m.li64(T2, 0x400A3800ULL); m.ld(T3, T2, 0);
  m.li64(T0, REG_DMEM_AR_CNT); m.sd(X0, T0, 0);
  m.ld(S3, T1, 0);             // MUST hit L1D and see updated byte 0xAA at +1!
  m.ld(S4, T1, 8);             // Hits Tile-L0 (256b filled from L1D!) and sees updated 0x55667788 at +12!
  m.li64(T0, REG_DMEM_AR_CNT); m.ld(S5, T0, 0);
  m.li64(T0, REG_ARLEN3_CNT);  m.ld(S6, T0, 0);
  m.push_reg(S3, T6); // [23] PSRAM qword 0 with byte+1 == 0xAA
  m.push_reg(S4, T6); // [24] PSRAM qword 1 with hi32 == 0x55667788
  m.push_reg(S5, T6); // [25] External AR delta == 0 (L1D hit!)
  m.push_reg(S6, T6); // [26] PSRAM ARLEN=3 count == 1

  // 3) 2-way set-associative test on L1D set 0 (0x4008_0000 & 0x4008_2000 both resident!)
  //    + FENCE.I flush test!
  m.fence_i();
  m.li64(T1, 0x40080000ULL); m.ld(S2, T1, 0); // fills L1D set 0 way 0
  m.li64(T2, 0x40082000ULL); m.ld(S3, T2, 0); // fills L1D set 0 way 1
  // Evict Tile-L0 set 0
  m.li64(T4, 0x400A0800ULL); m.ld(T3, T4, 0);
  m.li64(T4, 0x400A1000ULL); m.ld(T3, T4, 0);
  m.li64(T4, 0x400A1800ULL); m.ld(T3, T4, 0);
  m.li64(T4, 0x400A2800ULL); m.ld(T3, T4, 0);
  m.li64(T4, 0x400A3000ULL); m.ld(T3, T4, 0);
  m.li64(T4, 0x400A3800ULL); m.ld(T3, T4, 0);
  m.li64(T0, REG_DMEM_AR_CNT); m.sd(X0, T0, 0);
  m.ld(S2, T1, 0); // L1D set 0 way 0 HIT!
  m.ld(S3, T2, 0); // L1D set 0 way 1 HIT!
  m.li64(T0, REG_DMEM_AR_CNT); m.ld(S4, T0, 0); // MUST be 0!
  // Now 3rd line 0x4008_4000 evicts way 0 (LRU)
  m.li64(T4, 0x40084000ULL); m.ld(S5, T4, 0);
  // Now FENCE.I flushes L1D -> re-read 0x4008_2000 MUST miss L1D!
  m.fence_i();
  m.csrr(S6, CSR_L1D_MISS);
  m.ld(T3, T2, 0); // Evict L0 first? Wait: FENCE.I does NOT flush L0, so read 0x4008_2000 after L0 evict!
  m.li64(T4, 0x400A0800ULL); m.ld(T3, T4, 0);
  m.li64(T4, 0x400A1000ULL); m.ld(T3, T4, 0);
  m.li64(T4, 0x400A1800ULL); m.ld(T3, T4, 0);
  m.li64(T4, 0x400A2800ULL); m.ld(T3, T4, 0);
  m.li64(T4, 0x400A3000ULL); m.ld(T3, T4, 0);
  m.li64(T4, 0x400A3800ULL); m.ld(T3, T4, 0);
  m.csrr(S6, CSR_L1D_MISS);
  m.ld(T3, T2, 0); // MUST miss L1D after FENCE.I!
  m.csrr(T4, CSR_L1D_MISS); m.sub(S6, T4, S6);
  m.push_reg(S2, T6); // [27] 0x0001...
  m.push_reg(S3, T6); // [28] 0x0002...
  m.push_reg(S4, T6); // [29] 0 (both ways hit L1D!)
  m.push_reg(S5, T6); // [30] 0x0003...
  m.push_reg(S6, T6); // [31] L1D miss delta == 1 after FENCE.I!

  // 4) CSR 0x7E5..0x7EA readback vs top-level PMU output ports!
  m.csrr(S2, CSR_L1D_HITS);   m.li64(T0, REG_L1D_HITS);   m.ld(T1, T0, 0); m.sub(S2, S2, T1);
  m.csrr(S3, CSR_L1D_MISS);   m.li64(T0, REG_L1D_MISSES); m.ld(T1, T0, 0); m.sub(S3, S3, T1);
  m.csrr(S4, CSR_MMU_HITS);   m.li64(T0, REG_MMU_HITS);   m.ld(T1, T0, 0); m.sub(S4, S4, T1);
  m.csrr(S5, CSR_MMU_MISS);   m.li64(T0, REG_MMU_MISSES); m.ld(T1, T0, 0); m.sub(S5, S5, T1);
  m.csrr(S6, CSR_MMU_WALKS);  m.li64(T0, REG_MMU_WALKS);  m.ld(T1, T0, 0); m.sub(S6, S6, T1);
  m.csrr(S7, CSR_MMU_FAULTS); m.li64(T0, REG_MMU_FAULTS); m.ld(T1, T0, 0); m.sub(S7, S7, T1);
  m.push_reg(S2, T6); // [32] diff == 0
  m.push_reg(S3, T6); // [33] diff == 0
  m.push_reg(S4, T6); // [34] diff == 0
  m.push_reg(S5, T6); // [35] diff == 0
  m.push_reg(S6, T6); // [36] diff == 0
  m.push_reg(S7, T6); // [37] diff == 0

  m.finish(0x2627ULL, T5, T6);
  m.resolve();
  h.load_asm(m);

  bool ok = h.run_until_done(250000ULL);
  check(ok && h.done_code == 0x2627ULL && h.pushed.size() == 38,
        "T2.6/T2.7 kernel ran to completion (38 telemetry values)");
  if (h.pushed.size() == 38) {
    const auto& p = h.pushed;
    check(p[0] == 9 && p[1] == 0x11223344ULL && p[2] == 7 && p[3] == 7 && p[4] == 0xBAD00002ULL &&
          h.read_mem64(PA_PMP_NA4) == 0xAABBCCDD11223344ULL,
          "T2.6A PMP NA4 RO: load OK, store faults(7), AMOADD.W faults(7, mem & rd intact)");
    check(p[5] == 5 && p[6] == 0xBAD00003ULL && p[7] == 7 && p[8] == 1 &&
          h.read_mem64(PA_PMP_TOR0) == 0x5EC0E75EC0E70000ULL,
          "T2.6B PMP TOR NONE (Bare): load(5), store(7), fetch(1) denied with 0 transient data");
    check(p[9] == 5 && p[10] == VA_TO_TOR && p[11] == 0xBAD00006ULL &&
          p[12] == 1 && p[13] == VA_TO_TOR && p[14] == 0ULL,
          "T2.6C Sv39 -> PMP order: VA->PA_PMP_TOR0 denied (5/1), mtval=VA, ZERO bus ARs");
    check(p[15] == ((PA_PMP_LOCK >> 2) | 3ULL) && p[16] == 7 &&
          h.read_mem64(PA_PMP_LOCK) == 0x10C4ED0010C4ED00ULL,
          "T2.6D PMP L=1 NAPOT lock enforced in M-mode (store traps 7, unlock write ignored)");
    check(p[17] == 0x2020000000001111ULL && p[18] == 0x2020000000004444ULL &&
          p[19] == 1 && p[20] == 0x2020000000003333ULL && p[21] == 1 && p[22] == 0,
          "T2.7A XIP Flash 4-beat ARLEN=3 refill -> L1D hit returns 256b fill256 (0 external AR)");
    uint64_t exp_psram0 = (0x3030000000002222ULL & ~0xFF00ULL) | 0xAA00ULL;
    uint64_t exp_psram1 = (0x3030000000004444ULL & 0x00000000FFFFFFFFULL) | (0x55667788ULL << 32);
    check(p[23] == exp_psram0 && p[24] == exp_psram1 && p[25] == 0 && p[26] == 1 &&
          h.read_mem64(PSRAM_BASE) == exp_psram0 && h.read_mem64(PSRAM_BASE + 8) == exp_psram1,
          "T2.7B QSPI PSRAM ARLEN=3 refill + write-through byte/word update-on-hit coherent");
    check(p[27] == 0x0001000100010001ULL && p[28] == 0x0002000200020002ULL &&
          p[29] == 0 && p[30] == 0x0003000300030003ULL && p[31] == 1,
          "T2.7C L1D 2-way set associativity (2 ways resident, 0 AR) + FENCE.I flush verified");
    check(p[32] == 0 && p[33] == 0 && p[34] == 0 && p[35] == 0 && p[36] == 0 && p[37] == 0 &&
          h.dut.l1d_pmu_hits_o > 0 && h.dut.l1d_pmu_misses_o > 0 &&
          h.dut.mmu_pmu_walks_o > 0 && h.dut.mmu_pmu_faults_o > 0,
          "T2.7D CSRs 0x7E5..0x7EA match top-level L1D & MMU PMU outputs bit-exact");
  }
}

// ============================================================================
// SUITE 2D (T2.8): MANDATORY CHIMERA SECURITY GATE
//   Strict Order:
//     (1) Chimera 66-bit unsigned bounds [linmem_base, linmem_lim] -> VA
//     (2) Sv39 + Svade (mcause=12/13/15) -> PA + PBMT
//     (3) PMP (mcause=1/5/7)
//   Proves ZERO transient data to dependent guest ops AND ZERO Tile-L0 / L1D
//   allocation on fault (exercising BOTH cold slow-path AND warm UOC pipe!).
// ============================================================================
static void test_t28_chimera_security_gate() {
  std::printf("\n=== [T2.8] Chimera Security Gate: (1) 66-bit OOB -> (2) Sv39 -> (3) PMP ===\n");
  V55Harness h;
  Sv39Builder pt(h, 0x40100000ULL);
  uint64_t root = pt.alloc_pt();

  // Guest virtual layout (all inside 32-bit VA space compatible with 32-bit guest PCs!)
  const uint64_t PA_GCODE     = 0x40030000ULL;
  const uint64_t PA_GDATA_OK  = 0x40040000ULL;
  const uint64_t PA_GDATA_RO  = 0x40050000ULL;
  const uint64_t PA_GDATA_PMP = 0x40060000ULL; // Denied by PMP Entry 0 (TOR NONE)!
  const uint64_t PA_PACK_TBL  = 0x40070000ULL; // Copy of g_chimera_thumb2_pack for M-mode loader

  const uint64_t VA_GCODE     = 0x0000000010000000ULL;
  const uint64_t VA_ARENA     = 0x0000000020000000ULL; // 16 KiB guest linear memory arena (4 x 4 KiB pages!):
  //   Page 0 (VA_ARENA + 0x0000): Valid R+W+A+D -> PA_GDATA_OK
  //   Page 1 (VA_ARENA + 0x1000): UNMAPPED (Sv39 fault=13/15!)
  //   Page 2 (VA_ARENA + 0x2000): RO R+A+D (W=0 -> store fault=15!) -> PA_GDATA_RO
  //   Page 3 (VA_ARENA + 0x3000): Sv39 R+W+A+D -> PA_GDATA_PMP (PMP denies -> fault=5!)
  //   Offset >= 0x4000          : 66-bit Chimera OOB -> mcause=20 BEFORE Sv39!

  pt.map_4k(root, VA_GCODE,           PA_GCODE,     PTE_V|PTE_R|PTE_X|PTE_A);
  pt.map_4k(root, VA_ARENA + 0x0000,  PA_GDATA_OK,  PTE_V|PTE_R|PTE_W|PTE_A|PTE_D);
  // VA_ARENA + 0x1000 intentionally UNMAPPED!
  pt.map_4k(root, VA_ARENA + 0x2000,  PA_GDATA_RO,  PTE_V|PTE_R|PTE_A|PTE_D);
  pt.map_4k(root, VA_ARENA + 0x3000,  PA_GDATA_PMP, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D);

  // Seed guest linear memory PAs
  h.write_mem32(PA_GDATA_OK  + 0, 0x12345678U);
  h.write_mem32(PA_GDATA_RO  + 0, 0x87654321U);
  h.write_mem32(PA_GDATA_PMP + 0, 0x5EC0E777U);

  // Guest program 0 (at PA_GCODE + 0x00): Load + dependent ADD + return
  //   0x6801 : ldr r1, [r0, #0]
  //   0x184A : adds r2, r1, r1    (dependent on r1 -> MUST NEVER see transient data!)
  //   0x0010 : movs r0, r2
  //   0x4770 : bx lr
  h.write_mem16(PA_GCODE + 0x00, 0x6801);
  h.write_mem16(PA_GCODE + 0x02, 0x184A);
  h.write_mem16(PA_GCODE + 0x04, 0x0010);
  h.write_mem16(PA_GCODE + 0x06, 0x4770);

  // Guest program 1 (at PA_GCODE + 0x20): Store + return
  //   0x6001 : str r1, [r0, #0]
  //   0x4770 : bx lr
  h.write_mem16(PA_GCODE + 0x20, 0x6001);
  h.write_mem16(PA_GCODE + 0x22, 0x4770);

  // Copy Thumb-2 Chimera pack entries into Main SRAM at PA_PACK_TBL:
  // Each entry stored as 16B: { (idx<<8)|op, data }
  for (uint32_t i = 0; i < THUMB2_PACK_ENTRIES; ++i) {
    uint64_t cfg_a = (uint64_t(g_chimera_thumb2_pack[i].idx) << 8) | uint64_t(g_chimera_thumb2_pack[i].op);
    h.write_mem64(PA_PACK_TBL + i * 16ULL + 0, cfg_a);
    h.write_mem64(PA_PACK_TBL + i * 16ULL + 8, g_chimera_thumb2_pack[i].data);
  }

  RvAsm m(BRAM_BASE);
  m.j("start");
  emit_m_trap_handler(m, "m_trap");

  m.label("start");
  m.li64(T0, BRAM_BASE + 4ULL); m.csrw(CSR_MTVEC, T0);

  // PMP: Entry 0=OFF(PA_GDATA_PMP), Entry 1=TOR NONE(PA_GDATA_PMP+0x1000), Entry 7=NAPOT all RWX
  m.li64(T0, PA_GDATA_PMP >> 2);             m.csrw(CSR_PMPADDR0 + 0, T0);
  m.li64(T0, (PA_GDATA_PMP + 0x1000) >> 2);  m.csrw(CSR_PMPADDR0 + 1, T0);
  m.li64(T0, 0x003FFFFFFFFFFFFFULL);         m.csrw(CSR_PMPADDR0 + 7, T0);
  m.li64(T0, (0x08ULL << 8) | (0x1FULL << 56));
  m.csrw(CSR_PMPCFG0, T0);

  // Load production Thumb-2 pack into Chimera-Nano via CSRs (exact R16 CRC-32C lifecycle)
  m.li64(T0, 7ULL | (0ULL << 8) | (uint64_t(THUMB2_PACK_REQ_CAPS) << 12));
  m.csrw(CSR_CHIM_XCMD, T0);
  m.nop(); m.nop(); m.nop(); m.nop();
  m.li64(T0, 7ULL | (1ULL << 8));
  m.csrw(CSR_CHIM_XCMD, T0);
  m.nop(); m.nop(); m.nop(); m.nop();

  m.li64(S0, PA_PACK_TBL);
  m.li64(S1, THUMB2_PACK_ENTRIES);
  m.label("pack_lp");
  m.ld(T0, S0, 0); m.csrw(CSR_CHIM_CFGA, T0);
  m.ld(T1, S0, 8); m.csrw(CSR_CHIM_CFGD, T1);
  m.nop(); m.nop(); m.nop();
  m.addi(S0, S0, 16);
  m.addi(S1, S1, -1);
  m.bne(S1, X0, "pack_lp");

  m.li64(T0, 2ULL); m.csrw(CSR_CHIM_CFGA, T0);
  m.li64(T1, uint64_t(THUMB2_PACK_MAGIC) | (uint64_t(THUMB2_PACK_REQ_CAPS) << 32));
  m.csrw(CSR_CHIM_CFGD, T1);
  m.nop(); m.nop(); m.nop();
  m.li64(T0, 3ULL); m.csrw(CSR_CHIM_CFGA, T0);
  m.li64(T1, uint64_t(THUMB2_PACK_CRC32C) | (uint64_t(THUMB2_PACK_ENTRIES) << 32));
  m.csrw(CSR_CHIM_CFGD, T1);
  m.nop(); m.nop(); m.nop();
  m.li64(T0, 2ULL); m.csrw(CSR_CHIM_XCMD, T0); // VALIDATE
  m.nop(); m.nop(); m.nop(); m.nop();
  m.li64(T0, 3ULL); m.csrw(CSR_CHIM_XCMD, T0); // ACTIVATE
  m.nop(); m.nop(); m.nop(); m.nop();
  m.csrr(T2, CSR_CHIM_XCMD);
  m.andi(T2, T2, 7);
  m.push_reg(T2, T6); // [0] pack active == 3!

  // Program Thumb-2 gsubop table + return sentinel + guest code/arena virtual bounds!
  for (uint32_t i = 0; i < 16; ++i) {
    m.li64(T0, (uint64_t(i) << 8) | uint64_t(g_thumb2_gsubop_tbl[i]));
    m.csrw(CSR_CHIM_GSUB, T0);
  }
  m.li64(T0, 0xFFFFFFFEULL); m.csrw(CSR_CHIM_RETSNT, T0);
  m.li64(T0, VA_ARENA);      m.csrw(CSR_CHIM_LMBASE, T0);
  m.li64(T0, 0x4000ULL);     m.csrw(CSR_CHIM_LMLIM,  T0); // 16 KiB arena
  m.li64(T0, VA_GCODE);      m.csrw(CSR_CHIM_CBASE,  T0);
  m.li64(T0, 0x1000ULL);     m.csrw(CSR_CHIM_CLIM,   T0);
  m.fence_i();

  // Program Sv39 satp
  m.li64(T0, make_satp(1, root)); m.csrw(CSR_SATP, T0);
  m.sfence_vma(X0, X0);

  auto set_greg = [&](uint64_t idx, uint64_t val) {
    m.li64(T0, idx); m.csrw(CSR_CHIM_LOCIDX, T0);
    m.li64(T1, val); m.csrw(CSR_CHIM_LOCDAT, T1);
    m.nop(); m.nop();
  };
  auto get_greg = [&](uint32_t rd, uint64_t idx) {
    m.li64(T0, idx); m.csrw(CSR_CHIM_LOCIDX, T0);
    m.nop(); m.nop();
    m.csrr(rd, CSR_CHIM_LOCDAT);
  };

  // Launch guest in S-mode (MPP=S) with Sv39 + PMP active!
  auto launch_guest_s = [&](uint64_t gpc, uint64_t r0_val, uint64_t r1_val, uint64_t r2_val,
                            bool flush_uoc, const std::string& lbl) {
    set_greg(0, r0_val);
    set_greg(1, r1_val);
    set_greg(2, r2_val);
    set_greg(14, 0xFFFFFFFFULL); // LR sentinel
    m.li64(T0, 10000ULL); m.csrw(CSR_CHIM_WDT, T0);
    uint64_t mode = (0x12ULL << 8) | (0xFFULL << 16) | (1ULL << 28);
    if (flush_uoc) mode |= (1ULL << 24) | (1ULL << 25);
    m.li64(T0, mode); m.csrw(CSR_CHIM_MODE, T0);
    m.li64(T0, gpc);  m.csrw(CSR_MEPC, T0);
    m.li64(T0, (1ULL << 11) | (1ULL << 13) | (1ULL << 9)); // MPP=S -> Sv39+PMP active!
    m.csrw(CSR_MSTATUS, T0);
    m.jal(S11, "sk_" + lbl);
    m.j(lbl);
    m.label("sk_" + lbl);
    m.mret();
    m.label(lbl);
  };

  // Case 1 (Valid baseline, also warms VA_GCODE ITLB + UOC!): r0 = 0x0000 -> PA_GDATA_OK (0x12345678)
  launch_guest_s(VA_GCODE, 0x0000ULL, 0xCAFE0001ULL, 0xBEEF0002ULL, true, "g_ok1");
  m.push_reg(A0, T6); // [1] mcause == 27 (EXC_CHIM_GUEST_RET)
  m.push_reg(A1, T6); // [2] mtval == r0 == 2 * 0x12345678 == 0x2468ACF0!

  // Case 2 (Warm UOC pipe! 66-bit Chimera OOB BEFORE Sv39): r0 = 0x4000 (>= lim 0x4000)
  //   Snapshot MMU_WALKS, MMU_FAULTS, L0_HITS, L0_MISSES, L1D_HITS, L1D_MISSES!
  m.csrr(S2, CSR_MMU_WALKS);
  m.csrr(S3, CSR_MMU_FAULTS);
  m.li64(T0, REG_L0_HITS);   m.ld(S4, T0, 0);
  m.li64(T0, REG_L0_MISSES); m.ld(S5, T0, 0);
  m.csrr(S6, CSR_L1D_HITS);
  m.csrr(S7, CSR_L1D_MISS);
  launch_guest_s(VA_GCODE, 0x4000ULL, 0xCAFE0001ULL, 0xBEEF0002ULL, false, "g_oob");
  m.csrr(T1, CSR_MMU_WALKS);  m.sub(S2, T1, S2);
  m.csrr(T1, CSR_MMU_FAULTS); m.sub(S3, T1, S3);
  m.li64(T0, REG_L0_HITS);    m.ld(T1, T0, 0); m.sub(S4, T1, S4);
  m.li64(T0, REG_L0_MISSES);  m.ld(T1, T0, 0); m.sub(S5, T1, S5);
  m.csrr(T1, CSR_L1D_HITS);   m.sub(S6, T1, S6);
  m.csrr(T1, CSR_L1D_MISS);   m.sub(S7, T1, S7);
  get_greg(S8, 1);
  get_greg(S9, 2);
  m.push_reg(A0, T6); // [3] mcause == 20 (EXC_CHIM_OOB)
  m.push_reg(S2, T6); // [4] MMU_WALKS delta == 0 (never reached Sv39!)
  m.push_reg(S3, T6); // [5] MMU_FAULTS delta == 0
  m.push_reg(S4, T6); // [6] L0_HITS delta == 0
  m.push_reg(S5, T6); // [7] L0_MISSES delta == 0
  m.push_reg(S6, T6); // [8] L1D_HITS delta == 0
  m.push_reg(S7, T6); // [9] L1D_MISSES delta == 0
  m.push_reg(S8, T6); // [10] r1 == 0xCAFE0001 (canary untouched)
  m.push_reg(S9, T6); // [11] r2 == 0xBEEF0002 (dependent ADD never executed!)

  // Case 3 (Warm UOC pipe! In-bounds VA -> UNMAPPED Sv39 page 1 = VA_ARENA+0x1000):
  //   Bounds OK -> Sv39 traps mcause=13 -> ZERO transient data (r1/r2 canary), ZERO L0/L1D alloc!
  m.li64(T0, REG_L0_HITS);   m.ld(S4, T0, 0);
  m.li64(T0, REG_L0_MISSES); m.ld(S5, T0, 0);
  m.csrr(S6, CSR_L1D_HITS);
  m.csrr(S7, CSR_L1D_MISS);
  launch_guest_s(VA_GCODE, 0x1000ULL, 0xCAFE0001ULL, 0xBEEF0002ULL, false, "g_sv39_ld");
  m.li64(T0, REG_L0_HITS);    m.ld(T1, T0, 0); m.sub(S4, T1, S4);
  m.li64(T0, REG_L0_MISSES);  m.ld(T1, T0, 0); m.sub(S5, T1, S5);
  m.csrr(T1, CSR_L1D_HITS);   m.sub(S6, T1, S6);
  m.csrr(T1, CSR_L1D_MISS);   m.sub(S7, T1, S7);
  get_greg(S8, 1);
  get_greg(S9, 2);
  m.push_reg(A0, T6); // [12] mcause == 13 (EXC_LOAD_PAGE)
  m.push_reg(A1, T6); // [13] mtval == VA_ARENA + 0x1000
  m.push_reg(S4, T6); // [14] L0_HITS == 0
  m.push_reg(S5, T6); // [15] L0_MISSES == 0
  m.push_reg(S6, T6); // [16] L1D_HITS == 0
  m.push_reg(S7, T6); // [17] L1D_MISSES == 0
  m.push_reg(S8, T6); // [18] r1 == 0xCAFE0001
  m.push_reg(S9, T6); // [19] r2 == 0xBEEF0002

  // Case 4 (Cold path! Guest store to RO Sv39 page 2 = VA_ARENA+0x2000):
  //   Bounds OK -> Sv39 traps mcause=15, backing PA_GDATA_RO intact!
  launch_guest_s(VA_GCODE + 0x20ULL, 0x2000ULL, 0xBADBAD00ULL, 0x0ULL, false, "g_sv39_st");
  m.push_reg(A0, T6); // [20] mcause == 15 (EXC_STORE_PAGE)
  m.push_reg(A1, T6); // [21] mtval == VA_ARENA + 0x2000

  // Case 5 (Warm UOC pipe! In-bounds VA -> Sv39 OK -> PMP DENIED at PA_GDATA_PMP):
  //   (1) Bounds OK -> (2) Sv39 OK -> (3) PMP denies mcause=5, 0 bus ARs, 0 L0/L1D alloc, r1/r2 canary!
  m.li64(T0, REG_WATCH_ADDR); m.li64(T1, PA_GDATA_PMP); m.sd(T1, T0, 0);
  m.li64(T0, REG_L0_HITS);    m.ld(S4, T0, 0);
  m.li64(T0, REG_L0_MISSES);  m.ld(S5, T0, 0);
  m.csrr(S6, CSR_L1D_HITS);
  m.csrr(S7, CSR_L1D_MISS);
  launch_guest_s(VA_GCODE, 0x3000ULL, 0xCAFE0001ULL, 0xBEEF0002ULL, false, "g_pmp_ld");
  m.li64(T0, REG_L0_HITS);    m.ld(T1, T0, 0); m.sub(S4, T1, S4);
  m.li64(T0, REG_L0_MISSES);  m.ld(T1, T0, 0); m.sub(S5, T1, S5);
  m.csrr(T1, CSR_L1D_HITS);   m.sub(S6, T1, S6);
  m.csrr(T1, CSR_L1D_MISS);   m.sub(S7, T1, S7);
  m.li64(T0, REG_WATCH_HITS); m.ld(S3, T0, 0);
  get_greg(S8, 1);
  get_greg(S9, 2);
  m.push_reg(A0, T6); // [22] mcause == 5 (EXC_LOAD_ACCESS)
  m.push_reg(A1, T6); // [23] mtval == VA_ARENA + 0x3000
  m.push_reg(S3, T6); // [24] watch_ar_hits == 0 (ZERO external bus read!)
  m.push_reg(S4, T6); // [25] L0_HITS == 0
  m.push_reg(S5, T6); // [26] L0_MISSES == 0
  m.push_reg(S6, T6); // [27] L1D_HITS == 0
  m.push_reg(S7, T6); // [28] L1D_MISSES == 0
  m.push_reg(S8, T6); // [29] r1 == 0xCAFE0001
  m.push_reg(S9, T6); // [30] r2 == 0xBEEF0002

  m.finish(0x2828ULL, T5, T6);
  m.resolve();
  h.load_asm(m);

  bool ok = h.run_until_done(250000ULL);
  check(ok && h.done_code == 0x2828ULL && h.pushed.size() == 31,
        "T2.8 Chimera Security Gate kernel ran to completion (31 telemetry values)");
  if (h.pushed.size() == 31) {
    const auto& p = h.pushed;
    check(p[0] == 3 && p[1] == 27 && uint32_t(p[2]) == 0x2468ACF0U,
          "T2.8A Chimera guest valid Sv39 VA!=PA load+add executes cleanly (0x12345678*2=0x2468ACF0)");
    bool ok_28b = (p[3] == 20 && p[4] == 0 && p[5] == 0 && p[6] == 0 && p[7] == 0 &&
                   p[8] == 0 && p[9] == 0 && uint32_t(p[10]) == 0xCAFE0001U && uint32_t(p[11]) == 0xBEEF0002U);
    if (!ok_28b) {
      std::printf("  [DBG T2.8B] cause=%llu walks=%llu faults=%llu l0h=%llu l0m=%llu l1h=%llu l1m=%llu r1=%08x r2=%08x\n",
                  (unsigned long long)p[3], (unsigned long long)p[4], (unsigned long long)p[5],
                  (unsigned long long)p[6], (unsigned long long)p[7], (unsigned long long)p[8],
                  (unsigned long long)p[9], uint32_t(p[10]), uint32_t(p[11]));
    }
    check(ok_28b,
          "T2.8B (1) Chimera 66-bit OOB traps mcause=20 BEFORE Sv39 (0 walks/faults/L0/L1D, r1/r2 canary intact)");
    bool ok_28c = (p[12] == 13 && p[13] == (VA_ARENA + 0x1000) && p[14] == 0 && p[15] == 0 &&
                   p[16] == 0 && p[17] == 0 && uint32_t(p[18]) == 0xCAFE0001U && uint32_t(p[19]) == 0xBEEF0002U);
    if (!ok_28c) {
      std::printf("  [DBG T2.8C] cause=%llu tval=%llx l0h=%llu l0m=%llu l1h=%llu l1m=%llu r1=%08x r2=%08x\n",
                  (unsigned long long)p[12], (unsigned long long)p[13], (unsigned long long)p[14],
                  (unsigned long long)p[15], (unsigned long long)p[16], (unsigned long long)p[17],
                  uint32_t(p[18]), uint32_t(p[19]));
    }
    check(ok_28c,
          "T2.8C (2) Chimera in-bounds -> Sv39 fault(13): 0 transient data to r1/r2, 0 Tile-L0/L1D alloc");
    check(p[20] == 15 && p[21] == (VA_ARENA + 0x2000) &&
          uint32_t(h.read_mem64(PA_GDATA_RO)) == 0x87654321U,
          "T2.8D (2) Chimera in-bounds -> Sv39 RO store fault(15), backing PA untouched");
    bool ok_28e = (p[22] == 5 && p[23] == (VA_ARENA + 0x3000) && p[24] == 0 &&
                   p[25] == 0 && p[26] == 0 && p[27] == 0 && p[28] == 0 &&
                   uint32_t(p[29]) == 0xCAFE0001U && uint32_t(p[30]) == 0xBEEF0002U);
    if (!ok_28e) {
      std::printf("  [DBG T2.8E] cause=%llu tval=%llx war=%llu l0h=%llu l0m=%llu l1h=%llu l1m=%llu r1=%08x r2=%08x\n",
                  (unsigned long long)p[22], (unsigned long long)p[23], (unsigned long long)p[24],
                  (unsigned long long)p[25], (unsigned long long)p[26], (unsigned long long)p[27],
                  (unsigned long long)p[28], uint32_t(p[29]), uint32_t(p[30]));
    }
    check(ok_28e,
          "T2.8E (3) Chimera -> Sv39 -> PMP deny(5): 0 bus AR, 0 Tile-L0/L1D alloc, r1/r2 canary intact");
  }
}

// ============================================================================
// Helper: Emit Chimera-Nano Signed Pack Loader into M-Mode RvAsm
// ============================================================================
static void emit_load_pack(RvAsm& m, V55Harness& h, uint64_t pa_tbl,
                           const chimera_pack_entry_t* entries, uint32_t n_entries,
                           uint32_t magic, uint32_t req_caps, uint32_t crc32c,
                           const std::string& pfx) {
  for (uint32_t i = 0; i < n_entries; ++i) {
    uint64_t cfg_a = (uint64_t(entries[i].idx) << 8) | uint64_t(entries[i].op);
    h.write_mem64(pa_tbl + i * 16ULL + 0, cfg_a);
    h.write_mem64(pa_tbl + i * 16ULL + 8, entries[i].data);
  }
  m.li64(T0, 7ULL | (0ULL << 8) | (uint64_t(req_caps) << 12));
  m.csrw(CSR_CHIM_XCMD, T0);
  m.nop(); m.nop(); m.nop(); m.nop();
  m.li64(T0, 7ULL | (1ULL << 8));
  m.csrw(CSR_CHIM_XCMD, T0);
  m.nop(); m.nop(); m.nop(); m.nop();

  m.li64(S0, pa_tbl);
  m.li64(S1, n_entries);
  m.label(pfx + "_lp");
  m.ld(T0, S0, 0); m.csrw(CSR_CHIM_CFGA, T0);
  m.ld(T1, S0, 8); m.csrw(CSR_CHIM_CFGD, T1);
  m.nop(); m.nop(); m.nop();
  m.addi(S0, S0, 16);
  m.addi(S1, S1, -1);
  m.bne(S1, X0, pfx + "_lp");

  m.li64(T0, 2ULL); m.csrw(CSR_CHIM_CFGA, T0);
  m.li64(T1, uint64_t(magic) | (uint64_t(req_caps) << 32));
  m.csrw(CSR_CHIM_CFGD, T1);
  m.nop(); m.nop(); m.nop();
  m.li64(T0, 3ULL); m.csrw(CSR_CHIM_CFGA, T0);
  m.li64(T1, uint64_t(crc32c) | (uint64_t(n_entries) << 32));
  m.csrw(CSR_CHIM_CFGD, T1);
  m.nop(); m.nop(); m.nop();
  m.li64(T0, 2ULL); m.csrw(CSR_CHIM_XCMD, T0); // VALIDATE
  m.nop(); m.nop(); m.nop(); m.nop();
  m.li64(T0, 3ULL); m.csrw(CSR_CHIM_XCMD, T0); // ACTIVATE
  m.nop(); m.nop(); m.nop(); m.nop();
}

// ============================================================================
// [P0-1] TEST_P0_1_UOC_REVOCATION:
//   Proves VIVT `u_bsram_uoc` NEVER bypasses Sv39 PTE.X=0 + SFENCE.VMA,
//   cross-ASID `satp` switch at identical VA, or PMP execute revocation
//   (both in Sv39 S-mode AND in M-mode with ZERO privilege change!).
// ============================================================================
static void test_p0_1_uoc_revocation() {
  std::printf("\n=== [P0-1] TEST_P0_1_UOC_REVOCATION (SFENCE / ASID / PMP / M-mode UOC flush) ===\n");
  V55Harness h;
  Sv39Builder pt(h, 0x40100000ULL);
  uint64_t root1 = pt.alloc_pt();
  uint64_t root2 = pt.alloc_pt();

  const uint64_t PA_GCODE_A = 0x40030000ULL;
  const uint64_t PA_GCODE_B = 0x40031000ULL;
  const uint64_t PA_GCODE_M = 0x40032000ULL;
  const uint64_t PA_PACK    = 0x40070000ULL;
  const uint64_t VA_GCODE   = 0x0000000008000000ULL;

  uint64_t pte_a_pa = pt.map_4k(root1, VA_GCODE, PA_GCODE_A, PTE_V|PTE_R|PTE_X|PTE_A);
  pt.map_4k(root2, VA_GCODE, PA_GCODE_B, PTE_V|PTE_R|PTE_X|PTE_A);

  // Tenant A: movs r0, #0x11; bx lr
  h.write_mem16(PA_GCODE_A + 0x00, 0x2011);
  h.write_mem16(PA_GCODE_A + 0x02, 0x4770);
  // Tenant B: movs r0, #0x22; bx lr
  h.write_mem16(PA_GCODE_B + 0x00, 0x2022);
  h.write_mem16(PA_GCODE_B + 0x02, 0x4770);
  // M-mode straight-line UOC latency probe (8x adds r0, #1 + bx lr -> clear warm vs cold delta!)
  for (uint32_t i = 0; i < 8; ++i) h.write_mem16(PA_GCODE_M + i * 2ULL, 0x3001);
  h.write_mem16(PA_GCODE_M + 16ULL, 0x4770);

  RvAsm m(BRAM_BASE);
  m.j("start");
  emit_m_trap_handler(m, "m_trap");

  m.label("start");
  m.li64(T0, BRAM_BASE + 4ULL); m.csrw(CSR_MTVEC, T0);
  // Allow-all PMP entry 7 baseline
  m.li64(T0, 0x003FFFFFFFFFFFFFULL); m.csrw(CSR_PMPADDR0 + 7, T0);
  m.li64(T0, 0x1FULL << 56);         m.csrw(CSR_PMPCFG0, T0);

  emit_load_pack(m, h, PA_PACK, g_chimera_thumb2_pack, THUMB2_PACK_ENTRIES,
                 THUMB2_PACK_MAGIC, THUMB2_PACK_REQ_CAPS, THUMB2_PACK_CRC32C, "p01_t2");
  for (uint32_t i = 0; i < 16; ++i) {
    m.li64(T0, (uint64_t(i) << 8) | uint64_t(g_thumb2_gsubop_tbl[i]));
    m.csrw(CSR_CHIM_GSUB, T0);
  }
  m.li64(T0, 0xFFFFFFFEULL); m.csrw(CSR_CHIM_RETSNT, T0);
  m.li64(T0, 0x20000000ULL); m.csrw(CSR_CHIM_LMBASE, T0);
  m.li64(T0, 0x1000ULL);     m.csrw(CSR_CHIM_LMLIM,  T0);
  m.li64(T0, VA_GCODE);      m.csrw(CSR_CHIM_CBASE,  T0);
  m.li64(T0, 0x1000ULL);     m.csrw(CSR_CHIM_CLIM,   T0);
  m.fence_i();

  auto set_g = [&](uint64_t idx, uint64_t val) {
    m.li64(T0, idx); m.csrw(CSR_CHIM_LOCIDX, T0);
    m.li64(T1, val); m.csrw(CSR_CHIM_LOCDAT, T1);
    m.nop(); m.nop();
  };
  auto run_guest = [&](uint64_t gpc, uint64_t mpp_bits, bool flush_uoc, const std::string& lbl) {
    set_g(0, 0x100ULL);
    set_g(14, 0xFFFFFFFFULL);
    m.li64(T0, 10000ULL); m.csrw(CSR_CHIM_WDT, T0);
    uint64_t mode = (0x12ULL << 8) | (0xFFULL << 16) | (1ULL << 28);
    if (flush_uoc) mode |= (1ULL << 24) | (1ULL << 25);
    m.li64(T0, mode); m.csrw(CSR_CHIM_MODE, T0);
    m.li64(T0, gpc);  m.csrw(CSR_MEPC, T0);
    m.li64(T0, mpp_bits | (1ULL << 13) | (1ULL << 9));
    m.csrw(CSR_MSTATUS, T0);
    m.jal(S11, "sk_" + lbl);
    m.j(lbl);
    m.label("sk_" + lbl);
    m.mret();
    m.label(lbl);
  };

  // --- 1A: Warm UOC at VA_GCODE (ASID=1) -> revoke PTE.X=0 + SFENCE.VMA (NO FENCE.I / NO guest flush!) ---
  m.li64(T0, make_satp(1, root1)); m.csrw(CSR_SATP, T0);
  m.sfence_vma(X0, X0);
  run_guest(VA_GCODE, 1ULL << 11, true, "p01_1a_warm");
  m.push_reg(A0, T6); // [0] 27
  m.push_reg(A1, T6); // [1] 0x11

  // Clear PTE.X on pte_a_pa and execute SFENCE.VMA ONLY
  m.li64(T0, pte_a_pa);
  m.li64(T1, make_pte(PA_GCODE_A, PTE_V|PTE_R|PTE_A)); // X=0!
  m.sd(T1, T0, 0);
  m.fence();
  m.sfence_vma(X0, X0);
  run_guest(VA_GCODE, 1ULL << 11, false, "p01_1a_rev");
  m.push_reg(A0, T6); // [2] 12 (EXC_INSN_PAGE)
  m.push_reg(A1, T6); // [3] VA_GCODE

  // --- 1B: Restore PTE.X, warm ASID=1 -> switch satp to ASID=2 at EXACT SAME VA_GCODE (NO SFENCE/FENCE.I!) ---
  m.li64(T0, pte_a_pa);
  m.li64(T1, make_pte(PA_GCODE_A, PTE_V|PTE_R|PTE_X|PTE_A));
  m.sd(T1, T0, 0);
  m.fence();
  m.sfence_vma(X0, X0);
  run_guest(VA_GCODE, 1ULL << 11, false, "p01_1b_a1");
  m.push_reg(A0, T6); // [4] 27
  m.push_reg(A1, T6); // [5] 0x11

  m.li64(T0, make_satp(2, root2)); m.csrw(CSR_SATP, T0); // NO sfence, NO fence.i, NO guest flush!
  run_guest(VA_GCODE, 1ULL << 11, false, "p01_1b_a2");
  m.push_reg(A0, T6); // [6] 27
  m.push_reg(A1, T6); // [7] 0x22 (Tenant B!)

  // --- 1C: M-mode (priv_change_c == 0 the ENTIRE time!) proving SFENCE, satp, AND PMP L=1 flush UOC! ---
  m.li64(T0, PA_GCODE_M); m.csrw(CSR_CHIM_CBASE, T0);
  m.li64(T0, 0x1000ULL);  m.csrw(CSR_CHIM_CLIM,  T0);
  // Cold launch -> warms UOC in M-mode
  run_guest(PA_GCODE_M, 3ULL << 11, true, "p01_m_cold");
  m.push_reg(A0, T6); // [8] 27
  m.push_reg(A1, T6); // [9] 0x108

  // Warm UOC launch (measure mcycle delta)
  m.csrr(S2, CSR_MCYCLE);
  run_guest(PA_GCODE_M, 3ULL << 11, false, "p01_m_w1");
  m.csrr(T1, CSR_MCYCLE); m.sub(S2, T1, S2);
  m.push_reg(S2, T6); // [10] cyc_warm1

  // SFENCE.VMA ONLY (M-mode -> M-mode, priv_change_c == 0!) -> UOC MUST be flushed -> slower cold decode!
  m.sfence_vma(X0, X0);
  m.csrr(S3, CSR_MCYCLE);
  run_guest(PA_GCODE_M, 3ULL << 11, false, "p01_m_sf");
  m.csrr(T1, CSR_MCYCLE); m.sub(S3, T1, S3);
  m.push_reg(S3, T6); // [11] cyc_after_sfence (> cyc_warm1!)

  // Warm UOC again
  m.csrr(S4, CSR_MCYCLE);
  run_guest(PA_GCODE_M, 3ULL << 11, false, "p01_m_w2");
  m.csrr(T1, CSR_MCYCLE); m.sub(S4, T1, S4);
  m.push_reg(S4, T6); // [12] cyc_warm2

  // satp write ONLY (M-mode -> M-mode, priv_change_c == 0!) -> UOC MUST be flushed -> slower cold decode!
  m.li64(T0, make_satp(1, root1)); m.csrw(CSR_SATP, T0);
  m.csrr(S5, CSR_MCYCLE);
  run_guest(PA_GCODE_M, 3ULL << 11, false, "p01_m_satp");
  m.csrr(T1, CSR_MCYCLE); m.sub(S5, T1, S5);
  m.push_reg(S5, T6); // [13] cyc_after_satp (> cyc_warm2!)

  // Warm UOC once more, then revoke X via locked PMP L=1, TOR, R=1, W=0, X=0 (NO FENCE.I, priv_change_c == 0!)
  run_guest(PA_GCODE_M, 3ULL << 11, false, "p01_m_w3");
  m.li64(T0, PA_GCODE_M >> 2);             m.csrw(CSR_PMPADDR0 + 0, T0);
  m.li64(T0, (PA_GCODE_M + 0x1000) >> 2);  m.csrw(CSR_PMPADDR0 + 1, T0);
  m.li64(T0, (0x89ULL << 8) | (0x1FULL << 56)); // Entry 1 = L=1, TOR, R=1, X=0!
  m.csrw(CSR_PMPCFG0, T0);
  run_guest(PA_GCODE_M, 3ULL << 11, false, "p01_m_pmp");
  m.push_reg(A0, T6); // [14] 1 (EXC_INSN_ACCESS)
  m.push_reg(A1, T6); // [15] PA_GCODE_M

  m.finish(0x0001ULL, T5, T6);
  m.resolve();
  h.load_asm(m);

  bool ok = h.run_until_done(250000ULL);
  check(ok && h.done_code == 0x0001ULL && h.pushed.size() == 16,
        "P0-1 kernel ran to completion (16 telemetry values)");
  if (h.pushed.size() == 16) {
    const auto& p = h.pushed;
    check(p[0] == 27 && uint32_t(p[1]) == 0x11U && p[2] == 12 && p[3] == VA_GCODE,
          "P0-1A Warm UOC + PTE.X=0 + SFENCE.VMA -> mcause=12 at VA_GCODE (0 stale UOC exec)");
    check(p[4] == 27 && uint32_t(p[5]) == 0x11U && p[6] == 27 && uint32_t(p[7]) == 0x22U,
          "P0-1B Warm UOC + satp ASID 1->2 at identical VA -> Tenant B 0x22 (0 cross-ASID hit)");
    std::printf("  [INFO P0-1C] M-mode (priv_change=0) cyc: warm1=%llu after_sfence=%llu warm2=%llu after_satp=%llu\n",
                (unsigned long long)p[10], (unsigned long long)p[11],
                (unsigned long long)p[12], (unsigned long long)p[13]);
    check(p[8] == 27 && uint32_t(p[9]) == 0x108U && p[11] > p[10] + 15 && p[13] > p[12] + 15,
          "P0-1C M-mode (priv_change=0): SFENCE.VMA & satp write each flush u_bsram_uoc immediately");
    check(p[14] == 1 && p[15] == PA_GCODE_M,
          "P0-1D M-mode (priv_change=0): Locked PMP L=1 X=0 flushes u_bsram_uoc -> mcause=1 at PA_GCODE_M");
  }
}

// ============================================================================
// [P0-2] TEST_P0_2_ZOMBIE_IBUF_TRAP:
//   Triggers concurrent guest store page fault (mcause=15, delegated to S-mode
//   stvec at a distinct Sv39 VA) WHILE `FE_IBUF_WAIT` is mid-refill in BOTH:
//     (A) IBUF_IC0/IBUF_RD0 with `imem_ar` ALREADY ACCEPTED (imem_lag=24) ->
//         proves clean `IBUF_ABORT_DRAIN`, zero `IMMU` corruption, zero AXI4 desync!
//     (B) IBUF_XL0 waiting on cold ITLB page walk -> proves clean `immu_cancel_o`!
// ============================================================================
static void test_p0_2_zombie_ibuf_trap() {
  std::printf("\n=== [P0-2] TEST_P0_2_ZOMBIE_IBUF_TRAP (Concurrent IBUF refill abort + stvec IMMU/AXI4) ===\n");
  V55Harness h;
  Sv39Builder pt(h, 0x40100000ULL);
  uint64_t root = pt.alloc_pt();

  const uint64_t PA_GCODE    = 0x40030000ULL;
  const uint64_t PA_GCODE2   = 0x40031000ULL;
  const uint64_t PA_STVEC    = 0x40032000ULL;
  const uint64_t PA_GDATA_OK = 0x40040000ULL;
  const uint64_t PA_GDATA_RO = 0x40041000ULL;
  const uint64_t PA_PACK     = 0x40070000ULL;

  const uint64_t VA_GCODE    = 0x0000000010000000ULL;
  const uint64_t VA_GCODE2   = 0x0000000010001000ULL;
  const uint64_t VA_STVEC    = 0x0000000010020000ULL;
  const uint64_t VA_ARENA    = 0x0000000020000000ULL;

  pt.map_4k(root, VA_GCODE,           PA_GCODE,    PTE_V|PTE_R|PTE_X|PTE_A);
  pt.map_4k(root, VA_GCODE2,          PA_GCODE2,   PTE_V|PTE_R|PTE_X|PTE_A);
  pt.map_4k(root, VA_STVEC,           PA_STVEC,    PTE_V|PTE_R|PTE_X|PTE_A);
  pt.map_4k(root, VA_ARENA + 0x0000,  PA_GDATA_OK, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D);
  pt.map_4k(root, VA_ARENA + 0x2000,  PA_GDATA_RO, PTE_V|PTE_R|PTE_A|PTE_D); // W=0!

  // Case A guest code at VA_GCODE + 0x000:
  //   +0x000: str r1, [r0, #0]  (0x6001) -> cold DTLB walk (~12 cyc) -> mcause=15!
  //   +0x002: b +0x040          (0xE01D: 0x002+4+(0x1D<<1)=0x040, same page -> ITLB HIT, cold I$ -> imem_ar!)
  //   +0x040: adds r3, #1       (0x3301)
  //   +0x042: bx lr             (0x4770)
  h.write_mem16(PA_GCODE + 0x000, 0x6001);
  h.write_mem16(PA_GCODE + 0x002, 0xE01D);
  h.write_mem16(PA_GCODE + 0x040, 0x3301);
  h.write_mem16(PA_GCODE + 0x042, 0x4770);

  // Case B guest code at VA_GCODE + 0x800:
  //   +0x800: str r1, [r0, #0]  (0x6001) -> cold DTLB walk -> mcause=15!
  //   +0x802: b +0x1000         (0xE3FD: 0x802+4+(0x3FD<<1)=0x1000 -> VA_GCODE2, COLD in ITLB -> IBUF_XL0!)
  h.write_mem16(PA_GCODE  + 0x800, 0x6001);
  h.write_mem16(PA_GCODE  + 0x802, 0xE3FD);
  h.write_mem16(PA_GCODE2 + 0x000, 0x3301);
  h.write_mem16(PA_GCODE2 + 0x002, 0x4770);

  // Clean follow-on guest at VA_GCODE + 0x100: movs r0, #0x77; bx lr
  h.write_mem16(PA_GCODE + 0x100, 0x2077);
  h.write_mem16(PA_GCODE + 0x102, 0x4770);

  // S-mode trap handler at VA_STVEC (backed by PA_STVEC):
  //   Captures scause -> s2, stval -> s3, sepc -> s4, unique sentinel -> s5, then ECALL (mcause=9 -> M-mode)!
  RvAsm st(VA_STVEC);
  st.csrr(S2, CSR_SCAUSE);
  st.csrr(S3, CSR_STVAL);
  st.csrr(S4, CSR_SEPC);
  st.li64(S5, 0x57EC1234ULL);
  st.ecall();
  st.resolve();
  for (size_t i = 0; i < st.code.size(); ++i) h.write_mem32(PA_STVEC + i * 4ULL, st.code[i]);

  RvAsm m(BRAM_BASE);
  m.j("start");
  emit_m_trap_handler(m, "m_trap");

  m.label("start");
  m.li64(T0, BRAM_BASE + 4ULL); m.csrw(CSR_MTVEC, T0);
  m.li64(T0, 0x003FFFFFFFFFFFFFULL); m.csrw(CSR_PMPADDR0 + 7, T0);
  m.li64(T0, 0x1FULL << 56);         m.csrw(CSR_PMPCFG0, T0);

  emit_load_pack(m, h, PA_PACK, g_chimera_thumb2_pack, THUMB2_PACK_ENTRIES,
                 THUMB2_PACK_MAGIC, THUMB2_PACK_REQ_CAPS, THUMB2_PACK_CRC32C, "p02_t2");
  for (uint32_t i = 0; i < 16; ++i) {
    m.li64(T0, (uint64_t(i) << 8) | uint64_t(g_thumb2_gsubop_tbl[i]));
    m.csrw(CSR_CHIM_GSUB, T0);
  }
  m.li64(T0, 0xFFFFFFFEULL); m.csrw(CSR_CHIM_RETSNT, T0);
  m.li64(T0, VA_ARENA);      m.csrw(CSR_CHIM_LMBASE, T0);
  m.li64(T0, 0x4000ULL);     m.csrw(CSR_CHIM_LMLIM,  T0);
  m.li64(T0, VA_GCODE);      m.csrw(CSR_CHIM_CBASE,  T0);
  m.li64(T0, 0x2000ULL);     m.csrw(CSR_CHIM_CLIM,   T0);

  // Delegate Store Page Fault (mcause=15) to S-mode stvec = VA_STVEC!
  m.li64(T0, 1ULL << 15); m.csrw(CSR_MEDELEG, T0);
  m.li64(T0, VA_STVEC);   m.csrw(CSR_STVEC,   T0);
  m.li64(T0, make_satp(1, root)); m.csrw(CSR_SATP, T0);
  m.sfence_vma(X0, X0);
  m.fence_i();

  auto launch_s = [&](uint64_t gpc, uint64_t r0_val, const std::string& lbl) {
    m.li64(T0, 0ULL);          m.csrw(CSR_CHIM_LOCIDX, T0);
    m.li64(T1, r0_val);        m.csrw(CSR_CHIM_LOCDAT, T1); m.nop(); m.nop();
    m.li64(T0, 1ULL);          m.csrw(CSR_CHIM_LOCIDX, T0);
    m.li64(T1, 0xDEAD0001ULL); m.csrw(CSR_CHIM_LOCDAT, T1); m.nop(); m.nop();
    m.li64(T0, 14ULL);         m.csrw(CSR_CHIM_LOCIDX, T0);
    m.li64(T1, 0xFFFFFFFFULL); m.csrw(CSR_CHIM_LOCDAT, T1); m.nop(); m.nop();
    m.li64(T0, 10000ULL); m.csrw(CSR_CHIM_WDT, T0);
    uint64_t mode = (0x12ULL << 8) | (0xFFULL << 16) | (1ULL << 24) | (1ULL << 25) | (1ULL << 28);
    m.li64(T0, mode); m.csrw(CSR_CHIM_MODE, T0);
    m.li64(T0, gpc);  m.csrw(CSR_MEPC, T0);
    m.li64(T0, (1ULL << 11) | (1ULL << 13) | (1ULL << 9)); // MPP=S
    m.csrw(CSR_MSTATUS, T0);
    m.mv(S2, X0); m.mv(S3, X0); m.mv(S4, X0); m.mv(S5, X0);
    m.jal(S11, "sk_" + lbl);
    m.j(lbl);
    m.label("sk_" + lbl);
    m.mret();
    m.label(lbl);
  };

  // --- Case A: imem_lag = 24 -> IBUF in-flight imem_ar when guest store traps mcause=15 -> stvec! ---
  m.li64(T0, REG_IMEM_LAG); m.li64(T1, 24ULL); m.sd(T1, T0, 0);
  m.sfence_vma(X0, X0);
  m.fence_i();
  launch_s(VA_GCODE + 0x000, 0x2000ULL, "p02_a");
  m.push_reg(A0, T6); // [0] 9 (S-mode ECALL from stvec!)
  m.push_reg(S2, T6); // [1] scause == 15
  m.push_reg(S3, T6); // [2] stval  == VA_ARENA + 0x2000
  m.push_reg(S4, T6); // [3] sepc   == VA_GCODE + 0x000
  m.push_reg(S5, T6); // [4] 0x57EC1234

  // --- Case B: Cold ITLB walk on VA_GCODE2 (imem_lag = 16) -> IBUF in IBUF_XL0 when store traps -> stvec! ---
  m.li64(T0, REG_IMEM_LAG); m.li64(T1, 16ULL); m.sd(T1, T0, 0);
  m.sfence_vma(X0, X0);
  m.fence_i();
  launch_s(VA_GCODE + 0x800, 0x2000ULL, "p02_b");
  m.push_reg(A0, T6); // [5] 9
  m.push_reg(S2, T6); // [6] scause == 15
  m.push_reg(S3, T6); // [7] stval  == VA_ARENA + 0x2000
  m.push_reg(S4, T6); // [8] sepc   == VA_GCODE + 0x800
  m.push_reg(S5, T6); // [9] 0x57EC1234

  // --- Case C: Follow-on valid guest launch + AXI4 imem protocol health check ---
  m.li64(T0, REG_IMEM_LAG); m.sd(X0, T0, 0);
  launch_s(VA_GCODE + 0x100, 0x0000ULL, "p02_c");
  m.push_reg(A0, T6); // [10] 27 (EXC_CHIM_GUEST_RET)
  m.push_reg(A1, T6); // [11] 0x77
  m.li64(T0, REG_IMEM_PROTO); m.ld(T1, T0, 0);
  m.push_reg(T1, T6); // [12] 1 (zero AXI4 AR protocol violation!)

  m.finish(0x0002ULL, T5, T6);
  m.resolve();
  h.load_asm(m);

  bool ok = h.run_until_done(250000ULL);
  check(ok && h.done_code == 0x0002ULL && h.pushed.size() == 13,
        "P0-2 kernel ran to completion (13 telemetry values)");
  if (h.pushed.size() == 13) {
    const auto& p = h.pushed;
    check(p[0] == 9 && p[1] == 15 && p[2] == (VA_ARENA + 0x2000) &&
          p[3] == VA_GCODE && p[4] == 0x57EC1234ULL,
          "P0-2A Concurrent guest store fault during active IBUF imem_ar -> stvec clean (IBUF_ABORT_DRAIN)");
    check(p[5] == 9 && p[6] == 15 && p[7] == (VA_ARENA + 0x2000) &&
          p[8] == (VA_GCODE + 0x800) && p[9] == 0x57EC1234ULL,
          "P0-2B Concurrent guest store fault during cold IBUF_XL0 walk -> stvec clean (immu_cancel_o)");
    check(p[10] == 27 && uint32_t(p[11]) == 0x77U && p[12] == 1ULL,
          "P0-2C Post-abort guest fetch & imem AXI4 protocol integrity 100% clean");
  }
}

// ============================================================================
// [P0-3] TEST_P0_3_ASIC_BOOTROM_REDIR:
//   Executes mispredicted short forward branches & JALR redirects inside
//   Stage-0 BootROM (0x8000_0000..0x8000_3FFF) whose targets land 8B/12B/16B/24B
//   behind sequential lookahead under ASIC_PIPE_OPT=1 (-DICS55_POISON_INIT).
//   Hashes 6 consecutive distinct instructions across 3 doublewords at each target!
// ============================================================================
static void test_p0_3_asic_bootrom_redir() {
  std::printf("\n=== [P0-3] TEST_P0_3_ASIC_BOOTROM_REDIR (Stage-0 BootROM EX Redirects under ASIC_PIPE_OPT=1) ===\n");
  V55Harness h;
  RvAsm a(BRAM_BASE);

  // Wait for deterministic 1024-cycle BPU POR scrub so BPU + sequential lookahead are fully active!
  a.li64(T1, 1100ULL);
  a.label("wait_por");
  a.csrr(T0, CSR_MCYCLE);
  a.blt(T0, T1, "wait_por");

  a.addi(T0, X0, 1); // T0 = 1 (taken condition; BPU cold -> predicts NT -> EX redirect!)
  auto emit_hash_block = [&](const std::string& lbl, uint64_t seed, uint64_t& gold_out) {
    a.label(lbl);
    uint64_t g = 0;
    for (int k = 0; k < 6; ++k) {
      uint32_t nib = uint32_t((seed + k * 3U) & 0xFU);
      a.slli(S0, S0, 4);
      a.ori(S0, S0, int32_t(nib));
      g = (g << 4) | nib;
    }
    gold_out = g;
  };

  uint64_t exp0 = 0, exp1 = 0, exp2 = 0, exp3 = 0, exp4 = 0;

  // Case 0: Forward mispredicted BNE landing at +8B (2 instructions ahead = 1 doubleword!)
  a.mv(S0, X0);
  // Align branch to 8B boundary (word 0)
  if ((a.pc() & 7ULL) != 0ULL) a.nop();
  a.bne(T0, X0, "t_fwd8");
  a.addi(S0, S0, 0x7FF); // fallthrough poison (must NOT execute!)
  emit_hash_block("t_fwd8", 1, exp0);
  a.push_reg(S0, T6); // [0]

  // Case 1: Forward mispredicted BNE landing at +12B (misaligned +4 word!)
  a.mv(S0, X0);
  if ((a.pc() & 7ULL) != 0ULL) a.nop();
  a.bne(T0, X0, "t_fwd12");
  a.addi(S0, S0, 0x7FF);
  a.addi(S0, S0, 0x7FF);
  emit_hash_block("t_fwd12", 2, exp1);
  a.push_reg(S0, T6); // [1]

  // Case 2: Forward mispredicted BNE landing at +16B (2 doublewords!)
  a.mv(S0, X0);
  if ((a.pc() & 7ULL) != 0ULL) a.nop();
  a.bne(T0, X0, "t_fwd16");
  a.addi(S0, S0, 0x7FF);
  a.addi(S0, S0, 0x7FF);
  a.addi(S0, S0, 0x7FF);
  emit_hash_block("t_fwd16", 5, exp2);
  a.push_reg(S0, T6); // [2]

  // Case 3: Forward mispredicted BNE landing at +24B (3 doublewords!)
  a.mv(S0, X0);
  if ((a.pc() & 7ULL) != 0ULL) a.nop();
  a.bne(T0, X0, "t_fwd24");
  for (int i = 0; i < 5; ++i) a.addi(S0, S0, 0x7FF);
  emit_hash_block("t_fwd24", 7, exp3);
  a.push_reg(S0, T6); // [3]

  // Case 4: Cold indirect JALR landing +8B ahead (forces EX redirect right behind sequential lookahead!)
  a.mv(S0, X0);
  // Pre-compute target address = pc(jalr) + 8
  uint64_t jalr_tgt = 0;
  // Reserve space with known offset: li64 uses 2 instructions for 0x8000xxxx? Use auipc-free known addr:
  // Emit a small fixed sequence: compute addr using jal(T2, next)+addi!
  a.jal(T2, "p03_getpc");
  a.label("p03_getpc");
  // After p03_getpc: addi T2, T2, 16; jalr X0, T2, 0; addi poison; addi poison; t_jalr:
  if ((a.pc() & 7ULL) != 0ULL) a.nop();
  a.jal(T2, "p03_base");
  a.label("p03_base");
  // p03_base + 0: addi T2, T2, 12
  // p03_base + 4: jalr X0, T2, 0
  // p03_base + 8: addi S0, S0, 0x7FF (poison)
  // p03_base + 12: t_jalr!
  a.addi(T2, T2, 12);
  a.jalr(X0, T2, 0);
  a.addi(S0, S0, 0x7FF);
  emit_hash_block("t_jalr", 9, exp4);
  a.push_reg(S0, T6); // [4]
  (void)jalr_tgt;

  a.finish(0x0003ULL, T5, T6);
  a.resolve();
  h.load_asm(a);

  bool ok = h.run_until_done(100000ULL);
  check(ok && h.done_code == 0x0003ULL && h.pushed.size() == 5,
        "P0-3 BootROM redirect kernel ran to completion (5 telemetry hashes)");
  if (h.pushed.size() == 5) {
    const auto& p = h.pushed;
    bool all_ok = (p[0] == exp0 && p[1] == exp1 && p[2] == exp2 && p[3] == exp3 && p[4] == exp4);
    if (!all_ok) {
      std::printf("  [DBG P0-3] got={%llx,%llx,%llx,%llx,%llx} exp={%llx,%llx,%llx,%llx,%llx}\n",
                  (unsigned long long)p[0], (unsigned long long)p[1], (unsigned long long)p[2],
                  (unsigned long long)p[3], (unsigned long long)p[4],
                  (unsigned long long)exp0, (unsigned long long)exp1, (unsigned long long)exp2,
                  (unsigned long long)exp3, (unsigned long long)exp4);
    }
    check(all_ok,
          "P0-3A All 5 Stage-0 BootROM EX redirects (+8B/+12B/+16B/+24B BNE & JALR) bit-exact under ASIC_PIPE_OPT=1");
  }
}

// ============================================================================
// [P1-1] TEST_P1_1_SATP_WRITE_FLUSH_IBUF:
//   Proves combinational `satp_write_o` commit pulse flushes `IBUF` AND clears
//   LR/SC reservation synchronously on `csrw satp`:
//     (A) Sv39 -> Sv39 ASID switch at non-is_npipe_pa VA 0x0800_0FF8 (IBUF holds +0xFFC!)
//     (B) Sv39 -> Bare (`csrw satp, x0`) at non-is_npipe_pa VA 0x0800_2000 (0 stale IBUF exec!)
//     (C) LR.D -> `csrw satp` -> SC.D fails (`rd != 0`) proving `host_rsv_clr_q`!
// ============================================================================
static void test_p1_1_satp_write_flush_ibuf() {
  std::printf("\n=== [P1-1] TEST_P1_1_SATP_WRITE_FLUSH_IBUF (csrw satp IBUF flush & LR/SC clear) ===\n");
  V55Harness h;
  Sv39Builder pt(h, 0x40100000ULL);
  uint64_t root1 = pt.alloc_pt();
  uint64_t root2 = pt.alloc_pt();

  const uint64_t PA_SW1   = 0x40030000ULL;
  const uint64_t PA_SW2   = 0x40031000ULL;
  const uint64_t PA_SW2_P = 0x40032000ULL;
  const uint64_t PA_BARE  = 0x40033000ULL;
  const uint64_t PA_LRSC  = 0x40034000ULL;
  const uint64_t PA_DATA  = 0x40035000ULL;

  // All VAs are 0x0800_xxxx (NOT is_npipe_pa -> forces IBUF execution!)
  const uint64_t VA_SW    = 0x0000000008000000ULL;
  const uint64_t VA_SW_P  = 0x0000000008001000ULL;
  const uint64_t VA_BARE  = 0x0000000008002000ULL;
  const uint64_t VA_LRSC  = 0x0000000008004000ULL;
  const uint64_t VA_DATA  = 0x0000000008005000ULL;

  pt.map_4k(root1, VA_SW,   PA_SW1,   PTE_V|PTE_R|PTE_X|PTE_A);
  pt.map_4k(root2, VA_SW,   PA_SW2,   PTE_V|PTE_R|PTE_X|PTE_A);
  pt.map_4k(root2, VA_SW_P, PA_SW2_P, PTE_V|PTE_R|PTE_X|PTE_A);
  pt.map_4k(root1, VA_BARE, PA_BARE,  PTE_V|PTE_R|PTE_X|PTE_A);
  pt.map_4k(root1, VA_LRSC, PA_LRSC,  PTE_V|PTE_R|PTE_X|PTE_A);
  pt.map_4k(root2, VA_LRSC, PA_LRSC,  PTE_V|PTE_R|PTE_X|PTE_A);
  pt.map_4k(root1, VA_DATA, PA_DATA,  PTE_V|PTE_R|PTE_W|PTE_A|PTE_D);
  pt.map_4k(root2, VA_DATA, PA_DATA,  PTE_V|PTE_R|PTE_W|PTE_A|PTE_D);

  h.write_mem64(PA_DATA, 0x1122334455667788ULL);

  // Code A1 at PA_SW1 + 0xFF8: csrw satp, s1; addi a4, x0, 0x7AD (POISON!); ecall
  {
    RvAsm c(VA_SW + 0xFF8);
    c.csrw(CSR_SATP, S1);
    c.addi(A4, X0, 0x7AD); // Poison if stale IBUF executes PA_SW1+0xFFC!
    c.resolve();
    h.write_mem32(PA_SW1 + 0xFF8, c.code[0]);
    h.write_mem32(PA_SW1 + 0xFFC, c.code[1]);
  }
  // Code A2 at PA_SW2 + 0xFFC: addi a4, x0, 0x222 -> falls into VA_SW_P (PA_SW2_P+0): ecall
  {
    RvAsm c(VA_SW + 0xFFC);
    c.addi(A4, X0, 0x222);
    c.resolve();
    h.write_mem32(PA_SW2 + 0xFFC, c.code[0]);
    RvAsm p(VA_SW_P);
    p.ecall();
    p.resolve();
    h.write_mem32(PA_SW2_P + 0x000, p.code[0]);
  }
  // Code B at PA_BARE + 0x000: csrw satp, x0; addi a5, x0, 0x7AD (POISON!); ecall
  {
    RvAsm c(VA_BARE);
    c.csrw(CSR_SATP, X0);
    c.addi(A5, X0, 0x7AD); // Poison if stale IBUF executes PA_BARE+0x004 after satp=0!
    c.ecall();
    c.resolve();
    for (size_t i = 0; i < c.code.size(); ++i) h.write_mem32(PA_BARE + i * 4ULL, c.code[i]);
  }
  // Code C at PA_LRSC + 0x000: lr.d t0, (s2); csrw satp, s1; sc.d a6, t1, (s2); ecall
  {
    RvAsm c(VA_LRSC);
    c.lr_d(T0, S2);
    c.csrw(CSR_SATP, S1);
    c.sc_d(A6, T1, S2);
    c.ecall();
    c.resolve();
    for (size_t i = 0; i < c.code.size(); ++i) h.write_mem32(PA_LRSC + i * 4ULL, c.code[i]);
  }

  RvAsm m(BRAM_BASE);
  m.j("start");
  emit_m_trap_handler(m, "m_trap");

  m.label("start");
  m.li64(T0, BRAM_BASE + 4ULL); m.csrw(CSR_MTVEC, T0);
  m.li64(T0, 0x003FFFFFFFFFFFFFULL); m.csrw(CSR_PMPADDR0 + 7, T0);
  m.li64(T0, 0x1FULL << 56);         m.csrw(CSR_PMPCFG0, T0);

  auto run_s = [&](uint64_t pc_va, const std::string& lbl) {
    m.li64(T0, pc_va); m.csrw(CSR_MEPC, T0);
    m.li64(T0, (1ULL << 11)); // MPP=S
    m.csrw(CSR_MSTATUS, T0);
    m.jal(S11, "sk_" + lbl);
    m.j(lbl);
    m.label("sk_" + lbl);
    m.mret();
    m.label(lbl);
  };

  // --- 1A: ASID switch at VA_SW + 0xFF8 ---
  m.li64(T0, make_satp(1, root1)); m.csrw(CSR_SATP, T0);
  m.sfence_vma(X0, X0);
  m.li64(S1, make_satp(2, root2));
  m.mv(A4, X0);
  run_s(VA_SW + 0xFF8, "p11_a");
  m.push_reg(A0, T6); // [0] 9 (S-ECALL)
  m.push_reg(A4, T6); // [1] 0x222 (NOT 0x7AD!)

  // --- 1B: Sv39 -> Bare (`csrw satp, x0`) at non-is_npipe_pa VA_BARE ---
  m.li64(T0, make_satp(1, root1)); m.csrw(CSR_SATP, T0);
  m.sfence_vma(X0, X0);
  m.li64(A5, 0x111ULL);
  run_s(VA_BARE, "p11_b");
  m.push_reg(A0, T6); // [2] 1 (EXC_INSN_ACCESS at Bare 0x0800_2004!)
  m.push_reg(A2, T6); // [3] mepc == VA_BARE + 4
  m.push_reg(A5, T6); // [4] 0x111 (poison NOT executed!)

  // --- 1C: LR.D -> csrw satp -> SC.D must fail! ---
  m.li64(T0, make_satp(1, root1)); m.csrw(CSR_SATP, T0);
  m.sfence_vma(X0, X0);
  m.li64(S1, make_satp(2, root2));
  m.li64(S2, VA_DATA);
  m.li64(T1, 0xBAD0BAD0BAD0BAD0ULL);
  m.mv(A6, X0);
  run_s(VA_LRSC, "p11_c");
  m.push_reg(A0, T6); // [5] 9 (S-ECALL)
  m.push_reg(A6, T6); // [6] != 0 (SC.D failed!)

  m.finish(0x0011ULL, T5, T6);
  m.resolve();
  h.load_asm(m);

  bool ok = h.run_until_done(150000ULL);
  check(ok && h.done_code == 0x0011ULL && h.pushed.size() == 7,
        "P1-1 kernel ran to completion (7 telemetry values)");
  if (h.pushed.size() == 7) {
    const auto& p = h.pushed;
    check(p[0] == 9 && p[1] == 0x222ULL,
          "P1-1A Sv39 ASID switch at 0x0800_0FF8 flushes IBUF synchronously (+0xFFC executes ASID 2!)");
    check(p[2] == 1 && p[3] == (VA_BARE + 4) && p[4] == 0x111ULL,
          "P1-1B Sv39->Bare (csrw satp, x0) at non-npipe VA flushes IBUF (0 stale +4 exec, mcause=1)");
    check(p[5] == 9 && p[6] != 0ULL && h.read_mem64(PA_DATA) == 0x1122334455667788ULL,
          "P1-1C LR.D -> csrw satp -> SC.D fails cleanly (host_rsv_clr_q synchronous clear)");
  }
}

// ============================================================================
// [P1-2] TEST_P1_2_GUEST_PAGE_BOUNDARY_AND_NA4_PMP:
//   (A) 16-bit Thumb-2 op at 0x...FFE when next 4 KiB page is UNMAPPED -> NO false fault!
//   (B) 32-bit Thumb-2 op at 0x...FFE crossing into UNMAPPED 0x...000 -> mcause=12, mtval=0x...000!
//   (C) 4B NA4 PMP deny on [+4..+7]: 16-bit op at +2 OK, 32-bit op at +2 -> mcause=1, mtval=+4!
//   (D) 1-byte Wasm op at 0x...FFF when next page UNMAPPED -> NO false fault; 2-byte op at 0x...FFF -> mcause=12, mtval=0x...000!
// ============================================================================
static void test_p1_2_guest_page_boundary_and_na4_pmp() {
  std::printf("\n=== [P1-2] TEST_P1_2_GUEST_PAGE_BOUNDARY_AND_NA4_PMP (Page boundary + NA4 PMP + exact tval) ===\n");
  V55Harness h;
  Sv39Builder pt(h, 0x40100000ULL);
  uint64_t root = pt.alloc_pt();

  const uint64_t PA_P0       = 0x40030000ULL;
  const uint64_t PA_ARENA    = 0x40040000ULL;
  const uint64_t PA_PACK_T2  = 0x40070000ULL;
  const uint64_t PA_PACK_W   = 0x40074000ULL;

  const uint64_t VA_P0       = 0x0000000010000000ULL; // Mapped RX; VA_P0 + 0x1000 intentionally UNMAPPED!
  const uint64_t VA_ARENA    = 0x0000000020000000ULL;

  pt.map_4k(root, VA_P0,    PA_P0,    PTE_V|PTE_R|PTE_X|PTE_A);
  pt.map_4k(root, VA_ARENA, PA_ARENA, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D);

  // Initial guest bytes at PA_P0:
  //   +0xFFE: 16-bit bx lr (0x4770)
  //   +0x102: 16-bit bx lr (0x4770) -- [+0x104..+0x107] will be NA4 PMP denied!
  //   +0x202: 32-bit MOVW r0, #0x99 (0xF240 at +0x202, 0x0099 at +0x204) -- [+0x204..+0x207] NA4 PMP denied!
  h.write_mem16(PA_P0 + 0xFFE, 0x4770);
  h.write_mem16(PA_P0 + 0x102, 0x4770);
  h.write_mem16(PA_P0 + 0x202, 0xF240);
  h.write_mem16(PA_P0 + 0x204, 0x0099);

  RvAsm m(BRAM_BASE);
  m.j("start");
  emit_m_trap_handler(m, "m_trap");

  m.label("start");
  m.li64(T0, BRAM_BASE + 4ULL); m.csrw(CSR_MTVEC, T0);

  // PMP: Entry 0 = NA4 NONE at PA_P0 + 0x104; Entry 1 = NA4 NONE at PA_P0 + 0x204; Entry 7 = NAPOT all RWX
  m.li64(T0, (PA_P0 + 0x104) >> 2);  m.csrw(CSR_PMPADDR0 + 0, T0);
  m.li64(T0, (PA_P0 + 0x204) >> 2);  m.csrw(CSR_PMPADDR0 + 1, T0);
  m.li64(T0, 0x003FFFFFFFFFFFFFULL); m.csrw(CSR_PMPADDR0 + 7, T0);
  m.li64(T0, 0x10ULL | (0x10ULL << 8) | (0x1FULL << 56)); // Entry 0/1 = NA4 NONE, Entry 7 = NAPOT RWX
  m.csrw(CSR_PMPCFG0, T0);

  emit_load_pack(m, h, PA_PACK_T2, g_chimera_thumb2_pack, THUMB2_PACK_ENTRIES,
                 THUMB2_PACK_MAGIC, THUMB2_PACK_REQ_CAPS, THUMB2_PACK_CRC32C, "p12_t2");
  for (uint32_t i = 0; i < 16; ++i) {
    m.li64(T0, (uint64_t(i) << 8) | uint64_t(g_thumb2_gsubop_tbl[i]));
    m.csrw(CSR_CHIM_GSUB, T0);
  }
  m.li64(T0, 0xFFFFFFFEULL); m.csrw(CSR_CHIM_RETSNT, T0);
  m.li64(T0, VA_ARENA);      m.csrw(CSR_CHIM_LMBASE, T0);
  m.li64(T0, 0x1000ULL);     m.csrw(CSR_CHIM_LMLIM,  T0);
  m.li64(T0, VA_P0);         m.csrw(CSR_CHIM_CBASE,  T0);
  m.li64(T0, 0x2000ULL);     m.csrw(CSR_CHIM_CLIM,   T0); // Allows crossing into unmapped VA_P0+0x1000!
  m.li64(T0, make_satp(1, root)); m.csrw(CSR_SATP, T0);
  m.sfence_vma(X0, X0);
  m.fence_i();

  auto launch_t2 = [&](uint64_t gpc, uint64_t r0_val, const std::string& lbl) {
    m.li64(T0, 0ULL);          m.csrw(CSR_CHIM_LOCIDX, T0);
    m.li64(T1, r0_val);        m.csrw(CSR_CHIM_LOCDAT, T1); m.nop(); m.nop();
    m.li64(T0, 14ULL);         m.csrw(CSR_CHIM_LOCIDX, T0);
    m.li64(T1, 0xFFFFFFFFULL); m.csrw(CSR_CHIM_LOCDAT, T1); m.nop(); m.nop();
    m.li64(T0, 10000ULL); m.csrw(CSR_CHIM_WDT, T0);
    uint64_t mode = (0x12ULL << 8) | (0xFFULL << 16) | (1ULL << 24) | (1ULL << 25) | (1ULL << 28);
    m.li64(T0, mode); m.csrw(CSR_CHIM_MODE, T0);
    m.li64(T0, gpc);  m.csrw(CSR_MEPC, T0);
    m.li64(T0, (1ULL << 11) | (1ULL << 13) | (1ULL << 9)); // MPP=S
    m.csrw(CSR_MSTATUS, T0);
    m.jal(S11, "sk_" + lbl);
    m.j(lbl);
    m.label("sk_" + lbl);
    m.mret();
    m.label(lbl);
  };

  // --- 2A: 16-bit Thumb-2 op (`bx lr`) at VA_P0 + 0xFFE (next page UNMAPPED) -> MUST NOT FAULT! ---
  launch_t2(VA_P0 + 0xFFE, 0x1234ULL, "p12_2a");
  m.push_reg(A0, T6); // [0] 27
  m.push_reg(A1, T6); // [1] 0x1234

  // --- 2B: Overwrite PA_P0 + 0xFFE with 32-bit Thumb-2 `MOVW r0, #0x42` (0xF240) -> MUST FAULT at VA_P0+0x1000! ---
  m.li64(T0, PA_P0 + 0xFFC);
  m.li64(T1, 0xF2400000ULL); // +0xFFC = 0x0000, +0xFFE = 0xF240!
  m.sw(T1, T0, 0);
  m.fence();
  m.fence_i();
  launch_t2(VA_P0 + 0xFFE, 0x9999ULL, "p12_2b");
  m.push_reg(A0, T6); // [2] 12 (EXC_INSN_PAGE)
  m.push_reg(A1, T6); // [3] VA_P0 + 0x1000 (EXACT upper page VA!)

  // --- 2C: 4B NA4 PMP deny on [+4..+7]: 16-bit at +0x102 OK; 32-bit at +0x202 -> mcause=1, mtval=+0x204! ---
  launch_t2(VA_P0 + 0x102, 0x5678ULL, "p12_2c_ok");
  m.push_reg(A0, T6); // [4] 27
  m.push_reg(A1, T6); // [5] 0x5678

  launch_t2(VA_P0 + 0x202, 0xAAAAULL, "p12_2c_deny");
  m.push_reg(A0, T6); // [6] 1 (EXC_INSN_ACCESS)
  m.push_reg(A1, T6); // [7] VA_P0 + 0x204 (EXACT denied NA4 granule VA!)

  // --- 2D: Switch to Wasm pack: 1-byte Wasm op at 0xFFF OK; 2-byte Wasm op at 0xFFF -> mcause=12, mtval=0x1000! ---
  emit_load_pack(m, h, PA_PACK_W, g_chimera_wasm_pack, CHIMERA_PACK_ENTRIES,
                 CHIMERA_PACK_MAGIC, CHIMERA_PACK_REQ_CAPS, CHIMERA_PACK_CRC32C, "p12_w");
  m.li64(T0, 0ULL);      m.csrw(CSR_CHIM_VLOC,     T0);
  m.li64(T0, VA_ARENA);  m.csrw(CSR_CHIM_DTBLB,    T0);
  m.li64(T0, 0x1000ULL); m.csrw(CSR_CHIM_DTBLL,    T0);
  m.li64(T0, (1ULL << 63) | (0x1000ULL << 16)); m.csrw(CSR_CHIM_GUARD, T0);

  // Write Wasm bytes at PA_P0 + 0xFFC..0xFFF: {0x01(nop), 0x41(i32.const), 0x2A(42), 0x0B(end)}
  m.li64(T0, PA_P0 + 0xFFC);
  m.li64(T1, 0x0B2A4101ULL); // +0xFFD=0x41, +0xFFE=0x2A, +0xFFF=0x0B!
  m.sw(T1, T0, 0);
  m.fence();
  m.fence_i();

  auto launch_wasm = [&](uint64_t gpc, const std::string& lbl) {
    m.li64(T0, 10000ULL); m.csrw(CSR_CHIM_WDT, T0);
    uint64_t wmode = (3ULL << 8) | (uint64_t(CHIMERA_COND_POP_OP) << 16) | (1ULL << 24) | (1ULL << 25);
    m.li64(T0, wmode); m.csrw(CSR_CHIM_MODE, T0);
    m.li64(T0, gpc);   m.csrw(CSR_MEPC, T0);
    m.li64(T0, (1ULL << 11) | (1ULL << 13) | (1ULL << 9)); // MPP=S
    m.csrw(CSR_MSTATUS, T0);
    m.jal(S11, "sk_" + lbl);
    m.j(lbl);
    m.label("sk_" + lbl);
    m.mret();
    m.label(lbl);
  };

  launch_wasm(VA_P0 + 0xFFD, "p12_2d_ok");
  m.push_reg(A0, T6); // [8] 27
  m.push_reg(A1, T6); // [9] 42 (0x2A)

  // Overwrite +0xFFF with 0x41 (`i32.const`, 2-byte op spanning [0xFFF..0x1000] into UNMAPPED page!)
  m.li64(T0, PA_P0 + 0xFFC);
  m.li64(T1, 0x412A4101ULL); // +0xFFF = 0x41!
  m.sw(T1, T0, 0);
  m.fence();
  m.fence_i();
  launch_wasm(VA_P0 + 0xFFF, "p12_2d_flt");
  m.push_reg(A0, T6); // [10] 12 (EXC_INSN_PAGE)
  m.push_reg(A1, T6); // [11] VA_P0 + 0x1000

  m.finish(0x0012ULL, T5, T6);
  m.resolve();
  h.load_asm(m);

  bool ok = h.run_until_done(250000ULL);
  check(ok && h.done_code == 0x0012ULL && h.pushed.size() == 12,
        "P1-2 kernel ran to completion (12 telemetry values)");
  if (h.pushed.size() == 12) {
    const auto& p = h.pushed;
    check(p[0] == 27 && uint32_t(p[1]) == 0x1234U,
          "P1-2A 16-bit Thumb-2 op at 0x...FFE (next page UNMAPPED) executes cleanly with 0 false fault");
    check(p[2] == 12 && p[3] == (VA_P0 + 0x1000),
          "P1-2B 32-bit Thumb-2 op at 0x...FFE crossing into unmapped 0x...000 -> mcause=12, exact mtval=0x...000");
    check(p[4] == 27 && uint32_t(p[5]) == 0x5678U && p[6] == 1 && p[7] == (VA_P0 + 0x204),
          "P1-2C 4B NA4 PMP deny [+4..+7]: 16-bit at +2 OK; 32-bit at +2 -> mcause=1, exact mtval=+4");
    check(p[8] == 27 && uint32_t(p[9]) == 42U && p[10] == 12 && p[11] == (VA_P0 + 0x1000),
          "P1-2D 1-byte Wasm op at 0x...FFF (next page UNMAPPED) OK; 2-byte op at 0x...FFF -> mcause=12, mtval=0x...000");
  }
}

// ============================================================================
// [P2-NEW-1] TEST_P2_NEW_1_LEB64_PAGE_BOUNDARY:
//   Proves `disp_ibuf_len_c` uses `guest_bytes_q[55] ? 4'd8 : 4'd7` on
//   `leb64_cont_c` so multi-byte `i64.const` LEB128 ops crossing a 4 KiB
//   page boundary into an UNMAPPED or `R=1,X=0` page trap with exact
//   `EXC_INSN_PAGE (12)` and `mtval = next_page` (NOT D-side `mcause=13`
//   and NOT silently reading an `X=0` page!), while a 7-byte `i64.const`
//   ending at `0x...FFF` does NOT falsely fault:
//     (A) 7B `i64.const` at `0x...FFA` -> UNMAPPED `0x...000`: mcause=12, mtval=0x...000, mepc=0x...FFA
//     (B) 8B `i64.const` at `0x...FF9` -> UNMAPPED `0x...000`: mcause=12, mtval=0x...000, mepc=0x...FF9
//     (C) 7B `i64.const` at `0x...FF9` (ends at `0x...FFF`): does NOT fault at `0x...FF9` (mepc=0x...000)
//     (D) 7B at `0x...FFA` & 8B at `0x...FF9` -> mapped `R=1,X=0` next page: BOTH mcause=12, mtval=next_page!
// ============================================================================
static void test_p2_new_1_leb64_page_boundary() {
  std::printf("\n=== [P2-NEW-1] TEST_P2_NEW_1_LEB64_PAGE_BOUNDARY (7B/8B i64.const at 0xFFA/0xFF9 + W^X) ===\n");
  V55Harness h;
  Sv39Builder pt(h, 0x40100000ULL);
  uint64_t root = pt.alloc_pt();

  const uint64_t PA_P0     = 0x40030000ULL;
  const uint64_t PA_P1     = 0x40032000ULL;
  const uint64_t PA_P1_RO  = 0x40033000ULL;
  const uint64_t PA_ARENA  = 0x40040000ULL;
  const uint64_t PA_PACK_W = 0x40074000ULL;

  const uint64_t VA_P0     = 0x0000000010000000ULL; // Mapped RX; VA_P0 + 0x1000 UNMAPPED!
  const uint64_t VA_P1     = 0x0000000010010000ULL; // Mapped RX; VA_P1 + 0x1000 mapped R=1, X=0!
  const uint64_t VA_ARENA  = 0x0000000020000000ULL;

  pt.map_4k(root, VA_P0,          PA_P0,    PTE_V|PTE_R|PTE_X|PTE_A);
  pt.map_4k(root, VA_P1,          PA_P1,    PTE_V|PTE_R|PTE_X|PTE_A);
  pt.map_4k(root, VA_P1 + 0x1000, PA_P1_RO, PTE_V|PTE_R|PTE_A); // Readable data page, X=0!
  pt.map_4k(root, VA_ARENA,       PA_ARENA, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D);

  // Poison bytes on X=0 page (0x01, 0x0B -> would terminate LEB & return cleanly if D-side read escaped!)
  h.write_mem8(PA_P1_RO + 0x000, 0x01);
  h.write_mem8(PA_P1_RO + 0x001, 0x0B);

  RvAsm m(BRAM_BASE);
  m.j("start");
  emit_m_trap_handler(m, "m_trap");

  m.label("start");
  m.li64(T0, BRAM_BASE + 4ULL); m.csrw(CSR_MTVEC, T0);
  m.li64(T0, 0x003FFFFFFFFFFFFFULL); m.csrw(CSR_PMPADDR0 + 7, T0);
  m.li64(T0, 0x1FULL << 56);         m.csrw(CSR_PMPCFG0, T0);

  emit_load_pack(m, h, PA_PACK_W, g_chimera_wasm_pack, CHIMERA_PACK_ENTRIES,
                 CHIMERA_PACK_MAGIC, CHIMERA_PACK_REQ_CAPS, CHIMERA_PACK_CRC32C, "p2n1_w");
  m.li64(T0, 0ULL);      m.csrw(CSR_CHIM_VLOC,   T0);
  m.li64(T0, VA_ARENA);  m.csrw(CSR_CHIM_LMBASE, T0);
  m.li64(T0, 0x1000ULL); m.csrw(CSR_CHIM_LMLIM,  T0);
  m.li64(T0, VA_ARENA);  m.csrw(CSR_CHIM_DTBLB,  T0);
  m.li64(T0, 0x1000ULL); m.csrw(CSR_CHIM_DTBLL,  T0);
  m.li64(T0, (1ULL << 63) | (0x1000ULL << 16)); m.csrw(CSR_CHIM_GUARD, T0);
  m.li64(T0, make_satp(1, root)); m.csrw(CSR_SATP, T0);
  m.sfence_vma(X0, X0);
  m.fence_i();

  auto launch_wasm = [&](uint64_t cbase, uint64_t gpc, const std::string& lbl) {
    m.li64(T0, cbase);     m.csrw(CSR_CHIM_CBASE, T0);
    m.li64(T0, 0x2000ULL); m.csrw(CSR_CHIM_CLIM,  T0);
    m.li64(T0, 10000ULL);  m.csrw(CSR_CHIM_WDT,   T0);
    uint64_t wmode = (3ULL << 8) | (uint64_t(CHIMERA_COND_POP_OP) << 16) | (1ULL << 24) | (1ULL << 25);
    m.li64(T0, wmode); m.csrw(CSR_CHIM_MODE, T0);
    m.li64(T0, gpc);   m.csrw(CSR_MEPC, T0);
    m.li64(T0, (1ULL << 11) | (1ULL << 13) | (1ULL << 9)); // MPP=S
    m.csrw(CSR_MSTATUS, T0);
    m.jal(S11, "sk_" + lbl);
    m.j(lbl);
    m.label("sk_" + lbl);
    m.mret();
    m.label(lbl);
  };

  // --- 2A: 7B+ i64.const at VA_P0 + 0xFFA -> UNMAPPED VA_P0 + 0x1000 ---
  // Bytes [+0xFF8..+0xFFF] = {0x01, 0x01, 0x42, 0x81, 0x82, 0x83, 0x84, 0x85}
  m.li64(T0, PA_P0 + 0xFF8);
  m.li64(T1, 0x8584838281420101ULL);
  m.sd(T1, T0, 0);
  m.fence(); m.fence_i();
  launch_wasm(VA_P0, VA_P0 + 0xFFA, "p2n1_a");
  m.push_reg(A0, T6); // [0] 12 (EXC_INSN_PAGE, NOT 13!)
  m.push_reg(A1, T6); // [1] VA_P0 + 0x1000
  m.push_reg(A2, T6); // [2] VA_P0 + 0xFFA

  // --- 2B: 8B+ i64.const at VA_P0 + 0xFF9 (guest_bytes_q[55]==1) -> UNMAPPED VA_P0 + 0x1000 ---
  // Bytes [+0xFF8..+0xFFF] = {0x01, 0x42, 0x81, 0x82, 0x83, 0x84, 0x85, 0x86}
  m.li64(T0, PA_P0 + 0xFF8);
  m.li64(T1, 0x8685848382814201ULL);
  m.sd(T1, T0, 0);
  m.fence(); m.fence_i();
  launch_wasm(VA_P0, VA_P0 + 0xFF9, "p2n1_b");
  m.push_reg(A0, T6); // [3] 12 (EXC_INSN_PAGE, NOT 13!)
  m.push_reg(A1, T6); // [4] VA_P0 + 0x1000
  m.push_reg(A2, T6); // [5] VA_P0 + 0xFF9

  // --- 2C: Negative control -- 7B i64.const at VA_P0 + 0xFF9 (guest_bytes_q[55]==0, ends at 0xFFF!) ---
  // Bytes [+0xFF8..+0xFFF] = {0x01, 0x42, 0x81, 0x82, 0x83, 0x84, 0x85, 0x01}
  m.li64(T0, PA_P0 + 0xFF8);
  m.li64(T1, 0x0185848382814201ULL);
  m.sd(T1, T0, 0);
  m.fence(); m.fence_i();
  launch_wasm(VA_P0, VA_P0 + 0xFF9, "p2n1_c");
  m.push_reg(A0, T6); // [6] 12 (next op fetch at VA_P0 + 0x1000)
  m.push_reg(A1, T6); // [7] VA_P0 + 0x1000
  m.push_reg(A2, T6); // [8] VA_P0 + 0x1000 (NOT 0xFF9! 7B i64.const retired cleanly!)

  // --- 2D: W^X enforcement against mapped R=1, X=0 next page (VA_P1 + 0x1000) ---
  // 2D-1: 7B+ at VA_P1 + 0xFFA
  m.li64(T0, PA_P1 + 0xFF8);
  m.li64(T1, 0x8584838281420101ULL);
  m.sd(T1, T0, 0);
  m.fence(); m.fence_i();
  launch_wasm(VA_P1, VA_P1 + 0xFFA, "p2n1_d1");
  m.push_reg(A0, T6); // [9]  12
  m.push_reg(A1, T6); // [10] VA_P1 + 0x1000
  m.push_reg(A2, T6); // [11] VA_P1 + 0xFFA

  // 2D-2: 8B+ at VA_P1 + 0xFF9
  m.li64(T0, PA_P1 + 0xFF8);
  m.li64(T1, 0x8685848382814201ULL);
  m.sd(T1, T0, 0);
  m.fence(); m.fence_i();
  launch_wasm(VA_P1, VA_P1 + 0xFF9, "p2n1_d2");
  m.push_reg(A0, T6); // [12] 12
  m.push_reg(A1, T6); // [13] VA_P1 + 0x1000
  m.push_reg(A2, T6); // [14] VA_P1 + 0xFF9

  m.finish(0x0021ULL, T5, T6);
  m.resolve();
  h.load_asm(m);

  bool ok = h.run_until_done(250000ULL);
  check(ok && h.done_code == 0x0021ULL && h.pushed.size() == 15,
        "P2-NEW-1 kernel ran to completion (15 telemetry values)");
  if (h.pushed.size() == 15) {
    const auto& p = h.pushed;
    check(p[0] == 12 && p[1] == (VA_P0 + 0x1000) && p[2] == (VA_P0 + 0xFFA),
          "P2-NEW-1A 7B+ i64.const at 0x...FFA -> unmapped 0x...000 traps mcause=12, mtval=0x...000 (not 13)");
    check(p[3] == 12 && p[4] == (VA_P0 + 0x1000) && p[5] == (VA_P0 + 0xFF9),
          "P2-NEW-1B 8B+ i64.const at 0x...FF9 (guest_bytes_q[55]=1) -> unmapped 0x...000 traps mcause=12, mtval=0x...000");
    check(p[6] == 12 && p[7] == (VA_P0 + 0x1000) && p[8] == (VA_P0 + 0x1000),
          "P2-NEW-1C 7B i64.const at 0x...FF9 (guest_bytes_q[55]=0) retires cleanly (0 false fault; mepc=0x...000)");
    check(p[9] == 12 && p[10] == (VA_P1 + 0x1000) && p[11] == (VA_P1 + 0xFFA) &&
          p[12] == 12 && p[13] == (VA_P1 + 0x1000) && p[14] == (VA_P1 + 0xFF9),
          "P2-NEW-1D W^X: 7B@0xFFA & 8B@0xFF9 -> mapped R=1,X=0 page both trap mcause=12, mtval=0x...000");
  }
}

// ============================================================================
// [P1-NEW-1] TEST_P1_NEW_1_ICFILL_TO_NC_STVEC:
//   End-to-end `mcu_core_top` test exercising `CORE_NPIPE` exiting on
//   `np_mem_err_w` while a cold L1I lookahead fill (`ic_fill_active_q=1`,
//   `imem_lag=24`) is active, trapping straight into a `Svpbmt NC` (`PBMT=1`)
//   S-mode `stvec` (`IBUF_RD0` overlapping active `ic_fill`) with zero AXI4
//   protocol violations and clean follow-on execution!
// ============================================================================
static void test_p1_new_1_icfill_to_nc_stvec() {
  std::printf("\n=== [P1-NEW-1] TEST_P1_NEW_1_ICFILL_TO_NC_STVEC (Aborted NPIPE ic_fill + Svpbmt NC stvec) ===\n");
  V55Harness h;
  Sv39Builder pt(h, 0x40100000ULL);
  uint64_t root = pt.alloc_pt();

  const uint64_t PA_SCODE    = 0x40030000ULL;
  const uint64_t PA_STVEC_NC = 0x40032000ULL;
  const uint64_t PA_RO       = 0x40041000ULL;

  const uint64_t VA_SCODE    = 0x0000000010000000ULL;
  const uint64_t VA_STVEC_NC = 0x0000000010020000ULL;
  const uint64_t VA_RO       = 0x0000000020000000ULL;

  pt.map_4k(root, VA_SCODE,    PA_SCODE,    PTE_V|PTE_R|PTE_X|PTE_A, 0ULL); // PMA (I-Cacheable NPIPE!)
  pt.map_4k(root, VA_STVEC_NC, PA_STVEC_NC, PTE_V|PTE_R|PTE_X|PTE_A, 1ULL); // Svpbmt NC (forces IBUF_RD0!)
  pt.map_4k(root, VA_RO,       PA_RO,       PTE_V|PTE_R|PTE_A|PTE_D, 0ULL); // W=0!

  // Native S-mode code at VA_SCODE: 6 NOPs (24B) + faulting store at +0x018 + NOP at +0x01C
  // Lookahead crosses into cold 32B cache line +0x020 -> ic_fill_active_q=1 concurrent with np_mem_err_w!
  {
    RvAsm sc(VA_SCODE);
    for (int i = 0; i < 6; ++i) sc.nop();
    sc.sd(X0, S0, 0); // +0x018: Store Page Fault (mcause=15 -> delegated to Svpbmt NC stvec!)
    for (int i = 0; i < 10; ++i) sc.nop();
    sc.resolve();
    for (size_t i = 0; i < sc.code.size(); ++i) h.write_mem32(PA_SCODE + i * 4ULL, sc.code[i]);
  }
  // Svpbmt NC stvec handler (executes via IBUF_RD0!)
  {
    RvAsm st(VA_STVEC_NC);
    st.csrr(S2, CSR_SCAUSE);
    st.csrr(S3, CSR_STVAL);
    st.csrr(S4, CSR_SEPC);
    st.li64(S5, 0x57EC9001ULL);
    st.ecall();
    st.resolve();
    for (size_t i = 0; i < st.code.size(); ++i) h.write_mem32(PA_STVEC_NC + i * 4ULL, st.code[i]);
  }

  RvAsm m(BRAM_BASE);
  m.j("start");
  emit_m_trap_handler(m, "m_trap");

  m.label("start");
  m.li64(T0, BRAM_BASE + 4ULL); m.csrw(CSR_MTVEC, T0);
  m.li64(T0, 0x003FFFFFFFFFFFFFULL); m.csrw(CSR_PMPADDR0 + 7, T0);
  m.li64(T0, 0x1FULL << 56);         m.csrw(CSR_PMPCFG0, T0);
  m.li64(T0, 1ULL << 62);            m.csrw(CSR_MENVCFG, T0); // PBMTE=1!
  m.li64(T0, 1ULL << 15);            m.csrw(CSR_MEDELEG, T0);
  m.li64(T0, VA_STVEC_NC);           m.csrw(CSR_STVEC,   T0);
  m.li64(T0, make_satp(1, root));    m.csrw(CSR_SATP,    T0);
  m.sfence_vma(X0, X0);
  m.fence_i();

  m.li64(T0, REG_IMEM_LAG); m.li64(T1, 24ULL); m.sd(T1, T0, 0);
  m.li64(S0, VA_RO);
  m.mv(S2, X0); m.mv(S3, X0); m.mv(S4, X0); m.mv(S5, X0);
  m.li64(T0, VA_SCODE); m.csrw(CSR_MEPC, T0);
  m.li64(T0, (1ULL << 11)); // MPP=S
  m.csrw(CSR_MSTATUS, T0);
  m.jal(S11, "sk_p1n1");
  m.j("after_p1n1");
  m.label("sk_p1n1");
  m.mret();
  m.label("after_p1n1");

  m.li64(T0, REG_IMEM_LAG); m.sd(X0, T0, 0);
  m.push_reg(A0, T6); // [0] 9 (S-ECALL from NC stvec!)
  m.push_reg(S2, T6); // [1] scause == 15
  m.push_reg(S3, T6); // [2] stval == VA_RO
  m.push_reg(S4, T6); // [3] sepc == VA_SCODE + 0x018
  m.push_reg(S5, T6); // [4] 0x57EC9001
  m.li64(T0, REG_IMEM_PROTO); m.ld(T1, T0, 0);
  m.push_reg(T1, T6); // [5] 1 (AXI4 IMEM protocol clean)

  m.finish(0x0019ULL, T5, T6);
  m.resolve();
  h.load_asm(m);

  bool ok = h.run_until_done(200000ULL);
  check(ok && h.done_code == 0x0019ULL && h.pushed.size() == 6,
        "P1-NEW-1 core kernel ran to completion (6 telemetry values)");
  if (h.pushed.size() == 6) {
    const auto& p = h.pushed;
    check(p[0] == 9 && p[1] == 15 && p[2] == VA_RO && p[3] == (VA_SCODE + 0x018) &&
          p[4] == 0x57EC9001ULL && p[5] == 1ULL,
          "P1-NEW-1E Aborted NPIPE ic_fill overlapping Svpbmt NC stvec (IBUF_RD0) executes cleanly (0 AXI4 desync)");
  }
}

// ============================================================================
// SUITE 3: 63/63 ASIC ECOS Hard-SRAM MBIST Collar Sweep (incl. L1D slots 9..13)
// ============================================================================
struct SramMacroDesc {
  uint8_t sel_id;
  const char* name;
  uint32_t depth;
  uint32_t width_bits;
};

static std::vector<SramMacroDesc> build_63_macro_table() {
  std::vector<SramMacroDesc> tbl;
  // 0..8 (9): I-Cache 512x64 (data 0..7, tag 8)
  static const char* ic_names[9] = {
    "ICache_Data_0", "ICache_Data_1", "ICache_Data_2", "ICache_Data_3",
    "ICache_Data_4", "ICache_Data_5", "ICache_Data_6", "ICache_Data_7",
    "ICache_Tag"
  };
  for (uint8_t i = 0; i < 9; ++i) tbl.push_back({i, ic_names[i], 512, 64});

  // 9..13 (5): NEW v5.5 L1D Cache 16 KiB 512x64 (data banks 0..3 = 9..12, tag = 13)
  static const char* l1d_names[5] = {
    "L1D_Data_B0_512x64", "L1D_Data_B1_512x64", "L1D_Data_B2_512x64",
    "L1D_Data_B3_512x64", "L1D_Tag_512x64"
  };
  for (uint8_t i = 0; i < 5; ++i) tbl.push_back({uint8_t(9 + i), l1d_names[i], 512, 64});

  // 14..15 (2): Chimera Nano 256x64
  tbl.push_back({14, "ChimeraNano_LUT_256x64", 256, 64});
  tbl.push_back({15, "ChimeraNano_TPL_256x64", 256, 64});

  // 16..21 (6): BPU
  tbl.push_back({16, "BPU_BTB_W0_256x64", 256, 64});
  tbl.push_back({17, "BPU_BTB_W1_256x64", 256, 64});
  tbl.push_back({18, "BPU_TAGE_T0_256x32", 256, 32});
  tbl.push_back({19, "BPU_TAGE_T1_256x32", 256, 32});
  tbl.push_back({20, "BPU_TAGE_T2_256x32", 256, 32});
  tbl.push_back({21, "BPU_iBTB_64x64", 64, 64});

  // 22 (1): RF cold, 23 (1): VPU VRF
  tbl.push_back({22, "RF_Cold_512x64", 512, 64});
  tbl.push_back({23, "VPU_VRF_32x128", 32, 128});

  // 24..30 (7): Chimera FE local SRAMs
  tbl.push_back({24, "FE_OStack_256x64", 256, 64});
  tbl.push_back({25, "FE_GCStk_Even_64x64", 64, 64});
  tbl.push_back({26, "FE_GCStk_Odd_64x64", 64, 64});
  tbl.push_back({27, "FE_FTbl_128x64", 128, 64});
  tbl.push_back({28, "FE_Aux_128x32", 128, 32});
  tbl.push_back({29, "FE_ITbl_128x32", 128, 32});
  tbl.push_back({30, "FE_VSubop_256x32", 256, 32});

#ifndef UOC_DBANKS
#define UOC_DBANKS 1
#endif
  // 32..62 excl slice==3 (6 * UOC_DBANKS): BSRAM-UOC 512x64
  for (uint8_t w = 0; w < 2; ++w) {
    for (uint8_t b = 0; b < UOC_DBANKS; ++b) {
      for (uint8_t s = 0; s < 3; ++s) {
        uint8_t id = uint8_t(32 | (w << 4) | (b << 2) | s);
        tbl.push_back({id, "UOC_512x64", 512, 64});
      }
    }
  }
  // 35,39,43,47,51,55,59,63 (8): Tile-L0 32x128
  for (uint8_t b = 0; b < 2; ++b) {
    for (uint8_t s = 0; s < 4; ++s) {
      uint8_t id = uint8_t(32 | (b << 4) | (s << 2) | 3);
      tbl.push_back({id, "TileL0_32x128", 32, 128});
    }
  }
  return tbl;
}

static void mbist_tick(Vmcu_core_top& dut) {
  dut.clk_i = 0; dut.eval();
  dut.clk_i = 1; dut.eval();
  dut.clk_i = 0; dut.eval();
}

static void mbist_pattern(uint8_t sel_id, uint32_t addr, bool inv, uint32_t out_w[4]) {
  uint32_t w0 = 0xA5A50000U ^ (uint32_t(sel_id) << 8)  ^ (addr & 0x1FFU) ^ 0x13572468U;
  uint32_t w1 = 0x5A5A0000U ^ (uint32_t(sel_id) << 12) ^ ((addr * 17U) & 0xFFFFU) ^ 0x9BDFA011U;
  uint32_t w2 = 0xA55A0000U ^ (uint32_t(sel_id) << 16) ^ ((addr * 31U) & 0xFFFFU) ^ 0xCAFEBABEU;
  uint32_t w3 = 0x5AA50000U ^ (uint32_t(sel_id) << 20) ^ ((addr * 53U) & 0xFFFFU) ^ 0x3C6EF372U;
  if (inv) { w0 = ~w0; w1 = ~w1; w2 = ~w2; w3 = ~w3; }
  out_w[0] = w0; out_w[1] = w1; out_w[2] = w2; out_w[3] = w3;
}

static int run_mbist63() {
  std::printf("\n=== [Suite 3] 63/63 ASIC ECOS Hard-SRAM MBIST Collar Sweep (incl. L1D 9..13) ===\n");
  Vmcu_core_top dut;
  dut.rst_i = 1;
  dut.imem_arready_i = 0; dut.imem_rvalid_i = 0; dut.imem_rdata_i = 0; dut.imem_rresp_i = 0; dut.imem_rlast_i = 0;
  dut.dmem_arready_i = 0; dut.dmem_rvalid_i = 0; dut.dmem_rdata_i = 0; dut.dmem_rresp_i = 0; dut.dmem_rlast_i = 0;
  dut.dmem_fill256_valid_i = 0;
  for (int i = 0; i < 8; ++i) dut.dmem_fill256_data_i[i] = 0;
  dut.dmem_awready_i = 0; dut.dmem_wready_i = 0; dut.dmem_bvalid_i = 0; dut.dmem_bresp_i = 0;
  dut.l0_en_i = 0; dut.l0_dtcm_en_i = 0; dut.l0_flash_inv_i = 0; dut.l0_domain_id_i = 0; dut.l0_clear_ctrs_i = 0;
  dut.bram_if_dat_i = 0; dut.irq_msip_i = 0; dut.irq_mtip_i = 0; dut.irq_meip_i = 0; dut.mtime_i = 0;
  dut.dft_scan_en_i = 0; dut.dft_test_mode_i = 0;
  dut.mbist_en_i = 0; dut.mbist_we_i = 0; dut.mbist_sel_i = 0; dut.mbist_addr_i = 0;
  for (int i = 0; i < 4; ++i) dut.mbist_din_i[i] = 0;

  for (int i = 0; i < 8; ++i) mbist_tick(dut);
  dut.rst_i = 0;
  for (int i = 0; i < 4; ++i) mbist_tick(dut);

  auto tbl = build_63_macro_table();
  const size_t exp_macros = size_t(39 + 6 * UOC_DBANKS);
  check(tbl.size() == exp_macros, "MBIST table contains exact ECOS hard-SRAM macros (39 non-UOC + 6*UOC_DBANKS UOC)");

  int checks_ok = 0;
  int checks_fail = 0;
  for (int phase = 0; phase < 2; ++phase) {
    bool inv = (phase == 1);
    // Write all 63 macros FIRST -> proves ZERO select/address aliasing across all 63 macros!
    for (const auto& m : tbl) {
      uint32_t addrs[4] = {0U, 1U, m.depth / 2U, m.depth - 1U};
      for (uint32_t a : addrs) {
        uint32_t pat[4];
        mbist_pattern(m.sel_id, a, inv, pat);
        dut.mbist_en_i = 1; dut.mbist_we_i = 1; dut.mbist_sel_i = m.sel_id; dut.mbist_addr_i = a;
        for (int w = 0; w < 4; ++w) dut.mbist_din_i[w] = pat[w];
        mbist_tick(dut);
      }
    }
    int phase_macros_ok = 0;
    for (const auto& m : tbl) {
      uint32_t addrs[4] = {0U, 1U, m.depth / 2U, m.depth - 1U};
      bool macro_ok = true;
      int nwords = int(m.width_bits / 32U);
      for (uint32_t a : addrs) {
        uint32_t exp[4];
        mbist_pattern(m.sel_id, a, inv, exp);
        dut.mbist_en_i = 1; dut.mbist_we_i = 0; dut.mbist_sel_i = m.sel_id; dut.mbist_addr_i = a;
        for (int w = 0; w < 4; ++w) dut.mbist_din_i[w] = 0;
        mbist_tick(dut);
        bool match = true;
        for (int w = 0; w < nwords; ++w) {
          if (dut.mbist_dout_o[w] != exp[w]) match = false;
        }
        if (match) checks_ok++;
        else {
          checks_fail++;
          macro_ok = false;
          std::printf("  [FAIL] MBIST phase=%d sel=%u (%s) addr=%u got=%08x_%08x exp=%08x_%08x\n",
                      phase, m.sel_id, m.name, a,
                      dut.mbist_dout_o[1], dut.mbist_dout_o[0], exp[1], exp[0]);
        }
      }
      if (macro_ok) phase_macros_ok++;
    }
    std::printf("  Phase %d (%s, dft_scan_en_i=0): %d / %zu ECOS hard-SRAM macros bit-exact PASS\n",
                phase, inv ? "0x5A5A complement" : "0xA5A5 unique-tag", phase_macros_ok, exp_macros);
  }
  check(checks_fail == 0 && checks_ok == int(exp_macros * 8),
        "ECOS hard-SRAM MBIST sweep (all checks PASS, 0 FAIL, 0 aliasing)");
  return (checks_fail == 0 && g_fail == 0) ? 0 : 1;
}

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::string mode = "mmu-full";
  bool is_bypass = false;
  for (int i = 1; i < argc; ++i) {
    std::string arg(argv[i]);
    if (arg.rfind("--mode=", 0) == 0) mode = arg.substr(7);
    if (arg == "--bypass") is_bypass = true;
  }

  if (mode == "bare-latency") {
    run_bare_latency(is_bypass);
  } else if (mode == "mbist63") {
    run_mbist63();
  } else if (mode == "mmu-full") {
    test_t21_t23_t24_sv39_priv_svade();
    test_t22_t25_asid_sfence_svpbmt();
    test_t26_t27_pmp_l1d();
    test_t28_chimera_security_gate();
    test_p0_1_uoc_revocation();
    test_p0_2_zombie_ibuf_trap();
    test_p0_3_asic_bootrom_redir();
    test_p1_1_satp_write_flush_ibuf();
    test_p1_2_guest_page_boundary_and_na4_pmp();
    test_p2_new_1_leb64_page_boundary();
    test_p1_new_1_icfill_to_nc_stvec();
  } else {
    std::fprintf(stderr, "Unknown --mode=%s\n", mode.c_str());
    return 2;
  }

  std::printf("\n[V55_CORE_MMU_L1D mode=%s] SUMMARY: %d PASS, %d FAIL\n",
              mode.c_str(), g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}
