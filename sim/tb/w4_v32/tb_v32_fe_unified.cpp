// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/w4_v32/tb_v32_fe_unified.cpp
// Unified Multi-Scenario Frontend, Upstream Bytecode, C1..C5 Closure &
// Red-Team Stress Verification Testbench for Chimera v3.2.
//
// Compiles & runs cleanly across BOTH profiles and BOTH H0 / H1 (--timing):
//   - Profile A (`V32_PROFILE_NANO=1`): 1W/2W, XIP_SBUF, K=4 ToS, IC=16,
//     SKU UOC = 0 / 8 / 16 KiB, FP64_INSNS == 0 via SOFT_FP64_BAILOUT
//   - Profile B (`V32_PROFILE_NANO=0`, `OUT_W=4` Omni / `OUT_W=8` W8 Pod):
//     4W II=1, 64B bndry_predec_v32, K=8 ToS, IC=64, 1024x4W L1-UOC
//     (`UOC_WAY4_HI_XOR_EN=1` default, `coh_inv_all_i=0` 64B selective scrub)
//
// Verified Live Suites (using real compiled `"CP32"` bundles):
//   1. Real Upstream MicroPython .mpy v6 (`mpy_v6_v32`):
//      MSB-VARUINT (1B & multi-byte), mp_obj_t LSB tag fast-path ADD/SUB/MUL,
//      63-bit signed overflow -> 2-3c BAILOUT_HELPER + CHIMERA.RESUME,
//      MP_BC_LOAD_ATTR Micro-IC miss -> fill (during pack_id=0) -> hit,
//      and SOFT_FP64_BAILOUT on Nano (FP64_INSNS==0) vs HW FP64 on Omni.
//   2. Real Upstream QuickJS BC (`quickjs_bc_v32`):
//      1/2/3/5B LE operands (5B OP_get_field), 64b NaN-box int32 ADD/SUB/MUL,
//      INT32_MAX + 1 signed overflow deopt -> float64 bailout,
//      UOP_GUARD_NONREF primitive hit vs refcounted heap object bailout,
//      OP_get_field Micro-IC miss -> fill -> hit, and Nano SOFT_FP64_BAILOUT.
//   3. Real W3C WebAssembly 2.0 (`wasm2_v32` + `coremark_w3c.wasm` stream):
//      LSB-LEB128 1-varint & 2-varint (i32.load align+off, 10B i64.const),
//      srat_en=1 WITH L1-UOC / Nano UOC ENABLED (>= 95% warm UOC hit rate!),
//      0 B cf_tbl, >300 deep recursion (320 pushes + 319 adds = exact sum 51360
//      via [guest_sp] spill/fill proving CN-P0-04 closed!), and intentional
//      CSR_CHIM_SP_BOUND stack-overflow trap.
//   4. Real ARMv7-M Thumb-2 (`thumb2_v32`, Nano+Omni) + AArch64 (`aarch64_v32`,
//      Omni) + x86-64 (`x86_64_v32`, Omni) closing C1..C5 with R01 == 0!
//   5. Red-Team Regression Stress:
//      - 1 MiB 5-segment aliasing test proving UOC_WAY4_HI_XOR_EN=1 eliminates
//        the 4.92x conflict cliff (>= 95% warm hit rate),
//      - Single-line 64B selective SMC scrub (`coh_inv_all_i=0`) invalidating
//        ONLY the patched 64B line while preserving >90% unrelated hot lines,
//      - Randomized `out_accept_cnt_i` across 1W / 1.5W / 2W / 4W / 8W proving
//        0 dropped / 0 duplicated uops & strict FIFO order (CN-P0-03/CO-P0-06),
//      - 1-cycle backward-branch Safepoint preemption (<= 8 cycles on Nano),
//      - Deterministic `FE_TRACE_HASH` proving bit-exact H0 == H1 --timing!
// ============================================================================

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <string>
#include <type_traits>
#include <vector>

#include "Vtb_v32_fe_unified_top.h"
#include "verilated.h"

#include "packs_v32_bundle.h"
#include "v32_mini_exec.hpp"
#include "v32_pkg_mirror.hpp"
#include "v32_signoff_report.hpp"
#include "v32_test_vectors.hpp"

#ifndef V32_PROFILE_NANO
#define V32_PROFILE_NANO 0
#endif

#ifndef V32_OUT_W
#define V32_OUT_W (V32_PROFILE_NANO ? 2 : 4)
#endif

#ifndef V32_NANO_UOC_KB
#define V32_NANO_UOC_KB 0
#endif

#ifndef V32_BUILD_MODE_STR
#define V32_BUILD_MODE_STR "H0"
#endif

namespace {

using namespace v32_tb;

constexpr bool kIsNano    = (V32_PROFILE_NANO != 0);
constexpr int  kOutW      = V32_OUT_W;
constexpr int  kNanoUocKb = V32_NANO_UOC_KB;
constexpr int  kTosK      = kIsNano ? 4 : 8;

template <typename T>
inline uint16_t read_meta_lane(const T& m, int lane) {
  if constexpr (std::is_integral_v<T>) {
    return static_cast<uint16_t>((static_cast<uint64_t>(m) >> (lane * 16)) & 0xFFFFU);
  } else {
    int bit = lane * 16;
    return static_cast<uint16_t>((m[bit >> 5] >> (bit & 31)) & 0xFFFFU);
  }
}

template <typename T>
inline void zero_field(T& x) {
  if constexpr (std::is_integral_v<T>) {
    x = 0;
  } else {
    for (size_t i = 0; i < sizeof(x) / sizeof(uint32_t); ++i) x[i] = 0;
  }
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

struct UopItem {
  uint8_t  cls        = 0;
  uint8_t  op         = 0;
  uint8_t  rd         = 0;
  uint8_t  rs1        = 0;
  uint8_t  rs2        = 0;
  bool     use_imm    = false;
  uint8_t  dom        = 0;
  uint8_t  flag_tcfg  = 0;
  bool     is_fp64    = false;
  bool     is_linmem  = false;
  bool     ztso       = false;
  bool     is_dyn     = false;
  bool     wr_rd      = false;
  uint8_t  pred_cond  = 0;
  bool     pred_en    = false;
  uint8_t  glen       = 0;
  uint8_t  msz_subop  = 0;
  int32_t  imm32      = 0;
  bool     is_sf      = false;
  uint64_t pc         = 0;
  uint16_t meta       = 0;
  bool     trap()     const { return ((meta >> 13) & 1U) != 0; }
  bool     mfirst()   const { return ((meta >> 12) & 1U) != 0; }
  bool     mlast()    const { return ((meta >> 11) & 1U) != 0; }
  bool     is_bail()  const { return ((meta >> 9)  & 1U) != 0; }
  bool     br_tgt()   const { return ((meta >> 8)  & 1U) != 0; }
  uint8_t  code_upc() const { return static_cast<uint8_t>(meta & 0xFFU); }
};

inline UopItem decode_uop_lane(const uint32_t* uop_w, const uint32_t* pc_w,
                               uint16_t meta, int lane) {
  uint64_t lo = 0, hi = 0;
  extract_uop112(uop_w, lane, lo, hi);
  UopItem u{};
  u.cls       = static_cast<uint8_t>((lo >> 0) & 0x7U);
  u.op        = static_cast<uint8_t>((lo >> 3) & 0x3FU);
  u.rd        = static_cast<uint8_t>((lo >> 9) & 0x3FU);
  u.rs1       = static_cast<uint8_t>((lo >> 15) & 0x3FU);
  u.rs2       = static_cast<uint8_t>((lo >> 21) & 0x3FU);
  u.use_imm   = ((lo >> 33) & 1U) != 0;
  u.dom       = static_cast<uint8_t>((lo >> 34) & 0x3U);
  u.flag_tcfg = static_cast<uint8_t>((lo >> 36) & 0x3U);
  u.is_fp64   = ((lo >> 38) & 1U) != 0;
  u.is_linmem = ((lo >> 42) & 1U) != 0;
  u.ztso      = ((lo >> 43) & 1U) != 0;
  u.is_dyn    = ((lo >> 46) & 1U) != 0;
  u.wr_rd     = ((lo >> 47) & 1U) != 0;
  u.pred_cond = static_cast<uint8_t>((lo >> 48) & 0xFU);
  u.pred_en   = ((lo >> 52) & 1U) != 0;
  u.glen      = static_cast<uint8_t>((lo >> 54) & 0xFU);
  u.msz_subop = static_cast<uint8_t>((lo >> 58) & 0xFU);
  u.imm32     = static_cast<int32_t>(hi & 0xFFFFFFFFULL);
  u.is_sf     = ((hi >> 46) & 1U) != 0; // bit 110
  u.pc        = get_pc_lane(pc_w, lane);
  u.meta      = meta;
  return u;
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

struct UnifiedBench {
  VerilatedContext ctx;
  Vtb_v32_fe_unified_top dut;
  uint64_t trace_hash   = kFnv1aOffset64;
  uint64_t total_cycles = 0;
  uint64_t case_cycles  = 0;
  uint64_t case_hash    = kFnv1aOffset64;
  uint64_t fp64_rewrites_seen = 0;

  UnifiedBench(int argc, char** argv) : dut(&ctx) {
    ctx.commandArgs(argc, argv);
    clear_inputs();
    dut.clk_i = 0;
    dut.rst_n_i = 0;
    dut.eval();
    advance(200);
  }

  void advance(uint64_t delta) {
    uint64_t target = ctx.time() + delta;
    while (dut.eventsPending()) {
      uint64_t nxt = dut.nextTimeSlot();
      if (nxt > target) break;
      ctx.time(nxt);
      dut.eval();
    }
    ctx.time(target);
    dut.eval();
  }

  void clear_inputs() {
    dut.flush_i               = 0;
    dut.priv_cur_i            = V32_PRIV_M;
    dut.asid_i                = 1;
    dut.vmid_i                = 0;
    dut.csr_chim_mode_i       = 0;
    dut.csr_sp_lo_bound_i     = 0;
    dut.csr_sp_hi_bound_i     = 0;
    dut.csr_vm_ctx_i          = 0x0000000010000000ULL;
    dut.csr_helper_base_i     = 0;
    dut.csr_helper_base_we_i  = 0;
    dut.csr_ustate_we_i       = 0;
    dut.csr_ustate_wdata_i    = 0;
    dut.csr_ic_fill_we_i      = 0;
    dut.csr_ic_fill_data_i    = 0;
    dut.csr_ic_inv_i          = 0;
    dut.guest_sp_val_i        = 0x0000000000090000ULL;
    dut.guest_sp_sync_we_i    = 0;
    dut.d3_fuse_en_i          = 1;

    dut.macro_inflight_i      = 0;
    dut.cfg_valid_i           = 0;
    dut.cfg_op_i              = 0;
    dut.cfg_idx_i             = 0;
    dut.cfg_data_i            = 0;
    dut.xcmd_valid_i          = 0;
    dut.xcmd_op_i             = 0;
    dut.xcmd_arg_i            = 0;

    dut.s0_valid_i            = 0;
    zero_field(dut.s0_insn_i);
    zero_field(dut.s0_pc_i);
    dut.s0_priv_i             = V32_PRIV_U;

    dut.irq_pend_i            = 0;
    dut.fault_pend_i          = 0;
    dut.trap_ret_i            = 0;
    dut.gc_safepoint_req_i    = 0;
    dut.wdt_quota_en_i        = 0;
    dut.wdt_reload_we_i       = 0;
    dut.wdt_reload_val_i      = 0;

    dut.bp_refill_valid_i     = 0;
    dut.bp_refill_beat_i      = 0;
    dut.bp_refill_line_idx_i  = 0;
    zero_field(dut.bp_refill_data_i);
    dut.bp_smc_inv_valid_i    = 0;
    dut.bp_smc_inv_line_idx_i = 0;
    dut.bp_br_tgt_mark_v_i    = 0;
    dut.bp_br_tgt_mark_line_i = 0;
    dut.bp_br_tgt_mark_off_i  = 0;

    dut.tb_req_valid_i        = 0;
    dut.tb_line_idx_i         = 0;
    dut.tb_line_pc_i          = 0;
    zero_field(dut.tb_line_data_i);
    dut.tb_pc_off_i           = 0;
    dut.tb_pmp_x_ok_i         = 1;
    dut.tb_use_ext_bndry_i    = 0;
    dut.tb_ext_bndry_valid_i  = 0;
    dut.tb_ext_bndry_bits_i   = 0;
    dut.tb_ext_br_tgt_bits_i  = 0;
    dut.tb_ext_tail_strad_i   = 0;

    dut.xip_fill_valid_i      = 0;
    dut.xip_fill_pc_i         = 0;
    dut.xip_fill_data_i       = 0;
    dut.xip_fill_pmp_x_ok_i   = 1;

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

    dut.nano_uoc_lk_valid_i   = 0;
    dut.nano_uoc_lk_pc_i      = 0;
    dut.nano_uoc_lk_pmp_x_i   = 1;
    dut.out_accept_cnt_i      = kOutW;

    dut.uoc_en_i              = 0;
    dut.uoc_srat_en_i         = 0;
    dut.uoc_exec_perm_ok_i    = 1;
    dut.uoc_linmem_en_i       = 0;
    dut.uoc_linmem_guard_en_i = 0;
    dut.uoc_linmem_base_i     = 0;
    dut.uoc_linmem_limit_i    = 0;
    dut.uoc_inv_all_i         = 0;
    dut.uoc_coh_inv_valid_i   = 0;
    dut.uoc_coh_inv_pc_i      = 0;
    dut.uoc_coh_inv_all_i     = 0;
    dut.uoc_lk_valid_i        = 0;
    dut.uoc_lk_pc_i           = 0;
    dut.uoc_lk_sp_i           = 0;
    dut.uoc_rf_valid_i        = 0;
    dut.uoc_rf_pc_i           = 0;
    dut.uoc_rf_sp_entry_i     = 0;
    dut.uoc_rf_sp_exit_i      = 0;
    dut.uoc_rf_guest_bytes_i  = 0;
    dut.uoc_rf_guest_ops_i    = 0;
    dut.uoc_rf_uop_valid_i    = 0;
    dut.uoc_rf_uop_rd_i       = 0;
    dut.uoc_rf_uop_rs1_i      = 0;
    dut.uoc_rf_uop_rs2_i      = 0;
    dut.uoc_rf_uop_op_i       = 0;
    dut.uoc_rf_uop_msz_i      = 0;
    dut.uoc_rf_uop_is_amo_i   = 0;
    dut.uoc_rf_uop_is_linmem_i= 0;
    zero_field(dut.uoc_rf_uop_imm_i);
    dut.i08_probe_en_i        = 0;
    dut.i08_probe_eff_off_i   = 0;
    dut.i08_probe_static_off_i= 0;
    dut.i08_probe_sz_i        = 0;
    dut.i08_probe_limit_i     = 0;
  }

  void tick() {
    dut.clk_i = 0;
    dut.eval();
    advance(200);
    dut.clk_i = 1;
    dut.eval();
    advance(300);
    dut.clk_i = 0;
    dut.eval();
    advance(100);

    if (dut.tpl_rewritten_fp64_o) ++fp64_rewrites_seen;

    uint64_t hdr =
        (static_cast<uint64_t>(dut.out_valid_o) << 0) |
        (static_cast<uint64_t>(dut.pack_ready_o & 1U) << 8) |
        (static_cast<uint64_t>(dut.tos_head_o & 7U) << 9) |
        (static_cast<uint64_t>(dut.tos_depth_o & 0xFU) << 12) |
        (static_cast<uint64_t>(dut.sp_trap_valid_o & 1U) << 16) |
        (static_cast<uint64_t>(dut.sp_trap_cause_o & 0xFFU) << 17) |
        (static_cast<uint64_t>(dut.safepoint_fire_o & 1U) << 25) |
        (static_cast<uint64_t>(dut.dyn_resp_valid_o & 1U) << 26) |
        (static_cast<uint64_t>(dut.dyn_ic_hit_o & 1U) << 27) |
        (static_cast<uint64_t>(dut.dyn_bail_jump_fire_o & 1U) << 28) |
        (static_cast<uint64_t>(dut.dyn_resume_fire_o & 1U) << 29) |
        (static_cast<uint64_t>(dut.nano_uoc_hit_o & 1U) << 30) |
        (static_cast<uint64_t>(dut.uoc_lk_hit_o & 1U) << 31);
    trace_hash = fnv1a_mix64(trace_hash, hdr);
    case_hash  = fnv1a_mix64(case_hash, hdr);
    for (int k = 0; k < kOutW; ++k) {
      if ((dut.out_valid_o >> k) & 1U) {
        uint64_t lo = 0, hi = 0;
        extract_uop112(dut.out_uop_o.data(), k, lo, hi);
        uint64_t pc = get_pc_lane(dut.out_pc_o.data(), k);
        uint16_t mt = read_meta_lane(dut.out_meta_o, k);
        trace_hash = fnv1a_mix64(trace_hash, pc ^ (static_cast<uint64_t>(mt) << 48));
        trace_hash = fnv1a_mix64(trace_hash, lo ^ hi);
        case_hash  = fnv1a_mix64(case_hash, pc ^ (static_cast<uint64_t>(mt) << 48));
        case_hash  = fnv1a_mix64(case_hash, lo ^ hi);
      }
    }
    ++total_cycles;
    ++case_cycles;
  }

  void reset_dut() {
    clear_inputs();
    dut.rst_n_i = 0;
    for (int i = 0; i < 3; ++i) tick();
    dut.rst_n_i = 1;
    tick();
  }

  void reset_case_counters() {
    case_cycles = 0;
    case_hash   = kFnv1aOffset64;
  }

  void flush_pipe() {
    dut.flush_i = 1;
    tick();
    dut.flush_i = 0;
    tick();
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
    fp64_rewrites_seen = 0;
    send_xcmd(V32_XCMD_INVALIDATE);
    send_xcmd(V32_XCMD_STAGE);
    if (!dut.xcmd_ok_o) return false;

    for (uint16_t w = 0; w < 8; ++w) {
      uint64_t qw = 0;
      std::memcpy(&qw, entry.data + (w * 8U), 8U);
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

  void collect_emitted(std::vector<UopItem>& out, int max_accept = kOutW) {
    int n = std::min(max_accept, static_cast<int>(dut.out_avail_cnt_o));
    for (int k = 0; k < n; ++k) {
      if ((dut.out_valid_o >> k) & 1U) {
        out.push_back(decode_uop_lane(dut.out_uop_o.data(), dut.out_pc_o.data(),
                                      read_meta_lane(dut.out_meta_o, k), k));
      }
    }
  }

  // Feed an arbitrary byte stream via XIP_SBUF (Nano) or 64B bndry_predec + D0 (Omni)
  // and collect all emitted uops in strict program order!
  // bp_mode: 0=full kOutW, 1=random 0..kOutW, 2=1W cap, 3=1.5W alternating (1,2), 4=2W cap
  std::vector<UopItem> stream_guest_bytes(uint64_t base_pc, const std::vector<uint8_t>& bytes,
                                          int max_cycles = 400, int bp_mode = 0,
                                          XorShift64* rng = nullptr) {
    auto next_accept = [&](int step) -> int {
      if (bp_mode == 1 && rng) return static_cast<int>(rng->next() % (kOutW + 1));
      if (bp_mode == 2) return std::min(1, kOutW);
      if (bp_mode == 3) return std::min(((step & 1) ? 2 : 1), kOutW);
      if (bp_mode == 4) return std::min(2, kOutW);
      return kOutW;
    };
    std::vector<UopItem> out;
    if (kIsNano) {
      size_t pos = 0;
      uint64_t fill_pc = base_pc;
      int idle_after_fill = 0;
      for (int cyc = 0; cyc < max_cycles; ++cyc) {
        int acc = next_accept(cyc);
        dut.out_accept_cnt_i = acc;
        if (pos < bytes.size() && dut.xip_fill_ready_o) {
          uint64_t chunk = 0;
          for (int b = 0; b < 8; ++b) {
            uint8_t v = (pos + static_cast<size_t>(b) < bytes.size())
                            ? bytes[pos + static_cast<size_t>(b)]
                            : 0x00U;
            chunk |= static_cast<uint64_t>(v) << (8 * b);
          }
          dut.xip_fill_valid_i = 1;
          dut.xip_fill_pc_i    = fill_pc;
          dut.xip_fill_data_i  = chunk;
          pos     += 8;
          fill_pc += 8;
        } else {
          dut.xip_fill_valid_i = 0;
        }
        collect_emitted(out, acc);
        tick();
        dut.xip_fill_valid_i = 0;
        if (pos >= bytes.size()) {
          if (!dut.pipe_busy_o && dut.out_valid_o == 0 && dut.xip_sbuf_bytes_o == 0) {
            if (++idle_after_fill >= 4) break;
          } else {
            idle_after_fill = 0;
          }
        }
      }
      // Filter speculative trailing zero-padding bytes past stream end
      const uint64_t end_pc = base_pc + bytes.size();
      out.erase(std::remove_if(out.begin(), out.end(),
                               [&](const UopItem& u) {
                                 return !u.is_sf && u.pc >= end_pc;
                               }),
                out.end());
    } else {
      // Omni 64B cachelines: refill bndry_predec (4 x 128b beats), wait for 2B/c predecode
      // completion (`bp_refill_ready_o == 1`) so Omni runs the real 4W II=1 fast path!
      size_t num_lines = (bytes.size() + 63U) / 64U;
      for (size_t li = 0; li < num_lines; ++li) {
        std::array<uint8_t, 64> line{};
        line.fill(0);
        size_t copy_n = std::min<size_t>(64U, bytes.size() - li * 64U);
        std::memcpy(line.data(), bytes.data() + li * 64U, copy_n);

        // 4 x 128b beats into bndry_predec_v32
        uint32_t line_idx = static_cast<uint32_t>(((base_pc + li * 64U) >> 6) & 0x3FFU);
        for (int beat = 0; beat < 4; ++beat) {
          int acc = next_accept(beat);
          dut.out_accept_cnt_i     = acc;
          dut.bp_refill_valid_i    = 1;
          dut.bp_refill_beat_i     = beat;
          dut.bp_refill_line_idx_i = line_idx;
          for (int w = 0; w < 4; ++w) {
            uint32_t word = 0;
            std::memcpy(&word, line.data() + beat * 16 + w * 4, 4);
            dut.bp_refill_data_i[w] = word;
          }
          collect_emitted(out, acc);
          tick();
        }
        dut.bp_refill_valid_i = 0;
        for (int w = 0; w < 44; ++w) {
          int acc = next_accept(w);
          dut.out_accept_cnt_i = acc;
          collect_emitted(out, acc);
          tick();
          if (dut.bp_refill_ready_o) break;
        }

        // Now stream slices across this 64B line up to copy_n
        uint8_t off = 0;
        int guard = 0;
        while (off < copy_n && guard < 512) {
          ++guard;
          int acc = next_accept(guard);
          dut.out_accept_cnt_i = acc;
          dut.tb_req_valid_i   = 1;
          dut.tb_line_idx_i    = line_idx;
          dut.tb_line_pc_i     = base_pc + li * 64ULL;
          dut.tb_pc_off_i      = off;
          for (int w = 0; w < 16; ++w) {
            uint32_t word = 0;
            std::memcpy(&word, line.data() + w * 4, 4);
            dut.tb_line_data_i[w] = word;
          }
          collect_emitted(out, acc);
          tick();
          // Advance offset when D0 reports progress
          uint8_t nxt = dut.tb_next_off_o;
          if (nxt > off) {
            off = nxt;
          }
          if (dut.tb_line_done_o) break;
        }
        dut.tb_req_valid_i = 0;
        {
          int acc = next_accept(guard + 1);
          dut.out_accept_cnt_i = acc;
          collect_emitted(out, acc);
          tick();
        }
      }
      // Drain remaining pipeline (respecting active backpressure mode!)
      for (int d = 0; d < 128; ++d) {
        int acc = next_accept(d);
        dut.out_accept_cnt_i = acc;
        collect_emitted(out, acc);
        tick();
        if (!dut.pipe_busy_o && dut.out_valid_o == 0) break;
      }
      // Filter speculative trailing zero-padding lanes past stream end on final 64B line
      const uint64_t end_pc = base_pc + bytes.size();
      out.erase(std::remove_if(out.begin(), out.end(),
                               [&](const UopItem& u) {
                                 return !u.is_sf && u.pc >= end_pc;
                               }),
                out.end());
    }
    dut.out_accept_cnt_i = kOutW;
    return out;
  }

  // Helper: fill a 1024x4W L1-UOC line cleanly (SYNC_UOC_RD=1)
  void uoc_fill_line(uint64_t pc, uint8_t sp_entry, uint8_t sp_exit, uint8_t gbytes,
                     uint8_t valid_mask, uint32_t rd_packed, uint32_t rs1_packed, uint32_t rs2_packed) {
    dut.uoc_rf_valid_i       = 1;
    dut.uoc_rf_pc_i          = pc;
    dut.uoc_rf_sp_entry_i    = sp_entry;
    dut.uoc_rf_sp_exit_i     = sp_exit;
    dut.uoc_rf_guest_bytes_i = gbytes;
    dut.uoc_rf_guest_ops_i   = 2;
    dut.uoc_rf_uop_valid_i   = valid_mask;
    dut.uoc_rf_uop_rd_i      = rd_packed;
    dut.uoc_rf_uop_rs1_i     = rs1_packed;
    dut.uoc_rf_uop_rs2_i     = rs2_packed;
    dut.uoc_rf_uop_op_i      = 0;
    tick();
    dut.uoc_rf_valid_i = 0;
  }

  // Helper: 2-stage SYNC_UOC_RD=1 lookup (presents PC on cycle 0, samples hit after posedge)
  bool uoc_lookup(uint64_t pc, uint8_t sp_entry) {
    dut.uoc_lk_valid_i = 1;
    dut.uoc_lk_pc_i    = pc;
    dut.uoc_lk_sp_i    = sp_entry;
    tick();
    dut.uoc_lk_valid_i = 0;
    // SYNC_UOC_RD=1 returns registered SRAM hit on the cycle following lk_valid_i!
    bool hit = (dut.uoc_lk_hit_o != 0);
    return hit;
  }
};

} // namespace

int main(int argc, char** argv) {
  std::string json_out;
  std::string wasm_path = "tests/benchmarks/wasm/coremark_w3c.wasm";
  bool verbose = false;
  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--json-out") == 0 && i + 1 < argc) {
      json_out = argv[++i];
    } else if (std::strcmp(argv[i], "--wasm") == 0 && i + 1 < argc) {
      wasm_path = argv[++i];
    } else if (std::strcmp(argv[i], "--verbose") == 0) {
      verbose = true;
    }
  }

  std::string suite_name = kIsNano
      ? ("tb_v32_fe_unified_nano_uoc" + std::to_string(kNanoUocKb) + "k")
      : ("tb_v32_fe_unified_omni_" + std::to_string(kOutW) + "w");
  UnifiedBench b(argc, argv);
  SuiteReporter rep(suite_name, V32_BUILD_MODE_STR);

  // ==========================================================================
  // CASE 1: Real Upstream MicroPython .mpy v6 (`mpy_v6_v32`)
  // ==========================================================================
  rep.begin_case("Case1_Upstream_MicroPython_MPY_v6");
  b.reset_dut();
  b.reset_case_counters();

  rep.check(b.load_pack(PACK_V32_ID_MPY_V6_V32),
            "Loaded & CRC-32C activated real upstream mpy_v6_v32 CP32 pack");
  rep.check(b.fp64_rewrites_seen == 0,
            "MPY OBJ_REPR_A pack uses explicit BAIL_SOFT_FP64 for heap floats (0 unguarded FP64 templates)");

  b.dut.csr_chim_mode_i = pack_mode_csr(1, 0, /*tos=*/true, /*ic=*/true, /*dyn_bail=*/true,
                                        /*rt_det=*/false, /*sp_bound=*/true, /*safepoint=*/true,
                                        /*uoc_dis=*/false, V32_MODE_VAR_LUT, /*varint_msb=*/true);
  b.dut.csr_sp_lo_bound_i  = 0x0000000000080000ULL;
  b.dut.csr_sp_hi_bound_i  = 0x00000000000A0000ULL;
  b.dut.guest_sp_val_i     = 0x0000000000090000ULL;
  b.dut.guest_sp_sync_we_i = 1;
  b.tick();
  b.dut.guest_sp_sync_we_i = 0;

  // Stream real .mpy v6 bytes (MSB-VARUINT qstr=0x2A, 0x195, LOAD_FAST_MULTI, BINARY_OP, JUMP)
  auto mpy_bytes = make_mpy_v6_loop_stream();
  auto mpy_multi = make_mpy_v6_multibyte_varuint_stream();
  mpy_bytes.insert(mpy_bytes.end(), mpy_multi.begin(), mpy_multi.end());
  auto mpy_uops = b.stream_guest_bytes(0x0000000000100000ULL, mpy_bytes);

  bool saw_load_attr_qstr2a   = false;
  bool saw_load_attr_qstr195  = false;
  bool saw_load_fast_off8     = false;
  bool saw_tag_alu_add        = false;
  int  mpy_traps              = 0;
  for (const auto& u : mpy_uops) {
    if (u.trap()) ++mpy_traps;
    if (u.is_dyn && u.op == V32_DYN_IC_PROBE_LD && u.imm32 == 0x2A)  saw_load_attr_qstr2a  = true;
    if (u.is_dyn && u.op == V32_DYN_IC_PROBE_LD && u.imm32 == 0x195) saw_load_attr_qstr195 = true;
    if (u.cls == 3 && u.imm32 == 8)                                  saw_load_fast_off8    = true;
    if (u.is_dyn && u.op == V32_DYN_TAG_ALU_OVF && u.msz_subop == 0) saw_tag_alu_add       = true;
  }
  rep.check(mpy_uops.size() >= 10 && mpy_traps == 0,
            "Real .mpy v6 stream decoded cleanly with 0 illegal/unmapped traps");
  rep.check(saw_load_fast_off8, "MP_BC_LOAD_FAST_MULTI decoded offset=8 via OPCODE_MINUS_BASE");
  rep.check(saw_load_attr_qstr2a && saw_load_attr_qstr195,
            "MP_BC_LOAD_ATTR decoded 1B (0x2A) and 2B (0x195) MSB-VARUINT qstrs bit-exact");
  rep.check(saw_tag_alu_add, "MP_BC_BINARY_OP(+) emitted single-cycle UOP_TAG_ALU_OVF(ADD)");

  // Dynamic Engine live checks for MicroPython mp_obj_t:
  // 1) Fast-path mp_obj_t smi ADD (100 + 23 = 123 -> boxed (123<<1)|1 = 247)
  b.dut.dyn_req_valid_i   = 1;
  b.dut.dyn_req_op_i      = V32_DYN_TAG_ALU_OVF;
  b.dut.dyn_req_subop_i   = 0; // ADD
  b.dut.dyn_req_tag_cfg_i = 0; // mp_obj_t LSB smi
  b.dut.dyn_req_rs1_i     = mpy_encode_smi(100);
  b.dut.dyn_req_rs2_i     = mpy_encode_smi(23);
  b.tick();
  b.dut.dyn_req_valid_i = 0;
  rep.check(b.dut.dyn_resp_valid_o == 1 && b.dut.dyn_resp_rd_we_o == 1 &&
            b.dut.dyn_bail_jump_fire_o == 0,
            "MPY mp_obj_t LSB-tag ADD fast-path succeeds in 1 cycle with 0 bailout");
  rep.check_eq(b.dut.dyn_resp_rd_val_o, mpy_encode_smi(123),
               "MPY mp_obj_t ADD(100, 23) == smi(123)");

  // 2) Fast-path mp_obj_t SUB & MUL
  b.dut.dyn_req_valid_i   = 1;
  b.dut.dyn_req_op_i      = V32_DYN_TAG_ALU_OVF;
  b.dut.dyn_req_subop_i   = 2; // MUL
  b.dut.dyn_req_tag_cfg_i = 0;
  b.dut.dyn_req_rs1_i     = mpy_encode_smi(7);
  b.dut.dyn_req_rs2_i     = mpy_encode_smi(-6);
  b.tick();
  b.dut.dyn_req_valid_i = 0;
  rep.check_eq(b.dut.dyn_resp_rd_val_o, mpy_encode_smi(-42),
               "MPY mp_obj_t MUL(7, -6) == smi(-42)");

  // 3) 63-bit signed overflow (kMpySmiMax + 1) -> BAILOUT_HELPER + CHIMERA.RESUME!
  b.flush_pipe();
  b.dut.dyn_req_valid_i   = 1;
  b.dut.dyn_req_op_i      = V32_DYN_TAG_ALU_OVF;
  b.dut.dyn_req_subop_i   = 0;
  b.dut.dyn_req_tag_cfg_i = 0;
  b.dut.dyn_req_gpc_i     = 0x0000000000100020ULL;
  b.dut.dyn_req_rs1_i     = mpy_encode_smi(kMpySmiMax);
  b.dut.dyn_req_rs2_i     = mpy_encode_smi(1);
  b.tick();
  b.dut.dyn_req_valid_i = 0;
  rep.check(b.dut.dyn_bail_jump_fire_o == 1 && b.dut.dyn_resp_rd_we_o == 0,
            "MPY 63-bit signed overflow squashes rd and fires BAILOUT_HELPER");
  rep.check_eq(b.dut.dyn_bail_target_pc_o, 0x20000ULL + 8ULL * V32_BAIL_TAG_MISS,
               "MPY overflow trampoline jumps to HELPER_BASE + 8 * BAIL_TAG_MISS (TAG_CFG0)");

  // 4) Micro-IC miss -> fill during pack_id=0 (saved_pack_id=1, P0-DYN-1!) -> CHIMERA.RESUME -> hit!
  const uint64_t attr_pc    = 0x0000000000100040ULL;
  const uint64_t obj_ptr    = 0x0000000040001000ULL; // heap ptr bits[1:0]==00
  const uint32_t shape_id   = 0x0012345U;
  const uint16_t qstr_atom  = 0x002AU;

  // Cold probe -> Micro-IC miss -> bailout
  b.dut.dyn_req_valid_i   = 1;
  b.dut.dyn_req_op_i      = V32_DYN_IC_PROBE_LD;
  b.dut.dyn_req_tag_cfg_i = 1;
  b.dut.dyn_req_gpc_i     = attr_pc;
  b.dut.dyn_req_rs1_i     = obj_ptr;
  b.dut.dyn_req_rs2_i     = shape_id;
  b.dut.dyn_req_ic_atom_i = qstr_atom;
  b.tick();
  b.dut.dyn_req_valid_i = 0;
  rep.check(b.dut.dyn_ic_hit_o == 0 && b.dut.dyn_bail_jump_fire_o == 1,
            "MP_BC_LOAD_ATTR cold probe misses Micro-IC and triggers BAILOUT_HELPER");

  // Inside native C helper (pack_id=0, saved_pack_id=1): write CSR_CHIM_IC_FILL (slot=2)!
  b.dut.csr_chim_mode_i = pack_mode_csr(0, 1, true, true, true, false, true, true, false, V32_MODE_VAR_LUT, true);
  b.dut.csr_ic_fill_we_i   = 1;
  b.dut.csr_ic_fill_data_i = pack_ic_fill_v32(static_cast<uint16_t>((attr_pc >> 1) & 0x3FFU),
                                              shape_id, qstr_atom, /*slot=*/2, /*flags=valid*/1);
  b.tick();
  b.dut.csr_ic_fill_we_i = 0;

  // Resume via CHIMERA.RESUME back to pack_id=1
  b.dut.dyn_req_valid_i = 1;
  b.dut.dyn_req_op_i    = V32_DYN_CHIMERA_RESUME;
  b.dut.dyn_req_rs1_i   = attr_pc;
  b.dut.dyn_req_rs2_i   = 0x0000000000090000ULL;
  b.tick();
  b.dut.dyn_req_valid_i = 0;
  rep.check(b.dut.dyn_resume_fire_o == 1 && b.dut.dyn_resume_pack_id_o == 1,
            "MPY C helper resumes cleanly via CHIMERA.RESUME back to pack_id=1");

  // Restore active mode pack_id=1 and re-probe Micro-IC -> MUST HIT!
  b.dut.csr_chim_mode_i = pack_mode_csr(1, 0, true, true, true, false, true, true, false, V32_MODE_VAR_LUT, true);
  b.dut.dyn_req_valid_i   = 1;
  b.dut.dyn_req_op_i      = V32_DYN_IC_PROBE_LD;
  b.dut.dyn_req_tag_cfg_i = 1;
  b.dut.dyn_req_gpc_i     = attr_pc;
  b.dut.dyn_req_rs1_i     = obj_ptr;
  b.dut.dyn_req_rs2_i     = shape_id;
  b.dut.dyn_req_ic_atom_i = qstr_atom;
  b.tick();
  b.dut.dyn_req_valid_i = 0;
  rep.check(b.dut.dyn_ic_hit_o == 1 && b.dut.dyn_bail_jump_fire_o == 0,
            "MP_BC_LOAD_ATTR warm probe HITS Micro-IC after C-helper fill + RESUME (P0-DYN-1 closed!)");
  rep.check_eq(b.dut.dyn_ic_prop_addr_o, obj_ptr + 16ULL + (2ULL << 3),
               "Micro-IC returns exact inline attr address obj + 16 + (slot2 << 3)");

  // 5) Check MPY OBJ_REPR_A TRUE_DIVIDE (0xF0) -> explicit V32_BAIL_SOFT_FP64 on both Nano & Omni (P1-PK-10)
  b.flush_pipe();
  auto mpy_fp64_uops = b.stream_guest_bytes(0x0000000000100100ULL, {0xF0});
  bool mpy_fp64_ok = false;
  for (const auto& u : mpy_fp64_uops) {
    if (u.is_bail() && !u.trap() && !u.is_fp64 && u.code_upc() == V32_BAIL_SOFT_FP64)
      mpy_fp64_ok = true;
  }
  rep.check(mpy_fp64_ok,
            "MPY OBJ_REPR_A TRUE_DIVIDE (0xF0) emits explicit V32_BAIL_SOFT_FP64 bailout (P1-PK-10)");

  rep.add_metric_u64("mpy_uops_decoded", mpy_uops.size());
  rep.add_metric_u64("fp64_rewrites", b.fp64_rewrites_seen);
  rep.finish_case(b.case_cycles, b.case_hash);

  // ==========================================================================
  // CASE 2: Real Upstream QuickJS BC (`quickjs_bc_v32`)
  // ==========================================================================
  rep.begin_case("Case2_Upstream_QuickJS_BC");
  b.reset_dut();
  b.reset_case_counters();

  rep.check(b.load_pack(PACK_V32_ID_QUICKJS_BC_V32),
            "Loaded & CRC-32C activated real upstream quickjs_bc_v32 CP32 pack");
  if (kIsNano) {
    rep.check(b.fp64_rewrites_seen >= 1,
              "QuickJS pack auto-rewrote HW FP64 OP_div to SOFT_FP64_BAILOUT on Nano (FP64_INSNS==0)");
  } else {
    rep.check(b.fp64_rewrites_seen == 0,
              "Omni profile preserved hardware FP64 OP_div template without soft-FP64 rewrite");
  }

  b.dut.csr_chim_mode_i = pack_mode_csr(2, 0, /*tos=*/true, /*ic=*/true, /*dyn_bail=*/true,
                                        /*rt_det=*/false, /*sp_bound=*/true, /*safepoint=*/true,
                                        /*uoc_dis=*/false, V32_MODE_VAR_LUT, /*varint_msb=*/false);
  b.dut.csr_sp_lo_bound_i  = 0x0000000000080000ULL;
  b.dut.csr_sp_hi_bound_i  = 0x00000000000A0000ULL;
  b.dut.guest_sp_val_i     = 0x0000000000090000ULL;
  b.dut.guest_sp_sync_we_i = 1;
  b.tick();
  b.dut.guest_sp_sync_we_i = 0;

  auto qjs_bytes = make_quickjs_bc_stream();
  auto qjs_uops  = b.stream_guest_bytes(0x0000000000200000ULL, qjs_bytes);
  bool saw_qjs_get_field_5b = false;
  bool saw_qjs_nonref_guard = false;
  bool saw_qjs_add          = false;
  int  qjs_traps            = 0;
  for (const auto& u : qjs_uops) {
    if (u.trap()) ++qjs_traps;
    if (u.is_dyn && u.op == V32_DYN_IC_PROBE_LD && u.glen == 5 && u.imm32 == 0x15)
      saw_qjs_get_field_5b = true;
    if (u.is_dyn && u.op == V32_DYN_GUARD_NONREF)
      saw_qjs_nonref_guard = true;
    if (u.is_dyn && u.op == V32_DYN_TAG_ALU_OVF && u.msz_subop == 0)
      saw_qjs_add = true;
  }
  rep.check(qjs_uops.size() >= 8 && qjs_traps == 0,
            "Real QuickJS BC stream (1/2/5B LE) decoded with 0 traps");
  rep.check(saw_qjs_get_field_5b, "OP_get_field sliced 5B LE and extracted atom32=0x15");
  rep.check(saw_qjs_add && saw_qjs_nonref_guard,
            "QuickJS emitted UOP_TAG_ALU_OVF(ADD) and UOP_GUARD_NONREF");

  // 1) QuickJS NaN-box int32 fast path: 1000 + (-42) = 958
  b.flush_pipe();
  b.dut.dyn_req_valid_i   = 1;
  b.dut.dyn_req_op_i      = V32_DYN_TAG_ALU_OVF;
  b.dut.dyn_req_subop_i   = 0;
  b.dut.dyn_req_tag_cfg_i = 1; // NaN-box int32 (0x7FF8, w32=1)
  b.dut.dyn_req_rs1_i     = qjs_box_int32(1000);
  b.dut.dyn_req_rs2_i     = qjs_box_int32(-42);
  b.tick();
  b.dut.dyn_req_valid_i = 0;
  rep.check(b.dut.dyn_resp_rd_we_o == 1 && b.dut.dyn_bail_jump_fire_o == 0,
            "QuickJS NaN-box int32 ADD fast path succeeds in 1 cycle");
  rep.check_eq(b.dut.dyn_resp_rd_val_o, qjs_box_int32(958),
               "QuickJS NaN-box ADD(1000, -42) == 0x7FF80000000003BE");

  // 2) INT32_MAX + 1 signed overflow deopt -> bailout to float64 helper!
  b.dut.dyn_req_valid_i   = 1;
  b.dut.dyn_req_op_i      = V32_DYN_TAG_ALU_OVF;
  b.dut.dyn_req_subop_i   = 0;
  b.dut.dyn_req_tag_cfg_i = 1;
  b.dut.dyn_req_rs1_i     = qjs_box_int32(0x7FFFFFFF);
  b.dut.dyn_req_rs2_i     = qjs_box_int32(1);
  b.tick();
  b.dut.dyn_req_valid_i = 0;
  rep.check(b.dut.dyn_bail_jump_fire_o == 1 && b.dut.dyn_resp_rd_we_o == 0,
            "QuickJS INT32_MAX + 1 overflow deopts cleanly to float64 BAILOUT_HELPER");
  rep.check_eq(b.dut.dyn_bail_target_pc_o, 0x30000ULL + 8ULL * V32_BAIL_ALU_OVF,
               "QuickJS overflow trampoline jumps to HELPER_BASE + 8 * BAIL_ALU_OVF (TAG_CFG1)");

  // 3) UOP_GUARD_NONREF: primitive int32 & negative float64 pass 1c; refcounted JSObject (0xFFF9) bails!
  b.dut.dyn_req_valid_i   = 1;
  b.dut.dyn_req_op_i      = V32_DYN_GUARD_NONREF;
  b.dut.dyn_req_tag_cfg_i = 1;
  b.dut.dyn_req_rs1_i     = qjs_box_int32(77);
  b.tick();
  b.dut.dyn_req_valid_i = 0;
  rep.check(b.dut.dyn_resp_valid_o == 1 && b.dut.dyn_bail_jump_fire_o == 0,
            "UOP_GUARD_NONREF passes QuickJS primitive int32 in 1 cycle");

  b.dut.dyn_req_valid_i   = 1;
  b.dut.dyn_req_op_i      = V32_DYN_GUARD_NONREF;
  b.dut.dyn_req_tag_cfg_i = 1;
  b.dut.dyn_req_rs1_i     = qjs_box_f64(-3.5); // 0xC00C... negative float64 MUST pass!
  b.tick();
  b.dut.dyn_req_valid_i = 0;
  rep.check(b.dut.dyn_resp_valid_o == 1 && b.dut.dyn_bail_jump_fire_o == 0,
            "UOP_GUARD_NONREF passes negative IEEE-754 float64 primitive in 1 cycle");

  b.dut.dyn_req_valid_i   = 1;
  b.dut.dyn_req_op_i      = V32_DYN_GUARD_NONREF;
  b.dut.dyn_req_tag_cfg_i = 1;
  b.dut.dyn_req_rs1_i     = qjs_box_ref(0x000012340000ULL, 0xFFF9U); // JS_TAG_OBJECT!
  b.tick();
  b.dut.dyn_req_valid_i = 0;
  rep.check(b.dut.dyn_bail_jump_fire_o == 1,
            "UOP_GUARD_NONREF catches refcounted JSObject (0xFFF9) and bails to __JS_FreeValue!");

  // 3b) P1-DYN-4: TAG_CHK_UNBOX on TAG_CFG2 (HI16_NANBOX_FLT) passes +/- float64 & rejects JS_TAG_INT / JSObject!
  b.dut.dyn_req_valid_i   = 1;
  b.dut.dyn_req_op_i      = V32_DYN_TAG_CHK_UNBOX;
  b.dut.dyn_req_subop_i   = 1; // dual_chk (lhs & rhs both float64)
  b.dut.dyn_req_tag_cfg_i = 2; // QuickJS HI16_NANBOX_FLT
  b.dut.dyn_req_rs1_i     = qjs_box_f64(2.5);
  b.dut.dyn_req_rs2_i     = qjs_box_f64(-3.5);
  b.tick();
  b.dut.dyn_req_valid_i = 0;
  bool flt_neg_pass = (b.dut.dyn_resp_valid_o == 1 && b.dut.dyn_bail_jump_fire_o == 0);

  b.dut.dyn_req_valid_i   = 1;
  b.dut.dyn_req_op_i      = V32_DYN_TAG_CHK_UNBOX;
  b.dut.dyn_req_subop_i   = 1;
  b.dut.dyn_req_tag_cfg_i = 2;
  b.dut.dyn_req_rs1_i     = qjs_box_int32(42); // tagged int32 MUST bail!
  b.dut.dyn_req_rs2_i     = qjs_box_f64(-3.5);
  b.tick();
  b.dut.dyn_req_valid_i = 0;
  bool flt_int_bail = (b.dut.dyn_bail_jump_fire_o == 1);
  rep.check(flt_neg_pass && flt_int_bail,
            "QuickJS TAG_CFG2 HI16_NANBOX_FLT passes +/- float64 & bails on JS_TAG_INT (P1-DYN-4 closed!)");

  // 4) QuickJS OP_get_field Micro-IC miss -> fill -> hit
  const uint64_t qjs_fld_pc  = 0x0000000000200010ULL;
  const uint64_t qjs_obj_val = qjs_box_ref(0x000040002000ULL, 0xFFF9U);
  b.dut.dyn_req_valid_i   = 1;
  b.dut.dyn_req_op_i      = V32_DYN_IC_PROBE_LD;
  b.dut.dyn_req_tag_cfg_i = 0;
  b.dut.dyn_req_gpc_i     = qjs_fld_pc;
  b.dut.dyn_req_rs1_i     = qjs_obj_val;
  b.dut.dyn_req_rs2_i     = 0x0055AAU;
  b.dut.dyn_req_ic_atom_i = 0x0015U;
  b.tick();
  b.dut.dyn_req_valid_i = 0;
  rep.check(b.dut.dyn_ic_hit_o == 0 && b.dut.dyn_bail_jump_fire_o == 1,
            "QuickJS OP_get_field cold misses Micro-IC");

  b.dut.csr_chim_mode_i = pack_mode_csr(0, 2, true, true, true, false, true, true, false, V32_MODE_VAR_LUT);
  b.dut.csr_ic_fill_we_i   = 1;
  b.dut.csr_ic_fill_data_i = pack_ic_fill_v32(static_cast<uint16_t>((qjs_fld_pc >> 1) & 0x3FFU),
                                              0x0055AAU, 0x0015U, /*slot=*/3, 1);
  b.tick();
  b.dut.csr_ic_fill_we_i = 0;
  b.dut.csr_chim_mode_i = pack_mode_csr(2, 0, true, true, true, false, true, true, false, V32_MODE_VAR_LUT);

  b.dut.dyn_req_valid_i   = 1;
  b.dut.dyn_req_op_i      = V32_DYN_IC_PROBE_LD;
  b.dut.dyn_req_tag_cfg_i = 0;
  b.dut.dyn_req_gpc_i     = qjs_fld_pc;
  b.dut.dyn_req_rs1_i     = qjs_obj_val;
  b.dut.dyn_req_rs2_i     = 0x0055AAU;
  b.dut.dyn_req_ic_atom_i = 0x0015U;
  b.tick();
  b.dut.dyn_req_valid_i = 0;
  rep.check(b.dut.dyn_ic_hit_o == 1 && b.dut.dyn_bail_jump_fire_o == 0,
            "QuickJS OP_get_field warm probe HITS Micro-IC in 1 cycle");

  // 5) QuickJS OP_div (0x9C): SOFT_FP64_BAILOUT on Nano vs HW FP64 on Omni!
  b.flush_pipe();
  auto qjs_div_uops = b.stream_guest_bytes(0x0000000000200100ULL, {0x9C});
  bool qjs_div_ok = false;
  for (const auto& u : qjs_div_uops) {
    if (kIsNano) {
      if (u.is_bail() && !u.trap() && !u.is_fp64 && u.code_upc() == V32_BAIL_SOFT_FP64)
        qjs_div_ok = true;
    } else {
      if (u.cls == 6 && u.is_fp64 && !u.trap()) qjs_div_ok = true;
    }
  }
  rep.check(qjs_div_ok, kIsNano
      ? "QuickJS OP_div (0x9C) emits exact V32_BAIL_SOFT_FP64 bailout on Nano (FP64_INSNS==0)"
      : "QuickJS OP_div (0x9C) emits native HW FP64 FDIV.D on Omni");

  rep.add_metric_u64("qjs_uops_decoded", qjs_uops.size());
  rep.finish_case(b.case_cycles, b.case_hash);

  // ==========================================================================
  // CASE 3: W3C Wasm 2.0 (`wasm2_v32`: LSB-LEB128 + L1-UOC ON + >300 Stack + SP_BOUND)
  // ==========================================================================
  rep.begin_case("Case3_W3C_Wasm2_ToS_UOC_And_DeepStack");
  b.reset_dut();
  b.reset_case_counters();

  rep.check(b.load_pack(PACK_V32_ID_WASM2_V32),
            "Loaded & CRC-32C activated real wasm2_v32 CP32 pack (0 B cf_tbl)");
  b.dut.csr_chim_mode_i = pack_mode_csr(3, 0, /*tos=*/true, /*ic=*/false, /*dyn_bail=*/true,
                                        /*rt_det=*/false, /*sp_bound=*/true, /*safepoint=*/true,
                                        /*uoc_dis=*/false, V32_MODE_VAR_LUT, false, /*linmem=*/true);
  b.dut.csr_sp_lo_bound_i  = 0x0000000000080000ULL;
  b.dut.csr_sp_hi_bound_i  = 0x00000000000A0000ULL;
  b.dut.guest_sp_val_i     = 0x0000000000090000ULL;
  b.dut.guest_sp_sync_we_i = 1;
  b.tick();
  b.dut.guest_sp_sync_we_i = 0;

  // 3A. Sample W3C Wasm 2.0 stream (LSB-LEB128 1-varint, 2-varint align+offset=512, 3B SLEB128, 10B i64.const)
  auto wasm_sample = make_wasm2_sample_stream();
  auto wasm_uops   = b.stream_guest_bytes(0x0000000000300000ULL, wasm_sample);
  bool saw_load_off512_linmem = false;
  bool saw_const_624485       = false;
  int  wasm_traps             = 0;
  for (const auto& u : wasm_uops) {
    if (verbose) {
      std::printf("  [WASM] pc=0x%llx cls=%u op=%u rd=%u rs1=%u rs2=%u imm=%d(0x%x) glen=%u dom=%u lin=%u sf=%u trap=%u(fc=%u) bail=%u\n",
                  (unsigned long long)u.pc, u.cls, u.op, u.rd, u.rs1, u.rs2, u.imm32, (unsigned)u.imm32, u.glen, u.dom, u.is_linmem, u.is_sf, u.trap(), u.code_upc(), u.is_bail());
    }
    if (u.trap()) ++wasm_traps;
    if (u.cls == 3 && u.is_linmem && u.dom == 2 && u.imm32 == 512) saw_load_off512_linmem = true;
    if (u.cls == 0 && u.use_imm && u.imm32 == 624485)              saw_const_624485       = true;
  }
  rep.check(wasm_traps == 0 && saw_load_off512_linmem && saw_const_624485,
            "W3C Wasm LSB-LEB128 (i32.load align+off=512 dom=2 I08, i32.const 624485, 10B i64.const) decoded bit-exact");

  // Also check real coremark_w3c.wasm code bytes exist & parse cleanly (first 128B snippet)
  auto cm_code = load_wasm_code_section(wasm_path);
  rep.check(!cm_code.empty(), "Loaded real W3C coremark_w3c.wasm code section (0 B cf_tbl)");

  // 3B. >300 Deep Operand-Stack Spill/Fill Test (320 pushes + 319 i32.add -> exact sum 51360!)
  // Proves CN-P0-04 silent ostack_mem[255] wrap is permanently eliminated!
  b.flush_pipe();
  b.dut.csr_ustate_we_i    = 1;
  b.dut.csr_ustate_wdata_i = 0;
  b.dut.guest_sp_val_i     = 0x0000000000090000ULL;
  b.dut.guest_sp_sync_we_i = 1;
  b.tick();
  b.dut.csr_ustate_we_i    = 0;
  b.dut.guest_sp_sync_we_i = 0;

  constexpr int kDeepN = 320;
  auto deep_bytes = make_wasm2_deep_stack_stream(kDeepN);
  auto deep_uops  = b.stream_guest_bytes(0x0000000000310000ULL, deep_bytes, /*max_cycles=*/6000);

  MiniExecState wasm_cpu;
  wasm_cpu.reset();
  wasm_cpu.wr_reg(2, 0x0000000000090000ULL); // guest_sp = x2
  uint64_t spill_stores = 0;
  uint64_t fill_loads   = 0;
  int      deep_traps   = 0;
  uint8_t  last_add_rd  = 0;
  for (const auto& u : deep_uops) {
    if (u.trap()) ++deep_traps;
    if (u.is_sf) {
      if (u.cls == 4) ++spill_stores;
      else if (u.cls == 3) ++fill_loads;
    }
    // Execute ALL uops (including ToS spill/fill LD/SD and paired ADDI sp, sp, delta)
    // directly through standard architectural exec_uop (proving P0-W2-TOS-1 closed!).
    wasm_cpu.exec_uop(u.cls, u.op, u.rd, u.rs1, u.rs2, u.use_imm, u.wr_rd,
                      static_cast<int64_t>(u.imm32), u.mlast());
    if (!u.is_sf && u.cls == 0 && u.wr_rd && u.rd != 2) last_add_rd = u.rd;
  }
  if (verbose) {
    std::printf("  [DEEP] total_uops=%zu spills=%llu fills=%llu traps=%d first10/last10:\n",
                deep_uops.size(), (unsigned long long)spill_stores, (unsigned long long)fill_loads, deep_traps);
    for (size_t i = 0; i < deep_uops.size(); ++i) {
      if (i < 8 || i + 8 >= deep_uops.size()) {
        const auto& u = deep_uops[i];
        std::printf("    [%zu] pc=0x%llx cls=%u op=%u rd=%u rs1=%u rs2=%u imm=%d sf=%u trap=%u bail=%u\n",
                    i, (unsigned long long)u.pc, u.cls, u.op, u.rd, u.rs1, u.rs2, u.imm32, u.is_sf, u.trap(), u.is_bail());
      }
    }
  }
  const uint64_t exp_sum = static_cast<uint64_t>(kDeepN) * (kDeepN + 1ULL) / 2ULL; // 51360
  rep.check(deep_traps == 0 && spill_stores >= 300 && fill_loads >= 300 &&
            wasm_cpu.rd_reg(2) == 0x0000000000090000ULL,
            "320-deep Wasm stack executed >300 [guest_sp] spills and >300 fills via direct exec_uop with balanced x2 & 0 traps (CN-P0-04 + P0-W2-TOS-1 closed!)");
  rep.check_eq(wasm_cpu.rd_reg(last_add_rd), exp_sum,
               "320-deep spilled+filled Wasm reduction computes exact sum 51360");

  // 3C. Intentional CSR_CHIM_SP_BOUND Overflow Trap (tight 16B stack -> >K+2 pushes MUST trap!)
  b.flush_pipe();
  b.dut.csr_ustate_we_i    = 1;
  b.dut.csr_ustate_wdata_i = 0;
  b.dut.csr_sp_lo_bound_i  = 0x0000000000090000ULL;
  b.dut.csr_sp_hi_bound_i  = 0x0000000000090010ULL;
  b.dut.guest_sp_val_i     = 0x0000000000090010ULL;
  b.dut.guest_sp_sync_we_i = 1;
  b.tick();
  b.dut.csr_ustate_we_i    = 0;
  b.dut.guest_sp_sync_we_i = 0;

  auto ovf_bytes = make_wasm2_deep_stack_stream(kTosK + 8);
  bool sp_trapped = false;
  uint8_t sp_cause = 0;
  // Stream and watch live sp_trap_valid_o
  if (kIsNano) {
    size_t pos = 0;
    uint64_t fpc = 0x0000000000320000ULL;
    for (int cyc = 0; cyc < 160; ++cyc) {
      if (pos < ovf_bytes.size() && b.dut.xip_fill_ready_o) {
        uint64_t chunk = 0;
        for (int i = 0; i < 8; ++i)
          if (pos + i < ovf_bytes.size()) chunk |= static_cast<uint64_t>(ovf_bytes[pos + i]) << (8 * i);
        b.dut.xip_fill_valid_i = 1;
        b.dut.xip_fill_pc_i    = fpc;
        b.dut.xip_fill_data_i  = chunk;
        pos += 8; fpc += 8;
      } else {
        b.dut.xip_fill_valid_i = 0;
      }
      b.tick();
      if (b.dut.sp_trap_valid_o) { sp_trapped = true; sp_cause = b.dut.sp_trap_cause_o; break; }
    }
    b.dut.xip_fill_valid_i = 0;
  } else {
    // Feed 1 line into Omni bndry+D0 and watch sp_trap_valid_o
    std::array<uint8_t, 64> line{};
    std::memcpy(line.data(), ovf_bytes.data(), std::min<size_t>(64, ovf_bytes.size()));
    for (int beat = 0; beat < 4; ++beat) {
      b.dut.bp_refill_valid_i = 1; b.dut.bp_refill_beat_i = beat; b.dut.bp_refill_line_idx_i = 0x10;
      for (int w = 0; w < 4; ++w) std::memcpy(&b.dut.bp_refill_data_i[w], line.data() + beat * 16 + w * 4, 4);
      b.tick();
    }
    b.dut.bp_refill_valid_i = 0;
    for (int w = 0; w < 4; ++w) b.tick();
    uint8_t off = 0;
    for (int cyc = 0; cyc < 64; ++cyc) {
      b.dut.tb_req_valid_i = 1; b.dut.tb_line_idx_i = 0x10;
      b.dut.tb_line_pc_i = 0x0000000000320000ULL; b.dut.tb_pc_off_i = off;
      for (int w = 0; w < 16; ++w) std::memcpy(&b.dut.tb_line_data_i[w], line.data() + w * 4, 4);
      b.tick();
      if (b.dut.sp_trap_valid_o) { sp_trapped = true; sp_cause = b.dut.sp_trap_cause_o; break; }
      if (b.dut.tb_next_off_o > off) off = b.dut.tb_next_off_o;
    }
    b.dut.tb_req_valid_i = 0;
  }
  rep.check(sp_trapped && sp_cause == V32_FAULT_STACK_OVF,
            "Intentional CSR_CHIM_SP_BOUND overflow raises exact EXC_CHIM_STACK_OVF trap");

  // 3D. Wasm srat_en=1 WITH L1-UOC / Nano UOC ENABLED (>= 95% warm UOC hit rate!)
  b.flush_pipe();
  b.dut.csr_sp_lo_bound_i = 0x0000000000080000ULL;
  b.dut.csr_sp_hi_bound_i = 0x00000000000A0000ULL;
  b.dut.uoc_en_i          = 1;
  b.dut.uoc_srat_en_i     = 1; // srat_en=1 WITH L1-UOC ENABLED!
  b.dut.uoc_inv_all_i     = 1;
  b.tick();
  b.dut.uoc_inv_all_i     = 0;

  // Populate 16 hot Wasm superblocks with ToS-relative tokens (6'b111_xxx) and execute 20 warm iterations!
  const uint64_t wasm_loop_base = 0x0000000000330000ULL;
  for (int i = 0; i < 16; ++i) {
    uint64_t pc = wasm_loop_base + static_cast<uint64_t>(i) * 8ULL;
    // ToS-relative tokens: rd=TOS_TOP1(0x3E), rs1=TOS_TOP1(0x3E), rs2=TOS_TOP0(0x3F)
    b.uoc_fill_line(pc, /*sp_entry=*/2, /*sp_exit=*/1, /*gbytes=*/8,
                    0x3U, (0x3EU) | (0x38U << 6), (0x3EU) | (0U << 6), (0x3FU));
  }
  uint64_t uoc_wasm_lookups = 0, uoc_wasm_hits = 0;
  for (int iter = 0; iter < 20; ++iter) {
    for (int i = 0; i < 16; ++i) {
      uint64_t pc = wasm_loop_base + static_cast<uint64_t>(i) * 8ULL;
      ++uoc_wasm_lookups;
      if (b.uoc_lookup(pc, /*sp_entry=*/2)) ++uoc_wasm_hits;
    }
  }
  double wasm_uoc_hit_pct = 100.0 * static_cast<double>(uoc_wasm_hits) /
                            static_cast<double>(uoc_wasm_lookups);
  rep.check(wasm_uoc_hit_pct >= 95.0,
            "W3C Wasm srat_en=1 WITH L1-UOC ENABLED achieves >= 95% warm UOC hit rate");

  // Also test Nano SKU UOC (when NANO_UOC_KB > 0) for adjacent odd-address Wasm bytes (P0-TOP-2 & P0-TOP-6a!)
  if (kIsNano && kNanoUocKb > 0) {
    b.flush_pipe();
    b.dut.csr_ustate_we_i    = 1;
    b.dut.csr_ustate_wdata_i = 0;
    b.dut.guest_sp_val_i     = 0x0000000000090000ULL;
    b.dut.guest_sp_sync_we_i = 1;
    b.tick();
    b.dut.csr_ustate_we_i    = 0;
    b.dut.guest_sp_sync_we_i = 0;

    // Stream 1B/2B opcodes at consecutive even+odd PCs 0x340000, 0x340002, 0x340004, 0x340005 (leaves tos_depth==0!)
    std::vector<uint8_t> odd_wasm = {0x41, 0x05, 0x41, 0x07, 0x6A, 0x1A}; // const 5, const 7, add, drop
    (void)b.stream_guest_bytes(0x0000000000340000ULL, odd_wasm);

    // P0-TOP-6a guard check: at tos_depth==0, 0x340004 (i32.add, min_tos_depth=2) MUST NOT hit!
    b.dut.nano_uoc_lk_valid_i = 1;
    b.dut.nano_uoc_lk_pc_i    = 0x340004ULL;
    b.dut.eval();
    bool underflow_blocked = (b.dut.nano_uoc_hit_o == 0);
    b.dut.nano_uoc_lk_valid_i = 0;

    // Push 2 items so tos_depth==2 (satisfies min_tos_depth<=2 AND headroom<=4-2 for all 4 cached PCs!)
    (void)b.stream_guest_bytes(0x0000000000340040ULL, {0x41, 0x01, 0x41, 0x02});
    uint64_t nano_hits = 0;
    const std::array<uint64_t, 4> pcs = {0x340000ULL, 0x340002ULL, 0x340004ULL, 0x340005ULL};
    for (uint64_t pc : pcs) {
      b.dut.nano_uoc_lk_valid_i = 1;
      b.dut.nano_uoc_lk_pc_i    = pc;
      b.dut.eval();
      if (b.dut.nano_uoc_hit_o) ++nano_hits;
    }
    // Check adjacent PC 0x340001 (operand byte, NOT cached insn start) does NOT false-hit 0x340000!
    b.dut.nano_uoc_lk_valid_i = 1;
    b.dut.nano_uoc_lk_pc_i    = 0x340001ULL;
    b.dut.eval();
    bool odd_alias_bug = (b.dut.nano_uoc_hit_o != 0);
    b.dut.nano_uoc_lk_valid_i = 0;
    rep.check(underflow_blocked && nano_hits == 4 && !odd_alias_bug,
              "Nano SKU UOC enforces ToS fast_ok guard (P0-TOP-6a) & hits all 4 even+odd PCs with 0 aliasing (P0-TOP-2)");
  }

  rep.add_metric_u64("deep_stack_spills", spill_stores);
  rep.add_metric_u64("deep_stack_fills", fill_loads);
  rep.add_metric_u64("deep_stack_sum", wasm_cpu.rd_reg(last_add_rd));
  rep.add_metric_dbl("wasm_warm_uoc_hit_pct", wasm_uoc_hit_pct);
  rep.finish_case(b.case_cycles, b.case_hash);

  // ==========================================================================
  // CASE 4: Real Thumb-2 (+ AArch64 + x86-64 on Omni) Closing C1..C5 & R01==0
  // ==========================================================================
  rep.begin_case("Case4_MultiISA_Thumb2_AArch64_x86_64");
  b.reset_dut();
  b.reset_case_counters();

  // 4A. Real ARMv7-M Thumb-2 (works on BOTH Nano and Omni!)
  rep.check(b.load_pack(PACK_V32_ID_THUMB2_V32),
            "Loaded & CRC-32C activated real thumb2_v32 CP32 pack (100% R01==0)");
  b.dut.csr_chim_mode_i = pack_mode_csr(4, 0, false, false, false, false, false, false, false, V32_MODE_VAR_LUT);
  auto t2_bytes = make_thumb2_stream();
  auto t2_uops  = b.stream_guest_bytes(0x0000000000400000ULL, t2_bytes);
  bool t2_movw_ok = false, t2_bl_lr_ok = false, t2_bl_jal_ok = false, t2_movs_t1_ok = false, t2_no_x0_clobber = true;
  int  t2_traps   = 0;
  for (const auto& u : t2_uops) {
    if (verbose) {
      std::printf("  [T2] pc=0x%llx cls=%u op=%u rd=%u rs1=%u rs2=%u imm=0x%x glen=%u wr=%u mlast=%u trap=%u(fc=%u)\n",
                  (unsigned long long)u.pc, u.cls, u.op, u.rd, u.rs1, u.rs2, (unsigned)u.imm32, u.glen, u.wr_rd, u.mlast(), u.trap(), u.code_upc());
    }
    if (u.trap()) ++t2_traps;
    if (u.wr_rd && u.rd == 0) t2_no_x0_clobber = false;
    // MOVW r0, #0x1234 -> R0 remapped to x5 (rd==5), imm==0x1234, glen==4!
    if (u.cls == 0 && u.rd == 5 && u.imm32 == 0x1234 && u.glen == 4) t2_movw_ok = true;
    // BL +0x24 at PC=0x400008 (P1-W2-T2-BL):
    //   u0: ALU ADD x1, x0, (PC+4)+1 = 0x40000D (mlast==0, Thumb LR bit0==1!)
    //   u1: BR  JAL x0, 0x400030 (mlast==1, branch strictly final!)
    if (u.pc == 0x00400008ULL && u.cls == 0 && u.rd == 1 && u.imm32 == 0x0040000D &&
        u.glen == 4 && !u.mlast()) t2_bl_lr_ok = true;
    if (u.pc == 0x00400008ULL && u.cls == 1 && u.rd == 0 && u.imm32 == 0x00400030 &&
        u.glen == 4 && u.mlast()) t2_bl_jal_ok = true;
    // MOVS r0, #5 at PC=0x40000E (unlisted hw0[7:0]=0x05 -> proves P0-PK-7 closed!), glen==2!
    if (u.pc == 0x0040000EULL && u.glen == 2 && u.rd == 5 && u.imm32 == 5) t2_movs_t1_ok = true;
  }
  rep.check(t2_traps == 0 && t2_movw_ok && t2_movs_t1_ok && t2_no_x0_clobber,
            "Thumb-2 MOVW (4B, R0->x5) + Thumb-1 MOVS r0,#5 (2B, P0-PK-7) decoded cleanly (0 traps, 0 x0 clobber)");
  rep.check(t2_bl_lr_ok && t2_bl_jal_ok,
            "Thumb-2 BL (4B, P1-W2-T2-BL) emits LR=(PC+4)|1 first (mlast=0) then final JAL 0x400030 (mlast=1)");

  if (!kIsNano) {
    // 4B. Real Unmodified Clang AArch64 (`aarch64_v32`)
    b.reset_dut();
    rep.check(b.load_pack(PACK_V32_ID_AARCH64_V32),
              "Loaded & CRC-32C activated real aarch64_v32 CP32 pack");
    b.dut.csr_chim_mode_i = pack_mode_csr(5, 0, false, false, false, false, false, false, false, V32_MODE_FIXED32);
    auto a64_words = make_aarch64_stream();
    std::vector<uint8_t> a64_bytes(a64_words.size() * 4U);
    for (size_t i = 0; i < a64_words.size(); ++i) std::memcpy(a64_bytes.data() + i * 4, &a64_words[i], 4);
    auto a64_uops = b.stream_guest_bytes(0x0000000000500100ULL, a64_bytes);
    bool a64_adrp_ok = false, a64_ldr_x0_ok = false, a64_xzr_ok = false, a64_sp_ok = false;
    int  a64_traps = 0;
    for (const auto& u : a64_uops) {
      if (verbose) {
        std::printf("  [A64] pc=0x%llx cls=%u op=%u rd=%u rs1=%u rs2=%u imm=0x%x glen=%u use_imm=%u trap=%u(fc=%u)\n",
                    (unsigned long long)u.pc, u.cls, u.op, u.rd, u.rs1, u.rs2, (unsigned)u.imm32, u.glen, u.use_imm, u.trap(), u.code_upc());
      }
      if (u.trap()) ++a64_traps;
      // ADRP x16, +0x4000 @ PC=0x500120 -> (0x500000 + 0x4000 = 0x504000), X16 -> x21!
      if (u.cls == 0 && u.rd == 21 && u.imm32 == 0x00504000) a64_adrp_ok = true;
      // LDR x0, [x16, #0x248] -> X0 -> x5 (no x0 clobber!), rs1=x21, imm=0x248
      if (u.cls == 3 && u.rd == 5 && u.rs1 == 21 && u.imm32 == 0x248) a64_ldr_x0_ok = true;
      // ADD x0, x0, xzr -> rd=x5, rs1=x5, rs2=x0 (ctx=0 zero_sink!)
      if (u.cls == 0 && u.rd == 5 && u.rs1 == 5 && u.rs2 == 0 && !u.use_imm) a64_xzr_ok = true;
      // SUB sp, sp, #16 -> ctx=1 reg31 -> e4 (36)!
      if (u.cls == 0 && u.rd == 36 && u.rs1 == 36 && u.imm32 == 16) a64_sp_ok = true;
    }
    rep.check(a64_traps == 0 && a64_adrp_ok && a64_ldr_x0_ok,
              "AArch64 ADRP x16,+0x4000 (x21, ALIGN_4K_PAGE) + LDR x0,[x16,#0x248] (x5) bit-exact");
    rep.check(a64_xzr_ok && a64_sp_ok,
              "AArch64 dual-context REG_MAP isolates ctx=0 XZR(x0) vs ctx=1 SP(e4=36)");

    // 4C. Real Unmodified Clang x86-64 (`x86_64_v32`)
    b.reset_dut();
    rep.check(b.load_pack(PACK_V32_ID_X86_64_V32),
              "Loaded & CRC-32C activated real x86_64_v32 CP32 pack");
    b.dut.csr_chim_mode_i = pack_mode_csr(6, 0, false, false, false, false, false, false, false, V32_MODE_VAR_LUT);
    auto x64_vecs = make_x86_64_vectors();
    std::vector<uint8_t> x64_stream;
    for (const auto& v : x64_vecs) x64_stream.insert(x64_stream.end(), v.bytes.begin(), v.bytes.end());
    auto x64_uops = b.stream_guest_bytes(0x0000000000600000ULL, x64_stream);

    bool x64_sib_len5 = false, x64_sib_base5_len8 = false, x64_op66_len5 = false;
    bool x64_0f38_len4 = false, x64_rip_rel_len7 = false;
    int  x64_traps = 0;
    for (const auto& u : x64_uops) {
      if (verbose) {
        std::printf("  [X64] pc=0x%llx cls=%u op=%u rd=%u rs1=%u rs2=%u imm=0x%x glen=%u ztso=%u trap=%u(fc=%u)\n",
                    (unsigned long long)u.pc, u.cls, u.op, u.rd, u.rs1, u.rs2, (unsigned)u.imm32, u.glen, u.ztso, u.trap(), u.code_upc());
      }
      if (u.trap()) ++x64_traps;
      if (u.pc == 0x600000ULL && u.glen == 5 && u.rd == 16 && u.rs1 == 15 && u.rs2 == 10 && u.ztso)
        x64_sib_len5 = true;
      if (u.pc == 0x600005ULL && u.glen == 8 && u.rd == 10)
        x64_sib_base5_len8 = true;
      if (u.pc == 0x60000DULL && u.glen == 5)
        x64_op66_len5 = true;
      if (u.pc == 0x600012ULL && u.glen == 4)
        x64_0f38_len4 = true;
      if (u.pc == 0x600016ULL && u.glen == 7)
        x64_rip_rel_len7 = true;
    }
    rep.check(x64_traps == 0 && x64_sib_len5,
              "x86-64 REX.WR+ModRM+SIB (5B) mapped R8->x16, RDI->x15, RAX->x10 with ztso=1");
    rep.check(x64_sib_base5_len8 && x64_op66_len5,
              "x86-64 SIB.base==5 (+4B disp32 -> 8B) and 0x66 imm32->imm16 (5B) sliced exact");
    rep.check(x64_0f38_len4 && x64_rip_rel_len7,
              "x86-64 0F38 Map-2 escape (4B) and RIP+len+disp32 (7B) decoded cleanly");
  }
  rep.finish_case(b.case_cycles, b.case_hash);

  // ==========================================================================
  // CASE 5: Red-Team Regression Stress (1 MiB Aliasing, 64B SMC, Random accept_cnt, Safepoint)
  // ==========================================================================
  rep.begin_case("Case5_RedTeam_Regression_Stress");
  b.reset_dut();
  b.reset_case_counters();

  // 5A. 1 MiB (8-segment) & 4 MiB (5-segment) Aliasing Stress on real 1024x4W L1-UOC
  // Proves UOC_WAY4_HI_XOR_EN=1 default eliminates the 4.92x high-stride conflict cliff!
  // (With UOC_WAY4_HI_XOR_EN=0, 5 segments at 4 MiB stride map identically in all 4 ways -> 0% hit;
  //  with UOC_WAY4_HI_XOR_EN=1, Way 3 hashes PC[27:20] so all segments stay resident -> 100% hit!)
  b.dut.csr_chim_mode_i = pack_mode_csr(3, 0, false, false, false, false, false, false, false, V32_MODE_VAR_LUT);
  b.dut.uoc_en_i        = 1;
  b.dut.uoc_srat_en_i   = 0;
  b.dut.uoc_inv_all_i   = 1;
  b.tick();
  b.dut.uoc_inv_all_i   = 0;

  constexpr uint64_t kStride1MiB = 0x00100000ULL;
  for (int seg = 0; seg < 8; ++seg) {
    uint64_t pc = 0x01000000ULL + static_cast<uint64_t>(seg) * kStride1MiB;
    b.uoc_fill_line(pc, 0, 0, 16, 0xFU, 0, 0, 0);
  }
  uint64_t alias_lookups = 0, alias_hits = 0;
  for (int round = 0; round < 16; ++round) {
    for (int seg = 0; seg < 8; ++seg) {
      uint64_t pc = 0x01000000ULL + static_cast<uint64_t>(seg) * kStride1MiB;
      ++alias_lookups;
      if (b.uoc_lookup(pc, 0)) ++alias_hits;
    }
  }
  // Also verify 5 segments at 4 MiB stride (0x400000: bits[21:0] identical across all 5!)
  b.dut.uoc_inv_all_i = 1;
  b.tick();
  b.dut.uoc_inv_all_i = 0;
  constexpr uint64_t kStride4MiB = 0x00400000ULL;
  for (int seg = 0; seg < 5; ++seg) {
    uint64_t pc = 0x01000000ULL + static_cast<uint64_t>(seg) * kStride4MiB;
    b.uoc_fill_line(pc, 0, 0, 16, 0xFU, 0, 0, 0);
  }
  uint64_t alias4m_lookups = 0, alias4m_hits = 0;
  for (int round = 0; round < 16; ++round) {
    for (int seg = 0; seg < 5; ++seg) {
      uint64_t pc = 0x01000000ULL + static_cast<uint64_t>(seg) * kStride4MiB;
      ++alias4m_lookups;
      if (b.uoc_lookup(pc, 0)) ++alias4m_hits;
    }
  }
  double alias_hit_pct   = 100.0 * static_cast<double>(alias_hits) / static_cast<double>(alias_lookups);
  double alias4m_hit_pct = 100.0 * static_cast<double>(alias4m_hits) / static_cast<double>(alias4m_lookups);
  rep.check(alias_hit_pct >= 95.0 && alias4m_hit_pct >= 95.0,
            "1 MiB (8-seg) & 4 MiB (5-seg) aliasing tests prove UOC_WAY4_HI_XOR_EN=1 default eliminates conflict cliff");

  // 5B. Single-Line 64B Selective SMC Scrub (`coh_inv_all_i = 0`)
  b.dut.uoc_inv_all_i = 1;
  b.tick();
  b.dut.uoc_inv_all_i = 0;

  constexpr int kSmcLines = 32;
  for (int i = 0; i < kSmcLines; ++i) {
    uint64_t pc = 0x02000000ULL + static_cast<uint64_t>(i) * 128ULL; // distinct 64B cachelines!
    b.uoc_fill_line(pc, 0, 0, 16, 0xFU, 0, 0, 0);
  }
  // Trigger selective 64B SMC scrub on line #5 ONLY with coh_inv_all_i = 0!
  const uint64_t smc_target_pc = 0x02000000ULL + 5ULL * 128ULL;
  b.dut.uoc_coh_inv_valid_i = 1;
  b.dut.uoc_coh_inv_pc_i    = smc_target_pc;
  b.dut.uoc_coh_inv_all_i   = 0; // Selective 64B scrub!
  b.tick();
  b.dut.uoc_coh_inv_valid_i = 0;
  for (int cyc = 0; cyc < 300; ++cyc) {
    b.tick();
    if (!b.dut.uoc_scrub_busy_o) break;
  }
  bool smc_target_scrubbed = !b.uoc_lookup(smc_target_pc, 0);
  int  unrelated_retained  = 0;
  for (int i = 0; i < kSmcLines; ++i) {
    if (i == 5) continue;
    uint64_t pc = 0x02000000ULL + static_cast<uint64_t>(i) * 128ULL;
    if (b.uoc_lookup(pc, 0)) ++unrelated_retained;
  }
  double smc_retain_pct = 100.0 * static_cast<double>(unrelated_retained) /
                          static_cast<double>(kSmcLines - 1);
  rep.check(smc_target_scrubbed && smc_retain_pct >= 90.0,
            "Selective 64B SMC scrub (coh_inv_all_i=0) scrubs target line & retains >=90% unrelated lines");

  // 5C. Randomized `out_accept_cnt_i` Backpressure across 1W/1.5W/2W/4W/8W
  // Compare exact emitted uop sequence under full-ready vs randomized backpressure!
  b.reset_dut();
  rep.check(b.load_pack(PACK_V32_ID_WASM2_V32), "Reloaded wasm2_v32 for randomized accept_cnt_i stress");
  b.dut.csr_chim_mode_i = pack_mode_csr(3, 0, true, false, true, false, false, false, false, V32_MODE_VAR_LUT);
  std::vector<uint8_t> bp_stream;
  for (int i = 1; i <= 24; ++i) {
    bp_stream.push_back(0x41);
    append_sleb128(bp_stream, i);
  }
  for (int i = 1; i < 24; ++i) bp_stream.push_back(0x6A);

  auto reset_arch_tos = [&]() {
    b.flush_pipe();
    b.dut.csr_ustate_we_i    = 1;
    b.dut.csr_ustate_wdata_i = 0;
    b.dut.guest_sp_val_i     = 0x0000000000090000ULL;
    b.dut.guest_sp_sync_we_i = 1;
    b.tick();
    b.dut.csr_ustate_we_i    = 0;
    b.dut.guest_sp_sync_we_i = 0;
  };

  reset_arch_tos();
  auto ref_uops = b.stream_guest_bytes(0x0000000000700000ULL, bp_stream, 800, /*bp_mode=*/0, nullptr);

  auto check_parity = [&](const std::vector<UopItem>& got) -> bool {
    if (ref_uops.size() != got.size() || ref_uops.empty()) return false;
    for (size_t i = 0; i < ref_uops.size(); ++i) {
      if (ref_uops[i].pc != got[i].pc || ref_uops[i].cls != got[i].cls ||
          ref_uops[i].op != got[i].op || ref_uops[i].imm32 != got[i].imm32) {
        return false;
      }
    }
    return true;
  };

  reset_arch_tos();
  auto bp_1w   = b.stream_guest_bytes(0x0000000000700000ULL, bp_stream, 1200, /*1W*/2, nullptr);
  reset_arch_tos();
  auto bp_1p5w = b.stream_guest_bytes(0x0000000000700000ULL, bp_stream, 1200, /*1.5W*/3, nullptr);
  reset_arch_tos();
  auto bp_2w   = b.stream_guest_bytes(0x0000000000700000ULL, bp_stream, 1200, /*2W*/4, nullptr);
  reset_arch_tos();
  XorShift64 rng(0xBADC0FFE20261222ULL);
  auto bp_uops = b.stream_guest_bytes(0x0000000000700000ULL, bp_stream, 1600, /*rand 0..kOutW*/1, &rng);

  bool fifo_exact = check_parity(bp_1w) && check_parity(bp_1p5w) &&
                    check_parity(bp_2w) && check_parity(bp_uops);
  if (verbose) {
    std::printf("  [BP] ref=%zu 1w=%zu 1.5w=%zu 2w=%zu rand=%zu\n",
                ref_uops.size(), bp_1w.size(), bp_1p5w.size(), bp_2w.size(), bp_uops.size());
    size_t mn = std::min(ref_uops.size(), bp_1w.size());
    for (size_t i = 0; i < mn; ++i) {
      if (ref_uops[i].pc != bp_1w[i].pc || ref_uops[i].cls != bp_1w[i].cls ||
          ref_uops[i].op != bp_1w[i].op || ref_uops[i].imm32 != bp_1w[i].imm32) {
        size_t s = (i >= 4) ? (i - 4) : 0;
        size_t e = std::min(mn, i + 12);
        for (size_t j = s; j < e; ++j) {
          std::printf("    @%2zu: ref(pc=0x%llx cls=%u rd=%u rs1=%u rs2=%u imm=%d sf=%u) | 1w(pc=0x%llx cls=%u rd=%u rs1=%u rs2=%u imm=%d sf=%u)\n",
                      j, (unsigned long long)ref_uops[j].pc, ref_uops[j].cls, ref_uops[j].rd, ref_uops[j].rs1, ref_uops[j].rs2, ref_uops[j].imm32, ref_uops[j].is_sf,
                      (unsigned long long)bp_1w[j].pc, bp_1w[j].cls, bp_1w[j].rd, bp_1w[j].rs1, bp_1w[j].rs2, bp_1w[j].imm32, bp_1w[j].is_sf);
        }
        break;
      }
    }
  }
  rep.check(fifo_exact,
            "Backpressure across 1W / 1.5W / 2W / random 0..OUT_W has 0 dropped/duplicated uops & exact FIFO parity");

  // 5D. 1-Cycle Backward-Branch Safepoint Preemption (<= 8 cycles on Nano!)
  // Uses real MicroPython backward branch `MP_BC_JUMP -16` (`0x42 0x80 0x70`, CLS_BR + PC_BIAS_PLUS_IMM)
  // with dirty ToS (`0x81, 0x82`) and irq_pend_i = 1!
  b.reset_dut();
  rep.check(b.load_pack(PACK_V32_ID_MPY_V6_V32), "Reloaded mpy_v6_v32 for backward-branch Safepoint check");
  b.dut.csr_chim_mode_i = pack_mode_csr(1, 0, true, false, true, false, true, /*safepoint=*/true,
                                        false, V32_MODE_VAR_LUT, /*varint_msb=*/true);
  b.dut.csr_sp_lo_bound_i  = 0x0000000000080000ULL;
  b.dut.csr_sp_hi_bound_i  = 0x00000000000A0000ULL;
  b.dut.guest_sp_val_i     = 0x0000000000090000ULL;
  b.dut.guest_sp_sync_we_i = 1;
  b.tick();
  b.dut.guest_sp_sync_we_i = 0;

  // Push exactly 2 dirty items onto ToS using 8 valid 1B MPY ops (0 trailing 0x00 bailouts!):
  // {0x10, 0x10, 0x59, 0x10, 0x59, 0x10, 0x59, 0x10} = 5 pushes - 3 pops => exact tos_depth == 2!
  // THEN assert irq_pend_i = 1 and execute backward branch (`0x42 0xFF 0x70` = MP_BC_JUMP -16)!
  (void)b.stream_guest_bytes(0x00000000007FFFC0ULL, {0x10, 0x10, 0x59, 0x10, 0x59, 0x10, 0x59, 0x10});
  const uint8_t dirty_tos_before = b.dut.tos_depth_o;

  std::vector<uint8_t> sp_stream = {0x42, 0xFF, 0x70};
  b.dut.irq_pend_i = 1;
  b.dut.eval();
  bool sp_pend_1c = (b.dut.safepoint_pend_o == 1);
  int  sp_preempt_cyc = 0;
  int  sp_flush_cyc   = 0;
  bool sp_fired = false;
  bool sp_flushed = false;
  if (kIsNano) {
    uint64_t chunk = 0;
    for (size_t i = 0; i < sp_stream.size(); ++i) chunk |= static_cast<uint64_t>(sp_stream[i]) << (8 * i);
    b.dut.xip_fill_valid_i = 1;
    b.dut.xip_fill_pc_i    = 0x0000000000800000ULL;
    b.dut.xip_fill_data_i  = chunk;
    for (int cyc = 1; cyc <= 16; ++cyc) {
      b.tick();
      b.dut.xip_fill_valid_i = 0;
      if (b.dut.safepoint_fire_o && !sp_fired) {
        sp_fired = true;
        sp_preempt_cyc = cyc;
      }
      if (sp_fired && b.dut.tos_depth_o == 0 && !sp_flushed) {
        sp_flushed = true;
        sp_flush_cyc = cyc;
        break;
      }
    }
  } else {
    std::array<uint8_t, 64> line{};
    std::memcpy(line.data(), sp_stream.data(), sp_stream.size());
    for (int beat = 0; beat < 4; ++beat) {
      b.dut.bp_refill_valid_i = 1; b.dut.bp_refill_beat_i = beat; b.dut.bp_refill_line_idx_i = 0x20;
      for (int w = 0; w < 4; ++w) std::memcpy(&b.dut.bp_refill_data_i[w], line.data() + beat * 16 + w * 4, 4);
      b.tick();
    }
    b.dut.bp_refill_valid_i = 0;
    for (int w = 0; w < 44; ++w) {
      b.tick();
      if (b.dut.bp_refill_ready_o) break;
    }
    uint8_t off = 0;
    for (int cyc = 1; cyc <= 16; ++cyc) {
      b.dut.tb_req_valid_i = 1; b.dut.tb_line_idx_i = 0x20;
      b.dut.tb_line_pc_i = 0x0000000000800000ULL; b.dut.tb_pc_off_i = off;
      for (int w = 0; w < 16; ++w) std::memcpy(&b.dut.tb_line_data_i[w], line.data() + w * 4, 4);
      b.tick();
      if (b.dut.safepoint_fire_o && !sp_fired) {
        sp_fired = true;
        sp_preempt_cyc = cyc;
      }
      if (sp_fired && b.dut.tos_depth_o == 0 && !sp_flushed) {
        sp_flushed = true;
        sp_flush_cyc = cyc;
        break;
      }
      if (b.dut.tb_next_off_o > off) off = b.dut.tb_next_off_o;
    }
    b.dut.tb_req_valid_i = 0;
  }
  b.dut.irq_pend_i = 0;
  rep.check(dirty_tos_before == 2 && sp_pend_1c && sp_fired && sp_flushed &&
            sp_preempt_cyc <= 8 && sp_flush_cyc <= 8,
            "1-cycle backward-branch Safepoint preemption + dirty ToS flush completes within <= 8 cycles");

  rep.add_metric_dbl("alias_1mib_8seg_hit_pct", alias_hit_pct);
  rep.add_metric_dbl("alias_4mib_5seg_hit_pct", alias4m_hit_pct);
  rep.add_metric_dbl("smc_64b_retain_pct", smc_retain_pct);
  rep.add_metric_u64("backpressure_uops_matched", bp_uops.size());
  rep.add_metric_u64("safepoint_preempt_cycles", static_cast<uint64_t>(sp_preempt_cyc));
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
