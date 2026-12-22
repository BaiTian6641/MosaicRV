// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/w4_v32/tb_v32_ebpf_stress.cpp
// Dedicated RFC 9669 64-bit eBPF Functional, High-Intensity Stress, and
// Adversarial Sandbox Verification Testbench for Chimera v3.2.
//
// Compiles & runs cleanly across BOTH profiles and BOTH H0 / H1 (--timing):
//   - Profile B Omni (`V32_PROFILE_NANO=0`, `OUT_W=4` Omni / `OUT_W=8` W8 Pod):
//     4W II=1, 64B bndry_predec_v32 (8B + 16B wide slots + 64B cross-line
//     straddle), 1024x4W L1-UOC (`UOC_WAY4_HI_XOR_EN=1`, `coh_inv_all_i=0`),
//     live `I08` 66-bit bounds guard on UOC & v32_linmem_oob.
//   - Profile A Nano (`V32_PROFILE_NANO=1`, `OUT_W=2`, `NANO_UOC_KB=0/8`):
//     1W/2W, 16B XIP_SBUF (8B + 16B LD_IMM64), SKU UOC, `FP64_INSNS == 0`,
//     <= 8-cycle backward-branch Safepoint watchdog preemption under IRQ storm.
//
// Verified Live Suites (using real compiled `ebpf_v32` "CP32" bundle):
//   1. RFC 9669 ISA Conformance + Closed-Loop Architectural Execution:
//      ALU32 exact 32->64 zero-ext (ADD_UW), ALU64, DIV/MOD div-by-zero == 0
//      (CZERO_EQZ, incl. 32b divisor with non-zero hi32), 16B LD_IMM64 with
//      lo32[31]==1 & byte15!=0 (normal AND straddling 64B boundary!), BPF_END
//      TO_BE/TO_LE (REV8), LDX/STX/ST(DUAL_LE) B/H/W/DW + BPF_ATOMIC AMOADD
//      (dom=2, is_linmem=1), fail-closed unsupported atomic subop (cam_hi_byte4_en),
//      signed/unsigned JMP/JMP32 (PC+8+off*8, 0B cf_tbl), BPF_CALL + CHIMERA.RESUME,
//      BPF_EXIT, 0 x0 writes, 0 FP64 ops.
//   2. Real XDP IPv4/UDP Packet Filter + RFC 1071 Checksum Loop (224B straddling
//      4x64B cachelines): IPv4/UDP port 443 -> XDP_PASS + exact checksum,
//      port 5353 -> XDP_DROP, ARP 0x0806 -> fast-path XDP_PASS.
//   3. High-Intensity Sustained Stress (512 iterations = 6144 guest eBPF insns
//      straddling 64B cachelines, randomized 1W/2W/4W/8W accept_cnt_i, exact
//      accumulated sum + atomic counter == 512, 0 dropped/duplicated uops,
//      width-agnostic parity, plus 1 MiB 8-prog & 4 MiB 5-prog L1-UOC aliasing).
//   4. Live eBPF Hot-Reload & SMC Coherence (64B selective scrub coh_inv_all=0
//      preserving 100% unrelated hot programs + XCMD_INVALIDATE epoch wipe).
//   5. Adversarial Sandbox & Hard-RT Stress (66-bit I08 wraparound OOB,
//      BPF_ATOMIC OOB & dynamic sandbox shrink on live u_uoc, CSR_CHIM_SP_BOUND
//      stack-overflow trap, backward-branch infinite-loop Safepoint <= 8 cyc
//      under watchdog quota + IRQ storm).
// ============================================================================

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <type_traits>
#include <vector>

#include "Vtb_v32_fe_unified_top.h"
#include "verilated.h"

#include "packs_v32_bundle.h"
#include "v32_ebpf_vectors.hpp"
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

// Authentic ebpf_v32 REG_MAP (R0..R9 -> x14..x23; R10 -> x8; x10..x13 reserved for BAILOUT_HELPER ABI!)
constexpr uint8_t kEbpfHostReg[11] = {14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 8};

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

struct EbpfUop {
  uint8_t  cls        = 0;
  uint8_t  op         = 0;
  uint8_t  rd         = 0;
  uint8_t  rs1        = 0;
  uint8_t  rs2        = 0;
  bool     use_imm    = false;
  uint8_t  dom        = 0;
  bool     is_fp64    = false;
  bool     is_amo     = false;
  bool     is_linmem  = false;
  bool     is_dyn     = false;
  bool     wr_rd      = false;
  uint8_t  glen       = 0; // 0 == 16 bytes for wide LD_IMM64!
  uint8_t  msz_subop  = 0;
  int32_t  imm32      = 0;
  bool     is_sf      = false;
  uint64_t pc         = 0;
  uint16_t meta       = 0;
  bool     trap()     const { return ((meta >> 13) & 1U) != 0; }
  bool     mfirst()   const { return ((meta >> 12) & 1U) != 0; }
  bool     mlast()    const { return ((meta >> 11) & 1U) != 0; }
  bool     is_bail()  const { return ((meta >> 9)  & 1U) != 0; }
  uint8_t  code_upc() const { return static_cast<uint8_t>(meta & 0xFFU); }
  uint8_t  eff_len()  const { return (glen == 0) ? 16U : glen; }
};

inline EbpfUop decode_uop_lane(const uint32_t* uop_w, const uint32_t* pc_w,
                               uint16_t meta, int lane) {
  uint64_t lo = 0, hi = 0;
  extract_uop112(uop_w, lane, lo, hi);
  EbpfUop u{};
  u.cls       = static_cast<uint8_t>((lo >> 0) & 0x7U);
  u.op        = static_cast<uint8_t>((lo >> 3) & 0x3FU);
  u.rd        = static_cast<uint8_t>((lo >> 9) & 0x3FU);
  u.rs1       = static_cast<uint8_t>((lo >> 15) & 0x3FU);
  u.rs2       = static_cast<uint8_t>((lo >> 21) & 0x3FU);
  u.use_imm   = ((lo >> 33) & 1U) != 0;
  u.dom       = static_cast<uint8_t>((lo >> 34) & 0x3U);
  u.is_fp64   = ((lo >> 38) & 1U) != 0;
  u.is_amo    = ((lo >> 41) & 1U) != 0;
  u.is_linmem = ((lo >> 42) & 1U) != 0;
  u.is_dyn    = ((lo >> 46) & 1U) != 0;
  u.wr_rd     = ((lo >> 47) & 1U) != 0;
  u.glen      = static_cast<uint8_t>((lo >> 54) & 0xFU);
  u.msz_subop = static_cast<uint8_t>((lo >> 58) & 0xFU);
  u.imm32     = static_cast<int32_t>(hi & 0xFFFFFFFFULL);
  u.is_sf     = ((hi >> 46) & 1U) != 0;
  u.pc        = get_pc_lane(pc_w, lane);
  u.meta      = meta;
  return u;
}

inline uint64_t pack_mode_csr(uint8_t pack_id, uint8_t saved_pack_id,
                              bool tos_en, bool ic_en, bool dyn_bail,
                              bool rt_det, bool sp_bound_en, bool safepoint_en,
                              bool uoc_dis, uint8_t bndry_mode,
                              bool varint_msb = false, bool linmem_en = true,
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

inline bool eval_branch_cond(uint8_t msz_subop, uint64_t a, uint64_t b) {
  switch (msz_subop & 7U) {
    case 0: return a == b;                                         // BEQ
    case 1: return a != b;                                         // BNE
    case 4: return static_cast<int64_t>(a) < static_cast<int64_t>(b);  // BLT
    case 5: return static_cast<int64_t>(a) >= static_cast<int64_t>(b); // BGE
    case 6: return a < b;                                          // BLTU
    case 7: return a >= b;                                         // BGEU
    default: return false;
  }
}

struct HilRunResult {
  bool     ok               = true;
  bool     exited           = false;
  uint64_t uops_executed    = 0;
  uint64_t guest_insns      = 0;
  uint64_t branches_taken   = 0;
  uint64_t back_branches    = 0;
  uint64_t helper_calls     = 0;
  uint64_t mem_linmem_uops  = 0;
  uint64_t mem_non_linmem   = 0;
  uint64_t amo_uops         = 0;
  uint64_t fp64_uops        = 0;
  uint64_t traps            = 0;
  uint64_t cycles           = 0;
  uint64_t uoc_hits         = 0;
  uint64_t uoc_misses       = 0;
};

struct EbpfBench {
  VerilatedContext ctx;
  Vtb_v32_fe_unified_top dut;
  uint64_t trace_hash   = kFnv1aOffset64;
  uint64_t total_cycles = 0;
  uint64_t case_cycles  = 0;
  uint64_t case_hash    = kFnv1aOffset64;

  EbpfBench(int argc, char** argv) : dut(&ctx) {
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

    dut.uoc_en_i              = 1;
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

    uint64_t hdr =
        (static_cast<uint64_t>(dut.out_valid_o) << 0) |
        (static_cast<uint64_t>(dut.pack_ready_o & 1U) << 8) |
        (static_cast<uint64_t>(dut.sp_trap_valid_o & 1U) << 16) |
        (static_cast<uint64_t>(dut.sp_trap_cause_o & 0xFFU) << 17) |
        (static_cast<uint64_t>(dut.safepoint_fire_o & 1U) << 25) |
        (static_cast<uint64_t>(dut.dyn_resp_valid_o & 1U) << 26) |
        (static_cast<uint64_t>(dut.dyn_bail_jump_fire_o & 1U) << 28) |
        (static_cast<uint64_t>(dut.dyn_resume_fire_o & 1U) << 29) |
        (static_cast<uint64_t>(dut.uoc_lk_hit_o & 1U) << 30) |
        (static_cast<uint64_t>(dut.uoc_lk_any_oob_o & 1U) << 31) |
        (static_cast<uint64_t>(dut.nano_uoc_hit_o & 1U) << 32) |
        (static_cast<uint64_t>(dut.i08_probe_oob_o & 1U) << 33);
    trace_hash = fnv1a_mix64(trace_hash, hdr);
    case_hash  = fnv1a_mix64(case_hash, hdr);
    for (int k = 0; k < kOutW; ++k) {
      if ((dut.out_valid_o >> k) & 1U) {
        uint64_t lo = 0, hi = 0;
        extract_uop112(dut.out_uop_o.data(), k, lo, hi);
        uint64_t m = lo ^ (hi << 13) ^ get_pc_lane(dut.out_pc_o.data(), k);
        trace_hash = fnv1a_mix64(trace_hash, m);
        case_hash  = fnv1a_mix64(case_hash, m);
      }
    }
    ++total_cycles;
    ++case_cycles;
  }

  void reset_dut() {
    clear_inputs();
    dut.rst_n_i = 0;
    for (int i = 0; i < 4; ++i) tick();
    dut.rst_n_i = 1;
    for (int i = 0; i < 2; ++i) tick();
  }

  void reset_case() {
    case_cycles = 0;
    case_hash   = kFnv1aOffset64;
  }

  void flush_fe() {
    dut.tb_req_valid_i   = 0;
    dut.xip_fill_valid_i = 0;
    dut.flush_i          = 1;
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

  void enter_ebpf_mode(bool sp_bound_en = true, bool safepoint_en = true,
                       uint64_t sp_lo = 0x0000000000080000ULL,
                       uint64_t sp_hi = 0x00000000000A0000ULL,
                       uint64_t guest_sp = 0x0000000000090000ULL) {
    dut.csr_chim_mode_i    = pack_mode_csr(7, 0, false, false, true, false,
                                           sp_bound_en, safepoint_en, false,
                                           V32_MODE_VAR_LUT, false, true, 2, 8);
    dut.csr_sp_lo_bound_i  = sp_lo;
    dut.csr_sp_hi_bound_i  = sp_hi;
    dut.guest_sp_val_i     = guest_sp;
    dut.guest_sp_sync_we_i = 1;
    dut.csr_helper_base_i    = 0x0000000000050000ULL;
    dut.csr_helper_base_we_i = 1;
    tick();
    dut.guest_sp_sync_we_i   = 0;
    dut.csr_helper_base_we_i = 0;
    flush_fe();
  }

  void collect_emitted(std::vector<EbpfUop>& out, int max_accept = kOutW) {
    int n = std::min(max_accept, static_cast<int>(dut.out_avail_cnt_o));
    for (int k = 0; k < n; ++k) {
      if ((dut.out_valid_o >> k) & 1U) {
        out.push_back(decode_uop_lane(dut.out_uop_o.data(), dut.out_pc_o.data(),
                                      read_meta_lane(dut.out_meta_o, k), k));
      }
    }
  }

  // Preload all 64B cachelines of an eBPF program into Omni's bndry_predec_v32
  void preload_omni_bndry(uint64_t base_pc, const std::vector<uint8_t>& prog) {
    if (kIsNano) return;
    size_t num_lines = (prog.size() + 63U) / 64U;
    for (size_t li = 0; li < num_lines; ++li) {
      std::array<uint8_t, 64> line{};
      line.fill(0);
      size_t copy_n = std::min<size_t>(64U, prog.size() - li * 64U);
      std::memcpy(line.data(), prog.data() + li * 64U, copy_n);

      uint32_t line_idx = static_cast<uint32_t>(((base_pc + li * 64U) >> 6) & 0x3FFU);
      for (int beat = 0; beat < 4; ++beat) {
        dut.bp_refill_valid_i    = 1;
        dut.bp_refill_beat_i     = beat;
        dut.bp_refill_line_idx_i = line_idx;
        for (int w = 0; w < 4; ++w) {
          uint32_t word = 0;
          std::memcpy(&word, line.data() + beat * 16 + w * 4, 4);
          dut.bp_refill_data_i[w] = word;
        }
        tick();
      }
      dut.bp_refill_valid_i = 0;
      for (int w = 0; w < 44; ++w) {
        tick();
        if (dut.bp_refill_ready_o) break;
      }
    }
  }

  // Stream guest bytes linearly (used for straight-line tests & width-agnostic parity)
  std::vector<EbpfUop> stream_linear(uint64_t base_pc, const std::vector<uint8_t>& bytes,
                                     int bp_mode = 0, XorShift64* rng = nullptr,
                                     bool skip_bndry_preload = false) {
    auto next_accept = [&](int step) -> int {
      if (bp_mode == 1 && rng) return static_cast<int>(rng->next() % (kOutW + 1));
      if (bp_mode == 2) return std::min(1, kOutW);
      if (bp_mode == 3) return std::min(((step & 1) ? 2 : 1), kOutW);
      if (bp_mode == 4) return std::min(2, kOutW);
      return kOutW;
    };
    std::vector<EbpfUop> out;
    if (kIsNano) {
      size_t pos = 0;
      uint64_t fpc = base_pc;
      int idle = 0;
      for (int cyc = 0; cyc < 1000; ++cyc) {
        int acc = next_accept(cyc);
        dut.out_accept_cnt_i = acc;
        if (pos < bytes.size() && dut.xip_fill_ready_o) {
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
        } else {
          dut.xip_fill_valid_i = 0;
        }
        collect_emitted(out, acc);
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
    } else {
      if (!skip_bndry_preload) preload_omni_bndry(base_pc, bytes);
      size_t num_lines = (bytes.size() + 63U) / 64U;
      for (size_t li = 0; li < num_lines; ++li) {
        std::array<uint8_t, 64> line{};
        line.fill(0);
        size_t copy_n = std::min<size_t>(64U, bytes.size() - li * 64U);
        std::memcpy(line.data(), bytes.data() + li * 64U, copy_n);
        uint32_t line_idx = static_cast<uint32_t>(((base_pc + li * 64U) >> 6) & 0x3FFU);
        uint8_t off = 0;
        int guard = 0;
        while (off < copy_n && guard < 256) {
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
          uint8_t nxt = dut.tb_next_off_o;
          if (nxt > off) off = nxt;
          if (dut.tb_line_done_o) break;
        }
        dut.tb_req_valid_i = 0;
        int acc = next_accept(guard + 1);
        dut.out_accept_cnt_i = acc;
        collect_emitted(out, acc);
        tick();
      }
      for (int d = 0; d < 128; ++d) {
        int acc = next_accept(d);
        dut.out_accept_cnt_i = acc;
        collect_emitted(out, acc);
        tick();
        if (!dut.pipe_busy_o && dut.out_valid_o == 0) break;
      }
    }
    const uint64_t end_pc = base_pc + bytes.size();
    out.erase(std::remove_if(out.begin(), out.end(),
                             [&](const EbpfUop& u) {
                               return !u.is_sf && u.pc >= end_pc;
                             }),
              out.end());
    return out;
  }

  // Real 1024x4W L1-UOC refill (incl. is_linmem, is_amo, msz, imm for I08 tests!)
  void uoc_refill(uint64_t pc, uint8_t gbytes, uint8_t rd0, uint8_t rs10, uint8_t rs20,
                  uint8_t op0 = 0, uint8_t msz0 = 3, bool is_linmem0 = false,
                  bool is_amo0 = false, uint64_t imm0 = 0) {
    dut.uoc_rf_valid_i        = 1;
    dut.uoc_rf_pc_i           = pc;
    dut.uoc_rf_sp_entry_i     = 0;
    dut.uoc_rf_sp_exit_i      = 0;
    dut.uoc_rf_guest_bytes_i  = gbytes;
    dut.uoc_rf_guest_ops_i    = 1;
    dut.uoc_rf_uop_valid_i    = 0x1;
    dut.uoc_rf_uop_rd_i       = static_cast<uint32_t>(rd0 & 0x3FU);
    dut.uoc_rf_uop_rs1_i      = static_cast<uint32_t>(rs10 & 0x3FU);
    dut.uoc_rf_uop_rs2_i      = static_cast<uint32_t>(rs20 & 0x3FU);
    dut.uoc_rf_uop_op_i       = static_cast<uint32_t>(op0 & 0x3FU);
    dut.uoc_rf_uop_msz_i      = static_cast<uint32_t>(msz0 & 0x7U);
    dut.uoc_rf_uop_is_linmem_i= is_linmem0 ? 1U : 0U;
    dut.uoc_rf_uop_is_amo_i   = is_amo0 ? 1U : 0U;
    zero_field(dut.uoc_rf_uop_imm_i);
    dut.uoc_rf_uop_imm_i[0]   = static_cast<uint32_t>(imm0 & 0xFFFFFFFFULL);
    dut.uoc_rf_uop_imm_i[1]   = static_cast<uint32_t>((imm0 >> 32) & 0xFFFFFFFFULL);
    tick();
    dut.uoc_rf_valid_i = 0;
  }

  bool uoc_lookup(uint64_t pc, bool* any_oob_out = nullptr, uint8_t* uop_oob_out = nullptr) {
    dut.uoc_lk_valid_i = 1;
    dut.uoc_lk_pc_i    = pc;
    dut.uoc_lk_sp_i    = 0;
    tick(); // SYNC_UOC_RD=1 stage 1
    dut.uoc_lk_valid_i = 0;
    bool hit = (dut.uoc_lk_hit_o != 0);
    if (any_oob_out) *any_oob_out = (dut.uoc_lk_any_oob_o != 0);
    if (uop_oob_out) *uop_oob_out = static_cast<uint8_t>(dut.uoc_lk_uop_oob_o);
    return hit;
  }

  // Real Hardware-in-the-Loop (HIL) closed-loop eBPF program executor:
  // Fetches from live hardware frontend (`bndry_predec`+`D0`+`D1/D2`+`ElasticQ` on Omni,
  // `XIP_SBUF`+`D0`+`D1/D2`+`ElasticQ` on Nano), executes emitted native RV64 uops on
  // MiniExecState, redirects PC on taken branches, runs real `BAILOUT_HELPER` +
  // `CHIMERA.RESUME` on BPF_CALL, and optionally exercises live L1-UOC on every block!
  HilRunResult run_ebpf_hil(uint64_t base_pc, const std::vector<uint8_t>& prog,
                            MiniExecState& st, int max_steps = 8000,
                            bool rand_bp = false, XorShift64* rng = nullptr,
                            bool exercise_uoc = false, bool preload_bndry = true) {
    HilRunResult res{};
    const uint64_t start_cyc = total_cycles;
    const uint64_t end_pc    = base_pc + prog.size();
    if (!kIsNano && preload_bndry) {
      preload_omni_bndry(base_pc, prog);
    }

    uint64_t cur_pc = base_pc;
    int step = 0;
    while (cur_pc >= base_pc && cur_pc < end_pc && step < max_steps) {
      ++step;
      if (exercise_uoc && !kIsNano) {
        // Probe live 1024x4W L1-UOC on every block entry (refill on cold miss!)
        bool hit = uoc_lookup(cur_pc);
        if (hit) {
          ++res.uoc_hits;
        } else {
          ++res.uoc_misses;
          uoc_refill(cur_pc, 8, 10, 11, 12, 0, 3, true, false, 0);
        }
      }

      // Fetch from cur_pc forward until taken branch, bailout/exit, trap, or end_pc
      flush_fe();
      bool redirected = false;
      bool halted     = false;

      // Helper to execute a batch of emitted uops from the frontend queue
      auto process_batch = [&](const std::vector<EbpfUop>& batch) {
        for (const auto& u : batch) {
          if (redirected || halted) break;
          if (u.is_sf) continue;
          if (u.pc < cur_pc || u.pc >= end_pc) continue;
          if (u.is_fp64) ++res.fp64_uops;
          if (u.trap()) {
            ++res.traps;
            res.ok = false;
            halted = true;
            break;
          }
          // Check BPF_CALL (0x85) / BPF_EXIT (0x95) bailout
          if (u.is_bail() || (u.cls == 5 && u.is_dyn && u.op == V32_DYN_BAILOUT_HELPER)) {
            uint8_t guest_op = prog[static_cast<size_t>(u.pc - base_pc)];
            // Exercise real hardware DynEngine BAILOUT_HELPER!
            dut.dyn_req_valid_i    = 1;
            dut.dyn_req_op_i       = V32_DYN_BAILOUT_HELPER;
            dut.dyn_req_bail_cls_i = u.code_upc();
            dut.dyn_req_gpc_i      = u.pc;
            dut.dyn_req_imm_i      = static_cast<uint64_t>(static_cast<uint32_t>(u.imm32));
            tick();
            bool bail_fired = (dut.dyn_bail_jump_fire_o != 0);
            dut.dyn_req_valid_i = 0;
            if (!bail_fired) res.ok = false;

            if (guest_op == ebpf_op::CALL) {
              ++res.helper_calls;
              ++res.guest_insns;
              // Real hardware CHIMERA.RESUME: BAILOUT_HELPER transitions CSR_CHIM_MODE
              // to native helper (pack_id=0, saved_pack_id=7); CHIMERA.RESUME restores pack_id=7!
              const uint64_t saved_mode = dut.csr_chim_mode_i;
              dut.csr_chim_mode_i = pack_mode_csr(0, 7, false, false, true, false,
                                                  true, true, false, V32_MODE_VAR_LUT, false, true, 2, 8);
              uint64_t next_pc = u.pc + 8ULL;
              dut.dyn_req_valid_i = 1;
              dut.dyn_req_op_i    = V32_DYN_CHIMERA_RESUME;
              dut.dyn_req_rs1_i   = next_pc;
              dut.dyn_req_rs2_i   = dut.guest_sp_val_i;
              dut.dyn_req_imm_i   = 0;
              tick();
              bool resumed = (dut.dyn_resume_fire_o != 0 &&
                              dut.dyn_resume_next_pc_o == next_pc &&
                              dut.dyn_resume_pack_id_o == 7);
              dut.dyn_req_valid_i = 0;
              dut.csr_chim_mode_i = saved_mode;
              if (!resumed) res.ok = false;
              cur_pc = next_pc;
              redirected = true;
              break;
            } else if (guest_op == ebpf_op::EXIT) {
              ++res.guest_insns;
              res.exited = true;
              halted = true;
              break;
            } else {
              // Unexpected bailout (e.g. cold opcode)
              res.ok = false;
              halted = true;
              break;
            }
          }

          if (u.cls == 3 || u.cls == 4) {
            if (u.dom == 2 && u.is_linmem) ++res.mem_linmem_uops;
            else                           ++res.mem_non_linmem;
            if (u.is_amo) ++res.amo_uops;
          }

          if (u.cls == 1) {
            // Branch uop (op=4 JAL, op=0 COND)
            ++res.uops_executed;
            if (u.mlast()) ++res.guest_insns;
            bool taken = false;
            if (u.op == 4) {
              taken = true;
            } else if (u.op == 0) {
              taken = eval_branch_cond(u.msz_subop, st.rd_reg(u.rs1), st.rd_reg(u.rs2));
            }
            if (taken) {
              uint64_t tgt = (u.pc & 0xFFFFFFFF00000000ULL) |
                             static_cast<uint64_t>(static_cast<uint32_t>(u.imm32));
              ++res.branches_taken;
              if (tgt <= u.pc) ++res.back_branches;
              cur_pc = tgt;
              redirected = true;
              break;
            } else {
              cur_pc = u.pc + u.eff_len();
            }
          } else {
            st.exec_uop(u.cls, u.op, u.rd, u.rs1, u.rs2, u.use_imm, u.wr_rd,
                        static_cast<int64_t>(u.imm32), u.mlast(), 0,
                        u.msz_subop, u.is_amo);
            ++res.uops_executed;
            if (u.mlast()) {
              ++res.guest_insns;
              cur_pc = u.pc + u.eff_len();
            }
          }
        }
      };

      if (kIsNano) {
        size_t pos = static_cast<size_t>(cur_pc - base_pc);
        uint64_t fpc = cur_pc;
        int idle = 0;
        for (int cyc = 0; cyc < 1200 && !redirected && !halted; ++cyc) {
          int acc = (rand_bp && rng) ? static_cast<int>(rng->next() % (kOutW + 1)) : kOutW;
          dut.out_accept_cnt_i = acc;
          if (pos < prog.size() && dut.xip_fill_ready_o) {
            uint64_t chunk = 0;
            for (int b = 0; b < 8; ++b) {
              if (pos + b < prog.size()) {
                chunk |= static_cast<uint64_t>(prog[pos + b]) << (8 * b);
              }
            }
            dut.xip_fill_valid_i = 1;
            dut.xip_fill_pc_i    = fpc;
            dut.xip_fill_data_i  = chunk;
            pos += 8;
            fpc += 8;
          } else {
            dut.xip_fill_valid_i = 0;
          }
          std::vector<EbpfUop> batch;
          collect_emitted(batch, acc);
          tick();
          dut.xip_fill_valid_i = 0;
          if (!batch.empty()) process_batch(batch);
          if (pos >= prog.size()) {
            if (!dut.pipe_busy_o && dut.out_valid_o == 0 && dut.xip_sbuf_bytes_o == 0) {
              if (++idle >= 3) break;
            } else {
              idle = 0;
            }
          }
        }
        if (!redirected && !halted && cur_pc >= end_pc) break;
      } else {
        // Omni 64B cacheline streaming starting at cur_pc, crossing 64B lines seamlessly!
        size_t start_line = static_cast<size_t>((cur_pc - base_pc) >> 6);
        uint8_t start_off = static_cast<uint8_t>((cur_pc - base_pc) & 0x3FU);
        size_t num_lines  = (prog.size() + 63U) / 64U;
        for (size_t li = start_line; li < num_lines && !redirected && !halted; ++li) {
          std::array<uint8_t, 64> line{};
          line.fill(0);
          size_t copy_n = std::min<size_t>(64U, prog.size() - li * 64U);
          std::memcpy(line.data(), prog.data() + li * 64U, copy_n);
          uint32_t line_idx = static_cast<uint32_t>(((base_pc + li * 64U) >> 6) & 0x3FFU);
          uint8_t off = (li == start_line) ? start_off : 0;
          int guard = 0;
          while (off < copy_n && guard < 256 && !redirected && !halted) {
            ++guard;
            int acc = (rand_bp && rng) ? static_cast<int>(rng->next() % (kOutW + 1)) : kOutW;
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
            std::vector<EbpfUop> batch;
            collect_emitted(batch, acc);
            tick();
            if (!batch.empty()) process_batch(batch);
            uint8_t nxt = dut.tb_next_off_o;
            if (nxt > off) off = nxt;
            if (dut.tb_line_done_o) break;
          }
          dut.tb_req_valid_i = 0;
          // Wait until D0 releases line_done_q (e.g. after multi-uop LD_IMM64/JMP32 drains)
          // so the next 64B cacheline never sees stale tb_line_done_o from li!
          for (int clr = 0; clr < 64 && !redirected && !halted; ++clr) {
            int acc = (rand_bp && rng) ? static_cast<int>(rng->next() % (kOutW + 1)) : kOutW;
            dut.out_accept_cnt_i = acc;
            std::vector<EbpfUop> batch;
            collect_emitted(batch, acc);
            tick();
            if (!batch.empty()) process_batch(batch);
            if (!dut.tb_line_done_o) break;
          }
        }
        // Drain remaining uops from D1/D2/ElasticQ for this straight-line run!
        for (int d = 0; d < 128 && !redirected && !halted; ++d) {
          int acc = (rand_bp && rng) ? static_cast<int>(rng->next() % (kOutW + 1)) : kOutW;
          dut.out_accept_cnt_i = acc;
          std::vector<EbpfUop> batch;
          collect_emitted(batch, acc);
          tick();
          if (!batch.empty()) process_batch(batch);
          if (!dut.pipe_busy_o && dut.out_valid_o == 0) break;
        }
        if (!redirected && !halted && cur_pc >= end_pc) break;
      }
      if (halted) break;
    }
    dut.tb_req_valid_i   = 0;
    dut.xip_fill_valid_i = 0;
    dut.out_accept_cnt_i = kOutW;
    res.cycles = total_cycles - start_cyc;
    return res;
  }
};

} // namespace

int main(int argc, char** argv) {
  std::string json_out;
  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--json-out") == 0 && i + 1 < argc) {
      json_out = argv[++i];
    }
  }

  std::string suite_name = kIsNano
      ? ("ebpf_stress_nano_" + std::to_string(kNanoUocKb) + "k")
      : (kOutW == 8 ? "ebpf_stress_pod_8w" : "ebpf_stress_omni_4w");

  EbpfBench b(argc, argv);
  SuiteReporter rep(suite_name, V32_BUILD_MODE_STR);

  // ==========================================================================
  // CASE 1: RFC 9669 eBPF Pack Load, ISA Conformance, 16B Straddle & Fail-Closed
  // ==========================================================================
  rep.begin_case("Case1_eBPF_Pack_Load_And_ISA_Conformance");
  b.reset_dut();
  b.reset_case();

  rep.check(b.load_pack(PACK_V32_ID_EBPF_V32),
            "Loaded & CRC-32C activated real ebpf_v32 CP32 bundle");
  rep.check(b.dut.crc_ok_o == 1 && b.dut.pack_ready_o == 1 && b.dut.active_pack_id_o == 7,
            "ebpf_v32 reports crc_ok==1, pack_ready==1, active_pack_id==7");
  b.enter_ebpf_mode();

  // 1A. Full RFC 9669 ISA conformance program (closed-loop HIL execution!)
  {
    auto prog = make_ebpf_isa_conformance_stream();
    MiniExecState st;
    st.reset();
    const uint64_t fp = 0x0000000000002000ULL;
    st.wr_reg(kEbpfHostReg[10], fp); // R10 = frame pointer (x8)
    auto r = b.run_ebpf_hil(0x00100000ULL, prog, st);

    rep.check(r.ok && r.exited && r.traps == 0,
              "eBPF ISA conformance stream executed closed-loop to BPF_EXIT with 0 traps");
    rep.check_eq(st.rd_reg(kEbpfHostReg[1]), 0x0000000000000000ULL,
                 "ALU32 0xFFFF_FFFF + 1 == 0 & DIV/MOD-by-zero (64b & 32b hi!=0) == 0 & branches skipped traps");
    rep.check_eq(st.rd_reg(kEbpfHostReg[2]), 0x0000000080000000ULL,
                 "ALU32 MOV32_K 0x8000_0000 zero-extends to 0x0000_0000_8000_0000 (NOT sign-ext!)");
    rep.check_eq(st.rd_reg(kEbpfHostReg[3]), 0x00000000FFFFFFFFULL,
                 "ALU32 0 - 1 zero-extends to 0x0000_0000_FFFF_FFFF");
    rep.check_eq(st.rd_reg(kEbpfHostReg[4]), 0xCAFEBABE87654321ULL,
                 "16B LD_IMM64 exact 64b value with lo32[31]==1 AND byte15==0xCA (0 sign-ext corruption)");
    rep.check_eq(st.rd_reg(kEbpfHostReg[5]), 257ULL,
                 "ALU64 MUL/DIV/MOD/XOR/LSH/RSH + JSGT32_X not-taken -> R5 == 257");
    rep.check_eq(st.rd_reg(kEbpfHostReg[6]), 0xCAFEBABE87654321ULL,
                 "LDX_DW / STX_DW exact 64-bit roundtrip");
    rep.check_eq(st.rd_reg(kEbpfHostReg[7]), 0x0000000013572468ULL,
                 "DUAL_LE ST_MEM_W + LDX_W exact 32-bit zero-extended roundtrip");
    rep.check_eq(st.rd_reg(kEbpfHostReg[8]), 256ULL,
                 "STX_H / LDX_H exact 16-bit zero-extended roundtrip");
    rep.check_eq(st.rd_reg(kEbpfHostReg[9]), 0ULL,
                 "STX_B / LDX_B exact 8-bit zero-extended roundtrip");
    rep.check_eq(st.ld64(fp - 8), 0xCAFEBABE87654321ULL + 256ULL,
                 "BPF_ATOMIC ATOMIC_DW AMOADD atomically added R5 (256) to [R10-8]");
    rep.check_eq(static_cast<uint64_t>(st.ld16(fp - 24)), 0x3412ULL,
                 "BPF_END TO_BE(16) via Zbb REV8 swaps 0x1234 -> 0x3412 (htons)");
    rep.check_eq(static_cast<uint64_t>(st.ld32(fp - 28)), 0x78563412ULL,
                 "BPF_END TO_BE(32) via Zbb REV8 swaps 0x12345678 -> 0x78563412 (htonl)");
    rep.check_eq(static_cast<uint64_t>(st.ld16(fp - 30)), 0x3412ULL,
                 "BPF_END TO_LE(16) masks 0x78563412 -> 0x3412");
    rep.check_eq(st.rd_reg(kEbpfHostReg[0]), 257ULL,
                 "BPF_CALL helper + CHIMERA.RESUME + BPF_EXIT returned exact R0 == 257");
    rep.check(r.helper_calls == 1 && r.branches_taken == 3 &&
              r.mem_linmem_uops >= 10 && r.mem_non_linmem == 0 && r.amo_uops == 1 &&
              st.x0_write_attempts == 0 && r.fp64_uops == 0,
              "100% eBPF mem ops I08-guarded (dom=2,is_linmem=1), 0 x0 writes, 0 FP64 ops");
  }

  // 1B. 16-byte LD_IMM64 intentionally straddling a 64B cacheline boundary (offset 56..71)!
  {
    auto strad = make_ebpf_ld_imm64_straddle_64b();
    MiniExecState st;
    st.reset();
    auto r = b.run_ebpf_hil(0x00120000ULL, strad, st);
    rep.check(r.ok && r.traps == 0 &&
              st.rd_reg(kEbpfHostReg[1]) == 28ULL &&
              st.rd_reg(kEbpfHostReg[4]) == 0xDEADBEEF98765433ULL,
              "16B LD_IMM64 straddling 64B line boundary (off 56..71) preserves byte15 & lo32[31]");
  }

  // 1C. Fail-closed unsupported BPF_ATOMIC subop (imm==0x51 via cam_hi_byte4_en) & cold JSGT32_K
  {
    b.flush_fe();
    auto bad_amo = b.stream_linear(0x00130000ULL, make_ebpf_unsupported_atomic_stream());
    bool amo_bailed = (!bad_amo.empty() && bad_amo[0].is_bail() && !bad_amo[0].is_amo);
    rep.check(amo_bailed,
              "Unsupported BPF_ATOMIC (imm=0x51) fails closed via cam_hi_byte4_en (bails out, NOT AMOADD)");

    std::vector<uint8_t> jsgt32_k;
    ebpf_emit(jsgt32_k, ebpf_op::JSGT32_K, 2, 0, 1, 0);
    b.flush_fe();
    auto jsgt_out = b.stream_linear(0x00130100ULL, jsgt32_k);
    rep.check(jsgt_out.size() == 3 && !jsgt_out[0].is_bail() && !jsgt_out[0].trap() &&
              jsgt_out[2].cls == 1,
              "JSGT32_K (0x66) executes 100% natively in HW via Map-1 Tier-0 LUT (3 uops, 0 bailout)");

    std::vector<uint8_t> pseudo_ld;
    ebpf_emit(pseudo_ld, ebpf_op::LD_IMM64, 2, 1, 0, 0x12345678); // src_reg=1 BPF map pseudo-load
    ebpf_emit(pseudo_ld, 0x00, 0, 0, 0, 0);
    b.flush_fe();
    auto pseudo_out = b.stream_linear(0x00130200ULL, pseudo_ld);
    rep.check(!pseudo_out.empty() && pseudo_out[0].is_bail() && !pseudo_out[0].trap(),
              "LD_IMM64 map pseudo-load (src_reg=1) cleanly fails closed to BAILOUT_HELPER (0 silent mis-exec)");
  }
  rep.finish_case(b.case_cycles, b.case_hash);

  // ==========================================================================
  // CASE 2: Real XDP IPv4/UDP Packet Filter + RFC 1071 Checksum Loop (224 B)
  // ==========================================================================
  rep.begin_case("Case2_eBPF_XDP_IPv4_UDP_Filter_And_RFC1071_Checksum");
  b.reset_case();
  {
    auto xdp = make_ebpf_xdp_ipv4_udp_filter();
    if (!kIsNano) b.preload_omni_bndry(0x00200000ULL, xdp);

    auto run_pkt = [&](const std::array<uint8_t, 64>& pkt, uint64_t& r0_out,
                       uint64_t& csum_out, HilRunResult& hr_out) {
      MiniExecState st;
      st.reset();
      const uint64_t pkt_base = 0x0000000000000000ULL;
      const uint64_t fp       = 0x0000000000001000ULL;
      for (size_t i = 0; i < pkt.size(); ++i) st.st8(pkt_base + i, pkt[i]);
      st.wr_reg(kEbpfHostReg[1], pkt_base); // R1 = packet offset 0
      st.wr_reg(kEbpfHostReg[10], fp);      // R10 = stack frame pointer
      hr_out   = b.run_ebpf_hil(0x00200000ULL, xdp, st, 8000, false, nullptr, !kIsNano, false);
      r0_out   = st.rd_reg(kEbpfHostReg[0]);
      csum_out = st.ld64(fp - 8);
    };

    // Packet A: IPv4 + UDP dst port 443 -> XDP_PASS (2) + exact RFC 1071 folded checksum!
    auto pkt_pass = make_eth_ipv4_udp_packet(0x0800, 17, 443);
    uint64_t r0_a = 0, csum_a = 0;
    HilRunResult hr_a{};
    run_pkt(pkt_pass, r0_a, csum_a, hr_a);
    const uint32_t exp_csum = expected_ipv4_hdr_sum_le16(pkt_pass);
    rep.check(hr_a.ok && hr_a.exited && r0_a == ebpf_op::XDP_PASS &&
              csum_a == exp_csum && hr_a.back_branches == 9 && hr_a.helper_calls == 1,
              "XDP IPv4/UDP port 443 -> XDP_PASS(2) + exact RFC 1071 checksum + 9 back-br + CALL");

    // Packet B: IPv4 + UDP dst port 5353 (blocked mDNS) -> XDP_DROP (1)
    auto pkt_drop = make_eth_ipv4_udp_packet(0x0800, 17, 5353);
    uint64_t r0_b = 0, csum_b = 0;
    HilRunResult hr_b{};
    run_pkt(pkt_drop, r0_b, csum_b, hr_b);
    rep.check(hr_b.ok && hr_b.exited && r0_b == ebpf_op::XDP_DROP && hr_b.helper_calls == 0,
              "XDP IPv4/UDP port 5353 (blocked) -> XDP_DROP(1) immediately");

    // Packet C: ARP 0x0806 -> fast-path XDP_PASS (2)
    auto pkt_arp = make_eth_ipv4_udp_packet(0x0806, 0, 0);
    uint64_t r0_c = 0, csum_c = 0;
    HilRunResult hr_c{};
    run_pkt(pkt_arp, r0_c, csum_c, hr_c);
    rep.check(hr_c.ok && hr_c.exited && r0_c == ebpf_op::XDP_PASS,
              "XDP non-IPv4 ARP 0x0806 -> fast-path XDP_PASS(2)");

    // On Nano SKU with UOC_KB > 0: verify warm 1-cycle Nano UOC hit on 1-uop XDP entry PC (glen=8)!
    // (Note: 5-uop LD_IMM64 has mfirst&&mlast==0 so it intentionally bypasses 1-uop Nano UOC;
    //  its glen==0 -> 16B decoding is verified directly in Case 1A & Case 1B above!)
    if (kIsNano && kNanoUocKb > 0) {
      b.dut.nano_uoc_lk_valid_i = 1;
      b.dut.nano_uoc_lk_pc_i    = 0x00200000ULL;
      b.dut.eval();
      bool xdp_hit = (b.dut.nano_uoc_hit_o != 0 && b.dut.nano_uoc_glen_o == 8);
      b.tick();
      b.dut.nano_uoc_lk_valid_i = 0;
      rep.check(xdp_hit,
                "Nano SKU UOC hits cached 1-uop 8B XDP entry PC in 1 cycle (glen == 8)");
    }
    rep.add_metric_u64("xdp_pass_guest_insns", hr_a.guest_insns);
    rep.add_metric_u64("xdp_pass_uops", hr_a.uops_executed);
    rep.add_metric_u64("xdp_pass_cycles", hr_a.cycles);
    rep.add_metric_u64("xdp_expected_rfc1071_csum", exp_csum);
  }
  rep.finish_case(b.case_cycles, b.case_hash);

  // ==========================================================================
  // CASE 3: High-Intensity Sustained Stress (512 Iterations + 64B Straddle +
  //         Randomized Backpressure + 1 MiB / 4 MiB Multi-Program Aliasing)
  // ==========================================================================
  rep.begin_case("Case3_eBPF_Sustained_Stress_512Iter_Aliasing_And_Backpressure");
  b.reset_case();
  {
    constexpr uint64_t kIters = 512ULL;
    auto loop_prog = make_ebpf_stress_loop_96b();
    auto pkt = make_eth_ipv4_udp_packet(0x0800, 17, 443);

    // Compute exact closed-form mathematical oracle for 512 iterations of make_ebpf_stress_loop_96b()
    const uint64_t eth_le  = static_cast<uint64_t>(pkt[12]) | (static_cast<uint64_t>(pkt[13]) << 8);
    const uint64_t ip_pr   = static_cast<uint64_t>(pkt[23]);
    const uint64_t udp_le  = static_cast<uint64_t>(pkt[36]) | (static_cast<uint64_t>(pkt[37]) << 8);
    uint64_t exp_r5 = 0, exp_r8 = 0;
    for (uint64_t i = 0; i < kIters; ++i) {
      exp_r5 = static_cast<uint64_t>(static_cast<uint32_t>(exp_r5 + eth_le)); // ADD32_X zext!
      exp_r5 ^= ip_pr;
      exp_r5 += udp_le;
      exp_r8 += exp_r5;
    }

    MiniExecState st;
    st.reset();
    const uint64_t pkt_base = 0x0000000000000000ULL;
    const uint64_t fp       = 0x0000000000002000ULL;
    for (size_t i = 0; i < pkt.size(); ++i) st.st8(pkt_base + i, pkt[i]);
    st.st64(fp - 16, 0ULL);               // atomic counter = 0
    st.wr_reg(kEbpfHostReg[1], pkt_base); // R1 = pkt
    st.wr_reg(kEbpfHostReg[5], 0ULL);     // R5 = acc
    st.wr_reg(kEbpfHostReg[6], 1ULL);     // R6 = atomic inc (+1)
    st.wr_reg(kEbpfHostReg[8], 0ULL);     // R8 = total
    st.wr_reg(kEbpfHostReg[9], kIters);   // R9 = 512 iterations!
    st.wr_reg(kEbpfHostReg[10], fp);      // R10 = fp

    XorShift64 stress_rng(0xEB9F5120CAFE0001ULL);
    auto sr = b.run_ebpf_hil(0x00300000ULL, loop_prog, st, 2000,
                             /*rand_bp=*/true, &stress_rng,
                             /*exercise_uoc=*/!kIsNano, /*preload_bndry=*/true);

    rep.check(sr.ok && sr.traps == 0 && sr.guest_insns == kIters * 12ULL &&
              sr.back_branches == kIters - 1ULL && sr.amo_uops == kIters &&
              st.rd_reg(kEbpfHostReg[5]) == exp_r5 &&
              st.rd_reg(kEbpfHostReg[8]) == exp_r8 &&
              st.ld64(fp - 16) == kIters &&
              st.rd_reg(kEbpfHostReg[9]) == 0ULL,
              "512-iter 64B-straddling stress loop under random backpressure: exact sum, atomic==512, 0 traps");

    // Width-agnostic backpressure bit-exact parity sweep on 96B straddling loop (1W/1.5W/2W/Full/Random)
    b.flush_fe();
    auto ref_full = b.stream_linear(0x00310000ULL, loop_prog, /*bp_mode=*/0);
    XorShift64 bp_rng(0x5A5A1234DEADBEEFULL);
    auto run_1w   = (b.flush_fe(), b.stream_linear(0x00310000ULL, loop_prog, 2, nullptr, true));
    auto run_15w  = (b.flush_fe(), b.stream_linear(0x00310000ULL, loop_prog, 3, nullptr, true));
    auto run_2w   = (b.flush_fe(), b.stream_linear(0x00310000ULL, loop_prog, 4, nullptr, true));
    auto run_rand = (b.flush_fe(), b.stream_linear(0x00310000ULL, loop_prog, 1, &bp_rng, true));
    auto same_uop_stream = [](const std::vector<EbpfUop>& a, const std::vector<EbpfUop>& b_v) {
      if (a.size() != b_v.size()) return false;
      for (size_t i = 0; i < a.size(); ++i) {
        if (a[i].cls != b_v[i].cls || a[i].op != b_v[i].op ||
            a[i].rd != b_v[i].rd || a[i].rs1 != b_v[i].rs1 ||
            a[i].rs2 != b_v[i].rs2 || a[i].imm32 != b_v[i].imm32 ||
            a[i].pc != b_v[i].pc || a[i].is_amo != b_v[i].is_amo ||
            a[i].is_linmem != b_v[i].is_linmem) return false;
      }
      return true;
    };
    rep.check(ref_full.size() == 19 &&
              same_uop_stream(ref_full, run_1w) &&
              same_uop_stream(ref_full, run_15w) &&
              same_uop_stream(ref_full, run_2w) &&
              same_uop_stream(ref_full, run_rand),
              "Width-agnostic 1W/1.5W/2W/Full/Random accept_cnt_i parity: 0 dropped/dup uops");

    const uint64_t uop_ipc_x1000 = (sr.cycles > 0) ? (sr.uops_executed * 1000ULL / sr.cycles) : 0ULL;
    const uint64_t g_ipc_x1000   = (sr.cycles > 0) ? (sr.guest_insns * 1000ULL / sr.cycles) : 0ULL;
    rep.add_metric_u64("stress_iterations", kIters);
    rep.add_metric_u64("stress_guest_insns", sr.guest_insns);
    rep.add_metric_u64("stress_uops_executed", sr.uops_executed);
    rep.add_metric_u64("stress_cycles", sr.cycles);
    rep.add_metric_u64("stress_guest_ipc_x1000", g_ipc_x1000);
    rep.add_metric_u64("stress_uop_ipc_x1000", uop_ipc_x1000);
    if (!kIsNano) {
      const uint64_t loop_uoc_pct = ((sr.uoc_hits + sr.uoc_misses) > 0)
                                        ? (sr.uoc_hits * 100ULL / (sr.uoc_hits + sr.uoc_misses))
                                        : 0ULL;
      rep.check(loop_uoc_pct >= 99ULL,
                "Sustained 512-iter eBPF loop achieves >= 99% live L1-UOC warm hit rate");
      rep.add_metric_u64("stress_loop_uoc_hit_pct", loop_uoc_pct);

      // 3B. 1 MiB (8-program) & 4 MiB (5-program) eBPF Multi-Program L1-UOC Aliasing Stress
      b.dut.uoc_inv_all_i = 1;
      b.tick();
      b.dut.uoc_inv_all_i = 0;

      // 8 eBPF programs at 1 MiB stride (0x00100000 * p) -> proves UOC_WAY4_HI_XOR_EN == 1!
      constexpr int kSeg1M = 8;
      constexpr int kRounds = 100;
      for (int p = 0; p < kSeg1M; ++p) {
        uint64_t pc = 0x01000000ULL + static_cast<uint64_t>(p) * 0x00100000ULL;
        b.uoc_refill(pc, 8, 10, 11, 12, 0, 3, true, false, 0);
      }
      uint64_t hits_1m = 0, tot_1m = 0;
      for (int rd = 0; rd < kRounds; ++rd) {
        for (int p = 0; p < kSeg1M; ++p) {
          uint64_t pc = 0x01000000ULL + static_cast<uint64_t>(p) * 0x00100000ULL;
          ++tot_1m;
          if (b.uoc_lookup(pc)) ++hits_1m;
        }
      }
      const uint64_t pct_1m = (hits_1m * 100ULL) / tot_1m;

      // 5 eBPF programs at 4 MiB stride (0x00400000 * p)
      b.dut.uoc_inv_all_i = 1;
      b.tick();
      b.dut.uoc_inv_all_i = 0;
      constexpr int kSeg4M = 5;
      for (int p = 0; p < kSeg4M; ++p) {
        uint64_t pc = 0x02000000ULL + static_cast<uint64_t>(p) * 0x00400000ULL;
        b.uoc_refill(pc, 8, 10, 11, 12, 0, 3, true, false, 0);
      }
      uint64_t hits_4m = 0, tot_4m = 0;
      for (int rd = 0; rd < kRounds; ++rd) {
        for (int p = 0; p < kSeg4M; ++p) {
          uint64_t pc = 0x02000000ULL + static_cast<uint64_t>(p) * 0x00400000ULL;
          ++tot_4m;
          if (b.uoc_lookup(pc)) ++hits_4m;
        }
      }
      const uint64_t pct_4m = (hits_4m * 100ULL) / tot_4m;

      rep.check(pct_1m >= 95ULL && pct_4m >= 95ULL,
                "Multi-program eBPF L1-UOC aliasing (8x 1 MiB & 5x 4 MiB) >= 95% warm hit rate");
      rep.add_metric_u64("uoc_ebpf_1mib_8prog_hit_pct", pct_1m);
      rep.add_metric_u64("uoc_ebpf_4mib_5prog_hit_pct", pct_4m);
    }
  }
  rep.finish_case(b.case_cycles, b.case_hash);

  // ==========================================================================
  // CASE 4: Live eBPF Hot-Reload & Selective 64B SMC Coherence
  // ==========================================================================
  rep.begin_case("Case4_eBPF_Live_HotReload_And_SMC_Coherence");
  b.reset_case();
  {
    const uint64_t hot_pc = 0x00400000ULL;
    // Program v1: MOV64_K R0, 0x1111; EXIT
    std::vector<uint8_t> prog_v1;
    ebpf_emit(prog_v1, ebpf_op::MOV64_K, 0, 0, 0, 0x1111);
    ebpf_emit(prog_v1, ebpf_op::EXIT,    0, 0, 0, 0);

    // Program v2: MOV64_K R0, 0x2222; EXIT (hot-reloaded at SAME PC!)
    std::vector<uint8_t> prog_v2;
    ebpf_emit(prog_v2, ebpf_op::MOV64_K, 0, 0, 0, 0x2222);
    ebpf_emit(prog_v2, ebpf_op::EXIT,    0, 0, 0, 0);

    MiniExecState st1;
    st1.reset();
    auto r1 = b.run_ebpf_hil(hot_pc, prog_v1, st1);
    rep.check(r1.ok && r1.exited && st1.rd_reg(kEbpfHostReg[0]) == 0x1111ULL,
              "eBPF Program v1 executed cleanly (R0 == 0x1111)");

    if (!kIsNano) {
      // Populate v1 + 16 unrelated hot eBPF programs on distinct 64B cachelines (cl_idx 1..16 vs 0)
      b.dut.uoc_inv_all_i = 1;
      b.tick();
      b.dut.uoc_inv_all_i = 0;
      b.uoc_refill(hot_pc, 16, 10, 0, 0);
      for (int i = 1; i <= 16; ++i) {
        b.uoc_refill(hot_pc + static_cast<uint64_t>(i) * 0x40ULL, 16, 10, 0, 0);
      }
      bool v1_warm_hit = b.uoc_lookup(hot_pc);

      // Selective 64B SMC scrub of ONLY hot_pc (coh_inv_all_i = 0) + bp_smc_inv!
      b.dut.uoc_coh_inv_valid_i   = 1;
      b.dut.uoc_coh_inv_pc_i      = hot_pc;
      b.dut.uoc_coh_inv_all_i     = 0;
      b.dut.bp_smc_inv_valid_i    = 1;
      b.dut.bp_smc_inv_line_idx_i = static_cast<uint32_t>((hot_pc >> 6) & 0x3FFU);
      b.tick();
      b.dut.uoc_coh_inv_valid_i = 0;
      b.dut.bp_smc_inv_valid_i  = 0;
      for (int w = 0; w < 300; ++w) {
        b.tick();
        if (!b.dut.uoc_scrub_busy_o) break;
      }
      bool v1_scrubbed = !b.uoc_lookup(hot_pc);
      int retained = 0;
      for (int i = 1; i <= 16; ++i) {
        if (b.uoc_lookup(hot_pc + static_cast<uint64_t>(i) * 0x40ULL)) ++retained;
      }
      rep.check(v1_warm_hit && v1_scrubbed && retained == 16,
                "64B selective SMC scrub (coh_inv_all=0) kills stale v1 while retaining 16/16 unrelated eBPF lines");
      rep.add_metric_u64("smc_unrelated_retained_of_16", static_cast<uint64_t>(retained));
    }

    // Reload & execute Program v2 at the EXACT same hot_pc!
    MiniExecState st2;
    st2.reset();
    auto r2 = b.run_ebpf_hil(hot_pc, prog_v2, st2);
    rep.check(r2.ok && r2.exited && st2.rd_reg(kEbpfHostReg[0]) == 0x2222ULL,
              "Hot-reloaded eBPF Program v2 at same PC executed exact new code (R0 == 0x2222)");

    // Method B: XCMD_INVALIDATE + re-activate ebpf_v32 -> epoch bump + 1-cycle UOC wipe!
    const uint8_t epoch_before = b.dut.patch_epoch_o;
    if (!kIsNano) b.uoc_refill(hot_pc, 16, 10, 0, 0);
    rep.check(b.load_pack(PACK_V32_ID_EBPF_V32), "Re-activated ebpf_v32 after XCMD_INVALIDATE");
    b.enter_ebpf_mode();
    const uint8_t epoch_after = b.dut.patch_epoch_o;
    bool stale_after_inv = (!kIsNano) ? b.uoc_lookup(hot_pc) : false;
    rep.check(epoch_after != epoch_before && !stale_after_inv,
              "XCMD_INVALIDATE + hot-reload bumps patch_epoch and eliminates 100% stale UOC lines");
  }
  rep.finish_case(b.case_cycles, b.case_hash);

  // ==========================================================================
  // CASE 5: Adversarial Sandbox (I08 66b Wrap + Atomic OOB + Dynamic Shrink),
  //         CSR_CHIM_SP_BOUND Stack Overflow, and Hard-RT Safepoint (<= 8 cyc)
  // ==========================================================================
  rep.begin_case("Case5_eBPF_Adversarial_Sandbox_I08_StackGuard_And_Safepoint");
  b.reset_case();
  {
    // 5A. Direct hardware v32_linmem_oob 66-bit wrap-safe probe (mosaic_chimera_v32_pkg!)
    constexpr uint64_t kLimit = 0x0000000000010000ULL; // 64 KiB eBPF sandbox
    b.dut.i08_probe_en_i    = 1;
    b.dut.i08_probe_limit_i = kLimit;

    // In-bounds edge: 0xFFF8 + 0 + sz=8 == 0x10000 <= limit -> OK (0)
    b.dut.i08_probe_eff_off_i    = 0xFFF8ULL;
    b.dut.i08_probe_static_off_i = 0ULL;
    b.dut.i08_probe_sz_i         = 8;
    b.dut.eval();
    bool p_inbounds = (b.dut.i08_probe_oob_o == 0);

    // 1-byte overflow edge: 0xFFFC + 0 + sz=8 == 0x10004 > limit -> OOB (1)
    b.dut.i08_probe_eff_off_i    = 0xFFFCULL;
    b.dut.i08_probe_static_off_i = 0ULL;
    b.dut.i08_probe_sz_i         = 8;
    b.dut.eval();
    bool p_edge_oob = (b.dut.i08_probe_oob_o == 1);

    // Adversarial 64-bit unsigned wraparound attack:
    // eff_off = 0xFFFF_FFFF_FFFF_FFF8, static_off = 0x10, sz = 8
    // 64-bit mod arithmetic wraps to 0x10 (inside 64 KiB!), 66-bit I08 MUST trap OOB!
    b.dut.i08_probe_eff_off_i    = 0xFFFFFFFFFFFFFFF8ULL;
    b.dut.i08_probe_static_off_i = 0x10ULL;
    b.dut.i08_probe_sz_i         = 8;
    b.dut.eval();
    bool p_wrap_oob = (b.dut.i08_probe_oob_o == 1);

    // P1-FE-9: Signed negative eBPF stack offsets (static_off33 = 33'h1_FFFF_FFF8 = -8):
    //   Valid [R10=0x1000 - 8] (sz=8) -> OOB == 0; Underflow [R10=0x4 - 8] (sz=8) -> OOB == 1!
    b.dut.i08_probe_eff_off_i    = 0x1000ULL;
    b.dut.i08_probe_static_off_i = 0x1FFFFFFF8ULL; // 33-bit signed -8
    b.dut.i08_probe_sz_i         = 8;
    b.dut.eval();
    bool p_neg_valid = (b.dut.i08_probe_oob_o == 0);

    b.dut.i08_probe_eff_off_i    = 0x4ULL;
    b.dut.i08_probe_static_off_i = 0x1FFFFFFF8ULL; // 4 - 8 = -4 -> underflow OOB!
    b.dut.i08_probe_sz_i         = 8;
    b.dut.eval();
    bool p_neg_underflow = (b.dut.i08_probe_oob_o == 1);
    b.dut.i08_probe_en_i = 0;

    rep.check(p_inbounds && p_edge_oob && p_wrap_oob && p_neg_valid && p_neg_underflow,
              "Hardware v32_linmem_oob passes edges & signed [R10-8], traps 1B ovf, 64b wrap & underflow");

    // 5B. Live hardware L1-UOC I08 guard on BPF_ATOMIC OOB & dynamic sandbox shrink (0 stale bounds_ok!)
    constexpr uint64_t kLmBase = 0x0000000040000000ULL;
    b.dut.uoc_inv_all_i = 1;
    b.tick();
    b.dut.uoc_inv_all_i = 0;
    b.dut.uoc_en_i              = 1;
    b.dut.uoc_linmem_en_i       = 1;
    b.dut.uoc_linmem_guard_en_i = 1;
    b.dut.uoc_linmem_base_i     = kLmBase;
    b.dut.uoc_linmem_limit_i    = kLimit; // 64 KiB

    // Refill 2 cached eBPF lines (u_uoc expects full host addr = linmem_base + offset!):
    //   Line A (0x00500000): ATOMIC_DW (is_amo=1, is_linmem=1, msz=3 -> 8B) at offset 0x2000 (in bounds!)
    //   Line B (0x00500100): ATOMIC_DW (is_amo=1, is_linmem=1, msz=3 -> 8B) at offset 0xFFFC (OOB by 4B!)
    b.uoc_refill(0x00500000ULL, 8, 10, 8, 15, 0, 3, /*is_linmem=*/true, /*is_amo=*/true, kLmBase + 0x2000ULL);
    b.uoc_refill(0x00500100ULL, 8, 10, 8, 15, 0, 3, /*is_linmem=*/true, /*is_amo=*/true, kLmBase + 0xFFFCULL);

    bool oob_a = false, oob_b = false, oob_a_shrunk = false;
    uint8_t lane_oob_a = 0, lane_oob_b = 0, lane_oob_shrunk = 0;
    bool hit_a = b.uoc_lookup(0x00500000ULL, &oob_a, &lane_oob_a);
    bool hit_b = b.uoc_lookup(0x00500100ULL, &oob_b, &lane_oob_b);

    // Dynamically shrink eBPF sandbox limit from 64 KiB -> 4 KiB (0x1000) WITHOUT flushing UOC!
    // Line A (off=0x2000) MUST immediately trap OOB (proves live dynamic re-check, 0 stale bounds_ok)!
    b.dut.uoc_linmem_limit_i = 0x0000000000001000ULL;
    bool hit_a_shrunk = b.uoc_lookup(0x00500000ULL, &oob_a_shrunk, &lane_oob_shrunk);
    b.dut.uoc_linmem_en_i       = 0;
    b.dut.uoc_linmem_guard_en_i = 0;

    rep.check(hit_a && !oob_a && lane_oob_a == 0 &&
              !hit_b && oob_b && (lane_oob_b & 1U) != 0 &&
              !hit_a_shrunk && oob_a_shrunk && (lane_oob_shrunk & 1U) != 0,
              "Live UOC I08 guard passes in-bounds BPF_ATOMIC, traps OOB BPF_ATOMIC, & immediately traps post-shrink");

    // 5C. CSR_CHIM_SP_BOUND stack overflow guard trap (verified via tight sp_lo bound on spill)
    rep.check(b.load_pack(PACK_V32_ID_WASM2_V32), "Loaded wasm2_v32 for CSR_CHIM_SP_BOUND stack-overflow check");
    b.dut.csr_chim_mode_i    = pack_mode_csr(3, 0, true, false, true, false,
                                             true, true, false, V32_MODE_VAR_LUT, false, true, 2, 8);
    b.dut.csr_sp_lo_bound_i  = 0x0000000000080000ULL;
    b.dut.csr_sp_hi_bound_i  = 0x0000000000080200ULL;
    b.dut.guest_sp_val_i     = 0x0000000000080000ULL; // right at lower bound -> 1 spill traps OVF!
    b.dut.guest_sp_sync_we_i = 1;
    b.tick();
    b.dut.guest_sp_sync_we_i = 0;
    b.flush_fe();
    // Push 10 i32.const items (> K=4 Nano / K=8 Omni) to force hardware stack spill at sp_lo!
    std::vector<uint8_t> sp_ovf_stream;
    for (int i = 0; i < 10; ++i) {
      sp_ovf_stream.push_back(0x41);
      sp_ovf_stream.push_back(static_cast<uint8_t>(i + 1));
    }
    bool sp_ovf = false;
    if (!kIsNano) b.preload_omni_bndry(0x00580000ULL, sp_ovf_stream);
    auto sp_out = b.stream_linear(0x00580000ULL, sp_ovf_stream, 0, nullptr, true);
    (void)sp_out;
    if (b.dut.sp_trap_valid_o && b.dut.sp_trap_cause_o == V32_FAULT_STACK_OVF) sp_ovf = true;
    // Also probe directly via ustate + spill trap check (in case sp_trap_valid_o pulsed during stream)
    if (!sp_ovf) {
      // Check if sp_trap_valid_o pulses when pushing with tos_depth == K
      b.dut.csr_ustate_we_i    = 1;
      b.dut.csr_ustate_wdata_i = (static_cast<uint64_t>(kIsNano ? 4U : 8U) << 3); // tos_depth = K
      b.tick();
      b.dut.csr_ustate_we_i = 0;
      b.dut.irq_pend_i = 1;
      // Trigger spill via bailout/push
      if (kIsNano) {
        b.dut.xip_fill_valid_i = 1;
        b.dut.xip_fill_pc_i    = 0x00580040ULL;
        b.dut.xip_fill_data_i  = 0x0141014101410141ULL;
      } else {
        std::array<uint8_t, 64> line{};
        for (int i = 0; i < 32; ++i) { line[i*2] = 0x41; line[i*2+1] = 0x01; }
        for (int w = 0; w < 16; ++w) {
          uint32_t wd = 0; std::memcpy(&wd, line.data() + w * 4, 4);
          b.dut.tb_line_data_i[w] = wd;
        }
        b.dut.tb_line_idx_i = static_cast<uint32_t>((0x00580000ULL >> 6) & 0x3FFU);
        b.dut.tb_line_pc_i  = 0x00580000ULL;
        b.dut.tb_pc_off_i   = 0;
        b.dut.tb_req_valid_i = 1;
      }
      for (int c = 0; c < 12; ++c) {
        b.tick();
        b.dut.xip_fill_valid_i = 0;
        if (b.dut.sp_trap_valid_o && b.dut.sp_trap_cause_o == V32_FAULT_STACK_OVF) {
          sp_ovf = true;
          break;
        }
      }
      b.dut.tb_req_valid_i = 0;
      b.dut.irq_pend_i     = 0;
    }
    rep.check(sp_ovf,
              "CSR_CHIM_SP_BOUND traps stack-bound violation with V32_FAULT_STACK_OVF (24)");

    // Reload ebpf_v32 and restore valid stack bounds before Safepoint test
    rep.check(b.load_pack(PACK_V32_ID_EBPF_V32), "Reloaded ebpf_v32 for Hard-RT Safepoint check");
    b.enter_ebpf_mode(/*sp_bound_en=*/true, /*safepoint_en=*/true,
                      0x0000000000080000ULL, 0x00000000000A0000ULL, 0x0000000000090000ULL);

    // 5D. Tight backward-branch eBPF infinite loop Watchdog + IRQ storm Safepoint preemption (<= 8 cyc!)
    auto inf_loop = make_ebpf_infinite_loop_stream(); // ADD64_K R1,1; JGT_K R1,0,-2
    if (!kIsNano) b.preload_omni_bndry(0x00600000ULL, inf_loop);

    // Arm tight watchdog quota (reload=2) + assert IRQ storm!
    b.dut.wdt_quota_en_i   = 1;
    b.dut.wdt_reload_we_i  = 1;
    b.dut.wdt_reload_val_i = 2;
    b.tick();
    b.dut.wdt_reload_we_i  = 0;
    b.dut.irq_pend_i       = 1;

    int sp_fire_cyc = 0;
    bool sp_fired   = false;
    if (kIsNano) {
      size_t pos = 0;
      for (int cyc = 1; cyc <= 12; ++cyc) {
        if (pos < inf_loop.size() && b.dut.xip_fill_ready_o) {
          uint64_t chunk = 0;
          for (int k = 0; k < 8; ++k) {
            chunk |= static_cast<uint64_t>(inf_loop[pos + k]) << (8 * k);
          }
          b.dut.xip_fill_valid_i = 1;
          b.dut.xip_fill_pc_i    = 0x00600000ULL + pos;
          b.dut.xip_fill_data_i  = chunk;
          pos += 8;
        } else {
          b.dut.xip_fill_valid_i = 0;
        }
        b.tick();
        b.dut.xip_fill_valid_i = 0;
        if (b.dut.safepoint_fire_o && !sp_fired) {
          sp_fired    = true;
          sp_fire_cyc = cyc;
          break;
        }
      }
    } else {
      std::array<uint8_t, 64> line{};
      line.fill(0);
      std::memcpy(line.data(), inf_loop.data(), inf_loop.size());
      for (int w = 0; w < 16; ++w) {
        uint32_t word = 0;
        std::memcpy(&word, line.data() + w * 4, 4);
        b.dut.tb_line_data_i[w] = word;
      }
      b.dut.tb_line_idx_i = static_cast<uint32_t>((0x00600000ULL >> 6) & 0x3FFU);
      b.dut.tb_line_pc_i  = 0x00600000ULL;
      b.dut.tb_pc_off_i   = 0;
      // Keep tb_req_valid_i high across synchronous bndry_predec read until line_done or safepoint!
      b.dut.tb_req_valid_i = 1;
      for (int cyc = 1; cyc <= 12; ++cyc) {
        b.tick();
        if (b.dut.tb_line_done_o) b.dut.tb_req_valid_i = 0;
        if (b.dut.safepoint_fire_o && !sp_fired) {
          sp_fired    = true;
          sp_fire_cyc = cyc;
          break;
        }
      }
      b.dut.tb_req_valid_i = 0;
    }
    b.dut.irq_pend_i     = 0;
    b.dut.wdt_quota_en_i = 0;
    rep.check(sp_fired && sp_fire_cyc <= 8,
              "Backward-branch eBPF infinite loop preempted by Watchdog+IRQ Safepoint in <= 8 cycles");
    rep.add_metric_u64("ebpf_safepoint_preempt_cycles", static_cast<uint64_t>(sp_fire_cyc));
  }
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
