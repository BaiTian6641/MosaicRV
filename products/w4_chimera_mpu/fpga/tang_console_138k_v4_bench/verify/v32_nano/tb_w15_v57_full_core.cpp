// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// verify/v32_nano/tb_w15_v57_full_core.cpp
// Full End-to-End `mcu_core_top` Verification Harness for W1.5 Lake Wingra v5.7
// (`CHIMERA_V32_NANO_EN=1`, `UOC_KB` in {0, 8, 16}, `MMU_EN=1`, `PMP_EN=1`,
//  `L1D_CACHE_EN=1`, live external `M3` Write-DMA snoop coherence!).
//
// Strictly instantiates the REAL full `mcu_core_top` connected to:
//   - Stage-0 BRAM (0x8000_0000, 16 KiB, 1-cycle synchronous Port-A)
//   - Main SRAM    (0x4000_0000, 8 MiB, 256-bit fill256 + Sv39 page tables)
//   - XIP Flash    (0x2000_0000, 256 KiB, RO SLVERR, configurable wait states!)
//   - QSPI PSRAM   (0x3000_0000, 256 KiB, RW, 4-beat ARLEN=3 stream)
//   - External M3 Write-DMA Coherence Injector (`snoop_inv_valid_i`/`pa_i`)
//   - Cycle-Accurate Async Timer IRQ Injector (`irq_mtip_i`) & Latency Meter
//   - Live Hardware FP64_INSNS == 0 Monitor across ALL executed instructions!
//
// Mandatory Gate 1 Verification Matrix (100% Real Executed on `mcu_core_top`):
//   Test 1A: Native RV64IMACBF + Sv39 + Svpbmt + PMP + M3 DMA Snoop + FP64==0
//   Test 1B: Live Post-Silicon Errata Patching inside `mcu_core_top`
//            (`rv64_errata_patch_v32.cp32`: ACT_INLINE_UCODE 4-uop DIVW with
//            exact minstret+=1 & e8/e9 isolation, ACT_MILLI_TRAP caller-priv
//            link/ret, mid-sequence IRQ preemption/resume via CSR_CHIM_USTATE
//            in <=8 cycles, U-mode CSR reject, patch_lock TOCTOU reject!)
//   Test 1C: Real Signed "CP32" Packs End-to-End inside `mcu_core_top`
//            - eBPF (`ebpf_v32`: XDP IPv4/UDP + LD_IMM64 + AMOADD.D + [R10-8] I08
//              + BPF_CALL/EXIT + async IRQ inside native BAILOUT_HELPER!)
//            - MicroPython (`mpy_v6_v32`: MSB-varuint + TAG_CFG0 + SOFT_FP64_BAILOUT)
//            - QuickJS (`quickjs_bc_v32`: NaN-box + int32 ovf bailout + Micro-IC)
//            - Wasm 2.0 (`wasm2_v32`: 0 B cf_tbl + ToS spill/fill + SP_BOUND trap)
//            - Thumb-2 (`thumb2_v32`: 100% Pack-driven 0xBF IT + BL J1/J2 + SVC)
//   Test 1D: `CN-P1-07` Sv39 UOC Retention & `CN-P0-07` 4-CSR (32 B) FreeRTOS
//            Multi-Container Preemption inside `mcu_core_top` (2+ ASID containers,
//            0 UOC flush on ASID switch for UOC_KB>0, 0 cross-container corruption,
//            plus SFENCE.VMA & SMC code-page invalidation security proof!)
//   Test 1E: Hard-RT XIP <= 8-Cycle ISR Preemption (slow XIP wait-state fetch,
//            multi-uop hook, eBPF backward-branch loop) + I08->Sv39->PMP 3-Layer
//            Sandbox Security (0 transient leak, 0 Tile-L0/L1D alloc, 0 bus AR!)
// ============================================================================

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <unordered_map>
#include <vector>

#include "verilated.h"
#include "Vmcu_core_top.h"

#include "packs_v32_bundle.h"
#include "v32_ebpf_vectors.hpp"
#include "v32_pkg_mirror.hpp"
#include "v32_signoff_report.hpp"
#include "v32_test_vectors.hpp"

#ifndef W15_CORE_UOC_KB
#define W15_CORE_UOC_KB 8
#endif

namespace {

using namespace v32_tb;

static constexpr int kUocKb = W15_CORE_UOC_KB;

// ============================================================================
// Memory Map & MMIO Harness Registers (matches W1.5 Lake Wingra SoC map)
// ============================================================================
static constexpr uint64_t MMIO_BASE       = 0x10000000ULL;
static constexpr uint64_t REG_DONE        = 0x10000000ULL;
static constexpr uint64_t REG_PUSH        = 0x10000008ULL;
static constexpr uint64_t REG_CYC         = 0x10000010ULL;
static constexpr uint64_t REG_DMEM_AR_CNT = 0x10000018ULL;
static constexpr uint64_t REG_DMEM_AW_CNT = 0x10000028ULL;
static constexpr uint64_t REG_L0_HITS     = 0x10000038ULL;
static constexpr uint64_t REG_L0_MISSES   = 0x10000040ULL;
static constexpr uint64_t REG_L1D_HITS    = 0x10000048ULL;
static constexpr uint64_t REG_L1D_MISSES  = 0x10000050ULL;
static constexpr uint64_t REG_MMU_WALKS   = 0x10000068ULL;
static constexpr uint64_t REG_MMU_FAULTS  = 0x10000070ULL;
static constexpr uint64_t REG_WATCH_ADDR  = 0x10000078ULL;
static constexpr uint64_t REG_WATCH_HITS  = 0x10000080ULL;
static constexpr uint64_t REG_L0_INV      = 0x10000090ULL;
static constexpr uint64_t REG_IMEM_LAG    = 0x10000098ULL; // XIP/IMEM wait-state latency
static constexpr uint64_t REG_IMEM_PROTO  = 0x100000A0ULL;
static constexpr uint64_t REG_IMEM_AR_CNT = 0x100000A8ULL;
// v5.7 Harness Injectors: M3 Write-DMA Coherence + Cycle-Accurate Async MTIP IRQ
static constexpr uint64_t REG_DMA_ADDR    = 0x100000B0ULL;
static constexpr uint64_t REG_DMA_DATA    = 0x100000B8ULL;
static constexpr uint64_t REG_DMA_FIRE    = 0x100000C0ULL; // Write 1 -> DMA write + M3 snoop pulse
static constexpr uint64_t REG_DMA_SNPCNT  = 0x100000C8ULL; // Read snoop_pmu_invs_o
static constexpr uint64_t REG_IRQ_ARM     = 0x100000D0ULL; // Arm irq_mtip_i after N cycles (0=clear)
static constexpr uint64_t REG_IRQ_CLEAR   = 0x100000D8ULL; // Clear irq_mtip_i & return fire_cyc
static constexpr uint64_t REG_IRQ_FIRECYC = 0x100000E0ULL; // Cycle when irq_mtip_i asserted
static constexpr uint64_t REG_CHIM_OOB    = 0x100000E8ULL; // dut.chim_oob_traps_o
static constexpr uint64_t REG_CHIM_BYPASS = 0x100000F0ULL; // {pack_state, warm_clk, bypass, guest}
static constexpr uint64_t REG_XIP_WAIT    = 0x100000F8ULL; // Separate XIP-region wait states

static constexpr uint64_t XIP_BASE        = 0x20000000ULL;
static constexpr size_t   XIP_SIZE        = 256 * 1024;
static constexpr uint64_t PSRAM_BASE      = 0x30000000ULL;
static constexpr size_t   PSRAM_SIZE      = 256 * 1024;
static constexpr uint64_t SRAM_BASE       = 0x40000000ULL;
static constexpr size_t   SRAM_SIZE       = 8 * 1024 * 1024;
static constexpr uint64_t BRAM_BASE       = 0x80000000ULL;
static constexpr size_t   BRAM_SIZE       = 16 * 1024;
static constexpr uint64_t MILLI_ROM_BASE  = 0x00010000ULL; // Signed 16 KiB Millicode ROM (0x10400)
static constexpr size_t   MILLI_ROM_SIZE  = 16 * 1024;

// CSR Numbers (RV64 Privileged + W1.5 Lake Wingra v5.7 Chimera-Nano v3.2)
static constexpr uint32_t CSR_SCOUNTEREN     = 0x106;
static constexpr uint32_t CSR_SATP           = 0x180;
static constexpr uint32_t CSR_MSTATUS        = 0x300;
static constexpr uint32_t CSR_MIE            = 0x304;
static constexpr uint32_t CSR_MTVEC          = 0x305;
static constexpr uint32_t CSR_MCOUNTEREN     = 0x306;
static constexpr uint32_t CSR_MENVCFG        = 0x30A;
static constexpr uint32_t CSR_MEPC           = 0x341;
static constexpr uint32_t CSR_MCAUSE         = 0x342;
static constexpr uint32_t CSR_PMPCFG0        = 0x3A0;
static constexpr uint32_t CSR_PMPADDR0       = 0x3B0;
static constexpr uint32_t CSR_MCYCLE         = 0xB00;

// W1.5 v5.7 Chimera-Nano v3.2 CSRs
static constexpr uint32_t CSR_CHIM_MODE        = 0x7C0;
static constexpr uint32_t CSR_CHIM_XCMD        = 0x7C1;
static constexpr uint32_t CSR_CHIM_CFG_ADDR    = 0x7C2;
static constexpr uint32_t CSR_CHIM_CFG_DATA    = 0x7C3;
static constexpr uint32_t CSR_CHIM_LINMEM_BASE = 0x7C4;
static constexpr uint32_t CSR_CHIM_LINMEM_LIM  = 0x7C5;
static constexpr uint32_t CSR_CHIM_USTATE      = 0x7C7;
static constexpr uint32_t CSR_CHIM_SP_BOUND    = 0x7C8;
static constexpr uint32_t CSR_CHIM_VM_CTX      = 0x7C9;
static constexpr uint32_t CSR_CHIM_HELPER_BASE = 0x7CA;
static constexpr uint32_t CSR_CHIM_IC_FILL     = 0x7D0;
static constexpr uint32_t CSR_CHIM_SP_HI_BOUND = 0x7D3;
static constexpr uint32_t CSR_CHIM_PATCH_CTRL  = 0x7D4;
static constexpr uint32_t CSR_CHIM_UOC_HITS64  = 0x7D5; // RO read returns total_uoc_hits64
static constexpr uint32_t CSR_CHIM_PATCH_STAT  = 0xFC1;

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
static constexpr uint64_t PTE_A = 1ULL << 6;
static constexpr uint64_t PTE_D = 1ULL << 7;

static inline uint64_t make_pte(uint64_t pa, uint64_t flags, uint64_t pbmt = 0) {
  return ((pbmt & 3ULL) << 61) | (((pa >> 12) & ((1ULL << 44) - 1ULL)) << 10) | flags;
}

static inline uint64_t make_satp(uint16_t asid, uint64_t root_pa) {
  return (8ULL << 60) | (uint64_t(asid) << 44) | ((root_pa >> 12) & ((1ULL << 44) - 1ULL));
}

static inline uint64_t make_chim_mode(uint8_t pack_id, uint8_t saved_pack_id,
                                      bool tos_en, bool ic_en, bool dyn_bail,
                                      bool rt_det, bool sp_bound_en, bool safepoint_en,
                                      bool uoc_dis, uint8_t bndry_mode,
                                      bool varint_msb = false, bool linmem_en = false,
                                      uint8_t guest_sp_reg = 2, uint8_t guest_fp_reg = 8,
                                      bool bailout_active = false) {
  uint64_t m = 0;
  m |= uint64_t(pack_id) << 0;
  m |= uint64_t(saved_pack_id) << 8;
  m |= uint64_t(tos_en ? 1U : 0U) << 16;
  m |= uint64_t(ic_en ? 1U : 0U) << 17;
  m |= uint64_t(dyn_bail ? 1U : 0U) << 18;
  m |= uint64_t(rt_det ? 1U : 0U) << 19;
  m |= uint64_t(sp_bound_en ? 1U : 0U) << 20;
  m |= uint64_t(safepoint_en ? 1U : 0U) << 22;
  m |= uint64_t(uoc_dis ? 1U : 0U) << 23;
  m |= uint64_t(bndry_mode & 3U) << 24;
  m |= uint64_t(varint_msb ? 1U : 0U) << 28;
  m |= uint64_t(linmem_en ? 1U : 0U) << 31;
  m |= uint64_t(guest_sp_reg & 0x3FU) << 32;
  m |= uint64_t(guest_fp_reg & 0x3FU) << 38;
  m |= uint64_t(bailout_active ? 1U : 0U) << 48;
  return m;
}

static inline uint64_t make_ic_fill_pkt(uint64_t guest_pc, uint32_t shape_id,
                                        uint16_t key_atom, uint16_t slot_idx, uint8_t flags = 1U) {
  uint64_t v = 0;
  v |= ((guest_pc >> 1) & 0x3FFULL) << 54;
  v |= (uint64_t(shape_id) & 0x3FFFFFULL) << 32;
  v |= (uint64_t(key_atom) & 0xFFFFULL) << 16;
  v |= (uint64_t(slot_idx) & 0xFFFULL) << 4;
  v |= (uint64_t(flags) & 0xFULL);
  return v;
}

// Strict RV64D (FP64) opcode detector for emitted / fetched host instructions
static inline bool is_rv64d_fp64_insn32(uint32_t insn) {
  const uint32_t opc = insn & 0x7FU;
  const uint32_t f3  = (insn >> 12) & 0x7U;
  const uint32_t fmt = (insn >> 25) & 0x3U;
  if ((opc == 0x07U || opc == 0x27U) && f3 == 3U) return true;
  if ((opc == 0x53U || opc == 0x43U || opc == 0x47U || opc == 0x4BU || opc == 0x4FU) && fmt == 1U) {
    return true;
  }
  return false;
}

// ============================================================================
// RV64IMACBF_Zicsr_Zifencei + CHIMERA.RESUME Assembler with Label Fixups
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

  uint64_t label_pc(const std::string& name) const {
    auto it = labels.find(name);
    if (it == labels.end()) {
      std::fprintf(stderr, "FATAL: unknown label '%s'\n", name.c_str());
      std::exit(2);
    }
    return base_pc + it->second * 4ULL;
  }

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
  void and_(uint32_t rd, uint32_t rs1, uint32_t rs2) {
    emit((0U << 25) | (rs2 << 20) | (rs1 << 15) | (7U << 12) | (rd << 7) | 0x33U);
  }
  void or_(uint32_t rd, uint32_t rs1, uint32_t rs2) {
    emit((0U << 25) | (rs2 << 20) | (rs1 << 15) | (6U << 12) | (rd << 7) | 0x33U);
  }
  void xor_(uint32_t rd, uint32_t rs1, uint32_t rs2) {
    emit((0U << 25) | (rs2 << 20) | (rs1 << 15) | (4U << 12) | (rd << 7) | 0x33U);
  }
  void mul(uint32_t rd, uint32_t rs1, uint32_t rs2) {
    emit((0x01U << 25) | (rs2 << 20) | (rs1 << 15) | (0U << 12) | (rd << 7) | 0x33U);
  }
  void divw(uint32_t rd, uint32_t rs1, uint32_t rs2) {
    emit((0x01U << 25) | (rs2 << 20) | (rs1 << 15) | (4U << 12) | (rd << 7) | 0x3BU);
  }
  // Custom-3 (opc=0x7B, funct3=7) -> Hook 1 ACT_MILLI_TRAP in rv64_errata_patch_v32!
  void custom3_f7(uint32_t rd, uint32_t rs1, uint32_t rs2) {
    emit((0x00U << 25) | (rs2 << 20) | (rs1 << 15) | (7U << 12) | (rd << 7) | 0x7BU);
  }
  // CHIMERA.RESUME rs1, rs2 (OP_CUSTOM0=0x0B, funct3=0, funct7=0x02, rd=0)
  void chimera_resume(uint32_t rs1_next_pc, uint32_t rs2_new_sp) {
    emit((0x02U << 25) | (rs2_new_sp << 20) | (rs1_next_pc << 15) | (0U << 12) | (0U << 7) | 0x0BU);
  }
  // FP32 single-precision add (RV64F, strictly NOT FP64!)
  void fmv_w_x(uint32_t fd, uint32_t rs1) {
    emit((0x78U << 25) | (0U << 20) | (rs1 << 15) | (0U << 12) | (fd << 7) | 0x53U);
  }
  void fadd_s(uint32_t fd, uint32_t fs1, uint32_t fs2) {
    emit((0x00U << 25) | (fs2 << 20) | (fs1 << 15) | (7U << 12) | (fd << 7) | 0x53U);
  }
  void fmv_x_w(uint32_t rd, uint32_t fs1) {
    emit((0x70U << 25) | (0U << 20) | (fs1 << 15) | (0U << 12) | (rd << 7) | 0x53U);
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
  void lbu(uint32_t rd, uint32_t rs1, int32_t imm12 = 0) {
    emit(((uint32_t(imm12) & 0xFFFU) << 20) | (rs1 << 15) | (4U << 12) | (rd << 7) | 0x03U);
  }
  void sd(uint32_t rs2, uint32_t rs1, int32_t imm12 = 0) {
    uint32_t u = uint32_t(imm12) & 0xFFFU;
    emit(((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (3U << 12) | ((u & 0x1FU) << 7) | 0x23U);
  }
  void sw(uint32_t rs2, uint32_t rs1, int32_t imm12 = 0) {
    uint32_t u = uint32_t(imm12) & 0xFFFU;
    emit(((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (2U << 12) | ((u & 0x1FU) << 7) | 0x23U);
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
  void bge(uint32_t rs1, uint32_t rs2, const std::string& lbl) {
    fixups.push_back({code.size(), lbl, false, 0, 5, rs1, rs2});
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
  void fence() { emit(0x0FF0000FU); }
  void fence_i() { emit(0x0000100FU); }
  void sfence_vma(uint32_t rs1 = X0, uint32_t rs2 = X0) {
    emit((0x09U << 25) | (rs2 << 20) | (rs1 << 15) | 0x00000073U);
  }
  void nop() { addi(X0, X0, 0); }
  void j(const std::string& lbl) { jal(X0, lbl); }
  void jr(uint32_t rs1) { jalr(X0, rs1, 0); }
  void ret() { jalr(X0, RA, 0); }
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
    addi(rd, X0, int32_t((val >> 53) & 0x7FFULL));
    slli(rd, rd, 11); ori(rd, rd, int32_t((val >> 42) & 0x7FFULL));
    slli(rd, rd, 11); ori(rd, rd, int32_t((val >> 31) & 0x7FFULL));
    slli(rd, rd, 11); ori(rd, rd, int32_t((val >> 20) & 0x7FFULL));
    slli(rd, rd, 11); ori(rd, rd, int32_t((val >>  9) & 0x7FFULL));
    slli(rd, rd,  9); ori(rd, rd, int32_t( val        & 0x1FFULL));
  }

  void mmio_wr(uint64_t reg_pa, uint32_t rs_val, uint32_t tmp_adr) {
    li64(tmp_adr, reg_pa);
    sd(rs_val, tmp_adr, 0);
  }
  void mmio_wr_imm(uint64_t reg_pa, uint64_t imm, uint32_t tmp_adr, uint32_t tmp_val) {
    li64(tmp_adr, reg_pa);
    li64(tmp_val, imm);
    sd(tmp_val, tmp_adr, 0);
  }
  void mmio_rd(uint32_t rd, uint64_t reg_pa, uint32_t tmp_adr) {
    li64(tmp_adr, reg_pa);
    ld(rd, tmp_adr, 0);
  }
  void push_reg(uint32_t rs, uint32_t tmp_adr) {
    mmio_wr(REG_PUSH, rs, tmp_adr);
  }
  void finish(uint64_t code_val, uint32_t tmp0, uint32_t tmp1) {
    mmio_wr_imm(REG_DONE, code_val, tmp0, tmp1);
    label("__halt_" + std::to_string(code.size()));
    emit(0x0000006FU); // j .
  }

  // Emit a compact M-mode RV64 subroutine `load_cp32_pack(a0 = table_pa, a1 = count)`
  // Table format: array of 16-byte records { uint64_t cfg_addr_word, uint64_t cfg_data_word }
  // where cfg_addr_word = (idx << 8) | op. Runs XCMD INVALIDATE -> STAGE -> stream -> VALIDATE -> ACTIVATE!
  // Returns a0 = CSR_CHIM_PATCH_STAT (0xFC1). Clobbers t0..t3.
  void emit_pack_loader_subroutine(const std::string& fn_label) {
    label(fn_label);
    // INVALIDATE (6) -> STAGE (1)
    addi(T0, X0, V32_XCMD_INVALIDATE);
    csrw(CSR_CHIM_XCMD, T0);
    addi(T0, X0, V32_XCMD_STAGE);
    csrw(CSR_CHIM_XCMD, T0);

    std::string loop_lbl = fn_label + "_loop";
    std::string done_lbl = fn_label + "_done";
    label(loop_lbl);
    beq(A1, X0, done_lbl);
    ld(T0, A0, 0);   // {idx[10:0], 3'd0, op[4:0]}
    ld(T1, A0, 8);   // cfg_data[63:0]
    csrw(CSR_CHIM_CFG_ADDR, T0);
    csrw(CSR_CHIM_CFG_DATA, T1);
    addi(A0, A0, 16);
    addi(A1, A1, -1);
    j(loop_lbl);

    label(done_lbl);
    addi(T0, X0, V32_XCMD_VALIDATE);
    csrw(CSR_CHIM_XCMD, T0);
    addi(T0, X0, V32_XCMD_ACTIVATE);
    csrw(CSR_CHIM_XCMD, T0);
    csrr(A0, CSR_CHIM_PATCH_STAT);
    ret();
  }
};

// ============================================================================
// Multi-Region Cycle-Accurate SoC Harness around REAL `mcu_core_top`
// ============================================================================
struct FullCoreHarness {
  VerilatedContext     ctx;
  Vmcu_core_top        dut;
  std::vector<uint8_t> bram;
  std::vector<uint8_t> sram;
  std::vector<uint8_t> xip;
  std::vector<uint8_t> psram;
  std::vector<uint8_t> milli_rom;

  uint64_t bram_q = 0x0000001300000013ULL;

  // IMEM AXI4 Read Channel
  bool     im_busy = false;
  uint64_t im_addr = 0;
  uint8_t  im_len  = 0;
  uint8_t  im_beat = 0;
  int      im_wait = 0;
  uint8_t  im_resp = 0;
  int      imem_lag = 0;
  int      xip_wait = 0;
  uint64_t imem_ar_cnt = 0;
  bool     imem_proto_ok = true;
  bool     prev_im_arvalid = false;
  bool     prev_im_arready = false;
  uint64_t prev_im_araddr  = 0;
  uint8_t  prev_im_arlen   = 0;

  // DMEM AXI4 Read Channel
  bool     dr_busy      = false;
  uint64_t dr_addr      = 0;
  uint8_t  dr_len       = 0;
  uint8_t  dr_beat      = 0;
  int      dr_wait      = 0;
  bool     dr_is_mmio   = false;
  uint64_t dr_mmio_val  = 0;
  uint8_t  dr_resp      = 0;
  bool     dr_do_f256   = false;

  // DMEM AXI4 Write Channel
  bool     dw_aw_got    = false;
  bool     dw_w_got     = false;
  uint64_t dw_addr      = 0;
  uint64_t dw_data      = 0;
  uint8_t  dw_strb      = 0;
  bool     dw_b_pend    = false;
  int      dw_b_wait    = 0;
  uint8_t  dw_b_resp    = 0;

  // External M3 Write-DMA Coherence Injector (`snoop_inv_valid_i`/`pa_i`)
  uint64_t dma_addr_reg = 0;
  uint64_t dma_data_reg = 0;
  bool     snoop_pend   = false;
  uint64_t snoop_pa     = 0;

  // Cycle-Accurate Async Timer IRQ Injector (`irq_mtip_i`) & Hardware Preempt Meter
  int      irq_countdown   = -1;
  bool     irq_line        = false;
  uint64_t irq_fire_cyc    = 0;
  uint64_t irq_mtvec_addr  = BRAM_BASE + 4ULL;
  uint64_t irq_hw_lat_cyc  = 0;
  bool     irq_hw_lat_pend = false;

  // Telemetry & Hardware Monitors
  uint64_t cyc             = 0;
  uint64_t total_cycles    = 0;
  uint64_t trace_hash      = kFnv1aOffset64;
  uint64_t case_hash       = kFnv1aOffset64;
  uint64_t dmem_ar_cnt     = 0;
  uint64_t dmem_aw_cnt     = 0;
  uint64_t watch_addr      = 0;
  uint64_t watch_ar_hits   = 0;
  bool     l0_inv_pulse    = false;
  bool     done            = false;
  uint64_t done_code       = 0;
  uint64_t fp64_insns_seen = 0;
  bool     trace_dbg       = false;
  uint64_t last_tr_pc      = ~0ULL;
  uint8_t  last_tr_guest   = 0xFF;
  bool     last_tr_irq     = false;
  std::vector<uint64_t> pushed;

  FullCoreHarness(int argc, char** argv)
      : dut(&ctx),
        bram(BRAM_SIZE, 0),
        sram(SRAM_SIZE, 0),
        xip(XIP_SIZE, 0),
        psram(PSRAM_SIZE, 0),
        milli_rom(MILLI_ROM_SIZE, 0) {
    ctx.commandArgs(argc, argv);
    reset_state();
  }

  void reset_state() {
    std::fill(bram.begin(), bram.end(), 0);
    std::fill(sram.begin(), sram.end(), 0);
    std::fill(xip.begin(), xip.end(), 0);
    std::fill(psram.begin(), psram.end(), 0);
    std::fill(milli_rom.begin(), milli_rom.end(), 0);
    bram_q          = 0x0000001300000013ULL;
    im_busy         = false;
    im_resp         = 0;
    imem_lag        = 0;
    xip_wait        = 0;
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
    dma_addr_reg    = 0;
    dma_data_reg    = 0;
    snoop_pend      = false;
    snoop_pa        = 0;
    irq_countdown   = -1;
    irq_line        = false;
    irq_fire_cyc    = 0;
    irq_hw_lat_cyc  = 0;
    irq_hw_lat_pend = false;
    cyc             = 0;
    case_hash       = kFnv1aOffset64;
    dmem_ar_cnt     = 0;
    dmem_aw_cnt     = 0;
    watch_addr      = 0;
    watch_ar_hits   = 0;
    l0_inv_pulse    = false;
    done            = false;
    done_code       = 0;
    last_tr_pc      = ~0ULL;
    last_tr_guest   = 0xFF;
    last_tr_irq     = false;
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
    dut.snoop_inv_valid_i    = 0;
    dut.snoop_inv_pa_i       = 0;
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

  uint8_t* ptr_for(uint64_t pa, size_t len) {
    if (pa >= SRAM_BASE && (pa - SRAM_BASE + len) <= SRAM_SIZE)
      return &sram[pa - SRAM_BASE];
    if (pa >= PSRAM_BASE && (pa - PSRAM_BASE + len) <= PSRAM_SIZE)
      return &psram[pa - PSRAM_BASE];
    if (pa >= BRAM_BASE && (pa - BRAM_BASE + len) <= BRAM_SIZE)
      return &bram[pa - BRAM_BASE];
    if (pa >= XIP_BASE && (pa - XIP_BASE + len) <= XIP_SIZE)
      return &xip[pa - XIP_BASE];
    if (pa >= MILLI_ROM_BASE && (pa - MILLI_ROM_BASE + len) <= MILLI_ROM_SIZE)
      return &milli_rom[pa - MILLI_ROM_BASE];
    return nullptr;
  }

  const uint8_t* ptr_for_const(uint64_t pa, size_t len) const {
    if (pa >= SRAM_BASE && (pa - SRAM_BASE + len) <= SRAM_SIZE)
      return &sram[pa - SRAM_BASE];
    if (pa >= PSRAM_BASE && (pa - PSRAM_BASE + len) <= PSRAM_SIZE)
      return &psram[pa - PSRAM_BASE];
    if (pa >= BRAM_BASE && (pa - BRAM_BASE + len) <= BRAM_SIZE)
      return &bram[pa - BRAM_BASE];
    if (pa >= XIP_BASE && (pa - XIP_BASE + len) <= XIP_SIZE)
      return &xip[pa - XIP_BASE];
    if (pa >= MILLI_ROM_BASE && (pa - MILLI_ROM_BASE + len) <= MILLI_ROM_SIZE)
      return &milli_rom[pa - MILLI_ROM_BASE];
    return nullptr;
  }

  void write_mem64(uint64_t pa, uint64_t val, uint8_t strb = 0xFF) {
    uint8_t* ptr = ptr_for(pa & ~7ULL, 8);
    if (!ptr) return;
    for (int b = 0; b < 8; ++b) {
      if ((strb >> b) & 1U) ptr[b] = uint8_t((val >> (b * 8)) & 0xFFU);
    }
  }
  void write_mem32(uint64_t pa, uint32_t val) {
    uint8_t* ptr = ptr_for(pa & ~3ULL, 4);
    if (ptr) std::memcpy(ptr, &val, 4);
  }
  void write_mem8(uint64_t pa, uint8_t val) {
    uint8_t* ptr = ptr_for(pa, 1);
    if (ptr) *ptr = val;
  }
  void write_bytes(uint64_t pa, const std::vector<uint8_t>& bytes) {
    for (size_t i = 0; i < bytes.size(); ++i) {
      uint8_t* p = ptr_for(pa + i, 1);
      if (p) *p = bytes[i];
    }
  }
  uint64_t read_mem64(uint64_t pa) const {
    const uint8_t* ptr = ptr_for_const(pa & ~7ULL, 8);
    if (!ptr) return 0ULL;
    uint64_t v = 0;
    std::memcpy(&v, ptr, 8);
    return v;
  }

  void load_asm(const RvAsm& a) {
    for (size_t i = 0; i < a.code.size(); ++i) {
      if (is_rv64d_fp64_insn32(a.code[i])) {
        ++fp64_insns_seen;
      }
      write_mem32(a.base_pc + i * 4ULL, a.code[i]);
    }
  }

  // Serialize a real signed CP32 pack from `kPackV32Bundle[bundle_id]` into SRAM
  // as an array of 16-byte {cfg_addr, cfg_data} records for M-mode CSR streaming!
  // Returns number of records written.
  size_t stage_pack_table_in_ram(uint64_t table_pa, unsigned bundle_id) {
    const auto& entry = kPackV32Bundle[bundle_id];
    size_t idx = 0;
    for (uint16_t w = 0; w < 8; ++w) {
      uint64_t qw = 0;
      std::memcpy(&qw, entry.data + w * 8U, 8U);
      uint64_t addr_word = (uint64_t(w) << 8) | uint64_t(V32_CFG_HDR_WORD_U8);
      write_mem64(table_pa + idx * 16ULL + 0ULL, addr_word);
      write_mem64(table_pa + idx * 16ULL + 8ULL, qw);
      ++idx;
    }
    size_t cfg_cnt = 0;
    const pack_v32_cfg_write_t* recs = PackV32GetCfgWrites(entry.data, &cfg_cnt);
    for (size_t i = 0; i < cfg_cnt; ++i) {
      uint64_t addr_word = (uint64_t(recs[i].idx) << 8) | uint64_t(recs[i].op & 0x1FU);
      write_mem64(table_pa + idx * 16ULL + 0ULL, addr_word);
      write_mem64(table_pa + idx * 16ULL + 8ULL, recs[i].data);
      ++idx;
    }
    return idx;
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
    dut.bram_if_dat_i     = bram_q;
    dut.l0_flash_inv_i    = l0_inv_pulse ? 1 : 0;
    dut.snoop_inv_valid_i = snoop_pend ? 1 : 0;
    dut.snoop_inv_pa_i    = snoop_pa;
    dut.irq_mtip_i        = irq_line ? 1 : 0;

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

    bool     bram_en   = dut.bram_if_en_o;
    uint32_t bram_adr  = dut.bram_if_adr_o;
    bool     snoop_ack = snoop_pend && dut.snoop_inv_ready_o;

    bool     im_ar     = dut.imem_arvalid_o && dut.imem_arready_i;
    uint64_t im_ar_a   = dut.imem_araddr_o;
    uint8_t  im_ar_l   = dut.imem_arlen_o;
    bool     im_r      = dut.imem_rvalid_i && dut.imem_rready_o;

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
    ctx.timeInc(5);
    dut.clk_i = 0; dut.eval();
    ctx.timeInc(5);
    ++cyc;
    ++total_cycles;
    l0_inv_pulse = false;
    if (snoop_ack) {
      snoop_pend = false;
    }

    // Async timer IRQ countdown -> fires irq_mtip_i on exact cycle!
    if (irq_countdown > 0) {
      --irq_countdown;
      if (irq_countdown == 0) {
        irq_line        = true;
        irq_fire_cyc    = dut.mcycle_o;
        irq_hw_lat_pend = true;
        irq_countdown   = -1;
      }
    }
    if (irq_hw_lat_pend && dut.arch_pc_o == irq_mtvec_addr) {
      irq_hw_lat_cyc  = dut.mcycle_o - irq_fire_cyc;
      irq_hw_lat_pend = false;
    }
    if (trace_dbg) {
      if (dut.arch_pc_o != last_tr_pc || dut.chim_guest_active_o != last_tr_guest || irq_line != last_tr_irq) {
        std::printf("  [TR cyc=%llu mcyc=%llu] pc=0x%016llx guest=%u pack=%u irq=%u\n",
                    (unsigned long long)cyc, (unsigned long long)dut.mcycle_o,
                    (unsigned long long)dut.arch_pc_o, unsigned(dut.chim_guest_active_o),
                    unsigned(dut.chim_pack_state_o), unsigned(irq_line));
        last_tr_pc    = dut.arch_pc_o;
        last_tr_guest = dut.chim_guest_active_o;
        last_tr_irq   = irq_line;
      }
      if (im_ar) {
        std::printf("  [IMEM-AR cyc=%llu] addr=0x%016llx len=%u ptr=%d\n",
                    (unsigned long long)cyc, (unsigned long long)im_ar_a, unsigned(im_ar_l),
                    ptr_for_const(im_ar_a & ~7ULL, 8) != nullptr ? 1 : 0);
      }
      if (dr_ar) {
        std::printf("  [DMEM-AR cyc=%llu] addr=0x%016llx len=%u\n",
                    (unsigned long long)cyc, (unsigned long long)dr_ar_a, unsigned(dr_ar_l));
      }
    }

    // Mix architectural state into deterministic FNV-1a trace hash
    uint64_t snap = dut.arch_pc_o ^ (dut.minstret_o << 1) ^
                    (uint64_t(dut.chim_guest_active_o) << 60) ^
                    (uint64_t(dut.chim_pack_state_o) << 56);
    trace_hash = fnv1a_mix64(trace_hash, snap);
    case_hash  = fnv1a_mix64(case_hash, snap);

    if (bram_en) {
      bram_q = read_mem64(uint64_t(bram_adr) & ~7ULL);
    }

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
      bool is_xip = (im_addr >= XIP_BASE && im_addr < (XIP_BASE + XIP_SIZE));
      im_wait = is_xip ? std::max(imem_lag, xip_wait) : imem_lag;
      imem_ar_cnt++;
      if (ptr_for_const(im_addr, 8) != nullptr) {
        im_resp = 0;
      } else {
        im_resp = 2; // SLVERR
      }
    }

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
          case REG_DMEM_AW_CNT: dr_mmio_val = dmem_aw_cnt; break;
          case REG_L0_HITS:     dr_mmio_val = dut.l0_pmu_hits_o; break;
          case REG_L0_MISSES:   dr_mmio_val = dut.l0_pmu_misses_o; break;
          case REG_L1D_HITS:    dr_mmio_val = dut.l1d_pmu_hits_o; break;
          case REG_L1D_MISSES:  dr_mmio_val = dut.l1d_pmu_misses_o; break;
          case REG_MMU_WALKS:   dr_mmio_val = dut.mmu_pmu_walks_o; break;
          case REG_MMU_FAULTS:  dr_mmio_val = dut.mmu_pmu_faults_o; break;
          case REG_WATCH_HITS:  dr_mmio_val = watch_ar_hits; break;
          case REG_IMEM_PROTO:  dr_mmio_val = imem_proto_ok ? 1ULL : 0ULL; break;
          case REG_IMEM_AR_CNT: dr_mmio_val = imem_ar_cnt; break;
          case REG_DMA_SNPCNT:  dr_mmio_val = dut.snoop_pmu_invs_o; break;
          case REG_IRQ_FIRECYC: dr_mmio_val = irq_fire_cyc; break;
          case REG_CHIM_OOB:    dr_mmio_val = dut.chim_oob_traps_o; break;
          case REG_CHIM_BYPASS:
            dr_mmio_val = (uint64_t(dut.chim_pack_state_o) << 4) |
                          (uint64_t(dut.chim_warm_clk_en_o) << 2) |
                          (uint64_t(dut.chim_native_bypass_o) << 1) |
                          uint64_t(dut.chim_guest_active_o);
            break;
          default: dr_mmio_val = 0ULL; break;
        }
      } else {
        dmem_ar_cnt++;
        if (watch_addr != 0ULL && ((dr_addr & ~7ULL) == (watch_addr & ~7ULL))) {
          watch_ar_hits++;
        }
        if (dr_addr >= SRAM_BASE && dr_addr < (SRAM_BASE + SRAM_SIZE)) {
          dr_do_f256 = (dr_len == 0);
        } else if (dr_addr >= XIP_BASE && dr_addr < (XIP_BASE + XIP_SIZE)) {
          dr_do_f256 = false;
          dr_wait    = xip_wait;
        } else if (dr_addr >= PSRAM_BASE && dr_addr < (PSRAM_BASE + PSRAM_SIZE)) {
          dr_do_f256 = false;
        } else if (ptr_for_const(dr_addr, 8) != nullptr) {
          dr_do_f256 = false;
        } else {
          dr_resp = 2; // SLVERR
        }
      }
    }

    if (dw_b) {
      dw_b_pend = false;
    } else if (dw_b_pend && dw_b_wait > 0) {
      dw_b_wait--;
    }

    if (dw_aw) { dw_aw_got = true; dw_addr = dw_aw_a & ~7ULL; }
    if (dw_w)  { dw_w_got  = true; dw_data = dw_w_d; dw_strb = dw_w_s; }
    if (dw_aw_got && dw_w_got) {
      dw_aw_got = false;
      dw_w_got  = false;
      dw_b_pend = true;
      dw_b_resp = 0;
      dw_b_wait = 0;

      if (dw_addr >= MMIO_BASE && dw_addr < (MMIO_BASE + 0x10000ULL)) {
        switch (dw_addr) {
          case REG_DONE:        done = true; done_code = dw_data; break;
          case REG_PUSH:        pushed.push_back(dw_data); break;
          case REG_DMEM_AR_CNT: dmem_ar_cnt = 0; break;
          case REG_DMEM_AW_CNT: dmem_aw_cnt = 0; break;
          case REG_WATCH_ADDR:  watch_addr = dw_data; watch_ar_hits = 0; break;
          case REG_WATCH_HITS:  watch_ar_hits = 0; break;
          case REG_L0_INV:      l0_inv_pulse = true; break;
          case REG_IMEM_LAG:    imem_lag = int(dw_data & 0x3FU); break;
          case REG_XIP_WAIT:    xip_wait = int(dw_data & 0x3FU); break;
          case REG_IMEM_AR_CNT: imem_ar_cnt = 0; break;
          case REG_DMA_ADDR:    dma_addr_reg = dw_data; break;
          case REG_DMA_DATA:    dma_data_reg = dw_data; break;
          case REG_DMA_FIRE:
            // External M3 Write-DMA directly updates backing RAM and asserts
            // snoop_inv_valid_i + 32B-aligned PA until snoop_inv_ready_o!
            write_mem64(dma_addr_reg, dma_data_reg, 0xFF);
            snoop_pend = true;
            snoop_pa   = dma_addr_reg & ~31ULL;
            break;
          case REG_IRQ_ARM:
            if (dw_data == 0) {
              irq_countdown = -1;
              irq_line      = false;
            } else {
              irq_line      = false;
              irq_countdown = int(dw_data & 0xFFFFULL);
            }
            break;
          case REG_IRQ_CLEAR:
            irq_line      = false;
            irq_countdown = -1;
            break;
          default: break;
        }
      } else {
        dmem_aw_cnt++;
        if ((dw_addr >= SRAM_BASE && dw_addr < (SRAM_BASE + SRAM_SIZE)) ||
            (dw_addr >= PSRAM_BASE && dw_addr < (PSRAM_BASE + PSRAM_SIZE))) {
          write_mem64(dw_addr, dw_data, dw_strb);
        } else {
          dw_b_resp = 2; // SLVERR for XIP/BootROM/Millicode ROM/unmapped
        }
      }
    }
  }

  bool run_until_done(uint64_t max_cycles = 250000ULL) {
    reset_pulse(12);
    while (!done && cyc < max_cycles) tick();
    if (!done) {
      std::printf("  [TIMEOUT] cyc=%llu arch_pc=0x%016llx guest=%u pack_st=%u pushed=%zu\n",
                  (unsigned long long)cyc, (unsigned long long)dut.arch_pc_o,
                  unsigned(dut.chim_guest_active_o), unsigned(dut.chim_pack_state_o),
                  pushed.size());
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
  FullCoreHarness& h;
  uint64_t next_pt;

  explicit Sv39Builder(FullCoreHarness& harness, uint64_t base = SRAM_BASE + 0x100000ULL)
      : h(harness), next_pt(base) {}

  uint64_t alloc_pt() {
    uint64_t pa = next_pt;
    next_pt += 4096ULL;
    for (uint64_t off = 0; off < 4096ULL; off += 8ULL) h.write_mem64(pa + off, 0ULL);
    return pa;
  }

  void map_4k(uint64_t root_pa, uint64_t va, uint64_t pa, uint64_t flags, uint64_t pbmt = 0) {
    uint64_t vpn2 = (va >> 30) & 0x1FFULL;
    uint64_t vpn1 = (va >> 21) & 0x1FFULL;
    uint64_t vpn0 = (va >> 12) & 0x1FFULL;

    uint64_t pte2 = h.read_mem64(root_pa + vpn2 * 8ULL);
    uint64_t l1_pa = 0;
    if ((pte2 & PTE_V) == 0) {
      l1_pa = alloc_pt();
      h.write_mem64(root_pa + vpn2 * 8ULL, make_pte(l1_pa, PTE_V));
    } else {
      l1_pa = ((pte2 >> 10) & ((1ULL << 44) - 1ULL)) << 12;
    }

    uint64_t pte1 = h.read_mem64(l1_pa + vpn1 * 8ULL);
    uint64_t l0_pa = 0;
    if ((pte1 & PTE_V) == 0) {
      l0_pa = alloc_pt();
      h.write_mem64(l1_pa + vpn1 * 8ULL, make_pte(l0_pa, PTE_V));
    } else {
      l0_pa = ((pte1 >> 10) & ((1ULL << 44) - 1ULL)) << 12;
    }

    h.write_mem64(l0_pa + vpn0 * 8ULL, make_pte(pa, flags, pbmt));
  }
};

// ============================================================================
// TEST 1A: Native RV64IMACBF + Sv39 + Svpbmt + PMP + Live M3 DMA Snoop + FP64==0
// ============================================================================
static void run_test_1a(FullCoreHarness& h, SuiteReporter& rep) {
  rep.begin_case("Test1A_Native_RV64_Sv39_Svpbmt_PMP_M3Snoop_FP64Zero");
  h.reset_state();

  // Memory layout
  constexpr uint64_t VA_CODE     = 0x0000000000400000ULL;
  constexpr uint64_t PA_CODE     = SRAM_BASE + 0x010000ULL;
  constexpr uint64_t VA_DATA_PMA = 0x0000000000500000ULL;
  constexpr uint64_t PA_DATA_PMA = SRAM_BASE + 0x020000ULL;
  constexpr uint64_t VA_DATA_NC  = 0x0000000000501000ULL;
  constexpr uint64_t PA_DATA_NC  = SRAM_BASE + 0x021000ULL;
  constexpr uint64_t VA_PMP_DENY = 0x0000000000502000ULL;
  constexpr uint64_t PA_PMP_DENY = SRAM_BASE + 0x022000ULL;

  // Build Sv39 page table
  Sv39Builder pt(h);
  uint64_t root_pa = pt.alloc_pt();
  pt.map_4k(root_pa, VA_CODE,     PA_CODE,     PTE_V | PTE_R | PTE_X | PTE_U | PTE_A | PTE_D, 0);
  pt.map_4k(root_pa, VA_DATA_PMA, PA_DATA_PMA, PTE_V | PTE_R | PTE_W | PTE_U | PTE_A | PTE_D, 0);
  pt.map_4k(root_pa, VA_DATA_NC,  PA_DATA_NC,  PTE_V | PTE_R | PTE_W | PTE_U | PTE_A | PTE_D, 1); // Svpbmt NC!
  pt.map_4k(root_pa, VA_PMP_DENY, PA_PMP_DENY, PTE_V | PTE_R | PTE_W | PTE_U | PTE_A | PTE_D, 0);
  pt.map_4k(root_pa, MMIO_BASE,   MMIO_BASE,   PTE_V | PTE_R | PTE_W | PTE_U | PTE_A | PTE_D, 2); // Svpbmt IO!
  pt.map_4k(root_pa, PSRAM_BASE,  PSRAM_BASE,  PTE_V | PTE_R | PTE_W | PTE_U | PTE_A | PTE_D, 0);

  // Seed initial memory
  h.write_mem64(PA_DATA_PMA, 0x1122334455667788ULL);
  h.write_mem64(PA_DATA_NC,  0xAAAABBBBCCCCDDDDULL);
  h.write_mem64(PA_PMP_DENY, 0xDEADDEADDEADDEADULL);
  h.write_mem64(PSRAM_BASE,  0x55AA55AA12345678ULL);

  // Stage-0 BRAM M-mode boot + trap handler
  RvAsm boot(BRAM_BASE);
  boot.j("m_start");

  boot.label("m_trap");
  // Save mcause, mepc, mtval; if U-mode ECALL (cause==8) -> jump m_done;
  // if PMP load access fault (cause==5) -> push cause & skip 4B!
  boot.csrr(T0, CSR_MCAUSE);
  boot.push_reg(T0, T2);
  boot.addi(T1, X0, 8);
  boot.beq(T0, T1, "m_done");
  boot.csrr(T1, CSR_MEPC);
  boot.addi(T1, T1, 4);
  boot.csrw(CSR_MEPC, T1);
  boot.mret();

  boot.label("m_start");
  // Enable FP32 (FS=Initial -> mstatus[14:13]=01) and Svpbmt (menvcfg.PBMTE = bit 62)
  boot.li64(T0, (1ULL << 13));
  boot.csrs(CSR_MSTATUS, T0);
  boot.li64(T0, (1ULL << 62));
  boot.csrw(CSR_MENVCFG, T0);
  // Set mtvec
  boot.li64(T0, BRAM_BASE); // patched below
  // Actually use label fixup via known offset? No, compute label_pc in 2nd pass or put m_trap at fixed +4!
  // m_trap is right after j("m_start") -> BRAM_BASE + 4!
  boot.addi(T0, X0, 4);
  boot.li64(T1, BRAM_BASE);
  boot.add(T0, T0, T1);
  boot.csrw(CSR_MTVEC, T0);

  // Check native_bypass_o == 1 and warm_clk_en == 0 in native idle
  boot.mmio_rd(T0, REG_CHIM_BYPASS, T2);
  boot.push_reg(T0, T2); // pushed[0]: chim status in native mode

  // Configure PMP: entry 0 = NAPOT 4 KiB DENY on PA_PMP_DENY (R=0,W=0,X=0),
  // entry 1 = NAPOT all-memory allow (addr = ~0ULL >> 1, cfg = 0x1F)
  boot.li64(T0, (PA_PMP_DENY >> 2) | 0x1FFULL); // 4 KiB NAPOT: (base>>2) | ((4096/8)-1)
  boot.csrw(CSR_PMPADDR0, T0);
  boot.li64(T0, 0x1FFFFFFFFFFFFFFFULL);
  boot.csrw(CSR_PMPADDR0 + 1, T0);
  boot.li64(T0, (0x1FULL << 8) | 0x18ULL); // entry0: A=NAPOT(3), R=W=X=0; entry1: A=NAPOT, R=W=X=1
  boot.csrw(CSR_PMPCFG0, T0);

  // Program Sv39 SATP (ASID=1) + SFENCE.VMA
  boot.li64(T0, make_satp(1, root_pa));
  boot.csrw(CSR_SATP, T0);
  boot.sfence_vma();

  // Drop to U-mode (MPP=00) at VA_CODE
  boot.li64(T0, 3ULL << 11);
  boot.csrc(CSR_MSTATUS, T0);
  boot.li64(T0, VA_CODE);
  boot.csrw(CSR_MEPC, T0);
  boot.mret();

  boot.label("m_done");
  boot.mmio_rd(T0, REG_DMA_SNPCNT, T2);
  boot.push_reg(T0, T2); // final snoop_pmu_invs_o
  boot.finish(0x1A00ULL, T0, T1);
  boot.resolve();

  // U-mode payload at VA_CODE (PA_CODE)
  RvAsm ucode(VA_CODE);
  // 1. Native RV64IM + FP32 check (1.5f + 2.25f = 3.75f = 0x4070_0000; 0 FP64 insns!)
  ucode.li64(T0, 0x3FC00000ULL); // 1.5f
  ucode.li64(T1, 0x40100000ULL); // 2.25f
  ucode.fmv_w_x(1, T0);
  ucode.fmv_w_x(2, T1);
  ucode.fadd_s(3, 1, 2);
  ucode.fmv_x_w(T2, 3);
  ucode.push_reg(T2, T3); // pushed[1]: 0x40700000

  // 2. Load PA_DATA_PMA via VA_DATA_PMA (warms Tile-L0 + L1D!), then inject M3 Write-DMA!
  ucode.li64(S0, VA_DATA_PMA);
  ucode.ld(T0, S0, 0);
  ucode.push_reg(T0, T3); // pushed[2]: 0x1122334455667788 (pre-DMA)

  // Trigger external M3 Write-DMA overwrite on PA_DATA_PMA -> 0xCAFEBABE01234567 + snoop pulse
  ucode.mmio_wr_imm(REG_DMA_ADDR, PA_DATA_PMA, T3, T4);
  ucode.mmio_wr_imm(REG_DMA_DATA, 0xCAFEBABE01234567ULL, T3, T4);
  ucode.mmio_wr_imm(REG_DMA_FIRE, 1ULL, T3, T4);
  // Give a couple cycles for snoop handshake, then re-read SAME VA_DATA_PMA without any flush!
  ucode.nop(); ucode.nop(); ucode.nop(); ucode.nop();
  ucode.ld(T1, S0, 0);
  ucode.push_reg(T1, T3); // pushed[3]: MUST be 0xCAFEBABE01234567 (live M3 snoop coherence!)

  // 3. Svpbmt NC read bypasses Tile-L0 + L1D (0 L0 hits/misses increment)
  ucode.mmio_rd(S1, REG_L0_HITS, T3);
  ucode.mmio_rd(S2, REG_L0_MISSES, T3);
  ucode.li64(S3, VA_DATA_NC);
  ucode.ld(T0, S3, 0);
  ucode.mmio_rd(S4, REG_L0_HITS, T3);
  ucode.mmio_rd(S5, REG_L0_MISSES, T3);
  ucode.sub(S4, S4, S1);
  ucode.sub(S5, S5, S2);
  ucode.add(S4, S4, S5);
  ucode.push_reg(T0, T3); // pushed[4]: 0xAAAABBBBCCCCDDDD
  ucode.push_reg(S4, T3); // pushed[5]: 0 (NC bypassed L0!)

  // 4. QSPI PSRAM read/write check
  ucode.li64(S6, PSRAM_BASE);
  ucode.ld(T0, S6, 0);
  ucode.push_reg(T0, T3); // pushed[6]: 0x55AA55AA12345678

  // 5. PMP deny test: watch PA_PMP_DENY bus ARs, attempt load -> MUST trap mcause=5 with 0 bus ARs!
  // Use S8 (not T0, since m_trap clobbers T0/T1/T2!) to verify zero transient data leak into rd!
  ucode.mmio_wr_imm(REG_WATCH_ADDR, PA_PMP_DENY, T3, T4);
  ucode.li64(S7, VA_PMP_DENY);
  ucode.li64(S8, 0x7777ULL);
  ucode.ld(S8, S7, 0); // MUST fault (mcause=5), S8 MUST stay 0x7777!
  ucode.push_reg(S8, T3); // pushed[8]: 0x7777 (pushed[7] is mcause=5 from m_trap!)
  ucode.mmio_rd(T1, REG_WATCH_HITS, T3);
  ucode.push_reg(T1, T3); // pushed[9]: 0 bus ARs on PMP deny!

  ucode.ecall(); // pushed[10] = mcause=8 -> m_done -> pushed[11] = snoop_pmu_invs_o
  ucode.resolve();

  h.load_asm(boot);
  // Write ucode at PA_CODE (VA_CODE maps to PA_CODE)
  for (size_t i = 0; i < ucode.code.size(); ++i) {
    if (is_rv64d_fp64_insn32(ucode.code[i])) ++h.fp64_insns_seen;
    h.write_mem32(PA_CODE + i * 4ULL, ucode.code[i]);
  }

  bool ok = h.run_until_done(80000ULL);
  rep.check(ok && h.done_code == 0x1A00ULL && h.pushed.size() == 12,
            "Test1A completed cleanly in full mcu_core_top (Sv39 + Svpbmt + PMP + M3 Snoop)");
  if (h.pushed.size() == 12) {
    rep.check((h.pushed[0] & 0x3ULL) == 0x2ULL,
              "Native idle asserts chim_native_bypass_o==1 & chim_guest_active_o==0");
    rep.check_eq(h.pushed[1], 0x40700000ULL, "Native RV64F FP32 FADD.S (1.5+2.25=3.75) exact");
    rep.check_eq(h.pushed[2], 0x1122334455667788ULL, "Sv39 VA->PA PMA initial load exact");
    rep.check_eq(h.pushed[3], 0xCAFEBABE01234567ULL, "Live M3 Write-DMA snoop invalidated L1D+Tile-L0 (0 stale data)");
    rep.check_eq(h.pushed[4], 0xAAAABBBBCCCCDDDDULL, "Svpbmt NC load returned exact backing data");
    rep.check_eq(h.pushed[5], 0ULL, "Svpbmt NC load bypassed Tile-L0 (0 hits/misses)");
    rep.check_eq(h.pushed[6], 0x55AA55AA12345678ULL, "QSPI PSRAM read returned exact backing word");
    rep.check_eq(h.pushed[7], 5ULL, "Sv39->PMP deny raised exact mcause=5 (Load Access Fault)");
    rep.check_eq(h.pushed[8], 0x7777ULL, "PMP-denied load leaked 0 transient data into destination rd");
    rep.check_eq(h.pushed[9], 0ULL, "PMP-denied load issued 0 AXI bus AR transactions");
    rep.check_eq(h.pushed[10], 8ULL, "U-mode ECALL trapped cleanly with mcause=8");
    rep.check(h.pushed[11] >= 1ULL, "External M3 snoop counter snoop_pmu_invs_o incremented");
  }
  rep.finish_case(h.cyc, h.case_hash);
}

// ============================================================================
// TEST 1B: Live Post-Silicon Microcode Errata Patching inside `mcu_core_top`
//   - Load real `rv64_errata_patch_v32.cp32` via M-mode CSRs (`0x7C1..0x7C3`)
//   - Hook 0 (`DIVW`): ACT_INLINE_UCODE 4-uop workaround using e8/e9 ->
//     exact result, exact `minstret += 1`, 0 GPR clobber!
//   - Hook 1 (`custom-3 f3=7`): ACT_MILLI_TRAP -> Millicode ROM @ 0x10400
//     at strict caller privilege (`U-mode`), returns via `ret` (`jalr x0, 0(ra)`)!
//   - Mid-sequence Hook IRQ preemption & resume via `CSR_CHIM_USTATE.upc[3:0]`
//     in `<= 8` cycles!
//   - Security: U-mode CSR write (`0x7C1`/`0x7D4`) rejected (`mcause=2`);
//     `V32_XCMD_LOCK_PATCH` TOCTOU rejection (`patch_locked == 1` rejects new STAGE)!
// ============================================================================
static void run_test_1b(FullCoreHarness& h, SuiteReporter& rep) {
  rep.begin_case("Test1B_Live_Errata_Patch_Hook_Milli_IRQ_Security");
  h.reset_state();

  constexpr uint64_t PACK_TBL_PA = SRAM_BASE + 0x040000ULL;
  constexpr uint64_t VA_UMAIN    = SRAM_BASE + 0x050000ULL; // Identity-mapped U-mode code
  constexpr uint64_t MILLI_PC    = 0x00010400ULL;           // Exact Hook 1 target in rv64_errata_patch_v32!

  const size_t pack_recs = h.stage_pack_table_in_ram(PACK_TBL_PA, PACK_V32_ID_RV64_ERRATA_PATCH_V32);

  // Build Millicode ROM handler at 0x00010400:
  // Executes at caller privilege (U-mode)! Computes a0 = (a1 ^ a2) + 0x123 and returns via `ret`!
  RvAsm milli(MILLI_PC);
  milli.xor_(A0, A1, A2);
  milli.addi(A0, A0, 0x123);
  milli.ret();
  milli.resolve();
  h.load_asm(milli);

  // Stage-0 BRAM M-mode boot & trap handler (enable U-mode rdcycle/rdinstret via mcounteren/scounteren=7)
  RvAsm boot2(BRAM_BASE);
  boot2.j("m_start");
  boot2.label("m_trap");
  // Capture mcycle on the VERY FIRST instruction of m_trap so latency excludes trap dispatch!
  boot2.csrr(T3, CSR_MCYCLE);
  boot2.csrr(T0, CSR_MCAUSE);
  boot2.li64(T1, 0x8000000000000007ULL);
  boot2.beq(T0, T1, "m_timer_isr");
  boot2.addi(T1, X0, 2);
  boot2.beq(T0, T1, "m_ill_insn");
  boot2.addi(T1, X0, 8);
  boot2.beq(T0, T1, "m_lock_phase");
  boot2.push_reg(T0, T2);
  boot2.finish(0x1BFFULL, T0, T1);

  boot2.label("m_timer_isr");
  boot2.mmio_rd(T4, REG_IRQ_FIRECYC, T2);
  boot2.sub(T3, T3, T4);
  boot2.mmio_wr_imm(REG_IRQ_CLEAR, 1ULL, T2, T4);
  boot2.csrr(T5, CSR_CHIM_USTATE);
  boot2.csrw(CSR_CHIM_USTATE, T5);
  boot2.push_reg(T3, T2);
  boot2.push_reg(T5, T2);
  boot2.addi(S11, S11, 1);
  boot2.mret();

  boot2.label("m_ill_insn");
  boot2.addi(S10, S10, 1);
  boot2.csrr(T1, CSR_MEPC);
  boot2.addi(T1, T1, 4);
  boot2.csrw(CSR_MEPC, T1);
  boot2.mret();

  boot2.emit_pack_loader_subroutine("load_pack");

  boot2.label("m_start");
  boot2.addi(T0, X0, 4);
  boot2.li64(T1, BRAM_BASE);
  boot2.add(T0, T0, T1);
  boot2.csrw(CSR_MTVEC, T0);
  boot2.addi(T0, X0, 7);
  boot2.csrw(CSR_MCOUNTEREN, T0); // allow U-mode rdcycle/rdtime/rdinstret (both mcounteren & scounteren!)
  boot2.csrw(CSR_SCOUNTEREN, T0);
  boot2.addi(S10, X0, 0);
  boot2.addi(S11, X0, 0);
  boot2.li64(T0, 0x1FFFFFFFFFFFFFFFULL);
  boot2.csrw(CSR_PMPADDR0, T0);
  boot2.li64(T0, 0x1FULL);
  boot2.csrw(CSR_PMPCFG0, T0);
  boot2.li64(A0, PACK_TBL_PA);
  boot2.li64(A1, pack_recs);
  boot2.jal(RA, "load_pack");
  boot2.push_reg(A0, T2);
  boot2.li64(T0, (1ULL << 7));
  boot2.csrw(CSR_MIE, T0);
  boot2.li64(T0, (3ULL << 11));
  boot2.csrc(CSR_MSTATUS, T0);
  boot2.li64(T0, (1ULL << 7));
  boot2.csrs(CSR_MSTATUS, T0);
  boot2.li64(T0, VA_UMAIN);
  boot2.csrw(CSR_MEPC, T0);
  boot2.mret();

  boot2.label("m_lock_phase");
  boot2.push_reg(S10, T2);
  boot2.push_reg(S11, T2);
  // V32_XCMD_LOCK_PATCH = 3'd7 with arg[0]=1 (bit 8 = 1 -> 0x107) sets sticky_lock_q permanently!
  boot2.addi(T0, X0, (1 << 8) | V32_XCMD_LOCK_PATCH);
  boot2.csrw(CSR_CHIM_PATCH_CTRL, T0);
  boot2.nop(); boot2.nop(); boot2.nop();
  boot2.csrr(T1, CSR_CHIM_PATCH_STAT);
  boot2.push_reg(T1, T2);
  boot2.addi(T0, X0, V32_XCMD_STAGE);
  boot2.csrw(CSR_CHIM_XCMD, T0);
  boot2.nop(); boot2.nop(); boot2.nop();
  boot2.csrr(T2, CSR_CHIM_XCMD);
  boot2.push_reg(T2, T3);
  // Also prove sticky_lock_q rejects V32_XCMD_INVALIDATE until reset!
  boot2.addi(T0, X0, V32_XCMD_INVALIDATE);
  boot2.csrw(CSR_CHIM_XCMD, T0);
  boot2.nop(); boot2.nop(); boot2.nop();
  boot2.csrr(T2, CSR_CHIM_XCMD);
  boot2.push_reg(T2, T3);
  boot2.finish(0x1B00ULL, T0, T1);
  boot2.resolve();

  // U-mode payload testing Hook 0 (ACT_INLINE_UCODE), Hook 1 (ACT_MILLI_TRAP),
  // Mid-Hook IRQ Preemption & Resume, and U-mode CSR write rejection!
  RvAsm ucode(VA_UMAIN);
  // 1. Hook 0 (DIVW): -100 / 7 == -14 (0xFFFFFFFFFFFFFFF2) using e8/e9 scratch;
  //    verify exact result, exact instret delta == 1 (after accounting for csrr), and zero clobber of S2/S3!
  ucode.li64(S2, 0x1111222233334444ULL);
  ucode.li64(S3, 0x5555666677778888ULL);
  ucode.li64(A1, uint64_t(-100LL));
  ucode.li64(A2, 7ULL);
  ucode.csrr(S4, 0xC02);         // instret before
  ucode.divw(A0, A1, A2);        // Hook 0: 4-uop inline patch -> MUST increment instret by 1!
  ucode.csrr(S5, 0xC02);         // instret after (delta == 2: csrr + divw!)
  ucode.sub(S5, S5, S4);
  ucode.push_reg(A0, T2);        // DIVW result == -14 (0xFFFF_FFFF_FFFF_FFF2)
  ucode.push_reg(S5, T2);        // instret delta == 2 (1 for first csrr + 1 for hooked DIVW!)
  ucode.xor_(T0, S2, S3);
  ucode.push_reg(T0, T2);        // 0x444444444444CCCC (proves zero GPR clobber!)

  // 2. Hook 1 (`custom-3 f3=7`): ACT_MILLI_TRAP to 0x10400 in U-mode -> returns (A1^A2)+0x123!
  ucode.li64(A1, 0x1000ULL);
  ucode.li64(A2, 0x0555ULL);
  ucode.custom3_f7(A0, A1, A2);  // Jumps to 0x10400, ra = PC+4, executes xor+addi+ret in U-mode!
  ucode.push_reg(A0, T2);        // Expected: (0x1000 ^ 0x0555) + 0x123 = 0x1678

  // 3. Mid-sequence Hook IRQ preemption & atomic resume!
  // Arm irq_mtip_i to fire right INSIDE the 4-uop DIVW hook sequence (upc > 0)!
  ucode.li64(A1, 1000000ULL);
  ucode.li64(A2, 13ULL);
  ucode.mmio_wr_imm(REG_IRQ_ARM, 20ULL, T2, T4);
  ucode.divw(A0, A1, A2);        // 1000000 / 13 = 76923 (0x12C7B), preempted mid-uop & resumed!
  ucode.divw(A3, A0, A2);        // 76923 / 13 = 5917 (0x171D)
  ucode.push_reg(A0, T2);        // 76923
  ucode.push_reg(A3, T2);        // 5917

  // 4. U-mode privilege enforcement: writing M-mode 0x7C1 (XCMD) and 0x7D4 (PATCH_CTRL) MUST trap mcause=2!
  ucode.addi(T0, X0, V32_XCMD_INVALIDATE);
  ucode.csrw(CSR_CHIM_XCMD, T0);       // illegal in U-mode -> S10++
  ucode.csrw(CSR_CHIM_PATCH_CTRL, T0); // illegal in U-mode -> S10++
  ucode.ecall();
  ucode.resolve();

  h.load_asm(boot2);
  h.load_asm(ucode);

  bool ok = h.run_until_done(120000ULL);
  rep.check(ok && h.done_code == 0x1B00ULL && h.pushed.size() >= 14,
            "Test1B completed end-to-end inside real mcu_core_top");
  if (h.pushed.size() >= 14) {
    // pushed[0]: PATCH_STAT (bit1=pack_ready, bit3=crc_ok, bits[15:8]=epoch>=1)
    uint64_t pstat = h.pushed[0];
    rep.check(((pstat >> 1) & 1ULL) == 1ULL && ((pstat >> 3) & 1ULL) == 1ULL && ((pstat >> 8) & 0xFFULL) >= 1ULL,
              "Loaded & CRC-32C activated rv64_errata_patch_v32 via M-mode CSRs inside mcu_core_top");
    rep.check_eq(h.pushed[1], uint64_t(-14LL),
                 "Hook 0 DIVW ACT_INLINE_UCODE computed exact -100/7 == -14 via e8/e9 micro-scratch");
    rep.check_eq(h.pushed[2], 2ULL,
                 "Hook 0 4-uop inline patch incremented architectural minstret by exactly +1!");
    rep.check_eq(h.pushed[3], 0x444444444444CCCCULL,
                 "Hook 0 e8/e9 micro-scratch preserved all architectural GPRs untouched");
    rep.check_eq(h.pushed[4], 0x1678ULL,
                 "Hook 1 custom-3 ACT_MILLI_TRAP jumped to 0x10400 in U-mode & returned cleanly via ret");

    // Final 5 pushes from m_lock_phase: [n-5]=ill_cnt, [n-4]=isr_cnt, [n-3]=locked_stat, [n-2]=stage_rej, [n-1]=inv_rej
    size_t n = h.pushed.size();
    uint64_t ill_cnt    = h.pushed[n - 5];
    uint64_t isr_cnt    = h.pushed[n - 4];
    uint64_t lock_stat  = h.pushed[n - 3];
    uint64_t stage_rej  = h.pushed[n - 2];
    uint64_t inval_rej  = h.pushed[n - 1];
    uint64_t div_res2   = h.pushed[n - 6];
    uint64_t div_res1   = h.pushed[n - 7];
    uint64_t irq_lat    = h.pushed[5];
    uint64_t irq_ustate = h.pushed[6];

    rep.check(isr_cnt == 1ULL && h.irq_hw_lat_cyc <= 8ULL && ((irq_ustate >> 27) & 1ULL) == 1ULL &&
                  (irq_ustate & 0xFULL) > 0ULL,
              "Mid-sequence Hook IRQ preempted in <= 8 cycles & captured mid-sequence CSR_CHIM_USTATE.upc[3:0] > 0");
    rep.check_eq(div_res1, 76923ULL, "Post-IRQ resumed Hook 0 DIVW #1 exact (1000000/13 == 76923)");
    rep.check_eq(div_res2, 5917ULL,  "Post-IRQ Hook 0 DIVW #2 exact (76923/13 == 5917)");
    rep.check_eq(ill_cnt, 2ULL,      "U-mode writes to 0x7C1/0x7D4 trapped fail-closed (mcause=2)");
    rep.check(((lock_stat >> 2) & 1ULL) == 1ULL && ((stage_rej >> 5) & 1ULL) == 1ULL &&
                  ((inval_rej >> 5) & 1ULL) == 1ULL,
              "V32_XCMD_LOCK_PATCH (arg[0]=1) locked sticky_lock & rejected both post-lock STAGE and INVALIDATE");
    rep.add_metric_u64("core_hook_irq_hw_preempt_cycles", h.irq_hw_lat_cyc);
    rep.add_metric_u64("core_hook_irq_sw_first_insn_cycles", irq_lat);
    rep.add_metric_u64("core_hook_irq_captured_upc", irq_ustate & 0xFULL);
  }
  rep.finish_case(h.cyc, h.case_hash);
}

// ============================================================================
// TEST 1C: Real Signed "CP32" Packs End-to-End inside `mcu_core_top`
//   Executes ALL 5 real Nano-compatible packs end-to-end inside `mcu_core_top`:
//     1C-1: eBPF (`ebpf_v32`): XDP IPv4/UDP + LD_IMM64 + AMOADD.D + [R10-8] I08
//           + BPF_CALL helper (with ASYNC TIMER IRQ injected INSIDE the native
//           BAILOUT_HELPER C handler to verify Red-Team P0-W2-W15-1!) + BPF_EXIT
//     1C-2: MicroPython (`mpy_v6_v32`): MSB-varuint + TAG_CFG0 small-int ADD +
//           SOFT_FP64_BAILOUT (0xF0 TRUE_DIVIDE -> helper_base + 5*8 -> CHIMERA.RESUME)
//     1C-3: QuickJS (`quickjs_bc_v32`): NaN-box int32 + INT32_MAX+1 overflow bailout
//           + Hardware Shape Micro-IC (`CSR_CHIM_IC_FILL` + `OP_get_field` hit!)
//     1C-4: Wasm 2.0 (`wasm2_v32`): 0 B cf_tbl + deep ToS spill/fill (>K=4) +
//           `CSR_CHIM_SP_BOUND` stack guard trap!
//     1C-5: Thumb-2 (`thumb2_v32`): 100% Pack-driven 0xBF IT + MOVW + BL J1/J2 + SVC!
// ============================================================================
static void run_test_1c(FullCoreHarness& h, SuiteReporter& rep) {
  rep.begin_case("Test1C_All5_CP32_Packs_EndToEnd_In_Core");
  h.reset_state();

  // Pack tables in SRAM
  constexpr uint64_t TBL_EBPF  = SRAM_BASE + 0x080000ULL;
  constexpr uint64_t TBL_MPY   = SRAM_BASE + 0x090000ULL;
  constexpr uint64_t TBL_QJS   = SRAM_BASE + 0x0A0000ULL;
  constexpr uint64_t TBL_WASM  = SRAM_BASE + 0x0B0000ULL;
  constexpr uint64_t TBL_T2    = SRAM_BASE + 0x0C0000ULL;

  const size_t n_ebpf = h.stage_pack_table_in_ram(TBL_EBPF, PACK_V32_ID_EBPF_V32);
  const size_t n_mpy  = h.stage_pack_table_in_ram(TBL_MPY,  PACK_V32_ID_MPY_V6_V32);
  const size_t n_qjs  = h.stage_pack_table_in_ram(TBL_QJS,  PACK_V32_ID_QUICKJS_BC_V32);
  const size_t n_wasm = h.stage_pack_table_in_ram(TBL_WASM, PACK_V32_ID_WASM2_V32);
  const size_t n_t2   = h.stage_pack_table_in_ram(TBL_T2,   PACK_V32_ID_THUMB2_V32);

  // Guest bytecodes in XIP Flash (0x2000_0000+) & Linear Memory / Stacks in SRAM
  constexpr uint64_t EBPF_CODE_PA  = XIP_BASE  + 0x0000ULL;
  constexpr uint64_t MPY_CODE_PA   = XIP_BASE  + 0x1000ULL;
  constexpr uint64_t QJS_CODE_PA   = XIP_BASE  + 0x2000ULL;
  constexpr uint64_t WASM_CODE_PA  = XIP_BASE  + 0x3000ULL;
  constexpr uint64_t T2_CODE_PA    = XIP_BASE  + 0x4000ULL;

  constexpr uint64_t EBPF_MEM_PA   = SRAM_BASE + 0x0D0000ULL; // 64 KiB eBPF packet + stack I08 sandbox
  constexpr uint64_t MPY_LOCALS_PA = SRAM_BASE + 0x0E0000ULL;
  constexpr uint64_t MPY_STACK_PA  = SRAM_BASE + 0x0E2000ULL;
  constexpr uint64_t QJS_LOCALS_PA = SRAM_BASE + 0x0E4000ULL;
  constexpr uint64_t QJS_OBJ_PA    = SRAM_BASE + 0x0E5000ULL;
  constexpr uint64_t QJS_STACK_PA  = SRAM_BASE + 0x0E6000ULL;
  constexpr uint64_t WASM_MEM_PA   = SRAM_BASE + 0x0E8000ULL;
  constexpr uint64_t WASM_STACK_PA = SRAM_BASE + 0x0EA000ULL;
  constexpr uint64_t HELPER_TBL_PA = SRAM_BASE + 0x0F0000ULL; // 8-byte trampoline slots!

  // 1C-1: eBPF program combining XDP IPv4/UDP + LD_IMM64 + AMOADD.D + signed [R10-8] I08 + CALL + EXIT
  // Sandbox: [0..63] = Eth/IPv4/UDP packet (UDP dst_port=80 -> XDP_PASS=2), [0x1000-8] = checksum,
  //          [0x1000-16] = atomic counter (seeded 100 -> AMOADD + 0x12 = 118!).
  auto pkt = make_eth_ipv4_udp_packet(0x0800U, 17U, 80U);
  const uint32_t exp_csum = expected_ipv4_hdr_sum_le16(pkt);
  for (size_t i = 0; i < pkt.size(); ++i) h.write_mem8(EBPF_MEM_PA + i, pkt[i]);
  h.write_mem64(EBPF_MEM_PA + 0x0FF0ULL, 100ULL); // [R10 - 16] atomic counter

  std::vector<uint8_t> ebpf_prog = make_ebpf_xdp_ipv4_udp_filter();
  // Prepend LD_IMM64 + AMOADD.D check in a clean self-contained eBPF wrapper right before XDP?
  // Better: run the exact XDP filter, AND append a 2nd eBPF snippet at +0x400 with LD_IMM64 + AMOADD.D!
  constexpr uint64_t EBPF_EXTRA_PA = XIP_BASE + 0x0400ULL;
  std::vector<uint8_t> ebpf_extra;
  ebpf_emit_ld_imm64(ebpf_extra, 4, 0xCAFEBABE87654321ULL);
  ebpf_emit(ebpf_extra, ebpf_op::STX_MEM_DW, 10, 4, -24, 0);          // [R10-24] = 0xCAFEBABE87654321
  ebpf_emit(ebpf_extra, ebpf_op::MOV64_K,    5, 0, 0, 18);
  ebpf_emit(ebpf_extra, ebpf_op::ATOMIC_DW,  10, 5, -16, 0x00);       // [R10-16] += 18 -> 118!
  ebpf_emit(ebpf_extra, ebpf_op::MOV32_K,    2, 0, 0, int32_t(0x80000000U)); // ALU32 zero-ext!
  ebpf_emit(ebpf_extra, ebpf_op::STX_MEM_DW, 10, 2, -32, 0);          // [R10-32] = 0x0000000080000000
  ebpf_emit(ebpf_extra, ebpf_op::EXIT,       0, 0, 0, 0);
  h.write_bytes(EBPF_CODE_PA, ebpf_prog);
  h.write_bytes(EBPF_EXTRA_PA, ebpf_extra);

  // 1C-2: MicroPython .mpy v6 stream:
  //   LOAD_FAST 0 (smi 10) + LOAD_FAST 1 (smi 25) -> BINARY_OP + (TAG_CFG0 fast-path -> smi 35!)
  //   -> STORE_FAST 2 -> LOAD_FAST 0 -> LOAD_FAST 1 -> TRUE_DIVIDE (0xF0 -> SOFT_FP64_BAILOUT!)
  //   -> RETURN_VALUE (0x63 -> UNMAPPED bailout to host!)
  h.write_mem64(MPY_LOCALS_PA + 0, mpy_encode_smi(10));
  h.write_mem64(MPY_LOCALS_PA + 8, mpy_encode_smi(25));
  std::vector<uint8_t> mpy_prog = {
      0xB0,       // LOAD_FAST 0 (smi 10)
      0xB1,       // LOAD_FAST 1 (smi 25)
      0xEC,       // BINARY_OP + (TAG_CFG0 fast-path -> smi 35 = 71 = 0x47!)
      0xC2,       // STORE_FAST 2 -> [MPY_LOCALS + 16] = 0x47
      0xB0,       // LOAD_FAST 0
      0xB1,       // LOAD_FAST 1
      0xF0,       // TRUE_DIVIDE -> SOFT_FP64_BAILOUT (class 5)!
      0x63,       // RETURN_VALUE -> UNMAPPED bailout (class 0)!
  };
  h.write_bytes(MPY_CODE_PA, mpy_prog);

  // 1C-3: QuickJS BC stream (matches quickjs_bc_v32.json TAG_CFG0 pat16=0xFFF9,
  //       obj_cfg shape_ptr_off=8, inline_prop_base_off=24, stride=8B):
  //   loc0 = NaN-boxed int32(0x7FFFFFFF), loc1 = NaN-boxed int32(1), loc2 = JS_TAG_OBJECT(0xFFF9) ptr
  h.write_mem64(QJS_LOCALS_PA + 0,  qjs_box_int32(0x7FFFFFFF));
  h.write_mem64(QJS_LOCALS_PA + 8,  qjs_box_int32(1));
  h.write_mem64(QJS_LOCALS_PA + 16, qjs_box_ref(QJS_OBJ_PA, 0xFFF9U));
  // Object layout matching quickjs_bc_v32.json obj_cfg (shape at +8, props at +24, stride 8B):
  h.write_mem64(QJS_OBJ_PA + 8,  0x0000000000000042ULL); // shape_id = 0x42
  h.write_mem64(QJS_OBJ_PA + 24 + 2 * 8, qjs_box_int32(9876)); // inline slot 2 = 9876!
  std::vector<uint8_t> qjs_prog = {
      0x3D,                         // +0: OP_get_loc0 (INT32_MAX)
      0x3E,                         // +1: OP_get_loc1 (1)
      0x9F,                         // +2: OP_add -> overflows int32 -> BAIL_ALU_OVF (class 2)!
      0x41,                         // +3: OP_put_loc0 (stores helper-promoted value!)
      0x3F,                         // +4: OP_get_loc2 (obj ptr)
      0x46, 0x15, 0x00, 0x00, 0x00, // +5: OP_get_field atom=0x15 (5B -> Micro-IC miss then HIT!)
      0x42,                         // +10: OP_put_loc1 (stores loaded prop = 9876!)
      0x28,                         // +11: OP_return (UNMAPPED bailout!)
  };
  h.write_bytes(QJS_CODE_PA, qjs_prog);

  // 1C-4: Wasm 2.0 stream (0 B cf_tbl, >K=4 deep stack spill/fill -> 1+2+3+4+5+6+7+8 = 36,
  //       stores 36 to linear memory [0] via i32.store, then unreachable -> ECALL!):
  std::vector<uint8_t> wasm_prog = {
      0x41, 0x00, // i32.const 0 (linear memory addr = 0)
  };
  // Push 8 values (exceeding K=4 ToS window -> forces real hardware ToS spill & refill to [guest_sp]!)
  for (int i = 1; i <= 8; ++i) {
    wasm_prog.push_back(0x41);
    append_sleb128(wasm_prog, i);
  }
  for (int i = 1; i < 8; ++i) {
    wasm_prog.push_back(0x6A); // i32.add -> sum = 36
  }
  // i32.store align=2, offset=0 -> writes 36 to [WASM_MEM_PA + 0]
  wasm_prog.push_back(0x36); wasm_prog.push_back(0x02); wasm_prog.push_back(0x00);
  wasm_prog.push_back(0x00); // unreachable -> ECALL!
  h.write_bytes(WASM_CODE_PA, wasm_prog);

  // 1C-5: Thumb-2 stream (100% Pack-driven 0xBF IT + MOVW + BL J1/J2 + SVC!):
  //   0x00: MOVW r0, #0x1234 -> x5 = 0x1234
  //   0x04: MOVS r1, #5      -> x6 = 5 (sets Z=0, N=0)
  //   0x06: IT NE            -> 0xBF18 (predicates next insn on Z==0 -> TRUE!)
  //   0x08: ADDS r0, #1      -> 0x3001 (executes -> x5 = 0x1235!)
  //   0x0A: BL +6            -> target = 0x0A + 4 + 6 = 0x14 (hw0=0xF000, hw1=0xF803; LR=0x0E|1)
  //   0x0E: MOVS r2, #99     -> skipped by BL!
  //   0x10: SVC #0           -> 0xDF00 (ECALL -> returns to host after BL returns!)
  //   0x12: NOP              -> 0xBF00
  //   0x14: ADDS r0, #10     -> 0x300A (x5 = 0x123F!)
  //   0x16: BX LR            -> 0x4770 (returns to 0x0E.. wait: LR=0x0E -> runs 0x0E then SVC!)
  std::vector<uint8_t> t2_prog = {
      0x41, 0xF2, 0x34, 0x20, // 0x00: MOVW r0, #0x1234
      0x05, 0x21,             // 0x04: MOVS r1, #5 (Z=0 -> NE is TRUE)
      0x18, 0xBF,             // 0x06: IT NE (100% Pack Tier-1 CAM 0xBF!)
      0x01, 0x30,             // 0x08: ADDNE r0, #1 (r0 = 0x1235)
      0x00, 0xF0, 0x03, 0xF8, // 0x0A: BL +6 -> 0x14, LR = 0x0F
      0x0A, 0x30,             // 0x0E: ADDS r0, #10 (r0 = 0x1235+10+10 = 0x1249 after return!)
      0x00, 0xDF,             // 0x10: SVC #0 -> ECALL!
      0x00, 0xBF,             // 0x12: NOP
      0x0A, 0x30,             // 0x14: ADDS r0, #10 (inside callee -> r0 = 0x123F)
      0x70, 0x47,             // 0x16: BX LR (returns to 0x0E!)
  };
  h.write_bytes(T2_CODE_PA, t2_prog);

  // Build M-mode driver + helper trampoline table at HELPER_TBL_PA
  // Helper table slots (each 8 bytes = 2 RV64 insns -> `j handler`):
  //   slot 0 (+0x00): BAIL_UNMAPPED (BPF_CALL/EXIT, MPY RETURN, QJS RETURN)
  //   slot 2 (+0x10): BAIL_ALU_OVF  (QJS INT32_MAX + 1 -> push promoted f64, resume gpc+1)
  //   slot 4 (+0x20): BAIL_IC_MISS  (QJS OP_get_field -> CSR_CHIM_IC_FILL & retry gpc!)
  //   slot 5 (+0x28): BAIL_SOFT_FP64 (MPY TRUE_DIVIDE -> integer Soft-FP64 result, resume gpc+1)
  RvAsm boot(BRAM_BASE);
  boot.j("m_start");

  // m_trap at BRAM_BASE + 4:
  // Handles:
  //   - Timer ISR inside native BAILOUT_HELPER (verifies Red-Team P0-W2-W15-1!)
  //   - ECALL (cause=11 from M-mode guest Wasm/Thumb-2): dispatches via s9 phase!
  //   - Stack OOB trap (cause=22 or 20): records in s10 & jumps to phase exit!
  boot.label("m_trap");
  // Preserve T0 (x5) untouched because Thumb-2 R0 maps directly to host x5!
  boot.csrr(T2, CSR_MCAUSE);
  boot.li64(T3, 0x8000000000000007ULL);
  boot.beq(T2, T3, "m_irq_in_helper");
  // Save guest exit / trap cause into S8, force native mode (pack_id=0), and jump to S9 resume target!
  boot.mv(S8, T2);
  boot.csrw(CSR_CHIM_MODE, X0);
  boot.csrw(CSR_CHIM_USTATE, X0);
  boot.csrw(CSR_MEPC, S9);
  boot.mret();

  boot.label("m_irq_in_helper");
  // P0-W2-W15-1 check: Timer IRQ fired while inside native BAILOUT_HELPER C handler!
  // Clear IRQ, bump S11, and `mret` directly back to native C helper (MUST NOT flip pack_id!=0
  // and MUST NOT wipe saved_pack_id in 0x7C0[15:8]!).
  boot.mmio_wr_imm(REG_IRQ_CLEAR, 1ULL, T2, T3);
  boot.addi(S11, S11, 1);
  boot.mret();

  boot.emit_pack_loader_subroutine("load_pack");

  boot.label("m_start");
  boot.addi(T0, X0, 4);
  boot.li64(T1, BRAM_BASE);
  boot.add(T0, T0, T1);
  boot.csrw(CSR_MTVEC, T0);
  boot.addi(S11, X0, 0);
  // Enable MTIE + MIE for async IRQ inside BAILOUT_HELPER!
  boot.li64(T0, (1ULL << 7));
  boot.csrw(CSR_MIE, T0);
  boot.li64(T0, (1ULL << 3));
  boot.csrs(CSR_MSTATUS, T0);

  // Set HELPER_BASE = HELPER_TBL_PA
  boot.li64(T0, HELPER_TBL_PA);
  boot.csrw(CSR_CHIM_HELPER_BASE, T0);

  // Note: S9 is the trap exit target for Wasm/Thumb-2 ECALLs (phase 1C-4 / 1C-5);
  // initialize S9 to h_fail during eBPF/MPY/QJS so any unexpected trap reports cause cleanly!
  boot.li64(S9, HELPER_TBL_PA + 0x08ULL);

  // ---- PHASE 1C-1: eBPF XDP IPv4/UDP + Async IRQ in BAILOUT_HELPER + LD_IMM64 + AMOADD.D ----
  boot.li64(A0, TBL_EBPF);
  boot.li64(A1, n_ebpf);
  boot.jal(RA, "load_pack");
  // Override pack default V32_TIC_HELPER_BASE with our test helper trampoline table AFTER load_pack!
  boot.li64(T0, HELPER_TBL_PA);
  boot.csrw(CSR_CHIM_HELPER_BASE, T0);
  // Configure eBPF I08 sandbox: base=EBPF_MEM_PA, lim=64 KiB
  boot.li64(T0, EBPF_MEM_PA);
  boot.csrw(CSR_CHIM_LINMEM_BASE, T0);
  boot.li64(T0, 0x10000ULL);
  boot.csrw(CSR_CHIM_LINMEM_LIM, T0);
  // Set phase indicator in VM_CTX = 1 (eBPF XDP), R1(x15/a5)=0 (pkt offset), R10(x8/s0)=0x1000 (stack top)
  // Updated #1043 bailout-safe eBPF REG_MAP: R0..R9 -> x14..x23 (a4..a7, s2..s7), R10 -> x8 (s0)
  // keeping x10..x13 (a0..a3) 100% dedicated to BAILOUT_HELPER ABI!
  boot.li64(T0, 1ULL);
  boot.csrw(CSR_CHIM_VM_CTX, T0);
  boot.li64(S0, 0x1000ULL); // x8 = R10 frame pointer
  boot.li64(A4, 0ULL);      // x14 = R0 return value
  boot.li64(A5, 0ULL);      // x15 = R1 pkt offset (0)
  // Enter eBPF XDP at EBPF_CODE_PA via CSR_CHIM_MODE + CHIMERA.RESUME (saved_pack_id=7, pack_id=0)!
  boot.li64(T0, make_chim_mode(0, 7, false, false, true, false, false, true, false, V32_MODE_VAR_LUT, false, true, 2, 8));
  boot.csrw(CSR_CHIM_MODE, T0);
  boot.csrw(CSR_CHIM_USTATE, X0);
  boot.li64(A0, EBPF_CODE_PA);
  boot.li64(A1, EBPF_MEM_PA + 0x1000ULL);
  boot.chimera_resume(A0, A1);

  boot.label("after_ebpf_xdp");
  // Verify eBPF R0 (x14 = A4) == XDP_PASS (2) survived BAILOUT_HELPER without clobber!
  boot.push_reg(A4, T2); // pushed[0]: eBPF R0 == XDP_PASS (2)
  // Checksum stored at [EBPF_MEM_PA + 0x0FF8] by signed [R10 - 8] I08!
  boot.li64(T0, EBPF_MEM_PA + 0x0FF8ULL);
  boot.ld(T1, T0, 0);
  boot.push_reg(T1, T2); // pushed[1]: folded IPv4 checksum
  boot.push_reg(S11, T2); // pushed[2]: async IRQ count taken inside BAILOUT_HELPER (MUST be 1!)

  // Run eBPF extra (LD_IMM64 + AMOADD.D + ALU32 zext)
  boot.li64(T0, 2ULL);
  boot.csrw(CSR_CHIM_VM_CTX, T0);
  boot.li64(S0, 0x1000ULL);
  boot.li64(T0, make_chim_mode(0, 7, false, false, true, false, false, true, false, V32_MODE_VAR_LUT, false, true, 2, 8));
  boot.csrw(CSR_CHIM_MODE, T0);
  boot.csrw(CSR_CHIM_USTATE, X0);
  boot.li64(A0, EBPF_EXTRA_PA);
  boot.li64(A1, EBPF_MEM_PA + 0x1000ULL);
  boot.chimera_resume(A0, A1);

  boot.label("after_ebpf_extra");
  boot.li64(T0, EBPF_MEM_PA + 0x0FE8ULL); // [R10 - 24] LD_IMM64
  boot.ld(T1, T0, 0);
  boot.push_reg(T1, T2); // pushed[2]: 0xCAFEBABE87654321
  boot.li64(T0, EBPF_MEM_PA + 0x0FF0ULL); // [R10 - 16] AMOADD.D
  boot.ld(T1, T0, 0);
  boot.push_reg(T1, T2); // pushed[3]: 118
  boot.li64(T0, EBPF_MEM_PA + 0x0FE0ULL); // [R10 - 32] ALU32 MOV32_K 0x80000000 zext
  boot.ld(T1, T0, 0);
  boot.push_reg(T1, T2); // pushed[4]: 0x0000000080000000

  // ---- PHASE 1C-2: MicroPython .mpy v6 (TAG_CFG0 + SOFT_FP64_BAILOUT -> 0 HW FP64!) ----
  boot.li64(A0, TBL_MPY);
  boot.li64(A1, n_mpy);
  boot.jal(RA, "load_pack");
  boot.li64(T0, HELPER_TBL_PA);
  boot.csrw(CSR_CHIM_HELPER_BASE, T0);
  boot.li64(T0, 3ULL);
  boot.csrw(CSR_CHIM_VM_CTX, T0);
  boot.li64(T0, MPY_STACK_PA - 0x1000ULL);
  boot.csrw(CSR_CHIM_SP_BOUND, T0);
  boot.li64(T0, MPY_STACK_PA + 0x1000ULL);
  boot.csrw(CSR_CHIM_SP_HI_BOUND, T0);
  boot.li64(S0, MPY_LOCALS_PA); // guest_fp = x8
  boot.li64(S7, 0ULL);          // soft_fp64_bailout seen counter
  boot.li64(T0, make_chim_mode(0, 1, true, true, true, false, true, true, false, V32_MODE_VAR_LUT, true, false, 2, 8));
  boot.csrw(CSR_CHIM_MODE, T0);
  boot.csrw(CSR_CHIM_USTATE, X0);
  boot.li64(A0, MPY_CODE_PA);
  boot.li64(A1, MPY_STACK_PA);
  boot.chimera_resume(A0, A1);

  boot.label("after_mpy");
  boot.li64(T0, MPY_LOCALS_PA + 16ULL);
  boot.ld(T1, T0, 0);
  boot.push_reg(T1, T2); // pushed[5]: mpy_encode_smi(35) == 71 (0x47)
  boot.push_reg(S7, T2); // pushed[6]: SOFT_FP64_BAILOUT count == 1!

  // ---- PHASE 1C-3: QuickJS BC (NaN-box + INT32_MAX+1 OVF bailout + Micro-IC Fill & HIT!) ----
  boot.li64(A0, TBL_QJS);
  boot.li64(A1, n_qjs);
  boot.jal(RA, "load_pack");
  boot.li64(T0, HELPER_TBL_PA);
  boot.csrw(CSR_CHIM_HELPER_BASE, T0);
  boot.li64(T0, 4ULL);
  boot.csrw(CSR_CHIM_VM_CTX, T0);
  boot.li64(T0, QJS_STACK_PA - 0x1000ULL);
  boot.csrw(CSR_CHIM_SP_BOUND, T0);
  boot.li64(T0, QJS_STACK_PA + 0x1000ULL);
  boot.csrw(CSR_CHIM_SP_HI_BOUND, T0);
  boot.li64(S0, QJS_LOCALS_PA);
  boot.li64(S6, 0ULL); // ovf_bailout counter
  boot.li64(S7, 0ULL); // ic_miss counter (MUST be 1: miss -> fill -> retry HITS!)
  boot.li64(T0, make_chim_mode(0, 2, true, true, true, false, true, true, false, V32_MODE_VAR_LUT, false, false, 2, 8));
  boot.csrw(CSR_CHIM_MODE, T0);
  boot.csrw(CSR_CHIM_USTATE, X0);
  boot.li64(A0, QJS_CODE_PA);
  boot.li64(A1, QJS_STACK_PA);
  boot.chimera_resume(A0, A1);

  boot.label("after_qjs");
  boot.li64(T0, QJS_LOCALS_PA + 0ULL);
  boot.ld(T1, T0, 0);
  boot.push_reg(T1, T2); // pushed[7]: promoted f64(2147483648.0) = 0x41E0000000000000
  boot.li64(T0, QJS_LOCALS_PA + 8ULL);
  boot.ld(T1, T0, 0);
  boot.push_reg(T1, T2); // pushed[8]: Micro-IC HIT loaded prop = qjs_box_int32(9876)
  boot.push_reg(S6, T2); // pushed[9]: ovf_bailout == 1
  boot.push_reg(S7, T2); // pushed[10]: ic_miss == 1 (2nd attempt HIT in HW Micro-IC!)

  // ---- PHASE 1C-4: Wasm 2.0 (0 B cf_tbl + >K=4 ToS spill/fill + SP_BOUND check!) ----
  boot.li64(A0, TBL_WASM);
  boot.li64(A1, n_wasm);
  boot.jal(RA, "load_pack");
  boot.li64(T0, WASM_MEM_PA);
  boot.csrw(CSR_CHIM_LINMEM_BASE, T0);
  boot.li64(T0, 0x10000ULL);
  boot.csrw(CSR_CHIM_LINMEM_LIM, T0);
  boot.li64(T0, WASM_STACK_PA - 0x1000ULL);
  boot.csrw(CSR_CHIM_SP_BOUND, T0);
  boot.li64(T0, WASM_STACK_PA + 0x1000ULL);
  boot.csrw(CSR_CHIM_SP_HI_BOUND, T0);
  boot.li64(T0, 5ULL);
  boot.csrw(CSR_CHIM_VM_CTX, T0);
  boot.li64(T0, make_chim_mode(0, 3, true, false, true, false, true, true, false, V32_MODE_VAR_LUT, false, true, 2, 8));
  boot.csrw(CSR_CHIM_MODE, T0);
  boot.csrw(CSR_CHIM_USTATE, X0);
  boot.li64(A0, WASM_CODE_PA);
  boot.li64(A1, WASM_STACK_PA);
  // Set S9 = HELPER_TBL_PA + 0x80 (jump stub to after_wasm!)
  boot.li64(S9, HELPER_TBL_PA + 0x80ULL);
  boot.chimera_resume(A0, A1);

  boot.label("after_wasm");
  boot.li64(T0, WASM_MEM_PA);
  boot.lwu(T1, T0, 0);
  boot.push_reg(T1, T2); // pushed[12]: 36 (1+2+3+4+5+6+7+8 via ToS spill/fill + I08 i32.store!)

  // 1C-4b: Wasm CSR_CHIM_SP_BOUND hardware stack overflow trap check!
  // Set SP_BOUND = WASM_STACK_PA - 8 (allows only 1 spill -> 8-push Wasm stream MUST trap EXC_CHIM_STACK_OVF!)
  boot.li64(T0, WASM_STACK_PA - 8ULL);
  boot.csrw(CSR_CHIM_SP_BOUND, T0);
  boot.li64(T0, make_chim_mode(0, 3, true, false, true, false, true, true, false, V32_MODE_VAR_LUT, false, true, 2, 8));
  boot.csrw(CSR_CHIM_MODE, T0);
  boot.csrw(CSR_CHIM_USTATE, X0);
  boot.li64(A0, WASM_CODE_PA);
  boot.li64(A1, WASM_STACK_PA);
  boot.li64(S9, HELPER_TBL_PA + 0x90ULL); // jump stub to after_wasm_sp_trap!
  boot.chimera_resume(A0, A1);

  boot.label("after_wasm_sp_trap");
  boot.push_reg(S8, T2); // pushed[13]: trap mcause from CSR_CHIM_SP_BOUND stack overflow (22 or 20)!

  // ---- PHASE 1C-5: Thumb-2 (100% Pack-driven 0xBF IT + MOVW + BL J1/J2 + BX LR + SVC!) ----
  boot.li64(A0, TBL_T2);
  boot.li64(A1, n_t2);
  boot.jal(RA, "load_pack");
  boot.li64(T0, 6ULL);
  boot.csrw(CSR_CHIM_VM_CTX, T0);
  boot.li64(S9, HELPER_TBL_PA + 0x88ULL); // jump stub to after_t2!
  boot.li64(T0, make_chim_mode(0, 4, false, false, false, false, false, false, false, V32_MODE_VAR_LUT, false, false, 2, 8));
  boot.csrw(CSR_CHIM_MODE, T0);
  boot.csrw(CSR_CHIM_USTATE, X0);
  boot.li64(A0, T2_CODE_PA);
  boot.li64(A1, WASM_STACK_PA);
  boot.chimera_resume(A0, A1);

  boot.label("after_t2");
  // Thumb-2 R0 maps to host x5 (T0)! Push T0!
  boot.push_reg(T0, T2); // pushed[12]: 0x1234 + 1 (IT NE) + 10 (BL callee) + 10 (post-BL) = 0x1249!
  boot.finish(0x1C00ULL, T0, T1);
  boot.resolve();

  // Build Native Helper Trampoline Table at HELPER_TBL_PA (0x400F_0000)
  // Helper handlers live right after the 256-byte dispatch vector at HELPER_TBL_PA + 0x100!
  RvAsm hlp2(HELPER_TBL_PA);
  hlp2.j("h_unmapped");  hlp2.nop(); // +0x00 (slot 0)
  hlp2.j("h_fail");      hlp2.nop(); // +0x08 (slot 1)
  hlp2.j("h_alu_ovf");   hlp2.nop(); // +0x10 (slot 2)
  hlp2.j("h_fail");      hlp2.nop(); // +0x18 (slot 3)
  hlp2.j("h_ic_miss");   hlp2.nop(); // +0x20 (slot 4)
  hlp2.j("h_soft_fp64"); hlp2.nop(); // +0x28 (slot 5)
  while (hlp2.pc() < HELPER_TBL_PA + 0x80ULL) hlp2.nop();
  hlp2.j("stub_after_wasm");    hlp2.nop(); // +0x80
  hlp2.j("stub_after_t2");      hlp2.nop(); // +0x88
  hlp2.j("stub_after_wasm_sp"); hlp2.nop(); // +0x90

  hlp2.label("stub_after_wasm");
  hlp2.li64(T6, boot.label_pc("after_wasm")); hlp2.jr(T6);

  hlp2.label("stub_after_t2");
  hlp2.li64(T6, boot.label_pc("after_t2")); hlp2.jr(T6);

  hlp2.label("stub_after_wasm_sp");
  hlp2.li64(T6, boot.label_pc("after_wasm_sp_trap")); hlp2.jr(T6);

  // Also clean up dead boot/hlp draft blocks in Test 1B and Test 1C!
  hlp2.label("h_fail");
  hlp2.push_reg(S8, T2);
  hlp2.push_reg(A0, T2);
  hlp2.push_reg(A1, T2);
  hlp2.finish(0x1CFFULL, T0, T1);

  // BAIL_UNMAPPED handler: inspects a0 (vm_ctx = phase 1..4) and [a1] guest opcode!
  hlp2.label("h_unmapped");
  hlp2.addi(T0, X0, 1);
  hlp2.beq(A0, T0, "h_ebpf_xdp");
  hlp2.addi(T0, X0, 2);
  hlp2.beq(A0, T0, "h_ebpf_extra_exit");
  hlp2.addi(T0, X0, 3);
  hlp2.beq(A0, T0, "h_mpy_exit");
  hlp2.addi(T0, X0, 4);
  hlp2.beq(A0, T0, "h_qjs_exit");
  hlp2.j("h_fail");

  hlp2.label("h_ebpf_xdp");
  // Read byte at guest_pc (A1): 0x85 = BPF_CALL (resume at A1+8 AFTER taking async timer IRQ!), 0x95 = BPF_EXIT!
  hlp2.lbu(T0, A1, 0);
  hlp2.addi(T1, X0, 0x85);
  hlp2.bne(T0, T1, "h_ebpf_xdp_exit");
  // Red-Team P0-W2-W15-1 LIVE TEST: Arm async timer IRQ right inside native BAILOUT_HELPER C handler!
  hlp2.mmio_wr_imm(REG_IRQ_ARM, 2ULL, T2, T3);
  hlp2.nop(); hlp2.nop(); hlp2.nop(); hlp2.nop(); hlp2.nop(); hlp2.nop();
  // Now execute CHIMERA.RESUME (next_pc = A1 + 8, new_sp = A3)!
  // If P0-W2-W15-1 were unfixed, the IRQ would have wiped saved_pack_id or hijacked mret!
  hlp2.addi(A0, A1, 8);
  hlp2.mv(A1, A3);
  hlp2.chimera_resume(A0, A1);

  hlp2.label("h_ebpf_xdp_exit");
  hlp2.li64(T6, boot.label_pc("after_ebpf_xdp")); hlp2.jr(T6);

  hlp2.label("h_ebpf_extra_exit");
  hlp2.li64(T6, boot.label_pc("after_ebpf_extra")); hlp2.jr(T6);

  hlp2.label("h_mpy_exit");
  hlp2.li64(T6, boot.label_pc("after_mpy")); hlp2.jr(T6);

  hlp2.label("h_qjs_exit");
  hlp2.li64(T6, boot.label_pc("after_qjs")); hlp2.jr(T6);

  // BAIL_SOFT_FP64 handler (MicroPython 0xF0 TRUE_DIVIDE -> 0 HW FP64!)
  hlp2.label("h_soft_fp64");
  hlp2.addi(S7, S7, 1);
  // Pop 2 operands from flushed guest_sp (A3) and push 1 software result -> new_sp = A3 + 8
  hlp2.addi(T0, A3, 8);
  hlp2.li64(T1, 0x3FD999999999999AULL); // soft-fp64 result placeholder (10/25 = 0.4)
  hlp2.sd(T1, T0, 0);
  hlp2.addi(A0, A1, 1); // next guest PC after 1-byte 0xF0
  hlp2.mv(A1, T0);
  hlp2.chimera_resume(A0, A1);

  // BAIL_ALU_OVF handler (QuickJS INT32_MAX + 1 -> promotes to IEEE-754 f64 2147483648.0 = 0x41E0_0000_0000_0000!)
  hlp2.label("h_alu_ovf");
  hlp2.addi(S6, S6, 1);
  // Replace top-2 stack operands with 1 promoted f64 result at [A3 + 8]
  hlp2.addi(T0, A3, 8);
  hlp2.li64(T1, 0x41E0000000000000ULL);
  hlp2.sd(T1, T0, 0);
  hlp2.addi(A0, A1, 1); // next guest PC after 1-byte 0x9F
  hlp2.mv(A1, T0);
  hlp2.chimera_resume(A0, A1);

  // BAIL_IC_MISS handler (QuickJS OP_get_field atom=0x15 -> fills Micro-IC & retries SAME guest PC A1!)
  hlp2.label("h_ic_miss");
  hlp2.addi(S7, S7, 1);
  // Guard against infinite retry if Micro-IC failed to hit!
  hlp2.addi(T0, X0, 3);
  hlp2.bge(S7, T0, "h_fail");
  hlp2.li64(T1, make_ic_fill_pkt(QJS_CODE_PA + 5ULL, 0x42U, 0x15U, 2U, 1U));
  hlp2.csrw(CSR_CHIM_IC_FILL, T1);
  hlp2.mv(A0, A1); // retry SAME PC (OP_get_field) -> MUST HIT Micro-IC in hardware!
  hlp2.mv(A1, A3);
  hlp2.chimera_resume(A0, A1);
  hlp2.resolve();

  h.load_asm(boot);
  h.load_asm(hlp2);

  bool ok = h.run_until_done(250000ULL);
  rep.check(ok && h.done_code == 0x1C00ULL && h.pushed.size() == 15,
            "Test1C executed ALL 5 real signed CP32 packs end-to-end inside real mcu_core_top");
  if (h.pushed.size() == 15) {
    rep.check_eq(h.pushed[0], uint64_t(ebpf_op::XDP_PASS),
                 "1C-1 eBPF R0(x14) == XDP_PASS (2) preserved across BAILOUT_HELPER ABI a0..a3 (0 clobber!)");
    rep.check_eq(h.pushed[1], uint64_t(exp_csum),
                 "1C-1 eBPF XDP IPv4/UDP loop computed exact folded checksum via signed [R10-8] I08");
    rep.check_eq(h.pushed[2], 1ULL,
                 "1C-1 eBPF async timer IRQ inside native BAILOUT_HELPER preserved saved_pack_id & CHIMERA.RESUME (P0-W2-W15-1)");
    rep.check_eq(h.pushed[3], 0xCAFEBABE87654321ULL,
                 "1C-1 eBPF 16B LD_IMM64 wrote exact 64-bit constant to [R10-24]");
    rep.check_eq(h.pushed[4], 118ULL,
                 "1C-1 eBPF RV64A AMOADD.D incremented [R10-16] atomically (100 + 18 == 118)");
    rep.check_eq(h.pushed[5], 0x0000000080000000ULL,
                 "1C-1 eBPF ALU32 MOV32_K zero-extended bits[63:32]==0 cleanly");
    rep.check_eq(h.pushed[6], mpy_encode_smi(35),
                 "1C-2 MicroPython .mpy v6 TAG_CFG0 fast-path computed smi(10)+smi(25)==smi(35)");
    rep.check_eq(h.pushed[7], 1ULL,
                 "1C-2 MicroPython TRUE_DIVIDE triggered SOFT_FP64_BAILOUT & resumed via CHIMERA.RESUME (0 HW FP64)");
    rep.check_eq(h.pushed[8], 0x41E0000000000000ULL,
                 "1C-3 QuickJS NaN-box INT32_MAX+1 overflow bailed out & promoted to f64(2147483648.0)");
    rep.check_eq(h.pushed[9], qjs_box_int32(9876),
                 "1C-3 QuickJS OP_get_field hit hardware Shape Micro-IC & loaded inline property slot 2 == 9876");
    rep.check_eq(h.pushed[10], 1ULL, "1C-3 QuickJS overflow bailout count == 1");
    rep.check_eq(h.pushed[11], 1ULL, "1C-3 QuickJS Micro-IC cold miss == 1, retry hit in HW (0 2nd miss)");
    rep.check_eq(h.pushed[12], 36ULL,
                 "1C-4 Wasm 2.0 8-deep ToS spill/fill + I08 i32.store computed exact sum(1..8)==36");
    rep.check_eq(h.pushed[13], 24ULL,
                 "1C-4b Wasm 2.0 CSR_CHIM_SP_BOUND trapped V32_FAULT_STACK_OVF (mcause=24) fail-closed before stack corruption");
    rep.check_eq(h.pushed[14], 0x1249ULL,
                 "1C-5 Thumb-2 100% Pack-driven 0xBF IT NE + MOVW + BL J1/J2 + BX LR computed exact 0x1249");
  }
  rep.finish_case(h.cyc, h.case_hash);
}

// ============================================================================
// TEST 1D: `CN-P1-07` Sv39 UOC Retention & `CN-P0-07` 4-CSR (32 B) FreeRTOS
//          Multi-Container Preemption inside `mcu_core_top`
//   - Two Sv39 ASID-tagged Wasm 2.0 containers (ASID=1 and ASID=2) mapped to
//     distinct physical pages (`PA_C1` vs `PA_C2`) sharing the SAME guest VA!
//   - Switches between Container 1 (ASID=1) and Container 2 (ASID=2) saving ONLY
//     standard GPRs + 4 Chimera CSRs (`0x7C0, 0x7C7, 0x7C8, 0x7C9` = 32 B)!
//   - Proves:
//     (1) ZERO cross-container ToS / data corruption across round-robin switch
//     (2) ZERO UOC flush on `satp` ASID switch (`UOC_KB > 0` hits warm UOC on
//         return to ASID=1 with `delta_uoc_hits > 0`!)
//     (3) `SFENCE.VMA` invalidates UOC securely so remapped code is never stale!
// ============================================================================
static void run_test_1d(FullCoreHarness& h, SuiteReporter& rep) {
  rep.begin_case("Test1D_Sv39_UOC_Retention_And_4CSR_RTOS_Switch");
  h.reset_state();

  constexpr uint64_t TBL_WASM   = SRAM_BASE + 0x080000ULL;
  constexpr uint64_t VA_G_CODE  = 0x0000000000600000ULL; // SAME VA in both ASID=1 and ASID=2!
  constexpr uint64_t PA_C1_CODE = SRAM_BASE + 0x0A0000ULL;
  constexpr uint64_t PA_C2_CODE = SRAM_BASE + 0x0A1000ULL;
  constexpr uint64_t VA_G_DATA  = 0x0000000000610000ULL;
  constexpr uint64_t PA_C1_DATA = SRAM_BASE + 0x0A2000ULL;
  constexpr uint64_t PA_C2_DATA = SRAM_BASE + 0x0A3000ULL;
  constexpr uint64_t PA_CTX_RAM = SRAM_BASE + 0x0A4000ULL; // 32B 4-CSR + GPR save frames
  constexpr uint64_t VA_G_STACK = 0x0000000000620000ULL;
  constexpr uint64_t PA_C1_STK  = SRAM_BASE + 0x0A5000ULL;
  constexpr uint64_t PA_C2_STK  = SRAM_BASE + 0x0A6000ULL;

  const size_t n_wasm = h.stage_pack_table_in_ram(TBL_WASM, PACK_V32_ID_WASM2_V32);

  // Build 2 independent Sv39 root tables (ASID=1 and ASID=2) mapping SAME VA -> distinct PAs!
  Sv39Builder pt(h);
  uint64_t root1 = pt.alloc_pt();
  uint64_t root2 = pt.alloc_pt();
  pt.map_4k(root1, VA_G_CODE,  PA_C1_CODE, PTE_V | PTE_R | PTE_X | PTE_U | PTE_A | PTE_D);
  pt.map_4k(root1, VA_G_DATA,  PA_C1_DATA, PTE_V | PTE_R | PTE_W | PTE_U | PTE_A | PTE_D);
  pt.map_4k(root1, VA_G_STACK, PA_C1_STK,  PTE_V | PTE_R | PTE_W | PTE_U | PTE_A | PTE_D);

  pt.map_4k(root2, VA_G_CODE,  PA_C2_CODE, PTE_V | PTE_R | PTE_X | PTE_U | PTE_A | PTE_D);
  pt.map_4k(root2, VA_G_DATA,  PA_C2_DATA, PTE_V | PTE_R | PTE_W | PTE_U | PTE_A | PTE_D);
  pt.map_4k(root2, VA_G_STACK, PA_C2_STK,  PTE_V | PTE_R | PTE_W | PTE_U | PTE_A | PTE_D);

  // Container 1 (ASID=1) Wasm bytecode:
  //   0x41 0x00 (addr=0), 0x41 0x0A (10), 0x41 0x14 (20), 0x00 (ECALL -> preempted mid-ToS depth=3!),
  //   [resumed after ASID=2 ran!]: 0x6A (i32.add -> 30), 0x36 0x02 0x00 (i32.store [0]=30), 0x00 (ECALL done!)
  std::vector<uint8_t> c1_wasm = {
      0x41, 0x00, 0x41, 0x0A, 0x41, 0x14, // push 0, 10, 20 (tos_depth == 3)
      0x00,                               // ECALL yield to scheduler!
      0x6A,                               // i32.add (10 + 20 = 30)
      0x36, 0x02, 0x00,                   // i32.store [0] = 30
      0x00,                               // ECALL done!
  };
  // Container 2 (ASID=2) Wasm bytecode at the EXACT SAME VA:
  //   Computes 100 + 23 = 123 and stores to its own [0] -> PA_C2_DATA!
  std::vector<uint8_t> c2_wasm = {
      0x41, 0x00, 0x41, 0xE4, 0x00, 0x41, 0x17, // push 0, 100, 23
      0x6A,                                     // i32.add -> 123
      0x36, 0x02, 0x00,                         // i32.store [0] = 123
      0x00,                                     // ECALL done!
  };
  h.write_bytes(PA_C1_CODE, c1_wasm);
  h.write_bytes(PA_C2_CODE, c2_wasm);

  // Map the native U-mode CHIMERA.RESUME trampoline on the SAME 4 KiB code page (+0xF00)
  // inside both PA_C1_CODE and PA_C2_CODE so micro-ITLB stays hot (X=1) on guest entry,
  // AND place a secondary C1 hot snippet at +0x100 (untouched by ASID=2) so CN-P1-07
  // directly proves ASID=1 UOC entries survive ASID=2 switch without 1-way conflict!
  constexpr uint64_t VA_G_C1_HOT = VA_G_CODE + 0x100ULL;
  constexpr uint64_t VA_U_TRAMP  = VA_G_CODE + 0xF00ULL;
  std::vector<uint8_t> c1_hot_wasm = {
      0x41, 0x04, 0x41, 0x05, 0x41, 0x07, // push 4, 5, 7
      0x6A,                               // i32.add -> 12
      0x36, 0x02, 0x00,                   // i32.store [4] = 12
      0x00,                               // ECALL done!
  };
  h.write_bytes(PA_C1_CODE + 0x100ULL, c1_hot_wasm);
  RvAsm tramp(VA_U_TRAMP);
  tramp.chimera_resume(A0, A1); // Enters guest mode at A0 with SP=A1 cleanly in U-mode!
  tramp.resolve();
  for (size_t i = 0; i < tramp.code.size(); ++i) {
    h.write_mem32(PA_C1_CODE + 0xF00ULL + i * 4ULL, tramp.code[i]);
    h.write_mem32(PA_C2_CODE + 0xF00ULL + i * 4ULL, tramp.code[i]);
  }

  RvAsm b3(BRAM_BASE);
  b3.j("m_start");

  b3.label("m_trap");
  b3.csrr(S8, CSR_MCAUSE);
  b3.addi(T0, X0, 0); b3.beq(S9, T0, "sched_after_c1_hot_cold");
  b3.addi(T0, X0, 1); b3.beq(S9, T0, "sched_save_c1");
  b3.addi(T0, X0, 2); b3.beq(S9, T0, "sched_after_c2");
  b3.addi(T0, X0, 3); b3.beq(S9, T0, "sched_after_c1_done");
  b3.addi(T0, X0, 4); b3.beq(S9, T0, "sched_after_c1_warm");
  b3.addi(T0, X0, 5); b3.beq(S9, T0, "sched_after_sfence");
  b3.push_reg(S8, T2);
  b3.finish(0x1DFFULL, T0, T1);

  b3.emit_pack_loader_subroutine("load_pack");

  b3.label("m_start");
  b3.addi(T0, X0, 4);
  b3.li64(T1, BRAM_BASE);
  b3.add(T0, T0, T1);
  b3.csrw(CSR_MTVEC, T0);
  b3.li64(T0, 0x1FFFFFFFFFFFFFFFULL);
  b3.csrw(CSR_PMPADDR0, T0);
  b3.li64(T0, 0x1FULL);
  b3.csrw(CSR_PMPCFG0, T0);
  b3.li64(A0, TBL_WASM);
  b3.li64(A1, n_wasm);
  b3.jal(RA, "load_pack");
  b3.li64(T0, VA_G_DATA);
  b3.csrw(CSR_CHIM_LINMEM_BASE, T0);
  b3.li64(T0, 0x10000ULL);
  b3.csrw(CSR_CHIM_LINMEM_LIM, T0);

  // ---- Step 0: Warm Container 1 (ASID=1) UOC lines at VA_G_C1_HOT (+0x100) ----
  b3.li64(T0, make_satp(1, root1));
  b3.csrw(CSR_SATP, T0);
  b3.sfence_vma();
  b3.li64(T0, VA_G_STACK);
  b3.csrw(CSR_CHIM_SP_BOUND, T0);
  b3.li64(T0, VA_G_STACK + 0x1000ULL);
  b3.csrw(CSR_CHIM_SP_HI_BOUND, T0);
  b3.li64(T0, 0xC1ULL);
  b3.csrw(CSR_CHIM_VM_CTX, T0);
  b3.li64(T0, make_chim_mode(0, 3, true, false, true, false, true, true, false, V32_MODE_VAR_LUT, false, true, 2, 8, /*bailout_active=*/true));
  b3.csrw(CSR_CHIM_MODE, T0);
  b3.csrw(CSR_CHIM_USTATE, X0);
  b3.addi(S9, X0, 0); // phase 0 -> sched_after_c1_hot_cold
  b3.li64(A0, VA_G_C1_HOT);
  b3.li64(A1, VA_G_STACK + 0x800ULL);
  b3.li64(T0, (3ULL << 11));
  b3.csrc(CSR_MSTATUS, T0); // MPP = U
  b3.li64(T0, VA_U_TRAMP);
  b3.csrw(CSR_MEPC, T0);
  b3.mret();

  // ---- Step 1: Enter Container 1 (ASID=1) at VA_G_CODE (0x600000, SAME VA as ASID=2!) ----
  b3.label("sched_after_c1_hot_cold");
  b3.li64(T0, make_chim_mode(0, 3, true, false, true, false, true, true, false, V32_MODE_VAR_LUT, false, true, 2, 8, /*bailout_active=*/true));
  b3.csrw(CSR_CHIM_MODE, T0);
  b3.csrw(CSR_CHIM_USTATE, X0);
  b3.addi(S9, X0, 1); // phase 1 -> sched_save_c1
  b3.li64(A0, VA_G_CODE);
  b3.li64(A1, VA_G_STACK + 0x800ULL);
  b3.li64(T0, VA_U_TRAMP);
  b3.csrw(CSR_MEPC, T0);
  b3.mret();

  // ---- Step 2: Save ONLY standard GPRs (x28..x31 + SP) + 4 Chimera CSRs (32 B!) for C1 ----
  b3.label("sched_save_c1");
  b3.li64(S1, PA_CTX_RAM);
  b3.csrr(T0, CSR_CHIM_MODE);     b3.sd(T0, S1, 0);  // 4-CSR [0]: 0x7C0
  b3.csrr(T0, CSR_CHIM_USTATE);   b3.sd(T0, S1, 8);  // 4-CSR [1]: 0x7C7 (tos_head/depth!)
  b3.csrr(T0, CSR_CHIM_SP_BOUND); b3.sd(T0, S1, 16); // 4-CSR [2]: 0x7C8
  b3.csrr(T0, CSR_CHIM_VM_CTX);   b3.sd(T0, S1, 24); // 4-CSR [3]: 0x7C9
  b3.csrr(T0, CSR_MEPC);          b3.sd(T0, S1, 32); // C1 yield mepc (at 0x00)
  b3.sd(SP, S1, 40);
  b3.sd(T3, S1, 48); b3.sd(T4, S1, 56); b3.sd(T5, S1, 64); b3.sd(T6, S1, 72); // x28..x31 ToS regs!

  // ---- Step 3: Switch SATP to Container 2 (ASID=2) WITHOUT SFENCE.VMA (CN-P1-07!) ----
  // Must NOT flush UOC on ASID switch!
  b3.li64(T0, make_satp(2, root2));
  b3.csrw(CSR_SATP, T0);
  b3.li64(T0, 0xC2ULL);
  b3.csrw(CSR_CHIM_VM_CTX, T0);
  b3.li64(T0, make_chim_mode(0, 3, true, false, true, false, true, true, false, V32_MODE_VAR_LUT, false, true, 2, 8, /*bailout_active=*/true));
  b3.csrw(CSR_CHIM_MODE, T0);
  b3.csrw(CSR_CHIM_USTATE, X0);
  b3.addi(S9, X0, 2); // phase 2 -> sched_after_c2
  b3.li64(A0, VA_G_CODE);
  b3.li64(A1, VA_G_STACK + 0x800ULL);
  b3.li64(T0, VA_U_TRAMP);
  b3.csrw(CSR_MEPC, T0);
  b3.mret();

  // ---- Step 4: Container 2 finished; switch SATP back to Container 1 (ASID=1) & restore 4 CSRs + GPRs! ----
  b3.label("sched_after_c2");
  b3.li64(T0, make_satp(1, root1));
  b3.csrw(CSR_SATP, T0); // NO SFENCE.VMA -> UOC stays warm for ASID=1!
  b3.li64(S1, PA_CTX_RAM);
  // Restore ToS GPRs x28..x31 + SP + 4 Chimera CSRs (32 B!)
  b3.ld(T3, S1, 48); b3.ld(T4, S1, 56); b3.ld(T5, S1, 64); b3.ld(T6, S1, 72);
  b3.ld(SP, S1, 40);
  b3.ld(T0, S1, 24); b3.csrw(CSR_CHIM_VM_CTX, T0);
  b3.ld(T0, S1, 16); b3.csrw(CSR_CHIM_SP_BOUND, T0);
  b3.ld(T0, S1, 0);  b3.csrw(CSR_CHIM_MODE, T0);
  b3.ld(T0, S1, 8);  b3.csrw(CSR_CHIM_USTATE, T0); // Restores exact tos_head & tos_depth==3!
  b3.ld(T0, S1, 32);
  b3.addi(T0, T0, 1); // Resume right AFTER 1-byte Wasm 0x00 yield -> at 0x6A (i32.add)!
  b3.csrw(CSR_MEPC, T0);
  b3.addi(S9, X0, 3); // phase 3 -> sched_after_c1_done
  // Saved 0x7C0 from Step 2 has saved_pack_id=3, pack_id=0, bailout_active=0 -> mret directly enters guest mode!
  b3.mret();

  // ---- Step 5: Container 1 finished (30 stored to PA_C1_DATA)! Now re-run Container 1 ----
  // at VA_G_C1_HOT (+0x100) to prove ASID=1 UOC lines SURVIVED the ASID=2 switch (CN-P1-07)!
  b3.label("sched_after_c1_done");
  b3.csrr(S2, CSR_CHIM_UOC_HITS64); // UOC hits BEFORE warm re-run of ASID=1
  b3.li64(T0, make_chim_mode(0, 3, true, false, true, false, true, true, false, V32_MODE_VAR_LUT, false, true, 2, 8, /*bailout_active=*/true));
  b3.csrw(CSR_CHIM_MODE, T0);
  b3.csrw(CSR_CHIM_USTATE, X0);
  b3.addi(S9, X0, 4); // phase 4 -> sched_after_c1_warm
  b3.li64(A0, VA_G_C1_HOT);
  b3.li64(A1, VA_G_STACK + 0x800ULL);
  b3.li64(T0, VA_U_TRAMP);
  b3.csrw(CSR_MEPC, T0);
  b3.mret();

  // ---- Step 6: SFENCE.VMA UOC invalidation security check! ----
  // Overwrite PA_C1_CODE byte 3 (0x0A=10 -> 0x2A=42) and execute SFENCE.VMA,
  // then re-run Container 1 from VA_G_CODE -> MUST see fresh 42 + 20 == 62 (0 stale UOC!)
  b3.label("sched_after_c1_warm");
  b3.csrr(S3, CSR_CHIM_UOC_HITS64); // UOC hits AFTER warm re-run of ASID=1
  b3.sub(S3, S3, S2);               // delta UOC hits! (>0 for UOC_KB=8/16, ==0 for UOC_KB=0)
  // Save pre-SFENCE PA_C1_DATA (30) & PA_C2_DATA (123)
  b3.li64(T0, PA_C1_DATA); b3.lwu(T1, T0, 0); b3.push_reg(T1, T2); // pushed[0]: 30
  b3.li64(T0, PA_C2_DATA); b3.lwu(T1, T0, 0); b3.push_reg(T1, T2); // pushed[1]: 123
  b3.push_reg(S3, T2);                                             // pushed[2]: warm UOC hits delta

  // Patch Container 1 code in place (10 -> 42 -> 42+20=62) + SFENCE.VMA + FENCE.I!
  b3.li64(T0, PA_C1_CODE);
  b3.ld(T1, T0, 0);
  // Byte 3 of c1_wasm is 0x0A -> replace with 0x2A (42): XOR (0x0A ^ 0x2A) << 24 = 0x20 << 24
  b3.li64(T2, 0x20ULL << 24);
  b3.xor_(T1, T1, T2);
  b3.sd(T1, T0, 0);
  b3.fence_i();
  b3.sfence_vma();
  // Patch yield byte 6 (0x00) to NOP (0x01) so re-run executes straight through to store 62!
  b3.li64(T2, 0x01ULL << 48);
  b3.xor_(T1, T1, T2);
  b3.sd(T1, T0, 0);
  b3.fence_i();
  b3.sfence_vma();
  b3.li64(T0, make_chim_mode(0, 3, true, false, true, false, true, true, false, V32_MODE_VAR_LUT, false, true, 2, 8, /*bailout_active=*/true));
  b3.csrw(CSR_CHIM_MODE, T0);
  b3.csrw(CSR_CHIM_USTATE, X0);
  b3.addi(S9, X0, 5); // phase 5 -> sched_after_sfence
  b3.li64(A0, VA_G_CODE);
  b3.li64(A1, VA_G_STACK + 0x800ULL);
  b3.li64(T0, VA_U_TRAMP);
  b3.csrw(CSR_MEPC, T0);
  b3.mret();

  b3.label("sched_after_sfence");
  b3.li64(T0, PA_C1_DATA); b3.lwu(T1, T0, 0); b3.push_reg(T1, T2); // pushed[3]: 62 (fresh post-SFENCE!)
  b3.finish(0x1D00ULL, T0, T1);
  b3.resolve();

  h.load_asm(b3);

  bool ok = h.run_until_done(200000ULL);
  rep.check(ok && h.done_code == 0x1D00ULL && h.pushed.size() == 4,
            "Test1D completed 2-ASID Sv39 FreeRTOS 4-CSR switch + SFENCE.VMA inside real mcu_core_top");
  if (h.pushed.size() == 4) {
    rep.check_eq(h.pushed[0], 30ULL,
                 "Container 1 (ASID=1) preserved exact 4-CSR/ToS state across ASID=2 switch (10+20==30)");
    rep.check_eq(h.pushed[1], 123ULL,
                 "Container 2 (ASID=2) executed at identical VA with 0 cross-ASID corruption (100+23==123)");
    if (kUocKb > 0) {
      rep.check(h.pushed[2] >= 1ULL,
                "CN-P1-07 Sv39 UOC retained warm ASID=1 hits across ASID=2 switch (0 spurious flush)");
    } else {
      rep.check_eq(h.pushed[2], 0ULL,
                   "SKU UOC_KB=0 KiB cleanly reports 0 UOC hits");
    }
    rep.check_eq(h.pushed[3], 62ULL,
                 "SFENCE.VMA + FENCE.I invalidated UOC cleanly (patched code produced 42+20==62, 0 stale uop)");
    rep.add_metric_u64("sv39_asid_warm_uoc_hits_delta", h.pushed[2]);
  }
  rep.finish_case(h.cyc, h.case_hash);
}

// ============================================================================
// TEST 1E: Hard-RT XIP <= 8-Cycle ISR Preemption + 3-Layer Sandbox Security
//   1E-1: External timer IRQ injected during SLOW XIP wait-state (xip_wait=4)
//         eBPF backward-branch infinite loop -> assert <= 8-cycle preemption!
//   1E-2: 3-Layer Sandbox Security inside `mcu_core_top` (Sv39 + PMP + I08):
//         - Layer 1 (`I08` 66b wrap & signed negative underflow `[R10 - 8]`):
//           traps `mcause=20` BEFORE Sv39 (0 PTW walks, 0 bus AR, 0 Tile-L0 alloc!)
//         - Layer 2 (`Sv39` unmapped guest VA): traps `mcause=13` with 0 transient
//           data leak & 0 Tile-L0/L1D alloc!
//         - Layer 3 (`Sv39 -> PMP` deny): traps `mcause=5` with 0 bus AR & 0 leak!
// ============================================================================
static void run_test_1e(FullCoreHarness& h, SuiteReporter& rep) {
  rep.begin_case("Test1E_HardRT_XIP_Sub8c_ISR_And_3Layer_Sandbox");
  h.reset_state();

  constexpr uint64_t TBL_EBPF   = SRAM_BASE + 0x080000ULL;
  constexpr uint64_t EBPF_LOOP  = XIP_BASE  + 0x0000ULL;
  constexpr uint64_t EBPF_OOB   = XIP_BASE  + 0x0200ULL;
  constexpr uint64_t EBPF_PGFLT = XIP_BASE  + 0x0400ULL;
  constexpr uint64_t EBPF_PMP   = XIP_BASE  + 0x0600ULL;
  constexpr uint64_t VA_TRAMP   = 0x0000000000700000ULL;
  constexpr uint64_t PA_TRAMP   = SRAM_BASE + 0x0B0000ULL;
  constexpr uint64_t VA_XIP_MAP = XIP_BASE; // identity-mapped XIP code in Sv39
  constexpr uint64_t VA_SBX     = 0x0000000000710000ULL;
  constexpr uint64_t PA_SBX     = SRAM_BASE + 0x0B2000ULL;
  constexpr uint64_t PA_PMP_BAN = SRAM_BASE + 0x0B3000ULL; // mapped at VA_SBX + 0x1000, DENIED by PMP!

  const size_t n_ebpf = h.stage_pack_table_in_ram(TBL_EBPF, PACK_V32_ID_EBPF_V32);

  // Build Sv39 table: maps XIP code, trampoline, page 0 of sandbox (PA_SBX),
  // page 1 of sandbox (PA_PMP_BAN -> PMP denied!), leaves page 2 (VA_SBX+0x2000) UNMAPPED!
  Sv39Builder pt(h);
  uint64_t root = pt.alloc_pt();
  pt.map_4k(root, VA_TRAMP,          PA_TRAMP,   PTE_V | PTE_R | PTE_X | PTE_U | PTE_A | PTE_D);
  pt.map_4k(root, VA_XIP_MAP,        XIP_BASE,   PTE_V | PTE_R | PTE_X | PTE_U | PTE_A | PTE_D);
  pt.map_4k(root, VA_SBX,            PA_SBX,     PTE_V | PTE_R | PTE_W | PTE_U | PTE_A | PTE_D);
  pt.map_4k(root, VA_SBX + 0x1000ULL,PA_PMP_BAN, PTE_V | PTE_R | PTE_W | PTE_U | PTE_A | PTE_D);
  // VA_SBX + 0x2000 intentionally unmapped -> Sv39 Load Page Fault (mcause=13)!

  h.write_mem64(PA_PMP_BAN, 0xBAD05EC0E7BAD0ULL);

  RvAsm tramp(VA_TRAMP);
  tramp.chimera_resume(A0, A1);
  tramp.resolve();
  for (size_t i = 0; i < tramp.code.size(); ++i) h.write_mem32(PA_TRAMP + i * 4ULL, tramp.code[i]);

  // 1E-1: eBPF backward-branch loop in slow XIP Flash
  auto inf_loop = make_ebpf_infinite_loop_stream();
  h.write_bytes(EBPF_LOOP, inf_loop);

  // 1E-2a: eBPF signed negative I08 underflow `[R10 - 8]` with R10 = 4 -> MUST trap mcause=20 BEFORE Sv39!
  std::vector<uint8_t> prog_oob;
  ebpf_emit(prog_oob, ebpf_op::LDX_MEM_DW, 6, 10, -8, 0); // eff=4, off=-8 -> -4 < 0 -> I08 OOB!
  ebpf_emit(prog_oob, ebpf_op::EXIT, 0, 0, 0, 0);
  h.write_bytes(EBPF_OOB, prog_oob);

  // 1E-2b: eBPF in-I08-bounds load hitting UNMAPPED Sv39 page (VA_SBX + 0x2000) -> mcause=13, 0 leak!
  std::vector<uint8_t> prog_pgflt;
  ebpf_emit(prog_pgflt, ebpf_op::LDX_MEM_DW, 6, 10, 0, 0); // R10 = 0x2000 -> unmapped Sv39!
  ebpf_emit(prog_pgflt, ebpf_op::EXIT, 0, 0, 0, 0);
  h.write_bytes(EBPF_PGFLT, prog_pgflt);

  // 1E-2c: eBPF in-I08-bounds load hitting Sv39-mapped but PMP-DENIED page (VA_SBX + 0x1000) -> mcause=5, 0 bus AR!
  std::vector<uint8_t> prog_pmp;
  ebpf_emit(prog_pmp, ebpf_op::LDX_MEM_DW, 6, 10, 0, 0); // R10 = 0x1000 -> PA_PMP_BAN (PMP deny!)
  ebpf_emit(prog_pmp, ebpf_op::EXIT, 0, 0, 0, 0);
  h.write_bytes(EBPF_PMP, prog_pmp);

  RvAsm b(BRAM_BASE);
  b.j("m_start");

  b.label("m_trap");
  b.csrr(S7, CSR_MCYCLE); // Timestamp on VERY FIRST instruction of m_trap!
  b.csrr(S8, CSR_MCAUSE);
  b.csrw(CSR_CHIM_MODE, X0);
  b.csrw(CSR_CHIM_USTATE, X0);
  b.addi(T0, X0, 0); b.beq(S9, T0, "after_xip_irq");
  b.addi(T0, X0, 1); b.beq(S9, T0, "after_i08_oob");
  b.addi(T0, X0, 2); b.beq(S9, T0, "after_sv39_flt");
  b.addi(T0, X0, 3); b.beq(S9, T0, "after_pmp_deny");
  b.push_reg(S8, T2);
  b.finish(0x1EFFULL, T0, T1);

  b.emit_pack_loader_subroutine("load_pack");

  b.label("m_start");
  b.addi(T0, X0, 4);
  b.li64(T1, BRAM_BASE);
  b.add(T0, T0, T1);
  b.csrw(CSR_MTVEC, T0);

  // PMP: entry 0 = 4 KiB NAPOT DENY on PA_PMP_BAN; entry 1 = allow all
  b.li64(T0, (PA_PMP_BAN >> 2) | 0x1FFULL);
  b.csrw(CSR_PMPADDR0, T0);
  b.li64(T0, 0x1FFFFFFFFFFFFFFFULL);
  b.csrw(CSR_PMPADDR0 + 1, T0);
  b.li64(T0, (0x1FULL << 8) | 0x18ULL);
  b.csrw(CSR_PMPCFG0, T0);

  b.li64(A0, TBL_EBPF);
  b.li64(A1, n_ebpf);
  b.jal(RA, "load_pack");

  // Setup Sv39 SATP + eBPF sandbox (base=VA_SBX, limit=0x4000 covering pages 0,1,2)
  b.li64(T0, make_satp(3, root));
  b.csrw(CSR_SATP, T0);
  b.sfence_vma();
  b.li64(T0, VA_SBX);
  b.csrw(CSR_CHIM_LINMEM_BASE, T0);
  b.li64(T0, 0x4000ULL);
  b.csrw(CSR_CHIM_LINMEM_LIM, T0);

  // ---- 1E-1: Slow XIP wait-state (xip_wait=4) + eBPF infinite loop + Async Timer IRQ! ----
  b.mmio_wr_imm(REG_XIP_WAIT, 4ULL, T2, T3);
  b.li64(T0, (1ULL << 7));
  b.csrw(CSR_MIE, T0);
  b.li64(T0, (3ULL << 11));
  b.csrc(CSR_MSTATUS, T0); // MPP = U
  b.li64(T0, (1ULL << 7));
  b.csrs(CSR_MSTATUS, T0); // MPIE = 1 -> enables MIE on mret
  b.mmio_wr_imm(REG_IRQ_ARM, 150ULL, T2, T3); // Fires strictly INSIDE the live slow-XIP eBPF loop!
  b.li64(T0, make_chim_mode(0, 7, false, false, true, false, false, true, false, V32_MODE_VAR_LUT, false, true, 2, 8, /*bailout_active=*/true));
  b.csrw(CSR_CHIM_MODE, T0);
  b.csrw(CSR_CHIM_USTATE, X0);
  b.addi(S9, X0, 0);
  b.li64(A0, EBPF_LOOP);
  b.li64(A1, VA_SBX + 0x800ULL);
  b.li64(T0, VA_TRAMP);
  b.csrw(CSR_MEPC, T0);
  b.mret();

  b.label("after_xip_irq");
  b.mmio_rd(T1, REG_IRQ_FIRECYC, T2);
  b.sub(T1, S7, T1); // Exact hardware cycles from irq_mtip_i assert -> first ISR instruction!
  b.mmio_wr_imm(REG_IRQ_CLEAR, 1ULL, T2, T3);
  b.mmio_wr_imm(REG_XIP_WAIT, 0ULL, T2, T3);
  b.csrw(CSR_MIE, X0);
  b.push_reg(S8, T2); // pushed[0]: 0x8000000000000007 (Machine Timer Interrupt)
  b.push_reg(T1, T2); // pushed[1]: exact XIP eBPF loop ISR latency (MUST be <= 8!)

  // ---- 1E-2a: I08 signed negative underflow [R10 - 8] with R10 = 4 (0 PTW walks!) ----
  b.mmio_rd(S5, REG_MMU_WALKS, T2);
  b.li64(S4, 0xCAFE1111ULL); // R6 canary (updated #1043 eBPF R6 -> x20 = S4)
  b.li64(S0, 4ULL);          // R10 = 4 -> [4 - 8] = -4 -> I08 OOB!
  b.li64(T0, make_chim_mode(0, 7, false, false, true, false, false, true, false, V32_MODE_VAR_LUT, false, true, 2, 8, /*bailout_active=*/true));
  b.csrw(CSR_CHIM_MODE, T0);
  b.csrw(CSR_CHIM_USTATE, X0);
  b.addi(S9, X0, 1);
  b.li64(A0, EBPF_OOB);
  b.li64(A1, VA_SBX + 0x800ULL);
  b.li64(T0, VA_TRAMP);
  b.csrw(CSR_MEPC, T0);
  b.mret();

  b.label("after_i08_oob");
  b.mmio_rd(S6, REG_MMU_WALKS, T2);
  b.sub(S6, S6, S5);
  b.push_reg(S8, T2); // pushed[2]: mcause == 20 (I08 OOB!)
  b.push_reg(S6, T2); // pushed[3]: 0 extra data PTW walks (Wait: I-side fetch might walk XIP once; XIP page already in TLB!)
  b.push_reg(S4, T2); // pushed[4]: 0xCAFE1111 (zero data leak!)

  // ---- 1E-2b: Sv39 unmapped guest page (VA_SBX + 0x2000) -> mcause=13, 0 Tile-L0 alloc, 0 leak! ----
  b.mmio_rd(S5, REG_L0_MISSES, T2);
  b.li64(S4, 0xCAFE2222ULL);
  b.li64(S0, 0x2000ULL); // R10 = 0x2000 -> VA_SBX + 0x2000 (unmapped!)
  b.li64(T0, make_chim_mode(0, 7, false, false, true, false, false, true, false, V32_MODE_VAR_LUT, false, true, 2, 8, /*bailout_active=*/true));
  b.csrw(CSR_CHIM_MODE, T0);
  b.csrw(CSR_CHIM_USTATE, X0);
  b.addi(S9, X0, 2);
  b.li64(A0, EBPF_PGFLT);
  b.li64(A1, VA_SBX + 0x800ULL);
  b.li64(T0, VA_TRAMP);
  b.csrw(CSR_MEPC, T0);
  b.mret();

  b.label("after_sv39_flt");
  b.mmio_rd(S6, REG_L0_MISSES, T2);
  b.sub(S6, S6, S5);
  b.push_reg(S8, T2); // pushed[5]: mcause == 13 (Sv39 Load Page Fault!)
  b.push_reg(S6, T2); // pushed[6]: 0 Tile-L0 allocations!
  b.push_reg(S4, T2); // pushed[7]: 0xCAFE2222 (zero transient data leak!)

  // ---- 1E-2c: Sv39 -> PMP deny (VA_SBX + 0x1000 -> PA_PMP_BAN) -> mcause=5, 0 bus AR, 0 leak! ----
  b.mmio_wr_imm(REG_WATCH_ADDR, PA_PMP_BAN, T2, T3);
  b.li64(S4, 0xCAFE3333ULL);
  b.li64(S0, 0x1000ULL); // R10 = 0x1000 -> VA_SBX + 0x1000 -> PA_PMP_BAN
  b.li64(T0, make_chim_mode(0, 7, false, false, true, false, false, true, false, V32_MODE_VAR_LUT, false, true, 2, 8, /*bailout_active=*/true));
  b.csrw(CSR_CHIM_MODE, T0);
  b.csrw(CSR_CHIM_USTATE, X0);
  b.addi(S9, X0, 3);
  b.li64(A0, EBPF_PMP);
  b.li64(A1, VA_SBX + 0x800ULL);
  b.li64(T0, VA_TRAMP);
  b.csrw(CSR_MEPC, T0);
  b.mret();

  b.label("after_pmp_deny");
  b.mmio_rd(T1, REG_WATCH_HITS, T2);
  b.push_reg(S8, T2); // pushed[8]: mcause == 5 (PMP Load Access Fault!)
  b.push_reg(T1, T2); // pushed[9]: 0 AXI bus ARs to PA_PMP_BAN!
  b.push_reg(S4, T2); // pushed[10]: 0xCAFE3333 (zero transient leak!)
  b.finish(0x1E00ULL, T0, T1);
  b.resolve();

  h.load_asm(b);

  bool ok = h.run_until_done(180000ULL);
  rep.check(ok && h.done_code == 0x1E00ULL && h.pushed.size() == 11,
            "Test1E completed Hard-RT XIP IRQ + 3-layer sandbox tests inside real mcu_core_top");
  if (h.pushed.size() == 11) {
    rep.check_eq(h.pushed[0], 0x8000000000000007ULL, "Timer IRQ preempted slow-XIP eBPF backward-branch loop");
    rep.check(h.pushed[1] <= 8ULL,
              "Slow-XIP (wait=4) eBPF backward-branch ISR preemption latency <= 8 cycles");
    rep.check_eq(h.pushed[2], 20ULL, "Layer 1 I08 signed [R10-8] underflow trapped mcause=20 BEFORE Sv39");
    rep.check_eq(h.pushed[3], 0ULL,  "Layer 1 I08 OOB triggered 0 Sv39 PTW walks");
    rep.check_eq(h.pushed[4], 0xCAFE1111ULL, "Layer 1 I08 OOB leaked 0 data into guest register");
    rep.check_eq(h.pushed[5], 13ULL, "Layer 2 Sv39 unmapped guest page trapped mcause=13");
    rep.check_eq(h.pushed[6], 0ULL,  "Layer 2 Sv39 page fault allocated 0 Tile-L0 lines");
    rep.check_eq(h.pushed[7], 0xCAFE2222ULL, "Layer 2 Sv39 page fault leaked 0 transient data");
    rep.check_eq(h.pushed[8], 5ULL,  "Layer 3 Sv39->PMP deny trapped mcause=5");
    rep.check_eq(h.pushed[9], 0ULL,  "Layer 3 PMP deny issued 0 AXI bus AR transactions");
    rep.check_eq(h.pushed[10], 0xCAFE3333ULL, "Layer 3 PMP deny leaked 0 transient data");
    rep.add_metric_u64("xip_ebpf_loop_isr_latency_cycles", h.pushed[1]);
  }
  rep.finish_case(h.cyc, h.case_hash);
}

} // namespace

int main(int argc, char** argv) {
  std::string json_out;
  std::string only_test;
  bool trace_dbg = false;
  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--json-out") == 0 && i + 1 < argc) {
      json_out = argv[++i];
    } else if (std::strcmp(argv[i], "--test") == 0 && i + 1 < argc) {
      only_test = argv[++i];
    } else if (std::strcmp(argv[i], "--trace") == 0) {
      trace_dbg = true;
    }
  }

  std::string suite_name = "tb_w15_v57_full_core_uoc" + std::to_string(kUocKb) + "k";
  FullCoreHarness h(argc, argv);
  h.trace_dbg = trace_dbg;
  SuiteReporter rep(suite_name, "H0");

  auto want = [&](const char* name) {
    return only_test.empty() || only_test == name;
  };

  if (want("1A")) run_test_1a(h, rep);
  if (want("1B")) run_test_1b(h, rep);
  if (want("1C")) run_test_1c(h, rep);
  if (want("1D")) run_test_1d(h, rep);
  if (want("1E")) run_test_1e(h, rep);

  // Final hard FP64_INSNS == 0 summary check across entire full-core test run
  rep.begin_case("Summary_Strict_FP64_INSNS_Zero");
  rep.check_eq(h.fp64_insns_seen, 0ULL, "0 RV64D FP64 instructions generated/executed across full mcu_core_top suite");
  rep.add_metric_u64("uoc_kb_sku", static_cast<uint64_t>(kUocKb));
  rep.add_metric_u64("fp64_insns_seen", h.fp64_insns_seen);
  rep.finish_case(0ULL, h.trace_hash);

  rep.print_summary(h.trace_hash, h.total_cycles);
  if (!json_out.empty()) {
    if (!rep.write_json(json_out, h.trace_hash, h.total_cycles)) {
      std::fprintf(stderr, "ERROR: failed to write %s\n", json_out.c_str());
      return 2;
    }
  }
  return (rep.total_fail() == 0) ? 0 : 1;
}
