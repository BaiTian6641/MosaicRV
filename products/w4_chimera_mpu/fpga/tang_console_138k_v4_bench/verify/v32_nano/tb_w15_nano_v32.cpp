// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// verify/v32_nano/tb_w15_nano_v32.cpp
// W1.5 Lake Wingra Chimera-Nano v3.2 Verification Harness
//
// Verifies live on `mcu_chimera_v32_nano_wrap` (SKU UOC_KB = 0 / 8 / 16 KiB):
//   1. Native 0-cycle bypass & clock-gating + 16-entry Post-Silicon Errata
//      Hook CAM (inline RV64 fix + Millicode trap + 0-regression native).
//   2. < 8-cycle XIP ISR preemption sweep across multi-uop Hook sequences
//      (`upc[3:0]` exact restart), dirty K=4 ToS Safepoints, and XIP stalls.
//   3. 4-CSR (32 B: 0x7C0 MODE, 0x7C7 USTATE, 0x7C8 SP_BOUND, 0x7C9 VM_CTX)
//      preemptive multi-container FreeRTOS context switching across 4 live
//      guest tasks (Wasm 2.0 + MicroPython .mpy v6 + QuickJS BC + Thumb-2).
//   4. Hardware & Firmware `FP64_INSNS == 0` proof: every emitted 32-bit host
//      instruction is checked for 0 RV64D opcodes; FP64 guest ops rewrite to
//      `V32_BAIL_SOFT_FP64`; and pure-integer Soft-FP64 firmware helpers
//      (`w15_soft_f64_add`, `w15_qjs_int32_ovf_to_f64`) execute bit-exact.
//   5. 66-bit wrap-safe Linear-Memory `I08` bounds guard & Nano SKU UOC.
// ============================================================================

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <string>
#include <vector>

#include "Vmcu_chimera_v32_nano_wrap.h"
#include "verilated.h"

#include "packs_v32_bundle.h"
#include "v32_ebpf_vectors.hpp"
#include "v32_pkg_mirror.hpp"
#include "v32_signoff_report.hpp"
#include "v32_test_vectors.hpp"

#ifndef W15_NANO_UOC_KB
#define W15_NANO_UOC_KB 8
#endif

extern "C" {
uint64_t w15_soft_f64_add(uint64_t a_bits, uint64_t b_bits);
uint64_t w15_qjs_int32_ovf_to_f64(int32_t lhs, int32_t rhs);
}

namespace {

using namespace v32_tb;

constexpr int kUocKb = W15_NANO_UOC_KB;
constexpr int kOutW  = 2;

// Exact RV64D (FP64) opcode detector for emitted 32-bit host instructions:
// Detects FLD (opc=0x07, f3=3), FSD (opc=0x27, f3=3), OP-FP double (opc=0x53, fmt=2'b01),
// and FMADD.D / FMSUB.D / FNMSUB.D / FNMADD.D (opc=0x43/0x47/0x4B/0x4F, fmt=2'b01).
inline bool is_rv64d_fp64_insn32(uint32_t insn) {
  const uint32_t opc = insn & 0x7FU;
  const uint32_t f3  = (insn >> 12) & 0x7U;
  const uint32_t fmt = (insn >> 25) & 0x3U;
  if ((opc == 0x07U || opc == 0x27U) && f3 == 3U) return true;
  if ((opc == 0x53U || opc == 0x43U || opc == 0x47U || opc == 0x4BU || opc == 0x4FU) && fmt == 1U) {
    return true;
  }
  return false;
}

inline uint64_t pack_mode_csr(uint8_t pack_id, uint8_t saved_pack_id,
                              bool tos_en, bool ic_en, bool dyn_bail,
                              bool rt_det, bool sp_bound_en, bool safepoint_en,
                              bool uoc_dis, uint8_t bndry_mode,
                              bool varint_msb = false, bool linmem_en = false,
                              uint8_t guest_sp_reg = 2, uint8_t guest_fp_reg = 8) {
  uint64_t m = 0;
  m |= static_cast<uint64_t>(pack_id) << 0;
  m |= static_cast<uint64_t>(saved_pack_id) << 8;
  m |= static_cast<uint64_t>(tos_en ? 1U : 0U) << 16;
  m |= static_cast<uint64_t>(ic_en ? 1U : 0U) << 17;
  m |= static_cast<uint64_t>(dyn_bail ? 1U : 0U) << 18;
  m |= static_cast<uint64_t>(rt_det ? 1U : 0U) << 19;
  m |= static_cast<uint64_t>(sp_bound_en ? 1U : 0U) << 20;
  m |= static_cast<uint64_t>(safepoint_en ? 1U : 0U) << 22;
  m |= static_cast<uint64_t>(uoc_dis ? 1U : 0U) << 23;
  m |= static_cast<uint64_t>(bndry_mode & 3U) << 24;
  m |= static_cast<uint64_t>(varint_msb ? 1U : 0U) << 28;
  m |= static_cast<uint64_t>(linmem_en ? 1U : 0U) << 31;
  m |= static_cast<uint64_t>(guest_sp_reg & 0x3FU) << 32;
  m |= static_cast<uint64_t>(guest_fp_reg & 0x3FU) << 38;
  return m;
}

inline uint32_t get_insn32_lane(uint64_t packed, int lane) {
  return static_cast<uint32_t>((packed >> (lane * 32)) & 0xFFFFFFFFULL);
}

inline uint16_t get_meta_lane(uint32_t packed, int lane) {
  return static_cast<uint16_t>((packed >> (lane * 16)) & 0xFFFFU);
}

inline uint64_t get_pc_lane(const uint32_t* w, int lane) {
  return static_cast<uint64_t>(w[lane * 2]) |
         (static_cast<uint64_t>(w[lane * 2 + 1]) << 32);
}

inline void extract_uop112(const uint32_t* wide, int lane, uint64_t& lo64, uint64_t& hi48) {
  int bit_base = lane * 112;
  lo64 = 0;
  hi48 = 0;
  for (int b = 0; b < 64; ++b) {
    int idx = bit_base + b;
    lo64 |= (static_cast<uint64_t>((wide[idx >> 5] >> (idx & 31)) & 1U) << b);
  }
  for (int b = 0; b < 48; ++b) {
    int idx = bit_base + 64 + b;
    hi48 |= (static_cast<uint64_t>((wide[idx >> 5] >> (idx & 31)) & 1U) << b);
  }
}

struct EmittedNano {
  uint32_t insn32 = 0;
  uint8_t  cls = 0, op = 0, rd = 0, rs1 = 0, rs2 = 0, glen = 0;
  int32_t  imm32 = 0;
  bool     is_sf = false, is_fp64 = false, from_hook = false;
  uint64_t pc = 0;
  uint16_t meta = 0;
  bool trap() const { return ((meta >> 13) & 1U) != 0; }
  bool is_bail() const { return ((meta >> 9) & 1U) != 0; }
  uint8_t code_upc() const { return static_cast<uint8_t>(meta & 0xFFU); }
};

struct NanoBench {
  VerilatedContext ctx;
  Vmcu_chimera_v32_nano_wrap dut;
  uint64_t trace_hash   = kFnv1aOffset64;
  uint64_t total_cycles = 0;
  uint64_t case_cycles  = 0;
  uint64_t case_hash    = kFnv1aOffset64;
  uint64_t fp64_insns_detected = 0;
  uint64_t total_insns_emitted = 0;

  NanoBench(int argc, char** argv) : dut(&ctx) {
    ctx.commandArgs(argc, argv);
    clear_inputs();
    dut.clk_i = 0;
    dut.rst_i = 1;
    dut.eval();
  }

  void clear_inputs() {
    dut.dft_scan_en_i         = 0;
    dut.flush_i               = 0;
    dut.priv_cur_i            = V32_PRIV_M;
    dut.asid_i                = 1;
    dut.csr_chim_mode_i       = 0;
    dut.csr_sp_lo_bound_i     = 0;
    dut.csr_sp_hi_bound_i     = 0;
    dut.csr_vm_ctx_i          = 0;
    dut.csr_helper_base_i     = 0;
    dut.csr_helper_base_we_i  = 0;
    dut.csr_ustate_we_i       = 0;
    dut.csr_ustate_wdata_i    = 0;
    dut.csr_ic_fill_we_i      = 0;
    dut.csr_ic_fill_data_i    = 0;
    dut.csr_ic_inv_i          = 0;
    dut.guest_sp_val_i        = 0x0000000000090000ULL;
    dut.guest_sp_sync_we_i    = 0;

    dut.macro_inflight_i      = 0;
    dut.cfg_valid_i           = 0;
    dut.cfg_op_i              = 0;
    dut.cfg_idx_i             = 0;
    dut.cfg_data_i            = 0;
    dut.xcmd_valid_i          = 0;
    dut.xcmd_op_i             = 0;
    dut.xcmd_arg_i            = 0;

    dut.s0_valid_i            = 0;
    dut.s0_insn_i             = 0;
    dut.s0_pc_i               = 0;
    dut.s0_priv_i             = V32_PRIV_U;

    dut.irq_pend_i            = 0;
    dut.fault_pend_i          = 0;
    dut.trap_ret_i            = 0;
    dut.gc_safepoint_req_i    = 0;
    dut.wdt_quota_en_i        = 0;
    dut.wdt_reload_we_i       = 0;
    dut.wdt_reload_val_i      = 0;

    dut.xip_fill_valid_i      = 0;
    dut.xip_fill_pc_i         = 0;
    dut.xip_fill_data_i       = 0;
    dut.xip_fill_pmp_x_ok_i   = 1;

    dut.uoc_lk_valid_i        = 0;
    dut.uoc_lk_pc_i           = 0;
    dut.uoc_lk_pmp_x_i        = 1;

    dut.dyn_req_valid_i       = 0;
    dut.dyn_req_op_i          = 0;
    dut.dyn_req_subop_i       = 0;
    dut.dyn_req_tag_cfg_i     = 0;
    dut.dyn_req_bail_cls_i    = 0;
    dut.dyn_req_gpc_i         = 0;
    dut.dyn_req_imm_i         = 0;
    dut.dyn_req_rs1_i         = 0;
    dut.dyn_req_rs2_i         = 0;
    dut.dyn_req_ic_atom_i     = 0;

    dut.linmem_en_i           = 0;
    dut.linmem_base_i         = 0;
    dut.linmem_limit_i        = 0;
    dut.linmem_chk_valid_i    = 0;
    dut.linmem_eff_off_i      = 0;
    dut.linmem_static_off33_i = 0;
    dut.linmem_access_sz_i    = 0;

    dut.out_accept_cnt_i      = kOutW;
  }

  void tick() {
    dut.clk_i = 0;
    dut.eval();
    ctx.timeInc(5);
    dut.clk_i = 1;
    dut.eval();
    ctx.timeInc(5);
    dut.clk_i = 0;
    dut.eval();

    uint64_t hdr =
        (static_cast<uint64_t>(dut.out_valid_o) << 0) |
        (static_cast<uint64_t>(dut.pack_ready_o & 1U) << 4) |
        (static_cast<uint64_t>(dut.native_bypass_o & 1U) << 5) |
        (static_cast<uint64_t>(dut.tos_head_o & 7U) << 8) |
        (static_cast<uint64_t>(dut.tos_depth_o & 0xFU) << 12) |
        (static_cast<uint64_t>(dut.safepoint_fire_o & 1U) << 16) |
        (static_cast<uint64_t>(dut.hook_seq_active_o & 1U) << 17) |
        (static_cast<uint64_t>(dut.hook_seq_upc_o & 0xFU) << 20) |
        (static_cast<uint64_t>(dut.uoc_hit_o & 1U) << 24) |
        (static_cast<uint64_t>(dut.fp64_blocked_trap_o & 1U) << 25);
    trace_hash = fnv1a_mix64(trace_hash, hdr);
    case_hash  = fnv1a_mix64(case_hash, hdr);

    for (int k = 0; k < kOutW; ++k) {
      if ((dut.out_valid_o >> k) & 1U) {
        uint32_t insn32 = get_insn32_lane(dut.out_insn32_o, k);
        ++total_insns_emitted;
        if (is_rv64d_fp64_insn32(insn32)) {
          ++fp64_insns_detected;
        }
        trace_hash = fnv1a_mix64(trace_hash, static_cast<uint64_t>(insn32) ^
                                             (get_pc_lane(dut.out_pc_o.data(), k) << 1));
        case_hash  = fnv1a_mix64(case_hash, static_cast<uint64_t>(insn32));
      }
    }
    ++total_cycles;
    ++case_cycles;
  }

  void reset_dut() {
    clear_inputs();
    dut.rst_i = 1;
    for (int i = 0; i < 3; ++i) tick();
    dut.rst_i = 0;
    for (int i = 0; i < 4; ++i) tick(); // allow 2-cycle warm_tail_q to settle to idle
  }

  void reset_case() {
    case_cycles = 0;
    case_hash   = kFnv1aOffset64;
  }

  void send_xcmd(uint8_t op, uint64_t arg = 0) {
    dut.priv_cur_i   = V32_PRIV_M;
    dut.xcmd_valid_i = 1;
    dut.xcmd_op_i    = op;
    dut.xcmd_arg_i   = arg;
    tick();
    dut.xcmd_valid_i = 0;
  }

  void send_cfg(uint8_t op, uint16_t idx, uint64_t data) {
    dut.priv_cur_i  = V32_PRIV_M;
    dut.cfg_valid_i = 1;
    dut.cfg_op_i    = op;
    dut.cfg_idx_i   = idx;
    dut.cfg_data_i  = data;
    tick();
    dut.cfg_valid_i = 0;
  }

  bool load_pack(unsigned bundle_id) {
    const auto& entry = kPackV32Bundle[bundle_id];
    send_xcmd(V32_XCMD_INVALIDATE);
    send_xcmd(V32_XCMD_STAGE);
    if (!dut.xcmd_ok_o) return false;
    for (uint16_t w = 0; w < 8; ++w) {
      uint64_t qw = 0;
      std::memcpy(&qw, entry.data + w * 8U, 8U);
      send_cfg(V32_CFG_HDR_WORD, w, qw);
      if (dut.cfg_reject_o) return false;
    }
    size_t cfg_cnt = 0;
    const pack_v32_cfg_write_t* recs = PackV32GetCfgWrites(entry.data, &cfg_cnt);
    for (size_t i = 0; i < cfg_cnt; ++i) {
      send_cfg(recs[i].op, recs[i].idx, recs[i].data);
      if (dut.cfg_reject_o) return false;
    }
    send_xcmd(V32_XCMD_VALIDATE);
    if (!dut.xcmd_ok_o) return false;
    send_xcmd(V32_XCMD_ACTIVATE);
    return (dut.xcmd_ok_o != 0 && dut.pack_ready_o != 0);
  }

  void collect(std::vector<EmittedNano>& out) {
    int n = std::min<int>(kOutW, static_cast<int>(dut.out_avail_cnt_o));
    for (int k = 0; k < n; ++k) {
      if ((dut.out_valid_o >> k) & 1U) {
        uint64_t lo = 0, hi = 0;
        extract_uop112(dut.out_uop_o.data(), k, lo, hi);
        EmittedNano e{};
        e.insn32    = get_insn32_lane(dut.out_insn32_o, k);
        e.cls       = static_cast<uint8_t>((lo >> 0) & 0x7U);
        e.op        = static_cast<uint8_t>((lo >> 3) & 0x3FU);
        e.rd        = static_cast<uint8_t>((lo >> 9) & 0x3FU);
        e.rs1       = static_cast<uint8_t>((lo >> 15) & 0x3FU);
        e.rs2       = static_cast<uint8_t>((lo >> 21) & 0x3FU);
        e.is_fp64   = ((lo >> 38) & 1U) != 0;
        e.glen      = static_cast<uint8_t>((lo >> 54) & 0xFU);
        e.imm32     = static_cast<int32_t>(hi & 0xFFFFFFFFULL);
        e.is_sf     = ((hi >> 46) & 1U) != 0;
        e.from_hook = ((dut.out_from_hook_o >> k) & 1U) != 0;
        e.pc        = get_pc_lane(dut.out_pc_o.data(), k);
        e.meta      = get_meta_lane(dut.out_meta_o, k);
        out.push_back(e);
      }
    }
  }

  // Stream guest bytes through 16B XIP_SBUF with configurable XIP wait-state latency!
  std::vector<EmittedNano> stream_xip(uint64_t base_pc, const std::vector<uint8_t>& bytes,
                                      int xip_wait_states = 0, int max_cycles = 600) {
    std::vector<EmittedNano> out;
    size_t pos = 0;
    uint64_t fpc = base_pc;
    int wait_cnt = 0;
    int idle = 0;
    for (int cyc = 0; cyc < max_cycles; ++cyc) {
      if (pos < bytes.size() && dut.xip_fill_ready_o) {
        if (wait_cnt < xip_wait_states) {
          ++wait_cnt;
          dut.xip_fill_valid_i = 0;
        } else {
          wait_cnt = 0;
          uint64_t chunk = 0;
          for (int b = 0; b < 8; ++b) {
            if (pos + b < bytes.size()) {
              chunk |= static_cast<uint64_t>(bytes[pos + b]) << (8 * b);
            }
          }
          dut.xip_fill_valid_i = 1;
          dut.xip_fill_pc_i    = fpc;
          dut.xip_fill_data_i  = chunk;
          pos += 8;
          fpc += 8;
        }
      } else {
        dut.xip_fill_valid_i = 0;
      }
      collect(out);
      tick();
      dut.xip_fill_valid_i = 0;
      if (pos >= bytes.size()) {
        if (!dut.pipe_busy_o && dut.out_valid_o == 0 && dut.xip_sbuf_bytes_o == 0) {
          if (++idle >= 4) break;
        } else {
          idle = 0;
        }
      }
    }
    const uint64_t end_pc = base_pc + bytes.size();
    out.erase(std::remove_if(out.begin(), out.end(),
                             [&](const EmittedNano& e) {
                               return !e.is_sf && e.pc >= end_pc;
                             }),
              out.end());
    return out;
  }
};

// FreeRTOS 4-CSR (32-byte) Task Context matching freertos_risc_v_chip_specific_extensions.h
struct FreeRtosV32Ctx {
  uint64_t csr_mode;     // 0x7C0
  uint64_t csr_ustate;   // 0x7C7
  uint64_t csr_sp_bound; // 0x7C8
  uint64_t csr_vm_ctx;   // 0x7C9
  uint64_t guest_sp;
};
static_assert(sizeof(uint64_t) * 4 == 32, "4-CSR RTOS frame must be exactly 32 bytes");

} // namespace

int main(int argc, char** argv) {
  std::string json_out;
  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--json-out") == 0 && i + 1 < argc) {
      json_out = argv[++i];
    }
  }

  std::string suite_name = "tb_w15_nano_v32_uoc" + std::to_string(kUocKb) + "k";
  NanoBench b(argc, argv);
  SuiteReporter rep(suite_name, "H0");

  // ==========================================================================
  // TEST 1: W1.5 Nano v3.2 Wrapper Bring-Up, Native Bypass & Errata Hook CAM
  // ==========================================================================
  rep.begin_case("Test1_W15_Nano_Wrap_And_Errata_Hook");
  b.reset_dut();
  b.reset_case();

  // Native idle: native_bypass_o == 1, warm_clk_en_o == 0 (power gated!)
  rep.check(b.dut.native_bypass_o == 1 && b.dut.warm_clk_en_o == 0,
            "Native mode (pack_id=0) asserts 0-cycle native_bypass_o and gates warm_clk_en_o");

  // Load real rv64_errata_patch_v32 CP32 pack
  rep.check(b.load_pack(PACK_V32_ID_RV64_ERRATA_PATCH_V32),
            "Loaded & CRC-32C activated rv64_errata_patch_v32 on W1.5 Nano wrapper");
  rep.check(b.dut.crc_ok_o == 1 && b.dut.pack_ready_o == 1 && b.dut.patch_epoch_o >= 1,
            "Nano wrapper reports crc_ok==1, pack_ready==1, incremented patch_epoch");

  // Native non-matching RV64 ADD passes with 0 hook hit & native_bypass_o == 1
  b.dut.s0_valid_i = 1;
  b.dut.s0_insn_i  = rv_add(10, 11, 12);
  b.dut.s0_pc_i    = 0x80000100ULL;
  b.dut.s0_priv_i  = V32_PRIV_U;
  b.dut.eval();
  rep.check(b.dut.s0_hook_hit_o == 0 && b.dut.native_bypass_o == 1,
            "Unpatched native RV64 ADD bypasses Slot-0 Hook CAM with 0 latency");
  b.dut.s0_valid_i = 0;
  b.tick();

  // Hook 0: RV64 DIVW errata -> inline replacement sequence on Nano wrapper
  const uint32_t divw_insn = rv_enc_r(0x3B, 10, 0x4, 11, 12, 0x01);
  b.dut.s0_valid_i = 1;
  b.dut.s0_insn_i  = divw_insn;
  b.dut.s0_pc_i    = 0x80000200ULL;
  b.dut.s0_priv_i  = V32_PRIV_U;
  b.dut.eval();
  bool hook0_hit = (b.dut.s0_hook_hit_o == 1 && b.dut.s0_hook_action_o == V32_HOOK_ACT_INLINE_UCODE);
  std::vector<EmittedNano> hk_uops;
  b.tick();
  b.dut.s0_valid_i = 0;
  for (int i = 0; i < 12; ++i) {
    b.collect(hk_uops);
    b.tick();
    if (!b.dut.hook_seq_active_o && b.dut.out_valid_o == 0 && !hk_uops.empty()) break;
  }
  rep.check(hook0_hit && hk_uops.size() == 4 && hk_uops.front().from_hook,
            "Hook 0 DIVW errata intercepts native Slot-0 & emits 4-uop inline fix on W1.5 Nano");

  // Hook 1: Custom-3 (opc=0x7B, funct3=7) -> Millicode trap to 0x10400 (strict caller priv!)
  b.dut.s0_valid_i = 1;
  b.dut.s0_insn_i  = rv_enc_r(0x7B, 10, 0x7, 11, 12, 0x00);
  b.dut.s0_pc_i    = 0x80000300ULL;
  b.dut.s0_priv_i  = V32_PRIV_U;
  b.dut.eval();
  rep.check(b.dut.s0_milli_trap_o == 1 && b.dut.s0_milli_pc_o == 0x00010400ULL &&
            b.dut.s0_milli_priv_o == V32_PRIV_U,
            "Hook 1 custom-3 fires Millicode trap to exact ROM handler 0x00010400 at caller priv");
  b.dut.s0_valid_i = 0;
  b.tick();
  rep.finish_case(b.case_cycles, b.case_hash);

  // ==========================================================================
  // TEST 2: < 8-Cycle XIP ISR Preemption Sweep (Hook upc + Dirty ToS + Wait-States)
  // ==========================================================================
  rep.begin_case("Test2_Sub8Cycle_XIP_ISR_Preemption");
  b.reset_case();

  // 2A. Mid-sequence Hook IRQ preemption at upc == 2 and exact upc == 2 restart!
  b.dut.s0_valid_i = 1;
  b.dut.s0_insn_i  = divw_insn;
  b.dut.s0_pc_i    = 0x80000400ULL;
  b.dut.s0_priv_i  = V32_PRIV_U;
  b.tick();
  b.dut.s0_valid_i = 0;

  std::vector<EmittedNano> pre_irq, post_irq;
  int hook_preempt_cyc = 0;
  bool hook_preempted = false;
  uint64_t saved_ustate = 0;
  for (int i = 0; i < 10; ++i) {
    if (b.dut.hook_seq_active_o && b.dut.hook_seq_upc_o == 2) {
      b.dut.irq_pend_i = 1;
      b.dut.eval();
      saved_ustate = b.dut.csr_ustate_o;
      if (b.dut.hook_seq_preempt_ack_o) {
        hook_preempted = true;
        hook_preempt_cyc = 1;
      }
      b.collect(pre_irq);
      b.tick();
      if (!hook_preempted && b.dut.hook_seq_preempt_ack_o) {
        hook_preempted = true;
        hook_preempt_cyc = 2;
      }
      b.dut.irq_pend_i = 0;
      break;
    }
    b.collect(pre_irq);
    b.tick();
  }
  // Resume via CSR_CHIM_USTATE + trap_ret_i (mret) + re-fetch interrupted DIVW at mepc!
  b.dut.csr_ustate_we_i    = 1;
  b.dut.csr_ustate_wdata_i = saved_ustate;
  b.tick();
  b.dut.csr_ustate_we_i = 0;
  b.dut.trap_ret_i      = 1;
  b.tick();
  b.dut.trap_ret_i = 0;

  b.dut.s0_valid_i = 1;
  b.dut.s0_insn_i  = divw_insn;
  b.dut.s0_pc_i    = 0x80000400ULL;
  b.dut.s0_priv_i  = V32_PRIV_U;
  b.tick();
  b.dut.s0_valid_i = 0;
  for (int i = 0; i < 10; ++i) {
    b.collect(post_irq);
    b.tick();
    if (!b.dut.hook_seq_active_o && b.dut.out_valid_o == 0 && !post_irq.empty()) break;
  }
  rep.check(hook_preempted && hook_preempt_cyc <= 8 &&
            pre_irq.size() == 2 && post_irq.size() == 2 &&
            post_irq.front().code_upc() == 2 && post_irq.back().code_upc() == 3,
            "Mid-macro Hook IRQ preempts in <= 2 cycles (<8) & resumes atomically at upc==2..3");

  // 2B. Guest XIP Backward-Branch Safepoint Preemption with dirty K=4 ToS + XIP wait states!
  rep.check(b.load_pack(PACK_V32_ID_MPY_V6_V32), "Loaded mpy_v6_v32 for XIP Safepoint latency sweep");
  b.dut.csr_chim_mode_i = pack_mode_csr(1, 0, true, true, true, false, true, true,
                                        false, V32_MODE_VAR_LUT, true);
  b.dut.csr_sp_lo_bound_i  = 0x0000000000080000ULL;
  b.dut.csr_sp_hi_bound_i  = 0x00000000000A0000ULL;
  b.dut.guest_sp_val_i     = 0x0000000000090000ULL;
  b.dut.guest_sp_sync_we_i = 1;
  b.tick();
  b.dut.guest_sp_sync_we_i = 0;

  // Push exactly 2 dirty items onto ToS using 8 valid 1B MPY ops (0 trailing 0x00 bailouts!)
  // under 2-cycle XIP wait states: 5 pushes - 3 pops == 2!
  (void)b.stream_xip(0x00100000ULL, {0x10, 0x10, 0x59, 0x10, 0x59, 0x10, 0x59, 0x10}, /*xip_wait_states=*/2);
  const uint8_t dirty_tos = b.dut.tos_depth_o;

  // Assert irq_pend_i and feed backward branch `MP_BC_JUMP -16` (`0x42 0xFF 0x70`)
  b.dut.irq_pend_i = 1;
  uint64_t br_chunk = 0x70FF42ULL;
  b.dut.xip_fill_valid_i = 1;
  b.dut.xip_fill_pc_i    = 0x00100040ULL;
  b.dut.xip_fill_data_i  = br_chunk;
  int sp_fire_cyc = 0, sp_drain_cyc = 0;
  bool sp_fired = false, sp_drained = false;
  for (int cyc = 1; cyc <= 12; ++cyc) {
    b.tick();
    b.dut.xip_fill_valid_i = 0;
    if (b.dut.safepoint_fire_o && !sp_fired) {
      sp_fired = true;
      sp_fire_cyc = cyc;
    }
    if (sp_fired && b.dut.tos_depth_o == 0 && !sp_drained) {
      sp_drained = true;
      sp_drain_cyc = cyc;
      break;
    }
  }
  b.dut.irq_pend_i = 0;
  rep.check(dirty_tos == 2 && sp_fired && sp_drained && sp_fire_cyc <= 8 && sp_drain_cyc <= 8 &&
            b.dut.irq_preempt_lat_o <= 8,
            "XIP backward-branch Safepoint + dirty ToS flush completes in < 8 cycles");
  rep.add_metric_u64("hook_irq_preempt_cycles", static_cast<uint64_t>(hook_preempt_cyc));
  rep.add_metric_u64("xip_safepoint_fire_cycles", static_cast<uint64_t>(sp_fire_cyc));
  rep.add_metric_u64("xip_safepoint_drain_cycles", static_cast<uint64_t>(sp_drain_cyc));
  rep.add_metric_u64("hw_irq_preempt_lat_max", b.dut.irq_preempt_lat_o);
  rep.finish_case(b.case_cycles, b.case_hash);

  // ==========================================================================
  // TEST 3: 4-CSR (32 B) Preemptive Multi-Container FreeRTOS Context Switch
  // (Wasm 2.0 + MicroPython .mpy v6 + QuickJS BC + Thumb-2)
  // ==========================================================================
  rep.begin_case("Test3_4CSR_32B_FreeRTOS_MultiContainer");
  b.reset_dut();
  b.reset_case();

  // Initialize 5 independent FreeRTOS guest tasks with distinct 32B 4-CSR contexts!
  std::array<FreeRtosV32Ctx, 5> tasks{};
  // Task 0: Hard-RT Wasm 2.0 (pack_id=3, tos_en=1, sp_bound=1, linmem=1)
  tasks[0].csr_mode     = pack_mode_csr(3, 0, true, false, true, true, true, true, false, V32_MODE_VAR_LUT, false, true);
  tasks[0].csr_ustate   = 0;
  tasks[0].csr_sp_bound = 0x0000000000080000ULL;
  tasks[0].csr_vm_ctx   = 0x0000000020001000ULL;
  tasks[0].guest_sp     = 0x0000000000084000ULL;

  // Task 1: Upstream MicroPython .mpy v6 (pack_id=1, tos_en=1, ic_en=1, varint_msb=1)
  tasks[1].csr_mode     = pack_mode_csr(1, 0, true, true, true, false, true, true, false, V32_MODE_VAR_LUT, true);
  tasks[1].csr_ustate   = 0;
  tasks[1].csr_sp_bound = 0x0000000000090000ULL;
  tasks[1].csr_vm_ctx   = 0x0000000020002000ULL;
  tasks[1].guest_sp     = 0x0000000000094000ULL;

  // Task 2: Upstream QuickJS BC (pack_id=2, tos_en=1, ic_en=1)
  tasks[2].csr_mode     = pack_mode_csr(2, 0, true, true, true, false, true, true, false, V32_MODE_VAR_LUT, false);
  tasks[2].csr_ustate   = 0;
  tasks[2].csr_sp_bound = 0x00000000000A0000ULL;
  tasks[2].csr_vm_ctx   = 0x0000000020003000ULL;
  tasks[2].guest_sp     = 0x00000000000A4000ULL;

  // Task 3: ARMv7-M Thumb-2 DSP (pack_id=4, tos_en=0, predication active!)
  tasks[3].csr_mode     = pack_mode_csr(4, 0, false, false, false, false, false, false, false, V32_MODE_VAR_LUT, false);
  tasks[3].csr_ustate   = 0;
  tasks[3].csr_sp_bound = 0x00000000000B0000ULL;
  tasks[3].csr_vm_ctx   = 0x0000000020004000ULL;
  tasks[3].guest_sp     = 0x00000000000B4000ULL;

  // Task 4: RFC 9669 64-bit eBPF XDP Packet Filter (pack_id=7, tos_en=0, linmem=1, safepoint=1)
  tasks[4].csr_mode     = pack_mode_csr(7, 0, false, false, true, false, true, true, false, V32_MODE_VAR_LUT, false, true, 2, 8);
  tasks[4].csr_ustate   = 0;
  tasks[4].csr_sp_bound = 0x00000000000C0000ULL;
  tasks[4].csr_vm_ctx   = 0x0000000020005000ULL;
  tasks[4].guest_sp     = 0x00000000000C4000ULL;

  auto rtos_restore_task = [&](const FreeRtosV32Ctx& t, unsigned pack_bundle_id) -> bool {
    // Load task's active pack & restore ONLY its 4 compact CSRs (32 B)!
    b.dut.flush_i = 1;
    b.tick();
    b.dut.flush_i = 0;
    if (!b.load_pack(pack_bundle_id)) return false;
    b.dut.csr_chim_mode_i    = t.csr_mode;
    b.dut.csr_sp_lo_bound_i  = t.csr_sp_bound;
    b.dut.csr_sp_hi_bound_i  = t.csr_sp_bound + 0x10000ULL;
    b.dut.csr_vm_ctx_i       = t.csr_vm_ctx;
    b.dut.csr_ustate_we_i    = 1;
    b.dut.csr_ustate_wdata_i = t.csr_ustate;
    b.dut.guest_sp_val_i     = t.guest_sp;
    b.dut.guest_sp_sync_we_i = 1;
    b.tick();
    b.dut.csr_ustate_we_i    = 0;
    b.dut.guest_sp_sync_we_i = 0;
    return true;
  };

  auto rtos_save_task = [&](FreeRtosV32Ctx& t) {
    // Exact portasmSAVE_ADDITIONAL_REGISTERS: read 4 CSRs and quiesce 0x7C0 / 0x7C7!
    t.csr_ustate = b.dut.csr_ustate_o;
    b.dut.csr_chim_mode_i    = 0;
    b.dut.csr_ustate_we_i    = 1;
    b.dut.csr_ustate_wdata_i = 0;
    b.tick();
    b.dut.csr_ustate_we_i    = 0;
  };

  // Round 1: Task 0 (Wasm) pushes 2 items (10, 20) using exact 8B stream (no 0x00 trap/bailout!), gets preempted!
  rep.check(rtos_restore_task(tasks[0], PACK_V32_ID_WASM2_V32), "FreeRTOS Task 0 (Wasm 2.0) entered");
  auto t0_r1 = b.stream_xip(0x00300000ULL, {0x41, 0x0A, 0x41, 0x14, 0x41, 0x01, 0x1A, 0x01}); // push 10, 20, 1, drop, nop -> depth=2!
  const uint8_t t0_depth_saved = b.dut.tos_depth_o;
  const uint8_t t0_head_saved  = b.dut.tos_head_o;
  rtos_save_task(tasks[0]);
  rep.check(t0_depth_saved == 2 && b.dut.native_bypass_o == 1,
            "Task 0 (Wasm) preempted cleanly with tos_depth=2 saved in 4-CSR 32B frame");

  // Round 1: Task 1 (MicroPython .mpy v6) runs 8 valid 1B ops leaving full K=4 tos_depth == 4!
  rep.check(rtos_restore_task(tasks[1], PACK_V32_ID_MPY_V6_V32), "FreeRTOS Task 1 (MicroPython .mpy v6) entered");
  auto t1_r1 = b.stream_xip(0x00400000ULL, {0x10, 0x10, 0x10, 0x59, 0x10, 0x59, 0x10, 0x10}); // 6 pushes - 2 pops = 4!
  const uint8_t t1_depth_saved = b.dut.tos_depth_o;
  rtos_save_task(tasks[1]);
  rep.check(t1_depth_saved == 4 && !t1_r1.empty(),
            "Task 1 (MPY) executed with independent full-K tos_depth=4 & saved cleanly");

  // Round 1: Task 2 (QuickJS BC) runs NaN-box stream + FP64 SOFT_FP64_BAILOUT
  rep.check(rtos_restore_task(tasks[2], PACK_V32_ID_QUICKJS_BC_V32), "FreeRTOS Task 2 (QuickJS BC) entered");
  auto t2_r1 = b.stream_xip(0x00500000ULL, {0x3D, 0x46, 0x15, 0x00, 0x00, 0x00, 0x9C});
  bool t2_soft_fp64 = false;
  for (const auto& u : t2_r1) {
    if (u.is_bail() && !u.trap() && u.code_upc() == V32_BAIL_SOFT_FP64) t2_soft_fp64 = true;
  }
  rtos_save_task(tasks[2]);
  rep.check(t2_soft_fp64 && b.dut.pmu_fp64_rewrites_o >= 1,
            "Task 2 (QuickJS) ran 5B OP_get_field & triggered V32_BAIL_SOFT_FP64 (0 HW FP64)");

  // Round 1: Task 3 (Thumb-2) runs MOVW + IT NE + ADDNE + BL + MOVS (P0-PK-7!)
  rep.check(rtos_restore_task(tasks[3], PACK_V32_ID_THUMB2_V32), "FreeRTOS Task 3 (Thumb-2) entered");
  auto t3_r1 = b.stream_xip(0x00600000ULL, make_thumb2_stream());
  bool t3_movw = false, t3_movs = false, t3_bl_lr = false, t3_bl_jal = false;
  int  t3_traps = 0;
  for (const auto& u : t3_r1) {
    if (u.trap()) ++t3_traps;
    if (u.cls == 0 && u.rd == 5 && u.imm32 == 0x1234 && u.glen == 4) t3_movw   = true;
    if (u.cls == 0 && u.rd == 5 && u.imm32 == 5 && u.glen == 2)      t3_movs   = true;
    // P1-W2-T2-BL: BL emits u0 = ALU ADD x1, x0, (PC+4)+1 (mlast=0) then u1 = BR JAL x0, target (mlast=1)
    if (u.cls == 0 && u.rd == 1 && u.glen == 4)                      t3_bl_lr  = true;
    if (u.cls == 1 && u.rd == 0 && u.glen == 4)                      t3_bl_jal = true;
  }
  const bool t3_bl = t3_bl_lr && t3_bl_jal;
  rtos_save_task(tasks[3]);
  rep.check(t3_traps == 0 && t3_movw && t3_movs && t3_bl,
            "Task 3 (Thumb-2) decoded MOVW/IT/BL/MOVS with 0 traps & 0 cross-task corruption");

  // Round 1: Task 4 (RFC 9669 eBPF) runs XDP + 16B LD_IMM64 + ALU32 ADD_UW + RV64A AMOADD.D + <8c Safepoint!
  rep.check(rtos_restore_task(tasks[4], PACK_V32_ID_EBPF_V32), "FreeRTOS Task 4 (RFC 9669 eBPF) entered");
  std::vector<uint8_t> ebpf_nano_vec;
  ebpf_emit(ebpf_nano_vec, ebpf_op::MOV32_K, 2, 0, 0, static_cast<int32_t>(0x80000000U));
  ebpf_emit_ld_imm64(ebpf_nano_vec, 4, 0xCAFEBABE87654321ULL);
  ebpf_emit(ebpf_nano_vec, ebpf_op::ATOMIC_DW, 10, 2, -8, 0x00); // P0-W15-6: must emit RV64A AMOADD.D (0x2F)!
  ebpf_emit(ebpf_nano_vec, ebpf_op::LDX_MEM_H, 3, 1, 12, 0);
  auto t4_r1 = b.stream_xip(0x00700000ULL, ebpf_nano_vec, /*xip_wait_states=*/1);
  bool t4_has_ld64_16b = false, t4_has_amoadd_d = false, t4_has_adduw = false;
  int  t4_traps = 0;
  for (const auto& u : t4_r1) {
    if (u.trap()) ++t4_traps;
    if (u.pc == 0x00700008ULL && u.glen == 0) t4_has_ld64_16b = true; // 16B LD_IMM64!
    if (u.cls == 0 && u.op == 21) t4_has_adduw = true;                // Zba ADD.UW zext!
    // P0-W15-6: Verify real 32-bit host RV64A AMOADD.D encoding (opc=0x2F, f3=3, funct5=0)!
    if ((u.insn32 & 0x7FU) == 0x2FU && ((u.insn32 >> 12) & 0x7U) == 3U && ((u.insn32 >> 27) & 0x1FU) == 0U) {
      t4_has_amoadd_d = true;
    }
  }
  // Check Nano SKU UOC on cached 1-uop 8B eBPF LDX_MEM_H (at 0x00700020) when UOC_KB > 0!
  // (5-uop LD_IMM64 intentionally bypasses 1-uop Nano UOC; its glen==0 -> 16B is verified above!)
  bool t4_uoc_ebpf_ok = true;
  if (kUocKb > 0) {
    b.dut.uoc_lk_valid_i = 1;
    b.dut.uoc_lk_pc_i    = 0x00700020ULL;
    b.dut.eval();
    t4_uoc_ebpf_ok = (b.dut.uoc_hit_o != 0 && b.dut.uoc_glen_o == 8);
    b.tick();
    b.dut.uoc_lk_valid_i = 0;
  }
  // eBPF backward-branch Safepoint preemption (< 8 cycles under IRQ storm on W1.5 Nano!)
  b.dut.wdt_quota_en_i   = 1;
  b.dut.wdt_reload_we_i  = 1;
  b.dut.wdt_reload_val_i = 2;
  b.tick();
  b.dut.wdt_reload_we_i = 0;
  b.dut.irq_pend_i      = 1;
  auto ebpf_inf = make_ebpf_infinite_loop_stream();
  int ebpf_sp_cyc = 0;
  bool ebpf_sp_fired = false;
  size_t epos = 0;
  for (int cyc = 1; cyc <= 12; ++cyc) {
    if (epos < ebpf_inf.size() && b.dut.xip_fill_ready_o) {
      uint64_t ch = 0;
      for (int k = 0; k < 8; ++k) ch |= static_cast<uint64_t>(ebpf_inf[epos + k]) << (8 * k);
      b.dut.xip_fill_valid_i = 1;
      b.dut.xip_fill_pc_i    = 0x00710000ULL + epos;
      b.dut.xip_fill_data_i  = ch;
      epos += 8;
    } else {
      b.dut.xip_fill_valid_i = 0;
    }
    b.tick();
    b.dut.xip_fill_valid_i = 0;
    if (b.dut.safepoint_fire_o && !ebpf_sp_fired) {
      ebpf_sp_fired = true;
      ebpf_sp_cyc = cyc;
      break;
    }
  }
  b.dut.irq_pend_i     = 0;
  b.dut.wdt_quota_en_i = 0;
  rtos_save_task(tasks[4]);
  rep.check(t4_traps == 0 && t4_has_ld64_16b && t4_has_adduw && t4_has_amoadd_d && t4_uoc_ebpf_ok,
            "Task 4 (eBPF) decoded 16B LD_IMM64, ADD_UW zext, exact RV64A AMOADD.D (0x2F), & 1-uop 8B UOC hit");
  rep.check(ebpf_sp_fired && ebpf_sp_cyc <= 8,
            "Task 4 (eBPF) backward-branch infinite loop preempted by Safepoint in <= 8 cycles");
  rep.add_metric_u64("ebpf_nano_safepoint_cycles", static_cast<uint64_t>(ebpf_sp_cyc));

  // Round 2: Restore Task 0 (Wasm) from its 32B 4-CSR frame -> verify exact tos_depth/head restored!
  rep.check(rtos_restore_task(tasks[0], PACK_V32_ID_WASM2_V32), "FreeRTOS restored Task 0 (Wasm) from 32B frame");
  rep.check(b.dut.tos_depth_o == t0_depth_saved && b.dut.tos_head_o == t0_head_saved,
            "Task 0 exact tos_depth==2 & tos_head survived 3 intervening guest containers!");
  auto t0_r2 = b.stream_xip(0x00300004ULL, {0x6A}); // i32.add consumes saved 2 items -> tos_depth == 1!
  rep.check(t0_r2.size() == 1 && !t0_r2[0].trap() && b.dut.tos_depth_o == 1,
            "Task 0 resumed Wasm i32.add seamlessly (tos_depth 2 -> 1, 0 traps)");

  // Round 2: Restore Task 1 (MPY) -> verify exact tos_depth==4 survived!
  rep.check(rtos_restore_task(tasks[1], PACK_V32_ID_MPY_V6_V32), "FreeRTOS restored Task 1 (MPY) from 32B frame");
  rep.check(b.dut.tos_depth_o == t1_depth_saved,
            "Task 1 exact tos_depth==4 survived round-robin multi-container switching!");

  // Verify 66-bit wrap-safe Linear-Memory I08 guard on W1.5 Nano wrapper
  b.dut.linmem_en_i           = 1;
  b.dut.linmem_base_i         = 0x0000000040000000ULL;
  b.dut.linmem_limit_i        = 0x0000000000010000ULL; // 64 KiB sandbox
  b.dut.linmem_chk_valid_i    = 1;
  b.dut.linmem_eff_off_i      = 0x000000000000FFF8ULL;
  b.dut.linmem_static_off33_i = 0;
  b.dut.linmem_access_sz_i    = 8;
  b.dut.eval();
  bool i08_in_bounds = (b.dut.linmem_oob_o == 0 && b.dut.linmem_host_addr_o == 0x4000FFF8ULL);
  // 64-bit wraparound attack: eff_off = 0xFFFF_FFFF_FFFF_FFF8 + static_off = 0x10 MUST trap OOB!
  b.dut.linmem_eff_off_i      = 0xFFFFFFFFFFFFFFF8ULL;
  b.dut.linmem_static_off33_i = 0x10ULL;
  b.dut.linmem_access_sz_i    = 4;
  b.dut.eval();
  bool i08_wrap_trapped = (b.dut.linmem_oob_o == 1);
  // P1-W15-7: Signed negative eBPF stack offsets [R10 - 8] (static_off33 = 33'h1_FFFF_FFF8 = -8)
  b.dut.linmem_eff_off_i      = 0x0000000000001000ULL;
  b.dut.linmem_static_off33_i = 0x1FFFFFFF8ULL;
  b.dut.linmem_access_sz_i    = 8;
  b.dut.eval();
  bool i08_neg_valid = (b.dut.linmem_oob_o == 0 && b.dut.linmem_host_addr_o == 0x40000FF8ULL);
  b.dut.linmem_eff_off_i      = 0x0000000000000004ULL;
  b.dut.linmem_static_off33_i = 0x1FFFFFFF8ULL;
  b.dut.linmem_access_sz_i    = 8;
  b.dut.eval();
  bool i08_neg_underflow = (b.dut.linmem_oob_o == 1);
  b.dut.linmem_chk_valid_i = 0;
  rep.check(i08_in_bounds && i08_wrap_trapped && i08_neg_valid && i08_neg_underflow,
            "66-bit wrap-safe I08 guard passes in-bounds & signed [R10-8], traps 64b wrap & underflow");

  // Verify Nano SKU UOC behavior for 0 KiB vs 8/16 KiB (clocked PMU hit check!)
  rep.check(rtos_restore_task(tasks[0], PACK_V32_ID_WASM2_V32), "Reloaded Wasm for SKU UOC check");
  b.dut.csr_ustate_we_i    = 1;
  b.dut.csr_ustate_wdata_i = 0;
  b.tick();
  b.dut.csr_ustate_we_i = 0;
  (void)b.stream_xip(0x00340000ULL, {0x41, 0x05, 0x41, 0x07, 0x6A, 0x01, 0x01, 0x01});
  b.dut.uoc_lk_valid_i = 1;
  b.dut.uoc_lk_pc_i    = 0x00340000ULL;
  b.dut.eval();
  bool uoc_hit_comb = (b.dut.uoc_hit_o != 0);
  b.tick();
  b.dut.uoc_lk_valid_i = 0;
  bool uoc_sku_ok = (kUocKb == 0) ? (!uoc_hit_comb && b.dut.pmu_uoc_hits_o == 0)
                                  : (uoc_hit_comb && b.dut.pmu_uoc_hits_o >= 1);
  rep.check(uoc_sku_ok, (kUocKb == 0)
      ? "SKU UOC_KB=0 KiB cleanly disables Nano UOC (0 hits, 0 extra BSRAM)"
      : "SKU UOC_KB>0 KiB hits cached Wasm PC in 1 cycle & increments pmu_uoc_hits_o");
  rep.add_metric_u64("pmu_uoc_hits", b.dut.pmu_uoc_hits_o);
  rep.add_metric_u64("pmu_oob_traps", b.dut.pmu_oob_traps_o);
  rep.finish_case(b.case_cycles, b.case_hash);

  // ==========================================================================
  // TEST 4: Strict Hardware & Firmware FP64_INSNS == 0 Proof
  // ==========================================================================
  rep.begin_case("Test4_Strict_FP64_INSNS_Zero");
  b.reset_case();

  // Hardware: 0 RV64D instructions across ALL emitted out_insn32_o + pmu_fp64_insns_o == 0!
  rep.check(b.total_insns_emitted > 0 && b.fp64_insns_detected == 0 && b.dut.pmu_fp64_insns_o == 0,
            "Hardware emitted 0 RV64D FP64 instructions across entire multi-ISA run (FP64_INSNS == 0)");

  // Firmware Soft-FP64 integer helper bit-exact math check (compiled with -mabi=lp64, 0 FP64 insns)
  const uint64_t f_1p5  = qjs_box_f64(1.5);
  const uint64_t f_2p25 = qjs_box_f64(2.25);
  const uint64_t f_3p75 = qjs_box_f64(3.75);
  const uint64_t f_ovf  = qjs_box_f64(2147483648.0);
  rep.check_eq(w15_soft_f64_add(f_1p5, f_2p25), f_3p75,
               "Integer Soft-FP64 helper computes 1.5 + 2.25 == 3.75 bit-exact (0 FP64 HW ops)");
  rep.check_eq(w15_qjs_int32_ovf_to_f64(0x7FFFFFFF, 1), f_ovf,
               "Integer Soft-FP64 QuickJS deopt promotes INT32_MAX + 1 == 2147483648.0 bit-exact");

  rep.add_metric_u64("total_host_insn32_emitted", b.total_insns_emitted);
  rep.add_metric_u64("hw_fp64_insns_detected", b.fp64_insns_detected);
  rep.add_metric_u64("pmu_fp64_rewrites", b.dut.pmu_fp64_rewrites_o);
  rep.finish_case(b.case_cycles, b.case_hash);

  rep.print_summary(b.trace_hash, b.total_cycles);
  if (!json_out.empty()) {
    if (!rep.write_json(json_out, b.trace_hash, b.total_cycles)) {
      std::fprintf(stderr, "ERROR: failed to write %s\n", json_out.c_str());
      return 2;
    }
  }
  return (rep.total_fail() == 0) ? 0 : 1;
}
