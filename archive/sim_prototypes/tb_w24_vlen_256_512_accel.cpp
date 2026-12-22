// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w24_vlen_256_512_accel.cpp
// Track R7 End-to-End Multi-VLEN (128 / 256 / 512) & Accelerated Vector Unit
// Conformance + Throughput Suite on live `w4_chimera_mpu_top` (`mosaic_core`
// + `mosaic_vec_cfg` + `mosaic_vrf` + `mosaic_vec_exec_pool` [COMPACT=0 & 1]
// + `mosaic_vec_lsu` + `mosaic_vec_desc/restart/chain`).
//
// Compile-time configuration:
//   -DVLEN_BITS=128|256|512     (must match MOSAIC_VEC_VLEN in mosaic_cfg_pkg)
//   -DCOMPACT_MODE=0|1          (must match -GVEC_COMPACT_PIPE128)
//   -DVPU_LANES_CFG=1|2         (informational label matching MOSAIC_VEC_LANES)
//
// Test phases:
//   T1: vlenb == VLEN/8, full-range vsetvli VLMAX across SEW x LMUL up to VLEN
//   T2: Full-width e8/m8 (vl=128/256/512) vadd.vv & vmul.vv (upper-half /
//       upper-3/4 elements 128..511) + e64/m4 full-64b vmul/vmulh/vmulhu/vmulhsu
//       (verifying 4-quadrant Radix-4 Booth CSA ALU & multi-beat VPU pipe)
//   T3: vlm.v / vsm.v exact 16B / 32B / 64B & partial evl=ceil(vl/8) writes
//       with 0xA5 trailing sentinel guards (incl. vl=129 and vl=257)
//   T4: Whole-register vl8re8.v / vs8r.v (128B / 256B / 512B) under vl=0
//       with 0xA5 trailing sentinels
//   T5: vdivu.vv / vdiv.vv / vremu.vv / vrem.vv (e32/m4, vl=16/32/64) incl.
//       div-by-0 and INT32_MIN/-1 edge cases
//   T6: viota.m (e16/m8, prefix sums >128/>256) & vid.v (e16/m8 + e8/m8 +
//       vstart>128 resume & clear-on-commit)
//   T7: vrgather.vv (e16/m8, indices across upper elements + OOB->0),
//       widening vwmul/vwmulu/vwmulsu (e32/m2 -> e64/m4), FP vfadd/vfmacc
//   T8: mcycle throughput measurement (LMUL=1 & LMUL=4 vadd.vv / vmul.vv)
// ============================================================================

#include <verilated.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <string>
#include <vector>

#include "Vw4_chimera_mpu_top.h"

#ifndef VLEN_BITS
#define VLEN_BITS 128
#endif

#ifndef COMPACT_MODE
#define COMPACT_MODE 0
#endif

#ifndef VPU_LANES_CFG
#define VPU_LANES_CFG 2
#endif

double sc_time_stamp() { return 0.0; }

namespace {

constexpr uint32_t kVlen  = static_cast<uint32_t>(VLEN_BITS);
constexpr uint32_t kVlenb = kVlen / 8u;

// Memory map (within 2 MiB RAM starting at 0x8000_0000)
constexpr uint64_t kRamBase   = 0x80000000ULL;
constexpr uint64_t kRamSize   = 0x00200000ULL;
constexpr uint64_t kProgBase  = 0x80000000ULL;
constexpr uint64_t kToHost    = 0x80010000ULL;
constexpr uint64_t kResBase   = 0x80011000ULL;
constexpr uint64_t kBufA      = 0x80020000ULL;
constexpr uint64_t kBufB      = 0x80021000ULL;
constexpr uint64_t kBufC      = 0x80022000ULL;
constexpr uint64_t kBufD      = 0x80023000ULL;
constexpr uint64_t kBufE      = 0x80024000ULL;
constexpr uint64_t kBufF      = 0x80025000ULL;
constexpr uint64_t kBufG      = 0x80026000ULL;
constexpr uint64_t kBufH      = 0x80027000ULL;

// CSR numbers
constexpr uint32_t CSR_VSTART  = 0x008;
constexpr uint32_t CSR_MSTATUS = 0x300;
constexpr uint32_t CSR_MCYCLE  = 0xB00;
constexpr uint32_t CSR_VL      = 0xC20;
constexpr uint32_t CSR_VLENB   = 0xC22;

// GPR indices
constexpr uint32_t X0 = 0, T0 = 5, T1 = 6, T2 = 7, S0 = 8,
                   A0 = 10, A1 = 11, A2 = 12, A3 = 13, A4 = 14, A5 = 15,
                   T3 = 28;

// Flat 2 MiB RAM with direct byte/word helpers
class FlatRam {
 public:
  FlatRam() : mem_(kRamSize, 0) {}

  void Reset() {
    std::fill(mem_.begin(), mem_.end(), 0);
    tohost_ = 0;
  }

  bool InRange(uint64_t addr, size_t len) const {
    return (addr >= kRamBase) && ((addr - kRamBase) + len <= mem_.size());
  }

  void PutByte(uint64_t addr, uint8_t v) {
    if (InRange(addr, 1)) mem_[static_cast<size_t>(addr - kRamBase)] = v;
  }

  uint8_t GetByte(uint64_t addr) const {
    if (!InRange(addr, 1)) return 0;
    return mem_[static_cast<size_t>(addr - kRamBase)];
  }

  void PutU16(uint64_t addr, uint16_t v) {
    PutByte(addr + 0, static_cast<uint8_t>(v & 0xFFu));
    PutByte(addr + 1, static_cast<uint8_t>((v >> 8) & 0xFFu));
  }

  uint16_t GetU16(uint64_t addr) const {
    return static_cast<uint16_t>(GetByte(addr)) |
           (static_cast<uint16_t>(GetByte(addr + 1)) << 8);
  }

  void PutU32(uint64_t addr, uint32_t v) {
    for (int i = 0; i < 4; ++i)
      PutByte(addr + i, static_cast<uint8_t>((v >> (8 * i)) & 0xFFu));
  }

  uint32_t GetU32(uint64_t addr) const {
    uint32_t v = 0;
    for (int i = 0; i < 4; ++i)
      v |= static_cast<uint32_t>(GetByte(addr + i)) << (8 * i);
    return v;
  }

  void PutU64(uint64_t addr, uint64_t v) {
    for (int i = 0; i < 8; ++i)
      PutByte(addr + i, static_cast<uint8_t>((v >> (8 * i)) & 0xFFu));
  }

  uint64_t GetU64(uint64_t addr) const {
    uint64_t v = 0;
    for (int i = 0; i < 8; ++i)
      v |= static_cast<uint64_t>(GetByte(addr + i)) << (8 * i);
    return v;
  }

  void Fill(uint64_t base, size_t len, uint8_t val) {
    for (size_t i = 0; i < len; ++i) PutByte(base + i, val);
  }

  uint64_t Read64Aligned(uint64_t addr) const {
    return GetU64(addr & ~7ULL);
  }

  void Write64Strobe(uint64_t addr, uint64_t data, uint8_t strb) {
    const uint64_t aligned = addr & ~7ULL;
    if (!InRange(aligned, 8)) return;
    for (int i = 0; i < 8; ++i) {
      if ((strb >> i) & 1u) {
        PutByte(aligned + i, static_cast<uint8_t>((data >> (8 * i)) & 0xFFu));
      }
    }
    if (aligned == kToHost && (strb & 0x01u) && data != 0) {
      tohost_ = data;
    }
  }

  uint64_t tohost() const { return tohost_; }

 private:
  std::vector<uint8_t> mem_;
  uint64_t             tohost_ = 0;
};

// Minimal RV64GCV assembler
class MiniAsm {
 public:
  explicit MiniAsm(FlatRam* ram, uint64_t base = kProgBase)
      : ram_(ram), pc_(base) {}

  uint64_t pc() const { return pc_; }

  void Emit(uint32_t insn) {
    ram_->PutU32(pc_, insn);
    pc_ += 4;
  }

  void Addi(uint32_t rd, uint32_t rs1, int32_t imm) {
    Emit((static_cast<uint32_t>(imm & 0xFFF) << 20) | (rs1 << 15) | (0u << 12) |
         (rd << 7) | 0x13u);
  }

  void Lui(uint32_t rd, uint32_t imm20) {
    Emit((imm20 << 12) | (rd << 7) | 0x37u);
  }

  void Slli(uint32_t rd, uint32_t rs1, uint32_t shamt) {
    Emit(((shamt & 0x3Fu) << 20) | (rs1 << 15) | (1u << 12) | (rd << 7) | 0x13u);
  }

  void Srli(uint32_t rd, uint32_t rs1, uint32_t shamt) {
    Emit(((shamt & 0x3Fu) << 20) | (rs1 << 15) | (5u << 12) | (rd << 7) | 0x13u);
  }

  void Li32(uint32_t rd, uint32_t val) {
    uint32_t hi = (val + 0x800u) >> 12;
    int32_t  lo = static_cast<int32_t>(val - (hi << 12));
    if (hi != 0) {
      Lui(rd, hi & 0xFFFFFu);
      if (lo != 0) Addi(rd, rd, lo);
    } else {
      Addi(rd, X0, lo);
    }
    if (val & 0x80000000u) {
      // Zero-extend 32-bit physical addresses (e.g. 0x8000_0000) on RV64
      Slli(rd, rd, 32u);
      Srli(rd, rd, 32u);
    }
  }

  void Sub(uint32_t rd, uint32_t rs1, uint32_t rs2) {
    Emit((0x20u << 25) | (rs2 << 20) | (rs1 << 15) | (0u << 12) | (rd << 7) | 0x33u);
  }

  void Sd(uint32_t rs2, uint32_t rs1, int32_t imm) {
    uint32_t u = static_cast<uint32_t>(imm) & 0xFFFu;
    Emit(((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (3u << 12) |
         ((u & 0x1Fu) << 7) | 0x23u);
  }

  void Csrr(uint32_t rd, uint32_t csr) {
    Emit(((csr & 0xFFFu) << 20) | (0u << 15) | (2u << 12) | (rd << 7) | 0x73u);
  }

  void Csrw(uint32_t csr, uint32_t rs1) {
    Emit(((csr & 0xFFFu) << 20) | (rs1 << 15) | (1u << 12) | (0u << 7) | 0x73u);
  }

  void Csrs(uint32_t csr, uint32_t rs1) {
    Emit(((csr & 0xFFFu) << 20) | (rs1 << 15) | (2u << 12) | (0u << 7) | 0x73u);
  }

  void Fence()  { Emit(0x0FF0000Fu); }
  void FenceI() { Emit(0x0000100Fu); }
  void JalSelf() { Emit(0x0000006Fu); }

  // RVV vsetvli: vtypei = (vma<<7) | (vta<<6) | (sew_enc<<3) | lmul_enc
  void Vsetvli(uint32_t rd, uint32_t rs1, uint32_t sew_bits, uint32_t lmul_enc,
               uint32_t vta = 0u, uint32_t vma = 0u) {
    uint32_t sew_enc = 0;
    if (sew_bits == 16u) sew_enc = 1u;
    else if (sew_bits == 32u) sew_enc = 2u;
    else if (sew_bits == 64u) sew_enc = 3u;
    const uint32_t vtypei = ((vma & 1u) << 7) | ((vta & 1u) << 6) |
                            ((sew_enc & 7u) << 3) | (lmul_enc & 7u);
    Emit(((vtypei & 0x7FFu) << 20) | (rs1 << 15) | (7u << 12) | (rd << 7) | 0x57u);
  }

  static uint32_t WidthF3(uint32_t eew) {
    switch (eew) {
      case 8u:  return 0u;
      case 16u: return 5u;
      case 32u: return 6u;
      case 64u: return 7u;
      default:  return 0u;
    }
  }

  void Vle(uint32_t eew, uint32_t vd, uint32_t rs1, uint32_t vm = 1u) {
    Emit(((vm & 1u) << 25) | (0x00u << 20) | (rs1 << 15) | (WidthF3(eew) << 12) |
         (vd << 7) | 0x07u);
  }

  void Vse(uint32_t eew, uint32_t vs3, uint32_t rs1, uint32_t vm = 1u) {
    Emit(((vm & 1u) << 25) | (0x00u << 20) | (rs1 << 15) | (WidthF3(eew) << 12) |
         (vs3 << 7) | 0x27u);
  }

  void Vlm(uint32_t vd, uint32_t rs1) {
    Emit((1u << 25) | (0x0Bu << 20) | (rs1 << 15) | (0u << 12) | (vd << 7) | 0x07u);
  }

  void Vsm(uint32_t vs3, uint32_t rs1) {
    Emit((1u << 25) | (0x0Bu << 20) | (rs1 << 15) | (0u << 12) | (vs3 << 7) | 0x27u);
  }

  void VlWhole(uint32_t nregs, uint32_t eew, uint32_t vd, uint32_t rs1) {
    Emit((((nregs - 1u) & 7u) << 29) | (1u << 25) | (0x08u << 20) | (rs1 << 15) |
         (WidthF3(eew) << 12) | (vd << 7) | 0x07u);
  }

  void VsWhole(uint32_t nregs, uint32_t vs3, uint32_t rs1) {
    Emit((((nregs - 1u) & 7u) << 29) | (1u << 25) | (0x08u << 20) | (rs1 << 15) |
         (0u << 12) | (vs3 << 7) | 0x27u);
  }

  void OpV(uint32_t f6, uint32_t vm, uint32_t vs2, uint32_t vs1_or_rs1,
           uint32_t f3, uint32_t vd) {
    Emit(((f6 & 0x3Fu) << 26) | ((vm & 1u) << 25) | ((vs2 & 31u) << 20) |
         ((vs1_or_rs1 & 31u) << 15) | ((f3 & 7u) << 12) | ((vd & 31u) << 7) | 0x57u);
  }

  void EnableVecFp() {
    // Enable MSTATUS.FS=Dirty (bits 14:13) and MSTATUS.VS=Dirty (bits 10:9)
    Li32(T0, 0x00006600u);
    Csrs(CSR_MSTATUS, T0);
  }

  void Finish(uint32_t code = 1u) {
    Fence();
    FenceI();
    Li32(T0, static_cast<uint32_t>(kToHost));
    Li32(T1, code);
    Sd(T1, T0, 0);
    Fence();
    FenceI();
    JalSelf();
  }

 private:
  FlatRam* ram_;
  uint64_t pc_;
};

// LMUL encoding constants
constexpr uint32_t LMUL_M1  = 0u;
constexpr uint32_t LMUL_M2  = 1u;
constexpr uint32_t LMUL_M4  = 2u;
constexpr uint32_t LMUL_M8  = 3u;
constexpr uint32_t LMUL_MF8 = 5u;

struct SimRes {
  bool     ok       = false;
  uint64_t cycles   = 0;
  uint32_t commits  = 0;
  uint32_t vec_ret  = 0;
  uint32_t traps    = 0;
  uint64_t tohost   = 0;
};

SimRes RunCore(FlatRam* ram, uint8_t cache_en = 1, uint64_t max_cycles = 2500000) {
  auto dut = std::make_unique<Vw4_chimera_mpu_top>();
  SimRes res;

  dut->clk_i                 = 0;
  dut->rst_ni                = 0;
  dut->cache_en_i            = cache_en;
  dut->fab_dyn_i             = 1;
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
  dut->entropy_seed_i        = 0xA55Au;
  dut->chimera_cfg_valid_i   = 0;
  dut->chimera_cfg_op_i      = 0;
  dut->chimera_cfg_idx_i     = 0;
  dut->chimera_cfg_subword_i = 0;
  dut->chimera_cfg_data_i    = 0;
  dut->chimera_xcmd_valid_i  = 0;
  dut->chimera_xcmd_op_i     = 0;
  dut->chimera_xcmd_arg_i    = 0;
  dut->eval();

  auto tick = [&]() {
    dut->clk_i = 1;
    dut->eval();
    dut->clk_i = 0;
    dut->eval();
  };

  for (int i = 0; i < 6; ++i) tick();
  dut->rst_ni = 1;
  for (int i = 0; i < 6; ++i) tick();

  bool     imem_pend  = false;
  uint64_t imem_rdata = 0;
  uint8_t  imem_id    = 0;
  uint8_t  imem_len   = 4;
  uint16_t imem_epoch = 0;

  bool     dmem_pend  = false;
  uint64_t dmem_rdata = 0;

  int drain = 0;
  for (uint64_t cyc = 0; cyc < max_cycles; ++cyc) {
    dut->mtime_i = cyc;
    const bool in_rst = (dut->rst_sync_o != 0);

    dut->imem_req_ready_i = (!in_rst && !imem_pend) ? 1 : 0;
    dut->imem_rsp_valid_i = (!in_rst && imem_pend)  ? 1 : 0;
    dut->imem_rsp_rdata_i = imem_rdata;
    dut->imem_rsp_fault_i = 0;
    dut->imem_rsp_id_i    = imem_id;
    dut->imem_rsp_epoch_i = imem_epoch;
    dut->imem_rsp_len_i   = imem_len;

    dut->dmem_req_ready_i = (!in_rst && !dmem_pend) ? 1 : 0;
    dut->dmem_rsp_valid_i = (!in_rst && dmem_pend)  ? 1 : 0;
    dut->dmem_rsp_rdata_i = dmem_rdata;
    dut->dmem_rsp_fault_i = 0;

    dut->clk_i = 0;
    dut->eval();

    if (!in_rst) {
      if (imem_pend && dut->imem_rsp_valid_i && dut->imem_rsp_ready_o) {
        imem_pend = false;
      }
      if (!imem_pend && dut->imem_req_valid_o && dut->imem_req_ready_i) {
        const uint64_t a = dut->imem_req_addr_o;
        if (dut->imem_req_size_o >= 3u) {
          imem_rdata = ram->Read64Aligned(a);
          imem_len   = 4;
        } else {
          const uint64_t w64 = ram->Read64Aligned(a);
          const uint32_t w32 = static_cast<uint32_t>((a & 4ULL) ? (w64 >> 32) : (w64 & 0xFFFFFFFFULL));
          imem_rdata = w32;
          imem_len   = ((w32 & 3u) == 3u) ? 4 : 2;
        }
        imem_id    = dut->imem_req_id_o;
        imem_epoch = dut->imem_req_epoch_o;
        imem_pend  = true;
      }

      if (dmem_pend && dut->dmem_rsp_valid_i && dut->dmem_rsp_ready_o) {
        dmem_pend = false;
      }
      if (!dmem_pend && dut->dmem_req_valid_o && dut->dmem_req_ready_i) {
        const uint64_t a = dut->dmem_req_addr_o;
        if (dut->dmem_req_we_o) {
          ram->Write64Strobe(a, dut->dmem_req_wdata_o, dut->dmem_req_wstrb_o);
          dmem_rdata = 0;
        } else {
          dmem_rdata = ram->Read64Aligned(a);
        }
        dmem_pend = true;
      }
    }

    tick();

    if (dut->trap_valid_o) {
      res.traps++;
      std::fprintf(stderr, "  [TRAP] cyc=%llu pc=0x%llx cause=%llu tval=0x%llx\n",
                   (unsigned long long)cyc, (unsigned long long)dut->trap_epc_o,
                   (unsigned long long)dut->trap_cause_o, (unsigned long long)dut->trap_tval_o);
      res.cycles  = cyc + 1;
      res.commits = dut->commit_ctr_o;
      return res;
    }

    if (ram->tohost() != 0 && ++drain >= 12) {
      res.ok      = (res.traps == 0) && (dut->vec_vlenb_o == kVlenb);
      res.cycles  = cyc + 1;
      res.commits = dut->commit_ctr_o;
      res.vec_ret = dut->vec_retire_ctr_o;
      res.tohost  = ram->tohost();
      return res;
    }
  }

  std::fprintf(stderr, "  [TIMEOUT] VLEN=%u compact=%u pc=0x%llx commits=%u traps=%u\n",
               kVlen, static_cast<unsigned>(COMPACT_MODE),
               (unsigned long long)dut->arch_pc_o, dut->commit_ctr_o, res.traps);
  return res;
}

inline uint32_t FloatToU32(float f) {
  uint32_t u = 0;
  std::memcpy(&u, &f, sizeof(u));
  return u;
}

inline float U32ToFloat(uint32_t u) {
  float f = 0.0f;
  std::memcpy(&f, &u, sizeof(f));
  return f;
}

// ========================================================================= T1
// vlenb & full-range vsetvli VLMAX across SEW x LMUL
bool TestT1_CfgVlmax() {
  FlatRam ram;
  MiniAsm a(&ram);
  a.EnableVecFp();
  a.Li32(S0, static_cast<uint32_t>(kResBase));

  // [0] vlenb
  a.Csrr(T0, CSR_VLENB);
  a.Sd(T0, S0, 0);

  // [1] e8, m8, AVL=x0 -> VLMAX = VLEN
  a.Vsetvli(T0, X0, 8u, LMUL_M8);
  a.Sd(T0, S0, 8);
  // [2] csrr vl == VLEN
  a.Csrr(T1, CSR_VL);
  a.Sd(T1, S0, 16);

  // [3] e16, m8, AVL=x0 -> VLMAX = VLEN/2
  a.Vsetvli(T0, X0, 16u, LMUL_M8);
  a.Sd(T0, S0, 24);

  // [4] e32, m4, AVL=x0 -> VLMAX = VLEN/8
  a.Vsetvli(T0, X0, 32u, LMUL_M4);
  a.Sd(T0, S0, 32);

  // [5] e64, m1, AVL=x0 -> VLMAX = VLEN/64
  a.Vsetvli(T0, X0, 64u, LMUL_M1);
  a.Sd(T0, S0, 40);

  // [6] e8, mf8, AVL=x0 -> VLMAX = VLEN/64
  a.Vsetvli(T0, X0, 8u, LMUL_MF8);
  a.Sd(T0, S0, 48);

  // [7] e8, m8, AVL = VLEN - 1 (127 / 255 / 511)
  a.Li32(A0, kVlen - 1u);
  a.Vsetvli(T0, A0, 8u, LMUL_M8);
  a.Sd(T0, S0, 56);

  // [8] e8, m8, AVL = VLEN + 37 -> clamps to VLEN
  a.Li32(A0, kVlen + 37u);
  a.Vsetvli(T0, A0, 8u, LMUL_M8);
  a.Sd(T0, S0, 64);

  // [9] e8, m8, AVL = VLEN/2 + 33 (97 / 161 / 289)
  a.Li32(A0, (kVlen / 2u) + 33u);
  a.Vsetvli(T0, A0, 8u, LMUL_M8);
  a.Sd(T0, S0, 72);

  a.Finish();
  SimRes r = RunCore(&ram);
  if (!r.ok) {
    std::fprintf(stderr, "FAIL T1: sim failed (traps=%u)\n", r.traps);
    return false;
  }

  const uint64_t exp[10] = {
      kVlenb, kVlen, kVlen, kVlen / 2u, kVlen / 8u, kVlen / 64u, kVlen / 64u,
      kVlen - 1u, kVlen, (kVlen / 2u) + 33u};
  for (int i = 0; i < 10; ++i) {
    const uint64_t got = ram.GetU64(kResBase + static_cast<uint64_t>(i) * 8ULL);
    if (got != exp[i]) {
      std::fprintf(stderr, "FAIL T1[%d]: got=%llu exp=%llu\n",
                   i, (unsigned long long)got, (unsigned long long)exp[i]);
      return false;
    }
  }
  std::printf("  PASS T1 (cfg/vlenb/VLMAX): vlenb=%u vlmax_e8m8=%u cyc=%llu\n",
              kVlenb, kVlen, (unsigned long long)r.cycles);
  return true;
}

// ========================================================================= T2
// Full-width e8/m8 vadd & vmul (elem 0..VLEN-1, incl. 128..255 & 256..511)
// + e64/m4 full 64-bit vmul / vmulh / vmulhu / vmulhsu
bool TestT2_FullWidthAluAndMul64() {
  FlatRam ram;

  // Populate e8/m8 inputs (kVlen elements)
  for (uint32_t i = 0; i < kVlen; ++i) {
    ram.PutByte(kBufA + i, static_cast<uint8_t>((i * 13u + 7u) & 0xFFu));
    ram.PutByte(kBufB + i, static_cast<uint8_t>((i * 29u + 101u) & 0xFFu));
  }

  // Populate e64/m4 inputs (n64 = kVlen / 16 elements: 8 / 16 / 32)
  const uint32_t n64 = kVlen / 16u;
  const uint64_t edgeA[8] = {
      0x0000000000000000ULL, 0x8000000000000000ULL, 0xFFFFFFFFFFFFFFFFULL,
      0x7FFFFFFFFFFFFFFFULL, 0x123456789ABCDEF0ULL, 0xFEDCBA9876543211ULL,
      0x8000000100000001ULL, 0xCAFEBABE13579BDFULL};
  const uint64_t edgeB[8] = {
      0xFFFFFFFFFFFFFFFFULL, 0x8000000000000000ULL, 0xFFFFFFFFFFFFFFFFULL,
      0x7FFFFFFFFFFFFFFFULL, 0x0FEDCBA987654321ULL, 0x8000000000000001ULL,
      0x7FFFFFFF00000003ULL, 0xDEADBEEF2468ACE1ULL};
  for (uint32_t i = 0; i < n64; ++i) {
    uint64_t va = (i < 8u) ? edgeA[i] : (edgeA[i & 7u] ^ (0x0101010101010101ULL * i));
    uint64_t vb = (i < 8u) ? edgeB[i] : (edgeB[i & 7u] + (0x1111111100000001ULL * i));
    ram.PutU64(kBufE + i * 8ULL, va);
    ram.PutU64(kBufF + i * 8ULL, vb);
  }

  MiniAsm a(&ram);
  a.EnableVecFp();

  // Part A: e8, m8, vl = kVlen
  a.Vsetvli(T0, X0, 8u, LMUL_M8);
  a.Li32(A0, static_cast<uint32_t>(kBufA));
  a.Li32(A1, static_cast<uint32_t>(kBufB));
  a.Li32(A2, static_cast<uint32_t>(kBufC));
  a.Li32(A3, static_cast<uint32_t>(kBufD));
  a.Vle(8u, 8u, A0);
  a.Vle(8u, 16u, A1);
  a.OpV(0x00u, 1u, 8u, 16u, 0u, 24u);  // vadd.vv v24, v8, v16
  a.Vse(8u, 24u, A2);
  a.OpV(0x25u, 1u, 8u, 16u, 2u, 24u);  // vmul.vv v24, v8, v16
  a.Vse(8u, 24u, A3);

  // Part B: e64, m4, vl = n64 (8/16/32) -> vmul, vmulh, vmulhu, vmulhsu
  a.Vsetvli(T0, X0, 64u, LMUL_M4);
  a.Li32(A0, static_cast<uint32_t>(kBufE));
  a.Li32(A1, static_cast<uint32_t>(kBufF));
  a.Li32(A2, static_cast<uint32_t>(kBufG));
  a.Li32(A3, static_cast<uint32_t>(kBufG + 0x400u));
  a.Li32(A4, static_cast<uint32_t>(kBufH));
  a.Li32(A5, static_cast<uint32_t>(kBufH + 0x400u));
  a.Vle(64u, 4u, A0);
  a.Vle(64u, 8u, A1);
  a.OpV(0x25u, 1u, 4u, 8u, 2u, 12u);  // vmul.vv
  a.Vse(64u, 12u, A2);
  a.OpV(0x27u, 1u, 4u, 8u, 2u, 16u);  // vmulh.vv
  a.Vse(64u, 16u, A3);
  a.OpV(0x24u, 1u, 4u, 8u, 2u, 20u);  // vmulhu.vv
  a.Vse(64u, 20u, A4);
  a.OpV(0x26u, 1u, 4u, 8u, 2u, 24u);  // vmulhsu.vv
  a.Vse(64u, 24u, A5);

  a.Finish();
  SimRes r = RunCore(&ram);
  if (!r.ok) {
    std::fprintf(stderr, "FAIL T2: sim failed (traps=%u)\n", r.traps);
    return false;
  }

  for (uint32_t i = 0; i < kVlen; ++i) {
    const uint8_t av = ram.GetByte(kBufA + i);
    const uint8_t bv = ram.GetByte(kBufB + i);
    const uint8_t exp_add = static_cast<uint8_t>(av + bv);
    const uint8_t exp_mul = static_cast<uint8_t>(av * bv);
    if (ram.GetByte(kBufC + i) != exp_add) {
      std::fprintf(stderr, "FAIL T2 vadd e8/m8 elem %u: got=0x%02x exp=0x%02x\n",
                   i, ram.GetByte(kBufC + i), exp_add);
      return false;
    }
    if (ram.GetByte(kBufD + i) != exp_mul) {
      std::fprintf(stderr, "FAIL T2 vmul e8/m8 elem %u: got=0x%02x exp=0x%02x\n",
                   i, ram.GetByte(kBufD + i), exp_mul);
      return false;
    }
  }

  for (uint32_t i = 0; i < n64; ++i) {
    const uint64_t va = ram.GetU64(kBufE + i * 8ULL);
    const uint64_t vb = ram.GetU64(kBufF + i * 8ULL);
    const unsigned __int128 uu = static_cast<unsigned __int128>(va) * static_cast<unsigned __int128>(vb);
    const __int128 ss = static_cast<__int128>(static_cast<int64_t>(va)) *
                        static_cast<__int128>(static_cast<int64_t>(vb));
    const __int128 su = static_cast<__int128>(static_cast<int64_t>(va)) *
                        static_cast<__int128>(static_cast<unsigned __int128>(vb));
    const uint64_t exp_mul    = static_cast<uint64_t>(uu);
    const uint64_t exp_mulh   = static_cast<uint64_t>(static_cast<unsigned __int128>(ss) >> 64);
    const uint64_t exp_mulhu  = static_cast<uint64_t>(uu >> 64);
    const uint64_t exp_mulhsu = static_cast<uint64_t>(static_cast<unsigned __int128>(su) >> 64);

    const uint64_t g_mul    = ram.GetU64(kBufG + i * 8ULL);
    const uint64_t g_mulh   = ram.GetU64(kBufG + 0x400u + i * 8ULL);
    const uint64_t g_mulhu  = ram.GetU64(kBufH + i * 8ULL);
    const uint64_t g_mulhsu = ram.GetU64(kBufH + 0x400u + i * 8ULL);

    if (g_mul != exp_mul || g_mulh != exp_mulh || g_mulhu != exp_mulhu || g_mulhsu != exp_mulhsu) {
      std::fprintf(stderr,
                   "FAIL T2 mul64[%u] a=0x%016llx b=0x%016llx:\n"
                   "  mul    got=0x%016llx exp=0x%016llx\n"
                   "  mulh   got=0x%016llx exp=0x%016llx\n"
                   "  mulhu  got=0x%016llx exp=0x%016llx\n"
                   "  mulhsu got=0x%016llx exp=0x%016llx\n",
                   i, (unsigned long long)va, (unsigned long long)vb,
                   (unsigned long long)g_mul, (unsigned long long)exp_mul,
                   (unsigned long long)g_mulh, (unsigned long long)exp_mulh,
                   (unsigned long long)g_mulhu, (unsigned long long)exp_mulhu,
                   (unsigned long long)g_mulhsu, (unsigned long long)exp_mulhsu);
      return false;
    }
  }

  std::printf("  PASS T2 (e8/m8 vl=%u + 64b Booth-CSA mul/mulh/mulhu/mulhsu n=%u): cyc=%llu\n",
              kVlen, n64, (unsigned long long)r.cycles);
  return true;
}

// ========================================================================= T3
// vlm.v / vsm.v exact 16B / 32B / 64B & partial evl writes with 0xA5 sentinels
bool TestT3_VlmVsmExactBytes() {
  FlatRam ram;

  // Source mask pattern (kVlenb unique non-0xA5 bytes)
  for (uint32_t i = 0; i < kVlenb; ++i) {
    uint8_t b = static_cast<uint8_t>((i * 37u + 0x13u) & 0xFFu);
    if (b == 0xA5u) b = 0x5Au;
    ram.PutByte(kBufA + i, b);
  }
  // Fill outputs with 0xA5 sentinels
  ram.Fill(kBufB, kVlenb + 16u, 0xA5u);  // full evl = kVlenb
  ram.Fill(kBufC, kVlenb + 16u, 0xA5u);  // partial evl = kVlenb - 1
  ram.Fill(kBufD, kVlenb + 16u, 0xA5u);  // boundary vl = (VLEN>=256 ? 129 : 17)

  const uint32_t vl_full    = kVlen;
  const uint32_t vl_partial = kVlen - 15u;  // ceil((VLEN-15)/8) == VLENB - 1
  const uint32_t evl_part   = (vl_partial + 7u) / 8u;
  const uint32_t vl_cross   = (kVlen == 512u) ? 257u : ((kVlen == 256u) ? 129u : 17u);
  const uint32_t evl_cross  = (vl_cross + 7u) / 8u;

  MiniAsm a(&ram);
  a.EnableVecFp();

  a.Li32(A0, static_cast<uint32_t>(kBufA));
  a.Li32(A1, static_cast<uint32_t>(kBufB));
  a.Li32(A2, static_cast<uint32_t>(kBufC));
  a.Li32(A3, static_cast<uint32_t>(kBufD));

  // Full evl = kVlenb (16 / 32 / 64 bytes)
  a.Li32(T0, vl_full);
  a.Vsetvli(T1, T0, 8u, LMUL_M8);
  a.Vlm(4u, A0);
  a.Vsm(4u, A1);

  // Partial evl = kVlenb - 1 (15 / 31 / 63 bytes)
  a.Li32(T0, vl_partial);
  a.Vsetvli(T1, T0, 8u, LMUL_M8);
  a.Vlm(5u, A0);
  a.Vsm(5u, A2);

  // Cross-128/256 boundary (evl = 3 / 17 / 33 bytes)
  a.Li32(T0, vl_cross);
  a.Vsetvli(T1, T0, 8u, LMUL_M8);
  a.Vlm(6u, A0);
  a.Vsm(6u, A3);

  a.Finish();
  SimRes r = RunCore(&ram);
  if (!r.ok) {
    std::fprintf(stderr, "FAIL T3: sim failed (traps=%u)\n", r.traps);
    return false;
  }

  auto check_buf = [&](const char* label, uint64_t dst, uint32_t evl) -> bool {
    for (uint32_t i = 0; i < evl; ++i) {
      if (ram.GetByte(dst + i) != ram.GetByte(kBufA + i)) {
        std::fprintf(stderr, "FAIL T3 %s byte[%u]: got=0x%02x exp=0x%02x\n",
                     label, i, ram.GetByte(dst + i), ram.GetByte(kBufA + i));
        return false;
      }
    }
    for (uint32_t i = evl; i < kVlenb + 16u; ++i) {
      if (ram.GetByte(dst + i) != 0xA5u) {
        std::fprintf(stderr, "FAIL T3 %s sentinel[%u] clobbered: got=0x%02x exp=0xA5\n",
                     label, i, ram.GetByte(dst + i));
        return false;
      }
    }
    return true;
  };

  if (!check_buf("full", kBufB, kVlenb)) return false;
  if (!check_buf("partial", kBufC, evl_part)) return false;
  if (!check_buf("cross", kBufD, evl_cross)) return false;

  std::printf("  PASS T3 (vlm/vsm exact bytes %uB/%uB/%uB + 0xA5 sentinels): cyc=%llu\n",
              kVlenb, evl_part, evl_cross, (unsigned long long)r.cycles);
  return true;
}

// ========================================================================= T4
// Whole-register vl8re8.v / vs8r.v (128B / 256B / 512B) under vl=0
bool TestT4_WholeReg8() {
  FlatRam ram;
  const uint32_t nbytes = 8u * kVlenb;  // 128 / 256 / 512 bytes
  for (uint32_t i = 0; i < nbytes; ++i) {
    uint8_t b = static_cast<uint8_t>(((i * 53u) ^ (i >> 3) ^ 0x3Cu) & 0xFFu);
    if (b == 0xA5u) b = 0x5Au;
    ram.PutByte(kBufA + i, b);
  }
  ram.Fill(kBufB, nbytes + 16u, 0xA5u);

  MiniAsm a(&ram);
  a.EnableVecFp();
  // Explicitly set vl = 0 to prove whole-register ops ignore vl!
  a.Li32(T0, 0u);
  a.Vsetvli(T1, T0, 8u, LMUL_M1);
  a.Li32(A0, static_cast<uint32_t>(kBufA));
  a.Li32(A1, static_cast<uint32_t>(kBufB));
  a.VlWhole(8u, 8u, 8u, A0);   // vl8re8.v v8, (A0)
  a.VsWhole(8u, 8u, A1);       // vs8r.v   v8, (A1)
  a.Finish();

  SimRes r = RunCore(&ram);
  if (!r.ok) {
    std::fprintf(stderr, "FAIL T4: sim failed (traps=%u)\n", r.traps);
    return false;
  }

  for (uint32_t i = 0; i < nbytes; ++i) {
    if (ram.GetByte(kBufB + i) != ram.GetByte(kBufA + i)) {
      std::fprintf(stderr, "FAIL T4 whole-reg byte[%u]: got=0x%02x exp=0x%02x\n",
                   i, ram.GetByte(kBufB + i), ram.GetByte(kBufA + i));
      return false;
    }
  }
  for (uint32_t i = nbytes; i < nbytes + 16u; ++i) {
    if (ram.GetByte(kBufB + i) != 0xA5u) {
      std::fprintf(stderr, "FAIL T4 sentinel[%u] clobbered: got=0x%02x\n",
                   i, ram.GetByte(kBufB + i));
      return false;
    }
  }

  std::printf("  PASS T4 (vl8re8.v/vs8r.v %uB under vl=0 + 0xA5 sentinels): cyc=%llu\n",
              nbytes, (unsigned long long)r.cycles);
  return true;
}

// ========================================================================= T5
// vdivu / vdiv / vremu / vrem (e32/m4, vl = 16 / 32 / 64)
bool TestT5_VdivVrem() {
  FlatRam ram;
  const uint32_t n32 = kVlen / 8u;  // 16 / 32 / 64 elements
  for (uint32_t i = 0; i < n32; ++i) {
    uint32_t num = 0x10000000u + i * 0x07654321u;
    uint32_t den = (i % 7u) + 3u;
    if (i == 0u)      { num = 0x12345678u; den = 0u; }           // div by 0
    else if (i == 1u) { num = 0x80000000u; den = 0xFFFFFFFFu; }  // INT32_MIN / -1
    else if (i == n32 - 1u) { num = 0x80000000u; den = 0xFFFFFFFFu; }  // top elem!
    else if (i == n32 - 2u) { num = 0xDEADBEEFu; den = 0u; }           // top-1 div0
    else if (i & 1u)  { num = static_cast<uint32_t>(-static_cast<int32_t>(num)); }
    ram.PutU32(kBufA + i * 4ULL, num);
    ram.PutU32(kBufB + i * 4ULL, den);
  }

  MiniAsm a(&ram);
  a.EnableVecFp();
  a.Vsetvli(T0, X0, 32u, LMUL_M4);
  a.Li32(A0, static_cast<uint32_t>(kBufA));
  a.Li32(A1, static_cast<uint32_t>(kBufB));
  a.Li32(A2, static_cast<uint32_t>(kBufC));
  a.Li32(A3, static_cast<uint32_t>(kBufD));
  a.Li32(A4, static_cast<uint32_t>(kBufE));
  a.Li32(A5, static_cast<uint32_t>(kBufF));
  a.Vle(32u, 4u, A0);
  a.Vle(32u, 8u, A1);
  a.OpV(0x20u, 1u, 4u, 8u, 2u, 12u);  // vdivu.vv
  a.Vse(32u, 12u, A2);
  a.OpV(0x21u, 1u, 4u, 8u, 2u, 16u);  // vdiv.vv
  a.Vse(32u, 16u, A3);
  a.OpV(0x22u, 1u, 4u, 8u, 2u, 20u);  // vremu.vv
  a.Vse(32u, 20u, A4);
  a.OpV(0x23u, 1u, 4u, 8u, 2u, 24u);  // vrem.vv
  a.Vse(32u, 24u, A5);
  a.Finish();

  SimRes r = RunCore(&ram);
  if (!r.ok) {
    std::fprintf(stderr, "FAIL T5: sim failed (traps=%u)\n", r.traps);
    return false;
  }

  for (uint32_t i = 0; i < n32; ++i) {
    const uint32_t u_a = ram.GetU32(kBufA + i * 4ULL);
    const uint32_t u_b = ram.GetU32(kBufB + i * 4ULL);
    const int32_t  s_a = static_cast<int32_t>(u_a);
    const int32_t  s_b = static_cast<int32_t>(u_b);

    const uint32_t e_divu = (u_b == 0u) ? 0xFFFFFFFFu : (u_a / u_b);
    const uint32_t e_remu = (u_b == 0u) ? u_a : (u_a % u_b);
    uint32_t e_div = 0, e_rem = 0;
    if (s_b == 0) {
      e_div = 0xFFFFFFFFu;
      e_rem = u_a;
    } else if (u_a == 0x80000000u && u_b == 0xFFFFFFFFu) {
      e_div = 0x80000000u;
      e_rem = 0u;
    } else {
      e_div = static_cast<uint32_t>(s_a / s_b);
      e_rem = static_cast<uint32_t>(s_a % s_b);
    }

    if (ram.GetU32(kBufC + i * 4ULL) != e_divu ||
        ram.GetU32(kBufD + i * 4ULL) != e_div ||
        ram.GetU32(kBufE + i * 4ULL) != e_remu ||
        ram.GetU32(kBufF + i * 4ULL) != e_rem) {
      std::fprintf(stderr, "FAIL T5 vdiv/vrem[%u] a=0x%08x b=0x%08x\n", i, u_a, u_b);
      return false;
    }
  }

  std::printf("  PASS T5 (vdivu/vdiv/vremu/vrem e32/m4 n=%u incl. div0 & INT_MIN/-1): cyc=%llu\n",
              n32, (unsigned long long)r.cycles);
  return true;
}

// ========================================================================= T6
// viota.m & vid.v (incl. prefix sum >128/>256 & vstart > 128 resume!)
bool TestT6_ViotaVidAndWideVstart() {
  FlatRam ram;
  const uint32_t n16 = kVlen / 2u;  // 64 / 128 / 256 elements (e16, m8)
  // Construct dense mask in kBufA (~75% 1s so prefix sum exceeds 128 on VLEN=512!)
  for (uint32_t b = 0; b < kVlenb; ++b) {
    ram.PutByte(kBufA + b, static_cast<uint8_t>((b & 1u) ? 0xDBu : 0xF7u));
  }
  // Pre-seed kBufD with sentinel for vstart-resume test
  for (uint32_t i = 0; i < n16; ++i) {
    ram.PutU16(kBufD + i * 2ULL, static_cast<uint16_t>(0xBEE0u + (i & 0xFu)));
  }

  const uint32_t vstart_val = (kVlen == 512u) ? 195u : ((kVlen == 256u) ? 97u : 45u);

  MiniAsm a(&ram);
  a.EnableVecFp();
  a.Li32(A0, static_cast<uint32_t>(kBufA));
  a.Li32(A1, static_cast<uint32_t>(kBufB));
  a.Li32(A2, static_cast<uint32_t>(kBufC));
  a.Li32(A3, static_cast<uint32_t>(kBufD));
  a.Li32(S0, static_cast<uint32_t>(kResBase));

  // e16, m8 -> vl = n16 (64 / 128 / 256)
  a.Vsetvli(T0, X0, 16u, LMUL_M8);
  a.Vlm(1u, A0);                      // v1 = source mask
  a.OpV(0x14u, 1u, 1u, 16u, 2u, 8u);  // viota.m v8, v1
  a.Vse(16u, 8u, A1);

  a.OpV(0x14u, 1u, 0u, 17u, 2u, 16u);  // vid.v v16
  a.Vse(16u, 16u, A2);

  // Load pre-seeded v24, set vstart = vstart_val, run vid.v v24, check vstart cleared!
  a.Vle(16u, 24u, A3);
  a.Li32(T1, vstart_val);
  a.Csrw(CSR_VSTART, T1);
  a.OpV(0x14u, 1u, 0u, 17u, 2u, 24u);  // vid.v v24 (resumes at vstart_val!)
  a.Csrr(T2, CSR_VSTART);              // must be cleared to 0 on commit
  a.Sd(T2, S0, 0);
  a.Vse(16u, 24u, A3);

  a.Finish();
  SimRes r = RunCore(&ram);
  if (!r.ok) {
    std::fprintf(stderr, "FAIL T6: sim failed (traps=%u)\n", r.traps);
    return false;
  }

  uint16_t acc = 0;
  for (uint32_t i = 0; i < n16; ++i) {
    const uint16_t g_iota = ram.GetU16(kBufB + i * 2ULL);
    if (g_iota != acc) {
      std::fprintf(stderr, "FAIL T6 viota.m[%u]: got=%u exp=%u\n", i, g_iota, acc);
      return false;
    }
    const uint8_t mbyte = ram.GetByte(kBufA + (i >> 3));
    acc = static_cast<uint16_t>(acc + ((mbyte >> (i & 7u)) & 1u));

    const uint16_t g_vid = ram.GetU16(kBufC + i * 2ULL);
    if (g_vid != static_cast<uint16_t>(i)) {
      std::fprintf(stderr, "FAIL T6 vid.v[%u]: got=%u exp=%u\n", i, g_vid, i);
      return false;
    }

    const uint16_t g_res = ram.GetU16(kBufD + i * 2ULL);
    const uint16_t e_res = (i < vstart_val)
                               ? static_cast<uint16_t>(0xBEE0u + (i & 0xFu))
                               : static_cast<uint16_t>(i);
    if (g_res != e_res) {
      std::fprintf(stderr, "FAIL T6 vid.v vstart=%u elem[%u]: got=0x%04x exp=0x%04x\n",
                   vstart_val, i, g_res, e_res);
      return false;
    }
  }
  if (ram.GetU64(kResBase) != 0ULL) {
    std::fprintf(stderr, "FAIL T6 vstart not cleared on commit: %llu\n",
                 (unsigned long long)ram.GetU64(kResBase));
    return false;
  }

  std::printf("  PASS T6 (viota.m max_sum=%u, vid.v n=%u, vstart=%u resume): cyc=%llu\n",
              acc, n16, vstart_val, (unsigned long long)r.cycles);
  return true;
}

// ========================================================================= T7
// vrgather.vv (e16/m8, cross-vreg & OOB->0), widening vwmul/vwmulu/vwmulsu
// (e32/m2 -> e64/m4), and FP vfadd.vv / vfmacc.vv (e32/m2)
bool TestT7_GatherWideningAndFp() {
  FlatRam ram;

  // Part A: vrgather.vv at e16, m8 (n16 = 64 / 128 / 256)
  const uint32_t n16 = kVlen / 2u;
  for (uint32_t i = 0; i < n16; ++i) {
    ram.PutU16(kBufA + i * 2ULL, static_cast<uint16_t>(0x1000u + i * 17u));
    // Index reverses order & injects OOB (>= n16) on every 11th element
    uint16_t idx = (i % 11u == 5u) ? static_cast<uint16_t>(n16 + (i & 7u))
                                   : static_cast<uint16_t>((n16 - 1u) - i);
    ram.PutU16(kBufB + i * 2ULL, idx);
  }

  // Part B: widening vwmul / vwmulu / vwmulsu at e32, m2 -> e64, m4 (n32 = 8 / 16 / 32)
  const uint32_t n32 = kVlen / 16u;
  for (uint32_t i = 0; i < n32; ++i) {
    int32_t  sa = (i & 1u) ? -static_cast<int32_t>(0x40000000u + i * 0x11111u)
                           : static_cast<int32_t>(0x30000000u + i * 0x22222u);
    uint32_t ub = 0x80000001u + i * 0x01010101u;
    if (i == 0u) { sa = static_cast<int32_t>(0x80000000u); ub = 0x80000000u; }
    if (i == 1u) { sa = -1; ub = 0xFFFFFFFFu; }
    ram.PutU32(kBufD + i * 4ULL, static_cast<uint32_t>(sa));
    ram.PutU32(kBufE + i * 4ULL, ub);
  }

  // Part C: FP32 vfadd.vv & vfmacc.vv at e32, m2 (n32 = 8 / 16 / 32)
  for (uint32_t i = 0; i < n32; ++i) {
    float fa = static_cast<float>(static_cast<int32_t>(i) - 5) * 1.25f;
    float fb = static_cast<float>(i + 1u) * 0.5f;
    float fc = 3.5f - static_cast<float>(i & 7u) * 0.25f;
    ram.PutU32(kBufG + i * 4ULL, FloatToU32(fa));
    ram.PutU32(kBufG + 0x200u + i * 4ULL, FloatToU32(fb));
    ram.PutU32(kBufG + 0x400u + i * 4ULL, FloatToU32(fc));
  }

  MiniAsm a(&ram);
  a.EnableVecFp();

  // Part A: vrgather.vv
  a.Vsetvli(T0, X0, 16u, LMUL_M8);
  a.Li32(A0, static_cast<uint32_t>(kBufA));
  a.Li32(A1, static_cast<uint32_t>(kBufB));
  a.Li32(A2, static_cast<uint32_t>(kBufC));
  a.Vle(16u, 8u, A0);
  a.Vle(16u, 16u, A1);
  a.OpV(0x0Cu, 1u, 8u, 16u, 0u, 24u);  // vrgather.vv v24, v8, v16
  a.Vse(16u, 24u, A2);

  // Part B: widening vwmul / vwmulu / vwmulsu (e32, m2 -> e64, m4)
  a.Vsetvli(T0, X0, 32u, LMUL_M2);
  a.Li32(A0, static_cast<uint32_t>(kBufD));
  a.Li32(A1, static_cast<uint32_t>(kBufE));
  a.Li32(A2, static_cast<uint32_t>(kBufF));
  a.Li32(A3, static_cast<uint32_t>(kBufF + 0x200u));
  a.Li32(A4, static_cast<uint32_t>(kBufF + 0x400u));
  a.Vle(32u, 2u, A0);
  a.Vle(32u, 4u, A1);
  a.OpV(0x3Bu, 1u, 2u, 4u, 2u, 8u);   // vwmul.vv   v8..v11
  a.OpV(0x38u, 1u, 2u, 4u, 2u, 12u);  // vwmulu.vv  v12..v15
  a.OpV(0x3Au, 1u, 2u, 4u, 2u, 16u);  // vwmulsu.vv v16..v19
  a.Vsetvli(T0, X0, 64u, LMUL_M4);
  a.Vse(64u, 8u, A2);
  a.Vse(64u, 12u, A3);
  a.Vse(64u, 16u, A4);

  // Part C: FP32 vfadd.vv & vfmacc.vv (e32, m2)
  a.Vsetvli(T0, X0, 32u, LMUL_M2);
  a.Li32(A0, static_cast<uint32_t>(kBufG));
  a.Li32(A1, static_cast<uint32_t>(kBufG + 0x200u));
  a.Li32(A2, static_cast<uint32_t>(kBufG + 0x400u));
  a.Li32(A3, static_cast<uint32_t>(kBufH));
  a.Li32(A4, static_cast<uint32_t>(kBufH + 0x200u));
  a.Vle(32u, 2u, A0);   // fa
  a.Vle(32u, 4u, A1);   // fb
  a.Vle(32u, 6u, A2);   // fc
  a.OpV(0x00u, 1u, 2u, 4u, 1u, 8u);   // vfadd.vv v8, v2, v4
  a.Vse(32u, 8u, A3);
  a.OpV(0x2Cu, 1u, 2u, 4u, 1u, 6u);   // vfmacc.vv v6, v4, v2 (v6 = v4*v2 + v6)
  a.Vse(32u, 6u, A4);

  a.Finish();
  SimRes r = RunCore(&ram);
  if (!r.ok) {
    std::fprintf(stderr, "FAIL T7: sim failed (traps=%u)\n", r.traps);
    return false;
  }

  for (uint32_t i = 0; i < n16; ++i) {
    const uint16_t idx = ram.GetU16(kBufB + i * 2ULL);
    const uint16_t exp = (idx >= n16) ? 0u : ram.GetU16(kBufA + idx * 2ULL);
    const uint16_t got = ram.GetU16(kBufC + i * 2ULL);
    if (got != exp) {
      std::fprintf(stderr, "FAIL T7 vrgather[%u] idx=%u: got=0x%04x exp=0x%04x\n",
                   i, idx, got, exp);
      return false;
    }
  }

  for (uint32_t i = 0; i < n32; ++i) {
    const uint32_t ua = ram.GetU32(kBufD + i * 4ULL);
    const uint32_t ub = ram.GetU32(kBufE + i * 4ULL);
    const int64_t  sa = static_cast<int64_t>(static_cast<int32_t>(ua));
    const int64_t  sb = static_cast<int64_t>(static_cast<int32_t>(ub));
    const uint64_t e_ss = static_cast<uint64_t>(sa * sb);
    const uint64_t e_uu = static_cast<uint64_t>(ua) * static_cast<uint64_t>(ub);
    const uint64_t e_su = static_cast<uint64_t>(sa * static_cast<int64_t>(static_cast<uint64_t>(ub)));

    const uint64_t g_ss = ram.GetU64(kBufF + i * 8ULL);
    const uint64_t g_uu = ram.GetU64(kBufF + 0x200u + i * 8ULL);
    const uint64_t g_su = ram.GetU64(kBufF + 0x400u + i * 8ULL);
    if (g_ss != e_ss || g_uu != e_uu || g_su != e_su) {
      std::fprintf(stderr, "FAIL T7 vwmul*[%u]: ss=%llx/%llx uu=%llx/%llx su=%llx/%llx\n",
                   i, (unsigned long long)g_ss, (unsigned long long)e_ss,
                   (unsigned long long)g_uu, (unsigned long long)e_uu,
                   (unsigned long long)g_su, (unsigned long long)e_su);
      return false;
    }

    const float fa = U32ToFloat(ram.GetU32(kBufG + i * 4ULL));
    const float fb = U32ToFloat(ram.GetU32(kBufG + 0x200u + i * 4ULL));
    const float fc = U32ToFloat(ram.GetU32(kBufG + 0x400u + i * 4ULL));
    const uint32_t e_fadd = FloatToU32(fa + fb);
    const uint32_t e_fma  = FloatToU32(std::fmaf(fb, fa, fc));
    const uint32_t g_fadd = ram.GetU32(kBufH + i * 4ULL);
    const uint32_t g_fma  = ram.GetU32(kBufH + 0x200u + i * 4ULL);
    if (g_fadd != e_fadd || g_fma != e_fma) {
      std::fprintf(stderr, "FAIL T7 fp[%u]: fadd=0x%08x/0x%08x fma=0x%08x/0x%08x\n",
                   i, g_fadd, e_fadd, g_fma, e_fma);
      return false;
    }
  }

  std::printf("  PASS T7 (vrgather n=%u, vwmul/u/su n=%u, vfadd/vfmacc n=%u): cyc=%llu\n",
              n16, n32, n32, (unsigned long long)r.cycles);
  return true;
}

// ========================================================================= T8
// Throughput measurement: 8x vadd.vv + 8x vmul.vv at e32/m1 and e32/m4
bool TestT8_Throughput() {
  FlatRam ram;
  for (uint32_t i = 0; i < kVlenb * 4u; ++i) {
    ram.PutByte(kBufA + i, static_cast<uint8_t>((i + 1u) & 0xFFu));
    ram.PutByte(kBufB + i, static_cast<uint8_t>((i * 3u + 5u) & 0xFFu));
  }

  MiniAsm a(&ram);
  a.EnableVecFp();
  a.Li32(S0, static_cast<uint32_t>(kResBase));
  a.Li32(A0, static_cast<uint32_t>(kBufA));
  a.Li32(A1, static_cast<uint32_t>(kBufB));

  // Warmup & load LMUL=1
  a.Vsetvli(T0, X0, 32u, LMUL_M1);
  a.Vle(32u, 1u, A0);
  a.Vle(32u, 2u, A1);
  a.OpV(0x00u, 1u, 1u, 2u, 0u, 3u);

  // Measure 8 back-to-back LMUL=1 vadd.vv
  a.Csrr(T1, CSR_MCYCLE);
  for (int k = 0; k < 8; ++k) a.OpV(0x00u, 1u, 1u, 2u, 0u, 3u);
  a.Csrr(T2, CSR_MCYCLE);
  a.Sub(T3, T2, T1);
  a.Sd(T3, S0, 0);

  // Measure 8 back-to-back LMUL=1 vmul.vv
  a.Csrr(T1, CSR_MCYCLE);
  for (int k = 0; k < 8; ++k) a.OpV(0x25u, 1u, 1u, 2u, 2u, 3u);
  a.Csrr(T2, CSR_MCYCLE);
  a.Sub(T3, T2, T1);
  a.Sd(T3, S0, 8);

  // Measure 8 back-to-back LMUL=4 vadd.vv (4 * VLENB bytes per op!)
  a.Vsetvli(T0, X0, 32u, LMUL_M4);
  a.Vle(32u, 4u, A0);
  a.Vle(32u, 8u, A1);
  a.OpV(0x00u, 1u, 4u, 8u, 0u, 12u);
  a.Csrr(T1, CSR_MCYCLE);
  for (int k = 0; k < 8; ++k) a.OpV(0x00u, 1u, 4u, 8u, 0u, 12u);
  a.Csrr(T2, CSR_MCYCLE);
  a.Sub(T3, T2, T1);
  a.Sd(T3, S0, 16);

  a.Finish();
  SimRes r = RunCore(&ram);
  if (!r.ok) {
    std::fprintf(stderr, "FAIL T8: sim failed (traps=%u)\n", r.traps);
    return false;
  }

  const uint64_t cyc_m1_add = ram.GetU64(kResBase + 0);
  const uint64_t cyc_m1_mul = ram.GetU64(kResBase + 8);
  const uint64_t cyc_m4_add = ram.GetU64(kResBase + 16);
  std::printf("  PASS T8 (throughput VLEN=%u compact=%u lanes=%u): "
              "8xM1_vadd=%llu cyc (%.2f/op), 8xM1_vmul=%llu cyc (%.2f/op), "
              "8xM4_vadd=%llu cyc (%.2f/op, %.2f B/cyc)\n",
              kVlen, static_cast<unsigned>(COMPACT_MODE), static_cast<unsigned>(VPU_LANES_CFG),
              (unsigned long long)cyc_m1_add, static_cast<double>(cyc_m1_add) / 8.0,
              (unsigned long long)cyc_m1_mul, static_cast<double>(cyc_m1_mul) / 8.0,
              (unsigned long long)cyc_m4_add, static_cast<double>(cyc_m4_add) / 8.0,
              static_cast<double>(8u * 4u * kVlenb) / static_cast<double>(cyc_m4_add));
  return true;
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::printf("=== tb_w24_vlen_256_512_accel [VLEN=%u vlenb=%u COMPACT_PIPE128=%u VPU_LANES=%u] ===\n",
              kVlen, kVlenb, static_cast<unsigned>(COMPACT_MODE),
              static_cast<unsigned>(VPU_LANES_CFG));

  bool ok = true;
  ok &= TestT1_CfgVlmax();
  ok &= TestT2_FullWidthAluAndMul64();
  ok &= TestT3_VlmVsmExactBytes();
  ok &= TestT4_WholeReg8();
  ok &= TestT5_VdivVrem();
  ok &= TestT6_ViotaVidAndWideVstart();
  ok &= TestT7_GatherWideningAndFp();
  ok &= TestT8_Throughput();

  if (!ok) {
    std::fprintf(stderr, "OVERALL FAIL [tb_w24_vlen_256_512_accel VLEN=%u COMPACT=%u LANES=%u]\n",
                 kVlen, static_cast<unsigned>(COMPACT_MODE), static_cast<unsigned>(VPU_LANES_CFG));
    return 1;
  }
  std::printf("OVERALL PASS [tb_w24_vlen_256_512_accel VLEN=%u COMPACT=%u LANES=%u] (8/8 phases)\n",
              kVlen, static_cast<unsigned>(COMPACT_MODE), static_cast<unsigned>(VPU_LANES_CFG));
  return 0;
}
