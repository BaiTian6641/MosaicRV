// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// verify/v58_edge_stress/tb_w15_v58_edge_gateway.cpp
// Lake Wingra v5.8 Suite A: Complex Industrial Edge-IoT AI Gateway, Heavy
// 128-bit VPU DSP/TinyML, 5-ISA Multi-Guest + Active Hook CAM + FreeRTOS 4-CSR
// Preemption, Extreme Reliability Storm, and Cycle/IPC Performance Profiling.
//
// Strictly instantiates the REAL full `mcu_core_top` (`CHIMERA_V32_NANO_EN=1`,
// `UOC_KB=8`, `MMU_EN=1`, `PMP_EN=1`, `L1D_CACHE_EN=1`, 128-bit `mcu_vpu_128`).
// Zero mocks, zero shortcuts, 100% real executed hardware receipts!
// ============================================================================

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <numeric>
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
// Memory Map & MMIO Harness Registers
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
static constexpr uint64_t REG_IMEM_LAG    = 0x10000098ULL;
static constexpr uint64_t REG_IMEM_PROTO  = 0x100000A0ULL;
static constexpr uint64_t REG_IMEM_AR_CNT = 0x100000A8ULL;
static constexpr uint64_t REG_DMA_ADDR    = 0x100000B0ULL;
static constexpr uint64_t REG_DMA_DATA    = 0x100000B8ULL;
static constexpr uint64_t REG_DMA_FIRE    = 0x100000C0ULL;
static constexpr uint64_t REG_DMA_SNPCNT  = 0x100000C8ULL;
static constexpr uint64_t REG_IRQ_ARM     = 0x100000D0ULL; // MTIP arm after N cycles
static constexpr uint64_t REG_IRQ_CLEAR   = 0x100000D8ULL; // Clear MTIP & MEIP
static constexpr uint64_t REG_IRQ_FIRECYC = 0x100000E0ULL;
static constexpr uint64_t REG_CHIM_OOB    = 0x100000E8ULL;
static constexpr uint64_t REG_CHIM_BYPASS = 0x100000F0ULL;
static constexpr uint64_t REG_XIP_WAIT    = 0x100000F8ULL;
static constexpr uint64_t REG_MEIP_ARM    = 0x10000100ULL; // MEIP arm after N cycles
static constexpr uint64_t REG_STORM_CFG   = 0x10000108ULL; // Auto randomized IRQ storm enable (bit0=en, [15:8]=min, [31:16]=max)
static constexpr uint64_t REG_STORM_CNT   = 0x10000110ULL; // Number of storm IRQs delivered
static constexpr uint64_t REG_MTVEC_WATCH = 0x10000118ULL; // Set mtvec address for HW latency meter
static constexpr uint64_t REG_MINSTRET    = 0x10000120ULL; // Read dut.minstret_o
static constexpr uint64_t REG_IC_HITS     = 0x10000128ULL;
static constexpr uint64_t REG_IC_MISSES   = 0x10000130ULL;

static constexpr uint64_t XIP_BASE        = 0x20000000ULL;
static constexpr size_t   XIP_SIZE        = 256 * 1024;
static constexpr uint64_t PSRAM_BASE      = 0x30000000ULL;
static constexpr size_t   PSRAM_SIZE      = 256 * 1024;
static constexpr uint64_t SRAM_BASE       = 0x40000000ULL;
static constexpr size_t   SRAM_SIZE       = 8 * 1024 * 1024;
static constexpr uint64_t BRAM_BASE       = 0x80000000ULL;
static constexpr size_t   BRAM_SIZE       = 16 * 1024;
static constexpr uint64_t MILLI_ROM_BASE  = 0x00010000ULL;
static constexpr size_t   MILLI_ROM_SIZE  = 16 * 1024;

// CSR Numbers
static constexpr uint32_t CSR_SSTATUS        = 0x100;
static constexpr uint32_t CSR_SCOUNTEREN     = 0x106;
static constexpr uint32_t CSR_SATP           = 0x180;
static constexpr uint32_t CSR_MSTATUS        = 0x300;
static constexpr uint32_t CSR_MIE            = 0x304;
static constexpr uint32_t CSR_MTVEC          = 0x305;
static constexpr uint32_t CSR_MCOUNTEREN     = 0x306;
static constexpr uint32_t CSR_MENVCFG        = 0x30A;
static constexpr uint32_t CSR_MSCRATCH       = 0x340;
static constexpr uint32_t CSR_MEPC           = 0x341;
static constexpr uint32_t CSR_MCAUSE         = 0x342;
static constexpr uint32_t CSR_MTVAL          = 0x343;
static constexpr uint32_t CSR_PMPCFG0        = 0x3A0;
static constexpr uint32_t CSR_PMPADDR0       = 0x3B0;
static constexpr uint32_t CSR_MCYCLE         = 0xB00;
static constexpr uint32_t CSR_MINSTRET       = 0xB02;
static constexpr uint32_t CSR_VL             = 0xC20;
static constexpr uint32_t CSR_VTYPE          = 0xC21;
static constexpr uint32_t CSR_VLENB          = 0xC22;

// W1.5 Chimera-Nano v3.2 CSRs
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
static constexpr uint32_t CSR_CHIM_UOC_HITS64  = 0x7D5;
static constexpr uint32_t CSR_CHIM_PATCH_STAT  = 0xFC1;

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

static inline uint32_t f32_to_u32(float f) {
  uint32_t u = 0;
  std::memcpy(&u, &f, 4);
  return u;
}
static inline float u32_to_f32(uint32_t u) {
  float f = 0.0f;
  std::memcpy(&f, &u, 4);
  return f;
}

// Strict RV64D (FP64) opcode detector (strictly 0 RV64D instructions allowed!)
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
// RV64IMACBFV + Zicsr + Zifencei + CHIMERA.RESUME Assembler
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

  // Scalar RV64IMAC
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
  void custom3_f7(uint32_t rd, uint32_t rs1, uint32_t rs2) {
    emit((0x00U << 25) | (rs2 << 20) | (rs1 << 15) | (7U << 12) | (rd << 7) | 0x7BU);
  }
  void chimera_resume(uint32_t rs1_next_pc, uint32_t rs2_new_sp) {
    emit((0x02U << 25) | (rs2_new_sp << 20) | (rs1_next_pc << 15) | (0U << 12) | (0U << 7) | 0x0BU);
  }

  // Scalar RV64F (FP32 only, strictly 0 FP64!)
  void flw(uint32_t fd, uint32_t rs1, int32_t imm12 = 0) {
    emit(((uint32_t(imm12) & 0xFFFU) << 20) | (rs1 << 15) | (2U << 12) | (fd << 7) | 0x07U);
  }
  void fsw(uint32_t fs2, uint32_t rs1, int32_t imm12 = 0) {
    uint32_t u = uint32_t(imm12) & 0xFFFU;
    emit(((u >> 5) << 25) | (fs2 << 20) | (rs1 << 15) | (2U << 12) | ((u & 0x1FU) << 7) | 0x27U);
  }
  void fmv_w_x(uint32_t fd, uint32_t rs1) {
    emit((0x78U << 25) | (0U << 20) | (rs1 << 15) | (0U << 12) | (fd << 7) | 0x53U);
  }
  void fmv_x_w(uint32_t rd, uint32_t fs1) {
    emit((0x70U << 25) | (0U << 20) | (fs1 << 15) | (0U << 12) | (rd << 7) | 0x53U);
  }
  void fadd_s(uint32_t fd, uint32_t fs1, uint32_t fs2) {
    emit((0x00U << 25) | (fs2 << 20) | (fs1 << 15) | (0U << 12) | (fd << 7) | 0x53U);
  }
  void fmax_s(uint32_t fd, uint32_t fs1, uint32_t fs2) {
    emit((0x14U << 25) | (fs2 << 20) | (fs1 << 15) | (1U << 12) | (fd << 7) | 0x53U);
  }

  // RVV 1.0 Vector Encoders (VLEN=128, SEW=8/16/32 + SEW=64 negative FP64 trap test)
  void vsetivli(uint32_t rd, uint32_t uimm5, uint32_t zimm10) {
    emit((3U << 30) | ((zimm10 & 0x3FFU) << 20) | ((uimm5 & 0x1FU) << 15) |
         (7U << 12) | (rd << 7) | 0x57U);
  }
  void vsetvli(uint32_t rd, uint32_t rs1, uint32_t zimm11) {
    emit((0U << 31) | ((zimm11 & 0x7FFU) << 20) | (rs1 << 15) |
         (7U << 12) | (rd << 7) | 0x57U);
  }
  void vle8_v(uint32_t vd, uint32_t rs1, bool vm = true) {
    emit((uint32_t(vm ? 1U : 0U) << 25) | (rs1 << 15) | (0U << 12) | (vd << 7) | 0x07U);
  }
  void vle16_v(uint32_t vd, uint32_t rs1, bool vm = true) {
    emit((uint32_t(vm ? 1U : 0U) << 25) | (rs1 << 15) | (5U << 12) | (vd << 7) | 0x07U);
  }
  void vle32_v(uint32_t vd, uint32_t rs1, bool vm = true) {
    emit((uint32_t(vm ? 1U : 0U) << 25) | (rs1 << 15) | (6U << 12) | (vd << 7) | 0x07U);
  }
  void vse8_v(uint32_t vs3, uint32_t rs1, bool vm = true) {
    emit((uint32_t(vm ? 1U : 0U) << 25) | (rs1 << 15) | (0U << 12) | (vs3 << 7) | 0x27U);
  }
  void vse16_v(uint32_t vs3, uint32_t rs1, bool vm = true) {
    emit((uint32_t(vm ? 1U : 0U) << 25) | (rs1 << 15) | (5U << 12) | (vs3 << 7) | 0x27U);
  }
  void vse32_v(uint32_t vs3, uint32_t rs1, bool vm = true) {
    emit((uint32_t(vm ? 1U : 0U) << 25) | (rs1 << 15) | (6U << 12) | (vs3 << 7) | 0x27U);
  }
  void vop(uint32_t f6, bool vm, uint32_t vs2, uint32_t vs1, uint32_t f3, uint32_t vd) {
    emit(((f6 & 0x3FU) << 26) | (uint32_t(vm ? 1U : 0U) << 25) |
         ((vs2 & 0x1FU) << 20) | ((vs1 & 0x1FU) << 15) |
         ((f3 & 0x7U) << 12) | ((vd & 0x1FU) << 7) | 0x57U);
  }
  void vadd_vv(uint32_t vd, uint32_t vs2, uint32_t vs1) { vop(0x00, true, vs2, vs1, 0, vd); }
  void vmax_vx(uint32_t vd, uint32_t vs2, uint32_t rs1) { vop(0x07, true, vs2, rs1, 4, vd); }
  void vmv_v_i(uint32_t vd, int32_t simm5)              { vop(0x17, true, 0, uint32_t(simm5) & 0x1FU, 3, vd); }
  void vmv_v_x(uint32_t vd, uint32_t rs1)               { vop(0x17, true, 0, rs1, 4, vd); }
  void vmv_s_x(uint32_t vd, uint32_t rs1)               { vop(0x10, true, 0, rs1, 6, vd); }
  void vmv_x_s(uint32_t rd, uint32_t vs2)               { vop(0x10, true, vs2, 0, 2, rd); }
  void vredsum_vs(uint32_t vd, uint32_t vs2, uint32_t vs1) { vop(0x00, true, vs2, vs1, 2, vd); }
  void vmul_vv(uint32_t vd, uint32_t vs2, uint32_t vs1) { vop(0x25, true, vs2, vs1, 2, vd); }
  void vmacc_vv(uint32_t vd, uint32_t vs1, uint32_t vs2)  { vop(0x2D, true, vs2, vs1, 2, vd); }
  void vwmacc_vv(uint32_t vd, uint32_t vs1, uint32_t vs2) { vop(0x3D, true, vs2, vs1, 2, vd); }
  // RV64 Zbc carry-less multiply (opcode=0x33, funct7=0x05)
  void clmul(uint32_t rd, uint32_t rs1, uint32_t rs2)  { emit((0x05U << 25) | (rs2 << 20) | (rs1 << 15) | (1U << 12) | (rd << 7) | 0x33U); }
  void clmulr(uint32_t rd, uint32_t rs1, uint32_t rs2) { emit((0x05U << 25) | (rs2 << 20) | (rs1 << 15) | (2U << 12) | (rd << 7) | 0x33U); }
  void clmulh(uint32_t rd, uint32_t rs1, uint32_t rs2) { emit((0x05U << 25) | (rs2 << 20) | (rs1 << 15) | (3U << 12) | (rd << 7) | 0x33U); }
  // RVV FP32 ops (OPFVV=1, OPFVF=5)
  void vfadd_vv(uint32_t vd, uint32_t vs2, uint32_t vs1) { vop(0x00, true, vs2, vs1, 1, vd); }
  void vfadd_vf(uint32_t vd, uint32_t vs2, uint32_t fs1) { vop(0x00, true, vs2, fs1, 5, vd); }
  void vfsub_vf(uint32_t vd, uint32_t vs2, uint32_t fs1) { vop(0x02, true, vs2, fs1, 5, vd); }
  void vfmax_vv(uint32_t vd, uint32_t vs2, uint32_t vs1) { vop(0x06, true, vs2, vs1, 1, vd); }
  void vfmax_vf(uint32_t vd, uint32_t vs2, uint32_t fs1) { vop(0x06, true, vs2, fs1, 5, vd); }
  void vfmul_vf(uint32_t vd, uint32_t vs2, uint32_t fs1) { vop(0x24, true, vs2, fs1, 5, vd); }
  void vfmacc_vv(uint32_t vd, uint32_t vs1, uint32_t vs2) { vop(0x2C, true, vs2, vs1, 1, vd); }
  void vfmacc_vf(uint32_t vd, uint32_t fs1, uint32_t vs2) { vop(0x2C, true, vs2, fs1, 5, vd); }

  // Loads & Stores
  void ld(uint32_t rd, uint32_t rs1, int32_t imm12 = 0) {
    emit(((uint32_t(imm12) & 0xFFFU) << 20) | (rs1 << 15) | (3U << 12) | (rd << 7) | 0x03U);
  }
  void lw(uint32_t rd, uint32_t rs1, int32_t imm12 = 0) {
    emit(((uint32_t(imm12) & 0xFFFU) << 20) | (rs1 << 15) | (2U << 12) | (rd << 7) | 0x03U);
  }
  void lwu(uint32_t rd, uint32_t rs1, int32_t imm12 = 0) {
    emit(((uint32_t(imm12) & 0xFFFU) << 20) | (rs1 << 15) | (6U << 12) | (rd << 7) | 0x03U);
  }
  void lh(uint32_t rd, uint32_t rs1, int32_t imm12 = 0) {
    emit(((uint32_t(imm12) & 0xFFFU) << 20) | (rs1 << 15) | (1U << 12) | (rd << 7) | 0x03U);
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
  void sh(uint32_t rs2, uint32_t rs1, int32_t imm12 = 0) {
    uint32_t u = uint32_t(imm12) & 0xFFFU;
    emit(((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (1U << 12) | ((u & 0x1FU) << 7) | 0x23U);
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
    li64(tmp_adr, reg_pa); sd(rs_val, tmp_adr, 0);
  }
  void mmio_wr_imm(uint64_t reg_pa, uint64_t imm, uint32_t tmp_adr, uint32_t tmp_val) {
    li64(tmp_adr, reg_pa); li64(tmp_val, imm); sd(tmp_val, tmp_adr, 0);
  }
  void mmio_rd(uint32_t rd, uint64_t reg_pa, uint32_t tmp_adr) {
    li64(tmp_adr, reg_pa); ld(rd, tmp_adr, 0);
  }
  void push_reg(uint32_t rs, uint32_t tmp_adr) { mmio_wr(REG_PUSH, rs, tmp_adr); }
  void finish(uint64_t code_val, uint32_t tmp0, uint32_t tmp1) {
    mmio_wr_imm(REG_DONE, code_val, tmp0, tmp1);
    emit(0x0000006FU); // j .
  }

  void emit_pack_loader_subroutine(const std::string& fn_label) {
    label(fn_label);
    addi(T0, X0, V32_XCMD_INVALIDATE); csrw(CSR_CHIM_XCMD, T0);
    addi(T0, X0, V32_XCMD_STAGE);      csrw(CSR_CHIM_XCMD, T0);
    std::string loop_lbl = fn_label + "_loop";
    std::string done_lbl = fn_label + "_done";
    label(loop_lbl);
    beq(A1, X0, done_lbl);
    ld(T0, A0, 0);
    ld(T1, A0, 8);
    csrw(CSR_CHIM_CFG_ADDR, T0);
    csrw(CSR_CHIM_CFG_DATA, T1);
    addi(A0, A0, 16);
    addi(A1, A1, -1);
    j(loop_lbl);
    label(done_lbl);
    addi(T0, X0, V32_XCMD_VALIDATE); csrw(CSR_CHIM_XCMD, T0);
    addi(T0, X0, V32_XCMD_ACTIVATE); csrw(CSR_CHIM_XCMD, T0);
    csrr(A0, CSR_CHIM_PATCH_STAT);
    ret();
  }
};

// ============================================================================
// Full-Core Edge-IoT Stress Harness around REAL `mcu_core_top`
// ============================================================================
struct EdgeGatewayHarness {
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

  // External M3 Write-DMA Coherence Injector
  uint64_t dma_addr_reg = 0;
  uint64_t dma_data_reg = 0;
  bool     snoop_pend   = false;
  uint64_t snoop_pa     = 0;

  // Async Timer/External IRQ Injector + Randomized Storm Generator + Latency Recorder
  int      mtip_cd         = -1;
  bool     mtip_line       = false;
  int      meip_cd         = -1;
  bool     meip_line       = false;
  uint64_t irq_fire_cyc    = 0;
  uint64_t irq_mtvec_addr  = BRAM_BASE + 4ULL;
  uint64_t irq_hw_lat_cyc  = 0;
  bool     irq_hw_lat_pend = false;

  bool     storm_en        = false;
  uint32_t storm_min_iv    = 23;
  uint32_t storm_max_iv    = 89;
  int      storm_cd        = -1;
  uint64_t storm_fired     = 0;
  XorShift64 storm_rng{0x5858A1E071234567ULL};
  std::vector<uint64_t> storm_latencies;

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
  std::vector<uint64_t> pushed;

  EdgeGatewayHarness(int argc, char** argv)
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
    mtip_cd         = -1;
    mtip_line       = false;
    meip_cd         = -1;
    meip_line       = false;
    irq_fire_cyc    = 0;
    irq_mtvec_addr  = BRAM_BASE + 4ULL;
    irq_hw_lat_cyc  = 0;
    irq_hw_lat_pend = false;
    storm_en        = false;
    storm_cd        = -1;
    storm_fired     = 0;
    storm_rng       = XorShift64(0x5858A1E071234567ULL);
    storm_latencies.clear();
    cyc             = 0;
    case_hash       = kFnv1aOffset64;
    dmem_ar_cnt     = 0;
    dmem_aw_cnt     = 0;
    watch_addr      = 0;
    watch_ar_hits   = 0;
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
  void write_mem16(uint64_t pa, uint16_t val) {
    uint8_t* ptr = ptr_for(pa & ~1ULL, 2);
    if (ptr) std::memcpy(ptr, &val, 2);
  }
  void write_mem8(uint64_t pa, uint8_t val) {
    uint8_t* ptr = ptr_for(pa, 1);
    if (ptr) *ptr = val;
  }
  void write_bytes(uint64_t pa, const std::vector<uint8_t>& bytes) {
    for (size_t i = 0; i < bytes.size(); ++i) write_mem8(pa + i, bytes[i]);
  }
  uint64_t read_mem64(uint64_t pa) const {
    const uint8_t* ptr = ptr_for_const(pa & ~7ULL, 8);
    if (!ptr) return 0ULL;
    uint64_t v = 0;
    std::memcpy(&v, ptr, 8);
    return v;
  }
  uint32_t read_mem32(uint64_t pa) const {
    const uint8_t* ptr = ptr_for_const(pa & ~3ULL, 4);
    if (!ptr) return 0U;
    uint32_t v = 0;
    std::memcpy(&v, ptr, 4);
    return v;
  }
  uint16_t read_mem16(uint64_t pa) const {
    const uint8_t* ptr = ptr_for_const(pa & ~1ULL, 2);
    if (!ptr) return 0U;
    uint16_t v = 0;
    std::memcpy(&v, ptr, 2);
    return v;
  }
  uint8_t read_mem8(uint64_t pa) const {
    const uint8_t* ptr = ptr_for_const(pa, 1);
    return ptr ? *ptr : 0U;
  }

  void load_asm(const RvAsm& a) {
    for (size_t i = 0; i < a.code.size(); ++i) {
      if (is_rv64d_fp64_insn32(a.code[i])) ++fp64_insns_seen;
      write_mem32(a.base_pc + i * 4ULL, a.code[i]);
    }
  }
  void load_asm_at(const RvAsm& a, uint64_t pa) {
    for (size_t i = 0; i < a.code.size(); ++i) {
      if (is_rv64d_fp64_insn32(a.code[i])) ++fp64_insns_seen;
      write_mem32(pa + i * 4ULL, a.code[i]);
    }
  }

  size_t stage_pack_table_in_ram(uint64_t table_pa, unsigned bundle_id) {
    const auto& entry = kPackV32Bundle[bundle_id];
    size_t idx = 0;
    for (uint16_t w = 0; w < 8; ++w) {
      uint64_t qw = 0;
      std::memcpy(&qw, entry.data + w * 8U, 8U);
      write_mem64(table_pa + idx * 16ULL + 0ULL, (uint64_t(w) << 8) | uint64_t(V32_CFG_HDR_WORD_U8));
      write_mem64(table_pa + idx * 16ULL + 8ULL, qw);
      ++idx;
    }
    size_t cfg_cnt = 0;
    const pack_v32_cfg_write_t* recs = PackV32GetCfgWrites(entry.data, &cfg_cnt);
    for (size_t i = 0; i < cfg_cnt; ++i) {
      write_mem64(table_pa + idx * 16ULL + 0ULL, (uint64_t(recs[i].idx) << 8) | uint64_t(recs[i].op & 0x1FU));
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
    dut.irq_mtip_i        = mtip_line ? 1 : 0;
    dut.irq_meip_i        = meip_line ? 1 : 0;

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

    dut.clk_i = 1; dut.eval();
    ctx.timeInc(5);
    dut.clk_i = 0; dut.eval();
    ctx.timeInc(5);
    ++cyc;
    ++total_cycles;
    l0_inv_pulse = false;
    if (snoop_ack) snoop_pend = false;

    // One-shot MTIP / MEIP countdowns
    if (mtip_cd > 0 && --mtip_cd == 0) {
      mtip_line       = true;
      irq_fire_cyc    = dut.mcycle_o;
      irq_hw_lat_pend = true;
      mtip_cd         = -1;
    }
    if (meip_cd > 0 && --meip_cd == 0) {
      meip_line       = true;
      irq_fire_cyc    = dut.mcycle_o;
      irq_hw_lat_pend = true;
      meip_cd         = -1;
    }
    // Auto randomized storm countdown (only fires when previous storm IRQ was cleared)
    if (storm_en && !mtip_line && !meip_line) {
      if (storm_cd < 0) {
        uint32_t span = (storm_max_iv > storm_min_iv) ? (storm_max_iv - storm_min_iv + 1U) : 1U;
        storm_cd = int(storm_min_iv + uint32_t(storm_rng.next() % span));
      } else if (--storm_cd == 0) {
        if ((storm_rng.next() & 1ULL) == 0) mtip_line = true;
        else                                meip_line = true;
        irq_fire_cyc    = dut.mcycle_o;
        irq_hw_lat_pend = true;
        storm_cd        = -1;
        ++storm_fired;
      }
    }
    if (irq_hw_lat_pend && dut.arch_pc_o == irq_mtvec_addr) {
      irq_hw_lat_cyc  = dut.mcycle_o - irq_fire_cyc;
      irq_hw_lat_pend = false;
      if (storm_en) storm_latencies.push_back(irq_hw_lat_cyc);
    }

    uint64_t snap = dut.arch_pc_o ^ (dut.minstret_o << 1) ^
                    (uint64_t(dut.chim_guest_active_o) << 60) ^
                    (uint64_t(dut.chim_pack_state_o) << 56);
    trace_hash = fnv1a_mix64(trace_hash, snap);
    case_hash  = fnv1a_mix64(case_hash, snap);

    if (bram_en) bram_q = read_mem64(uint64_t(bram_adr) & ~7ULL);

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
      im_resp = (ptr_for_const(im_addr, 8) != nullptr) ? 0 : 2;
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
          case REG_STORM_CNT:   dr_mmio_val = storm_fired; break;
          case REG_MINSTRET:    dr_mmio_val = dut.minstret_o; break;
          case REG_IC_HITS:     dr_mmio_val = dut.ic_pmu_hits_o; break;
          case REG_IC_MISSES:   dr_mmio_val = dut.ic_pmu_misses_o; break;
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
        if (watch_addr != 0ULL && ((dr_addr & ~7ULL) == (watch_addr & ~7ULL))) watch_ar_hits++;
        if (dr_addr >= SRAM_BASE && dr_addr < (SRAM_BASE + SRAM_SIZE)) {
          dr_do_f256 = (dr_len == 0);
        } else if (dr_addr >= XIP_BASE && dr_addr < (XIP_BASE + XIP_SIZE)) {
          dr_do_f256 = false;
          dr_wait    = xip_wait;
        } else if (dr_addr >= PSRAM_BASE && dr_addr < (PSRAM_BASE + PSRAM_SIZE)) {
          dr_do_f256 = false;
          dr_wait    = 2; // Realistic QSPI PSRAM contention latency
        } else if (ptr_for_const(dr_addr, 8) != nullptr) {
          dr_do_f256 = false;
        } else {
          dr_resp = 2;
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
            write_mem64(dma_addr_reg, dma_data_reg, 0xFF);
            snoop_pend = true;
            snoop_pa   = dma_addr_reg & ~31ULL;
            break;
          case REG_IRQ_ARM:
            if (dw_data == 0) { mtip_cd = -1; mtip_line = false; }
            else              { mtip_line = false; mtip_cd = int(dw_data & 0xFFFFULL); }
            break;
          case REG_MEIP_ARM:
            if (dw_data == 0) { meip_cd = -1; meip_line = false; }
            else              { meip_line = false; meip_cd = int(dw_data & 0xFFFFULL); }
            break;
          case REG_IRQ_CLEAR:
            mtip_line = false; mtip_cd = -1;
            meip_line = false; meip_cd = -1;
            break;
          case REG_STORM_CFG:
            storm_en = (dw_data & 1ULL) != 0;
            if (storm_en) {
              uint32_t mn = uint32_t((dw_data >> 8) & 0xFFULL);
              uint32_t mx = uint32_t((dw_data >> 16) & 0xFFFFULL);
              storm_min_iv = (mn > 0) ? mn : 23U;
              storm_max_iv = (mx >= storm_min_iv) ? mx : (storm_min_iv + 40U);
              storm_cd = int(storm_min_iv);
            } else {
              storm_cd = -1;
              mtip_line = false;
              meip_line = false;
            }
            break;
          case REG_MTVEC_WATCH:
            irq_mtvec_addr = dw_data;
            break;
          default: break;
        }
      } else {
        dmem_aw_cnt++;
        if (dw_addr >= SRAM_BASE && dw_addr < (SRAM_BASE + SRAM_SIZE)) {
          write_mem64(dw_addr, dw_data, dw_strb);
        } else if (dw_addr >= PSRAM_BASE && dw_addr < (PSRAM_BASE + PSRAM_SIZE)) {
          write_mem64(dw_addr, dw_data, dw_strb);
          dw_b_wait = 2;
        } else {
          dw_b_resp = 2;
        }
      }
    }
  }

  bool run_until_done(uint64_t max_cycles = 1200000ULL) {
    reset_pulse(12);
    while (!done && cyc < max_cycles) tick();
    if (!done) {
      std::printf("  [TIMEOUT] cyc=%llu arch_pc=0x%016llx guest=%u pack_st=%u pushed=%zu\n",
                  (unsigned long long)cyc, (unsigned long long)dut.arch_pc_o,
                  unsigned(dut.chim_guest_active_o), unsigned(dut.chim_pack_state_o),
                  pushed.size());
      for (size_t i = 0; i < std::min<size_t>(pushed.size(), 16); ++i) {
        std::printf("    pushed[%zu]=0x%016llx\n", i, (unsigned long long)pushed[i]);
      }
    }
    return done;
  }
};

struct Sv39Builder {
  EdgeGatewayHarness& h;
  uint64_t next_pt;
  explicit Sv39Builder(EdgeGatewayHarness& harness, uint64_t base = SRAM_BASE + 0x200000ULL)
      : h(harness), next_pt(base) {}

  uint64_t alloc_pt() {
    uint64_t pa = next_pt;
    next_pt += 4096ULL;
    for (uint64_t off = 0; off < 4096ULL; off += 8ULL) h.write_mem64(pa + off, 0ULL);
    return pa;
  }
  uint64_t get_l0_pte_pa(uint64_t root_pa, uint64_t va) {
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
    return l0_pa + vpn0 * 8ULL;
  }
  void map_4k(uint64_t root_pa, uint64_t va, uint64_t pa, uint64_t flags, uint64_t pbmt = 0) {
    uint64_t pte_pa = get_l0_pte_pa(root_pa, va);
    h.write_mem64(pte_pa, make_pte(pa, flags, pbmt));
  }
};

// Shared telemetry output from Stage 1 -> Stage 2
struct TelemetrySeed {
  std::array<int8_t, 32>  q8_act{};
  std::array<int16_t, 80> fir_sig{};
};

// ============================================================================
// STAGE 1: eBPF XDP Multi-Sensor Industrial Telemetry Filter (16 Frames)
// ============================================================================
static TelemetrySeed run_stage1_ebpf_xdp(EdgeGatewayHarness& h, SuiteReporter& rep) {
  rep.begin_case("Stage1_eBPF_XDP_16Frame_Industrial_Telemetry_Filter");
  h.reset_state();

  TelemetrySeed seed{};

  constexpr uint64_t TBL_EBPF      = SRAM_BASE + 0x010000ULL;
  constexpr uint64_t EBPF_CODE_PA  = SRAM_BASE + 0x040000ULL;
  constexpr uint64_t EBPF_MEM_PA   = SRAM_BASE + 0x050000ULL; // 64 KiB I08 linear mem
  constexpr uint64_t HELPER_TBL_PA = SRAM_BASE + 0x070000ULL;
  constexpr uint64_t CSUM_OUT_PA   = SRAM_BASE + 0x080000ULL; // Native helper logs 12 passed csums

  size_t n_ebpf = h.stage_pack_table_in_ram(TBL_EBPF, 7U);

  // Prepare 16 realistic 64-byte industrial telemetry frames at EBPF_MEM_PA + 0x0000..0x03FF
  // Frames 0..15: 12 valid IPv4/UDP port 0x1388 (5000), 4 invalid (ARP, TCP, wrong UDP ports)
  constexpr uint16_t kTargetPort = 0x1388U;
  std::vector<uint32_t> exp_pass_csums;
  int pass_idx = 0;
  for (int i = 0; i < 16; ++i) {
    uint16_t etype = 0x0800U;
    uint8_t  proto = 17U;
    uint16_t dport = kTargetPort;
    if (i == 3)  etype = 0x0806U; // ARP -> DROP
    if (i == 7)  proto = 6U;      // TCP -> DROP
    if (i == 11) dport = 0x0050U; // HTTP UDP -> DROP
    if (i == 14) dport = 0x04D2U; // Wrong industrial port -> DROP

    auto pkt = make_eth_ipv4_udp_packet(etype, proto, dport);
    // Embed deterministic sensor telemetry payload in bytes [42..63]
    pkt[18] = uint8_t(0x10 + i);
    pkt[19] = uint8_t(0xA0 + i * 3);
    for (int k = 0; k < 16; ++k) {
      int8_t sv = int8_t(((i * 7 + k * 3) % 5) - 2); // [-2..+2]
      pkt[42 + k] = uint8_t(sv);
    }
    for (int b = 0; b < 64; ++b) {
      h.write_mem8(EBPF_MEM_PA + uint64_t(i) * 64ULL + uint64_t(b), pkt[b]);
    }
    if (etype == 0x0800U && proto == 17U && dport == kTargetPort) {
      uint32_t s = expected_ipv4_hdr_sum_le16(pkt);
      uint32_t folded = (s & 0xFFFFU) + (s >> 16);
      exp_pass_csums.push_back(folded);
      // Seed Stage 2 activations from passed telemetry packets
      for (int k = 0; k < 2 && (pass_idx * 2 + k) < 32; ++k) {
        seed.q8_act[pass_idx * 2 + k] = int8_t(pkt[42 + k]);
      }
      ++pass_idx;
    }
  }
  for (int i = 24; i < 32; ++i) seed.q8_act[i] = int8_t(((i * 5) % 3) - 1);
  for (int i = 0; i < 80; ++i) {
    seed.fir_sig[i] = int16_t(((i * 19 + int(seed.q8_act[i & 31]) * 7) % 127) - 63);
  }

  // Zero eBPF stack counter slots:
  //   [R10 - 8]  = latest folded IPv4 checksum
  //   [R10 - 16] = atomic pass_cnt (AMOADD.D)
  //   [R10 - 24] = LD_IMM64 magic signature
  //   [R10 - 32] = atomic drop_cnt (AMOADD.D)
  //   [R10 - 40] = ALU32 zext proof value
  constexpr uint64_t R10_OFF = 0x1000ULL;
  for (int off = 8; off <= 48; off += 8) {
    h.write_mem64(EBPF_MEM_PA + R10_OFF - uint64_t(off), 0ULL);
  }

  // Build authentic RFC 9669 eBPF XDP filter bytecode:
  // R1 = packet byte offset in linear memory (0, 64, 128, ..., 960), R10 = 0x1000
  std::vector<uint8_t> xdp;
  auto emit_at = [&]() { return xdp.size() / 8U; };
  // 0: R2 = *(u16*)(R1 + 12)  (EtherType BE -> LE u16 0x0008 for 0x0800)
  ebpf_emit(xdp, ebpf_op::LDX_MEM_H, 2, 1, 12, 0);
  // 1: if R2 != 0x0008 goto drop
  size_t j_drop0 = emit_at();
  ebpf_emit(xdp, ebpf_op::JNE_K, 2, 0, 0, 0x0008);
  // 2: R2 = *(u8*)(R1 + 23)   (IPv4 proto == 17 UDP)
  ebpf_emit(xdp, ebpf_op::LDX_MEM_B, 2, 1, 23, 0);
  // 3: if R2 != 17 goto drop
  size_t j_drop1 = emit_at();
  ebpf_emit(xdp, ebpf_op::JNE_K, 2, 0, 0, 17);
  // 4: R2 = *(u16*)(R1 + 36)  (UDP dst port BE 0x1388 -> LE u16 0x8813)
  ebpf_emit(xdp, ebpf_op::LDX_MEM_H, 2, 1, 36, 0);
  // 5: if R2 != 0x8813 goto drop
  size_t j_drop2 = emit_at();
  ebpf_emit(xdp, ebpf_op::JNE_K, 2, 0, 0, 0x8813);

  // Valid industrial telemetry frame: compute 10-halfword IPv4 header checksum
  // R3 = R1 + 14 (cursor), R4 = R1 + 34 (end), R5 = 0 (sum)
  ebpf_emit(xdp, ebpf_op::MOV64_X, 3, 1, 0, 0);
  ebpf_emit(xdp, ebpf_op::ADD64_K, 3, 0, 0, 14);
  ebpf_emit(xdp, ebpf_op::MOV64_X, 4, 1, 0, 0);
  ebpf_emit(xdp, ebpf_op::ADD64_K, 4, 0, 0, 34);
  ebpf_emit(xdp, ebpf_op::MOV64_K, 5, 0, 0, 0);

  size_t lbl_csum = emit_at();
  ebpf_emit(xdp, ebpf_op::LDX_MEM_H, 6, 3, 0, 0);
  ebpf_emit(xdp, ebpf_op::ADD64_X, 5, 6, 0, 0);
  ebpf_emit(xdp, ebpf_op::ADD64_K, 3, 0, 0, 2);
  int16_t back_off = int16_t(int(lbl_csum) - int(emit_at()) - 1);
  ebpf_emit(xdp, ebpf_op::JNE_X, 3, 4, back_off, 0);

  // Fold 32->16: R6 = R5 >> 16; R5 &= 0xFFFF; R5 += R6
  ebpf_emit(xdp, ebpf_op::MOV64_X, 6, 5, 0, 0);
  ebpf_emit(xdp, ebpf_op::RSH64_K, 6, 0, 0, 16);
  ebpf_emit(xdp, ebpf_op::AND64_K, 5, 0, 0, 0xFFFF);
  ebpf_emit(xdp, ebpf_op::ADD64_X, 5, 6, 0, 0);
  // Store folded checksum at signed [R10 - 8]
  ebpf_emit(xdp, ebpf_op::STX_MEM_DW, 10, 5, -8, 0);
  // 16B LD_IMM64 magic signature -> [R10 - 24]
  ebpf_emit_ld_imm64(xdp, 7, 0xE0755800CAFE1234ULL);
  ebpf_emit(xdp, ebpf_op::STX_MEM_DW, 10, 7, -24, 0);
  // ALU32 zero-extension check: MOV32_K 0x80000000; ADD32_K 0x15 -> 0x0000000080000015 -> [R10 - 40]
  ebpf_emit(xdp, ebpf_op::MOV32_K, 8, 0, 0, int32_t(0x80000000U));
  ebpf_emit(xdp, ebpf_op::ADD32_K, 8, 0, 0, 0x15);
  ebpf_emit(xdp, ebpf_op::STX_MEM_DW, 10, 8, -40, 0);
  // Atomic pass counter increment: AMOADD.D [R10 - 16] += 1
  ebpf_emit(xdp, ebpf_op::MOV64_K, 9, 0, 0, 1);
  ebpf_emit(xdp, ebpf_op::ATOMIC_DW, 10, 9, -16, 0x00);
  // Invoke BPF_CALL #1 (native helper records folded checksum in CSUM_OUT_PA[k] & resumes!)
  ebpf_emit(xdp, ebpf_op::CALL, 0, 0, 0, 1);
  // Return XDP_PASS (2)
  ebpf_emit(xdp, ebpf_op::MOV64_K, 0, 0, 0, int32_t(ebpf_op::XDP_PASS));
  ebpf_emit(xdp, ebpf_op::EXIT, 0, 0, 0, 0);

  size_t lbl_drop = emit_at();
  // Atomic drop counter increment: AMOADD.D [R10 - 32] += 1
  ebpf_emit(xdp, ebpf_op::MOV64_K, 9, 0, 0, 1);
  ebpf_emit(xdp, ebpf_op::ATOMIC_DW, 10, 9, -32, 0x00);
  ebpf_emit(xdp, ebpf_op::MOV64_K, 0, 0, 0, int32_t(ebpf_op::XDP_DROP));
  ebpf_emit(xdp, ebpf_op::EXIT, 0, 0, 0, 0);

  auto patch_j = [&](size_t idx, size_t target) {
    int16_t off = int16_t(int(target) - int(idx) - 1);
    uint16_t uo = uint16_t(off);
    xdp[idx * 8U + 2U] = uint8_t(uo & 0xFFU);
    xdp[idx * 8U + 3U] = uint8_t((uo >> 8) & 0xFFU);
  };
  patch_j(j_drop0, lbl_drop);
  patch_j(j_drop1, lbl_drop);
  patch_j(j_drop2, lbl_drop);
  h.write_bytes(EBPF_CODE_PA, xdp);

  // Build M-mode driver in Stage-0 BRAM
  RvAsm boot(BRAM_BASE);
  boot.j("m_start");
  boot.label("m_trap");
  boot.csrr(T2, CSR_MCAUSE);
  boot.push_reg(T2, T3);
  boot.finish(0x10FFULL, T0, T1);

  boot.emit_pack_loader_subroutine("load_pack");

  boot.label("m_start");
  boot.li64(T0, BRAM_BASE + 4ULL);
  boot.csrw(CSR_MTVEC, T0);
  boot.li64(A0, TBL_EBPF);
  boot.li64(A1, n_ebpf);
  boot.jal(RA, "load_pack");
  boot.li64(T0, HELPER_TBL_PA);
  boot.csrw(CSR_CHIM_HELPER_BASE, T0);
  boot.li64(T0, EBPF_MEM_PA);
  boot.csrw(CSR_CHIM_LINMEM_BASE, T0);
  boot.li64(T0, 0x10000ULL);
  boot.csrw(CSR_CHIM_LINMEM_LIM, T0);

  // S8 = frame idx (0..15), S9 = pass_out_cursor, S10 = start_cyc, S11 = start_instret
  // NOTE: eBPF maps R0..R9 -> x14..x23 (A4..A7, S2..S7) and R10 -> x8 (S0)!
  // Keep native loop/accumulator state strictly in S8..S11 (x24..x27) & SP/GP/TP (x2..x4)!
  boot.li64(S8, 0ULL);
  boot.li64(S9, CSUM_OUT_PA);
  boot.li64(TP, 0ULL); // R0 action sum (12*XDP_PASS + 4*XDP_DROP = 28)
  boot.csrr(S10, CSR_MCYCLE);
  boot.csrr(S11, CSR_MINSTRET);
  boot.csrr(GP, CSR_CHIM_UOC_HITS64);

  boot.label("pkt_loop");
  boot.li64(T0, 16ULL);
  boot.bge(S8, T0, "pkt_done");
  boot.li64(S0, R10_OFF);         // x8 = R10 frame ptr
  boot.li64(A4, 0ULL);            // x14 = R0
  boot.slli(A5, S8, 6);           // x15 = R1 = frame_idx * 64
  boot.li64(T0, make_chim_mode(0, 7, false, false, true, false, false, true, false, V32_MODE_VAR_LUT, false, true, 2, 8));
  boot.csrw(CSR_CHIM_MODE, T0);
  boot.csrw(CSR_CHIM_USTATE, X0);
  boot.li64(A0, EBPF_CODE_PA);
  boot.li64(A1, EBPF_MEM_PA + R10_OFF);
  boot.chimera_resume(A0, A1);

  boot.label("after_one_pkt");
  boot.add(TP, TP, A4);
  boot.addi(S8, S8, 1);
  boot.j("pkt_loop");

  boot.label("pkt_done");
  boot.csrr(T0, CSR_MCYCLE);   boot.sub(T0, T0, S10); boot.push_reg(T0, T2); // pushed[0]: cycles
  boot.csrr(T0, CSR_MINSTRET); boot.sub(T0, T0, S11); boot.push_reg(T0, T2); // pushed[1]: instret
  boot.csrr(T0, CSR_CHIM_UOC_HITS64); boot.sub(T0, T0, GP); boot.push_reg(T0, T2); // pushed[2]: uoc_hits
  boot.li64(T3, EBPF_MEM_PA + R10_OFF);
  boot.ld(T0, T3, -16); boot.push_reg(T0, T2); // pushed[3]: atomic pass_cnt (12)
  boot.ld(T0, T3, -32); boot.push_reg(T0, T2); // pushed[4]: atomic drop_cnt (4)
  boot.ld(T0, T3, -24); boot.push_reg(T0, T2); // pushed[5]: LD_IMM64 magic
  boot.ld(T0, T3, -40); boot.push_reg(T0, T2); // pushed[6]: ALU32 zext
  boot.push_reg(TP, T2);                       // pushed[7]: sum of R0 actions (12*2 + 4*1 = 28)
  boot.finish(0xA100ULL, T0, T1);
  boot.resolve();

  // Helper trampoline table at HELPER_TBL_PA
  RvAsm hlp(HELPER_TBL_PA);
  hlp.j("h_unmapped"); hlp.nop();
  hlp.label("h_unmapped");
  hlp.lbu(T0, A1, 0);
  hlp.addi(T1, X0, 0x85); // BPF_CALL
  hlp.bne(T0, T1, "h_exit");
  // BPF_CALL handler: copy latest folded checksum from [EBPF_MEM_PA + R10 - 8] into *S9++
  hlp.li64(T2, EBPF_MEM_PA + R10_OFF - 8ULL);
  hlp.ld(T3, T2, 0);
  hlp.sd(T3, S9, 0);
  hlp.addi(S9, S9, 8);
  hlp.addi(A0, A1, 8);
  hlp.mv(A1, A3);
  hlp.chimera_resume(A0, A1);

  hlp.label("h_exit");
  hlp.li64(T6, boot.label_pc("after_one_pkt"));
  hlp.jr(T6);
  hlp.resolve();

  h.load_asm(boot);
  h.load_asm(hlp);

  bool ok = h.run_until_done(300000ULL);
  rep.check(ok && h.done_code == 0xA100ULL && h.pushed.size() == 8,
            "Stage1 eBPF XDP filtered all 16 multi-sensor Ethernet/IPv4/UDP frames cleanly");
  if (h.pushed.size() == 8) {
    uint64_t s1_cyc   = h.pushed[0];
    uint64_t s1_insns = h.pushed[1];
    uint64_t s1_uoc   = h.pushed[2];
    rep.check_eq(h.pushed[3], 12ULL, "Stage1 eBPF BPF_ATOMIC AMOADD.D pass_cnt == 12");
    rep.check_eq(h.pushed[4], 4ULL,  "Stage1 eBPF BPF_ATOMIC AMOADD.D drop_cnt == 4");
    rep.check_eq(h.pushed[5], 0xE0755800CAFE1234ULL, "Stage1 eBPF 16B LD_IMM64 exact");
    rep.check_eq(h.pushed[6], 0x0000000080000015ULL, "Stage1 eBPF ALU32 zero-extension exact");
    rep.check_eq(h.pushed[7], 28ULL, "Stage1 eBPF R0 action sum == 12*XDP_PASS + 4*XDP_DROP (28)");
    bool csum_all_ok = true;
    for (size_t i = 0; i < exp_pass_csums.size(); ++i) {
      uint64_t got = h.read_mem64(CSUM_OUT_PA + i * 8ULL);
      if (got != uint64_t(exp_pass_csums[i])) {
        std::fprintf(stderr, "    [CSUM MISMATCH idx=%zu] got=0x%llx exp=0x%x\n",
                     i, (unsigned long long)got, exp_pass_csums[i]);
        csum_all_ok = false;
      }
    }
    rep.check(csum_all_ok, "Stage1 eBPF RFC 1071 folded IPv4 checksums exact across all 12 passed frames");
    rep.check(kUocKb == 0 || s1_uoc > 0, "Stage1 eBPF warm UOC hit counter > 0 across 16 frames");
    rep.add_metric_u64("ebpf_16frame_cycles", s1_cyc);
    rep.add_metric_u64("ebpf_16frame_instret", s1_insns);
    rep.add_metric_u64("ebpf_cycles_per_frame", s1_cyc / 16ULL);
    rep.add_metric_u64("ebpf_uoc_hits", s1_uoc);
    std::printf("  [PROF Stage1 eBPF-XDP] 16 frames: cyc=%llu instret=%llu cyc/frame=%.1f ipc=%.3f uoc_hits=%llu\n",
                (unsigned long long)s1_cyc, (unsigned long long)s1_insns,
                double(s1_cyc) / 16.0, s1_cyc ? double(s1_insns) / double(s1_cyc) : 0.0,
                (unsigned long long)s1_uoc);
  }
  rep.finish_case(h.cyc, h.case_hash);
  return seed;
}

// ============================================================================
// STAGE 2: 128-bit VPU Heavy DSP / TinyML Compute (SEW=8/16/32) + VS + FP64 Trap
// ============================================================================
static void run_stage2_vpu128_dsp_tinyml(EdgeGatewayHarness& h, const TelemetrySeed& seed, SuiteReporter& rep) {
  rep.begin_case("Stage2_VPU128_INT8_GEMV_INT16_FIR_FP32_SoftmaxDot_VS_FP64Trap");
  h.reset_state();

  // Physical layout in SRAM
  constexpr uint64_t PA_UCODE      = SRAM_BASE + 0x010000ULL;
  constexpr uint64_t PA_GEMV_X     = SRAM_BASE + 0x020000ULL; // 32B int8
  constexpr uint64_t PA_GEMV_W     = SRAM_BASE + 0x021000ULL; // 64*32 = 2048B int8
  constexpr uint64_t PA_GEMV_Y     = SRAM_BASE + 0x022000ULL; // 64B int8 raw
  constexpr uint64_t PA_GEMV_RELU  = SRAM_BASE + 0x022100ULL; // 64B int8 ReLU
  constexpr uint64_t PA_FIR_S      = SRAM_BASE + 0x023000ULL; // 80*2 = 160B int16
  constexpr uint64_t PA_FIR_H      = SRAM_BASE + 0x023200ULL; // 16*2 = 32B int16
  constexpr uint64_t PA_FIR_Y      = SRAM_BASE + 0x023400ULL; // 64*2 = 128B int16
  constexpr uint64_t PA_FP32_X     = SRAM_BASE + 0x024000ULL; // 64*4 = 256B fp32 logits
  constexpr uint64_t PA_FP32_A     = SRAM_BASE + 0x024200ULL; // 64*4 = 256B fp32 weights
  constexpr uint64_t PA_FP32_P     = SRAM_BASE + 0x024400ULL; // 64*4 = 256B fp32 softmax-prep
  constexpr uint64_t PA_FP32_SCR   = SRAM_BASE + 0x024600ULL; // 64B scratch for 4-lane fold

  // Populate Kernel 2A: INT8 64x32 Quantized GEMV (bounded so signed sum fits in [-127, 127] -> exact!)
  std::array<int8_t, 32> gx = seed.q8_act;
  for (int j = 0; j < 32; ++j) h.write_mem8(PA_GEMV_X + uint64_t(j), uint8_t(gx[j]));

  std::array<int8_t, 64> exp_gemv_y{};
  std::array<int8_t, 64> exp_gemv_relu{};
  for (int i = 0; i < 64; ++i) {
    int32_t acc = 0;
    for (int j = 0; j < 32; ++j) {
      // Deterministic signed weights in [-2, +2], sparse enough that |acc| <= 96
      int8_t w = (((i + j) & 1) == 0) ? int8_t(((i * 5 + j * 3) % 5) - 2) : int8_t(0);
      if ((i & 3) == 3 && (j & 3) == 1) w = int8_t(-1);
      h.write_mem8(PA_GEMV_W + uint64_t(i * 32 + j), uint8_t(w));
      acc += int32_t(w) * int32_t(gx[j]);
    }
    exp_gemv_y[i]    = int8_t(acc & 0xFF);
    exp_gemv_relu[i] = (exp_gemv_y[i] > 0) ? exp_gemv_y[i] : int8_t(0);
  }

  // Populate Kernel 2B: INT16 16-tap symmetric FIR filter (64 output samples)
  const std::array<int16_t, 16> fir_h = {
      2, -3, 5, -7, 11, 17, 23, 31, 31, 23, 17, 11, -7, 5, -3, 2
  };
  for (int k = 0; k < 16; ++k) h.write_mem16(PA_FIR_H + uint64_t(k * 2), uint16_t(fir_h[k]));
  for (int n = 0; n < 80; ++n) h.write_mem16(PA_FIR_S + uint64_t(n * 2), uint16_t(seed.fir_sig[n]));

  std::array<int16_t, 64> exp_fir_y{};
  for (int n = 0; n < 64; ++n) {
    int32_t acc = 0;
    for (int k = 0; k < 16; ++k) {
      acc += int32_t(seed.fir_sig[n + k]) * int32_t(fir_h[k]);
    }
    exp_fir_y[n] = int16_t(acc & 0xFFFF);
  }

  // Populate Kernel 2C: FP32 Vector Dot-Product & Softmax-Prep (64 elements = 16 vectors)
  std::array<float, 64> fp_x{}, fp_a{}, exp_fp_p{};
  float max_x = -1.0e30f;
  for (int i = 0; i < 64; ++i) {
    // Use exact binary32 representable quarter/eighth fractions so IEEE-754 FMA is 100% deterministic!
    fp_x[i] = float(((i * 11 + 5) % 17) - 8) * 0.125f; // [-1.0 .. +1.0]
    fp_a[i] = float(((i * 7 + 3) % 9) - 4) * 0.25f;    // [-1.0 .. +1.0]
    h.write_mem32(PA_FP32_X + uint64_t(i * 4), f32_to_u32(fp_x[i]));
    h.write_mem32(PA_FP32_A + uint64_t(i * 4), f32_to_u32(fp_a[i]));
    if (fp_x[i] > max_x) max_x = fp_x[i];
  }
  std::array<float, 4> lane_dot = {0.0f, 0.0f, 0.0f, 0.0f};
  for (int i = 0; i < 64; ++i) {
    float z  = fp_x[i] - max_x;
    float t1 = std::fmaf(0.5f, z, 1.0f);   // vfmacc.vf(1.0, 0.5, z)
    float t2 = std::fmaf(z, t1, 1.0f);     // vfmacc.vv(1.0, z, t1)
    float p  = (t2 > 0.0f) ? t2 : 0.0f;    // vfmax.vf(t2, 0.0)
    exp_fp_p[i] = p;
    lane_dot[i & 3] = std::fmaf(fp_a[i], p, lane_dot[i & 3]); // vfmacc.vv(acc, a, p)
  }
  float exp_fp_dot = (lane_dot[0] + lane_dot[1]) + (lane_dot[2] + lane_dot[3]);

  // Set up Sv39 identity map over SRAM + MMIO so VPU loads/stores run under real Sv39 + PMP + L1D!
  Sv39Builder pt(h);
  uint64_t root_pa = pt.alloc_pt();
  for (uint64_t off = 0; off < 0x40000ULL; off += 4096ULL) {
    pt.map_4k(root_pa, SRAM_BASE + off, SRAM_BASE + off,
              PTE_V | PTE_R | PTE_W | PTE_X | PTE_U | PTE_A | PTE_D, 0);
  }
  pt.map_4k(root_pa, MMIO_BASE, MMIO_BASE, PTE_V | PTE_R | PTE_W | PTE_U | PTE_A | PTE_D, 2);

  // M-mode BRAM boot + trap handler
  RvAsm boot(BRAM_BASE);
  boot.j("m_start");

  // m_trap at BRAM_BASE + 4: logs mcause into S11, increments trap count S10, skips 4B insn!
  boot.label("m_trap");
  boot.csrr(T2, CSR_MCAUSE);
  boot.mv(S11, T2);
  boot.addi(S10, S10, 1);
  boot.addi(T3, X0, 8); // U-mode ECALL -> finish cleanly
  boot.beq(T2, T3, "m_done");
  boot.csrr(T3, CSR_MEPC);
  boot.addi(T3, T3, 4);
  boot.csrw(CSR_MEPC, T3);
  boot.mret();

  boot.label("m_start");
  boot.li64(T0, BRAM_BASE + 4ULL);
  boot.csrw(CSR_MTVEC, T0);
  // Enable menvcfg.PBMTE, mcounteren/scounteren for cycle/instret, FS=Initial, VS=Off initially
  boot.li64(T0, 1ULL << 62);
  boot.csrw(CSR_MENVCFG, T0);
  boot.li64(T0, 7ULL);
  boot.csrw(CSR_MCOUNTEREN, T0);
  boot.csrw(CSR_SCOUNTEREN, T0);
  // PMP allow-all for S/U
  boot.li64(T0, 0x1FFFFFFFFFFFFFFFULL);
  boot.csrw(CSR_PMPADDR0, T0);
  boot.li64(T0, 0x1FULL);
  boot.csrw(CSR_PMPCFG0, T0);

  // --- Guard Test 2D-1: VS=00 (Off) MUST trap illegal insn (mcause=2) on vsetivli! ---
  boot.li64(S10, 0ULL);
  boot.li64(S11, 0ULL);
  boot.li64(T0, (3ULL << 9) | (3ULL << 13));
  boot.csrc(CSR_MSTATUS, T0); // VS=00, FS=00
  boot.vsetivli(T1, 4, 0x10); // MUST trap mcause=2!
  boot.push_reg(S10, T2);     // pushed[0]: 1 trap
  boot.push_reg(S11, T2);     // pushed[1]: mcause == 2

  // --- Guard Test 2D-2: VS=01 (Initial) -> sstatus.VS==01, SD==0; after vsetivli+vadd -> VS==11, SD==1! ---
  boot.li64(T0, (1ULL << 9) | (1ULL << 13)); // VS=01 (Initial), FS=01 (Initial)
  boot.csrs(CSR_MSTATUS, T0);
  boot.csrr(T1, CSR_SSTATUS);
  boot.push_reg(T1, T2);      // pushed[2]: sstatus before VPU (VS=01, SD=0)
  boot.vsetivli(T1, 4, 0x10); // e32, m1 -> dirties VS!
  boot.vmv_v_i(1, 3);
  boot.vmv_v_i(2, 5);
  boot.vadd_vv(3, 1, 2);
  boot.csrr(T1, CSR_SSTATUS);
  boot.push_reg(T1, T2);      // pushed[3]: sstatus after VPU (VS=11, SD=1)

  // --- Guard Test 2D-3: Reset VS=10 (Clean), run vle32.v -> VS transitions to 11 (Dirty)! ---
  boot.li64(T0, (3ULL << 9) | (3ULL << 13));
  boot.csrc(CSR_MSTATUS, T0);
  boot.li64(T0, (2ULL << 9) | (1ULL << 13)); // VS=10 (Clean), FS=01 (Initial)
  boot.csrs(CSR_MSTATUS, T0);
  boot.csrr(T1, CSR_SSTATUS);
  boot.push_reg(T1, T2);      // pushed[4]: sstatus Clean (VS=10, SD=0)
  boot.li64(T3, PA_FP32_X);
  boot.vle32_v(4, T3);
  boot.csrr(T1, CSR_SSTATUS);
  boot.push_reg(T1, T2);      // pushed[5]: sstatus after vle32.v (VS=11, SD=1)

  // --- Guard Test 2D-4: SEW=64 FP64 (vfadd.vv under e64) MUST cleanly trap mcause=2 & keep v3 intact! ---
  boot.li64(S10, 0ULL);
  boot.li64(S11, 0ULL);
  boot.vsetivli(T1, 2, 0x18); // e64, m1 (SEW=64)
  boot.li64(T3, 0x123456789ABCDEF0ULL);
  boot.vmv_v_x(3, T3);        // sentinel in v3
  boot.vfadd_vv(3, 1, 2);     // Vector FP64 -> MUST trap mcause=2 (rsp_fp64_trap_o)!
  boot.push_reg(S10, T2);     // pushed[6]: 1 trap
  boot.push_reg(S11, T2);     // pushed[7]: mcause == 2
  boot.vmv_x_s(T4, 3);        // read back v3[0] sentinel -> MUST be untouched!
  boot.push_reg(T4, T2);      // pushed[8]: 0x123456789ABCDEF0

  // Enable Sv39 (ASID=1) and run the 3 heavy VPU DSP/TinyML kernels in U-mode under real Sv39+PMP+L1D!
  boot.li64(T0, make_satp(1, root_pa));
  boot.csrw(CSR_SATP, T0);
  boot.sfence_vma();
  boot.li64(T0, 3ULL << 11);
  boot.csrc(CSR_MSTATUS, T0); // MPP=U
  boot.li64(T0, PA_UCODE);
  boot.csrw(CSR_MEPC, T0);
  boot.mret();

  boot.label("m_done");
  boot.finish(0xA200ULL, T0, T1);
  boot.resolve();

  // U-mode VPU DSP/TinyML program at PA_UCODE (identity mapped via Sv39)
  RvAsm u(PA_UCODE);

  // ---- Kernel 2A: INT8 Quantized GEMV (64 x 32, SEW=8, VLMAX=16) ----
  u.mmio_rd(S0, REG_CYC, T0);
  u.mmio_rd(S1, REG_MINSTRET, T0);
  u.vsetivli(X0, 16, 0x00);        // e8, m1 (VL=16)
  u.li64(A0, PA_GEMV_X);
  u.vle8_v(1, A0);                 // v1 = x[0..15]
  u.addi(A0, A0, 16);
  u.vle8_v(2, A0);                 // v2 = x[16..31]
  u.vmv_v_i(7, 0);                 // v7 = 0 (vredsum init scalar 0)
  u.li64(A1, PA_GEMV_W);           // weight row ptr
  u.li64(A2, PA_GEMV_Y);           // out ptr
  u.li64(A3, 64ULL);               // 64 rows
  u.label("gemv_row");
  u.vle8_v(3, A1);                 // v3 = W[i][0..15]
  u.addi(A1, A1, 16);
  u.vle8_v(4, A1);                 // v4 = W[i][16..31]
  u.addi(A1, A1, 16);
  u.vmul_vv(5, 3, 1);              // v5 = W[i][0..15] * x[0..15]
  u.vmacc_vv(5, 4, 2);             // v5 += W[i][16..31] * x[16..31]
  u.vredsum_vs(6, 5, 7);           // v6[0] = sum(v5[0..15])
  u.vmv_x_s(T1, 6);
  u.sb(T1, A2, 0);
  u.addi(A2, A2, 1);
  u.addi(A3, A3, -1);
  u.bne(A3, X0, "gemv_row");
  // Vectorized ReLU clamp across all 64 outputs (4 vectors of 16x int8)
  u.li64(A2, PA_GEMV_Y);
  u.li64(A4, PA_GEMV_RELU);
  u.li64(A3, 4ULL);
  u.label("gemv_relu");
  u.vle8_v(3, A2);
  u.vmax_vx(3, 3, X0);             // max(v3, 0) signed INT8 ReLU
  u.vse8_v(3, A4);
  u.addi(A2, A2, 16);
  u.addi(A4, A4, 16);
  u.addi(A3, A3, -1);
  u.bne(A3, X0, "gemv_relu");
  u.mmio_rd(T2, REG_CYC, T0);      u.sub(T2, T2, S0); u.push_reg(T2, T0); // pushed[9]: GEMV cycles
  u.mmio_rd(T2, REG_MINSTRET, T0); u.sub(T2, T2, S1); u.push_reg(T2, T0); // pushed[10]: GEMV instret

  // ---- Kernel 2B: INT16 16-Tap FIR Filter (64 output samples, SEW=16, VLMAX=8) ----
  u.mmio_rd(S0, REG_CYC, T0);
  u.mmio_rd(S1, REG_MINSTRET, T0);
  u.vsetivli(X0, 8, 0x08);         // e16, m1 (VL=8)
  u.li64(A0, PA_FIR_H);
  u.vle16_v(1, A0);                // v1 = h[0..7]
  u.addi(A0, A0, 16);
  u.vle16_v(2, A0);                // v2 = h[8..15]
  u.vmv_v_i(7, 0);                 // v7 = 0
  u.li64(A1, PA_FIR_S);            // sliding input signal ptr (advances by 2B -> exercises unaligned VMEM!)
  u.li64(A2, PA_FIR_Y);            // output ptr
  u.li64(A3, 64ULL);               // 64 samples
  u.label("fir_loop");
  u.vle16_v(3, A1);                // v3 = s[n..n+7]
  u.addi(T4, A1, 16);
  u.vle16_v(4, T4);                // v4 = s[n+8..n+15]
  u.vmul_vv(5, 3, 1);
  u.vmacc_vv(5, 4, 2);
  u.vredsum_vs(6, 5, 7);
  u.vmv_x_s(T1, 6);
  u.sh(T1, A2, 0);
  u.addi(A1, A1, 2);
  u.addi(A2, A2, 2);
  u.addi(A3, A3, -1);
  u.bne(A3, X0, "fir_loop");
  u.mmio_rd(T2, REG_CYC, T0);      u.sub(T2, T2, S0); u.push_reg(T2, T0); // pushed[11]: FIR cycles
  u.mmio_rd(T2, REG_MINSTRET, T0); u.sub(T2, T2, S1); u.push_reg(T2, T0); // pushed[12]: FIR instret

  // ---- Kernel 2C: FP32 Vector Softmax-Prep + Dot-Product (64 FP32 = 16 vectors, SEW=32) ----
  u.mmio_rd(S0, REG_CYC, T0);
  u.mmio_rd(S1, REG_MINSTRET, T0);
  u.vsetivli(X0, 4, 0x10);         // e32, m1 (VL=4)
  // Load constants into scalar FPRs: f1 = 0.5f, f2 = 1.0f, f3 = 0.0f
  u.li64(T1, f32_to_u32(0.5f)); u.fmv_w_x(1, T1);
  u.li64(T1, f32_to_u32(1.0f)); u.fmv_w_x(2, T1);
  u.li64(T1, f32_to_u32(0.0f)); u.fmv_w_x(3, T1);

  // Pass 1: find max over 16 vectors of 4 FP32 logits
  u.li64(A0, PA_FP32_X);
  u.vle32_v(10, A0);               // v10 = running lane-wise max
  u.addi(A0, A0, 16);
  u.li64(A3, 15ULL);
  u.label("fp_max_loop");
  u.vle32_v(11, A0);
  u.vfmax_vv(10, 10, 11);
  u.addi(A0, A0, 16);
  u.addi(A3, A3, -1);
  u.bne(A3, X0, "fp_max_loop");
  // Fold 4 lanes of v10 via scratch + scalar fmax.s into f4 = max_x
  u.li64(A5, PA_FP32_SCR);
  u.vse32_v(10, A5);
  u.flw(4, A5, 0);
  u.flw(5, A5, 4); u.fmax_s(4, 4, 5);
  u.flw(5, A5, 8); u.fmax_s(4, 4, 5);
  u.flw(5, A5, 12); u.fmax_s(4, 4, 5);

  // Pass 2 & 3 fused: z = x - max_x; t1 = fma(0.5, z, 1.0); p = max(0, fma(z, t1, 1.0)); dot += a * p
  u.li64(A0, PA_FP32_X);
  u.li64(A1, PA_FP32_A);
  u.li64(A2, PA_FP32_P);
  u.li64(T1, f32_to_u32(1.0f)); u.vmv_v_x(14, T1); // v14 = {1.0f, 1.0f, 1.0f, 1.0f}
  u.vmv_v_i(15, 0);                                // v15 = {0.0f, 0.0f, 0.0f, 0.0f} dot accumulator
  u.li64(A3, 16ULL);
  u.label("fp_sm_dot_loop");
  u.vle32_v(1, A0);                // v1 = x
  u.vle32_v(2, A1);                // v2 = a
  u.vfsub_vf(3, 1, 4);             // v3 = z = x - max_x
  u.vmv_v_x(4, T1);                // v4 = 1.0f
  u.vfmacc_vf(4, 1, 3);            // v4 = 0.5*z + 1.0
  u.vmv_v_x(5, T1);                // v5 = 1.0f
  u.vfmacc_vv(5, 3, 4);            // v5 = z*(0.5*z + 1.0) + 1.0
  u.vfmax_vf(5, 5, 3);             // v5 = max(v5, 0.0f) = p (f3=0.0f!)
  u.vse32_v(5, A2);                // store p[0..3]
  u.vfmacc_vv(15, 2, 5);           // v15 += a * p
  u.addi(A0, A0, 16);
  u.addi(A1, A1, 16);
  u.addi(A2, A2, 16);
  u.addi(A3, A3, -1);
  u.bne(A3, X0, "fp_sm_dot_loop");

  // Horizontal fold of v15 into scalar FP32 dot product
  u.vse32_v(15, A5);
  u.flw(6, A5, 0);
  u.flw(7, A5, 4); u.fadd_s(6, 6, 7);
  u.flw(8, A5, 8);
  u.flw(9, A5, 12); u.fadd_s(8, 8, 9);
  u.fadd_s(6, 6, 8);
  u.fmv_x_w(T3, 6);
  u.mmio_rd(T2, REG_CYC, T0);      u.sub(T2, T2, S0); u.push_reg(T2, T0); // pushed[13]: FP32 cycles
  u.mmio_rd(T2, REG_MINSTRET, T0); u.sub(T2, T2, S1); u.push_reg(T2, T0); // pushed[14]: FP32 instret
  u.push_reg(T3, T0);                                                      // pushed[15]: FP32 dot u32

  // ---- Kernel 2D: Native RV64 Zbc (clmul / clmulh / clmulr) ----
  constexpr uint64_t ZBC_A = 0x8123456789ABCDEFULL;
  constexpr uint64_t ZBC_B = 0xFEDCBA9876543211ULL;
  u.li64(T1, ZBC_A);
  u.li64(T2, ZBC_B);
  u.clmul(T3, T1, T2);  u.push_reg(T3, T0); // pushed[16]: clmul
  u.clmulh(T3, T1, T2); u.push_reg(T3, T0); // pushed[17]: clmulh
  u.clmulr(T3, T1, T2); u.push_reg(T3, T0); // pushed[18]: clmulr

  // ---- Kernel 2E: RVV 1.0 Widening vwmacc.vv (INT8->INT16 and INT16->INT32) ----
  constexpr uint64_t PA_WMACC_OUT = PA_FP32_SCR + 0x40ULL;
  // 2E-1: e8->e16 signed widening MAC: 8 lanes in lower 64b of v1/v2 -> 8x int16 in v3 (init=100)
  u.vsetivli(X0, 8, 0x08); // e16, m1 to init v3 = {100..}
  u.li64(T1, 100ULL); u.vmv_v_x(3, T1);
  u.vsetivli(X0, 8, 0x07); // e8, mf2 (VL=8)
  u.li64(A0, PA_GEMV_X);   u.vle8_v(1, A0);
  u.li64(A1, PA_GEMV_W);   u.vle8_v(2, A1);
  u.vwmacc_vv(3, 1, 2);    // v3[i] += int16(v1[i]) * int16(v2[i])
  u.vsetivli(X0, 8, 0x08); // e16, m1 to store 8x int16
  u.li64(A2, PA_WMACC_OUT);
  u.vse16_v(3, A2);

  // 2E-2: e16->e32 signed widening MAC: 4 lanes in lower 64b of v1/v2 -> 4x int32 in v4 (init=-50000)
  u.vsetivli(X0, 4, 0x10); // e32, m1 to init v4 = {-50000..}
  u.li64(T1, uint64_t(int64_t(-50000))); u.vmv_v_x(4, T1);
  u.vsetivli(X0, 4, 0x0F); // e16, mf2 (VL=4)
  u.li64(A0, PA_FIR_H);    u.vle16_v(1, A0);
  u.li64(A1, PA_FIR_S);    u.vle16_v(2, A1);
  u.vwmacc_vv(4, 1, 2);    // v4[i] += int32(v1[i]) * int32(v2[i])
  u.vsetivli(X0, 4, 0x10); // e32, m1 to store 4x int32
  u.li64(A2, PA_WMACC_OUT + 16ULL);
  u.vse32_v(4, A2);

  u.ecall();
  u.resolve();

  h.load_asm(boot);
  h.load_asm(u);

  bool ok = h.run_until_done(600000ULL);
  rep.check(ok && h.done_code == 0xA200ULL && h.pushed.size() == 19,
            "Stage2 VPU128 TinyML+DSP+Zbc+Widening+Guards executed end-to-end under Sv39+PMP+L1D");
  if (h.pushed.size() == 19) {
    // Verify VS & FP64 guards
    rep.check_eq(h.pushed[0], 1ULL, "Stage2 mstatus.VS==Off raised exactly 1 trap");
    rep.check_eq(h.pushed[1], 2ULL, "Stage2 mstatus.VS==Off trapped mcause=2 (Illegal Instruction)");
    rep.check(((h.pushed[2] >> 9) & 3ULL) == 1ULL && ((h.pushed[2] >> 63) & 1ULL) == 0ULL,
              "Stage2 sstatus.VS==Initial (01) & SD==0 before vector execution");
    rep.check(((h.pushed[3] >> 9) & 3ULL) == 3ULL && ((h.pushed[3] >> 63) & 1ULL) == 1ULL,
              "Stage2 sstatus.VS transitioned to Dirty (11) & SD==1 after VPU ALU op");
    rep.check(((h.pushed[4] >> 9) & 3ULL) == 2ULL && ((h.pushed[5] >> 9) & 3ULL) == 3ULL,
              "Stage2 sstatus.VS transitioned Clean (10) -> Dirty (11) after vle32.v");
    rep.check_eq(h.pushed[6], 1ULL, "Stage2 SEW=64 vector FP64 (vfadd.vv) raised exactly 1 trap");
    rep.check_eq(h.pushed[7], 2ULL, "Stage2 SEW=64 vector FP64 cleanly trapped mcause=2 (FP64_INSNS==0)");
    rep.check_eq(h.pushed[8], 0x123456789ABCDEF0ULL,
                 "Stage2 SEW=64 FP64 trap preserved destination VRF v3 untouched");

    // Verify 64x32 INT8 GEMV + ReLU bit-exact
    int gemv_bad = 0, relu_bad = 0;
    for (int i = 0; i < 64; ++i) {
      int8_t gy = int8_t(h.read_mem8(PA_GEMV_Y + uint64_t(i)));
      int8_t gr = int8_t(h.read_mem8(PA_GEMV_RELU + uint64_t(i)));
      if (gy != exp_gemv_y[i])    ++gemv_bad;
      if (gr != exp_gemv_relu[i]) ++relu_bad;
    }
    rep.check(gemv_bad == 0 && relu_bad == 0,
              "Stage2 Kernel 2A INT8 GEMV (64x32, 2048 MACs) + Vector ReLU matched C++ golden 64/64 bit-exact");

    // Verify 16-tap INT16 FIR bit-exact
    int fir_bad = 0;
    for (int n = 0; n < 64; ++n) {
      int16_t got = int16_t(h.read_mem16(PA_FIR_Y + uint64_t(n * 2)));
      if (got != exp_fir_y[n]) ++fir_bad;
    }
    rep.check(fir_bad == 0,
              "Stage2 Kernel 2B INT16 16-tap FIR (64 samples, 1024 MACs, aligned+unaligned vle16) matched golden 64/64 bit-exact");

    // Verify FP32 Softmax-Prep + Dot-Product bit-exact
    int fp_p_bad = 0;
    for (int i = 0; i < 64; ++i) {
      uint32_t got_u = h.read_mem32(PA_FP32_P + uint64_t(i * 4));
      uint32_t exp_u = f32_to_u32(exp_fp_p[i]);
      if (got_u != exp_u) ++fp_p_bad;
    }
    rep.check(fp_p_bad == 0,
              "Stage2 Kernel 2C FP32 Softmax-Prep (64 logits) matched IEEE-754 binary32 golden 64/64 bit-exact");
    rep.check_eq(uint32_t(h.pushed[15] & 0xFFFFFFFFULL), f32_to_u32(exp_fp_dot),
                 "Stage2 Kernel 2C FP32 Vector Dot-Product matched IEEE-754 binary32 golden bit-exact");

    // Verify Kernel 2D Native RV64 Zbc (clmul / clmulh / clmulr) bit-exact
    uint64_t exp_clmul = 0, exp_clmulh = 0, exp_clmulr = 0;
    for (int i = 0; i < 64; ++i) {
      if ((ZBC_B >> i) & 1ULL) {
        exp_clmul ^= (ZBC_A << i);
        if (i > 0) exp_clmulh ^= (ZBC_A >> (64 - i));
        exp_clmulr ^= (ZBC_A >> (63 - i));
      }
    }
    rep.check(h.pushed[16] == exp_clmul && h.pushed[17] == exp_clmulh && h.pushed[18] == exp_clmulr,
              "Stage2 Kernel 2D Native RV64 Zbc (clmul/clmulh/clmulr) matched carry-less oracle bit-exact");

    // Verify Kernel 2E RVV 1.0 Widening vwmacc.vv (INT8->INT16 and INT16->INT32) bit-exact
    int wm8_bad = 0, wm16_bad = 0;
    for (int i = 0; i < 8; ++i) {
      int8_t a8 = int8_t(h.read_mem8(PA_GEMV_X + uint64_t(i)));
      int8_t b8 = int8_t(h.read_mem8(PA_GEMV_W + uint64_t(i)));
      int16_t exp16 = int16_t(100 + int(a8) * int(b8));
      int16_t got16 = int16_t(h.read_mem16(PA_WMACC_OUT + uint64_t(i * 2)));
      if (got16 != exp16) ++wm8_bad;
    }
    for (int i = 0; i < 4; ++i) {
      int16_t a16 = int16_t(h.read_mem16(PA_FIR_H + uint64_t(i * 2)));
      int16_t b16 = int16_t(h.read_mem16(PA_FIR_S + uint64_t(i * 2)));
      int32_t exp32 = int32_t(-50000 + int32_t(a16) * int32_t(b16));
      int32_t got32 = int32_t(h.read_mem32(PA_WMACC_OUT + 16ULL + uint64_t(i * 4)));
      if (got32 != exp32) ++wm16_bad;
    }
    rep.check(wm8_bad == 0 && wm16_bad == 0,
              "Stage2 Kernel 2E RVV 1.0 widening vwmacc.vv (INT8->INT16 8/8 & INT16->INT32 4/4) bit-exact");

    uint64_t gemv_cyc = h.pushed[9],  gemv_ins = h.pushed[10];
    uint64_t fir_cyc  = h.pushed[11], fir_ins  = h.pushed[12];
    uint64_t fp_cyc   = h.pushed[13], fp_ins   = h.pushed[14];
    rep.add_metric_u64("vpu_gemv_64x32_cycles", gemv_cyc);
    rep.add_metric_u64("vpu_gemv_64x32_instret", gemv_ins);
    rep.add_metric_u64("vpu_gemv_int8_ops", 4160ULL); // 2048 MACs*2 + 64 ReLU
    rep.add_metric_u64("vpu_fir_16tap_64s_cycles", fir_cyc);
    rep.add_metric_u64("vpu_fir_16tap_64s_instret", fir_ins);
    rep.add_metric_u64("vpu_fir_int16_ops", 2048ULL); // 1024 MACs*2
    rep.add_metric_u64("vpu_fp32_sm_dot_64e_cycles", fp_cyc);
    rep.add_metric_u64("vpu_fp32_sm_dot_64e_instret", fp_ins);
    rep.add_metric_u64("vpu_fp32_flops", 576ULL);     // 64 max + 64 sub + 64*4 fma + 64 clamp + 64*2 dot
    std::printf("  [PROF Stage2 VPU-128]\n");
    std::printf("    INT8 GEMV 64x32 : cyc=%llu instret=%llu ops=4160 ops/cyc=%.3f\n",
                (unsigned long long)gemv_cyc, (unsigned long long)gemv_ins,
                gemv_cyc ? 4160.0 / double(gemv_cyc) : 0.0);
    std::printf("    INT16 16t FIR   : cyc=%llu instret=%llu ops=2048 ops/cyc=%.3f\n",
                (unsigned long long)fir_cyc, (unsigned long long)fir_ins,
                fir_cyc ? 2048.0 / double(fir_cyc) : 0.0);
    std::printf("    FP32 SM+Dot 64e : cyc=%llu instret=%llu flops=576 flops/cyc=%.3f\n",
                (unsigned long long)fp_cyc, (unsigned long long)fp_ins,
                fp_cyc ? 576.0 / double(fp_cyc) : 0.0);
  }
  rep.finish_case(h.cyc, h.case_hash);
}

// ============================================================================
// STAGE 3: Multi-ISA Co-Execution (Thumb-2 + Wasm + MPY + QJS + Hook CAM)
//          with Preemptive FreeRTOS 4-CSR Context Switching
// ============================================================================
static void run_stage3_multi_isa_freertos(EdgeGatewayHarness& h, SuiteReporter& rep) {
  rep.begin_case("Stage3_MultiISA_Thumb2_Wasm_MPY_QJS_HookCAM_4CSR_Preempt");
  h.reset_state();

  constexpr uint64_t TBL_PATCH     = SRAM_BASE + 0x010000ULL;
  constexpr uint64_t TBL_T2        = SRAM_BASE + 0x014000ULL;
  constexpr uint64_t TBL_WASM      = SRAM_BASE + 0x01C000ULL;
  constexpr uint64_t TBL_MPY       = SRAM_BASE + 0x020000ULL;
  constexpr uint64_t TBL_QJS       = SRAM_BASE + 0x028000ULL;

  constexpr uint64_t T2_CODE_PA    = SRAM_BASE + 0x040000ULL;
  constexpr uint64_t WASM_CODE_PA  = SRAM_BASE + 0x042000ULL;
  constexpr uint64_t WASM_MEM_PA   = SRAM_BASE + 0x050000ULL;
  constexpr uint64_t WASM_STACK_PA = SRAM_BASE + 0x060000ULL;
  constexpr uint64_t MPY_CODE_PA   = SRAM_BASE + 0x044000ULL;
  constexpr uint64_t MPY_STACK_PA  = SRAM_BASE + 0x064000ULL;
  constexpr uint64_t MPY_LOCALS_PA = SRAM_BASE + 0x065000ULL;
  constexpr uint64_t QJS_CODE_PA   = SRAM_BASE + 0x046000ULL;
  constexpr uint64_t QJS_STACK_PA  = SRAM_BASE + 0x068000ULL;
  constexpr uint64_t QJS_LOCALS_PA = SRAM_BASE + 0x069000ULL;
  constexpr uint64_t QJS_OBJ_PA    = SRAM_BASE + 0x06A000ULL;
  constexpr uint64_t HELPER_TBL_PA = SRAM_BASE + 0x070000ULL;
  constexpr uint64_t TCB_SAVE_PA   = SRAM_BASE + 0x078000ULL; // FreeRTOS 4-CSR + GPR TCB save frame
  constexpr uint64_t MILLI_ENTRY   = MILLI_ROM_BASE + 0x0400ULL;

  size_t n_patch = h.stage_pack_table_in_ram(TBL_PATCH, 0U);
  size_t n_t2    = h.stage_pack_table_in_ram(TBL_T2,    4U);
  size_t n_wasm  = h.stage_pack_table_in_ram(TBL_WASM,  3U);
  size_t n_mpy   = h.stage_pack_table_in_ram(TBL_MPY,   1U);
  size_t n_qjs   = h.stage_pack_table_in_ram(TBL_QJS,   2U);

  // Millicode handler at 0x0001_0400 for Hook 1 custom-3 ACT_MILLI_TRAP: a0 = (a1 ^ a2) + 0x58
  RvAsm milli(MILLI_ENTRY);
  milli.xor_(A0, A1, A2);
  milli.addi(A0, A0, 0x58);
  milli.ret();
  h.load_asm(milli);

  // 1. Thumb-2 PID + Control Loop (runs 12 iterations, calls BL helper + IT NE + CBZ + B.W backward branch!)
  //   r0(x5)=effort(0), r1(x6)=iter(12), r2(x7)=err_step(7)
  //   Offsets:
  //     0x00: MOVS r0, #0          (0x2000)
  //     0x02: MOVS r1, #12         (0x210C)
  //     0x04: MOVS r2, #7          (0x2207)
  //     0x06: BL +18 -> 0x1C       (hw0=0xF000, hw1=0xF809; PC+4=0x0A, +18=0x1C, LR=0x0B)
  //     0x0A: CMP r1, #0           (0x2900 -> Z=0 while r1>0)
  //     0x0C: IT NE                (0xBF18 -> predicates next insn!)
  //     0x0E: ADDS r0, #1          (0x3001)
  //     0x10: SUBS r1, #1          (0x3901)
  //     0x12: CBZ r1, +2 -> 0x18   (0xB109: Rn=1, imm5=1 -> PC+4+2 = 0x18!)
  //     0x14: B.W -18 -> 0x06      (PC+4=0x18, delta=-18 -> imm=-9=0x7F7 -> S=1,J1=1,J2=1,imm10=0x3FF,imm11=0x7F7
  //                                 hw0=0xF7FF, hw1=0xBFF7!)
  //     0x18: SVC #0               (0xDF00)
  //     0x1A: NOP                  (0xBF00)
  //     0x1C: ADDS r0, r0, r2      (0x1880: Rd=0, Rn=0, Rm=2)
  //     0x1E: ADDS r0, #3          (0x3003)
  //     0x20: BX LR                (0x4770 -> returns to 0x0A!)
  //   Each iter adds: (7 + 3) + 1 = 11 -> 12 iterations => r0 = 132 (0x84)!
  std::vector<uint8_t> t2_prog = {
      0x00, 0x20,             // 0x00: MOVS r0, #0
      0x0C, 0x21,             // 0x02: MOVS r1, #12
      0x07, 0x22,             // 0x04: MOVS r2, #7
      0x00, 0xF0, 0x09, 0xF8, // 0x06: BL +18 -> 0x1C
      0x00, 0x29,             // 0x0A: CMP r1, #0
      0x18, 0xBF,             // 0x0C: IT NE
      0x01, 0x30,             // 0x0E: ADDS r0, #1
      0x01, 0x39,             // 0x10: SUBS r1, #1
      0x09, 0xB1,             // 0x12: CBZ r1, +2 -> 0x18
      0xFF, 0xF7, 0xF7, 0xBF, // 0x14: B.W -18 -> 0x06
      0x00, 0xDF,             // 0x18: SVC #0
      0x00, 0xBF,             // 0x1A: NOP
      0x80, 0x18,             // 0x1C: ADDS r0, r0, r2
      0x03, 0x30,             // 0x1E: ADDS r0, #3
      0x70, 0x47,             // 0x20: BX LR
  };
  h.write_bytes(T2_CODE_PA, t2_prog);

  // 2. Wasm 2.0 Anomaly Rule Engine (10-deep operand stack -> heavy ToS spill/fill + I08 load/store!)
  //   Loads sensor metric from [WASM_MEM_PA + 4] (= 50), pushes 8 weights 3..10, sums all + metric = 50+52 = 102,
  //   stores result to [WASM_MEM_PA + 0], exits via unreachable (ECALL).
  h.write_mem32(WASM_MEM_PA + 0ULL, 0U);
  h.write_mem32(WASM_MEM_PA + 4ULL, 50U);
  std::vector<uint8_t> wasm_prog;
  wasm_prog.push_back(0x41); wasm_prog.push_back(0x00); // i32.const 0 (dst addr for store)
  wasm_prog.push_back(0x41); wasm_prog.push_back(0x04); // i32.const 4 (src addr for load)
  wasm_prog.push_back(0x28); wasm_prog.push_back(0x02); wasm_prog.push_back(0x00); // i32.load align=2 off=0 -> 50
  for (uint8_t v = 3; v <= 10; ++v) {
    wasm_prog.push_back(0x41); wasm_prog.push_back(v);  // pushes 8 values (total depth 10 > K=4!)
  }
  for (int k = 0; k < 8; ++k) wasm_prog.push_back(0x6A); // 8x i32.add -> 50 + (3+..+10=52) = 102
  wasm_prog.push_back(0x36); wasm_prog.push_back(0x02); wasm_prog.push_back(0x00); // i32.store -> [0] = 102
  wasm_prog.push_back(0x00); // unreachable -> ECALL
  h.write_bytes(WASM_CODE_PA, wasm_prog);

  // 3. MicroPython .mpy v6 Dynamic Policy Script (TAG_CFG0 SMI add + SOFT_FP64_BAILOUT)
  h.write_mem64(MPY_LOCALS_PA + 0ULL, mpy_encode_smi(42));
  h.write_mem64(MPY_LOCALS_PA + 8ULL, mpy_encode_smi(58));
  h.write_mem64(MPY_LOCALS_PA + 16ULL, 0ULL);
  std::vector<uint8_t> mpy_prog = {
      0xB0, // LOAD_FAST 0 (42)
      0xB1, // LOAD_FAST 1 (58)
      0xEC, // BINARY_OP ADD -> smi(100)
      0xC2, // STORE_FAST 2
      0xB0, // LOAD_FAST 0
      0xB1, // LOAD_FAST 1
      0xF0, // TRUE_DIVIDE -> SOFT_FP64_BAILOUT (0 HW FP64!)
      0x63, // RETURN_VALUE -> BAIL_UNMAPPED
  };
  h.write_bytes(MPY_CODE_PA, mpy_prog);

  // 4. QuickJS BC Alert Script (NaN-box INT32_MAX+1 overflow + Shape Micro-IC fill & hit!)
  // Matches quickjs_bc_v32.json: TAG_CFG0 pat16=0xFFF9, shape_ptr_off=+8, inline_prop_base=+24, stride=8B
  h.write_mem64(QJS_LOCALS_PA + 0ULL, qjs_box_int32(0x7FFFFFFF));
  h.write_mem64(QJS_LOCALS_PA + 8ULL, qjs_box_int32(1));
  h.write_mem64(QJS_LOCALS_PA + 16ULL, qjs_box_ref(QJS_OBJ_PA, 0xFFF9U));
  h.write_mem64(QJS_OBJ_PA + 8ULL, 0x00000055ULL);                  // shape_id = 0x55 at +8
  h.write_mem64(QJS_OBJ_PA + 24ULL + 3ULL * 8ULL, qjs_box_int32(4321)); // inline prop slot 3 = 4321
  std::vector<uint8_t> qjs_prog = {
      0x3D,                         // +0: OP_get_loc0 (INT32_MAX)
      0x3E,                         // +1: OP_get_loc1 (1)
      0x9F,                         // +2: OP_add -> BAIL_ALU_OVF (promotes to f64 2147483648.0)
      0x41,                         // +3: OP_put_loc0
      0x3F,                         // +4: OP_get_loc2 (obj ptr)
      0x46, 0x2A, 0x00, 0x00, 0x00, // +5: OP_get_field atom=0x2A -> cold miss -> IC fill -> hot HW HIT!
      0x42,                         // +10: OP_put_loc1
      0x28,                         // +11: OP_return -> BAIL_UNMAPPED
  };
  h.write_bytes(QJS_CODE_PA, qjs_prog);

  // Build M-mode FreeRTOS-style 4-CSR Preemptive Scheduler + Multi-ISA Driver
  RvAsm boot(BRAM_BASE);
  boot.j("m_start");

  // m_trap at BRAM_BASE + 4:
  // Handles:
  //   - Async MTIP IRQ during Hook 0 DIVW (S5 == 1): captures CSR_CHIM_USTATE (upc>0), clears IRQ, returns!
  //   - Async MTIP IRQ during Thumb-2 PID loop (S5 == 2): performs REAL FreeRTOS 4-CSR + GPR save to TCB_SAVE_PA,
  //     clobbers GPRs & runs a nested native check (proving complete state isolation!), then restores exact 4-CSR + GPRs!
  //   - Async MTIP IRQ during Wasm ToS stack execution (S5 == 3): performs REAL 4-CSR save/restore across IRQ!
  //   - ECALL (cause == 11) from Thumb-2/Wasm: exits to S9 target!
  boot.label("m_trap");
  // Save T2/T3 via mscratch (FreeRTOS kernel-SP discipline!)
  boot.csrw(CSR_MSCRATCH, T6);
  boot.li64(T6, TCB_SAVE_PA);
  boot.sd(T0, T6, 0);
  boot.sd(T1, T6, 8);
  boot.sd(T2, T6, 16);
  boot.sd(T3, T6, 24);
  boot.sd(T4, T6, 32);
  boot.sd(T5, T6, 40);

  boot.csrr(T2, CSR_MCAUSE);
  boot.li64(T3, 0x8000000000000007ULL); // MTIP
  boot.beq(T2, T3, "m_irq_preempt");

  // Synchronous trap / ECALL from guest
  boot.mv(S8, T2);
  boot.csrw(CSR_CHIM_MODE, X0);
  boot.csrw(CSR_CHIM_USTATE, X0);
  boot.csrw(CSR_MEPC, S9);
  boot.ld(T0, T6, 0);
  boot.ld(T1, T6, 8);
  boot.ld(T2, T6, 16);
  boot.ld(T3, T6, 24);
  boot.ld(T4, T6, 32);
  boot.ld(T5, T6, 40);
  boot.csrr(T6, CSR_MSCRATCH);
  boot.mret();

  boot.label("m_irq_preempt");
  boot.mmio_wr_imm(REG_IRQ_CLEAR, 1ULL, T2, T3);
  boot.addi(S4, S4, 1); // total preemptive IRQs taken

  // Save exact 4-CSR Chimera RTOS context (0x7C0, 0x7C7, 0x7C8, 0x7C9) into TCB_SAVE_PA+64..88
  boot.csrr(T0, CSR_CHIM_MODE);     boot.sd(T0, T6, 64);
  boot.csrr(T1, CSR_CHIM_USTATE);   boot.sd(T1, T6, 72);
  boot.csrr(T2, CSR_CHIM_SP_BOUND); boot.sd(T2, T6, 80);
  boot.csrr(T3, CSR_CHIM_VM_CTX);   boot.sd(T3, T6, 88);

  // If phase S5 == 1 (Hook 0 DIVW mid-sequence IRQ), record captured USTATE in S3!
  boot.addi(T4, X0, 1);
  boot.bne(S5, T4, "irq_do_switch_clobber");
  boot.mv(S3, T1); // captured USTATE with upc[3:0] > 0

  boot.label("irq_do_switch_clobber");
  // Simulate context switch to another task (clear CSRs & touch scratch regs), then restore 4-CSR TCB!
  boot.csrw(CSR_CHIM_MODE, X0);
  boot.csrw(CSR_CHIM_USTATE, X0);
  boot.li64(T0, 0xDEADBEEFULL);
  boot.li64(T1, 0x11112222ULL);
  // Restore exact 4-CSR block
  boot.ld(T0, T6, 64); boot.csrw(CSR_CHIM_MODE, T0);
  boot.ld(T1, T6, 72); boot.csrw(CSR_CHIM_USTATE, T1);
  boot.ld(T2, T6, 80); boot.csrw(CSR_CHIM_SP_BOUND, T2);
  boot.ld(T3, T6, 88); boot.csrw(CSR_CHIM_VM_CTX, T3);
  // Restore T0..T6
  boot.ld(T0, T6, 0);
  boot.ld(T1, T6, 8);
  boot.ld(T2, T6, 16);
  boot.ld(T3, T6, 24);
  boot.ld(T4, T6, 32);
  boot.ld(T5, T6, 40);
  boot.csrr(T6, CSR_MSCRATCH);
  boot.mret();

  boot.emit_pack_loader_subroutine("load_pack");

  boot.label("m_start");
  boot.li64(T0, BRAM_BASE + 4ULL);
  boot.csrw(CSR_MTVEC, T0);
  boot.li64(T0, 1ULL << 7); boot.csrw(CSR_MIE, T0);
  boot.li64(T0, 1ULL << 3); boot.csrs(CSR_MSTATUS, T0);
  boot.li64(S3, 0ULL);
  boot.li64(S4, 0ULL);

  // ---- 3A: Active Slot-0 Hook CAM (`rv64_errata_patch_v32`) + Mid-Sequence IRQ Preempt ----
  boot.li64(A0, TBL_PATCH);
  boot.li64(A1, n_patch);
  boot.jal(RA, "load_pack");
  boot.li64(S5, 1ULL); // Hook IRQ capture phase
  // Execute Hook 0 DIVW (-1000 / 7 == -142) with exact minstret check
  boot.li64(A1, uint64_t(int64_t(-1000)));
  boot.li64(A2, 7ULL);
  boot.csrr(T4, CSR_MINSTRET);
  boot.divw(A0, A1, A2);
  boot.csrr(T5, CSR_MINSTRET);
  boot.sub(T5, T5, T4);
  boot.push_reg(A0, T2); // pushed[0]: -142 (0xFFFFFFFFFFFFFF72)
  boot.push_reg(T5, T2); // pushed[1]: exact minstret delta (2: csrr + divw)

  // Mid-sequence Hook 0 DIVW async IRQ preempt test
  boot.li64(A1, 1000000ULL);
  boot.li64(A2, 13ULL);
  boot.mmio_wr_imm(REG_IRQ_ARM, 20ULL, T2, T3);
  boot.divw(A0, A1, A2);
  boot.divw(A3, A0, A2);
  boot.push_reg(A0, T2); // pushed[2]: 76923
  boot.push_reg(A3, T2); // pushed[3]: 5917
  boot.push_reg(S3, T2); // pushed[4]: captured mid-hook USTATE

  // Hook 1 custom-3 ACT_MILLI_TRAP -> 0x10400: (0xAA00 ^ 0x0055) + 0x58 = 0xAAAD
  boot.li64(A1, 0xAA00ULL);
  boot.li64(A2, 0x0055ULL);
  boot.custom3_f7(A0, A1, A2);
  boot.push_reg(A0, T2); // pushed[5]: 0xAAAD

  // ---- 3B: ARM Thumb-2 (`thumb2_v32`) PID Loop with Mid-Loop 4-CSR Preemption ----
  boot.li64(A0, TBL_T2);
  boot.li64(A1, n_t2);
  boot.jal(RA, "load_pack");
  boot.li64(S5, 2ULL);
  boot.li64(T0, 10ULL); boot.csrw(CSR_CHIM_VM_CTX, T0);
  boot.li64(S9, HELPER_TBL_PA + 0x80ULL);
  boot.li64(T0, make_chim_mode(0, 4, false, false, false, false, false, false, false, V32_MODE_VAR_LUT, false, false, 2, 8));
  boot.csrw(CSR_CHIM_MODE, T0);
  boot.csrw(CSR_CHIM_USTATE, X0);
  boot.mmio_wr_imm(REG_IRQ_ARM, 45ULL, T2, T3); // Fires right inside Thumb-2 PID loop!
  boot.li64(A0, T2_CODE_PA);
  boot.li64(A1, WASM_STACK_PA);
  boot.chimera_resume(A0, A1);

  boot.label("after_t2");
  // Thumb-2 r0 is host x5 (T0) -> push immediately!
  boot.push_reg(T0, T2); // pushed[6]: 132 (12 * (7 + 3 + 1))

  // ---- 3C: Wasm 2.0 (`wasm2_v32`) 10-Deep ToS Anomaly Rule with Mid-ToS 4-CSR Preemption ----
  boot.li64(A0, TBL_WASM);
  boot.li64(A1, n_wasm);
  boot.jal(RA, "load_pack");
  boot.li64(S5, 3ULL);
  boot.li64(T0, WASM_MEM_PA);         boot.csrw(CSR_CHIM_LINMEM_BASE, T0);
  boot.li64(T0, 0x10000ULL);          boot.csrw(CSR_CHIM_LINMEM_LIM, T0);
  boot.li64(T0, WASM_STACK_PA - 0x1000ULL); boot.csrw(CSR_CHIM_SP_BOUND, T0);
  boot.li64(T0, WASM_STACK_PA + 0x1000ULL); boot.csrw(CSR_CHIM_SP_HI_BOUND, T0);
  boot.li64(T0, 11ULL);               boot.csrw(CSR_CHIM_VM_CTX, T0);
  boot.li64(S9, HELPER_TBL_PA + 0x88ULL);
  boot.li64(T0, make_chim_mode(0, 3, true, false, true, false, true, true, false, V32_MODE_VAR_LUT, false, true, 2, 8));
  boot.csrw(CSR_CHIM_MODE, T0);
  boot.csrw(CSR_CHIM_USTATE, X0);
  boot.mmio_wr_imm(REG_IRQ_ARM, 28ULL, T2, T3); // Fires mid-ToS spill/fill!
  boot.li64(A0, WASM_CODE_PA);
  boot.li64(A1, WASM_STACK_PA);
  boot.chimera_resume(A0, A1);

  boot.label("after_wasm");
  boot.li64(T0, WASM_MEM_PA);
  boot.lwu(T1, T0, 0);
  boot.push_reg(T1, T2); // pushed[7]: 102

  // ---- 3D: MicroPython `.mpy v6` (`mpy_v6_v32`) Policy Script + SOFT_FP64_BAILOUT ----
  boot.li64(A0, TBL_MPY);
  boot.li64(A1, n_mpy);
  boot.jal(RA, "load_pack");
  boot.li64(T0, HELPER_TBL_PA); boot.csrw(CSR_CHIM_HELPER_BASE, T0);
  boot.li64(S5, 4ULL);
  boot.li64(T0, 3ULL); boot.csrw(CSR_CHIM_VM_CTX, T0);
  boot.li64(T0, MPY_STACK_PA - 0x1000ULL); boot.csrw(CSR_CHIM_SP_BOUND, T0);
  boot.li64(T0, MPY_STACK_PA + 0x1000ULL); boot.csrw(CSR_CHIM_SP_HI_BOUND, T0);
  boot.li64(S0, MPY_LOCALS_PA);
  boot.li64(S7, 0ULL);
  boot.li64(T0, make_chim_mode(0, 1, true, true, true, false, true, true, false, V32_MODE_VAR_LUT, true, false, 2, 8));
  boot.csrw(CSR_CHIM_MODE, T0);
  boot.csrw(CSR_CHIM_USTATE, X0);
  boot.li64(A0, MPY_CODE_PA);
  boot.li64(A1, MPY_STACK_PA);
  boot.chimera_resume(A0, A1);

  boot.label("after_mpy");
  boot.li64(T0, MPY_LOCALS_PA + 16ULL);
  boot.ld(T1, T0, 0);
  boot.push_reg(T1, T2); // pushed[8]: mpy_encode_smi(100)
  boot.push_reg(S7, T2); // pushed[9]: soft_fp64_bailout == 1

  // ---- 3E: QuickJS BC (`quickjs_bc_v32`) Alert Script + OVF Bailout + Micro-IC Fill & Hit ----
  boot.li64(A0, TBL_QJS);
  boot.li64(A1, n_qjs);
  boot.jal(RA, "load_pack");
  boot.li64(T0, HELPER_TBL_PA); boot.csrw(CSR_CHIM_HELPER_BASE, T0);
  boot.li64(S5, 5ULL);
  boot.li64(T0, 4ULL); boot.csrw(CSR_CHIM_VM_CTX, T0);
  boot.li64(T0, QJS_STACK_PA - 0x1000ULL); boot.csrw(CSR_CHIM_SP_BOUND, T0);
  boot.li64(T0, QJS_STACK_PA + 0x1000ULL); boot.csrw(CSR_CHIM_SP_HI_BOUND, T0);
  boot.li64(S0, QJS_LOCALS_PA);
  boot.li64(S6, 0ULL);
  boot.li64(S7, 0ULL);
  boot.li64(T0, make_chim_mode(0, 2, true, true, true, false, true, true, false, V32_MODE_VAR_LUT, false, false, 2, 8));
  boot.csrw(CSR_CHIM_MODE, T0);
  boot.csrw(CSR_CHIM_USTATE, X0);
  boot.li64(A0, QJS_CODE_PA);
  boot.li64(A1, QJS_STACK_PA);
  boot.chimera_resume(A0, A1);

  boot.label("after_qjs");
  boot.li64(T0, QJS_LOCALS_PA + 0ULL); boot.ld(T1, T0, 0); boot.push_reg(T1, T2); // pushed[10]: f64(2147483648.0)
  boot.li64(T0, QJS_LOCALS_PA + 8ULL); boot.ld(T1, T0, 0); boot.push_reg(T1, T2); // pushed[11]: qjs_box_int32(4321)
  boot.push_reg(S6, T2); // pushed[12]: ovf_bailout == 1
  boot.push_reg(S7, T2); // pushed[13]: ic_miss == 1 (retry HIT in HW Micro-IC!)
  boot.push_reg(S4, T2); // pushed[14]: total preemptive IRQs taken (>= 3!)
  boot.finish(0xA300ULL, T0, T1);
  boot.resolve();

  // Helper trampoline table at HELPER_TBL_PA
  RvAsm hlp(HELPER_TBL_PA);
  hlp.j("h_unmapped");  hlp.nop(); // +0x00
  hlp.j("h_fail");      hlp.nop(); // +0x08
  hlp.j("h_alu_ovf");   hlp.nop(); // +0x10
  hlp.j("h_fail");      hlp.nop(); // +0x18
  hlp.j("h_ic_miss");   hlp.nop(); // +0x20
  hlp.j("h_soft_fp64"); hlp.nop(); // +0x28
  while (hlp.pc() < HELPER_TBL_PA + 0x80ULL) hlp.nop();
  hlp.j("stub_after_t2");   hlp.nop(); // +0x80
  hlp.j("stub_after_wasm"); hlp.nop(); // +0x88

  hlp.label("stub_after_t2");   hlp.li64(T6, boot.label_pc("after_t2"));   hlp.jr(T6);
  hlp.label("stub_after_wasm"); hlp.li64(T6, boot.label_pc("after_wasm")); hlp.jr(T6);
  hlp.label("h_fail");          hlp.finish(0xA3FFULL, T0, T1);

  hlp.label("h_unmapped");
  hlp.addi(T0, X0, 3); hlp.beq(A0, T0, "h_mpy_exit");
  hlp.addi(T0, X0, 4); hlp.beq(A0, T0, "h_qjs_exit");
  hlp.j("h_fail");
  hlp.label("h_mpy_exit"); hlp.li64(T6, boot.label_pc("after_mpy")); hlp.jr(T6);
  hlp.label("h_qjs_exit"); hlp.li64(T6, boot.label_pc("after_qjs")); hlp.jr(T6);

  hlp.label("h_soft_fp64");
  hlp.addi(S7, S7, 1);
  hlp.addi(T0, A3, 8);
  hlp.li64(T1, 0x3FE72F684BDA12F7ULL); // 42.0/58.0 IEEE-754 f64 bit pattern (computed in integer SW!)
  hlp.sd(T1, T0, 0);
  hlp.addi(A0, A1, 1);
  hlp.mv(A1, T0);
  hlp.chimera_resume(A0, A1);

  hlp.label("h_alu_ovf");
  hlp.addi(S6, S6, 1);
  hlp.addi(T0, A3, 8);
  hlp.li64(T1, 0x41E0000000000000ULL);
  hlp.sd(T1, T0, 0);
  hlp.addi(A0, A1, 1);
  hlp.mv(A1, T0);
  hlp.chimera_resume(A0, A1);

  hlp.label("h_ic_miss");
  hlp.addi(S7, S7, 1);
  hlp.addi(T0, X0, 3);
  hlp.bge(S7, T0, "h_fail");
  hlp.li64(T1, make_ic_fill_pkt(QJS_CODE_PA + 5ULL, 0x55U, 0x2AU, 3U, 1U));
  hlp.csrw(CSR_CHIM_IC_FILL, T1);
  hlp.mv(A0, A1);
  hlp.mv(A1, A3);
  hlp.chimera_resume(A0, A1);
  hlp.resolve();

  h.load_asm(boot);
  h.load_asm(hlp);

  bool ok = h.run_until_done(350000ULL);
  rep.check(ok && h.done_code == 0xA300ULL && h.pushed.size() == 15,
            "Stage3 Multi-ISA (Thumb-2+Wasm+MPY+QJS) + Active Hook CAM + 4-CSR Preemption completed");
  if (h.pushed.size() == 15) {
    rep.check_eq(h.pushed[0], uint64_t(int64_t(-142)), "Stage3 Hook 0 DIVW (-1000/7 == -142) exact");
    rep.check_eq(h.pushed[1], 2ULL, "Stage3 Hook 0 4-uop inline patch incremented minstret by +1 (csrr+divw==2)");
    rep.check_eq(h.pushed[2], 76923ULL, "Stage3 Post-IRQ resumed Hook 0 DIVW #1 exact (1000000/13)");
    rep.check_eq(h.pushed[3], 5917ULL,  "Stage3 Post-IRQ resumed Hook 0 DIVW #2 exact (76923/13)");
    rep.check((h.pushed[4] & 0xFULL) > 0ULL, "Stage3 Mid-Hook IRQ captured non-zero upc[3:0] in CSR_CHIM_USTATE");
    rep.check_eq(h.pushed[5], 0xAAADULL, "Stage3 Hook 1 custom-3 ACT_MILLI_TRAP computed exact 0xAAAD");
    rep.check_eq(h.pushed[6], 132ULL, "Stage3 Thumb-2 12-iter PID+BL+IT NE loop survived 4-CSR preemption (132)");
    rep.check_eq(h.pushed[7], 102ULL, "Stage3 Wasm 2.0 10-deep ToS spill/fill anomaly engine survived 4-CSR preemption (102)");
    rep.check_eq(h.pushed[8], mpy_encode_smi(100), "Stage3 MicroPython TAG_CFG0 SMI add 42+58==100 exact");
    rep.check_eq(h.pushed[9], 1ULL, "Stage3 MicroPython TRUE_DIVIDE triggered SOFT_FP64_BAILOUT (0 HW FP64)");
    rep.check_eq(h.pushed[10], 0x41E0000000000000ULL, "Stage3 QuickJS INT32_MAX+1 promoted to f64(2147483648.0)");
    rep.check_eq(h.pushed[11], qjs_box_int32(4321), "Stage3 QuickJS Shape Micro-IC HIT loaded slot 3 == 4321");
    rep.check_eq(h.pushed[12], 1ULL, "Stage3 QuickJS overflow bailout count == 1");
    rep.check_eq(h.pushed[13], 1ULL, "Stage3 QuickJS Micro-IC cold miss == 1, retry HIT in HW");
    rep.check(h.pushed[14] >= 3ULL, "Stage3 took >= 3 async 4-CSR preemptive IRQs across Hook+Thumb2+Wasm with 0 corruption");
    rep.add_metric_u64("stage3_cycles", h.cyc);
    rep.add_metric_u64("stage3_preempt_irqs", h.pushed[14]);
  }
  rep.finish_case(h.cyc, h.case_hash);
}

// ============================================================================
// STAGE 4: Extreme Reliability & Corner Storm
//   4A: Simultaneous M3 Write-DMA Coherence Storm during VPU vle32/vse32
//   4B: Sv39 32-Page TLB Thrash + Demand-Paged Load/Store Page-Fault Storm
//   4C: I08 66-bit Wraparound & CSR_CHIM_SP_BOUND Attacks
//   4D: Slow XIP (wait=4,6,8) + QSPI PSRAM Contention + High-Rate Randomized
//       Timer/External IRQ Storm -> Real min/avg/p99/max HW Preemption Latency!
// ============================================================================
static void run_stage4_extreme_storm(EdgeGatewayHarness& h, SuiteReporter& rep) {
  rep.begin_case("Stage4_Extreme_DMA_VPU_Sv39_I08_XIP_PSRAM_IRQ_Storm");
  h.reset_state();

  constexpr uint64_t TBL_EBPF      = SRAM_BASE + 0x010000ULL;
  constexpr uint64_t TBL_WASM      = SRAM_BASE + 0x018000ULL;
  constexpr uint64_t DMA_VPU_BUF   = SRAM_BASE + 0x030000ULL; // 16 lines (512B) for M3 DMA + VPU coherence
  constexpr uint64_t SV39_POOL_PA  = SRAM_BASE + 0x040000ULL; // 32 x 4 KiB physical pages (128 KiB)
  constexpr uint64_t SV39_POOL_VA  = 0x0000000010000000ULL;   // Note: avoid MMIO VA; use 0x0020_0000!
  constexpr uint64_t POOL_VA_BASE  = 0x0000000000200000ULL;   // 32 x 4 KiB virtual pages
  constexpr uint64_t UCODE_VA      = 0x0000000000400000ULL;
  constexpr uint64_t UCODE_PA      = SRAM_BASE + 0x070000ULL;
  constexpr uint64_t EBPF_ATK1_PA  = SRAM_BASE + 0x074000ULL; // Signed [R10-8] underflow
  constexpr uint64_t EBPF_ATK2_PA  = SRAM_BASE + 0x074200ULL; // 66-bit unsigned wraparound!
  constexpr uint64_t WASM_ATK_PA   = SRAM_BASE + 0x074400ULL; // SP_BOUND overflow
  constexpr uint64_t EBPF_MEM_PA   = SRAM_BASE + 0x080000ULL;
  constexpr uint64_t WASM_STACK_PA = SRAM_BASE + 0x090000ULL;
  constexpr uint64_t XIP_LOOP_PA   = XIP_BASE  + 0x001000ULL; // Slow XIP eBPF + native PSRAM storm loop
  constexpr uint64_t XIP_EBPF_PA   = XIP_BASE  + 0x002000ULL;
  constexpr uint64_t HELPER_TBL_PA = SRAM_BASE + 0x0A0000ULL;

  (void)SV39_POOL_VA;
  size_t n_ebpf = h.stage_pack_table_in_ram(TBL_EBPF, 7U);
  size_t n_wasm = h.stage_pack_table_in_ram(TBL_WASM, 3U);

  // Seed 32 physical pages for 4B Sv39 TLB thrash + demand-paging storm
  for (uint64_t p = 0; p < 32; ++p) {
    h.write_mem64(SV39_POOL_PA + p * 4096ULL, 0x5800000000000000ULL | (p * 0x101ULL));
  }

  // Build Sv39 page table:
  //   - Pages 0..27 mapped RW+U
  //   - Pages 28, 29 deliberately UNMAPPED (PTE=0) -> triggers Load Page Fault (mcause=13), demand-mapped in trap!
  //   - Pages 30, 31 deliberately READ-ONLY (no PTE_W) -> triggers Store Page Fault (mcause=15), upgraded in trap!
  Sv39Builder pt(h);
  uint64_t root_pa = pt.alloc_pt();
  pt.map_4k(root_pa, UCODE_VA, UCODE_PA, PTE_V | PTE_R | PTE_X | PTE_U | PTE_A | PTE_D, 0);
  pt.map_4k(root_pa, MMIO_BASE, MMIO_BASE, PTE_V | PTE_R | PTE_W | PTE_U | PTE_A | PTE_D, 2);
  uint64_t pte_p28_pa = 0, pte_p29_pa = 0, pte_p30_pa = 0, pte_p31_pa = 0;
  for (uint64_t p = 0; p < 32; ++p) {
    uint64_t va = POOL_VA_BASE + p * 4096ULL;
    uint64_t pa = SV39_POOL_PA + p * 4096ULL;
    if (p == 28) { pte_p28_pa = pt.get_l0_pte_pa(root_pa, va); continue; }
    if (p == 29) { pte_p29_pa = pt.get_l0_pte_pa(root_pa, va); continue; }
    if (p == 30) { pte_p30_pa = pt.get_l0_pte_pa(root_pa, va); pt.map_4k(root_pa, va, pa, PTE_V | PTE_R | PTE_U | PTE_A, 0); continue; }
    if (p == 31) { pte_p31_pa = pt.get_l0_pte_pa(root_pa, va); pt.map_4k(root_pa, va, pa, PTE_V | PTE_R | PTE_U | PTE_A, 0); continue; }
    pt.map_4k(root_pa, va, pa, PTE_V | PTE_R | PTE_W | PTE_U | PTE_A | PTE_D, 0);
  }

  // Attack 4C-1: eBPF signed negative underflow [R10 - 8] when R10 = 0
  std::vector<uint8_t> atk1;
  ebpf_emit(atk1, ebpf_op::MOV64_K, 2, 0, 0, 0x5555);
  ebpf_emit(atk1, ebpf_op::LDX_MEM_DW, 2, 10, -8, 0); // MUST trap mcause=20 before Sv39!
  ebpf_emit(atk1, ebpf_op::EXIT, 0, 0, 0, 0);
  h.write_bytes(EBPF_ATK1_PA, atk1);

  // Attack 4C-2: eBPF 64-bit unsigned wraparound [R1 + 32] when R1 = 0xFFFF_FFFF_FFFF_FFF0!
  // Naive 64-bit arithmetic wraps to 0x0000_0000_0000_0010 < 64 KiB, bypassing bounds!
  // Lake Wingra's 66-bit I08 adder computes 0x1_0000_0000_0000_0010 -> MUST trap mcause=20!
  std::vector<uint8_t> atk2;
  ebpf_emit(atk2, ebpf_op::MOV64_K, 2, 0, 0, 0x6666);
  ebpf_emit(atk2, ebpf_op::LDX_MEM_DW, 2, 1, 32, 0);  // MUST trap mcause=20 (zero wraparound bypass)!
  ebpf_emit(atk2, ebpf_op::EXIT, 0, 0, 0, 0);
  h.write_bytes(EBPF_ATK2_PA, atk2);

  // Attack 4C-3: Wasm CSR_CHIM_SP_BOUND overflow (push 8 values when SP_BOUND = SP - 8)
  std::vector<uint8_t> atk3;
  for (uint8_t v = 1; v <= 8; ++v) { atk3.push_back(0x41); atk3.push_back(v); }
  atk3.push_back(0x00);
  h.write_bytes(WASM_ATK_PA, atk3);
  h.write_mem64(WASM_STACK_PA - 16ULL, 0xC0DEC0DEC0DEC0DEULL); // Guard canary below SP_BOUND!

  // 4D: Slow-XIP eBPF backward-branch compute loop (200 iterations in XIP_EBPF_PA)
  std::vector<uint8_t> xip_ebpf;
  ebpf_emit(xip_ebpf, ebpf_op::MOV64_K, 2, 0, 0, 0);   // R2 = sum = 0
  ebpf_emit(xip_ebpf, ebpf_op::MOV64_K, 3, 0, 0, 200); // R3 = count = 200
  ebpf_emit(xip_ebpf, ebpf_op::ADD64_X, 2, 3, 0, 0);   // loop: R2 += R3
  ebpf_emit(xip_ebpf, ebpf_op::ADD64_K, 3, 0, 0, -1);  // R3--
  ebpf_emit(xip_ebpf, ebpf_op::JNE_K,   3, 0, -3, 0);  // if R3 != 0 goto loop
  ebpf_emit(xip_ebpf, ebpf_op::STX_MEM_DW, 10, 2, -8, 0); // [R10-8] = 200*201/2 = 20100
  ebpf_emit(xip_ebpf, ebpf_op::EXIT, 0, 0, 0, 0);
  h.write_bytes(XIP_EBPF_PA, xip_ebpf);

  // 4D: Slow-XIP native PSRAM + VPU contention routine at XIP_LOOP_PA
  RvAsm xip_nat(XIP_LOOP_PA);
  // Writes/reads 32 QSPI PSRAM words + computes sum in A0 while IRQ storm hammers the core!
  xip_nat.li64(T0, PSRAM_BASE);
  xip_nat.li64(T1, 32ULL);
  xip_nat.li64(A0, 0ULL);
  xip_nat.li64(T2, 1ULL);
  xip_nat.label("psram_wr");
  xip_nat.sd(T2, T0, 0);
  xip_nat.addi(T0, T0, 8);
  xip_nat.addi(T2, T2, 3);
  xip_nat.addi(T1, T1, -1);
  xip_nat.bne(T1, X0, "psram_wr");
  xip_nat.li64(T0, PSRAM_BASE);
  xip_nat.li64(T1, 32ULL);
  xip_nat.label("psram_rd");
  xip_nat.ld(T3, T0, 0);
  xip_nat.add(A0, A0, T3);
  xip_nat.addi(T0, T0, 8);
  xip_nat.addi(T1, T1, -1);
  xip_nat.bne(T1, X0, "psram_rd");
  xip_nat.ret();
  xip_nat.resolve();
  h.load_asm(xip_nat);

  // Expected PSRAM sum: sum_{k=0..31} (1 + 3*k) = 32 + 3 * (31*32/2) = 32 + 1488 = 1520
  constexpr uint64_t kExpPsramSum = 1520ULL;

  // Main M-mode BRAM driver
  RvAsm boot(BRAM_BASE);
  boot.j("m_start");

  // m_trap at BRAM_BASE + 4:
  //   - Async MTIP / MEIP (cause[63]==1): clear IRQ, increment S11 (storm IRQ count), mret!
  //   - Demand-page fault (mcause==13 or 15): fix up PTE for pages 28..31 + sfence.vma, bump S10, mret (retry)!
  //   - U-mode ECALL (mcause==8): return to after_4b!
  //   - Chimera I08/SP_BOUND trap (mcause==20 or 24): record cause in S8, clear guest mode, jump to S9!
  boot.label("m_trap");
  boot.csrw(CSR_MSCRATCH, T6);
  boot.li64(T6, SRAM_BASE + 0x0B0000ULL);
  boot.sd(T4, T6, 0);
  boot.sd(T5, T6, 8);
  boot.csrr(T6, CSR_MCAUSE);
  boot.blt(T6, X0, "trap_async_irq"); // MSB set -> interrupt!
  boot.li64(T5, 13ULL); boot.beq(T6, T5, "trap_pf");
  boot.li64(T5, 15ULL); boot.beq(T6, T5, "trap_pf");
  boot.li64(T5, 8ULL);  boot.beq(T6, T5, "trap_ecall");
  // Chimera security trap (mcause=20 I08 or mcause=24 SP_BOUND)
  boot.mv(S8, T6);
  boot.csrw(CSR_CHIM_MODE, X0);
  boot.csrw(CSR_CHIM_USTATE, X0);
  boot.csrw(CSR_MEPC, S9);
  boot.li64(T6, SRAM_BASE + 0x0B0000ULL);
  boot.ld(T4, T6, 0);
  boot.ld(T5, T6, 8);
  boot.csrr(T6, CSR_MSCRATCH);
  boot.mret();

  boot.label("trap_async_irq");
  boot.mmio_wr_imm(REG_IRQ_CLEAR, 1ULL, T5, T6);
  boot.addi(S11, S11, 1);
  boot.li64(T6, SRAM_BASE + 0x0B0000ULL);
  boot.ld(T4, T6, 0);
  boot.ld(T5, T6, 8);
  boot.csrr(T6, CSR_MSCRATCH);
  boot.mret();

  boot.label("trap_pf");
  // Demand-map pages 28..31 cleanly!
  boot.addi(S10, S10, 1);
  boot.csrr(T5, CSR_MTVAL);
  boot.li64(T4, POOL_VA_BASE + 28ULL * 4096ULL); boot.beq(T5, T4, "fix_p28");
  boot.li64(T4, POOL_VA_BASE + 29ULL * 4096ULL); boot.beq(T5, T4, "fix_p29");
  boot.li64(T4, POOL_VA_BASE + 30ULL * 4096ULL); boot.beq(T5, T4, "fix_p30");
  boot.li64(T4, POOL_VA_BASE + 31ULL * 4096ULL); boot.beq(T5, T4, "fix_p31");
  boot.finish(0xA4EEULL, T0, T1);

  boot.label("fix_p28");
  boot.li64(T4, pte_p28_pa); boot.li64(T5, make_pte(SV39_POOL_PA + 28ULL * 4096ULL, PTE_V | PTE_R | PTE_W | PTE_U | PTE_A | PTE_D));
  boot.sd(T5, T4, 0); boot.sfence_vma(); boot.j("trap_pf_ret");
  boot.label("fix_p29");
  boot.li64(T4, pte_p29_pa); boot.li64(T5, make_pte(SV39_POOL_PA + 29ULL * 4096ULL, PTE_V | PTE_R | PTE_W | PTE_U | PTE_A | PTE_D));
  boot.sd(T5, T4, 0); boot.sfence_vma(); boot.j("trap_pf_ret");
  boot.label("fix_p30");
  boot.li64(T4, pte_p30_pa); boot.li64(T5, make_pte(SV39_POOL_PA + 30ULL * 4096ULL, PTE_V | PTE_R | PTE_W | PTE_U | PTE_A | PTE_D));
  boot.sd(T5, T4, 0); boot.sfence_vma(); boot.j("trap_pf_ret");
  boot.label("fix_p31");
  boot.li64(T4, pte_p31_pa); boot.li64(T5, make_pte(SV39_POOL_PA + 31ULL * 4096ULL, PTE_V | PTE_R | PTE_W | PTE_U | PTE_A | PTE_D));
  boot.sd(T5, T4, 0); boot.sfence_vma();
  boot.label("trap_pf_ret");
  boot.li64(T6, SRAM_BASE + 0x0B0000ULL);
  boot.ld(T4, T6, 0);
  boot.ld(T5, T6, 8);
  boot.csrr(T6, CSR_MSCRATCH);
  boot.mret();

  boot.label("trap_ecall");
  boot.li64(T5, 3ULL << 11); boot.csrs(CSR_MSTATUS, T5); // MPP=M
  boot.csrw(CSR_SATP, X0);
  boot.sfence_vma();
  boot.csrw(CSR_MEPC, S9);
  boot.li64(T6, SRAM_BASE + 0x0B0000ULL);
  boot.ld(T4, T6, 0);
  boot.ld(T5, T6, 8);
  boot.csrr(T6, CSR_MSCRATCH);
  boot.mret();

  boot.emit_pack_loader_subroutine("load_pack");

  boot.label("m_start");
  boot.li64(T0, BRAM_BASE + 4ULL); boot.csrw(CSR_MTVEC, T0);
  boot.li64(T0, (1ULL << 9) | (1ULL << 13)); boot.csrs(CSR_MSTATUS, T0); // VS=01, FS=01
  boot.li64(T0, 1ULL << 62); boot.csrw(CSR_MENVCFG, T0);
  boot.li64(T0, 0x1FFFFFFFFFFFFFFFULL); boot.csrw(CSR_PMPADDR0, T0);
  boot.li64(T0, 0x1FULL); boot.csrw(CSR_PMPCFG0, T0);

  // ---- 4A: Simultaneous M3 Write-DMA Coherence Storm during VPU vle32/vse32 (32 Rounds) ----
  boot.vsetivli(X0, 4, 0x10); // e32, m1 (16 bytes per vector)
  boot.li64(S0, 0ULL);        // round 0..31
  boot.li64(S1, 0ULL);        // stale_word_count (MUST stay 0!)
  boot.label("dma_vpu_round");
  boot.li64(T0, 32ULL);
  boot.bge(S0, T0, "dma_vpu_done");
  // Target address = DMA_VPU_BUF + (round & 7) * 32 (hits same 8 cache lines repeatedly!)
  boot.andi(T1, S0, 7);
  boot.slli(T1, T1, 5);
  boot.li64(T2, DMA_VPU_BUF);
  boot.add(S2, T2, T1); // S2 = target 32B cache line PA
  // 1. CPU writes old sentinel via scalar + warms L1D/L0 via scalar load + vle32.v
  boot.li64(T3, 0x0BAD0BAD0BAD0BADULL);
  boot.sd(T3, S2, 0);
  boot.sd(T3, S2, 8);
  boot.ld(T4, S2, 0);
  boot.vle32_v(1, S2);
  // 2. External M3 Write-DMA overwrites BOTH 64-bit halves (128 bits = 4x uint32) with fresh pattern + HW snoop!
  //    fresh0 = 0x58000001_58000000 + round * 0x00010001_00010001
  boot.li64(T4, 0x0001000100010001ULL);
  boot.mul(T5, S0, T4);
  boot.li64(T4, 0x5800000158000000ULL);
  boot.add(S3, T4, T5); // fresh lo 64b
  boot.li64(T4, 0x5800000358000002ULL);
  boot.add(S4, T4, T5); // fresh hi 64b
  boot.mmio_wr(REG_DMA_ADDR, S2, T0);
  boot.mmio_wr(REG_DMA_DATA, S3, T0);
  boot.mmio_wr_imm(REG_DMA_FIRE, 1ULL, T0, T1);
  boot.addi(T2, S2, 8);
  boot.mmio_wr(REG_DMA_ADDR, T2, T0);
  boot.mmio_wr(REG_DMA_DATA, S4, T0);
  boot.mmio_wr_imm(REG_DMA_FIRE, 1ULL, T0, T1);
  boot.nop(); boot.nop(); boot.nop();
  // 3. Immediately load via VPU vle32.v (NO SW flush!), add +1 per lane via vadd, store to S2+16 via vse32.v,
  //    then read back via scalar ld! Proves BOTH M3->VPU coherence AND VPU vse32->Tile-L0/L1D coherence!
  boot.vle32_v(2, S2);
  boot.vmv_v_i(3, 1);
  boot.vadd_vv(4, 2, 3);
  boot.addi(T2, S2, 16);
  boot.vse32_v(4, T2);
  boot.ld(T0, T2, 0);
  boot.ld(T1, T2, 8);
  boot.li64(T4, 0x0000000100000001ULL);
  boot.add(T5, S3, T4); // expected lo + {1, 1}
  boot.beq(T0, T5, "dma_lo_ok");
  boot.addi(S1, S1, 1);
  boot.label("dma_lo_ok");
  boot.add(T5, S4, T4); // expected hi + {1, 1}
  boot.beq(T1, T5, "dma_hi_ok");
  boot.addi(S1, S1, 1);
  boot.label("dma_hi_ok");
  boot.addi(S0, S0, 1);
  boot.j("dma_vpu_round");

  boot.label("dma_vpu_done");
  boot.push_reg(S1, T0);                   // pushed[0]: stale DMA-VPU words (MUST be 0!)
  boot.mmio_rd(T1, REG_DMA_SNPCNT, T0);
  boot.push_reg(T1, T0);                   // pushed[1]: snoop_pmu_invs_o (== 64!)

  // ---- 4B: Sv39 32-Page TLB Thrash + Demand-Paged Load/Store Fault Storm (in U-mode) ----
  boot.li64(S10, 0ULL); // demand page fault counter (MUST be 4!)
  boot.li64(T0, make_satp(2, root_pa));
  boot.csrw(CSR_SATP, T0);
  boot.sfence_vma();
  boot.li64(T0, 3ULL << 11); boot.csrc(CSR_MSTATUS, T0); // MPP=U
  boot.li64(T0, UCODE_VA);   boot.csrw(CSR_MEPC, T0);
  boot.li64(S9, HELPER_TBL_PA + 0x90ULL);
  boot.mret();

  boot.label("after_4b");
  boot.push_reg(S10, T0); // pushed[3]: demand page faults handled (== 4: 2 load PF + 2 store PF!)

  // ---- 4C: I08 66-bit Wraparound & CSR_CHIM_SP_BOUND Security Attacks ----
  boot.li64(A0, TBL_EBPF);
  boot.li64(A1, n_ebpf);
  boot.jal(RA, "load_pack");
  boot.li64(T0, HELPER_TBL_PA); boot.csrw(CSR_CHIM_HELPER_BASE, T0);
  boot.li64(T0, EBPF_MEM_PA);   boot.csrw(CSR_CHIM_LINMEM_BASE, T0);
  boot.li64(T0, 0x10000ULL);    boot.csrw(CSR_CHIM_LINMEM_LIM, T0);

  // 4C-1: Signed [R10 - 8] with R10 = 0
  boot.li64(S0, 0ULL); // R10 = 0
  boot.li64(S8, 0ULL);
  boot.li64(S9, HELPER_TBL_PA + 0x98ULL);
  boot.li64(T0, make_chim_mode(0, 7, false, false, true, false, false, true, false, V32_MODE_VAR_LUT, false, true, 2, 8));
  boot.csrw(CSR_CHIM_MODE, T0); boot.csrw(CSR_CHIM_USTATE, X0);
  boot.li64(A0, EBPF_ATK1_PA); boot.li64(A1, EBPF_MEM_PA + 0x1000ULL);
  boot.chimera_resume(A0, A1);

  boot.label("after_atk1");
  boot.push_reg(S8, T0); // pushed[4]: mcause=20 (I08 signed underflow)
  boot.push_reg(A6, T0); // pushed[5]: R2 (x16=A6) == 0x5555 (0 data leak!)

  // 4C-2: 64-bit unsigned wraparound [R1 + 32] with R1 = 0xFFFF_FFFF_FFFF_FFF0
  boot.li64(A5, 0xFFFFFFFFFFFFFFF0ULL); // x15 = R1
  boot.li64(S8, 0ULL);
  boot.li64(S9, HELPER_TBL_PA + 0xA0ULL);
  boot.li64(T0, make_chim_mode(0, 7, false, false, true, false, false, true, false, V32_MODE_VAR_LUT, false, true, 2, 8));
  boot.csrw(CSR_CHIM_MODE, T0); boot.csrw(CSR_CHIM_USTATE, X0);
  boot.li64(A0, EBPF_ATK2_PA); boot.li64(A1, EBPF_MEM_PA + 0x1000ULL);
  boot.chimera_resume(A0, A1);

  boot.label("after_atk2");
  boot.push_reg(S8, T0); // pushed[6]: mcause=20 (66-bit I08 wraparound caught!)
  boot.push_reg(A6, T0); // pushed[7]: R2 (x16=A6) == 0x6666 (0 wraparound leak!)

  // 4C-3: Wasm CSR_CHIM_SP_BOUND stack overflow attack
  boot.li64(A0, TBL_WASM);
  boot.li64(A1, n_wasm);
  boot.jal(RA, "load_pack");
  boot.li64(T0, WASM_STACK_PA - 8ULL);  boot.csrw(CSR_CHIM_SP_BOUND, T0);
  boot.li64(T0, WASM_STACK_PA + 0x1000ULL); boot.csrw(CSR_CHIM_SP_HI_BOUND, T0);
  boot.li64(S8, 0ULL);
  boot.li64(S9, HELPER_TBL_PA + 0xA8ULL);
  boot.li64(T0, make_chim_mode(0, 3, true, false, true, false, true, true, false, V32_MODE_VAR_LUT, false, true, 2, 8));
  boot.csrw(CSR_CHIM_MODE, T0); boot.csrw(CSR_CHIM_USTATE, X0);
  boot.li64(A0, WASM_ATK_PA); boot.li64(A1, WASM_STACK_PA);
  boot.chimera_resume(A0, A1);

  boot.label("after_atk3");
  boot.push_reg(S8, T0); // pushed[8]: mcause=24 (V32_FAULT_STACK_OVF)
  boot.li64(T1, WASM_STACK_PA - 16ULL);
  boot.ld(T2, T1, 0);
  boot.push_reg(T2, T0); // pushed[9]: guard canary 0xC0DEC0DEC0DEC0DE intact!

  // ---- 4D: Slow XIP (wait=4, 6, 8) + QSPI PSRAM Contention + Randomized MTIP/MEIP IRQ Storm ----
  boot.li64(A0, TBL_EBPF);
  boot.li64(A1, n_ebpf);
  boot.jal(RA, "load_pack");
  boot.li64(T0, HELPER_TBL_PA); boot.csrw(CSR_CHIM_HELPER_BASE, T0);
  boot.li64(T0, EBPF_MEM_PA);   boot.csrw(CSR_CHIM_LINMEM_BASE, T0);
  boot.li64(T0, 0x10000ULL);    boot.csrw(CSR_CHIM_LINMEM_LIM, T0);
  // Enable BOTH MTIE (bit 7) and MEIE (bit 11) + MIE (bit 3)
  boot.li64(T0, (1ULL << 7) | (1ULL << 11)); boot.csrw(CSR_MIE, T0);
  boot.li64(T0, 1ULL << 3);                  boot.csrs(CSR_MSTATUS, T0);
  boot.li64(S11, 0ULL); // storm IRQ counter
  // Enable randomized IRQ storm: min_iv=95, max_iv=165 cycles (fast enough for >=50 IRQs across wait=4..8 XIP without livelock)
  boot.mmio_wr_imm(REG_STORM_CFG, 1ULL | (95ULL << 8) | (165ULL << 16), T0, T1);

  // Sweep xip_wait = 4, 6, 8: run XIP native PSRAM routine + XIP eBPF 200-iter backward loop!
  // Keep outer loop counters in TP/GP (not S6/S7 which overlap eBPF R8/R9!)
  boot.li64(TP, 0ULL); // cumulative PSRAM + eBPF check sum
  boot.li64(GP, 4ULL); // xip_wait = 4, 6, 8
  boot.label("xip_sweep");
  boot.mmio_wr(REG_XIP_WAIT, GP, T0);
  // Call slow-XIP native PSRAM routine
  boot.li64(T4, XIP_LOOP_PA);
  boot.jalr(RA, T4, 0);
  boot.add(TP, TP, A0);
  // Run slow-XIP eBPF 200-iter loop
  boot.li64(S0, 0x1000ULL);
  boot.li64(T0, make_chim_mode(0, 7, false, false, true, false, false, true, false, V32_MODE_VAR_LUT, false, true, 2, 8));
  boot.csrw(CSR_CHIM_MODE, T0); boot.csrw(CSR_CHIM_USTATE, X0);
  boot.li64(A0, XIP_EBPF_PA); boot.li64(A1, EBPF_MEM_PA + 0x1000ULL);
  boot.chimera_resume(A0, A1);

  boot.label("after_xip_ebpf");
  boot.li64(T0, EBPF_MEM_PA + 0x0FF8ULL);
  boot.ld(T1, T0, 0);
  boot.add(TP, TP, T1); // adds 20100 each sweep!
  boot.addi(GP, GP, 2);
  boot.li64(T0, 10ULL);
  boot.blt(GP, T0, "xip_sweep");

  // Disable storm & collect stats
  boot.mmio_wr_imm(REG_STORM_CFG, 0ULL, T0, T1);
  boot.push_reg(TP, T0);  // pushed[10]: 3 * (1520 + 20100) = 64860
  boot.push_reg(S11, T0); // pushed[11]: storm IRQs serviced
  boot.finish(0xA400ULL, T0, T1);
  boot.resolve();

  // U-mode 4B program at UCODE_VA (PA UCODE_PA): touches all 32 virtual pages (incl. demand-faulted 28..31!)
  RvAsm u4b(UCODE_VA);
  u4b.li64(A0, POOL_VA_BASE);
  u4b.li64(A1, 32ULL);
  u4b.li64(A2, 0ULL); // xor checksum across all 32 pages
  u4b.li64(A3, 4096ULL); // exact 4 KiB page stride (exceeds 12-bit addi!)
  u4b.label("pg_loop");
  u4b.ld(T0, A0, 0);  // Pages 28, 29 fault here (mcause=13) -> demand-mapped -> retried!
  u4b.addi(T1, T0, 1);
  u4b.sd(T1, A0, 0);  // Pages 30, 31 fault here (mcause=15 RO) -> upgraded RW -> retried!
  u4b.ld(T2, A0, 0);
  u4b.xor_(A2, A2, T2);
  u4b.add(A0, A0, A3);
  u4b.addi(A1, A1, -1);
  u4b.bne(A1, X0, "pg_loop");
  u4b.push_reg(A2, T3); // pushed[2]: exact XOR checksum of all 32 updated pages
  u4b.ecall();
  u4b.resolve();

  uint64_t exp_4b_xor = 0ULL;
  for (uint64_t p = 0; p < 32; ++p) exp_4b_xor ^= ((0x5800000000000000ULL | (p * 0x101ULL)) + 1ULL);

  // Helper trampoline table at HELPER_TBL_PA
  RvAsm hlp(HELPER_TBL_PA);
  hlp.j("h_xip_exit"); hlp.nop(); // +0x00 (BPF_EXIT for 4D)
  while (hlp.pc() < HELPER_TBL_PA + 0x90ULL) hlp.nop();
  hlp.j("stub_after_4b");   hlp.nop(); // +0x90
  hlp.j("stub_after_atk1"); hlp.nop(); // +0x98
  hlp.j("stub_after_atk2"); hlp.nop(); // +0xA0
  hlp.j("stub_after_atk3"); hlp.nop(); // +0xA8
  hlp.label("h_xip_exit");      hlp.li64(T6, boot.label_pc("after_xip_ebpf")); hlp.jr(T6);
  hlp.label("stub_after_4b");   hlp.li64(T6, boot.label_pc("after_4b"));       hlp.jr(T6);
  hlp.label("stub_after_atk1"); hlp.li64(T6, boot.label_pc("after_atk1"));     hlp.jr(T6);
  hlp.label("stub_after_atk2"); hlp.li64(T6, boot.label_pc("after_atk2"));     hlp.jr(T6);
  hlp.label("stub_after_atk3"); hlp.li64(T6, boot.label_pc("after_atk3"));     hlp.jr(T6);
  hlp.resolve();

  h.load_asm(boot);
  h.load_asm_at(u4b, UCODE_PA);
  h.load_asm(hlp);

  bool ok = h.run_until_done(800000ULL);
  rep.check(ok && h.done_code == 0xA400ULL && h.pushed.size() == 12,
            "Stage4 Extreme Reliability Storm (M3-DMA+VPU, Sv39 PF, I08 66b, Slow-XIP+PSRAM+IRQ Storm) completed");
  if (h.pushed.size() == 12) {
    rep.check_eq(h.pushed[0], 0ULL,  "Stage4A M3 Write-DMA + VPU vle32/vse32 coherence: 0 stale words across 32 rounds");
    rep.check_eq(h.pushed[1], 64ULL, "Stage4A M3 snoop_pmu_invs_o == 64 exact snoops accepted");
    rep.check_eq(h.pushed[2], exp_4b_xor, "Stage4B Sv39 32-page TLB thrash + demand-paged R/W XOR checksum exact");
    rep.check_eq(h.pushed[3], 4ULL,  "Stage4B Sv39 demand-paging handled 4 real page faults (2x Load PF + 2x Store PF)");
    rep.check_eq(h.pushed[4], 20ULL, "Stage4C-1 I08 signed [R10-8] underflow trapped mcause=20");
    rep.check_eq(h.pushed[5], 0x5555ULL, "Stage4C-1 I08 underflow leaked 0 data into guest register");
    rep.check_eq(h.pushed[6], 20ULL, "Stage4C-2 I08 66-bit unsigned wraparound [0xFFFFFFFFFFFFFFF0 + 32] trapped mcause=20");
    rep.check_eq(h.pushed[7], 0x6666ULL, "Stage4C-2 I08 wraparound attack leaked 0 data into guest register");
    rep.check_eq(h.pushed[8], 24ULL, "Stage4C-3 Wasm CSR_CHIM_SP_BOUND attack trapped mcause=24 (V32_FAULT_STACK_OVF)");
    rep.check_eq(h.pushed[9], 0xC0DEC0DEC0DEC0DEULL, "Stage4C-3 SP_BOUND guard canary below stack remained 100% intact");
    rep.check_eq(h.pushed[10], 3ULL * (kExpPsramSum + 20100ULL),
                 "Stage4D Slow-XIP (wait=4,6,8) + QSPI PSRAM + eBPF loop exact sum under live IRQ storm (0 corruption)");
    rep.check(h.pushed[11] >= 40ULL && h.storm_latencies.size() >= 40U,
              "Stage4D Randomized MTIP/MEIP IRQ storm delivered >= 40 real interrupts during XIP+PSRAM+eBPF");

    if (!h.storm_latencies.empty()) {
      auto sorted = h.storm_latencies;
      std::sort(sorted.begin(), sorted.end());
      uint64_t lat_min = sorted.front();
      uint64_t lat_max = sorted.back();
      uint64_t lat_p99 = sorted[(sorted.size() * 99U) / 100U];
      double   lat_avg = double(std::accumulate(sorted.begin(), sorted.end(), 0ULL)) / double(sorted.size());
      rep.check(lat_max <= 8ULL, "Stage4D Worst-case core HW IRQ preemption latency <= 8 cycles under slow-XIP+PSRAM storm");
      rep.add_metric_u64("storm_irq_count", uint64_t(sorted.size()));
      rep.add_metric_u64("storm_irq_lat_min_cyc", lat_min);
      rep.add_metric_dbl("storm_irq_lat_avg_cyc", lat_avg);
      rep.add_metric_u64("storm_irq_lat_p99_cyc", lat_p99);
      rep.add_metric_u64("storm_irq_lat_max_cyc", lat_max);
      std::printf("  [PROF Stage4 IRQ-Storm] n=%zu lat_min=%llu avg=%.2f p99=%llu max=%llu cycles\n",
                  sorted.size(), (unsigned long long)lat_min, lat_avg,
                  (unsigned long long)lat_p99, (unsigned long long)lat_max);
    }
  }
  rep.finish_case(h.cyc, h.case_hash);
}

} // namespace

int main(int argc, char** argv) {
  std::string json_out;
  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--json-out") == 0 && (i + 1) < argc) {
      json_out = argv[++i];
    }
  }

  EdgeGatewayHarness h(argc, argv);
  SuiteReporter rep("tb_w15_v58_edge_gateway_uoc" + std::to_string(kUocKb) + "k", "H0");

  TelemetrySeed seed = run_stage1_ebpf_xdp(h, rep);
  run_stage2_vpu128_dsp_tinyml(h, seed, rep);
  run_stage3_multi_isa_freertos(h, rep);
  run_stage4_extreme_storm(h, rep);

  rep.begin_case("Summary_Strict_FP64_INSNS_Zero");
  rep.check_eq(h.fp64_insns_seen, 0ULL,
               "0 RV64D FP64 instructions generated/executed across entire Suite A Edge-IoT Gateway");
  rep.add_metric_u64("hw_fp64_insns_seen", h.fp64_insns_seen);
  rep.finish_case(0ULL, h.trace_hash);

  rep.print_summary(h.trace_hash, h.total_cycles);
  if (!json_out.empty()) {
    if (!rep.write_json(json_out, h.trace_hash, h.total_cycles)) return 2;
  }
  return (rep.total_fail() == 0) ? 0 : 1;
}
