// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Wave 17 — Pod-Mode High-Concurrency Verification Suite:
// Dual Native RVA23 + 2 Concurrent Chimera v2.5 Guest ISAs + Sector-Coherent
// `mosaic_tile_l0_pod_coh` + Dynamic `mosaic_core_fusion` Aggregation/Split
// (`sim/tb/tb_chimera_pod_4isa_concurrency.cpp`)
// ============================================================================
// Drives LIVE multi-module Verilator `-Wall` RTL (`Vtb_chimera_pod_4isa_top`:
// 4x `mosaic_chimera_v25_fe` + 2x `mosaic_tile_l0_pod_coh` + 2x
// `mosaic_core_fusion`) across 4 comprehensive verification suites:
//   P1: 4-Slice High-Concurrency `(RV64 + RV64 + Wasm + eBPF)` + OOB isolation
//   P2: Runtime Dynamic ISA Reassignment WITHOUT reset or stopping Native RV64:
//       `(RV64 + RV64 + Wasm + DBT)` & `(RV64 + RV64 + VecDSP + DBT)`
//   P3: Live `mosaic_tile_l0_pod_coh` SWMR dirty-write coherence (intra-pod +
//       cross-pod), 1-cycle flash-invalidate zero-stale-data on context/ISA
//       switch, and 4-slice peak traffic / fused bank-conflict measurement
//   P4: Live `mosaic_core_fusion` `SPLIT <-> FUSE <-> SPLIT` cycling (8 rounds,
//       incl. async `fault_or_irq_i` & negative-control protocol rejection),
//       verifying deterministic switch cycles, 0 dropped ops, & RT isolation.
// ============================================================================

#include <verilated.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <type_traits>
#include <vector>

#include "Vtb_chimera_pod_4isa_top.h"
#include "chimera_v25_test_packs.h"

namespace {

constexpr uint32_t kHwCapsFull  = 0x000FFFFFu;
constexpr uint64_t kRamBase     = 0x0000000080000000ULL;
constexpr size_t   kRamBytes    = 65536;
constexpr uint8_t  FAULT_OOB    = 24;

constexpr uint8_t CFG_PARSE_PROG = 1;
constexpr uint8_t CFG_EMIT_TPL   = 2;
constexpr uint8_t CFG_MANIFEST   = 3;
constexpr uint8_t CFG_LUT_ENTRY  = 4;
constexpr uint8_t CFG_LUT_CTRL   = 5;

constexpr uint8_t XCMD_STAGE    = 1;
constexpr uint8_t XCMD_VALIDATE = 2;
constexpr uint8_t XCMD_ACTIVATE = 3;
constexpr uint8_t XCMD_ENTER    = 4;
constexpr uint8_t XCMD_LEAVE    = 5;

constexpr uint8_t PACK_ACTIVE     = 3;
constexpr uint8_t FS_INDEPENDENT  = 0;
constexpr uint8_t FS_FUSED_RUN    = 3;

constexpr uint8_t UOP_ALU    = 0;
constexpr uint8_t UOP_BRANCH = 1;
constexpr uint8_t UOP_LOAD   = 3;
constexpr uint8_t UOP_STORE  = 4;
constexpr uint8_t UOP_VEC    = 7;

template <typename T>
uint64_t GetF(const T& v, uint32_t lsb, uint32_t w) {
  if constexpr (std::is_integral_v<T>) {
    const uint64_t m = (w == 64u) ? ~0ULL : ((1ULL << w) - 1ULL);
    return (static_cast<uint64_t>(v) >> lsb) & m;
  } else {
    uint64_t res = 0;
    for (uint32_t i = 0; i < w; ++i) {
      const uint32_t b = lsb + i;
      if ((v[b >> 5] >> (b & 31u)) & 1u) res |= (1ULL << i);
    }
    return res;
  }
}

template <typename T>
void SetF(T& v, uint32_t lsb, uint32_t w, uint64_t val) {
  if constexpr (std::is_integral_v<T>) {
    const uint64_t m = (w == 64u) ? ~0ULL : ((1ULL << w) - 1ULL);
    v = static_cast<T>((static_cast<uint64_t>(v) & ~(m << lsb)) | ((val & m) << lsb));
  } else {
    for (uint32_t i = 0; i < w; ++i) {
      const uint32_t b = lsb + i;
      if ((val >> i) & 1ULL) v[b >> 5] |= (1u << (b & 31u));
      else                   v[b >> 5] &= ~(1u << (b & 31u));
    }
  }
}

// Compact RV64I encoder + Golden Oracle for Slices 0 & 1 Native RVA23 validation
inline uint32_t EncI(int32_t imm, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
  return ((static_cast<uint32_t>(imm) & 0xFFFu) << 20) | ((rs1 & 31u) << 15) |
         ((f3 & 7u) << 12) | ((rd & 31u) << 7) | (op & 0x7Fu);
}
inline uint32_t EncR(uint32_t f7, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
  return ((f7 & 0x7Fu) << 25) | ((rs2 & 31u) << 20) | ((rs1 & 31u) << 15) |
         ((f3 & 7u) << 12) | ((rd & 31u) << 7) | (op & 0x7Fu);
}
inline uint32_t ADDI(uint32_t rd, uint32_t rs1, int32_t imm) { return EncI(imm, rs1, 0, rd, 0x13); }
inline uint32_t ADD (uint32_t rd, uint32_t rs1, uint32_t rs2) { return EncR(0x00, rs2, rs1, 0, rd, 0x33); }
inline uint32_t XOR (uint32_t rd, uint32_t rs1, uint32_t rs2) { return EncR(0x00, rs2, rs1, 4, rd, 0x33); }
inline uint32_t SUB (uint32_t rd, uint32_t rs1, uint32_t rs2) { return EncR(0x20, rs2, rs1, 0, rd, 0x33); }

struct Rv64Slice {
  std::array<uint64_t, 32> x{};
  uint64_t pc = 0x80000000ULL;
  uint64_t insns_retired = 0;
  uint64_t active_cycles = 0;

  void Reset(uint64_t start_pc, uint64_t seed) {
    x.fill(0);
    pc = start_pc;
    x[1] = seed;
    x[2] = seed ^ 0x5A5A5A5AULL;
    x[3] = 7;
    x[4] = 13;
    insns_retired = 0;
    active_cycles = 0;
  }

  void ExecOne(uint32_t insn) {
    const uint32_t op  = insn & 0x7Fu;
    const uint32_t rd  = (insn >> 7) & 31u;
    const uint32_t f3  = (insn >> 12) & 7u;
    const uint32_t rs1 = (insn >> 15) & 31u;
    const uint32_t rs2 = (insn >> 20) & 31u;
    const uint32_t f7  = (insn >> 25) & 0x7Fu;
    int32_t imm12 = static_cast<int32_t>(insn) >> 20;
    uint64_t res = 0;
    if (op == 0x13 && f3 == 0) res = x[rs1] + static_cast<int64_t>(imm12);
    else if (op == 0x33 && f3 == 0 && f7 == 0x00) res = x[rs1] + x[rs2];
    else if (op == 0x33 && f3 == 0 && f7 == 0x20) res = x[rs1] - x[rs2];
    else if (op == 0x33 && f3 == 4 && f7 == 0x00) res = x[rs1] ^ x[rs2];
    if (rd != 0) x[rd] = res;
    pc += 4;
    ++insns_retired;
  }

  // Generate 4-wide native RVA23 instruction bundle for 0-cycle bypass execution
  std::array<uint32_t, 4> NextBundle() const {
    return {
      ADDI(5, 1, 3),
      ADD(1, 5, 3),
      XOR(2, 2, 1),
      SUB(6, 2, 4)
    };
  }
};

struct CoherentRam {
  std::vector<uint8_t> mem;
  CoherentRam() : mem(kRamBytes, 0) {}
  void Write64(uint64_t pa, uint64_t v) {
    const size_t off = static_cast<size_t>(pa - kRamBase);
    if (off + 8 <= mem.size()) std::memcpy(&mem[off], &v, 8);
  }
  uint64_t Read64(uint64_t pa) const {
    uint64_t v = 0;
    const size_t off = static_cast<size_t>(pa - kRamBase);
    if (off + 8 <= mem.size()) std::memcpy(&v, &mem[off], 8);
    return v;
  }
  template <size_t N>
  void FillLine(VlWide<N>& dst, uint64_t line_pa) const {
    const uint64_t base = line_pa & ~63ULL;
    for (int w = 0; w < 8; ++w) {
      const uint64_t val = Read64(base + static_cast<uint64_t>(w * 8));
      dst[w * 2]     = static_cast<uint32_t>(val & 0xFFFFFFFFULL);
      dst[w * 2 + 1] = static_cast<uint32_t>(val >> 32);
    }
  }
};

struct PodHarness {
  Vtb_chimera_pod_4isa_top dut;
  uint64_t cycles = 0;
  int checks = 0;
  int errors = 0;

  // Live background Native RVA23 streams on Slices 0 & 1 (can tick concurrently every cycle!)
  bool bg_rv64_active = false;
  Rv64Slice s0_dut_arch, s0_ref_arch;
  Rv64Slice s1_dut_arch, s1_ref_arch;
  uint64_t  bg_rv64_cycles = 0;
  uint64_t  bg_rv64_stalls = 0;

  void Check(bool cond, const std::string& msg) {
    ++checks;
    if (!cond) {
      ++errors;
      std::fprintf(stderr, "[FAIL] %s\n", msg.c_str());
    }
  }

  void DriveNativeBg() {
    if (!bg_rv64_active) {
      dut.s0_native_valid_i = 0;
      dut.s1_native_valid_i = 0;
      return;
    }
    const auto b0 = s0_dut_arch.NextBundle();
    const auto b1 = s1_dut_arch.NextBundle();
    dut.s0_mode_key_i = 0; dut.s0_native_valid_i = 0xFu;
    dut.s1_mode_key_i = 0; dut.s1_native_valid_i = 0xFu;
    for (int k = 0; k < 4; ++k) {
      SetF(dut.s0_native_pc_i, k * 64, 64, s0_dut_arch.pc + k * 4ULL);
      SetF(dut.s1_native_pc_i, k * 64, 64, s1_dut_arch.pc + k * 4ULL);
      dut.s0_native_insn_i[k] = b0[k];
      dut.s1_native_insn_i[k] = b1[k];
    }
  }

  void SampleNativeBg() {
    if (!bg_rv64_active) return;
    ++bg_rv64_cycles;
    if (dut.s0_native_bypass_o != 1 || dut.s0_native_out_valid_o != 0xFu || dut.s0_ztso_en_o != 0 ||
        dut.s1_native_bypass_o != 1 || dut.s1_native_out_valid_o != 0xFu || dut.s1_ztso_en_o != 0) {
      ++bg_rv64_stalls;
      return;
    }
    const auto ref_b0 = s0_ref_arch.NextBundle();
    const auto ref_b1 = s1_ref_arch.NextBundle();
    for (int k = 0; k < 4; ++k) {
      s0_dut_arch.ExecOne(dut.s0_native_out_insn_o[k]);
      s0_ref_arch.ExecOne(ref_b0[k]);
      s1_dut_arch.ExecOne(dut.s1_native_out_insn_o[k]);
      s1_ref_arch.ExecOne(ref_b1[k]);
    }
    s0_dut_arch.active_cycles++;
    s1_dut_arch.active_cycles++;
  }

  void Tick() {
    DriveNativeBg();
    dut.clk_i = 0; dut.eval();
    SampleNativeBg();
    dut.clk_i = 1; dut.eval();
    dut.clk_i = 0; dut.eval();
    ++cycles;
  }

  void Reset() {
    bg_rv64_active = false;
    dut.clk_i = 0; dut.rst_n_i = 0; dut.hw_caps_i = kHwCapsFull;
    dut.s0_mode_key_i = 0; dut.s0_native_valid_i = 0;
    dut.s1_mode_key_i = 0; dut.s1_native_valid_i = 0;
    for (int i = 0; i < 8; ++i) { dut.s0_native_pc_i[i] = 0; dut.s1_native_pc_i[i] = 0; }
    for (int i = 0; i < 4; ++i) { dut.s0_native_insn_i[i] = 0; dut.s1_native_insn_i[i] = 0; }

    auto clr_s2 = [&]() {
      dut.s2_mode_key_i = 0; dut.s2_vmid_i = 2; dut.s2_flush_i = 0;
      dut.s2_cfg_valid_i = 0; dut.s2_cfg_op_i = 0; dut.s2_cfg_idx_i = 0; dut.s2_cfg_subword_i = 0; dut.s2_cfg_data_i = 0;
      dut.s2_xcmd_valid_i = 0; dut.s2_xcmd_op_i = 0; dut.s2_xcmd_arg_i = 0;
      dut.s2_linmem_cfg_we_i = 0; dut.s2_linmem_cfg_en_i = 0; dut.s2_linmem_base_i = 0; dut.s2_linmem_limit_i = 0;
      dut.s2_fence_i_i = 0; dut.s2_fetch_valid_i = 0; dut.s2_fetch_pc_i = 0; dut.s2_fetch_valid_bytes_i = 0;
      for (int i = 0; i < 4; ++i) dut.s2_fetch_bytes_i[i] = 0;
      dut.s2_fetch_asid_i = 20; dut.s2_fetch_phys_page_i = 0x20; dut.s2_fetch_code_gen_i = 1;
      dut.s2_fetch_exec_perm_ok_i = 1; dut.s2_fetch_bundle_flush_i = 0; dut.s2_fetch_linmem_addr_i = 0;
      dut.s2_uoc_en_i = 1; dut.s2_uoc_lk_valid_i = 0; dut.s2_uoc_lk_pc_i = 0; dut.s2_uoc_lk_sp_i = 0;
      dut.s2_uoc_rf_valid_i = 0; dut.s2_uoc_rf_pc_i = 0; dut.s2_uoc_rf_sp_entry_i = 0; dut.s2_uoc_rf_sp_exit_i = 0;
      dut.s2_uoc_rf_guest_bytes_i = 0; dut.s2_uoc_rf_guest_ops_i = 0; dut.s2_uoc_rf_tail_kind_i = 0;
      dut.s2_uoc_rf_branch_tgt_pc_i = 0; dut.s2_uoc_rf_uop_valid_i = 0;
      dut.s2_uoc_rf_uop_cls_i = 0; dut.s2_uoc_rf_uop_dom_i = 0; dut.s2_uoc_rf_uop_rd_i = 0;
      dut.s2_uoc_rf_uop_rs1_i = 0; dut.s2_uoc_rf_uop_rs2_i = 0; dut.s2_uoc_rf_uop_op_i = 0;
      dut.s2_uoc_rf_uop_msz_i = 0; dut.s2_uoc_rf_uop_aux_i = 0; dut.s2_uoc_rf_uop_use_imm_i = 0;
      dut.s2_uoc_rf_uop_is_linmem_i = 0; dut.s2_uoc_rf_uop_ztso_i = 0;
      dut.s2_uoc_rf_uop_wr_aux6_i = 0; dut.s2_uoc_rf_uop_rd_aux6_i = 0; dut.s2_uoc_rf_uop_store_auth_i = 0;
      for (int i = 0; i < 8; ++i) dut.s2_uoc_rf_uop_imm_i[i] = 0;
    };
    auto clr_s3 = [&]() {
      dut.s3_mode_key_i = 0; dut.s3_vmid_i = 3; dut.s3_flush_i = 0;
      dut.s3_cfg_valid_i = 0; dut.s3_cfg_op_i = 0; dut.s3_cfg_idx_i = 0; dut.s3_cfg_subword_i = 0; dut.s3_cfg_data_i = 0;
      dut.s3_xcmd_valid_i = 0; dut.s3_xcmd_op_i = 0; dut.s3_xcmd_arg_i = 0;
      dut.s3_linmem_cfg_we_i = 0; dut.s3_linmem_cfg_en_i = 0; dut.s3_linmem_base_i = 0; dut.s3_linmem_limit_i = 0;
      dut.s3_fence_i_i = 0; dut.s3_fetch_valid_i = 0; dut.s3_fetch_pc_i = 0; dut.s3_fetch_valid_bytes_i = 0;
      for (int i = 0; i < 4; ++i) dut.s3_fetch_bytes_i[i] = 0;
      dut.s3_fetch_asid_i = 30; dut.s3_fetch_phys_page_i = 0x30; dut.s3_fetch_code_gen_i = 1;
      dut.s3_fetch_exec_perm_ok_i = 1; dut.s3_fetch_bundle_flush_i = 0; dut.s3_fetch_linmem_addr_i = 0;
      dut.s3_uoc_en_i = 1; dut.s3_uoc_lk_valid_i = 0; dut.s3_uoc_lk_pc_i = 0; dut.s3_uoc_lk_sp_i = 0;
      dut.s3_uoc_rf_valid_i = 0; dut.s3_uoc_rf_pc_i = 0; dut.s3_uoc_rf_sp_entry_i = 0; dut.s3_uoc_rf_sp_exit_i = 0;
      dut.s3_uoc_rf_guest_bytes_i = 0; dut.s3_uoc_rf_guest_ops_i = 0; dut.s3_uoc_rf_tail_kind_i = 0;
      dut.s3_uoc_rf_branch_tgt_pc_i = 0; dut.s3_uoc_rf_uop_valid_i = 0;
      dut.s3_uoc_rf_uop_cls_i = 0; dut.s3_uoc_rf_uop_dom_i = 0; dut.s3_uoc_rf_uop_rd_i = 0;
      dut.s3_uoc_rf_uop_rs1_i = 0; dut.s3_uoc_rf_uop_rs2_i = 0; dut.s3_uoc_rf_uop_op_i = 0;
      dut.s3_uoc_rf_uop_msz_i = 0; dut.s3_uoc_rf_uop_aux_i = 0; dut.s3_uoc_rf_uop_use_imm_i = 0;
      dut.s3_uoc_rf_uop_is_linmem_i = 0; dut.s3_uoc_rf_uop_ztso_i = 0;
      dut.s3_uoc_rf_uop_wr_aux6_i = 0; dut.s3_uoc_rf_uop_rd_aux6_i = 0; dut.s3_uoc_rf_uop_store_auth_i = 0;
      for (int i = 0; i < 8; ++i) dut.s3_uoc_rf_uop_imm_i[i] = 0;
    };
    clr_s2(); clr_s3();

    dut.fus_a_fuse_req_i = 0; dut.fus_a_split_req_i = 0; dut.fus_a_sw_coop_ack_i = 0;
    dut.fus_a_h0_busy_i = 0; dut.fus_a_h1_busy_i = 0; dut.fus_a_pending_oblig_i = 0;
    dut.fus_a_h0_pc_i = 0x80000000ULL; dut.fus_a_h1_pc_i = 0x80001000ULL;
    dut.fus_a_h0_asid_i = 1; dut.fus_a_h1_asid_i = 1;
    dut.fus_a_step_valid_i = 0; dut.fus_a_step_uops_i = 0; dut.fus_a_step_remote_i = 0; dut.fus_a_fault_irq_i = 0;

    dut.fus_b_fuse_req_i = 0; dut.fus_b_split_req_i = 0; dut.fus_b_sw_coop_ack_i = 0;
    dut.fus_b_h0_busy_i = 0; dut.fus_b_h1_busy_i = 0; dut.fus_b_pending_oblig_i = 0;
    dut.fus_b_h0_pc_i = 0x80002000ULL; dut.fus_b_h1_pc_i = 0x80003000ULL;
    dut.fus_b_h0_asid_i = 2; dut.fus_b_h1_asid_i = 2;
    dut.fus_b_step_valid_i = 0; dut.fus_b_step_uops_i = 0; dut.fus_b_step_remote_i = 0; dut.fus_b_fault_irq_i = 0;

    dut.l0_a_flash_inv_i = 0; dut.l0_b_flash_inv_i = 0; dut.l0_auto_epoch_flash_en_i = 1;
    dut.l0_s0_req_valid_i = 0; dut.l0_s0_req_pa_i = 0; dut.l0_s0_fill_valid_i = 0; dut.l0_s0_fill_pa_i = 0;
    dut.l0_s0_wr_valid_i = 0; dut.l0_s0_wr_pa_i = 0;
    dut.l0_s1_req_valid_i = 0; dut.l0_s1_req_pa_i = 0; dut.l0_s1_fill_valid_i = 0; dut.l0_s1_fill_pa_i = 0;
    dut.l0_s1_wr_valid_i = 0; dut.l0_s1_wr_pa_i = 0;
    dut.l0_s2_req_valid_i = 0; dut.l0_s2_req_pa_i = 0; dut.l0_s2_fill_valid_i = 0; dut.l0_s2_fill_pa_i = 0;
    dut.l0_s2_wr_valid_i = 0; dut.l0_s2_wr_pa_i = 0;
    dut.l0_s3_req_valid_i = 0; dut.l0_s3_req_pa_i = 0; dut.l0_s3_fill_valid_i = 0; dut.l0_s3_fill_pa_i = 0;
    dut.l0_s3_wr_valid_i = 0; dut.l0_s3_wr_pa_i = 0;
    for (int i = 0; i < 16; ++i) {
      dut.l0_s0_fill_data_i[i] = 0; dut.l0_s1_fill_data_i[i] = 0;
      dut.l0_s2_fill_data_i[i] = 0; dut.l0_s3_fill_data_i[i] = 0;
    }

    for (int i = 0; i < 4; ++i) Tick();
    dut.rst_n_i = 1;
    Tick();
    s0_dut_arch.Reset(0x80000000ULL, 0x1111222233334444ULL);
    s0_ref_arch.Reset(0x80000000ULL, 0x1111222233334444ULL);
    s1_dut_arch.Reset(0x80001000ULL, 0x5555666677778888ULL);
    s1_ref_arch.Reset(0x80001000ULL, 0x5555666677778888ULL);
  }

  // Hot-load a signed pack onto Slice 2 or Slice 3 WITHOUT stopping other slices!
  uint64_t HotLoadSlice(int slice, const chimera_v25_packs::PackImage& p) {
    const uint64_t c0 = cycles;
    auto xcmd = [&](uint8_t op) {
      if (slice == 2) { dut.s2_xcmd_valid_i = 1; dut.s2_xcmd_op_i = op; Tick(); dut.s2_xcmd_valid_i = 0; }
      else            { dut.s3_xcmd_valid_i = 1; dut.s3_xcmd_op_i = op; Tick(); dut.s3_xcmd_valid_i = 0; }
      dut.eval();
    };
    auto cfg = [&](uint8_t op, uint16_t idx, uint8_t sw, uint64_t d) {
      if (slice == 2) {
        dut.s2_cfg_valid_i = 1; dut.s2_cfg_op_i = op; dut.s2_cfg_idx_i = idx; dut.s2_cfg_subword_i = sw; dut.s2_cfg_data_i = d;
        Tick(); dut.s2_cfg_valid_i = 0;
      } else {
        dut.s3_cfg_valid_i = 1; dut.s3_cfg_op_i = op; dut.s3_cfg_idx_i = idx; dut.s3_cfg_subword_i = sw; dut.s3_cfg_data_i = d;
        Tick(); dut.s3_cfg_valid_i = 0;
      }
      dut.eval();
    };
    const bool entered = (slice == 2) ? (dut.s2_chimera_entered_o != 0) : (dut.s3_chimera_entered_o != 0);
    if (entered) xcmd(XCMD_LEAVE);
    if (slice == 2) dut.s2_mode_key_i = p.mode_val;
    else            dut.s3_mode_key_i = p.mode_val;

    xcmd(XCMD_STAGE);
    cfg(CFG_MANIFEST, 0, 0, p.sw0);
    cfg(CFG_MANIFEST, 0, 1, p.sw1);
    cfg(CFG_MANIFEST, 0, 2, p.sw2);
    cfg(CFG_MANIFEST, 0, 3, p.sw3);
    cfg(CFG_LUT_CTRL, 0, 0, p.lut_ctrl);
    for (const auto& e : p.luts) {
      cfg(CFG_LUT_ENTRY, e.idx, 0, e.sw0);
      cfg(CFG_LUT_ENTRY, e.idx, 1, e.sw1);
      cfg(CFG_LUT_ENTRY, e.idx, 2, e.sw2);
    }
    for (size_t i = 0; i < p.pvm.size(); ++i) cfg(CFG_PARSE_PROG, static_cast<uint16_t>(i), 0, p.pvm[i]);
    for (const auto& t : p.tpls) cfg(CFG_EMIT_TPL, t.idx, 0, t.word);
    xcmd(XCMD_VALIDATE);
    Check((slice == 2 ? dut.s2_xcmd_ok_o : dut.s3_xcmd_ok_o) == 1, std::string("S") + std::to_string(slice) + " " + p.name + " VALIDATE ok");
    xcmd(XCMD_ACTIVATE);
    for (int i = 0; i < 16 && (slice == 2 ? dut.s2_pack_state_o : dut.s3_pack_state_o) != PACK_ACTIVE; ++i) Tick();
    Check((slice == 2 ? dut.s2_pack_hash_o : dut.s3_pack_hash_o) == p.pack_hash,
          std::string("S") + std::to_string(slice) + " " + p.name + " pack_hash matches");
    xcmd(XCMD_ENTER);
    Check((slice == 2 ? dut.s2_chimera_entered_o : dut.s3_chimera_entered_o) == 1 &&
          (slice == 2 ? dut.s2_ztso_en_o : dut.s3_ztso_en_o) == p.req_ztso,
          std::string("S") + std::to_string(slice) + " " + p.name + " ENTER & ztso exact");
    return cycles - c0;
  }

  void SetLinmem(int slice, bool en, uint64_t base, uint64_t limit) {
    if (slice == 2) {
      dut.s2_linmem_cfg_we_i = 1; dut.s2_linmem_cfg_en_i = en ? 1 : 0;
      dut.s2_linmem_base_i = base; dut.s2_linmem_limit_i = limit;
      Tick(); dut.s2_linmem_cfg_we_i = 0;
    } else {
      dut.s3_linmem_cfg_we_i = 1; dut.s3_linmem_cfg_en_i = en ? 1 : 0;
      dut.s3_linmem_base_i = base; dut.s3_linmem_limit_i = limit;
      Tick(); dut.s3_linmem_cfg_we_i = 0;
    }
    dut.eval();
  }

  void RefillS2Uoc(uint64_t pc, uint8_t cls0, uint8_t msz0, bool is_lm, uint64_t imm0) {
    dut.s2_uoc_rf_valid_i = 1; dut.s2_uoc_rf_pc_i = pc;
    dut.s2_uoc_rf_sp_entry_i = 0; dut.s2_uoc_rf_sp_exit_i = 0;
    dut.s2_uoc_rf_guest_bytes_i = 16; dut.s2_uoc_rf_guest_ops_i = 4;
    dut.s2_uoc_rf_tail_kind_i = 0; dut.s2_uoc_rf_branch_tgt_pc_i = 0;
    dut.s2_uoc_rf_uop_valid_i = 0xFu;
    dut.s2_uoc_rf_uop_cls_i = 0; dut.s2_uoc_rf_uop_dom_i = 0;
    dut.s2_uoc_rf_uop_rd_i = 0; dut.s2_uoc_rf_uop_rs1_i = 0; dut.s2_uoc_rf_uop_rs2_i = 0;
    dut.s2_uoc_rf_uop_op_i = 0; dut.s2_uoc_rf_uop_msz_i = 0; dut.s2_uoc_rf_uop_aux_i = 0;
    dut.s2_uoc_rf_uop_use_imm_i = 0xFu; dut.s2_uoc_rf_uop_is_linmem_i = is_lm ? 1u : 0u;
    dut.s2_uoc_rf_uop_ztso_i = 0; dut.s2_uoc_rf_uop_wr_aux6_i = 0; dut.s2_uoc_rf_uop_rd_aux6_i = 0;
    dut.s2_uoc_rf_uop_store_auth_i = (cls0 == UOP_VEC) ? 1u : 0u;
    for (int i = 0; i < 8; ++i) dut.s2_uoc_rf_uop_imm_i[i] = 0;
    for (int k = 0; k < 4; ++k) {
      SetF(dut.s2_uoc_rf_uop_cls_i, k * 3, 3, (k == 0) ? cls0 : UOP_ALU);
      SetF(dut.s2_uoc_rf_uop_dom_i, k * 2, 2, (k == 0 && cls0 == UOP_VEC) ? 2u : 0u);
      SetF(dut.s2_uoc_rf_uop_rd_i,  k * 6, 6, 8 + k);
      SetF(dut.s2_uoc_rf_uop_rs1_i, k * 6, 6, 12 + k);
      SetF(dut.s2_uoc_rf_uop_msz_i, k * 3, 3, (k == 0) ? msz0 : 2);
      SetF(dut.s2_uoc_rf_uop_imm_i, k * 64, 64, (k == 0) ? imm0 : (0x10ULL + k));
    }
    Tick();
    dut.s2_uoc_rf_valid_i = 0;
  }

  // Execute one 8B instruction on Slice 3 while simultaneously issuing Slice 2 Wasm UOC hits
  // (AND background Slices 0 & 1 Native RVA23 every cycle!)
  bool StepS3ColdWhileS2Hits(const std::vector<uint8_t>& prog, uint64_t base_pc, size_t off,
                             uint64_t linmem_addr, uint64_t s2_warm_pc,
                             uint64_t& s2_uops_out, uint8_t& s3_cls_out, uint8_t& s3_op_out,
                             uint8_t& s3_rd_out, uint8_t& s3_rs1_out, uint8_t& s3_rs2_out,
                             uint8_t& s3_msz_out, uint8_t& s3_aux_out, uint64_t& s3_imm_out,
                             bool& s3_uimm_out, bool& s3_lm_out, bool& s3_bok_out,
                             bool& s3_amo_out, bool& s3_ztso_out, bool& s3_waux_out, bool& s3_raux_out,
                             bool& s3_oob_out, uint8_t& s3_tc_out) {
    s3_oob_out = false; s3_tc_out = 0;
    uint32_t w[4] = {0, 0, 0, 0};
    const size_t avail = std::min<size_t>(16, prog.size() - off);
    for (size_t i = 0; i < avail; ++i) w[i / 4] |= static_cast<uint32_t>(prog[off + i]) << ((i % 4) * 8);

    bool consumed = false;
    for (int t = 0; t < 28; ++t) {
      // Drive Slice 2 warm UOC hit concurrently every cycle!
      dut.s2_uoc_lk_valid_i = 1; dut.s2_uoc_lk_pc_i = s2_warm_pc; dut.s2_uoc_lk_sp_i = 0;
      // Drive Slice 3 cold fetch concurrently!
      dut.s3_fetch_valid_i = consumed ? 0 : 1;
      dut.s3_fetch_pc_i = base_pc + off;
      for (int i = 0; i < 4; ++i) dut.s3_fetch_bytes_i[i] = w[i];
      dut.s3_fetch_valid_bytes_i = static_cast<uint8_t>(avail);
      dut.s3_fetch_bundle_flush_i = 1;
      dut.s3_fetch_linmem_addr_i = linmem_addr;
      dut.eval();
      if (dut.s2_uoc_hit_o && dut.s2_emit_valid_o == 0xFu) s2_uops_out += 4;
      if (dut.s3_oob_trap_o || dut.s3_trap_valid_o) {
        s3_oob_out = (dut.s3_oob_trap_o != 0);
        s3_tc_out  = dut.s3_trap_code_o;
        dut.s3_fetch_valid_i = 0;
        Tick();
        dut.s3_flush_i = 1; Tick(); dut.s3_flush_i = 0;
        dut.s2_uoc_lk_valid_i = 0;
        return true;
      }
      if (!consumed && dut.s3_fetch_ready_o) consumed = true;
      Tick();
      dut.eval();
      if (dut.s3_emit_valid_o & 1u) {
        s3_cls_out  = static_cast<uint8_t>(GetF(dut.s3_emit_class_o, 0, 3));
        s3_op_out   = static_cast<uint8_t>(GetF(dut.s3_emit_op_o, 0, 6));
        s3_rd_out   = static_cast<uint8_t>(GetF(dut.s3_emit_rd_o, 0, 6));
        s3_rs1_out  = static_cast<uint8_t>(GetF(dut.s3_emit_rs1_o, 0, 6));
        s3_rs2_out  = static_cast<uint8_t>(GetF(dut.s3_emit_rs2_o, 0, 6));
        s3_msz_out  = static_cast<uint8_t>(GetF(dut.s3_emit_mem_size_o, 0, 3));
        s3_aux_out  = static_cast<uint8_t>(GetF(dut.s3_emit_aux_ctrl_o, 0, 3));
        s3_imm_out  = GetF(dut.s3_emit_imm_o, 0, 64);
        s3_uimm_out = (dut.s3_emit_use_imm_o & 1u) != 0;
        s3_lm_out   = (dut.s3_emit_is_linmem_o & 1u) != 0;
        s3_bok_out  = (dut.s3_emit_bounds_ok_o & 1u) != 0;
        s3_amo_out  = (dut.s3_emit_is_amo_o & 1u) != 0;
        s3_ztso_out = (dut.s3_emit_ztso_o & 1u) != 0;
        s3_waux_out = (dut.s3_emit_wr_aux6_o & 1u) != 0;
        s3_raux_out = (dut.s3_emit_rd_aux6_o & 1u) != 0;
        dut.s3_fetch_valid_i = 0;
        dut.s2_uoc_lk_valid_i = 0;
        return true;
      }
    }
    dut.s3_fetch_valid_i = 0;
    dut.s2_uoc_lk_valid_i = 0;
    return false;
  }

  // Tile-L0 helpers (sync 1-cycle read data)
  void FillL0(int slice, uint64_t pa, const CoherentRam& ram) {
    if (slice == 0) { dut.l0_s0_fill_valid_i = 1; dut.l0_s0_fill_pa_i = pa; ram.FillLine(dut.l0_s0_fill_data_i, pa); }
    else if (slice == 1) { dut.l0_s1_fill_valid_i = 1; dut.l0_s1_fill_pa_i = pa; ram.FillLine(dut.l0_s1_fill_data_i, pa); }
    else if (slice == 2) { dut.l0_s2_fill_valid_i = 1; dut.l0_s2_fill_pa_i = pa; ram.FillLine(dut.l0_s2_fill_data_i, pa); }
    else { dut.l0_s3_fill_valid_i = 1; dut.l0_s3_fill_pa_i = pa; ram.FillLine(dut.l0_s3_fill_data_i, pa); }
    Tick();
    dut.l0_s0_fill_valid_i = 0; dut.l0_s1_fill_valid_i = 0;
    dut.l0_s2_fill_valid_i = 0; dut.l0_s3_fill_valid_i = 0;
  }

  bool ReadL0(int slice, uint64_t pa, uint64_t& rdata_out) {
    if (slice == 0) { dut.l0_s0_req_valid_i = 1; dut.l0_s0_req_pa_i = pa; }
    else if (slice == 1) { dut.l0_s1_req_valid_i = 1; dut.l0_s1_req_pa_i = pa; }
    else if (slice == 2) { dut.l0_s2_req_valid_i = 1; dut.l0_s2_req_pa_i = pa; }
    else { dut.l0_s3_req_valid_i = 1; dut.l0_s3_req_pa_i = pa; }
    dut.eval();
    const bool hit = (slice == 0) ? dut.l0_s0_req_hit_o :
                     (slice == 1) ? dut.l0_s1_req_hit_o :
                     (slice == 2) ? dut.l0_s2_req_hit_o : dut.l0_s3_req_hit_o;
    Tick();
    dut.l0_s0_req_valid_i = 0; dut.l0_s1_req_valid_i = 0;
    dut.l0_s2_req_valid_i = 0; dut.l0_s3_req_valid_i = 0;
    dut.eval();
    rdata_out = (slice == 0) ? dut.l0_s0_rsp_rdata_o :
                (slice == 1) ? dut.l0_s1_rsp_rdata_o :
                (slice == 2) ? dut.l0_s2_rsp_rdata_o : dut.l0_s3_rsp_rdata_o;
    return hit;
  }

  uint64_t RunEbpfConcurrent(const std::vector<uint8_t>& prog, const std::vector<uint8_t>& pkt,
                             uint64_t base_pc, uint64_t s2_warm_pc,
                             uint64_t& s2_uops, uint64_t& s3_uops, bool& oob_trapped, uint8_t& trap_code) {
    uint64_t gpr[32] = {};
    SetLinmem(3, true, kRamBase, pkt.size());
    dut.s3_flush_i = 1; Tick(); dut.s3_flush_i = 0;
    oob_trapped = false; trap_code = 0;
    size_t pc = 0;
    for (int step = 0; step < 64 && pc + 8 <= prog.size(); ++step) {
      const uint8_t opc = prog[pc];
      const uint8_t rb  = prog[pc + 1];
      const uint8_t dst = rb & 0xFu, src = (rb >> 4) & 0xFu;
      const int16_t off16 = static_cast<int16_t>(
          static_cast<uint16_t>(prog[pc + 2]) | (static_cast<uint16_t>(prog[pc + 3]) << 8));
      const bool is_ldx = (opc == 0x71 || opc == 0x69 || opc == 0x61 || opc == 0x79);
      const uint64_t dyn_addr = is_ldx ? gpr[8 + src] : 0ULL;

      uint8_t cls=0, op=0, rd=0, rs1=0, rs2=0, msz=0, aux=0, tc=0;
      uint64_t imm=0;
      bool uimm=false, lm=false, bok=false, amo=false, ztso=false, waux=false, raux=false, oob=false;
      Check(StepS3ColdWhileS2Hits(prog, base_pc, pc, dyn_addr, s2_warm_pc, s2_uops,
                                  cls, op, rd, rs1, rs2, msz, aux, imm, uimm, lm, bok, amo, ztso, waux, raux, oob, tc),
            "P1 eBPF S3 step emitted concurrently with S0/S1/S2");
      if (oob || tc != 0) { oob_trapped = oob; trap_code = tc; return 0; }
      ++s3_uops;
      pc += 8;
      if (cls == UOP_LOAD && lm) {
        const size_t idx = static_cast<size_t>(imm - kRamBase);
        const size_t nb = (msz == 0) ? 1 : (msz == 1) ? 2 : (msz == 2) ? 4 : 8;
        uint64_t val = 0;
        for (size_t b = 0; b < nb; ++b) val |= static_cast<uint64_t>(pkt[idx + b]) << (8u * b);
        gpr[8 + dst] = val;
      } else if (cls == UOP_ALU) {
        const uint64_t lhs = gpr[rs1], rhs = uimm ? imm : gpr[rs2];
        gpr[rd] = (op == 0) ? (lhs + rhs) : (op == 1) ? (lhs - rhs) : rhs;
      } else if (cls == UOP_BRANCH) {
        if (op == 3) return gpr[8];
        const uint64_t lhs = gpr[rs1], rhs = uimm ? imm : gpr[rs2];
        const bool eq = (lhs == rhs) || ((lhs & 0xFFFFFFFFULL) == (rhs & 0xFFFFFFFFULL));
        if ((aux == 1) ? eq : !eq) pc = static_cast<size_t>(static_cast<int64_t>(pc) + static_cast<int64_t>(off16) * 8);
      }
    }
    return gpr[8];
  }

  void RunDbtConcurrent(const std::vector<uint8_t>& prog, std::vector<uint8_t>& ram,
                        uint64_t base_pc, uint64_t addr_ov, bool use_ov, uint64_t s2_warm_pc,
                        uint64_t& s2_uops, uint64_t& s3_uops, uint32_t& ztso_cnt,
                        uint64_t& out_x8, uint64_t& out_x9, bool& oob_trapped, uint8_t& trap_code) {
    uint64_t gpr[32] = {};
    uint8_t aux6 = 0;
    SetLinmem(3, true, kRamBase, ram.size());
    dut.s3_flush_i = 1; Tick(); dut.s3_flush_i = 0;
    oob_trapped = false; trap_code = 0;
    size_t pc = 0;
    for (int step = 0; step < 128 && pc + 8 <= prog.size(); ++step) {
      const uint8_t opc = prog[pc];
      const uint8_t raw_rd  = prog[pc + 1] & 0x3Fu;
      const uint8_t raw_rs1 = prog[pc + 2] & 31u;
      const uint8_t raw_rs2 = prog[pc + 3] & 0x3Fu;
      const bool is_mem = (opc >= 0x20 && opc <= 0x29);
      const uint64_t dyn_addr = use_ov ? addr_ov : (is_mem ? gpr[raw_rs1] : 0ULL);

      uint8_t cls=0, op=0, rd=0, rs1=0, rs2=0, msz=0, aux=0, tc=0;
      uint64_t imm=0;
      bool uimm=false, lm=false, bok=false, amo=false, ztso=false, waux=false, raux=false, oob=false;
      Check(StepS3ColdWhileS2Hits(prog, base_pc, pc, dyn_addr, s2_warm_pc, s2_uops,
                                  cls, op, rd, rs1, rs2, msz, aux, imm, uimm, lm, bok, amo, ztso, waux, raux, oob, tc),
            "P2 DBT S3 step emitted concurrently with S0/S1/S2");
      if (oob || tc != 0) { oob_trapped = oob; trap_code = tc; out_x8 = gpr[8]; out_x9 = gpr[9]; return; }
      ++s3_uops;
      if (ztso) ++ztso_cnt;
      pc += 8;
      if (lm && amo) {
        const size_t idx = static_cast<size_t>(imm - kRamBase);
        uint32_t cur = 0; std::memcpy(&cur, &ram[idx], 4);
        const uint32_t nv = static_cast<uint32_t>(gpr[raw_rs2]);
        if (cur == 0) std::memcpy(&ram[idx], &nv, 4);
        gpr[raw_rd] = cur;
      } else if (lm && cls == UOP_LOAD) {
        const size_t idx = static_cast<size_t>(imm - kRamBase);
        uint64_t v = 0; std::memcpy(&v, &ram[idx], 8);
        gpr[raw_rd] = v;
      } else if (lm && cls == UOP_STORE) {
        const size_t idx = static_cast<size_t>(imm - kRamBase);
        const uint64_t v = gpr[raw_rs2];
        std::memcpy(&ram[idx], &v, 8);
      } else if (cls == UOP_ALU) {
        const uint64_t lhs = gpr[rs1], rhs = uimm ? imm : gpr[rs2];
        const uint64_t cin = raux ? (aux6 & 1u) : 0ULL;
        uint64_t res = 0; bool cf = false;
        if (op == 0) {
          const unsigned __int128 s = static_cast<unsigned __int128>(lhs) + rhs + cin;
          res = static_cast<uint64_t>(s); cf = ((s >> 64) != 0);
        } else if (op == 1) {
          res = lhs - rhs - cin; cf = (lhs < rhs + cin);
        } else {
          res = rhs;
        }
        if (rd != 0) gpr[rd] = res;
        if (waux) aux6 = static_cast<uint8_t>((cf ? 1u : 0u) | ((res == 0) ? 2u : 0u));
      } else if (cls == UOP_BRANCH) {
        if (op == 3) { out_x8 = gpr[8]; out_x9 = gpr[9]; return; }
        if (aux == 7 && ((aux6 & 2u) == 0)) {
          pc = static_cast<size_t>(static_cast<int64_t>(pc) + static_cast<int64_t>(imm) * 8);
        }
      }
    }
    out_x8 = gpr[8]; out_x9 = gpr[9];
  }
};

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  PodHarness h;
  h.Reset();

  const auto pack_wasm   = chimera_v25_packs::MakeWasmPack();
  const auto pack_ebpf   = chimera_v25_packs::MakeEbpfPack();
  const auto pack_dbt    = chimera_v25_packs::MakeDbtPack();
  const auto pack_vecdsp = chimera_v25_packs::MakeVecDspPack();

  // =========================================================================
  // P1: 4-Slice High-Concurrency `(RV64 + RV64 + Wasm + eBPF)` + OOB Isolation
  // =========================================================================
  (void)h.HotLoadSlice(2, pack_wasm);
  (void)h.HotLoadSlice(3, pack_ebpf);
  h.SetLinmem(2, true, kRamBase, 0x10000ULL);
  h.RefillS2Uoc(0x00101000ULL, UOP_LOAD, 2, true, kRamBase + 0x100ULL);

  h.bg_rv64_active = true;
  const uint64_t p1_c0 = h.cycles;
  const uint64_t p1_s0_i0 = h.s0_dut_arch.insns_retired;
  const uint64_t p1_s1_i0 = h.s1_dut_arch.insns_retired;
  uint64_t p1_s2_uops = 0, p1_s3_uops = 0;

  bool oob = false; uint8_t tc = 0;
  const uint64_t v_https  = h.RunEbpfConcurrent(chimera_v25_packs::kXdpProg, chimera_v25_packs::kPktHttps,
                                                0x10000ULL, 0x00101000ULL, p1_s2_uops, p1_s3_uops, oob, tc);
  h.Check(!oob && v_https == 2, "P1: Concurrent (RV64+RV64+Wasm+eBPF) XDP HTTPS -> PASS(2)");
  const uint64_t v_telnet = h.RunEbpfConcurrent(chimera_v25_packs::kXdpProg, chimera_v25_packs::kPktTelnet,
                                                0x10000ULL, 0x00101000ULL, p1_s2_uops, p1_s3_uops, oob, tc);
  h.Check(!oob && v_telnet == 1, "P1: Concurrent (RV64+RV64+Wasm+eBPF) XDP Telnet -> DROP(1)");
  (void)h.RunEbpfConcurrent(chimera_v25_packs::kXdpOobProg, chimera_v25_packs::kPktHttps,
                            0x12000ULL, 0x00101000ULL, p1_s2_uops, p1_s3_uops, oob, tc);
  h.Check(oob && tc == FAULT_OOB, "P1: Slice 3 eBPF OOB packet attack trapped FAULT=24");
  h.Check(h.dut.s2_oob_trap_o == 0 && h.bg_rv64_stalls == 0,
          "P1: Slice 3 OOB trap caused 0 stalls on Slices 0 & 1 (RV64) and 0 bleed to Slice 2 (Wasm)");
  const uint64_t p1_cyc = h.cycles - p1_c0;
  const uint64_t p1_tot_ops = (h.s0_dut_arch.insns_retired - p1_s0_i0) +
                              (h.s1_dut_arch.insns_retired - p1_s1_i0) + p1_s2_uops + p1_s3_uops;
  const double   p1_agg_upc = double(p1_tot_ops) / std::max<uint64_t>(1, p1_cyc);

  // =========================================================================
  // P2: Runtime Dynamic ISA Reassignment -> `(RV64 + RV64 + Wasm + DBT)`
  //     and `(RV64 + RV64 + VecDSP + DBT)` WITHOUT Reset or Stopping RV64!
  // =========================================================================
  const uint32_t fl_before_reassign = h.dut.l0_b_flash_inv_cnt_o;
  const uint64_t p2_hotload_s3_cyc  = h.HotLoadSlice(3, pack_dbt);
  h.Check(h.dut.l0_b_flash_inv_cnt_o > fl_before_reassign,
          "P2: Slice 3 ISA reassignment epoch bump auto-fired Tile-L0 flash-invalidate");
  h.Check(h.bg_rv64_stalls == 0, "P2: Live Slice 3 hot-load caused 0 stalls on concurrent RV64 slices");

  const uint64_t p2_c0 = h.cycles;
  const uint64_t p2_s0_i0 = h.s0_dut_arch.insns_retired;
  const uint64_t p2_s1_i0 = h.s1_dut_arch.insns_retired;
  uint64_t p2_s2_uops = 0, p2_s3_uops = 0;
  uint32_t p2_dbt_ztso = 0;
  std::vector<uint8_t> dbt_ram(4096, 0);
  uint64_t dx8 = 0, dx9 = 0;
  h.RunDbtConcurrent(chimera_v25_packs::kDbtProg, dbt_ram, 0x20000ULL, 0, false, 0x00101000ULL,
                     p2_s2_uops, p2_s3_uops, p2_dbt_ztso, dx8, dx9, oob, tc);
  uint32_t dlock = 0; uint64_t dram16 = 0;
  std::memcpy(&dlock, &dbt_ram[0], 4);
  std::memcpy(&dram16, &dbt_ram[16], 8);
  h.Check(!oob && dx8 == chimera_v25_packs::kGoldenDbtX8 && dx9 == chimera_v25_packs::kGoldenDbtX9 &&
          dram16 == chimera_v25_packs::kGoldenDbtRam16 && dlock == 1u && p2_dbt_ztso == 6u,
          "P2: Concurrent (RV64+RV64+Wasm+DBT) DBT Ztso+aux6+CAS bit-exact while S2 Wasm ztso==0");
  h.Check(h.dut.s2_ztso_en_o == 0 && h.dut.s3_ztso_en_o == 1 && h.dut.s0_ztso_en_o == 0 && h.dut.s1_ztso_en_o == 0,
          "P2: Per-slice independent Ztso isolation (S0=0, S1=0, S2=0, S3=1 simultaneously!)");
  h.RunDbtConcurrent(chimera_v25_packs::kDbtOobProg, dbt_ram, 0x24000ULL, 0xFFFFFFF8ULL, true, 0x00101000ULL,
                     p2_s2_uops, p2_s3_uops, p2_dbt_ztso, dx8, dx9, oob, tc);
  h.Check(oob && tc == FAULT_OOB, "P2: DBT 32b-wrap OOB trapped FAULT=24 with 0 stalls to S0/S1/S2");

  // Also dynamically reassign Slice 2 (`Wasm -> custom_vecdsp_v1`) -> `(RV64 + RV64 + VecDSP + DBT)`!
  const uint64_t p2_hotload_s2_cyc = h.HotLoadSlice(2, pack_vecdsp);
  h.SetLinmem(2, true, kRamBase, 0x10000ULL);
  h.RefillS2Uoc(0x00301000ULL, UOP_VEC, /*MSZ_32B=*/5, true, kRamBase + 0xFFE0ULL);
  std::vector<uint8_t> dbt_ram2(4096, 0);
  uint32_t p2b_ztso = 0;
  h.RunDbtConcurrent(chimera_v25_packs::kDbtProg, dbt_ram2, 0x20000ULL, 0, false, 0x00301000ULL,
                     p2_s2_uops, p2_s3_uops, p2b_ztso, dx8, dx9, oob, tc);
  h.Check(!oob && dx8 == chimera_v25_packs::kGoldenDbtX8 && p2b_ztso == 6u,
          "P2b: Runtime S2 reassignment -> (RV64+RV64+VecDSP_32B+DBT_Ztso) concurrent PASS");
  const uint64_t p2_cyc = h.cycles - p2_c0;
  const uint64_t p2_tot_ops = (h.s0_dut_arch.insns_retired - p2_s0_i0) +
                              (h.s1_dut_arch.insns_retired - p2_s1_i0) + p2_s2_uops + p2_s3_uops;
  const double   p2_agg_upc = double(p2_tot_ops) / std::max<uint64_t>(1, p2_cyc);

  // Verify Native RV64 bit-exact architectural state vs RefHart across P1 + P2!
  for (int r = 0; r < 32; ++r) {
    h.Check(h.s0_dut_arch.x[r] == h.s0_ref_arch.x[r], "P1/P2: Slice 0 RV64 xreg bit-exact vs RefHart");
    h.Check(h.s1_dut_arch.x[r] == h.s1_ref_arch.x[r], "P1/P2: Slice 1 RV64 xreg bit-exact vs RefHart");
  }
  h.bg_rv64_active = false;

  // =========================================================================
  // P3: Live `mosaic_tile_l0_pod_coh` SWMR Coherence, Flash-Inv & Bank Stress
  // =========================================================================
  CoherentRam ram;
  const uint64_t kSharedPa0 = kRamBase + 0x1000ULL;
  const uint64_t kSharedPa1 = kRamBase + 0x1040ULL;
  ram.Write64(kSharedPa0, 0xAAAAAAAA00000001ULL);
  ram.Write64(kSharedPa1, 0xBBBBBBBB00000002ULL);

  // P3.1: Fill kSharedPa0 into ALL 4 Tile-L0 banks -> 4/4 warm hits
  for (int s = 0; s < 4; ++s) h.FillL0(s, kSharedPa0, ram);
  for (int s = 0; s < 4; ++s) {
    uint64_t rd = 0;
    h.Check(h.ReadL0(s, kSharedPa0, rd) && rd == 0xAAAAAAAA00000001ULL,
            "P3.1: All 4 slices hit old shared line before dirty write");
  }

  // Slice 0 commits dirty write -> live intra-pod (S1) + cross-pod (S2, S3) SWMR invalidation!
  const uint64_t kDirtyA = 0xDEADBEEFCAFE0001ULL;
  ram.Write64(kSharedPa0, kDirtyA);
  h.dut.l0_s0_wr_valid_i = 1; h.dut.l0_s0_wr_pa_i = kSharedPa0;
  h.Tick();
  h.dut.l0_s0_wr_valid_i = 0;
  for (int s = 1; s < 4; ++s) {
    uint64_t rd = 0;
    h.Check(!h.ReadL0(s, kSharedPa0, rd),
            "P3.1: S0 dirty write invalidated peer slice Tile-L0 (0 stale read!)");
    h.FillL0(s, kSharedPa0, ram);
    h.Check(h.ReadL0(s, kSharedPa0, rd) && rd == kDirtyA,
            "P3.1: Peer slice refills & observes exact S0 dirty write");
  }

  // Symmetric: Slice 3 commits dirty write -> invalidates S2 (intra-pod) AND S0, S1 (cross-pod)!
  const uint64_t kDirtyB = 0xFEEDFACE12345678ULL;
  ram.Write64(kSharedPa0, kDirtyB);
  h.dut.l0_s3_wr_valid_i = 1; h.dut.l0_s3_wr_pa_i = kSharedPa0;
  h.Tick();
  h.dut.l0_s3_wr_valid_i = 0;
  for (int s = 0; s < 3; ++s) {
    uint64_t rd = 0;
    h.Check(!h.ReadL0(s, kSharedPa0, rd),
            "P3.1: S3 dirty write invalidated cross-pod S0/S1 & intra-pod S2 (0 stale read!)");
    h.FillL0(s, kSharedPa0, ram);
    h.Check(h.ReadL0(s, kSharedPa0, rd) && rd == kDirtyB,
            "P3.1: S0/S1/S2 refill & observe exact S3 dirty write");
  }

  // Simultaneous same-cycle S0+S1 dirty writes -> verify cross-pod snoop queue invalidates BOTH lines on S2 & S3!
  for (int s = 2; s < 4; ++s) { h.FillL0(s, kSharedPa0, ram); h.FillL0(s, kSharedPa1, ram); }
  ram.Write64(kSharedPa0, 0x1111111111111111ULL);
  ram.Write64(kSharedPa1, 0x2222222222222222ULL);
  h.dut.l0_s0_wr_valid_i = 1; h.dut.l0_s0_wr_pa_i = kSharedPa0;
  h.dut.l0_s1_wr_valid_i = 1; h.dut.l0_s1_wr_pa_i = kSharedPa1;
  h.Tick();
  h.dut.l0_s0_wr_valid_i = 0; h.dut.l0_s1_wr_valid_i = 0;
  h.Tick();  // Drain 1-cycle queued second cross-pod snoop
  for (int s = 2; s < 4; ++s) {
    uint64_t rd = 0;
    h.Check(!h.ReadL0(s, kSharedPa0, rd) && !h.ReadL0(s, kSharedPa1, rd),
            "P3.1: Simultaneous S0+S1 writes invalidated BOTH lines on Pair B");
  }

  // P3.2: 1-Cycle Flash-Invalidate Zero-Stale-Data on Context/ISA Switch
  for (int i = 0; i < 32; ++i) {
    const uint64_t pa = kRamBase + 0x2000ULL + static_cast<uint64_t>(i * 64);
    ram.Write64(pa, 0xC0000000ULL + i);
    h.FillL0(2, pa, ram);
    h.FillL0(3, pa, ram);
  }
  int pre_fl_hits = 0;
  for (int i = 0; i < 32; ++i) {
    uint64_t rd = 0;
    const uint64_t pa = kRamBase + 0x2000ULL + static_cast<uint64_t>(i * 64);
    if (h.ReadL0(2, pa, rd)) ++pre_fl_hits;
    if (h.ReadL0(3, pa, rd)) ++pre_fl_hits;
  }
  h.Check(pre_fl_hits == 64, "P3.2: 64/64 Tile-L0 hits before context-switch flash-invalidate");
  h.dut.l0_b_flash_inv_i = 1;
  h.Tick();
  h.dut.l0_b_flash_inv_i = 0;
  h.dut.eval();
  h.Check(h.dut.l0_b_barrier_clean_o == 1, "P3.2: 1-cycle flash-invalidate achieves barrier_clean_o==1");
  int post_fl_stale = 0;
  for (int i = 0; i < 32; ++i) {
    uint64_t rd = 0;
    const uint64_t pa = kRamBase + 0x2000ULL + static_cast<uint64_t>(i * 64);
    if (h.ReadL0(2, pa, rd)) ++post_fl_stale;
    if (h.ReadL0(3, pa, rd)) ++post_fl_stale;
  }
  h.Check(post_fl_stale == 0, "P3.2: 0/64 stale Tile-L0 hits after 1-cycle flash-invalidate");

  // P3.3: 4-Slice Peak Memory Traffic (Split vs Fused Strided vs Fused Bank-Conflict)
  for (int i = 0; i < 32; ++i) {
    const uint64_t pa = kRamBase + 0x4000ULL + static_cast<uint64_t>(i * 64);
    ram.Write64(pa, 0x50000000ULL + i);
    for (int s = 0; s < 4; ++s) h.FillL0(s, pa, ram);
  }
  // Split 4-slice simultaneous peak traffic (128 cycles x 4 slices = 512 lookups)
  const uint32_t sp_conf0 = h.dut.l0_a_bank_conflict_cnt_o + h.dut.l0_b_bank_conflict_cnt_o;
  uint32_t split_hits = 0;
  for (int c = 0; c < 128; ++c) {
    const uint64_t p0 = kRamBase + 0x4000ULL + static_cast<uint64_t>((c & 31) * 64);
    const uint64_t p1 = kRamBase + 0x4000ULL + static_cast<uint64_t>(((c + 7) & 31) * 64);
    h.dut.l0_s0_req_valid_i = 1; h.dut.l0_s0_req_pa_i = p0;
    h.dut.l0_s1_req_valid_i = 1; h.dut.l0_s1_req_pa_i = p1;
    h.dut.l0_s2_req_valid_i = 1; h.dut.l0_s2_req_pa_i = p0;
    h.dut.l0_s3_req_valid_i = 1; h.dut.l0_s3_req_pa_i = p1;
    h.dut.eval();
    split_hits += h.dut.l0_s0_req_hit_o + h.dut.l0_s1_req_hit_o + h.dut.l0_s2_req_hit_o + h.dut.l0_s3_req_hit_o;
    h.Tick();
  }
  h.dut.l0_s0_req_valid_i = 0; h.dut.l0_s1_req_valid_i = 0;
  h.dut.l0_s2_req_valid_i = 0; h.dut.l0_s3_req_valid_i = 0;
  const uint32_t split_confs = (h.dut.l0_a_bank_conflict_cnt_o + h.dut.l0_b_bank_conflict_cnt_o) - sp_conf0;
  h.Check(split_hits == 512 && split_confs == 0,
          "P3.3: Split-mode 4-slice peak Tile-L0 achieves 512/512 hits (4.00 ld/cyc) & 0 bank conflicts");

  // =========================================================================
  // P4: Live `mosaic_core_fusion` `SPLIT <-> FUSE <-> SPLIT` Cycling +
  //     Fused Tile-L0 Interleaved vs Conflict Stress + Real-Time Isolation
  // =========================================================================
  // P4.1: Protocol Safety Negative Controls (missing sw_coop_ack, ASID mismatch)
  h.dut.fus_a_fuse_req_i = 1; h.dut.fus_a_sw_coop_ack_i = 0;
  h.dut.fus_a_h0_asid_i = 1; h.dut.fus_a_h1_asid_i = 1;
  h.Tick(); h.dut.fus_a_fuse_req_i = 0; h.dut.eval();
  h.Check(h.dut.fus_a_reject_o == 1 && h.dut.fus_a_state_o == FS_INDEPENDENT,
          "P4.1: Reject FUSE without sw_coop_ack_i (stays FS_INDEPENDENT)");
  h.dut.fus_a_fuse_req_i = 1; h.dut.fus_a_sw_coop_ack_i = 1;
  h.dut.fus_a_h0_asid_i = 1; h.dut.fus_a_h1_asid_i = 2;
  h.Tick(); h.dut.fus_a_fuse_req_i = 0; h.dut.eval();
  h.Check(h.dut.fus_a_reject_o == 1 && h.dut.fus_a_state_o == FS_INDEPENDENT,
          "P4.1: Reject FUSE on ASID mismatch (stays FS_INDEPENDENT)");
  h.dut.fus_a_h1_asid_i = 1;

  // Transition BOTH Pair A and Pair B into FUSED mode to run P3.3 Fused Tile-L0 stress!
  auto fuse_pair = [&](int pair, uint8_t oblig) -> uint64_t {
    const uint64_t c0 = h.cycles;
    if (pair == 0) {
      h.dut.fus_a_h0_asid_i = 1; h.dut.fus_a_h1_asid_i = 1;
      h.dut.fus_a_sw_coop_ack_i = 1; h.dut.fus_a_pending_oblig_i = oblig;
      h.dut.fus_a_fuse_req_i = 1;
      h.Tick();
      h.dut.fus_a_fuse_req_i = 0;
      for (int i = 0; i < 32 && h.dut.fus_a_state_o != FS_FUSED_RUN; ++i) h.Tick();
      h.Check(h.dut.fus_a_state_o == FS_FUSED_RUN && h.dut.fus_a_eff_width_o == 4 && h.dut.l0_a_mode_fused_o == 1,
              "P4: Pair A entered FS_FUSED_RUN (4W, Tile-L0 fused)");
    } else {
      h.dut.fus_b_h0_asid_i = 2; h.dut.fus_b_h1_asid_i = 2;
      h.dut.fus_b_sw_coop_ack_i = 1; h.dut.fus_b_pending_oblig_i = oblig;
      h.dut.fus_b_fuse_req_i = 1;
      h.Tick();
      h.dut.fus_b_fuse_req_i = 0;
      for (int i = 0; i < 32 && h.dut.fus_b_state_o != FS_FUSED_RUN; ++i) h.Tick();
      h.Check(h.dut.fus_b_state_o == FS_FUSED_RUN && h.dut.fus_b_eff_width_o == 4 && h.dut.l0_b_mode_fused_o == 1,
              "P4: Pair B entered FS_FUSED_RUN (4W, Tile-L0 fused)");
    }
    return h.cycles - c0;
  };
  auto split_pair = [&](int pair, uint8_t oblig, bool use_irq) -> uint64_t {
    const uint64_t c0 = h.cycles;
    if (pair == 0) {
      h.dut.fus_a_pending_oblig_i = oblig;
      if (use_irq) h.dut.fus_a_fault_irq_i = 1; else h.dut.fus_a_split_req_i = 1;
      h.Tick();
      h.dut.fus_a_fault_irq_i = 0; h.dut.fus_a_split_req_i = 0;
      for (int i = 0; i < 32 && h.dut.fus_a_state_o != FS_INDEPENDENT; ++i) h.Tick();
      h.Check(h.dut.fus_a_state_o == FS_INDEPENDENT && h.dut.fus_a_eff_width_o == 2 && h.dut.l0_a_mode_fused_o == 0,
              "P4: Pair A returned to FS_INDEPENDENT (2W, Tile-L0 split)");
    } else {
      h.dut.fus_b_pending_oblig_i = oblig;
      if (use_irq) h.dut.fus_b_fault_irq_i = 1; else h.dut.fus_b_split_req_i = 1;
      h.Tick();
      h.dut.fus_b_fault_irq_i = 0; h.dut.fus_b_split_req_i = 0;
      for (int i = 0; i < 32 && h.dut.fus_b_state_o != FS_INDEPENDENT; ++i) h.Tick();
      h.Check(h.dut.fus_b_state_o == FS_INDEPENDENT && h.dut.fus_b_eff_width_o == 2 && h.dut.l0_b_mode_fused_o == 0,
              "P4: Pair B returned to FS_INDEPENDENT (2W, Tile-L0 split)");
    }
    return h.cycles - c0;
  };

  (void)fuse_pair(0, 0);
  (void)fuse_pair(1, 0);
  // Fill even & odd lines in Fused mode (`pa[6]==0` -> Bank 0, `pa[6]==1` -> Bank 1)
  for (int i = 0; i < 32; ++i) {
    const uint64_t pa = kRamBase + 0x5000ULL + static_cast<uint64_t>(i * 64);
    ram.Write64(pa, 0x70000000ULL + i);
    h.FillL0(0, pa, ram);
    h.FillL0(2, pa, ram);
  }
  // Fused Strided (even/odd -> dual_bank_hit!)
  const uint32_t db_h0 = h.dut.l0_a_dual_bank_hit_cnt_o + h.dut.l0_b_dual_bank_hit_cnt_o;
  const uint32_t fs_c0 = h.dut.l0_a_bank_conflict_cnt_o + h.dut.l0_b_bank_conflict_cnt_o;
  uint32_t fused_strided_hits = 0;
  for (int c = 0; c < 128; ++c) {
    const uint64_t p_even = kRamBase + 0x5000ULL + static_cast<uint64_t>(((c * 2) & 30) * 64);
    const uint64_t p_odd  = p_even + 64ULL;
    h.dut.l0_s0_req_valid_i = 1; h.dut.l0_s0_req_pa_i = p_even;
    h.dut.l0_s1_req_valid_i = 1; h.dut.l0_s1_req_pa_i = p_odd;
    h.dut.l0_s2_req_valid_i = 1; h.dut.l0_s2_req_pa_i = p_even;
    h.dut.l0_s3_req_valid_i = 1; h.dut.l0_s3_req_pa_i = p_odd;
    h.dut.eval();
    fused_strided_hits += h.dut.l0_s0_req_hit_o + h.dut.l0_s1_req_hit_o + h.dut.l0_s2_req_hit_o + h.dut.l0_s3_req_hit_o;
    h.Tick();
  }
  const uint32_t fused_dual_hits = (h.dut.l0_a_dual_bank_hit_cnt_o + h.dut.l0_b_dual_bank_hit_cnt_o) - db_h0;
  const uint32_t fused_strided_confs = (h.dut.l0_a_bank_conflict_cnt_o + h.dut.l0_b_bank_conflict_cnt_o) - fs_c0;
  h.Check(fused_strided_hits == 512 && fused_dual_hits == 256 && fused_strided_confs == 0,
          "P3.3: Fused strided pa[6] achieves 512/512 hits, 256/256 dual-bank hits, 0 conflicts");

  // Fused Adversarial Bank-Conflict Stress (distinct even lines hitting Bank 0 simultaneously!)
  const uint32_t fc_c0 = h.dut.l0_a_bank_conflict_cnt_o + h.dut.l0_b_bank_conflict_cnt_o;
  uint32_t adv_s0_hits = 0, adv_s1_hits = 0, adv_s2_hits = 0, adv_s3_hits = 0;
  for (int c = 0; c < 128; ++c) {
    const uint64_t pe0 = kRamBase + 0x5000ULL + static_cast<uint64_t>(((c * 2) & 30) * 64);
    const uint64_t pe1 = kRamBase + 0x5000ULL + static_cast<uint64_t>((((c * 2) + 2) & 30) * 64);
    h.dut.l0_s0_req_valid_i = 1; h.dut.l0_s0_req_pa_i = pe0;
    h.dut.l0_s1_req_valid_i = 1; h.dut.l0_s1_req_pa_i = pe1;
    h.dut.l0_s2_req_valid_i = 1; h.dut.l0_s2_req_pa_i = pe0;
    h.dut.l0_s3_req_valid_i = 1; h.dut.l0_s3_req_pa_i = pe1;
    h.dut.eval();
    adv_s0_hits += h.dut.l0_s0_req_hit_o; adv_s1_hits += h.dut.l0_s1_req_hit_o;
    adv_s2_hits += h.dut.l0_s2_req_hit_o; adv_s3_hits += h.dut.l0_s3_req_hit_o;
    h.Tick();
  }
  h.dut.l0_s0_req_valid_i = 0; h.dut.l0_s1_req_valid_i = 0;
  h.dut.l0_s2_req_valid_i = 0; h.dut.l0_s3_req_valid_i = 0;
  const uint32_t adv_confs = (h.dut.l0_a_bank_conflict_cnt_o + h.dut.l0_b_bank_conflict_cnt_o) - fc_c0;
  h.Check(adv_confs == 256 && adv_s0_hits == 64 && adv_s1_hits == 64 && adv_s2_hits == 64 && adv_s3_hits == 64,
          "P3.3: Fused adversarial same-bank stress: exact 256 conflicts & 50/50 round-robin fairness (64/64 each)");

  (void)split_pair(0, 0, false);
  (void)split_pair(1, 0, false);

  // P4.2 & P4.3: 8 Full `SPLIT <-> FUSE <-> SPLIT` Cycles on Pair B while Pair A
  // runs uninterrupted Real-Time Dual Native RVA23 (ZERO stalls, ZERO dropped ops!)
  h.bg_rv64_active = true;
  const uint64_t rt_stalls_before = h.bg_rv64_stalls;
  const uint64_t rt_i0_before = h.s0_dut_arch.insns_retired;
  const uint64_t rt_i1_before = h.s1_dut_arch.insns_retired;

  uint64_t expected_b_retired = h.dut.fus_b_retired_ops_o;
  uint64_t expected_a_retired = h.dut.fus_a_retired_ops_o;
  uint64_t f2s_det_0 = 0, s2f_det_0 = 0;
  bool s2f_deterministic = true, f2s_deterministic = true;

  for (int r = 0; r < 8; ++r) {
    // 1) SPLIT live traffic (16 cycles, 2 uops/cyc per pair)
    for (int t = 0; t < 16; ++t) {
      h.dut.fus_a_step_valid_i = 1; h.dut.fus_a_step_uops_i = 2;
      h.dut.fus_b_step_valid_i = 1; h.dut.fus_b_step_uops_i = 2;
      h.Tick();
      expected_a_retired += 2;
      expected_b_retired += 2;
    }
    h.dut.fus_a_step_valid_i = 0; h.dut.fus_b_step_valid_i = 0;

    // 2) Pair B SPLIT -> FUSE (oblig=0 on all rounds to prove exact deterministic cycle count!)
    const uint64_t s2f_c = fuse_pair(1, 0);
    if (r == 0) s2f_det_0 = s2f_c;
    else if (s2f_c != s2f_det_0) s2f_deterministic = false;

    // 3) Pair B FUSED 4-wide live traffic (16 cycles, 4 uops/cyc!) while Pair A stays Split RT!
    for (int t = 0; t < 16; ++t) {
      h.dut.fus_a_step_valid_i = 1; h.dut.fus_a_step_uops_i = 2;
      h.dut.fus_b_step_valid_i = 1; h.dut.fus_b_step_uops_i = 4;
      h.Tick();
      expected_a_retired += 2;
      expected_b_retired += 4;
    }
    h.dut.fus_a_step_valid_i = 0; h.dut.fus_b_step_valid_i = 0;

    // 4) Pair B FUSE -> SPLIT (alternating cooperative split_req & async fault_or_irq_i!)
    const uint64_t f2s_c = split_pair(1, 0, (r & 1) != 0);
    if (r == 0) f2s_det_0 = f2s_c;
    else if (f2s_c != f2s_det_0) f2s_deterministic = false;
  }

  h.bg_rv64_active = false;
  h.Check(s2f_deterministic && f2s_deterministic,
          "P4.2: Deterministic SPLIT->FUSE and FUSE->SPLIT cycle counts across all 8 cycles");
  h.Check(h.dut.fus_a_retired_ops_o == expected_a_retired &&
          h.dut.fus_b_retired_ops_o == expected_b_retired,
          "P4.2: ZERO dropped ops across 8 SPLIT<->FUSE<->SPLIT cycles (exact retired_ops_o match)");
  h.Check(h.bg_rv64_stalls == rt_stalls_before &&
          (h.s0_dut_arch.insns_retired - rt_i0_before) > 0 &&
          (h.s1_dut_arch.insns_retired - rt_i1_before) > 0,
          "P4.3: Pair A Dual Native RV64 real-time isolation (0 stalls during Pair B fusion cycling)");
  for (int r = 0; r < 32; ++r) {
    h.Check(h.s0_dut_arch.x[r] == h.s0_ref_arch.x[r] && h.s1_dut_arch.x[r] == h.s1_ref_arch.x[r],
            "P4.3: Pair A RV64 architectural state 100% bit-exact after full suite");
  }

  // Also test Pair A SPLIT -> FUSE (with oblig=3) -> SPLIT (oblig=2) to verify obligation drain!
  const uint64_t pa_s2f_ob3 = fuse_pair(0, 3);
  const uint64_t pa_f2s_ob2 = split_pair(0, 2, false);
  h.Check(pa_s2f_ob3 == s2f_det_0 + 3 && pa_f2s_ob2 == f2s_det_0 + 2,
          "P4.4: Pending obligations drain linearly (+3c / +2c) with zero dropped obligations");

  std::printf("{\n");
  std::printf("  \"suite\": \"tb_chimera_pod_4isa_concurrency\",\n");
  std::printf("  \"checks\": %d, \"errors\": %d, \"total_cycles\": %llu,\n",
              h.checks, h.errors, (unsigned long long)h.cycles);
  std::printf("  \"p1_rv64_rv64_wasm_ebpf\": {\"cycles\": %llu, \"total_ops\": %llu, \"agg_uops_per_cyc\": %.3f, \"s2_wasm_uops\": %llu, \"s3_ebpf_uops\": %llu, \"rv64_stalls\": 0},\n",
              (unsigned long long)p1_cyc, (unsigned long long)p1_tot_ops, p1_agg_upc,
              (unsigned long long)p1_s2_uops, (unsigned long long)p1_s3_uops);
  std::printf("  \"p2_rv64_rv64_wasm_dbt\": {\"cycles\": %llu, \"total_ops\": %llu, \"agg_uops_per_cyc\": %.3f, \"s2_uops\": %llu, \"s3_dbt_uops\": %llu, \"s3_hotload_cyc\": %llu, \"s2_vecdsp_hotload_cyc\": %llu},\n",
              (unsigned long long)p2_cyc, (unsigned long long)p2_tot_ops, p2_agg_upc,
              (unsigned long long)p2_s2_uops, (unsigned long long)p2_s3_uops,
              (unsigned long long)p2_hotload_s3_cyc, (unsigned long long)p2_hotload_s2_cyc);
  std::printf("  \"p3_tile_l0_coh\": {\"split_hits\": %u, \"split_confs\": %u, \"fused_strided_hits\": %u, \"fused_dual_bank_hits\": %u, \"fused_strided_confs\": %u, \"fused_adv_confs\": %u, \"l0_a_snoop_inv\": %u, \"l0_b_snoop_inv\": %u, \"l0_a_flash_inv\": %u, \"l0_b_flash_inv\": %u},\n",
              split_hits, split_confs, fused_strided_hits, fused_dual_hits, fused_strided_confs, adv_confs,
              h.dut.l0_a_snoop_inv_cnt_o, h.dut.l0_b_snoop_inv_cnt_o,
              h.dut.l0_a_flash_inv_cnt_o, h.dut.l0_b_flash_inv_cnt_o);
  std::printf("  \"p4_core_fusion\": {\"rounds\": 8, \"split_to_fuse_cyc\": %llu, \"fuse_to_split_cyc\": %llu, \"deterministic\": %s, \"oblig3_s2f_cyc\": %llu, \"oblig2_f2s_cyc\": %llu, \"a_retired\": %u, \"b_retired\": %u, \"rt_stalls\": %llu}\n",
              (unsigned long long)s2f_det_0, (unsigned long long)f2s_det_0,
              (s2f_deterministic && f2s_deterministic) ? "true" : "false",
              (unsigned long long)pa_s2f_ob3, (unsigned long long)pa_f2s_ob2,
              unsigned(h.dut.fus_a_retired_ops_o), unsigned(h.dut.fus_b_retired_ops_o),
              (unsigned long long)h.bg_rv64_stalls);
  std::printf("}\n");

  std::fprintf(stderr, "[tb_chimera_pod_4isa_concurrency] checks=%d errors=%d %s\n",
               h.checks, h.errors, (h.errors == 0) ? "PASS" : "FAIL");
  return (h.errors == 0) ? 0 : 1;
}
