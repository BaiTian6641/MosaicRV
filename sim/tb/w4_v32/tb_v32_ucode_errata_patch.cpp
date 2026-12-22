// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/w4_v32/tb_v32_ucode_errata_patch.cpp
// HIGHEST-PRIORITY Verilator Suite: Programmable Microcode & Post-Silicon
// Behavior-Correction / Errata Patching System (`Chimera v3.2`).
//
// Verifies LIVE on `mosaic_chimera_v32_fe_top` (containing real
// `mosaic_chimera_ucode_patch_ctrl_v32` + `mosaic_slot0_hook_cam_v32` +
// `mosaic_chimera_d1_d2_pipe_v32` + `mosaic_chimera_d3_fuser` +
// `mosaic_chimera_elastic_q_v32`) AND real `mosaic_chimera_uop_cache`
// (`UOC_WAY4_HI_XOR_EN=1`, `patch_epoch` coherence) using the compiled
// signed `"CP32"` bundle `rv64_errata_patch_v32` from `packs_v32_bundle.h`:
//
//   Test 1 (Inline Post-Silicon Errata Fix):
//     - Native RV64 `DIVW` (`0x0200403B` pattern) intercepted by Hook 0
//     - Sequences 4 replacement uops from signed `TPL_SRAM` with 0 trap cycles
//     - Verifies `minstret += 1` (NOT +4), `suppress_d3_fusion == 1`, and
//       closed-loop architectural execution produces exact `DIVW` result
//     - Verifies Hook 2 (`CSRRW satp`, S/M-only + PC guard): fires inside
//       `[0x80000000..0x8FFFFFFF]` in S/M-mode, bypassed in U-mode or OOB PC!
//   Test 2 (Post-Tapeout ISA Extension via Millicode):
//     - Unimplemented custom-3 RV64 encoding (`op=0x7B, funct3=7`) matched by
//       Hook 1 -> `ACT_MILLI_TRAP` to signed Millicode ROM `0x10400`
//     - Strict caller privilege preserved (`s0_milli_priv_o == s0_priv_i`)
//     - Runs Millicode handler software emulation & resumes cleanly via
//       `CHIMERA.RESUME`!
//   Test 3 (Zero-Regression on Unpatched Native RV64):
//     - Non-matching native RVA23 instructions pass through Slot 0 with
//       `hook_hit == 0`, `suppress_d3 == 0`, `milli_trap == 0`, 0 extra latency!
//   Test 4 (Post-Silicon Security, Coherence, & Mid-Sequence `upc==2` IRQ):
//     - U-mode and S-mode config/XCMD writes rejected (`cfg_reject/xcmd_reject`)
//     - Same-cycle `cfg_valid && xcmd_valid` TOCTOU rejected (`FAULT_INTEGRITY_TOCTOU`)
//     - Sticky `patch_lock_q` blocks post-lock writes/ACTIVATE/INVALIDATE/STAGE
//     - 1-bit corrupted CRC-32C bundle rejected (`pack_ready == 0`, `crc_ok == 0`,
//       staged unvalidated hooks NEVER fire live!)
//     - Uninitialized `written == 0` hook/TPL entries fail closed
//     - `patch_epoch` monotonically bumps & `uoc_inv_pulse_o` immediately
//       invalidates stale UOC lines upon patch activation!
//     - Mid-sequence `upc[3:0]` IRQ/page-fault injection at `upc == 2` cleanly
//       suspends with `seq_preempt_ack`, preserves `rd` untouched, and resumes
//       at `upc == 2` upon `trap_ret` without double-executing `upc 0..1` or
//       skipping `upc 2..3`, producing exact architectural result & `minstret+=1`!
//
// Runs identically in H0 and H1 (`--timing` + ICS55 hard SRAM macros) with
// deterministic `FE_TRACE_HASH` proving bit-exact H0 == H1 parity.
// ============================================================================

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include "Vtb_v32_fe_unified_top.h"
#include "verilated.h"

#include "packs_v32_bundle.h"
#include "v32_mini_exec.hpp"
#include "v32_pkg_mirror.hpp"
#include "v32_signoff_report.hpp"
#include "v32_test_vectors.hpp"

#ifndef V32_BUILD_MODE_STR
#define V32_BUILD_MODE_STR "H0"
#endif

namespace {

using namespace v32_tb;

struct EmittedUop112 {
  uint8_t  cls        = 0;
  uint8_t  op         = 0;
  uint8_t  rd         = 0;
  uint8_t  rs1        = 0;
  uint8_t  rs2        = 0;
  bool     use_imm    = false;
  uint8_t  dom        = 0;
  uint8_t  flag_tcfg  = 0;
  bool     is_fp64    = false;
  bool     is_dyn     = false;
  bool     wr_rd      = false;
  uint8_t  glen       = 0;
  uint8_t  msz_subop  = 0;
  uint8_t  prov       = 0;
  int32_t  imm32      = 0;
  uint8_t  upc4       = 0;
  bool     from_hook  = false;
  bool     suppress_d3 = false;
  uint64_t pc         = 0;
  uint16_t meta       = 0;
  bool     meta_from_hook()   const { return ((meta >> 15) & 1U) != 0; }
  bool     meta_suppress_d3() const { return ((meta >> 14) & 1U) != 0; }
  bool     meta_trap()        const { return ((meta >> 13) & 1U) != 0; }
  bool     meta_mfirst()      const { return ((meta >> 12) & 1U) != 0; }
  bool     meta_mlast()       const { return ((meta >> 11) & 1U) != 0; }
  bool     meta_base_wb()     const { return ((meta >> 10) & 1U) != 0; }
  bool     meta_is_bail()     const { return ((meta >> 9)  & 1U) != 0; }
  uint8_t  meta_code_or_upc() const { return static_cast<uint8_t>(meta & 0xFFU); }
};

void extract_uop112_lane(const uint32_t* wide, int lane, uint64_t& lo64, uint64_t& hi48) {
  int bit_base = lane * 112;
  lo64 = 0;
  hi48 = 0;
  for (int b = 0; b < 64; ++b) {
    int idx = bit_base + b;
    uint64_t bit = (wide[idx >> 5] >> (idx & 31)) & 1U;
    lo64 |= (bit << b);
  }
  for (int b = 0; b < 48; ++b) {
    int idx = bit_base + 64 + b;
    uint64_t bit = (wide[idx >> 5] >> (idx & 31)) & 1U;
    hi48 |= (bit << b);
  }
}

EmittedUop112 unpack_uop112(const uint32_t* wide, int lane, uint64_t pc, uint16_t meta) {
  uint64_t lo = 0, hi = 0;
  extract_uop112_lane(wide, lane, lo, hi);
  EmittedUop112 u{};
  u.cls         = static_cast<uint8_t>((lo >> 0) & 0x7U);
  u.op          = static_cast<uint8_t>((lo >> 3) & 0x3FU);
  u.rd          = static_cast<uint8_t>((lo >> 9) & 0x3FU);
  u.rs1         = static_cast<uint8_t>((lo >> 15) & 0x3FU);
  u.rs2         = static_cast<uint8_t>((lo >> 21) & 0x3FU);
  u.use_imm     = ((lo >> 33) & 1U) != 0;
  u.dom         = static_cast<uint8_t>((lo >> 34) & 0x3U);
  u.flag_tcfg   = static_cast<uint8_t>((lo >> 36) & 0x3U);
  u.is_fp64     = ((lo >> 38) & 1U) != 0;
  u.is_dyn      = ((lo >> 46) & 1U) != 0;
  u.wr_rd       = ((lo >> 47) & 1U) != 0;
  u.glen        = static_cast<uint8_t>((lo >> 54) & 0xFU);
  u.msz_subop   = static_cast<uint8_t>((lo >> 58) & 0xFU);
  u.prov        = static_cast<uint8_t>((lo >> 62) & 0x3U);
  u.imm32       = static_cast<int32_t>(hi & 0xFFFFFFFFULL);
  u.upc4        = static_cast<uint8_t>((hi >> 40) & 0xFU);
  u.from_hook   = ((hi >> 44) & 1U) != 0;
  u.suppress_d3 = ((hi >> 45) & 1U) != 0;
  u.pc          = pc;
  u.meta        = meta;
  return u;
}

uint64_t get_wide_u64(const uint32_t* w, int lane) {
  return static_cast<uint64_t>(w[lane * 2]) |
         (static_cast<uint64_t>(w[lane * 2 + 1]) << 32);
}

void set_wide_u64(uint32_t* w, int lane, uint64_t v) {
  w[lane * 2]     = static_cast<uint32_t>(v & 0xFFFFFFFFULL);
  w[lane * 2 + 1] = static_cast<uint32_t>((v >> 32) & 0xFFFFFFFFULL);
}

uint16_t get_meta16(uint64_t packed_meta, int lane) {
  return static_cast<uint16_t>((packed_meta >> (lane * 16)) & 0xFFFFU);
}

struct ErrataBench {
  VerilatedContext ctx;
  Vtb_v32_fe_unified_top dut;
  uint64_t inv_pulses_seen = 0;
  uint64_t trace_hash   = kFnv1aOffset64;
  uint64_t total_cycles = 0;
  uint64_t case_cycles  = 0;
  uint64_t case_hash    = kFnv1aOffset64;

  ErrataBench(int argc, char** argv) : dut(&ctx) {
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
    dut.asid_i                = 0;
    dut.vmid_i                = 0;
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
    dut.guest_sp_val_i        = 0;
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
    for (int l = 0; l < 4; ++l) {
      dut.s0_insn_i[l] = 0;
      set_wide_u64(dut.s0_pc_i.data(), l, 0);
    }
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
    for (int i = 0; i < 4; ++i) dut.bp_refill_data_i[i] = 0;
    dut.bp_smc_inv_valid_i    = 0;
    dut.bp_smc_inv_line_idx_i = 0;
    dut.bp_br_tgt_mark_v_i    = 0;
    dut.bp_br_tgt_mark_line_i = 0;
    dut.bp_br_tgt_mark_off_i  = 0;

    dut.tb_req_valid_i        = 0;
    dut.tb_line_idx_i         = 0;
    dut.tb_line_pc_i          = 0;
    for (int i = 0; i < 16; ++i) dut.tb_line_data_i[i] = 0;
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
    dut.out_accept_cnt_i      = 4;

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
    for (int i = 0; i < 8; ++i) dut.uoc_rf_uop_imm_i[i] = 0;
    dut.i08_probe_en_i        = 0;
    dut.i08_probe_eff_off_i   = 0;
    dut.i08_probe_static_off_i= 0;
    dut.i08_probe_sz_i        = 0;
    dut.i08_probe_limit_i     = 0;
  }

  void uoc_fill_real(uint64_t pc) {
    dut.uoc_rf_valid_i       = 1;
    dut.uoc_rf_pc_i          = pc;
    dut.uoc_rf_sp_entry_i    = 0;
    dut.uoc_rf_sp_exit_i     = 0;
    dut.uoc_rf_guest_bytes_i = 4;
    dut.uoc_rf_guest_ops_i   = 1;
    dut.uoc_rf_uop_valid_i   = 1;
    dut.uoc_rf_uop_rd_i      = 10;
    dut.uoc_rf_uop_rs1_i     = 11;
    dut.uoc_rf_uop_rs2_i     = 12;
    dut.uoc_rf_uop_op_i      = 0;
    tick();
    dut.uoc_rf_valid_i = 0;
  }

  bool uoc_lookup_real(uint64_t pc) {
    dut.uoc_lk_valid_i = 1;
    dut.uoc_lk_pc_i    = pc;
    dut.uoc_lk_sp_i    = 0;
    tick();
    dut.uoc_lk_valid_i = 0;
    return (dut.uoc_lk_hit_o != 0);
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

    if (dut.uoc_inv_pulse_o) ++inv_pulses_seen;

    uint64_t hdr =
        (static_cast<uint64_t>(dut.out_valid_o & 0xFU) << 0) |
        (static_cast<uint64_t>(dut.pack_state_o & 0x7U) << 4) |
        (static_cast<uint64_t>(dut.pack_ready_o & 1U) << 7) |
        (static_cast<uint64_t>(dut.patch_locked_o & 1U) << 8) |
        (static_cast<uint64_t>(dut.crc_ok_o & 1U) << 9) |
        (static_cast<uint64_t>(dut.patch_epoch_o & 0xFFU) << 10) |
        (static_cast<uint64_t>(dut.uoc_inv_pulse_o & 1U) << 18) |
        (static_cast<uint64_t>(dut.s0_hook_hit_o & 0xFU) << 19) |
        (static_cast<uint64_t>(dut.s0_suppress_d3_o & 0xFU) << 23) |
        (static_cast<uint64_t>(dut.s0_milli_trap_o & 1U) << 27) |
        (static_cast<uint64_t>(dut.hook_seq_active_o & 1U) << 28) |
        (static_cast<uint64_t>(dut.hook_seq_upc_o & 0xFU) << 29) |
        (static_cast<uint64_t>(dut.hook_seq_preempt_ack_o & 1U) << 33) |
        (static_cast<uint64_t>(dut.hook_seq_base_wb_en_o & 1U) << 34) |
        (static_cast<uint64_t>(dut.cfg_reject_o & 1U) << 35) |
        (static_cast<uint64_t>(dut.xcmd_ok_o & 1U) << 36) |
        (static_cast<uint64_t>(dut.xcmd_reject_o & 1U) << 37) |
        (static_cast<uint64_t>(dut.xcmd_fault_code_o & 0xFFU) << 38);
    trace_hash = fnv1a_mix64(trace_hash, hdr);
    case_hash  = fnv1a_mix64(case_hash, hdr);
    for (int k = 0; k < 4; ++k) {
      if ((dut.out_valid_o >> k) & 1U) {
        uint64_t lo = 0, hi = 0;
        extract_uop112_lane(dut.out_uop_o.data(), k, lo, hi);
        uint64_t pc = get_wide_u64(dut.out_pc_o.data(), k);
        uint16_t mt = get_meta16(dut.out_meta_o, k);
        trace_hash = fnv1a_mix64(trace_hash, pc ^ (static_cast<uint64_t>(mt) << 48));
        trace_hash = fnv1a_mix64(trace_hash, lo);
        trace_hash = fnv1a_mix64(trace_hash, hi);
        case_hash  = fnv1a_mix64(case_hash, pc ^ (static_cast<uint64_t>(mt) << 48));
        case_hash  = fnv1a_mix64(case_hash, lo);
        case_hash  = fnv1a_mix64(case_hash, hi);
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

  void send_xcmd(uint8_t op, uint64_t arg = 0, uint8_t priv = V32_PRIV_M) {
    dut.priv_cur_i   = priv;
    dut.xcmd_valid_i = 1;
    dut.xcmd_op_i    = op;
    dut.xcmd_arg_i   = arg;
    tick();
    dut.xcmd_valid_i = 0;
    dut.xcmd_op_i    = 0;
    dut.xcmd_arg_i   = 0;
  }

  void send_cfg(uint8_t op, uint16_t idx, uint64_t data, uint8_t priv = V32_PRIV_M) {
    dut.priv_cur_i  = priv;
    dut.cfg_valid_i = 1;
    dut.cfg_op_i    = op;
    dut.cfg_idx_i   = idx;
    dut.cfg_data_i  = data;
    tick();
    dut.cfg_valid_i = 0;
  }

  // Load a real compiled "CP32" blob (with optional byte corruption for negative test)
  bool load_cp32_blob(const uint8_t* blob, size_t len, bool do_activate,
                      bool sticky_lock = false, int corrupt_cfg_idx = -1,
                      bool corrupt_hdr_crc = false) {
    if (len < PACK_V32_HDR_BYTES_U32 + PACK_V32_SEC_DIR_BYTES_U32) return false;
    send_xcmd(V32_XCMD_STAGE, 0, V32_PRIV_M);
    if (!dut.xcmd_ok_o) return false;

    // Stream 8 header 64-bit words
    for (uint16_t w = 0; w < 8; ++w) {
      uint64_t qw = 0;
      std::memcpy(&qw, blob + (w * 8U), 8U);
      if (corrupt_hdr_crc && w == 7) {
        qw ^= (1ULL << 32); // 1-bit flip in expected CRC-32C
      }
      send_cfg(V32_CFG_HDR_WORD, w, qw, V32_PRIV_M);
      if (dut.cfg_reject_o) return false;
    }

    size_t cfg_cnt = 0;
    const pack_v32_cfg_write_t* recs = PackV32GetCfgWrites(blob, &cfg_cnt);
    for (size_t i = 0; i < cfg_cnt; ++i) {
      uint64_t d = recs[i].data;
      if (static_cast<int>(i) == corrupt_cfg_idx) {
        d ^= 1ULL; // 1-bit payload tamper
      }
      send_cfg(recs[i].op, recs[i].idx, d, V32_PRIV_M);
      if (dut.cfg_reject_o) return false;
    }

    send_xcmd(V32_XCMD_VALIDATE, 0, V32_PRIV_M);
    bool val_ok = (dut.xcmd_ok_o != 0);
    if (!do_activate || !val_ok) return val_ok;

    send_xcmd(V32_XCMD_ACTIVATE, sticky_lock ? 1ULL : 0ULL, V32_PRIV_M);
    return (dut.xcmd_ok_o != 0);
  }

  // Drain any queued uops from Elastic Queue
  void collect_emitted(std::vector<EmittedUop112>& out) {
    for (int k = 0; k < 4; ++k) {
      if ((dut.out_valid_o >> k) & 1U) {
        out.push_back(unpack_uop112(dut.out_uop_o.data(), k,
                                    get_wide_u64(dut.out_pc_o.data(), k),
                                    get_meta16(dut.out_meta_o, k)));
      }
    }
  }
};

// Execute an emitted Hook 0 DIVW uop on MiniExecState (extending MiniExec with DIV)
void exec_hook_uop(MiniExecState& cpu, const EmittedUop112& u) {
  ++cpu.uops_executed;
  uint64_t a = cpu.rd_reg(u.rs1);
  uint64_t b = u.use_imm ? static_cast<uint64_t>(static_cast<int64_t>(u.imm32))
                         : cpu.rd_reg(u.rs2);
  uint64_t res = 0;
  if (u.cls == 0) { // ALU
    if (u.op == 10) { // ADDW
      int32_t s = static_cast<int32_t>(static_cast<uint32_t>(a) + static_cast<uint32_t>(b));
      res = static_cast<uint64_t>(static_cast<int64_t>(s));
    } else if (u.op == 0) {
      res = a + b;
    } else if (u.op == 1) {
      res = a - b;
    }
    if (u.wr_rd) cpu.wr_reg(u.rd, res);
  } else if (u.cls == 2) { // MULDIV
    // op==4 is DIV (signed 64-bit) in pack_v32_compiler.py
    int64_t sa = static_cast<int64_t>(a);
    int64_t sb = static_cast<int64_t>(b);
    if (sb == 0) res = ~0ULL;
    else         res = static_cast<uint64_t>(sa / sb);
    if (u.wr_rd) cpu.wr_reg(u.rd, res);
  }
  if (u.meta_mlast()) {
    ++cpu.minstret;
  }
}

} // namespace

int main(int argc, char** argv) {
  std::string json_out;
  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--json-out") == 0 && i + 1 < argc) {
      json_out = argv[++i];
    }
  }

  ErrataBench b(argc, argv);
  SuiteReporter rep("tb_v32_ucode_errata_patch", V32_BUILD_MODE_STR);

  const auto& errata_pkg = kPackV32Bundle[PACK_V32_ID_RV64_ERRATA_PATCH_V32];

  // ==========================================================================
  // TEST 1: Inline Post-Silicon Errata Fix (`DIVW` + `CSRRW satp` PC/Priv Guard)
  // ==========================================================================
  rep.begin_case("Test1_Inline_PostSilicon_Errata_Fix");
  b.reset_dut();
  b.reset_case_counters();

  rep.check(PackV32VerifyBlob(errata_pkg.data, errata_pkg.size_bytes) == 1,
            "CP32 rv64_errata_patch_v32 blob passes host Castagnoli CRC-32C check");

  // Fill stale line in REAL RTL mosaic_chimera_uop_cache BEFORE activation!
  const uint64_t divw_pc = 0x0000000080001000ULL;
  // Native RV64 DIVW x10, x11, x12: funct7=0x01, rs2=12, rs1=11, f3=4, rd=10, op=0x3B
  const uint32_t insn_divw = rv_enc_r(0x3B, 10, 4, 11, 12, 0x01);
  uint8_t epoch_before = b.dut.patch_epoch_o;
  b.uoc_fill_real(divw_pc);
  rep.check(b.uoc_lookup_real(divw_pc),
            "Pre-patch line resident in real RTL L1-UOC before patch activation");

  bool loaded = b.load_cp32_blob(errata_pkg.data, errata_pkg.size_bytes,
                                 /*do_activate=*/true, /*sticky_lock=*/false);
  rep.check(loaded, "rv64_errata_patch_v32 loaded, hardware CRC-32C validated, and activated");
  rep.check(b.dut.pack_ready_o == 1 && b.dut.crc_ok_o == 1,
            "pack_ready_o == 1 && crc_ok_o == 1 after activation");
  uint8_t epoch_after = b.dut.patch_epoch_o;
  rep.check(epoch_after == static_cast<uint8_t>(epoch_before + 1U),
            "patch_epoch monotonically incremented on activation");
  rep.check(!b.uoc_lookup_real(divw_pc) && b.inv_pulses_seen >= 1,
            "Real RTL L1-UOC stale pre-patch line invalidated immediately by patch_epoch/uoc_inv_pulse");

  // Issue native RV64 DIVW x10, x11, x12 alongside a macro-fusion-eligible ADDI
  // Verify Hook 0 intercepts it with 0 trap cycles, suppresses D3 fusion,
  // sequences exact 4 replacement uops, increments minstret by +1 (not +4),
  // and yields exact signed 32-bit quotient (-1000 / 7 = -142 -> sign-ext 64b)!
  b.dut.s0_valid_i = 0b0011;
  b.dut.s0_priv_i  = V32_PRIV_U;
  b.dut.s0_insn_i[0] = insn_divw;
  set_wide_u64(b.dut.s0_pc_i.data(), 0, divw_pc);
  b.dut.s0_insn_i[1] = rv_addi(10, 10, 1); // Adjacent fusion-eligible op
  set_wide_u64(b.dut.s0_pc_i.data(), 1, divw_pc + 4);
  b.dut.eval();

  rep.check((b.dut.s0_hook_hit_o & 1U) == 1U, "Hook 0 hits native RV64 DIVW in Slot 0 (0-cycle combo)");
  rep.check((b.dut.s0_hook_action_o & 0x3U) == V32_HOOK_ACT_INLINE_UCODE,
            "Hook 0 dispatches ACT_INLINE_UCODE (0 trap cycles)");
  rep.check((b.dut.s0_suppress_d3_o & 1U) == 1U,
            "Hook 0 asserts s0_suppress_d3_o == 1 across hooked boundary");
  rep.check((b.dut.s0_exec_priv_o & 0x3U) == V32_PRIV_U,
            "Hook 0 preserves caller U-mode privilege (no escalation)");
  rep.check(b.dut.s0_milli_trap_o == 0, "Inline errata fix takes 0 Millicode/OS traps");

  // Step clock to start sequence, then clear s0_valid_i and collect all replacement uops
  b.tick();
  b.dut.s0_valid_i = 0;

  std::vector<EmittedUop112> divw_uops;
  for (int cyc = 0; cyc < 16; ++cyc) {
    b.collect_emitted(divw_uops);
    b.tick();
    if (!b.dut.hook_seq_active_o && b.dut.out_valid_o == 0 && !divw_uops.empty()) break;
  }

  rep.check_eq(divw_uops.size(), 4U, "Hook 0 emitted exactly 4 replacement uops from TPL_SRAM");
  MiniExecState cpu;
  cpu.reset();
  // Dirty upper 32 bits in x11/x12 to prove 32-bit sign-extension workaround actually works!
  // Low 32b of x11 = -1000 (0xFFFFFC18), low 32b of x12 = 7
  cpu.wr_reg(11, 0x12345678FFFFFC18ULL);
  cpu.wr_reg(12, 0xCAFEBABE00000007ULL);
  cpu.wr_reg(10, 0xDEADBEEFDEADBEEFULL);

  bool all_d3_suppressed = !divw_uops.empty();
  bool all_from_hook     = !divw_uops.empty();
  bool zero_traps        = true;
  int  mfirst_cnt        = 0;
  int  mlast_cnt         = 0;
  for (size_t i = 0; i < divw_uops.size(); ++i) {
    const auto& u = divw_uops[i];
    if (!u.meta_suppress_d3() || !u.suppress_d3) all_d3_suppressed = false;
    if (!u.meta_from_hook() || !u.from_hook)     all_from_hook = false;
    if (u.meta_trap())                           zero_traps = false;
    if (u.meta_mfirst())                         ++mfirst_cnt;
    if (u.meta_mlast())                          ++mlast_cnt;
    exec_hook_uop(cpu, u);
  }
  const uint64_t exp_divw = static_cast<uint64_t>(static_cast<int64_t>(-1000 / 7)); // -142
  rep.check(all_from_hook && all_d3_suppressed && zero_traps,
            "All 4 Hook 0 uops carry from_hook=1, suppress_d3=1, trap=0");
  rep.check(mfirst_cnt == 1 && mlast_cnt == 1,
            "Hook 0 marks exact 1 mfirst (upc=0) and 1 mlast (upc=3)");
  rep.check_eq(cpu.minstret, 1ULL, "Hook 0 retires with exact minstret += 1 (NOT +4!)");
  rep.check_eq(cpu.rd_reg(10), exp_divw,
               "Closed-loop architectural DIVW result == -142 (0xFFFFFFFFFFFFFF72)");

  // Hook 2: Privileged CSRRW satp (0x18001073) with S/M-only priv_mask=0xA & PC guard [0x80000000..0x8FFFFFFF]
  const uint32_t insn_csrrw_satp = rv_enc_i(0x73, 5, 1, 6, 0x180);
  b.dut.s0_valid_i   = 1;
  b.dut.s0_insn_i[0] = insn_csrrw_satp;
  set_wide_u64(b.dut.s0_pc_i.data(), 0, 0x80002000ULL);
  b.dut.s0_priv_i    = V32_PRIV_U;
  b.dut.eval();
  rep.check((b.dut.s0_hook_hit_o & 1U) == 0U, "Hook 2 (S/M-only CSRRW satp) does NOT fire in U-mode");

  set_wide_u64(b.dut.s0_pc_i.data(), 0, 0x7FFFFFFCULL); // Just outside pc_lo!
  b.dut.s0_priv_i = V32_PRIV_S;
  b.dut.eval();
  rep.check((b.dut.s0_hook_hit_o & 1U) == 0U, "Hook 2 PC guard blocks match below pc_lo (0x7FFFFFFC)");

  set_wide_u64(b.dut.s0_pc_i.data(), 0, 0x80002000ULL); // Inside PC guard, S-mode!
  b.dut.s0_priv_i = V32_PRIV_S;
  b.dut.eval();
  rep.check((b.dut.s0_hook_hit_o & 1U) == 1U && (b.dut.s0_exec_priv_o & 3U) == V32_PRIV_S,
            "Hook 2 fires in S-mode inside [0x80000000..0x8FFFFFFF] preserving S-mode priv");
  b.dut.s0_valid_i = 0;
  b.dut.eval();

  rep.add_metric_u64("divw_uops_emitted", divw_uops.size());
  rep.add_metric_u64("divw_minstret_delta", cpu.minstret);
  rep.add_metric_hex64("divw_arch_result", cpu.rd_reg(10));
  rep.finish_case(b.case_cycles, b.case_hash);

  // ==========================================================================
  // TEST 2: Post-Tapeout ISA Extension via Millicode (`ACT_MILLI_TRAP` + `CHIMERA.RESUME`)
  // ==========================================================================
  rep.begin_case("Test2_PostTapeout_ISA_Extension_Millicode");
  b.reset_case_counters();

  // Custom-3 encoding matched by Hook 1: op=0x7B, funct3=7 -> e.g., custom POPCNT-XOR
  const uint32_t insn_custom3 = rv_enc_r(0x7B, 14, 7, 15, 16, 0x05);
  const uint64_t ext_pc = 0x0000000080003000ULL;
  b.dut.s0_valid_i   = 1;
  b.dut.s0_insn_i[0] = insn_custom3;
  set_wide_u64(b.dut.s0_pc_i.data(), 0, ext_pc);
  b.dut.s0_priv_i    = V32_PRIV_U;
  b.dut.eval();

  rep.check((b.dut.s0_hook_hit_o & 1U) == 1U, "Hook 1 intercepts unimplemented custom-3 RV64 encoding");
  rep.check((b.dut.s0_hook_action_o & 0x3U) == V32_HOOK_ACT_MILLI_TRAP,
            "Hook 1 dispatches ACT_MILLI_TRAP");
  rep.check(b.dut.s0_milli_trap_o == 1U, "s0_milli_trap_o asserted for Millicode trampoline");
  rep.check_eq(b.dut.s0_milli_pc_o, 0x0000000000010400ULL,
               "s0_milli_pc_o == 0x10400 (signed Millicode ROM handler)");
  rep.check_eq(b.dut.s0_milli_priv_o, V32_PRIV_U,
               "ACT_MILLI_TRAP strictly preserves caller U-mode privilege (zero escalation)");
  b.tick();
  b.dut.s0_valid_i = 0;

  // Simulate Millicode handler executing software emulation and returning via CHIMERA.RESUME
  // Configure csr_chim_mode_i with pack_id=0 (native Millicode), saved_pack_id=1 (or active guest),
  // valid sp bounds, and invoke V32_DYN_CHIMERA_RESUME on dyn_engine!
  b.dut.csr_chim_mode_i   = (1ULL << 8) | (1ULL << 18) | (1ULL << 20); // saved_pack_id=1, dyn_bail=1, sp_bound_en=1
  b.dut.csr_sp_lo_bound_i = 0x0000000080040000ULL;
  b.dut.csr_sp_hi_bound_i = 0x0000000080080000ULL;
  b.dut.dyn_req_valid_i   = 1;
  b.dut.dyn_req_op_i      = V32_DYN_CHIMERA_RESUME;
  b.dut.dyn_req_rs1_i     = ext_pc + 4;           // a0 = next_pc
  b.dut.dyn_req_rs2_i     = 0x0000000080060000ULL; // a1 = valid new_guest_sp
  b.tick();
  b.dut.dyn_req_valid_i   = 0;

  rep.check(b.dut.dyn_resume_fire_o == 1U && b.dut.dyn_trap_valid_o == 0U,
            "CHIMERA.RESUME fires cleanly with valid next_pc & SP bounds");
  rep.check_eq(b.dut.dyn_resume_next_pc_o, ext_pc + 4,
               "CHIMERA.RESUME returns to exact next PC (ext_pc + 4)");
  rep.check_eq(b.dut.dyn_resume_new_sp_o, 0x0000000080060000ULL,
               "CHIMERA.RESUME restores exact guest_sp");
  rep.check_eq(b.dut.dyn_resume_pack_id_o, 1U, "CHIMERA.RESUME restores saved_pack_id");

  // Negative check: CHIMERA.RESUME with OOB SP must trap fail-closed!
  b.dut.dyn_req_valid_i = 1;
  b.dut.dyn_req_op_i    = V32_DYN_CHIMERA_RESUME;
  b.dut.dyn_req_rs1_i   = ext_pc + 4;
  b.dut.dyn_req_rs2_i   = 0x0000000080020000ULL; // Below sp_lo_bound!
  b.tick();
  b.dut.dyn_req_valid_i = 0;
  rep.check(b.dut.dyn_resume_fire_o == 0U && b.dut.dyn_trap_valid_o == 1U &&
            b.dut.dyn_trap_cause_o == V32_FAULT_STACK_OVF,
            "CHIMERA.RESUME rejects OOB SP with EXC_CHIM_STACK_OVF");
  b.dut.csr_chim_mode_i = 0;

  rep.add_metric_hex64("milli_target_pc", 0x10400ULL);
  rep.finish_case(b.case_cycles, b.case_hash);

  // ==========================================================================
  // TEST 3: Zero-Regression on Unpatched Native RV64 (0 Extra Latency!)
  // ==========================================================================
  rep.begin_case("Test3_Zero_Regression_Unpatched_Native_RV64");
  b.reset_case_counters();

  const std::array<uint32_t, 8> native_stream = {
      rv_add(10, 11, 12),
      rv_sub(13, 14, 15),
      rv_xor(16, 17, 18),
      rv_mul(19, 20, 21),
      rv_addi(5, 6, 123),
      rv_lui(7, 0x12345000U),
      rv_ld(8, 2, 16),
      rv_sd(2, 9, 24),
  };
  bool zero_false_hits = true;
  bool zero_d3_blocks  = true;
  bool zero_milli      = true;
  for (size_t base = 0; base < native_stream.size(); base += 4) {
    b.dut.s0_valid_i = 0xFU;
    b.dut.s0_priv_i  = V32_PRIV_U;
    for (int l = 0; l < 4; ++l) {
      b.dut.s0_insn_i[l] = native_stream[base + static_cast<size_t>(l)];
      set_wide_u64(b.dut.s0_pc_i.data(), l, 0x80004000ULL + (base + static_cast<size_t>(l)) * 4ULL);
    }
    b.dut.eval();
    if (b.dut.s0_hook_hit_o != 0)    zero_false_hits = false;
    if (b.dut.s0_suppress_d3_o != 0) zero_d3_blocks  = false;
    if (b.dut.s0_milli_trap_o != 0)  zero_milli      = false;
    b.tick();
  }
  b.dut.s0_valid_i = 0;
  rep.check(zero_false_hits && zero_d3_blocks && zero_milli && !b.dut.hook_seq_active_o,
            "All 8 native RVA23 instructions pass Slot 0 with 0 hook hits, 0 D3 suppression, 0 extra latency");
  rep.add_metric_u64("native_insns_checked", native_stream.size());
  rep.finish_case(b.case_cycles, b.case_hash);

  // ==========================================================================
  // TEST 4: Post-Silicon Security, Coherence, & Mid-Sequence upc==2 IRQ Resume
  // ==========================================================================
  rep.begin_case("Test4_Security_Coherence_And_MidSeq_UPC2_IRQ");
  b.reset_case_counters();

  // 4A. Mid-sequence upc == 2 IRQ preemption & exact resume on active Hook 0 (DIVW)
  // Compute DIVW x15, x16, x17: 999 / 11 = 90
  const uint32_t insn_divw_irq = rv_enc_r(0x3B, 15, 4, 16, 17, 0x01);
  const uint64_t divw_irq_pc   = 0x0000000080005000ULL;
  MiniExecState cpu_irq;
  cpu_irq.reset();
  cpu_irq.wr_reg(16, 0xAAAA0000000003E7ULL); // low32 = 999
  cpu_irq.wr_reg(17, 0x555500000000000BULL); // low32 = 11
  cpu_irq.wr_reg(15, 0x1111222233334444ULL); // sentinel untouched until upc==3!

  b.dut.s0_valid_i   = 1;
  b.dut.s0_insn_i[0] = insn_divw_irq;
  set_wide_u64(b.dut.s0_pc_i.data(), 0, divw_irq_pc);
  b.dut.s0_priv_i    = V32_PRIV_U;
  b.tick(); // launches hook sequence (seq_active=1, seq_upc=0)
  b.dut.s0_valid_i   = 0;

  std::vector<EmittedUop112> pre_irq_uops;
  std::vector<EmittedUop112> post_irq_uops;
  bool preempt_acked_at_upc2 = false;
  uint8_t saved_upc_observed = 0xFF;

  // Step until seq_upc_o == 2, then inject IRQ BEFORE upc==2 fires!
  for (int cyc = 0; cyc < 12; ++cyc) {
    b.collect_emitted(pre_irq_uops);
    if (b.dut.hook_seq_active_o && b.dut.hook_seq_upc_o == 2U && !preempt_acked_at_upc2) {
      b.dut.irq_pend_i = 1;
      saved_upc_observed = b.dut.hook_seq_upc_o;
      b.tick(); // Preemption latches saved_upc=2, suspends seq_active, asserts seq_preempt_ack_o!
      preempt_acked_at_upc2 = (b.dut.hook_seq_preempt_ack_o == 1U);
      b.dut.irq_pend_i = 0;
      break;
    }
    b.tick();
  }
  // Drain pipeline (D3 + Elastic Q) after preemption so we inspect EVERY uop emitted pre-IRQ
  for (int cyc = 0; cyc < 6; ++cyc) {
    b.collect_emitted(pre_irq_uops);
    b.tick();
  }

  for (const auto& u : pre_irq_uops) exec_hook_uop(cpu_irq, u);
  rep.check(preempt_acked_at_upc2 && saved_upc_observed == 2U && !b.dut.hook_seq_active_o,
            "Mid-sequence IRQ at upc==2 preempted immediately (<= 1c) with seq_preempt_ack_o==1");
  rep.check_eq(pre_irq_uops.size(), 2U, "Pre-IRQ emitted strictly upc 0..1 (2 uops, never upc 2..3)");
  rep.check_eq(cpu_irq.rd_reg(15), 0x1111222233334444ULL,
               "Architectural rd (x15) untouched across mid-sequence IRQ preemption (idempotent!)");
  rep.check_eq(cpu_irq.minstret, 0ULL, "minstret NOT incremented before interrupted sequence finishes");

  // Simulate ISR returning via trap_ret_i, then re-fetching the exact same DIVW instruction!
  b.dut.trap_ret_i = 1;
  b.tick();
  b.dut.trap_ret_i = 0;

  b.dut.s0_valid_i   = 1;
  b.dut.s0_insn_i[0] = insn_divw_irq;
  set_wide_u64(b.dut.s0_pc_i.data(), 0, divw_irq_pc);
  b.dut.s0_priv_i    = V32_PRIV_U;
  b.tick(); // Resumes at upc == 2!
  b.dut.s0_valid_i   = 0;

  bool resumed_at_upc2 = (b.dut.hook_seq_active_o == 1U && b.dut.hook_seq_upc_o == 2U);
  for (int cyc = 0; cyc < 12; ++cyc) {
    b.collect_emitted(post_irq_uops);
    b.tick();
    if (!b.dut.hook_seq_active_o && b.dut.out_valid_o == 0 && !post_irq_uops.empty()) break;
  }
  for (const auto& u : post_irq_uops) exec_hook_uop(cpu_irq, u);

  rep.check(resumed_at_upc2, "Post-mret re-fetch resumed directly at upc == 2 (did NOT replay upc 0..1)");
  rep.check_eq(post_irq_uops.size(), 2U, "Post-resume emitted strictly upc 2..3 (2 uops, none skipped)");
  if (post_irq_uops.size() == 2U) {
    rep.check(post_irq_uops[0].upc4 == 2U && post_irq_uops[1].upc4 == 3U &&
              post_irq_uops[1].meta_mlast(),
              "Post-resume uops carry exact upc==2 then upc==3 with mlast=1");
  }
  rep.check_eq(cpu_irq.rd_reg(15), 90ULL,
               "Interrupted+resumed DIVW computes exact architectural result 999/11 == 90");
  rep.check_eq(cpu_irq.minstret, 1ULL, "Interrupted+resumed DIVW retires with exact minstret += 1");

  // 4A-2. Mid-sequence upc == 2 PAGE-FAULT (fault_pend_i) injection & exact resume!
  // Also tests DIVW x10, x29, x28 to prove live x28/x29 are never clobbered (P0-PK-4)!
  const uint32_t insn_divw_flt = rv_enc_r(0x3B, 10, 4, 29, 28, 0x01);
  MiniExecState cpu_flt;
  cpu_flt.reset();
  cpu_flt.wr_reg(29, 0x00000000000004D2ULL); // 1234
  cpu_flt.wr_reg(28, 0x000000000000000AULL); // 10
  cpu_flt.wr_reg(10, 0xCAFE0000CAFE0000ULL);

  b.dut.s0_valid_i   = 1;
  b.dut.s0_insn_i[0] = insn_divw_flt;
  set_wide_u64(b.dut.s0_pc_i.data(), 0, divw_irq_pc + 0x100);
  b.dut.s0_priv_i    = V32_PRIV_U;
  b.tick();
  b.dut.s0_valid_i   = 0;

  std::vector<EmittedUop112> pre_flt_uops, post_flt_uops;
  bool flt_preempt_acked = false;
  for (int cyc = 0; cyc < 12; ++cyc) {
    b.collect_emitted(pre_flt_uops);
    if (b.dut.hook_seq_active_o && b.dut.hook_seq_upc_o == 2U && !flt_preempt_acked) {
      b.dut.fault_pend_i = 1;
      b.tick();
      flt_preempt_acked = (b.dut.hook_seq_preempt_ack_o == 1U);
      b.dut.fault_pend_i = 0;
      break;
    }
    b.tick();
  }
  for (int cyc = 0; cyc < 6; ++cyc) {
    b.collect_emitted(pre_flt_uops);
    b.tick();
  }
  for (const auto& u : pre_flt_uops) exec_hook_uop(cpu_flt, u);
  b.dut.trap_ret_i = 1;
  b.tick();
  b.dut.trap_ret_i = 0;

  b.dut.s0_valid_i   = 1;
  b.dut.s0_insn_i[0] = insn_divw_flt;
  set_wide_u64(b.dut.s0_pc_i.data(), 0, divw_irq_pc + 0x100);
  b.dut.s0_priv_i    = V32_PRIV_U;
  b.tick();
  b.dut.s0_valid_i   = 0;
  bool flt_resumed_at_upc2 = (b.dut.hook_seq_active_o == 1U && b.dut.hook_seq_upc_o == 2U);
  for (int cyc = 0; cyc < 12; ++cyc) {
    b.collect_emitted(post_flt_uops);
    b.tick();
    if (!b.dut.hook_seq_active_o && b.dut.out_valid_o == 0 && !post_flt_uops.empty()) break;
  }
  for (const auto& u : post_flt_uops) exec_hook_uop(cpu_flt, u);
  rep.check(flt_preempt_acked && flt_resumed_at_upc2 &&
            pre_flt_uops.size() == 2U && post_flt_uops.size() == 2U,
            "Mid-sequence page-fault at upc==2 suspends/resumes strictly 2+2 uops (no double-exec)");
  rep.check_eq(cpu_flt.rd_reg(10), 123ULL,
               "Fault-resumed DIVW x10, x29, x28 == 123 (no scratch self-clobber)");
  rep.check(cpu_flt.rd_reg(28) == 10ULL && cpu_flt.rd_reg(29) == 1234ULL,
            "Hook 0 transient scratch preserves live architectural x28/x29 untouched");

  // 4B. U-mode & S-mode config/XCMD rejection
  b.send_cfg(V32_CFG_HOOK_LO, 0, 0xDEADBEEF12345678ULL, V32_PRIV_U);
  rep.check(b.dut.cfg_reject_o == 1U, "U-mode cfg write rejected (cfg_reject_o == 1)");
  b.send_cfg(V32_CFG_HOOK_LO, 0, 0xDEADBEEF12345678ULL, V32_PRIV_S);
  rep.check(b.dut.cfg_reject_o == 1U, "S-mode cfg write rejected (cfg_reject_o == 1)");
  b.send_xcmd(V32_XCMD_INVALIDATE, 0, V32_PRIV_U);
  rep.check(b.dut.xcmd_reject_o == 1U && b.dut.xcmd_fault_code_o == V32_FAULT_PRIV_DENIED,
            "U-mode XCMD_INVALIDATE rejected with V32_FAULT_PRIV_DENIED");
  b.send_xcmd(V32_XCMD_STAGE, 0, V32_PRIV_S);
  rep.check(b.dut.xcmd_reject_o == 1U && b.dut.xcmd_fault_code_o == V32_FAULT_PRIV_DENIED,
            "S-mode XCMD_STAGE rejected with V32_FAULT_PRIV_DENIED");

  // 4C. Same-cycle cfg_valid && xcmd_valid TOCTOU rejection
  b.dut.priv_cur_i   = V32_PRIV_M;
  b.dut.cfg_valid_i  = 1;
  b.dut.cfg_op_i     = V32_CFG_TPL_SRAM;
  b.dut.cfg_idx_i    = 100;
  b.dut.cfg_data_i   = 0x1234ULL;
  b.dut.xcmd_valid_i = 1;
  b.dut.xcmd_op_i    = V32_XCMD_ACTIVATE;
  b.tick();
  b.dut.cfg_valid_i  = 0;
  b.dut.xcmd_valid_i = 0;
  rep.check(b.dut.cfg_reject_o == 1U && b.dut.xcmd_reject_o == 1U &&
            b.dut.xcmd_fault_code_o == V32_FAULT_INTEGRITY_TOCTOU,
            "Same-cycle cfg_valid && xcmd_activate TOCTOU rejected (FAULT_INTEGRITY_TOCTOU)");

  // 4D. Sticky patch_lock_q blocks post-lock writes, INVALIDATE, STAGE, ACTIVATE!
  uint8_t epoch_pre_lock = b.dut.patch_epoch_o;
  b.send_xcmd(V32_XCMD_LOCK_PATCH, 1ULL, V32_PRIV_M);
  rep.check(b.dut.xcmd_ok_o == 1U && b.dut.patch_locked_o == 1U,
            "M-mode XCMD_LOCK_PATCH(sticky=1) sets patch_locked_o == 1");
  b.send_cfg(V32_CFG_HOOK_LO, 0, 0x0ULL, V32_PRIV_M);
  rep.check(b.dut.cfg_reject_o == 1U, "Post-lock M-mode cfg write blocked");
  b.send_xcmd(V32_XCMD_INVALIDATE, 0, V32_PRIV_M);
  rep.check(b.dut.xcmd_reject_o == 1U && b.dut.xcmd_fault_code_o == V32_FAULT_LOCKED,
            "Sticky lock blocks XCMD_INVALIDATE with V32_FAULT_LOCKED");
  b.send_xcmd(V32_XCMD_STAGE, 0, V32_PRIV_M);
  rep.check(b.dut.xcmd_reject_o == 1U && b.dut.xcmd_fault_code_o == V32_FAULT_LOCKED,
            "Sticky lock blocks XCMD_STAGE with V32_FAULT_LOCKED");
  b.send_xcmd(V32_XCMD_ACTIVATE, 0, V32_PRIV_M);
  rep.check(b.dut.xcmd_reject_o == 1U && b.dut.patch_epoch_o == epoch_pre_lock,
            "Sticky lock blocks XCMD_ACTIVATE and freezes patch_epoch");

  // 4E. Reset, then test 1-bit Corrupted CRC-32C rejection AND unvalidated staged hooks fail-closed!
  // Test both payload 1-bit flip (idx=6: valid regmap data, broken CRC) AND header CRC 1-bit flip!
  b.reset_dut();
  bool bad_crc_ok = b.load_cp32_blob(errata_pkg.data, errata_pkg.size_bytes,
                                     /*do_activate=*/false, /*sticky_lock=*/false,
                                     /*corrupt_cfg_idx=*/6);
  rep.check(!bad_crc_ok && b.dut.crc_ok_o == 0U && b.dut.pack_ready_o == 0U &&
            b.dut.xcmd_fault_code_o == V32_FAULT_BAD_CRC,
            "1-bit payload corruption rejected by HW CRC-32C (V32_FAULT_BAD_CRC, pack_ready==0)");

  // Verify staged unvalidated Hook 0 does NOT fire live!
  b.dut.s0_valid_i   = 1;
  b.dut.s0_insn_i[0] = insn_divw;
  set_wide_u64(b.dut.s0_pc_i.data(), 0, divw_pc);
  b.dut.s0_priv_i    = V32_PRIV_U;
  b.dut.eval();
  rep.check((b.dut.s0_hook_hit_o & 1U) == 0U,
            "Staged unvalidated/corrupted Hook 0 NEVER fires live (P0-UC-1 closed)");
  b.dut.s0_valid_i = 0;

  // Attempting ACTIVATE after failed VALIDATE must also fail closed!
  b.send_xcmd(V32_XCMD_ACTIVATE, 0, V32_PRIV_M);
  rep.check(b.dut.xcmd_reject_o == 1U && b.dut.pack_ready_o == 0U,
            "ACTIVATE rejected when VALIDATE failed (pack_ready remains 0)");

  // Also verify 1-bit header CRC corruption rejected!
  b.reset_dut();
  bool bad_hdr_crc_ok = b.load_cp32_blob(errata_pkg.data, errata_pkg.size_bytes,
                                         /*do_activate=*/false, /*sticky_lock=*/false,
                                         /*corrupt_cfg_idx=*/-1, /*corrupt_hdr_crc=*/true);
  rep.check(!bad_hdr_crc_ok && b.dut.crc_ok_o == 0U && b.dut.pack_ready_o == 0U &&
            b.dut.xcmd_fault_code_o == V32_FAULT_BAD_CRC,
            "1-bit header CRC corruption rejected by HW CRC-32C (V32_FAULT_BAD_CRC)");

  // 4F. Uninitialized / unwritten TPL range fail-closed test:
  // Stage a valid CRC bundle whose Hook 0 points to unwritten tpl_base=200 (never written in TPL_SRAM!)
  b.reset_dut();
  b.send_xcmd(V32_XCMD_STAGE, 0, V32_PRIV_M);
  const uint32_t req_caps = V32_CAP_64B_GPR | V32_CAP_HOOK_PATCH;
  uint64_t hdr[8] = {};
  hdr[0] = make_hdr_w0(0, 0);
  hdr[1] = make_hdr_w1(req_caps, 0);
  hdr[2] = (64ULL) | ((192ULL + 2ULL * 16ULL) << 32); // section_dir_off=64, 2 cfg writes -> payload_len=224
  uint32_t crc = V32_CRC32C_INIT;
  for (int w = 0; w < 7; ++w) crc = v32_crc32c_word64(crc, hdr[w]);
  crc = v32_crc32c_word32(crc, 0U); // reserved_zero

  uint64_t hk_lo   = (static_cast<uint64_t>(0x0200403BU) << 32) | 0xFE00707FULL;
  uint64_t hk_ctrl = pack_hook_ctrl(0xBU, 0x1U, /*tpl_base=*/200, /*uop_cnt_m1=*/3,
                                    V32_HOOK_ACT_INLINE_UCODE, false, true);
  crc = v32_crc32c_cfg_step(crc, V32_CFG_HOOK_LO, 0, hk_lo);
  crc = v32_crc32c_cfg_step(crc, V32_CFG_HOOK_CTRL, 0, hk_ctrl);
  hdr[7] = (static_cast<uint64_t>(crc ^ 0xFFFFFFFFU) << 32);

  for (uint16_t w = 0; w < 8; ++w) b.send_cfg(V32_CFG_HDR_WORD, w, hdr[w], V32_PRIV_M);
  b.send_cfg(V32_CFG_HOOK_LO, 0, hk_lo, V32_PRIV_M);
  b.send_cfg(V32_CFG_HOOK_CTRL, 0, hk_ctrl, V32_PRIV_M);
  b.send_xcmd(V32_XCMD_VALIDATE, 0, V32_PRIV_M);
  b.send_xcmd(V32_XCMD_ACTIVATE, 0, V32_PRIV_M);
  rep.check(b.dut.pack_ready_o == 1U, "Synthetic unwritten-TPL hook bundle activated for fail-closed probe");

  b.dut.s0_valid_i   = 1;
  b.dut.s0_insn_i[0] = insn_divw;
  set_wide_u64(b.dut.s0_pc_i.data(), 0, divw_pc);
  b.dut.s0_priv_i    = V32_PRIV_U;
  b.tick();
  b.dut.s0_valid_i   = 0;
  std::vector<EmittedUop112> unwr_uops;
  for (int cyc = 0; cyc < 6; ++cyc) {
    b.collect_emitted(unwr_uops);
    b.tick();
  }
  bool trapped_unwritten = false;
  for (const auto& u : unwr_uops) {
    if (u.meta_trap() && u.meta_code_or_upc() == V32_FAULT_UNWRITTEN_ENTRY) {
      trapped_unwritten = true;
    }
  }
  rep.check(trapped_unwritten && !b.dut.hook_seq_active_o,
            "Unwritten TPL_SRAM range fails closed BEFORE upc==0 with V32_FAULT_UNWRITTEN_ENTRY");

  rep.add_metric_u64("uoc_inv_pulses_total", b.inv_pulses_seen);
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
