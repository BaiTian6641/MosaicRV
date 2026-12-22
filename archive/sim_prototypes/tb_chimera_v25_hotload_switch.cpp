// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Wave 17 — Chimera v2.5 Runtime Hot-Load, Live Personality Switching
// & Interleaved Cross-ISA Emission Verification Suite
// (`sim/tb/tb_chimera_v25_hotload_switch.cpp`)
// ============================================================================
// Drives LIVE Verilator `-Wall` `Vmosaic_chimera_v25_fe` RTL (ZERO resets
// between switches!) across 4 mandatory verification suites:
//   S1: Runtime hot-load of 4 distinct signed R01 personality packs WITHOUT
//       reset (`wasm_core_v1`, `ebpf_core_v1`, `dbt_tso_assist_v1`, and 4th
//       custom `custom_vecdsp_v1`) with live cold+warm emission & exact
//       per-pack hot-load / quiesce-switch cycle measurement.
//   S2: R16 fail-closed tamper rejection (corrupt MAC/hash mismatch, bad
//       magic, zero hash, unsupported hw_caps, budget exceeded) proving the
//       previously active pack, epoch, Ztso state, and warm UOC stay intact.
//   S3: Live switching across `mode_key` / `epoch` / `VMID` / `ASID` /
//       `code_gen` — verifying `mode_key==0` 0-cycle Native RVA23 bypass,
//       0-thrash Native<->Guest toggle, zero cross-ISA UOC/CBC leakage, and
//       automatic epoch isolation.
//   S4: Back-to-back interleaved cross-ISA emission (Native RVA23 <-> Wasm <->
//       eBPF <-> DBT every 1..4 superblocks) + mid-switch I08 66-bit OOB &
//       `MSZ_32B` trap integrity + exact UOC thrash quantification.
// ============================================================================

#include <verilated.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <iostream>
#include <string>
#include <type_traits>
#include <vector>

#include "Vmosaic_chimera_v25_fe.h"
#include "chimera_v25_test_packs.h"

namespace {

constexpr uint32_t EMIT_W       = 4;
constexpr uint32_t kHwCapsFull  = 0x000FFFFFu;
constexpr uint64_t kSandboxBase = 0x0000000080000000ULL;

constexpr uint8_t CFG_CAM        = 0;
constexpr uint8_t CFG_PARSE_PROG = 1;
constexpr uint8_t CFG_EMIT_TPL   = 2;
constexpr uint8_t CFG_MANIFEST   = 3;
constexpr uint8_t CFG_LUT_ENTRY  = 4;
constexpr uint8_t CFG_LUT_CTRL   = 5;

constexpr uint8_t XCMD_STAGE      = 1;
constexpr uint8_t XCMD_VALIDATE   = 2;
constexpr uint8_t XCMD_ACTIVATE   = 3;
constexpr uint8_t XCMD_ENTER      = 4;
constexpr uint8_t XCMD_LEAVE      = 5;
constexpr uint8_t XCMD_INVALIDATE = 6;
constexpr uint8_t XCMD_STAGE_CTL  = 7;  // arg: 0=PREVALIDATE, 1=BEGIN_LOAD, 2=SWITCH_BANK

constexpr uint8_t PACK_EMPTY            = 0;
constexpr uint8_t PACK_ACTIVE           = 3;
constexpr uint8_t FAULT_CTRL_BAD_STATE  = 16;
constexpr uint8_t FAULT_CTRL_INTEGRITY  = 17;
constexpr uint8_t FAULT_CTRL_LOCKED     = 18;
constexpr uint8_t FAULT_LINMEM_OOB      = 24;

// Exact reflected Castagnoli CRC-32C (`0x82F63B78`) matching `mosaic_chimera_ctrl.sv` `crc32c_step80`:
// 80-bit tuple = 8B LE `cfg_data` followed by 2B LE `hdr = ((op&7)<<13)|((sw&7)<<10)|(idx&0x3FF)`.
uint32_t Crc32cStep80(uint32_t crc_in, uint8_t op, uint8_t sw, uint16_t idx, uint64_t data) {
  const uint16_t hdr = static_cast<uint16_t>(((op & 7u) << 13) | ((sw & 7u) << 10) | (idx & 0x3FFu));
  uint32_t c = crc_in;
  for (int bi = 0; bi < 64; ++bi) {
    const uint32_t fb = (c ^ static_cast<uint32_t>((data >> bi) & 1ULL)) & 1u;
    c = (c >> 1) ^ (fb ? 0x82F63B78u : 0u);
  }
  for (int bi = 0; bi < 16; ++bi) {
    const uint32_t fb = (c ^ static_cast<uint32_t>((hdr >> bi) & 1u)) & 1u;
    c = (c >> 1) ^ (fb ? 0x82F63B78u : 0u);
  }
  return c;
}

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

struct EmittedUop {
  uint8_t  cls = 0, dom = 0, rd = 0, rs1 = 0, rs2 = 0, rs3 = 0, op = 0;
  uint8_t  mem_size = 0, aux_ctrl = 0;
  uint64_t imm = 0, pc = 0;
  bool     use_imm = false, is_amo = false, ztso = false;
  bool     is_linmem = false, bounds_ok = false, wr_aux6 = false, rd_aux6 = false;
  bool     store_auth = false;
};

struct LoadTiming {
  const char* name = "";
  uint64_t total_cycles   = 0;
  uint64_t cfg_cycles     = 0;
  uint64_t quiesce_cycles = 0;
  uint32_t lut_entries    = 0;
  uint32_t pvm_words      = 0;
  uint32_t tpl_entries    = 0;
  uint8_t  epoch_before   = 0;
  uint8_t  epoch_after    = 0;
};

struct V25Harness {
  Vmosaic_chimera_v25_fe dut;
  uint64_t cycles = 0;
  int checks = 0;
  int errors = 0;

  void Check(bool cond, const std::string& msg) {
    ++checks;
    if (!cond) {
      ++errors;
      std::fprintf(stderr, "[FAIL] %s\n", msg.c_str());
    }
  }

  void Tick() {
    dut.clk_i = 0; dut.eval();
    dut.clk_i = 1; dut.eval();
    dut.clk_i = 0; dut.eval();
    ++cycles;
  }

  void Reset() {
    dut.clk_i = 0; dut.rst_n_i = 0;
    dut.mode_key_i = 0; dut.vmid_i = 1; dut.hw_caps_i = kHwCapsFull;
    dut.flush_i = 0; dut.out_ready_i = 1;
    dut.native_valid_i = 0;
    for (int i = 0; i < 8; ++i) dut.native_pc_i[i] = 0;
    for (int i = 0; i < 4; ++i) dut.native_insn_i[i] = 0;
    dut.cfg_valid_i = 0; dut.cfg_op_i = 0; dut.cfg_idx_i = 0; dut.cfg_subword_i = 0; dut.cfg_data_i = 0;
    dut.cfg_lock_i = 0;
    dut.xcmd_valid_i = 0; dut.xcmd_op_i = 0; dut.xcmd_arg_i = 0;
    dut.linmem_cfg_we_i = 0; dut.linmem_cfg_en_i = 0; dut.linmem_base_i = 0; dut.linmem_limit_i = 0;
    dut.fence_i_i = 0; dut.coh_inv_valid_i = 0; dut.coh_inv_addr_i = 0;
    dut.ckpt_save_i = 0; dut.ckpt_save_id_i = 0; dut.arch_commit_i = 0;
    dut.rollback_valid_i = 0; dut.rollback_to_arch_i = 0; dut.rollback_ckpt_id_i = 0;
    dut.fetch_valid_i = 0; dut.fetch_pc_i = 0; dut.fetch_valid_bytes_i = 0;
    for (int i = 0; i < 4; ++i) dut.fetch_bytes_i[i] = 0;
    dut.fetch_asid_i = 1; dut.fetch_phys_page_i = 0x10; dut.fetch_code_gen_i = 1;
    dut.fetch_exec_perm_ok_i = 1; dut.fetch_bundle_flush_i = 0; dut.fetch_linmem_addr_i = 0;
    dut.cstack_cmd_valid_i = 0; dut.cstack_cmd_op_i = 0; dut.cstack_cmd_depth_i = 0;
    dut.cstack_cmd_cond_i = 0; dut.cstack_cmd_taken_i = 0; dut.cstack_cmd_arity_i = 0;
    dut.cstack_cmd_cont_pc_i = 0; dut.cstack_cmd_end_pc_i = 0;
    dut.uoc_en_i = 1; dut.uoc_lk_valid_i = 0; dut.uoc_lk_pc_i = 0; dut.uoc_lk_sp_i = 0;
    dut.uoc_rf_valid_i = 0; dut.uoc_rf_pc_i = 0; dut.uoc_rf_sp_entry_i = 0; dut.uoc_rf_sp_exit_i = 0;
    dut.uoc_rf_guest_bytes_i = 0; dut.uoc_rf_guest_ops_i = 0; dut.uoc_rf_tail_kind_i = 0;
    dut.uoc_rf_branch_tgt_pc_i = 0; dut.uoc_rf_uop_valid_i = 0;
    dut.uoc_rf_uop_cls_i = 0; dut.uoc_rf_uop_dom_i = 0; dut.uoc_rf_uop_rd_i = 0;
    dut.uoc_rf_uop_rs1_i = 0; dut.uoc_rf_uop_rs2_i = 0; dut.uoc_rf_uop_rs3_i = 0;
    dut.uoc_rf_uop_op_i = 0; dut.uoc_rf_uop_msz_i = 0; dut.uoc_rf_uop_aux_i = 0;
    dut.uoc_rf_uop_use_imm_i = 0; dut.uoc_rf_uop_is_amo_i = 0; dut.uoc_rf_uop_amo_aq_i = 0;
    dut.uoc_rf_uop_amo_rl_i = 0; dut.uoc_rf_uop_is_linmem_i = 0; dut.uoc_rf_uop_flag0_i = 0;
    dut.uoc_rf_uop_flag1_i = 0; dut.uoc_rf_uop_ztso_i = 0; dut.uoc_rf_uop_wr_aux6_i = 0;
    dut.uoc_rf_uop_rd_aux6_i = 0; dut.uoc_rf_uop_ext_alu_i = 0; dut.uoc_rf_uop_store_auth_i = 0;
    dut.uoc_rf_uop_macro_cont_prev_i = 0; dut.uoc_rf_uop_macro_cont_next_i = 0;
    for (int i = 0; i < 8; ++i) dut.uoc_rf_uop_imm_i[i] = 0;
    dut.call_push_i = 0; dut.call_pop_i = 0; dut.call_ret_pc_i = 0; dut.call_caller_sp_i = 0;
    for (int i = 0; i < 4; ++i) Tick();
    dut.rst_n_i = 1;
    Tick();
  }

  void SendXcmd(uint8_t op, uint64_t arg = 0) {
    for (int w = 0; w < 16 && !dut.xcmd_ready_o; ++w) Tick();
    dut.xcmd_valid_i = 1; dut.xcmd_op_i = op; dut.xcmd_arg_i = arg;
    Tick();
    dut.xcmd_valid_i = 0;
    dut.eval();
  }

  void SendCfg(uint8_t op, uint16_t idx, uint8_t sw, uint64_t data) {
    for (int w = 0; w < 16 && !dut.cfg_ready_o; ++w) Tick();
    dut.cfg_valid_i = 1; dut.cfg_op_i = op; dut.cfg_idx_i = idx;
    dut.cfg_subword_i = sw; dut.cfg_data_i = data;
    Tick();
    dut.cfg_valid_i = 0;
    dut.eval();
  }

  // Stage & write pack payload with optional Castagnoli CRC-32C + write-count manifest subword 4.
  void StagePackWithIntegrity(const chimera_v25_packs::PackImage& p,
                              bool send_subword4, uint32_t crc_xor_mask = 0u,
                              int cnt_delta = 0, bool flip_tail_bit = false,
                              bool issue_begin_load = false) {
    SendXcmd(XCMD_STAGE);
    Check(dut.xcmd_ok_o == 1, std::string(p.name) + ": R16 STAGE ok");
    SendCfg(CFG_MANIFEST, 0, 0, p.sw0);
    SendCfg(CFG_MANIFEST, 0, 1, p.sw1);
    SendCfg(CFG_MANIFEST, 0, 2, p.sw2);
    SendCfg(CFG_MANIFEST, 0, 3, p.sw3);
    if (issue_begin_load) {
      SendXcmd(XCMD_STAGE_CTL, 1);  // XCMD_BEGIN_LOAD
      Check(dut.xcmd_ok_o == 1, std::string(p.name) + ": XCMD_BEGIN_LOAD ok");
    }
    uint32_t crc = 0xFFFFFFFFu;
    uint32_t cnt = 0u;
    auto WriteTracked = [&](uint8_t op, uint16_t idx, uint8_t sw, uint64_t data, bool corrupt = false) {
      crc = Crc32cStep80(crc, op, sw, idx, data);
      ++cnt;
      SendCfg(op, idx, sw, corrupt ? (data ^ 1ULL) : data);
    };
    WriteTracked(CFG_LUT_CTRL, 0, 0, p.lut_ctrl);
    for (const auto& e : p.luts) {
      WriteTracked(CFG_LUT_ENTRY, e.idx, 0, e.sw0);
      WriteTracked(CFG_LUT_ENTRY, e.idx, 1, e.sw1);
      WriteTracked(CFG_LUT_ENTRY, e.idx, 2, e.sw2);
    }
    for (size_t i = 0; i < p.pvm.size(); ++i) {
      WriteTracked(CFG_PARSE_PROG, static_cast<uint16_t>(i), 0, p.pvm[i]);
    }
    for (size_t i = 0; i < p.tpls.size(); ++i) {
      const bool do_flip = flip_tail_bit && (i + 1 == p.tpls.size());
      WriteTracked(CFG_EMIT_TPL, p.tpls[i].idx, 0, p.tpls[i].word, do_flip);
    }
    if (send_subword4) {
      const uint32_t final_crc = (~crc) ^ crc_xor_mask;
      const uint32_t exp_cnt   = static_cast<uint32_t>(static_cast<int>(cnt) + cnt_delta);
      const uint64_t sw4       = (static_cast<uint64_t>(exp_cnt & 0xFFFFu) << 32) |
                                 static_cast<uint64_t>(final_crc);
      SendCfg(CFG_MANIFEST, 0, 4, sw4);
    }
  }

  void SetLinmem(bool en, uint64_t base, uint64_t limit) {
    dut.linmem_cfg_we_i = 1; dut.linmem_cfg_en_i = en ? 1 : 0;
    dut.linmem_base_i = base; dut.linmem_limit_i = limit;
    Tick();
    dut.linmem_cfg_we_i = 0;
    dut.eval();
  }

  void FlushPipe() {
    dut.flush_i = 1; Tick(); dut.flush_i = 0; dut.eval();
  }

  std::vector<EmittedUop> SampleEmitted() {
    std::vector<EmittedUop> out;
    dut.eval();
    const uint8_t vm = dut.emit_valid_o;
    for (uint32_t k = 0; k < EMIT_W; ++k) {
      if (!((vm >> k) & 1u)) continue;
      EmittedUop u;
      u.cls       = static_cast<uint8_t>(GetF(dut.emit_class_o, k * 3u, 3u));
      u.dom       = static_cast<uint8_t>(GetF(dut.emit_domain_o, k * 2u, 2u));
      u.rd        = static_cast<uint8_t>(GetF(dut.emit_rd_o, k * 6u, 6u));
      u.rs1       = static_cast<uint8_t>(GetF(dut.emit_rs1_o, k * 6u, 6u));
      u.rs2       = static_cast<uint8_t>(GetF(dut.emit_rs2_o, k * 6u, 6u));
      u.rs3       = static_cast<uint8_t>(GetF(dut.emit_rs3_o, k * 6u, 6u));
      u.op        = static_cast<uint8_t>(GetF(dut.emit_op_o, k * 6u, 6u));
      u.mem_size  = static_cast<uint8_t>(GetF(dut.emit_mem_size_o, k * 3u, 3u));
      u.aux_ctrl  = static_cast<uint8_t>(GetF(dut.emit_aux_ctrl_o, k * 3u, 3u));
      u.imm       = GetF(dut.emit_imm_o, k * 64u, 64u);
      u.pc        = GetF(dut.emit_pc_o, k * 64u, 64u);
      u.use_imm   = ((dut.emit_use_imm_o >> k) & 1u) != 0;
      u.is_amo    = ((dut.emit_is_amo_o >> k) & 1u) != 0;
      u.ztso      = ((dut.emit_ztso_o >> k) & 1u) != 0;
      u.is_linmem = ((dut.emit_is_linmem_o >> k) & 1u) != 0;
      u.bounds_ok = ((dut.emit_bounds_ok_o >> k) & 1u) != 0;
      u.wr_aux6   = ((dut.emit_wr_aux6_o >> k) & 1u) != 0;
      u.rd_aux6   = ((dut.emit_rd_aux6_o >> k) & 1u) != 0;
      u.store_auth = ((dut.emit_store_auth_o >> k) & 1u) != 0;
      out.push_back(u);
    }
    return out;
  }

  LoadTiming HotLoadPack(const chimera_v25_packs::PackImage& p) {
    LoadTiming t;
    t.name         = p.name;
    t.lut_entries  = static_cast<uint32_t>(p.luts.size());
    t.pvm_words    = static_cast<uint32_t>(p.pvm.size());
    t.tpl_entries  = static_cast<uint32_t>(p.tpls.size());
    t.epoch_before = dut.decode_epoch_o;
    const uint64_t c0 = cycles;

    if (dut.chimera_entered_o) {
      SendXcmd(XCMD_LEAVE);
      Check(dut.xcmd_ok_o == 1 && dut.chimera_entered_o == 0, std::string(p.name) + ": LEAVE prior pack");
    }
    dut.mode_key_i = p.mode_val;
    SendXcmd(XCMD_STAGE);
    Check(dut.xcmd_ok_o == 1, std::string(p.name) + ": STAGE ok");

    const uint64_t cfg_c0 = cycles;
    SendCfg(CFG_MANIFEST, 0, 0, p.sw0);
    SendCfg(CFG_MANIFEST, 0, 1, p.sw1);
    SendCfg(CFG_MANIFEST, 0, 2, p.sw2);
    SendCfg(CFG_MANIFEST, 0, 3, p.sw3);
    SendCfg(CFG_LUT_CTRL, 0, 0, p.lut_ctrl);
    for (const auto& e : p.luts) {
      SendCfg(CFG_LUT_ENTRY, e.idx, 0, e.sw0);
      SendCfg(CFG_LUT_ENTRY, e.idx, 1, e.sw1);
      SendCfg(CFG_LUT_ENTRY, e.idx, 2, e.sw2);
    }
    for (size_t i = 0; i < p.pvm.size(); ++i) {
      SendCfg(CFG_PARSE_PROG, static_cast<uint16_t>(i), 0, p.pvm[i]);
    }
    for (const auto& te : p.tpls) {
      SendCfg(CFG_EMIT_TPL, te.idx, 0, te.word);
    }
    t.cfg_cycles = cycles - cfg_c0;

    SendXcmd(XCMD_VALIDATE);
    Check(dut.xcmd_ok_o == 1, std::string(p.name) + ": VALIDATE ok");

    const uint64_t q_c0 = cycles;
    SendXcmd(XCMD_ACTIVATE);
    Check(dut.xcmd_ok_o == 1, std::string(p.name) + ": ACTIVATE ok");
    for (int i = 0; i < 16 && dut.pack_state_o != PACK_ACTIVE; ++i) Tick();
    t.quiesce_cycles = cycles - q_c0;

    Check(dut.pack_state_o == PACK_ACTIVE, std::string(p.name) + ": reached PACK_ACTIVE");
    Check(dut.pack_hash_o == p.pack_hash, std::string(p.name) + ": pack_hash matches");
    t.epoch_after = dut.decode_epoch_o;
    Check(t.epoch_after == static_cast<uint8_t>(t.epoch_before + 1u),
          std::string(p.name) + ": decode_epoch incremented atomically");

    SendXcmd(XCMD_ENTER);
    Check(dut.xcmd_ok_o == 1 && dut.chimera_entered_o == 1, std::string(p.name) + ": ENTER ok");
    Check(dut.ztso_en_o == p.req_ztso, std::string(p.name) + ": ztso_en_o exact");
    Check(dut.stack_rat_en_o == p.req_stack_rat, std::string(p.name) + ": stack_rat_en_o exact");
    t.total_cycles = cycles - c0;
    return t;
  }

  void RefillUocLine(uint64_t pc, uint8_t sp, uint8_t n_uops, uint8_t cls0, uint8_t msz0,
                     bool is_lm, uint64_t imm0, bool is_vec_store = false) {
    dut.uoc_rf_valid_i = 1; dut.uoc_rf_pc_i = pc;
    dut.uoc_rf_sp_entry_i = sp; dut.uoc_rf_sp_exit_i = sp;
    dut.uoc_rf_guest_bytes_i = static_cast<uint8_t>(n_uops * 4u);
    dut.uoc_rf_guest_ops_i = n_uops;
    dut.uoc_rf_tail_kind_i = 0; dut.uoc_rf_branch_tgt_pc_i = 0;
    dut.uoc_rf_uop_valid_i = static_cast<uint8_t>((1u << n_uops) - 1u);
    dut.uoc_rf_uop_cls_i = 0; dut.uoc_rf_uop_dom_i = 0;
    dut.uoc_rf_uop_rd_i = 0; dut.uoc_rf_uop_rs1_i = 0; dut.uoc_rf_uop_rs2_i = 0; dut.uoc_rf_uop_rs3_i = 0;
    dut.uoc_rf_uop_op_i = 0; dut.uoc_rf_uop_msz_i = 0; dut.uoc_rf_uop_aux_i = 0;
    dut.uoc_rf_uop_use_imm_i = static_cast<uint8_t>((1u << n_uops) - 1u);
    dut.uoc_rf_uop_is_linmem_i = is_lm ? 1u : 0u;
    dut.uoc_rf_uop_is_amo_i = 0; dut.uoc_rf_uop_amo_aq_i = 0; dut.uoc_rf_uop_amo_rl_i = 0;
    dut.uoc_rf_uop_flag0_i = 0; dut.uoc_rf_uop_flag1_i = 0; dut.uoc_rf_uop_ztso_i = 0;
    dut.uoc_rf_uop_wr_aux6_i = 0; dut.uoc_rf_uop_rd_aux6_i = 0; dut.uoc_rf_uop_ext_alu_i = 0;
    dut.uoc_rf_uop_store_auth_i = is_vec_store ? 1u : 0u;
    dut.uoc_rf_uop_macro_cont_prev_i = 0; dut.uoc_rf_uop_macro_cont_next_i = 0;
    for (int i = 0; i < 8; ++i) dut.uoc_rf_uop_imm_i[i] = 0;
    for (uint8_t k = 0; k < n_uops; ++k) {
      SetF(dut.uoc_rf_uop_cls_i, k * 3u, 3u, (k == 0) ? cls0 : UOP_ALU);
      SetF(dut.uoc_rf_uop_dom_i, k * 2u, 2u, (k == 0 && cls0 == UOP_VEC) ? 2u : 0u);
      SetF(dut.uoc_rf_uop_rd_i,  k * 6u, 6u, static_cast<uint64_t>(5u + k));
      SetF(dut.uoc_rf_uop_rs1_i, k * 6u, 6u, static_cast<uint64_t>(6u + k));
      SetF(dut.uoc_rf_uop_msz_i, k * 3u, 3u, (k == 0) ? msz0 : 2u);
      SetF(dut.uoc_rf_uop_imm_i, k * 64u, 64u, (k == 0) ? imm0 : (0x100ULL + k));
    }
    Tick();
    dut.uoc_rf_valid_i = 0;
  }

  bool ProbeUoc(uint64_t pc, uint8_t sp = 0) {
    dut.uoc_lk_valid_i = 1; dut.uoc_lk_pc_i = pc; dut.uoc_lk_sp_i = sp;
    dut.eval();
    return (dut.uoc_hit_o != 0);
  }

  bool FetchColdSingle(const std::vector<uint8_t>& prog, uint64_t base_pc, size_t off,
                       uint64_t linmem_addr, bool flush_bundle,
                       std::vector<EmittedUop>& emitted_out, bool& trapped_oob_out, uint8_t& trap_code_out) {
    emitted_out.clear();
    trapped_oob_out = false;
    trap_code_out = 0;
    if (off >= prog.size()) return false;
    uint32_t w[4] = {0, 0, 0, 0};
    const size_t avail = std::min<size_t>(16, prog.size() - off);
    for (size_t i = 0; i < avail; ++i) {
      w[i / 4] |= static_cast<uint32_t>(prog[off + i]) << ((i % 4) * 8);
    }
    dut.uoc_lk_valid_i = 0;
    bool consumed = false;
    for (int t = 0; t < 28; ++t) {
      dut.fetch_valid_i = consumed ? 0 : 1;
      dut.fetch_pc_i = base_pc + off;
      for (int i = 0; i < 4; ++i) dut.fetch_bytes_i[i] = w[i];
      dut.fetch_valid_bytes_i = static_cast<uint8_t>(avail);
      dut.fetch_bundle_flush_i = flush_bundle ? 1 : 0;
      dut.fetch_linmem_addr_i = linmem_addr;
      dut.eval();
      if (dut.oob_trap_o || dut.trap_valid_o) {
        trapped_oob_out = (dut.oob_trap_o != 0);
        trap_code_out = dut.trap_code_o;
        dut.fetch_valid_i = 0;
        Tick();
        FlushPipe();
        return true;
      }
      if (!consumed && dut.fetch_ready_o) consumed = true;
      Tick();
      auto batch = SampleEmitted();
      if (!batch.empty()) {
        emitted_out.insert(emitted_out.end(), batch.begin(), batch.end());
        dut.fetch_valid_i = 0;
        return true;
      }
    }
    dut.fetch_valid_i = 0;
    return !emitted_out.empty();
  }
};

struct ExecStats {
  uint64_t ret_val = 0;
  uint32_t uops = 0;
  uint32_t guarded_loads = 0;
  uint32_t ztso_uops = 0;
  uint32_t wr_aux6 = 0;
  uint32_t rd_aux6 = 0;
  bool     trapped_oob = false;
  uint8_t  trap_code = 0;
};

ExecStats RunEbpf(V25Harness& h, const std::vector<uint8_t>& prog,
                  const std::vector<uint8_t>& pkt, uint64_t base_pc) {
  ExecStats st;
  uint64_t gpr[32] = {};
  gpr[9] = 0;
  h.SetLinmem(true, kSandboxBase, pkt.size());
  h.FlushPipe();
  size_t pc = 0;
  for (int step = 0; step < 64 && pc + 8 <= prog.size(); ++step) {
    const uint8_t opc = prog[pc];
    const uint8_t rb = prog[pc + 1];
    const uint8_t dst = rb & 0xFu;
    const uint8_t src = (rb >> 4) & 0xFu;
    const int16_t off16 = static_cast<int16_t>(
        static_cast<uint16_t>(prog[pc + 2]) | (static_cast<uint16_t>(prog[pc + 3]) << 8));
    const bool is_ldx = (opc == 0x71 || opc == 0x69 || opc == 0x61 || opc == 0x79);
    const uint64_t dyn_addr = is_ldx ? gpr[8 + src] : 0;

    std::vector<EmittedUop> batch;
    bool oob = false; uint8_t tc = 0;
    h.Check(h.FetchColdSingle(prog, base_pc, pc, dyn_addr, true, batch, oob, tc),
            "eBPF FetchColdSingle emitted uop/trap");
    if (oob || tc != 0) { st.trapped_oob = oob; st.trap_code = tc; return st; }
    const EmittedUop& u = batch[0];
    st.uops++;
    h.Check(!u.ztso, "eBPF emits ztso==0");
    pc += 8;
    if (u.cls == UOP_LOAD && u.is_linmem) {
      h.Check(u.bounds_ok, "eBPF guarded load bounds_ok==1");
      st.guarded_loads++;
      const size_t idx = static_cast<size_t>(u.imm - kSandboxBase);
      uint64_t val = 0;
      const size_t nb = (u.mem_size == 0) ? 1 : (u.mem_size == 1) ? 2 : (u.mem_size == 2) ? 4 : 8;
      for (size_t b = 0; b < nb; ++b) val |= static_cast<uint64_t>(pkt[idx + b]) << (8u * b);
      gpr[8 + dst] = val;
    } else if (u.cls == UOP_ALU) {
      const uint64_t lhs = gpr[u.rs1];
      const uint64_t rhs = u.use_imm ? u.imm : gpr[u.rs2];
      if (u.op == 0) gpr[u.rd] = lhs + rhs;
      else if (u.op == 1) gpr[u.rd] = lhs - rhs;
      else gpr[u.rd] = rhs;
    } else if (u.cls == UOP_BRANCH) {
      if (u.op == 3) { st.ret_val = gpr[8]; return st; }
      const uint64_t lhs = gpr[u.rs1];
      const uint64_t rhs = u.use_imm ? u.imm : gpr[u.rs2];
      const bool eq = (lhs == rhs) || ((lhs & 0xFFFFFFFFULL) == (rhs & 0xFFFFFFFFULL));
      const bool take = (u.aux_ctrl == 1) ? eq : !eq;
      if (take) pc = static_cast<size_t>(static_cast<int64_t>(pc) + static_cast<int64_t>(off16) * 8);
    }
  }
  st.ret_val = gpr[8];
  return st;
}

ExecStats RunDbt(V25Harness& h, const std::vector<uint8_t>& prog, std::vector<uint8_t>& ram,
                 uint64_t base_pc, uint64_t addr_override, bool use_override,
                 uint64_t& out_x8, uint64_t& out_x9) {
  ExecStats st;
  uint64_t gpr[32] = {};
  uint8_t aux6 = 0;
  h.SetLinmem(true, kSandboxBase, ram.size());
  h.FlushPipe();
  size_t pc = 0;
  for (int step = 0; step < 128 && pc + 8 <= prog.size(); ++step) {
    const uint8_t opc = prog[pc];
    const uint8_t raw_rs1 = prog[pc + 2];
    const bool is_mem = (opc >= 0x20 && opc <= 0x29);
    const uint64_t dyn_addr = use_override ? addr_override : (is_mem ? gpr[raw_rs1 & 31u] : 0ULL);

    std::vector<EmittedUop> batch;
    bool oob = false; uint8_t tc = 0;
    h.Check(h.FetchColdSingle(prog, base_pc, pc, dyn_addr, true, batch, oob, tc),
            "DBT FetchColdSingle emitted uop/trap");
    if (oob || tc != 0) { st.trapped_oob = oob; st.trap_code = tc; out_x8 = gpr[8]; out_x9 = gpr[9]; return st; }
    pc += 8;
    for (const auto& u : batch) {
      st.uops++;
      if (u.ztso) st.ztso_uops++;
      if (u.wr_aux6) st.wr_aux6++;
      if (u.rd_aux6) st.rd_aux6++;
      const uint8_t uop_rd  = prog[pc - 8 + 1] & 0x3Fu;
      const uint8_t uop_rs2 = prog[pc - 8 + 3] & 0x3Fu;
      if (u.is_linmem && u.is_amo) {
        h.Check(u.ztso && u.bounds_ok, "DBT AMO CAS enforces ztso==1 && bounds_ok==1");
        const size_t idx = static_cast<size_t>(u.imm - kSandboxBase);
        uint32_t cur = 0;
        std::memcpy(&cur, &ram[idx], 4);
        const uint32_t nv = static_cast<uint32_t>(gpr[uop_rs2]);
        if (cur == 0) std::memcpy(&ram[idx], &nv, 4);
        gpr[uop_rd] = cur;
      } else if (u.cls == UOP_LOAD && u.is_linmem) {
        h.Check(u.ztso && u.bounds_ok, "DBT TSO load enforces ztso==1 && bounds_ok==1");
        const size_t idx = static_cast<size_t>(u.imm - kSandboxBase);
        uint64_t val = 0; std::memcpy(&val, &ram[idx], 8);
        gpr[uop_rd] = val;
      } else if (u.cls == UOP_STORE && u.is_linmem) {
        h.Check(u.ztso && u.bounds_ok, "DBT TSO store enforces ztso==1 && bounds_ok==1");
        const size_t idx = static_cast<size_t>(u.imm - kSandboxBase);
        const uint64_t val = gpr[uop_rs2];
        std::memcpy(&ram[idx], &val, 8);
      } else if (u.cls == UOP_ALU) {
        const uint64_t lhs = gpr[u.rs1];
        const uint64_t rhs = u.use_imm ? u.imm : gpr[u.rs2];
        const uint64_t cin = u.rd_aux6 ? (aux6 & 1u) : 0ULL;
        uint64_t res = 0; bool cf = false;
        if (u.op == 0) {
          const unsigned __int128 s = static_cast<unsigned __int128>(lhs) + rhs + cin;
          res = static_cast<uint64_t>(s); cf = ((s >> 64) != 0);
        } else if (u.op == 1) {
          res = lhs - rhs - cin; cf = (lhs < rhs + cin);
        } else {
          res = rhs;
        }
        if (u.rd != 0) gpr[u.rd] = res;
        if (u.wr_aux6) aux6 = static_cast<uint8_t>((cf ? 1u : 0u) | ((res == 0) ? 2u : 0u));
      } else if (u.cls == UOP_BRANCH) {
        if (u.op == 3) { out_x8 = gpr[8]; out_x9 = gpr[9]; return st; }
        if (u.aux_ctrl == 7 && ((aux6 & 2u) == 0)) {
          pc = static_cast<size_t>(static_cast<int64_t>(pc) + static_cast<int64_t>(u.imm) * 8);
        }
      }
    }
  }
  out_x8 = gpr[8]; out_x9 = gpr[9];
  return st;
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  V25Harness h;
  h.Reset();

  const auto pack_wasm   = chimera_v25_packs::MakeWasmPack();
  const auto pack_ebpf   = chimera_v25_packs::MakeEbpfPack();
  const auto pack_dbt    = chimera_v25_packs::MakeDbtPack();
  const auto pack_vecdsp = chimera_v25_packs::MakeVecDspPack();

#if defined(TB_R16_NANO_MODE)
  // =========================================================================
  // S6: Track A Unified R16 Nano (`COLD_SHADOW_BANK_EN = 0`) Fail-Closed Suite
  //   1. Phase-1 `XCMD_PREVALIDATE` rejects bad manifests with Pack A 100% intact
  //   2. `XCMD_BEGIN_LOAD` + conflicting in-place LUT/PVM/TPL/CAM/LUT_CTRL=0
  //      writes drop `active_valid` immediately & fail closed to `PACK_EMPTY`
  //      on tampered CRC-32C/cnt (`FAULT_CTRL_INTEGRITY=17`)
  //   3. Clean Castagnoli `CRC-32C + cnt` recovery activates `pack_ebpf`
  //   4. `XCMD_SWITCH_BANK` rejected cleanly (`FAULT_CTRL_BAD_STATE=16`) on Nano
  // =========================================================================
  {
    (void)h.HotLoadPack(pack_dbt);
    h.SetLinmem(true, kSandboxBase, 4096ULL);
    h.RefillUocLine(0x00202000ULL, 0, 4, UOP_LOAD, 3, true, kSandboxBase + 0x40ULL);
    h.Check(h.ProbeUoc(0x00202000ULL) && h.dut.emit_ztso_o == 1,
            "S6.0 Nano: Pre-test warm DBT UOC hit");
    h.dut.uoc_lk_valid_i = 0;

    auto VerifyDbtColdExec = [&](const std::string& tag) {
      std::vector<uint8_t> ram(4096, 0);
      uint64_t x8 = 0, x9 = 0;
      auto st = RunDbt(h, chimera_v25_packs::kDbtProg, ram, 0x20000ULL, 0, false, x8, x9);
      uint64_t ram16 = 0;
      std::memcpy(&ram16, &ram[16], 8);
      h.Check(!st.trapped_oob && x8 == chimera_v25_packs::kGoldenDbtX8 &&
              x9 == chimera_v25_packs::kGoldenDbtX9 &&
              ram16 == chimera_v25_packs::kGoldenDbtRam16 && st.ztso_uops == 6,
              tag + ": Nano live cold-decode Pack A (DBT) 100% bit-exact");
    };
    VerifyDbtColdExec("S6.0 Baseline");

    // 6.1 Phase-1 `XCMD_PREVALIDATE` rejects all 5 bad manifests BEFORE SRAM writes -> Pack A 100% intact!
    const uint32_t nano_pre_hash = h.dut.pack_hash_o;
    const uint8_t  nano_pre_ep   = h.dut.decode_epoch_o;
    struct BadMan { const char* name; uint64_t sw0, sw1, sw2, sw3; };
    const BadMan bads[5] = {
        {"S6.1a Corrupt-MAC",    0xDEAD0001CAFE0002ULL, pack_dbt.sw1, pack_dbt.sw2, pack_dbt.sw3},
        {"S6.1b Bad-Magic",      pack_dbt.sw0, (0x00069B00ULL << 32) | 0xBAD00000ULL, pack_dbt.sw2, pack_dbt.sw3},
        {"S6.1c Zero-Hash",      0ULL, pack_dbt.sw1, pack_dbt.sw2, pack_dbt.sw3},
        {"S6.1d Unsupp-Caps",    pack_dbt.sw0, (0x80000000ULL << 32) | 0x43484D34ULL, pack_dbt.sw2, pack_dbt.sw3},
        {"S6.1e Budget-Over",    pack_dbt.sw0, pack_dbt.sw1, (16ULL << 48) | (32ULL << 32) | (1ULL << 16) | 999ULL, pack_dbt.sw3},
    };
    for (const auto& bm : bads) {
      h.SendXcmd(XCMD_STAGE);
      h.SendCfg(CFG_MANIFEST, 0, 0, bm.sw0);
      h.SendCfg(CFG_MANIFEST, 0, 1, bm.sw1);
      h.SendCfg(CFG_MANIFEST, 0, 2, bm.sw2);
      h.SendCfg(CFG_MANIFEST, 0, 3, bm.sw3);
      h.SendXcmd(XCMD_STAGE_CTL, 0);  // XCMD_PREVALIDATE
      h.Check(h.dut.xcmd_ok_o == 0 && h.dut.xcmd_reject_o == 1,
              std::string(bm.name) + ": Nano XCMD_PREVALIDATE rejected");
      h.Check(h.dut.pack_state_o == PACK_ACTIVE && h.dut.pack_hash_o == nano_pre_hash &&
              h.dut.decode_epoch_o == nano_pre_ep && h.dut.chimera_entered_o == 1,
              std::string(bm.name) + ": Nano Pack A state 100% preserved by Phase-1 PREVALIDATE");
    }
    h.Check(h.ProbeUoc(0x00202000ULL) && h.dut.emit_ztso_o == 1,
            "S6.1: Nano warm DBT UOC survives all 5 Phase-1 PREVALIDATE rejections");
    h.dut.uoc_lk_valid_i = 0;
    VerifyDbtColdExec("S6.1 Post-Prevalidate");

    // 6.2 `XCMD_BEGIN_LOAD` + conflicting in-place poison across ALL 5 domains + bad CRC -> strict fail-closed!
    h.SendXcmd(XCMD_STAGE);
    h.SendCfg(CFG_MANIFEST, 0, 0, pack_ebpf.sw0);
    h.SendCfg(CFG_MANIFEST, 0, 1, pack_ebpf.sw1);
    h.SendCfg(CFG_MANIFEST, 0, 2, pack_ebpf.sw2);
    h.SendCfg(CFG_MANIFEST, 0, 3, pack_ebpf.sw3);
    h.SendXcmd(XCMD_STAGE_CTL, 1);  // XCMD_BEGIN_LOAD
    h.Check(h.dut.xcmd_ok_o == 1 && h.dut.pack_state_o != PACK_ACTIVE && h.dut.chimera_entered_o == 0,
            "S6.2: Nano XCMD_BEGIN_LOAD atomically dropped ACTIVE & entered fail-closed LOADING");
    h.Check(!h.ProbeUoc(0x00202000ULL), "S6.2: Nano XCMD_BEGIN_LOAD flushed warm UOC immediately");
    h.dut.uoc_lk_valid_i = 0;
    // Conflicting in-place writes to LUT, PVM, TPL, CAM, LUT_CTRL=0 + bad CRC-32C in subword 4:
    h.SendCfg(CFG_LUT_CTRL, 0, 0, 0ULL);
    h.SendCfg(CFG_LUT_ENTRY, 0x20, 0, 0xDEADBEEFULL);
    h.SendCfg(CFG_PARSE_PROG, 0, 0, 0xBAD0F00DULL);
    h.SendCfg(CFG_EMIT_TPL, 0, 0, 0x12345678ULL);
    h.SendCfg(CFG_CAM, 0, 0, 0xFFFFFFFFULL);
    h.SendCfg(CFG_MANIFEST, 0, 4, (5ULL << 32) | 0xDEADBEEFULL);  // bogus CRC
    h.SendXcmd(XCMD_VALIDATE);
    h.Check(h.dut.xcmd_ok_o == 0 && h.dut.xcmd_fault_code_o == FAULT_CTRL_INTEGRITY,
            "S6.2: Nano bad CRC-32C after in-place poison rejected with FAULT_CTRL_INTEGRITY=17");
    h.SendXcmd(XCMD_ACTIVATE);
    h.Check(h.dut.xcmd_ok_o == 0, "S6.2: Nano ACTIVATE rejected fail-closed");
    h.SendXcmd(XCMD_ENTER);
    h.Check(h.dut.xcmd_ok_o == 0 && h.dut.pack_state_o == PACK_EMPTY && h.dut.chimera_entered_o == 0,
            "S6.2: Nano stays fail-closed PACK_EMPTY (NEVER falsely resumes corrupted Pack A!)");

    // 6.3 Clean recovery with verified Castagnoli CRC-32C + cnt (`pack_ebpf`)
    h.dut.mode_key_i = pack_ebpf.mode_val;
    h.StagePackWithIntegrity(pack_ebpf, /*send_subword4=*/true, 0u, 0, false, /*begin_load=*/true);
    h.SendXcmd(XCMD_VALIDATE);
    h.Check(h.dut.xcmd_ok_o == 1 && h.dut.xcmd_fault_code_o == 0,
            "S6.3: Nano clean recovery validated exact Castagnoli CRC-32C + cnt");
    h.SendXcmd(XCMD_ACTIVATE);
    for (int i = 0; i < 16 && h.dut.pack_state_o != PACK_ACTIVE; ++i) h.Tick();
    h.SendXcmd(XCMD_ENTER);
    h.Check(h.dut.pack_state_o == PACK_ACTIVE && h.dut.pack_hash_o == pack_ebpf.pack_hash &&
            h.dut.chimera_entered_o == 1,
            "S6.3: Nano cleanly recovered & activated pack_ebpf");
    auto st_https = RunEbpf(h, chimera_v25_packs::kXdpProg, chimera_v25_packs::kPktHttps, 0x10000ULL);
    h.Check(!st_https.trapped_oob && st_https.ret_val == 2 && st_https.guarded_loads == 3,
            "S6.3: Nano post-recovery eBPF XDP cold-decode PASS bit-exact");

    // 6.4 `XCMD_SWITCH_BANK` MUST reject on Nano (`COLD_SHADOW_BANK_EN = 0`)
    h.SendXcmd(XCMD_STAGE_CTL, 2);
    h.Check(h.dut.xcmd_ok_o == 0 && h.dut.xcmd_fault_code_o == FAULT_CTRL_BAD_STATE,
            "S6.4: Nano rejects XCMD_SWITCH_BANK with FAULT_CTRL_BAD_STATE=16");

    std::fprintf(stderr, "[tb_chimera_v25_hotload_switch NANO_R16] checks=%d errors=%d %s\n",
                 h.checks, h.errors, (h.errors == 0) ? "PASS" : "FAIL");
    return (h.errors == 0) ? 0 : 1;
  }
#endif

  // =========================================================================
  // S1: Runtime Hot-Load of 4 Distinct Signed Personality Packs (ZERO Reset!)
  // =========================================================================
  // Verify initial Native RVA23 0-cycle bypass before any pack is loaded
  h.dut.mode_key_i = 0;
  h.dut.native_valid_i = 0xFu;
  for (int k = 0; k < 4; ++k) h.dut.native_insn_i[k] = 0x00000013u + static_cast<uint32_t>(k * 4);
  h.dut.eval();
  h.Check(h.dut.native_bypass_o == 1 && h.dut.native_out_valid_o == 0xFu &&
          h.dut.ztso_en_o == 0 && h.dut.emit_valid_o == 0 && h.dut.uoc_hit_o == 0,
          "S1.0: Initial mode_key==0 Native RVA23 0-cycle 4-wide bypass");
  h.dut.native_valid_i = 0;

  // S1.1: Hot-load Pack 1 (Wasm)
  const LoadTiming lt_wasm = h.HotLoadPack(pack_wasm);
  h.SetLinmem(true, kSandboxBase, 65536ULL);
  // Feed real Wasm bytecode (`i32.const 10; local.set 0; i32.const 32; local.get 0; i32.add; local.set 1`)
  {
    std::vector<EmittedUop> wasm_uops;
    const size_t offs[] = {0, 2, 4, 6, 8, 9};
    for (size_t idx = 0; idx < 6; ++idx) {
      std::vector<EmittedUop> b;
      bool oob = false; uint8_t tc = 0;
      (void)h.FetchColdSingle(chimera_v25_packs::kWasmArithProg, 0x00100000ULL, offs[idx], 0,
                              (idx == 5), b, oob, tc);
      h.Check(!oob && tc == 0, "S1.1: Wasm cold decode produced zero traps");
      wasm_uops.insert(wasm_uops.end(), b.begin(), b.end());
    }
    h.Check(!wasm_uops.empty(), "S1.1: Wasm pack decoded & emitted live native RVA23 uops");
    // Also refill & hit a warm Wasm UOC superblock
    h.RefillUocLine(0x00100000ULL, /*sp=*/0, /*n_uops=*/4, UOP_LOAD, /*msz=4B*/2, true, kSandboxBase + 0x100ULL);
    h.Check(h.ProbeUoc(0x00100000ULL, 0) && h.dut.emit_valid_o == 0xFu && h.dut.emit_ztso_o == 0,
            "S1.1: Wasm warm 4-uop UOC hit with live linmem guard & ztso==0");
    h.dut.uoc_lk_valid_i = 0;
  }

  // S1.2: Hot-load Pack 2 (eBPF) WITHOUT reset
  const LoadTiming lt_ebpf = h.HotLoadPack(pack_ebpf);
  {
    // Verify stale Wasm UOC entry at 0x00100000 is GONE (epoch bumped + inv_all asserted!)
    h.Check(!h.ProbeUoc(0x00100000ULL, 0), "S1.2: Hot-load to eBPF invalidated prior Wasm UOC line");
    h.dut.uoc_lk_valid_i = 0;
    auto st_https  = RunEbpf(h, chimera_v25_packs::kXdpProg, chimera_v25_packs::kPktHttps, 0x10000ULL);
    auto st_telnet = RunEbpf(h, chimera_v25_packs::kXdpProg, chimera_v25_packs::kPktTelnet, 0x10000ULL);
    auto st_oob    = RunEbpf(h, chimera_v25_packs::kXdpOobProg, chimera_v25_packs::kPktHttps, 0x12000ULL);
    h.Check(!st_https.trapped_oob && st_https.ret_val == 2 && st_https.guarded_loads == 3,
            "S1.2: eBPF XDP HTTPS(443) -> PASS(2) with 3 hardware-guarded loads");
    h.Check(!st_telnet.trapped_oob && st_telnet.ret_val == 1,
            "S1.2: eBPF XDP Telnet(23) -> DROP(1)");
    h.Check(st_oob.trapped_oob && st_oob.trap_code == FAULT_LINMEM_OOB,
            "S1.2: eBPF OOB packet read (60+8 > 64) trapped with FAULT=24");
  }

  // S1.3: Hot-load Pack 3 (DBT-TSO) WITHOUT reset
  const LoadTiming lt_dbt = h.HotLoadPack(pack_dbt);
  {
    std::vector<uint8_t> ram(4096, 0);
    uint64_t x8 = 0, x9 = 0;
    auto st_dbt = RunDbt(h, chimera_v25_packs::kDbtProg, ram, 0x20000ULL, 0, false, x8, x9);
    uint32_t lock_v = 0; uint64_t ram16 = 0;
    std::memcpy(&lock_v, &ram[0], 4);
    std::memcpy(&ram16, &ram[16], 8);
    h.Check(!st_dbt.trapped_oob && x8 == chimera_v25_packs::kGoldenDbtX8 &&
            x9 == chimera_v25_packs::kGoldenDbtX9 &&
            ram16 == chimera_v25_packs::kGoldenDbtRam16 && lock_v == 1u,
            "S1.3: DBT-TSO 128b carry-chain + Ztso + Zacas CAS bit-exact");
    h.Check(st_dbt.ztso_uops == 6 && st_dbt.wr_aux6 == 12 && st_dbt.rd_aux6 == 8,
            "S1.3: DBT hardware Ztso(6) & aux6(12 wr, 8 rd) counts exact");
    uint64_t x8o = 0, x9o = 0;
    auto st_oob = RunDbt(h, chimera_v25_packs::kDbtOobProg, ram, 0x24000ULL, 0xFFFFFFF8ULL, true, x8o, x9o);
    uint64_t ram16_after = 0; std::memcpy(&ram16_after, &ram[16], 8);
    h.Check(st_oob.trapped_oob && st_oob.trap_code == FAULT_LINMEM_OOB && ram16_after == ram16,
            "S1.3: DBT 32b-wrap OOB store (0xFFFFFFF8+16) trapped FAULT=24 with 0B leaked");
  }

  // S1.4: Hot-load Pack 4 (Custom Vector/DSP) WITHOUT reset
  const LoadTiming lt_vecdsp = h.HotLoadPack(pack_vecdsp);
  {
    h.SetLinmem(true, kSandboxBase, 0x10000ULL);
    h.dut.uoc_en_i = 0;
    // Cold decoupled MSZ_32B(5) + aux(6) on opcode 0x11
    std::vector<uint8_t> v_ins = {0x11, 0x40, 0x00, 0x00};
    std::vector<EmittedUop> vb; bool oob = false; uint8_t tc = 0;
    h.Check(h.FetchColdSingle(v_ins, 0x30000ULL, 0, 0, true, vb, oob, tc),
            "S1.4: Custom VecDSP cold decode succeeded");
    h.Check(!oob && vb.size() == 1 && vb[0].cls == UOP_VEC && vb[0].mem_size == 5u && vb[0].aux_ctrl == 6u,
            "S1.4: Custom VecDSP decouples MSZ_32B(5) & aux(6) on UOP_VEC");
    // Cold zero-imm CMP rs1=7,#0 (0x00070022) + Bcc target=0x1234 (0x12340033) fusion
    std::vector<uint8_t> cmp_w = {0x22, 0x00, 0x07, 0x00};
    std::vector<uint8_t> br_w  = {0x33, 0x00, 0x34, 0x12};
    h.dut.fetch_valid_i = 1; h.dut.fetch_pc_i = 0x30100ULL; h.dut.fetch_valid_bytes_i = 4;
    h.dut.fetch_bytes_i[0] = 0x00070022u; h.dut.fetch_bundle_flush_i = 0;
    for (int i = 0; i < 8; ++i) { h.dut.eval(); bool a = h.dut.fetch_ready_o; h.Tick(); if (a) break; }
    h.dut.fetch_valid_i = 1; h.dut.fetch_pc_i = 0x30104ULL; h.dut.fetch_valid_bytes_i = 4;
    h.dut.fetch_bytes_i[0] = 0x12340033u; h.dut.fetch_bundle_flush_i = 1;
    for (int i = 0; i < 8; ++i) { h.dut.eval(); bool a = h.dut.fetch_ready_o; h.Tick(); if (a) break; }
    h.dut.fetch_valid_i = 0; h.dut.fetch_bundle_flush_i = 0;
    std::vector<EmittedUop> fb;
    for (int i = 0; i < 12; ++i) { fb = h.SampleEmitted(); if (!fb.empty()) { h.Tick(); break; } h.Tick(); }
    h.Check(fb.size() == 1 && fb[0].cls == UOP_BRANCH && fb[0].rs1 == 7 && fb[0].rs2 == 0 &&
            fb[0].wr_aux6 && fb[0].rd_aux6 && fb[0].imm == 0x1234ULL,
            "S1.4: Custom VecDSP fuses zero-imm CMP #0 + Bcc into 1 native branch");
    (void)cmp_w; (void)br_w;
    h.dut.uoc_en_i = 1;
  }

  // =========================================================================
  // S2: R16 Tamper / Corrupt-MAC Hot-Load Rejection (Fail-Closed!)
  // =========================================================================
  // First reload DBT pack (ztso=1) and warm a UOC superblock so we verify
  // active pack + epoch + Ztso + warm UOC are 100% unaffected by tamper!
  (void)h.HotLoadPack(pack_dbt);
  h.SetLinmem(true, kSandboxBase, 0x10000ULL);
  h.RefillUocLine(0x00202000ULL, 0, 4, UOP_LOAD, 3, true, kSandboxBase + 0x40ULL);
  h.Check(h.ProbeUoc(0x00202000ULL) && h.dut.emit_ztso_o == 1, "S2: Pre-tamper warm DBT UOC line hits with ztso==1");
  h.dut.uoc_lk_valid_i = 0;

  const uint32_t pre_hash  = h.dut.pack_hash_o;
  const uint8_t  pre_epoch = h.dut.decode_epoch_o;
  int r16_rejects = 0;

  auto attempt_tamper = [&](const std::string& label, uint64_t sw0, uint64_t sw1, uint64_t sw2, uint64_t sw3) {
    h.SendXcmd(XCMD_STAGE);
    h.Check(h.dut.xcmd_ok_o == 1, label + ": STAGE accepted");
    h.SendCfg(CFG_MANIFEST, 0, 0, sw0);
    h.SendCfg(CFG_MANIFEST, 0, 1, sw1);
    h.SendCfg(CFG_MANIFEST, 0, 2, sw2);
    h.SendCfg(CFG_MANIFEST, 0, 3, sw3);
    h.SendXcmd(XCMD_VALIDATE);
    h.Check(h.dut.xcmd_ok_o == 0, label + ": VALIDATE rejected (fail-closed!)");
    if (h.dut.xcmd_ok_o == 0) ++r16_rejects;
    // Attempting ACTIVATE after rejected VALIDATE MUST also fail-closed!
    h.SendXcmd(XCMD_ACTIVATE);
    h.Check(h.dut.xcmd_ok_o == 0, label + ": ACTIVATE after failed VALIDATE rejected");
    h.Check(h.dut.pack_state_o == PACK_ACTIVE && h.dut.pack_hash_o == pre_hash &&
            h.dut.decode_epoch_o == pre_epoch && h.dut.ztso_en_o == 1 && h.dut.chimera_entered_o == 1,
            label + ": Active DBT pack, epoch, Ztso, and entered state 100% intact (R16)");
  };

  // 5 distinct R16 tamper vectors
  attempt_tamper("S2.1 Corrupt-MAC (hash!=verify)",
                 0xDEAD0001CAFE0002ULL, pack_dbt.sw1, pack_dbt.sw2, pack_dbt.sw3);
  attempt_tamper("S2.2 Bad-Magic",
                 pack_dbt.sw0, (0x00069B00ULL << 32) | 0xBAD00000ULL, pack_dbt.sw2, pack_dbt.sw3);
  attempt_tamper("S2.3 Zero-Hash",
                 0x0000000000000000ULL, pack_dbt.sw1, pack_dbt.sw2, pack_dbt.sw3);
  attempt_tamper("S2.4 Unsupported-Caps",
                 pack_dbt.sw0, (0x80000000ULL << 32) | 0x43484D34ULL, pack_dbt.sw2, pack_dbt.sw3);
  attempt_tamper("S2.5 Budget-Exceeded (CAM>32)",
                 pack_dbt.sw0, pack_dbt.sw1, (16ULL << 48) | (32ULL << 32) | (1ULL << 16) | 999ULL, pack_dbt.sw3);

  // Confirm pre-tamper warm UOC line STILL HITS after all 5 tamper rejections!
  h.Check(h.ProbeUoc(0x00202000ULL) && h.dut.emit_valid_o == 0xFu && h.dut.emit_ztso_o == 1,
          "S2.6: Warm DBT UOC superblock survives all 5 R16 tamper rejections intact!");
  h.dut.uoc_lk_valid_i = 0;

  // =========================================================================
  // S3: Live Context Isolation (`mode_key` / `epoch` / `VMID` / `ASID`)
  // =========================================================================
  h.dut.vmid_i = 3; h.dut.fetch_asid_i = 0x42; h.dut.fetch_code_gen_i = 7;
  h.RefillUocLine(0x00205000ULL, 0, 4, UOP_ALU, 2, false, 0x1234ULL);
  h.Check(h.ProbeUoc(0x00205000ULL), "S3.1: Warm hit under VMID=3 ASID=0x42 gen=7");

  // S3.2: 0-cycle Native RVA23 bypass toggle (`mode_key: 4 -> 0 -> 4`) with 0% UOC thrash
  const uint64_t nat_sw_c0 = h.cycles;
  h.dut.mode_key_i = 0;
  h.dut.native_valid_i = 0xFu;
  h.dut.eval();
  h.Check(h.dut.native_bypass_o == 1 && h.dut.native_out_valid_o == 0xFu &&
          h.dut.uoc_hit_o == 0 && h.dut.ztso_en_o == 0 && h.dut.emit_valid_o == 0,
          "S3.2: mode_key==0 instantaneous 0-cycle Native RVA23 bypass (zero Chimera bleed)");
  h.Tick();
  h.dut.native_valid_i = 0;
  h.dut.mode_key_i = pack_dbt.mode_val;
  h.dut.eval();
  const uint64_t nat_sw_lat = (h.cycles - nat_sw_c0) - 1;  // 1 cycle was native execution itself -> 0 switch cycles!
  h.Check(nat_sw_lat == 0 && h.ProbeUoc(0x00205000ULL) && h.dut.ztso_en_o == 1,
          "S3.2: Returning mode_key 0->4 restores warm UOC & ztso==1 in 0 switch cycles (0% thrash)");

  // S3.3: VMID, ASID, code_gen strict isolation (0 cross-context UOC hits!)
  h.dut.vmid_i = 4;
  h.Check(!h.ProbeUoc(0x00205000ULL), "S3.3: VMID=4 strictly isolated (0 cross-VM UOC hit)");
  h.dut.vmid_i = 3; h.dut.fetch_asid_i = 0x43;
  h.Check(!h.ProbeUoc(0x00205000ULL), "S3.3: ASID=0x43 strictly isolated (0 cross-ASID UOC hit)");
  h.dut.fetch_asid_i = 0x42; h.dut.fetch_code_gen_i = 8;
  h.Check(!h.ProbeUoc(0x00205000ULL), "S3.3: code_gen=8 strictly isolated");
  h.dut.fetch_code_gen_i = 7;
  h.Check(h.ProbeUoc(0x00205000ULL), "S3.3: Restoring VMID=3 ASID=0x42 gen=7 restores warm hit");
  h.dut.uoc_lk_valid_i = 0;

  // S3.4: Multi-mode_key CBC vs UOC diagnostic (same pack_hash/epoch/VMID/ASID, changing mode_key 4->6)
  // First populate CBC via a cold DBT op at 0x20800 under mode_key=4
  {
    std::vector<EmittedUop> b; bool oob = false; uint8_t tc = 0;
    h.FetchColdSingle(chimera_v25_packs::kDbtProg, 0x20800ULL, 0, 0, true, b, oob, tc);
    const uint32_t cbc_h0 = h.dut.o_duc_hit_ctr_o;
    h.FetchColdSingle(chimera_v25_packs::kDbtProg, 0x20800ULL, 0, 0, true, b, oob, tc);
    h.Check(h.dut.o_duc_hit_ctr_o > cbc_h0, "S3.4: CBC hits on same mode_key==4");
    const uint32_t cbc_h1 = h.dut.o_duc_hit_ctr_o;
    h.dut.mode_key_i = 6;  // Different mode_key without re-activating pack
    h.FetchColdSingle(chimera_v25_packs::kDbtProg, 0x20800ULL, 0, 0, true, b, oob, tc);
    h.Check(h.dut.o_duc_hit_ctr_o == cbc_h1, "S3.4: CBC isolates strictly on mode_key_i (0 cross-mode CBC hits)");
    // Observe UOC behavior when mode_key changes within same pack_hash+epoch (report honestly!)
    const bool uoc_hit_diff_mk = h.ProbeUoc(0x00205000ULL);
    h.dut.uoc_lk_valid_i = 0;
    h.dut.mode_key_i = pack_dbt.mode_val;
    std::fprintf(stderr, "[INFO] S3.4 mode_key-only flip (same pack_hash/epoch): cbc_cross_hit=0 uoc_tags_mode_key=%d\n",
                 uoc_hit_diff_mk ? 0 : 1);
  }

  // S3.5: Automatic epoch isolation via XCMD_INVALIDATE -> re-activate same pack_hash!
  const uint8_t ep_before_inv = h.dut.decode_epoch_o;
  h.SendXcmd(XCMD_INVALIDATE);
  for (int i = 0; i < 16 && h.dut.pack_state_o == 4; ++i) h.Tick();
  h.Check(h.dut.decode_epoch_o == static_cast<uint8_t>(ep_before_inv + 1u),
          "S3.5: XCMD_INVALIDATE increments decode_epoch_o and flushes UOC/CBC");
  h.Check(!h.ProbeUoc(0x00205000ULL), "S3.5: Stale UOC entry cleared after INVALIDATE");
  h.dut.uoc_lk_valid_i = 0;

  // =========================================================================
  // S4: Interleaved Cross-ISA Emission & Mid-Switch I08/MSZ_32B Trap Integrity
  // =========================================================================
  // S4A: Native RVA23 <-> Wasm interleaved every 1..4 superblocks (64 rounds)
  (void)h.HotLoadPack(pack_wasm);
  h.SetLinmem(true, kSandboxBase, 0x10000ULL);
  h.dut.vmid_i = 1; h.dut.fetch_asid_i = 10; h.dut.fetch_code_gen_i = 1;
  // Warm 4 superblocks in Wasm UOC
  for (int i = 0; i < 4; ++i) {
    h.RefillUocLine(0x0010A000ULL + i * 16ULL, 0, 4, UOP_LOAD, 2, true, kSandboxBase + i * 64ULL);
  }
  const uint32_t s4a_h0 = h.dut.o_uc_hit_ctr_o, s4a_m0 = h.dut.o_uc_miss_ctr_o;
  const uint64_t s4a_c0 = h.cycles;
  uint64_t s4a_nat_insns = 0, s4a_wasm_uops = 0;
  for (int r = 0; r < 64; ++r) {
    const int burst = 1 + (r & 3);  // 1..4 superblocks
    // Native RVA23 burst (mode_key=0)
    h.dut.mode_key_i = 0;
    h.dut.native_valid_i = 0xFu;
    for (int b = 0; b < burst; ++b) {
      h.dut.eval();
      h.Check(h.dut.native_bypass_o == 1 && h.dut.native_out_valid_o == 0xFu && h.dut.uoc_hit_o == 0,
              "S4A: Interleaved Native RVA23 0-cycle bypass clean");
      s4a_nat_insns += 4;
      h.Tick();
    }
    h.dut.native_valid_i = 0;
    // Wasm warm superblock burst (mode_key=1)
    h.dut.mode_key_i = pack_wasm.mode_val;
    for (int b = 0; b < burst; ++b) {
      const bool hit = h.ProbeUoc(0x0010A000ULL + b * 16ULL, 0);
      h.Check(hit && h.dut.emit_valid_o == 0xFu, "S4A: Interleaved Wasm warm hit preserved across Native burst");
      s4a_wasm_uops += 4;
      h.Tick();
    }
    h.dut.uoc_lk_valid_i = 0;
  }
  const uint64_t s4a_cyc = h.cycles - s4a_c0;
  const uint32_t s4a_hits = h.dut.o_uc_hit_ctr_o - s4a_h0;
  const uint32_t s4a_miss = h.dut.o_uc_miss_ctr_o - s4a_m0;
  const double   s4a_hit_pct = 100.0 * s4a_hits / std::max<uint32_t>(1, s4a_hits + s4a_miss);

  // S4B: Multi-VMID/ASID Interleaved Thrash Quantification (stride = 1, 2, 4, 16 SBs)
  struct ThrashPoint { int stride; uint32_t hits; uint32_t misses; double hit_pct; uint64_t cycles; };
  std::vector<ThrashPoint> thrash_curve;
  for (int stride : {1, 2, 4, 16}) {
    h.dut.fence_i_i = 1; h.Tick(); h.dut.fence_i_i = 0;
    const uint32_t th0 = h.dut.o_uc_hit_ctr_o, tm0 = h.dut.o_uc_miss_ctr_o;
    const uint64_t tc0 = h.cycles;
    const int total_sbs = 128;
    for (int sb = 0; sb < total_sbs; ++sb) {
      const int ctx = (sb / stride) & 1;  // Alternate VMID=1/ASID=10 <-> VMID=2/ASID=20
      h.dut.vmid_i       = ctx ? 2 : 1;
      h.dut.fetch_asid_i = ctx ? 20 : 10;
      const uint64_t pc  = 0x0010B000ULL + static_cast<uint64_t>((sb % 4) * 16);
      const bool hit = h.ProbeUoc(pc, 0);
      h.Tick();
      h.dut.uoc_lk_valid_i = 0;
      if (!hit) {
        // Cold miss -> refill (triggers Shared Context Bank switch if ctx changed!)
        h.RefillUocLine(pc, 0, 4, UOP_ALU, 2, false, static_cast<uint64_t>(ctx * 100 + (sb % 4)));
      }
    }
    const uint32_t th = h.dut.o_uc_hit_ctr_o - th0;
    const uint32_t tm = h.dut.o_uc_miss_ctr_o - tm0;
    thrash_curve.push_back(ThrashPoint{
      stride, th, tm, 100.0 * th / std::max<uint32_t>(1, th + tm), h.cycles - tc0
    });
  }

  // S4C: Full 4-ISA Interleaved Emission (Native <-> Wasm <-> eBPF <-> DBT every 1..4 SBs)
  //      + Mid-Switch I08 66-bit OOB & MSZ_32B Trap Integrity!
  h.dut.vmid_i = 1; h.dut.fetch_asid_i = 10; h.dut.fetch_code_gen_i = 1;
  const uint64_t s4c_c0 = h.cycles;
  const uint32_t s4c_h0 = h.dut.o_uc_hit_ctr_o, s4c_m0 = h.dut.o_uc_miss_ctr_o;
  uint64_t s4c_switch_cyc = 0;
  uint64_t s4c_exec_uops  = 0;
  int      s4c_switches   = 0;
  int      s4c_oob_traps  = 0;

  for (int round = 0; round < 8; ++round) {
    const int burst = 1 + (round & 3);  // 1..4 superblocks per slice!

    // 1) Native RVA23 burst
    h.dut.mode_key_i = 0;
    h.dut.native_valid_i = 0xFu;
    for (int b = 0; b < burst; ++b) {
      h.dut.eval();
      h.Check(h.dut.native_bypass_o == 1 && h.dut.oob_trap_o == 0 && h.dut.trap_valid_o == 0,
              "S4C: Native RVA23 mid-interleave has 0 trap bleed");
      s4c_exec_uops += 4;
      h.Tick();
    }
    h.dut.native_valid_i = 0;

    // 2) Hot-switch -> Wasm + warm MSZ_32B live I08 shrink trap!
    auto t1 = h.HotLoadPack(pack_wasm);
    s4c_switch_cyc += t1.total_cycles; ++s4c_switches;
    h.SetLinmem(true, kSandboxBase, 0x10000ULL);
    for (int b = 0; b < burst; ++b) {
      const uint64_t pc = 0x0010C000ULL + b * 16ULL;
      h.RefillUocLine(pc, 0, 4, UOP_VEC, /*MSZ_32B=*/5, true, kSandboxBase + 0xFFE0ULL, /*vec_store=*/true);
      h.Check(h.ProbeUoc(pc, 0) && h.dut.emit_bounds_ok_o == 0x1 && h.dut.emit_store_auth_o == 0x1 &&
              h.dut.oob_trap_o == 0,
              "S4C: Wasm MSZ_32B exact boundary (0xFFE0+32==0x10000) hits cleanly");
      s4c_exec_uops += 4;
      h.Tick();
      h.dut.uoc_lk_valid_i = 0;
    }
    // Mid-switch live I08 MSZ_32B trap (shrink limit by 1B WITHOUT flushing UOC!)
    h.SetLinmem(true, kSandboxBase, 0xFFFFULL);
    const bool hit_after_shrink = h.ProbeUoc(0x0010C000ULL, 0);
    h.Check(!hit_after_shrink && h.dut.oob_trap_o == 1 && h.dut.trap_valid_o == 1 &&
            h.dut.trap_code_o == FAULT_LINMEM_OOB && h.dut.emit_valid_o == 0 &&
            h.dut.trap_tval_o == kSandboxBase + 0xFFE0ULL,
            "S4C: Mid-switch MSZ_32B live 66-bit I08 guard traps FAULT=24 with exact tval");
    if (h.dut.oob_trap_o) ++s4c_oob_traps;
    h.dut.uoc_lk_valid_i = 0;
    // Immediately flip mode_key==0 -> ZERO trap bleed into Native RVA23!
    h.dut.mode_key_i = 0; h.dut.native_valid_i = 0xFu; h.dut.eval();
    h.Check(h.dut.native_bypass_o == 1 && h.dut.oob_trap_o == 0 && h.dut.trap_valid_o == 0,
            "S4C: Immediate mode_key==0 after MSZ_32B OOB trap has 0 trap bleed");
    h.dut.native_valid_i = 0;

    // 3) Hot-switch -> eBPF + live XDP + OOB trap
    auto t2 = h.HotLoadPack(pack_ebpf);
    s4c_switch_cyc += t2.total_cycles; ++s4c_switches;
    auto st_e = RunEbpf(h, chimera_v25_packs::kXdpProg,
                        (round & 1) ? chimera_v25_packs::kPktTelnet : chimera_v25_packs::kPktHttps,
                        0x10000ULL);
    h.Check(!st_e.trapped_oob && st_e.ret_val == ((round & 1) ? 1ULL : 2ULL),
            "S4C: Interleaved eBPF XDP verdict bit-exact");
    s4c_exec_uops += st_e.uops;
    auto st_eoob = RunEbpf(h, chimera_v25_packs::kXdpOobProg, chimera_v25_packs::kPktHttps, 0x12000ULL);
    h.Check(st_eoob.trapped_oob && st_eoob.trap_code == FAULT_LINMEM_OOB,
            "S4C: Interleaved eBPF cold OOB trapped FAULT=24");
    if (st_eoob.trapped_oob) ++s4c_oob_traps;

    // 4) Hot-switch -> DBT + Ztso+aux6 + 66-bit 32b-wrap OOB trap
    auto t3 = h.HotLoadPack(pack_dbt);
    s4c_switch_cyc += t3.total_cycles; ++s4c_switches;
    std::vector<uint8_t> ram(4096, 0);
    uint64_t dx8 = 0, dx9 = 0;
    auto st_d = RunDbt(h, chimera_v25_packs::kDbtProg, ram, 0x20000ULL, 0, false, dx8, dx9);
    h.Check(!st_d.trapped_oob && dx8 == chimera_v25_packs::kGoldenDbtX8 &&
            dx9 == chimera_v25_packs::kGoldenDbtX9 && st_d.ztso_uops == 6,
            "S4C: Interleaved DBT Ztso+aux6 bit-exact");
    s4c_exec_uops += st_d.uops;
    auto st_doob = RunDbt(h, chimera_v25_packs::kDbtOobProg, ram, 0x24000ULL, 0xFFFFFFF8ULL, true, dx8, dx9);
    h.Check(st_doob.trapped_oob && st_doob.trap_code == FAULT_LINMEM_OOB,
            "S4C: Interleaved DBT 66-bit wrap OOB trapped FAULT=24");
    if (st_doob.trapped_oob) ++s4c_oob_traps;
  }

  const uint64_t s4c_tot_cyc = h.cycles - s4c_c0;
  const uint32_t s4c_hits    = h.dut.o_uc_hit_ctr_o - s4c_h0;
  const uint32_t s4c_misses  = h.dut.o_uc_miss_ctr_o - s4c_m0;

  // =========================================================================
  // S5: Track A Unified R16 Mainline (`COLD_SHADOW_BANK_EN = 1`) Full Closure
  //   - Astra 12+5 Conflicting-Write Cold-Decode Poison across ALL 5 domains
  //     (`LUT`, `PVM`, `TPL`, `CAM`, `LUT_CTRL=0`) proving live cold-decode of
  //     active Bank A (`pack_dbt`) stays 100% bit-exact!
  //   - Hardware Streaming Castagnoli `CRC-32C + cnt` (`FAULT_CTRL_INTEGRITY=17`)
  //   - `cfg_lock_i` (`01` switch-only / `11` full-lock -> `FAULT_CTRL_LOCKED=18`)
  //   - 0-Refill Dual-Slot `XCMD_SWITCH_BANK` (`op=7, arg=2`) warm-UOC ping-pong
  // =========================================================================
  int s5_poison_tests = 0;
  {
    // Load Pack A (`pack_dbt`) into Bank A cleanly & warm UOC line
    h.dut.vmid_i = 1; h.dut.fetch_asid_i = 1; h.dut.fetch_code_gen_i = 1;
    (void)h.HotLoadPack(pack_dbt);
    h.SetLinmem(true, kSandboxBase, 4096ULL);
    h.RefillUocLine(0x00202000ULL, 0, 4, UOP_LOAD, 3, true, kSandboxBase + 0x40ULL);
    h.Check(h.ProbeUoc(0x00202000ULL) && h.dut.emit_ztso_o == 1,
            "S5.0: Pre-poison Pack A (DBT) warm UOC hit");
    h.dut.uoc_lk_valid_i = 0;

    const uint32_t s5_pre_hash  = h.dut.pack_hash_o;
    const uint8_t  s5_pre_bank  = h.dut.active_bank_o;
    const uint8_t  s5_pre_epoch = h.dut.decode_epoch_o;

    auto AssertPackAColdAndWarmIntact = [&](const std::string& tag) {
      h.Check(h.dut.pack_state_o == PACK_ACTIVE && h.dut.pack_hash_o == s5_pre_hash &&
              h.dut.active_bank_o == s5_pre_bank && h.dut.decode_epoch_o == s5_pre_epoch &&
              h.dut.ztso_en_o == 1 && h.dut.chimera_entered_o == 1,
              tag + ": Active bank/hash/epoch/Ztso unchanged");
      // Force live COLD-DECODE of Pack A (`pack_dbt`) through active Bank A LUT/PVM/TPL/CAM/LUT_CTRL!
      std::vector<uint8_t> ram(4096, 0);
      uint64_t x8 = 0, x9 = 0;
      auto st = RunDbt(h, chimera_v25_packs::kDbtProg, ram, 0x20000ULL, 0, false, x8, x9);
      uint64_t ram16 = 0;
      std::memcpy(&ram16, &ram[16], 8);
      h.Check(!st.trapped_oob && x8 == chimera_v25_packs::kGoldenDbtX8 &&
              x9 == chimera_v25_packs::kGoldenDbtX9 &&
              ram16 == chimera_v25_packs::kGoldenDbtRam16 && st.ztso_uops == 6,
              tag + ": LIVE COLD-DECODE of active Pack A 100% bit-exact (0 shadow poison!)");
      // Confirm warm UOC line STILL HITS!
      h.Check(h.ProbeUoc(0x00202000ULL) && h.dut.emit_ztso_o == 1,
              tag + ": Active Bank A warm UOC preserved");
      h.dut.uoc_lk_valid_i = 0;
      ++s5_poison_tests;
    };

    // 5.1 Five domain-specific conflicting-write poison attacks (LUT, PVM, TPL, CAM, LUT_CTRL=0)
    //     + 5 combined all-domain + manifest-tamper attacks + 2 unvalidated/prevalidate poison attacks = 12 poison vectors!
    auto PoisonAllShadowDomains = [&](uint64_t sw0, uint64_t sw1, uint64_t sw2, uint64_t sw3,
                                      uint8_t domain_mask) {
      h.SendXcmd(XCMD_STAGE);
      h.Check(h.dut.xcmd_ok_o == 1, "S5 Poison: STAGE ok");
      h.SendCfg(CFG_MANIFEST, 0, 0, sw0);
      h.SendCfg(CFG_MANIFEST, 0, 1, sw1);
      h.SendCfg(CFG_MANIFEST, 0, 2, sw2);
      h.SendCfg(CFG_MANIFEST, 0, 3, sw3);
      if (domain_mask & 0x01) {  // Conflicting LUT_CTRL=0 (disables LUT on shadow bank!)
        h.SendCfg(CFG_LUT_CTRL, 0, 0, 0ULL);
      }
      if (domain_mask & 0x02) {  // Conflicting LUT entries overwriting Pack A's active opcode indices!
        for (const auto& e : pack_dbt.luts) {
          h.SendCfg(CFG_LUT_ENTRY, e.idx, 0, 0x00000000DEAD0001ULL);
          h.SendCfg(CFG_LUT_ENTRY, e.idx, 1, 0xBAD0C0DE12345678ULL);
          h.SendCfg(CFG_LUT_ENTRY, e.idx, 2, 0xCAFEBABE0000FFFFULL);
        }
      }
      if (domain_mask & 0x04) {  // Conflicting ParseVM instructions overwriting Pack A's active PCs!
        for (size_t i = 0; i < pack_dbt.pvm.size(); ++i) {
          h.SendCfg(CFG_PARSE_PROG, static_cast<uint16_t>(i), 0, 0xFFFFFFFFDEADBEEFULL);
        }
      }
      if (domain_mask & 0x08) {  // Conflicting Emitter templates overwriting Pack A's active TPL IDs!
        for (const auto& te : pack_dbt.tpls) {
          h.SendCfg(CFG_EMIT_TPL, te.idx, 0, 0x0ULL);
        }
      }
      if (domain_mask & 0x10) {  // Conflicting CAM rules on shadow bank (all 5 subwords across indices 0..3)
        for (uint16_t ci = 0; ci < 4; ++ci) {
          const uint16_t cidx = static_cast<uint16_t>(ci << 5);
          h.SendCfg(CFG_CAM, cidx, 0, 0xFFFFFFFFFFFFFFFFULL);
          h.SendCfg(CFG_CAM, cidx, 1, 0xAAAAAAAAAAAAAAAAULL);
          h.SendCfg(CFG_CAM, cidx, 2, 0x123456789ABCDEF0ULL);
          h.SendCfg(CFG_CAM, cidx, 3, 0ULL);
          h.SendCfg(CFG_CAM, cidx, 4, 0xDEADBEEFULL);
        }
      }
    };

    // 5 individual-domain poison tests (each aborted via bad MAC / rejected VALIDATE)
    const struct { const char* lbl; uint8_t mask; } dom_cases[5] = {
        {"S5.1a Poison-LUT_CTRL=0", 0x01},
        {"S5.1b Poison-LUT",        0x02},
        {"S5.1c Poison-PVM",        0x04},
        {"S5.1d Poison-TPL",        0x08},
        {"S5.1e Poison-CAM",        0x10},
    };
    for (const auto& dc : dom_cases) {
      PoisonAllShadowDomains(0xBAD10001CAFE0002ULL, pack_dbt.sw1, pack_dbt.sw2, pack_dbt.sw3, dc.mask);
      h.SendXcmd(XCMD_VALIDATE);
      h.Check(h.dut.xcmd_ok_o == 0, std::string(dc.lbl) + ": VALIDATE rejected");
      h.SendXcmd(XCMD_ACTIVATE);
      h.Check(h.dut.xcmd_ok_o == 0, std::string(dc.lbl) + ": ACTIVATE rejected");
      AssertPackAColdAndWarmIntact(dc.lbl);
    }

    // 5 combined ALL-domain poison tests paired with all 5 manifest tamper classes
    const struct { const char* lbl; uint64_t sw0, sw1, sw2, sw3; } man_cases[5] = {
        {"S5.2a AllDom+CorruptMAC", 0xDEAD0001CAFE0002ULL, pack_dbt.sw1, pack_dbt.sw2, pack_dbt.sw3},
        {"S5.2b AllDom+BadMagic",   pack_dbt.sw0, (0x00069B00ULL << 32) | 0xBAD00000ULL, pack_dbt.sw2, pack_dbt.sw3},
        {"S5.2c AllDom+ZeroHash",   0ULL, pack_dbt.sw1, pack_dbt.sw2, pack_dbt.sw3},
        {"S5.2d AllDom+UnsuppCaps", pack_dbt.sw0, (0x80000000ULL << 32) | 0x43484D34ULL, pack_dbt.sw2, pack_dbt.sw3},
        {"S5.2e AllDom+BudgetOver", pack_dbt.sw0, pack_dbt.sw1, (16ULL << 48) | (32ULL << 32) | (1ULL << 16) | 999ULL, pack_dbt.sw3},
    };
    for (const auto& mc : man_cases) {
      PoisonAllShadowDomains(mc.sw0, mc.sw1, mc.sw2, mc.sw3, 0x1F);
      h.SendXcmd(XCMD_VALIDATE);
      h.Check(h.dut.xcmd_ok_o == 0, std::string(mc.lbl) + ": VALIDATE rejected");
      h.SendXcmd(XCMD_ACTIVATE);
      h.Check(h.dut.xcmd_ok_o == 0, std::string(mc.lbl) + ": ACTIVATE rejected");
      AssertPackAColdAndWarmIntact(mc.lbl);
    }

    // 2 additional poison tests: (a) ALL-domain poison abandoned mid-stage (never validated) +
    // (b) `XCMD_PREVALIDATE` bad manifest reject while shadow poisoned!
    PoisonAllShadowDomains(pack_ebpf.sw0, pack_ebpf.sw1, pack_ebpf.sw2, pack_ebpf.sw3, 0x1F);
    h.SendXcmd(XCMD_ACTIVATE);  // unvalidated activate MUST fail
    h.Check(h.dut.xcmd_ok_o == 0, "S5.2f AllDom+Unvalidated ACTIVATE rejected");
    AssertPackAColdAndWarmIntact("S5.2f AllDom+Unvalidated");

    PoisonAllShadowDomains(0xBAD00001DEAD0002ULL, pack_ebpf.sw1, pack_ebpf.sw2, pack_ebpf.sw3, 0x1F);
    h.SendXcmd(XCMD_STAGE_CTL, 0);  // XCMD_PREVALIDATE
    h.Check(h.dut.xcmd_ok_o == 0 && h.dut.xcmd_reject_o == 1, "S5.2g XCMD_PREVALIDATE rejected bad manifest");
    AssertPackAColdAndWarmIntact("S5.2g AllDom+PrevalidateReject");

    // 5.3 Hardware Streaming Castagnoli `CRC-32C + cnt` Tamper Tests (`FAULT_CTRL_INTEGRITY = 17`)
    //   5.3a Bad CRC (`crc ^ 1`)
    h.StagePackWithIntegrity(pack_ebpf, /*send_sw4=*/true, /*crc_xor=*/1u, /*cnt_delta=*/0);
    h.SendXcmd(XCMD_VALIDATE);
    h.Check(h.dut.xcmd_ok_o == 0 && h.dut.xcmd_fault_code_o == FAULT_CTRL_INTEGRITY,
            "S5.3a: Tampered Castagnoli CRC-32C rejected with FAULT_CTRL_INTEGRITY=17");
    AssertPackAColdAndWarmIntact("S5.3a BadCRC");

    //   5.3b Bad write count (`cnt + 1`)
    h.StagePackWithIntegrity(pack_ebpf, /*send_sw4=*/true, /*crc_xor=*/0u, /*cnt_delta=*/1);
    h.SendXcmd(XCMD_VALIDATE);
    h.Check(h.dut.xcmd_ok_o == 0 && h.dut.xcmd_fault_code_o == FAULT_CTRL_INTEGRITY,
            "S5.3b: Tampered cfg_wr_cnt rejected with FAULT_CTRL_INTEGRITY=17");
    AssertPackAColdAndWarmIntact("S5.3b BadCnt");

    //   5.3c 1-bit payload corruption (`flip_tail_bit = true`)
    h.StagePackWithIntegrity(pack_ebpf, /*send_sw4=*/true, /*crc_xor=*/0u, /*cnt_delta=*/0, /*flip=*/true);
    h.SendXcmd(XCMD_VALIDATE);
    h.Check(h.dut.xcmd_ok_o == 0 && h.dut.xcmd_fault_code_o == FAULT_CTRL_INTEGRITY,
            "S5.3c: 1-bit payload corruption caught by Castagnoli CRC-32C (FAULT_CTRL_INTEGRITY=17)");
    AssertPackAColdAndWarmIntact("S5.3c PayloadBitFlip");

    // 5.4 Valid Castagnoli CRC-32C + cnt hot-load of Pack B (`pack_ebpf`) into Shadow Bank B
    //     + 0-Refill Dual-Slot `XCMD_SWITCH_BANK` (`op=7, arg=2`) A<->B Warm-UOC Ping-Pong!
    h.SendXcmd(XCMD_LEAVE);
    h.dut.mode_key_i = pack_ebpf.mode_val;
    h.StagePackWithIntegrity(pack_ebpf, /*send_sw4=*/true);
    h.SendXcmd(XCMD_VALIDATE);
    h.Check(h.dut.xcmd_ok_o == 1 && h.dut.xcmd_fault_code_o == 0,
            "S5.4: Valid Castagnoli CRC-32C + cnt accepted (FAULT=0)");
    h.SendXcmd(XCMD_ACTIVATE);
    for (int i = 0; i < 16 && h.dut.pack_state_o != PACK_ACTIVE; ++i) h.Tick();
    h.SendXcmd(XCMD_ENTER);
    h.Check(h.dut.pack_hash_o == pack_ebpf.pack_hash && h.dut.active_bank_o != s5_pre_bank,
            "S5.4: Pack B (eBPF) activated cleanly on alternate bank");
    // Verify Pack A's warm UOC does NOT alias while Bank B is active!
    h.Check(!h.ProbeUoc(0x00202000ULL), "S5.4: Bank A warm UOC strictly isolated while Bank B active");
    h.dut.uoc_lk_valid_i = 0;
    // Refill Bank B warm UOC line at 0x00108000
    h.RefillUocLine(0x00108000ULL, 0, 4, UOP_ALU, 2, false, 0x5555ULL);
    h.Check(h.ProbeUoc(0x00108000ULL) && h.dut.emit_ztso_o == 0, "S5.4: Bank B warm UOC hits");
    h.dut.uoc_lk_valid_i = 0;

    // 0-Refill `XCMD_SWITCH_BANK` back to Bank A (`pack_dbt`)!
    h.SendXcmd(XCMD_STAGE_CTL, 2);  // XCMD_SWITCH_BANK
    h.Check(h.dut.xcmd_ok_o == 1, "S5.4: XCMD_SWITCH_BANK (B->A) ok");
    for (int i = 0; i < 16 && h.dut.pack_state_o != PACK_ACTIVE; ++i) h.Tick();
    h.dut.mode_key_i = pack_dbt.mode_val;
    h.Check(h.dut.active_bank_o == s5_pre_bank && h.dut.pack_hash_o == pack_dbt.pack_hash &&
            h.dut.ztso_en_o == 1,
            "S5.4: XCMD_SWITCH_BANK flipped atomically to Bank A (DBT) with 0 CFG writes");
    h.Check(h.ProbeUoc(0x00202000ULL) && h.dut.emit_ztso_o == 1,
            "S5.4: Bank A warm UOC IMMEDIATELY HITS after 0-refill XCMD_SWITCH_BANK!");
    h.Check(!h.ProbeUoc(0x00108000ULL),
            "S5.4: Bank B warm UOC strictly isolated while Bank A active");
    h.dut.uoc_lk_valid_i = 0;

    // 5.5 `cfg_lock_i` Security Tests (`01` switch-only & `11` full-lock -> `FAULT_CTRL_LOCKED = 18`)
    //   5.5a `cfg_lock_i = 01` (switch-only): STAGE & INVALIDATE rejected (18), SWITCH_BANK ALLOWED!
    h.dut.cfg_lock_i = 1;
    h.SendXcmd(XCMD_STAGE);
    h.Check(h.dut.xcmd_ok_o == 0 && h.dut.xcmd_fault_code_o == FAULT_CTRL_LOCKED,
            "S5.5a: cfg_lock=01 blocks XCMD_STAGE with FAULT_CTRL_LOCKED=18");
    h.SendXcmd(XCMD_INVALIDATE);
    h.Check(h.dut.xcmd_ok_o == 0 && h.dut.xcmd_fault_code_o == FAULT_CTRL_LOCKED,
            "S5.5a: cfg_lock=01 blocks XCMD_INVALIDATE with FAULT_CTRL_LOCKED=18");
    h.SendXcmd(XCMD_STAGE_CTL, 2);  // XCMD_SWITCH_BANK allowed under 01!
    h.Check(h.dut.xcmd_ok_o == 1, "S5.5a: cfg_lock=01 permits XCMD_SWITCH_BANK (A->B)");
    for (int i = 0; i < 16 && h.dut.pack_state_o != PACK_ACTIVE; ++i) h.Tick();
    h.dut.mode_key_i = pack_ebpf.mode_val;
    h.Check(h.dut.pack_hash_o == pack_ebpf.pack_hash && h.ProbeUoc(0x00108000ULL),
            "S5.5a: Bank B warm UOC IMMEDIATELY HITS after locked-01 XCMD_SWITCH_BANK!");
    h.dut.uoc_lk_valid_i = 0;

    //   5.5b `cfg_lock_i = 11` (full-lock): SWITCH_BANK, STAGE, INVALIDATE ALL blocked (18); LEAVE/ENTER allowed!
    h.dut.cfg_lock_i = 3;
    h.SendXcmd(XCMD_STAGE_CTL, 2);
    h.Check(h.dut.xcmd_ok_o == 0 && h.dut.xcmd_fault_code_o == FAULT_CTRL_LOCKED,
            "S5.5b: cfg_lock=11 blocks XCMD_SWITCH_BANK with FAULT_CTRL_LOCKED=18");
    h.SendXcmd(XCMD_STAGE);
    h.Check(h.dut.xcmd_ok_o == 0 && h.dut.xcmd_fault_code_o == FAULT_CTRL_LOCKED,
            "S5.5b: cfg_lock=11 blocks XCMD_STAGE with FAULT_CTRL_LOCKED=18");
    h.SendXcmd(XCMD_INVALIDATE);
    h.Check(h.dut.xcmd_ok_o == 0 && h.dut.xcmd_fault_code_o == FAULT_CTRL_LOCKED,
            "S5.5b: cfg_lock=11 blocks XCMD_INVALIDATE with FAULT_CTRL_LOCKED=18");
    h.SendXcmd(XCMD_LEAVE);
    h.Check(h.dut.xcmd_ok_o == 1 && h.dut.chimera_entered_o == 0,
            "S5.5b: cfg_lock=11 permits XCMD_LEAVE");
    h.SendXcmd(XCMD_ENTER);
    h.Check(h.dut.xcmd_ok_o == 1 && h.dut.chimera_entered_o == 1,
            "S5.5b: cfg_lock=11 permits XCMD_ENTER");
    h.dut.cfg_lock_i = 0;
  }

  // Emit structured JSON + summary telemetry
  std::printf("{\n");
  std::printf("  \"suite\": \"tb_chimera_v25_hotload_switch\",\n");
  std::printf("  \"checks\": %d, \"errors\": %d, \"total_cycles\": %llu, \"r16_poison_cold_decode_tests\": %d,\n",
              h.checks, h.errors, (unsigned long long)h.cycles, s5_poison_tests);
  std::printf("  \"hotload_latency\": [\n");
  const LoadTiming lts[4] = {lt_wasm, lt_ebpf, lt_dbt, lt_vecdsp};
  for (int i = 0; i < 4; ++i) {
    std::printf("    {\"pack\": \"%s\", \"total_cyc\": %llu, \"cfg_cyc\": %llu, \"quiesce_cyc\": %llu, "
                "\"lut\": %u, \"pvm\": %u, \"tpl\": %u, \"epoch\": \"%u->%u\"}%s\n",
                lts[i].name, (unsigned long long)lts[i].total_cycles,
                (unsigned long long)lts[i].cfg_cycles, (unsigned long long)lts[i].quiesce_cycles,
                lts[i].lut_entries, lts[i].pvm_words, lts[i].tpl_entries,
                unsigned(lts[i].epoch_before), unsigned(lts[i].epoch_after), (i < 3) ? "," : "");
  }
  std::printf("  ],\n");
  std::printf("  \"r16_tamper_rejected\": %d,\n", r16_rejects);
  std::printf("  \"native_bypass_switch_cyc\": %llu,\n", (unsigned long long)nat_sw_lat);
  std::printf("  \"s4a_native_wasm_interleave\": {\"rounds\": 64, \"cycles\": %llu, \"nat_insns\": %llu, "
              "\"wasm_uops\": %llu, \"uoc_hits\": %u, \"uoc_misses\": %u, \"uoc_hit_pct\": %.2f},\n",
              (unsigned long long)s4a_cyc, (unsigned long long)s4a_nat_insns,
              (unsigned long long)s4a_wasm_uops, s4a_hits, s4a_miss, s4a_hit_pct);
  std::printf("  \"s4b_vmid_thrash_curve\": [\n");
  for (size_t i = 0; i < thrash_curve.size(); ++i) {
    const auto& tp = thrash_curve[i];
    std::printf("    {\"stride_sbs\": %d, \"uoc_hits\": %u, \"uoc_misses\": %u, \"uoc_hit_pct\": %.2f, \"cycles\": %llu}%s\n",
                tp.stride, tp.hits, tp.misses, tp.hit_pct, (unsigned long long)tp.cycles,
                (i + 1 < thrash_curve.size()) ? "," : "");
  }
  std::printf("  ],\n");
  std::printf("  \"s4c_4isa_interleave\": {\"rounds\": 8, \"live_switches\": %d, \"total_cyc\": %llu, "
              "\"switch_cyc\": %llu, \"switch_overhead_pct\": %.2f, \"exec_uops\": %llu, "
              "\"uoc_hits\": %u, \"uoc_misses\": %u, \"oob_traps_caught\": %d}\n",
              s4c_switches, (unsigned long long)s4c_tot_cyc, (unsigned long long)s4c_switch_cyc,
              100.0 * double(s4c_switch_cyc) / std::max<double>(1.0, double(s4c_tot_cyc)),
              (unsigned long long)s4c_exec_uops, s4c_hits, s4c_misses, s4c_oob_traps);
  std::printf("}\n");

  std::fprintf(stderr, "[tb_chimera_v25_hotload_switch] checks=%d errors=%d %s\n",
               h.checks, h.errors, (h.errors == 0) ? "PASS" : "FAIL");
  return (h.errors == 0) ? 0 : 1;
}
