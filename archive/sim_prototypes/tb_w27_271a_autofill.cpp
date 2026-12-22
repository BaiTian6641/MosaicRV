// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w27_271a_autofill.cpp -- Wave 27 Phase 27.1A [P0-CHIM-W8-01] Suite
//
// End-to-end LIVE Verilator verification of `mosaic_chimera_v25_fe` +
// `mosaic_chimera_v2_fe` + `mosaic_chimera_uop_cache` at BOTH `EMIT_W=4` AND
// `EMIT_W=8` (and `SYNC_UOC_RD=0/1`, `COLD_EMIT_W=2/4`):
//   T1: Exhaustive `N = 0..EMIT_W` valid uops (explicitly covering slots 5..8
//       at EMIT_W=8!): cold vs hot bit-exact equivalence across EVERY lane
//       (`valid`, `class`, `rd`, `rs1`, `rs2`, `op`, `use_imm`, `imm`,
//       `macro_first`, `macro_last`, `guest_bytes`).
//   T2: Multi-beat AtomicMacro spanning beats & crossing slot 4 (`lanes 2..5`
//       at W8, `lanes 1..3` at W4) -> preserved bit-exact in UOC!
//   T3: Overflow checkpoint salvage (e.g. 5-uop prefix + 4-uop macro = 9 > 8
//       at W8, or 2-uop prefix + 3-uop macro = 5 > 4 at W4) -> salvages exact
//       prefix cleanly with zero corrupt tail!
//   T4: Branch cut at low AND high slots (lane 1, lane 5, lane 7 at W8) with
//       younger fallthrough op in same fetch -> superblock cuts strictly at
//       branch lane, `uoc_tail_kind_o == 1`, exact `uoc_branch_tgt_pc_o`!
//   T5: Faults & `UOP_SYSTEM` & NX (`fetch_exec_perm_ok_i == 0`):
//       - `UOP_SYSTEM` at lane 0 never cached; after prefix salvages prefix only.
//       - `TPL_TRAP` raises `trap_valid_o=1` and aborts auto-fill cleanly.
//       - `fetch_exec_perm_ok_i=0` never commits NX page to UOC.
//   T6: Backpressure (`out_ready_i=0`) & flush (`flush_i=1`) mid-accumulation
//       -> clean abort/resume, zero corrupt UOC entries, full `EMIT_W`-uop
//       superblock succeeds right after!
// ============================================================================

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <type_traits>
#include <vector>

#include "verilated.h"
#include "Vmosaic_chimera_v25_fe.h"

#ifndef TEST_EMIT_W
#define TEST_EMIT_W 8
#endif
#ifndef TEST_SYNC_UOC_RD
#define TEST_SYNC_UOC_RD 0
#endif

namespace {

constexpr uint32_t kHwCapsFull = 0x000FFF00u | 0xFFu;
constexpr uint64_t kLinmemBase = 0x80000000ULL;

template <typename T>
uint64_t GetF(const T& v, uint32_t lsb, uint32_t w) {
  if constexpr (std::is_integral_v<T>) {
    const uint64_t m = (w == 64u) ? ~0ULL : ((1ULL << w) - 1ULL);
    return (static_cast<uint64_t>(v) >> lsb) & m;
  } else {
    uint64_t out = 0;
    for (uint32_t i = 0; i < w; ++i) {
      const uint32_t b = lsb + i;
      if ((v[b >> 5] >> (b & 31u)) & 1u) out |= (1ULL << i);
    }
    return out;
  }
}

template <typename T>
void ZeroBus(T& v) {
  if constexpr (std::is_integral_v<T>) {
    v = 0;
  } else {
    for (size_t i = 0; i < sizeof(v) / sizeof(v[0]); ++i) v[i] = 0;
  }
}

struct UopRec {
  uint8_t  cls;
  uint8_t  rd;
  uint8_t  rs1;
  uint8_t  rs2;
  uint8_t  op;
  uint8_t  use_imm;
  uint64_t imm;
  uint8_t  mf;
  uint8_t  ml;
  bool operator==(const UopRec& o) const {
    return cls == o.cls && rd == o.rd && rs1 == o.rs1 && rs2 == o.rs2 &&
           op == o.op && use_imm == o.use_imm && imm == o.imm &&
           mf == o.mf && ml == o.ml;
  }
};

struct Harness {
  Vmosaic_chimera_v25_fe dut;
  int pass = 0;
  int fail = 0;

  void Check(bool cond, const std::string& msg) {
    if (cond) {
      ++pass;
      std::printf("  [PASS] %s\n", msg.c_str());
    } else {
      ++fail;
      std::printf("  [FAIL] %s\n", msg.c_str());
    }
  }

  void Tick() {
    dut.clk_i = 0; dut.eval();
    dut.clk_i = 1; dut.eval();
    dut.clk_i = 0; dut.eval();
  }

  void Reset() {
    dut.clk_i = 0; dut.rst_n_i = 0; dut.mode_key_i = 0; dut.vmid_i = 0;
    dut.hw_caps_i = kHwCapsFull; dut.flush_i = 0; dut.out_ready_i = 1;
    dut.native_valid_i = 0;
    ZeroBus(dut.native_pc_i);
    ZeroBus(dut.native_insn_i);
    dut.cfg_valid_i = 0; dut.cfg_op_i = 0; dut.cfg_idx_i = 0; dut.cfg_subword_i = 0; dut.cfg_data_i = 0;
    dut.xcmd_valid_i = 0; dut.xcmd_op_i = 0; dut.xcmd_arg_i = 0;
    dut.linmem_cfg_we_i = 0; dut.linmem_cfg_en_i = 0; dut.linmem_base_i = 0; dut.linmem_limit_i = 0;
    dut.fence_i_i = 0; dut.uoc_inv_all_i = 0; dut.coh_inv_valid_i = 0; dut.coh_inv_addr_i = 0;
    dut.ckpt_save_i = 0; dut.ckpt_save_id_i = 0; dut.arch_commit_i = 0;
    dut.rollback_valid_i = 0; dut.rollback_to_arch_i = 0; dut.rollback_ckpt_id_i = 0;
    dut.fetch_valid_i = 0; dut.fetch_pc_i = 0; dut.fetch_valid_bytes_i = 0;
    ZeroBus(dut.fetch_bytes_i);
    dut.fetch_asid_i = 1; dut.fetch_phys_page_i = 0x100; dut.fetch_code_gen_i = 1;
    dut.fetch_exec_perm_ok_i = 1; dut.fetch_bundle_flush_i = 0; dut.fetch_linmem_addr_i = 0;
    dut.cstack_cmd_valid_i = 0; dut.cstack_cmd_op_i = 0; dut.cstack_cmd_depth_i = 0;
    dut.cstack_cmd_cond_i = 0; dut.cstack_cmd_taken_i = 0; dut.cstack_cmd_arity_i = 0;
    dut.cstack_cmd_cont_pc_i = 0; dut.cstack_cmd_end_pc_i = 0;
    dut.uoc_en_i = 1; dut.uoc_lk_valid_i = 0; dut.uoc_lk_pc_i = 0; dut.uoc_lk_sp_i = 0;
    dut.uoc_rf_valid_i = 0; dut.uoc_rf_pc_i = 0; dut.uoc_rf_sp_entry_i = 0; dut.uoc_rf_sp_exit_i = 0;
    dut.uoc_rf_guest_bytes_i = 0; dut.uoc_rf_guest_ops_i = 0; dut.uoc_rf_tail_kind_i = 0;
    dut.uoc_rf_branch_tgt_pc_i = 0; dut.uoc_rf_uop_valid_i = 0;
    ZeroBus(dut.uoc_rf_uop_cls_i); ZeroBus(dut.uoc_rf_uop_dom_i);
    ZeroBus(dut.uoc_rf_uop_rd_i);  ZeroBus(dut.uoc_rf_uop_rs1_i);
    ZeroBus(dut.uoc_rf_uop_rs2_i); ZeroBus(dut.uoc_rf_uop_rs3_i);
    ZeroBus(dut.uoc_rf_uop_op_i);  ZeroBus(dut.uoc_rf_uop_msz_i);
    ZeroBus(dut.uoc_rf_uop_aux_i);
    dut.uoc_rf_uop_use_imm_i = 0; dut.uoc_rf_uop_is_amo_i = 0;
    dut.uoc_rf_uop_amo_aq_i = 0;  dut.uoc_rf_uop_amo_rl_i = 0;
    dut.uoc_rf_uop_is_linmem_i = 0; dut.uoc_rf_uop_flag0_i = 0;
    dut.uoc_rf_uop_flag1_i = 0;   dut.uoc_rf_uop_ztso_i = 0;
    dut.uoc_rf_uop_wr_aux6_i = 0; dut.uoc_rf_uop_rd_aux6_i = 0;
    dut.uoc_rf_uop_ext_alu_i = 0; dut.uoc_rf_uop_store_auth_i = 0;
    dut.uoc_rf_uop_macro_cont_prev_i = 0; dut.uoc_rf_uop_macro_cont_next_i = 0;
    ZeroBus(dut.uoc_rf_uop_imm_i);
    dut.uoc_canon_rat_en_i = 0; dut.uoc_lk_canon_rat_ok_i = 1; dut.uoc_rf_canon_rat_i = 1;
    dut.uoc_rf_trace_has_br0_i = 0; dut.uoc_rf_trace_br0_slot_i = 0;
    dut.uoc_rf_trace_br0_pred_taken_i = 0; dut.uoc_rf_trace_br0_alt_pc_i = 0;
    dut.uoc_rf_trace_br0_alt_sp_i = 0;
    dut.uoc_auto_rf_en_i = 1; dut.addr_mem_fuse_en_i = 0;
    dut.native_uoc_en_i = 0; dut.sys_intercept_mask_i = 0;
    dut.uoc_way_lock_mask_i = 0;
    dut.nat_af_valid_i = 0; dut.nat_af_pc_i = 0;
    dut.nat_af_bytes_i = 16; dut.nat_af_ops_i = 4;
    dut.nat_af_uop_valid_i = 0;
    ZeroBus(dut.nat_af_uop_cls_i); ZeroBus(dut.nat_af_uop_rd_i);
    ZeroBus(dut.nat_af_uop_rs1_i); ZeroBus(dut.nat_af_uop_rs2_i);
    ZeroBus(dut.nat_af_uop_op_i);  ZeroBus(dut.nat_af_uop_msz_i);
    ZeroBus(dut.nat_af_uop_aux_i); dut.nat_af_uop_use_imm_i = 0;
    ZeroBus(dut.nat_af_uop_imm_i);
    ZeroBus(dut.uoc_rf_uop_guest_len_i);
    dut.guest_meta_pack_en_i = 0;
    dut.omni_cfg_i = 0; dut.vreg_base_pa_i = 0; dut.uoc_lk_hold_i = 0;
    dut.uoc_auto_rf_sp0_only_i = 0; dut.uoc_lk_ustate_i = 0;
    dut.uoc_lk_ustate_ovr_i = 0; dut.uoc_lk_sp_ovr_i = 0;
    dut.ext_state_sync_we_i = 0; dut.ext_sp_sync_wdata_i = 0;
    dut.ext_ustate_sync_wdata_i = 0; dut.af_hold_open_i = 0;
    dut.uoc_s2_squash_i = 0; dut.uoc_rf_ustate_i = 0; dut.uoc_rf_ustate_exit_i = 0;
    dut.cfg_lock_i = 0;
    dut.call_push_i = 0; dut.call_pop_i = 0; dut.call_ret_pc_i = 0; dut.call_caller_sp_i = 0;
    for (int i = 0; i < 4; ++i) Tick();
    dut.rst_n_i = 1;
    Tick();
    // Re-apply non-zero defaulted input ports AFTER first eval() (Verilator runs
    // SV default port initializers during first eval's _eval_initial!)
    dut.uoc_auto_rf_en_i = 1;
    dut.uoc_lk_canon_rat_ok_i = 1;
    dut.uoc_rf_canon_rat_i = 1;
  }

  void Cfg(uint8_t op, uint16_t idx, uint8_t sw, uint64_t d) {
    dut.cfg_valid_i = 1; dut.cfg_op_i = op; dut.cfg_idx_i = idx;
    dut.cfg_subword_i = sw; dut.cfg_data_i = d;
    Tick();
    dut.cfg_valid_i = 0;
  }

  void Xcmd(uint8_t op) {
    dut.xcmd_valid_i = 1; dut.xcmd_op_i = op;
    Tick();
    dut.xcmd_valid_i = 0;
  }

  static uint64_t PackTpl(uint64_t kind, uint64_t dom, uint64_t pop, uint64_t push,
                          uint64_t mcont, uint64_t use_imm, uint64_t op,
                          uint64_t flag0 = 0, uint64_t is_sys = 0, uint64_t imm32 = 0) {
    return (kind & 0xFu) | ((dom & 3u) << 4) | ((pop & 3u) << 6) | ((push & 1u) << 8) |
           ((mcont & 1u) << 9) | ((use_imm & 1u) << 10) | ((flag0 & 1u) << 14) |
           ((op & 0x3Fu) << 16) | ((is_sys & 1u) << 27) | ((imm32 & 0xFFFFFFFFULL) << 32);
  }

  static uint64_t Desc16(uint32_t off, uint32_t wid, uint32_t tgt, uint32_t sext = 0) {
    return (off & 0x3Fu) | ((wid & 0x1Fu) << 6) | ((sext & 1u) << 11) |
           ((tgt & 3u) << 12) | (((wid >> 5) & 1u) << 14) | (((off >> 6) & 1u) << 15);
  }

  void ProgLut(uint8_t opc, uint8_t tpl, uint64_t d0, uint64_t d1 = 0, uint64_t lut_imm = 0) {
    uint64_t m0 = 1ULL | (4ULL << 1) | (uint64_t(tpl) << 6) |
                  ((lut_imm != 0) ? ((1ULL << 21) | (1ULL << 22)) : 0ULL);
    Cfg(4, opc, 0, m0);
    Cfg(4, opc, 1, d0 | (d1 << 16));
    Cfg(4, opc, 2, lut_imm);
  }

  void LoadTestPack() {
    dut.mode_key_i = 1;
    Xcmd(1); // STAGE
    const uint32_t hash = 0x271AA0F8u;
    Cfg(3, 0, 0, (uint64_t(hash) << 32) | hash);
    Cfg(3, 0, 1, 0x43484D34ULL);
    Cfg(3, 0, 2, (64ULL << 48) | (64ULL << 32) | (64ULL << 16) | 16ULL);
    Cfg(3, 0, 3, 8ULL); // linmem_guard_en=1, stack_rat_en=0 (reg-direct mode)
    Cfg(5, 0, 0, 1ULL | (0ULL << 1) | (0xFFULL << 7) | (1ULL << 15) | (0xFFULL << 23));

    // TPL 1: ALU_ADD(0) reg-direct, use_imm=1, lut/field imm (4B guest op)
    Cfg(2, 1, 0, PackTpl(6, 0, 0, 1, 0, 1, 0, 0, 0, 0));
    // TPL 2: ALU_XOR(5) reg-direct, use_imm=0
    Cfg(2, 2, 0, PackTpl(6, 0, 0, 1, 0, 0, 5, 0, 0, 0));
    // TPL 3: ALU_ADD(0) with macro_cont=1 (starts/continues multi-uop AtomicMacro!)
    Cfg(2, 3, 0, PackTpl(6, 0, 0, 1, 1, 1, 0, 0, 0, 0));
    // TPL 4: TPL_NOP(0) -> 0-uop fold
    Cfg(2, 4, 0, PackTpl(0, 0, 0, 0, 0, 0, 0, 0, 0, 0));
    // TPL 5: TPL_BRANCH(13) relative branch (flag0=1, op=1)
    Cfg(2, 5, 0, PackTpl(13, 0, 0, 0, 0, 1, 1, 1, 0, 0));
    // TPL 6: UOP_SYSTEM (kind=6 ALU + is_sys=1 bit 27 -> emits class=5 UOP_SYSTEM!)
    Cfg(2, 6, 0, PackTpl(6, 0, 0, 0, 0, 0, 7, 0, 1, 0));
    // TPL 7: TPL_TRAP(15) -> raises trap_valid_o
    Cfg(2, 7, 0, PackTpl(15, 0, 0, 0, 0, 0, 9, 0, 0, 0));

    // Opcodes (all 4-byte fixed words):
    // 0x10: ADDI rd, rs1, imm8 (f0=[23:8] -> rd=[13:8], rs1=[21:16]; f1=[31:24] sext imm8)
    ProgLut(0x10, 1, Desc16(8, 16, 0), Desc16(24, 8, 1, 1));
    // 0x11: XOR rd, rs1, rs2 (f0=[31:8])
    ProgLut(0x11, 2, Desc16(8, 24, 0), 0);
    // 0x12: MACRO-CONT ADDI (macro_cont=1 -> !macro_last, chains with next op!)
    ProgLut(0x12, 3, Desc16(8, 16, 0), Desc16(24, 8, 1, 1));
    // 0x13: 0-uop NOP fold
    ProgLut(0x13, 4, 0, 0);
    // 0x14: Relative Branch (f1=[31:8] signed offset)
    ProgLut(0x14, 5, 0, Desc16(8, 24, 1, 1));
    // 0x15: UOP_SYSTEM (class 5)
    ProgLut(0x15, 6, 0, 0);
    // 0x16: TPL_TRAP
    ProgLut(0x16, 7, 0, 0);

    Xcmd(2); Check(dut.xcmd_ok_o == 1, "Pack VALIDATE ok");
    Xcmd(3);
    for (int i = 0; i < 16 && dut.pack_state_o != 3; ++i) Tick();
    Check(dut.pack_state_o == 3, "Pack ACTIVE");
    Xcmd(4);
    Check(dut.chimera_entered_o == 1, "Pack ENTER ok");
  }

  static uint32_t MkAddi(uint8_t rd, uint8_t rs1, int8_t imm8, bool mcont = false) {
    return uint32_t(mcont ? 0x12u : 0x10u) | (uint32_t(rd & 0x3Fu) << 8) |
           (uint32_t(rs1 & 0x3Fu) << 16) | (uint32_t(uint8_t(imm8)) << 24);
  }
  static uint32_t MkXor(uint8_t rd, uint8_t rs1, uint8_t rs2) {
    return 0x11u | (uint32_t(rd & 0x3Fu) << 8) | (uint32_t(rs1 & 0x3Fu) << 16) |
           (uint32_t(rs2 & 0x3Fu) << 24);
  }
  static uint32_t MkNop() { return 0x13u; }
  static uint32_t MkBrRel(int32_t off) {
    return 0x14u | ((uint32_t(off) & 0xFFFFFFu) << 8);
  }
  static uint32_t MkSys() { return 0x15u; }
  static uint32_t MkTrap() { return 0x16u; }

  UopRec ReadLane(int k) const {
    UopRec r{};
    r.cls     = uint8_t(GetF(dut.emit_class_o, k * 3, 3));
    r.rd      = uint8_t(GetF(dut.emit_rd_o, k * 6, 6));
    r.rs1     = uint8_t(GetF(dut.emit_rs1_o, k * 6, 6));
    r.rs2     = uint8_t(GetF(dut.emit_rs2_o, k * 6, 6));
    r.op      = uint8_t(GetF(dut.emit_op_o, k * 6, 6));
    r.use_imm = uint8_t((dut.emit_use_imm_o >> k) & 1u);
    r.imm     = GetF(dut.emit_imm_o, k * 64, 64);
    r.mf      = uint8_t((dut.emit_macro_first_o >> k) & 1u);
    r.ml      = uint8_t((dut.emit_macro_last_o >> k) & 1u);
    return r;
  }

  void FlushUoc() {
    dut.uoc_inv_all_i = 1;
    dut.flush_i = 1;
    Tick();
    dut.uoc_inv_all_i = 0;
    dut.flush_i = 0;
    Tick();
  }

  // Feed guest words via cold path (with optional out_ready_i backpressure/flush),
  // collecting ALL cold-emitted uops and detecting auto-refill fire & traps.
  struct ColdResult {
    std::vector<UopRec> uops;
    bool saw_auto_rf = false;
    bool saw_trap    = false;
    uint32_t fill_delta = 0;
  };

  ColdResult RunCold(uint64_t base_pc, const std::vector<uint32_t>& words,
                     bool bundle_flush_last = false, bool stall_mid = false,
                     bool flush_mid = false, int split_after = -1) {
    ColdResult res{};
    const uint32_t fills0 = dut.o_uc_fill_ctr_o;
    auto sample = [&]() {
      dut.eval();
      if (dut.uoc_auto_rf_fired_o) res.saw_auto_rf = true;
      if (dut.trap_valid_o) res.saw_trap = true;
      if (dut.emit_valid_o != 0 && dut.out_ready_i && !dut.uoc_hit_o) {
        for (int k = 0; k < TEST_EMIT_W; ++k) {
          if ((dut.emit_valid_o >> k) & 1u) {
            res.uops.push_back(ReadLane(k));
          }
        }
      }
    };

    // Issue uoc_lk_valid_i on cycle 0 (miss) so auto-fill anchors af_pc_q cleanly,
    // matching real core fetch-miss -> cold-fill lifecycle!
    dut.uoc_lk_valid_i = 1;
    dut.uoc_lk_pc_i    = base_pc;
    dut.uoc_lk_sp_i    = 0;
    dut.eval();
    Tick();
    dut.uoc_lk_valid_i = 0;

    // Feed 1 guest instruction (4B) per fetch request (matching mosaic_chimera_parsevm
    // single-op 128-bit fetch window intake, as in tb_chimera_v25_features.cpp)
    bool did_stall = false;
    for (size_t idx = 0; idx < words.size(); ++idx) {
      if (split_after > 0 && int(idx) == split_after) {
        // Let preceding cold prefix drain through emitter & checkpoint `af_ckpt_cnt_q == split_after`
        // while keeping auto-fill open (`af_hold_open_i = 1`) for the next beat!
        dut.fetch_valid_i = 0;
        dut.af_hold_open_i = 1;
        for (int g = 0; g < 6; ++g) { sample(); Tick(); }
        dut.af_hold_open_i = 0;
      }

      if (flush_mid && idx == 2) {
        dut.fetch_valid_i = 0;
        dut.flush_i = 1;
        Tick();
        dut.flush_i = 0;
        dut.fetch_bundle_flush_i = 0;
        for (int t = 0; t < 8; ++t) { sample(); Tick(); }
        res.fill_delta = dut.o_uc_fill_ctr_o - fills0;
        return res;
      }

      dut.fetch_valid_i       = 1;
      dut.fetch_pc_i          = base_pc + idx * 4ULL;
      dut.fetch_valid_bytes_i = 4;
      ZeroBus(dut.fetch_bytes_i);
      dut.fetch_bytes_i[0]    = words[idx];
      dut.fetch_bundle_flush_i = (bundle_flush_last && (idx + 1 == words.size())) ? 1 : 0;

      bool accepted = false;
      for (int w = 0; w < 16; ++w) {
        dut.eval();
        if (stall_mid && !did_stall && dut.emit_valid_o != 0) {
          // Apply genuine 3-cycle downstream backpressure while cold beat is valid!
          did_stall = true;
          dut.fetch_valid_i = 0;
          dut.out_ready_i   = 0;
          for (int s = 0; s < 3; ++s) { sample(); Tick(); }
          dut.out_ready_i   = 1;
          dut.fetch_valid_i = 1;
        }
        sample();
        bool acc = (dut.fetch_ready_o != 0);
        Tick();
        if (acc) {
          accepted = true;
          break;
        }
      }
      if (!accepted) break;
    }

    dut.fetch_valid_i = 0;
    dut.fetch_bundle_flush_i = 0;
    dut.af_hold_open_i = 0;
    // Drain pipeline and allow autonomous auto-fill commit + UOC write
    for (int t = 0; t < 16; ++t) {
      dut.eval();
      if (stall_mid && !did_stall && dut.emit_valid_o != 0) {
        did_stall = true;
        dut.out_ready_i = 0;
        for (int s = 0; s < 3; ++s) { sample(); Tick(); }
        dut.out_ready_i = 1;
      }
      sample();
      Tick();
    }
    res.fill_delta = dut.o_uc_fill_ctr_o - fills0;
    return res;
  }

  struct WarmResult {
    bool hit = false;
    uint32_t mask = 0;
    uint8_t guest_bytes = 0;
    uint8_t tail_kind = 0;
    uint64_t br_tgt = 0;
    std::vector<UopRec> uops;
  };

  WarmResult ProbeWarm(uint64_t pc) {
    WarmResult r{};
    const uint8_t saved_af = dut.uoc_auto_rf_en_i;
    dut.uoc_auto_rf_en_i = 0; // Passive UOC probe: do not arm auto-fill on miss!
    dut.uoc_lk_valid_i = 1;
    dut.uoc_lk_pc_i    = pc;
    dut.uoc_lk_sp_i    = 0;
    if (TEST_SYNC_UOC_RD) {
      Tick();
      dut.uoc_lk_valid_i = 0;
      dut.eval();
    } else {
      dut.eval();
    }
    r.hit         = (dut.uoc_hit_o != 0);
    r.mask        = uint32_t(dut.emit_valid_o);
    r.guest_bytes = uint8_t(dut.uoc_guest_bytes_o);
    r.tail_kind   = uint8_t(dut.uoc_tail_kind_o);
    r.br_tgt      = dut.uoc_branch_tgt_pc_o;
    if (r.hit) {
      for (int k = 0; k < TEST_EMIT_W; ++k) {
        if ((r.mask >> k) & 1u) r.uops.push_back(ReadLane(k));
      }
    }
    dut.uoc_lk_valid_i = 0;
    Tick();
    dut.uoc_auto_rf_en_i = saved_af;
    return r;
  }
};

} // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::printf("=== tb_w27_271a_autofill (EMIT_W=%d, SYNC_UOC_RD=%d) ===\n",
              TEST_EMIT_W, TEST_SYNC_UOC_RD);

  Harness h;
  h.Reset();
  h.LoadTestPack();

  // T1: Exhaustive N = 0..TEST_EMIT_W valid uops (including slots 5..8 at W8!)
  {
    // N = 0 (pure 0-uop fold -> must NOT commit empty UOC line!)
    h.FlushUoc();
    const uint64_t pc0 = 0x00100000ULL;
    auto c0 = h.RunCold(pc0, {Harness::MkNop()});
    auto w0 = h.ProbeWarm(pc0);
    h.Check(c0.uops.empty() && !w0.hit && c0.fill_delta == 0,
            "T1[N=0]: 0-uop fold produces 0 cold uops & 0 UOC fills");

    // N = 1..TEST_EMIT_W
    for (int n = 1; n <= TEST_EMIT_W; ++n) {
      h.FlushUoc();
      const uint64_t pc = 0x00101000ULL + uint64_t(n) * 0x100ULL;
      std::vector<uint32_t> prog;
      for (int k = 0; k < n; ++k) {
        // Distinct rd/rs1/imm/op across every single lane 0..7 so aliasing is impossible!
        if (k % 2 == 0) {
          prog.push_back(Harness::MkAddi(uint8_t(1 + k), uint8_t(10 + k), int8_t(17 + k * 5)));
        } else {
          prog.push_back(Harness::MkXor(uint8_t(1 + k), uint8_t(10 + k), uint8_t(20 + k)));
        }
      }
      auto cold = h.RunCold(pc, prog);
      auto warm = h.ProbeWarm(pc);
      const uint32_t exp_mask = (1u << n) - 1u;
      bool eq = (cold.uops.size() == size_t(n)) && warm.hit &&
                (warm.mask == exp_mask) &&
                (warm.guest_bytes == uint8_t(n * 4)) &&
                (warm.uops == cold.uops);
      char buf[200];
      std::snprintf(buf, sizeof(buf),
                    "T1[N=%d]: cold==hot bit-exact across lanes 0..%d (cold=%zu, fill=%u, hit=%d, mask=0x%02X, bytes=%u)",
                    n, n - 1, cold.uops.size(), cold.fill_delta, warm.hit ? 1 : 0, warm.mask, warm.guest_bytes);
      h.Check(eq, buf);
    }
  }

  // T2: Multi-beat AtomicMacro spanning beats & crossing slot 4 at W8!
  {
    h.FlushUoc();
    const uint64_t pc = 0x00104000ULL;
    std::vector<uint32_t> prog;
    if (TEST_EMIT_W == 8) {
      // 2 single uops (lanes 0,1) + 4-uop AtomicMacro (lanes 2,3,4,5 crossing slot 4!) + 2 single uops (lanes 6,7)
      prog = {
        Harness::MkAddi(1, 2, 11, false),
        Harness::MkAddi(2, 3, 22, false),
        Harness::MkAddi(3, 4, 33, true),  // macro lane 2: mf=1, ml=0
        Harness::MkAddi(4, 5, 44, true),  // macro lane 3: mf=0, ml=0
        Harness::MkAddi(5, 6, 55, true),  // macro lane 4: mf=0, ml=0 (crosses old 4-lane wrap!)
        Harness::MkAddi(6, 7, 66, false), // macro lane 5: mf=0, ml=1
        Harness::MkAddi(7, 8, 77, false),
        Harness::MkAddi(8, 9, 88, false)
      };
    } else {
      // 1 single uop (lane 0) + 3-uop AtomicMacro (lanes 1,2,3)
      prog = {
        Harness::MkAddi(1, 2, 11, false),
        Harness::MkAddi(2, 3, 22, true),
        Harness::MkAddi(3, 4, 33, true),
        Harness::MkAddi(4, 5, 44, false)
      };
    }
    auto cold = h.RunCold(pc, prog);
    auto warm = h.ProbeWarm(pc);
    bool macro_ok = warm.hit && (warm.uops == cold.uops) &&
                    (warm.mask == ((1u << TEST_EMIT_W) - 1u));
    if (TEST_EMIT_W == 8 && warm.uops.size() == 8) {
      macro_ok = macro_ok &&
                 (warm.uops[2].mf == 1 && warm.uops[2].ml == 0) &&
                 (warm.uops[3].mf == 0 && warm.uops[3].ml == 0) &&
                 (warm.uops[4].mf == 0 && warm.uops[4].ml == 0) &&
                 (warm.uops[5].mf == 0 && warm.uops[5].ml == 1);
    }
    h.Check(macro_ok, "T2: Multi-beat AtomicMacro spanning slots preserved bit-exact cold==hot");
  }

  // T3: Overflow checkpoint salvage (prefix + overflowing macro -> salvages exact prefix!)
  {
    h.FlushUoc();
    const uint64_t pc = 0x00105000ULL;
    const int pref = (TEST_EMIT_W == 8) ? 5 : 2;
    std::vector<uint32_t> prog;
    for (int i = 0; i < pref; ++i) {
      prog.push_back(Harness::MkAddi(uint8_t(1 + i), uint8_t(10 + i), int8_t(5 + i)));
    }
    // Append a macro that overflows EMIT_W (4 uops at W8 -> 5+4=9>8; 3 uops at W4 -> 2+3=5>4)
    const int mlen = (TEST_EMIT_W == 8) ? 4 : 3;
    for (int i = 0; i < mlen; ++i) {
      prog.push_back(Harness::MkAddi(uint8_t(20 + i), 1, int8_t(1 + i), i < (mlen - 1)));
    }
    auto cold = h.RunCold(pc, prog, false, false, false, /*split_after=*/pref);
    auto warm = h.ProbeWarm(pc);
    bool salvage_ok = warm.hit && (warm.mask == ((1u << pref) - 1u)) &&
                      (warm.uops.size() == size_t(pref));
    for (int i = 0; salvage_ok && i < pref; ++i) {
      if (!(warm.uops[i] == cold.uops[i])) salvage_ok = false;
    }
    h.Check(salvage_ok, "T3: Overflowing AtomicMacro salvages exact canonical prefix into UOC");
  }

  // T4: Branch cut at low AND high slots (must NEVER pack younger fallthrough lanes!)
  {
    std::vector<int> br_slots = (TEST_EMIT_W == 8) ? std::vector<int>{1, 5, 7} : std::vector<int>{1, 3};
    for (int bslot : br_slots) {
      h.FlushUoc();
      const uint64_t pc = 0x00106000ULL + uint64_t(bslot) * 0x100ULL;
      std::vector<uint32_t> prog;
      for (int i = 0; i < bslot; ++i) {
        prog.push_back(Harness::MkAddi(uint8_t(1 + i), uint8_t(10 + i), int8_t(3 + i)));
      }
      const int32_t rel_off = 0x40;
      prog.push_back(Harness::MkBrRel(rel_off));
      // Append younger fallthrough op (same fetch window if bslot < 3 or next beat) -> MUST be cut!
      prog.push_back(Harness::MkAddi(31, 31, 99));
      auto cold = h.RunCold(pc, prog);
      auto warm = h.ProbeWarm(pc);
      const uint32_t exp_mask = (1u << (bslot + 1)) - 1u;
      const uint64_t br_pc    = pc + uint64_t(bslot) * 4ULL;
      bool br_ok = warm.hit && (warm.mask == exp_mask) &&
                   (warm.tail_kind == 1) &&
                   (warm.br_tgt == br_pc + uint64_t(rel_off)) &&
                   (warm.uops.size() == size_t(bslot + 1)) &&
                   (warm.uops[bslot].cls == 1);
      for (int i = 0; br_ok && i <= bslot; ++i) {
        if (!(warm.uops[i] == cold.uops[i])) br_ok = false;
      }
      char buf[160];
      std::snprintf(buf, sizeof(buf),
                    "T4[br_slot=%d]: branch cuts superblock exact (mask=0x%02X, tail=1, tgt=0x%llx)",
                    bslot, warm.mask, (unsigned long long)warm.br_tgt);
      h.Check(br_ok, buf);
    }
  }

  // T5: Faults, UOP_SYSTEM (class 5), and NX page (`fetch_exec_perm_ok_i == 0`)
  {
    // T5a: UOP_SYSTEM at lane 0 -> NEVER cached
    h.FlushUoc();
    const uint64_t pc_s0 = 0x00107000ULL;
    auto cs0 = h.RunCold(pc_s0, {Harness::MkSys()});
    auto ws0 = h.ProbeWarm(pc_s0);
    h.Check(!ws0.hit && cs0.fill_delta == 0,
            "T5a: UOP_SYSTEM at lane 0 is never auto-filled into UOC");

    // T5b: Prefix (5 ops at W8, 2 at W4) + UOP_SYSTEM -> salvages prefix only, never caches SYS!
    h.FlushUoc();
    const uint64_t pc_sp = 0x00107100ULL;
    const int pref = (TEST_EMIT_W == 8) ? 5 : 2;
    std::vector<uint32_t> prog;
    for (int i = 0; i < pref; ++i) prog.push_back(Harness::MkAddi(uint8_t(1 + i), 0, int8_t(10 + i)));
    prog.push_back(Harness::MkSys());
    auto csp = h.RunCold(pc_sp, prog, false, false, false, /*split_after=*/pref);
    auto wsp = h.ProbeWarm(pc_sp);
    bool sp_ok = wsp.hit && (wsp.mask == ((1u << pref) - 1u)) && (wsp.uops.size() == size_t(pref));
    for (auto& u : wsp.uops) if (u.cls == 5) sp_ok = false;
    h.Check(sp_ok, "T5b: Prefix + UOP_SYSTEM salvages exact non-SYS prefix only");

    // T5c: TPL_TRAP -> raises trap_valid_o=1 and aborts auto-fill cleanly
    h.FlushUoc();
    const uint64_t pc_tr = 0x00107200ULL;
    auto ctr = h.RunCold(pc_tr, {Harness::MkAddi(1, 0, 7), Harness::MkTrap()});
    auto wtr = h.ProbeWarm(pc_tr);
    h.Check(ctr.saw_trap && !wtr.hit && ctr.fill_delta == 0,
            "T5c: TPL_TRAP raises trap_valid_o=1 and aborts auto-fill with 0 UOC fill");

    // T5d: Non-executable page (`fetch_exec_perm_ok_i == 0`) -> never auto-filled!
    h.FlushUoc();
    h.dut.fetch_exec_perm_ok_i = 0;
    const uint64_t pc_nx = 0x00107300ULL;
    auto cnx = h.RunCold(pc_nx, {Harness::MkAddi(1, 0, 9), Harness::MkAddi(2, 0, 10)});
    h.dut.fetch_exec_perm_ok_i = 1;
    auto wnx = h.ProbeWarm(pc_nx);
    h.Check(!wnx.hit && cnx.fill_delta == 0,
            "T5d: NX page (fetch_exec_perm_ok=0) never commits into UOC");
  }

  // T6: Backpressure (`out_ready_i=0`) & flush (`flush_i=1`) mid-accumulation
  {
    // T6a: Backpressure stall mid-burst still produces exact full EMIT_W superblock
    h.FlushUoc();
    const uint64_t pc_bp = 0x00108000ULL;
    std::vector<uint32_t> prog;
    for (int k = 0; k < TEST_EMIT_W; ++k) {
      prog.push_back(Harness::MkAddi(uint8_t(1 + k), uint8_t(5 + k), int8_t(31 + k)));
    }
    auto cbp = h.RunCold(pc_bp, prog, false, /*stall_mid=*/true, /*flush_mid=*/false);
    auto wbp = h.ProbeWarm(pc_bp);
    h.Check(wbp.hit && (wbp.mask == ((1u << TEST_EMIT_W) - 1u)) && (wbp.uops == cbp.uops),
            "T6a: Mid-burst out_ready_i=0 backpressure preserves exact full-width superblock");

    // T6b: Flush mid-accumulation aborts cleanly with 0 corrupt UOC line, next full superblock passes!
    h.FlushUoc();
    const uint64_t pc_fl = 0x00108100ULL;
    auto cfl = h.RunCold(pc_fl, prog, false, /*stall_mid=*/false, /*flush_mid=*/true);
    auto wfl = h.ProbeWarm(pc_fl);
    const uint64_t pc_ok = 0x00108200ULL;
    auto cok = h.RunCold(pc_ok, prog);
    auto wok = h.ProbeWarm(pc_ok);
    h.Check(!wfl.hit && cfl.fill_delta == 0 && wok.hit &&
            (wok.mask == ((1u << TEST_EMIT_W) - 1u)) && (wok.uops == cok.uops),
            "T6b: Mid-accumulation flush aborts cleanly (0 corrupt fill) & next full superblock hits exact");
  }

  std::printf("RESULT (EMIT_W=%d, SYNC_UOC_RD=%d): %d passed, %d failed\n",
              TEST_EMIT_W, TEST_SYNC_UOC_RD, h.pass, h.fail);
  return (h.fail == 0) ? 0 : 1;
}
